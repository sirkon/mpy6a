//! Tests for `cluster_transport.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const binary = @import("binary.zig");
const reorder_buffer = @import("reorder_buffer.zig");
const res_handle = @import("resources_handle.zig");

const file = @import("cluster_transport.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const posix = std.posix;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "the verdict, op and link state numbers are the pinned ones" {
    try expectEqual(@as(u8, 0), @backingInt(file.Verdict.ok));
    try expectEqual(@as(u8, 1), @backingInt(file.Verdict.host_index_squatting));
    try expectEqual(@as(u8, 2), @backingInt(file.Verdict.internal_error));
    try expectEqual(@as(u8, 3), @backingInt(file.Verdict.version_mismatch));
    try expectEqual(@as(u8, 4), @backingInt(file.Verdict.unknown_index));
    try expectEqual(@as(u8, 5), @backingInt(file.Verdict.not_accepting));
    try expectEqual(@as(u8, 6), @backingInt(file.Verdict.peer_address_mismatch));
    try expectEqual(@as(u8, 7), @backingInt(file.Verdict.invalid_host));
    try expectEqual(@as(u8, 8), @backingInt(file.Verdict.ring_ops_mismatch));

    try expectEqual(@as(u8, 0x00), file.OP_PULSE);
    try expectEqual(@as(u8, 0x01), file.OP_PULSE_ACK);
    try expectEqual(@as(u8, 0x02), file.OP_EMERGENCY_STOP);
    try expectEqual(@as(u8, 0x03), file.OP_DECISION);

    try expectEqual(@as(u8, 0x10), file.OP_DELIVER_LOG);
    try expectEqual(@as(u8, 0x11), file.OP_DELIVER_LOG_RESPONSE);
    try expectEqual(@as(u8, 0x12), file.OP_DELIVER_LOG_COMMIT);
    try expectEqual(@as(u8, 0x13), file.OP_DELIVER_SNAPSHOT);
    try expectEqual(@as(u8, 0x14), file.OP_DELIVER_SNAPSHOT_RESPONSE);
    try expectEqual(@as(u8, 0x15), file.OP_DELIVER_SNAPSHOT_COMMIT);

    try expectEqual(@as(u8, 0x20), file.OP_CREATE);
    try expectEqual(@as(u8, 0x21), file.OP_APPEND);
    try expectEqual(@as(u8, 0x22), file.OP_OVERWRITE);
    try expectEqual(@as(u8, 0x23), file.OP_CLOSE);
    try expectEqual(@as(u8, 0x24), file.OP_REPEAT);
    try expectEqual(@as(u8, 0x25), file.OP_COMPENSATE);
    try expectEqual(@as(u8, 0x26), file.OP_ISOLATE);
    try expectEqual(@as(u8, 0x27), file.OP_CAPTURE);
    try expectEqual(@as(u8, 0x28), file.OP_CAPTURE_COMPENSATE);
    try expectEqual(@as(u8, 0x29), file.OP_NOP);
    try expectEqual(@as(u8, 0x2A), file.OP_CAPTURE_FINISH);
    try expectEqual(@as(u8, 0x2B), file.OP_BASE);
    try expectEqual(@as(u8, 0x2C), file.OP_DELAY);
    // 0x2D is deliberately unassigned: no consensus op code uses it.

    try expectEqual(@as(u8, 0), @backingInt(file.DecisionKind.confirmed));
    try expectEqual(@as(u8, 1), @backingInt(file.DecisionKind.rejected_update_yourself));
    try expectEqual(@as(u8, 2), @backingInt(file.DecisionKind.rejected_you_are_late));
    try expectEqual(@as(u8, 3), @backingInt(file.DecisionKind.data_integrity_violated));
    try expectEqual(@as(u8, 4), @backingInt(file.DecisionKind.rejected_already_isolated));

    try expectEqual(@as(usize, 23), file.frameMin(.control));
    try expectEqual(@as(usize, 23), file.frameMin(.transport));
    try expectEqual(@as(usize, 57), file.frameMin(.consensus));

    try expectEqual(@as(u8, 0), @backingInt(file.LinkState.none));
    try expectEqual(@as(u8, 1), @backingInt(file.LinkState.greeting));
    try expectEqual(@as(u8, 2), @backingInt(file.LinkState.parked));
    try expectEqual(@as(u8, 3), @backingInt(file.LinkState.up));
}

test "every op code maps to its wire class" {
    try expectEqual(@as(?file.FrameClass, .control), file.frameClass(file.OP_PULSE));
    try expectEqual(@as(?file.FrameClass, .control), file.frameClass(file.OP_PULSE_ACK));
    try expectEqual(@as(?file.FrameClass, .control), file.frameClass(file.OP_EMERGENCY_STOP));
    try expectEqual(@as(?file.FrameClass, .control), file.frameClass(file.OP_DECISION));

    try expectEqual(@as(?file.FrameClass, .transport), file.frameClass(file.OP_DELIVER_LOG));
    try expectEqual(@as(?file.FrameClass, .transport), file.frameClass(file.OP_DELIVER_LOG_RESPONSE));
    try expectEqual(@as(?file.FrameClass, .transport), file.frameClass(file.OP_DELIVER_LOG_COMMIT));
    try expectEqual(@as(?file.FrameClass, .transport), file.frameClass(file.OP_DELIVER_SNAPSHOT));
    try expectEqual(@as(?file.FrameClass, .transport), file.frameClass(file.OP_DELIVER_SNAPSHOT_RESPONSE));
    try expectEqual(@as(?file.FrameClass, .transport), file.frameClass(file.OP_DELIVER_SNAPSHOT_COMMIT));

    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_CREATE));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_APPEND));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_OVERWRITE));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_CLOSE));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_REPEAT));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_COMPENSATE));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_ISOLATE));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_CAPTURE));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_CAPTURE_COMPENSATE));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_NOP));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_CAPTURE_FINISH));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_BASE));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(file.OP_DELAY));

    // Reserved values inside a valid range still belong to that class.
    try expectEqual(@as(?file.FrameClass, .control), file.frameClass(0x04));
    try expectEqual(@as(?file.FrameClass, .control), file.frameClass(0x0F));
    try expectEqual(@as(?file.FrameClass, .transport), file.frameClass(0x16));
    try expectEqual(@as(?file.FrameClass, .transport), file.frameClass(0x1F));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(0x2D));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(0x2E));
    try expectEqual(@as(?file.FrameClass, .consensus), file.frameClass(0x7F));

    // `0x80..0xFF` has no class.
    try expectEqual(@as(?file.FrameClass, null), file.frameClass(0x80));
    try expectEqual(@as(?file.FrameClass, null), file.frameClass(0xFF));
}

test "greet and reply round-trip" {
    var digest: [file.DIGEST_LEN]u8 = undefined;
    for (&digest, 0..) |*byte, idx| byte.* = @truncate(idx);

    var greet_bytes: [file.GREET_LEN]u8 = undefined;
    const greet = file.Greet{
        .version = file.VERSION,
        .host_idx = 3,
        .index_idx = 0x1234,
        .ring_ops_exponent = 12,
        .compensators_digest = digest,
    };
    file.encodeGreet(greet, &greet_bytes);

    try expectEqual(@as(u8, 0x02), greet_bytes[0]);
    try expectEqual(@as(u8, 0x00), greet_bytes[1]);
    try expectEqual(@as(u8, 3), greet_bytes[2]);
    try expectEqual(@as(u8, 0x34), greet_bytes[3]);
    try expectEqual(@as(u8, 0x12), greet_bytes[4]);
    try expectEqual(@as(u8, 12), greet_bytes[5]);
    try expectEqualSlices(u8, &digest, greet_bytes[6..][0..file.DIGEST_LEN]);
    try expectEqual(greet, file.decodeGreet(&greet_bytes));

    var reply_bytes: [file.REPLY_LEN]u8 = undefined;
    const reply = file.Reply{
        .version = file.VERSION,
        .host_idx = 5,
        .index_idx = 2,
        .ring_ops_exponent = 12,
        .verdict = .peer_address_mismatch,
        .compensators_digest = digest,
    };
    file.encodeReply(reply, &reply_bytes);

    try expectEqual(@as(u8, 12), reply_bytes[5]);
    try expectEqual(@as(u8, 6), reply_bytes[6]);
    try expectEqual(@as(u8, 0), reply_bytes[7]);
    try expectEqualSlices(u8, &digest, reply_bytes[8..][0..file.DIGEST_LEN]);
    try expectEqual(reply, try file.decodeReply(&reply_bytes));
}

test "the handshake carries the registry digest at its documented width" {
    try expectEqual(@as(usize, 38), file.GREET_LEN);
    try expectEqual(@as(usize, 40), file.REPLY_LEN);
    try expectEqual(@as(u16, 2), file.VERSION);
}

