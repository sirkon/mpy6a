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
const logging = @import("logging.zig");
const replay_queue = @import("replay_queue.zig");
const resources = @import("resources.zig");
const snapshot = @import("snapshot.zig");
const state = @import("state.zig");
const wal = @import("wal.zig");

/// Refusals the consensus persistence path can surface. Transient refusals
/// (`WalFull`, slot/ring backpressure) leave the WAL and state untouched and
/// are retried later; every other refusal is fatal and stops serving.
pub const PersistError = wal.WalError;

pub fn isTransientWalError(err: anyerror) bool {
    return err == error.WalFull or err == error.NoFreeSlots or err == error.RingFull;
}

/// Why a catch-up installation was refused. Transient refusals
/// (`WalFull`, `NoFreeSlots`, `RingFull`, `Backpressure`) leave the log and
/// ring untouched so the requester can retry the chunk; protocol/validation
/// refusals terminate the request without mutating state.
pub const CatchUpInstallError = PersistError || ApplyError || error{
    InvalidStatus,
    InvalidBody,
    ConflictingStatus,
    ConflictingRecord,
    Backpressured,
    Gap,
};

/// What one catch-up installation did. `duplicate` and `stale` are no-ops;
/// `updated` installed a terminal status on an already-present undecided
/// position; `installed` placed a new authoritative record.
pub const CatchUpInstallOutcome = enum { installed, duplicate, updated, stale };

pub const CatchUpInstallResult = struct {
    outcome: CatchUpInstallOutcome,
    position: u64 = 0,
};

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
/// author writes carries the absolute due time it computed from them and whether
/// a delivery attempt had started.
pub const Repeat = struct { session_id: u128, retry_time: u64, attempted: bool };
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
        .nop => .nop,
        .base => .base,
    };
}

/// One WAL record a cold start replays: the full state index and the body
/// exactly as `encodeLogBody` wrote it. A tagged consensus WAL entry also
/// carries its canonical log position and an explicit terminal status, which
/// recovery prefers over every derived verdict.
pub const RecoveryRecord = struct {
    slice: u128,
    body: []const u8,
    position: ?u64 = null,
    status: ?state.OpStatus = null,
};

/// One log's replay tail, ordered by canonical position when positions are
/// present. Tails are read by the caller, which owns the bodies until `recover`
/// copies them into ring buffers.
pub const RecoveryTail = struct {
    host: u8,
    records: []const RecoveryRecord,
    has_positions: bool = false,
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

/// Explicit-status precedence for one recovered record: explicit terminal
/// status, then deterministic Nop/Base, then dev, then the envelope decision
/// bits, then the unresolved-tail rejection fallback. The horizon watermark
/// still forces anything above it to rejected.
fn recoveryStatus(
    record: RecoveryRecord,
    tag: state.LogOpTag,
    dev: bool,
    decisions: []const Decision,
    low: u128,
) state.OpStatus {
    var status: state.OpStatus = .none;
    if (record.status) |explicit| {
        switch (explicit) {
            .committed => status = .committed,
            .rejected => status = .rejected,
            .none => {},
        }
    }
    if (status == .none) {
        if (tag == .nop or tag == .base) {
            status = .committed;
        } else if (dev) {
            status = .committed;
        } else if (findDecision(decisions, record.slice)) |known| {
            status = known;
        } else {
            status = .rejected;
        }
    }
    if (record.slice > low) status = .rejected;
    return status;
}

fn tagOfRecord(body: []const u8) binary.Error!state.LogOpTag {
    if (body.len == 0) return error.CorruptInput;
    return std.enums.fromInt(state.LogOpTag, body[0]) orelse error.CorruptInput;
}

/// Locates an exact slice in the live range or still physically retained in
/// the ring behind the covered/applied cursor. Catch-up idempotency/conflict
/// checks must still see a recently applied position before the ring
/// overwrites it.
fn retainedLogPosition(log: *const state.Log, slice: u128) ?u64 {
    if (log.positionOfSlice(slice)) |pos| return pos;
    const low = state.sliceOf(slice);
    if (log.ring.retainedAt(low)) |entry| {
        if (entry.slice == slice) return low;
    }
    const capacity = log.ring.slots.len;
    const first: u64 = if (log.status.tail > capacity) log.status.tail - capacity else 1;
    var pos = first;
    while (pos < log.status.tail) : (pos += 1) {
        const entry = log.ring.retainedAt(pos) orelse continue;
        if (entry.slice == slice) return pos;
    }
    return null;
}

pub const RecordPlacementKind = enum { duplicate, place, stale, gap };

/// Where one record belongs on a log, or why it does not belong there.
/// Shared by the live `onRecordFrame` path and catch-up installation so both
/// use the exact same slice/position and self-authored continuation rules.
pub const RecordPlacement = struct {
    kind: RecordPlacementKind,
    position: u64,
    new_epoch: bool = false,
    /// The log was empty and behind the record's canonical position (for
    /// example after a snapshot restore); the caller seeds the ring there.
    seed: bool = false,
};

/// Resolves the canonical log position of `slice` on `log`.
///
/// `prev_state_id` is the live frame's declared dependency when known. A
/// catch-up stream record carries no dependency, so its continuation is
/// inferred from the previous retained slice: either a new epoch whose first
/// slice counts from one, or the next slice of the same epoch.
pub fn locateRecordPlacement(
    log: *const state.Log,
    slice: u128,
    prev_state_id: ?u128,
) RecordPlacement {
    if (log.positionOfSlice(slice)) |pos| {
        return .{ .kind = .duplicate, .position = pos };
    }

    const tail = log.status.tail;
    const canonical = state.sliceOf(slice);
    var pos = canonical;
    var new_epoch = false;

    if (pos != tail and tail > 1) {
        if (log.ring.retainedAt(tail - 1)) |previous| {
            if (slice != previous.slice) {
                var same_dependency = false;
                var new_epoch_record = false;
                if (prev_state_id) |prev| {
                    same_dependency = previous.slice == prev;
                    new_epoch_record = state.epochOf(slice) > state.epochOf(previous.slice) and
                        state.sliceOf(prev) == 0;
                } else {
                    const next_in_epoch = std.math.add(u128, previous.slice, 1) catch 0;
                    const new_epoch_continuation = state.epochOf(slice) > state.epochOf(previous.slice) and
                        canonical == 1;
                    const sequential_continuation = state.epochOf(slice) == state.epochOf(previous.slice) and
                        slice == next_in_epoch;
                    new_epoch_record = new_epoch_continuation or sequential_continuation;
                }
                if ((same_dependency or new_epoch_record) and slice != previous.slice) {
                    pos = tail;
                    new_epoch = new_epoch_record and !same_dependency;
                }
            }
        }
    }

    if (pos < tail) return .{ .kind = .stale, .position = pos };
    if (pos != tail) {
        const empty = log.status.len() == 0 and log.ring.len() == 0;
        if (empty and canonical == pos and pos >= 1) {
            return .{ .kind = .place, .position = pos, .seed = true };
        }
        return .{ .kind = .gap, .position = pos };
    }
    return .{ .kind = .place, .position = tail, .new_epoch = new_epoch };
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

/// The fixed number of sessions one `capture` or `capture_compensate` record
/// moves (`n = min(source_length, 64)`). This is an internal constant, not a
/// configuration key.
pub const capture_batch_max: u32 = 64;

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
    try w.putScalar(@as(u8, @intFromBool(v.attempted)));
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
    if (r.rest().len != 25) return error.CorruptInput;
    const session_id = try r.getU128();
    const retry_time = try r.getScalar(u64);
    const attempted = try r.getScalar(u8);
    if (attempted > 1) return error.CorruptInput;
    return .{
        .session_id = session_id,
        .retry_time = retry_time,
        .attempted = attempted == 1,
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
} || LogBodyError || replay_queue.Error || std.mem.Allocator.Error;

pub const ApplyError = resources.Controller.IndexError || binary.Error || LogBodyError || error{Overflow};

/// The verdict an operation gets before it is planned. `ok` lets the caller
/// call `onMutation`; a verdict is terminal, costs no slice and writes
/// nothing, because the operation never reaches the log.
pub const Admission = union(enum) {
    ok,
    verdict: cluster_transport.DecisionKind,
};

pub const AdmissionError = error{Backpressured};

/// The connection-pool answer the wheel ticker plans from.
pub const WheelConn = union(enum) {
    suitable,
    free_addr: u8,
    unavailable,
};

/// The replay queue head the wheel ticker works on, with the one clock read
/// the pass captured.
pub const DueHead = struct {
    compensator_id: u16,
    session_id: u128,
    now_ns: u64,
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

/// The branch a restarted host selected for its own `self_isolate`. `undecided`
/// means the branch decision has not been made yet; the selected value is
/// matched by the `branch` field of the `self_isolate` structured log event.
pub const RestartBranch = enum {
    undecided,
    immediate_finalization,
    await_capture_finish,
};

/// How a planned own `self_isolate` record failed. Explicit rejections (or a
/// record applied without opening a chain) select the wait-for-capture branch;
/// the other values are transient and retry the same proposal with bounded
/// pacing without changing the branch.
pub const RestartIsolateReject = enum {
    none,
    explicit,
    no_quorum,
    backpressured,
    link_loss,
    timeout,
};

/// Per-index runtime probe state for the restarted own host. Runtime-only:
/// never persisted in a snapshot or sent on the wire, and reset by
/// `beginRestart`.
pub const RestartProbe = struct {
    /// The own `isolate` record this thread planned through `onMutation`,
    /// while it is in flight or until superseded by the applied own chain.
    planned_isolate_host: ?u8 = null,
    planned_isolate_position: ?u64 = null,
    planned_isolate_slice: ?u128 = null,
    /// Whether the planned own isolate was handed to the commit path.
    planned_isolate_committed: bool = false,

    /// Deterministic wheel-pass pacing and bounded retry backoff metadata for
    /// the own isolate outcome reconciliation. Pacing counts passes, never
    /// wall-clock reads, so tests and production use the same rule.
    attempt_pass: u64 = 0,
    retry_last_pass: u64 = 0,
    retry_backoff_ticks: u32 = 0,
    backpressured: bool = false,
    last_retry_tick: u64 = 0,
    isolate_reject: RestartIsolateReject = .none,
    /// Deduplication key for restart retry/recovery operational events.
    op_log_dedup_key: u64 = 0,

    /// Branch selection state, made once. `branch_logged` records whether the
    /// once-only branch selection event was emitted.
    branch: RestartBranch = .undecided,
    branch_logged: bool = false,

    /// Set once finalization reached `.operational`, so finalization paths
    /// overlapping on a recovered or duplicate finish stay idempotent.
    finalized: bool = false,

    pub fn reset(self: *RestartProbe) void {
        self.* = .{};
    }
};

/// The elected role a survivor holds for one `(lost_host, epoch)` target.
pub const SurvivorRole = enum { observer, initiator, capturer, adopter };

/// A small host bitset covering a group of up to 256 hosts (the widest
/// horizon vector the log format allows).
pub const HostSet = struct {
    bits: [4]u64 = @splat(0),

    pub fn set(self: *HostSet, host: u8) void {
        const slot: usize = host / 64;
        self.bits[slot] |= @as(u64, 1) << @intCast(host % 64);
    }

    pub fn isSet(self: *const HostSet, host: u8) bool {
        const slot: usize = host / 64;
        return (self.bits[slot] & (@as(u64, 1) << @intCast(host % 64))) != 0;
    }

    pub fn count(self: *const HostSet) u16 {
        var total: u16 = 0;
        for (self.bits) |word| total += @intCast(@popCount(word));
        return total;
    }
};

/// The reachability and silence view one index thread derives from its own
/// link table for a survivor election pass. The own host is always considered
/// reachable and non-silent by the driver, whether or not it is set here.
pub const SurvivorView = struct {
    reachable: HostSet = .{},
    silent: HostSet = .{},
};

/// One survivor's runtime pending-target state for `(lost_host, epoch)`,
/// owned by its own index thread. Runtime-only: never on the wire and never
/// persisted in a snapshot.
pub const PendingTarget = struct {
    lost_host: u8,
    epoch: u32,
    /// The proposed `Isolate.lost_host_state_id` once locally ready.
    cutoff: ?u128 = null,
    /// Elected initiator/capturer role under the survivor election rules.
    role: SurvivorRole = .observer,
    /// The lowest-numbered non-silent reachable host elected for this target.
    elected_host: ?u8 = null,
    /// The isolate record this thread planned for the target, while it is
    /// in flight or has not been superseded by an applied chain.
    isolate_position: ?u64 = null,
    isolate_slice: ?u128 = null,
    /// The last record planned for this target, if any.
    planned_host: ?u8 = null,
    planned_position: ?u64 = null,
    planned_slice: ?u128 = null,
    planned_kind: ?ChainCommand.Kind = null,
    /// Bounded retry pacing and operational-log deduplication metadata.
    /// `last_retry_tick` keeps the caller's timestamp for diagnostics;
    /// `retry_last_pass` is the deterministic wheel-pass counter used by the
    /// backoff policy so tests and production pace identically.
    last_retry_tick: u64 = 0,
    retry_last_pass: u64 = 0,
    retry_backoff_ticks: u32 = 0,
    /// Set while a planned isolate is refused for ring backpressure; the next
    /// attempt waits for the bounded backoff unless log capacity returns.
    backpressured: bool = false,
    /// A competing isolation already won this target's epoch.
    abandoned: bool = false,
    /// Pass on which a rejected isolate was observed, so re-proposal happens
    /// on a later retry pass after link/silence state is re-read.
    rejected_pass: u64 = 0,
    /// Whether an isolation proposal for this target was rejected and the
    /// target is awaiting either a re-proposal or competing-winner abandonment.
    proposal_rejected: bool = false,
    log_dedup_key: u64 = 0,
    /// Deduplication key for retry/abandonment/terminal-failure/recovery
    /// operational events on this target.
    op_log_dedup_key: u64 = 0,
    /// The chain's current applied point when known locally.
    applied_host: ?u8 = null,
    applied_slice: ?u128 = null,
};

/// The runtime state of one capture chain being driven for `(lost_host,
/// epoch)`. Runtime-only; `chain.finished` lives on the persisted `ChainState`.
pub const ChainDrive = struct {
    lost_host: u8,
    epoch: u32,
    /// The one planned command for this chain; a second plan is refused until
    /// its applied point is visible.
    planned_host: ?u8 = null,
    planned_position: ?u64 = null,
    planned_slice: ?u128 = null,
    planned_kind: ?ChainCommand.Kind = null,
    /// Whether this drive was enqueued by survivor restart recovery from an
    /// applied but unfinished persisted chain. Runtime-only.
    recovered: bool = false,
    /// Whether the recovered chain's first resumed command has been logged.
    recovery_command_logged: bool = false,
    /// Bounded retry pacing and operational-log deduplication metadata.
    last_retry_tick: u64 = 0,
    retry_last_pass: u64 = 0,
    retry_backoff_ticks: u32 = 0,
    backpressured: bool = false,
    op_log_dedup_key: u64 = 0,
};

/// Per-index survivor-side isolation runtime state. Runtime-only.
pub const IsolationRuntime = struct {
    targets: std.ArrayList(PendingTarget) = .empty,
    chains: std.ArrayList(ChainDrive) = .empty,
    round_robin: usize = 0,
    /// Deterministic wheel-pass counters for retry pacing. Each scheduling
    /// call is one pass; backoff waits are counted in passes, never in wall
    /// clock reads, so retry pacing is testable without a clock hook.
    survivor_pass: u64 = 0,
    chain_pass: u64 = 0,
};

/// Upper bound on the retry backoff exponent for survivor scheduling. The
/// waits are 1, 2, 4, 8, and 16 wheel passes; the counter saturates there.
pub const retry_backoff_cap: u32 = 5;
/// One pass of backoff: the first failure retries on the next pass.
pub const retry_max_wait_passes: u64 = 1 << (retry_backoff_cap - 1);

/// Number of wheel passes to wait for a given bounded retry counter.
pub fn retryWaitPasses(backoff: u32) u64 {
    if (backoff == 0) return 1;
    const exponent: u6 = @intCast(@min(backoff - 1, retry_backoff_cap - 1));
    return @as(u64, 1) << exponent;
}

/// Saturating retry-backoff bump used by pending targets and chain drives.
pub fn nextRetryBackoff(backoff: u32) u32 {
    if (backoff >= retry_backoff_cap) return retry_backoff_cap;
    return backoff + 1;
}

/// Whether a retry attempt is due on `pass`. A zero `last_pass` is the first
/// attempt and is always due.
pub fn retryPassDue(pass: u64, last_pass: u64, backoff: u32) bool {
    if (last_pass == 0) return true;
    if (pass <= last_pass) return false;
    return pass - last_pass >= retryWaitPasses(backoff);
}

/// Stable isolation lifecycle event names (designs/isolation-full.md).
pub const LifecycleEvent = enum {
    isolation_start,
    isolation_capture_step,
    isolation_capture_finish,
    isolation_finish,
};

/// Whether a lifecycle record describes the author's commit or a replica's
/// apply/rejection.
pub const LifecyclePhase = enum { commit, apply };

/// The outcome carried by a lifecycle record.
pub const LifecycleOutcome = enum { applied, rejected, err };

/// The capture-step kind carried by `isolation_capture_step` and
/// `isolation_capture_finish`.
pub const LifecycleKind = enum { capture, capture_compensate, capture_finish };

/// Operational event categories outside the stable acceptance contract.
pub const OperationalKind = enum { election, failover, retry, abandonment, terminal_failure, recovery };

/// The shared isolation lifecycle emitter used by both the authoring and the
/// apply/rejection paths. One instance is built per index thread from
/// `index.run`'s logging context; it allocates nothing and owns no memory.
/// Events are runtime-only. `cutoff` and `point_slice` are 128-bit state ids
/// rendered as decimal strings so the JSON sink preserves every bit.
pub const LifecycleEmitter = struct {
    logger: *resources.LoggerStuff,
    ring_idx: u16,
    index_idx: u16,

    /// Common fields every lifecycle record carries.
    pub const Common = struct {
        lost_host_id: u8,
        epoch: u32,
    };

    pub const Point = struct {
        point_host: u8,
        point_slice: u128,
    };

    pub fn init(
        logger: *resources.LoggerStuff,
        ring_idx: u16,
        index_idx: u16,
    ) LifecycleEmitter {
        return .{
            .logger = logger,
            .ring_idx = ring_idx,
            .index_idx = index_idx,
        };
    }

    fn u128Text(buf: *[39]u8, value: u128) []const u8 {
        return std.fmt.bufPrint(buf, "{d}", .{value}) catch unreachable;
    }

    pub fn isolationStart(
        self: LifecycleEmitter,
        common: Common,
        cutoff: u128,
        point: Point,
        phase: LifecyclePhase,
        outcome: LifecycleOutcome,
    ) void {
        var cutoff_buf: [39]u8 = undefined;
        var slice_buf: [39]u8 = undefined;
        const fields = [_]logging.Field{
            .{ .name = "event", .value = .{ .string = "isolation_start" } },
            .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } },
            .{ .name = "index_idx", .value = .{ .uint = self.index_idx } },
            .{ .name = "lost_host_id", .value = .{ .uint = common.lost_host_id } },
            .{ .name = "epoch", .value = .{ .uint = common.epoch } },
            .{ .name = "cutoff", .value = .{ .string = u128Text(&cutoff_buf, cutoff) } },
            .{ .name = "point_host", .value = .{ .uint = point.point_host } },
            .{ .name = "point_slice", .value = .{ .string = u128Text(&slice_buf, point.point_slice) } },
            .{ .name = "phase", .value = .{ .string = @tagName(phase) } },
            .{ .name = "outcome", .value = .{ .string = @tagName(outcome) } },
        };
        logging.writeStructured(&self.logger.logger, "isolation_start", &fields);
    }

    pub fn isolationCaptureStep(
        self: LifecycleEmitter,
        common: Common,
        point: Point,
        kind: LifecycleKind,
        n: u32,
        phase: LifecyclePhase,
        outcome: LifecycleOutcome,
    ) void {
        var slice_buf: [39]u8 = undefined;
        const fields = [_]logging.Field{
            .{ .name = "event", .value = .{ .string = "isolation_capture_step" } },
            .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } },
            .{ .name = "index_idx", .value = .{ .uint = self.index_idx } },
            .{ .name = "lost_host_id", .value = .{ .uint = common.lost_host_id } },
            .{ .name = "epoch", .value = .{ .uint = common.epoch } },
            .{ .name = "point_host", .value = .{ .uint = point.point_host } },
            .{ .name = "point_slice", .value = .{ .string = u128Text(&slice_buf, point.point_slice) } },
            .{ .name = "kind", .value = .{ .string = @tagName(kind) } },
            .{ .name = "n", .value = .{ .uint = n } },
            .{ .name = "phase", .value = .{ .string = @tagName(phase) } },
            .{ .name = "outcome", .value = .{ .string = @tagName(outcome) } },
        };
        logging.writeStructured(&self.logger.logger, "isolation_capture_step", &fields);
    }

    pub fn isolationCaptureFinish(
        self: LifecycleEmitter,
        common: Common,
        point: Point,
        phase: LifecyclePhase,
        outcome: LifecycleOutcome,
    ) void {
        var slice_buf: [39]u8 = undefined;
        const fields = [_]logging.Field{
            .{ .name = "event", .value = .{ .string = "isolation_capture_finish" } },
            .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } },
            .{ .name = "index_idx", .value = .{ .uint = self.index_idx } },
            .{ .name = "lost_host_id", .value = .{ .uint = common.lost_host_id } },
            .{ .name = "epoch", .value = .{ .uint = common.epoch } },
            .{ .name = "point_host", .value = .{ .uint = point.point_host } },
            .{ .name = "point_slice", .value = .{ .string = u128Text(&slice_buf, point.point_slice) } },
            .{ .name = "kind", .value = .{ .string = "capture_finish" } },
            .{ .name = "n", .value = .{ .uint = 0 } },
            .{ .name = "phase", .value = .{ .string = @tagName(phase) } },
            .{ .name = "outcome", .value = .{ .string = @tagName(outcome) } },
        };
        logging.writeStructured(&self.logger.logger, "isolation_capture_finish", &fields);
    }

    pub fn isolationFinish(
        self: LifecycleEmitter,
        common: Common,
        phase: LifecyclePhase,
        outcome: LifecycleOutcome,
    ) void {
        const fields = [_]logging.Field{
            .{ .name = "event", .value = .{ .string = "isolation_finish" } },
            .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } },
            .{ .name = "index_idx", .value = .{ .uint = self.index_idx } },
            .{ .name = "lost_host_id", .value = .{ .uint = common.lost_host_id } },
            .{ .name = "epoch", .value = .{ .uint = common.epoch } },
            .{ .name = "phase", .value = .{ .string = @tagName(phase) } },
            .{ .name = "outcome", .value = .{ .string = @tagName(outcome) } },
        };
        logging.writeStructured(&self.logger.logger, "isolation_finish", &fields);
    }

    /// Emits an operational isolation event (election, failover, retry,
    /// abandonment, terminal failure). These names are outside the stable
    /// acceptance contract; `dedup_key` lets retry loops suppress repeated
    /// identical lines before calling this method.
    pub fn operational(
        self: LifecycleEmitter,
        common: Common,
        kind: OperationalKind,
        detail: []const u8,
        dedup_key: u64,
    ) void {
        const fields = [_]logging.Field{
            .{ .name = "event", .value = .{ .string = "isolation_operational" } },
            .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } },
            .{ .name = "index_idx", .value = .{ .uint = self.index_idx } },
            .{ .name = "lost_host_id", .value = .{ .uint = common.lost_host_id } },
            .{ .name = "epoch", .value = .{ .uint = common.epoch } },
            .{ .name = "op", .value = .{ .string = @tagName(kind) } },
            .{ .name = "detail", .value = .{ .string = detail } },
            .{ .name = "dedup_key", .value = .{ .uint = dedup_key } },
        };
        logging.writeStructured(&self.logger.logger, "isolation_operational", &fields);
    }

    /// Emits the one-per-index `startup_recovery` structured record after
    /// snapshot/WAL recovery and `beginRestart`. Diagnostic only: client
    /// readiness is gated on the restart phase, not on this event.
    pub fn startupRecovery(
        self: LifecycleEmitter,
        host_id: u8,
        state_id: u128,
        epoch: u32,
        durable_prior_state: bool,
        phase: RestartPhase,
    ) void {
        var state_buf: [39]u8 = undefined;
        const fields = [_]logging.Field{
            .{ .name = "event", .value = .{ .string = "startup_recovery" } },
            .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } },
            .{ .name = "index_idx", .value = .{ .uint = self.index_idx } },
            .{ .name = "host_id", .value = .{ .uint = host_id } },
            .{ .name = "state", .value = .{ .string = u128Text(&state_buf, state_id) } },
            .{ .name = "epoch", .value = .{ .uint = epoch } },
            .{ .name = "durable_prior_state", .value = .{ .boolean = durable_prior_state } },
            .{ .name = "restart_phase", .value = .{ .string = @tagName(phase) } },
        };
        logging.writeStructured(&self.logger.logger, "startup_recovery", &fields);
    }

    /// Emits the once-only self-isolate branch selection record. The message
    /// is `restart_self_isolate`, the event is `self_isolate`, and `branch` is
    /// `immediate_finalization` or `await_capture_finish`.
    pub fn selfIsolateBranch(
        self: LifecycleEmitter,
        lost_host_id: u8,
        epoch: u32,
        cutoff: u128,
        point: Point,
        branch: RestartBranch,
    ) void {
        var cutoff_buf: [39]u8 = undefined;
        var slice_buf: [39]u8 = undefined;
        const fields = [_]logging.Field{
            .{ .name = "event", .value = .{ .string = "self_isolate" } },
            .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } },
            .{ .name = "index_idx", .value = .{ .uint = self.index_idx } },
            .{ .name = "lost_host_id", .value = .{ .uint = lost_host_id } },
            .{ .name = "epoch", .value = .{ .uint = epoch } },
            .{ .name = "cutoff", .value = .{ .string = u128Text(&cutoff_buf, cutoff) } },
            .{ .name = "point_host", .value = .{ .uint = point.point_host } },
            .{ .name = "point_slice", .value = .{ .string = u128Text(&slice_buf, point.point_slice) } },
            .{ .name = "branch", .value = .{ .string = @tagName(branch) } },
        };
        logging.writeStructured(&self.logger.logger, "restart_self_isolate", &fields);
    }

    /// Emits the requester catch-up start record. `peer_host_id` is omitted
    /// until a source is selected.
    pub fn catchUpStarted(
        self: LifecycleEmitter,
        log_host_id: u8,
        peer_host_id: ?u8,
        from_state_id: u128,
        to_state_id: u128,
    ) void {
        var from_buf: [39]u8 = undefined;
        var to_buf: [39]u8 = undefined;
        var fields_buf: [10]logging.Field = undefined;
        var n: usize = 0;
        fields_buf[n] = .{ .name = "event", .value = .{ .string = "catch_up_started" } };
        n += 1;
        fields_buf[n] = .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } };
        n += 1;
        fields_buf[n] = .{ .name = "index_idx", .value = .{ .uint = self.index_idx } };
        n += 1;
        fields_buf[n] = .{ .name = "log_host_id", .value = .{ .uint = log_host_id } };
        n += 1;
        if (peer_host_id) |peer| {
            fields_buf[n] = .{ .name = "peer_host_id", .value = .{ .uint = peer } };
            n += 1;
        }
        fields_buf[n] = .{ .name = "from_state_id", .value = .{ .string = u128Text(&from_buf, from_state_id) } };
        n += 1;
        fields_buf[n] = .{ .name = "to_state_id", .value = .{ .string = u128Text(&to_buf, to_state_id) } };
        n += 1;
        fields_buf[n] = .{ .name = "records", .value = .{ .uint = 0 } };
        n += 1;
        fields_buf[n] = .{ .name = "bytes", .value = .{ .uint = 0 } };
        n += 1;
        logging.writeStructured(&self.logger.logger, "catch_up_started", fields_buf[0..n]);
    }

    /// Emits one progress record per committed catch-up chunk.
    pub fn catchUpProgress(
        self: LifecycleEmitter,
        log_host_id: u8,
        peer_host_id: u8,
        records: u64,
        bytes: u64,
        from_state_id: u128,
        to_state_id: u128,
    ) void {
        var from_buf: [39]u8 = undefined;
        var to_buf: [39]u8 = undefined;
        const fields = [_]logging.Field{
            .{ .name = "event", .value = .{ .string = "catch_up_progress" } },
            .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } },
            .{ .name = "index_idx", .value = .{ .uint = self.index_idx } },
            .{ .name = "log_host_id", .value = .{ .uint = log_host_id } },
            .{ .name = "peer_host_id", .value = .{ .uint = peer_host_id } },
            .{ .name = "records", .value = .{ .uint = records } },
            .{ .name = "bytes", .value = .{ .uint = bytes } },
            .{ .name = "from_state_id", .value = .{ .string = u128Text(&from_buf, from_state_id) } },
            .{ .name = "to_state_id", .value = .{ .string = u128Text(&to_buf, to_state_id) } },
        };
        logging.writeStructured(&self.logger.logger, "catch_up_progress", &fields);
    }

    /// Emits the terminal catch-up completion record. `outcome` is
    /// `caught_up` or `already_caught_up`.
    pub fn catchUpCompleted(
        self: LifecycleEmitter,
        log_host_id: u8,
        outcome: []const u8,
        records: u64,
        bytes: u64,
        from_state_id: u128,
        to_state_id: u128,
    ) void {
        var from_buf: [39]u8 = undefined;
        var to_buf: [39]u8 = undefined;
        const fields = [_]logging.Field{
            .{ .name = "event", .value = .{ .string = "catch_up_completed" } },
            .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } },
            .{ .name = "index_idx", .value = .{ .uint = self.index_idx } },
            .{ .name = "log_host_id", .value = .{ .uint = log_host_id } },
            .{ .name = "outcome", .value = .{ .string = outcome } },
            .{ .name = "records", .value = .{ .uint = records } },
            .{ .name = "bytes", .value = .{ .uint = bytes } },
            .{ .name = "from_state_id", .value = .{ .string = u128Text(&from_buf, from_state_id) } },
            .{ .name = "to_state_id", .value = .{ .string = u128Text(&to_buf, to_state_id) } },
        };
        logging.writeStructured(&self.logger.logger, "catch_up_completed", &fields);
    }

    /// Emits the deduplicated catch-up failure record. The requester dedups
    /// repeats per `(log_host, source, outcome, cursor)` before calling it.
    pub fn catchUpFailed(
        self: LifecycleEmitter,
        log_host_id: u8,
        peer_host_id: ?u8,
        outcome: []const u8,
        reason: []const u8,
    ) void {
        var fields_buf: [9]logging.Field = undefined;
        var n: usize = 0;
        fields_buf[n] = .{ .name = "event", .value = .{ .string = "catch_up_failed" } };
        n += 1;
        fields_buf[n] = .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } };
        n += 1;
        fields_buf[n] = .{ .name = "index_idx", .value = .{ .uint = self.index_idx } };
        n += 1;
        fields_buf[n] = .{ .name = "log_host_id", .value = .{ .uint = log_host_id } };
        n += 1;
        if (peer_host_id) |peer| {
            fields_buf[n] = .{ .name = "peer_host_id", .value = .{ .uint = peer } };
            n += 1;
        }
        fields_buf[n] = .{ .name = "outcome", .value = .{ .string = outcome } };
        n += 1;
        fields_buf[n] = .{ .name = "reason", .value = .{ .string = reason } };
        n += 1;
        logging.writeStructured(&self.logger.logger, "catch_up_failed", fields_buf[0..n]);
    }

    /// Emits the completion follow-up when self-isolate finalization reaches
    /// `.operational`.
    pub fn selfIsolateCompleted(
        self: LifecycleEmitter,
        lost_host_id: u8,
        epoch: u32,
    ) void {
        const fields = [_]logging.Field{
            .{ .name = "event", .value = .{ .string = "self_isolate" } },
            .{ .name = "ring_idx", .value = .{ .uint = self.ring_idx } },
            .{ .name = "index_idx", .value = .{ .uint = self.index_idx } },
            .{ .name = "lost_host_id", .value = .{ .uint = lost_host_id } },
            .{ .name = "epoch", .value = .{ .uint = epoch } },
            .{ .name = "outcome", .value = .{ .string = "applied" } },
            .{ .name = "restart_phase", .value = .{ .string = "operational" } },
        };
        logging.writeStructured(&self.logger.logger, "restart_self_isolate", &fields);
    }
};

