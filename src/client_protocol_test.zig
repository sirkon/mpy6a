//! Tests for `client_protocol.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const binary = @import("binary.zig");

const file = @import("client_protocol.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "every op code has a class and a codec" {
    var storage: [file.FRAME_CAP]u8 = undefined;
    var excluded_storage: [4]u8 = undefined;

    for (0..256) |code| {
        const expected: ?file.Class = if (code <= 0x3F) file.classOf(@intCast(code)) else null;
        try std.testing.expectEqual(expected, file.classOf(@intCast(code)));
    }

    inline for (@typeInfo(file.Op).@"enum".field_values) |value| {
        const op: file.Op = @fromBackingInt(@intCast(value));
        try std.testing.expect(file.classOf(@intCast(value)) != null);

        const args = try file.sampleArgs(op, &excluded_storage);
        const decoded = try file.roundtrip(&storage, op, args);
        try std.testing.expectEqual(op, decoded.op);
        try std.testing.expectEqual(std.meta.activeTag(args), std.meta.activeTag(decoded.args));
    }
}

test "a code outside the four classes is unknown" {
    try std.testing.expectEqual(@as(?file.Class, null), file.classOf(0x40));
    try std.testing.expectEqual(@as(?file.Class, null), file.classOf(0xFF));
    try std.testing.expectEqual(@as(?file.Class, .control), file.classOf(0x00));
    try std.testing.expectEqual(@as(?file.Class, .session), file.classOf(0x1F));
    try std.testing.expectEqual(@as(?file.Class, .commit), file.classOf(0x2F));
    try std.testing.expectEqual(@as(?file.Class, .compensation), file.classOf(0x3F));
}

