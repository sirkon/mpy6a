//! Tests for `front.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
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

const file = @import("front.zig");
const posix = std.posix;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

/// The controller, the logger and the socket pairs a hand-off test needs: real
/// shared arrays and a real slot pool, no threads.
pub const HandoffFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    log: *resources.LoggerStuff = undefined,
    /// Peer ends of the pairs the tests watch for end-of-stream.
    peers: [4]res_handle.SocketHandle = @splat(.{}),
    peers_len: usize = 0,
    /// How many of the controller's rings `openRings` initialized. They are
    /// torn down before the controller, as a thread's own ring is.
    rings_open: u16 = 0,
    pub fn init(self: *HandoffFixture) !void {
        try self.initWithHosts(1);
    }

    /// The same fixture over a replication group of `hosts` nodes: `2` makes a
    /// greet that names a peer routable, while the default single-host WAL
    /// keeps every host but the own one out.
    pub fn initWithHosts(self: *HandoffFixture, hosts: u32) !void {
        try self.initWith(hosts, .{}, 5);
    }

    /// The same fixture with a compensator registry and a chosen handshake
    /// deadline; the dial table reads both from the config.
    pub fn initWith(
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

    pub fn deinit(self: *HandoffFixture) void {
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
    pub fn openRings(self: *HandoffFixture, subjects: u16) !void {
        while (self.rings_open < subjects) {
            try self.ctrl.initRing(self.rings_open, 1);
            self.rings_open += 1;
        }
    }

    /// A connected pair: the returned handle is the front's end, the peer end
    /// stays with the fixture so the test can see the close.
    pub fn connect(self: *HandoffFixture) !res_handle.SocketHandle {
        const fds = try socketPair();
        self.peers[self.peers_len] = self.ctrl.adoptSocket(fds[1]);
        self.peers_len += 1;
        return self.ctrl.adoptSocket(fds[0]);
    }

    pub fn peerEnd(self: *HandoffFixture, idx: usize) *res_handle.SocketHandle {
        return &self.peers[idx];
    }

    /// Opens every index's client accept gate, as an operational index does.
    pub fn openGates(self: *HandoffFixture) void {
        var k: u16 = 0;
        while (k < self.cfg.indexes) : (k += 1) self.ctrl.setClientAccepting(k, true);
    }

    /// Opens every index's peer accept gate (WAL recovery complete) while the
    /// client gates stay closed.
    pub fn openPeerGates(self: *HandoffFixture) void {
        var k: u16 = 0;
        while (k < self.cfg.indexes) : (k += 1) self.ctrl.setPeerAccepting(k, true);
    }

    /// A front context over `handoffs`. The ring is left unset: every path the
    /// tests take stops before the io_uring step.
    pub fn ctx(self: *HandoffFixture, handoffs: []file.ClientHandoff) file.Ctx {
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
    pub fn postingCtx(self: *HandoffFixture, handoffs: []file.ClientHandoff) file.Ctx {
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
    pub fn dialCtx(self: *HandoffFixture, dials: []file.CompDial) file.Ctx {
        return .{
            .ctrl = &self.ctrl,
            .role = .{ .front = .{ .ring_idx = 0 } },
            .ring = &self.ctrl.rings[0],
            .log = &self.log.logger,
            .dials = dials,
        };
    }
};

pub fn socketPair() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    const res = std.os.linux.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (std.os.linux.errno(res) != .SUCCESS) return error.SocketPairFailed;
    return fds;
}

/// One loopback listener whose port the kernel chose. The accepted sockets are
/// non-blocking, so the test waits on them with `poll` rather than blocking the
/// whole suite on a front that never answers.
pub const DialPeer = struct {
    fd: posix.fd_t,
    port: u16,

    pub fn open() !DialPeer {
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

    pub fn deinit(self: DialPeer) void {
        _ = std.os.linux.close(self.fd);
    }
};

/// Waits for one connection on `peer`, or the deadline.
pub fn acceptDial(peer: DialPeer, deadline_ns: u64) !posix.fd_t {
    while (zigring.monotonicNs() < deadline_ns) {
        const rc = std.os.linux.accept4(peer.fd, null, null, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .AGAIN => try file.waitFd(peer.fd, posix.POLL.IN, deadline_ns),
            .INTR => {},
            else => |err| return posix.unexpectedErrno(err),
        }
    }
    return error.DialAcceptTimeout;
}

/// One full dial: accept the connection, let the front send its greeting, read
/// it, answer with `reply` and wait for the post.
pub fn runDial(ctx: *file.Ctx, listener: DialPeer, reply: []const u8, deadline_ns: u64) !file.DialRun {
    var dial = file.DialRun{ .peer = try acceptDial(listener, deadline_ns) };
    errdefer _ = std.os.linux.close(dial.peer);

    // The connect completed; the front sends its greeting on that completion.
    while (ctx.dials[0].state == .connecting) {
        const cqe = file.cqeBefore(&ctx.ring.ring, deadline_ns) orelse return error.DialCqeTimeout;
        file.handleCqe(ctx, cqe);
    }

    var prefix: [client_protocol.FRAME_PREFIX]u8 = undefined;
    try file.readExact(dial.peer, &prefix, deadline_ns);
    const length = try client_protocol.readFramePrefix(&prefix) orelse return error.PartialGreet;
    if (length > dial.greet.len) return error.GreetTooLong;
    try file.readExact(dial.peer, dial.greet[0..length], deadline_ns);
    dial.greet_len = length;

    try file.writeExact(dial.peer, reply, deadline_ns);
    dial.slot = file.awaitDialPost(ctx, deadline_ns) orelse return error.DialPostTimeout;
    return dial;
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
    try std.testing.expectEqual(cluster_transport.Verdict.version_mismatch, switch (file.classifyGreet(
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
    try std.testing.expectEqual(cluster_transport.Verdict.ring_ops_mismatch, switch (file.classifyGreet(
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
    try std.testing.expectEqual(cluster_transport.Verdict.invalid_host, switch (file.classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 2, .index_idx = 0, .ring_ops_exponent = exponent, .compensators_digest = @splat(0) },
        2,
        0,
        4,
        exponent,
    )) {
        .reject => |verdict| verdict,
        .route => return error.TestUnexpectedResult,
    });
    try std.testing.expectEqual(cluster_transport.Verdict.invalid_host, switch (file.classifyGreet(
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
    try std.testing.expectEqual(cluster_transport.Verdict.unknown_index, switch (file.classifyGreet(
        .{ .version = cluster_transport.VERSION, .host_idx = 1, .index_idx = 4, .ring_ops_exponent = exponent, .compensators_digest = @splat(0) },
        2,
        0,
        4,
        exponent,
    )) {
        .reject => |verdict| verdict,
        .route => return error.TestUnexpectedResult,
    });

    const route = switch (file.classifyGreet(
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

    var handshakes: [1]file.PeerHandshake = .{.{ .state = .reading }};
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

    // The client gate is open but the peer gate is closed: a peer greet is
    // governed by the peer gate, so the candidate is still rejected with
    // `not_accepting` instead of being handed over.
    fx.ctrl.setClientAccepting(1, true);
    try std.testing.expect(fx.ctrl.acceptsClient(1));
    try std.testing.expect(!fx.ctrl.acceptsPeer(1));
    file.onGreetComplete(&ctx, 0);

    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try posix.read(fx.ctrl.borrowSocket(&peer), &reply_bytes);
    try std.testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);
    const reply = try cluster_transport.decodeReply(&reply_bytes);
    try std.testing.expectEqual(cluster_transport.Verdict.not_accepting, reply.verdict);

    // The gate is read before anything else the route branch does: the entry
    // never learnt which host it came from and never posted.
    try std.testing.expectEqual(file.PeerHandshake.State.replying, handshakes[0].state);
    try std.testing.expectEqual(@as(u8, 0), handshakes[0].host_idx);
    try std.testing.expectEqual(@as(?u32, null), handshakes[0].post_slot);

    // The reply's completion closes the number and settles the entry.
    const reply_idx = handshakes[0].reply_idx.?;
    const cqe = file.cqeBefore(&fx.ctrl.rings[0].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.RejectCqeTimeout;
    try std.testing.expectEqual(cluster_transport.REPLY_LEN, cqe.res);
    file.handleReplySend(&ctx, reply_idx, 0, cqe);
    try std.testing.expectEqual(file.PeerHandshake.State.free, handshakes[0].state);
    try std.testing.expect(!handshakes[0].fd.isHeld());
}

test "a peer greet is accepted through the peer gate while clients are refused" {
    var fx: HandoffFixture = undefined;
    try fx.initWithHosts(2);
    defer fx.deinit();
    // Ring 0 is the front's own; ring 1 is index 0's ring and ring 2 is
    // index 1's ring.
    try fx.openRings(3);

    var handshakes: [1]file.PeerHandshake = .{.{ .state = .reading }};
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

    // Peer gate open after WAL recovery, client gate still closed during a
    // non-operational restart: the peer handshake routes to the index.
    fx.ctrl.setPeerAccepting(1, true);
    try std.testing.expect(!fx.ctrl.acceptsClient(1));
    file.onGreetComplete(&ctx, 0);

    // The hand-over posted a PeerLink payload to index 1's ring (target ring
    // 1 + index_idx = 2).
    const cqe = file.cqeBefore(&fx.ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.PeerLinkCqeTimeout;
    try std.testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    const slot: u32 = @intCast(cqe.res);
    const payload = fx.ctrl.cross_slots.at(slot).PeerLink;
    try std.testing.expectEqual(@as(u8, 1), payload.host_idx);
    try std.testing.expectEqual(@as(u16, 1), payload.index_idx);
    fx.ctrl.cross_slots.release(slot);
    _ = std.os.linux.close(payload.fd);
}

test "a peer greet from another registry is refused" {
    var fx: HandoffFixture = undefined;
    try fx.initWithHosts(2);
    defer fx.deinit();
    try fx.openRings(1);

    var handshakes: [1]file.PeerHandshake = .{.{ .state = .reading }};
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

    file.onGreetComplete(&ctx, 0);

    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try posix.read(fx.ctrl.borrowSocket(&peer), &reply_bytes);
    try std.testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);
    const reply = try cluster_transport.decodeReply(&reply_bytes);
    try std.testing.expectEqual(cluster_transport.Verdict.compensators_mismatch, reply.verdict);

    // The candidate was never handed to an index.
    try std.testing.expectEqual(file.PeerHandshake.State.replying, handshakes[0].state);
    try std.testing.expectEqual(@as(?u32, null), handshakes[0].post_slot);

    const reply_idx = handshakes[0].reply_idx.?;
    const cqe = file.cqeBefore(&fx.ctrl.rings[0].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.RejectCqeTimeout;
    file.handleReplySend(&ctx, reply_idx, 0, cqe);
    try std.testing.expectEqual(file.PeerHandshake.State.free, handshakes[0].state);
}

test "reply rejects a mismatched ring exponent" {
    const local: u8 = 12;

    // The acceptor's verdict for a peer of another geometry is carried in the
    // reply, so the dialer reads it as an ordinary reject.
    const route = file.classifyGreet(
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
    var entry = file.PeerHandshake{ .state = .done };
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

test "a handoff retries after a full cross-task pool" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    // Every slot is out, so the payload cannot be written yet.
    var held: [8]u32 = undefined;
    for (&held) |*slot| slot.* = try fx.ctrl.cross_slots.acquire();

    var entry = file.ClientHandoff{ .state = .posting, .index_idx = 1 };
    entry.fd = try fx.connect();
    defer {
        if (entry.post_slot) |slot| fx.ctrl.cross_slots.release(slot);
        fx.ctrl.closeSocket(&entry.fd);
    }

    try std.testing.expect(!file.claimHandoffSlot(&fx.ctrl, &entry));
    try std.testing.expectEqual(file.ClientHandoff.State.posting, entry.state);
    try std.testing.expectEqual(@as(?u32, null), entry.post_slot);
    try std.testing.expect(entry.fd.isHeld());
    try std.testing.expectEqual(@as(usize, 0), fx.ctrl.cross_slots.freeCount());

    // One release later the next pass claims the slot: that is the retry.
    fx.ctrl.cross_slots.release(held[0]);
    try std.testing.expect(file.claimHandoffSlot(&fx.ctrl, &entry));
    try std.testing.expectEqual(@as(?u32, held[0]), entry.post_slot);
    try std.testing.expectEqual(@as(u16, 1), fx.ctrl.cross_slots.at(held[0]).ClientLink.index_idx);
}

test "a handoff keeps its slot while the ring refuses" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    // The SQ window and the pool are the two deferrals; a dead descriptor is
    // not one of them.
    try std.testing.expect(file.postDefers(error.RingFull));
    try std.testing.expect(file.postDefers(error.CrossTaskFull));
    try std.testing.expect(!file.postDefers(error.RingClosed));

    var entry = file.ClientHandoff{ .state = .posting, .index_idx = 1 };
    entry.fd = try fx.connect();
    defer {
        if (entry.post_slot) |slot| fx.ctrl.cross_slots.release(slot);
        fx.ctrl.closeSocket(&entry.fd);
    }
    try std.testing.expect(file.claimHandoffSlot(&fx.ctrl, &entry));
    const slot = entry.post_slot.?;

    // A deferral returns from `tryHandoff` before anything is released, so the
    // payload, the slot and the descriptor all stay with the entry.
    try std.testing.expectEqual(@as(?u32, slot), entry.post_slot);
    try std.testing.expectEqual(file.ClientHandoff.State.posting, entry.state);
    try std.testing.expect(entry.fd.isHeld());
    const payload = fx.ctrl.cross_slots.at(slot).ClientLink;
    try std.testing.expectEqual(@as(posix.fd_t, entry.fd.fd), payload.fd);
    try std.testing.expectEqual(@as(u16, 1), payload.index_idx);
}

test "an exhausted handoff table refuses the connection" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    var table: [2]file.ClientHandoff = @splat(.{ .state = .greeting });
    var ctx = fx.ctx(&table);

    var accepted = try fx.connect();
    file.beginClientGreet(&ctx, &accepted);

    // Nothing was queued: the front keeps no backlog of its own.
    try std.testing.expect(!accepted.isHeld());
    try std.testing.expectEqual(@as(?u32, null), file.findFreeHandoff(&table));

    // The number really went away: the peer reads end of stream.
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(0).fd, &byte));
}

test "a shutdown closes every pending handoff" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    var table: [3]file.ClientHandoff = @splat(.{});
    var ctx = fx.ctx(&table);

    // One entry with a claimed slot, one still waiting for the pool, one free.
    table[0] = .{ .state = .posting, .index_idx = 0 };
    table[0].fd = try fx.connect();
    try std.testing.expect(file.claimHandoffSlot(&fx.ctrl, &table[0]));
    table[1] = .{ .state = .posting, .index_idx = 1 };
    table[1].fd = try fx.connect();

    file.closeHandoffsForShutdown(&ctx);

    for (table) |entry| {
        try std.testing.expectEqual(file.ClientHandoff.State.free, entry.state);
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

    var table: [1]file.ClientHandoff = @splat(.{});
    var ctx = fx.ctx(&table);

    // A front that was not asked to stop reports nothing.
    try std.testing.expect(!file.readyToReport(&ctx));

    // Once the drain starts the front reports on its own account: this fixture
    // never hears from either index, and there is no per-index bookkeeping
    // left to consult.
    ctx.draining = true;
    try std.testing.expect(file.readyToReport(&ctx));

    // Its own handshake cancellations still hold the report back.
    var entries: [1]file.PeerHandshake = .{.{ .state = .reading }};
    ctx.handshakes = &entries;
    try std.testing.expect(!file.readyToReport(&ctx));
    entries[0] = .{ .state = .free };
    try std.testing.expect(file.readyToReport(&ctx));
}

test "the gate skips an index that does not accept" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    // Peer gates do not affect client routing. Index 0 is closed to clients,
    // index 1 accepts clients: the round robin skips the first and leaves the
    // cursor after the index it picked even when both peer gates are open.
    fx.ctrl.setPeerAccepting(0, true);
    fx.ctrl.setPeerAccepting(1, true);
    fx.ctrl.setClientAccepting(1, true);
    var table: [2]file.ClientHandoff = @splat(.{});
    var ctx = fx.ctx(&table);
    try std.testing.expectEqual(@as(u16, 0), ctx.round_robin);

    const first = file.chooseClientIndex(&ctx, .{});
    try std.testing.expectEqual(@as(u16, 1), first.index);
    try std.testing.expectEqual(@as(u16, 0), ctx.round_robin);

    // The cursor did not move past the closed index, so once index 0 opens its
    // client gate it takes the next connection: a closed index never keeps its
    // share away, and a closed peer gate never blocks a client.
    fx.ctrl.setPeerAccepting(1, false);
    fx.ctrl.setClientAccepting(0, true);
    const second = file.chooseClientIndex(&ctx, .{});
    try std.testing.expectEqual(@as(u16, 0), second.index);
    try std.testing.expectEqual(@as(u16, 1), ctx.round_robin);

    // An excluded index is never picked, even when it is the cursor's turn.
    var excluded_storage: [4]u8 = undefined;
    const excluded = try client_protocol.IndexSet.fromValues(&excluded_storage, &.{0});
    const third = file.chooseClientIndex(&ctx, excluded);
    try std.testing.expectEqual(@as(u16, 1), third.index);

    // Every index excluded is its own refusal, distinct from a closed gate.
    const all = try client_protocol.IndexSet.fromValues(&excluded_storage, &.{ 0, 1 });
    switch (file.chooseClientIndex(&ctx, all)) {
        .refused => |code| try std.testing.expectEqual(client_protocol.Code.no_index_available, code),
        .index => return error.UnexpectedIndex,
    }
}

test "nobody accepting answers not accepting" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();

    // Every client gate is still closed; opening the peer gates (WAL
    // recovery complete) does not route clients before operational readiness.
    fx.openPeerGates();
    var table: [2]file.ClientHandoff = @splat(.{});
    var ctx = fx.ctx(&table);

    switch (file.chooseClientIndex(&ctx, .{})) {
        .refused => |code| try std.testing.expectEqual(client_protocol.Code.not_accepting, code),
        .index => return error.UnexpectedIndex,
    }

    // A draining front refuses the same way, whatever the gates say.
    fx.openGates();
    ctx.draining = true;
    switch (file.chooseClientIndex(&ctx, .{})) {
        .refused => |code| try std.testing.expectEqual(client_protocol.Code.not_accepting, code),
        .index => return error.UnexpectedIndex,
    }
}

test "a client greeting is refused with not_accepting while peer gates are open" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(2);
    // WAL recovery is complete for peers, but no index has reached operational
    // client readiness.
    fx.openPeerGates();

    var table: [1]file.ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    file.routeAccepted(&ctx, &accepted);
    var greet_storage: [64]u8 = undefined;
    const greet = try file.encodeClientGreet(&greet_storage, "", 4, 1800);

    const greeting = try file.runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
    try std.testing.expectEqual(@as(?u32, null), greeting.slot);
    const decoded = try client_protocol.decode(greeting.body[0..greeting.len]);
    const result = switch (decoded.args) {
        .handshake_result => |value| value,
        else => return error.UnexpectedAnswer,
    };
    const refusal = result.err orelse return error.ExpectedRefusal;
    try std.testing.expectEqual(@backingInt(client_protocol.Code.not_accepting), refusal.code);

    try std.testing.expect(!accepted.isHeld());
    try std.testing.expectEqual(file.ClientHandoff.State.free, table[0].state);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(0).fd, &byte));
}

test "an accepted client is greeted and posted to its index ring" {
    var fx: HandoffFixture = undefined;
    try fx.initWith(1, config.Compensators.marker, 5);
    defer fx.deinit();
    // Ring 0 is the front's; rings 1 and 2 stand in for the two indexes.
    try fx.openRings(3);
    fx.openGates();
    // Client routing follows client gates even while every peer gate stays
    // closed.
    try std.testing.expect(!fx.ctrl.acceptsPeer(0));
    try std.testing.expect(!fx.ctrl.acceptsPeer(1));

    var table: [2]file.ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    const handed = fx.ctrl.borrowSocket(&accepted);
    const free_before = fx.ctrl.cross_slots.freeCount();
    file.routeAccepted(&ctx, &accepted);

    var greet_storage: [64]u8 = undefined;
    const greet = try file.encodeClientGreet(&greet_storage, "marker", 4, 1800);
    var greeting = try file.runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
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
    try std.testing.expectEqual(file.ClientHandoff.State.free, table[0].state);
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

    var table: [1]file.ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    const handed = fx.ctrl.borrowSocket(&accepted);
    file.routeAccepted(&ctx, &accepted);

    var greet_storage: [64]u8 = undefined;
    const greet = try file.encodeClientGreet(&greet_storage, "", 4, 1800);
    const greeting = try file.runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
    const slot = greeting.slot orelse return error.HandoffPostTimeout;
    try std.testing.expect(!accepted.isHeld());

    // A shutdown pass over the table must not close a number the index now
    // owns: no entry names it, so nothing is released.
    file.closeHandoffsForShutdown(&ctx);
    try std.testing.expectEqual(file.ClientHandoff.State.free, table[0].state);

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

    var table: [1]file.ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    file.routeAccepted(&ctx, &accepted);
    var greet_storage: [64]u8 = undefined;
    const greet_len = try client_protocol.encodeFrame(&greet_storage, .handshake, .{ .handshake = .{
        .version = client_protocol.VERSION + 1,
        .client_ping_timeout_s = 4,
        .client_pulse_refresh_ms = 1800,
    } });
    const greet = greet_storage[0..greet_len];

    const greeting = try file.runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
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
    try std.testing.expectEqual(file.ClientHandoff.State.free, table[0].state);

    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(0).fd, &byte));
}

test "an unknown name is an unsupported compensator" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(2);
    fx.openGates();

    var table: [1]file.ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    file.routeAccepted(&ctx, &accepted);
    var greet_storage: [64]u8 = undefined;
    const greet = try file.encodeClientGreet(&greet_storage, "another", 4, 1800);

    const greeting = try file.runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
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

    var table: [1]file.ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // Ten seconds of shard ping pass 4 and refuse 5; four seconds of shard
    // pulse pass 1800 ms and refuse 2000 ms.
    var accepted = try fx.connect();
    file.routeAccepted(&ctx, &accepted);
    var greet_storage: [64]u8 = undefined;
    const greet = try file.encodeClientGreet(&greet_storage, "", 5, 1800);
    const greeting = try file.runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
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

    var table: [1]file.ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    file.routeAccepted(&ctx, &accepted);

    // A session operation before the greeting is `bad_greet`, and the socket is
    // closed after the refusal frame.
    var storage: [64]u8 = undefined;
    const len = try client_protocol.encodeFrame(&storage, .pulse, .{ .pulse = .{ .session_id = 7 } });
    const greeting = try file.runClientGreet(&ctx, fx.peerEnd(0).fd, storage[0..len], deadline);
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

    var table: [1]file.ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    file.routeAccepted(&ctx, &accepted);

    // Nothing is written: the deadline is what ends the exchange. The front
    // closes the socket and sends no refusal frame (§4.1).
    while (zigring.monotonicNs() < deadline) {
        while (ctx.ring.ring.popCQE()) |cqe| file.handleCqe(&ctx, cqe);
        if (table[0].state == .free) break;
        std.atomic.spinLoopHint();
    }
    try std.testing.expectEqual(file.ClientHandoff.State.free, table[0].state);

    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peerEnd(0).fd, &byte));
}

