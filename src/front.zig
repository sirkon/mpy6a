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
const Ctx = struct {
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
    /// `cluster.handshake_slots`, empty for a dark transport. Released only
    /// after every completion it armed has been consumed.
    handshakes: []PeerHandshake = &.{},
    /// The client-hand-off table, one entry per `cfg.pendingHandoffs()`. An
    /// entry holds an accepted descriptor until an index adopts it.
    handoffs: []ClientHandoff = &.{},
    /// The dial table, one entry per `cfg.compensator_dials`. An entry owns the
    /// socket from `CompensationRequest` until the link or the failure slot is
    /// posted.
    dials: []CompDial = &.{},
    round_robin: u16 = 0,
    draining: bool = false,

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
const PeerHandshake = struct {
    const Self = @This();

    /// `free` is the only state a table slot rests in between connections;
    /// `done` is a connection on its way out, held until its completions land.
    const State = enum { free, reading, replying, posting, done };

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
    fn settled(self: *const Self) bool {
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
const ClientHandoff = struct {
    const Self = @This();

    const State = enum { free, greeting, replying, posting, done };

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
const CompDial = struct {
    const Self = @This();

    /// `free` is the only resting state. `connecting`, `greeting`,
    /// `reading_prefix` and `reading_body` are the four steps of one dial;
    /// `posting` owns the slot that reports the outcome; `done` is a dial on its
    /// way out.
    const State = enum { free, connecting, greeting, reading_prefix, reading_body, posting, done };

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
    // entries, allocated once, released only once the loop is gone.
    const handoffs = ctrl.allocator.alloc(ClientHandoff, ctrl.cfg.pendingHandoffs()) catch |err| {
        ctx.log.err("could not allocate the client handoff table", .{ .err = @errorName(err) });
        std.process.exit(1);
    };
    for (handoffs) |*entry| entry.* = .{};
    ctx.handoffs = handoffs;
    defer ctrl.allocator.free(handoffs);

    // The dial table is the front's compensation budget: one entry per
    // `compensator_dials`, allocated once and released only once the loop is
    // gone.
    const dial_count = @max(ctx.ctrl.cfg.compensator_dials, 1);
    const dials = ctrl.allocator.alloc(CompDial, dial_count) catch |err| {
        ctx.log.err("could not allocate the compensator dial table", .{ .err = @errorName(err) });
        std.process.exit(1);
    };
    for (dials) |*entry| entry.* = .{};
    ctx.dials = dials;
    defer ctrl.allocator.free(dials);

    ctx.log.info("front started", .{ .ring_idx = front.ring_idx });

    // The handshake table exists exactly when the peer listener does. Its
    // buffers and specs live until every completion armed against them has
    // been consumed, which the loop below guarantees before `run` returns.
    if (ctrl.cfg.cluster) |cluster| {
        const handshakes = ctrl.allocator.alloc(PeerHandshake, cluster.handshake_slots) catch |err| {
            ctx.log.err("could not allocate the peer handshake table", .{ .err = @errorName(err) });
            std.process.exit(1);
        };
        for (handshakes) |*entry| entry.* = .{};
        ctx.handshakes = handshakes;
    }
    defer if (ctx.handshakes.len != 0) ctrl.allocator.free(ctx.handshakes);

    while (true) {
        while (ctx.ring.ring.popCQE()) |cqe| handleCqe(&ctx, cqe);
        // A refused cancel or a refused hand-over post never parks: its SQ has
        // room again once the poller drains it, and nothing else may wake us.
        requestHandshakeCancels(&ctx);
        requestDialCancels(&ctx);
        // The front reports on its own account: the children report to the
        // process directly, so the handshake cancellations are the only thing
        // it still waits for.
        if (readyToReport(&ctx)) {
            reportDone(&ctx);
            return;
        }
        if (!ctx.draining) {
            retryPosts(&ctx);
            retryHandoffs(&ctx);
            retryDialPosts(&ctx);
        }
        if (hasPendingPost(&ctx) or hasPendingHandoff(&ctx) or hasUnsentCancel(&ctx) or
            hasPendingDialPost(&ctx) or hasUnsentDialCancel(&ctx))
        {
            std.atomic.spinLoopHint();
            continue;
        }
        ctx.ring.ring.park();
    }
}

/// Handles one completion of this front's ring.
fn handleCqe(ctx: *Ctx, cqe: zigring.CQE) void {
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
        // Soft and hard are one action for the front: it refuses new work and
        // reports. `res` is read by the indexes, which stop differently; a
        // repeated demand is cut by `ctx.draining`.
        beginShutdown(ctx);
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

fn classifyGreet(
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
fn onGreetComplete(ctx: *Ctx, entry_idx: u32) void {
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
            // The accept gate is read before the entry posts: refusing here is
            // cheaper than handing a socket to an index that would close it.
            if (!ctx.ctrl.accepts(route.index_idx)) {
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

fn handleReplySend(ctx: *Ctx, task_idx: u64, entry_idx: u32, cqe: zigring.CQE) void {
    ctx.ring.slots.del(task_idx);
    const entry = handshakeEntry(ctx, entry_idx) orelse return;
    if (entry.reply_idx != task_idx) return;
    entry.reply_idx = null;

    if (cqe.res != cluster_transport.REPLY_LEN) {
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
    if (ctx.draining) {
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
fn beginClientGreet(ctx: *Ctx, accepted: *res_handle.SocketHandle) void {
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

fn findFreeHandoff(handoffs: []const ClientHandoff) ?u32 {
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
fn chooseClientIndex(ctx: *Ctx, excluded: client_protocol.IndexSet) IndexChoice {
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
        if (!ctx.ctrl.accepts(candidate)) continue;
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
    if (ctx.draining) {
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
fn claimHandoffSlot(ctrl: *resources.Controller, entry: *ClientHandoff) bool {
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
fn postDefers(err: anyerror) bool {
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

fn closeHandoffsForShutdown(ctx: *Ctx) void {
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
fn startDial(ctx: *Ctx, request: @FieldType(cross_task.CrossTask, "CompensationRequest")) void {
    if (ctx.draining) {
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
    if (ctx.draining) {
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
fn closeDialsForShutdown(ctx: *Ctx) void {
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

/// Drops a handshake the front cannot finish before it stops. A reply already
/// in flight keeps the descriptor until its own completion closes it; closing
/// the number underneath the send would risk closing a reused descriptor.
fn closeForShutdown(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handshakes[entry_idx];
    if (entry.state == .free or entry.state == .done) {
        cancelRead(ctx, entry);
        cancelDeadline(ctx, entry);
        maybeRelease(ctx, entry_idx);
        return;
    }
    if (entry.state == .replying and entry.reply_idx != null) {
        cancelRead(ctx, entry);
        cancelDeadline(ctx, entry);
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
    }
}

fn hasUnsentCancel(ctx: *const Ctx) bool {
    for (ctx.handshakes) |entry| {
        if (entry.read_cancel_requested and !entry.read_cancel_sent and entry.read_idx != null) return true;
        if (entry.deadline_cancel_requested and !entry.deadline_cancel_sent and entry.deadline_idx != null) return true;
    }
    return false;
}

fn handshakesQuiescent(ctx: *const Ctx) bool {
    for (ctx.handshakes) |entry| {
        if (entry.state != .free) return false;
    }
    return true;
}

/// Whether the front may report its own stop.
///
/// Nothing here waits for a child: every index reports to the process on its
/// own account, so only the tables this front owns keep the report back. Each
/// entry of them returns to `free` only once every completion it armed has
/// landed, which is why the three are asked together.
fn readyToReport(ctx: *const Ctx) bool {
    return ctx.draining and handshakesQuiescent(ctx) and handoffsQuiescent(ctx) and dialsQuiescent(ctx);
}

fn beginShutdown(ctx: *Ctx) void {
    if (ctx.draining) return;
    ctx.draining = true;
    ctx.log.info("front shutdown started", .{ .ring_idx = ctx.front().ring_idx });

    // 1. Cancel the multishot accepts.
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

    // 1b. Cancel the peer accept arm the same way. Its completions are matched
    // by their own task index, so the two cancels never collide.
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

    // 1c. Stop posting peer hand-overs and retire the connections this front
    // still owns. Their reads and deadlines are cancelled and the entries stay
    // reserved until those completions land.
    var handshake_idx: u32 = 0;
    while (handshake_idx < ctx.handshakes.len) : (handshake_idx += 1) {
        closeForShutdown(ctx, handshake_idx);
    }

    // 1d. No client hand-over starts or completes from here on: the entries
    // give their slots back and close the descriptors no index will adopt.
    closeHandoffsForShutdown(ctx);

    // 1e. The dials are local to this front too: their descriptors are closed
    // and no link or failure slot is posted, because the indexes are draining.
    closeDialsForShutdown(ctx);

    // 2. Session creation stops: nothing is routed from now on. Operations and
    // pulses still pass, and the skeleton has neither. The indexes are told to
    // drain by the process' own demand, not by this front, and the escalation
    // to the hard demand belongs to the process' clock, not this loop.
}

/// Starts the direct greeting of a freshly accepted connection (§4.1). The
/// index is chosen later, once the greeting's exclusion list is known: the
/// front is the only side that still holds the descriptor, so it is the only
/// side that can route the socket at all.
fn routeAccepted(ctx: *Ctx, accepted: *res_handle.SocketHandle) void {
    beginClientGreet(ctx, accepted);
}

fn reportDone(ctx: *Ctx) void {
    while (true) {
        if (ctx.ring.ring.pushMsgRingFd(ctx.ctrl.init_ring.ring.fd, messages.ShutdownDoneIdx, ctx.front().ring_idx, .{})) |_| {
            // The loop ends right here, so the report has to leave the SQ on
            // its own: the accept cancellations still in flight would
            // otherwise die with the thread, taking the report with them.
            ctx.ring.submitPending();
            return;
        } else |err| switch (err) {
            error.RingFull => std.atomic.spinLoopHint(),
        }
    }
}

test "the front role carries only its ring index" {
    const role: resources.Role = .{ .front = .{ .ring_idx = 0 } };
    try std.testing.expectEqual(@as(u16, 0), role.front.ring_idx);
    try std.testing.expectEqual(@as(u16, 0), role.ringIdx());
    try std.testing.expectEqualStrings("front", role.name());
}

test "the greet checks run version, ring geometry, host and index in that order" {
    const exponent: u8 = 12;

    // A foreign version makes the rest of the layout unknown, so it wins even
    // when the host and index are also illegal.
    try std.testing.expectEqual(cluster_transport.Verdict.version_mismatch, switch (classifyGreet(
        .{ .version = cluster_transport.VERSION + 1, .host_idx = 9, .index_idx = 9, .ring_ops_exponent = 4, .compensators_digest = @splat(0) },
        2,
        0,
        4,
        exponent,
    )) {
        .reject => |verdict| verdict,
        .route => return error.TestUnexpectedResult,
    });

    // A foreign ring geometry is refused before the link exists.
    try std.testing.expectEqual(cluster_transport.Verdict.ring_ops_mismatch, switch (classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 0, .ring_ops_exponent = exponent + 1, .compensators_digest = @splat(0) },
        2,
        0,
        4,
        exponent,
    )) {
        .reject => |verdict| verdict,
        .route => return error.TestUnexpectedResult,
    });

    // `host_idx >= hosts` and the own host are both invalid hosts.
    try std.testing.expectEqual(cluster_transport.Verdict.invalid_host, switch (classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 2, .index_idx = 0, .ring_ops_exponent = exponent, .compensators_digest = @splat(0) },
        2,
        0,
        4,
        exponent,
    )) {
        .reject => |verdict| verdict,
        .route => return error.TestUnexpectedResult,
    });
    try std.testing.expectEqual(cluster_transport.Verdict.invalid_host, switch (classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 0, .ring_ops_exponent = exponent, .compensators_digest = @splat(0) },
        2,
        1,
        4,
        exponent,
    )) {
        .reject => |verdict| verdict,
        .route => return error.TestUnexpectedResult,
    });

    // A host that names no target ring is the front's `unknown_index`.
    try std.testing.expectEqual(cluster_transport.Verdict.unknown_index, switch (classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 4, .ring_ops_exponent = exponent, .compensators_digest = @splat(0) },
        2,
        0,
        4,
        exponent,
    )) {
        .reject => |verdict| verdict,
        .route => return error.TestUnexpectedResult,
    });

    const route = switch (classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 3, .ring_ops_exponent = exponent, .compensators_digest = @splat(0) },
        2,
        0,
        4,
        exponent,
    )) {
        .route => |route| route,
        .reject => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(u8, 1), route.host_idx);
    try std.testing.expectEqual(@as(u16, 3), route.index_idx);
    try std.testing.expectEqual(exponent, route.ring_ops_exponent);
}

test "a peer greet for a closed index is rejected with not_accepting" {
    var fx: HandoffFixture = undefined;
    try fx.initWithHosts(2);
    defer fx.deinit();
    // Ring 0 is the front's own; the index rings are never reached here.
    try fx.openRings(1);

    var handshakes: [1]PeerHandshake = .{.{ .state = .reading }};
    var ctx = fx.postingCtx(&.{});
    ctx.handshakes = &handshakes;

    const pair = try socketPair();
    handshakes[0].fd = fx.ctrl.adoptSocket(pair[0]);
    var peer = fx.ctrl.adoptSocket(pair[1]);
    defer fx.ctrl.closeSocket(&peer);

    cluster_transport.encodeGreet(.{
        .version = cluster_transport.VERSION,
        .host_idx = 1,
        .index_idx = 1,
        .ring_ops_exponent = fx.cfg.ring_ops_exponent,
        .compensators_digest = fx.ctrl.compensators_digest,
    }, &handshakes[0].greet);

    // Index 1 never reported `INITIALIZED`, so its gate is closed: the
    // candidate is answered with the reject instead of being handed over.
    try std.testing.expect(!fx.ctrl.accepts(1));
    onGreetComplete(&ctx, 0);

    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try posix.read(fx.ctrl.borrowSocket(&peer), &reply_bytes);
    try std.testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);
    const reply = try cluster_transport.decodeReply(&reply_bytes);
    try std.testing.expectEqual(cluster_transport.Verdict.not_accepting, reply.verdict);

    // The gate is read before anything else the route branch does: the entry
    // never learnt which host it came from and never posted.
    try std.testing.expectEqual(PeerHandshake.State.replying, handshakes[0].state);
    try std.testing.expectEqual(@as(u8, 0), handshakes[0].host_idx);
    try std.testing.expectEqual(@as(?u32, null), handshakes[0].post_slot);

    // The reply's completion closes the number and settles the entry.
    const reply_idx = handshakes[0].reply_idx.?;
    const cqe = cqeBefore(&fx.ctrl.rings[0].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.RejectCqeTimeout;
    try std.testing.expectEqual(cluster_transport.REPLY_LEN, cqe.res);
    handleReplySend(&ctx, reply_idx, 0, cqe);
    try std.testing.expectEqual(PeerHandshake.State.free, handshakes[0].state);
    try std.testing.expect(!handshakes[0].fd.isHeld());
}

test "a peer greet from another registry is refused" {
    var fx: HandoffFixture = undefined;
    try fx.initWithHosts(2);
    defer fx.deinit();
    try fx.openRings(1);

    var handshakes: [1]PeerHandshake = .{.{ .state = .reading }};
    var ctx = fx.postingCtx(&.{});
    ctx.handshakes = &handshakes;

    const pair = try socketPair();
    handshakes[0].fd = fx.ctrl.adoptSocket(pair[0]);
    var peer = fx.ctrl.adoptSocket(pair[1]);
    defer fx.ctrl.closeSocket(&peer);

    // Everything else is legal; only the registry digest differs, and a peer
    // deriving different `compensator_id`s could not be compensated for the
    // sessions this side creates.
    var digest = fx.ctrl.compensators_digest;
    digest[0] +%= 1;
    cluster_transport.encodeGreet(.{
        .version = cluster_transport.VERSION,
        .host_idx = 1,
        .index_idx = 0,
        .ring_ops_exponent = fx.cfg.ring_ops_exponent,
        .compensators_digest = digest,
    }, &handshakes[0].greet);

    onGreetComplete(&ctx, 0);

    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try posix.read(fx.ctrl.borrowSocket(&peer), &reply_bytes);
    try std.testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);
    const reply = try cluster_transport.decodeReply(&reply_bytes);
    try std.testing.expectEqual(cluster_transport.Verdict.compensators_mismatch, reply.verdict);

    // The candidate was never handed to an index.
    try std.testing.expectEqual(PeerHandshake.State.replying, handshakes[0].state);
    try std.testing.expectEqual(@as(?u32, null), handshakes[0].post_slot);

    const reply_idx = handshakes[0].reply_idx.?;
    const cqe = cqeBefore(&fx.ctrl.rings[0].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.RejectCqeTimeout;
    handleReplySend(&ctx, reply_idx, 0, cqe);
    try std.testing.expectEqual(PeerHandshake.State.free, handshakes[0].state);
}

test "reply rejects a mismatched ring exponent" {
    const local: u8 = 12;

    // The acceptor's verdict for a peer of another geometry is carried in the
    // reply, so the dialer reads it as an ordinary reject.
    const route = classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 0, .ring_ops_exponent = 8, .compensators_digest = @splat(0) },
        2,
        0,
        4,
        local,
    );
    const verdict = switch (route) {
        .reject => |v| v,
        .route => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(cluster_transport.Verdict.ring_ops_mismatch, verdict);

    var bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = 0,
        .index_idx = 0xFFFF,
        .ring_ops_exponent = local,
        .verdict = verdict,
        .compensators_digest = @splat(0),
    }, &bytes);
    const reply = try cluster_transport.decodeReply(&bytes);
    try std.testing.expectEqual(verdict, reply.verdict);
    try std.testing.expectEqual(local, reply.ring_ops_exponent);
}

test "a handshake entry is settled only after its completions land" {
    var entry = PeerHandshake{ .state = .done };
    try std.testing.expect(entry.settled());

    // A read still in flight keeps the slot reserved for its CQE.
    entry.read_idx = 7;
    entry.state = .done;
    try std.testing.expect(!entry.settled());
    entry.read_idx = null;
    try std.testing.expect(entry.settled());

    // An unposted hand-over still owns both its descriptor and its slot.
    entry.state = .posting;
    entry.fd = res_handle.adopt(3);
    entry.post_slot = 4;
    try std.testing.expect(!entry.settled());
}
/// The controller, the logger and the socket pairs a hand-off test needs: real
/// shared arrays and a real slot pool, no threads.
const HandoffFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    log: *resources.LoggerStuff = undefined,
    /// Peer ends of the pairs the tests watch for end-of-stream.
    peers: [4]res_handle.SocketHandle = @splat(.{}),
    peers_len: usize = 0,
    /// How many of the controller's rings `openRings` initialized. They are
    /// torn down before the controller, as a thread's own ring is.
    rings_open: u16 = 0,
    fn init(self: *HandoffFixture) !void {
        try self.initWithHosts(1);
    }

    /// The same fixture over a replication group of `hosts` nodes: `2` makes a
    /// greet that names a peer routable, while the default single-host WAL
    /// keeps every host but the own one out.
    fn initWithHosts(self: *HandoffFixture, hosts: u32) !void {
        try self.initWith(hosts, .{}, 5);
    }

    /// The same fixture with a compensator registry and a chosen handshake
    /// deadline; the dial table reads both from the config.
    fn initWith(
        self: *HandoffFixture,
        hosts: u32,
        compensators: config.Compensators,
        handshake_timeout_secs: i64,
    ) !void {
        self.peers = @splat(.{});
        self.peers_len = 0;
        self.rings_open = 0;
        self.cfg.indexes = 2;
        self.cfg.elephants = 1;
        self.cfg.host_index = 0;
        self.cfg.queue_depth = 64;
        self.cfg.cross_task_slots = 8;
        self.cfg.sqpoll_threads = 1;
        self.cfg.wal = .{ .shmem = .{ .shm = "shm", .dir = "wal", .hosts = hosts } };
        self.cfg.cluster = null;
        self.cfg.snapshots = .{};
        self.cfg.compensators = compensators;
        self.cfg.ring_slots_capacity = 4096;
        self.cfg.client_handshake_timeout = config.seconds(handshake_timeout_secs);
        self.cfg.shard_ping_timeout = config.seconds(10);
        self.cfg.shard_pulse_timeout = config.milliseconds(4000);
        self.cfg.compensator_dials = 8;
        self.cfg.max_client_conns = 4;
        self.cfg.accept_backlog = 8;
        self.cfg.pending_handoffs = 4;
        self.cfg.logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        };
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        try self.ctrl.initHandshakeBufs();
        self.log = try self.ctrl.getInitLogger();
    }

    fn deinit(self: *HandoffFixture) void {
        for (self.peers[0..self.peers_len]) |*peer| self.ctrl.closeSocket(peer);
        self.ctrl.releaseLogger(self.log);
        while (self.rings_open > 0) {
            self.rings_open -= 1;
            self.ctrl.rings[self.rings_open].deinit();
        }
        self.ctrl.deinit();
    }

    /// Initializes the rings a posting test needs: ring 0 is the front's, the
    /// rest stand in for the index rings a hand-over addresses.
    fn openRings(self: *HandoffFixture, subjects: u16) !void {
        while (self.rings_open < subjects) {
            try self.ctrl.initRing(self.rings_open, 1);
            self.rings_open += 1;
        }
    }

    /// A connected pair: the returned handle is the front's end, the peer end
    /// stays with the fixture so the test can see the close.
    fn connect(self: *HandoffFixture) !res_handle.SocketHandle {
        const fds = try socketPair();
        self.peers[self.peers_len] = self.ctrl.adoptSocket(fds[1]);
        self.peers_len += 1;
        return self.ctrl.adoptSocket(fds[0]);
    }

    fn peerEnd(self: *HandoffFixture, idx: usize) *res_handle.SocketHandle {
        return &self.peers[idx];
    }

    /// Opens every index's accept gate, as `runThread` does before the index
    /// reports `INITIALIZED`.
    fn openGates(self: *HandoffFixture) void {
        var k: u16 = 0;
        while (k < self.cfg.indexes) : (k += 1) self.ctrl.setAccepting(k, true);
    }

    /// A front context over `handoffs`. The ring is left unset: every path the
    /// tests take stops before the io_uring step.
    fn ctx(self: *HandoffFixture, handoffs: []ClientHandoff) Ctx {
        return .{
            .ctrl = &self.ctrl,
            .role = .{ .front = .{ .ring_idx = 0 } },
            .ring = undefined,
            .log = &self.log.logger,
            .handoffs = handoffs,
        };
    }

    /// A front context over `handoffs` on a real ring, for the paths that
    /// submit to io_uring.
    fn postingCtx(self: *HandoffFixture, handoffs: []ClientHandoff) Ctx {
        return .{
            .ctrl = &self.ctrl,
            .role = .{ .front = .{ .ring_idx = 0 } },
            .ring = &self.ctrl.rings[0],
            .log = &self.log.logger,
            .handoffs = handoffs,
        };
    }

    /// A front context over `dials` on a real ring: every dial path submits to
    /// io_uring, so there is no ring-less variant.
    fn dialCtx(self: *HandoffFixture, dials: []CompDial) Ctx {
        return .{
            .ctrl = &self.ctrl,
            .role = .{ .front = .{ .ring_idx = 0 } },
            .ring = &self.ctrl.rings[0],
            .log = &self.log.logger,
            .dials = dials,
        };
    }
};

fn socketPair() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    const res = std.os.linux.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (std.os.linux.errno(res) != .SUCCESS) return error.SocketPairFailed;
    return fds;
}

/// Spins until `ring` yields one completion or the deadline passes.
fn cqeBefore(ring: *zigring.Ring, deadline_ns: u64) ?zigring.CQE {
    while (zigring.monotonicNs() < deadline_ns) {
        if (ring.popCQE()) |cqe| return cqe;
        std.atomic.spinLoopHint();
    }
    return null;
}

/// The direct greeting a test client sends: the version, no exclusions, one
/// optional name and the client's own two timeouts.
fn encodeClientGreet(storage: []u8, name: []const u8, ping: u64, pulse: u64) ![]const u8 {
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
fn runClientGreet(ctx: *Ctx, peer: posix.fd_t, greet: []const u8, deadline_ns: u64) !GreetRun {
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

test "a handoff retries after a full cross-task pool" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    // Every slot is out, so the payload cannot be written yet.
    var held: [8]u32 = undefined;
    for (&held) |*slot| slot.* = try fx.ctrl.cross_slots.acquire();

    var entry = ClientHandoff{ .state = .posting, .index_idx = 1 };
    entry.fd = try fx.connect();
    defer {
        if (entry.post_slot) |slot| fx.ctrl.cross_slots.release(slot);
        fx.ctrl.closeSocket(&entry.fd);
    }

    try std.testing.expect(!claimHandoffSlot(&fx.ctrl, &entry));
    try std.testing.expectEqual(ClientHandoff.State.posting, entry.state);
    try std.testing.expectEqual(@as(?u32, null), entry.post_slot);
    try std.testing.expect(entry.fd.isHeld());
    try std.testing.expectEqual(@as(usize, 0), fx.ctrl.cross_slots.freeCount());

    // One release later the next pass claims the slot: that is the retry.
    fx.ctrl.cross_slots.release(held[0]);
    try std.testing.expect(claimHandoffSlot(&fx.ctrl, &entry));
    try std.testing.expectEqual(@as(?u32, held[0]), entry.post_slot);
    try std.testing.expectEqual(@as(u16, 1), fx.ctrl.cross_slots.at(held[0]).ClientLink.index_idx);
}

test "a handoff keeps its slot while the ring refuses" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    // The SQ window and the pool are the two deferrals; a dead descriptor is
    // not one of them.
    try std.testing.expect(postDefers(error.RingFull));
    try std.testing.expect(postDefers(error.CrossTaskFull));
    try std.testing.expect(!postDefers(error.RingClosed));

    var entry = ClientHandoff{ .state = .posting, .index_idx = 1 };
    entry.fd = try fx.connect();
    defer {
        if (entry.post_slot) |slot| fx.ctrl.cross_slots.release(slot);
        fx.ctrl.closeSocket(&entry.fd);
    }
    try std.testing.expect(claimHandoffSlot(&fx.ctrl, &entry));
    const slot = entry.post_slot.?;

    // A deferral returns from `tryHandoff` before anything is released, so the
    // payload, the slot and the descriptor all stay with the entry.
    try std.testing.expectEqual(@as(?u32, slot), entry.post_slot);
    try std.testing.expectEqual(ClientHandoff.State.posting, entry.state);
    try std.testing.expect(entry.fd.isHeld());
    const payload = fx.ctrl.cross_slots.at(slot).ClientLink;
    try std.testing.expectEqual(@as(posix.fd_t, entry.fd.fd), payload.fd);
    try std.testing.expectEqual(@as(u16, 1), payload.index_idx);
}

test "an exhausted handoff table refuses the connection" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    var table: [2]ClientHandoff = @splat(.{ .state = .greeting });
    var ctx = fx.ctx(&table);

    var accepted = try fx.connect();
    beginClientGreet(&ctx, &accepted);

    // Nothing was queued: the front keeps no backlog of its own.
    try std.testing.expect(!accepted.isHeld());
    try std.testing.expectEqual(@as(?u32, null), findFreeHandoff(&table));

    // The number really went away: the peer reads end of stream.
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(0).fd, &byte));
}

test "a shutdown closes every pending handoff" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    var table: [3]ClientHandoff = @splat(.{});
    var ctx = fx.ctx(&table);

    // One entry with a claimed slot, one still waiting for the pool, one free.
    table[0] = .{ .state = .posting, .index_idx = 0 };
    table[0].fd = try fx.connect();
    try std.testing.expect(claimHandoffSlot(&fx.ctrl, &table[0]));
    table[1] = .{ .state = .posting, .index_idx = 1 };
    table[1].fd = try fx.connect();

    closeHandoffsForShutdown(&ctx);

    for (table) |entry| {
        try std.testing.expectEqual(ClientHandoff.State.free, entry.state);
        try std.testing.expect(!entry.fd.isHeld());
        try std.testing.expectEqual(@as(?u32, null), entry.post_slot);
    }
    // The claimed slot went back to the pool with its entry.
    try std.testing.expectEqual(@as(usize, 8), fx.ctrl.cross_slots.freeCount());

    // Both descriptors are closed, not left to the process exit.
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(0).fd, &byte));
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(1).fd, &byte));
}
test "the front stops without waiting for its indexes" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    var table: [1]ClientHandoff = @splat(.{});
    var ctx = fx.ctx(&table);

    // A front that was not asked to stop reports nothing.
    try std.testing.expect(!readyToReport(&ctx));

    // Once the drain starts the front reports on its own account: this fixture
    // never hears from either index, and there is no per-index bookkeeping
    // left to consult.
    ctx.draining = true;
    try std.testing.expect(readyToReport(&ctx));

    // Its own handshake cancellations still hold the report back.
    var entries: [1]PeerHandshake = .{.{ .state = .reading }};
    ctx.handshakes = &entries;
    try std.testing.expect(!readyToReport(&ctx));
    entries[0] = .{ .state = .free };
    try std.testing.expect(readyToReport(&ctx));
}

