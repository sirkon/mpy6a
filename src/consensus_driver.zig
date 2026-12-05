//! The consensus log's behaviour: record bodies, admission and the `dev` apply
//! path.
//!
//! The driver owns no memory of its own. Logs and operation buffers come from
//! `resources.Controller.initConsensus`, data sets from `initIndexState`, and
//! the WAL writer from the controller's pair table. Every entry point is
//! thread-local: the index thread is the only caller, so there are no locks
//! and no atomics.

const std = @import("std");
const binary = @import("binary.zig");
const cluster_transport = @import("cluster_transport.zig");
const replay_queue = @import("replay_queue.zig");
const resources = @import("resources.zig");
const state = @import("state.zig");

pub const Envelope = cluster_transport.CommitEnvelope;

/// One log record's operation. The tag lives in `state.LogOpTag`; this union
/// gives each tag its fields. Due times are absolute `CLOCK_REALTIME`
/// nanoseconds: the author of the record computes them, so applying a record
/// never reads the clock.
pub const Create = struct { compensator: []const u8, payload: []const u8 };
pub const Append = struct { session_id: u128, payload: []const u8 };
pub const Overwrite = struct { session_id: u128, payload: []const u8 };
pub const Close = struct { session_id: u128 };
/// The client's `Repeat` carries relative `timeout_seconds`; the record the
/// author writes carries the absolute due time it computed from them.
pub const Repeat = struct { session_id: u128, retry_time: u64 };
pub const Compensate = struct { new_id: u128, original_id: u128 };
pub const Isolate = struct { host_id: u8, lost_host_state_id: u128 };
pub const Capture = struct {
    lost_host_id: u8,
    host_id: u8,
    host_state_id: u128,
    n: u32,
    retry_time: u64,
};
pub const CaptureCompensate = struct { lost_host_id: u8, host_id: u8, host_state_id: u128, n: u32 };
pub const CaptureFinish = struct { lost_host_id: u8, host_id: u8, host_state_id: u128 };
/// Moves the archived head's due time. No session id: the addressee is
/// whatever sits at the queue's head when the record applies.
pub const Delay = struct { retry_time: u64 };
/// Parks one active session with the author's due time. `bump` raises
/// `retry_count`: only a delivery attempt that had started says so.
pub const Park = struct { session_id: u128, retry_time: u64, bump: bool };
pub const Base = struct { frontier: []const u128 };

pub const LogOp = union(enum) {
    create: Create,
    append: Append,
    overwrite: Overwrite,
    close: Close,
    repeat: Repeat,
    compensate: Compensate,
    isolate: Isolate,
    capture: Capture,
    capture_compensate: CaptureCompensate,
    capture_finish: CaptureFinish,
    delay: Delay,
    park: Park,
    nop: void,
    base: Base,
};

pub fn tagOf(op: LogOp) state.LogOpTag {
    return switch (op) {
        .create => .create,
        .append => .append,
        .overwrite => .overwrite,
        .close => .close,
        .repeat => .repeat,
        .compensate => .compensate,
        .isolate => .isolate,
        .capture => .capture,
        .capture_compensate => .capture_compensate,
        .capture_finish => .capture_finish,
        .delay => .delay,
        .park => .park,
        .nop => .nop,
        .base => .base,
    };
}

/// One WAL record a cold start replays: the full state index and the body
/// exactly as `encodeLogBody` wrote it.
pub const RecoveryRecord = struct {
    slice: u128,
    body: []const u8,
};

/// One log's replay tail. Tails are read by the caller, which owns the bodies
/// until `recover` copies them into ring buffers.
pub const RecoveryTail = struct {
    host: u8,
    records: []const RecoveryRecord,
};

/// One decision bit recovered from some record's envelope.
const Decision = struct {
    slice: u128,
    status: state.OpStatus,
};

fn decisionLessThan(_: void, a: Decision, b: Decision) bool {
    return a.slice < b.slice;
}

fn findDecision(sorted: []const Decision, slice: u128) ?state.OpStatus {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid].slice < slice) {
            lo = mid + 1;
        } else if (sorted[mid].slice > slice) {
            hi = mid;
        } else {
            return sorted[mid].status;
        }
    }
    return null;
}

fn tagOfRecord(body: []const u8) binary.Error!state.LogOpTag {
    if (body.len == 0) return error.CorruptInput;
    return std.enums.fromInt(state.LogOpTag, body[0]) orelse error.CorruptInput;
}

/// One chain command in the form the vote and apply paths consume. The
/// command's source is where the sessions are stored, not their runtime
/// state: `capture` takes the order list, `capture_compensate` takes the
/// replay queue. `retry_time` is meaningful for `capture` only.
pub const ChainCommand = struct {
    pub const Kind = enum { capture, capture_compensate, capture_finish };

    kind: Kind,
    lost_host: u8,
    host_id: u8,
    host_state_id: u128,
    n: u32,
    retry_time: u64 = 0,
};

/// The chain-command form of a decoded record, or null for every other kind.
/// The index's vote path uses the same mapping as the driver's apply path.
pub fn chainCommandOf(op: LogOp) ?ChainCommand {
    return switch (op) {
        .capture => |v| .{
            .kind = .capture,
            .lost_host = v.lost_host_id,
            .host_id = v.host_id,
            .host_state_id = v.host_state_id,
            .n = v.n,
            .retry_time = v.retry_time,
        },
        .capture_compensate => |v| .{
            .kind = .capture_compensate,
            .lost_host = v.lost_host_id,
            .host_id = v.host_id,
            .host_state_id = v.host_state_id,
            .n = v.n,
        },
        .capture_finish => |v| .{
            .kind = .capture_finish,
            .lost_host = v.lost_host_id,
            .host_id = v.host_id,
            .host_state_id = v.host_state_id,
            .n = 0,
        },
        else => null,
    };
}

pub const LogBodyError = binary.Error || error{
    InvalidEnvelope,
    BaseWidthMismatch,
    ZeroCount,
};

pub const DecodedLog = struct {
    op: LogOp,
    envelope: ?cluster_transport.EnvelopeView = null,
};

/// Encodes one record body:
/// `op_tag: u8 || payload_len: uvarint || payload || no_of_decisions: u16 ||
/// [start_state_idx: u128 || decisions]?`.
pub fn encodeLogBody(w: *binary.Writer, op: LogOp, envelope: ?Envelope) LogBodyError!void {
    const tag = tagOf(op);
    try w.putScalar(@backingInt(tag));

    const payload_start = w.pos + 10;
    if (w.dst.len < payload_start) return error.BufferTooSmall;

    var payload = binary.Writer.init(w.dst[payload_start..]);
    switch (op) {
        .create => |v| try putLogCreate(&payload, v),
        .append => |v| try putLogAppend(&payload, v),
        .overwrite => |v| try putLogOverwrite(&payload, v),
        .close => |v| try putLogClose(&payload, v),
        .repeat => |v| try putLogRepeat(&payload, v),
        .compensate => |v| try putLogCompensate(&payload, v),
        .isolate => |v| try putLogIsolate(&payload, v),
        .capture => |v| try putLogCapture(&payload, v),
        .capture_compensate => |v| try putLogCaptureCompensate(&payload, v),
        .capture_finish => |v| try putLogCaptureFinish(&payload, v),
        .delay => |v| try putLogDelay(&payload, v),
        .park => |v| try putLogPark(&payload, v),
        .nop => {},
        .base => |v| try putLogBase(&payload, v),
    }

    const payload_len = payload.pos;
    const prefix = try binary.putUvarint(w.dst[w.pos..], payload_len);
    const body = w.dst[payload_start..][0..payload_len];
    std.mem.copyForwards(u8, w.dst[w.pos + prefix ..][0..payload_len], body);
    w.pos += prefix + payload_len;

    const count: u16 = if (envelope) |e| e.no_of_decisions else 0;
    if (envelope) |e| {
        if (count == 0) {
            if (e.decisions.len != 0) return error.InvalidEnvelope;
        } else if (e.decisions.len != cluster_transport.decisionBytes(count)) {
            return error.InvalidEnvelope;
        }
    }

    try w.putScalar(count);
    if (count == 0) return;

    const e = envelope.?;
    try w.putU128(e.start_state_idx);
    const decisions_start = w.pos;
    try w.put(e.decisions);

    const used: u3 = @intCast(count % 8);
    if (used != 0) {
        w.dst[decisions_start + e.decisions.len - 1] &= (@as(u8, 1) << used) - 1;
    }
}

/// Decodes one record body. `frontier_scratch` is the destination of a `base`
/// payload and must therefore have `F` components; other kinds ignore it.
pub fn decodeLogBody(r: *binary.Reader, frontier_scratch: []u128) LogBodyError!DecodedLog {
    const tag_byte = try r.getScalar(u8);
    const tag = std.enums.fromInt(state.LogOpTag, tag_byte) orelse return error.CorruptInput;

    const payload_len = try r.getUvarint();
    const payload_size = std.math.cast(usize, payload_len) orelse return error.CorruptInput;
    const payload = try r.take(payload_size);

    var pr = binary.Reader.init(payload);
    const op: LogOp = switch (tag) {
        .create => .{ .create = try getLogCreate(&pr) },
        .append => .{ .append = try getLogAppend(&pr) },
        .overwrite => .{ .overwrite = try getLogOverwrite(&pr) },
        .close => .{ .close = try getLogClose(&pr) },
        .repeat => .{ .repeat = try getLogRepeat(&pr) },
        .compensate => .{ .compensate = try getLogCompensate(&pr) },
        .isolate => .{ .isolate = try getLogIsolate(&pr) },
        .capture => .{ .capture = try getLogCapture(&pr) },
        .capture_compensate => .{ .capture_compensate = try getLogCaptureCompensate(&pr) },
        .capture_finish => .{ .capture_finish = try getLogCaptureFinish(&pr) },
        .delay => .{ .delay = try getLogDelay(&pr) },
        .park => .{ .park = try getLogPark(&pr) },
        .nop => .nop,
        .base => .{ .base = try getLogBase(&pr, frontier_scratch) },
    };
    try pr.expectEnd();

    const count = try r.getScalar(u16);
    if (count == 0) {
        try r.expectEnd();
        return .{ .op = op };
    }

    const start = try r.getU128();
    const decisions = try r.take(cluster_transport.decisionBytes(count));
    try r.expectEnd();
    return .{
        .op = op,
        .envelope = .{
            .no_of_decisions = count,
            .start_state_idx = start,
            .decisions = decisions,
        },
    };
}

fn putLogCreate(w: *binary.Writer, v: anytype) binary.Error!void {
    try w.putBytes(v.compensator);
    try w.putBytes(v.payload);
}

fn putLogAppend(w: *binary.Writer, v: anytype) binary.Error!void {
    try w.putU128(v.session_id);
    try w.putBytes(v.payload);
}

fn putLogOverwrite(w: *binary.Writer, v: anytype) binary.Error!void {
    try w.putU128(v.session_id);
    try w.putBytes(v.payload);
}

fn putLogClose(w: *binary.Writer, v: anytype) binary.Error!void {
    try w.putU128(v.session_id);
}

fn putLogRepeat(w: *binary.Writer, v: anytype) binary.Error!void {
    try w.putU128(v.session_id);
    try w.putScalar(v.retry_time);
}

fn putLogCompensate(w: *binary.Writer, v: anytype) binary.Error!void {
    try w.putU128(v.new_id);
    try w.putU128(v.original_id);
}

fn putLogIsolate(w: *binary.Writer, v: anytype) binary.Error!void {
    try w.putScalar(v.host_id);
    try w.putU128(v.lost_host_state_id);
}

fn putLogCapture(w: *binary.Writer, v: anytype) LogBodyError!void {
    if (v.n == 0) return error.ZeroCount;
    try w.putScalar(v.lost_host_id);
    try w.putScalar(v.host_id);
    try w.putU128(v.host_state_id);
    try w.putScalar(v.n);
    try w.putScalar(v.retry_time);
}

fn putLogCaptureCompensate(w: *binary.Writer, v: anytype) LogBodyError!void {
    if (v.n == 0) return error.ZeroCount;
    try w.putScalar(v.lost_host_id);
    try w.putScalar(v.host_id);
    try w.putU128(v.host_state_id);
    try w.putScalar(v.n);
}

fn putLogDelay(w: *binary.Writer, v: anytype) binary.Error!void {
    try w.putScalar(v.retry_time);
}

fn putLogPark(w: *binary.Writer, v: anytype) binary.Error!void {
    try w.putU128(v.session_id);
    try w.putScalar(v.retry_time);
    try w.putScalar(@as(u8, @intFromBool(v.bump)));
}

fn putLogCaptureFinish(w: *binary.Writer, v: anytype) binary.Error!void {
    try w.putScalar(v.lost_host_id);
    try w.putScalar(v.host_id);
    try w.putU128(v.host_state_id);
}

fn putLogBase(w: *binary.Writer, v: anytype) binary.Error!void {
    for (v.frontier) |component| try w.putU128(component);
}

fn getLogCreate(r: *binary.Reader) binary.Error!Create {
    return .{
        .compensator = try r.getBytes(),
        .payload = try r.getBytes(),
    };
}

fn getLogAppend(r: *binary.Reader) binary.Error!Append {
    return .{
        .session_id = try r.getU128(),
        .payload = try r.getBytes(),
    };
}

fn getLogOverwrite(r: *binary.Reader) binary.Error!Overwrite {
    return .{
        .session_id = try r.getU128(),
        .payload = try r.getBytes(),
    };
}

fn getLogClose(r: *binary.Reader) binary.Error!Close {
    return .{ .session_id = try r.getU128() };
}

fn getLogRepeat(r: *binary.Reader) binary.Error!Repeat {
    return .{
        .session_id = try r.getU128(),
        .retry_time = try r.getScalar(u64),
    };
}

fn getLogCompensate(r: *binary.Reader) binary.Error!Compensate {
    return .{
        .new_id = try r.getU128(),
        .original_id = try r.getU128(),
    };
}

fn getLogIsolate(r: *binary.Reader) binary.Error!Isolate {
    return .{
        .host_id = try r.getScalar(u8),
        .lost_host_state_id = try r.getU128(),
    };
}

fn getLogCapture(r: *binary.Reader) LogBodyError!Capture {
    const lost_host_id = try r.getScalar(u8);
    const host_id = try r.getScalar(u8);
    const host_state_id = try r.getU128();
    const n = try r.getScalar(u32);
    if (n == 0) return error.ZeroCount;
    return .{
        .lost_host_id = lost_host_id,
        .host_id = host_id,
        .host_state_id = host_state_id,
        .n = n,
        .retry_time = try r.getScalar(u64),
    };
}

fn getLogCaptureCompensate(r: *binary.Reader) LogBodyError!CaptureCompensate {
    const lost_host_id = try r.getScalar(u8);
    const host_id = try r.getScalar(u8);
    const host_state_id = try r.getU128();
    const n = try r.getScalar(u32);
    if (n == 0) return error.ZeroCount;
    return .{
        .lost_host_id = lost_host_id,
        .host_id = host_id,
        .host_state_id = host_state_id,
        .n = n,
    };
}

fn getLogCaptureFinish(r: *binary.Reader) binary.Error!CaptureFinish {
    return .{
        .lost_host_id = try r.getScalar(u8),
        .host_id = try r.getScalar(u8),
        .host_state_id = try r.getU128(),
    };
}

fn getLogDelay(r: *binary.Reader) binary.Error!Delay {
    return .{ .retry_time = try r.getScalar(u64) };
}

fn getLogPark(r: *binary.Reader) binary.Error!Park {
    const session_id = try r.getU128();
    const retry_time = try r.getScalar(u64);
    const bump = try r.getScalar(u8);
    if (bump > 1) return error.CorruptInput;
    return .{ .session_id = session_id, .retry_time = retry_time, .bump = bump == 1 };
}

fn getLogBase(r: *binary.Reader, frontier_scratch: []u128) LogBodyError!Base {
    if (frontier_scratch.len * 16 != r.src.len) return error.BaseWidthMismatch;
    for (frontier_scratch) |*component| component.* = try r.getU128();
    return .{ .frontier = frontier_scratch };
}

/// One accepted position, ready to be written. The record body is a slice of
/// an operation buffer owned by the controller until the position is applied.
pub const Plan = struct {
    host: u8,
    position: u64,
    slice: u128,
    floor: u128,
    body: []u8,
    kind: state.LogOpTag,
    new_tail: u64,
};

pub const PlanSeq = struct {
    len: u8 = 0,
    items: [2]Plan = undefined,

    pub fn one(plan: Plan) PlanSeq {
        return .{ .len = 1, .items = .{ plan, undefined } };
    }

    pub fn two(first: Plan, second: Plan) PlanSeq {
        return .{ .len = 2, .items = .{ first, second } };
    }

    pub fn slice(self: *const PlanSeq) []const Plan {
        return self.items[0..self.len];
    }
};

pub const PlanError = error{
    Backpressured,
    Overflow,
} || LogBodyError || std.mem.Allocator.Error;

pub const ApplyError = resources.Controller.IndexError || binary.Error || LogBodyError || error{Overflow};

/// The verdict an operation gets before it is planned. `ok` lets the caller
/// call `onMutation`; a verdict is terminal, costs no slice and writes
/// nothing, because the operation never reaches the log.
pub const Admission = union(enum) {
    ok,
    verdict: cluster_transport.DecisionKind,
};

pub const AdmissionError = error{Backpressured};

/// The connection pool as the wheel ticker sees it. The pool lives with the
/// client connections on the index thread, which the driver does not touch, so
/// the ticker receives three narrow answers instead of a pointer to it.
pub const TickerView = struct {
    ctx: *anyopaque,
    /// Whether `compensator_id` has a live connection the policy allows: a
    /// green one, a yellow one, or a red one under `ignore_red`.
    has_suitable: *const fn (*anyopaque, compensator_id: u16) bool,
    /// The first address of `compensator_id` with no live connection, in the
    /// config's order; null when every address is claimed.
    free_addr: *const fn (*anyopaque, compensator_id: u16) ?u8,
    /// Asks the front for a dial at `addr_idx` of `compensator_id`. Sent only
    /// after the head's delay record was planned.
    request_addr: *const fn (*anyopaque, compensator_id: u16, addr_idx: u8) void,
};

/// Adds one config interval to an absolute due time. Non-positive intervals
/// are config errors caught at load; reaching one here is an overflow of the
/// schedule, not a valid plan.
fn plusDelay(now: u64, delay_ns: i64) PlanError!u64 {
    if (delay_ns <= 0) return error.Overflow;
    return std.math.add(u64, now, @as(u64, @intCast(delay_ns)));
}

/// The host restart of 6.4: self-isolation, waiting for its own
/// `CaptureFinish`, and finalization before user operations resume.
pub const RestartPhase = enum {
    idle,
    isolating,
    awaiting_capture,
    finalizing,
    awaiting_finalize,
    operational,
};

