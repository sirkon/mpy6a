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
const state = @import("state.zig");
const binary = @import("binary.zig");
const wal = @import("wal.zig");
const replay_queue = @import("replay_queue.zig");
const cross_task = @import("cross_task.zig");
const slots = @import("slots.zig");
const snapshot = @import("snapshot.zig");
const cluster_transport = @import("cluster_transport.zig");
const consensus_driver = @import("consensus_driver.zig");
const client_protocol = @import("client_protocol.zig");

/// The most completions one loop pass drains before publishing the window. It
/// bounds the pass so a busy ring never starves the steps that follow it.
const queue_batch_k: u32 = 64;

/// The index service loop's frame: the state the per-CQE drain, the tick pass
/// and the snapshot dispatch share. It lives in `run`'s frame; tests drive the
/// same functions with synthetic states.
const Frame = struct {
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
    stream_io: wal.FileReadProcess.Io,
    /// The consensus driver, once `run` has wired it. Without it no record can
    /// be authored, so the wheel ticker has nothing to plan.
    logic: ?*consensus_driver.IndexLogic = null,
    /// This index's client connections: the dense pool whose slot numbers are
    /// the ring's fixed-file table indices. Null for a frame that never takes a
    /// client connection.
    pool: ?*resources.ClientPool = null,
    /// Set when one of this log's records has applied: the ticker looks at the
    /// next head at once instead of waiting for the periodic tick.
    wheel_due: bool = false,
    soft_draining: bool = false,
    /// Set by a hard shutdown demand: the loop leaves on its next pass, after
    /// `teardownLinks` and the report, whatever sessions are still open.
    stopping: bool = false,
    /// Set once the drain closed every link (§3.7). A hand-over that races the
    /// shutdown is then closed instead of greeted.
    links_closed: bool = false,
    /// The snapshot procedure's policy state.
    snap: snapshot.State = .{},

    fn host(self: *Frame) snapshot.Host {
        return .{
            .ctrl = self.ctrl,
            .ring = self.ring,
            .log = &self.logger.logger,
            .ring_idx = self.ring_idx,
            .index_idx = self.index_idx,
            .data_sets = self.data_sets,
            .logs = self.logs,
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

    // The thread's completion dispatch: its own ring's stream window and slot
    // table, where a WAL read arms its block reads (§6).
    const stream_io = wal.FileReadProcess.Io{
        .stream = &ring.sqstream,
        .slots = &ring.slots,
    };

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

    // The cold per-pair startup sequence (§7.1): adoption rule, registry,
    // snapshot, writer, bring-tail and replay. It runs before the service loop
    // and before any open of a pair; a failed pair is a startup fatality. The
    // snapshot's consensus sections land in this thread's log replicas.
    for (0..ctrl.cfg.wal.hosts()) |host| {
        snapshot.recoverPairInto(
            ctrl,
            ring,
            log,
            role.index.inbox_idx,
            @intCast(host),
            &data_sets[host],
            consensus.logs,
        ) catch |err| {
            log.err("index recovery failed", .{
                .ring_idx = role.index.ring_idx,
                .host_idx = host,
                .err = @errorName(err),
            });
            std.process.exit(1);
        };
    }

    const own_state = &data_sets[ctrl.cfg.host_index];

    var frame = Frame{
        .ctrl = ctrl,
        .ring = ring,
        .logger = logger,
        .ring_idx = role.index.ring_idx,
        .index_idx = role.index.inbox_idx,
        .data_sets = data_sets,
        .logs = consensus.logs,
        .logic = &logic,
        .stream_io = stream_io,
    };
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

    snapshot.armTicker(frame.host());
    armWheelTicker(&frame);
    dialPeers(&frame);
    frame.ring.ring.streamedSQ(&frame.ring.sqstream);

    while (true) {
        // One pending push per pass: a procedure's pushes are sequential, so a
        // single op suffices (§4).
        frame.snap.retryPending(frame.host());
        pumpRetries(&frame);

        // The CQ window is drained and published before anything below can
        // submit through the same ring.
        drainWindow(&frame);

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

        // Every drain path closes the links before it reports (§3.7).
        if (frame.stopping) {
            teardownLinks(&frame);
            logic.logCounters(&logger.logger);
            reportDone(ctrl, ring, role.index.ring_idx);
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
        // still open; once it closes, the index is done. The replay queue does
        // not gate shutdown: its contents are dump-persistent state that
        // survives the restart.
        if (frame.soft_draining and own_state.sessions.count() == 0) {
            teardownLinks(&frame);
            logic.logCounters(&logger.logger);
            reportDone(ctrl, ring, role.index.ring_idx);
            return;
        }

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
fn drainWindow(frame: *Frame) void {
    var batch = frame.ring.ring.batchedCQ(queue_batch_k) orelse return;
    while (batch.popCQE()) |cqe| stepCQE(frame, cqe);
    batch.commit() catch |err| {
        frame.logger.logger.err("index CQ commit failed", .{
            .ring_idx = frame.ring_idx,
            .err = @errorName(err),
        });
        std.process.exit(1);
    };
}

/// Whether an otherwise idle pass may park the ring.
///
/// A pending snapshot push forbids parking: nothing but this thread would send
/// it, so the kernel has no reason to wake the thread that is waiting for its
/// own submission. A visible completion also keeps the pass spinning; the race
/// between this check and `park` is resolved by `io_uring_enter(GETEVENTS)`
/// itself, because the ring is always ready to take another completion.
fn mayPark(frame: *const Frame) bool {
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
fn onShutdownDemand(frame: *Frame, res: i32) void {
    switch (res) {
        messages.SoftShutdownMsgResult => {
            if (frame.soft_draining) return;
            frame.soft_draining = true;
            frame.ctrl.setAccepting(frame.index_idx, false);
            frame.logger.logger.info("index soft shutdown", .{ .ring_idx = frame.ring_idx });
        },
        messages.HardShutdownMsgResult => {
            if (frame.stopping) return;
            frame.stopping = true;
            frame.logger.logger.info("index hard shutdown", .{ .ring_idx = frame.ring_idx });
        },
        // `MSG_RING` hands the sender's `msg_result` over verbatim, so an
        // unknown value is a vocabulary mismatch, not a stop.
        else => frame.logger.logger.warn("index ignored an unknown shutdown demand", .{
            .ring_idx = frame.ring_idx,
            .res = res,
        }),
    }
}

/// Steps one completion of the thread's own ring: the reserved control arms,
/// the snapshot tick and the tracked operations. Named so the bounded drain of
/// the swap (§3.4) reuses exactly this dispatch.
fn stepCQE(frame: *Frame, cqe: zigring.CQE) void {
    switch (cqe.taskIdx()) {
        // The launch broadcast is a no-op for an index: it ignores the socket
        // fd and keeps working off its own ring.
        messages.StartWorkIdx => {},
        // The process' shutdown demand: `res` says soft or hard. The demand is
        // the only shutdown signal an index gets.
        messages.ShutdownDemandIdx => onShutdownDemand(frame, cqe.res),
        // A cross-task slot message, receiver-released on read exactly like the
        // elephant's arm. This is the elephant→index direction: the fd reply,
        // the abandon, the completion and the terminal reply all ride it (§4).
        messages.CrossTaskMessageIdx => {
            const slot_idx: u32 = @intCast(cqe.res);
            const task = frame.ctrl.cross_slots.at(slot_idx).*;
            frame.ctrl.cross_slots.release(slot_idx);
            // The reply's `MSG_RING` was a direct push into this ring from the
            // elephant's thread, so it moved the SQ tail past the stream
            // window's cursors. Re-capture them before the pass (and any WAL
            // flush it triggers) submits through the same window (§4).
            frame.snap.resync(frame.host());
            switch (task) {
                .ClientLink => |link| onClientLink(frame, link),
                .CompensationLink => |link| onCompensationLink(frame, link),
                .CompensationLinkFailed => |failed| onCompensationLinkFailed(frame, failed),
                .PeerLink => |link| onPeerLink(frame, link),
                else => frame.snap.onReply(frame.host(), task),
            }
        },
        // The repeating snapshot ticker's own timeout completion (§1.1).
        messages.SnapshotTickIdx => frame.snap.onTick(frame.host()),
        // The repeating compensation ticker's timeout completion.
        messages.WheelTickIdx => onWheelTick(frame),
        else => {
            // A tracked operation's completion: the slot says what it was and
            // what steps it (§6). Reserved control indices and already-retired
            // slots have no context here.
            const ctx = frame.ring.slots.get(cqe.taskIdx()) orelse return;
            switch (ctx) {
                // A flush in flight: its completion reclaims the buffer and
                // advances the writer's queue — or, on a negative `res`, stops
                // the writer and the thread (§3.5).
                .wal_flush => |flush| {
                    flush.writer.flushResult(cqe);
                    // The window's completions follow both sides' frontiers:
                    // an event is durable only once the last of the two has
                    // covered it (§5).
                    frame.snap.onFlush(frame.host(), flush.writer);
                    frame.snap.onWriterFault(frame.host(), flush.writer);
                },
                // One block of a read walk: its completion delivers the records
                // and arms the next block.
                .file_read => |read| {
                    read.file_process.onCQE(frame.stream_io, cqe) catch |err| {
                        frame.logger.logger.err("wal read failed", .{
                            .ring_idx = frame.ring_idx,
                            .offset = read.offset,
                            .err = @errorName(err),
                        });
                        // A negative `res` on a WAL read is the stop's second
                        // trigger; backpressure or a refused op only stops this
                        // walk.
                        if (err == error.IO) frame.snap.onReadFault(frame.host());
                    };
                },
                .greeting_send => |greet| {
                    const entry = linkEntry(frame, greet.host_idx) orelse return;
                    onGreetingSend(frame, entry, greet.epoch, cqe);
                },
                .frame_send => |send| {
                    const entry = linkEntry(frame, send.host_idx) orelse return;
                    onFrameSendPlaced(frame, entry, send.epoch, send.record, cqe);
                },
                .frame_recv => |recv| {
                    const entry = linkEntry(frame, recv.host_idx) orelse return;
                    onFrameRecv(frame, entry, recv.epoch, cqe);
                },
                .peer_close => |close| onPeerClose(frame, close.host_idx, close.epoch, cqe),
                .pulse => |pulse| {
                    const entry = linkEntry(frame, pulse.host_idx) orelse return;
                    onPulse(frame, entry, cqe);
                },
                .predicate_timeout => |deadline| {
                    const entry = linkEntry(frame, deadline.host_idx) orelse return;
                    onPredicateTimeout(frame, entry, deadline.epoch, cqe);
                },
                .keepalive_tick => |tick| {
                    const entry = linkEntry(frame, tick.host_idx) orelse return;
                    onKeepaliveTick(frame, entry, tick.epoch, cqe);
                },
                .connect => |dial| {
                    const entry = linkEntry(frame, dial.host_idx) orelse return;
                    onConnect(frame, entry, dial.epoch, cqe);
                },
                .connect_deadline => |deadline| {
                    const entry = linkEntry(frame, deadline.host_idx) orelse return;
                    onConnectDeadline(frame, entry, deadline.epoch, cqe);
                },
                .greet_send => |send| {
                    const entry = linkEntry(frame, send.host_idx) orelse return;
                    onGreetSend(frame, entry, send.epoch, cqe);
                },
                .verdict_read => |read| {
                    const entry = linkEntry(frame, read.host_idx) orelse return;
                    onVerdictRead(frame, entry, read.epoch, cqe);
                },
                .reply_deadline => |deadline| {
                    const entry = linkEntry(frame, deadline.host_idx) orelse return;
                    onReplyDeadline(frame, entry, deadline.epoch, cqe);
                },
                .retry_timer => |retry| {
                    const entry = linkEntry(frame, retry.host_idx) orelse return;
                    onRetryTimer(frame, entry, retry.epoch, cqe);
                },
                .client_recv => |recv| onClientRecv(frame, recv.conn, cqe),
                .client_send => |send| onClientSend(frame, send.conn, cqe),
                .client_close => |close| onClientClose(frame, close.conn, cqe),
                .timeout => frame.ring.slots.del(cqe.taskIdx()),
                else => {},
            }
        },
    }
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

fn nextBackoff(current: u64) u64 {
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
fn dialPeers(frame: *Frame) void {
    const cfg = frame.ctrl.cfg;
    if (cfg.cluster == null) return;
    const own: u32 = cfg.host_index;
    const hosts = cfg.wal.hosts();
    var host: u32 = own + 1;
    while (host < hosts) : (host += 1) startDial(frame, @intCast(host));
}

fn startDial(frame: *Frame, host_idx: u8) void {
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

    entry.fd = frame.ctrl.dialTcp() catch |err| {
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

fn onConnect(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.connect_task != cqe.taskIdx()) return;
    entry.connect_task = null;
    if (entry.epoch != epoch) return;
    if (entry.state != .greeting or !entry.fd.isHeld()) return;

    cancelTask(frame, entry.connect_deadline_task);
    entry.connect_deadline_task = null;

    if (cqe.res < 0) {
        failDial(frame, entry, "connect failed");
        return;
    }

    cluster_transport.encodeGreet(.{
        .version = cluster_transport.VERSION,
        .host_idx = @intCast(frame.ctrl.cfg.host_index),
        .index_idx = frame.index_idx,
        .ring_ops_exponent = frame.ctrl.cfg.ring_ops_exponent,
        .compensators_digest = frame.ctrl.compensators_digest,
    }, &entry.greet);

    const task_idx = frame.ring.slots.add(.{ .greet_send = .{
        .host_idx = entry.host_idx,
        .epoch = entry.epoch,
    } }) catch |err| {
        failDial(frame, entry, @errorName(err));
        return;
    };
    entry.greet_task = task_idx;
    frame.ring.ring.pushSend(frame.ctrl.borrowSocket(&entry.fd), task_idx, &entry.greet, cluster_transport.GREET_LEN, .{}) catch |err| {
        frame.ring.slots.del(task_idx);
        entry.greet_task = null;
        failDial(frame, entry, @errorName(err));
    };
}

fn onConnectDeadline(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.connect_deadline_task != cqe.taskIdx()) return;
    entry.connect_deadline_task = null;
    if (entry.epoch != epoch) return;
    if (entry.state != .greeting) return;

    cancelTask(frame, entry.connect_task);
    entry.connect_task = null;
    failDial(frame, entry, "connect deadline");
}

fn onGreetSend(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.greet_task != cqe.taskIdx()) return;
    entry.greet_task = null;
    if (entry.epoch != epoch) return;
    if (entry.state != .greeting or !entry.fd.isHeld()) return;

    if (cqe.res != cluster_transport.GREET_LEN) {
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
}

fn onVerdictRead(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.verdict_task != cqe.taskIdx()) return;
    entry.verdict_task = null;
    if (entry.epoch != epoch) return;
    if (entry.state != .greeting or !entry.fd.isHeld()) return;

    if (cqe.res < 0) {
        failDial(frame, entry, "verdict read failed");
        return;
    }
    if (cqe.res == 0) {
        failDial(frame, entry, "peer closed before the verdict");
        return;
    }

    entry.verdict_filled += @intCast(cqe.res);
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

    cancelTask(frame, entry.verdict_deadline_task);
    entry.verdict_deadline_task = null;
    onVerdictComplete(frame, entry);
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
}

fn onReplyDeadline(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.verdict_deadline_task != cqe.taskIdx()) return;
    entry.verdict_deadline_task = null;
    if (entry.epoch != epoch) return;
    if (entry.state != .greeting) return;

    cancelTask(frame, entry.verdict_task);
    entry.verdict_task = null;
    failDial(frame, entry, "verdict deadline");
}

fn onRetryTimer(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.retry_task != cqe.taskIdx()) return;
    entry.retry_task = null;
    if (entry.epoch != epoch) return;
    if (entry.state != .none or entry.fd.isHeld()) return;
    startDial(frame, entry.host_idx);
}

/// Whether the front may still hand this index connections: the thread is
/// serving, not draining and its accept gate is open.
fn clientGateOpen(frame: *const Frame) bool {
    if (!frame.ctrl.accepts(frame.index_idx)) return false;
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
fn installClientConn(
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
fn onClientLink(frame: *Frame, link: @FieldType(cross_task.CrossTask, "ClientLink")) void {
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
        frame.logger.logger.warn("client link refused: the index takes no connections", .{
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
fn onCompensationLink(frame: *Frame, link: @FieldType(cross_task.CrossTask, "CompensationLink")) void {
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
        frame.logger.logger.warn("compensation link refused: the index takes no connections", .{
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
fn onCompensationLinkFailed(frame: *Frame, failed: @FieldType(cross_task.CrossTask, "CompensationLinkFailed")) void {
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
fn drainClientConns(frame: *Frame) void {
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
}

fn onClientRecv(frame: *Frame, slot: u16, cqe: zigring.CQE) void {
    frame.ring.slots.del(cqe.taskIdx());
    const pool = frame.pool orelse return;
    const conn = pool.at(slot) orelse return;
    if (conn.recv_task != cqe.taskIdx()) return;
    conn.recv_task = null;
    if (!conn.live) return;

    if (cqe.res <= 0) {
        frame.logger.logger.info("client connection ended", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .res = cqe.res,
        });
        closeClientConn(frame, pool, slot);
        return;
    }
    conn.filled += @intCast(cqe.res);
    conn.last_frame_ns = zigring.monotonicNs();
    conn.ping_sent = false;

    clientFrames(frame, pool, slot);
    armClientRecv(frame, pool, slot);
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
fn recordClientOp(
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
            if (repeat.timeout_secs == 0) {
                answerClientOp(frame, pool, slot, decoded, .bad_argument);
                return;
            }
            break :blk .{ .repeat = .{
                .session_id = repeat.session_id,
                .retry_time = repeatDue(repeat.timeout_secs),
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

    commitPlans(frame, host, plans.slice());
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
fn answerReady(frame: *Frame) void {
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
// only two things it ever writes — `park` and `close` — are records this thread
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
    const pool = frame.pool orelse return;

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

    var idx: usize = 0;
    while (idx < pool.delivery_len) : (idx += 1) {
        const delivery = pool.deliveryAt(idx) orelse break;
        switch (delivery.stage) {
            .pending => deliveryAttach(frame, pool, idx),
            .riding => deliveryStep(frame, pool, idx, now_ns),
            .failed => {
                deliverySettle(frame, pool, idx);
                break;
            },
        }
    }
}

/// Gives a pending attempt a connection to ride. No candidate means the attempt
/// parks without a delivery: a connection that never came is not an attempt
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

/// Settles a broken attempt with the record it owes: `park` with a bumped retry
/// count when the attempt had started, `close` once the attempt budget is spent,
/// and `park` without a bump when no delivery ever began (§6.4, §10).
fn deliverySettle(frame: *Frame, pool: *resources.ClientPool, idx: usize) void {
    const delivery = pool.deliveryAt(idx) orelse return;
    const session_id = delivery.session_id;
    const started = delivery.started;
    pool.removeDelivery(idx);

    const logic = frame.logic orelse return;
    const st = localSet(frame) orelse return;
    const session = st.sessions.get(session_id) orelse return;

    const delay_ns: u64 = @intCast(@max(frame.ctrl.cfg.compensation_delay.value(), 0));
    const retry_time = std.math.add(u64, resources.nowRealtimeNs(), delay_ns) catch std.math.maxInt(u64);
    const budget = frame.ctrl.cfg.compensation_max_attempts;
    const attempts: u64 = @as(u64, session.data.retry_count) + 1;
    const terminal = started and budget != 0 and attempts >= budget;

    const op: consensus_driver.LogOp = if (terminal)
        .{ .close = .{ .session_id = session_id } }
    else
        .{ .park = .{ .session_id = session_id, .retry_time = retry_time, .bump = started } };

    frame.logger.logger.warn("compensation delivery did not complete", .{
        .ring_idx = frame.ring_idx,
        .session_slice = state.sliceOf(session_id),
        .started = started,
        .attempts = attempts,
        .terminal = terminal,
    });

    const host = ownHost(frame);
    const plans = logic.onMutation(host, op) catch |err| {
        frame.logger.logger.warn("delivery settlement could not be planned", .{
            .ring_idx = frame.ring_idx,
            .err = @errorName(err),
        });
        return;
    };
    commitPlans(frame, host, plans.slice());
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
/// either parked, as abandoned, or put back for another round because it was
/// active more recently than the shard's pulse timeout.
fn tickSessionWheel(frame: *Frame, now_mono_ns: u64) void {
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

    parkExpiredSession(frame, session_id);
}

/// Parks a session the client abandoned: the due time is the author's now plus
/// the compensation delay. A delivery that had already started makes this a
/// failed attempt, so the record bumps the retry count; a session no delivery
/// ever reached — an abandoned creation — parks without it (§6.4).
fn parkExpiredSession(frame: *Frame, session_id: u128) void {
    const logic = frame.logic orelse return;
    const host = ownHost(frame);
    const delay = frame.ctrl.cfg.compensation_delay.value();
    const retry_time = std.math.add(u64, resources.nowRealtimeNs(), @as(u64, @intCast(@max(delay, 0)))) catch
        std.math.maxInt(u64);

    const plans = logic.onMutation(host, .{ .park = .{
        .session_id = session_id,
        .retry_time = retry_time,
        .bump = deliveryStarted(frame, session_id),
    } }) catch |err| {
        frame.logger.logger.warn("session park could not be planned", .{
            .ring_idx = frame.ring_idx,
            .err = @errorName(err),
        });
        return;
    };

    commitPlans(frame, host, plans.slice());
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

fn onClientSend(frame: *Frame, slot: u16, cqe: zigring.CQE) void {
    frame.ring.slots.del(cqe.taskIdx());
    const pool = frame.pool orelse return;
    const conn = pool.at(slot) orelse return;
    if (conn.send_task != cqe.taskIdx()) return;
    conn.send_task = null;
    if (!conn.live) {
        conn.send_len = 0;
        return;
    }

    if (cqe.res < 0 or @as(usize, @intCast(cqe.res)) != conn.send_len) {
        frame.logger.logger.warn("client answer did not leave whole", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .res = cqe.res,
            .expected = conn.send_len,
        });
        conn.send_len = 0;
        closeClientConn(frame, pool, slot);
        return;
    }
    conn.send_len = 0;
    if (conn.close_after_send) closeClientConn(frame, pool, slot);
}

fn onClientClose(frame: *Frame, slot: u16, cqe: zigring.CQE) void {
    frame.ring.slots.del(cqe.taskIdx());
    const pool = frame.pool orelse return;
    const conn = pool.at(slot) orelse return;
    if (!conn.closing) return;
    if (cqe.res < 0) {
        frame.logger.logger.warn("client close-direct failed", .{
            .ring_idx = frame.ring_idx,
            .slot = slot,
            .res = cqe.res,
        });
    }
    frame.ctrl.closeSocket(&conn.fd);
    pool.release(slot);
}

/// One liveness pass over the client connections (§4.3): a connection silent
/// for the shard's whole ping timeout gets a `Ping`, and one still silent after
/// another whole timeout is closed. Any valid frame resets both clocks.
fn sweepClientConns(frame: *Frame, now_ns: u64) void {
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
fn onPeerLink(frame: *Frame, link: @FieldType(cross_task.CrossTask, "PeerLink")) void {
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
    if (!frame.ctrl.accepts(frame.index_idx)) {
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
    link: @FieldType(cross_task.CrossTask, "PeerLink"),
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
    link: @FieldType(cross_task.CrossTask, "PeerLink"),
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
    link: @FieldType(cross_task.CrossTask, "PeerLink"),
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

/// The switch predicate's answer left: the candidate is closed after it, its
/// descriptor no longer owned by the entry.
fn onPulse(frame: *Frame, entry: *cluster_transport.LinkEntry, cqe: zigring.CQE) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.candidate_reply_task != cqe.taskIdx()) return;
    entry.candidate_reply_task = null;

    if (cqe.res != cluster_transport.REPLY_LEN) {
        frame.logger.logger.warn("duplicate peer link verdict did not leave whole", .{
            .ring_idx = frame.ring_idx,
            .host_idx = entry.host_idx,
            .sent = cqe.res,
        });
    }

    entry.candidate_state = .none;
    closePeerFd(frame, entry.host_idx, entry.epoch, &entry.candidate_fd);
}

/// The predicate's clock ran out: no acknowledgement means the established
/// link is dead, and the candidate takes its place (§3.4).
fn onPredicateTimeout(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.predicate_task != cqe.taskIdx()) return;
    entry.predicate_task = null;
    if (entry.epoch != epoch) return;
    if (entry.candidate_state != .parked) return;

    // The acknowledgement may have landed in this same drain, before the tick.
    if (entry.acked) {
        resolveProbe(frame, entry);
        return;
    }
    killLink(frame, entry, "pulse not acknowledged");
}

/// Arms the repeating keepalive on a link that just went `up` (§4.8). The
/// handshake itself proved the peer alive, so the first tick has an
/// acknowledgement to spend; from then on a tick sends one pulse and the next
/// tick must find its answer. The ticker keeps its slot across ticks, so only
/// its final (canceled) completion releases it.
fn armKeepalive(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    if (entry.keepalive_task != null) return;
    const cluster = frame.ctrl.cfg.cluster orelse return;

    setDeadlineSpec(&entry.keepalive_spec, cluster.keepalive_interval.value());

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
fn cancelKeepalive(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    entry.keepalive_pending = false;
    const task = entry.keepalive_task orelse return;
    entry.keepalive_task = null;
    cancelTask(frame, task);
}

/// One keepalive tick: a send error or a missing acknowledgement kills the link
/// the same way any other link death does (§3.6, §4.8).
fn onKeepaliveTick(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    const final = !cqe.hasMore();
    if (final) frame.ring.slots.del(cqe.taskIdx());

    const task = entry.keepalive_task orelse return;
    if (task != cqe.taskIdx()) return;
    if (final) {
        entry.keepalive_task = null;
        return;
    }
    if (entry.epoch != epoch) return;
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
fn sendKeepalivePulse(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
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

fn onGreetingSend(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.greeting_task != cqe.taskIdx()) return;
    entry.greeting_task = null;
    if (entry.epoch != epoch) return;

    if (cqe.res != cluster_transport.REPLY_LEN) {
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
    entry.resetConnection();
    armReceive(frame, entry);
    armKeepalive(frame, entry);
    frame.logger.logger.info("peer link up", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .index_idx = entry.index_idx,
    });
}

/// Arms the next receive: the header remainder, or the body remainder of the
/// one open reservation. The arm is gated by the undelivered backlog (§4.3).
fn armReceive(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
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

fn onFrameRecv(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.recv_task != cqe.taskIdx()) return;
    entry.recv_task = null;
    if (entry.epoch != epoch) return;

    if (cqe.res < 0) {
        killLink(frame, entry, "receive error");
        return;
    }
    if (cqe.res == 0) {
        killLink(frame, entry, "peer closed");
        return;
    }
    const got: usize = @intCast(cqe.res);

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

const DispatchResult = enum { consumed, retry, death };

/// Delivers every committed frame at the delivery cursor. A frame the control
/// plane cannot hold stays at the head and is retried next pass (§4.3).
fn drainFrames(frame: *Frame, entry: *cluster_transport.LinkEntry) void {
    while (true) {
        const bytes = entry.reorder.peekHeadCond(entry.delivered) orelse return;
        switch (dispatchFrame(frame, entry, bytes)) {
            .consumed => {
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

fn dispatchFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    bytes: []const u8,
) DispatchResult {
    const op = bytes[21];
    // The class of the op code decides the dispatcher (§3 of the transport
    // design): control frames are served here, consensus frames go to the
    // driver, and the transport class is not wired yet.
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
        // Catch-up (log tails, snapshots) is its own work stream; until it
        // lands, a transport frame waits at the delivery cursor.
        .transport => return .retry,
    }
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
        cluster_transport.OP_PARK,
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

    logic.onDecision(host, entry.host_idx, decision);
    finishBatch(frame, host);
    return .consumed;
}

/// One record a peer authored, placed on this thread's replica of the author's
/// log and voted on.
///
/// The record travels as its own log body: the body is the record's canonical
/// form, so every replica stores byte-identical bytes and the absolute due
/// times the author computed are never recomputed from a local clock. The
/// frame's op code names the kind; the body carries it as a tag and the
/// envelope of a carrier, if any.
fn onRecordFrame(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    view: cluster_transport.FrameView,
) DispatchResult {
    const logic = frame.logic orelse return .retry;
    const host = entry.host_idx;
    if (host >= logic.logs.len) return .death;
    const log = &logic.logs[host];

    // Positions are the log's own counter: a duplicate is already placed and a
    // hole means a record was missed, which only catch-up can repair.
    const pos = state.sliceOf(view.state_id);
    if (pos < log.status.tail) return .consumed;
    if (pos != log.status.tail) {
        frame.logger.logger.warn("consensus record gap", .{
            .ring_idx = frame.ring_idx,
            .host_idx = host,
            .position = pos,
            .tail = log.status.tail,
        });
        return .consumed;
    }
    if (!log.canAccept()) return .retry;
    if (logic.logs.len > max_frontier) return .death;

    // The slice the author says this record depends on is the missing-record
    // detector: a mismatch means this replica's copy of the log diverged from
    // the author's, which no later envelope can repair.
    if (pos > 1) {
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

    const pushed = log.pushSlot();
    log.entry(pushed.pos).* = .{
        .slice = view.state_id,
        .body = buffer[0..view.payload.len],
        .kind = consensus_driver.tagOf(decoded.op),
    };

    // The verdict of this replica is its vote. `Nop` and `Base` are decided by
    // their type on every replica, so nobody votes on them and their slot never
    // waits for an envelope.
    switch (decoded.op) {
        .nop, .base => {
            pushed.slot.decide(.committed);
            log.noteDecided(pushed.pos);
        },
        else => sendDecision(frame, entry, view.state_id, voteOnRecord(logic, host, pos, decoded.op)),
    }

    if (decoded.envelope) |envelope| logic.onEnvelope(host, envelope);
    finishBatch(frame, host);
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
/// log applying wakes the wheel ticker without waiting for the next tick
/// (§7.3 of the compensation queue).
fn finishBatch(frame: *Frame, host: u8) void {
    const logic = frame.logic orelse return;
    if (host >= logic.logs.len) return;
    const log = &logic.logs[host];

    // A replica of a foreign log only applies what the author's envelopes
    // decided, and advances its own status ring with the applied prefix: the
    // carrier of that log belongs to its author alone.
    if (host != ownHost(frame)) {
        logic.applyBatch(host) catch |err| {
            frame.logger.logger.err("foreign consensus batch could not apply", .{
                .ring_idx = frame.ring_idx,
                .host_idx = host,
                .err = @errorName(err),
            });
            return;
        };
        if (log.applied_head >= log.status.head) {
            log.cover(@intCast(log.applied_head - log.status.head + 1));
        }
        answerReady(frame);
        return;
    }

    const before = log.applied_head;
    ensureSuccessor(frame, host);
    const carrier = logic.onBatchEnd(host) catch |err| {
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
        commitPlans(frame, host, &plans);
    }
    // A decision that applied this thread's own record is what frees the
    // client's answer; `recordClientOp` answers the dev path itself.
    answerReady(frame);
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
    commitPlans(frame, host, plans.slice());
}

/// Writes every planned record of one log and hands it to the peer links.
///
/// The links that take the record are counted before the commit, because the
/// verdict's hopes must match the frames actually submitted; a link whose send
/// fails or is refused loses its hope through `onLostTask`, so the position can
/// still reach its quorum without it.
fn commitPlans(frame: *Frame, host: u8, plans: []const consensus_driver.Plan) void {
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

    logic.commitMutation(plans, placed);
    for (plans) |plan| publish(frame, host, plan, links);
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
        .park => cluster_transport.OP_PARK,
    };
}

/// Encodes one frame into a free send buffer and submits it. `seq_abs` advances
/// only after a successful submit, so a local `RingFull` leaves no hole (§4.2).
fn sendFrame(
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

fn onFrameSend(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    cqe: zigring.CQE,
) void {
    onFrameSendPlaced(frame, entry, epoch, null, cqe);
}

/// One send completion. A frame that carried a consensus record settles that
/// record's delivery hope: a completed send is not a vote, and a failed one is
/// a task the position can no longer count on (§2.2 of the driver design).
fn onFrameSendPlaced(
    frame: *Frame,
    entry: *cluster_transport.LinkEntry,
    epoch: u32,
    placed: ?slots.PlacedRecord,
    cqe: zigring.CQE,
) void {
    frame.ring.slots.del(cqe.taskIdx());
    if (entry.epoch != epoch) return;

    const seq = entry.findSendTask(cqe.taskIdx()) orelse return;
    entry.send_task[seq] = null;
    entry.setSendBusy(seq, false);

    const buf = entry.sendBuffer(seq);
    const len: i32 = std.mem.readInt(u16, buf[2..4], .little);
    if (cqe.res != len) {
        if (placed) |record| {
            if (frame.logic) |logic| logic.onLostTask(record.host, record.position, entry.host_idx);
        }
        killLink(frame, entry, "frame send failed");
        return;
    }
    if (placed) |record| {
        if (frame.logic) |logic| logic.onSendDone(record.host, record.position);
    }
}

/// Retries every link's undelivered head once per loop pass.
fn drainLinks(frame: *Frame) void {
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
fn teardownLinks(frame: *Frame) void {
    closeLinks(frame);
    closeClientConns(frame);
    drainFinalCQ(frame);
}

fn closeLinks(frame: *Frame) void {
    frame.links_closed = true;
    const table = linkTable(frame) orelse return;

    for (table.entries) |maybe| {
        const entry = maybe orelse continue;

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
    frame.logger.logger.warn("peer link died", .{
        .ring_idx = frame.ring_idx,
        .host_idx = entry.host_idx,
        .reason = reason,
    });
    cancelKeepalive(frame, entry);
    if (entry.candidate_state == .parked) {
        promoteCandidate(frame, entry, reason);
        return;
    }
    closeEntryFd(frame, entry);
    entry.state = .none;
    entry.resetConnection();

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

fn onPeerClose(frame: *Frame, host_idx: u8, epoch: u32, cqe: zigring.CQE) void {
    frame.ring.slots.del(cqe.taskIdx());
    frame.logger.logger.debug("peer link closed", .{
        .ring_idx = frame.ring_idx,
        .host_idx = host_idx,
        .epoch = epoch,
    });
}

/// Steps the armed continuation outside the CQ window (§5, D1). A reply only
/// records the continuation; the pump is the sole reader that finishes it, and
/// it never runs while a window holds an uncommitted cursor.
fn drainPump(frame: *Frame) void {
    while (frame.snap.drainPending()) {
        if (frame.snap.drainQuiet()) {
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
fn pumpWindow(frame: *Frame) void {
    while (true) {
        if (frame.snap.drainPending()) {
            drainPump(frame);
            continue;
        }
        if (frame.snap.drainQuiet()) return;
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
fn recordFits(lba: u32, op_len: usize) bool {
    return wal.framedLen(op_len) <= lba;
}

/// The compensation ticker's period: the head's due time is the only thing a
/// tick decides, so it is fixed rather than a config key.
const wheel_tick_ns: i64 = 500 * std.time.ns_per_ms;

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
}

/// One period of the 500 ms ticker: the connection and session liveness
/// sweeps, then one pass of the compensation ticker.
fn onWheelTick(frame: *Frame) void {
    const now = zigring.monotonicNs();
    sweepClientConns(frame, now);
    tickSessionWheel(frame, now);
    compensationTick(frame);
}

/// The ticker pass an applied record triggers: the queue head changed, so it is
/// examined at once instead of at the next period (§7.3). The liveness sweeps
/// stay with the period.
fn onWheelDue(frame: *Frame) void {
    compensationTick(frame);
}

/// One pass of the compensation ticker: the driver looks at the replay queue's
/// head and plans at most one record for it. Without the consensus driver there
/// is no log to record into, so the pass is empty.
///
/// The record's buffers belong to the controller's op-buffer pool, and
/// `commitMutation` takes them: a plan the driver returns is always committed.
fn compensationTick(frame: *Frame) void {
    const logic = frame.logic orelse return;

    var view = WheelView{ .frame = frame };
    const planned = logic.onWheelTicker(wheelHost(frame), view.ticker()) catch |err| {
        switch (err) {
            error.Backpressured => {},
            else => frame.logger.logger.err("wheel ticker planning failed", .{
                .ring_idx = frame.ring_idx,
                .err = @errorName(err),
            }),
        }
        return;
    };
    const plans = planned orelse return;
    commitPlans(frame, wheelHost(frame), plans.slice());
    answerReady(frame);
}

/// The index's own host slot: the log its thread authors into.
fn ownHost(frame: *const Frame) u8 {
    return @intCast(frame.ctrl.cfg.host_index);
}

/// The log the ticker works on: the index's own host slot.
fn wheelHost(frame: *const Frame) u8 {
    return ownHost(frame);
}

/// The ticker's view of the connection pool: which name has a usable
/// connection, which address of a name is still unclaimed, and how to ask the
/// front for one (§7.5).
const WheelView = struct {
    frame: *Frame,

    fn ticker(self: *WheelView) consensus_driver.TickerView {
        return .{
            .ctx = self,
            .has_suitable = hasSuitable,
            .free_addr = freeAddr,
            .request_addr = requestAddr,
        };
    }

    fn hasSuitable(ctx: *anyopaque, compensator_id: u16) bool {
        const self: *WheelView = @ptrCast(@alignCast(ctx));
        return suitableConn(self.frame, compensator_id);
    }

    fn freeAddr(ctx: *anyopaque, compensator_id: u16) ?u8 {
        const self: *WheelView = @ptrCast(@alignCast(ctx));
        return freeAddress(self.frame, compensator_id);
    }

    fn requestAddr(ctx: *anyopaque, compensator_id: u16, addr_idx: u8) void {
        const self: *WheelView = @ptrCast(@alignCast(ctx));
        requestAddress(self.frame, compensator_id, addr_idx);
    }
};

/// Whether a name has a connection the policy allows: green, yellow, or red
/// under `ignore_red`.
fn suitableConn(frame: *Frame, compensator_id: u16) bool {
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
fn freeAddress(frame: *Frame, compensator_id: u16) ?u8 {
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
fn requestAddress(frame: *Frame, compensator_id: u16, addr_idx: u8) void {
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
fn reportDone(ctrl: *resources.Controller, ring: *resources.RingStuff, ring_idx: u16) void {
    while (true) {
        if (ring.ring.pushMsgRingFd(ctrl.init_ring.ring.fd, messages.ShutdownDoneIdx, ring_idx, .{})) |_| {
            // The thread exits right after the report, so the closes and
            // cancels the drain left in the SQ must go out here or not at all.
            ring.submitPending();
            return;
        } else |err| switch (err) {
            error.RingFull => std.atomic.spinLoopHint(),
        }
    }
}

test "the index intake carries no queue" {
    // Every task reaches an index as a completion on its own ring, so the
    // module exports no inbound queue type and nothing can become a second
    // owner of a descriptor or of a shutdown signal. The window cap is the
    // whole replacement configuration.
    try std.testing.expect(!@hasDecl(@This(), "FrontMessage"));
    try std.testing.expect(!@hasDecl(@This(), "Inbox"));
    try std.testing.expectEqual(@as(u32, 64), queue_batch_k);
}

/// The records the end-to-end test writes, each one a `create` op's payload.
///
/// One record per buffer: `framedLen(494) == 16 + 2 + 494 == 512`, so every
/// record ends on a buffer boundary and none is left in the live tail, which a
/// plain-mode close does not flush (§2: a record is durable once its buffer's
/// flush completes, and only filled buffers are flushed).
const e2e_records: usize = 6;
const e2e_op_len: usize = 494;
const e2e_tag: u128 = 0x2000;

/// The readout's sink: the record's state goes into the data set first and the
/// op is applied after — `applyIndexOp`'s contract, and the reason the sink
/// receives the state separately.
const Replay = struct {
    ctrl: *resources.Controller,
    st: *state.IndexState,
    applied: usize = 0,

    fn apply(ctx: ?*anyopaque, state_idx: u128, op: []const u8) anyerror!void {
        const self: *Replay = @ptrCast(@alignCast(ctx.?));
        self.st.state = state_idx;
        _ = try self.ctrl.applyIndexOp(self.st, .{ .create = .{ .compensator = "marker", .payload = op } });
        self.applied += 1;
    }
};

/// Creates (or empties) the WAL file a snapshot would have handed over.
/// Creation itself is elephant-side (`designs/wal-impl.md` §1.1), so the test
/// stands in for it.
fn createWalFile(path: [:0]const u8) !posix.fd_t {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .DIRECT = true }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return @intCast(fd_raw);
}

test "plain-mode records replay into a fresh data set after a reopen" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(
        testing.allocator,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path[0..]},
    );
    defer testing.allocator.free(dir);

    var cfg: config.Config = .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = resources.testShmFor(dir) orelse return error.SkipZigTest, .dir = dir, .buffers = 32, .lba = config.kib(1) } },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
        .compensators = config.Compensators.marker,
    };

    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    // The index thread's own ring carries both the flushes and the replay's
    // block reads, so the test drives the same two submission paths the
    // service loop does.
    try ctrl.initRing(0, 1);
    defer ctrl.rings[0].deinit();
    const ring = &ctrl.rings[0];
    const stream_io = wal.FileReadProcess.Io{ .stream = &ring.sqstream, .slots = &ring.slots };

    // The elephant creates the file under the index directory the pair lives
    // in; the test stands in for it (designs/SNAPSHOTS.md §2.3).
    try ctrl.ensureIndexDir(0);
    const index_dir = try ctrl.indexDirPath(0);
    defer testing.allocator.free(index_dir);

    const path = try wal.walPath(testing.allocator, index_dir, 0, 0, e2e_tag);
    defer testing.allocator.free(path);
    const created = try createWalFile(path);
    _ = std.os.linux.close(created);

    var written: [e2e_records]u128 = undefined;
    var ops: [e2e_records][e2e_op_len]u8 = undefined;
    for (&ops, 0..) |*op, i| {
        for (op, 0..) |*byte, j| byte.* = @truncate(j *% 31 +% i *% 7 +% 1);
    }
    for (&written, 0..) |*state_idx, i| state_idx.* = e2e_tag + 1 + i;

    {
        const writer = try ctrl.walOpenWrite(0, 0, e2e_tag);
        writer.attachStream(&ring.sqstream, &ring.slots);
        for (written, 0..) |state_idx, i| try writer.write(state_idx, writer.head, &ops[i]);
        try testing.expect(!writer.faulted);
        // `closeWalWrite` retries a parked submission and awaits the flush in
        // flight, so the file holds every record once it returns.
        ctrl.closeWalWrite(0, writer);
    }

    var fresh: state.IndexState = undefined;
    try ctrl.initIndexState(&fresh);
    defer ctrl.deinitIndexState(&fresh);

    var reference: state.IndexState = undefined;
    try ctrl.initIndexState(&reference);
    defer ctrl.deinitIndexState(&reference);

    var replay = Replay{ .ctrl = &ctrl, .st = &fresh };
    {
        const reader = try ctrl.walOpenRead(0, 0, e2e_tag);
        defer ctrl.walCloseRead(reader);
        const process = try reader.beginRead(
            testing.allocator,
            .read_all,
            .{ .ctx = &replay, .apply = Replay.apply },
        );
        defer reader.endRead(testing.allocator, process);
        try process.drive(stream_io);
        try testing.expect(process.done);
    }
    try testing.expectEqual(e2e_records, replay.applied);

    // The reference: the same ops applied live, in the order they were written.
    for (written, 0..) |state_idx, i| {
        reference.state = state_idx;
        _ = try ctrl.applyIndexOp(&reference, .{ .create = .{ .compensator = "marker", .payload = &ops[i] } });
    }

    try testing.expectEqual(reference.state, fresh.state);
    try testing.expectEqual(reference.sessions.count(), fresh.sessions.count());
    for (written) |state_idx| {
        const want = reference.sessions.get(state_idx) orelse return error.MissingReferenceSession;
        const got = fresh.sessions.get(state_idx) orelse return error.MissingReplayedSession;
        try testing.expectEqual(want.data.original_id, got.data.original_id);
        try testing.expectEqual(want.data.retry_count, got.data.retry_count);
        try testing.expectEqualStrings(want.data.compensator, got.data.compensator);
        try testing.expectEqualSlices(
            u8,
            want.data.data.backing[0..want.data.data.len],
            got.data.data.backing[0..got.data.data.len],
        );
    }
}

/// The config every Stage E test starts from: one front, one index, a plain
/// battery, and an explicit elephant count and snapshot block.
fn testConfig(dir: []const u8, hosts: u32, elephants: u16, snapshots: config.Snapshots) !config.Config {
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
fn testConfigLongAck(dir: []const u8) !config.Config {
    var cfg = try testConfig(dir, 1, 0, .{});
    cfg.compensation_ack_timeout = config.milliseconds(60_000);
    return cfg;
}

fn testFrame(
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
        .stream_io = .{
            .stream = &ctrl.rings[ring_idx].sqstream,
            .slots = &ctrl.rings[ring_idx].slots,
        },
    };
}

fn dropTestLogger(ctrl: *resources.Controller, logger: *resources.LoggerStuff) void {
    ctrl.releaseLogger(logger);
}

/// Spins until the ring yields one completion or the deadline passes.
fn cqeBefore(ring: *zigring.Ring, deadline_ns: u64) ?zigring.CQE {
    while (zigring.monotonicNs() < deadline_ns) {
        if (ring.popCQE()) |cqe| return cqe;
        std.atomic.spinLoopHint();
    }
    return null;
}

/// Spins until `ring` holds at least `want` completions or the deadline passes.
fn waitCqAtLeast(ring: *zigring.Ring, want: u32, timeout_ns: u64) !void {
    const deadline = zigring.monotonicNs() + timeout_ns;
    while (ring.cq_tail.* -% ring.cq_head.* < want) {
        if (zigring.monotonicNs() >= deadline) return error.CqeTimeout;
        std.atomic.spinLoopHint();
    }
}

/// Pushes `count` payload-less completions from ring 0 into ring 1, retrying a
/// full submission queue the way a producer does.
fn postQuietCompletions(ctrl: *resources.Controller, count: u32) !void {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        while (true) {
            if (ctrl.rings[0].ring.pushMsgRingFd(
                ctrl.rings[1].ring.fd,
                messages.StartWorkIdx,
                i,
                .{},
            )) |_| break else |err| switch (err) {
                error.RingFull => std.atomic.spinLoopHint(),
            }
        }
    }
}

test "the index loop drains the CQ through a batch window" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 0, .{});
    // Enough room for more than one window in flight.
    cfg.queue_depth = 256;
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    try ctrl.initRing(0, 1);
    defer ctrl.rings[0].deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var frame = testFrame(&ctrl, 1, logger, &.{});

    const pending = queue_batch_k + 8;
    try postQuietCompletions(&ctrl, pending);
    try waitCqAtLeast(&ctrl.rings[1].ring, pending, 5 * std.time.ns_per_s);

    // One pass publishes at most one window, even though more is visible: the
    // ring's consumed head moves by the cap and stops there.
    const head_before = ctrl.rings[1].ring.cq_head.*;
    drainWindow(&frame);
    try testing.expectEqual(head_before + queue_batch_k, ctrl.rings[1].ring.cq_head.*);

    // The next pass takes the remainder.
    drainWindow(&frame);
    try testing.expectEqual(head_before + pending, ctrl.rings[1].ring.cq_head.*);

    // An empty ring publishes nothing.
    drainWindow(&frame);
    try testing.expectEqual(head_before + pending, ctrl.rings[1].ring.cq_head.*);
}

test "an empty pass parks only when no push is pending" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    try ctrl.initRing(0, 1);
    defer ctrl.rings[0].deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var frame = testFrame(&ctrl, 1, logger, &.{});

    // An idle ring with nothing visible may park.
    try testing.expect(mayPark(&frame));

    // A deferred snapshot push forbids parking: only this thread would send
    // it, so nothing else can wake the ring on its behalf.
    frame.snap.pending_push = .{ .slot_idx = 0, .target_ring_idx = 2 };
    try testing.expect(!mayPark(&frame));
    frame.snap.pending_push = null;

    // A visible completion keeps the pass spinning too.
    try postQuietCompletions(&ctrl, 1);
    try waitCqAtLeast(&ctrl.rings[1].ring, 1, 5 * std.time.ns_per_s);
    try testing.expect(!mayPark(&frame));

    // Once the window is published, the pass may park again.
    drainWindow(&frame);
    try testing.expect(mayPark(&frame));
}

test "the cross-task arm releases the slot it read" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    // Ring 0 sends, ring 1 is the index's own.
    try ctrl.initRing(0, 1);
    defer ctrl.rings[0].deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var frame = testFrame(&ctrl, 1, logger, &.{});

    // A synthetic in-flight procedure: `SnapshotDone` is its terminal reply.
    var job: resources.SnapshotJob = undefined;
    frame.snap.procedure = &job;

    const full = ctrl.cross_slots.freeCount();
    const slot_idx = try ctrl.cross_slots.acquire();
    ctrl.cross_slots.at(slot_idx).* = .{ .SnapshotDone = .{} };

    try ctrl.rings[0].ring.pushMsgRingFd(
        ctrl.rings[1].ring.fd,
        messages.CrossTaskMessageIdx,
        slot_idx,
        .{},
    );

    const cqe = cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.CrossTaskCqeTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    try testing.expectEqual(slot_idx, @as(u32, @intCast(cqe.res)));

    stepCQE(&frame, cqe);

    // The arm released the slot on read and the terminal reply cleared the
    // procedure.
    try testing.expectEqual(full, ctrl.cross_slots.freeCount());
    try testing.expect(frame.snap.procedure == null);
}

/// Whether `fd` reports end of stream within a short deadline. A live
/// connection leaves the poll waiting, so a test that expects the close can
/// never hang on it.
fn readsEndOfStream(fd: posix.fd_t) !bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&fds, 2000) == 0) return false;
    var byte: [1]u8 = undefined;
    return try posix.read(fd, &byte) == 0;
}

/// The controller, the ring and the client pool a connection test needs: real
/// descriptors, a real fixed-file table and a real service-loop frame.
const ClientFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    logger: *resources.LoggerStuff = undefined,
    frame: Frame = undefined,
    /// The index's own data set and the consensus machinery a session
    /// operation records through.
    set: state.IndexState = undefined,
    set_ptrs: [1]*state.IndexState = undefined,
    consensus: resources.Controller.Consensus = undefined,
    logic: consensus_driver.IndexLogic = undefined,
    /// The test's ends of the pairs; the index keeps the other ends.
    peers: [4]res_handle.SocketHandle = @splat(.{}),
    peers_len: usize = 0,

    fn init(self: *ClientFixture, dir: []const u8) !void {
        try self.initWith(try testConfig(dir, 1, 0, .{}));
    }

    fn initWith(self: *ClientFixture, cfg: config.Config) !void {
        self.peers = @splat(.{});
        self.peers_len = 0;
        self.cfg = cfg;
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        errdefer self.ctrl.deinit();
        // Ring 0 stands in for the front's ring: a `ClientLink` is posted there
        // and this fixture reads it the way the front would.
        try self.ctrl.initRing(0, 1);
        errdefer self.ctrl.rings[0].deinit();
        try self.ctrl.initRing(1, 1);
        errdefer self.ctrl.rings[1].deinit();
        self.logger = try self.ctrl.getLogger(1);
        try self.ctrl.initClientPool(0);
        try self.ctrl.registerClientFiles(&self.ctrl.rings[1]);
        self.consensus = try self.ctrl.initConsensus(1, self.cfg.ring_ops_exponent);
        try self.ctrl.initIndexState(&self.set);
        self.set_ptrs[0] = &self.set;
        self.logic = consensus_driver.IndexLogic.init(&self.ctrl, &self.consensus, &self.set_ptrs, 0);
        self.frame = testFrame(&self.ctrl, 1, self.logger, self.set_slice());
        self.frame.logic = &self.logic;
        self.frame.pool = self.ctrl.clientPool(0);
        self.ctrl.setAccepting(0, true);
    }

    /// The one data set of the fixture, as the frame's slice.
    fn set_slice(self: *ClientFixture) []state.IndexState {
        return @as([*]state.IndexState, @ptrCast(&self.set))[0..1];
    }

    fn deinit(self: *ClientFixture) void {
        for (self.peers[0..self.peers_len]) |*held| self.ctrl.closeSocket(held);
        self.ctrl.unregisterClientFiles(&self.ctrl.rings[1]);
        self.ctrl.deinitConsensus(&self.consensus);
        self.ctrl.deinitIndexState(&self.set);
        dropTestLogger(&self.ctrl, self.logger);
        self.ctrl.rings[1].deinit();
        self.ctrl.rings[0].deinit();
        self.ctrl.deinit();
    }

    /// A connected pair: the index's end is installed, the test keeps the peer
    /// end.
    fn install(self: *ClientFixture, compensator_id: u16, addr_idx: ?u8) !void {
        const fds = try socketPair();
        self.peers[self.peers_len] = self.ctrl.adoptSocket(fds[1]);
        self.peers_len += 1;
        var own = self.ctrl.adoptSocket(fds[0]);
        installClientConn(&self.frame, &own, compensator_id, addr_idx, 4, 1800);
    }

    fn peer(self: *ClientFixture, idx: usize) posix.fd_t {
        return self.ctrl.borrowSocket(&self.peers[idx]);
    }
};

/// The first live connection of the pool.
fn installedSlot(fx: *ClientFixture) u16 {
    const pool = fx.frame.pool.?;
    for (pool.conns, 0..) |*conn, idx| {
        if (conn.live or conn.closing) return @intCast(idx);
    }
    return 0;
}

/// Drives the index ring until it has been quiet for a moment: the receives and
/// the sends the drain arms are submitted and their completions read. The quiet
/// period is what lets an asynchronous completion land before a test asserts.
fn driveIndex(fx: *ClientFixture, deadline_ns: u64) void {
    driveFrame(&fx.frame, deadline_ns);
}

/// The same drain over another frame: the restart test drives a data set it
/// loaded from a dump, on the fixture's ring and connection pool.
fn driveFrame(frame: *Frame, deadline_ns: u64) void {
    const quiet_ns: u64 = 50 * std.time.ns_per_ms;
    var last_progress = zigring.monotonicNs();
    while (zigring.monotonicNs() < deadline_ns) {
        var popped = false;
        while (frame.ring.ring.popCQE()) |cqe| {
            popped = true;
            stepCQE(frame, cqe);
        }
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
fn readAnswer(fd: posix.fd_t, body: []u8, deadline_ns: u64) !usize {
    var prefix: [client_protocol.FRAME_PREFIX]u8 = undefined;
    try readFdExact(fd, &prefix, deadline_ns);
    const length = std.mem.readInt(u16, &prefix, .little);
    if (length > body.len) return error.AnswerTooLong;
    try readFdExact(fd, body[0..length], deadline_ns);
    return length;
}

test "an index adopts a client link into its pool" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const fds = try socketPair();
    fx.peers[fx.peers_len] = fx.ctrl.adoptSocket(fds[1]);
    fx.peers_len += 1;
    var front = fx.ctrl.adoptSocket(fds[0]);

    const full = fx.ctrl.cross_slots.freeCount();
    const slot_idx = try fx.ctrl.cross_slots.acquire();
    fx.ctrl.cross_slots.at(slot_idx).* = .{ .ClientLink = .{
        .fd = fx.ctrl.borrowSocket(&front),
        .index_idx = 0,
        .compensator_id = 1,
        .ping_timeout_s = 4,
        .pulse_refresh_ms = 1800,
    } };
    // The post is the ownership transfer: the front keeps nothing.
    fx.ctrl.disownSocket(&front);

    try fx.ctrl.rings[0].ring.pushMsgRingFd(
        fx.ctrl.rings[1].ring.fd,
        messages.CrossTaskMessageIdx,
        slot_idx,
        .{},
    );

    const cqe = cqeBefore(&fx.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ClientLinkCqeTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    stepCQE(&fx.frame, cqe);

    // The common dispatch released the slot before the branch adopted the
    // number, and the number it adopted went into the pool.
    try testing.expectEqual(full, fx.ctrl.cross_slots.freeCount());
    const pool = fx.frame.pool.?;
    try testing.expectEqual(@as(usize, 3), pool.free_len);
    const conn = pool.at(installedSlot(&fx)).?;
    try testing.expect(conn.live);
    try testing.expectEqual(@as(u16, 1), conn.compensator_id);
    try testing.expectEqual(@as(?u8, null), conn.addr_idx);
    try testing.expectEqual(@as(u16, 4), conn.ping_timeout_s);
    try testing.expectEqual(@as(u16, 1800), conn.pulse_refresh_ms);
    // The connection is not closed behind the hand-over: the peer end stays
    // writable.
    const byte = [1]u8{'x'};
    try res_handle.writeAll(fx.peer(0), &byte);
}

test "a ping is answered with a commit ping on the fixed-file slot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);

    var ping_storage: [8]u8 = undefined;
    const ping_len = try client_protocol.encodeFrame(&ping_storage, .ping, .ping);
    try res_handle.writeAll(fx.peer(0), ping_storage[0..ping_len]);
    driveIndex(&fx, deadline);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.commit_ping, decoded.op);
}

test "a partial frame is reassembled from two reads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const slot = installedSlot(&fx);

    // The prefix lands first, the op byte only on the second write.
    var ping_storage: [8]u8 = undefined;
    const ping_len = try client_protocol.encodeFrame(&ping_storage, .ping, .ping);
    try res_handle.writeAll(fx.peer(0), ping_storage[0..client_protocol.FRAME_PREFIX]);
    driveIndex(&fx, deadline);
    try std.testing.expectEqual(
        @as(usize, client_protocol.FRAME_PREFIX),
        fx.frame.pool.?.at(slot).?.filled,
    );

    try res_handle.writeAll(fx.peer(0), ping_storage[client_protocol.FRAME_PREFIX..ping_len]);
    driveIndex(&fx, deadline);
    try std.testing.expectEqual(@as(usize, 0), fx.frame.pool.?.at(slot).?.filled);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.commit_ping, decoded.op);
}

test "an unknown op code closes the connection after a protocol error frame" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(0, null);

    // `0x7f` belongs to no class at all.
    const bad = [_]u8{ 0x01, 0x00, 0x7f };
    try res_handle.writeAll(fx.peer(0), &bad);
    driveIndex(&fx, deadline);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.commit_repeat, decoded.op);
    const refusal = switch (decoded.args) {
        .commit_repeat => |value| value.err,
        else => return error.UnexpectedAnswer,
    };
    try std.testing.expectEqual(
        @backingInt(client_protocol.Code.protocol_error),
        (refusal orelse return error.ExpectedRefusal).code,
    );

    // Then the close: the frame's completion starts it, and the close-direct
    // completion frees the slot and the descriptor.
    driveIndex(&fx, deadline);
    try std.testing.expectEqual(@as(usize, 4), fx.frame.pool.?.free_len);
    try std.testing.expect(try readsEndOfStream(fx.peer(0)));
}

test "the index starts at the first frame after the greeting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // The front performed the greeting, so the index's first frame is already a
    // session operation. It is not a greeting and must not be read as one.
    try fx.install(1, null);

    var storage: [64]u8 = undefined;
    const len = try client_protocol.encodeFrame(&storage, .pulse, .{ .pulse = .{ .session_id = 7 } });
    try res_handle.writeAll(fx.peer(0), storage[0..len]);
    driveIndex(&fx, deadline);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.commit_pulse, decoded.op);
    const answer = switch (decoded.args) {
        .commit_pulse => |value| value,
        else => return error.UnexpectedAnswer,
    };
    try std.testing.expectEqual(@as(u128, 7), answer.session_id);

    // The connection stays open: an unservable session operation is an answer,
    // not a protocol violation.
    try std.testing.expect(fx.frame.pool.?.at(installedSlot(&fx)).?.live);
}

test "a silent client is closed after two shard ping timeouts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const pool = fx.frame.pool.?;
    const conn = pool.at(installedSlot(&fx)).?;
    conn.last_frame_ns = zigring.monotonicNs();

    // Before the timeout nothing happens.
    sweepClientConns(&fx.frame, conn.last_frame_ns + 1);
    try std.testing.expect(conn.live);
    try std.testing.expect(!conn.ping_sent);

    // The first whole timeout sends a ping and starts the second window.
    const ping_ns: u64 = @intCast(fx.cfg.shard_ping_timeout.value());
    sweepClientConns(&fx.frame, conn.last_frame_ns + ping_ns);
    try std.testing.expect(conn.live);
    try std.testing.expect(conn.ping_sent);

    // A whole second timeout without a commit closes it.
    sweepClientConns(&fx.frame, conn.last_frame_ns + ping_ns);
    try std.testing.expect(!conn.live);
    try std.testing.expect(conn.closing);

    driveIndex(&fx, deadline);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.ping, decoded.op);
}

test "a duplicate pool key closes the later connection and logs it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try fx.install(1, 2);
    const first = installedSlot(&fx);

    // The second connection names the same address: it is closed at once and
    // the pool keeps the first one.
    const fds = try socketPair();
    fx.peers[fx.peers_len] = fx.ctrl.adoptSocket(fds[1]);
    fx.peers_len += 1;
    var second = fx.ctrl.adoptSocket(fds[0]);
    installClientConn(&fx.frame, &second, 1, 2, 4, 1800);
    try std.testing.expect(!second.isHeld());

    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peer(1), &byte));

    const pool = fx.frame.pool.?;
    try std.testing.expectEqual(@as(usize, 3), pool.free_len);
    try std.testing.expectEqual(@as(?u16, first), pool.findKey(1, 2));
}

test "a failed dial drops the request and claims no slot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const pool = fx.frame.pool.?;
    pool.notePending(1, 2);
    try std.testing.expectEqual(@as(usize, 1), pool.pending_len);

    onCompensationLinkFailed(&fx.frame, .{ .index_idx = 0, .compensator_id = 1, .addr_idx = 2 });
    try std.testing.expectEqual(@as(usize, 0), pool.pending_len);

    // Nothing was installed and no slot was claimed: the failure is a line in
    // the log, not a connection.
    try std.testing.expectEqual(@as(usize, 4), pool.free_len);
}

test "a compensation link takes the address its request named" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const pool = fx.frame.pool.?;
    pool.notePending(1, 2);

    const fds = try socketPair();
    fx.peers[fx.peers_len] = fx.ctrl.adoptSocket(fds[1]);
    fx.peers_len += 1;
    var front = fx.ctrl.adoptSocket(fds[0]);

    onCompensationLink(&fx.frame, .{
        .fd = fx.ctrl.borrowSocket(&front),
        .index_idx = 0,
        .compensator_id = 1,
        .ping_timeout_s = 4,
        .pulse_refresh_ms = 1800,
    });
    fx.ctrl.disownSocket(&front);

    try std.testing.expectEqual(@as(usize, 0), pool.pending_len);
    const slot = installedSlot(&fx);
    const conn = pool.at(slot).?;
    try std.testing.expect(conn.live);
    try std.testing.expectEqual(@as(?u8, 2), conn.addr_idx);
    try std.testing.expectEqual(@as(?u16, slot), pool.findKey(1, 2));
}

test "the ticker asks for an address before it compensates" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    // No connection yet: the name has one free address and no suitable link.
    try std.testing.expect(!suitableConn(&fx.frame, 1));
    try std.testing.expectEqual(@as(?u8, 0), freeAddress(&fx.frame, 1));

    // Asking for it posts one request to the front and remembers the address.
    requestAddress(&fx.frame, 1, 0);
    const pool = fx.frame.pool.?;
    try std.testing.expectEqual(@as(usize, 1), pool.pending_len);

    // A live connection at that address makes the name suitable and the address
    // claimed.
    try fx.install(1, 0);
    try std.testing.expect(suitableConn(&fx.frame, 1));
    try std.testing.expectEqual(@as(?u8, null), freeAddress(&fx.frame, 1));
}

test "a client link with a foreign index is closed" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var frame = testFrame(&ctrl, 1, logger, &.{});
    try testing.expectEqual(@as(u16, 0), frame.index_idx);

    const fds = try socketPair();
    var front = ctrl.adoptSocket(fds[0]);
    var peer = ctrl.adoptSocket(fds[1]);
    defer ctrl.closeSocket(&peer);

    // The message was addressed to this ring's number, so a payload that names
    // another index is a miss the receiver refuses instead of adopting.
    onClientLink(&frame, .{ .fd = ctrl.takeSocket(&front), .index_idx = 1 });

    try testing.expect(!front.isHeld());
    try testing.expect(try readsEndOfStream(ctrl.borrowSocket(&peer)));
}

test "a client link is closed while the WAL is not serving" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    // A stopped and a frozen WAL both deny the front intake, and both leave the
    // descriptor closed and the peer with end of stream.
    for ([_]snapshot.Serve{ .stopped, .frozen }) |serve| {
        var frame = testFrame(&ctrl, 1, logger, &.{});
        frame.snap.serve = serve;
        // Only the WAL path is under test here, so the gate stays open.
        ctrl.setAccepting(frame.index_idx, true);

        const pair = try socketPair();
        var handed = ctrl.adoptSocket(pair[0]);
        var watcher = ctrl.adoptSocket(pair[1]);
        defer ctrl.closeSocket(&watcher);

        onClientLink(&frame, .{ .fd = ctrl.takeSocket(&handed), .index_idx = 0 });

        try testing.expect(!handed.isHeld());
        try testing.expect(try readsEndOfStream(ctrl.borrowSocket(&watcher)));
    }
}

test "a client link is closed while the index drains" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    // The other two refusals of §3.3: the soft drain still has sessions to
    // close, and the final drain already closed every link.
    for ([_]bool{ false, true }) |closed| {
        var frame = testFrame(&ctrl, 1, logger, &.{});
        frame.soft_draining = !closed;
        frame.links_closed = closed;
        // The drain alone is under test, so the gate stays open.
        ctrl.setAccepting(frame.index_idx, true);

        const pair = try socketPair();
        var handed = ctrl.adoptSocket(pair[0]);
        var watcher = ctrl.adoptSocket(pair[1]);
        defer ctrl.closeSocket(&watcher);

        onClientLink(&frame, .{ .fd = ctrl.takeSocket(&handed), .index_idx = 0 });

        try testing.expect(!handed.isHeld());
        try testing.expect(try readsEndOfStream(ctrl.borrowSocket(&watcher)));
    }
}

test "a client link is closed when the gate is closed" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var frame = testFrame(&ctrl, 1, logger, &.{});
    // The gate was never opened, and the WAL is serving every session: the
    // refusal here is the gate's own, not the WAL's.
    try testing.expect(!ctrl.accepts(frame.index_idx));
    try testing.expectEqual(snapshot.Serve.serving, frame.snap.serve);

    const pair = try socketPair();
    var handed = ctrl.adoptSocket(pair[0]);
    var watcher = ctrl.adoptSocket(pair[1]);
    defer ctrl.closeSocket(&watcher);

    onClientLink(&frame, .{ .fd = ctrl.takeSocket(&handed), .index_idx = 0 });

    try testing.expect(!handed.isHeld());
    try testing.expect(try readsEndOfStream(ctrl.borrowSocket(&watcher)));
}

/// One index ring fed by a synthetic process ring, for the shutdown-demand
/// tests: the demand arrives exactly as `main.shutdown` sends it.
const DemandFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    logger: *resources.LoggerStuff = undefined,
    sets: [1]state.IndexState = undefined,
    frame: Frame = undefined,

    fn init(self: *DemandFixture, dir: []const u8) !void {
        self.cfg = try testConfig(dir, 1, 0, .{});
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        try self.ctrl.initRing(0, 1);
        try self.ctrl.initRing(1, 1);
        self.logger = try self.ctrl.getLogger(1);
        for (&self.sets) |*st| try self.ctrl.initIndexState(st);
        self.frame = testFrame(&self.ctrl, 1, self.logger, &self.sets);
    }

    fn deinit(self: *DemandFixture) void {
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        dropTestLogger(&self.ctrl, self.logger);
        self.ctrl.rings[1].deinit();
        self.ctrl.rings[0].deinit();
        self.ctrl.deinit();
    }

    /// One live session in the index's own data set, so a soft drain has
    /// something to wait for.
    fn openSession(self: *DemandFixture) !void {
        _ = try self.ctrl.applyIndexOp(&self.sets[0], .{ .create = .{
            .compensator = "marker",
            .payload = "demand",
        } });
    }

    /// Pushes one demand into the index ring and steps its completion through
    /// the ordinary dispatch, as the service loop would.
    fn demand(self: *DemandFixture, res: u32) !void {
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

test "a soft demand drains the index without closing sessions" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();
    try fixture.openSession();

    try fixture.demand(messages.SoftShutdownMsgResult);

    // The drain is announced, not carried out: the hard stop is not taken and
    // the links stay up for the session that is still open.
    try testing.expect(fixture.frame.soft_draining);
    try testing.expect(!fixture.frame.stopping);
    try testing.expect(!fixture.frame.links_closed);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].sessions.count());
}