test "the gate skips an index that does not accept" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    // Index 0 is closed, index 1 accepts: the round robin skips the first and
    // leaves the cursor after the index it picked.
    fx.ctrl.setAccepting(1, true);
    var table: [2]ClientHandoff = @splat(.{});
    var ctx = fx.ctx(&table);
    try std.testing.expectEqual(@as(u16, 0), ctx.round_robin);

    const first = chooseClientIndex(&ctx, .{});
    try std.testing.expectEqual(@as(u16, 1), first.index);
    try std.testing.expectEqual(@as(u16, 0), ctx.round_robin);

    // The cursor did not move past the closed index, so once index 0 opens it
    // takes the next connection: a closed index never keeps its share away.
    fx.ctrl.setAccepting(0, true);
    const second = chooseClientIndex(&ctx, .{});
    try std.testing.expectEqual(@as(u16, 0), second.index);
    try std.testing.expectEqual(@as(u16, 1), ctx.round_robin);

    // An excluded index is never picked, even when it is the cursor's turn.
    var excluded_storage: [4]u8 = undefined;
    const excluded = try client_protocol.IndexSet.fromValues(&excluded_storage, &.{0});
    const third = chooseClientIndex(&ctx, excluded);
    try std.testing.expectEqual(@as(u16, 1), third.index);

    // Every index excluded is its own refusal, distinct from a closed gate.
    const all = try client_protocol.IndexSet.fromValues(&excluded_storage, &.{ 0, 1 });
    switch (chooseClientIndex(&ctx, all)) {
        .refused => |code| try std.testing.expectEqual(client_protocol.Code.no_index_available, code),
        .index => return error.UnexpectedIndex,
    }
}

