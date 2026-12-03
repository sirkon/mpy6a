//! The client wire codec: the op table, the code namespace, the argument
//! codecs and the frame envelope.
//!
//! A client talks to a shard through the frames of `designs/client-protocol.md`
//! §2: an `op_code` byte followed by the arguments of the table entry, wrapped
//! in a two-byte little-endian length prefix. Nothing here touches a socket, a
//! clock or an allocator: every decoded structure borrows the bytes it was
//! decoded from, so a receive path can parse a frame in place.

const std = @import("std");
const binary = @import("binary.zig");

/// The greet version both sides announce. A client speaking another version is
/// refused with `version_mismatch`.
pub const VERSION: u16 = 1;

/// The largest frame the client protocol accepts, prefix included.
pub const FRAME_CAP: usize = 4096;

/// The length prefix in front of every frame.
pub const FRAME_PREFIX: usize = 2;

/// The longest compensator name the registry accepts.
pub const MAX_NAME: usize = 255;

/// The longest diagnostic description a `CommitError` may carry.
pub const MAX_DESC: usize = 256;

/// The largest number of declared compensators.
pub const MAX_COMPENSATORS: usize = 1024;

/// The client wire ops. The class is a range test on the code (§2.2).
pub const Op = enum(u8) {
    handshake = 0x00,
    handshake_result = 0x01,
    handshake_reverse = 0x02,
    handshake_reverse_result = 0x03,
    ping = 0x04,
    commit_ping = 0x05,
    busy = 0x06,
    close_conn = 0x07,

    create = 0x10,
    append = 0x11,
    overwrite = 0x12,
    close_session = 0x13,
    repeat = 0x14,
    pulse = 0x15,

    commit_create = 0x20,
    commit_append = 0x21,
    commit_overwrite = 0x22,
    commit_close = 0x23,
    commit_repeat = 0x24,
    commit_pulse = 0x25,

    compensation_delivery = 0x30,
    commit_compensation_delivery = 0x31,
};

/// The four op-code classes. Codes above `0x3F` have none.
pub const Class = enum { control, session, commit, compensation };

/// The class of `code`, or null when the code has no class. A code inside a
/// class range is a class member even when no op is assigned; `decode` rejects
/// the unassigned ones.
pub fn classOf(code: u8) ?Class {
    return switch (code) {
        0x00...0x0F => .control,
        0x10...0x1F => .session,
        0x20...0x2F => .commit,
        0x30...0x3F => .compensation,
        else => null,
    };
}

/// The one `u16` namespace of the protocol. Values are stable and never
/// reused; an unknown value is terminal and logged.
pub const Code = enum(u16) {
    internal = 0x0001,
    protocol_error = 0x0002,
    frame_too_large = 0x0003,
    bad_argument = 0x0004,
    version_mismatch = 0x0005,
    bad_greet = 0x0006,
    unsupported_compensator = 0x0007,
    no_index_available = 0x0008,
    ping_timeout_mismatch = 0x0009,
    pulse_timeout_mismatch = 0x000A,
    not_accepting = 0x000B,
    backpressured = 0x000C,
    consensus_refused = 0x000D,
    unknown_compensator = 0x000E,
    unknown_session = 0x000F,
    foreign_index = 0x0010,
    session_too_large = 0x0011,
};

/// What a code means to the connection that received it: whether the operation
/// may be retried and whether the frame closes the link.
pub const Info = struct {
    name: []const u8,
    repeatable: bool,
    closes: bool,
};

/// The classification of `code`, kept as data so the index and the front do
/// not scatter switches over indices.
pub fn codeInfo(code: Code) Info {
    return .{
        .name = @tagName(code),
        .repeatable = switch (code) {
            .no_index_available, .not_accepting, .backpressured => true,
            else => false,
        },
        .closes = switch (code) {
            .protocol_error,
            .frame_too_large,
            .version_mismatch,
            .bad_greet,
            .ping_timeout_mismatch,
            .pulse_timeout_mismatch,
            => true,
            else => false,
        },
    };
}

/// A protocol-level refusal: the numeric code and the diagnostic description.
/// The description is the tail of the frame: it has no length prefix and no
/// bytes may follow it.
pub const CommitError = struct {
    code: u16,
    desc: []const u8 = &.{},

    /// The known classification of the code, or null when the value is
    /// unknown.
    pub fn known(self: CommitError) ?Code {
        return intToCode(self.code);
    }

    /// Whether the operation may be repeated; an unknown code is terminal.
    pub fn repeatable(self: CommitError) bool {
        const code = self.known() orelse return false;
        return codeInfo(code).repeatable;
    }

    /// Whether the frame closes the connection; an unknown code does not.
    pub fn closes(self: CommitError) bool {
        const code = self.known() orelse return false;
        return codeInfo(code).closes;
    }
};

fn intToCode(value: u16) ?Code {
    return switch (value) {
        0x0001 => .internal,
        0x0002 => .protocol_error,
        0x0003 => .frame_too_large,
        0x0004 => .bad_argument,
        0x0005 => .version_mismatch,
        0x0006 => .bad_greet,
        0x0007 => .unsupported_compensator,
        0x0008 => .no_index_available,
        0x0009 => .ping_timeout_mismatch,
        0x000A => .pulse_timeout_mismatch,
        0x000B => .not_accepting,
        0x000C => .backpressured,
        0x000D => .consensus_refused,
        0x000E => .unknown_compensator,
        0x000F => .unknown_session,
        0x0010 => .foreign_index,
        0x0011 => .session_too_large,
        else => null,
    };
}

/// The client's own load estimate for a connection. `force` overrides the
/// three metrics until the next `Busy`.
pub const Force = enum(u8) { none = 0, green = 1, yellow = 2, red = 3 };

/// The `Busy` payload: three load fractions in `0..1` and the override.
pub const Metrics = struct {
    cpu: f32 = 0,
    io: f32 = 0,
    mem: f32 = 0,
    force: Force = .none,
};

/// The first delivery frame's metadata: the original session and how many
/// generation crossings it has behind it.
pub const Head = struct {
    original_id: u128,
    repeats: u64,
};

/// Which delivery frame this is: the head, or the continuation numbered by the
/// last confirmed sequence.
pub const DeliveryMeta = union(enum) {
    head: Head,
    seq_id: u64,
};

/// A borrowed, little-endian encoded `[]u16`: the `excluded` argument of the
/// handshake. Decoding cannot allocate, so the elements stay in wire order and
/// are read on demand.
pub const IndexSet = struct {
    raw: []const u8 = &.{},

    pub fn count(self: IndexSet) usize {
        return self.raw.len / 2;
    }

    pub fn at(self: IndexSet, i: usize) u16 {
        std.debug.assert(i < self.count());
        return binary.getScalar(u16, self.raw[i * 2 ..][0..2]) catch unreachable;
    }

    pub fn contains(self: IndexSet, id: u16) bool {
        for (0..self.count()) |i| {
            if (self.at(i) == id) return true;
        }
        return false;
    }

    /// Encodes `values` little-endian into `storage` and borrows the result.
    pub fn fromValues(storage: []u8, values: []const u16) Error!IndexSet {
        const needed = values.len * 2;
        if (storage.len < needed) return error.BufferTooSmall;
        for (values, 0..) |value, i| {
            _ = try binary.putScalar(storage[i * 2 ..][0..2], value);
        }
        return .{ .raw = storage[0..needed] };
    }
};

