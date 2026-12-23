//! Front thread: accepts client connections and hands them to the indexes.
//!
//! A front owns one io_uring ring; it never reads or writes a connection's
//! data. Its phase A is handled by `resources.Controller.runThread`; this file
//! implements the reaction to `START_WORK`, the input loop and the shutdown
//! choreography from docs/startup-en-reworked.md.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const zigring = @import("zigring");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");
const messages = @import("messages.zig");
const logging = @import("logging.zig");
const cluster_transport = @import("cluster_transport.zig");
const cross_task = @import("cross_task.zig");
const config = @import("config.zig");
const client_protocol = @import("client_protocol.zig");
const state = @import("state.zig");

/// State a front keeps across its service loop.
pub const Ctx = struct {
    ctrl: *resources.Controller,
    role: resources.Role,
    ring: *resources.RingStuff,
    log: *logging.Logger,

    listening: bool = false,
    /// The client listener's number, borrowed from the process thread that
    /// owns the handle; the front never closes it.
    listen_fd: posix.fd_t = -1,
    accept_task_idx: ?u64 = null,
    cancel_task_idx: ?u64 = null,

    /// The shared peer listener and this front's own arm on it. The client arm
    /// above stays single-purpose, so each pair is matched only by its own
    /// task index. The number is borrowed from the process thread's handle.
    peer_fd: posix.fd_t = -1,
    peer_listening: bool = false,
    peer_accept_task_idx: ?u64 = null,
    peer_cancel_task_idx: ?u64 = null,
    /// The per-front peer-handshake table, one entry per
    /// `cluster.handshake_slots`, empty for a dark transport. Entries stay
    /// reserved until their completions land on soft; on hard the controller
    /// keeps the backing storage until `deinit` for late cancels.
    handshakes: []PeerHandshake = &.{},
    /// The client-hand-off table, one entry per `cfg.pendingHandoffs()`. An
    /// entry holds an accepted descriptor until an index adopts it.
    handoffs: []ClientHandoff = &.{},
    /// The dial table, one entry per `cfg.compensator_dials`. An entry owns the
    /// socket from `CompensationRequest` until the link or the failure slot is
    /// posted.
    dials: []CompDial = &.{},
    round_robin: u16 = 0,
    /// True once a shutdown demand was accepted. Under a soft demand
    /// (`hard == false`) existing handshakes, handoffs and dials keep running
    /// to their normal completions; under a hard demand they are force-closed
    /// and the report no longer waits for their cancel CQEs.
    draining: bool = false,
    /// True when the drain is in the hard phase. A hard demand promotes an
    /// already-soft front in place; the drain itself is one-way.
    hard: bool = false,

    fn front(self: *const Ctx) @TypeOf(self.role.front) {
        return self.role.front;
    }
};

/// One slot of a front's peer-handshake table (§3.2).
///
/// The entry owns the six greet bytes and the eight reply bytes, so no kernel
/// read or write ever targets a loop frame. It does not return to the table
/// until every completion it armed has been consumed: the completion's
/// `user_data` names the entry, so a reuse before that would misattribute a
/// late completion to the next connection.
pub const PeerHandshake = struct {
    const Self = @This();

    /// `free` is the only state a table slot rests in between connections;
    /// `done` is a connection on its way out, held until its completions land.
    pub const State = enum { free, reading, replying, posting, done };

    state: State = .free,
    fd: res_handle.SocketHandle = .{},
    filled: usize = 0,
    host_idx: u8 = 0,
    index_idx: u16 = 0,
    ring_ops_exponent: u8 = 0,
    greet: [cluster_transport.GREET_LEN]u8 = @splat(0),
    reply: [cluster_transport.REPLY_LEN]u8 = @splat(0),
    source_ok: bool = false,

    read_idx: ?u64 = null,
    read_cancel_requested: bool = false,
    read_cancel_sent: bool = false,
    deadline_idx: ?u64 = null,
    deadline_cancel_requested: bool = false,
    deadline_cancel_sent: bool = false,
    reply_idx: ?u64 = null,
    reply_cancel_requested: bool = false,
    reply_cancel_sent: bool = false,

    /// The one hand-over post the front keeps while its `MSG_RING` is refused;
    /// the cross-task slot travels with it and is released only on abandonment.
    post_slot: ?u32 = null,

    /// The kernel reads the deadline spec asynchronously, so it lives here
    /// rather than on the arming pass's stack.
    deadline_spec: linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },

    /// Whether a completion this entry armed is still outstanding.
    fn busy(self: *const Self) bool {
        return self.read_idx != null or self.deadline_idx != null or self.reply_idx != null;
    }

    /// Whether the slot may go back to the table.
    pub fn settled(self: *const Self) bool {
        return self.state == .free or
            (self.state == .done and !self.fd.isHeld() and !self.busy() and self.post_slot == null);
    }
};

/// One slot of the front's client-hand-off table (§4).
///
/// A connection walks `greeting` → `replying` → `posting`, and `done` is a
/// connection on its way out whose completions are still outstanding. Only a
/// `free` entry takes a new connection, so the table is also the front's accept
/// budget.
pub const ClientHandoff = struct {
    const Self = @This();

    pub const State = enum { free, greeting, replying, posting, done };

    state: State = .free,
    fd: res_handle.SocketHandle = .{},
    /// The greeting buffer, borrowed from the controller for the life of the
    /// front. It holds the client's frame first and the front's reply after,
    /// so no kernel operation ever targets a frame of the arming pass.
    buf: []u8 = &.{},
    /// How many bytes of the client's frame have landed.
    filled: usize = 0,
    /// The bytes of the reply that is waiting for its completion.
    reply_len: usize = 0,
    index_idx: u16 = 0,
    /// The declared name and the timeouts the greeting settled.
    compensator_id: u16 = 0,
    ping_timeout_s: u16 = 0,
    pulse_refresh_ms: u16 = 0,
    /// Whether the reply that is due is a refusal: the socket is closed after it
    /// instead of being handed over.
    refused: bool = false,
    post_slot: ?u32 = null,

    read_idx: ?u64 = null,
    read_cancel_requested: bool = false,
    read_cancel_sent: bool = false,
    reply_idx: ?u64 = null,
    reply_cancel_requested: bool = false,
    reply_cancel_sent: bool = false,
    deadline_idx: ?u64 = null,
    deadline_cancel_requested: bool = false,
    deadline_cancel_sent: bool = false,

    /// The kernel reads the deadline spec asynchronously, so it lives here.
    deadline_spec: linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },

    /// Whether a completion this entry armed is still outstanding.
    fn busy(self: *const Self) bool {
        return self.read_idx != null or self.reply_idx != null or self.deadline_idx != null;
    }

    /// Whether the slot may go back to the table.
    fn settled(self: *const Self) bool {
        return self.state == .free or
            (self.state == .done and !self.fd.isHeld() and !self.busy() and self.post_slot == null);
    }
};

/// One slot of the front's compensator-dial table (§9.2 of the client
/// protocol).
///
/// The front dials the one address an index asked for, performs the reverse
/// greeting itself and then either hands the socket over in a
/// `CompensationLink` slot or reports `CompensationLinkFailed`. A `free` entry
/// takes a new request; a `done` one stays reserved until every completion it
/// armed has landed, because their `user_data` still names the entry.
pub const CompDial = struct {
    const Self = @This();

    /// `free` is the only resting state. `connecting`, `greeting`,
    /// `reading_prefix` and `reading_body` are the four steps of one dial;
    /// `posting` owns the slot that reports the outcome; `done` is a dial on its
    /// way out.
    pub const State = enum { free, connecting, greeting, reading_prefix, reading_body, posting, done };

    state: State = .free,
    fd: res_handle.SocketHandle = .{},
    /// The kernel reads the address asynchronously, so it lives here rather
    /// than on the arming pass's frame.
    addr: posix.sockaddr.in = .{ .family = posix.AF.INET, .port = 0, .addr = 0 },
    compensator_id: u16 = 0,
    index_idx: u16 = 0,
    addr_idx: u8 = 0,
    /// The requested name, borrowed from the registry, which outlives this
    /// front. The reply must answer with the same bytes.
    name: []const u8 = &.{},
    /// The requested address, borrowed from the registry too; it names the dial
    /// in the log.
    host: []const u8 = &.{},
    port: u16 = 0,
    /// The winning timeouts of the greeting, held until the link slot is built.
    ping_timeout_s: u16 = 0,
    pulse_refresh_ms: u16 = 0,
    /// Whether the slot that is due is the failure one.
    failed: bool = false,

    /// The reverse greeting frame and the reply, both owned by the entry, so no
    /// kernel operation ever targets a frame of the arming pass.
    greet: [client_protocol.FRAME_CAP]u8 = undefined,
    greet_len: usize = 0,
    reply: [client_protocol.FRAME_CAP]u8 = undefined,
    /// How many bytes of the reply have landed: the prefix first, then the body.
    reply_len: usize = 0,
    /// The body length the prefix announced, prefix excluded.
    body_len: u16 = 0,

    /// The one data operation in flight: the connect, the greet send, or one of
    /// the two reads. `state` says which.
    op_idx: ?u64 = null,
    op_cancel_requested: bool = false,
    op_cancel_sent: bool = false,
    /// The one absolute deadline over the whole dial and its greeting.
    deadline_idx: ?u64 = null,
    deadline_cancel_requested: bool = false,
    deadline_cancel_sent: bool = false,
    /// The one post kept while its `MSG_RING` is refused; the cross-task slot
    /// travels with it and is released only on abandonment.
    post_slot: ?u32 = null,

    deadline_spec: linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },

    /// Whether a completion this entry armed is still outstanding.
    fn busy(self: *const Self) bool {
        return self.op_idx != null or self.deadline_idx != null;
    }

    /// Whether the slot may go back to the table.
    fn settled(self: *const Self) bool {
        return self.state == .free or
            (self.state == .done and !self.fd.isHeld() and !self.busy() and self.post_slot == null);
    }
};

/// Allocates one front table in the controller's long-lived backing storage.
/// A hard shutdown reports before every canceled completion has landed, so a
/// table whose inline buffers may still be kernel targets must outlive the
/// front thread and is released only by `Controller.deinit()`.
pub fn allocFrontTable(
    comptime T: type,
    ctrl: *resources.Controller,
    count: usize,
    storage: *[]u64,
) ![]T {
    comptime {
        if (@alignOf(T) > @alignOf(u64)) @compileError("front table alignment exceeds u64");
    }
    if (count == 0) {
        storage.* = &.{};
        return &.{};
    }
    const bytes = count * @sizeOf(T);
    const words = @divTrunc(bytes + @sizeOf(u64) - 1, @sizeOf(u64));
    const raw = try ctrl.allocator.alloc(u64, words);
    storage.* = raw;
    const ptr: [*]T = @ptrCast(@alignCast(raw.ptr));
    return ptr[0..count];
}

/// Runs the front thread to completion. `role` is the role the thread derived
/// from its `ring_idx` before reporting `INITIALIZED`.
pub fn run(ctrl: *resources.Controller, role: resources.Role, logger: *resources.LoggerStuff) void {
    const front = role.front;
    var ctx = Ctx{
        .ctrl = ctrl,
        .role = role,
        .ring = &ctrl.rings[front.ring_idx],
        .log = &logger.logger,
    };

    // The greeting buffers outlive the table: the kernel may still be reading
    // one when the thread's frames go, so the controller owns them.
    ctrl.initHandshakeBufs() catch |err| {
        ctx.log.err("could not allocate the client greeting buffers", .{ .err = @errorName(err) });
        std.process.exit(1);
    };

    // The hand-off table is the front's accept budget: `pending_handoffs`
    // entries, allocated once in controller-owned storage so a late CQE after
    // a hard report can never touch freed table memory.
    const handoffs = allocFrontTable(
        ClientHandoff,
        ctrl,
        ctrl.cfg.pendingHandoffs(),
        &ctrl.front_handoff_storage,
    ) catch |err| {
        ctx.log.err("could not allocate the client handoff table", .{ .err = @errorName(err) });
        std.process.exit(1);
    };
    for (handoffs) |*entry| entry.* = .{};
    ctx.handoffs = handoffs;

    // The dial table is the front's compensation budget: one entry per
    // `compensator_dials`, also held by the controller until `deinit`.
    const dial_count = @max(ctx.ctrl.cfg.compensator_dials, 1);
    const dials = allocFrontTable(
        CompDial,
        ctrl,
        dial_count,
        &ctrl.front_dial_storage,
    ) catch |err| {
        ctx.log.err("could not allocate the compensator dial table", .{ .err = @errorName(err) });
        std.process.exit(1);
    };
    for (dials) |*entry| entry.* = .{};
    ctx.dials = dials;

    ctx.log.info("front started", .{ .ring_idx = front.ring_idx });

    // The handshake table exists exactly when the peer listener does. Its
    // buffers and specs live in controller-owned storage held until `deinit`,
    // so a hard report may return with cancellations still in flight.
    if (ctrl.cfg.cluster) |cluster| {
        const handshakes = allocFrontTable(
            PeerHandshake,
            ctrl,
            cluster.handshake_slots,
            &ctrl.front_handshake_storage,
        ) catch |err| {
            ctx.log.err("could not allocate the peer handshake table", .{ .err = @errorName(err) });
            std.process.exit(1);
        };
        for (handshakes) |*entry| entry.* = .{};
        ctx.handshakes = handshakes;
    }

    while (true) {
        while (ctx.ring.ring.popCQE()) |cqe| handleCqe(&ctx, cqe);
        // A refused cancel or a refused hand-over post never parks: its SQ has
        // room again once the poller drains it, and nothing else may wake us.
        requestHandshakeCancels(&ctx);
        requestHandoffCancels(&ctx);
        requestDialCancels(&ctx);
        // The front reports on its own account: the children report to the
        // process directly. Soft drains wait for the tables' own completions;
        // hard drains stop waiting once cancels are pushed and fds are closed.
        if (readyToReport(&ctx)) {
            reportDone(&ctx);
            return;
        }
        // Started posts keep running through a soft drain; a hard drain has
        // already abandoned them.
        if (!ctx.hard) {
            retryPosts(&ctx);
            retryHandoffs(&ctx);
            retryDialPosts(&ctx);
        }
        if (hasPendingPost(&ctx) or hasPendingHandoff(&ctx) or hasUnsentCancel(&ctx) or
            hasUnsentHandoffCancel(&ctx) or hasPendingDialPost(&ctx) or hasUnsentDialCancel(&ctx))
        {
            std.atomic.spinLoopHint();
            continue;
        }
        ctx.ring.ring.park();
    }
}

