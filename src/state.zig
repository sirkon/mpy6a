//! Shapes of the per-index session state.
//!
//! This file holds structures and the mechanical accessors that belong to
//! them. Every behavioral function lives on `resources.Controller`, the
//! registry for resources: when work needs memory, the compensator registry or
//! the config, it goes there.
//!
//! One index thread owns one `IndexState` per member of its index's
//! replication group: its own data set plus a mirror per remote host. The state
//! is thread-local; the G1 discipline of `timing_wheel.zig` applies (no locks,
//! no atomics).

const std = @import("std");
const verztable = @import("verztable");
const binary = @import("binary.zig");
const replay_queue = @import("replay_queue.zig");
const order_list = @import("order_list.zig");

pub const OrderList = order_list.OrderList;

/// The wire/snapshot format version written into the `IndexState` dump. A
/// loader rejects any other value with `error.UnsupportedVersion`.
pub const SNAPSHOT_VERSION: u16 = 1;

/// The largest number of declared compensators.
pub const MAX_COMPENSATORS: usize = 1024;

/// The largest compensator name, in bytes.
pub const MAX_COMPENSATOR_NAME: usize = 255;

/// The largest number of `conns` addresses under one name; it bounds
/// `addr_idx: u8`.
pub const MAX_COMPENSATOR_ADDRS: usize = 255;

/// One `"host:port"` address of a compensator service, as the config spells
/// it. `host` is the text `pushConnectIp4` takes.
pub const NetworkAddr = struct {
    host: []const u8,
    port: u16,
};

/// The `Busy` levels at which a name is considered yellow or red.
pub const Thresholds = struct {
    cpu: f32,
    io: f32,
    mem: f32,
};

/// What a red name does to new sessions: refuse them or take them anyway.
pub const Backpressure = enum {
    respect_red,
    ignore_red,
};

/// One configured compensator: the `compensators = fixed {...}` block of the
/// config, resolved once at startup. Key names are immutable once created, a
/// hard requirement of the source design.
///
/// `id` is the name's position in alphabetical order, `1..N`; `0` means "no
/// name". The config does not carry it, and every host derives the same value
/// from the same document.
pub const CompensatorEndpoint = struct {
    name: []const u8,
    id: u16,
    addrs: []const NetworkAddr,
    yellow: Thresholds,
    red: Thresholds,
    backpressure: Backpressure,
};

/// The compensator registry's shape; the instance lives on the
/// `resources.Controller` (the registry for resources).
pub const CompensatorMap = verztable.HashMapWithFns(
    []const u8,
    CompensatorEndpoint,
    hashCompensatorName,
    eqlCompensatorName,
);

/// The registry digest: SHA-256 over the canonical dense form of the
/// topology. `endpoints` must be in ascending name order (that is, in `id`
/// order).
///
/// For every name: `uvarint(len(name)) || name || uvarint(len(addrs))`, then
/// for every address in the declared order `uvarint(len(host)) || host ||
/// u16(port)` little-endian. The address order is the `addr_idx`, so it takes
/// part; `policy` and `backpressure` do not.
pub fn digestCompensators(endpoints: []const CompensatorEndpoint) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var scratch: [10]u8 = undefined;

    for (endpoints) |endpoint| {
        hasher.update(scratch[0 .. binary.putUvarint(&scratch, endpoint.name.len) catch unreachable]);
        hasher.update(endpoint.name);
        hasher.update(scratch[0 .. binary.putUvarint(&scratch, endpoint.addrs.len) catch unreachable]);
        for (endpoint.addrs) |addr| {
            hasher.update(scratch[0 .. binary.putUvarint(&scratch, addr.host.len) catch unreachable]);
            hasher.update(addr.host);
            var port: [2]u8 = undefined;
            std.mem.writeInt(u16, &port, addr.port, .little);
            hasher.update(&port);
        }
    }

    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

/// The operations that reach the state. `docs/consensus.md` is outdated and
/// not consulted; this is the state between two consensus ops, and the op
/// stream of the future consensus driver dispatches into these tags.
pub const Op = union(enum) {
    create: struct { compensator: []const u8, payload: []const u8 },
    append: struct { session_id: u128, payload: []const u8 },
    overwrite: struct { session_id: u128, payload: []const u8 },
    close: struct { session_id: u128 },
    /// The due time is absolute, in `CLOCK_REALTIME` nanoseconds, and comes
    /// from the record's author. Applying it never reads the clock, so two
    /// replicas keep the same queue order.
    restart_at: struct { session_id: u128, retry_time: u64 },
    /// A pulse expiry or a failed delivery. `bump` says whether the delivery
    /// attempt had started, which only the author knows; it raises
    /// `retry_count` by one.
    park: struct { session_id: u128, retry_time: u64, bump: bool },
};

/// The capacity holder for a session's payload. Content is
/// `backing[0..len]`; growth amortizes into the spare capacity.
pub const Buffer = struct {
    backing: []u8,
    len: usize,
};

