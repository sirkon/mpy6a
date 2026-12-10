//! Tests for `barrier.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const builtin = @import("builtin");

const file = @import("barrier.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "both arms of the seam compile" {
    var buf: [file.line]u8 align(file.line) = @splat(0);

    // The no-op arm is always available: it is what a disabled flag builds.
    file.noop(&buf, buf.len);
    file.nofence();

    // The real arm only exists on x86, where it also runs: the target's own CPU
    // report picks the instruction, so the call cannot fault.
    if (file.enabled) {
        file.writeback(&buf, buf.len);
        file.writeback(&buf, buf.len - 1);
        file.fence();
        file.clwb(&buf, buf.len);
        file.sfence();
    }
}

test "the writeback covers every line the range touches" {
    // Two lines plus one byte: the walk starts at the first line the range
    // touches and ends at the line holding its last byte, so a misaligned span
    // never leaves a written byte behind.
    var buf: [2 * file.line]u8 align(file.line) = @splat(0);
    const zeroed: [2 * file.line]u8 = @splat(0);

    file.clwb(&buf, buf.len);
    file.clwb(&buf, 0);
    file.clwb(buf[file.line - 1 ..].ptr, 2);
    file.sfence();

    try std.testing.expectEqualSlices(u8, &zeroed, &buf);
}