test "nobody accepting answers not accepting" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    // Every gate is still closed: no index has reported `INITIALIZED`.
    var table: [2]ClientHandoff = @splat(.{});
    var ctx = fx.ctx(&table);

    switch (chooseClientIndex(&ctx, .{})) {
        .refused => |code| try std.testing.expectEqual(client_protocol.Code.not_accepting, code),
        .index => return error.UnexpectedIndex,
    }

    // A draining front refuses the same way, whatever the gates say.
    fx.openGates();
    ctx.draining = true;
    switch (chooseClientIndex(&ctx, .{})) {
        .refused => |code| try std.testing.expectEqual(client_protocol.Code.not_accepting, code),
        .index => return error.UnexpectedIndex,
    }
}

test "an accepted client is greeted and posted to its index ring" {
    var fx: HandoffFixture = undefined;
    try fx.initWith(1, config.Compensators.marker, 5);
    defer fx.deinit();
    // Ring 0 is the front's; rings 1 and 2 stand in for the two indexes.
    try fx.openRings(3);
    fx.openGates();

    var table: [2]ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    const handed = fx.ctrl.borrowSocket(&accepted);
    const free_before = fx.ctrl.cross_slots.freeCount();
    routeAccepted(&ctx, &accepted);

    var greet_storage: [64]u8 = undefined;
    const greet = try encodeClientGreet(&greet_storage, "marker", 4, 1800);
    var greeting = try runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
    const slot = greeting.slot orelse return error.HandoffPostTimeout;

    // The answer names the chosen index, the total count and the shard's
    // timeouts; the client checks the predicates against them itself.
    const decoded = try client_protocol.decode(greeting.body[0..greeting.len]);
    try std.testing.expectEqual(client_protocol.Op.handshake_result, decoded.op);
    const result = switch (decoded.args) {
        .handshake_result => |value| value,
        else => return error.UnexpectedAnswer,
    };
    try std.testing.expectEqual(@as(?client_protocol.CommitError, null), result.err);
    try std.testing.expectEqual(@as(u16, 0), result.index_id);
    try std.testing.expectEqual(@as(u16, 2), result.num_indexes);
    try std.testing.expectEqual(@as(u64, 10), result.shard_ping_timeout_s);
    try std.testing.expectEqual(@as(u64, 4000), result.shard_pulse_timeout_ms);

    // The front kept nothing: not the descriptor, not the table entry, not a
    // second reference to the slot the payload sits in.
    try std.testing.expectEqual(@as(u16, 1), ctx.round_robin);
    try std.testing.expect(!accepted.isHeld());
    try std.testing.expectEqual(ClientHandoff.State.free, table[0].state);
    try std.testing.expectEqual(free_before - 1, fx.ctrl.cross_slots.freeCount());

    // The post went to the ring `1 + index_idx` names, carrying the name and
    // the winning timeouts.
    const link = fx.ctrl.cross_slots.at(slot).ClientLink;
    try std.testing.expectEqual(@as(posix.fd_t, handed), link.fd);
    try std.testing.expectEqual(@as(u16, 0), link.index_idx);
    try std.testing.expectEqual(@as(u16, 1), link.compensator_id);
    try std.testing.expectEqual(@as(u16, 4), link.ping_timeout_s);
    try std.testing.expectEqual(@as(u16, 1800), link.pulse_refresh_ms);

    // Stand in for the receiver: release the slot, then close the adopted
    // number.
    fx.ctrl.cross_slots.release(slot);
    var adopted = fx.ctrl.adoptSocket(link.fd);
    fx.ctrl.closeSocket(&adopted);
}

