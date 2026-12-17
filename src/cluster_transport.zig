//! Cluster link transport: the wire vocabulary and the frame codec.
//!
//! This file owns the fixed parts of the index-to-index protocol: the greet and
//! reply codecs of the handshake, the frame layout the receive path parses, the
//! verdict and op-code number spaces, the per-op payload codecs, the
//! sequence-number lift and the link state names. The socket lifecycle, the
//! io_uring pushes and the reorder plumbing live with the threads that run
//! them; nothing here performs I/O.

const std = @import("std");
const posix = std.posix;
const binary = @import("binary.zig");
const reorder_buffer = @import("reorder_buffer.zig");
const res_handle = @import("resources_handle.zig");

/// Bumped on any incompatible change of the greet or the frame layout.
pub const VERSION: u16 = 2;

/// The compensator registry digest both handshake sides exchange, in bytes.
pub const DIGEST_LEN = 32;

/// The dialer's fixed greeting: `version: u16, host_idx: u8, index_idx: u16,
/// ring_ops_exponent: u8, compensators_digest: [32]u8`.
pub const GREET_LEN = 6 + DIGEST_LEN;

/// The acceptor's fixed reply: the greet fields, the two-byte verdict and the
/// digest.
pub const REPLY_LEN = 8 + DIGEST_LEN;

/// The smallest legal control or transport frame: prefix, vector clock, op and
/// the empty payload length.
pub const FRAME_MIN: usize = 23;

/// The smallest legal consensus frame: the broad minimum plus the two state
/// fields, the payload length and the two-byte decision counter.
pub const FRAME_MIN_CONSENSUS: usize = 57;

/// The largest frame the v1 transport accepts.
pub const FRAME_CAP = 4096;

/// The largest data slice a `LogData`/`Snapshot`/`Log` arm can carry: the
/// frame cap minus the 33 bytes of prefix, payload length, `host_id`, transfer
/// `seq_id`, oneof tag, data-length uvarint and `final` bool (§3.4). The
/// chunker uses this bound.
pub const CHUNK_DATA_MAX: usize = FRAME_CAP - 33;

/// The three op-code classes. The class is a range test on `op_code`; there is
/// no second tag.
pub const FrameClass = enum {
    control,
    transport,
    consensus,
};

/// The class of `op`, or null when the op code has no class. Values inside a
/// valid range are class members even when unassigned; `0x80..0xFF` has none.
pub fn frameClass(op: u8) ?FrameClass {
    return switch (op) {
        0x00...0x0F => .control,
        0x10...0x1F => .transport,
        0x20...0x7F => .consensus,
        else => null,
    };
}

/// The smallest legal frame length for `class`.
pub fn frameMin(class: FrameClass) usize {
    return switch (class) {
        .control, .transport => FRAME_MIN,
        .consensus => FRAME_MIN_CONSENSUS,
    };
}

/// Control-wire ops. `0x04..0x0F` are reserved.
pub const OP_PULSE: u8 = 0x00;
pub const OP_PULSE_ACK: u8 = 0x01;
pub const OP_EMERGENCY_STOP: u8 = 0x02;
pub const OP_DECISION: u8 = 0x03;

/// Transport-wire ops. `0x16..0x1F` are reserved.
pub const OP_DELIVER_LOG: u8 = 0x10;
pub const OP_DELIVER_LOG_RESPONSE: u8 = 0x11;
pub const OP_DELIVER_LOG_COMMIT: u8 = 0x12;
pub const OP_DELIVER_SNAPSHOT: u8 = 0x13;
pub const OP_DELIVER_SNAPSHOT_RESPONSE: u8 = 0x14;
pub const OP_DELIVER_SNAPSHOT_COMMIT: u8 = 0x15;

/// Consensus-wire ops. `0x2E..0x7F` are reserved.
pub const OP_CREATE: u8 = 0x20;
pub const OP_APPEND: u8 = 0x21;
pub const OP_OVERWRITE: u8 = 0x22;
pub const OP_CLOSE: u8 = 0x23;
pub const OP_REPEAT: u8 = 0x24;
pub const OP_COMPENSATE: u8 = 0x25;
pub const OP_ISOLATE: u8 = 0x26;
pub const OP_CAPTURE: u8 = 0x27;
pub const OP_CAPTURE_COMPENSATE: u8 = 0x28;
pub const OP_NOP: u8 = 0x29;
pub const OP_CAPTURE_FINISH: u8 = 0x2A;
pub const OP_BASE: u8 = 0x2B;
/// The `delay` record the compensation queue authors. It carries no separate
/// payload codec: the record travels as its own log body, so the frame's op
/// code only names the kind (`state.LogOpTag.delay`).
pub const OP_DELAY: u8 = 0x2C;

/// The flat `Decision` kind byte. Tags `5..255` are reserved and malformed at
/// decode.
pub const DecisionKind = enum(u8) {
    confirmed = 0,
    rejected_update_yourself = 1,
    rejected_you_are_late = 2,
    data_integrity_violated = 3,
    rejected_already_isolated = 4,
};

/// The dial retry bounds: exponential from `RETRY_MIN` to `RETRY_MAX`,
/// reset on a successful link.
pub const RETRY_MIN: u64 = 100 * std.time.ns_per_ms;
pub const RETRY_MAX: u64 = 5 * std.time.ns_per_s;

comptime {
    std.debug.assert(FRAME_MIN == 4 + 1 + 16 + 1 + 1);
    std.debug.assert(FRAME_MIN_CONSENSUS == 4 + 1 + 16 + 1 + 16 + 16 + 1 + 2);
    std.debug.assert(CHUNK_DATA_MAX == 4063);
}

/// The pinned wire form: a little-endian scalar through the shared codec.
/// Returns the bytes written.
inline fn appendScalar(dst: [*]u8, value: anytype) usize {
    const width = @bitSizeOf(@TypeOf(value)) / 8;
    _ = binary.putScalar(dst[0..width], value) catch unreachable;
    return width;
}

/// Bytes the varint encoding of `value` occupies, so the encoder can bound the
/// frame before touching it.
fn varintSize(value: usize) usize {
    return binary.uvarintLen(@intCast(value));
}

/// The handshake verdict codes. Values above `ring_ops_mismatch` are reserved
/// and a decoder rejects them; a peer speaking a later version is caught by
/// `version_mismatch` first.
pub const Verdict = enum(u8) {
    ok = 0,
    host_index_squatting = 1,
    internal_error = 2,
    version_mismatch = 3,
    unknown_index = 4,
    not_accepting = 5,
    peer_address_mismatch = 6,
    invalid_host = 7,
    ring_ops_mismatch = 8,
    compensators_mismatch = 9,
};

/// The per-link lifecycle. A candidate is `parked` while the switch predicate
/// probes the established link; only `up` carries frames.
pub const LinkState = enum(u8) { none, greeting, parked, up };

