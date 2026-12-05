//! Resource management: the shared state every thread of the shard is built
//! on, and the single entry point working threads start from.
//!
//! `Controller` owns everything that is not thread-local: the array of rings,
//! the cross-thread task slots, the ring factory,
//! the init ring, the thread handles and every descriptor or mapping the shard
//! holds. Descriptor ownership transitions live on `resources_handle.zig`;
//! this file wraps them in resource methods, so logic files acquire and
//! release resources only through the controller. A working thread starts in
//! `runThread`, which derives the thread's role from the rolling counter,
//! creates the thread-local ring and logger and dispatches into `front.zig`,
//! `index.zig` or `elephant.zig` according to that role. The role stays on the
//! thread's stack: nothing else reads it back. A counter value that disagrees
//! with the launch order is fatal.
//!
//! A role's `ring_idx` is the thread's slot in every per-thread shared array:
//! the rings and the payloads of the cross-thread reports. "Thread index" is
//! never used as a separate term.
//!
//! The two-phase startup contract is documented in
//! docs/startup-en-reworked.md: initialization publishes and reports, and only
//! the init thread's `START_WORK` broadcast moves any thread into its working
//! loop.

const std = @import("std");
const posix = std.posix;
const binary = @import("binary.zig");
const config = @import("config.zig");
const zigring = @import("zigring");
const cross_slots = @import("cross_task_slots.zig");
const cross_task = @import("cross_task.zig");
const logging = @import("logging.zig");
const blog = @import("blog");
const barrier = @import("barrier.zig");
const slots = @import("slots.zig");
const messages = @import("messages.zig");
const state = @import("state.zig");
const replay_queue = @import("replay_queue.zig");
const timing_wheel = @import("timing_wheel.zig");
const wal = @import("wal.zig");
const cluster_transport = @import("cluster_transport.zig");
const client_protocol = @import("client_protocol.zig");
const res_handle = @import("resources_handle.zig");

/// Where one snapshot procedure's job stands, as the index thread left it.
///
/// `create_sent` is set by the mint; `dump_sent` after the handler pass
/// re-dispatches the dump; `close_sent` and `cleanup_sent` by the terminal
/// dispatches (designs/SNAPSHOTS.md §3, §8).
pub const SnapshotPhase = enum { create_sent, dump_sent, close_sent, cleanup_sent };

/// One snapshot procedure's job: the handle that travels in messages and the
/// state the elephant threads act on (designs/SNAPSHOTS.md §2.1).
///
/// Heap on the controller's allocator, freed by the terminal elephant through
/// `Controller.releaseSnapshotJob`. `clone` is valid from the handler pass
/// until the dump, and reading it before the clone or after the dump's arena
/// reset is a bug. `fd` and `old_fd` are empty when not held: whoever hands a
/// descriptor over empties its field, and whoever closes one does the same.
pub const SnapshotJob = struct {
    /// Owns the clone until the dump resets it; also owns any dump bytes the
    /// elephant appends.
    arena: std.heap.ArenaAllocator,
    clone: state.IndexState,
    /// The consensus sections cloned beside the data set: the registry and
    /// chain history of the job's own log, and every log's last `Base`.
    log: state.LogPersisted = .{},
    host_idx: u8,
    index_idx: u16,
    /// The requesting index ring: replies land there.
    ring_idx: u16,
    /// `X`, the pair's state at the first dispatch, fixed for the whole
    /// procedure and carried by both file names.
    tag: u128,
    /// The snapshot slot, which is also the procedure's temp ring.
    k: u32,
    phase: SnapshotPhase,
    /// The new WAL descriptor; empty when not held.
    fd: res_handle.FileHandle = .{},
    /// The old WAL descriptor from the swap; empty when not held.
    old_fd: res_handle.FileHandle = .{},
    /// The new WAL path, heap on the controller's allocator.
    wal_path: [:0]u8,
    /// The snapshot path, heap on the controller's allocator.
    snapshot_path: [:0]u8,
};

/// One index thread's link storage: a slot per host of the replication group,
/// the own slot never used (designs/CONSENSUS-TOPOLOGY-AND-TRANSPORT.md §2).
///
/// Nothing is allocated before a link exists: an entry is created on the first
/// promotion of that link, through the controller's allocator, and lives until
/// `deinit` runs after every thread has stopped. A connection replacement
/// resets the existing entry instead of allocating a new one, so the table
/// holds one entry per peer host for the life of the process.
pub const LinkTable = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    /// The link geometry every entry is built from. Copied from the config,
    /// whose strings and slices outlive the controller.
    cluster: config.Cluster,
    /// The own host's slot, which never gets an entry.
    own: u8,
    /// One slot per host of the group, all null until a promotion.
    entries: []?*cluster_transport.LinkEntry,

    pub fn init(
        self: *Self,
        allocator: std.mem.Allocator,
        cfg: *const config.Config,
    ) !void {
        const cluster = cfg.cluster orelse return error.NoCluster;
        const entries = try allocator.alloc(?*cluster_transport.LinkEntry, cfg.wal.hosts());
        @memset(entries, null);
        self.* = .{
            .allocator = allocator,
            .cluster = cluster,
            .own = @intCast(cfg.host_index),
            .entries = entries,
        };
    }

    /// Releases every entry and closes the descriptor of one that was still
    /// held: only a failed shutdown leaves one open, exactly like a live WAL
    /// writer. A candidate the switch predicate never resolved is a descriptor
    /// the entry still owns, so it is closed here too.
    pub fn deinit(self: *Self) void {
        for (self.entries) |maybe| {
            const entry = maybe orelse continue;
            _ = res_handle.close(&entry.fd);
            _ = res_handle.close(&entry.candidate_fd);
            entry.deinit();
            self.allocator.destroy(entry);
        }
        self.allocator.free(self.entries);
    }

    /// The installed entry for `host_idx`, or null when that link was never
    /// promoted. The own slot never has one.
    pub fn get(self: *Self, host_idx: u8) ?*cluster_transport.LinkEntry {
        if (host_idx == self.own or host_idx >= self.entries.len) return null;
        return self.entries[host_idx];
    }

    /// The entry for `host_idx`, allocated on the first promotion of that link.
    /// Later calls return the same entry.
    pub fn acquire(self: *Self, host_idx: u8, index_idx: u16) !*cluster_transport.LinkEntry {
        if (host_idx == self.own or host_idx >= self.entries.len) {
            return error.InvalidPeerHost;
        }
        if (self.entries[host_idx]) |entry| return entry;

        const entry = try self.allocator.create(cluster_transport.LinkEntry);
        errdefer self.allocator.destroy(entry);
        try entry.init(
            self.allocator,
            host_idx,
            index_idx,
            self.cluster.reorder_window,
            self.cluster.inflight_frames,
        );
        self.entries[host_idx] = entry;
        return entry;
    }
};

/// The parsed peer table: `cfg.wal.hosts()` four-byte IPv4 addresses indexed by
/// `host_idx`, the own slot all zeroes. `localhost` folds to loopback exactly
/// as the client listener does, and config validation has already proved every
/// other entry parses.
fn parsePeerAddresses(cluster: config.Cluster, own: u16, addrs: [][4]u8) !void {
    for (addrs, 0..) |*addr, idx| {
        addr.* = @splat(0);
        if (idx == own) continue;
        const text = cluster.peers[idx];
        const ip = if (std.mem.eql(u8, text, "localhost"))
            std.Io.net.Ip4Address.loopback(0)
        else
            try std.Io.net.Ip4Address.parse(text, 0);
        addr.* = ip.bytes;
    }
}

/// Why the process thread left its park.
pub const StopCause = union(enum) {
    /// A stop signal arrived; `signo` is its number.
    signal: u32,
    /// An elephant requested the process stop; the value is the sender's ring
    /// index, the operator's breadcrumb beside the elephant's own log entry.
    process_stop: u16,
};

/// The process thread's stop plumbing: the signal mask it installed and the
/// descriptor that turns blocked stop signals into readable events.
///
/// `mask` is the mask in effect before `openStopGuard`; it is restored by
/// `closeStopGuard`, which the owner calls once every worker has stopped.
pub const StopGuard = struct {
    /// The mask to restore on close.
    mask: posix.sigset_t,
    /// The `signalfd` fed by the blocked stop signals.
    signal_fd: res_handle.OwnedFd,
};

/// A value padded to a whole cache line, so neighbouring flags of one array
/// never share a line and one index's update does not invalidate another's
/// (designs/front-singleton-impl.md §6).
pub fn Padded(comptime T: type) type {
    return struct {
        value: T align(std.atomic.cache_line),
    };
}

/// The bytes one client frame and its length prefix need: the frame cap plus
/// the two-byte prefix a socket read carries along with it.
pub const client_frame_stride: usize = client_protocol.FRAME_CAP + client_protocol.FRAME_PREFIX;

/// One live client connection of an index: the socket in a slot of the ring's
/// fixed-file table, the name it declared and the two buffers its frames travel
/// through.
///
/// The record owns no memory of its own: `recv` and `send` are borrowed slices
/// of the controller's buffer slab, assigned once when the pool is built. A
/// slot that is not `live` and not `closing` is free for the next connection.
pub const ClientConn = struct {
    const Self = @This();

    /// The load class the connection's last `Busy` put it in (§8.2).
    pub const Level = enum(u8) { green, yellow, red };

    /// Whether the slot carries a connection the index still talks to.
    live: bool = false,
    /// Set from the first close step to the completion of the close-direct
    /// operation, so no new connection takes the slot before the kernel is
    /// done with it.
    closing: bool = false,
    /// Bumped on every acquisition of the slot. A session answer names the
    /// generation it was queued for, so a slot reused by a new connection never
    /// receives the answer meant for the one before it.
    generation: u32 = 0,
    fd: res_handle.SocketHandle = .{},
    /// The slot of the ring's fixed-file table the socket is registered in.
    /// Also the connection's index in the pool, which makes the two agree.
    slot: u16 = 0,
    /// The name the connection declared, `0` when it declared none.
    compensator_id: u16 = 0,
    /// The address of the name's `conns` list this connection was dialed at.
    /// Null for a connection that arrived through the direct greeting: its own
    /// address is an ephemeral port and claims no `addr_idx`.
    addr_idx: ?u8 = null,
    /// The metrics of the last `Busy`, the override it carried and the moment
    /// it landed; together they answer `levelAt`.
    metrics: client_protocol.Metrics = .{},
    busy_ns: u64 = 0,
    /// How long the connection tolerates silence before `Ping`, and how often
    /// the client refreshes its pulses. Both were settled by the greeting.
    ping_timeout_s: u16 = 0,
    pulse_refresh_ms: u16 = 0,
    /// The moment of the last valid frame and whether a `Ping` is out without
    /// its `CommitPing`.
    last_frame_ns: u64 = 0,
    ping_sent: bool = false,
    /// The receive and send buffers, borrowed from the controller's slab.
    recv: []u8 = &.{},
    send: []u8 = &.{},
    /// How many received bytes are buffered, how many of them a served frame
    /// has already consumed, and how many bytes of the one outbound frame are
    /// waiting for their completion (zero: nothing queued).
    ///
    /// The consumed prefix is not moved to the front while a receive is armed
    /// past it: that receive points into `recv[filled..]`, and shifting the
    /// bytes under it would replay the prefix and lose the frame that landed.
    filled: usize = 0,
    recv_pos: usize = 0,
    send_len: usize = 0,
    /// The one operation in flight of each direction.
    recv_task: ?u64 = null,
    send_task: ?u64 = null,
    /// Set by a diagnostic frame: the connection closes once the send lands.
    close_after_send: bool = false,

    /// The load class now: `force` overrides the metrics until the next
    /// `Busy`, a stale `Busy` is green, and a connection without a name is
    /// green because nothing depends on its level.
    pub fn levelAt(
        self: *const Self,
        cfg: *const config.Config,
        yellow: state.Thresholds,
        red: state.Thresholds,
        now_ns: u64,
    ) Level {
        if (self.compensator_id == 0) return .green;
        switch (self.metrics.force) {
            .green => return .green,
            .yellow => return .yellow,
            .red => return .red,
            .none => {},
        }
        const stale_ns: u64 = @intCast(cfg.compensator_metrics_stale.value());
        if (now_ns -| self.busy_ns >= stale_ns) return .green;
        if (self.metrics.cpu >= red.cpu or self.metrics.io >= red.io or
            self.metrics.mem >= red.mem) return .red;
        if (self.metrics.cpu >= yellow.cpu or self.metrics.io >= yellow.io or
            self.metrics.mem >= yellow.mem) return .yellow;
        return .green;
    }

    /// Returns the slot to its unclaimed shape, keeping what was assigned once:
    /// the table slot, the two buffer borrows and the generation counter.
    fn clear(self: *Self) void {
        self.* = .{
            .slot = self.slot,
            .recv = self.recv,
            .send = self.send,
            .generation = self.generation,
        };
    }
};

/// The dial the index asked the front for and the link it has not seen yet: the
/// link slot carries no address number, so the pair has to be remembered by the
/// side that chose it.
pub const PendingDial = struct {
    compensator_id: u16,
    addr_idx: u8,
};

/// A session operation the author has recorded and whose outcome has not come
/// back from the applying half yet (§9). The slot number and the generation
/// name the connection that waits for the answer; `position` and `host` name
/// the record it waits on.
pub const PendingOp = struct {
    host: u8 = 0,
    position: u64 = 0,
    generation: u32 = 0,
    conn_idx: u16 = 0,
    op: client_protocol.Op = .ping,
    session_id: u128 = 0,
    correlation_id: u64 = 0,
};

/// One compensation delivery attempt: the session it drains, the connection it
/// rides and how far the compensator confirmed (§10 of the design).
///
/// The record owns no memory. `confirmed` and `sent` are frame sequences: `0`
/// is the head frame, `n` a continuation, and `no_frame` means "nothing yet".
/// `ack_due_ns` is an absolute `monotonicNs` deadline: the ticker that reads it
/// and the send that arms it live on the same thread, so no clock ever has to be
/// shared.
pub const Delivery = struct {
    /// The sequence of a frame that has neither been sent nor confirmed.
    pub const no_frame: u64 = std.math.maxInt(u64);

    /// Where the attempt stands. Only `pending`, `riding` and `failed` are
    /// ever stored: a finished attempt is dropped.
    pub const Stage = enum(u8) {
        /// The session is waiting for a usable connection of its name.
        pending,
        /// The attempt rides a connection and may send more frames.
        riding,
        /// The attempt broke and owes its session a `park` or a `close`.
        failed,
    };

    session_id: u128 = 0,
    stage: Stage = .pending,
    /// The connection the attempt rides, and its generation: a slot reused by
    /// a later connection cannot receive this attempt's frames.
    conn_idx: u16 = 0,
    generation: u32 = 0,
    /// The last frame handed to the connection.
    sent: u64 = no_frame,
    /// The greatest frame sequence the compensator confirmed cumulatively.
    confirmed: ?u64 = null,
    /// Resends of the unconfirmed prefix without any progress.
    retransmits: u8 = 0,
    /// The deadline of the pending acknowledgement, `0` when none is pending.
    ack_due_ns: u64 = 0,
    /// Whether the head frame left the socket. Only then is a broken attempt an
    /// attempt that started, which is what `park.bump` reports (§6.4).
    started: bool = false,
};

/// One answer an applied session record owes its connection: the operation it
/// answers, the session it settled and the refusal when the apply rejected it.
pub const Answer = struct {
    generation: u32 = 0,
    conn_idx: u16 = 0,
    op: client_protocol.Op = .ping,
    session_id: u128 = 0,
    correlation_id: u64 = 0,
    err: ?client_protocol.Code = null,
};

/// One index's client connections: a dense table of slots plus the stack of the
/// free ones. The slot number is also the fixed-file table index, so the two
/// never have to be mapped into each other.
pub const ClientPool = struct {
    const Self = @This();

    conns: []ClientConn,
    /// The two buffers per slot, owned by the pool so a connection's borrows
    /// outlive it.
    bufs: []u8,
    /// `free[0..free_len]` are the slots a new connection may take; a released
    /// slot is pushed back.
    free: []u16,
    free_len: usize,
    /// The dials this index requested and has not resolved yet, in request
    /// order.
    pending: []PendingDial,
    pending_len: usize,
    /// The session operations waiting for their record to apply, and the
    /// answers the applied ones owe. Both live on the pool because they belong
    /// to one index thread's connections; no map, no allocation, linear over at
    /// most `max_answers` entries.
    pending_ops: [max_answers]PendingOp = @splat(.{}),
    pending_ops_len: usize = 0,
    answers: [max_answers]Answer = @splat(.{}),
    answer_head: usize = 0,
    answer_len: usize = 0,
    /// The compensations this index is delivering right now: at most
    /// `max_deliveries` sessions, found by a linear pass. A full list drops the
    /// attempt that needs the slot; its session stays active and the pulse
    /// wheel parks it, so nothing is lost silently.
    deliveries: [max_deliveries]Delivery = @splat(.{}),
    delivery_len: usize = 0,

    /// The bound on the delivery list: one attempt per session, and one index
    /// cannot have more compensable sessions than its own pool has connections
    /// to serve them.
    pub const max_deliveries: usize = 256;

    /// The bound on both queues. One connection may have one operation in
    /// flight per session and the log window is far smaller than this, so the
    /// bound is a guard against a leak, not a throughput limit.
    pub const max_answers: usize = 64;

    /// Builds the pool over the storage the controller allocated for it:
    /// `conns.len` slots, the same number of free-stack entries and pending
    /// dials, and two strides of buffer per slot.
    pub fn init(self: *Self, conns: []ClientConn, free: []u16, pending: []PendingDial, bufs: []u8) void {
        self.* = .{
            .conns = conns,
            .bufs = bufs,
            .free = free,
            .free_len = conns.len,
            .pending = pending,
            .pending_len = 0,
        };
        for (conns, 0..) |*conn, slot| {
            const base = slot * 2 * client_frame_stride;
            conn.* = .{
                .slot = @intCast(slot),
                .recv = bufs[base..][0..client_frame_stride],
                .send = bufs[base + client_frame_stride ..][0..client_frame_stride],
            };
        }
        // The stack is filled so that slot zero is taken first, which keeps the
        // pool's numbering stable across runs.
        for (free, 0..) |*slot, idx| slot.* = @intCast(idx);
    }

    /// Takes the next free slot, or null when the pool is full. The slot's
    /// generation moves, so answers queued for its previous occupant are
    /// recognisably stale.
    pub fn acquire(self: *Self) ?u16 {
        if (self.free_len == 0) return null;
        self.free_len -= 1;
        const slot = self.free[self.free_len];
        if (self.at(slot)) |conn| conn.generation +%= 1;
        return slot;
    }

    /// Returns a slot to the stack. Callers must have closed the socket and the
    /// table slot first.
    pub fn release(self: *Self, slot: u16) void {
        const conn = self.at(slot) orelse return;
        conn.clear();
        self.free[self.free_len] = slot;
        self.free_len += 1;
    }

    /// The connection in `slot`, or null when the number is outside the pool.
    pub fn at(self: *Self, slot: u16) ?*ClientConn {
        if (slot >= self.conns.len) return null;
        return &self.conns[slot];
    }

    /// The first connection of `compensator_id` dialed at `addr_idx`, or null
    /// when the address is unclaimed. A connection on its way out still holds
    /// the address: the kernel has not released the file yet.
    pub fn findKey(self: *Self, compensator_id: u16, addr_idx: u8) ?u16 {
        for (self.conns, 0..) |*conn, slot| {
            if (!conn.live and !conn.closing) continue;
            if (conn.compensator_id != compensator_id) continue;
            if (conn.addr_idx != addr_idx) continue;
            return @intCast(slot);
        }
        return null;
    }

    /// Remembers one requested dial. A full list drops the request, exactly
    /// like a full front table: the ticker asks again after its next delay.
    pub fn notePending(self: *Self, compensator_id: u16, addr_idx: u8) void {
        if (self.pending_len >= self.pending.len) return;
        self.pending[self.pending_len] = .{ .compensator_id = compensator_id, .addr_idx = addr_idx };
        self.pending_len += 1;
    }

    /// Takes the oldest outstanding request of `compensator_id`: the link slot
    /// carries no address number, so the request remembers it.
    pub fn takePending(self: *Self, compensator_id: u16) ?u8 {
        for (self.pending[0..self.pending_len], 0..) |pending, idx| {
            if (pending.compensator_id != compensator_id) continue;
            const addr_idx = pending.addr_idx;
            self.removePending(idx);
            return addr_idx;
        }
        return null;
    }

    /// Drops one request because its dial failed.
    pub fn dropPending(self: *Self, compensator_id: u16, addr_idx: u8) void {
        for (self.pending[0..self.pending_len], 0..) |pending, idx| {
            if (pending.compensator_id != compensator_id) continue;
            if (pending.addr_idx != addr_idx) continue;
            self.removePending(idx);
            return;
        }
    }

    /// Remembers one recorded session operation, keyed by the log position and
    /// host of its record: a create carries no session id before it applies, so
    /// the position is the only name the receive path and the apply path share
    /// (§9).
    pub fn notePendingOp(self: *Self, entry: PendingOp) void {
        if (self.pending_ops_len == self.pending_ops.len) {
            // A full list means an answer will be lost, not that the record is
            // refused: the oldest entry goes and the connection waits forever.
            _ = self.takePendingOp(self.pending_ops[0].host, self.pending_ops[0].position);
        }
        self.pending_ops[self.pending_ops_len] = entry;
        self.pending_ops_len += 1;
    }

    /// Takes the entry of one record, or null when the record belongs to a log
    /// this index does not answer for.
    pub fn takePendingOp(self: *Self, host: u8, position: u64) ?PendingOp {
        for (self.pending_ops[0..self.pending_ops_len], 0..) |entry, idx| {
            if (entry.host != host or entry.position != position) continue;
            const found = entry;
            var k = idx;
            while (k + 1 < self.pending_ops_len) : (k += 1) self.pending_ops[k] = self.pending_ops[k + 1];
            self.pending_ops_len -= 1;
            return found;
        }
        return null;
    }

    /// Queues one answer for its connection. A full queue drops its oldest
    /// answer: the client sees no answer and its own timeout is the signal.
    pub fn pushAnswer(self: *Self, answer: Answer) void {
        if (self.answer_len == self.answers.len) self.dropAnswer();
        const slot = (self.answer_head + self.answer_len) % self.answers.len;
        self.answers[slot] = answer;
        self.answer_len += 1;
    }

    /// The oldest queued answer, still owned by the pool.
    pub fn peekAnswer(self: *Self) ?*Answer {
        if (self.answer_len == 0) return null;
        return &self.answers[self.answer_head];
    }

    /// Releases the oldest queued answer: sent, or dropped for a slot that no
    /// longer holds its connection.
    pub fn dropAnswer(self: *Self) void {
        if (self.answer_len == 0) return;
        self.answer_head = (self.answer_head + 1) % self.answers.len;
        self.answer_len -= 1;
    }

    /// Starts one delivery attempt for `session_id`. A session already being
    /// delivered keeps the attempt it has: a repeated `compensate` cannot open
    /// a second one, and the frames already in flight stay meaningful.
    pub fn addDelivery(self: *Self, session_id: u128) ?*Delivery {
        if (self.findDelivery(session_id)) |existing| return existing;
        if (self.delivery_len == self.deliveries.len) return null;
        const delivery = &self.deliveries[self.delivery_len];
        delivery.* = .{ .session_id = session_id };
        self.delivery_len += 1;
        return delivery;
    }

    /// The position of `session_id`'s attempt in the delivery list.
    pub fn deliveryIndexOf(self: *Self, session_id: u128) ?usize {
        for (self.deliveries[0..self.delivery_len], 0..) |*delivery, idx| {
            if (delivery.session_id == session_id) return idx;
        }
        return null;
    }

    /// The attempt of `session_id`, or null when the session is not being
    /// delivered.
    pub fn findDelivery(self: *Self, session_id: u128) ?*Delivery {
        const idx = self.deliveryIndexOf(session_id) orelse return null;
        return &self.deliveries[idx];
    }

    /// The attempt in position `idx` of the list, or null past its end.
    pub fn deliveryAt(self: *Self, idx: usize) ?*Delivery {
        if (idx >= self.delivery_len) return null;
        return &self.deliveries[idx];
    }

    /// Drops the attempt in position `idx`, keeping the list compact.
    pub fn removeDelivery(self: *Self, idx: usize) void {
        if (idx >= self.delivery_len) return;
        var k = idx;
        while (k + 1 < self.delivery_len) : (k += 1) self.deliveries[k] = self.deliveries[k + 1];
        self.delivery_len -= 1;
    }

    /// Releases the pool's storage. Every socket must already be closed by the
    /// caller: the slots are the fixed-file table's, not the pool's.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.conns);
        allocator.free(self.bufs);
        allocator.free(self.free);
        allocator.free(self.pending);
        self.* = .{ .conns = &.{}, .bufs = &.{}, .free = &.{}, .free_len = 0, .pending = &.{}, .pending_len = 0 };
    }

    fn removePending(self: *Self, idx: usize) void {
        var k = idx;
        while (k + 1 < self.pending_len) : (k += 1) self.pending[k] = self.pending[k + 1];
        self.pending_len -= 1;
    }
};

/// The filesystem type of a tmpfs, from `statfs`'s `f_type`.
const tmpfs_magic: i64 = 0x01021994;

/// Whether an errno is a filesystem refusing direct I/O. Both answers are the
/// WAL's `WalDirectUnsupported`; everything else keeps its ordinary mapping, so
/// this never hides a missing file behind a direct-I/O story.
fn directFailure(errno: std.os.linux.E) bool {
    return switch (errno) {
        .INVAL, .OPNOTSUPP => true,
        else => false,
    };
}

/// The name prefix fixtures mint their batteries under. A battery named this
/// way belongs to the test that made it, so releasing it removes the file too;
/// a configured battery never carries the prefix and is never unlinked (U7).
const fixture_battery_prefix = "/dev/shm/mpy6a-fixture-";

/// `<shm>.meta`: what the battery beside it was minted for. A field that does
/// not match what the config asks means the pair belongs to another deployment,
/// and guessing which side to trust is worse than refusing: the remedy is to
/// remove the battery and the sidecar together.
const BatteryMeta = extern struct {
    magic: [8]u8,
    version: u32,
    reserved: u32,
    battery_size: u64,
    buffers: u32,
    lba: u32,
    hosts: u32,
    reserved2: u32,
    areas: u64,
    /// `sha256` of the WAL directory's real path, so `wal` and `/abs/wal` name
    /// the same battery while a moved tree breaks the tie.
    dir_digest: [32]u8,
    _pad: [4096 - 80]u8,
};

/// The sidecar's magic, version and whole size: one page, so a torn write is
/// the only thing to worry about and the atomic rename covers it.
const battery_meta_magic = [8]u8{ 'M', 'P', 'Y', '6', 'B', 'A', 'T', 0 };
const battery_meta_version: u32 = 1;

