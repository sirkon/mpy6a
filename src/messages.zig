//! Shared vocabulary of the shard skeleton: the reserved `taskIdx` values that
//! threads use to talk to each other through io_uring, the payload types that
//! travel across thread boundaries, and the comptime proofs that none of the
//! reserved values can collide with the ones the `Slots` allocators hand out.
//!
//! Nothing here does any work. It only fixes the numbers and the types that
//! `front.zig`, `index.zig`, `elephant.zig`, `resources.zig` and `main.zig`
//! agree on, so the handshake and the shutdown choreography can be read as one
//! protocol.
//!
//! Every cross-thread message is a `MSG_RING` into the receiver's ring. The
//! `taskIdx` of the resulting CQE says what the message *is*; the `res` field
//! carries at most one small word of payload:
//!
//! | taskIdx                 | `res`                      | sent by            |
//! |-------------------------|----------------------------|--------------------|
//! | `InitializedIdx`        | sender's `ring_idx`        | every worker       |
//! | `StartWorkIdx`          | the listening socket fd    | the init thread    |
//! | `CrossTaskMessageIdx`   | `CrossTaskSlots` index     | anyone             |
//! | `ShutdownDemandIdx`     | `0` soft, `1` hard         | process -> workers |
//! | `ShutdownDoneIdx`       | sender's `ring_idx`        | every thread       |
//! | `ShutdownTickIdx`       | tick number                | the process timer  |
//! | `InitTimeoutIdx`        | n/a                        | the init deadline  |
//! | `SnapshotTickIdx`       | tick number                | the snapshot ticker|
//! | `WheelTickIdx`          | tick number                | the wheel ticker   |
//! | `ProcessStopRequestIdx` | n/a                        | elephant -> init   |
//!
//! Payloads that do not fit into the two words a `MSG_RING` CQE carries go
//! through a `CrossTaskSlots` slot and arrive as `CrossTaskMessageIdx`; the
//! receiver reads the slot and releases it. The startup launch and the
//! shutdown reports fit in `res`, so they travel without a slot.

const std = @import("std");
const zigring = @import("zigring");

/// taskIdx of the init-ring message reporting "this thread finished
/// initializing". `res` is the sender's `ring_idx`, the sender's slot in every
/// per-thread shared array.
pub const InitializedIdx: u64 = std.math.maxInt(u64) - 1;

/// taskIdx of the `START_WORK` broadcast the init thread sends into every
/// worker ring once all `InitializedIdx` reports are in. `res` is the listening
/// socket descriptor. The message is the single launch barrier of the process:
/// io_uring preserves the order inside one ring, so a worker that sees it has
/// already consumed every earlier message of its own ring.
pub const StartWorkIdx: u64 = std.math.maxInt(u64) - 4;

/// A CQE whose `res` is an index into `CrossTaskSlots`; the payload is read
/// from the slot. The value sits directly below `InitializedIdx`, out of reach
/// of every slot a `Slots` table hands out.
pub const CrossTaskMessageIdx: u64 = std.math.maxInt(u64) - 2;

/// Process -> worker ring: stop what you are doing and drain. `res` says which
/// kind of demand this is; the two values below are the whole vocabulary. A
/// repeated demand moves nothing: the drain is one-way.
pub const ShutdownDemandIdx: u64 = std.math.maxInt(u64) - 5;

/// `res` of a `ShutdownDemandIdx` that lets the receiver finish the sessions it
/// already has and report once the last one is gone.
pub const SoftShutdownMsgResult: u32 = 0;

/// `res` of a `ShutdownDemandIdx` that stops the receiver on its next pass,
/// whatever sessions it still holds.
pub const HardShutdownMsgResult: u32 = 1;

/// Worker -> init-ring: "I have drained and am about to exit". `res` is the
/// sender's `ring_idx`.
pub const ShutdownDoneIdx: u64 = std.math.maxInt(u64) - 6;

/// Init ring: the periodic tick that polices the startup and shutdown
/// deadlines. `res` is the tick number. The consumers are the process thread's
/// two waits, so no worker ring arms this timer.
pub const ShutdownTickIdx: u64 = std.math.maxInt(u64) - 8;

/// Init-ring: the startup handshake deadline expired.
pub const InitTimeoutIdx: u64 = std.math.maxInt(u64) - 9;

/// Index ring: the repeating snapshot ticker. The CQE is the `IORING_OP.TIMEOUT`
/// itself; `res` is the tick number.
pub const SnapshotTickIdx: u64 = std.math.maxInt(u64) - 7;

/// Index ring: the repeating compensation ticker, one timeout CQE every 500 ms.
/// `res` is the tick number. The period is fixed: the head's due time is the
/// only thing the tick decides, so it is not a config key.
pub const WheelTickIdx: u64 = std.math.maxInt(u64) - 10;

/// Elephant -> init ring: a runtime fatality demands a graceful process stop.
/// Payload-free: the request is the whole signal.
pub const ProcessStopRequestIdx: u64 = std.math.maxInt(u64) - 11;

/// Every reserved `taskIdx`, in one place so the comptime block below can
/// prove they are pairwise distinct and out of reach of `Slots`.
pub const reserved_task_indices = [_]u64{
    InitializedIdx,
    StartWorkIdx,
    CrossTaskMessageIdx,
    ShutdownDemandIdx,
    ShutdownDoneIdx,
    ShutdownTickIdx,
    InitTimeoutIdx,
    SnapshotTickIdx,
    WheelTickIdx,
    ProcessStopRequestIdx,
};