/// The direct greeting: the version, the indexes to skip, the one optional
/// compensator name and the client's own two timeouts.
pub const Handshake = struct {
    version: u16 = VERSION,
    excluded: IndexSet = .{},
    compensator: []const u8 = &.{},
    client_ping_timeout_s: u64 = 0,
    client_pulse_refresh_ms: u64 = 0,
};

/// The answer to the direct greeting: the chosen index, the total number of
/// indexes and the shard's two timeouts on success, or a refusal.
pub const HandshakeResult = struct {
    index_id: u16 = 0,
    num_indexes: u16 = 0,
    shard_ping_timeout_s: u64 = 0,
    shard_pulse_timeout_ms: u64 = 0,
    err: ?CommitError = null,
};

/// The reverse greeting: the requested name, the caller's index identity and
/// the caller's two timeouts.
pub const HandshakeReverse = struct {
    version: u16 = VERSION,
    compensator: []const u8 = &.{},
    index_id: u16 = 0,
    num_indexes: u16 = 0,
    shard_ping_timeout_s: u64 = 0,
    shard_pulse_timeout_ms: u64 = 0,
};

/// The answer to the reverse greeting: the confirmed name and the
/// compensator's own two timeouts on success, or a refusal.
pub const HandshakeReverseResult = struct {
    compensator: []const u8 = &.{},
    client_ping_timeout_s: u64 = 0,
    client_pulse_refresh_ms: u64 = 0,
    err: ?CommitError = null,
};

/// `0x10`: one name, one initial chunk and the correlation id the commit
/// echoes.
pub const Create = struct {
    correlation_id: u64,
    compensator: []const u8 = &.{},
    payload: []const u8 = &.{},
};

/// `0x11`: one chunk appended to the session's tail.
pub const Append = struct {
    session_id: u128,
    payload: []const u8 = &.{},
};

/// `0x12`: the stored bytes replaced by one chunk.
pub const Overwrite = struct {
    session_id: u128,
    payload: []const u8 = &.{},
};

/// `0x13`: the session removed with its chunks and left uncompensated.
pub const CloseSession = struct {
    session_id: u128,
};

/// `0x14`: the session parked until `timeout_secs` from the author's now.
pub const Repeat = struct {
    session_id: u128,
    timeout_secs: u64,
};

/// `0x15`: the session's liveness timer reset.
pub const Pulse = struct {
    session_id: u128,
};

/// `0x20`: the answer to `Create`, branching on the status byte.
pub const CommitCreate = struct {
    correlation_id: u64,
    session_id: u128 = 0,
    err: ?CommitError = null,
};

/// `0x21..=0x25`: the answer to a session operation, the optional error
/// closing the frame.
pub const CommitSession = struct {
    session_id: u128,
    err: ?CommitError = null,
};

/// `0x30`: one compensation frame, the metadata oneof, the final flag and the
/// stored bytes.
pub const CompensationDelivery = struct {
    session_id: u128,
    meta: DeliveryMeta,
    final: bool,
    payload: []const u8 = &.{},
};

/// `0x31`: the compensator's cumulative acknowledgement, the optional error
/// closing the frame.
pub const CommitCompensationDelivery = struct {
    session_id: u128,
    seq_id: u64,
    err: ?CommitError = null,
};

/// The arguments of every op, one variant per table entry, so that "every op
/// has a codec" is a loop over the enum fields.
pub const Args = union(enum) {
    handshake: Handshake,
    handshake_result: HandshakeResult,
    handshake_reverse: HandshakeReverse,
    handshake_reverse_result: HandshakeReverseResult,
    ping: void,
    commit_ping: void,
    busy: Metrics,
    close_conn: void,
    create: Create,
    append: Append,
    overwrite: Overwrite,
    close_session: CloseSession,
    repeat: Repeat,
    pulse: Pulse,
    commit_create: CommitCreate,
    commit_append: CommitSession,
    commit_overwrite: CommitSession,
    commit_close: CommitSession,
    commit_repeat: CommitSession,
    commit_pulse: CommitSession,
    compensation_delivery: CompensationDelivery,
    commit_compensation_delivery: CommitCompensationDelivery,
};

/// One parsed frame: the op and its borrowed arguments.
pub const Decoded = struct {
    op: Op,
    args: Args,
};

/// The codec's failures. The binary primitives contribute their four; the rest
/// name the client-protocol cases the primitives cannot.
pub const Error = binary.Error || error{
    UnknownOp,
    InvalidClass,
    InvalidBool,
    InvalidTag,
    InvalidDescription,
    BadFrameLength,
};

/// The protocol code a codec failure turns into, or null when the failure is
/// an encoder-side misuse rather than a wire defect.
pub fn protocolCode(err: anyerror) ?Code {
    return switch (err) {
        error.TruncatedInput,
        error.TrailingBytes,
        error.CorruptInput,
        error.UnknownOp,
        error.InvalidTag,
        error.InvalidBool,
        error.BadFrameLength,
        => .protocol_error,
        else => null,
    };
}

/// The op of an `op_code` byte.
pub fn opOf(code: u8) Error!Op {
    return switch (code) {
        0x00 => .handshake,
        0x01 => .handshake_result,
        0x02 => .handshake_reverse,
        0x03 => .handshake_reverse_result,
        0x04 => .ping,
        0x05 => .commit_ping,
        0x06 => .busy,
        0x07 => .close_conn,
        0x10 => .create,
        0x11 => .append,
        0x12 => .overwrite,
        0x13 => .close_session,
        0x14 => .repeat,
        0x15 => .pulse,
        0x20 => .commit_create,
        0x21 => .commit_append,
        0x22 => .commit_overwrite,
        0x23 => .commit_close,
        0x24 => .commit_repeat,
        0x25 => .commit_pulse,
        0x30 => .compensation_delivery,
        0x31 => .commit_compensation_delivery,
        else => error.UnknownOp,
    };
}

/// The args variant `op` must carry.
fn argsTagOf(op: Op) std.meta.Tag(Args) {
    return switch (op) {
        .handshake => .handshake,
        .handshake_result => .handshake_result,
        .handshake_reverse => .handshake_reverse,
        .handshake_reverse_result => .handshake_reverse_result,
        .ping => .ping,
        .commit_ping => .commit_ping,
        .busy => .busy,
        .close_conn => .close_conn,
        .create => .create,
        .append => .append,
        .overwrite => .overwrite,
        .close_session => .close_session,
        .repeat => .repeat,
        .pulse => .pulse,
        .commit_create => .commit_create,
        .commit_append => .commit_append,
        .commit_overwrite => .commit_overwrite,
        .commit_close => .commit_close,
        .commit_repeat => .commit_repeat,
        .commit_pulse => .commit_pulse,
        .compensation_delivery => .compensation_delivery,
        .commit_compensation_delivery => .commit_compensation_delivery,
    };
}

/// Writes `op` and its arguments as a frame body, without the length prefix.
pub fn encode(dst: []u8, op: Op, args: Args) Error!usize {
    try checkArgs(op, args);
    try validate(args);

    var w = binary.Writer.init(dst);
    try w.putScalar(@as(u8, @backingInt(op)));
    try writeArgs(&w, args);
    return w.pos;
}

/// Writes the length prefix, `op` and its arguments.
pub fn encodeFrame(dst: []u8, op: Op, args: Args) Error!usize {
    try checkArgs(op, args);
    try validate(args);

    const total = frameLen(op, args);
    if (total > FRAME_CAP) return error.BadFrameLength;
    if (dst.len < total) return error.BufferTooSmall;

    _ = try binary.putScalar(dst[0..FRAME_PREFIX], @as(u16, @intCast(total - FRAME_PREFIX)));
    var w = binary.Writer.init(dst[FRAME_PREFIX..]);
    try w.putScalar(@as(u8, @backingInt(op)));
    try writeArgs(&w, args);
    return total;
}