/// The controller that owns all shared process resources.
pub const Controller = struct {
    const Self = @This();

    allocator: std.mem.Allocator,

    /// Application config.
    cfg: *const config.Config,

    /// "Hidden" atomic counter for role distribution.
    rolling_role_idx: u32 align(std.atomic.cache_line),
    /// One slot per thread, indexed exactly as the role numbering.
    rings: []RingStuff,

    /// One accept gate per index, indexed by the index's `inbox_idx`. Each
    /// flag sits on its own cache line. An index opens its gate once, right
    /// before its `INITIALIZED` report, and the gate closes for good on a soft
    /// drain or on any transition out of `.serving`; the front reads the flags
    /// when it routes a connection (§6).
    accepting: []Padded(std.atomic.Value(bool)),

    /// Ring of the main controller thread.
    ring_factory: zigring.Factory,
    init_ring: RingStuff,

    /// Storage for cross-thread interaction.
    cross_slots: cross_slots.CrossTaskSlots,

    /// The snapshot procedure pool: one exclusive slot per in-flight
    /// procedure, `cfg.snapshots.slots` of them process-wide. The slot index is
    /// also the procedure's temp ring (designs/SNAPSHOTS.md §2.1).
    snapshot_slots: cross_slots.SlotPool(cross_task.SnapshotSlot),

    /// Round-robin cursor over the elephant rings, shared by every thread that
    /// dispatches a snapshot task. Tasks are rare, so the contention this
    /// creates is a non-issue (§2.1).
    elephant_cursor: std.atomic.Value(u32),

    /// The compensator registry: built once at startup from the config's
    /// `compensators` block; key names immutable once created.
    compensators: state.CompensatorMap,

    /// The reverse of the registry: `compensator_names[id - 1]` is the name of
    /// `compensator_id` `id`. A delivery slot carries the number, and this is
    /// what turns it back into an endpoint. The strings are the config's.
    compensator_names: [][]const u8,

    /// SHA-256 of the registry topology (§4.4 of the design). Every host of the
    /// group must derive the same value; the peer greeting exchanges it.
    compensators_digest: [32]u8,

    /// Lifetime-owned timer arguments. The kernel reads these asynchronously,
    /// so they must outlive the helper that armed the timer. Keeping them here
    /// makes them valid until `deinit`, after every worker has been joined.
    init_deadline_spec: std.os.linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },
    shutdown_tick_spec: std.os.linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },

    /// Handles of the spawned working threads, in role order.
    threads: []zigring.Thread,
    /// Per-thread context handed to `runThread`, one slot per subject in
    /// launch order.
    thread_ctx: []ThreadContext,
    /// How many of `threads` were actually spawned.
    spawned: usize,

    /// How the WAL battery is backed.
    wal_mode: wal.Mode,
    /// Battery areas: one per `(host_idx, index_idx)` pair, `indexes × hosts`.
    wal_pairs: usize,
    /// Bytes between two pair areas, alignment padding included.
    wal_area_stride: usize,
    /// One live writer per pair area, `null` while the pair has none. This is
    /// what makes a second open of one triple `error.WalOpen`.
    wal_writers: []?*wal.WalWriteFile,
    /// Every pair's area in one mapping: the tmpfs battery file or the PMEM
    /// device. Acquired at the first index thread start and released in
    /// `deinit`; it outlives every WAL file, since files rotate over the same
    /// area epoch after epoch.
    wal_battery: ?[]u8,
    /// The descriptor the battery is held through. It carries the `flock` that
    /// keeps a second process out of the same battery, so it lives exactly as
    /// long as the mapping. Null while nothing is acquired.
    wal_battery_fd: ?res_handle.FileHandle,
    /// Guards the one-time battery acquisition: only the first index thread to
    /// start allocates, the rest wait for it.
    wal_battery_lock: std.atomic.Mutex,
    /// The direct-I/O granularity `wal.dir` declares, probed once and reused by
    /// every leaf. Null until the first leaf open: the directory may not exist
    /// before the elephants create their index directories.
    wal_dio_align: ?res_handle.DioAlign,

    /// The replication group's peer addresses, one four-byte IPv4 address per
    /// host indexed by `host_idx`; the own slot is all zeroes. Empty when the
    /// group spans a single host, because the `cluster` block is absent then
    /// and the transport is dark.
    peer_addrs: [][4]u8,

    /// One link table per index thread, indexed by the index's `inbox_idx`;
    /// empty when the transport is dark (`hosts == 1`). The entries themselves
    /// are allocated on a link's first promotion.
    link_tables: []LinkTable,

    /// One client-connection pool per index, indexed by `inbox_idx`: a dense
    /// array of `max_client_conns` slots whose numbers are also the ring's
    /// fixed-file table indices.
    client_pools: []ClientPool,

    /// The front's greeting buffers, one stride per hand-off entry. The front
    /// table belongs to a thread, but the buffers outlive it here, exactly like
    /// a connection's own pair.
    client_handshake_bufs: []u8 = &.{},

    /// Test seam: `rewriteRegistry` stops after the staging file's commit and
    /// reports the rename as failed — the "pending write landed, line never
    /// committed" crash shape (designs/SNAPSHOTS-steps.md §J2). Production
    /// never sets it.
    test_fail_registry_rename: bool = false,

    /// Test seam: a WAL leaf's direct open reports the filesystem's refusal, so
    /// `WalDirectUnsupported` is drivable on a filesystem that accepts
    /// `O_DIRECT`. Production never sets it.
    test_fail_direct_io: bool = false,

    /// Allocates the shared arrays. Rings stay `undefined` here: each thread
    /// publishes its own ring during its initialization.
    pub fn init(self: *Self, allocator: std.mem.Allocator, cfg: *const config.Config) !void {
        const subjects: usize = 1 + @as(usize, cfg.indexes) + cfg.elephants;

        const rings = try allocator.alloc(RingStuff, subjects);
        errdefer allocator.free(rings);

        const threads = try allocator.alloc(zigring.Thread, subjects);
        errdefer allocator.free(threads);

        const thread_ctx = try allocator.alloc(ThreadContext, subjects);
        errdefer allocator.free(thread_ctx);

        // The accept gates: one closed flag per index until its thread opens
        // it before reporting `INITIALIZED`.
        const accepting = try allocator.alloc(Padded(std.atomic.Value(bool)), cfg.indexes);
        errdefer allocator.free(accepting);
        for (accepting) |*gate| gate.* = .{ .value = std.atomic.Value(bool).init(false) };

        // WAL geometry is pure config arithmetic; the battery itself is only
        // acquired once an index thread starts or a file is opened.
        const wal_writers = try allocator.alloc(?*wal.WalWriteFile, @as(usize, cfg.indexes) * cfg.wal.hosts());
        errdefer allocator.free(wal_writers);
        @memset(wal_writers, null);

        // The transport is dark with a single host: no peer table, no link
        // storage, nothing allocated before a link exists.
        const peer_addrs = try allocator.alloc([4]u8, if (cfg.cluster == null) 0 else cfg.wal.hosts());
        errdefer allocator.free(peer_addrs);
        if (cfg.cluster) |cluster| try parsePeerAddresses(cluster, cfg.host_index, peer_addrs);

        const link_tables = try allocator.alloc(LinkTable, if (cfg.cluster == null) 0 else cfg.indexes);
        var tables_ready: usize = 0;
        errdefer {
            for (link_tables[0..tables_ready]) |*table| table.deinit();
            allocator.free(link_tables);
        }
        while (tables_ready < link_tables.len) : (tables_ready += 1) {
            try link_tables[tables_ready].init(allocator, cfg);
        }

        // The client pools are windows of `max_client_conns` slots, one per
        // index. Their storage is allocated by each index thread on its first
        // use and released here, so a thread's pool needs no lock.
        const client_pools = try allocator.alloc(ClientPool, cfg.indexes);
        errdefer allocator.free(client_pools);
        for (client_pools) |*pool| {
            pool.* = .{ .conns = &.{}, .bufs = &.{}, .free = &.{}, .free_len = 0, .pending = &.{}, .pending_len = 0 };
        }

        self.* = .{
            .allocator = allocator,
            .cfg = cfg,
            .rolling_role_idx = 0,
            .rings = rings,
            .accepting = accepting,
            .ring_factory = undefined,
            .init_ring = undefined,
            .cross_slots = undefined,
            .snapshot_slots = undefined,
            .elephant_cursor = std.atomic.Value(u32).init(0),
            .compensators = state.CompensatorMap.init(allocator),
            .compensator_names = &.{},
            .compensators_digest = @splat(0),
            .threads = threads,
            .thread_ctx = thread_ctx,
            .spawned = 0,
            .wal_mode = wal.modeOf(cfg.wal),
            .wal_pairs = @as(usize, cfg.indexes) * cfg.wal.hosts(),
            .wal_area_stride = wal.areaStride(cfg.wal.buffers(), cfg.wal.lba(), std.heap.pageSize()),
            .wal_writers = wal_writers,
            .wal_battery = null,
            .wal_battery_fd = null,
            .wal_battery_lock = .unlocked,
            .wal_dio_align = null,
            .peer_addrs = peer_addrs,
            .link_tables = link_tables,
            .client_pools = client_pools,
        };
        errdefer self.compensators.deinit();

        try self.fillCompensators(cfg.compensators);
        errdefer allocator.free(self.compensator_names);

        try self.ring_factory.init(allocator, cfg.sqpoll_threads);
        errdefer self.ring_factory.deinit();
        try self.initGivenRing(&self.init_ring, 0);
        errdefer self.init_ring.deinit();

        try self.cross_slots.init(allocator, cfg.cross_task_slots);
        errdefer self.cross_slots.deinit();

        try self.snapshot_slots.init(allocator, cfg.snapshots.slots);
        errdefer self.snapshot_slots.deinit();
    }

    /// Releases the shared containers and the resources the init thread owns.
    ///
    /// Worker rings are owned by their threads and torn down there, so the
    /// caller must have joined all working threads first. The init ring goes
    /// last because it may be the poller master every worker ring attaches to.
    pub fn deinit(self: *Self) void {
        // Live WAL writers outlive their index thread only in a failed
        // shutdown; release whichever are still registered. Their thread rings
        // are already gone, so nothing is drained here: only the descriptor is
        // released and the object freed.
        for (self.wal_writers, 0..) |maybe_writer, pair| {
            const writer = maybe_writer orelse continue;
            _ = self.closeHeld(&writer.fd);
            self.allocator.destroy(writer);
            self.wal_writers[pair] = null;
        }
        self.allocator.free(self.wal_writers);
        self.releaseWalBattery();

        // The links are torn down before the ring array goes, and only after
        // every thread has stopped: an entry's buffers and any descriptor a
        // failed shutdown left open are released here (the R1 ordering).
        for (self.link_tables) |*table| table.deinit();
        self.allocator.free(self.link_tables);
        self.allocator.free(self.peer_addrs);

        // A client connection that outlived its index thread is closed here:
        // the ring that carried its fixed-file table is already gone, so the
        // descriptor is all that is left to release.
        for (self.client_pools) |*pool| {
            for (pool.conns) |*conn| {
                if (conn.fd.isHeld()) _ = self.closeSocket(&conn.fd);
            }
            pool.deinit(self.allocator);
        }
        self.allocator.free(self.client_pools);
        if (self.client_handshake_bufs.len != 0) self.allocator.free(self.client_handshake_bufs);

        self.allocator.free(self.thread_ctx);
        self.allocator.free(self.threads);
        self.allocator.free(self.rings);
        self.allocator.free(self.accepting);

        self.allocator.free(self.compensator_names);
        self.compensators.deinit();
        self.cross_slots.deinit();
        self.snapshot_slots.deinit();
        self.init_ring.deinit();
        self.ring_factory.deinit();
    }

    /// Spawns every working thread in role order, pinning the indexes to their
    /// configured cores. The front and the elephants have no configured mask
    /// and are left unpinned.
    pub fn spawnThreads(self: *Self) !void {
        const cfg = self.cfg;

        // The role is decided by the atomic counter inside each thread, so the
        // spawner cannot pin by slot. Every thread pins itself once it knows its
        // role; spawn order only has to match the role ranges in the counter.
        const total: usize = 1 + @as(usize, cfg.indexes) + cfg.elephants;
        for (0..total) |i| {
            self.thread_ctx[i] = .{ .ctrl = self, .spawn_idx = @intCast(i) };
            try self.threads[i].spawn(&self.thread_ctx[i], runThread);
            self.spawned += 1;
        }
    }

    /// Joins every spawned working thread. Only valid once every thread has
    /// left its service loop; joining a live thread blocks.
    pub fn joinThreads(self: *Self) void {
        for (self.threads[0..self.spawned]) |thread| thread.join();
    }

    /// The entry point of every working thread. It performs the thread-local
    /// part of phase A, reports `INITIALIZED` to the init ring and only then
    /// dispatches to the role logic. Any failure here is fatal by contract.
    ///
    /// The role comes from the atomic counter incremented at thread start, as
    /// docs/startup-en-reworked.md requires, and lives only on this thread's
    /// stack. Its ring index is the thread's slot in every shared array. A
    /// counter value outside the configured ranges is fatal: the formula and
    /// the configured role counts have diverged. The counter value does not
    /// have to match the spawn slot, because threads may reach the counter in
    /// any order; only the set of values must be complete.
    pub fn runThread(ctx: *ThreadContext) void {
        const self = ctx.ctrl;
        const ring_idx = self.getRingIdx() catch |err| {
            std.debug.print("role distribution failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };

        const role = self.roleOf(ring_idx);
        self.pinSelf(role);

        self.initRing(ring_idx, 1) catch |err| fatal("ring initialization", ring_idx, err);
        defer self.rings[ring_idx].deinit();

        const logger = self.getLogger(ring_idx) catch |err| fatal("logger creation", ring_idx, err);
        defer self.releaseLogger(logger);

        switch (role) {
            // The battery belongs to the index threads: the first one to start
            // acquires it for every pair, the rest find it there. The accept
            // gate opens only once the WAL is ready and before the report, so
            // the front never routes to an index that is not serving yet.
            .index => |r| {
                self.acquireWalBattery() catch |err| fatal("WAL battery acquisition", ring_idx, err);
                self.setAccepting(r.inbox_idx, true);
            },
            .front, .elephant => {},
        }

        self.rings[ring_idx].ring.pushMsgRingFd(
            self.init_ring.ring.fd,
            messages.InitializedIdx,
            ring_idx,
            .{},
        ) catch |err| fatal("INITIALIZED report", ring_idx, err);

        switch (role) {
            .front => @import("front.zig").run(self, role, logger),
            .index => @import("index.zig").run(self, role, logger),
            .elephant => @import("elephant.zig").run(self, role, logger),
        }
    }

    /// Pins the calling thread to the core configured for its role. A failure
    /// is reported but not fatal: an unpinned thread still works correctly.
    fn pinSelf(self: *Self, role: Role) void {
        const core: u16 = switch (role) {
            .front => return,
            .index => |r| self.cfg.index_cores.cores[r.inbox_idx],
            .elephant => return,
        };
        zigring.Thread.setSelfAffinity(core) catch |err| {
            std.debug.print("ring {d}: failed to pin to core {d}: {s}\n", .{ role.ringIdx(), core, @errorName(err) });
        };
    }

    fn fatal(what: []const u8, ring_idx: u16, err: anyerror) noreturn {
        std.debug.print("ring {d}: {s} failed: {s}\n", .{ ring_idx, what, @errorName(err) });
        std.process.exit(1);
    }

    /// Returns a logger and its buffer pool for the thread that owns the ring
    /// at `ring_idx`. The logging stuff is owned by the caller, which releases
    /// it with `releaseLogger`.
    pub fn getLogger(self: *Self, ring_idx: u32) !*LoggerStuff {
        return self.getLoggerWithRing(&self.rings[ring_idx]);
    }

    /// Returns a logger for the initialization thread. The logging stuff is
    /// owned by the initialization thread itself, which releases it with
    /// `releaseLogger`.
    pub fn getInitLogger(self: *Self) !*LoggerStuff {
        return self.getLoggerWithRing(&self.init_ring);
    }

    /// Releases a logger built by `getLogger`/`getInitLogger`: closes its sink,
    /// frees the pool and destroys the object.
    pub fn releaseLogger(self: *Self, logger: *LoggerStuff) void {
        logger.deinit(self);
        self.allocator.destroy(logger);
    }

    fn getLoggerWithRing(self: *Self, ring: *RingStuff) !*LoggerStuff {
        var logger = try self.allocator.create(LoggerStuff);
        errdefer self.allocator.destroy(logger);

        try logger.pool.init(self.allocator, self.cfg.logging.pool_capacity, self.cfg.logging.frameSize());
        errdefer logger.pool.deinit();
        try logger.sink.init(self, self.cfg.logging, ring);
        logger.logger.init(&logger.pool, &logger.sink);

        return logger;
    }

    pub fn createLogFile(self: *Self, base_path: []const u8) !res_handle.FileHandle {
        const allocator = self.allocator;

        const log_file = try std.fmt.allocPrintSentinel(allocator, "{s}.{d}.log", .{ base_path, zigring.monotonicNs() }, 0);
        defer allocator.free(log_file);

        const symlink_path = try std.fmt.allocPrintSentinel(allocator, "{s}.log", .{base_path}, 0);
        defer allocator.free(symlink_path);

        const fd_raw = std.os.linux.open(log_file, .{ .APPEND = true, .CREAT = true }, 0o644);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);

        // Symlink, best effort. Better be created, but
        _ = std.os.linux.unlink(symlink_path);
        _ = std.os.linux.symlink(log_file, symlink_path);

        return res_handle.adopt(@intCast(fd_raw));
    }

    /// Creates the new WAL file of a snapshot procedure under its final name.
    ///
    /// The truncate is load-bearing: a same-tag retry would otherwise reopen a
    /// file holding the failed attempt's flushed prefix, and that stale prefix
    /// would survive the walk as if it were content. One `fdatasync` before the
    /// caller's reply makes the empty length durable. The file is created
    /// direct, because the writer adopted over it flushes and reads direct.
    pub fn openSnapshotWal(self: *Self, path: [:0]const u8) !res_handle.FileHandle {
        try self.walDirectCheck();
        if (self.test_fail_direct_io) return error.WalDirectUnsupported;

        const fd_raw = std.os.linux.open(path, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .TRUNC = true,
            .DIRECT = true,
        }, 0o644);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) {
            if (directFailure(errno)) return error.WalDirectUnsupported;
            return std.posix.unexpectedErrno(errno);
        }
        const fd: posix.fd_t = @intCast(fd_raw);
        var held = res_handle.adopt(fd);

        res_handle.syncAll(fd) catch |err| {
            _ = res_handle.close(&held);
            return err;
        };

        return held;
    }

    /// Writes one snapshot dump under its final name: create/truncate, write,
    /// `fdatasync`, close. The data is durable before a refused close is
    /// reported, so the caller's error means the bytes reached the device.
    pub fn writeSnapshotDump(self: *Self, path: [:0]const u8, bytes: []const u8) !void {
        _ = self;
        const fd_raw = std.os.linux.open(path, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .TRUNC = true,
        }, 0o644);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);

        const fd: posix.fd_t = @intCast(fd_raw);
        var held = res_handle.adopt(fd);
        res_handle.writeAll(fd, bytes) catch |err| {
            _ = res_handle.close(&held);
            return err;
        };
        res_handle.syncAll(fd) catch |err| {
            _ = res_handle.close(&held);
            return err;
        };

        const closed = res_handle.close(&held);
        if (closed != .SUCCESS) return std.posix.unexpectedErrno(closed);
    }

    /// Removes one file and reports the errno, so the caller decides whether
    /// `NOENT` is success.
    pub fn unlinkFile(self: *Self, path: [:0]const u8) std.os.linux.E {
        _ = self;
        return std.os.linux.errno(std.os.linux.unlink(path));
    }

    /// Reads `path` whole, raw: the snapshot's bytes before `loadIndexState`.
    pub fn readWholeFile(self: *Self, path: []const u8) ![]u8 {
        const path_z = try self.allocator.dupeSentinel(u8, path, 0);
        defer self.allocator.free(path_z);

        const fd_raw = std.os.linux.open(path_z, .{ .ACCMODE = .RDONLY }, 0);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) return switch (errno) {
            .NOENT => error.FileNotFound,
            else => std.posix.unexpectedErrno(errno),
        };
        const fd: posix.fd_t = @intCast(fd_raw);
        var held = res_handle.adopt(fd);
        defer _ = res_handle.close(&held);

        const size = try res_handle.fileSize(fd);
        const bytes = try self.allocator.alloc(u8, @intCast(size));
        errdefer self.allocator.free(bytes);

        try res_handle.readFully(fd, bytes, 0);
        return bytes;
    }

    /// The battery area of pair `pair`, acquiring the whole battery on first
    /// use. Cold by construction: only an index thread start and the cold open
    /// entries reach this.
    fn walArea(self: *Self, pair: usize) ![]u8 {
        try self.acquireWalBattery();
        const stride = self.wal_area_stride;
        return self.wal_battery.?[pair * stride ..][0..stride];
    }

    /// Acquires the battery once: `shmem` opens the battery file on tmpfs and
    /// maps it, `pmem` maps the configured device as found. The areas outlive
    /// every WAL file, since files rotate over the same area epoch after epoch.
    /// The mapping carries the pair areas plus the temp section of snapshot
    /// rings, one ring per `snapshots.slots` (designs/SNAPSHOTS.md §2.2).
    ///
    /// The tmpfs battery is what makes the un-flushed tail survive the process:
    /// its bytes are the storage, not a cache in front of it. Everything that
    /// can refuse it happens here, before the first byte: another process's
    /// `flock`, a filesystem that is not tmpfs, a size that disagrees with the
    /// sidecar, a battery the tmpfs cannot hold.
    pub fn acquireWalBattery(self: *Self) !void {
        while (!self.wal_battery_lock.tryLock()) std.Thread.yield() catch {};
        defer self.wal_battery_lock.unlock();
        if (self.wal_battery != null) return;

        const areas = self.wal_pairs + self.cfg.snapshots.slots;
        const stride = self.wal_area_stride;
        const total = wal.batterySize(areas, stride);

        self.wal_battery = switch (self.cfg.wal) {
            .shmem => |shmem| blk: {
                const path = try self.allocator.dupeSentinel(u8, shmem.shm, 0);
                defer self.allocator.free(path);

                const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
                const open_errno = std.os.linux.errno(fd_raw);
                if (open_errno != .SUCCESS) return std.posix.unexpectedErrno(open_errno);
                const fd: posix.fd_t = @intCast(fd_raw);

                const locked = res_handle.tryLockExclusive(fd) catch |err| {
                    _ = std.os.linux.close(fd);
                    return err;
                };
                if (!locked) {
                    _ = std.os.linux.close(fd);
                    return error.WalBatteryLocked;
                }

                const fstype = res_handle.fileSystemType(fd) catch |err| {
                    _ = std.os.linux.close(fd);
                    return err;
                };
                if (fstype != tmpfs_magic) {
                    _ = std.os.linux.close(fd);
                    return error.WalShmemNotTmpfs;
                }

                const size = res_handle.fileSize(fd) catch |err| {
                    _ = std.os.linux.close(fd);
                    return err;
                };
                if (size == 0) {
                    // The sidecar lands first: a crash between the two leaves
                    // an empty file, which is the fresh case again, never a
                    // battery nobody can attribute.
                    var meta = self.batteryMeta(total, areas) catch |err| {
                        _ = std.os.linux.close(fd);
                        return err;
                    };
                    self.writeBatteryMeta(path, &meta) catch |err| {
                        _ = std.os.linux.close(fd);
                        return err;
                    };
                    res_handle.truncateFile(fd, total) catch |err| {
                        _ = std.os.linux.close(fd);
                        return err;
                    };
                    res_handle.allocateFile(fd, total) catch |err| {
                        _ = std.os.linux.close(fd);
                        return switch (err) {
                            error.NoSpaceLeft => error.WalBatteryNoSpace,
                            else => err,
                        };
                    };
                } else {
                    if (size != total) {
                        _ = std.os.linux.close(fd);
                        return error.WalBatterySizeMismatch;
                    }
                    self.checkBatteryMeta(path, total, areas) catch |err| {
                        _ = std.os.linux.close(fd);
                        return err;
                    };
                }

                const bytes = posix.mmap(
                    null,
                    total,
                    .{ .READ = true, .WRITE = true },
                    .{ .TYPE = .SHARED },
                    fd,
                    0,
                ) catch |err| {
                    _ = std.os.linux.close(fd);
                    return err;
                };
                self.wal_battery_fd = res_handle.adopt(fd);
                break :blk bytes;
            },
            .pmem => |pmem| blk: {
                const path = try self.allocator.dupeSentinel(u8, pmem.device, 0);
                defer self.allocator.free(path);

                const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR }, 0);
                const open_errno = std.os.linux.errno(fd_raw);
                if (open_errno != .SUCCESS) return std.posix.unexpectedErrno(open_errno);
                const fd: posix.fd_t = @intCast(fd_raw);
                defer _ = std.os.linux.close(fd);

                const size = try res_handle.fileSize(fd);
                if (size < total) return error.WalBatteryTooSmall;

                break :blk try posix.mmap(
                    null,
                    total,
                    .{ .READ = true, .WRITE = true },
                    .{ .TYPE = .SHARED },
                    fd,
                    0,
                );
            },
        };
    }

    /// The sidecar's path: `<shm>.meta`, beside the battery whatever the
    /// process's working directory is.
    fn batteryMetaPath(self: *Self, shm: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(self.allocator, "{s}.meta", .{shm}, 0);
    }

    /// The digest the sidecar stores: `sha256` of the WAL directory's real path,
    /// so `wal` and `/abs/wal` name one battery while a moved tree breaks the
    /// tie. The directory is created best-effort first: the sidecar is minted
    /// before the elephants make their index directories, and a fresh
    /// deployment must not need them.
    fn batteryDirDigest(self: *Self) ![32]u8 {
        const dir = try self.allocator.dupeSentinel(u8, self.cfg.wal.dir(), 0);
        defer self.allocator.free(dir);
        _ = std.os.linux.mkdir(dir, 0o755);

        var buf: [4096]u8 = undefined;
        const resolved = std.c.realpath(dir, &buf) orelse return error.WalBatteryDirUnresolved;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(std.mem.span(resolved), &digest, .{});
        return digest;
    }

    /// The sidecar this controller's geometry and directory demand.
    fn batteryMeta(self: *Self, total: usize, areas: usize) !BatteryMeta {
        return .{
            .magic = battery_meta_magic,
            .version = battery_meta_version,
            .reserved = 0,
            .battery_size = total,
            .buffers = self.cfg.wal.buffers(),
            .lba = self.cfg.wal.lba(),
            .hosts = self.cfg.wal.hosts(),
            .reserved2 = 0,
            .areas = areas,
            .dir_digest = try self.batteryDirDigest(),
            ._pad = @splat(0),
        };
    }

    /// Writes the sidecar atomically: a `<shm>.meta.tmp` renamed over the final
    /// name, so a crash leaves either the previous sidecar or the new one whole
    /// and never a half-written page.
    fn writeBatteryMeta(self: *Self, shm: [:0]const u8, meta: *const BatteryMeta) !void {
        const path = try self.batteryMetaPath(shm);
        defer self.allocator.free(path);
        const tmp = try std.fmt.allocPrintSentinel(self.allocator, "{s}.tmp", .{path}, 0);
        defer self.allocator.free(tmp);

        const fd_raw = std.os.linux.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        const fd: posix.fd_t = @intCast(fd_raw);
        var held = res_handle.adopt(fd);
        defer _ = res_handle.close(&held);

        try res_handle.writeAll(fd, std.mem.asBytes(meta));
        try res_handle.syncAll(fd);

        const renamed = std.os.linux.errno(std.os.linux.rename(tmp, path));
        if (renamed != .SUCCESS) return std.posix.unexpectedErrno(renamed);
    }

    /// The sidecar the battery beside it demands, refusing a missing or
    /// malformed one: a battery that exists without its sidecar cannot be
    /// attributed, and guessing is worse than refusing.
    fn readBatteryMeta(self: *Self, shm: [:0]const u8) !BatteryMeta {
        const path = try self.batteryMetaPath(shm);
        defer self.allocator.free(path);

        const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) return switch (errno) {
            .NOENT => error.WalBatteryMismatch,
            else => std.posix.unexpectedErrno(errno),
        };
        const fd: posix.fd_t = @intCast(fd_raw);
        var held = res_handle.adopt(fd);
        defer _ = res_handle.close(&held);

        if (try res_handle.fileSize(fd) != @sizeOf(BatteryMeta)) return error.WalBatteryMismatch;
        var meta: BatteryMeta = undefined;
        try res_handle.readFully(fd, std.mem.asBytes(&meta), 0);
        return meta;
    }

    /// Whether the sidecar and the battery agree with this controller: every
    /// field is a hard requirement, and a disagreement means another
    /// deployment's battery. The remedy is to remove both files together.
    fn checkBatteryMeta(self: *Self, shm: [:0]const u8, total: usize, areas: usize) !void {
        const on_disk = try self.readBatteryMeta(shm);
        const wanted = try self.batteryMeta(total, areas);
        if (!std.mem.eql(u8, &on_disk.magic, &wanted.magic) or
            on_disk.version != wanted.version or
            on_disk.battery_size != wanted.battery_size or
            on_disk.buffers != wanted.buffers or
            on_disk.lba != wanted.lba or
            on_disk.hosts != wanted.hosts or
            on_disk.areas != wanted.areas or
            !std.mem.eql(u8, &on_disk.dir_digest, &wanted.dir_digest))
        {
            return error.WalBatteryMismatch;
        }
    }

    /// Releases the battery the controller holds and forgets it. Both modes
    /// unmap; the `shmem` descriptor is closed too, which is what releases the
    /// `flock`. A configured battery stays: the next process adopts it (U7). A
    /// fixture's battery is removed with its sidecar, since nothing else owns
    /// those files and a tmpfs is RAM.
    fn releaseWalBattery(self: *Self) void {
        const bytes = self.wal_battery orelse return;
        _ = std.os.linux.munmap(bytes.ptr, bytes.len);
        if (self.wal_battery_fd) |*held| _ = self.closeHeld(held);
        self.wal_battery_fd = null;
        self.wal_battery = null;

        const shm = self.cfg.wal.shm();
        if (std.mem.startsWith(u8, shm, fixture_battery_prefix)) {
            const shm_z = self.allocator.dupeSentinel(u8, shm, 0) catch return;
            defer self.allocator.free(shm_z);
            _ = std.os.linux.unlink(shm_z);
            const meta = self.batteryMetaPath(shm) catch return;
            defer self.allocator.free(meta);
            _ = std.os.linux.unlink(meta);
        }
    }

    /// The battery area slot of one pair, thread-major.
    fn walPairOf(self: *const Self, host_idx: u8, index_idx: u16) usize {
        const pair = wal.areaIndex(host_idx, index_idx, self.cfg.wal.hosts());
        std.debug.assert(pair < self.wal_pairs);
        return pair;
    }

    /// The live writer of one pair. The consensus driver plans a record and
    /// the caller writes it through this handle; a pair with no writer is
    /// `error.WalOpen`, never an opened-on-demand file.
    pub fn walWriterFor(self: *Self, host_idx: u8, index_idx: u16) !*wal.WalWriteFile {
        const pair = self.walPairOf(host_idx, index_idx);
        return self.wal_writers[pair] orelse error.WalOpen;
    }

    /// The direct-I/O granularity `wal.dir` declares, probed once per
    /// controller. The directory is what `statx` is asked about: a leaf may not
    /// exist yet, and the granularity belongs to the filesystem either way.
    /// `FileNotFound` is honest — the first leaf open would report it too.
    fn walDioAlign(self: *Self) !res_handle.DioAlign {
        if (self.wal_dio_align) |cached| return cached;

        const dir = try self.allocator.dupeSentinel(u8, self.cfg.wal.dir(), 0);
        defer self.allocator.free(dir);
        const fd_raw = std.os.linux.open(dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) return switch (errno) {
            .NOENT => error.FileNotFound,
            else => std.posix.unexpectedErrno(errno),
        };
        const fd: posix.fd_t = @intCast(fd_raw);
        defer _ = std.os.linux.close(fd);

        const probe = try res_handle.dioAlign(fd);
        self.wal_dio_align = probe;
        return probe;
    }

    /// Refuses a leaf geometry the filesystem's direct-I/O alignment cannot
    /// take. The probe and the verdict run before the file is touched, so a
    /// misaligned `lba` fails at the first leaf open, not on a write.
    fn walDirectCheck(self: *Self) !void {
        const probe = try self.walDioAlign();
        if (!wal.dioFits(self.cfg.wal.lba(), probe.mem, probe.off)) return error.WalLbaUnaligned;
    }

    /// Opens one WAL leaf: `O_DIRECT` is the leaf's only shape, since neither
    /// its flushes nor its reads may pass through the page cache. The registry
    /// is the one file that goes through `walOpenFile` buffered, because its
    /// lines land in arbitrary buffers.
    fn walOpenLeaf(self: *Self, path: [:0]const u8, write: bool) !posix.fd_t {
        try self.walDirectCheck();
        if (self.test_fail_direct_io) return error.WalDirectUnsupported;
        return self.walOpenFile(path, write, true);
    }

    /// Opens a file by path. `direct` asks for `O_DIRECT`; a filesystem that
    /// refuses it is reported as `WalDirectUnsupported`, never retried through
    /// the cache. Creation belongs to the elephant threads
    /// (designs/wal-impl.md §1.1), so a missing file surfaces the raw open
    /// error: fatal at startup, never repaired here.
    fn walOpenFile(self: *Self, path: [:0]const u8, write: bool, direct: bool) !posix.fd_t {
        _ = self;
        const flags: std.os.linux.O = .{
            .ACCMODE = if (write) .RDWR else .RDONLY,
            .DIRECT = direct,
        };
        const fd_raw = std.os.linux.open(path, flags, 0);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) {
            if (direct and directFailure(errno)) return error.WalDirectUnsupported;
            return switch (errno) {
                .NOENT => error.FileNotFound,
                .ACCES, .PERM => error.AccessDenied,
                else => |err| std.posix.unexpectedErrno(err),
            };
        }
        return @intCast(fd_raw);
    }

    /// Opens the WAL of one data set for writing.
    ///
    /// Recovery and the walk are §C/§E: here the file is opened, the pair's
    /// battery view is wired into the writer and the chain the battery survived
    /// is walked, so `head`, the write position and the flush frontier resume
    /// where the crash left them (§3.4). A second open of a triple that already
    /// has a live writer is `WalOpen`.
    pub fn walOpenWrite(self: *Self, host_idx: u8, index_idx: u16, tag: u128) !*wal.WalWriteFile {
        const pair = self.walPairOf(host_idx, index_idx);
        if (self.wal_writers[pair] != null) return error.WalOpen;

        const area = try self.walArea(pair);
        const dir = try self.indexDirPath(index_idx);
        defer self.allocator.free(dir);

        const path = try wal.walPath(self.allocator, dir, host_idx, index_idx, tag);
        defer self.allocator.free(path);

        const fd = try self.walOpenLeaf(path, true);
        var opened = res_handle.adopt(fd);
        errdefer _ = self.closeHeld(&opened);

        const size = try res_handle.fileSize(fd);
        // An empty file over another file's ordinal-0 line must not chain onto
        // a stranger's head. A file with flushed buffers is the chain's own and
        // the walk below supersedes whatever the line says.
        if (wal.flushedLen(size, self.cfg.wal.lba()) == 0) {
            wal.mintIfForeignBase(area, self.cfg.wal.buffers(), self.cfg.wal.lba(), tag, self.wal_mode);
        }

        const writer = try self.allocator.create(wal.WalWriteFile);
        errdefer self.allocator.destroy(writer);

        writer.* = wal.WalWriteFile.init(
            opened,
            wal.Area.init(area, self.cfg.wal.buffers(), self.cfg.wal.lba()),
            self.cfg.wal,
            host_idx,
            index_idx,
            tag,
        );
        // The writer owns the descriptor from here on.
        self.disownFd(&opened);
        errdefer _ = self.closeHeld(&writer.fd);
        try writer.walk(size);
        self.wal_writers[pair] = writer;
        return writer;
    }

    /// Adopts the WAL descriptor the elephant threads created for a snapshot
    /// procedure: the window's new writer, opened over temp ring `slot_k`.
    ///
    /// The old writer stays open and stays the pair's registered writer for the
    /// window's duration — the temp ring dissolves the close-first objection
    /// (two writers would share the pair's one ring and collide); the old fd's
    /// close moves to the final-close elephant (designs/SNAPSHOTS.md §3.4).
    ///
    /// The ring is minted before the writer is wired: a temp ring is reused
    /// procedure after procedure, so every line a previous procedure left must
    /// classify as stale. `head_state` is the clone state `Y` — the chain
    /// anchor, never the name tag (§2.3): the ordinal-0 terminator carries it
    /// and the writer chains from it.
    ///
    /// Two adopts on the same `slot_k` while the first writer is alive is a
    /// caller bug; the caller (the composite) owns the writer and the slot
    /// exclusively from acquire to release, which is what makes the ring safe.
    pub fn walAdoptWrite(
        self: *Self,
        host_idx: u8,
        index_idx: u16,
        slot_k: u32,
        head_state: u128,
        fd: posix.fd_t,
    ) !*wal.WalWriteFile {
        _ = self.walPairOf(host_idx, index_idx);
        var opened = res_handle.adopt(fd);
        errdefer _ = self.closeHeld(&opened);

        const area = try self.walArea(wal.tempAreaIdx(slot_k, self.wal_pairs));
        wal.mintArea(area, self.cfg.wal.buffers(), self.cfg.wal.lba(), head_state, self.wal_mode);

        const writer = try self.allocator.create(wal.WalWriteFile);
        errdefer self.allocator.destroy(writer);

        writer.* = wal.WalWriteFile.init(
            opened,
            wal.Area.init(area, self.cfg.wal.buffers(), self.cfg.wal.lba()),
            self.cfg.wal,
            host_idx,
            index_idx,
            head_state,
        );
        // The writer owns the descriptor from here on.
        self.disownFd(&opened);
        writer.head = head_state;

        // `wal_writers[pair]` keeps the old writer: the caller owns this one.
        return writer;
    }

    /// Retires a writer: drains its queue, releases the descriptor and
    /// destroys the object.
    ///
    /// `pair` names the registry slot to clear when this writer still occupies
    /// it; `null` means the writer was never registered — the adopted writer of
    /// a rollback, for instance. The close's errno was never observed here, so
    /// it is not returned.
    pub fn closeWalWrite(self: *Self, pair: ?usize, writer: *wal.WalWriteFile) void {
        writer.drain();
        _ = self.closeHeld(&writer.fd);
        if (pair) |idx| {
            if (self.wal_writers[idx] == writer) self.wal_writers[idx] = null;
        }
        self.allocator.destroy(writer);
    }

    /// Takes the retiring writer's descriptor and installs its replacement in
    /// the pair's registry slot.
    ///
    /// The swap's final step: the old writer is quiet and its file becomes the
    /// job's terminal-close subject, so its handle leaves the object rather
    /// than being closed here.
    pub fn retireWalWrite(
        self: *Self,
        pair: usize,
        writer: *wal.WalWriteFile,
        replacement: ?*wal.WalWriteFile,
    ) res_handle.FileHandle {
        const held = writer.fd;
        self.wal_writers[pair] = replacement;
        self.allocator.destroy(writer);
        return held;
    }

    /// Destroys a writer object that never held a descriptor and never served:
    /// the pre-composite unwind's half-built writer.
    pub fn releaseWalWrite(self: *Self, writer: *wal.WalWriteFile) void {
        self.allocator.destroy(writer);
    }

    /// The pair area's control line: the adoption mark's only home
    /// (designs/SNAPSHOTS.md §2.2).
    fn controlLine(self: *Self, host_idx: u8, index_idx: u16) !*wal.BufferHeader {
        const pair = self.walPairOf(host_idx, index_idx);
        const area = try self.walArea(pair);
        return wal.controlLineOf(area, self.cfg.wal.buffers(), self.cfg.wal.lba());
    }

    /// Rewrites the pair area's control line as the migration mark: the
    /// procedure is in flight on temp ring `k`, tagged `target_state` (§3.2
    /// step 1).
    ///
    /// The pointers are stored before the flag, so an in-flight mark is never
    /// read without the ring and the tag it names; one `CLWB`+`SFENCE` then
    /// lands the whole line in PMEM mode. A tmpfs page is the storage and needs
    /// nothing, but the mark it holds outlives the process either way (§3.5).
    pub fn publishAdoptionMark(
        self: *Self,
        host_idx: u8,
        index_idx: u16,
        k: u32,
        target_state: u128,
    ) !void {
        const line = try self.controlLine(host_idx, index_idx);
        line.new_wal_buffer_idx = @intCast(k);
        line.target_state = target_state;
        line.snapshot_in_progress = 1;
        if (self.wal_mode.hardwareSync()) {
            barrier.clwb(line, @sizeOf(wal.BufferHeader));
            barrier.sfence();
        }
    }

    /// Zeroes the pair area's control line: the procedure is over, swapped or
    /// unwound, and no mark references temp ring `k` any more (§3.4, §8).
    pub fn clearAdoptionMark(self: *Self, host_idx: u8, index_idx: u16) !void {
        const line = try self.controlLine(host_idx, index_idx);
        line.* = std.mem.zeroes(wal.BufferHeader);
        if (self.wal_mode.hardwareSync()) {
            barrier.clwb(line, @sizeOf(wal.BufferHeader));
            barrier.sfence();
        }
    }

    /// Copies temp ring `k`'s data and header arrays into the pair area: the
    /// swap's one move (§3.4), and the adoption rule's idempotent replay
    /// (§3.5).
    ///
    /// The control line is not part of the copy — the mark never travels
    /// between areas. The two extents are written back and fenced in PMEM mode;
    /// a tmpfs page needs nothing, its durability being the mapping's. The
    /// pair's wired view is returned so the caller can re-slice the surviving
    /// writer onto it: the areas are geometrically identical by construction.
    pub fn copyTempIntoPair(self: *Self, pair: usize, k: u32) !wal.Area {
        const buffers = self.cfg.wal.buffers();
        const lba = self.cfg.wal.lba();

        const dst_bytes = try self.walArea(pair);
        const src_bytes = try self.walArea(wal.tempAreaIdx(k, self.wal_pairs));
        const dst = wal.Area.init(dst_bytes, buffers, lba);
        const src = wal.Area.init(src_bytes, buffers, lba);

        @memcpy(dst.data, src.data);
        @memcpy(std.mem.sliceAsBytes(dst.headers), std.mem.sliceAsBytes(src.headers));

        if (self.wal_mode.hardwareSync()) {
            barrier.clwb(dst.data.ptr, dst.data.len);
            barrier.sfence();
            barrier.clwb(dst.headers.ptr, @sizeOf(wal.BufferHeader) * dst.headers.len);
            barrier.sfence();
        }
        return dst;
    }

    /// The adoption rule's branch (designs/SNAPSHOTS.md §3.5).
    pub const AdoptionResult = union(enum) {
        /// No mark: the pair is exactly what its files say.
        ordinary,
        /// The new pair won: ring `k` was copied into the pair and the mark
        /// cleared.
        adopted,
        /// The previous pair won: the mark is cleared and the bring-tail is
        /// pending with the ring and tag the mark named.
        aborted: struct { k: u32, tag: u128 },
    };

    /// Runs the adoption rule of one hosted pair: before any open of it.
    ///
    /// The mark lives on the pair area's control line. A revived mark is real:
    /// the mint publishes the ordinal-0 terminator for the tag, and a battery
    /// that survived a crash keeps the mark a dead procedure left — so a pair
    /// with no mark is `.ordinary`, and anything else is decided by the winning
    /// registry line. A line naming the marked tag means the migration reached
    /// its commit and the copy is finished forward (idempotent); anything else
    /// means the previous pair won and the abandoned pair may owe a surplus
    /// record (§3.5, §3.6).
    pub fn runAdoptionRule(self: *Self, host_idx: u8, index_idx: u16) !AdoptionResult {
        const line = try self.controlLine(host_idx, index_idx);
        if (line.snapshot_in_progress == 0) return .ordinary;

        const k: u32 = line.new_wal_buffer_idx;
        const tag: u128 = line.target_state;

        const entries = try self.loadRegistry(index_idx);
        defer if (entries) |list| self.freeRegistry(list);

        const winner = if (entries) |list| lastLineFor(list, host_idx) else null;
        if (winner) |entry| {
            if (wal.walTagFromPath(entry.wal_path)) |wal_tag| {
                if (wal_tag == tag) {
                    const pair = self.walPairOf(host_idx, index_idx);
                    _ = try self.copyTempIntoPair(pair, k);
                    try self.clearAdoptionMark(host_idx, index_idx);
                    return .adopted;
                }
            }
        }

        // The previous pair won — or no line landed, which names no new pair
        // either. Ring `k` needs no reclaim: the pool is process-global and
        // fresh at startup, so the temp ring is dead but harmless until some
        // later procedure mints it again (§3.4).
        try self.clearAdoptionMark(host_idx, index_idx);
        return .{ .aborted = .{ .k = k, .tag = tag } };
    }

    /// The bring-tail's collection: the abandoned pair's surplus records, held
    /// until the old writer's un-flushed tail is on disk (§3.6).
    ///
    /// The read sink borrows the op for its call only, so every record is
    /// copied into the collector; `deinit` releases them.
    pub const TailSink = struct {
        allocator: std.mem.Allocator,
        records: std.ArrayList(Record) = .empty,

        pub const Record = struct {
            state_idx: u128,
            op: []u8,
        };

        pub fn init(allocator: std.mem.Allocator) TailSink {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *TailSink) void {
            for (self.records.items) |record| self.allocator.free(record.op);
            self.records.deinit(self.allocator);
        }

        /// The read sink's `apply`.
        pub fn apply(ctx: ?*anyopaque, state_idx: u128, op: []const u8) anyerror!void {
            const self: *TailSink = @ptrCast(@alignCast(ctx.?));
            const owned = try self.allocator.dupe(u8, op);
            errdefer self.allocator.free(owned);
            try self.records.append(self.allocator, .{ .state_idx = state_idx, .op = owned });
        }
    };

    /// The abort branch's second act, PMEM only (§3.6): finds the one record
    /// the inter-write cut left new-side and brings it home.
    ///
    /// The abandoned pair is read the way recovery reads any pair — its new
    /// file's flushed bytes merged with temp ring `k`'s chain by ordinal. The
    /// old writer's un-flushed tail is flushed before the append, so the chain
    /// is empty and the record has the room a fresh ring would. A record at or
    /// below the old head is not brought: the composite wrote new first and
    /// old second, so every earlier record already reached the old chain, and
    /// the seek merely delivers the floor's own record.
    pub fn bringTail(
        self: *Self,
        host_idx: u8,
        index_idx: u16,
        k: u32,
        tag: u128,
        old_writer: *wal.WalWriteFile,
        head_before: u128,
        sink: *TailSink,
    ) !void {
        const dir = try self.indexDirPath(index_idx);
        defer self.allocator.free(dir);
        const path = try wal.walPath(self.allocator, dir, host_idx, index_idx, tag);
        defer self.allocator.free(path);

        const fd = self.walOpenLeaf(path, false) catch |err| switch (err) {
            // Retention, or a create that never reached the file: the new side
            // holds nothing the old one lacks.
            error.FileNotFound => return,
            else => return err,
        };
        defer _ = std.os.linux.close(fd);

        const temp = wal.Area.init(
            try self.walArea(wal.tempAreaIdx(k, self.wal_pairs)),
            self.cfg.wal.buffers(),
            self.cfg.wal.lba(),
        );
        var reader = wal.WalReadFile.init(fd, self.cfg.wal, temp, host_idx, index_idx, tag);
        const process = try reader.beginRead(self.allocator, .{ .seek_then_read = head_before }, .{
            .ctx = sink,
            .apply = TailSink.apply,
        });
        defer reader.endRead(self.allocator, process);
        try process.drive(null);

        // The seek is inclusive, so its floor's own record comes back with the
        // surplus; that record is already old-side (the composite wrote new
        // first and old second), which makes a cut-free abort a true no-op.
        var surplus: usize = 0;
        for (sink.records.items) |record| {
            if (record.state_idx > head_before) surplus += 1;
        }
        if (surplus == 0) return;

        old_writer.flushAndWait();
        for (sink.records.items) |record| {
            if (record.state_idx <= old_writer.head) continue;
            try old_writer.write(record.state_idx, old_writer.head, record.op);
        }
        old_writer.flushAndWait();
    }

    /// Opens the WAL of one data set for reading: the fd wrapper plus the
    /// pair's geometry, so a read operation walks the merged stream itself —
    /// the file's flushed bytes and the battery's chain behind them (§5).
    pub fn walOpenRead(self: *Self, host_idx: u8, index_idx: u16, tag: u128) !*wal.WalReadFile {
        const pair = self.walPairOf(host_idx, index_idx);
        const dir = try self.indexDirPath(index_idx);
        defer self.allocator.free(dir);

        const path = try wal.walPath(self.allocator, dir, host_idx, index_idx, tag);
        defer self.allocator.free(path);

        const area = wal.Area.init(try self.walArea(pair), self.cfg.wal.buffers(), self.cfg.wal.lba());

        const fd = try self.walOpenLeaf(path, false);
        errdefer _ = std.os.linux.close(fd);

        const reader = try self.allocator.create(wal.WalReadFile);
        errdefer self.allocator.destroy(reader);

        reader.* = wal.WalReadFile.init(fd, self.cfg.wal, area, host_idx, index_idx, tag);
        return reader;
    }

    /// Releases a reader acquired by `walOpenRead`.
    pub fn walCloseRead(self: *Self, reader: *wal.WalReadFile) void {
        _ = std.os.linux.close(reader.fd);
        self.allocator.destroy(reader);
    }

    /// Removes one WAL file. Idempotent by construction: a missing file is
    /// success, so retention never has to probe first.
    pub fn delete(self: *Self, host_idx: u8, index_idx: u16, tag: u128) !void {
        const dir = try self.indexDirPath(index_idx);
        defer self.allocator.free(dir);

        const path = try wal.walPath(self.allocator, dir, host_idx, index_idx, tag);
        defer self.allocator.free(path);

        const errno = std.os.linux.errno(std.os.linux.unlink(path));
        if (errno == .SUCCESS or errno == .NOENT) return;
        return std.posix.unexpectedErrno(errno);
    }

    /// The directory one index controls: its pair WAL files, its snapshots and
    /// its registry all live under it (designs/SNAPSHOTS.md §2.3).
    ///
    /// The template is pinned: `index.<index_idx>` in plain decimal, under the
    /// configured WAL root. Leaf names keep their globally unique spellings,
    /// so tools and retention keep working inside it.
    pub fn indexDirPath(self: *Self, index_idx: u16) ![]u8 {
        return std.fmt.allocPrint(
            self.allocator,
            "{s}/index.{d}",
            .{ self.cfg.wal.dir(), index_idx },
        );
    }

    /// The fixed registry leaf of one index: `<index dir>/registry.jsonl`.
    pub fn registryPath(self: *Self, index_idx: u16) ![:0]u8 {
        const dir = try self.indexDirPath(index_idx);
        defer self.allocator.free(dir);
        return std.fmt.allocPrintSentinel(self.allocator, "{s}/registry.jsonl", .{dir}, 0);
    }

    /// The fixed staging name of a registry rewrite: `<index dir>/registry.pending`.
    ///
    /// A constant, never a random temporary: a leftover from a crashed rewrite
    /// is junk the next rewrite truncates (designs/SNAPSHOTS.md §2.4).
    pub fn registryPendingPath(self: *Self, index_idx: u16) ![:0]u8 {
        const dir = try self.indexDirPath(index_idx);
        defer self.allocator.free(dir);
        return std.fmt.allocPrintSentinel(self.allocator, "{s}/registry.pending", .{dir}, 0);
    }

    /// Creates the index directory if it does not exist. Idempotent: an
    /// existing directory is success.
    pub fn ensureIndexDir(self: *Self, index_idx: u16) !void {
        const dir = try self.indexDirPath(index_idx);
        defer self.allocator.free(dir);

        const path = try self.allocator.dupeSentinel(u8, dir, 0);
        defer self.allocator.free(path);

        const errno = std.os.linux.errno(std.os.linux.mkdir(path, 0o755));
        if (errno == .SUCCESS or errno == .EXIST) return;
        return std.posix.unexpectedErrno(errno);
    }

    /// One committed snapshot line of a registry: the pair's latest snapshot
    /// and the WAL it hands over to (designs/SNAPSHOTS.md §2.4).
    ///
    /// The paths are heap copies on the controller's allocator; only
    /// `loadRegistry` creates entries, and `freeRegistry` releases them.
    pub const RegistryEntry = struct {
        host_idx: u8,
        snapshot_path: []u8,
        wal_path: []u8,
        state: u128,
    };

    /// The pinned four-key line as parsed, borrowing the input's strings.
    const RegistryLine = struct {
        host_idx: u8,
        snapshot_path: []const u8,
        wal_path: []const u8,
        state: u128,
    };

    /// The last line naming `host_idx`, the registry's precedence rule: a
    /// later line for the same host wins, lines naming other hosts are inert
    /// (§2.4).
    pub fn lastLineFor(entries: []RegistryEntry, host_idx: u8) ?*RegistryEntry {
        var found: ?*RegistryEntry = null;
        for (entries) |*entry| {
            if (entry.host_idx == host_idx) found = entry;
        }
        return found;
    }

    /// Reads one index's whole registry.
    ///
    /// A missing file is `null`, the absent-registry start (§2.4). Otherwise
    /// every line must parse: an unparseable one is `error.RegistryCorrupt`,
    /// the distinct fatality of both startup and functioning. I/O errors other
    /// than `NOENT` propagate — the caller owns the policy (startup treats
    /// them as "no registry", the rewrite as an ordinary failure).
    pub fn loadRegistry(self: *Self, index_idx: u16) !?[]RegistryEntry {
        const raw = (try self.readRegistryRaw(index_idx)) orelse return null;
        defer self.allocator.free(raw);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();

        var entries: std.ArrayList(RegistryEntry) = .empty;
        errdefer {
            for (entries.items) |entry| {
                self.allocator.free(entry.snapshot_path);
                self.allocator.free(entry.wal_path);
            }
            entries.deinit(self.allocator);
        }

        if (raw.len != 0) {
            var lines = std.mem.splitScalar(u8, registryText(raw), '\n');
            while (lines.next()) |line| {
                const parsed = try parseRegistryLine(arena.allocator(), line);

                const snapshot_path = try self.allocator.dupe(u8, parsed.snapshot_path);
                errdefer self.allocator.free(snapshot_path);
                const wal_path = try self.allocator.dupe(u8, parsed.wal_path);
                errdefer self.allocator.free(wal_path);

                try entries.append(self.allocator, .{
                    .host_idx = parsed.host_idx,
                    .snapshot_path = snapshot_path,
                    .wal_path = wal_path,
                    .state = parsed.state,
                });
            }
        }
        return try entries.toOwnedSlice(self.allocator);
    }

    /// Releases the entries `loadRegistry` returned with their paths.
    pub fn freeRegistry(self: *Self, entries: []RegistryEntry) void {
        for (entries) |entry| {
            self.allocator.free(entry.snapshot_path);
            self.allocator.free(entry.wal_path);
        }
        self.allocator.free(entries);
    }

    /// Rewrites one index's registry with `entry` as its newest line: read,
    /// compact, append, sync the staging file, rename it over the fixed name.
    ///
    /// This is the elephant's whole rewrite (§2.4), not an append — there is
    /// no append that could tear. The compaction keeps the last
    /// `snapshots.registry_keep` lines per hosted host and drops inert ones;
    /// kept lines are re-emitted verbatim. The `fdatasync` of the staging file
    /// is the commit point and precedes the completion message; the rename
    /// needs no directory sync, since after any crash either the old or the
    /// new content stands whole. `entry` borrows its paths for the render.
    pub fn rewriteRegistry(self: *Self, index_idx: u16, entry: RegistryEntry) !void {
        const read = try self.readRegistryRaw(index_idx);
        defer if (read) |bytes| self.allocator.free(bytes);
        const raw = read orelse "";

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);

        const keep: usize = @intCast(self.cfg.snapshots.registry_keep);
        const hosts = self.cfg.wal.hosts();

        // Compact by host, in host order: the last `keep` lines of each hosted
        // host survive, in their original order.
        if (raw.len != 0) {
            var host: u32 = 0;
            while (host < hosts) : (host += 1) {
                var total: usize = 0;
                var lines = std.mem.splitScalar(u8, registryText(raw), '\n');
                while (lines.next()) |line| {
                    const parsed = try parseRegistryLine(arena.allocator(), line);
                    if (@as(u32, parsed.host_idx) == host) total += 1;
                }
                if (total == 0) continue;

                var skip = if (total > keep) total - keep else 0;
                lines = std.mem.splitScalar(u8, registryText(raw), '\n');
                while (lines.next()) |line| {
                    const parsed = try parseRegistryLine(arena.allocator(), line);
                    if (@as(u32, parsed.host_idx) != host) continue;
                    if (skip > 0) {
                        skip -= 1;
                        continue;
                    }
                    try out.appendSlice(self.allocator, line);
                    try out.append(self.allocator, '\n');
                }
            }
        }

        const rendered = try std.fmt.allocPrint(
            self.allocator,
            "{{\"host_idx\":{d},\"snapshot_path\":\"{s}\",\"wal_path\":\"{s}\",\"state\":{d}}}\n",
            .{ entry.host_idx, entry.snapshot_path, entry.wal_path, entry.state },
        );
        defer self.allocator.free(rendered);
        try out.appendSlice(self.allocator, rendered);

        try self.ensureIndexDir(index_idx);

        const pending_path = try self.registryPendingPath(index_idx);
        defer self.allocator.free(pending_path);

        const fd_raw = std.os.linux.open(pending_path, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .TRUNC = true,
        }, 0o644);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        const fd: posix.fd_t = @intCast(fd_raw);

        res_handle.writeAll(fd, out.items) catch |err| {
            _ = std.os.linux.close(fd);
            return err;
        };
        res_handle.syncAll(fd) catch |err| {
            _ = std.os.linux.close(fd);
            return err;
        };
        const closed = std.os.linux.errno(std.os.linux.close(fd));
        if (closed != .SUCCESS) return std.posix.unexpectedErrno(closed);

        // The seam: the staging file and its `fdatasync` are the commit point,
        // and failing here leaves the fixed name's previous content whole.
        if (self.test_fail_registry_rename) return error.RegistryRenameFailed;

        const fixed_path = try self.registryPath(index_idx);
        defer self.allocator.free(fixed_path);

        const renamed = std.os.linux.errno(std.os.linux.rename(pending_path, fixed_path));
        if (renamed != .SUCCESS) return std.posix.unexpectedErrno(renamed);
    }

    /// Reads one index's registry file whole, `null` when it does not exist.
    fn readRegistryRaw(self: *Self, index_idx: u16) !?[]u8 {
        const path = try self.registryPath(index_idx);
        defer self.allocator.free(path);

        const fd = self.walOpenFile(path, false, false) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer _ = std.os.linux.close(fd);

        const size = try res_handle.fileSize(fd);
        if (size == 0) return try self.allocator.alloc(u8, 0);

        const bytes = try self.allocator.alloc(u8, @intCast(size));
        errdefer self.allocator.free(bytes);

        try res_handle.readFully(fd, bytes, 0);
        return bytes;
    }

    /// The registry's line text: the file minus its one trailing newline, so
    /// the split yields no empty final line to parse.
    fn registryText(raw: []const u8) []const u8 {
        if (std.mem.endsWith(u8, raw, "\n")) return raw[0 .. raw.len - 1];
        return raw;
    }

    /// Parses one registry line, `error.RegistryCorrupt` for anything that is
    /// not the pinned four-key shape.
    fn parseRegistryLine(allocator: std.mem.Allocator, line: []const u8) !RegistryLine {
        if (line.len == 0) return error.RegistryCorrupt;
        return std.json.parseFromSliceLeaky(RegistryLine, allocator, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.RegistryCorrupt,
        };
    }

    /// Returned when `getRingIdx` is not used properly.
    pub const RoleDistributionError = error{
        /// When we did too much `getRingIdx` exceeding an amount of planned subjects (fronts, indexes, elephants).
        Overflow,
    };

    /// Returns the `ring_idx` this thread takes from the rolling counter. The
    /// layout is flat: ring zero is the front, the next `indexes` rings are the
    /// indexes and the tail belongs to the elephants.
    ///
    /// ```
    /// when ring_idx {
    ///   0 => .front
    ///   [1, 1 + indexes) => .index
    ///   [1 + indexes, 1 + indexes + elephants) => .elephant
    /// }
    /// ```
    ///
    /// The role itself is derived by `roleOf` from the returned index.
    pub fn getRingIdx(self: *Self) RoleDistributionError!u16 {
        const role_idx = @atomicRmw(u32, &self.rolling_role_idx, .Add, 1, .monotonic);
        // role_idx never overflows 0xFFFF as was checked by the config validation.
        const idx: u16 = @truncate(role_idx);
        if (idx >= self.subjectCount()) return RoleDistributionError.Overflow;
        return idx;
    }

    fn subjectCount(self: *const Self) u16 {
        return 1 + self.cfg.indexes + self.cfg.elephants;
    }

    /// Returns the role of the thread owning `ring_idx`. Every subject has a
    /// role, and `ring_idx` is always in `[0, subjects)` because both the
    /// spawning side and `getRingIdx` guarantee it. Public so the process
    /// thread can name its workers without reading anything back from them.
    pub fn roleOf(self: *const Self, ring_idx: u16) Role {
        if (ring_idx == 0) return .{ .front = .{ .ring_idx = 0 } };
        if (ring_idx <= self.cfg.indexes) {
            return .{ .index = .{ .ring_idx = ring_idx, .inbox_idx = ring_idx - 1 } };
        }
        const first_elephant: u32 = 1 + self.cfg.indexes;
        if (ring_idx < first_elephant + self.cfg.elephants) {
            return .{ .elephant = .{ .ring_idx = ring_idx } };
        }
        unreachable;
    }

    /// Whether the index at `index_idx` takes new connections (§6). The read
    /// takes no lock: the flag is one store away from the index thread, and a
    /// stale `true` only routes one connection that the receiver refuses.
    pub fn accepts(self: *const Self, index_idx: u16) bool {
        return self.accepting[index_idx].value.load(.acquire);
    }

    /// Sets the accept gate of one index. Called by the index's own thread.
    pub fn setAccepting(self: *Self, index_idx: u16, value: bool) void {
        self.accepting[index_idx].value.store(value, .release);
    }

    /// Initializes a ring and its related stuff for a thread with the given ring index.
    pub fn initRing(self: *Self, ring_idx: u32, weight: u32) !void {
        return self.initGivenRing(&self.rings[ring_idx], weight);
    }

    fn initGivenRing(self: *Self, stuff: *RingStuff, weight: u32) !void {
        stuff.ready = false;
        stuff.wheel_scratch = &.{};
        try self.ring_factory.acquireRing(&stuff.ring, self.cfg.queue_depth, weight);
        errdefer stuff.ring.deinit();
        stuff.ring.streamedSQ(&stuff.sqstream);
        try stuff.slots.init(self.allocator, self.cfg.ring_slots_capacity);
        errdefer stuff.slots.deinit();
        stuff.wheel = try RingStuff.Wheel.init(self.allocator);
        stuff.ready = true;
    }

    /// Closes a descriptor owned by the caller; `-1` is a no-op.
    pub fn closeFd(self: *Self, fd: posix.fd_t) void {
        _ = self;
        if (fd >= 0) _ = std.os.linux.close(fd);
    }

    /// Closes a descriptor and reports the errno; `-1` reports success.
    pub fn closeFdReporting(self: *Self, fd: posix.fd_t) std.os.linux.E {
        _ = self;
        if (fd < 0) return .SUCCESS;
        return std.os.linux.errno(std.os.linux.close(fd));
    }

    /// Retires a descriptor through the ring so its completion is
    /// attributable. A slot or push failure falls back to a direct close.
    pub fn closeViaRing(self: *Self, ring: *RingStuff, task: slots.TaskCtx, fd: posix.fd_t) void {
        _ = self;
        if (fd < 0) return;
        const task_idx = ring.slots.add(task) catch {
            _ = std.os.linux.close(fd);
            return;
        };
        ring.ring.pushClose(task_idx, fd, .{}) catch {
            ring.slots.del(task_idx);
            _ = std.os.linux.close(fd);
        };
    }

    /// Adopts a descriptor number as an owned handle.
    pub fn adoptFd(self: *Self, fd: posix.fd_t) res_handle.FileHandle {
        _ = self;
        return res_handle.adopt(fd);
    }

    /// Hands the owned descriptor to the caller; the handle empties.
    pub fn takeFd(self: *Self, held: *res_handle.FileHandle) posix.fd_t {
        _ = self;
        return res_handle.take(held);
    }

    /// Drops the handle because the called method took ownership of the
    /// number; nothing is closed here.
    pub fn disownFd(self: *Self, held: *res_handle.FileHandle) void {
        _ = self;
        _ = res_handle.take(held);
    }

    /// Closes an owned handle and reports the errno; a no-op while empty.
    pub fn closeHeld(self: *Self, held: *res_handle.FileHandle) std.os.linux.E {
        _ = self;
        return res_handle.close(held);
    }

    /// Reads a socket handle's number without taking ownership; valid for a
    /// borrowed descriptor only.
    pub fn borrowSocket(self: *Self, sock: *const res_handle.SocketHandle) posix.fd_t {
        _ = self;
        return res_handle.borrow(sock);
    }

    /// Adopts a socket number as an owned handle.
    pub fn adoptSocket(self: *Self, fd: posix.fd_t) res_handle.SocketHandle {
        _ = self;
        return res_handle.adopt(fd);
    }

    /// Hands the owned socket to the caller; the handle empties.
    pub fn takeSocket(self: *Self, sock: *res_handle.SocketHandle) posix.fd_t {
        _ = self;
        return res_handle.take(sock);
    }

    /// Drops the handle because the called method took ownership of the
    /// number; nothing is closed here.
    pub fn disownSocket(self: *Self, sock: *res_handle.SocketHandle) void {
        _ = self;
        _ = res_handle.take(sock);
    }

    /// Moves ownership between two socket handles: `dst` receives the number
    /// and `src` empties. The caller must have released `dst` first.
    pub fn moveSocket(self: *Self, dst: *res_handle.SocketHandle, src: *res_handle.SocketHandle) void {
        _ = self;
        res_handle.move(dst, src);
    }

    /// Closes an owned socket; a no-op while empty.
    pub fn closeSocket(self: *Self, sock: *res_handle.SocketHandle) void {
        _ = self;
        _ = res_handle.close(sock);
    }

    /// Retires an owned socket through the ring so its completion is
    /// attributable; the handle empties and a slot or push failure falls back
    /// to a direct close.
    pub fn closeSocketViaRing(
        self: *Self,
        ring: *RingStuff,
        task: slots.TaskCtx,
        sock: *res_handle.SocketHandle,
    ) void {
        self.closeViaRing(ring, task, self.takeSocket(sock));
    }

    /// Opens a non-blocking client socket for a peer dial.
    pub fn dialTcp(self: *Self) !res_handle.SocketHandle {
        _ = self;
        return res_handle.adopt(try zigring.createTCPClientSocket(null));
    }

    /// One index's client-connection pool. The caller must pass an
    /// `inbox_idx` the config's `indexes` covers, which every role derivation
    /// already guarantees.
    pub fn clientPool(self: *Self, index_idx: u16) *ClientPool {
        return &self.client_pools[index_idx];
    }

    /// Allocates one index's connection pool: `max_client_conns` slots with two
    /// buffers each. The index thread calls it once before its service loop, so
    /// two pools never race for the same storage.
    pub fn initClientPool(self: *Self, index_idx: u16) !void {
        const count: usize = self.cfg.max_client_conns;
        const conns = try self.allocator.alloc(ClientConn, count);
        errdefer self.allocator.free(conns);
        const bufs = try self.allocator.alloc(u8, count * 2 * client_frame_stride);
        errdefer self.allocator.free(bufs);
        const free = try self.allocator.alloc(u16, count);
        errdefer self.allocator.free(free);
        const pending = try self.allocator.alloc(PendingDial, count);
        errdefer self.allocator.free(pending);

        self.client_pools[index_idx].init(conns, free, pending, bufs);
    }

    /// Allocates the front's greeting buffers, one stride per hand-off entry.
    pub fn initHandshakeBufs(self: *Self) !void {
        if (self.client_handshake_bufs.len != 0) return;
        self.client_handshake_bufs = try self.allocator.alloc(
            u8,
            @as(usize, self.cfg.pendingHandoffs()) * client_frame_stride,
        );
    }

    /// The front's greeting buffer of one hand-off entry: one frame and its
    /// prefix, borrowed for the life of the front.
    pub fn handshakeBuffer(self: *Self, entry: usize) []u8 {
        const base = entry * client_frame_stride;
        return self.client_handshake_bufs[base..][0..client_frame_stride];
    }

    /// Registers the ring's fixed-file table with `max_client_conns` empty
    /// slots. The table is what lets a connection arrive or leave for the cost
    /// of one slot update instead of a whole re-registration.
    pub fn registerClientFiles(self: *Self, ring: *RingStuff) !void {
        const empty = try self.allocator.alloc(posix.fd_t, self.cfg.max_client_conns);
        defer self.allocator.free(empty);
        @memset(empty, -1);
        try ring.ring.registerFiles(empty);
    }

    /// Puts `fd` into `slot` of the ring's fixed-file table.
    pub fn updateClientFile(self: *Self, ring: *RingStuff, slot: u16, fd: posix.fd_t) !void {
        _ = self;
        return ring.ring.updateFiles(slot, &[_]posix.fd_t{fd});
    }

    /// Empties `slot` of the ring's fixed-file table without closing the
    /// descriptor the table held: only the controller's handle is closed.
    pub fn clearClientFile(self: *Self, ring: *RingStuff, slot: u16) void {
        _ = self;
        ring.ring.updateFiles(slot, &[_]posix.fd_t{-1}) catch {};
    }

    /// Drops the registered table. Explicit rather than left to `Ring.deinit`,
    /// whose release is asynchronous: the port a registered listener held stays
    /// busy until the poller thread is gone.
    pub fn unregisterClientFiles(self: *Self, ring: *RingStuff) void {
        _ = self;
        ring.ring.unregisterFiles() catch {};
    }

    /// Creates, binds and listens on the server socket described by the
    /// config. The descriptor is owned by the controller's process thread and
    /// is shared with all fronts through `START_WORK`.
    pub fn createServerSocket(self: *Self) !res_handle.SocketHandle {
        return self.createListener(self.cfg.bind, self.cfg.port);
    }

    /// Creates, binds and listens on the peer endpoint of the `cluster` block,
    /// which exists exactly when the replication group spans more than one
    /// host. The descriptor is owned by the process thread too and is handed
    /// to the fronts through a `PeerServerSocket` slot before `START_WORK`.
    pub fn createPeerServerSocket(self: *Self) !res_handle.SocketHandle {
        const cluster = self.cfg.cluster orelse return error.NoCluster;
        return self.createListener(self.cfg.bind, cluster.peer_port);
    }

    /// Binds `bind:port` and listens with the configured backlog.
    fn createListener(self: *Self, bind: []const u8, port: u16) !res_handle.SocketHandle {
        const cfg = self.cfg;

        // The config names an IPv4 endpoint; `localhost` is accepted as the
        // loopback spelling used by the default document.
        const ip = if (std.mem.eql(u8, bind, "localhost"))
            std.Io.net.Ip4Address.loopback(port)
        else
            try std.Io.net.Ip4Address.parse(bind, port);

        const fd = try zigring.createTCPServerSocket();
        errdefer _ = std.os.linux.close(fd);

        const addr = posix.sockaddr.in{
            .family = posix.AF.INET,
            .port = std.mem.nativeToBig(u16, ip.port),
            .addr = @bitCast(ip.bytes),
        };

        const bind_res = std.os.linux.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
        if (std.os.linux.errno(bind_res) != .SUCCESS) {
            return posix.unexpectedErrno(std.os.linux.errno(bind_res));
        }

        const listen_res = std.os.linux.listen(fd, cfg.accept_backlog);
        if (std.os.linux.errno(listen_res) != .SUCCESS) {
            return posix.unexpectedErrno(std.os.linux.errno(listen_res));
        }

        return res_handle.adopt(fd);
    }

    /// Blocks the stop signals in the calling thread, saves the mask in effect
    /// and creates the descriptor that reports them. The process thread calls
    /// this before any worker starts: pthreads inherit the mask, so no worker
    /// can swallow one.
    pub fn openStopGuard(self: *Self) !StopGuard {
        _ = self;
        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, posix.SIG.INT);
        posix.sigaddset(&mask, posix.SIG.TERM);
        posix.sigaddset(&mask, posix.SIG.HUP);

        var previous: posix.sigset_t = undefined;
        posix.sigprocmask(posix.SIG.BLOCK, &mask, &previous);

        const fd = posix.signalfd(-1, &mask, std.os.linux.SFD.CLOEXEC) catch |err| {
            posix.sigprocmask(posix.SIG.SETMASK, &previous, null);
            return err;
        };
        return .{ .mask = previous, .signal_fd = res_handle.adopt(fd) };
    }

    /// Blocks until a stop cause arrives on the guard's signal descriptor or
    /// the init ring (designs/SNAPSHOTS.md §2.4). The park does not spin:
    /// `poll` sleeps on both descriptors; that readiness read is use, the
    /// descriptor itself is owned by the guard.
    ///
    /// The init ring is idle after `waitForInitialized`, so its only expected
    /// completion is `ProcessStopRequestIdx`; anything else is dropped with a
    /// log line rather than trusted.
    pub fn awaitStopCause(self: *Self, guard: *const StopGuard, ring: *RingStuff) !StopCause {
        _ = self;
        const signal_fd = res_handle.borrow(&guard.signal_fd);
        var fds = [2]posix.pollfd{
            // The signal descriptor first: a stop signal outranks a stop request.
            .{ .fd = signal_fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = ring.ring.fd, .events = posix.POLL.IN, .revents = 0 },
        };

        while (true) {
            _ = try posix.poll(&fds, -1);

            // A broken descriptor would make `poll` return at once forever.
            const broken = posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL;
            if (fds[0].revents & broken != 0) return error.SignalFdClosed;
            if (fds[1].revents & broken != 0) return error.InitRingClosed;

            if (fds[0].revents & posix.POLL.IN != 0) {
                var info: std.os.linux.signalfd_siginfo = undefined;
                const n = try posix.read(signal_fd, std.mem.asBytes(&info));
                if (n != @sizeOf(std.os.linux.signalfd_siginfo)) return error.SignalReadShort;
                return .{ .signal = info.signo };
            }

            if (fds[1].revents & posix.POLL.IN != 0) {
                while (ring.ring.popCQE()) |cqe| {
                    const task_idx = cqe.taskIdx();
                    if (task_idx == messages.ProcessStopRequestIdx) {
                        if (cqe.res < 0 or cqe.res > std.math.maxInt(u16)) {
                            std.debug.print("process-stop request has an invalid sender: {d}\n", .{cqe.res});
                            continue;
                        }
                        return .{ .process_stop = @intCast(cqe.res) };
                    }
                    std.debug.print("dropping unexpected init-ring completion {d}\n", .{task_idx});
                }
            }
        }
    }

    /// Closes the guard's descriptor and restores the mask that was in effect
    /// before `openStopGuard`.
    pub fn closeStopGuard(self: *Self, guard: *StopGuard) void {
        _ = self;
        _ = res_handle.close(&guard.signal_fd);
        posix.sigprocmask(posix.SIG.SETMASK, &guard.mask, null);
    }

    // ========================================================================
    // Index state: active sessions and the replay queue.
    //
    // Every behavioral function of the index state lives here because it needs
    // resources (memory and the compensator registry). The data sets are
    // thread-local and owned by the index thread's service loop; the methods
    // below are called only from that thread, except the dump, which the
    // elephant runs over a clone.
    // ========================================================================

    /// A session brought back from the replay queue: the freshly minted id and
    /// the active session inserted under it.
    pub const Reactivated = struct {
        new_id: u128,
        session: *state.Session,
    };

    pub const IndexError = error{
        OutOfMemory,
        UnknownSession,
        CorruptInput,
    };

    /// Initializes one data set. The caller assigns `st.state` before the
    /// first op; the loader's caller does the same from the snapshot's
    /// file-name tag. The order list starts with spare capacity and grows by
    /// doubling, so a create cannot fail once the allocator has room.
    pub fn initIndexState(self: *Self, st: *state.IndexState) !void {
        const applied = try self.allocator.alloc(u128, self.cfg.wal.hosts());
        errdefer self.allocator.free(applied);
        @memset(applied, 0);

        const order_cap: u32 = @max(4, self.cfg.wal.hosts());
        var order: state.OrderList = undefined;
        try order.init(self.allocator, order_cap);

        st.* = .{
            .state = 0,
            .sessions = state.SessionsMap.init(self.allocator),
            .replay_queue = replay_queue.ReplayQueue.init(self.allocator),
            .order = order,
            .applied = applied,
            .terminal = 0,
        };
    }

    /// Releases one data set: every active session, the map, the order list,
    /// the applied vector and every blob the replay queue still holds.
    pub fn deinitIndexState(self: *Self, st: *state.IndexState) void {
        var it = st.sessions.iterator();
        while (it.next()) |bucket| self.freeSession(bucket.val);
        st.sessions.deinit();
        st.replay_queue.deinit();
        st.order.deinit();
        self.allocator.free(st.applied);
        st.* = undefined;
    }

    // ========================================================================
    // Consensus storage: the per-index logs, their rings and the op-buffer
    // pool. One instance per index thread; no locks, because the index thread
    // is its only user.
    // ========================================================================

    pub const Consensus = struct {
        logs: []state.Log,
        buffers: []u8,
        free_slots: []u32,
        free_len: usize,
        exponent: u8,
    };

    pub const ConsensusError = error{
        InvalidHostCount,
        InvalidRingExponent,
    };

    /// Allocates the `F` logs of one index thread. Every log gets one operation
    /// ring and one status ring of `2^exponent`, both starting at position 1
    /// (position 0 is the WAL's padding sentinel). The op-buffer pool is one
    /// slab of `F * 2^exponent * FRAME_CAP` bytes, handed out and returned
    /// through `allocOpBuffer`/`freeOpBuffer`.
    pub fn initConsensus(self: *Self, host_count: u32, exponent: u8) !Consensus {
        if (host_count == 0) return error.InvalidHostCount;
        if (exponent < 4 or exponent > 14) return error.InvalidRingExponent;

        const size = @as(usize, 1) << @intCast(exponent);
        const hosts: usize = @intCast(host_count);

        const logs = try self.allocator.alloc(state.Log, hosts);
        var initialized: usize = 0;
        errdefer {
            for (logs[0..initialized]) |*log| self.deinitLog(log);
            self.allocator.free(logs);
        }
        while (initialized < hosts) : (initialized += 1) {
            try self.initLog(&logs[initialized], size);
        }

        const buffer_count = try std.math.mul(usize, hosts, size);
        const buffer_bytes = try std.math.mul(usize, buffer_count, cluster_transport.FRAME_CAP);
        const buffers = try self.allocator.alloc(u8, buffer_bytes);
        errdefer self.allocator.free(buffers);

        const free_slots = try self.allocator.alloc(u32, buffer_count);
        errdefer self.allocator.free(free_slots);
        for (free_slots, 0..) |*slot, i| {
            slot.* = @intCast(buffer_count - 1 - i);
        }

        return .{
            .logs = logs,
            .buffers = buffers,
            .free_slots = free_slots,
            .free_len = buffer_count,
            .exponent = exponent,
        };
    }

    pub fn deinitConsensus(self: *Self, consensus: *Consensus) void {
        for (consensus.logs) |*log| self.deinitLog(log);
        self.allocator.free(consensus.logs);
        self.allocator.free(consensus.buffers);
        self.allocator.free(consensus.free_slots);
        consensus.* = undefined;
    }

    fn initLog(self: *Self, log: *state.Log, size: usize) !void {
        const entries = try self.allocator.alloc(state.OpEntry, size);
        errdefer self.allocator.free(entries);

        const statuses = try self.allocator.alloc(state.StatusSlot, size);
        errdefer self.allocator.free(statuses);
        for (statuses) |*slot| slot.* = .{};

        log.* = .{
            .ring = try state.Ring(state.OpEntry).init(entries, 1),
            .status = try state.Ring(state.StatusSlot).init(statuses, 1),
            .registry = state.IsolationRegistry.init(self.allocator),
            .chains = state.ChainMap.init(self.allocator),
        };
    }

    fn deinitLog(self: *Self, log: *state.Log) void {
        if (log.base) |base| self.allocator.free(base.frontier);

        var it = log.chains.iterator();
        while (it.nextMut(&log.chains)) |bucket| {
            bucket.val.members.deinit(self.allocator);
            bucket.val.parked.deinit(self.allocator);
        }
        log.chains.deinit();
        log.registry.deinit();

        self.allocator.free(log.ring.slots);
        self.allocator.free(log.status.slots);
    }

    /// One `FRAME_CAP`-byte body buffer, or `OutOfMemory` when the pool is
    /// exhausted. The place check runs before this call, so an exhausted pool
    /// means the ring arithmetic is out of step with the pool budget.
    pub fn allocOpBuffer(self: *Self, consensus: *Consensus) ![]u8 {
        _ = self;
        if (consensus.free_len == 0) return error.OutOfMemory;
        consensus.free_len -= 1;
        const idx: usize = consensus.free_slots[consensus.free_len];
        const at = idx * cluster_transport.FRAME_CAP;
        return consensus.buffers[at..][0..cluster_transport.FRAME_CAP];
    }

    pub fn freeOpBuffer(self: *Self, consensus: *Consensus, buffer: []u8) void {
        _ = self;
        const base = @intFromPtr(consensus.buffers.ptr);
        const addr = @intFromPtr(buffer.ptr);
        std.debug.assert(addr >= base and buffer.len <= cluster_transport.FRAME_CAP);

        const offset = addr - base;
        std.debug.assert(offset % cluster_transport.FRAME_CAP == 0);
        const idx = offset / cluster_transport.FRAME_CAP;
        std.debug.assert(idx < consensus.free_slots.len);
        std.debug.assert(consensus.free_len < consensus.free_slots.len);

        consensus.free_slots[consensus.free_len] = @intCast(idx);
        consensus.free_len += 1;
    }

    /// What one applied session operation settled: the id a `create` minted, or
    /// the protocol code that rejected it. Both replicas reach the same
    /// outcome, so the author's answer and the mirror's state agree (§9).
    pub const Outcome = union(enum) {
        applied: ?u128,
        rejected: client_protocol.Code,
    };

    /// Whether `session_id` was minted on another index. Ids of this build carry
    /// no index field yet (the slice alone is the ordinal), so an unstamped id
    /// is never foreign; a stamped one is foreign unless it names this data
    /// set's own index.
    pub fn foreignSession(st: *const state.IndexState, session_id: u128) bool {
        const stamped = state.indexIdOf(session_id);
        if (stamped == 0) return false;
        return stamped != state.indexIdOf(st.state);
    }

    /// The stored size of one chunk, prefix included: the limit counts what a
    /// session actually keeps.
    fn chunkBytes(payload: []const u8) usize {
        return binary.uvarintLen(payload.len) + payload.len;
    }

    /// The session an op names, or null for one without an id in its payload.
    fn sessionIdOf(op: state.Op) ?u128 {
        return switch (op) {
            .create => null,
            .append => |value| value.session_id,
            .overwrite => |value| value.session_id,
            .close => |value| value.session_id,
            .restart_at => |value| value.session_id,
            .park => |value| value.session_id,
        };
    }

    /// Applies one accepted op. The caller (the consensus driver) has already
    /// set `st.state` to this op's state; `create` mints the session id from
    /// it. The four refusals the design names are outcomes, not errors: the
    /// record stays on the log and every replica reads the same result.
    pub fn applyIndexOp(self: *Self, st: *state.IndexState, op: state.Op) IndexError!Outcome {
        const outcome = try self.applyOpBody(st, op);
        // A settled operation frees its session's half-duplex slot, whether it
        // was applied or refused.
        if (sessionIdOf(op)) |id| {
            if (st.sessions.get(id)) |session| session.state = .ExpectOp;
        }
        return outcome;
    }

    fn applyOpBody(self: *Self, st: *state.IndexState, op: state.Op) IndexError!Outcome {
        const limit = self.sessionLimit();
        switch (op) {
            .create => |create| {
                // Validate before any state change: an unknown name rejects
                // the op and leaves the data set exactly as it was.
                if (!self.validateCompensator(create.compensator)) return .{ .rejected = .unknown_compensator };

                const id = st.state;
                const chunk_len = chunkBytes(create.payload);
                if (chunk_len > limit) return .{ .rejected = .session_too_large };

                const compensator = try self.allocator.dupe(u8, create.compensator);
                errdefer self.allocator.free(compensator);

                const backing = try self.allocator.alloc(u8, chunk_len);
                errdefer self.allocator.free(backing);
                const written = binary.putUvarint(backing, create.payload.len) catch unreachable;
                @memcpy(backing[written..][0..create.payload.len], create.payload);

                const session = try self.allocator.create(state.Session);
                errdefer self.allocator.destroy(session);
                session.* = .{
                    .id = id,
                    .index_idx = id,
                    .upgrade_idx = id,
                    // The create is applied, but its answer (and with it the
                    // flush the client waits for) is still to come.
                    .state = .ExpectAcceptedFlush,
                    .data = .{
                        .original_id = id,
                        .compensator = compensator,
                        .retry_count = 0,
                        .data = .{ .backing = backing, .len = chunk_len },
                    },
                };

                session.order_idx = try st.order.push(id);
                errdefer st.order.remove(session.order_idx);
                try st.sessions.put(id, session);
                return .{ .applied = id };
            },
            .append => |append| {
                if (foreignSession(st, append.session_id)) return .{ .rejected = .foreign_index };
                const session = st.sessions.get(append.session_id) orelse
                    return .{ .rejected = .unknown_session };

                const chunk_len = chunkBytes(append.payload);
                const new_len = std.math.add(usize, session.data.data.len, chunk_len) catch
                    return .{ .rejected = .session_too_large };

                // The limit is checked before the session changes: a refused
                // append leaves it byte for byte as it was.
                if (new_len > limit) return .{ .rejected = .session_too_large };

                if (new_len > session.data.data.backing.len) {
                    var new_capacity = @max(session.data.data.backing.len, 16);
                    while (new_capacity < new_len) {
                        new_capacity = std.math.mul(usize, new_capacity, 2) catch new_len;
                    }
                    session.data.data.backing = try self.allocator.realloc(
                        session.data.data.backing,
                        new_capacity,
                    );
                }

                const at = session.data.data.len;
                const written = binary.putUvarint(session.data.data.backing[at..], append.payload.len) catch unreachable;
                @memcpy(session.data.data.backing[at + written ..][0..append.payload.len], append.payload);
                session.data.data.len = new_len;
                return .{ .applied = null };
            },
            .overwrite => |overwrite| {
                if (foreignSession(st, overwrite.session_id)) return .{ .rejected = .foreign_index };
                const session = st.sessions.get(overwrite.session_id) orelse
                    return .{ .rejected = .unknown_session };

                const chunk_len = chunkBytes(overwrite.payload);
                if (chunk_len > limit) return .{ .rejected = .session_too_large };

                const backing = try self.allocator.alloc(u8, chunk_len);
                errdefer self.allocator.free(backing);
                const written = binary.putUvarint(backing, overwrite.payload.len) catch unreachable;
                @memcpy(backing[written..][0..overwrite.payload.len], overwrite.payload);

                self.allocator.free(session.data.data.backing);
                session.data.data = .{ .backing = backing, .len = chunk_len };
                return .{ .applied = null };
            },
            .close => |close| {
                if (foreignSession(st, close.session_id)) return .{ .rejected = .foreign_index };
                if (st.sessions.get(close.session_id)) |session| {
                    if (session.order_idx != 0) st.order.remove(session.order_idx);
                    _ = st.sessions.remove(close.session_id);
                    self.freeSession(session);
                } else if (try st.replay_queue.removeSessionId(close.session_id)) |blob| {
                    self.allocator.free(blob);
                } else {
                    return .{ .rejected = .unknown_session };
                }
                return .{ .applied = null };
            },
            .restart_at => |restart| {
                // The due time is the record author's: applying it never reads
                // the clock, so two replicas park into the same queue order.
                if (foreignSession(st, restart.session_id)) return .{ .rejected = .foreign_index };
                self.parkSession(st, restart.session_id, restart.retry_time, false) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .rejected = .unknown_session },
                };
                return .{ .applied = null };
            },
            .park => |park| {
                if (foreignSession(st, park.session_id)) return .{ .rejected = .foreign_index };
                self.parkSession(st, park.session_id, park.retry_time, park.bump) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .rejected = .unknown_session },
                };
                return .{ .applied = null };
            },
        }
    }

    /// The stored-byte cap of one session, from the config.
    pub fn sessionLimit(self: *const Self) usize {
        return std.math.cast(usize, self.cfg.session_max_bytes.value64() catch 0) orelse std.math.maxInt(usize);
    }

    /// Turns the outcome of one applied record into the answer its connection
    /// waits for. A position this index did not record (a foreign log, a
    /// session of another index) answers nothing.
    pub fn noteOutcome(self: *Self, index_idx: u16, host: u8, position: u64, outcome: Outcome) void {
        if (index_idx >= self.client_pools.len) return;
        const pool = &self.client_pools[index_idx];
        const pending = pool.takePendingOp(host, position) orelse return;

        const session_id = switch (outcome) {
            .applied => |minted| minted orelse pending.session_id,
            .rejected => pending.session_id,
        };
        pool.pushAnswer(.{
            .generation = pending.generation,
            .conn_idx = pending.conn_idx,
            .op = pending.op,
            .session_id = session_id,
            .correlation_id = pending.correlation_id,
            .err = switch (outcome) {
                .applied => null,
                .rejected => |code| code,
            },
        });
    }

    /// Moves one active session into the data set's replay queue with the
    /// given absolute due time. `bump` raises `retry_count`: only a failed
    /// delivery, whose attempt had already started, says so.
    fn parkSession(
        self: *Self,
        st: *state.IndexState,
        session_id: u128,
        retry_time: u64,
        bump: bool,
    ) !void {
        const session = st.sessions.get(session_id) orelse
            return error.UnknownSession;

        if (bump) session.data.retry_count +|= 1;

        const sd_bytes = try self.encodeSessionData(&session.data);
        defer self.allocator.free(sd_bytes);

        const blob = try self.makeReplayBlob(retry_time, session_id, sd_bytes);
        defer self.allocator.free(blob);

        try st.replay_queue.push(blob);

        // The session's content lives in the blob now.
        if (session.order_idx != 0) st.order.remove(session.order_idx);
        _ = st.sessions.remove(session_id);
        self.freeSession(session);
    }

    /// The head drain: take the first blob out of the queue, decode it, mint
    /// the envelope a fresh id from `st.state`, and re-insert it as an active
    /// session. No time logic inside; the caller compared the head's recorded
    /// retry time against its own clock. Deterministic: the same queue and the
    /// same state yield the same result.
    pub fn popReplayHead(self: *Self, st: *state.IndexState) !?Reactivated {
        const blob = (try st.replay_queue.pop()) orelse return null;
        const reactivated = try self.installReplayBlob(st, blob, st.state);
        return reactivated;
    }

    /// The compensation apply: takes the blob of `original_id` out of the
    /// queue and installs it under `new_id`, the slice of the applying record.
    /// A missing blob is not a duplicate to ignore: the record was committed
    /// exactly once, so its session must still be waiting.
    pub fn compensateSession(
        self: *Self,
        st: *state.IndexState,
        new_id: u128,
        original_id: u128,
    ) !?Reactivated {
        const blob = (try st.replay_queue.removeSessionId(original_id)) orelse return null;
        const reactivated = try self.installReplayBlob(st, blob, new_id);
        return reactivated;
    }

    /// Parking: the first `count` sessions of `source`'s order list move into
    /// `dest`'s replay queue with the due time the record carries. The
    /// session order is the order list's, and every session of one call gets
    /// the same due time. No clock is read: the author of the record computed
    /// the deadline, so every replica parks identically. Membership and
    /// payload are copied into the blob, so the runtime session is freed here.
    pub fn parkSessions(
        self: *Self,
        source: *state.IndexState,
        dest: *state.IndexState,
        count: u32,
        retry_time: u64,
    ) !void {
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const id = source.order.front() orelse return error.UnknownSession;
            const session = source.sessions.get(id) orelse return error.UnknownSession;

            const sd_bytes = try self.encodeSessionData(&session.data);
            defer self.allocator.free(sd_bytes);

            const blob = try self.makeReplayBlob(retry_time, session.id, sd_bytes);
            defer self.allocator.free(blob);

            try dest.replay_queue.push(blob);

            if (session.order_idx != 0) source.order.remove(session.order_idx);
            _ = source.sessions.remove(id);
            self.freeSession(session);
        }
    }

    /// Moves the first `count` blobs of `source`'s replay queue into `dest`'s
    /// queue. The blobs travel byte for byte: `SessionData` is not decoded and
    /// the due time is not recomputed, so the order survives by the queue's
    /// own `(retry_time, session_id)` pair.
    pub fn moveQueue(
        self: *Self,
        source: *state.IndexState,
        dest: *state.IndexState,
        count: usize,
    ) !void {
        // Refuse before moving anything: a half-moved queue would leave the
        // two data sets disagreeing with the record.
        if (source.replay_queue.count() < count) return error.CorruptInput;

        var i: usize = 0;
        while (i < count) : (i += 1) {
            const blob = (try source.replay_queue.pop()) orelse return error.UnknownSession;
            errdefer self.allocator.free(blob);
            try dest.replay_queue.push(blob);
            self.allocator.free(blob);
        }
    }

    /// Decodes one owned blob, creates the active session under `new_id` and
    /// inserts it into the map and the order list. Ownership of the blob is
    /// the caller's; this method frees it.
    fn installReplayBlob(self: *Self, st: *state.IndexState, blob: []u8, new_id: u128) !Reactivated {
        defer self.allocator.free(blob);

        if (blob.len < replay_queue.BLOB_HEAD + 1) return error.CorruptInput;

        const sd_len_res = try binary.getUvarint(blob[replay_queue.BLOB_HEAD..]);
        const sd_len = std.math.cast(usize, sd_len_res.value) orelse return error.CorruptInput;
        const body_off = replay_queue.BLOB_HEAD + sd_len_res.len;
        if (body_off > blob.len or blob.len - body_off != sd_len) return error.CorruptInput;

        const sd = try self.decodeSessionData(blob[body_off..][0..sd_len]);
        errdefer {
            self.allocator.free(sd.compensator);
            self.allocator.free(sd.data.backing);
        }

        const session = try self.allocator.create(state.Session);
        errdefer self.allocator.destroy(session);
        session.* = .{
            .id = new_id,
            .index_idx = new_id,
            .upgrade_idx = new_id,
            .wheel_idx = state.Session.no_wheel_handle,
            .state = .ExpectOp,
            .data = sd,
        };

        session.order_idx = try st.order.push(new_id);
        errdefer st.order.remove(session.order_idx);
        try st.sessions.put(new_id, session);
        return .{ .new_id = new_id, .session = session };
    }

    /// The whole-state dump. Sessions come in map iteration order; the queue
    /// is emitted in `(retry_time, session_id)` order. After the queue the
    /// consensus sections follow in the fixed layout of the format version:
    /// the order list, the terminal slice, the author log's isolation
    /// registry, its chain history, the applied horizons and the last `Base`
    /// of every log.
    pub fn dumpIndexState(
        self: *Self,
        st: *const state.IndexState,
        persisted: *const state.LogPersisted,
        out: *std.ArrayList(u8),
    ) !void {
        // The output rides the dump's own allocator: for a clone that is the
        // elephant's arena, so one reset releases the clone and the snapshot.
        const output_allocator = st.replay_queue.allocator;

        var version: [2]u8 = undefined;
        std.mem.writeInt(u16, &version, state.SNAPSHOT_VERSION, .little);
        try out.appendSlice(output_allocator, &version);

        var count_buf: [10]u8 = undefined;
        const count_len = try binary.putUvarint(&count_buf, st.sessions.count());
        try out.appendSlice(output_allocator, count_buf[0..count_len]);

        var it = st.sessions.iterator();
        while (it.next()) |bucket| {
            const sd_bytes = try self.encodeSessionData(&bucket.val.data);
            defer self.allocator.free(sd_bytes);

            try appendU128(out, output_allocator, bucket.key);

            var len_buf: [10]u8 = undefined;
            const len_len = try binary.putUvarint(&len_buf, sd_bytes.len);
            try out.appendSlice(output_allocator, len_buf[0..len_len]);
            try out.appendSlice(output_allocator, sd_bytes);
        }

        const queue_allocator = st.replay_queue.allocator;
        const handles = try @constCast(&st.replay_queue).snapshotHandles();
        defer queue_allocator.free(handles);
        std.mem.sort([]u8, handles, {}, blobLessThan);

        var queue_count_buf: [10]u8 = undefined;
        const queue_count_len = try binary.putUvarint(&queue_count_buf, handles.len);
        try out.appendSlice(output_allocator, queue_count_buf[0..queue_count_len]);
        for (handles) |blob| try out.appendSlice(output_allocator, blob);

        // 1. The order list, head first.
        const order_len = try binary.putUvarint(&count_buf, st.order.len());
        try out.appendSlice(output_allocator, count_buf[0..order_len]);
        var order_it = st.order.iterator();
        while (order_it.next()) |id| try appendU128(out, output_allocator, id);

        // 2. The terminal slice of the initial isolation.
        try appendU128(out, output_allocator, st.terminal);

        // 3. The registry of the dumped data set's author log.
        const registry_len = try binary.putUvarint(&count_buf, persisted.registry.len);
        try out.appendSlice(output_allocator, count_buf[0..registry_len]);
        for (persisted.registry) |record| {
            var host_buf: [1]u8 = undefined;
            _ = try binary.putScalar(&host_buf, record.host);
            try out.appendSlice(output_allocator, &host_buf);

            var epoch_buf: [4]u8 = undefined;
            _ = try binary.putScalar(&epoch_buf, record.epoch);
            try out.appendSlice(output_allocator, &epoch_buf);

            try appendU128(out, output_allocator, record.slice);

            var decided_buf: [1]u8 = undefined;
            _ = try binary.putScalar(&decided_buf, @as(u8, @intFromBool(record.decided)));
            try out.appendSlice(output_allocator, &decided_buf);
        }

        // 4. The chain history of the dumped data set's author log.
        const chain_len = try binary.putUvarint(&count_buf, persisted.chains.len);
        try out.appendSlice(output_allocator, count_buf[0..chain_len]);
        for (persisted.chains) |chain| {
            var key_buf: [1]u8 = undefined;
            _ = try binary.putScalar(&key_buf, chain.key.lost_host);
            try out.appendSlice(output_allocator, &key_buf);

            var epoch_buf: [4]u8 = undefined;
            _ = try binary.putScalar(&epoch_buf, chain.key.epoch);
            try out.appendSlice(output_allocator, &epoch_buf);

            try appendU128(out, output_allocator, chain.terminal);

            var position_buf: [4]u8 = undefined;
            _ = try binary.putScalar(&position_buf, chain.position);
            try out.appendSlice(output_allocator, &position_buf);

            var last_host_buf: [1]u8 = undefined;
            _ = try binary.putScalar(&last_host_buf, chain.last_host);
            try out.appendSlice(output_allocator, &last_host_buf);

            try appendU128(out, output_allocator, chain.last_state);

            var finished_buf: [1]u8 = undefined;
            _ = try binary.putScalar(&finished_buf, @as(u8, @intFromBool(chain.finished)));
            try out.appendSlice(output_allocator, &finished_buf);

            const members_len = try binary.putUvarint(&count_buf, chain.members.len);
            try out.appendSlice(output_allocator, count_buf[0..members_len]);
            for (chain.members) |slice| try appendU128(out, output_allocator, slice);

            const parked_len = try binary.putUvarint(&count_buf, chain.parked.len);
            try out.appendSlice(output_allocator, count_buf[0..parked_len]);
            for (chain.parked) |point| {
                var host_buf: [1]u8 = undefined;
                _ = try binary.putScalar(&host_buf, point.host);
                try out.appendSlice(output_allocator, &host_buf);
                try appendU128(out, output_allocator, point.slice);
            }
        }

        // 5. The applied horizons, `F` entries. A clone of an all-zero vector
        // carries no allocation, so the zeros are written here.
        const hosts = self.cfg.wal.hosts();
        if (st.applied.len == hosts) {
            for (st.applied) |slice| try appendU128(out, output_allocator, slice);
        } else {
            var i: u32 = 0;
            while (i < hosts) : (i += 1) try appendU128(out, output_allocator, 0);
        }

        // 6. The last `Base` of every log, the horizon map.
        const base_len = try binary.putUvarint(&count_buf, persisted.bases.len);
        try out.appendSlice(output_allocator, count_buf[0..base_len]);
        for (persisted.bases) |entry| {
            var host_buf: [1]u8 = undefined;
            _ = try binary.putScalar(&host_buf, entry.host);
            try out.appendSlice(output_allocator, &host_buf);

            try appendU128(out, output_allocator, entry.base.slice);

            const frontier_len = try binary.putUvarint(&count_buf, entry.base.frontier.len);
            try out.appendSlice(output_allocator, count_buf[0..frontier_len]);
            for (entry.base.frontier) |component| try appendU128(out, output_allocator, component);
        }
    }

    /// One loaded snapshot: the data set and the consensus sections that
    /// belong to the pair that wrote it. The caller installs the consensus
    /// part into the live logs with `installLogPersisted`.
    pub const LoadedIndex = struct {
        st: state.IndexState,
        log: state.LogPersisted = .{},
    };

    /// The inverse of `dumpIndexState`. Rejects unknown versions with
    /// `error.UnsupportedVersion` and every malformed byte sequence with
    /// `error.CorruptInput`, including a queue section that is not in queue
    /// order and a missing tail. The caller sets `st.state` afterwards from
    /// the snapshot file's name tag.
    pub fn loadIndexState(self: *Self, bytes: []const u8) !LoadedIndex {
        return self.loadIndexStateInner(bytes) catch |err| switch (err) {
            error.UnsupportedVersion, error.OutOfMemory => err,
            else => error.CorruptInput,
        };
    }

    fn loadIndexStateInner(self: *Self, bytes: []const u8) !LoadedIndex {
        if (bytes.len < 2) return error.CorruptInput;
        const version = std.mem.readInt(u16, bytes[0..2], .little);
        if (version != state.SNAPSHOT_VERSION) return error.UnsupportedVersion;

        var loaded: LoadedIndex = .{
            .st = undefined,
            .log = .{},
        };
        try self.initIndexState(&loaded.st);
        errdefer self.deinitIndexState(&loaded.st);
        errdefer self.freeLogPersisted(&loaded.log);

        var pos: usize = 2;

        const count_res = try binary.getUvarint(bytes[pos..]);
        pos += count_res.len;
        const count = std.math.cast(usize, count_res.value) orelse return error.CorruptInput;

        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (bytes.len - pos < 16) return error.CorruptInput;
            const id = std.mem.readInt(u128, bytes[pos..][0..16], .little);
            pos += 16;

            const len_res = try binary.getUvarint(bytes[pos..]);
            pos += len_res.len;
            const sd_len = std.math.cast(usize, len_res.value) orelse return error.CorruptInput;
            if (bytes.len - pos < sd_len) return error.CorruptInput;

            const sd = try self.decodeSessionData(bytes[pos..][0..sd_len]);
            pos += sd_len;

            const session = try self.allocator.create(state.Session);
            errdefer self.allocator.destroy(session);
            session.* = .{
                .id = id,
                .index_idx = id,
                .upgrade_idx = id,
                .wheel_idx = state.Session.no_wheel_handle,
                .state = .ExpectOp,
                .data = sd,
            };
            try loaded.st.sessions.put(id, session);
        }

        const queue_count_res = try binary.getUvarint(bytes[pos..]);
        pos += queue_count_res.len;
        const queue_count = std.math.cast(usize, queue_count_res.value) orelse return error.CorruptInput;

        var previous: ?[]const u8 = null;
        var q: usize = 0;
        while (q < queue_count) : (q += 1) {
            if (bytes.len - pos < replay_queue.BLOB_HEAD + 1) return error.CorruptInput;

            const sd_len_res = try binary.getUvarint(bytes[pos + replay_queue.BLOB_HEAD ..]);
            const sd_len = std.math.cast(usize, sd_len_res.value) orelse return error.CorruptInput;
            const blob_len = replay_queue.BLOB_HEAD + sd_len_res.len + sd_len;
            if (bytes.len - pos < blob_len) return error.CorruptInput;

            const blob = bytes[pos..][0..blob_len];
            if (previous) |prev| {
                if (replay_queue.blobOrder({}, @constCast(prev), @constCast(blob)) == .gt) {
                    return error.CorruptInput;
                }
            }

            try loaded.st.replay_queue.push(blob);
            previous = blob;
            pos += blob_len;
        }

        // 1. The order list. Every key names a session of this set, and the
        // list holds exactly the active sessions: a missing key or a repeat is
        // corruption, not a session outside the list.
        const order_res = try binary.getUvarint(bytes[pos..]);
        pos += order_res.len;
        const order_count = std.math.cast(usize, order_res.value) orelse return error.CorruptInput;
        if (order_count != count) return error.CorruptInput;
        if (!regionFits(bytes.len, pos, order_count, 16)) return error.CorruptInput;
        i = 0;
        while (i < order_count) : (i += 1) {
            const id = try binary.getU128(bytes[pos..]);
            pos += 16;

            const session = loaded.st.sessions.get(id) orelse return error.CorruptInput;
            if (session.order_idx != 0) return error.CorruptInput;
            const idx = try loaded.st.order.push(id);
            session.order_idx = idx;
        }

        // 2. The terminal slice.
        loaded.st.terminal = try binary.getU128(bytes[pos..]);
        pos += 16;

        // 3. The isolation registry.
        const registry_res = try binary.getUvarint(bytes[pos..]);
        pos += registry_res.len;
        const registry_count = std.math.cast(usize, registry_res.value) orelse return error.CorruptInput;
        if (registry_count != 0) {
            if (!regionFits(bytes.len, pos, registry_count, 22)) return error.CorruptInput;
            const registry = try self.allocator.alloc(state.IsolationRecord, registry_count);
            loaded.log.registry = registry;

            i = 0;
            while (i < registry_count) : (i += 1) {
                const host = try binary.getScalar(u8, bytes[pos..]);
                pos += 1;
                const epoch = try binary.getScalar(u32, bytes[pos..]);
                pos += 4;
                const slice = try binary.getU128(bytes[pos..]);
                pos += 16;
                const decided = try binary.getScalar(u8, bytes[pos..]);
                pos += 1;
                if (decided > 1) return error.CorruptInput;

                registry[i] = .{
                    .host = host,
                    .epoch = epoch,
                    .slice = slice,
                    .decided = decided != 0,
                };
            }
        }

        // 4. The chain history.
        const chain_res = try binary.getUvarint(bytes[pos..]);
        pos += chain_res.len;
        const chain_count = std.math.cast(usize, chain_res.value) orelse return error.CorruptInput;
        if (chain_count != 0) {
            if (!regionFits(bytes.len, pos, chain_count, 27)) return error.CorruptInput;

            var chains = try self.allocator.alloc(state.ChainPersisted, chain_count);
            @memset(chains, .{ .key = .{ .lost_host = 0, .epoch = 0 } });
            loaded.log.chains = chains;

            i = 0;
            while (i < chain_count) : (i += 1) {
                const lost_host = try binary.getScalar(u8, bytes[pos..]);
                pos += 1;
                const epoch = try binary.getScalar(u32, bytes[pos..]);
                pos += 4;
                const terminal = try binary.getU128(bytes[pos..]);
                pos += 16;
                const position = try binary.getScalar(u32, bytes[pos..]);
                pos += 4;
                const last_host = try binary.getScalar(u8, bytes[pos..]);
                pos += 1;
                const last_state = try binary.getU128(bytes[pos..]);
                pos += 16;
                const finished = try binary.getScalar(u8, bytes[pos..]);
                pos += 1;
                if (finished > 1) return error.CorruptInput;

                chains[i] = .{
                    .key = .{ .lost_host = lost_host, .epoch = epoch },
                    .terminal = terminal,
                    .position = position,
                    .last_host = last_host,
                    .last_state = last_state,
                    .finished = finished != 0,
                };

                const members_res = try binary.getUvarint(bytes[pos..]);
                pos += members_res.len;
                const members_count = std.math.cast(usize, members_res.value) orelse return error.CorruptInput;
                if (!regionFits(bytes.len, pos, members_count, 16)) return error.CorruptInput;
                if (members_count != 0) {
                    const members = try self.allocator.alloc(u128, members_count);
                    var m: usize = 0;
                    while (m < members_count) : (m += 1) {
                        members[m] = try binary.getU128(bytes[pos..]);
                        pos += 16;
                    }
                    chains[i].members = members;
                }

                const parked_res = try binary.getUvarint(bytes[pos..]);
                pos += parked_res.len;
                const parked_count = std.math.cast(usize, parked_res.value) orelse return error.CorruptInput;
                if (!regionFits(bytes.len, pos, parked_count, 17)) return error.CorruptInput;
                if (parked_count != 0) {
                    const parked = try self.allocator.alloc(state.ChainMember, parked_count);
                    var p: usize = 0;
                    while (p < parked_count) : (p += 1) {
                        const host = try binary.getScalar(u8, bytes[pos..]);
                        pos += 1;
                        const slice = try binary.getU128(bytes[pos..]);
                        pos += 16;
                        parked[p] = .{ .host = host, .slice = slice };
                    }
                    chains[i].parked = parked;
                }
            }
        }

        // 5. The applied horizons, `F` entries.
        const hosts = self.cfg.wal.hosts();
        if (bytes.len - pos < hosts * 16) return error.CorruptInput;
        std.debug.assert(loaded.st.applied.len == hosts);
        for (loaded.st.applied) |*slice| {
            slice.* = try binary.getU128(bytes[pos..]);
            pos += 16;
        }

        // 6. The last `Base` of every log.
        const base_res = try binary.getUvarint(bytes[pos..]);
        pos += base_res.len;
        const base_count = std.math.cast(usize, base_res.value) orelse return error.CorruptInput;
        if (base_count > hosts) return error.CorruptInput;
        if (base_count != 0) {
            const bases = try self.allocator.alloc(state.BaseEntry, base_count);
            @memset(bases, .{ .host = 0, .base = .{ .slice = 0, .frontier = &.{} } });
            loaded.log.bases = bases;

            i = 0;
            while (i < base_count) : (i += 1) {
                const host = try binary.getScalar(u8, bytes[pos..]);
                pos += 1;
                if (host >= hosts) return error.CorruptInput;
                const slice = try binary.getU128(bytes[pos..]);
                pos += 16;

                const frontier_res = try binary.getUvarint(bytes[pos..]);
                pos += frontier_res.len;
                const frontier_count = std.math.cast(usize, frontier_res.value) orelse return error.CorruptInput;
                if (frontier_count != hosts) return error.CorruptInput;
                if (!regionFits(bytes.len, pos, frontier_count, 16)) return error.CorruptInput;

                const frontier = try self.allocator.alloc(u128, frontier_count);
                var f: usize = 0;
                while (f < frontier_count) : (f += 1) {
                    frontier[f] = try binary.getU128(bytes[pos..]);
                    pos += 16;
                }
                bases[i] = .{ .host = host, .base = .{ .slice = slice, .frontier = frontier } };
            }
        }

        if (pos != bytes.len) return error.CorruptInput;
        loaded.st.state = 0;
        return loaded;
    }

    /// Releases the consensus sections a loaded snapshot owns.
    pub fn freeLogPersisted(self: *Self, persisted: *state.LogPersisted) void {
        for (persisted.bases) |entry| self.allocator.free(@constCast(entry.base.frontier));
        if (persisted.bases.len != 0) self.allocator.free(persisted.bases);
        for (persisted.chains) |chain| {
            if (chain.members.len != 0) self.allocator.free(@constCast(chain.members));
            if (chain.parked.len != 0) self.allocator.free(@constCast(chain.parked));
        }
        if (persisted.chains.len != 0) self.allocator.free(persisted.chains);
        if (persisted.registry.len != 0) self.allocator.free(@constCast(persisted.registry));
        persisted.* = .{};
    }

    /// Frees both halves of a loaded snapshot.
    pub fn deinitLoadedIndex(self: *Self, loaded: *LoadedIndex) void {
        self.deinitIndexState(&loaded.st);
        self.freeLogPersisted(&loaded.log);
    }

    /// The snapshot seam: deep-copies the own data set into the caller's
    /// arena. Every `Session` (the struct, the session-owned compensator name
    /// bytes, the `Buffer` backing of `data.data`) and every replay blob is
    /// copied into arena memory; the result shares no allocation with the live
    /// state. The caller releases the clone and the dump buffer together with
    /// one `arena.reset(.free_all)`.
    pub fn cloneIndexState(
        self: *Self,
        st: *const state.IndexState,
        arena: std.mem.Allocator,
    ) !state.IndexState {
        _ = self;
        var clone: state.IndexState = .{
            .state = st.state,
            .sessions = state.SessionsMap.init(arena),
            .replay_queue = replay_queue.ReplayQueue.init(arena),
            .order = state.OrderList.empty,
            .applied = &.{},
            .terminal = st.terminal,
        };

        var it = st.sessions.iterator();
        while (it.next()) |bucket| {
            const source = bucket.val;
            const session = try arena.create(state.Session);
            session.* = source.*;
            session.data.compensator = try arena.dupe(u8, source.data.compensator);
            session.data.data.backing = try arena.dupe(u8, source.data.data.backing);
            try clone.sessions.put(bucket.key, session);
        }

        // An empty order list and an all-zero applied vector carry no
        // information, so an empty data set stays allocation-free here; the
        // adopt failure paths depend on that.
        if (st.order.len() != 0) {
            try clone.order.init(arena, @max(4, st.order.len() + 1));
            var order_it = st.order.iterator();
            while (order_it.next()) |key| {
                const idx = try clone.order.push(key);
                if (clone.sessions.get(key)) |session| session.order_idx = idx;
            }
        }

        if (appliedHasData(st.applied)) clone.applied = try arena.dupe(u128, st.applied);

        const source_allocator = st.replay_queue.allocator;
        const handles = try @constCast(&st.replay_queue).snapshotHandles();
        defer source_allocator.free(handles);
        for (handles) |blob| try clone.replay_queue.push(blob);

        return clone;
    }

    fn appliedHasData(applied: []const u128) bool {
        for (applied) |slice| {
            if (slice != 0) return true;
        }
        return false;
    }

    /// Deep-copies the consensus sections one pair's snapshot carries into the
    /// caller's arena: the registry and chain history of the pair's own log
    /// and the last `Base` of every log. The clone shares no allocation with
    /// the live logs.
    pub fn cloneLogPersisted(
        self: *Self,
        logs: []const state.Log,
        host_idx: u8,
        arena: std.mem.Allocator,
    ) !state.LogPersisted {
        _ = self;
        if (logs.len == 0 or host_idx >= logs.len) return .{};
        const log = &logs[host_idx];

        var persisted: state.LogPersisted = .{};

        if (log.registry.count() != 0) {
            const registry = try arena.alloc(state.IsolationRecord, log.registry.count());
            var it = log.registry.iterator();
            var i: usize = 0;
            while (it.next()) |bucket| : (i += 1) registry[i] = bucket.val;
            persisted.registry = registry;
        }

        if (log.chains.count() != 0) {
            const chains = try arena.alloc(state.ChainPersisted, log.chains.count());
            var it = log.chains.iterator();
            var i: usize = 0;
            while (it.next()) |bucket| : (i += 1) {
                const chain = bucket.val;
                chains[i] = .{
                    .key = bucket.key,
                    .terminal = chain.terminal,
                    .position = chain.position,
                    .last_host = chain.last_host,
                    .last_state = chain.last_state,
                    .finished = chain.finished,
                    .members = try arena.dupe(u128, chain.members.items),
                    .parked = try arena.dupe(state.ChainMember, chain.parked.items),
                };
            }
            persisted.chains = chains;
        }

        var base_count: usize = 0;
        for (logs) |*other| {
            if (other.base != null) base_count += 1;
        }
        if (base_count != 0) {
            const bases = try arena.alloc(state.BaseEntry, base_count);
            var i: usize = 0;
            for (logs, 0..) |*other, host| {
                const base = other.base orelse continue;
                bases[i] = .{
                    .host = @intCast(host),
                    .base = .{
                        .slice = base.slice,
                        .frontier = try arena.dupe(u128, base.frontier),
                    },
                };
                i += 1;
            }
            persisted.bases = bases;
        }

        return persisted;
    }

    /// Installs a loaded snapshot's consensus sections into the live logs.
    /// The pair's own log takes the registry and the chain history; every
    /// log named by a `Base` entry gets its horizon map. The loader's memory
    /// stays its own: everything is copied here.
    pub fn installLogPersisted(
        self: *Self,
        logs: []state.Log,
        host_idx: u8,
        persisted: *const state.LogPersisted,
    ) !void {
        if (logs.len == 0 or host_idx >= logs.len) return;
        const log = &logs[host_idx];

        for (persisted.registry) |record| {
            if (record.host >= logs.len) return error.CorruptInput;
            const got = try log.registry.getOrPut(.{ .host = record.host, .epoch = record.epoch });
            got.value_ptr.* = record;
        }

        for (persisted.chains) |chain| {
            if (chain.key.lost_host >= logs.len) return error.CorruptInput;
            const got = try log.chains.getOrPut(chain.key);
            if (!got.found_existing) {
                got.value_ptr.* = .{
                    .terminal = chain.terminal,
                    .position = chain.position,
                    .last_host = chain.last_host,
                    .last_state = chain.last_state,
                    .finished = chain.finished,
                };
            }
            try got.value_ptr.members.appendSlice(self.allocator, chain.members);
            try got.value_ptr.parked.appendSlice(self.allocator, chain.parked);
        }

        for (persisted.bases) |entry| {
            if (entry.host >= logs.len) return error.CorruptInput;
            if (entry.base.frontier.len != logs.len) return error.CorruptInput;
            try self.installBase(&logs[entry.host], entry.base.slice, entry.base.frontier);
        }
    }

    /// Replaces one log's horizon map with a copy of `frontier`.
    pub fn installBase(
        self: *Self,
        log: *state.Log,
        slice: u128,
        frontier: []const u128,
    ) !void {
        if (log.base) |old| {
            if (slice <= old.slice) return;
        }
        const copy = try self.allocator.dupe(u128, frontier);
        if (log.base) |old| self.allocator.free(old.frontier);
        log.base = .{ .slice = slice, .frontier = copy };
        log.base_seq = slice;
    }

    /// Mints one snapshot procedure's job: the shell, its arena, and the two
    /// paths the procedure's files will carry.
    ///
    /// Both paths are rendered under the originating index's directory with
    /// the pair's identity and the tag `X` — the state at the first dispatch,
    /// fixed for the whole procedure (§2.3). The caller owns the job from here
    /// to `releaseSnapshotJob`; the arena is live and empty, and `clone` is
    /// undefined until the handler pass fills it.
    pub fn mintSnapshotJob(
        self: *Self,
        host_idx: u8,
        index_idx: u16,
        tag: u128,
        k: u32,
        ring_idx: u16,
    ) !*SnapshotJob {
        const job = try self.allocator.create(SnapshotJob);
        errdefer self.allocator.destroy(job);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();

        const dir = try self.indexDirPath(index_idx);
        defer self.allocator.free(dir);

        const wal_path = try wal.walPath(self.allocator, dir, host_idx, index_idx, tag);
        errdefer self.allocator.free(wal_path);
        const snapshot_path = try wal.snapshotPath(self.allocator, dir, host_idx, index_idx, tag);
        errdefer self.allocator.free(snapshot_path);

        job.* = .{
            .arena = arena,
            .clone = undefined,
            .host_idx = host_idx,
            .index_idx = index_idx,
            .ring_idx = ring_idx,
            .tag = tag,
            .k = k,
            .phase = .create_sent,
            .wal_path = wal_path,
            .snapshot_path = snapshot_path,
        };
        return job;
    }

    /// Releases a job the procedure is done with: the arena and anything the
    /// dump left in it, both paths, the shell.
    ///
    /// The terminal elephant is the only caller (§3.3, §3.4): the index thread
    /// stops dereferencing the job at its last dispatch.
    pub fn releaseSnapshotJob(self: *Self, job: *SnapshotJob) void {
        job.arena.deinit();
        self.allocator.free(job.wal_path);
        self.allocator.free(job.snapshot_path);
        self.allocator.destroy(job);
    }

    /// The next elephant ring, in round-robin order over all elephants.
    ///
    /// One atomic cursor shared by every dispatching thread: a procedure's
    /// successive picks land on different elephants, which is what the design
    /// wants, and the rarity of the tasks makes the contention a non-issue
    /// (§2.1). With one elephant there is no choice.
    pub fn nextElephantRing(self: *Self) u16 {
        std.debug.assert(self.cfg.elephants > 0);
        const first: u32 = 1 + self.cfg.indexes;
        const cursor = self.elephant_cursor.fetchAdd(1, .monotonic);
        return @intCast(first + cursor % self.cfg.elephants);
    }

    /// Resolves the config's `compensators` block into the registry. Names keep
    /// their config bytes; `id` is the alphabetical position from one, which is
    /// what every host derives independently from the same document. The
    /// digest is computed once here.
    fn fillCompensators(self: *Self, compensators: config.Compensators) !void {
        const entries = compensators.entries;
        self.compensator_names = try self.allocator.alloc([]const u8, entries.len);
        errdefer self.allocator.free(self.compensator_names);

        const endpoints = try self.allocator.alloc(state.CompensatorEndpoint, entries.len);
        defer self.allocator.free(endpoints);

        for (entries, 0..) |entry, idx| {
            const endpoint: state.CompensatorEndpoint = .{
                .name = entry.name,
                .id = @intCast(idx + 1),
                .addrs = entry.conns,
                .yellow = entry.policy.yellow,
                .red = entry.policy.red,
                .backpressure = entry.backpressure,
            };
            endpoints[idx] = endpoint;
            self.compensator_names[idx] = entry.name;
            try self.compensators.put(entry.name, endpoint);
        }

        self.compensators_digest = state.digestCompensators(endpoints);
    }

    /// Whether the name is configured. An empty name is always unknown: `0` is
    /// the "no name" id and the config cannot declare it.
    pub fn validateCompensator(self: *const Self, name: []const u8) bool {
        return self.compensatorIdOf(name) != 0;
    }

    /// The configured name's `compensator_id`, or `0` when the name is unknown.
    pub fn compensatorIdOf(self: *const Self, name: []const u8) u16 {
        if (name.len == 0) return 0;
        const endpoint = self.compensators.get(name) orelse return 0;
        return endpoint.id;
    }

    /// The configured endpoint, or null when the name is unknown.
    pub fn compensatorEndpoint(self: *const Self, name: []const u8) ?state.CompensatorEndpoint {
        return self.compensators.get(name);
    }

    /// The name behind a `compensator_id`, or null for `0` and for numbers
    /// outside the registry.
    pub fn compensatorNameOf(self: *const Self, id: u16) ?[]const u8 {
        if (id == 0 or id > self.compensator_names.len) return null;
        return self.compensator_names[id - 1];
    }

    /// Encodes the persisted part of a session: `original_id`,
    /// `uvarint(compensator.len) || compensator`, `retry_count`, and
    /// `uvarint(data.len) || data`.
    pub fn encodeSessionData(self: *Self, sd: *const state.SessionData) ![]u8 {
        const comp_len = binary.uvarintLen(sd.compensator.len);
        const data_len = binary.uvarintLen(sd.data.len);
        const total = 16 + comp_len + sd.compensator.len + 4 + data_len + sd.data.len;

        const buf = try self.allocator.alloc(u8, total);
        errdefer self.allocator.free(buf);

        var pos: usize = 0;
        std.mem.writeInt(u128, buf[pos..][0..16], sd.original_id, .little);
        pos += 16;

        pos += binary.putUvarint(buf[pos..], sd.compensator.len) catch unreachable;
        @memcpy(buf[pos..][0..sd.compensator.len], sd.compensator);
        pos += sd.compensator.len;

        std.mem.writeInt(u32, buf[pos..][0..4], sd.retry_count, .little);
        pos += 4;

        pos += binary.putUvarint(buf[pos..], sd.data.len) catch unreachable;
        @memcpy(buf[pos..][0..sd.data.len], sd.data.backing[0..sd.data.len]);
        pos += sd.data.len;

        std.debug.assert(pos == total);
        return buf;
    }

    /// Decodes a `SessionData` produced by `encodeSessionData`. The caller
    /// owns the compensator bytes and the buffer backing.
    pub fn decodeSessionData(self: *Self, bytes: []const u8) !state.SessionData {
        var pos: usize = 0;
        if (bytes.len < 16) return error.CorruptInput;

        const original_id = std.mem.readInt(u128, bytes[pos..][0..16], .little);
        pos += 16;

        const comp_res = try binary.getUvarint(bytes[pos..]);
        pos += comp_res.len;
        const comp_len = std.math.cast(usize, comp_res.value) orelse return error.CorruptInput;
        if (bytes.len - pos < comp_len) return error.CorruptInput;
        const compensator = try self.allocator.dupe(u8, bytes[pos..][0..comp_len]);
        errdefer self.allocator.free(compensator);
        pos += comp_len;

        if (bytes.len - pos < 4) return error.CorruptInput;
        const retry_count = std.mem.readInt(u32, bytes[pos..][0..4], .little);
        pos += 4;

        const data_res = try binary.getUvarint(bytes[pos..]);
        pos += data_res.len;
        const data_len = std.math.cast(usize, data_res.value) orelse return error.CorruptInput;
        if (bytes.len - pos < data_len) return error.CorruptInput;
        const backing = try self.allocator.dupe(u8, bytes[pos..][0..data_len]);
        errdefer self.allocator.free(backing);
        pos += data_len;

        if (pos != bytes.len) return error.CorruptInput;

        return .{
            .original_id = original_id,
            .compensator = compensator,
            .retry_count = retry_count,
            .data = .{ .backing = backing, .len = data_len },
        };
    }

    /// Builds a replay blob: the 24-byte head, then the length-prefixed
    /// `SessionData` codec bytes.
    pub fn makeReplayBlob(
        self: *Self,
        retry_time: u64,
        session_id: u128,
        sd_bytes: []const u8,
    ) ![]u8 {
        const total = replay_queue.BLOB_HEAD + binary.uvarintLen(sd_bytes.len) + sd_bytes.len;
        const blob = try self.allocator.alloc(u8, total);
        errdefer self.allocator.free(blob);

        std.mem.writeInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], retry_time, .little);
        std.mem.writeInt(u128, blob[replay_queue.SESSION_ID_OFF..][0..16], session_id, .little);

        const written = binary.putUvarint(blob[replay_queue.BLOB_HEAD..], sd_bytes.len) catch unreachable;
        const body = replay_queue.BLOB_HEAD + written;
        @memcpy(blob[body..][0..sd_bytes.len], sd_bytes);

        return blob;
    }

    fn freeSession(self: *Self, session: *state.Session) void {
        self.allocator.free(session.data.compensator);
        self.allocator.free(session.data.data.backing);
        self.allocator.destroy(session);
    }

    fn blobLessThan(_: void, a: []u8, b: []u8) bool {
        return replay_queue.blobOrder({}, a, b) == .lt;
    }
};