/// One link: the pair `(own index thread, peer host)`. The table slot names the
/// pair, so nothing on the wire does (§2).
///
/// The entry is allocated on the first promotion of the link and lives until
/// the controller is torn down; a connection replacement resets it instead of
/// reallocating. `fd` is empty when the entry holds no socket, and whichever
/// side closes a descriptor clears the handle.
pub const LinkEntry = struct {
    const Self = @This();

    /// Backing allocator of the reorder buffer and the send buffers.
    allocator: std.mem.Allocator,

    /// The peer host this link talks to.
    host_idx: u8,
    /// The index number both ends share; every frame belongs to it.
    index_idx: u16,

    /// Where the handshake left the link (§3.3, §3.4).
    state: LinkState = .none,
    /// Bumped on every phase change. Every armed `TaskCtx` carries it so a late
    /// completion is attributable and ignorable.
    epoch: u32 = 0,

    /// Silence-detection liveness, all runtime-only (never on the wire and not
    /// part of any snapshot). `ever_up` separates a link that has never
    /// reached `.up` (a cold-start dial retry, never an isolation target) from
    /// one that reached `.up` and later failed. `last_seen_ns` is the
    /// monotonic timestamp of the last observed liveness; `silence_since_ns`
    /// starts at the failure moment when an established link leaves `.up`.
    /// `silent` is the wheel sweep's pending-target marker once the silence
    /// threshold is reached. `resetConnection` deliberately leaves these
    /// fields untouched.
    ever_up: bool = false,
    last_seen_ns: ?u64 = null,
    silence_since_ns: ?u64 = null,
    silent: bool = false,

    /// The socket; empty when none is held.
    fd: res_handle.SocketHandle = .{},
    /// The version the greet or the reply carried; the local one until then.
    version: u16 = VERSION,

    /// The absolute send counter. It is truncated into `seq_id` and advanced
    /// only after a successful submit, so a local `RingFull` leaves no hole
    /// (§4.5).
    seq_abs: u64 = 0,
    /// The absolute index the next received header lifts to.
    pushed_absolute: u64 = 0,
    /// The delivery cursor: frames below it reached the control plane.
    delivered: u64 = 0,
    /// Set while the peer's acknowledgement is outstanding (§4.8).
    acked: bool = false,

    /// The receive reorder buffer: `2 * window` slots of `FRAME_CAP` bytes.
    reorder: reorder_buffer.ReorderBuffer,
    /// The four-byte frame prefix being read and how much of it landed (§4.3).
    frame_hdr: [4]u8 = @splat(0),
    filled_hdr: usize = 0,
    /// The absolute index of the one open reservation, if any.
    open_reservation: ?u64 = null,
    /// The reserved slot's view and how much of the body landed. The
    /// reservation pins the slot, so the view stays valid until `commit`.
    frame_slot: ?[]u8 = null,
    frame_filled: usize = 0,
    /// The armed receive's slot, so a late completion is attributable.
    recv_task: ?u64 = null,
    /// The armed greeting send's slot.
    greeting_task: ?u64 = null,

    /// The dialer's greet and the acceptor's reply. Both live here, so the send
    /// completion never races a buffer that went away (§3.1, §3.3).
    greet: [GREET_LEN]u8 = @splat(0),
    reply: [REPLY_LEN]u8 = @splat(0),

    /// The dialer's connect, its bound, the greet send, the verdict read and
    /// its bound. Each is stored until its completion lands, so a retry cannot
    /// mistake a stale completion for the current attempt (§3.1, §3.5).
    connect_task: ?u64 = null,
    connect_deadline_task: ?u64 = null,
    greet_task: ?u64 = null,
    verdict_task: ?u64 = null,
    verdict_deadline_task: ?u64 = null,
    verdict_filled: usize = 0,
    /// The retry timer and the backoff in force when it was armed (§3.6).
    retry_task: ?u64 = null,
    retry_backoff: u64 = RETRY_MIN,
    /// A retry whose timer could not be armed yet; retried once per pass.
    retry_pending: bool = false,

    /// The parked duplicate candidate of the switch predicate (§3.4). It
    /// carries no traffic: it waits, without a receive arm, for the probe of
    /// the established link to resolve. `candidate_state` is `.parked` while
    /// the probe runs and `.greeting` while the candidate's verdict is in
    /// flight; the socket stays in `candidate_fd` until that send closes it.
    candidate_fd: res_handle.SocketHandle = .{},
    candidate_version: u16 = VERSION,
    candidate_state: LinkState = .none,
    /// The candidate's seven-byte verdict, kept here because the kernel reads
    /// it asynchronously.
    candidate_reply: [REPLY_LEN]u8 = @splat(0),
    candidate_reply_task: ?u64 = null,
    /// The probe's one-shot deadline and whether its pulse could not be
    /// submitted yet; the pulse is retried once per loop pass, like a refused
    /// snapshot push.
    predicate_task: ?u64 = null,
    probe_pending: bool = false,

    /// The repeating keepalive ticker armed on every established link by both
    /// sides (§4.8), and a pulse the ring refused, retried once per pass like
    /// the probe's. The ticker keeps its slot across every tick; only its
    /// final completion releases it.
    keepalive_task: ?u64 = null,
    keepalive_pending: bool = false,

    /// The kernel reads these asynchronously, so they live in the entry rather
    /// than on the arming pass's stack.
    connect_deadline_spec: std.os.linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },
    verdict_deadline_spec: std.os.linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },
    retry_spec: std.os.linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },
    predicate_spec: std.os.linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },
    keepalive_spec: std.os.linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },

    /// One `FRAME_CAP`-byte send buffer per in-flight frame: a fixed bound, not
    /// a pool that falls back to the heap (§4.2).
    send_buffers: []u8,
    /// One bit per send buffer, set while the buffer waits for its CQE. The
    /// word count is `(inflight + 63) / 64`.
    send_busy: []u64,
    /// The slot each busy send buffer was armed with, so its completion frees
    /// the right buffer.
    send_task: []?u64,
    /// `cluster.inflight_frames`, the number of send buffers.
    inflight: u16,
    /// The next host whose frontier the vector clock carries (§5.1).
    vc_cursor: u8 = 0,

    /// Optional runtime-only state owned by the index layer (catch-up
    /// responder sessions). Never on the wire and never snapshotted. The
    /// destructor clears the pointer and releases the storage on link reset
    /// and entry teardown.
    runtime_state: ?*anyopaque = null,
    runtime_state_deinit: ?*const fn (std.mem.Allocator, *?*anyopaque) void = null,

    /// Allocates the link's buffers. `window` is `cluster.reorder_window`,
    /// `inflight` is `cluster.inflight_frames`; both are validated by config.
    pub fn init(
        self: *Self,
        allocator: std.mem.Allocator,
        host_idx: u8,
        index_idx: u16,
        window: u16,
        inflight: u16,
    ) !void {
        var reorder: reorder_buffer.ReorderBuffer = undefined;
        try reorder.init(allocator, window, FRAME_CAP);
        errdefer reorder.deinit();

        const send_buffers = try allocator.alloc(u8, @as(usize, inflight) * FRAME_CAP);
        errdefer allocator.free(send_buffers);

        const send_busy = try allocator.alloc(u64, (@as(usize, inflight) + 63) / 64);
        errdefer allocator.free(send_busy);
        @memset(send_busy, 0);

        const send_task = try allocator.alloc(?u64, @as(usize, inflight));
        errdefer allocator.free(send_task);
        @memset(send_task, null);

        self.* = .{
            .allocator = allocator,
            .host_idx = host_idx,
            .index_idx = index_idx,
            .reorder = reorder,
            .send_buffers = send_buffers,
            .send_busy = send_busy,
            .send_task = send_task,
            .inflight = inflight,
        };
    }

    /// Returns the link's buffers. The socket is not touched: its owner closes
    /// it and clears `fd` first.
    pub fn deinit(self: *Self) void {
        self.clearRuntimeState();
        self.reorder.deinit();
        self.allocator.free(self.send_buffers);
        self.allocator.free(self.send_busy);
        self.allocator.free(self.send_task);
    }

    /// Releases the runtime-only index-layer state attached to this link, if
    /// any. The callback must clear the pointer; it is invoked on connection
    /// reset and entry teardown so stale catch-up sessions never outlive the
    /// connection that owned them.
    pub fn clearRuntimeState(self: *Self) void {
        if (self.runtime_state_deinit) |deinit_fn| deinit_fn(self.allocator, &self.runtime_state);
    }

    /// Clears the per-connection state: the reorder buffer, the counters, the
    /// partial frame and the task tracking. The descriptor and the state are
    /// the caller's, and the epoch advances so a late completion from the old
    /// connection is ignored.
    ///
    /// The candidate fields are deliberately untouched: a parked candidate,
    /// and the verdict being sent to one, belong to the switch predicate and
    /// outlive the link whose probe decided them (§3.4). The liveness fields
    /// (`ever_up`, `last_seen_ns`, `silence_since_ns`, `silent`) also survive
    /// a connection reset so a failed established link stays distinguishable
    /// from a never-established one.
    pub fn resetConnection(self: *Self) void {
        self.clearRuntimeState();
        self.epoch +%= 1;
        self.version = VERSION;
        self.seq_abs = 0;
        self.pushed_absolute = 0;
        self.delivered = 0;
        self.acked = false;
        self.reorder.reset();
        self.frame_hdr = @splat(0);
        self.filled_hdr = 0;
        self.open_reservation = null;
        self.frame_slot = null;
        self.frame_filled = 0;
        self.recv_task = null;
        self.greeting_task = null;
        self.connect_task = null;
        self.connect_deadline_task = null;
        self.greet_task = null;
        self.verdict_task = null;
        self.verdict_deadline_task = null;
        self.verdict_filled = 0;
        self.keepalive_task = null;
        self.keepalive_pending = false;
        @memset(self.send_task, null);
        @memset(self.send_busy, 0);
        self.vc_cursor = 0;
    }

    /// Marks the link established at `now_ns`: records the first/current
    /// establishment time and clears any failure window or pending silence
    /// marker. Called on every transition into `.up`.
    pub fn markUp(self: *Self, now_ns: u64) void {
        self.ever_up = true;
        self.last_seen_ns = now_ns;
        self.silence_since_ns = null;
        self.silent = false;
    }

    /// Records a valid inbound frame consumed from the link. Only the
    /// consumed boundary in `drainFrames` calls this; partial bytes and
    /// invalid frames do not refresh liveness.
    pub fn refreshLiveness(self: *Self, now_ns: u64) void {
        self.last_seen_ns = now_ns;
        self.silence_since_ns = null;
        self.silent = false;
    }

    /// Records the moment an established link leaves `.up`. The silence window
    /// starts at this failure moment, not at the last observed liveness. A
    /// never-established or already-failed link is left untouched.
    pub fn markFailed(self: *Self, now_ns: u64) void {
        if (self.state != .up) return;
        self.ever_up = true;
        if (self.last_seen_ns == null) self.last_seen_ns = now_ns;
        self.silence_since_ns = now_ns;
        self.silent = false;
    }

    /// The timestamp the silence window is measured from: the last observed
    /// liveness while `.up`, or the failure moment after leaving `.up`. Null
    /// for a link that never reached `.up`.
    pub fn silenceStartNs(self: *const Self) ?u64 {
        if (!self.ever_up) return null;
        if (self.state == .up) return self.last_seen_ns;
        return self.silence_since_ns orelse self.last_seen_ns;
    }

    /// Whether the link's silence has reached `window_ns` at `now_ns`. A
    /// never-established link is never a silence target.
    pub fn isSilentAt(self: *const Self, now_ns: u64, window_ns: u64) bool {
        if (!self.ever_up) return false;
        const start = self.silenceStartNs() orelse return false;
        if (now_ns < start) return false;
        return now_ns - start >= window_ns;
    }

    /// The `seq`th send buffer, one frame's worth of wire bytes.
    pub fn sendBuffer(self: *Self, seq: u16) []u8 {
        std.debug.assert(seq < self.inflight);
        const off = @as(usize, seq) * FRAME_CAP;
        return self.send_buffers[off..][0..FRAME_CAP];
    }

    /// Whether the `seq`th send buffer still waits for its completion.
    pub fn sendBusy(self: *const Self, seq: u16) bool {
        std.debug.assert(seq < self.inflight);
        const word = @as(usize, seq) / 64;
        const bit: u6 = @intCast(@as(usize, seq) % 64);
        return self.send_busy[word] & (@as(u64, 1) << bit) != 0;
    }

    /// Marks the `seq`th send buffer busy or free.
    pub fn setSendBusy(self: *Self, seq: u16, busy: bool) void {
        std.debug.assert(seq < self.inflight);
        const word = @as(usize, seq) / 64;
        const bit: u6 = @intCast(@as(usize, seq) % 64);
        const mask = @as(u64, 1) << bit;
        if (busy) {
            self.send_busy[word] |= mask;
        } else {
            self.send_busy[word] &= ~mask;
        }
    }

    /// The first send buffer whose completion has not landed, or null when all
    /// `inflight_frames` buffers are busy: caller-visible backpressure (§4.2).
    pub fn freeSendBuffer(self: *const Self) ?u16 {
        var seq: u16 = 0;
        while (seq < self.inflight) : (seq += 1) {
            if (!self.sendBusy(seq)) return seq;
        }
        return null;
    }

    /// The send buffer armed with `task_idx`, or null when the completion is
    /// stale.
    pub fn findSendTask(self: *const Self, task_idx: u64) ?u16 {
        for (self.send_task, 0..) |maybe, seq| {
            if (maybe == task_idx) return @intCast(seq);
        }
        return null;
    }
};

