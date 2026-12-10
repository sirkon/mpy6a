//! Tests for `binary.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");

const file = @import("binary.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "uvarint roundtrips at the boundaries" {
    const cases = [_]u64{ 0, 1, 127, 128, 129, 16383, 16384, std.math.maxInt(u64) };

    for (cases) |value| {
        var buf: [10]u8 = undefined;
        const written = try file.putUvarint(&buf, value);
        try std.testing.expectEqual(file.uvarintLen(value), written);

        const decoded = try file.getUvarint(buf[0..written]);
        try std.testing.expectEqual(value, decoded.value);
        try std.testing.expectEqual(written, decoded.len);
    }
}

test "uvarint rejects a truncated encoding" {
    try std.testing.expectError(error.CorruptInput, file.getUvarint(&.{}));
    try std.testing.expectError(error.CorruptInput, file.getUvarint(&.{0x80}));
    try std.testing.expectError(error.CorruptInput, file.getUvarint(&.{ 0x80, 0x80 }));
    try std.testing.expectError(error.BufferTooSmall, file.putUvarint(&.{}, 1));
}

test "uvarint rejects an overlong encoding" {
    const overlong = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 };
    try std.testing.expectError(error.CorruptInput, file.getUvarint(&overlong));
}

test "scalar roundtrips for every width" {
    var buf: [8]u8 = undefined;

    const n8: u8 = 0xAB;
    try std.testing.expectEqual(@as(usize, 1), try file.putScalar(&buf, n8));
    try std.testing.expectEqual(n8, try file.getScalar(u8, buf[0..1]));

    const n16: u16 = 0xABCD;
    try std.testing.expectEqual(@as(usize, 2), try file.putScalar(&buf, n16));
    try std.testing.expectEqual(n16, try file.getScalar(u16, buf[0..2]));

    const n32: u32 = 0xABCD_EF01;
    try std.testing.expectEqual(@as(usize, 4), try file.putScalar(&buf, n32));
    try std.testing.expectEqual(n32, try file.getScalar(u32, buf[0..4]));

    const n64: u64 = 0xABCD_EF01_2345_6789;
    try std.testing.expectEqual(@as(usize, 8), try file.putScalar(&buf, n64));
    try std.testing.expectEqual(n64, try file.getScalar(u64, buf[0..8]));

    try std.testing.expectError(error.BufferTooSmall, file.putScalar(buf[0..1], n16));
    try std.testing.expectError(error.TruncatedInput, file.getScalar(u32, buf[0..3]));
}

test "u128 roundtrips low half first" {
    var buf: [16]u8 = undefined;
    const value: u128 = 0x0102_0304_0506_0708_1112_1314_1516_1718;

    try std.testing.expectEqual(@as(usize, 16), try file.putU128(&buf, value));
    try std.testing.expectEqual(@as(u64, 0x1112_1314_1516_1718), try file.getScalar(u64, buf[0..8]));
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), try file.getScalar(u64, buf[8..16]));
    try std.testing.expectEqual(value, try file.getU128(&buf));
}

test "bytes roundtrip and reject a truncated body" {
    var buf: [32]u8 = undefined;
    const value = "hello, varint";

    const written = try file.putBytes(&buf, value);
    try std.testing.expectEqual(value.len + 1, written);

    const decoded = try file.getBytes(buf[0..written]);
    try std.testing.expectEqualStrings(value, decoded.bytes);
    try std.testing.expectEqual(written, decoded.len);

    try std.testing.expectError(error.TruncatedInput, file.getBytes(buf[0 .. written - 1]));
    try std.testing.expectError(error.BufferTooSmall, file.putBytes(buf[0..4], value));
}

test "reader rejects trailing bytes" {
    var r = file.Reader.init(&.{ 0x01, 0x02 });
    try std.testing.expectEqual(@as(u8, 1), try r.getScalar(u8));
    try std.testing.expectError(error.TrailingBytes, r.expectEnd());

    var exact = file.Reader.init(&.{0x01});
    try std.testing.expectEqual(@as(u8, 1), try exact.getScalar(u8));
    try exact.expectEnd();
}

test "writer advances only on success" {
    var buf: [8]u8 = undefined;
    var w = file.Writer.init(&buf);

    try w.putUvarint(300);
    try std.testing.expectEqual(@as(usize, 2), w.pos);
    try std.testing.expectError(error.BufferTooSmall, w.putBytes("abcdef"));
    try std.testing.expectEqual(@as(usize, 2), w.pos);
    try w.putBytes("ab");

    var r = file.Reader.init(buf[0..w.pos]);
    try std.testing.expectEqual(@as(u64, 300), try r.getUvarint());
    try std.testing.expectEqualStrings("ab", try r.getBytes());
    try r.expectEnd();
}