test "a hard demand stops the index at once" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();
    try fixture.openSession();

    try fixture.demand(messages.HardShutdownMsgResult);

    // The loop takes the open session down on its next pass; the handler only
    // raises the flag, so nothing here waits for the drain.
    try testing.expect(fixture.frame.stopping);
}

test "a repeated demand does not reset the drain" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();
    try fixture.openSession();

    try fixture.demand(messages.SoftShutdownMsgResult);
    try fixture.demand(messages.SoftShutdownMsgResult);
    try testing.expect(fixture.frame.soft_draining);
    try testing.expect(!fixture.frame.stopping);

    // A hard demand after a soft one keeps both flags, and a later soft demand
    // cannot put the stop back: the drain runs one way only.
    try fixture.demand(messages.HardShutdownMsgResult);
    try fixture.demand(messages.SoftShutdownMsgResult);
    try testing.expect(fixture.frame.soft_draining);
    try testing.expect(fixture.frame.stopping);
    try testing.expect(!fixture.frame.links_closed);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].sessions.count());
}

test "the gate drops on soft drain" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();
    try fixture.openSession();

    // The gate opens at startup, before `INITIALIZED`; the front can route here.
    fixture.ctrl.setAccepting(fixture.frame.index_idx, true);
    try testing.expect(fixture.ctrl.accepts(0));

    try fixture.demand(messages.SoftShutdownMsgResult);

    // New sessions stop at the gate, while the open one keeps the drain going.
    try testing.expect(!fixture.ctrl.accepts(0));
    try testing.expect(fixture.frame.soft_draining);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].sessions.count());
}