test "the wire table roundtrips every op" {
    var frame: [file.FRAME_CAP]u8 = undefined;
    var excluded_storage: [4]u8 = undefined;
    var name: [file.MAX_NAME]u8 = @splat('n');
    var payload: [file.FRAME_CAP]u8 = @splat('p');

    const handshake = file.Args{ .handshake = .{
        .version = file.VERSION,
        .excluded = try file.IndexSet.fromValues(&excluded_storage, &.{ 0, std.math.maxInt(u16) }),
        .compensator = &name,
        .client_ping_timeout_s = 0,
        .client_pulse_refresh_ms = std.math.maxInt(u64),
    } };
    const got_handshake = try file.roundtrip(&frame, .handshake, handshake);
    try std.testing.expectEqual(file.VERSION, got_handshake.args.handshake.version);
    try std.testing.expectEqual(@as(usize, 2), got_handshake.args.handshake.excluded.count());
    try std.testing.expectEqual(@as(u16, 0), got_handshake.args.handshake.excluded.at(0));
    try std.testing.expectEqual(std.math.maxInt(u16), got_handshake.args.handshake.excluded.at(1));
    try std.testing.expectEqualStrings(&name, got_handshake.args.handshake.compensator);
    try std.testing.expectEqual(@as(u64, 0), got_handshake.args.handshake.client_ping_timeout_s);
    try std.testing.expectEqual(std.math.maxInt(u64), got_handshake.args.handshake.client_pulse_refresh_ms);

    const create = file.Args{ .create = .{
        .correlation_id = std.math.maxInt(u64),
        .compensator = &name,
        .payload = &.{},
    } };
    const got_create = try file.roundtrip(&frame, .create, create);
    try std.testing.expectEqual(std.math.maxInt(u64), got_create.args.create.correlation_id);
    try std.testing.expectEqual(@as(usize, 0), got_create.args.create.payload.len);
    try std.testing.expectEqualStrings(&name, got_create.args.create.compensator);

    const bare_create = file.Args{ .create = .{ .correlation_id = 0, .compensator = &.{}, .payload = &.{} } };
    const got_bare = try file.roundtrip(&frame, .create, bare_create);
    try std.testing.expectEqual(@as(usize, 0), got_bare.args.create.compensator.len);
    try std.testing.expectEqual(@as(usize, 0), got_bare.args.create.payload.len);

    const append = file.Args{ .append = .{
        .session_id = std.math.maxInt(u128),
        .payload = payload[0..file.payloadMax(.append, .{ .append = .{ .session_id = 0 } })],
    } };
    try std.testing.expectEqual(file.FRAME_CAP, file.frameLen(.append, append));
    const got_append = try file.roundtrip(&frame, .append, append);
    try std.testing.expectEqual(std.math.maxInt(u128), got_append.args.append.session_id);
    try std.testing.expectEqual(append.append.payload.len, got_append.args.append.payload.len);

    const overwrite = file.Args{ .overwrite = .{ .session_id = 0, .payload = payload[0..file.payloadMax(.overwrite, .{ .overwrite = .{ .session_id = 0 } })] } };
    try std.testing.expectEqual(file.FRAME_CAP, file.frameLen(.overwrite, overwrite));
    _ = try file.roundtrip(&frame, .overwrite, overwrite);

    const head_zero = file.Args{ .compensation_delivery = .{
        .session_id = std.math.maxInt(u128),
        .meta = .{ .head = .{ .original_id = 0, .repeats = 0 } },
        .final = false,
        .payload = &.{},
    } };
    const got_head = try file.roundtrip(&frame, .compensation_delivery, head_zero);
    try std.testing.expectEqual(@as(u64, 0), got_head.args.compensation_delivery.meta.head.repeats);
    try std.testing.expectEqual(false, got_head.args.compensation_delivery.final);

    const head_max = file.Args{ .compensation_delivery = .{
        .session_id = 0,
        .meta = .{ .head = .{ .original_id = std.math.maxInt(u128), .repeats = 16384 } },
        .final = true,
        .payload = &.{},
    } };
    const got_head_max = try file.roundtrip(&frame, .compensation_delivery, head_max);
    try std.testing.expectEqual(@as(u64, 16384), got_head_max.args.compensation_delivery.meta.head.repeats);
    try std.testing.expectEqual(std.math.maxInt(u128), got_head_max.args.compensation_delivery.meta.head.original_id);

    const seq_zero = file.Args{ .compensation_delivery = .{
        .session_id = 1,
        .meta = .{ .seq_id = 0 },
        .final = true,
        .payload = payload[0..file.payloadMax(.compensation_delivery, .{ .compensation_delivery = .{
            .session_id = 0,
            .meta = .{ .seq_id = 0 },
            .final = false,
        } })],
    } };
    const got_seq = try file.roundtrip(&frame, .compensation_delivery, seq_zero);
    try std.testing.expectEqual(@as(u64, 0), got_seq.args.compensation_delivery.meta.seq_id);

    const seq_max = file.Args{ .compensation_delivery = .{
        .session_id = 0,
        .meta = .{ .seq_id = std.math.maxInt(u32) },
        .final = true,
        .payload = &.{},
    } };
    const got_seq_max = try file.roundtrip(&frame, .compensation_delivery, seq_max);
    try std.testing.expectEqual(std.math.maxInt(u32), got_seq_max.args.compensation_delivery.meta.seq_id);
}

test "a bool is only zero or one" {
    var frame: [file.FRAME_CAP]u8 = undefined;
    const args = file.Args{ .compensation_delivery = .{
        .session_id = 1,
        .meta = .{ .head = .{ .original_id = 2, .repeats = 0 } },
        .final = true,
        .payload = &.{},
    } };

    const len = try file.encodeFrame(&frame, .compensation_delivery, args);
    const final_pos = file.FRAME_PREFIX + 1 + 16 + 1 + 16 + 1;
    try std.testing.expectEqual(@as(u8, 1), frame[final_pos]);

    frame[final_pos] = 2;
    try std.testing.expectError(error.InvalidBool, file.decode(frame[file.FRAME_PREFIX..len]));

    frame[final_pos] = 0;
    const got = try file.decode(frame[file.FRAME_PREFIX..len]);
    try std.testing.expectEqual(false, got.args.compensation_delivery.final);
}