test "a compensators_mismatch verdict survives the wire" {
    var reply_bytes: [file.REPLY_LEN]u8 = undefined;
    file.encodeReply(.{
        .version = file.VERSION,
        .host_idx = 1,
        .index_idx = 0,
        .ring_ops_exponent = 12,
        .verdict = .compensators_mismatch,
        .compensators_digest = @splat(0),
    }, &reply_bytes);

    const reply = try file.decodeReply(&reply_bytes);
    try expectEqual(file.Verdict.compensators_mismatch, reply.verdict);
}

test "greet roundtrips the ring exponent" {
    var bytes: [file.GREET_LEN]u8 = undefined;

    for ([_]u8{ 4, 12, 14 }) |exponent| {
        const greet = file.Greet{
            .version = file.VERSION,
            .host_idx = 1,
            .index_idx = 0,
            .ring_ops_exponent = exponent,
            .compensators_digest = @splat(0),
        };
        file.encodeGreet(greet, &bytes);
        try expectEqual(exponent, bytes[5]);
        try expectEqual(exponent, file.decodeGreet(&bytes).ring_ops_exponent);
    }
}

test "a front-side reject carries the 0xFFFF index sentinel" {
    var reply_bytes: [file.REPLY_LEN]u8 = undefined;
    file.encodeReply(.{
        .version = file.VERSION,
        .host_idx = 0,
        .index_idx = 0xFFFF,
        .ring_ops_exponent = 12,
        .verdict = .version_mismatch,
        .compensators_digest = @splat(0),
    }, &reply_bytes);

    const reply = try file.decodeReply(&reply_bytes);
    try expectEqual(@as(u16, 0xFFFF), reply.index_idx);
    try expectEqual(file.Verdict.version_mismatch, reply.verdict);
    try expectEqual(@as(file.Verdict, @fromBackingInt(@as(u8, 3))), reply.verdict);
}

test "an unknown verdict code is a decode error" {
    var reply_bytes: [file.REPLY_LEN]u8 = undefined;
    @memset(&reply_bytes, 0);
    reply_bytes[6] = 10;
    reply_bytes[7] = 0;

    try std.testing.expectError(error.UnknownVerdict, file.decodeReply(&reply_bytes));
}

test "the length check accepts exactly the wire bounds" {
    try expect(!file.frameLenValid(22));
    try expect(file.frameLenValid(23));
    try expect(file.frameLenValid(24));
    try expect(file.frameLenValid(4096));
    try expect(!file.frameLenValid(4097));

    // The broad bound is class-blind; the companion applies the op's own
    // minimum (§2.3).
    try expect(file.frameLenValidFor(file.OP_PULSE, 23));
    try expect(!file.frameLenValidFor(file.OP_PULSE, 22));
    try expect(file.frameLenValidFor(file.OP_DELIVER_LOG, 23));
    try expect(!file.frameLenValidFor(file.OP_NOP, 56));
    try expect(file.frameLenValidFor(file.OP_NOP, 57));
    try expect(file.frameLenValidFor(file.OP_NOP, 4096));
    try expect(!file.frameLenValidFor(file.OP_NOP, 4097));
    try expect(!file.frameLenValidFor(file.OP_BASE, 56));
    try expect(file.frameLenValidFor(file.OP_BASE, 57));
    try expect(!file.frameLenValidFor(0x80, 57));
}

test "a consensus layout is state fields, payload, then the envelope" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    const payload = [_]u8{ 0xAA, 0xBB, 0xCC };
    const state: u128 = 0x0102_0304_0506_0708_1112_1314_1516_1718;
    const prev_state: u128 = 0x2122_2324_2526_2728_3132_3334_3536_3738;

    const len = try file.encodeFrame(&dst, .{
        .seq_id = 0x1234,
        .vector_clock_frame = .{ .host_idx = 7, .state = state },
        .op_code = file.OP_CREATE,
        .op_payload = &payload,
        .state_id = state,
        .prev_state_id = prev_state,
        .commit_envelope = .{
            .start_state_idx = prev_state,
            .no_of_decisions = 5,
            .decisions = &.{0x05},
        },
    });

    try expectEqual(@as(usize, 77), len);

    // Prefix.
    try expectEqual(@as(u8, 0x34), dst[0]);
    try expectEqual(@as(u8, 0x12), dst[1]);
    try expectEqual(@as(u16, 77), std.mem.readInt(u16, dst[2..4], .little));

    // Vector clock: host byte, then the low and the high half, both little
    // endian.
    try expectEqual(@as(u8, 7), dst[4]);
    try expectEqual(@as(u64, 0x1112_1314_1516_1718), std.mem.readInt(u64, dst[5..13], .little));
    try expectEqual(@as(u64, 0x0102_0304_0506_0708), std.mem.readInt(u64, dst[13..21], .little));

    // Op code, then the two state fields, low half first.
    try expectEqual(@as(u8, file.OP_CREATE), dst[21]);
    try expectEqual(@as(u64, 0x1112_1314_1516_1718), std.mem.readInt(u64, dst[22..30], .little));
    try expectEqual(@as(u64, 0x0102_0304_0506_0708), std.mem.readInt(u64, dst[30..38], .little));
    try expectEqual(@as(u64, 0x3132_3334_3536_3738), std.mem.readInt(u64, dst[38..46], .little));
    try expectEqual(@as(u64, 0x2122_2324_2526_2728), std.mem.readInt(u64, dst[46..54], .little));

    // Payload behind its own uvarint length at 54.
    try expectEqual(@as(u8, 3), dst[54]);
    try expectEqualSlices(u8, &payload, dst[55..58]);

    // Envelope: the two-byte count, the start state as two halves, then the
    // raw bitmap.
    try expectEqual(@as(u16, 5), std.mem.readInt(u16, dst[58..60], .little));
    try expectEqual(@as(u64, 0x3132_3334_3536_3738), std.mem.readInt(u64, dst[60..68], .little));
    try expectEqual(@as(u64, 0x2122_2324_2526_2728), std.mem.readInt(u64, dst[68..76], .little));
    try expectEqual(@as(u8, 0x05), dst[76]);
}

test "a control frame is the broad minimum and ends after its payload" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_PULSE,
        .op_payload = &.{},
    });

    try expectEqual(file.FRAME_MIN, len);
    try expectEqual(@as(u16, file.FRAME_MIN), std.mem.readInt(u16, dst[2..4], .little));
    try expectEqual(@as(u8, file.OP_PULSE), dst[21]);
    try expectEqual(@as(u8, 0x00), dst[22]);
}

test "a consensus bitmap is a raw copy at the envelope tail" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
        .commit_envelope = .{
            .no_of_decisions = 9,
            .decisions = &.{ 0x02, 0x00 },
        },
    });

    // 54 state fields + 1 empty payload + 2 count + 16 start + 2 bits.
    try expectEqual(@as(usize, 75), len);
    try expectEqual(@as(u8, 0x00), dst[54]);
    try expectEqual(@as(u16, 9), std.mem.readInt(u16, dst[55..57], .little));
    try expectEqual(@as(u64, 0), std.mem.readInt(u64, dst[57..65], .little));
    try expectEqual(@as(u64, 0), std.mem.readInt(u64, dst[65..73], .little));
    try expectEqual(@as(u8, 0x02), dst[73]);
    try expectEqual(@as(u8, 0x00), dst[74]);
}

test "every encode back-patches its own validated length" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    var payload: [1000]u8 = undefined;
    @memset(&payload, 0x5A);

    for ([_]usize{ 0, 1, 127, 128, 1000 }) |payload_len| {
        const len = try file.encodeFrame(&dst, .{
            .seq_id = 9,
            .vector_clock_frame = .{ .host_idx = 4, .state = 0xDEAD_BEEF },
            .op_code = file.OP_PULSE,
            .op_payload = payload[0..payload_len],
        });

        try expect(file.frameLenValid(len));
        try expect(file.frameLenValidFor(file.OP_PULSE, len));
        try expectEqual(@as(u16, @intCast(len)), std.mem.readInt(u16, dst[2..4], .little));
        try expectEqual(@as(u16, 9), std.mem.readInt(u16, dst[0..2], .little));
    }

    const envelope_shapes = [_]struct { len: usize, count: u16 }{
        .{ .len = 0, .count = 0 },
        .{ .len = 1, .count = 5 },
        .{ .len = 2, .count = 12 },
    };

    for ([_]usize{ 0, 1, 127, 128, 1000 }) |payload_len| {
        for (envelope_shapes) |shape| {
            var decisions: [2]u8 = undefined;
            @memset(&decisions, 0x01);

            const len = try file.encodeFrame(&dst, .{
                .seq_id = 9,
                .vector_clock_frame = .{ .host_idx = 4, .state = 0xDEAD_BEEF },
                .op_code = file.OP_NOP,
                .op_payload = payload[0..payload_len],
                .state_id = 0xDEAD_BEEF,
                .prev_state_id = 1,
                .commit_envelope = .{
                    .no_of_decisions = shape.count,
                    .decisions = decisions[0..shape.len],
                },
            });

            try expect(file.frameLenValid(len));
            try expect(file.frameLenValidFor(file.OP_NOP, len));
            try expectEqual(@as(u16, @intCast(len)), std.mem.readInt(u16, dst[2..4], .little));
            try expectEqual(@as(u16, 9), std.mem.readInt(u16, dst[0..2], .little));
        }
    }
}