/// Handles one completion of this front's ring.
pub fn handleCqe(ctx: *Ctx, cqe: zigring.CQE) void {
    const task_idx = cqe.taskIdx();

    if (task_idx == messages.StartWorkIdx) {
        ctx.listen_fd = @intCast(cqe.res);
        // The design assumes single delivery; this guard is the defensive
        // idempotency check for a duplicate broadcast.
        if (!ctx.listening) {
            installAccepts(ctx, ctx.listen_fd) catch |err| {
                ctx.log.err("could not arm multishot accept", .{ .err = @errorName(err) });
                std.process.exit(1);
            };
        }
        // The peer listener arrives in its own slot before this broadcast, and
        // the ring order guarantees it is stored by now. A dark transport
        // (`hosts == 1`) never gets a slot, so no peer arm is taken.
        if (ctx.peer_fd >= 0 and !ctx.peer_listening) {
            installPeerAccept(ctx, ctx.peer_fd) catch |err| {
                ctx.log.err("could not arm the peer multishot accept", .{ .err = @errorName(err) });
                std.process.exit(1);
            };
        }
        return;
    }

    if (task_idx == messages.ShutdownDemandIdx) {
        // `res` names the phase: soft cancels accepts and lets started work
        // finish; hard also force-closes the tables.
        beginShutdown(ctx, cqe.res);
        return;
    }

    if (task_idx == messages.CrossTaskMessageIdx) {
        // A payload that does not fit the two words a CQE carries travels in a
        // `CrossTaskSlots` slot; the receiver releases it after copying.
        const slot_idx: u32 = @intCast(cqe.res);
        const task = ctx.ctrl.cross_slots.at(slot_idx).*;
        ctx.ctrl.cross_slots.release(slot_idx);
        switch (task) {
            .PeerServerSocket => |peer| ctx.peer_fd = peer.fd,
            .CompensationRequest => |request| startDial(ctx, request),
            else => ctx.log.warn("front dropped an unexpected cross-task payload", .{
                .ring_idx = ctx.front().ring_idx,
                .slot = slot_idx,
            }),
        }
        return;
    }

    if (ctx.cancel_task_idx) |cancel_idx| {
        if (task_idx == cancel_idx) {
            // The cancel reports whether it found the target; the accept's own
            // cancelled completion follows on the accept's task index.
            ctx.ring.slots.del(cancel_idx);
            ctx.cancel_task_idx = null;
            return;
        }
    }

    if (ctx.peer_cancel_task_idx) |cancel_idx| {
        if (task_idx == cancel_idx) {
            ctx.ring.slots.del(cancel_idx);
            ctx.peer_cancel_task_idx = null;
            return;
        }
    }

    if (ctx.listening and task_idx == ctx.accept_task_idx.?) {
        if (cqe.res < 0) {
            // A cancellation during shutdown is expected and silent; any other
            // failure is worth a line in the log.
            if (!ctx.draining) {
                ctx.log.warn("accept failed", .{ .ring_idx = ctx.front().ring_idx, .err = @tagName(cqe.errno()) });
            }
            return;
        }
        var accepted = ctx.ctrl.adoptSocket(@intCast(cqe.res));
        if (ctx.draining) {
            // Accepts were cancelled at shutdown; anything already accepted is
            // dropped rather than handed to an index that may be draining.
            ctx.ctrl.closeSocket(&accepted);
            return;
        }
        routeAccepted(ctx, &accepted);
        if (!cqe.hasMore()) {
            // The multishot ended: either it was cancelled for shutdown or it
            // failed. Only re-arm while the front is not draining.
            ctx.listening = false;
            if (!ctx.draining) {
                installAccepts(ctx, ctx.listen_fd) catch |err| {
                    ctx.log.err("could not re-arm multishot accept", .{ .err = @errorName(err) });
                    std.process.exit(1);
                };
            }
        }
        return;
    }

    // The peer arm is matched by its own task index alone: the cancelled
    // completion of a shutdown arrives after `peer_listening` was cleared, and
    // any socket it still carries must be closed, not ignored.
    if (ctx.peer_accept_task_idx) |peer_idx| {
        if (task_idx == peer_idx) {
            handlePeerAccept(ctx, cqe);
            return;
        }
    }

    // The peer intake's tracked work: the greet read, its deadline, a reject
    // reply, the closes and the cancels this file arms.
    if (ctx.ring.slots.get(task_idx)) |task| {
        switch (task) {
            .greet_read => |read| handleGreetRead(ctx, task_idx, read.entry, cqe),
            .greet_deadline => |deadline| handleGreetDeadline(ctx, task_idx, deadline.entry),
            .reply_send => |reply| handleReplySend(ctx, task_idx, reply.entry, cqe),
            .comp_connect => |dial| handleDialOp(ctx, task_idx, dial.entry, cqe),
            .comp_greet_send => |dial| handleDialOp(ctx, task_idx, dial.entry, cqe),
            .comp_greet_read => |dial| handleDialOp(ctx, task_idx, dial.entry, cqe),
            .comp_reply_read => |dial| handleDialOp(ctx, task_idx, dial.entry, cqe),
            .comp_deadline => |deadline| handleDialDeadline(ctx, task_idx, deadline.entry),
            .client_greet_read => |read| onClientGreetRead(ctx, task_idx, read.entry, cqe),
            .client_ack_send => |send| onClientAckSent(ctx, task_idx, send.entry, cqe),
            .client_deadline => |deadline| handleClientDeadline(ctx, task_idx, deadline.entry),
            .close, .timeout => ctx.ring.slots.del(task_idx),
            else => |stale| ctx.log.warn("front dropped a tracked completion it does not own", .{
                .ring_idx = ctx.front().ring_idx,
                .task = @tagName(stale),
            }),
        }
    }
    return;
}

fn installAccepts(ctx: *Ctx, listen_fd: posix.fd_t) !void {
    if (ctx.accept_task_idx) |old| ctx.ring.slots.del(old);
    const task_idx = try ctx.ring.slots.add(.{ .accept = .{} });
    ctx.accept_task_idx = task_idx;
    try ctx.ring.ring.pushAcceptMultishot(listen_fd, task_idx, .{});
    ctx.listening = true;
    ctx.log.info("accept armed", .{ .ring_idx = ctx.front().ring_idx, .fd = listen_fd });
}

fn installPeerAccept(ctx: *Ctx, peer_fd: posix.fd_t) !void {
    if (ctx.peer_accept_task_idx) |old| ctx.ring.slots.del(old);
    const task_idx = try ctx.ring.slots.add(.{ .peer_accept = .{} });
    ctx.peer_accept_task_idx = task_idx;
    try ctx.ring.ring.pushAcceptMultishot(peer_fd, task_idx, .{});
    ctx.peer_listening = true;
    ctx.log.info("peer accept armed", .{ .ring_idx = ctx.front().ring_idx, .fd = peer_fd });
}

/// Steps one completion of the peer accept arm. A peer socket the front cannot
/// hand over is closed: the front never keeps one past its own accept.
fn handlePeerAccept(ctx: *Ctx, cqe: zigring.CQE) void {
    if (cqe.res < 0) {
        // A cancellation during shutdown is expected and silent; any other
        // failure is worth a line in the log.
        if (!ctx.draining) {
            ctx.log.warn("peer accept failed", .{
                .ring_idx = ctx.front().ring_idx,
                .err = @tagName(cqe.errno()),
            });
        }
    } else {
        var accepted = ctx.ctrl.adoptSocket(@intCast(cqe.res));
        if (ctx.draining) {
            // Accepts were cancelled at shutdown; anything already accepted is
            // dropped rather than handed to an index that may be draining.
            ctx.ctrl.closeSocket(&accepted);
        } else {
            openHandshake(ctx, &accepted) catch |err| switch (err) {
                // No entry was claimed, so the descriptor is still ours.
                error.NoHandshakeEntry => {
                    ctx.log.warn("peer connection refused: no handshake entry", .{
                        .ring_idx = ctx.front().ring_idx,
                        .fd = ctx.ctrl.borrowSocket(&accepted),
                    });
                    ctx.ctrl.closeSocket(&accepted);
                },
                // The handshake claimed the descriptor and its own cleanup has
                // already closed it.
                else => ctx.log.warn("peer handshake could not be armed", .{
                    .ring_idx = ctx.front().ring_idx,
                    .err = @errorName(err),
                }),
            };
        }
    }

    if (!cqe.hasMore()) {
        // The multishot ended: either it was cancelled for shutdown or it
        // failed. The slot is retired with it and re-armed only while the front
        // is not draining; `installPeerAccept` releases the old slot, so the
        // field is not cleared first (the client arm's shape).
        ctx.peer_listening = false;
        if (!ctx.draining) {
            installPeerAccept(ctx, ctx.peer_fd) catch |err| {
                ctx.log.err("could not re-arm the peer multishot accept", .{ .err = @errorName(err) });
                std.process.exit(1);
            };
        }
    }
}

/// The verdicts a greet can earn before any address check. The order is fixed
/// (§3.2): a foreign version makes the rest of the layout unknown, a foreign
/// ring geometry is incompatible with the local logs, a bad host names no peer,
/// and only then can an index number be judged.
const GreetRoute = union(enum) {
    reject: cluster_transport.Verdict,
    route: struct {
        host_idx: u8,
        index_idx: u16,
        ring_ops_exponent: u8,
    },
};

pub fn classifyGreet(
    greet: cluster_transport.Greet,
    hosts: u32,
    own_host: u16,
    indexes: u16,
    ring_ops_exponent: u8,
) GreetRoute {
    if (greet.version != cluster_transport.VERSION) {
        return .{ .reject = .version_mismatch };
    }
    if (greet.ring_ops_exponent != ring_ops_exponent) {
        return .{ .reject = .ring_ops_mismatch };
    }
    if (@as(u32, greet.host_idx) >= hosts or @as(u16, greet.host_idx) == own_host) {
        return .{ .reject = .invalid_host };
    }
    if (greet.index_idx >= indexes) {
        return .{ .reject = .unknown_index };
    }
    return .{ .route = .{
        .host_idx = greet.host_idx,
        .index_idx = greet.index_idx,
        .ring_ops_exponent = greet.ring_ops_exponent,
    } };
}