test "the front never touches a descriptor after the handover" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(3);
    fx.openGates();

    var table: [1]ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    const handed = fx.ctrl.borrowSocket(&accepted);
    routeAccepted(&ctx, &accepted);

    var greet_storage: [64]u8 = undefined;
    const greet = try encodeClientGreet(&greet_storage, "", 4, 1800);
    const greeting = try runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
    const slot = greeting.slot orelse return error.HandoffPostTimeout;
    try std.testing.expect(!accepted.isHeld());

    // A shutdown pass over the table must not close a number the index now
    // owns: no entry names it, so nothing is released.
    closeHandoffsForShutdown(&ctx);
    try std.testing.expectEqual(ClientHandoff.State.free, table[0].state);

    // Both ends are still live: the peer writes, the handed-over number reads.
    const byte = [1]u8{'x'};
    try res_handle.writeAll(fx.peerEnd(0).fd, &byte);
    var got: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try posix.read(handed, &got));
    try std.testing.expectEqual(@as(u8, 'x'), got[0]);

    // Only the receiver releases the slot; the test stands in for it, then
    // closes the number the index owns.
    fx.ctrl.cross_slots.release(slot);
    var adopted = fx.ctrl.adoptSocket(handed);
    fx.ctrl.closeSocket(&adopted);
}