test "the frame cap is exact and one byte over is refused" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    var payload: [file.FRAME_CAP]u8 = undefined;
    @memset(&payload, 0);

    // Control: 22 prefix + 2 length + 4072 = 4096.
    const full = try file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_PULSE,
        .op_payload = payload[0..4072],
    });
    try expectEqual(@as(usize, file.FRAME_CAP), full);

    try std.testing.expectError(error.FrameTooLarge, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_PULSE,
        .op_payload = payload[0..4073],
    }));

    // Consensus: 54 prefix + 2 length + 4038 + 2 empty envelope = 4096.
    const consensus_full = try file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = payload[0..4038],
        .state_id = 1,
        .prev_state_id = 0,
    });
    try expectEqual(@as(usize, file.FRAME_CAP), consensus_full);

    try std.testing.expectError(error.FrameTooLarge, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = payload[0..4039],
        .state_id = 1,
        .prev_state_id = 0,
    }));
}

test "base payload roundtrips for F = 1, 3, 7" {
    var bytes: [7 * 16]u8 = undefined;
    const seed: u128 = 0x0102_0304_0506_0708_1112_1314_1516_1718;

    for ([_]usize{ 1, 3, 7 }) |f| {
        var frontier: [7]u128 = undefined;
        for (frontier[0..f], 0..) |*component, i| {
            component.* = seed *% @as(u128, i + 1);
        }

        const len = try file.encodeBase(&bytes, .{ .frontier = frontier[0..f] });
        try expectEqual(f * 16, len);

        var decoded: [7]u128 = undefined;
        const count = try file.decodeBase(bytes[0..len], &decoded);
        try expectEqual(f, count);
        try expectEqualSlices(u128, frontier[0..f], decoded[0..f]);
    }
}

test "base payload rejects a width mismatch" {
    const frontier = [_]u128{ 1, 2, 3, 4 };
    var bytes: [4 * 16]u8 = undefined;
    const len = try file.encodeBase(&bytes, .{ .frontier = &frontier });
    try expectEqual(@as(usize, 64), len);

    // A destination narrower than the payload cannot hold it.
    var narrow: [3]u128 = undefined;
    try std.testing.expectError(error.BaseWidthMismatch, file.decodeBase(bytes[0..len], &narrow));

    // A destination wider than the payload fails the caller's width check.
    var wide: [7]u128 = undefined;
    try std.testing.expectError(error.BaseWidthMismatch, file.decodeBaseChecked(bytes[0..len], &wide, 7));
    try file.decodeBaseChecked(bytes[0..len], &wide, 4);

    // A payload that is not a whole number of components is malformed.
    try std.testing.expectError(error.TruncatedPayload, file.decodeBase(bytes[0 .. len - 1], &wide));
}

test "an empty envelope encodes as a lone zero" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
    });

    try expectEqual(file.FRAME_MIN_CONSENSUS, len);
    // The zero counter ends the frame's envelope: no start state, no bitmap.
    try expectEqual(@as(u16, 0), std.mem.readInt(u16, dst[55..57], .little));

    const view = try file.decodeFrame(dst[0..len]);
    try expect(view.envelope == null);
}

test "an envelope rejects a bitmap of the wrong length" {
    var dst: [file.FRAME_CAP]u8 = undefined;

    // One byte cannot hold nine decisions.
    try std.testing.expectError(error.InvalidEnvelope, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
        .commit_envelope = .{ .no_of_decisions = 9, .decisions = &.{0xFF} },
    }));

    // A zero counter means no envelope, so it carries no bitmap.
    try std.testing.expectError(error.InvalidEnvelope, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
        .commit_envelope = .{ .no_of_decisions = 0, .decisions = &.{0xFF} },
    }));

    // A full byte covers at most eight decisions, not two bytes.
    try std.testing.expectError(error.InvalidEnvelope, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
        .commit_envelope = .{ .no_of_decisions = 8, .decisions = &.{ 0xFF, 0xFF } },
    }));
}

test "an envelope ignores the unused tail bits" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
        .commit_envelope = .{
            .start_state_idx = 1,
            .no_of_decisions = 3,
            .decisions = &.{0xFF},
        },
    });

    // The encoder zeroes bits 3..7 of the only bitmap byte.
    try expectEqual(@as(u8, 0x07), dst[len - 1]);

    // A peer that leaves the unused high bits set is still understood.
    dst[len - 1] = 0xFF;
    const view = try file.decodeFrame(dst[0..len]);
    const envelope = view.envelope.?;
    try expectEqual(@as(u16, 3), envelope.no_of_decisions);
    try expectEqual(@as(u128, 1), envelope.start_state_idx);
    try expectEqualSlices(u8, &.{0xFF}, envelope.decisions);
    try expectEqual(@as(u8, 0x07), envelope.decisions[0] & ((@as(u8, 1) << 3) - 1));
}

test "decodeFrame splits a consensus frame without allocating" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    const payload = [_]u8{ 0xAA, 0xBB, 0xCC };
    const state: u128 = 0x0102_0304_0506_0708_1112_1314_1516_1718;
    const prev: u128 = 0x2122_2324_2526_2728_3132_3334_3536_3738;

    const len = try file.encodeFrame(&dst, .{
        .seq_id = 0x1234,
        .vector_clock_frame = .{ .host_idx = 7, .state = state },
        .op_code = file.OP_BASE,
        .op_payload = &payload,
        .state_id = state,
        .prev_state_id = prev,
        .commit_envelope = .{
            .start_state_idx = prev,
            .no_of_decisions = 9,
            .decisions = &.{ 0x05, 0x01 },
        },
    });

    const view = try file.decodeFrame(dst[0..len]);
    try expectEqual(file.OP_BASE, view.op_code);
    try expectEqual(state, view.state_id);
    try expectEqual(prev, view.prev_state_id);
    try expectEqualSlices(u8, &payload, view.payload);

    const envelope = view.envelope.?;
    try expectEqual(@as(u16, 9), envelope.no_of_decisions);
    try expectEqual(prev, envelope.start_state_idx);
    try expectEqualSlices(u8, &.{ 0x05, 0x01 }, envelope.decisions);

    // A control frame has no state fields and no envelope.
    const control_len = try file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_PULSE,
        .op_payload = &.{0x42},
    });
    const control = try file.decodeFrame(dst[0..control_len]);
    try expectEqual(file.OP_PULSE, control.op_code);
    try expectEqual(@as(u128, 0), control.state_id);
    try expectEqual(@as(u128, 0), control.prev_state_id);
    try expectEqualSlices(u8, &.{0x42}, control.payload);
    try expect(control.envelope == null);
}

test "decodeFrame rejects a truncated envelope" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
        .commit_envelope = .{
            .start_state_idx = 1,
            .no_of_decisions = 9,
            .decisions = &.{ 0x01, 0x02 },
        },
    });

    // Drop the last bitmap byte, keeping the header length consistent so the
    // parser actually reaches the envelope and runs out inside it.
    const short = len - 1;
    _ = try binary.putScalar(dst[2..4], @as(u16, @intCast(short)));
    try std.testing.expectError(error.TruncatedFrame, file.decodeFrame(dst[0..short]));

    // Drop the start state too.
    const shorter = len - 17;
    _ = try binary.putScalar(dst[2..4], @as(u16, @intCast(shorter)));
    try std.testing.expectError(error.TruncatedFrame, file.decodeFrame(dst[0..shorter]));

    // A zero counter must end the frame; a trailing byte is malformed.
    const empty_len = try file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
    });
    dst[empty_len] = 0;
    _ = try binary.putScalar(dst[2..4], @as(u16, @intCast(empty_len + 1)));
    try std.testing.expectError(error.TrailingBytes, file.decodeFrame(dst[0 .. empty_len + 1]));
}

test "a large F returns FrameTooLarge" {
    var frontier: [400]u128 = undefined;
    for (&frontier, 0..) |*component, i| component.* = i;

    var payload: [400 * 16]u8 = undefined;
    const payload_len = try file.encodeBase(&payload, .{ .frontier = &frontier });
    try expectEqual(frontier.len * 16, payload_len);

    var dst: [file.FRAME_CAP]u8 = undefined;
    try std.testing.expectError(error.FrameTooLarge, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_BASE,
        .op_payload = payload[0..payload_len],
        .state_id = 1,
        .prev_state_id = 0,
    }));
}

