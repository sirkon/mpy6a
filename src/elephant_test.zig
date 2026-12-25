//! Tests for `elephant.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const zigring = @import("zigring");
const resources = @import("resources.zig");
const messages = @import("messages.zig");
const cross_task = @import("cross_task.zig");
const snapshot = @import("snapshot.zig");

const file = @import("elephant.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

const index_ring_idx: u16 = 1;
const elephant_ring_idx: u16 = 2;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    cfg: @import("config.zig").Config,
    ctrl: resources.Controller,
    logger: *resources.LoggerStuff,

    fn init(self: *Fixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.dir = try std.fmt.allocPrint(
            std.testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        errdefer std.testing.allocator.free(self.dir);
        self.cfg = try snapshot.testConfig(self.dir, 1, 1, .{ .slots = 2, .registry_keep = 2 });
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        errdefer self.ctrl.deinit();
        try self.ctrl.initRing(index_ring_idx, 1);
        errdefer self.ctrl.rings[index_ring_idx].deinit();
        try self.ctrl.initRing(elephant_ring_idx, 1);
        self.logger = try self.ctrl.getInitLogger();
    }

    fn deinit(self: *Fixture) void {
        self.ctrl.releaseLogger(self.logger);
        self.ctrl.rings[elephant_ring_idx].deinit();
        self.ctrl.rings[index_ring_idx].deinit();
        self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    fn loop(self: *Fixture) file.Loop {
        return file.Loop.init(&self.ctrl, elephant_ring_idx, &self.logger.logger);
    }
};

fn demandCqe(res: u32) zigring.CQE {
    return .{
        .user_data = messages.ShutdownDemandIdx,
        .res = @intCast(res),
        .flags = 0,
    };
}

fn crossCqe(ctrl: *resources.Controller, payload: cross_task.CrossTask) !zigring.CQE {
    const slot_idx = try ctrl.cross_slots.acquire();
    ctrl.cross_slots.at(slot_idx).* = payload;
    return .{
        .user_data = messages.CrossTaskMessageIdx,
        .res = @intCast(slot_idx),
        .flags = 0,
    };
}

fn replyDeadline() u64 {
    return zigring.monotonicNs() + 2 * std.time.ns_per_s;
}

fn recvCrossTask(ctrl: *resources.Controller, ring_idx: u16, deadline_ns: u64) !cross_task.CrossTask {
    while (zigring.monotonicNs() < deadline_ns) {
        if (ctrl.rings[ring_idx].ring.popCQE()) |cqe| {
            try expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
            const slot_idx: u32 = @intCast(cqe.res);
            const task = ctrl.cross_slots.at(slot_idx).*;
            ctrl.cross_slots.release(slot_idx);
            return task;
        }
        std.atomic.spinLoopHint();
    }
    return error.ReplyTimeout;
}

fn expectShutdownDone(ctrl: *resources.Controller, sender_ring_idx: u16, deadline_ns: u64) !void {
    const cqe = snapshot.cqeWithin(&ctrl.init_ring.ring, deadline_ns) orelse
        return error.ShutdownDoneTimeout;
    try expectEqual(messages.ShutdownDoneIdx, cqe.taskIdx());
    try expectEqual(@as(i32, @intCast(sender_ring_idx)), cqe.res);
}

fn mintInFlightJob(f: *Fixture, tag: u128) !*resources.SnapshotJob {
    const k = try f.ctrl.snapshot_slots.acquire();
    const job = try f.ctrl.mintSnapshotJob(0, 0, tag, k, index_ring_idx);
    f.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
    return job;
}

test "soft drains an in-progress snapshot job until in_flight reaches zero" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ctrl.ensureIndexDir(0);

    const job = try mintInFlightJob(&f, 0x6a);
    var loop = f.loop();

    // The soft demand starts the drain but cannot report while the job's slot
    // is still in_flight.
    try expect(!loop.handleCQE(demandCqe(messages.SoftShutdownMsgResult)));
    try expectEqual(file.Phase.soft_draining, loop.phase);
    try expect(f.ctrl.snapshot_slots.inUseCount() != 0);
    try expect(f.ctrl.init_ring.ring.popCQE() == null);

    // A non-terminal snapshot request is still served during the drain; the
    // slot stays in_flight, so the report remains withheld.
    try expect(!loop.handleCQE(try crossCqe(&f.ctrl, .{
        .SnapshotCreate = .{ .job = @intFromPtr(job) },
    })));
    const create_reply = try recvCrossTask(&f.ctrl, index_ring_idx, replyDeadline());
    const fd = switch (create_reply) {
        .SnapshotFd => |reply| reply.fd,
        else => return error.UnexpectedReply,
    };
    _ = std.os.linux.close(fd);
    try expect(f.ctrl.snapshot_slots.inUseCount() != 0);
    try expectEqual(cross_task.SnapshotSlotStatus.in_flight, f.ctrl.snapshot_slots.at(job.k).status);
    try expect(f.ctrl.init_ring.ring.popCQE() == null);

    // The terminal close releases the slot and sends the procedure's terminal
    // reply; only then does the elephant report ShutdownDone.
    const k = job.k;
    try expect(loop.handleCQE(try crossCqe(&f.ctrl, .{
        .SnapshotClose = .{ .job = @intFromPtr(job) },
    })));
    const done_reply = try recvCrossTask(&f.ctrl, index_ring_idx, replyDeadline());
    try expectEqual(cross_task.CrossTask.SnapshotDone, std.meta.activeTag(done_reply));
    try expectEqual(@as(usize, 0), f.ctrl.snapshot_slots.inUseCount());
    try expectEqual(cross_task.SnapshotSlotStatus.idle, f.ctrl.snapshot_slots.at(k).status);
    try expectShutdownDone(&f.ctrl, elephant_ring_idx, replyDeadline());
}

test "hard exits immediately between CQEs without waiting for snapshot jobs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const job = try mintInFlightJob(&f, 0x6b);
    var loop = f.loop();

    // A terminal close is already queued behind the hard demand. The loop
    // stops at the demand's CQE boundary, so the close never runs.
    const queued_close = try crossCqe(&f.ctrl, .{ .SnapshotClose = .{ .job = @intFromPtr(job) } });
    const sequence = [_]zigring.CQE{ demandCqe(messages.HardShutdownMsgResult), queued_close };
    var stopped = false;
    for (sequence) |cqe| {
        if (loop.handleCQE(cqe)) {
            stopped = true;
            break;
        }
    }

    try expect(stopped);
    try expectEqual(file.Phase.serving, loop.phase);
    try expectEqual(@as(usize, 1), f.ctrl.snapshot_slots.inUseCount());
    try expectEqual(cross_task.SnapshotSlotStatus.in_flight, f.ctrl.snapshot_slots.at(job.k).status);
    try expect(f.ctrl.rings[index_ring_idx].ring.popCQE() == null);
    try expectShutdownDone(&f.ctrl, elephant_ring_idx, replyDeadline());

    // The queued cross-task slot was not consumed; release it and the job the
    // hard stop deliberately left for process exit.
    const slot_idx: u32 = @intCast(queued_close.res);
    f.ctrl.cross_slots.release(slot_idx);
    f.ctrl.snapshot_slots.at(job.k).status = .idle;
    f.ctrl.snapshot_slots.release(job.k);
    f.ctrl.releaseSnapshotJob(job);
}