/// The dialer's greeting, as the acceptor sees it. The ring exponent is the
/// log of the operation-ring size; a peer that sizes it differently is refused
/// before a link exists.
pub const Greet = struct {
    version: u16,
    host_idx: u8,
    index_idx: u16,
    ring_ops_exponent: u8,
    /// The dialer's compensator registry digest; the acceptor refuses a link
    /// when it differs from its own.
    compensators_digest: [DIGEST_LEN]u8,
};

/// The acceptor's answer. A front-side reject carries `0xFFFF` in `index_idx`,
/// because a front has no target index to name.
pub const Reply = struct {
    version: u16,
    host_idx: u8,
    index_idx: u16,
    ring_ops_exponent: u8,
    verdict: Verdict,
    /// The acceptor's compensator registry digest, checked by the dialer.
    compensators_digest: [DIGEST_LEN]u8,
};

pub const DecodeError = error{UnknownVerdict};

/// Writes the greet bytes, little endian and packed.
pub fn encodeGreet(greet: Greet, dst: *[GREET_LEN]u8) void {
    var pos: usize = 0;

    pos += appendScalar(dst.ptr + pos, greet.version);
    pos += appendScalar(dst.ptr + pos, greet.host_idx);
    pos += appendScalar(dst.ptr + pos, greet.index_idx);
    pos += appendScalar(dst.ptr + pos, greet.ring_ops_exponent);
    @memcpy(dst[pos..][0..DIGEST_LEN], &greet.compensators_digest);
    pos += DIGEST_LEN;

    std.debug.assert(pos == GREET_LEN);
}

pub fn decodeGreet(src: *const [GREET_LEN]u8) Greet {
    var r = binary.Reader.init(src);

    const version = r.getScalar(u16) catch unreachable;
    const host_idx = r.getScalar(u8) catch unreachable;
    const index_idx = r.getScalar(u16) catch unreachable;
    const ring_ops_exponent = r.getScalar(u8) catch unreachable;
    const compensators_digest: [DIGEST_LEN]u8 = src[r.pos..][0..DIGEST_LEN].*;
    r.pos += DIGEST_LEN;

    std.debug.assert(r.pos == GREET_LEN);

    return .{
        .version = version,
        .host_idx = host_idx,
        .index_idx = index_idx,
        .ring_ops_exponent = ring_ops_exponent,
        .compensators_digest = compensators_digest,
    };
}

/// Writes the reply bytes. The verdict is a two-byte code on the wire.
pub fn encodeReply(reply: Reply, dst: *[REPLY_LEN]u8) void {
    var pos: usize = 0;

    pos += appendScalar(dst.ptr + pos, reply.version);
    pos += appendScalar(dst.ptr + pos, reply.host_idx);
    pos += appendScalar(dst.ptr + pos, reply.index_idx);
    pos += appendScalar(dst.ptr + pos, reply.ring_ops_exponent);
    pos += appendScalar(dst.ptr + pos, @as(u16, @backingInt(reply.verdict)));
    @memcpy(dst[pos..][0..DIGEST_LEN], &reply.compensators_digest);
    pos += DIGEST_LEN;

    std.debug.assert(pos == REPLY_LEN);
}

pub fn decodeReply(src: *const [REPLY_LEN]u8) DecodeError!Reply {
    var r = binary.Reader.init(src);

    const version = r.getScalar(u16) catch unreachable;
    const host_idx = r.getScalar(u8) catch unreachable;
    const index_idx = r.getScalar(u16) catch unreachable;
    const ring_ops_exponent = r.getScalar(u8) catch unreachable;
    const verdict_code = r.getScalar(u16) catch unreachable;
    const compensators_digest: [DIGEST_LEN]u8 = src[r.pos..][0..DIGEST_LEN].*;
    r.pos += DIGEST_LEN;

    std.debug.assert(r.pos == REPLY_LEN);

    if (verdict_code > @backingInt(Verdict.compensators_mismatch)) {
        return error.UnknownVerdict;
    }

    return .{
        .version = version,
        .host_idx = host_idx,
        .index_idx = index_idx,
        .ring_ops_exponent = ring_ops_exponent,
        .verdict = @fromBackingInt(@as(u8, @intCast(verdict_code))),
        .compensators_digest = compensators_digest,
    };
}

/// The one vector-clock entry a frame carries: which host's frontier this is,
/// and the frontier value.
pub const VectorClockFrame = struct {
    host_idx: u8,
    state: u128,
};

/// The leader's aggregated decisions after the payload: the count of decided
/// states, the first decided state, and one bit per consecutive state,
/// LSB-first inside a byte.
///
/// `no_of_decisions` is what travels explicitly; the bitmap is always
/// `ceil(no_of_decisions / 8)` bytes. A zero count means there is no envelope
/// and nothing follows the counter. The unused high bits of the last bitmap
/// byte are zero on the wire and ignored on decode, because without an explicit
/// count they would be indistinguishable from future rejections.
pub const CommitEnvelope = struct {
    start_state_idx: u128 = 0,
    no_of_decisions: u16 = 0,
    decisions: []const u8 = &.{},
};

