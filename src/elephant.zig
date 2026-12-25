//! Elephant thread: heavy background work, reached only through
//! `CrossTaskSlots`.
//!
//! An elephant has no session state. It waits in its own ring for
//! two things: a `CrossTaskMessageIdx` completion carrying a slot index, or a
//! `ShutdownDemandIdx`. Its startup broadcast is a no-op: it ignores the
//! listening socket.
//!
//! The snapshot procedure's and received-snapshot adoption's file work lives in
//! `snapshot.Elephant`; this file keeps the loop and the four non-snapshot
//! variants.
//!
//! Shutdown is two-phase for the same reason the other threads are: a soft
//! demand drains the snapshot jobs already started (the controller-wide
//! `snapshot_slots` pool still holds their slots), while a hard demand stops
//! at the next CQE boundary without waiting for the pool.

const std = @import("std");
const zigring = @import("zigring");
const resources = @import("resources.zig");
const messages = @import("messages.zig");
const logging = @import("logging.zig");
const cross_task = @import("cross_task.zig");
const snapshot = @import("snapshot.zig");

/// The elephant's shutdown phase. `soft_draining` keeps serving cross-task
/// snapshot messages until no started job holds a snapshot slot; hard stops
/// immediately.
pub const Phase = enum { serving, soft_draining };

/// One elephant's completion loop, named so tests can drive the real loop
/// logic one CQE at a time without spawning a thread.
pub const Loop = struct {
    elephant: snapshot.Elephant,
    phase: Phase = .serving,

    pub fn init(ctrl: *resources.Controller, ring_idx: u16, log: *logging.Logger) Loop {
        return .{
            .elephant = .{
                .ctrl = ctrl,
                .log = log,
                .ring_idx = ring_idx,
            },
        };
    }

    /// Processes one completion. Returns `true` when the elephant has sent
    /// `ShutdownDoneIdx` and must leave the service loop.
    ///
    /// Soft demands finish the current handler and then let started snapshot
    /// jobs drain: while the controller-wide `snapshot_slots` pool still has a
    /// slot handed out, the elephant keeps taking ring messages. Hard demands
    /// report at once, without consulting the pool.
    pub fn handleCQE(self: *Loop, cqe: zigring.CQE) bool {
        const ctrl = self.elephant.ctrl;
        const log = self.elephant.log;
        const ring_idx = self.elephant.ring_idx;

        switch (cqe.taskIdx()) {
            // Launch broadcast: an elephant never touches the socket.
            messages.StartWorkIdx => {},
            messages.CrossTaskMessageIdx => {
                const slot_idx: u32 = @intCast(cqe.res);
                const task = ctrl.cross_slots.at(slot_idx).*;
                ctrl.cross_slots.release(slot_idx);
                if (!self.elephant.handle(task)) {
                    handleOther(task, log, ring_idx);
                }
            },
            messages.ShutdownDemandIdx => switch (cqe.res) {
                messages.SoftShutdownMsgResult => {
                    if (self.phase == .serving) {
                        self.phase = .soft_draining;
                        log.info("elephant soft shutdown; draining snapshot jobs", .{
                            .ring_idx = ring_idx,
                        });
                    }
                },
                messages.HardShutdownMsgResult => {
                    log.info("elephant stopping", .{ .ring_idx = ring_idx });
                    reportDone(&ctrl.rings[ring_idx], ctrl, ring_idx);
                    return true;
                },
                // `MSG_RING` hands the sender's `msg_result` over verbatim, so
                // an unknown value is a vocabulary mismatch, not a stop.
                else => log.warn("elephant ignored an unknown shutdown demand", .{
                    .ring_idx = ring_idx,
                    .res = cqe.res,
                }),
            },
            else => {},
        }

        return self.pollDrain();
    }

    /// Reports done once a soft drain has no outstanding snapshot work.
    ///
    /// The snapshot pool covers both local procedures and received-snapshot
    /// adoptions (their temp slot stays held through index step 5), so this
    /// check is what keeps an elephant from exiting while an adoption can
    /// still commit. A release performed by the index thread sends no CQE to
    /// this ring; `run` polls this method while soft-draining so the elephant
    /// still notices the slot returning.
    pub fn pollDrain(self: *Loop) bool {
        const ctrl = self.elephant.ctrl;
        const log = self.elephant.log;
        const ring_idx = self.elephant.ring_idx;
        if (self.phase == .soft_draining and !ctrl.snapshotWorkOutstanding()) {
            log.info("elephant stopping", .{ .ring_idx = ring_idx });
            reportDone(&ctrl.rings[ring_idx], ctrl, ring_idx);
            return true;
        }
        return false;
    }
};

/// Runs the elephant thread to completion. `role` is the role the thread derived
/// from its `ring_idx` before reporting `INITIALIZED`.
pub fn run(ctrl: *resources.Controller, role: resources.Role, logger: *resources.LoggerStuff) void {
    const ring_idx = role.elephant.ring_idx;
    const ring = &ctrl.rings[ring_idx];
    const log = &logger.logger;

    log.info("elephant started", .{ .ring_idx = ring_idx });

    var loop = Loop.init(ctrl, ring_idx, log);

    while (true) {
        while (ring.ring.popCQE()) |cqe| {
            if (loop.handleCQE(cqe)) return;
        }
        if (loop.phase == .soft_draining) {
            if (loop.pollDrain()) return;
            // Another thread (the index running step 5) releases the last
            // snapshot/adoption slot without posting a CQE here. Poll briefly
            // instead of parking forever, then report done as soon as it lands.
            const pause = std.os.linux.timespec{
                .sec = 0,
                .nsec = std.time.ns_per_ms,
            };
            _ = std.os.linux.nanosleep(&pause, null);
            continue;
        }
        ring.ring.park();
    }
}

/// The cross-task variants the snapshot actor declines: the socket broadcast
/// and the accepted-client hand-over, neither of which is addressed here.
fn handleOther(
    task: cross_task.CrossTask,
    log: *logging.Logger,
    own_ring_idx: u16,
) void {
    switch (task) {
        .ServerSocket => |socket| {
            // The listener is broadcast to fronts only and ownership stays with
            // `runShard`; every thread shares one descriptor table, so there is
            // no copy an elephant could close. No production sender emits this
            // variant.
            log.warn("elephant got a server socket it does not own", .{
                .ring_idx = own_ring_idx,
                .fd = socket.fd,
            });
        },
        else => log.warn("elephant read a cross-task message it does not handle", .{ .ring_idx = own_ring_idx }),
    }
}

fn reportDone(ring: *resources.RingStuff, ctrl: *resources.Controller, ring_idx: u16) void {
    while (true) {
        ring.ring.pushMsgRingFd(ctrl.init_ring.ring.fd, messages.ShutdownDoneIdx, ring_idx, .{}) catch |err| switch (err) {
            error.RingFull => {
                std.atomic.spinLoopHint();
                continue;
            },
            error.Unexpected => {},
        };
        // The thread exits right after the report, so a push left waiting
        // for the poller has to be submitted here.
        ring.submitPending();
        return;
    }
}

comptime {
    if (@import("builtin").is_test) {
        @import("elephant_test.zig").run(@This());
    }
}