/// Claims the first free handshake entry and arms the greet read plus its one
/// deadline. A failure leaves no descriptor open and no completion unowned.
fn openHandshake(ctx: *Ctx, accepted: *res_handle.SocketHandle) !void {
    const cluster = ctx.ctrl.cfg.cluster orelse return error.NoHandshakeEntry;
    const entry_idx = findFreeHandshake(ctx) orelse return error.NoHandshakeEntry;
    const index: u32 = @intCast(entry_idx);

    const entry = &ctx.handshakes[entry_idx];
    entry.* = .{ .state = .reading };
    ctx.ctrl.moveSocket(&entry.fd, accepted);
    const fd = ctx.ctrl.borrowSocket(&entry.fd);
    setDeadlineSpec(&entry.deadline_spec, cluster.handshake_timeout.value());

    const read_idx = ctx.ring.slots.add(.{ .greet_read = .{ .entry = index } }) catch |err| {
        closeEntry(ctx, index);
        return err;
    };
    entry.read_idx = read_idx;
    ctx.ring.ring.pushRecv(fd, read_idx, entry.greet[0..cluster_transport.GREET_LEN], .{}) catch |err| {
        ctx.ring.slots.del(read_idx);
        entry.read_idx = null;
        closeEntry(ctx, index);
        return err;
    };

    const deadline_idx = ctx.ring.slots.add(.{ .greet_deadline = .{ .entry = index } }) catch |err| {
        closeEntry(ctx, index);
        return err;
    };
    entry.deadline_idx = deadline_idx;
    ctx.ring.ring.pushTicker(deadline_idx, &entry.deadline_spec, 1, .{}) catch |err| {
        ctx.ring.slots.del(deadline_idx);
        entry.deadline_idx = null;
        closeEntry(ctx, index);
        return err;
    };

    ctx.log.info("peer handshake started", .{ .ring_idx = ctx.front().ring_idx, .fd = fd });
}

fn setDeadlineSpec(spec: *linux.kernel_timespec, ns: i64) void {
    const total = @max(ns, 0);
    spec.* = .{
        .sec = @intCast(@divTrunc(total, std.time.ns_per_s)),
        .nsec = @intCast(@mod(total, std.time.ns_per_s)),
    };
}

fn findFreeHandshake(ctx: *const Ctx) ?usize {
    for (ctx.handshakes, 0..) |entry, idx| {
        if (entry.state == .free) return idx;
    }
    return null;
}

fn handshakeEntry(ctx: *Ctx, entry_idx: u32) ?*PeerHandshake {
    if (@as(usize, entry_idx) >= ctx.handshakes.len) return null;
    return &ctx.handshakes[entry_idx];
}

/// One completion of the greet read. Partial reads re-arm for the remainder
/// under the same deadline; EOF, an error or the deadline ends the connection.
fn handleGreetRead(ctx: *Ctx, task_idx: u64, entry_idx: u32, cqe: zigring.CQE) void {
    ctx.ring.slots.del(task_idx);
    const entry = handshakeEntry(ctx, entry_idx) orelse return;
    if (entry.read_idx != task_idx) return;
    entry.read_idx = null;
    entry.read_cancel_requested = false;
    entry.read_cancel_sent = false;

    if (entry.state != .reading) {
        // The deadline or shutdown closed the connection first.
        maybeRelease(ctx, entry_idx);
        return;
    }

    if (cqe.res < 0) {
        ctx.log.warn("peer greet read failed", .{
            .ring_idx = ctx.front().ring_idx,
            .fd = ctx.ctrl.borrowSocket(&entry.fd),
            .err = @tagName(cqe.errno()),
        });
        closeEntry(ctx, entry_idx);
        return;
    }
    if (cqe.res == 0) {
        ctx.log.warn("peer closed before the greet landed", .{
            .ring_idx = ctx.front().ring_idx,
            .fd = ctx.ctrl.borrowSocket(&entry.fd),
        });
        closeEntry(ctx, entry_idx);
        return;
    }

    entry.filled += @intCast(cqe.res);
    if (entry.filled >= cluster_transport.GREET_LEN) {
        onGreetComplete(ctx, entry_idx);
        return;
    }
    rearmGreetRead(ctx, entry_idx);
}

fn rearmGreetRead(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handshakes[entry_idx];
    const read_idx = ctx.ring.slots.add(.{ .greet_read = .{ .entry = entry_idx } }) catch |err| {
        ctx.log.warn("could not re-arm the greet read", .{
            .ring_idx = ctx.front().ring_idx,
            .err = @errorName(err),
        });
        closeEntry(ctx, entry_idx);
        return;
    };
    entry.read_idx = read_idx;
    ctx.ring.ring.pushRecv(ctx.ctrl.borrowSocket(&entry.fd), read_idx, entry.greet[entry.filled..], .{}) catch |err| {
        ctx.ring.slots.del(read_idx);
        entry.read_idx = null;
        ctx.log.warn("could not re-arm the greet read", .{
            .ring_idx = ctx.front().ring_idx,
            .err = @errorName(err),
        });
        closeEntry(ctx, entry_idx);
    };
}

/// The greet's clock. It is one absolute deadline across every re-armed
/// partial read: a guard restarted with each short completion would let a peer
/// drip-feeding a byte at a time hold the entry open indefinitely.
fn handleGreetDeadline(ctx: *Ctx, task_idx: u64, entry_idx: u32) void {
    ctx.ring.slots.del(task_idx);
    const entry = handshakeEntry(ctx, entry_idx) orelse return;
    if (entry.deadline_idx != task_idx) return;
    entry.deadline_idx = null;
    entry.deadline_cancel_requested = false;
    entry.deadline_cancel_sent = false;

    if (entry.state != .reading) {
        // The greet landed first and the cancel raced its own completion.
        maybeRelease(ctx, entry_idx);
        return;
    }

    ctx.log.warn("peer greet deadline", .{
        .ring_idx = ctx.front().ring_idx,
        .fd = ctx.ctrl.borrowSocket(&entry.fd),
    });
    closeEntry(ctx, entry_idx);
}

/// The ordered §3.2 checks on a complete greet.
pub fn onGreetComplete(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handshakes[entry_idx];
    const cfg = ctx.ctrl.cfg;
    const greet = cluster_transport.decodeGreet(&entry.greet);

    switch (classifyGreet(greet, cfg.wal.hosts(), cfg.host_index, cfg.indexes, cfg.ring_ops_exponent)) {
        .reject => |verdict| {
            entry.state = .replying;
            cancelDeadline(ctx, entry);
            beginReject(ctx, entry_idx, verdict);
        },
        .route => |route| {
            // A peer with another registry derives different
            // `compensator_id`s and `addr_idx`s, so a session created by one
            // side could not be compensated by the other.
            if (!std.mem.eql(u8, &greet.compensators_digest, &ctx.ctrl.compensators_digest)) {
                entry.state = .replying;
                cancelDeadline(ctx, entry);
                beginReject(ctx, entry_idx, .compensators_mismatch);
                return;
            }
            // The peer accept gate is read before the entry posts. It is
            // independent of the client gate so inbound peer handshakes,
            // replication and consensus stay available during a restart while
            // the index refuses clients.
            if (!ctx.ctrl.acceptsPeer(route.index_idx)) {
                entry.state = .replying;
                cancelDeadline(ctx, entry);
                beginReject(ctx, entry_idx, .not_accepting);
                return;
            }
            entry.host_idx = route.host_idx;
            entry.index_idx = route.index_idx;
            entry.ring_ops_exponent = route.ring_ops_exponent;
            entry.source_ok = peerSourceOk(ctx, ctx.ctrl.borrowSocket(&entry.fd), route.host_idx);
            entry.state = .posting;
            cancelDeadline(ctx, entry);
            tryPost(ctx, entry_idx);
        },
    }
}

/// Writes the eight-byte reject from the entry's own buffer and closes after
/// that send's completion. The front names no target index: `0xFFFF` is the
/// sentinel.
fn beginReject(ctx: *Ctx, entry_idx: u32, verdict: cluster_transport.Verdict) void {
    const entry = &ctx.handshakes[entry_idx];
    const sentinel: u16 = 0xFFFF;

    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = @intCast(ctx.ctrl.cfg.host_index),
        .index_idx = sentinel,
        .ring_ops_exponent = ctx.ctrl.cfg.ring_ops_exponent,
        .verdict = verdict,
        .compensators_digest = ctx.ctrl.compensators_digest,
    }, &entry.reply);

    ctx.log.warn("peer greet rejected", .{
        .ring_idx = ctx.front().ring_idx,
        .fd = ctx.ctrl.borrowSocket(&entry.fd),
        .verdict = @tagName(verdict),
    });

    const reply_idx = ctx.ring.slots.add(.{ .reply_send = .{ .entry = entry_idx } }) catch |err| {
        ctx.log.warn("could not arm the peer reject reply", .{ .err = @errorName(err) });
        closeEntry(ctx, entry_idx);
        return;
    };
    entry.reply_idx = reply_idx;
    ctx.ring.ring.pushSend(ctx.ctrl.borrowSocket(&entry.fd), reply_idx, &entry.reply, cluster_transport.REPLY_LEN, .{}) catch |err| {
        ctx.ring.slots.del(reply_idx);
        entry.reply_idx = null;
        ctx.log.warn("peer reject reply could not be submitted", .{ .err = @errorName(err) });
        closeEntry(ctx, entry_idx);
    };
}

pub fn handleReplySend(ctx: *Ctx, task_idx: u64, entry_idx: u32, cqe: zigring.CQE) void {
    ctx.ring.slots.del(task_idx);
    const entry = handshakeEntry(ctx, entry_idx) orelse return;
    if (entry.reply_idx != task_idx) return;
    entry.reply_idx = null;
    entry.reply_cancel_requested = false;
    entry.reply_cancel_sent = false;

    if (entry.state != .done and cqe.res != cluster_transport.REPLY_LEN) {
        ctx.log.warn("peer reject reply did not leave whole", .{
            .ring_idx = ctx.front().ring_idx,
            .fd = ctx.ctrl.borrowSocket(&entry.fd),
            .sent = cqe.res,
        });
    }
    closeAfterReply(ctx, entry_idx);
}

fn closeAfterReply(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handshakes[entry_idx];
    const fd = ctx.ctrl.borrowSocket(&entry.fd);
    entry.state = .done;

    ctx.ctrl.closeSocketViaRing(ctx.ring, .{ .close = .{ .fd = fd } }, &entry.fd);
    maybeRelease(ctx, entry_idx);
}

/// The `getpeername` reduction: the four address bytes must match the parsed
/// address of the claimed host.
fn peerSourceOk(ctx: *const Ctx, fd: posix.fd_t, host_idx: u8) bool {
    if (host_idx >= ctx.ctrl.peer_addrs.len) return false;

    var addr: posix.sockaddr = undefined;
    var len: posix.socklen_t = @sizeOf(posix.sockaddr);
    posix.getpeername(fd, &addr, &len) catch return false;

    const in: *const posix.sockaddr.in = @ptrCast(@alignCast(&addr));
    if (in.family != posix.AF.INET) return false;
    const bytes: [4]u8 = @bitCast(in.addr);
    return std.mem.eql(u8, &bytes, &ctx.ctrl.peer_addrs[host_idx]);
}

/// Tries the one hand-over post, keeping the acquired slot and the payload
/// while the `MSG_RING` is refused. A successful post is the ownership
/// transfer: the front never touches the descriptor again.
fn tryPost(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handshakes[entry_idx];
    if (entry.state != .posting) return;
    if (ctx.hard) {
        closeForShutdown(ctx, entry_idx);
        return;
    }

    if (entry.post_slot == null) {
        const slot_idx = ctx.ctrl.cross_slots.acquire() catch |err| switch (err) {
            // The slot pool refills as receivers release; retry next pass.
            error.CrossTaskFull => return,
        };
        ctx.ctrl.cross_slots.at(slot_idx).* = .{ .PeerLink = .{
            .fd = ctx.ctrl.borrowSocket(&entry.fd),
            .host_idx = entry.host_idx,
            .index_idx = entry.index_idx,
            .version = cluster_transport.VERSION,
            .ring_ops_exponent = entry.ring_ops_exponent,
            .source_ok = entry.source_ok,
        } };
        entry.post_slot = slot_idx;
    }

    const target_ring: u16 = 1 + entry.index_idx;
    ctx.ring.ring.pushMsgRingFd(
        ctx.ctrl.rings[target_ring].ring.fd,
        messages.CrossTaskMessageIdx,
        entry.post_slot.?,
        .{},
    ) catch |err| switch (err) {
        error.RingFull => return,
        error.Unexpected => {},
    };

    // A direct submission moves this ring's SQ tail past the stream window's
    // cursors; re-capture them as the ring's own (§4).
    ctx.ring.ring.streamedSQ(&ctx.ring.sqstream);

    entry.post_slot = null;
    ctx.ctrl.disownSocket(&entry.fd);
    entry.state = .done;
    ctx.log.info("peer link handed over", .{
        .ring_idx = ctx.front().ring_idx,
        .host_idx = entry.host_idx,
        .index_idx = entry.index_idx,
    });
    maybeRelease(ctx, entry_idx);
}

fn retryPosts(ctx: *Ctx) void {
    var idx: u32 = 0;
    while (idx < ctx.handshakes.len) : (idx += 1) {
        if (ctx.handshakes[idx].state == .posting) tryPost(ctx, idx);
    }
}