/// Bytes a bitmap of `count` decisions occupies.
pub inline fn decisionBytes(count: u16) usize {
    return (@as(usize, count) + 7) / 8;
}

/// A frame as the encoder consumes it. The frame has no index field: the link
/// it travels on already names the `(index thread, peer host)` pair.
///
/// The class comes from `op_code`. A consensus frame carries both state fields
/// and may carry an envelope; a control or transport frame carries neither.
/// Keeping the fields optional makes a class mismatch visible to `encodeFrame`
/// instead of silently encoding zeros (§2.3).
pub const Frame = struct {
    seq_id: u16,
    vector_clock_frame: VectorClockFrame,
    op_code: u8,
    op_payload: []const u8,
    state_id: ?u128 = null,
    prev_state_id: ?u128 = null,
    commit_envelope: ?CommitEnvelope = null,
};

pub const EncodeError = error{
    FrameTooLarge,
    InvalidOpCode,
    FrameClassMismatch,
    InvalidEnvelope,
};

/// Writes a `u128` low half first (§2.1). Returns the bytes written.
inline fn appendU128(dst: [*]u8, value: u128) usize {
    var pos: usize = 0;
    pos += appendScalar(dst + pos, @as(u64, @truncate(value)));
    pos += appendScalar(dst + pos, @as(u64, @truncate(value >> 64)));
    return pos;
}

/// Encodes `frame` into `dst` and returns its total length, which is also the
/// value back-patched into `frame_len` at offset 2.
///
/// The class is derived from `op_code`: a consensus frame writes `stateID`,
/// `prevStateID`, the payload and the envelope; a control or transport frame
/// writes the payload and nothing else. Optional fields that disagree with the
/// class return `error.FrameClassMismatch`, because no decoder could observe
/// such a frame; an op outside every class returns `error.InvalidOpCode`. An
/// encoding that would exceed `FRAME_CAP` returns `error.FrameTooLarge` before
/// the caller can submit it; `dst` is unspecified in those cases.
pub fn encodeFrame(dst: []u8, frame: Frame) EncodeError!usize {
    const cap = @min(dst.len, FRAME_CAP);
    const class = frameClass(frame.op_code) orelse return error.InvalidOpCode;
    if (cap < frameMin(class)) {
        return error.FrameTooLarge;
    }

    var pos: usize = 0;

    // seq_id; frame_len is back-patched once the tail is known.
    if (pos + 4 > cap) return error.FrameTooLarge;
    pos += appendScalar(dst.ptr + pos, frame.seq_id);
    pos += 2;

    // The vector clock entry: a host byte and a u128 as two u64 appends, which
    // is exactly the 16-byte little-endian form.
    if (pos + 18 > cap) return error.FrameTooLarge;
    pos += appendScalar(dst.ptr + pos, frame.vector_clock_frame.host_idx);
    pos += appendScalar(dst.ptr + pos, @as(u64, @truncate(frame.vector_clock_frame.state)));
    pos += appendScalar(dst.ptr + pos, @as(u64, @truncate(frame.vector_clock_frame.state >> 64)));

    // The op code.
    pos += appendScalar(dst.ptr + pos, frame.op_code);

    switch (class) {
        .consensus => {
            const state_id = frame.state_id orelse return error.FrameClassMismatch;
            const prev_state_id = frame.prev_state_id orelse return error.FrameClassMismatch;
            if (pos + 32 > cap) return error.FrameTooLarge;
            pos += appendU128(dst.ptr + pos, state_id);
            pos += appendU128(dst.ptr + pos, prev_state_id);
        },
        .control, .transport => {
            if (frame.state_id != null or frame.prev_state_id != null) {
                return error.FrameClassMismatch;
            }
            if (frame.commit_envelope != null) return error.FrameClassMismatch;
        },
    }

    // The payload is length-prefixed by its own uvarint; an empty payload is
    // the single byte 0x00.
    const payload_len = frame.op_payload.len;
    const payload_prefix = varintSize(payload_len);
    if (pos + payload_prefix + payload_len > cap) return error.FrameTooLarge;
    _ = binary.putUvarint(dst[pos..cap], @intCast(payload_len)) catch unreachable;
    pos += payload_prefix;
    @memcpy(dst[pos .. pos + payload_len], frame.op_payload);
    pos += payload_len;

    if (class == .consensus) {
        // The envelope is a consensus-only tail: a `u16` decision counter,
        // then the start state and the bitmap when the counter is non-zero. A
        // null envelope and an empty one both encode as a zero counter with
        // nothing after it (§2.4).
        const envelope = frame.commit_envelope orelse CommitEnvelope{};
        const count = envelope.no_of_decisions;
        const decisions = envelope.decisions;

        if (count == 0) {
            if (decisions.len != 0) return error.InvalidEnvelope;
        } else if (decisions.len != decisionBytes(count)) {
            return error.InvalidEnvelope;
        }

        const tail: usize = if (count == 0) 0 else 16 + decisions.len;
        if (pos + 2 + tail > cap) return error.FrameTooLarge;

        _ = binary.putScalar(dst[pos..cap], count) catch unreachable;
        pos += 2;

        if (count != 0) {
            pos += appendU128(dst.ptr + pos, envelope.start_state_idx);
            @memcpy(dst[pos .. pos + decisions.len], decisions);
            // Zero the unused high bits of the last byte: they are not
            // decisions and a decoder must ignore them.
            const used: u3 = @intCast(count % 8);
            if (used != 0) {
                dst[pos + decisions.len - 1] &= (@as(u8, 1) << used) - 1;
            }
            pos += decisions.len;
        }
    }

    std.debug.assert(pos >= frameMin(class));
    std.debug.assert(pos <= cap);

    const len_field: *[2]u8 = @ptrCast(dst.ptr + 2);
    _ = binary.putScalar(len_field, @as(u16, @intCast(pos))) catch unreachable;

    return pos;
}

/// True when `frame_len`, as read from a frame header, is inside the legal
/// range. A length outside it is a link failure, not a skippable frame.
pub fn frameLenValid(frame_len: usize) bool {
    return frame_len >= FRAME_MIN and frame_len <= FRAME_CAP;
}

/// True when `frame_len` is legal for the class of `op`. A length inside the
/// broad bound but below the class minimum of its own op is a link failure
/// (§2.3).
pub fn frameLenValidFor(op: u8, frame_len: usize) bool {
    const class = frameClass(op) orelse return false;
    return frame_len >= frameMin(class) and frame_len <= FRAME_CAP;
}

/// A decoded consensus envelope: the decision count, the first decided state
/// and the raw bitmap, which borrows the frame buffer.
pub const EnvelopeView = struct {
    no_of_decisions: u16,
    start_state_idx: u128,
    decisions: []const u8,
};

/// A frame split into its fields without copying or allocating. The payload
/// and the envelope bitmap borrow the input bytes. Control and transport frames
/// carry no state fields; both are zero there.
pub const FrameView = struct {
    op_code: u8,
    state_id: u128,
    prev_state_id: u128,
    payload: []const u8,
    envelope: ?EnvelopeView,
};

pub const DecodeFrameError = error{
    FrameTooShort,
    FrameTooLong,
    FrameLengthMismatch,
    InvalidOpCode,
    TruncatedFrame,
    TrailingBytes,
};

/// Splits one encoded frame without allocating. The class comes from the op
/// code, so a frame shorter than its class minimum is refused; the length field
/// must match the slice and the fields must tile it exactly. An envelope is
/// present only when its decision counter is non-zero; the unused high bits of
/// its last bitmap byte are ignored.
pub fn decodeFrame(bytes: []const u8) DecodeFrameError!FrameView {
    if (bytes.len < FRAME_MIN) return error.FrameTooShort;
    if (bytes.len > FRAME_CAP) return error.FrameTooLong;

    var r = binary.Reader.init(bytes);

    _ = r.getScalar(u16) catch return error.TruncatedFrame;
    const frame_len = r.getScalar(u16) catch return error.TruncatedFrame;
    if (frame_len != bytes.len) return error.FrameLengthMismatch;

    _ = r.getScalar(u8) catch return error.TruncatedFrame;
    _ = r.getU128() catch return error.TruncatedFrame;

    const op_code = r.getScalar(u8) catch return error.TruncatedFrame;
    const class = frameClass(op_code) orelse return error.InvalidOpCode;
    if (bytes.len < frameMin(class)) return error.FrameTooShort;

    var state_id: u128 = 0;
    var prev_state_id: u128 = 0;
    if (class == .consensus) {
        state_id = r.getU128() catch return error.TruncatedFrame;
        prev_state_id = r.getU128() catch return error.TruncatedFrame;
    }

    const payload_len = r.getUvarint() catch return error.TruncatedFrame;
    const payload_size = std.math.cast(usize, payload_len) orelse return error.TruncatedFrame;
    const payload = r.take(payload_size) catch return error.TruncatedFrame;

    if (class != .consensus) {
        r.expectEnd() catch return error.TrailingBytes;
        return .{
            .op_code = op_code,
            .state_id = 0,
            .prev_state_id = 0,
            .payload = payload,
            .envelope = null,
        };
    }

    const count = r.getScalar(u16) catch return error.TruncatedFrame;
    if (count == 0) {
        r.expectEnd() catch return error.TrailingBytes;
        return .{
            .op_code = op_code,
            .state_id = state_id,
            .prev_state_id = prev_state_id,
            .payload = payload,
            .envelope = null,
        };
    }

    const start_state_idx = r.getU128() catch return error.TruncatedFrame;
    const decisions = r.take(decisionBytes(count)) catch return error.TruncatedFrame;
    r.expectEnd() catch return error.TrailingBytes;

    return .{
        .op_code = op_code,
        .state_id = state_id,
        .prev_state_id = prev_state_id,
        .payload = payload,
        .envelope = .{
            .no_of_decisions = count,
            .start_state_idx = start_state_idx,
            .decisions = decisions,
        },
    };
}

