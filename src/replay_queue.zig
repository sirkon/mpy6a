//! The ordered queue of sessions awaiting replay.
//!
//! Stage one is a `std.PriorityQueue` over opaque replay blobs. Later the
//! wrapper is replaced by an object with the same surface and composite
//! internals, where the heap is only one provider among several ordered files.
//! The wrapper exists from the start so that its failable surface already
//! expresses failures of the backing storage: today allocation, later the
//! file-backed providers.
//!
//! The blob layout is the queue's storage contract: a fixed 24-byte head with
//! the ordering key, then the length-prefixed `SessionData` bytes.

const std = @import("std");
const binary = @import("binary.zig");

/// Offset of `retry_time: LE(u64)` inside a blob.
pub const RETRY_TIME_OFF: usize = 0;
/// Offset of `session_id: LE(u128)` inside a blob.
pub const SESSION_ID_OFF: usize = 8;
/// The fixed head of every replay blob: retry time then session id.
pub const BLOB_HEAD: usize = 24;

/// Extended when the composite/file-backed providers land.
pub const Error = error{ OutOfMemory, CorruptInput };

/// Offset of the length-prefixed `SessionData` inside a blob.
const SESSION_DATA_OFF: usize = BLOB_HEAD;
/// Offset of `original_id: LE(u128)` inside `SessionData`; the compensator
/// name starts right after it.
const COMPENSATOR_OFF: usize = 16;

/// Numeric tuple order on the blob heads: retry time first, session id
/// second. Both heads are decoded into integers and compared numerically; a
/// `memcmp` over the little-endian bytes is not the tuple order (`0x0102` is
/// less than `0x0201` numerically, while byte-lexicographic order says the
/// opposite) and is deliberately not used.
pub fn blobOrder(_: void, a: []u8, b: []u8) std.math.Order {
    std.debug.assert(a.len >= BLOB_HEAD);
    std.debug.assert(b.len >= BLOB_HEAD);

    const a_time = std.mem.readInt(u64, a[RETRY_TIME_OFF..][0..8], .little);
    const b_time = std.mem.readInt(u64, b[RETRY_TIME_OFF..][0..8], .little);
    if (a_time != b_time) return std.math.order(a_time, b_time);

    const a_id = std.mem.readInt(u128, a[SESSION_ID_OFF..][0..16], .little);
    const b_id = std.mem.readInt(u128, b[SESSION_ID_OFF..][0..16], .little);
    return std.math.order(a_id, b_id);
}

/// The compensator name stored in `blob`, borrowed. Two length reads and a
/// slice: `SessionData` is not decoded, nothing is copied. The name sits at
/// `BLOB_HEAD + uvarintLen(sd_len) + 16`, preceded by its own `uvarint`.
pub fn compensatorOf(blob: []const u8) Error![]const u8 {
    const sd = try sessionDataOffset(blob);
    const name = binary.getUvarint(blob[sd + COMPENSATOR_OFF ..]) catch
        return error.CorruptInput;
    const name_len = std.math.cast(usize, name.value) orelse return error.CorruptInput;
    const start = sd + COMPENSATOR_OFF + name.len;
    if (start > blob.len or blob.len - start < name_len) return error.CorruptInput;
    return blob[start..][0..name_len];
}

/// The `retry_count: u32` stored in `blob`, decoded in place.
pub fn retryCountOf(blob: []const u8) Error!u32 {
    const sd = try sessionDataOffset(blob);
    const name = binary.getUvarint(blob[sd + COMPENSATOR_OFF ..]) catch
        return error.CorruptInput;
    const name_len = std.math.cast(usize, name.value) orelse return error.CorruptInput;
    const at = sd + COMPENSATOR_OFF + name.len + name_len;
    if (at > blob.len or blob.len - at < 4) return error.CorruptInput;
    return std.mem.readInt(u32, blob[at..][0..4], .little);
}