/// Parses one frame body: the bytes after the length prefix, so the first byte
/// is `op_code`.
pub fn decode(body: []const u8) Error!Decoded {
    var r = binary.Reader.init(body);
    const code = try r.getScalar(u8);
    const op = try opOf(code);
    const args = try decodeArgs(op, &r);
    try r.expectEnd();
    return .{ .op = op, .args = args };
}

/// The full frame length of `op` with `args`: the prefix, the op byte and the
/// arguments.
pub fn frameLen(op: Op, args: Args) usize {
    _ = op;
    return FRAME_PREFIX + 1 + argLen(args);
}

/// The largest payload that keeps the frame within `FRAME_CAP`, solved against
/// the actual argument widths and the payload's own varint prefix. Ops that
/// carry no payload answer zero.
pub fn payloadMax(op: Op, args: Args) usize {
    _ = op;
    if (payloadOf(args) == null) return 0;

    const fixed = fixedLen(args);
    if (fixed + FRAME_PREFIX + 1 >= FRAME_CAP) return 0;

    const room = FRAME_CAP - FRAME_PREFIX - 1 - fixed;
    var max = room;
    while (max + binary.uvarintLen(max) > room) max -= 1;
    return max;
}

/// Reads the two-byte length prefix. Returns null when fewer than two bytes
/// have landed; a length of zero or above 4094, and a one-byte frame of an op
/// that has arguments, are `BadFrameLength`.
pub fn readFramePrefix(src: []const u8) Error!?u16 {
    if (src.len < FRAME_PREFIX) return null;

    const length = try binary.getScalar(u16, src[0..FRAME_PREFIX]);
    if (length == 0 or length > FRAME_CAP - FRAME_PREFIX) return error.BadFrameLength;

    if (length == 1) {
        if (src.len < FRAME_PREFIX + 1) return null;
        switch (src[FRAME_PREFIX]) {
            @backingInt(Op.ping), @backingInt(Op.commit_ping), @backingInt(Op.close_conn) => {},
            else => return error.BadFrameLength,
        }
    }

    return length;
}

fn checkArgs(op: Op, args: Args) Error!void {
    if (std.meta.activeTag(args) != argsTagOf(op)) return error.InvalidClass;
}

fn validate(args: Args) Error!void {
    switch (args) {
        .handshake => |v| if (v.excluded.raw.len % 2 != 0) return error.CorruptInput,
        .handshake_result => |v| try validateOptional(v.err),
        .handshake_reverse_result => |v| try validateOptional(v.err),
        .commit_create => |v| try validateOptional(v.err),
        .commit_append, .commit_overwrite, .commit_close, .commit_repeat, .commit_pulse => |v| try validateOptional(v.err),
        .commit_compensation_delivery => |v| try validateOptional(v.err),
        else => {},
    }
}

fn validateOptional(err: ?CommitError) Error!void {
    if (err) |e| {
        if (e.desc.len > MAX_DESC) return error.InvalidDescription;
    }
}

/// An argument-size counter with the same surface as `binary.Writer`, so the
/// one `writeArgs` sizes and writes.
const Counter = struct {
    pos: usize = 0,

    fn putScalar(self: *Counter, value: anytype) Error!void {
        self.pos += @bitSizeOf(@TypeOf(value)) / 8;
    }

    fn putU128(self: *Counter, value: u128) Error!void {
        _ = value;
        self.pos += 16;
    }

    fn putUvarint(self: *Counter, value: u64) Error!void {
        self.pos += binary.uvarintLen(value);
    }

    fn putBytes(self: *Counter, bytes: []const u8) Error!void {
        self.pos += binary.uvarintLen(bytes.len) + bytes.len;
    }

    fn put(self: *Counter, bytes: []const u8) Error!void {
        self.pos += bytes.len;
    }
};

fn argLen(args: Args) usize {
    var c = Counter{};
    writeArgs(&c, args) catch unreachable;
    return c.pos;
}

fn fixedLen(args: Args) usize {
    const payload = payloadOf(args) orelse return 0;
    return argLen(args) - binary.uvarintLen(payload.len) - payload.len;
}

fn payloadOf(args: Args) ?[]const u8 {
    return switch (args) {
        .create => |v| v.payload,
        .append => |v| v.payload,
        .overwrite => |v| v.payload,
        .compensation_delivery => |v| v.payload,
        else => null,
    };
}

fn writeArgs(w: anytype, args: Args) Error!void {
    switch (args) {
        .handshake => |v| {
            try w.putScalar(v.version);
            try w.putUvarint(@intCast(v.excluded.count()));
            try w.put(v.excluded.raw);
            try w.putBytes(v.compensator);
            try w.putUvarint(v.client_ping_timeout_s);
            try w.putUvarint(v.client_pulse_refresh_ms);
        },
        .handshake_result => |v| {
            if (v.err) |e| {
                try w.putScalar(@as(u8, 1));
                try writeCommitError(w, e);
            } else {
                try w.putScalar(@as(u8, 0));
                try w.putScalar(v.index_id);
                try w.putScalar(v.num_indexes);
                try w.putUvarint(v.shard_ping_timeout_s);
                try w.putUvarint(v.shard_pulse_timeout_ms);
            }
        },
        .handshake_reverse => |v| {
            try w.putScalar(v.version);
            try w.putBytes(v.compensator);
            try w.putScalar(v.index_id);
            try w.putScalar(v.num_indexes);
            try w.putUvarint(v.shard_ping_timeout_s);
            try w.putUvarint(v.shard_pulse_timeout_ms);
        },
        .handshake_reverse_result => |v| {
            if (v.err) |e| {
                try w.putScalar(@as(u8, 1));
                try writeCommitError(w, e);
            } else {
                try w.putScalar(@as(u8, 0));
                try w.putBytes(v.compensator);
                try w.putUvarint(v.client_ping_timeout_s);
                try w.putUvarint(v.client_pulse_refresh_ms);
            }
        },
        .ping, .commit_ping, .close_conn => {},
        .busy => |v| {
            try w.putScalar(@as(u32, @bitCast(v.cpu)));
            try w.putScalar(@as(u32, @bitCast(v.io)));
            try w.putScalar(@as(u32, @bitCast(v.mem)));
            try w.putScalar(@as(u8, @backingInt(v.force)));
        },
        .create => |v| {
            try w.putScalar(v.correlation_id);
            try w.putBytes(v.compensator);
            try w.putBytes(v.payload);
        },
        .append => |v| {
            try w.putU128(v.session_id);
            try w.putBytes(v.payload);
        },
        .overwrite => |v| {
            try w.putU128(v.session_id);
            try w.putBytes(v.payload);
        },
        .close_session => |v| try w.putU128(v.session_id),
        .repeat => |v| {
            try w.putU128(v.session_id);
            try w.putUvarint(v.timeout_secs);
        },
        .pulse => |v| try w.putU128(v.session_id),
        .commit_create => |v| {
            try w.putScalar(v.correlation_id);
            if (v.err) |e| {
                try w.putScalar(@as(u8, 1));
                try writeCommitError(w, e);
            } else {
                try w.putScalar(@as(u8, 0));
                try w.putU128(v.session_id);
            }
        },
        .commit_append, .commit_overwrite, .commit_close, .commit_repeat, .commit_pulse => |v| {
            try w.putU128(v.session_id);
            if (v.err) |e| try writeCommitError(w, e);
        },
        .compensation_delivery => |v| {
            try w.putU128(v.session_id);
            switch (v.meta) {
                .head => |h| {
                    try w.putScalar(@as(u8, 0));
                    try w.putU128(h.original_id);
                    try w.putUvarint(h.repeats);
                },
                .seq_id => |s| {
                    try w.putScalar(@as(u8, 1));
                    try w.putUvarint(s);
                },
            }
            try w.putScalar(@as(u8, @intFromBool(v.final)));
            try w.putBytes(v.payload);
        },
        .commit_compensation_delivery => |v| {
            try w.putU128(v.session_id);
            try w.putUvarint(v.seq_id);
            if (v.err) |e| try writeCommitError(w, e);
        },
    }
}