test "a pulse interval that breaks the predicate is refused" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(2);
    fx.openGates();

    var table: [1]file.ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var accepted = try fx.connect();
    file.routeAccepted(&ctx, &accepted);

    // Four seconds of shard pulse refuse 2000 ms: the predicate is strict.
    var greet_storage: [64]u8 = undefined;
    const greet = try file.encodeClientGreet(&greet_storage, "", 4, 2000);
    const greeting = try file.runClientGreet(&ctx, fx.peerEnd(0).fd, greet, deadline);
    try std.testing.expectEqual(@as(?u32, null), greeting.slot);
    const decoded = try client_protocol.decode(greeting.body[0..greeting.len]);
    const result = switch (decoded.args) {
        .handshake_result => |value| value,
        else => return error.UnexpectedAnswer,
    };
    const refusal = result.err orelse return error.ExpectedRefusal;
    try std.testing.expectEqual(@backingInt(client_protocol.Code.pulse_timeout_mismatch), refusal.code);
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
    try fx.initWith(1, file.dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]file.CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // Address one, which is the second listener.
    file.startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 1 });

    var reply_storage: [128]u8 = undefined;
    const reply = try file.encodeDialReply(&reply_storage, "grant", 4, 1800);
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
    try fx.initWith(1, file.dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]file.CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);

    // The name has one address, so `addr_idx = 1` names nothing.
    file.startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 1 });

    // No entry was taken, no descriptor opened, nothing was submitted and the
    // listener never saw a connection.
    try std.testing.expectEqual(file.CompDial.State.free, table[0].state);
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
    try fx.initWith(1, file.dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]file.CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    // The compensator's own values, not the shard's: 2*3 < 10 and 2*1500 < 4000.
    var reply_storage: [128]u8 = undefined;
    const reply = try file.encodeDialReply(&reply_storage, "grant", 3, 1500);
    const dial = try runDial(&ctx, peer, reply, deadline);
    defer _ = std.os.linux.close(dial.peer);

    const link = fx.ctrl.cross_slots.at(dial.slot).CompensationLink;
    try std.testing.expectEqual(@as(u16, 3), link.ping_timeout_s);
    try std.testing.expectEqual(@as(u16, 1500), link.pulse_refresh_ms);
    try std.testing.expectEqual(@as(u16, 1), link.compensator_id);

    // The hand-over is a live connection: the compensator writes, the number
    // the slot names reads.
    const byte = [1]u8{'x'};
    try file.writeExact(dial.peer, &byte, deadline);
    var got: [1]u8 = undefined;
    try file.readExact(link.fd, &got, deadline);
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
    try fx.initWith(1, file.dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]file.CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);

    file.startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    // The refusal arrives at once; the deadline is five seconds out.
    const slot = file.awaitDialPost(&ctx, zigring.monotonicNs() + 2 * std.time.ns_per_s) orelse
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
    try fx.initWith(1, file.dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]file.CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    var reply_storage: [128]u8 = undefined;
    const reply = try file.encodeDialReply(&reply_storage, "another", 4, 1800);
    const dial = try runDial(&ctx, peer, reply, deadline);
    defer _ = std.os.linux.close(dial.peer);

    // The refusal is a failure slot, and the socket is closed rather than kept.
    try std.testing.expect(std.meta.activeTag(fx.ctrl.cross_slots.at(dial.slot).*) == .CompensationLinkFailed);
    try file.expectEof(dial.peer, deadline);
    try std.testing.expect(!table[0].fd.isHeld());

    fx.ctrl.cross_slots.release(dial.slot);
}