fn hasPendingPost(ctx: *const Ctx) bool {
    for (ctx.handshakes) |entry| {
        if (entry.state == .posting) return true;
    }
    return false;
}

/// Claims a free entry and starts the direct greeting (§4.1). A full table
/// closes the connection instead of queueing it: the greetings already pending
/// outrank a new one, and the front keeps no backlog of its own.
///
/// The deadline is armed before the first read, so a client that never sends a
/// whole frame cannot hold the entry past `client_handshake_timeout`.
pub fn beginClientGreet(ctx: *Ctx, accepted: *res_handle.SocketHandle) void {
    const entry_idx = findFreeHandoff(ctx.handoffs) orelse {
        ctx.log.warn("client handoff table full, dropping connection", .{
            .ring_idx = ctx.front().ring_idx,
            .fd = ctx.ctrl.borrowSocket(accepted),
        });
        ctx.ctrl.closeSocket(accepted);
        return;
    };

    const entry = &ctx.handoffs[entry_idx];
    entry.* = .{ .state = .greeting, .buf = ctx.ctrl.handshakeBuffer(entry_idx) };
    ctx.ctrl.moveSocket(&entry.fd, accepted);

    setDeadlineSpec(&entry.deadline_spec, ctx.ctrl.cfg.client_handshake_timeout.value());
    const deadline_idx = ctx.ring.slots.add(.{ .client_deadline = .{ .entry = entry_idx } }) catch |err| {
        ctx.log.warn("client greeting deadline could not be armed", .{
            .ring_idx = ctx.front().ring_idx,
            .err = @errorName(err),
        });
        closeClientHandoff(ctx, entry_idx);
        return;
    };
    entry.deadline_idx = deadline_idx;
    ctx.ring.ring.pushTicker(deadline_idx, &entry.deadline_spec, 1, .{}) catch |err| {
        ctx.ring.slots.del(deadline_idx);
        entry.deadline_idx = null;
        ctx.log.warn("client greeting deadline could not be armed", .{
            .ring_idx = ctx.front().ring_idx,
            .err = @errorName(err),
        });
        closeClientHandoff(ctx, entry_idx);
        return;
    };

    armClientGreetRead(ctx, entry_idx);
}

pub fn findFreeHandoff(handoffs: []const ClientHandoff) ?u32 {
    for (handoffs, 0..) |entry, idx| {
        if (entry.state == .free) return @intCast(idx);
    }
    return null;
}

fn handoffEntry(ctx: *Ctx, entry_idx: u32) ?*ClientHandoff {
    if (@as(usize, entry_idx) >= ctx.handoffs.len) return null;
    return &ctx.handoffs[entry_idx];
}

/// The length of the greeting frame the front is waiting for, or null when the
/// prefix is already illegal. Only as many bytes as the frame needs are read,
/// so the index starts at the first frame after the greeting.
fn clientGreetTarget(entry: *const ClientHandoff) ?usize {
    if (entry.filled < client_protocol.FRAME_PREFIX) return client_protocol.FRAME_PREFIX;
    const length = client_protocol.readFramePrefix(entry.buf[0..entry.filled]) catch return null;
    if (length) |declared| return client_protocol.FRAME_PREFIX + @as(usize, declared);
    // A one-byte frame is legal only for the argument-free ops, which the
    // prefix alone cannot tell apart: the op byte decides.
    return client_protocol.FRAME_PREFIX + 1;
}

fn armClientGreetRead(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handoffs[entry_idx];
    const target = clientGreetTarget(entry) orelse {
        ctx.log.warn("client greeting has a bad frame length", .{
            .ring_idx = ctx.front().ring_idx,
            .fd = ctx.ctrl.borrowSocket(&entry.fd),
        });
        refuseClientHandshake(ctx, entry_idx, .protocol_error);
        return;
    };
    if (entry.filled == target) {
        onClientGreet(ctx, entry_idx);
        return;
    }

    const read_idx = ctx.ring.slots.add(.{ .client_greet_read = .{ .entry = entry_idx } }) catch |err| {
        ctx.log.warn("client greeting read could not be armed", .{
            .ring_idx = ctx.front().ring_idx,
            .err = @errorName(err),
        });
        closeClientHandoff(ctx, entry_idx);
        return;
    };
    entry.read_idx = read_idx;
    ctx.ring.ring.pushRecv(
        ctx.ctrl.borrowSocket(&entry.fd),
        read_idx,
        entry.buf[entry.filled..target],
        .{},
    ) catch |err| {
        ctx.ring.slots.del(read_idx);
        entry.read_idx = null;
        ctx.log.warn("client greeting read could not be armed", .{
            .ring_idx = ctx.front().ring_idx,
            .err = @errorName(err),
        });
        closeClientHandoff(ctx, entry_idx);
    };
}

fn onClientGreetRead(ctx: *Ctx, task_idx: u64, entry_idx: u32, cqe: zigring.CQE) void {
    ctx.ring.slots.del(task_idx);
    const entry = handoffEntry(ctx, entry_idx) orelse return;
    if (entry.read_idx != task_idx) return;
    entry.read_idx = null;
    entry.read_cancel_requested = false;
    entry.read_cancel_sent = false;

    if (cqe.res <= 0) {
        ctx.log.warn("client greeting read failed", .{
            .ring_idx = ctx.front().ring_idx,
            .res = cqe.res,
        });
        closeClientHandoff(ctx, entry_idx);
        return;
    }
    entry.filled += @intCast(cqe.res);

    const target = clientGreetTarget(entry) orelse {
        refuseClientHandshake(ctx, entry_idx, .protocol_error);
        return;
    };
    if (entry.filled < target) {
        armClientGreetRead(ctx, entry_idx);
        return;
    }
    onClientGreet(ctx, entry_idx);
}

/// The one greeting frame: the version, the exclusion list, the declared name
/// and the client's own two timeouts. Every check is answered with a refusal
/// frame, except a deadline expiry, which closes the socket silently.
fn onClientGreet(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handoffs[entry_idx];
    const cfg = ctx.ctrl.cfg;

    const decoded = client_protocol.decode(entry.buf[client_protocol.FRAME_PREFIX..entry.filled]) catch |err| {
        ctx.log.warn("client greeting is not a client frame", .{
            .ring_idx = ctx.front().ring_idx,
            .fd = ctx.ctrl.borrowSocket(&entry.fd),
            .err = @errorName(err),
        });
        refuseClientHandshake(ctx, entry_idx, .protocol_error);
        return;
    };
    if (decoded.op != .handshake) {
        ctx.log.warn("the first client frame is not a greeting", .{
            .ring_idx = ctx.front().ring_idx,
            .fd = ctx.ctrl.borrowSocket(&entry.fd),
            .op = @tagName(decoded.op),
        });
        refuseClientHandshake(ctx, entry_idx, .bad_greet);
        return;
    }
    const greet = switch (decoded.args) {
        .handshake => |value| value,
        else => unreachable,
    };

    if (greet.version != client_protocol.VERSION) {
        refuseClientHandshake(ctx, entry_idx, .version_mismatch);
        return;
    }

    const compensator_id = ctx.ctrl.compensatorIdOf(greet.compensator);
    if (greet.compensator.len != 0 and compensator_id == 0) {
        ctx.log.warn("client declared an unknown compensator", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = greet.compensator,
        });
        refuseClientHandshake(ctx, entry_idx, .unsupported_compensator);
        return;
    }

    const shard_ping = shardPingSeconds(cfg);
    const shard_pulse = shardPulseMillis(cfg);
    const ping = greet.client_ping_timeout_s;
    if (ping == 0 or ping > std.math.maxInt(u16) or 2 * ping >= shard_ping) {
        ctx.log.warn("client ping timeout breaks the predicate", .{
            .ring_idx = ctx.front().ring_idx,
            .client = ping,
            .shard = shard_ping,
        });
        refuseClientHandshake(ctx, entry_idx, .ping_timeout_mismatch);
        return;
    }
    const pulse = greet.client_pulse_refresh_ms;
    if (pulse == 0 or pulse > std.math.maxInt(u16) or 2 * pulse >= shard_pulse) {
        ctx.log.warn("client pulse interval breaks the predicate", .{
            .ring_idx = ctx.front().ring_idx,
            .client = pulse,
            .shard = shard_pulse,
        });
        refuseClientHandshake(ctx, entry_idx, .pulse_timeout_mismatch);
        return;
    }

    const choice = chooseClientIndex(ctx, greet.excluded);
    switch (choice) {
        .index => |index_idx| {
            entry.compensator_id = compensator_id;
            entry.ping_timeout_s = @intCast(ping);
            entry.pulse_refresh_ms = @intCast(pulse);
            answerClientHandshake(ctx, entry_idx, index_idx);
        },
        .refused => |code| refuseClientHandshake(ctx, entry_idx, code),
    }
}

const IndexChoice = union(enum) {
    index: u16,
    refused: client_protocol.Code,
};

/// The round-robin choice with the exclusion list and the accept gate (§4.1,
/// §6). The two refusals are distinct: every index excluded is
/// `no_index_available`, while an open index whose gate is closed is
/// `not_accepting` and the client may reconnect. The cursor moves only on a
/// successful pick.
pub fn chooseClientIndex(ctx: *Ctx, excluded: client_protocol.IndexSet) IndexChoice {
    const indexes = ctx.ctrl.cfg.indexes;
    var candidates: u16 = 0;
    var k: u16 = 0;
    while (k < indexes) : (k += 1) {
        if (!excluded.contains(k)) candidates += 1;
    }
    if (candidates == 0) return .{ .refused = .no_index_available };
    if (ctx.draining) return .{ .refused = .not_accepting };

    var tries: u16 = 0;
    while (tries < indexes) : (tries += 1) {
        const candidate = (ctx.round_robin + tries) % indexes;
        if (excluded.contains(candidate)) continue;
        // Client routing follows the per-index client gate, never the peer
        // gate: an index that is replicating consensus during restart is still
        // refused to new clients with `not_accepting`.
        if (!ctx.ctrl.acceptsClient(candidate)) continue;
        ctx.round_robin = (candidate + 1) % indexes;
        return .{ .index = candidate };
    }
    return .{ .refused = .not_accepting };
}

/// The success answer: the chosen index, the total index count and the shard's
/// two timeouts, so the client can check the predicates itself.
fn answerClientHandshake(ctx: *Ctx, entry_idx: u32, index_idx: u16) void {
    const entry = &ctx.handoffs[entry_idx];
    const cfg = ctx.ctrl.cfg;

    entry.index_idx = index_idx;
    entry.refused = false;
    entry.reply_len = client_protocol.encodeFrame(entry.buf, .handshake_result, .{ .handshake_result = .{
        .index_id = index_idx,
        .num_indexes = cfg.indexes,
        .shard_ping_timeout_s = shardPingSeconds(cfg),
        .shard_pulse_timeout_ms = shardPulseMillis(cfg),
    } }) catch |err| {
        ctx.log.warn("client greeting answer could not be encoded", .{
            .ring_idx = ctx.front().ring_idx,
            .err = @errorName(err),
        });
        closeClientHandoff(ctx, entry_idx);
        return;
    };
    entry.state = .replying;
    armClientReply(ctx, entry_idx);
}

/// The refusal answer: the same frame with `status = 1` and the code. The
/// socket closes once the frame is out.
fn refuseClientHandshake(ctx: *Ctx, entry_idx: u32, code: client_protocol.Code) void {
    const entry = &ctx.handoffs[entry_idx];

    entry.refused = true;
    entry.reply_len = client_protocol.encodeFrame(entry.buf, .handshake_result, .{ .handshake_result = .{
        .err = .{ .code = @backingInt(code), .desc = @tagName(code) },
    } }) catch {
        closeClientHandoff(ctx, entry_idx);
        return;
    };
    entry.state = .replying;
    armClientReply(ctx, entry_idx);
}

fn armClientReply(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handoffs[entry_idx];
    const reply_idx = ctx.ring.slots.add(.{ .client_ack_send = .{ .entry = entry_idx } }) catch |err| {
        ctx.log.warn("client greeting answer could not be armed", .{
            .ring_idx = ctx.front().ring_idx,
            .err = @errorName(err),
        });
        closeClientHandoff(ctx, entry_idx);
        return;
    };
    entry.reply_idx = reply_idx;
    ctx.ring.ring.pushSend(
        ctx.ctrl.borrowSocket(&entry.fd),
        reply_idx,
        entry.buf.ptr,
        entry.reply_len,
        .{},
    ) catch |err| {
        ctx.ring.slots.del(reply_idx);
        entry.reply_idx = null;
        ctx.log.warn("client greeting answer could not be armed", .{
            .ring_idx = ctx.front().ring_idx,
            .err = @errorName(err),
        });
        closeClientHandoff(ctx, entry_idx);
    };
}