test "a greeting with a wrong version is refused and the socket closed" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(2);
    fx.openGates();

    var table: [1]ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    routeAccepted(&ctx, &accepted);
    var greet_storage: [64]u8 = undefined;
    const greet_len = try client_protocol.encodeFrame(&greet_storage, .handshake, .{ .handshake = .{
        .version = client_protocol.VERSION + 1,
        .client_ping_timeout_s = 4,
        .client_pulse_refresh_ms = 1800,
    } });
    const greet = greet_storage[0..greet_len];

    const greeting = try runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
    try std.testing.expectEqual(@as(?u32, null), greeting.slot);
    const decoded = try client_protocol.decode(greeting.body[0..greeting.len]);
    const result = switch (decoded.args) {
        .handshake_result => |value| value,
        else => return error.UnexpectedAnswer,
    };
    const refusal = result.err orelse return error.ExpectedRefusal;
    try std.testing.expectEqual(@backingInt(client_protocol.Code.version_mismatch), refusal.code);

    // The front closed the number it had accepted.
    try std.testing.expect(!accepted.isHeld());
    try std.testing.expectEqual(ClientHandoff.State.free, table[0].state);

    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(0).fd, &byte));
}

test "an unknown name is an unsupported compensator" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(2);
    fx.openGates();

    var table: [1]ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    routeAccepted(&ctx, &accepted);
    var greet_storage: [64]u8 = undefined;
    const greet = try encodeClientGreet(&greet_storage, "another", 4, 1800);

    const greeting = try runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
    try std.testing.expectEqual(@as(?u32, null), greeting.slot);
    const decoded = try client_protocol.decode(greeting.body[0..greeting.len]);
    const result = switch (decoded.args) {
        .handshake_result => |value| value,
        else => return error.UnexpectedAnswer,
    };
    const refusal = result.err orelse return error.ExpectedRefusal;
    try std.testing.expectEqual(@backingInt(client_protocol.Code.unsupported_compensator), refusal.code);
}

