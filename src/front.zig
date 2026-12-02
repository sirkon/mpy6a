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
/// `posting` owns the descriptor and, once the pool has given one, the
/// cross-task slot carrying its payload. Only a `free` entry takes a new
/// connection, so the table is also the front's accept budget.
const ClientHandoff = struct {
    const State = enum { free, posting };

    state: State = .free,
    fd: res_handle.SocketHandle = .{},
    index_idx: u16 = 0,
    post_slot: ?u32 = null,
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

    // The hand-off table is the front's accept budget: `pending_handoffs`
    // entries, allocated once, released only once the loop is gone.
    const handoffs = ctrl.allocator.alloc(ClientHandoff, ctrl.cfg.pendingHandoffs()) catch |err| {
        ctx.log.err("could not allocate the client handoff table", .{ .err = @errorName(err) });
        std.process.exit(1);
    };
    for (handoffs) |*entry| entry.* = .{};
    ctx.handoffs = handoffs;
    defer ctrl.allocator.free(handoffs);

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
        }
        if (hasPendingPost(&ctx) or hasPendingHandoff(&ctx) or hasUnsentCancel(&ctx)) {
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
            .close, .timeout => ctx.ring.slots.del(task_idx),
            else => {},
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

/// Claims a free entry for an accepted client descriptor and starts the
/// hand-over. A full table closes the connection instead of queueing it: the
/// hand-offs already pending outrank a new one, and the front keeps no backlog
/// of its own. Choosing `index_idx` is the caller's job.
fn placeHandoff(ctx: *Ctx, accepted: *res_handle.SocketHandle, index_idx: u16) void {
    const entry_idx = findFreeHandoff(ctx.handoffs) orelse {
        ctx.log.warn("client handoff table full, dropping connection", .{
            .ring_idx = ctx.front().ring_idx,
            .fd = ctx.ctrl.borrowSocket(accepted),
            .index_idx = index_idx,
        });
        ctx.ctrl.closeSocket(accepted);
        return;
    };

    const entry = &ctx.handoffs[entry_idx];
    entry.* = .{ .state = .posting, .index_idx = index_idx };
    ctx.ctrl.moveSocket(&entry.fd, accepted);
    tryHandoff(ctx, entry_idx);
}

fn findFreeHandoff(handoffs: []const ClientHandoff) ?u32 {
    for (handoffs, 0..) |entry, idx| {
        if (entry.state == .free) return @intCast(idx);
    }
    return null;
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

/// Drops a hand-off the front cannot finish before it stops: the slot goes
/// back to the pool and the descriptor is closed, since no index will adopt it.
fn closeHandoffForShutdown(ctx: *Ctx, entry_idx: u32) void {
    const entry = &ctx.handoffs[entry_idx];
    if (entry.state == .free) return;
    abandonHandoff(ctx.ctrl, entry);
}

fn closeHandoffsForShutdown(ctx: *Ctx) void {
    var idx: u32 = 0;
    while (idx < ctx.handoffs.len) : (idx += 1) {
        closeHandoffForShutdown(ctx, idx);
    }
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
/// own account, so only the front's own handshake cancellations still have
/// completions to land.
fn readyToReport(ctx: *const Ctx) bool {
    return ctx.draining and handshakesQuiescent(ctx);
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

    // 2. Session creation stops: nothing is routed from now on. Operations and
    // pulses still pass, and the skeleton has neither. The indexes are told to
    // drain by the process' own demand, not by this front, and the escalation
    // to the hard demand belongs to the process' clock, not this loop.
}

/// Chooses the index a freshly accepted connection belongs to and starts the
/// hand-over (§6). The round-robin cursor spreads the connections, skipping
/// every index whose accept gate is closed; when nobody accepts, the
/// connection is closed instead of queued. The hand-off table is the accept
/// budget, so a full table refuses the connection the same way.
fn routeAccepted(ctx: *Ctx, accepted: *res_handle.SocketHandle) void {
    const index_idx = pickIndex(ctx) orelse {
        ctx.log.warn("no index accepts a connection, dropping it", .{
            .ring_idx = ctx.front().ring_idx,
            .fd = ctx.ctrl.borrowSocket(accepted),
        });
        ctx.ctrl.closeSocket(accepted);
        return;
    };
    placeHandoff(ctx, accepted, index_idx);
}

/// The round-robin choice with the accept gate (§6). The cursor moves only on
/// a successful pick, so a closed index does not take its share of the traffic
/// away from the open ones for good.
fn pickIndex(ctx: *Ctx) ?u16 {
    const indexes = ctx.ctrl.cfg.indexes;
    var tries: u16 = 0;
    while (tries < indexes) : (tries += 1) {
        const k = (ctx.round_robin + tries) % indexes;
        if (ctx.ctrl.accepts(k)) {
            ctx.round_robin = (k + 1) % indexes;
            return k;
        }
    }
    return null;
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
        .{ .version = cluster_transport.VERSION + 1, .host_idx = 9, .index_idx = 9, .ring_ops_exponent = 4 },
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
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 0, .ring_ops_exponent = exponent + 1 },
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
        .{ .version = cluster_transport.VERSION, .host_idx = 2, .index_idx = 0, .ring_ops_exponent = exponent },
        2,
        0,
        4,
        exponent,
    )) {
        .reject => |verdict| verdict,
        .route => return error.TestUnexpectedResult,
    });
    try std.testing.expectEqual(cluster_transport.Verdict.invalid_host, switch (classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 0, .ring_ops_exponent = exponent },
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
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 4, .ring_ops_exponent = exponent },
        2,
        0,
        4,
        exponent,
    )) {
        .reject => |verdict| verdict,
        .route => return error.TestUnexpectedResult,
    });

    const route = switch (classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 3, .ring_ops_exponent = exponent },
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