pub const Restart = struct {
    phase: RestartPhase = .idle,
    host: u8 = 0,
    epoch: u32 = 0,
};

/// The index logic of one index thread: its `F` logs and their data sets.
pub const IndexLogic = struct {
    ctrl: *resources.Controller,
    consensus: *resources.Controller.Consensus,
    states: []*state.IndexState,
    index_idx: u16,
    logs: []state.Log,
    restart: Restart = .{},
    /// The carrier built by `onBatchEnd` and not yet committed: its position
    /// and the number of verdicts its envelope covers. `commitMutation`
    /// covers them once the record is on the log.
    carrier: Carrier = .{},
    /// §7.4: the last record this ticker planned. While that session is still
    /// the queue head and the record's verdict is undecided, no second plan is
    /// made for it.
    ticker_last: ?TickerLast = null,
    /// The sessions whose `compensate` record applied on this thread's own log
    /// and which the index has not picked up yet. The driver owns no delivery
    /// state; it only reports which sessions became live compensations.
    compensated: [max_compensated]u128 = undefined,
    compensated_len: usize = 0,

    /// One apply cannot free more sessions than a record carries, and a batch
    /// applies at most the log window, so this bound is a guard against a leak.
    pub const max_compensated: usize = 16;

    const Carrier = struct {
        position: u64 = 0,
        count: u16 = 0,
    };

    const TickerLast = struct {
        position: u64,
        session_id: u128,
    };

    pub fn init(
        ctrl: *resources.Controller,
        consensus: *resources.Controller.Consensus,
        states: []*state.IndexState,
        index_idx: u16,
    ) IndexLogic {
        std.debug.assert(states.len == consensus.logs.len);
        return .{
            .ctrl = ctrl,
            .consensus = consensus,
            .states = states,
            .index_idx = index_idx,
            .logs = consensus.logs,
        };
    }

    fn isDev(self: *const IndexLogic) bool {
        return self.ctrl.cfg.cluster == null;
    }

    fn quorum(self: *const IndexLogic) u16 {
        return @intCast(self.logs.len / 2 + 1);
    }

    fn previousSlice(self: *const IndexLogic, host: u8) u128 {
        const st = self.states[host];
        const log = &self.logs[host];
        if (log.status.tail == log.status.head) return st.state;

        const previous = log.ring.retainedAt(log.status.tail - 1) orelse
            return st.state;
        // After the epoch rose, the ring still holds the old epoch's tail.
        // The next record belongs to the new epoch and counts from its start.
        if (state.epochOf(previous.slice) != state.epochOf(st.state)) return st.state;
        return previous.slice;
    }

    fn baseDue(self: *const IndexLogic, host: u8, slice: u128) bool {
        const log = &self.logs[host];
        const installed: u128 = if (log.base) |base| base.slice else 0;
        const anchor = @max(log.base_seq, installed);
        if (slice < anchor) return false;
        return slice - anchor >= @as(u128, self.ctrl.cfg.base_interval);
    }

    fn computeFrontier(self: *const IndexLogic, dst: []u128) void {
        for (dst, 0..) |*component, host| {
            component.* = if (self.states[host].applied.len != 0)
                self.states[host].applied[host]
            else
                self.states[host].state;
        }
    }

    /// Plans one mutation. Nothing is written and no ring moves: the caller
    /// writes every plan in order and then calls `commitMutation`. Refusal
    /// before the return leaves the log, both rings, the counters and the
    /// sessions untouched.
    pub fn onMutation(self: *IndexLogic, host: u8, op: LogOp) PlanError!PlanSeq {
        std.debug.assert(host < self.logs.len);
        const log = &self.logs[host];

        if (!log.canAccept()) return error.Backpressured;

        const position = log.status.tail;
        const floor = self.previousSlice(host);
        const base_slice = try std.math.add(u128, floor, 1);
        const want_base = switch (op) {
            .nop, .base => false,
            else => self.baseDue(host, base_slice),
        };
        const extra: u64 = if (want_base) 1 else 0;
        const limit = log.status.head + log.status.window() - 2;
        if (try std.math.add(u64, position, extra) > limit) return error.Backpressured;

        const slice = try std.math.add(u128, base_slice, extra);

        // Placement fencing: a slice the local terminal already cut off is
        // never put on the ring.
        if (!self.mayApply(host, slice)) return error.Backpressured;

        var base_plan: Plan = undefined;
        var base_buffer: ?[]u8 = null;
        errdefer if (base_buffer) |allocated| self.ctrl.freeOpBuffer(self.consensus, allocated);
        if (want_base) {
            var frontier: [256]u128 = undefined;
            if (self.logs.len > frontier.len) return error.Overflow;
            self.computeFrontier(frontier[0..self.logs.len]);

            const allocated = try self.ctrl.allocOpBuffer(self.consensus);
            base_buffer = allocated;

            var bw = binary.Writer.init(allocated);
            try encodeLogBody(&bw, .{ .base = .{ .frontier = frontier[0..self.logs.len] } }, null);
            base_plan = .{
                .host = host,
                .position = position,
                .slice = base_slice,
                .floor = floor,
                .body = allocated[0..bw.pos],
                .kind = .base,
                .new_tail = position + 1,
            };
        }

        const buffer = try self.ctrl.allocOpBuffer(self.consensus);
        errdefer self.ctrl.freeOpBuffer(self.consensus, buffer);

        var w = binary.Writer.init(buffer);
        try encodeLogBody(&w, op, null);

        const plan = Plan{
            .host = host,
            .position = position + extra,
            .slice = slice,
            .floor = if (want_base) base_slice else floor,
            .body = buffer[0..w.pos],
            .kind = tagOf(op),
            .new_tail = position + extra + 1,
        };
        return if (want_base) PlanSeq.two(base_plan, plan) else PlanSeq.one(plan);
    }

    /// Puts the planned positions on both rings. In `dev` the record applies
    /// immediately and its slot leaves the ring; otherwise the status is
    /// settled by `placed` and application waits for the decision path.
    pub fn commitMutation(self: *IndexLogic, plans: []const Plan, placed: u16) void {
        const dev = self.isDev();
        const q = self.quorum();

        for (plans) |plan| {
            const log = &self.logs[plan.host];
            std.debug.assert(log.status.tail == plan.position);

            const pushed = log.pushSlot();
            const entry = log.entry(plan.position);
            entry.* = .{ .slice = plan.slice, .body = plan.body, .kind = plan.kind };

            if (dev) {
                pushed.slot.decide(.committed);
            } else if (plan.kind == .nop or plan.kind == .base) {
                pushed.slot.decide(.committed);
            } else {
                pushed.slot.notePlaced(placed, q);
                if (pushed.slot.status == .none) {
                    log.counters.positions_awaiting_quorum += 1;
                } else if (pushed.slot.status == .rejected) {
                    log.counters.rejected_by_delivery_loss += 1;
                }
            }
            if (plan.kind == .base) log.base_seq = plan.slice;

            // The carrier's envelope now has a durable home: its verdicts
            // leave the status ring.
            if (self.carrier.position == plan.position and self.carrier.count != 0) {
                log.cover(self.carrier.count);
                self.carrier = .{};
            }

            if (!dev) continue;

            std.debug.assert(log.status.head == plan.position);
            self.applyPlan(plan) catch |err|
                std.debug.panic("consensus apply failed: {s}", .{@errorName(err)});
            self.noteApplied(plan.host, plan.slice);
            log.decided_head = plan.position;
            log.applied_head = plan.position;
            log.cover(1);
            self.ctrl.freeOpBuffer(self.consensus, plan.body);
            entry.body = &.{};
            _ = log.ring.popFront();
        }
    }

    fn applyPlan(self: *IndexLogic, plan: Plan) ApplyError!void {
        if (plan.kind == .base) {
            var r = binary.Reader.init(plan.body);
            var frontier: [256]u128 = undefined;
            if (self.logs.len > frontier.len) return error.CorruptInput;
            const decoded = try decodeLogBody(&r, frontier[0..self.logs.len]);
            const record = switch (decoded.op) {
                .base => |value| value,
                else => return error.CorruptInput,
            };
            try self.ctrl.installBase(&self.logs[plan.host], plan.slice, record.frontier);
            return;
        }
        if (!plan.kind.mutatesState()) return;

        var r = binary.Reader.init(plan.body);
        const decoded = try decodeLogBody(&r, &.{});
        switch (decoded.op) {
            .compensate => |record| try self.applyCompensate(plan.host, plan.slice, record),
            .delay => |record| try self.applyDelay(plan.host, plan.slice, record),
            .park => |record| try self.applyPark(plan.host, plan.slice, record),
            else => {
                const outcome = applyDecoded(self.ctrl, self.states[plan.host], plan.slice, decoded.op) catch |err| {
                    self.ctrl.noteOutcome(self.index_idx, plan.host, plan.position, .{ .rejected = .internal });
                    return err;
                };
                if (outcome) |value| self.ctrl.noteOutcome(self.index_idx, plan.host, plan.position, value);
            },
        }
    }

    /// Admission in front of `onMutation`. The epoch invariant lives here: a
    /// session id absent from the data set, or one minted in another epoch,
    /// gets a terminal `rejected_you_are_late` without consuming a slice. A
    /// restarted host refuses user operations until its chain finishes.
    pub fn admit(self: *IndexLogic, host: u8, op: LogOp) AdmissionError!Admission {
        std.debug.assert(host < self.states.len);

        const user: bool = switch (op) {
            .create, .append, .overwrite, .close, .repeat => true,
            else => false,
        };
        if (user and
            self.restart.host == host and
            self.restart.phase != .idle and
            self.restart.phase != .operational)
        {
            return error.Backpressured;
        }

        const session_id: ?u128 = switch (op) {
            .append => |v| v.session_id,
            .overwrite => |v| v.session_id,
            .close => |v| v.session_id,
            .repeat => |v| v.session_id,
            else => null,
        };
        const id = session_id orelse return .ok;

        const st = self.states[host];
        if (st.sessions.get(id) == null) {
            return .{ .verdict = .rejected_you_are_late };
        }
        if (state.epochOf(id) != state.epochOf(st.state)) {
            return .{ .verdict = .rejected_you_are_late };
        }
        return .ok;
    }

    /// One mirror's vote for an isolation record it just received. The memory
    /// behind the vote is the local replica of every log: an `Isolate` record
    /// of the same epoch with a different terminal slice, decided or still
    /// pending, blocks a second opponent. Commands with the same terminal
    /// slice are the same isolation and do not compete.
    pub fn voteIsolate(
        self: *IndexLogic,
        isolated: u8,
        s_final: u128,
    ) cluster_transport.DecisionKind {
        std.debug.assert(isolated < self.states.len);
        const epoch = state.epochOf(s_final);

        if (state.epochOf(self.states[isolated].state) != epoch) {
            return .rejected_you_are_late;
        }

        // A decided or pending record of the isolated host above the terminal
        // slice would be cut off by this isolation, so it cannot be confirmed.
        const host_log = &self.logs[isolated];
        var pos = host_log.status.head;
        while (pos < host_log.status.tail) : (pos += 1) {
            if (host_log.status.atConst(pos).status == .rejected) continue;
            const entry = host_log.ring.retainedAt(pos) orelse continue;
            if (entry.slice > s_final and state.epochOf(entry.slice) == epoch) {
                return .rejected_you_are_late;
            }
        }

        // Decided isolations of the same `(host, epoch)` in any author's
        // registry make a second decision impossible.
        for (self.logs) |*log| {
            var it = log.registry.iterator();
            while (it.next()) |bucket| {
                if (bucket.key.host != isolated or bucket.key.epoch != epoch) continue;
                if (bucket.val.slice == s_final) continue;
                return .rejected_already_isolated;
            }
        }

        // Pending competitor: the replica of its author's log is the promise.
        for (self.logs) |*log| {
            var pending = log.status.head;
            while (pending < log.status.tail) : (pending += 1) {
                if (log.status.atConst(pending).status == .rejected) continue;
                const entry = log.ring.retainedAt(pending) orelse continue;
                if (entry.kind != .isolate) continue;

                var r = binary.Reader.init(entry.body);
                const decoded = decodeLogBody(&r, &.{}) catch continue;
                const other = switch (decoded.op) {
                    .isolate => |v| v,
                    else => continue,
                };
                if (other.host_id != isolated) continue;
                if (state.epochOf(other.lost_host_state_id) != epoch) continue;
                if (other.lost_host_state_id == s_final) continue;
                return .rejected_already_isolated;
            }
        }

        return .confirmed;
    }

    /// The capture chain of `lost_host`'s isolated epoch, if its initial
    /// isolation was applied locally. Only the author of that isolation keeps
    /// the history, so the map lives in exactly one log's replica.
    fn chainOf(self: *IndexLogic, lost_host: u8, epoch: u32) ?*state.ChainState {
        const key = state.ChainKey{ .lost_host = lost_host, .epoch = epoch };
        for (self.logs) |*log| {
            if (log.chains.getPtr(key)) |chain| return chain;
        }
        return null;
    }

    /// Whether `(host, slice)` is a point at the chain's current position:
    /// its last committed command, or an applied command whose verdict was
    /// rejected since then. A rejected command does not move the position, so
    /// its point is as current as its predecessor's.
    fn currentPoint(chain: *const state.ChainState, host: u8, slice: u128) bool {
        if (chain.last_host == host and chain.last_state == slice) return true;
        for (chain.parked.items) |point| {
            if (point.host == host and point.slice == slice) return true;
        }
        return false;
    }

    /// How many sessions one command of `kind` can take from the isolated
    /// data set. The source is the storage, not the runtime state: `capture`
    /// walks the order list, `capture_compensate` walks the replay queue.
    fn sourceLength(st: *const state.IndexState, kind: ChainCommand.Kind) usize {
        return switch (kind) {
            .capture => st.order.len(),
            .capture_compensate => st.replay_queue.count(),
            .capture_finish => 0,
        };
    }

    /// A mirror's vote on one chain command. Confirmation follows the
    /// uniqueness rule of 7.3: the point is at the current position, the
    /// command asks for no more sessions than its source holds, and no other
    /// applied or pending command of the same chain shares that position.
    pub fn voteCapture(
        self: *IndexLogic,
        author: u8,
        position: u64,
        cmd: ChainCommand,
    ) cluster_transport.DecisionKind {
        if (cmd.lost_host >= self.states.len or cmd.host_id >= self.logs.len) {
            return .rejected_you_are_late;
        }
        if (cmd.kind != .capture_finish and cmd.n == 0) return .rejected_you_are_late;

        const st = self.states[cmd.lost_host];
        if (st.terminal == 0) return .rejected_you_are_late;
        const epoch = state.epochOf(st.terminal);
        const chain = self.chainOf(cmd.lost_host, epoch) orelse return .rejected_you_are_late;

        if (!currentPoint(chain, cmd.host_id, cmd.host_state_id)) {
            return .rejected_you_are_late;
        }

        if (cmd.kind == .capture_finish) {
            if (st.order.len() != 0 or st.replay_queue.count() != 0) {
                return .rejected_you_are_late;
            }
            return .confirmed;
        }

        if (cmd.n > sourceLength(st, cmd.kind)) return .rejected_you_are_late;

        if (self.competingChainCommand(author, position, cmd, chain)) {
            return .rejected_you_are_late;
        }
        return .confirmed;
    }

    fn competingChainCommand(
        self: *const IndexLogic,
        author: u8,
        position: u64,
        cmd: ChainCommand,
        chain: *const state.ChainState,
    ) bool {
        for (self.logs, 0..) |*log, log_idx| {
            // Applied positions have left the op ring; only live ones still
            // carry a body to compare.
            var pos = @max(log.status.head, log.ring.head);
            while (pos < log.status.tail) : (pos += 1) {
                if (log_idx == author and pos == position) continue;
                if (log.status.atConst(pos).status == .rejected) continue;

                const entry = log.ring.atConst(pos);
                switch (entry.kind) {
                    .capture, .capture_compensate, .capture_finish => {},
                    else => continue,
                }
                var r = binary.Reader.init(entry.body);
                const decoded = decodeLogBody(&r, &.{}) catch continue;
                const other = chainCommandOf(decoded.op) orelse continue;
                if (other.lost_host != cmd.lost_host) continue;
                if (!currentPoint(chain, other.host_id, other.host_state_id)) continue;
                return true;
            }
        }
        return false;
    }

    /// The wheel ticker's compensation step: when the replay queue's head is
    /// due, plan one record that moves it. `view` is the connection pool the
    /// driver cannot reach: whether the head's name has a live connection,
    /// which address of the name is still unclaimed, and how to ask the front
    /// for one.
    ///
    /// Branch order is significant (§7.5): a suitable connection compensates,
    /// a free address is dialled after the head is delayed, and otherwise the
    /// head is parked without delivery. A name that left the registry since the
    /// session was created closes it terminally.
    pub fn onWheelTicker(
        self: *IndexLogic,
        host: u8,
        view: TickerView,
    ) PlanError!?PlanSeq {
        const st = self.states[host];
        const queue = &st.replay_queue;
        const now = resources.nowRealtimeNs();
        const retry_time = (try queue.peekRetryTime()) orelse return null;
        if (retry_time > now) return null;

        const original_id = (try queue.peekSessionId()) orelse return null;

        if (self.tickerGuarded(host, original_id)) return null;

        const head = (try queue.peek()) orelse return null;
        const name = try replay_queue.compensatorOf(head);
        const cid = self.ctrl.compensatorIdOf(name);

        if (cid == 0) {
            return try self.planWheel(host, original_id, .{
                .close = .{ .session_id = original_id },
            });
        }

        if (view.has_suitable(view.ctx, cid)) {
            const next = try std.math.add(u128, self.previousSlice(host), 1);
            const extra: u128 = if (self.baseDue(host, next)) 1 else 0;
            const new_id = try std.math.add(u128, next, extra);
            return try self.planWheel(host, original_id, .{
                .compensate = .{ .new_id = new_id, .original_id = original_id },
            });
        }

        if (view.free_addr(view.ctx, cid)) |addr_idx| {
            const seq = try self.planWheel(host, original_id, .{
                .delay = .{ .retry_time = try plusDelay(now, self.ctrl.cfg.compensator_delay.value()) },
            });
            // The request follows the record: a refused plan throws above and
            // asks for nothing.
            view.request_addr(view.ctx, cid, addr_idx);
            return seq;
        }

        return try self.planWheel(host, original_id, .{
            .delay = .{ .retry_time = try plusDelay(now, self.ctrl.cfg.compensation_delay.value()) },
        });
    }

    /// Plans one ticker record and remembers it for the §7.4 guard, so a pass
    /// that runs before the record applies plans nothing new.
    fn planWheel(
        self: *IndexLogic,
        host: u8,
        head_id: u128,
        op: LogOp,
    ) PlanError!?PlanSeq {
        const seq = try self.onMutation(host, op);
        self.ticker_last = .{
            .position = seq.items[seq.len - 1].position,
            .session_id = head_id,
        };
        return seq;
    }

    /// §7.4: whether the last record this ticker planned still keeps a second
    /// plan pointless. It does while its verdict is undecided and its session
    /// is still the queue head; a decided record, an applied or a rejected one,
    /// resumes planning.
    fn tickerGuarded(self: *const IndexLogic, host: u8, head_id: u128) bool {
        const last = self.ticker_last orelse return false;
        if (last.session_id != head_id) return false;

        const log = &self.logs[host];
        // `statusAt` asserts the range; the guard must answer `false`, not
        // panic, once the position has left the ring.
        if (last.position < log.status.head or last.position >= log.status.tail) return false;
        return log.statusAt(last.position).status == .none;
    }

    /// One mirror's vote on a single position. Votes are idempotent through
    /// the confirmation mask; a foreign epoch or a covered position is
    /// ignored. `rejected_update_yourself` is not terminal and keeps the task
    /// alive for the transport to retry.
    pub fn onDecision(
        self: *IndexLogic,
        host: u8,
        voter: u8,
        decision: cluster_transport.DecisionPayload,
    ) void {
        const log = &self.logs[host];
        const pos = state.sliceOf(decision.state_id);
        if (pos < log.status.head or pos >= log.status.tail) return;

        const entry = log.entry(pos);
        if (entry.slice != decision.state_id) return;

        const slot = log.statusAt(pos);
        const before = slot.status;
        switch (decision.decision) {
            .confirmed => slot.confirm(voter, self.quorum()),
            .rejected_update_yourself => return,
            else => slot.decide(.rejected),
        }
        if (before == .none and slot.status != .none) {
            if (slot.status == .rejected and decision.decision != .confirmed) {
                log.counters.rejected_by_explicit_vote += 1;
            }
            log.noteDecided(pos);
        }
    }

    /// A completed delivery is not a vote: it changes no numbers, and the
    /// hope for this mirror stays with the delivery task.
    pub fn onSendDone(self: *IndexLogic, host: u8, position: u64) void {
        const log = &self.logs[host];
        if (position < log.status.head or position >= log.status.tail) return;
        log.statusAt(position).noteSendDone();
    }

    /// A delivery task lost for good. The hope it represented leaves the
    /// numbers, and the position may now be out of quorum reach.
    pub fn onLostTask(self: *IndexLogic, host: u8, position: u64, voter: u8) void {
        const log = &self.logs[host];
        if (position < log.status.head or position >= log.status.tail) return;

        const slot = log.statusAt(position);
        const before = slot.status;
        slot.loseTask(voter, self.quorum());
        if (before == .none and slot.status == .rejected) {
            log.counters.rejected_by_delivery_loss += 1;
            log.noteDecided(position);
        }
    }

    /// The owner's carrier bits: bit 1 commits the position, bit 0 rejects
    /// it. The range is walked by slice, so a position whose record belongs
    /// to another epoch is left alone.
    pub fn onEnvelope(
        self: *IndexLogic,
        host: u8,
        envelope: cluster_transport.EnvelopeView,
    ) void {
        const log = &self.logs[host];
        var i: usize = 0;
        const count: usize = envelope.no_of_decisions;
        while (i < count) : (i += 1) {
            const slice = envelope.start_state_idx + i;
            const pos = state.sliceOf(slice);
            if (pos < log.status.head or pos >= log.status.tail) return;

            const entry = log.entry(pos);
            if (entry.slice != slice) return;

            const bit = (envelope.decisions[i / 8] >> @intCast(i % 8)) & 1;
            const slot = log.statusAt(pos);
            const before = slot.status;
            slot.decide(if (bit == 1) .committed else .rejected);
            if (before == .none and slot.status != .none) log.noteDecided(pos);
        }
    }

    /// The end of one batch: apply what the depth-one queue allows, then
    /// return the carrier that unblocks the applied head. The caller writes
    /// the carrier and commits it; its own bit is delivered by a later
    /// carrier, which is enough because `Nop` changes no state.
    pub fn onBatchEnd(self: *IndexLogic, host: u8) ApplyError!?Plan {
        try self.advanceApply(host);
        if (self.isDev()) return null;
        return try self.buildCarrier(host);
    }

    /// The applying half of `onBatchEnd` alone. A replica of a foreign log
    /// applies the records its author decided but writes no carrier: the
    /// carrier of a log belongs to its author, and a second author on the same
    /// log would fork it.
    pub fn applyBatch(self: *IndexLogic, host: u8) ApplyError!void {
        try self.advanceApply(host);
    }

    pub fn counters(self: *const IndexLogic, host: u8) state.Counters {
        return self.logs[host].counters;
    }

    pub fn logCounters(self: *const IndexLogic, logger: anytype) void {
        for (self.logs, 0..) |*log, host| {
            const values = log.counters;
            logger.info("consensus counters", .{
                .index_idx = self.index_idx,
                .host_idx = host,
                .positions_awaiting_quorum = values.positions_awaiting_quorum,
                .rejected_by_explicit_vote = values.rejected_by_explicit_vote,
                .rejected_by_delivery_loss = values.rejected_by_delivery_loss,
            });
        }
    }

    fn advanceApply(self: *IndexLogic, host: u8) ApplyError!void {
        const log = &self.logs[host];
        while (true) {
            const next = log.applied_head + 1;
            if (next >= log.status.tail) break;

            const slot = log.status.retainedAt(next) orelse break;
            const status = slot.status;
            if (status == .none) {
                log.pending = null;
                break;
            }

            const kind = log.entry(next).kind;
            if (status == .committed and kind.mutatesState()) {
                const successor = next + 1;
                if (successor >= log.status.tail) {
                    log.pending = next;
                    break;
                }
                const successor_slot = log.status.retainedAt(successor) orelse {
                    log.pending = next;
                    break;
                };
                if (successor_slot.status == .none) {
                    log.pending = next;
                    break;
                }
            }

            // An isolation waits until the isolated data set has reached its
            // terminal slice: the terminal sessions must exist before the
            // epoch rises and cuts everything above it off.
            if (status == .committed and kind == .isolate) {
                var r = binary.Reader.init(log.entry(next).body);
                const decoded = try decodeLogBody(&r, &.{});
                const record = switch (decoded.op) {
                    .isolate => |v| v,
                    else => return error.CorruptInput,
                };
                if (record.host_id >= self.states.len) return error.CorruptInput;
                if (self.states[record.host_id].state < record.lost_host_state_id) {
                    log.pending = next;
                    break;
                }
            }

            // A chain command waits until its chain exists and its point is
            // at the current position; logs apply independently, so a
            // successor can reach the head of its log before its predecessor.
            switch (kind) {
                .capture, .capture_compensate, .capture_finish => {
                    if (self.mayApply(host, log.entry(next).slice)) {
                        if (!try self.captureReady(log.entry(next), status == .committed)) {
                            log.pending = next;
                            break;
                        }
                    }
                },
                else => {},
            }

            try self.applyPosition(host, next, status);
            log.applied_head = next;
            _ = log.ring.popFront();
            if (log.pending == next) log.pending = null;
        }
    }

    fn applyPosition(self: *IndexLogic, host: u8, pos: u64, status: state.OpStatus) ApplyError!void {
        const log = &self.logs[host];
        const entry = log.entry(pos);
        const slice = entry.slice;
        const kind = entry.kind;
        const body = entry.body;
        entry.body = &.{};
        defer if (body.len != 0) self.ctrl.freeOpBuffer(self.consensus, body);
        // Every processed position, rejected ones included, moves the log's
        // applied horizon so a later replay skips it.
        defer self.noteApplied(host, slice);

        switch (kind) {
            .nop => return,
            .base => {
                if (status != .committed) return;
                var r = binary.Reader.init(body);
                var frontier: [256]u128 = undefined;
                const decoded = try decodeLogBody(&r, frontier[0..self.logs.len]);
                const record = switch (decoded.op) {
                    .base => |v| v,
                    else => return error.CorruptInput,
                };
                try self.ctrl.installBase(log, slice, record.frontier);
                self.collectChains();
            },
            .isolate => {
                if (status != .committed) return;
                if (!self.mayApply(host, slice)) return;
                var r = binary.Reader.init(body);
                const decoded = try decodeLogBody(&r, &.{});
                const record = switch (decoded.op) {
                    .isolate => |v| v,
                    else => return error.CorruptInput,
                };
                try self.applyIsolate(host, slice, record);
            },
            .capture, .capture_compensate, .capture_finish => {
                if (!self.mayApply(host, slice)) return;
                var r = binary.Reader.init(body);
                const decoded = try decodeLogBody(&r, &.{});
                const record = chainCommandOf(decoded.op) orelse return error.CorruptInput;
                try self.applyChainCommand(host, slice, record, status == .committed);
            },
            .compensate => {
                if (status != .committed) return;
                if (!self.mayApply(host, slice)) return;
                var r = binary.Reader.init(body);
                const decoded = try decodeLogBody(&r, &.{});
                const record = switch (decoded.op) {
                    .compensate => |v| v,
                    else => return error.CorruptInput,
                };
                try self.applyCompensate(host, slice, record);
            },
            .delay => {
                if (status != .committed) return;
                if (!self.mayApply(host, slice)) return;
                var r = binary.Reader.init(body);
                const decoded = try decodeLogBody(&r, &.{});
                const record = switch (decoded.op) {
                    .delay => |v| v,
                    else => return error.CorruptInput,
                };
                try self.applyDelay(host, slice, record);
            },
            .park => {
                if (status != .committed) return;
                if (!self.mayApply(host, slice)) return;
                var r = binary.Reader.init(body);
                const decoded = try decodeLogBody(&r, &.{});
                const record = switch (decoded.op) {
                    .park => |v| v,
                    else => return error.CorruptInput,
                };
                try self.applyPark(host, slice, record);
            },
            else => {
                // A record the consensus refused, or one fenced out by the
                // epoch, is still an answer: the client hears the verdict and
                // the session is free for its next operation.
                if (status != .committed or !self.mayApply(host, slice)) {
                    self.ctrl.noteOutcome(self.index_idx, host, pos, .{ .rejected = .consensus_refused });
                    return;
                }
                var r = binary.Reader.init(body);
                const decoded = try decodeLogBody(&r, &.{});
                const outcome = applyDecoded(self.ctrl, self.states[host], slice, decoded.op) catch |err| {
                    // The record is on the log but the apply failed: the client
                    // hears an internal refusal instead of waiting forever.
                    self.ctrl.noteOutcome(self.index_idx, host, pos, .{ .rejected = .internal });
                    return err;
                };
                if (outcome) |value| self.ctrl.noteOutcome(self.index_idx, host, pos, value);
            },
        }
    }

    /// Fencing at application: a record of the expected epoch applies, and a
    /// record at or below the terminal slice of an epoch that already rose is
    /// still read. Everything else is invalid and applies as a no-op, so an
    /// applied slice is never above `S_final`.
    fn mayApply(self: *const IndexLogic, host: u8, slice: u128) bool {
        const st = self.states[host];
        const epoch = state.epochOf(slice);
        const current = state.epochOf(st.state);
        if (epoch == current) return true;
        if (epoch < current and st.terminal != 0 and slice <= st.terminal) return true;
        return false;
    }

    /// One committed isolation: the author's registry keeps the fact, and the
    /// target data set takes the terminal slice and the next epoch. The epoch
    /// rises once per `(host, epoch)`; a duplicate registers itself and
    /// changes nothing. The record that actually raises the epoch also opens
    /// the capture chain in its author's log, so the chain describes exactly
    /// one rise.
    fn applyIsolate(self: *IndexLogic, author: u8, slice: u128, record: Isolate) ApplyError!void {
        const target = record.host_id;
        if (target >= self.states.len) return error.CorruptInput;
        const s_final = record.lost_host_state_id;
        const epoch = state.epochOf(s_final);

        const registry = &self.logs[author].registry;
        const key = state.IsolationKey{ .host = target, .epoch = epoch };
        const got = try registry.getOrPut(key);
        if (got.found_existing) {
            got.value_ptr.decided = true;
        } else {
            got.value_ptr.* = .{
                .host = target,
                .epoch = epoch,
                .slice = s_final,
                .decided = true,
            };
        }

        const st = self.states[target];
        if (state.epochOf(st.state) != epoch) return;

        const chain_key = state.ChainKey{ .lost_host = target, .epoch = epoch };
        const chain = try self.logs[author].chains.getOrPut(chain_key);
        if (!chain.found_existing) {
            chain.value_ptr.* = .{
                .terminal = s_final,
                .position = 0,
                .last_host = author,
                .last_state = slice,
            };
            try chain.value_ptr.members.append(self.ctrl.allocator, slice);
        }

        st.terminal = s_final;
        st.state = state.atEpochStart(st.state, epoch + 1);
    }

    /// Whether a chain record can apply now. Every record needs its chain (the
    /// initial isolation was applied). A committed record also needs its point
    /// at the chain's current position, and a finish needs the whole terminal
    /// list parsed. A rejected record has no effect, so a position that moved
    /// past it must not hold the record or its log.
    fn captureReady(self: *IndexLogic, entry: *const state.OpEntry, committed: bool) ApplyError!bool {
        var r = binary.Reader.init(entry.body);
        const decoded = try decodeLogBody(&r, &.{});
        const cmd = chainCommandOf(decoded.op) orelse return error.CorruptInput;
        if (cmd.lost_host >= self.states.len or cmd.host_id >= self.logs.len) {
            return error.CorruptInput;
        }

        const st = self.states[cmd.lost_host];
        if (st.terminal == 0) return false;
        const chain = self.chainOf(cmd.lost_host, state.epochOf(st.terminal)) orelse return false;
        if (!committed) return true;
        if (!currentPoint(chain, cmd.host_id, cmd.host_state_id)) return false;
        if (cmd.kind == .capture_finish and
            (st.order.len() != 0 or st.replay_queue.count() != 0)) return false;
        return true;
    }

    /// One applied chain command. A committed record moves its source into the
    /// capturing set's replay queue and advances the position by `n`; a
    /// rejected record moves nothing and only becomes an admissible point for
    /// the next command while its position is still current. The source is
    /// where the sessions live: `capture` takes the order list (every state),
    /// `capture_compensate` takes the replay queue byte for byte.
    fn applyChainCommand(
        self: *IndexLogic,
        author: u8,
        slice: u128,
        cmd: ChainCommand,
        committed: bool,
    ) ApplyError!void {
        const lost_host = cmd.lost_host;
        if (lost_host >= self.states.len or cmd.host_id >= self.logs.len) {
            return error.CorruptInput;
        }

        const st = self.states[lost_host];
        if (st.terminal == 0) return error.CorruptInput;
        const chain = self.chainOf(lost_host, state.epochOf(st.terminal)) orelse
            return error.CorruptInput;
        const is_current = currentPoint(chain, cmd.host_id, cmd.host_state_id);

        if (!committed) {
            try chain.members.append(self.ctrl.allocator, slice);
            if (is_current) {
                try chain.parked.append(self.ctrl.allocator, .{ .host = author, .slice = slice });
            }
            return;
        }

        if (!is_current) return error.CorruptInput;

        if (cmd.kind == .capture_finish) {
            if (!chain.finished and
                (st.order.len() != 0 or st.replay_queue.count() != 0))
            {
                return error.CorruptInput;
            }
            try chain.members.append(self.ctrl.allocator, slice);
            chain.finished = true;
            chain.last_host = author;
            chain.last_state = slice;
            chain.parked.clearRetainingCapacity();
            self.restartCaptureFinish(lost_host);
            self.collectChains();
            return;
        }

        if (cmd.n == 0 or cmd.n > sourceLength(st, cmd.kind)) {
            return error.CorruptInput;
        }

        try chain.members.append(self.ctrl.allocator, slice);
        switch (cmd.kind) {
            .capture => try self.ctrl.parkSessions(
                st,
                self.states[author],
                cmd.n,
                cmd.retry_time,
            ),
            .capture_compensate => try self.ctrl.moveQueue(
                st,
                self.states[author],
                cmd.n,
            ),
            .capture_finish => unreachable,
        }

        chain.position = try std.math.add(u32, chain.position, cmd.n);
        chain.last_host = author;
        chain.last_state = slice;
        chain.parked.clearRetainingCapacity();
    }

    /// Applying a `Compensate`: the parked session leaves the queue and comes
    /// back under `new_id`, which the plan minted as this record's slice. On
    /// this thread's own log the session becomes a live compensation, which the
    /// index turns into a delivery attempt.
    fn applyCompensate(
        self: *IndexLogic,
        host: u8,
        slice: u128,
        record: Compensate,
    ) ApplyError!void {
        const st = self.states[host];
        if (slice > st.state) st.state = slice;
        _ = (try self.ctrl.compensateSession(st, record.new_id, record.original_id)) orelse
            return error.UnknownSession;
        if (host == self.ownHost()) self.noteCompensated(record.new_id);
    }

    /// This thread's own host slot: the log whose queue this index compensates
    /// and whose sessions therefore become deliveries here.
    fn ownHost(self: *const IndexLogic) u8 {
        return @intCast(self.ctrl.cfg.host_index);
    }

    /// Remembers one session that became a live compensation. A full list drops
    /// the mention: the session stays active, and the pulse wheel parks it if no
    /// delivery ever reaches it.
    fn noteCompensated(self: *IndexLogic, session_id: u128) void {
        if (self.compensated_len == self.compensated.len) return;
        self.compensated[self.compensated_len] = session_id;
        self.compensated_len += 1;
    }

    /// Hands the sessions compensated since the last call to the index and
    /// resets the list. The returned slice is valid until the next apply.
    pub fn takeCompensated(self: *IndexLogic) []const u128 {
        const out = self.compensated[0..self.compensated_len];
        self.compensated_len = 0;
        return out;
    }

    /// Applying a `Delay`: the archived head takes the record's due time and
    /// the rest of its blob is untouched. An empty queue is a no-op: the plan
    /// is only made with a head in place, so a replica without one has nothing
    /// to apply. A due time at or below the head's is corruption.
    fn applyDelay(
        self: *IndexLogic,
        host: u8,
        slice: u128,
        record: Delay,
    ) ApplyError!void {
        const st = self.states[host];
        if (slice > st.state) st.state = slice;
        _ = try st.replay_queue.delayHead(record.retry_time);
    }

    /// Applying a `Park`: an active session moves into its own data set's
    /// replay queue with the author's due time and, when the record says the
    /// delivery attempt had started, one more retry.
    fn applyPark(
        self: *IndexLogic,
        host: u8,
        slice: u128,
        record: Park,
    ) ApplyError!void {
        _ = try applyDecoded(self.ctrl, self.states[host], slice, .{ .park = record });
    }

    fn buildCarrier(self: *IndexLogic, host: u8) ApplyError!?Plan {
        const log = &self.logs[host];
        if (self.carrier.count != 0) return null;
        if (log.applied_head < log.status.head) return null;

        const undelivered = log.applied_head - log.status.head + 1;
        const resolved = log.envelopeCount();
        const count: u16 = @intCast(@min(@as(u64, resolved), undelivered));
        if (count == 0) return null;

        const head = log.ring.retainedAt(log.status.head) orelse return null;
        if (log.status.len() >= log.status.window()) return null;

        var bits: [2048]u8 = undefined;
        _ = log.envelopeBits(&bits);
        const decisions = bits[0..cluster_transport.decisionBytes(count)];
        const head_slice = head.slice;

        const position = log.status.tail;
        const floor = self.previousSlice(host);
        const slice = try std.math.add(u128, floor, 1);

        const buffer = try self.ctrl.allocOpBuffer(self.consensus);
        errdefer self.ctrl.freeOpBuffer(self.consensus, buffer);

        var w = binary.Writer.init(buffer);
        try encodeLogBody(&w, .nop, .{
            .start_state_idx = head_slice,
            .no_of_decisions = count,
            .decisions = decisions,
        });

        self.carrier = .{ .position = position, .count = count };

        return .{
            .host = host,
            .position = position,
            .slice = slice,
            .floor = floor,
            .body = buffer[0..w.pos],
            .kind = .nop,
            .new_tail = position + 1,
        };
    }

    /// Moves the log's applied horizon. Every data set of the thread keeps the
    /// same map, because the dump of any of them must carry the same F values.
    fn noteApplied(self: *IndexLogic, host: u8, slice: u128) void {
        for (self.states) |st| {
            if (st.applied.len == 0) continue;
            if (slice > st.applied[host]) st.applied[host] = slice;
        }
    }

    /// The replay and chain-GC watermark: the lowest component of the horizon
    /// map. A component is the minimum over the `frontier` entries that name
    /// its log; a log without a `Base` contributes its snapshot state instead.
    ///
    /// A dead log's component is its terminal slice: after the isolation no
    /// slice above `S_final` exists on that log, so neither its own frozen
    /// `Base` nor a stale component in another log's `frontier` may hold the
    /// watermark back. Substituting per component, not per log, is what lets
    /// replay and history GC move again.
    fn horizon(self: *const IndexLogic) u128 {
        var low: u128 = std.math.maxInt(u128);

        for (self.logs, 0..) |_, host| {
            const st = self.states[host];
            if (st.terminal != 0 and state.epochOf(st.state) > state.epochOf(st.terminal)) {
                low = @min(low, st.terminal);
                continue;
            }

            var component: u128 = std.math.maxInt(u128);
            for (self.logs) |*log| {
                const base = log.base orelse continue;
                if (host < base.frontier.len) component = @min(component, base.frontier[host]);
            }
            if (self.logs[host].base == null and st.applied.len != 0) {
                component = @min(component, st.applied[host]);
            }
            if (component != std.math.maxInt(u128)) low = @min(low, component);
        }

        return if (low == std.math.maxInt(u128)) 0 else low;
    }

    /// Releases chain histories whose release condition holds: the chain
    /// finished, and every log's horizon passed its last committed record.
    fn collectChains(self: *IndexLogic) void {
        const low = self.horizon();
        for (self.logs) |*log| {
            var doomed: [256]state.ChainKey = undefined;
            var count: usize = 0;

            var it = log.chains.iterator();
            while (it.next()) |bucket| {
                if (!bucket.val.finished) continue;
                if (low <= bucket.val.last_state) continue;
                if (count == doomed.len) break;
                doomed[count] = bucket.key;
                count += 1;
            }

            var i: usize = 0;
            while (i < count) : (i += 1) {
                if (log.chains.getPtr(doomed[i])) |chain| {
                    chain.members.deinit(self.ctrl.allocator);
                    chain.parked.deinit(self.ctrl.allocator);
                }
                _ = log.chains.remove(doomed[i]);
            }
        }
    }

    /// Installs a snapshot's consensus sections into this thread's logs. The
    /// pair's own log takes the registry and the chain history; every log
    /// named by a `Base` entry gets its horizon map.
    pub fn installSnapshot(
        self: *IndexLogic,
        host: u8,
        persisted: *const state.LogPersisted,
    ) !void {
        if (host >= self.logs.len) return error.CorruptInput;
        try self.ctrl.installLogPersisted(self.logs, host, persisted);
    }

    /// One WAL record of a log's tail, as the caller read it: the full state
    /// index and the driver's log body.
    pub fn recoveryTail(host: u8, records: []const RecoveryRecord) RecoveryTail {
        return .{ .host = host, .records = records };
    }

    /// The cold-start replay of section 10: every log's WAL tail is installed
    /// into the rings, verdicts come back from the envelopes they carry, and
    /// only records at or below the minimum horizon apply. An unresolved tail
    /// applies as `rejected`; a tail longer than the ring window keeps the
    /// newest positions and rejects the rest. The caller has already loaded
    /// the pair snapshots and installed their consensus sections.
    pub fn recover(self: *IndexLogic, tails: []const RecoveryTail) ApplyError!void {
        const dev = self.isDev();
        const fleet: u16 = @intCast(self.logs.len);
        const window: usize = @intCast(self.logs[0].status.window());

        var decisions: std.ArrayList(Decision) = .empty;
        defer decisions.deinit(self.ctrl.allocator);

        // 1. Decode every tail once: envelopes carry the verdicts of
        // positions that may live on any log.
        for (tails) |tail| {
            if (tail.host >= self.logs.len) return error.CorruptInput;
            var previous: ?u128 = null;
            for (tail.records) |record| {
                if (previous) |p| {
                    if (record.slice <= p) return error.CorruptInput;
                }
                previous = record.slice;

                var r = binary.Reader.init(record.body);
                var frontier: [256]u128 = undefined;
                if (fleet > frontier.len) return error.CorruptInput;
                const decoded = try decodeLogBody(&r, frontier[0..fleet]);
                const envelope = decoded.envelope orelse continue;

                var i: usize = 0;
                while (i < envelope.no_of_decisions) : (i += 1) {
                    const bit = (envelope.decisions[i / 8] >> @intCast(i % 8)) & 1;
                    try decisions.append(self.ctrl.allocator, .{
                        .slice = envelope.start_state_idx + i,
                        .status = if (bit == 1) .committed else .rejected,
                    });
                }
            }
        }
        std.mem.sort(Decision, decisions.items, {}, decisionLessThan);

        // 2. The safe watermark. `dev` has no quorum and no bases: everything
        // it wrote is committed and applies.
        const low = if (dev) std.math.maxInt(u128) else self.horizon();
        const keep = window - 1;

        for (tails) |tail| {
            const log = &self.logs[tail.host];
            self.resetLogForEpoch(tail.host);
            const applied = self.states[tail.host].applied[tail.host];

            // Positions already covered by the snapshot are not replayed.
            var first: usize = 0;
            while (first < tail.records.len and tail.records[first].slice <= applied) : (first += 1) {}

            const rest = tail.records[first..];
            if (rest.len == 0) continue;

            // Truncation: the ring keeps the newest positions. The cut prefix
            // never enters a ring, so an undecided isolation it holds cannot
            // apply and cannot cut anything.
            const cut = if (rest.len > keep) rest.len - keep else 0;

            for (rest[cut..]) |record| {
                const tag = tagOfRecord(record.body) catch return error.CorruptInput;
                const pushed = log.pushSlot();
                const entry = log.entry(pushed.pos);

                var copy = try self.ctrl.allocOpBuffer(self.consensus);
                if (record.body.len > copy.len) {
                    self.ctrl.freeOpBuffer(self.consensus, copy);
                    return error.CorruptInput;
                }
                @memcpy(copy[0..record.body.len], record.body);
                entry.* = .{ .slice = record.slice, .body = copy[0..record.body.len], .kind = tag };

                var status: state.OpStatus = .none;
                if (findDecision(decisions.items, record.slice)) |known| {
                    status = known;
                } else if (tag == .nop or tag == .base) {
                    status = .committed;
                } else if (dev) {
                    status = .committed;
                } else {
                    status = .rejected;
                }

                // Nothing above the watermark applies, whatever its bit says.
                if (record.slice > low) status = .rejected;

                pushed.slot.decide(status);
                log.noteDecided(pushed.pos);
            }
        }

        // 3. Apply across logs to a fixed point: a chain command or an
        // isolation on one log depends on another log's applied state.
        var progress = true;
        while (progress) {
            progress = false;
            for (tails) |tail| {
                const log = &self.logs[tail.host];
                const before = log.applied_head;
                try self.advanceApply(tail.host);
                if (log.applied_head != before) progress = true;
            }
        }

        // `dev` has no successor to wait for: its commit path applies at once,
        // so a trailing committed mutation is applied here too.
        if (dev) {
            for (tails) |tail| {
                const log = &self.logs[tail.host];
                while (log.pending) |pos| {
                    try self.applyPosition(tail.host, pos, .committed);
                    log.applied_head = pos;
                    _ = log.ring.popFront();
                    log.pending = null;
                }
            }
        }

        // 4. Applied verdicts need no delivery: their envelopes are either in
        // the WAL already or never will be written. Their slots leave the ring.
        for (tails) |tail| {
            const log = &self.logs[tail.host];
            if (log.applied_head >= log.status.head) {
                const count: u16 = @intCast(log.applied_head - log.status.head + 1);
                log.cover(count);
            }
        }
    }

    /// The restarted host computes its expected epoch and starts with
    /// self-isolation. Every branch below ends with user operations accepted
    /// again only after the chain has finished.
    pub fn beginRestart(self: *IndexLogic, host: u8) void {
        std.debug.assert(host < self.states.len);
        var epoch = state.epochOf(self.states[host].state);
        var it = self.logs[host].registry.iterator();
        while (it.next()) |bucket| {
            if (bucket.key.host == host and bucket.val.epoch >= epoch) {
                epoch = bucket.val.epoch + 1;
            }
        }
        self.restart = .{ .phase = .isolating, .host = host, .epoch = epoch };
    }

    pub fn restartPhase(self: *const IndexLogic) RestartPhase {
        return self.restart.phase;
    }

    /// The first command the restarted host plans: it isolates the epoch its
    /// state is still in at its own current slice. The caller feeds it to
    /// `onMutation`; `error.Backpressured` takes the failing branch.
    pub fn restartIsolate(self: *const IndexLogic, host: u8) Isolate {
        return .{ .host_id = host, .lost_host_state_id = self.states[host].state };
    }

    pub fn restartIsolateFailed(self: *IndexLogic) void {
        if (self.restart.phase == .isolating) self.restart.phase = .awaiting_capture;
    }

    pub fn restartIsolateSucceeded(self: *IndexLogic) void {
        if (self.restart.phase == .isolating) self.restart.phase = .finalizing;
    }

    pub fn restartFinalizeFailed(self: *IndexLogic) void {
        if (self.restart.phase == .finalizing) self.restart.phase = .awaiting_finalize;
    }

    /// The host finished its own chain: the log counts positions from one in
    /// the new epoch again and user operations resume. The epoch itself rose
    /// when the isolation was applied, not here.
    pub fn restartFinalized(self: *IndexLogic) void {
        if (self.restart.phase != .finalizing and self.restart.phase != .awaiting_finalize) return;
        self.resetLogForEpoch(self.restart.host);
        self.restart.phase = .operational;
    }

    /// `CaptureFinish` with this host as the lost one ends either wait branch:
    /// the previous epoch is fully parsed, so positions start from one.
    pub fn restartCaptureFinish(self: *IndexLogic, lost_host: u8) void {
        if (lost_host != self.restart.host) return;
        switch (self.restart.phase) {
            .awaiting_capture, .awaiting_finalize => {
                self.resetLogForEpoch(self.restart.host);
                self.restart.phase = .operational;
            },
            else => {},
        }
    }

    fn resetLogForEpoch(self: *IndexLogic, host: u8) void {
        const log = &self.logs[host];
        var pos = log.ring.head;
        while (pos < log.ring.tail) : (pos += 1) {
            const entry = &log.ring.slots[@intCast(pos & log.ring.mask)];
            if (entry.body.len != 0) self.ctrl.freeOpBuffer(self.consensus, entry.body);
            entry.* = .{};
        }
        log.beginEpoch();
    }
};

