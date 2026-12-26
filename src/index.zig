//! Index thread: consensus-side worker.
//!
//! An index owns one io_uring ring. Phase A (ring, `INITIALIZED`) is handled by
//! `resources.Controller.runThread`; this file owns everything after that: the
//! service loop, routing of accepted sessions and the shutdown choreography
//! from docs/startup-en-reworked.md.

const std = @import("std");
const posix = std.posix;
const zigring = @import("zigring");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");
const config = @import("config.zig");
const messages = @import("messages.zig");
const cqe_view = @import("cqe_view.zig");
const state = @import("state.zig");
const binary = @import("binary.zig");
const wal = @import("wal.zig");
const replay_queue = @import("replay_queue.zig");
const cross_task = @import("cross_task.zig");
const slots = @import("slots.zig");
const snapshot = @import("snapshot.zig");
const snapshot_transfer = @import("snapshot_transfer.zig");
const cluster_transport = @import("cluster_transport.zig");
const consensus_driver = @import("consensus_driver.zig");
const client_protocol = @import("client_protocol.zig");

/// The most completions one loop pass drains before publishing the window. It
/// bounds the pass so a busy ring never starves the steps that follow it.
pub const queue_batch_k: u32 = 64;

/// The index service loop's frame: the state the per-CQE drain, the tick pass
/// and the snapshot dispatch share. It lives in `run`'s frame; tests drive the
/// same functions with synthetic states.
pub const Frame = struct {
    ctrl: *resources.Controller,
    ring: *resources.RingStuff,
    logger: *resources.LoggerStuff,
    ring_idx: u16,
    /// The index's own number: the `index_idx` of every pair it hosts.
    index_idx: u16,
    data_sets: []state.IndexState,
    /// The thread's consensus log replicas, when the consensus driver is
    /// wired. The snapshot clones the pair's own log and the horizon map;
    /// without consensus the sections stay empty.
    logs: []const state.Log = &.{},
    /// The consensus driver, once `run` has wired it. Without it no record can
    /// be authored, so the wheel ticker has nothing to plan.
    logic: ?*consensus_driver.IndexLogic = null,
    /// Runtime-only requester state for replica catch-up. Allocated lazily
    /// when a log is queued; never persisted or snapshotted.
    requester: ?*RequesterState = null,
    /// Last driver log-reset generation applied to catch-up runtime state,
    /// indexed by log host. Runtime-only.
    catch_up_reset_gen: [256]u32 = @splat(0),
    /// The thread's in-flight expiry tick counter. Runtime-only; the ticker
    /// stamps each new position with it.
    inflight_tick: u64 = 0,
    /// This index's client connections: the dense pool whose slot numbers are
    /// the ring's fixed-file table indices. Null for a frame that never takes a
    /// client connection.
    pool: ?*resources.ClientPool = null,
    /// Set when one of this log's records has applied: the replay ticker and
    /// the capture-chain step run at once instead of waiting for the periodic
    /// tick.
    wheel_due: bool = false,
    soft_draining: bool = false,
    /// Set by a hard shutdown demand: the loop leaves on its next pass, after
    /// `teardownLinks` and the report, whatever sessions are still open.
    stopping: bool = false,
    /// Set once the drain closed every link (§3.7). A hand-over that races the
    /// shutdown is then closed instead of greeted.
    links_closed: bool = false,
    /// Snapshot transfers are canceled for both sides on shutdown and no new
    /// snapshot phase or responder stream starts afterwards. Ordinary log
    /// catch-up stays available during a soft drain.
    snapshot_transfers_closed: bool = false,
    /// The snapshot procedure's policy state.
    snap: snapshot.State = .{},
    /// Set once the startup entry condition armed the per-index restart state
    /// machine from durable prior state. Runtime-only; the wheel's restart
    /// step runs only for an armed index thread.
    restart_armed: bool = false,

    /// Releases the runtime-only requester buffers and table.
    pub fn deinitCatchUp(self: *Frame) void {
        deinitCatchUpRequester(self);
    }

    pub fn host(self: *Frame) snapshot.Host {
        return .{
            .ctrl = self.ctrl,
            .ring = self.ring,
            .log = &self.logger.logger,
            .ring_idx = self.ring_idx,
            .index_idx = self.index_idx,
            .data_sets = self.data_sets,
            .logs = self.logs,
            .soft_draining = self.soft_draining,
        };
    }

    /// The due replay-queue head for `host`, with the one clock read the pass
    /// captured. Pure inspection: no mutation and no planning.
    pub fn peekDueHead(self: *Frame, host_idx: u8) consensus_driver.PlanError!?consensus_driver.DueHead {
        const queue = &self.data_sets[host_idx].replay_queue;
        const now_ns = resources.nowRealtimeNs();
        const retry_time = (try queue.peekRetryTime()) orelse return null;
        if (retry_time > now_ns) return null;

        const session_id = (try queue.peekSessionId()) orelse return null;
        const guarded = if (self.logic) |logic| logic.tickerGuarded(host_idx, session_id) else false;
        if (guarded) return null;

        const blob = (try queue.peek()) orelse return null;
        const name = try replay_queue.compensatorOf(blob);
        return .{
            .compensator_id = self.ctrl.compensatorIdOf(name),
            .session_id = session_id,
            .now_ns = now_ns,
        };
    }
};

/// Runs the index thread to completion. `role` is the role the thread derived
/// from its `ring_idx` before reporting `INITIALIZED`; the service loop ends
/// when a shutdown demand has been satisfied.
pub fn run(ctrl: *resources.Controller, role: resources.Role, logger: *resources.LoggerStuff) void {
    const ring = &ctrl.rings[role.index.ring_idx];
    const log = &logger.logger;

    log.info("index started", .{ .ring_idx = role.index.ring_idx, .inbox = role.index.inbox_idx });

    // One data set per member of the replication group, indexed by host_idx;
    // the own data set sits at the configured host slot. The group is sized by
    // the WAL config, and the own slot is bounds-checked by config validation
    // (§A1), so the thread takes it as given.
    const data_sets = ctrl.allocator.alloc(state.IndexState, ctrl.cfg.wal.hosts()) catch |err| {
        log.err("index state allocation failed", .{
            .ring_idx = role.index.ring_idx,
            .err = @errorName(err),
        });
        std.process.exit(1);
    };
    defer ctrl.allocator.free(data_sets);

    var initialized: usize = 0;
    while (initialized < data_sets.len) : (initialized += 1) {
        ctrl.initIndexState(&data_sets[initialized]) catch |err| {
            log.err("index state initialization failed", .{
                .ring_idx = role.index.ring_idx,
                .err = @errorName(err),
            });
            std.process.exit(1);
        };
    }
    defer {
        for (data_sets) |*st| ctrl.deinitIndexState(st);
    }

    // The consensus side of the thread: one log replica per host of the
    // replication group, on the controller's operation buffers, and the driver
    // that authors and applies records on them. Without it no record can be
    // written, so the loop either has a driver or has nothing to do with client
    // session operations.
    var consensus = ctrl.initConsensus(ctrl.cfg.wal.hosts(), ctrl.cfg.ring_ops_exponent) catch |err| {
        log.err("consensus logs allocation failed", .{
            .ring_idx = role.index.ring_idx,
            .err = @errorName(err),
        });
        std.process.exit(1);
    };
    defer ctrl.deinitConsensus(&consensus);

    const state_refs = ctrl.allocator.alloc(*state.IndexState, data_sets.len) catch |err| {
        log.err("index state reference allocation failed", .{
            .ring_idx = role.index.ring_idx,
            .err = @errorName(err),
        });
        std.process.exit(1);
    };
    defer ctrl.allocator.free(state_refs);
    for (data_sets, 0..) |*st, idx| state_refs[idx] = st;

    var logic = consensus_driver.IndexLogic.init(ctrl, &consensus, state_refs, role.index.inbox_idx);
    // The thread's lifecycle event context: index_idx is already on the
    // driver; ring_idx and the configured logger come from this thread.
    logic.lifecycle = consensus_driver.LifecycleEmitter.init(
        logger,
        role.index.ring_idx,
        role.index.inbox_idx,
    );
    defer logic.deinitIsolation();
    // Startup recovery owns the survivor chain gate: recovered unfinished
    // chains are not driven until snapshot/WAL recovery and link readiness
    // complete and the recovery scan has resumed them.
    logic.beginRecovery();

    var frame = Frame{
        .ctrl = ctrl,
        .ring = ring,
        .logger = logger,
        .ring_idx = role.index.ring_idx,
        .index_idx = role.index.inbox_idx,
        .data_sets = data_sets,
        .logs = consensus.logs,
        .logic = &logic,
    };
    defer frame.deinitCatchUp();
    logic.attachWalContext(&frame.snap, ring, &logger.logger, role.index.ring_idx);

    // The cold per-pair startup sequence (§7.1): adoption rule, registry,
    // snapshot, writer, bring-tail and replay. It runs before the service loop
    // and before any open of a pair; a failed pair is a startup fatality. The
    // snapshot's consensus sections land in this thread's log replicas, and
    // the aggregated outcome records durable prior state without persisting it.
    var recovery_outcome: snapshot.RecoveryOutcome = .{};
    var recovery_arena = std.heap.ArenaAllocator.init(ctrl.allocator);
    defer recovery_arena.deinit();
    var tails: std.ArrayList(consensus_driver.RecoveryTail) = .empty;
    defer tails.deinit(ctrl.allocator);
    for (0..ctrl.cfg.wal.hosts()) |host| {
        const tail = snapshot.recoverPairIntoWithOutcomeAndTails(
            ctrl,
            ring,
            log,
            role.index.inbox_idx,
            @intCast(host),
            &data_sets[host],
            consensus.logs,
            &recovery_outcome,
            recovery_arena.allocator(),
        ) catch |err| {
            log.err("index recovery failed", .{
                .ring_idx = role.index.ring_idx,
                .host_idx = host,
                .err = @errorName(err),
            });
            std.process.exit(1);
        };
        if (tail) |value| {
            tails.append(ctrl.allocator, value) catch |err| {
                log.err("index recovery tail allocation failed", .{
                    .ring_idx = role.index.ring_idx,
                    .host_idx = host,
                    .err = @errorName(err),
                });
                std.process.exit(1);
            };
        }
    }
    // One recovery across every log host: envelopes and verdicts cross hosts
    // and apply to a fixed point before startup proceeds.
    logic.recover(tails.items) catch |err| {
        log.err("consensus recovery failed", .{
            .ring_idx = role.index.ring_idx,
            .err = @errorName(err),
        });
        std.process.exit(1);
    };

    // Startup order step 2: begin the restart state machine after recovery
    // completes and before link readiness, then emit the one-per-index
    // diagnostic startup record. The peer gate opens after recovery so inbound
    // peer traffic stays available through every restart phase; the client
    // gate stays closed until `.operational`.
    beginIndexStartup(&frame, recovery_outcome);
    ctrl.setPeerAccepting(role.index.inbox_idx, true);
    // The client side of the thread: its own connection pool and the ring's
    // fixed-file table. Both exist for the whole service loop, and the table is
    // dropped explicitly rather than left to the ring's asynchronous teardown.
    ctrl.initClientPool(role.index.inbox_idx) catch |err| {
        log.err("client pool initialization failed", .{
            .ring_idx = role.index.ring_idx,
            .err = @errorName(err),
        });
        std.process.exit(1);
    };
    frame.pool = ctrl.clientPool(role.index.inbox_idx);
    ctrl.registerClientFiles(ring) catch |err| {
        log.err("client file table registration failed", .{
            .ring_idx = role.index.ring_idx,
            .err = @errorName(err),
        });
        std.process.exit(1);
    };
    defer ctrl.unregisterClientFiles(ring);

    // Cold start and dev mode are immediately operational (`.idle`); a
    // restarted index opens the client gate only once `restart.phase` reaches
    // `.operational`, and only then clears the chain drive gate and resumes
    // recovered survivor chains for other lost hosts.
    syncClientReadiness(&frame);
    snapshot.armTicker(frame.host());
    armWheelTicker(&frame);
    armInflightTicker(&frame);
    dialPeers(&frame);
    // Snapshot/WAL recovery and link setup are done: for a cold/dev index the
    // survivor recovery scan runs now; for a restarted index it stays gated
    // until the own branch reaches `.operational`. If quorum is not reachable
    // yet, the 500 ms wheel sweep retries it after links become ready.
    settleOperationalStartup(&frame, zigring.monotonicNs());
    frame.ring.ring.streamedSQ(&frame.ring.sqstream);

    while (true) {
        // One pending push per pass: a procedure's pushes are sequential, so a
        // single op suffices (§4).
        frame.snap.retryPending(frame.host());
        pumpRetries(&frame);

        // The CQ window is drained and published before anything below can
        // submit through the same ring.
        drainWindow(&frame);
        pumpPairWriters(&frame);
        // Adoption replies arm step 5; the pump advances it outside the CQ
        // window and retries on backpressure instead of spinning.
        if (!frame.stopping) {
            frame.snap.pumpAdoptions(frame.host());
            reapSettledSnapshotAdoptions(&frame);
        }
        // A record applied in this drain may have finalized the own restart;
        // readiness, the chain drive gate and survivor recovery follow
        // `.operational` without waiting for a wheel tick.
        settleOperationalStartup(&frame, zigring.monotonicNs());

        // A frame the transport could not dispatch (a full send ring) is
        // retried here, once per pass, never inside the receive completion.
        drainLinks(&frame);

        // The client connections' own arms: a receive that the ring refused and
        // an answer whose send is still queued are retried here.
        drainClientConns(&frame);

        // A reply armed a continuation: finish it now that the CQ window is
        // committed. The pump's raw `popCQE` must never run inside an open
        // window (§5, D1).
        if (frame.snap.drainPending()) {
            drainPump(&frame);
            continue;
        }

        // Every drain path flushes the WAL tail and closes the links before it
        // reports (§3.7). The hard stop drops waiting work instead of draining
        // it.
        if (frame.stopping) {
            finishHardStop(&frame);
            return;
        }

        // The queue entry itself carries the future due time, so the pass is
        // driven by the ticker: a tick examines the head, and an applied record
        // of this log re-examines it at once instead of waiting for the tick.
        if (frame.wheel_due) {
            frame.wheel_due = false;
            onWheelDue(&frame);
        }

        // A soft shutdown may have been requested while the last session was
        // still open; once every started attempt, the active snapshot procedure
        // and the WAL tail have settled, the index is done. The replay queue
        // does not gate shutdown: its contents are dump-persistent state that
        // survives the restart.
        if (finishSoftDrain(&frame)) return;

        // A pending push must not park: the deferred submission cannot wake
        // itself. A completion that lands meanwhile is drained next pass.
        if (!mayPark(&frame)) {
            std.atomic.spinLoopHint();
            continue;
        }
        ring.ring.park();
    }
}

/// Drains one bounded CQ window and publishes it with a single `commit`.
///
/// The window replaces the queue's `batch` view: it reads completions into a
/// local cursor and moves the ring's consumed head only on `commit`, so a WAL
/// operation submitted in between never races the cursor.
pub fn drainWindow(frame: *Frame) void {
    var batch = frame.ring.ring.batchedCQ(queue_batch_k) orelse return;
    while (batch.popCQE()) |cqe| stepCQE(frame, cqe);
    batch.commit();
}

/// Whether any delivery attempt in the pool is still riding a connection.
pub fn hasRidingDelivery(frame: *const Frame) bool {
    const pool = frame.pool orelse return false;
    for (pool.deliveries[0..pool.delivery_len]) |*delivery| {
        if (delivery.stage == .riding) return true;
    }
    return false;
}

/// Whether `writer` belongs to the index thread that is reporting.
fn writerOwnedBy(frame: *const Frame, writer: *const wal.WalWriteFile) bool {
    return writer.index_idx == frame.index_idx;
}

/// Whether one writer's tail has settled for the soft report. A faulted or
/// closed writer is skipped. A flush in flight keeps the report withheld; a
/// parked flush is retried once and then skipped when its submission is
/// blocked, so a backpressured writer cannot hang shutdown.
fn writerTailSettled(frame: *Frame, writer: *wal.WalWriteFile) bool {
    if (writer.faulted or writer.closed) return true;
    if (writer.flush_in_flight) return false;
    if (writer.flush_pending) {
        pumpWalFlush(frame, writer);
        if (writer.flush_in_flight) return false;
        if (writer.flush_pending) return true;
    }
    return true;
}

/// Whether this index's own WAL writers have no tail flush the soft report
/// must wait for.
pub fn ownWalTailSettled(frame: *Frame) bool {
    for (frame.ctrl.wal_writers) |maybe| {
        const writer = maybe orelse continue;
        if (!writerOwnedBy(frame, writer)) continue;
        if (!writerTailSettled(frame, writer)) return false;
    }
    if (frame.snap.window) |*window| {
        if (writerOwnedBy(frame, window.new) and !writerTailSettled(frame, window.new)) return false;
    }
    return true;
}

/// Phase 4 gate helper for callers (Phase 5 snapshot install): true while the
/// pair's durable adoption is pending or committed-but-not-switched.
pub fn snapshotInstallBlocked(frame: *const Frame, host_idx: u8) bool {
    return frame.ctrl.snapshotAdoptionActiveFor(host_idx, frame.index_idx);
}

/// Outcome of the Phase 5 in-memory snapshot install entry point. Every
/// rejection happens before any local state, log or runtime mutation.
pub const SnapshotInstallResult = enum {
    installed,
    stale_state,
    older_epoch,
    header_mismatch,
    applied_len_mismatch,
    corrupt_dump,
    unsupported_version,
    out_of_memory,
    adoption_pending,
    own_state_busy,
    invalid_target,

    /// The stable diagnostic string the requester/catch-up vocabulary uses.
    pub fn diag(self: SnapshotInstallResult) []const u8 {
        return switch (self) {
            .installed => "installed",
            .own_state_busy => "own_state_busy",
            .stale_state, .older_epoch, .header_mismatch, .applied_len_mismatch => "stale",
            .corrupt_dump, .unsupported_version => "corrupt_dump",
            .out_of_memory => "out_of_memory",
            .adoption_pending => "adoption_pending",
            .invalid_target => "invalid_target",
        };
    }

    pub fn isStale(self: SnapshotInstallResult) bool {
        return switch (self) {
            .stale_state, .older_epoch, .header_mismatch, .applied_len_mismatch => true,
            else => false,
        };
    }
};

/// Whether replacing the own data set is unsafe: active local sessions,
/// pending client ops, queued answers, `.riding` deliveries or any live
/// timing-wheel entry still reference it. The clean restart window before the
/// client gate opens passes.
pub fn ownHostStateBusy(frame: *const Frame) bool {
    const own = ownHost(frame);
    if (own < frame.data_sets.len and frame.data_sets[own].sessions.count() != 0) return true;
    if (frame.pool) |pool| {
        if (pool.pending_ops_len != 0) return true;
        if (pool.answer_len != 0) return true;
        for (pool.deliveries[0..pool.delivery_len]) |*delivery| {
            if (delivery.stage == .riding) return true;
        }
    }
    if (frame.ring.wheel) |wheel| {
        if (!wheel.isEmpty()) return true;
    }
    return false;
}

/// Whether the newly installed snapshot leaves a known log gap: a retained
/// local record slice above Y, a requester target above Y, or a seen position
/// beyond the ring tail. Used only to decide whether ordinary log catch-up
/// must be queued immediately after install.
fn snapshotInstallGapRemains(frame: *const Frame, host_idx: u8, state_y: u128) bool {
    const logic = frame.logic orelse return false;
    if (host_idx >= logic.logs.len) return false;
    const log = &logic.logs[host_idx];
    if (log.known_high >= log.status.tail and log.status.tail != 0) return true;
    if (frame.requester) |req_state| {
        if (host_idx < req_state.logs.len) {
            const rq = &req_state.logs[host_idx];
            if (rq.to_state_id > state_y) return true;
            if (rq.last_out_of_date_state_id > state_y) return true;
            if (rq.from_state_id > state_y) return true;
        }
    }
    const first = if (log.status.tail > log.ring.slots.len)
        log.status.tail - log.ring.slots.len
    else
        1;
    var pos = first;
    while (pos < log.status.tail) : (pos += 1) {
        if (log.ring.retainedAt(pos)) |entry| {
            if (entry.slice > state_y) return true;
        }
    }
    return false;
}

/// Keeps the requester in ordinary log catch-up after an install rejection:
/// the snapshot attempt is stale, so its log session is cancelled and the
/// ordinary OP_DELIVER_LOG request is queued from the unchanged applied
/// frontier. No local state or log is mutated.
fn resumeOrdinaryCatchUpAfterInstallFailure(
    frame: *Frame,
    host_idx: u8,
    result: SnapshotInstallResult,
) void {
    if (host_idx >= frame.data_sets.len) return;
    if (requesterLogFor(frame, host_idx, true)) |rq| {
        rq.setDiag(result.diag());
        rq.session = .{};
        rq.wanted = true;
        rq.completed = false;
        rq.next_attempt_ns = 0;
        rq.round_started = false;
        rq.round_exhausted = false;
        rq.tried = catchUpBitsEmpty();
        rq.out_of_date = catchUpBitsEmpty();
        rq.all_out_of_date = false;
        rq.strict_after_reset = true;
        rq.failure_emitted_cursor = appliedSliceOf(frame, host_idx);
        clearFailureDedup(rq);
    }
}

/// Preconditions for `installLoadedSnapshot`: target/header agreement, the
/// adoption gate, shared state precheck (diagonal frontier, epoch/terminal,
/// applied-vector length), consensus-section structural validation and the
/// own-host busy gate. Pure inspection: no mutation and no allocation.
fn checkSnapshotInstall(
    frame: *Frame,
    host_idx: u8,
    header: snapshot_transfer.Header,
    loaded: *const resources.Controller.LoadedIndex,
) SnapshotInstallResult {
    const logic = frame.logic orelse return .invalid_target;
    const hosts = frame.ctrl.cfg.wal.hosts();
    if (host_idx >= hosts or host_idx >= frame.data_sets.len or host_idx >= logic.logs.len) {
        return .invalid_target;
    }
    if (header.host_idx != host_idx or header.index_idx != frame.index_idx or header.state == 0) {
        return .header_mismatch;
    }
    if (snapshotInstallBlocked(frame, host_idx)) return .adoption_pending;
    switch (state.snapshotPrecheck(
        &frame.data_sets[host_idx],
        host_idx,
        header.state,
        loaded.st.applied.len,
        hosts,
    )) {
        .ok => {},
        .stale_state => return .stale_state,
        .older_epoch => return .older_epoch,
        .applied_len_mismatch => return .applied_len_mismatch,
    }
    frame.ctrl.validateLogPersisted(logic.logs.len, &loaded.log) catch return .corrupt_dump;
    if (host_idx == ownHost(frame) and ownHostStateBusy(frame)) return .own_state_busy;
    return .installed;
}

/// Releases the completed adoption job after a successful in-memory install.
/// Only a `.switched` job is completed; active/failed attempts stay untouched.
fn releaseCompletedAdoptionJob(frame: *Frame, host_idx: u8) void {
    const slot = frame.ctrl.snapshotAdoptionSlot(host_idx, frame.index_idx);
    const job = slot.* orelse return;
    if (job.phase != .switched) return;
    slot.* = null;
    frame.ctrl.releaseSnapshotAdoptionJob(job);
}

/// Clears one log host's snapshot requester transfer and frees its dump and
/// log-phase buffers. The ordinary log reassembly buffer is left untouched;
/// install post-processing clears this after the reset generation folded the
/// old session.
fn clearSnapshotRequesterState(frame: *Frame, host_idx: u8) void {
    const req_state = frame.requester orelse return;
    if (host_idx >= req_state.logs.len) return;
    clearSnapshotTransfer(frame, &req_state.logs[host_idx]);
}

/// Phase 5 install entry point once the dump is already loaded. Consumes
/// `loaded` on every path: on success its data set is moved into
/// `data_sets[host_idx]` (preserving the `states[host_idx]` pointer) and its
/// consensus sections are copied; on failure both halves are freed. The
/// caller must not call `deinitLoadedIndex` afterwards.
pub fn installLoadedSnapshot(
    frame: *Frame,
    host_idx: u8,
    header: snapshot_transfer.Header,
    loaded: *resources.Controller.LoadedIndex,
) SnapshotInstallResult {
    const precheck = checkSnapshotInstall(frame, host_idx, header, loaded);
    if (precheck != .installed) {
        frame.ctrl.deinitLoadedIndex(loaded);
        conditionallyRecordInstallFailure(frame, host_idx, precheck);
        return precheck;
    }

    const gap_remains = snapshotInstallGapRemains(frame, host_idx, header.state);
    const had_requester = if (frame.requester) |req_state|
        (host_idx < req_state.logs.len and
            (req_state.logs[host_idx].wanted or
                req_state.logs[host_idx].session.active or
                req_state.logs[host_idx].snapshot.active or
                req_state.logs[host_idx].completed))
    else
        false;

    // Apply the diagonal Y and keep the other horizon components from
    // regressing: componentwise max with the old local vector.
    const old_applied = frame.data_sets[host_idx].applied;
    for (loaded.st.applied, 0..) |*component, i| {
        if (i == host_idx) {
            component.* = header.state;
        } else if (i < old_applied.len and old_applied[i] > component.*) {
            component.* = old_applied[i];
        }
    }
    loaded.st.state = header.state;

    const logic = frame.logic.?;
    logic.installSnapshotSections(host_idx, &loaded.log) catch |err| {
        frame.ctrl.deinitLoadedIndex(loaded);
        const result: SnapshotInstallResult = switch (err) {
            error.OutOfMemory => .out_of_memory,
            else => .corrupt_dump,
        };
        conditionallyRecordInstallFailure(frame, host_idx, result);
        return result;
    };

    // Move the data set into the existing slot, preserving pointer identity.
    frame.ctrl.replaceIndexState(&frame.data_sets[host_idx], &loaded.st);
    frame.ctrl.freeLogPersisted(&loaded.log);

    // Success post-processing: release the completed adoption job, cancel old
    // requester/responder sessions through the reset generation, clear
    // snapshot requester state, and resume or complete ordinary catch-up.
    releaseCompletedAdoptionJob(frame, host_idx);
    syncCatchUpLogResets(frame);
    clearSnapshotRequesterState(frame, host_idx);
    if (gap_remains) {
        if (requesterLogFor(frame, host_idx, true)) |rq| {
            rq.completed = false;
            rq.resume_after_snapshot = true;
            rq.setDiag("snapshot_installed");
        }
        queueCatchUpLog(frame, host_idx);
    } else if (had_requester) {
        if (requesterLogFor(frame, host_idx, false)) |rq| {
            completeRequester(frame, host_idx, rq, zigring.monotonicNs());
        }
    } else if (requesterLogFor(frame, host_idx, false)) |rq| {
        rq.wanted = false;
        rq.completed = true;
        rq.session = .{};
    }
    return .installed;
}

fn conditionallyRecordInstallFailure(
    frame: *Frame,
    host_idx: u8,
    result: SnapshotInstallResult,
) void {
    if (result == .installed or result == .adoption_pending) return;
    if (host_idx == ownHost(frame) and result == .own_state_busy) {
        frame.logger.logger.warn("snapshot install rejected: own_state_busy", .{
            .ring_idx = frame.ring_idx,
            .host_idx = host_idx,
            .index_idx = frame.index_idx,
        });
    }
    if (result.isStale() or result == .own_state_busy) {
        resumeOrdinaryCatchUpAfterInstallFailure(frame, host_idx, result);
        if (result == .own_state_busy) {
            if (requesterLogFor(frame, host_idx, false)) |rq| {
                // Retry the delayed install after a bounded backoff rather
                // than spinning every wheel pass on the same busy predicate.
                rq.next_attempt_ns = zigring.monotonicNs() +% rq.backoff_ns;
                rq.backoff_ns = nextBackoff(rq.backoff_ns);
            }
        }
    }
}

/// Loads and installs an adopted snapshot dump. Validates the target header
/// and byte length before loading; the loaded state is consumed on every path.
pub fn installAdoptedSnapshot(
    frame: *Frame,
    host_idx: u8,
    header: snapshot_transfer.Header,
    dump_bytes: []const u8,
) SnapshotInstallResult {
    if (frame.logic == null) return .invalid_target;
    const hosts = frame.ctrl.cfg.wal.hosts();
    if (host_idx >= hosts or host_idx >= frame.data_sets.len) return .invalid_target;
    if (header.host_idx != host_idx or header.index_idx != frame.index_idx or header.state == 0) {
        conditionallyRecordInstallFailure(frame, host_idx, .header_mismatch);
        return .header_mismatch;
    }
    snapshot_transfer.validateCompleteLength(header, dump_bytes.len) catch {
        conditionallyRecordInstallFailure(frame, host_idx, .header_mismatch);
        return .header_mismatch;
    };
    if (snapshotInstallBlocked(frame, host_idx)) return .adoption_pending;

    var loaded = frame.ctrl.loadIndexState(dump_bytes) catch |err| {
        const result: SnapshotInstallResult = switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.UnsupportedVersion => .unsupported_version,
            else => .corrupt_dump,
        };
        conditionallyRecordInstallFailure(frame, host_idx, result);
        return result;
    };
    return installLoadedSnapshot(frame, host_idx, header, &loaded);
}

/// Installs the dump owned by a completed adoption job. The job must be in
/// `.switched`; its handle/header fields must match the target. On success the
/// job is released by the install post-processing.
pub fn installAdoptedSnapshotFromJob(
    frame: *Frame,
    host_idx: u8,
    header: snapshot_transfer.Header,
    job: *resources.SnapshotAdoptionJob,
) SnapshotInstallResult {
    if (job.phase != .switched) return .adoption_pending;
    if (job.host_idx != host_idx or job.index_idx != frame.index_idx or
        job.tag != header.state or
        job.dump.len != @as(usize, @intCast(header.dump_len)))
    {
        conditionallyRecordInstallFailure(frame, host_idx, .header_mismatch);
        return .header_mismatch;
    }
    return installAdoptedSnapshot(frame, host_idx, header, job.dump);
}

/// Whether a soft-draining index satisfies every report condition: no active
/// session, no `.riding` delivery, no unfinished snapshot procedure, no active
/// adoption and no unflushed WAL tail on its own writers.
pub fn softDrainReady(frame: *Frame) bool {
    if (!frame.soft_draining) return false;
    if (localSet(frame)) |st| {
        if (st.sessions.count() != 0) return false;
    }
    if (hasRidingDelivery(frame)) return false;
    if (frame.snap.procedure != null) return false;
    if (frame.snap.pending_push != null) return false;
    if (frame.snap.window != null) return false;
    if (frame.ctrl.snapshotAdoptionsActiveForIndex(frame.index_idx)) return false;
    return ownWalTailSettled(frame);
}

/// Bounded best-effort WAL flush before the shutdown report
/// (`drainWriterQuiet` logic with a deadline). Faulted, closed and blocked
/// writers are skipped; writers owned by another index are never touched.
/// Both the full-buffer phase and, in `shmem`, the partial-tail phase share the
/// one `100 ms` deadline (designs/wal-treatment.md §1).
pub fn flushOwnWalTails(frame: *Frame) void {
    flushOwnWalTailsUntil(frame, zigring.monotonicNs() + wal_tail_flush_budget_ns);
}

/// The same bounded flush against an explicit deadline: the seam that lets a
/// test control the shared shutdown budget without waiting on the clock.
///
/// Two global phases run over every active writer owned by the shutting-down
/// index (its registered pair writers plus the snapshot window's `new` writer
/// while the window is open), both under this one deadline
/// (designs/wal-treatment.md §1):
/// 1. the full-buffer flushes as before;
/// 2. only in `shmem`, the partial tail of each writer whose full-buffer
///    frontier has caught up with its current buffer.
pub fn flushOwnWalTailsUntil(frame: *Frame, deadline_ns: u64) void {
    // Phase 1: full-buffer flushes (unchanged).
    for (frame.ctrl.wal_writers) |maybe| {
        const writer = maybe orelse continue;
        if (!writerOwnedBy(frame, writer)) continue;
        drainOwnWriterBounded(frame, writer, deadline_ns);
    }
    if (frame.snap.window) |*window| {
        if (writerOwnedBy(frame, window.new)) drainOwnWriterBounded(frame, window.new, deadline_ns);
    }

    // Phase 2: partial tail flush, shmem only. `pmem` never writes a partial
    // tail and keeps ignoring any file remainder through `flushedLen`.
    if (frame.ctrl.wal_mode != .shmem) return;
    for (frame.ctrl.wal_writers) |maybe| {
        const writer = maybe orelse continue;
        if (!writerOwnedBy(frame, writer)) continue;
        flushOwnWriterTailBounded(frame, writer, deadline_ns);
    }
    if (frame.snap.window) |*window| {
        if (writerOwnedBy(frame, window.new)) flushOwnWriterTailBounded(frame, window.new, deadline_ns);
    }
}

const wal_tail_flush_budget_ns: u64 = 100 * std.time.ns_per_ms;

/// Best-effort partial tail flush of one writer after the full-buffer phase.
/// The remaining budget is checked before each writer; a tail write that has
/// started runs to completion because it is synchronous. Every refusal and
/// every I/O error is logged and leaves writer state untouched.
fn flushOwnWriterTailBounded(frame: *Frame, writer: *wal.WalWriteFile, deadline_ns: u64) void {
    if (zigring.monotonicNs() >= deadline_ns) {
        logWalTailSkipped(frame, writer, "budget_expired");
        return;
    }
    if (writer.faulted) {
        logWalTailSkipped(frame, writer, "writer_faulted");
        return;
    }
    if (writer.closed) {
        logWalTailSkipped(frame, writer, "writer_closed");
        return;
    }
    if (writer.cursor == 0) {
        logWalTailSkipped(frame, writer, "empty_tail");
        return;
    }
    if (writer.flushed_upto != writer.current) {
        // Writing the tail without its preceding full buffers would leave a
        // gap in the file.
        logWalTailSkipped(frame, writer, "flush_gap");
        return;
    }
    frame.ctrl.writeWalTail(writer) catch |err| {
        frame.logger.logger.err("wal tail flush failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = writer.host_idx,
            .index_idx = writer.index_idx,
            .current = writer.current,
            .cursor = writer.cursor,
            .err = @errorName(err),
        });
    };
}

fn logWalTailSkipped(frame: *Frame, writer: *const wal.WalWriteFile, reason: []const u8) void {
    frame.logger.logger.warn("wal tail flush skipped", .{
        .ring_idx = frame.ring_idx,
        .host_idx = writer.host_idx,
        .index_idx = writer.index_idx,
        .current = writer.current,
        .cursor = writer.cursor,
        .flushed_upto = writer.flushed_upto,
        .reason = reason,
    });
}

fn drainOwnWriterBounded(frame: *Frame, writer: *wal.WalWriteFile, deadline_ns: u64) void {
    while (true) {
        if (writer.faulted or writer.closed) return;
        if (writer.isQuiet()) return;
        if (!writer.flush_in_flight) {
            pumpWalFlush(frame, writer);
            if (!writer.flush_in_flight) {
                // Nothing to submit, or the submission is blocked by ring/slot
                // backpressure: skip it rather than park on a completion that
                // cannot arrive.
                return;
            }
        }
        while (writer.flush_in_flight) {
            if (writer.faulted) return;
            if (frame.ring.ring.popCQE()) |cqe| {
                stepCQE(frame, cqe);
                continue;
            }
            if (zigring.monotonicNs() >= deadline_ns) return;
            const pause = std.os.linux.timespec{ .sec = 0, .nsec = 100 * std.time.ns_per_us };
            _ = std.os.linux.nanosleep(&pause, null);
        }
    }
}

/// Completes a hard stop: flush this index's WAL tails best-effort, close the
/// links and report.
pub fn finishHardStop(frame: *Frame) void {
    flushOwnWalTails(frame);
    teardownLinks(frame);
    if (frame.logic) |logic| logic.logCounters(&frame.logger.logger);
    reportDone(frame.ctrl, frame.ring, frame.ring_idx);
}

/// Finishes a soft drain once every report condition holds; returns false and
/// leaves the frame running while any condition is still outstanding.
pub fn finishSoftDrain(frame: *Frame) bool {
    if (!softDrainReady(frame)) return false;
    flushOwnWalTails(frame);
    teardownLinks(frame);
    if (frame.logic) |logic| logic.logCounters(&frame.logger.logger);
    reportDone(frame.ctrl, frame.ring, frame.ring_idx);
    return true;
}

/// Whether an otherwise idle pass may park the ring.
///
/// A pending snapshot push forbids parking: nothing but this thread would send
/// it, so the kernel has no reason to wake the thread that is waiting for its
/// own submission. A visible completion also keeps the pass spinning; the race
/// between this check and `park` is resolved by `io_uring_enter(GETEVENTS)`
/// itself, because the ring is always ready to take another completion.
pub fn mayPark(frame: *const Frame) bool {
    return frame.snap.pending_push == null and !frame.ring.ring.checkCQNotEmpty();
}

/// Applies one `ShutdownDemandIdx`: the soft kind stops new sessions and lets
/// the established ones finish, the hard kind stops on the loop's next pass.
///
/// Only the two flags move here; the teardown and the report stay in the loop,
/// so every kind of demand ends in the same place. A repeated demand moves
/// nothing: the drain is one-way, and a hard demand after a soft one keeps
/// both flags. The soft drain also closes the accept gate, so the front stops
/// routing new connections here (§6).
///
/// `kind` is the projection's reading of the demand; `res` is only here so an
/// unknown value can be logged verbatim.
fn onShutdownDemand(frame: *Frame, kind: cqe_view.ShutdownKind, res: i32) void {
    switch (kind) {
        .soft => {
            if (frame.soft_draining) return;
            frame.soft_draining = true;
            frame.snapshot_transfers_closed = true;
            cancelActiveSnapshotTransfers(frame);
            frame.ctrl.setAccepting(frame.index_idx, false);
            frame.logger.logger.info("index soft shutdown", .{ .ring_idx = frame.ring_idx });
        },
        .hard => {
            if (frame.stopping) return;
            frame.stopping = true;
            frame.snapshot_transfers_closed = true;
            cancelActiveSnapshotTransfers(frame);
            // The process is coming down: drop any waiting snapshot procedure
            // and queued unstarted adoption without awaiting a reply the
            // elephant will not send; in-flight adoption stays for exit/recovery.
            frame.snap.abandonProcedure(frame.host());
            frame.snap.abandonAdoptions(frame.host());
            frame.logger.logger.info("index hard shutdown", .{ .ring_idx = frame.ring_idx });
        },
        // `MSG_RING` hands the sender's `msg_result` over verbatim, so an
        // unknown value is a vocabulary mismatch, not a stop.
        .unknown => frame.logger.logger.warn("index ignored an unknown shutdown demand", .{
            .ring_idx = frame.ring_idx,
            .res = res,
        }),
    }
}

/// Steps one completion of the thread's own ring: the projection reads it once,
/// and `dispatch` acts on the event. Named so the bounded drain of the swap
/// (§3.4) reuses exactly this dispatch.
pub fn stepCQE(frame: *Frame, cqe: zigring.CQE) void {
    dispatch(frame, cqe_view.of(.{
        .ring_slots = &frame.ring.slots,
        .cross_slots = &frame.ctrl.cross_slots,
    }, cqe));
}

/// The one place a completion changes the frame: the slot is retired first,
/// then the event is routed (§2).
///
/// The order matters. Retiring before the leaf means a leaf that re-arms the
/// same index cannot have the new operation retired behind its back (§2.1), and
/// a leaf whose link entry has vanished does not leave the slot busy (§8.3).
pub fn dispatch(frame: *Frame, view: cqe_view.CQEView) void {
    // A rejection is routed by the slot: the view carries the errno but not the
    // operation, so the context is read before retirement erases it.
    const failed: ?slots.TaskCtx = switch (view) {
        .ioring_reject => |reject| frame.ring.slots.get(reject.task_idx),
        else => null,
    };
    if (retireSlot(view)) |task_idx| frame.ring.slots.del(task_idx);

    switch (view) {
        // Nothing to dispatch: a reserved index, a slot this ring does not own,
        // or a standalone timeout, whose slot went with the retirement above.
        .ignored => {},
        .ioring_reject => |reject| dispatchReject(frame, reject, failed),
        .control => |control| switch (control) {
            // The launch broadcast is a no-op for an index: it ignores the
            // socket fd and keeps working off its own ring.
            .start_work => {},
            // The process' shutdown demand: the projection already read `res`
            // into a kind; the value itself is only worth a log.
            .shutdown_demand => |demand| onShutdownDemand(frame, demand.kind, demand.res),
            .wheel_tick => onWheelTick(frame),
            .inflight_tick => onInflightTick(frame),
        },
        .snapshot => |snapshot_event| switch (snapshot_event) {
            // The repeating snapshot ticker's own timeout completion (§1.1).
            .tick => frame.snap.onTick(frame.host()),
            .reply => |reply| {
                takeCrossTask(frame, reply.cross_slot);
                frame.snap.onReply(frame.host(), reply.task);
            },
        },
        .client => |client| switch (client) {
            // A cross-task hand-over: the front passes a socket or reports its
            // own dial's outcome. The slot is released before the leaf.
            .link => |hand_over| {
                takeCrossTask(frame, hand_over.cross_slot);
                onClientLink(frame, hand_over.payload);
            },
            .compensation_link => |hand_over| {
                takeCrossTask(frame, hand_over.cross_slot);
                onCompensationLink(frame, hand_over.payload);
            },
            .compensation_link_failed => |hand_over| {
                takeCrossTask(frame, hand_over.cross_slot);
                onCompensationLinkFailed(frame, hand_over.payload);
            },
            // The four fixed-file completions of the pool. Their ring slot is
            // already retired, so no leaf here touches the slot table.
            .recv => |event| onClientRecv(frame, event),
            // `res == 0`: the peer closed the connection.
            .recv_closed => |event| onClientRecvClosed(frame, event),
            .send => |event| onClientSend(frame, event),
            .close => |event| onClientClose(frame, event),
        },
        .p2p_consensus => |event| switch (event) {
            .link => |hand_over| {
                takeCrossTask(frame, hand_over.cross_slot);
                onPeerLink(frame, hand_over.payload);
            },
            // The dial and the handshake. Their ring slot is already retired,
            // so no leaf here touches the slot table.
            .connect => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onConnect(frame, entry, leaf),
            .connect_deadline => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onConnectDeadline(frame, entry, leaf),
            .greet_send => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onGreetSend(frame, entry, leaf),
            .verdict_read => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onVerdictRead(frame, entry, leaf),
            .verdict_closed => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onVerdictClosed(frame, entry, leaf),
            .reply_deadline => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onReplyDeadline(frame, entry, leaf),
            .retry_timer => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onRetryTimer(frame, entry, leaf),
            // The stream, its frames and the liveness clocks.
            .greeting_send => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onGreetingSend(frame, entry, leaf),
            .frame_send => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onFrameSendPlaced(frame, entry, leaf),
            .frame_recv => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onFrameRecv(frame, entry, leaf),
            .frame_closed => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onFrameClosed(frame, entry, leaf),
            // A descriptor was retired: the leaf only traces it, so it needs no
            // entry of its own.
            .peer_close => |leaf| onPeerClose(frame, leaf),
            .pulse => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onPulse(frame, entry, leaf),
            .predicate_timeout => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onPredicateTimeout(frame, entry, leaf),
            .keepalive_tick => |leaf| if (linkEntry(frame, leaf.link.host_idx)) |entry| onKeepaliveTick(frame, entry, leaf),
        },
        // The dispatcher retired the completion's slot; the flush leaf only
        // steps the writer and the read leaf pulls what the completed block
        // landed before arming the next one.
        .wal => |wal_event| switch (wal_event) {
            .flush => |leaf| {
                onWalFlush(frame, leaf.writer, .{ .ok = leaf.wrote });
            },
            .file_read => |leaf| {
                onWalRead(frame, leaf.process, leaf.offset, .{ .ok = leaf.got });
            },
        },
    }
}

/// The slot this view retires before its leaf runs, or null when it owns none:
/// a reserved index, a cross-task hand-over, or a repeating ticker that is
/// still armed (§2.2).
fn retireSlot(view: cqe_view.CQEView) ?u64 {
    return switch (view) {
        // `reservedView` never sends a reserved index to the tracked leaves,
        // but the projection's fallback does: such an index owns no slot.
        .ignored => |ignored| if (cqe_view.isReserved(ignored.task_idx))
            null
        else
            ignored.task_idx,
        // A non-final rejection leaves a repeating ticker armed, and a reserved
        // index with a negative `res` owns no slot either.
        .ioring_reject => |reject| if (reject.final and !cqe_view.isReserved(reject.task_idx))
            reject.task_idx
        else
            null,
        // The control completions and the snapshot ticker are reserved: nothing
        // in the slot table belongs to them.
        .control => null,
        .snapshot => null,
        // A hand-over retires its cross-task slot, never a ring slot.
        .client => |client| switch (client) {
            .link => null,
            .compensation_link => null,
            .compensation_link_failed => null,
            .recv => |event| event.task_idx,
            .recv_closed => |event| event.task_idx,
            .send => |event| event.task_idx,
            .close => |event| event.task_idx,
        },
        .p2p_consensus => |event| switch (event) {
            .link => null,
            .connect => |leaf| leaf.task_idx,
            .connect_deadline => |leaf| leaf.task_idx,
            .greet_send => |leaf| leaf.task_idx,
            .verdict_read => |leaf| leaf.task_idx,
            .verdict_closed => |leaf| leaf.task_idx,
            .reply_deadline => |leaf| leaf.task_idx,
            .retry_timer => |leaf| leaf.task_idx,
            .greeting_send => |leaf| leaf.task_idx,
            .peer_close => |leaf| leaf.task_idx,
            // The ticker keeps its slot across ticks, so only its final
            // completion retires it.
            .keepalive_tick => |leaf| if (leaf.final) leaf.task_idx else null,
            .predicate_timeout => |leaf| leaf.task_idx,
            .pulse => |leaf| leaf.task_idx,
            .frame_send => |leaf| leaf.task_idx,
            .frame_recv => |leaf| leaf.task_idx,
            .frame_closed => |leaf| leaf.task_idx,
        },
        .wal => |wal_event| switch (wal_event) {
            .flush => |flush| flush.task_idx,
            .file_read => |read| read.task_idx,
        },
    };
}

/// Retires a rejected completion. The slot is already gone, so the reaction
/// comes from the context read before the retirement.
///
/// Every context this ring can hold has a row here, and the front-owned ones are
/// spelled out as no-ops instead of folded into an `else`: a context that moves
/// to this ring then fails to compile until it gets a row of its own.
fn dispatchReject(frame: *Frame, reject: cqe_view.Reject, failed: ?slots.TaskCtx) void {
    const ctx = failed orelse return;
    switch (ctx) {
        // `retireSlot` already retired it: canceling a standalone timeout has
        // nothing left to do.
        .timeout => {},
        // A refused pool operation: the connection cannot continue, and the
        // identity it keeps is the slot number the context carries.
        .client_recv => |recv| onClientRecvFailed(frame, failedClient(reject.task_idx, recv.conn), reject.errno),
        .client_send => |send| onClientSendFailed(frame, failedClient(reject.task_idx, send.conn), reject.errno),
        .client_close => |close| onClientCloseFailed(frame, failedClient(reject.task_idx, close.conn), reject.errno),
        // A refused dial or handshake operation. The cancellations of its
        // timers land here too: `failDial` has already cleared the field, so
        // the leaf finds a stale task number and returns.
        .connect => |dial| if (linkEntry(frame, dial.host_idx)) |entry|
            onConnectFailed(frame, entry, failedLink(reject.task_idx, dial), reject.errno),
        .connect_deadline => |deadline| if (linkEntry(frame, deadline.host_idx)) |entry|
            onConnectDeadline(frame, entry, failedLink(reject.task_idx, deadline)),
        .greet_send => |send| if (linkEntry(frame, send.host_idx)) |entry|
            onGreetSendFailed(frame, entry, failedLink(reject.task_idx, send), reject.errno),
        .verdict_read => |read| if (linkEntry(frame, read.host_idx)) |entry|
            onVerdictReadFailed(frame, entry, failedLink(reject.task_idx, read), reject.errno),
        .reply_deadline => |deadline| if (linkEntry(frame, deadline.host_idx)) |entry|
            onReplyDeadline(frame, entry, failedLink(reject.task_idx, deadline)),
        .retry_timer => |retry| if (linkEntry(frame, retry.host_idx)) |entry|
            onRetryTimer(frame, entry, failedLink(reject.task_idx, retry)),
        // A refused stream operation: the stream cannot continue, so the link
        // dies with it.
        .greeting_send => |greet| if (linkEntry(frame, greet.host_idx)) |entry|
            onGreetingSendFailed(frame, entry, failedLink(reject.task_idx, greet), reject.errno),
        .frame_send => |send| if (linkEntry(frame, send.host_idx)) |entry|
            onFrameSendFailed(frame, entry, failedLink(reject.task_idx, send), send.record, reject.errno),
        .frame_recv => |recv| if (linkEntry(frame, recv.host_idx)) |entry|
            onFrameRecvFailed(frame, entry, failedLink(reject.task_idx, recv), reject.errno),
        // The descriptor is gone either way: the trace never needed its result.
        .peer_close => |close| onPeerClose(frame, failedLink(reject.task_idx, close)),
        .pulse => |pulse| if (linkEntry(frame, pulse.host_idx)) |entry|
            onPulseFailed(frame, entry, failedLink(reject.task_idx, pulse), reject.errno),
        // A canceled one-shot clock: `resolveProbe`/`dropCandidate` already
        // cleared the field before their cancel landed.
        .predicate_timeout => |deadline| if (linkEntry(frame, deadline.host_idx)) |entry|
            onPredicateTimeout(frame, entry, failedLink(reject.task_idx, deadline)),
        // A canceled ticker: `final` is set, so this is the last tick, and the
        // slot was retired above.
        .keepalive_tick => |tick| if (linkEntry(frame, tick.host_idx)) |entry|
            onKeepaliveTick(frame, entry, .{
                .task_idx = reject.task_idx,
                .link = cqe_view.linkOf(tick),
                .final = reject.final,
            }),
        // A refused WAL operation: the errno goes into the same result leaf
        // the accepted path uses. The dispatcher already retired the slot.
        .wal_flush => |flush| {
            onWalFlush(frame, flush.writer, .{ .err = reject.errno });
        },
        .file_read => |read| {
            onWalRead(frame, read.file_process, read.offset, .{ .err = reject.errno });
        },
        // Front-owned contexts: their completions are dispatched on the front's
        // own ring, so this dispatcher never sees them.
        .accept,
        .peer_accept,
        .greet_read,
        .greet_deadline,
        .reply_send,
        .recv,
        .close,
        .accept_once,
        .logging,
        .comp_connect,
        .comp_greet_send,
        .comp_greet_read,
        .comp_reply_read,
        .comp_deadline,
        .client_greet_read,
        .client_ack_send,
        .client_deadline,
        => {},
        // A placeholder never armed on the ring, so never completed either.
        .idle => {},
    }
}

/// The identity a rejected client operation still has after its ring slot is
/// gone: the operation is known by the pool slot the context carries, never by
/// the completion.
fn failedClient(task_idx: u64, conn: u16) cqe_view.ClientConn {
    return .{ .task_idx = task_idx, .conn = conn };
}

/// The identity a rejected peer operation still has after its ring slot is
/// gone: the context read before the retirement names the link.
fn failedLink(task_idx: u64, ctx: anytype) cqe_view.LinkEvent {
    return .{ .task_idx = task_idx, .link = cqe_view.linkOf(ctx) };
}

/// Releases a cross-task slot, then re-captures the stream window's cursors.
///
/// The view holds the payload by value, so the producer may reuse the slot at
/// once. The reply's `MSG_RING` was a direct push into this ring, so it moved
/// the SQ tail past the window's cursors: the order is release, then resync,
/// then the leaf (§4.1).
fn takeCrossTask(frame: *Frame, cross_slot: u32) void {
    frame.ctrl.cross_slots.release(cross_slot);
    frame.snap.resync(frame.host());
}

/// What one WAL read operation reported: bytes landed, or the OS error.
const ReadDone = union(enum) { ok: usize, err: std.os.linux.E };

/// Submits one flush run of `writer` through this thread's ring, parking it
/// when the window or slot table refuses it.
pub fn pumpWalFlush(frame: *Frame, writer: *wal.WalWriteFile) void {
    const op = writer.nextFlush() orelse return;
    const task_idx = frame.ring.slots.add(.{ .wal_flush = .{ .writer = writer } }) catch {
        writer.parkFlush();
        return;
    };
    frame.ring.sqstream.pushWriteOffset(
        res_handle.borrow(&writer.fd),
        task_idx,
        op.offset,
        op.data.ptr,
        op.data.len,
        .{},
        std.os.linux.RWF.DSYNC,
    ) orelse {
        frame.ring.slots.del(task_idx);
        writer.parkFlush();
        return;
    };
    frame.ring.sqstream.commit() catch {
        frame.ring.slots.del(task_idx);
        writer.fault(.IO);
        return;
    };
}

/// Retries every live pair writer's pending flush once per loop pass. The
/// consensus persistence append pumps on success, but a submission refused by
/// a momentarily full ring parks its writer; this pass resumes it.
fn pumpPairWriters(frame: *Frame) void {
    for (frame.ctrl.wal_writers) |maybe| {
        const writer = maybe orelse continue;
        if (writer.flush_in_flight) continue;
        pumpWalFlush(frame, writer);
    }
}

/// One WAL flush completion: retire the writer's run, update the window's
/// frontiers and fault state, then submit its next run.
fn onWalFlush(frame: *Frame, writer: *wal.WalWriteFile, done: wal.FlushDone) void {
    writer.onFlushDone(done);
    frame.snap.onFlush(frame.host(), writer);
    frame.snap.onWriterFault(frame.host(), writer);
    if (!writer.faulted) pumpWalFlush(frame, writer);
}

/// One block of a WAL read walk: the block lands, its records are pulled out,
/// and the next block arms.
fn onWalRead(
    frame: *Frame,
    process: *wal.FileReadProcess,
    offset: u64,
    done: ReadDone,
) void {
    switch (done) {
        .err => logWalReadFailure(frame, offset, error.IO),
        .ok => |got| {
            process.consume(got);
            while (true) {
                while (true) {
                    const maybe = process.nextRecord() catch |err| {
                        logWalReadFailure(frame, offset, err);
                        return;
                    };
                    const record = maybe orelse break;
                    _ = record;
                }
                if (process.done) return;

                const request = process.advance() catch |err| {
                    logWalReadFailure(frame, offset, err);
                    return;
                };
                const block = request orelse {
                    // A battery-only block was prepared; drain it on the next
                    // pass before advancing again.
                    continue;
                };
                const task_idx = frame.ring.slots.add(.{ .file_read = .{
                    .file_process = process,
                    .offset = block.offset,
                    .buf = block.dst,
                } }) catch |err| {
                    logWalReadFailure(frame, offset, err);
                    return;
                };
                if (frame.ring.sqstream.pushReadOffset(process.file.fd, task_idx, block.offset, block.dst, .{}) == null) {
                    frame.ring.slots.del(task_idx);
                    logWalReadFailure(frame, offset, error.RingFull);
                    return;
                }
                frame.ring.sqstream.commit() catch |err| {
                    frame.ring.slots.del(task_idx);
                    logWalReadFailure(frame, offset, err);
                    return;
                };
                return;
            }
        },
    }
}

fn logWalReadFailure(frame: *Frame, offset: u64, err: anyerror) void {
    frame.logger.logger.err("wal read failed", .{
        .ring_idx = frame.ring_idx,
        .offset = offset,
        .err = @errorName(err),
    });
    // A negative `res` on a WAL read is the stop's second trigger;
    // backpressure or a refused op only stops this walk.
    if (err == error.IO) frame.snap.onReadFault(frame.host());
}

/// The link table of this index thread, or null when the transport is dark.
fn linkTable(frame: *Frame) ?*resources.LinkTable {
    if (frame.ctrl.cfg.cluster == null) return null;
    if (frame.index_idx >= frame.ctrl.link_tables.len) return null;
    return &frame.ctrl.link_tables[frame.index_idx];
}

/// The installed entry for `host_idx`, or null when the link was never
/// promoted.
fn linkEntry(frame: *Frame, host_idx: u8) ?*cluster_transport.LinkEntry {
    const table = linkTable(frame) orelse return null;
    return table.get(host_idx);
}

fn setDeadlineSpec(spec: *std.os.linux.kernel_timespec, ns: i64) void {
    const total = @max(ns, 0);
    spec.* = .{
        .sec = @intCast(@divTrunc(total, std.time.ns_per_s)),
        .nsec = @intCast(@mod(total, std.time.ns_per_s)),
    };
}

pub fn nextBackoff(current: u64) u64 {
    if (current >= cluster_transport.RETRY_MAX) return cluster_transport.RETRY_MAX;
    return @min(current * 2, cluster_transport.RETRY_MAX);
}

fn peerAddressText(frame: *Frame, host_idx: u8) []const u8 {
    const text = frame.ctrl.cfg.cluster.?.peers[host_idx];
    if (std.mem.eql(u8, text, "localhost")) return "127.0.0.1";
    return text;
}

/// The lower host dials every higher host once recovery is done and before the
/// service loop (§3.1, §3.6).
pub fn dialPeers(frame: *Frame) void {
    const cfg = frame.ctrl.cfg;
    if (cfg.cluster == null) return;
    const own: u32 = cfg.host_index;
    const hosts = cfg.wal.hosts();
    var host: u32 = own + 1;
    while (host < hosts) : (host += 1) startDial(frame, @intCast(host));
}

fn startDial(frame: *Frame, host_idx: u8) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    const cluster = frame.ctrl.cfg.cluster orelse return;
    const table = linkTable(frame) orelse return;
    const entry = table.acquire(host_idx, frame.index_idx) catch |err| {
        frame.logger.logger.err("peer dial entry allocation failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = host_idx,
            .err = @errorName(err),
        });
        return;
    };
    if (entry.state != .none or entry.fd.isHeld()) return;

    entry.epoch +%= 1;
    entry.retry_pending = false;
    entry.verdict_filled = 0;
    entry.state = .greeting;

    entry.fd = frame.ctrl.dialPeerTcp() catch |err| {
        entry.state = .none;
        frame.logger.logger.warn("peer dial socket failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = host_idx,
            .err = @errorName(err),
        });
        armRetry(frame, entry);
        return;
    };
    const fd = frame.ctrl.borrowSocket(&entry.fd);

    setDeadlineSpec(&entry.connect_deadline_spec, cluster.handshake_timeout.value());
    const deadline_idx = frame.ring.slots.add(.{ .connect_deadline = .{
        .host_idx = host_idx,
        .epoch = entry.epoch,
    } }) catch |err| {
        failDial(frame, entry, @errorName(err));
        return;
    };
    entry.connect_deadline_task = deadline_idx;
    frame.ring.ring.pushTicker(deadline_idx, &entry.connect_deadline_spec, 1, .{}) catch |err| {
        frame.ring.slots.del(deadline_idx);
        entry.connect_deadline_task = null;
        failDial(frame, entry, @errorName(err));
        return;
    };

    const connect_idx = frame.ring.slots.add(.{ .connect = .{
        .host_idx = host_idx,
        .epoch = entry.epoch,
    } }) catch |err| {
        failDial(frame, entry, @errorName(err));
        return;
    };
    entry.connect_task = connect_idx;
    frame.ring.ring.pushConnectIp4(
        fd,
        connect_idx,
        peerAddressText(frame, host_idx),
        cluster.peer_port,
        .{},
    ) catch |err| {
        frame.ring.slots.del(connect_idx);
        entry.connect_task = null;
        failDial(frame, entry, @errorName(err));
    };
}

fn cancelTask(frame: *Frame, task: ?u64) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    const target = task orelse return;
    const cancel_idx = frame.ring.slots.add(.{ .timeout = .{} }) catch return;
    frame.ring.ring.pushCancel(cancel_idx, target, .{}) catch {
        frame.ring.slots.del(cancel_idx);
    };
}

fn cancelDial(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    cancelTask(frame, entry.connect_task);
    cancelTask(frame, entry.connect_deadline_task);
    cancelTask(frame, entry.greet_task);
    cancelTask(frame, entry.verdict_task);
    cancelTask(frame, entry.verdict_deadline_task);
    entry.connect_task = null;
    entry.connect_deadline_task = null;
    entry.greet_task = null;
    entry.verdict_task = null;
    entry.verdict_deadline_task = null;
}

fn armRetry(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    if (entry.retry_task != null) return;
    const delay = entry.retry_backoff;
    setDeadlineSpec(&entry.retry_spec, @intCast(delay));

    const task_idx = frame.ring.slots.add(.{ .retry_timer = .{
        .host_idx = entry.host_idx,
        .epoch = entry.epoch,
    } }) catch {
        entry.retry_pending = true;
        return;
    };
    entry.retry_task = task_idx;
    frame.ring.ring.pushTicker(task_idx, &entry.retry_spec, 1, .{}) catch |err| {
        frame.ring.slots.del(task_idx);
        entry.retry_task = null;
        entry.retry_pending = true;
        frame.logger.logger.warn("peer dial retry arm failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        return;
    };

    entry.retry_pending = false;
    entry.retry_backoff = nextBackoff(delay);
    frame.logger.logger.warn("peer dial retry armed", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .delay_ms = delay / std.time.ns_per_ms,
    });
}

/// Re-arms every retry whose ticker the ring refused on a previous pass.
fn pumpRetries(frame: *Frame) void {
    const table = linkTable(frame) orelse return;
    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (!entry.retry_pending or entry.retry_task != null) continue;
        armRetry(frame, entry);
    }
}

/// A failed dial: the descriptor is retired, the reorder state returns to zero
/// and the retry timer carries the exponential backoff (§3.6).
fn failDial(frame: *Frame, entry: *cluster_transport.LinkEntry, reason: []const u8) void {
    frame.logger.logger.warn("peer dial failed", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .reason = reason,
    });
    cancelDial(frame, entry);
    closeEntryFd(frame, entry);
    entry.state = .none;
    entry.resetConnection();
    armRetry(frame, entry);
}

/// Settles the dialer's connect: a completed connect writes the greet and arms
/// its send, a refused one fails the dial and leaves the retry timer to carry
/// the backoff. The slot is already retired by the dispatcher, so the freshness
/// check is the task number the entry still holds.
fn settleConnect(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    task_idx: u64,
    link: cqe_view.Link,
    result: ConnectResult,
) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    if (entry.connect_task != task_idx) return;
    entry.connect_task = null;
    if (entry.epoch != link.epoch) return;
    if (entry.state != .greeting or !entry.fd.isHeld()) return;

    // The connect settled: its bound has nothing left to time out.
    cancelTask(frame, entry.connect_deadline_task);
    entry.connect_deadline_task = null;

    switch (result) {
        .failed => failDial(frame, entry, "connect failed"),
        .connected => {
            cluster_transport.encodeGreet(.{
                .version = cluster_transport.VERSION,
                .host_idx = @intCast(frame.ctrl.cfg.host_index),
                .index_idx = frame.index_idx,
                .ring_ops_exponent = frame.ctrl.cfg.ring_ops_exponent,
                .compensators_digest = frame.ctrl.compensators_digest,
            }, &entry.greet);

            const task = frame.ring.slots.add(.{ .greet_send = .{
                .host_idx = entry.host_idx,
                .epoch = entry.epoch,
            } }) catch |err| {
                failDial(frame, entry, @errorName(err));
                return;
            };
            entry.greet_task = task;
            frame.ring.ring.pushSend(frame.ctrl.borrowSocket(&entry.fd), task, &entry.greet, cluster_transport.GREET_LEN, .{}) catch |err| {
                frame.ring.slots.del(task);
                entry.greet_task = null;
                failDial(frame, entry, @errorName(err));
            };
        },
    }
}

/// Settles the dialer's greet send: the verdict read and its bound are armed
/// only after every byte left, any other completion fails the dial.
fn settleGreetSend(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    task_idx: u64,
    link: cqe_view.Link,
    result: SendResult,
) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    if (entry.greet_task != task_idx) return;
    entry.greet_task = null;
    if (entry.epoch != link.epoch) return;
    if (entry.state != .greeting or !entry.fd.isHeld()) return;

    switch (result) {
        .failed => failDial(frame, entry, "greet send failed"),
        .sent => |sent| {
            if (sent != cluster_transport.GREET_LEN) {
                failDial(frame, entry, "greet send failed");
                return;
            }

            const cluster = frame.ctrl.cfg.cluster.?;
            entry.verdict_filled = 0;

            const read_idx = frame.ring.slots.add(.{ .verdict_read = .{
                .host_idx = entry.host_idx,
                .epoch = entry.epoch,
            } }) catch |err| {
                failDial(frame, entry, @errorName(err));
                return;
            };
            entry.verdict_task = read_idx;
            frame.ring.ring.pushRecv(frame.ctrl.borrowSocket(&entry.fd), read_idx, entry.reply[0..cluster_transport.REPLY_LEN], .{}) catch |err| {
                frame.ring.slots.del(read_idx);
                entry.verdict_task = null;
                failDial(frame, entry, @errorName(err));
                return;
            };

            setDeadlineSpec(&entry.verdict_deadline_spec, cluster.handshake_timeout.value());
            const deadline_idx = frame.ring.slots.add(.{ .reply_deadline = .{
                .host_idx = entry.host_idx,
                .epoch = entry.epoch,
            } }) catch |err| {
                failDial(frame, entry, @errorName(err));
                return;
            };
            entry.verdict_deadline_task = deadline_idx;
            frame.ring.ring.pushTicker(deadline_idx, &entry.verdict_deadline_spec, 1, .{}) catch |err| {
                frame.ring.slots.del(deadline_idx);
                entry.verdict_deadline_task = null;
                failDial(frame, entry, @errorName(err));
            };
        },
    }
}

/// Settles the dialer's read of the verdict: delivered bytes append until the
/// reply is whole, an orderly close and an error both fail the dial.
fn settleVerdictRead(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    task_idx: u64,
    link: cqe_view.Link,
    result: ReadResult,
) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    if (entry.verdict_task != task_idx) return;
    entry.verdict_task = null;
    if (entry.epoch != link.epoch) return;
    if (entry.state != .greeting or !entry.fd.isHeld()) return;

    switch (result) {
        .failed => failDial(frame, entry, "verdict read failed"),
        .closed => failDial(frame, entry, "peer closed before the verdict"),
        .got => |got| {
            entry.verdict_filled += got;
            if (entry.verdict_filled < cluster_transport.REPLY_LEN) {
                const read_idx = frame.ring.slots.add(.{ .verdict_read = .{
                    .host_idx = entry.host_idx,
                    .epoch = entry.epoch,
                } }) catch |err| {
                    failDial(frame, entry, @errorName(err));
                    return;
                };
                entry.verdict_task = read_idx;
                frame.ring.ring.pushRecv(frame.ctrl.borrowSocket(&entry.fd), read_idx, entry.reply[entry.verdict_filled..], .{}) catch |err| {
                    frame.ring.slots.del(read_idx);
                    entry.verdict_task = null;
                    failDial(frame, entry, @errorName(err));
                };
                return;
            }

            // The reply is whole: its bound has nothing left to time out.
            cancelTask(frame, entry.verdict_deadline_task);
            entry.verdict_deadline_task = null;
            onVerdictComplete(frame, entry);
        },
    }
}

fn onVerdictComplete(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    const cluster = frame.ctrl.cfg.cluster.?;
    const reply = cluster_transport.decodeReply(&entry.reply) catch {
        failDial(frame, entry, "verdict decode failed");
        return;
    };

    if (reply.verdict != .ok) {
        frame.logger.logger.warn("peer rejected the link", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .verdict = @tagName(reply.verdict),
            .address = peerAddressText(frame, entry.host_idx),
            .peer_port = cluster.peer_port,
        });
        failDial(frame, entry, "peer rejected the link");
        return;
    }

    if (reply.version != cluster_transport.VERSION or
        reply.ring_ops_exponent != frame.ctrl.cfg.ring_ops_exponent or
        reply.host_idx != entry.host_idx or
        reply.index_idx != frame.index_idx)
    {
        frame.logger.logger.warn("peer verdict identity mismatch", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .version = reply.version,
            .ring_ops_exponent = reply.ring_ops_exponent,
            .index_idx = reply.index_idx,
        });
        failDial(frame, entry, "verdict identity mismatch");
        return;
    }

    // The accept side has already checked the greet; this is the dialer's own
    // half of the registry agreement.
    if (!std.mem.eql(u8, &reply.compensators_digest, &frame.ctrl.compensators_digest)) {
        frame.logger.logger.warn("peer registry mismatch", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
        });
        failDial(frame, entry, "peer registry mismatch");
        return;
    }

    entry.state = .up;
    entry.markUp(zigring.monotonicNs());
    entry.retry_backoff = cluster_transport.RETRY_MIN;
    entry.retry_pending = false;
    entry.resetConnection();
    armReceive(frame, entry);
    armKeepalive(frame, entry);
    frame.logger.logger.info("peer link established", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .index_idx = entry.index_idx,
    });
    catchUpOnLinkUp(frame, entry.host_idx);
}

/// The dialer's connect completed: the greet goes out.
pub fn onConnect(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
) void {
    settleConnect(frame, entry, view.task_idx, view.link, .connected);
}

/// The dialer's connect was refused: the dial fails and the retry is armed.
pub fn onConnectFailed(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
    errno: std.os.linux.E,
) void {
    settleConnect(frame, entry, view.task_idx, view.link, .{ .failed = errno });
}

/// The connect bound expired: the connect is canceled and the dial fails. A
/// cancellation of the bound itself arrives after the field was cleared, and
/// the leaf then has nothing to do.
pub fn onConnectDeadline(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
) void {
    if (entry.connect_deadline_task != view.task_idx) return;
    entry.connect_deadline_task = null;
    if (entry.epoch != view.link.epoch) return;
    if (entry.state != .greeting) return;

    cancelTask(frame, entry.connect_task);
    entry.connect_task = null;
    failDial(frame, entry, "connect deadline");
}

/// The greet left whole: the verdict read is armed.
pub fn onGreetSend(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.Sent,
) void {
    settleGreetSend(frame, entry, view.task_idx, view.link, .{ .sent = view.sent });
}

/// The greet send was refused: the dial fails.
pub fn onGreetSendFailed(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
    errno: std.os.linux.E,
) void {
    settleGreetSend(frame, entry, view.task_idx, view.link, .{ .failed = errno });
}

/// Bytes of the verdict landed: appended, and the read re-armed until whole.
pub fn onVerdictRead(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.Got,
) void {
    settleVerdictRead(frame, entry, view.task_idx, view.link, .{ .got = view.got });
}

/// The peer closed before the verdict: the dial fails.
pub fn onVerdictClosed(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
) void {
    settleVerdictRead(frame, entry, view.task_idx, view.link, .closed);
}

/// The verdict read was refused: the dial fails.
pub fn onVerdictReadFailed(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
    errno: std.os.linux.E,
) void {
    settleVerdictRead(frame, entry, view.task_idx, view.link, .{ .failed = errno });
}

/// The verdict bound expired: the read is canceled and the dial fails.
pub fn onReplyDeadline(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
) void {
    if (entry.verdict_deadline_task != view.task_idx) return;
    entry.verdict_deadline_task = null;
    if (entry.epoch != view.link.epoch) return;
    if (entry.state != .greeting) return;

    cancelTask(frame, entry.verdict_task);
    entry.verdict_task = null;
    failDial(frame, entry, "verdict deadline");
}

/// The retry timer fired: the next attempt starts now.
pub fn onRetryTimer(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
) void {
    if (entry.retry_task != view.task_idx) return;
    entry.retry_task = null;
    if (entry.epoch != view.link.epoch) return;
    if (entry.state != .none or entry.fd.isHeld()) return;
    startDial(frame, entry.host_idx);
}

/// Whether restart background work is suppressed on this index thread.
pub fn backgroundSuppressed(frame: *const Frame) bool {
    const logic = frame.logic orelse return false;
    return logic.restartBackgroundSuppressed();
}

/// Whether this index thread may accept new client connections. Cold start and
/// dev mode (`.idle`) and `.operational` are ready; every non-operational
/// restart phase refuses clients.
pub fn clientReady(frame: *const Frame) bool {
    const logic = frame.logic orelse return true;
    return logic.clientReady();
}

/// Synchronizes the per-index client accept gate with the restart phase. The
/// peer gate is independent and already open from WAL recovery; only the
/// client gate follows `.operational` readiness.
pub fn syncClientReadiness(frame: *Frame) void {
    const ready = clientReady(frame);
    if (frame.ctrl.acceptsClient(frame.index_idx) == ready) return;
    frame.ctrl.setClientAccepting(frame.index_idx, ready);
}

/// Entry condition for the per-index restart state machine: clustered mode
/// (not dev mode and not a single-host group) with durable prior state found
/// by snapshot/WAL recovery. Cold start, dev mode and single-host groups never
/// enter a restart phase.
pub fn restartEntryCondition(ctrl: *const resources.Controller, outcome: snapshot.RecoveryOutcome) bool {
    if (ctrl.cfg.cluster == null) return false;
    if (ctrl.cfg.wal.hosts() <= 1) return false;
    return outcome.durable_prior_state;
}

/// Startup order steps 2 and 8: called once after snapshot/WAL recovery for
/// this index thread. Begins the restart state machine when the entry
/// condition holds, then emits the one-per-index `startup_recovery` diagnostic
/// record. The event is observability only; client readiness remains gated on
/// `.operational` through `syncClientReadiness`.
pub fn beginIndexStartup(frame: *Frame, outcome: snapshot.RecoveryOutcome) void {
    const logic = frame.logic orelse return;
    const own = ownHost(frame);
    if (own >= logic.states.len) return;
    // Process restart: catch-up sessions and buffers are runtime-only and
    // start empty. Sync the restored log reset generations before recovery
    // queues any post-recovery catch-up work.
    resetAllCatchUpRuntime(frame);
    var gen_idx: usize = 0;
    while (gen_idx < logic.logs.len and gen_idx < frame.catch_up_reset_gen.len) : (gen_idx += 1) {
        frame.catch_up_reset_gen[gen_idx] = logic.logResetGeneration(@intCast(gen_idx));
    }
    const restart = restartEntryCondition(frame.ctrl, outcome);
    if (restart) {
        frame.restart_armed = true;
        logic.beginRestart(own);
    }
    const state_id = logic.states[own].state;
    if (logic.lifecycle) |emitter| {
        emitter.startupRecovery(
            own,
            state_id,
            state.epochOf(state_id),
            outcome.durable_prior_state,
            logic.restartPhase(),
        );
    }
    // Reconcile a recovered peer-authored isolation or a recovered own
    // chain's state before the link view can drive a new proposal. A fresh
    // durable-prior restart with no recovered isolation stays `.isolating`.
    if (restart) logic.reconcileRestart(0);
    // Logs whose applied frontier is behind their recovered/observed frontier
    // queue for catch-up as soon as links become available.
    queueCatchUpAfterRecovery(frame);
}

/// One wheel tick of the own restart probe. The link view is this index
/// thread's own view (`reachableCount >= quorum`, the same rule as survivor
/// scheduling); the planned own `isolate` is committed and published through
/// the existing mutation path. Missing quorum, link loss, `Backpressured` and
/// inflight timeouts are retried by the driver on later wheel ticks with
/// bounded pacing and never change the selected branch.
pub fn restartTick(frame: *Frame, now_ns: u64) void {
    if (!frame.restart_armed) return;
    const logic = frame.logic orelse return;
    const own = ownHost(frame);
    if (own >= logic.states.len) return;
    const view = survivorView(frame);
    const planned = logic.onRestartTick(view, now_ns) catch |err| {
        switch (err) {
            error.Backpressured => {},
            else => frame.logger.logger.err("restart isolation planning failed", .{
                .ring_idx = frame.ring_idx,
                .index_idx = frame.index_idx,
                .err = @errorName(err),
            }),
        }
        syncClientReadiness(frame);
        return;
    } orelse {
        syncClientReadiness(frame);
        return;
    };
    commitPlans(frame, own, planned.slice());
    syncClientReadiness(frame);
}

/// Startup order step 5 and post-finalization readiness: the client gate
/// follows `.operational`, and once the own branch is operational/idle the
/// chain drive gate is cleared through `resumeRecoveredChains` with the
/// current link view, preserving the scan of finished/unfinished survivor
/// chains for other lost hosts. No survivor duty runs while the own restart
/// is non-operational because `resumeSurvivorChains` is suppressed until then.
pub fn settleOperationalStartup(frame: *Frame, now_ns: u64) void {
    syncClientReadiness(frame);
    if (!clientReady(frame)) return;
    resumeSurvivorChains(frame, now_ns);
}

/// Whether the front may still hand this index connections: the thread is
/// serving, not draining, the client readiness gate is open and the per-index
/// client accept gate is open.
fn clientGateOpen(frame: *const Frame) bool {
    if (!clientReady(frame)) return false;
    if (!frame.ctrl.acceptsClient(frame.index_idx)) return false;
    if (frame.snap.serve != .serving) return false;
    if (frame.soft_draining) return false;
    return !frame.links_closed;
}

/// The served endpoint of a name, or null when the number names nothing.
fn clientEndpoint(frame: *const Frame, compensator_id: u16) ?state.CompensatorEndpoint {
    const name = frame.ctrl.compensatorNameOf(compensator_id) orelse return null;
    return frame.ctrl.compensatorEndpoint(name);
}

/// Puts `accepted` into the pool: one slot of the fixed-file table, one receive
/// armed and the liveness clock started. The socket changes owner here.
pub fn installClientConn(
    frame: *Frame,
    accepted: *res_handle.SocketHandle,
    compensator_id: u16,
    addr_idx: ?u8,
    ping_timeout_s: u16,
    pulse_refresh_ms: u16,
) void {
    const pool = frame.pool orelse {
        frame.ctrl.closeSocket(accepted);
        return;
    };

    // The pool key of a dialed address is unique (§8.1). A connection that came
    // through the direct greeting claims no address, so it never collides.
    if (addr_idx) |address| {
        if (pool.findKey(compensator_id, address)) |earlier| {
            frame.logger.logger.warn("duplicate client pool key, closing the later connection", .{
                .ring_idx = frame.ring_idx,
                .compensator_id = compensator_id,
                .addr_idx = address,
                .earlier_slot = earlier,
            });
            frame.ctrl.closeSocket(accepted);
            return;
        }
    }

    const slot = pool.acquire() orelse {
        frame.logger.logger.warn("client pool is full, closing the connection", .{
            .ring_idx = frame.ring_idx,
            .compensator_id = compensator_id,
            .conns = pool.conns.len,
        });
        frame.ctrl.closeSocket(accepted);
        return;
    };

    frame.ctrl.updateClientFile(frame.ring, slot, frame.ctrl.borrowSocket(accepted)) catch |err| {
        frame.logger.logger.err("client connection could not enter the file table", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .err = @errorName(err),
        });
        pool.release(slot);
        frame.ctrl.closeSocket(accepted);
        return;
    };

    const conn = pool.at(slot).?;
    frame.ctrl.moveSocket(&conn.fd, accepted);
    conn.live = true;
    conn.compensator_id = compensator_id;
    conn.addr_idx = addr_idx;
    conn.ping_timeout_s = ping_timeout_s;
    conn.pulse_refresh_ms = pulse_refresh_ms;
    conn.filled = 0;
    conn.recv_pos = 0;
    conn.last_frame_ns = zigring.monotonicNs();
    conn.ping_sent = false;
    conn.close_after_send = false;

    armClientRecv(frame, pool, slot);
    frame.logger.logger.info("client connection installed", .{
        .ring_idx = frame.ring_idx,
        .slot = slot,
        .compensator_id = compensator_id,
        .addr_idx = addr_idx orelse 0,
        .pooled = addr_idx != null,
    });
}

/// The front handed a freshly accepted client socket over after greeting it
/// (§4.1). The front chose the index, answered the greeting and settled the
/// timeouts; this thread starts at the first frame after the greeting.
pub fn onClientLink(frame: *Frame, link: cross_task.Payload.ClientLink) void {
    var accepted = frame.ctrl.adoptSocket(link.fd);

    if (link.index_idx != frame.index_idx) {
        frame.logger.logger.warn("client link refused: foreign index", .{
            .ring_idx = frame.ring_idx,
            .index_idx = frame.index_idx,
            .link_index_idx = link.index_idx,
        });
        frame.ctrl.closeSocket(&accepted);
        return;
    }
    if (!clientGateOpen(frame)) {
        frame.logger.logger.warn("client link refused: not_accepting", .{
            .ring_idx = frame.ring_idx,
            .index_idx = frame.index_idx,
            .wal_serve = @tagName(frame.snap.serve),
        });
        frame.ctrl.closeSocket(&accepted);
        return;
    }

    installClientConn(frame, &accepted, link.compensator_id, null, link.ping_timeout_s, link.pulse_refresh_ms);
}

/// The front finished the reverse greeting of one requested address (§9.2).
/// The link slot carries no address number, so the request this index made is
/// what names it.
pub fn onCompensationLink(frame: *Frame, link: cross_task.Payload.CompensationLink) void {
    var accepted = frame.ctrl.adoptSocket(link.fd);

    if (link.index_idx != frame.index_idx) {
        frame.logger.logger.warn("compensation link refused: foreign index", .{
            .ring_idx = frame.ring_idx,
            .index_idx = frame.index_idx,
            .link_index_idx = link.index_idx,
        });
        frame.ctrl.closeSocket(&accepted);
        return;
    }
    if (!clientGateOpen(frame)) {
        frame.logger.logger.warn("compensation link refused: not_accepting", .{
            .ring_idx = frame.ring_idx,
            .index_idx = frame.index_idx,
        });
        frame.ctrl.closeSocket(&accepted);
        return;
    }

    const pool = frame.pool orelse {
        frame.ctrl.closeSocket(&accepted);
        return;
    };
    const addr_idx = pool.takePending(link.compensator_id) orelse blk: {
        frame.logger.logger.warn("compensation link without a requested address", .{
            .ring_idx = frame.ring_idx,
            .compensator_id = link.compensator_id,
        });
        break :blk null;
    };
    installClientConn(frame, &accepted, link.compensator_id, addr_idx, link.ping_timeout_s, link.pulse_refresh_ms);
}

/// The dial of one address failed. The reason stays in the front's log; the head
/// is already delayed by its own record, so this is a line and nothing more
/// (§9.1).
pub fn onCompensationLinkFailed(frame: *Frame, failed: cross_task.Payload.CompensationLinkFailed) void {
    frame.logger.logger.warn("compensation link failed", .{
        .ring_idx = frame.ring_idx,
        .compensator_id = failed.compensator_id,
        .addr_idx = failed.addr_idx,
    });
    const pool = frame.pool orelse return;
    pool.dropPending(failed.compensator_id, failed.addr_idx);
}

/// Arms the one receive of a live connection, reading into whatever space is
/// left of its buffer. A ring that refuses leaves the arm to the next pass.
fn armClientRecv(frame: *Frame, pool: *resources.ClientPool, slot: u16) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    const conn = pool.at(slot) orelse return;
    if (!conn.live or conn.recv_task != null) return;
    // Nothing can land on the consumed prefix now, so it leaves the buffer
    // before the next receive is armed past it.
    if (conn.recv_pos != 0) {
        const left = conn.filled - conn.recv_pos;
        std.mem.copyForwards(u8, conn.recv[0..left], conn.recv[conn.recv_pos..conn.filled]);
        conn.filled = left;
        conn.recv_pos = 0;
    }
    if (conn.filled >= conn.recv.len) {
        failClientConn(frame, pool, slot, .frame_too_large);
        return;
    }

    const task = frame.ring.slots.add(.{ .client_recv = .{ .conn = slot } }) catch |err| {
        frame.logger.logger.err("client receive could not be armed", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .err = @errorName(err),
        });
        closeClientConn(frame, pool, slot);
        return;
    };
    conn.recv_task = task;
    frame.ring.ring.pushRecvFixed(slot, task, conn.recv[conn.filled..], .{}) catch |err| {
        frame.ring.slots.del(task);
        conn.recv_task = null;
        if (err == error.RingFull) return;
        frame.logger.logger.err("client receive could not be armed", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .err = @errorName(err),
        });
        closeClientConn(frame, pool, slot);
    };
}

/// Arms the connection's one queued answer, if any.
fn armClientSend(frame: *Frame, pool: *resources.ClientPool, slot: u16) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    const conn = pool.at(slot) orelse return;
    if (!conn.live or conn.send_task != null or conn.send_len == 0) return;

    const task = frame.ring.slots.add(.{ .client_send = .{ .conn = slot } }) catch |err| {
        frame.logger.logger.err("client answer could not be armed", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .err = @errorName(err),
        });
        closeClientConn(frame, pool, slot);
        return;
    };
    conn.send_task = task;
    frame.ring.ring.pushSendFixed(slot, task, conn.send.ptr, conn.send_len, .{}) catch |err| {
        frame.ring.slots.del(task);
        conn.send_task = null;
        if (err == error.RingFull) return;
        frame.logger.logger.err("client answer could not be armed", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .err = @errorName(err),
        });
        closeClientConn(frame, pool, slot);
    };
}

/// Encodes one frame into the connection's send buffer and arms it. A false
/// answer means nothing left the slot: the connection is closing or could not
/// take the frame.
fn sendClientFrame(
    frame: *Frame,
    pool: *resources.ClientPool,
    slot: u16,
    op: client_protocol.Op,
    args: client_protocol.Args,
) bool {
    const conn = pool.at(slot) orelse return false;
    if (!conn.live) return false;
    // The one send buffer belongs to the frame in flight; overwriting it would
    // desynchronise that send.
    if (conn.send_task != null or conn.send_len != 0) return false;
    conn.send_len = client_protocol.encodeFrame(conn.send, op, args) catch |err| {
        frame.logger.logger.err("client answer could not be encoded", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .op = @tagName(op),
            .err = @errorName(err),
        });
        closeClientConn(frame, pool, slot);
        return false;
    };
    armClientSend(frame, pool, slot);
    return true;
}

/// The client connection pump: a receive the ring refused, an answer still
/// queued and a session answer waiting for its connection are all retried once
/// per pass. The compensation deliveries get their step in the same pass: a
/// connection that just freed its send buffer carries the next frame now, not
/// at the next tick.
pub fn drainClientConns(frame: *Frame) void {
    const pool = frame.pool orelse return;
    answerReady(frame);
    deliveryPump(frame, zigring.monotonicNs());
    for (pool.conns, 0..) |*conn, idx| {
        if (!conn.live) continue;
        const slot: u16 = @intCast(idx);
        armClientSend(frame, pool, slot);
        if (conn.send_len == 0 and conn.send_task == null and conn.filled != 0) {
            clientFrames(frame, pool, slot);
        }
        armClientRecv(frame, pool, slot);
    }
    repeatBrokenOwnerSessions(frame);
}

/// Plans one `repeat` for an active session whose owning connection is gone:
/// the socket closed, or its slot was released and reused, which moves the
/// generation. A session with a live delivery attempt is left to
/// `deliverySettle`, which is its single source of transition. At most one
/// record leaves a pass, and a backpressured plan keeps the owner so the next
/// pass finds the session again. No scan runs during teardown.
fn repeatBrokenOwnerSessions(frame: *Frame) void {
    if (backgroundSuppressed(frame)) return;
    if (frame.stopping or frame.links_closed) return;
    const pool = frame.pool orelse return;
    const logic = frame.logic orelse return;
    const st = localSet(frame) orelse return;
    if (st.sessions.count() == 0) return;

    var candidate: ?u128 = null;
    var it = st.sessions.iterator();
    while (it.next()) |bucket| {
        const session = bucket.val;
        if (session.owner_conn_idx == state.Session.no_owner) continue;
        if (pool.findDelivery(session.id) != null) continue;
        const alive = if (pool.at(session.owner_conn_idx)) |conn|
            conn.live and conn.generation == session.owner_generation
        else
            false;
        if (alive) continue;
        candidate = session.id;
        break;
    }
    const session_id = candidate orelse return;

    const delay_ns: u64 = @intCast(@max(frame.ctrl.cfg.compensation_delay.value(), 0));
    const retry_time = std.math.add(u64, resources.nowRealtimeNs(), delay_ns) catch std.math.maxInt(u64);
    const host = ownHost(frame);
    const plans = logic.onMutation(host, .{ .repeat = .{
        .session_id = session_id,
        .retry_time = retry_time,
        .attempted = false,
    } }) catch |err| {
        frame.logger.logger.warn("broken connection repeat could not be planned", .{
            .ring_idx = frame.ring_idx,
            .session_slice = state.sliceOf(session_id),
            .err = @errorName(err),
        });
        return;
    };

    commitPlansStrict(frame, host, plans.slice()) catch |err| {
        logic.freePlans(plans.slice());
        if (!consensus_driver.isTransientWalError(err)) syncWalFault(frame);
        return;
    };
    clearSessionOwner(frame, session_id);
    finishBatch(frame, host);
    answerReady(frame);
}

/// What one read reported: the bytes it delivered, an orderly close, or the OS
/// error. A success and a close are the same completion shape, so the union is
/// the one place their branches differ (§5).
const ReadResult = union(enum) { got: usize, closed, failed: std.os.linux.E };

/// What one send reported: the bytes that left, or the OS error.
const SendResult = union(enum) { sent: usize, failed: std.os.linux.E };

/// What one connect reported.
const ConnectResult = union(enum) { connected, failed: std.os.linux.E };

/// Settles the connection's one receive: delivered bytes append to the buffer,
/// a close starts the close, an error does the same with a line. The slot is
/// already retired by the dispatcher, so the freshness check is the task
/// number the connection still holds.
fn settleClientRecv(frame: *Frame, task_idx: u64, conn_idx: u16, result: ReadResult) void {
    const pool = frame.pool orelse return;
    const conn = pool.at(conn_idx) orelse return;
    if (conn.recv_task != task_idx) return;
    conn.recv_task = null;
    if (!conn.live) return;

    switch (result) {
        .got => |got| {
            conn.filled += got;
            conn.last_frame_ns = zigring.monotonicNs();
            conn.ping_sent = false;
            clientFrames(frame, pool, conn_idx);
            armClientRecv(frame, pool, conn_idx);
        },
        // The peer closed its end: an orderly end of the connection, not a
        // fault of this index.
        .closed => {
            frame.logger.logger.info("client connection ended", .{
                .ring_idx = frame.ring_idx,
                .slot = conn_idx,
            });
            closeClientConn(frame, pool, conn_idx);
        },
        .failed => |errno| {
            frame.logger.logger.warn("client receive failed", .{
                .ring_idx = frame.ring_idx,
                .slot = conn_idx,
                .errno = @backingInt(errno),
            });
            closeClientConn(frame, pool, conn_idx);
        },
    }
}

/// One receive of a live connection: `got` bytes landed.
pub fn onClientRecv(frame: *Frame, view: cqe_view.ClientRecv) void {
    settleClientRecv(frame, view.task_idx, view.conn, .{ .got = view.got });
}

/// The peer closed the connection: the completion carried a zero result.
pub fn onClientRecvClosed(frame: *Frame, view: cqe_view.ClientConn) void {
    settleClientRecv(frame, view.task_idx, view.conn, .closed);
}

/// The receive was refused: the connection cannot be read any more.
pub fn onClientRecvFailed(frame: *Frame, view: cqe_view.ClientConn, errno: std.os.linux.E) void {
    settleClientRecv(frame, view.task_idx, view.conn, .{ .failed = errno });
}

/// Delivers every complete frame the buffer holds. A partial frame stays where
/// it is and the next receive appends to it, so a frame split by the socket is
/// reassembled without a second buffer.
fn clientFrames(frame: *Frame, pool: *resources.ClientPool, slot: u16) void {
    const start = pool.at(slot) orelse return;
    if (!start.live) return;

    var pos = start.recv_pos;
    while (true) {
        const conn = pool.at(slot) orelse return;
        if (!conn.live) return;
        if (pos >= conn.filled) break;
        // One answer at a time: the connection has a single send buffer, so the
        // next frame waits in the receive buffer until the previous answer is
        // out. `drainClientConns` comes back for it.
        if (conn.send_task != null or conn.send_len != 0) break;

        const length = client_protocol.readFramePrefix(conn.recv[pos..conn.filled]) catch |err| {
            failClientConn(frame, pool, slot, client_protocol.protocolCode(err) orelse .protocol_error);
            return;
        };
        const declared = length orelse break;
        const total = client_protocol.FRAME_PREFIX + @as(usize, declared);
        if (conn.filled - pos < total) break;

        const body = conn.recv[pos + client_protocol.FRAME_PREFIX ..][0..declared];
        const decoded = client_protocol.decode(body) catch |err| {
            failClientConn(frame, pool, slot, client_protocol.protocolCode(err) orelse .protocol_error);
            return;
        };
        onClientOp(frame, pool, slot, decoded);
        pos += total;
    }

    // The served prefix stays where it is: the receive armed at `filled` reads
    // past it, and moving the bytes under that receive would replay them. The
    // next arm compacts the buffer instead.
    const conn = pool.at(slot) orelse return;
    if (!conn.live) return;
    conn.recv_pos = pos;
}

/// One decoded client frame of a live connection: the control class is served
/// here and a session operation goes through its gates to the log.
fn onClientOp(
    frame: *Frame,
    pool: *resources.ClientPool,
    slot: u16,
    decoded: client_protocol.Decoded,
) void {
    const conn = pool.at(slot) orelse return;
    conn.last_frame_ns = zigring.monotonicNs();
    conn.ping_sent = false;

    switch (decoded.op) {
        .ping => {
            _ = sendClientFrame(frame, pool, slot, .commit_ping, .commit_ping);
        },
        .commit_ping => {},
        .busy => {
            const metrics = switch (decoded.args) {
                .busy => |value| value,
                else => unreachable,
            };
            conn.metrics = metrics;
            conn.busy_ns = zigring.monotonicNs();
            frame.logger.logger.info("client reported its load", .{
                .ring_idx = frame.ring_idx,
                .slot = slot,
                .force = @tagName(metrics.force),
            });
        },
        .close_conn => closeClientConn(frame, pool, slot),
        // A compensator's cumulative acknowledgement. It confirms the frames of
        // one session, not the connection's, and the session it names keeps its
        // pulse timer alive (§6.3).
        .commit_compensation_delivery => {
            if (frameSessionId(decoded)) |id| refreshSessionWheel(frame, id);
            deliveryAck(frame, pool, slot, decoded);
        },
        .pulse => pulseSession(frame, pool, slot, decoded),
        .create, .append, .overwrite, .close_session, .repeat => {
            recordClientOp(frame, pool, slot, decoded);
        },
        // A server-to-client op or a greeting after the greeting: no client
        // ever sends one, so the connection is at fault.
        else => failClientConn(frame, pool, slot, .protocol_error),
    }
}

/// The data set this thread owns: the one its own host log mutates. Client
/// sessions live there, so the local gates and the pulse wheel look at it.
fn localSet(frame: *Frame) ?*state.IndexState {
    const host = ownHost(frame);
    if (host >= frame.data_sets.len) return null;
    return &frame.data_sets[host];
}

/// Binds a session to the connection that owns it. The owner is runtime-only:
/// the pool slot and its generation fence the binding from a later occupant.
fn bindSessionOwner(frame: *Frame, session_id: u128, conn_idx: u16, generation: u32) void {
    const st = localSet(frame) orelse return;
    const session = st.sessions.get(session_id) orelse return;
    session.owner_conn_idx = conn_idx;
    session.owner_generation = generation;
}

/// Clears the runtime owner of a session. A session that left the active set
/// or whose `repeat`/`close` was placed needs no connection scan to find it.
fn clearSessionOwner(frame: *Frame, session_id: u128) void {
    const st = localSet(frame) orelse return;
    const session = st.sessions.get(session_id) orelse return;
    session.owner_conn_idx = state.Session.no_owner;
    session.owner_generation = 0;
}

/// The session a frame names, or null for a frame that names none.
fn frameSessionId(decoded: client_protocol.Decoded) ?u128 {
    return switch (decoded.args) {
        .append => |value| value.session_id,
        .overwrite => |value| value.session_id,
        .close_session => |value| value.session_id,
        .repeat => |value| value.session_id,
        .pulse => |value| value.session_id,
        .commit_compensation_delivery => |value| value.session_id,
        else => null,
    };
}

/// The stored size of one chunk, prefix included: the cap counts what a
/// session actually keeps.
fn chunkBytes(payload: []const u8) usize {
    return binary.uvarintLen(payload.len) + payload.len;
}

/// The protocol refusal for a code, or null when the operation was accepted.
fn refusalOf(code: ?client_protocol.Code) ?client_protocol.CommitError {
    const value = code orelse return null;
    return .{ .code = @backingInt(value), .desc = @tagName(value) };
}

/// The local gates of one session operation, checked before anything is
/// written (§9): a foreign index, a session that is not active, a second
/// operation while the first is still in flight and, for the size-bearing
/// operations, the session's byte cap. A refusal here costs no record.
fn sessionGate(frame: *Frame, decoded: client_protocol.Decoded) ?client_protocol.Code {
    // A soft drain refuses only new work: creates and client-requested repeats
    // tell the client to reconnect with `not_accepting` (a repeatable refusal
    // that leaves the connection open). Existing session operations, pulses,
    // control frames and delivery acknowledgements keep their ordinary checks;
    // internal repeats from delivery settlement never pass through this gate.
    if (frame.soft_draining) {
        switch (decoded.args) {
            .create, .repeat => return .not_accepting,
            else => {},
        }
    }
    const st = localSet(frame) orelse return null;
    const limit = frame.ctrl.sessionLimit();

    switch (decoded.args) {
        .create => |create| {
            if (chunkBytes(create.payload) > limit) return .session_too_large;
        },
        .append => |append| {
            if (resources.Controller.foreignSession(st, append.session_id)) return .foreign_index;
            const session = st.sessions.get(append.session_id) orelse return .unknown_session;
            if (session.state != .ExpectOp) return .backpressured;
            const total = std.math.add(usize, session.data.data.len, chunkBytes(append.payload)) catch
                return .session_too_large;
            if (total > limit) return .session_too_large;
        },
        .overwrite => |overwrite| {
            if (resources.Controller.foreignSession(st, overwrite.session_id)) return .foreign_index;
            const session = st.sessions.get(overwrite.session_id) orelse return .unknown_session;
            if (session.state != .ExpectOp) return .backpressured;
            if (chunkBytes(overwrite.payload) > limit) return .session_too_large;
        },
        .close_session => |close| {
            if (resources.Controller.foreignSession(st, close.session_id)) return .foreign_index;
            const session = st.sessions.get(close.session_id) orelse return .unknown_session;
            if (session.state != .ExpectOp) return .backpressured;
        },
        .repeat => |repeat| {
            if (resources.Controller.foreignSession(st, repeat.session_id)) return .foreign_index;
            const session = st.sessions.get(repeat.session_id) orelse return .unknown_session;
            if (session.state != .ExpectOp) return .backpressured;
        },
        // A pulse is liveness only: it neither writes nor waits for the
        // session's in-flight operation, so half-duplex does not apply to it.
        .pulse => |pulse| {
            if (resources.Controller.foreignSession(st, pulse.session_id)) return .foreign_index;
            if (st.sessions.get(pulse.session_id) == null) return .unknown_session;
        },
        else => {},
    }
    return null;
}

/// Marks the session of a recorded operation as in flight, so a second
/// operation on it is refused until the record applies. Done before the
/// commit: a dev apply settles the operation inside it.
fn markInFlight(frame: *Frame, decoded: client_protocol.Decoded) void {
    const id = frameSessionId(decoded) orelse return;
    const st = localSet(frame) orelse return;
    if (st.sessions.get(id)) |session| session.state = .ExpectConsensus;
}

/// One client session operation: checked against the author's local gates,
/// planned as a record, committed and handed to the peer links (§9). A refusal
/// before the plan writes nothing and is answered with its own code; a recorded
/// operation is answered when its record applies.
pub fn recordClientOp(
    frame: *Frame,
    pool: *resources.ClientPool,
    slot: u16,
    decoded: client_protocol.Decoded,
) void {
    const logic = frame.logic orelse {
        answerClientOp(frame, pool, slot, decoded, .internal);
        return;
    };
    const conn = pool.at(slot) orelse return;
    const host = ownHost(frame);

    // `timeout_secs` is the client's own liveness request and must be a
    // positive interval; the author turns it into an absolute due time, so the
    // record carries the same deadline on every replica.
    const op: consensus_driver.LogOp = switch (decoded.args) {
        .create => |create| .{ .create = .{
            .compensator = create.compensator,
            .payload = create.payload,
        } },
        .append => |append| .{ .append = .{ .session_id = append.session_id, .payload = append.payload } },
        .overwrite => |overwrite| .{ .overwrite = .{ .session_id = overwrite.session_id, .payload = overwrite.payload } },
        .close_session => |close| .{ .close = .{ .session_id = close.session_id } },
        .repeat => |repeat| blk: {
            // The soft-drain gate refuses the repeat before argument checks.
            if (repeat.timeout_secs == 0 and !frame.soft_draining) {
                answerClientOp(frame, pool, slot, decoded, .bad_argument);
                return;
            }
            break :blk .{ .repeat = .{
                .session_id = repeat.session_id,
                .retry_time = repeatDue(repeat.timeout_secs),
                .attempted = false,
            } };
        },
        else => {
            answerClientOp(frame, pool, slot, decoded, .bad_argument);
            return;
        },
    };

    if (sessionGate(frame, decoded)) |code| {
        frame.logger.logger.warn("client session operation refused", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .op = @tagName(decoded.op),
            .code = @tagName(code),
        });
        answerClientOp(frame, pool, slot, decoded, code);
        return;
    }

    const admission = logic.admit(host, op) catch |err| switch (err) {
        // The session's predecessor is still in flight: nothing was written and
        // the operation may be repeated later.
        error.Backpressured => {
            answerClientOp(frame, pool, slot, decoded, .backpressured);
            return;
        },
    };
    switch (admission) {
        .ok => {},
        .verdict => {
            answerClientOp(frame, pool, slot, decoded, .consensus_refused);
            return;
        },
    }

    const plans = logic.onMutation(host, op) catch |err| {
        const code: client_protocol.Code = switch (err) {
            error.Backpressured => .backpressured,
            else => .internal,
        };
        if (code == .internal) {
            frame.logger.logger.err("client operation could not be planned", .{
                .ring_idx = frame.ring_idx,
                .slot = slot,
                .op = @tagName(decoded.op),
                .err = @errorName(err),
            });
        }
        answerClientOp(frame, pool, slot, decoded, code);
        return;
    };

    // The record the answer waits on is the last plan of the sequence: a `Base`
    // may precede it, and it settles before the operation does.
    const last = plans.items[plans.len - 1];
    pool.notePendingOp(.{
        .host = host,
        .position = last.position,
        .generation = conn.generation,
        .conn_idx = slot,
        .op = decoded.op,
        .session_id = frameSessionId(decoded) orelse 0,
        .correlation_id = switch (decoded.args) {
            .create => |create| create.correlation_id,
            else => 0,
        },
    });
    markInFlight(frame, decoded);

    commitPlansStrict(frame, host, plans.slice()) catch |err| {
        const transient = consensus_driver.isTransientWalError(err);
        if (!transient) {
            frame.logger.logger.err("client operation WAL persistence refused", .{
                .ring_idx = frame.ring_idx,
                .slot = slot,
                .op = @tagName(decoded.op),
                .err = @errorName(err),
            });
            syncWalFault(frame);
        }
        _ = pool.takePendingOp(host, last.position);
        if (frameSessionId(decoded)) |id| {
            if (localSet(frame)) |st| {
                if (st.sessions.get(id)) |session| session.state = .ExpectOp;
            }
        }
        logic.freePlans(plans.slice());
        answerClientOp(frame, pool, slot, decoded, if (transient) .backpressured else .internal);
        return;
    };

    // An accepted append or overwrite binds the session to the connection that
    // sent it, and a placed `repeat` or `close` clears the owner so a later
    // connection scan cannot place a second record for it.
    switch (decoded.args) {
        .append => |value| bindSessionOwner(frame, value.session_id, slot, conn.generation),
        .overwrite => |value| bindSessionOwner(frame, value.session_id, slot, conn.generation),
        .close_session => |value| clearSessionOwner(frame, value.session_id),
        .repeat => |value| clearSessionOwner(frame, value.session_id),
        else => {},
    }

    finishBatch(frame, host);
    answerReady(frame);
}

/// The pulse: it resets the session's liveness timer and is answered at once,
/// because it writes no record. Its answer is not itself a pulse and changes
/// nothing (§9).
fn pulseSession(
    frame: *Frame,
    pool: *resources.ClientPool,
    slot: u16,
    decoded: client_protocol.Decoded,
) void {
    const pulse = switch (decoded.args) {
        .pulse => |value| value,
        else => return,
    };
    refreshSessionWheel(frame, pulse.session_id);
    if (sessionGate(frame, decoded)) |code| {
        answerClientOp(frame, pool, slot, decoded, code);
        return;
    }
    const conn = pool.at(slot) orelse return;
    bindSessionOwner(frame, pulse.session_id, slot, conn.generation);
    answerClientOp(frame, pool, slot, decoded, null);
}

/// The absolute due time of a `Repeat`: the author's now plus the client's
/// interval, in `CLOCK_REALTIME` nanoseconds.
fn repeatDue(timeout_secs: u64) u64 {
    const delta = std.math.mul(u64, timeout_secs, std.time.ns_per_s) catch std.math.maxInt(u64);
    return std.math.add(u64, resources.nowRealtimeNs(), delta) catch std.math.maxInt(u64);
}

/// Queues the answer to one session operation the author settled locally: its
/// own commit frame with the code the local gate produced, or no code at all.
/// The queue keeps the receive path and the apply path on one code path, so an
/// answer is never lost to a busy send buffer and never overtakes an earlier
/// one (§9).
fn answerClientOp(
    frame: *Frame,
    pool: *resources.ClientPool,
    slot: u16,
    decoded: client_protocol.Decoded,
    code: ?client_protocol.Code,
) void {
    const conn = pool.at(slot) orelse return;
    pool.pushAnswer(.{
        .generation = conn.generation,
        .conn_idx = slot,
        .op = decoded.op,
        .session_id = frameSessionId(decoded) orelse 0,
        .correlation_id = switch (decoded.args) {
            .create => |create| create.correlation_id,
            else => 0,
        },
        .err = code,
    });
    answerReady(frame);
}

/// Sends the answers the applying half queued, oldest first. A connection with
/// a frame still in flight holds its answers back; a slot that changed hands
/// drops them, which is what the generation guards against.
pub fn answerReady(frame: *Frame) void {
    const pool = frame.pool orelse return;
    while (pool.peekAnswer()) |answer| {
        const conn = pool.at(answer.conn_idx) orelse {
            pool.dropAnswer();
            continue;
        };
        if (!conn.live or conn.generation != answer.generation) {
            pool.dropAnswer();
            continue;
        }
        if (conn.send_task != null or conn.send_len != 0) return;

        const err = refusalOf(answer.err);
        const sent = switch (answer.op) {
            .create => sendClientFrame(frame, pool, answer.conn_idx, .commit_create, .{ .commit_create = .{
                .correlation_id = answer.correlation_id,
                .session_id = answer.session_id,
                .err = err,
            } }),
            .append => sendClientFrame(frame, pool, answer.conn_idx, .commit_append, .{ .commit_append = .{
                .session_id = answer.session_id,
                .err = err,
            } }),
            .overwrite => sendClientFrame(frame, pool, answer.conn_idx, .commit_overwrite, .{ .commit_overwrite = .{
                .session_id = answer.session_id,
                .err = err,
            } }),
            .close_session => sendClientFrame(frame, pool, answer.conn_idx, .commit_close, .{ .commit_close = .{
                .session_id = answer.session_id,
                .err = err,
            } }),
            .repeat => sendClientFrame(frame, pool, answer.conn_idx, .commit_repeat, .{ .commit_repeat = .{
                .session_id = answer.session_id,
                .err = err,
            } }),
            .pulse => sendClientFrame(frame, pool, answer.conn_idx, .commit_pulse, .{ .commit_pulse = .{
                .session_id = answer.session_id,
                .err = err,
            } }),
            else => false,
        };

        // A created session starts its liveness clock when its id reaches the
        // client, and its flush window closes with that answer: until then
        // nothing can name it and no second operation may start.
        const created = answer.op == .create and err == null;
        const session_id = answer.session_id;
        pool.dropAnswer();
        if (created and sent) {
            if (localSet(frame)) |st| {
                if (st.sessions.get(session_id)) |session| session.state = .ExpectOp;
            }
            refreshSessionWheel(frame, session_id);
        }
        if (!sent) return;
    }
}

/// The pulse stripe length. The wheel is one stripe per tick, so the horizon is
/// the tick times the stripe count.
const wheel_tick_ms: u64 = 500;

// ---------------------------------------------------------------------------
// Compensation delivery (§6.3, §10 of the design)
// ---------------------------------------------------------------------------
//
// The machine drains one compensated session into the client that declared the
// session's name. It lives with the index thread: the queue that produced the
// session is this thread's own log, the connections are its own pool, and the
// only two things it ever writes — `repeat` and `close` — are records this thread
// authors. Nothing about a delivery reaches the log: it is local state, like the
// ticker's.

/// One frame of a delivery attempt: where its payload starts in the session's
/// stored bytes, how much it carries and whether it is the last one.
const DeliveryFrame = struct {
    offset: usize = 0,
    len: usize = 0,
    final: bool = false,
};

/// The payload capacity of frame `seq`: the head carries the metadata, a
/// continuation only its own number, so the two differ by the metadata's width
/// (§2.6).
fn deliveryCapacity(session_id: u128, original_id: u128, repeats: u64, seq: u64) usize {
    const meta: client_protocol.DeliveryMeta = if (seq == 0)
        .{ .head = .{ .original_id = original_id, .repeats = repeats } }
    else
        .{ .seq_id = seq };
    return client_protocol.payloadMax(.compensation_delivery, .{ .compensation_delivery = .{
        .session_id = session_id,
        .meta = meta,
        .final = false,
        .payload = &.{},
    } });
}

/// Where frame `seq` of `stored` starts and how many bytes it carries, or null
/// when the payload ends before that frame.
fn deliveryFrameAt(
    session_id: u128,
    original_id: u128,
    repeats: u64,
    stored: []const u8,
    wanted: u64,
) ?DeliveryFrame {
    var offset: usize = 0;
    var seq: u64 = 0;
    while (true) : (seq += 1) {
        const capacity = deliveryCapacity(session_id, original_id, repeats, seq);
        const take = @min(capacity, stored.len - offset);
        const final = offset + take >= stored.len;
        if (seq == wanted) return .{ .offset = offset, .len = take, .final = final };
        if (final) return null;
        offset += take;
    }
}

/// The frame that carries the last stored byte: the head alone when the whole
/// session fits its capacity.
fn deliveryEnd(session_id: u128, original_id: u128, repeats: u64, stored: []const u8) u64 {
    var offset: usize = 0;
    var seq: u64 = 0;
    while (true) : (seq += 1) {
        const capacity = deliveryCapacity(session_id, original_id, repeats, seq);
        const take = @min(capacity, stored.len - offset);
        if (offset + take >= stored.len) return seq;
        offset += take;
    }
}

/// The frame that may go out now: the head when nothing has been sent, and a
/// continuation only once the head is confirmed. After that the frames follow
/// back to back, limited by the connection's one send buffer and nothing else
/// (§6.3).
fn nextDeliverySeq(delivery: *const resources.Delivery) ?u64 {
    if (delivery.sent == resources.Delivery.no_frame) return 0;
    // The head is acknowledged before the first `SeqID`; from then on the frames
    // follow back to back, since the design fixes no window.
    if (delivery.confirmed == null) return null;
    return delivery.sent + 1;
}

/// The connection an attempt of `compensator_id` rides: the best class the
/// policy allows, then a session-seeded pick inside that class (§7.5). The seed
/// keeps two sessions of one name from always taking the same connection, and
/// keeps a test reproducible.
fn pickDeliveryConn(frame: *Frame, compensator_id: u16, session_id: u128) ?u16 {
    const pool = frame.pool orelse return null;
    const endpoint = clientEndpoint(frame, compensator_id) orelse return null;
    const now = zigring.monotonicNs();

    var best: ?resources.ClientConn.Level = null;
    for (pool.conns) |*conn| {
        if (!conn.live or conn.compensator_id != compensator_id) continue;
        const level = conn.levelAt(frame.ctrl.cfg, endpoint.yellow, endpoint.red, now);
        if (level == .red and endpoint.backpressure == .respect_red) continue;
        if (best == null or @backingInt(level) < @backingInt(best.?)) best = level;
    }
    const wanted = best orelse return null;

    var count: usize = 0;
    for (pool.conns) |*conn| {
        if (!conn.live or conn.compensator_id != compensator_id) continue;
        if (conn.levelAt(frame.ctrl.cfg, endpoint.yellow, endpoint.red, now) != wanted) continue;
        count += 1;
    }
    if (count == 0) return null;

    var pick = @as(usize, @truncate(session_id)) % count;
    for (pool.conns, 0..) |*conn, idx| {
        if (!conn.live or conn.compensator_id != compensator_id) continue;
        if (conn.levelAt(frame.ctrl.cfg, endpoint.yellow, endpoint.red, now) != wanted) continue;
        if (pick == 0) return @intCast(idx);
        pick -= 1;
    }
    return null;
}

/// Marks every attempt riding `slot` failed. The record such an attempt owes is
/// written by the pump, never from inside the completion that closed the socket.
fn markDeliveriesFailed(pool: *resources.ClientPool, slot: u16) void {
    for (pool.deliveries[0..pool.delivery_len]) |*delivery| {
        if (delivery.stage != .riding) continue;
        if (delivery.conn_idx != slot) continue;
        delivery.stage = .failed;
    }
}

/// Whether a delivery of the session ever started: only then does an abandoned
/// session count as a failed attempt (§6.4).
fn deliveryStarted(frame: *Frame, session_id: u128) bool {
    const st = localSet(frame) orelse return false;
    const session = st.sessions.get(session_id) orelse return false;
    return session.delivery_started;
}

/// One pass of the delivery machine: the sessions the applies just compensated
/// get an attempt, then every attempt takes one step — a connection to ride, the
/// next frame, or the record a broken one owes. At most one record leaves a
/// pass, for the reason the ticker plans one: the log can be full.
fn deliveryPump(frame: *Frame, now_ns: u64) void {
    if (backgroundSuppressed(frame)) return;
    const pool = frame.pool orelse return;

    // A soft drain starts no new compensation work: compensated sessions stay
    // unpicked and `.pending` attempts stay untouched (they are not failures
    // and survive restart). Only attempts already riding finish or time out,
    // and their terminal repeat/close record is part of that started attempt.
    if (!frame.soft_draining) {
        if (frame.logic) |logic| {
            for (logic.takeCompensated()) |session_id| {
                if (pool.addDelivery(session_id) != null) {
                    refreshSessionWheel(frame, session_id);
                    continue;
                }
                frame.logger.logger.warn("delivery list is full, the session stays undelivered", .{
                    .ring_idx = frame.ring_idx,
                    .session_slice = state.sliceOf(session_id),
                });
            }
        }
    }

    var idx: usize = 0;
    while (idx < pool.delivery_len) : (idx += 1) {
        const delivery = pool.deliveryAt(idx) orelse break;
        switch (delivery.stage) {
            .pending => if (!frame.soft_draining) deliveryAttach(frame, pool, idx),
            .riding => deliveryStep(frame, pool, idx, now_ns),
            .failed => {
                deliverySettle(frame, pool, idx);
                break;
            },
        }
    }
}

/// Gives a pending attempt a connection to ride. No candidate means the attempt
/// settles without a delivery: a connection that never came is not an attempt
/// (§6.4).
fn deliveryAttach(frame: *Frame, pool: *resources.ClientPool, idx: usize) void {
    const delivery = pool.deliveryAt(idx) orelse return;
    const st = localSet(frame) orelse {
        delivery.stage = .failed;
        return;
    };
    const session = st.sessions.get(delivery.session_id) orelse {
        delivery.stage = .failed;
        return;
    };
    const compensator_id = frame.ctrl.compensatorIdOf(session.data.compensator);
    const slot = pickDeliveryConn(frame, compensator_id, delivery.session_id) orelse {
        delivery.stage = .failed;
        return;
    };
    const conn = pool.at(slot) orelse {
        delivery.stage = .failed;
        return;
    };
    delivery.conn_idx = slot;
    delivery.generation = conn.generation;
    delivery.stage = .riding;
}

/// One step of a riding attempt: the retransmit deadline, then the next frame.
fn deliveryStep(frame: *Frame, pool: *resources.ClientPool, idx: usize, now_ns: u64) void {
    const delivery = pool.deliveryAt(idx) orelse return;
    const st = localSet(frame) orelse {
        delivery.stage = .failed;
        return;
    };
    const session = st.sessions.get(delivery.session_id) orelse {
        delivery.stage = .failed;
        return;
    };
    const conn = pool.at(delivery.conn_idx) orelse {
        delivery.stage = .failed;
        return;
    };
    if (!conn.live or conn.closing or conn.generation != delivery.generation) {
        delivery.stage = .failed;
        return;
    }

    // A frame that was never confirmed goes out again from the last confirmed
    // sequence; the attempt is lost once the retransmit budget is spent (§6.3).
    if (delivery.ack_due_ns != 0 and now_ns >= delivery.ack_due_ns) {
        if (delivery.retransmits >= frame.ctrl.cfg.compensation_max_retransmits) {
            delivery.stage = .failed;
            return;
        }
        delivery.retransmits += 1;
        delivery.sent = delivery.confirmed orelse resources.Delivery.no_frame;
        // The resend arms a fresh deadline of its own; until then no timer is
        // pending, so a full send buffer cannot burn the budget by the pass.
        delivery.ack_due_ns = 0;
        frame.logger.logger.info("compensation frame resent", .{
            .ring_idx = frame.ring_idx,
            .session_slice = state.sliceOf(delivery.session_id),
            .seq = delivery.sent,
            .retransmits = delivery.retransmits,
        });
    }

    // The connection carries one frame at a time; the next goes out as soon as
    // its send buffer is free.
    if (conn.send_task != null or conn.send_len != 0) return;

    const seq = nextDeliverySeq(delivery) orelse return;
    const stored = session.data.data.backing[0..session.data.data.len];
    const plan = deliveryFrameAt(
        session.id,
        session.data.original_id,
        session.data.retry_count,
        stored,
        seq,
    ) orelse return;

    const meta: client_protocol.DeliveryMeta = if (seq == 0)
        .{ .head = .{ .original_id = session.data.original_id, .repeats = session.data.retry_count } }
    else
        .{ .seq_id = seq };
    const sent = sendClientFrame(frame, pool, delivery.conn_idx, .compensation_delivery, .{
        .compensation_delivery = .{
            .session_id = session.id,
            .meta = meta,
            .final = plan.final,
            .payload = stored[plan.offset..][0..plan.len],
        },
    });
    if (!sent) {
        delivery.stage = .failed;
        return;
    }

    delivery.sent = seq;
    if (seq == 0) {
        delivery.started = true;
        session.delivery_started = true;
    }
    // The deadline covers the oldest unconfirmed frame: it is armed only when
    // nothing is outstanding and survives the frames that follow.
    if (delivery.ack_due_ns == 0) {
        const ack_ns: u64 = @intCast(@max(frame.ctrl.cfg.compensation_ack_timeout.value(), 0));
        delivery.ack_due_ns = std.math.add(u64, now_ns, ack_ns) catch std.math.maxInt(u64);
    }
}

/// Settles a broken attempt with the record it owes: `repeat` with `attempted`
/// set when the attempt had started, `close` once the attempt budget is spent,
/// and `repeat` with `attempted = false` when no delivery ever began (§6.4,
/// §10). The attempt stays in the pool until its record is placed: a
/// backpressured plan retries on the next pass instead of losing the verdict.
fn deliverySettle(frame: *Frame, pool: *resources.ClientPool, idx: usize) void {
    const delivery = pool.deliveryAt(idx) orelse return;
    const session_id = delivery.session_id;
    const started = delivery.started;

    const logic = frame.logic orelse {
        pool.removeDelivery(idx);
        return;
    };
    const st = localSet(frame) orelse {
        pool.removeDelivery(idx);
        return;
    };
    const session = st.sessions.get(session_id) orelse {
        pool.removeDelivery(idx);
        return;
    };

    const delay_ns: u64 = @intCast(@max(frame.ctrl.cfg.compensation_delay.value(), 0));
    const retry_time = std.math.add(u64, resources.nowRealtimeNs(), delay_ns) catch std.math.maxInt(u64);
    const budget = frame.ctrl.cfg.compensation_max_attempts;
    const attempts: u64 = @as(u64, session.data.retry_count) + 1;
    const terminal = started and budget != 0 and attempts >= budget;

    const op: consensus_driver.LogOp = if (terminal)
        .{ .close = .{ .session_id = session_id } }
    else
        .{ .repeat = .{ .session_id = session_id, .retry_time = retry_time, .attempted = started } };

    const host = ownHost(frame);
    const plans = logic.onMutation(host, op) catch |err| {
        frame.logger.logger.warn("delivery settlement could not be planned", .{
            .ring_idx = frame.ring_idx,
            .err = @errorName(err),
        });
        return;
    };

    frame.logger.logger.warn("compensation delivery did not complete", .{
        .ring_idx = frame.ring_idx,
        .session_slice = state.sliceOf(session_id),
        .started = started,
        .attempts = attempts,
        .terminal = terminal,
    });

    commitPlansStrict(frame, host, plans.slice()) catch |err| {
        logic.freePlans(plans.slice());
        if (!consensus_driver.isTransientWalError(err)) syncWalFault(frame);
        return;
    };
    clearSessionOwner(frame, session_id);
    pool.removeDelivery(idx);
    finishBatch(frame, host);
}

/// One cumulative acknowledgement of a delivery: `0` confirms the head, a later
/// value every frame up to it. A repeated or older value is ignored; the last
/// frame's confirmation ends the attempt (§6.3).
fn deliveryAck(
    frame: *Frame,
    pool: *resources.ClientPool,
    slot: u16,
    decoded: client_protocol.Decoded,
) void {
    const ack = switch (decoded.args) {
        .commit_compensation_delivery => |value| value,
        else => return,
    };
    const idx = pool.deliveryIndexOf(ack.session_id) orelse return;
    const delivery = pool.deliveryAt(idx) orelse return;
    if (delivery.stage != .riding) return;

    // An acknowledgement rides the connection its frames went out on: a frame
    // set in flight elsewhere cannot confirm this attempt.
    const conn = pool.at(slot) orelse return;
    if (delivery.conn_idx != slot or delivery.generation != conn.generation) return;

    if (ack.err != null) {
        delivery.stage = .failed;
        return;
    }
    if (delivery.confirmed) |best| {
        if (ack.seq_id <= best) return;
    }

    const st = localSet(frame) orelse return;
    const session = st.sessions.get(delivery.session_id) orelse return;
    const stored = session.data.data.backing[0..session.data.data.len];
    const end = deliveryEnd(session.id, session.data.original_id, session.data.retry_count, stored);
    if (ack.seq_id > end) {
        delivery.stage = .failed;
        return;
    }

    delivery.confirmed = ack.seq_id;
    delivery.retransmits = 0;
    delivery.ack_due_ns = 0;
    if (ack.seq_id < end) return;

    // Every stored byte reached the client: the session stays active and waits
    // for its `CloseSession` or `Repeat`, and its pulse clock starts here.
    session.owner_conn_idx = delivery.conn_idx;
    session.owner_generation = delivery.generation;
    pool.removeDelivery(idx);
    refreshSessionWheel(frame, session.id);
    frame.logger.logger.info("compensation delivered", .{
        .ring_idx = frame.ring_idx,
        .session_slice = state.sliceOf(session.id),
    });
}

/// Restarts one session's liveness timer on the wheel. Any valid frame of the
/// session calls this; the session's own operation and its commit are one
/// event, because only the operation arrives.
fn refreshSessionWheel(frame: *Frame, session_id: u128) void {
    const st = localSet(frame) orelse return;
    const session = st.sessions.get(session_id) orelse return;
    const wheel = frame.ring.wheel orelse return;

    if (session.wheel_idx != state.Session.no_wheel_handle) {
        wheel.delete_by_index(session.wheel_idx);
        session.wheel_idx = state.Session.no_wheel_handle;
    }
    session.last_active_ns = zigring.monotonicNs();
    session.wheel_idx = wheel.add_value(state.sliceOf(session_id)) catch state.Session.no_wheel_handle;
}

/// One tick of the session pulse wheel: every session whose stripe matured is
/// either repeated into the queue, as abandoned, or put back for another round
/// because it was active more recently than the shard's pulse timeout.
pub fn tickSessionWheel(frame: *Frame, now_mono_ns: u64) void {
    if (backgroundSuppressed(frame)) return;
    const wheel = frame.ring.wheel orelse return;

    var result = wheel.shift(frame.ring.wheel_scratch) catch |err| {
        // A failed shift leaves the placeholder invalid: dropping the slice is
        // the only safe answer, and the next shift allocates a fresh one.
        frame.ring.wheel_scratch = &.{};
        frame.logger.logger.err("session pulse wheel shift failed", .{
            .ring_idx = frame.ring_idx,
            .err = @errorName(err),
        });
        return;
    };
    frame.ring.wheel_scratch = result.backing;

    const timeout_ns: u64 = @intCast(frame.ctrl.cfg.shard_pulse_timeout.value());
    const tick_ns: u64 = wheel_tick_ms * std.time.ns_per_ms;
    // A stripe matures one cursor step before its own tick, so the deadline is
    // judged with that step already elapsed.
    const due_idle_ns = timeout_ns -| tick_ns;

    for (result.backing[0..result.size]) |value| {
        expireSession(frame, value, now_mono_ns, due_idle_ns);
    }
}

/// One matured wheel entry: the session it names, or nothing when the session
/// left the active set before its stripe came round.
fn expireSession(frame: *Frame, value: u64, now_mono_ns: u64, due_idle_ns: u64) void {
    const st = localSet(frame) orelse return;
    const session_id = (st.state >> 64 << 64) | value;
    const session = st.sessions.get(session_id) orelse return;

    if (now_mono_ns -| session.last_active_ns < due_idle_ns) {
        const wheel = frame.ring.wheel orelse return;
        session.wheel_idx = wheel.add_value(value) catch state.Session.no_wheel_handle;
        return;
    }

    repeatExpiredSession(frame, session_id);
}

/// Repeats a session the client abandoned into the queue: the due time is the
/// author's now plus the compensation delay. A delivery that had already
/// started makes this a failed attempt, so the record sets `attempted` and
/// bumps the retry count; a session no delivery ever reached — an abandoned
/// creation — repeats without it (§6.4).
fn repeatExpiredSession(frame: *Frame, session_id: u128) void {
    const logic = frame.logic orelse return;
    const host = ownHost(frame);
    const delay = frame.ctrl.cfg.compensation_delay.value();
    const retry_time = std.math.add(u64, resources.nowRealtimeNs(), @as(u64, @intCast(@max(delay, 0)))) catch
        std.math.maxInt(u64);

    const plans = logic.onMutation(host, .{ .repeat = .{
        .session_id = session_id,
        .retry_time = retry_time,
        .attempted = deliveryStarted(frame, session_id),
    } }) catch |err| {
        frame.logger.logger.warn("session repeat could not be planned", .{
            .ring_idx = frame.ring_idx,
            .err = @errorName(err),
        });
        return;
    };

    commitPlansStrict(frame, host, plans.slice()) catch |err| {
        logic.freePlans(plans.slice());
        if (!consensus_driver.isTransientWalError(err)) syncWalFault(frame);
        return;
    };
    clearSessionOwner(frame, session_id);
    finishBatch(frame, host);
    answerReady(frame);
}

/// A protocol violation: one diagnostic frame, then the close. The frame is a
/// `CommitRepeat` because a decoder-level refusal names no session operation of
/// its own (§8.3).
fn failClientConn(frame: *Frame, pool: *resources.ClientPool, slot: u16, code: client_protocol.Code) void {
    const conn = pool.at(slot) orelse return;
    if (!conn.live) return;

    frame.logger.logger.warn("client protocol violation", .{
        .ring_idx = frame.ring_idx,
        .slot = slot,
        .code = @tagName(code),
    });
    conn.close_after_send = true;
    if (!sendClientFrame(frame, pool, slot, .commit_repeat, .{ .commit_repeat = .{
        .session_id = 0,
        .err = .{ .code = @backingInt(code), .desc = @tagName(code) },
    } })) {
        closeClientConn(frame, pool, slot);
    }
}

/// Starts closing a connection: every operation it armed is cancelled and the
/// slot is closed with a close-direct, which is also what frees the fixed-file
/// table entry. The slot returns to the pool only on that completion.
fn closeClientConn(frame: *Frame, pool: *resources.ClientPool, slot: u16) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    const conn = pool.at(slot) orelse return;
    if (!conn.live or conn.closing) return;
    conn.live = false;
    conn.closing = true;
    conn.send_len = 0;
    conn.close_after_send = false;
    // The frames of an attempt riding this connection have nowhere to go. The
    // attempt is settled by the pump, outside the completion, so no record is
    // written from inside a close.
    markDeliveriesFailed(pool, slot);
    if (conn.recv_task) |task| {
        cancelTask(frame, task);
        conn.recv_task = null;
    }
    if (conn.send_task) |task| {
        cancelTask(frame, task);
        conn.send_task = null;
    }

    const task = frame.ring.slots.add(.{ .client_close = .{ .conn = slot } }) catch {
        directCloseClientConn(frame, pool, slot);
        return;
    };
    frame.ring.ring.pushCloseFixed(task, slot, .{}) catch |err| {
        frame.ring.slots.del(task);
        frame.logger.logger.warn("client close-direct could not be armed", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .err = @errorName(err),
        });
        directCloseClientConn(frame, pool, slot);
    };
}

/// The fallback close when the ring refuses the close-direct: the table entry is
/// emptied first, so the descriptor the controller closes is the last reference
/// the process holds.
fn directCloseClientConn(frame: *Frame, pool: *resources.ClientPool, slot: u16) void {
    const conn = pool.at(slot) orelse return;
    frame.ctrl.clearClientFile(frame.ring, slot);
    frame.ctrl.closeSocket(&conn.fd);
    pool.release(slot);
}

/// Settles the connection's one queued answer: the bytes that left clear the
/// send buffer, a short or refused one closes the connection. The slot is
/// already retired by the dispatcher; the freshness check is the task number
/// the connection still holds.
fn settleClientSend(frame: *Frame, task_idx: u64, conn_idx: u16, result: SendResult) void {
    const pool = frame.pool orelse return;
    const conn = pool.at(conn_idx) orelse return;
    if (conn.send_task != task_idx) return;
    conn.send_task = null;
    if (!conn.live) {
        conn.send_len = 0;
        return;
    }

    switch (result) {
        .sent => |sent| {
            if (sent != conn.send_len) {
                // A short send leaves a frame half out: the peer would read a
                // body that never comes, so the connection goes.
                frame.logger.logger.warn("client answer did not leave whole", .{
                    .ring_idx = frame.ring_idx,
                    .slot = conn_idx,
                    .sent = sent,
                    .expected = conn.send_len,
                });
                conn.send_len = 0;
                closeClientConn(frame, pool, conn_idx);
                return;
            }
            conn.send_len = 0;
            if (conn.close_after_send) closeClientConn(frame, pool, conn_idx);
        },
        .failed => |errno| {
            frame.logger.logger.warn("client answer failed", .{
                .ring_idx = frame.ring_idx,
                .slot = conn_idx,
                .errno = @backingInt(errno),
                .expected = conn.send_len,
            });
            conn.send_len = 0;
            closeClientConn(frame, pool, conn_idx);
        },
    }
}

/// The connection's queued answer left whole.
pub fn onClientSend(frame: *Frame, view: cqe_view.ClientSend) void {
    settleClientSend(frame, view.task_idx, view.conn, .{ .sent = view.sent });
}

/// The queued answer was refused.
pub fn onClientSendFailed(frame: *Frame, view: cqe_view.ClientConn, errno: std.os.linux.E) void {
    settleClientSend(frame, view.task_idx, view.conn, .{ .failed = errno });
}

/// Settles the close-direct: the descriptor goes and the pool slot returns.
/// `errno` is null for a close that completed, and the failure is only a line:
/// the descriptor is closed either way. The dispatcher already retired the
/// slot; a connection that is not closing owns this completion no more.
fn settleClientClose(frame: *Frame, task_idx: u64, conn_idx: u16, errno: ?std.os.linux.E) void {
    const pool = frame.pool orelse return;
    const conn = pool.at(conn_idx) orelse return;
    if (!conn.closing) return;
    if (errno) |failure| {
        frame.logger.logger.warn("client close-direct failed", .{
            .ring_idx = frame.ring_idx,
            .slot = conn_idx,
            .task_idx = task_idx,
            .errno = @backingInt(failure),
        });
    }
    frame.ctrl.closeSocket(&conn.fd);
    pool.release(conn_idx);
}

/// The close-direct completed: the slot is free again.
pub fn onClientClose(frame: *Frame, view: cqe_view.ClientConn) void {
    settleClientClose(frame, view.task_idx, view.conn, null);
}

/// The close-direct was refused: the descriptor still closes and the slot
/// still returns, so the failure never leaves the pool holding the entry.
pub fn onClientCloseFailed(frame: *Frame, view: cqe_view.ClientConn, errno: std.os.linux.E) void {
    settleClientClose(frame, view.task_idx, view.conn, errno);
}

/// One liveness pass over the client connections (§4.3): a connection silent
/// for the shard's whole ping timeout gets a `Ping`, and one still silent after
/// another whole timeout is closed. Any valid frame resets both clocks.
pub fn sweepClientConns(frame: *Frame, now_ns: u64) void {
    const pool = frame.pool orelse return;
    const ping_ns: u64 = @intCast(frame.ctrl.cfg.shard_ping_timeout.value());

    for (pool.conns, 0..) |*conn, idx| {
        if (!conn.live) continue;
        if (now_ns -| conn.last_frame_ns < ping_ns) continue;
        const slot: u16 = @intCast(idx);
        if (conn.ping_sent) {
            frame.logger.logger.warn("client connection is silent, closing it", .{
                .ring_idx = frame.ring_idx,
                .slot = slot,
            });
            closeClientConn(frame, pool, slot);
            continue;
        }
        conn.ping_sent = true;
        conn.last_frame_ns = now_ns;
        if (!sendClientFrame(frame, pool, slot, .ping, .ping)) closeClientConn(frame, pool, slot);
    }
}

/// Closes every client connection before the thread reports. The final drain
/// then reclaims their slots, so no completion names a released pool entry.
fn closeClientConns(frame: *Frame) void {
    const pool = frame.pool orelse return;
    for (pool.conns, 0..) |*conn, idx| {
        if (!conn.live) continue;
        closeClientConn(frame, pool, @intCast(idx));
    }
}

/// The front handed a promoted peer socket over (§3.2). The index re-validates
/// what it was told and answers with the seven-byte greeting (§3.3).
pub fn onPeerLink(frame: *Frame, link: cross_task.Payload.PeerLink) void {
    var accepted = frame.ctrl.adoptSocket(link.fd);
    // §3.7: a hand-over that raced the drain is closed at once, never greeted,
    // so the final drain cannot install a link after every link was closed.
    if (frame.links_closed) {
        frame.logger.logger.warn("peer link refused: index drained", .{
            .ring_idx = frame.ring_idx,
            .host_idx = link.host_idx,
        });
        frame.ctrl.closeSocket(&accepted);
        return;
    }
    const cfg = frame.ctrl.cfg;
    const table = linkTable(frame) orelse {
        frame.ctrl.closeSocket(&accepted);
        return;
    };
    const own_host: u8 = @intCast(cfg.host_index);
    const hosts = cfg.wal.hosts();
    const host_valid = @as(u32, link.host_idx) < hosts and link.host_idx != own_host;

    if (link.version != cluster_transport.VERSION) {
        frame.logger.logger.warn("peer link version mismatch", .{
            .ring_idx = frame.ring_idx,
            .host_idx = link.host_idx,
            .version = link.version,
        });
        if (host_valid) {
            rejectLink(frame, table, link, &accepted, .version_mismatch);
        } else {
            frame.ctrl.closeSocket(&accepted);
        }
        return;
    }
    if (link.ring_ops_exponent != cfg.ring_ops_exponent) {
        frame.logger.logger.warn("peer link ring ops mismatch", .{
            .ring_idx = frame.ring_idx,
            .host_idx = link.host_idx,
            .ring_ops_exponent = link.ring_ops_exponent,
        });
        if (host_valid) {
            rejectLink(frame, table, link, &accepted, .ring_ops_mismatch);
        } else {
            frame.ctrl.closeSocket(&accepted);
        }
        return;
    }
    if (!host_valid) {
        frame.logger.logger.warn("peer link invalid host", .{
            .ring_idx = frame.ring_idx,
            .host_idx = link.host_idx,
        });
        frame.ctrl.closeSocket(&accepted);
        return;
    }
    if (!link.source_ok) {
        rejectLink(frame, table, link, &accepted, .peer_address_mismatch);
        return;
    }
    if (link.index_idx != frame.index_idx) {
        frame.logger.logger.warn("peer link unknown index", .{
            .ring_idx = frame.ring_idx,
            .index_idx = link.index_idx,
        });
        rejectLink(frame, table, link, &accepted, .unknown_index);
        return;
    }
    if (!frame.ctrl.acceptsPeer(frame.index_idx)) {
        frame.logger.logger.warn("peer link refused: index not accepting", .{
            .ring_idx = frame.ring_idx,
            .host_idx = link.host_idx,
        });
        frame.ctrl.closeSocket(&accepted);
        return;
    }

    acceptLink(frame, table, link, &accepted);
}

/// A candidate that failed a check is answered with the failing verdict and
/// closed after that send's completion. A bad duplicate is closed the same
/// way: only a candidate that passed every check earns the switch predicate.
fn rejectLink(
    frame: *Frame,
    table: *resources.LinkTable,
    link: cross_task.Payload.PeerLink,
    accepted: *res_handle.SocketHandle,
    verdict: cluster_transport.Verdict,
) void {
    const entry = table.acquire(link.host_idx, frame.index_idx) catch |err| {
        frame.logger.logger.err("peer link entry allocation failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = link.host_idx,
            .err = @errorName(err),
        });
        frame.ctrl.closeSocket(accepted);
        return;
    };
    if (entry.state != .none) {
        frame.logger.logger.warn("duplicate peer link rejected", .{
            .ring_idx = frame.ring_idx,
            .host_idx = link.host_idx,
        });
        frame.ctrl.closeSocket(accepted);
        return;
    }

    frame.ctrl.moveSocket(&entry.fd, accepted);
    entry.version = link.version;
    entry.state = .greeting;
    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = @intCast(frame.ctrl.cfg.host_index),
        .index_idx = frame.index_idx,
        .ring_ops_exponent = frame.ctrl.cfg.ring_ops_exponent,
        .verdict = verdict,
        .compensators_digest = frame.ctrl.compensators_digest,
    }, &entry.reply);
    armGreetingSend(frame, entry);
}

/// A candidate that passed every check is answered `ok`; the link goes `up` on
/// that send's completion. A candidate for a pair that already holds a link is
/// parked instead and handed to the switch predicate (§3.4).
fn acceptLink(
    frame: *Frame,
    table: *resources.LinkTable,
    link: cross_task.Payload.PeerLink,
    accepted: *res_handle.SocketHandle,
) void {
    const entry = table.acquire(link.host_idx, frame.index_idx) catch |err| {
        frame.logger.logger.err("peer link entry allocation failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = link.host_idx,
            .err = @errorName(err),
        });
        frame.ctrl.closeSocket(accepted);
        return;
    };
    if (entry.state != .none) {
        parkCandidate(frame, entry, link, accepted);
        return;
    }

    frame.ctrl.moveSocket(&entry.fd, accepted);
    entry.version = link.version;
    entry.state = .greeting;
    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = @intCast(frame.ctrl.cfg.host_index),
        .index_idx = frame.index_idx,
        .ring_ops_exponent = frame.ctrl.cfg.ring_ops_exponent,
        .verdict = .ok,
        .compensators_digest = frame.ctrl.compensators_digest,
    }, &entry.reply);
    armGreetingSend(frame, entry);
}

/// Parks a duplicate that passed every check and starts the switch predicate
/// (§3.4). The candidate keeps its socket but gets no receive arm: the dialer
/// sends nothing after its greet until it reads a verdict, so a parked
/// candidate is discarded by a plain close.
fn parkCandidate(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    link: cross_task.Payload.PeerLink,
    accepted: *res_handle.SocketHandle,
) void {
    if (entry.state != .up or entry.candidate_state != .none) {
        frame.logger.logger.warn("duplicate peer link rejected", .{
            .ring_idx = frame.ring_idx,
            .host_idx = link.host_idx,
            .link_state = @tagName(entry.state),
        });
        frame.ctrl.closeSocket(accepted);
        return;
    }

    frame.ctrl.moveSocket(&entry.candidate_fd, accepted);
    entry.candidate_version = link.version;
    entry.candidate_state = .parked;
    entry.probe_pending = true;
    // The probe tests liveness now: an acknowledgement that landed before it
    // says nothing about the link the candidate would replace.
    entry.acked = false;

    frame.logger.logger.warn("duplicate peer link parked", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .index_idx = entry.index_idx,
    });
    probeCandidate(frame, entry);
}

/// Sends the pulse that decides the parked candidate and arms its one-shot
/// deadline (§3.4, §4.8). A push the ring refuses leaves the candidate parked
/// and retried on the next pass, never spinning the loop.
fn probeCandidate(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    if (entry.state != .up or entry.candidate_state != .parked) return;
    if (entry.predicate_task != null) return;

    sendFrame(frame, entry, cluster_transport.OP_PULSE, &.{}, null) catch |err| switch (err) {
        error.Backpressure, error.RingFull, error.NoFreeSlots, error.OutOfMemory => return,
        else => {
            killLink(frame, entry, "pulse could not be submitted");
            return;
        },
    };
    entry.probe_pending = false;

    // The clock starts when the probe is on the wire: a refused push must not
    // spend the candidate's deadline on a pulse that never went out.
    const cluster = frame.ctrl.cfg.cluster.?;
    setDeadlineSpec(&entry.predicate_spec, cluster.pulse_timeout.value());

    const task_idx = frame.ring.slots.add(.{ .predicate_timeout = .{
        .host_idx = entry.host_idx,
        .epoch = entry.epoch,
    } }) catch |err| {
        dropCandidate(frame, entry, @errorName(err));
        return;
    };
    entry.predicate_task = task_idx;
    frame.ring.ring.pushTicker(task_idx, &entry.predicate_spec, 1, .{}) catch |err| {
        frame.ring.slots.del(task_idx);
        entry.predicate_task = null;
        dropCandidate(frame, entry, @errorName(err));
    };
}

/// Discards the candidate without a verdict: the probe could not be timed, so
/// nothing decides the switch and the established link keeps serving. The peer
/// retries the dial with the backoff in force.
fn dropCandidate(frame: *Frame, entry: *cluster_transport.LinkEntry, reason: []const u8) void {
    entry.candidate_state = .none;
    entry.probe_pending = false;
    cancelTask(frame, entry.predicate_task);
    entry.predicate_task = null;

    frame.logger.logger.warn("duplicate peer link dropped", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .reason = reason,
    });
    frame.ctrl.closeSocket(&entry.candidate_fd);
}

/// The probe's acknowledgement landed: the established link is alive, so the
/// candidate is the suspicious side. It gets `host_index_squatting` and is
/// closed after that send's completion; the link is untouched (§3.4).
fn resolveProbe(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    // The acknowledgement stays set: it also satisfies the link's keepalive
    // clock, which shares the flag (§4.8).
    entry.probe_pending = false;
    cancelTask(frame, entry.predicate_task);
    entry.predicate_task = null;
    if (entry.candidate_state != .parked) return;

    entry.candidate_state = .greeting;
    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = @intCast(frame.ctrl.cfg.host_index),
        .index_idx = entry.index_idx,
        .ring_ops_exponent = frame.ctrl.cfg.ring_ops_exponent,
        .verdict = .host_index_squatting,
        .compensators_digest = frame.ctrl.compensators_digest,
    }, &entry.candidate_reply);

    const task_idx = frame.ring.slots.add(.{ .pulse = .{
        .host_idx = entry.host_idx,
        .epoch = entry.epoch,
    } }) catch |err| {
        entry.candidate_state = .none;
        frame.logger.logger.warn("duplicate peer link rejected", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        frame.ctrl.closeSocket(&entry.candidate_fd);
        return;
    };
    frame.ring.ring.pushSend(
        frame.ctrl.borrowSocket(&entry.candidate_fd),
        task_idx,
        &entry.candidate_reply,
        cluster_transport.REPLY_LEN,
        .{},
    ) catch |err| {
        frame.ring.slots.del(task_idx);
        entry.candidate_state = .none;
        frame.logger.logger.warn("duplicate peer link rejected", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        frame.ctrl.closeSocket(&entry.candidate_fd);
        return;
    };
    entry.candidate_reply_task = task_idx;

    frame.logger.logger.warn("duplicate peer link rejected: host_index_squatting", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .index_idx = entry.index_idx,
    });
}

/// Settles the switch predicate's answer: the candidate is closed once the
/// verdict left whole, its descriptor no longer owned by the entry, and is
/// closed on a refusal too, so it never lingers as a descriptor nobody owns.
/// The slot is already retired by the dispatcher, so the freshness check is the
/// task number the entry still holds.
fn settlePulse(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    task_idx: u64,
    link: cqe_view.Link,
    result: SendResult,
) void {
    if (entry.candidate_reply_task != task_idx) return;
    entry.candidate_reply_task = null;

    switch (result) {
        .sent => |sent| {
            if (sent != cluster_transport.REPLY_LEN) {
                frame.logger.logger.warn("duplicate peer link verdict did not leave whole", .{
                    .ring_idx = frame.ring_idx,
                    .host_idx = link.host_idx,
                    .sent = sent,
                });
            }
        },
        .failed => |errno| frame.logger.logger.warn("duplicate peer link verdict failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = link.host_idx,
            .errno = @backingInt(errno),
        }),
    }

    entry.candidate_state = .none;
    closePeerFd(frame, link.host_idx, link.epoch, &entry.candidate_fd);
}

/// The switch predicate's answer left: the candidate is closed after it.
pub fn onPulse(frame: *Frame, entry: *cluster_transport.LinkEntry, view: cqe_view.Sent) void {
    settlePulse(frame, entry, view.task_idx, view.link, .{ .sent = view.sent });
}

/// The switch predicate's answer was refused: the candidate is closed all the
/// same, because no descriptor may outlive its owner.
pub fn onPulseFailed(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
    errno: std.os.linux.E,
) void {
    settlePulse(frame, entry, view.task_idx, view.link, .{ .failed = errno });
}

/// The predicate's clock ran out: no acknowledgement means the established
/// link is dead, and the candidate takes its place (§3.4).
pub fn onPredicateTimeout(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
) void {
    if (entry.predicate_task != view.task_idx) return;
    entry.predicate_task = null;
    if (entry.epoch != view.link.epoch) return;
    if (entry.candidate_state != .parked) return;

    // The acknowledgement may have landed in this same drain, before the tick.
    if (entry.acked) {
        resolveProbe(frame, entry);
        return;
    }
    killLink(frame, entry, "pulse not acknowledged");
}

/// The effective repeating keepalive cadence: the configured interval capped
/// below half the isolation window so an idle healthy link refreshes liveness
/// at least twice per silence window. Integer division floors the cap and the
/// clamp keeps tiny windows at 1 ns.
pub fn effectiveKeepaliveNs(keepalive_interval_ns: i64, isolation_window_ns: i64) i64 {
    const cap = @max(@as(i64, 1), @divTrunc(isolation_window_ns - 1, 2));
    return @min(keepalive_interval_ns, cap);
}

/// Arms the repeating keepalive on a link that just went `up` (§4.8). The
/// handshake itself proved the peer alive, so the first tick has an
/// acknowledgement to spend; from then on a tick sends one pulse and the next
/// tick must find its answer. The ticker keeps its slot across ticks, so only
/// its final (canceled) completion releases it.
pub fn armKeepalive(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    if (entry.keepalive_task != null) return;
    const cluster = frame.ctrl.cfg.cluster orelse return;

    const effective_ns = effectiveKeepaliveNs(
        cluster.keepalive_interval.value(),
        frame.ctrl.cfg.isolation_window_ms.value(),
    );
    setDeadlineSpec(&entry.keepalive_spec, effective_ns);

    const task_idx = frame.ring.slots.add(.{ .keepalive_tick = .{
        .host_idx = entry.host_idx,
        .epoch = entry.epoch,
    } }) catch |err| {
        frame.logger.logger.err("peer keepalive arm failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        return;
    };
    frame.ring.ring.pushTicker(task_idx, &entry.keepalive_spec, 0, .{}) catch |err| {
        frame.ring.slots.del(task_idx);
        frame.logger.logger.err("peer keepalive arm failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        return;
    };

    entry.keepalive_task = task_idx;
    entry.keepalive_pending = false;
    entry.acked = true;
}

/// Stops the keepalive when its link ends. The ticker's own final completion is
/// what releases the slot; clearing the field first makes a late tick
/// attributable.
pub fn cancelKeepalive(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    entry.keepalive_pending = false;
    const task = entry.keepalive_task orelse return;
    entry.keepalive_task = null;
    cancelTask(frame, task);
}

/// One keepalive tick: a send error or a missing acknowledgement kills the link
/// the same way any other link death does (§3.6, §4.8).
///
/// The ticker keeps its slot across ticks, so only its final completion retires
/// it, and that retirement is the dispatcher's: a final tick just forgets the
/// task number.
pub fn onKeepaliveTick(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.KeepaliveTick,
) void {
    const task = entry.keepalive_task orelse return;
    if (task != view.task_idx) return;
    if (view.final) {
        entry.keepalive_task = null;
        return;
    }
    if (entry.epoch != view.link.epoch) return;
    if (entry.state != .up) return;

    if (!entry.acked) {
        killLink(frame, entry, "keepalive not acknowledged");
        return;
    }
    sendKeepalivePulse(frame, entry);
}

/// Sends the keepalive's pulse. The flag clears only once the frame is on the
/// ring: a refused push is retried on the next pass instead of spending the
/// peer's answer on a pulse that never left.
pub fn sendKeepalivePulse(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    if (entry.state != .up) return;
    sendFrame(frame, entry, cluster_transport.OP_PULSE, &.{}, null) catch |err| switch (err) {
        error.Backpressure, error.RingFull, error.NoFreeSlots, error.OutOfMemory => {
            entry.keepalive_pending = true;
            return;
        },
        else => {
            killLink(frame, entry, "keepalive pulse could not be submitted");
            return;
        },
    };
    entry.keepalive_pending = false;
    entry.acked = false;
}

/// The probe failed: the candidate replaces the established link. The old
/// socket is retired with its own close, the stream state returns to absolute
/// zero and nothing is replayed, because the old host cannot send anything
/// more (§3.4).
fn promoteCandidate(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    reason: []const u8,
) void {
    const version = entry.candidate_version;
    entry.candidate_state = .none;
    entry.probe_pending = false;
    cancelTask(frame, entry.predicate_task);
    entry.predicate_task = null;

    closeEntryFd(frame, entry);
    entry.state = .none;
    entry.resetConnection();

    frame.ctrl.moveSocket(&entry.fd, &entry.candidate_fd);
    entry.version = version;
    entry.state = .greeting;
    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = @intCast(frame.ctrl.cfg.host_index),
        .index_idx = entry.index_idx,
        .ring_ops_exponent = frame.ctrl.cfg.ring_ops_exponent,
        .verdict = .ok,
        .compensators_digest = frame.ctrl.compensators_digest,
    }, &entry.reply);

    frame.logger.logger.warn("peer link replaced", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .index_idx = entry.index_idx,
        .reason = reason,
    });
    armGreetingSend(frame, entry);
}

fn armGreetingSend(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    const task_idx = frame.ring.slots.add(.{ .greeting_send = .{
        .host_idx = entry.host_idx,
        .epoch = entry.epoch,
    } }) catch |err| {
        killLink(frame, entry, @errorName(err));
        return;
    };
    frame.ring.ring.pushSend(frame.ctrl.borrowSocket(&entry.fd), task_idx, &entry.reply, cluster_transport.REPLY_LEN, .{}) catch |err| {
        frame.ring.slots.del(task_idx);
        killLink(frame, entry, @errorName(err));
        return;
    };
    entry.greeting_task = task_idx;
}

/// Settles the answer's send: a whole reply takes the link `up`, a short or
/// refused one kills it. The slot is already retired by the dispatcher, so the
/// freshness check is the task number the entry still holds.
fn settleGreetingSend(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    task_idx: u64,
    link: cqe_view.Link,
    result: SendResult,
) void {
    if (entry.greeting_task != task_idx) return;
    entry.greeting_task = null;
    if (entry.epoch != link.epoch) return;

    switch (result) {
        .failed => killLink(frame, entry, "greeting send failed"),
        .sent => |sent| {
            if (sent != cluster_transport.REPLY_LEN) {
                killLink(frame, entry, "greeting send failed");
                return;
            }
            const reply = cluster_transport.decodeReply(&entry.reply) catch {
                killLink(frame, entry, "greeting reply decode failed");
                return;
            };
            if (reply.verdict != .ok) {
                closeEntryFd(frame, entry);
                entry.state = .none;
                entry.resetConnection();
                return;
            }
            if (!std.mem.eql(u8, &reply.compensators_digest, &frame.ctrl.compensators_digest)) {
                killLink(frame, entry, "peer registry mismatch");
                return;
            }

            entry.state = .up;
            entry.markUp(zigring.monotonicNs());
            entry.resetConnection();
            armReceive(frame, entry);
            armKeepalive(frame, entry);
            frame.logger.logger.info("peer link up", .{
                .ring_idx = frame.ring_idx,
                .host_idx = entry.host_idx,
                .index_idx = entry.index_idx,
            });
            catchUpOnLinkUp(frame, entry.host_idx);
        },
    }
}

/// The answer to a candidate left whole: the link goes `up` and arms its
/// receive and its keepalive.
pub fn onGreetingSend(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.Sent,
) void {
    settleGreetingSend(frame, entry, view.task_idx, view.link, .{ .sent = view.sent });
}

/// The answer to a candidate was refused: the link dies and the lower host
/// retries.
pub fn onGreetingSendFailed(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
    errno: std.os.linux.E,
) void {
    settleGreetingSend(frame, entry, view.task_idx, view.link, .{ .failed = errno });
}

/// Arms the next receive: the header remainder, or the body remainder of the
/// one open reservation. The arm is gated by the undelivered backlog (§4.3).
fn armReceive(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    if (entry.state != .up) return;
    if (entry.recv_task != null) return;

    var dst: []u8 = undefined;
    if (entry.open_reservation != null) {
        const frame_len: usize = std.mem.readInt(u16, entry.frame_hdr[2..4], .little);
        dst = entry.frame_slot.?[entry.frame_filled..frame_len];
    } else {
        const window = frame.ctrl.cfg.cluster.?.reorder_window;
        if (entry.pushed_absolute - entry.delivered >= window) return;
        dst = entry.frame_hdr[entry.filled_hdr..4];
    }
    if (dst.len == 0) return;

    const task_idx = frame.ring.slots.add(.{ .frame_recv = .{
        .host_idx = entry.host_idx,
        .epoch = entry.epoch,
    } }) catch |err| {
        killLink(frame, entry, @errorName(err));
        return;
    };
    frame.ring.ring.pushRecv(frame.ctrl.borrowSocket(&entry.fd), task_idx, dst, .{}) catch |err| {
        frame.ring.slots.del(task_idx);
        killLink(frame, entry, @errorName(err));
        return;
    };
    entry.recv_task = task_idx;
}

/// Settles one receive: the bytes land in the header or in the body of the one
/// open reservation, a refusal and an orderly close both kill the link. The
/// slot is already retired by the dispatcher, so the freshness check is the
/// task number the entry still holds.
fn settleFrameRecv(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    task_idx: u64,
    link: cqe_view.Link,
    result: ReadResult,
) void {
    if (entry.recv_task != task_idx) return;
    entry.recv_task = null;
    if (entry.epoch != link.epoch) return;

    switch (result) {
        .failed => killLink(frame, entry, "receive error"),
        .closed => killLink(frame, entry, "peer closed"),
        .got => |got| {
            if (entry.open_reservation == null) {
                entry.filled_hdr += got;
                if (entry.filled_hdr < 4) {
                    armReceive(frame, entry);
                    return;
                }
                onFrameHeader(frame, entry);
                return;
            }

            entry.frame_filled += got;
            const frame_len: usize = std.mem.readInt(u16, entry.frame_hdr[2..4], .little);
            if (entry.frame_filled < frame_len) {
                armReceive(frame, entry);
                return;
            }

            const abs = entry.open_reservation.?;
            entry.reorder.commit(abs, frame_len);
            entry.filled_hdr = 0;
            entry.open_reservation = null;
            entry.frame_slot = null;
            entry.frame_filled = 0;
            drainFrames(frame, entry);
            armReceive(frame, entry);
        },
    }
}

/// Bytes arrived: they fill the header or the open reservation's body.
pub fn onFrameRecv(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.Got,
) void {
    settleFrameRecv(frame, entry, view.task_idx, view.link, .{ .got = view.got });
}

/// The peer closed the connection in the middle of the stream: the link dies.
pub fn onFrameClosed(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
) void {
    settleFrameRecv(frame, entry, view.task_idx, view.link, .closed);
}

/// The receive was refused: the link dies.
pub fn onFrameRecvFailed(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
    errno: std.os.linux.E,
) void {
    settleFrameRecv(frame, entry, view.task_idx, view.link, .{ .failed = errno });
}

/// A complete four-byte prefix: validate the length, lift the sequence number
/// and reserve the slot the body lands in (§4.3).
fn onFrameHeader(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    const seq_id = std.mem.readInt(u16, entry.frame_hdr[0..2], .little);
    const frame_len: usize = std.mem.readInt(u16, entry.frame_hdr[2..4], .little);
    if (!cluster_transport.frameLenValid(frame_len)) {
        killLink(frame, entry, "frame length out of range");
        return;
    }

    const window = frame.ctrl.cfg.cluster.?.reorder_window;
    const abs = cluster_transport.lift(entry.reorder.wave, seq_id, window) orelse {
        killLink(frame, entry, "unliftable sequence number");
        return;
    };
    const slot = entry.reorder.reserve(abs) catch |err| {
        killLink(frame, entry, @errorName(err));
        return;
    };
    @memcpy(slot[0..4], entry.frame_hdr[0..]);
    entry.open_reservation = abs;
    entry.frame_slot = slot;
    entry.frame_filled = 4;
    entry.pushed_absolute = @max(entry.pushed_absolute, abs + 1);
    armReceive(frame, entry);
}

pub const DispatchResult = enum { consumed, retry, death };

/// Delivers every committed frame at the delivery cursor. A frame the control
/// plane cannot hold stays at the head and is retried next pass (§4.3).
pub fn drainFrames(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    while (true) {
        const bytes = entry.reorder.peekHeadCond(entry.delivered) orelse return;
        switch (dispatchFrame(frame, entry, bytes)) {
            .consumed => {
                // Liveness advances only at the consumed boundary: a partial
                // header/body or a frame the dispatcher refused never counts.
                entry.refreshLiveness(zigring.monotonicNs());
                entry.reorder.dropHead();
                entry.delivered += 1;
            },
            .retry => return,
            .death => {
                killLink(frame, entry, "unknown op code");
                return;
            },
        }
    }
}

pub fn dispatchFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    const op = bytes[21];
    // The class of the op code decides the dispatcher (§3 of the transport
    // design): control frames are served here, consensus frames go to the
    // driver, and every transport op is handled explicitly so no frame can
    // permanently stall the delivery cursor.
    const class = cluster_transport.frameClass(op) orelse return .death;
    switch (class) {
        .control => switch (op) {
            cluster_transport.OP_PULSE => {
                sendFrame(frame, entry, cluster_transport.OP_PULSE_ACK, &.{}, null) catch |err| switch (err) {
                    error.Backpressure, error.RingFull => return .retry,
                    else => return .death,
                };
                return .consumed;
            },
            cluster_transport.OP_PULSE_ACK => {
                entry.acked = true;
                return .consumed;
            },
            cluster_transport.OP_DECISION => return onDecisionFrame(frame, entry, bytes),
            // A control code this build does not know is a vocabulary
            // mismatch, not a corrupt frame: a newer peer may send it.
            else => return .retry,
        },
        .consensus => return onConsensusFrame(frame, entry, bytes),
        .transport => return onTransportFrame(frame, entry, bytes),
    }
}

/// Transport-class frames: catch-up requests, responses, and commits drive
/// the requester/responder, and snapshot requests select a pinned source for
/// the responder session. Reserved transport codes are consumed with a warning
/// so no frame stalls a link.
fn onTransportFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    const op = bytes[21];
    switch (op) {
        cluster_transport.OP_DELIVER_LOG => return onDeliverLogFrame(frame, entry, bytes),
        cluster_transport.OP_DELIVER_LOG_RESPONSE => return onDeliverLogResponseFrame(frame, entry, bytes),
        cluster_transport.OP_DELIVER_LOG_COMMIT => return onDeliverLogCommitFrame(frame, entry, bytes),
        cluster_transport.OP_DELIVER_SNAPSHOT => return onDeliverSnapshotFrame(frame, entry, bytes),
        cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT => return onDeliverSnapshotCommitFrame(frame, entry, bytes),
        cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE => return onDeliverSnapshotResponseFrame(frame, entry, bytes),
        else => {
            frame.logger.logger.warn("reserved transport op code ignored", .{
                .ring_idx = frame.ring_idx,
                .host_idx = entry.host_idx,
                .op_code = op,
            });
            return .consumed;
        },
    }
}

// ============================================================================
// Catch-up responder: per-link/per-log-host sessions and history source
// ============================================================================

const responder_diag_undecided_tail = "undecided_tail";
const responder_diag_wal_read_error = "wal_read_error";
const responder_diag_send_pressure = "send_pressure";
const responder_diag_source_unavailable = "source_unavailable";
const responder_diag_registry_error = "registry_read_error";
const responder_diag_no_snapshot = "no_snapshot";
const responder_diag_snapshot_read_error = "snapshot_read_error";

/// The history source a responder session reads from. Chosen per request and
/// runtime-only: the live in-memory ring while resident, else the durable
/// consensus WAL after the snapshot retention floor.
const ResponderSource = enum { ring, wal };

/// One responder session for a `(link, log_host)` pair. `seq_id` names the one
/// response in flight; `cursor_pos`/`cursor_offset` advance only after the
/// matching commit. Runtime-only and never persisted or snapshotted.
const ResponderSession = struct {
    active: bool = false,
    seq_id: u32 = 0,
    source: ResponderSource = .ring,
    after_state_id: u128 = 0,
    initialized: bool = false,
    cursor_pos: u64 = 0,
    cursor_offset: u32 = 0,
    awaiting_commit: bool = false,
    pending_end_pos: u64 = 0,
    pending_end_offset: u32 = 0,
    pending_final: bool = false,
    /// Set when the response send hit backpressure: the next pass reports a
    /// diagnostic instead of stalling the link forever.
    pending_diag: ?[]const u8 = null,
    pending_diag_seq: u32 = 0,
};

/// One responder session for a `(link, log_host)` snapshot transfer. The
/// registry line, WAL tag, and open snapshot descriptor are pinned at session
/// start so neither a newer registry line nor a concurrent local snapshot
/// procedure can change an already-started transfer. Runtime-only and never
/// persisted or snapshotted.
pub const SnapshotResponderSession = struct {
    active: bool = false,
    seq_id: u32 = 0,
    awaiting_commit: bool = false,
    /// The committed registry line's `state = Y` and `wal_path`, plus the tag
    /// parsed from that path.
    state: u128 = 0,
    wal_path: ?[]u8 = null,
    tag: u128 = 0,
    /// Pinned descriptor of the snapshot dump; closed on every session
    /// cleanup path.
    snapshot_fd: res_handle.FileHandle = .{},
    dump_len: u64 = 0,
    /// The fixed header and header/data/log cursor state Phase 3 drives.
    header: snapshot_transfer.Header = .{
        .host_idx = 0,
        .index_idx = 0,
        .state = 0,
        .dump_len = 0,
    },
    phase: snapshot_transfer.Phase = .header,
    dump_cursor: snapshot_transfer.DumpCursor = .{ .dump_len = 0, .offset = 0 },
    /// Length of the data chunk currently in flight. Set only after a
    /// successful send and consumed by the matching commit when advancing the
    /// cursor, so a backpressured send never moves the offset.
    pending_chunk_len: usize = 0,
    /// A matching commit was accepted and the next response still has to be
    /// submitted. The visible phase/seq/cursor stay at the previous exchange
    /// until that next send succeeds, so backpressure at a commit never
    /// advances the session.
    next_pending: bool = false,
    /// The request frame itself is being replayed after send backpressure;
    /// the replay resumes the pinned session instead of restarting at seq 0.
    request_retry: bool = false,
    /// Source failure reply waiting for `sendFrame`: a backpressure retry
    /// resends this exact diagnostic instead of re-selecting or duplicating
    /// the failure.
    pending_failure: ?[]const u8 = null,
    pending_failure_seq: u32 = 0,
    /// Test-only seam: makes the next snapshot response send report a
    /// terminal failure.
    test_send_failure: bool = false,
};

/// The runtime blob attached to a LinkEntry: one session per local log host.
const ResponderLinkState = struct {
    sessions: []ResponderSession,
    snapshots: ?[]SnapshotResponderSession = null,
};

fn cleanupSnapshotSession(allocator: std.mem.Allocator, session: *SnapshotResponderSession) void {
    _ = res_handle.close(&session.snapshot_fd);
    if (session.wal_path) |path| allocator.free(path);
    session.* = .{};
}

fn responderLinkDeinit(allocator: std.mem.Allocator, slot: *?*anyopaque) void {
    const raw = slot.* orelse return;
    const link_state: *ResponderLinkState = @ptrCast(@alignCast(raw));
    if (link_state.snapshots) |snapshots| {
        for (snapshots) |*session| cleanupSnapshotSession(allocator, session);
        allocator.free(snapshots);
    }
    allocator.free(link_state.sessions);
    allocator.destroy(link_state);
    slot.* = null;
}

fn responderSessions(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    create: bool,
) ?[]ResponderSession {
    const logic = frame.logic orelse return null;
    if (entry.runtime_state) |raw| {
        const link_state: *ResponderLinkState = @ptrCast(@alignCast(raw));
        if (link_state.sessions.len == logic.logs.len) return link_state.sessions;
        entry.clearRuntimeState();
        if (!create) return null;
    } else if (!create) {
        return null;
    }
    if (logic.logs.len == 0) return null;
    const link_state = frame.ctrl.allocator.create(ResponderLinkState) catch return null;
    const sessions = frame.ctrl.allocator.alloc(ResponderSession, logic.logs.len) catch {
        frame.ctrl.allocator.destroy(link_state);
        return null;
    };
    for (sessions) |*session| session.* = .{};
    link_state.* = .{ .sessions = sessions };
    entry.runtime_state = @ptrCast(link_state);
    entry.runtime_state_deinit = responderLinkDeinit;
    return sessions;
}

/// The lazily allocated snapshot session table beside the log sessions. It
/// shares the link's runtime blob, so every `clearRuntimeState` path releases
/// both tables and closes any pinned snapshot descriptor.
fn responderSnapshotSessions(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    create: bool,
) ?[]SnapshotResponderSession {
    const logic = frame.logic orelse return null;
    _ = responderSessions(frame, entry, create) orelse return null;
    const raw = entry.runtime_state orelse return null;
    const link_state: *ResponderLinkState = @ptrCast(@alignCast(raw));
    if (link_state.snapshots) |snapshots| return snapshots;
    if (!create) return null;
    if (logic.logs.len == 0) return null;
    const snapshots = frame.ctrl.allocator.alloc(
        SnapshotResponderSession,
        logic.logs.len,
    ) catch return null;
    for (snapshots) |*session| session.* = .{};
    link_state.snapshots = snapshots;
    return snapshots;
}

/// Read-only access to one `(link, host)` snapshot responder session. Used by
/// the tests and Phase 3 stream code; returns null when no table exists yet.
pub fn responderSnapshotSessionFor(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
) ?*SnapshotResponderSession {
    const logic = frame.logic orelse return null;
    if (host_id >= logic.logs.len) return null;
    const snapshots = responderSnapshotSessions(frame, entry, false) orelse return null;
    if (host_id >= snapshots.len) return null;
    return &snapshots[host_id];
}

const PairFloorInfo = struct {
    floor: u128 = 0,
    wal_tag: ?u128 = null,
    writer_faulted: bool = false,
    registry_error: ?anyerror = null,
};

/// The latest local snapshot base for `(log_host, index)` plus the current
/// pair WAL tag. The open pair writer carries the snapshot/rotation base; the
/// registry line supplies the same value before a writer exists (and any newer
/// committed snapshot).
fn pairFloorInfo(frame: *Frame, log_host: u8) PairFloorInfo {
    var info = PairFloorInfo{};
    if (frame.ctrl.walWriterFor(log_host, frame.index_idx)) |writer| {
        info.floor = writer.tag;
        info.wal_tag = writer.tag;
        info.writer_faulted = writer.faulted;
    } else |_| {}

    const list = frame.ctrl.loadRegistry(frame.index_idx) catch |err| {
        info.registry_error = err;
        return info;
    };
    defer if (list) |entries| frame.ctrl.freeRegistry(entries);
    const entries = list orelse return info;
    const entry = resources.Controller.lastLineFor(entries, log_host) orelse return info;
    if (entry.state > info.floor) info.floor = entry.state;
    if (info.wal_tag == null) {
        if (wal.walTagFromPath(entry.wal_path)) |tag| info.wal_tag = tag;
    }
    return info;
}

fn appliedSliceOf(frame: *Frame, log_host: u8) u128 {
    const logic = frame.logic orelse return 0;
    if (log_host >= logic.states.len) return 0;
    if (log_host >= logic.states[log_host].applied.len) return 0;
    return logic.states[log_host].applied[log_host];
}

fn logHasHistory(frame: *Frame, log_host: u8) bool {
    const logic = frame.logic orelse return false;
    if (log_host >= logic.logs.len) return false;
    const log = &logic.logs[log_host];
    if (log.status.tail > 1 or log.status.head > 1) return true;
    if (log.ring.tail > 1 or log.ring.head > 1) return true;
    if (appliedSliceOf(frame, log_host) != 0) return true;
    return false;
}

/// Whether the cluster isolation registry marks `host` isolated at its
/// current local epoch. Shared by responder acceptance and requester peer
/// selection.
fn catchUpHostIsolated(frame: *Frame, host: u8) bool {
    const logic = frame.logic orelse return false;
    const current_epoch: u32 = if (host < logic.states.len) state.epochOf(logic.states[host].state) else 0;
    for (logic.logs) |*log| {
        var it = log.registry.iterator();
        while (it.next()) |bucket| {
            const record = bucket.val;
            if (record.host != host) continue;
            if (current_epoch <= record.epoch) return true;
        }
    }
    return false;
}

/// A peer is eligible to be served when its link is established, not silent,
/// and not marked isolated by the cluster isolation registry.
fn catchUpPeerEligible(frame: *Frame, entry: *cluster_transport.LinkEntry) bool {
    if (entry.state != .up) return false;
    if (entry.silent) return false;
    if (entry.host_idx == ownHost(frame)) return false;
    if (frame.logic == null) return false;
    return !catchUpHostIsolated(frame, entry.host_idx);
}

const RingStart = struct { start_pos: u64 };

/// The live in-memory ring can serve the request when the first requested
/// position is resident with a present body and readable status slot. Applied
/// positions clear their body buffers, which is what hands the request to the
/// durable WAL.
fn ringSourceStart(frame: *Frame, log_host: u8, after_state_id: u128) ?RingStart {
    const logic = frame.logic orelse return null;
    if (log_host >= logic.logs.len) return null;
    const log = &logic.logs[log_host];
    if (log.status.tail <= 1 and log.ring.tail <= 1) return null;

    var start: u64 = 1;
    if (after_state_id != 0) {
        if (log.positionOfSlice(after_state_id)) |pos| {
            start = pos + 1;
        } else {
            const low = state.sliceOf(after_state_id);
            start = if (low == 0) 1 else low + 1;
        }
    }
    if (start < log.ring.head) return null;
    if (start > log.ring.tail) return null;
    if (start == log.ring.tail) return .{ .start_pos = start };
    const entry = log.ring.atConst(start);
    if (entry.slice == 0 or entry.body.len == 0) return null;
    if (log.status.retainedAt(start) == null) return null;
    return .{ .start_pos = start };
}

const WalStreamRecord = struct {
    position: u64,
    slice: u128,
    status: ?state.OpStatus,
    body: []const u8,
};

const WalReadResult = struct {
    records: []const WalStreamRecord,
    saw_consensus: bool,
};

/// Synchronously walks one pair's durable WAL and coalesces tagged consensus
/// entries into ordered records after `after_state_id`. Uses the same
/// `WalReadFile`/`FileReadProcess` path as startup recovery and drains each
/// block with a direct `pread`.
fn readWalRecordsFor(
    frame: *Frame,
    log_host: u8,
    tag: u128,
    after_state_id: u128,
    arena_alloc: std.mem.Allocator,
) !WalReadResult {
    var builder = snapshot.ConsensusTailBuilder.init(arena_alloc, log_host);
    defer builder.deinit();
    var saw_consensus = false;

    const reader = try frame.ctrl.walOpenRead(log_host, frame.index_idx, tag);
    defer frame.ctrl.walCloseRead(reader);
    const process = try reader.beginRead(frame.ctrl.allocator, .read_all);
    defer reader.endRead(frame.ctrl.allocator, process);

    var pending = try process.advance();
    while (!process.done) {
        if (pending) |request| {
            const res = std.os.linux.pread(
                reader.fd,
                request.dst.ptr,
                request.dst.len,
                @intCast(request.offset),
            );
            const errno = std.os.linux.errno(res);
            if (errno != .SUCCESS) return error.WalReadFailed;
            process.consume(res);
            pending = null;
        }
        while (true) {
            const maybe = process.nextRecord() catch return error.WalReadFailed;
            const record = maybe orelse break;
            switch (wal.decodeEntry(record.op) catch return error.WalReadFailed) {
                .legacy => {},
                .consensus => |entry| {
                    saw_consensus = true;
                    builder.observe(entry) catch return error.WalReadFailed;
                },
            }
        }
        if (process.done) break;
        pending = process.advance() catch return error.WalReadFailed;
    }

    const tail = builder.finish(after_state_id) catch return error.WalReadFailed;
    const records = try arena_alloc.alloc(WalStreamRecord, tail.records.len);
    for (tail.records, 0..) |record, idx| {
        records[idx] = .{
            .position = record.position orelse @as(u64, @intCast(idx + 1)),
            .slice = record.slice,
            .status = record.status,
            .body = record.body,
        };
    }
    return .{ .records = records, .saw_consensus = saw_consensus };
}

fn terminalStreamStatus(status: state.OpStatus) ?cluster_transport.LogStreamStatus {
    return switch (status) {
        .none => null,
        .committed => .committed,
        .rejected => .rejected,
    };
}

const NextReplyKind = enum { log_data, out_of_date, failure };

const NextReply = struct {
    kind: NextReplyKind,
    data: []const u8 = &.{},
    final: bool = false,
    state_id: u128 = 0,
    diag: []const u8 = "",
    end_pos: u64 = 0,
    end_offset: u32 = 0,
};

fn failureReply(diag: []const u8) NextReply {
    return .{ .kind = .failure, .diag = diag };
}

fn emptyFinalReply() NextReply {
    return .{ .kind = .log_data, .data = &.{}, .final = true };
}

const ChunkBuild = struct {
    written: usize = 0,
    end_pos: u64 = 0,
    end_offset: u32 = 0,
    final: bool = false,
    undecided: bool = false,
};

const ChunkError = error{ SourceUnavailable, EncodeFailed };

fn buildRingChunk(
    log: *state.Log,
    start_pos: u64,
    start_offset: u32,
    buf: []u8,
) ChunkError!ChunkBuild {
    var pos = start_pos;
    var offset = start_offset;
    var written: usize = 0;
    var rec_buf: [cluster_transport.LOG_STREAM_BODY_MAX + 32]u8 = undefined;
    var result = ChunkBuild{ .end_pos = start_pos, .end_offset = start_offset };

    while (true) {
        if (pos >= log.ring.tail or pos >= log.status.tail) {
            result.end_pos = pos;
            result.end_offset = 0;
            result.final = true;
            break;
        }
        const slot = log.status.retainedAt(pos) orelse return error.SourceUnavailable;
        if (slot.status == .none) {
            result.end_pos = pos;
            result.end_offset = 0;
            result.final = false;
            result.undecided = true;
            break;
        }
        if (written == buf.len) {
            result.end_pos = pos;
            result.end_offset = 0;
            result.final = false;
            break;
        }
        const entry = log.ring.retainedAt(pos) orelse return error.SourceUnavailable;
        if (entry.slice == 0 or entry.body.len == 0) return error.SourceUnavailable;
        const stream_status = terminalStreamStatus(slot.status) orelse return error.SourceUnavailable;
        const rec_len = cluster_transport.encodeLogStreamRecord(&rec_buf, .{
            .slice = entry.slice,
            .status = stream_status,
            .body = entry.body,
        }) catch return error.EncodeFailed;
        if (offset >= rec_len) return error.SourceUnavailable;
        const remaining = rec_buf[@as(usize, offset)..rec_len];
        const take = @min(buf.len - written, remaining.len);
        @memcpy(buf[written..][0..take], remaining[0..take]);
        written += take;
        if (take < remaining.len) {
            result.end_pos = pos;
            result.end_offset = offset + @as(u32, @intCast(take));
            result.final = false;
            break;
        }
        pos += 1;
        offset = 0;
    }
    result.written = written;
    return result;
}

fn walFindRecord(records: []const WalStreamRecord, pos: u64) ?usize {
    for (records, 0..) |record, idx| {
        if (record.position == pos) return idx;
    }
    return null;
}

fn walHasLaterRecord(records: []const WalStreamRecord, pos: u64) bool {
    for (records) |record| {
        if (record.position > pos) return true;
    }
    return false;
}

fn buildWalChunk(
    records: []const WalStreamRecord,
    start_pos: u64,
    start_offset: u32,
    buf: []u8,
) ChunkError!ChunkBuild {
    var pos = start_pos;
    var offset = start_offset;
    var written: usize = 0;
    var rec_buf: [cluster_transport.LOG_STREAM_BODY_MAX + 32]u8 = undefined;
    var result = ChunkBuild{ .end_pos = start_pos, .end_offset = start_offset };

    while (true) {
        if (offset > 0) {
            const idx = walFindRecord(records, pos) orelse return error.SourceUnavailable;
            const record = records[idx];
            const stream_status = if (record.status) |status| terminalStreamStatus(status) else null;
            const chosen = stream_status orelse return error.SourceUnavailable;
            const rec_len = cluster_transport.encodeLogStreamRecord(&rec_buf, .{
                .slice = record.slice,
                .status = chosen,
                .body = record.body,
            }) catch return error.EncodeFailed;
            if (offset >= rec_len) return error.SourceUnavailable;
            const remaining = rec_buf[@as(usize, offset)..rec_len];
            const take = @min(buf.len - written, remaining.len);
            @memcpy(buf[written..][0..take], remaining[0..take]);
            written += take;
            if (take < remaining.len) {
                result.end_pos = pos;
                result.end_offset = offset + @as(u32, @intCast(take));
                result.final = false;
                break;
            }
            pos += 1;
            offset = 0;
            continue;
        }

        const found = walFindRecord(records, pos);
        if (found == null) {
            if (walHasLaterRecord(records, pos)) {
                result.end_pos = pos;
                result.end_offset = 0;
                result.final = false;
                result.undecided = true;
            } else {
                result.end_pos = pos;
                result.end_offset = 0;
                result.final = true;
            }
            break;
        }
        const record = records[found.?];
        const status = record.status orelse {
            result.end_pos = pos;
            result.end_offset = 0;
            result.final = false;
            result.undecided = true;
            break;
        };
        const stream_status = terminalStreamStatus(status) orelse {
            result.end_pos = pos;
            result.end_offset = 0;
            result.final = false;
            result.undecided = true;
            break;
        };
        if (written == buf.len) {
            result.end_pos = pos;
            result.end_offset = 0;
            result.final = false;
            break;
        }
        const rec_len = cluster_transport.encodeLogStreamRecord(&rec_buf, .{
            .slice = record.slice,
            .status = stream_status,
            .body = record.body,
        }) catch return error.EncodeFailed;
        const take = @min(buf.len - written, rec_len);
        @memcpy(buf[written..][0..take], rec_buf[0..take]);
        written += take;
        if (take < rec_len) {
            result.end_pos = pos;
            result.end_offset = @intCast(take);
            result.final = false;
            break;
        }
        pos += 1;
    }
    result.written = written;
    return result;
}

fn logResponderWalError(frame: *Frame, log_host: u8, err: anyerror) void {
    frame.logger.logger.err("wal read failed", .{
        .ring_idx = frame.ring_idx,
        .host_idx = log_host,
        .log_host_id = log_host,
        .err = @errorName(err),
    });
}

/// Builds the next responder reply from the session's source and cursor. Data
/// chunks copy bytes into `chunk`, which the caller sends before returning.
fn buildResponderReply(
    frame: *Frame,
    log_host: u8,
    session: *ResponderSession,
    chunk: []u8,
) NextReply {
    const logic = frame.logic orelse return failureReply(responder_diag_source_unavailable);

    if (session.source == .ring) {
        const log = &logic.logs[log_host];
        const built = buildRingChunk(log, session.cursor_pos, session.cursor_offset, chunk) catch |err| {
            frame.logger.logger.warn("deliver log ring source unavailable", .{
                .ring_idx = frame.ring_idx,
                .log_host_id = log_host,
                .err = @errorName(err),
            });
            return failureReply(responder_diag_source_unavailable);
        };
        if (built.written == 0) {
            if (built.undecided) return failureReply(responder_diag_undecided_tail);
            if (built.final) return emptyFinalReply();
            return failureReply(responder_diag_source_unavailable);
        }
        return .{
            .kind = .log_data,
            .data = chunk[0..built.written],
            .final = built.final,
            .end_pos = built.end_pos,
            .end_offset = built.end_offset,
        };
    }

    const info = pairFloorInfo(frame, log_host);
    if (info.registry_error) |err| {
        logResponderWalError(frame, log_host, err);
        return failureReply(responder_diag_registry_error);
    }
    if (info.writer_faulted) {
        logResponderWalError(frame, log_host, error.WalFaulted);
        return failureReply(responder_diag_wal_read_error);
    }
    var history = info.floor > 0 or logHasHistory(frame, log_host);
    const tag = info.wal_tag orelse {
        if (!history) return .{ .kind = .out_of_date, .state_id = 0 };
        if (info.floor > 0) return emptyFinalReply();
        const applied = appliedSliceOf(frame, log_host);
        if (applied != 0 and session.after_state_id >= applied) return emptyFinalReply();
        frame.logger.logger.err("wal read failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = log_host,
            .log_host_id = log_host,
            .err = "WalOpen",
        });
        return failureReply(responder_diag_wal_read_error);
    };

    var arena = std.heap.ArenaAllocator.init(frame.ctrl.allocator);
    defer arena.deinit();
    const read = readWalRecordsFor(frame, log_host, tag, session.after_state_id, arena.allocator()) catch |err| {
        logResponderWalError(frame, log_host, err);
        return failureReply(responder_diag_wal_read_error);
    };
    if (read.saw_consensus) history = true;
    if (read.records.len == 0) {
        if (history) return emptyFinalReply();
        return .{ .kind = .out_of_date, .state_id = 0 };
    }
    if (!session.initialized) {
        session.initialized = true;
        session.cursor_pos = read.records[0].position;
        session.cursor_offset = 0;
    }
    const built = buildWalChunk(read.records, session.cursor_pos, session.cursor_offset, chunk) catch |err| {
        frame.logger.logger.warn("deliver log WAL source unavailable", .{
            .ring_idx = frame.ring_idx,
            .log_host_id = log_host,
            .err = @errorName(err),
        });
        return failureReply(responder_diag_source_unavailable);
    };
    if (built.written == 0) {
        if (built.undecided) return failureReply(responder_diag_undecided_tail);
        if (built.final) return emptyFinalReply();
        return failureReply(responder_diag_source_unavailable);
    }
    return .{
        .kind = .log_data,
        .data = chunk[0..built.written],
        .final = built.final,
        .end_pos = built.end_pos,
        .end_offset = built.end_offset,
    };
}

const ReplySendResult = enum { sent, backpressure, failed };

fn sendReplyNow(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    seq_id: u32,
    delivery: cluster_transport.LogDelivery,
) ReplySendResult {
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = cluster_transport.encodeDeliverLogResponse(&payload, .{
        .host_id = host_id,
        .seq_id = seq_id,
        .data = delivery,
    }) catch |err| {
        frame.logger.logger.err("deliver log response could not be encoded", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = host_id,
            .seq_id = seq_id,
            .err = @errorName(err),
        });
        return .failed;
    };
    sendFrame(frame, entry, cluster_transport.OP_DELIVER_LOG_RESPONSE, payload[0..len], null) catch |err| switch (err) {
        error.Backpressure, error.RingFull, error.NoFreeSlots, error.OutOfMemory => return .backpressure,
        else => {
            frame.logger.logger.warn("deliver log response could not be sent", .{
                .ring_idx = frame.ring_idx,
                .host_idx = entry.host_idx,
                .log_host_id = host_id,
                .seq_id = seq_id,
                .err = @errorName(err),
            });
            return .failed;
        },
    };
    return .sent;
}

fn flushResponderPendingDiag(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    session: *ResponderSession,
) DispatchResult {
    const diag = session.pending_diag orelse return .consumed;
    const seq = session.pending_diag_seq;
    switch (sendReplyNow(frame, entry, host_id, seq, .{
        .delivery_failure = .{ .diag = diag },
    })) {
        .sent => {
            session.* = .{};
            return .consumed;
        },
        .backpressure => return .retry,
        .failed => {
            session.* = .{};
            return .consumed;
        },
    }
}

fn sendChunkReply(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    session: *ResponderSession,
    reply: NextReply,
) DispatchResult {
    switch (sendReplyNow(frame, entry, host_id, session.seq_id, .{
        .log_data = .{ .data = reply.data, .final = reply.final },
    })) {
        .sent => {
            session.awaiting_commit = true;
            session.pending_end_pos = reply.end_pos;
            session.pending_end_offset = reply.end_offset;
            session.pending_final = reply.final;
            session.pending_diag = null;
            return .consumed;
        },
        .backpressure => {
            frame.logger.logger.warn("deliver log response send backpressure", .{
                .ring_idx = frame.ring_idx,
                .host_idx = entry.host_idx,
                .log_host_id = host_id,
                .seq_id = session.seq_id,
            });
            session.awaiting_commit = false;
            session.pending_diag = responder_diag_send_pressure;
            session.pending_diag_seq = session.seq_id;
            return .retry;
        },
        .failed => {
            session.* = .{};
            return .consumed;
        },
    }
}

fn sendNextResponderReply(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    session: *ResponderSession,
    from_commit: bool,
) DispatchResult {
    var chunk_buf: [cluster_transport.CHUNK_DATA_MAX]u8 = undefined;
    const reply = buildResponderReply(frame, host_id, session, &chunk_buf);
    switch (reply.kind) {
        .log_data => return sendChunkReply(frame, entry, host_id, session, reply),
        .out_of_date => {
            const seq: u32 = if (from_commit) session.seq_id else 0;
            switch (sendReplyNow(frame, entry, host_id, seq, .{
                .out_of_date = .{ .state_id = reply.state_id },
            })) {
                .sent => {
                    session.* = .{};
                    return .consumed;
                },
                .backpressure => {
                    frame.logger.logger.warn("deliver log response send backpressure", .{
                        .ring_idx = frame.ring_idx,
                        .host_idx = entry.host_idx,
                        .log_host_id = host_id,
                        .seq_id = seq,
                    });
                    if (from_commit) {
                        session.pending_diag = responder_diag_send_pressure;
                        session.pending_diag_seq = seq;
                        session.awaiting_commit = false;
                        return .retry;
                    }
                    session.* = .{};
                    return .retry;
                },
                .failed => {
                    session.* = .{};
                    return .consumed;
                },
            }
        },
        .failure => {
            const seq: u32 = if (from_commit) session.seq_id else 0;
            switch (sendReplyNow(frame, entry, host_id, seq, .{
                .delivery_failure = .{ .diag = reply.diag },
            })) {
                .sent => {
                    session.* = .{};
                    return .consumed;
                },
                .backpressure => {
                    frame.logger.logger.warn("deliver log response send backpressure", .{
                        .ring_idx = frame.ring_idx,
                        .host_idx = entry.host_idx,
                        .log_host_id = host_id,
                        .seq_id = seq,
                    });
                    if (from_commit) {
                        session.pending_diag = reply.diag;
                        session.pending_diag_seq = seq;
                        session.awaiting_commit = false;
                        return .retry;
                    }
                    session.* = .{};
                    return .retry;
                },
                .failed => {
                    session.* = .{};
                    return .consumed;
                },
            }
        },
    }
}

/// `OP_DELIVER_LOG` is the catch-up responder entry. It validates the peer and
/// request, replaces any existing `(link, log_host)` session and restarts at
/// `seq_id = 0`, then sends the first stop-and-wait response.
fn onDeliverLogFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    const view = cluster_transport.decodeFrame(bytes) catch return .death;
    syncCatchUpLogResets(frame);
    const request = cluster_transport.decodeDeliverLog(view.payload) catch |err| {
        frame.logger.logger.warn("deliver log request malformed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        return .consumed;
    };

    const logic = frame.logic orelse {
        frame.logger.logger.warn("deliver log request ignored: no consensus driver", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = request.host_id,
        });
        return .consumed;
    };
    if (!catchUpPeerEligible(frame, entry)) {
        clearResponderLinkState(entry);
        frame.logger.logger.warn("deliver log request ignored: peer not eligible", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = request.host_id,
        });
        return .consumed;
    }
    if (request.host_id >= logic.logs.len) {
        frame.logger.logger.warn("deliver log request ignored: unknown log host", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = request.host_id,
        });
        return .consumed;
    }
    const sessions = responderSessions(frame, entry, true) orelse {
        frame.logger.logger.err("deliver log session allocation failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = request.host_id,
        });
        return .consumed;
    };
    const session = &sessions[request.host_id];

    if (session.active and session.pending_diag != null and
        session.after_state_id == request.after_state_id)
    {
        return flushResponderPendingDiag(frame, entry, request.host_id, session);
    }

    // A repeated request for the same log host replaces the old session and
    // restarts at seq_id 0.
    session.* = .{
        .active = true,
        .seq_id = 0,
        .after_state_id = request.after_state_id,
    };

    const info = pairFloorInfo(frame, request.host_id);
    if (info.registry_error) |err| {
        logResponderWalError(frame, request.host_id, err);
        switch (sendReplyNow(frame, entry, request.host_id, 0, .{
            .delivery_failure = .{ .diag = responder_diag_registry_error },
        })) {
            .sent => {
                session.* = .{};
                return .consumed;
            },
            .backpressure => {
                session.* = .{};
                return .retry;
            },
            .failed => {
                session.* = .{};
                return .consumed;
            },
        }
    }
    if (request.after_state_id < info.floor) {
        switch (sendReplyNow(frame, entry, request.host_id, 0, .{
            .out_of_date = .{ .state_id = info.floor },
        })) {
            .sent => {
                session.* = .{};
                return .consumed;
            },
            .backpressure => {
                session.* = .{};
                return .retry;
            },
            .failed => {
                session.* = .{};
                return .consumed;
            },
        }
    }

    if (ringSourceStart(frame, request.host_id, request.after_state_id)) |start| {
        session.source = .ring;
        session.initialized = true;
        session.cursor_pos = start.start_pos;
        session.cursor_offset = 0;
    } else {
        session.source = .wal;
        session.initialized = false;
    }
    return sendNextResponderReply(frame, entry, request.host_id, session, false);
}

// ============================================================================
// Catch-up requester: per-log sessions, reassembly, selection, triggers
// ============================================================================

const catch_up_max_hosts: usize = 256;
const catch_up_words: usize = catch_up_max_hosts / 64;
const CatchUpBits = [catch_up_words]u64;

fn catchUpBitsEmpty() CatchUpBits {
    return .{ 0, 0, 0, 0 };
}

fn catchUpBit(bits: *const CatchUpBits, host: u8) bool {
    if (host >= catch_up_max_hosts) return false;
    const word = @as(usize, host) / 64;
    const shift: u6 = @intCast(@as(usize, host) % 64);
    return (bits[word] >> shift) & 1 != 0;
}

fn catchUpBitSet(bits: *CatchUpBits, host: u8) void {
    if (host >= catch_up_max_hosts) return;
    const word = @as(usize, host) / 64;
    const shift: u6 = @intCast(@as(usize, host) % 64);
    bits[word] |= @as(u64, 1) << shift;
}

/// The requester reassembly capacity: a complete record header and body left
/// incomplete by the previous chunk plus one whole maximum-size chunk.
const requester_buffer_cap: usize =
    cluster_transport.LOG_STREAM_BODY_MAX + cluster_transport.CHUNK_DATA_MAX + 64;

pub const CatchUpOutcome = enum {
    none,
    failed_chunk,
    delivery_failure,
    out_of_date,
    link_lost,
    isolation,
    protocol_error,
    timeout,
    no_candidate,
    unrepairable,
};

/// Space for one chunk-id token in a diagnostic. Kept here so no allocation
/// happens on the requester path.
const catch_up_diag_cap = cluster_transport.DIAG_CAP;

/// One active requester session for a log host. Runtime-only: never persisted,
/// snapshotted or sent on the wire. `seq_id` is the one stop-and-wait
/// sequence number in flight; `parser`/`buffer_len` carry the incremental
/// stream reassembly across arbitrary chunk boundaries.
pub const RequesterSession = struct {
    active: bool = false,
    peer: u8 = 0,
    seq_id: u32 = 0,
    awaiting_response: bool = false,
    request_send_pending: bool = false,
    commit_pending: bool = false,
    commit_seq: u32 = 0,
    commit_final: bool = false,
    blocked_local: bool = false,
    chunk_final: bool = false,
    parser: cluster_transport.LogStreamParser = .{},
    buffer_len: usize = 0,
    deadline_ns: u64 = 0,
};

/// The requester's snapshot transfer phase: `snapshot` receives the fixed
/// header and dump chunks, `log` receives the terminating empty final `.log`
/// chunk. Runtime-only and never persisted or snapshotted.
pub const SnapshotRequesterPhase = enum { snapshot, log };

/// One active snapshot transfer for a log host. It is independent of the
/// ordinary log reassembly buffer: the dump grows in an `ArrayList(u8)` on the
/// controller allocator and the log-phase buffer/parser is separate, so stale
/// log chunks cannot mix with the snapshot stream.
pub const SnapshotRequester = struct {
    active: bool = false,
    peer: u8 = 0,
    seq_id: u32 = 0,
    request_send_pending: bool = false,
    awaiting_response: bool = false,
    commit_pending: bool = false,
    commit_seq: u32 = 0,
    commit_final: bool = false,
    deadline_ns: u64 = 0,
    phase: SnapshotRequesterPhase = .snapshot,
    header: ?snapshot_transfer.Header = null,
    /// Dump bytes received so far, on the controller allocator.
    dump: std.ArrayList(u8) = .empty,
    /// Separate log-phase buffer/parser (the final `.log` chunk is empty).
    log_buffer: ?[]u8 = null,
    log_buffer_len: usize = 0,
    log_parser: cluster_transport.LogStreamParser = .{},
    /// Set once the terminating `.log` chunk was committed and durable
    /// adoption was started through the elephant; no chunk deadline applies
    /// while the elephant owns the job.
    adoption_started: bool = false,
};

/// Runtime-only requester state for one log host: at most one active session
/// and source peer, a reassembly buffer, counters for the current request,
/// the last applied cursor as `after_state_id`, and retry/rotation state.
pub const RequesterLog = struct {
    wanted: bool = false,
    session: RequesterSession = .{},
    snapshot: SnapshotRequester = .{},
    buffer: ?[]u8 = null,
    /// Set after a log epoch reset canceled an active request: the re-issued
    /// request must reject stale slices from before the reset that do not
    /// match the restored applied frontier. Cleared on completion.
    strict_after_reset: bool = false,
    /// Set when a successful snapshot install still leaves a known log gap:
    /// the resumed OP_DELIVER_LOG belongs to the same catch-up attempt, so the
    /// snapshot bytes and starting state stay accumulated in the existing
    /// lifecycle event counters. Runtime-only; no event field is added.
    resume_after_snapshot: bool = false,
    /// The frontier the next OP_DELIVER_LOG asks from. Normally equal to
    /// `from_state_id`, but after a snapshot install it advances to the
    /// installed applied frontier while the event starting state is kept.
    request_after_state_id: u128 = 0,

    /// Candidates already failed in the current rotation round.
    tried: CatchUpBits = .{ 0, 0, 0, 0 },
    /// Reachable candidates that answered `out_of_date` in this round.
    out_of_date: CatchUpBits = .{ 0, 0, 0, 0 },
    round_started: bool = false,
    round_cursor: u128 = 0,
    round_exhausted: bool = false,
    next_attempt_ns: u64 = 0,
    backoff_ns: u64 = cluster_transport.RETRY_MIN,

    from_state_id: u128 = 0,
    to_state_id: u128 = 0,
    records: u64 = 0,
    bytes: u64 = 0,
    last_peer: ?u8 = null,
    last_failure: CatchUpOutcome = .none,
    last_out_of_date_state_id: u128 = 0,
    all_out_of_date: bool = false,
    failure_emitted: bool = false,
    failure_emitted_source: ?u8 = null,
    failure_emitted_outcome: CatchUpOutcome = .none,
    failure_emitted_cursor: u128 = 0,
    failure_events: u32 = 0,
    completed: bool = false,

    diag_buf: [catch_up_diag_cap]u8 = undefined,
    diag_len: usize = 0,

    pub fn diag(self: *const RequesterLog) []const u8 {
        return self.diag_buf[0..self.diag_len];
    }

    fn setDiag(self: *RequesterLog, text: []const u8) void {
        const n = @min(text.len, self.diag_buf.len);
        @memcpy(self.diag_buf[0..n], text[0..n]);
        self.diag_len = n;
    }
};

pub const RequesterState = struct {
    logs: []RequesterLog,
};

fn freeSnapshotRequesterBuffers(frame: *Frame, snap: *SnapshotRequester) void {
    snap.dump.deinit(frame.ctrl.allocator);
    snap.dump = .empty;
    if (snap.log_buffer) |buf| frame.ctrl.allocator.free(buf);
    snap.log_buffer = null;
    snap.log_buffer_len = 0;
    snap.log_parser = .{};
}

fn clearSnapshotTransfer(frame: *Frame, rq: *RequesterLog) void {
    freeSnapshotRequesterBuffers(frame, &rq.snapshot);
    rq.snapshot = .{};
}

/// Shutdown cancellation for snapshot transfers on both sides: every active
/// requester transfer is dropped with its dump/log buffers (and a settled
/// adoption job released), and every responder snapshot session closes its
/// pinned descriptor and frees its pinned WAL path. In-flight adoption jobs
/// are left for the elephant reply/soft drain or process exit.
pub fn cancelActiveSnapshotTransfers(frame: *Frame) void {
    if (frame.requester) |req_state| {
        for (req_state.logs, 0..) |*rq, idx| {
            if (!rq.snapshot.active) continue;
            const had_adoption = rq.snapshot.adoption_started;
            clearSnapshotTransfer(frame, rq);
            if (had_adoption) releaseSettledSnapshotAdoption(frame, @intCast(idx));
            rq.session = .{};
            rq.completed = false;
        }
    }
    const table = linkTable(frame) orelse return;
    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (responderSnapshotSessions(frame, entry, false)) |snapshots| {
            for (snapshots) |*session| {
                cleanupSnapshotSession(frame.ctrl.allocator, session);
            }
        }
    }
}

fn deinitCatchUpRequester(frame: *Frame) void {
    const req_state = frame.requester orelse return;
    for (req_state.logs) |*log| {
        if (log.buffer) |buf| frame.ctrl.allocator.free(buf);
        freeSnapshotRequesterBuffers(frame, &log.snapshot);
    }
    frame.ctrl.allocator.free(req_state.logs);
    frame.ctrl.allocator.destroy(req_state);
    frame.requester = null;
}

fn ensureRequesterState(frame: *Frame) ?*RequesterState {
    if (frame.requester) |existing| return existing;
    const logic = frame.logic orelse return null;
    if (logic.logs.len == 0 or logic.logs.len > catch_up_max_hosts) return null;
    const req_state = frame.ctrl.allocator.create(RequesterState) catch return null;
    const logs = frame.ctrl.allocator.alloc(RequesterLog, logic.logs.len) catch {
        frame.ctrl.allocator.destroy(req_state);
        return null;
    };
    for (logs) |*log| log.* = .{};
    req_state.* = .{ .logs = logs };
    frame.requester = req_state;
    return req_state;
}

fn requesterLogFor(frame: *Frame, log_host: u8, create: bool) ?*RequesterLog {
    if (frame.logic) |logic| {
        if (log_host >= logic.logs.len) return null;
    } else return null;
    const maybe_state = if (create) ensureRequesterState(frame) else frame.requester;
    const req_state = maybe_state orelse return null;
    if (log_host >= req_state.logs.len) return null;
    return &req_state.logs[log_host];
}

fn catchUpTimeoutNs(frame: *Frame) u64 {
    const cluster = frame.ctrl.cfg.cluster orelse return cluster_transport.RETRY_MAX;
    return @intCast(@max(cluster.handshake_timeout.value(), 0));
}

/// Queues one log for catch-up without starting a request. The wheel tick or
/// a link-up trigger sends it once an eligible source is available.
pub fn queueCatchUpLog(frame: *Frame, log_host: u8) void {
    const log = requesterLogFor(frame, log_host, true) orelse return;
    if (log.session.active) {
        log.wanted = true;
        return;
    }
    log.wanted = true;
    log.next_attempt_ns = 0;
    log.round_exhausted = false;
    log.tried = catchUpBitsEmpty();
    log.out_of_date = catchUpBitsEmpty();
    log.all_out_of_date = false;
}

/// Every peer link entering `.up` queues requests for all replicated logs.
/// The request frames are submitted from the wheel tick (or the next explicit
/// requester pass), so the link-up completion itself stays stream-clean.
pub fn catchUpOnLinkUp(frame: *Frame, peer: u8) void {
    _ = peer;
    const logic = frame.logic orelse return;
    const req_state = ensureRequesterState(frame) orelse return;
    for (req_state.logs, 0..) |*log, idx| {
        if (idx >= logic.logs.len) break;
        log.wanted = true;
        if (!log.session.active) {
            log.next_attempt_ns = 0;
            log.backoff_ns = cluster_transport.RETRY_MIN;
            log.round_exhausted = false;
            log.tried = catchUpBitsEmpty();
            log.out_of_date = catchUpBitsEmpty();
            log.all_out_of_date = false;
            clearFailureDedup(log);
        }
    }
}

/// Post-recovery trigger: a log whose applied frontier is behind its
/// recovered/observed frontier is queued for catch-up.
pub fn queueCatchUpAfterRecovery(frame: *Frame) void {
    const logic = frame.logic orelse return;
    for (logic.logs, 0..) |*log, idx| {
        const frontier = @max(log.known_high, if (log.status.tail > 0) log.status.tail - 1 else 0);
        if (log.applied_head < frontier) queueCatchUpLog(frame, @intCast(idx));
    }
}

fn catchUpRequesterEligible(frame: *Frame, host: u8) bool {
    const entry = linkEntry(frame, host) orelse return false;
    return catchUpPeerEligible(frame, entry);
}

fn anyRequesterCandidate(frame: *Frame) bool {
    const logic = frame.logic orelse return false;
    const own = ownHost(frame);
    var host: usize = 0;
    while (host < logic.logs.len) : (host += 1) {
        const h: u8 = @intCast(host);
        if (h == own) continue;
        if (catchUpRequesterEligible(frame, h)) return true;
    }
    return false;
}

/// The next eligible source peer in selection order: the log author first
/// when eligible, then every other eligible host in ascending host_id order,
/// excluding self and already-tried candidates.
fn nextRequesterCandidate(frame: *Frame, log_host: u8, tried: *const CatchUpBits) ?u8 {
    const logic = frame.logic orelse return null;
    const own = ownHost(frame);
    const author = log_host;
    if (author != own and author < logic.logs.len and
        !catchUpBit(tried, author) and catchUpRequesterEligible(frame, author))
    {
        return author;
    }
    var host: usize = 0;
    while (host < logic.logs.len) : (host += 1) {
        const h: u8 = @intCast(host);
        if (h == own or h == author) continue;
        if (catchUpBit(tried, h)) continue;
        if (catchUpRequesterEligible(frame, h)) return h;
    }
    return null;
}

fn allReachableOutOfDate(frame: *Frame, rq: *const RequesterLog) bool {
    const logic = frame.logic orelse return false;
    const own = ownHost(frame);
    var any = false;
    var host: usize = 0;
    while (host < logic.logs.len) : (host += 1) {
        const h: u8 = @intCast(host);
        if (h == own) continue;
        if (!catchUpRequesterEligible(frame, h)) continue;
        any = true;
        if (!catchUpBit(&rq.out_of_date, h)) return false;
    }
    return any;
}

/// The local frontier a snapshot trigger compares against: the diagonal
/// applied component, falling back to the pair's pair-state when applied is
/// empty or zero.
fn localSnapshotFrontier(frame: *Frame, log_host: u8) u128 {
    const applied = appliedSliceOf(frame, log_host);
    if (applied != 0) return applied;
    if (frame.logic) |logic| {
        if (log_host < logic.states.len) return logic.states[log_host].state;
    }
    if (log_host < frame.data_sets.len) return frame.data_sets[log_host].state;
    return 0;
}

/// Releases an adoption job that is no longer running on an elephant and can
/// be discarded without corrupting its committed state (queued never posted,
/// switched already complete, or failed before commit). In-flight jobs stay
/// for their elephant reply and later pump pass.
fn releaseSettledSnapshotAdoption(frame: *Frame, host_idx: u8) void {
    const slot = frame.ctrl.snapshotAdoptionSlot(host_idx, frame.index_idx);
    const job = slot.* orelse return;
    switch (job.phase) {
        // A post-commit retry is queued again after the elephant failure reply:
        // its registry commit already landed, so the job must stay to finish
        // step 5 and hold the gate. Only a never-posted job is disposable.
        .queued => if (!job.committed) {
            slot.* = null;
            frame.ctrl.releaseSnapshotAdoptionJob(job);
        },
        .switched, .failed => {
            slot.* = null;
            frame.ctrl.releaseSnapshotAdoptionJob(job);
        },
        .elephant, .switch_pending => {},
    }
}

/// Whether a requester snapshot transfer is still waiting for this pair's
/// adoption result (and therefore must be allowed to consume `.switched` or
/// `.failed` itself).
fn snapshotAdoptionNeededByRequester(frame: *Frame, host_idx: u8) bool {
    const req_state = frame.requester orelse return false;
    if (host_idx >= req_state.logs.len) return false;
    const snap = &req_state.logs[host_idx].snapshot;
    return snap.active and snap.adoption_started;
}

/// Releases settled adoption jobs that no requester transfer owns any more.
/// Cancellation (link loss, epoch reset, shutdown) can leave an in-flight job
/// whose elephant result later settles as `.switched` or `.failed`; without
/// this reaper its dump copy, paths and adoption slot would linger until a
/// later snapshot request or controller teardown.
pub fn reapSettledSnapshotAdoptions(frame: *Frame) void {
    const hosts = frame.ctrl.cfg.wal.hosts();
    var host_idx: u32 = 0;
    while (host_idx < hosts) : (host_idx += 1) {
        const host: u8 = @intCast(host_idx);
        const slot = frame.ctrl.snapshotAdoptionSlot(host, frame.index_idx);
        const job = slot.* orelse continue;
        switch (job.phase) {
            .switched, .failed => {
                if (snapshotAdoptionNeededByRequester(frame, host)) continue;
                slot.* = null;
                frame.ctrl.releaseSnapshotAdoptionJob(job);
            },
            .queued, .elephant, .switch_pending => {},
        }
    }
}

fn snapshotSendError(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    op_name: []const u8,
    err: anyerror,
    now_ns: u64,
) void {
    if (consensus_driver.isTransientWalError(err) or err == error.Backpressure) return;
    frame.logger.logger.warn("snapshot requester frame could not be sent", .{
        .ring_idx = frame.ring_idx,
        .log_host_id = log_host,
        .op = op_name,
        .err = @errorName(err),
    });
    failSnapshotRequester(frame, log_host, rq, .delivery_failure, @errorName(err), now_ns);
}

fn failSnapshotRequester(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    outcome: CatchUpOutcome,
    diag: []const u8,
    now_ns: u64,
) void {
    const source: ?u8 = if (rq.snapshot.active) rq.snapshot.peer else null;
    const had_adoption = rq.snapshot.active and rq.snapshot.adoption_started;
    clearSnapshotTransfer(frame, rq);
    if (had_adoption) releaseSettledSnapshotAdoption(frame, log_host);
    rq.session = .{};

    const applied = appliedSliceOf(frame, log_host);
    if (!rq.round_started or rq.round_cursor != applied) {
        rq.round_started = true;
        rq.round_cursor = applied;
        resetRequesterRound(rq);
        if (rq.failure_emitted_cursor != applied) clearFailureDedup(rq);
    }
    if (source) |peer| {
        catchUpBitSet(&rq.tried, peer);
        if (outcome == .out_of_date) catchUpBitSet(&rq.out_of_date, peer);
    }
    rq.last_failure = outcome;
    if (diag.len != 0) rq.setDiag(diag);
    if (outcome != .out_of_date) rq.all_out_of_date = false;
    rq.wanted = true;
    rq.completed = false;

    if (outcome == .out_of_date) {
        if (allReachableOutOfDate(frame, rq)) {
            rq.all_out_of_date = true;
            emitCatchUpOutOfDateFailure(frame, log_host, rq);
        }
    } else {
        const reason = if (diag.len != 0) diag else catchUpFailureOutcomeName(outcome);
        emitCatchUpFailure(frame, log_host, rq, outcome, source, reason);
    }
    advanceRequester(frame, log_host, rq, now_ns);
}

fn trySendSnapshotRequesterRequest(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    now_ns: u64,
) void {
    const snap = &rq.snapshot;
    if (!snap.active or !snap.request_send_pending) return;
    const entry = linkEntry(frame, snap.peer) orelse {
        failSnapshotRequester(frame, log_host, rq, .link_lost, "source link missing", now_ns);
        return;
    };
    if (!catchUpPeerEligible(frame, entry)) {
        const outcome: CatchUpOutcome = if (catchUpHostIsolated(frame, snap.peer)) .isolation else .link_lost;
        clearResponderLinkState(entry);
        failSnapshotRequester(frame, log_host, rq, outcome, "source link ineligible", now_ns);
        return;
    }
    var payload: [32]u8 = undefined;
    const len = cluster_transport.encodeDeliverSnapshot(&payload, .{
        .host_id = log_host,
    }) catch |err| {
        failSnapshotRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
        return;
    };
    sendFrame(frame, entry, cluster_transport.OP_DELIVER_SNAPSHOT, payload[0..len], null) catch |err| {
        if (err == error.Backpressure or err == error.RingFull or err == error.NoFreeSlots) return;
        snapshotSendError(frame, log_host, rq, "snapshot_request", err, now_ns);
        return;
    };
    snap.request_send_pending = false;
    snap.awaiting_response = true;
    snap.deadline_ns = now_ns +% catchUpTimeoutNs(frame);
}

fn beginSnapshotAdoption(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    now_ns: u64,
) void {
    const snap = &rq.snapshot;
    const header = snap.header orelse {
        failSnapshotRequester(frame, log_host, rq, .protocol_error, "missing_header", now_ns);
        return;
    };
    snapshot_transfer.validateCompleteLength(header, snap.dump.items.len) catch {
        failSnapshotRequester(frame, log_host, rq, .protocol_error, "LengthMismatch", now_ns);
        return;
    };
    const result = frame.snap.startAdoption(frame.host(), log_host, header, snap.dump.items);
    switch (result) {
        .started => {
            snap.adoption_started = true;
            snap.request_send_pending = false;
            snap.commit_pending = false;
            snap.awaiting_response = false;
            snap.deadline_ns = 0;
        },
        .deferred_busy => failSnapshotRequester(frame, log_host, rq, .delivery_failure, "snapshot_procedure_busy", now_ns),
        .deferred_active => failSnapshotRequester(frame, log_host, rq, .delivery_failure, "adoption_active", now_ns),
        .deferred_no_slot => failSnapshotRequester(frame, log_host, rq, .delivery_failure, "no_snapshot_slot", now_ns),
        .stale => failSnapshotRequester(frame, log_host, rq, .delivery_failure, "stale", now_ns),
        .invalid_header => failSnapshotRequester(frame, log_host, rq, .protocol_error, "invalid_header", now_ns),
        .corrupt_dump => failSnapshotRequester(frame, log_host, rq, .protocol_error, "corrupt_dump", now_ns),
        .unsupported_version => failSnapshotRequester(frame, log_host, rq, .protocol_error, "unsupported_version", now_ns),
        .out_of_memory => failSnapshotRequester(frame, log_host, rq, .delivery_failure, "OutOfMemory", now_ns),
        .setup_failed => failSnapshotRequester(frame, log_host, rq, .delivery_failure, "adoption_setup_failed", now_ns),
    }
}

fn trySendSnapshotRequesterCommit(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    now_ns: u64,
) void {
    const snap = &rq.snapshot;
    if (!snap.active or !snap.commit_pending) return;
    const entry = linkEntry(frame, snap.peer) orelse {
        failSnapshotRequester(frame, log_host, rq, .link_lost, "source link missing", now_ns);
        return;
    };
    if (!catchUpPeerEligible(frame, entry)) {
        const outcome: CatchUpOutcome = if (catchUpHostIsolated(frame, snap.peer)) .isolation else .link_lost;
        clearResponderLinkState(entry);
        failSnapshotRequester(frame, log_host, rq, outcome, "source link ineligible", now_ns);
        return;
    }
    var payload: [32]u8 = undefined;
    const len = cluster_transport.encodeDeliverSnapshotCommit(&payload, .{
        .host_id = log_host,
        .seq_id = snap.commit_seq,
    }) catch |err| {
        failSnapshotRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
        return;
    };
    sendFrame(frame, entry, cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, payload[0..len], null) catch |err| {
        if (err == error.Backpressure or err == error.RingFull or err == error.NoFreeSlots) return;
        snapshotSendError(frame, log_host, rq, "snapshot_commit", err, now_ns);
        return;
    };
    const was_final = snap.commit_final;
    snap.commit_pending = false;
    snap.commit_final = false;
    emitCatchUpProgress(frame, log_host, rq, snap.peer);
    clearFailureDedup(rq);
    rq.backoff_ns = cluster_transport.RETRY_MIN;
    if (was_final) {
        snap.awaiting_response = false;
        beginSnapshotAdoption(frame, log_host, rq, now_ns);
        return;
    }
    snap.seq_id = snap.commit_seq +% 1;
    snap.awaiting_response = true;
    snap.deadline_ns = now_ns +% catchUpTimeoutNs(frame);
}

fn progressSnapshotAdoption(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    now_ns: u64,
) void {
    const snap = &rq.snapshot;
    const job = frame.ctrl.snapshotAdoptionFor(log_host, frame.index_idx) orelse {
        failSnapshotRequester(frame, log_host, rq, .delivery_failure, "adoption_missing", now_ns);
        return;
    };
    switch (job.phase) {
        .queued, .elephant, .switch_pending => return,
        .failed => {
            const reason = if (job.failure) |failure| @tagName(failure) else "adoption_failed";
            failSnapshotRequester(frame, log_host, rq, .delivery_failure, reason, now_ns);
            return;
        },
        .switched => {
            const header = snap.header orelse {
                failSnapshotRequester(frame, log_host, rq, .protocol_error, "missing_header", now_ns);
                return;
            };
            const result = installAdoptedSnapshotFromJob(frame, log_host, header, job);
            switch (result) {
                .installed, .adoption_pending => return,
                .own_state_busy => {
                    // Phase 5 already set the diagnostic, restored ordinary
                    // catch-up and applied requester backoff. Release the
                    // completed job and keep that backoff, only marking the
                    // peer for ordinary rotation.
                    const peer = snap.peer;
                    clearSnapshotTransfer(frame, rq);
                    releaseSettledSnapshotAdoption(frame, log_host);
                    catchUpBitSet(&rq.tried, peer);
                    rq.last_failure = .delivery_failure;
                    rq.setDiag("own_state_busy");
                    emitCatchUpFailure(frame, log_host, rq, .delivery_failure, peer, "own_state_busy");
                    return;
                },
                else => {
                    const outcome: CatchUpOutcome = switch (result) {
                        .corrupt_dump, .unsupported_version, .header_mismatch, .invalid_target => .protocol_error,
                        else => .delivery_failure,
                    };
                    failSnapshotRequester(frame, log_host, rq, outcome, result.diag(), now_ns);
                    return;
                },
            }
        },
    }
}

fn snapshotTickHost(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    now_ns: u64,
) void {
    const snap = &rq.snapshot;
    if (!snap.active) return;
    const peer = snap.peer;
    if (!catchUpRequesterEligible(frame, peer)) {
        const outcome: CatchUpOutcome = if (catchUpHostIsolated(frame, peer)) .isolation else .link_lost;
        failSnapshotRequester(frame, log_host, rq, outcome, "source link unavailable", now_ns);
        return;
    }
    if (!snap.adoption_started and snap.deadline_ns != 0 and now_ns >= snap.deadline_ns) {
        failSnapshotRequester(frame, log_host, rq, .timeout, "snapshot wait expired", now_ns);
        return;
    }
    if (snap.request_send_pending) {
        trySendSnapshotRequesterRequest(frame, log_host, rq, now_ns);
        return;
    }
    if (snap.commit_pending) {
        trySendSnapshotRequesterCommit(frame, log_host, rq, now_ns);
        return;
    }
    if (snap.adoption_started) {
        progressSnapshotAdoption(frame, log_host, rq, now_ns);
    }
}

fn startSnapshotRequester(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    peer: u8,
    now_ns: u64,
) void {
    if (frame.snapshot_transfers_closed) {
        failRequester(frame, log_host, rq, .out_of_date, "out_of_date", now_ns);
        return;
    }
    if (rq.snapshot.active) {
        if (rq.snapshot.adoption_started) releaseSettledSnapshotAdoption(frame, log_host);
        clearSnapshotTransfer(frame, rq);
    }
    const log_buffer = frame.ctrl.allocator.alloc(u8, requester_buffer_cap) catch |err| {
        frame.logger.logger.err("snapshot log buffer allocation failed", .{
            .ring_idx = frame.ring_idx,
            .log_host_id = log_host,
            .err = @errorName(err),
        });
        failRequester(frame, log_host, rq, .delivery_failure, "OutOfMemory", now_ns);
        return;
    };
    // Switching from the ordinary log session to the snapshot phase replaces
    // any active log request; snapshot bytes use their own dump buffer.
    rq.session = .{};
    rq.snapshot = .{
        .active = true,
        .peer = peer,
        .seq_id = 0,
        .request_send_pending = true,
        .deadline_ns = now_ns +% catchUpTimeoutNs(frame),
        .phase = .snapshot,
        .log_buffer = log_buffer,
    };
    rq.wanted = true;
    rq.completed = false;
    rq.next_attempt_ns = 0;
    trySendSnapshotRequesterRequest(frame, log_host, rq, now_ns);
}

/// The structured failure outcome name. Source isolation is a lost source
/// from the requester lifecycle contract's perspective.
fn catchUpFailureOutcomeName(outcome: CatchUpOutcome) []const u8 {
    return switch (outcome) {
        .out_of_date => "out_of_date",
        .delivery_failure, .failed_chunk, .none => "delivery_failure",
        .timeout => "timeout",
        .link_lost, .isolation => "link_lost",
        .protocol_error => "protocol_error",
        .no_candidate => "no_candidate",
        .unrepairable => "unrepairable",
    };
}

fn optionalByteEql(a: ?u8, b: ?u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.? == b.?;
}

fn clearFailureDedup(rq: *RequesterLog) void {
    rq.failure_emitted = false;
    rq.failure_emitted_source = null;
    rq.failure_emitted_outcome = .none;
    rq.failure_emitted_cursor = 0;
}

fn emitCatchUpStarted(frame: *Frame, log_host: u8, rq: *const RequesterLog, peer: u8) void {
    if (frame.logic) |logic| {
        if (logic.lifecycle) |emitter| {
            emitter.catchUpStarted(log_host, peer, rq.from_state_id, rq.to_state_id);
        }
    }
}

fn emitCatchUpProgress(frame: *Frame, log_host: u8, rq: *const RequesterLog, peer: u8) void {
    if (frame.logic) |logic| {
        if (logic.lifecycle) |emitter| {
            emitter.catchUpProgress(
                log_host,
                peer,
                rq.records,
                rq.bytes,
                rq.from_state_id,
                rq.to_state_id,
            );
        }
    }
}

fn emitCatchUpCompleted(frame: *Frame, log_host: u8, rq: *const RequesterLog, outcome: []const u8) void {
    if (frame.logic) |logic| {
        if (logic.lifecycle) |emitter| {
            emitter.catchUpCompleted(
                log_host,
                outcome,
                rq.records,
                rq.bytes,
                rq.from_state_id,
                rq.to_state_id,
            );
        }
    }
}

fn emitCatchUpFailure(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    outcome: CatchUpOutcome,
    peer: ?u8,
    reason: []const u8,
) void {
    const cursor = appliedSliceOf(frame, log_host);
    const outcome_name = catchUpFailureOutcomeName(outcome);
    if (rq.failure_emitted and
        rq.failure_emitted_cursor == cursor and
        optionalByteEql(rq.failure_emitted_source, peer) and
        std.mem.eql(u8, catchUpFailureOutcomeName(rq.failure_emitted_outcome), outcome_name))
    {
        return;
    }
    rq.failure_emitted = true;
    rq.failure_emitted_source = peer;
    rq.failure_emitted_outcome = outcome;
    rq.failure_emitted_cursor = cursor;
    rq.failure_events += 1;

    const text = if (reason.len != 0) reason else outcome_name;
    if (frame.logic) |logic| {
        if (logic.lifecycle) |emitter| {
            emitter.catchUpFailed(log_host, peer, outcome_name, text);
        }
    }
}

fn emitCatchUpOutOfDateFailure(frame: *Frame, log_host: u8, rq: *RequesterLog) void {
    var reason_buf: [96]u8 = undefined;
    const reason = std.fmt.bufPrint(
        &reason_buf,
        "all reachable peers out_of_date state_id={d}",
        .{rq.last_out_of_date_state_id},
    ) catch "out_of_date";
    emitCatchUpFailure(frame, log_host, rq, .out_of_date, null, reason);
}

fn emitCatchUpUnrepairableFailure(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    outcome: CatchUpOutcome,
) void {
    const unrepairable = outcome == .unrepairable;
    emitCatchUpFailure(
        frame,
        log_host,
        rq,
        outcome,
        null,
        if (unrepairable) "known gap unrepairable: all peers silent or isolated" else "no eligible peer",
    );
}

fn resetRequesterRound(rq: *RequesterLog) void {
    rq.tried = catchUpBitsEmpty();
    rq.out_of_date = catchUpBitsEmpty();
    rq.round_exhausted = false;
    rq.all_out_of_date = false;
}

fn catchUpGapRemains(frame: *Frame, log_host: u8) bool {
    const logic = frame.logic orelse return false;
    if (log_host >= logic.logs.len) return false;
    const log = &logic.logs[log_host];
    const frontier = @max(log.known_high, if (log.status.tail > 0) log.status.tail - 1 else 0);
    return log.applied_head < frontier;
}

fn completeRequester(frame: *Frame, log_host: u8, rq: *RequesterLog, now_ns: u64) void {
    if (catchUpGapRemains(frame, log_host)) {
        // The response stream ended but a seen position is still unapplied:
        // do not claim convergence yet; retry from the applied frontier on a
        // later wheel pass.
        rq.session = .{};
        rq.wanted = true;
        rq.completed = false;
        rq.round_started = false;
        rq.round_exhausted = false;
        rq.tried = catchUpBitsEmpty();
        rq.out_of_date = catchUpBitsEmpty();
        rq.all_out_of_date = false;
        rq.next_attempt_ns = now_ns +% rq.backoff_ns;
        rq.backoff_ns = nextBackoff(rq.backoff_ns);
        rq.strict_after_reset = false;
        return;
    }
    const outcome = if (rq.records == 0 and rq.bytes == 0) "already_caught_up" else "caught_up";
    emitCatchUpCompleted(frame, log_host, rq, outcome);
    rq.session = .{};
    rq.wanted = false;
    rq.completed = true;
    rq.round_started = false;
    rq.round_exhausted = false;
    rq.tried = catchUpBitsEmpty();
    rq.out_of_date = catchUpBitsEmpty();
    rq.backoff_ns = cluster_transport.RETRY_MIN;
    rq.next_attempt_ns = 0;
    rq.all_out_of_date = false;
    clearFailureDedup(rq);
    rq.failure_emitted_cursor = rq.to_state_id;
    rq.strict_after_reset = false;
    rq.resume_after_snapshot = false;
}

/// Clears one log host's responder sessions on every link without touching
/// other log hosts multiplexed over the same link.
fn clearResponderLinkState(entry: *cluster_transport.LinkEntry) void {
    if (entry.runtime_state != null) entry.clearRuntimeState();
}

fn clearResponderLogSessions(frame: *Frame, log_host: u8) void {
    const table = linkTable(frame) orelse return;
    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (responderSessions(frame, entry, false)) |sessions| {
            if (log_host < sessions.len) sessions[log_host] = .{};
        }
        if (responderSnapshotSessions(frame, entry, false)) |snapshots| {
            if (log_host < snapshots.len) {
                cleanupSnapshotSession(frame.ctrl.allocator, &snapshots[log_host]);
            }
        }
    }
}

/// Cancels one requester session and discards its reassembly buffer after a
/// log epoch reset. A re-issued request starts from the restored applied
/// frontier and rejects stale pre-reset slices.
fn resetRequesterLogRuntime(frame: *Frame, log_host: u8, rq: *RequesterLog) void {
    const snapshot_was_active = rq.snapshot.active;
    const snapshot_adoption = snapshot_was_active and rq.snapshot.adoption_started;
    const was_active = rq.session.active or
        rq.session.buffer_len != 0 or
        rq.session.parser.last_slice != null or
        snapshot_was_active or
        rq.snapshot.dump.items.len != 0;
    clearSnapshotTransfer(frame, rq);
    if (snapshot_adoption) releaseSettledSnapshotAdoption(frame, log_host);
    rq.session = .{};
    rq.round_started = false;
    rq.round_exhausted = false;
    rq.tried = catchUpBitsEmpty();
    rq.out_of_date = catchUpBitsEmpty();
    rq.all_out_of_date = false;
    rq.next_attempt_ns = 0;
    rq.backoff_ns = cluster_transport.RETRY_MIN;
    rq.strict_after_reset = true;
    if (rq.wanted or was_active) {
        rq.wanted = true;
        rq.completed = false;
    }
    clearFailureDedup(rq);
    rq.failure_emitted_cursor = appliedSliceOf(frame, log_host);
}

/// Reconciles catch-up runtime state with driver log epoch resets. Runs
/// before accepting catch-up frames, on wheel passes, after apply/finish and
/// at startup, so `resetLogForEpoch` cancels requester and responder sessions
/// for the reset log without persisting anything.
fn syncCatchUpLogResets(frame: *Frame) void {
    const logic = frame.logic orelse return;
    var idx: usize = 0;
    while (idx < logic.logs.len and idx < frame.catch_up_reset_gen.len) : (idx += 1) {
        const gen = logic.logResetGeneration(@intCast(idx));
        if (frame.catch_up_reset_gen[idx] == gen) continue;
        frame.catch_up_reset_gen[idx] = gen;
        if (frame.requester) |req_state| {
            if (idx < req_state.logs.len) {
                resetRequesterLogRuntime(frame, @intCast(idx), &req_state.logs[idx]);
            }
        }
        clearResponderLogSessions(frame, @intCast(idx));
    }
}

/// Process-restart reset: cancels every catch-up requester and responder
/// session while keeping the lazily allocated requester table/buffers.
fn resetAllCatchUpRuntime(frame: *Frame) void {
    if (frame.requester) |req_state| {
        for (req_state.logs) |*rq| {
            const buf = rq.buffer;
            freeSnapshotRequesterBuffers(frame, &rq.snapshot);
            rq.* = .{};
            rq.buffer = buf;
        }
    }
    const table = linkTable(frame) orelse return;
    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (entry.runtime_state != null) entry.clearRuntimeState();
    }
}

/// Cancels active requests whose source is `peer` and clears responder
/// sessions on that link when it is no longer eligible (dead, silent, or
/// isolated). The requester rotates immediately when another eligible peer
/// exists.
fn catchUpCancelPeer(
    frame: *Frame,
    peer: u8,
    outcome: CatchUpOutcome,
    diag: []const u8,
    now_ns: u64,
) void {
    const logic = frame.logic orelse return;
    if (frame.requester) |req_state| {
        var idx: usize = 0;
        while (idx < req_state.logs.len and idx < logic.logs.len) : (idx += 1) {
            const rq = &req_state.logs[idx];
            if (rq.snapshot.active and rq.snapshot.peer == peer) {
                failSnapshotRequester(frame, @intCast(idx), rq, outcome, diag, now_ns);
                continue;
            }
            if (!rq.session.active or rq.session.peer != peer) continue;
            failRequester(frame, @intCast(idx), rq, outcome, diag, now_ns);
        }
    }
    if (linkEntry(frame, peer)) |entry| {
        if (!catchUpPeerEligible(frame, entry) and entry.runtime_state != null) {
            entry.clearRuntimeState();
        }
    }
}

/// Rechecks every active source link (up, non-silent, not isolated) and clears
/// responder sessions on links whose host became isolated. Called after
/// apply/finish so an applied isolation cancels its catch-up session at once.
fn catchUpCancelIneligibleSources(frame: *Frame, now_ns: u64) void {
    const logic = frame.logic orelse return;
    if (frame.requester) |req_state| {
        var idx: usize = 0;
        while (idx < req_state.logs.len and idx < logic.logs.len) : (idx += 1) {
            const rq = &req_state.logs[idx];
            if (rq.snapshot.active) {
                const peer = rq.snapshot.peer;
                if (catchUpRequesterEligible(frame, peer)) continue;
                const outcome: CatchUpOutcome = if (catchUpHostIsolated(frame, peer)) .isolation else .link_lost;
                failSnapshotRequester(frame, @intCast(idx), rq, outcome, "source link unavailable", now_ns);
                continue;
            }
            if (!rq.session.active) continue;
            const peer = rq.session.peer;
            if (catchUpRequesterEligible(frame, peer)) continue;
            const outcome: CatchUpOutcome = if (catchUpHostIsolated(frame, peer)) .isolation else .link_lost;
            failRequester(frame, @intCast(idx), rq, outcome, "source link unavailable", now_ns);
        }
    }
    const table = linkTable(frame) orelse return;
    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (entry.host_idx == ownHost(frame)) continue;
        if (catchUpHostIsolated(frame, entry.host_idx) and entry.runtime_state != null) {
            entry.clearRuntimeState();
        }
    }
}

/// Drops a stale in-flight chunk whose slices do not match the current log.
/// No state is mutated and the next tick re-issues from the restored applied
/// frontier.
fn discardStaleRequesterChunk(rq: *RequesterLog) void {
    rq.session = .{};
    rq.wanted = true;
    rq.completed = false;
    rq.strict_after_reset = true;
    rq.round_started = false;
    rq.round_exhausted = false;
    rq.tried = catchUpBitsEmpty();
    rq.out_of_date = catchUpBitsEmpty();
    rq.all_out_of_date = false;
    rq.next_attempt_ns = 0;
    rq.backoff_ns = cluster_transport.RETRY_MIN;
}

fn failRequester(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    outcome: CatchUpOutcome,
    diag: []const u8,
    now_ns: u64,
) void {
    const source = if (rq.session.active) rq.session.peer else null;
    if (source) |peer| {
        catchUpBitSet(&rq.tried, peer);
        if (outcome == .out_of_date) catchUpBitSet(&rq.out_of_date, peer);
    }
    rq.last_failure = outcome;
    if (diag.len != 0) rq.setDiag(diag);
    if (outcome != .out_of_date) {
        rq.all_out_of_date = false;
    }
    // Cancel the active request. The applied frontier is re-read on the next
    // start, so any records applied before the failure are not re-fetched.
    rq.session = .{};
    rq.wanted = true;
    rq.completed = false;

    if (outcome == .out_of_date) {
        if (allReachableOutOfDate(frame, rq)) {
            rq.all_out_of_date = true;
            emitCatchUpOutOfDateFailure(frame, log_host, rq);
        }
    } else {
        const reason = if (diag.len != 0) diag else catchUpFailureOutcomeName(outcome);
        emitCatchUpFailure(frame, log_host, rq, outcome, source, reason);
    }
    advanceRequester(frame, log_host, rq, now_ns);
}

fn startRequesterSession(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    peer: u8,
    now_ns: u64,
) void {
    if (rq.buffer == null) {
        rq.buffer = frame.ctrl.allocator.alloc(u8, requester_buffer_cap) catch |err| {
            frame.logger.logger.err("catch-up reassembly buffer allocation failed", .{
                .ring_idx = frame.ring_idx,
                .log_host_id = log_host,
                .err = @errorName(err),
            });
            return;
        };
    }
    const applied = appliedSliceOf(frame, log_host);
    const resume_snapshot = rq.resume_after_snapshot;
    rq.resume_after_snapshot = false;
    if (rq.last_peer) |previous_peer| {
        if (previous_peer != peer and rq.failure_emitted and rq.failure_emitted_source != null) {
            clearFailureDedup(rq);
        }
    }
    rq.request_after_state_id = applied;
    if (!resume_snapshot) {
        rq.from_state_id = applied;
        rq.to_state_id = applied;
        rq.records = 0;
        rq.bytes = 0;
    } else if (applied > rq.to_state_id) {
        rq.to_state_id = applied;
    }
    rq.last_peer = peer;
    rq.completed = false;
    rq.next_attempt_ns = 0;
    rq.session = .{
        .active = true,
        .peer = peer,
        .seq_id = 0,
        .request_send_pending = true,
        .deadline_ns = now_ns +% catchUpTimeoutNs(frame),
    };
    if (!resume_snapshot) emitCatchUpStarted(frame, log_host, rq, peer);
    trySendRequesterRequest(frame, log_host, rq, now_ns);
}

fn sendRequesterFrameError(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    op_name: []const u8,
    err: anyerror,
    now_ns: u64,
) void {
    if (consensus_driver.isTransientWalError(err) or err == error.Backpressure) return;
    frame.logger.logger.warn("catch-up frame could not be sent", .{
        .ring_idx = frame.ring_idx,
        .log_host_id = log_host,
        .op = op_name,
        .err = @errorName(err),
    });
    failRequester(frame, log_host, rq, .delivery_failure, @errorName(err), now_ns);
}

fn trySendRequesterRequest(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    now_ns: u64,
) void {
    const session = &rq.session;
    if (!session.active) return;
    const entry = linkEntry(frame, session.peer) orelse {
        failRequester(frame, log_host, rq, .link_lost, "source link missing", now_ns);
        return;
    };
    if (!catchUpPeerEligible(frame, entry)) {
        const outcome: CatchUpOutcome = if (catchUpHostIsolated(frame, session.peer)) .isolation else .link_lost;
        clearResponderLinkState(entry);
        failRequester(frame, log_host, rq, outcome, "source link ineligible", now_ns);
        return;
    }
    var payload: [32]u8 = undefined;
    const len = cluster_transport.encodeDeliverLog(&payload, .{
        .host_id = log_host,
        .after_state_id = rq.request_after_state_id,
    }) catch |err| {
        failRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
        return;
    };
    sendFrame(frame, entry, cluster_transport.OP_DELIVER_LOG, payload[0..len], null) catch |err| {
        if (err == error.Backpressure or err == error.RingFull or err == error.NoFreeSlots) return;
        sendRequesterFrameError(frame, log_host, rq, "request", err, now_ns);
        return;
    };
    session.request_send_pending = false;
    session.awaiting_response = true;
    session.deadline_ns = now_ns +% catchUpTimeoutNs(frame);
}

fn trySendRequesterCommit(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    now_ns: u64,
) void {
    const session = &rq.session;
    if (!session.active or !session.commit_pending) return;
    const entry = linkEntry(frame, session.peer) orelse {
        failRequester(frame, log_host, rq, .link_lost, "source link missing", now_ns);
        return;
    };
    if (!catchUpPeerEligible(frame, entry)) {
        const outcome: CatchUpOutcome = if (catchUpHostIsolated(frame, session.peer)) .isolation else .link_lost;
        clearResponderLinkState(entry);
        failRequester(frame, log_host, rq, outcome, "source link ineligible", now_ns);
        return;
    }
    var payload: [16]u8 = undefined;
    const len = cluster_transport.encodeDeliverLogCommit(&payload, .{
        .host_id = log_host,
        .seq_id = session.commit_seq,
    }) catch |err| {
        failRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
        return;
    };
    sendFrame(frame, entry, cluster_transport.OP_DELIVER_LOG_COMMIT, payload[0..len], null) catch |err| {
        if (err == error.Backpressure or err == error.RingFull or err == error.NoFreeSlots) return;
        sendRequesterFrameError(frame, log_host, rq, "commit", err, now_ns);
        return;
    };
    session.commit_pending = false;
    session.blocked_local = false;
    emitCatchUpProgress(frame, log_host, rq, session.peer);
    clearFailureDedup(rq);
    if (session.commit_final) {
        completeRequester(frame, log_host, rq, now_ns);
        return;
    }
    session.seq_id = session.commit_seq +% 1;
    session.awaiting_response = true;
    session.deadline_ns = now_ns +% catchUpTimeoutNs(frame);
}

fn advanceRequester(frame: *Frame, log_host: u8, rq: *RequesterLog, now_ns: u64) void {
    const logic = frame.logic orelse return;
    if (rq.session.active) return;
    if (!rq.wanted) return;
    if (now_ns < rq.next_attempt_ns) return;

    const applied = appliedSliceOf(frame, log_host);
    if (!rq.round_started or rq.round_cursor != applied) {
        rq.round_started = true;
        rq.round_cursor = applied;
        resetRequesterRound(rq);
        if (rq.failure_emitted_cursor != applied) {
            clearFailureDedup(rq);
        }
    }
    if (rq.round_exhausted) resetRequesterRound(rq);

    const peer = nextRequesterCandidate(frame, log_host, &rq.tried) orelse {
        if (anyRequesterCandidate(frame)) {
            // Every currently eligible candidate has been tried in this
            // rotation round: wait on the bounded wheel backoff before
            // starting a new round.
            rq.round_exhausted = true;
            rq.next_attempt_ns = now_ns +% rq.backoff_ns;
            rq.backoff_ns = nextBackoff(rq.backoff_ns);
        } else {
            // No eligible source at all: a known gap is unrepairable until a
            // peer returns. Keep the hold-off and record one deduplicated
            // failure while bounded wheel retries continue.
            const log = &logic.logs[log_host];
            const outcome: CatchUpOutcome = if (log.known_high > log.applied_head)
                .unrepairable
            else
                .no_candidate;
            if (rq.last_failure != .out_of_date and
                rq.last_failure != .isolation and
                rq.last_failure != .link_lost)
            {
                rq.last_failure = outcome;
            }
            emitCatchUpUnrepairableFailure(frame, log_host, rq, outcome);
            rq.next_attempt_ns = now_ns +% rq.backoff_ns;
            rq.backoff_ns = nextBackoff(rq.backoff_ns);
        }
        return;
    };
    startRequesterSession(frame, log_host, rq, peer, now_ns);
}

fn processRequesterBuffer(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    now_ns: u64,
) DispatchResult {
    const logic = frame.logic orelse return .consumed;
    const session = &rq.session;
    // Phase 4 gate: while the pair's snapshot adoption is pending or
    // committed-but-not-switched, no tail record may be installed or
    // persisted. Keep the buffered bytes and retry when step 5 opens the gate.
    if (frame.ctrl.snapshotAdoptionActiveFor(log_host, frame.index_idx)) {
        session.blocked_local = true;
        session.deadline_ns = now_ns +% catchUpTimeoutNs(frame);
        return .consumed;
    }
    const buf = rq.buffer orelse {
        failRequester(frame, log_host, rq, .protocol_error, "missing_reassembly_buffer", now_ns);
        return .consumed;
    };

    // Validate every complete or partial header in the buffer before any
    // record is installed. A malformed length, unknown/non-terminal status,
    // oversized body, or out-of-order slice terminates the request without
    // mutating state. After an epoch reset a stale chunk whose slices do not
    // match the restored applied frontier is discarded and re-issued.
    var probe = session.parser;
    var scan: usize = 0;
    while (scan < session.buffer_len) {
        const header = cluster_transport.decodeLogStreamHeader(buf[scan..session.buffer_len]) catch |err| switch (err) {
            error.TruncatedStream => break,
            else => {
                failRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
                return .consumed;
            },
        };
        if (rq.strict_after_reset and header.slice <= appliedSliceOf(frame, log_host)) {
            discardStaleRequesterChunk(rq);
            return .consumed;
        }
        probe.checkSlice(header.slice) catch |err| {
            failRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
            return .consumed;
        };
        probe.last_slice = header.slice;
        const total = header.header_len + header.body_len;
        if (session.buffer_len - scan < total) break;
        scan += total;
    }
    // A final chunk ending in an incomplete header or body is a malformed
    // stream even when every earlier record was valid: reject before installing
    // any record so the request fails without mutating state.
    if (session.chunk_final and scan != session.buffer_len) {
        failRequester(frame, log_host, rq, .protocol_error, "TruncatedStream", now_ns);
        return .consumed;
    }

    while (session.buffer_len > 0) {
        const header = cluster_transport.decodeLogStreamHeader(buf[0..session.buffer_len]) catch |err| switch (err) {
            error.TruncatedStream => break,
            else => {
                failRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
                return .consumed;
            },
        };
        const total = header.header_len + header.body_len;
        if (session.buffer_len < total) break;
        session.parser.checkSlice(header.slice) catch |err| {
            failRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
            return .consumed;
        };

        const body = buf[header.header_len..total];
        const gen_before = logic.logResetGeneration(log_host);
        const installed = logic.installCatchUpRecord(
            log_host,
            header.slice,
            @backingInt(header.status),
            body,
        ) catch |err| {
            if (consensus_driver.isTransientWalError(err) or err == error.Backpressured) {
                // Placement is backpressured: keep the record bytes at the
                // front of the reassembly buffer and do not commit.
                session.blocked_local = true;
                session.deadline_ns = now_ns +% catchUpTimeoutNs(frame);
                return .consumed;
            }
            if (logic.walFatal() != null) {
                syncWalFault(frame);
                return .death;
            }
            failRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
            return .consumed;
        };

        // A duplicate record on the local author's own log needs no new
        // carrier: the record is already present and merely became applied,
        // while building a carrier here could emit a carrier for that carrier
        // forever when a replica catches its own log up from a mirror.
        if (!(installed.outcome == .duplicate and log_host == ownHost(frame))) {
            finishBatch(frame, log_host);
        }
        if (logic.walFatal() != null) {
            syncWalFault(frame);
            return .death;
        }
        // An applied capture_finish can reset this log's epoch mid-chunk:
        // discard the remaining pre-reset bytes and re-issue from the
        // restored applied frontier instead of installing stale slices.
        if (logic.logResetGeneration(log_host) != gen_before or !rq.session.active) {
            syncCatchUpLogResets(frame);
            return .consumed;
        }

        session.parser.last_slice = header.slice;
        const remaining = session.buffer_len - total;
        if (remaining > 0) std.mem.copyForwards(u8, buf[0..remaining], buf[total..session.buffer_len]);
        session.buffer_len = remaining;
        rq.records += 1;
        rq.bytes += total;
        if (header.slice > rq.to_state_id) rq.to_state_id = header.slice;
        rq.backoff_ns = cluster_transport.RETRY_MIN;

        const applied_now = appliedSliceOf(frame, log_host);
        if (applied_now != rq.round_cursor) {
            rq.round_cursor = applied_now;
            resetRequesterRound(rq);
            if (rq.failure_emitted_cursor != applied_now) {
                clearFailureDedup(rq);
            }
        }
    }

    // The chunk's bytes have been copied and every completed record installed
    // and applied (or the incomplete tail kept for the next chunk). Commit the
    // sequence number so the responder advances its send cursor.
    session.blocked_local = false;
    session.commit_pending = true;
    session.commit_seq = session.seq_id;
    session.commit_final = session.chunk_final;
    session.awaiting_response = false;
    session.deadline_ns = now_ns +% catchUpTimeoutNs(frame);
    trySendRequesterCommit(frame, log_host, rq, now_ns);
    return .consumed;
}

fn receiveRequesterChunk(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    seq_id: u32,
    data: []const u8,
    final: bool,
    now_ns: u64,
) DispatchResult {
    const session = &rq.session;
    if (seq_id != session.seq_id or !session.awaiting_response) return .consumed;
    const buf = rq.buffer orelse {
        failRequester(frame, log_host, rq, .protocol_error, "missing_reassembly_buffer", now_ns);
        return .consumed;
    };
    if (session.buffer_len + data.len > buf.len) {
        failRequester(frame, log_host, rq, .protocol_error, "BodyTooLong", now_ns);
        return .consumed;
    }
    @memcpy(buf[session.buffer_len..][0..data.len], data);
    session.buffer_len += data.len;
    session.chunk_final = final;
    session.blocked_local = false;
    return processRequesterBuffer(frame, log_host, rq, now_ns);
}

fn requesterResponseSeqMismatch(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    now_ns: u64,
) void {
    // A sequence mismatch resets the active request; the next tick re-issues
    // from the last applied cursor (the responder replaces its session on the
    // repeated request).
    _ = frame;
    _ = log_host;
    _ = now_ns;
    rq.session = .{};
    rq.wanted = true;
    rq.round_exhausted = false;
    rq.next_attempt_ns = 0;
}

fn catchUpTickHost(
    frame: *Frame,
    log_host: u8,
    rq: *RequesterLog,
    now_ns: u64,
) void {
    if (rq.snapshot.active) {
        snapshotTickHost(frame, log_host, rq, now_ns);
        return;
    }
    if (rq.session.active) {
        const peer = rq.session.peer;
        if (!catchUpRequesterEligible(frame, peer)) {
            const outcome: CatchUpOutcome = if (catchUpHostIsolated(frame, peer)) .isolation else .link_lost;
            failRequester(frame, log_host, rq, outcome, "source link unavailable", now_ns);
            return;
        }
        if (now_ns >= rq.session.deadline_ns) {
            failRequester(frame, log_host, rq, .timeout, "chunk wait expired", now_ns);
            return;
        }
        if (rq.session.request_send_pending) {
            trySendRequesterRequest(frame, log_host, rq, now_ns);
            return;
        }
        if (rq.session.commit_pending) {
            trySendRequesterCommit(frame, log_host, rq, now_ns);
            return;
        }
        if (rq.session.blocked_local) {
            _ = processRequesterBuffer(frame, log_host, rq, now_ns);
            return;
        }
        return;
    }
    advanceRequester(frame, log_host, rq, now_ns);
}

/// Drives requester retries, timeouts, peer rotation, and new requests with
/// the caller's clock. The production wheel passes `zigring.monotonicNs()`.
pub fn catchUpTickAt(frame: *Frame, now_ns: u64) void {
    const logic = frame.logic orelse return;
    syncCatchUpLogResets(frame);
    catchUpCancelIneligibleSources(frame, now_ns);
    const req_state = frame.requester orelse return;
    var idx: usize = 0;
    while (idx < req_state.logs.len and idx < logic.logs.len) : (idx += 1) {
        catchUpTickHost(frame, @intCast(idx), &req_state.logs[idx], now_ns);
    }
}

/// A decision referencing a slice absent from the local log queues that log.
fn triggerDecisionAbsence(frame: *Frame, host: u8, decision_state_id: u128) void {
    const logic = frame.logic orelse return;
    if (host >= logic.logs.len) return;
    const log = &logic.logs[host];
    if (log.positionOfSlice(decision_state_id) != null) return;
    if (state.sliceOf(decision_state_id) < log.status.head) return;
    queueCatchUpLog(frame, host);
}

/// An envelope referencing any locally absent position/slice queues its log.
fn triggerEnvelopeAbsence(
    frame: *Frame,
    host: u8,
    envelope: cluster_transport.EnvelopeView,
) void {
    const logic = frame.logic orelse return;
    if (host >= logic.logs.len) return;
    const log = &logic.logs[host];
    var i: usize = 0;
    while (i < envelope.no_of_decisions) : (i += 1) {
        const slice = envelope.start_state_idx + i;
        const pos = log.positionOfSlice(slice) orelse {
            if (state.sliceOf(slice) >= log.status.head) queueCatchUpLog(frame, host);
            continue;
        };
        _ = pos;
    }
}

/// `OP_DELIVER_SNAPSHOT_RESPONSE` is the requester side of one snapshot
/// transfer. Host, source peer, eligibility, phase, sequence and the
/// awaiting-response window are validated before any byte is buffered. The
/// fixed header comes first, then dump chunks up to `DUMP_CHUNK_MAX`, then the
/// terminating empty final `.log` chunk. Every accepted chunk is committed
/// with `OP_DELIVER_SNAPSHOT_COMMIT` before `seq_id` advances; the final chunk
/// starts durable adoption and install only after its commit is sent.
fn onDeliverSnapshotResponseFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    const view = cluster_transport.decodeFrame(bytes) catch return .death;
    syncCatchUpLogResets(frame);
    const response = cluster_transport.decodeDeliverSnapshotResponse(view.payload) catch |err| {
        frame.logger.logger.warn("deliver snapshot response malformed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        return .consumed;
    };

    const logic = frame.logic orelse return .consumed;
    const req_state = frame.requester orelse {
        frame.logger.logger.warn("unsolicited snapshot response ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = response.host_id,
            .seq_id = response.seq_id,
        });
        return .consumed;
    };
    if (response.host_id >= req_state.logs.len or response.host_id >= logic.logs.len) {
        frame.logger.logger.warn("unsolicited snapshot response ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = response.host_id,
            .seq_id = response.seq_id,
        });
        return .consumed;
    }
    const log_host = response.host_id;
    const rq = &req_state.logs[log_host];
    const now_ns = zigring.monotonicNs();

    if (!rq.snapshot.active) {
        frame.logger.logger.warn("unsolicited snapshot response ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = log_host,
            .seq_id = response.seq_id,
        });
        return .consumed;
    }
    if (rq.snapshot.peer != entry.host_idx) {
        frame.logger.logger.warn("snapshot response from non-source peer ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = log_host,
            .seq_id = response.seq_id,
        });
        return .consumed;
    }
    if (!catchUpPeerEligible(frame, entry)) {
        const outcome: CatchUpOutcome = if (catchUpHostIsolated(frame, entry.host_idx)) .isolation else .link_lost;
        clearResponderLinkState(entry);
        failSnapshotRequester(frame, log_host, rq, outcome, "source link ineligible", now_ns);
        return .consumed;
    }
    if (response.seq_id != rq.snapshot.seq_id or !rq.snapshot.awaiting_response) {
        frame.logger.logger.warn("stale snapshot response ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = log_host,
            .seq_id = response.seq_id,
            .want_seq_id = rq.snapshot.seq_id,
        });
        return .consumed;
    }

    switch (response.data) {
        .delivery_failure => |arm| {
            failSnapshotRequester(frame, log_host, rq, .delivery_failure, arm.diag, now_ns);
            return .consumed;
        },
        .log => |arm| {
            const snap = &rq.snapshot;
            if (snap.phase != .log) {
                failSnapshotRequester(frame, log_host, rq, .protocol_error, "unexpected_log_chunk", now_ns);
                return .consumed;
            }
            if (!arm.final or arm.data.len != 0) {
                failSnapshotRequester(frame, log_host, rq, .protocol_error, "invalid_final_log", now_ns);
                return .consumed;
            }
            const header = snap.header orelse {
                failSnapshotRequester(frame, log_host, rq, .protocol_error, "missing_header", now_ns);
                return .consumed;
            };
            snapshot_transfer.validateCompleteLength(header, snap.dump.items.len) catch {
                failSnapshotRequester(frame, log_host, rq, .protocol_error, "LengthMismatch", now_ns);
                return .consumed;
            };
            snap.log_buffer_len = 0;
            snap.commit_pending = true;
            snap.commit_seq = snap.seq_id;
            snap.commit_final = true;
            snap.awaiting_response = false;
            snap.deadline_ns = now_ns +% catchUpTimeoutNs(frame);
            trySendSnapshotRequesterCommit(frame, log_host, rq, now_ns);
            return .consumed;
        },
        .snapshot => |arm| {
            const snap = &rq.snapshot;
            if (snap.phase == .log) {
                failSnapshotRequester(frame, log_host, rq, .protocol_error, "unexpected_snapshot_after_log", now_ns);
                return .consumed;
            }
            if (snap.header == null) {
                if (arm.data.len != snapshot_transfer.HEADER_LEN) {
                    failSnapshotRequester(frame, log_host, rq, .protocol_error, "invalid_header_length", now_ns);
                    return .consumed;
                }
                const header = snapshot_transfer.decodeHeader(arm.data) catch |err| {
                    failSnapshotRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
                    return .consumed;
                };
                snapshot_transfer.validateHeader(header, log_host, frame.index_idx, 0) catch |err| {
                    failSnapshotRequester(frame, log_host, rq, .protocol_error, @errorName(err), now_ns);
                    return .consumed;
                };
                if (header.state == 0) {
                    failSnapshotRequester(frame, log_host, rq, .protocol_error, "InvalidHeader", now_ns);
                    return .consumed;
                }
                snap.header = header;
                snap.phase = if (header.dump_len == 0) .log else .snapshot;
                if (header.state > rq.to_state_id) rq.to_state_id = header.state;
                snap.commit_pending = true;
                snap.commit_seq = snap.seq_id;
                snap.commit_final = false;
                snap.awaiting_response = false;
                snap.deadline_ns = now_ns +% catchUpTimeoutNs(frame);
                trySendSnapshotRequesterCommit(frame, log_host, rq, now_ns);
                return .consumed;
            }

            const header = snap.header.?;
            if (arm.data.len == 0 or arm.data.len > snapshot_transfer.DUMP_CHUNK_MAX) {
                failSnapshotRequester(frame, log_host, rq, .protocol_error, "invalid_chunk_length", now_ns);
                return .consumed;
            }
            const have: u64 = @intCast(snap.dump.items.len);
            const add_len: u64 = @intCast(arm.data.len);
            const next = std.math.add(u64, have, add_len) catch {
                failSnapshotRequester(frame, log_host, rq, .protocol_error, "Overflow", now_ns);
                return .consumed;
            };
            if (next > header.dump_len) {
                failSnapshotRequester(frame, log_host, rq, .protocol_error, "LengthMismatch", now_ns);
                return .consumed;
            }
            snap.dump.appendSlice(frame.ctrl.allocator, arm.data) catch |err| {
                frame.logger.logger.err("snapshot dump buffer allocation failed", .{
                    .ring_idx = frame.ring_idx,
                    .log_host_id = log_host,
                    .err = @errorName(err),
                });
                failSnapshotRequester(frame, log_host, rq, .delivery_failure, "OutOfMemory", now_ns);
                return .consumed;
            };
            rq.bytes +%= add_len;
            if (next == header.dump_len) snap.phase = .log;
            snap.commit_pending = true;
            snap.commit_seq = snap.seq_id;
            snap.commit_final = false;
            snap.awaiting_response = false;
            snap.deadline_ns = now_ns +% catchUpTimeoutNs(frame);
            trySendSnapshotRequesterCommit(frame, log_host, rq, now_ns);
            return .consumed;
        },
    }
}

/// `OP_DELIVER_LOG_RESPONSE` is the catch-up requester entry. Responses with
/// no matching active request are consumed; a sequence mismatch resets the
/// active request; valid chunks are reassembled and installed before the
/// stop-and-wait commit is sent.
fn onDeliverLogResponseFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    const view = cluster_transport.decodeFrame(bytes) catch return .death;
    syncCatchUpLogResets(frame);
    const response = cluster_transport.decodeDeliverLogResponse(view.payload) catch |err| {
        frame.logger.logger.warn("deliver log response malformed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        return .consumed;
    };

    const logic = frame.logic orelse return .consumed;
    const req_state = frame.requester orelse {
        frame.logger.logger.warn("unsolicited deliver log response ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = response.host_id,
            .seq_id = response.seq_id,
        });
        return .consumed;
    };
    if (response.host_id >= req_state.logs.len or response.host_id >= logic.logs.len) {
        frame.logger.logger.warn("unsolicited deliver log response ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = response.host_id,
            .seq_id = response.seq_id,
        });
        return .consumed;
    }
    const log_host = response.host_id;
    const rq = &req_state.logs[log_host];
    const now_ns = zigring.monotonicNs();

    if (!rq.session.active) {
        frame.logger.logger.warn("unsolicited deliver log response ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = log_host,
            .seq_id = response.seq_id,
        });
        return .consumed;
    }
    if (rq.session.peer != entry.host_idx) {
        frame.logger.logger.warn("deliver log response from non-source peer ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = log_host,
            .seq_id = response.seq_id,
        });
        return .consumed;
    }
    // Recheck the source before accepting any response: a silent, dead, or
    // isolated link cancels the request immediately and rotates.
    if (!catchUpPeerEligible(frame, entry)) {
        const outcome: CatchUpOutcome = if (catchUpHostIsolated(frame, entry.host_idx)) .isolation else .link_lost;
        clearResponderLinkState(entry);
        failRequester(frame, log_host, rq, outcome, "source link ineligible", now_ns);
        return .consumed;
    }
    if (response.seq_id != rq.session.seq_id or !rq.session.awaiting_response) {
        if (response.seq_id != rq.session.seq_id) {
            requesterResponseSeqMismatch(frame, log_host, rq, now_ns);
        } else {
            frame.logger.logger.warn("stale deliver log response ignored", .{
                .ring_idx = frame.ring_idx,
                .host_idx = entry.host_idx,
                .log_host_id = log_host,
                .seq_id = response.seq_id,
            });
        }
        return .consumed;
    }

    switch (response.data) {
        .log_data => |arm| {
            return receiveRequesterChunk(frame, log_host, rq, response.seq_id, arm.data, arm.final, now_ns);
        },
        .out_of_date => |arm| {
            rq.last_out_of_date_state_id = arm.state_id;
            const local_frontier = localSnapshotFrontier(frame, log_host);
            if (!frame.snapshot_transfers_closed and
                arm.state_id != 0 and arm.state_id > local_frontier)
            {
                // The peer has a committed snapshot strictly ahead of the
                // local frontier: switch to the snapshot phase and ask the
                // same eligible peer for it at seq_id 0. A state_id == 0
                // empty peer never becomes a snapshot source.
                startSnapshotRequester(frame, log_host, rq, entry.host_idx, now_ns);
                return .consumed;
            }
            failRequester(frame, log_host, rq, .out_of_date, "out_of_date", now_ns);
            return .consumed;
        },
        .delivery_failure => |arm| {
            failRequester(frame, log_host, rq, .delivery_failure, arm.diag, now_ns);
            return .consumed;
        },
    }
}

/// `OP_DELIVER_LOG_COMMIT` is the responder stop-and-wait commit path. Only a
/// commit matching the active session's outstanding `seq_id` advances the
/// send cursor; stale, unknown, or ineligible-session commits are consumed and
/// ignored without stalling the link.
fn onDeliverLogCommitFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    const view = cluster_transport.decodeFrame(bytes) catch return .death;
    syncCatchUpLogResets(frame);
    const commit = cluster_transport.decodeDeliverLogCommit(view.payload) catch |err| {
        frame.logger.logger.warn("deliver log commit malformed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        return .consumed;
    };

    const logic = frame.logic orelse return .consumed;
    if (!catchUpPeerEligible(frame, entry)) {
        clearResponderLinkState(entry);
        frame.logger.logger.warn("deliver log commit ignored: peer not eligible", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = commit.host_id,
            .seq_id = commit.seq_id,
        });
        return .consumed;
    }
    if (commit.host_id >= logic.logs.len) {
        frame.logger.logger.warn("stale deliver log commit ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = commit.host_id,
            .seq_id = commit.seq_id,
        });
        return .consumed;
    }
    const sessions = responderSessions(frame, entry, false) orelse {
        frame.logger.logger.warn("stale deliver log commit ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = commit.host_id,
            .seq_id = commit.seq_id,
        });
        return .consumed;
    };
    const session = &sessions[commit.host_id];

    if (session.active and session.pending_diag != null) {
        return flushResponderPendingDiag(frame, entry, commit.host_id, session);
    }
    if (!session.active or !session.awaiting_commit or commit.seq_id != session.seq_id) {
        frame.logger.logger.warn("stale deliver log commit ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = commit.host_id,
            .seq_id = commit.seq_id,
        });
        return .consumed;
    }

    // Matching commit: only now does the send cursor advance past the chunk.
    session.awaiting_commit = false;
    if (session.pending_final) {
        session.* = .{};
        return .consumed;
    }
    session.cursor_pos = session.pending_end_pos;
    session.cursor_offset = session.pending_end_offset;
    session.pending_final = false;
    session.seq_id +%= 1;
    return sendNextResponderReply(frame, entry, commit.host_id, session, true);
}

const SnapshotSourceError = error{
    NoSnapshot,
    RegistryReadError,
    SnapshotReadError,
    WalReadError,
};

/// The source pinned for one snapshot responder session: the last committed
/// registry line's state, WAL path and tag, plus the validated dump length and
/// held snapshot descriptor.
const SnapshotSource = struct {
    state: u128,
    wal_path: []u8,
    tag: u128,
    snapshot_fd: res_handle.FileHandle,
    dump_len: u64,
};

const OpenedSnapshot = struct {
    fd: res_handle.FileHandle,
    dump_len: u64,
};

fn snapshotSourceDiag(err: SnapshotSourceError) []const u8 {
    return switch (err) {
        error.NoSnapshot => responder_diag_no_snapshot,
        error.RegistryReadError => responder_diag_registry_error,
        error.SnapshotReadError => responder_diag_snapshot_read_error,
        error.WalReadError => responder_diag_wal_read_error,
    };
}

/// Opens the snapshot leaf for reading and validates its bytes with the
/// recovery loader, which enforces the dump format and version. The loaded
/// state is released immediately; only the pinned descriptor and exact byte
/// length survive. Every open, read, or validation failure maps to
/// `snapshot_read_error`.
fn openSnapshotForSource(frame: *Frame, path: []const u8) SnapshotSourceError!OpenedSnapshot {
    const allocator = frame.ctrl.allocator;
    var fd = frame.ctrl.openFileRead(path) catch return error.SnapshotReadError;
    errdefer _ = res_handle.close(&fd);

    const size = res_handle.fileSize(res_handle.borrow(&fd)) catch return error.SnapshotReadError;
    const len = std.math.cast(usize, size) orelse return error.SnapshotReadError;
    const bytes = allocator.alloc(u8, len) catch return error.SnapshotReadError;
    defer allocator.free(bytes);
    res_handle.readFully(res_handle.borrow(&fd), bytes, 0) catch return error.SnapshotReadError;

    var loaded = frame.ctrl.loadIndexState(bytes) catch return error.SnapshotReadError;
    frame.ctrl.deinitLoadedIndex(&loaded);

    return .{ .fd = fd, .dump_len = @intCast(len) };
}

/// Selects the source for `log_host` only from the last valid committed
/// registry line. A missing line (or an empty `state == 0` line) is
/// `no_snapshot`; an unreadable/corrupt registry is `registry_read_error`; the
/// snapshot path/open/read/validation is `snapshot_read_error`; a missing or
/// malformed WAL tag or an unreadable WAL tail is `wal_read_error`. Validation
/// uses the canonical WAL tail reader: an undecided tail is readable and does
/// not reject the source, and no WAL record is retained for the stream.
fn loadSnapshotSource(frame: *Frame, log_host: u8) SnapshotSourceError!SnapshotSource {
    const allocator = frame.ctrl.allocator;

    const registry = frame.ctrl.loadRegistry(frame.index_idx) catch return error.RegistryReadError;
    defer if (registry) |entries| frame.ctrl.freeRegistry(entries);
    const entries = registry orelse return error.NoSnapshot;
    const entry = resources.Controller.lastLineFor(entries, log_host) orelse return error.NoSnapshot;
    if (entry.state == 0) return error.NoSnapshot;

    const opened = try openSnapshotForSource(frame, entry.snapshot_path);
    var snapshot_fd = opened.fd;
    errdefer _ = res_handle.close(&snapshot_fd);

    const tag = wal.walTagFromPath(entry.wal_path) orelse return error.WalReadError;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    _ = readWalRecordsFor(
        frame,
        log_host,
        tag,
        entry.state,
        arena.allocator(),
    ) catch return error.WalReadError;

    const wal_path = allocator.dupe(u8, entry.wal_path) catch return error.WalReadError;
    errdefer allocator.free(wal_path);

    return .{
        .state = entry.state,
        .wal_path = wal_path,
        .tag = tag,
        .snapshot_fd = snapshot_fd,
        .dump_len = opened.dump_len,
    };
}

const SnapshotReplySendResult = enum { sent, backpressure, failed };

fn sendSnapshotReplyNow(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    seq_id: u32,
    delivery: cluster_transport.SnapshotDelivery,
    session: *const SnapshotResponderSession,
) SnapshotReplySendResult {
    if (session.test_send_failure) {
        frame.logger.logger.warn("snapshot response send failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = host_id,
            .seq_id = seq_id,
            .err = "InjectedSendFailure",
        });
        return .failed;
    }
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = cluster_transport.encodeDeliverSnapshotResponse(&payload, .{
        .host_id = host_id,
        .seq_id = seq_id,
        .data = delivery,
    }) catch |err| {
        frame.logger.logger.err("snapshot response could not be encoded", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = host_id,
            .seq_id = seq_id,
            .err = @errorName(err),
        });
        return .failed;
    };
    sendFrame(
        frame,
        entry,
        cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE,
        payload[0..len],
        null,
    ) catch |err| switch (err) {
        error.Backpressure, error.RingFull, error.NoFreeSlots, error.OutOfMemory => return .backpressure,
        else => {
            frame.logger.logger.warn("snapshot response could not be sent", .{
                .ring_idx = frame.ring_idx,
                .host_idx = entry.host_idx,
                .log_host_id = host_id,
                .seq_id = seq_id,
                .err = @errorName(err),
            });
            return .failed;
        },
    };
    return .sent;
}

/// Sends the one pending source failure with `seq_id = 0`. Backpressure
/// leaves the marker in place so the retry submits exactly the same reply;
/// success or a terminal send failure releases the session.
fn flushSnapshotPendingFailure(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    session: *SnapshotResponderSession,
) DispatchResult {
    const diag = session.pending_failure orelse return .consumed;
    const seq = session.pending_failure_seq;
    switch (sendSnapshotReplyNow(frame, entry, host_id, seq, .{
        .delivery_failure = .{ .diag = diag },
    }, session)) {
        .sent => {
            cleanupSnapshotSession(frame.ctrl.allocator, session);
            return .consumed;
        },
        .backpressure => return .retry,
        .failed => {
            cleanupSnapshotSession(frame.ctrl.allocator, session);
            return .consumed;
        },
    }
}

/// One snapshot stream step: the header, a dump chunk, or the terminating
/// empty `.log` chunk. `offset` is the dump offset of a data chunk.
const SnapshotStep = struct {
    phase: snapshot_transfer.Phase,
    seq_id: u32,
    offset: u64,
    chunk_len: usize = 0,
};

fn currentSnapshotStep(session: *const SnapshotResponderSession) SnapshotStep {
    return .{
        .phase = session.phase,
        .seq_id = session.seq_id,
        .offset = session.dump_cursor.offset,
    };
}

/// The step after a committed response: header -> data/final_log, data ->
/// next data/final_log. `null` means the committed response was the final
/// `.log` chunk and the session is complete.
fn nextSnapshotStep(session: *const SnapshotResponderSession) ?SnapshotStep {
    switch (session.phase) {
        .header => {
            const next_phase: snapshot_transfer.Phase = if (session.dump_len == 0) .final_log else .data;
            return .{
                .phase = next_phase,
                .seq_id = session.seq_id +% 1,
                .offset = 0,
            };
        },
        .data => {
            const next_offset = std.math.add(
                u64,
                session.dump_cursor.offset,
                @as(u64, @intCast(session.pending_chunk_len)),
            ) catch return null;
            if (next_offset > session.dump_len) return null;
            const next_phase: snapshot_transfer.Phase = if (next_offset == session.dump_len) .final_log else .data;
            return .{
                .phase = next_phase,
                .seq_id = session.seq_id +% 1,
                .offset = next_offset,
            };
        },
        .final_log => return null,
    }
}

/// Applies a step only after its frame was submitted. The cursor, phase and
/// seq all move here, never on a backpressured send or a mismatched commit.
fn applySnapshotStep(session: *SnapshotResponderSession, step: SnapshotStep) void {
    session.phase = step.phase;
    session.seq_id = step.seq_id;
    session.dump_cursor.offset = step.offset;
    session.pending_chunk_len = step.chunk_len;
    session.awaiting_commit = true;
    session.next_pending = false;
    session.request_retry = false;
}

const SnapshotStepResult = enum { sent, backpressure, failed, read_error };

/// Builds and submits one stream step. Header bytes and dump chunks live on
/// the stack and are encoded into the send buffer before returning; the dump
/// is read from the pinned descriptor on demand, never retained whole.
fn sendSnapshotStep(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    session: *SnapshotResponderSession,
    step: SnapshotStep,
) SnapshotStepResult {
    var header_buf: [snapshot_transfer.HEADER_LEN]u8 = undefined;
    var data_buf: [snapshot_transfer.DUMP_CHUNK_MAX]u8 = undefined;
    var actual = step;

    const delivery: cluster_transport.SnapshotDelivery = switch (step.phase) {
        .header => blk: {
            const len = snapshot_transfer.encodeHeader(&header_buf, session.header) catch return .failed;
            break :blk snapshot_transfer.snapshotDelivery(header_buf[0..len]);
        },
        .data => blk: {
            const remaining = snapshot_transfer.DumpCursor{
                .dump_len = session.dump_len,
                .offset = step.offset,
            };
            const want64 = remaining.remaining();
            const want_usize = @min(want64, @as(u64, snapshot_transfer.DUMP_CHUNK_MAX));
            const want: usize = std.math.cast(usize, want_usize) orelse return .read_error;
            if (want == 0) return .read_error;
            res_handle.readFully(
                res_handle.borrow(&session.snapshot_fd),
                data_buf[0..want],
                step.offset,
            ) catch |err| {
                frame.logger.logger.warn("snapshot dump read failed", .{
                    .ring_idx = frame.ring_idx,
                    .host_idx = entry.host_idx,
                    .log_host_id = host_id,
                    .seq_id = step.seq_id,
                    .offset = step.offset,
                    .err = @errorName(err),
                });
                return .read_error;
            };
            actual.chunk_len = want;
            break :blk snapshot_transfer.snapshotDelivery(data_buf[0..want]);
        },
        .final_log => snapshot_transfer.finalLogDelivery(),
    };

    switch (sendSnapshotReplyNow(frame, entry, host_id, step.seq_id, delivery, session)) {
        .sent => {
            applySnapshotStep(session, actual);
            return .sent;
        },
        .backpressure => return .backpressure,
        .failed => return .failed,
    }
}

/// A read error on the pinned dump becomes one `delivery_failure` for the
/// exchange that could not be generated. The descriptor and pinned path are
/// released first; backpressure on this failure replays the same marker.
fn failSnapshotRead(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    session: *SnapshotResponderSession,
    seq_id: u32,
) DispatchResult {
    frame.logger.logger.warn("snapshot dump read failed; sending delivery_failure", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .log_host_id = host_id,
        .seq_id = seq_id,
    });
    cleanupSnapshotSession(frame.ctrl.allocator, session);
    session.* = .{
        .active = true,
        .seq_id = seq_id,
        .pending_failure = responder_diag_snapshot_read_error,
        .pending_failure_seq = seq_id,
    };
    return flushSnapshotPendingFailure(frame, entry, host_id, session);
}

/// Sends the response for the current (not yet committed) exchange. Used on
/// the initial request and on a replay of that request after backpressure.
fn sendCurrentSnapshotResponse(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    session: *SnapshotResponderSession,
) DispatchResult {
    const step = currentSnapshotStep(session);
    switch (sendSnapshotStep(frame, entry, host_id, session, step)) {
        .sent => return .consumed,
        .backpressure => {
            session.request_retry = true;
            return .retry;
        },
        .failed => {
            cleanupSnapshotSession(frame.ctrl.allocator, session);
            return .consumed;
        },
        .read_error => return failSnapshotRead(frame, entry, host_id, session, step.seq_id),
    }
}

/// Sends the response after a matching commit. State still names the previous
/// exchange until this send succeeds, so backpressure leaves offset and seq
/// untouched and the commit frame replays without double-advancing.
fn sendNextSnapshotAfterCommit(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    session: *SnapshotResponderSession,
) DispatchResult {
    const step = nextSnapshotStep(session) orelse {
        cleanupSnapshotSession(frame.ctrl.allocator, session);
        return .consumed;
    };
    switch (sendSnapshotStep(frame, entry, host_id, session, step)) {
        .sent => return .consumed,
        .backpressure => return .retry,
        .failed => {
            cleanupSnapshotSession(frame.ctrl.allocator, session);
            return .consumed;
        },
        .read_error => return failSnapshotRead(frame, entry, host_id, session, step.seq_id),
    }
}

/// `OP_DELIVER_SNAPSHOT` selects the responder snapshot source and drives the
/// first stop-and-wait response. Malformed requests and unknown
/// hosts/ineligible peers are consumed with a warning; a repeated request
/// replaces the session at `seq_id = 0`, while a request replayed after send
/// backpressure resumes the pinned session. Source errors answer with exactly
/// one `delivery_failure` (`seq_id = 0`), retried on backpressure until sent.
fn onDeliverSnapshotFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    const view = cluster_transport.decodeFrame(bytes) catch return .death;
    syncCatchUpLogResets(frame);
    const request = cluster_transport.decodeDeliverSnapshot(view.payload) catch |err| {
        frame.logger.logger.warn("snapshot request malformed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        return .consumed;
    };

    const logic = frame.logic orelse {
        clearResponderLinkState(entry);
        frame.logger.logger.warn("snapshot request ignored: no consensus driver", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = request.host_id,
        });
        return .consumed;
    };
    if (!catchUpPeerEligible(frame, entry)) {
        clearResponderLinkState(entry);
        frame.logger.logger.warn("snapshot request ignored: peer not eligible", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = request.host_id,
        });
        return .consumed;
    }
    if (request.host_id >= logic.logs.len) {
        clearResponderLinkState(entry);
        frame.logger.logger.warn("snapshot request ignored: unknown log host", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = request.host_id,
        });
        return .consumed;
    }
    if (frame.snapshot_transfers_closed) {
        if (responderSnapshotSessions(frame, entry, false)) |snapshots| {
            if (request.host_id < snapshots.len) {
                cleanupSnapshotSession(frame.ctrl.allocator, &snapshots[request.host_id]);
            }
        }
        frame.logger.logger.warn("snapshot request ignored: shutting down", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = request.host_id,
        });
        return .consumed;
    }

    const sessions = responderSnapshotSessions(frame, entry, true) orelse {
        frame.logger.logger.err("snapshot session allocation failed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = request.host_id,
        });
        return .consumed;
    };
    const session = &sessions[request.host_id];

    if (session.active and session.pending_failure != null) {
        return flushSnapshotPendingFailure(frame, entry, request.host_id, session);
    }
    if (session.active and session.request_retry) {
        session.request_retry = false;
        return sendCurrentSnapshotResponse(frame, entry, request.host_id, session);
    }

    // A repeated request replaces the old session: the old pinned descriptor
    // and path are released before the new source is selected at seq_id 0.
    cleanupSnapshotSession(frame.ctrl.allocator, session);

    const source = loadSnapshotSource(frame, request.host_id) catch |err| {
        const diag = snapshotSourceDiag(err);
        frame.logger.logger.warn("snapshot source unavailable", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = request.host_id,
            .diag = diag,
        });
        session.* = .{
            .active = true,
            .seq_id = 0,
            .pending_failure = diag,
            .pending_failure_seq = 0,
        };
        return flushSnapshotPendingFailure(frame, entry, request.host_id, session);
    };

    session.* = .{
        .active = true,
        .seq_id = 0,
        .awaiting_commit = false,
        .state = source.state,
        .wal_path = source.wal_path,
        .tag = source.tag,
        .snapshot_fd = source.snapshot_fd,
        .dump_len = source.dump_len,
        .header = .{
            .host_idx = request.host_id,
            .index_idx = frame.index_idx,
            .state = source.state,
            .dump_len = source.dump_len,
        },
        .phase = .header,
        .dump_cursor = snapshot_transfer.DumpCursor.init(source.dump_len),
    };
    return sendCurrentSnapshotResponse(frame, entry, request.host_id, session);
}

/// `OP_DELIVER_SNAPSHOT_COMMIT` is the responder stop-and-wait commit path.
/// Only a commit matching the active session's outstanding `seq_id` advances
/// the stream; a malformed, stale, or unexpected commit is consumed with a
/// warning. Backpressure on the next response keeps the commit frame at the
/// cursor and leaves offset/seq unadvanced.
fn onDeliverSnapshotCommitFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    const view = cluster_transport.decodeFrame(bytes) catch return .death;
    syncCatchUpLogResets(frame);
    const commit = cluster_transport.decodeDeliverSnapshotCommit(view.payload) catch |err| {
        frame.logger.logger.warn("snapshot commit malformed", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        return .consumed;
    };

    const logic = frame.logic orelse return .consumed;
    if (!catchUpPeerEligible(frame, entry)) {
        clearResponderLinkState(entry);
        frame.logger.logger.warn("snapshot commit ignored: peer not eligible", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = commit.host_id,
            .seq_id = commit.seq_id,
        });
        return .consumed;
    }
    if (commit.host_id >= logic.logs.len) {
        frame.logger.logger.warn("stale snapshot commit ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = commit.host_id,
            .seq_id = commit.seq_id,
        });
        return .consumed;
    }
    const snapshots = responderSnapshotSessions(frame, entry, false) orelse {
        frame.logger.logger.warn("stale snapshot commit ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = commit.host_id,
            .seq_id = commit.seq_id,
        });
        return .consumed;
    };
    if (commit.host_id >= snapshots.len) {
        frame.logger.logger.warn("stale snapshot commit ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = commit.host_id,
            .seq_id = commit.seq_id,
        });
        return .consumed;
    }
    const session = &snapshots[commit.host_id];

    if (session.active and session.pending_failure != null) {
        return flushSnapshotPendingFailure(frame, entry, commit.host_id, session);
    }
    if (!session.active or !session.awaiting_commit or commit.seq_id != session.seq_id) {
        frame.logger.logger.warn("stale snapshot commit ignored", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .log_host_id = commit.host_id,
            .seq_id = commit.seq_id,
        });
        return .consumed;
    }

    if (!session.next_pending) {
        if (session.phase == .final_log) {
            cleanupSnapshotSession(frame.ctrl.allocator, session);
            return .consumed;
        }
        session.next_pending = true;
    }
    return sendNextSnapshotAfterCommit(frame, entry, commit.host_id, session);
}

/// A consensus frame: a record a peer authored, or its vote on a record of
/// this thread's own log. Without a driver there is no log to place anything
/// on, so the frame keeps waiting at the delivery cursor.
fn onConsensusFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    if (frame.logic == null) return .retry;
    const view = cluster_transport.decodeFrame(bytes) catch return .death;

    return switch (view.op_code) {
        cluster_transport.OP_CREATE,
        cluster_transport.OP_APPEND,
        cluster_transport.OP_OVERWRITE,
        cluster_transport.OP_CLOSE,
        cluster_transport.OP_REPEAT,
        cluster_transport.OP_COMPENSATE,
        cluster_transport.OP_ISOLATE,
        cluster_transport.OP_CAPTURE,
        cluster_transport.OP_CAPTURE_COMPENSATE,
        cluster_transport.OP_CAPTURE_FINISH,
        cluster_transport.OP_NOP,
        cluster_transport.OP_BASE,
        cluster_transport.OP_DELAY,
        => onRecordFrame(frame, entry, view),
        // A consensus code this build does not know: a newer peer may send it.
        else => .retry,
    };
}

/// One decision of a mirror about a record the author's log carries. A
/// decision is about a record this thread authored, so it belongs to the
/// thread's own log; the link names the voter, and `onDecision` checks the
/// position itself.
fn onDecisionFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    const logic = frame.logic orelse return .retry;
    const view = cluster_transport.decodeFrame(bytes) catch return .death;
    const decision = cluster_transport.decodeDecision(view.payload) catch return .death;

    const host = ownHost(frame);
    if (host >= logic.logs.len) return .death;
    triggerDecisionAbsence(frame, host, decision.state_id);
    logic.clearWalBackpressure();

    logic.onDecisionStrict(host, entry.host_idx, decision) catch |err| {
        return framePersistFailure(frame, host, err);
    };
    finishBatch(frame, host);
    if (logic.walBackpressured()) return .retry;
    if (logic.walFatal() != null) {
        syncWalFault(frame);
        return .death;
    }
    return .consumed;
}

/// A fatal consensus WAL refusal is propagated to the snapshot/WAL serving
/// policy: the thread stops serving instead of silently losing durability.
fn syncWalFault(frame: *Frame) void {
    const logic = frame.logic orelse return;
    const err = logic.walFatal() orelse return;
    frame.snap.onConsensusFault(frame.host(), err);
}

/// A persistence refusal from a frame handler: transient backpressure keeps
/// the frame at the delivery cursor so it is reprocessed later; a fatal
/// refusal stops serving and kills the link.
fn framePersistFailure(frame: *Frame, host: u8, err: consensus_driver.PersistError) DispatchResult {
    _ = host;
    if (consensus_driver.isTransientWalError(err)) return .retry;
    syncWalFault(frame);
    return .death;
}

/// One record a peer authored, placed on this thread's replica of the author's
/// log and voted on.
///
/// The record travels as its own log body: the body is the record's canonical
/// form, so every replica stores byte-identical bytes and the absolute due
/// times the author computed are never recomputed from a local clock. The
/// frame's op code names the kind; the body carries it as a tag and the
/// envelope of a carrier, if any.
///
/// This same path feeds restart wait-for-capture: a restarted host in
/// `.awaiting_capture` accepts and applies replicated peer `isolate`,
/// `capture`, `capture_compensate` and `capture_finish` records here, and a
/// peer `capture_finish` applied through `finishBatch` ends the wait to
/// `.operational` and opens client readiness. Replicated delivery comes from
/// live replication or `OP_DELIVER_LOG` catch-up, which feeds this same path.
fn onRecordFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cluster_transport.FrameView,
) DispatchResult {
    const logic = frame.logic orelse return .retry;
    const host = entry.host_idx;
    if (host >= logic.logs.len) return .death;
    const log = &logic.logs[host];
    logic.clearWalBackpressure();

    // Positions are the log's own counter: a duplicate is already placed and a
    // hole means a record was missed, which only catch-up can repair. Remember
    // the observed high water mark so isolation cutoff readiness holds off
    // while the gap is outstanding.
    //
    // A self-authored restart chain continues on the old-epoch log positions
    // with new-epoch slices until finalization resets the log, so the full
    // state id cannot be trusted as the low-bit position there. Exact slice
    // matching catches duplicates, and a record whose dependency matches the
    // current tail continues at the next position.
    const placement = consensus_driver.locateRecordPlacement(
        log,
        view.state_id,
        view.prev_state_id,
    );
    if (placement.kind == .duplicate) {
        if (logic.logs.len > max_frontier) return .death;
        var dup_frontier: [max_frontier]u128 = undefined;
        var dup_reader = binary.Reader.init(view.payload);
        const dup_decoded = consensus_driver.decodeLogBody(&dup_reader, dup_frontier[0..logic.logs.len]) catch return .consumed;
        if (dup_decoded.envelope) |envelope| {
            triggerEnvelopeAbsence(frame, host, .{
                .start_state_idx = envelope.start_state_idx,
                .no_of_decisions = envelope.no_of_decisions,
                .decisions = envelope.decisions,
            });
            logic.onEnvelopeStrict(host, envelope) catch |err| {
                return framePersistFailure(frame, host, err);
            };
        }
        finishBatch(frame, host);
        if (logic.walBackpressured()) return .retry;
        if (logic.walFatal() != null) {
            syncWalFault(frame);
            return .death;
        }
        return .consumed;
    }
    if (placement.kind == .stale) return .consumed;
    if (placement.kind == .gap) {
        log.noteSeen(placement.position);
        queueCatchUpLog(frame, host);
        frame.logger.logger.warn("consensus record gap", .{
            .ring_idx = frame.ring_idx,
            .host_idx = host,
            .position = placement.position,
            .tail = log.status.tail,
        });
        return .consumed;
    }
    const pos = placement.position;
    const accepted_new_epoch = placement.new_epoch;
    if (!log.canAccept()) return .retry;
    if (logic.logs.len > max_frontier) return .death;

    // The slice the author says this record depends on is the missing-record
    // detector: a mismatch means this replica's copy of the log diverged from
    // the author's, which no later envelope can repair.
    if (pos > 1 and !accepted_new_epoch and !placement.seed) {
        if (log.ring.retainedAt(pos - 1)) |previous| {
            if (previous.slice != view.prev_state_id) {
                frame.logger.logger.warn("consensus record dependency mismatch", .{
                    .ring_idx = frame.ring_idx,
                    .host_idx = host,
                    .position = pos,
                });
            }
        }
    }

    var frontier: [max_frontier]u128 = undefined;
    var r = binary.Reader.init(view.payload);
    const decoded = consensus_driver.decodeLogBody(&r, frontier[0..logic.logs.len]) catch |err| {
        frame.logger.logger.err("consensus record could not be decoded", .{
            .ring_idx = frame.ring_idx,
            .host_idx = host,
            .position = pos,
            .err = @errorName(err),
        });
        // A record this replica cannot represent diverges its copy of the log,
        // so the honest vote is an integrity refusal: the author's position
        // terminates instead of waiting for a vote that will never come.
        sendDecision(frame, entry, view.state_id, .data_integrity_violated);
        return .consumed;
    };

    const buffer = frame.ctrl.allocOpBuffer(logic.consensus) catch |err| {
        frame.logger.logger.err("consensus record has no buffer", .{
            .ring_idx = frame.ring_idx,
            .host_idx = host,
            .position = pos,
            .err = @errorName(err),
        });
        return .retry;
    };
    if (view.payload.len > buffer.len) {
        frame.ctrl.freeOpBuffer(logic.consensus, buffer);
        frame.logger.logger.err("consensus record is larger than an operation buffer", .{
            .ring_idx = frame.ring_idx,
            .host_idx = host,
            .position = pos,
            .len = view.payload.len,
        });
        sendDecision(frame, entry, view.state_id, .data_integrity_violated);
        return .consumed;
    }
    @memcpy(buffer[0..view.payload.len], view.payload);

    // The record is durable before the status slot is pushed or any vote is
    // sent. A refusal leaves the log and status ring untouched.
    const record_status = logic.mirroredRecordStatus(decoded.op);
    logic.persistRecord(
        host,
        view.state_id,
        pos,
        record_status,
        view.payload,
    ) catch |err| {
        frame.ctrl.freeOpBuffer(logic.consensus, buffer);
        return framePersistFailure(frame, host, err);
    };

    if (placement.seed) log.beginEpochAt(pos);
    const pushed = log.pushSlot(frame.inflight_tick);
    log.entry(pushed.pos).* = .{
        .slice = view.state_id,
        .body = buffer[0..view.payload.len],
        .kind = consensus_driver.tagOf(decoded.op),
    };

    // The verdict of this replica is its vote. `Nop` and `Base` are decided by
    // their type on every replica, so nobody votes on them and their slot never
    // waits for an envelope. Direct terminal records (including dev immediate
    // commits) already carry their terminal status in the persisted record.
    if (record_status == .committed) {
        pushed.slot.decide(.committed);
        pushed.slot.verdict_written = true;
        log.noteDecided(pushed.pos);
    } else {
        sendDecision(frame, entry, view.state_id, voteOnRecord(logic, host, pos, decoded.op));
    }

    if (decoded.envelope) |envelope| {
        triggerEnvelopeAbsence(frame, host, .{
            .start_state_idx = envelope.start_state_idx,
            .no_of_decisions = envelope.no_of_decisions,
            .decisions = envelope.decisions,
        });
        logic.onEnvelopeStrict(host, envelope) catch |err| {
            return framePersistFailure(frame, host, err);
        };
    }
    finishBatch(frame, host);
    if (logic.walBackpressured()) return .retry;
    if (logic.walFatal() != null) {
        syncWalFault(frame);
        return .death;
    }
    return .consumed;
}

/// The widest horizon vector a `Base` record can carry: one `u128` per log of
/// the replication group.
const max_frontier: usize = 256;

/// This replica's vote on one record. Isolation and capture commands carry
/// their own uniqueness predicates; a user operation is confirmed, because its
/// admission gates live with the author (`admit`).
fn voteOnRecord(
    logic: *consensus_driver.IndexLogic,
    host: u8,
    position: u64,
    op: consensus_driver.LogOp,
) cluster_transport.DecisionKind {
    return switch (op) {
        .isolate => |record| if (record.host_id < logic.states.len)
            logic.voteIsolate(record.host_id, record.lost_host_state_id)
        else
            .rejected_you_are_late,
        .capture, .capture_compensate, .capture_finish => if (consensus_driver.chainCommandOf(op)) |cmd|
            logic.voteCapture(host, position, cmd)
        else
            .rejected_you_are_late,
        else => .confirmed,
    };
}

/// Sends one vote back to the author. A vote the ring refuses is lost, which
/// is exactly what the author's delivery hopes account for.
fn sendDecision(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    state_id: u128,
    decision: cluster_transport.DecisionKind,
) void {
    var payload: [17]u8 = undefined;
    const len = cluster_transport.encodeDecision(&payload, .{
        .state_id = state_id,
        .decision = decision,
    }) catch |err| {
        frame.logger.logger.err("consensus decision could not be encoded", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
        return;
    };
    sendFrame(frame, entry, cluster_transport.OP_DECISION, payload[0..len], null) catch |err| {
        frame.logger.logger.warn("consensus decision could not be sent", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .err = @errorName(err),
        });
    };
}

/// The end of one log's batch: apply what the depth-one queue allows and write
/// the carrier that unblocks the applied head. A record of this thread's own
/// log applying wakes the replay ticker and the capture-chain step without
/// waiting for the next tick (§7.3 of the compensation queue).
pub fn finishBatch(frame: *Frame, host: u8) void {
    const logic = frame.logic orelse return;
    if (host >= logic.logs.len) return;
    if (logic.walFatal() != null) {
        syncWalFault(frame);
        return;
    }
    const log = &logic.logs[host];

    // A replica of a foreign log only applies what the author's envelopes
    // decided, and advances its own status ring with the applied prefix: the
    // carrier of that log belongs to its author alone.
    if (host != ownHost(frame)) {
        const before = log.applied_head;
        logic.applyBatch(host) catch |err| {
            frame.logger.logger.err("foreign consensus batch could not apply", .{
                .ring_idx = frame.ring_idx,
                .host_idx = host,
                .err = @errorName(err),
            });
            return;
        };
        if (log.applied_head != before) {
            // Replica apply progress is a structured debug record for
            // operational visibility, including pre-failure replication
            // readiness checks.
            var pos = before + 1;
            while (pos <= log.applied_head) : (pos += 1) {
                const kind: u8 = if (log.ring.retainedAt(pos)) |applied|
                    @backingInt(applied.kind)
                else
                    0;
                frame.logger.logger.debug("consensus replica applied", .{
                    .ring_idx = frame.ring_idx,
                    .index_idx = frame.index_idx,
                    .host_idx = host,
                    .position = pos,
                    .kind = kind,
                });
            }
        }
        if (log.applied_head >= log.status.head) {
            log.cover(@intCast(log.applied_head - log.status.head + 1));
        }
        syncCatchUpLogResets(frame);
        catchUpCancelIneligibleSources(frame, zigring.monotonicNs());
        answerReady(frame);
        syncClientReadiness(frame);
        return;
    }

    const before = log.applied_head;
    ensureSuccessor(frame, host);
    const carrier = logic.onBatchEndDeferred(host) catch |err| {
        frame.logger.logger.err("consensus batch could not apply", .{
            .ring_idx = frame.ring_idx,
            .host_idx = host,
            .err = @errorName(err),
        });
        return;
    };
    if (log.applied_head != before) frame.wheel_due = true;
    if (carrier) |plan| {
        const plans = [_]consensus_driver.Plan{plan};
        commitPlansStrict(frame, host, &plans) catch |err| {
            logic.cancelCarrier(plan.position);
            if (plan.body.len != 0) frame.ctrl.freeOpBuffer(logic.consensus, plan.body);
            if (!consensus_driver.isTransientWalError(err)) syncWalFault(frame);
            return;
        };
    }
    // A self-authored `capture_finish` keeps the old positions only until its
    // decision carrier above is published; the fresh epoch then resets the
    // log so the next record starts at position one again.
    logic.flushPendingEpochReset(host);
    syncCatchUpLogResets(frame);
    catchUpCancelIneligibleSources(frame, zigring.monotonicNs());
    // A decision that applied this thread's own record is what frees the
    // client's answer; `recordClientOp` answers the dev path itself.
    answerReady(frame);
    syncClientReadiness(frame);
}

/// The depth-one queue applies a mutating record only once the verdict of its
/// successor is known. A batch that ends on such a record therefore writes the
/// `Nop` successor, which every replica decides by its type, so the head
/// applies without waiting for the next client operation.
fn ensureSuccessor(frame: *Frame, host: u8) void {
    const logic = frame.logic orelse return;
    if (host != ownHost(frame)) return;
    const log = &logic.logs[host];

    if (log.status.tail <= log.applied_head + 1) return;
    if (!log.entry(log.status.tail - 1).kind.mutatesState()) return;
    if (!log.canAccept()) return;

    const plans = logic.onMutation(host, .nop) catch return;
    commitPlansStrict(frame, host, plans.slice()) catch |err| {
        logic.freePlans(plans.slice());
        if (!consensus_driver.isTransientWalError(err)) syncWalFault(frame);
    };
}

/// Writes every planned record of one log and hands it to the peer links.
///
/// The links that take the record are counted before the commit, because the
/// verdict's hopes must match the frames actually submitted; a link whose send
/// fails or is refused loses its hope through `onLostTask`, so the position can
/// still reach its quorum without it.
pub fn commitPlans(frame: *Frame, host: u8, plans: []const consensus_driver.Plan) void {
    commitPlansStrict(frame, host, plans) catch |err| {
        if (!consensus_driver.isTransientWalError(err)) syncWalFault(frame);
    };
}

/// `commitPlans` with the persistence refusal surfaced, so frame handlers can
/// return `.retry` and callers can release refused plans.
pub fn commitPlansStrict(
    frame: *Frame,
    host: u8,
    plans: []const consensus_driver.Plan,
) consensus_driver.PersistError!void {
    const logic = frame.logic orelse return;

    const links = linkTable(frame);
    var placed: u16 = 0;
    if (links) |table| {
        for (table.entries) |maybe| {
            const entry = maybe orelse continue;
            if (entry.state != .up) continue;
            placed += 1;
        }
    }

    try logic.commitMutationStrict(plans, placed, frame.inflight_tick);
    for (plans) |plan| publish(frame, host, plan, links);
    syncWalFault(frame);
}

/// One record to every up peer link. The frame carries the record's slice, the
/// slice it depends on and its position, so the receiver places it at exactly
/// the author's point on its replica of the author's log.
fn publish(
    frame: *Frame,
    host: u8,
    plan: consensus_driver.Plan,
    links: ?*resources.LinkTable,
) void {
    const logic = frame.logic orelse return;
    const table = links orelse return;

    // A record larger than one frame cannot travel at all: every link loses its
    // hope at once, so the position is decided without them instead of waiting
    // for votes that no frame could ever carry.
    const fits = plan.body.len <= cluster_transport.maxPayload(frame.ctrl.cfg.ring_ops_exponent);
    if (!fits) {
        logic.noteLifecyclePlanError(plan);
        frame.logger.logger.err("consensus record does not fit one frame", .{
            .ring_idx = frame.ring_idx,
            .host_idx = host,
            .position = plan.position,
            .len = plan.body.len,
        });
    }

    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (entry.state != .up) continue;
        if (!fits) {
            logic.onLostTask(host, plan.position, entry.host_idx);
            continue;
        }
        sendRecordFrame(frame, entry, recordOpCode(plan.kind), plan, .{
            .host = host,
            .position = plan.position,
        }) catch |err| {
            logic.onLostTask(host, plan.position, entry.host_idx);
            if (err != error.Backpressure and err != error.RingFull) {
                logic.noteLifecyclePlanError(plan);
                frame.logger.logger.warn("consensus record could not be sent", .{
                    .ring_idx = frame.ring_idx,
                    .host_idx = entry.host_idx,
                    .position = plan.position,
                    .err = @errorName(err),
                });
            }
        };
    }
}

/// The op code that names one record's kind on the wire.
fn recordOpCode(kind: state.LogOpTag) u8 {
    return switch (kind) {
        .create => cluster_transport.OP_CREATE,
        .append => cluster_transport.OP_APPEND,
        .overwrite => cluster_transport.OP_OVERWRITE,
        .close => cluster_transport.OP_CLOSE,
        .repeat => cluster_transport.OP_REPEAT,
        .compensate => cluster_transport.OP_COMPENSATE,
        .isolate => cluster_transport.OP_ISOLATE,
        .capture => cluster_transport.OP_CAPTURE,
        .capture_compensate => cluster_transport.OP_CAPTURE_COMPENSATE,
        .capture_finish => cluster_transport.OP_CAPTURE_FINISH,
        .nop => cluster_transport.OP_NOP,
        .base => cluster_transport.OP_BASE,
        .delay => cluster_transport.OP_DELAY,
    };
}

/// Encodes one frame into a free send buffer and submits it. `seq_abs` advances
/// only after a successful submit, so a local `RingFull` leaves no hole (§4.2).
pub fn sendFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    op: u8,
    payload: []const u8,
    envelope: ?cluster_transport.CommitEnvelope,
) !void {
    return sendFrameWith(frame, entry, op, payload, envelope, .{});
}

/// The consensus half of a frame: the two state fields every consensus class
/// carries, and the record the frame places so its send completion reaches the
/// driver.
const FrameRecord = struct {
    state_id: ?u128 = null,
    prev_state_id: ?u128 = null,
    placed: ?slots.PlacedRecord = null,
};

fn sendRecordFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    op: u8,
    plan: consensus_driver.Plan,
    placed: slots.PlacedRecord,
) !void {
    return sendFrameWith(frame, entry, op, plan.body, null, .{
        .state_id = plan.slice,
        .prev_state_id = plan.floor,
        .placed = placed,
    });
}

fn sendFrameWith(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    op: u8,
    payload: []const u8,
    envelope: ?cluster_transport.CommitEnvelope,
    record: FrameRecord,
) !void {
    defer frame.ring.ring.streamedSQ(&frame.ring.sqstream);
    const seq = entry.freeSendBuffer() orelse return error.Backpressure;
    const buf = entry.sendBuffer(seq);

    const vc_host = entry.vc_cursor;
    const vc_state = frame.data_sets[vc_host].state;

    const len = try cluster_transport.encodeFrame(buf, .{
        .seq_id = @truncate(entry.seq_abs),
        .vector_clock_frame = .{ .host_idx = vc_host, .state = vc_state },
        .op_code = op,
        .op_payload = payload,
        .state_id = record.state_id,
        .prev_state_id = record.prev_state_id,
        .commit_envelope = envelope,
    });

    const task_idx = try frame.ring.slots.add(.{ .frame_send = .{
        .host_idx = entry.host_idx,
        .epoch = entry.epoch,
        .record = record.placed,
    } });
    frame.ring.ring.pushSend(frame.ctrl.borrowSocket(&entry.fd), task_idx, buf.ptr, len, .{}) catch |err| {
        frame.ring.slots.del(task_idx);
        return err;
    };

    entry.setSendBusy(seq, true);
    entry.send_task[seq] = task_idx;
    entry.seq_abs += 1;
    entry.vc_cursor = @intCast((@as(usize, vc_host) + 1) % frame.data_sets.len);
}

/// Settles one send. A frame that carried a consensus record settles that
/// record's delivery hope: a completed send is not a vote, and a failed one is
/// a task the position can no longer count on (§2.2 of the driver design).
///
/// The slot is already retired by the dispatcher, so the freshness checks are
/// the epoch the entry holds and the task number of the send buffer.
fn settleFrameSend(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    task_idx: u64,
    link: cqe_view.Link,
    record: ?slots.PlacedRecord,
    result: SendResult,
) void {
    if (entry.epoch != link.epoch) return;

    const seq = entry.findSendTask(task_idx) orelse return;
    entry.send_task[seq] = null;
    entry.setSendBusy(seq, false);

    switch (result) {
        .failed => {
            if (record) |placed| {
                if (frame.logic) |logic| logic.onLostTask(placed.host, placed.position, entry.host_idx);
            }
            syncWalFault(frame);
            killLink(frame, entry, "frame send failed");
        },
        .sent => |sent| {
            const buf = entry.sendBuffer(seq);
            const len: usize = std.mem.readInt(u16, buf[2..4], .little);
            if (sent != len) {
                if (record) |placed| {
                    if (frame.logic) |logic| logic.onLostTask(placed.host, placed.position, entry.host_idx);
                }
                syncWalFault(frame);
                killLink(frame, entry, "frame send failed");
                return;
            }
            if (record) |placed| {
                if (frame.logic) |logic| logic.onSendDone(placed.host, placed.position);
            }
        },
    }
}

/// One frame left whole: the buffer is free again and its record's delivery
/// hope settles.
pub fn onFrameSendPlaced(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.FrameSend,
) void {
    settleFrameSend(frame, entry, view.task_idx, view.link, view.record, .{ .sent = view.sent });
}

/// One frame could not leave: its record is a task the position can no longer
/// count on, and the link dies.
pub fn onFrameSendFailed(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cqe_view.LinkEvent,
    record: ?slots.PlacedRecord,
    errno: std.os.linux.E,
) void {
    settleFrameSend(frame, entry, view.task_idx, view.link, record, .{ .failed = errno });
}

/// Retries every link's undelivered head once per loop pass.
pub fn drainLinks(frame: *Frame) void {
    const table = linkTable(frame) orelse return;
    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (entry.state != .up) continue;
        drainFrames(frame, entry);
        if (entry.candidate_state == .parked) {
            // The probe's own progress is stepped here, once per pass, never
            // inside a completion: an acknowledgement that landed in this drain
            // resolves the predicate, and a pulse the ring refused is retried.
            if (entry.acked) {
                resolveProbe(frame, entry);
            } else if (entry.probe_pending) {
                probeCandidate(frame, entry);
            }
        }
        if (entry.keepalive_pending and entry.acked) sendKeepalivePulse(frame, entry);
        armReceive(frame, entry);
    }
}

/// Closes every link before the index reports its drain (§3.7).
///
/// `shutdown_soft` keeps the links alive until the last session is gone, so
/// this runs only once the service loop is leaving; `shutdown_hard` reaches it
/// at once. Each descriptor is retired with its own close, every timer that
/// still guarded it is canceled, and the entry returns to a dead connection.
/// The completion queue is then drained one last time, so a hand-over slot
/// that raced the shutdown is released and its descriptor closed.
pub fn teardownLinks(frame: *Frame) void {
    closeLinks(frame);
    closeClientConns(frame);
    drainFinalCQ(frame);
}

pub fn closeLinks(frame: *Frame) void {
    frame.links_closed = true;
    // Closing every link cancels requester transfers and frees dump/log
    // buffers before the shutdown report; responder runtime state is released
    // by each entry's resetConnection below and by resetAllCatchUpRuntime.
    resetAllCatchUpRuntime(frame);
    reapSettledSnapshotAdoptions(frame);
    const table = linkTable(frame) orelse return;
    const now_ns = zigring.monotonicNs();

    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (entry.state == .up) entry.markFailed(now_ns);

        cancelKeepalive(frame, entry);
        cancelTask(frame, entry.predicate_task);
        entry.predicate_task = null;
        entry.probe_pending = false;
        cancelTask(frame, entry.retry_task);
        entry.retry_task = null;
        entry.retry_pending = false;
        cancelDial(frame, entry);
        cancelTask(frame, entry.candidate_reply_task);
        entry.candidate_reply_task = null;

        if (entry.candidate_fd.isHeld()) {
            entry.candidate_state = .none;
            closePeerFd(frame, entry.host_idx, entry.epoch, &entry.candidate_fd);
        }

        closeEntryFd(frame, entry);
        entry.state = .none;
        entry.resetConnection();
    }
}

/// The final full drain (§3.7): a `PeerLink` whose completion arrived after the
/// loop's last pass is released and its descriptor closed, never greeted. A
/// stale completion is attributable by its epoch and ignored.
fn drainFinalCQ(frame: *Frame) void {
    while (frame.ring.ring.popCQE()) |cqe| stepCQE(frame, cqe);
}

/// Tears a link down: the descriptor is retired with a dedicated close, the
/// reorder buffer returns to absolute zero and the epoch advances so a late
/// completion is ignored (§3.6). A parked candidate outlives the link it was
/// probing: a dead link installs it instead (§3.4).
fn killLink(frame: *Frame, entry: *cluster_transport.LinkEntry, reason: []const u8) void {
    killLinkAt(frame, entry, reason, zigring.monotonicNs());
}

/// `killLink` with the failure moment supplied by the caller, so the silence
/// window starts at the exact clock read the caller observed and tests stay
/// deterministic. Every established link that dies records its failure here
/// before the connection reset or candidate promotion can change its state.
pub fn killLinkAt(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    reason: []const u8,
    now_ns: u64,
) void {
    if (entry.state == .up) entry.markFailed(now_ns);
    frame.logger.logger.warn("peer link died", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .reason = reason,
    });
    cancelKeepalive(frame, entry);
    if (entry.candidate_state == .parked) {
        promoteCandidate(frame, entry, reason);
        catchUpCancelPeer(frame, entry.host_idx, .link_lost, "source link died", now_ns);
        return;
    }
    closeEntryFd(frame, entry);
    entry.state = .none;
    entry.resetConnection();
    catchUpCancelPeer(frame, entry.host_idx, .link_lost, "source link died", now_ns);

    // §3.6: a death arms the lower host's retry timer. The higher host never
    // dials, so it closes and waits for the lower host to come back.
    if (frame.ctrl.cfg.host_index < @as(u16, entry.host_idx)) armRetry(frame, entry);
}

fn closeEntryFd(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    closePeerFd(frame, entry.host_idx, entry.epoch, &entry.fd);
}

/// Retires one descriptor with a dedicated close, so its completion is
/// attributable and never confused with a reused number.
fn closePeerFd(frame: *Frame, host_idx: u8, epoch: u32, sock: *res_handle.SocketHandle) void {
    frame.ctrl.closeSocketViaRing(frame.ring, .{ .peer_close = .{
        .host_idx = host_idx,
        .epoch = epoch,
    } }, sock);
}

/// One descriptor is gone. The completion carries no result a leaf could act
/// on, and its slot was retired by the dispatcher, so only the trace is left.
pub fn onPeerClose(frame: *Frame, view: cqe_view.LinkEvent) void {
    frame.logger.logger.debug("peer link closed", .{
        .ring_idx = frame.ring_idx,
        .host_idx = view.link.host_idx,
        .epoch = view.link.epoch,
    });
}

/// Steps the armed continuation outside the CQ window (§5, D1). A reply only
/// records the continuation; the pump is the sole reader that finishes it, and
/// it never runs while a window holds an uncommitted cursor.
pub fn drainPump(frame: *Frame) void {
    while (frame.snap.drainPending()) {
        if (frame.snap.drainQuiet(frame.host())) {
            frame.snap.onDrained(frame.host());
            continue;
        }
        if (frame.ring.ring.popCQE()) |cqe| {
            stepCQE(frame, cqe);
            continue;
        }
        frame.ring.ring.park();
    }
}

/// Test helper: drain the window and any continuation a completion arms.
pub fn pumpWindow(frame: *Frame) void {
    while (true) {
        if (frame.snap.drainPending()) {
            drainPump(frame);
            continue;
        }
        if (frame.snap.drainQuiet(frame.host())) return;
        if (frame.ring.ring.popCQE()) |cqe| {
            stepCQE(frame, cqe);
            continue;
        }
        frame.ring.ring.park();
    }
}

/// The producer contract of §6: a record handed to an index thread's write path
/// must frame into the pair's `lba`, the buffer size and flush granularity.
///
/// The check belongs at the thread's intake, where every dispatched event
/// passes, window or not; the skeleton's front message does not carry an op
/// payload yet, so the byte length arrives with the consensus channel and its
/// refusal's wire shape is that design's. The 1 MiB structural cap stays the
/// WAL's own (`RecordTooLarge`), and records still legally span `lba`-sized
/// buffers.
pub fn recordFits(lba: u32, op_len: usize) bool {
    return wal.framedLen(op_len) <= lba;
}

/// The compensation ticker's period: the head's due time is the only thing a
/// tick decides, so it is fixed rather than a config key.
const wheel_tick_ns: i64 = 500 * std.time.ns_per_ms;

/// The in-flight expiry ticker's period: the timeout is counted in these ticks,
/// so the period is fixed the same way as the wheel's.
const inflight_tick_ns: i64 = 500 * std.time.ns_per_us;

/// Arms the compensation ticker: one timeout CQE every 500 ms on this index's
/// own ring, for the life of the thread. The spec lives on the ring because the
/// kernel keeps reading it asynchronously.
fn armWheelTicker(frame: *Frame) void {
    const ring = frame.ring;
    ring.wheel_tick_spec = .{ .sec = 0, .nsec = wheel_tick_ns };
    ring.ring.pushTicker(messages.WheelTickIdx, &ring.wheel_tick_spec, 0, .{}) catch |err| {
        frame.logger.logger.err("wheel ticker arm failed", .{
            .ring_idx = frame.ring_idx,
            .err = @errorName(err),
        });
    };
    ring.ring.streamedSQ(&ring.sqstream);
}

/// Arms the in-flight expiry ticker: one timeout CQE every 500 µs on this
/// index's own ring, for the life of the thread. Without a connected driver
/// there is no log to expire, so the timer is not armed at all.
pub fn armInflightTicker(frame: *Frame) void {
    if (frame.logic == null or frame.ctrl.cfg.cluster == null) return;
    const ring = frame.ring;
    ring.inflight_tick_spec = .{ .sec = 0, .nsec = inflight_tick_ns };
    ring.ring.pushTicker(messages.InflightTickIdx, &ring.inflight_tick_spec, 0, .{}) catch |err| {
        frame.logger.logger.err("inflight ticker arm failed", .{
            .ring_idx = frame.ring_idx,
            .err = @errorName(err),
        });
    };
    ring.ring.streamedSQ(&ring.sqstream);
}

/// One period of the 500 ms ticker: the connection, link-silence and session
/// liveness sweeps, then one pass of the compensation ticker. Every sweep
/// receives the same single clock read of the tick.
pub fn onWheelTick(frame: *Frame) void {
    const now = zigring.monotonicNs();
    sweepClientConns(frame, now);
    sweepLinkSilence(frame, now);
    // Own restart resolution uses the same link view as survivor scheduling.
    restartTick(frame, now);
    tickSessionWheel(frame, now);
    compensationTick(frame);
    chainTick(frame);
    catchUpTickAt(frame, now);
    settleOperationalStartup(frame, now);
}

/// The per-index link-silence sweep: marks each entry owned by this thread's
/// `index_idx` once its silence window has elapsed. Never-established links
/// stay on their dial-retry path and are never marked. There is no
/// process-wide coordinator; each index thread sweeps only its own link table.
/// After the marks are refreshed the same `now_ns` drives this thread's
/// survivor scheduling pass.
pub fn sweepLinkSilence(frame: *Frame, now_ns: u64) void {
    const table = linkTable(frame) orelse return;
    const window_ns: u64 = @intCast(@max(frame.ctrl.cfg.isolation_window_ms.value(), 0));
    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (entry.index_idx != frame.index_idx) continue;
        entry.silent = entry.isSilentAt(now_ns, window_ns);
    }
    // Mark every silent link first so cancellation rotates only to a peer
    // that is still eligible in this sweep.
    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (entry.index_idx != frame.index_idx) continue;
        if (entry.silent) {
            catchUpCancelPeer(frame, entry.host_idx, .link_lost, "source link silent", now_ns);
        }
    }
    resumeSurvivorChains(frame, now_ns);
    survivorTick(frame, now_ns);
}

/// Survivor restart recovery step for this index thread: after snapshot/WAL
/// recovery and once the link table shows quorum readiness, resume applied
/// chains whose recovered persisted `finished` flag is false. Called once from
/// `run` after the recovery loop and link setup, and retried from the wheel
/// sweep until the scan completes.
pub fn resumeSurvivorChains(frame: *Frame, now_ns: u64) void {
    // Step 5 gate: no survivor recovery scheduling before the own restart
    // branch reaches `.operational` (or a cold/dev index is immediately ready).
    if (backgroundSuppressed(frame)) return;
    const logic = frame.logic orelse return;
    if (logic.recoveryDone()) return;
    const view = survivorView(frame);
    _ = logic.resumeRecoveredChains(view, now_ns) catch |err| {
        frame.logger.logger.err("survivor recovery failed", .{
            .ring_idx = frame.ring_idx,
            .index_idx = frame.index_idx,
            .err = @errorName(err),
        });
    };
}

/// The reachability view of this index thread's own link table: self is
/// always reachable; a peer is reachable when its link is `.up` and not
/// silent, and silent entries feed the target selection set.
fn survivorView(frame: *Frame) consensus_driver.SurvivorView {
    var view = consensus_driver.SurvivorView{};
    const own = ownHost(frame);
    view.reachable.set(own);

    const table = linkTable(frame) orelse return view;
    for (table.entries) |maybe| {
        const entry = maybe orelse continue;
        if (entry.index_idx != frame.index_idx) continue;
        if (entry.silent) {
            view.silent.set(entry.host_idx);
            continue;
        }
        if (entry.state == .up) view.reachable.set(entry.host_idx);
    }
    return view;
}

/// One survivor scheduling pass for this index thread. The driver enforces
/// quorum, elected-initiator status and local replica readiness before
/// planning an `isolate`; the planned record is committed and published here
/// on the existing consensus path.
pub fn survivorTick(frame: *Frame, now_ns: u64) void {
    // Step 5 gate: the thread does not act as survivor initiator/capturer for
    // other lost hosts until its own restart branch reaches `.operational`.
    if (backgroundSuppressed(frame)) return;
    const logic = frame.logic orelse return;
    const own = ownHost(frame);
    if (own >= logic.states.len) return;

    const view = survivorView(frame);
    const planned = logic.onSurvivorTick(view, now_ns) catch |err| {
        switch (err) {
            error.Backpressured => {},
            else => frame.logger.logger.err("survivor isolation planning failed", .{
                .ring_idx = frame.ring_idx,
                .index_idx = frame.index_idx,
                .err = @errorName(err),
            }),
        }
        return;
    } orelse return;
    commitPlans(frame, own, planned.slice());
}

/// One period of the in-flight expiry ticker: the thread counts its own tick,
/// then the driver expires what has been waiting past the limit. The count
/// comes first so a position placed in this tick is never expired by it.
pub fn onInflightTick(frame: *Frame) void {
    const logic = frame.logic orelse return;
    frame.inflight_tick +%= 1;
    const rejected = logic.expireInflight(frame.inflight_tick);
    syncWalFault(frame);
    if (logic.walFatal() != null) return;
    if (rejected != 0) finishBatch(frame, ownHost(frame));
}

/// The ticker pass an applied record triggers: the queue head changed and a
/// chain's applied point may have advanced, so both are examined at once
/// instead of at the next period (§7.3). The liveness sweeps stay with the
/// period.
pub fn onWheelDue(frame: *Frame) void {
    compensationTick(frame);
    chainTick(frame);
    syncClientReadiness(frame);
}

/// One capture-chain planning pass, with the author's clock supplied by the
/// caller so the `capture` due time stays deterministic in tests. The driver
/// plans at most one chain record across all driven chains; the record is
/// committed and published on the existing consensus path.
pub fn chainTickAt(frame: *Frame, now_realtime_ns: u64) void {
    const logic = frame.logic orelse return;
    // Chain ticking is suppressed during a non-operational own restart,
    // except the restarted host's own self-authored chain while it finalizes
    // (and the driver's drive filter keeps every survivor chain out).
    if (backgroundSuppressed(frame) and !logic.restartOwnChainDrivable()) return;
    const own = ownHost(frame);
    if (own >= logic.states.len) return;

    const planned = logic.onChainTick(now_realtime_ns) catch |err| {
        switch (err) {
            error.Backpressured => {},
            else => frame.logger.logger.err("capture chain planning failed", .{
                .ring_idx = frame.ring_idx,
                .index_idx = frame.index_idx,
                .err = @errorName(err),
            }),
        }
        return;
    } orelse return;
    commitPlans(frame, own, planned.slice());
    answerReady(frame);
    syncClientReadiness(frame);
}

/// The production chain pass: reads the realtime clock once, matching the
/// absolute due times stored in the replay queue.
pub fn chainTick(frame: *Frame) void {
    chainTickAt(frame, resources.nowRealtimeNs());
}

/// One pass of the compensation ticker: the driver looks at the replay queue's
/// head and plans at most one record for it. Without the consensus driver there
/// is no log to record into, so the pass is empty.
///
/// The record's buffers belong to the controller's op-buffer pool, and
/// `commitMutation` takes them: a plan the driver returns is always committed.
pub fn compensationTick(frame: *Frame) void {
    // A soft drain starts no new compensation work: do not even read or plan
    // from the replay queue head, and send no CompensationRequest to the front.
    if (frame.soft_draining) return;
    if (backgroundSuppressed(frame)) return;
    const logic = frame.logic orelse return;
    const host = wheelHost(frame);

    const head = frame.peekDueHead(host) catch |err| {
        logWheelError(frame, err);
        return;
    } orelse return;

    const conn: consensus_driver.WheelConn = if (suitableConn(frame, head.compensator_id))
        .suitable
    else if (freeAddress(frame, head.compensator_id)) |addr_idx|
        .{ .free_addr = addr_idx }
    else
        .unavailable;

    const planned = logic.onWheelTicker(host, head, conn) catch |err| {
        logWheelError(frame, err);
        return;
    } orelse return;

    commitPlans(frame, host, planned.slice());
    switch (conn) {
        .free_addr => |addr_idx| requestAddress(frame, head.compensator_id, addr_idx),
        else => {},
    }
    answerReady(frame);
}

fn logWheelError(frame: *Frame, err: consensus_driver.PlanError) void {
    switch (err) {
        error.Backpressured => {},
        else => frame.logger.logger.err("wheel ticker planning failed", .{
            .ring_idx = frame.ring_idx,
            .err = @errorName(err),
        }),
    }
}

/// The index's own host slot: the log its thread authors into.
fn ownHost(frame: *const Frame) u8 {
    return @intCast(frame.ctrl.cfg.host_index);
}

/// The log the ticker works on: the index's own host slot.
fn wheelHost(frame: *const Frame) u8 {
    return ownHost(frame);
}

/// Whether a name has a connection the policy allows: green, yellow, or red
/// under `ignore_red`.
pub fn suitableConn(frame: *Frame, compensator_id: u16) bool {
    const pool = frame.pool orelse return false;
    const endpoint = clientEndpoint(frame, compensator_id) orelse return false;
    const now = zigring.monotonicNs();

    for (pool.conns) |*conn| {
        if (!conn.live) continue;
        if (conn.compensator_id != compensator_id) continue;
        switch (conn.levelAt(frame.ctrl.cfg, endpoint.yellow, endpoint.red, now)) {
            .green, .yellow => return true,
            .red => if (endpoint.backpressure == .ignore_red) return true,
        }
    }
    return false;
}

/// The first address of the name's `conns` list with no connection yet, in the
/// config's order.
pub fn freeAddress(frame: *Frame, compensator_id: u16) ?u8 {
    const pool = frame.pool orelse return null;
    const endpoint = clientEndpoint(frame, compensator_id) orelse return null;

    var idx: usize = 0;
    while (idx < endpoint.addrs.len) : (idx += 1) {
        const addr_idx: u8 = @intCast(idx);
        if (pool.findKey(compensator_id, addr_idx) == null) return addr_idx;
    }
    return null;
}

/// Asks the front for one dial of one address. The request follows the delay
/// record, and a refused slot or ring only means the ticker asks again after
/// that record applies.
pub fn requestAddress(frame: *Frame, compensator_id: u16, addr_idx: u8) void {
    const pool = frame.pool orelse return;

    const slot_idx = frame.ctrl.cross_slots.acquire() catch return;
    frame.ctrl.cross_slots.at(slot_idx).* = .{ .CompensationRequest = .{
        .compensator_id = compensator_id,
        .index_idx = frame.index_idx,
        .addr_idx = addr_idx,
    } };

    frame.ring.ring.pushMsgRingFd(
        frame.ctrl.rings[0].ring.fd,
        messages.CrossTaskMessageIdx,
        slot_idx,
        .{},
    ) catch |err| {
        frame.ctrl.cross_slots.release(slot_idx);
        if (err != error.RingFull) {
            frame.logger.logger.warn("compensation request could not be posted", .{
                .ring_idx = frame.ring_idx,
                .compensator_id = compensator_id,
                .addr_idx = addr_idx,
                .err = @errorName(err),
            });
        }
        return;
    };
    // A direct push moves this ring's SQ tail past the stream window's cursors.
    frame.ring.ring.streamedSQ(&frame.ring.sqstream);

    pool.notePending(compensator_id, addr_idx);
    frame.logger.logger.info("compensation address requested", .{
        .ring_idx = frame.ring_idx,
        .compensator_id = compensator_id,
        .addr_idx = addr_idx,
    });
}

/// Tells the process that this index has stopped.
///
/// The report goes to the init ring, the same place the front and the elephants
/// report to, so the process counts every thread of the shard itself and no
/// front has to relay a child's stop. The only direct push left on an index
/// ring (`designs/wal-impl.md` §6): a shutdown report has no stream state of its
/// own, and `MSG_RING` leaves the stream window's cursors alone, so the two
/// submission paths cannot diverge here. The WAL never takes this route.
pub fn reportDone(ctrl: *resources.Controller, ring: *resources.RingStuff, ring_idx: u16) void {
    while (true) {
        ring.ring.pushMsgRingFd(ctrl.init_ring.ring.fd, messages.ShutdownDoneIdx, ring_idx, .{}) catch |err| switch (err) {
            error.RingFull => {
                std.atomic.spinLoopHint();
                continue;
            },
            error.Unexpected => {},
        };
        // The thread exits right after the report, so the closes and
        // cancels the drain left in the SQ must go out here or not at all.
        ring.submitPending();
        return;
    }
}

/// The records the end-to-end test writes, each one a `create` op's payload.
///
/// One record per buffer: `framedLen(494) == 16 + 2 + 494 == 512`, so every
/// record ends on a buffer boundary and none is left in the live tail, which a
/// plain-mode close does not flush (§2: a record is durable once its buffer's
/// flush completes, and only filled buffers are flushed).
pub const e2e_records: usize = 6;
pub const e2e_op_len: usize = 494;
pub const e2e_tag: u128 = 0x2000;

/// The config every Stage E test starts from: one front, one index, a plain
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
        // The snapshot and replay tests carry payloads far above the shipped
        // session cap; a test that exercises the cap sets its own value.
        .session_max_bytes = config.bytes(8 * 1024 * 1024),
        .max_client_conns = 4,
        .accept_backlog = 8,
        .pending_handoffs = 4,
    };
}

/// The fixture's config with an acknowledgement deadline far beyond any test:
/// only the tests that force a deadline themselves should ever see a resend.
pub fn testConfigLongAck(dir: []const u8) !config.Config {
    var cfg = try testConfig(dir, 1, 0, .{});
    cfg.compensation_ack_timeout = config.milliseconds(60_000);
    return cfg;
}

pub fn testFrame(
    ctrl: *resources.Controller,
    ring_idx: u16,
    logger: *resources.LoggerStuff,
    data_sets: []state.IndexState,
) Frame {
    return .{
        .ctrl = ctrl,
        .ring = &ctrl.rings[ring_idx],
        .logger = logger,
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

/// Spins until `ring` holds at least `want` completions or the deadline passes.
pub fn waitCqAtLeast(ring: *zigring.Ring, want: u32, timeout_ns: u64) !void {
    const deadline = zigring.monotonicNs() + timeout_ns;
    while (ring.cq_tail.* -% ring.cq_head.* < want) {
        if (zigring.monotonicNs() >= deadline) return error.CqeTimeout;
        std.atomic.spinLoopHint();
    }
}

/// Pushes `count` payload-less completions from ring 0 into ring 1, retrying a
/// full submission queue the way a producer does.
pub fn postQuietCompletions(ctrl: *resources.Controller, count: u32) !void {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        while (true) {
            ctrl.rings[0].ring.pushMsgRingFd(
                ctrl.rings[1].ring.fd,
                messages.StartWorkIdx,
                i,
                .{},
            ) catch |err| switch (err) {
                error.RingFull => {
                    std.atomic.spinLoopHint();
                    continue;
                },
                error.Unexpected => {},
            };
            break;
        }
    }
}

/// Whether `fd` reports end of stream within a short deadline. A live
/// connection leaves the poll waiting, so a test that expects the close can
/// never hang on it.
pub fn readsEndOfStream(fd: posix.fd_t) !bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&fds, 2000) == 0) return false;
    var byte: [1]u8 = undefined;
    return try posix.read(fd, &byte) == 0;
}

/// The same drain over another frame: the restart test drives a data set it
/// loaded from a dump, on the fixture's ring and connection pool.
pub fn driveFrame(frame: *Frame, deadline_ns: u64) void {
    const quiet_ns: u64 = 50 * std.time.ns_per_ms;
    var last_progress = zigring.monotonicNs();
    while (zigring.monotonicNs() < deadline_ns) {
        var popped = false;
        while (frame.ring.ring.popCQE()) |cqe| {
            popped = true;
            stepCQE(frame, cqe);
        }
        pumpPairWriters(frame);
        drainClientConns(frame);
        const now = zigring.monotonicNs();
        if (popped) {
            last_progress = now;
        } else if (now -| last_progress >= quiet_ns) {
            return;
        }
        std.atomic.spinLoopHint();
    }
}

fn pollFd(fd: posix.fd_t, events: i16, deadline_ns: u64) !void {
    const now = zigring.monotonicNs();
    if (now >= deadline_ns) return error.IoTimeout;
    const left_ns = deadline_ns - now;
    const left_ms: i32 = @intCast(@min(
        @divTrunc(left_ns, std.time.ns_per_ms) + 1,
        @as(u64, std.math.maxInt(i32)),
    ));
    var fds = [1]posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    if (try posix.poll(&fds, left_ms) == 0) return error.IoTimeout;
}

fn readFdExact(fd: posix.fd_t, dst: []u8, deadline_ns: u64) !void {
    var got: usize = 0;
    while (got < dst.len) {
        const rc = std.os.linux.read(fd, dst[got..].ptr, dst.len - got);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.EndOfStream;
                got += rc;
            },
            .AGAIN => try pollFd(fd, posix.POLL.IN, deadline_ns),
            .INTR => {},
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

/// Reads one whole answer frame from `fd` and returns its body length. The
/// declared length is read directly: a one-byte frame is legal, and the codec
/// only answers for it once the op byte is in hand.
pub fn readAnswer(fd: posix.fd_t, body: []u8, deadline_ns: u64) !usize {
    var prefix: [client_protocol.FRAME_PREFIX]u8 = undefined;
    try readFdExact(fd, &prefix, deadline_ns);
    const length = std.mem.readInt(u16, &prefix, .little);
    if (length > body.len) return error.AnswerTooLong;
    try readFdExact(fd, body[0..length], deadline_ns);
    return length;
}

/// One index ring fed by a synthetic process ring, for the shutdown-demand
/// tests: the demand arrives exactly as `main.shutdown` sends it.
pub const DemandFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    logger: *resources.LoggerStuff = undefined,
    sets: [1]state.IndexState = undefined,
    frame: Frame = undefined,

    pub fn init(self: *DemandFixture, dir: []const u8) !void {
        self.cfg = try testConfig(dir, 1, 0, .{});
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        try self.ctrl.initRing(0, 1);
        try self.ctrl.initRing(1, 1);
        self.logger = try self.ctrl.getLogger(1);
        for (&self.sets) |*st| try self.ctrl.initIndexState(st);
        self.frame = testFrame(&self.ctrl, 1, self.logger, &self.sets);
    }

    pub fn deinit(self: *DemandFixture) void {
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        dropTestLogger(&self.ctrl, self.logger);
        self.ctrl.rings[1].deinit();
        self.ctrl.rings[0].deinit();
        self.ctrl.deinit();
    }

    /// One live session in the index's own data set, so a soft drain has
    /// something to wait for.
    pub fn openSession(self: *DemandFixture) !void {
        _ = try self.ctrl.applyIndexOp(&self.sets[0], .{ .create = .{
            .compensator = "marker",
            .payload = "demand",
        } });
    }

    /// Pushes one demand into the index ring and steps its completion through
    /// the ordinary dispatch, as the service loop would.
    pub fn demand(self: *DemandFixture, res: u32) !void {
        try self.ctrl.rings[0].ring.pushMsgRingFd(
            self.ctrl.rings[1].ring.fd,
            messages.ShutdownDemandIdx,
            res,
            .{},
        );
        const cqe = cqeBefore(&self.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.ShutdownDemandCqeTimeout;
        try std.testing.expectEqual(messages.ShutdownDemandIdx, cqe.taskIdx());
        stepCQE(&self.frame, cqe);
    }
};

/// Tears a synthetic window down without an elephant: the new writer is the
/// caller's, the pair's writer stays registered.
pub fn dropWindow(frame: *Frame) void {
    if (frame.snap.window) |*window| {
        drainWriterQuiet(frame, window.new);
        std.debug.assert(window.new.isQuiet());
        frame.ctrl.closeWalWrite(null, window.new);
        window.pending.deinit(frame.ctrl.allocator);
        frame.snap.window = null;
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

// ============================================================================
// Stage J: the end-to-end gate and the PMEM-shape crash matrix
// ============================================================================

/// Steps the thread's own completions until `writer` has no flush in flight and
/// none parked: the standalone pair writer's version of the window drain.
pub fn drainWriterQuiet(frame: *Frame, writer: *wal.WalWriteFile) void {
    while (true) {
        if (!writer.flush_in_flight) {
            pumpWalFlush(frame, writer);
            if (writer.isQuiet()) return;
        }
        if (frame.ring.ring.popCQE()) |cqe| {
            stepCQE(frame, cqe);
            continue;
        }
        frame.ring.ring.park();
    }
}

/// Asserts `actual` carries exactly the sessions `expected` does, field by
/// field: the shape the snapshot-equality assertion needs.
pub fn expectSameSessions(expected: *state.IndexState, actual: *state.IndexState) !void {
    try std.testing.expectEqual(expected.sessions.count(), actual.sessions.count());
    var it = expected.sessions.iterator();
    while (it.next()) |bucket| {
        const want = bucket.val;
        const got = actual.sessions.get(bucket.key) orelse return error.MissingSession;
        try std.testing.expectEqual(want.data.original_id, got.data.original_id);
        try std.testing.expectEqual(want.data.retry_count, got.data.retry_count);
        try std.testing.expectEqualStrings(want.data.compensator, got.data.compensator);
        try std.testing.expectEqualSlices(
            u8,
            want.data.data.backing[0..want.data.data.len],
            got.data.data.backing[0..got.data.data.len],
        );
    }
}

/// One 494-byte op frames to exactly one 512-byte buffer, so every record the
/// J2 chains write fills and flushes immediately.
const j2_op_len: usize = 494;

pub fn j2Op(state_idx: u128) [j2_op_len]u8 {
    var op: [j2_op_len]u8 = undefined;
    const seed: usize = @truncate(state_idx);
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% seed *% 7 +% 3);
    return op;
}

pub fn j2Area(ctrl: *resources.Controller, area_idx: usize) wal.Area {
    const start = area_idx * ctrl.wal_area_stride;
    return wal.Area.init(
        ctrl.wal_battery.?[start..][0..ctrl.wal_area_stride],
        ctrl.cfg.wal.buffers(),
        ctrl.cfg.wal.lba(),
    );
}

/// Builds a data set by applying one `create` per state, in order.
pub fn j2State(ctrl: *resources.Controller, states: []const u128) !state.IndexState {
    var st: state.IndexState = undefined;
    try ctrl.initIndexState(&st);
    errdefer ctrl.deinitIndexState(&st);
    for (states) |s| {
        st.state = s;
        var op = j2Op(s);
        _ = try ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = &op } });
    }
    return st;
}

pub const J2Row = enum { create_to_mark, mark_to_commit, commit_to_copy, mid_copy, copy_to_clear, post_swap };

/// A two-host cluster config: the transport is live and the own peer slot is
/// empty.
fn clusterTestConfig(dir: []const u8) !config.Config {
    var cfg = try testConfig(dir, 2, 0, .{});
    cfg.cluster = .{
        .peer_port = 7001,
        .peers = &[_][]const u8{ "", "127.0.0.1" },
    };
    return cfg;
}

/// The Stage F fixture: a live transport, one index ring and one link entry.
pub const LinkFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    logger: *resources.LoggerStuff = undefined,
    sets: [2]state.IndexState = undefined,
    frame: Frame = undefined,

    pub fn init(self: *LinkFixture, dir: []const u8) !void {
        try self.initOnPort(dir, 7001);
    }

    pub fn initOnPort(self: *LinkFixture, dir: []const u8, peer_port: u16) !void {
        try self.initOnPortWithIndexes(dir, peer_port, 1);
    }

    pub fn initOnPortWithIndexes(self: *LinkFixture, dir: []const u8, peer_port: u16, indexes: u16) !void {
        self.cfg = try clusterTestConfig(dir);
        self.cfg.cluster.?.peer_port = peer_port;
        self.cfg.indexes = indexes;
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        try self.ctrl.initRing(1, 1);
        self.logger = try self.ctrl.getLogger(1);
        for (&self.sets) |*st| try self.ctrl.initIndexState(st);
        self.frame = testFrame(&self.ctrl, 1, self.logger, &self.sets);
        // `index.run` opens the peer gate after WAL recovery; a fixture that
        // accepts links has to open it the same way. The client gate is a
        // separate per-index flag.
        self.ctrl.setPeerAccepting(self.frame.index_idx, true);
        self.ctrl.setClientAccepting(self.frame.index_idx, true);
    }

    pub fn deinit(self: *LinkFixture) void {
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        dropTestLogger(&self.ctrl, self.logger);
        self.ctrl.rings[1].deinit();
        self.ctrl.deinit();
    }

    pub fn entry(self: *LinkFixture) !*cluster_transport.LinkEntry {
        return self.ctrl.link_tables[0].acquire(1, 0);
    }
};

pub fn readExact(fd: posix.fd_t, dst: []u8) !void {
    var got: usize = 0;
    while (got < dst.len) {
        const n = try posix.read(fd, dst[got..]);
        if (n == 0) return error.EndOfStream;
        got += n;
    }
}

pub fn writeExact(fd: posix.fd_t, src: []const u8) !void {
    var written: usize = 0;
    while (written < src.len) {
        const rc = std.os.linux.write(fd, src[written..].ptr, src.len - written);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.WriteFailed;
        written += rc;
    }
}

const DialWait = struct {
    entry: *cluster_transport.LinkEntry,
    step: enum { greeted, up, retry },

    fn ready(self: DialWait) bool {
        return switch (self.step) {
            .greeted => self.entry.greet_task != null,
            .up => self.entry.state == .up,
            .retry => self.entry.retry_task != null,
        };
    }
};

pub fn pumpDial(frame: *Frame, wait: DialWait, deadline_ns: u64) void {
    while (zigring.monotonicNs() < deadline_ns) {
        if (wait.ready()) return;
        if (frame.ring.ring.popCQE()) |cqe| {
            stepCQE(frame, cqe);
            continue;
        }
        std.atomic.spinLoopHint();
    }
}

/// Whether the descriptor has already been closed: the kernel answer the
/// teardown tests use to prove a close landed.
pub fn fdClosed(fd: posix.fd_t) bool {
    return std.os.linux.errno(std.os.linux.fcntl(fd, std.os.linux.F.GETFD, 0)) == .BADF;
}

/// The consensus half of the index fixture: two log replicas, the driver that
/// authors into this thread's own one, and the client pool the recording path
/// answers through.
pub const ReplicaFixture = struct {
    tmp: std.testing.TmpDir = undefined,
    dir: []u8 = &.{},
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    logger: *resources.LoggerStuff = undefined,
    consensus: resources.Controller.Consensus = undefined,
    sets: [2]state.IndexState = undefined,
    pointers: [2]*state.IndexState = undefined,
    logic: consensus_driver.IndexLogic = undefined,
    frame: Frame = undefined,

    /// `own` is the host slot this replica authors into; the other slot is the
    /// foreign log it replicates. The link table refuses a link to the own
    /// slot, which is why the two peers of a pair pick different slots.
    pub fn init(self: *ReplicaFixture, own: u16) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(
            std.testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        self.cfg = try clusterTestConfig(self.dir);
        self.cfg.host_index = own;
        if (own != 0) self.cfg.cluster.?.peers = &mirror_peers;

        try self.ctrl.init(std.testing.allocator, &self.cfg);
        try self.ctrl.initRing(1, 1);
        self.logger = try self.ctrl.getLogger(1);

        for (&self.sets, 0..) |*st, idx| {
            try self.ctrl.initIndexState(st);
            self.pointers[idx] = st;
        }
        self.consensus = try self.ctrl.initConsensus(self.cfg.wal.hosts(), self.cfg.ring_ops_exponent);
        self.logic = consensus_driver.IndexLogic.init(&self.ctrl, &self.consensus, &self.pointers, 0);

        self.frame = testFrame(&self.ctrl, 1, self.logger, &self.sets);
        self.frame.logs = self.consensus.logs;
        self.frame.logic = &self.logic;
        self.logic.attachWalContext(&self.frame.snap, &self.ctrl.rings[1], &self.logger.logger, 1);
        try self.ctrl.initClientPool(self.frame.index_idx);
        self.frame.pool = self.ctrl.clientPool(self.frame.index_idx);
        self.ctrl.setClientAccepting(self.frame.index_idx, true);
        self.ctrl.setPeerAccepting(self.frame.index_idx, true);
    }

    pub fn deinit(self: *ReplicaFixture) void {
        self.frame.deinitCatchUp();
        self.logic.deinitIsolation();
        self.ctrl.deinitConsensus(&self.consensus);
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        dropTestLogger(&self.ctrl, self.logger);
        self.ctrl.rings[1].deinit();
        self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    /// Installs a link to `peer` over `fds[0]`. The test reads the frames from
    /// `fds[1]`, which is exactly what a socket peer would do.
    pub fn attach(self: *ReplicaFixture, peer: u8, fds: [2]posix.fd_t) !*cluster_transport.LinkEntry {
        const entry = try self.ctrl.link_tables[0].acquire(peer, self.frame.index_idx);
        entry.fd = res_handle.adopt(fds[0]);
        entry.state = .up;
        entry.markUp(zigring.monotonicNs());
        return entry;
    }
};

const mirror_peers = [_][]const u8{ "127.0.0.1", "" };

/// Spins until every send buffer of `entry` is free: the frames a publish
/// submitted have left the process, so the peer end can be read.
pub fn pumpSends(frame: *Frame, entry: *cluster_transport.LinkEntry, deadline_ns: u64) bool {
    while (zigring.monotonicNs() < deadline_ns) {
        var busy = false;
        var seq: u16 = 0;
        while (seq < entry.inflight) : (seq += 1) busy = busy or entry.sendBusy(seq);
        if (!busy) return true;
        if (frame.ring.ring.popCQE()) |cqe| {
            stepCQE(frame, cqe);
            continue;
        }
        std.atomic.spinLoopHint();
    }
    return false;
}

/// Reads one whole frame the fixture's link put on its socket peer.
pub fn readFrame(fd: posix.fd_t, dst: []u8) !usize {
    var got: usize = 0;
    while (got < 4) {
        const n = try posix.read(fd, dst[got..4]);
        if (n == 0) return error.EndOfStream;
        got += n;
    }
    const len: usize = std.mem.readInt(u16, dst[2..4], .little);
    while (got < len) {
        const n = try posix.read(fd, dst[got..len]);
        if (n == 0) return error.EndOfStream;
        got += n;
    }
    return len;
}

/// The parts of one answer frame a session test asserts on, copied out of the
/// borrowed decode.
pub const AnswerView = struct {
    op: client_protocol.Op,
    code: ?client_protocol.Code = null,
    session_id: u128 = 0,
    correlation_id: u64 = 0,
};

/// The parts of one delivery frame a test asserts on, copied out of the borrowed
/// decode.
pub const DeliveryView = struct {
    session_id: u128 = 0,
    head: ?client_protocol.Head = null,
    seq_id: u64 = 0,
    final: bool = false,
    payload: [client_protocol.FRAME_CAP]u8 = undefined,
    payload_len: usize = 0,

    pub fn payloadBytes(self: *const DeliveryView) []const u8 {
        return self.payload[0..self.payload_len];
    }
};

/// Ages the queue head: its due time lies in the past, as it does once the
/// deadline has passed. The blob is moved, not decoded and not re-encoded.
pub fn ageQueueHead(queue: *replay_queue.ReplayQueue) !void {
    const blob = (try queue.pop()) orelse return error.EmptyQueue;
    defer queue.allocator.free(blob);
    std.mem.writeInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], 1, .little);
    try queue.push(blob);
}

comptime {
    if (@import("builtin").is_test) {
        @import("index_test.zig").run(@This());
    }
}
