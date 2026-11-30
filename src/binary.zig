//! The shared binary encoding toolkit.
//!
//! Both the cluster wire codec and the log record codec are built from these
//! primitives: little-endian scalars, `u128` as two low-first `u64` halves,
//! base-128 varints and length-prefixed byte slices. The op codecs themselves
//! are never shared; only this arithmetic is.
//!
//! Every function is bounds-checked. An encode that does not fit returns
//! `BufferTooSmall`; a decode that runs off the end returns `TruncatedInput`;
//! a malformed varint returns `CorruptInput`; a reader asked to confirm the
//! end returns `TrailingBytes`.

const std = @import("std");

/// The codec's failures. An encoder cannot produce `TruncatedInput`,
/// `TrailingBytes` or `CorruptInput`; a decoder cannot produce
/// `BufferTooSmall`.
pub const Error = error{
    BufferTooSmall,
    TruncatedInput,
    TrailingBytes,
    CorruptInput,
};

/// Writes `value` little-endian and returns the bytes written.
///
/// The width is the bit width of the value's type, so `u8`, `u16`, `u32` and
/// `u64` all round trip through the matching `getScalar` width.
pub inline fn putScalar(dst: []u8, value: anytype) Error!usize {
    const width = @bitSizeOf(@TypeOf(value)) / 8;
    if (dst.len < width) return error.BufferTooSmall;

    switch (width) {
        1 => dst[0] = @bitCast(value),
        2 => std.mem.writeInt(u16, dst[0..2], @bitCast(value), .little),
        4 => std.mem.writeInt(u32, dst[0..4], @bitCast(value), .little),
        8 => std.mem.writeInt(u64, dst[0..8], @bitCast(value), .little),
        else => @compileError("unsupported scalar width"),
    }

    return width;
}

/// Reads one little-endian scalar of type `T`.
pub inline fn getScalar(comptime T: type, src: []const u8) Error!T {
    const width = @sizeOf(T);
    if (src.len < width) return error.TruncatedInput;
    return std.mem.readInt(T, src[0..width], .little);
}

/// Writes a `u128` low half first and returns the bytes written.
pub inline fn putU128(dst: []u8, value: u128) Error!usize {
    var pos: usize = 0;
    pos += try putScalar(dst[pos..], @as(u64, @truncate(value)));
    pos += try putScalar(dst[pos..], @as(u64, @truncate(value >> 64)));
    return pos;
}

/// Reads a `u128` written low half first.
pub inline fn getU128(src: []const u8) Error!u128 {
    if (src.len < 16) return error.TruncatedInput;
    const low = try getScalar(u64, src[0..8]);
    const high = try getScalar(u64, src[8..16]);
    return @as(u128, low) | (@as(u128, high) << 64);
}

const get_uvarint = getUvarint;
const put_uvarint = putUvarint;
const put_u128 = putU128;
const get_u128 = getU128;
const put_scalar = putScalar;
const get_scalar = getScalar;

/// Writes a base-128 varint into `buf` and returns its length.
///
/// This is the one varint implementation in the tree: the wire payloads, the
/// index-state codecs and the WAL record framing all come through it.
pub inline fn putUvarint(dst: []u8, value: u64) Error!usize {
    var rest = value;
    var i: usize = 0;
    while (rest >= 0x80) {
        if (i >= dst.len) return error.BufferTooSmall;
        dst[i] = @as(u8, @truncate(rest)) | 0x80;
        rest >>= 7;
        i += 1;
    }
    if (i >= dst.len) return error.BufferTooSmall;
    dst[i] = @truncate(rest);
    return i + 1;
}

/// Reads one base-128 varint and returns its value and encoded length.
///
/// A varint that runs off the end and one that overflows `u64` are both
/// `CorruptInput`: neither can be produced by `putUvarint`.
pub inline fn getUvarint(src: []const u8) Error!struct { value: u64, len: usize } {
    var value: u64 = 0;
    var shift: u32 = 0;
    var i: usize = 0;

    while (i < src.len) : (i += 1) {
        const byte = src[i];
        if (shift >= 64) return error.CorruptInput;

        const bits: u64 = byte & 0x7f;
        if (shift == 63 and bits > 1) return error.CorruptInput;
        value |= bits << @as(u6, @intCast(shift));

        if (byte & 0x80 == 0) {
            return .{ .value = value, .len = i + 1 };
        }
        shift += 7;
    }

    return error.CorruptInput;
}