fn writeCommitError(w: anytype, err: CommitError) Error!void {
    try w.putScalar(err.code);
    try w.put(err.desc);
}

fn decodeArgs(op: Op, r: *binary.Reader) Error!Args {
    return switch (op) {
        .handshake => blk: {
            const version = try r.getScalar(u16);
            const count = try r.getUvarint();
            const n = std.math.cast(usize, count) orelse return error.CorruptInput;
            if (n > r.rest().len / 2) return error.TruncatedInput;
            const excluded = try r.take(n * 2);
            const compensator = try r.getBytes();
            const ping = try r.getUvarint();
            const pulse = try r.getUvarint();
            break :blk .{ .handshake = .{
                .version = version,
                .excluded = .{ .raw = excluded },
                .compensator = compensator,
                .client_ping_timeout_s = ping,
                .client_pulse_refresh_ms = pulse,
            } };
        },
        .handshake_result => blk: {
            const status = try r.getScalar(u8);
            switch (status) {
                0 => {
                    const index_id = try r.getScalar(u16);
                    const num_indexes = try r.getScalar(u16);
                    const ping = try r.getUvarint();
                    const pulse = try r.getUvarint();
                    break :blk .{ .handshake_result = .{
                        .index_id = index_id,
                        .num_indexes = num_indexes,
                        .shard_ping_timeout_s = ping,
                        .shard_pulse_timeout_ms = pulse,
                    } };
                },
                1 => break :blk .{ .handshake_result = .{ .err = try getCommitError(r) } },
                else => return error.InvalidTag,
            }
        },
        .handshake_reverse => blk: {
            const version = try r.getScalar(u16);
            const compensator = try r.getBytes();
            const index_id = try r.getScalar(u16);
            const num_indexes = try r.getScalar(u16);
            const ping = try r.getUvarint();
            const pulse = try r.getUvarint();
            break :blk .{ .handshake_reverse = .{
                .version = version,
                .compensator = compensator,
                .index_id = index_id,
                .num_indexes = num_indexes,
                .shard_ping_timeout_s = ping,
                .shard_pulse_timeout_ms = pulse,
            } };
        },
        .handshake_reverse_result => blk: {
            const status = try r.getScalar(u8);
            switch (status) {
                0 => {
                    const compensator = try r.getBytes();
                    const ping = try r.getUvarint();
                    const pulse = try r.getUvarint();
                    break :blk .{ .handshake_reverse_result = .{
                        .compensator = compensator,
                        .client_ping_timeout_s = ping,
                        .client_pulse_refresh_ms = pulse,
                    } };
                },
                1 => break :blk .{ .handshake_reverse_result = .{ .err = try getCommitError(r) } },
                else => return error.InvalidTag,
            }
        },
        .ping => .{ .ping = {} },
        .commit_ping => .{ .commit_ping = {} },
        .busy => blk: {
            const cpu = @as(f32, @bitCast(try r.getScalar(u32)));
            const io = @as(f32, @bitCast(try r.getScalar(u32)));
            const mem = @as(f32, @bitCast(try r.getScalar(u32)));
            const force = switch (try r.getScalar(u8)) {
                0 => Force.none,
                1 => Force.green,
                2 => Force.yellow,
                3 => Force.red,
                else => return error.InvalidTag,
            };
            break :blk .{ .busy = .{ .cpu = cpu, .io = io, .mem = mem, .force = force } };
        },
        .close_conn => .{ .close_conn = {} },
        .create => blk: {
            const correlation_id = try r.getScalar(u64);
            const compensator = try r.getBytes();
            const payload = try r.getBytes();
            break :blk .{ .create = .{
                .correlation_id = correlation_id,
                .compensator = compensator,
                .payload = payload,
            } };
        },
        .append => blk: {
            const session_id = try r.getU128();
            const payload = try r.getBytes();
            break :blk .{ .append = .{ .session_id = session_id, .payload = payload } };
        },
        .overwrite => blk: {
            const session_id = try r.getU128();
            const payload = try r.getBytes();
            break :blk .{ .overwrite = .{ .session_id = session_id, .payload = payload } };
        },
        .close_session => .{ .close_session = .{ .session_id = try r.getU128() } },
        .repeat => blk: {
            const session_id = try r.getU128();
            const timeout_secs = try r.getUvarint();
            break :blk .{ .repeat = .{ .session_id = session_id, .timeout_secs = timeout_secs } };
        },
        .pulse => .{ .pulse = .{ .session_id = try r.getU128() } },
        .commit_create => blk: {
            const correlation_id = try r.getScalar(u64);
            const status = try r.getScalar(u8);
            switch (status) {
                0 => break :blk .{ .commit_create = .{
                    .correlation_id = correlation_id,
                    .session_id = try r.getU128(),
                } },
                1 => break :blk .{ .commit_create = .{
                    .correlation_id = correlation_id,
                    .err = try getCommitError(r),
                } },
                else => return error.InvalidTag,
            }
        },
        .commit_append => .{ .commit_append = try getCommitSession(r) },
        .commit_overwrite => .{ .commit_overwrite = try getCommitSession(r) },
        .commit_close => .{ .commit_close = try getCommitSession(r) },
        .commit_repeat => .{ .commit_repeat = try getCommitSession(r) },
        .commit_pulse => .{ .commit_pulse = try getCommitSession(r) },
        .compensation_delivery => blk: {
            const session_id = try r.getU128();
            const tag = try r.getScalar(u8);
            const meta: DeliveryMeta = switch (tag) {
                0 => .{ .head = .{ .original_id = try r.getU128(), .repeats = try r.getUvarint() } },
                1 => .{ .seq_id = try r.getUvarint() },
                else => return error.InvalidTag,
            };
            const final = try getBool(r);
            const payload = try r.getBytes();
            break :blk .{ .compensation_delivery = .{
                .session_id = session_id,
                .meta = meta,
                .final = final,
                .payload = payload,
            } };
        },
        .commit_compensation_delivery => blk: {
            const session_id = try r.getU128();
            const seq_id = try r.getUvarint();
            break :blk .{ .commit_compensation_delivery = .{
                .session_id = session_id,
                .seq_id = seq_id,
                .err = try getOptionalCommitError(r),
            } };
        },
    };
}

fn getCommitSession(r: *binary.Reader) Error!CommitSession {
    return .{
        .session_id = try r.getU128(),
        .err = try getOptionalCommitError(r),
    };
}

fn getBool(r: *binary.Reader) Error!bool {
    return switch (try r.getScalar(u8)) {
        0 => false,
        1 => true,
        else => error.InvalidBool,
    };
}

fn getCommitError(r: *binary.Reader) Error!CommitError {
    const err = (try getOptionalCommitError(r)) orelse return error.TruncatedInput;
    return err;
}

