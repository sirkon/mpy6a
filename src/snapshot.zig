//! Snapshot control plane: the procedure's finite state machine, its tick pass,
//! the dispatch and reply passes, the drain and swap, the failure ladder and the
//! startup recovery (designs/snapshot-refactor.md).
//!
//! This file owns policy only. Every resource it touches — the slot pool, the
//! adoption marks, the descriptors, the registry — stays on `resources.Controller`
//! and the job stays a `resources.SnapshotJob`. The import rule is one-way:
//! `snapshot.zig` may import `resources.zig`; `resources.zig` must never import
//! this file.

const std = @import("std");
const posix = std.posix;
const zigring = @import("zigring");
const config = @import("config.zig");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");
const logging = @import("logging.zig");
const messages = @import("messages.zig");
const state = @import("state.zig");
const wal = @import("wal.zig");
const cross_task = @import("cross_task.zig");
const consensus_driver = @import("consensus_driver.zig");
const snapshot_transfer = @import("snapshot_transfer.zig");

/// How this thread serves its pairs' write side (designs/SNAPSHOTS.md §4).
///
/// The front intake is denied whenever the state is not `serving`; the control
/// plane (reserved `taskIdx` traffic and cross-task slots) always flows.
/// `frozen` is the window's old-side refusal (§5), `stopped` the terminal
/// WAL fault.
pub const Serve = enum { serving, frozen, stopped };

/// One refused index→elephant `MSG_RING`: the slot is already acquired and its
/// payload written, so only the push itself is retried (§4).
pub const PendingPush = struct { slot_idx: u32, target_ring_idx: u16 };

/// What the quiescent drain continues with. `Job.phase` stays `dump_sent`
/// while this is set; the phase names the wire step, not the pump.
pub const Drain = enum { swap, revert };

/// The window's write interface (designs/SNAPSHOTS.md §3.2 step 4, §5).
///
/// Every event is written **new first, then old**, and is complete — durable,
/// replyable — only when both sides' flushes have covered it. `new` is the temp
/// ring `k` writer the procedure adopted; `old` is the pair area's writer,
/// which stays registered for the window's duration.
pub const CompositeWriter = struct {
    new: *wal.WalWriteFile,
    old: *wal.WalWriteFile,
    /// The completion queue: one entry per event both sides accepted, in write
    /// order. Completed events leave from the head, so the list is a FIFO.
    pending: std.ArrayList(PendingEvent) = .empty,
    /// The side the last refused write refused on; `null` when it was
    /// accepted. The index's refusal classifier reads it (§5): the old side's
    /// refusal freezes the front, the new side's is the ordinary stop or a
    /// protocol answer.
    failed_side: ?Side = null,
    /// Owns `pending` — the controller's allocator.
    allocator: std.mem.Allocator,

    const PendingEvent = struct { end_new: u64, end_old: u64 };

    pub const Side = enum { new, old };

    pub const Completed = struct {
        /// Events that left the FIFO head on this call.
        count: usize = 0,
        /// Pair-side (`old`) end offset of the last completed event.
        last_end: ?u64 = null,
    };

    /// Outer WAL key rule: the key stays non-decreasing along each chain; for
    /// both writers during snapshot adoption it is
    /// `max(new.head, old.head, slice)`.
    pub fn outerKey(self: *const CompositeWriter, slice: u128) u128 {
        return @max(@max(self.new.head, self.old.head), slice);
    }

    /// Appends one event: new first, then old (§3.2 step 4).
    ///
    /// The order is load-bearing: the new WAL is the committed future and the
    /// old one the pre-commit fallback, so when the old side refuses the event
    /// is already in the new file. Each side chains from its own head — both
    /// sit at the clone state `Y` — and only an event both sides accepted is
    /// queued, because only that event can ever be complete.
    pub fn write(self: *CompositeWriter, host: Host, slice: u128, data: []u8) wal.WalError!void {
        self.failed_side = null;
        const new_state_idx = self.outerKey(slice);

        self.prepareSide(host, self.new, data.len) catch |err| {
            self.failed_side = .new;
            return err;
        };
        self.new.write(new_state_idx, self.new.head, data) catch |err| {
            self.failed_side = .new;
            return err;
        };
        const end_new = self.new.trackedExtent();
        pumpWalFlush(host, self.new);

        self.prepareSide(host, self.old, data.len) catch |err| {
            self.failed_side = .old;
            return err;
        };
        self.old.write(new_state_idx, self.old.head, data) catch |err| {
            self.failed_side = .old;
            return err;
        };
        const end_old = self.old.trackedExtent();
        pumpWalFlush(host, self.old);

        try self.pending.append(self.allocator, .{ .end_new = end_new, .end_old = end_old });
    }

    fn prepareSide(_: *CompositeWriter, host: Host, writer: *wal.WalWriteFile, data_len: usize) wal.WalError!void {
        if (!writer.wouldFlush(data_len)) return;
        if (!host.ring.slots.hasFree()) return error.NoFreeSlots;
        if (!host.ring.sqstream.hasRoom()) return error.RingFull;
    }

    /// Reports every FIFO-head event both sides' flushes have covered (§5).
    ///
    /// `writer` names the side whose flush just completed; both frontiers are
    /// consulted on every call, because an event is complete — durable,
    /// replyable — only once **both** have reached it. Either single-side rule
    /// would lose durable events in one of the two crash outcomes. `last_end`
    /// is the last completed event's pair-side end offset: the byte after its
    /// last byte in the old file's extent.
    pub fn noteFlush(self: *CompositeWriter, writer: *wal.WalWriteFile) Completed {
        std.debug.assert(writer == self.new or writer == self.old);
        const new_limit = self.new.flushed_upto * self.new.lba;
        const old_limit = self.old.flushed_upto * self.old.lba;

        var completed = Completed{};
        while (completed.count < self.pending.items.len) : (completed.count += 1) {
            const event = self.pending.items[completed.count];
            if (event.end_new > new_limit or event.end_old > old_limit) break;
            completed.last_end = event.end_old;
        }
        if (completed.count == 0) return completed;

        const rest = self.pending.items.len - completed.count;
        std.mem.copyForwards(PendingEvent, self.pending.items[0..rest], self.pending.items[completed.count..]);
        self.pending.shrinkRetainingCapacity(rest);
        return completed;
    }

    /// Both writers quiet: no flush in flight and none parked (§3.4). At most
    /// one flush is ever in flight per writer, so the drain that waits for this
    /// is bounded.
    pub fn quiet(self: *const CompositeWriter) bool {
        return self.new.isQuiet() and self.old.isQuiet();
    }
};

/// Which replay branch a pair's current WAL selects. Any tagged consensus
/// entry routes the pair to consensus recovery; a WAL whose ops are all
/// untagged stays on the existing data-set replay path.
pub const ReplayBranch = enum { legacy, consensus };

/// Classifies a pair's WAL ops as they are read. For consensus entries,
/// `host_idx` is the consensus log host; each index thread writes the accepted
/// records and terminal verdicts of every log it mirrors into that log's pair
/// WAL inside its own controller.
pub const PairWalClass = struct {
    consensus: bool = false,

    /// Folds one opaque WAL op into the classification. Untagged ops are
    /// legacy data-set records; a malformed tagged op propagates
    /// `CorruptInput` instead of being treated as legacy.
    pub fn observe(self: *PairWalClass, op: []const u8) !void {
        switch (try wal.decodeEntry(op)) {
            .legacy => {},
            .consensus => self.consensus = true,
        }
    }

    pub fn branch(self: *const PairWalClass) ReplayBranch {
        return if (self.consensus) .consensus else .legacy;
    }
};

/// Classifies a sequence of opaque WAL ops, such as one pair's current WAL.
pub fn classifyPairWal(ops: []const []const u8) !ReplayBranch {
    var class = PairWalClass{};
    for (ops) |op| try class.observe(op);
    return class.branch();
}

/// Collects the tagged consensus entries from opaque WAL ops in WAL order.
/// The entries borrow the op bytes they were decoded from; callers keep `ops`
/// alive until they have built a tail or observed the entries.
pub fn extractTaggedEntries(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(wal.ConsensusEntry),
    ops: []const []const u8,
    class: *PairWalClass,
) !void {
    for (ops) |op| {
        switch (try wal.decodeEntry(op)) {
            .legacy => {},
            .consensus => |entry| {
                class.consensus = true;
                try entries.append(allocator, entry);
            },
        }
    }
}

/// One recovered record while the builder coalesces WAL entries.
const TailRecord = struct {
    slice: u128,
    position: ?u64,
    body: []u8,
    status: ?wal.ConsensusStatus,
    order: usize,
};

const TailVerdict = struct {
    slice: u128,
    position: u64,
    status: wal.ConsensusStatus,
    order: usize,
};

fn tailRecordLess(_: void, a: TailRecord, b: TailRecord) bool {
    const ap = a.position.?;
    const bp = b.position.?;
    if (ap != bp) return ap < bp;
    return a.order < b.order;
}

fn walStatusToOp(status: ?wal.ConsensusStatus) ?state.OpStatus {
    const value = status orelse return null;
    return switch (value) {
        .none => null,
        .committed => .committed,
        .rejected => .rejected,
    };
}

/// Builds one log's ordered recovery tail from tagged WAL entries. Record
/// entries are coalesced with their latest terminal verdict, records at or
/// below `applied_horizon` are dropped, and when every retained record carries
/// a nonzero canonical position the tail is ordered by it and marked
/// `has_positions`. Bodies are copied through `allocator`.
pub const ConsensusTailBuilder = struct {
    allocator: std.mem.Allocator,
    host: u8,
    records: std.ArrayList(TailRecord) = .empty,
    verdicts: std.ArrayList(TailVerdict) = .empty,
    next_order: usize = 0,

    pub fn init(allocator: std.mem.Allocator, host: u8) ConsensusTailBuilder {
        return .{ .allocator = allocator, .host = host };
    }

    pub fn deinit(self: *ConsensusTailBuilder) void {
        for (self.records.items) |record| {
            if (record.body.len != 0) self.allocator.free(record.body);
        }
        self.records.deinit(self.allocator);
        self.verdicts.deinit(self.allocator);
    }

    fn copyBody(self: *ConsensusTailBuilder, src: []const u8) ![]u8 {
        if (src.len == 0) return &.{};
        return try self.allocator.dupe(u8, src);
    }

    fn findRecord(self: *ConsensusTailBuilder, slice: u128) ?*TailRecord {
        for (self.records.items) |*record| {
            if (record.slice == slice) return record;
        }
        return null;
    }

    pub fn observe(self: *ConsensusTailBuilder, entry: wal.ConsensusEntry) !void {
        self.next_order += 1;
        const order = self.next_order;
        switch (entry.kind) {
            .record => {
                const position: ?u64 = if (entry.position == 0) null else entry.position;
                const terminal: ?wal.ConsensusStatus = switch (entry.status) {
                    .none => null,
                    .committed => .committed,
                    .rejected => .rejected,
                };
                if (self.findRecord(entry.slice)) |record| {
                    const replacement = try self.copyBody(entry.body);
                    if (record.body.len != 0) self.allocator.free(record.body);
                    record.body = replacement;
                    if (position) |p| record.position = p;
                    if (terminal) |status| record.status = status;
                } else {
                    try self.records.append(self.allocator, .{
                        .slice = entry.slice,
                        .position = position,
                        .body = try self.copyBody(entry.body),
                        .status = terminal,
                        .order = order,
                    });
                }
            },
            .verdict => {
                if (entry.status == .none) return;
                try self.verdicts.append(self.allocator, .{
                    .slice = entry.slice,
                    .position = entry.position,
                    .status = entry.status,
                    .order = order,
                });
            },
        }
    }

    /// Coalesces verdicts, drops applied records, orders positioned records by
    /// canonical position and transfers ownership of the retained bodies to
    /// the returned tail.
    pub fn finish(self: *ConsensusTailBuilder, applied_horizon: u128) !consensus_driver.RecoveryTail {
        for (self.records.items) |*record| {
            var latest: ?TailVerdict = null;
            for (self.verdicts.items) |verdict| {
                const matches = if (verdict.slice != 0)
                    verdict.slice == record.slice
                else if (verdict.position != 0 and record.position != null)
                    verdict.position == record.position.?
                else
                    false;
                if (!matches) continue;
                if (latest) |current| {
                    if (verdict.order >= current.order) latest = verdict;
                } else {
                    latest = verdict;
                }
            }
            if (latest) |verdict| record.status = verdict.status;
        }

        var write: usize = 0;
        for (self.records.items) |record| {
            if (record.slice <= applied_horizon) {
                if (record.body.len != 0) self.allocator.free(record.body);
                continue;
            }
            self.records.items[write] = record;
            write += 1;
        }
        self.records.shrinkRetainingCapacity(write);

        var has_positions = self.records.items.len != 0;
        for (self.records.items) |record| {
            if (record.position == null) {
                has_positions = false;
                break;
            }
        }
        if (has_positions) {
            std.mem.sort(TailRecord, self.records.items, {}, tailRecordLess);
        }

        const out = try self.allocator.alloc(consensus_driver.RecoveryRecord, self.records.items.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |record| {
                if (record.body.len != 0) self.allocator.free(record.body);
            }
            self.allocator.free(out);
        }
        for (self.records.items, 0..) |*record, i| {
            out[i] = .{
                .slice = record.slice,
                .body = record.body,
                .position = record.position,
                .status = walStatusToOp(record.status),
            };
            record.body = &.{};
            filled = i + 1;
        }
        self.records.clearRetainingCapacity();
        self.verdicts.clearRetainingCapacity();
        return .{
            .host = self.host,
            .records = out,
            .has_positions = has_positions,
        };
    }
};