/// The encoded length of `value` as a base-128 varint.
pub inline fn uvarintLen(value: u64) usize {
    var rest = value;
    var len: usize = 1;
    while (rest >= 0x80) : (rest >>= 7) len += 1;
    return len;
}

/// Writes a `uvarint` length and then the bytes. Returns the total written.
pub inline fn putBytes(dst: []u8, bytes: []const u8) Error!usize {
    const prefix = try putUvarint(dst, bytes.len);
    if (dst.len - prefix < bytes.len) return error.BufferTooSmall;
    @memcpy(dst[prefix..][0..bytes.len], bytes);
    return prefix + bytes.len;
}

/// Reads a length-prefixed byte slice. The returned slice borrows `src`.
pub inline fn getBytes(src: []const u8) Error!struct { bytes: []const u8, len: usize } {
    const prefix = try getUvarint(src);
    const start = prefix.len;
    const length: usize = std.math.cast(usize, prefix.value) orelse return error.CorruptInput;
    if (src.len - start < length) return error.TruncatedInput;
    return .{ .bytes = src[start..][0..length], .len = start + length };
}

const put_bytes = putBytes;
const get_bytes = getBytes;

/// A cursor over an output buffer. Every put advances `pos`; a failed put
/// leaves `pos` unchanged.
pub const Writer = struct {
    dst: []u8,
    pos: usize = 0,

    pub inline fn init(dst: []u8) Writer {
        return .{ .dst = dst };
    }

    /// The unwritten tail of the buffer.
    pub inline fn rest(self: *const Writer) []u8 {
        return self.dst[self.pos..];
    }

    pub inline fn putScalar(self: *Writer, value: anytype) Error!void {
        self.pos += try put_scalar(self.dst[self.pos..], value);
    }

    pub inline fn putU128(self: *Writer, value: u128) Error!void {
        self.pos += try put_u128(self.dst[self.pos..], value);
    }

    pub inline fn putUvarint(self: *Writer, value: u64) Error!void {
        self.pos += try put_uvarint(self.dst[self.pos..], value);
    }

    pub inline fn putBytes(self: *Writer, bytes: []const u8) Error!void {
        self.pos += try put_bytes(self.dst[self.pos..], bytes);
    }

    /// Appends raw bytes without a length prefix.
    pub inline fn put(self: *Writer, bytes: []const u8) Error!void {
        if (self.dst.len - self.pos < bytes.len) return error.BufferTooSmall;
        @memcpy(self.dst[self.pos..][0..bytes.len], bytes);
        self.pos += bytes.len;
    }
};

/// A cursor over an input buffer. Every get advances `pos`; a failed get
/// leaves `pos` unchanged.
pub const Reader = struct {
    src: []const u8,
    pos: usize = 0,

    pub inline fn init(src: []const u8) Reader {
        return .{ .src = src };
    }

    /// The unread tail of the input.
    pub inline fn rest(self: *const Reader) []const u8 {
        return self.src[self.pos..];
    }

    pub inline fn take(self: *Reader, count: usize) Error![]const u8 {
        if (self.pos > self.src.len or count > self.src.len - self.pos) {
            return error.TruncatedInput;
        }
        const data = self.src[self.pos..][0..count];
        self.pos += count;
        return data;
    }

    pub inline fn getScalar(self: *Reader, comptime T: type) Error!T {
        const raw = try self.take(@sizeOf(T));
        return get_scalar(T, raw);
    }

    pub inline fn getU128(self: *Reader) Error!u128 {
        const raw = try self.take(16);
        return get_u128(raw);
    }

    pub inline fn getUvarint(self: *Reader) Error!u64 {
        const decoded = try get_uvarint(self.src[self.pos..]);
        self.pos += decoded.len;
        return decoded.value;
    }

    pub inline fn getBytes(self: *Reader) Error![]const u8 {
        const decoded = try get_bytes(self.src[self.pos..]);
        self.pos += decoded.len;
        return decoded.bytes;
    }

    /// Fails with `TrailingBytes` unless every input byte was consumed.
    pub inline fn expectEnd(self: *const Reader) Error!void {
        if (self.pos != self.src.len) return error.TrailingBytes;
    }
};