test "the optional commit error is the tail of the frame" {
    var body: [file.FRAME_CAP]u8 = undefined;

    const none_len = try file.encode(&body, .commit_append, .{ .commit_append = .{ .session_id = 9 } });
    const none = try file.decode(body[0..none_len]);
    try std.testing.expectEqual(@as(u128, 9), none.args.commit_append.session_id);
    try std.testing.expectEqual(@as(?file.CommitError, null), none.args.commit_append.err);

    var one: [file.FRAME_CAP]u8 = undefined;
    @memcpy(one[0..none_len], body[0..none_len]);
    one[none_len] = 0x01;
    try std.testing.expectError(error.TruncatedInput, file.decode(one[0 .. none_len + 1]));

    var two: [file.FRAME_CAP]u8 = undefined;
    @memcpy(two[0..none_len], body[0..none_len]);
    _ = try binary.putScalar(two[none_len..][0..2], @as(u16, 0x0004));
    const with_error = try file.decode(two[0 .. none_len + 2]);
    try std.testing.expectEqual(@as(u16, 0x0004), with_error.args.commit_append.err.?.code);
    try std.testing.expectEqual(@as(usize, 0), with_error.args.commit_append.err.?.desc.len);

    var tail: [2 + 255]u8 = undefined;
    _ = try binary.putScalar(tail[0..2], @as(u16, 0x0001));
    @memset(tail[2..], 'd');
    var long: [file.FRAME_CAP]u8 = undefined;
    @memcpy(long[0..none_len], body[0..none_len]);
    @memcpy(long[none_len..][0..tail.len], &tail);
    const long_err = (try file.decode(long[0 .. none_len + tail.len])).args.commit_append.err.?;
    try std.testing.expectEqual(@as(usize, 255), long_err.desc.len);

    var over: [2 + 257]u8 = undefined;
    _ = try binary.putScalar(over[0..2], @as(u16, 0x0001));
    @memset(over[2..], 'd');
    var too_long: [file.FRAME_CAP]u8 = undefined;
    @memcpy(too_long[0..none_len], body[0..none_len]);
    @memcpy(too_long[none_len..][0..over.len], &over);
    try std.testing.expectError(error.InvalidDescription, file.decode(too_long[0 .. none_len + over.len]));
}

test "a description longer than 256 bytes is refused" {
    var body: [file.FRAME_CAP]u8 = undefined;
    var desc: [file.MAX_DESC + 1]u8 = @splat('d');

    try std.testing.expectError(error.InvalidDescription, file.encode(&body, .commit_close, .{
        .commit_close = .{ .session_id = 1, .err = .{ .code = 0x0001, .desc = &desc } },
    }));

    var at_limit: [file.MAX_DESC]u8 = @splat('d');
    const len = try file.encode(&body, .commit_close, .{
        .commit_close = .{ .session_id = 1, .err = .{ .code = 0x0001, .desc = &at_limit } },
    });
    const got = try file.decode(body[0..len]);
    try std.testing.expectEqual(@as(usize, file.MAX_DESC), got.args.commit_close.err.?.desc.len);
}

test "a frame length of zero or above 4094 is refused" {
    try std.testing.expectError(error.BadFrameLength, file.readFramePrefix(&.{ 0x00, 0x00, 0x04 }));
    try std.testing.expectError(error.BadFrameLength, file.readFramePrefix(&.{ 0xFF, 0x0F, 0x04 }));
    try std.testing.expectError(error.BadFrameLength, file.readFramePrefix(&.{ 0xFF, 0xFF, 0x04 }));

    try std.testing.expectEqual(@as(?u16, 4094), try file.readFramePrefix(&.{ 0xFE, 0x0F }));
    try std.testing.expectEqual(@as(?u16, null), try file.readFramePrefix(&.{0xFE}));
    try std.testing.expectEqual(@as(?u16, null), try file.readFramePrefix(&.{}));
}

test "a one-byte frame is only legal for argument-free ops" {
    try std.testing.expectEqual(@as(?u16, 1), try file.readFramePrefix(&.{ 0x01, 0x00, 0x04 }));
    try std.testing.expectEqual(@as(?u16, 1), try file.readFramePrefix(&.{ 0x01, 0x00, 0x05 }));
    try std.testing.expectEqual(@as(?u16, 1), try file.readFramePrefix(&.{ 0x01, 0x00, 0x07 }));

    try std.testing.expectError(error.BadFrameLength, file.readFramePrefix(&.{ 0x01, 0x00, 0x10 }));
    try std.testing.expectError(error.BadFrameLength, file.readFramePrefix(&.{ 0x01, 0x00, 0x00 }));
    try std.testing.expectError(error.BadFrameLength, file.readFramePrefix(&.{ 0x01, 0x00, 0x40 }));
    try std.testing.expectEqual(@as(?u16, null), try file.readFramePrefix(&.{ 0x01, 0x00 }));
}