test "the ping and pulse predicates are strict" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(2);
    fx.openGates();

    var table: [1]ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // Ten seconds of shard ping pass 4 and refuse 5; four seconds of shard
    // pulse pass 1800 ms and refuse 2000 ms.
    var accepted = try fx.connect();
    routeAccepted(&ctx, &accepted);
    var greet_storage: [64]u8 = undefined;
    const greet = try encodeClientGreet(&greet_storage, "", 5, 1800);
    const greeting = try runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
    try std.testing.expectEqual(@as(?u32, null), greeting.slot);
    const decoded = try client_protocol.decode(greeting.body[0..greeting.len]);
    const result = switch (decoded.args) {
        .handshake_result => |value| value,
        else => return error.UnexpectedAnswer,
    };
    const refusal = result.err orelse return error.ExpectedRefusal;
    try std.testing.expectEqual(@backingInt(client_protocol.Code.ping_timeout_mismatch), refusal.code);
}

test "the first frame must be a handshake" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(2);
    fx.openGates();

    var table: [1]ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    routeAccepted(&ctx, &accepted);

    // A session operation before the greeting is `bad_greet`, and the socket is
    // closed after the refusal frame.
    var storage: [64]u8 = undefined;
    const len = try client_protocol.encodeFrame(&storage, .pulse, .{ .pulse = .{ .session_id = 7 } });
    const greeting = try runClientGreet(&ctx, fx.peerEnd(0).fd, storage[0..len], deadline);
    try std.testing.expectEqual(@as(?u32, null), greeting.slot);
    const decoded = try client_protocol.decode(greeting.body[0..greeting.len]);
    const result = switch (decoded.args) {
        .handshake_result => |value| value,
        else => return error.UnexpectedAnswer,
    };
    const refusal = result.err orelse return error.ExpectedRefusal;
    try std.testing.expectEqual(@backingInt(client_protocol.Code.bad_greet), refusal.code);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(0).fd, &byte));
}

test "a greeting longer than the deadline closes without a frame" {
    var fx: HandoffFixture = undefined;
    // A zero-second deadline is an immediate timer; the config validation that
    // refuses it in production is not what this path is about.
    try fx.initWith(1, .{}, 0);
    defer fx.deinit();
    try fx.openRings(2);
    fx.openGates();

    var table: [1]ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    routeAccepted(&ctx, &accepted);

    // Nothing is written: the deadline is what ends the exchange. The front
    // closes the socket and sends no refusal frame (§4.1).
    while (zigring.monotonicNs() < deadline) {
        while (ctx.ring.ring.popCQE()) |cqe| handleCqe(&ctx, cqe);
        if (table[0].state == .free) break;
        std.atomic.spinLoopHint();
    }
    try std.testing.expectEqual(ClientHandoff.State.free, table[0].state);

    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(0).fd, &byte));
}

test "a pulse interval that breaks the predicate is refused" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(2);
    fx.openGates();

    var table: [1]ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    routeAccepted(&ctx, &accepted);

    // Four seconds of shard pulse refuse 2000 ms: the predicate is strict.
    var greet_storage: [64]u8 = undefined;
    const greet = try encodeClientGreet(&greet_storage, "", 4, 2000);
    const greeting = try runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
    try std.testing.expectEqual(@as(?u32, null), greeting.slot);
    const decoded = try client_protocol.decode(greeting.body[0..greeting.len]);
    const result = switch (decoded.args) {
        .handshake_result => |value| value,
        else => return error.UnexpectedAnswer,
    };
    const refusal = result.err orelse return error.ExpectedRefusal;
    try std.testing.expectEqual(@backingInt(client_protocol.Code.pulse_timeout_mismatch), refusal.code);
}

// The compensator dial's own harness: a loopback listener stands in for one
// configured address, and the test plays the compensator on the accepted end.

/// One loopback listener whose port the kernel chose. The accepted sockets are
/// non-blocking, so the test waits on them with `poll` rather than blocking the
/// whole suite on a front that never answers.
const DialPeer = struct {
    fd: posix.fd_t,
    port: u16,

    fn open() !DialPeer {
        const raw = std.os.linux.socket(
            posix.AF.INET,
            posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            posix.IPPROTO.TCP,
        );
        if (std.os.linux.errno(raw) != .SUCCESS) return error.SocketFailed;
        const fd: posix.fd_t = @intCast(raw);
        errdefer _ = std.os.linux.close(fd);

        var addr = posix.sockaddr.in{ .family = posix.AF.INET, .port = 0, .addr = 0 };
        if (std.os.linux.errno(std.os.linux.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))) != .SUCCESS) {
            return error.BindFailed;
        }
        if (std.os.linux.errno(std.os.linux.listen(fd, 8)) != .SUCCESS) return error.ListenFailed;

        var bound: posix.sockaddr.in = undefined;
        var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
        if (std.os.linux.errno(std.os.linux.getsockname(fd, @ptrCast(&bound), &len)) != .SUCCESS) {
            return error.NameFailed;
        }
        return .{ .fd = fd, .port = std.mem.bigToNative(u16, bound.port) };
    }

    fn deinit(self: DialPeer) void {
        _ = std.os.linux.close(self.fd);
    }
};