/// Applies one decoded record to its data set. The slice advances the data
/// set's state even for records that change nothing else, so every applied
/// position consumes its slice; a record of an epoch that already rose below
/// the terminal slice keeps its effects but cannot move the state back.
pub fn applyDecoded(
    ctrl: *resources.Controller,
    st: *state.IndexState,
    slice: u128,
    op: LogOp,
) ApplyError!?resources.Controller.Outcome {
    if (slice > st.state) st.state = slice;

    const state_op: state.Op = switch (op) {
        .create => |v| .{ .create = .{ .compensator = v.compensator, .payload = v.payload } },
        .append => |v| .{ .append = .{ .session_id = v.session_id, .payload = v.payload } },
        .overwrite => |v| .{ .overwrite = .{ .session_id = v.session_id, .payload = v.payload } },
        .close => |v| .{ .close = .{ .session_id = v.session_id } },
        .repeat => |v| .{ .restart_at = .{ .session_id = v.session_id, .retry_time = v.retry_time } },
        .park => |v| .{ .park = .{ .session_id = v.session_id, .retry_time = v.retry_time, .bump = v.bump } },
        .compensate,
        .isolate,
        .capture,
        .capture_compensate,
        .capture_finish,
        .delay,
        .nop,
        .base,
        => return null,
    };

    return try ctrl.applyIndexOp(st, state_op);
}

