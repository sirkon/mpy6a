//! Tests for `cross_task_slots.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const zigring = @import("zigring");
const cross_task = @import("cross_task.zig");

const file = @import("cross_task_slots.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "init links every slot in index order and starts empty of handed-out slots" {
    var slots: file.CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 4);
    defer slots.deinit();

    try expectEqual(@as(i32, 0), slots.head);
    try expectEqual(@as(i32, 3), slots.tail);
    try expectEqual(@as(usize, 4), slots.freeCount());

    for (slots.nexts, 0..) |next, i| {
        const expected: i32 = if (i + 1 < slots.tasks.len) @intCast(i + 1) else -1;
        try expectEqual(expected, next);
    }
}

test "acquire pops the head and reports exhaustion" {
    var slots: file.CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 3);
    defer slots.deinit();

    var taken: [3]u32 = undefined;
    for (&taken) |*p| {
        // acquire always pops `head`, so the index it returned is the one `head`
        // pointed at before the call.
        const expected = slots.head;
        p.* = try slots.acquire();
        try expectEqual(@as(u32, @intCast(expected)), p.*);
        try expectEqual(slots.nexts[@intCast(expected)], slots.head);
    }

    try expectEqual(@as(i32, -1), slots.head);
    try expectEqual(@as(usize, 0), slots.freeCount());

    // Fully occupied: further acquires fail without disturbing the state.
    try std.testing.expectError(error.CrossTaskFull, slots.acquire());
    try std.testing.expectError(error.CrossTaskFull, slots.acquire());
    try expectEqual(@as(usize, 0), slots.freeCount());
}

test "single-slot allocator cycles between full and empty" {
    var slots: file.CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 1);
    defer slots.deinit();

    try expectEqual(@as(i32, 0), slots.head);
    try expectEqual(@as(i32, 0), slots.tail);
    try expectEqual(@as(i32, -1), slots.nexts[0]);

    const i = try slots.acquire();
    try expectEqual(@as(u32, 0), i);
    try expect(slots.at(i) == &slots.tasks[0]);
    try expectEqual(@as(i32, -1), slots.head);
    try std.testing.expectError(error.CrossTaskFull, slots.acquire());

    slots.release(0);
    try expectEqual(@as(i32, 0), slots.head);
    try expectEqual(@as(i32, 0), slots.tail);
    _ = try slots.acquire();
}

test "release appends to the tail so freed slots come back in release order" {
    var slots: file.CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 3);
    defer slots.deinit();

    for (0..3) |_| _ = try slots.acquire();
    try expectEqual(@as(i32, -1), slots.head);
    try expectEqual(@as(usize, 0), slots.freeCount());

    // First release into an empty list: the slot becomes both head and tail.
    slots.release(2);
    try expectEqual(@as(i32, 2), slots.head);
    try expectEqual(@as(i32, 2), slots.tail);
    try expectEqual(@as(i32, -1), slots.nexts[2]);

    // Second release: appended after the tail, head untouched.
    slots.release(0);
    try expectEqual(@as(i32, 2), slots.head);
    try expectEqual(@as(i32, 0), slots.tail);
    try expectEqual(@as(i32, 0), slots.nexts[2]);
    try expectEqual(@as(i32, -1), slots.nexts[0]);
    try expectEqual(@as(usize, 2), slots.freeCount());

    var order: [2]u32 = undefined;
    for (&order) |*idx| {
        idx.* = try slots.acquire();
    }
    try expectEqual(@as(u32, 2), order[0]);
    try expectEqual(@as(u32, 0), order[1]);
    try std.testing.expectError(error.CrossTaskFull, slots.acquire());
}

test "init rejects a zero-slot allocator" {
    var slots: file.CrossTaskSlots = undefined;
    try std.testing.expectError(error.InvalidSize, slots.init(std.testing.allocator, 0));
}

test "concurrent acquire and release keep every slot on the free-list" {
    const thread_count = 4;
    var slots: file.CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 8);
    defer slots.deinit();

    const Worker = struct {
        slots: *file.CrossTaskSlots,
        iterations: usize,

        fn run(self: *@This()) void {
            var k: usize = 0;
            while (k < self.iterations) : (k += 1) {
                const i = self.slots.acquire() catch continue;
                self.slots.at(i).* = .{ .SnapshotDone = .{} };
                self.slots.release(i);
            }
        }
    };

    var workers: [thread_count]Worker = undefined;
    var threads: [thread_count]zigring.Thread = undefined;
    for (&workers) |*w| w.* = .{ .slots = &slots, .iterations = 2000 };
    for (&workers, &threads) |*w, *t| try t.spawn(w, Worker.run);
    for (&threads) |t| t.join();

    try expectEqual(slots.tasks.len, slots.freeCount());
}

test "a snapshot-slot pool round-trips and enforces the same bound" {
    var slots: file.SlotPool(cross_task.SnapshotSlot) = undefined;
    try slots.init(std.testing.allocator, 2);
    defer slots.deinit();

    try expectEqual(@as(usize, 2), slots.freeCount());

    const first = try slots.acquire();
    slots.at(first).* = .{ .status = .in_flight, .job = 0x1234 };
    try expectEqual(cross_task.SnapshotSlotStatus.in_flight, slots.at(first).status);
    try expectEqual(@as(usize, 0x1234), slots.at(first).job);

    const second = try slots.acquire();
    slots.at(second).* = .{ .status = .rollback, .job = 0x5678 };
    try expectEqual(cross_task.SnapshotSlotStatus.rollback, slots.at(second).status);
    try expectEqual(@as(usize, 0x5678), slots.at(second).job);

    // Same bound as the cross-task pool, whatever the payload.
    try std.testing.expectError(error.CrossTaskFull, slots.acquire());
    try expectEqual(@as(usize, 0), slots.freeCount());

    // The elephant's clear-then-release shape.
    slots.at(second).* = .{ .status = .idle, .job = 0 };
    slots.release(second);
    try expectEqual(@as(usize, 1), slots.freeCount());
    try expectEqual(second, try slots.acquire());
}