/// The answer's completion: the hand-over starts after it, so the index never
/// reads a socket the front is still writing to.
fn onClientAckSent(ctx: *Ctx, task_idx: u64, entry_idx: u32, cqe: zigring.CQE) void {
    ctx.ring.slots.del(task_idx);
    const entry = handoffEntry(ctx, entry_idx) orelse return;
    if (entry.reply_idx != task_idx) return;
    entry.reply_idx = null;
    entry.reply_cancel_requested = false;
    entry.reply_cancel_sent = false;

    if (cqe.res < 0 or @as(usize, @intCast(cqe.res)) != entry.reply_len) {
        ctx.log.warn("client greeting answer did not leave whole", .{
            .ring_idx = ctx.front().ring_idx,
            .res = cqe.res,
            .expected = entry.reply_len,
        });
        closeClientHandoff(ctx, entry_idx);
        return;
    }
    if (entry.refused) {
        ctx.log.info("client greeting refused", .{
            .ring_idx = ctx.front().ring_idx,
            .fd = ctx.ctrl.borrowSocket(&entry.fd),
        });
        closeClientHandoff(ctx, entry_idx);
        return;
    }

    entry.state = .posting;
    tryHandoff(ctx, entry_idx);
}

/// Tries the one client hand-over post, keeping the slot and the descriptor
/// while the transport refuses. A successful post is the ownership transfer:
/// the front never touches that descriptor again, so the entry is retired
/// without a close.
fn tryHandoff(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handoffs[entry_idx];
    if (entry.state != .posting) return;
    if (ctx.hard) {
        closeHandoffForShutdown(ctx, entry_idx);
        return;
    }
    const index_idx = entry.index_idx;

    if (entry.post_slot == null) {
        if (!claimHandoffSlot(ctx.ctrl, entry)) return;
    }

    ctx.ring.ring.pushMsgRingFd(
        ctx.ctrl.rings[1 + index_idx].ring.fd,
        messages.CrossTaskMessageIdx,
        entry.post_slot.?,
        .{},
    ) catch |err| {
        // Both refusals ask for a later pass and leave the entry intact, slot
        // included; anything else can never be posted.
        if (postDefers(err)) return;
        abandonHandoff(ctx.ctrl, entry);
        ctx.log.warn("client handoff failed", .{
            .ring_idx = ctx.front().ring_idx,
            .index_idx = index_idx,
            .err = @errorName(err),
        });
        return;
    };

    // A direct submission moves this ring's SQ tail past the stream window's
    // cursors; re-capture them as the ring's own (§3.3).
    ctx.ring.ring.streamedSQ(&ctx.ring.sqstream);

    entry.post_slot = null;
    ctx.ctrl.disownSocket(&entry.fd);
    ctx.log.info("client link handed over", .{
        .ring_idx = ctx.front().ring_idx,
        .index_idx = index_idx,
        .compensator_id = entry.compensator_id,
    });
    entry.* = .{};
}

/// Takes a cross-task slot and writes the entry's payload there. Returns
/// `false` when the pool is empty: the entry stays `posting` with no slot and
/// the next pass tries again.
pub fn claimHandoffSlot(ctrl: *resources.Controller, entry: *ClientHandoff) bool {
    const slot_idx = ctrl.cross_slots.acquire() catch |err| switch (err) {
        error.CrossTaskFull => return false,
    };
    ctrl.cross_slots.at(slot_idx).* = .{ .ClientLink = .{
        .fd = ctrl.borrowSocket(&entry.fd),
        .index_idx = entry.index_idx,
        .compensator_id = entry.compensator_id,
        .ping_timeout_s = entry.ping_timeout_s,
        .pulse_refresh_ms = entry.pulse_refresh_ms,
    } };
    entry.post_slot = slot_idx;
    return true;
}

/// Gives up on a hand-over that never left: the slot goes back to the pool and
/// the descriptor is closed, leaving the entry free for the next connection.
fn abandonHandoff(ctrl: *resources.Controller, entry: *ClientHandoff) void {
    if (entry.post_slot) |slot| {
        ctrl.cross_slots.release(slot);
        entry.post_slot = null;
    }
    ctrl.closeSocket(&entry.fd);
    entry.* = .{};
}

/// The two refusals that defer the post to a later pass: the pool is empty or
/// the SQ window is closed. Both leave the entry as it was.
pub fn postDefers(err: anyerror) bool {
    return err == error.RingFull or err == error.CrossTaskFull;
}

fn retryHandoffs(ctx: *Ctx) void {
    var idx: u32 = 0;
    while (idx < ctx.handoffs.len) : (idx += 1) {
        if (ctx.handoffs[idx].state == .posting) tryHandoff(ctx, idx);
    }
}

fn hasPendingHandoff(ctx: *const Ctx) bool {
    for (ctx.handoffs) |entry| {
        if (entry.state == .posting) return true;
    }
    return false;
}

/// Closes a connection the front cannot finish. Every operation it armed is
/// cancelled and the entry stays reserved until those completions land.
fn closeClientHandoff(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handoffs[entry_idx];
    if (entry.state == .free or entry.state == .done) {
        cancelHandoffOps(ctx, entry);
        maybeReleaseHandoff(ctx, entry_idx);
        return;
    }
    cancelHandoffOps(ctx, entry);
    if (entry.post_slot) |slot| {
        ctx.ctrl.cross_slots.release(slot);
        entry.post_slot = null;
    }
    ctx.ctrl.closeSocket(&entry.fd);
    entry.state = .done;
    maybeReleaseHandoff(ctx, entry_idx);
}

fn maybeReleaseHandoff(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handoffs[entry_idx];
    if (!entry.settled()) return;
    entry.* = .{};
}

fn cancelHandoffOps(ctx: *Ctx, entry: *ClientHandoff) void {
    if (entry.read_idx != null) {
        entry.read_cancel_requested = true;
        tryCancelHandoffRead(ctx, entry);
    }
    if (entry.reply_idx != null) {
        entry.reply_cancel_requested = true;
        tryCancelHandoffReply(ctx, entry);
    }
    if (entry.deadline_idx != null) {
        entry.deadline_cancel_requested = true;
        tryCancelHandoffDeadline(ctx, entry);
    }
}

fn tryCancelHandoffRead(ctx: *Ctx, entry: *ClientHandoff) void {
    if (!entry.read_cancel_requested or entry.read_cancel_sent) return;
    const target = entry.read_idx orelse return;
    entry.read_cancel_sent = pushCancelRequest(ctx, target);
}

fn tryCancelHandoffReply(ctx: *Ctx, entry: *ClientHandoff) void {
    if (!entry.reply_cancel_requested or entry.reply_cancel_sent) return;
    const target = entry.reply_idx orelse return;
    entry.reply_cancel_sent = pushCancelRequest(ctx, target);
}

fn tryCancelHandoffDeadline(ctx: *Ctx, entry: *ClientHandoff) void {
    if (!entry.deadline_cancel_requested or entry.deadline_cancel_sent) return;
    const target = entry.deadline_idx orelse return;
    entry.deadline_cancel_sent = pushCancelRequest(ctx, target);
}

/// Submits every client-greeting cancel the intake has decided on but not yet
/// landed. The loop calls it once per pass.
fn requestHandoffCancels(ctx: *Ctx) void {
    for (ctx.handoffs) |*entry| {
        tryCancelHandoffRead(ctx, entry);
        tryCancelHandoffReply(ctx, entry);
        tryCancelHandoffDeadline(ctx, entry);
    }
}

fn hasUnsentHandoffCancel(ctx: *const Ctx) bool {
    for (ctx.handoffs) |entry| {
        if (entry.read_cancel_requested and !entry.read_cancel_sent and entry.read_idx != null) return true;
        if (entry.reply_cancel_requested and !entry.reply_cancel_sent and entry.reply_idx != null) return true;
        if (entry.deadline_cancel_requested and !entry.deadline_cancel_sent and entry.deadline_idx != null) return true;
    }
    return false;
}

fn handoffsQuiescent(ctx: *const Ctx) bool {
    for (ctx.handoffs) |entry| {
        if (entry.state != .free) return false;
    }
    return true;
}

/// The greeting deadline: the connection closes without a refusal frame, as
/// §4.1 requires for an exchange that never finished.
fn handleClientDeadline(ctx: *Ctx, task_idx: u64, entry_idx: u32) void {
    ctx.ring.slots.del(task_idx);
    const entry = handoffEntry(ctx, entry_idx) orelse return;
    if (entry.deadline_idx != task_idx) return;
    entry.deadline_idx = null;
    entry.deadline_cancel_requested = false;
    entry.deadline_cancel_sent = false;

    if (entry.state != .greeting and entry.state != .replying) {
        maybeReleaseHandoff(ctx, entry_idx);
        return;
    }
    ctx.log.warn("client greeting deadline", .{
        .ring_idx = ctx.front().ring_idx,
        .fd = ctx.ctrl.borrowSocket(&entry.fd),
        .state = @tagName(entry.state),
    });
    closeClientHandoff(ctx, entry_idx);
}

/// Drops a hand-off the front cannot finish before it stops: the slot goes
/// back to the pool and the descriptor is closed, since no index will adopt it.
fn closeHandoffForShutdown(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handoffs[entry_idx];
    if (entry.state == .free) return;
    closeClientHandoff(ctx, entry_idx);
}

pub fn closeHandoffsForShutdown(ctx: *Ctx) void {
    var idx: u32 = 0;
    while (idx < ctx.handoffs.len) : (idx += 1) {
        closeHandoffForShutdown(ctx, idx);
    }
}

/// Starts one `CompensationRequest`: validates it against the registry, claims
/// a dial entry and arms the connect under the one absolute deadline that
/// bounds the whole request (§9.2).
///
/// A request naming an unknown compensator, a foreign index or an address the
/// name does not have is dropped with a log line and no descriptor: the index
/// asked for something this front cannot resolve, and the design gives that
/// client no frame to answer with.
pub fn startDial(ctx: *Ctx, request: cross_task.Payload.CompensationRequest) void {
    if (ctx.draining) {
        // A soft or hard drain starts no new dial: only already-started ones
        // run to their normal timeout.
        ctx.log.warn("compensation request dropped: the front is draining", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator_id = request.compensator_id,
            .addr_idx = request.addr_idx,
        });
        return;
    }
    if (request.index_idx >= ctx.ctrl.cfg.indexes) {
        ctx.log.warn("compensation request dropped: foreign index", .{
            .ring_idx = ctx.front().ring_idx,
            .index_idx = request.index_idx,
        });
        return;
    }
    const name = ctx.ctrl.compensatorNameOf(request.compensator_id) orelse {
        ctx.log.warn("compensation request dropped: unknown compensator", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator_id = request.compensator_id,
        });
        return;
    };
    const endpoint = ctx.ctrl.compensatorEndpoint(name) orelse {
        ctx.log.warn("compensation request dropped: the registry has no addresses", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = name,
        });
        return;
    };
    if (request.addr_idx >= endpoint.addrs.len) {
        ctx.log.warn("compensation request dropped: address index out of range", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = name,
            .addr_idx = request.addr_idx,
            .addresses = endpoint.addrs.len,
        });
        return;
    }
    const entry_idx = findFreeDial(ctx.dials) orelse {
        ctx.log.warn("compensation dial table full, dropping the request", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = name,
            .addr_idx = request.addr_idx,
        });
        return;
    };

    const entry = &ctx.dials[entry_idx];
    const addr = endpoint.addrs[request.addr_idx];
    entry.* = .{
        .state = .connecting,
        .compensator_id = request.compensator_id,
        .index_idx = request.index_idx,
        .addr_idx = request.addr_idx,
        .name = name,
        .host = addr.host,
        .port = addr.port,
    };

    entry.greet_len = client_protocol.encodeFrame(&entry.greet, .handshake_reverse, .{ .handshake_reverse = .{
        .version = client_protocol.VERSION,
        .compensator = name,
        .index_id = request.index_idx,
        .num_indexes = ctx.ctrl.cfg.indexes,
        .shard_ping_timeout_s = shardPingSeconds(ctx.ctrl.cfg),
        .shard_pulse_timeout_ms = shardPulseMillis(ctx.ctrl.cfg),
    } }) catch |err| {
        ctx.log.warn("compensation greeting could not be encoded", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = name,
            .err = @errorName(err),
        });
        finishDial(ctx, entry_idx, true);
        return;
    };

    entry.addr = zigring.Ring.sockaddrIn4(addr.host, addr.port) catch |err| {
        ctx.log.warn("compensation address is not an IPv4 endpoint", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = name,
            .host = addr.host,
            .port = addr.port,
            .err = @errorName(err),
        });
        finishDial(ctx, entry_idx, true);
        return;
    };

    entry.fd = ctx.ctrl.dialTcp() catch |err| {
        ctx.log.warn("compensation dial socket failed", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = name,
            .err = @errorName(err),
        });
        finishDial(ctx, entry_idx, true);
        return;
    };

    // The deadline is armed before the connect so that a connect that hangs
    // cannot hold the entry past `client_handshake_timeout`.
    setDeadlineSpec(&entry.deadline_spec, ctx.ctrl.cfg.client_handshake_timeout.value());
    const deadline_idx = ctx.ring.slots.add(.{ .comp_deadline = .{ .entry = entry_idx } }) catch |err| {
        ctx.log.warn("compensation dial deadline could not be armed", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = name,
            .err = @errorName(err),
        });
        finishDial(ctx, entry_idx, true);
        return;
    };
    entry.deadline_idx = deadline_idx;
    ctx.ring.ring.pushTicker(deadline_idx, &entry.deadline_spec, 1, .{}) catch |err| {
        ctx.ring.slots.del(deadline_idx);
        entry.deadline_idx = null;
        ctx.log.warn("compensation dial deadline could not be armed", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = name,
            .err = @errorName(err),
        });
        finishDial(ctx, entry_idx, true);
        return;
    };

    armDialConnect(ctx, entry_idx);
}