const testing = std.testing;

fn expectOpEqual(expected: LogOp, actual: LogOp) !void {
    switch (expected) {
        .create => |e| {
            const a = actual.create;
            try testing.expectEqualStrings(e.compensator, a.compensator);
            try testing.expectEqualStrings(e.payload, a.payload);
        },
        .append => |e| {
            const a = actual.append;
            try testing.expectEqual(e.session_id, a.session_id);
            try testing.expectEqualStrings(e.payload, a.payload);
        },
        .overwrite => |e| {
            const a = actual.overwrite;
            try testing.expectEqual(e.session_id, a.session_id);
            try testing.expectEqualStrings(e.payload, a.payload);
        },
        .close => |e| try testing.expectEqual(e.session_id, actual.close.session_id),
        .repeat => |e| {
            const a = actual.repeat;
            try testing.expectEqual(e.session_id, a.session_id);
            try testing.expectEqual(e.retry_time, a.retry_time);
        },
        .compensate => |e| {
            const a = actual.compensate;
            try testing.expectEqual(e.new_id, a.new_id);
            try testing.expectEqual(e.original_id, a.original_id);
        },
        .isolate => |e| {
            const a = actual.isolate;
            try testing.expectEqual(e.host_id, a.host_id);
            try testing.expectEqual(e.lost_host_state_id, a.lost_host_state_id);
        },
        .capture => |e| {
            const a = actual.capture;
            try testing.expectEqual(e.lost_host_id, a.lost_host_id);
            try testing.expectEqual(e.host_id, a.host_id);
            try testing.expectEqual(e.host_state_id, a.host_state_id);
            try testing.expectEqual(e.n, a.n);
            try testing.expectEqual(e.retry_time, a.retry_time);
        },
        .capture_compensate => |e| {
            const a = actual.capture_compensate;
            try testing.expectEqual(e.lost_host_id, a.lost_host_id);
            try testing.expectEqual(e.host_id, a.host_id);
            try testing.expectEqual(e.host_state_id, a.host_state_id);
            try testing.expectEqual(e.n, a.n);
        },
        .capture_finish => |e| {
            const a = actual.capture_finish;
            try testing.expectEqual(e.lost_host_id, a.lost_host_id);
            try testing.expectEqual(e.host_id, a.host_id);
            try testing.expectEqual(e.host_state_id, a.host_state_id);
        },
        .delay => |e| try testing.expectEqual(e.retry_time, actual.delay.retry_time),
        .park => |e| {
            const a = actual.park;
            try testing.expectEqual(e.session_id, a.session_id);
            try testing.expectEqual(e.retry_time, a.retry_time);
            try testing.expectEqual(e.bump, a.bump);
        },
        .nop => {},
        .base => |e| {
            const a = actual.base;
            try testing.expectEqualSlices(u128, e.frontier, a.frontier);
        },
    }
}

test "log body roundtrips every op kind" {
    var frontier = [_]u128{ 0x11, 0x22, 0x33 };
    const ops = [_]LogOp{
        .{ .create = .{ .compensator = "marker", .payload = "hello" } },
        .{ .append = .{ .session_id = 7, .payload = "more" } },
        .{ .overwrite = .{ .session_id = 8, .payload = "whole" } },
        .{ .close = .{ .session_id = 9 } },
        .{ .repeat = .{ .session_id = 10, .retry_time = 42 } },
        .{ .compensate = .{ .new_id = 11, .original_id = 12 } },
        .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 13 } },
        .{ .capture = .{ .lost_host_id = 1, .host_id = 2, .host_state_id = 14, .n = 3, .retry_time = 0x1122 } },
        .{ .capture_compensate = .{ .lost_host_id = 1, .host_id = 2, .host_state_id = 15, .n = 4 } },
        .{ .capture_finish = .{ .lost_host_id = 1, .host_id = 2, .host_state_id = 16 } },
        .{ .delay = .{ .retry_time = 0x0102_0304_0506_0708 } },
        .{ .park = .{ .session_id = 17, .retry_time = 0x0A0B_0C0D_0E0F_1011, .bump = true } },
        .{ .park = .{ .session_id = 18, .retry_time = 1, .bump = false } },
        .nop,
        .{ .base = .{ .frontier = &frontier } },
    };

    for (ops) |op| {
        var bytes: [cluster_transport.FRAME_CAP]u8 = undefined;
        var w = binary.Writer.init(&bytes);
        try encodeLogBody(&w, op, null);

        var r = binary.Reader.init(bytes[0..w.pos]);
        const decoded = try decodeLogBody(&r, &frontier);
        try r.expectEnd();
        try expectOpEqual(op, decoded.op);
    }
}

test "an unknown tag is fifteen" {
    var zero = [_]u8{0};
    var zero_reader = binary.Reader.init(&zero);
    try testing.expectError(error.CorruptInput, decodeLogBody(&zero_reader, &.{}));

    // `delay` is 13 and `park` 14; the next free value is still corruption.
    var unknown = [_]u8{15};
    var unknown_reader = binary.Reader.init(&unknown);
    try testing.expectError(error.CorruptInput, decodeLogBody(&unknown_reader, &.{}));
}

test "the log body rejects a tail beyond its payload length" {
    var bytes: [1 + 1 + 16 + 1]u8 = undefined;
    bytes[0] = @backingInt(state.LogOpTag.close);
    bytes[1] = 17;
    @memset(bytes[2..18], 0);
    bytes[18] = 0xAA;

    var r = binary.Reader.init(&bytes);
    try testing.expectError(error.TrailingBytes, decodeLogBody(&r, &.{}));
}