test "payloadMax keeps every frame within the cap" {
    var frame: [file.FRAME_CAP]u8 = undefined;
    var name: [file.MAX_NAME]u8 = @splat('n');
    var payload: [file.FRAME_CAP]u8 = @splat('p');

    const create_max = file.payloadMax(.create, .{ .create = .{ .correlation_id = 0, .compensator = &name } });
    try std.testing.expectEqual(@as(usize, 3826), create_max);
    const create = file.Args{ .create = .{ .correlation_id = 0, .compensator = &name, .payload = payload[0..create_max] } };
    try std.testing.expectEqual(file.FRAME_CAP, file.frameLen(.create, create));
    try std.testing.expectEqual(file.FRAME_CAP, try file.encodeFrame(&frame, .create, create));
    try std.testing.expectEqual(create_max, file.payloadMax(.create, create));
    try std.testing.expectError(error.BadFrameLength, file.encodeFrame(&frame, .create, .{
        .create = .{ .correlation_id = 0, .compensator = &name, .payload = payload[0 .. create_max + 1] },
    }));

    const append_max = file.payloadMax(.append, .{ .append = .{ .session_id = 0 } });
    try std.testing.expectEqual(@as(usize, 4075), append_max);
    const bare_create = file.Args{ .create = .{ .correlation_id = 0, .compensator = &.{}, .payload = &.{} } };
    const got_bare = try file.roundtrip(&frame, .create, bare_create);
    try std.testing.expectEqual(@as(usize, 0), got_bare.args.create.compensator.len);
    try std.testing.expectEqual(@as(usize, 0), got_bare.args.create.payload.len);

    const append = file.Args{ .append = .{ .session_id = 0, .payload = payload[0..append_max] } };
    try std.testing.expectEqual(file.FRAME_CAP, try file.encodeFrame(&frame, .append, append));

    const overwrite_max = file.payloadMax(.overwrite, .{ .overwrite = .{ .session_id = 0 } });
    try std.testing.expectEqual(@as(usize, 4075), overwrite_max);
    try std.testing.expectEqual(file.FRAME_CAP, try file.encodeFrame(&frame, .overwrite, .{
        .overwrite = .{ .session_id = 0, .payload = payload[0..overwrite_max] },
    }));

    const head_max = file.payloadMax(.compensation_delivery, .{ .compensation_delivery = .{
        .session_id = 0,
        .meta = .{ .head = .{ .original_id = 0, .repeats = 16383 } },
        .final = false,
    } });
    try std.testing.expectEqual(@as(usize, 4055), head_max);
    try std.testing.expectEqual(file.FRAME_CAP, try file.encodeFrame(&frame, .compensation_delivery, .{
        .compensation_delivery = .{
            .session_id = 0,
            .meta = .{ .head = .{ .original_id = 0, .repeats = 16383 } },
            .final = true,
            .payload = payload[0..head_max],
        },
    }));

    const seq_max = file.payloadMax(.compensation_delivery, .{ .compensation_delivery = .{
        .session_id = 0,
        .meta = .{ .seq_id = 16383 },
        .final = false,
    } });
    try std.testing.expectEqual(@as(usize, 4071), seq_max);
    try std.testing.expectEqual(file.FRAME_CAP, try file.encodeFrame(&frame, .compensation_delivery, .{
        .compensation_delivery = .{
            .session_id = 0,
            .meta = .{ .seq_id = 16383 },
            .final = true,
            .payload = payload[0..seq_max],
        },
    }));

    try std.testing.expectEqual(@as(usize, 0), file.payloadMax(.ping, .{ .ping = {} }));
}