/// The largest client payload a consensus carrier can put in one frame at a
/// ring window of `2^ring_ops_exponent - 1` positions. The subtraction covers
/// the 22-byte prefix, the two-byte payload length, the two state fields, the
/// two-byte decision counter, the start state and the widest bitmap.
pub fn maxPayload(ring_ops_exponent: u8) usize {
    if (ring_ops_exponent > 14) return 0;
    const window = (@as(usize, 1) << @intCast(ring_ops_exponent)) - 1;
    return FRAME_CAP - 74 - (window + 7) / 8;
}

/// Lifts the 16-bit `seq_id` to its unique absolute index in
/// `[wave, wave + 0x10000)`.
///
/// The reorder buffer's own checks then reject an absolute below the wave or
/// one `size` or more ahead. A window that is not a power of two in `2..=0xFFFF`
/// makes the lift's uniqueness argument void and returns null; configuration
/// validation rules that out.
pub fn lift(wave: u64, seq_id: u16, window: u16) ?u64 {
    if (window < 2 or window > 0xFFFF or !std.math.isPowerOfTwo(window)) {
        return null;
    }

    const base = wave & ~@as(u64, 0xFFFF);
    const candidate = base + seq_id;
    return if (candidate < wave) candidate + 0x10000 else candidate;
}

// ---------------------------------------------------------------------------
// Payload codecs (§3)
// ---------------------------------------------------------------------------

/// `diag` is a UTF-8 string capped at this many bytes. An over-cap value is a
/// malformed payload, never a truncated one (§2.1).
pub const DIAG_CAP: usize = 256;

/// The payload codec's failures. `PayloadTooLarge` is encode-side: the
/// caller's buffer cannot hold the encoding. The other tags are decode-side
/// malformations that close the link (§4.9); the encoders reject the same
/// structural violations so they cannot emit a payload a peer must kill.
pub const PayloadError = error{
    PayloadTooLarge,
    TruncatedPayload,
    TrailingBytes,
    InvalidBool,
    InvalidUtf8,
    DiagTooLong,
    UnknownOneofTag,
    UnknownDecisionKind,
    SnapshotFinalViolation,
    ZeroStateId,
    ZeroCount,
    BaseWidthMismatch,
};

/// The payload writer: little-endian scalars, a `uvarint` length before every
/// variable-size field, no padding (§2.1).
const PayloadWriter = struct {
    dst: []u8,
    pos: usize = 0,

    fn put(self: *PayloadWriter, data: []const u8) PayloadError!void {
        if (data.len > self.dst.len - self.pos) return error.PayloadTooLarge;
        @memcpy(self.dst[self.pos..][0..data.len], data);
        self.pos += data.len;
    }

    fn putVarint(self: *PayloadWriter, value: usize) PayloadError!void {
        self.pos += binary.putUvarint(self.dst[self.pos..], @intCast(value)) catch
            return error.PayloadTooLarge;
    }

    fn putScalar(self: *PayloadWriter, value: anytype) PayloadError!void {
        self.pos += binary.putScalar(self.dst[self.pos..], value) catch
            return error.PayloadTooLarge;
    }

    fn putU128(self: *PayloadWriter, value: u128) PayloadError!void {
        self.pos += binary.putU128(self.dst[self.pos..], value) catch
            return error.PayloadTooLarge;
    }

    fn putBool(self: *PayloadWriter, value: bool) PayloadError!void {
        try self.putScalar(@as(u8, @intFromBool(value)));
    }

    fn putBytes(self: *PayloadWriter, value: []const u8) PayloadError!void {
        try self.putVarint(value.len);
        try self.put(value);
    }

    fn putString(self: *PayloadWriter, value: []const u8) PayloadError!void {
        try self.putBytes(value);
    }

    fn putDiag(self: *PayloadWriter, value: []const u8) PayloadError!void {
        if (value.len > DIAG_CAP) return error.DiagTooLong;
        try self.putBytes(value);
    }
};

/// The payload reader. Every read is bounds-checked and every decode ends by
/// requiring that the fields tile the payload exactly.
const PayloadReader = struct {
    src: []const u8,
    pos: usize = 0,

    fn take(self: *PayloadReader, count: usize) PayloadError![]const u8 {
        if (self.pos > self.src.len or count > self.src.len - self.pos) {
            return error.TruncatedPayload;
        }
        const data = self.src[self.pos..][0..count];
        self.pos += count;
        return data;
    }

    fn varint(self: *PayloadReader) PayloadError!usize {
        const decoded = binary.getUvarint(self.src[self.pos..]) catch
            return error.TruncatedPayload;
        self.pos += decoded.len;
        return std.math.cast(usize, decoded.value) orelse error.TruncatedPayload;
    }

    fn scalar(self: *PayloadReader, comptime T: type) PayloadError!T {
        const raw = try self.take(@sizeOf(T));
        return binary.getScalar(T, raw) catch unreachable;
    }

    fn getU128(self: *PayloadReader) PayloadError!u128 {
        const raw = try self.take(16);
        return binary.getU128(raw) catch unreachable;
    }

    fn boolean(self: *PayloadReader) PayloadError!bool {
        return switch (try self.scalar(u8)) {
            0 => false,
            1 => true,
            else => error.InvalidBool,
        };
    }

    fn bytes(self: *PayloadReader) PayloadError![]const u8 {
        const length = try self.varint();
        return self.take(length);
    }

    fn string(self: *PayloadReader) PayloadError![]const u8 {
        const value = try self.bytes();
        if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
        return value;
    }

    fn diag(self: *PayloadReader) PayloadError![]const u8 {
        const value = try self.string();
        if (value.len > DIAG_CAP) return error.DiagTooLong;
        return value;
    }

    fn expectEnd(self: *PayloadReader) PayloadError!void {
        if (self.pos != self.src.len) return error.TrailingBytes;
    }
};

/// A consensus `Create` payload. The new session id is the frame's `stateID`,
/// so the payload carries no id (§3.1).
pub const CreatePayload = struct {
    compensator: []const u8,
    payload: []const u8,
};

pub const AppendPayload = struct {
    session_id: u128,
    payload: []const u8,
};

pub const OverwritePayload = struct {
    session_id: u128,
    payload: []const u8,
};

pub const ClosePayload = struct {
    session_id: u128,
};

pub const RepeatPayload = struct {
    session_id: u128,
    timeout_seconds: u32,
};

pub const CompensatePayload = struct {
    new_id: u128,
    original_id: u128,
};

pub const IsolatePayload = struct {
    host_id: u8,
    lost_host_state_id: u128,
};

pub const CapturePayload = struct {
    lost_host_id: u8,
    host_id: u8,
    host_state_id: u128,
    n: u32,
};

pub const CaptureCompensatePayload = struct {
    lost_host_id: u8,
    host_id: u8,
    host_state_id: u128,
    n: u32,
};

/// The terminal marker of an isolation context. `lost_host_id` names the host
/// whose state was isolated; `host_id` and `host_state_id` are the epaxos-style
/// dependency on the previous command of the chain (`Isolate` or the last
/// `Capture`/`CaptureCompensate`). The frame's `prev_state_id` stays as the
/// missing-record detector.
pub const CaptureFinishPayload = struct {
    lost_host_id: u8,
    host_id: u8,
    host_state_id: u128,
};