test "an index reports its stop to the process" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();

    // The report leaves for the init ring, the same ring the front and the
    // elephants report to. No front relays it any more, and no front has to
    // wait for it.
    reportDone(&fixture.ctrl, &fixture.ctrl.rings[1], fixture.frame.ring_idx);

    const cqe = cqeBefore(&fixture.ctrl.init_ring.ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ShutdownDoneCqeTimeout;
    try testing.expectEqual(messages.ShutdownDoneIdx, cqe.taskIdx());
    try testing.expectEqual(@as(i32, 1), cqe.res);
}

test "the repeating ticker produces SnapshotTickIdx completions" {
    const testing = std.testing;

    var ring: zigring.Ring = undefined;
    try ring.init(64, null);
    defer ring.deinit();

    var spec = std.os.linux.kernel_timespec{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
    try ring.pushTicker(messages.SnapshotTickIdx, &spec, 0, .{});

    var fired: u32 = 0;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (fired < 2) {
        const cqe = cqeBefore(&ring, deadline) orelse return error.SnapshotTickTimeout;
        if (cqe.taskIdx() != messages.SnapshotTickIdx) continue;
        try testing.expectEqual(std.os.linux.E.TIME, cqe.errno());
        try testing.expect(cqe.hasMore());
        fired += 1;
    }

    const cancel_idx: u64 = 0x1000;
    try ring.pushCancel(cancel_idx, messages.SnapshotTickIdx, .{});

    var saw_cancel = false;
    var saw_end = false;
    const cancel_deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (!saw_cancel or !saw_end) {
        const cqe = cqeBefore(&ring, cancel_deadline) orelse return error.SnapshotCancelTimeout;
        if (cqe.taskIdx() == cancel_idx) {
            if (cqe.res == 0) {
                saw_cancel = true;
            } else {
                // A shot raced the request's re-arm and the cancel matched
                // nothing: ask again. The ticker is unlimited, so it is still
                // there to find.
                try ring.pushCancel(cancel_idx, messages.SnapshotTickIdx, .{});
            }
        } else if (cqe.taskIdx() == messages.SnapshotTickIdx) {
            // The final completion of the canceled ticker.
            try testing.expect(!cqe.hasMore());
            try testing.expectEqual(std.os.linux.E.CANCELED, cqe.errno());
            saw_end = true;
        }
    }
}

test "the drain routes the snapshot tick to the tick pass" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var frame = testFrame(&ctrl, 1, logger, &.{});
    // A stopped thread makes the pass end after its skip guard: the counter is
    // the routing spy.
    frame.snap.serve = .stopped;

    stepCQE(&frame, .{ .user_data = messages.SnapshotTickIdx, .res = 0, .flags = 0 });

    try testing.expectEqual(@as(u32, 1), frame.snap.ticks);
    try testing.expect(frame.snap.procedure == null);
}

