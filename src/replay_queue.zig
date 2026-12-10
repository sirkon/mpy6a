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

pub fn testBlob(retry_time: u64, session_id: u128) [BLOB_HEAD + 1]u8 {
    var blob: [BLOB_HEAD + 1]u8 = undefined;
    std.mem.writeInt(u64, blob[RETRY_TIME_OFF..][0..8], retry_time, .little);
    std.mem.writeInt(u128, blob[SESSION_ID_OFF..][0..16], session_id, .little);
    blob[BLOB_HEAD] = 0;
    return blob;
}

/// Builds a blob whose `SessionData` carries `name` and `retry_count`, plus a
/// one-byte payload chunk.
pub fn testSessionBlob(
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

comptime {
    if (@import("builtin").is_test) {
        @import("replay_queue_test.zig").run(@This());
    }
}