/// The four persisted fields, exactly as the source pins them. These bytes,
/// and only these, ride every codec: the replay blob, the per-session dump
/// record, the wire.
pub const SessionData = struct {
    /// A session may be a restored one, brought back for replay-compensation.
    /// Work on it then happens in a NEW session, because the data may have
    /// been moved to a completely different shard with its own settings, where
    /// this index simply does not exist and the front would go crazy figuring
    /// out which index to push the client's next portion of data into. The
    /// ORIGINAL is carried verbatim through any number of generations; for a
    /// freshly created session this is, of course, a duplicate of the
    /// session's own id.
    original_id: u128,

    /// The identifier of the service that must perform compensations for this
    /// session. Set by the user at session creation; validated by the service
    /// against the configured registry. A string rather than a number: the
    /// operation is rare, and on the logging path fetching a name by
    /// identifier would be the pain. The registry's key names must NEVER
    /// change:
    ///
    ///     compensators = fixed {
    ///         marker = {
    ///             conns = fixed { "10.0.0.1:20301" }
    ///             policy = {
    ///                 yellow = { cpu = 0.5 mem = 0.5 io = 0.5 }
    ///                 red = { cpu = 0.7 mem = 0.7 io = 0.7 }
    ///             }
    ///         }
    ///     }
    ///
    /// The table is static; a runtime resolver of compensator endpoints would
    /// be a later extension. The session owns its copy of the name; the codec
    /// makes the session self-contained.
    compensator: []const u8,

    /// Count of compensation attempts. 0 for new sessions. A failed
    /// compensation increases it by 1, never the replay round-trip itself.
    retry_count: u32,

    /// The session's own data, chunked: `uvarint(len) || payload`,
    /// `uvarint(len) || payload`, ... Changed by Create (one chunk; a
    /// payload-free Create would cost an extra hop), Append (one chunk at the
    /// tail), Overwrite (the whole content replaced by one chunk). All other
    /// operations touch metadata only.
    data: Buffer,
};

/// The runtime session: everything meta around the persisted `SessionData`.
/// The map value is `*Session`. The meta fields are the old draft's, absorbed
/// field-for-field; the consensus driver owns their discipline, this module
/// only carries them and initializes them to the resting state.
pub const Session = struct {
    const Self = @This();

    /// The `wheel_idx` of a session the pulse wheel does not hold. A real
    /// handle may legitimately encode to zero, so the resting value is a
    /// sentinel instead of zero.
    pub const no_wheel_handle: u64 = std.math.maxInt(u64);

    pub const State = enum(u32) {
        ExpectOp,
        ExpectConsensus,
        ExpectAcceptedFlush,
    };

    id: u128,
    /// The state at which the session's current op was accepted.
    index_idx: u128,
    /// The identifier that becomes `index_idx` once the last op has
    /// successfully passed.
    upgrade_idx: u128,
    /// Current identifier in the timing wheel. Must be changed after a
    /// successful mutation or pulse.
    wheel_idx: u64 = no_wheel_handle,
    state: State,
    /// Slot in the data set's order list; 0 is "not in the list".
    order_idx: u32 = 0,
    /// The monotonic moment of the last frame that named this session. The
    /// pulse wheel compares it when the session's stripe matures.
    last_active_ns: u64 = 0,
    /// Whether a compensation delivery of this session ever put its head frame
    /// on the wire. Only the author knows it, so it cannot be derived from the
    /// replicated state: an abandoned session bumps its retry count only when
    /// the delivery had started (§6.4).
    delivery_started: bool = false,

    /// The persisted part, exactly the four source fields. The payload lives
    /// at `data.data` (a `Buffer`); the rest of this struct never serializes.
    data: SessionData,
};

/// The map of active sessions. `HashMapWithFns`, not `HashMap`: the vendored
/// `AutoHashFn` casts the key to `u64` with a checked `@intCast` and panics
/// for ids >= 2^64, and session ids carry host and epoch in the high bits.
pub const SessionsMap = verztable.HashMapWithFns(
    u128,
    *Session,
    hashSessionId,
    eqlSessionId,
);

/// The `epoch_id: u40` field of a full state id. The layout is
/// `host_id: u8 | index_id: u16 | epoch_id: u40 | index: u64`, so the index
/// holds the low 64 bits and the epoch the next 40.
pub inline fn epochOf(state_id: u128) u32 {
    return @intCast((state_id >> 64) & 0xFF_FFFF_FFFF);
}

/// The `index: u64` field of a full state id, which is also the log position
/// within the current epoch.
pub inline fn sliceOf(state_id: u128) u64 {
    return @truncate(state_id);
}

/// The `index_id: u16` field of a full state id: the index the id was minted
/// on, and therefore the one whose log carries the session's records.
pub inline fn indexIdOf(state_id: u128) u16 {
    return @truncate((state_id >> 104) & 0xFFFF);
}

/// The same state id at index zero of `epoch`: the first slice of a new epoch
/// keeps the host and index prefix and counts positions from one again.
pub inline fn atEpochStart(state_id: u128, epoch: u32) u128 {
    return (state_id >> 104 << 104) | (@as(u128, epoch) << 64);
}

/// The terminal fate of one ring position. `none` means "not decided yet"
/// and never enters an envelope.
pub const OpStatus = enum(u2) {
    none,
    committed,
    rejected,
};