fn sessionDataOffset(blob: []const u8) Error!usize {
    if (blob.len < SESSION_DATA_OFF + 1) return error.CorruptInput;
    const sd_len = binary.getUvarint(blob[SESSION_DATA_OFF..]) catch
        return error.CorruptInput;
    const sd = SESSION_DATA_OFF + sd_len.len;
    const len = std.math.cast(usize, sd_len.value) orelse return error.CorruptInput;
    if (sd > blob.len or blob.len - sd < len) return error.CorruptInput;
    if (len < COMPENSATOR_OFF + 1) return error.CorruptInput;
    return sd;
}

/// The stage-one queue. Owns every blob it holds: `push` copies, `pop` and
/// `removeSessionId` transfer ownership, `deinit` frees what is left, and
/// `snapshotHandles` only borrows.
pub const ReplayQueue = struct {
    const Self = @This();
    const Inner = std.PriorityQueue([]u8, void, blobOrder);

    allocator: std.mem.Allocator,
    inner: Inner,

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .inner = .empty,
        };
    }

    /// Borrow of the head blob, valid until the queue's next mutation.
    pub fn peek(self: *Self) Error!?[]u8 {
        return self.inner.peek();
    }

    /// The recorded due time of the head, decoded; null when empty. The
    /// mechanical helper for the service loop's external time check.
    pub fn peekRetryTime(self: *Self) Error!?u64 {
        const blob = self.inner.peek() orelse return null;
        return std.mem.readInt(u64, blob[RETRY_TIME_OFF..][0..8], .little);
    }

    /// The session id of the head, decoded; null when empty.
    pub fn peekSessionId(self: *Self) Error!?u128 {
        const blob = self.inner.peek() orelse return null;
        return std.mem.readInt(u128, blob[SESSION_ID_OFF..][0..16], .little);
    }

    /// Re-arms the head with `retry_time` and leaves every other byte of the
    /// blob alone: `SessionData` is neither decoded nor re-encoded, so
    /// `retry_count` cannot change here. An empty queue is a quiet no-op (a
    /// replica has nothing to delay); a time at or below the head's own is
    /// corruption, because the planner only ever moves a due time forward.
    pub fn delayHead(self: *Self, retry_time: u64) Error!bool {
        const blob = self.inner.peek() orelse return false;
        const current = std.mem.readInt(u64, blob[RETRY_TIME_OFF..][0..8], .little);
        if (retry_time <= current) return error.CorruptInput;

        const owned = (try self.pop()).?;
        errdefer self.allocator.free(owned);

        std.mem.writeInt(u64, owned[RETRY_TIME_OFF..][0..8], retry_time, .little);
        try self.inner.push(self.allocator, owned);
        return true;
    }

    /// Copies the blob; the queue owns its copy.
    pub fn push(self: *Self, blob: []const u8) Error!void {
        const owned = try self.allocator.dupe(u8, blob);
        errdefer self.allocator.free(owned);
        try self.inner.push(self.allocator, owned);
    }

    /// Removes the head and transfers ownership of the blob.
    pub fn pop(self: *Self) Error!?[]u8 {
        return self.inner.pop();
    }

    /// O(n) scan matching the session id at blob bytes `[8, 24)`, then the
    /// heap's `popIndex`; transfers the blob. `std`'s `update()` only matches
    /// a full `(time, id)` pair and is useless for closing or re-arming a
    /// queued session by id.
    pub fn removeSessionId(self: *Self, id: u128) Error!?[]u8 {
        for (self.inner.items, 0..) |blob, i| {
            const queued_id = std.mem.readInt(
                u128,
                blob[SESSION_ID_OFF..][0..16],
                .little,
            );
            if (queued_id == id) return self.inner.popIndex(i);
        }
        return null;
    }

    pub fn count(self: *const Self) usize {
        return self.inner.items.len;
    }

    /// Ordered-dump support: duplicates the handle slice only; the blobs are
    /// borrowed and stay owned by the queue. The dump sorts the handles with
    /// `blobOrder` and emits in that order.
    pub fn snapshotHandles(self: *Self) Error![][]u8 {
        const handles = try self.allocator.alloc([]u8, self.inner.items.len);
        @memcpy(handles, self.inner.items);
        return handles;
    }

    /// Frees every blob still held, then the items array.
    pub fn deinit(self: *Self) void {
        for (self.inner.items) |blob| self.allocator.free(blob);
        self.inner.deinit(self.allocator);
        self.* = undefined;
    }
};