test "the envelope bitmap occupies its declared width" {
    var envelope_bytes = [_]u8{ 0b0000_0101, 0xFF };
    const envelope = Envelope{
        .start_state_idx = 21,
        .no_of_decisions = 10,
        .decisions = &envelope_bytes,
    };

    var bytes: [cluster_transport.FRAME_CAP]u8 = undefined;
    var w = binary.Writer.init(&bytes);
    try encodeLogBody(&w, .nop, envelope);

    var r = binary.Reader.init(bytes[0..w.pos]);
    const decoded = try decodeLogBody(&r, &.{});
    try r.expectEnd();
    try testing.expectEqual(@as(u16, 10), decoded.envelope.?.no_of_decisions);
    try testing.expectEqual(@as(u128, 21), decoded.envelope.?.start_state_idx);
    try testing.expectEqualSlices(
        u8,
        &.{ 0b0000_0101, 0b0000_0011 },
        decoded.envelope.?.decisions,
    );

    envelope_bytes[1] = 0xFF;
    var bad = Envelope{ .no_of_decisions = 4, .decisions = &envelope_bytes };
    var scratch: [cluster_transport.FRAME_CAP]u8 = undefined;
    var bw = binary.Writer.init(&scratch);
    try testing.expectError(error.InvalidEnvelope, encodeLogBody(&bw, .nop, bad));
    bad.decisions = &.{};
    var scratch2: [cluster_transport.FRAME_CAP]u8 = undefined;
    var bw2 = binary.Writer.init(&scratch2);
    try testing.expectError(error.InvalidEnvelope, encodeLogBody(&bw2, .nop, bad));
}

const config = @import("config.zig");
const wal = @import("wal.zig");

const Fixture = struct {
    tmp: std.testing.TmpDir = undefined,
    dir: []u8 = &.{},
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    consensus: resources.Controller.Consensus = undefined,
    set: state.IndexState = undefined,
    set_ptrs: [1]*state.IndexState = undefined,
    logic: IndexLogic = undefined,

    fn init(self: *Fixture) !void {
        try self.initWithBase(1024);
    }

    fn initWithBase(self: *Fixture, base_interval: u32) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(
            testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        const shm = resources.testShmFor(self.dir) orelse return error.SkipZigTest;
        self.cfg = .{
            .indexes = 1,
            .elephants = 1,
            .queue_depth = 64,
            .cross_task_slots = 8,
            .sqpoll_threads = 1,
            .ring_slots_capacity = 4096,
            .ring_ops_exponent = 4,
            .base_interval = base_interval,
            .wal = .{ .shmem = .{ .shm = shm, .dir = self.dir, .buffers = 32, .lba = config.kib(1) } },
            .logging = .{
                .method = .{ .json = {} },
                .pool_capacity = 64,
                .pool_frame_size = config.bytes(1024),
            },
            .compensators = config.Compensators.marker,
        };
        try self.ctrl.init(testing.allocator, &self.cfg);
        self.consensus = try self.ctrl.initConsensus(1, self.cfg.ring_ops_exponent);
        try self.ctrl.initIndexState(&self.set);
        self.set_ptrs[0] = &self.set;
        self.logic = IndexLogic.init(&self.ctrl, &self.consensus, &self.set_ptrs, 0);
    }

    fn deinit(self: *Fixture) void {
        self.ctrl.deinitConsensus(&self.consensus);
        self.ctrl.deinitIndexState(&self.set);
        self.ctrl.deinit();
        testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }
};

/// A pool view for the wheel ticker tests: which names have a suitable
/// connection, which address the ticker may claim, and every dial request it
/// makes.
const PoolView = struct {
    suitable: bool = true,
    free: ?u8 = null,
    requests: [4]u8 = .{ 0, 0, 0, 0 },
    request_count: usize = 0,
    requested_id: u16 = 0,

    fn view(self: *PoolView) TickerView {
        return .{
            .ctx = self,
            .has_suitable = hasSuitable,
            .free_addr = freeAddr,
            .request_addr = requestAddr,
        };
    }

    fn hasSuitable(ctx: *anyopaque, compensator_id: u16) bool {
        _ = compensator_id;
        const self: *PoolView = @ptrCast(@alignCast(ctx));
        return self.suitable;
    }

    fn freeAddr(ctx: *anyopaque, compensator_id: u16) ?u8 {
        _ = compensator_id;
        const self: *PoolView = @ptrCast(@alignCast(ctx));
        return self.free;
    }

    fn requestAddr(ctx: *anyopaque, compensator_id: u16, addr_idx: u8) void {
        const self: *PoolView = @ptrCast(@alignCast(ctx));
        self.requested_id = compensator_id;
        if (self.request_count < self.requests.len) {
            self.requests[self.request_count] = addr_idx;
        }
        self.request_count += 1;
    }
};

/// Creates one session through the dev apply path and returns its minted id.
fn devCreate(fixture: *Fixture, payload: []const u8) !u128 {
    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = payload },
    });
    fixture.logic.commitMutation(seq.slice(), 0);
    return fixture.set.state;
}

/// Plans and commits one record through the dev apply path.
fn devApply(fixture: *Fixture, op: LogOp) !void {
    const seq = try fixture.logic.onMutation(0, op);
    fixture.logic.commitMutation(seq.slice(), 0);
}

fn createWalFile(ctrl: *resources.Controller, host: u8, index: u16, tag: u128) !void {
    try ctrl.ensureIndexDir(index);
    const dir = try ctrl.indexDirPath(index);
    defer testing.allocator.free(dir);

    const path = try wal.walPath(testing.allocator, dir, host, index, tag);
    defer testing.allocator.free(path);

    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .DIRECT = true }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    _ = std.os.linux.close(@intCast(fd_raw));
}

fn encodedBodyLen(op: LogOp) !usize {
    var bytes: [cluster_transport.FRAME_CAP]u8 = undefined;
    var w = binary.Writer.init(&bytes);
    try encodeLogBody(&w, op, null);
    return w.pos;
}

const ReplaySink = struct {
    ctrl: *resources.Controller,
    st: *state.IndexState,
    applied: usize = 0,

    fn apply(ctx: ?*anyopaque, state_idx: u128, body: []const u8) anyerror!void {
        const self: *ReplaySink = @ptrCast(@alignCast(ctx.?));
        var r = binary.Reader.init(body);
        const decoded = try decodeLogBody(&r, &.{});
        switch (decoded.op) {
            .delay => |record| {
                if (state_idx > self.st.state) self.st.state = state_idx;
                _ = try self.st.replay_queue.delayHead(record.retry_time);
            },
            else => _ = try applyDecoded(self.ctrl, self.st, state_idx, decoded.op),
        }
        self.applied += 1;
    }
};

fn blobSession(ctrl: *resources.Controller, blob: []const u8) !state.SessionData {
    const prefix = try binary.getUvarint(blob[replay_queue.BLOB_HEAD..]);
    const len = std.math.cast(usize, prefix.value) orelse return error.CorruptInput;
    const off = replay_queue.BLOB_HEAD + prefix.len;
    return ctrl.decodeSessionData(blob[off..][0..len]);
}

fn expectSameState(
    ctrl: *resources.Controller,
    want: *state.IndexState,
    got: *state.IndexState,
) !void {
    try testing.expectEqual(want.state, got.state);
    try testing.expectEqual(want.sessions.count(), got.sessions.count());

    var it = want.sessions.iterator();
    while (it.next()) |bucket| {
        const w = bucket.val;
        const g = got.sessions.get(bucket.key) orelse return error.MissingSession;
        try testing.expectEqual(w.id, g.id);
        try testing.expectEqual(w.index_idx, g.index_idx);
        try testing.expectEqual(w.upgrade_idx, g.upgrade_idx);
        try testing.expectEqual(w.state, g.state);
        try testing.expectEqual(w.data.original_id, g.data.original_id);
        try testing.expectEqual(w.data.retry_count, g.data.retry_count);
        try testing.expectEqualStrings(w.data.compensator, g.data.compensator);
        try testing.expectEqualSlices(
            u8,
            w.data.data.backing[0..w.data.data.len],
            g.data.data.backing[0..g.data.data.len],
        );
    }

    try testing.expectEqual(want.replay_queue.count(), got.replay_queue.count());
    if (want.replay_queue.count() == 0) return;

    const want_blob = (try want.replay_queue.peek()).?;
    const got_blob = (try got.replay_queue.peek()).?;
    const want_sd = try blobSession(ctrl, want_blob);
    defer {
        testing.allocator.free(want_sd.compensator);
        testing.allocator.free(want_sd.data.backing);
    }
    const got_sd = try blobSession(ctrl, got_blob);
    defer {
        testing.allocator.free(got_sd.compensator);
        testing.allocator.free(got_sd.data.backing);
    }

    try testing.expectEqual(want_sd.original_id, got_sd.original_id);
    try testing.expectEqual(want_sd.retry_count, got_sd.retry_count);
    try testing.expectEqualStrings(want_sd.compensator, got_sd.compensator);
    try testing.expectEqualSlices(
        u8,
        want_sd.data.backing[0..want_sd.data.len],
        got_sd.data.backing[0..got_sd.data.len],
    );
}

test "an unknown compensator is recorded and rejected on every replica" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];

    // The name is no longer checked while planning: the record is written and
    // every replica rejects it with the same code, so the reply is an answer
    // from the apply, not a local guess.
    const seq = try fixture.logic.onMutation(0, .{ .create = .{ .compensator = "ghost", .payload = "x" } });
    fixture.logic.commitMutation(seq.slice(), 0);

    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(@as(usize, 0), fixture.set.sessions.count());
    try testing.expectEqual(@as(u128, 1), fixture.set.state);
}

test "the ring boundary refuses with Backpressured and writes nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try createWalFile(&fixture.ctrl, 0, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(0, 0, 0);
    try testing.expectEqual(writer, try fixture.ctrl.walWriterFor(0, 0));

    const log = &fixture.logic.logs[0];
    while (log.canAccept()) _ = log.pushSlot();
    try testing.expect(!log.canAccept());

    const status_len = log.status.len();
    const free_before = fixture.consensus.free_len;

    try testing.expectError(
        error.Backpressured,
        fixture.logic.onMutation(0, .{ .create = .{ .compensator = "marker", .payload = "x" } }),
    );

    try testing.expectEqual(status_len, log.status.len());
    try testing.expectEqual(free_before, fixture.consensus.free_len);
    try testing.expectEqual(@as(u128, 0), writer.head);
    try testing.expectEqual(@as(usize, 0), fixture.set.sessions.count());
}

test "a refused op can be retried in the same session" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];
    const created = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "hello" },
    });
    fixture.logic.commitMutation(created.slice(), 0);

    const session_id = fixture.set.state;
    const session = fixture.set.sessions.get(session_id).?;
    const payload_len = session.data.data.len;

    while (log.canAccept()) _ = log.pushSlot();
    const refused_tail = log.status.tail;
    const free_before = fixture.consensus.free_len;

    try testing.expectError(
        error.Backpressured,
        fixture.logic.onMutation(0, .{ .append = .{ .session_id = session_id, .payload = " world" } }),
    );
    try testing.expectEqual(refused_tail, log.status.tail);
    try testing.expectEqual(payload_len, session.data.data.len);
    try testing.expectEqual(free_before, fixture.consensus.free_len);

    while (log.status.len() > 0) {
        log.status.head += 1;
        _ = log.ring.popFront();
    }
    try testing.expect(log.canAccept());

    const retried = try fixture.logic.onMutation(0, .{
        .append = .{ .session_id = session_id, .payload = " world" },
    });
    try testing.expectEqual(refused_tail, retried.items[0].position);
    fixture.logic.commitMutation(retried.slice(), 0);

    const after = fixture.set.sessions.get(session_id).?;
    try testing.expect(after.data.data.len > payload_len);
}

test "dev create append overwrite close repeat matches a WAL replay" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.ctrl.initRing(0, 1);
    defer fixture.ctrl.rings[0].deinit();

    try createWalFile(&fixture.ctrl, 0, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(0, 0, 0);
    try testing.expectEqual(writer, try fixture.ctrl.walWriterFor(0, 0));
    writer.attachStream(&fixture.ctrl.rings[0].sqstream, &fixture.ctrl.rings[0].slots);

    const ops = [_]LogOp{
        .{ .create = .{ .compensator = "marker", .payload = "hello" } },
        .{ .append = .{ .session_id = 1, .payload = " world" } },
        .{ .overwrite = .{ .session_id = 1, .payload = "bye" } },
        .{ .close = .{ .session_id = 1 } },
        .{ .create = .{ .compensator = "marker", .payload = "queued" } },
        .{ .repeat = .{ .session_id = 5, .retry_time = 7 } },
    };

    var stream_len: usize = 0;
    var applied: usize = 0;
    for (ops) |op| {
        const seq = try fixture.logic.onMutation(0, op);
        const plan = seq.items[0];
        try writer.write(plan.slice, plan.floor, plan.body);
        try testing.expectEqual(plan.slice, writer.head);
        stream_len += wal.framedLen(plan.body.len);
        fixture.logic.commitMutation(seq.slice(), 0);
        applied += 1;
    }

    var pad_storage: [2048]u8 = @splat('p');
    const page: usize = fixture.cfg.wal.lba();
    var chosen: ?usize = null;
    var n: usize = 0;
    while (n <= pad_storage.len) : (n += 1) {
        const padded = LogOp{ .create = .{ .compensator = "marker", .payload = pad_storage[0..n] } };
        const body_len = try encodedBodyLen(padded);
        if ((stream_len + wal.framedLen(body_len)) % page == 0) {
            chosen = n;
            break;
        }
    }
    try testing.expect(chosen != null);

    const last = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = pad_storage[0..chosen.?] },
    });
    try writer.write(last.items[0].slice, last.items[0].floor, last.items[0].body);
    fixture.logic.commitMutation(last.slice(), 0);
    applied += 1;

    fixture.ctrl.closeWalWrite(0, writer);

    var fresh: state.IndexState = undefined;
    try fixture.ctrl.initIndexState(&fresh);
    defer fixture.ctrl.deinitIndexState(&fresh);

    var replay = ReplaySink{ .ctrl = &fixture.ctrl, .st = &fresh };
    {
        const reader = try fixture.ctrl.walOpenRead(0, 0, 0);
        defer fixture.ctrl.walCloseRead(reader);
        const process = try reader.beginRead(
            testing.allocator,
            .read_all,
            .{ .ctx = &replay, .apply = ReplaySink.apply },
        );
        defer reader.endRead(testing.allocator, process);
        try process.drive(.{
            .stream = &fixture.ctrl.rings[0].sqstream,
            .slots = &fixture.ctrl.rings[0].slots,
        });
        try testing.expect(process.done);
    }

    try testing.expectEqual(applied, replay.applied);
    try expectSameState(&fixture.ctrl, &fixture.set, &fresh);
}

const CLUSTER_HOSTS: u8 = 3;

/// Three logs and three data sets in `cluster` mode: the smallest group where
/// quorums intersect and an isolation needs a real vote.
const ClusterFixture = struct {
    tmp: std.testing.TmpDir = undefined,
    dir: []u8 = &.{},
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    consensus: resources.Controller.Consensus = undefined,
    sets: [CLUSTER_HOSTS]state.IndexState = undefined,
    pointers: [CLUSTER_HOSTS]*state.IndexState = undefined,
    logic: IndexLogic = undefined,

    fn init(self: *ClusterFixture) !void {
        try self.initWithBase(1024);
    }

    fn initWithBase(self: *ClusterFixture, base_interval: u32) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(
            testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        const shm = resources.testShmFor(self.dir) orelse return error.SkipZigTest;
        self.cfg = .{
            .indexes = 1,
            .elephants = 1,
            .queue_depth = 64,
            .cross_task_slots = 8,
            .sqpoll_threads = 1,
            .ring_slots_capacity = 4096,
            .ring_ops_exponent = 4,
            .base_interval = base_interval,
            .wal = .{ .shmem = .{
                .shm = shm,
                .dir = self.dir,
                .buffers = 32,
                .hosts = CLUSTER_HOSTS,
                .lba = config.kib(1),
            } },
            .logging = .{
                .method = .{ .json = {} },
                .pool_capacity = 64,
                .pool_frame_size = config.bytes(1024),
            },
            .cluster = .{
                .peer_port = 0,
                .peers = &.{ "127.0.0.1", "127.0.0.1", "127.0.0.1" },
            },
            .compensators = config.Compensators.marker,
        };
        try self.ctrl.init(testing.allocator, &self.cfg);
        self.consensus = try self.ctrl.initConsensus(CLUSTER_HOSTS, self.cfg.ring_ops_exponent);
        for (&self.sets, 0..) |*st, i| {
            try self.ctrl.initIndexState(st);
            self.pointers[i] = st;
        }
        self.logic = IndexLogic.init(&self.ctrl, &self.consensus, &self.pointers, 0);
    }

    fn deinit(self: *ClusterFixture) void {
        self.ctrl.deinitConsensus(&self.consensus);
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        self.ctrl.deinit();
        testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    /// Pushes one record straight onto a log with a known verdict. The
    /// decision and carrier paths have their own tests; the isolation tests
    /// need exact slices and verdicts, not the transport that normally
    /// produces them.
    fn place(
        self: *ClusterFixture,
        host: u8,
        op: LogOp,
        slice: u128,
        status: state.OpStatus,
    ) !void {
        const log = &self.logic.logs[host];
        const pushed = log.pushSlot();
        pushed.slot.status = status;
        if (status != .none) log.noteDecided(pushed.pos);

        const entry = log.entry(pushed.pos);
        const buffer = try self.ctrl.allocOpBuffer(&self.consensus);
        var w = binary.Writer.init(buffer);
        try encodeLogBody(&w, op, null);
        entry.* = .{ .slice = slice, .body = buffer[0..w.pos], .kind = tagOf(op) };
    }

    /// Places a committed record with a committed `Nop` successor (the
    /// depth-one queue needs the successor's verdict) and applies the batch.
    fn apply(self: *ClusterFixture, host: u8, op: LogOp, slice: u128) !void {
        try self.place(host, op, slice, .committed);
        try self.place(host, .nop, slice + 1, .committed);
        _ = try self.logic.onBatchEnd(host);
    }
};

fn expectVerdict(want: cluster_transport.DecisionKind, got: cluster_transport.DecisionKind) !void {
    try testing.expectEqual(want, got);
}

test "two competing isolations do not gather two quorums" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const a = LogOp{ .isolate = .{ .host_id = 1, .lost_host_state_id = 7 } };
    const b = LogOp{ .isolate = .{ .host_id = 1, .lost_host_state_id = 9 } };

    // A mirror that has seen both competing commands rejects each of them,
    // whatever its own author's position is.
    try fixture.place(0, a, 1, .none);
    try fixture.place(1, b, 1, .none);
    try expectVerdict(.rejected_already_isolated, fixture.logic.voteIsolate(1, 7));
    try expectVerdict(.rejected_already_isolated, fixture.logic.voteIsolate(1, 9));

    // A mirror that has seen only A confirms it. With q = 2 that gives A the
    // owner's implicit vote plus this one, while B has no second vote.
    var alone: ClusterFixture = undefined;
    try alone.init();
    defer alone.deinit();
    try alone.place(0, a, 1, .none);
    try expectVerdict(.confirmed, alone.logic.voteIsolate(1, 7));

    // The same terminal slice is the same isolation, not a competitor.
    try alone.place(2, a, 1, .none);
    try expectVerdict(.confirmed, alone.logic.voteIsolate(1, 7));
}