/// The bit map of mirror confirmations and the count of delivery tasks whose
/// votes can still arrive. The owner's own vote is implicit and takes no bit.
pub const StatusSlot = struct {
    status: OpStatus = .none,
    confirmed: u256 = 0,
    hopes: u16 = 0,

    /// Called once per accepted position with the number of links that took
    /// the delivery task.
    pub fn notePlaced(self: *StatusSlot, placed: u16, q: u16) void {
        self.hopes = placed;
        self.settle(q);
    }

    /// A completed send is not a vote: delivery success says nothing about the
    /// mirror's verdict. `hopes` therefore does not move here, and a repeated
    /// completion cannot shrink it.
    pub fn noteSendDone(self: *StatusSlot) void {
        _ = self;
    }

    /// A mirror voted `confirmed`. Repeating the same vote is a no-op, which
    /// is what makes decision handling idempotent.
    pub fn confirm(self: *StatusSlot, host: u8, q: u16) void {
        self.confirmed |= mirrorBit(host);
        self.settle(q);
    }

    /// A delivery task was lost for good. A mirror that already voted no
    /// longer gives hope; neither does a second loss of the same task.
    pub fn loseTask(self: *StatusSlot, host: u8, q: u16) void {
        if ((self.confirmed & mirrorBit(host)) != 0) return;
        if (self.hopes == 0) return;
        self.hopes -= 1;
        self.settle(q);
    }

    /// The author decides by type (`Nop`, `Base`) or from a known verdict. A
    /// terminal status is never replaced.
    pub fn decide(self: *StatusSlot, status: OpStatus) void {
        if (self.status == .none and status != .none) self.status = status;
    }

    /// The fate implied by the numbers alone: `committed` at quorum,
    /// `rejected` when the quorum is out of reach, otherwise `none`.
    pub fn fate(self: *const StatusSlot, q: u16) OpStatus {
        const quorum: u32 = q;
        const confirmed: u32 = self.votes();
        if (1 + confirmed >= quorum) return .committed;
        if (1 + confirmed + self.hopes < quorum) return .rejected;
        return .none;
    }

    /// Applies `fate` unless a terminal status is already set.
    pub fn settle(self: *StatusSlot, q: u16) void {
        self.decide(self.fate(q));
    }

    pub fn votes(self: *const StatusSlot) u16 {
        return @intCast(@popCount(self.confirmed));
    }
};

fn mirrorBit(host: u8) u256 {
    return @as(u256, 1) << @intCast(host);
}

/// A cursor-bearing ring over `T` values at absolute positions. `head` is the
/// first live position and `tail` the first free one; the window is
/// `capacity - 1 = N`, so at most `N` positions are live at once. `pos & mask`
/// is the slot, so a ring of `2^n` slots serves a window of `2^n - 1`.
pub fn Ring(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const Error = error{InvalidRingSize};

        slots: []T,
        head: u64,
        tail: u64,
        mask: u64,

        pub fn init(slots: []T, first: u64) Error!Self {
            if (slots.len < 2 or !std.math.isPowerOfTwo(slots.len)) {
                return error.InvalidRingSize;
            }
            return .{
                .slots = slots,
                .head = first,
                .tail = first,
                .mask = slots.len - 1,
            };
        }

        pub fn capacity(self: *const Self) u64 {
            return self.slots.len;
        }

        pub fn window(self: *const Self) u64 {
            return self.slots.len - 1;
        }

        pub fn len(self: *const Self) u64 {
            return self.tail - self.head;
        }

        pub fn at(self: *Self, pos: u64) *T {
            std.debug.assert(pos >= self.head and pos < self.tail);
            return &self.slots[@as(usize, @intCast(pos & self.mask))];
        }

        pub fn atConst(self: *const Self, pos: u64) *const T {
            std.debug.assert(pos >= self.head and pos < self.tail);
            return &self.slots[@as(usize, @intCast(pos & self.mask))];
        }

        /// A slot that is no longer live but still physically holds its value
        /// because fewer than `capacity` newer positions have been pushed.
        pub fn retainedAt(self: *const Self, pos: u64) ?*const T {
            if (pos >= self.tail) return null;
            if (pos + self.slots.len <= self.head) return null;
            return &self.slots[@as(usize, @intCast(pos & self.mask))];
        }

        pub fn push(self: *Self) *T {
            std.debug.assert(self.len() < self.window());
            const slot = &self.slots[@as(usize, @intCast(self.tail & self.mask))];
            self.tail += 1;
            return slot;
        }

        pub fn front(self: *Self) *T {
            std.debug.assert(self.len() > 0);
            return self.at(self.head);
        }

        pub fn popFront(self: *Self) void {
            std.debug.assert(self.len() > 0);
            self.head += 1;
        }
    };
}

/// The kind of a log record, numbered from one in declaration order. Zero and
/// unknown values are corruption, so the enum has no zero tag.
pub const LogOpTag = enum(u8) {
    create = 1,
    append,
    overwrite,
    close,
    repeat,
    compensate,
    isolate,
    capture,
    capture_compensate,
    capture_finish,
    nop,
    base,
    /// Moves the archived head's due time; carries no session id.
    delay = 13,
    /// Parks an active session with the author's due time.
    park = 14,

    pub fn mutatesState(self: LogOpTag) bool {
        return self != .nop and self != .base;
    }
};