test "uvarint roundtrips at the boundaries" {
    const cases = [_]u64{ 0, 1, 127, 128, 129, 16383, 16384, std.math.maxInt(u64) };

    for (cases) |value| {
        var buf: [10]u8 = undefined;
        const written = try putUvarint(&buf, value);
        try std.testing.expectEqual(uvarintLen(value), written);

        const decoded = try getUvarint(buf[0..written]);
        try std.testing.expectEqual(value, decoded.value);
        try std.testing.expectEqual(written, decoded.len);
    }
}

test "uvarint rejects a truncated encoding" {
    try std.testing.expectError(error.CorruptInput, getUvarint(&.{}));
    try std.testing.expectError(error.CorruptInput, getUvarint(&.{0x80}));
    try std.testing.expectError(error.CorruptInput, getUvarint(&.{ 0x80, 0x80 }));
    try std.testing.expectError(error.BufferTooSmall, putUvarint(&.{}, 1));
}

test "uvarint rejects an overlong encoding" {
    const overlong = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 };
    try std.testing.expectError(error.CorruptInput, getUvarint(&overlong));
}

test "scalar roundtrips for every width" {
    var buf: [8]u8 = undefined;

    const n8: u8 = 0xAB;
    try std.testing.expectEqual(@as(usize, 1), try putScalar(&buf, n8));
    try std.testing.expectEqual(n8, try getScalar(u8, buf[0..1]));

    const n16: u16 = 0xABCD;
    try std.testing.expectEqual(@as(usize, 2), try putScalar(&buf, n16));
    try std.testing.expectEqual(n16, try getScalar(u16, buf[0..2]));

    const n32: u32 = 0xABCD_EF01;
    try std.testing.expectEqual(@as(usize, 4), try putScalar(&buf, n32));
    try std.testing.expectEqual(n32, try getScalar(u32, buf[0..4]));

    const n64: u64 = 0xABCD_EF01_2345_6789;
    try std.testing.expectEqual(@as(usize, 8), try putScalar(&buf, n64));
    try std.testing.expectEqual(n64, try getScalar(u64, buf[0..8]));

    try std.testing.expectError(error.BufferTooSmall, putScalar(buf[0..1], n16));
    try std.testing.expectError(error.TruncatedInput, getScalar(u32, buf[0..3]));
}

test "u128 roundtrips low half first" {
    var buf: [16]u8 = undefined;
    const value: u128 = 0x0102_0304_0506_0708_1112_1314_1516_1718;

    try std.testing.expectEqual(@as(usize, 16), try putU128(&buf, value));
    try std.testing.expectEqual(@as(u64, 0x1112_1314_1516_1718), try getScalar(u64, buf[0..8]));
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), try getScalar(u64, buf[8..16]));
    try std.testing.expectEqual(value, try getU128(&buf));
}

test "bytes roundtrip and reject a truncated body" {
    var buf: [32]u8 = undefined;
    const value = "hello, varint";

    const written = try putBytes(&buf, value);
    try std.testing.expectEqual(value.len + 1, written);

    const decoded = try getBytes(buf[0..written]);
    try std.testing.expectEqualStrings(value, decoded.bytes);
    try std.testing.expectEqual(written, decoded.len);

    try std.testing.expectError(error.TruncatedInput, getBytes(buf[0 .. written - 1]));
    try std.testing.expectError(error.BufferTooSmall, putBytes(buf[0..4], value));
}

test "reader rejects trailing bytes" {
    var r = Reader.init(&.{ 0x01, 0x02 });
    try std.testing.expectEqual(@as(u8, 1), try r.getScalar(u8));
    try std.testing.expectError(error.TrailingBytes, r.expectEnd());

    var exact = Reader.init(&.{0x01});
    try std.testing.expectEqual(@as(u8, 1), try exact.getScalar(u8));
    try exact.expectEnd();
}

test "writer advances only on success" {
    var buf: [8]u8 = undefined;
    var w = Writer.init(&buf);

    try w.putUvarint(300);
    try std.testing.expectEqual(@as(usize, 2), w.pos);
    try std.testing.expectError(error.BufferTooSmall, w.putBytes("abcdef"));
    try std.testing.expectEqual(@as(usize, 2), w.pos);
    try w.putBytes("ab");

    var r = Reader.init(buf[0..w.pos]);
    try std.testing.expectEqual(@as(u64, 300), try r.getUvarint());
    try std.testing.expectEqualStrings("ab", try r.getBytes());
    try r.expectEnd();
}