test "commit_create branches on its status byte" {
    var frame: [file.FRAME_CAP]u8 = undefined;

    const ok = try file.roundtrip(&frame, .commit_create, .{ .commit_create = .{ .correlation_id = 7, .session_id = 11 } });
    try std.testing.expectEqual(@as(u64, 7), ok.args.commit_create.correlation_id);
    try std.testing.expectEqual(@as(u128, 11), ok.args.commit_create.session_id);
    try std.testing.expectEqual(@as(?file.CommitError, null), ok.args.commit_create.err);

    const refused = try file.roundtrip(&frame, .commit_create, .{
        .commit_create = .{ .correlation_id = 7, .err = .{ .code = 0x000E, .desc = "no name" } },
    });
    try std.testing.expectEqual(@as(u64, 7), refused.args.commit_create.correlation_id);
    try std.testing.expectEqual(@as(u128, 0), refused.args.commit_create.session_id);
    try std.testing.expectEqual(@as(u16, 0x000E), refused.args.commit_create.err.?.code);
    try std.testing.expectEqualStrings("no name", refused.args.commit_create.err.?.desc);

    var body: [1 + 8 + 1]u8 = undefined;
    body[0] = @backingInt(file.Op.commit_create);
    _ = try binary.putScalar(body[1..9], @as(u64, 7));
    body[9] = 2;
    try std.testing.expectError(error.InvalidTag, file.decode(&body));
}

test "handshake_result carries the shard timeouts on success" {
    var frame: [file.FRAME_CAP]u8 = undefined;

    const ok = try file.roundtrip(&frame, .handshake_result, .{ .handshake_result = .{
        .index_id = 2,
        .num_indexes = 5,
        .shard_ping_timeout_s = 10,
        .shard_pulse_timeout_ms = 4000,
    } });
    try std.testing.expectEqual(@as(u16, 2), ok.args.handshake_result.index_id);
    try std.testing.expectEqual(@as(u16, 5), ok.args.handshake_result.num_indexes);
    try std.testing.expectEqual(@as(u64, 10), ok.args.handshake_result.shard_ping_timeout_s);
    try std.testing.expectEqual(@as(u64, 4000), ok.args.handshake_result.shard_pulse_timeout_ms);
    try std.testing.expectEqual(@as(?file.CommitError, null), ok.args.handshake_result.err);

    const refused = try file.roundtrip(&frame, .handshake_result, .{
        .handshake_result = .{ .err = .{ .code = 0x0005 } },
    });
    try std.testing.expectEqual(@as(u16, 0x0005), refused.args.handshake_result.err.?.code);
    try std.testing.expectEqual(@as(u64, 0), refused.args.handshake_result.shard_ping_timeout_s);

    const reverse_ok = try file.roundtrip(&frame, .handshake_reverse_result, .{ .handshake_reverse_result = .{
        .compensator = "svc",
        .client_ping_timeout_s = 4,
        .client_pulse_refresh_ms = 1800,
    } });
    try std.testing.expectEqualStrings("svc", reverse_ok.args.handshake_reverse_result.compensator);
    try std.testing.expectEqual(@as(u64, 1800), reverse_ok.args.handshake_reverse_result.client_pulse_refresh_ms);
}

test "a wrong arguments variant or a trailing byte is refused" {
    var frame: [file.FRAME_CAP]u8 = undefined;

    try std.testing.expectError(error.InvalidClass, file.encode(&frame, .append, .{ .ping = {} }));
    try std.testing.expectError(error.InvalidClass, file.encodeFrame(&frame, .ping, .{ .append = .{ .session_id = 1 } }));
    try std.testing.expectError(error.InvalidClass, file.encode(&frame, .create, .{ .handshake = .{} }));

    const len = try file.encode(&frame, .pulse, .{ .pulse = .{ .session_id = 1 } });
    frame[len] = 0x00;
    try std.testing.expectError(error.TrailingBytes, file.decode(frame[0 .. len + 1]));

    frame[0] = 0x40;
    try std.testing.expectError(error.UnknownOp, file.decode(frame[0..len]));
}

test "the codec error maps to a protocol code" {
    try std.testing.expectEqual(@as(?file.Code, .protocol_error), file.protocolCode(error.TruncatedInput));
    try std.testing.expectEqual(@as(?file.Code, .protocol_error), file.protocolCode(error.UnknownOp));
    try std.testing.expectEqual(@as(?file.Code, .protocol_error), file.protocolCode(error.InvalidBool));
    try std.testing.expectEqual(@as(?file.Code, .protocol_error), file.protocolCode(error.BadFrameLength));
    try std.testing.expectEqual(@as(?file.Code, null), file.protocolCode(error.BufferTooSmall));

    try std.testing.expectEqualStrings("protocol_error", file.codeInfo(.protocol_error).name);
    try std.testing.expect(file.codeInfo(.backpressured).repeatable);
    try std.testing.expect(!file.codeInfo(.backpressured).closes);
    try std.testing.expect(file.codeInfo(.version_mismatch).closes);
    try std.testing.expect(!file.codeInfo(.no_index_available).closes);

    const unknown = file.CommitError{ .code = 0xFFFF };
    try std.testing.expectEqual(@as(?file.Code, null), unknown.known());
    try std.testing.expect(!unknown.repeatable());
    try std.testing.expect(!unknown.closes());
    try std.testing.expect((file.CommitError{ .code = 0x000C }).repeatable());
}

