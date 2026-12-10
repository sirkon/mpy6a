//! Tests for `replay_queue.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const binary = @import("binary.zig");

const file = @import("replay_queue.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "blobOrder compares numerically, not byte-lexicographically" {
    const a = file.testBlob(0x0102, 0);
    const b = file.testBlob(0x0201, 0);

    try std.testing.expectEqual(std.math.Order.lt, file.blobOrder({}, @constCast(&a), @constCast(&b)));
    try std.testing.expectEqual(std.math.Order.gt, file.blobOrder({}, @constCast(&b), @constCast(&a)));
}

test "blobOrder breaks time ties by the session id" {
    const a = file.testBlob(7, 0x0000_0000_0000_0001_0000_0000_0000_0001);
    const b = file.testBlob(7, 0x0000_0000_0000_0001_0000_0000_0000_0002);

    try std.testing.expectEqual(std.math.Order.lt, file.blobOrder({}, @constCast(&a), @constCast(&b)));
}

test "queue drains in tuple order and keeps ownership one-way" {
    var queue = file.ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    const entries = [_]struct { time: u64, id: u128 }{
        .{ .time = 30, .id = 3 },
        .{ .time = 10, .id = 2 },
        .{ .time = 10, .id = 1 },
        .{ .time = 20, .id = 9 },
    };
    for (entries) |entry| {
        const blob = file.testBlob(entry.time, entry.id);
        try queue.push(&blob);
    }

    try std.testing.expectEqual(@as(usize, 4), queue.count());
    try std.testing.expectEqual(@as(?u64, 10), try queue.peekRetryTime());

    const expected = [_]struct { time: u64, id: u128 }{
        .{ .time = 10, .id = 1 },
        .{ .time = 10, .id = 2 },
        .{ .time = 20, .id = 9 },
        .{ .time = 30, .id = 3 },
    };
    for (expected) |want| {
        const blob = (try queue.pop()).?;
        defer std.testing.allocator.free(blob);
        try std.testing.expectEqual(want.time, std.mem.readInt(u64, blob[file.RETRY_TIME_OFF..][0..8], .little));
        try std.testing.expectEqual(want.id, std.mem.readInt(u128, blob[file.SESSION_ID_OFF..][0..16], .little));
    }
    try std.testing.expectEqual(@as(?[]u8, null), try queue.pop());
}

test "queue removes by session id without disturbing the rest" {
    var queue = file.ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    const first = file.testBlob(5, 100);
    const second = file.testBlob(6, 200);
    const third = file.testBlob(7, 300);
    try queue.push(&first);
    try queue.push(&second);
    try queue.push(&third);

    const removed = (try queue.removeSessionId(200)).?;
    std.testing.allocator.free(removed);

    try std.testing.expectEqual(@as(usize, 2), queue.count());
    try std.testing.expectEqual(@as(?[]u8, null), try queue.removeSessionId(999));

    const head = (try queue.pop()).?;
    defer std.testing.allocator.free(head);
    try std.testing.expectEqual(@as(u128, 100), std.mem.readInt(u128, head[file.SESSION_ID_OFF..][0..16], .little));
}

test "peek does not disturb the queue" {
    var queue = file.ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    const blob = file.testBlob(11, 42);
    try queue.push(&blob);

    try std.testing.expectEqual(@as(usize, 1), queue.count());
    try std.testing.expectEqual(@as(?u64, 11), try queue.peekRetryTime());
    try std.testing.expectEqual(@as(usize, 1), queue.count());
    try std.testing.expectEqual(@as(?u64, 11), try queue.peekRetryTime());
}

test "push reports OutOfMemory from a failing allocator" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var queue = file.ReplayQueue.init(failing.allocator());
    defer queue.deinit();

    const blob = file.testBlob(1, 1);
    try std.testing.expectError(error.OutOfMemory, queue.push(&blob));
    try std.testing.expectEqual(@as(usize, 0), queue.count());
}

test "delay moves the head without touching the session data" {
    var queue = file.ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    var storage: [128]u8 = undefined;
    const blob = file.testSessionBlob(&storage, 10, 7, "marker", 3);
    try queue.push(blob);

    try std.testing.expect(try queue.delayHead(50));
    try std.testing.expectEqual(@as(?u64, 50), try queue.peekRetryTime());
    try std.testing.expectEqual(@as(?u128, 7), try queue.peekSessionId());

    const head = (try queue.peek()).?;
    try std.testing.expectEqualStrings("marker", try file.compensatorOf(head));
    try std.testing.expectEqual(@as(u32, 3), try file.retryCountOf(head));
    // Every byte after the eight of the due time is where it was.
    try std.testing.expectEqualSlices(u8, blob[8..], head[8..]);
}

test "delay on an empty queue is a no-op" {
    var queue = file.ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    try std.testing.expect(!try queue.delayHead(1));
    try std.testing.expectEqual(@as(usize, 0), queue.count());
}

test "delay at or below the head time is corruption" {
    var queue = file.ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    var storage: [128]u8 = undefined;
    const blob = file.testSessionBlob(&storage, 10, 7, "marker", 0);
    try queue.push(blob);

    try std.testing.expectError(error.CorruptInput, queue.delayHead(10));
    try std.testing.expectError(error.CorruptInput, queue.delayHead(9));
    try std.testing.expectEqual(@as(?u64, 10), try queue.peekRetryTime());
}

test "compensatorOf and retryCountOf read without decoding" {
    var storage: [128]u8 = undefined;
    const blob = file.testSessionBlob(&storage, 1, 2, "alpha", 9);

    try std.testing.expectEqualStrings("alpha", try file.compensatorOf(blob));
    try std.testing.expectEqual(@as(u32, 9), try file.retryCountOf(blob));

    try std.testing.expectError(error.CorruptInput, file.compensatorOf(blob[0 .. file.BLOB_HEAD + 4]));
    try std.testing.expectError(error.CorruptInput, file.retryCountOf(&.{}));
}

test "snapshotHandles borrows blobs and sorts into queue order" {
    var queue = file.ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    const late = file.testBlob(9, 1);
    const early = file.testBlob(1, 2);
    try queue.push(&late);
    try queue.push(&early);

    const handles = try queue.snapshotHandles();
    defer std.testing.allocator.free(handles);

    std.mem.sort([]u8, handles, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return file.blobOrder({}, a, b) == .lt;
        }
    }.less);

    try std.testing.expectEqual(@as(usize, 2), handles.len);
    try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, handles[0][file.RETRY_TIME_OFF..][0..8], .little));
    try std.testing.expectEqual(@as(u64, 9), std.mem.readInt(u64, handles[1][file.RETRY_TIME_OFF..][0..8], .little));
    try std.testing.expectEqual(@as(usize, 2), queue.count());
}