/// CLOCK_REALTIME nanoseconds. The queue's due times must survive a dump and
/// reload across a restart, so monotonic is wrong here; zigring's
/// `monotonicNs()` is deliberately not used.
pub fn nowRealtimeNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    const res = std.os.linux.clock_gettime(.REALTIME, &ts);
    if (res != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Appends one little-endian `u128` to a dump.
fn appendU128(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u128) !void {
    var buf: [16]u8 = undefined;
    _ = try binary.putU128(&buf, value);
    try out.appendSlice(allocator, &buf);
}

/// Whether `count` fixed-width records of `stride` bytes fit in `bytes` from
/// `pos`. A count read from a corrupted snapshot must fail as `CorruptInput`,
/// not overflow the span computation and trap.
fn regionFits(bytes_len: usize, pos: usize, count: usize, stride: usize) bool {
    if (pos > bytes_len) return false;
    const span = std.math.mul(usize, count, stride) catch return false;
    return bytes_len - pos >= span;
}

/// Fixed context of one working thread, handed to it at spawn time. The role
/// is derived by the thread itself from the rolling counter and never leaves
/// its stack.
pub const ThreadContext = struct {
    ctrl: *Controller,
    /// The slot this thread was spawned into, which is also the `ring_idx` it
    /// must compute. Kept for the startup cross-check only.
    spawn_idx: u16,
};

/// Thread role description.
pub const Role = union(enum) {
    /// The single front, always at ring zero.
    front: struct {
        ring_idx: u16,
    },
    /// One index thread. `inbox_idx` is its protocol number, not its array
    /// position: it is the `index_idx` of `PeerLink`, the WAL batch key and
    /// the `IndexState` slot. It equals `ring_idx - 1`, but receivers match on
    /// this field.
    index: struct {
        ring_idx: u16,
        inbox_idx: u16,
    },
    elephant: struct {
        ring_idx: u16,
    },

    /// The slot this role occupies in every per-thread shared array.
    pub fn ringIdx(self: Role) u16 {
        return switch (self) {
            .front => |r| r.ring_idx,
            .index => |r| r.ring_idx,
            .elephant => |r| r.ring_idx,
        };
    }

    /// The role name, for diagnostics.
    pub fn name(self: Role) []const u8 {
        return switch (self) {
            .front => "front",
            .index => "index",
            .elephant => "elephant",
        };
    }
};

/// Ring itself and the related stuff.
pub const RingStuff = struct {
    const Self = @This();

    ring: zigring.Ring,
    sqstream: zigring.StreamSQ,
    slots: slots.RingSlots,
    /// Timer argument owned by this ring's service loop. The kernel reads it
    /// asynchronously, so it must outlive the loop frame that armed the timer;
    /// it lives here until `deinit`, after the thread has been joined.
    tick_spec: std.os.linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },
    /// Timer argument of the compensation ticker. A second spec is needed
    /// because `tick_spec` already carries the snapshot period, and the kernel
    /// keeps reading whichever spec a timer was armed with.
    wheel_tick_spec: std.os.linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },
    /// The session pulse wheel: one entry per active session, one stripe per
    /// 500 ms tick. Owned here because the index thread only borrows it from
    /// the ring.
    wheel: ?*Wheel = null,
    /// The wheel's shift placeholder, grown on demand and reused tick after
    /// tick. The index thread hands it back after every shift.
    wheel_scratch: []u64 = &.{},
    /// Whether `initGivenRing` reached the end for this slot.
    ready: bool = false,

    /// The pulse wheel's shape: eight stripes of 64 payloads each, a 4 s
    /// horizon at one stripe per 500 ms tick, which is the default shard pulse
    /// timeout.
    pub const Wheel = timing_wheel.TimingWheel(8, 64, 8);

    pub fn deinit(self: *Self) void {
        if (!self.ready) return;
        if (self.wheel) |wheel| {
            if (self.wheel_scratch.len != 0) wheel.allocator.free(self.wheel_scratch);
            self.wheel_scratch = &.{};
            wheel.deinit();
            self.wheel = null;
        }
        self.slots.deinit();
        self.ring.deinit();
        self.ready = false;
    }

    /// Submits what a direct `pushMsgRing*` left in the queue and wakes the
    /// poller.
    ///
    /// A direct push enters the kernel only when the SQ was empty; with entries
    /// still in flight the new SQE waits for the poller, which may already be
    /// asleep. A thread whose next move is `return` - every shutdown report is
    /// such a thread - would then exit with its message unsent. Publishing the
    /// live tail again through a batch and committing it is the wakeup those
    /// pushes miss.
    pub fn submitPending(self: *Self) void {
        const ring = &self.ring;
        while (true) {
            const head = @atomicLoad(u32, ring.sq_head, .acquire);
            if (ring.sq_tail.* == head) return;

            var batch = ring.batchedSQ() orelse {
                std.atomic.spinLoopHint();
                continue;
            };
            batch.commit() catch return;
        }
    }
};