fn getOptionalCommitError(r: *binary.Reader) Error!?CommitError {
    const rest = r.rest();
    if (rest.len == 0) return null;
    if (rest.len < 2) return error.TruncatedInput;

    const code = try r.getScalar(u16);
    const desc = r.rest();
    if (desc.len > MAX_DESC) return error.InvalidDescription;
    r.pos = r.src.len;
    return .{ .code = code, .desc = desc };
}

/// The scripted client: a fixed list of requests in memory plus the last reply
/// it parsed. It knows nothing about time, sockets or retries; tests hand it
/// the server's bytes and read back the frames it would send.
pub const Scripted = struct {
    pub const Step = struct {
        op: Op,
        args: Args,
    };

    steps: []const Step,
    cursor: usize = 0,
    replies: usize = 0,
    last_op: ?Op = null,
    last_args: ?Args = null,
    carry: [FRAME_CAP + FRAME_PREFIX]u8 = undefined,
    carry_len: usize = 0,
    last_body: [FRAME_CAP]u8 = undefined,

    pub fn init(steps: []const Step) Scripted {
        return .{ .steps = steps };
    }

    /// Parses every complete reply in `input` (carrying a partial frame over to
    /// the next call) and writes the next scripted request into `out`.
    pub fn feed(self: *Scripted, input: []const u8, out: []u8) Error!usize {
        var pos: usize = 0;
        while (true) {
            if (self.carry_len != 0) {
                if (try frameOf(self.carry[0..self.carry_len])) |frame| {
                    try self.record(self.carry[FRAME_PREFIX..frame]);
                    std.mem.copyForwards(u8, self.carry[0 .. self.carry_len - frame], self.carry[frame..self.carry_len]);
                    self.carry_len -= frame;
                    continue;
                }

                const room = self.carry.len - self.carry_len;
                if (room == 0) break;
                const take = @min(room, input.len - pos);
                if (take == 0) break;
                @memcpy(self.carry[self.carry_len..][0..take], input[pos..][0..take]);
                self.carry_len += take;
                pos += take;
                continue;
            }

            if (try frameOf(input[pos..])) |frame| {
                try self.record(input[pos + FRAME_PREFIX .. pos + frame]);
                pos += frame;
                continue;
            }

            const rest = input.len - pos;
            if (rest > self.carry.len) return error.BadFrameLength;
            @memcpy(self.carry[0..rest], input[pos..]);
            self.carry_len = rest;
            break;
        }

        return (try self.next(out)) orelse 0;
    }

    /// Encodes the next scripted request, or null when the script is spent.
    pub fn next(self: *Scripted, out: []u8) Error!?usize {
        if (self.cursor >= self.steps.len) return null;
        const step = self.steps[self.cursor];
        self.cursor += 1;
        return try encodeFrame(out, step.op, step.args);
    }

    fn frameOf(bytes: []const u8) Error!?usize {
        const length = try readFramePrefix(bytes) orelse return null;
        const total = FRAME_PREFIX + @as(usize, length);
        if (bytes.len < total) return null;
        return total;
    }

    fn record(self: *Scripted, body: []const u8) Error!void {
        if (body.len > self.last_body.len) return error.BadFrameLength;
        @memcpy(self.last_body[0..body.len], body);

        const decoded = try decode(self.last_body[0..body.len]);
        self.last_op = decoded.op;
        self.last_args = decoded.args;
        self.replies += 1;
    }
};

fn roundtrip(storage: []u8, op: Op, args: Args) !Decoded {
    const len = try encodeFrame(storage, op, args);
    const declared = try readFramePrefix(storage[0..len]);
    try std.testing.expectEqual(@as(?u16, @intCast(len - FRAME_PREFIX)), declared);
    return decode(storage[FRAME_PREFIX..len]);
}

fn sampleArgs(op: Op, excluded_storage: *[4]u8) Error!Args {
    return switch (op) {
        .handshake => .{ .handshake = .{
            .version = VERSION,
            .excluded = try IndexSet.fromValues(excluded_storage, &.{ 0, 1 }),
            .compensator = "svc",
            .client_ping_timeout_s = 4,
            .client_pulse_refresh_ms = 1800,
        } },
        .handshake_result => .{ .handshake_result = .{
            .index_id = 1,
            .num_indexes = 3,
            .shard_ping_timeout_s = 10,
            .shard_pulse_timeout_ms = 4000,
        } },
        .handshake_reverse => .{ .handshake_reverse = .{
            .version = VERSION,
            .compensator = "svc",
            .index_id = 1,
            .num_indexes = 3,
            .shard_ping_timeout_s = 10,
            .shard_pulse_timeout_ms = 4000,
        } },
        .handshake_reverse_result => .{ .handshake_reverse_result = .{
            .compensator = "svc",
            .client_ping_timeout_s = 4,
            .client_pulse_refresh_ms = 1800,
        } },
        .ping => .{ .ping = {} },
        .commit_ping => .{ .commit_ping = {} },
        .busy => .{ .busy = .{ .cpu = 0.5, .io = 0.25, .mem = 0.75, .force = .yellow } },
        .close_conn => .{ .close_conn = {} },
        .create => .{ .create = .{ .correlation_id = 7, .compensator = "svc", .payload = "abc" } },
        .append => .{ .append = .{ .session_id = 5, .payload = "abc" } },
        .overwrite => .{ .overwrite = .{ .session_id = 5, .payload = "abc" } },
        .close_session => .{ .close_session = .{ .session_id = 5 } },
        .repeat => .{ .repeat = .{ .session_id = 5, .timeout_secs = 9 } },
        .pulse => .{ .pulse = .{ .session_id = 5 } },
        .commit_create => .{ .commit_create = .{ .correlation_id = 7, .session_id = 5 } },
        .commit_append => .{ .commit_append = .{ .session_id = 5 } },
        .commit_overwrite => .{ .commit_overwrite = .{ .session_id = 5 } },
        .commit_close => .{ .commit_close = .{ .session_id = 5 } },
        .commit_repeat => .{ .commit_repeat = .{ .session_id = 5 } },
        .commit_pulse => .{ .commit_pulse = .{ .session_id = 5 } },
        .compensation_delivery => .{ .compensation_delivery = .{
            .session_id = 5,
            .meta = .{ .head = .{ .original_id = 3, .repeats = 2 } },
            .final = true,
            .payload = "abc",
        } },
        .commit_compensation_delivery => .{ .commit_compensation_delivery = .{
            .session_id = 5,
            .seq_id = 2,
        } },
    };
}

test "every op code has a class and a codec" {
    var storage: [FRAME_CAP]u8 = undefined;
    var excluded_storage: [4]u8 = undefined;

    for (0..256) |code| {
        const expected: ?Class = if (code <= 0x3F) classOf(@intCast(code)) else null;
        try std.testing.expectEqual(expected, classOf(@intCast(code)));
    }

    inline for (@typeInfo(Op).@"enum".field_values) |value| {
        const op: Op = @fromBackingInt(@intCast(value));
        try std.testing.expect(classOf(@intCast(value)) != null);

        const args = try sampleArgs(op, &excluded_storage);
        const decoded = try roundtrip(&storage, op, args);
        try std.testing.expectEqual(op, decoded.op);
        try std.testing.expectEqual(std.meta.activeTag(args), std.meta.activeTag(decoded.args));
    }
}

test "a code outside the four classes is unknown" {
    try std.testing.expectEqual(@as(?Class, null), classOf(0x40));
    try std.testing.expectEqual(@as(?Class, null), classOf(0xFF));
    try std.testing.expectEqual(@as(?Class, .control), classOf(0x00));
    try std.testing.expectEqual(@as(?Class, .session), classOf(0x1F));
    try std.testing.expectEqual(@as(?Class, .commit), classOf(0x2F));
    try std.testing.expectEqual(@as(?Class, .compensation), classOf(0x3F));
}

