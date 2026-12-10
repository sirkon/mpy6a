//! Tests for `cross_task.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const messages = @import("messages.zig");

const file = @import("cross_task.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const posix = std.posix;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "variants round-trip through a slot" {
    var slots: @import("cross_task_slots.zig").CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 6);
    defer slots.deinit();

    const a = try slots.acquire();
    slots.at(a).* = .{ .ServerSocket = .{ .fd = 42 } };
    try expectEqual(@as(posix.fd_t, 42), slots.at(a).ServerSocket.fd);

    // One snapshot request and one reply per direction.
    const e = try slots.acquire();
    slots.at(e).* = .{ .SnapshotCreate = .{ .job = @intFromPtr(&slots) } };
    try expectEqual(@as(usize, @intFromPtr(&slots)), slots.at(e).SnapshotCreate.job);

    const f = try slots.acquire();
    slots.at(f).* = .{ .SnapshotFd = .{ .fd = 9 } };
    try expectEqual(@as(posix.fd_t, 9), slots.at(f).SnapshotFd.fd);

    // The peer vocabulary: a promoted link and the shared peer listener.
    const g = try slots.acquire();
    slots.at(g).* = .{ .PeerLink = .{
        .fd = 11,
        .host_idx = 2,
        .index_idx = 3,
        .version = @import("cluster_transport.zig").VERSION,
        .ring_ops_exponent = 12,
        .source_ok = true,
    } };
    const link = slots.at(g).PeerLink;
    try expectEqual(@as(posix.fd_t, 11), link.fd);
    try expectEqual(@as(u8, 2), link.host_idx);
    try expectEqual(@as(u16, 3), link.index_idx);
    try expectEqual(@import("cluster_transport.zig").VERSION, link.version);
    try expectEqual(@as(u8, 12), link.ring_ops_exponent);
    try expect(link.source_ok);

    const h = try slots.acquire();
    slots.at(h).* = .{ .PeerServerSocket = .{ .fd = 12 } };
    try expectEqual(@as(posix.fd_t, 12), slots.at(h).PeerServerSocket.fd);

    const i = try slots.acquire();
    slots.at(i).* = .{ .ClientLink = .{ .fd = 13, .index_idx = 4 } };
    try expectEqual(@as(posix.fd_t, 13), slots.at(i).ClientLink.fd);
    try expectEqual(@as(u16, 4), slots.at(i).ClientLink.index_idx);

    try std.testing.expectError(error.CrossTaskFull, slots.acquire());
}

test "a client link payload roundtrips through a slot" {
    var slots: @import("cross_task_slots.zig").CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 1);
    defer slots.deinit();

    // Every field survives the hand-over: the descriptor the receiver adopts,
    // the index it checks itself against and the name and timeouts the
    // greeting settled.
    const slot = try slots.acquire();
    slots.at(slot).* = .{ .ClientLink = .{
        .fd = 21,
        .index_idx = 2,
        .compensator_id = 7,
        .ping_timeout_s = 4,
        .pulse_refresh_ms = 1800,
    } };

    const link = slots.at(slot).ClientLink;
    try expectEqual(@as(posix.fd_t, 21), link.fd);
    try expectEqual(@as(u16, 2), link.index_idx);
    try expectEqual(@as(u16, 7), link.compensator_id);
    try expectEqual(@as(u16, 4), link.ping_timeout_s);
    try expectEqual(@as(u16, 1800), link.pulse_refresh_ms);
    try expectEqual(@as(usize, 12), @sizeOf(@FieldType(file.CrossTask, "ClientLink")));
}

