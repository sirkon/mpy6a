//! Tests for `messages.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const zigring = @import("zigring");

const file = @import("messages.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "reserved indices stay distinct" {
    // The comptime block already proves this; the test keeps the property
    // visible from `zig build test` as well.
    for (file.reserved_task_indices, 0..) |a, i| {
        try std.testing.expect(a != zigring.fireAndForgetTaskIdx);
        for (file.reserved_task_indices[i + 1 ..]) |b| try std.testing.expect(a != b);
        try std.testing.expect(a >= (1 << 63));
    }
    try std.testing.expect(file.max_slot_capacity - 1 < file.InitTimeoutIdx);
}

test "the startup and shutdown indices are reserved" {
    try std.testing.expect(file.isReserved(file.InitializedIdx));
    try std.testing.expect(file.isReserved(file.StartWorkIdx));
    try std.testing.expect(file.isReserved(file.ShutdownDemandIdx));
    try std.testing.expect(file.isReserved(file.ShutdownDoneIdx));
    try std.testing.expect(file.isReserved(file.ShutdownTickIdx));
    try std.testing.expect(file.isReserved(file.SnapshotTickIdx));
    try std.testing.expect(file.isReserved(file.WheelTickIdx));
    try std.testing.expect(file.isReserved(file.ProcessStopRequestIdx));
    // A slotter index never reaches the reserved range.
    try std.testing.expect(!file.isReserved(0));
    try std.testing.expect(!file.isReserved(file.max_slot_capacity - 1));
}

test "the snapshot ticker stays out of the shared space" {
    // The control indices an index ring can see at once: the ticker's own
    // timeout, the slot-borne cross-task message and the process' shutdown
    // demand. The stop report leaves for the init ring, not for a front.
    try std.testing.expect(file.SnapshotTickIdx != file.CrossTaskMessageIdx);
    try std.testing.expect(file.SnapshotTickIdx != file.ShutdownDemandIdx);
    try std.testing.expect(file.CrossTaskMessageIdx != file.ShutdownDemandIdx);
    try std.testing.expect(file.CrossTaskMessageIdx != file.InitializedIdx);
    try std.testing.expect(file.CrossTaskMessageIdx != file.StartWorkIdx);
    try std.testing.expectEqual(std.math.maxInt(u64) - 2, file.CrossTaskMessageIdx);
    try std.testing.expect(file.ProcessStopRequestIdx != file.InitializedIdx);
    try std.testing.expect(file.ProcessStopRequestIdx != file.ShutdownTickIdx);
    try std.testing.expect(file.max_slot_capacity - 1 < file.ProcessStopRequestIdx);
}

test "the wheel ticker is its own reserved index" {
    try std.testing.expectEqual(std.math.maxInt(u64) - 10, file.WheelTickIdx);
    try std.testing.expect(file.WheelTickIdx != file.SnapshotTickIdx);
    try std.testing.expect(file.WheelTickIdx != file.InitTimeoutIdx);
    try std.testing.expect(file.WheelTickIdx != file.ProcessStopRequestIdx);
    try std.testing.expect(file.isReserved(file.WheelTickIdx));
}

test "the in-flight ticker is its own reserved index" {
    try std.testing.expectEqual(std.math.maxInt(u64) - 12, file.InflightTickIdx);
    try std.testing.expect(file.isReserved(file.InflightTickIdx));
    try std.testing.expect(file.InflightTickIdx != file.WheelTickIdx);
    try std.testing.expect(file.InflightTickIdx != file.SnapshotTickIdx);
    try std.testing.expect(file.InflightTickIdx != file.ProcessStopRequestIdx);
}