test "an applied slice is never above S_final" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "one" } }, 1, .committed);
    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "two" } }, 2, .committed);
    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "three" } }, 3, .none);
    try fixture.place(1, .nop, 4, .none);

    _ = try fixture.logic.onBatchEnd(1);
    try testing.expectEqual(@as(u128, 1), fixture.sets[1].state);
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].sessions.count());

    fixture.logic.logs[1].statusAt(3).status = .committed;
    _ = try fixture.logic.onBatchEnd(1);
    try testing.expectEqual(@as(u128, 2), fixture.sets[1].state);
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].sessions.count());

    // The isolation applied only after the isolated set reached S_final.
    try fixture.place(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 2 } }, 1, .committed);
    try fixture.place(0, .nop, 2, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(u128, 2), fixture.sets[1].terminal);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[1].state));

    // Slice three is above the terminal one and must not reach the state.
    fixture.logic.logs[1].statusAt(4).status = .committed;
    _ = try fixture.logic.onBatchEnd(1);

    try testing.expectEqual(@as(usize, 2), fixture.sets[1].sessions.count());
    try testing.expect(fixture.sets[1].sessions.get(1) != null);
    try testing.expect(fixture.sets[1].sessions.get(2) != null);
    try testing.expect(fixture.sets[1].sessions.get(3) == null);
    try testing.expectEqual(@as(u64, 4), fixture.logic.logs[1].applied_head);
}

test "the epoch rises exactly once" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[1].state = 3;

    try fixture.place(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 2 } }, 1, .committed);
    try fixture.place(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 3 } }, 2, .committed);
    try fixture.place(0, .nop, 3, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[1].state));
    try testing.expectEqual(@as(u128, 2), fixture.sets[1].terminal);
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[0].registry.count());

    const record = fixture.logic.logs[0].registry.get(.{ .host = 1, .epoch = 0 }).?;
    try testing.expectEqual(@as(u128, 2), record.slice);
    try testing.expect(record.decided);
}

test "host restart passes through all four branches" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const own: u8 = 0;

    // Isolate failed: wait for the host's own CaptureFinish.
    fixture.logic.beginRestart(own);
    try testing.expectEqual(RestartPhase.isolating, fixture.logic.restartPhase());
    const self_isolation = fixture.logic.restartIsolate(own);
    try testing.expectEqual(own, self_isolation.host_id);
    try testing.expectEqual(fixture.sets[own].state, self_isolation.lost_host_state_id);
    const user_op = LogOp{ .create = .{ .compensator = "marker", .payload = "x" } };
    try testing.expectError(error.Backpressured, fixture.logic.admit(own, user_op));

    fixture.logic.restartIsolateFailed();
    try testing.expectEqual(RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try testing.expectError(error.Backpressured, fixture.logic.admit(own, user_op));

    fixture.logic.restartCaptureFinish(1);
    try testing.expectEqual(RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    fixture.logic.restartCaptureFinish(own);
    try testing.expectEqual(RestartPhase.operational, fixture.logic.restartPhase());
    _ = try fixture.logic.admit(own, user_op);

    // Isolate succeeded, finalization failed: wait for the chain's final
    // command, then finish.
    fixture.logic.beginRestart(own);
    fixture.logic.restartIsolateSucceeded();
    try testing.expectEqual(RestartPhase.finalizing, fixture.logic.restartPhase());
    fixture.logic.restartFinalizeFailed();
    try testing.expectEqual(RestartPhase.awaiting_finalize, fixture.logic.restartPhase());
    fixture.logic.restartCaptureFinish(own);
    try testing.expectEqual(RestartPhase.operational, fixture.logic.restartPhase());

    // Isolate succeeded, finalization succeeded: positions start from one.
    try fixture.place(own, .nop, 1, .none);
    fixture.logic.beginRestart(own);
    fixture.logic.restartIsolateSucceeded();
    fixture.logic.restartFinalized();
    try testing.expectEqual(RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[own].status.tail);
    _ = try fixture.logic.admit(own, user_op);
}

test "an operation on a session of another epoch is refused before the log" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "old" } }, 1, .committed);
    try fixture.place(1, .nop, 2, .committed);
    _ = try fixture.logic.onBatchEnd(1);
    try testing.expect(fixture.sets[1].sessions.get(1) != null);

    try fixture.place(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1, .committed);
    try fixture.place(0, .nop, 2, .committed);
    _ = try fixture.logic.onBatchEnd(0);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[1].state));

    const tail_before = fixture.logic.logs[1].status.tail;
    const admission = try fixture.logic.admit(1, .{
        .append = .{ .session_id = 1, .payload = "late" },
    });
    try expectVerdict(.rejected_you_are_late, admission.verdict);
    try testing.expectEqual(tail_before, fixture.logic.logs[1].status.tail);

    const unknown = try fixture.logic.admit(1, .{
        .close = .{ .session_id = 99 },
    });
    try expectVerdict(.rejected_you_are_late, unknown.verdict);
    try testing.expectEqual(tail_before, fixture.logic.logs[1].status.tail);

    const fresh = try fixture.logic.admit(1, .nop);
    try testing.expect(fresh == .ok);
}

fn freeSessionData(sd: state.SessionData) void {
    testing.allocator.free(sd.compensator);
    testing.allocator.free(sd.data.backing);
}

/// Seeds `count` live sessions in `host`'s data set, slices `1..count`, and
/// applies them. Session ids equal the creating slices.
fn seedSessions(fixture: *ClusterFixture, host: u8, count: u32) !void {
    var slice: u128 = 1;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        try fixture.place(host, .{ .create = .{ .compensator = "marker", .payload = "x" } }, slice, .committed);
        slice += 1;
    }
    try fixture.place(host, .nop, slice, .committed);
    _ = try fixture.logic.onBatchEnd(host);
}

/// Applies an isolation of `lost` at `terminal`, authored by `author`.
fn isolate(fixture: *ClusterFixture, author: u8, lost: u8, terminal: u128) !void {
    try fixture.apply(author, .{ .isolate = .{ .host_id = lost, .lost_host_state_id = terminal } }, 1);
}

test "each session is captured exactly once in order" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 4);
    try testing.expectEqual(@as(u32, 4), fixture.sets[1].order.len());

    try isolate(&fixture, 0, 1, 4);
    try testing.expect(fixture.logic.chainOf(1, 0) != null);

    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 4,
        .retry_time = 0x1111,
    } }, 3);
    try fixture.apply(0, .{ .capture_finish = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
    } }, 5);

    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[1].order.len());

    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 4), chain.position);
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u128, 5), chain.last_state);

    // The queue drains in the order list's order: the session ids were minted
    // in that order, and one command gives every blob the same due time.
    try testing.expectEqual(@as(usize, 4), fixture.sets[0].replay_queue.count());
    var want: u128 = 1;
    while (want <= 4) : (want += 1) {
        const blob = (try fixture.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(blob);
        try testing.expectEqual(
            @as(u64, 0x1111),
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );

        const sd = try blobSession(&fixture.ctrl, blob);
        defer freeSessionData(sd);
        try testing.expectEqual(want, sd.original_id);
    }
}

test "capture of a mixed order list takes every session" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 3);
    fixture.sets[1].sessions.get(1).?.state = .ExpectOp;
    fixture.sets[1].sessions.get(2).?.state = .ExpectConsensus;
    fixture.sets[1].sessions.get(3).?.state = .ExpectAcceptedFlush;

    try isolate(&fixture, 0, 1, 3);
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 3,
        .retry_time = 0x30,
    } }, 3);

    // The runtime state no longer decides the source: everything in the order
    // list is captured.
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 3), fixture.sets[0].replay_queue.count());
}

test "a live capture lands in the capturer's queue with the record's due time" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 2);
    try isolate(&fixture, 0, 1, 2);

    const due: u64 = 0x0000_00A1_0000_0002;
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = due,
    } }, 3);

    try testing.expectEqual(@as(usize, 2), fixture.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());

    var want: u128 = 1;
    while (want <= 2) : (want += 1) {
        const blob = (try fixture.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(blob);
        try testing.expectEqual(
            due,
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );
        const sd = try blobSession(&fixture.ctrl, blob);
        defer freeSessionData(sd);
        try testing.expectEqual(want, sd.original_id);
    }
}

test "an isolated host hands both halves of its slice to the capturer" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Three live sessions, one of them parked before the isolation: the slice
    // the capturer has to take is split between the order list and the queue.
    try seedSessions(&fixture, 1, 3);
    const parked = try parkBeforeIsolation(&fixture, 3, 0x33);
    try testing.expectEqual(@as(u32, 2), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());

    try isolate(&fixture, 0, 1, parked);

    // Half one: the live sessions leave the isolated host for the capturer's
    // queue, all at the record's due time.
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = 0x44,
    } }, 3);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 2), fixture.sets[0].replay_queue.count());

    // Half two: the parked blob moves byte for byte and keeps its own due time,
    // because a transfer is a move, not a re-encoding.
    const borrowed = (try fixture.sets[1].replay_queue.peek()).?;
    const before = try testing.allocator.dupe(u8, borrowed);
    defer testing.allocator.free(before);

    try fixture.apply(0, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
    } }, 5);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 3), fixture.sets[0].replay_queue.count());

    // Only now may the chain finish, and it does so with both halves accounted
    // for at the capturer.
    try fixture.apply(0, .{ .capture_finish = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 5,
    } }, 7);
    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u32, 3), chain.position);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());

    // The parked half is due first, so it drains first and still carries the
    // bytes it had before the isolation.
    const first = (try fixture.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(first);
    try testing.expectEqualSlices(u8, before, first);
    try testing.expectEqual(
        @as(u64, 0x33),
        std.mem.readInt(u64, first[replay_queue.RETRY_TIME_OFF..][0..8], .little),
    );

    var want: u128 = 1;
    while (want <= 2) : (want += 1) {
        const blob = (try fixture.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(blob);
        try testing.expectEqual(
            @as(u64, 0x44),
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );
        const sd = try blobSession(&fixture.ctrl, blob);
        defer freeSessionData(sd);
        try testing.expectEqual(want, sd.original_id);
    }
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());
}

test "a capture parks the head with the record's due time, not with now" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 1);
    try isolate(&fixture, 0, 1, 1);

    // Far below any real clock reading: a clock read would push it forward.
    const due: u64 = 1234;
    const before = resources.nowRealtimeNs();
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = due,
    } }, 3);
    const after = resources.nowRealtimeNs();

    try testing.expectEqual(@as(?u64, due), try fixture.sets[0].replay_queue.peekRetryTime());
    try testing.expect(before > due and after > due);
}

test "a captured session is gone from the sessions map and the order list" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 3);
    try isolate(&fixture, 0, 1, 3);

    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = 0x10,
    } }, 3);

    try testing.expectEqual(@as(usize, 1), fixture.sets[1].sessions.count());
    try testing.expect(fixture.sets[1].sessions.get(3) != null);
    try testing.expect(fixture.sets[1].sessions.get(1) == null);
    try testing.expectEqual(@as(u32, 1), fixture.sets[1].order.len());
    try testing.expectEqual(@as(?u128, 3), fixture.sets[1].order.front());
    try testing.expectEqual(@as(u32, 2), fixture.logic.chainOf(1, 0).?.position);
}

test "capture never grows the order list" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 3);
    try isolate(&fixture, 0, 1, 3);

    const capacity = fixture.sets[1].order.keys.len;
    const before = fixture.sets[1].order.len();
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = 0x10,
    } }, 3);

    try testing.expectEqual(before - 2, fixture.sets[1].order.len());
    try testing.expectEqual(capacity, fixture.sets[1].order.keys.len);
}

test "a capture batch drains in chronological order" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 3);
    try isolate(&fixture, 0, 1, 3);

    const due: u64 = 0x7777;
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 3,
        .retry_time = due,
    } }, 3);
    try testing.expectEqual(@as(usize, 3), fixture.sets[0].replay_queue.count());

    // One command gives every session the same due time; the queue breaks the
    // tie by session id, so the batch drains in the order list's order.
    var want: u128 = 1;
    while (want <= 3) : (want += 1) {
        const blob = (try fixture.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(blob);

        try testing.expectEqual(
            due,
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );

        const sd = try blobSession(&fixture.ctrl, blob);
        defer freeSessionData(sd);
        try testing.expectEqual(want, sd.original_id);
    }
}

/// Parks session `id` of host 1 with a record carrying an absolute due time.
fn parkBeforeIsolation(fixture: *ClusterFixture, id: u128, due: u64) !u128 {
    const slice = fixture.sets[1].state + 1;
    try fixture.apply(1, .{ .park = .{
        .session_id = id,
        .retry_time = due,
        .bump = false,
    } }, slice);
    return slice;
}

test "a capture does not skip a session that was parked before the isolation" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 2);
    const parked = try parkBeforeIsolation(&fixture, 2, 0x33);
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());

    try isolate(&fixture, 0, 1, parked);
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);
    // The order list held only the live session; the parked one stays queued.
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());

    try fixture.apply(0, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
    } }, 5);

    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 2), fixture.sets[0].replay_queue.count());

    // The parked session is due first, so it drains first.
    const first = (try fixture.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(first);
    const second = (try fixture.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(second);

    const first_sd = try blobSession(&fixture.ctrl, first);
    defer freeSessionData(first_sd);
    const second_sd = try blobSession(&fixture.ctrl, second);
    defer freeSessionData(second_sd);
    try testing.expectEqual(@as(u128, 2), first_sd.original_id);
    try testing.expectEqual(@as(u128, 1), second_sd.original_id);
}

test "a compensated capture moves blobs without decoding them" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 2);
    const parked = try parkBeforeIsolation(&fixture, 2, 0x33);
    try isolate(&fixture, 0, 1, parked);

    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);

    const borrowed = (try fixture.sets[1].replay_queue.peek()).?;
    const before = try testing.allocator.dupe(u8, borrowed);
    defer testing.allocator.free(before);

    try fixture.apply(0, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
    } }, 5);

    const moved = (try fixture.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(moved);
    try testing.expectEqualSlices(u8, before, moved);
    try testing.expectEqual(@as(u32, 0), try replay_queue.retryCountOf(moved));
    try testing.expectEqualStrings("marker", try replay_queue.compensatorOf(moved));
}

test "a capture finish requires the isolated queue to be empty" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 2);
    const parked = try parkBeforeIsolation(&fixture, 2, 0x33);
    try isolate(&fixture, 0, 1, parked);

    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);

    const finish = ChainCommand{
        .kind = .capture_finish,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 0,
    };
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());
    try expectVerdict(.rejected_you_are_late, fixture.logic.voteCapture(2, 1, finish));
    try testing.expectError(error.CorruptInput, fixture.logic.applyChainCommand(0, 5, finish, true));

    try fixture.apply(0, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
    } }, 5);
    try expectVerdict(.confirmed, fixture.logic.voteCapture(2, 1, .{
        .kind = .capture_finish,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 5,
        .n = 0,
    }));
}

test "two replicas capture one terminal slice into byte-equal queues" {
    var first: ClusterFixture = undefined;
    try first.init();
    defer first.deinit();

    var second: ClusterFixture = undefined;
    try second.init();
    defer second.deinit();

    try seedSessions(&first, 1, 2);
    try seedSessions(&second, 1, 2);
    try isolate(&first, 0, 1, 2);
    try isolate(&second, 0, 1, 2);

    const record = LogOp{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = 0x5151,
    } };
    try first.apply(0, record, 3);
    try second.apply(0, record, 3);

    try testing.expectEqual(@as(usize, 2), first.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 2), second.sets[0].replay_queue.count());

    while (try first.sets[0].replay_queue.pop()) |a| {
        defer testing.allocator.free(a);
        const b = (try second.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, a, b);
    }
    try testing.expectEqual(@as(usize, 0), second.sets[0].replay_queue.count());
}

test "competing capture commands do not make two quorums" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 2);
    try isolate(&fixture, 0, 1, 2);

    const first = ChainCommand{
        .kind = .capture,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
    };
    const second = first;

    // The first command is pending on its author's log; the second one, cast
    // elsewhere, sees it and refuses the same position.
    try fixture.place(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3, .none);
    try expectVerdict(.rejected_you_are_late, fixture.logic.voteCapture(2, 1, second));
    try expectVerdict(.confirmed, fixture.logic.voteCapture(0, 3, first));

    // A rejected competitor no longer counts.
    fixture.logic.logs[0].statusAt(3).status = .rejected;
    try expectVerdict(.confirmed, fixture.logic.voteCapture(2, 1, second));
}

test "a rejected command does not move the position" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 2);
    try isolate(&fixture, 0, 1, 2);

    try fixture.place(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3, .rejected);
    try fixture.place(0, .nop, 4, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(u32, 0), fixture.logic.chainOf(1, 0).?.position);
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());

    // The next command may reference the rejected record's slice: it sits at
    // the same position as its predecessor.
    const next = ChainCommand{
        .kind = .capture,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 2,
    };
    try expectVerdict(.confirmed, fixture.logic.voteCapture(2, 1, next));

    try fixture.apply(2, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 2,
        .retry_time = 0x22,
    } }, 1);

    try testing.expectEqual(@as(u32, 2), fixture.logic.chainOf(1, 0).?.position);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(usize, 2), fixture.sets[2].replay_queue.count());
}

test "a rejected capture leaves the queue untouched" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 2);
    try isolate(&fixture, 0, 1, 2);

    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());

    try fixture.place(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
        .retry_time = 0x22,
    } }, 5, .rejected);
    try fixture.place(0, .nop, 6, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(?u128, 2), fixture.sets[1].order.front());
    try testing.expectEqual(@as(u32, 1), chain.position);

    // The rejected record is an admissible point at the same position.
    try testing.expectEqual(@as(usize, 1), chain.parked.items.len);
    try testing.expectEqual(@as(u8, 0), chain.parked.items[0].host);
    try testing.expectEqual(@as(u128, 5), chain.parked.items[0].slice);
}