fn findFreeDial(dials: []const CompDial) ?u32 {
    for (dials, 0..) |entry, idx| {
        if (entry.state == .free) return @intCast(idx);
    }
    return null;
}

fn dialEntry(ctx: *Ctx, entry_idx: u32) ?*CompDial {
    if (@as(usize, entry_idx) >= ctx.dials.len) return null;
    return &ctx.dials[entry_idx];
}

fn armDialConnect(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.dials[entry_idx];
    const connect_idx = ctx.ring.slots.add(.{ .comp_connect = .{ .entry = entry_idx } }) catch |err| {
        dialArmFailed(ctx, entry_idx, err);
        return;
    };
    entry.op_idx = connect_idx;
    ctx.ring.ring.pushConnectAddr(
        ctx.ctrl.borrowSocket(&entry.fd),
        connect_idx,
        @ptrCast(&entry.addr),
        @sizeOf(posix.sockaddr.in),
        .{},
    ) catch |err| {
        ctx.ring.slots.del(connect_idx);
        entry.op_idx = null;
        dialArmFailed(ctx, entry_idx, err);
        return;
    };
    ctx.log.info("compensation dial started", .{
        .ring_idx = ctx.front().ring_idx,
        .compensator = entry.name,
        .addr_idx = entry.addr_idx,
        .host = entry.host,
        .port = entry.port,
    });
}

fn dialArmFailed(ctx: *Ctx, entry_idx: u32, err: anyerror) void {
    const entry = &ctx.dials[entry_idx];
    ctx.log.warn("compensation dial could not be armed", .{
        .ring_idx = ctx.front().ring_idx,
        .compensator = entry.name,
        .state = @tagName(entry.state),
        .err = @errorName(err),
    });
    finishDial(ctx, entry_idx, true);
}

/// One completion of a dial's single data operation. `state` says which step it
/// was; a completion that lands after the dial moved on (a cancel, the deadline
/// or a shutdown) only releases the entry.
fn handleDialOp(ctx: *Ctx, task_idx: u64, entry_idx: u32, cqe: zigring.CQE) void {
    ctx.ring.slots.del(task_idx);
    const entry = dialEntry(ctx, entry_idx) orelse return;
    if (entry.op_idx != task_idx) return;
    entry.op_idx = null;
    entry.op_cancel_requested = false;
    entry.op_cancel_sent = false;

    switch (entry.state) {
        .connecting => onDialConnected(ctx, entry_idx, cqe),
        .greeting => onDialGreetSent(ctx, entry_idx, cqe),
        .reading_prefix => onDialPrefixRead(ctx, entry_idx, cqe),
        .reading_body => onDialBodyRead(ctx, entry_idx, cqe),
        else => maybeReleaseDial(ctx, entry_idx),
    }
}

fn onDialConnected(ctx: *Ctx, entry_idx: u32, cqe: zigring.CQE) void {
    const entry = &ctx.dials[entry_idx];
    if (cqe.res < 0) {
        ctx.log.warn("compensation dial failed", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .addr_idx = entry.addr_idx,
            .host = entry.host,
            .port = entry.port,
            .err = @tagName(cqe.errno()),
        });
        finishDial(ctx, entry_idx, true);
        return;
    }

    entry.state = .greeting;
    const send_idx = ctx.ring.slots.add(.{ .comp_greet_send = .{ .entry = entry_idx } }) catch |err| {
        dialArmFailed(ctx, entry_idx, err);
        return;
    };
    entry.op_idx = send_idx;
    ctx.ring.ring.pushSend(
        ctx.ctrl.borrowSocket(&entry.fd),
        send_idx,
        &entry.greet,
        entry.greet_len,
        .{},
    ) catch |err| {
        ctx.ring.slots.del(send_idx);
        entry.op_idx = null;
        dialArmFailed(ctx, entry_idx, err);
    };
}

fn onDialGreetSent(ctx: *Ctx, entry_idx: u32, cqe: zigring.CQE) void {
    const entry = &ctx.dials[entry_idx];
    if (cqe.res != entry.greet_len) {
        ctx.log.warn("compensation greeting did not leave whole", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .sent = cqe.res,
            .expected = entry.greet_len,
        });
        finishDial(ctx, entry_idx, true);
        return;
    }

    entry.state = .reading_prefix;
    armDialPrefixRead(ctx, entry_idx);
}

fn armDialPrefixRead(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.dials[entry_idx];
    const read_idx = ctx.ring.slots.add(.{ .comp_greet_read = .{ .entry = entry_idx } }) catch |err| {
        dialArmFailed(ctx, entry_idx, err);
        return;
    };
    entry.op_idx = read_idx;
    ctx.ring.ring.pushRecv(
        ctx.ctrl.borrowSocket(&entry.fd),
        read_idx,
        entry.reply[entry.reply_len..client_protocol.FRAME_PREFIX],
        .{},
    ) catch |err| {
        ctx.ring.slots.del(read_idx);
        entry.op_idx = null;
        dialArmFailed(ctx, entry_idx, err);
    };
}

fn onDialPrefixRead(ctx: *Ctx, entry_idx: u32, cqe: zigring.CQE) void {
    const entry = &ctx.dials[entry_idx];
    if (cqe.res <= 0) {
        dialReadFailed(ctx, entry_idx, cqe);
        return;
    }
    entry.reply_len += @intCast(cqe.res);
    if (entry.reply_len < client_protocol.FRAME_PREFIX) {
        armDialPrefixRead(ctx, entry_idx);
        return;
    }

    const length = client_protocol.readFramePrefix(entry.reply[0..client_protocol.FRAME_PREFIX]) catch |err| {
        ctx.log.warn("compensation reply has a bad frame length", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .err = @errorName(err),
        });
        finishDial(ctx, entry_idx, true);
        return;
    };
    entry.body_len = length orelse {
        armDialPrefixRead(ctx, entry_idx);
        return;
    };

    entry.state = .reading_body;
    armDialBodyRead(ctx, entry_idx);
}

fn armDialBodyRead(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.dials[entry_idx];
    const read_idx = ctx.ring.slots.add(.{ .comp_reply_read = .{ .entry = entry_idx } }) catch |err| {
        dialArmFailed(ctx, entry_idx, err);
        return;
    };
    entry.op_idx = read_idx;
    const end = client_protocol.FRAME_PREFIX + @as(usize, entry.body_len);
    ctx.ring.ring.pushRecv(
        ctx.ctrl.borrowSocket(&entry.fd),
        read_idx,
        entry.reply[entry.reply_len..end],
        .{},
    ) catch |err| {
        ctx.ring.slots.del(read_idx);
        entry.op_idx = null;
        dialArmFailed(ctx, entry_idx, err);
    };
}

fn onDialBodyRead(ctx: *Ctx, entry_idx: u32, cqe: zigring.CQE) void {
    const entry = &ctx.dials[entry_idx];
    if (cqe.res <= 0) {
        dialReadFailed(ctx, entry_idx, cqe);
        return;
    }
    entry.reply_len += @intCast(cqe.res);

    const total = client_protocol.FRAME_PREFIX + @as(usize, entry.body_len);
    if (entry.reply_len < total) {
        armDialBodyRead(ctx, entry_idx);
        return;
    }
    onDialReply(ctx, entry_idx, entry.reply[client_protocol.FRAME_PREFIX..total]);
}

fn dialReadFailed(ctx: *Ctx, entry_idx: u32, cqe: zigring.CQE) void {
    const entry = &ctx.dials[entry_idx];
    ctx.log.warn("compensation reply read failed", .{
        .ring_idx = ctx.front().ring_idx,
        .compensator = entry.name,
        .res = cqe.res,
    });
    finishDial(ctx, entry_idx, true);
}

/// The one reply frame of the reverse greeting: the same name, the
/// compensator's own two timeouts and no error. Anything else is a failed
/// link, and the socket is closed rather than kept.
fn onDialReply(ctx: *Ctx, entry_idx: u32, body: []const u8) void {
    const entry = &ctx.dials[entry_idx];
    const cfg = ctx.ctrl.cfg;

    const decoded = client_protocol.decode(body) catch |err| {
        ctx.log.warn("compensation reply is not a client frame", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .err = @errorName(err),
        });
        finishDial(ctx, entry_idx, true);
        return;
    };
    if (decoded.op != .handshake_reverse_result) {
        ctx.log.warn("compensation reply is not a reverse greeting result", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .op = @tagName(decoded.op),
        });
        finishDial(ctx, entry_idx, true);
        return;
    }
    const result = switch (decoded.args) {
        .handshake_reverse_result => |value| value,
        else => unreachable,
    };

    if (result.err) |refusal| {
        ctx.log.warn("compensator refused the reverse greeting", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .code = refusal.code,
        });
        finishDial(ctx, entry_idx, true);
        return;
    }
    if (!std.mem.eql(u8, result.compensator, entry.name)) {
        ctx.log.warn("compensator answered under another name", .{
            .ring_idx = ctx.front().ring_idx,
            .requested = entry.name,
            .answered = result.compensator,
        });
        finishDial(ctx, entry_idx, true);
        return;
    }

    const shard_ping = shardPingSeconds(cfg);
    const shard_pulse = shardPulseMillis(cfg);
    const ping = result.client_ping_timeout_s;
    const pulse = result.client_pulse_refresh_ms;
    if (ping == 0 or ping > std.math.maxInt(u16) or 2 * ping >= shard_ping) {
        ctx.log.warn("compensator ping timeout breaks the predicate", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .client = ping,
            .shard = shard_ping,
        });
        finishDial(ctx, entry_idx, true);
        return;
    }
    if (pulse == 0 or pulse > std.math.maxInt(u16) or 2 * pulse >= shard_pulse) {
        ctx.log.warn("compensator pulse timeout breaks the predicate", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .client = pulse,
            .shard = shard_pulse,
        });
        finishDial(ctx, entry_idx, true);
        return;
    }

    entry.ping_timeout_s = @intCast(ping);
    entry.pulse_refresh_ms = @intCast(pulse);
    finishDial(ctx, entry_idx, false);
}

/// Ends one dial: a success keeps the socket for the link slot, a failure
/// closes it. Either way the deadline is cancelled and the entry moves to
/// `posting`, where `tryDialPost` reports the outcome to the requesting index.
fn finishDial(ctx: *Ctx, entry_idx: u32, failed: bool) void {
    const entry = &ctx.dials[entry_idx];
    if (entry.state == .free) return;

    entry.failed = failed;
    cancelDialOp(ctx, entry);
    cancelDialDeadline(ctx, entry);
    if (failed) ctx.ctrl.closeSocket(&entry.fd);
    entry.state = .posting;
    tryDialPost(ctx, entry_idx);
}