/// Opens the pair at `host` with the given tag and writes `records` one after
/// another, creating the WAL file the elephant normally creates.
fn testWriter(
    ctrl: *resources.Controller,
    host: u8,
    tag: u128,
    records: u32,
    record_len: usize,
) !void {
    const dir = try ctrl.indexDirPath(0);
    defer ctrl.allocator.free(dir);
    const path = try wal.walPath(ctrl.allocator, dir, host, 0, tag);
    defer ctrl.allocator.free(path);

    const created = try createWalFile(path);
    _ = std.os.linux.close(created);

    const writer = try ctrl.walOpenWrite(host, 0, tag);
    const data = try ctrl.allocator.alloc(u8, record_len);
    defer ctrl.allocator.free(data);
    @memset(data, 0x5a);

    var i: u32 = 0;
    while (i < records) : (i += 1) {
        try writer.write(tag + 1 + i, tag + i, data);
    }
}

/// Creates the WAL file the elephant would have created and opens its writer:
/// the window's old side, registered on its pair.
fn openPairWriter(ctrl: *resources.Controller, host: u8, index: u16, tag: u128) !*wal.WalWriteFile {
    try ctrl.ensureIndexDir(index);
    const dir = try ctrl.indexDirPath(index);
    defer ctrl.allocator.free(dir);
    const path = try wal.walPath(ctrl.allocator, dir, host, index, tag);
    defer ctrl.allocator.free(path);
    const fd = try createWalFile(path);
    _ = std.os.linux.close(fd);
    return ctrl.walOpenWrite(host, index, tag);
}

/// The window's new side: the file created the elephant's way, then adopted on
/// temp ring `k`, chained from the clone state.
fn adoptWindowWriter(
    ctrl: *resources.Controller,
    host: u8,
    index: u16,
    k: u32,
    tag: u128,
    clone_state: u128,
) !*wal.WalWriteFile {
    try ctrl.ensureIndexDir(index);
    const dir = try ctrl.indexDirPath(index);
    defer ctrl.allocator.free(dir);
    const path = try wal.walPath(ctrl.allocator, dir, host, index, tag);
    defer ctrl.allocator.free(path);
    const fd = try createWalFile(path);
    return ctrl.walAdoptWrite(host, index, k, clone_state, fd);
}

/// Tears a synthetic window down without an elephant: the new writer is the
/// caller's, the pair's writer stays registered.
fn dropWindow(frame: *Frame) void {
    if (frame.snap.window) |*window| {
        frame.ctrl.closeWalWrite(null, window.new);
        window.pending.deinit(frame.ctrl.allocator);
        frame.snap.window = null;
    }
}

/// Releases a test's job the way its terminal elephant would.
fn dropTestJob(ctrl: *resources.Controller, job: *resources.SnapshotJob) void {
    ctrl.snapshot_slots.at(job.k).status = .idle;
    ctrl.snapshot_slots.release(job.k);
    _ = res_handle.close(&job.fd);
    _ = res_handle.close(&job.old_fd);
    ctrl.releaseSnapshotJob(job);
}

/// The pair's control line, as the restart rule reads it.
fn pairControlLine(ctrl: *resources.Controller) *wal.BufferHeader {
    return wal.controlLineOf(
        ctrl.wal_battery.?[0..ctrl.wal_area_stride],
        ctrl.cfg.wal.buffers(),
        ctrl.cfg.wal.lba(),
    );
}

/// The bytes of one file, read back whole.
fn readFileBytes(allocator: std.mem.Allocator, path: [:0]const u8) ![]u8 {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    const fd: posix.fd_t = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);

    const size = try res_handle.fileSize(fd);
    const bytes = try allocator.alloc(u8, @intCast(size));
    errdefer allocator.free(bytes);

    var got: usize = 0;
    while (got < bytes.len) {
        const res = std.os.linux.pread(fd, bytes[got..].ptr, bytes.len - got, @intCast(got));
        const read_errno = std.os.linux.errno(res);
        if (read_errno != .SUCCESS) return std.posix.unexpectedErrno(read_errno);
        if (res == 0) break;
        got += res;
    }
    return bytes[0..got];
}

test "the bounded drain waits for both writers' in-flight flushes" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);
    old.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);
    new.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

    var frame = testFrame(&ctrl, 1, logger, &sets);
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    defer {
        dropWindow(&frame);
        ctrl.snapshot_slots.release(k);
    }

    var op: [1006]u8 = undefined;
    @memset(&op, 0x22);
    try frame.snap.window.?.write(0x101, &op);
    try testing.expect(!frame.snap.window.?.quiet());
    try testing.expect(old.flush_in_flight and new.flush_in_flight);

    pumpWindow(&frame);

    // Both completions were stepped through the ordinary dispatch; the writers
    // are quiet and the events they carried are complete.
    try testing.expect(frame.snap.window.?.quiet());
    try testing.expect(!old.flush_in_flight and !old.flush_pending);
    try testing.expect(!new.flush_in_flight and !new.flush_pending);
    try testing.expectEqual(@as(u64, 1), old.flushed_upto);
    try testing.expectEqual(@as(u64, 1), new.flushed_upto);
    try testing.expectEqual(@as(usize, 0), frame.snap.window.?.pending.items.len);
}

test "the completion pass drains, copies, rewires, clears, revives and closes" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();
    try ctrl.initRing(2, 1);
    defer ctrl.rings[2].deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);

    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    defer dropTestJob(&ctrl, job);
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var frame = testFrame(&ctrl, 1, logger, &sets);
    frame.snap.procedure = job;
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    // A window event: both sides' synchronous sinks make it durable at once.
    var op: [494]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 5);
    try frame.snap.window.?.write(0x101, &op);

    // The pair area's arrays before the copy: what the swap must reproduce.
    const buffers = cfg.wal.buffers();
    const arrays_len = buffers * cfg.wal.lba() + buffers * @sizeOf(wal.BufferHeader);
    const temp_start = wal.tempAreaIdx(k, ctrl.wal_pairs) * ctrl.wal_area_stride;
    const expected = try testing.allocator.dupe(
        u8,
        ctrl.wal_battery.?[temp_start..][0..arrays_len],
    );
    defer testing.allocator.free(expected);

    // An old-side fault had frozen the front before the completion arrived.
    old.faulted = true;
    frame.snap.serve = .frozen;
    const old_fd = res_handle.borrow(&old.fd);

    frame.snap.onReply(frame.host(), .{ .SnapshotDumped = .{} });
    pumpWindow(&frame);

    // The pair area is temp ring k's data and header arrays, byte for byte.
    const pair_bytes = ctrl.wal_battery.?[0..ctrl.wal_area_stride];
    try testing.expectEqualSlices(u8, expected, pair_bytes[0..arrays_len]);

    // The new writer is rewired onto the pair area and registered as its
    // writer; a further write lands there.
    const registered = ctrl.wal_writers[0].?;
    try testing.expectEqual(new, registered);
    try testing.expectEqual(@intFromPtr(pair_bytes.ptr), @intFromPtr(registered.data.ptr));
    var small: [10]u8 = undefined;
    @memset(&small, 0x77);
    try registered.write(0x102, 0x101, &small);
    try testing.expect(std.mem.indexOf(u8, pair_bytes, &small) != null);

    // The mark is gone, the old descriptor moved to the job and is still open,
    // and the final close is dispatched.
    const line = pairControlLine(&ctrl);
    try testing.expectEqual(@as(u8, 0), line.snapshot_in_progress);
    try testing.expectEqual(old_fd, res_handle.borrow(&job.old_fd));
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(
        std.os.linux.fcntl(old_fd, std.os.linux.F.GETFD, 0),
    ));
    try testing.expectEqual(resources.SnapshotPhase.close_sent, job.phase);
    try testing.expect(frame.snap.window == null);

    const close_cqe = cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, close_cqe.taskIdx());
    const close_slot: u32 = @intCast(close_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(close_slot).SnapshotClose.job);
    ctrl.cross_slots.release(close_slot);

    // The swap revived the frozen front: the old writer is retired from the
    // live set, and the surviving one is healthy.
    try testing.expectEqual(snapshot.Serve.serving, frame.snap.serve);

    // A relapse after the swap finds no window and stops terminally.
    registered.faulted = true;
    frame.snap.onWriterFault(frame.host(), registered);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);

    // The terminal reply clears the in-flight flag.
    frame.snap.onReply(frame.host(), .{ .SnapshotDone = .{} });
    try testing.expect(frame.snap.procedure == null);
}

test "recordFits is the pair's lba boundary" {
    const testing = std.testing;

    // 494 op bytes frame to exactly one 512-byte buffer; one more does not.
    try testing.expect(recordFits(512, 494));
    try testing.expect(!recordFits(512, 495));
    try testing.expect(recordFits(512, 0));

    // The 1 MiB structural cap is a separate, unchanged refusal: this record
    // passes the lba check and the WAL itself answers `RecordTooLarge` for it.
    const lba: u32 = 1 << 20;
    const fits_op = lba - 16 - 3;
    try testing.expect(recordFits(lba, fits_op));
    try testing.expect(!recordFits(lba, fits_op + 1));
    try testing.expect(wal.framedLen(fits_op) > wal.BLOCK_CONTENT);
}

/// A sink whose admission pre-check passes once and then refuses once: the
/// write is accepted, its submission parks, and the drain's retry takes it.
const ParkOnceSink = struct {
    var calls: u32 = 0;

    fn reset() void {
        calls = 0;
    }

    fn room(ctx: ?*anyopaque, writer: *wal.WalWriteFile) wal.WalError!void {
        _ = ctx;
        _ = writer;
        calls += 1;
        if (calls == 2) return error.NoFreeSlots;
    }

    fn submit(ctx: ?*anyopaque, writer: *wal.WalWriteFile, ordinal: u64, count: u32) void {
        _ = ctx;
        _ = ordinal;
        writer.flushComplete(count);
    }

    fn install(writer: *wal.WalWriteFile) void {
        writer.sink = .{ .room = room, .submit = submit };
    }
};

test "the drain retries a flush backpressure parked" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);

    var frame = testFrame(&ctrl, 1, logger, &sets);
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    defer {
        dropWindow(&frame);
        ctrl.snapshot_slots.release(k);
    }

    // The old side's admission pre-check passes, its submission is parked.
    ParkOnceSink.reset();
    ParkOnceSink.install(old);

    var op: [1006]u8 = undefined;
    @memset(&op, 0x44);
    try frame.snap.window.?.write(0x101, &op);
    try testing.expect(old.flush_pending);
    try testing.expect(!old.flush_in_flight);
    try testing.expect(!frame.snap.window.?.quiet());

    pumpWindow(&frame);

    // The retry took the parked submission, which completed synchronously: no
    // completion was owed to the drain.
    try testing.expectEqual(@as(u32, 3), ParkOnceSink.calls);
    try testing.expect(!old.flush_pending);
    try testing.expectEqual(@as(u64, 1), old.flushed_upto);
    try testing.expect(frame.snap.window.?.quiet());
}

test "a coalesced flush takes one ring slot for the whole run" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 1, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    // The writer flushes through the real ring, so the run is a real SQE.
    const pair = try openPairWriter(&ctrl, 0, 0, 0x200);
    pair.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

    // A record framing to exactly two buffers fills both in one write, so the
    // queue offers them as one run.
    const op = try testing.allocator.alloc(u8, 2 * @as(usize, pair.lba) - 18);
    defer testing.allocator.free(op);
    @memset(op, 0x77);

    try pair.write(0x201, 0x200, op);
    try testing.expect(pair.flush_in_flight);
    try testing.expect(!pair.flush_pending);
    try testing.expectEqual(@as(u32, 2), pair.ring_sink.inflight_count);

    // One slot holds the whole run: the queue carries one flush entry, not one
    // per buffer.
    var live: usize = 0;
    for (ctrl.rings[1].slots.slots.slots) |element| {
        if (!element.exists) continue;
        if (std.meta.activeTag(element.value) == .wal_flush) live += 1;
    }
    try testing.expectEqual(@as(usize, 1), live);

    while (pair.flush_in_flight) {
        const cqe = ctrl.rings[1].ring.popCQE() orelse {
            ctrl.rings[1].ring.park();
            continue;
        };
        pair.flushResult(cqe);
    }

    // One completion retired both buffers, and the slot with them.
    try testing.expectEqual(@as(u64, 2), pair.flushed_upto);
    var after: usize = 0;
    for (ctrl.rings[1].slots.slots.slots) |element| {
        if (!element.exists) continue;
        if (std.meta.activeTag(element.value) == .wal_flush) after += 1;
    }
    try testing.expectEqual(@as(usize, 0), after);
}

test "a reply-triggered drain waits for the committed batch cursor" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();
    try ctrl.initRing(2, 1);
    defer ctrl.rings[2].deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    // A live window and a procedure, exactly as the completion test builds
    // them, but on the real ring so the batch window is exercised.
    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    old.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);
    new.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    defer dropTestJob(&ctrl, job);
    job.phase = .dump_sent;
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var frame = testFrame(&ctrl, 1, logger, &sets);
    frame.snap.procedure = job;
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    // The dump reply lands first: wait for its completion before the window
    // submits anything, so the CQ order is deterministic.
    const slot_idx = try ctrl.cross_slots.acquire();
    ctrl.cross_slots.at(slot_idx).* = .{ .SnapshotDumped = .{} };
    try ctrl.rings[2].ring.pushMsgRingFd(
        ctrl.rings[1].ring.fd,
        messages.CrossTaskMessageIdx,
        slot_idx,
        .{},
    );
    const reply_deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (ctrl.rings[1].ring.cq_tail.* -% ctrl.rings[1].ring.cq_head.* == 0) {
        if (zigring.monotonicNs() >= reply_deadline) return error.SnapshotReplyTimeout;
        std.atomic.spinLoopHint();
    }

    // One event through the window, so the CQ now holds
    // [reply, flush-completion].
    var op: [1006]u8 = undefined;
    @memset(&op, 0x66);
    try frame.snap.window.?.write(0x101, &op);
    try testing.expect(old.flush_in_flight and new.flush_in_flight);
    const flush_deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (ctrl.rings[1].ring.cq_tail.* -% ctrl.rings[1].ring.cq_head.* < 3) {
        if (zigring.monotonicNs() >= flush_deadline) return error.SnapshotFlushTimeout;
        std.atomic.spinLoopHint();
    }

    // The CQ window consumes the reply but does not publish its cursor yet.
    const before = ctrl.rings[1].ring.cq_head.*;
    var batch = ctrl.rings[1].ring.batchedCQ(queue_batch_k) orelse return error.MissingBatch;
    const reply = batch.popCQE() orelse return error.MissingCqe;
    try testing.expectEqual(messages.CrossTaskMessageIdx, reply.taskIdx());
    stepCQE(&frame, reply);
    try batch.commit();

    // The reply armed the continuation and was handled once: the head moved
    // exactly one completion forward, and the swap waits for the pump.
    try testing.expectEqual(before + 1, ctrl.rings[1].ring.cq_head.*);
    try testing.expectEqual(snapshot.Drain.swap, frame.snap.drain.?);
    try testing.expectEqual(resources.SnapshotPhase.dump_sent, job.phase);
    try testing.expectEqual(cross_task.SnapshotSlotStatus.in_flight, ctrl.snapshot_slots.at(k).status);
    try testing.expect(!ctrl.rings[2].ring.checkCQNotEmpty());

    // A duplicate completion of the same event is ignored, never re-entered.
    frame.snap.onReply(frame.host(), .{ .SnapshotDumped = .{} });
    try testing.expectEqual(snapshot.Drain.swap, frame.snap.drain.?);
    try testing.expectEqual(resources.SnapshotPhase.dump_sent, job.phase);

    // The pump finishes the swap outside the batch: each flush is consumed
    // once and exactly one final close is sent.
    drainPump(&frame);
    try testing.expect(frame.snap.drain == null);
    try testing.expect(frame.snap.window == null);
    try testing.expectEqual(resources.SnapshotPhase.close_sent, job.phase);
    // The retired old writer is gone; the surviving one carries the event and
    // the single flush the pump consumed.
    try testing.expectEqual(new, ctrl.wal_writers[0].?);
    try testing.expectEqual(@as(u64, 1), new.flushed_upto);
    try testing.expectEqual(@as(u128, 0x101), new.head);

    const close_cqe = cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    const close_slot: u32 = @intCast(close_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(close_slot).SnapshotClose.job);
    ctrl.cross_slots.release(close_slot);
    try testing.expect(ctrl.rings[2].ring.popCQE() == null);
}

// ============================================================================
// Startup recovery (§7.1)
// ============================================================================

/// Writes `bytes` into `path`, creating or truncating it.
fn writeFileBytes(path: []const u8, bytes: []const u8) !void {
    const path_z = try std.testing.allocator.dupeSentinel(u8, path, 0);
    defer std.testing.allocator.free(path_z);

    const fd_raw = std.os.linux.open(path_z, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .TRUNC = true,
    }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    const fd: posix.fd_t = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);

    var done: usize = 0;
    while (done < bytes.len) {
        const res = std.os.linux.write(fd, bytes[done..].ptr, bytes.len - done);
        const write_errno = std.os.linux.errno(res);
        if (write_errno != .SUCCESS) return std.posix.unexpectedErrno(write_errno);
        done += res;
    }
}

/// A controller over a throwaway WAL root and a plain file standing in for the
/// NVDIMM, for the PMEM-shape startup tests.
const StartupPmem = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    device: []u8,
    cfg: config.Config,
    ctrl: resources.Controller,
    live: bool = false,

    fn init(self: *StartupPmem, hosts: u32) !void {
        const allocator = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{self.tmp.sub_path[0..]});
        errdefer allocator.free(self.dir);
        self.device = try std.fmt.allocPrint(allocator, "{s}/pmem0", .{self.dir});
        errdefer allocator.free(self.device);

        self.cfg = try testConfig(self.dir, hosts, 1, .{ .registry_keep = 2 });
        self.cfg.wal = .{ .pmem = .{
            .dir = self.dir,
            .device = self.device,
            .buffers = 8,
            .lba = config.kib(1),
            .hosts = hosts,
        } };

        const pairs = @as(usize, self.cfg.indexes) * self.cfg.wal.hosts();
        const areas = pairs + self.cfg.snapshots.slots;
        const stride = wal.areaStride(self.cfg.wal.buffers(), self.cfg.wal.lba(), std.heap.pageSize());
        const needed = areas * stride;

        const path = try allocator.dupeSentinel(u8, self.device, 0);
        defer allocator.free(path);
        const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
        if (std.os.linux.errno(fd_raw) != .SUCCESS) return error.TestUnexpectedResult;
        const fd: posix.fd_t = @intCast(fd_raw);
        defer _ = std.os.linux.close(fd);
        if (std.os.linux.errno(std.os.linux.ftruncate(fd, @intCast(needed))) != .SUCCESS) {
            return error.TestUnexpectedResult;
        }

        try self.openCtrl();
    }

    fn openCtrl(self: *StartupPmem) !void {
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        self.live = true;
    }

    fn reopen(self: *StartupPmem) !void {
        self.ctrl.deinit();
        self.live = false;
        try self.openCtrl();
    }

    fn deinit(self: *StartupPmem) void {
        if (self.live) self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        std.testing.allocator.free(self.device);
        self.tmp.cleanup();
    }
};