/// One accepted position's operation reference. The body memory belongs to the
/// controller's op-buffer pool and stays owned by the ring until application.
pub const OpEntry = struct {
    slice: u128 = 0,
    body: []u8 = &.{},
    kind: LogOpTag = .nop,
};

pub const IsolationKey = struct {
    host: u8,
    epoch: u32,
};

/// One authored isolation, keyed by the isolated host and its epoch.
pub const IsolationRecord = struct {
    host: u8,
    epoch: u32,
    slice: u128,
    decided: bool = false,
};

/// The isolations authored by one log. `voteIsolate` scans the registries of
/// all `F` logs.
pub const IsolationRegistry = verztable.HashMapWithFns(
    IsolationKey,
    IsolationRecord,
    hashIsolationKey,
    eqlIsolationKey,
);

fn hashIsolationKey(key: IsolationKey) u64 {
    return verztable.hashInteger((@as(u64, key.host) << 32) | key.epoch);
}

fn eqlIsolationKey(a: IsolationKey, b: IsolationKey) bool {
    return a.host == b.host and a.epoch == b.epoch;
}

/// The chain of one isolated host's epoch; only the author's own log keeps the
/// history.
pub const ChainKey = struct {
    lost_host: u8,
    epoch: u32,
};

/// One applied chain command's identity: its author's log and its slice there.
pub const ChainMember = struct {
    host: u8,
    slice: u128,
};

pub const ChainState = struct {
    /// The terminal slice of the initial isolation.
    terminal: u128 = 0,
    /// How many sessions of the terminal slice the chain has handled.
    position: u32 = 0,
    /// The author and slice of the last applied chain command.
    last_host: u8 = 0,
    last_state: u128 = 0,
    /// `CaptureFinish` has been applied.
    finished: bool = false,
    /// Applied chain command slices, in application order.
    members: std.ArrayList(u128) = .empty,
    /// Applied commands whose verdict was rejected. They moved no position,
    /// so a follow-up command may reference any of them as a point of the
    /// current position.
    parked: std.ArrayList(ChainMember) = .empty,
};

pub const ChainMap = verztable.HashMapWithFns(ChainKey, ChainState, hashChainKey, eqlChainKey);

fn hashChainKey(key: ChainKey) u64 {
    return verztable.hashInteger((@as(u64, key.lost_host) << 32) | key.epoch);
}

fn eqlChainKey(a: ChainKey, b: ChainKey) bool {
    return a.lost_host == b.lost_host and a.epoch == b.epoch;
}

/// The last `Base` of a log: its slice and the horizon vector it carries.
pub const Base = struct {
    slice: u128,
    frontier: []u128,
};

/// One chain's persisted bytes: the key, the fields of `ChainState` in
/// declaration order, and the two member lists. The arrays borrow the loader's
/// memory; the live `ChainState` owns `ArrayList`s instead.
pub const ChainPersisted = struct {
    key: ChainKey,
    terminal: u128 = 0,
    position: u32 = 0,
    last_host: u8 = 0,
    last_state: u128 = 0,
    finished: bool = false,
    members: []const u128 = &.{},
    parked: []const ChainMember = &.{},
};

/// The consensus part of one pair's snapshot: the isolation registry and chain
/// history authored by the pair's own log, and the last `Base` of every log
/// (the horizon map). The rings, cursors and counters stay in memory.
pub const LogPersisted = struct {
    registry: []const IsolationRecord = &.{},
    chains: []const ChainPersisted = &.{},
    bases: []const BaseEntry = &.{},
};

/// One log's last `Base` in the horizon map, keyed by its author log.
pub const BaseEntry = struct {
    host: u8,
    base: Base,
};

pub const Counters = struct {
    positions_awaiting_quorum: u64 = 0,
    rejected_by_explicit_vote: u64 = 0,
    rejected_by_delivery_loss: u64 = 0,
};