fn testBlob(retry_time: u64, session_id: u128) [BLOB_HEAD + 1]u8 {
    var blob: [BLOB_HEAD + 1]u8 = undefined;
    std.mem.writeInt(u64, blob[RETRY_TIME_OFF..][0..8], retry_time, .little);
    std.mem.writeInt(u128, blob[SESSION_ID_OFF..][0..16], session_id, .little);
    blob[BLOB_HEAD] = 0;
    return blob;
}

test "blobOrder compares numerically, not byte-lexicographically" {
    const a = testBlob(0x0102, 0);
    const b = testBlob(0x0201, 0);

    try std.testing.expectEqual(std.math.Order.lt, blobOrder({}, @constCast(&a), @constCast(&b)));
    try std.testing.expectEqual(std.math.Order.gt, blobOrder({}, @constCast(&b), @constCast(&a)));
}

test "blobOrder breaks time ties by the session id" {
    const a = testBlob(7, 0x0000_0000_0000_0001_0000_0000_0000_0001);
    const b = testBlob(7, 0x0000_0000_0000_0001_0000_0000_0000_0002);

    try std.testing.expectEqual(std.math.Order.lt, blobOrder({}, @constCast(&a), @constCast(&b)));
}

test "queue drains in tuple order and keeps ownership one-way" {
    var queue = ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    const entries = [_]struct { time: u64, id: u128 }{
        .{ .time = 30, .id = 3 },
        .{ .time = 10, .id = 2 },
        .{ .time = 10, .id = 1 },
        .{ .time = 20, .id = 9 },
    };
    for (entries) |entry| {
        const blob = testBlob(entry.time, entry.id);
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
        try std.testing.expectEqual(want.time, std.mem.readInt(u64, blob[RETRY_TIME_OFF..][0..8], .little));
        try std.testing.expectEqual(want.id, std.mem.readInt(u128, blob[SESSION_ID_OFF..][0..16], .little));
    }
    try std.testing.expectEqual(@as(?[]u8, null), try queue.pop());
}

test "queue removes by session id without disturbing the rest" {
    var queue = ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    const first = testBlob(5, 100);
    const second = testBlob(6, 200);
    const third = testBlob(7, 300);
    try queue.push(&first);
    try queue.push(&second);
    try queue.push(&third);

    const removed = (try queue.removeSessionId(200)).?;
    std.testing.allocator.free(removed);

    try std.testing.expectEqual(@as(usize, 2), queue.count());
    try std.testing.expectEqual(@as(?[]u8, null), try queue.removeSessionId(999));

    const head = (try queue.pop()).?;
    defer std.testing.allocator.free(head);
    try std.testing.expectEqual(@as(u128, 100), std.mem.readInt(u128, head[SESSION_ID_OFF..][0..16], .little));
}

test "peek does not disturb the queue" {
    var queue = ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    const blob = testBlob(11, 42);
    try queue.push(&blob);

    try std.testing.expectEqual(@as(usize, 1), queue.count());
    try std.testing.expectEqual(@as(?u64, 11), try queue.peekRetryTime());
    try std.testing.expectEqual(@as(usize, 1), queue.count());
    try std.testing.expectEqual(@as(?u64, 11), try queue.peekRetryTime());
}

test "push reports OutOfMemory from a failing allocator" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var queue = ReplayQueue.init(failing.allocator());
    defer queue.deinit();

    const blob = testBlob(1, 1);
    try std.testing.expectError(error.OutOfMemory, queue.push(&blob));
    try std.testing.expectEqual(@as(usize, 0), queue.count());
}