test "a ping timeout that breaks the predicate closes the socket" {
    const peer = try DialPeer.open();
    defer peer.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = peer.port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, file.dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]file.CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    // 2*5 is not below the shard's 10: the predicate is strict.
    var reply_storage: [128]u8 = undefined;
    const reply = try file.encodeDialReply(&reply_storage, "grant", 5, 1800);
    const dial = try runDial(&ctx, peer, reply, deadline);
    defer _ = std.os.linux.close(dial.peer);

    try std.testing.expect(std.meta.activeTag(fx.ctrl.cross_slots.at(dial.slot).*) == .CompensationLinkFailed);
    try file.expectEof(dial.peer, deadline);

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
    try fx.initWith(1, file.dialRegistry(&entry, &conns), 1);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]file.CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    // The connection lands but no reply ever comes: the deadline is the only
    // thing that can end the dial.
    const accepted = try acceptDial(peer, deadline);
    defer _ = std.os.linux.close(accepted);

    const slot = file.awaitDialPost(&ctx, deadline) orelse return error.DialPostTimeout;
    try std.testing.expect(std.meta.activeTag(fx.ctrl.cross_slots.at(slot).*) == .CompensationLinkFailed);
    try file.expectEof(accepted, deadline);
    try std.testing.expect(!table[0].fd.isHeld());

    fx.ctrl.cross_slots.release(slot);
}