pub fn encodeCreate(dst: []u8, value: CreatePayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putString(value.compensator);
    try w.putBytes(value.payload);
    return w.pos;
}

pub fn decodeCreate(src: []const u8) PayloadError!CreatePayload {
    var r = PayloadReader{ .src = src };
    const compensator = try r.string();
    const payload = try r.bytes();
    try r.expectEnd();
    return .{ .compensator = compensator, .payload = payload };
}

pub fn encodeAppend(dst: []u8, value: AppendPayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putU128(value.session_id);
    try w.putBytes(value.payload);
    return w.pos;
}

pub fn decodeAppend(src: []const u8) PayloadError!AppendPayload {
    var r = PayloadReader{ .src = src };
    const session_id = try r.getU128();
    const payload = try r.bytes();
    try r.expectEnd();
    return .{ .session_id = session_id, .payload = payload };
}

pub fn encodeOverwrite(dst: []u8, value: OverwritePayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putU128(value.session_id);
    try w.putBytes(value.payload);
    return w.pos;
}

pub fn decodeOverwrite(src: []const u8) PayloadError!OverwritePayload {
    var r = PayloadReader{ .src = src };
    const session_id = try r.getU128();
    const payload = try r.bytes();
    try r.expectEnd();
    return .{ .session_id = session_id, .payload = payload };
}

pub fn encodeClose(dst: []u8, value: ClosePayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putU128(value.session_id);
    return w.pos;
}

pub fn decodeClose(src: []const u8) PayloadError!ClosePayload {
    var r = PayloadReader{ .src = src };
    const session_id = try r.getU128();
    try r.expectEnd();
    return .{ .session_id = session_id };
}

pub fn encodeRepeat(dst: []u8, value: RepeatPayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putU128(value.session_id);
    try w.putScalar(value.timeout_seconds);
    return w.pos;
}

pub fn decodeRepeat(src: []const u8) PayloadError!RepeatPayload {
    var r = PayloadReader{ .src = src };
    const session_id = try r.getU128();
    const timeout_seconds = try r.scalar(u32);
    try r.expectEnd();
    return .{ .session_id = session_id, .timeout_seconds = timeout_seconds };
}

pub fn encodeCompensate(dst: []u8, value: CompensatePayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putU128(value.new_id);
    try w.putU128(value.original_id);
    return w.pos;
}

pub fn decodeCompensate(src: []const u8) PayloadError!CompensatePayload {
    var r = PayloadReader{ .src = src };
    const new_id = try r.getU128();
    const original_id = try r.getU128();
    try r.expectEnd();
    return .{ .new_id = new_id, .original_id = original_id };
}

pub fn encodeIsolate(dst: []u8, value: IsolatePayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.host_id);
    try w.putU128(value.lost_host_state_id);
    return w.pos;
}

pub fn decodeIsolate(src: []const u8) PayloadError!IsolatePayload {
    var r = PayloadReader{ .src = src };
    const host_id = try r.scalar(u8);
    const lost_host_state_id = try r.getU128();
    try r.expectEnd();
    return .{ .host_id = host_id, .lost_host_state_id = lost_host_state_id };
}

pub fn encodeCapture(dst: []u8, value: CapturePayload) PayloadError!usize {
    if (value.n == 0) return error.ZeroCount;

    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.lost_host_id);
    try w.putScalar(value.host_id);
    try w.putU128(value.host_state_id);
    try w.putScalar(value.n);
    return w.pos;
}

pub fn decodeCapture(src: []const u8) PayloadError!CapturePayload {
    var r = PayloadReader{ .src = src };
    const lost_host_id = try r.scalar(u8);
    const host_id = try r.scalar(u8);
    const host_state_id = try r.getU128();
    const n = try r.scalar(u32);
    try r.expectEnd();

    if (n == 0) return error.ZeroCount;

    return .{
        .lost_host_id = lost_host_id,
        .host_id = host_id,
        .host_state_id = host_state_id,
        .n = n,
    };
}

pub fn encodeCaptureCompensate(dst: []u8, value: CaptureCompensatePayload) PayloadError!usize {
    if (value.n == 0) return error.ZeroCount;

    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.lost_host_id);
    try w.putScalar(value.host_id);
    try w.putU128(value.host_state_id);
    try w.putScalar(value.n);
    return w.pos;
}

pub fn decodeCaptureCompensate(src: []const u8) PayloadError!CaptureCompensatePayload {
    var r = PayloadReader{ .src = src };
    const lost_host_id = try r.scalar(u8);
    const host_id = try r.scalar(u8);
    const host_state_id = try r.getU128();
    const n = try r.scalar(u32);
    try r.expectEnd();

    if (n == 0) return error.ZeroCount;

    return .{
        .lost_host_id = lost_host_id,
        .host_id = host_id,
        .host_state_id = host_state_id,
        .n = n,
    };
}

pub fn encodeCaptureFinish(dst: []u8, value: CaptureFinishPayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.lost_host_id);
    try w.putScalar(value.host_id);
    try w.putU128(value.host_state_id);
    return w.pos;
}

pub fn decodeCaptureFinish(src: []const u8) PayloadError!CaptureFinishPayload {
    var r = PayloadReader{ .src = src };
    const lost_host_id = try r.scalar(u8);
    const host_id = try r.scalar(u8);
    const host_state_id = try r.getU128();
    try r.expectEnd();
    return .{
        .lost_host_id = lost_host_id,
        .host_id = host_id,
        .host_state_id = host_state_id,
    };
}

/// A `Base` marker's payload: one horizon per log, in host order. The codec is
/// width-agnostic; the caller supplies `F` components and checks the decoded
/// count against `F`.
pub const BasePayload = struct {
    frontier: []const u128,
};

pub fn encodeBase(dst: []u8, value: BasePayload) PayloadError!usize {
    if (value.frontier.len > dst.len / 16) return error.PayloadTooLarge;

    var w = PayloadWriter{ .dst = dst };
    for (value.frontier) |component| try w.putU128(component);
    return w.pos;
}

/// Decodes a `Base` payload into `dst` and returns the number of components.
/// The decoder knows no `F`: it writes at most `dst.len` components and fails
/// with `BaseWidthMismatch` when the payload is wider than the destination.
pub fn decodeBase(src: []const u8, dst: []u128) PayloadError!usize {
    if (src.len % 16 != 0) return error.TruncatedPayload;

    const count = src.len / 16;
    if (count > dst.len) return error.BaseWidthMismatch;

    var pos: usize = 0;
    for (dst[0..count]) |*component| {
        component.* = binary.getU128(src[pos..][0..16]) catch return error.TruncatedPayload;
        pos += 16;
    }

    return count;
}

/// Decodes a `Base` payload and requires exactly `expected` components.
pub fn decodeBaseChecked(src: []const u8, dst: []u128, expected: usize) PayloadError!void {
    const count = try decodeBase(src, dst);
    if (count != expected) return error.BaseWidthMismatch;
}

/// Writes an op with no payload: zero bytes.
pub fn encodeEmpty(dst: []u8) PayloadError!usize {
    _ = dst;
    return 0;
}

/// Accepts only the empty payload; the op carries no bytes.
pub fn decodeEmpty(src: []const u8) PayloadError!void {
    if (src.len != 0) return error.TrailingBytes;
}

pub fn encodeNop(dst: []u8) PayloadError!usize {
    return encodeEmpty(dst);
}

pub fn decodeNop(src: []const u8) PayloadError!void {
    return decodeEmpty(src);
}

pub fn encodePulse(dst: []u8) PayloadError!usize {
    return encodeEmpty(dst);
}

pub fn decodePulse(src: []const u8) PayloadError!void {
    return decodeEmpty(src);
}

pub fn encodePulseAck(dst: []u8) PayloadError!usize {
    return encodeEmpty(dst);
}

pub fn decodePulseAck(src: []const u8) PayloadError!void {
    return decodeEmpty(src);
}

pub const EmergencyStopPayload = struct {
    level: u8,
};

pub const DecisionPayload = struct {
    state_id: u128,
    decision: DecisionKind,
};

pub fn encodeEmergencyStop(dst: []u8, value: EmergencyStopPayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.level);
    return w.pos;
}

pub fn decodeEmergencyStop(src: []const u8) PayloadError!EmergencyStopPayload {
    var r = PayloadReader{ .src = src };
    const level = try r.scalar(u8);
    try r.expectEnd();
    return .{ .level = level };
}