test "the wire table roundtrips every op" {
    var frame: [FRAME_CAP]u8 = undefined;
    var excluded_storage: [4]u8 = undefined;
    var name: [MAX_NAME]u8 = @splat('n');
    var payload: [FRAME_CAP]u8 = @splat('p');

    const handshake = Args{ .handshake = .{
        .version = VERSION,
        .excluded = try IndexSet.fromValues(&excluded_storage, &.{ 0, std.math.maxInt(u16) }),
        .compensator = &name,
        .client_ping_timeout_s = 0,
        .client_pulse_refresh_ms = std.math.maxInt(u64),
    } };
    const got_handshake = try roundtrip(&frame, .handshake, handshake);
    try std.testing.expectEqual(VERSION, got_handshake.args.handshake.version);
    try std.testing.expectEqual(@as(usize, 2), got_handshake.args.handshake.excluded.count());
    try std.testing.expectEqual(@as(u16, 0), got_handshake.args.handshake.excluded.at(0));
    try std.testing.expectEqual(std.math.maxInt(u16), got_handshake.args.handshake.excluded.at(1));
    try std.testing.expectEqualStrings(&name, got_handshake.args.handshake.compensator);
    try std.testing.expectEqual(@as(u64, 0), got_handshake.args.handshake.client_ping_timeout_s);
    try std.testing.expectEqual(std.math.maxInt(u64), got_handshake.args.handshake.client_pulse_refresh_ms);

    const create = Args{ .create = .{
        .correlation_id = std.math.maxInt(u64),
        .compensator = &name,
        .payload = &.{},
    } };
    const got_create = try roundtrip(&frame, .create, create);
    try std.testing.expectEqual(std.math.maxInt(u64), got_create.args.create.correlation_id);
    try std.testing.expectEqual(@as(usize, 0), got_create.args.create.payload.len);
    try std.testing.expectEqualStrings(&name, got_create.args.create.compensator);

    const bare_create = Args{ .create = .{ .correlation_id = 0, .compensator = &.{}, .payload = &.{} } };
    const got_bare = try roundtrip(&frame, .create, bare_create);
    try std.testing.expectEqual(@as(usize, 0), got_bare.args.create.compensator.len);
    try std.testing.expectEqual(@as(usize, 0), got_bare.args.create.payload.len);

    const append = Args{ .append = .{
        .session_id = std.math.maxInt(u128),
        .payload = payload[0..payloadMax(.append, .{ .append = .{ .session_id = 0 } })],
    } };
    try std.testing.expectEqual(FRAME_CAP, frameLen(.append, append));
    const got_append = try roundtrip(&frame, .append, append);
    try std.testing.expectEqual(std.math.maxInt(u128), got_append.args.append.session_id);
    try std.testing.expectEqual(append.append.payload.len, got_append.args.append.payload.len);

    const overwrite = Args{ .overwrite = .{ .session_id = 0, .payload = payload[0..payloadMax(.overwrite, .{ .overwrite = .{ .session_id = 0 } })] } };
    try std.testing.expectEqual(FRAME_CAP, frameLen(.overwrite, overwrite));
    _ = try roundtrip(&frame, .overwrite, overwrite);

    const head_zero = Args{ .compensation_delivery = .{
        .session_id = std.math.maxInt(u128),
        .meta = .{ .head = .{ .original_id = 0, .repeats = 0 } },
        .final = false,
        .payload = &.{},
    } };
    const got_head = try roundtrip(&frame, .compensation_delivery, head_zero);
    try std.testing.expectEqual(@as(u64, 0), got_head.args.compensation_delivery.meta.head.repeats);
    try std.testing.expectEqual(false, got_head.args.compensation_delivery.final);

    const head_max = Args{ .compensation_delivery = .{
        .session_id = 0,
        .meta = .{ .head = .{ .original_id = std.math.maxInt(u128), .repeats = 16384 } },
        .final = true,
        .payload = &.{},
    } };
    const got_head_max = try roundtrip(&frame, .compensation_delivery, head_max);
    try std.testing.expectEqual(@as(u64, 16384), got_head_max.args.compensation_delivery.meta.head.repeats);
    try std.testing.expectEqual(std.math.maxInt(u128), got_head_max.args.compensation_delivery.meta.head.original_id);

    const seq_zero = Args{ .compensation_delivery = .{
        .session_id = 1,
        .meta = .{ .seq_id = 0 },
        .final = true,
        .payload = payload[0..payloadMax(.compensation_delivery, .{ .compensation_delivery = .{
            .session_id = 0,
            .meta = .{ .seq_id = 0 },
            .final = false,
        } })],
    } };
    const got_seq = try roundtrip(&frame, .compensation_delivery, seq_zero);
    try std.testing.expectEqual(@as(u64, 0), got_seq.args.compensation_delivery.meta.seq_id);

    const seq_max = Args{ .compensation_delivery = .{
        .session_id = 0,
        .meta = .{ .seq_id = std.math.maxInt(u32) },
        .final = true,
        .payload = &.{},
    } };
    const got_seq_max = try roundtrip(&frame, .compensation_delivery, seq_max);
    try std.testing.expectEqual(std.math.maxInt(u32), got_seq_max.args.compensation_delivery.meta.seq_id);
}

test "a bool is only zero or one" {
    var frame: [FRAME_CAP]u8 = undefined;
    const args = Args{ .compensation_delivery = .{
        .session_id = 1,
        .meta = .{ .head = .{ .original_id = 2, .repeats = 0 } },
        .final = true,
        .payload = &.{},
    } };

    const len = try encodeFrame(&frame, .compensation_delivery, args);
    const final_pos = FRAME_PREFIX + 1 + 16 + 1 + 16 + 1;
    try std.testing.expectEqual(@as(u8, 1), frame[final_pos]);

    frame[final_pos] = 2;
    try std.testing.expectError(error.InvalidBool, decode(frame[FRAME_PREFIX..len]));

    frame[final_pos] = 0;
    const got = try decode(frame[FRAME_PREFIX..len]);
    try std.testing.expectEqual(false, got.args.compensation_delivery.final);
}

test "the optional commit error is the tail of the frame" {
    var body: [FRAME_CAP]u8 = undefined;

    const none_len = try encode(&body, .commit_append, .{ .commit_append = .{ .session_id = 9 } });
    const none = try decode(body[0..none_len]);
    try std.testing.expectEqual(@as(u128, 9), none.args.commit_append.session_id);
    try std.testing.expectEqual(@as(?CommitError, null), none.args.commit_append.err);

    var one: [FRAME_CAP]u8 = undefined;
    @memcpy(one[0..none_len], body[0..none_len]);
    one[none_len] = 0x01;
    try std.testing.expectError(error.TruncatedInput, decode(one[0 .. none_len + 1]));

    var two: [FRAME_CAP]u8 = undefined;
    @memcpy(two[0..none_len], body[0..none_len]);
    _ = try binary.putScalar(two[none_len..][0..2], @as(u16, 0x0004));
    const with_error = try decode(two[0 .. none_len + 2]);
    try std.testing.expectEqual(@as(u16, 0x0004), with_error.args.commit_append.err.?.code);
    try std.testing.expectEqual(@as(usize, 0), with_error.args.commit_append.err.?.desc.len);

    var tail: [2 + 255]u8 = undefined;
    _ = try binary.putScalar(tail[0..2], @as(u16, 0x0001));
    @memset(tail[2..], 'd');
    var long: [FRAME_CAP]u8 = undefined;
    @memcpy(long[0..none_len], body[0..none_len]);
    @memcpy(long[none_len..][0..tail.len], &tail);
    const long_err = (try decode(long[0 .. none_len + tail.len])).args.commit_append.err.?;
    try std.testing.expectEqual(@as(usize, 255), long_err.desc.len);

    var over: [2 + 257]u8 = undefined;
    _ = try binary.putScalar(over[0..2], @as(u16, 0x0001));
    @memset(over[2..], 'd');
    var too_long: [FRAME_CAP]u8 = undefined;
    @memcpy(too_long[0..none_len], body[0..none_len]);
    @memcpy(too_long[none_len..][0..over.len], &over);
    try std.testing.expectError(error.InvalidDescription, decode(too_long[0 .. none_len + over.len]));
}