// ============================================================================
// Stage J: the end-to-end gate and the PMEM-shape crash matrix
// ============================================================================

/// Steps the thread's own completions until `writer` has no flush in flight and
/// none parked: the standalone pair writer's version of the window drain.
fn drainWriterQuiet(frame: *Frame, writer: *wal.WalWriteFile) void {
    while (writer.flush_in_flight or writer.flush_pending) {
        if (writer.flush_pending and !writer.flush_in_flight) writer.driveFlush();
        if (frame.ring.ring.popCQE()) |cqe| {
            stepCQE(frame, cqe);
            continue;
        }
        frame.ring.ring.park();
    }
}

fn fileExists(path: [:0]const u8) bool {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (std.os.linux.errno(fd_raw) != .SUCCESS) return false;
    _ = std.os.linux.close(@intCast(fd_raw));
    return true;
}

/// Asserts `actual` carries exactly the sessions `expected` does, field by
/// field: the shape the snapshot-equality assertion needs.
fn expectSameSessions(expected: *state.IndexState, actual: *state.IndexState) !void {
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

test "the end-to-end plain-mode procedure commits, swaps and replays" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);

    // The barrier is 1 MiB, so the two large records below fire the tick; the
    // interval is irrelevant because the test calls `tickPass` directly.
    var cfg = try testConfig(dir, 1, 1, .{ .size_barrier = config.mib(1), .interval = config.seconds(3600), .slots = 2, .registry_keep = 8 });
    cfg.wal = .{ .shmem = .{ .shm = resources.testShmFor(dir) orelse return error.SkipZigTest, .dir = dir, .buffers = 2048, .hosts = 1, .lba = config.kib(1) } };
    const states = [_]u128{ 0x101, 0x102, 0x103, 0x104, 0x105 };
    const old_tag: u128 = 0x100;
    const elephant_ring: u16 = 1 + cfg.indexes;

    // 19 framing bytes plus a 600 KiB payload fills exactly 600 one-KiB
    // buffers, so the record ends on a buffer boundary and is durable at once.
    const big_op_len: usize = 600 * 1024 - 19;
    const op = try allocator.alloc(u8, big_op_len);
    defer allocator.free(op);
    for (op, 0..) |*byte, i| byte.* = @truncate(i *% 17 +% 1);

    var saved_wal: ?[:0]u8 = null;
    var saved_snapshot: ?[:0]u8 = null;
    var saved_old: ?[:0]u8 = null;
    defer if (saved_wal) |path| allocator.free(path);
    defer if (saved_snapshot) |path| allocator.free(path);
    defer if (saved_old) |path| allocator.free(path);
    var saved_k: u32 = 0;

    {
        var ctrl: resources.Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        try ctrl.initRing(1, 1);
        defer ctrl.rings[1].deinit();
        try ctrl.initRing(elephant_ring, 1);
        defer ctrl.rings[elephant_ring].deinit();

        const logger = try ctrl.getLogger(1);
        defer dropTestLogger(&ctrl, logger);

        var el = snapshot.Elephant{ .ctrl = &ctrl, .log = &logger.logger, .ring_idx = elephant_ring };

        var sets = [_]state.IndexState{undefined};
        try ctrl.initIndexState(&sets[0]);
        defer ctrl.deinitIndexState(&sets[0]);

        // The pre-procedure pair: a WAL under an earlier tag, serving through
        // the index's own ring, exactly as the loop wires it.
        const pair = try openPairWriter(&ctrl, 0, 0, old_tag);
        pair.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

        var frame = testFrame(&ctrl, 1, logger, &sets);
        const slots_full = ctrl.snapshot_slots.freeCount();

        // Two records before the tick; drain each so the next one has buffers.
        var i: usize = 0;
        while (i < 2) : (i += 1) {
            try pair.write(states[i], pair.head, op);
            sets[0].state = states[i];
            _ = try ctrl.applyIndexOp(&sets[0], .{ .create = .{ .compensator = "marker", .payload = op } });
            drainWriterQuiet(&frame, pair);
        }
        try testing.expectEqual(@as(u128, states[1]), sets[0].state);

        // The tick: the pair is over the barrier and its state is the tag X.
        frame.snap.onTick(frame.host());
        const job = frame.snap.procedure orelse return error.SnapshotNotStarted;
        var job_live = true;
        defer if (job_live) dropTestJob(&ctrl, job);
        try testing.expectEqual(@as(u128, states[1]), job.tag);

        // The pair keeps serving between the tick and the create reply: the
        // clone state Y is ahead of the name tag X.
        try pair.write(states[2], pair.head, op);
        sets[0].state = states[2];
        _ = try ctrl.applyIndexOp(&sets[0], .{ .create = .{ .compensator = "marker", .payload = op } });
        drainWriterQuiet(&frame, pair);

        // F1, the real handler: the create request's slot is released on read.
        const create_cqe = cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        try testing.expectEqual(messages.CrossTaskMessageIdx, create_cqe.taskIdx());
        const create_slot: u32 = @intCast(create_cqe.res);
        try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(create_slot).SnapshotCreate.job);
        ctrl.cross_slots.release(create_slot);
        el.createSnapshot(job);
        saved_wal = try allocator.dupeSentinel(u8, job.wal_path, 0);
        saved_snapshot = try allocator.dupeSentinel(u8, job.snapshot_path, 0);
        saved_k = job.k;

        // The fd reply lands on the index ring; the ordinary dispatch runs the
        // handler pass: mark, clone, adopt, composite, dump dispatch.
        const fd_cqe = cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        stepCQE(&frame, fd_cqe);
        const window = &(frame.snap.window orelse return error.SnapshotWindowMissing);
        try testing.expectEqual(@as(u128, states[2]), job.clone.state);

        // One window event: new first, then old, both through the ring.
        try window.write(states[3], op);
        pumpWindow(&frame);
        try testing.expect(window.quiet());
        try testing.expectEqual(@as(u128, states[3]), window.new.head);
        try testing.expectEqual(@as(u128, states[3]), window.old.head);

        // F2, the real handler: the dump, the registry commit and the reply.
        const dump_cqe = cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        const dump_slot: u32 = @intCast(dump_cqe.res);
        try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(dump_slot).SnapshotDump.job);
        ctrl.cross_slots.release(dump_slot);
        el.dumpSnapshot(job);

        // The completion: the drain, the copy, the clear, the revival and the
        // close dispatch.
        const dumped_cqe = cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        stepCQE(&frame, dumped_cqe);
        pumpWindow(&frame);
        try testing.expect(frame.snap.window == null);
        try testing.expectEqual(resources.SnapshotPhase.close_sent, job.phase);

        // F3, the real handler: the old fd's close and the terminal reply.
        const close_cqe = cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        const close_slot: u32 = @intCast(close_cqe.res);
        try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(close_slot).SnapshotClose.job);
        ctrl.cross_slots.release(close_slot);
        el.closeSnapshot(job);
        job_live = false;

        const done_cqe = cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        stepCQE(&frame, done_cqe);
        try testing.expect(frame.snap.procedure == null);

        // The registry holds exactly one line: the new WAL and snapshot, with
        // the clone state Y.
        const entries = (try ctrl.loadRegistry(0)) orelse return error.RegistryMissing;
        defer ctrl.freeRegistry(entries);
        try testing.expectEqual(@as(usize, 1), entries.len);
        try testing.expectEqual(@as(u128, states[2]), entries[0].state);
        try testing.expectEqualStrings(saved_wal.?, entries[0].wal_path);
        try testing.expectEqualStrings(saved_snapshot.?, entries[0].snapshot_path);

        // The old WAL still exists on disk, but no line names it.
        const index_dir = try ctrl.indexDirPath(0);
        defer allocator.free(index_dir);
        saved_old = try wal.walPath(allocator, index_dir, 0, 0, old_tag);
        try testing.expect(fileExists(saved_old.?));
        try testing.expect(!std.mem.eql(u8, saved_old.?, entries[0].wal_path));

        // The snapshot loads and equals the pair at clone time: the three
        // sessions written before the window's event.
        const snapshot_bytes = try readFileBytes(allocator, saved_snapshot.?);
        defer allocator.free(snapshot_bytes);
        var loaded = try ctrl.loadIndexState(snapshot_bytes);
        defer ctrl.deinitLoadedIndex(&loaded);
        try testing.expectEqual(@as(u128, 0), loaded.st.state);
        try expectSameSessions(&sets[0], &loaded.st);

        // The surviving writer is the pair area's, not temp ring k's: the ring
        // is dead to the thread.
        const pair_idx = wal.areaIndex(0, 0, cfg.wal.hosts());
        const pair_bytes = ctrl.wal_battery.?[pair_idx * ctrl.wal_area_stride ..][0..ctrl.wal_area_stride];
        const temp_start = wal.tempAreaIdx(saved_k, ctrl.wal_pairs) * ctrl.wal_area_stride;
        const temp_bytes = ctrl.wal_battery.?[temp_start..][0..ctrl.wal_area_stride];
        const registered = ctrl.wal_writers[pair_idx].?;
        try testing.expectEqual(@intFromPtr(pair_bytes.ptr), @intFromPtr(registered.data.ptr));
        try testing.expect(@intFromPtr(registered.data.ptr) != @intFromPtr(temp_bytes.ptr));

        // The new writer serves further writes: the floor chains from the
        // window's head.
        try registered.write(states[4], registered.head, op);
        drainWriterQuiet(&frame, registered);
        try testing.expectEqual(@as(u128, states[4]), registered.head);

        // The procedure is over to its true end: the flag is clear and the
        // slot is back in the pool.
        try testing.expectEqual(slots_full, ctrl.snapshot_slots.freeCount());
    }

    // The restart: a fresh Controller over the same files replays the WAL over
    // the snapshot and reconstructs every session the procedure wrote.
    {
        var ctrl: resources.Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        try ctrl.initRing(1, 1);
        defer ctrl.rings[1].deinit();
        const logger = try ctrl.getLogger(1);
        defer dropTestLogger(&ctrl, logger);

        var st: state.IndexState = undefined;
        try ctrl.initIndexState(&st);
        defer ctrl.deinitIndexState(&st);

        try snapshot.recoverPair(&ctrl, &ctrl.rings[1], &logger.logger, 0, 0, &st);

        try testing.expectEqual(@as(u128, states[4]), st.state);
        try testing.expectEqual(@as(usize, 5), st.sessions.count());
        for (states) |state_idx| {
            try testing.expect(st.sessions.get(state_idx) != null);
        }
    }
}

/// One 494-byte op frames to exactly one 512-byte buffer, so every record the
/// J2 chains write fills and flushes immediately.
const j2_op_len: usize = 494;

fn j2Op(state_idx: u128) [j2_op_len]u8 {
    var op: [j2_op_len]u8 = undefined;
    const seed: usize = @truncate(state_idx);
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% seed *% 7 +% 3);
    return op;
}

/// A synchronous sink that also writes the buffer into the file, the way a
/// PMEM flush's `RWF.DSYNC` `pwrite` does; `flushComplete` then publishes the
/// resume terminator into the battery.
const J2FileSink = struct {
    fn room(ctx: ?*anyopaque, writer: *wal.WalWriteFile) wal.WalError!void {
        _ = ctx;
        _ = writer;
    }

    fn submit(ctx: ?*anyopaque, writer: *wal.WalWriteFile, ordinal: u64, count: u32) void {
        _ = ctx;
        const data = writer.runData(ordinal, count);
        const base: posix.off_t = @intCast(ordinal * @as(u64, writer.lba));
        var done: usize = 0;
        while (done < data.len) {
            const res = std.os.linux.pwrite(res_handle.borrow(&writer.fd), data[done..].ptr, data.len - done, base + @as(posix.off_t, @intCast(done)));
            const errno = std.os.linux.errno(res);
            if (errno != .SUCCESS) {
                writer.fault(errno);
                return;
            }
            done += res;
        }
        writer.flushComplete(count);
    }

    fn install(writer: *wal.WalWriteFile) void {
        writer.sink = .{ .room = room, .submit = submit };
    }
};

fn j2Area(ctrl: *resources.Controller, area_idx: usize) wal.Area {
    const start = area_idx * ctrl.wal_area_stride;
    return wal.Area.init(
        ctrl.wal_battery.?[start..][0..ctrl.wal_area_stride],
        ctrl.cfg.wal.buffers(),
        ctrl.cfg.wal.lba(),
    );
}

/// Writes a chain into battery area `area_idx` and into the WAL file named
/// `file_tag`: records `from..=to`, chained from `start_floor`. The writer is
/// a plain local, never registered on the controller.
fn writeJ2Chain(
    ctrl: *resources.Controller,
    host: u8,
    index: u16,
    area_idx: usize,
    file_tag: u128,
    start_floor: u128,
    from: u128,
    to: u128,
) !u128 {
    try ctrl.ensureIndexDir(index);
    const dir = try ctrl.indexDirPath(index);
    defer ctrl.allocator.free(dir);
    const path = try wal.walPath(ctrl.allocator, dir, host, index, file_tag);
    defer ctrl.allocator.free(path);

    const fd = try createWalFile(path);
    var writer = wal.WalWriteFile.init(res_handle.adopt(fd), j2Area(ctrl, area_idx), ctrl.cfg.wal, host, index, start_floor);
    J2FileSink.install(&writer);

    var s = from;
    while (s <= to) : (s += 1) {
        var op = j2Op(s);
        try writer.write(s, writer.head, &op);
    }
    const head = writer.head;
    _ = std.os.linux.close(fd);
    return head;
}

/// Builds a data set by applying one `create` per state, in order.
fn j2State(ctrl: *resources.Controller, states: []const u128) !state.IndexState {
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

/// Dumps the sessions of `states` under `snapshot.<host>.<index>.<tag>`.
fn writeJ2Snapshot(
    ctrl: *resources.Controller,
    host: u8,
    index: u16,
    tag: u128,
    states: []const u128,
) !void {
    var st = try j2State(ctrl, states);
    defer ctrl.deinitIndexState(&st);

    var dump: std.ArrayList(u8) = .empty;
    defer dump.deinit(ctrl.allocator);
    try ctrl.dumpIndexState(&st, &.{}, &dump);

    const dir = try ctrl.indexDirPath(index);
    defer ctrl.allocator.free(dir);
    const path = try wal.snapshotPath(ctrl.allocator, dir, host, index, tag);
    defer ctrl.allocator.free(path);
    try writeFileBytes(path, dump.items);
}

const J2Row = enum { create_to_mark, mark_to_commit, commit_to_copy, mid_copy, copy_to_clear, post_swap };

/// One crash-table row, built as files plus battery state and then driven
/// through the **full** startup sequence, not only the adoption rule.
fn runJ2Row(row: J2Row) !void {
    const allocator = std.testing.allocator;

    var f: StartupPmem = undefined;
    try f.init(1);
    defer f.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const k: u32 = 0;
    const old_tag: u128 = 0x10;
    const x: u128 = 0x14;
    const all_states = [_]u128{ 0x11, 0x12, 0x13, 0x14, 0x15, 0x16 };
    const clone_states = [_]u128{ 0x11, 0x12, 0x13, 0x14 };
    const tail_states = [_]u128{ 0x15, 0x16 };
    const pair_idx = wal.areaIndex(host, index, 1);

    try f.ctrl.ensureIndexDir(index);
    try f.ctrl.acquireWalBattery();

    // The old pair: an empty snapshot at its own tag and a WAL that holds the
    // whole history. The registry state is the snapshot's state, the tag.
    try writeJ2Snapshot(&f.ctrl, host, index, old_tag, &.{});
    _ = try writeJ2Chain(&f.ctrl, host, index, pair_idx, old_tag, old_tag, all_states[0], all_states[all_states.len - 1]);

    if (row == .create_to_mark) {
        // The create reply arrived; the handler pass never did, so there is no
        // temp chain: only the empty new file.
        const dir = try f.ctrl.indexDirPath(index);
        defer allocator.free(dir);
        const path = try wal.walPath(allocator, dir, host, index, x);
        defer allocator.free(path);
        const created = try createWalFile(path);
        _ = std.os.linux.close(created);
    } else {
        // The clone's snapshot and the window's chain on temp ring k.
        try writeJ2Snapshot(&f.ctrl, host, index, x, &clone_states);
        const temp_idx = wal.tempAreaIdx(k, f.ctrl.wal_pairs);
        _ = try writeJ2Chain(&f.ctrl, host, index, temp_idx, x, x, tail_states[0], tail_states[1]);
    }

    // The pair area's state at the crash.
    const pair = j2Area(&f.ctrl, pair_idx);
    const temp = j2Area(&f.ctrl, wal.tempAreaIdx(k, f.ctrl.wal_pairs));
    switch (row) {
        // The old chain is the pair area's from the chain write above.
        .create_to_mark, .mark_to_commit, .commit_to_copy => {},
        .mid_copy => {
            // The copy started and tore: half of the data array and the first
            // two header lines.
            const half = pair.data.len / 2;
            @memcpy(pair.data[0..half], temp.data[0..half]);
            @memcpy(
                std.mem.sliceAsBytes(pair.headers[0..2]),
                std.mem.sliceAsBytes(temp.headers[0..2]),
            );
        },
        .copy_to_clear, .post_swap => {
            @memcpy(pair.data, temp.data);
            @memcpy(std.mem.sliceAsBytes(pair.headers), std.mem.sliceAsBytes(temp.headers));
        },
    }

    // The mark, when the handler pass had published it.
    switch (row) {
        .create_to_mark, .post_swap => {},
        else => try f.ctrl.publishAdoptionMark(host, index, k, x),
    }

    // The registry: the old line wins until the dump's rewrite commits.
    const old_dir = try f.ctrl.indexDirPath(index);
    defer allocator.free(old_dir);
    const old_snapshot = try wal.snapshotPath(allocator, old_dir, host, index, old_tag);
    defer allocator.free(old_snapshot);
    const old_wal = try wal.walPath(allocator, old_dir, host, index, old_tag);
    defer allocator.free(old_wal);
    const new_snapshot = try wal.snapshotPath(allocator, old_dir, host, index, x);
    defer allocator.free(new_snapshot);
    const new_wal = try wal.walPath(allocator, old_dir, host, index, x);
    defer allocator.free(new_wal);
    switch (row) {
        .create_to_mark, .mark_to_commit => try f.ctrl.rewriteRegistry(index, .{
            .host_idx = host,
            .snapshot_path = old_snapshot,
            .wal_path = old_wal,
            .state = old_tag,
        }),
        else => try f.ctrl.rewriteRegistry(index, .{
            .host_idx = host,
            .snapshot_path = new_snapshot,
            .wal_path = new_wal,
            .state = x,
        }),
    }

    // The crash and the full startup sequence: adoption rule, registry,
    // snapshot, writer, (bring-tail) and replay.
    try f.reopen();

    const ring_idx: u16 = 1 + index;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const logger = try f.ctrl.getLogger(ring_idx);
    defer dropTestLogger(&f.ctrl, logger);

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);

    try snapshot.recoverPair(&f.ctrl, &f.ctrl.rings[ring_idx], &logger.logger, index, host, &st);

    // Every row converges on the same recovered state: the same sessions and
    // the same walked head, by whichever branch.
    try std.testing.expectEqual(@as(u128, all_states[all_states.len - 1]), st.state);
    try std.testing.expectEqual(all_states.len, st.sessions.count());
    var reference = try j2State(&f.ctrl, &all_states);
    defer f.ctrl.deinitIndexState(&reference);
    try expectSameSessions(&reference, &st);

    // The mark is gone and the pair's writer resumes from the recovered head.
    try std.testing.expectEqual(@as(u8, 0), pairControlLine(&f.ctrl).snapshot_in_progress);
    try std.testing.expectEqual(@as(u128, all_states[all_states.len - 1]), f.ctrl.wal_writers[pair_idx].?.head);

    // The winning line is the old one before the commit and the new one after.
    const entries = (try f.ctrl.loadRegistry(index)).?;
    defer f.ctrl.freeRegistry(entries);
    const winner = resources.Controller.lastLineFor(entries, host).?;
    const expected_tag: u128 = switch (row) {
        .create_to_mark, .mark_to_commit => old_tag,
        else => x,
    };
    try std.testing.expectEqual(expected_tag, wal.walTagFromPath(winner.wal_path).?);
    try std.testing.expectEqual(expected_tag, winner.state);
}

test "the six crash-table rows all recover through the full startup sequence" {
    const rows = [_]J2Row{
        .create_to_mark,
        .mark_to_commit,
        .commit_to_copy,
        .mid_copy,
        .copy_to_clear,
        .post_swap,
    };
    for (rows) |row| try runJ2Row(row);
}

test "startup's bring-tail recovers the inter-write cut's surplus record" {
    const allocator = std.testing.allocator;

    var f: StartupPmem = undefined;
    try f.init(1);
    defer f.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const k: u32 = 0;
    const old_tag: u128 = 0x10;
    const x: u128 = 0x14;
    const old_states = [_]u128{ 0x11, 0x12, 0x13, 0x14, 0x15, 0x16 };
    const clone_states = [_]u128{ 0x11, 0x12, 0x13, 0x14 };
    const pair_idx = wal.areaIndex(host, index, 1);

    try f.ctrl.ensureIndexDir(index);
    try f.ctrl.acquireWalBattery();

    try writeJ2Snapshot(&f.ctrl, host, index, old_tag, &.{});
    _ = try writeJ2Chain(&f.ctrl, host, index, pair_idx, old_tag, old_tag, old_states[0], old_states[old_states.len - 1]);
    try writeJ2Snapshot(&f.ctrl, host, index, x, &clone_states);

    // The cut: the new side holds one record the old side never got.
    const temp_idx = wal.tempAreaIdx(k, f.ctrl.wal_pairs);
    _ = try writeJ2Chain(&f.ctrl, host, index, temp_idx, x, x, 0x15, 0x17);
    try f.ctrl.publishAdoptionMark(host, index, k, x);

    const dir = try f.ctrl.indexDirPath(index);
    defer allocator.free(dir);
    const old_snapshot = try wal.snapshotPath(allocator, dir, host, index, old_tag);
    defer allocator.free(old_snapshot);
    const old_wal = try wal.walPath(allocator, dir, host, index, old_tag);
    defer allocator.free(old_wal);
    try f.ctrl.rewriteRegistry(index, .{
        .host_idx = host,
        .snapshot_path = old_snapshot,
        .wal_path = old_wal,
        .state = old_tag,
    });

    try f.reopen();

    const ring_idx: u16 = 1 + index;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const logger = try f.ctrl.getLogger(ring_idx);
    defer dropTestLogger(&f.ctrl, logger);

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);

    try snapshot.recoverPair(&f.ctrl, &f.ctrl.rings[ring_idx], &logger.logger, index, host, &st);

    // The surplus is home: the old chain replays it, once, after the abort.
    try std.testing.expectEqual(@as(u128, 0x17), st.state);
    try std.testing.expectEqual(@as(usize, 7), st.sessions.count());
    var reference = try j2State(&f.ctrl, &.{ 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17 });
    defer f.ctrl.deinitIndexState(&reference);
    try expectSameSessions(&reference, &st);
    try std.testing.expectEqual(@as(u128, 0x17), f.ctrl.wal_writers[pair_idx].?.head);
}