/// The decision payload repeats the decided op's `stateID`. A control frame
/// carries no state fields, so this is the only copy on the wire; there is no
/// frame field to compare it with (§3.2).
pub fn encodeDecision(dst: []u8, value: DecisionPayload) PayloadError!usize {
    if (value.state_id == 0) return error.ZeroStateId;

    var w = PayloadWriter{ .dst = dst };
    try w.putU128(value.state_id);
    try w.putScalar(@as(u8, @backingInt(value.decision)));
    return w.pos;
}

pub fn decodeDecision(src: []const u8) PayloadError!DecisionPayload {
    var r = PayloadReader{ .src = src };
    const state_id = try r.getU128();
    if (state_id == 0) return error.ZeroStateId;

    const tag = try r.scalar(u8);
    if (tag > @backingInt(DecisionKind.rejected_already_isolated)) {
        return error.UnknownDecisionKind;
    }
    try r.expectEnd();

    return .{ .state_id = state_id, .decision = @fromBackingInt(tag) };
}

/// The `LogDelivery` oneof tags. These numeric values are the wire tags.
pub const LogDeliveryTag = enum(u8) {
    out_of_date = 0,
    log_data = 1,
    delivery_failure = 2,
};

pub const LogDelivery = union(LogDeliveryTag) {
    out_of_date: struct { state_id: u128 },
    log_data: struct { data: []const u8, final: bool },
    delivery_failure: struct { diag: []const u8 },
};

/// The `SnapshotDelivery` oneof tags. These numeric values are the wire tags.
pub const SnapshotDeliveryTag = enum(u8) {
    snapshot = 0,
    log = 1,
    delivery_failure = 2,
};

pub const SnapshotDelivery = union(SnapshotDeliveryTag) {
    snapshot: struct { data: []const u8, final: bool },
    log: struct { data: []const u8, final: bool },
    delivery_failure: struct { diag: []const u8 },
};

fn writeLogDelivery(w: *PayloadWriter, value: LogDelivery) PayloadError!void {
    switch (value) {
        .out_of_date => |arm| {
            try w.putScalar(@as(u8, @backingInt(LogDeliveryTag.out_of_date)));
            try w.putU128(arm.state_id);
        },
        .log_data => |arm| {
            try w.putScalar(@as(u8, @backingInt(LogDeliveryTag.log_data)));
            try w.putBytes(arm.data);
            try w.putBool(arm.final);
        },
        .delivery_failure => |arm| {
            try w.putScalar(@as(u8, @backingInt(LogDeliveryTag.delivery_failure)));
            try w.putDiag(arm.diag);
        },
    }
}

fn readLogDelivery(r: *PayloadReader) PayloadError!LogDelivery {
    return switch (try r.scalar(u8)) {
        @backingInt(LogDeliveryTag.out_of_date) => .{
            .out_of_date = .{ .state_id = try r.getU128() },
        },
        @backingInt(LogDeliveryTag.log_data) => blk: {
            const data = try r.bytes();
            const final = try r.boolean();
            break :blk .{ .log_data = .{ .data = data, .final = final } };
        },
        @backingInt(LogDeliveryTag.delivery_failure) => .{
            .delivery_failure = .{ .diag = try r.diag() },
        },
        else => error.UnknownOneofTag,
    };
}

fn writeSnapshotDelivery(w: *PayloadWriter, value: SnapshotDelivery) PayloadError!void {
    switch (value) {
        .snapshot => |arm| {
            if (arm.final) return error.SnapshotFinalViolation;
            try w.putScalar(@as(u8, @backingInt(SnapshotDeliveryTag.snapshot)));
            try w.putBytes(arm.data);
            try w.putBool(arm.final);
        },
        .log => |arm| {
            try w.putScalar(@as(u8, @backingInt(SnapshotDeliveryTag.log)));
            try w.putBytes(arm.data);
            try w.putBool(arm.final);
        },
        .delivery_failure => |arm| {
            try w.putScalar(@as(u8, @backingInt(SnapshotDeliveryTag.delivery_failure)));
            try w.putDiag(arm.diag);
        },
    }
}

fn readSnapshotDelivery(r: *PayloadReader) PayloadError!SnapshotDelivery {
    return switch (try r.scalar(u8)) {
        @backingInt(SnapshotDeliveryTag.snapshot) => blk: {
            const data = try r.bytes();
            const final = try r.boolean();
            if (final) return error.SnapshotFinalViolation;
            break :blk .{ .snapshot = .{ .data = data, .final = final } };
        },
        @backingInt(SnapshotDeliveryTag.log) => blk: {
            const data = try r.bytes();
            const final = try r.boolean();
            break :blk .{ .log = .{ .data = data, .final = final } };
        },
        @backingInt(SnapshotDeliveryTag.delivery_failure) => .{
            .delivery_failure = .{ .diag = try r.diag() },
        },
        else => error.UnknownOneofTag,
    };
}

pub fn encodeLogDelivery(dst: []u8, value: LogDelivery) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try writeLogDelivery(&w, value);
    return w.pos;
}

pub fn decodeLogDelivery(src: []const u8) PayloadError!LogDelivery {
    var r = PayloadReader{ .src = src };
    const value = try readLogDelivery(&r);
    try r.expectEnd();
    return value;
}

pub fn encodeSnapshotDelivery(dst: []u8, value: SnapshotDelivery) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try writeSnapshotDelivery(&w, value);
    return w.pos;
}

pub fn decodeSnapshotDelivery(src: []const u8) PayloadError!SnapshotDelivery {
    var r = PayloadReader{ .src = src };
    const value = try readSnapshotDelivery(&r);
    try r.expectEnd();
    return value;
}

pub const DeliverLogPayload = struct {
    host_id: u8,
    after_state_id: u128,
};

pub const DeliverLogResponsePayload = struct {
    host_id: u8,
    seq_id: u32,
    data: LogDelivery,
};

pub const DeliverLogCommitPayload = struct {
    host_id: u8,
    seq_id: u32,
};

pub const DeliverSnapshotPayload = struct {
    host_id: u8,
};

pub const DeliverSnapshotResponsePayload = struct {
    host_id: u8,
    seq_id: u32,
    data: SnapshotDelivery,
};

pub const DeliverSnapshotCommitPayload = struct {
    host_id: u8,
    seq_id: u32,
};

pub fn encodeDeliverLog(dst: []u8, value: DeliverLogPayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.host_id);
    try w.putU128(value.after_state_id);
    return w.pos;
}

pub fn decodeDeliverLog(src: []const u8) PayloadError!DeliverLogPayload {
    var r = PayloadReader{ .src = src };
    const host_id = try r.scalar(u8);
    const after_state_id = try r.getU128();
    try r.expectEnd();
    return .{ .host_id = host_id, .after_state_id = after_state_id };
}

pub fn encodeDeliverLogResponse(dst: []u8, value: DeliverLogResponsePayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.host_id);
    try w.putScalar(value.seq_id);
    try writeLogDelivery(&w, value.data);
    return w.pos;
}

pub fn decodeDeliverLogResponse(src: []const u8) PayloadError!DeliverLogResponsePayload {
    var r = PayloadReader{ .src = src };
    const host_id = try r.scalar(u8);
    const seq_id = try r.scalar(u32);
    const data = try readLogDelivery(&r);
    try r.expectEnd();
    return .{ .host_id = host_id, .seq_id = seq_id, .data = data };
}

pub fn encodeDeliverLogCommit(dst: []u8, value: DeliverLogCommitPayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.host_id);
    try w.putScalar(value.seq_id);
    return w.pos;
}

pub fn decodeDeliverLogCommit(src: []const u8) PayloadError!DeliverLogCommitPayload {
    var r = PayloadReader{ .src = src };
    const host_id = try r.scalar(u8);
    const seq_id = try r.scalar(u32);
    try r.expectEnd();
    return .{ .host_id = host_id, .seq_id = seq_id };
}

pub fn encodeDeliverSnapshot(dst: []u8, value: DeliverSnapshotPayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.host_id);
    return w.pos;
}

pub fn decodeDeliverSnapshot(src: []const u8) PayloadError!DeliverSnapshotPayload {
    var r = PayloadReader{ .src = src };
    const host_id = try r.scalar(u8);
    try r.expectEnd();
    return .{ .host_id = host_id };
}

pub fn encodeDeliverSnapshotResponse(dst: []u8, value: DeliverSnapshotResponsePayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.host_id);
    try w.putScalar(value.seq_id);
    try writeSnapshotDelivery(&w, value.data);
    return w.pos;
}

pub fn decodeDeliverSnapshotResponse(src: []const u8) PayloadError!DeliverSnapshotResponsePayload {
    var r = PayloadReader{ .src = src };
    const host_id = try r.scalar(u8);
    const seq_id = try r.scalar(u32);
    const data = try readSnapshotDelivery(&r);
    try r.expectEnd();
    return .{ .host_id = host_id, .seq_id = seq_id, .data = data };
}