/// Tries the one dial post, keeping the slot and the descriptor while the
/// transport refuses. A success is the ownership transfer: the index adopts the
/// number, so the front never touches it again.
fn tryDialPost(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.dials[entry_idx];
    if (entry.state != .posting) return;
    if (ctx.hard) {
        abandonDial(ctx, entry_idx);
        return;
    }

    if (entry.post_slot == null) {
        const slot_idx = ctx.ctrl.cross_slots.acquire() catch |err| switch (err) {
            error.CrossTaskFull => return,
        };
        if (entry.failed) {
            ctx.ctrl.cross_slots.at(slot_idx).* = .{ .CompensationLinkFailed = .{
                .index_idx = entry.index_idx,
                .compensator_id = entry.compensator_id,
                .addr_idx = entry.addr_idx,
            } };
        } else {
            ctx.ctrl.cross_slots.at(slot_idx).* = .{ .CompensationLink = .{
                .fd = ctx.ctrl.borrowSocket(&entry.fd),
                .index_idx = entry.index_idx,
                .compensator_id = entry.compensator_id,
                .ping_timeout_s = entry.ping_timeout_s,
                .pulse_refresh_ms = entry.pulse_refresh_ms,
            } };
        }
        entry.post_slot = slot_idx;
    }

    ctx.ring.ring.pushMsgRingFd(
        ctx.ctrl.rings[1 + entry.index_idx].ring.fd,
        messages.CrossTaskMessageIdx,
        entry.post_slot.?,
        .{},
    ) catch |err| {
        // Both refusals ask for a later pass and leave the entry intact, slot
        // included; anything else can never be posted.
        if (postDefers(err)) return;
        ctx.log.warn("compensation link post failed", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .err = @errorName(err),
        });
        abandonDial(ctx, entry_idx);
        return;
    };

    // A direct submission moves this ring's SQ tail past the stream window's
    // cursors; re-capture them as the ring's own (§9.2).
    ctx.ring.ring.streamedSQ(&ctx.ring.sqstream);

    entry.post_slot = null;
    if (entry.failed) {
        ctx.log.warn("compensation dial reported as failed", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .addr_idx = entry.addr_idx,
            .index_idx = entry.index_idx,
        });
    } else {
        ctx.ctrl.disownSocket(&entry.fd);
        ctx.log.info("compensation link handed over", .{
            .ring_idx = ctx.front().ring_idx,
            .compensator = entry.name,
            .addr_idx = entry.addr_idx,
            .index_idx = entry.index_idx,
        });
    }
    entry.state = .done;
    maybeReleaseDial(ctx, entry_idx);
}

/// Gives up on a dial that will never report: the slot goes back to the pool,
/// the descriptor is closed and the entry rests until its completions land.
fn abandonDial(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.dials[entry_idx];

    if (entry.post_slot) |slot| {
        ctx.ctrl.cross_slots.release(slot);
        entry.post_slot = null;
    }
    cancelDialOp(ctx, entry);
    cancelDialDeadline(ctx, entry);
    ctx.ctrl.closeSocket(&entry.fd);
    entry.state = .done;
    maybeReleaseDial(ctx, entry_idx);
}

fn maybeReleaseDial(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.dials[entry_idx];
    if (!entry.settled()) return;
    entry.* = .{};
}

/// The dial's clock: one absolute deadline over the connect, the greeting and
/// the reply. Its expiry closes the socket and reports the failure slot without
/// waiting for anything else.
fn handleDialDeadline(ctx: *Ctx, task_idx: u64, entry_idx: u32) void {
    ctx.ring.slots.del(task_idx);
    const entry = dialEntry(ctx, entry_idx) orelse return;
    if (entry.deadline_idx != task_idx) return;
    entry.deadline_idx = null;
    entry.deadline_cancel_requested = false;
    entry.deadline_cancel_sent = false;

    if (entry.state != .connecting and entry.state != .greeting and
        entry.state != .reading_prefix and entry.state != .reading_body)
    {
        maybeReleaseDial(ctx, entry_idx);
        return;
    }

    ctx.log.warn("compensation dial deadline", .{
        .ring_idx = ctx.front().ring_idx,
        .compensator = entry.name,
        .addr_idx = entry.addr_idx,
        .host = entry.host,
        .port = entry.port,
    });
    finishDial(ctx, entry_idx, true);
}

fn cancelDialOp(ctx: *Ctx, entry: *CompDial) void {
    if (entry.op_idx == null) return;
    entry.op_cancel_requested = true;
    tryCancelDialOp(ctx, entry);
}

fn cancelDialDeadline(ctx: *Ctx, entry: *CompDial) void {
    if (entry.deadline_idx == null) return;
    entry.deadline_cancel_requested = true;
    tryCancelDialDeadline(ctx, entry);
}

fn tryCancelDialOp(ctx: *Ctx, entry: *CompDial) void {
    if (!entry.op_cancel_requested or entry.op_cancel_sent) return;
    const target = entry.op_idx orelse return;
    entry.op_cancel_sent = pushCancelRequest(ctx, target);
}

fn tryCancelDialDeadline(ctx: *Ctx, entry: *CompDial) void {
    if (!entry.deadline_cancel_requested or entry.deadline_cancel_sent) return;
    const target = entry.deadline_idx orelse return;
    entry.deadline_cancel_sent = pushCancelRequest(ctx, target);
}

/// Submits every dial cancel the intake has decided on but not yet landed. The
/// loop calls it once per pass; a refused push is retried on the next one.
fn requestDialCancels(ctx: *Ctx) void {
    for (ctx.dials) |*entry| {
        tryCancelDialOp(ctx, entry);
        tryCancelDialDeadline(ctx, entry);
    }
}

fn hasUnsentDialCancel(ctx: *const Ctx) bool {
    for (ctx.dials) |entry| {
        if (entry.op_cancel_requested and !entry.op_cancel_sent and entry.op_idx != null) return true;
        if (entry.deadline_cancel_requested and !entry.deadline_cancel_sent and entry.deadline_idx != null) return true;
    }
    return false;
}

fn retryDialPosts(ctx: *Ctx) void {
    var idx: u32 = 0;
    while (idx < ctx.dials.len) : (idx += 1) {
        if (ctx.dials[idx].state == .posting) tryDialPost(ctx, idx);
    }
}

fn hasPendingDialPost(ctx: *const Ctx) bool {
    for (ctx.dials) |entry| {
        if (entry.state == .posting) return true;
    }
    return false;
}

fn dialsQuiescent(ctx: *const Ctx) bool {
    for (ctx.dials) |entry| {
        if (entry.state != .free) return false;
    }
    return true;
}

/// Drops every dial the front cannot finish before it stops. No index will use
/// the descriptor or the failure slot, so the entry is abandoned outright.
pub fn closeDialsForShutdown(ctx: *Ctx) void {
    var idx: u32 = 0;
    while (idx < ctx.dials.len) : (idx += 1) {
        if (ctx.dials[idx].state == .free) continue;
        abandonDial(ctx, idx);
    }
}

/// The shard's ping timeout in whole seconds, the unit the reverse greeting
/// carries.
fn shardPingSeconds(cfg: *const config.Config) u64 {
    const ns = @max(cfg.shard_ping_timeout.value(), 0);
    return @intCast(@divTrunc(ns, std.time.ns_per_s));
}