/// Logger and its buffer pool.
pub const LoggerStuff = struct {
    const Self = @This();

    pool: blog.BufferPool,
    sink: logging.Sink,
    logger: logging.Logger,

    pub fn deinit(self: *Self, ctrl: *Controller) void {
        self.logger.deinit();
        self.sink.deinit(ctrl.allocator, ctrl);
        self.pool.deinit();
    }
};

/// The minimal config the layout tests need: a controller that allocates the
/// shared arrays without spawning anything or touching the disk.
fn layoutFixture() config.Config {
    var cfg: config.Config = undefined;
    // The key still parses until P0b, but no layout arithmetic reads it.
    cfg.indexes = 3;
    cfg.elephants = 1;
    cfg.queue_depth = 64;
    cfg.cross_task_slots = 16;
    cfg.sqpoll_threads = 1;
    cfg.wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } };
    cfg.cluster = null;
    cfg.snapshots = .{};
    cfg.compensators = .{};
    cfg.ring_slots_capacity = 4096;
    cfg.logging = .{
        .method = .{ .pretty = .dark },
        .pool_capacity = 64,
        .pool_frame_size = config.bytes(1024),
    };
    return cfg;
}

/// A tmpfs battery path for a fixture: the battery is part of the `shmem`
/// contract, not a test convenience, so a host without tmpfs has no battery to
/// offer and the fixture must skip.
///
/// The pool is static because a config value cannot own the string it points
/// at; each call mints a fresh name, so two controllers in one test never
/// contend for one `flock`. The name carries the fixture prefix, which is what
/// tells `releaseWalBattery` that the file is the test's to remove.
var test_shm_pool: [2048][192]u8 = undefined;
var test_shm_used: usize = 0;