test "the freeze ladder drains the window, revives at the swap and stops on relapse" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();
    try ctrl.initRing(2, 1);
    defer ctrl.rings[2].deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    // Both sides flush through the real ring: the drain has real completions
    // to step, not synchronous no-ops.
    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    old.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);
    new.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    var job_live = true;
    defer if (job_live) dropTestJob(&ctrl, job);
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var frame = testFrame(&ctrl, 1, logger, &sets);
    frame.snap.procedure = job;
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    var op: [1006]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 17 +% 1);
    try frame.snap.window.?.write(0x101, &op);
    try testing.expect(old.flush_in_flight and new.flush_in_flight);

    // The old side faults mid-window: the front freezes, the window serves on.
    old.faulted = true;
    frame.snap.onWriterFault(frame.host(), old);
    try testing.expectEqual(snapshot.Serve.frozen, frame.snap.serve);

    // The completion pass's bounded drain steps the real flushes before the
    // copy; the swap retires the faulted writer and revives the front.
    frame.snap.onReply(frame.host(), .{ .SnapshotDumped = .{} });
    pumpWindow(&frame);
    try testing.expect(frame.snap.window == null);
    try testing.expectEqual(snapshot.Serve.serving, frame.snap.serve);
    try testing.expectEqual(resources.SnapshotPhase.close_sent, job.phase);

    var el = snapshot.Elephant{ .ctrl = &ctrl, .log = &logger.logger, .ring_idx = 2 };
    const close_cqe = cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    const close_slot: u32 = @intCast(close_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(close_slot).SnapshotClose.job);
    ctrl.cross_slots.release(close_slot);
    el.closeSnapshot(job);
    job_live = false;

    const done_cqe = cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotReplyTimeout;
    stepCQE(&frame, done_cqe);
    try testing.expect(frame.snap.procedure == null);

    // A relapse after the swap finds no window and stops terminally.
    const live = ctrl.wal_writers[0].?;
    live.faulted = true;
    frame.snap.onWriterFault(frame.host(), live);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);
}

test "a stop mid-window completes the procedure on the control plane" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();
    try ctrl.initRing(2, 1);
    defer ctrl.rings[2].deinit();

    const logger = try ctrl.getLogger(1);
    defer dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    old.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);
    new.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    var job_live = true;
    defer if (job_live) dropTestJob(&ctrl, job);
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var frame = testFrame(&ctrl, 1, logger, &sets);
    frame.snap.procedure = job;
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    var op = j2Op(0x101);
    try frame.snap.window.?.write(0x101, &op);

    // A new-side flush fault is the ordinary terminal stop; ticks skip the
    // thread, but the procedure still completes on the control plane (rung 10).
    new.faulted = true;
    frame.snap.onWriterFault(frame.host(), new);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);

    frame.snap.onReply(frame.host(), .{ .SnapshotDumped = .{} });
    pumpWindow(&frame);
    try testing.expect(frame.snap.window == null);
    try testing.expectEqual(resources.SnapshotPhase.close_sent, job.phase);

    // The final close lands and the terminal reply clears the flag. The stop
    // stands: no swap revives a stopped thread.
    var el = snapshot.Elephant{ .ctrl = &ctrl, .log = &logger.logger, .ring_idx = 2 };
    const close_cqe = cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    ctrl.cross_slots.release(@intCast(close_cqe.res));
    el.closeSnapshot(job);
    job_live = false;

    const done_cqe = cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotReplyTimeout;
    stepCQE(&frame, done_cqe);
    try testing.expect(frame.snap.procedure == null);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);
}

test "a failed registry rename leaves the old line winning and recovery-correct" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);

    var cfg = try testConfig(dir, 1, 1, .{ .size_barrier = config.mib(1), .interval = config.seconds(3600), .slots = 2, .registry_keep = 8 });
    cfg.wal = .{ .shmem = .{ .shm = resources.testShmFor(dir) orelse return error.SkipZigTest, .dir = dir, .buffers = 2048, .hosts = 1, .lba = config.kib(1) } };
    const old_tag: u128 = 0x100;
    const states = [_]u128{ 0x101, 0x102, 0x103, 0x104 };
    const elephant_ring: u16 = 1 + cfg.indexes;

    // 19 framing bytes plus a 600 KiB payload fills exactly 600 one-KiB
    // buffers, so the record ends on a buffer boundary and is durable at once.
    const big_op_len: usize = 600 * 1024 - 19;
    const op = try allocator.alloc(u8, big_op_len);
    defer allocator.free(op);
    for (op, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 3);

    var old_wal_path: ?[:0]u8 = null;
    var fixed_registry: ?[]u8 = null;
    defer if (old_wal_path) |path| allocator.free(path);
    defer if (fixed_registry) |bytes| allocator.free(bytes);

    {
        var ctrl: resources.Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        try ctrl.initRing(1, 1);
        defer ctrl.rings[1].deinit();
        try ctrl.initRing(elephant_ring, 1);
        defer ctrl.rings[elephant_ring].deinit();

        const logger = try ctrl.getLogger(1);
        defer dropTestLogger(&ctrl, logger);

        var el = snapshot.Elephant{ .ctrl = &ctrl, .log = &logger.logger, .ring_idx = elephant_ring };

        var sets = [_]state.IndexState{undefined};
        try ctrl.initIndexState(&sets[0]);
        defer ctrl.deinitIndexState(&sets[0]);

        const pair = try openPairWriter(&ctrl, 0, 0, old_tag);
        pair.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

        // A prior committed line names the old pair.
        const index_dir = try ctrl.indexDirPath(0);
        defer allocator.free(index_dir);
        const old_snapshot = try wal.snapshotPath(allocator, index_dir, 0, 0, old_tag);
        defer allocator.free(old_snapshot);
        old_wal_path = try wal.walPath(allocator, index_dir, 0, 0, old_tag);
        try writeJ2Snapshot(&ctrl, 0, 0, old_tag, &.{});
        try ctrl.rewriteRegistry(0, .{
            .host_idx = 0,
            .snapshot_path = old_snapshot,
            .wal_path = old_wal_path.?,
            .state = old_tag,
        });
        const registry_path = try ctrl.registryPath(0);
        defer allocator.free(registry_path);
        fixed_registry = try readFileBytes(allocator, registry_path);

        var frame = testFrame(&ctrl, 1, logger, &sets);

        var i: usize = 0;
        while (i < 2) : (i += 1) {
            try pair.write(states[i], pair.head, op);
            sets[0].state = states[i];
            _ = try ctrl.applyIndexOp(&sets[0], .{ .create = .{ .compensator = "marker", .payload = op } });
            drainWriterQuiet(&frame, pair);
        }

        frame.snap.onTick(frame.host());
        const job = frame.snap.procedure orelse return error.SnapshotNotStarted;
        var job_live = true;
        defer if (job_live) dropTestJob(&ctrl, job);

        try pair.write(states[2], pair.head, op);
        sets[0].state = states[2];
        _ = try ctrl.applyIndexOp(&sets[0], .{ .create = .{ .compensator = "marker", .payload = op } });
        drainWriterQuiet(&frame, pair);

        const create_cqe = cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        ctrl.cross_slots.release(@intCast(create_cqe.res));
        el.createSnapshot(job);

        const fd_cqe = cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        stepCQE(&frame, fd_cqe);

        try frame.snap.window.?.write(states[3], op);
        pumpWindow(&frame);

        // The rewrite's pending write succeeds; the rename is where it fails.
        ctrl.test_fail_registry_rename = true;
        const dump_cqe = cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        ctrl.cross_slots.release(@intCast(dump_cqe.res));
        el.dumpSnapshot(job);
        ctrl.test_fail_registry_rename = false;

        const abandon_cqe = cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        stepCQE(&frame, abandon_cqe);
        pumpWindow(&frame);

        // Unwind B: the window reverts, the new writer closes and cleanup is
        // dispatched. The committed line never changed.
        try testing.expect(frame.snap.window == null);
        try testing.expectEqual(resources.SnapshotPhase.cleanup_sent, job.phase);
        try testing.expect(pairControlLine(&ctrl).snapshot_in_progress == 0);

        const cleanup_cqe = cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        ctrl.cross_slots.release(@intCast(cleanup_cqe.res));
        el.cleanupSnapshot(job);
        job_live = false;

        const done_cqe = cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        stepCQE(&frame, done_cqe);
        try testing.expect(frame.snap.procedure == null);

        // The pending staging file is junk; the fixed registry still carries
        // the old line, byte for byte.
        const pending = try ctrl.registryPendingPath(0);
        defer allocator.free(pending);
        try testing.expect(fileExists(pending));
        const after_registry_path = try ctrl.registryPath(0);
        defer allocator.free(after_registry_path);
        const after = try readFileBytes(allocator, after_registry_path);
        defer allocator.free(after);
        try testing.expectEqualSlices(u8, fixed_registry.?, after);
        try testing.expect(fileExists(old_wal_path.?));
    }

    // Recovery is correct on the previous pair: every durable event was
    // written to it too (new first, then old), so nothing is lost.
    {
        var ctrl: resources.Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        try ctrl.initRing(1, 1);
        defer ctrl.rings[1].deinit();
        const logger = try ctrl.getLogger(1);
        defer dropTestLogger(&ctrl, logger);

        var st: state.IndexState = undefined;
        try ctrl.initIndexState(&st);
        defer ctrl.deinitIndexState(&st);

        try snapshot.recoverPair(&ctrl, &ctrl.rings[1], &logger.logger, 0, 0, &st);

        try testing.expectEqual(@as(u128, states[3]), st.state);
        try testing.expectEqual(states.len, st.sessions.count());
        var reference: state.IndexState = undefined;
        try ctrl.initIndexState(&reference);
        defer ctrl.deinitIndexState(&reference);
        for (states) |s| {
            reference.state = s;
            _ = try ctrl.applyIndexOp(&reference, .{ .create = .{ .compensator = "marker", .payload = op } });
        }
        try expectSameSessions(&reference, &st);
    }
}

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
const LinkFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    logger: *resources.LoggerStuff = undefined,
    sets: [2]state.IndexState = undefined,
    frame: Frame = undefined,

    fn init(self: *LinkFixture, dir: []const u8) !void {
        try self.initOnPort(dir, 7001);
    }

    fn initOnPort(self: *LinkFixture, dir: []const u8, peer_port: u16) !void {
        self.cfg = try clusterTestConfig(dir);
        self.cfg.cluster.?.peer_port = peer_port;
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        try self.ctrl.initRing(1, 1);
        self.logger = try self.ctrl.getLogger(1);
        for (&self.sets) |*st| try self.ctrl.initIndexState(st);
        self.frame = testFrame(&self.ctrl, 1, self.logger, &self.sets);
        // `runThread` opens the gate before `INITIALIZED`; a fixture that
        // accepts links has to open it the same way.
        self.ctrl.setAccepting(self.frame.index_idx, true);
    }

    fn deinit(self: *LinkFixture) void {
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        dropTestLogger(&self.ctrl, self.logger);
        self.ctrl.rings[1].deinit();
        self.ctrl.deinit();
    }

    fn entry(self: *LinkFixture) !*cluster_transport.LinkEntry {
        return self.ctrl.link_tables[0].acquire(1, 0);
    }
};

fn socketPair() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    const res = std.os.linux.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (std.os.linux.errno(res) != .SUCCESS) return error.SocketPairFailed;
    return fds;
}

fn listenLoopback() !struct { fd: posix.fd_t, port: u16 } {
    const fd = try zigring.createTCPServerSocket();
    errdefer _ = std.os.linux.close(fd);

    const ip = std.Io.net.Ip4Address.loopback(0);
    var addr = posix.sockaddr.in{
        .family = posix.AF.INET,
        .port = 0,
        .addr = @bitCast(ip.bytes),
    };

    const bind_res = std.os.linux.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    if (std.os.linux.errno(bind_res) != .SUCCESS) return error.BindFailed;
    const listen_res = std.os.linux.listen(fd, 8);
    if (std.os.linux.errno(listen_res) != .SUCCESS) return error.ListenFailed;

    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    const name_res = std.os.linux.getsockname(fd, @ptrCast(&addr), &len);
    if (std.os.linux.errno(name_res) != .SUCCESS) return error.GetSockNameFailed;

    return .{ .fd = fd, .port = std.mem.nativeToBig(u16, addr.port) };
}

fn readExact(fd: posix.fd_t, dst: []u8) !void {
    var got: usize = 0;
    while (got < dst.len) {
        const n = try posix.read(fd, dst[got..]);
        if (n == 0) return error.EndOfStream;
        got += n;
    }
}

fn writeExact(fd: posix.fd_t, src: []const u8) !void {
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

fn pumpDial(frame: *Frame, wait: DialWait, deadline_ns: u64) void {
    while (zigring.monotonicNs() < deadline_ns) {
        if (wait.ready()) return;
        if (frame.ring.ring.popCQE()) |cqe| {
            stepCQE(frame, cqe);
            continue;
        }
        std.atomic.spinLoopHint();
    }
}

test "the dialer greets and installs the link on an ok verdict" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    const listener = try listenLoopback();
    defer _ = std.os.linux.close(listener.fd);

    var f: LinkFixture = undefined;
    try f.initOnPort(dir, listener.port);
    defer f.deinit();

    dialPeers(&f.frame);

    const accepted_raw = std.os.linux.accept(listener.fd, null, null);
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(accepted_raw));
    const peer: posix.fd_t = @intCast(accepted_raw);
    defer _ = std.os.linux.close(peer);

    const entry = f.ctrl.link_tables[0].get(1).?;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    pumpDial(&f.frame, .{ .entry = entry, .step = .greeted }, deadline);
    try testing.expect(entry.greet_task != null);

    var greet_bytes: [cluster_transport.GREET_LEN]u8 = undefined;
    try readExact(peer, &greet_bytes);
    const greet = cluster_transport.decodeGreet(&greet_bytes);
    try testing.expectEqual(cluster_transport.VERSION, greet.version);
    try testing.expectEqual(@as(u8, 0), greet.host_idx);
    try testing.expectEqual(@as(u16, 0), greet.index_idx);
    try testing.expectEqual(f.ctrl.cfg.ring_ops_exponent, greet.ring_ops_exponent);

    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = 1,
        .index_idx = 0,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .verdict = .ok,
        .compensators_digest = f.ctrl.compensators_digest,
    }, &reply_bytes);
    try writeExact(peer, &reply_bytes);

    pumpDial(&f.frame, .{ .entry = entry, .step = .up }, deadline);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expectEqual(cluster_transport.RETRY_MIN, entry.retry_backoff);
    // The handshake proved the peer alive: the dialer's side arms the
    // keepalive on `up` (§4.8).
    try testing.expect(entry.keepalive_task != null);
    cancelKeepalive(&f.frame, entry);
}

test "a non-ok verdict closes the dial and arms the retry" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    const listener = try listenLoopback();
    defer _ = std.os.linux.close(listener.fd);

    var f: LinkFixture = undefined;
    try f.initOnPort(dir, listener.port);
    defer f.deinit();

    dialPeers(&f.frame);

    const accepted_raw = std.os.linux.accept(listener.fd, null, null);
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(accepted_raw));
    const peer: posix.fd_t = @intCast(accepted_raw);
    defer _ = std.os.linux.close(peer);

    const entry = f.ctrl.link_tables[0].get(1).?;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    pumpDial(&f.frame, .{ .entry = entry, .step = .greeted }, deadline);
    try testing.expect(entry.greet_task != null);

    var greet_bytes: [cluster_transport.GREET_LEN]u8 = undefined;
    try readExact(peer, &greet_bytes);

    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = 1,
        .index_idx = 0,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .verdict = .host_index_squatting,
        .compensators_digest = f.ctrl.compensators_digest,
    }, &reply_bytes);
    try writeExact(peer, &reply_bytes);

    pumpDial(&f.frame, .{ .entry = entry, .step = .retry }, deadline);
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(entry.retry_task != null);
    try testing.expectEqual(cluster_transport.RETRY_MIN * 2, entry.retry_backoff);
}

test "the dial backoff doubles to the cap" {
    try std.testing.expectEqual(cluster_transport.RETRY_MIN * 2, nextBackoff(cluster_transport.RETRY_MIN));
    try std.testing.expectEqual(cluster_transport.RETRY_MAX, nextBackoff(cluster_transport.RETRY_MAX));
    try std.testing.expectEqual(cluster_transport.RETRY_MAX, nextBackoff(cluster_transport.RETRY_MAX / 2));
}

test "the send path encodes a frame and advances the sequence" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const entry = try f.entry();
    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);
    entry.fd = res_handle.adopt(fds[0]);
    entry.state = .up;

    try sendFrame(&f.frame, entry, cluster_transport.OP_PULSE_ACK, &.{}, null);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expect(entry.sendBusy(0));

    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const got = try std.posix.read(fds[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.FRAME_MIN), got);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, buf[0..2], .little));
    try testing.expectEqual(@as(u16, cluster_transport.FRAME_MIN), std.mem.readInt(u16, buf[2..4], .little));
    try testing.expectEqual(cluster_transport.OP_PULSE_ACK, buf[21]);

    const cqe = cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SendCqeTimeout;
    onFrameSend(&f.frame, entry, entry.epoch, cqe);
    try testing.expect(!entry.sendBusy(0));
    try testing.expectEqual(@as(?u64, null), entry.send_task[0]);
}

test "the send path reports backpressure when every buffer is busy" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const entry = try f.entry();
    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);
    entry.fd = res_handle.adopt(fds[0]);
    entry.state = .up;

    var seq: u16 = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, true);
    try testing.expectError(
        error.Backpressure,
        sendFrame(&f.frame, entry, cluster_transport.OP_PULSE_ACK, &.{}, null),
    );
}

test "the drain delivers a committed frame and advances the cursor" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const entry = try f.entry();
    entry.state = .up;

    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_PULSE_ACK,
        .op_payload = &.{},
    });
    try entry.reorder.push(0, wire[0..len]);

    drainFrames(&f.frame, entry);
    try testing.expect(entry.acked);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
}

test "an unknown op code is a link death and a consensus op is retried" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const entry = try f.entry();
    entry.state = .up;

    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    var len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_PULSE,
        .op_payload = &.{},
    });
    // `0x80..0xFF` has no class, so no encoder emits it; a hostile peer can.
    wire[21] = 0x80;
    try testing.expectEqual(DispatchResult.death, dispatchFrame(&f.frame, entry, wire[0..len]));

    // A consensus op is retried until the class switch lands (§8.1).
    len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_CREATE,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
    });
    try testing.expectEqual(DispatchResult.retry, dispatchFrame(&f.frame, entry, wire[0..len]));
}

test "a valid peer link is greeted ok and goes up on the send completion" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);

    onPeerLink(&f.frame, .{
        .fd = fds[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });

    const entry = f.ctrl.link_tables[0].get(1) orelse return error.MissingLinkEntry;
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    const reply = try cluster_transport.decodeReply(&entry.reply);
    try testing.expectEqual(cluster_transport.Verdict.ok, reply.verdict);
    try testing.expectEqual(f.ctrl.cfg.ring_ops_exponent, reply.ring_ops_exponent);

    var buf: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(fds[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);

    const cqe = cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.GreetingCqeTimeout;
    onGreetingSend(&f.frame, entry, entry.epoch, cqe);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expect(entry.recv_task != null);
    // The acceptor arms its own keepalive on the same transition.
    try testing.expect(entry.keepalive_task != null);
    cancelKeepalive(&f.frame, entry);
}

test "a peer link with a bad source is rejected with peer_address_mismatch" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);

    onPeerLink(&f.frame, .{
        .fd = fds[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = false,
    });

    const entry = f.ctrl.link_tables[0].get(1) orelse return error.MissingLinkEntry;
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    const reply = try cluster_transport.decodeReply(&entry.reply);
    try testing.expectEqual(cluster_transport.Verdict.peer_address_mismatch, reply.verdict);

    var buf: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(fds[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);

    const cqe = cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.GreetingCqeTimeout;
    onGreetingSend(&f.frame, entry, entry.epoch, cqe);
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
}

test "a peer link with a foreign ring exponent is rejected" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);

    onPeerLink(&f.frame, .{
        .fd = fds[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent + 1,
        .source_ok = true,
    });

    const entry = f.ctrl.link_tables[0].get(1) orelse return error.MissingLinkEntry;
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    const reply = try cluster_transport.decodeReply(&entry.reply);
    try testing.expectEqual(cluster_transport.Verdict.ring_ops_mismatch, reply.verdict);

    var buf: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(fds[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);

    const cqe = cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.GreetingCqeTimeout;
    onGreetingSend(&f.frame, entry, entry.epoch, cqe);
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
}

test "the peer link check reads the accept gate" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    // A WAL that left `.serving` and a soft drain both drop the gate, so a
    // candidate arriving then is refused on the spot: no entry is created and
    // the peer reads end of stream.
    f.ctrl.setAccepting(f.frame.index_idx, false);
    try testing.expectEqual(snapshot.Serve.serving, f.frame.snap.serve);

    const refused = try socketPair();
    defer _ = std.os.linux.close(refused[1]);
    onPeerLink(&f.frame, .{
        .fd = refused[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });

    try testing.expect(f.ctrl.link_tables[0].get(1) == null);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try std.posix.read(refused[1], &byte));

    // The same candidate goes up once the gate opens: the check reads the
    // gate itself, not the WAL state it is derived from.
    f.ctrl.setAccepting(f.frame.index_idx, true);
    const accepted = try socketPair();
    defer _ = std.os.linux.close(accepted[1]);
    onPeerLink(&f.frame, .{
        .fd = accepted[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });

    const entry = f.ctrl.link_tables[0].get(1) orelse return error.MissingLinkEntry;
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);

    var buf: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(accepted[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);
    try testing.expectEqual(cluster_transport.Verdict.ok, (try cluster_transport.decodeReply(&buf)).verdict);

    const cqe = cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.GreetingCqeTimeout;
    onGreetingSend(&f.frame, entry, entry.epoch, cqe);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    cancelKeepalive(&f.frame, entry);
}

/// Sets up an established link between the entry and a live socket pair: the
/// entry holds one end, the test drives the peer on the other.
fn establishedLink(f: *LinkFixture) !struct { entry: *cluster_transport.LinkEntry, fds: [2]posix.fd_t } {
    const entry = try f.entry();
    const fds = try socketPair();
    entry.fd = res_handle.adopt(fds[0]);
    entry.state = .up;
    return .{ .entry = entry, .fds = fds };
}

test "a duplicate candidate parks without a receive arm and probes the link" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    const cand = try socketPair();
    defer _ = std.os.linux.close(cand[1]);

    onPeerLink(&f.frame, .{
        .fd = cand[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });

    // The established link is untouched and still `up`; the candidate is
    // parked with its socket and without a receive arm of its own.
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expectEqual(cluster_transport.LinkState.parked, entry.candidate_state);
    try testing.expectEqual(cand[0], res_handle.borrow(&entry.candidate_fd));
    try testing.expectEqual(@as(?u64, null), entry.recv_task);
    try testing.expect(entry.predicate_task != null);

    // The probe is a pulse on the established link, consuming a `seq_id`.
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const got = try std.posix.read(live.fds[1], &wire);
    try testing.expectEqual(@as(usize, cluster_transport.FRAME_MIN), got);
    try testing.expectEqual(cluster_transport.OP_PULSE, wire[21]);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, wire[0..2], .little));
}