test "a rejected capture applied after the chain moved does not stall its log" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 2);
    try isolate(&fixture, 0, 1, 2);

    // Two commands with the same point. Host 2's copy wins and moves the
    // chain; host 0's copy is rejected and applies later.
    try fixture.apply(2, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 5);
    try testing.expectEqual(@as(u32, 1), fixture.logic.chainOf(1, 0).?.position);

    try fixture.place(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3, .rejected);
    try fixture.place(0, .nop, 4, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    // The rejected record applied instead of blocking on a stale point, and
    // it is no longer an admissible point.
    try testing.expectEqual(@as(u64, 4), fixture.logic.logs[0].applied_head);
    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 1), chain.position);
    try testing.expectEqual(@as(usize, 0), chain.parked.items.len);
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());

    // A follow-up that still references the stale point is refused.
    const stale = ChainCommand{
        .kind = .capture,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
    };
    try expectVerdict(.rejected_you_are_late, fixture.logic.voteCapture(2, 1, stale));
}

test "capture finish is idempotent" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 1, 1);
    try isolate(&fixture, 0, 1, 1);
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3);

    try fixture.apply(0, .{ .capture_finish = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
    } }, 5);

    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u32, 1), chain.position);

    // A repeat that points at the first finish changes nothing.
    try fixture.logic.applyChainCommand(0, 7, .{
        .kind = .capture_finish,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 5,
        .n = 0,
    }, true);
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u32, 1), chain.position);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
}

test "compensation mints the new id at apply, not at proposal" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const created = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "hello" },
    });
    fixture.logic.commitMutation(created.slice(), 0);

    const original_id = fixture.set.state;
    const queued = try fixture.logic.onMutation(0, .{
        .repeat = .{ .session_id = original_id, .retry_time = 0 },
    });
    fixture.logic.commitMutation(queued.slice(), 0);

    try testing.expectEqual(@as(usize, 0), fixture.set.sessions.count());
    try testing.expectEqual(@as(usize, 1), fixture.set.replay_queue.count());

    var pool = PoolView{ .suitable = true };
    const seq = (try fixture.logic.onWheelTicker(0, pool.view())).?;
    const plan = seq.items[seq.len - 1];
    try testing.expectEqual(state.LogOpTag.compensate, plan.kind);
    try testing.expectEqual(@as(usize, 1), fixture.set.replay_queue.count());
    try testing.expect(fixture.set.sessions.get(plan.slice) == null);

    fixture.logic.commitMutation(seq.slice(), 0);

    const session = fixture.set.sessions.get(plan.slice) orelse return error.MissingSession;
    try testing.expectEqual(original_id, session.data.original_id);
    try testing.expectEqual(@as(usize, 0), fixture.set.replay_queue.count());
}

test "compensation resumes on the wheel ticker" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const created = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "hello" },
    });
    fixture.logic.commitMutation(created.slice(), 0);
    const queued = try fixture.logic.onMutation(0, .{
        .repeat = .{ .session_id = fixture.set.state, .retry_time = 0 },
    });
    fixture.logic.commitMutation(queued.slice(), 0);

    // A full ring defers the proposal; the queue keeps the blob.
    const log = &fixture.logic.logs[0];
    var pool = PoolView{ .suitable = true };
    while (log.canAccept()) _ = log.pushSlot();
    try testing.expectError(error.Backpressured, fixture.logic.onWheelTicker(0, pool.view()));
    try testing.expectEqual(@as(usize, 1), fixture.set.replay_queue.count());

    while (log.status.len() > 0) {
        log.status.head += 1;
        _ = log.ring.popFront();
    }
    try testing.expect(log.canAccept());

    const seq = (try fixture.logic.onWheelTicker(0, pool.view())).?;
    const plan = seq.items[seq.len - 1];
    try testing.expectEqual(state.LogOpTag.compensate, plan.kind);
    try testing.expectEqual(@as(usize, 1), fixture.set.replay_queue.count());
}

test "the ticker asks for an address before it compensates" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try devCreate(&fixture, "x");
    try devApply(&fixture, .{ .park = .{ .session_id = id, .retry_time = 1, .bump = false } });

    var pool = PoolView{ .suitable = false, .free = 2 };
    const before = resources.nowRealtimeNs();
    const seq = (try fixture.logic.onWheelTicker(0, pool.view())).?;
    const after = resources.nowRealtimeNs();

    // No connection yet: the head is delayed and the front is asked for the
    // one free address of the name.
    try testing.expectEqual(@as(u8, 1), seq.len);
    try testing.expectEqual(state.LogOpTag.delay, seq.items[0].kind);
    try testing.expectEqual(@as(usize, 1), pool.request_count);
    try testing.expectEqual(@as(u16, 1), pool.requested_id);
    try testing.expectEqual(@as(u8, 2), pool.requests[0]);

    fixture.logic.commitMutation(seq.slice(), 0);

    const due = (try fixture.set.replay_queue.peekRetryTime()).?;
    const delay: u64 = @intCast(fixture.ctrl.cfg.compensator_delay.value());
    try testing.expect(due >= before + delay);
    try testing.expect(due <= after + delay);
}

test "the ticker parks the head when the name has no free address" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try devCreate(&fixture, "x");
    try devApply(&fixture, .{ .park = .{ .session_id = id, .retry_time = 1, .bump = false } });

    var pool = PoolView{ .suitable = false, .free = null };
    const before = resources.nowRealtimeNs();
    const seq = (try fixture.logic.onWheelTicker(0, pool.view())).?;
    const after = resources.nowRealtimeNs();

    try testing.expectEqual(@as(u8, 1), seq.len);
    try testing.expectEqual(state.LogOpTag.delay, seq.items[0].kind);
    try testing.expectEqual(@as(usize, 0), pool.request_count);

    fixture.logic.commitMutation(seq.slice(), 0);

    const due = (try fixture.set.replay_queue.peekRetryTime()).?;
    const delay: u64 = @intCast(fixture.ctrl.cfg.compensation_delay.value());
    try testing.expect(due >= before + delay);
    try testing.expect(due <= after + delay);
}

test "backpressure leaves the queue and the head untouched and asks for nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try devCreate(&fixture, "x");
    try devApply(&fixture, .{ .park = .{ .session_id = id, .retry_time = 1, .bump = false } });
    const before = try testing.allocator.dupe(u8, (try fixture.set.replay_queue.peek()).?);
    defer testing.allocator.free(before);

    const log = &fixture.logic.logs[0];
    while (log.canAccept()) _ = log.pushSlot();

    var pool = PoolView{ .suitable = false, .free = 0 };
    try testing.expectError(error.Backpressured, fixture.logic.onWheelTicker(0, pool.view()));

    try testing.expectEqual(@as(usize, 1), fixture.set.replay_queue.count());
    try testing.expectEqual(@as(?u64, 1), try fixture.set.replay_queue.peekRetryTime());
    try testing.expectEqualSlices(u8, before, (try fixture.set.replay_queue.peek()).?);
    // A dial request without a delayed head would only multiply duplicates.
    try testing.expectEqual(@as(usize, 0), pool.request_count);
}

test "the ticker plans at most one record per pass" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const first = try devCreate(&fixture, "a");
    const second = try devCreate(&fixture, "b");
    try devApply(&fixture, .{ .park = .{ .session_id = first, .retry_time = 1, .bump = false } });
    try devApply(&fixture, .{ .park = .{ .session_id = second, .retry_time = 1, .bump = false } });
    try testing.expectEqual(@as(usize, 2), fixture.set.replay_queue.count());

    var pool = PoolView{ .suitable = true };
    const seq = (try fixture.logic.onWheelTicker(0, pool.view())).?;
    try testing.expectEqual(@as(u8, 1), seq.len);
    try testing.expectEqual(state.LogOpTag.compensate, seq.items[0].kind);
}

test "a second pass before the record applies plans nothing" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 0, 1);
    try fixture.apply(0, .{ .park = .{ .session_id = 1, .retry_time = 1, .bump = false } }, 3);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());

    var pool = PoolView{ .suitable = true };
    const seq = (try fixture.logic.onWheelTicker(0, pool.view())).?;
    try testing.expectEqual(state.LogOpTag.compensate, seq.items[0].kind);

    // One link took the delivery task, so the record is on the log and its
    // verdict is still open: the next pass must not plan another one.
    fixture.logic.commitMutation(seq.slice(), 1);
    try testing.expect((try fixture.logic.onWheelTicker(0, pool.view())) == null);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
}

test "a decided record lets the ticker plan again" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 0, 1);
    try fixture.apply(0, .{ .park = .{ .session_id = 1, .retry_time = 1, .bump = false } }, 3);

    var pool = PoolView{ .suitable = true };
    const seq = (try fixture.logic.onWheelTicker(0, pool.view())).?;
    const position = seq.items[0].position;
    fixture.logic.commitMutation(seq.slice(), 1);

    // The verdict arrives and the record applies as a rejected no-op, so the
    // head did not move and the ticker may consider it again.
    const log = &fixture.logic.logs[0];
    log.statusAt(position).decide(.rejected);
    log.noteDecided(position);
    try fixture.place(0, .nop, seq.items[0].slice + 1, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expect(!fixture.logic.tickerGuarded(0, 1));
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
    const again = (try fixture.logic.onWheelTicker(0, pool.view())).?;
    try testing.expectEqual(state.LogOpTag.compensate, again.items[again.len - 1].kind);
}

test "an applied delay wakes the ticker without waiting for the tick" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedSessions(&fixture, 0, 1);
    try fixture.apply(0, .{ .park = .{ .session_id = 1, .retry_time = 1, .bump = false } }, 3);

    var pool = PoolView{ .suitable = false, .free = null };
    const seq = (try fixture.logic.onWheelTicker(0, pool.view())).?;
    const position = seq.items[0].position;
    try testing.expectEqual(state.LogOpTag.delay, seq.items[0].kind);
    fixture.logic.commitMutation(seq.slice(), 1);

    const log = &fixture.logic.logs[0];
    log.statusAt(position).decide(.committed);
    log.noteDecided(position);
    try fixture.place(0, .nop, seq.items[0].slice + 1, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    // The applied record released the guard and moved the head's due time, so
    // the very next pass sees the new time instead of the old one.
    try testing.expect(!fixture.logic.tickerGuarded(0, 1));
    try testing.expect((try fixture.sets[0].replay_queue.peekRetryTime()).? > resources.nowRealtimeNs());
    try testing.expect((try fixture.logic.onWheelTicker(0, pool.view())) == null);
}

test "a head without a known compensator is closed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var payload = [_]u8{ 1, 'x' };
    const sd = state.SessionData{
        .original_id = 77,
        .compensator = "ghost",
        .retry_count = 0,
        .data = .{ .backing = &payload, .len = payload.len },
    };
    const bytes = try fixture.ctrl.encodeSessionData(&sd);
    defer testing.allocator.free(bytes);
    const blob = try fixture.ctrl.makeReplayBlob(1, 77, bytes);
    defer testing.allocator.free(blob);
    try fixture.set.replay_queue.push(blob);

    var pool = PoolView{ .suitable = true };
    const seq = (try fixture.logic.onWheelTicker(0, pool.view())).?;
    const plan = seq.items[seq.len - 1];
    try testing.expectEqual(state.LogOpTag.close, plan.kind);

    var r = binary.Reader.init(plan.body);
    const decoded = try decodeLogBody(&r, &.{});
    switch (decoded.op) {
        .close => |record| try testing.expectEqual(@as(u128, 77), record.session_id),
        else => return error.CorruptInput,
    }

    fixture.logic.commitMutation(seq.slice(), 0);
    try testing.expectEqual(@as(usize, 0), fixture.set.replay_queue.count());
}

test "repeat parks with the record's due time, not with now" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try devCreate(&fixture, "x");
    const due: u64 = 987_654;
    try devApply(&fixture, .{ .repeat = .{ .session_id = id, .retry_time = due } });

    try testing.expectEqual(@as(usize, 0), fixture.set.sessions.count());
    try testing.expectEqual(@as(?u64, due), try fixture.set.replay_queue.peekRetryTime());
    try testing.expectEqual(@as(?u128, id), try fixture.set.replay_queue.peekSessionId());
}

test "park bumps retry_count only when the record says so" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const quiet = try devCreate(&fixture, "a");
    const loud = try devCreate(&fixture, "b");
    fixture.set.sessions.get(quiet).?.data.retry_count = 4;
    fixture.set.sessions.get(loud).?.data.retry_count = 4;

    try devApply(&fixture, .{ .park = .{ .session_id = quiet, .retry_time = 10, .bump = false } });
    try devApply(&fixture, .{ .park = .{ .session_id = loud, .retry_time = 20, .bump = true } });

    try testing.expectEqual(@as(usize, 2), fixture.set.replay_queue.count());

    const first = (try fixture.set.replay_queue.pop()).?;
    defer testing.allocator.free(first);
    try testing.expectEqual(@as(u128, quiet), std.mem.readInt(u128, first[8..][0..16], .little));
    try testing.expectEqual(@as(u32, 4), try replay_queue.retryCountOf(first));

    const second = (try fixture.set.replay_queue.pop()).?;
    defer testing.allocator.free(second);
    try testing.expectEqual(@as(u128, loud), std.mem.readInt(u128, second[8..][0..16], .little));
    try testing.expectEqual(@as(u32, 5), try replay_queue.retryCountOf(second));
}

test "delay moves the head without touching the session data" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try devCreate(&fixture, "keep");
    fixture.set.sessions.get(id).?.data.retry_count = 3;
    try devApply(&fixture, .{ .park = .{ .session_id = id, .retry_time = 10, .bump = false } });

    const before = try testing.allocator.dupe(u8, (try fixture.set.replay_queue.peek()).?);
    defer testing.allocator.free(before);

    try devApply(&fixture, .{ .delay = .{ .retry_time = 50 } });

    const after = (try fixture.set.replay_queue.peek()).?;
    try testing.expectEqual(@as(?u64, 50), try fixture.set.replay_queue.peekRetryTime());
    try testing.expectEqualSlices(u8, before[8..], after[8..]);
    // `retry_count` survives: a delay is not an attempt.
    try testing.expectEqual(@as(u32, 3), try replay_queue.retryCountOf(after));
    try testing.expectEqualStrings("marker", try replay_queue.compensatorOf(after));
}

test "retry_count survives delay" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try devCreate(&fixture, "x");
    fixture.set.sessions.get(id).?.data.retry_count = 6;
    try devApply(&fixture, .{ .park = .{ .session_id = id, .retry_time = 10, .bump = false } });
    try devApply(&fixture, .{ .delay = .{ .retry_time = 99 } });

    const head = (try fixture.set.replay_queue.peek()).?;
    try testing.expectEqual(@as(u32, 6), try replay_queue.retryCountOf(head));
    const sd = try blobSession(&fixture.ctrl, head);
    defer freeSessionData(sd);
    try testing.expectEqual(@as(u32, 6), sd.retry_count);
}

test "delay on an empty queue is a no-op" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.logic.applyDelay(0, 1, .{ .retry_time = 5 });
    try testing.expectEqual(@as(usize, 0), fixture.set.replay_queue.count());
    try testing.expectEqual(@as(u128, 1), fixture.set.state);
}

test "two replicas apply one delay and keep the same order" {
    var first: Fixture = undefined;
    try first.init();
    defer first.deinit();

    var second: Fixture = undefined;
    try second.init();
    defer second.deinit();

    for ([_]*Fixture{ &first, &second }) |fixture| {
        const a = try devCreate(fixture, "a");
        const b = try devCreate(fixture, "b");
        try devApply(fixture, .{ .park = .{ .session_id = a, .retry_time = 100, .bump = false } });
        try devApply(fixture, .{ .park = .{ .session_id = b, .retry_time = 200, .bump = false } });
        // The earlier blob moves behind the later one on both replicas.
        try devApply(fixture, .{ .delay = .{ .retry_time = 300 } });
    }

    // `b` (due 200) now precedes the delayed `a` (due 300), identically on
    // both replicas, byte for byte.
    const expected = [_]struct { id: u128, due: u64 }{
        .{ .id = 2, .due = 200 },
        .{ .id = 1, .due = 300 },
    };
    for (expected) |want| {
        const a = (try first.set.replay_queue.pop()).?;
        defer testing.allocator.free(a);
        const b = (try second.set.replay_queue.pop()).?;
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, a, b);
        try testing.expectEqual(want.id, std.mem.readInt(u128, a[8..][0..16], .little));
        try testing.expectEqual(want.due, std.mem.readInt(u64, a[0..8], .little));
    }
    try testing.expectEqual(@as(usize, 0), first.set.replay_queue.count());
    try testing.expectEqual(@as(usize, 0), second.set.replay_queue.count());
}

test "the log body rejects a zero capture count" {
    var encode_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var w = binary.Writer.init(&encode_buf);
    try testing.expectError(error.ZeroCount, encodeLogBody(&w, .{
        .capture = .{ .lost_host_id = 0, .host_id = 1, .host_state_id = 2, .n = 0, .retry_time = 0 },
    }, null));
    try testing.expectError(error.ZeroCount, encodeLogBody(&w, .{
        .capture_compensate = .{ .lost_host_id = 0, .host_id = 1, .host_state_id = 2, .n = 0 },
    }, null));

    var bytes: [1 + 1 + 1 + 1 + 16 + 4]u8 = undefined;
    var bw = binary.Writer.init(&bytes);
    try bw.putScalar(@backingInt(state.LogOpTag.capture));
    try bw.putUvarint(22);
    try bw.putScalar(@as(u8, 0));
    try bw.putScalar(@as(u8, 1));
    try bw.putU128(2);
    try bw.putScalar(@as(u32, 0));

    var r = binary.Reader.init(bytes[0..bw.pos]);
    try testing.expectError(error.ZeroCount, decodeLogBody(&r, &.{}));
}

/// Encodes one recovery record into the caller's buffer.
fn recoveryRecord(op: LogOp, slice: u128, envelope: ?Envelope, dst: []u8) !RecoveryRecord {
    var w = binary.Writer.init(dst);
    try encodeLogBody(&w, op, envelope);
    return .{ .slice = slice, .body = dst[0..w.pos] };
}