/// Builds one consensus recovery tail from decoded tagged WAL entries.
pub fn buildConsensusTail(
    allocator: std.mem.Allocator,
    host: u8,
    entries: []const wal.ConsensusEntry,
    applied_horizon: u128,
) !consensus_driver.RecoveryTail {
    var builder = ConsensusTailBuilder.init(allocator, host);
    defer builder.deinit();
    for (entries) |entry| try builder.observe(entry);
    return builder.finish(applied_horizon);
}

/// The resource bundle a driver entry point may touch. It carries no behaviour,
/// no context pointer and no function pointer; it is passed by value everywhere.
pub const Host = struct {
    ctrl: *resources.Controller,
    ring: *resources.RingStuff,
    log: *logging.Logger,
    ring_idx: u16,
    index_idx: u16,
    data_sets: []state.IndexState,
    /// The thread is soft-draining: the ticker must not start a new snapshot
    /// procedure. One already running still finishes on the control plane.
    soft_draining: bool = false,
    /// The thread's consensus log replicas. The snapshot clones the pair's
    /// own log and every log's horizon; an empty slice keeps the sections
    /// empty, which is what a thread without consensus has.
    logs: []const state.Log = &.{},
};

/// Closes the index thread's accept gate. Every transition out of `.serving`
/// calls it, so the front stops routing new connections here (§6); nothing
/// opens it again for the rest of the thread's life.
fn closeAcceptGate(host: Host) void {
    host.ctrl.setAccepting(host.index_idx, false);
}

