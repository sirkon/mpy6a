//! Per-ring `taskIdx` registries.
//!
//! Every tracked io_uring operation follows the same three steps, as described
//! in the zigring SDK:
//!
//! 1. take a slot from the ring's `Slots`, obtaining a `task_idx: u64`;
//! 2. push the SQE with `task_idx` as its `user_data`;
//! 3. on the matching CQE, look `cqe.taskIdx()` back up in the slot table and
//!    recover the operation context, then `del` the slot.
//!
//! Reserved control indices (`messages.zig`) must never come out of a slot
//! table. `zigring.Slots` hands out dense indices from a table of at least
//! 4096 entries, which is astronomically far from the reserved top-of-u64
//! range, so the invariant holds by construction; `slotCapacity` is the single
//! place that decides how big a table may ever be.

const std = @import("std");
const zigring = @import("zigring");
const messages = @import("messages.zig");
const wal = @import("wal.zig");

/// Maximum number of slots a single ring may register. `zigring.Slots`
/// requires a power of two of at least 4096, so this is also the smallest
/// legal capacity. Checked against the reserved taskIdx range in the comptime
/// block below.
pub const max_capacity: u64 = 4096;

/// Smallest capacity `zigring.Slots` accepts.
pub const min_capacity: u64 = 4096;

comptime {
    std.debug.assert(min_capacity <= max_capacity);
    std.debug.assert(std.math.isPowerOfTwo(max_capacity));
    // Slots indices stay below `max_capacity`, which must stay below every
    // reserved control index in `messages.zig`.
    std.debug.assert(max_capacity < messages.max_slot_capacity);
    std.debug.assert(max_capacity - 1 < messages.InitTimeoutIdx);
}

/// One consensus record a frame carried: the log it belongs to and the
/// position it placed there. The send completion settles the record's delivery
/// hope, so a dead link is known to the driver without a session lookup.
pub const PlacedRecord = struct {
    host: u8,
    position: u64,
};

/// What a tracked operation was doing. Stored by copy (no destructor ever
/// runs, as `zigring.Slots` requires), so every variant is plain data.
pub const TaskCtx = union(enum) {
    /// A multishot accept armed on the front's listening socket.
    accept: struct {
        /// Where the front thread is in its own lifecycle bookkeeping.
        generation: u32 = 0,
    },
    /// A multishot accept armed on the shared peer listener. The client arm
    /// above stays single-purpose, so the two are never confused.
    peer_accept: struct {
        /// Where the front thread is in its own lifecycle bookkeeping.
        generation: u32 = 0,
    },
    /// The front's exact-length read of a peer greet, into its handshake
    /// entry's buffer.
    greet_read: struct {
        entry: u32,
    },
    /// The front's greet deadline: the one absolute clock over the re-armed
    /// partial reads.
    greet_deadline: struct {
        entry: u32,
    },
    /// A front-side reject reply. The connection is closed after this send's
    /// completion.
    reply_send: struct {
        entry: u32,
    },
    /// The acceptor's seven-byte greeting reply. The link goes `up` on this
    /// send's completion, or closes after it when the verdict rejects.
    greeting_send: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// One frame's send completion: the buffer it used is freed here.
    frame_send: struct {
        host_idx: u8,
        epoch: u32,
        /// Set when the frame carried a consensus record: the position it
        /// placed on `record.host`'s log, so the completion reaches the driver
        /// as a completed or a lost delivery task.
        record: ?PlacedRecord = null,
    },
    /// One frame's receive completion: a header fragment or a body fragment.
    frame_recv: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// A dedicated close of a link's descriptor, attributable by epoch.
    peer_close: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// The switch predicate's own work: the verdict the parked candidate is
    /// answered with (§3.4). It is sent on the candidate's socket, never the
    /// link's, so its completion must not run the frame-send path.
    pulse: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// The switch predicate's one-shot deadline: a link whose pulse the peer
    /// has not acknowledged by now is dead (§3.4).
    predicate_timeout: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// A liveness tick: a repeating timer armed on every established link by
    /// both sides (§4.8). The completion carries no verdict; the link's ack
    /// flag decides whether the peer is still there.
    keepalive_tick: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// The dialer's non-blocking connect to a peer host (§3.1).
    connect: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// The dialer's connect bound: the one absolute clock around the connect.
    connect_deadline: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// The dialer's five-byte greet, sent only after the connect completed.
    greet_send: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// The dialer's exact-length read of the acceptor's seven-byte verdict.
    verdict_read: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// The dialer's verdict-read deadline: one absolute clock over the
    /// re-armed partial reads (§3.5).
    reply_deadline: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// The dialer's retry backoff timer (§3.6).
    retry_timer: struct {
        host_idx: u8,
        epoch: u32,
    },
    /// A multishot receive armed on one accepted client socket.
    recv: struct {
        fd: std.posix.fd_t,
    },
    /// A fire-and-forget close; kept so the completion can be matched to the
    /// descriptor it retired and logged once.
    close: struct {
        fd: std.posix.fd_t,
    },
    /// A standalone timeout.
    timeout: struct {
        generation: u32 = 0,
    },
    /// A one-shot accept used during shutdown backpressure.
    accept_once: struct {
        generation: u32 = 0,
    },
    logging: struct {
        buf: []u8,
    },
    /// A read of one WAL file: the process that steps it, the offset the read
    /// was armed at and the buffer it lands in (§F).
    file_read: struct {
        file_process: *wal.FileReadProcess,
        offset: u64,
        buf: []u8,
    },
    /// The front's dial to one compensator address: the non-blocking connect
    /// (`CompensationRequest`, §9 of the client protocol).
    comp_connect: struct {
        entry: u32,
    },
    /// The front's reverse greeting frame, sent only after the connect
    /// completed.
    comp_greet_send: struct {
        entry: u32,
    },
    /// The front's read of the reply's two-byte length prefix.
    comp_greet_read: struct {
        entry: u32,
    },
    /// The front's read of the reply body the prefix announced.
    comp_reply_read: struct {
        entry: u32,
    },
    /// The front's one absolute deadline over the whole dial and its greeting.
    comp_deadline: struct {
        entry: u32,
    },
    /// The front's read of one client greeting frame: the prefix first, then
    /// exactly the body the prefix announced.
    client_greet_read: struct {
        entry: u32,
    },
    /// The front's handshake reply, success or refusal. The socket is handed
    /// over or closed on this send's completion.
    client_ack_send: struct {
        entry: u32,
    },
    /// The front's deadline over one client greeting.
    client_deadline: struct {
        entry: u32,
    },
    /// One client connection's frame read: a receive on a fixed-file slot.
    client_recv: struct {
        conn: u16,
    },
    /// One client connection's frame send: an answer, a ping or a diagnostic
    /// frame.
    client_send: struct {
        conn: u16,
    },
    /// One client connection's close-direct: the completion frees the slot and
    /// the controller's own descriptor.
    client_close: struct {
        conn: u16,
    },
    /// A WAL flush: the writer whose queue its completion advances (§D2).
    wal_flush: struct {
        writer: *wal.WalWriteFile,
    },

    /// A neutral placeholder that never reaches the ring; used by tests and by
    /// completion views, and not part of the WAL slot lifecycle.
    idle: void,
};