test "a cold start equals continuous operation" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const ops = [_]LogOp{
        .{ .create = .{ .compensator = "marker", .payload = "alpha" } },
        .{ .append = .{ .session_id = 1, .payload = "!" } },
        .{ .create = .{ .compensator = "marker", .payload = "beta" } },
        .{ .overwrite = .{ .session_id = 1, .payload = "gamma" } },
        .{ .repeat = .{ .session_id = 3, .retry_time = 5 } },
    };

    // The continuous path applies every op directly.
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, ops[i]);
        fixture.logic.commitMutation(seq.slice(), 0);
    }

    var dump: std.ArrayList(u8) = .empty;
    defer dump.deinit(testing.allocator);
    try fixture.ctrl.dumpIndexState(&fixture.set, &.{}, &dump);

    var loaded = try fixture.ctrl.loadIndexState(dump.items);
    defer fixture.ctrl.deinitLoadedIndex(&loaded);
    // The state is runtime-only: the snapshot's file name carries it.
    loaded.st.state = fixture.set.state;
    try testing.expectEqual(@as(u128, 2), loaded.st.state);
    try testing.expectEqual(@as(u128, 2), loaded.st.applied[0]);

    var bodies: [3][cluster_transport.FRAME_CAP]u8 = undefined;
    var records: [3]RecoveryRecord = undefined;
    i = 0;
    while (i < 3) : (i += 1) {
        records[i] = try recoveryRecord(ops[2 + i], 3 + i, null, &bodies[i]);
    }

    var cold = try fixture.ctrl.initConsensus(1, fixture.cfg.ring_ops_exponent);
    defer fixture.ctrl.deinitConsensus(&cold);
    var cold_ptrs = [1]*state.IndexState{&loaded.st};
    var cold_logic = IndexLogic.init(&fixture.ctrl, &cold, &cold_ptrs, 0);
    try cold_logic.recover(&[_]RecoveryTail{.{ .host = 0, .records = &records }});

    // The continuous side catches up on the same records.
    i = 2;
    while (i < ops.len) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, ops[i]);
        fixture.logic.commitMutation(seq.slice(), 0);
    }

    try expectSameState(&fixture.ctrl, &fixture.set, &loaded.st);
    try testing.expectEqual(fixture.set.state, loaded.st.state);
    try testing.expectEqual(fixture.set.sessions.count(), loaded.st.sessions.count());
    try testing.expectEqual(fixture.set.replay_queue.count(), loaded.st.replay_queue.count());
}

test "a foreign log tail replay skips slices at or below applied" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var frontier = [_]u128{ 42, 42, 42 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 42, &frontier);

    const host: u8 = 1;
    fixture.sets[host].state = 20;
    fixture.sets[host].applied[host] = 20;

    var body_create: [cluster_transport.FRAME_CAP]u8 = undefined;
    var body_nop: [cluster_transport.FRAME_CAP]u8 = undefined;
    const records = [_]RecoveryRecord{
        try recoveryRecord(.{ .create = .{ .compensator = "marker", .payload = "late" } }, 20, null, &body_create),
        try recoveryRecord(.nop, 21, null, &body_nop),
    };

    try fixture.logic.recover(&[_]RecoveryTail{.{ .host = host, .records = &records }});

    // The create at the applied slice was skipped; the nop applied and moved
    // the horizon.
    try testing.expect(fixture.sets[host].sessions.get(20) == null);
    try testing.expectEqual(@as(u128, 21), fixture.sets[host].applied[host]);
    try testing.expectEqual(@as(u128, 20), fixture.sets[host].state);
}

test "truncation never cuts an undecided isolation" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var frontier = [_]u128{ 200, 200, 200 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 200, &frontier);

    fixture.sets[2].state = 10;
    _ = try fixture.ctrl.applyIndexOp(&fixture.sets[2], .{ .create = .{ .compensator = "marker", .payload = "kept" } });

    var bodies: [16][cluster_transport.FRAME_CAP]u8 = undefined;
    var records: [16]RecoveryRecord = undefined;
    const committed = [_]u8{1};
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        const slice: u128 = 100 + i;
        const op: LogOp = if (i == 0)
            .{ .isolate = .{ .host_id = 2, .lost_host_state_id = 10 } }
        else if (i == 15)
            .{ .isolate = .{ .host_id = 2, .lost_host_state_id = 10 } }
        else
            .nop;

        const envelope: ?Envelope = if (i == 0) .{
            .start_state_idx = slice,
            .no_of_decisions = 1,
            .decisions = &committed,
        } else null;

        records[i] = try recoveryRecord(op, slice, envelope, &bodies[i]);
    }

    try fixture.logic.recover(&[_]RecoveryTail{.{ .host = 0, .records = &records }});

    // The ring window keeps the newest 14 records: the committed isolation
    // in the cut prefix never applied, and the kept undecided one resolved to
    // `rejected`.
    try testing.expectEqual(@as(u128, 0), fixture.sets[2].terminal);
    try testing.expectEqual(@as(u32, 0), state.epochOf(fixture.sets[2].state));
    try testing.expect(fixture.sets[2].sessions.get(10) != null);
}

test "chain history survives until capture finish and the horizons" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const key = state.ChainKey{ .lost_host = 1, .epoch = 2 };
    const got = try fixture.logic.logs[0].chains.getOrPut(key);
    got.value_ptr.* = .{
        .terminal = 10,
        .last_host = 0,
        .last_state = 20,
    };

    var low = [_]u128{ 19, 19, 19 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 19, &low);

    fixture.logic.collectChains();
    try testing.expect(fixture.logic.logs[0].chains.getPtr(key) != null);

    fixture.logic.logs[0].chains.getPtr(key).?.finished = true;
    fixture.logic.collectChains();
    try testing.expect(fixture.logic.logs[0].chains.getPtr(key) != null);

    var high = [_]u128{ 21, 21, 21 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 21, &high);

    fixture.logic.collectChains();
    try testing.expect(fixture.logic.logs[0].chains.getPtr(key) == null);
}

test "a dead log's component is its terminal slice" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Every base still names the dead log's old slice: component one.
    var frontier = [_]u128{ 100, 100, 1 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 200, &frontier);

    try testing.expectEqual(@as(u128, 1), fixture.logic.horizon());

    // Host two was isolated at slice forty and its data set rose an epoch.
    fixture.sets[2].terminal = 40;
    fixture.sets[2].state = state.atEpochStart(
        fixture.sets[2].state,
        state.epochOf(fixture.sets[2].state) + 1,
    );

    // No slice above forty exists on that log, so the stale components in the
    // other frontiers stop pinning the watermark.
    try testing.expectEqual(@as(u128, 40), fixture.logic.horizon());

    // Chain history past that slice releases even though the bases still name
    // the old components.
    const key = state.ChainKey{ .lost_host = 2, .epoch = 0 };
    const got = try fixture.logic.logs[0].chains.getOrPut(key);
    got.value_ptr.* = .{
        .terminal = 40,
        .last_host = 0,
        .last_state = 39,
        .finished = true,
        .parked = .empty,
    };
    fixture.logic.collectChains();
    try testing.expect(fixture.logic.logs[0].chains.getPtr(key) == null);
}

test "recovery ignores a dead log's stale horizon component" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var frontier = [_]u128{ 100, 100, 1 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 200, &frontier);

    fixture.sets[2].terminal = 40;
    fixture.sets[2].state = state.atEpochStart(
        fixture.sets[2].state,
        state.epochOf(fixture.sets[2].state) + 1,
    );

    const committed = [_]u8{1};
    var body_create: [cluster_transport.FRAME_CAP]u8 = undefined;
    var body_nop: [cluster_transport.FRAME_CAP]u8 = undefined;
    const records = [_]RecoveryRecord{
        try recoveryRecord(
            .{ .create = .{ .compensator = "marker", .payload = "kept" } },
            20,
            .{ .start_state_idx = 20, .no_of_decisions = 1, .decisions = &committed },
            &body_create,
        ),
        try recoveryRecord(.nop, 21, null, &body_nop),
    };

    try fixture.logic.recover(&[_]RecoveryTail{.{ .host = 0, .records = &records }});

    // Slice twenty sits above the stale component one but below the dead
    // log's terminal slice, so the create applies.
    try testing.expect(fixture.sets[0].sessions.get(20) != null);
    try testing.expectEqual(@as(u128, 21), fixture.sets[0].applied[0]);
}

const CounterLog = struct {
    records: usize = 0,
    awaiting: u64 = 0,
    explicit: u64 = 0,
    loss: u64 = 0,

    fn info(self: *CounterLog, message: []const u8, args: anytype) void {
        _ = message;
        self.records += 1;
        const names = @typeInfo(@TypeOf(args)).@"struct".field_names;
        inline for (names) |name| {
            if (comptime std.mem.eql(u8, name, "positions_awaiting_quorum")) {
                self.awaiting = @max(self.awaiting, @field(args, name));
            } else if (comptime std.mem.eql(u8, name, "rejected_by_explicit_vote")) {
                self.explicit = @max(self.explicit, @field(args, name));
            } else if (comptime std.mem.eql(u8, name, "rejected_by_delivery_loss")) {
                self.loss = @max(self.loss, @field(args, name));
            }
        }
    }
};

test "counters are emitted to the log" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const explicit = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "explicit" },
    });
    fixture.logic.commitMutation(explicit.slice(), 2);
    fixture.logic.onDecision(0, 1, .{
        .state_id = explicit.items[0].slice,
        .decision = .rejected_you_are_late,
    });

    const lost = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "lost" },
    });
    fixture.logic.commitMutation(lost.slice(), 2);
    fixture.logic.onLostTask(0, lost.items[0].position, 1);
    fixture.logic.onLostTask(0, lost.items[0].position, 2);

    var log = CounterLog{};
    fixture.logic.logCounters(&log);

    try testing.expectEqual(@as(usize, CLUSTER_HOSTS), log.records);
    try testing.expectEqual(@as(u64, 2), log.awaiting);
    try testing.expectEqual(@as(u64, 1), log.explicit);
    try testing.expectEqual(@as(u64, 1), log.loss);
}

test "a link death in flight rejects by delivery loss" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(seq.slice(), 2);

    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).positions_awaiting_quorum);

    fixture.logic.onSendDone(0, 1);
    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[0].statusAt(1).status);

    fixture.logic.onLostTask(0, 1, 1);
    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[0].statusAt(1).status);

    fixture.logic.onLostTask(0, 1, 2);
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(1).status);

    const counters = fixture.logic.counters(0);
    try testing.expectEqual(@as(u64, 1), counters.rejected_by_delivery_loss);
    try testing.expectEqual(@as(u64, 0), counters.rejected_by_explicit_vote);

    fixture.logic.onLostTask(0, 1, 2);
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).rejected_by_delivery_loss);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
}

test "a slow quorum holds the applied head" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const create = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(create.slice(), 2);
    const nop = try fixture.logic.onMutation(0, .nop);
    fixture.logic.commitMutation(nop.slice(), 0);

    try testing.expect((try fixture.logic.onBatchEnd(0)) == null);
    try testing.expectEqual(@as(u64, 0), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).positions_awaiting_quorum);

    fixture.logic.onDecision(0, 1, .{
        .state_id = create.items[0].slice,
        .decision = .confirmed,
    });
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(usize, 1), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(u64, 2), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(1).status);
}

test "duplicate and reordered decisions converge" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var slices: [3]u128 = undefined;
    var i: usize = 0;
    while (i < slices.len) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, .{
            .create = .{ .compensator = "marker", .payload = "x" },
        });
        fixture.logic.commitMutation(seq.slice(), 2);
        slices[i] = seq.items[0].slice;
    }
    const nop = try fixture.logic.onMutation(0, .nop);
    fixture.logic.commitMutation(nop.slice(), 0);

    fixture.logic.onDecision(0, 1, .{ .state_id = slices[2], .decision = .confirmed });
    fixture.logic.onDecision(0, 1, .{ .state_id = slices[0], .decision = .confirmed });
    fixture.logic.onDecision(0, 1, .{ .state_id = slices[0], .decision = .confirmed });
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(u64, 0), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());

    fixture.logic.onDecision(0, 1, .{ .state_id = slices[1], .decision = .confirmed });
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(usize, 3), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(u64, 4), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(u16, 1), fixture.logic.logs[0].statusAt(1).votes());
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_explicit_vote);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_delivery_loss);
}

test "a full ring refuses before writing and keeps the accepted positions" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];
    const accepted: u64 = log.status.window() - 1;
    var i: u64 = 0;
    while (i < accepted) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, .{
            .create = .{ .compensator = "marker", .payload = "x" },
        });
        fixture.logic.commitMutation(seq.slice(), 2);
    }

    const tail_before = log.status.tail;
    const free_before = fixture.consensus.free_len;
    try testing.expectEqual(accepted, log.counters.positions_awaiting_quorum);

    try testing.expectError(error.Backpressured, fixture.logic.onMutation(0, .nop));
    try testing.expectEqual(tail_before, log.status.tail);
    try testing.expectEqual(free_before, fixture.consensus.free_len);

    var pos: u64 = 1;
    while (pos <= accepted) : (pos += 1) {
        try testing.expectEqual(state.OpStatus.none, log.statusAt(pos).status);
        fixture.logic.onDecision(0, 1, .{ .state_id = pos, .decision = .confirmed });
    }

    const carrier = (try fixture.logic.onBatchEnd(0)).?;
    try testing.expectEqual(state.LogOpTag.nop, carrier.kind);
    fixture.logic.commitMutation(&.{carrier}, 0);
    try testing.expectEqual(@as(u64, 14), log.status.head);

    const next = try fixture.logic.onMutation(0, .nop);
    try testing.expectEqual(@as(u64, 16), next.items[0].position);
}

test "a host restart drops the old epoch's in-flight positions" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "old" },
    });
    fixture.logic.commitMutation(seq.slice(), 2);

    fixture.logic.beginRestart(0);
    try testing.expectError(error.Backpressured, fixture.logic.admit(0, .{
        .create = .{ .compensator = "marker", .payload = "user" },
    }));

    fixture.logic.restartIsolateSucceeded();
    fixture.logic.restartFinalized();

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
    try testing.expectEqual(@as(u64, 1), log.counters.positions_awaiting_quorum);

    fixture.logic.onSendDone(0, 1);
    fixture.logic.onLostTask(0, 1, 1);
    fixture.logic.onDecision(0, 1, .{ .state_id = seq.items[0].slice, .decision = .confirmed });

    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), log.counters.rejected_by_delivery_loss);

    _ = try fixture.logic.admit(0, .{
        .create = .{ .compensator = "marker", .payload = "fresh" },
    });
    const fresh = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "fresh" },
    });
    fixture.logic.commitMutation(fresh.slice(), 2);

    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(state.OpStatus.none, log.statusAt(1).status);
}

test "a base appears under a continuous stream" {
    var fixture: Fixture = undefined;
    try fixture.initWithBase(2);
    defer fixture.deinit();

    const first = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "a" },
    });
    try testing.expectEqual(@as(u8, 1), first.len);
    fixture.logic.commitMutation(first.slice(), 0);

    const second = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "b" },
    });
    try testing.expectEqual(@as(u8, 2), second.len);
    try testing.expectEqual(state.LogOpTag.base, second.items[0].kind);
    try testing.expectEqual(@as(u128, 2), second.items[0].slice);
    try testing.expectEqual(@as(u64, 2), second.items[0].position);
    try testing.expectEqual(state.LogOpTag.create, second.items[1].kind);
    try testing.expectEqual(@as(u128, 3), second.items[1].slice);
    try testing.expectEqual(@as(u64, 3), second.items[1].position);

    fixture.logic.commitMutation(second.slice(), 0);

    const base = fixture.logic.logs[0].base.?;
    try testing.expectEqual(@as(u128, 2), base.slice);
    try testing.expectEqual(@as(u128, 1), base.frontier[0]);
    try testing.expectEqual(@as(u128, 3), fixture.set.applied[0]);
    try testing.expectEqual(@as(usize, 2), fixture.set.sessions.count());
}

test "a cluster base applies without waiting for a quorum" {
    var fixture: ClusterFixture = undefined;
    try fixture.initWithBase(1);
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    try testing.expectEqual(@as(u8, 2), seq.len);
    try testing.expectEqual(state.LogOpTag.base, seq.items[0].kind);
    try testing.expectEqual(state.LogOpTag.create, seq.items[1].kind);
    fixture.logic.commitMutation(seq.slice(), 2);

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(@as(u128, 1), log.base_seq);
    try testing.expect(log.base == null);

    _ = try fixture.logic.onBatchEnd(0);

    try testing.expect(log.base != null);
    try testing.expectEqual(@as(u128, 1), log.base.?.slice);
    try testing.expectEqual(@as(u128, 0), log.base.?.frontier[0]);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(u64, 1), log.applied_head);
}

test "the horizon is monotone" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];

    var high = [_]u128{9};
    try fixture.ctrl.installBase(log, 10, &high);
    try testing.expectEqual(@as(u128, 9), fixture.logic.horizon());

    var low = [_]u128{1};
    try fixture.ctrl.installBase(log, 5, &low);
    try testing.expectEqual(@as(u128, 9), fixture.logic.horizon());

    var higher = [_]u128{11};
    try fixture.ctrl.installBase(log, 20, &higher);
    try testing.expectEqual(@as(u128, 11), fixture.logic.horizon());
}

test "a base that would need the reserve is deferred" {
    var fixture: ClusterFixture = undefined;
    try fixture.initWithBase(2);
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];
    var slice: u128 = 1;
    while (slice <= 13) : (slice += 1) {
        try fixture.place(0, .nop, slice, .none);
    }

    const tail_before = log.status.tail;
    const free_before = fixture.consensus.free_len;
    try testing.expectEqual(@as(u64, 14), tail_before);

    try testing.expectError(error.Backpressured, fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    }));
    try testing.expectEqual(tail_before, log.status.tail);
    try testing.expectEqual(free_before, fixture.consensus.free_len);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
}

test "an explicit terminal verdict rejects the position" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(seq.slice(), 2);

    fixture.logic.onDecision(0, 1, .{
        .state_id = seq.items[0].slice,
        .decision = .rejected_you_are_late,
    });
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).rejected_by_explicit_vote);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_delivery_loss);

    fixture.logic.onDecision(0, 2, .{
        .state_id = seq.items[0].slice,
        .decision = .confirmed,
    });
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).rejected_by_explicit_vote);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
}

test "a non-terminal update keeps the task alive" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(seq.slice(), 2);

    fixture.logic.onDecision(0, 1, .{
        .state_id = seq.items[0].slice,
        .decision = .rejected_update_yourself,
    });
    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_explicit_vote);

    fixture.logic.onDecision(0, 1, .{
        .state_id = seq.items[0].slice,
        .decision = .confirmed,
    });
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(1).status);
}

test "a placement below the quorum is counted as delivery loss" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(seq.slice(), 0);

    const counters = fixture.logic.counters(0);
    try testing.expectEqual(@as(u64, 0), counters.positions_awaiting_quorum);
    try testing.expectEqual(@as(u64, 1), counters.rejected_by_delivery_loss);
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(1).status);

    _ = try fixture.logic.onBatchEnd(0);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
}

test "an envelope applies its bits in slice order" {
    var fixture: ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var slices: [4]u128 = undefined;
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, .{
            .create = .{ .compensator = "marker", .payload = "x" },
        });
        fixture.logic.commitMutation(seq.slice(), 2);
        slices[i] = seq.items[0].slice;
    }
    const nop = try fixture.logic.onMutation(0, .nop);
    fixture.logic.commitMutation(nop.slice(), 0);
    slices[3] = nop.items[0].slice;

    var bits = [_]u8{0b0000_1101};
    fixture.logic.onEnvelope(0, .{
        .start_state_idx = slices[0],
        .no_of_decisions = 4,
        .decisions = &bits,
    });
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(2).status);
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(3).status);
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(4).status);

    _ = try fixture.logic.onBatchEnd(0);
    try testing.expectEqual(@as(usize, 2), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(u64, 4), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_explicit_vote);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_delivery_loss);
}