test "an acknowledged probe rejects the candidate and keeps the link" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    const cand = try socketPair();
    defer _ = std.os.linux.close(cand[1]);

    onPeerLink(&f.frame, .{
        .fd = cand[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });
    try testing.expectEqual(cluster_transport.LinkState.parked, entry.candidate_state);

    // The peer answers the pulse: the acknowledgement is any inbound frame,
    // here delivered through the link's own reorder stream.
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_PULSE_ACK,
        .op_payload = &.{},
    });
    try entry.reorder.push(0, wire[0..len]);
    entry.pushed_absolute = 1;

    drainLinks(&f.frame);

    // The link survives, its clock is cancelled, and the candidate is answered.
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.candidate_state);
    try testing.expectEqual(@as(?u64, null), entry.predicate_task);
    // The acknowledgement is shared with the keepalive clock (§4.8): rejecting
    // the candidate must not spend it.
    try testing.expect(entry.acked);

    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(cand[1], &reply_bytes);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);
    const reply = try cluster_transport.decodeReply(&reply_bytes);
    try testing.expectEqual(cluster_transport.Verdict.host_index_squatting, reply.verdict);

    // The candidate is closed only after its verdict left whole.
    const reply_task = entry.candidate_reply_task orelse return error.MissingCandidateReply;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (entry.candidate_reply_task != null) {
        const cqe = cqeBefore(&f.ctrl.rings[1].ring, deadline) orelse return error.CqeTimeout;
        if (cqe.taskIdx() == reply_task) {
            onPulse(&f.frame, entry, cqe);
        } else {
            stepCQE(&f.frame, cqe);
        }
    }
    try testing.expect(!entry.candidate_fd.isHeld());
    try testing.expectEqual(cluster_transport.LinkState.none, entry.candidate_state);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expect(entry.fd.isHeld());
}

test "a timed-out probe installs the candidate at absolute zero" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;
    const old_fd = live.fds[0];
    const old_epoch = entry.epoch;

    // Frames from the old connection moved both counters off zero.
    entry.seq_abs = 7;
    entry.delivered = 3;
    entry.pushed_absolute = 5;
    const old_wire = try cluster_transport.encodeFrame(entry.sendBuffer(0), .{
        .seq_id = 6,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_PULSE_ACK,
        .op_payload = &.{},
    });
    try entry.reorder.push(2, entry.sendBuffer(0)[0..old_wire]);
    entry.pushed_absolute = 3;

    const cand = try socketPair();
    defer _ = std.os.linux.close(cand[1]);

    onPeerLink(&f.frame, .{
        .fd = cand[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });
    const predicate_task = entry.predicate_task orelse return error.MissingPredicateTimer;

    // The deadline fires before any acknowledgement arrives.
    onPredicateTimeout(&f.frame, entry, old_epoch, .{
        .user_data = predicate_task,
        .res = 0,
        .flags = 0,
    });

    // The candidate owns the link now and the old connection is retired.
    try testing.expectEqual(cand[0], res_handle.borrow(&entry.fd));
    try testing.expect(res_handle.borrow(&entry.fd) != old_fd);
    try testing.expect(!entry.candidate_fd.isHeld());
    try testing.expectEqual(cluster_transport.LinkState.none, entry.candidate_state);
    try testing.expectEqual(old_epoch +% 1, entry.epoch);
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(@as(u64, 0), entry.delivered);
    try testing.expectEqual(@as(u64, 0), entry.pushed_absolute);
    try testing.expectEqual(@as(u64, 0), entry.reorder.wave);

    const reply = try cluster_transport.decodeReply(&entry.reply);
    try testing.expectEqual(cluster_transport.Verdict.ok, reply.verdict);

    // The greeting goes `up` on its own completion, with a fresh receive.
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (entry.state != .up) {
        const cqe = cqeBefore(&f.ctrl.rings[1].ring, deadline) orelse return error.CqeTimeout;
        stepCQE(&f.frame, cqe);
    }
    try testing.expect(entry.recv_task != null);
}

test "a keepalive tick sends a pulse and clears the acknowledgement" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    armKeepalive(&f.frame, entry);
    const task = entry.keepalive_task orelse return error.MissingKeepalive;
    // The handshake is the first acknowledgement the clock spends.
    try testing.expect(entry.acked);
    try testing.expectEqual(
        @as(i64, @intCast(@divTrunc(f.cfg.cluster.?.keepalive_interval.value(), std.time.ns_per_s))),
        @as(i64, entry.keepalive_spec.sec),
    );

    // A normal tick: the multishot is still armed, so `hasMore` stays set.
    onKeepaliveTick(&f.frame, entry, entry.epoch, .{
        .user_data = task,
        .res = -@as(i32, @intCast(@backingInt(std.os.linux.E.TIME))),
        .flags = 2,
    });

    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expect(!entry.acked);
    try testing.expect(!entry.keepalive_pending);
    try testing.expectEqual(task, entry.keepalive_task.?);

    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const got = try std.posix.read(live.fds[1], &wire);
    try testing.expectEqual(@as(usize, cluster_transport.FRAME_MIN), got);
    try testing.expectEqual(cluster_transport.OP_PULSE, wire[21]);

    // The peer's acknowledgement re-arms the flag for the next tick.
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 1, .state = 0 },
        .op_code = cluster_transport.OP_PULSE_ACK,
        .op_payload = &.{},
    });
    try entry.reorder.push(0, wire[0..len]);
    entry.pushed_absolute = 1;
    drainLinks(&f.frame);
    try testing.expect(entry.acked);

    cancelKeepalive(&f.frame, entry);
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
}

test "a keepalive tick without an acknowledgement kills the link" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    armKeepalive(&f.frame, entry);
    const task = entry.keepalive_task orelse return error.MissingKeepalive;
    entry.acked = false;

    onKeepaliveTick(&f.frame, entry, entry.epoch, .{
        .user_data = task,
        .res = -@as(i32, @intCast(@backingInt(std.os.linux.E.TIME))),
        .flags = 2,
    });

    // §3.6's teardown ran: the descriptor is retired, the stream returns to
    // absolute zero and the ticker is canceled.
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
    try testing.expect(!entry.keepalive_pending);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
}

test "the canceled keepalive's final completion releases its slot" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    armKeepalive(&f.frame, entry);
    const task = entry.keepalive_task orelse return error.MissingKeepalive;
    cancelKeepalive(&f.frame, entry);
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
    try testing.expect(f.frame.ring.slots.get(task) != null);

    // The kernel's final completion of a canceled unlimited ticker.
    onKeepaliveTick(&f.frame, entry, entry.epoch, .{
        .user_data = task,
        .res = -@as(i32, @intCast(@backingInt(std.os.linux.E.CANCELED))),
        .flags = 0,
    });
    try testing.expect(f.frame.ring.slots.get(task) == null);
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
}

test "a backpressured keepalive pulse is retried on the next pass" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    armKeepalive(&f.frame, entry);
    var seq: u16 = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, true);

    sendKeepalivePulse(&f.frame, entry);
    // Nothing left the ring, so the acknowledgement is not spent yet.
    try testing.expect(entry.keepalive_pending);
    try testing.expect(entry.acked);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);

    seq = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, false);
    drainLinks(&f.frame);
    try testing.expect(!entry.keepalive_pending);
    try testing.expect(!entry.acked);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);

    cancelKeepalive(&f.frame, entry);
}
/// Whether the descriptor has already been closed: the kernel answer the
/// teardown tests use to prove a close landed.
fn fdClosed(fd: posix.fd_t) bool {
    return std.os.linux.errno(std.os.linux.fcntl(fd, std.os.linux.F.GETFD, 0)) == .BADF;
}

test "the drain closes every link and reaps the close completions" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;
    armKeepalive(&f.frame, entry);

    // A duplicate candidate parked by the switch predicate is a descriptor the
    // entry still owns, so the drain must retire it too.
    const cand = try socketPair();
    defer _ = std.os.linux.close(cand[1]);
    onPeerLink(&f.frame, .{
        .fd = cand[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });
    try testing.expectEqual(cluster_transport.LinkState.parked, entry.candidate_state);

    // One packet the link had queued, so the drain meets a live send too.
    try sendFrame(&f.frame, entry, cluster_transport.OP_PULSE, &.{}, null);

    teardownLinks(&f.frame);

    // §3.7: both descriptors are retired, the link is dead and the stream
    // state returns to absolute zero; the ticker is gone.
    try testing.expect(f.frame.links_closed);
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    try testing.expect(!entry.candidate_fd.isHeld());
    try testing.expectEqual(cluster_transport.LinkState.none, entry.candidate_state);
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(@as(u64, 0), entry.reorder.wave);

    // The closes are SQEs of their own: step them until the kernel reports both
    // descriptors gone, which proves the completions were reaped, not leaked.
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (zigring.monotonicNs() < deadline) {
        if (f.frame.ring.ring.popCQE()) |cqe| {
            stepCQE(&f.frame, cqe);
            continue;
        }
        if (fdClosed(live.fds[0]) and fdClosed(cand[0])) break;
        std.atomic.spinLoopHint();
    }
    try testing.expect(fdClosed(live.fds[0]));
    try testing.expect(fdClosed(cand[0]));
}

test "a hand-over that raced the drain is closed, never greeted" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const cand = try socketPair();
    defer _ = std.os.linux.close(cand[1]);

    closeLinks(&f.frame);
    onPeerLink(&f.frame, .{
        .fd = cand[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });

    // The final drain's hand-over is a plain close: no entry, no greeting.
    try testing.expect(fdClosed(cand[0]));
    try testing.expect(f.ctrl.link_tables[0].get(1) == null);
}

/// The consensus half of the index fixture: two log replicas, the driver that
/// authors into this thread's own one, and the client pool the recording path
/// answers through.
const ReplicaFixture = struct {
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
    fn init(self: *ReplicaFixture, own: u16) !void {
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
        try self.ctrl.initClientPool(self.frame.index_idx);
        self.frame.pool = self.ctrl.clientPool(self.frame.index_idx);
        self.ctrl.setAccepting(self.frame.index_idx, true);
    }

    fn deinit(self: *ReplicaFixture) void {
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
    fn attach(self: *ReplicaFixture, peer: u8, fds: [2]posix.fd_t) !*cluster_transport.LinkEntry {
        const entry = try self.ctrl.link_tables[0].acquire(peer, self.frame.index_idx);
        entry.fd = res_handle.adopt(fds[0]);
        entry.state = .up;
        return entry;
    }
};

const mirror_peers = [_][]const u8{ "127.0.0.1", "" };

/// Spins until every send buffer of `entry` is free: the frames a publish
/// submitted have left the process, so the peer end can be read.
fn pumpSends(frame: *Frame, entry: *cluster_transport.LinkEntry, deadline_ns: u64) bool {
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
fn readFrame(fd: posix.fd_t, dst: []u8) !usize {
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

test "a client create is recorded through the driver and applied on every replica" {
    const testing = std.testing;

    var author: ReplicaFixture = undefined;
    try author.init(0);
    defer author.deinit();
    var replica: ReplicaFixture = undefined;
    try replica.init(1);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const to_replica = try author.attach(1, outward);

    const inward = try socketPair();
    defer _ = std.os.linux.close(inward[1]);
    const to_author = try replica.attach(0, inward);

    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // The client's create enters the recording path: the author admits it,
    // plans the record, commits it and hands it to the link. Nothing is applied
    // yet, because the mirror has not voted.
    recordClientOp(&author.frame, author.frame.pool.?, 0, .{
        .op = .create,
        .args = .{ .create = .{ .correlation_id = 11, .compensator = "marker", .payload = "hello" } },
    });
    try testing.expectEqual(@as(u64, 3), author.logic.logs[0].status.tail);
    try testing.expectEqual(state.OpStatus.none, author.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u16, 1), author.logic.logs[0].statusAt(1).hopes);
    try testing.expectEqual(state.OpStatus.committed, author.logic.logs[0].statusAt(2).status);
    try testing.expectEqual(@as(usize, 0), author.frame.data_sets[0].sessions.count());

    // The record and the `Nop` successor the depth-one queue needs.
    var record: [cluster_transport.FRAME_CAP]u8 = undefined;
    var successor: [cluster_transport.FRAME_CAP]u8 = undefined;
    try testing.expect(pumpSends(&author.frame, to_replica, deadline));
    const record_len = try readFrame(outward[1], &record);
    const successor_len = try readFrame(outward[1], &successor);
    try testing.expectEqual(cluster_transport.OP_CREATE, record[21]);
    try testing.expectEqual(cluster_transport.OP_NOP, successor[21]);
    try testing.expectEqual(@backingInt(state.LogOpTag.create), record[22]);

    // The replica places both on its copy of the author's log: the record waits
    // for the author's envelope, the successor is decided by its type.
    try to_author.reorder.push(0, record[0..record_len]);
    drainFrames(&replica.frame, to_author);
    try testing.expectEqual(@as(u64, 2), replica.logic.logs[0].status.tail);
    try testing.expectEqual(state.OpStatus.none, replica.logic.logs[0].statusAt(1).status);

    try to_author.reorder.push(1, successor[0..successor_len]);
    drainFrames(&replica.frame, to_author);
    try testing.expectEqual(@as(u64, 3), replica.logic.logs[0].status.tail);
    try testing.expectEqual(state.OpStatus.committed, replica.logic.logs[0].statusAt(2).status);
    // A replica authors nothing on a foreign log.
    try testing.expectEqual(@as(usize, 0), replica.frame.data_sets[0].sessions.count());

    // The vote reaches the author: the position is at quorum, the record
    // applies and the carrier that tells the replica is written.
    var vote: [cluster_transport.FRAME_CAP]u8 = undefined;
    try testing.expect(pumpSends(&replica.frame, to_author, deadline));
    const vote_len = try readFrame(inward[1], &vote);
    try testing.expectEqual(cluster_transport.OP_DECISION, vote[21]);

    try to_replica.reorder.push(0, vote[0..vote_len]);
    drainFrames(&author.frame, to_replica);
    try testing.expectEqual(@as(usize, 1), author.frame.data_sets[0].sessions.count());
    try testing.expectEqual(@as(u128, 1), author.frame.data_sets[0].state);

    // The carrier carries the author's decision bits to the replica, which
    // applies the very same record.
    var carrier: [cluster_transport.FRAME_CAP]u8 = undefined;
    try testing.expect(pumpSends(&author.frame, to_replica, deadline));
    const carrier_len = try readFrame(outward[1], &carrier);
    try testing.expectEqual(cluster_transport.OP_NOP, carrier[21]);

    try to_author.reorder.push(2, carrier[0..carrier_len]);
    drainFrames(&replica.frame, to_author);
    try testing.expectEqual(@as(usize, 1), replica.frame.data_sets[0].sessions.count());
    try testing.expectEqual(author.frame.data_sets[0].state, replica.frame.data_sets[0].state);
}

test "a duplicate consensus record is placed once and voted once" {
    const testing = std.testing;

    var author: ReplicaFixture = undefined;
    try author.init(0);
    defer author.deinit();
    var replica: ReplicaFixture = undefined;
    try replica.init(1);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const to_replica = try author.attach(1, outward);

    const inward = try socketPair();
    defer _ = std.os.linux.close(inward[1]);
    const to_author = try replica.attach(0, inward);

    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    recordClientOp(&author.frame, author.frame.pool.?, 0, .{
        .op = .create,
        .args = .{ .create = .{ .correlation_id = 3, .compensator = "marker", .payload = "x" } },
    });

    var record: [cluster_transport.FRAME_CAP]u8 = undefined;
    var successor: [cluster_transport.FRAME_CAP]u8 = undefined;
    try testing.expect(pumpSends(&author.frame, to_replica, deadline));
    const record_len = try readFrame(outward[1], &record);
    _ = try readFrame(outward[1], &successor);

    try to_author.reorder.push(0, record[0..record_len]);
    drainFrames(&replica.frame, to_author);
    try testing.expectEqual(@as(u64, 2), replica.logic.logs[0].status.tail);

    // A resent frame names a position the replica already carries: it is
    // consumed without a second placement or a second vote.
    const votes_before = to_author.seq_abs;
    try to_author.reorder.push(1, record[0..record_len]);
    drainFrames(&replica.frame, to_author);
    try testing.expectEqual(@as(u64, 2), replica.logic.logs[0].status.tail);
    try testing.expectEqual(votes_before, to_author.seq_abs);
}

/// The parts of one answer frame a session test asserts on, copied out of the
/// borrowed decode.
const AnswerView = struct {
    op: client_protocol.Op,
    code: ?client_protocol.Code = null,
    session_id: u128 = 0,
    correlation_id: u64 = 0,
};

/// Writes one client frame to the fixture's peer end.
fn sendOp(fx: *ClientFixture, op: client_protocol.Op, args: client_protocol.Args) !void {
    try sendOpOn(fx, 0, op, args);
}

/// Writes one client frame to the peer end of the connection at `peer_idx`: a
/// test that broke the first connection keeps talking over the one that
/// replaced it.
fn sendOpOn(fx: *ClientFixture, peer_idx: usize, op: client_protocol.Op, args: client_protocol.Args) !void {
    var storage: [client_protocol.FRAME_CAP]u8 = undefined;
    const len = try client_protocol.encodeFrame(&storage, op, args);
    try res_handle.writeAll(fx.peer(peer_idx), storage[0..len]);
}

/// Reads and decodes one answer frame.
fn readOp(fx: *ClientFixture, deadline_ns: u64) !AnswerView {
    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const len = try readAnswer(fx.peer(0), &body, deadline_ns);
    const decoded = try client_protocol.decode(body[0..len]);

    var view: AnswerView = .{ .op = decoded.op };
    switch (decoded.args) {
        .commit_create => |value| {
            view.correlation_id = value.correlation_id;
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        .commit_append => |value| {
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        .commit_overwrite => |value| {
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        .commit_close => |value| {
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        .commit_repeat => |value| {
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        .commit_pulse => |value| {
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        else => {},
    }
    return view;
}

/// Creates one session through the wire and returns the id its commit named.
fn createSession(fx: *ClientFixture, deadline_ns: u64, payload: []const u8) !u128 {
    return createNamed(fx, "marker", payload, deadline_ns);
}

/// Creates one session of `name` through the wire and returns the id its commit
/// named.
fn createNamed(fx: *ClientFixture, name: []const u8, payload: []const u8, deadline_ns: u64) !u128 {
    try sendOp(fx, .create, .{ .create = .{
        .correlation_id = 1,
        .compensator = name,
        .payload = payload,
    } });
    driveIndex(fx, deadline_ns);
    const answer = try readOp(fx, deadline_ns);
    try std.testing.expectEqual(client_protocol.Op.commit_create, answer.op);
    try std.testing.expectEqual(@as(?client_protocol.Code, null), answer.code);
    return answer.session_id;
}

/// Parks the session in the replay queue and then lets the driver compensate it
/// under `new_id`: exactly the state a delivery attempt starts from.
fn compensateQueued(fx: *ClientFixture, session_id: u128, new_id: u128) !void {
    const parked = try fx.logic.onMutation(0, .{ .repeat = .{
        .session_id = session_id,
        .retry_time = 1,
    } });
    commitPlans(&fx.frame, 0, parked.slice());
    finishBatch(&fx.frame, 0);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    const compensated = try fx.logic.onMutation(0, .{ .compensate = .{
        .new_id = new_id,
        .original_id = session_id,
    } });
    commitPlans(&fx.frame, 0, compensated.slice());
    finishBatch(&fx.frame, 0);
    try std.testing.expect(fx.set.sessions.get(new_id) != null);
}

/// The parts of one delivery frame a test asserts on, copied out of the borrowed
/// decode.
const DeliveryView = struct {
    session_id: u128 = 0,
    head: ?client_protocol.Head = null,
    seq_id: u64 = 0,
    final: bool = false,
    payload: [client_protocol.FRAME_CAP]u8 = undefined,
    payload_len: usize = 0,

    fn payloadBytes(self: *const DeliveryView) []const u8 {
        return self.payload[0..self.payload_len];
    }
};

/// Reads and decodes one delivery frame from the fixture's `peer_idx` end.
fn readDelivery(fx: *ClientFixture, peer_idx: usize, deadline_ns: u64) !DeliveryView {
    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const len = try readAnswer(fx.peer(peer_idx), &body, deadline_ns);
    const decoded = try client_protocol.decode(body[0..len]);
    try std.testing.expectEqual(client_protocol.Op.compensation_delivery, decoded.op);

    const value = decoded.args.compensation_delivery;
    var view = DeliveryView{
        .session_id = value.session_id,
        .final = value.final,
        .payload_len = value.payload.len,
    };
    switch (value.meta) {
        .head => |head| view.head = head,
        .seq_id => |seq| view.seq_id = seq,
    }
    @memcpy(view.payload[0..value.payload.len], value.payload);
    return view;
}

test "a create is answered only once its record applied" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    const pool = fx.frame.pool.?;

    try fx.install(1, null);
    const tail_before = fx.logic.logs[0].status.tail;

    try sendOp(&fx, .create, .{ .create = .{
        .correlation_id = 9,
        .compensator = "marker",
        .payload = "abc",
    } });

    // Nothing is applied yet, so nothing can be answered: the answer queue is
    // fed by the apply, not by the receive.
    answerReady(&fx.frame);
    try std.testing.expectEqual(@as(usize, 0), pool.answer_len);
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);

    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_create, answer.op);
    try std.testing.expectEqual(@as(?client_protocol.Code, null), answer.code);
    try std.testing.expectEqual(@as(u64, 9), answer.correlation_id);
    try std.testing.expect(answer.session_id != 0);
    // The answer carries the id the record minted, and the session exists.
    try std.testing.expect(fx.set.sessions.get(answer.session_id) != null);
    try std.testing.expect(fx.logic.logs[0].status.tail > tail_before);
    // The answer is where the session's liveness clock starts and its flush
    // window closes.
    try std.testing.expect(fx.set.sessions.get(answer.session_id).?.wheel_idx != state.Session.no_wheel_handle);
    try std.testing.expectEqual(state.Session.State.ExpectOp, fx.set.sessions.get(answer.session_id).?.state);
    try std.testing.expectEqual(@as(usize, 0), pool.pending_ops_len);
}

test "a zero repeat timeout is a bad argument and writes no record" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "");
    const tail_before = fx.logic.logs[0].status.tail;

    try sendOp(&fx, .repeat, .{ .repeat = .{ .session_id = session_id, .timeout_secs = 0 } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_repeat, answer.op);
    try std.testing.expectEqual(client_protocol.Code.bad_argument, answer.code.?);
    // Nothing was written and the session stayed active.
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
}

test "an op on a session that is not active is recorded and rejected" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    fx.set.state = 40;
    const outcome = try fx.ctrl.applyIndexOp(&fx.set, .{
        .append = .{ .session_id = 40, .payload = "lost" },
    });
    try std.testing.expectEqual(client_protocol.Code.unknown_session, outcome.rejected);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());

    // The record path reads the same answer from the same bits: the record is
    // written and the apply refuses it.
    const seq = try fx.logic.onMutation(0, .{ .append = .{ .session_id = 40, .payload = "lost" } });
    fx.logic.commitMutation(seq.slice(), 0);
    try std.testing.expectEqual(@as(u64, 2), fx.logic.logs[0].status.tail);
    try std.testing.expectEqual(@as(u128, 41), fx.set.state);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
}

test "a create with an unknown name is recorded and refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(0, null);
    try sendOp(&fx, .create, .{ .create = .{
        .correlation_id = 3,
        .compensator = "ghost",
        .payload = "x",
    } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_create, answer.op);
    try std.testing.expectEqual(client_protocol.Code.unknown_compensator, answer.code.?);
    try std.testing.expectEqual(@as(u64, 3), answer.correlation_id);
    try std.testing.expectEqual(@as(u128, 0), answer.session_id);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    // The name was not checked while planning: the record is on the log.
    try std.testing.expectEqual(@as(u64, 2), fx.logic.logs[0].status.tail);
}

test "a session id of another index is foreign" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "here");
    const tail_before = fx.logic.logs[0].status.tail;

    // The same slice, stamped with another index's number.
    const foreign = (@as(u128, 2) << 104) | session_id;
    try std.testing.expectEqual(@as(u16, 2), state.indexIdOf(foreign));

    // The apply refuses the same id with the same code.
    const applied = try fx.ctrl.applyIndexOp(&fx.set, .{
        .append = .{ .session_id = foreign, .payload = "no" },
    });
    try std.testing.expectEqual(client_protocol.Code.foreign_index, applied.rejected);

    try sendOp(&fx, .append, .{ .append = .{ .session_id = foreign, .payload = "no" } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_append, answer.op);
    try std.testing.expectEqual(client_protocol.Code.foreign_index, answer.code.?);
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);
    // The foreign id named no local session and changed nothing.
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expect(fx.set.sessions.get(foreign) == null);
}