test "the scripted client sends the script and records split replies" {
    var out: [file.FRAME_CAP]u8 = undefined;
    var reply: [file.FRAME_CAP]u8 = undefined;

    const steps = [_]file.Scripted.Step{
        .{ .op = .handshake, .args = .{ .handshake = .{
            .version = file.VERSION,
            .compensator = "svc",
            .client_ping_timeout_s = 4,
            .client_pulse_refresh_ms = 1800,
        } } },
        .{ .op = .create, .args = .{ .create = .{
            .correlation_id = 9,
            .compensator = "svc",
            .payload = "x",
        } } },
    };

    var scripted = file.Scripted.init(&steps);
    try std.testing.expectEqual(@as(?file.Op, null), scripted.last_op);

    const first = (try scripted.next(&out)) orelse return error.TruncatedInput;
    const first_decoded = try file.decode(out[file.FRAME_PREFIX..first]);
    try std.testing.expectEqual(file.Op.handshake, first_decoded.op);
    try std.testing.expectEqualStrings("svc", first_decoded.args.handshake.compensator);

    const greeting = try file.encodeFrame(&reply, .handshake_result, .{ .handshake_result = .{
        .index_id = 1,
        .num_indexes = 2,
        .shard_ping_timeout_s = 10,
        .shard_pulse_timeout_ms = 4000,
    } });

    const written = try scripted.feed(reply[0..greeting], &out);
    try std.testing.expectEqual(@as(usize, 1), scripted.replies);
    try std.testing.expectEqual(file.Op.handshake_result, scripted.last_op.?);
    const second = try file.decode(out[file.FRAME_PREFIX..written]);
    try std.testing.expectEqual(file.Op.create, second.op);
    try std.testing.expectEqual(@as(u64, 9), second.args.create.correlation_id);

    const commit_len = try file.encodeFrame(&reply, .commit_create, .{ .commit_create = .{ .correlation_id = 9, .session_id = 0xAB } });

    const half = commit_len / 2;
    try std.testing.expectEqual(@as(usize, 0), try scripted.feed(reply[0..half], &out));
    try std.testing.expectEqual(@as(usize, 1), scripted.replies);

    try std.testing.expectEqual(@as(usize, 0), try scripted.feed(reply[half..commit_len], &out));
    try std.testing.expectEqual(@as(usize, 2), scripted.replies);
    try std.testing.expectEqual(file.Op.commit_create, scripted.last_op.?);
    try std.testing.expectEqual(@as(u128, 0xAB), scripted.last_args.?.commit_create.session_id);

    try std.testing.expectEqual(@as(?usize, null), try scripted.next(&out));
}

test "the code namespace stays put" {
    try std.testing.expectEqual(@as(u16, 0x0001), @backingInt(file.Code.internal));
    try std.testing.expectEqual(@as(u16, 0x0002), @backingInt(file.Code.protocol_error));
    try std.testing.expectEqual(@as(u16, 0x000C), @backingInt(file.Code.backpressured));
    try std.testing.expectEqual(@as(u16, 0x0011), @backingInt(file.Code.session_too_large));

    var body: [file.FRAME_CAP]u8 = undefined;
    const len = try file.encode(&body, .commit_close, .{
        .commit_close = .{ .session_id = 1, .err = .{ .code = 0x9999, .desc = "unknown" } },
    });
    const got = (try file.decode(body[0..len])).args.commit_close.err.?;
    try std.testing.expectEqual(@as(u16, 0x9999), got.code);
    try std.testing.expectEqual(@as(?file.Code, null), got.known());
    try std.testing.expectEqualStrings("unknown", got.desc);
}