pub fn testShmFor(dir: []const u8) ?[:0]const u8 {
    const dir_raw = std.os.linux.open("/dev/shm", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    if (std.os.linux.errno(dir_raw) != .SUCCESS) return null;
    const dir_fd: posix.fd_t = @intCast(dir_raw);
    defer _ = std.os.linux.close(dir_fd);
    const fstype = res_handle.fileSystemType(dir_fd) catch return null;
    if (fstype != tmpfs_magic) return null;
    if (test_shm_used == test_shm_pool.len) return null;

    const base = if (std.mem.lastIndexOfScalar(u8, dir, '/')) |at| dir[at + 1 ..] else dir;
    var buf: [192]u8 = undefined;
    const name = std.fmt.bufPrint(
        &buf,
        "{s}{s}-{d}.battery",
        .{ fixture_battery_prefix, base, test_shm_used },
    ) catch return null;
    const slot = &test_shm_pool[test_shm_used];
    test_shm_used += 1;
    @memcpy(slot[0..name.len], name);
    slot[name.len] = 0;
    return slot[0..name.len :0];
}

/// Removes a fixture's battery and its sidecar: the controller never unlinks
/// them, so the test that minted them owns the removal.
pub fn testShmUnlink(shm: []const u8) void {
    const allocator = std.testing.allocator;
    const shm_z = allocator.dupeSentinel(u8, shm, 0) catch return;
    defer allocator.free(shm_z);
    _ = std.os.linux.unlink(shm_z);
    const meta = std.fmt.allocPrintSentinel(allocator, "{s}.meta", .{shm}, 0) catch return;
    defer allocator.free(meta);
    _ = std.os.linux.unlink(meta);
}

test "role layout covers every ring index" {
    var cfg = layoutFixture();
    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    // Three indexes are not a power of two; the layout does not care.
    try std.testing.expectEqual(@as(u16, 5), ctrl.subjectCount());

    // Ring zero is the front.
    {
        const role = ctrl.roleOf(0);
        try std.testing.expectEqualStrings("front", role.name());
        try std.testing.expectEqual(@as(u16, 0), role.ringIdx());
        try std.testing.expectEqual(@as(u16, 0), role.front.ring_idx);
    }

    // `1..indexes` are the indexes, in `inbox_idx` order.
    var k: u16 = 0;
    while (k < cfg.indexes) : (k += 1) {
        const ring_idx: u16 = 1 + k;
        const role = ctrl.roleOf(ring_idx);
        try std.testing.expectEqualStrings("index", role.name());
        try std.testing.expectEqual(ring_idx, role.ringIdx());
        try std.testing.expectEqual(k, role.index.inbox_idx);
    }

    // The tail is the elephant.
    {
        const role = ctrl.roleOf(1 + cfg.indexes);
        try std.testing.expectEqualStrings("elephant", role.name());
        try std.testing.expectEqual(@as(u16, 4), role.ringIdx());
    }

    // `getRingIdx` walks exactly the same set, once.
    var i: u16 = 0;
    while (i < ctrl.subjectCount()) : (i += 1) {
        try std.testing.expectEqual(i, try ctrl.getRingIdx());
    }
}

test "the front is ring zero" {
    var cfg = layoutFixture();
    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    try std.testing.expectEqual(@as(u16, 0), try ctrl.getRingIdx());
    const role = ctrl.roleOf(0);
    try std.testing.expectEqualStrings("front", role.name());
    try std.testing.expectEqual(@as(u16, 0), role.ringIdx());
}

test "getRingIdx overflows past the subject count" {
    var cfg = layoutFixture();
    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    var i: u16 = 0;
    while (i < ctrl.subjectCount()) : (i += 1) _ = try ctrl.getRingIdx();
    try std.testing.expectError(error.Overflow, ctrl.getRingIdx());
}

test "the accept gate is one closed flag per index" {
    var cfg = layoutFixture();
    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    // One flag per index, each padded to a whole cache line.
    try std.testing.expectEqual(@as(usize, cfg.indexes), ctrl.accepting.len);
    try std.testing.expectEqual(
        @as(usize, std.atomic.cache_line),
        @sizeOf(Padded(std.atomic.Value(bool))),
    );
    for (ctrl.accepting) |*gate| {
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(gate) % std.atomic.cache_line);
    }

    // The gate is closed until an index opens it, and the flags are
    // independent: opening one changes no other index.
    for (ctrl.accepting) |*gate| try std.testing.expect(!gate.value.load(.acquire));
    ctrl.setAccepting(1, true);
    try std.testing.expect(!ctrl.accepts(0));
    try std.testing.expect(ctrl.accepts(1));
    try std.testing.expect(!ctrl.accepts(2));

    ctrl.setAccepting(1, false);
    try std.testing.expect(!ctrl.accepts(1));
}

test "roles map to the shared arrays" {
    var cfg: config.Config = undefined;
    cfg.indexes = 2;
    cfg.elephants = 1;
    cfg.queue_depth = 64;
    cfg.cross_task_slots = 8;
    cfg.sqpoll_threads = 1;
    cfg.wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } };
    cfg.cluster = null;
    cfg.snapshots = .{};
    cfg.compensators = .{};
    cfg.ring_slots_capacity = 4096;
    cfg.logging = .{
        .method = .{ .json = {} },
        .pool_capacity = 64,
        .pool_frame_size = config.bytes(1024),
    };

    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    const front_idx = try ctrl.getRingIdx();
    const front = ctrl.roleOf(front_idx);
    try std.testing.expectEqualStrings("front", front.name());
    try std.testing.expectEqual(@as(u16, 0), front_idx);
    try std.testing.expectEqual(@as(u16, 0), front.ringIdx());

    const index_idx = try ctrl.getRingIdx();
    const index = ctrl.roleOf(index_idx);
    try std.testing.expectEqual(@as(u16, 1), index.index.ring_idx);
    try std.testing.expectEqual(@as(u16, 0), index.index.inbox_idx);
    try std.testing.expectEqual(@as(u16, 1), index.ringIdx());
    try std.testing.expectEqual(@as(usize, 4), ctrl.rings.len);

    const second_index_idx = try ctrl.getRingIdx();
    const second_index = ctrl.roleOf(second_index_idx);
    try std.testing.expectEqualStrings("index", second_index.name());
    try std.testing.expectEqual(@as(u16, 2), second_index.ringIdx());
    try std.testing.expectEqual(@as(u16, 1), second_index.index.inbox_idx);

    const elephant_idx = try ctrl.getRingIdx();
    const elephant = ctrl.roleOf(elephant_idx);
    try std.testing.expectEqualStrings("elephant", elephant.name());
    try std.testing.expectEqual(@as(u16, 3), elephant.ringIdx());
}

test "the derived role addresses the thread's own slot" {
    var cfg: config.Config = undefined;
    cfg.indexes = 2;
    cfg.elephants = 1;
    cfg.queue_depth = 64;
    cfg.cross_task_slots = 8;
    cfg.sqpoll_threads = 1;
    cfg.wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } };
    cfg.cluster = null;
    cfg.snapshots = .{};
    cfg.compensators = .{};
    cfg.ring_slots_capacity = 4096;
    cfg.logging = .{
        .method = .{ .json = {} },
        .pool_capacity = 64,
        .pool_frame_size = config.bytes(1024),
    };

    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    const ctx = ThreadContext{ .ctrl = &ctrl, .spawn_idx = 0 };
    try std.testing.expectEqual(@as(u16, 0), ctx.spawn_idx);

    // The first thread takes the first slot, and the role derived from that
    // index addresses exactly this thread's ring.
    const ring_idx = try ctrl.getRingIdx();
    try std.testing.expectEqual(ctx.spawn_idx, ring_idx);
    const slot = ctrl.roleOf(ring_idx).ringIdx();
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(&ctrl.rings[slot]) -| @intFromPtr(ctrl.rings.ptr));
}

/// The two-host fixture the transport tests run on: `host_index` 0, one index
/// thread, the own peer slot empty and the other host on loopback. The peer
/// port is 0, so the kernel hands out an ephemeral one; the config rules that
/// out in production and these tests only exercise the shapes.
fn clusterFixture(hosts: u32, own: u16, peers: []const []const u8) config.Config {
    return .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 64,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .host_index = own,
        .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal", .hosts = hosts } },
        .snapshots = .{},
        .cluster = .{ .peer_port = 0, .peers = peers },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };
}

test "the peer table folds localhost and leaves the own slot empty" {
    var cfg = clusterFixture(3, 1, &.{ "10.0.0.2", "", "localhost" });
    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    try std.testing.expectEqual(@as(usize, 3), ctrl.peer_addrs.len);
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 0, 2 }, &ctrl.peer_addrs[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &ctrl.peer_addrs[1]);
    try std.testing.expectEqualSlices(u8, &std.Io.net.Ip4Address.loopback(0).bytes, &ctrl.peer_addrs[2]);
}

test "a dark transport allocates no peer table and no link storage" {
    var cfg = clusterFixture(1, 0, &.{});
    cfg.cluster = null;
    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    try std.testing.expectEqual(@as(usize, 0), ctrl.peer_addrs.len);
    try std.testing.expectEqual(@as(usize, 0), ctrl.link_tables.len);
}

test "a link entry is allocated on the first promotion only" {
    var cfg = clusterFixture(3, 1, &.{ "10.0.0.2", "", "10.0.0.3" });
    cfg.indexes = 2;
    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    // One table per index thread, one slot per host, all empty until a link
    // exists.
    try std.testing.expectEqual(@as(usize, 2), ctrl.link_tables.len);
    for (ctrl.link_tables) |*table| {
        try std.testing.expectEqual(@as(usize, 3), table.entries.len);
        for (table.entries) |slot| try std.testing.expect(slot == null);
    }

    const first_table = &ctrl.link_tables[0];
    const second_table = &ctrl.link_tables[1];

    // The own slot is not a link and has no storage.
    try std.testing.expect(first_table.get(1) == null);
    try std.testing.expectError(error.InvalidPeerHost, first_table.acquire(1, 0));
    try std.testing.expectError(error.InvalidPeerHost, first_table.acquire(3, 0));

    const entry = try first_table.acquire(2, 0);
    try std.testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try std.testing.expectEqual(@as(u8, 2), entry.host_idx);
    try std.testing.expectEqual(@as(u16, 0), entry.index_idx);
    try std.testing.expect(!entry.fd.isHeld());
    try std.testing.expectEqual(@as(u16, cfg.cluster.?.inflight_frames), entry.inflight);
    try std.testing.expect(first_table.get(2) == entry);

    // A second promotion of the same pair returns the same entry, so a
    // replacement resets rather than reallocates.
    try std.testing.expectEqual(entry, try first_table.acquire(2, 0));

    // Tables are per index thread: the same host has its own entry there.
    const other = try second_table.acquire(2, 1);
    try std.testing.expect(other != entry);
    try std.testing.expectEqual(@as(u16, 1), other.index_idx);
}

test "deinit releases a link entry's buffers and closes a held descriptor" {
    var cfg = clusterFixture(2, 0, &.{ "", "10.0.0.2" });
    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);

    const entry = try ctrl.link_tables[0].acquire(1, 0);
    var fds: [2]std.os.linux.fd_t = undefined;
    const pipe_res = std.os.linux.pipe(&fds);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(pipe_res));
    defer _ = std.os.linux.close(fds[1]);
    entry.fd = res_handle.adopt(fds[0]);

    // A failed shutdown leaves a link's descriptor open; the controller
    // releases it after the threads have stopped.
    ctrl.deinit();
    try std.testing.expectEqual(std.os.linux.E.BADF, std.os.linux.errno(std.os.linux.close(fds[0])));
}