test "an append past the session limit leaves the session unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    fx.cfg.session_max_bytes = config.bytes(8);
    const session_id = try createSession(&fx, deadline, "abcd");
    const session = fx.set.sessions.get(session_id).?;
    const stored = session.data.data.len;
    const tail_before = fx.logic.logs[0].status.tail;

    try sendOp(&fx, .append, .{ .append = .{ .session_id = session_id, .payload = "0123456789" } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_append, answer.op);
    try std.testing.expectEqual(client_protocol.Code.session_too_large, answer.code.?);
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);
    try std.testing.expectEqual(stored, session.data.data.len);
}

test "a second op on the same session is backpressured and writes nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "a");
    const session = fx.set.sessions.get(session_id).?;

    // The first operation is still in flight: the record is not applied yet.
    session.state = .ExpectConsensus;
    const tail_before = fx.logic.logs[0].status.tail;

    try sendOp(&fx, .append, .{ .append = .{ .session_id = session_id, .payload = "b" } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_append, answer.op);
    try std.testing.expectEqual(client_protocol.Code.backpressured, answer.code.?);
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);
    try std.testing.expectEqual(state.Session.State.ExpectConsensus, session.state);
}

test "a pulse resets the session timer and keeps its state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "a");
    const session = fx.set.sessions.get(session_id).?;

    session.last_active_ns = 1;
    session.state = .ExpectConsensus;

    try sendOp(&fx, .pulse, .{ .pulse = .{ .session_id = session_id } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_pulse, answer.op);
    try std.testing.expectEqual(@as(?client_protocol.Code, null), answer.code);
    try std.testing.expect(session.last_active_ns > 1);
    try std.testing.expect(session.wheel_idx != state.Session.no_wheel_handle);
    // Liveness only: the in-flight operation stays in flight.
    try std.testing.expectEqual(state.Session.State.ExpectConsensus, session.state);
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
}

test "a dropped session is parked only by the pulse expiry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "abandoned");
    const session = fx.set.sessions.get(session_id).?;
    // The client went away long before this tick.
    session.last_active_ns = 1;

    // The wheel matures the stripe one full turn after the session joined it.
    var i: usize = 0;
    while (i < 8) : (i += 1) tickSessionWheel(&fx.frame, zigring.monotonicNs());

    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    // A second pass finds nothing more to park.
    i = 0;
    while (i < 8) : (i += 1) tickSessionWheel(&fx.frame, zigring.monotonicNs());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
}

test "a closed connection parks nothing and scans nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "kept");
    const session = fx.set.sessions.get(session_id).?;
    const handle_before = session.wheel_idx;
    const tail_before = fx.logic.logs[0].status.tail;

    try sendOp(&fx, .close_conn, .close_conn);
    driveIndex(&fx, deadline);

    // The session survives the connection: it is parked by its pulse, not by
    // the close, and no scan touched the queue.
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
    try std.testing.expectEqual(handle_before, session.wheel_idx);
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);
}

test "a repeat parks the session at the deadline its record carries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "repeat me");

    const before = resources.nowRealtimeNs();
    try sendOp(&fx, .repeat, .{ .repeat = .{ .session_id = session_id, .timeout_secs = 60 } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);
    const after = resources.nowRealtimeNs();

    try std.testing.expectEqual(client_protocol.Op.commit_repeat, answer.op);
    try std.testing.expectEqual(@as(?client_protocol.Code, null), answer.code);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    // The due time is the author's now plus the client's interval: it is in
    // the record, so every replica parks into the same order.
    const due = (try fx.set.replay_queue.peekRetryTime()).?;
    try std.testing.expect(due >= before + 60 * std.time.ns_per_s);
    try std.testing.expect(due <= after + 60 * std.time.ns_per_s);
}

test "the head frame carries the original id and the repeats" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "one");
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    const head = try readDelivery(&fx, 0, deadline);

    // The compensator is told which session it is really compensating and how
    // many generations it has behind it, not the id the compensation minted.
    try std.testing.expectEqual(@as(u128, 1000), head.session_id);
    const meta = head.head orelse return error.ExpectedHead;
    try std.testing.expectEqual(session_id, meta.original_id);
    try std.testing.expectEqual(@as(u64, 0), meta.repeats);
    try std.testing.expect(head.final);
}

test "the payload is the stored bytes, chunk prefixes included" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "ab");
    try sendOp(&fx, .append, .{ .append = .{ .session_id = session_id, .payload = "cde" } });
    driveIndex(&fx, deadline);
    const appended = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_append, appended.op);

    try compensateQueued(&fx, session_id, 1000);
    driveIndex(&fx, deadline);
    const head = try readDelivery(&fx, 0, deadline);

    // The chunks travel as they are stored: each prefixed by its own length, so
    // the compensator can check its data.
    const stored = [_]u8{ 2, 'a', 'b', 3, 'c', 'd', 'e' };
    try std.testing.expectEqualSlices(u8, &stored, head.payloadBytes());
}

/// Creates a session of `name` whose stored bytes need more than one delivery
/// frame: a create and `appends` appends of `chunk` bytes each.
fn growSession(fx: *ClientFixture, name: []const u8, chunk: []const u8, appends: usize, deadline_ns: u64) !u128 {
    const session_id = try createNamed(fx, name, chunk, deadline_ns);
    var i: usize = 0;
    while (i < appends) : (i += 1) {
        try sendOp(fx, .append, .{ .append = .{ .session_id = session_id, .payload = chunk } });
        driveIndex(fx, deadline_ns);
        const answer = try readOp(fx, deadline_ns);
        try std.testing.expectEqual(client_protocol.Op.commit_append, answer.op);
    }
    return session_id;
}

/// Drives the index until the delivery attempt of `session_id` leaves the pool,
/// or the deadline passes. A completion the kernel has not delivered yet is a
/// reason to keep the loop turning, not a verdict.
fn driveUntilGone(fx: *ClientFixture, session_id: u128, deadline_ns: u64) !void {
    while (zigring.monotonicNs() < deadline_ns) {
        if (fx.frame.pool.?.findDelivery(session_id) == null) return;
        while (fx.ctrl.rings[1].ring.popCQE()) |cqe| stepCQE(&fx.frame, cqe);
        drainClientConns(&fx.frame);
        std.atomic.spinLoopHint();
    }
    if (fx.frame.pool.?.findDelivery(session_id) == null) return;
    return error.DeliveryStillRiding;
}

/// Drives the index until the session is no longer active, or the deadline
/// passes: the applied `park` or `close` the caller waits for is what ends it.
fn driveUntilInactive(fx: *ClientFixture, session_id: u128, deadline_ns: u64) !void {
    while (zigring.monotonicNs() < deadline_ns) {
        if (fx.set.sessions.get(session_id) == null) return;
        while (fx.ctrl.rings[1].ring.popCQE()) |cqe| stepCQE(&fx.frame, cqe);
        drainClientConns(&fx.frame);
        std.atomic.spinLoopHint();
    }
    if (fx.set.sessions.get(session_id) == null) return;
    return error.SessionStillActive;
}

fn sendAck(fx: *ClientFixture, session_id: u128, seq_id: u64) !void {
    try sendAckOn(fx, 0, session_id, seq_id);
}

fn sendAckOn(fx: *ClientFixture, peer_idx: usize, session_id: u128, seq_id: u64) !void {
    try sendOpOn(fx, peer_idx, .commit_compensation_delivery, .{ .commit_compensation_delivery = .{
        .session_id = session_id,
        .seq_id = seq_id,
    } });
}

/// Ages the queue head: its due time lies in the past, as it does once the
/// deadline has passed. The blob is moved, not decoded and not re-encoded.
fn ageQueueHead(queue: *replay_queue.ReplayQueue) !void {
    const blob = (try queue.pop()) orelse return error.EmptyQueue;
    defer queue.allocator.free(blob);
    std.mem.writeInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], 1, .little);
    try queue.push(blob);
}

test "an ack of zero confirms the head" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.initWith(try testConfigLongAck(dir));
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    const chunk = try std.testing.allocator.alloc(u8, 3000);
    defer std.testing.allocator.free(chunk);
    @memset(chunk, 'a');

    try fx.install(1, null);
    const session_id = try growSession(&fx, "marker", chunk, 1, deadline);
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    const head = try readDelivery(&fx, 0, deadline);
    try std.testing.expect(head.head != null);
    try std.testing.expect(!head.final);

    // The head is acknowledged before the first continuation leaves, so the
    // attempt waits with nothing confirmed.
    const delivery = fx.frame.pool.?.findDelivery(1000) orelse return error.MissingDelivery;
    try std.testing.expectEqual(@as(?u64, null), delivery.confirmed);
    try std.testing.expectEqual(@as(u64, 0), delivery.sent);

    try sendAck(&fx, 1000, 0);
    driveIndex(&fx, deadline);
    const next = try readDelivery(&fx, 0, deadline);
    try std.testing.expectEqual(@as(u64, 1), next.seq_id);
    try std.testing.expect(next.final);
}

test "acks are cumulative and a stale ack is ignored" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.initWith(try testConfigLongAck(dir));
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    const chunk = try std.testing.allocator.alloc(u8, 3000);
    defer std.testing.allocator.free(chunk);
    @memset(chunk, 'a');

    try fx.install(1, null);
    const session_id = try growSession(&fx, "marker", chunk, 2, deadline);
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);

    // The head's confirmation opens the pipeline: both continuations go out
    // without waiting for their own acknowledgements.
    try sendAck(&fx, 1000, 0);
    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);
    _ = try readDelivery(&fx, 0, deadline);

    // One ack of the second continuation closes the head and the first too.
    try sendAck(&fx, 1000, 2);
    try driveUntilGone(&fx, 1000, deadline);
    try std.testing.expect(fx.set.sessions.get(1000) != null);

    // A late repetition of an older value changes nothing: the attempt is over
    // and the session waits for its client.
    try sendAck(&fx, 1000, 0);
    driveIndex(&fx, deadline);
    try std.testing.expect(fx.set.sessions.get(1000) != null);
}

test "a lost frame is resent from the last confirmed sequence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.initWith(try testConfigLongAck(dir));
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    const chunk = try std.testing.allocator.alloc(u8, 3000);
    defer std.testing.allocator.free(chunk);
    @memset(chunk, 'a');

    try fx.install(1, null);
    const session_id = try growSession(&fx, "marker", chunk, 2, deadline);
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);
    try sendAck(&fx, 1000, 0);
    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);
    _ = try readDelivery(&fx, 0, deadline);

    // The acknowledgement of the first continuation never arrives: the frame is
    // owed again, and the resend starts at the last confirmed sequence.
    const delivery = fx.frame.pool.?.findDelivery(1000) orelse return error.MissingDelivery;
    try std.testing.expectEqual(@as(?u64, 0), delivery.confirmed);
    delivery.ack_due_ns = 1;

    driveIndex(&fx, deadline);
    const resent = try readDelivery(&fx, 0, deadline);
    try std.testing.expectEqual(@as(u64, 1), resent.seq_id);
    try std.testing.expectEqual(@as(u8, 1), delivery.retransmits);
}

/// Writes one acknowledgement that carries a refusal.
fn sendAckError(fx: *ClientFixture, session_id: u128, seq_id: u64, code: client_protocol.Code) !void {
    try sendOp(fx, .commit_compensation_delivery, .{ .commit_compensation_delivery = .{
        .session_id = session_id,
        .seq_id = seq_id,
        .err = .{ .code = @backingInt(code), .desc = @tagName(code) },
    } });
}

test "a commit error parks the session and counts one failed attempt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "failing");
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);

    // A refusal in the acknowledgement is a broken attempt, not a reason to
    // resend forever: the session parks with one more retry behind it.
    try sendAckError(&fx, 1000, 0, .internal);
    try driveUntilInactive(&fx, 1000, deadline);

    try std.testing.expect(fx.frame.pool.?.findDelivery(1000) == null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    const blob = (try fx.set.replay_queue.peek()).?;
    try std.testing.expectEqual(@as(u32, 1), try replay_queue.retryCountOf(blob));
}

test "the attempt limit closes the session terminally" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var cfg = try testConfig(dir, 1, 0, .{});
    cfg.compensation_max_attempts = 1;

    var fx: ClientFixture = undefined;
    try fx.initWith(cfg);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "doomed");
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);
    try sendAckError(&fx, 1000, 0, .internal);
    try driveUntilInactive(&fx, 1000, deadline);

    // The budget is one failed delivery: it is spent, so the session leaves with
    // its chunks instead of going back to the queue.
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
}

/// A connection of `compensator_id` that reports itself overloaded.
fn installRedConn(fx: *ClientFixture, compensator_id: u16) !void {
    try fx.install(compensator_id, null);
    const pool = fx.frame.pool.?;
    for (pool.conns) |*conn| {
        if (!conn.live or conn.compensator_id != compensator_id) continue;
        conn.metrics.force = .red;
        conn.busy_ns = zigring.monotonicNs();
    }
}

test "respect_red parks without delivering, ignore_red delivers to a red link" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    const policy = config.Compensators.Policy{
        .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
        .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
    };
    var cfg = try testConfig(dir, 1, 0, .{});
    cfg.compensators = .{ .entries = &.{
        .{
            .name = "loose",
            .conns = &.{.{ .host = "10.0.0.2", .port = 20302 }},
            .policy = policy,
            .backpressure = .ignore_red,
        },
        .{
            .name = "strict",
            .conns = &.{.{ .host = "10.0.0.1", .port = 20301 }},
            .policy = policy,
            .backpressure = .respect_red,
        },
    } };

    var fx: ClientFixture = undefined;
    try fx.initWith(cfg);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // `loose` is the first name of the alphabet, so its id is one.
    try installRedConn(&fx, 1);
    try installRedConn(&fx, 2);

    const loose = try createNamed(&fx, "loose", "ok", deadline);
    const strict = try createNamed(&fx, "strict", "no", deadline);
    try compensateQueued(&fx, loose, 1000);
    try compensateQueued(&fx, strict, 2000);

    try driveUntilInactive(&fx, 2000, deadline);

    // The strict name refuses to deliver to a red connection: the session goes
    // back to the queue without a bump, because no attempt had begun.
    try std.testing.expect(fx.frame.pool.?.findDelivery(2000) == null);
    try std.testing.expect(fx.set.sessions.get(2000) == null);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    const parked = (try fx.set.replay_queue.peek()).?;
    try std.testing.expectEqual(@as(u32, 0), try replay_queue.retryCountOf(parked));

    // The loose name takes the red connection anyway, and its session stays
    // where it is, so only the strict one is in the queue.
    const head = try readDelivery(&fx, 0, deadline);
    try std.testing.expectEqual(@as(u128, 1000), head.session_id);
    try std.testing.expect(fx.set.sessions.get(1000) != null);
}

test "two deliveries on one connection interleave and stay separate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.initWith(try testConfigLongAck(dir));
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    const chunk = try std.testing.allocator.alloc(u8, 3000);
    defer std.testing.allocator.free(chunk);
    @memset(chunk, 'a');

    try fx.install(1, null);
    const first = try growSession(&fx, "marker", chunk, 2, deadline);
    const second = try growSession(&fx, "marker", chunk, 2, deadline);
    try compensateQueued(&fx, first, 1000);
    try compensateQueued(&fx, second, 2000);

    // Both heads ride the one connection the name has.
    driveIndex(&fx, deadline);
    const head_a = try readDelivery(&fx, 0, deadline);
    const head_b = try readDelivery(&fx, 0, deadline);
    try std.testing.expect(head_a.head != null and head_b.head != null);
    try std.testing.expect(head_a.session_id != head_b.session_id);

    try sendAck(&fx, 1000, 0);
    try sendAck(&fx, 2000, 0);
    driveIndex(&fx, deadline);

    // Two continuations per session, interleaved on the wire. Each session keeps
    // its own sequence, so the order the frames share means nothing.
    var seq_a: [2]u64 = undefined;
    var seq_b: [2]u64 = undefined;
    var seen_a: usize = 0;
    var seen_b: usize = 0;
    var frames: usize = 0;
    while (seen_a < seq_a.len or seen_b < seq_b.len) : (frames += 1) {
        if (frames == 16) return error.TooManyDeliveryFrames;
        const frame = try readDelivery(&fx, 0, deadline);
        if (frame.session_id == 1000) {
            seq_a[seen_a] = frame.seq_id;
            seen_a += 1;
        } else {
            seq_b[seen_b] = frame.seq_id;
            seen_b += 1;
        }
    }
    try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, &seq_a);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, &seq_b);

    // Each acknowledgement settles its own session only.
    try sendAck(&fx, 1000, 2);
    try driveUntilGone(&fx, 1000, deadline);
    try std.testing.expect(fx.frame.pool.?.findDelivery(2000) != null);

    try sendAck(&fx, 2000, 2);
    try driveUntilGone(&fx, 2000, deadline);
    try std.testing.expect(fx.set.sessions.get(1000) != null);
    try std.testing.expect(fx.set.sessions.get(2000) != null);
}

test "a session that lost its client is delivered after its pulse expires" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // The client writes one session and then its connection dies. The break
    // itself parks nothing: the session stays active with its bytes.
    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "ab");
    try sendOp(&fx, .append, .{ .append = .{ .session_id = session_id, .payload = "cde" } });
    driveIndex(&fx, deadline);
    const appended = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_append, appended.op);

    try sendOp(&fx, .close_conn, .close_conn);
    driveIndex(&fx, deadline);
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());

    // The pulse runs out one full turn of the wheel later and the session
    // parks with the author's due time.
    fx.set.sessions.get(session_id).?.last_active_ns = 1;
    var i: usize = 0;
    while (i < 8) : (i += 1) tickSessionWheel(&fx.frame, zigring.monotonicNs());
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    // The parked flush waits for its due time; here it has already passed.
    try ageQueueHead(&fx.set.replay_queue);

    // A replacement connection of the same name is what the ticker finds: the
    // tick plans one compensation and the machine delivers the stored bytes.
    try fx.install(1, null);
    onWheelTick(&fx.frame);
    driveIndex(&fx, deadline);

    const head = try readDelivery(&fx, 1, deadline);
    const meta = head.head orelse return error.ExpectedHead;
    try std.testing.expectEqual(session_id, meta.original_id);
    try std.testing.expect(head.session_id != session_id);
    const stored = [_]u8{ 2, 'a', 'b', 3, 'c', 'd', 'e' };
    try std.testing.expectEqualSlices(u8, &stored, head.payloadBytes());

    // The compensation is a live session of its own until it is confirmed, and
    // the queue stays empty throughout.
    try sendAckOn(&fx, 1, head.session_id, 0);
    try driveUntilGone(&fx, head.session_id, deadline);
    try std.testing.expect(fx.set.sessions.get(head.session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
}

test "a parked session is delivered after the index restarts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "persisted");
    try sendOp(&fx, .repeat, .{ .repeat = .{ .session_id = session_id, .timeout_secs = 60 } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_repeat, answer.op);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    const due = (try fx.set.replay_queue.peekRetryTime()).?;

    // The restart: the durable dump keeps the queue and the due time in it, and
    // a fresh log and driver start from nothing else.
    var dump: std.ArrayList(u8) = .empty;
    defer dump.deinit(std.testing.allocator);
    try fx.ctrl.dumpIndexState(&fx.set, &.{}, &dump);

    var loaded = try fx.ctrl.loadIndexState(dump.items);
    defer fx.ctrl.deinitLoadedIndex(&loaded);
    var cold = try fx.ctrl.initConsensus(1, fx.cfg.ring_ops_exponent);
    defer fx.ctrl.deinitConsensus(&cold);
    var cold_ptrs = [1]*state.IndexState{&loaded.st};
    var cold_logic = consensus_driver.IndexLogic.init(&fx.ctrl, &cold, &cold_ptrs, 0);

    const slice = @as([*]state.IndexState, @ptrCast(&loaded.st))[0..1];
    var frame = testFrame(&fx.ctrl, 1, fx.logger, slice);
    frame.logic = &cold_logic;
    frame.pool = fx.frame.pool.?;

    // The restored head still carries its own due time, so it orders the same
    // way it did before the restart. The restart itself outlasted that time.
    try std.testing.expectEqual(due, (try loaded.st.replay_queue.peekRetryTime()).?);
    try ageQueueHead(&loaded.st.replay_queue);

    onWheelTick(&frame);
    driveFrame(&frame, deadline);

    const head = try readDelivery(&fx, 0, deadline);
    const meta = head.head orelse return error.ExpectedHead;
    try std.testing.expectEqual(session_id, meta.original_id);
    try std.testing.expectEqualSlices(u8, &.{ 9, 'p', 'e', 'r', 's', 'i', 's', 't', 'e', 'd' }, head.payloadBytes());
    try std.testing.expectEqual(@as(usize, 0), loaded.st.replay_queue.count());

    try sendAck(&fx, head.session_id, 0);
    driveFrame(&frame, deadline);
    try std.testing.expect(loaded.st.sessions.get(head.session_id) != null);
}