test "a partial greeting reply is reassembled from two reads" {
    const peer = try DialPeer.open();
    defer peer.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = peer.port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, file.dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]file.CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });

    var reply_storage: [128]u8 = undefined;
    const reply = try file.encodeDialReply(&reply_storage, "grant", 4, 1800);

    const accepted = try acceptDial(peer, deadline);
    defer _ = std.os.linux.close(accepted);
    while (ctx.dials[0].state == .connecting) {
        const cqe = file.cqeBefore(&ctx.ring.ring, deadline) orelse return error.DialCqeTimeout;
        file.handleCqe(&ctx, cqe);
    }

    // Read the greeting, then answer one byte at a time.
    var prefix: [client_protocol.FRAME_PREFIX]u8 = undefined;
    try file.readExact(accepted, &prefix, deadline);
    const length = try client_protocol.readFramePrefix(&prefix) orelse return error.PartialGreet;
    var body: [256]u8 = undefined;
    try file.readExact(accepted, body[0..length], deadline);

    try file.writeExact(accepted, reply[0..1], deadline);
    try file.writeExact(accepted, reply[1..], deadline);

    const slot = file.awaitDialPost(&ctx, deadline) orelse return error.DialPostTimeout;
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
    try fx.initWith(1, file.dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]file.CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.startDial(&ctx, .{ .compensator_id = 1, .index_idx = 0, .addr_idx = 0 });
    const accepted = try acceptDial(peer, deadline);
    defer _ = std.os.linux.close(accepted);

    file.closeDialsForShutdown(&ctx);

    // The descriptor is closed, no slot is posted and the entry rests until
    // its own completions land.
    try std.testing.expect(!table[0].fd.isHeld());
    try std.testing.expectEqual(@as(?u32, null), table[0].post_slot);
    try std.testing.expect(table[0].state != .posting);
    try file.expectEof(accepted, deadline);

    // Nothing was posted to the index ring: the front dropped the dial instead.
    try std.testing.expect(fx.ctrl.rings[1].ring.popCQE() == null);
}