/// A registry with one name, `grant`, over `conns`. `entry` is the caller's
/// storage: the controller borrows the name and the address list from the
/// config it is handed, so they must outlive it.
fn dialRegistry(entry: *config.Compensators.Entry, conns: []const state.NetworkAddr) config.Compensators {
    entry.* = .{
        .name = "grant",
        .conns = conns,
        .policy = .{
            .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
            .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
        },
    };
    return .{ .entries = entry[0..1] };
}

fn waitFd(fd: posix.fd_t, events: i16, deadline_ns: u64) !void {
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

fn readExact(fd: posix.fd_t, dst: []u8, deadline_ns: u64) !void {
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

fn writeExact(fd: posix.fd_t, bytes: []const u8, deadline_ns: u64) !void {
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

/// Waits for one connection on `peer`, or the deadline.
fn acceptDial(peer: DialPeer, deadline_ns: u64) !posix.fd_t {
    while (zigring.monotonicNs() < deadline_ns) {
        const rc = std.os.linux.accept4(peer.fd, null, null, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .AGAIN => try waitFd(peer.fd, posix.POLL.IN, deadline_ns),
            .INTR => {},
            else => |err| return posix.unexpectedErrno(err),
        }
    }
    return error.DialAcceptTimeout;
}

/// Proves the peer saw end-of-stream: the front closed its socket. Bytes the
/// front wrote before closing (its greeting) are drained first.
fn expectEof(fd: posix.fd_t, deadline_ns: u64) !void {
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
fn awaitDialPost(ctx: *Ctx, deadline_ns: u64) ?u32 {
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

const DialRun = struct {
    peer: posix.fd_t,
    /// The greeting body the front wrote, op byte included.
    greet: [256]u8 = undefined,
    greet_len: usize = 0,
    slot: u32 = 0,
};

/// One full dial: accept the connection, let the front send its greeting, read
/// it, answer with `reply` and wait for the post.
fn runDial(ctx: *Ctx, listener: DialPeer, reply: []const u8, deadline_ns: u64) !DialRun {
    var dial = DialRun{ .peer = try acceptDial(listener, deadline_ns) };
    errdefer _ = std.os.linux.close(dial.peer);

    // The connect completed; the front sends its greeting on that completion.
    while (ctx.dials[0].state == .connecting) {
        const cqe = cqeBefore(&ctx.ring.ring, deadline_ns) orelse return error.DialCqeTimeout;
        handleCqe(ctx, cqe);
    }

    var prefix: [client_protocol.FRAME_PREFIX]u8 = undefined;
    try readExact(dial.peer, &prefix, deadline_ns);
    const length = try client_protocol.readFramePrefix(&prefix) orelse return error.PartialGreet;
    if (length > dial.greet.len) return error.GreetTooLong;
    try readExact(dial.peer, dial.greet[0..length], deadline_ns);
    dial.greet_len = length;

    try writeExact(dial.peer, reply, deadline_ns);
    dial.slot = awaitDialPost(ctx, deadline_ns) orelse return error.DialPostTimeout;
    return dial;
}

fn encodeDialReply(storage: []u8, name: []const u8, ping: u64, pulse: u64) ![]const u8 {
    const total = try client_protocol.encodeFrame(storage, .handshake_reverse_result, .{
        .handshake_reverse_result = .{
            .compensator = name,
            .client_ping_timeout_s = ping,
            .client_pulse_refresh_ms = pulse,
        },
    });
    return storage[0..total];
}

test "a compensation request dials the requested address, not any other" {
    const first = try DialPeer.open();
    defer first.deinit();
    const second = try DialPeer.open();
    defer second.deinit();

    const conns = [_]state.NetworkAddr{
        .{ .host = "127.0.0.1", .port = first.port },
        .{ .host = "127.0.0.1", .port = second.port },
    };

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // Address one, which is the second listener.
    startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 1 });

    var reply_storage: [128]u8 = undefined;
    const reply = try encodeDialReply(&reply_storage, "grant", 4, 1800);
    var dial = try runDial(&ctx, second, reply, deadline);
    defer _ = std.os.linux.close(dial.peer);

    // The dial asked for the greeting the design's §4.2 names.
    const greet = try client_protocol.decode(dial.greet[0..dial.greet_len]);
    try std.testing.expectEqual(client_protocol.Op.handshake_reverse, greet.op);
    switch (greet.args) {
        .handshake_reverse => |reverse| {
            try std.testing.expectEqual(client_protocol.VERSION, reverse.version);
            try std.testing.expectEqualStrings("grant", reverse.compensator);
            try std.testing.expectEqual(@as(u16, 0), reverse.index_id);
            try std.testing.expectEqual(@as(u16, 2), reverse.num_indexes);
            try std.testing.expectEqual(@as(u64, 10), reverse.shard_ping_timeout_s);
            try std.testing.expectEqual(@as(u64, 4000), reverse.shard_pulse_timeout_ms);
        },
        else => return error.UnexpectedGreet,
    }

    // The other listener never saw a connection.
    try std.testing.expectError(
        error.IoTimeout,
        acceptDial(first, zigring.monotonicNs() + 50 * std.time.ns_per_ms),
    );

    // And the link names the address that was asked for.
    const link = fx.ctrl.cross_slots.at(dial.slot).CompensationLink;
    try std.testing.expectEqual(@as(u16, 1), link.compensator_id);
    try std.testing.expectEqual(@as(u16, 0), link.index_idx);

    fx.ctrl.cross_slots.release(dial.slot);
    var adopted = fx.ctrl.adoptSocket(link.fd);
    fx.ctrl.closeSocket(&adopted);
}

test "the front drops a request whose address index is out of range" {
    const only = try DialPeer.open();
    defer only.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = only.port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);

    // The name has one address, so `addr_idx = 1` names nothing.
    startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 1 });

    // No entry was taken, no descriptor opened, nothing was submitted and the
    // listener never saw a connection.
    try std.testing.expectEqual(CompDial.State.free, table[0].state);
    try std.testing.expect(!table[0].fd.isHeld());
    try std.testing.expectEqual(@as(?u64, null), table[0].op_idx);
    try std.testing.expectEqual(@as(?u64, null), table[0].deadline_idx);
    // Nothing was registered with the ring either: a fresh slot is index zero.
    const spare = try fx.ctrl.rings[0].slots.add(.idle);
    try std.testing.expectEqual(@as(u64, 0), spare);
    fx.ctrl.rings[0].slots.del(spare);
    try std.testing.expectError(
        error.IoTimeout,
        acceptDial(only, zigring.monotonicNs() + 50 * std.time.ns_per_ms),
    );
}