/// Runtime bridge to the index frame's ring and snapshot adoption state, so
/// consensus WAL appends can follow the composite window and pump their
/// flushes without the driver owning either. Never persisted.
pub const WalContext = struct {
    snapshots: *snapshot.State,
    ring: *resources.RingStuff,
    log: *logging.Logger,
    ring_idx: u16,
};

/// The index logic of one index thread: its `F` logs and their data sets.
pub const IndexLogic = struct {
    ctrl: *resources.Controller,
    consensus: *resources.Controller.Consensus,
    states: []*state.IndexState,
    index_idx: u16,
    logs: []state.Log,
    /// Runtime persistence refusal state. `wal_fatal` is sticky until restart;
    /// `wal_backpressured` records the last transient refusal. Neither is ever
    /// persisted or sent on the wire.
    wal_fatal: ?wal.WalError = null,
    wal_backpressured: bool = false,
    wal_ctx: ?WalContext = null,
    restart: Restart = .{},
    /// Per-index runtime probe state for the restarted own host. Runtime-only.
    restart_probe: RestartProbe = .{},
    /// Host whose log replica awaits the post-`capture_finish` epoch reset
    /// until the finish decision carrier is written. Runtime-only; never
    /// persisted and never sent on the wire.
    pending_epoch_reset: ?u8 = null,
    /// Runtime-only per-log reset generation, bumped by `resetLogForEpoch`.
    /// The index layer compares it to discard stale catch-up sessions and
    /// reassembly buffers after an epoch boundary; never persisted.
    log_reset_gen: [256]u32 = @splat(0),
    /// Survivor-side isolation runtime state for this index thread.
    /// Runtime-only: nothing here is serialized or sent on the wire.
    isolation: IsolationRuntime = .{},
    /// Shared lifecycle emitter context from `index.run`. Runtime-only.
    lifecycle: ?LifecycleEmitter = null,
    /// Author-commit records already emitted by `commitMutation`, keyed by
    /// the author's log host and slice, so applying the same record on the
    /// author's own log does not emit a second event.
    lifecycle_committed: [max_lifecycle_committed]LifecycleMark = undefined,
    lifecycle_committed_len: usize = 0,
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
    /// Startup recovery gate: while true, recovered chains are not driven
    /// until `resumeRecoveredChains` runs after snapshot/WAL recovery and link
    /// readiness. Runtime-only; false for a normally running driver and for
    /// live chain scheduling.
    recovery_pending: bool = false,

    /// One apply cannot free more sessions than a record carries, and a batch
    /// applies at most the log window, so this bound is a guard against a leak.
    pub const max_compensated: usize = 16;
    /// Bounded mark list for lifecycle records whose author commit was already
    /// emitted. Lifecycle records are rare; the bound keeps the driver
    /// allocation-free.
    pub const max_lifecycle_committed: usize = 64;

    pub const LifecycleMark = struct {
        host: u8,
        slice: u128,
    };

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

    /// Wires the index frame's ring/snapshot context. Production `index.run`
    /// and frames with a live ring set it; unit fixtures without a ring keep
    /// `null` and write through the controller's pair writer directly.
    pub fn attachWalContext(
        self: *IndexLogic,
        snapshots: *snapshot.State,
        ring: *resources.RingStuff,
        log: *logging.Logger,
        ring_idx: u16,
    ) void {
        self.wal_ctx = .{
            .snapshots = snapshots,
            .ring = ring,
            .log = log,
            .ring_idx = ring_idx,
        };
    }

    pub fn walFatal(self: *const IndexLogic) ?wal.WalError {
        return self.wal_fatal;
    }

    pub fn walBackpressured(self: *const IndexLogic) bool {
        return self.wal_backpressured;
    }

    pub fn clearWalBackpressure(self: *IndexLogic) void {
        self.wal_backpressured = false;
    }

    /// Converts an in-memory op status to the tagged WAL status byte.
    fn consensusStatusOf(status: state.OpStatus) wal.ConsensusStatus {
        return switch (status) {
            .none => .none,
            .committed => .committed,
            .rejected => .rejected,
        };
    }

    fn fateStatus(confirmed: u256, hopes: u16, q: u16) state.OpStatus {
        const quorum_u32: u32 = q;
        const votes: u32 = 1 + @as(u32, @popCount(confirmed));
        if (votes >= quorum_u32) return .committed;
        if (votes + hopes < quorum_u32) return .rejected;
        return .none;
    }

    fn predictedStatus(before: state.OpStatus, fate: state.OpStatus) state.OpStatus {
        return if (before != .none) before else fate;
    }

    fn notePersistError(self: *IndexLogic, err: PersistError) void {
        if (isTransientWalError(err)) {
            self.wal_backpressured = true;
        } else {
            self.wal_fatal = err;
        }
    }

    fn snapshotHost(self: *IndexLogic, ctx: WalContext) snapshot.Host {
        return .{
            .ctrl = self.ctrl,
            .ring = ctx.ring,
            .log = ctx.log,
            .ring_idx = ctx.ring_idx,
            .index_idx = self.index_idx,
            .data_sets = &.{},
            .logs = &.{},
        };
    }

    fn activeWindow(self: *IndexLogic, host: u8) ?*snapshot.CompositeWriter {
        const ctx = self.wal_ctx orelse return null;
        const window = if (ctx.snapshots.window) |*w| w else return null;
        if (window.new.host_idx != host or window.new.index_idx != self.index_idx) return null;
        return window;
    }

    /// The single shared persistence point for tagged consensus WAL entries:
    /// live authoring, mirror acceptance, terminal verdicts, and (in Phase 5)
    /// catch-up installation all append through here.
    ///
    /// A pair with no live writer is a cold/fixture pair with no durable WAL
    /// attached yet and is left unpersisted. Transient refusals return the
    /// error with no state change; fatal refusals are recorded in `wal_fatal`
    /// and propagate so the thread stops serving.
    pub fn persistEntry(self: *IndexLogic, host: u8, entry: wal.ConsensusEntry) PersistError!void {
        if (self.wal_fatal) |err| return err;
        if (host >= self.logs.len) {
            self.wal_fatal = error.InvalidStateIdx;
            return error.InvalidStateIdx;
        }
        if (entry.kind == .verdict and entry.status == .none) {
            self.wal_fatal = error.InvalidStateIdx;
            return error.InvalidStateIdx;
        }

        if (self.activeWindow(host)) |window| {
            const ctx = self.wal_ctx.?;
            const encoded = wal.encodeConsensusEntry(self.ctrl.allocator, entry) catch {
                self.wal_fatal = error.OutOfMemory;
                return error.OutOfMemory;
            };
            defer self.ctrl.allocator.free(encoded);
            window.write(self.snapshotHost(ctx), entry.slice, encoded) catch |err| {
                self.notePersistError(err);
                return err;
            };
            self.wal_backpressured = false;
            return;
        }

        const writer = self.ctrl.walWriterFor(host, self.index_idx) catch |err| switch (err) {
            error.WalOpen => return,
        };
        _ = wal.appendConsensusEntry(self.ctrl.allocator, writer, entry, .normal) catch |err| {
            self.notePersistError(err);
            return err;
        };
        self.wal_backpressured = false;
        if (self.wal_ctx) |ctx| {
            snapshot.pumpWalFlush(self.snapshotHost(ctx), writer);
        }
    }

    /// Shared persist-record helper: appends one canonical `encodeLogBody`
    /// body with its current status to `host`'s pair WAL.
    pub fn persistRecord(
        self: *IndexLogic,
        host: u8,
        slice: u128,
        position: u64,
        status: wal.ConsensusStatus,
        body: []const u8,
    ) PersistError!void {
        return self.persistEntry(host, .{
            .kind = .record,
            .slice = slice,
            .position = position,
            .status = status,
            .body = body,
        });
    }

    /// The single catch-up installation entry point used by the requester.
    ///
    /// Only authoritative terminal positions (`committed` or `rejected`) are
    /// installed. The record is validated as a canonical `encodeLogBody`
    /// body, persisted as a terminal `record` WAL entry before any placement
    /// or apply, and placed at its canonical position (or the next tail
    /// position for a self-authored new-epoch continuation). It never calls
    /// `notePlaced`, creates delivery hopes, votes, or emits `OP_DECISION`:
    /// the carried terminal status is written directly into the status slot.
    /// The normal `applyBatch` path then applies it, including the rejected
    /// mutating branch, foreign-log apply and restart wait reconciliation.
    pub fn installCatchUpRecord(
        self: *IndexLogic,
        host: u8,
        slice: u128,
        terminal_status: u8,
        body: []const u8,
    ) CatchUpInstallError!CatchUpInstallResult {
        if (host >= self.logs.len) return error.InvalidBody;
        if (self.wal_fatal) |err| return err;
        // Phase 4 tail gate: while this pair's received-snapshot adoption is
        // pending or committed-but-not-switched, no tail record may be
        // persisted or installed. The refusal is transient so the requester
        // keeps its buffered bytes and retries after step 5 opens the gate.
        if (self.ctrl.snapshotAdoptionActiveFor(host, self.index_idx)) return error.Backpressured;

        const status: state.OpStatus = switch (terminal_status) {
            1 => .committed,
            2 => .rejected,
            else => return error.InvalidStatus,
        };
        const wal_status: wal.ConsensusStatus = switch (status) {
            .committed => .committed,
            .rejected => .rejected,
            .none => return error.InvalidStatus,
        };

        if (body.len == 0 or body.len > cluster_transport.FRAME_CAP) return error.InvalidBody;
        if (self.logs.len > 256) return error.InvalidBody;
        var frontier: [256]u128 = undefined;
        var reader = binary.Reader.init(body);
        const decoded = decodeLogBody(&reader, frontier[0..self.logs.len]) catch return error.InvalidBody;
        var canonical_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        var canonical_writer = binary.Writer.init(&canonical_buf);
        const envelope: ?Envelope = if (decoded.envelope) |e| .{
            .start_state_idx = e.start_state_idx,
            .no_of_decisions = e.no_of_decisions,
            .decisions = e.decisions,
        } else null;
        encodeLogBody(&canonical_writer, decoded.op, envelope) catch return error.InvalidBody;
        if (canonical_writer.pos != body.len or
            !std.mem.eql(u8, canonical_buf[0..canonical_writer.pos], body))
        {
            return error.InvalidBody;
        }
        const kind = tagOf(decoded.op);
        const log = &self.logs[host];

        // Exact slice/position already present: verify body/status and skip
        // duplicates or install the authoritative terminal on an undecided
        // position. A conflicting terminal fails before any mutation.
        if (retainedLogPosition(log, slice)) |pos| {
            const current = log.status.retainedAt(pos) orelse return error.ConflictingStatus;
            if (current.status != .none and current.status != status) return error.ConflictingStatus;
            if (log.ring.retainedAt(pos)) |existing| {
                if (existing.kind != kind) return error.ConflictingRecord;
                if (existing.body.len != 0 and !std.mem.eql(u8, existing.body, body)) {
                    return error.ConflictingRecord;
                }
            }
            if (current.status == status) {
                try self.applyBatch(host);
                return .{ .outcome = .duplicate, .position = pos };
            }
            if (pos < log.status.head) return error.ConflictingStatus;
            const slot = log.statusAt(pos);
            try self.persistVerdictOnce(host, pos, slot, status);
            slot.decide(status);
            if (slot.status != status) return error.ConflictingStatus;
            log.noteDecided(pos);
            try self.applyBatch(host);
            return .{ .outcome = .updated, .position = pos };
        }

        // A covered/applied horizon already accounts for this slice.
        if (self.states[host].applied.len > host) {
            if (slice <= self.states[host].applied[host]) {
                return .{ .outcome = .stale };
            }
        }

        const placement = locateRecordPlacement(log, slice, null);
        switch (placement.kind) {
            .duplicate => unreachable,
            .stale => return .{ .outcome = .stale, .position = placement.position },
            .gap => return error.Gap,
            .place => {},
        }
        if (!log.canAccept()) return error.Backpressured;

        const buffer = self.ctrl.allocOpBuffer(self.consensus) catch |err| return err;
        if (body.len > buffer.len) {
            self.ctrl.freeOpBuffer(self.consensus, buffer);
            return error.InvalidBody;
        }
        @memcpy(buffer[0..body.len], body);
        var owns_buffer = true;
        errdefer if (owns_buffer) self.ctrl.freeOpBuffer(self.consensus, buffer);

        // Durable before placement/apply. Existing records were handled
        // above and are never rewritten.
        try self.persistRecord(host, slice, placement.position, wal_status, buffer[0..body.len]);

        if (placement.seed) log.beginEpochAt(placement.position);
        const pushed = log.pushSlot(0);
        std.debug.assert(pushed.pos == placement.position);
        log.entry(pushed.pos).* = .{
            .slice = slice,
            .body = buffer[0..body.len],
            .kind = kind,
        };
        owns_buffer = false;
        pushed.slot.decide(status);
        pushed.slot.verdict_written = true;
        log.noteDecided(pushed.pos);

        try self.applyBatch(host);
        return .{ .outcome = .installed, .position = pushed.pos };
    }

    /// Appends one verdict entry unless the runtime-only per-slot marker says
    /// this position's terminal transition is already durable.
    fn persistVerdictOnce(
        self: *IndexLogic,
        host: u8,
        pos: u64,
        slot: *state.StatusSlot,
        status: state.OpStatus,
    ) PersistError!void {
        if (slot.verdict_written or status == .none) return;
        const log = &self.logs[host];
        const slice = if (log.ring.retainedAt(pos)) |entry| entry.slice else 0;
        try self.persistEntry(host, .{
            .kind = .verdict,
            .slice = slice,
            .position = pos,
            .status = consensusStatusOf(status),
            .body = &.{},
        });
        slot.verdict_written = true;
    }

    /// The status a mirrored record is written with: deterministic `Nop`/`Base`
    /// and dev immediate commits are terminal; ordinary records start `none`.
    pub fn mirroredRecordStatus(self: *const IndexLogic, op: LogOp) wal.ConsensusStatus {
        if (self.isDev()) return .committed;
        return switch (op) {
            .nop, .base => .committed,
            else => .none,
        };
    }

    /// Releases the operation buffers of plans that were refused before commit.
    pub fn freePlans(self: *IndexLogic, plans: []const Plan) void {
        for (plans) |plan| {
            if (plan.body.len != 0) self.ctrl.freeOpBuffer(self.consensus, plan.body);
        }
    }

    /// Clears a carrier whose record did not commit, so a later batch can
    /// rebuild the same envelope instead of leaving it permanently pending.
    pub fn cancelCarrier(self: *IndexLogic, position: u64) void {
        if (self.carrier.position == position) self.carrier = .{};
    }

    fn isDev(self: *const IndexLogic) bool {
        return self.ctrl.cfg.cluster == null;
    }

    /// Author-side records carry `phase = "commit"`; a replica or observer
    /// applying and rejecting the same record carries `phase = "apply"`.
    fn lifecyclePhase(self: *const IndexLogic, author: u8) LifecyclePhase {
        return if (author == self.ownHost()) .commit else .apply;
    }

    fn markLifecycleCommitted(self: *IndexLogic, host: u8, slice: u128) void {
        if (self.lifecycle_committed_len == self.lifecycle_committed.len) return;
        self.lifecycle_committed[self.lifecycle_committed_len] = .{ .host = host, .slice = slice };
        self.lifecycle_committed_len += 1;
    }

    fn takeLifecycleCommitted(self: *IndexLogic, host: u8, slice: u128) bool {
        var i: usize = 0;
        while (i < self.lifecycle_committed_len) : (i += 1) {
            const mark = self.lifecycle_committed[i];
            if (mark.host != host or mark.slice != slice) continue;
            self.lifecycle_committed_len -= 1;
            self.lifecycle_committed[i] = self.lifecycle_committed[self.lifecycle_committed_len];
            return true;
        }
        return false;
    }

    fn chainLifecycleEpoch(self: *const IndexLogic, cmd: ChainCommand) u32 {
        if (cmd.lost_host < self.states.len) {
            const st = self.states[cmd.lost_host];
            if (st.terminal != 0) return state.epochOf(st.terminal);
        }
        return state.epochOf(cmd.host_state_id);
    }

    fn emitIsolateLifecycle(
        self: *IndexLogic,
        host: u8,
        slice: u128,
        record: Isolate,
        phase: LifecyclePhase,
        outcome: LifecycleOutcome,
    ) void {
        const emitter = self.lifecycle orelse return;
        emitter.isolationStart(
            .{
                .lost_host_id = record.host_id,
                .epoch = state.epochOf(record.lost_host_state_id),
            },
            record.lost_host_state_id,
            .{ .point_host = host, .point_slice = slice },
            phase,
            outcome,
        );
    }

    fn emitChainLifecycle(
        self: *IndexLogic,
        cmd: ChainCommand,
        phase: LifecyclePhase,
        outcome: LifecycleOutcome,
    ) void {
        const emitter = self.lifecycle orelse return;
        const common: LifecycleEmitter.Common = .{
            .lost_host_id = cmd.lost_host,
            .epoch = self.chainLifecycleEpoch(cmd),
        };
        const point: LifecycleEmitter.Point = .{
            .point_host = cmd.host_id,
            .point_slice = cmd.host_state_id,
        };
        switch (cmd.kind) {
            .capture => emitter.isolationCaptureStep(common, point, .capture, cmd.n, phase, outcome),
            .capture_compensate => emitter.isolationCaptureStep(common, point, .capture_compensate, cmd.n, phase, outcome),
            .capture_finish => emitter.isolationCaptureFinish(common, point, phase, outcome),
        }
    }

    fn emitIsolationFinish(
        self: *IndexLogic,
        author: u8,
        cmd: ChainCommand,
        phase: LifecyclePhase,
        outcome: LifecycleOutcome,
    ) void {
        _ = author;
        const emitter = self.lifecycle orelse return;
        emitter.isolationFinish(
            .{
                .lost_host_id = cmd.lost_host,
                .epoch = self.chainLifecycleEpoch(cmd),
            },
            phase,
            outcome,
        );
    }

    /// Decodes a planned record body and emits its author-commit lifecycle
    /// event. Bodies that are not lifecycle records produce no event.
    fn emitPlannedLifecycle(
        self: *IndexLogic,
        host: u8,
        slice: u128,
        body: []const u8,
    ) bool {
        var r = binary.Reader.init(body);
        const decoded = decodeLogBody(&r, &.{}) catch return false;
        const phase: LifecyclePhase = .commit;
        switch (decoded.op) {
            .isolate => |record| {
                self.emitIsolateLifecycle(host, slice, record, phase, .applied);
                return true;
            },
            .capture, .capture_compensate, .capture_finish => {
                const cmd = chainCommandOf(decoded.op) orelse return false;
                self.emitChainLifecycle(cmd, phase, .applied);
                return true;
            },
            else => return false,
        }
    }

    /// Emits the `err` outcome for a lifecycle operation whose planning failed
    /// before a body existed. The operation already carries the stable fields.
    fn emitOpLifecycleError(self: *IndexLogic, host: u8, op: LogOp) void {
        switch (op) {
            .isolate => |record| {
                const point_slice = std.math.add(u128, self.previousSlice(host), 1) catch 0;
                self.emitIsolateLifecycle(host, point_slice, record, .commit, .err);
            },
            .capture, .capture_compensate, .capture_finish => {
                const cmd = chainCommandOf(op) orelse return;
                self.emitChainLifecycle(cmd, .commit, .err);
            },
            else => {},
        }
    }

    /// Emits the `err` outcome for a lifecycle plan that could not be
    /// transported. Decodes the plan body to keep the stable fields intact.
    pub fn noteLifecyclePlanError(self: *IndexLogic, plan: Plan) void {
        var r = binary.Reader.init(plan.body);
        const decoded = decodeLogBody(&r, &.{}) catch return;
        switch (decoded.op) {
            .isolate => |record| self.emitIsolateLifecycle(plan.host, plan.slice, record, .commit, .err),
            .capture, .capture_compensate, .capture_finish => {
                const cmd = chainCommandOf(decoded.op) orelse return;
                self.emitChainLifecycle(cmd, .commit, .err);
            },
            else => {},
        }
    }

    fn quorum(self: *const IndexLogic) u16 {
        return @intCast(self.logs.len / 2 + 1);
    }

    /// Closes the chain-drive gate at the start of startup recovery. The
    /// index thread calls this before snapshot/WAL recovery so recovered chains
    /// are not driven until `resumeRecoveredChains` runs after link readiness.
    pub fn beginRecovery(self: *IndexLogic) void {
        self.recovery_pending = true;
    }

    /// Whether startup recovery has completed and chains may be driven again.
    pub fn recoveryDone(self: *const IndexLogic) bool {
        return !self.recovery_pending;
    }

    /// Releases the runtime-only survivor state. Logs, chains and data sets
    /// belong to the controller; only the per-thread pending lists live here.
    pub fn deinitIsolation(self: *IndexLogic) void {
        self.isolation.targets.deinit(self.ctrl.allocator);
        self.isolation.chains.deinit(self.ctrl.allocator);
        self.isolation = .{};
    }

    fn hostReachable(self: *const IndexLogic, view: SurvivorView, host: u8) bool {
        if (host >= self.logs.len) return false;
        if (host == self.ownHost()) return true;
        return view.reachable.isSet(host) and !view.silent.isSet(host);
    }

    fn reachableCount(self: *const IndexLogic, view: SurvivorView) u16 {
        var total: u16 = 0;
        var host: usize = 0;
        while (host < self.logs.len) : (host += 1) {
            const h: u8 = @intCast(host);
            if (self.hostReachable(view, h)) total += 1;
        }
        return total;
    }

    /// The lowest-numbered non-silent reachable host; null when nobody is
    /// reachable. Self is always reachable, so a single-host group still
    /// elects itself.
    fn electedInitiator(self: *const IndexLogic, view: SurvivorView) ?u8 {
        var host: usize = 0;
        while (host < self.logs.len) : (host += 1) {
            const h: u8 = @intCast(host);
            if (self.hostReachable(view, h)) return h;
        }
        return null;
    }

    fn hasIsolation(self: *const IndexLogic, lost_host: u8, epoch: u32) bool {
        for (self.logs) |*log| {
            var it = log.registry.iterator();
            while (it.next()) |bucket| {
                if (bucket.key.host == lost_host and bucket.key.epoch == epoch) return true;
            }
        }
        return false;
    }

    /// Whether the local replica of `lost_host`'s log is caught up enough to
    /// propose a cutoff from `states[lost_host].state`:
    /// - every position this replica has seen is either applied or rejected,
    ///   so a decided but unapplied non-rejected record blocks readiness;
    /// - no record was observed beyond the local tail and left a hole. A hole
    ///   keeps the target pending until catch-up brings the applied frontier
    ///   to the observed high water mark.
    pub fn replicaReadyForIsolation(self: *const IndexLogic, lost_host: u8) bool {
        if (lost_host >= self.logs.len) return false;
        const log = &self.logs[lost_host];
        var pos = log.applied_head + 1;
        while (pos <= log.known_high) : (pos += 1) {
            if (pos >= log.status.tail) return false;
            const slot = log.status.retainedAt(pos) orelse return false;
            if (slot.status != .rejected) return false;
        }
        return true;
    }

    /// The cutoff proposed from the lost host's applied data-set state, or
    /// null while the local replica is not ready. `Isolate.lost_host_state_id`
    /// is never taken from a stale frontier or from the current applied slice
    /// while a seen position or gap is outstanding.
    pub fn proposedIsolation(self: *const IndexLogic, lost_host: u8) ?Isolate {
        if (lost_host >= self.states.len) return null;
        if (!self.replicaReadyForIsolation(lost_host)) return null;
        return .{ .host_id = lost_host, .lost_host_state_id = self.states[lost_host].state };
    }

    fn findTargetForHost(self: *IndexLogic, lost_host: u8) ?*PendingTarget {
        for (self.isolation.targets.items) |*target| {
            if (target.lost_host == lost_host) return target;
        }
        return null;
    }

    fn findTarget(self: *IndexLogic, lost_host: u8, epoch: u32) ?*PendingTarget {
        for (self.isolation.targets.items) |*target| {
            if (target.lost_host == lost_host and target.epoch == epoch) return target;
        }
        return null;
    }

    fn transitionDedupKey(
        lost_host: u8,
        epoch: u32,
        old_elected: ?u8,
        new_elected: ?u8,
        role: SurvivorRole,
    ) u64 {
        const old_bits: u64 = if (old_elected) |h| @as(u64, h) + 1 else 0;
        const new_bits: u64 = if (new_elected) |h| @as(u64, h) + 1 else 0;
        var key: u64 = @as(u64, lost_host);
        key = key *% 0x9e37_79b9_7f4a_7c15;
        key ^= @as(u64, epoch) *% 0xbf58_476d_1ce4_e5b9;
        key ^= old_bits *% 0x94d0_49bb_1331_11eb;
        key ^= new_bits *% 0x2545_f491_4f6c_dd1d;
        key ^= @as(u64, @backingInt(role)) *% 0x9e37_79b9_7f4a_7c15;
        return if (key == 0) 1 else key;
    }

    const OpKeyKind = enum(u32) {
        retry_pending,
        retry_undecided_isolate,
        retry_backpressured_isolate,
        retry_rejected_isolate,
        retry_undecided_chain,
        retry_backpressured_chain,
        retry_stale_chain,
        retry_rejected_chain,
        restart_retry_no_quorum,
        restart_retry_backpressured,
        restart_retry_link_loss,
        restart_retry_timeout,
        restart_retry_explicit,
        restart_recovery,
        abandonment_competing,
        terminal_failure_isolate,
        terminal_failure_chain,
        recovery_isolate,
        recovery_chain,
        recovery_reconnect,
        recovery_start,
        recovery_chosen,
        recovery_command,
    };

    fn operationalDedupKey(lost_host: u8, epoch: u32, tag: OpKeyKind) u64 {
        var key: u64 = @as(u64, lost_host) *% 0x9e37_79b9_7f4a_7c15;
        key ^= @as(u64, epoch) *% 0xbf58_476d_1ce4_e5b9;
        key ^= @as(u64, @backingInt(tag)) *% 0x94d0_49bb_1331_11eb;
        key ^= 0x517c_c1b7_2722_0a95;
        return if (key == 0) 1 else key;
    }

    fn emitOperational(
        self: *IndexLogic,
        lost_host: u8,
        epoch: u32,
        kind: OperationalKind,
        detail: []const u8,
        dedup_key: u64,
    ) void {
        const emitter = self.lifecycle orelse return;
        emitter.operational(
            .{ .lost_host_id = lost_host, .epoch = epoch },
            kind,
            detail,
            dedup_key,
        );
    }

    fn emitOperationalOnce(
        self: *IndexLogic,
        key_ptr: *u64,
        lost_host: u8,
        epoch: u32,
        kind: OperationalKind,
        detail: []const u8,
        dedup_key: u64,
    ) bool {
        if (key_ptr.* == dedup_key) return false;
        key_ptr.* = dedup_key;
        self.emitOperational(lost_host, epoch, kind, detail, dedup_key);
        return true;
    }

    /// Records one paced retry attempt for a pending target. The pass counter
    /// and bounded backoff are deterministic; the operational line is emitted
    /// once per distinct retry episode key so repeated ticks cannot flood it.
    fn recordTargetRetry(
        self: *IndexLogic,
        target: *PendingTarget,
        now_ns: u64,
        pass: u64,
        tag: OpKeyKind,
        detail: []const u8,
        force: bool,
    ) bool {
        if (!force and !retryPassDue(pass, target.retry_last_pass, target.retry_backoff_ticks)) {
            return false;
        }
        target.last_retry_tick = now_ns;
        target.retry_last_pass = pass;
        target.retry_backoff_ticks = nextRetryBackoff(target.retry_backoff_ticks);
        const key = operationalDedupKey(target.lost_host, target.epoch, tag);
        _ = self.emitOperationalOnce(
            &target.op_log_dedup_key,
            target.lost_host,
            target.epoch,
            .retry,
            detail,
            key,
        );
        return true;
    }

    fn resetTargetRetry(target: *PendingTarget) void {
        target.retry_last_pass = 0;
        target.retry_backoff_ticks = 0;
        target.backpressured = false;
        target.op_log_dedup_key = 0;
    }

    fn noteTargetRecovery(self: *IndexLogic, target: *PendingTarget, detail: []const u8, tag: OpKeyKind) void {
        target.retry_last_pass = 0;
        target.retry_backoff_ticks = 0;
        target.backpressured = false;
        target.rejected_pass = 0;
        const key = operationalDedupKey(target.lost_host, target.epoch, tag);
        _ = self.emitOperationalOnce(
            &target.op_log_dedup_key,
            target.lost_host,
            target.epoch,
            .recovery,
            detail,
            key,
        );
    }

    fn emitTargetTerminalFailure(
        self: *IndexLogic,
        target: *PendingTarget,
        err: anyerror,
        prefix: []const u8,
    ) void {
        var buf: [160]u8 = undefined;
        const detail = std.fmt.bufPrint(&buf, "{s}: {s}", .{ prefix, @errorName(err) }) catch prefix;
        const key = operationalDedupKey(target.lost_host, target.epoch, .terminal_failure_isolate);
        _ = self.emitOperationalOnce(
            &target.op_log_dedup_key,
            target.lost_host,
            target.epoch,
            .terminal_failure,
            detail,
            key,
        );
    }

    fn recordChainRetry(
        self: *IndexLogic,
        drive: *ChainDrive,
        now_ns: u64,
        pass: u64,
        tag: OpKeyKind,
        detail: []const u8,
        force: bool,
    ) bool {
        if (!force and !retryPassDue(pass, drive.retry_last_pass, drive.retry_backoff_ticks)) {
            return false;
        }
        drive.last_retry_tick = now_ns;
        drive.retry_last_pass = pass;
        drive.retry_backoff_ticks = nextRetryBackoff(drive.retry_backoff_ticks);
        const key = operationalDedupKey(drive.lost_host, drive.epoch, tag);
        _ = self.emitOperationalOnce(
            &drive.op_log_dedup_key,
            drive.lost_host,
            drive.epoch,
            .retry,
            detail,
            key,
        );
        return true;
    }

    fn resetChainRetry(drive: *ChainDrive) void {
        drive.retry_last_pass = 0;
        drive.retry_backoff_ticks = 0;
        drive.backpressured = false;
        drive.op_log_dedup_key = 0;
    }

    fn noteChainRecovery(self: *IndexLogic, drive: *ChainDrive, detail: []const u8) void {
        drive.retry_last_pass = 0;
        drive.retry_backoff_ticks = 0;
        drive.backpressured = false;
        const key = operationalDedupKey(drive.lost_host, drive.epoch, .recovery_chain);
        _ = self.emitOperationalOnce(
            &drive.op_log_dedup_key,
            drive.lost_host,
            drive.epoch,
            .recovery,
            detail,
            key,
        );
    }

    fn emitChainTerminalFailure(self: *IndexLogic, drive: *ChainDrive, err: anyerror) void {
        var buf: [160]u8 = undefined;
        const detail = std.fmt.bufPrint(&buf, "chain planning failed: {s}", .{@errorName(err)}) catch "chain planning failed";
        const key = operationalDedupKey(drive.lost_host, drive.epoch, .terminal_failure_chain);
        _ = self.emitOperationalOnce(
            &drive.op_log_dedup_key,
            drive.lost_host,
            drive.epoch,
            .terminal_failure,
            detail,
            key,
        );
    }

    const TargetElection = struct {
        elected_host: ?u8 = null,
        role: SurvivorRole = .observer,
    };

    /// The same election rule used by live targets and restart recovery: the
    /// lowest-numbered non-silent reachable host is the sole elected
    /// initiator/capturer while quorum holds. A chain that is already applied
    /// makes the elected host its capturer (if it moved the chain) or adopter.
    fn computeTargetElection(
        self: *IndexLogic,
        lost: u8,
        epoch: u32,
        quorum_ok: bool,
        elected: ?u8,
        applied: bool,
    ) TargetElection {
        const own = self.ownHost();
        var result: TargetElection = .{};
        if (!quorum_ok) return result;
        const e = elected orelse return result;
        if (e == lost) return result;
        result.elected_host = e;
        if (e != own) return result;
        if (applied) {
            if (self.chainOf(lost, epoch)) |chain| {
                if (chain.finished) {
                    result.role = .observer;
                } else if (chain.last_host == own) {
                    result.role = .capturer;
                } else {
                    result.role = .adopter;
                }
            } else {
                result.role = .capturer;
            }
        } else {
            result.role = .initiator;
        }
        return result;
    }

    /// Reconciles an in-flight isolate proposal against the local status ring
    /// and the applied registries. Returns true when the proposal was resolved
    /// (rejected, abandoned, applied, or stale) and false while it remains
    /// undecided. A rejected proposal is only re-proposed on a later pass after
    /// link/silence state is re-read by the caller.
    fn reconcilePendingProposal(
        self: *IndexLogic,
        target: *PendingTarget,
        own: u8,
        now_ns: u64,
        pass: u64,
    ) bool {
        const pos = target.isolate_position orelse return true;
        const log = &self.logs[own];
        const lost = target.lost_host;
        const epoch = target.epoch;

        var reason: enum { none, in_flight, rejected, applied } = .none;
        if (pos >= log.status.tail) {
            reason = .in_flight;
        } else if (pos >= log.status.head) {
            const status = log.statusAt(pos).status;
            switch (status) {
                .none => reason = .in_flight,
                .rejected => reason = .rejected,
                .committed => {
                    if (log.applied_head < pos) {
                        reason = .in_flight;
                    } else {
                        reason = if (self.logs[own].chains.getPtr(
                            state.ChainKey{ .lost_host = lost, .epoch = epoch },
                        ) != null) .applied else .rejected;
                    }
                },
            }
        } else {
            if (log.applied_head <= pos) {
                reason = .in_flight;
            } else {
                reason = if (self.logs[own].chains.getPtr(
                    state.ChainKey{ .lost_host = lost, .epoch = epoch },
                ) != null) .applied else .rejected;
            }
        }

        switch (reason) {
            .none => return false,
            .in_flight => {
                // Another author's isolation may have won while our record is
                // still undecided; abandon the proposal for this epoch.
                const competing = self.hasIsolation(lost, epoch) and
                    self.logs[own].chains.getPtr(state.ChainKey{ .lost_host = lost, .epoch = epoch }) == null;
                if (competing) {
                    target.abandoned = true;
                    target.proposal_rejected = true;
                    target.isolate_position = null;
                    target.isolate_slice = null;
                    target.cutoff = null;
                    target.rejected_pass = pass;
                    const key = operationalDedupKey(lost, epoch, .abandonment_competing);
                    _ = self.emitOperationalOnce(
                        &target.op_log_dedup_key,
                        lost,
                        epoch,
                        .abandonment,
                        "competing isolation won the epoch; proposal abandoned",
                        key,
                    );
                    return true;
                }
                _ = self.recordTargetRetry(
                    target,
                    now_ns,
                    pass,
                    .retry_undecided_isolate,
                    "in-flight isolate undecided; retry paced",
                    false,
                );
                return false;
            },
            .applied => {
                target.isolate_position = null;
                target.isolate_slice = null;
                target.rejected_pass = 0;
                target.proposal_rejected = false;
                resetTargetRetry(target);
                return true;
            },
            .rejected => {
                target.isolate_position = null;
                target.isolate_slice = null;
                target.cutoff = null;
                target.rejected_pass = pass;
                target.proposal_rejected = true;
                const competing = self.hasIsolation(lost, epoch) or self.chainOf(lost, epoch) != null;
                if (competing) {
                    target.abandoned = true;
                    const key = operationalDedupKey(lost, epoch, .abandonment_competing);
                    _ = self.emitOperationalOnce(
                        &target.op_log_dedup_key,
                        lost,
                        epoch,
                        .abandonment,
                        "competing isolation already won the epoch; proposal abandoned",
                        key,
                    );
                } else {
                    target.abandoned = false;
                    _ = self.recordTargetRetry(
                        target,
                        now_ns,
                        pass,
                        .retry_rejected_isolate,
                        "isolate rejected; re-checking silence before re-proposal",
                        true,
                    );
                }
                return true;
            },
        }
    }

    /// One survivor scheduling pass driven by the index wheel's silence sweep.
    /// The caller has already marked silent links and built the reachability
    /// view from this thread's link table.
    ///
    /// Pending targets are refreshed for `(lost_host, epoch)`, election and
    /// failover transitions are logged as operational events, and at most one
    /// `isolate` record is planned for the lowest silent host whose target is
    /// owned by this thread, has quorum, is the elected initiator, and whose
    /// local replica is ready. The caller commits the returned plan.
    pub fn onSurvivorTick(
        self: *IndexLogic,
        view: SurvivorView,
        now_ns: u64,
    ) PlanError!?PlanSeq {
        const own = self.ownHost();
        if (self.logs.len == 0 or self.states.len == 0) return null;
        if (own >= self.logs.len or own >= self.states.len) return null;
        // Survivor scheduling is background work: no new survivor target or
        // isolate is planned while the own restart is non-operational.
        if (self.restartBackgroundSuppressed()) return null;
        if (self.recovery_pending) return null;

        self.isolation.survivor_pass +%= 1;
        if (self.isolation.survivor_pass == 0) self.isolation.survivor_pass = 1;
        const pass = self.isolation.survivor_pass;

        // 1. Drop targets whose host reconnected before a proposal or whose
        // epoch was superseded without an applied isolation. Once an
        // isolation applied, the target stays so the chain survives reconnect.
        var i: usize = 0;
        while (i < self.isolation.targets.items.len) {
            const target = &self.isolation.targets.items[i];
            const lost = target.lost_host;
            if (lost >= self.states.len or lost == own) {
                _ = self.isolation.targets.swapRemove(i);
                continue;
            }
            const reachable = self.hostReachable(view, lost);
            const applied = self.hasIsolation(lost, target.epoch) or self.chainOf(lost, target.epoch) != null;
            if (reachable and !applied) {
                const key = operationalDedupKey(lost, target.epoch, .recovery_reconnect);
                _ = self.emitOperationalOnce(
                    &target.op_log_dedup_key,
                    lost,
                    target.epoch,
                    .recovery,
                    "silent peer reconnected; pending target cancelled",
                    key,
                );
                _ = self.isolation.targets.swapRemove(i);
                continue;
            }
            const current_epoch = state.epochOf(self.states[lost].state);
            if (target.epoch != current_epoch and !applied) {
                _ = self.isolation.targets.swapRemove(i);
                continue;
            }
            i += 1;
        }

        // 2. Enumerate silent hosts in ascending host_id order and keep one
        // pending target per observed silent target.
        var host: usize = 0;
        while (host < self.logs.len) : (host += 1) {
            const h: u8 = @intCast(host);
            if (!view.silent.isSet(h) or h == own) continue;
            if (self.findTargetForHost(h) != null) continue;
            const epoch = state.epochOf(self.states[h].state);
            if (self.hasIsolation(h, epoch)) continue;
            if (self.states[h].terminal != 0) {
                const terminal_epoch = state.epochOf(self.states[h].terminal);
                if (epoch == terminal_epoch + 1 and self.chainOf(h, terminal_epoch) != null) continue;
            }
            try self.isolation.targets.append(self.ctrl.allocator, .{
                .lost_host = h,
                .epoch = epoch,
            });
        }

        // 3. Election: quorum of reachable hosts first, then the lowest-numbered
        // non-silent reachable host as sole initiator. Only this thread's own
        // target role uses the election to decide whether it may author.
        // In-flight isolate proposals are reconciled first: rejected or stale
        // points are dropped, competing winners abandon the proposal, and
        // undecided records pace their retries on the wheel passes.
        const quorum_ok = self.reachableCount(view) >= self.quorum();
        const elected: ?u8 = if (quorum_ok) self.electedInitiator(view) else null;

        for (self.isolation.targets.items) |*target| {
            const lost = target.lost_host;
            if (lost >= self.logs.len) continue;

            if (target.isolate_position != null) {
                _ = self.reconcilePendingProposal(target, own, now_ns, pass);
            }

            const applied = self.hasIsolation(lost, target.epoch) or self.chainOf(lost, target.epoch) != null;
            if (target.proposal_rejected and !target.abandoned and applied and
                self.logs[own].chains.getPtr(
                    state.ChainKey{ .lost_host = lost, .epoch = target.epoch },
                ) == null)
            {
                // A rejected proposal whose epoch was won by another author is
                // abandoned even if the competing record landed after the
                // rejection was first observed.
                target.abandoned = true;
                target.isolate_position = null;
                target.isolate_slice = null;
                target.cutoff = null;
                const key = operationalDedupKey(lost, target.epoch, .abandonment_competing);
                _ = self.emitOperationalOnce(
                    &target.op_log_dedup_key,
                    lost,
                    target.epoch,
                    .abandonment,
                    "competing isolation already won the epoch; proposal abandoned",
                    key,
                );
            }
            const old_elected = target.elected_host;
            const old_role = target.role;

            const election = self.computeTargetElection(
                lost,
                target.epoch,
                quorum_ok,
                elected,
                applied,
            );
            const new_elected = election.elected_host;
            const new_role = election.role;

            if (self.chainOf(lost, target.epoch)) |chain| {
                target.applied_host = chain.last_host;
                target.applied_slice = chain.last_state;
            }

            target.elected_host = new_elected;
            target.role = new_role;

            if (old_elected != new_elected or old_role != new_role) {
                if (new_elected != null) {
                    var kind: OperationalKind = .election;
                    if (old_elected) |old| {
                        if (old != new_elected.? and !self.hostReachable(view, old)) {
                            kind = .failover;
                        }
                    }
                    const key = transitionDedupKey(lost, target.epoch, old_elected, new_elected, new_role);
                    if (key != target.log_dedup_key) {
                        target.log_dedup_key = key;
                        if (self.lifecycle) |emitter| {
                            const detail: []const u8 = switch (kind) {
                                .failover => "elected next survivor to adopt the chain",
                                else => switch (new_role) {
                                    .observer => "elected survivor observer",
                                    .initiator => "elected isolation initiator",
                                    .capturer => "elected chain capturer",
                                    .adopter => "elected chain adopter",
                                },
                            };
                            emitter.operational(
                                .{ .lost_host_id = lost, .epoch = target.epoch },
                                kind,
                                detail,
                                key,
                            );
                        }
                    }
                }
            }
        }

        if (!quorum_ok) return null;

        // 4. Select work in ascending silent-target order. Only the elected
        // initiator for a target may author its isolate, and only after its
        // local replica of the lost host log is ready.
        host = 0;
        while (host < self.logs.len) : (host += 1) {
            const h: u8 = @intCast(host);
            if (!view.silent.isSet(h) or h == own) continue;
            const target = self.findTargetForHost(h) orelse continue;
            if (target.abandoned) continue;
            if (target.role != .initiator or target.elected_host != own) continue;
            if (self.hasIsolation(h, target.epoch) or self.chainOf(h, target.epoch) != null) continue;
            if (target.epoch != state.epochOf(self.states[h].state)) continue;
            // A rejection observed on this pass re-reads link/silence state
            // here and waits for the next retry pass before re-proposing.
            if (target.rejected_pass == pass) continue;

            // Strictly one in-flight isolate proposal per target.
            if (target.isolate_position != null) continue;

            // Backpressured plans wait for the bounded backoff unless the
            // authoring log has capacity again.
            if (target.backpressured and !self.logs[own].canAccept() and
                !retryPassDue(pass, target.retry_last_pass, target.retry_backoff_ticks))
            {
                continue;
            }

            const proposal = self.proposedIsolation(h) orelse {
                target.cutoff = null;
                _ = self.recordTargetRetry(
                    target,
                    now_ns,
                    pass,
                    .retry_pending,
                    "pending target held: local replica not ready",
                    false,
                );
                continue;
            };

            const seq = self.onMutation(own, .{ .isolate = proposal }) catch |err| {
                target.last_retry_tick = now_ns;
                if (err == error.Backpressured) {
                    target.backpressured = true;
                    _ = self.recordTargetRetry(
                        target,
                        now_ns,
                        pass,
                        .retry_backpressured_isolate,
                        "isolate plan backpressured; retry paced",
                        true,
                    );
                    return err;
                }
                self.emitTargetTerminalFailure(target, err, "isolate planning failed");
                return err;
            };
            const last = seq.items[seq.len - 1];
            const had_retry = target.retry_backoff_ticks != 0 or
                target.retry_last_pass != 0 or
                target.backpressured or
                target.op_log_dedup_key != 0;
            if (had_retry) {
                self.noteTargetRecovery(target, "pending target planned after retries", .recovery_isolate);
                target.op_log_dedup_key = 0;
            } else {
                resetTargetRetry(target);
            }
            target.cutoff = proposal.lost_host_state_id;
            target.isolate_position = last.position;
            target.isolate_slice = last.slice;
            target.planned_host = own;
            target.planned_position = last.position;
            target.planned_slice = last.slice;
            target.planned_kind = null;
            target.last_retry_tick = now_ns;
            target.abandoned = false;
            target.proposal_rejected = false;
            return seq;
        }
        return null;
    }

    /// Startup survivor recovery after snapshot/WAL recovery and link
    /// readiness. Scans applied chains whose recovered persisted `finished`
    /// flag is false; finished chains are ignored for driving and never emit a
    /// second `isolation_finish`. Under the same quorum/election rules as a
    /// live target, an unfinished chain this survivor is the elected
    /// initiator/capturer/adopter for is enqueued into the runtime pending
    /// chain set and resumes from the chain's recorded applied position
    /// (`last_host`/`last_state`, `position`, members/parked as recovered).
    ///
    /// Returns true once the recovery pass ran; false while links are not
    /// ready to establish quorum, leaving the gate closed for a later attempt.
    pub fn resumeRecoveredChains(
        self: *IndexLogic,
        view: SurvivorView,
        now_ns: u64,
    ) !bool {
        const own = self.ownHost();
        if (self.logs.len == 0 or self.states.len == 0) return false;
        if (own >= self.logs.len or own >= self.states.len) return false;
        // Step 5 startup gate: survivor recovery for other lost hosts does
        // not run while the own restart branch is non-operational.
        if (self.restartBackgroundSuppressed()) return false;
        if (!self.recovery_pending) return true;

        const quorum_ok = self.reachableCount(view) >= self.quorum();
        if (!quorum_ok) return false;
        const elected = self.electedInitiator(view);

        for (self.logs) |*log| {
            var it = log.chains.iterator();
            while (it.next()) |bucket| {
                const lost = bucket.key.lost_host;
                const epoch = bucket.key.epoch;
                if (lost >= self.states.len or lost == own) continue;
                // Only process the first replica holding this chain key.
                const first = self.chainOf(lost, epoch) orelse continue;
                if (first != &bucket.val) continue;
                // The persisted recovered flag is the sole authority for
                // whether the chain is finished.
                if (first.finished) continue;

                var target: *PendingTarget = undefined;
                if (self.findTarget(lost, epoch)) |existing| {
                    target = existing;
                } else {
                    try self.isolation.targets.append(self.ctrl.allocator, .{
                        .lost_host = lost,
                        .epoch = epoch,
                    });
                    target = &self.isolation.targets.items[self.isolation.targets.items.len - 1];
                }
                const election = self.computeTargetElection(lost, epoch, quorum_ok, elected, true);
                target.elected_host = election.elected_host;
                target.role = election.role;
                target.applied_host = first.last_host;
                target.applied_slice = first.last_state;
                target.last_retry_tick = now_ns;

                const start_key = operationalDedupKey(lost, epoch, .recovery_start);
                self.emitOperational(
                    lost,
                    epoch,
                    .recovery,
                    "survivor recovery start: scanning unfinished recovered chain",
                    start_key,
                );

                if (!self.drivesChainEligible(lost, epoch, first)) continue;
                if (self.findChainDrive(lost, epoch) == null) {
                    try self.isolation.chains.append(self.ctrl.allocator, .{
                        .lost_host = lost,
                        .epoch = epoch,
                        .recovered = true,
                        .last_retry_tick = now_ns,
                    });
                }
                const chosen_key = operationalDedupKey(lost, epoch, .recovery_chosen);
                self.emitOperational(
                    lost,
                    epoch,
                    .recovery,
                    "chosen recovered chain for resume from applied position",
                    chosen_key,
                );
            }
        }

        self.recovery_pending = false;
        return true;
    }

    fn findChainDrive(self: *IndexLogic, lost_host: u8, epoch: u32) ?*ChainDrive {
        for (self.isolation.chains.items) |*drive| {
            if (drive.lost_host == lost_host and drive.epoch == epoch) return drive;
        }
        return null;
    }

    fn targetAdoptedByOwn(self: *const IndexLogic, lost_host: u8, epoch: u32) bool {
        const own = self.ownHost();
        for (self.isolation.targets.items) |*target| {
            if (target.lost_host != lost_host or target.epoch != epoch) continue;
            if (target.elected_host != own) continue;
            return target.role == .capturer or target.role == .adopter;
        }
        return false;
    }

    fn drivesChainEligible(self: *const IndexLogic, lost_host: u8, epoch: u32, chain: *const state.ChainState) bool {
        if (chain.finished) return false;
        if (chain.last_host == self.ownHost()) return true;
        return self.targetAdoptedByOwn(lost_host, epoch);
    }

    /// Whether the restarted own host's self-authored chain may still be
    /// driven while the recovery gate is closed and background work is
    /// suppressed. This is the one chain exception during a non-operational
    /// restart: the own chain resolves the fast-restart branch through its
    /// `capture` and `capture_finish` commands.
    fn ownRestartChainDrivable(
        self: *const IndexLogic,
        lost_host: u8,
        epoch: u32,
    ) bool {
        return lost_host == self.restart.host and
            (self.restart.phase == .finalizing or self.restart.phase == .awaiting_finalize) and
            self.isSelfAuthoredChain(lost_host, epoch);
    }

    /// Whether this index thread's own self-authored restart chain is live
    /// and still needs chain planning during the non-operational restart.
    pub fn restartOwnChainDrivable(self: *IndexLogic) bool {
        if (self.restart.phase != .finalizing and self.restart.phase != .awaiting_finalize) return false;
        const host = self.restart.host;
        if (host >= self.logs.len or host >= self.states.len) return false;
        const epoch = self.restartIsolatedEpoch() orelse return false;
        const ownership = self.chainOwnership(host, epoch) orelse return false;
        if (!ownership.isSelfAuthored() or ownership.chain.finished) return false;
        return self.drivesChainEligible(host, epoch, ownership.chain);
    }

    fn drivesChain(self: *const IndexLogic, lost_host: u8, epoch: u32, chain: *const state.ChainState) bool {
        const own_restart_chain = self.ownRestartChainDrivable(lost_host, epoch);
        // Background chain ticking is suppressed while the own restart is not
        // idle/operational. Only the own self-authored restart chain remains
        // drivable so the fast branch can finalize; every survivor chain for
        // another host stays untouched until `.operational`.
        if (self.restartBackgroundSuppressed() and !own_restart_chain) return false;
        if (self.recovery_pending and !own_restart_chain) return false;
        return self.drivesChainEligible(lost_host, epoch, chain);
    }

    /// Builds the runtime drive list from the chains opened by applied
    /// isolations. Only chains this survivor is the current capturer (or has
    /// been elected to adopt) are driven; finished and foreign chains are
    /// ignored. The chain map lives in the isolation author's log replica.
    fn syncChainDrives(self: *IndexLogic) void {
        var i: usize = 0;
        while (i < self.isolation.chains.items.len) {
            const drive = self.isolation.chains.items[i];
            const chain = self.chainOf(drive.lost_host, drive.epoch) orelse {
                _ = self.isolation.chains.swapRemove(i);
                continue;
            };
            if (!self.drivesChain(drive.lost_host, drive.epoch, chain)) {
                _ = self.isolation.chains.swapRemove(i);
                continue;
            }
            i += 1;
        }

        for (self.logs) |*log| {
            var it = log.chains.iterator();
            while (it.next()) |bucket| {
                const lost = bucket.key.lost_host;
                const epoch = bucket.key.epoch;
                if (lost >= self.states.len) continue;
                if (!self.drivesChain(lost, epoch, &bucket.val)) continue;
                if (self.findChainDrive(lost, epoch) != null) continue;
                self.isolation.chains.append(self.ctrl.allocator, .{
                    .lost_host = lost,
                    .epoch = epoch,
                }) catch {};
            }
        }
        if (self.isolation.chains.items.len != 0 and
            self.isolation.round_robin >= self.isolation.chains.items.len)
        {
            self.isolation.round_robin = 0;
        }
    }

    const ChainPlanGate = enum { ready, wait };

    fn clearChainPlan(drive: *ChainDrive) void {
        drive.planned_host = null;
        drive.planned_position = null;
        drive.planned_slice = null;
        drive.planned_kind = null;
    }

    fn dropStaleChainPlan(
        self: *IndexLogic,
        drive: *ChainDrive,
        tag: OpKeyKind,
        detail: []const u8,
        now_realtime_ns: u64,
    ) void {
        const pos = drive.planned_position orelse 0;
        clearChainPlan(drive);
        drive.retry_last_pass = 0;
        drive.retry_backoff_ticks = 0;
        drive.backpressured = false;
        drive.last_retry_tick = now_realtime_ns;
        var key = operationalDedupKey(drive.lost_host, drive.epoch, tag);
        key ^= (pos +% 1) *% 0x9e37_79b9_7f4a_7c15;
        if (key == 0) key = 1;
        _ = self.emitOperationalOnce(
            &drive.op_log_dedup_key,
            drive.lost_host,
            drive.epoch,
            .retry,
            detail,
            key,
        );
    }

    /// Whether the chain's next command may be planned. A planned command is
    /// in flight until its record applies locally and the chain's applied
    /// point moves to it; a second plan is refused until then. A rejected or
    /// superseded record is dropped so planning can resume from the chain's
    /// current applied point.
    fn chainPlanGate(
        self: *IndexLogic,
        drive: *ChainDrive,
        chain: *const state.ChainState,
        now_realtime_ns: u64,
    ) ChainPlanGate {
        const planned_host = drive.planned_host orelse return .ready;
        if (chain.last_host == planned_host and
            drive.planned_slice != null and
            chain.last_state == drive.planned_slice.?)
        {
            clearChainPlan(drive);
            return .ready;
        }
        const pos = drive.planned_position orelse return .ready;
        const log = &self.logs[planned_host];
        // The plan has not been committed to the log yet (or was reset):
        // never author a second record for the same planned position.
        if (pos >= log.status.tail) return .wait;
        if (pos < log.status.head) {
            if (log.applied_head >= pos) {
                self.dropStaleChainPlan(
                    drive,
                    .retry_stale_chain,
                    "stale chain command dropped; continuing from applied point",
                    now_realtime_ns,
                );
                return .ready;
            }
            return .wait;
        }
        switch (log.statusAt(pos).status) {
            .none => return .wait,
            .rejected => {
                self.dropStaleChainPlan(
                    drive,
                    .retry_rejected_chain,
                    "rejected chain command dropped; continuing from applied point",
                    now_realtime_ns,
                );
                return .ready;
            },
            .committed => {
                // Still waiting for the decision to apply in log order.
                if (log.applied_head < pos) return .wait;
                // Applied without moving the chain (for example an apply-fence
                // rejection): drop the stale point and continue from the
                // chain's current applied state.
                self.dropStaleChainPlan(
                    drive,
                    .retry_stale_chain,
                    "stale chain command dropped; continuing from applied point",
                    now_realtime_ns,
                );
                return .ready;
            },
        }
    }

    fn planChainCommand(
        self: *IndexLogic,
        drive: *ChainDrive,
        chain: *const state.ChainState,
        now_realtime_ns: u64,
    ) PlanError!PlanSeq {
        const own = self.ownHost();
        const lost = drive.lost_host;
        const st = self.states[lost];

        const self_authored = self.isSelfAuthoredChain(lost, drive.epoch);
        const kind: ChainCommand.Kind = if (st.order.len() != 0)
            .capture
        else if (!self_authored and st.replay_queue.count() != 0)
            .capture_compensate
        else
            .capture_finish;

        const n: u32 = switch (kind) {
            .capture, .capture_compensate => @intCast(@min(
                sourceLength(st, kind),
                @as(usize, capture_batch_max),
            )),
            .capture_finish => 0,
        };

        const point_host = chain.last_host;
        const point_slice = chain.last_state;
        const retry_time: u64 = if (kind == .capture)
            plusDelay(now_realtime_ns, self.ctrl.cfg.compensation_delay.value()) catch |err| {
                self.emitChainLifecycle(.{
                    .kind = .capture,
                    .lost_host = lost,
                    .host_id = point_host,
                    .host_state_id = point_slice,
                    .n = n,
                }, .commit, .err);
                return err;
            }
        else
            0;
        const op: LogOp = switch (kind) {
            .capture => .{ .capture = .{
                .lost_host_id = lost,
                .host_id = point_host,
                .host_state_id = point_slice,
                .n = n,
                .retry_time = retry_time,
            } },
            .capture_compensate => .{ .capture_compensate = .{
                .lost_host_id = lost,
                .host_id = point_host,
                .host_state_id = point_slice,
                .n = n,
            } },
            .capture_finish => .{ .capture_finish = .{
                .lost_host_id = lost,
                .host_id = point_host,
                .host_state_id = point_slice,
            } },
        };

        const seq = try self.onMutation(own, op);
        const last = seq.items[seq.len - 1];
        drive.planned_host = own;
        drive.planned_position = last.position;
        drive.planned_slice = last.slice;
        drive.planned_kind = kind;
        drive.last_retry_tick = now_realtime_ns;
        return seq;
    }

    /// One chain-planning pass. At most one chain command is planned across
    /// all independently driven chains, starting at the round-robin cursor so
    /// two lost hosts make progress in turn. The caller commits the returned
    /// plan; `retry_time` is fixed here from the author's supplied clock.
    pub fn onChainTick(self: *IndexLogic, now_realtime_ns: u64) PlanError!?PlanSeq {
        const own = self.ownHost();
        if (self.logs.len == 0 or self.states.len == 0) return null;
        if (own >= self.logs.len or own >= self.states.len) return null;

        self.isolation.chain_pass +%= 1;
        if (self.isolation.chain_pass == 0) self.isolation.chain_pass = 1;
        const pass = self.isolation.chain_pass;

        self.syncChainDrives();
        const count = self.isolation.chains.items.len;
        if (count == 0) return null;

        const start = self.isolation.round_robin % count;
        var offset: usize = 0;
        while (offset < count) : (offset += 1) {
            const idx = (start + offset) % count;
            const drive = &self.isolation.chains.items[idx];
            const chain = self.chainOf(drive.lost_host, drive.epoch) orelse continue;
            if (chain.finished) continue;
            if (!self.drivesChain(drive.lost_host, drive.epoch, chain)) continue;
            if (self.chainPlanGate(drive, chain, now_realtime_ns) == .wait) {
                _ = self.recordChainRetry(
                    drive,
                    now_realtime_ns,
                    pass,
                    .retry_undecided_chain,
                    "in-flight chain command undecided; retry paced",
                    false,
                );
                continue;
            }
            if (drive.backpressured and !self.logs[own].canAccept() and
                !retryPassDue(pass, drive.retry_last_pass, drive.retry_backoff_ticks))
            {
                continue;
            }
            const seq = self.planChainCommand(drive, chain, now_realtime_ns) catch |err| {
                drive.last_retry_tick = now_realtime_ns;
                if (err == error.Backpressured) {
                    drive.backpressured = true;
                    _ = self.recordChainRetry(
                        drive,
                        now_realtime_ns,
                        pass,
                        .retry_backpressured_chain,
                        "chain command plan backpressured; retry paced",
                        true,
                    );
                    return err;
                }
                self.emitChainTerminalFailure(drive, err);
                return err;
            };
            const had_retry = drive.retry_backoff_ticks != 0 or
                drive.retry_last_pass != 0 or
                drive.backpressured or
                drive.op_log_dedup_key != 0;
            if (had_retry) {
                self.noteChainRecovery(drive, "chain command planned after retries");
                drive.op_log_dedup_key = 0;
            } else {
                resetChainRetry(drive);
            }
            if (drive.recovered and !drive.recovery_command_logged) {
                var buf: [128]u8 = undefined;
                const kind_name: []const u8 = if (drive.planned_kind) |k| @tagName(k) else "capture";
                const detail = std.fmt.bufPrint(
                    &buf,
                    "resumed {s} command from recovered applied point",
                    .{kind_name},
                ) catch "resumed command from recovered applied point";
                const key = operationalDedupKey(drive.lost_host, drive.epoch, .recovery_command);
                self.emitOperational(drive.lost_host, drive.epoch, .recovery, detail, key);
                drive.recovery_command_logged = true;
            }
            self.isolation.round_robin = (idx + 1) % count;
            return seq;
        }
        return null;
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
        errdefer self.emitOpLifecycleError(host, op);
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
    ///
    /// Every plan's record entry (and any immediate terminal verdict) is made
    /// durable before the first ring position is exposed. A refusal leaves the
    /// logs untouched; the caller retains ownership of `plans` on failure.
    pub fn commitMutation(self: *IndexLogic, plans: []const Plan, placed: u16, tick: u64) void {
        self.commitMutationStrict(plans, placed, tick) catch {};
    }

    pub fn commitMutationStrict(
        self: *IndexLogic,
        plans: []const Plan,
        placed: u16,
        tick: u64,
    ) PersistError!void {
        if (self.wal_fatal) |err| return err;
        const dev = self.isDev();
        const q = self.quorum();
        const ordinary_fate = fateStatus(0, placed, q);

        // 1. Make every record durable before exposing any position.
        for (plans) |plan| {
            const direct_terminal = dev or plan.kind == .nop or plan.kind == .base;
            const status: wal.ConsensusStatus = if (direct_terminal) .committed else .none;
            try self.persistRecord(
                plan.host,
                plan.slice,
                plan.position,
                status,
                plan.body,
            );
        }

        // 2. Ordinary records are appended with status `none`; an immediate
        //    terminal transition from placement (single-replica quorum or
        //    delivery-loss rejection) gets its separate verdict durable too.
        if (!dev and ordinary_fate != .none) {
            for (plans) |plan| {
                if (plan.kind == .nop or plan.kind == .base) continue;
                try self.persistEntry(plan.host, .{
                    .kind = .verdict,
                    .slice = plan.slice,
                    .position = plan.position,
                    .status = consensusStatusOf(ordinary_fate),
                    .body = &.{},
                });
            }
        }

        for (plans) |plan| {
            const log = &self.logs[plan.host];
            std.debug.assert(log.status.tail == plan.position);

            const pushed = log.pushSlot(tick);
            const entry = log.entry(plan.position);
            entry.* = .{ .slice = plan.slice, .body = plan.body, .kind = plan.kind };

            if (self.emitPlannedLifecycle(plan.host, plan.slice, plan.body) and !dev) {
                self.markLifecycleCommitted(plan.host, plan.slice);
            }

            if (dev) {
                pushed.slot.decide(.committed);
                pushed.slot.verdict_written = true;
            } else if (plan.kind == .nop or plan.kind == .base) {
                pushed.slot.decide(.committed);
                pushed.slot.verdict_written = true;
            } else {
                pushed.slot.notePlaced(placed, q);
                if (pushed.slot.status == .none) {
                    log.counters.positions_awaiting_quorum += 1;
                } else if (pushed.slot.status == .rejected) {
                    log.counters.rejected_by_delivery_loss += 1;
                }
                if (pushed.slot.status != .none) pushed.slot.verdict_written = true;
            }
            if (plan.kind == .base) log.base_seq = plan.slice;

            if (self.restart.phase == .isolating and
                self.restart_probe.planned_isolate_host == plan.host and
                self.restart_probe.planned_isolate_position == plan.position and
                self.restart_probe.planned_isolate_slice == plan.slice and
                plan.kind == .isolate)
            {
                self.restart_probe.planned_isolate_committed = true;
                if (pushed.slot.status == .rejected) {
                    self.restart_probe.isolate_reject = .no_quorum;
                }
            }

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

    pub fn expireInflight(self: *IndexLogic, tick: u64) u16 {
        if (self.wal_fatal != null) return 0;
        const own = self.ownHost();
        const log = &self.logs[own];
        const limit = self.ctrl.cfg.inflight_timeout_ticks;
        var pos = @max(log.ring.head, log.status.head);
        var rejected: u16 = 0;
        var restart_rejected = false;
        while (pos < log.status.tail) : (pos += 1) {
            const slot = log.statusAt(pos);
            if (tick -% slot.placed_tick <= limit) break;
            if (slot.status != .none) continue;
            self.persistVerdictOnce(own, pos, slot, .rejected) catch |err| {
                if (isTransientWalError(err)) break;
                return rejected;
            };
            slot.decide(.rejected);
            log.counters.rejected_by_timeout += 1;
            log.noteDecided(pos);
            if (own == self.restart.host and self.restart.phase == .isolating and
                self.restart_probe.planned_isolate_host == own and
                self.restart_probe.planned_isolate_position == pos)
            {
                self.restart_probe.isolate_reject = .timeout;
                restart_rejected = true;
            }
            rejected += 1;
        }
        if (restart_rejected) self.reconcileRestart(0);
        return rejected;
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
            else => {
                const outcome = applyDecoded(self.ctrl, self.states[plan.host], plan.slice, decoded.op) catch |err| {
                    self.ctrl.noteOutcome(self.index_idx, plan.host, plan.position, .{ .rejected = .internal }, self.states[plan.host]);
                    return err;
                };
                if (outcome) |value| self.ctrl.noteOutcome(self.index_idx, plan.host, plan.position, value, self.states[plan.host]);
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
        // The candidate isolation record itself may live on the isolated
        // host's own log (self-isolation): its slice is necessarily above the
        // cutoff it proposes, so matching same-terminal isolation records are
        // excluded from the cut-off check.
        const host_log = &self.logs[isolated];
        var pos = host_log.status.head;
        while (pos < host_log.status.tail) : (pos += 1) {
            if (host_log.status.atConst(pos).status == .rejected) continue;
            const entry = host_log.ring.retainedAt(pos) orelse continue;
            if (entry.kind == .isolate) {
                var r = binary.Reader.init(entry.body);
                const decoded = decodeLogBody(&r, &.{}) catch null;
                if (decoded) |d| switch (d.op) {
                    .isolate => |candidate| if (candidate.host_id == isolated and
                        candidate.lost_host_state_id == s_final) continue,
                    else => {},
                };
            }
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

    /// The capture chain of `lost_host`'s isolated epoch together with the log
    /// that holds it. The chain map lives in exactly one log's replica: the
    /// log whose author applied the opening `isolate`, so `author` is both the
    /// owning log host and the opening isolate author. Runtime-only; no
    /// persisted field records ownership.
    pub const ChainOwnership = struct {
        chain: *state.ChainState,
        /// The log host whose replica holds the chain (the opening isolate
        /// author).
        author: u8,
        lost_host: u8,
        epoch: u32,

        /// The self-authored predicate: the chain's opening isolate author is
        /// the lost host itself, so the chain lives on the lost host's own log.
        pub fn isSelfAuthored(self: ChainOwnership) bool {
            return self.author == self.lost_host;
        }
    };

    /// Locates `lost_host`'s chain for `epoch` and the log that holds it. The
    /// owning log is the opening isolate author; deriving the predicate from
    /// this ownership adds no persisted field.
    pub fn chainOwnership(self: *IndexLogic, lost_host: u8, epoch: u32) ?ChainOwnership {
        const key = state.ChainKey{ .lost_host = lost_host, .epoch = epoch };
        for (self.logs, 0..) |*log, host| {
            if (log.chains.getPtr(key)) |chain| {
                return .{
                    .chain = chain,
                    .author = @intCast(host),
                    .lost_host = lost_host,
                    .epoch = epoch,
                };
            }
        }
        return null;
    }

    /// Whether the chain for `(lost_host, epoch)` is self-authored: its
    /// opening isolate author equals `lost_host`. False when no chain exists.
    pub fn isSelfAuthoredChain(self: *const IndexLogic, lost_host: u8, epoch: u32) bool {
        const key = state.ChainKey{ .lost_host = lost_host, .epoch = epoch };
        for (self.logs, 0..) |*log, host| {
            if (log.chains.get(key) != null) return @as(u8, @intCast(host)) == lost_host;
        }
        return false;
    }

    /// The capture chain of `lost_host`'s isolated epoch, if its initial
    /// isolation was applied locally. Only the author of that isolation keeps
    /// the history, so the map lives in exactly one log's replica.
    pub fn chainOf(self: *IndexLogic, lost_host: u8, epoch: u32) ?*state.ChainState {
        const ownership = self.chainOwnership(lost_host, epoch) orelse return null;
        return ownership.chain;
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
        const ownership = self.chainOwnership(cmd.lost_host, epoch) orelse return .rejected_you_are_late;
        const chain = ownership.chain;

        if (!currentPoint(chain, cmd.host_id, cmd.host_state_id)) {
            return .rejected_you_are_late;
        }

        if (cmd.kind == .capture_finish) {
            if (st.order.len() != 0) return .rejected_you_are_late;
            if (!ownership.isSelfAuthored() and st.replay_queue.count() != 0) {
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

    /// The wheel ticker's compensation step: plan one record for a due head
    /// from the connection state the caller observed. The driver does not read
    /// the queue or the clock, and does not touch the connection pool.
    ///
    /// Branch order is significant (§7.5): a suitable connection compensates,
    /// a free address is dialled after the head is delayed, and otherwise the
    /// head stays queued without delivery. A name that left the registry since the
    /// session was created closes it terminally, whatever the connection state.
    pub fn onWheelTicker(
        self: *IndexLogic,
        host: u8,
        head: DueHead,
        conn: WheelConn,
    ) PlanError!?PlanSeq {
        // Outbound compensation planning is suppressed during a non-operational
        // own restart; the queued head stays untouched until `.operational`.
        if (self.restartBackgroundSuppressed()) return null;
        const original_id = head.session_id;

        if (head.compensator_id == 0) {
            return try self.planWheel(host, original_id, .{
                .close = .{ .session_id = original_id },
            });
        }

        switch (conn) {
            .suitable => {
                const next = try std.math.add(u128, self.previousSlice(host), 1);
                const extra: u128 = if (self.baseDue(host, next)) 1 else 0;
                const new_id = try std.math.add(u128, next, extra);
                return try self.planWheel(host, original_id, .{
                    .compensate = .{ .new_id = new_id, .original_id = original_id },
                });
            },
            .free_addr => {
                return try self.planWheel(host, original_id, .{
                    .delay = .{ .retry_time = try plusDelay(head.now_ns, self.ctrl.cfg.compensator_delay.value()) },
                });
            },
            .unavailable => {
                return try self.planWheel(host, original_id, .{
                    .delay = .{ .retry_time = try plusDelay(head.now_ns, self.ctrl.cfg.compensation_delay.value()) },
                });
            },
        }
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
    pub fn tickerGuarded(self: *const IndexLogic, host: u8, head_id: u128) bool {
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
        self.onDecisionStrict(host, voter, decision) catch {};
    }

    pub fn onDecisionStrict(
        self: *IndexLogic,
        host: u8,
        voter: u8,
        decision: cluster_transport.DecisionPayload,
    ) PersistError!void {
        if (self.wal_fatal) |err| return err;
        const log = &self.logs[host];
        const pos = log.positionOfSlice(decision.state_id) orelse return;

        const slot = log.statusAt(pos);
        const before = slot.status;
        const q = self.quorum();
        var predicted = before;
        switch (decision.decision) {
            .confirmed => {
                const new_confirmed = slot.confirmed | state.mirrorBit(voter);
                predicted = predictedStatus(before, fateStatus(new_confirmed, slot.hopes, q));
            },
            .rejected_update_yourself => return,
            else => predicted = predictedStatus(before, .rejected),
        }
        if (before == .none and predicted != .none) {
            try self.persistVerdictOnce(host, pos, slot, predicted);
        }

        switch (decision.decision) {
            .confirmed => slot.confirm(voter, q),
            .rejected_update_yourself => return,
            else => slot.decide(.rejected),
        }
        if (decision.decision != .confirmed and
            host == self.restart.host and
            self.restart.phase == .isolating and
            self.restart_probe.planned_isolate_host == host and
            self.restart_probe.planned_isolate_position == pos)
        {
            self.restart_probe.isolate_reject = .explicit;
        }
        if (before == .none and slot.status != .none) {
            if (slot.status == .rejected and decision.decision != .confirmed) {
                log.counters.rejected_by_explicit_vote += 1;
            }
            log.noteDecided(pos);
        }
        if (host == self.restart.host and self.restart.phase == .isolating and
            self.restart_probe.planned_isolate_position == pos)
        {
            self.reconcileRestart(0);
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
        self.onLostTaskStrict(host, position, voter) catch {};
    }

    pub fn onLostTaskStrict(self: *IndexLogic, host: u8, position: u64, voter: u8) PersistError!void {
        if (self.wal_fatal) |err| return err;
        const log = &self.logs[host];
        if (position < log.status.head or position >= log.status.tail) return;

        const slot = log.statusAt(position);
        const before = slot.status;
        const q = self.quorum();
        const quorum_u32: u32 = q;
        var predicted = before;
        const confirmed = (slot.confirmed & state.mirrorBit(voter)) != 0;
        if (before == .none and !confirmed and slot.hopes != 0) {
            const votes: u32 = slot.votes();
            if (1 + votes + (slot.hopes - 1) < quorum_u32) predicted = .rejected;
        }
        if (before == .none and predicted != .none) {
            try self.persistVerdictOnce(host, position, slot, predicted);
        }

        const is_restart_probe = host == self.restart.host and
            self.restart.phase == .isolating and
            self.restart_probe.planned_isolate_host == host and
            self.restart_probe.planned_isolate_position == position;
        if (is_restart_probe and slot.status == .none and
            self.restart_probe.isolate_reject == .none)
        {
            self.restart_probe.isolate_reject = .link_loss;
        }
        slot.loseTask(voter, q);
        if (before == .none and slot.status == .rejected) {
            log.counters.rejected_by_delivery_loss += 1;
            log.noteDecided(position);
        }
        if (is_restart_probe) self.reconcileRestart(0);
    }

    /// The owner's carrier bits: bit 1 commits the position, bit 0 rejects
    /// it. The range is walked by slice, so a position whose record belongs
    /// to another epoch is left alone.
    pub fn onEnvelope(
        self: *IndexLogic,
        host: u8,
        envelope: cluster_transport.EnvelopeView,
    ) void {
        self.onEnvelopeStrict(host, envelope) catch {};
    }

    pub fn onEnvelopeStrict(
        self: *IndexLogic,
        host: u8,
        envelope: cluster_transport.EnvelopeView,
    ) PersistError!void {
        if (self.wal_fatal) |err| return err;
        const log = &self.logs[host];
        const count: usize = envelope.no_of_decisions;

        // First pass: make every transition's verdict durable, without
        // mutating any status. A transient refusal mid-pass leaves the earlier
        // markers set and the statuses untouched, so a retry skips the already
        // written verdicts and completes the rest.
        var p: usize = 0;
        while (p < count) : (p += 1) {
            const slice = envelope.start_state_idx + p;
            const pos = log.positionOfSlice(slice) orelse {
                if (state.sliceOf(slice) < log.status.head) continue;
                break;
            };
            const bit = (envelope.decisions[p / 8] >> @intCast(p % 8)) & 1;
            const slot = log.statusAt(pos);
            if (slot.status == .none) {
                try self.persistVerdictOnce(host, pos, slot, if (bit == 1) .committed else .rejected);
            }
        }

        var i: usize = 0;
        var touched = false;
        while (i < count) : (i += 1) {
            const slice = envelope.start_state_idx + i;
            const pos = log.positionOfSlice(slice) orelse {
                // A replica may already have covered a prefix of the
                // envelope's range after applying it independently; skip
                // those positions instead of aborting the rest of the bitmap.
                if (state.sliceOf(slice) < log.status.head) continue;
                return;
            };

            const bit = (envelope.decisions[i / 8] >> @intCast(i % 8)) & 1;
            const slot = log.statusAt(pos);
            const before = slot.status;
            if (bit == 0 and host == self.restart.host and self.restart.phase == .isolating and
                self.restart_probe.planned_isolate_host == host and
                self.restart_probe.planned_isolate_position == pos)
            {
                self.restart_probe.isolate_reject = .explicit;
                touched = true;
            }
            slot.decide(if (bit == 1) .committed else .rejected);
            if (before == .none and slot.status != .none) {
                log.noteDecided(pos);
                if (host == self.restart.host and
                    self.restart_probe.planned_isolate_position == pos)
                {
                    touched = true;
                }
            }
        }
        if (touched and host == self.restart.host and self.restart.phase == .isolating) {
            self.reconcileRestart(0);
        }
    }

    /// The end of one batch: apply what the depth-one queue allows, then
    /// return the carrier that unblocks the applied head. The caller writes
    /// the carrier and commits it; its own bit is delivered by a later
    /// carrier, which is enough because `Nop` changes no state.
    pub fn onBatchEnd(self: *IndexLogic, host: u8) ApplyError!?Plan {
        try self.advanceApply(host);
        if (self.restart.phase != .idle and self.restart.phase != .operational and
            host == self.restart.host)
        {
            self.reconcileRestart(0);
        }
        // Direct/non-carrier callers reset the epoch immediately. The index
        // thread's own carrier path uses `onBatchEndDeferred` so a
        // self-authored `capture_finish` can still write the decision carrier
        // before the fresh epoch resets the log positions.
        self.flushPendingEpochReset(host);
        if (self.isDev()) return null;
        return try self.buildCarrier(host);
    }

    /// The index thread's carrier-building batch end. A pending epoch reset is
    /// left to `flushPendingEpochReset` so the finish decision carrier can be
    /// committed and published first; every other caller flushes immediately
    /// through `onBatchEnd` or `applyBatch`.
    pub fn onBatchEndDeferred(self: *IndexLogic, host: u8) ApplyError!?Plan {
        try self.advanceApply(host);
        if (self.restart.phase != .idle and self.restart.phase != .operational and
            host == self.restart.host)
        {
            self.reconcileRestart(0);
        }
        if (self.isDev()) return null;
        return try self.buildCarrier(host);
    }

    /// Applies a pending post-finalization log reset. Safe to call repeatedly:
    /// a log without a pending reset is untouched.
    pub fn flushPendingEpochReset(self: *IndexLogic, host: u8) void {
        const pending = self.pending_epoch_reset orelse return;
        if (pending != host) return;
        self.pending_epoch_reset = null;
        self.resetLogForEpoch(host);
    }

    /// The applying half of `onBatchEnd` alone. A replica of a foreign log
    /// applies the records its author decided but writes no carrier: the
    /// carrier of a log belongs to its author, and a second author on the same
    /// log would fork it.
    ///
    /// This is also how replicated peer `isolate`, `capture`,
    /// `capture_compensate` and `capture_finish` records reach a restarted host
    /// in `.awaiting_capture`, whether from live replication or from
    /// `OP_DELIVER_LOG` catch-up; no second catch-up path is added here.
    pub fn applyBatch(self: *IndexLogic, host: u8) ApplyError!void {
        try self.advanceApply(host);
        if (self.restart.phase != .idle and self.restart.phase != .operational and
            host == self.restart.host)
        {
            self.reconcileRestart(0);
        }
        self.flushPendingEpochReset(host);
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
                .rejected_by_timeout = values.rejected_by_timeout,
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
                // A self-authored isolation on the isolated host's own log
                // reaches apply only after every earlier record on that log
                // applied; its cutoff may include trailing non-mutating
                // records (Nop carriers) above the last stateful slice, so the
                // data set's `state` need not equal the cutoff. An isolation on
                // any other author's log still waits for the target data set to
                // reach the cutoff before its epoch rises.
                if (record.host_id != host and
                    self.states[record.host_id].state < record.lost_host_state_id)
                {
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
            // A self-authored `capture_finish` may defer its epoch reset until
            // the finish decision carrier is published; when a reset did clear
            // this log inside `applyPosition`, the ring and cursors are already
            // fresh and there is no slot to pop here.
            if (log.status.tail == 1) break;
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
                // Decode before any reject or apply-fence return: the stable
                // rejection event still needs the isolation's own fields.
                var r = binary.Reader.init(body);
                const decoded = try decodeLogBody(&r, &.{});
                const record = switch (decoded.op) {
                    .isolate => |v| v,
                    else => return error.CorruptInput,
                };
                const phase = self.lifecyclePhase(host);
                if (status != .committed or !self.mayApply(host, slice)) {
                    _ = self.takeLifecycleCommitted(host, slice);
                    self.emitIsolateLifecycle(host, slice, record, phase, .rejected);
                    return;
                }
                const authored = self.takeLifecycleCommitted(host, slice);
                self.applyIsolate(host, slice, record) catch |err| {
                    self.emitIsolateLifecycle(host, slice, record, phase, .err);
                    return err;
                };
                if (!authored) {
                    self.emitIsolateLifecycle(host, slice, record, phase, .applied);
                }
            },
            .capture, .capture_compensate, .capture_finish => {
                var r = binary.Reader.init(body);
                const decoded = try decodeLogBody(&r, &.{});
                const record = chainCommandOf(decoded.op) orelse return error.CorruptInput;
                const phase = self.lifecyclePhase(host);
                if (!self.mayApply(host, slice)) {
                    _ = self.takeLifecycleCommitted(host, slice);
                    self.emitChainLifecycle(record, phase, .rejected);
                    return;
                }
                // A committed author record already emitted its commit event
                // in commitMutation; applying it on the author's own log must
                // not emit a second record.
                const authored = self.takeLifecycleCommitted(host, slice);
                const emit_step = !(authored and status == .committed);
                try self.applyChainCommandInternal(host, slice, record, status == .committed, emit_step, true);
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
            else => {
                // A record the consensus refused, or one fenced out by the
                // epoch, is still an answer: the client hears the verdict and
                // the session is free for its next operation.
                if (status != .committed or !self.mayApply(host, slice)) {
                    self.ctrl.noteOutcome(self.index_idx, host, pos, .{ .rejected = .consensus_refused }, self.states[host]);
                    return;
                }
                var r = binary.Reader.init(body);
                const decoded = try decodeLogBody(&r, &.{});
                const outcome = applyDecoded(self.ctrl, self.states[host], slice, decoded.op) catch |err| {
                    // The record is on the log but the apply failed: the client
                    // hears an internal refusal instead of waiting forever.
                    self.ctrl.noteOutcome(self.index_idx, host, pos, .{ .rejected = .internal }, self.states[host]);
                    return err;
                };
                if (outcome) |value| self.ctrl.noteOutcome(self.index_idx, host, pos, value, self.states[host]);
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
        if (state.epochOf(st.state) != epoch) {
            if (self.restart.host == target and self.restart.phase != .idle) {
                self.reconcileRestart(0);
            }
            return;
        }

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
        if (self.restart.host == target and self.restart.phase != .idle) {
            self.reconcileRestart(0);
        }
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
        const ownership = self.chainOwnership(cmd.lost_host, state.epochOf(st.terminal)) orelse return false;
        const chain = ownership.chain;
        if (!committed) return true;
        if (!currentPoint(chain, cmd.host_id, cmd.host_state_id)) return false;
        if (cmd.kind == .capture_finish) {
            if (st.order.len() != 0) return false;
            if (!ownership.isSelfAuthored() and st.replay_queue.count() != 0) return false;
        }
        return true;
    }

    /// One applied chain command. A committed record moves its source into the
    /// capturing set's replay queue and advances the position by `n`; a
    /// rejected record moves nothing and only becomes an admissible point for
    /// the next command while its position is still current. The source is
    /// where the sessions live: `capture` takes the order list (every state),
    /// `capture_compensate` takes the replay queue byte for byte.
    pub fn applyChainCommand(
        self: *IndexLogic,
        author: u8,
        slice: u128,
        cmd: ChainCommand,
        committed: bool,
    ) ApplyError!void {
        return self.applyChainCommandInternal(author, slice, cmd, committed, true, false);
    }

    fn applyChainCommandInternal(
        self: *IndexLogic,
        author: u8,
        slice: u128,
        cmd: ChainCommand,
        committed: bool,
        emit_step: bool,
        from_batch: bool,
    ) ApplyError!void {
        const phase = self.lifecyclePhase(author);
        const transitioned = self.applyChainCommandBody(author, slice, cmd, committed, from_batch) catch |err| {
            if (emit_step) self.emitChainLifecycle(cmd, phase, .err);
            return err;
        };
        if (emit_step) {
            self.emitChainLifecycle(
                cmd,
                phase,
                if (committed) .applied else .rejected,
            );
        }
        if (transitioned) self.emitIsolationFinish(author, cmd, .apply, .applied);
    }

    fn applyChainCommandBody(
        self: *IndexLogic,
        author: u8,
        slice: u128,
        cmd: ChainCommand,
        committed: bool,
        from_batch: bool,
    ) ApplyError!bool {
        const lost_host = cmd.lost_host;
        if (lost_host >= self.states.len or cmd.host_id >= self.logs.len) {
            return error.CorruptInput;
        }

        const st = self.states[lost_host];
        if (st.terminal == 0) return error.CorruptInput;
        const ownership = self.chainOwnership(lost_host, state.epochOf(st.terminal)) orelse
            return error.CorruptInput;
        const chain = ownership.chain;
        const self_authored = ownership.isSelfAuthored();
        const is_current = currentPoint(chain, cmd.host_id, cmd.host_state_id);

        if (!committed) {
            try chain.members.append(self.ctrl.allocator, slice);
            if (is_current) {
                try chain.parked.append(self.ctrl.allocator, .{ .host = author, .slice = slice });
            }
            return false;
        }

        if (!is_current) return error.CorruptInput;

        if (cmd.kind == .capture_finish) {
            if (!chain.finished) {
                if (st.order.len() != 0) return error.CorruptInput;
                if (!self_authored and st.replay_queue.count() != 0) return error.CorruptInput;
            }
            const was_finished = chain.finished;
            try chain.members.append(self.ctrl.allocator, slice);
            chain.finished = true;
            chain.last_host = author;
            chain.last_state = slice;
            chain.parked.clearRetainingCapacity();
            if (self_authored) {
                if (lost_host == self.ownHost()) {
                    if (from_batch) {
                        self.restartFinalizedDeferred();
                    } else {
                        self.restartFinalized();
                    }
                } else if (!was_finished) {
                    // A replica of a self-authored chain shares the epoch
                    // boundary of the log it mirrors. Reset its positions when
                    // the finish first applies, after the finish decision
                    // carrier can still be written on the author side.
                    if (from_batch) {
                        self.pending_epoch_reset = lost_host;
                    } else {
                        self.resetLogForEpoch(lost_host);
                    }
                }
            } else {
                // The peer chain's finish arrives through normal replicated
                // application (`applyBatch`/`onBatchEnd` feeds this wait branch)
                // and ends the restart wait; no separate catch-up path exists.
                self.restartCaptureFinish(lost_host);
            }
            self.collectChains();
            return !was_finished;
        }

        if (cmd.n == 0 or cmd.n > sourceLength(st, cmd.kind)) {
            return error.CorruptInput;
        }

        try chain.members.append(self.ctrl.allocator, slice);
        switch (cmd.kind) {
            .capture => try self.ctrl.enqueueCapturedSessions(
                st,
                if (self_authored) st else self.states[author],
                cmd.n,
                cmd.retry_time,
            ),
            .capture_compensate => {
                if (!self_authored) {
                    try self.ctrl.moveQueue(
                        st,
                        self.states[author],
                        cmd.n,
                    );
                }
            },
            .capture_finish => unreachable,
        }

        chain.position = try std.math.add(u32, chain.position, cmd.n);
        chain.last_host = author;
        chain.last_state = slice;
        chain.parked.clearRetainingCapacity();
        return false;
    }

    /// Applying a `Compensate`: the queued session leaves the queue and comes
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
    /// the mention: the session stays active, and the pulse wheel queues it if no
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
    pub fn applyDelay(
        self: *IndexLogic,
        host: u8,
        slice: u128,
        record: Delay,
    ) ApplyError!void {
        const st = self.states[host];
        if (slice > st.state) st.state = slice;
        _ = try st.replay_queue.delayHead(record.retry_time);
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
        // The carrier continues the same live log, including right after the
        // restarted host's epoch rose on its self-isolation: its own log still
        // holds the old-epoch positions until finalization resets it, so the
        // carrier must chain from the last retained slice rather than from the
        // new epoch's zero slice.
        const floor = if (log.ring.retainedAt(log.status.tail - 1)) |previous|
            previous.slice
        else
            self.previousSlice(host);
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
    pub fn horizon(self: *const IndexLogic) u128 {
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
    pub fn collectChains(self: *IndexLogic) void {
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
        self.recovery_pending = true;
        try self.ctrl.installLogPersisted(self.logs, host, persisted);
    }

    /// Phase 5 install: replaces `host`'s consensus sections with the
    /// snapshot's, resets that log's ring/cursors to the empty seed state,
    /// bumps its reset generation so catch-up requester/responder sessions
    /// are cancelled, and reconciles the per-host runtime driver state. The
    /// resource replace is validated and allocated before its commit point,
    /// so `error.CorruptInput`/`error.OutOfMemory` leave the logs unchanged.
    pub fn installSnapshotSections(
        self: *IndexLogic,
        host: u8,
        persisted: *const state.LogPersisted,
    ) !void {
        if (host >= self.logs.len) return error.CorruptInput;
        try self.ctrl.installLogPersistedReplace(self.logs, host, persisted);
        self.resetLogForEpoch(host);
        self.reconcileRuntimeAfterSnapshotInstall(host);
    }

    /// Reconciles the driver's per-host runtime state after `host`'s data set
    /// or log was replaced by an adopted snapshot. No persisted or on-wire
    /// field changes; only runtime references that pointed into the old log
    /// or state are cleared or rebound so the next tick re-derives them.
    pub fn reconcileRuntimeAfterSnapshotInstall(self: *IndexLogic, host: u8) void {
        if (host >= self.logs.len) return;
        const own_install = host == self.ownHost();

        // The carrier, ticker guard and compensated list all belong to this
        // thread's own log/data set; replacing that log invalidates them.
        if (own_install) {
            self.carrier = .{};
            self.ticker_last = null;
            self.compensated_len = 0;
        }
        if (self.pending_epoch_reset) |pending| {
            if (pending == host) self.pending_epoch_reset = null;
        }
        if (self.restart_probe.planned_isolate_host != null and
            self.restart_probe.planned_isolate_host.? == host)
        {
            self.restart_probe.planned_isolate_host = null;
            self.restart_probe.planned_isolate_position = null;
            self.restart_probe.planned_isolate_slice = null;
            self.restart_probe.planned_isolate_committed = false;
            self.restart_probe.isolate_reject = .none;
        }

        // Lifecycle dedup marks are keyed by author host and slice: the
        // replaced log's old slices can never match a future author commit.
        var write_idx: usize = 0;
        var read_idx: usize = 0;
        while (read_idx < self.lifecycle_committed_len) : (read_idx += 1) {
            const mark = self.lifecycle_committed[read_idx];
            if (mark.host == host) continue;
            self.lifecycle_committed[write_idx] = mark;
            write_idx += 1;
        }
        self.lifecycle_committed_len = write_idx;

        // Runtime chain drives: drop drives whose chain vanished with the old
        // log and clear planned points that referred to the replaced log or
        // to a chain now owned by the replaced host's log.
        var chain_idx: usize = 0;
        while (chain_idx < self.isolation.chains.items.len) {
            const drive = &self.isolation.chains.items[chain_idx];
            const ownership = self.chainOwnership(drive.lost_host, drive.epoch) orelse {
                _ = self.isolation.chains.swapRemove(chain_idx);
                continue;
            };
            const planned_on_host = if (drive.planned_host) |planned| planned == host else false;
            if (own_install or planned_on_host or ownership.author == host) {
                clearChainPlan(drive);
                drive.retry_last_pass = 0;
                drive.retry_backoff_ticks = 0;
                drive.backpressured = false;
                drive.recovery_command_logged = false;
            }
            chain_idx += 1;
        }
        if (self.isolation.chains.items.len != 0 and
            self.isolation.round_robin >= self.isolation.chains.items.len)
        {
            self.isolation.round_robin = 0;
        }

        // Survivor targets: points planned on the reset own log or applied
        // points into the replaced host/state are stale references.
        for (self.isolation.targets.items) |*target| {
            const planned_on_host = if (target.planned_host) |planned| planned == host else false;
            const state_on_host = own_install or target.lost_host == host;
            if (own_install or planned_on_host) {
                target.isolate_position = null;
                target.isolate_slice = null;
                target.planned_position = null;
                target.planned_slice = null;
                target.planned_kind = null;
                target.planned_host = null;
                target.retry_last_pass = 0;
                target.retry_backoff_ticks = 0;
                target.backpressured = false;
            }
            if (state_on_host or planned_on_host) target.cutoff = null;
            if (target.applied_host) |applied_host| {
                if (state_on_host or planned_on_host or applied_host == host) {
                    target.applied_host = null;
                    target.applied_slice = null;
                }
            }
        }
    }

    /// One WAL record of a log's tail, as the caller read it: the full state
    /// index and the driver's log body.
    pub fn recoveryTail(host: u8, records: []const RecoveryRecord) RecoveryTail {
        return .{ .host = host, .records = records };
    }

    /// The cold-start replay of section 10: every log's WAL tail is installed
    /// into the rings, verdicts come back from explicit tagged statuses and
    /// the envelopes they carry, and only records at or below the minimum
    /// horizon apply. An unresolved tail applies as `rejected`; a tail longer
    /// than the ring window keeps the newest positions and rejects the rest.
    /// The caller has already loaded the pair snapshots and installed their
    /// consensus sections.
    pub fn recover(self: *IndexLogic, tails: []const RecoveryTail) ApplyError!void {
        self.recovery_pending = true;
        const dev = self.isDev();
        const fleet: u16 = @intCast(self.logs.len);
        const window: usize = @intCast(self.logs[0].status.window());

        var decisions: std.ArrayList(Decision) = .empty;
        defer decisions.deinit(self.ctrl.allocator);

        // 1. Decode every tail once: envelopes carry the verdicts of
        // positions that may live on any log.
        for (tails) |tail| {
            if (tail.host >= self.logs.len) return error.CorruptInput;
            var previous_slice: ?u128 = null;
            var previous_position: ?u64 = null;
            for (tail.records) |record| {
                if (tail.has_positions) {
                    const position = record.position orelse return error.CorruptInput;
                    if (position == 0) return error.CorruptInput;
                    if (previous_position) |p| {
                        if (position <= p) return error.CorruptInput;
                    }
                    previous_position = position;
                } else {
                    if (previous_slice) |p| {
                        if (record.slice <= p) return error.CorruptInput;
                    }
                    previous_slice = record.slice;
                }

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
        // it wrote is committed and applies. A fresh clustered store with no
        // recovered base, terminal cut, or applied horizon yet has no watermark
        // information either; explicit terminal statuses are authoritative.
        var low = if (dev) std.math.maxInt(u128) else self.horizon();
        if (!dev and low == 0) {
            var has_watermark = false;
            for (self.logs, 0..) |*log, host| {
                if (log.base != null) {
                    has_watermark = true;
                    break;
                }
                if (host >= self.states.len) continue;
                const st = self.states[host];
                if (st.terminal != 0 or (st.applied.len > host and st.applied[host] != 0)) {
                    has_watermark = true;
                    break;
                }
            }
            if (!has_watermark) low = std.math.maxInt(u128);
        }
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
            const kept = rest[cut..];

            if (tail.has_positions) {
                const first_position = kept[0].position orelse return error.CorruptInput;
                if (first_position == 0) return error.CorruptInput;
                var expected = first_position;
                for (kept) |record| {
                    const position = record.position orelse return error.CorruptInput;
                    if (position != expected) return error.CorruptInput;
                    expected = std.math.add(u64, expected, 1) catch return error.CorruptInput;
                }
                // Seed the ring at the first retained canonical position so
                // live frames and catch-up slices line up with the author's
                // positions after a snapshot restore. A self-authored
                // new-epoch continuation keeps its old mirrored positions
                // until finalization resets the log.
                log.beginEpochAt(first_position);
            }

            for (kept) |record| {
                const tag = tagOfRecord(record.body) catch return error.CorruptInput;
                const pushed = log.pushSlot(0);
                if (tail.has_positions) {
                    if (pushed.pos != (record.position orelse return error.CorruptInput)) {
                        return error.CorruptInput;
                    }
                }
                const entry = log.entry(pushed.pos);

                var copy = try self.ctrl.allocOpBuffer(self.consensus);
                if (record.body.len > copy.len) {
                    self.ctrl.freeOpBuffer(self.consensus, copy);
                    return error.CorruptInput;
                }
                @memcpy(copy[0..record.body.len], record.body);
                entry.* = .{ .slice = record.slice, .body = copy[0..record.body.len], .kind = tag };

                const status = recoveryStatus(record, tag, dev, decisions.items, low);
                pushed.slot.decide(status);
                if (status != .none) pushed.slot.verdict_written = true;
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

    /// The durable self-isolation epoch. `Restart.epoch` is the expected next
    /// epoch (`epochOf(state) + 1`); the recovered registry is never used to
    /// shift that epoch or the cutoff.
    pub fn beginRestart(self: *IndexLogic, host: u8) void {
        std.debug.assert(host < self.states.len);
        const durable_epoch = state.epochOf(self.states[host].state);
        const expected_epoch = durable_epoch +% 1;
        self.restart = .{ .phase = .isolating, .host = host, .epoch = expected_epoch };
        self.restart_probe.reset();
        self.pending_epoch_reset = null;

        // Startup crash recovery: if this host's own `self_isolate` already
        // applied before the crash, its persisted self-authored chain, registry
        // entry and terminal state are in the recovered snapshot. Resume that
        // chain from its current applied point; never raise another epoch or
        // author a second `self_isolate`, and leave `recovery_pending` to the
        // designated Phase 4 startup step.
        if (self.restartIsolatedEpoch()) |isolated_epoch| {
            if (self.chainOwnership(host, isolated_epoch)) |ownership| {
                if (ownership.isSelfAuthored()) {
                    self.restart.phase = .finalizing;
                    self.selectRestartBranch(.immediate_finalization, ownership);
                    if (ownership.chain.finished) {
                        self.completeRestartOperational(host, false);
                    } else if (self.findChainDrive(host, isolated_epoch) == null) {
                        self.isolation.chains.append(self.ctrl.allocator, .{
                            .lost_host = host,
                            .epoch = isolated_epoch,
                            .recovered = true,
                        }) catch {};
                    }
                }
            }
        }
    }

    pub fn restartPhase(self: *const IndexLogic) RestartPhase {
        return self.restart.phase;
    }

    /// Whether background work is suppressed on this index thread. While the
    /// own restart phase is neither `.idle` nor `.operational`, outbound
    /// compensation, chain ticking, the session wheel and survivor scheduling
    /// are suppressed; inbound peer apply and consensus voting stay active.
    /// Runtime-only and per index thread.
    pub fn restartBackgroundSuppressed(self: *const IndexLogic) bool {
        return self.restart.phase != .idle and self.restart.phase != .operational;
    }

    /// Whether this index thread may accept new client connections: cold
    /// start/dev mode (`.idle`) and `.operational` are ready; every restart
    /// phase before `.operational` keeps the client gate closed.
    pub fn clientReady(self: *const IndexLogic) bool {
        return !self.restartBackgroundSuppressed();
    }

    /// The first command the restarted host plans: it isolates the epoch its
    /// state is still in at its own recovered current slice. The cutoff is
    /// always `states[host].state`, never a registry-shifted value.
    pub fn restartIsolate(self: *const IndexLogic, host: u8) Isolate {
        return .{ .host_id = host, .lost_host_state_id = self.states[host].state };
    }

    /// The old epoch of an isolation already applied to the restarted host's
    /// state, or null while the durable epoch has not risen.
    fn restartIsolatedEpoch(self: *const IndexLogic) ?u32 {
        const host = self.restart.host;
        if (host >= self.states.len) return null;
        const st = self.states[host];
        if (st.terminal == 0) return null;
        const terminal_epoch = state.epochOf(st.terminal);
        if (state.epochOf(st.state) <= terminal_epoch) return null;
        return terminal_epoch;
    }

    /// The own self-isolate cutoff: the recovered durable state before an
    /// applied isolation, or the persisted terminal slice after the rise.
    fn restartCutoff(self: *const IndexLogic) u128 {
        const host = self.restart.host;
        if (host >= self.states.len) return 0;
        const st = self.states[host];
        if (st.terminal != 0 and state.epochOf(st.state) > state.epochOf(st.terminal)) {
            return st.terminal;
        }
        return st.state;
    }

    /// The log whose registry holds the applied isolation for `(host, epoch)`,
    /// or null when no replica carries it.
    fn isolationAuthor(self: *const IndexLogic, host: u8, epoch: u32) ?u8 {
        const key = state.IsolationKey{ .host = host, .epoch = epoch };
        for (self.logs, 0..) |*log, i| {
            if (log.registry.get(key) != null) return @intCast(i);
        }
        return null;
    }

    /// Selects the self-isolate branch once and emits the once-only branch
    /// record. Later observations never change a selected branch.
    fn selectRestartBranch(self: *IndexLogic, branch: RestartBranch, ownership: ?ChainOwnership) void {
        if (branch == .undecided) return;
        if (self.restart_probe.branch != .undecided) return;
        self.restart_probe.branch = branch;
        if (self.restart_probe.branch_logged) return;
        self.restart_probe.branch_logged = true;
        const emitter = self.lifecycle orelse return;
        const host = self.restart.host;
        var cutoff = self.restartCutoff();
        var point_host = host;
        var point_slice: u128 = self.restart_probe.planned_isolate_slice orelse 0;
        if (ownership) |own| {
            cutoff = own.chain.terminal;
            point_host = own.author;
            point_slice = if (own.chain.members.items.len != 0)
                own.chain.members.items[0]
            else
                own.chain.last_state;
        } else if (self.isolationAuthor(host, state.epochOf(cutoff))) |author| {
            point_host = author;
        }
        emitter.selfIsolateBranch(
            host,
            self.restart.epoch,
            cutoff,
            .{ .point_host = point_host, .point_slice = point_slice },
            branch,
        );
    }

    fn clearRestartPlan(self: *IndexLogic) void {
        self.restart_probe.planned_isolate_host = null;
        self.restart_probe.planned_isolate_position = null;
        self.restart_probe.planned_isolate_slice = null;
        self.restart_probe.planned_isolate_committed = false;
        self.restart_probe.isolate_reject = .none;
    }

    fn recordRestartRetry(
        self: *IndexLogic,
        now_ns: u64,
        pass: u64,
        tag: OpKeyKind,
        detail: []const u8,
        force: bool,
    ) bool {
        const effective_pass = if (pass == 0) 1 else pass;
        if (!force and !retryPassDue(effective_pass, self.restart_probe.retry_last_pass, self.restart_probe.retry_backoff_ticks)) {
            return false;
        }
        self.restart_probe.last_retry_tick = now_ns;
        self.restart_probe.retry_last_pass = effective_pass;
        self.restart_probe.retry_backoff_ticks = nextRetryBackoff(self.restart_probe.retry_backoff_ticks);
        const key = operationalDedupKey(self.restart.host, self.restart.epoch, tag);
        _ = self.emitOperationalOnce(
            &self.restart_probe.op_log_dedup_key,
            self.restart.host,
            self.restart.epoch,
            .retry,
            detail,
            key,
        );
        return true;
    }

    /// Reconciles the own self-isolate probe from the own-log status,
    /// application, chain ownership and recovered registry. Explicit
    /// rejections (and an applied record without a chain) select the
    /// wait-for-capture branch; transient failures retire the in-flight plan
    /// so the same proposal is retried with bounded pacing.
    pub fn reconcileRestart(self: *IndexLogic, now_ns: u64) void {
        if (self.restart.phase == .idle or self.restart.phase == .operational) return;
        const host = self.restart.host;
        if (host >= self.states.len or host >= self.logs.len) return;
        const st = self.states[host];
        const isolated_epoch = self.restartIsolatedEpoch();
        const target_epoch = isolated_epoch orelse state.epochOf(st.state);

        if (self.chainOwnership(host, target_epoch)) |ownership| {
            if (ownership.isSelfAuthored()) {
                self.selectRestartBranch(.immediate_finalization, ownership);
                if (ownership.chain.finished) {
                    self.restartFinalized();
                    return;
                }
                if (self.restart.phase == .isolating) self.restartIsolateSucceeded();
                return;
            }
            self.selectRestartBranch(.await_capture_finish, ownership);
            if (ownership.chain.finished) {
                self.restartCaptureFinish(host);
                return;
            }
            self.restartIsolateFailed();
            return;
        }

        if (isolated_epoch) |old_epoch| {
            const author = self.isolationAuthor(host, old_epoch);
            if (author != null and author.? == host) {
                self.selectRestartBranch(.immediate_finalization, null);
                if (self.restart.phase == .isolating) self.restartIsolateSucceeded();
            } else {
                self.selectRestartBranch(.await_capture_finish, null);
                self.restartIsolateFailed();
            }
            return;
        }

        // A competing isolation already decided for the current epoch is
        // authoritative even when only its registry entry is present.
        if (self.isolationAuthor(host, target_epoch)) |author| {
            if (author != host) {
                self.selectRestartBranch(.await_capture_finish, null);
                self.restartIsolateFailed();
                return;
            }
        }

        const planned_pos = self.restart_probe.planned_isolate_position orelse return;
        const planned_host = self.restart_probe.planned_isolate_host orelse host;
        if (planned_host != host) return;
        const log = &self.logs[host];
        const status: enum { in_flight, rejected, applied } = if (planned_pos >= log.status.head and planned_pos < log.status.tail)
            switch (log.statusAt(planned_pos).status) {
                .none => .in_flight,
                .rejected => .rejected,
                .committed => if (log.applied_head < planned_pos) .in_flight else .applied,
            }
        else if (planned_pos >= log.status.tail)
            .in_flight
        else if (log.applied_head >= planned_pos) .applied else .in_flight;

        switch (status) {
            .in_flight => {},
            .applied => {
                // Applied without opening a chain: the record was fenced out
                // or refused, so the competing/wait branch is authoritative.
                self.clearRestartPlan();
                self.selectRestartBranch(.await_capture_finish, null);
                self.restartIsolateFailed();
            },
            .rejected => {
                const reject = self.restart_probe.isolate_reject;
                const transient = switch (reject) {
                    .no_quorum, .backpressured, .link_loss, .timeout => true,
                    else => false,
                };
                if (!transient) {
                    self.clearRestartPlan();
                    self.selectRestartBranch(.await_capture_finish, null);
                    self.restartIsolateFailed();
                } else {
                    self.clearRestartPlan();
                    self.restart_probe.backpressured = reject == .backpressured;
                    const tag: OpKeyKind = switch (reject) {
                        .no_quorum => .restart_retry_no_quorum,
                        .backpressured => .restart_retry_backpressured,
                        .link_loss => .restart_retry_link_loss,
                        .timeout => .restart_retry_timeout,
                        else => .restart_retry_explicit,
                    };
                    _ = self.recordRestartRetry(
                        now_ns,
                        self.restart_probe.attempt_pass,
                        tag,
                        "self-isolate transient failure; retry paced",
                        false,
                    );
                }
            },
        }
    }

    /// One wheel pass of the own restart state machine. The caller supplies
    /// the link view and `now_ns`; pacing counts passes, never wall-clock
    /// reads. At most one own `isolate` is planned and it is only authored
    /// while the phase is `.isolating`, quorum is visible and any transient
    /// backoff has elapsed. The returned plan is committed through the normal
    /// commit/publish path.
    pub fn onRestartTick(
        self: *IndexLogic,
        view: SurvivorView,
        now_ns: u64,
    ) PlanError!?PlanSeq {
        if (self.restart.phase == .idle or self.restart.phase == .operational) return null;
        const host = self.restart.host;
        if (self.logs.len == 0 or self.states.len == 0) return null;
        if (host >= self.logs.len or host >= self.states.len) return null;
        self.restart_probe.attempt_pass +%= 1;
        if (self.restart_probe.attempt_pass == 0) self.restart_probe.attempt_pass = 1;
        const pass = self.restart_probe.attempt_pass;

        self.reconcileRestart(now_ns);
        if (self.restart.phase != .isolating) return null;

        if (self.restart_probe.planned_isolate_position) |pos| {
            const log = &self.logs[host];
            if (pos >= log.status.head and pos < log.status.tail and
                log.statusAt(pos).status == .none)
            {
                _ = self.recordRestartRetry(
                    now_ns,
                    pass,
                    .retry_undecided_isolate,
                    "self-isolate undecided; retry paced",
                    false,
                );
            }
            return null;
        }

        if (self.reachableCount(view) < self.quorum()) {
            _ = self.recordRestartRetry(
                now_ns,
                pass,
                .restart_retry_no_quorum,
                "self-isolate waiting for quorum; retry paced",
                false,
            );
            return null;
        }

        const log = &self.logs[host];
        if (self.restart_probe.backpressured and !log.canAccept() and
            !retryPassDue(pass, self.restart_probe.retry_last_pass, self.restart_probe.retry_backoff_ticks))
        {
            return null;
        }
        if (!self.restart_probe.backpressured and
            self.restart_probe.retry_last_pass != 0 and
            !retryPassDue(pass, self.restart_probe.retry_last_pass, self.restart_probe.retry_backoff_ticks))
        {
            return null;
        }

        const proposal = self.restartIsolate(host);
        const seq = self.onMutation(host, .{ .isolate = proposal }) catch |err| {
            self.restart_probe.last_retry_tick = now_ns;
            if (err == error.Backpressured) {
                self.restart_probe.backpressured = true;
                self.restart_probe.isolate_reject = .backpressured;
                _ = self.recordRestartRetry(
                    now_ns,
                    pass,
                    .restart_retry_backpressured,
                    "self-isolate plan backpressured; retry paced",
                    true,
                );
                return err;
            }
            return err;
        };
        const last = seq.items[seq.len - 1];
        const had_retry = self.restart_probe.retry_backoff_ticks != 0 or
            self.restart_probe.retry_last_pass != 0 or
            self.restart_probe.backpressured or
            self.restart_probe.op_log_dedup_key != 0 or
            self.restart_probe.isolate_reject != .none;
        if (had_retry) {
            const key = operationalDedupKey(host, self.restart.epoch, .restart_recovery);
            _ = self.emitOperationalOnce(
                &self.restart_probe.op_log_dedup_key,
                host,
                self.restart.epoch,
                .recovery,
                "self-isolate planned after retries",
                key,
            );
        }
        self.restart_probe.op_log_dedup_key = 0;
        self.restart_probe.retry_last_pass = 0;
        self.restart_probe.retry_backoff_ticks = 0;
        self.restart_probe.backpressured = false;
        self.restart_probe.isolate_reject = .none;
        self.restart_probe.planned_isolate_host = host;
        self.restart_probe.planned_isolate_position = last.position;
        self.restart_probe.planned_isolate_slice = last.slice;
        self.restart_probe.planned_isolate_committed = false;
        self.restart_probe.last_retry_tick = now_ns;
        return seq;
    }

    pub fn restartIsolateFailed(self: *IndexLogic) void {
        if (self.restart.phase != .isolating) return;
        const ownership = if (self.restartIsolatedEpoch()) |old|
            self.chainOwnership(self.restart.host, old)
        else
            null;
        self.selectRestartBranch(.await_capture_finish, ownership);
        self.restart.phase = .awaiting_capture;
    }

    pub fn restartIsolateSucceeded(self: *IndexLogic) void {
        if (self.restart.phase != .isolating) return;
        const ownership = if (self.restartIsolatedEpoch()) |old|
            self.chainOwnership(self.restart.host, old)
        else
            null;
        self.selectRestartBranch(.immediate_finalization, ownership);
        self.restart.phase = .finalizing;
    }

    pub fn restartFinalizeFailed(self: *IndexLogic) void {
        if (self.restart.phase == .finalizing) self.restart.phase = .awaiting_finalize;
    }

    fn completeRestartOperational(self: *IndexLogic, host: u8, defer_reset: bool) void {
        if (self.restart.phase != .operational) {
            if (defer_reset) {
                self.pending_epoch_reset = host;
            } else {
                self.resetLogForEpoch(host);
            }
            self.restart.phase = .operational;
        }
        if (!self.restart_probe.finalized) {
            self.restart_probe.finalized = true;
            if (self.lifecycle) |emitter| {
                emitter.selfIsolateCompleted(self.restart.host, self.restart.epoch);
            }
        }
    }

    /// The host finished its own chain: the log counts positions from one in
    /// the new epoch again and user operations resume. The epoch itself rose
    /// when the isolation was applied, not here. Overlapping calls (including
    /// a recovered or duplicate finish) are idempotent.
    pub fn restartFinalized(self: *IndexLogic) void {
        if (self.restart.phase == .idle or self.restart.phase == .operational) return;
        if (self.restart_probe.branch == .undecided) {
            const ownership = if (self.restartIsolatedEpoch()) |old|
                self.chainOwnership(self.restart.host, old)
            else
                null;
            self.selectRestartBranch(.immediate_finalization, ownership);
        }
        self.completeRestartOperational(self.restart.host, false);
    }

    /// Live self-authored finish apply: marks the phase operational at once and
    /// defers the own-log reset until `flushPendingEpochReset` after the finish
    /// decision carrier has been committed and published.
    fn restartFinalizedDeferred(self: *IndexLogic) void {
        if (self.restart.phase == .idle or self.restart.phase == .operational) return;
        if (self.restart_probe.branch == .undecided) {
            const ownership = if (self.restartIsolatedEpoch()) |old|
                self.chainOwnership(self.restart.host, old)
            else
                null;
            self.selectRestartBranch(.immediate_finalization, ownership);
        }
        self.completeRestartOperational(self.restart.host, true);
    }

    /// `CaptureFinish` with this host as the lost one ends either wait branch
    /// (or the ordering case where the peer finish arrives before the own
    /// rejection is observed): the previous epoch is fully parsed, so positions
    /// start from one. A selected branch is never changed and an operational
    /// host never regresses into `.awaiting_capture`.
    ///
    /// The finish record is delivered by normal replicated peer application
    /// (the same `applyBatch`/`onBatchEnd` path as every other consensus
    /// record), whether from live replication or `OP_DELIVER_LOG` catch-up.
    pub fn restartCaptureFinish(self: *IndexLogic, lost_host: u8) void {
        if (lost_host != self.restart.host) return;
        switch (self.restart.phase) {
            .isolating, .awaiting_capture, .awaiting_finalize => {
                if (self.restart_probe.branch == .undecided) {
                    const ownership = if (self.restartIsolatedEpoch()) |old|
                        self.chainOwnership(self.restart.host, old)
                    else
                        null;
                    self.selectRestartBranch(.await_capture_finish, ownership);
                }
                self.completeRestartOperational(self.restart.host, false);
            },
            else => {},
        }
    }

    /// The runtime reset generation of `host`'s log. The index layer polls
    /// this to notice epoch resets without the driver depending on the frame.
    pub fn logResetGeneration(self: *const IndexLogic, host: u8) u32 {
        if (host >= self.logs.len or host >= self.log_reset_gen.len) return 0;
        return self.log_reset_gen[host];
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
        if (host < self.log_reset_gen.len) self.log_reset_gen[host] +%= 1;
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
        .repeat => |v| .{ .repeat = .{ .session_id = v.session_id, .retry_time = v.retry_time, .attempted = v.attempted } },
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

pub fn expectOpEqual(expected: LogOp, actual: LogOp) !void {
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
            try testing.expectEqual(e.attempted, a.attempted);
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
        .nop => {},
        .base => |e| {
            const a = actual.base;
            try testing.expectEqualSlices(u128, e.frontier, a.frontier);
        },
    }
}

const config = @import("config.zig");

pub const Fixture = struct {
    tmp: std.testing.TmpDir = undefined,
    dir: []u8 = &.{},
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    consensus: resources.Controller.Consensus = undefined,
    set: state.IndexState = undefined,
    set_ptrs: [1]*state.IndexState = undefined,
    logger: *resources.LoggerStuff = undefined,
    logic: IndexLogic = undefined,

    pub fn init(self: *Fixture) !void {
        try self.initWithBase(1024);
    }

    pub fn initWithBase(self: *Fixture, base_interval: u32) !void {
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
        self.logger = try self.ctrl.getInitLogger();
        self.consensus = try self.ctrl.initConsensus(1, self.cfg.ring_ops_exponent);
        try self.ctrl.initIndexState(&self.set);
        self.set_ptrs[0] = &self.set;
        self.logic = IndexLogic.init(&self.ctrl, &self.consensus, &self.set_ptrs, 0);
        self.logic.lifecycle = LifecycleEmitter.init(self.logger, 0, 0);
    }

    pub fn deinit(self: *Fixture) void {
        self.logic.deinitIsolation();
        self.ctrl.deinitConsensus(&self.consensus);
        self.ctrl.deinitIndexState(&self.set);
        self.ctrl.releaseLogger(self.logger);
        self.ctrl.deinit();
        testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }
};

/// Creates one session through the dev apply path and returns its minted id.
pub fn devCreate(fixture: *Fixture, payload: []const u8) !u128 {
    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = payload },
    });
    fixture.logic.commitMutation(seq.slice(), 0, 0);
    return fixture.set.state;
}

/// Plans and commits one record through the dev apply path.
pub fn devApply(fixture: *Fixture, op: LogOp) !void {
    const seq = try fixture.logic.onMutation(0, op);
    fixture.logic.commitMutation(seq.slice(), 0, 0);
}

pub fn encodedBodyLen(op: LogOp) !usize {
    var bytes: [cluster_transport.FRAME_CAP]u8 = undefined;
    var w = binary.Writer.init(&bytes);
    try encodeLogBody(&w, op, null);
    return w.pos;
}

pub fn blobSession(ctrl: *resources.Controller, blob: []const u8) !state.SessionData {
    const prefix = try binary.getUvarint(blob[replay_queue.BLOB_HEAD..]);
    const len = std.math.cast(usize, prefix.value) orelse return error.CorruptInput;
    const off = replay_queue.BLOB_HEAD + prefix.len;
    return ctrl.decodeSessionData(blob[off..][0..len]);
}

pub fn expectSameState(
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

pub const CLUSTER_HOSTS: u8 = 3;

/// Three logs and three data sets in `cluster` mode: the smallest group where
/// quorums intersect and an isolation needs a real vote.
pub const ClusterFixture = struct {
    tmp: std.testing.TmpDir = undefined,
    dir: []u8 = &.{},
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    consensus: resources.Controller.Consensus = undefined,
    sets: [CLUSTER_HOSTS]state.IndexState = undefined,
    pointers: [CLUSTER_HOSTS]*state.IndexState = undefined,
    logger: *resources.LoggerStuff = undefined,
    logic: IndexLogic = undefined,

    pub fn init(self: *ClusterFixture) !void {
        try self.initWithBase(1024);
    }

    pub fn initWithBase(self: *ClusterFixture, base_interval: u32) !void {
        try self.initAsHost(base_interval, 0);
    }

    pub fn initAsHost(self: *ClusterFixture, base_interval: u32, own: u16) !void {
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
            .host_index = own,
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
        self.logger = try self.ctrl.getInitLogger();
        self.consensus = try self.ctrl.initConsensus(CLUSTER_HOSTS, self.cfg.ring_ops_exponent);
        for (&self.sets, 0..) |*st, i| {
            try self.ctrl.initIndexState(st);
            self.pointers[i] = st;
        }
        self.logic = IndexLogic.init(&self.ctrl, &self.consensus, &self.pointers, 0);
        self.logic.lifecycle = LifecycleEmitter.init(self.logger, 0, 0);
    }

    pub fn deinit(self: *ClusterFixture) void {
        self.logic.deinitIsolation();
        self.ctrl.deinitConsensus(&self.consensus);
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        self.ctrl.releaseLogger(self.logger);
        self.ctrl.deinit();
        testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    /// Pushes one record straight onto a log with a known verdict. The
    /// decision and carrier paths have their own tests; the isolation tests
    /// need exact slices and verdicts, not the transport that normally
    /// produces them.
    pub fn place(
        self: *ClusterFixture,
        host: u8,
        op: LogOp,
        slice: u128,
        status: state.OpStatus,
    ) !void {
        try self.placeAt(host, op, slice, status, 0);
    }

    /// `place` with an explicit placement tick, for the timeout tests.
    pub fn placeAt(
        self: *ClusterFixture,
        host: u8,
        op: LogOp,
        slice: u128,
        status: state.OpStatus,
        tick: u64,
    ) !void {
        const log = &self.logic.logs[host];
        const pushed = log.pushSlot(tick);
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
    pub fn apply(self: *ClusterFixture, host: u8, op: LogOp, slice: u128) !void {
        try self.place(host, op, slice, .committed);
        try self.place(host, .nop, slice + 1, .committed);
        _ = try self.logic.onBatchEnd(host);
    }
};

pub fn expectVerdict(want: cluster_transport.DecisionKind, got: cluster_transport.DecisionKind) !void {
    try testing.expectEqual(want, got);
}

pub fn freeSessionData(sd: state.SessionData) void {
    testing.allocator.free(sd.compensator);
    testing.allocator.free(sd.data.backing);
}

/// Seeds `count` live sessions in `host`'s data set, slices `1..count`, and
/// applies them. Session ids equal the creating slices.
pub fn seedSessions(fixture: *ClusterFixture, host: u8, count: u32) !void {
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
pub fn isolate(fixture: *ClusterFixture, author: u8, lost: u8, terminal: u128) !void {
    try fixture.apply(author, .{ .isolate = .{ .host_id = lost, .lost_host_state_id = terminal } }, 1);
}

/// Queues session `id` of host 1 with a record carrying an absolute due time.
pub fn queueBeforeIsolation(fixture: *ClusterFixture, id: u128, due: u64) !u128 {
    const slice = fixture.sets[1].state + 1;
    try fixture.apply(1, .{ .repeat = .{
        .session_id = id,
        .retry_time = due,
        .attempted = false,
    } }, slice);
    return slice;
}

/// Encodes one recovery record into the caller's buffer.
pub fn recoveryRecord(op: LogOp, slice: u128, envelope: ?Envelope, dst: []u8) !RecoveryRecord {
    var w = binary.Writer.init(dst);
    try encodeLogBody(&w, op, envelope);
    return .{ .slice = slice, .body = dst[0..w.pos] };
}

pub const CounterLog = struct {
    records: usize = 0,
    awaiting: u64 = 0,
    explicit: u64 = 0,
    loss: u64 = 0,
    timeout: u64 = 0,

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
            } else if (comptime std.mem.eql(u8, name, "rejected_by_timeout")) {
                self.timeout = @max(self.timeout, @field(args, name));
            }
        }
    }
};

comptime {
    if (@import("builtin").is_test) {
        @import("consensus_driver_test.zig").run(@This());
    }
}