test "a request for an unknown name or a foreign index opens nothing" {
    const only = try DialPeer.open();
    defer only.deinit();

    const conns = [_]state.NetworkAddr{.{ .host = "127.0.0.1", .port = only.port }};

    var fx: HandoffFixture = undefined;
    var entry: config.Compensators.Entry = undefined;
    try fx.initWith(1, file.dialRegistry(&entry, &conns), 5);
    defer fx.deinit();
    try fx.openRings(2);

    var table: [1]file.CompDial = @splat(.{});
    var ctx = fx.dialCtx(&table);

    // `compensator_id = 0` is "no name", and the fixture declares exactly one.
    file.startDial(&ctx, .{ .compensator_id = 0, .index_idx = 0, .addr_idx = 0 });
    // `indexes` is two, so the second index is foreign.
    file.startDial(&ctx, .{ .compensator_id = 1, .index_idx = 2, .addr_idx = 0 });

    try std.testing.expectEqual(file.CompDial.State.free, table[0].state);
    try std.testing.expect(!table[0].fd.isHeld());
    try std.testing.expectError(
        error.IoTimeout,
        acceptDial(only, zigring.monotonicNs() + 50 * std.time.ns_per_ms),
    );
}

test "a soft shutdown keeps live front work and refuses new client routing" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.openGates();

    var handshakes: [1]file.PeerHandshake = .{.{ .state = .reading }};
    var handoffs: [1]file.ClientHandoff = .{.{ .state = .greeting }};
    var dials: [1]file.CompDial = .{.{ .state = .connecting }};

    handshakes[0].fd = try fx.connect();
    handshakes[0].read_idx = 1001;
    handshakes[0].deadline_idx = 1002;
    handoffs[0].fd = try fx.connect();
    handoffs[0].read_idx = 2001;
    handoffs[0].deadline_idx = 2002;
    dials[0].fd = try fx.connect();
    dials[0].op_idx = 3001;
    dials[0].deadline_idx = 3002;
    defer {
        fx.ctrl.closeSocket(&handshakes[0].fd);
        fx.ctrl.closeSocket(&handoffs[0].fd);
        fx.ctrl.closeSocket(&dials[0].fd);
    }

    var ctx = fx.ctx(&handoffs);
    ctx.handshakes = &handshakes;
    ctx.dials = &dials;

    file.handleCqe(&ctx, .{
        .user_data = messages.ShutdownDemandIdx,
        .res = messages.SoftShutdownMsgResult,
        .flags = 0,
    });

    try std.testing.expect(ctx.draining);
    try std.testing.expect(!ctx.hard);
    try std.testing.expect(!file.readyToReport(&ctx));

    // Live work stays alive: descriptors are held and no read or deadline was
    // cancelled, so each finishes or times out through its normal path.
    try std.testing.expect(handshakes[0].fd.isHeld());
    try std.testing.expectEqual(file.PeerHandshake.State.reading, handshakes[0].state);
    try std.testing.expect(!handshakes[0].read_cancel_requested and !handshakes[0].read_cancel_sent);
    try std.testing.expect(!handshakes[0].deadline_cancel_requested and !handshakes[0].deadline_cancel_sent);

    try std.testing.expect(handoffs[0].fd.isHeld());
    try std.testing.expectEqual(file.ClientHandoff.State.greeting, handoffs[0].state);
    try std.testing.expect(!handoffs[0].read_cancel_requested and !handoffs[0].read_cancel_sent);
    try std.testing.expect(!handoffs[0].deadline_cancel_requested and !handoffs[0].deadline_cancel_sent);

    try std.testing.expect(dials[0].fd.isHeld());
    try std.testing.expectEqual(file.CompDial.State.connecting, dials[0].state);
    try std.testing.expect(!dials[0].op_cancel_requested and !dials[0].op_cancel_sent);
    try std.testing.expect(!dials[0].deadline_cancel_requested and !dials[0].deadline_cancel_sent);

    // New clients are refused even though both index gates are open.
    switch (file.chooseClientIndex(&ctx, .{})) {
        .refused => |code| try std.testing.expectEqual(client_protocol.Code.not_accepting, code),
        .index => return error.ClientRoutedDuringSoftShutdown,
    }
}

