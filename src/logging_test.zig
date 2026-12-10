//! Tests for `logging.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const blog = @import("blog");
const zigring = @import("zigring");
const slots = @import("slots.zig");
const config = @import("config.zig");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");

const file = @import("logging.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "test logging" {
    var cfg: config.Config = .{ .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } } };
    var lt: resources.Controller = undefined;
    try lt.init(std.testing.allocator, &cfg);
    defer lt.deinit();
    var logger = try lt.getInitLogger();
    defer lt.releaseLogger(logger);

    logger.logger.warn("hello", .{ .reply = "world" });
}
