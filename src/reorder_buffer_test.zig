//! Tests for `reorder_buffer.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");

const file = @import("reorder_buffer.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "reorder buffer" {
    const allocator = std.testing.allocator;

    {
        // Write-delete-write-delete.
        var ordbuf: file.ReorderBuffer = undefined;
        try ordbuf.init(allocator, 128, 1);
        defer ordbuf.deinit();
        for (0..1000) |i| {
            const buf = [1]u8{@truncate(i)};
            try ordbuf.push(i, buf[0..1]);

            const res = ordbuf.popHeadCond(i) orelse {
                std.debug.panic("expected buffer, got null", .{});
            };

            try std.testing.expectEqualSlices(u8, buf[0..1], res);
        }
    }

    {
        // Write 1-2, add 0, write 4-5, add 3. And so on for a while.
        var ordbuf: file.ReorderBuffer = undefined;
        try ordbuf.init(allocator, 128, 1);
        defer ordbuf.deinit();
        for (0..15) |i| {
            const tasks = [3]u64{
                i * 3 + 1,
                i * 3 + 2,
                i * 3,
            };
            for (tasks) |value| {
                const buf = [1]u8{@truncate(value)};
                try ordbuf.push(value, buf[0..1]);
            }
        }

        for (0..15 * 3) |index| {
            if (ordbuf.popHeadCond(index + 1) != null) {
                std.debug.panic("unexpected element from the head", .{});
            }

            const res = ordbuf.popHeadCond(index) orelse {
                std.debug.panic("missing expected element {} in the head", .{index});
            };

            if (ordbuf.popHeadCond(index) != null) {
                std.debug.panic("unexpected element from the head", .{});
            }

            const ref = [1]u8{@truncate(index)};
            try std.testing.expectEqualSlices(u8, ref[0..1], res[0..1]);
        }

        if (ordbuf.popHeadCond(15 * 3) != null) {
            std.debug.panic("unexpected element from the head", .{});
        }
    }
}

test "the wave passes every consecutive committed item" {
    var ordbuf: file.ReorderBuffer = undefined;
    try ordbuf.init(std.testing.allocator, 16, 1);
    defer ordbuf.deinit();

    for ([_]u64{ 1, 2, 0 }) |value| {
        const buf = [1]u8{@truncate(value)};
        try ordbuf.push(value, buf[0..1]);
    }
    try expectEqual(@as(u64, 3), ordbuf.wave);

    try std.testing.expectError(error.OutdatedFrame, ordbuf.reserve(2));

    const three = [1]u8{3};
    try ordbuf.push(3, &three);
    try expectEqual(@as(u64, 4), ordbuf.wave);
}

test "the wave advance survives a relative slot wrap" {
    var ordbuf: file.ReorderBuffer = undefined;
    try ordbuf.init(std.testing.allocator, 16, 1);
    defer ordbuf.deinit();

    // Bring the wave to 31 with an empty pending list, so the next commit
    // lands on relative slot 0 across the ring wrap.
    for (0..31) |i| {
        const buf = [1]u8{@truncate(i)};
        try ordbuf.push(i, buf[0..1]);
        _ = ordbuf.popHeadCond(i).?;
    }
    try expectEqual(@as(u64, 31), ordbuf.wave);

    const at32 = [1]u8{32};
    try ordbuf.push(32, &at32);
    const at31 = [1]u8{31};
    try ordbuf.push(31, &at31);

    try expectEqual(@as(u64, 33), ordbuf.wave);
    try std.testing.expectError(error.OutdatedFrame, ordbuf.reserve(32));

    try std.testing.expectEqualSlices(u8, &at31, ordbuf.popHeadCond(31).?);
    try std.testing.expectEqualSlices(u8, &at32, ordbuf.popHeadCond(32).?);
}