test "the peer listener binds the cluster's peer port" {
    var cfg = clusterFixture(2, 0, &.{ "", "10.0.0.2" });
    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    var listener = try ctrl.createPeerServerSocket();
    defer ctrl.closeSocket(&listener);
    const fd = ctrl.borrowSocket(&listener);

    // The bind and listen succeeded: the descriptor answers a local connect.
    var addr = posix.sockaddr.in{ .family = posix.AF.INET, .port = 0, .addr = 0 };
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    const getsock_res = std.os.linux.getsockname(
        fd,
        @ptrCast(&addr),
        &len,
    );
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(getsock_res));
    try std.testing.expect(std.mem.nativeToBig(u16, addr.port) != 0);

    // `listen` is part of the shape, not only `bind`: a local connect
    // completes and the listener accepts it.
    const client_raw = std.os.linux.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(client_raw));
    const client: posix.fd_t = @intCast(client_raw);
    defer _ = std.os.linux.close(client);
    const connect_res = std.os.linux.connect(client, @ptrCast(&addr), len);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(connect_res));

    const accepted_raw = std.os.linux.accept(fd, null, null);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(accepted_raw));
    defer _ = std.os.linux.close(@intCast(accepted_raw));
}

test "a dark transport has no peer listener" {
    var cfg = clusterFixture(1, 0, &.{});
    cfg.cluster = null;
    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    try std.testing.expectError(error.NoCluster, ctrl.createPeerServerSocket());
}

// ============================================================================
// Index state tests
// ============================================================================

const TestController = struct {
    cfg: config.Config = undefined,
    ctrl: Controller = undefined,

    fn init(self: *TestController) !void {
        self.cfg = .{
            .indexes = 1,
            .elephants = 1,
            .queue_depth = 64,
            .cross_task_slots = 8,
            .sqpoll_threads = 1,
            .ring_slots_capacity = 4096,
            .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } },
            .logging = .{
                .method = .{ .json = {} },
                .pool_capacity = 64,
                .pool_frame_size = config.bytes(1024),
            },
            .compensators = config.Compensators.marker,
        };
        try self.ctrl.init(std.testing.allocator, &self.cfg);
    }

    fn deinit(self: *TestController) void {
        self.ctrl.deinit();
    }
};

fn freeSessionData(sd: state.SessionData) void {
    std.testing.allocator.free(sd.compensator);
    std.testing.allocator.free(sd.data.backing);
}

test "consensus memory is released by deinitConsensus" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var consensus = try ctx.ctrl.initConsensus(3, 4);
    defer ctx.ctrl.deinitConsensus(&consensus);

    try std.testing.expectEqual(@as(usize, 3), consensus.logs.len);
    try std.testing.expectEqual(@as(u64, 16), consensus.logs[0].status.capacity());
    try std.testing.expectEqual(@as(u64, 15), consensus.logs[0].status.window());

    const first = try ctx.ctrl.allocOpBuffer(&consensus);
    const second = try ctx.ctrl.allocOpBuffer(&consensus);
    try std.testing.expectEqual(cluster_transport.FRAME_CAP, first.len);
    try std.testing.expectEqual(cluster_transport.FRAME_CAP, second.len);
    ctx.ctrl.freeOpBuffer(&consensus, first);
    ctx.ctrl.freeOpBuffer(&consensus, second);

    const key = state.IsolationKey{ .host = 1, .epoch = 0 };
    try consensus.logs[0].registry.put(key, .{
        .host = 1,
        .epoch = 0,
        .slice = 7,
        .decided = true,
    });

    const chain_key = state.ChainKey{ .lost_host = 1, .epoch = 0 };
    const chain = try consensus.logs[0].chains.getOrPut(chain_key);
    chain.value_ptr.* = .{};
    try chain.value_ptr.members.append(ctx.ctrl.allocator, 9);
}

test "session data codec matches the field table" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var backing = [_]u8{ 0xAA, 0xBB, 0xCC };
    const sd: state.SessionData = .{
        .original_id = 0x112233445566778899aabbccddeeff00,
        .compensator = "marker",
        .retry_count = 0x01020304,
        .data = .{ .backing = &backing, .len = backing.len },
    };

    const encoded = try ctx.ctrl.encodeSessionData(&sd);
    defer std.testing.allocator.free(encoded);

    const expected = [_]u8{
        0x00, 0xff, 0xee, 0xdd, 0xcc, 0xbb, 0xaa, 0x99,
        0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11,
        6,    'm',  'a',  'r',  'k',  'e',  'r',  0x04,
        0x03, 0x02, 0x01, 3,    0xAA, 0xBB, 0xCC,
    };
    try std.testing.expectEqualSlices(u8, &expected, encoded);

    const decoded = try ctx.ctrl.decodeSessionData(encoded);
    defer freeSessionData(decoded);
    try std.testing.expectEqual(sd.original_id, decoded.original_id);
    try std.testing.expectEqualStrings(sd.compensator, decoded.compensator);
    try std.testing.expectEqual(sd.retry_count, decoded.retry_count);
    try std.testing.expectEqualSlices(u8, backing[0..], decoded.data.backing[0..decoded.data.len]);
}

test "session data codec keeps hostile compensator bytes" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    const hostile = [_]u8{ 0x00, 0xff, '\n', 0x7f };
    var chunk = [_]u8{ 0x82, 0x01, 'a', 'b' };
    const sd: state.SessionData = .{
        .original_id = 0xffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff,
        .compensator = &hostile,
        .retry_count = std.math.maxInt(u32),
        .data = .{ .backing = &chunk, .len = chunk.len },
    };

    const encoded = try ctx.ctrl.encodeSessionData(&sd);
    defer std.testing.allocator.free(encoded);
    const decoded = try ctx.ctrl.decodeSessionData(encoded);
    defer freeSessionData(decoded);

    try std.testing.expectEqualSlices(u8, &hostile, decoded.compensator);
    try std.testing.expectEqualSlices(u8, &chunk, decoded.data.backing[0..decoded.data.len]);
}

test "create append and overwrite shape the chunks" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 1;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "ab" } });
    const session = st.sessions.get(1).?;
    try std.testing.expectEqualSlices(u8, &.{ 2, 'a', 'b' }, session.data.data.backing[0..session.data.data.len]);

    st.state = 2;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .append = .{ .session_id = 1, .payload = "" } });
    try std.testing.expectEqualSlices(u8, &.{ 2, 'a', 'b', 0 }, session.data.data.backing[0..session.data.data.len]);

    var big: [130]u8 = @splat('q');
    st.state = 3;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .append = .{ .session_id = 1, .payload = &big } });
    try std.testing.expectEqual(@as(u8, 0x82), session.data.data.backing[4]);
    try std.testing.expectEqual(@as(u8, 0x01), session.data.data.backing[5]);

    st.state = 4;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .overwrite = .{ .session_id = 1, .payload = "xyz" } });
    try std.testing.expectEqualSlices(u8, &.{ 3, 'x', 'y', 'z' }, session.data.data.backing[0..session.data.data.len]);

    const encoded = try ctx.ctrl.encodeSessionData(&session.data);
    defer std.testing.allocator.free(encoded);
    const decoded = try ctx.ctrl.decodeSessionData(encoded);
    defer freeSessionData(decoded);
    try std.testing.expectEqualSlices(u8, &.{ 3, 'x', 'y', 'z' }, decoded.data.backing[0..decoded.data.len]);

    // An empty payload is still one chunk: a zero length byte.
    st.state = 5;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "" } });
    const empty = st.sessions.get(5).?;
    try std.testing.expectEqualSlices(u8, &.{0}, empty.data.data.backing[0..empty.data.data.len]);
}

test "create restart and drain preserve identity and retry count" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 0x0000_0000_0000_0001_0000_0000_0000_0100;
    const original_id = st.state;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "body" } });
    st.sessions.get(original_id).?.data.retry_count = 7;

    const due = nowRealtimeNs();
    st.state += 1;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .restart_at = .{ .session_id = original_id, .retry_time = due } });
    try std.testing.expectEqual(@as(usize, 0), st.sessions.count());
    try std.testing.expectEqual(@as(usize, 1), st.replay_queue.count());
    try std.testing.expectEqual(@as(?u64, due), try st.replay_queue.peekRetryTime());

    st.state += 1;
    const reactivated = (try ctx.ctrl.popReplayHead(&st)).?;
    try std.testing.expectEqual(st.state, reactivated.new_id);
    try std.testing.expectEqual(original_id, reactivated.session.data.original_id);
    try std.testing.expectEqual(@as(u32, 7), reactivated.session.data.retry_count);
    try std.testing.expectEqual(state.Session.State.ExpectOp, reactivated.session.state);
    try std.testing.expectEqual(st.state, reactivated.session.index_idx);
    try std.testing.expectEqual(@as(u32, 1), st.order.len());
    try std.testing.expectEqual(@as(?u128, st.state), st.order.front());
    try std.testing.expectEqual(@as(usize, 1), st.sessions.count());
    try std.testing.expectEqual(@as(usize, 0), st.replay_queue.count());
}

test "two mints at two states produce two ids" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 10;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "a" } });
    st.state = 11;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "b" } });

    try std.testing.expectEqual(@as(usize, 2), st.sessions.count());
    try std.testing.expect(st.sessions.get(10) != null);
    try std.testing.expect(st.sessions.get(11) != null);
}

test "close removes an active session and then a queued one" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 20;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "x" } });

    st.state = 21;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .restart_at = .{ .session_id = 20, .retry_time = 60 } });
    try std.testing.expectEqual(@as(usize, 1), st.replay_queue.count());

    // A queued session is closed by id without an active entry.
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .close = .{ .session_id = 20 } });
    try std.testing.expectEqual(@as(usize, 0), st.replay_queue.count());
    const again = try ctx.ctrl.applyIndexOp(&st, .{ .close = .{ .session_id = 20 } });
    try std.testing.expectEqual(client_protocol.Code.unknown_session, again.rejected);
}

test "the registry is filled from the config and numbered by alphabet" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    try std.testing.expectEqual(@as(u16, 1), ctx.ctrl.compensatorIdOf("marker"));
    try std.testing.expectEqualStrings("marker", ctx.ctrl.compensatorNameOf(1).?);
    try std.testing.expectEqual(@as(u16, 0), ctx.ctrl.compensatorIdOf("nobody"));
    try std.testing.expect(ctx.ctrl.compensatorNameOf(0) == null);
    try std.testing.expect(ctx.ctrl.compensatorNameOf(2) == null);
    try std.testing.expect(ctx.ctrl.validateCompensator("marker"));
    try std.testing.expect(!ctx.ctrl.validateCompensator("nobody"));
    try std.testing.expect(!ctx.ctrl.validateCompensator(""));

    const endpoint = ctx.ctrl.compensatorEndpoint("marker").?;
    try std.testing.expectEqualStrings("10.0.0.1", endpoint.addrs[0].host);
    try std.testing.expectEqual(@as(u16, 20301), endpoint.addrs[0].port);
    try std.testing.expectEqual(state.Backpressure.respect_red, endpoint.backpressure);

    const expected = state.digestCompensators(&.{endpoint});
    try std.testing.expectEqualSlices(u8, &expected, &ctx.ctrl.compensators_digest);
}

test "names are numbered by alphabet starting at one" {
    const entry = config.Compensators.Entry;
    var cfg: config.Config = .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } },
        .compensators = .{ .entries = &.{
            entry{
                .name = "alpha",
                .conns = &.{.{ .host = "10.0.0.1", .port = 1 }},
                .policy = .{
                    .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
                    .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
                },
            },
            entry{
                .name = "bravo",
                .conns = &.{
                    .{ .host = "10.0.0.2", .port = 2 },
                    .{ .host = "10.0.0.3", .port = 2 },
                },
                .policy = .{
                    .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
                    .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
                },
            },
            entry{
                .name = "zulu",
                .conns = &.{.{ .host = "10.0.0.4", .port = 3 }},
                .policy = .{
                    .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
                    .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
                },
                .backpressure = .ignore_red,
            },
        } },
    };

    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    try std.testing.expectEqual(@as(u16, 1), ctrl.compensatorIdOf("alpha"));
    try std.testing.expectEqual(@as(u16, 2), ctrl.compensatorIdOf("bravo"));
    try std.testing.expectEqual(@as(u16, 3), ctrl.compensatorIdOf("zulu"));
    try std.testing.expectEqualStrings("alpha", ctrl.compensatorNameOf(1).?);
    try std.testing.expectEqualStrings("bravo", ctrl.compensatorNameOf(2).?);
    try std.testing.expectEqualStrings("zulu", ctrl.compensatorNameOf(3).?);

    // The digest covers names and addresses in id order; two hosts handing the
    // same document to `init` derive the same bytes.
    const first = ctrl.compensators_digest;

    var twin: Controller = undefined;
    try twin.init(std.testing.allocator, &cfg);
    defer twin.deinit();
    try std.testing.expectEqualSlices(u8, &first, &twin.compensators_digest);

    // Reordering the conns under one name changes the `addr_idx`, hence the
    // digest.
    var shuffled = cfg;
    shuffled.compensators = .{ .entries = &.{
        cfg.compensators.entries[0],
        entry{
            .name = "bravo",
            .conns = &.{
                .{ .host = "10.0.0.3", .port = 2 },
                .{ .host = "10.0.0.2", .port = 2 },
            },
            .policy = .{
                .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
                .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
            },
        },
        cfg.compensators.entries[2],
    } };

    var other: Controller = undefined;
    try other.init(std.testing.allocator, &shuffled);
    defer other.deinit();
    try std.testing.expect(!std.mem.eql(u8, &first, &other.compensators_digest));

    // Policy and backpressure shape no number and no address, so they stay out.
    var retuned = cfg;
    retuned.compensators = .{ .entries = &.{
        entry{
            .name = "alpha",
            .conns = &.{.{ .host = "10.0.0.1", .port = 1 }},
            .policy = .{
                .yellow = .{ .cpu = 0.1, .io = 0.1, .mem = 0.1 },
                .red = .{ .cpu = 0.9, .io = 0.9, .mem = 0.9 },
            },
            .backpressure = .ignore_red,
        },
        cfg.compensators.entries[1],
        cfg.compensators.entries[2],
    } };

    var third: Controller = undefined;
    try third.init(std.testing.allocator, &retuned);
    defer third.deinit();
    try std.testing.expectEqualSlices(u8, &first, &third.compensators_digest);
}

test "unknown compensators are rejected before any state change" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 30;
    const nobody = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "nobody", .payload = "x" } });
    try std.testing.expectEqual(client_protocol.Code.unknown_compensator, nobody.rejected);
    try std.testing.expectEqual(@as(usize, 0), st.sessions.count());

    // Validation is by exact name bytes.
    const wrong_case = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "Marker", .payload = "x" } });
    try std.testing.expectEqual(client_protocol.Code.unknown_compensator, wrong_case.rejected);
    try std.testing.expectEqual(@as(usize, 0), st.sessions.count());
}

test "the drain is deterministic for the same queue and state" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var first: state.IndexState = undefined;
    var second: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&first);
    defer ctx.ctrl.deinitIndexState(&first);
    try ctx.ctrl.initIndexState(&second);
    defer ctx.ctrl.deinitIndexState(&second);

    first.state = 100;
    second.state = 100;
    _ = try ctx.ctrl.applyIndexOp(&first, .{ .create = .{ .compensator = "marker", .payload = "same" } });
    _ = try ctx.ctrl.applyIndexOp(&second, .{ .create = .{ .compensator = "marker", .payload = "same" } });

    first.state = 101;
    second.state = 101;
    _ = try ctx.ctrl.applyIndexOp(&first, .{ .restart_at = .{ .session_id = 100, .retry_time = 60 } });
    _ = try ctx.ctrl.applyIndexOp(&second, .{ .restart_at = .{ .session_id = 100, .retry_time = 60 } });

    first.state = 102;
    second.state = 102;
    const a = (try ctx.ctrl.popReplayHead(&first)).?;
    const b = (try ctx.ctrl.popReplayHead(&second)).?;

    try std.testing.expectEqual(a.new_id, b.new_id);
    try std.testing.expectEqual(a.session.data.original_id, b.session.data.original_id);
    try std.testing.expectEqualSlices(
        u8,
        a.session.data.data.backing[0..a.session.data.data.len],
        b.session.data.data.backing[0..b.session.data.data.len],
    );
}

test "dump and load round trip the whole data set" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 40;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "first" } });
    st.state = 41;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "second" } });
    st.state = 42;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .restart_at = .{ .session_id = 41, .retry_time = 60 } });

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try ctx.ctrl.dumpIndexState(&st, &.{}, &out);

    var loaded = try ctx.ctrl.loadIndexState(out.items);
    defer ctx.ctrl.deinitLoadedIndex(&loaded);

    try std.testing.expectEqual(@as(u128, 0), loaded.st.state);
    try std.testing.expectEqual(st.sessions.count(), loaded.st.sessions.count());
    try std.testing.expectEqual(st.replay_queue.count(), loaded.st.replay_queue.count());

    var it = st.sessions.iterator();
    while (it.next()) |bucket| {
        const restored = loaded.st.sessions.get(bucket.key).?;
        try std.testing.expectEqual(bucket.val.data.original_id, restored.data.original_id);
        try std.testing.expectEqualStrings(bucket.val.data.compensator, restored.data.compensator);
        try std.testing.expectEqual(bucket.val.data.retry_count, restored.data.retry_count);
        try std.testing.expectEqualSlices(
            u8,
            bucket.val.data.data.backing[0..bucket.val.data.data.len],
            restored.data.data.backing[0..restored.data.data.len],
        );
    }
}

test "an empty data set round trips and a future version is rejected" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try ctx.ctrl.dumpIndexState(&st, &.{}, &out);

    var loaded = try ctx.ctrl.loadIndexState(out.items);
    defer ctx.ctrl.deinitLoadedIndex(&loaded);
    try std.testing.expectEqual(@as(usize, 0), loaded.st.sessions.count());
    try std.testing.expectEqual(@as(usize, 0), loaded.st.replay_queue.count());

    const future = [_]u8{ 0x02, 0x00, 0x00 };
    try std.testing.expectError(error.UnsupportedVersion, ctx.ctrl.loadIndexState(&future));
}

test "the dump never contains the runtime state" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 51;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "x" } });
    // The consensus driver moves the state on after the op; the new value is
    // runtime-only and must not appear in the dump.
    st.state = 0xDEAD_BEEF_0000_0000_0000_0000_0000_0001;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try ctx.ctrl.dumpIndexState(&st, &.{}, &out);

    var needle: [16]u8 = undefined;
    std.mem.writeInt(u128, &needle, st.state, .little);
    try std.testing.expect(std.mem.indexOf(u8, out.items, &needle) == null);
}

test "an out-of-order queue section is rejected" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var later: [replay_queue.BLOB_HEAD + 1]u8 = undefined;
    std.mem.writeInt(u64, later[0..8], 10, .little);
    std.mem.writeInt(u128, later[8..24], 1, .little);
    later[replay_queue.BLOB_HEAD] = 0;

    var earlier: [replay_queue.BLOB_HEAD + 1]u8 = undefined;
    std.mem.writeInt(u64, earlier[0..8], 5, .little);
    std.mem.writeInt(u128, earlier[8..24], 2, .little);
    earlier[replay_queue.BLOB_HEAD] = 0;

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try bytes.appendSlice(std.testing.allocator, &.{ 0x01, 0x00 }); // version 1
    try bytes.append(std.testing.allocator, 0); // no sessions
    try bytes.append(std.testing.allocator, 2); // two queue entries
    try bytes.appendSlice(std.testing.allocator, &later);
    try bytes.appendSlice(std.testing.allocator, &earlier);

    try std.testing.expectError(error.CorruptInput, ctx.ctrl.loadIndexState(bytes.items));
}

test "cloneIndexState is a deep copy" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 50;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "live" } });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const clone = try ctx.ctrl.cloneIndexState(&st, arena.allocator());
    const original = st.sessions.get(50).?;
    const copied = clone.sessions.get(50).?;

    try std.testing.expect(original != copied);
    try std.testing.expect(original.data.compensator.ptr != copied.data.compensator.ptr);
    try std.testing.expect(original.data.data.backing.ptr != copied.data.data.backing.ptr);

    original.data.data.backing[0] ^= 0xff;
    try std.testing.expect(original.data.data.backing[0] != copied.data.data.backing[0]);

    // The clone's dump bytes ride the arena too; the arena releases both.
    var out: std.ArrayList(u8) = .empty;
    try ctx.ctrl.dumpIndexState(&clone, &.{}, &out);
    try std.testing.expect(out.items.len > 0);
}

test "the replay blob is the head plus the session bytes" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    const body = [_]u8{ 0x01, 0x02, 0x03 };
    const session_id: u128 = 0x112233445566778899aabbccddeeff00;
    const blob = try ctx.ctrl.makeReplayBlob(0x0102030405060708, session_id, &body);
    defer std.testing.allocator.free(blob);

    try std.testing.expectEqual(@as(usize, replay_queue.BLOB_HEAD + 1 + body.len), blob.len);
    try std.testing.expectEqual(
        @as(u64, 0x0102030405060708),
        std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
    );
    try std.testing.expectEqual(
        session_id,
        std.mem.readInt(u128, blob[replay_queue.SESSION_ID_OFF..][0..16], .little),
    );
    try std.testing.expectEqual(@as(u8, body.len), blob[replay_queue.BLOB_HEAD]);
    try std.testing.expectEqualSlices(u8, &body, blob[replay_queue.BLOB_HEAD + 1 ..]);
}

test "a queued session can be removed and re-armed with a new deadline" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 70;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "x" } });
    st.state = 71;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .restart_at = .{ .session_id = 70, .retry_time = 60 } });

    const old = (try st.replay_queue.removeSessionId(70)).?;
    defer std.testing.allocator.free(old);
    try std.testing.expectEqual(@as(usize, 0), st.replay_queue.count());

    std.mem.writeInt(u64, old[0..8], 12345, .little);
    try st.replay_queue.push(old);
    try std.testing.expectEqual(@as(?u64, 12345), try st.replay_queue.peekRetryTime());
}

test "dump and load preserve the queue order" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 80;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "a" } });
    st.state = 81;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "b" } });

    // The later-created session is due first; the dump must sort by due time.
    st.state = 82;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .restart_at = .{ .session_id = 80, .retry_time = 200 } });
    st.state = 83;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .restart_at = .{ .session_id = 81, .retry_time = 100 } });

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try ctx.ctrl.dumpIndexState(&st, &.{}, &out);

    var loaded = try ctx.ctrl.loadIndexState(out.items);
    defer ctx.ctrl.deinitLoadedIndex(&loaded);
    try std.testing.expectEqual(@as(usize, 2), loaded.st.replay_queue.count());

    const head = (try loaded.st.replay_queue.pop()).?;
    defer std.testing.allocator.free(head);
    try std.testing.expectEqual(
        @as(u128, 81),
        std.mem.readInt(u128, head[replay_queue.SESSION_ID_OFF..][0..16], .little),
    );
}

test "dump and load roundtrip every new section" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 10;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "a" } });
    st.state = 11;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "b" } });
    st.terminal = 0x55;
    st.applied[0] = 11;

    var frontier = [_]u128{11};
    const registry = [_]state.IsolationRecord{.{
        .host = 1,
        .epoch = 2,
        .slice = 0x77,
        .decided = true,
    }};
    const members = [_]u128{ 20, 21 };
    const parked = [_]state.ChainMember{.{ .host = 1, .slice = 22 }};
    const chains = [_]state.ChainPersisted{.{
        .key = .{ .lost_host = 1, .epoch = 2 },
        .terminal = 0x77,
        .position = 2,
        .last_host = 0,
        .last_state = 21,
        .finished = true,
        .members = &members,
        .parked = &parked,
    }};
    const bases = [_]state.BaseEntry{.{
        .host = 0,
        .base = .{ .slice = 11, .frontier = &frontier },
    }};
    const persisted = state.LogPersisted{
        .registry = &registry,
        .chains = &chains,
        .bases = &bases,
    };

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try ctx.ctrl.dumpIndexState(&st, &persisted, &out);

    var loaded = try ctx.ctrl.loadIndexState(out.items);
    defer ctx.ctrl.deinitLoadedIndex(&loaded);

    try std.testing.expectEqual(@as(u128, 0x55), loaded.st.terminal);
    try std.testing.expectEqual(@as(u128, 11), loaded.st.applied[0]);

    var order_it = loaded.st.order.iterator();
    try std.testing.expectEqual(@as(?u128, 10), order_it.next());
    try std.testing.expectEqual(@as(?u128, 11), order_it.next());
    try std.testing.expectEqual(@as(?u128, null), order_it.next());
    try std.testing.expectEqual(@as(u32, 1), loaded.st.sessions.get(10).?.order_idx);
    try std.testing.expectEqual(@as(u32, 2), loaded.st.sessions.get(11).?.order_idx);

    try std.testing.expectEqual(@as(usize, 1), loaded.log.registry.len);
    try std.testing.expectEqual(@as(u8, 1), loaded.log.registry[0].host);
    try std.testing.expectEqual(@as(u32, 2), loaded.log.registry[0].epoch);
    try std.testing.expectEqual(@as(u128, 0x77), loaded.log.registry[0].slice);
    try std.testing.expect(loaded.log.registry[0].decided);

    try std.testing.expectEqual(@as(usize, 1), loaded.log.chains.len);
    const chain = loaded.log.chains[0];
    try std.testing.expectEqual(@as(u8, 1), chain.key.lost_host);
    try std.testing.expectEqual(@as(u32, 2), chain.key.epoch);
    try std.testing.expectEqual(@as(u128, 0x77), chain.terminal);
    try std.testing.expectEqual(@as(u32, 2), chain.position);
    try std.testing.expectEqual(@as(u8, 0), chain.last_host);
    try std.testing.expectEqual(@as(u128, 21), chain.last_state);
    try std.testing.expect(chain.finished);
    try std.testing.expectEqualSlices(u128, &members, chain.members);
    try std.testing.expectEqualSlices(state.ChainMember, &parked, chain.parked);

    try std.testing.expectEqual(@as(usize, 1), loaded.log.bases.len);
    try std.testing.expectEqual(@as(u8, 0), loaded.log.bases[0].host);
    try std.testing.expectEqual(@as(u128, 11), loaded.log.bases[0].base.slice);
    try std.testing.expectEqualSlices(u128, &frontier, loaded.log.bases[0].base.frontier);
}

test "a snapshot without the new tail is rejected as corrupt" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try ctx.ctrl.dumpIndexState(&st, &.{}, &out);

    // The version, the session count and the queue count are the whole old
    // layout: a reader looking for the appended sections must refuse it.
    try std.testing.expect(out.items.len > 4);
    try std.testing.expectError(error.CorruptInput, ctx.ctrl.loadIndexState(out.items[0..4]));
}

test "a corrupted section count is rejected instead of overflowing" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);

    var version: [2]u8 = undefined;
    std.mem.writeInt(u16, &version, state.SNAPSHOT_VERSION, .little);
    try bytes.appendSlice(std.testing.allocator, &version);

    var buf: [10]u8 = undefined;
    var len = try binary.putUvarint(&buf, 0); // sessions
    try bytes.appendSlice(std.testing.allocator, buf[0..len]);
    len = try binary.putUvarint(&buf, 0); // replay queue
    try bytes.appendSlice(std.testing.allocator, buf[0..len]);
    len = try binary.putUvarint(&buf, 0); // order list
    try bytes.appendSlice(std.testing.allocator, buf[0..len]);

    var terminal: [16]u8 = undefined;
    _ = try binary.putU128(&terminal, 0);
    try bytes.appendSlice(std.testing.allocator, &terminal);

    // A count whose byte span would overflow `usize` must fail as corruption,
    // not trap in the span check.
    len = try binary.putUvarint(&buf, std.math.maxInt(u64));
    try bytes.appendSlice(std.testing.allocator, buf[0..len]);

    try std.testing.expectError(error.CorruptInput, ctx.ctrl.loadIndexState(bytes.items));
}

test "cloneLogPersisted and installLogPersisted roundtrip the live logs" {
    var ctx: TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var source = try ctx.ctrl.initConsensus(2, 4);
    defer ctx.ctrl.deinitConsensus(&source);

    const registry = try source.logs[0].registry.getOrPut(.{ .host = 1, .epoch = 2 });
    registry.value_ptr.* = .{ .host = 1, .epoch = 2, .slice = 30, .decided = true };

    const got = try source.logs[0].chains.getOrPut(.{ .lost_host = 1, .epoch = 2 });
    got.value_ptr.* = .{ .terminal = 30, .last_host = 0, .last_state = 31 };
    try got.value_ptr.members.append(ctx.ctrl.allocator, 31);
    try got.value_ptr.parked.append(ctx.ctrl.allocator, .{ .host = 1, .slice = 32 });

    var frontier = [_]u128{ 40, 41 };
    try ctx.ctrl.installBase(&source.logs[1], 41, &frontier);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const clone = try ctx.ctrl.cloneLogPersisted(source.logs, 0, arena.allocator());

    var dest = try ctx.ctrl.initConsensus(2, 4);
    defer ctx.ctrl.deinitConsensus(&dest);
    try ctx.ctrl.installLogPersisted(dest.logs, 0, &clone);

    const installed = dest.logs[0].registry.get(.{ .host = 1, .epoch = 2 }).?;
    try std.testing.expectEqual(@as(u128, 30), installed.slice);
    try std.testing.expect(installed.decided);

    const chain = dest.logs[0].chains.getPtr(.{ .lost_host = 1, .epoch = 2 }).?;
    try std.testing.expectEqual(@as(u128, 30), chain.terminal);
    try std.testing.expectEqual(@as(u32, 0), chain.position);
    try std.testing.expectEqual(@as(u128, 31), chain.last_state);
    try std.testing.expectEqualSlices(u128, &.{31}, chain.members.items);
    try std.testing.expectEqualSlices(state.ChainMember, &.{.{ .host = 1, .slice = 32 }}, chain.parked.items);

    const base = dest.logs[1].base.?;
    try std.testing.expectEqual(@as(u128, 41), base.slice);
    try std.testing.expectEqualSlices(u128, &frontier, base.frontier);
}
// ============================================================================
// WAL seam tests
// ============================================================================

/// A controller over a throwaway WAL directory. Every cold WAL entry point is
/// synchronous, so these tests drive them straight from the test thread.
const WalFixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    cfg: config.Config,
    ctrl: Controller,

    fn init(self: *WalFixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(
            std.testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        const shm = testShmFor(self.dir) orelse return error.SkipZigTest;
        self.cfg = .{
            .indexes = 2,
            .elephants = 1,
            .queue_depth = 64,
            .cross_task_slots = 8,
            .sqpoll_threads = 1,
            .ring_slots_capacity = 4096,
            .wal = .{ .shmem = .{ .shm = shm, .dir = self.dir, .buffers = 4, .lba = config.kib(1) } },
            .logging = .{
                .method = .{ .json = {} },
                .pool_capacity = 64,
                .pool_frame_size = config.bytes(1024),
            },
        };
        try self.ctrl.init(std.testing.allocator, &self.cfg);
    }

    fn deinit(self: *WalFixture) void {
        self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    /// Creates the empty file of one triple, standing in for the elephant side
    /// that owns creation.
    fn create(self: *WalFixture, host_idx: u8, index_idx: u16, tag: u128) !posix.fd_t {
        try self.ctrl.ensureIndexDir(index_idx);
        const dir = try self.ctrl.indexDirPath(index_idx);
        defer std.testing.allocator.free(dir);

        const path = try wal.walPath(std.testing.allocator, dir, host_idx, index_idx, tag);
        defer std.testing.allocator.free(path);

        const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .DIRECT = true }, 0o644);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        return @intCast(fd_raw);
    }
};

test "delete removes a wal file and treats a missing one as success" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Retention never has to probe first: nothing to remove is success.
    try fixture.ctrl.delete(0, 1, 0xAA);

    const fd = try fixture.create(0, 1, 0xAA);
    _ = std.os.linux.close(fd);

    const reader = try fixture.ctrl.walOpenRead(0, 1, 0xAA);
    try std.testing.expectEqual(@as(u128, 0xAA), reader.tag);
    fixture.ctrl.walCloseRead(reader);

    try fixture.ctrl.delete(0, 1, 0xAA);
    try std.testing.expectError(error.FileNotFound, fixture.ctrl.walOpenRead(0, 1, 0xAA));

    // Idempotent by construction.
    try fixture.ctrl.delete(0, 1, 0xAA);
}

test "a missing wal file is an open error, never repaired" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try std.testing.expectError(error.FileNotFound, fixture.ctrl.walOpenWrite(0, 0, 0x99));
    try std.testing.expectError(error.FileNotFound, fixture.ctrl.walOpenRead(0, 0, 0x99));
}

test "a triple owns at most one live writer" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const fd = try fixture.create(0, 0, 0x20);
    _ = std.os.linux.close(fd);

    const writer = try fixture.ctrl.walOpenWrite(0, 0, 0x20);
    try std.testing.expectEqual(@as(u128, 0x20), writer.tag);
    try std.testing.expectEqual(@as(u128, 0x20), writer.head);

    // Reopening a triple that already has a live writer is refused; only the
    // swap entry may replace one, and it closes the old writer first.
    try std.testing.expectError(error.WalOpen, fixture.ctrl.walOpenWrite(0, 0, 0x20));

    // Another pair of the same index thread is free.
    const other_fd = try fixture.create(0, 1, 0x20);
    _ = std.os.linux.close(other_fd);
    const other = try fixture.ctrl.walOpenWrite(0, 1, 0x20);
    try std.testing.expect(other != writer);
}

test "adoption leaves the old writer open on the pair and writes on its temp ring" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const opened = try fixture.create(0, 0, 0x60);
    _ = std.os.linux.close(opened);
    const old = try fixture.ctrl.walOpenWrite(0, 0, 0x60);
    const old_fd = res_handle.borrow(&old.fd);

    // The snapshot procedure's adopt: the elephant handed the new descriptor
    // over, and the window's writer runs on temp ring 0. The old writer is not
    // closed — the final-close elephant owns that — and the pair keeps it as
    // its registered writer for the window.
    const writer = try fixture.ctrl.walAdoptWrite(0, 0, 0, 0x61, try fixture.create(0, 0, 0x61));
    try std.testing.expect(writer != old);
    try std.testing.expectEqual(@as(u128, 0x61), writer.head);

    // The old descriptor is still valid, and still the pair's writer.
    const old_flags = std.os.linux.errno(std.os.linux.fcntl(old_fd, std.os.linux.F.GETFD, 0));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, old_flags);
    try std.testing.expectEqual(old, fixture.ctrl.wal_writers[0].?);

    // The new writer's arrays are the temp ring's, not the pair's area.
    const battery = fixture.ctrl.wal_battery.?;
    const temp_start = wal.tempAreaIdx(0, fixture.ctrl.wal_pairs) * fixture.ctrl.wal_area_stride;
    const temp_area = wal.Area.init(
        battery[temp_start..][0..fixture.ctrl.wal_area_stride],
        fixture.cfg.wal.buffers(),
        fixture.cfg.wal.lba(),
    );
    try std.testing.expectEqual(@intFromPtr(temp_area.headers.ptr), @intFromPtr(writer.headers.ptr));
    try std.testing.expectEqual(@intFromPtr(temp_area.data.ptr), @intFromPtr(writer.data.ptr));

    // And the pair's own entry still refuses a second open.
    try std.testing.expectError(error.WalOpen, fixture.ctrl.walOpenWrite(0, 0, 0x61));

    // The window's writer is the caller's: nothing else releases it.
    fixture.ctrl.closeWalWrite(null, writer);
}