/// Upper bound on the number of slots any `Slots` table in this process can
/// hand out. `slots.zig` enforces the real per-ring capacity; this is the
/// value the reserved-range proof below is stated against.
pub const max_slot_capacity: u64 = 1 << 32;

comptime {
    // No two reserved indices may collide, and none of them may be the
    // fire-and-forget value the ring uses for untracked completions.
    for (reserved_task_indices, 0..) |a, i| {
        std.debug.assert(a != zigring.fireAndForgetTaskIdx);
        for (reserved_task_indices[i + 1 ..]) |b| {
            std.debug.assert(a != b);
        }
    }

    // All of them live in the top half of the u64 space ...
    for (reserved_task_indices) |idx| {
        std.debug.assert(idx >= (1 << 63));
    }

    // ... while every index a `Slots` table can hand out is far below, so a
    // real operation can never be mistaken for a reserved control message.
    std.debug.assert(max_slot_capacity < (1 << 63));
    std.debug.assert(max_slot_capacity - 1 < InitTimeoutIdx);
}

/// Upper bound on the `msg_result` of a control message. It is the old
/// payload-less wakeup base of the retired index inbox: nothing carries that
/// protocol any more, but the bound still keeps the control codes inside the
/// positive half of `res`, where an errno (a negative value) can never look
/// like one of them.
pub const control_msg_result_limit: u32 = 1 << 31;

/// `msg_result` base of the payload-less control messages that travel without
/// a `CrossTaskSlots` slot. Strictly below `control_msg_result_limit` and
/// strictly above zero.
pub const ControlMsgResultBase: u32 = 0x4000_0000;

/// `msg_result` of a `ShutdownTickIdx`. The other control messages carry their
/// payload in `res` (a `ring_idx`, a slot index, the socket fd) and their
/// `taskIdx` alone identifies them.
pub const ShutdownTickMsgResult: u32 = ControlMsgResultBase + 3;

comptime {
    // Control codes must stay below the payload-less limit and stay positive so
    // that a completion carrying one is never read as an errno.
    std.debug.assert(ShutdownTickMsgResult > 0);
    std.debug.assert(ShutdownTickMsgResult < control_msg_result_limit);

    // A demand's two kinds are the whole vocabulary of its `res`: distinct, and
    // both small enough to travel as the CQE's `msg_result`.
    std.debug.assert(SoftShutdownMsgResult != HardShutdownMsgResult);
    std.debug.assert(HardShutdownMsgResult < std.math.maxInt(i32));
}

/// Whether `task_idx` belongs to the reserved control range. Definitionally:
/// everything at or above `2^63` (docs/startup-en-reworked.md appendix).
pub inline fn isReserved(task_idx: u64) bool {
    return task_idx >= (1 << 63);
}

test "reserved indices stay distinct" {
    // The comptime block already proves this; the test keeps the property
    // visible from `zig build test` as well.
    for (reserved_task_indices, 0..) |a, i| {
        try std.testing.expect(a != zigring.fireAndForgetTaskIdx);
        for (reserved_task_indices[i + 1 ..]) |b| try std.testing.expect(a != b);
        try std.testing.expect(a >= (1 << 63));
    }
    try std.testing.expect(max_slot_capacity - 1 < InitTimeoutIdx);
}

test "the startup and shutdown indices are reserved" {
    try std.testing.expect(isReserved(InitializedIdx));
    try std.testing.expect(isReserved(StartWorkIdx));
    try std.testing.expect(isReserved(ShutdownDemandIdx));
    try std.testing.expect(isReserved(ShutdownDoneIdx));
    try std.testing.expect(isReserved(ShutdownTickIdx));
    try std.testing.expect(isReserved(SnapshotTickIdx));
    try std.testing.expect(isReserved(WheelTickIdx));
    try std.testing.expect(isReserved(ProcessStopRequestIdx));
    // A slotter index never reaches the reserved range.
    try std.testing.expect(!isReserved(0));
    try std.testing.expect(!isReserved(max_slot_capacity - 1));
}

test "the snapshot ticker stays out of the shared space" {
    // The control indices an index ring can see at once: the ticker's own
    // timeout, the slot-borne cross-task message and the process' shutdown
    // demand. The stop report leaves for the init ring, not for a front.
    try std.testing.expect(SnapshotTickIdx != CrossTaskMessageIdx);
    try std.testing.expect(SnapshotTickIdx != ShutdownDemandIdx);
    try std.testing.expect(CrossTaskMessageIdx != ShutdownDemandIdx);
    try std.testing.expect(CrossTaskMessageIdx != InitializedIdx);
    try std.testing.expect(CrossTaskMessageIdx != StartWorkIdx);
    try std.testing.expectEqual(std.math.maxInt(u64) - 2, CrossTaskMessageIdx);
    try std.testing.expect(ProcessStopRequestIdx != InitializedIdx);
    try std.testing.expect(ProcessStopRequestIdx != ShutdownTickIdx);
    try std.testing.expect(max_slot_capacity - 1 < ProcessStopRequestIdx);
}

test "the wheel ticker is its own reserved index" {
    try std.testing.expectEqual(std.math.maxInt(u64) - 10, WheelTickIdx);
    try std.testing.expect(WheelTickIdx != SnapshotTickIdx);
    try std.testing.expect(WheelTickIdx != InitTimeoutIdx);
    try std.testing.expect(WheelTickIdx != ProcessStopRequestIdx);
    try std.testing.expect(isReserved(WheelTickIdx));
}