test "the link payload and the union stay within sixteen bytes" {
    // The index keys its pool by the name and the address number, and arms the
    // link with the compensator's own two timeouts: all of it travels in the
    // three words the slot holds.
    try expectEqual(@as(usize, 12), @sizeOf(@FieldType(file.CrossTask, "CompensationLink")));
    try expectEqual(@as(usize, 6), @sizeOf(@FieldType(file.CrossTask, "CompensationRequest")));
    try expectEqual(@as(usize, 6), @sizeOf(@FieldType(file.CrossTask, "CompensationLinkFailed")));
    try expect(@sizeOf(file.CrossTask) <= 16);

    var slots: @import("cross_task_slots.zig").CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 4);
    defer slots.deinit();

    const request = try slots.acquire();
    slots.at(request).* = .{ .CompensationRequest = .{ .compensator_id = 3, .index_idx = 1, .addr_idx = 2 } };
    try expectEqual(@as(u16, 3), slots.at(request).CompensationRequest.compensator_id);
    try expectEqual(@as(u16, 1), slots.at(request).CompensationRequest.index_idx);
    try expectEqual(@as(u8, 2), slots.at(request).CompensationRequest.addr_idx);

    const link = try slots.acquire();
    slots.at(link).* = .{ .CompensationLink = .{
        .fd = 31,
        .index_idx = 1,
        .compensator_id = 3,
        .ping_timeout_s = 4,
        .pulse_refresh_ms = 1800,
    } };
    const payload = slots.at(link).CompensationLink;
    try expectEqual(@as(posix.fd_t, 31), payload.fd);
    try expectEqual(@as(u16, 1), payload.index_idx);
    try expectEqual(@as(u16, 3), payload.compensator_id);
    try expectEqual(@as(u16, 4), payload.ping_timeout_s);
    try expectEqual(@as(u16, 1800), payload.pulse_refresh_ms);

    const failed = try slots.acquire();
    slots.at(failed).* = .{ .CompensationLinkFailed = .{ .index_idx = 1, .compensator_id = 3, .addr_idx = 2 } };
    try expectEqual(@as(u8, 2), slots.at(failed).CompensationLinkFailed.addr_idx);
}

test "the snapshot requests carry a job and the replies carry status alone" {
    var slots: @import("cross_task_slots.zig").CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 16);
    defer slots.deinit();

    const requests = [_]file.CrossTask{
        .{ .SnapshotCreate = .{ .job = 1 } },
        .{ .SnapshotDump = .{ .job = 2 } },
        .{ .SnapshotCleanup = .{ .job = 3 } },
        .{ .SnapshotClose = .{ .job = 4 } },
    };
    for (requests, 0..) |request, i| {
        const idx = try slots.acquire();
        slots.at(idx).* = request;
        const job = switch (slots.at(idx).*) {
            .SnapshotCreate => |p| p.job,
            .SnapshotDump => |p| p.job,
            .SnapshotCleanup => |p| p.job,
            .SnapshotClose => |p| p.job,
            else => unreachable,
        };
        try expectEqual(std.meta.activeTag(request), std.meta.activeTag(slots.at(idx).*));
        try expectEqual(i + 1, job);
    }

    const replies = [_]file.CrossTask{
        .{ .SnapshotCreateFailed = .{} },
        .{ .SnapshotDumped = .{} },
        .{ .SnapshotDumpFailed = .{} },
        .{ .SnapshotAbandon = .{} },
        .{ .SnapshotDone = .{} },
    };
    for (replies) |reply| {
        const idx = try slots.acquire();
        slots.at(idx).* = reply;
        // Stored by copy: the slot holds the variant's tag, not a destructor.
        try expectEqual(std.meta.activeTag(reply), std.meta.activeTag(slots.at(idx).*));
    }
}

test "the snapshot slot payload is two words" {
    try expect(@sizeOf(file.SnapshotSlot) <= 16);
    const slot = file.SnapshotSlot{ .status = .in_flight, .job = 42 };
    try expectEqual(file.SnapshotSlotStatus.in_flight, slot.status);
    try expectEqual(@as(usize, 42), slot.job);
    try expectEqual(@as(usize, 1), @backingInt(file.SnapshotSlotStatus.in_flight));
    try expectEqual(@as(usize, 2), @backingInt(file.SnapshotSlotStatus.rollback));
    try expectEqual(@as(usize, 0), @backingInt(file.SnapshotSlotStatus.idle));
}

test "a shutdown demand travels without a slot" {
    // The demand and the stop report are control messages: a reserved
    // `taskIdx` plus one word of `res`, never a `CrossTaskSlots` entry. The
    // slot-borne shutdown vocabulary is gone with the per-front drain.
    try expect(messages.isReserved(messages.ShutdownDemandIdx));
    try expect(messages.isReserved(messages.ShutdownDoneIdx));
    try expect(!@hasField(file.CrossTask, "ShutdownDemand"));
    try expect(!@hasField(file.CrossTask, "SoftShutdown"));
    try expect(!@hasField(file.CrossTask, "IndexDrained"));
}

test "control codes stay positive and below the payload space" {
    // `MSG_RING` hands the sender's `msg_result` over verbatim, so a control
    // code must stay positive (an errno is negative) and below the old
    // payload-less wakeup base.
    try expect(messages.ShutdownTickMsgResult > 0);
    try expect(messages.ShutdownTickMsgResult < messages.control_msg_result_limit);
}