test "adoption publishes the temp ring's ordinal-0 terminator from the clone state" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // A rotated file: the clone state Y is the anchor its first record chains
    // from, never the name tag.
    const writer = try fixture.ctrl.walAdoptWrite(0, 1, 0, 0x40, try fixture.create(0, 1, 0x40));
    try std.testing.expectEqual(@as(u128, 0x40), writer.head);

    const header = writer.headers[0];
    try std.testing.expectEqual(@as(u64, 0), header.buffer_seq);
    try std.testing.expectEqual(@as(u32, 0), header.data_len);
    try std.testing.expectEqual(@as(u32, 0), header.flags);
    // The empty block's fold is the CRC of nothing, not the register seed.
    try std.testing.expectEqual(@as(u32, 0), header.crc_running);
    try std.testing.expectEqual(@as(u128, 0x40), header.last_state);

    // A brand-new data set: the empty state, on its own temp ring.
    const fresh = try fixture.ctrl.walAdoptWrite(0, 0, 1, 0, try fixture.create(0, 0, 0));
    try std.testing.expectEqual(@as(u128, 0), fresh.head);
    try std.testing.expectEqual(@as(u128, 0), fresh.headers[0].last_state);
    try std.testing.expectEqual(@as(u32, 0), fresh.headers[0].crc_running);

    // The registry append is the snapshot procedure's commit point and runs
    // after adoption returns, so a fake append reading the temp ring's
    // ordinal-0 line at that moment must find the terminator —
    // "registry-visible implies the ordinal-0 terminator was persisted".
    const at_append = writer.headers[0];
    try std.testing.expectEqual(@as(u64, 0), at_append.buffer_seq);
    try std.testing.expectEqual(@as(u32, 0), at_append.data_len);
    try std.testing.expectEqual(@as(u32, 0), at_append.flags);
    try std.testing.expectEqual(@as(u128, 0x40), at_append.last_state);

    // Both writers are the caller's: nothing else releases them.
    fixture.ctrl.closeWalWrite(null, writer);
    fixture.ctrl.closeWalWrite(null, fresh);
}

test "the battery is one freshly minted area per pair and per temp ring" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try std.testing.expectEqual(wal.Mode.shmem, fixture.ctrl.wal_mode);
    try std.testing.expectEqual(@as(usize, 2), fixture.ctrl.wal_pairs);

    // Four 1 KiB buffers plus their headers, rounded up to the LBA/page
    // granule so the next pair's data array stays aligned.
    try std.testing.expectEqual(@as(usize, 8192), fixture.ctrl.wal_area_stride);
    try std.testing.expectEqual(@as(usize, 0), fixture.ctrl.wal_area_stride % std.heap.pageSize());

    try fixture.ctrl.acquireWalBattery();
    const bytes = fixture.ctrl.wal_battery.?;
    const areas = fixture.ctrl.wal_pairs + fixture.cfg.snapshots.slots;
    try std.testing.expectEqual(areas * fixture.ctrl.wal_area_stride, bytes.len);
    for (bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);

    // The temp section starts where the pair areas end: `walArea(pair)` slices
    // only below `wal_pairs`, so it can never reach a temp ring.
    try std.testing.expectEqual(fixture.ctrl.wal_pairs, wal.tempAreaIdx(0, fixture.ctrl.wal_pairs));
    const last_pair = try fixture.ctrl.walArea(fixture.ctrl.wal_pairs - 1);
    try std.testing.expectEqual(
        fixture.ctrl.wal_pairs * fixture.ctrl.wal_area_stride,
        @intFromPtr(last_pair.ptr) - @intFromPtr(bytes.ptr) + last_pair.len,
    );
}

test "a pmem reopen maps the device and walks the chain the crash left" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);

    // A plain sized file stands in for the NVDIMM: PMEM mode maps the device as
    // found, so nothing about the battery needs a real stick to be exercised.
    const device = try std.fmt.allocPrint(allocator, "{s}/pmem0", .{dir});
    defer allocator.free(device);

    var cfg: config.Config = .{
        .indexes = 2,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .pmem = .{ .dir = dir, .device = device, .buffers = 4, .lba = config.kib(4) } },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };

    const areas = @as(usize, cfg.indexes) * cfg.wal.hosts() + cfg.snapshots.slots;
    const needed = areas * wal.areaStride(cfg.wal.buffers(), cfg.wal.lba(), std.heap.pageSize());

    const device_path = try std.fmt.allocPrintSentinel(allocator, "{s}/pmem0", .{dir}, 0);
    defer allocator.free(device_path);
    const device_raw = std.os.linux.open(device_path, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
    if (std.os.linux.errno(device_raw) != .SUCCESS) return error.TestUnexpectedResult;
    const device_fd: posix.fd_t = @intCast(device_raw);
    defer _ = std.os.linux.close(device_fd);
    if (std.os.linux.errno(std.os.linux.ftruncate(device_fd, @intCast(needed))) != .SUCCESS) {
        return error.TestUnexpectedResult;
    }

    // The first run opens the WAL file the elephant created and writes one
    // record into the pair's own area: nothing fills a buffer, so no flush
    // happens and the whole chain stays in the battery.
    const tag: u128 = 0x900;

    const data = try allocator.alloc(u8, 700);
    defer allocator.free(data);
    for (data, 0..) |*byte, i| byte.* = @truncate(i *% 17);

    {
        var ctrl: Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        try ctrl.ensureIndexDir(0);
        const dir_path = try ctrl.indexDirPath(0);
        defer allocator.free(dir_path);
        const path = try wal.walPath(allocator, dir_path, 0, 0, tag);
        defer allocator.free(path);

        // The elephant created the empty file and the index thread opens it
        // for writing, which walks the battery and publishes the pair's
        // ordinal-0 terminator into the pair's own area.
        const file_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .DIRECT = true }, 0o644);
        if (std.os.linux.errno(file_raw) != .SUCCESS) return error.TestUnexpectedResult;
        _ = std.os.linux.close(@intCast(file_raw));
        const writer = try ctrl.walOpenWrite(0, 0, tag);
        try std.testing.expectEqual(wal.Mode.pmem, ctrl.wal_mode);
        try std.testing.expect(writer.mode == .pmem);
        // A zeroed device carries another file's all-zero line at ordinal 0, so
        // the open mints the pair for the tag and chains from it.
        try std.testing.expectEqual(tag, writer.head);

        try writer.write(0x901, writer.head, data);
        try std.testing.expectEqual(@as(u64, 0), writer.flushed_upto);
    }

    // The second run maps the same device and resumes from the chain: the live
    // tail's byte and its state, with the flush frontier still at what the file
    // itself holds — nothing.
    {
        var ctrl: Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        const writer = try ctrl.walOpenWrite(0, 0, tag);
        try std.testing.expectEqual(@as(u64, 0), writer.current);
        try std.testing.expectEqual(@as(u32, @intCast(wal.framedLen(data.len))), writer.cursor);
        try std.testing.expectEqual(@as(u128, 0x901), writer.head);
        try std.testing.expectEqual(@as(u64, 0), writer.flushed_upto);

        // And the chain continues from there instead of from the tag.
        try std.testing.expectError(error.WalGap, writer.write(0x902, tag, data));
        try writer.write(0x902, 0x901, data);
        try std.testing.expectEqual(@as(u128, 0x902), writer.head);
    }
}

test "the two direct-open refusals map to one name and nothing else does" {
    try std.testing.expect(directFailure(.INVAL));
    try std.testing.expect(directFailure(.OPNOTSUPP));
    // A missing file is still a missing file; the direct story never hides it.
    try std.testing.expect(!directFailure(.NOENT));
    try std.testing.expect(!directFailure(.ACCES));
}

test "a leaf whose lba the declared alignment cannot take is refused" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // No filesystem here declares a granularity, so the probe is staged: a
    // granule the config's lba cannot divide refuses the leaf before the file
    // is touched, on both the write and the read side.
    fixture.ctrl.wal_dio_align = .{ .mem = 8192, .off = 4096 };
    try std.testing.expectError(error.WalLbaUnaligned, fixture.ctrl.walOpenWrite(0, 0, 0x71));
    try std.testing.expectError(error.WalLbaUnaligned, fixture.ctrl.walOpenRead(0, 0, 0x71));
}

test "a filesystem that refuses a direct open stops the leaf" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const fd = try fixture.create(0, 0, 0x72);
    _ = std.os.linux.close(fd);

    fixture.ctrl.test_fail_direct_io = true;
    try std.testing.expectError(error.WalDirectUnsupported, fixture.ctrl.walOpenWrite(0, 0, 0x72));
    try std.testing.expectError(error.WalDirectUnsupported, fixture.ctrl.walOpenRead(0, 0, 0x72));
}

test "the writer and the reader hold the leaf direct" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const fd = try fixture.create(0, 0, 0x73);
    _ = std.os.linux.close(fd);

    const writer = try fixture.ctrl.walOpenWrite(0, 0, 0x73);
    defer fixture.ctrl.closeWalWrite(0, writer);
    const write_flags = try res_handle.openFlags(res_handle.borrow(&writer.fd));
    try std.testing.expect(write_flags & res_handle.O_DIRECT != 0);

    const reader = try fixture.ctrl.walOpenRead(0, 0, 0x73);
    defer fixture.ctrl.walCloseRead(reader);
    const read_flags = try res_handle.openFlags(reader.fd);
    try std.testing.expect(read_flags & res_handle.O_DIRECT != 0);
}

test "a shmem battery is a sized tmpfs file locked for the controller's life" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    const shm = testShmFor(dir) orelse return error.SkipZigTest;

    var cfg: config.Config = .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = shm, .dir = dir, .buffers = 4, .lba = config.kib(4) } },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };

    var ctrl: Controller = undefined;
    try ctrl.init(allocator, &cfg);
    defer ctrl.deinit();

    try ctrl.acquireWalBattery();
    const held = ctrl.wal_battery_fd orelse return error.TestUnexpectedResult;
    const areas = ctrl.wal_pairs + cfg.snapshots.slots;
    try std.testing.expectEqual(
        @as(u64, @intCast(areas * ctrl.wal_area_stride)),
        try res_handle.fileSize(res_handle.borrow(&held)),
    );

    // The battery is locked for as long as the descriptor lives: a second
    // opener cannot take it, which is what keeps two processes off one file.
    const path_z = try allocator.dupeSentinel(u8, shm, 0);
    defer allocator.free(path_z);
    const other_raw = std.os.linux.open(path_z, .{ .ACCMODE = .RDWR }, 0);
    if (std.os.linux.errno(other_raw) != .SUCCESS) return error.TestUnexpectedResult;
    const other: posix.fd_t = @intCast(other_raw);
    defer _ = std.os.linux.close(other);
    try std.testing.expect(!try res_handle.tryLockExclusive(other));
}

test "a second owner of the battery is refused at startup" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    const shm = testShmFor(dir) orelse return error.SkipZigTest;

    var cfg: config.Config = .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = shm, .dir = dir, .buffers = 4, .lba = config.kib(4) } },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };

    var first: Controller = undefined;
    try first.init(allocator, &cfg);
    defer first.deinit();
    try first.acquireWalBattery();

    var second: Controller = undefined;
    try second.init(allocator, &cfg);
    defer second.deinit();
    try std.testing.expectError(error.WalBatteryLocked, second.acquireWalBattery());
}

test "a battery whose sidecar disagrees is refused, not overwritten" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    if (testShmFor(dir) == null) return error.SkipZigTest;
    const shm = try std.fmt.allocPrint(allocator, "/dev/shm/mpy6a-sidecar-{s}.battery", .{tmp.sub_path[0..]});
    defer allocator.free(shm);
    defer testShmUnlink(shm);

    var cfg: config.Config = .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = shm, .dir = dir, .buffers = 4, .lba = config.kib(4) } },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };

    // The first run mints the battery and its sidecar.
    {
        var ctrl: Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();
        try ctrl.acquireWalBattery();
    }

    // A sidecar naming another geometry is another deployment's battery: the
    // controller refuses instead of mapping bytes it cannot attribute.
    const meta = try std.fmt.allocPrint(allocator, "{s}.meta", .{shm});
    defer allocator.free(meta);
    const meta_z = try allocator.dupeSentinel(u8, meta, 0);
    defer allocator.free(meta_z);
    const meta_raw = std.os.linux.open(meta_z, .{ .ACCMODE = .RDWR }, 0);
    if (std.os.linux.errno(meta_raw) != .SUCCESS) return error.TestUnexpectedResult;
    const meta_fd: posix.fd_t = @intCast(meta_raw);
    var held = res_handle.adopt(meta_fd);
    defer _ = res_handle.close(&held);
    const blank = std.mem.zeroes([@sizeOf(BatteryMeta)]u8);
    try res_handle.writeAll(meta_fd, &blank);

    var second: Controller = undefined;
    try second.init(allocator, &cfg);
    defer second.deinit();
    try std.testing.expectError(error.WalBatteryMismatch, second.acquireWalBattery());
}

test "a battery on a filesystem that is not tmpfs is refused at startup" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    const shm = try std.fmt.allocPrint(allocator, "{s}/battery", .{dir});
    defer allocator.free(shm);
    const shm_z = try allocator.dupeSentinel(u8, shm, 0);
    defer allocator.free(shm_z);
    defer _ = std.os.linux.unlink(shm_z);

    var cfg: config.Config = .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = shm, .dir = dir, .buffers = 4, .lba = config.kib(4) } },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };

    var ctrl: Controller = undefined;
    try ctrl.init(allocator, &cfg);
    defer ctrl.deinit();
    try std.testing.expectError(error.WalShmemNotTmpfs, ctrl.acquireWalBattery());
}

test "a shmem reopen walks the chain the crash left" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    // Not a fixture name: this battery must outlive its first controller, so
    // the two runs are one battery, exactly as a process restart leaves it.
    if (testShmFor(dir) == null) return error.SkipZigTest;
    const shm = try std.fmt.allocPrint(allocator, "/dev/shm/mpy6a-reopen-{s}.battery", .{tmp.sub_path[0..]});
    defer allocator.free(shm);
    defer testShmUnlink(shm);

    var cfg: config.Config = .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = shm, .dir = dir, .buffers = 4, .lba = config.kib(4) } },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };

    const tag: u128 = 0xA00;
    const data = try allocator.alloc(u8, 700);
    defer allocator.free(data);
    for (data, 0..) |*byte, i| byte.* = @truncate(i *% 31);

    // The first run writes one record that never fills a buffer: the whole
    // chain stays in the battery, which is the crash shape the file cannot
    // describe.
    {
        var ctrl: Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        try ctrl.ensureIndexDir(0);
        const dir_path = try ctrl.indexDirPath(0);
        defer allocator.free(dir_path);
        const path = try wal.walPath(allocator, dir_path, 0, 0, tag);
        defer allocator.free(path);

        const path_z = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_z);
        const file_raw = std.os.linux.open(path_z, .{ .ACCMODE = .RDWR, .CREAT = true, .DIRECT = true }, 0o644);
        if (std.os.linux.errno(file_raw) != .SUCCESS) return error.TestUnexpectedResult;
        _ = std.os.linux.close(@intCast(file_raw));

        const writer = try ctrl.walOpenWrite(0, 0, tag);
        try std.testing.expectEqual(tag, writer.head);
        try writer.write(0xA01, tag, data);
        try std.testing.expectEqual(@as(u64, 0), writer.flushed_upto);
    }

    // The second run is a new process as far as the battery is concerned: it
    // walks the same live tail and chains from the state it carries.
    {
        var ctrl: Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        const writer = try ctrl.walOpenWrite(0, 0, tag);
        try std.testing.expectEqual(@as(u64, 0), writer.current);
        try std.testing.expectEqual(@as(u32, @intCast(wal.framedLen(data.len))), writer.cursor);
        try std.testing.expectEqual(@as(u128, 0xA01), writer.head);
        try std.testing.expectEqual(@as(u64, 0), writer.flushed_upto);
        try std.testing.expectError(error.WalGap, writer.write(0xA02, tag, data));
        try writer.write(0xA02, 0xA01, data);
    }
}

// ============================================================================
// Index directory and registry
// ============================================================================

/// A controller over a throwaway WAL root with `hosts` data sets, for the
/// registry's cold helpers.
const RegistryFixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    cfg: config.Config,
    ctrl: Controller,

    fn init(self: *RegistryFixture, hosts: u32, keep: u32) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(
            std.testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        self.cfg = .{
            .indexes = 2,
            .elephants = 1,
            .queue_depth = 64,
            .cross_task_slots = 8,
            .sqpoll_threads = 1,
            .ring_slots_capacity = 4096,
            .wal = .{ .shmem = .{ .shm = "shm", .dir = self.dir, .buffers = 4, .hosts = hosts, .lba = config.kib(1) } },
            .snapshots = .{ .registry_keep = keep },
            .logging = .{
                .method = .{ .json = {} },
                .pool_capacity = 64,
                .pool_frame_size = config.bytes(1024),
            },
        };
        try self.ctrl.init(std.testing.allocator, &self.cfg);
    }

    fn deinit(self: *RegistryFixture) void {
        self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }
};

/// Writes `bytes` into `path`, creating or truncating it.
fn writeRawFile(path: []const u8, bytes: []const u8) !void {
    const path_z = try std.testing.allocator.dupeSentinel(u8, path, 0);
    defer std.testing.allocator.free(path_z);

    const fd_raw = std.os.linux.open(path_z, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .TRUNC = true,
    }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    const fd: posix.fd_t = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);

    var done: usize = 0;
    while (done < bytes.len) {
        const res = std.os.linux.write(fd, bytes[done..].ptr, bytes.len - done);
        const write_errno = std.os.linux.errno(res);
        if (write_errno != .SUCCESS) return std.posix.unexpectedErrno(write_errno);
        done += res;
    }
}

/// Reads `path` whole.
fn readRawFile(path: []const u8) ![]u8 {
    const path_z = try std.testing.allocator.dupeSentinel(u8, path, 0);
    defer std.testing.allocator.free(path_z);

    const fd_raw = std.os.linux.open(path_z, .{ .ACCMODE = .RDONLY }, 0);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    const fd: posix.fd_t = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);

    const size = try res_handle.fileSize(fd);
    const bytes = try std.testing.allocator.alloc(u8, @intCast(size));
    errdefer std.testing.allocator.free(bytes);

    var got: usize = 0;
    while (got < bytes.len) {
        const at: posix.off_t = @intCast(got);
        const res = std.os.linux.pread(fd, bytes[got..].ptr, bytes.len - got, at);
        const read_errno = std.os.linux.errno(res);
        if (read_errno != .SUCCESS) return std.posix.unexpectedErrno(read_errno);
        if (res == 0) return error.EndOfStream;
        got += res;
    }
    return bytes;
}

test "the index directory hosts every leaf of its own pair" {
    const allocator = std.testing.allocator;

    var fixture: RegistryFixture = undefined;
    try fixture.init(2, 3);
    defer fixture.deinit();

    const dir_path = try fixture.ctrl.indexDirPath(1);
    defer allocator.free(dir_path);
    const want_dir = try std.fmt.allocPrint(allocator, "{s}/index.1", .{fixture.dir});
    defer allocator.free(want_dir);
    try std.testing.expectEqualStrings(want_dir, dir_path);

    const registry = try fixture.ctrl.registryPath(1);
    defer allocator.free(registry);
    const want_registry = try std.fmt.allocPrint(allocator, "{s}/registry.jsonl", .{want_dir});
    defer allocator.free(want_registry);
    try std.testing.expectEqualStrings(want_registry, registry);

    const pending = try fixture.ctrl.registryPendingPath(1);
    defer allocator.free(pending);
    const want_pending = try std.fmt.allocPrint(allocator, "{s}/registry.pending", .{want_dir});
    defer allocator.free(want_pending);
    try std.testing.expectEqualStrings(want_pending, pending);

    // The leaves are globally unique and stay so: only the directory moves.
    const tag: u128 = 0x2A;
    const wal_leaf = try wal.walPath(allocator, want_dir, 1, 1, tag);
    defer allocator.free(wal_leaf);
    const snapshot_leaf = try wal.snapshotPath(allocator, want_dir, 1, 1, tag);
    defer allocator.free(snapshot_leaf);

    const want_wal = try std.fmt.allocPrint(
        allocator,
        "{s}/wal.1.1.{x:0>32}",
        .{ want_dir, tag },
    );
    defer allocator.free(want_wal);
    const want_snapshot = try std.fmt.allocPrint(
        allocator,
        "{s}/snapshot.1.1.{x:0>32}",
        .{ want_dir, tag },
    );
    defer allocator.free(want_snapshot);
    try std.testing.expectEqualStrings(want_wal, wal_leaf);
    try std.testing.expectEqualStrings(want_snapshot, snapshot_leaf);
}

test "ensureIndexDir creates the directory once and is idempotent" {
    const allocator = std.testing.allocator;

    var fixture: RegistryFixture = undefined;
    try fixture.init(2, 3);
    defer fixture.deinit();

    const dir_path = try fixture.ctrl.indexDirPath(1);
    defer allocator.free(dir_path);

    try fixture.ctrl.ensureIndexDir(1);
    try fixture.ctrl.ensureIndexDir(1);

    // The directory is openable, which a missing one is not.
    const dir_z = try allocator.dupeSentinel(u8, dir_path, 0);
    defer allocator.free(dir_z);
    const fd_raw = std.os.linux.open(dir_z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(fd_raw));
    _ = std.os.linux.close(@intCast(fd_raw));

    // A file can only land inside an existing directory.
    const probe = try std.fmt.allocPrint(allocator, "{s}/probe", .{dir_path});
    defer allocator.free(probe);
    try writeRawFile(probe, "x");
}

test "an absent registry is null and the first rewrite creates one line" {
    const allocator = std.testing.allocator;

    var fixture: RegistryFixture = undefined;
    try fixture.init(1, 3);
    defer fixture.deinit();

    try std.testing.expectEqual(
        @as(?[]Controller.RegistryEntry, null),
        try fixture.ctrl.loadRegistry(0),
    );

    const snapshot_path = try std.fmt.allocPrint(allocator, "{s}/index.0/snapshot.0.0.0000000000000000000000000000002a", .{fixture.dir});
    defer allocator.free(snapshot_path);
    const wal_path = try std.fmt.allocPrint(allocator, "{s}/index.0/wal.0.0.0000000000000000000000000000002a", .{fixture.dir});
    defer allocator.free(wal_path);

    try fixture.ctrl.rewriteRegistry(0, .{
        .host_idx = 0,
        .snapshot_path = snapshot_path,
        .wal_path = wal_path,
        .state = 42,
    });

    const registry = try fixture.ctrl.registryPath(0);
    defer allocator.free(registry);

    const want = try std.fmt.allocPrint(
        allocator,
        "{{\"host_idx\":0,\"snapshot_path\":\"{s}\",\"wal_path\":\"{s}\",\"state\":42}}\n",
        .{ snapshot_path, wal_path },
    );
    defer allocator.free(want);
    const raw = try readRawFile(registry);
    defer allocator.free(raw);
    try std.testing.expectEqualStrings(want, raw);

    const loaded = (try fixture.ctrl.loadRegistry(0)).?;
    defer fixture.ctrl.freeRegistry(loaded);
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqual(@as(u8, 0), loaded[0].host_idx);
    try std.testing.expectEqual(@as(u128, 42), loaded[0].state);
    try std.testing.expectEqualStrings(snapshot_path, loaded[0].snapshot_path);
    try std.testing.expectEqualStrings(wal_path, loaded[0].wal_path);

    const winning = Controller.lastLineFor(loaded, 0).?;
    try std.testing.expectEqual(@as(u128, 42), winning.state);
}

test "the rewrite compacts per host and drops inert hosts" {
    const allocator = std.testing.allocator;

    var fixture: RegistryFixture = undefined;
    try fixture.init(2, 3);
    defer fixture.deinit();

    try fixture.ctrl.ensureIndexDir(0);
    const registry = try fixture.ctrl.registryPath(0);
    defer allocator.free(registry);

    // A file naming a host the config no longer hosts, plus two hosted hosts.
    try writeRawFile(registry,
        \\{"host_idx":0,"snapshot_path":"s0","wal_path":"w0","state":1}
        \\{"host_idx":5,"snapshot_path":"s5","wal_path":"w5","state":9}
        \\{"host_idx":1,"snapshot_path":"s1","wal_path":"w1","state":2}
        \\
    );

    var next_state: u128 = 10;
    while (next_state < 15) : (next_state += 1) {
        try fixture.ctrl.rewriteRegistry(0, .{
            .host_idx = 0,
            .snapshot_path = @constCast("new-s"),
            .wal_path = @constCast("new-w"),
            .state = next_state,
        });
    }

    const loaded = (try fixture.ctrl.loadRegistry(0)).?;
    defer fixture.ctrl.freeRegistry(loaded);

    // Keep is 3: the rewrite keeps the three newest lines and then appends the
    // new one, so host 0 holds four and host 1 keeps its one. The inert host is
    // gone.
    try std.testing.expectEqual(@as(usize, 5), loaded.len);
    try std.testing.expectEqual(@as(u128, 11), loaded[0].state);
    try std.testing.expectEqual(@as(u128, 12), loaded[1].state);
    try std.testing.expectEqual(@as(u128, 13), loaded[2].state);
    try std.testing.expectEqual(@as(u8, 1), loaded[3].host_idx);
    try std.testing.expectEqual(@as(u128, 2), loaded[3].state);
    try std.testing.expectEqual(@as(u128, 14), loaded[4].state);

    // The verbatim survivors keep their original rendering.
    try std.testing.expectEqualStrings("s1", loaded[3].snapshot_path);
    try std.testing.expectEqualStrings("w1", loaded[3].wal_path);

    try std.testing.expectEqual(@as(u128, 14), Controller.lastLineFor(loaded, 0).?.state);
    try std.testing.expectEqual(@as(u128, 2), Controller.lastLineFor(loaded, 1).?.state);
}

test "an unparseable registry line is the distinct fatality" {
    const allocator = std.testing.allocator;

    var fixture: RegistryFixture = undefined;
    try fixture.init(1, 3);
    defer fixture.deinit();

    try fixture.ctrl.ensureIndexDir(0);
    const registry = try fixture.ctrl.registryPath(0);
    defer allocator.free(registry);

    try writeRawFile(registry,
        \\{"host_idx":0,"snapshot_path":"s","wal_path":"w","state":1}
        \\not json at all
        \\
    );
    try std.testing.expectError(error.RegistryCorrupt, fixture.ctrl.loadRegistry(0));

    // A structurally valid line with a missing key is just as corrupt.
    try writeRawFile(registry, "{\"host_idx\":0,\"snapshot_path\":\"s\"}\n");
    try std.testing.expectError(error.RegistryCorrupt, fixture.ctrl.loadRegistry(0));

    // The rewrite propagates the same fatality before it writes anything.
    try std.testing.expectError(error.RegistryCorrupt, fixture.ctrl.rewriteRegistry(0, .{
        .host_idx = 0,
        .snapshot_path = @constCast("s"),
        .wal_path = @constCast("w"),
        .state = 1,
    }));
}

test "the rewrite truncates a leftover staging file" {
    const allocator = std.testing.allocator;

    var fixture: RegistryFixture = undefined;
    try fixture.init(1, 3);
    defer fixture.deinit();

    try fixture.ctrl.ensureIndexDir(0);
    const pending = try fixture.ctrl.registryPendingPath(0);
    defer allocator.free(pending);
    try writeRawFile(pending, "junk from a crashed procedure, plus a lot of it\n");

    try fixture.ctrl.rewriteRegistry(0, .{
        .host_idx = 0,
        .snapshot_path = @constCast("s"),
        .wal_path = @constCast("w"),
        .state = 7,
    });

    const registry = try fixture.ctrl.registryPath(0);
    defer allocator.free(registry);
    const fixed = try readRawFile(registry);
    defer allocator.free(fixed);
    try std.testing.expectEqualStrings(
        "{\"host_idx\":0,\"snapshot_path\":\"s\",\"wal_path\":\"w\",\"state\":7}\n",
        fixed,
    );

    // The rename consumed the staging name: no junk survives it.
    const staged_z = try allocator.dupeSentinel(u8, pending, 0);
    defer allocator.free(staged_z);
    const staged_fd = std.os.linux.open(staged_z, .{ .ACCMODE = .RDONLY }, 0);
    const staged_errno = std.os.linux.errno(staged_fd);
    if (staged_errno == .SUCCESS) _ = std.os.linux.close(@intCast(staged_fd));
    try std.testing.expectEqual(std.os.linux.E.NOENT, staged_errno);
}

test "a registry state above maxInt(u64) round-trips" {
    const allocator = std.testing.allocator;

    var fixture: RegistryFixture = undefined;
    try fixture.init(1, 3);
    defer fixture.deinit();

    const big: u128 = @as(u128, std.math.maxInt(u64)) + 12345;
    try fixture.ctrl.rewriteRegistry(0, .{
        .host_idx = 0,
        .snapshot_path = @constCast("s"),
        .wal_path = @constCast("w"),
        .state = big,
    });

    const loaded = (try fixture.ctrl.loadRegistry(0)).?;
    defer fixture.ctrl.freeRegistry(loaded);
    try std.testing.expectEqual(big, loaded[0].state);

    const registry = try fixture.ctrl.registryPath(0);
    defer allocator.free(registry);
    const raw = try readRawFile(registry);
    defer allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "18446744073709563960") != null);
}

test "the cross-task and snapshot pools are independent on one controller" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Exhaust the cross-task pool; the snapshot pool is untouched.
    var cross: [8]u32 = undefined;
    for (&cross) |*slot| slot.* = try fixture.ctrl.cross_slots.acquire();
    try std.testing.expectEqual(@as(usize, 0), fixture.ctrl.cross_slots.freeCount());
    try std.testing.expectEqual(@as(usize, 8), fixture.ctrl.snapshot_slots.freeCount());

    // And the other way around: the snapshot pool still hands out its own
    // indexes while the cross-task pool stays exhausted.
    var snaps: [8]u32 = undefined;
    for (&snaps, 0..) |*slot, i| {
        slot.* = try fixture.ctrl.snapshot_slots.acquire();
        try std.testing.expectEqual(@as(u32, @intCast(i)), slot.*);
    }
    try std.testing.expectEqual(@as(usize, 0), fixture.ctrl.snapshot_slots.freeCount());
    try std.testing.expectError(error.CrossTaskFull, fixture.ctrl.snapshot_slots.acquire());
    try std.testing.expectError(error.CrossTaskFull, fixture.ctrl.cross_slots.acquire());

    for (snaps) |slot| fixture.ctrl.snapshot_slots.release(slot);
    for (cross) |slot| fixture.ctrl.cross_slots.release(slot);
    try std.testing.expectEqual(@as(usize, 8), fixture.ctrl.snapshot_slots.freeCount());
    try std.testing.expectEqual(@as(usize, 8), fixture.ctrl.cross_slots.freeCount());
}

test "mint renders the pinned names and the teardown releases the job" {
    const allocator = std.testing.allocator;

    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const tag: u128 = 0x2a;
    const job = try fixture.ctrl.mintSnapshotJob(1, 1, tag, 3, 0);
    defer fixture.ctrl.releaseSnapshotJob(job);

    // The identity the procedure's messages and replies are routed by.
    try std.testing.expectEqual(@as(u8, 1), job.host_idx);
    try std.testing.expectEqual(@as(u16, 1), job.index_idx);
    try std.testing.expectEqual(@as(u16, 0), job.ring_idx);
    try std.testing.expectEqual(tag, job.tag);
    try std.testing.expectEqual(@as(u32, 3), job.k);
    try std.testing.expectEqual(SnapshotPhase.create_sent, job.phase);
    try std.testing.expect(!job.fd.isHeld());
    try std.testing.expect(!job.old_fd.isHeld());

    // Both names live under the originating index's directory and carry the
    // pair's identity with the tag, zero-padded to 32 lowercase hex digits.
    const dir = try fixture.ctrl.indexDirPath(1);
    defer allocator.free(dir);
    const want_wal = try std.fmt.allocPrint(allocator, "{s}/wal.1.1.0000000000000000000000000000002a", .{dir});
    defer allocator.free(want_wal);
    const want_snapshot = try std.fmt.allocPrint(allocator, "{s}/snapshot.1.1.0000000000000000000000000000002a", .{dir});
    defer allocator.free(want_snapshot);
    try std.testing.expectEqualStrings(want_wal, job.wal_path);
    try std.testing.expectEqualStrings(want_snapshot, job.snapshot_path);

    // The arena is live and empty: the handler pass allocates the clone and
    // the dump's bytes through it, and the teardown above frees them all under
    // the testing allocator.
    const bytes = try job.arena.allocator().alloc(u8, 128);
    try std.testing.expectEqual(@as(usize, 128), bytes.len);
    const clone = try fixture.ctrl.cloneIndexState(&state.IndexState{
        .state = tag,
        .sessions = state.SessionsMap.init(job.arena.allocator()),
        .replay_queue = replay_queue.ReplayQueue.init(job.arena.allocator()),
        .order = blk: {
            var order: state.OrderList = undefined;
            try order.init(job.arena.allocator(), 4);
            break :blk order;
        },
        .applied = &.{},
    }, job.arena.allocator());
    job.clone = clone;
    try std.testing.expectEqual(tag, job.clone.state);
}

test "nextElephantRing round-robins over the elephant rings" {
    var cfg: config.Config = undefined;
    cfg.indexes = 2;
    cfg.elephants = 3;
    cfg.queue_depth = 64;
    cfg.cross_task_slots = 8;
    cfg.sqpoll_threads = 1;
    cfg.wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } };
    cfg.cluster = null;
    cfg.snapshots = .{};
    cfg.compensators = .{};
    cfg.ring_slots_capacity = 4096;
    cfg.logging = .{
        .method = .{ .json = {} },
        .pool_capacity = 64,
        .pool_frame_size = config.bytes(1024),
    };

    var ctrl: Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    // Elephants occupy the tail of the ring layout, after the front and the
    // indexes.
    const first: u16 = 1 + cfg.indexes;
    for (0..2) |_| {
        for (0..cfg.elephants) |i| {
            try std.testing.expectEqual(first + @as(u16, @intCast(i)), ctrl.nextElephantRing());
        }
    }

    // Two racing threads, each picking one full round twice over: whatever the
    // interleaving, every elephant gets the same share, so the picks are a
    // permutation of a whole number of rounds.
    const Worker = struct {
        ctrl: *Controller,
        counts: *[3]std.atomic.Value(u32),
        first: u16,

        fn run(self: *@This()) void {
            for (0..12) |_| {
                const ring_idx = self.ctrl.nextElephantRing();
                _ = self.counts[ring_idx - self.first].fetchAdd(1, .monotonic);
            }
        }
    };

    var counts = [_]std.atomic.Value(u32){
        std.atomic.Value(u32).init(0),
        std.atomic.Value(u32).init(0),
        std.atomic.Value(u32).init(0),
    };
    var workers = [_]Worker{
        .{ .ctrl = &ctrl, .counts = &counts, .first = first },
        .{ .ctrl = &ctrl, .counts = &counts, .first = first },
    };
    var threads: [2]std.Thread = undefined;
    for (&workers, &threads) |*worker, *thread| thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    for (&threads) |thread| thread.join();

    const expected: u32 = @intCast(2 * 12 / cfg.elephants);
    for (counts) |count| try std.testing.expectEqual(expected, count.load(.monotonic));
}