test "reply rejects a mismatched ring exponent" {
    const local: u8 = 12;

    // The acceptor's verdict for a peer of another geometry is carried in the
    // reply, so the dialer reads it as an ordinary reject.
    const route = classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 0, .ring_ops_exponent = 8 },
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
        self.peers = @splat(.{});
        self.peers_len = 0;
        self.rings_open = 0;
        self.cfg.indexes = 2;
        self.cfg.elephants = 1;
        self.cfg.host_index = 0;
        self.cfg.queue_depth = 64;
        self.cfg.cross_task_slots = 8;
        self.cfg.sqpoll_threads = 1;
        self.cfg.wal = .{ .plain = .{ .dir = "wal", .hosts = hosts } };
        self.cfg.cluster = null;
        self.cfg.snapshots = .{};
        self.cfg.ring_slots_capacity = 4096;
        self.cfg.logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        };
        try self.ctrl.init(std.testing.allocator, &self.cfg);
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

    var table: [2]ClientHandoff = @splat(.{ .state = .posting, .index_idx = 0 });
    var ctx = fx.ctx(&table);

    var accepted = try fx.connect();
    placeHandoff(&ctx, &accepted, 1);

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
    try fx.openRings(3);

    var table: [2]ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);

    // Index 0 is closed, index 1 accepts: the round robin skips the first and
    // leaves the cursor after the index it picked.
    fx.ctrl.setAccepting(1, true);
    try std.testing.expectEqual(@as(u16, 0), ctx.round_robin);

    var accepted = try fx.connect();
    routeAccepted(&ctx, &accepted);
    // The entry is free again: the hand-over left, so the table keeps nothing.
    try std.testing.expectEqual(ClientHandoff.State.free, table[0].state);
    try std.testing.expectEqual(@as(u16, 0), ctx.round_robin);

    // The post names the ring of the index that accepted.
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    const first = cqeBefore(&fx.ctrl.rings[2].ring, deadline) orelse return error.HandoffCqeTimeout;
    try std.testing.expectEqual(messages.CrossTaskMessageIdx, first.taskIdx());
    const first_link = fx.ctrl.cross_slots.at(@intCast(first.res)).ClientLink;
    try std.testing.expectEqual(@as(u16, 1), first_link.index_idx);
    fx.ctrl.cross_slots.release(@intCast(first.res));
    var adopted = fx.ctrl.adoptSocket(first_link.fd);
    fx.ctrl.closeSocket(&adopted);

    // The cursor did not move past the closed index, so once index 0 opens it
    // takes the next connection: a closed index never keeps its share away.
    fx.ctrl.setAccepting(0, true);
    var second = try fx.connect();
    routeAccepted(&ctx, &second);
    try std.testing.expectEqual(@as(u16, 1), ctx.round_robin);

    const second_cqe = cqeBefore(&fx.ctrl.rings[1].ring, deadline) orelse return error.HandoffCqeTimeout;
    const second_link = fx.ctrl.cross_slots.at(@intCast(second_cqe.res)).ClientLink;
    try std.testing.expectEqual(@as(u16, 0), second_link.index_idx);
    fx.ctrl.cross_slots.release(@intCast(second_cqe.res));
    var adopted_second = fx.ctrl.adoptSocket(second_link.fd);
    fx.ctrl.closeSocket(&adopted_second);
}