test "a frame arrives as a prefix and two short bodies, and delivers once" {
    var ordbuf: file.ReorderBuffer = undefined;
    try ordbuf.init(std.testing.allocator, 16, 64);
    defer ordbuf.deinit();

    const frame = [_]u8{ 'h', 'd', 'r', '!' } ++ "body";
    try expectEqual(@as(usize, 8), frame.len);

    const slot = try ordbuf.reserve(0);
    @memcpy(slot[0..4], frame[0..4]);
    @memcpy(slot[4..6], frame[4..6]);
    @memcpy(slot[6..8], frame[6..8]);
    try expectEqual(@as(usize, 64), slot.len);
    ordbuf.commit(0, frame.len);

    const head = ordbuf.peekHeadCond(0) orelse std.debug.panic("missing head", .{});
    try expectEqual(@as(usize, frame.len), head.len);
    try std.testing.expectEqualSlices(u8, frame[0..], head);

    ordbuf.dropHead();
    try expect(ordbuf.peekHeadCond(0) == null);
    try expect(ordbuf.popHeadCond(0) == null);
}

test "an index below the wave and one at the window's edge are rejected" {
    var ordbuf: file.ReorderBuffer = undefined;
    try ordbuf.init(std.testing.allocator, 16, 2);
    defer ordbuf.deinit();

    try ordbuf.push(0, "aa");
    try std.testing.expectError(error.OutdatedFrame, ordbuf.reserve(0));
    // The wave is at 1 after the push, so 17 is `wave + size` and 16 is the
    // last index inside the window.
    try std.testing.expectError(error.FramesAreTooFarAway, ordbuf.reserve(17));

    const slot = try ordbuf.reserve(16);
    try expectEqual(@as(usize, 2), slot.len);
    ordbuf.abandon(16);
}

test "abandon frees the slot for reuse" {
    var ordbuf: file.ReorderBuffer = undefined;
    try ordbuf.init(std.testing.allocator, 16, 2);
    defer ordbuf.deinit();

    const first = try ordbuf.reserve(0);
    @memcpy(first[0..2], "xx");
    ordbuf.abandon(0);

    const again = try ordbuf.reserve(0);
    @memcpy(again[0..2], "yy");
    ordbuf.commit(0, 2);

    try std.testing.expectEqualSlices(u8, "yy", ordbuf.popHeadCond(0).?);
}

test "reset clears the wave, the list, the lengths and the reservation" {
    var ordbuf: file.ReorderBuffer = undefined;
    try ordbuf.init(std.testing.allocator, 16, 2);
    defer ordbuf.deinit();

    try ordbuf.push(1, "bb");
    _ = try ordbuf.reserve(0);

    ordbuf.reset();

    try expectEqual(@as(u64, 0), ordbuf.wave);
    try expect(ordbuf.peekHeadCond(0) == null);
    try expect(ordbuf.peekHeadCond(1) == null);

    const slot = try ordbuf.reserve(0);
    @memcpy(slot[0..1], "z");
    ordbuf.commit(0, 1);
    try std.testing.expectEqualSlices(u8, "z", ordbuf.peekHeadCond(0).?);
}

test "the shim records the pushed length, not the slot size" {
    var ordbuf: file.ReorderBuffer = undefined;
    try ordbuf.init(std.testing.allocator, 16, 8);
    defer ordbuf.deinit();

    try ordbuf.push(0, "abc");
    try expectEqual(@as(usize, 3), ordbuf.peekHeadCond(0).?.len);
    try std.testing.expectEqualSlices(u8, "abc", ordbuf.popHeadCond(0).?);
}

test "init rejects a non-power-of-two and an oversized window" {
    var ordbuf: file.ReorderBuffer = undefined;
    try std.testing.expectError(
        error.ReorderBufferSizeMustBeAPowOf2,
        ordbuf.init(std.testing.allocator, 3, 8),
    );
    try std.testing.expectError(
        error.ReorderBufferNoMoreThan32KibItems,
        ordbuf.init(std.testing.allocator, 0x1_0000, 8),
    );
}