/// The procedure's policy state: what the index frame's snapshot side owns.
pub const State = struct {
    serve: Serve = .serving,
    procedure: ?*resources.SnapshotJob = null,
    pending_push: ?PendingPush = null,
    window: ?CompositeWriter = null,
    ticks: u32 = 0,
    drain: ?Drain = null,

    /// One tick of the snapshot ticker (§1.2).
    pub fn onTick(self: *State, host: Host) void {
        self.tickPass(host);
    }

    /// Hard shutdown drops the in-progress procedure: the thread leaves on its
    /// next pass without waiting for a reply the elephant may never send.
    /// Resources still held by the job and its window belong to the process
    /// exit; no late reply can re-arm a continuation after this. Serving stops
    /// here too, so a snapshot tick still queued in the same drain cannot
    /// start a replacement procedure after the drop.
    pub fn abandonProcedure(self: *State, host: Host) void {
        if (self.pending_push) |pending| host.ctrl.cross_slots.release(pending.slot_idx);
        self.pending_push = null;
        self.drain = null;
        self.procedure = null;
        self.serve = .stopped;
    }

    /// Dispatches one elephant→index reply by variant (§3.4).
    ///
    /// `SnapshotDone` is the terminal reply: the in-flight flag clears here,
    /// which enforces the one-operation rule to the true end of the procedure.
    /// The create reply opens the window, the dump's completion arms the swap,
    /// and the two failure replies arm the revert.
    pub fn onReply(self: *State, host: Host, task: cross_task.CrossTask) void {
        const log = host.log;

        // Adoption replies belong to the index's received-snapshot context,
        // not the procedure FSM. They are handled before the drain guard so a
        // local swap/revert continuation cannot swallow them (Phase 0 note).
        switch (task) {
            .SnapshotAdopted, .SnapshotAdoptFailed => {
                self.adoptionReplyPass(host, task);
                return;
            },
            else => {},
        }

        // A continuation is already running: a second completion of the same
        // wire event must not re-enter a half-finished transition. The pump is
        // the only reader that finishes it, and it clears the continuation
        // first.
        if (self.drain != null) {
            log.warn("index ignored a snapshot reply while a drain is pending", .{
                .ring_idx = host.ring_idx,
            });
            return;
        }

        switch (task) {
            .SnapshotFd => |reply| self.fdPass(host, reply.fd),
            .SnapshotDumped => self.beginSwap(host),
            .SnapshotCreateFailed => {
                // Rung 2: the handler pass never ran, so the unwind is markless.
                const job = self.procedure orelse {
                    log.warn("snapshot create failure without a procedure", .{ .ring_idx = host.ring_idx });
                    return;
                };
                self.unwindA(host, job, .{ .mark_published = false, .writer_built = null });
            },
            .SnapshotDumpFailed, .SnapshotAbandon => {
                // Rungs 5 and 6: the dump or its registry line failed after the
                // arena reset; the window reverts to the old writer.
                const job = self.procedure orelse {
                    log.warn("snapshot failure reply without a procedure", .{ .ring_idx = host.ring_idx });
                    return;
                };
                self.beginRevert(host, job);
            },
            .SnapshotDone => {
                self.procedure = null;
            },
            else => log.warn("index read a cross-task message it does not handle", .{
                .ring_idx = host.ring_idx,
            }),
        }
    }

    // ========================================================================
    // Received-snapshot durable adoption (Phase 4)
    // ========================================================================

    /// How long a queued adoption waits before retrying after a post-commit
    /// elephant failure, so a persistent I/O error cannot spin the pump.
    const adoption_retry_ns: u64 = 10 * std.time.ns_per_ms;

    /// Clears the pair's adoption mark when index step 5 finishes the copy.
    /// A failed clear leaves the mark set: the same copy replays forward after
    /// a crash, so the pair never loses its committed marker.
    fn clearAdoptionMarkFor(host: Host, job: *resources.SnapshotAdoptionJob) void {
        if (!job.mark_published) return;
        host.ctrl.clearAdoptionMark(job.host_idx, job.index_idx) catch |err| {
            host.log.warn("snapshot adoption mark clear failed", .{
                .ring_idx = host.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            return;
        };
        job.mark_published = false;
    }

    /// Result of starting one received-snapshot adoption. `started` keeps the
    /// job active in the controller's per-pair adoption slot; the deferred
    /// answers ask the requester to back off and retry later; the rejected
    /// answers performed no disk write and changed no local state.
    pub const AdoptionStartResult = enum {
        started,
        deferred_busy,
        deferred_active,
        deferred_no_slot,
        invalid_header,
        /// The header's state/epoch is already stale relative to the local
        /// target data set; reject before any disk write or adoption dispatch.
        stale,
        corrupt_dump,
        unsupported_version,
        out_of_memory,
        setup_failed,
    };

    /// Validates a received dump and starts its durable adoption through an
    /// elephant. Every rejection before dispatch is memory-only: header and
    /// `loadIndexState` validation run first, then the local snapshot
    /// procedure, per-pair adoption and temp-slot availability checks. The
    /// index thread performs no disk I/O here.
    pub fn startAdoption(
        self: *State,
        host: Host,
        host_idx: u8,
        header: snapshot_transfer.Header,
        dump_bytes: []const u8,
    ) AdoptionStartResult {
        if (host_idx >= host.ctrl.cfg.wal.hosts()) return .invalid_header;
        if (header.state == 0) return .invalid_header;
        snapshot_transfer.validateHeader(
            header,
            host_idx,
            host.index_idx,
            dump_bytes.len,
        ) catch return .invalid_header;
        snapshot_transfer.validateCompleteLength(header, dump_bytes.len) catch return .invalid_header;

        var loaded = host.ctrl.loadIndexState(dump_bytes) catch |err| switch (err) {
            error.OutOfMemory => return .out_of_memory,
            error.UnsupportedVersion => return .unsupported_version,
            else => return .corrupt_dump,
        };
        const applied_len = loaded.st.applied.len;
        host.ctrl.deinitLoadedIndex(&loaded);

        // Flag stale headers before any disk write or elephant dispatch.
        if (host.data_sets.len != 0) {
            if (host_idx >= host.data_sets.len) return .invalid_header;
            const hosts = host.ctrl.cfg.wal.hosts();
            switch (state.snapshotPrecheck(
                &host.data_sets[host_idx],
                host_idx,
                header.state,
                applied_len,
                hosts,
            )) {
                .ok => {},
                .stale_state, .older_epoch => return .stale,
                .applied_len_mismatch => return .corrupt_dump,
            }
        }

        if (self.procedure != null or self.window != null or self.pending_push != null) {
            return .deferred_busy;
        }

        const slot_ptr = host.ctrl.snapshotAdoptionSlot(host_idx, host.index_idx);
        if (slot_ptr.*) |old| {
            switch (old.phase) {
                .queued, .elephant, .switch_pending => return .deferred_active,
                .switched, .failed => {},
            }
        }

        const k = host.ctrl.snapshot_slots.acquire() catch return .deferred_no_slot;
        const job = host.ctrl.mintSnapshotAdoptionJob(
            host_idx,
            host.index_idx,
            host.ring_idx,
            k,
            header.state,
            dump_bytes,
        ) catch |err| {
            host.ctrl.snapshot_slots.release(k);
            return if (err == error.OutOfMemory) .out_of_memory else .setup_failed;
        };

        if (slot_ptr.*) |old| host.ctrl.releaseSnapshotAdoptionJob(old);
        slot_ptr.* = job;
        host.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
        job.slot_held = true;
        job.phase = .queued;

        // Best effort now; a refused ring or cross-task slot leaves the job
        // queued for the per-pass pump instead of spinning on the index.
        _ = self.dispatchAdoption(host, job);
        return .started;
    }

    /// Posts one queued adoption request to the next elephant ring. Returns
    /// false when backpressure leaves it queued for a later pass.
    fn dispatchAdoption(self: *State, host: Host, job: *resources.SnapshotAdoptionJob) bool {
        _ = self;
        const slot_idx = host.ctrl.cross_slots.acquire() catch return false;
        host.ctrl.cross_slots.at(slot_idx).* = .{
            .SnapshotAdopt = .{ .job = @intFromPtr(job) },
        };
        const target_ring_idx = host.ctrl.nextElephantRing();
        host.ring.ring.pushMsgRingFd(
            host.ctrl.rings[target_ring_idx].ring.fd,
            messages.CrossTaskMessageIdx,
            slot_idx,
            .{},
        ) catch |err| switch (err) {
            error.RingFull => {
                host.ctrl.cross_slots.release(slot_idx);
                return false;
            },
            error.Unexpected => {},
        };
        job.phase = .elephant;
        host.ring.ring.streamedSQ(&host.ring.sqstream);
        return true;
    }

    /// The adoption reply's pass: a success arms step 5's pending-switch
    /// state (the pump advances it later, never inside a CQ window); a
    /// failure releases the temp slot and records the mapped reason on the
    /// job without touching disk or local pair state.
    fn adoptionReplyPass(self: *State, host: Host, task: cross_task.CrossTask) void {
        _ = self;
        const handle: usize = switch (task) {
            .SnapshotAdopted => |reply| reply.job,
            .SnapshotAdoptFailed => |reply| reply.job,
            else => unreachable,
        };
        const job = adoptionJobByHandle(host, handle) orelse {
            host.log.warn("snapshot adoption reply for an unknown job", .{
                .ring_idx = host.ring_idx,
            });
            return;
        };

        switch (task) {
            .SnapshotAdopted => {
                if (job.phase != .elephant) {
                    host.log.warn("snapshot adoption success for a job not in flight", .{
                        .ring_idx = host.ring_idx,
                        .host_idx = job.host_idx,
                        .index_idx = job.index_idx,
                        .phase = @tagName(job.phase),
                    });
                    return;
                }
                job.phase = .switch_pending;
            },
            .SnapshotAdoptFailed => {
                if (job.phase != .elephant) {
                    host.log.warn("snapshot adoption failure for a job not in flight", .{
                        .ring_idx = host.ring_idx,
                        .host_idx = job.host_idx,
                        .index_idx = job.index_idx,
                        .phase = @tagName(job.phase),
                    });
                    return;
                }
                if (job.fd.isHeld()) _ = host.ctrl.closeHeld(&job.fd);
                // A re-dispatched adoption whose first elephant pass already
                // committed the registry must stay pending: the mark and temp
                // ring remain the crash-recovery source and the old writer is
                // still the pair's only writer until step 5 switches it.
                if (job.committed) {
                    job.phase = .queued;
                    job.retry_at_ns = zigring.monotonicNs() +% adoption_retry_ns;
                    host.log.warn("post-commit snapshot adoption retry failed; keeping pending", .{
                        .ring_idx = host.ring_idx,
                        .host_idx = job.host_idx,
                        .index_idx = job.index_idx,
                        .reason = if (job.failure) |reason| @tagName(reason) else "unknown",
                    });
                    return;
                }
                clearAdoptionMarkFor(host, job);
                job.phase = .failed;
                if (job.slot_held) {
                    host.ctrl.snapshot_slots.at(job.k).status = .idle;
                    host.ctrl.snapshot_slots.release(job.k);
                    job.slot_held = false;
                }
            },
            else => unreachable,
        }
    }

    /// One per-pass pump for adoption work: dispatches queued jobs and
    /// advances pending step-5 switches whenever the old writer is quiet and
    /// the ring resources allow it. Never spins and never pops completions.
    pub fn pumpAdoptions(self: *State, host: Host) void {
        const hosts = host.ctrl.cfg.wal.hosts();
        var host_idx: u32 = 0;
        while (host_idx < hosts) : (host_idx += 1) {
            const idx: u8 = @intCast(host_idx);
            const slot_ptr = host.ctrl.snapshotAdoptionSlot(idx, host.index_idx);
            const job = slot_ptr.* orelse continue;
            switch (job.phase) {
                .queued => {
                    if (zigring.monotonicNs() >= job.retry_at_ns) {
                        _ = self.dispatchAdoption(host, job);
                    }
                },
                .switch_pending => self.advanceAdoptionSwitch(host, job),
                .elephant, .switched, .failed => {},
            }
        }
    }

    /// Step 5 continuation: wait for the old pair writer to become quiet,
    /// adopt the elephant's empty WAL descriptor over temp ring `k`, copy the
    /// temp ring into the pair area, retire the old writer and release the
    /// temp slot. Any failure before the switch keeps the old writer and state
    /// intact and leaves the job pending for a later pass.
    fn advanceAdoptionSwitch(self: *State, host: Host, job: *resources.SnapshotAdoptionJob) void {
        _ = self;
        const pair = wal.areaIndex(job.host_idx, job.index_idx, host.ctrl.cfg.wal.hosts());
        const old_writer = host.ctrl.wal_writers[pair] orelse {
            host.log.warn("snapshot adoption found no old pair writer; retrying later", .{
                .ring_idx = host.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
            });
            return;
        };

        // Kick any filled buffer still waiting for its flush, then wait for
        // both the flush and its completion to drain. A writer with no filled
        // buffer stays quiet through the pump.
        if (!old_writer.flush_in_flight) pumpWalFlush(host, old_writer);
        if (!old_writer.isQuiet()) return;

        if (job.switch_writer == null) {
            const raw_fd = res_handle.borrow(&job.fd);
            const new_writer = host.ctrl.walAdoptWrite(
                job.host_idx,
                job.index_idx,
                job.k,
                job.tag,
                job.wal_path,
                raw_fd,
            ) catch |err| {
                // `walAdoptWrite` owns the descriptor from the call and closes
                // it on failure; drop our handle so it is never closed twice.
                host.ctrl.disownFd(&job.fd);
                host.log.warn("snapshot adoption WAL adopt failed; re-dispatching", .{
                    .ring_idx = host.ring_idx,
                    .host_idx = job.host_idx,
                    .index_idx = job.index_idx,
                    .err = @errorName(err),
                });
                job.phase = .queued;
                job.retry_at_ns = zigring.monotonicNs() +% adoption_retry_ns;
                return;
            };
            host.ctrl.disownFd(&job.fd);
            job.switch_writer = new_writer;
        }

        // The copy and the retirement both require a quiet old writer; a
        // late write before the copy is drained the same way.
        if (!old_writer.flush_in_flight) pumpWalFlush(host, old_writer);
        if (!old_writer.isQuiet()) return;

        if (host.ctrl.test_fail_adoption_pair_copy) {
            host.ctrl.test_fail_adoption_pair_copy = false;
            host.log.warn("snapshot adoption pair-area copy failed; retrying", .{
                .ring_idx = host.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = "InjectedCopyFailure",
            });
            return;
        }
        const area = host.ctrl.copyTempIntoPair(pair, job.k) catch |err| {
            host.log.warn("snapshot adoption pair-area copy failed; retrying", .{
                .ring_idx = host.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            return;
        };
        const new_writer = job.switch_writer.?;
        new_writer.data = area.data;
        new_writer.headers = area.headers;

        if (host.ctrl.wal_writers[pair] != old_writer) return;
        // The pair area now holds the new empty chain; the marker is over and
        // the gate opens only after the retirement below.
        clearAdoptionMarkFor(host, job);
        const old_fd = host.ctrl.retireWalWrite(pair, old_writer, new_writer);
        var closing = old_fd;
        _ = host.ctrl.closeHeld(&closing);

        job.switch_writer = null;
        job.phase = .switched;
        if (job.slot_held) {
            host.ctrl.snapshot_slots.at(job.k).status = .idle;
            host.ctrl.snapshot_slots.release(job.k);
            job.slot_held = false;
        }
    }

    /// Hard shutdown's queued-adoption rule: work that never reached an
    /// elephant is discarded atomically, while an in-flight or
    /// committed-not-switched job is left for process exit/recovery so no
    /// pre-commit crash rule can be violated.
    pub fn abandonAdoptions(self: *State, host: Host) void {
        _ = self;
        const hosts = host.ctrl.cfg.wal.hosts();
        var host_idx: u32 = 0;
        while (host_idx < hosts) : (host_idx += 1) {
            const idx: u8 = @intCast(host_idx);
            const slot_ptr = host.ctrl.snapshotAdoptionSlot(idx, host.index_idx);
            const job = slot_ptr.* orelse continue;
            if (job.phase == .queued) {
                slot_ptr.* = null;
                host.ctrl.releaseSnapshotAdoptionJob(job);
            }
        }
    }

    fn adoptionJobByHandle(host: Host, handle: usize) ?*resources.SnapshotAdoptionJob {
        const hosts = host.ctrl.cfg.wal.hosts();
        var host_idx: u32 = 0;
        while (host_idx < hosts) : (host_idx += 1) {
            const pair = wal.areaIndex(@intCast(host_idx), host.index_idx, hosts);
            if (host.ctrl.snapshot_adoptions[pair]) |job| {
                if (@intFromPtr(job) == handle) return job;
            }
        }
        return null;
    }

    /// The `SnapshotFd` reply's pass: mark, clone, adopt, composite, re-dispatch
    /// (§3.2). One synchronous pass — no front message is processed inside it,
    /// so nothing slips between its steps.
    fn fdPass(self: *State, host: Host, fd: posix.fd_t) void {
        const log = host.log;
        const job = self.procedure orelse {
            // Defensive: the one-procedure invariant makes this unreachable, and
            // the descriptor would leak if it were dropped.
            log.warn("snapshot fd reply without a procedure; closing the descriptor", .{
                .ring_idx = host.ring_idx,
                .fd = fd,
            });
            host.ctrl.closeFd(fd);
            return;
        };

        // The index owns the descriptor from here on; the job is its one owner.
        job.fd = host.ctrl.adoptFd(fd);
        const host_idx = job.host_idx;
        const index_idx = job.index_idx;

        // Step 1: the mark. Publishing after the create reply and before the
        // composite serves widens the guarded window — every crash from here to
        // the swap lands in one of the two restart branches (§3.5).
        host.ctrl.publishAdoptionMark(host_idx, index_idx, job.k, job.tag) catch |err| {
            log.err("snapshot mark publish failed; unwinding", .{
                .ring_idx = host.ring_idx,
                .host_idx = host_idx,
                .index_idx = index_idx,
                .err = @errorName(err),
            });
            self.unwindA(host, job, .{ .mark_published = false, .writer_built = null });
            return;
        };

        // Step 2: the clone. Any hosted pair is a snapshot subject, own or
        // mirror (§1.2). Its state is `Y`, at or ahead of the tag `X`: the pair
        // kept serving, so there is no pin. Rung 3 unwinds quietly.
        job.clone = host.ctrl.cloneIndexState(&host.data_sets[host_idx], job.arena.allocator()) catch |err| {
            log.warn("snapshot clone allocation failed; unwinding", .{
                .ring_idx = host.ring_idx,
                .host_idx = host_idx,
                .index_idx = index_idx,
                .err = @errorName(err),
            });
            self.unwindA(host, job, .{ .mark_published = true, .writer_built = null });
            return;
        };

        job.log = host.ctrl.cloneLogPersisted(host.logs, host_idx, job.arena.allocator()) catch |err| {
            log.warn("snapshot consensus clone allocation failed; unwinding", .{
                .ring_idx = host.ring_idx,
                .host_idx = host_idx,
                .index_idx = index_idx,
                .err = @errorName(err),
            });
            self.unwindA(host, job, .{ .mark_published = true, .writer_built = null });
            return;
        };

        // Step 3: the adopt. Temp ring `k` is minted, the writer opens over the
        // transferred fd, publishes the ordinal-0 terminator carrying `Y` and
        // chains from it. Rung 4 is memory-only.
        const new_writer = host.ctrl.walAdoptWrite(host_idx, index_idx, job.k, job.clone.state, job.wal_path, res_handle.borrow(&job.fd)) catch |err| {
            // The adopt owns the descriptor from the moment it is called and
            // closes it on every failure path, so the job must not hand a stale
            // number to the cleanup elephant.
            host.ctrl.disownFd(&job.fd);
            log.warn("snapshot adopt failed; unwinding", .{
                .ring_idx = host.ring_idx,
                .host_idx = host_idx,
                .index_idx = index_idx,
                .err = @errorName(err),
            });
            self.unwindA(host, job, .{ .mark_published = true, .writer_built = null });
            return;
        };
        // The writer owns the descriptor now.
        host.ctrl.disownFd(&job.fd);

        // Step 4: the composite. The pair's write interface is new-first, then
        // old, for the window's duration; the old writer stays registered.
        const pair = wal.areaIndex(host_idx, index_idx, host.ctrl.cfg.wal.hosts());
        const old_writer = host.ctrl.wal_writers[pair] orelse {
            // No pair writer to fall back to: a bug, and the only rung the
            // design does not name. Tear the new writer down and unwind quietly.
            log.err("snapshot adopt found no pair writer; unwinding", .{
                .ring_idx = host.ring_idx,
                .host_idx = host_idx,
                .index_idx = index_idx,
            });
            host.ctrl.closeWalWrite(null, new_writer);
            self.unwindA(host, job, .{ .mark_published = true, .writer_built = null });
            return;
        };
        self.window = .{
            .new = new_writer,
            .old = old_writer,
            .allocator = host.ctrl.allocator,
        };

        // Step 5: cursor pick 2. A refused push parks in the pending op and the
        // pass ends — the window keeps serving.
        job.phase = .dump_sent;
        self.dispatch(host, .{ .SnapshotDump = .{ .job = @intFromPtr(job) } }, host.ctrl.nextElephantRing());
    }

    /// The tick never queues and never retries: a skip simply ends the pass. The
    /// candidates are every pair this thread hosts — own data set and mirrors
    /// alike — and the metric is the live writer's tracked extent.
    pub fn tickPass(self: *State, host: Host) void {
        self.ticks +%= 1;

        // Rung 10: a stopped thread's files do not grow, and a window or a
        // pending push is one operation already in flight (§1.2, §4). A soft
        // drain suppresses new procedure starts; a running one still finishes.
        if (host.soft_draining) return;
        if (self.serve != .serving) return;
        if (self.procedure != null) return;
        if (self.pending_push != null) return;
        // A local procedure and received adoption both rewrite this index's
        // registry. The guard covers the switched-but-not-yet-installed
        // window too: a local tick there would tag the old data set and could
        // overwrite the committed snapshot line before the install lands.
        if (host.ctrl.snapshotAdoptionBlocksLocalProcedure(host.index_idx)) return;

        const hosts = host.ctrl.cfg.wal.hosts();
        const barrier = host.ctrl.cfg.snapshots.size_barrier.value();
        var best_host: u8 = 0;
        var best_extent: u64 = 0;
        var found = false;
        var host_idx: u32 = 0;
        while (host_idx < hosts) : (host_idx += 1) {
            const idx: u8 = @intCast(host_idx);
            const pair = wal.areaIndex(idx, host.index_idx, hosts);
            const writer = host.ctrl.wal_writers[pair] orelse continue;
            const extent = writer.trackedExtent();
            if (!found or extent > best_extent) {
                found = true;
                best_host = idx;
                best_extent = extent;
            }
        }
        if (!found or best_extent < barrier) return;

        // The tag: the pair's state at this moment, fixed for the procedure (§2.3).
        const tag = host.data_sets[best_host].state;

        // Rung 0: the process-wide limit is the design working, not a failure.
        const k = host.ctrl.snapshot_slots.acquire() catch return;
        const job = host.ctrl.mintSnapshotJob(best_host, host.index_idx, tag, k, host.ring_idx) catch |err| {
            // A quiet unwind-before-start: nothing was dispatched, and the tick
            // retries on its own schedule.
            host.ctrl.snapshot_slots.release(k);
            host.log.warn("snapshot job allocation failed; the tick ends", .{
                .ring_idx = host.ring_idx,
                .host_idx = best_host,
                .err = @errorName(err),
            });
            return;
        };

        host.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
        self.procedure = job;
        self.dispatch(host, .{ .SnapshotCreate = .{ .job = @intFromPtr(job) } }, host.ctrl.nextElephantRing());
    }

    /// Sends one snapshot payload to an elephant ring through the ordinary
    /// `cross_slots` pool (§3.1).
    ///
    /// A refused push never drops and never spins: the slot stays acquired with
    /// its payload written and the loop retries the `MSG_RING` once per pass (§4).
    pub fn dispatch(self: *State, host: Host, payload: cross_task.CrossTask, target_ring_idx: u16) void {
        const slot_idx = host.ctrl.cross_slots.acquire() catch |err| {
            host.log.err("snapshot dispatch found no cross-task slot", .{
                .ring_idx = host.ring_idx,
                .target_ring_idx = target_ring_idx,
                .err = @errorName(err),
            });
            return;
        };
        host.ctrl.cross_slots.at(slot_idx).* = payload;
        host.ring.ring.pushMsgRingFd(
            host.ctrl.rings[target_ring_idx].ring.fd,
            messages.CrossTaskMessageIdx,
            slot_idx,
            .{},
        ) catch |err| switch (err) {
            error.RingFull => {
                self.pending_push = .{ .slot_idx = slot_idx, .target_ring_idx = target_ring_idx };
                return;
            },
            error.Unexpected => {},
        };
        self.resync(host);
    }

    /// Re-captures the ring's WAL stream window after a direct submission (§4).
    ///
    /// The two submission paths share one SQ: a direct `MSG_RING` moves the
    /// ring's tail past the stream's cursor, and the stream's next commit would
    /// rewind it. The window's flushes and the procedure's dispatches both run
    /// on this ring, so the cursors are re-captured as the ring's own.
    pub fn resync(_: *State, host: Host) void {
        host.ring.ring.streamedSQ(&host.ring.sqstream);
    }

    /// Retries the pending push, if any. Called once at the top of every loop
    /// pass: the slot is already acquired and written, so only the `MSG_RING`
    /// repeats.
    pub fn retryPending(self: *State, host: Host) void {
        const pending = self.pending_push orelse return;
        host.ring.ring.pushMsgRingFd(
            host.ctrl.rings[pending.target_ring_idx].ring.fd,
            messages.CrossTaskMessageIdx,
            pending.slot_idx,
            .{},
        ) catch return;
        self.pending_push = null;
        self.resync(host);
    }

    /// A continuation is armed: the pump owns the next step.
    pub fn drainPending(self: *const State) bool {
        return self.drain != null;
    }

    /// The `SnapshotDumped` reply's first half: validate the window and arm the
    /// swap continuation (§3.3). No I/O, and no completion is read here.
    fn beginSwap(self: *State, host: Host) void {
        const log = host.log;
        const job = self.procedure orelse {
            log.warn("snapshot completion without a procedure", .{ .ring_idx = host.ring_idx });
            return;
        };
        if (self.window == null) {
            log.err("snapshot completion found no window; cleaning up", .{
                .ring_idx = host.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
            });
            host.ctrl.snapshot_slots.at(job.k).status = .rollback;
            job.phase = .cleanup_sent;
            self.dispatch(host, .{ .SnapshotCleanup = .{ .job = @intFromPtr(job) } }, host.ctrl.nextElephantRing());
            return;
        }

        self.drain = .swap;
    }

    /// Unwind B's first half (§8): the composite is installed — the dump failed
    /// or its registry line did.
    ///
    /// Validate the window and arm the revert continuation; no completion is
    /// read here. A frozen thread stays frozen: the failed procedure brings no
    /// swap, so no revival is coming (§5, §8 rung 10).
    fn beginRevert(self: *State, host: Host, job: *resources.SnapshotJob) void {
        if (self.window == null) {
            // No window to revert: nothing was installed, but the procedure's
            // files and slot still need their terminal elephant.
            host.ctrl.snapshot_slots.at(job.k).status = .rollback;
            job.phase = .cleanup_sent;
            self.dispatch(host, .{ .SnapshotCleanup = .{ .job = @intFromPtr(job) } }, host.ctrl.nextElephantRing());
            return;
        }

        self.drain = .revert;
    }

    /// The swap's second half, run by the pump once both writers are quiet (§3.4).
    ///
    /// Memory only and unable to fail in its defined steps: the copy, the clear,
    /// the revival and the retirement. Its crash cases are §3.5's table, which
    /// the mark and the copy's idempotence already cover.
    fn finishSwap(self: *State, host: Host) void {
        const log = host.log;
        const job = self.procedure orelse {
            log.warn("snapshot completion without a procedure", .{ .ring_idx = host.ring_idx });
            return;
        };

        const pair = wal.areaIndex(job.host_idx, job.index_idx, host.ctrl.cfg.wal.hosts());
        const window = if (self.window) |*w| w else {
            log.err("snapshot completion found no window; cleaning up", .{
                .ring_idx = host.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
            });
            host.ctrl.snapshot_slots.at(job.k).status = .rollback;
            job.phase = .cleanup_sent;
            self.dispatch(host, .{ .SnapshotCleanup = .{ .job = @intFromPtr(job) } }, host.ctrl.nextElephantRing());
            return;
        };

        // Step 1: the copy of temp ring `k`'s data and header arrays, then the
        // rewire. The areas are geometrically identical, so the surviving writer
        // only changes addresses; its ordinals and cursor continue unchanged.
        const area = host.ctrl.copyTempIntoPair(pair, job.k) catch |err| {
            log.err("snapshot swap copy failed; unwinding", .{
                .ring_idx = host.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            self.drain = .revert;
            return;
        };
        window.new.data = area.data;
        window.new.headers = area.headers;

        // Step 2: the clear. The mark is over; the pair area is the new chain.
        host.ctrl.clearAdoptionMark(job.host_idx, job.index_idx) catch |err| {
            log.err("snapshot mark clear failed", .{
                .ring_idx = host.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
        };

        // Step 3: revival, if the old side had frozen the front (§5). It is
        // computed from live writers only, and the old one is about to retire.
        self.revive(host);

        // Step 4: the retirement and the final close. The old writer is quiet;
        // its descriptor moves to the terminal elephant and the object dies
        // without a close. The index stops dereferencing the job here; the flag
        // clears on `SnapshotDone`.
        const new_writer = window.new;
        const old_writer = window.old;
        job.old_fd = host.ctrl.retireWalWrite(pair, old_writer, new_writer);
        window.pending.deinit(host.ctrl.allocator);
        self.window = null;

        job.phase = .close_sent;
        self.dispatch(host, .{ .SnapshotClose = .{ .job = @intFromPtr(job) } }, host.ctrl.nextElephantRing());
    }

    /// The revert's second half, run by the pump once both writers are quiet
    /// (§3.4). Close the new writer, clear the mark, roll the slot back and
    /// dispatch cleanup.
    fn finishRevert(self: *State, host: Host) void {
        const log = host.log;
        const job = self.procedure orelse {
            log.warn("snapshot failure reply without a procedure", .{ .ring_idx = host.ring_idx });
            return;
        };
        var window = self.window orelse return;
        self.window = null;

        // The retirement is safe precisely because the drain made the writer
        // quiet. The job holds nothing: the adopt took ownership at `fdPass`
        // and the writer is its one owner until now.
        host.ctrl.closeWalWrite(null, window.new);
        window.pending.deinit(host.ctrl.allocator);

        host.ctrl.clearAdoptionMark(job.host_idx, job.index_idx) catch |err| {
            log.err("snapshot mark clear failed", .{
                .ring_idx = host.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
        };

        host.ctrl.snapshot_slots.at(job.k).status = .rollback;
        job.phase = .cleanup_sent;
        self.dispatch(host, .{ .SnapshotCleanup = .{ .job = @intFromPtr(job) } }, host.ctrl.nextElephantRing());
    }

    /// The two writers are quiet, or there is no window: the pump may continue.
    ///
    /// Unlike `flushWriterOnRing`, this does not retire and drop foreign
    /// completions, which mid-service would strand another pair's writer with
    /// its flush flag stuck. At most one flush is ever in flight per writer,
    /// and a parked submission is retried on every pass, so the loop
    /// terminates.
    pub fn drainQuiet(self: *State, host: Host) bool {
        const window = if (self.window) |*w| w else return true;
        retryParkedFlush(host, window.new);
        retryParkedFlush(host, window.old);
        return window.quiet();
    }

    /// Runs the armed continuation: the pump cleared it before the terminal
    /// step, so a completion arriving during the step cannot re-enter it.
    pub fn onDrained(self: *State, host: Host) void {
        const mode = self.drain orelse return;
        self.drain = null;
        switch (mode) {
            .swap => self.finishSwap(host),
            .revert => self.finishRevert(host),
        }
    }

    /// The swap's revival rule (§5): the front reopens iff no **live** writer of
    /// the thread's pairs is faulted.
    ///
    /// The window's old writer is retiring, so it is not part of the live set:
    /// the frozen window's events were written new-first and the registry line
    /// is committed, which is exactly what makes serving safe again. A relapse
    /// after this finds no window and stops terminally. The accept gate stays
    /// closed: it opens once per thread lifetime, so a revived index drains the
    /// sessions it has and takes no new ones until the restart (§6).
    pub fn revive(self: *State, host: Host) void {
        if (self.serve != .frozen) return;

        const retiring = if (self.window) |*window| window.old else null;
        for (host.ctrl.wal_writers) |maybe_writer| {
            const writer = maybe_writer orelse continue;
            if (writer == retiring) continue;
            if (writer.faulted) return;
        }
        self.serve = .serving;
    }

    /// The `wal_flush` arm's window bookkeeping (§5): deliver every event both
    /// sides' flushes have covered. Production ignores the result; the tests
    /// assert it.
    pub fn onFlush(self: *State, host: Host, writer: *wal.WalWriteFile) void {
        _ = host;
        if (self.window) |*window| _ = window.noteFlush(writer);
    }

    /// The `wal_flush` arm's fault consequence (§5).
    ///
    /// A fault on the window's old side freezes the front: the migration can
    /// still finish on the new file, and the swap revives the thread. Everything
    /// else is the landed rule unchanged — a new-side fault, or any fault
    /// outside a window, stops the thread, and a relapse after revival finds
    /// `window == null` and stops terminally.
    pub fn onWriterFault(self: *State, host: Host, writer: *wal.WalWriteFile) void {
        if (!writer.faulted) return;

        if (self.window) |*window| {
            if (writer == window.old and self.serve != .stopped) {
                self.serve = .frozen;
                closeAcceptGate(host);
                host.log.warn("the window's old WAL faulted; the front is frozen", .{
                    .ring_idx = host.ring_idx,
                    .host_idx = writer.host_idx,
                    .index_idx = writer.index_idx,
                });
                return;
            }
        }

        self.serve = .stopped;
        closeAcceptGate(host);
        host.log.err("wal flush failed; the thread stops taking front work", .{
            .ring_idx = host.ring_idx,
            .host_idx = writer.host_idx,
            .index_idx = writer.index_idx,
        });
    }

    /// A read walk's terminal `IO` fault: the stop's second trigger (§5).
    pub fn onReadFault(self: *State, host: Host) void {
        self.serve = .stopped;
        closeAcceptGate(host);
    }

    /// A fatal consensus WAL refusal (`WalFaulted`, `WalGap`, an invalid
    /// record, or any other non-transient refusal): the durability chain can
    /// no longer be trusted, so the thread follows the terminal snapshot WAL
    /// policy and stops serving instead of dropping records silently.
    pub fn onConsensusFault(self: *State, host: Host, err: wal.WalError) void {
        if (self.serve == .stopped) return;
        self.serve = .stopped;
        closeAcceptGate(host);
        host.log.err("consensus WAL refused fatally; the thread stops serving", .{
            .ring_idx = host.ring_idx,
            .index_idx = host.index_idx,
            .err = @errorName(err),
        });
    }

    /// Classifies a composite write's refusal (§5, §6).
    ///
    /// In a window, the old side's `WalFull` is exactly "cannot serve into the
    /// fallback" and freezes the front — the swap retires the old file shortly,
    /// so the freeze is brief. A fault on the new side is the ordinary terminal
    /// stop. `RecordTooLarge` and `WalGap` are protocol answers, never triggers,
    /// and pure submission backpressure parks in the pending op instead of
    /// returning.
    pub fn onWriteError(self: *State, host: Host, err: wal.WalError) void {
        if (err != error.WalFull and err != error.WalFaulted) return;

        const window = if (self.window) |*w| w else {
            if (err == error.WalFaulted) {
                self.serve = .stopped;
                closeAcceptGate(host);
            }
            return;
        };
        if (self.serve == .stopped) return;

        if (window.failed_side == .old) {
            self.serve = .frozen;
            closeAcceptGate(host);
            host.log.warn("the window's old side refused; the front is frozen", .{
                .ring_idx = host.ring_idx,
                .err = @errorName(err),
            });
            return;
        }

        if (err == error.WalFaulted) {
            self.serve = .stopped;
            closeAcceptGate(host);
            host.log.err("the window's new side faulted; the thread stops", .{
                .ring_idx = host.ring_idx,
            });
        }
    }

    /// Unwind A (§8): the pre-composite rungs — create failure, clone
    /// allocation, adopt allocation.
    ///
    /// Memory only: a half-built writer object is destroyed (the adopt's failure
    /// path has already closed the descriptor it was handed) and the mark, if it
    /// was published, is cleared. The cleanup elephant owns the files, the
    /// descriptor and the slot from the dispatch on.
    pub fn unwindA(self: *State, host: Host, job: *resources.SnapshotJob, opts: UnwindOpts) void {
        if (opts.writer_built) |writer| host.ctrl.releaseWalWrite(writer);

        if (opts.mark_published) {
            host.ctrl.clearAdoptionMark(job.host_idx, job.index_idx) catch |err| {
                host.log.err("snapshot mark clear failed", .{
                    .ring_idx = host.ring_idx,
                    .host_idx = job.host_idx,
                    .index_idx = job.index_idx,
                    .err = @errorName(err),
                });
            };
        }

        host.ctrl.snapshot_slots.at(job.k).status = .rollback;
        job.phase = .cleanup_sent;
        self.dispatch(host, .{ .SnapshotCleanup = .{ .job = @intFromPtr(job) } }, host.ctrl.nextElephantRing());
    }
};

/// The pre-composite unwind's inputs: whether the mark was already published
/// and whether a writer object was built before the failure.
const UnwindOpts = struct {
    mark_published: bool,
    writer_built: ?*wal.WalWriteFile,
};

/// The elephant-side half of the snapshot procedure: the file work behind the
/// four requests and the terminal replies. It owns no resource; every field is
/// borrowed from the controller that the elephant thread was started with.
pub const Elephant = struct {
    ctrl: *resources.Controller,
    log: *logging.Logger,
    ring_idx: u16,

    /// True iff `task` is a snapshot variant handled or deliberately warned
    /// about by this actor; false leaves it to the loop's ordinary arms.
    pub fn handle(self: *Elephant, task: cross_task.CrossTask) bool {
        switch (task) {
            .SnapshotCreate => |request| self.createSnapshot(jobOf(request.job)),
            .SnapshotDump => |request| self.dumpSnapshot(jobOf(request.job)),
            .SnapshotCleanup => |request| self.cleanupSnapshot(jobOf(request.job)),
            .SnapshotClose => |request| self.closeSnapshot(jobOf(request.job)),
            .SnapshotAdopt => |request| self.adoptSnapshot(adoptJobOf(request.job)),
            .SnapshotFd, .SnapshotCreateFailed, .SnapshotDumped, .SnapshotDumpFailed, .SnapshotAbandon, .SnapshotDone, .SnapshotAdopted, .SnapshotAdoptFailed => {
                self.log.warn("elephant read a snapshot reply it does not handle", .{ .ring_idx = self.ring_idx });
            },
            .ServerSocket, .ClientLink, .PeerLink, .PeerServerSocket => return false,
            .CompensationRequest, .CompensationLink, .CompensationLinkFailed => return false,
        }
        return true;
    }

    /// F1: creates the new WAL file under its final name.
    ///
    /// The truncate is load-bearing: a same-tag retry would otherwise reopen a
    /// file holding the failed attempt's flushed prefix, and that stale prefix
    /// would survive the walk as if it were content. One `fdatasync` before the
    /// reply makes the empty length durable.
    pub fn createSnapshot(self: *Elephant, job: *resources.SnapshotJob) void {
        const ctrl = self.ctrl;
        const log = self.log;

        ctrl.ensureIndexDir(job.index_idx) catch |err| {
            log.err("snapshot create failed: the index directory is unavailable", .{
                .ring_idx = job.ring_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            self.replyTo(job.ring_idx, .{ .SnapshotCreateFailed = .{} });
            return;
        };

        job.fd = ctrl.openSnapshotWal(job.wal_path) catch |err| {
            log.err("snapshot create failed", .{
                .ring_idx = job.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            self.replyTo(job.ring_idx, .{ .SnapshotCreateFailed = .{} });
            return;
        };

        // The reply is the handover: the index receives the number and the job
        // keeps nothing. `take` is exact because a reply cannot fail.
        const wire = ctrl.takeFd(&job.fd);
        self.replyTo(job.ring_idx, .{ .SnapshotFd = .{ .fd = wire } });
    }

    /// F2: dumps the clone, commits the registry line, and answers.
    ///
    /// The clone's arena reset releases the clone and the dump bytes on every
    /// path. A dump failure answers `SnapshotDumpFailed`; a registry failure
    /// answers `SnapshotAbandon`; a corrupt registry is the runtime fatality,
    /// requested before any abandon, and gets no reply because the process is
    /// coming down.
    pub fn dumpSnapshot(self: *Elephant, job: *resources.SnapshotJob) void {
        const ctrl = self.ctrl;
        const log = self.log;

        const state_y = job.clone.state;

        const written = self.writeSnapshotFile(job);
        _ = job.arena.reset(.free_all);

        written catch |err| {
            log.err("snapshot dump failed", .{
                .ring_idx = job.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            self.replyTo(job.ring_idx, .{ .SnapshotDumpFailed = .{} });
            return;
        };

        ctrl.rewriteRegistry(job.index_idx, .{
            .host_idx = job.host_idx,
            .snapshot_path = job.snapshot_path,
            .wal_path = job.wal_path,
            .state = state_y,
        }) catch |err| switch (err) {
            error.RegistryCorrupt => {
                const rendered = ctrl.registryPath(job.index_idx) catch null;
                defer if (rendered) |path| ctrl.allocator.free(path);
                const registry_path: []const u8 = rendered orelse "<unavailable>";
                log.err("snapshot registry is corrupt; requesting a process stop", .{
                    .ring_idx = self.ring_idx,
                    .index_idx = job.index_idx,
                    .registry_path = registry_path,
                });
                self.requestProcessStop();
                return;
            },
            else => {
                log.err("snapshot registry rewrite failed; abandoning", .{
                    .ring_idx = job.ring_idx,
                    .host_idx = job.host_idx,
                    .index_idx = job.index_idx,
                    .err = @errorName(err),
                });
                self.replyTo(job.ring_idx, .{ .SnapshotAbandon = .{} });
                return;
            },
        };

        self.replyTo(job.ring_idx, .{ .SnapshotDumped = .{} });
    }

    /// Durable adoption of a received snapshot dump through an elephant:
    /// (1) write the dump to the local snapshot leaf with truncate/write/
    /// fdatasync; (2) create/truncate the local tagged WAL empty with
    /// fdatasync and keep its descriptor, then mint temp ring `k` and publish
    /// the pair adoption mark so a post-commit crash can finish the pair copy
    /// forward; (3) rewrite the registry line with state `Y` and the new paths
    /// (pending/fdatasync/rename), the commit point. Ordinary I/O failures
    /// reply `SnapshotAdoptFailed` with the mapped reason; a corrupt registry
    /// follows the existing process-stop fatality and gets no reply.
    pub fn adoptSnapshot(self: *Elephant, job: *resources.SnapshotAdoptionJob) void {
        const ctrl = self.ctrl;
        const log = self.log;

        ctrl.ensureIndexDir(job.index_idx) catch |err| {
            log.err("snapshot adoption failed: index directory unavailable", .{
                .ring_idx = job.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            self.failAdoption(job, .snapshot_write_failed);
            return;
        };

        if (ctrl.test_fail_adoption_step == .snapshot_write) {
            self.failAdoption(job, .snapshot_write_failed);
            return;
        }
        ctrl.writeSnapshotDump(job.snapshot_path, job.dump) catch |err| {
            log.err("snapshot adoption dump write failed", .{
                .ring_idx = job.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            self.failAdoption(job, .snapshot_write_failed);
            return;
        };
        if (ctrl.test_fail_adoption_step == .after_snapshot_write) {
            self.failAdoption(job, .wal_create_failed);
            return;
        }

        if (ctrl.test_fail_adoption_step == .wal_create) {
            self.failAdoption(job, .wal_create_failed);
            return;
        }
        job.fd = ctrl.openSnapshotWal(job.wal_path) catch |err| {
            log.err("snapshot adoption WAL create failed", .{
                .ring_idx = job.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            self.failAdoption(job, .wal_create_failed);
            return;
        };
        // The adoption mark and its minted empty temp ring go down before the
        // registry commit: a crash after the commit then finishes the pair
        // copy forward even if the old battery still holds a live tail.
        ctrl.prepareAdoptionMark(job.host_idx, job.index_idx, job.k, job.tag) catch |err| {
            _ = ctrl.closeHeld(&job.fd);
            log.err("snapshot adoption mark preparation failed", .{
                .ring_idx = job.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            self.failAdoption(job, .wal_create_failed);
            return;
        };
        job.mark_published = true;

        if (ctrl.test_fail_adoption_step == .after_wal_create) {
            _ = ctrl.closeHeld(&job.fd);
            self.failAdoption(job, .registry_rewrite_failed);
            return;
        }

        if (ctrl.test_fail_adoption_step == .registry_rewrite) {
            _ = ctrl.closeHeld(&job.fd);
            self.failAdoption(job, .registry_rewrite_failed);
            return;
        }
        ctrl.rewriteRegistry(job.index_idx, .{
            .host_idx = job.host_idx,
            .snapshot_path = job.snapshot_path,
            .wal_path = job.wal_path,
            .state = job.tag,
        }) catch |err| switch (err) {
            error.RegistryCorrupt => {
                _ = ctrl.closeHeld(&job.fd);
                self.clearUncommittedAdoptionMark(job);
                const rendered = ctrl.registryPath(job.index_idx) catch null;
                defer if (rendered) |path| ctrl.allocator.free(path);
                const registry_path: []const u8 = rendered orelse "<unavailable>";
                log.err("snapshot adoption registry is corrupt; requesting a process stop", .{
                    .ring_idx = self.ring_idx,
                    .index_idx = job.index_idx,
                    .registry_path = registry_path,
                });
                self.requestProcessStop();
                return;
            },
            else => {
                _ = ctrl.closeHeld(&job.fd);
                log.err("snapshot adoption registry rewrite failed", .{
                    .ring_idx = job.ring_idx,
                    .host_idx = job.host_idx,
                    .index_idx = job.index_idx,
                    .err = @errorName(err),
                });
                self.failAdoption(job, .registry_rewrite_failed);
                return;
            },
        };

        job.committed = true;
        job.failure = null;
        self.replyTo(job.ring_idx, .{ .SnapshotAdopted = .{ .job = @intFromPtr(job) } });
    }

    /// Clears an adoption mark that belongs to a never-committed attempt. A
    /// re-dispatched attempt after the registry commit keeps its mark: the
    /// committed registry line and the minted temp ring are the crash source.
    fn clearUncommittedAdoptionMark(self: *Elephant, job: *resources.SnapshotAdoptionJob) void {
        if (job.committed or !job.mark_published) return;
        self.ctrl.clearAdoptionMark(job.host_idx, job.index_idx) catch |err| {
            self.log.warn("snapshot adoption mark clear failed", .{
                .ring_idx = job.ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @errorName(err),
            });
            return;
        };
        job.mark_published = false;
    }

    fn failAdoption(self: *Elephant, job: *resources.SnapshotAdoptionJob, reason: resources.AdoptionFailure) void {
        self.clearUncommittedAdoptionMark(job);
        job.failure = reason;
        self.replyTo(job.ring_idx, .{ .SnapshotAdoptFailed = .{ .job = @intFromPtr(job) } });
    }

    /// F3: the success path's terminal elephant.
    ///
    /// The old descriptor's close is hygiene, not durability: both modes are
    /// deliberately buffered, so a refused close is a warning and the
    /// procedure still finishes. The slot returns to the pool and the job shell
    /// dies here; the index clears its in-flight flag on the `SnapshotDone`
    /// reply.
    pub fn closeSnapshot(self: *Elephant, job: *resources.SnapshotJob) void {
        const ctrl = self.ctrl;
        const log = self.log;
        const ring_idx = job.ring_idx;
        const k = job.k;

        const errno = ctrl.closeHeld(&job.old_fd);
        if (errno != .SUCCESS) {
            log.warn("snapshot final close failed", .{
                .ring_idx = ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .err = @tagName(errno),
            });
        }

        ctrl.snapshot_slots.at(k).status = .idle;
        ctrl.snapshot_slots.release(k);
        ctrl.releaseSnapshotJob(job);
        self.replyTo(ring_idx, .{ .SnapshotDone = .{} });
    }

    /// F3: the failure path's terminal elephant (design §8).
    ///
    /// Unlinks both files best effort, closes any descriptor still held, clears
    /// the slot and releases it, then destroys the job shell and answers
    /// `SnapshotDone`. Absent files are success: the create-failure rung has
    /// none.
    pub fn cleanupSnapshot(self: *Elephant, job: *resources.SnapshotJob) void {
        const ctrl = self.ctrl;
        const log = self.log;
        const ring_idx = job.ring_idx;
        const k = job.k;

        self.unlinkBestEffort(job.wal_path, job, "wal");
        self.unlinkBestEffort(job.snapshot_path, job, "snapshot");

        _ = ctrl.closeHeld(&job.fd);
        _ = ctrl.closeHeld(&job.old_fd);

        if (ctrl.snapshot_slots.at(k).status != .rollback) {
            log.warn("snapshot cleanup arrived with a non-rollback slot status", .{
                .ring_idx = ring_idx,
                .host_idx = job.host_idx,
                .index_idx = job.index_idx,
                .status = @tagName(ctrl.snapshot_slots.at(k).status),
            });
        }
        ctrl.snapshot_slots.at(k).status = .idle;
        ctrl.snapshot_slots.release(k);
        ctrl.releaseSnapshotJob(job);
        self.replyTo(ring_idx, .{ .SnapshotDone = .{} });
    }

    fn jobOf(ptr: usize) *resources.SnapshotJob {
        return @ptrFromInt(ptr);
    }

    fn adoptJobOf(ptr: usize) *resources.SnapshotAdoptionJob {
        return @ptrFromInt(ptr);
    }

    fn writeSnapshotFile(self: *Elephant, job: *resources.SnapshotJob) !void {
        var out: std.ArrayList(u8) = .empty;
        try self.ctrl.dumpIndexState(&job.clone, &job.log, &out);
        try self.ctrl.writeSnapshotDump(job.snapshot_path, out.items);
    }

    fn unlinkBestEffort(
        self: *Elephant,
        path: [:0]const u8,
        job: *resources.SnapshotJob,
        kind: []const u8,
    ) void {
        const errno = self.ctrl.unlinkFile(path);
        if (errno == .SUCCESS or errno == .NOENT) return;
        self.log.warn("snapshot cleanup could not unlink a file", .{
            .ring_idx = job.ring_idx,
            .host_idx = job.host_idx,
            .index_idx = job.index_idx,
            .leaf = kind,
            .err = @tagName(errno),
        });
    }

    /// The runtime fatality of a corrupt registry (design §2.4, §8 rung 6). The
    /// request rides the init ring; with an invalid line there is no torn
    /// append that could have produced it, so no reply to the index follows.
    fn requestProcessStop(self: *Elephant) void {
        self.log.err("snapshot procedure requests a process stop", .{ .ring_idx = self.ring_idx });
        while (true) {
            self.ctrl.init_ring.ring.pushMsgRingFd(
                self.ctrl.init_ring.ring.fd,
                messages.ProcessStopRequestIdx,
                self.ring_idx,
                .{},
            ) catch |err| switch (err) {
                error.RingFull => {
                    std.atomic.spinLoopHint();
                    continue;
                },
                error.Unexpected => {},
            };
            return;
        }
    }

    /// One reply on the requesting index thread's ring. The slot is acquired
    /// once and its payload written once; only a refused `MSG_RING` spins
    /// (elephants may spin; a full SQ is retried in place).
    fn replyTo(self: *Elephant, ring_idx: u16, payload: cross_task.CrossTask) void {
        const ctrl = self.ctrl;

        var slot_idx: u32 = undefined;
        while (true) {
            slot_idx = ctrl.cross_slots.acquire() catch {
                std.atomic.spinLoopHint();
                continue;
            };
            break;
        }
        ctrl.cross_slots.at(slot_idx).* = payload;

        while (true) {
            ctrl.rings[ring_idx].ring.pushMsgRingFd(
                ctrl.rings[ring_idx].ring.fd,
                messages.CrossTaskMessageIdx,
                slot_idx,
                .{},
            ) catch |err| switch (err) {
                error.RingFull => {
                    std.atomic.spinLoopHint();
                    continue;
                },
                error.Unexpected => {},
            };
            return;
        }
    }
};

/// Submits one flush run of `writer` through `ring`, or parks it when the
/// ring cannot take it. The caller is the single owner of this ring path.
fn pumpWalFlushOnRing(ring: *resources.RingStuff, writer: *wal.WalWriteFile) void {
    const op = writer.nextFlush() orelse return;
    const task_idx = ring.slots.add(.{ .wal_flush = .{ .writer = writer } }) catch {
        writer.parkFlush();
        return;
    };
    ring.sqstream.pushWriteOffset(
        res_handle.borrow(&writer.fd),
        task_idx,
        op.offset,
        op.data.ptr,
        op.data.len,
        .{},
        std.os.linux.RWF.DSYNC,
    ) orelse {
        ring.slots.del(task_idx);
        writer.parkFlush();
        return;
    };
    ring.sqstream.commit() catch {
        ring.slots.del(task_idx);
        writer.fault(.IO);
        return;
    };
}

/// Submits one flush run of `writer` through the host's ring.
pub fn pumpWalFlush(host: Host, writer: *wal.WalWriteFile) void {
    pumpWalFlushOnRing(host.ring, writer);
}

/// Retries a submission backpressure parked through the host's ring.
fn retryParkedFlush(host: Host, writer: *wal.WalWriteFile) void {
    if (writer.flush_pending and !writer.flush_in_flight) pumpWalFlush(host, writer);
}

/// Runs one writer's flushes synchronously on a ring until it is quiet:
/// foreign completions retire their slots, and its own feed `onFlushDone`.
pub fn flushWriterOnRing(ring: *resources.RingStuff, writer: *wal.WalWriteFile) void {
    while (true) {
        if (!writer.flush_in_flight) {
            pumpWalFlushOnRing(ring, writer);
            if (writer.isQuiet()) return;
        }
        const cqe = ring.ring.popCQE() orelse {
            ring.ring.park();
            continue;
        };
        const ctx = ring.slots.get(cqe.taskIdx());
        ring.slots.del(cqe.taskIdx());
        if (ctx) |task| switch (task) {
            .wal_flush => |flush| if (flush.writer == writer) {
                if (cqe.res < 0) {
                    writer.onFlushDone(.{ .err = cqe.errno() });
                } else {
                    writer.onFlushDone(.{ .ok = @intCast(cqe.res) });
                }
            },
            else => {},
        };
    }
}

/// Arms the repeating snapshot ticker (§1.1): one timeout CQE per period,
/// armed once. The kernel reads the spec asynchronously, so it lives in the
/// ring's own storage; a failed arm disables snapshots on this thread only, and
/// the thread keeps serving.
pub fn armTicker(host: Host) void {
    // A soft-draining thread never starts a new procedure from the ticker.
    if (host.soft_draining) return;
    const ring = host.ring;
    ring.tick_spec = .{
        .sec = @intCast(@divExact(host.ctrl.cfg.snapshots.interval.value(), std.time.ns_per_s)),
        .nsec = 0,
    };
    ring.ring.pushTicker(messages.SnapshotTickIdx, &ring.tick_spec, 0, .{}) catch |err| {
        host.log.err("snapshot ticker arm failed; snapshots disabled on this thread", .{
            .ring_idx = host.ring_idx,
            .err = @errorName(err),
        });
    };
    // The arm is a direct submission like the INITIALIZED report: re-capture
    // the stream window before the loop's first flush uses it.
    ring.ring.streamedSQ(&ring.sqstream);
}

/// The startup replay's consumer: the record's state becomes `st.state` before
/// the op is applied, which is `applyIndexOp`'s contract.
const StartupReplay = struct {
    ctrl: *resources.Controller,
    st: *state.IndexState,

    fn applyRecord(self: *StartupReplay, state_idx: u128, op: []const u8) anyerror!void {
        self.st.state = state_idx;
        _ = try self.ctrl.applyIndexOp(self.st, .{ .create = .{ .compensator = "marker", .payload = op } });
    }
};

fn armReadOnRing(ring: *resources.RingStuff, process: *wal.FileReadProcess, request: wal.FileReadProcess.Request) !void {
    const task_idx = ring.slots.add(.{ .file_read = .{
        .file_process = process,
        .offset = request.offset,
        .buf = request.dst,
    } }) catch return error.NoFreeSlots;

    if (ring.sqstream.pushReadOffset(process.file.fd, task_idx, request.offset, request.dst, .{}) == null) {
        ring.slots.del(task_idx);
        return error.RingFull;
    }
    ring.sqstream.commit() catch |err| {
        ring.slots.del(task_idx);
        return err;
    };
}

fn readBlockOnRing(ring: *resources.RingStuff, process: *wal.FileReadProcess, request: wal.FileReadProcess.Request) !usize {
    while (true) {
        armReadOnRing(ring, process, request) catch |err| switch (err) {
            error.RingFull => {
                try ring.sqstream.commit();
                continue;
            },
            else => return err,
        };
        break;
    }

    while (true) {
        const cqe = ring.ring.popCQE() orelse {
            ring.ring.park();
            continue;
        };
        const mine = if (ring.slots.get(cqe.taskIdx())) |ctx| switch (ctx) {
            .file_read => |read| read.file_process == process,
            else => false,
        } else false;
        ring.slots.del(cqe.taskIdx());
        if (!mine) continue;
        if (cqe.res < 0) return error.IO;
        return @intCast(cqe.res);
    }
}

/// Whether startup recovery found durable prior state for one index thread.
/// Runtime-only and aggregated across host pairs; never serialized or added
/// to any on-disk format. Durable prior state is a winning snapshot/registry,
/// recovered nonzero `state`, active sessions, replay queue, terminal, or
/// chains.
pub const RecoveryOutcome = struct {
    durable_prior_state: bool = false,

    /// A winning snapshot/registry pair exists, which is durable prior state
    /// by itself even when the recovered data set is otherwise empty.
    pub fn noteWinningSnapshot(self: *RecoveryOutcome) void {
        self.durable_prior_state = true;
    }

    /// Tagged consensus WAL entries recovered without a snapshot/registry
    /// line also count as durable prior state: the records and verdicts are
    /// replayed through `IndexLogic.recover(tails)` before startup proceeds.
    pub fn noteConsensusWal(self: *RecoveryOutcome) void {
        self.durable_prior_state = true;
    }

    /// Folds one recovered pair into the aggregated outcome. A winning
    /// snapshot/registry counts, as do any of the recovered durable fields or
    /// consensus-isolation structures. Idempotent; once true it stays true.
    pub fn observePair(
        self: *RecoveryOutcome,
        winning_snapshot: bool,
        st: *const state.IndexState,
        logs: []const state.Log,
    ) void {
        if (winning_snapshot or
            st.state != 0 or
            st.sessions.count() != 0 or
            st.replay_queue.count() != 0 or
            st.order.len() != 0 or
            st.terminal != 0)
        {
            self.durable_prior_state = true;
            return;
        }
        for (logs) |*log| {
            if (log.registry.count() != 0 or log.chains.count() != 0) {
                self.durable_prior_state = true;
                return;
            }
        }
    }
};

/// One pair's cold startup sequence (designs/SNAPSHOTS.md §7.1), in the
/// pinned order: the adoption rule before any open, the registry's last line,
/// the snapshot, the writer, the bring-tail, the replay.
///
/// The registry's `error.RegistryCorrupt` is returned unchanged so the wiring
/// can turn it into the process fatality and tests can assert the error; a
/// missing or otherwise unreadable registry starts the pair empty (§7.3).
///
/// The replay floor is the snapshot's base state — the registry line's
/// `"state"` key — not the walked head: the walk lands on the *last* record,
/// and the records a restart must apply are exactly the ones between the
/// snapshot and that head. The replay moves `st.state` through each of them, so
/// the pair ends at the walked head.
pub fn recoverPair(
    ctrl: *resources.Controller,
    ring: *resources.RingStuff,
    log: *logging.Logger,
    index_idx: u16,
    host_idx: u8,
    st: *state.IndexState,
) !void {
    return recoverPairInto(ctrl, ring, log, index_idx, host_idx, st, &.{});
}

/// The same cold startup sequence, with the thread's consensus replicas. The
/// snapshot's consensus sections are installed into `logs` before they are
/// released; an empty slice keeps them out, which is what a thread without a
/// consensus driver does.
pub fn recoverPairInto(
    ctrl: *resources.Controller,
    ring: *resources.RingStuff,
    log: *logging.Logger,
    index_idx: u16,
    host_idx: u8,
    st: *state.IndexState,
    logs: []state.Log,
) !void {
    return recoverPairIntoWithOutcome(ctrl, ring, log, index_idx, host_idx, st, logs, null);
}

/// The same recovery sequence while folding durable-prior-state detection into
/// `outcome`. Passing a shared `RecoveryOutcome` aggregates every host pair of
/// an index thread. `outcome` may be null for callers that do not need it.
pub fn recoverPairIntoWithOutcome(
    ctrl: *resources.Controller,
    ring: *resources.RingStuff,
    log: *logging.Logger,
    index_idx: u16,
    host_idx: u8,
    st: *state.IndexState,
    logs: []state.Log,
    outcome: ?*RecoveryOutcome,
) !void {
    var arena = std.heap.ArenaAllocator.init(ctrl.allocator);
    defer arena.deinit();
    _ = try recoverPairIntoWithOutcomeAndTails(
        ctrl,
        ring,
        log,
        index_idx,
        host_idx,
        st,
        logs,
        outcome,
        arena.allocator(),
    );
}

/// Reads one pair WAL and builds its consensus recovery tail when any tagged
/// entry is present. Untagged legacy records return null so callers keep the
/// existing legacy replay path. The caller owns the tail's record bodies
/// through `allocator`.
fn readConsensusTailFromTag(
    ctrl: *resources.Controller,
    ring: *resources.RingStuff,
    host_idx: u8,
    index_idx: u16,
    tag: u128,
    wal_path: []const u8,
    applied: u128,
    allocator: std.mem.Allocator,
) !?consensus_driver.RecoveryTail {
    // Startup opens the active leaf through its exact path so the shmem tail
    // overlay runs before the read (designs/wal-treatment.md §3).
    const reader = try ctrl.walOpenReadStartup(host_idx, index_idx, tag, wal_path);
    defer ctrl.walCloseRead(reader);

    // Read the whole current WAL: tagged consensus recovery does not seek by
    // the snapshot state, because the outer WAL key is a chain revision while
    // each tagged entry carries its own canonical slice.
    var builder = ConsensusTailBuilder.init(allocator, host_idx);
    defer builder.deinit();
    var saw_consensus = false;

    const process = try reader.beginRead(ctrl.allocator, .read_all);
    defer reader.endRead(ctrl.allocator, process);
    var pending = try process.advance();
    while (!process.done) {
        if (pending) |request| {
            const file_bytes = try readBlockOnRing(ring, process, request);
            process.consume(file_bytes);
            pending = null;
        }
        while (try process.nextRecord()) |record| {
            switch (try wal.decodeEntry(record.op)) {
                .legacy => {},
                .consensus => |item| {
                    saw_consensus = true;
                    try builder.observe(item);
                },
            }
        }
        if (process.done) break;
        pending = try process.advance();
    }

    if (!saw_consensus) return null;
    return try builder.finish(applied);
}

/// Opens the pair's current WAL writer, creating the empty tag-0 leaf and
/// minting the pair area when no snapshot/registry line exists yet. The
/// on-disk naming and WAL frame layout are the existing ones; this only lets
/// consensus persistence start on a fresh clustered pair.
fn openOrCreateConsensusPairWriter(
    ctrl: *resources.Controller,
    host_idx: u8,
    index_idx: u16,
    tag: u128,
) ![:0]u8 {
    const dir = try ctrl.indexDirPath(index_idx);
    defer ctrl.allocator.free(dir);
    const path = try wal.walPath(ctrl.allocator, dir, host_idx, index_idx, tag);
    errdefer ctrl.allocator.free(path);

    if (ctrl.walOpenWrite(host_idx, index_idx, tag)) |_| {
        return path;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    try ctrl.ensureIndexDir(index_idx);
    var held = try ctrl.openSnapshotWal(path);
    _ = ctrl.closeHeld(&held);

    const area = try ctrl.walArea(wal.areaIndex(host_idx, index_idx, ctrl.cfg.wal.hosts()));
    wal.mintArea(area, ctrl.cfg.wal.buffers(), ctrl.cfg.wal.lba(), tag, wal.modeOf(ctrl.cfg.wal));

    _ = try ctrl.walOpenWrite(host_idx, index_idx, tag);
    return path;
}

/// The same recovery sequence plus the pair's consensus recovery tail when
/// the current WAL contains tagged consensus entries. A tagged WAL keeps the
/// snapshot base in `st.state` instead of assigning the walked writer head;
/// the tail is returned for the caller's single `IndexLogic.recover(tails)`
/// call after every pair has loaded. An untagged WAL replays through the
/// legacy `StartupReplay` path and returns null.
///
/// The returned tail's record bodies are owned by `allocator` until the caller
/// finishes recovery; snapshot bytes and the registry format are unchanged.
/// In `shmem`, the winning leaf's writer and startup reader restore that file's
/// sub-LBA tail into the battery before `walk`/`beginRead`, and the writer takes
/// the verified file parse as its frontier fallback when the battery is empty
/// (designs/wal-treatment.md §§3, 5).
pub fn recoverPairIntoWithOutcomeAndTails(
    ctrl: *resources.Controller,
    ring: *resources.RingStuff,
    log: *logging.Logger,
    index_idx: u16,
    host_idx: u8,
    st: *state.IndexState,
    logs: []state.Log,
    outcome: ?*RecoveryOutcome,
    allocator: std.mem.Allocator,
) !?consensus_driver.RecoveryTail {
    // The INITIALIZED report left through a direct submission and moved the
    // ring's tail past the stream window captured at ring creation. Re-capture
    // it before this pair's first flush or read goes through the window.
    ring.ring.streamedSQ(&ring.sqstream);

    const adoption = ctrl.runAdoptionRule(host_idx, index_idx) catch |err| switch (err) {
        error.RegistryCorrupt => return error.RegistryCorrupt,
        else => {
            log.warn("index recovery could not read the registry; starting the pair empty", .{
                .index_idx = index_idx,
                .host_idx = host_idx,
                .err = @errorName(err),
            });
            st.state = 0;
            return null;
        },
    };

    const entries = ctrl.loadRegistry(index_idx) catch |err| switch (err) {
        error.RegistryCorrupt => return error.RegistryCorrupt,
        else => {
            log.warn("index recovery could not read the registry; starting the pair empty", .{
                .index_idx = index_idx,
                .host_idx = host_idx,
                .err = @errorName(err),
            });
            st.state = 0;
            return null;
        },
    };
    defer if (entries) |list| ctrl.freeRegistry(list);

    const entry = if (entries) |list| resources.Controller.lastLineFor(list, host_idx) else null;
    const winning = entry orelse {
        log.warn("no registry line names the pair; starting it empty", .{
            .index_idx = index_idx,
            .host_idx = host_idx,
        });
        st.state = 0;
        // With a consensus driver present, a fresh clustered pair still owns
        // its tag-0 pair WAL so accepted records and verdicts survive a
        // whole-shard restart before the first snapshot rotation.
        if (logs.len != 0) {
            const fresh_tag: u128 = 0;
            const fresh_wal_path = try openOrCreateConsensusPairWriter(ctrl, host_idx, index_idx, fresh_tag);
            defer ctrl.allocator.free(fresh_wal_path);
            if (try readConsensusTailFromTag(
                ctrl,
                ring,
                host_idx,
                index_idx,
                fresh_tag,
                fresh_wal_path,
                0,
                allocator,
            )) |tail| {
                // Durable prior state for the restart machine comes from this
                // host's own log; mirror-only records still recover into the
                // mirrors but do not make an otherwise empty own data set
                // claim prior state.
                if (outcome) |o| {
                    if (host_idx == ctrl.cfg.host_index) o.noteConsensusWal();
                }
                return tail;
            }
        }
        return null;
    };
    if (outcome) |o| o.noteWinningSnapshot();

    // The snapshot: the whole dump, loaded into a fresh state that replaces
    // the thread's empty placeholder (§7.1 step 3).
    const snapshot_bytes = try ctrl.readWholeFile(winning.snapshot_path);
    defer ctrl.allocator.free(snapshot_bytes);
    var loaded = try ctrl.loadIndexState(snapshot_bytes);
    ctrl.deinitIndexState(st);
    st.* = loaded.st;
    ctrl.installLogPersisted(logs, host_idx, &loaded.log) catch |err| {
        log.err("snapshot consensus sections are corrupt", .{
            .index_idx = index_idx,
            .host_idx = host_idx,
            .err = @errorName(err),
        });
        return error.CorruptInput;
    };
    ctrl.freeLogPersisted(&loaded.log);

    // The writer: the walk supersedes the name tag's head (§7.1 step 4).
    const tag = wal.walTagFromPath(winning.wal_path) orelse {
        log.err("registry line names a WAL leaf without a state tag", .{
            .index_idx = index_idx,
            .host_idx = host_idx,
            .wal_path = winning.wal_path,
        });
        return error.RegistryCorrupt;
    };
    const writer = try ctrl.walOpenWrite(host_idx, index_idx, tag);

    // The snapshot base is the registry/file-tag state. Legacy replay below
    // still moves the data set through the walked WAL; consensus recovery
    // keeps this base until `IndexLogic.recover` applies the tagged tail.
    st.state = winning.state;

    // The bring-tail before either replay, since it flushes (§7.1 step 5).
    switch (adoption) {
        .aborted => |abort| {
            var tail = resources.Controller.TailSink.init(ctrl.allocator);
            defer tail.deinit();
            try ctrl.bringTail(host_idx, index_idx, abort.k, abort.tag, writer, writer.head, &tail);
        },
        else => {},
    }

    // Tagged consensus entries route the pair to consensus recovery. The
    // whole WAL is read because its outer key is a chain revision while each
    // tagged entry carries its own canonical slice.
    const applied: u128 = if (st.applied.len > host_idx) st.applied[host_idx] else 0;
    if (try readConsensusTailFromTag(
        ctrl,
        ring,
        host_idx,
        index_idx,
        tag,
        winning.wal_path,
        applied,
        allocator,
    )) |consensus_tail| {
        if (outcome) |o| o.observePair(false, st, logs);
        return consensus_tail;
    }

    // Untagged legacy WAL: preserve the existing startup replay path.
    st.state = writer.head;

    const reader = try ctrl.walOpenReadStartup(host_idx, index_idx, tag, winning.wal_path);
    defer ctrl.walCloseRead(reader);
    var replay = StartupReplay{ .ctrl = ctrl, .st = st };
    const process = try reader.beginRead(ctrl.allocator, .{ .seek_then_read = winning.state });
    defer reader.endRead(ctrl.allocator, process);

    var pending = try process.advance();
    while (!process.done) {
        if (pending) |request| {
            const file_bytes = try readBlockOnRing(ring, process, request);
            process.consume(file_bytes);
            pending = null;
        }
        while (try process.nextRecord()) |record| {
            try replay.applyRecord(record.state_idx, record.op);
        }
        if (process.done) break;
        pending = try process.advance();
    }
    if (outcome) |o| o.observePair(false, st, logs);
    return null;
}

/// The config every moved tick test starts from: one front, one index, a tmpfs
/// battery, and an explicit elephant count and snapshot block.
pub fn testConfig(dir: []const u8, hosts: u32, elephants: u16, snapshots: config.Snapshots) !config.Config {
    const shm = resources.testShmFor(dir) orelse return error.SkipZigTest;
    return .{
        .indexes = 1,
        .elephants = elephants,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = shm, .dir = dir, .buffers = 8, .lba = config.kib(1), .hosts = hosts } },
        .snapshots = snapshots,
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
        .compensators = config.Compensators.marker,
    };
}

pub fn testHost(
    ctrl: *resources.Controller,
    ring_idx: u16,
    logger: *resources.LoggerStuff,
    data_sets: []state.IndexState,
) Host {
    return .{
        .ctrl = ctrl,
        .ring = &ctrl.rings[ring_idx],
        .log = &logger.logger,
        .ring_idx = ring_idx,
        .index_idx = 0,
        .data_sets = data_sets,
    };
}

pub fn dropTestLogger(ctrl: *resources.Controller, logger: *resources.LoggerStuff) void {
    ctrl.releaseLogger(logger);
}

/// Spins until the ring yields one completion or the deadline passes.
pub fn cqeBefore(ring: *zigring.Ring, deadline_ns: u64) ?zigring.CQE {
    while (zigring.monotonicNs() < deadline_ns) {
        if (ring.popCQE()) |cqe| return cqe;
        std.atomic.spinLoopHint();
    }
    return null;
}

/// Tears a synthetic window down without an elephant: the new writer is the
/// caller's, the pair's writer stays registered.
pub fn dropWindow(host: Host, st: *State) void {
    if (st.window) |*window| {
        flushWriterOnRing(host.ring, window.new);
        std.debug.assert(window.new.isQuiet());
        host.ctrl.closeWalWrite(null, window.new);
        window.pending.deinit(host.ctrl.allocator);
        st.window = null;
    }
}

/// Releases a test's job the way its terminal elephant would.
pub fn dropTestJob(ctrl: *resources.Controller, job: *resources.SnapshotJob) void {
    ctrl.snapshot_slots.at(job.k).status = .idle;
    ctrl.snapshot_slots.release(job.k);
    _ = res_handle.close(&job.fd);
    _ = res_handle.close(&job.old_fd);
    ctrl.releaseSnapshotJob(job);
}

/// The pair's control line, as the restart rule reads it.
pub fn pairControlLine(ctrl: *resources.Controller) *wal.BufferHeader {
    return wal.controlLineOf(
        ctrl.wal_battery.?[0..ctrl.wal_area_stride],
        ctrl.cfg.wal.buffers(),
        ctrl.cfg.wal.lba(),
    );
}

/// Steps one ring completion the way the index's flush arm does, keeping a
/// synthetic window's flushes flowing without importing the index.
pub fn stepWindowCQE(ctrl: *resources.Controller, host: Host, st: *State, cqe: zigring.CQE) void {
    const ctx = ctrl.rings[host.ring_idx].slots.get(cqe.taskIdx()) orelse return;
    switch (ctx) {
        .wal_flush => |flush| {
            ctrl.rings[host.ring_idx].slots.del(cqe.taskIdx());
            if (cqe.res < 0) {
                flush.writer.onFlushDone(.{ .err = cqe.errno() });
            } else {
                flush.writer.onFlushDone(.{ .ok = @intCast(cqe.res) });
            }
            st.onFlush(host, flush.writer);
            st.onWriterFault(host, flush.writer);
            if (!flush.writer.faulted) pumpWalFlush(host, flush.writer);
        },
        else => {},
    }
}

/// Runs the pump's continuation to quiescence without the index's loop.
pub fn drainToQuiet(ctrl: *resources.Controller, host: Host, st: *State) void {
    while (st.drainPending()) {
        if (st.drainQuiet(host)) {
            st.onDrained(host);
            continue;
        }
        if (ctrl.rings[host.ring_idx].ring.popCQE()) |cqe| {
            stepWindowCQE(ctrl, host, st, cqe);
            continue;
        }
        ctrl.rings[host.ring_idx].ring.park();
    }
}

// ============================================================================
// Startup recovery (§7.1)
// ============================================================================

pub const StartupPlain = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    cfg: config.Config,
    ctrl: resources.Controller,

    pub fn init(self: *StartupPlain) !void {
        const allocator = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{self.tmp.sub_path[0..]});
        errdefer allocator.free(self.dir);
        self.cfg = try testConfig(self.dir, 1, 0, .{ .registry_keep = 2 });
        try self.ctrl.init(allocator, &self.cfg);
    }

    pub fn deinit(self: *StartupPlain) void {
        self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }
};

/// A small op: a handful of records fit one buffer's live tail, so a PMEM
/// restart (or a `shmem` restart with an intact battery) recovers them from the
/// battery chain without a file flush; a `shmem` restart with a lost battery
/// restores the file tail per designs/wal-treatment.md §3.
const post_op_len: usize = 6;

pub fn postOp(byte: u8) [post_op_len]u8 {
    return @splat(byte);
}

pub const ElephantFixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    cfg: config.Config,
    ctrl: resources.Controller,
    logger: *resources.LoggerStuff = undefined,

    pub fn init(self: *ElephantFixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.dir = try std.fmt.allocPrint(
            std.testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        self.cfg = try testConfig(self.dir, 1, 1, .{ .registry_keep = 2 });
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        errdefer self.ctrl.deinit();
        try self.ctrl.initRing(1, 1);
        self.logger = try self.ctrl.getInitLogger();
    }

    pub fn deinit(self: *ElephantFixture) void {
        self.ctrl.releaseLogger(self.logger);
        self.ctrl.rings[1].deinit();
        self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    pub fn elephant(self: *ElephantFixture) Elephant {
        return .{
            .ctrl = &self.ctrl,
            .log = &self.logger.logger,
            .ring_idx = elephant_ring_idx,
        };
    }
};

pub const index_ring_idx: u16 = 1;
pub const elephant_ring_idx: u16 = 2;

fn dropLogger(ctrl: *resources.Controller, logger: *resources.LoggerStuff) void {
    ctrl.releaseLogger(logger);
}

pub fn recvReply(ctrl: *resources.Controller, deadline_ns: u64) !cross_task.CrossTask {
    while (zigring.monotonicNs() < deadline_ns) {
        if (ctrl.rings[index_ring_idx].ring.popCQE()) |cqe| {
            try std.testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
            const slot_idx: u32 = @intCast(cqe.res);
            const task = ctrl.cross_slots.at(slot_idx).*;
            ctrl.cross_slots.release(slot_idx);
            return task;
        }
        std.atomic.spinLoopHint();
    }
    return error.ReplyTimeout;
}

pub fn replyDeadline() u64 {
    return zigring.monotonicNs() + 2 * std.time.ns_per_s;
}

/// Spins until `ring` yields one completion or the deadline passes. The
/// `MSG_RING` a terminal elephant posts lands on the target ring's CQ a moment
/// after the push returns, so a test must not demand it synchronously.
pub fn cqeWithin(ring: *zigring.Ring, deadline_ns: u64) ?zigring.CQE {
    while (zigring.monotonicNs() < deadline_ns) {
        if (ring.popCQE()) |cqe| return cqe;
        std.atomic.spinLoopHint();
    }
    return null;
}

pub fn mintJob(f: *ElephantFixture, tag: u128) !*resources.SnapshotJob {
    const k = try f.ctrl.snapshot_slots.acquire();
    return f.ctrl.mintSnapshotJob(0, 0, tag, k, index_ring_idx);
}

pub fn fdIsClosed(fd: posix.fd_t) bool {
    const res = std.os.linux.fcntl(fd, std.os.linux.F.GETFD, 0);
    return std.os.linux.errno(res) == .BADF;
}

pub fn makeClone(f: *ElephantFixture, job: *resources.SnapshotJob, state_y: u128) !void {
    var live: state.IndexState = undefined;
    try f.ctrl.initIndexState(&live);
    defer f.ctrl.deinitIndexState(&live);

    live.state = state_y;
    _ = try f.ctrl.applyIndexOp(&live, .{ .create = .{ .compensator = "marker", .payload = "snapshotted" } });

    job.clone = try f.ctrl.cloneIndexState(&live, job.arena.allocator());
}

comptime {
    if (@import("builtin").is_test) {
        @import("snapshot_test.zig").run(@This());
    }
}