test "the adoption mark publishes on the pair's control line and clears" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const stride = fixture.ctrl.wal_area_stride;
    try fixture.ctrl.acquireWalBattery();
    const battery = fixture.ctrl.wal_battery.?;
    const buffers = fixture.cfg.wal.buffers();
    const lba = fixture.cfg.wal.lba();

    // Pair 1, host 0: the mark lands on that pair's line only.
    try fixture.ctrl.publishAdoptionMark(0, 1, 3, 0xABC);
    const line = wal.controlLineOf(battery[1 * stride ..][0..stride], buffers, lba);
    try std.testing.expectEqual(@as(u8, 1), line.snapshot_in_progress);
    try std.testing.expectEqual(@as(u16, 3), line.new_wal_buffer_idx);
    try std.testing.expectEqual(@as(u128, 0xABC), line.target_state);
    const untouched = wal.controlLineOf(battery[0..stride], buffers, lba);
    try std.testing.expectEqual(@as(u8, 0), untouched.snapshot_in_progress);

    // The clear zeroes the whole line, not only the flag.
    try fixture.ctrl.clearAdoptionMark(0, 1);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.asBytes(&std.mem.zeroes(wal.BufferHeader)),
        std.mem.asBytes(line),
    );
}

test "the swap copy moves temp ring k's data and headers into the pair area" {
    var fixture: WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const stride = fixture.ctrl.wal_area_stride;
    try fixture.ctrl.acquireWalBattery();
    const battery = fixture.ctrl.wal_battery.?;
    const buffers = fixture.cfg.wal.buffers();
    const lba = fixture.cfg.wal.lba();
    const pairs = fixture.ctrl.wal_pairs;

    // A used temp ring: distinct bytes in both arrays.
    const temp_bytes = battery[wal.tempAreaIdx(0, pairs) * stride ..][0..stride];
    const temp = wal.Area.init(temp_bytes, buffers, lba);
    @memset(temp.data, 0x3c);
    for (temp.headers, 0..) |*header, ordinal| header.* = .{
        .data_len = lba,
        .flags = wal.FLAG_FILLED,
        .buffer_seq = ordinal,
        .crc_running = 7,
        .snapshot_in_progress = 0,
        .new_wal_buffer_idx = 0,
        .last_state = 0x55,
        .target_state = 0,
        ._pad_tail = @splat(0),
    };

    // The pair's mark must not be crossed by the copy.
    try fixture.ctrl.publishAdoptionMark(0, 0, 0, 0x55);

    const moved = try fixture.ctrl.copyTempIntoPair(0, 0);
    const pair_bytes = battery[0..stride];
    try std.testing.expectEqual(@intFromPtr(pair_bytes.ptr), @intFromPtr(moved.data.ptr));

    const pair = wal.Area.init(pair_bytes, buffers, lba);
    try std.testing.expectEqualSlices(u8, temp.data, pair.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(temp.headers),
        std.mem.sliceAsBytes(pair.headers),
    );
    try std.testing.expectEqual(@as(u8, 1), wal.controlLineOf(pair_bytes, buffers, lba).snapshot_in_progress);
}

// ============================================================================
// Startup recovery: the adoption rule and the bring-tail
// ============================================================================

/// A controller over a throwaway WAL root and a plain file standing in for the
/// NVDIMM: PMEM mode maps the device as found, so the battery survives a
/// `reopen` exactly as a crash would leave it.
const PmemFixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    device: []u8,
    cfg: config.Config,
    ctrl: Controller,
    live: bool = false,

    fn init(self: *PmemFixture, hosts: u32) !void {
        const allocator = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{self.tmp.sub_path[0..]});
        errdefer allocator.free(self.dir);
        self.device = try std.fmt.allocPrint(allocator, "{s}/pmem0", .{self.dir});
        errdefer allocator.free(self.device);

        self.cfg = .{
            .indexes = 1,
            .elephants = 1,
            .queue_depth = 64,
            .cross_task_slots = 8,
            .sqpoll_threads = 1,
            .ring_slots_capacity = 4096,
            .wal = .{ .pmem = .{
                .dir = self.dir,
                .device = self.device,
                .buffers = 4,
                .lba = config.kib(1),
                .hosts = hosts,
            } },
            .snapshots = .{ .registry_keep = 8 },
            .logging = .{
                .method = .{ .json = {} },
                .pool_capacity = 64,
                .pool_frame_size = config.bytes(1024),
            },
            .compensators = config.Compensators.marker,
        };

        try self.sizeDevice();
        try self.openCtrl();
    }

    fn sizeDevice(self: *PmemFixture) !void {
        const allocator = std.testing.allocator;
        const pairs = @as(usize, self.cfg.indexes) * self.cfg.wal.hosts();
        const areas = pairs + self.cfg.snapshots.slots;
        const stride = wal.areaStride(self.cfg.wal.buffers(), self.cfg.wal.lba(), std.heap.pageSize());
        const needed = areas * stride;

        const path = try allocator.dupeSentinel(u8, self.device, 0);
        defer allocator.free(path);
        const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
        if (std.os.linux.errno(fd_raw) != .SUCCESS) return error.TestUnexpectedResult;
        const fd: posix.fd_t = @intCast(fd_raw);
        defer _ = std.os.linux.close(fd);
        if (std.os.linux.errno(std.os.linux.ftruncate(fd, @intCast(needed))) != .SUCCESS) {
            return error.TestUnexpectedResult;
        }
    }

    fn openCtrl(self: *PmemFixture) !void {
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        self.live = true;
    }

    /// The crash: tear this process's mapping and handles down, then map the
    /// same device again as a restart would.
    fn reopen(self: *PmemFixture) !void {
        self.ctrl.deinit();
        self.live = false;
        try self.openCtrl();
    }

    fn deinit(self: *PmemFixture) void {
        if (self.live) self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        std.testing.allocator.free(self.device);
        self.tmp.cleanup();
    }
};

fn pmemArea(f: *PmemFixture, idx: usize) wal.Area {
    const bytes = f.ctrl.walArea(idx) catch unreachable;
    return wal.Area.init(bytes, f.cfg.wal.buffers(), f.cfg.wal.lba());
}

fn pmemPair(f: *PmemFixture, host_idx: u8, index_idx: u16) wal.Area {
    return pmemArea(f, wal.areaIndex(host_idx, index_idx, f.cfg.wal.hosts()));
}

fn pmemTemp(f: *PmemFixture, k: u32) wal.Area {
    return pmemArea(f, wal.tempAreaIdx(k, f.ctrl.wal_pairs));
}

fn pmemMark(f: *PmemFixture, host_idx: u8, index_idx: u16) *wal.BufferHeader {
    const pair = wal.areaIndex(host_idx, index_idx, f.cfg.wal.hosts());
    const bytes = f.ctrl.walArea(pair) catch unreachable;
    return wal.controlLineOf(bytes, f.cfg.wal.buffers(), f.cfg.wal.lba());
}

/// Fills an area's arrays with a recognizable chain: distinct bytes and one
/// terminator per slot carrying `base + ordinal`.
fn fillViews(area: wal.Area, byte: u8, base: u128) void {
    @memset(area.data, byte);
    for (area.headers, 0..) |*header, ordinal| {
        header.* = .{
            .data_len = 0,
            .flags = 0,
            .buffer_seq = @intCast(ordinal),
            .crc_running = 0,
            .snapshot_in_progress = 0,
            .new_wal_buffer_idx = 0,
            .last_state = base + ordinal,
            .target_state = 0,
            ._pad_tail = @splat(0),
        };
    }
}

fn pmemCreateFile(f: *PmemFixture, host_idx: u8, index_idx: u16, tag: u128) !posix.fd_t {
    try f.ctrl.ensureIndexDir(index_idx);
    const dir = try f.ctrl.indexDirPath(index_idx);
    defer std.testing.allocator.free(dir);
    const path = try wal.walPath(std.testing.allocator, dir, host_idx, index_idx, tag);
    defer std.testing.allocator.free(path);

    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .DIRECT = true }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return @intCast(fd_raw);
}

fn writeRegistryLine(
    f: *PmemFixture,
    index_idx: u16,
    host_idx: u8,
    wal_tag: u128,
    snapshot_tag: u128,
    state_y: u128,
) !void {
    const dir = try f.ctrl.indexDirPath(index_idx);
    defer std.testing.allocator.free(dir);

    const wal_path = try wal.walPath(std.testing.allocator, dir, host_idx, index_idx, wal_tag);
    defer std.testing.allocator.free(wal_path);
    const snapshot_path = try wal.snapshotPath(std.testing.allocator, dir, host_idx, index_idx, snapshot_tag);
    defer std.testing.allocator.free(snapshot_path);

    try f.ctrl.rewriteRegistry(index_idx, .{
        .host_idx = host_idx,
        .snapshot_path = snapshot_path,
        .wal_path = wal_path,
        .state = state_y,
    });
}

fn isOrdinary(result: Controller.AdoptionResult) bool {
    return std.meta.activeTag(result) == .ordinary;
}

fn isAdopted(result: Controller.AdoptionResult) bool {
    return std.meta.activeTag(result) == .adopted;
}

test "crash row create reply to mark: the pair is ordinary" {
    var f: PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const before = pmemPair(&f, 0, 0);
    fillViews(before, 0x11, 0xA0);

    const result = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(isOrdinary(result));

    const after = pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, before.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(before.headers),
        std.mem.sliceAsBytes(after.headers),
    );
    try std.testing.expectEqual(@as(u8, 0), pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "crash row mark to line commit: the migration aborts and nothing is copied" {
    var f: PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const pair = pmemPair(&f, 0, 0);
    fillViews(pair, 0x11, 0xA0);
    const temp = pmemTemp(&f, 1);
    fillViews(temp, 0x22, 0x900);

    try f.ctrl.publishAdoptionMark(0, 0, 1, 0x900);
    // The winning line is still the previous pair's.
    try writeRegistryLine(&f, 0, 0, 0x800, 0x800, 0x810);

    const result = try f.ctrl.runAdoptionRule(0, 0);
    switch (result) {
        .aborted => |abort| {
            try std.testing.expectEqual(@as(u32, 1), abort.k);
            try std.testing.expectEqual(@as(u128, 0x900), abort.tag);
        },
        else => return error.TestUnexpectedResult,
    }

    // The pair still bears only its old chain, and the mark is gone.
    const after = pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, pair.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(pair.headers),
        std.mem.sliceAsBytes(after.headers),
    );
    try std.testing.expectEqual(@as(u8, 0), pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "crash row line commit to copy: the adoption re-copies ring k" {
    var f: PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const pair = pmemPair(&f, 0, 0);
    fillViews(pair, 0x11, 0xA0);
    const temp = pmemTemp(&f, 1);
    fillViews(temp, 0x22, 0x900);

    try f.ctrl.publishAdoptionMark(0, 0, 1, 0x900);
    // The line names the migrating pair: its WAL leaf carries the marked tag.
    try writeRegistryLine(&f, 0, 0, 0x900, 0x900, 0x910);

    const result = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(isAdopted(result));

    const after = pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, temp.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(temp.headers),
        std.mem.sliceAsBytes(after.headers),
    );
    try std.testing.expectEqual(@as(u8, 0), pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "crash row mid-copy: the adoption finishes the torn pair area forward" {
    var f: PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const pair = pmemPair(&f, 0, 0);
    fillViews(pair, 0x11, 0xA0);
    const temp = pmemTemp(&f, 1);
    fillViews(temp, 0x22, 0x900);

    // The copy started and tore: the first half of both arrays landed.
    const half = pair.data.len / 2;
    @memcpy(pair.data[0..half], temp.data[0..half]);
    @memcpy(
        std.mem.sliceAsBytes(pair.headers[0..2]),
        std.mem.sliceAsBytes(temp.headers[0..2]),
    );

    try f.ctrl.publishAdoptionMark(0, 0, 1, 0x900);
    try writeRegistryLine(&f, 0, 0, 0x900, 0x900, 0x910);

    const result = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(isAdopted(result));

    const after = pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, temp.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(temp.headers),
        std.mem.sliceAsBytes(after.headers),
    );
    try std.testing.expectEqual(@as(u8, 0), pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "crash row copy to mark clear: the repeated copy is a no-op" {
    var f: PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const pair = pmemPair(&f, 0, 0);
    const temp = pmemTemp(&f, 1);
    fillViews(temp, 0x22, 0x900);
    @memcpy(pair.data, temp.data);
    @memcpy(std.mem.sliceAsBytes(pair.headers), std.mem.sliceAsBytes(temp.headers));

    try f.ctrl.publishAdoptionMark(0, 0, 1, 0x900);
    try writeRegistryLine(&f, 0, 0, 0x900, 0x900, 0x910);

    const first = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(isAdopted(first));
    try std.testing.expectEqual(@as(u8, 0), pmemMark(&f, 0, 0).snapshot_in_progress);

    // The crash between the copy and the clear leaves the mark set; the second
    // run repeats the copy, which is the same bytes.
    try f.ctrl.publishAdoptionMark(0, 0, 1, 0x900);
    const second = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(isAdopted(second));

    const after = pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, temp.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(temp.headers),
        std.mem.sliceAsBytes(after.headers),
    );
    try std.testing.expectEqual(@as(u8, 0), pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "crash row post-swap: the new pair is ordinary" {
    var f: PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const pair = pmemPair(&f, 0, 0);
    fillViews(pair, 0x33, 0x910);
    try writeRegistryLine(&f, 0, 0, 0x900, 0x900, 0x910);

    const result = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(isOrdinary(result));

    const after = pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, pair.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(pair.headers),
        std.mem.sliceAsBytes(after.headers),
    );
}

/// A synchronous sink that also writes the run into the file: the battery and
/// the file advance together, as a PMEM flush does with `RWF.DSYNC`.
/// `flushComplete` then publishes the resume terminators exactly as a real
/// completion would.
const FileSink = struct {
    fn room(ctx: ?*anyopaque, writer: *wal.WalWriteFile) wal.WalError!void {
        _ = ctx;
        _ = writer;
    }

    fn submit(ctx: ?*anyopaque, writer: *wal.WalWriteFile, ordinal: u64, count: u32) void {
        _ = ctx;
        const data = writer.runData(ordinal, count);
        const base: posix.off_t = @intCast(ordinal * @as(u64, writer.lba));
        var done: usize = 0;
        while (done < data.len) {
            const at = base + @as(posix.off_t, @intCast(done));
            const res = std.os.linux.pwrite(res_handle.borrow(&writer.fd), data[done..].ptr, data.len - done, at);
            const errno = std.os.linux.errno(res);
            if (errno != .SUCCESS) {
                writer.fault(errno);
                return;
            }
            done += res;
        }
        writer.flushComplete(count);
    }

    fn install(writer: *wal.WalWriteFile) void {
        writer.sink = .{ .room = room, .submit = submit };
    }
};

/// One 494-byte op frames to exactly one 512-byte buffer, so every record
/// fills and flushes immediately under the synchronous sink.
const tail_op_len: usize = 494;

fn tailOp(seed: u8) [tail_op_len]u8 {
    var op: [tail_op_len]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% seed);
    return op;
}

test "the bring-tail recovers the inter-write cut's surplus record" {
    var f: PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const old_tag: u128 = 8;
    const x: u128 = 9;
    const y: u128 = 10;
    const k: u32 = 0;

    const opened = try pmemCreateFile(&f, 0, 0, old_tag);
    _ = std.os.linux.close(opened);
    const old = try f.ctrl.walOpenWrite(0, 0, old_tag);
    FileSink.install(old);

    var op9 = tailOp(9);
    var op10 = tailOp(10);
    var op11 = tailOp(11);
    var op12 = tailOp(12);
    var op13 = tailOp(13);
    try old.write(9, old.head, &op9);
    try old.write(10, 9, &op10);

    // The window: the new writer runs on temp ring 0, its file named `X` and
    // its chain anchored at the clone state `Y`.
    const new = try f.ctrl.walAdoptWrite(0, 0, k, y, try pmemCreateFile(&f, 0, 0, x));
    FileSink.install(new);
    try f.ctrl.publishAdoptionMark(0, 0, k, x);

    try new.write(11, new.head, &op11);
    try old.write(11, old.head, &op11);
    try new.write(12, new.head, &op12);
    try old.write(12, old.head, &op12);
    // The cut: new first, old never.
    try new.write(13, new.head, &op13);

    // The crash: the new writer dies, the mark survives, the process goes.
    f.ctrl.closeWalWrite(null, new);
    try f.reopen();

    const adoption = try f.ctrl.runAdoptionRule(0, 0);
    switch (adoption) {
        .aborted => |abort| {
            try std.testing.expectEqual(k, abort.k);
            try std.testing.expectEqual(x, abort.tag);
        },
        else => return error.TestUnexpectedResult,
    }

    const reopened = try f.ctrl.walOpenWrite(0, 0, old_tag);
    FileSink.install(reopened);
    try std.testing.expectEqual(@as(u128, 12), reopened.head);
    const head_before = reopened.head;

    var tail = Controller.TailSink.init(std.testing.allocator);
    defer tail.deinit();
    try f.ctrl.bringTail(0, 0, k, x, reopened, head_before, &tail);

    // The seek delivers the floor's own record (already old-side) and the
    // surplus; only the surplus is appended.
    try std.testing.expectEqual(@as(usize, 2), tail.records.items.len);
    try std.testing.expectEqual(@as(u128, 12), tail.records.items[0].state_idx);
    try std.testing.expectEqual(@as(u128, 13), tail.records.items[1].state_idx);
    try std.testing.expectEqual(@as(u128, 13), reopened.head);

    // The old chain now replays every record the new side had, once each.
    var collected = Controller.TailSink.init(std.testing.allocator);
    defer collected.deinit();
    {
        const reader = try f.ctrl.walOpenRead(0, 0, old_tag);
        defer f.ctrl.walCloseRead(reader);
        const process = try reader.beginRead(std.testing.allocator, .read_all, .{
            .ctx = &collected,
            .apply = Controller.TailSink.apply,
        });
        defer reader.endRead(std.testing.allocator, process);
        try process.drive(null);
    }
    try std.testing.expectEqual(@as(usize, 5), collected.records.items.len);
    for (collected.records.items, 0..) |record, i| {
        try std.testing.expectEqual(@as(u128, @intCast(9 + i)), record.state_idx);
    }

    // The chain continues: the floor is the head it just reached.
    var op14 = tailOp(14);
    try reopened.write(14, reopened.head, &op14);
    try std.testing.expectEqual(@as(u128, 14), reopened.head);
    try std.testing.expectEqual(@as(u8, 0), pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "the bring-tail's empty delivery is a no-op" {
    var f: PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const old_tag: u128 = 8;
    const x: u128 = 9;
    const y: u128 = 10;

    const opened = try pmemCreateFile(&f, 0, 0, old_tag);
    _ = std.os.linux.close(opened);
    const old = try f.ctrl.walOpenWrite(0, 0, old_tag);
    FileSink.install(old);
    var op9 = tailOp(9);
    var op10 = tailOp(10);
    try old.write(9, old.head, &op9);
    try old.write(10, 9, &op10);

    // The window opened (mark, mint) but the composite never served.
    const new = try f.ctrl.walAdoptWrite(0, 0, 0, y, try pmemCreateFile(&f, 0, 0, x));
    FileSink.install(new);
    try f.ctrl.publishAdoptionMark(0, 0, 0, x);
    f.ctrl.closeWalWrite(null, new);
    try f.reopen();

    const adoption = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(std.meta.activeTag(adoption) == .aborted);

    const reopened = try f.ctrl.walOpenWrite(0, 0, old_tag);
    FileSink.install(reopened);
    const size_before = try res_handle.fileSize(res_handle.borrow(&reopened.fd));
    try std.testing.expectEqual(@as(u128, 10), reopened.head);

    var tail = Controller.TailSink.init(std.testing.allocator);
    defer tail.deinit();
    try f.ctrl.bringTail(0, 0, 0, x, reopened, reopened.head, &tail);

    try std.testing.expectEqual(@as(usize, 0), tail.records.items.len);
    try std.testing.expectEqual(@as(u128, 10), reopened.head);
    try std.testing.expectEqual(size_before, try res_handle.fileSize(res_handle.borrow(&reopened.fd)));

    // And the writer still serves.
    var op11 = tailOp(11);
    try reopened.write(11, reopened.head, &op11);
}

// The ownership guard (designs/refactor-lifetime-controller.md §M7). Logic
// files may use descriptors but never acquire, release or commit them: that
// is the controller's job. The guard reads the sources themselves, so a new
// call site cannot slip in under review. It scans up to the first line
// beginning with `test `, below which the fixtures stand in for the OS and
// may call whatever they need.

/// Every logic file under the guard, with its source embedded at compile time.
/// `@embedFile` resolves against `src/`, the directory of this file, and
/// `build.zig` compiles each of these files separately, so none is optional.
const watched_sources = [_]struct { name: []const u8, text: []const u8 }{
    .{ .name = "front.zig", .text = @embedFile("front.zig") },
    .{ .name = "index.zig", .text = @embedFile("index.zig") },
    .{ .name = "snapshot.zig", .text = @embedFile("snapshot.zig") },
    .{ .name = "wal.zig", .text = @embedFile("wal.zig") },
    .{ .name = "logging.zig", .text = @embedFile("logging.zig") },
    .{ .name = "elephant.zig", .text = @embedFile("elephant.zig") },
    .{ .name = "main.zig", .text = @embedFile("main.zig") },
    .{ .name = "cluster_transport.zig", .text = @embedFile("cluster_transport.zig") },
    .{ .name = "consensus_driver.zig", .text = @embedFile("consensus_driver.zig") },
};

/// Acquire, release and commit calls that belong to this file. Using a
/// descriptor (`read`, `write`, `pread`, `pwrite`, `statx`, `getpeername`,
/// `poll`) and submitting it to the ring stay in the logic; opening, closing,
/// mapping, unlinking, binding and syncing move here.
const forbidden_calls = [_][]const u8{
    "std.os.linux.open",
    "std.os.linux.close",
    "std.os.linux.mmap",
    "std.os.linux.munmap",
    "std.os.linux.unlink",
    "std.os.linux.rename",
    "std.os.linux.mkdir",
    "std.os.linux.socket",
    "std.os.linux.bind",
    "std.os.linux.listen",
    "std.os.linux.signalfd",
    "std.os.linux.symlink",
    "std.os.linux.socketpair",
    "std.os.linux.fdatasync",
    "std.os.linux.fsync",
    "std.os.linux.flock",
    "std.os.linux.fallocate",
    "std.os.linux.fstatfs",
    "posix.open",
    "posix.close",
    "posix.mmap",
    "posix.munmap",
    "posix.unlink",
    "posix.rename",
    "posix.mkdir",
    "posix.socket",
    "posix.bind",
    "posix.listen",
    "posix.signalfd",
    "posix.flock",
    "posix.fallocate",
    "posix.fstatfs",
    "zigring.createTCPClientSocket",
    "zigring.createServerSocket",
    "zigring.createPeerServerSocket",
    "zigring.pushClose",
};

/// An object that owns a descriptor and has to die through the controller.
const OwnedDestroy = struct {
    victim: []const u8,
    spelled: []const u8,
};

const owned_destroys = [_]OwnedDestroy{
    .{ .victim = "old_writer", .spelled = "allocator.destroy(old_writer)" },
    .{ .victim = "new_writer", .spelled = "allocator.destroy(new_writer)" },
    .{ .victim = "logger", .spelled = "allocator.destroy(logger)" },
    .{ .victim = "job", .spelled = "allocator.destroy(job)" },
};

/// A source line the guard refused.
const GuardHit = struct {
    line: usize,
    token: []const u8,
};

fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// True when `line` carries `token` at `at` as a whole name, so `posix.open`
/// does not match `posix.openat` and `std.os.linux.socket` does not match
/// `std.os.linux.socketpair`.
fn tokenAt(line: []const u8, at: usize, token: []const u8) bool {
    if (at + token.len > line.len) return false;
    if (!std.mem.eql(u8, line[at .. at + token.len], token)) return false;
    if (at > 0 and isIdentByte(line[at - 1])) return false;
    const end = at + token.len;
    if (end < line.len and isIdentByte(line[end])) return false;
    return true;
}

fn holdsToken(line: []const u8, token: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, token)) |at| {
        if (tokenAt(line, at, token)) return true;
        from = at + 1;
    }
    return false;
}

/// The destruction of an owning object on the line, if any. The argument may
/// be padded with spaces, but it has to be one of the watched names, not a
/// longer identifier that merely starts with one.
fn destroyedOwner(line: []const u8) ?[]const u8 {
    const call = "allocator.destroy(";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, call)) |at| {
        const arg = std.mem.trimStart(u8, line[at + call.len ..], " \t");
        for (owned_destroys) |entry| {
            if (!std.mem.startsWith(u8, arg, entry.victim)) continue;
            const tail = std.mem.trimStart(u8, arg[entry.victim.len..], " \t");
            if (tail.len > 0 and tail[0] == ')') return entry.spelled;
        }
        from = at + 1;
    }
    return null;
}

/// The first forbidden operation above the first `test ` line, if any.
fn firstForbidden(text: []const u8) ?GuardHit {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        if (std.mem.startsWith(u8, line, "test ")) return null;
        for (forbidden_calls) |token| {
            if (holdsToken(line, token)) return .{ .line = number, .token = token };
        }
        if (destroyedOwner(line)) |spelled| return .{ .line = number, .token = spelled };
    }
    return null;
}

test "logic files reach resource management only through the controller" {
    for (watched_sources) |source| {
        const hit = firstForbidden(source.text) orelse continue;
        std.debug.print(
            "{s}:{d}: `{s}` above the first `test ` line; acquire and release belong to resources.zig " ++
                "(designs/refactor-lifetime-controller.md §M7)\n",
            .{ source.name, hit.line, hit.token },
        );
        return error.ResourceManagementOutsideController;
    }
}

test "the guard tells a forbidden call from its neighbours and from fixtures" {
    const testing = std.testing;

    try testing.expect(firstForbidden("const fd = try std.os.linux.open(path, .{}, 0);\n") != null);
    try testing.expect(firstForbidden("_ = std.os.linux.close(fd);\n") != null);
    try testing.expect(firstForbidden("const s = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);\n") != null);
    try testing.expect(firstForbidden("const sock = try zigring.createTCPClientSocket();\n") != null);
    try testing.expect(firstForbidden("zigring.pushClose(&ring.sqstream, task, fd);\n") != null);
    try testing.expect(firstForbidden("self.allocator.destroy(job);\n") != null);
    try testing.expect(firstForbidden("self.allocator.destroy( job );\n") != null);

    // Below the first `test ` line the OS stand-ins have their rights.
    try testing.expect(firstForbidden("test \"x\" {\n    _ = std.os.linux.close(fd);\n}\n") == null);

    // Neighbours that only share a prefix are not the forbidden calls.
    try testing.expect(firstForbidden("const fd = try posix.openat(dir, name, .{}, 0);\n") == null);
    try testing.expect(firstForbidden("ctx.ctrl.closeFd(fd);\n") == null);
    try testing.expect(firstForbidden("_ = ctrl.closeHeld(&pair.fd);\n") == null);
    try testing.expect(firstForbidden("self.allocator.destroy(jobs);\n") == null);

    // A hit reports the line and the name it found.
    const hit = firstForbidden("// setup\nconst fd = try std.os.linux.openat(path);\n_ = posix.close(fd);\n").?;
    try testing.expectEqual(@as(usize, 3), hit.line);
    try testing.expectEqualStrings("posix.close", hit.token);
}

test "busy force overrides the metrics until the next busy" {
    const testing = std.testing;

    const cfg: config.Config = .{ .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } } };
    const yellow: state.Thresholds = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 };
    const red: state.Thresholds = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 };

    var conn = ClientConn{ .compensator_id = 1, .live = true };

    // Without a `Busy` the connection is green.
    try testing.expectEqual(ClientConn.Level.green, conn.levelAt(&cfg, yellow, red, 10));

    // The metrics alone put it in red: any parameter over the threshold counts.
    conn.metrics = .{ .cpu = 0.9, .io = 0.1, .mem = 0.1 };
    conn.busy_ns = 10;
    try testing.expectEqual(ClientConn.Level.red, conn.levelAt(&cfg, yellow, red, 10));
    conn.metrics = .{ .cpu = 0.1, .io = 0.6, .mem = 0.1 };
    try testing.expectEqual(ClientConn.Level.yellow, conn.levelAt(&cfg, yellow, red, 10));

    // `force` wins over the metrics and holds until the next `Busy` carries one.
    conn.metrics.force = .green;
    try testing.expectEqual(ClientConn.Level.green, conn.levelAt(&cfg, yellow, red, 10));
    conn.metrics.force = .red;
    try testing.expectEqual(ClientConn.Level.red, conn.levelAt(&cfg, yellow, red, 10));

    // A later `Busy` without a force returns the estimate by the metrics.
    conn.metrics = .{ .cpu = 0.9, .io = 0.1, .mem = 0.1 };
    conn.busy_ns = 20;
    try testing.expectEqual(ClientConn.Level.red, conn.levelAt(&cfg, yellow, red, 20));
}

test "a stale busy is green" {
    const testing = std.testing;

    const cfg: config.Config = .{ .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } } };
    const yellow: state.Thresholds = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 };
    const red: state.Thresholds = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 };
    const stale_ns: u64 = @intCast(cfg.compensator_metrics_stale.value());

    var conn = ClientConn{ .compensator_id = 1, .live = true };
    conn.metrics = .{ .cpu = 0.9, .io = 0.1, .mem = 0.1 };
    conn.busy_ns = 100;

    // One nanosecond before the stale threshold the estimate still holds.
    try testing.expectEqual(ClientConn.Level.red, conn.levelAt(&cfg, yellow, red, 100 + stale_ns - 1));
    // At the threshold the connection is green again: there is no hysteresis.
    try testing.expectEqual(ClientConn.Level.green, conn.levelAt(&cfg, yellow, red, 100 + stale_ns));
}

test "the client pool keys an address and remembers its dials" {
    const testing = std.testing;

    const count = 2;
    const conns = try testing.allocator.alloc(ClientConn, count);
    const bufs = try testing.allocator.alloc(u8, count * 2 * client_frame_stride);
    const free = try testing.allocator.alloc(u16, count);
    // The dial list is bounded by the front's table, not by the pool size.
    const pending = try testing.allocator.alloc(PendingDial, 4);

    var pool: ClientPool = undefined;
    pool.init(conns, free, pending, bufs);
    defer pool.deinit(testing.allocator);

    // The slots come out of the stack in order and go back the same way.
    const first = pool.acquire().?;
    const second = pool.acquire().?;
    try testing.expect(first != second);
    try testing.expectEqual(@as(?u16, null), pool.acquire());
    pool.release(first);
    try testing.expectEqual(first, pool.acquire().?);
    pool.release(first);
    pool.release(second);

    // A live connection claims its `(name, address)` pair; a closing one still
    // holds it, because the kernel has not released the file yet.
    const conn = pool.at(0).?;
    conn.live = true;
    conn.compensator_id = 3;
    conn.addr_idx = 1;
    try testing.expectEqual(@as(?u16, 0), pool.findKey(3, 1));
    try testing.expectEqual(@as(?u16, null), pool.findKey(3, 2));
    try testing.expectEqual(@as(?u16, null), pool.findKey(4, 1));
    conn.live = false;
    conn.closing = true;
    try testing.expectEqual(@as(?u16, 0), pool.findKey(3, 1));
    conn.closing = false;
    try testing.expectEqual(@as(?u16, null), pool.findKey(3, 1));

    // Dials are remembered in request order and taken by name.
    pool.notePending(5, 1);
    pool.notePending(6, 2);
    pool.notePending(5, 3);
    try testing.expectEqual(@as(usize, 3), pool.pending_len);
    try testing.expectEqual(@as(?u8, 1), pool.takePending(5));
    try testing.expectEqual(@as(?u8, 3), pool.takePending(5));
    try testing.expectEqual(@as(?u8, null), pool.takePending(5));
    try testing.expectEqual(@as(usize, 1), pool.pending_len);
    pool.dropPending(7, 0);
    pool.dropPending(6, 2);
    try testing.expectEqual(@as(usize, 0), pool.pending_len);
}

test "the delivery list finds, removes and bounds its attempts" {
    const testing = std.testing;

    const count = 2;
    const conns = try testing.allocator.alloc(ClientConn, count);
    const bufs = try testing.allocator.alloc(u8, count * 2 * client_frame_stride);
    const free = try testing.allocator.alloc(u16, count);
    const pending = try testing.allocator.alloc(PendingDial, 2);

    var pool: ClientPool = undefined;
    pool.init(conns, free, pending, bufs);
    defer pool.deinit(testing.allocator);

    // An attempt is born pending, and asking twice for the same session keeps
    // the attempt it already has: a repeated `compensate` cannot open a second.
    const first = pool.addDelivery(7).?;
    first.stage = .riding;
    first.conn_idx = 1;
    try testing.expect(first == pool.findDelivery(7).?);
    try testing.expectEqual(@as(?usize, 0), pool.deliveryIndexOf(7));
    try testing.expectEqual(@as(?u16, 1), pool.findDelivery(7).?.conn_idx);

    _ = pool.addDelivery(8).?;
    try testing.expectEqual(@as(usize, 2), pool.delivery_len);

    // Removing the first keeps the list compact and the second attempt where a
    // later lookup expects it.
    pool.removeDelivery(0);
    try testing.expectEqual(@as(usize, 1), pool.delivery_len);
    try testing.expect(pool.findDelivery(7) == null);
    try testing.expectEqual(@as(?usize, 0), pool.deliveryIndexOf(8));

    // The list is bounded: a full one refuses rather than overwriting an
    // attempt that is already on the wire.
    var session: u128 = 100;
    while (pool.delivery_len < ClientPool.max_deliveries) : (session += 1) {
        try testing.expect(pool.addDelivery(session) != null);
    }
    try testing.expectEqual(@as(?*Delivery, null), pool.addDelivery(session));
}