test "a hard shutdown force-closes front work and reports without waiting for cancels" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(1);

    // The controller owns the tables' backing storage, so they stay valid past
    // the report until `ctrl.deinit()` releases them.
    const handshakes = try file.allocFrontTable(
        file.PeerHandshake,
        &fx.ctrl,
        2,
        &fx.ctrl.front_handshake_storage,
    );
    for (handshakes) |*entry| entry.* = .{};
    const handoffs = try file.allocFrontTable(
        file.ClientHandoff,
        &fx.ctrl,
        1,
        &fx.ctrl.front_handoff_storage,
    );
    for (handoffs) |*entry| entry.* = .{};
    const dials = try file.allocFrontTable(
        file.CompDial,
        &fx.ctrl,
        1,
        &fx.ctrl.front_dial_storage,
    );
    for (dials) |*entry| entry.* = .{};

    handshakes[0] = .{ .state = .reading };
    handshakes[0].fd = try fx.connect();
    handshakes[0].read_idx = 1001;
    handshakes[0].deadline_idx = 1002;
    handshakes[1] = .{ .state = .replying };
    handshakes[1].fd = try fx.connect();
    handshakes[1].reply_idx = 1003;

    handoffs[0] = .{ .state = .greeting };
    handoffs[0].fd = try fx.connect();
    handoffs[0].read_idx = 2001;
    handoffs[0].deadline_idx = 2002;

    dials[0] = .{ .state = .connecting };
    dials[0].fd = try fx.connect();
    dials[0].op_idx = 3001;
    dials[0].deadline_idx = 3002;
    defer {
        fx.ctrl.closeSocket(&handshakes[0].fd);
        fx.ctrl.closeSocket(&handshakes[1].fd);
        fx.ctrl.closeSocket(&handoffs[0].fd);
        fx.ctrl.closeSocket(&dials[0].fd);
    }

    var ctx = fx.postingCtx(handoffs);
    ctx.handshakes = handshakes;
    ctx.dials = dials;

    file.handleCqe(&ctx, .{
        .user_data = messages.ShutdownDemandIdx,
        .res = messages.HardShutdownMsgResult,
        .flags = 0,
    });

    try std.testing.expect(ctx.draining and ctx.hard);

    for (handshakes) |entry| {
        try std.testing.expectEqual(file.PeerHandshake.State.done, entry.state);
        try std.testing.expect(!entry.fd.isHeld());
    }
    try std.testing.expect(handshakes[0].read_cancel_sent);
    try std.testing.expect(handshakes[0].deadline_cancel_sent);
    try std.testing.expect(handshakes[1].reply_cancel_sent);

    try std.testing.expectEqual(file.ClientHandoff.State.done, handoffs[0].state);
    try std.testing.expect(!handoffs[0].fd.isHeld());
    try std.testing.expect(handoffs[0].read_cancel_sent);
    try std.testing.expect(handoffs[0].deadline_cancel_sent);

    try std.testing.expectEqual(file.CompDial.State.done, dials[0].state);
    try std.testing.expect(!dials[0].fd.isHeld());
    try std.testing.expect(dials[0].op_cancel_sent);
    try std.testing.expect(dials[0].deadline_cancel_sent);

    // No cancel CQE was pumped: the operations are still marked busy, yet the
    // pushed cancellations and closed descriptors let the front report.
    try std.testing.expect(handshakes[0].read_idx != null);
    try std.testing.expect(handshakes[0].deadline_idx != null);
    try std.testing.expect(dials[0].op_idx != null);
    try std.testing.expect(file.readyToReport(&ctx));

    try std.testing.expect(fx.ctrl.front_handshake_storage.len != 0);
    try std.testing.expect(fx.ctrl.front_handoff_storage.len != 0);
    try std.testing.expect(fx.ctrl.front_dial_storage.len != 0);
}