/// The shard's pulse timeout in whole milliseconds, the unit the reverse
/// greeting carries.
fn shardPulseMillis(cfg: *const config.Config) u64 {
    const ns = @max(cfg.shard_pulse_timeout.value(), 0);
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

/// Force-closes a handshake for hard shutdown: every outstanding operation is
/// canceled, the post slot is released, and the descriptor is closed even when
/// a send is still in flight. The entry stays reserved (and its table storage
/// alive until `Controller.deinit()`) so late cancels are harmless.
fn closeForShutdown(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handshakes[entry_idx];
    if (entry.state == .free or entry.state == .done) {
        cancelRead(ctx, entry);
        cancelDeadline(ctx, entry);
        cancelReply(ctx, entry);
        maybeRelease(ctx, entry_idx);
        return;
    }
    if (entry.post_slot) |slot| {
        ctx.ctrl.cross_slots.release(slot);
        entry.post_slot = null;
    }
    closeEntry(ctx, entry_idx);
}

/// Closes the descriptor and marks the entry done. The entry stays reserved
/// until its outstanding completions land, so their `user_data` still names a
/// live slot.
fn closeEntry(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handshakes[entry_idx];
    cancelRead(ctx, entry);
    cancelDeadline(ctx, entry);
    cancelReply(ctx, entry);
    ctx.ctrl.closeSocket(&entry.fd);
    entry.state = .done;
    maybeRelease(ctx, entry_idx);
}

fn maybeRelease(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handshakes[entry_idx];
    if (!entry.settled()) return;
    entry.* = .{};
}

fn cancelRead(ctx: *Ctx, entry: *PeerHandshake) void {
    if (entry.read_idx == null) return;
    entry.read_cancel_requested = true;
    tryCancelRead(ctx, entry);
}

fn cancelDeadline(ctx: *Ctx, entry: *PeerHandshake) void {
    if (entry.deadline_idx == null) return;
    entry.deadline_cancel_requested = true;
    tryCancelDeadline(ctx, entry);
}

fn cancelReply(ctx: *Ctx, entry: *PeerHandshake) void {
    if (entry.reply_idx == null) return;
    entry.reply_cancel_requested = true;
    tryCancelReply(ctx, entry);
}

fn tryCancelRead(ctx: *Ctx, entry: *PeerHandshake) void {
    if (!entry.read_cancel_requested or entry.read_cancel_sent) return;
    const target = entry.read_idx orelse return;
    entry.read_cancel_sent = pushCancelRequest(ctx, target);
}

fn tryCancelDeadline(ctx: *Ctx, entry: *PeerHandshake) void {
    if (!entry.deadline_cancel_requested or entry.deadline_cancel_sent) return;
    const target = entry.deadline_idx orelse return;
    entry.deadline_cancel_sent = pushCancelRequest(ctx, target);
}

fn tryCancelReply(ctx: *Ctx, entry: *PeerHandshake) void {
    if (!entry.reply_cancel_requested or entry.reply_cancel_sent) return;
    const target = entry.reply_idx orelse return;
    entry.reply_cancel_sent = pushCancelRequest(ctx, target);
}

fn pushCancelRequest(ctx: *Ctx, target: u64) bool {
    const cancel_idx = ctx.ring.slots.add(.{ .timeout = .{} }) catch return false;
    ctx.ring.ring.pushCancel(cancel_idx, target, .{}) catch {
        ctx.ring.slots.del(cancel_idx);
        return false;
    };
    return true;
}

/// Submits every cancel the intake has decided on but not yet landed. The
/// loop calls it once per pass; a refused push is retried on the next one.
fn requestHandshakeCancels(ctx: *Ctx) void {
    for (ctx.handshakes) |*entry| {
        tryCancelRead(ctx, entry);
        tryCancelDeadline(ctx, entry);
        tryCancelReply(ctx, entry);
    }
}

fn hasUnsentCancel(ctx: *const Ctx) bool {
    for (ctx.handshakes) |entry| {
        if (entry.read_cancel_requested and !entry.read_cancel_sent and entry.read_idx != null) return true;
        if (entry.deadline_cancel_requested and !entry.deadline_cancel_sent and entry.deadline_idx != null) return true;
        if (entry.reply_cancel_requested and !entry.reply_cancel_sent and entry.reply_idx != null) return true;
    }
    return false;
}

fn handshakesQuiescent(ctx: *const Ctx) bool {
    for (ctx.handshakes) |entry| {
        if (entry.state != .free) return false;
    }
    return true;
}

/// Hard-phase handshake readiness: once a slot has been force-closed and every
/// outstanding operation's cancel has been pushed, the slot no longer blocks
/// the report even if neither cancellation CQE has landed yet.
fn handshakesHardReady(ctx: *const Ctx) bool {
    for (ctx.handshakes) |entry| {
        if (entry.state == .free) continue;
        if (entry.state != .done or entry.fd.isHeld() or entry.post_slot != null) return false;
        if (entry.read_idx != null and !entry.read_cancel_sent) return false;
        if (entry.deadline_idx != null and !entry.deadline_cancel_sent) return false;
        if (entry.reply_idx != null and !entry.reply_cancel_sent) return false;
    }
    return true;
}

fn handoffsHardReady(ctx: *const Ctx) bool {
    for (ctx.handoffs) |entry| {
        if (entry.state == .free) continue;
        if (entry.state != .done or entry.fd.isHeld() or entry.post_slot != null) return false;
        if (entry.read_idx != null and !entry.read_cancel_sent) return false;
        if (entry.reply_idx != null and !entry.reply_cancel_sent) return false;
        if (entry.deadline_idx != null and !entry.deadline_cancel_sent) return false;
    }
    return true;
}

fn dialsHardReady(ctx: *const Ctx) bool {
    for (ctx.dials) |entry| {
        if (entry.state == .free) continue;
        if (entry.state != .done or entry.fd.isHeld() or entry.post_slot != null) return false;
        if (entry.op_idx != null and !entry.op_cancel_sent) return false;
        if (entry.deadline_idx != null and !entry.deadline_cancel_sent) return false;
    }
    return true;
}

/// Whether the front may report its own stop.
///
/// Nothing here waits for a child: every index reports to the process on its
/// own account, so only the tables this front owns keep the report back. On a
/// soft drain each entry must return to `free` after all its completions land.
/// On a hard drain a force-closed entry no longer blocks once its cancels are
/// pushed and its descriptor is closed; the table storage itself is kept by
/// the controller until `deinit()` so those late CQEs are still harmless.
pub fn readyToReport(ctx: *const Ctx) bool {
    if (!ctx.draining) return false;
    if (ctx.hard) {
        return handshakesHardReady(ctx) and handoffsHardReady(ctx) and dialsHardReady(ctx);
    }
    return handshakesQuiescent(ctx) and handoffsQuiescent(ctx) and dialsQuiescent(ctx);
}

/// Cancels both accept multishots. Shared by soft and hard phases: neither
/// arm may route another connection once the drain starts.
fn cancelAccepts(ctx: *Ctx) void {
    if (ctx.listening) {
        ctx.listening = false;
        const accept_idx = ctx.accept_task_idx.?;
        if (ctx.ring.slots.add(.{ .timeout = .{} })) |cancel_idx| {
            ctx.cancel_task_idx = cancel_idx;
            ctx.ring.ring.pushCancel(cancel_idx, accept_idx, .{}) catch |err| {
                ctx.log.warn("accept cancel failed", .{ .err = @errorName(err) });
                ctx.ring.slots.del(cancel_idx);
                ctx.cancel_task_idx = null;
            };
        } else |err| {
            ctx.log.warn("could not allocate a cancel slot", .{ .err = @errorName(err) });
        }
    }

    // The peer accept arm is cancelled the same way. Its completions are
    // matched by their own task index, so the two cancels never collide.
    if (ctx.peer_listening) {
        ctx.peer_listening = false;
        const peer_idx = ctx.peer_accept_task_idx.?;
        if (ctx.ring.slots.add(.{ .timeout = .{} })) |cancel_idx| {
            ctx.peer_cancel_task_idx = cancel_idx;
            ctx.ring.ring.pushCancel(cancel_idx, peer_idx, .{}) catch |err| {
                ctx.log.warn("peer accept cancel failed", .{ .err = @errorName(err) });
                ctx.ring.slots.del(cancel_idx);
                ctx.peer_cancel_task_idx = null;
            };
        } else |err| {
            ctx.log.warn("could not allocate a peer cancel slot", .{ .err = @errorName(err) });
        }
    }
}

/// Applies one `ShutdownDemandIdx` according to its phase value.
///
/// Soft cancels both accept multishots and refuses new client routing, but
/// leaves already-started peer handshakes, accepted client handoffs and
/// compensator dials running within their normal timeouts. Hard also
/// force-closes every active table entry and refuses new operations. A hard
/// demand after a soft one promotes the same drain in place.
pub fn beginShutdown(ctx: *Ctx, res: i32) void {
    const Phase = enum { soft, hard };
    const phase: Phase = switch (res) {
        messages.SoftShutdownMsgResult => .soft,
        messages.HardShutdownMsgResult => .hard,
        else => {
            // `MSG_RING` hands the value over verbatim, so an unknown value is
            // a vocabulary mismatch, not a stop.
            ctx.log.warn("front ignored an unknown shutdown demand", .{
                .ring_idx = ctx.front().ring_idx,
                .res = res,
            });
            return;
        },
    };

    if (phase == .soft and ctx.draining) return;
    if (phase == .hard and ctx.hard) return;

    const first = !ctx.draining;
    ctx.draining = true;
    if (phase == .hard) ctx.hard = true;
    if (first) {
        ctx.log.info("front shutdown started", .{ .ring_idx = ctx.front().ring_idx });
        cancelAccepts(ctx);
    } else {
        ctx.log.info("front hard shutdown started", .{ .ring_idx = ctx.front().ring_idx });
    }

    if (phase != .hard) return;

    // Hard phase: stop posting and force-close every connection this front
    // still owns. Each close pushes its cancellations and closes the
    // descriptor; `readyToReport` will not wait for those cancel CQEs.
    var handshake_idx: u32 = 0;
    while (handshake_idx < ctx.handshakes.len) : (handshake_idx += 1) {
        closeForShutdown(ctx, handshake_idx);
    }

    // No client hand-over starts or completes from here on: the entries give
    // their slots back and close the descriptors no index will adopt.
    closeHandoffsForShutdown(ctx);

    // The dials are local to this front too: their descriptors are closed and
    // no link or failure slot is posted.
    closeDialsForShutdown(ctx);
}

/// Starts the direct greeting of a freshly accepted connection (§4.1). The
/// index is chosen later, once the greeting's exclusion list is known: the
/// front is the only side that still holds the descriptor, so it is the only
/// side that can route the socket at all.
pub fn routeAccepted(ctx: *Ctx, accepted: *res_handle.SocketHandle) void {
    beginClientGreet(ctx, accepted);
}

fn reportDone(ctx: *Ctx) void {
    while (true) {
        ctx.ring.ring.pushMsgRingFd(ctx.ctrl.init_ring.ring.fd, messages.ShutdownDoneIdx, ctx.front().ring_idx, .{}) catch |err| switch (err) {
            error.RingFull => {
                std.atomic.spinLoopHint();
                continue;
            },
            error.Unexpected => {},
        };
        // The loop ends right here, so the report has to leave the SQ on
        // its own: the accept cancellations still in flight would
        // otherwise die with the thread, taking the report with them.
        ctx.ring.submitPending();
        return;
    }
}

/// Spins until `ring` yields one completion or the deadline passes.
pub fn cqeBefore(ring: *zigring.Ring, deadline_ns: u64) ?zigring.CQE {
    while (zigring.monotonicNs() < deadline_ns) {
        if (ring.popCQE()) |cqe| return cqe;
        std.atomic.spinLoopHint();
    }
    return null;
}

/// The direct greeting a test client sends: the version, no exclusions, one
/// optional name and the client's own two timeouts.
pub fn encodeClientGreet(storage: []u8, name: []const u8, ping: u64, pulse: u64) ![]const u8 {
    const total = try client_protocol.encodeFrame(storage, .handshake, .{ .handshake = .{
        .version = client_protocol.VERSION,
        .compensator = name,
        .client_ping_timeout_s = ping,
        .client_pulse_refresh_ms = pulse,
    } });
    return storage[0..total];
}

const GreetRun = struct {
    /// The answer's frame body, owned by the caller's copy.
    body: [client_protocol.FRAME_CAP]u8 = undefined,
    len: usize = 0,
    /// The hand-over slot, null when the front refused the greeting.
    slot: ?u32 = null,
};

/// One full direct greeting: the client's frame goes out, the front answers it
/// and posts the hand-over, or closes the socket after a refusal.
pub fn runClientGreet(ctx: *Ctx, peer: posix.fd_t, greet: []const u8, deadline_ns: u64) !GreetRun {
    try writeExact(peer, greet, deadline_ns);

    var greeting = GreetRun{};
    // The answer is written before the hand-over post, so pumping until the
    // entry left its reading and replying states is enough for the read below.
    if (!pumpFront(ctx, deadline_ns)) return error.GreetingTimeout;

    var prefix: [client_protocol.FRAME_PREFIX]u8 = undefined;
    try readExact(peer, &prefix, deadline_ns);
    const length = (try client_protocol.readFramePrefix(&prefix)) orelse return error.PartialAnswer;
    if (length > greeting.body.len) return error.AnswerTooLong;
    try readExact(peer, greeting.body[0..length], deadline_ns);
    greeting.len = length;

    const decoded = try client_protocol.decode(greeting.body[0..length]);
    const refused = switch (decoded.args) {
        .handshake_result => |value| value.err != null,
        else => return error.UnexpectedAnswer,
    };
    if (!refused) greeting.slot = awaitHandoffPost(ctx, deadline_ns) orelse return error.HandoffPostTimeout;
    return greeting;
}

/// Drives the front's ring until its first greeting entry is out of the
/// reading and replying states: the answer frame is in the socket by then.
fn pumpFront(ctx: *Ctx, deadline_ns: u64) bool {
    while (zigring.monotonicNs() < deadline_ns) {
        while (ctx.ring.ring.popCQE()) |cqe| handleCqe(ctx, cqe);
        retryHandoffs(ctx);
        if (ctx.handoffs[0].state == .posting or ctx.handoffs[0].state == .free) return true;
        std.atomic.spinLoopHint();
    }
    return false;
}

/// Drives the front and its deferred posts until the index ring reports one
/// cross-task payload, or the deadline passes. The caller releases the slot.
fn awaitHandoffPost(ctx: *Ctx, deadline_ns: u64) ?u32 {
    while (zigring.monotonicNs() < deadline_ns) {
        while (ctx.ring.ring.popCQE()) |cqe| handleCqe(ctx, cqe);
        retryHandoffs(ctx);
        if (ctx.ctrl.rings[1].ring.popCQE()) |cqe| {
            if (cqe.taskIdx() == messages.CrossTaskMessageIdx) return @intCast(cqe.res);
        }
        std.atomic.spinLoopHint();
    }
    return null;
}

// The compensator dial's own harness: a loopback listener stands in for one
// configured address, and the test plays the compensator on the accepted end.

/// A registry with one name, `grant`, over `conns`. `entry` is the caller's
/// storage: the controller borrows the name and the address list from the
/// config it is handed, so they must outlive it.
pub fn dialRegistry(entry: *config.Compensators.Entry, conns: []const state.NetworkAddr) config.Compensators {
    entry.* = .{
        .name = "grant",
        .id = 1,
        .conns = conns,
        .policy = .{
            .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
            .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
        },
    };
    return .{ .entries = entry[0..1] };
}

pub fn waitFd(fd: posix.fd_t, events: i16, deadline_ns: u64) !void {
    const now = zigring.monotonicNs();
    if (now >= deadline_ns) return error.IoTimeout;
    const left_ns = deadline_ns - now;
    const left_ms: i32 = @intCast(@min(
        @divTrunc(left_ns, std.time.ns_per_ms) + 1,
        @as(u64, std.math.maxInt(i32)),
    ));
    var fds = [1]posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    const ready = try posix.poll(&fds, left_ms);
    if (ready == 0) return error.IoTimeout;
}

pub fn readExact(fd: posix.fd_t, dst: []u8, deadline_ns: u64) !void {
    var got: usize = 0;
    while (got < dst.len) {
        const rc = std.os.linux.read(fd, dst[got..].ptr, dst.len - got);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.EndOfStream;
                got += rc;
            },
            .AGAIN => try waitFd(fd, posix.POLL.IN, deadline_ns),
            .INTR => {},
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

pub fn writeExact(fd: posix.fd_t, bytes: []const u8, deadline_ns: u64) !void {
    var put: usize = 0;
    while (put < bytes.len) {
        const rc = std.os.linux.write(fd, bytes[put..].ptr, bytes.len - put);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => put += rc,
            .AGAIN => try waitFd(fd, posix.POLL.OUT, deadline_ns),
            .INTR => {},
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

/// Proves the peer saw end-of-stream: the front closed its socket. Bytes the
/// front wrote before closing (its greeting) are drained first.
pub fn expectEof(fd: posix.fd_t, deadline_ns: u64) !void {
    var scratch: [64]u8 = undefined;
    while (zigring.monotonicNs() < deadline_ns) {
        const rc = std.os.linux.read(fd, &scratch, scratch.len);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return;
            },
            .AGAIN => try waitFd(fd, posix.POLL.IN, deadline_ns),
            .INTR => {},
            else => |err| return posix.unexpectedErrno(err),
        }
    }
    return error.IoTimeout;
}

/// Drives the front's ring and its deferred posts until the index ring reports
/// one cross-task payload, or the deadline passes. The caller releases the slot.
pub fn awaitDialPost(ctx: *Ctx, deadline_ns: u64) ?u32 {
    while (zigring.monotonicNs() < deadline_ns) {
        while (ctx.ring.ring.popCQE()) |cqe| handleCqe(ctx, cqe);
        retryDialPosts(ctx);
        if (ctx.ctrl.rings[1].ring.popCQE()) |cqe| {
            if (cqe.taskIdx() == messages.CrossTaskMessageIdx) return @intCast(cqe.res);
        }
        std.atomic.spinLoopHint();
    }
    return null;
}

pub const DialRun = struct {
    peer: posix.fd_t,
    /// The greeting body the front wrote, op byte included.
    greet: [256]u8 = undefined,
    greet_len: usize = 0,
    slot: u32 = 0,
};

pub fn encodeDialReply(storage: []u8, name: []const u8, ping: u64, pulse: u64) ![]const u8 {
    const total = try client_protocol.encodeFrame(storage, .handshake_reverse_result, .{
        .handshake_reverse_result = .{
            .compensator = name,
            .client_ping_timeout_s = ping,
            .client_pulse_refresh_ms = pulse,
        },
    });
    return storage[0..total];
}

comptime {
    if (@import("builtin").is_test) {
        @import("front_test.zig").run(@This());
    }
}