/// Builds a blob whose `SessionData` carries `name` and `retry_count`, plus a
/// one-byte payload chunk.
fn testSessionBlob(
    buffer: []u8,
    retry_time: u64,
    session_id: u128,
    name: []const u8,
    retry_count: u32,
) []u8 {
    var pos: usize = BLOB_HEAD;
    const data = [_]u8{ 0, 'x' };
    const sd_len = 16 + binary.uvarintLen(name.len) + name.len + 4 +
        binary.uvarintLen(data.len) + data.len;
    pos += binary.putUvarint(buffer[pos..], sd_len) catch unreachable;

    std.mem.writeInt(u64, buffer[RETRY_TIME_OFF..][0..8], retry_time, .little);
    std.mem.writeInt(u128, buffer[SESSION_ID_OFF..][0..16], session_id, .little);

    std.mem.writeInt(u128, buffer[pos..][0..16], 0xAA, .little);
    pos += 16;
    pos += binary.putUvarint(buffer[pos..], name.len) catch unreachable;
    @memcpy(buffer[pos..][0..name.len], name);
    pos += name.len;
    std.mem.writeInt(u32, buffer[pos..][0..4], retry_count, .little);
    pos += 4;
    pos += binary.putUvarint(buffer[pos..], data.len) catch unreachable;
    @memcpy(buffer[pos..][0..data.len], &data);
    pos += data.len;
    return buffer[0..pos];
}

test "delay moves the head without touching the session data" {
    var queue = ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    var storage: [128]u8 = undefined;
    const blob = testSessionBlob(&storage, 10, 7, "marker", 3);
    try queue.push(blob);

    try std.testing.expect(try queue.delayHead(50));
    try std.testing.expectEqual(@as(?u64, 50), try queue.peekRetryTime());
    try std.testing.expectEqual(@as(?u128, 7), try queue.peekSessionId());

    const head = (try queue.peek()).?;
    try std.testing.expectEqualStrings("marker", try compensatorOf(head));
    try std.testing.expectEqual(@as(u32, 3), try retryCountOf(head));
    // Every byte after the eight of the due time is where it was.
    try std.testing.expectEqualSlices(u8, blob[8..], head[8..]);
}

test "delay on an empty queue is a no-op" {
    var queue = ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    try std.testing.expect(!try queue.delayHead(1));
    try std.testing.expectEqual(@as(usize, 0), queue.count());
}

test "delay at or below the head time is corruption" {
    var queue = ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    var storage: [128]u8 = undefined;
    const blob = testSessionBlob(&storage, 10, 7, "marker", 0);
    try queue.push(blob);

    try std.testing.expectError(error.CorruptInput, queue.delayHead(10));
    try std.testing.expectError(error.CorruptInput, queue.delayHead(9));
    try std.testing.expectEqual(@as(?u64, 10), try queue.peekRetryTime());
}

test "compensatorOf and retryCountOf read without decoding" {
    var storage: [128]u8 = undefined;
    const blob = testSessionBlob(&storage, 1, 2, "alpha", 9);

    try std.testing.expectEqualStrings("alpha", try compensatorOf(blob));
    try std.testing.expectEqual(@as(u32, 9), try retryCountOf(blob));

    try std.testing.expectError(error.CorruptInput, compensatorOf(blob[0 .. BLOB_HEAD + 4]));
    try std.testing.expectError(error.CorruptInput, retryCountOf(&.{}));
}

test "snapshotHandles borrows blobs and sorts into queue order" {
    var queue = ReplayQueue.init(std.testing.allocator);
    defer queue.deinit();

    const late = testBlob(9, 1);
    const early = testBlob(1, 2);
    try queue.push(&late);
    try queue.push(&early);

    const handles = try queue.snapshotHandles();
    defer std.testing.allocator.free(handles);

    std.mem.sort([]u8, handles, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return blobOrder({}, a, b) == .lt;
        }
    }.less);

    try std.testing.expectEqual(@as(usize, 2), handles.len);
    try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, handles[0][RETRY_TIME_OFF..][0..8], .little));
    try std.testing.expectEqual(@as(u64, 9), std.mem.readInt(u64, handles[1][RETRY_TIME_OFF..][0..8], .little));
    try std.testing.expectEqual(@as(usize, 2), queue.count());
}