test "the widest envelope at n = 14 roundtrips" {
    var decisions: [2048]u8 = @splat(0);
    decisions[0] = 0x01;
    decisions[2047] = 0xFF;

    var dst: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
        .commit_envelope = .{
            .start_state_idx = 5,
            .no_of_decisions = 16383,
            .decisions = &decisions,
        },
    });

    try expectEqual(@as(usize, 2121), len);

    const view = try file.decodeFrame(dst[0..len]);
    const envelope = view.envelope.?;
    try expectEqual(@as(u16, 16383), envelope.no_of_decisions);
    try expectEqualSlices(u8, decisions[0..2047], envelope.decisions[0..2047]);
    // 16383 = 2047 * 8 + 7, so bits 7 of the last byte are unused and zeroed.
    try expectEqual(@as(u8, 0x7F), envelope.decisions[2047]);
}

test "the frame budget matches the documented windows" {
    try expectEqual(@as(usize, 3510), file.maxPayload(12));
    try expectEqual(@as(usize, 2998), file.maxPayload(13));
    try expectEqual(@as(usize, 1974), file.maxPayload(14));
    try expectEqual(@as(usize, 0), file.maxPayload(15));
}

test "a transport chunk carries at most 4063 data bytes" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    var payload: [file.FRAME_CAP]u8 = undefined;
    var data: [file.CHUNK_DATA_MAX + 1]u8 = undefined;
    @memset(&data, 0x5a);

    // 22 prefix + 2 payload length + 1 host_id + 4 seq_id + 1 tag
    // + 2 data length + 4063 data + 1 final = 4096.
    const full_value = file.DeliverLogResponsePayload{
        .host_id = 3,
        .seq_id = 1,
        .data = .{ .log_data = .{ .data = data[0..file.CHUNK_DATA_MAX], .final = true } },
    };
    const payload_len = try file.encodeDeliverLogResponse(&payload, full_value);
    try expectEqual(@as(usize, 4072), payload_len);

    const full = try file.encodeFrame(&dst, .{
        .seq_id = 0x1234,
        .vector_clock_frame = .{ .host_idx = 3, .state = 1 },
        .op_code = file.OP_DELIVER_LOG_RESPONSE,
        .op_payload = payload[0..payload_len],
    });
    try expectEqual(@as(usize, file.FRAME_CAP), full);

    // One more data byte makes the same frame 4097, which the cap refuses.
    const over_value = file.DeliverLogResponsePayload{
        .host_id = 3,
        .seq_id = 2,
        .data = .{ .log_data = .{ .data = data[0 .. file.CHUNK_DATA_MAX + 1], .final = true } },
    };
    const over_len = try file.encodeDeliverLogResponse(&payload, over_value);
    try expectEqual(@as(usize, 4073), over_len);

    try std.testing.expectError(error.FrameTooLarge, file.encodeFrame(&dst, .{
        .seq_id = 0x1234,
        .vector_clock_frame = .{ .host_idx = 3, .state = 1 },
        .op_code = file.OP_DELIVER_LOG_RESPONSE,
        .op_payload = payload[0..over_len],
    }));

    // The snapshot response shares the overhead, so a `Snapshot` arm at the
    // bound is exactly 4096 as well.
    const snapshot_value = file.DeliverSnapshotResponsePayload{
        .host_id = 3,
        .seq_id = 3,
        .data = .{ .snapshot = .{ .data = data[0..file.CHUNK_DATA_MAX], .final = false } },
    };
    const snapshot_len = try file.encodeDeliverSnapshotResponse(&payload, snapshot_value);
    try expectEqual(@as(usize, 4072), snapshot_len);

    const snapshot_full = try file.encodeFrame(&dst, .{
        .seq_id = 0x1234,
        .vector_clock_frame = .{ .host_idx = 3, .state = 1 },
        .op_code = file.OP_DELIVER_SNAPSHOT_RESPONSE,
        .op_payload = payload[0..snapshot_len],
    });
    try expectEqual(@as(usize, file.FRAME_CAP), snapshot_full);
}

test "a frame's optional fields must agree with its class" {
    var dst: [file.FRAME_CAP]u8 = undefined;

    // A consensus frame needs both state fields.
    try std.testing.expectError(error.FrameClassMismatch, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
    }));
    try std.testing.expectError(error.FrameClassMismatch, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_NOP,
        .op_payload = &.{},
        .state_id = 1,
    }));

    // A control frame carries neither state field.
    try std.testing.expectError(error.FrameClassMismatch, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_PULSE,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
    }));

    // Neither a control nor a transport frame carries an envelope, even an
    // empty one.
    try std.testing.expectError(error.FrameClassMismatch, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_PULSE,
        .op_payload = &.{},
        .commit_envelope = .{},
    }));
    try std.testing.expectError(error.FrameClassMismatch, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = file.OP_DELIVER_LOG,
        .op_payload = &.{},
        .commit_envelope = .{},
    }));

    // An op outside every class has no layout to encode.
    try std.testing.expectError(error.InvalidOpCode, file.encodeFrame(&dst, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = 0x80,
        .op_payload = &.{},
    }));
}