/// One consensus log `(host, index)`: the operation ring, the status ring, the
/// application cursors and the isolation/chain state authored by this log.
pub const Log = struct {
    ring: Ring(OpEntry),
    status: Ring(StatusSlot),

    /// Greatest position whose verdict is known. Positions at or below this
    /// one need not be contiguous; the envelope still follows the prefix.
    decided_head: u64 = 0,
    /// Greatest position applied to the state.
    applied_head: u64 = 0,
    /// The committed mutating position waiting for its successor's verdict.
    pending: ?u64 = null,
    /// Greatest position whose bit has been delivered in an envelope.
    last_covered: u64 = 0,

    registry: IsolationRegistry,
    chains: ChainMap,
    base: ?Base = null,
    base_seq: u128 = 0,
    counters: Counters = .{},

    pub const SlotRef = struct {
        pos: u64,
        slot: *StatusSlot,
    };

    /// The next client or internal mutation may take `head + N - 2`; the
    /// position at `head + N - 1` is the carrier reserve.
    pub fn canAccept(self: *const Log) bool {
        if (self.status.window() < 2) return false;
        return self.status.tail <= self.status.head + self.status.window() - 2;
    }

    /// Pushes one position on both rings and returns its fresh status slot.
    pub fn pushSlot(self: *Log) SlotRef {
        const pos = self.status.tail;
        const status = self.status.push();
        status.* = .{};
        const op = self.ring.push();
        op.* = .{};
        return .{ .pos = pos, .slot = status };
    }

    pub fn entry(self: *Log, pos: u64) *OpEntry {
        return self.ring.at(pos);
    }

    pub fn statusAt(self: *Log, pos: u64) *StatusSlot {
        return self.status.at(pos);
    }

    /// The contiguous resolved prefix at the status ring's head. `none` ends
    /// the prefix, so an undecided position never enters an envelope.
    pub fn envelopeCount(self: *const Log) u16 {
        var count: u64 = 0;
        const live = self.status.len();
        while (count < live) : (count += 1) {
            const pos = self.status.head + count;
            if (self.status.atConst(pos).status == .none) break;
        }
        return @intCast(count);
    }

    /// Writes the decision bits for the prefix and returns how many positions
    /// they cover. Bit 0 is `committed`, bit 1 is `rejected`.
    pub fn envelopeBits(self: *const Log, dst: []u8) u16 {
        const count = self.envelopeCount();
        const bytes = (@as(usize, count) + 7) / 8;
        std.debug.assert(dst.len >= bytes);
        @memset(dst[0..bytes], 0);

        var i: usize = 0;
        while (i < count) : (i += 1) {
            const pos = self.status.head + @as(u64, @intCast(i));
            if (self.status.atConst(pos).status == .committed) {
                dst[i / 8] |= @as(u8, 1) << @intCast(i % 8);
            }
        }
        return count;
    }

    /// A carrier with `count` decision bits has been written: the positions
    /// leave the status ring, and the last one is recorded as covered.
    pub fn cover(self: *Log, count: u16) void {
        if (count == 0) return;
        std.debug.assert(count <= self.status.len());
        self.last_covered = self.status.head + count - 1;
        self.status.head += count;
    }

    /// Records that the verdict at `pos` became terminal and advances the
    /// depth-one application queue as far as it allows.
    pub fn noteSolved(self: *Log, pos: u64) void {
        self.noteDecided(pos);
        self.advanceApplied();
    }

    /// Records a terminal verdict without moving the application queue. The
    /// driver applies records itself, because application changes data sets
    /// and frees operation buffers, neither of which this module can do.
    pub fn noteDecided(self: *Log, pos: u64) void {
        std.debug.assert(self.status.atConst(pos).status != .none);
        if (pos > self.decided_head) self.decided_head = pos;
    }

    /// Restarts the log's positions at one. Only the cursors and the slot
    /// arrays are reset; the callers free the operation buffers first.
    pub fn beginEpoch(self: *Log) void {
        self.ring.head = 1;
        self.ring.tail = 1;
        self.status.head = 1;
        self.status.tail = 1;
        self.decided_head = 0;
        self.applied_head = 0;
        self.pending = null;
        self.last_covered = 0;
        @memset(self.ring.slots, .{});
        @memset(self.status.slots, .{});
    }

    /// Applies every position the depth-one queue allows. A rejected position
    /// and a non-mutating record are applied as no-ops; a committed mutating
    /// record waits until the verdict of its successor is known. The operation
    /// ring frees the slot at apply time, the status ring at coverage time.
    pub fn advanceApplied(self: *Log) void {
        while (true) {
            const next = self.applied_head + 1;
            if (next >= self.status.tail) break;

            const slot = self.status.retainedAt(next) orelse break;
            if (slot.status == .none) {
                self.pending = null;
                break;
            }

            if (slot.status == .committed and self.entryAt(next).kind.mutatesState()) {
                const successor = next + 1;
                if (successor >= self.status.tail) {
                    self.pending = next;
                    break;
                }
                const successor_slot = self.status.retainedAt(successor) orelse {
                    self.pending = next;
                    break;
                };
                if (successor_slot.status == .none) {
                    self.pending = next;
                    break;
                }
            }

            self.applied_head = next;
            _ = self.ring.popFront();
            if (self.pending == next) self.pending = null;
        }
    }

    fn entryAt(self: *const Log, pos: u64) *const OpEntry {
        return self.ring.retainedAt(pos) orelse unreachable;
    }
};

/// One data set of one index thread: active sessions, their order list and the
/// sessions awaiting replay, ordered by `(retry_time, session_id)`. A thread
/// owns one of these per member of its index's replication group, indexed by
/// host_idx, its own at `cfg.host_index`.
pub const IndexState = struct {
    /// The data set's current state: a full `u128` in the layout of the
    /// sibling WAL design (`host_id: u8, index_id: u16, epoch_id: u40,
    /// index: u64`), whose `index: u64` slice is the op ordinal within the
    /// current epoch. Session ids are minted from it ("the session identifier
    /// becomes equal to the current state index"). Runtime-only, never part
    /// of the dump: the snapshot's file name carries the state. Moved only by
    /// the consensus driver.
    state: u128,

    /// The active sessions of this data set, keyed by the session's current
    /// id.
    sessions: SessionsMap,

    /// The sessions awaiting replay, one blob each.
    replay_queue: replay_queue.ReplayQueue,

    /// The order of sessions created in this data set, oldest first. Capture
    /// walks it; a session's slot is 0 when it is outside the list.
    order: OrderList,

    /// The greatest applied slice of every log, `F` entries. Snapshots dump it
    /// with the data set so a restore sees the same horizons.
    applied: []u128,

    /// The terminal slice of this data set's initial isolation, zero when it
    /// was never isolated. Slices of the isolated epoch above it are invalid
    /// and apply as no-ops; the epoch of `state` is the expected epoch.
    terminal: u128 = 0,
};