test "the winning timeouts travel in the link slot" {
    const peer = try DialPeer.open();
    defer peer.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = peer.port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    // The compensator's own values, not the shard's: 2*3 < 10 and 2*1500 < 4000.
    var reply_storage: [128]u8 = undefined;
    const reply = try encodeDialReply(&reply_storage, "grant", 3, 1500);
    const dial = try runDial(&ctx, peer, reply, deadline);
    defer _ = std.os.linux.close(dial.peer);

    const link = fx.ctrl.cross_slots.at(dial.slot).CompensationLink;
    try std.testing.expectEqual(@as(u16, 3), link.ping_timeout_s);
    try std.testing.expectEqual(@as(u16, 1500), link.pulse_refresh_ms);
    try std.testing.expectEqual(@as(u16, 1), link.compensator_id);

    // The hand-over is a live connection: the compensator writes, the number
    // the slot names reads.
    const byte = [1]u8{'x'};
    try writeExact(dial.peer, &byte, deadline);
    var got: [1]u8 = undefined;
    try readExact(link.fd, &got, deadline);
    try std.testing.expectEqual(@as(u8, 'x'), got[0]);

    fx.ctrl.cross_slots.release(dial.slot);
    var adopted = fx.ctrl.adoptSocket(link.fd);
    fx.ctrl.closeSocket(&adopted);
}

test "a failed dial reports a failed link and does not wait for the deadline" {
    // A port nobody listens on: take one and give it back.
    const closed = try DialPeer.open();
    const port = closed.port;
    closed.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);

    startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    // The refusal arrives at once; the deadline is five seconds out.
    const slot = awaitDialPost(&ctx, zigring.monotonicNs() + 2 * std.time.ns_per_s) orelse
        return error.DialPostTimeout;
    const failed = fx.ctrl.cross_slots.at(slot).CompensationLinkFailed;
    try std.testing.expectEqual(@as(u16, 1), failed.compensator_id);
    try std.testing.expectEqual(@as(u16, 0), failed.index_idx);
    try std.testing.expectEqual(@as(u8, 0), failed.addr_idx);

    // The entry holds no descriptor once the failure is out.
    try std.testing.expect(!table[0].fd.isHeld());
    fx.ctrl.cross_slots.release(slot);
}

test "a reverse handshake with a wrong name closes the socket and reports a failure" {
    const peer = try DialPeer.open();
    defer peer.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = peer.port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    var reply_storage: [128]u8 = undefined;
    const reply = try encodeDialReply(&reply_storage, "another", 4, 1800);
    const dial = try runDial(&ctx, peer, reply, deadline);
    defer _ = std.os.linux.close(dial.peer);

    // The refusal is a failure slot, and the socket is closed rather than kept.
    try std.testing.expect(std.meta.activeTag(fx.ctrl.cross_slots.at(dial.slot).*) == .CompensationLinkFailed);
    try expectEof(dial.peer, deadline);
    try std.testing.expect(!table[0].fd.isHeld());

    fx.ctrl.cross_slots.release(dial.slot);
}

test "a ping timeout that breaks the predicate closes the socket" {
    const peer = try DialPeer.open();
    defer peer.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = peer.port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    // 2*5 is not below the shard's 10: the predicate is strict.
    var reply_storage: [128]u8 = undefined;
    const reply = try encodeDialReply(&reply_storage, "grant", 5, 1800);
    const dial = try runDial(&ctx, peer, reply, deadline);
    defer _ = std.os.linux.close(dial.peer);

    try std.testing.expect(std.meta.activeTag(fx.ctrl.cross_slots.at(dial.slot).*) == .CompensationLinkFailed);
    try expectEof(dial.peer, deadline);

    fx.ctrl.cross_slots.release(dial.slot);
}

test "a dial that never answers is closed at the deadline" {
    const peer = try DialPeer.open();
    defer peer.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = peer.port }};

    var fx: HandoffFixture = undefined;
    // One second is the shortest `client_handshake_timeout` a `Seconds` key
    // can hold.
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, dialRegistry(&entry, &conns), 1);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    // The connection lands but no reply ever comes: the deadline is the only
    // thing that can end the dial.
    const accepted = try acceptDial(peer, deadline);
    defer _ = std.os.linux.close(accepted);

    const slot = awaitDialPost(&ctx, deadline) orelse return error.DialPostTimeout;
    try std.testing.expect(std.meta.activeTag(fx.ctrl.cross_slots.at(slot).*) == .CompensationLinkFailed);
    try expectEof(accepted, deadline);
    try std.testing.expect(!table[0].fd.isHeld());

    fx.ctrl.cross_slots.release(slot);
}

test "a partial greeting reply is reassembled from two reads" {
    const peer = try DialPeer.open();
    defer peer.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = peer.port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    var reply_storage: [128]u8 = undefined;
    const reply = try encodeDialReply(&reply_storage, "grant", 4, 1800);

    const accepted = try acceptDial(peer, deadline);
    defer _ = std.os.linux.close(accepted);
    while (ctx.dials[0].state == .connecting) {
        const cqe = cqeBefore(&ctx.ring.ring, deadline) orelse return error.DialCqeTimeout;
        handleCqe(&ctx, cqe);
    }

    // Read the greeting, then answer one byte at a time.
    var prefix: [client_protocol.FRAME_PREFIX]u8 = undefined;
    try readExact(accepted, &prefix, deadline);
    const length = try client_protocol.readFramePrefix(&prefix) orelse return error.PartialGreet;
    var body: [256]u8 = undefined;
    try readExact(accepted, body[0..length], deadline);

    try writeExact(accepted, reply[0..1], deadline);
    try writeExact(accepted, reply[1..], deadline);

    const slot = awaitDialPost(&ctx, deadline) orelse return error.DialPostTimeout;
    const link = fx.ctrl.cross_slots.at(slot).CompensationLink;
    try std.testing.expectEqual(@as(u16, 4), link.ping_timeout_s);

    fx.ctrl.cross_slots.release(slot);
    var adopted = fx.ctrl.adoptSocket(link.fd);
    fx.ctrl.closeSocket(&adopted);
}

test "a shutdown closes every pending dial" {
    const peer = try DialPeer.open();
    defer peer.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = peer.port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });
    const accepted = try acceptDial(peer, deadline);
    defer _ = std.os.linux.close(accepted);

    closeDialsForShutdown(&ctx);

    // The descriptor is closed, no slot is posted and the entry rests until
    // its own completions land.
    try std.testing.expect(!table[0].fd.isHeld());
    try std.testing.expectEqual(@as(?u32, null), table[0].post_slot);
    try std.testing.expect(table[0].state != .posting);
    try expectEof(accepted, deadline);

    // Nothing was posted to the index ring: the front dropped the dial instead.
    try std.testing.expect(fx.ctrl.rings[1].ring.popCQE() == null);
}

test "a request for an unknown name or a foreign index opens nothing" {
    const only = try DialPeer.open();
    defer only.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = only.port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);

    // `compensator_id = 0` is "no name", and the fixture declares exactly one.
    startDial(&ctx, .{ .compensator_id = 0, .index_idx = 0, .addr_idx = 0 });
    // `indexes` is two, so the second index is foreign.
    startDial(&ctx, .{ .compensator_id = 1, .index_idx = 2, .addr_idx = 0 });

    try std.testing.expectEqual(CompDial.State.free, table[0].state);
    try std.testing.expect(!table[0].fd.isHeld());
    try std.testing.expectError(
        error.IoTimeout,
        acceptDial(only, zigring.monotonicNs() + 50 * std.time.ns_per_ms),
    );
}