pub fn encodeDeliverSnapshotCommit(dst: []u8, value: DeliverSnapshotCommitPayload) PayloadError!usize {
    var w = PayloadWriter{ .dst = dst };
    try w.putScalar(value.host_id);
    try w.putScalar(value.seq_id);
    return w.pos;
}

pub fn decodeDeliverSnapshotCommit(src: []const u8) PayloadError!DeliverSnapshotCommitPayload {
    var r = PayloadReader{ .src = src };
    const host_id = try r.scalar(u8);
    const seq_id = try r.scalar(u32);
    try r.expectEnd();
    return .{ .host_id = host_id, .seq_id = seq_id };
}

// ---------------------------------------------------------------------------
// Self-delimiting `log_data.data` stream helpers (§3.1)
// ---------------------------------------------------------------------------
//
// A `LogDelivery.log_data.data` byte stream is a concatenation of records:
//
//   [slice: u128le][terminal_status: u8][body_len: uvarint][body]
//
// These helpers are codec-side only: they do not alter the wire layout, the
// existing payload codecs, or `CHUNK_DATA_MAX` (the per-chunk payload data
// capacity). A record body may be larger than one chunk and is split across
// consecutive `log_data` chunks by the sender.

/// The terminal status carried by a stream record. A non-terminal (`none`) or
/// unknown value is a protocol error; only the two terminal values are wire
/// legal.
pub const LogStreamStatus = enum(u8) {
    committed = 1,
    rejected = 2,
};

/// The largest record body a stream record may declare. Every log body fits
/// one consensus operation buffer (`FRAME_CAP`), while a chunk carries at most
/// `CHUNK_DATA_MAX` data bytes, so a legal body may span more than one chunk.
pub const LOG_STREAM_BODY_MAX: usize = FRAME_CAP;

/// The fixed prefix before the body-length varint: `slice: u128le` and
/// `terminal_status: u8`.
pub const LOG_STREAM_FIXED_HEADER: usize = 17;

/// The stream helper failures. `TruncatedStream` means "need more bytes" for
/// an incremental parser; every other tag is a protocol error and terminates
/// the request without mutating state.
pub const LogStreamError = error{
    BufferTooSmall,
    TruncatedStream,
    CorruptLength,
    NonCanonicalLength,
    InvalidStatus,
    BodyTooLong,
    OutOfOrderSlice,
};

/// One decoded stream record. `body` borrows the source buffer.
pub const LogStreamRecord = struct {
    slice: u128,
    status: LogStreamStatus,
    body: []const u8,
};

/// One decoded record header. `body_len` is the declared body length and
/// `header_len` is the total prefix length (fixed header + canonical varint).
pub const LogStreamHeader = struct {
    slice: u128,
    status: LogStreamStatus,
    body_len: usize,
    header_len: usize,
};

/// The result of parsing one complete record from the front of a buffer.
pub const DecodedLogStreamRecord = struct {
    record: LogStreamRecord,
    len: usize,
};

/// The result of incrementally parsing a buffer: `consumed` bytes belong to
/// `records` complete records at the front; the rest is an incomplete record
/// (or an unparsed tail when the output slice was full).
pub const LogStreamParse = struct {
    consumed: usize,
    records: usize,
};

/// Stateful stream parser. It enforces strictly increasing slices across the
/// records of one request; callers keep any unconsumed trailing bytes in their
/// reassembly buffer and re-run `parse` as chunks arrive.
pub const LogStreamParser = struct {
    last_slice: ?u128 = null,

    /// Starts a new request stream.
    pub fn reset(self: *LogStreamParser) void {
        self.last_slice = null;
    }

    /// Validates one record's slice against the previous emitted slice.
    pub fn checkSlice(self: *const LogStreamParser, slice: u128) LogStreamError!void {
        if (self.last_slice) |previous| {
            if (slice <= previous) return error.OutOfOrderSlice;
        }
    }

    /// Parses as many complete records as `src` holds, stopping at an
    /// incomplete record or when `out` is full. Header errors (status, body
    /// length, slice order) are reported as soon as the header has arrived,
    /// even if the record body is still split across chunks.
    pub fn parse(
        self: *LogStreamParser,
        src: []const u8,
        out: []LogStreamRecord,
    ) LogStreamError!LogStreamParse {
        var pos: usize = 0;
        var count: usize = 0;
        while (pos < src.len) {
            if (count == out.len) break;
            const header = decodeLogStreamHeader(src[pos..]) catch |err| switch (err) {
                error.TruncatedStream => break,
                else => return err,
            };
            try self.checkSlice(header.slice);
            const total = header.header_len + header.body_len;
            if (src.len - pos < total) break;

            out[count] = .{
                .slice = header.slice,
                .status = header.status,
                .body = src[pos + header.header_len ..][0..header.body_len],
            };
            self.last_slice = header.slice;
            count += 1;
            pos += total;
        }
        return .{ .consumed = pos, .records = count };
    }
};

/// Encodes one stream record into `dst`. The body length is written as a
/// canonical minimal uvarint and a body over `LOG_STREAM_BODY_MAX` is refused.
pub fn encodeLogStreamRecord(dst: []u8, record: LogStreamRecord) LogStreamError!usize {
    if (record.body.len > LOG_STREAM_BODY_MAX) return error.BodyTooLong;

    const length_len = binary.uvarintLen(@intCast(record.body.len));
    const total = LOG_STREAM_FIXED_HEADER + length_len + record.body.len;
    if (dst.len < total) return error.BufferTooSmall;

    _ = binary.putU128(dst[0..16], record.slice) catch unreachable;
    dst[16] = @backingInt(record.status);
    _ = binary.putUvarint(dst[LOG_STREAM_FIXED_HEADER..], @intCast(record.body.len)) catch unreachable;
    @memcpy(dst[LOG_STREAM_FIXED_HEADER + length_len ..][0..record.body.len], record.body);
    return total;
}

/// Decodes and validates one stream record header from the front of `src`.
/// Returns `TruncatedStream` when the fixed header or the canonical length
/// varint has not fully arrived yet.
pub fn decodeLogStreamHeader(src: []const u8) LogStreamError!LogStreamHeader {
    if (src.len < LOG_STREAM_FIXED_HEADER) return error.TruncatedStream;

    const slice = binary.getU128(src[0..16]) catch unreachable;
    const status = std.enums.fromInt(LogStreamStatus, src[16]) orelse return error.InvalidStatus;

    // Decode the length varint by hand so an unfinished varint can be told
    // apart from an overflowing or malformed one.
    var value: u64 = 0;
    var shift: u32 = 0;
    var length_len: usize = 0;
    var terminated = false;
    while (LOG_STREAM_FIXED_HEADER + length_len < src.len) {
        if (shift >= 64) return error.CorruptLength;
        const byte = src[LOG_STREAM_FIXED_HEADER + length_len];
        const bits: u64 = byte & 0x7f;
        if (shift == 63 and bits > 1) return error.CorruptLength;
        value |= bits << @as(u6, @intCast(shift));
        length_len += 1;
        if (byte & 0x80 == 0) {
            terminated = true;
            break;
        }
        shift += 7;
    }
    if (!terminated) {
        if (src.len - LOG_STREAM_FIXED_HEADER >= 10) return error.CorruptLength;
        return error.TruncatedStream;
    }

    // Only the shortest varint encoding of a length is canonical.
    if (binary.uvarintLen(value) != length_len) return error.NonCanonicalLength;
    const body_len = std.math.cast(usize, value) orelse return error.CorruptLength;
    if (body_len > LOG_STREAM_BODY_MAX) return error.BodyTooLong;

    return .{
        .slice = slice,
        .status = status,
        .body_len = body_len,
        .header_len = LOG_STREAM_FIXED_HEADER + length_len,
    };
}

/// Decodes one complete stream record from the front of `src`. Slice ordering
/// is stateful across records and is enforced by `LogStreamParser`.
pub fn decodeLogStreamRecord(src: []const u8) LogStreamError!DecodedLogStreamRecord {
    const header = try decodeLogStreamHeader(src);
    const total = header.header_len + header.body_len;
    if (src.len < total) return error.TruncatedStream;
    return .{
        .record = .{
            .slice = header.slice,
            .status = header.status,
            .body = src[header.header_len..total],
        },
        .len = total,
    };
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

comptime {
    if (@import("builtin").is_test) {
        @import("cluster_transport_test.zig").run(@This());
    }
}