/// One `Slots` table per ring. Thin wrapper so call sites never deal with the
/// `zigring.Slots` initialization rules directly.
pub const RingSlots = struct {
    const Self = @This();

    slots: zigring.Slots(TaskCtx),
    capacity: u64 = 0,
    used: u64 = 0,

    /// Allocates a table of `capacity` slots. `capacity` must be a power of two
    /// in `[min_capacity, max_capacity]`.
    pub fn init(self: *Self, allocator: std.mem.Allocator, capacity: u64) !void {
        if (capacity < min_capacity or capacity > max_capacity or
            !std.math.isPowerOfTwo(capacity))
        {
            return error.InvalidSlotsCapacity;
        }
        try zigring.Slots(TaskCtx).init(&self.slots, allocator, capacity, 0);
        self.capacity = capacity;
        self.used = 0;
        return;
    }

    pub fn deinit(self: *Self) void {
        self.slots.deinit();
    }

    /// Registers a context and returns the `taskIdx` to arm the SQE with.
    pub fn add(self: *Self, ctx: TaskCtx) !u64 {
        const task_idx = try self.slots.add(ctx);
        self.used += 1;
        return task_idx;
    }

    /// Whether the table has at least one free slot.
    pub fn hasFree(self: *const Self) bool {
        return self.used < self.capacity;
    }

    /// The context recorded for `task_idx`, or null when it is not a tracked
    /// operation (a reserved control index, or an already-retired slot).
    pub fn get(self: *Self, task_idx: u64) ?TaskCtx {
        return self.slots.get(task_idx);
    }

    /// Retires the slot. Safe to call on an already-free index; that is the
    /// behaviour of `zigring.Slots.del` and the reason CQE handlers stay
    /// idempotent.
    pub fn del(self: *Self, task_idx: u64) void {
        if (self.slots.get(task_idx) != null) self.used -= 1;
        self.slots.del(task_idx);
    }
};

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

comptime {
    if (@import("builtin").is_test) {
        @import("slots_test.zig").run(@This());
    }
}
