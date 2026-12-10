//! Tests for `order_list.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");

const file = @import("order_list.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "OrderedU128Pool basic flow" {
    var pool: file.OrderList = undefined;
    try pool.init(std.testing.allocator, 10);
    defer pool.deinit();

    const h1 = try pool.push(100);
    const h2 = try pool.push(200);
    const h3 = try pool.push(300);

    pool.remove(h2); // Remove mid by an index.
    const h4 = try pool.push(400);
    _ = .{ h1, h3, h4 };

    var it = pool.iterator();
    try std.testing.expectEqual(@as(?u128, 100), it.next());
    try std.testing.expectEqual(@as(?u128, 300), it.next());
    try std.testing.expectEqual(@as(?u128, 400), it.next());
    try std.testing.expectEqual(@as(?u128, null), it.next());
}

test "order list grows and keeps indices" {
    var pool: file.OrderList = undefined;
    try pool.init(std.testing.allocator, 4);
    defer pool.deinit();

    var indices: [12]u32 = undefined;
    for (&indices, 0..) |*idx, i| {
        idx.* = try pool.push(@intCast(1000 + i));
    }

    // The first four indices are the original ones; growth appends new slots,
    // it never renumbers what the map already references.
    for (indices, 0..) |idx, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i + 1)), idx);
    }
    try std.testing.expectEqual(@as(u32, 12), pool.len());

    var it = pool.iterator();
    var expected: u128 = 1000;
    while (it.next()) |key| : (expected += 1) {
        try std.testing.expectEqual(expected, key);
    }
    try std.testing.expectEqual(@as(u128, 1012), expected);

    // A removal after growth frees its index for a later push without moving
    // any surviving entry.
    pool.remove(indices[2]);
    const reused = try pool.push(2000);
    try std.testing.expectEqual(@as(u32, 3), reused);
    try std.testing.expectEqual(@as(u32, 12), pool.len());
}

test "order list pops the front" {
    var pool: file.OrderList = undefined;
    try pool.init(std.testing.allocator, 4);
    defer pool.deinit();

    _ = try pool.push(7);
    _ = try pool.push(8);
    _ = try pool.push(9);

    try std.testing.expectEqual(@as(?u128, 7), pool.front());
    try std.testing.expectEqual(@as(?u128, 7), pool.popFront());
    try std.testing.expectEqual(@as(?u128, 8), pool.front());
    try std.testing.expectEqual(@as(?u128, 8), pool.popFront());
    try std.testing.expectEqual(@as(?u128, 9), pool.popFront());
    try std.testing.expectEqual(@as(?u128, null), pool.front());
    try std.testing.expectEqual(@as(?u128, null), pool.popFront());
    try std.testing.expectEqual(@as(u32, 0), pool.len());
}

test "an empty order list yields nothing" {
    var pool: file.OrderList = undefined;
    try pool.init(std.testing.allocator, 4);
    defer pool.deinit();

    var it = pool.iterator();
    try std.testing.expectEqual(@as(?u128, null), it.next());
}