fn hashSessionId(id: u128) u64 {
    // The index slice only: valid because active sessions belong to the
    // current working epoch only, so the host/epoch prefix is constant within
    // one data set's map, and the op-index slice carries all the entropy.
    return verztable.hashInteger(@as(u64, @truncate(id)));
}

fn eqlSessionId(a: u128, b: u128) bool {
    // Full width: a hash that ignores the high bits must not let equality
    // ignore them.
    return a == b;
}

fn hashCompensatorName(name: []const u8) u64 {
    return verztable.wyhash(name);
}

fn eqlCompensatorName(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "session ids use index-slice hashing with full-width equality" {
    var sessions: [3]Session = undefined;
    var map = SessionsMap.init(std.testing.allocator);
    defer map.deinit();

    const a: u128 = 0x0000_0000_0000_0001_0000_0000_0000_0001;
    const b: u128 = 0x0000_0000_0000_0001_0000_0000_0000_0002;
    // Same low 64 bits as `a`, different high bits.
    const c: u128 = 0x0000_0000_0000_0002_0000_0000_0000_0001;

    try map.put(a, &sessions[0]);
    try map.put(b, &sessions[1]);
    try map.put(c, &sessions[2]);

    try std.testing.expectEqual(@as(usize, 3), map.count());
    try std.testing.expectEqual(&sessions[0], map.get(a).?);
    try std.testing.expectEqual(&sessions[1], map.get(b).?);
    try std.testing.expectEqual(&sessions[2], map.get(c).?);
    try std.testing.expect(map.get(0x0000_0000_0000_0002_0000_0000_0000_0002) == null);
}

test "compensator registry hashes by name bytes" {
    var registry = CompensatorMap.init(std.testing.allocator);
    defer registry.deinit();

    try registry.put("marker", .{
        .name = "marker",
        .id = 1,
        .addrs = &.{.{ .host = "10.0.0.1", .port = 20301 }},
        .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
        .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
        .backpressure = .respect_red,
    });
    try registry.put("viper", .{
        .name = "viper",
        .id = 2,
        .addrs = &.{.{ .host = "10.0.0.2", .port = 20302 }},
        .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
        .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
        .backpressure = .ignore_red,
    });

    try std.testing.expect(registry.contains("marker"));
    try std.testing.expect(registry.contains("viper"));
    try std.testing.expect(!registry.contains("hermes"));
    try std.testing.expect(!registry.contains("Mark"));
}

test "the digest covers the topology and nothing else" {
    const first = CompensatorEndpoint{
        .name = "alpha",
        .id = 1,
        .addrs = &.{
            .{ .host = "10.0.0.1", .port = 20301 },
            .{ .host = "10.0.0.2", .port = 20301 },
        },
        .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
        .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
        .backpressure = .respect_red,
    };
    const base = digestCompensators(&.{first});

    // Policy and backpressure shape no slot and no number.
    var tuned = first;
    tuned.yellow = .{ .cpu = 0.1, .io = 0.2, .mem = 0.3 };
    tuned.backpressure = .ignore_red;
    try std.testing.expectEqualSlices(u8, &base, &digestCompensators(&.{tuned}));

    // The declared address order is the `addr_idx`, so it is part of the
    // registry.
    var reordered = first;
    reordered.addrs = &.{
        first.addrs[1],
        first.addrs[0],
    };
    try std.testing.expect(!std.mem.eql(u8, &base, &digestCompensators(&.{reordered})));

    // A different name is a different registry.
    var renamed = first;
    renamed.name = "beta";
    try std.testing.expect(!std.mem.eql(u8, &base, &digestCompensators(&.{renamed})));
}

const ConsensusFixture = struct {
    const capacity = 16;

    op_slots: [capacity]OpEntry = undefined,
    status_slots: [capacity]StatusSlot = undefined,
    log: Log = undefined,

    fn init(self: *ConsensusFixture) !void {
        for (&self.status_slots) |*slot| slot.* = .{};
        self.log = .{
            .ring = try Ring(OpEntry).init(&self.op_slots, 1),
            .status = try Ring(StatusSlot).init(&self.status_slots, 1),
            .registry = IsolationRegistry.init(std.testing.allocator),
            .chains = ChainMap.init(std.testing.allocator),
        };
    }

    fn deinit(self: *ConsensusFixture) void {
        self.log.registry.deinit();
        self.log.chains.deinit();
    }
};

test "ring keeps tail minus head at most N" {
    var fixture: ConsensusFixture = .{};
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.log;
    const window = log.status.window();
    try std.testing.expectEqual(@as(u64, 15), window);

    var i: u64 = 0;
    while (i < window - 1) : (i += 1) {
        try std.testing.expect(log.canAccept());
        _ = log.pushSlot();
    }
    try std.testing.expectEqual(window - 1, log.status.len());
    try std.testing.expect(!log.canAccept());

    // The carrier reserve takes the last slot without widening the window.
    _ = log.pushSlot();
    try std.testing.expectEqual(window, log.status.len());
    try std.testing.expect(!log.canAccept());
}

test "a bit is set once" {
    var slot: StatusSlot = .{};
    slot.notePlaced(2, 3);
    slot.confirm(1, 3);
    slot.confirm(1, 3);
    try std.testing.expectEqual(@as(u16, 1), slot.votes());
    try std.testing.expectEqual(OpStatus.none, slot.status);

    slot.confirm(2, 3);
    try std.testing.expectEqual(@as(u16, 2), slot.votes());
    try std.testing.expectEqual(OpStatus.committed, slot.status);
}

test "hopes never shrinks on a repeated send" {
    var slot: StatusSlot = .{};
    slot.notePlaced(2, 3);
    slot.noteSendDone();
    slot.noteSendDone();
    try std.testing.expectEqual(@as(u16, 2), slot.hopes);

    slot.loseTask(1, 3);
    try std.testing.expectEqual(@as(u16, 1), slot.hopes);
    slot.loseTask(1, 3);
    try std.testing.expectEqual(@as(u16, 0), slot.hopes);
    try std.testing.expectEqual(OpStatus.rejected, slot.status);
}

test "none never enters an envelope" {
    var fixture: ConsensusFixture = .{};
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.log;
    const first = log.pushSlot();
    _ = log.pushSlot();
    const third = log.pushSlot();

    log.statusAt(first.pos).decide(.committed);
    log.noteSolved(first.pos);
    log.statusAt(third.pos).decide(.rejected);
    log.noteSolved(third.pos);

    try std.testing.expectEqual(@as(u16, 1), log.envelopeCount());

    var bits = [_]u8{ 0xAA, 0xAA };
    try std.testing.expectEqual(@as(u16, 1), log.envelopeBits(&bits));
    try std.testing.expectEqual(@as(u8, 1), bits[0]);
    try std.testing.expectEqual(@as(u8, 0xAA), bits[1]);

    log.cover(1);
    try std.testing.expectEqual(@as(u16, 0), log.envelopeCount());
    try std.testing.expectEqual(@as(u64, 1), log.applied_head);
}

const ReferenceSlot = struct {
    status: OpStatus = .none,
    confirmed: u256 = 0,
    hopes: u16 = 0,
    mutating: bool = false,
};

/// The array-scanning model of the ring arithmetic. It shares no code with
/// `Log`; the random script below compares the two step by step.
const Reference = struct {
    slots: [1024]ReferenceSlot = @splat(.{}),
    head: u64 = 1,
    tail: u64 = 1,
    applied: u64 = 0,
    decided: u64 = 0,
    pending: ?u64 = null,
    last_covered: u64 = 0,
    q: u16,
    window: u64,

    fn settle(self: *Reference, pos: u64) void {
        const slot = &self.slots[pos];
        if (slot.status != .none) return;
        const votes: u16 = @intCast(@popCount(slot.confirmed));
        if (1 + votes >= self.q) {
            slot.status = .committed;
        } else if (1 + votes + slot.hopes < self.q) {
            slot.status = .rejected;
        }
    }

    fn noteSolved(self: *Reference, pos: u64) void {
        if (pos > self.decided) self.decided = pos;
        self.advance();
    }

    fn advance(self: *Reference) void {
        while (true) {
            const next = self.applied + 1;
            if (next >= self.tail) break;

            const slot = &self.slots[next];
            if (slot.status == .none) {
                self.pending = null;
                break;
            }

            if (slot.status == .committed and slot.mutating) {
                const successor = next + 1;
                if (successor >= self.tail or self.slots[successor].status == .none) {
                    self.pending = next;
                    break;
                }
            }

            self.applied = next;
            if (self.pending == next) self.pending = null;
        }
    }

    fn resolvedPrefix(self: *const Reference) u16 {
        var count: u64 = 0;
        while (self.head + count < self.tail) : (count += 1) {
            if (self.slots[self.head + count].status == .none) break;
        }
        return @intCast(count);
    }
};

test "random accept vote and loss scripts match the reference model" {
    var fixture: ConsensusFixture = .{};
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.log;
    const q: u16 = 2; // F = 3: owner plus one mirror.
    var model = Reference{ .q = q, .window = log.status.window() };

    var prng = std.Random.DefaultPrng.init(0x5EED_C0DE_1234_5678);
    const random = prng.random();

    const steps = 500;
    var step: usize = 0;
    while (step < steps) : (step += 1) {
        switch (random.uintLessThan(u8, 7)) {
            0, 1 => {
                if (log.status.len() >= log.status.window()) continue;
                if (!log.canAccept()) continue;

                try std.testing.expect(model.tail <= model.head + model.window - 2);
                try std.testing.expectEqual(model.tail, log.status.tail);

                const pos = model.tail;
                const mutating = random.boolean();
                const placed = random.uintLessThan(u16, 3);

                const pushed = log.pushSlot();
                try std.testing.expectEqual(pos, pushed.pos);
                log.entry(pos).kind = if (mutating) .append else .nop;
                pushed.slot.notePlaced(placed, q);

                model.slots[pos] = .{ .mutating = mutating, .hopes = placed };
                model.tail += 1;
                model.settle(pos);
                if (pushed.slot.status != .none) {
                    log.noteSolved(pos);
                    model.noteSolved(pos);
                }
            },
            2, 3 => {
                const live = model.tail - model.head;
                if (live == 0) continue;
                const pos = model.head + random.uintLessThan(u64, live);
                if (model.slots[pos].status != .none) continue;

                const host: u8 = 1 + random.uintLessThan(u8, 2);
                log.statusAt(pos).confirm(host, q);
                if (log.statusAt(pos).status != .none) log.noteSolved(pos);

                model.slots[pos].confirmed |= mirrorBit(host);
                model.settle(pos);
                if (model.slots[pos].status != .none) model.noteSolved(pos);
            },
            4 => {
                const live = model.tail - model.head;
                if (live == 0) continue;
                const pos = model.head + random.uintLessThan(u64, live);
                if (model.slots[pos].status != .none) continue;

                const host: u8 = 1 + random.uintLessThan(u8, 2);
                log.statusAt(pos).loseTask(host, q);
                if (log.statusAt(pos).status != .none) log.noteSolved(pos);

                const slot = &model.slots[pos];
                if ((slot.confirmed & mirrorBit(host)) == 0 and slot.hopes > 0) {
                    slot.hopes -= 1;
                    model.settle(pos);
                    if (slot.status != .none) model.noteSolved(pos);
                }
            },
            5 => {
                log.advanceApplied();
                model.advance();

                const count = log.envelopeCount();
                try std.testing.expectEqual(model.resolvedPrefix(), count);
                if (count == 0) continue;

                var bits = [_]u8{ 0xAA, 0xAA, 0xAA };
                try std.testing.expectEqual(count, log.envelopeBits(&bits));

                var i: u16 = 0;
                while (i < count) : (i += 1) {
                    const want: u8 = if (model.slots[model.head + i].status == .committed) 1 else 0;
                    const got: u8 = (bits[i / 8] >> @intCast(i % 8)) & 1;
                    try std.testing.expectEqual(want, got);
                }

                log.cover(count);
                model.last_covered = model.head + count - 1;
                model.head += count;
            },
            else => {
                log.advanceApplied();
                model.advance();
            },
        }

        try std.testing.expectEqual(model.tail, log.status.tail);
        try std.testing.expectEqual(model.head, log.status.head);
        try std.testing.expectEqual(model.applied, log.applied_head);
        try std.testing.expectEqual(model.decided, log.decided_head);
        try std.testing.expectEqual(model.pending, log.pending);
        try std.testing.expectEqual(model.last_covered, log.last_covered);
        try std.testing.expect(log.status.len() <= log.status.window());
        try std.testing.expectEqual(model.resolvedPrefix(), log.envelopeCount());
        if (model.last_covered != 0) {
            try std.testing.expect(model.applied + 1 >= model.last_covered);
        }

        var pos = model.head;
        while (pos < model.tail) : (pos += 1) {
            const want = model.slots[pos];
            const got = log.status.atConst(pos);
            try std.testing.expectEqual(want.status, got.status);
            try std.testing.expectEqual(want.hopes, got.hopes);
            try std.testing.expectEqual(want.confirmed, got.confirmed);

            const entry = log.ring.retainedAt(pos).?;
            try std.testing.expectEqual(want.mutating, entry.kind.mutatesState());
        }
    }
}

test "state ids split into host, index, epoch and slice fields" {
    const host: u128 = 1;
    const index_id: u128 = 2;
    const epoch: u128 = 3;
    const slice: u128 = 5;
    const id = (host << 120) | (index_id << 104) | (epoch << 64) | slice;

    try std.testing.expectEqual(@as(u32, 3), epochOf(id));
    try std.testing.expectEqual(@as(u64, 5), sliceOf(id));
    try std.testing.expectEqual(@as(u16, 2), indexIdOf(id));

    const next = atEpochStart(id, 4);
    try std.testing.expectEqual(@as(u32, 4), epochOf(next));
    try std.testing.expectEqual(@as(u64, 0), sliceOf(next));
    try std.testing.expectEqual(host, next >> 120);
    try std.testing.expectEqual(index_id, (next >> 104) & 0xFFFF);
    try std.testing.expect(next > id);
}

test "beginEpoch restarts the cursors and clears the slots" {
    var fixture: ConsensusFixture = .{};
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.log;
    const first = log.pushSlot();
    first.slot.decide(.committed);
    log.noteDecided(first.pos);
    log.entry(first.pos).body = &.{};

    log.beginEpoch();

    try std.testing.expectEqual(@as(u64, 1), log.status.head);
    try std.testing.expectEqual(@as(u64, 1), log.status.tail);
    try std.testing.expectEqual(@as(u64, 0), log.decided_head);
    try std.testing.expectEqual(@as(u64, 0), log.applied_head);
    try std.testing.expectEqual(@as(?u64, null), log.pending);
    try std.testing.expectEqual(@as(u64, 0), log.last_covered);
    const slot = 1 & log.status.mask;
    try std.testing.expectEqual(OpStatus.none, log.status.slots[@intCast(slot)].status);
    try std.testing.expectEqual(LogOpTag.nop, log.ring.slots[@intCast(slot)].kind);
}