test "nobody accepting closes the connection" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    // Every gate is still closed: no index has reported `INITIALIZED`.
    var table: [2]ClientHandoff = @splat(.{});
    var ctx = fx.ctx(&table);

    var accepted = try fx.connect();
    routeAccepted(&ctx, &accepted);

    // Nothing was queued and nothing was routed: the front closed the number
    // it had just accepted.
    try std.testing.expect(!accepted.isHeld());
    try std.testing.expectEqual(ClientHandoff.State.free, table[0].state);
    try std.testing.expectEqual(@as(?u32, null), table[0].post_slot);

    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(0).fd, &byte));
}

test "an accepted client is posted to its index ring" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    // Ring 0 is the front's; rings 1 and 2 stand in for the two indexes.
    try fx.openRings(3);
    fx.openGates();

    var table: [2]ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);

    var accepted = try fx.connect();
    const handed = fx.ctrl.borrowSocket(&accepted);
    const free_before = fx.ctrl.cross_slots.freeCount();

    routeAccepted(&ctx, &accepted);

    // The round-robin cursor moved, and the front kept nothing.
    // Not the descriptor, not the table entry, not a second reference to the
    // slot the payload sits in.
    try std.testing.expectEqual(@as(u16, 1), ctx.round_robin);
    try std.testing.expect(!accepted.isHeld());
    try std.testing.expectEqual(ClientHandoff.State.free, table[0].state);
    try std.testing.expectEqual(free_before - 1, fx.ctrl.cross_slots.freeCount());

    // The post went to the ring `1 + index_idx` names, carrying both words.
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    const cqe = cqeBefore(&fx.ctrl.rings[1].ring, deadline) orelse return error.HandoffCqeTimeout;
    try std.testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    const slot: u32 = @intCast(cqe.res);
    const link = fx.ctrl.cross_slots.at(slot).ClientLink;
    try std.testing.expectEqual(@as(posix.fd_t, handed), link.fd);
    try std.testing.expectEqual(@as(u16, 0), link.index_idx);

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

    var accepted = try fx.connect();
    const handed = fx.ctrl.borrowSocket(&accepted);

    routeAccepted(&ctx, &accepted);
    // The table entry is the only place the front could still name the number,
    // and it is free again.
    try std.testing.expect(!accepted.isHeld());
    try std.testing.expectEqual(ClientHandoff.State.free, table[0].state);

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
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    const cqe = cqeBefore(&fx.ctrl.rings[1].ring, deadline) orelse return error.HandoffCqeTimeout;
    fx.ctrl.cross_slots.release(@intCast(cqe.res));
    var adopted = fx.ctrl.adoptSocket(handed);
    fx.ctrl.closeSocket(&adopted);
}