test "a hard demand promotes a soft front in place" {
    var fx: HandoffFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openRings(1);

    var handshakes: [1]file.PeerHandshake = .{.{ .state = .reading }};
    handshakes[0].fd = try fx.connect();
    handshakes[0].read_idx = 4001;
    defer fx.ctrl.closeSocket(&handshakes[0].fd);

    var handoffs: [1]file.ClientHandoff = @splat(.{});
    var ctx = fx.postingCtx(&handoffs);
    ctx.handshakes = &handshakes;

    file.handleCqe(&ctx, .{
        .user_data = messages.ShutdownDemandIdx,
        .res = messages.SoftShutdownMsgResult,
        .flags = 0,
    });
    try std.testing.expect(ctx.draining and !ctx.hard);
    try std.testing.expect(handshakes[0].fd.isHeld());
    try std.testing.expect(!handshakes[0].read_cancel_sent);

    file.handleCqe(&ctx, .{
        .user_data = messages.ShutdownDemandIdx,
        .res = messages.HardShutdownMsgResult,
        .flags = 0,
    });
    try std.testing.expect(ctx.hard);
    try std.testing.expectEqual(file.PeerHandshake.State.done, handshakes[0].state);
    try std.testing.expect(!handshakes[0].fd.isHeld());
    try std.testing.expect(handshakes[0].read_cancel_sent);
    try std.testing.expect(file.readyToReport(&ctx));
}