test "the conformance vectors match byte for byte" {
    var dst: [file.FRAME_CAP]u8 = undefined;
    var payload: [64]u8 = undefined;

    const pulse_vector = [_]u8{
        0x34, 0x12, 0x17, 0x00, 0x03, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    };
    const pulse_len = try file.encodeFrame(&dst, .{
        .seq_id = 0x1234,
        .vector_clock_frame = .{ .host_idx = 3, .state = 1 },
        .op_code = file.OP_PULSE,
        .op_payload = &.{},
    });
    try expectEqual(@as(usize, 23), pulse_len);
    try expectEqualSlices(u8, &pulse_vector, dst[0..pulse_len]);

    const decision_vector = [_]u8{
        0x34, 0x12, 0x28, 0x00, 0x03, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x11, 0x01,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    const decision_payload = try file.encodeDecision(&payload, .{
        .state_id = 1,
        .decision = .confirmed,
    });
    const decision_len = try file.encodeFrame(&dst, .{
        .seq_id = 0x1234,
        .vector_clock_frame = .{ .host_idx = 3, .state = 1 },
        .op_code = file.OP_DECISION,
        .op_payload = payload[0..decision_payload],
    });
    try expectEqual(@as(usize, 40), decision_len);
    try expectEqualSlices(u8, &decision_vector, dst[0..decision_len]);

    const stop_vector = [_]u8{
        0x34, 0x12, 0x18, 0x00, 0x03, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x01, 0x01,
    };
    const stop_payload = try file.encodeEmergencyStop(&payload, .{ .level = 1 });
    const stop_len = try file.encodeFrame(&dst, .{
        .seq_id = 0x1234,
        .vector_clock_frame = .{ .host_idx = 3, .state = 1 },
        .op_code = file.OP_EMERGENCY_STOP,
        .op_payload = payload[0..stop_payload],
    });
    try expectEqual(@as(usize, 24), stop_len);
    try expectEqualSlices(u8, &stop_vector, dst[0..stop_len]);
}

test "the lift picks the unique absolute in the 16-bit window" {
    try expectEqual(@as(?u64, 0), file.lift(0, 0, 16));
    try expectEqual(@as(?u64, 1), file.lift(0, 1, 16));
    try expectEqual(@as(?u64, 2), file.lift(1, 2, 16));
    try expectEqual(@as(?u64, 0x1_0001), file.lift(3, 1, 16));
    try expectEqual(@as(?u64, 0x1_0000), file.lift(0xFFFF, 0, 16));
    try expectEqual(@as(?u64, 0x1_0000), file.lift(0x1_0000, 0, 16));
    try expectEqual(@as(?u64, 0x1_0005), file.lift(0x1_0002, 5, 16));

    try expectEqual(@as(?u64, null), file.lift(0, 0, 0));
    try expectEqual(@as(?u64, null), file.lift(0, 0, 3));
}

test "frames fed out of order through the reorder buffer deliver in sequence" {
    var ordbuf: reorder_buffer.ReorderBuffer = undefined;
    try ordbuf.init(std.testing.allocator, 16, file.FRAME_CAP);
    defer ordbuf.deinit();

    var encoded: [3][file.FRAME_CAP]u8 = undefined;
    var lens: [3]usize = undefined;
    for (0..3) |i| {
        const payload = [2]u8{ 'f', @intCast('0' + i) };
        lens[i] = try file.encodeFrame(&encoded[i], .{
            .seq_id = @intCast(i),
            .vector_clock_frame = .{ .host_idx = 1, .state = i },
            .op_code = file.OP_PULSE,
            .op_payload = &payload,
        });
    }

    // Frame 2 lands before frame 1; the buffer must hold it until the hole
    // closes.
    for ([_]u16{ 0, 2, 1 }) |seq_id| {
        const abs = file.lift(ordbuf.wave, seq_id, 16).?;
        const slot = try ordbuf.reserve(abs);
        @memcpy(slot[0..lens[seq_id]], encoded[seq_id][0..lens[seq_id]]);
        ordbuf.commit(abs, lens[seq_id]);
    }

    for (0..3) |i| {
        const head = ordbuf.popHeadCond(i) orelse std.debug.panic("missing frame {}", .{i});
        try expectEqual(lens[i], head.len);
        try std.testing.expectEqualSlices(u8, encoded[i][0..lens[i]], head);
    }
    try expect(ordbuf.popHeadCond(3) == null);
}

test "a link entry owns its reorder window and its bounded send ring" {
    var entry: file.LinkEntry = undefined;
    try file.LinkEntry.init(&entry, std.testing.allocator, 1, 3, 16, 4);
    defer entry.deinit();

    try expectEqual(@as(u8, 1), entry.host_idx);
    try expectEqual(@as(u16, 3), entry.index_idx);
    try expectEqual(file.LinkState.none, entry.state);
    try expectEqual(@as(u32, 0), entry.epoch);
    try expect(!entry.fd.isHeld());
    try expectEqual(file.VERSION, entry.version);

    // The window is `cluster.reorder_window` slots, `2 * window` backing slots
    // of one frame each; nothing is allocated before the link exists.
    try expectEqual(@as(u64, 16), entry.reorder.size);
    try expectEqual(@as(usize, file.FRAME_CAP), entry.reorder.item_size);
    try expectEqual(@as(u16, 4), entry.inflight);
    try expectEqual(@as(usize, file.FRAME_CAP), entry.sendBuffer(3).len);
    try expectEqual(@as(usize, 4 * file.FRAME_CAP), entry.send_buffers.len);
    try expectEqual(@as(usize, 1), entry.send_busy.len);

    // Every buffer starts free; the busy bits are per buffer, not per ring.
    try expectEqual(@as(?u16, 0), entry.freeSendBuffer());
    entry.setSendBusy(0, true);
    entry.setSendBusy(3, true);
    try expect(entry.sendBusy(0));
    try expect(!entry.sendBusy(1));
    try expect(entry.sendBusy(3));
    try expectEqual(@as(?u16, 1), entry.freeSendBuffer());

    for (0..4) |seq| entry.setSendBusy(@intCast(seq), true);
    try expectEqual(@as(?u16, null), entry.freeSendBuffer());
    for (0..4) |seq| entry.setSendBusy(@intCast(seq), false);
    try expectEqual(@as(?u16, 0), entry.freeSendBuffer());
}

test "a connection reset clears the counters, the reservation and the task map" {
    var entry: file.LinkEntry = undefined;
    try file.LinkEntry.init(&entry, std.testing.allocator, 1, 3, 16, 4);
    defer entry.deinit();

    entry.state = .up;
    entry.fd = res_handle.adopt(7);
    entry.seq_abs = 9;
    entry.pushed_absolute = 5;
    entry.delivered = 2;
    entry.acked = true;
    entry.vc_cursor = 1;
    entry.filled_hdr = 3;
    entry.frame_filled = 4;
    entry.open_reservation = 5;
    entry.frame_slot = try entry.reorder.reserve(5);
    entry.recv_task = 11;
    entry.greeting_task = 12;
    entry.setSendBusy(0, true);
    entry.send_task[0] = 13;

    try expectEqual(@as(?u16, 0), entry.findSendTask(13));
    try expectEqual(@as(?u16, null), entry.findSendTask(14));

    const epoch = entry.epoch;
    entry.resetConnection();

    try expectEqual(epoch +% 1, entry.epoch);
    try expectEqual(@as(u64, 0), entry.seq_abs);
    try expectEqual(@as(u64, 0), entry.pushed_absolute);
    try expectEqual(@as(u64, 0), entry.delivered);
    try expect(!entry.acked);
    try expectEqual(@as(u8, 0), entry.vc_cursor);
    try expectEqual(@as(usize, 0), entry.filled_hdr);
    try expectEqual(@as(usize, 0), entry.frame_filled);
    try expect(entry.open_reservation == null);
    try expect(entry.frame_slot == null);
    try expect(entry.recv_task == null);
    try expect(entry.greeting_task == null);
    try expect(!entry.sendBusy(0));
    try expectEqual(@as(?u16, null), entry.findSendTask(13));
    try expectEqual(@as(u64, 0), entry.reorder.wave);

    // The descriptor and the state are the caller's, not the reset's.
    try expectEqual(@as(posix.fd_t, 7), res_handle.borrow(&entry.fd));
    try expectEqual(file.LinkState.up, entry.state);
}

test "link liveness distinguishes cold links and measures the silence window" {
    var entry: file.LinkEntry = undefined;
    try file.LinkEntry.init(&entry, std.testing.allocator, 1, 3, 16, 4);
    defer entry.deinit();

    // A link that never reached `.up` has no liveness and is never silent,
    // whatever the clock says.
    try expect(!entry.ever_up);
    try expectEqual(@as(?u64, null), entry.last_seen_ns);
    try expectEqual(@as(?u64, null), entry.silence_since_ns);
    try expect(!entry.silent);
    try expect(!entry.isSilentAt(1_000_000, 100));
    entry.state = .greeting;
    try expect(!entry.isSilentAt(1_000_000, 100));

    // Entering `.up` initializes liveness and clears any failure window.
    entry.state = .up;
    entry.markUp(1_000);
    try expect(entry.ever_up);
    try expectEqual(@as(?u64, 1_000), entry.last_seen_ns);
    try expectEqual(@as(?u64, null), entry.silence_since_ns);
    try expect(!entry.silent);
    try expectEqual(@as(?u64, 1_000), entry.silenceStartNs());
    try expect(!entry.isSilentAt(1_099, 100));
    try expect(entry.isSilentAt(1_100, 100));

    // A consumed inbound frame refreshes the observation time.
    entry.refreshLiveness(1_500);
    try expectEqual(@as(?u64, 1_500), entry.last_seen_ns);
    try expect(!entry.isSilentAt(1_599, 100));
    try expect(entry.isSilentAt(1_600, 100));

    // Leaving `.up` starts the window at the failure moment, not at the last
    // observed liveness.
    entry.markFailed(3_000);
    try expectEqual(@as(?u64, 1_500), entry.last_seen_ns);
    try expectEqual(@as(?u64, 3_000), entry.silence_since_ns);
    try expect(!entry.silent);
    entry.state = .none;
    try expectEqual(@as(?u64, 3_000), entry.silenceStartNs());
    try expect(!entry.isSilentAt(3_099, 100));
    try expect(entry.isSilentAt(3_100, 100));

    // A failed-link mark is ignored while the link is not `.up`.
    entry.markFailed(4_000);
    try expectEqual(@as(?u64, 3_000), entry.silence_since_ns);

    // A reconnect entering `.up` resets liveness and cancels the old window.
    entry.state = .up;
    entry.markUp(3_200);
    try expectEqual(@as(?u64, 3_200), entry.last_seen_ns);
    try expectEqual(@as(?u64, null), entry.silence_since_ns);
    try expect(!entry.isSilentAt(3_299, 100));
    try expect(entry.isSilentAt(3_300, 100));
}

test "a connection reset preserves the link liveness fields" {
    var entry: file.LinkEntry = undefined;
    try file.LinkEntry.init(&entry, std.testing.allocator, 1, 3, 16, 4);
    defer entry.deinit();

    entry.state = .up;
    entry.markUp(100);
    entry.markFailed(200);
    entry.state = .none;
    entry.silent = true;

    entry.resetConnection();

    try expect(entry.ever_up);
    try expectEqual(@as(?u64, 100), entry.last_seen_ns);
    try expectEqual(@as(?u64, 200), entry.silence_since_ns);
    try expect(entry.silent);
    try expect(entry.isSilentAt(300, 100));
}

test "every consensus payload round-trips" {
    var buf: [file.FRAME_CAP]u8 = undefined;

    {
        const value = file.CreatePayload{ .compensator = "compensator", .payload = "create" };
        const len = try file.encodeCreate(&buf, value);
        const got = try file.decodeCreate(buf[0..len]);
        try expectEqualSlices(u8, value.compensator, got.compensator);
        try expectEqualSlices(u8, value.payload, got.payload);
    }
    {
        const value = file.AppendPayload{
            .session_id = 0x0102_0304_0506_0708_1112_1314_1516_1718,
            .payload = "append",
        };
        const len = try file.encodeAppend(&buf, value);
        const got = try file.decodeAppend(buf[0..len]);
        try expectEqual(value.session_id, got.session_id);
        try expectEqualSlices(u8, value.payload, got.payload);
    }
    {
        const value = file.OverwritePayload{
            .session_id = 0x2122_2324_2526_2728_3132_3334_3536_3738,
            .payload = "overwrite",
        };
        const len = try file.encodeOverwrite(&buf, value);
        const got = try file.decodeOverwrite(buf[0..len]);
        try expectEqual(value.session_id, got.session_id);
        try expectEqualSlices(u8, value.payload, got.payload);
    }
    {
        const value = file.ClosePayload{ .session_id = 7 };
        const len = try file.encodeClose(&buf, value);
        try expectEqual(@as(usize, 16), len);
        try expectEqual(value.session_id, (try file.decodeClose(buf[0..len])).session_id);
    }
    {
        const value = file.RepeatPayload{ .session_id = 8, .timeout_seconds = 30 };
        const len = try file.encodeRepeat(&buf, value);
        try expectEqual(@as(usize, 20), len);
        const got = try file.decodeRepeat(buf[0..len]);
        try expectEqual(value.session_id, got.session_id);
        try expectEqual(value.timeout_seconds, got.timeout_seconds);
    }
    {
        const value = file.CompensatePayload{ .new_id = 9, .original_id = 10 };
        const len = try file.encodeCompensate(&buf, value);
        try expectEqual(@as(usize, 32), len);
        const got = try file.decodeCompensate(buf[0..len]);
        try expectEqual(value.new_id, got.new_id);
        try expectEqual(value.original_id, got.original_id);
    }
    {
        const value = file.IsolatePayload{ .host_id = 3, .lost_host_state_id = 11 };
        const len = try file.encodeIsolate(&buf, value);
        try expectEqual(@as(usize, 17), len);
        const got = try file.decodeIsolate(buf[0..len]);
        try expectEqual(value.host_id, got.host_id);
        try expectEqual(value.lost_host_state_id, got.lost_host_state_id);
    }
    {
        const value = file.CapturePayload{
            .lost_host_id = 1,
            .host_id = 2,
            .host_state_id = 12,
            .n = 4,
        };
        const len = try file.encodeCapture(&buf, value);
        try expectEqual(@as(usize, 22), len);
        const got = try file.decodeCapture(buf[0..len]);
        try expectEqual(value.lost_host_id, got.lost_host_id);
        try expectEqual(value.host_id, got.host_id);
        try expectEqual(value.host_state_id, got.host_state_id);
        try expectEqual(value.n, got.n);
    }
    {
        const value = file.CaptureCompensatePayload{
            .lost_host_id = 6,
            .host_id = 7,
            .host_state_id = 13,
            .n = 8,
        };
        const len = try file.encodeCaptureCompensate(&buf, value);
        try expectEqual(@as(usize, 22), len);
        const got = try file.decodeCaptureCompensate(buf[0..len]);
        try expectEqual(value.lost_host_id, got.lost_host_id);
        try expectEqual(value.host_id, got.host_id);
        try expectEqual(value.host_state_id, got.host_state_id);
        try expectEqual(value.n, got.n);
    }
    {
        const value = file.CaptureFinishPayload{
            .lost_host_id = 9,
            .host_id = 4,
            .host_state_id = 0x0102_0304_0506_0708_1112_1314_1516_1718,
        };
        const len = try file.encodeCaptureFinish(&buf, value);
        try expectEqual(@as(usize, 18), len);
        const got = try file.decodeCaptureFinish(buf[0..len]);
        try expectEqual(value.lost_host_id, got.lost_host_id);
        try expectEqual(value.host_id, got.host_id);
        try expectEqual(value.host_state_id, got.host_state_id);
    }
    {
        const len = try file.encodeNop(&buf);
        try expectEqual(@as(usize, 0), len);
        try file.decodeNop(buf[0..len]);
    }
}

test "every control payload round-trips" {
    var buf: [file.FRAME_CAP]u8 = undefined;

    const pulse_len = try file.encodePulse(&buf);
    try expectEqual(@as(usize, 0), pulse_len);
    try file.decodePulse(buf[0..pulse_len]);

    const ack_len = try file.encodePulseAck(&buf);
    try expectEqual(@as(usize, 0), ack_len);
    try file.decodePulseAck(buf[0..ack_len]);

    const stop_len = try file.encodeEmergencyStop(&buf, .{ .level = 4 });
    try expectEqual(@as(usize, 1), stop_len);
    try expectEqual(@as(u8, 4), (try file.decodeEmergencyStop(buf[0..stop_len])).level);

    const decision_len = try file.encodeDecision(&buf, .{
        .state_id = 0x0102_0304_0506_0708_1112_1314_1516_1718,
        .decision = .rejected_you_are_late,
    });
    try expectEqual(@as(usize, 17), decision_len);
    const decision = try file.decodeDecision(buf[0..decision_len]);
    try expectEqual(
        @as(u128, 0x0102_0304_0506_0708_1112_1314_1516_1718),
        decision.state_id,
    );
    try expectEqual(file.DecisionKind.rejected_you_are_late, decision.decision);
}

test "every transport payload round-trips" {
    var buf: [file.FRAME_CAP]u8 = undefined;

    {
        const value = file.DeliverLogPayload{ .host_id = 3, .after_state_id = 14 };
        const len = try file.encodeDeliverLog(&buf, value);
        try expectEqual(@as(usize, 17), len);
        const got = try file.decodeDeliverLog(buf[0..len]);
        try expectEqual(value.host_id, got.host_id);
        try expectEqual(value.after_state_id, got.after_state_id);
    }
    {
        const value = file.DeliverLogResponsePayload{
            .host_id = 4,
            .seq_id = 9,
            .data = .{ .out_of_date = .{ .state_id = 15 } },
        };
        const len = try file.encodeDeliverLogResponse(&buf, value);
        try expectEqual(@as(usize, 1 + 4 + 1 + 16), len);
        const got = try file.decodeDeliverLogResponse(buf[0..len]);
        try expectEqual(value.host_id, got.host_id);
        try expectEqual(value.seq_id, got.seq_id);
        try expectEqual(value.data.out_of_date.state_id, got.data.out_of_date.state_id);
    }
    {
        const value = file.DeliverLogResponsePayload{
            .host_id = 4,
            .seq_id = 10,
            .data = .{ .log_data = .{ .data = "chunk", .final = true } },
        };
        const len = try file.encodeDeliverLogResponse(&buf, value);
        const got = try file.decodeDeliverLogResponse(buf[0..len]);
        try expectEqual(value.seq_id, got.seq_id);
        try expectEqualSlices(u8, value.data.log_data.data, got.data.log_data.data);
        try expectEqual(value.data.log_data.final, got.data.log_data.final);
    }
    {
        const value = file.DeliverLogResponsePayload{
            .host_id = 4,
            .seq_id = 11,
            .data = .{ .delivery_failure = .{ .diag = "gone" } },
        };
        const len = try file.encodeDeliverLogResponse(&buf, value);
        const got = try file.decodeDeliverLogResponse(buf[0..len]);
        try expectEqualSlices(u8, value.data.delivery_failure.diag, got.data.delivery_failure.diag);
    }
    {
        const value = file.DeliverLogCommitPayload{ .host_id = 5, .seq_id = 12 };
        const len = try file.encodeDeliverLogCommit(&buf, value);
        try expectEqual(@as(usize, 5), len);
        const got = try file.decodeDeliverLogCommit(buf[0..len]);
        try expectEqual(value.host_id, got.host_id);
        try expectEqual(value.seq_id, got.seq_id);
    }
    {
        const value = file.DeliverSnapshotPayload{ .host_id = 6 };
        const len = try file.encodeDeliverSnapshot(&buf, value);
        try expectEqual(@as(usize, 1), len);
        try expectEqual(value.host_id, (try file.decodeDeliverSnapshot(buf[0..len])).host_id);
    }
    {
        const value = file.DeliverSnapshotResponsePayload{
            .host_id = 7,
            .seq_id = 13,
            .data = .{ .snapshot = .{ .data = "snapshot", .final = false } },
        };
        const len = try file.encodeDeliverSnapshotResponse(&buf, value);
        const got = try file.decodeDeliverSnapshotResponse(buf[0..len]);
        try expectEqual(value.seq_id, got.seq_id);
        try expectEqualSlices(u8, value.data.snapshot.data, got.data.snapshot.data);
        try expectEqual(value.data.snapshot.final, got.data.snapshot.final);
    }
    {
        const value = file.DeliverSnapshotResponsePayload{
            .host_id = 7,
            .seq_id = 14,
            .data = .{ .log = .{ .data = &.{}, .final = true } },
        };
        const len = try file.encodeDeliverSnapshotResponse(&buf, value);
        const got = try file.decodeDeliverSnapshotResponse(buf[0..len]);
        try expectEqual(@as(usize, 0), got.data.log.data.len);
        try expectEqual(true, got.data.log.final);
    }
    {
        const value = file.DeliverSnapshotResponsePayload{
            .host_id = 7,
            .seq_id = 15,
            .data = .{ .delivery_failure = .{ .diag = "unknowable" } },
        };
        const len = try file.encodeDeliverSnapshotResponse(&buf, value);
        const got = try file.decodeDeliverSnapshotResponse(buf[0..len]);
        try expectEqualSlices(u8, value.data.delivery_failure.diag, got.data.delivery_failure.diag);
    }
    {
        const value = file.DeliverSnapshotCommitPayload{ .host_id = 8, .seq_id = 16 };
        const len = try file.encodeDeliverSnapshotCommit(&buf, value);
        try expectEqual(@as(usize, 5), len);
        const got = try file.decodeDeliverSnapshotCommit(buf[0..len]);
        try expectEqual(value.host_id, got.host_id);
        try expectEqual(value.seq_id, got.seq_id);
    }
}

test "u128 scalars are written low half first" {
    var buf: [file.FRAME_CAP]u8 = undefined;
    const id: u128 = 0x0102_0304_0506_0708_1112_1314_1516_1718;

    const len = try file.encodeAppend(&buf, .{ .session_id = id, .payload = &.{} });
    try expectEqual(@as(usize, 17), len);
    try expectEqual(@as(u64, 0x1112_1314_1516_1718), std.mem.readInt(u64, buf[0..8], .little));
    try expectEqual(@as(u64, 0x0102_0304_0506_0708), std.mem.readInt(u64, buf[8..16], .little));
    try expectEqual(id, (try file.decodeAppend(buf[0..len])).session_id);
}

test "a zero-length variable field is one zero byte" {
    var buf: [file.FRAME_CAP]u8 = undefined;

    const len = try file.encodeCreate(&buf, .{ .compensator = &.{}, .payload = &.{} });
    try expectEqual(@as(usize, 2), len);
    try expectEqual(@as(u8, 0), buf[0]);
    try expectEqual(@as(u8, 0), buf[1]);

    const append_len = try file.encodeAppend(&buf, .{ .session_id = 1, .payload = &.{} });
    try expectEqual(@as(usize, 17), append_len);
    try expectEqual(@as(u8, 0), buf[16]);
}

test "a bool other than zero or one is malformed" {
    // LogData with an empty chunk and a final byte of 2.
    const malformed = [_]u8{ 1, 0x00, 0x02 };
    try std.testing.expectError(error.InvalidBool, file.decodeLogDelivery(&malformed));
}

test "invalid UTF-8 in a string is malformed" {
    var buf: [file.FRAME_CAP]u8 = undefined;
    buf[0] = 1;
    buf[1] = 0xFF;
    buf[2] = 0x00;
    try std.testing.expectError(error.InvalidUtf8, file.decodeCreate(buf[0..3]));

    // A diag validates the same way.
    const failure = [_]u8{ 2, 1, 0xFF };
    try std.testing.expectError(error.InvalidUtf8, file.decodeLogDelivery(&failure));
}

test "an unknown oneof tag is malformed" {
    const log_tag = [_]u8{3};
    try std.testing.expectError(error.UnknownOneofTag, file.decodeLogDelivery(&log_tag));

    const snapshot_tag = [_]u8{3};
    try std.testing.expectError(error.UnknownOneofTag, file.decodeSnapshotDelivery(&snapshot_tag));
}

test "an unknown DecisionKind tag is malformed" {
    var payload: [17]u8 = @splat(0);
    payload[0] = 1;
    payload[16] = 5;
    try std.testing.expectError(error.UnknownDecisionKind, file.decodeDecision(&payload));
}

test "a truncated oneof arm is malformed" {
    // OutOfDate announces its tag but carries four of the sixteen id bytes.
    const short = [_]u8{ 0, 1, 2, 3, 4 };
    try std.testing.expectError(error.TruncatedPayload, file.decodeLogDelivery(&short));

    // LogData announces a one-byte chunk and the payload ends before it.
    const missing = [_]u8{ 1, 1 };
    try std.testing.expectError(error.TruncatedPayload, file.decodeLogDelivery(&missing));
}

test "a payload with a trailing byte is malformed" {
    var buf: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeClose(&buf, .{ .session_id = 1 });
    buf[len] = 0x00;
    try std.testing.expectError(error.TrailingBytes, file.decodeClose(buf[0 .. len + 1]));
}

test "a Snapshot arm with Final set is malformed" {
    var buf: [file.FRAME_CAP]u8 = undefined;
    try std.testing.expectError(error.SnapshotFinalViolation, file.encodeSnapshotDelivery(&buf, .{
        .snapshot = .{ .data = &.{}, .final = true },
    }));

    const final_snapshot = [_]u8{ 0, 0, 1 };
    try std.testing.expectError(error.SnapshotFinalViolation, file.decodeSnapshotDelivery(&final_snapshot));

    // The Log arm may be final; an empty final Log ends the transfer cleanly.
    const terminator = [_]u8{ 1, 0, 1 };
    const value = try file.decodeSnapshotDelivery(&terminator);
    try expectEqual(@as(usize, 0), value.log.data.len);
    try expectEqual(true, value.log.final);
}

test "Decision is the fixed 17-byte state id and kind" {
    var buf: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeDecision(&buf, .{ .state_id = 1, .decision = .confirmed });
    try expectEqual(@as(usize, 17), len);
    try expectEqual(@as(u8, 1), buf[0]);
    try expectEqual(@as(u8, 0), buf[16]);

    // A control frame has no state field, so the standalone payload decode has
    // nothing to compare the repeated id with.
    const got = try file.decodeDecision(buf[0..len]);
    try expectEqual(@as(u128, 1), got.state_id);
    try expectEqual(file.DecisionKind.confirmed, got.decision);

    var zero_id: [17]u8 = @splat(0);
    zero_id[16] = 0;
    try std.testing.expectError(error.ZeroStateId, file.decodeDecision(&zero_id));
}

test "the already-isolated decision kind round-trips" {
    var buf: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeDecision(&buf, .{
        .state_id = 2,
        .decision = .rejected_already_isolated,
    });
    try expectEqual(@as(usize, 17), len);
    try expectEqual(@as(u8, 4), buf[16]);
    try expectEqual(
        file.DecisionKind.rejected_already_isolated,
        (try file.decodeDecision(buf[0..len])).decision,
    );
}

test "CaptureFinish is the fixed 18-byte lost host and dependency" {
    var buf: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeCaptureFinish(&buf, .{
        .lost_host_id = 3,
        .host_id = 4,
        .host_state_id = 0x21,
    });
    try expectEqual(@as(usize, 18), len);
    try expectEqual(@as(u8, 3), buf[0]);
    try expectEqual(@as(u8, 4), buf[1]);
    try expectEqual(@as(u8, 0x21), buf[2]);
    try expectEqual(@as(u8, 0), buf[17]);

    const got = try file.decodeCaptureFinish(buf[0..len]);
    try expectEqual(@as(u8, 3), got.lost_host_id);
    try expectEqual(@as(u8, 4), got.host_id);
    try expectEqual(@as(u128, 0x21), got.host_state_id);

    try std.testing.expectError(error.TruncatedPayload, file.decodeCaptureFinish(buf[0 .. len - 1]));
    buf[len] = 0;
    try std.testing.expectError(error.TrailingBytes, file.decodeCaptureFinish(buf[0 .. len + 1]));
}

test "EmergencyStop is the single level byte" {
    var buf: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encodeEmergencyStop(&buf, .{ .level = 7 });
    try expectEqual(@as(usize, 1), len);
    try expectEqual(@as(u8, 7), buf[0]);
    try expectEqual(@as(u8, 7), (try file.decodeEmergencyStop(buf[0..len])).level);
}

test "a zero capture count is malformed" {
    var buf: [file.FRAME_CAP]u8 = undefined;

    try std.testing.expectError(error.ZeroCount, file.encodeCapture(&buf, .{
        .lost_host_id = 1,
        .host_id = 2,
        .host_state_id = 3,
        .n = 0,
    }));

    var capture_bytes: [22]u8 = @splat(0);
    try std.testing.expectError(error.ZeroCount, file.decodeCapture(&capture_bytes));

    try std.testing.expectError(error.ZeroCount, file.encodeCaptureCompensate(&buf, .{
        .lost_host_id = 1,
        .host_id = 2,
        .host_state_id = 3,
        .n = 0,
    }));

    var compensate_bytes: [22]u8 = @splat(0);
    try std.testing.expectError(error.ZeroCount, file.decodeCaptureCompensate(&compensate_bytes));
}

test "a diag over the cap is malformed" {
    var over: [file.DIAG_CAP + 1]u8 = @splat('x');
    var buf: [file.FRAME_CAP]u8 = undefined;

    try std.testing.expectError(error.DiagTooLong, file.encodeLogDelivery(&buf, .{
        .delivery_failure = .{ .diag = &over },
    }));

    // Tag 2, then the two-byte varint for 257, then the bytes.
    var wire: [3 + file.DIAG_CAP + 1]u8 = undefined;
    wire[0] = 2;
    wire[1] = 0x81;
    wire[2] = 0x02;
    @memset(wire[3..], 'x');
    try std.testing.expectError(error.DiagTooLong, file.decodeLogDelivery(&wire));

    // Exactly the cap is legal.
    var at_cap: [file.DIAG_CAP]u8 = @splat('x');
    const len = try file.encodeLogDelivery(&buf, .{ .delivery_failure = .{ .diag = &at_cap } });
    const got = try file.decodeLogDelivery(buf[0..len]);
    try expectEqual(file.DIAG_CAP, got.delivery_failure.diag.len);
}

test "the client and peer codecs agree on the frame cap" {
    const client_protocol = @import("client_protocol.zig");
    try std.testing.expectEqual(file.FRAME_CAP, client_protocol.FRAME_CAP);
}

/// Feeds `chunks` to a fresh stream parser with a caller-owned reassembly
/// buffer, checking each emitted record against `want` as it completes.
fn expectLogStreamChunks(chunks: []const []const u8, want: []const file.LogStreamRecord) !void {
    var parser = file.LogStreamParser{};
    var reassembly: [2 * file.LOG_STREAM_BODY_MAX + 64]u8 = undefined;
    var have: usize = 0;
    var records: [8]file.LogStreamRecord = undefined;
    var seen: usize = 0;

    for (chunks) |chunk| {
        try std.testing.expect(have + chunk.len <= reassembly.len);
        @memcpy(reassembly[have..][0..chunk.len], chunk);
        have += chunk.len;

        const parsed = try parser.parse(reassembly[0..have], &records);
        try std.testing.expect(parsed.records <= records.len);
        for (records[0..parsed.records]) |record| {
            try std.testing.expect(seen < want.len);
            try expectEqual(want[seen].slice, record.slice);
            try expectEqual(want[seen].status, record.status);
            try expectEqualSlices(u8, want[seen].body, record.body);
            seen += 1;
        }

        const remaining = have - parsed.consumed;
        std.mem.copyForwards(u8, reassembly[0..remaining], reassembly[parsed.consumed..have]);
        have = remaining;
    }

    try expectEqual(@as(usize, 0), have);
    try expectEqual(want.len, seen);
}

test "log_data stream records round-trip across every split boundary" {
    var long_body: [300]u8 = undefined;
    for (&long_body, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 1);

    const want = [_]file.LogStreamRecord{
        .{ .slice = 1, .status = .committed, .body = "" },
        .{ .slice = 2, .status = .rejected, .body = "second" },
        .{ .slice = 0x0102_0304_0506_0708_1112_1314_1516_1718, .status = .committed, .body = &long_body },
    };

    var stream: [1024]u8 = undefined;
    var total: usize = 0;
    for (want) |record| {
        total += try file.encodeLogStreamRecord(stream[total..], record);
    }

    // A complete record decodes directly and reports its exact byte length.
    const first = try file.decodeLogStreamRecord(stream[0..]);
    try expectEqual(want[0].slice, first.record.slice);
    try expectEqual(want[0].status, first.record.status);
    try expectEqualSlices(u8, want[0].body, first.record.body);
    try expectEqual(@as(usize, 16 + 1 + 1), first.len);

    // Every possible single split point, including inside the fixed header,
    // the length varint, and each body.
    var split: usize = 0;
    while (split <= total) : (split += 1) {
        const chunks = [_][]const u8{ stream[0..split], stream[split..total] };
        try expectLogStreamChunks(&chunks, &want);
    }

    // One byte per chunk exercises an arbitrary multi-way split.
    var byte_chunks: [1024][]const u8 = undefined;
    for (0..total) |i| byte_chunks[i] = stream[i .. i + 1];
    try expectLogStreamChunks(byte_chunks[0..total], &want);
}

test "log_data stream records reject non-terminal and unknown statuses" {
    var record: [64]u8 = undefined;
    const len = try file.encodeLogStreamRecord(&record, .{
        .slice = 9,
        .status = .committed,
        .body = "x",
    });
    try expect(len > 17);

    record[16] = 0; // none/non-terminal is not legal in a stream record
    try std.testing.expectError(error.InvalidStatus, file.decodeLogStreamHeader(record[0..len]));
    try std.testing.expectError(error.InvalidStatus, file.decodeLogStreamRecord(record[0..len]));

    record[16] = 3;
    try std.testing.expectError(error.InvalidStatus, file.decodeLogStreamHeader(record[0..len]));

    record[16] = 0xff;
    try std.testing.expectError(error.InvalidStatus, file.decodeLogStreamRecord(record[0..len]));
}

test "log_data stream records reject oversized bodies and bad lengths" {
    var body: [file.LOG_STREAM_BODY_MAX + 1]u8 = @splat(0x5a);
    var dst: [file.LOG_STREAM_BODY_MAX + 64]u8 = undefined;
    try std.testing.expectError(error.BodyTooLong, file.encodeLogStreamRecord(&dst, .{
        .slice = 1,
        .status = .committed,
        .body = &body,
    }));

    // A canonical declared length above the body bound is rejected before the
    // body bytes are awaited.
    var over: [32]u8 = @splat(0);
    _ = binary.putU128(over[0..16], 1) catch unreachable;
    over[16] = 1;
    const over_len = binary.putUvarint(over[17..], @intCast(file.LOG_STREAM_BODY_MAX + 1)) catch unreachable;
    try std.testing.expectError(error.BodyTooLong, file.decodeLogStreamHeader(over[0 .. 17 + over_len]));

    // A non-canonical overlong varint for zero (0x80 0x00) is malformed.
    var noncanonical: [24]u8 = @splat(0);
    _ = binary.putU128(noncanonical[0..16], 2) catch unreachable;
    noncanonical[16] = 2;
    noncanonical[17] = 0x80;
    noncanonical[18] = 0x00;
    try std.testing.expectError(error.NonCanonicalLength, file.decodeLogStreamHeader(noncanonical[0..19]));

    // A tenth continuation byte can never terminate a u64 varint.
    var overflow: [32]u8 = @splat(0);
    _ = binary.putU128(overflow[0..16], 3) catch unreachable;
    overflow[16] = 1;
    @memset(overflow[17..27], 0x80);
    try std.testing.expectError(error.CorruptLength, file.decodeLogStreamHeader(overflow[0..27]));

    // An unfinished varint is incomplete, not corrupt, so a split parser can
    // wait for the rest of the chunk.
    var partial: [32]u8 = @splat(0);
    _ = binary.putU128(partial[0..16], 4) catch unreachable;
    partial[16] = 1;
    partial[17] = 0x80;
    try std.testing.expectError(error.TruncatedStream, file.decodeLogStreamHeader(partial[0..18]));
    try std.testing.expectError(error.TruncatedStream, file.decodeLogStreamHeader(partial[0..16]));

    // A complete header whose body is shorter than declared is incomplete too.
    var short_body: [64]u8 = undefined;
    const len = try file.encodeLogStreamRecord(&short_body, .{
        .slice = 8,
        .status = .committed,
        .body = "abcd",
    });
    try std.testing.expectError(error.TruncatedStream, file.decodeLogStreamRecord(short_body[0 .. len - 1]));
}

test "log_data stream parser rejects out-of-order and duplicate slices" {
    var stream: [128]u8 = undefined;
    var total: usize = 0;
    const first_len = try file.encodeLogStreamRecord(stream[total..], .{
        .slice = 10,
        .status = .committed,
        .body = "a",
    });
    total += first_len;
    total += try file.encodeLogStreamRecord(stream[total..], .{
        .slice = 9,
        .status = .committed,
        .body = "b",
    });

    var parser = file.LogStreamParser{};
    var records: [4]file.LogStreamRecord = undefined;
    try std.testing.expectError(error.OutOfOrderSlice, parser.parse(stream[0..total], &records));

    // The header check fires before the second record's body is complete.
    var fresh = file.LogStreamParser{};
    try std.testing.expectError(
        error.OutOfOrderSlice,
        fresh.parse(stream[0 .. first_len + file.LOG_STREAM_FIXED_HEADER + 1], &records),
    );

    // A repeated slice is out of order as well.
    total = try file.encodeLogStreamRecord(stream[0..], .{
        .slice = 11,
        .status = .committed,
        .body = "a",
    });
    total += try file.encodeLogStreamRecord(stream[total..], .{
        .slice = 11,
        .status = .rejected,
        .body = "b",
    });
    var duplicate = file.LogStreamParser{};
    try std.testing.expectError(error.OutOfOrderSlice, duplicate.parse(stream[0..total], &records));

    // Resetting the parser starts a new request stream.
    var restarted = file.LogStreamParser{ .last_slice = 100 };
    restarted.reset();
    const one = try file.encodeLogStreamRecord(stream[0..], .{
        .slice = 1,
        .status = .committed,
        .body = "a",
    });
    const parsed = try restarted.parse(stream[0..one], &records);
    try expectEqual(@as(usize, 1), parsed.records);
    try expectEqual(@as(usize, one), parsed.consumed);
}

test "a stream record body may exceed one log_data chunk" {
    try expectEqual(@as(usize, 4063), file.CHUNK_DATA_MAX);

    var body: [file.LOG_STREAM_BODY_MAX]u8 = undefined;
    @memset(&body, 0x5a);
    var stream: [file.LOG_STREAM_BODY_MAX + 64]u8 = undefined;
    const total = try file.encodeLogStreamRecord(&stream, .{
        .slice = 7,
        .status = .rejected,
        .body = &body,
    });
    try expect(total > file.CHUNK_DATA_MAX);

    const want = [_]file.LogStreamRecord{
        .{ .slice = 7, .status = .rejected, .body = &body },
    };
    const chunks = [_][]const u8{
        stream[0..file.CHUNK_DATA_MAX],
        stream[file.CHUNK_DATA_MAX..total],
    };
    try expectLogStreamChunks(&chunks, &want);
}