test "soft elephant drain waits for an in-flight adoption slot released by index step 5" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ctrl.ensureIndexDir(0);

    const k = try f.ctrl.snapshot_slots.acquire();
    const dump = "adoption-dump";
    const job = try f.ctrl.mintSnapshotAdoptionJob(0, 0, index_ring_idx, k, 0x91, dump);
    f.ctrl.snapshotAdoptionSlot(0, 0).* = job;
    defer {
        f.ctrl.snapshotAdoptionSlot(0, 0).* = null;
        f.ctrl.releaseSnapshotAdoptionJob(job);
    }
    f.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
    job.phase = .elephant;

    var loop = f.loop();
    try expect(!loop.handleCQE(demandCqe(messages.SoftShutdownMsgResult)));
    try expectEqual(file.Phase.soft_draining, loop.phase);

    // The queued adoption CQE is still served during the drain; the reply
    // lands on the index ring but the slot stays held through index step 5.
    try expect(!loop.handleCQE(try crossCqe(&f.ctrl, .{
        .SnapshotAdopt = .{ .job = @intFromPtr(job) },
    })));
    const reply = try recvCrossTask(&f.ctrl, index_ring_idx, replyDeadline());
    try expectEqual(cross_task.CrossTask.SnapshotAdopted, std.meta.activeTag(reply));
    try expect(job.fd.isHeld());
    try expectEqual(@as(usize, 1), f.ctrl.snapshot_slots.inUseCount());
    try expect(!loop.pollDrain());
    try expect(f.ctrl.init_ring.ring.popCQE() == null);

    // Index step 5 completes and releases the temp slot: the elephant notices
    // without another CQE and reports done.
    f.ctrl.snapshot_slots.at(k).status = .idle;
    f.ctrl.snapshot_slots.release(k);
    job.slot_held = false;
    try expect(loop.pollDrain());
    try expectShutdownDone(&f.ctrl, elephant_ring_idx, replyDeadline());
}

test "hard elephant shutdown stops at the CQE boundary with a queued adoption uncommitted" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ctrl.ensureIndexDir(0);

    const k = try f.ctrl.snapshot_slots.acquire();
    const job = try f.ctrl.mintSnapshotAdoptionJob(0, 0, index_ring_idx, k, 0x92, "queued");
    f.ctrl.snapshotAdoptionSlot(0, 0).* = job;
    defer {
        f.ctrl.snapshotAdoptionSlot(0, 0).* = null;
        f.ctrl.releaseSnapshotAdoptionJob(job);
    }
    f.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
    job.phase = .elephant;

    var loop = f.loop();
    const queued_adopt = try crossCqe(&f.ctrl, .{
        .SnapshotAdopt = .{ .job = @intFromPtr(job) },
    });
    const sequence = [_]zigring.CQE{ demandCqe(messages.HardShutdownMsgResult), queued_adopt };
    var stopped = false;
    for (sequence) |cqe| {
        if (loop.handleCQE(cqe)) {
            stopped = true;
            break;
        }
    }
    try expect(stopped);
    try expectEqual(file.Phase.serving, loop.phase);
    try expectEqual(@as(usize, 1), f.ctrl.snapshot_slots.inUseCount());
    try expect(f.ctrl.rings[index_ring_idx].ring.popCQE() == null);
    try expectShutdownDone(&f.ctrl, elephant_ring_idx, replyDeadline());

    // The queued adoption never ran: no files were written and the stored
    // request slot is still unconsumed; release it for fixture cleanup.
    try expect(!testFileExists(job.snapshot_path));
    try expect(!testFileExists(job.wal_path));
    const slot_idx: u32 = @intCast(queued_adopt.res);
    f.ctrl.cross_slots.release(slot_idx);
}

fn testFileExists(path: [:0]const u8) bool {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (std.os.linux.errno(fd_raw) != .SUCCESS) return false;
    _ = std.os.linux.close(@intCast(fd_raw));
    return true;
}
