//! Tests for `root.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");

const file = @import("root.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "basic add functionality" {
    try std.testing.expect(file.add(3, 7) == 10);
}

test "dependencies are reachable" {
    const allocator = std.testing.allocator;

    var pool: file.blog.BufferPool = undefined;
    try pool.init(allocator, 64, 16 * 1024);
    defer pool.deinit();

    var sink: file.blog.MemorySink = undefined;
    sink.init(allocator);
    defer sink.deinit();

    var logger: file.blog.Logger(file.blog.BufferPool, file.blog.MemorySink) = undefined;
    logger.init(&pool, &sink);
    defer logger.deinit();
    logger.info("shard ready", .{ .cores = 8 });
    try std.testing.expect(sink.bytes.items.len > 0);

    try std.testing.expect(file.ring.pageSize > 0);

    var sessions = file.SessionTable(u32).init(allocator);
    defer sessions.deinit();
    try sessions.put(0x0100_0000_0000_0001, 7);
    try std.testing.expectEqual(@as(?u32, 7), sessions.get(0x0100_0000_0000_0001));
}