test "a description longer than 256 bytes is refused" {
    var body: [FRAME_CAP]u8 = undefined;
    var desc: [MAX_DESC + 1]u8 = @splat('d');

    try std.testing.expectError(error.InvalidDescription, encode(&body, .commit_close, .{
        .commit_close = .{ .session_id = 1, .err = .{ .code = 0x0001, .desc = &desc } },
    }));

    var at_limit: [MAX_DESC]u8 = @splat('d');
    const len = try encode(&body, .commit_close, .{
        .commit_close = .{ .session_id = 1, .err = .{ .code = 0x0001, .desc = &at_limit } },
    });
    const got = try decode(body[0..len]);
    try std.testing.expectEqual(@as(usize, MAX_DESC), got.args.commit_close.err.?.desc.len);
}

test "a frame length of zero or above 4094 is refused" {
    try std.testing.expectError(error.BadFrameLength, readFramePrefix(&.{ 0x00, 0x00, 0x04 }));
    try std.testing.expectError(error.BadFrameLength, readFramePrefix(&.{ 0xFF, 0x0F, 0x04 }));
    try std.testing.expectError(error.BadFrameLength, readFramePrefix(&.{ 0xFF, 0xFF, 0x04 }));

    try std.testing.expectEqual(@as(?u16, 4094), try readFramePrefix(&.{ 0xFE, 0x0F }));
    try std.testing.expectEqual(@as(?u16, null), try readFramePrefix(&.{0xFE}));
    try std.testing.expectEqual(@as(?u16, null), try readFramePrefix(&.{}));
}

test "a one-byte frame is only legal for argument-free ops" {
    try std.testing.expectEqual(@as(?u16, 1), try readFramePrefix(&.{ 0x01, 0x00, 0x04 }));
    try std.testing.expectEqual(@as(?u16, 1), try readFramePrefix(&.{ 0x01, 0x00, 0x05 }));
    try std.testing.expectEqual(@as(?u16, 1), try readFramePrefix(&.{ 0x01, 0x00, 0x07 }));

    try std.testing.expectError(error.BadFrameLength, readFramePrefix(&.{ 0x01, 0x00, 0x10 }));
    try std.testing.expectError(error.BadFrameLength, readFramePrefix(&.{ 0x01, 0x00, 0x00 }));
    try std.testing.expectError(error.BadFrameLength, readFramePrefix(&.{ 0x01, 0x00, 0x40 }));
    try std.testing.expectEqual(@as(?u16, null), try readFramePrefix(&.{ 0x01, 0x00 }));
}

test "payloadMax keeps every frame within the cap" {
    var frame: [FRAME_CAP]u8 = undefined;
    var name: [MAX_NAME]u8 = @splat('n');
    var payload: [FRAME_CAP]u8 = @splat('p');

    const create_max = payloadMax(.create, .{ .create = .{ .correlation_id = 0, .compensator = &name } });
    try std.testing.expectEqual(@as(usize, 3826), create_max);
    const create = Args{ .create = .{ .correlation_id = 0, .compensator = &name, .payload = payload[0..create_max] } };
    try std.testing.expectEqual(FRAME_CAP, frameLen(.create, create));
    try std.testing.expectEqual(FRAME_CAP, try encodeFrame(&frame, .create, create));
    try std.testing.expectEqual(create_max, payloadMax(.create, create));
    try std.testing.expectError(error.BadFrameLength, encodeFrame(&frame, .create, .{
        .create = .{ .correlation_id = 0, .compensator = &name, .payload = payload[0 .. create_max + 1] },
    }));

    const append_max = payloadMax(.append, .{ .append = .{ .session_id = 0 } });
    try std.testing.expectEqual(@as(usize, 4075), append_max);
    const bare_create = Args{ .create = .{ .correlation_id = 0, .compensator = &.{}, .payload = &.{} } };
    const got_bare = try roundtrip(&frame, .create, bare_create);
    try std.testing.expectEqual(@as(usize, 0), got_bare.args.create.compensator.len);
    try std.testing.expectEqual(@as(usize, 0), got_bare.args.create.payload.len);

    const append = Args{ .append = .{ .session_id = 0, .payload = payload[0..append_max] } };
    try std.testing.expectEqual(FRAME_CAP, try encodeFrame(&frame, .append, append));

    const overwrite_max = payloadMax(.overwrite, .{ .overwrite = .{ .session_id = 0 } });
    try std.testing.expectEqual(@as(usize, 4075), overwrite_max);
    try std.testing.expectEqual(FRAME_CAP, try encodeFrame(&frame, .overwrite, .{
        .overwrite = .{ .session_id = 0, .payload = payload[0..overwrite_max] },
    }));

    const head_max = payloadMax(.compensation_delivery, .{ .compensation_delivery = .{
        .session_id = 0,
        .meta = .{ .head = .{ .original_id = 0, .repeats = 16383 } },
        .final = false,
    } });
    try std.testing.expectEqual(@as(usize, 4055), head_max);
    try std.testing.expectEqual(FRAME_CAP, try encodeFrame(&frame, .compensation_delivery, .{
        .compensation_delivery = .{
            .session_id = 0,
            .meta = .{ .head = .{ .original_id = 0, .repeats = 16383 } },
            .final = true,
            .payload = payload[0..head_max],
        },
    }));

    const seq_max = payloadMax(.compensation_delivery, .{ .compensation_delivery = .{
        .session_id = 0,
        .meta = .{ .seq_id = 16383 },
        .final = false,
    } });
    try std.testing.expectEqual(@as(usize, 4071), seq_max);
    try std.testing.expectEqual(FRAME_CAP, try encodeFrame(&frame, .compensation_delivery, .{
        .compensation_delivery = .{
            .session_id = 0,
            .meta = .{ .seq_id = 16383 },
            .final = true,
            .payload = payload[0..seq_max],
        },
    }));

    try std.testing.expectEqual(@as(usize, 0), payloadMax(.ping, .{ .ping = {} }));
}

test "commit_create branches on its status byte" {
    var frame: [FRAME_CAP]u8 = undefined;

    const ok = try roundtrip(&frame, .commit_create, .{ .commit_create = .{ .correlation_id = 7, .session_id = 11 } });
    try std.testing.expectEqual(@as(u64, 7), ok.args.commit_create.correlation_id);
    try std.testing.expectEqual(@as(u128, 11), ok.args.commit_create.session_id);
    try std.testing.expectEqual(@as(?CommitError, null), ok.args.commit_create.err);

    const refused = try roundtrip(&frame, .commit_create, .{
        .commit_create = .{ .correlation_id = 7, .err = .{ .code = 0x000E, .desc = "no name" } },
    });
    try std.testing.expectEqual(@as(u64, 7), refused.args.commit_create.correlation_id);
    try std.testing.expectEqual(@as(u128, 0), refused.args.commit_create.session_id);
    try std.testing.expectEqual(@as(u16, 0x000E), refused.args.commit_create.err.?.code);
    try std.testing.expectEqualStrings("no name", refused.args.commit_create.err.?.desc);

    var body: [1 + 8 + 1]u8 = undefined;
    body[0] = @backingInt(Op.commit_create);
    _ = try binary.putScalar(body[1..9], @as(u64, 7));
    body[9] = 2;
    try std.testing.expectError(error.InvalidTag, decode(&body));
}

