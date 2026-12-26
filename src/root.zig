//! By convention, root.zig is the root source file when making a package.
const std = @import("std");
const Io = std.Io;

/// Binary logger: record framing, buffer pool and the pretty/JSON viewers.
pub const blog = @import("blog");
/// io_uring ring factory, thread primitives and socket helpers.
pub const ring = @import("zigring");
/// Open-addressing hash map used for the session state tables.
pub const table = @import("verztable");

/// Session state table keyed by `host_id:index_id:epoch_id:index`, the layout
/// described in docs/architecture-en.md.
pub fn SessionTable(comptime V: type) type {
    return table.HashMap(u64, V);
}

/// This is a documentation comment to explain the `printAnotherMessage` function below.
///
/// Accepting an `Io.Writer` instance is a handy way to write reusable code.
pub fn printAnotherMessage(writer: *Io.Writer) Io.Writer.Error!void {
    try writer.print("Run `zig build test` to run the tests.\n", .{});
}

pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

comptime {
    if (@import("builtin").is_test) {
        @import("root_test.zig").run(@This());
    }
}
