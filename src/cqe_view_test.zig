//! Tests for `cqe_view.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const zigring = @import("zigring");
const cluster_transport = @import("cluster_transport.zig");
const client_protocol = @import("client_protocol.zig");
const cross_task = @import("cross_task.zig");
const cross_task_slots = @import("cross_task_slots.zig");
const messages = @import("messages.zig");
const slots = @import("slots.zig");
const wal = @import("wal.zig");

const file = @import("cqe_view.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

/// The two context tables the projection reads, without a controller or a
/// ring.
const Fixture = struct {
    ring_slots: slots.RingSlots = undefined,
    cross_slots: cross_task_slots.CrossTaskSlots = undefined,

    fn init(self: *Fixture) !void {
        try self.ring_slots.init(std.testing.allocator, slots.min_capacity);
        errdefer self.ring_slots.deinit();
        try self.cross_slots.init(std.testing.allocator, 8);
    }

    fn deinit(self: *Fixture) void {
        self.cross_slots.deinit();
        self.ring_slots.deinit();
    }

    fn context(self: *Fixture) file.Context {
        return .{ .ring_slots = &self.ring_slots, .cross_slots = &self.cross_slots };
    }
};

fn cqe(task_idx: u64, res: i32, flags: u32) zigring.CQE {
    return .{ .user_data = task_idx, .res = res, .flags = flags };
}

/// The `hasMore` flag of the kernel's CQE.
const more_armed: u32 = 2;

fn innerTag(view: file.CQEView) ?[]const u8 {
    return switch (view) {
        .control => |section| @tagName(std.meta.activeTag(section)),
        .client => |section| @tagName(std.meta.activeTag(section)),
        .p2p_consensus => |section| @tagName(std.meta.activeTag(section)),
        .wal => |section| @tagName(std.meta.activeTag(section)),
        .snapshot => |section| @tagName(std.meta.activeTag(section)),
        else => null,
    };
}

test "every index-owned TaskCtx projects to its event" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();

    var writer: wal.WalWriteFile = undefined;
    var process: wal.FileReadProcess = undefined;

    const Case = struct {
        ctx: slots.TaskCtx,
        outer: std.meta.Tag(file.CQEView),
        inner: ?[]const u8,
    };
    const cases = [_]Case{
        .{ .ctx = .{ .wal_flush = .{ .writer = &writer } }, .outer = .wal, .inner = "flush" },
        .{
            .ctx = .{ .file_read = .{ .file_process = &process, .offset = 3, .buf = &.{} } },
            .outer = .wal,
            .inner = "file_read",
        },
        .{ .ctx = .{ .greeting_send = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "greeting_send" },
        .{
            .ctx = .{ .frame_send = .{ .host_idx = 1, .epoch = 2, .record = .{ .host = 3, .position = 4 } } },
            .outer = .p2p_consensus,
            .inner = "frame_send",
        },
        .{ .ctx = .{ .frame_recv = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "frame_recv" },
        .{ .ctx = .{ .peer_close = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "peer_close" },
        .{ .ctx = .{ .pulse = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "pulse" },
        .{ .ctx = .{ .predicate_timeout = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "predicate_timeout" },
        .{ .ctx = .{ .keepalive_tick = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "keepalive_tick" },
        .{ .ctx = .{ .connect = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "connect" },
        .{ .ctx = .{ .connect_deadline = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "connect_deadline" },
        .{ .ctx = .{ .greet_send = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "greet_send" },
        .{ .ctx = .{ .verdict_read = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "verdict_read" },
        .{ .ctx = .{ .reply_deadline = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "reply_deadline" },
        .{ .ctx = .{ .retry_timer = .{ .host_idx = 1, .epoch = 2 } }, .outer = .p2p_consensus, .inner = "retry_timer" },
        .{ .ctx = .{ .client_recv = .{ .conn = 5 } }, .outer = .client, .inner = "recv" },
        .{ .ctx = .{ .client_send = .{ .conn = 5 } }, .outer = .client, .inner = "send" },
        .{ .ctx = .{ .client_close = .{ .conn = 5 } }, .outer = .client, .inner = "close" },
        // A standalone timeout is owned by the ring but has nothing to
        // dispatch: the completion only retires the slot.
        .{ .ctx = .{ .timeout = .{ .generation = 1 } }, .outer = .ignored, .inner = null },
    };

    for (cases) |case| {
        const task_idx = try fx.ring_slots.add(case.ctx);
        const view = file.of(fx.context(), cqe(task_idx, 17, 0));
        try expectEqual(case.outer, std.meta.activeTag(view));
        if (case.inner) |expected| {
            try expectEqualStrings(expected, innerTag(view) orelse "");
        } else {
            try expect(innerTag(view) == null);
        }
        fx.ring_slots.del(task_idx);
    }
}

test "reserved indices project to their control events" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();
    const context = fx.context();

    const start = file.of(context, cqe(messages.StartWorkIdx, 0, 0));
    try expectEqualStrings("start_work", innerTag(start).?);

    const soft = file.of(context, cqe(messages.ShutdownDemandIdx, 0, 0));
    try expectEqualStrings("shutdown_demand", innerTag(soft).?);
    try expectEqual(file.ShutdownKind.soft, soft.control.shutdown_demand.kind);
    try expectEqual(@as(i32, 0), soft.control.shutdown_demand.res);

    const hard = file.of(context, cqe(messages.ShutdownDemandIdx, 1, 0));
    try expectEqual(file.ShutdownKind.hard, hard.control.shutdown_demand.kind);
    try expectEqual(@as(i32, 1), hard.control.shutdown_demand.res);

    const unknown = file.of(context, cqe(messages.ShutdownDemandIdx, 9, 0));
    try expectEqual(file.ShutdownKind.unknown, unknown.control.shutdown_demand.kind);
    try expectEqual(@as(i32, 9), unknown.control.shutdown_demand.res);

    const wheel = file.of(context, cqe(messages.WheelTickIdx, 3, 0));
    try expectEqualStrings("wheel_tick", innerTag(wheel).?);

    // A repeating ticker completes with `-ETIME`: the reserved check runs
    // before the negative-`res` reject branch, so the tick stays a control
    // event rather than an I/O rejection.
    const etime = -@as(i32, @backingInt(std.os.linux.E.TIME));
    const inflight = file.of(context, cqe(messages.InflightTickIdx, etime, 0));
    try expectEqualStrings("inflight_tick", innerTag(inflight).?);

    const tick = file.of(context, cqe(messages.SnapshotTickIdx, 4, 0));
    try expectEqualStrings("tick", innerTag(tick).?);
}

test "reserved indices nobody models are ignored" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();
    const context = fx.context();

    for ([_]u64{
        messages.InitializedIdx,
        messages.ShutdownDoneIdx,
        messages.ShutdownTickIdx,
        messages.InitTimeoutIdx,
        messages.ProcessStopRequestIdx,
    }) |task_idx| {
        const view = file.of(context, cqe(task_idx, 3, 0));
        try expectEqual(std.meta.Tag(file.CQEView).ignored, std.meta.activeTag(view));
        try expectEqual(task_idx, view.ignored.task_idx);
    }

    // The reserved set and the predicate agree over the whole control range.
    for (messages.reserved_task_indices) |task_idx| {
        try expect(file.isReserved(task_idx));
    }
    try expect(!file.isReserved(0));
    try expect(!file.isReserved(slots.min_capacity - 1));
}

test "a negative res is a generic reject" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();

    var writer: wal.WalWriteFile = undefined;
    var process: wal.FileReadProcess = undefined;

    const contexts = [_]slots.TaskCtx{
        .{ .wal_flush = .{ .writer = &writer } },
        .{ .file_read = .{ .file_process = &process, .offset = 0, .buf = &.{} } },
        .{ .frame_recv = .{ .host_idx = 1, .epoch = 2 } },
        .{ .verdict_read = .{ .host_idx = 1, .epoch = 2 } },
        .{ .keepalive_tick = .{ .host_idx = 1, .epoch = 2 } },
        .{ .client_recv = .{ .conn = 5 } },
        .{ .client_send = .{ .conn = 5 } },
        .{ .client_close = .{ .conn = 5 } },
    };

    for (contexts) |ctx| {
        const task_idx = try fx.ring_slots.add(ctx);
        const view = file.of(fx.context(), cqe(task_idx, -2, 0));
        try expectEqual(std.meta.Tag(file.CQEView).ioring_reject, std.meta.activeTag(view));
        try expectEqual(task_idx, view.ioring_reject.task_idx);
        try expectEqual(std.os.linux.E.NOENT, view.ioring_reject.errno);
        // A one-shot operation is finished when it fails.
        try expect(view.ioring_reject.final);
        fx.ring_slots.del(task_idx);
    }

    // A repeating ticker that is still armed keeps its slot.
    const tick_idx = try fx.ring_slots.add(.{ .keepalive_tick = .{ .host_idx = 1, .epoch = 2 } });
    const armed = file.of(fx.context(), cqe(tick_idx, -13, more_armed));
    try expectEqual(std.os.linux.E.ACCES, armed.ioring_reject.errno);
    try expect(!armed.ioring_reject.final);

    const last = file.of(fx.context(), cqe(tick_idx, -13, 0));
    try expect(last.ioring_reject.final);
    fx.ring_slots.del(tick_idx);
}

test "an end of stream is an event, not a reject" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();

    const recv_idx = try fx.ring_slots.add(.{ .client_recv = .{ .conn = 5 } });
    const recv = file.of(fx.context(), cqe(recv_idx, 0, 0));
    try expectEqualStrings("recv_closed", innerTag(recv).?);
    try expectEqual(@as(u64, recv_idx), recv.client.recv_closed.task_idx);
    try expectEqual(@as(u16, 5), recv.client.recv_closed.conn);

    const frame_idx = try fx.ring_slots.add(.{ .frame_recv = .{ .host_idx = 1, .epoch = 2 } });
    const frame = file.of(fx.context(), cqe(frame_idx, 0, 0));
    try expectEqualStrings("frame_closed", innerTag(frame).?);
    try expectEqual(@as(u8, 1), frame.p2p_consensus.frame_closed.link.host_idx);
    try expectEqual(@as(u32, 2), frame.p2p_consensus.frame_closed.link.epoch);

    const verdict_idx = try fx.ring_slots.add(.{ .verdict_read = .{ .host_idx = 1, .epoch = 2 } });
    const verdict = file.of(fx.context(), cqe(verdict_idx, 0, 0));
    try expectEqualStrings("verdict_closed", innerTag(verdict).?);
    try expectEqual(@as(u64, verdict_idx), verdict.p2p_consensus.verdict_closed.task_idx);
}

test "the operation's result travels in the view" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();

    var writer: wal.WalWriteFile = undefined;
    var process: wal.FileReadProcess = undefined;

    // A flush walks whole blocks in the leaf; the projection carries the raw
    // count, so an odd one must survive untouched.
    const flush_idx = try fx.ring_slots.add(.{ .wal_flush = .{ .writer = &writer } });
    const flush = file.of(fx.context(), cqe(flush_idx, 7, 0));
    try expectEqual(@as(u64, 7), flush.wal.flush.wrote);
    try expectEqual(flush_idx, flush.wal.flush.task_idx);

    const read_idx = try fx.ring_slots.add(.{
        .file_read = .{ .file_process = &process, .offset = 11, .buf = &.{} },
    });
    const read = file.of(fx.context(), cqe(read_idx, 21, 0));
    try expectEqual(@as(usize, 21), read.wal.file_read.got);
    try expectEqual(@as(u64, 11), read.wal.file_read.offset);

    const recv_idx = try fx.ring_slots.add(.{ .client_recv = .{ .conn = 5 } });
    const recv = file.of(fx.context(), cqe(recv_idx, 33, 0));
    try expectEqual(@as(usize, 33), recv.client.recv.got);

    const send_idx = try fx.ring_slots.add(.{ .client_send = .{ .conn = 5 } });
    const send = file.of(fx.context(), cqe(send_idx, 12, 0));
    try expectEqual(@as(usize, 12), send.client.send.sent);

    const placed_idx = try fx.ring_slots.add(.{
        .frame_send = .{ .host_idx = 1, .epoch = 2, .record = .{ .host = 3, .position = 4 } },
    });
    const placed = file.of(fx.context(), cqe(placed_idx, 15, 0));
    try expectEqual(@as(usize, 15), placed.p2p_consensus.frame_send.sent);
    try expectEqual(@as(u8, 3), placed.p2p_consensus.frame_send.record.?.host);
    try expectEqual(@as(u64, 4), placed.p2p_consensus.frame_send.record.?.position);

    const greet_idx = try fx.ring_slots.add(.{ .greet_send = .{ .host_idx = 1, .epoch = 2 } });
    const greet = file.of(fx.context(), cqe(greet_idx, 5, 0));
    try expectEqual(@as(usize, 5), greet.p2p_consensus.greet_send.sent);

    const greeting_idx = try fx.ring_slots.add(.{ .greeting_send = .{ .host_idx = 1, .epoch = 2 } });
    const greeting = file.of(fx.context(), cqe(greeting_idx, 7, 0));
    try expectEqual(@as(usize, 7), greeting.p2p_consensus.greeting_send.sent);

    const pulse_idx = try fx.ring_slots.add(.{ .pulse = .{ .host_idx = 1, .epoch = 2 } });
    const pulse = file.of(fx.context(), cqe(pulse_idx, 7, 0));
    try expectEqual(@as(usize, 7), pulse.p2p_consensus.pulse.sent);

    const frame_idx = try fx.ring_slots.add(.{ .frame_recv = .{ .host_idx = 1, .epoch = 2 } });
    const frame = file.of(fx.context(), cqe(frame_idx, 9, 0));
    try expectEqual(@as(usize, 9), frame.p2p_consensus.frame_recv.got);
}

test "a ticker completion says whether it is the last one" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();

    const task_idx = try fx.ring_slots.add(.{ .keepalive_tick = .{ .host_idx = 1, .epoch = 2 } });

    const armed = file.of(fx.context(), cqe(task_idx, 0, more_armed));
    try expect(!armed.p2p_consensus.keepalive_tick.final);

    const last = file.of(fx.context(), cqe(task_idx, 0, 0));
    try expect(last.p2p_consensus.keepalive_tick.final);

    const other = file.of(fx.context(), cqe(task_idx, 0, more_armed));
    try expectEqual(@as(u64, task_idx), other.p2p_consensus.keepalive_tick.task_idx);
    try expectEqual(@as(u8, 1), other.p2p_consensus.keepalive_tick.link.host_idx);
    try expectEqual(@as(u32, 2), other.p2p_consensus.keepalive_tick.link.epoch);
}

test "cross-task payload is copied by value and the slot is left for the dispatcher" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();

    const free_before = fx.cross_slots.freeCount();
    const slot = try fx.cross_slots.acquire();
    fx.cross_slots.at(slot).* = .{ .ClientLink = .{
        .fd = 9,
        .index_idx = 2,
        .compensator_id = 4,
        .ping_timeout_s = 30,
        .pulse_refresh_ms = 500,
    } };

    const view = file.of(fx.context(), cqe(messages.CrossTaskMessageIdx, @intCast(slot), 0));
    try expectEqual(std.meta.Tag(file.CQEView).client, std.meta.activeTag(view));
    try expectEqualStrings("link", innerTag(view).?);
    try expectEqual(slot, view.client.link.cross_slot);
    try expectEqual(@as(std.posix.fd_t, 9), view.client.link.payload.fd);

    // The projection leaves the release to the dispatcher ...
    try expectEqual(free_before - 1, fx.cross_slots.freeCount());

    // ... and the value it copied outlives the release.
    fx.cross_slots.release(slot);
    try expectEqual(@as(u16, 2), view.client.link.payload.index_idx);
    try expectEqual(@as(u16, 4), view.client.link.payload.compensator_id);
    try expectEqual(free_before, fx.cross_slots.freeCount());
}

test "cross-task replies split by payload owner" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();

    const peer = try fx.cross_slots.acquire();
    fx.cross_slots.at(peer).* = .{ .PeerLink = .{
        .fd = 11,
        .host_idx = 3,
        .index_idx = 1,
        .version = 1,
        .ring_ops_exponent = 12,
        .source_ok = true,
    } };
    const peer_view = file.of(fx.context(), cqe(messages.CrossTaskMessageIdx, @intCast(peer), 0));
    try expectEqualStrings("link", innerTag(peer_view).?);
    try expectEqual(std.meta.Tag(file.CQEView).p2p_consensus, std.meta.activeTag(peer_view));
    try expectEqual(@as(u8, 3), peer_view.p2p_consensus.link.payload.host_idx);
    fx.cross_slots.release(peer);

    const dump = try fx.cross_slots.acquire();
    fx.cross_slots.at(dump).* = .{ .SnapshotDumped = .{} };
    const dump_view = file.of(fx.context(), cqe(messages.CrossTaskMessageIdx, @intCast(dump), 0));
    try expectEqualStrings("reply", innerTag(dump_view).?);
    try expectEqual(dump, dump_view.snapshot.reply.cross_slot);
    try expectEqual(std.meta.Tag(cross_task.CrossTask).SnapshotDumped, std.meta.activeTag(dump_view.snapshot.reply.task));
    fx.cross_slots.release(dump);

    for ([_]cross_task.CrossTask{
        .{ .SnapshotAdopted = .{ .job = 0x1234 } },
        .{ .SnapshotAdoptFailed = .{ .job = 0x5678 } },
    }) |payload| {
        const adoption = try fx.cross_slots.acquire();
        fx.cross_slots.at(adoption).* = payload;
        const adoption_view = file.of(fx.context(), cqe(messages.CrossTaskMessageIdx, @intCast(adoption), 0));
        try expectEqualStrings("reply", innerTag(adoption_view).?);
        try expectEqual(adoption, adoption_view.snapshot.reply.cross_slot);
        try expectEqual(std.meta.activeTag(payload), std.meta.activeTag(adoption_view.snapshot.reply.task));
        fx.cross_slots.release(adoption);
    }

    const failed = try fx.cross_slots.acquire();
    fx.cross_slots.at(failed).* = .{ .CompensationLinkFailed = .{
        .index_idx = 1,
        .compensator_id = 2,
        .addr_idx = 3,
    } };
    const failed_view = file.of(fx.context(), cqe(messages.CrossTaskMessageIdx, @intCast(failed), 0));
    try expectEqualStrings("compensation_link_failed", innerTag(failed_view).?);
    fx.cross_slots.release(failed);
}

test "a negative cross-task res is a reject and keeps the slot" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();

    const free_before = fx.cross_slots.freeCount();
    const view = file.of(fx.context(), cqe(messages.CrossTaskMessageIdx, -5, 0));
    try expectEqual(std.meta.Tag(file.CQEView).ioring_reject, std.meta.activeTag(view));
    try expectEqual(std.os.linux.E.IO, view.ioring_reject.errno);
    try expect(view.ioring_reject.final);
    try expectEqual(free_before, fx.cross_slots.freeCount());
}

test "a foreign slot and an unknown index are ignored" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();

    const front_idx = try fx.ring_slots.add(.{ .accept = .{ .generation = 0 } });
    const foreign = file.of(fx.context(), cqe(front_idx, 4, 0));
    try expectEqual(std.meta.Tag(file.CQEView).ignored, std.meta.activeTag(foreign));
    try expectEqual(front_idx, foreign.ignored.task_idx);

    const untracked = file.of(fx.context(), cqe(4000, 4, 0));
    try expectEqual(std.meta.Tag(file.CQEView).ignored, std.meta.activeTag(untracked));
    try expectEqual(@as(u64, 4000), untracked.ignored.task_idx);

    const idle = try fx.ring_slots.add(.{ .idle = {} });
    const idle_view = file.of(fx.context(), cqe(idle, 4, 0));
    try expectEqual(std.meta.Tag(file.CQEView).ignored, std.meta.activeTag(idle_view));
}

test "the projection never mutates the slot tables" {
    var fx: Fixture = .{};
    try fx.init();
    defer fx.deinit();

    const task_idx = try fx.ring_slots.add(.{ .client_recv = .{ .conn = 2 } });
    const free_before = fx.cross_slots.freeCount();

    _ = file.of(fx.context(), cqe(task_idx, 4, 0));

    const after = fx.ring_slots.get(task_idx) orelse {
        try expect(false);
        return;
    };
    try expectEqual(std.meta.Tag(slots.TaskCtx).client_recv, std.meta.activeTag(after));
    try expectEqual(@as(u16, 2), after.client_recv.conn);
    try expectEqual(free_before, fx.cross_slots.freeCount());
}

test "ownedByIndex covers exactly the index-owned TaskCtx variants" {
    const Tag = std.meta.Tag(slots.TaskCtx);

    var owned: usize = 0;
    inline for (@typeInfo(Tag).@"enum".field_names) |name| {
        if (file.ownedByIndex(@field(Tag, name))) owned += 1;
    }
    try expectEqual(@as(usize, 19), owned);

    try expect(file.ownedByIndex(.timeout));
    try expect(!file.ownedByIndex(.accept));
    try expect(!file.ownedByIndex(.idle));
}

/// The tag a client frame projects to: the ops the index serves by name, and
/// `invalid` for everything a client must not send.
fn expectedClientTag(op: client_protocol.Op) []const u8 {
    return switch (op) {
        .ping => "ping",
        .commit_ping => "commit_ping",
        .busy => "busy",
        .close_conn => "close_conn",
        .pulse => "pulse",
        .create => "create",
        .append => "append",
        .overwrite => "overwrite",
        .close_session => "close_session",
        .repeat => "repeat",
        .commit_compensation_delivery => "delivery_ack",
        else => "invalid",
    };
}

test "every client op projects to its frame or to invalid" {
    var storage: [client_protocol.FRAME_CAP]u8 = undefined;
    var excluded_storage: [4]u8 = undefined;

    inline for (@typeInfo(client_protocol.Op).@"enum".field_values) |value| {
        const op: client_protocol.Op = @fromBackingInt(@intCast(value));
        const args = try client_protocol.sampleArgs(op, &excluded_storage);
        const len = try client_protocol.encodeFrame(&storage, op, args);
        const declared = (try client_protocol.readFramePrefix(storage[0..len])).?;
        const body = storage[client_protocol.FRAME_PREFIX..][0..declared];
        const decoded = try client_protocol.decode(body);

        const frame = file.ClientFrame.fromDecoded(decoded, body);
        try expectEqualStrings(expectedClientTag(op), @tagName(std.meta.activeTag(frame)));
    }
}

test "a client frame keeps the decoded values and borrows the frame body" {
    var storage: [client_protocol.FRAME_CAP]u8 = undefined;
    const args: client_protocol.Args = .{ .create = .{
        .correlation_id = 7,
        .compensator = "svc",
        .payload = "abc",
    } };
    const len = try client_protocol.encodeFrame(&storage, .create, args);
    const declared = (try client_protocol.readFramePrefix(storage[0..len])).?;
    const body = storage[client_protocol.FRAME_PREFIX..][0..declared];
    const decoded = try client_protocol.decode(body);

    const frame = file.ClientFrame.fromDecoded(decoded, body);
    try expectEqual(@as(u64, 7), frame.create.correlation_id);
    try expectEqualStrings("svc", frame.create.compensator);
    try expectEqualStrings("abc", frame.create.payload);
    try expect(file.containedIn(body, frame.create.compensator));
    try expect(file.containedIn(body, frame.create.payload));
}

test "containedIn accepts a frame subrange and rejects a foreign one" {
    var storage: [client_protocol.FRAME_CAP]u8 = undefined;
    const args: client_protocol.Args = .{ .append = .{ .session_id = 1, .payload = "abc" } };
    const len = try client_protocol.encodeFrame(&storage, .append, args);
    const body = storage[client_protocol.FRAME_PREFIX..len];

    try expect(file.containedIn(body, body));
    try expect(file.containedIn(body, body[0..1]));
    // A slice that starts inside the frame but runs past its end.
    try expect(!file.containedIn(body[0..4], body));
    // A slice that lives entirely elsewhere.
    const elsewhere = "abc";
    try expect(!file.containedIn(body, elsewhere));
}

fn peerFrame(op: u8, payload: []const u8) cluster_transport.Frame {
    return .{
        .seq_id = 1,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = op,
        .op_payload = payload,
    };
}

fn peerRecord(op: u8, payload: []const u8) cluster_transport.Frame {
    return .{
        .seq_id = 2,
        .vector_clock_frame = .{ .host_idx = 1, .state = 9 },
        .op_code = op,
        .op_payload = payload,
        .state_id = 9,
        .prev_state_id = 8,
    };
}

test "peer frames project by op code" {
    var storage: [cluster_transport.FRAME_CAP]u8 = undefined;

    const pulse_len = try cluster_transport.encodeFrame(&storage, peerFrame(cluster_transport.OP_PULSE, &.{}));
    const pulse_bytes = storage[0..pulse_len];
    const pulse_view = try cluster_transport.decodeFrame(pulse_bytes);
    try expectEqualStrings("pulse", @tagName(std.meta.activeTag(file.PeerFrame.fromView(pulse_view, pulse_bytes))));

    const ack_len = try cluster_transport.encodeFrame(&storage, peerFrame(cluster_transport.OP_PULSE_ACK, &.{}));
    const ack_bytes = storage[0..ack_len];
    const ack_view = try cluster_transport.decodeFrame(ack_bytes);
    try expectEqualStrings("pulse_ack", @tagName(std.meta.activeTag(file.PeerFrame.fromView(ack_view, ack_bytes))));

    var payload: [64]u8 = undefined;
    const decision_len = try cluster_transport.encodeDecision(&payload, .{
        .state_id = 5,
        .decision = .rejected_you_are_late,
    });
    const frame_len = try cluster_transport.encodeFrame(
        &storage,
        peerFrame(cluster_transport.OP_DECISION, payload[0..decision_len]),
    );
    const decision_bytes = storage[0..frame_len];
    const decision_view = try cluster_transport.decodeFrame(decision_bytes);
    const decision = file.PeerFrame.fromView(decision_view, decision_bytes);
    try expectEqualStrings("decision", @tagName(std.meta.activeTag(decision)));
    try expectEqual(@as(u128, 5), decision.decision.state_id);
    try expectEqual(cluster_transport.DecisionKind.rejected_you_are_late, decision.decision.decision);

    const record_len = try cluster_transport.encodeFrame(
        &storage,
        peerRecord(cluster_transport.OP_APPEND, "abc"),
    );
    const record_bytes = storage[0..record_len];
    const record_view = try cluster_transport.decodeFrame(record_bytes);
    const record = file.PeerFrame.fromView(record_view, record_bytes);
    try expectEqualStrings("record", @tagName(std.meta.activeTag(record)));
    try expectEqual(@as(u128, 9), record.record.state_id);
    try expectEqualStrings("abc", record.record.payload);
    try expect(file.containedIn(record_bytes, record.record.payload));
}

test "a peer frame this build does not know is an unknown op" {
    var storage: [cluster_transport.FRAME_CAP]u8 = undefined;

    // A reserved control code.
    const control_len = try cluster_transport.encodeFrame(&storage, peerFrame(0x04, &.{}));
    const control_bytes = storage[0..control_len];
    const control_view = try cluster_transport.decodeFrame(control_bytes);
    const control = file.PeerFrame.fromView(control_view, control_bytes);
    try expectEqualStrings("unknown_op", @tagName(std.meta.activeTag(control)));
    try expectEqual(@as(u8, 0x04), control.unknown_op);

    // A transport code: the catch-up stream is not wired into the index.
    const transport_len = try cluster_transport.encodeFrame(
        &storage,
        peerFrame(cluster_transport.OP_DELIVER_LOG, &.{}),
    );
    const transport_bytes = storage[0..transport_len];
    const transport_view = try cluster_transport.decodeFrame(transport_bytes);
    const transport = file.PeerFrame.fromView(transport_view, transport_bytes);
    try expectEqualStrings("unknown_op", @tagName(std.meta.activeTag(transport)));
    try expectEqual(cluster_transport.OP_DELIVER_LOG, transport.unknown_op);
}

test "an undecodable decision payload is malformed" {
    var storage: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(
        &storage,
        peerFrame(cluster_transport.OP_DECISION, &.{0xFF}),
    );
    const bytes = storage[0..len];
    const view = try cluster_transport.decodeFrame(bytes);
    const frame = file.PeerFrame.fromView(view, bytes);

    try expectEqualStrings("malformed", @tagName(std.meta.activeTag(frame)));
    try expectEqual(cluster_transport.PayloadError.TruncatedPayload, frame.malformed);
}