test "handshake_result carries the shard timeouts on success" {
    var frame: [FRAME_CAP]u8 = undefined;

    const ok = try roundtrip(&frame, .handshake_result, .{ .handshake_result = .{
        .index_id = 2,
        .num_indexes = 5,
        .shard_ping_timeout_s = 10,
        .shard_pulse_timeout_ms = 4000,
    } });
    try std.testing.expectEqual(@as(u16, 2), ok.args.handshake_result.index_id);
    try std.testing.expectEqual(@as(u16, 5), ok.args.handshake_result.num_indexes);
    try std.testing.expectEqual(@as(u64, 10), ok.args.handshake_result.shard_ping_timeout_s);
    try std.testing.expectEqual(@as(u64, 4000), ok.args.handshake_result.shard_pulse_timeout_ms);
    try std.testing.expectEqual(@as(?CommitError, null), ok.args.handshake_result.err);

    const refused = try roundtrip(&frame, .handshake_result, .{
        .handshake_result = .{ .err = .{ .code = 0x0005 } },
    });
    try std.testing.expectEqual(@as(u16, 0x0005), refused.args.handshake_result.err.?.code);
    try std.testing.expectEqual(@as(u64, 0), refused.args.handshake_result.shard_ping_timeout_s);

    const reverse_ok = try roundtrip(&frame, .handshake_reverse_result, .{ .handshake_reverse_result = .{
        .compensator = "svc",
        .client_ping_timeout_s = 4,
        .client_pulse_refresh_ms = 1800,
    } });
    try std.testing.expectEqualStrings("svc", reverse_ok.args.handshake_reverse_result.compensator);
    try std.testing.expectEqual(@as(u64, 1800), reverse_ok.args.handshake_reverse_result.client_pulse_refresh_ms);
}

test "a wrong arguments variant or a trailing byte is refused" {
    var frame: [FRAME_CAP]u8 = undefined;

    try std.testing.expectError(error.InvalidClass, encode(&frame, .append, .{ .ping = {} }));
    try std.testing.expectError(error.InvalidClass, encodeFrame(&frame, .ping, .{ .append = .{ .session_id = 1 } }));
    try std.testing.expectError(error.InvalidClass, encode(&frame, .create, .{ .handshake = .{} }));

    const len = try encode(&frame, .pulse, .{ .pulse = .{ .session_id = 1 } });
    frame[len] = 0x00;
    try std.testing.expectError(error.TrailingBytes, decode(frame[0 .. len + 1]));

    frame[0] = 0x40;
    try std.testing.expectError(error.UnknownOp, decode(frame[0..len]));
}

test "the codec error maps to a protocol code" {
    try std.testing.expectEqual(@as(?Code, .protocol_error), protocolCode(error.TruncatedInput));
    try std.testing.expectEqual(@as(?Code, .protocol_error), protocolCode(error.UnknownOp));
    try std.testing.expectEqual(@as(?Code, .protocol_error), protocolCode(error.InvalidBool));
    try std.testing.expectEqual(@as(?Code, .protocol_error), protocolCode(error.BadFrameLength));
    try std.testing.expectEqual(@as(?Code, null), protocolCode(error.BufferTooSmall));

    try std.testing.expectEqualStrings("protocol_error", codeInfo(.protocol_error).name);
    try std.testing.expect(codeInfo(.backpressured).repeatable);
    try std.testing.expect(!codeInfo(.backpressured).closes);
    try std.testing.expect(codeInfo(.version_mismatch).closes);
    try std.testing.expect(!codeInfo(.no_index_available).closes);

    const unknown = CommitError{ .code = 0xFFFF };
    try std.testing.expectEqual(@as(?Code, null), unknown.known());
    try std.testing.expect(!unknown.repeatable());
    try std.testing.expect(!unknown.closes());
    try std.testing.expect((CommitError{ .code = 0x000C }).repeatable());
}

test "the scripted client sends the script and records split replies" {
    var out: [FRAME_CAP]u8 = undefined;
    var reply: [FRAME_CAP]u8 = undefined;

    const steps = [_]Scripted.Step{
        .{ .op = .handshake, .args = .{ .handshake = .{
            .version = VERSION,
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

    var scripted = Scripted.init(&steps);
    try std.testing.expectEqual(@as(?Op, null), scripted.last_op);

    const first = (try scripted.next(&out)) orelse return error.TruncatedInput;
    const first_decoded = try decode(out[FRAME_PREFIX..first]);
    try std.testing.expectEqual(Op.handshake, first_decoded.op);
    try std.testing.expectEqualStrings("svc", first_decoded.args.handshake.compensator);

    const greeting = try encodeFrame(&reply, .handshake_result, .{ .handshake_result = .{
        .index_id = 1,
        .num_indexes = 2,
        .shard_ping_timeout_s = 10,
        .shard_pulse_timeout_ms = 4000,
    } });

    const written = try scripted.feed(reply[0..greeting], &out);
    try std.testing.expectEqual(@as(usize, 1), scripted.replies);
    try std.testing.expectEqual(Op.handshake_result, scripted.last_op.?);
    const second = try decode(out[FRAME_PREFIX..written]);
    try std.testing.expectEqual(Op.create, second.op);
    try std.testing.expectEqual(@as(u64, 9), second.args.create.correlation_id);

    const commit_len = try encodeFrame(&reply, .commit_create, .{ .commit_create = .{ .correlation_id = 9, .session_id = 0xAB } });

    const half = commit_len / 2;
    try std.testing.expectEqual(@as(usize, 0), try scripted.feed(reply[0..half], &out));
    try std.testing.expectEqual(@as(usize, 1), scripted.replies);

    try std.testing.expectEqual(@as(usize, 0), try scripted.feed(reply[half..commit_len], &out));
    try std.testing.expectEqual(@as(usize, 2), scripted.replies);
    try std.testing.expectEqual(Op.commit_create, scripted.last_op.?);
    try std.testing.expectEqual(@as(u128, 0xAB), scripted.last_args.?.commit_create.session_id);

    try std.testing.expectEqual(@as(?usize, null), try scripted.next(&out));
}

test "the code namespace stays put" {
    try std.testing.expectEqual(@as(u16, 0x0001), @backingInt(Code.internal));
    try std.testing.expectEqual(@as(u16, 0x0002), @backingInt(Code.protocol_error));
    try std.testing.expectEqual(@as(u16, 0x000C), @backingInt(Code.backpressured));
    try std.testing.expectEqual(@as(u16, 0x0011), @backingInt(Code.session_too_large));

    var body: [FRAME_CAP]u8 = undefined;
    const len = try encode(&body, .commit_close, .{
        .commit_close = .{ .session_id = 1, .err = .{ .code = 0x9999, .desc = "unknown" } },
    });
    const got = (try decode(body[0..len])).args.commit_close.err.?;
    try std.testing.expectEqual(@as(u16, 0x9999), got.code);
    try std.testing.expectEqual(@as(?Code, null), got.known());
    try std.testing.expectEqualStrings("unknown", got.desc);
}
