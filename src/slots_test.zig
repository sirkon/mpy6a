//! Tests for `slots.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const zigring = @import("zigring");
const messages = @import("messages.zig");
const wal = @import("wal.zig");

const file = @import("slots.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "capacity validation" {
    var slots: file.RingSlots = undefined;
    try slots.init(std.testing.allocator, 4096);
    slots.deinit();

    try std.testing.expectError(error.InvalidSlotsCapacity, slots.init(std.testing.allocator, 1024));
    try std.testing.expectError(error.InvalidSlotsCapacity, slots.init(std.testing.allocator, 8192));
    try std.testing.expectError(error.InvalidSlotsCapacity, slots.init(std.testing.allocator, 4097));
}

test "add/get/del round-trip and index reuse" {
    var slots: file.RingSlots = undefined;
    try slots.init(std.testing.allocator, 4096);
    defer slots.deinit();

    const a = try slots.add(.{ .recv = .{ .fd = 7 } });
    const b = try slots.add(.{ .recv = .{ .fd = 9 } });
    try expect(a != b);

    try expectEqual(@as(std.posix.fd_t, 7), slots.get(a).?.recv.fd);
    try expectEqual(@as(std.posix.fd_t, 9), slots.get(b).?.recv.fd);

    slots.del(a);
    try expect(slots.get(a) == null);

    // The freed index comes back from the free-list.
    const c = try slots.add(.{ .close = .{ .fd = 11 } });
    try expectEqual(a, c);
    try expectEqual(@as(std.posix.fd_t, 11), slots.get(c).?.close.fd);
}

test "reserved control indices never resolve to a slot" {
    var slots: file.RingSlots = undefined;
    try slots.init(std.testing.allocator, 4096);
    defer slots.deinit();

    // Seed every slot so the whole index space is occupied.
    const taken = try std.testing.allocator.alloc(u64, file.min_capacity);
    defer std.testing.allocator.free(taken);
    for (taken) |*t| t.* = try slots.add(.idle);

    for (taken) |idx| try expect(idx < file.max_capacity);

    // Reserved indices are far outside the hand-out range and have no context.
    for (messages.reserved_task_indices) |reserved| {
        try expect(reserved >= file.max_capacity);
        try expect(slots.get(reserved) == null);
    }
}

test "wal contexts round-trip through the slot table" {
    var slots: file.RingSlots = undefined;
    try slots.init(std.testing.allocator, 4096);
    defer slots.deinit();

    // Both variants are plain data: a pointer plus scalars, no destructor.
    var writer: wal.WalWriteFile = undefined;
    var process: wal.FileReadProcess = undefined;
    var buf: [512]u8 = undefined;

    const flush = try slots.add(.{ .wal_flush = .{ .writer = &writer } });
    const read = try slots.add(.{ .file_read = .{
        .file_process = &process,
        .offset = 4096,
        .buf = &buf,
    } });

    try expectEqual(@as(*wal.WalWriteFile, &writer), slots.get(flush).?.wal_flush.writer);

    const ctx = slots.get(read).?.file_read;
    try expectEqual(@as(*wal.FileReadProcess, &process), ctx.file_process);
    try expectEqual(@as(u64, 4096), ctx.offset);
    try expectEqual(@as(usize, 512), ctx.buf.len);
    try expect(@intFromPtr(ctx.buf.ptr) == @intFromPtr(&buf));

    slots.del(flush);
    slots.del(read);
    try expect(slots.get(flush) == null);
    try expect(slots.get(read) == null);
}

test "the switch predicate's contexts round-trip through the slot table" {
    var slots: file.RingSlots = undefined;
    try slots.init(std.testing.allocator, 4096);
    defer slots.deinit();

    // All three are plain data: the link they name plus its epoch, nothing else.
    const pulse = try slots.add(.{ .pulse = .{ .host_idx = 1, .epoch = 7 } });
    const timeout = try slots.add(.{ .predicate_timeout = .{ .host_idx = 1, .epoch = 7 } });
    const keepalive = try slots.add(.{ .keepalive_tick = .{ .host_idx = 1, .epoch = 7 } });

    try expectEqual(@as(u8, 1), slots.get(pulse).?.pulse.host_idx);
    try expectEqual(@as(u32, 7), slots.get(timeout).?.predicate_timeout.epoch);
    try expectEqual(@as(u32, 7), slots.get(keepalive).?.keepalive_tick.epoch);

    slots.del(pulse);
    slots.del(timeout);
    slots.del(keepalive);
    try expect(slots.get(pulse) == null);
    try expect(slots.get(timeout) == null);
    try expect(slots.get(keepalive) == null);
}

test "del on a reserved or already-freed index is a no-op" {
    var slots: file.RingSlots = undefined;
    try slots.init(std.testing.allocator, 4096);
    defer slots.deinit();

    for (messages.reserved_task_indices) |reserved| slots.del(reserved);
    const a = try slots.add(.idle);
    slots.del(a);
    slots.del(a);
    slots.del(a + 100_000);

    // The table is still usable after the spurious deletes.
    const b = try slots.add(.idle);
    try expectEqual(a, b);
}
