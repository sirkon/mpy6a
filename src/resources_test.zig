//! Tests for `resources.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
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

const file = @import("resources.zig");
const posix = std.posix;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "role layout covers every ring index" {
    var cfg = file.layoutFixture();
    var ctrl: file.Controller = undefined;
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
    var cfg = file.layoutFixture();
    var ctrl: file.Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    try std.testing.expectEqual(@as(u16, 0), try ctrl.getRingIdx());
    const role = ctrl.roleOf(0);
    try std.testing.expectEqualStrings("front", role.name());
    try std.testing.expectEqual(@as(u16, 0), role.ringIdx());
}

test "getRingIdx overflows past the subject count" {
    var cfg = file.layoutFixture();
    var ctrl: file.Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    var i: u16 = 0;
    while (i < ctrl.subjectCount()) : (i += 1) _ = try ctrl.getRingIdx();
    try std.testing.expectError(error.Overflow, ctrl.getRingIdx());
}

test "the accept gates are two closed flags per index" {
    var cfg = file.layoutFixture();
    var ctrl: file.Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    // One client and one peer flag per index, each padded to a whole cache
    // line. The legacy `accepting` slice aliases the client gate's storage.
    try std.testing.expectEqual(@as(usize, cfg.indexes), ctrl.client_accepting.len);
    try std.testing.expectEqual(@as(usize, cfg.indexes), ctrl.peer_accepting.len);
    try std.testing.expectEqual(ctrl.accepting.ptr, ctrl.client_accepting.ptr);
    try std.testing.expectEqual(
        @as(usize, std.atomic.cache_line),
        @sizeOf(file.Padded(std.atomic.Value(bool))),
    );
    for (ctrl.client_accepting) |*gate| {
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(gate) % std.atomic.cache_line);
    }
    for (ctrl.peer_accepting) |*gate| {
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(gate) % std.atomic.cache_line);
    }

    // Both gates start closed and are independent per index and per gate.
    for (ctrl.client_accepting) |*gate| try std.testing.expect(!gate.value.load(.acquire));
    for (ctrl.peer_accepting) |*gate| try std.testing.expect(!gate.value.load(.acquire));
    ctrl.setClientAccepting(1, true);
    try std.testing.expect(!ctrl.accepts(0));
    try std.testing.expect(ctrl.accepts(1));
    try std.testing.expect(ctrl.acceptsClient(1));
    try std.testing.expect(!ctrl.acceptsPeer(0));
    try std.testing.expect(!ctrl.acceptsPeer(1));
    try std.testing.expect(!ctrl.accepts(2));

    // Opening the peer gate changes no client gate and no other index.
    ctrl.setPeerAccepting(2, true);
    try std.testing.expect(ctrl.acceptsPeer(2));
    try std.testing.expect(!ctrl.acceptsPeer(1));
    try std.testing.expect(!ctrl.acceptsClient(2));
    try std.testing.expect(ctrl.acceptsClient(1));

    ctrl.setClientAccepting(1, false);
    try std.testing.expect(!ctrl.accepts(1));
    try std.testing.expect(ctrl.acceptsPeer(2));
    ctrl.setPeerAccepting(2, false);
    try std.testing.expect(!ctrl.acceptsPeer(2));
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

    var ctrl: file.Controller = undefined;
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

    var ctrl: file.Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    const ctx = file.ThreadContext{ .ctrl = &ctrl, .spawn_idx = 0 };
    try std.testing.expectEqual(@as(u16, 0), ctx.spawn_idx);

    // The first thread takes the first slot, and the role derived from that
    // index addresses exactly this thread's ring.
    const ring_idx = try ctrl.getRingIdx();
    try std.testing.expectEqual(ctx.spawn_idx, ring_idx);
    const slot = ctrl.roleOf(ring_idx).ringIdx();
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(&ctrl.rings[slot]) -| @intFromPtr(ctrl.rings.ptr));
}

test "the peer table folds localhost and leaves the own slot empty" {
    var cfg = file.clusterFixture(3, 1, &.{ "10.0.0.2", "", "localhost" });
    var ctrl: file.Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    try std.testing.expectEqual(@as(usize, 3), ctrl.peer_addrs.len);
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 0, 2 }, &ctrl.peer_addrs[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &ctrl.peer_addrs[1]);
    try std.testing.expectEqualSlices(u8, &std.Io.net.Ip4Address.loopback(0).bytes, &ctrl.peer_addrs[2]);
}

test "a dark transport allocates no peer table and no link storage" {
    var cfg = file.clusterFixture(1, 0, &.{});
    cfg.cluster = null;
    var ctrl: file.Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    try std.testing.expectEqual(@as(usize, 0), ctrl.peer_addrs.len);
    try std.testing.expectEqual(@as(usize, 0), ctrl.link_tables.len);
}

test "a link entry is allocated on the first promotion only" {
    var cfg = file.clusterFixture(3, 1, &.{ "10.0.0.2", "", "10.0.0.3" });
    cfg.indexes = 2;
    var ctrl: file.Controller = undefined;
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
    var cfg = file.clusterFixture(2, 0, &.{ "", "10.0.0.2" });
    var ctrl: file.Controller = undefined;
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
    var cfg = file.clusterFixture(2, 0, &.{ "", "10.0.0.2" });
    var ctrl: file.Controller = undefined;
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
    var cfg = file.clusterFixture(1, 0, &.{});
    cfg.cluster = null;
    var ctrl: file.Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    try std.testing.expectError(error.NoCluster, ctrl.createPeerServerSocket());
}

test "consensus memory is released by deinitConsensus" {
    var ctx: file.TestController = .{};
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
    var ctx: file.TestController = .{};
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
    defer file.freeSessionData(decoded);
    try std.testing.expectEqual(sd.original_id, decoded.original_id);
    try std.testing.expectEqualStrings(sd.compensator, decoded.compensator);
    try std.testing.expectEqual(sd.retry_count, decoded.retry_count);
    try std.testing.expectEqualSlices(u8, backing[0..], decoded.data.backing[0..decoded.data.len]);
}

test "session data codec keeps hostile compensator bytes" {
    var ctx: file.TestController = .{};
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
    defer file.freeSessionData(decoded);

    try std.testing.expectEqualSlices(u8, &hostile, decoded.compensator);
    try std.testing.expectEqualSlices(u8, &chunk, decoded.data.backing[0..decoded.data.len]);
}

test "create append and overwrite shape the chunks" {
    var ctx: file.TestController = .{};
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
    defer file.freeSessionData(decoded);
    try std.testing.expectEqualSlices(u8, &.{ 3, 'x', 'y', 'z' }, decoded.data.backing[0..decoded.data.len]);

    // An empty payload is still one chunk: a zero length byte.
    st.state = 5;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "" } });
    const empty = st.sessions.get(5).?;
    try std.testing.expectEqualSlices(u8, &.{0}, empty.data.data.backing[0..empty.data.data.len]);
}

test "create restart and drain preserve identity and retry count" {
    var ctx: file.TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 0x0000_0000_0000_0001_0000_0000_0000_0100;
    const original_id = st.state;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "body" } });
    st.sessions.get(original_id).?.data.retry_count = 7;

    const due = file.nowRealtimeNs();
    st.state += 1;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .repeat = .{ .session_id = original_id, .retry_time = due, .attempted = false } });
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
    var ctx: file.TestController = .{};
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
    var ctx: file.TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 20;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "x" } });

    st.state = 21;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .repeat = .{ .session_id = 20, .retry_time = 60, .attempted = false } });
    try std.testing.expectEqual(@as(usize, 1), st.replay_queue.count());

    // A queued session is closed by id without an active entry.
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .close = .{ .session_id = 20 } });
    try std.testing.expectEqual(@as(usize, 0), st.replay_queue.count());
    const again = try ctx.ctrl.applyIndexOp(&st, .{ .close = .{ .session_id = 20 } });
    try std.testing.expectEqual(client_protocol.Code.unknown_session, again.rejected);
}

test "repeat leaves a queued blob and unknown or foreign sessions alone" {
    var ctx: file.TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 20;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "x" } });
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .repeat = .{ .session_id = 20, .retry_time = 60, .attempted = false } });
    const before = try std.testing.allocator.dupe(u8, (try st.replay_queue.peek()).?);
    defer std.testing.allocator.free(before);

    const queued = try ctx.ctrl.applyIndexOp(&st, .{
        .repeat = .{ .session_id = 20, .retry_time = 999, .attempted = true },
    });
    try std.testing.expectEqual(client_protocol.Code.unknown_session, queued.rejected);
    try std.testing.expectEqual(@as(?u64, 60), try st.replay_queue.peekRetryTime());

    const foreign_id = (@as(u128, 2) << 104) | 20;
    const foreign = try ctx.ctrl.applyIndexOp(&st, .{
        .repeat = .{ .session_id = foreign_id, .retry_time = 500, .attempted = true },
    });
    try std.testing.expectEqual(client_protocol.Code.foreign_index, foreign.rejected);

    const unknown = try ctx.ctrl.applyIndexOp(&st, .{
        .repeat = .{ .session_id = 999, .retry_time = 400, .attempted = true },
    });
    try std.testing.expectEqual(client_protocol.Code.unknown_session, unknown.rejected);

    try std.testing.expectEqual(@as(usize, 1), st.replay_queue.count());
    try std.testing.expectEqualSlices(u8, before, (try st.replay_queue.peek()).?);
}

test "the registry is filled from the config" {
    var ctx: file.TestController = .{};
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

test "compensator ids are taken from the config" {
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
                .id = 7,
                .conns = &.{.{ .host = "10.0.0.1", .port = 1 }},
                .policy = .{
                    .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
                    .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
                },
            },
            entry{
                .name = "bravo",
                .id = 65535,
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
                .id = 3,
                .conns = &.{.{ .host = "10.0.0.4", .port = 3 }},
                .policy = .{
                    .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
                    .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
                },
                .backpressure = .ignore_red,
            },
        } },
    };

    var ctrl: file.Controller = undefined;
    try ctrl.init(std.testing.allocator, &cfg);
    defer ctrl.deinit();

    try std.testing.expectEqual(@as(u16, 7), ctrl.compensatorIdOf("alpha"));
    try std.testing.expectEqual(@as(u16, 65535), ctrl.compensatorIdOf("bravo"));
    try std.testing.expectEqual(@as(u16, 3), ctrl.compensatorIdOf("zulu"));
    try std.testing.expectEqualStrings("alpha", ctrl.compensatorNameOf(7).?);
    try std.testing.expectEqualStrings("bravo", ctrl.compensatorNameOf(65535).?);
    try std.testing.expectEqualStrings("zulu", ctrl.compensatorNameOf(3).?);
    try std.testing.expect(ctrl.compensatorNameOf(0) == null);
    try std.testing.expect(ctrl.compensatorNameOf(2) == null);

    // The digest covers names, ids and addresses in name order; two hosts
    // handing the same document to `init` derive the same bytes.
    const first = ctrl.compensators_digest;

    var twin: file.Controller = undefined;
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
            .id = 65535,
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

    var other: file.Controller = undefined;
    try other.init(std.testing.allocator, &shuffled);
    defer other.deinit();
    try std.testing.expect(!std.mem.eql(u8, &first, &other.compensators_digest));

    // Policy and backpressure shape no number and no address, so they stay out.
    var retuned = cfg;
    retuned.compensators = .{ .entries = &.{
        entry{
            .name = "alpha",
            .id = 7,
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

    var third: file.Controller = undefined;
    try third.init(std.testing.allocator, &retuned);
    defer third.deinit();
    try std.testing.expectEqualSlices(u8, &first, &third.compensators_digest);

    // Changing only the id changes the digest.
    var reidentified = cfg;
    var changed = cfg.compensators.entries[0];
    changed.id = 8;
    reidentified.compensators = .{ .entries = &.{
        changed,
        cfg.compensators.entries[1],
        cfg.compensators.entries[2],
    } };

    var fourth: file.Controller = undefined;
    try fourth.init(std.testing.allocator, &reidentified);
    defer fourth.deinit();
    try std.testing.expect(!std.mem.eql(u8, &first, &fourth.compensators_digest));
}

test "unknown compensators are rejected before any state change" {
    var ctx: file.TestController = .{};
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
    var ctx: file.TestController = .{};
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
    _ = try ctx.ctrl.applyIndexOp(&first, .{ .repeat = .{ .session_id = 100, .retry_time = 60, .attempted = false } });
    _ = try ctx.ctrl.applyIndexOp(&second, .{ .repeat = .{ .session_id = 100, .retry_time = 60, .attempted = false } });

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
    var ctx: file.TestController = .{};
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
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .repeat = .{ .session_id = 41, .retry_time = 60, .attempted = false } });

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
    var ctx: file.TestController = .{};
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
    var ctx: file.TestController = .{};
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
    var ctx: file.TestController = .{};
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
    var ctx: file.TestController = .{};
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

test "session ownership is runtime-only and starts unowned" {
    var ctx: file.TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 60;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "x" } });
    const session = st.sessions.get(60).?;
    try std.testing.expectEqual(state.Session.no_owner, session.owner_conn_idx);
    try std.testing.expectEqual(@as(u32, 0), session.owner_generation);

    var first: std.ArrayList(u8) = .empty;
    defer first.deinit(std.testing.allocator);
    try ctx.ctrl.dumpIndexState(&st, &.{}, &first);

    session.owner_conn_idx = 2;
    session.owner_generation = 9;
    var second: std.ArrayList(u8) = .empty;
    defer second.deinit(std.testing.allocator);
    try ctx.ctrl.dumpIndexState(&st, &.{}, &second);
    try std.testing.expectEqualSlices(u8, first.items, second.items);

    var loaded = try ctx.ctrl.loadIndexState(first.items);
    defer ctx.ctrl.deinitLoadedIndex(&loaded);
    const restored = loaded.st.sessions.get(60).?;
    try std.testing.expectEqual(state.Session.no_owner, restored.owner_conn_idx);
    try std.testing.expectEqual(@as(u32, 0), restored.owner_generation);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const clone = try ctx.ctrl.cloneIndexState(&st, arena.allocator());
    const copied = clone.sessions.get(60).?;
    try std.testing.expectEqual(state.Session.no_owner, copied.owner_conn_idx);
    try std.testing.expectEqual(@as(u32, 0), copied.owner_generation);

    st.state = 61;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .repeat = .{
        .session_id = 60,
        .retry_time = 100,
        .attempted = false,
    } });
    const reactivated = (try ctx.ctrl.popReplayHead(&st)).?;
    try std.testing.expectEqual(state.Session.no_owner, reactivated.session.owner_conn_idx);
    try std.testing.expectEqual(@as(u32, 0), reactivated.session.owner_generation);
}

test "the replay blob is the head plus the session bytes" {
    var ctx: file.TestController = .{};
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
    var ctx: file.TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var st: state.IndexState = undefined;
    try ctx.ctrl.initIndexState(&st);
    defer ctx.ctrl.deinitIndexState(&st);

    st.state = 70;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .create = .{ .compensator = "marker", .payload = "x" } });
    st.state = 71;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .repeat = .{ .session_id = 70, .retry_time = 60, .attempted = false } });

    const old = (try st.replay_queue.removeSessionId(70)).?;
    defer std.testing.allocator.free(old);
    try std.testing.expectEqual(@as(usize, 0), st.replay_queue.count());

    std.mem.writeInt(u64, old[0..8], 12345, .little);
    try st.replay_queue.push(old);
    try std.testing.expectEqual(@as(?u64, 12345), try st.replay_queue.peekRetryTime());
}

test "dump and load preserve the queue order" {
    var ctx: file.TestController = .{};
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
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .repeat = .{ .session_id = 80, .retry_time = 200, .attempted = false } });
    st.state = 83;
    _ = try ctx.ctrl.applyIndexOp(&st, .{ .repeat = .{ .session_id = 81, .retry_time = 100, .attempted = false } });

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
    var ctx: file.TestController = .{};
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
    var ctx: file.TestController = .{};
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
    var ctx: file.TestController = .{};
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
    var ctx: file.TestController = .{};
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

fn testControllerWalPath(
    ctrl: *file.Controller,
    host_idx: u8,
    index_idx: u16,
    tag: u128,
) ![:0]u8 {
    try ctrl.ensureIndexDir(index_idx);
    const dir = try ctrl.indexDirPath(index_idx);
    defer ctrl.allocator.free(dir);
    return wal.walPath(ctrl.allocator, dir, host_idx, index_idx, tag);
}

fn testCountOpenFds() !usize {
    const raw = std.os.linux.open("/proc/self/fd", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    const errno = std.os.linux.errno(raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    const fd: posix.fd_t = @intCast(raw);
    defer _ = std.os.linux.close(fd);

    var count: usize = 0;
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const res = std.os.linux.getdents64(fd, buf[0..].ptr, buf.len);
        const e = std.os.linux.errno(res);
        if (e != .SUCCESS) return std.posix.unexpectedErrno(e);
        if (res == 0) break;
        var offset: usize = 0;
        while (offset < res) {
            const entry: *std.os.linux.dirent64 = @ptrCast(@alignCast(&buf[offset]));
            count += 1;
            offset += entry.reclen;
        }
    }
    return count;
}

fn testWriteBytesAt(path: [:0]const u8, bytes: []const u8, offset: u64) !void {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    var held = res_handle.adopt(@intCast(fd_raw));
    defer _ = res_handle.close(&held);
    try res_handle.pwriteAll(res_handle.borrow(&held), bytes, offset);
}

fn testExpectedTailIoError(stage: file.TailIoStage) anyerror {
    return switch (stage) {
        .none => unreachable,
        .open => error.TailOpen,
        .read => error.TailRead,
        .write => error.TailWrite,
        .truncate => error.TailTruncate,
        .sync => error.TailSync,
    };
}

const TestWriterState = struct {
    current: u64,
    cursor: u32,
    flushed_upto: u64,
    flushed_state: u128,
    flushed_crc: u32,
    head: u128,
    path_ptr: usize,
};

fn testCaptureWriterState(writer: *const wal.WalWriteFile) TestWriterState {
    return .{
        .current = writer.current,
        .cursor = writer.cursor,
        .flushed_upto = writer.flushed_upto,
        .flushed_state = writer.flushed_state,
        .flushed_crc = writer.flushed_crc,
        .head = writer.head,
        .path_ptr = if (writer.path) |path| @intFromPtr(path.ptr) else 0,
    };
}

fn testExpectWriterState(writer: *const wal.WalWriteFile, want: TestWriterState) !void {
    try std.testing.expectEqual(want.current, writer.current);
    try std.testing.expectEqual(want.cursor, writer.cursor);
    try std.testing.expectEqual(want.flushed_upto, writer.flushed_upto);
    try std.testing.expectEqual(want.flushed_state, writer.flushed_state);
    try std.testing.expectEqual(want.flushed_crc, writer.flushed_crc);
    try std.testing.expectEqual(want.head, writer.head);
    const path_ptr = if (writer.path) |path| @intFromPtr(path.ptr) else 0;
    try std.testing.expectEqual(want.path_ptr, path_ptr);
}

/// Restarts a shmem fixture's controller over the same WAL directory. With
/// `keep_battery` false the fixture battery is removed by `deinit`, which is
/// the tmpfs loss a reboot causes; with true the battery file is left in place
/// so its live tail survives the controller restart like an abnormal exit.
fn testRestartShmemFixture(fixture: *file.WalFixture, keep_battery: bool) !void {
    const shm_ptr = &fixture.cfg.wal.shmem.shm;
    if (keep_battery) {
        const saved = shm_ptr.*;
        // Hide the fixture prefix from `releaseWalBattery`, which otherwise
        // unlinks the tmpfs file with its sidecar.
        shm_ptr.* = "";
        fixture.ctrl.deinit();
        shm_ptr.* = saved;
    } else {
        fixture.ctrl.deinit();
    }
    try fixture.ctrl.init(std.testing.allocator, &fixture.cfg);
}

test "delete removes a wal file and treats a missing one as success" {
    var fixture: file.WalFixture = undefined;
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
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try std.testing.expectError(error.FileNotFound, fixture.ctrl.walOpenWrite(0, 0, 0x99));
    try std.testing.expectError(error.FileNotFound, fixture.ctrl.walOpenRead(0, 0, 0x99));
}

test "a triple owns at most one live writer" {
    var fixture: file.WalFixture = undefined;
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
    var fixture: file.WalFixture = undefined;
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
    const path = try testControllerWalPath(&fixture.ctrl, 0, 0, 0x61);
    defer std.testing.allocator.free(path);
    const writer = try fixture.ctrl.walAdoptWrite(0, 0, 0, 0x61, path, try fixture.create(0, 0, 0x61));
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
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // A rotated file: the clone state Y is the anchor its first record chains
    // from, never the name tag.
    const path = try testControllerWalPath(&fixture.ctrl, 0, 1, 0x40);
    defer std.testing.allocator.free(path);
    const writer = try fixture.ctrl.walAdoptWrite(0, 1, 0, 0x40, path, try fixture.create(0, 1, 0x40));
    try std.testing.expectEqual(@as(u128, 0x40), writer.head);

    const header = writer.headers[0];
    try std.testing.expectEqual(@as(u64, 0), header.buffer_seq);
    try std.testing.expectEqual(@as(u32, 0), header.data_len);
    try std.testing.expectEqual(@as(u32, 0), header.flags);
    // The empty block's fold is the CRC of nothing, not the register seed.
    try std.testing.expectEqual(@as(u32, 0), header.crc_running);
    try std.testing.expectEqual(@as(u128, 0x40), header.last_state);

    // A brand-new data set: the empty state, on its own temp ring.
    const fresh_path = try testControllerWalPath(&fixture.ctrl, 0, 0, 0);
    defer std.testing.allocator.free(fresh_path);
    const fresh = try fixture.ctrl.walAdoptWrite(0, 0, 1, 0, fresh_path, try fixture.create(0, 0, 0));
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
    var fixture: file.WalFixture = undefined;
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
        var ctrl: file.Controller = undefined;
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
        var ctrl: file.Controller = undefined;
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
    try std.testing.expect(file.directFailure(.INVAL));
    try std.testing.expect(file.directFailure(.OPNOTSUPP));
    // A missing file is still a missing file; the direct story never hides it.
    try std.testing.expect(!file.directFailure(.NOENT));
    try std.testing.expect(!file.directFailure(.ACCES));
}

test "a leaf whose lba the declared alignment cannot take is refused" {
    var fixture: file.WalFixture = undefined;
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
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const fd = try fixture.create(0, 0, 0x72);
    _ = std.os.linux.close(fd);

    fixture.ctrl.test_fail_direct_io = true;
    try std.testing.expectError(error.WalDirectUnsupported, fixture.ctrl.walOpenWrite(0, 0, 0x72));
    try std.testing.expectError(error.WalDirectUnsupported, fixture.ctrl.walOpenRead(0, 0, 0x72));
}

test "the writer and the reader hold the leaf direct" {
    var fixture: file.WalFixture = undefined;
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

test "temporary tail write writes exact current-slot bytes and truncates the old suffix" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Base zero: a fresh writer's first partial buffer, with a longer stale
    // suffix already in the file that the tail write must shorten.
    const tag0: u128 = 0x80;
    const created0 = try fixture.create(0, 0, tag0);
    _ = std.os.linux.close(created0);
    const path0 = try testControllerWalPath(&fixture.ctrl, 0, 0, tag0);
    defer allocator.free(path0);
    const writer0 = try fixture.ctrl.walOpenWrite(0, 0, tag0);
    defer fixture.ctrl.closeWalWrite(0, writer0);

    var op0: [48]u8 = @splat(0x31);
    try writer0.write(tag0 + 1, tag0, &op0);
    const cursor0 = writer0.cursor;
    try std.testing.expect(cursor0 > 0 and cursor0 < fixture.cfg.wal.lba());
    const tail0 = try allocator.dupe(u8, writer0.bufferData(0)[0..cursor0]);
    defer allocator.free(tail0);

    const stale: [300]u8 = @splat(0xEE);
    try testWriteBytesAt(path0, &stale, 0);
    const state0 = testCaptureWriterState(writer0);
    try fixture.ctrl.writeWalTail(writer0);
    try testExpectWriterState(writer0, state0);

    const bytes0 = try fixture.ctrl.readWholeFile(path0);
    defer allocator.free(bytes0);
    try std.testing.expectEqual(@as(usize, cursor0), bytes0.len);
    try std.testing.expectEqualSlices(u8, tail0, bytes0);

    // Nonzero base: a full first buffer flushed aligned, then a tail in the
    // second buffer. The file receives exactly the tail bytes, no header.
    const tag1: u128 = 0x81;
    const created1 = try fixture.create(0, 1, tag1);
    _ = std.os.linux.close(created1);
    const path1 = try testControllerWalPath(&fixture.ctrl, 0, 1, tag1);
    defer allocator.free(path1);
    const writer = try fixture.ctrl.walOpenWrite(0, 1, tag1);
    defer fixture.ctrl.closeWalWrite(
        wal.areaIndex(0, 1, fixture.cfg.wal.hosts()),
        writer,
    );

    const lba: usize = fixture.cfg.wal.lba();
    var fill_len: usize = lba;
    while (wal.framedLen(fill_len) > lba) fill_len -= 1;
    try std.testing.expectEqual(lba, wal.framedLen(fill_len));
    const fill_data = try allocator.alloc(u8, fill_len);
    defer allocator.free(fill_data);
    for (fill_data, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 3);
    try writer.write(tag1 + 1, tag1, fill_data);
    try std.testing.expectEqual(@as(u64, 1), writer.current);
    try std.testing.expectEqual(@as(u32, 0), writer.cursor);

    flushSyncToFile(writer);

    var tail_op: [50]u8 = @splat(0x41);
    try writer.write(tag1 + 2, tag1 + 1, &tail_op);
    const base: u64 = writer.current * @as(u64, writer.lba);
    try std.testing.expectEqual(@as(u64, lba), base);
    const cursor = writer.cursor;
    try std.testing.expect(cursor > 0 and cursor < lba);
    const tail = try allocator.dupe(u8, writer.bufferData(writer.current)[0..cursor]);
    defer allocator.free(tail);

    // Extend the file past the new end so the ftruncate is observable.
    const old_suffix: [512]u8 = @splat(0xCC);
    try testWriteBytesAt(path1, &old_suffix, base);
    try std.testing.expectEqual(base + old_suffix.len, try res_handle.fileSize(res_handle.borrow(&writer.fd)));

    const writer_state = testCaptureWriterState(writer);
    try fixture.ctrl.writeWalTail(writer);
    try testExpectWriterState(writer, writer_state);

    const bytes = try fixture.ctrl.readWholeFile(path1);
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, @intCast(base + cursor)), bytes.len);
    try std.testing.expectEqualSlices(u8, tail, bytes[@intCast(base)..]);
}

fn testFillWalOp(op: []u8, state_idx: u128) void {
    const seed: u8 = @truncate(state_idx);
    for (op, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% seed +% 1);
}

fn testAppendWalRecord(
    allocator: std.mem.Allocator,
    bytes: *std.ArrayList(u8),
    state_idx: u128,
    op_len: usize,
) !void {
    const op = try allocator.alloc(u8, op_len);
    defer allocator.free(op);
    testFillWalOp(op, state_idx);
    const record = try wal.encodeRecord(allocator, state_idx, op);
    defer allocator.free(record);
    try bytes.appendSlice(allocator, record);
}

const TestCollectedWalRecord = struct {
    state_idx: u128,
    op: []u8,
};

fn testCollectWalRecords(
    allocator: std.mem.Allocator,
    reader: *wal.WalReadFile,
) !std.ArrayList(TestCollectedWalRecord) {
    var list: std.ArrayList(TestCollectedWalRecord) = .empty;
    errdefer {
        for (list.items) |record| allocator.free(record.op);
        list.deinit(allocator);
    }

    const process = try reader.beginRead(allocator, .read_all);
    defer reader.endRead(allocator, process);

    var pending = try process.advance();
    while (!process.done) {
        if (pending) |request| {
            const at: posix.off_t = @intCast(request.offset);
            const res = std.os.linux.pread(reader.fd, request.dst.ptr, request.dst.len, at);
            const errno = std.os.linux.errno(res);
            if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
            process.consume(res);
            pending = null;
        }
        while (try process.nextRecord()) |record| {
            const op = try allocator.dupe(u8, record.op);
            errdefer allocator.free(op);
            try list.append(allocator, .{ .state_idx = record.state_idx, .op = op });
        }
        if (process.done) break;
        pending = try process.advance();
    }
    return list;
}

fn testFreeCollectedWalRecords(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(TestCollectedWalRecord),
) void {
    for (list.items) |record| allocator.free(record.op);
    list.deinit(allocator);
}

fn testTailHeader(data_len: u32, seq: u64, crc: u32, last_state: u128) wal.BufferHeader {
    return .{
        .data_len = data_len,
        .flags = 0,
        .buffer_seq = seq,
        .crc_running = crc,
        .snapshot_in_progress = 0,
        .new_wal_buffer_idx = 0,
        .last_state = last_state,
        .target_state = 0,
        ._pad_tail = @splat(0),
    };
}

fn testClearSlot(area: wal.Area, lba: u32, ordinal: u64, header: wal.BufferHeader, data_byte: u8) void {
    const slot = wal.bufferIdx(ordinal, @intCast(area.headers.len));
    area.headers[slot] = header;
    @memset(area.data[slot * @as(usize, lba) ..][0..lba], data_byte);
}

test "temporary tail read returns an unaligned range shorter than an lba" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const tag: u128 = 0x90;
    const created = try fixture.create(0, 0, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, 0, 0, tag);
    defer allocator.free(path);

    var payload: [2000]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i *% 29 +% 5);
    try testWriteBytesAt(path, &payload, 0);

    const lba: usize = fixture.cfg.wal.lba();
    const offset: usize = lba + 7;
    var dst: [333]u8 = @splat(0);
    try fixture.ctrl.readWalTail(path, @intCast(offset), &dst);
    try std.testing.expect(dst.len < lba);
    try std.testing.expectEqualSlices(u8, payload[offset..][0..dst.len], &dst);

    // The last bytes of the file, also unaligned and shorter than an LBA.
    var last: [37]u8 = @splat(0);
    try fixture.ctrl.readWalTail(path, payload.len - last.len, &last);
    try std.testing.expectEqualSlices(u8, payload[payload.len - last.len ..], &last);
}

test "temporary tail I/O failures close the descriptor and leave writer state untouched" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const tag: u128 = 0x91;
    const created = try fixture.create(0, 0, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, 0, 0, tag);
    defer allocator.free(path);
    const writer = try fixture.ctrl.walOpenWrite(0, 0, tag);
    defer fixture.ctrl.closeWalWrite(0, writer);

    var op: [80]u8 = @splat(0x51);
    try writer.write(tag + 1, tag, &op);
    const base: u64 = writer.current * @as(u64, writer.lba);
    const stale: [300]u8 = @splat(0xAA);
    try testWriteBytesAt(path, &stale, base);
    const size_before = try res_handle.fileSize(res_handle.borrow(&writer.fd));

    const write_stages = [_]file.TailIoStage{ .open, .write, .truncate, .sync };
    for (write_stages) |stage| {
        const writer_state = testCaptureWriterState(writer);
        const fds_before = try testCountOpenFds();
        fixture.ctrl.test_fail_tail_io = stage;
        try std.testing.expectError(testExpectedTailIoError(stage), fixture.ctrl.writeWalTail(writer));
        fixture.ctrl.test_fail_tail_io = .none;
        try std.testing.expectEqual(fds_before, try testCountOpenFds());
        try testExpectWriterState(writer, writer_state);
        if (stage == .open or stage == .write) {
            try std.testing.expectEqual(size_before, try res_handle.fileSize(res_handle.borrow(&writer.fd)));
        }
    }

    const read_stages = [_]file.TailIoStage{ .open, .read };
    for (read_stages) |stage| {
        var dst: [64]u8 = @splat(0x5A);
        const dst_before = dst;
        const fds_before = try testCountOpenFds();
        fixture.ctrl.test_fail_tail_io = stage;
        try std.testing.expectError(testExpectedTailIoError(stage), fixture.ctrl.readWalTail(path, 0, &dst));
        fixture.ctrl.test_fail_tail_io = .none;
        try std.testing.expectEqual(fds_before, try testCountOpenFds());
        try std.testing.expectEqualSlices(u8, &dst_before, &dst);
    }

    // A real open failure on both helpers maps to TailOpen, opens no
    // descriptor, and leaves the writer untouched.
    const missing = try std.fmt.allocPrintSentinel(allocator, "{s}/missing-tail.wal", .{fixture.dir}, 0);
    defer allocator.free(missing);
    const writer_state = testCaptureWriterState(writer);
    const fds_before = try testCountOpenFds();
    var ghost = writer.*;
    ghost.path = missing;
    try std.testing.expectError(error.TailOpen, fixture.ctrl.writeWalTail(&ghost));
    var dst: [16]u8 = @splat(0);
    try std.testing.expectError(error.TailOpen, fixture.ctrl.readWalTail(missing, 0, &dst));
    try std.testing.expectEqual(fds_before, try testCountOpenFds());
    try testExpectWriterState(writer, writer_state);

    // A path-less writer and an empty cursor are structured refusals too.
    var null_path = writer.*;
    null_path.path = null;
    try std.testing.expectError(error.TailNoPath, fixture.ctrl.writeWalTail(&null_path));
    var empty = writer.*;
    empty.cursor = 0;
    try std.testing.expectError(error.TailEmpty, fixture.ctrl.writeWalTail(&empty));
}

test "owned writer paths survive creation, adoption and retirement and are freed on every close" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Creation: the writer owns a copy of the exact path.
    const tag: u128 = 0xA0;
    const created = try fixture.create(0, 0, tag);
    _ = std.os.linux.close(created);
    const expected = try testControllerWalPath(&fixture.ctrl, 0, 0, tag);
    defer allocator.free(expected);
    const writer = try fixture.ctrl.walOpenWrite(0, 0, tag);
    try std.testing.expect(writer.path != null);
    try std.testing.expectEqualStrings(expected, writer.path.?);
    try std.testing.expect(@intFromPtr(writer.path.?.ptr) != @intFromPtr(expected.ptr));
    fixture.ctrl.closeWalWrite(0, writer);

    // Missing-file creation failure frees its temporary path before returning.
    try std.testing.expectError(error.FileNotFound, fixture.ctrl.walOpenWrite(0, 0, 0xBEEF));

    // Adoption: the writer duplicates the borrowed path and keeps its own
    // copy after the caller releases the original.
    const adopt_tag: u128 = 0xA1;
    const adopt_path = try testControllerWalPath(&fixture.ctrl, 0, 0, adopt_tag);
    const adopt_copy = try allocator.dupe(u8, adopt_path);
    defer allocator.free(adopt_copy);
    const adopted = try fixture.ctrl.walAdoptWrite(
        0,
        0,
        0,
        adopt_tag,
        adopt_path,
        try fixture.create(0, 0, adopt_tag),
    );
    try std.testing.expect(adopted.path != null);
    try std.testing.expectEqualStrings(adopt_path, adopted.path.?);
    try std.testing.expect(@intFromPtr(adopted.path.?.ptr) != @intFromPtr(adopt_path.ptr));
    allocator.free(adopt_path);
    try std.testing.expectEqualStrings(adopt_copy, adopted.path.?);
    fixture.ctrl.closeWalWrite(null, adopted);

    // Retirement frees the old writer's path while the replacement takes the
    // pair's registry slot.
    const old_tag: u128 = 0xA2;
    const old_created = try fixture.create(0, 0, old_tag);
    _ = std.os.linux.close(old_created);
    const old = try fixture.ctrl.walOpenWrite(0, 0, old_tag);
    const new_tag: u128 = 0xA3;
    const new_path = try testControllerWalPath(&fixture.ctrl, 0, 0, new_tag);
    defer allocator.free(new_path);
    const replacement = try fixture.ctrl.walAdoptWrite(
        0,
        0,
        0,
        new_tag,
        new_path,
        try fixture.create(0, 0, new_tag),
    );
    const old_fd = fixture.ctrl.retireWalWrite(0, old, replacement);
    var closing = old_fd;
    _ = fixture.ctrl.closeHeld(&closing);
    try std.testing.expectEqual(replacement, fixture.ctrl.wal_writers[0].?);
    fixture.ctrl.closeWalWrite(0, replacement);

    // Release frees the half-built writer's owned path too.
    const orphan = try allocator.create(wal.WalWriteFile);
    orphan.* = wal.WalWriteFile.init(
        .{},
        wal.Area.init(try fixture.ctrl.walArea(0), fixture.cfg.wal.buffers(), fixture.cfg.wal.lba()),
        fixture.cfg.wal,
        0,
        0,
        0,
    );
    orphan.path = try allocator.dupeSentinel(u8, "/tmp/released-wal", 0);
    fixture.ctrl.releaseWalWrite(orphan);

    // A live writer left registered is freed by controller deinit.
    const live_tag: u128 = 0xA4;
    const live_created = try fixture.create(0, 1, live_tag);
    _ = std.os.linux.close(live_created);
    _ = try fixture.ctrl.walOpenWrite(0, 1, live_tag);
}

test "writer ownership transfer frees paths and descriptors on allocation failure" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    const shm = file.testShmFor(dir) orelse return error.SkipZigTest;

    var cfg: config.Config = .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = shm, .dir = dir, .buffers = 4, .lba = config.kib(1) } },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };

    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var ctrl: file.Controller = undefined;
    try ctrl.init(failing.allocator(), &cfg);
    defer ctrl.deinit();
    defer failing.fail_index = std.math.maxInt(usize);

    // Warm the battery mapping and the direct-alignment probe so the only
    // allocations below are the path and the writer object itself.
    const warm_tag: u128 = 0xB0;
    const warm_path = try testControllerWalPath(&ctrl, 0, 0, warm_tag);
    defer allocator.free(warm_path);
    const warm_raw = std.os.linux.open(warm_path, .{ .ACCMODE = .RDWR, .CREAT = true, .DIRECT = true }, 0o644);
    const warm_errno = std.os.linux.errno(warm_raw);
    if (warm_errno != .SUCCESS) return std.posix.unexpectedErrno(warm_errno);
    _ = std.os.linux.close(@intCast(warm_raw));
    const warm_writer = try ctrl.walOpenWrite(0, 0, warm_tag);
    ctrl.closeWalWrite(0, warm_writer);

    // walOpenWrite: indexDirPath and walPath succeed, writer creation fails.
    const fail_tag: u128 = 0xB1;
    const fail_path = try testControllerWalPath(&ctrl, 0, 0, fail_tag);
    defer allocator.free(fail_path);
    const fail_raw = std.os.linux.open(fail_path, .{ .ACCMODE = .RDWR, .CREAT = true, .DIRECT = true }, 0o644);
    const fail_errno = std.os.linux.errno(fail_raw);
    if (fail_errno != .SUCCESS) return std.posix.unexpectedErrno(fail_errno);
    _ = std.os.linux.close(@intCast(fail_raw));

    const write_fds_before = try testCountOpenFds();
    failing.fail_index = failing.alloc_index + 2;
    try std.testing.expectError(error.OutOfMemory, ctrl.walOpenWrite(0, 0, fail_tag));
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(write_fds_before, try testCountOpenFds());

    // walAdoptWrite: the borrowed path duplicate succeeds, writer creation
    // fails; the duplicate is freed and the adopted fd is closed.
    const adopt_tag: u128 = 0xB2;
    const adopt_path = try testControllerWalPath(&ctrl, 0, 0, adopt_tag);
    defer allocator.free(adopt_path);
    const adopt_fds_before = try testCountOpenFds();
    const adopt_raw = std.os.linux.open(adopt_path, .{ .ACCMODE = .RDWR, .CREAT = true, .DIRECT = true }, 0o644);
    const adopt_errno = std.os.linux.errno(adopt_raw);
    if (adopt_errno != .SUCCESS) return std.posix.unexpectedErrno(adopt_errno);

    failing.fail_index = failing.alloc_index + 1;
    try std.testing.expectError(
        error.OutOfMemory,
        ctrl.walAdoptWrite(0, 0, 0, adopt_tag, adopt_path, @intCast(adopt_raw)),
    );
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(adopt_fds_before, try testCountOpenFds());
}

test "a shmem battery is a sized tmpfs file locked for the controller's life" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    const shm = file.testShmFor(dir) orelse return error.SkipZigTest;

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

    var ctrl: file.Controller = undefined;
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
    const shm = file.testShmFor(dir) orelse return error.SkipZigTest;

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

    var first: file.Controller = undefined;
    try first.init(allocator, &cfg);
    defer first.deinit();
    try first.acquireWalBattery();

    var second: file.Controller = undefined;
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
    if (file.testShmFor(dir) == null) return error.SkipZigTest;
    const shm = try std.fmt.allocPrint(allocator, "/dev/shm/mpy6a-sidecar-{s}.battery", .{tmp.sub_path[0..]});
    defer allocator.free(shm);
    defer file.testShmUnlink(shm);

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
        var ctrl: file.Controller = undefined;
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
    const blank = std.mem.zeroes([@sizeOf(file.BatteryMeta)]u8);
    try res_handle.writeAll(meta_fd, &blank);

    var second: file.Controller = undefined;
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

    var ctrl: file.Controller = undefined;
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
    if (file.testShmFor(dir) == null) return error.SkipZigTest;
    const shm = try std.fmt.allocPrint(allocator, "/dev/shm/mpy6a-reopen-{s}.battery", .{tmp.sub_path[0..]});
    defer allocator.free(shm);
    defer file.testShmUnlink(shm);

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
        var ctrl: file.Controller = undefined;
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
        var ctrl: file.Controller = undefined;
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

test "the index directory hosts every leaf of its own pair" {
    const allocator = std.testing.allocator;

    var fixture: file.RegistryFixture = undefined;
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

    var fixture: file.RegistryFixture = undefined;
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
    try file.writeRawFile(probe, "x");
}

test "an absent registry is null and the first rewrite creates one line" {
    const allocator = std.testing.allocator;

    var fixture: file.RegistryFixture = undefined;
    try fixture.init(1, 3);
    defer fixture.deinit();

    try std.testing.expectEqual(
        @as(?[]file.Controller.RegistryEntry, null),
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
    const raw = try file.readRawFile(registry);
    defer allocator.free(raw);
    try std.testing.expectEqualStrings(want, raw);

    const loaded = (try fixture.ctrl.loadRegistry(0)).?;
    defer fixture.ctrl.freeRegistry(loaded);
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqual(@as(u8, 0), loaded[0].host_idx);
    try std.testing.expectEqual(@as(u128, 42), loaded[0].state);
    try std.testing.expectEqualStrings(snapshot_path, loaded[0].snapshot_path);
    try std.testing.expectEqualStrings(wal_path, loaded[0].wal_path);

    const winning = file.Controller.lastLineFor(loaded, 0).?;
    try std.testing.expectEqual(@as(u128, 42), winning.state);
}

test "the rewrite compacts per host and drops inert hosts" {
    const allocator = std.testing.allocator;

    var fixture: file.RegistryFixture = undefined;
    try fixture.init(2, 3);
    defer fixture.deinit();

    try fixture.ctrl.ensureIndexDir(0);
    const registry = try fixture.ctrl.registryPath(0);
    defer allocator.free(registry);

    // A file naming a host the config no longer hosts, plus two hosted hosts.
    try file.writeRawFile(registry,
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

    try std.testing.expectEqual(@as(u128, 14), file.Controller.lastLineFor(loaded, 0).?.state);
    try std.testing.expectEqual(@as(u128, 2), file.Controller.lastLineFor(loaded, 1).?.state);
}

test "an unparseable registry line is the distinct fatality" {
    const allocator = std.testing.allocator;

    var fixture: file.RegistryFixture = undefined;
    try fixture.init(1, 3);
    defer fixture.deinit();

    try fixture.ctrl.ensureIndexDir(0);
    const registry = try fixture.ctrl.registryPath(0);
    defer allocator.free(registry);

    try file.writeRawFile(registry,
        \\{"host_idx":0,"snapshot_path":"s","wal_path":"w","state":1}
        \\not json at all
        \\
    );
    try std.testing.expectError(error.RegistryCorrupt, fixture.ctrl.loadRegistry(0));

    // A structurally valid line with a missing key is just as corrupt.
    try file.writeRawFile(registry, "{\"host_idx\":0,\"snapshot_path\":\"s\"}\n");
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

    var fixture: file.RegistryFixture = undefined;
    try fixture.init(1, 3);
    defer fixture.deinit();

    try fixture.ctrl.ensureIndexDir(0);
    const pending = try fixture.ctrl.registryPendingPath(0);
    defer allocator.free(pending);
    try file.writeRawFile(pending, "junk from a crashed procedure, plus a lot of it\n");

    try fixture.ctrl.rewriteRegistry(0, .{
        .host_idx = 0,
        .snapshot_path = @constCast("s"),
        .wal_path = @constCast("w"),
        .state = 7,
    });

    const registry = try fixture.ctrl.registryPath(0);
    defer allocator.free(registry);
    const fixed = try file.readRawFile(registry);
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

    var fixture: file.RegistryFixture = undefined;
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
    const raw = try file.readRawFile(registry);
    defer allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "18446744073709563960") != null);
}

test "the cross-task and snapshot pools are independent on one controller" {
    var fixture: file.WalFixture = undefined;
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

    var fixture: file.WalFixture = undefined;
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
    try std.testing.expectEqual(file.SnapshotPhase.create_sent, job.phase);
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

    var ctrl: file.Controller = undefined;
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
        ctrl: *file.Controller,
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
    var fixture: file.WalFixture = undefined;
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
    var fixture: file.WalFixture = undefined;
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

test "crash row create reply to mark: the pair is ordinary" {
    var f: file.PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const before = file.pmemPair(&f, 0, 0);
    file.fillViews(before, 0x11, 0xA0);

    const result = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(file.isOrdinary(result));

    const after = file.pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, before.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(before.headers),
        std.mem.sliceAsBytes(after.headers),
    );
    try std.testing.expectEqual(@as(u8, 0), file.pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "crash row mark to line commit: the migration aborts and nothing is copied" {
    var f: file.PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const pair = file.pmemPair(&f, 0, 0);
    file.fillViews(pair, 0x11, 0xA0);
    const temp = file.pmemTemp(&f, 1);
    file.fillViews(temp, 0x22, 0x900);

    try f.ctrl.publishAdoptionMark(0, 0, 1, 0x900);
    // The winning line is still the previous pair's.
    try file.writeRegistryLine(&f, 0, 0, 0x800, 0x800, 0x810);

    const result = try f.ctrl.runAdoptionRule(0, 0);
    switch (result) {
        .aborted => |abort| {
            try std.testing.expectEqual(@as(u32, 1), abort.k);
            try std.testing.expectEqual(@as(u128, 0x900), abort.tag);
        },
        else => return error.TestUnexpectedResult,
    }

    // The pair still bears only its old chain, and the mark is gone.
    const after = file.pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, pair.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(pair.headers),
        std.mem.sliceAsBytes(after.headers),
    );
    try std.testing.expectEqual(@as(u8, 0), file.pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "crash row line commit to copy: the adoption re-copies ring k" {
    var f: file.PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const pair = file.pmemPair(&f, 0, 0);
    file.fillViews(pair, 0x11, 0xA0);
    const temp = file.pmemTemp(&f, 1);
    file.fillViews(temp, 0x22, 0x900);

    try f.ctrl.publishAdoptionMark(0, 0, 1, 0x900);
    // The line names the migrating pair: its WAL leaf carries the marked tag.
    try file.writeRegistryLine(&f, 0, 0, 0x900, 0x900, 0x910);

    const result = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(file.isAdopted(result));

    const after = file.pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, temp.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(temp.headers),
        std.mem.sliceAsBytes(after.headers),
    );
    try std.testing.expectEqual(@as(u8, 0), file.pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "crash row mid-copy: the adoption finishes the torn pair area forward" {
    var f: file.PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const pair = file.pmemPair(&f, 0, 0);
    file.fillViews(pair, 0x11, 0xA0);
    const temp = file.pmemTemp(&f, 1);
    file.fillViews(temp, 0x22, 0x900);

    // The copy started and tore: the first half of both arrays landed.
    const half = pair.data.len / 2;
    @memcpy(pair.data[0..half], temp.data[0..half]);
    @memcpy(
        std.mem.sliceAsBytes(pair.headers[0..2]),
        std.mem.sliceAsBytes(temp.headers[0..2]),
    );

    try f.ctrl.publishAdoptionMark(0, 0, 1, 0x900);
    try file.writeRegistryLine(&f, 0, 0, 0x900, 0x900, 0x910);

    const result = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(file.isAdopted(result));

    const after = file.pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, temp.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(temp.headers),
        std.mem.sliceAsBytes(after.headers),
    );
    try std.testing.expectEqual(@as(u8, 0), file.pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "crash row copy to mark clear: the repeated copy is a no-op" {
    var f: file.PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const pair = file.pmemPair(&f, 0, 0);
    const temp = file.pmemTemp(&f, 1);
    file.fillViews(temp, 0x22, 0x900);
    @memcpy(pair.data, temp.data);
    @memcpy(std.mem.sliceAsBytes(pair.headers), std.mem.sliceAsBytes(temp.headers));

    try f.ctrl.publishAdoptionMark(0, 0, 1, 0x900);
    try file.writeRegistryLine(&f, 0, 0, 0x900, 0x900, 0x910);

    const first = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(file.isAdopted(first));
    try std.testing.expectEqual(@as(u8, 0), file.pmemMark(&f, 0, 0).snapshot_in_progress);

    // The crash between the copy and the clear leaves the mark set; the second
    // run repeats the copy, which is the same bytes.
    try f.ctrl.publishAdoptionMark(0, 0, 1, 0x900);
    const second = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(file.isAdopted(second));

    const after = file.pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, temp.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(temp.headers),
        std.mem.sliceAsBytes(after.headers),
    );
    try std.testing.expectEqual(@as(u8, 0), file.pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "crash row post-swap: the new pair is ordinary" {
    var f: file.PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const pair = file.pmemPair(&f, 0, 0);
    file.fillViews(pair, 0x33, 0x910);
    try file.writeRegistryLine(&f, 0, 0, 0x900, 0x900, 0x910);

    const result = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(file.isOrdinary(result));

    const after = file.pmemPair(&f, 0, 0);
    try std.testing.expectEqualSlices(u8, pair.data, after.data);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.sliceAsBytes(pair.headers),
        std.mem.sliceAsBytes(after.headers),
    );
}

/// Synchronously drains a writer's flush batches into its own file.
fn flushSyncToFile(writer: *wal.WalWriteFile) void {
    while (writer.nextFlush()) |op| {
        var done: usize = 0;
        while (done < op.data.len) {
            const at: posix.off_t = @intCast(op.offset + done);
            const res = std.os.linux.pwrite(
                res_handle.borrow(&writer.fd),
                op.data[done..].ptr,
                op.data.len - done,
                at,
            );
            const errno = std.os.linux.errno(res);
            if (errno != .SUCCESS) {
                writer.onFlushDone(.{ .err = errno });
                return;
            }
            if (res == 0) {
                writer.onFlushDone(.{ .err = .IO });
                return;
            }
            done += res;
        }
        writer.onFlushDone(.{ .ok = op.data.len });
    }
}

fn writeSyncToFile(writer: *wal.WalWriteFile, state_idx: u128, floor: u128, op: []u8) !void {
    try writer.write(state_idx, floor, op);
    flushSyncToFile(writer);
}

test "the bring-tail recovers the inter-write cut's surplus record" {
    var f: file.PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const old_tag: u128 = 8;
    const x: u128 = 9;
    const y: u128 = 10;
    const k: u32 = 0;

    const opened = try file.pmemCreateFile(&f, 0, 0, old_tag);
    _ = std.os.linux.close(opened);
    const old = try f.ctrl.walOpenWrite(0, 0, old_tag);

    var op9 = file.tailOp(9);
    var op10 = file.tailOp(10);
    var op11 = file.tailOp(11);
    var op12 = file.tailOp(12);
    var op13 = file.tailOp(13);
    try writeSyncToFile(old, 9, old.head, &op9);
    try writeSyncToFile(old, 10, 9, &op10);

    // The window: the new writer runs on temp ring 0, its file named `X` and
    // its chain anchored at the clone state `Y`.
    const new_path = try testControllerWalPath(&f.ctrl, 0, 0, x);
    defer f.ctrl.allocator.free(new_path);
    const new = try f.ctrl.walAdoptWrite(0, 0, k, y, new_path, try file.pmemCreateFile(&f, 0, 0, x));
    try f.ctrl.publishAdoptionMark(0, 0, k, x);

    try writeSyncToFile(new, 11, new.head, &op11);
    try writeSyncToFile(old, 11, old.head, &op11);
    try writeSyncToFile(new, 12, new.head, &op12);
    try writeSyncToFile(old, 12, old.head, &op12);
    // The cut: new first, old never.
    try writeSyncToFile(new, 13, new.head, &op13);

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
    try std.testing.expectEqual(@as(u128, 12), reopened.head);
    const head_before = reopened.head;

    var tail = file.Controller.TailSink.init(std.testing.allocator);
    defer tail.deinit();
    try f.ctrl.bringTail(0, 0, k, x, reopened, head_before, &tail);

    // The seek delivers the floor's own record (already old-side) and the
    // surplus; only the surplus is appended.
    try std.testing.expectEqual(@as(usize, 2), tail.records.items.len);
    try std.testing.expectEqual(@as(u128, 12), tail.records.items[0].state_idx);
    try std.testing.expectEqual(@as(u128, 13), tail.records.items[1].state_idx);
    try std.testing.expectEqual(@as(u128, 13), reopened.head);

    // The old chain now replays every record the new side had, once each.
    var collected = file.Controller.TailSink.init(std.testing.allocator);
    defer collected.deinit();
    {
        const reader = try f.ctrl.walOpenRead(0, 0, old_tag);
        defer f.ctrl.walCloseRead(reader);
        const process = try reader.beginRead(std.testing.allocator, .read_all);
        defer reader.endRead(std.testing.allocator, process);

        var pending = try process.advance();
        while (!process.done) {
            if (pending) |request| {
                const at: posix.off_t = @intCast(request.offset);
                const res = std.os.linux.pread(reader.fd, request.dst.ptr, request.dst.len, at);
                const errno = std.os.linux.errno(res);
                if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
                process.consume(res);
                pending = null;
            }
            while (try process.nextRecord()) |record| {
                try collected.record(record.state_idx, record.op);
            }
            if (process.done) break;
            pending = try process.advance();
        }
    }
    try std.testing.expectEqual(@as(usize, 5), collected.records.items.len);
    for (collected.records.items, 0..) |record, i| {
        try std.testing.expectEqual(@as(u128, @intCast(9 + i)), record.state_idx);
    }

    // The chain continues: the floor is the head it just reached.
    var op14 = file.tailOp(14);
    try writeSyncToFile(reopened, 14, reopened.head, &op14);
    try std.testing.expectEqual(@as(u128, 14), reopened.head);
    try std.testing.expectEqual(@as(u8, 0), file.pmemMark(&f, 0, 0).snapshot_in_progress);
}

test "the bring-tail's empty delivery is a no-op" {
    var f: file.PmemFixture = undefined;
    try f.init(1);
    defer f.deinit();

    const old_tag: u128 = 8;
    const x: u128 = 9;
    const y: u128 = 10;

    const opened = try file.pmemCreateFile(&f, 0, 0, old_tag);
    _ = std.os.linux.close(opened);
    const old = try f.ctrl.walOpenWrite(0, 0, old_tag);
    var op9 = file.tailOp(9);
    var op10 = file.tailOp(10);
    try writeSyncToFile(old, 9, old.head, &op9);
    try writeSyncToFile(old, 10, 9, &op10);

    // The window opened (mark, mint) but the composite never served.
    const new_path = try testControllerWalPath(&f.ctrl, 0, 0, x);
    defer f.ctrl.allocator.free(new_path);
    const new = try f.ctrl.walAdoptWrite(0, 0, 0, y, new_path, try file.pmemCreateFile(&f, 0, 0, x));
    try f.ctrl.publishAdoptionMark(0, 0, 0, x);
    f.ctrl.closeWalWrite(null, new);
    try f.reopen();

    const adoption = try f.ctrl.runAdoptionRule(0, 0);
    try std.testing.expect(std.meta.activeTag(adoption) == .aborted);

    const reopened = try f.ctrl.walOpenWrite(0, 0, old_tag);
    const size_before = try res_handle.fileSize(res_handle.borrow(&reopened.fd));
    try std.testing.expectEqual(@as(u128, 10), reopened.head);

    var tail = file.Controller.TailSink.init(std.testing.allocator);
    defer tail.deinit();
    try f.ctrl.bringTail(0, 0, 0, x, reopened, reopened.head, &tail);

    try std.testing.expectEqual(@as(usize, 0), tail.records.items.len);
    try std.testing.expectEqual(@as(u128, 10), reopened.head);
    try std.testing.expectEqual(size_before, try res_handle.fileSize(res_handle.borrow(&reopened.fd)));

    // And the writer still serves.
    var op11 = file.tailOp(11);
    try writeSyncToFile(reopened, 11, reopened.head, &op11);
}

test "startup writer and reader recover a P > 0 tail and replay it" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x500;
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, tag + 1, 30);
    try testAppendWalRecord(allocator, &records, tag + 2, 44);
    const file_bytes = records.items;
    const p: u32 = @intCast(file_bytes.len);
    try testWriteBytesAt(path, file_bytes, 0);

    const lba = fixture.cfg.wal.lba();
    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
    const slot = wal.bufferIdx(0, fixture.cfg.wal.buffers());
    const expected = testTailHeader(p, 0, blog.crc32c.hardwareCrc32C(file_bytes), tag + 2);

    // Writer startup: the zero battery is minted first, then the file tail
    // overwrites the freshly minted terminator.
    const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
    try std.testing.expectEqual(expected, area.headers[slot]);
    try std.testing.expectEqualSlices(u8, file_bytes, area.data[slot * @as(usize, lba) ..][0..file_bytes.len]);
    try std.testing.expectEqual(@as(u64, 0), writer.current);
    try std.testing.expectEqual(p, writer.cursor);
    try std.testing.expectEqual(@as(u128, tag + 2), writer.head);
    const after_open = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(after_open);
    try std.testing.expectEqualSlices(u8, file_bytes, after_open);

    var next_op: [8]u8 = @splat(0x6b);
    try writer.write(tag + 3, writer.head, &next_op);
    try std.testing.expectEqual(@as(u128, tag + 3), writer.head);
    fixture.ctrl.closeWalWrite(pair, writer);

    // Independent startup reader: reset the battery to a stale slot so the
    // reader itself restores the tail from the file.
    testClearSlot(area, lba, 0, testTailHeader(20, 99, 0xDEAD, tag + 99), 0xCC);
    const reader = try fixture.ctrl.walOpenReadStartup(host, index, tag, path);
    defer fixture.ctrl.walCloseRead(reader);
    try std.testing.expectEqual(expected, area.headers[slot]);
    try std.testing.expectEqualSlices(u8, file_bytes, area.data[slot * @as(usize, lba) ..][0..file_bytes.len]);

    var collected = try testCollectWalRecords(allocator, reader);
    defer testFreeCollectedWalRecords(allocator, &collected);
    try std.testing.expectEqual(@as(usize, 2), collected.items.len);
    for (collected.items, 0..) |record, i| {
        const want_state = tag + 1 + @as(u128, @intCast(i));
        try std.testing.expectEqual(want_state, record.state_idx);
        var want_op: [64]u8 = undefined;
        testFillWalOp(want_op[0..record.op.len], want_state);
        try std.testing.expectEqualSlices(u8, want_op[0..record.op.len], record.op);
    }
}

test "startup writer and reader recover a P == 0 tail" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x600;
    const lba = fixture.cfg.wal.lba();
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    var fill_len: usize = lba;
    while (wal.framedLen(fill_len) > lba) fill_len -= 1;
    try std.testing.expectEqual(@as(usize, lba), wal.framedLen(fill_len));

    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, tag + 1, fill_len);
    const torn: [10]u8 = @splat(0xAB);
    try records.appendSlice(allocator, &torn);
    try testWriteBytesAt(path, records.items, 0);

    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
    const slot = wal.bufferIdx(1, fixture.cfg.wal.buffers());
    const zero_header = std.mem.zeroes(wal.BufferHeader);
    testClearSlot(area, lba, 1, zero_header, 0x5A);

    const expected = testTailHeader(0, 1, blog.crc32c.hardwareCrc32C(records.items[0..lba]), tag + 1);

    const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
    try std.testing.expectEqual(expected, area.headers[slot]);
    for (area.data[slot * @as(usize, lba) ..][0..lba]) |byte| {
        try std.testing.expectEqual(@as(u8, 0x5A), byte);
    }
    try std.testing.expectEqual(@as(u64, 1), writer.current);
    try std.testing.expectEqual(@as(u32, 0), writer.cursor);
    try std.testing.expectEqual(@as(u128, tag + 1), writer.head);
    const after_open = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(after_open);
    try std.testing.expectEqualSlices(u8, records.items, after_open);

    var next_op: [8]u8 = @splat(0x7c);
    try writer.write(tag + 2, writer.head, &next_op);
    fixture.ctrl.closeWalWrite(pair, writer);

    // Independent startup reader restores the same terminator; replay reads
    // the full record from the file and ignores the torn suffix.
    testClearSlot(area, lba, 1, zero_header, 0x5A);
    const reader = try fixture.ctrl.walOpenReadStartup(host, index, tag, path);
    defer fixture.ctrl.walCloseRead(reader);
    try std.testing.expectEqual(expected, area.headers[slot]);
    for (area.data[slot * @as(usize, lba) ..][0..lba]) |byte| {
        try std.testing.expectEqual(@as(u8, 0x5A), byte);
    }
    var collected = try testCollectWalRecords(allocator, reader);
    defer testFreeCollectedWalRecords(allocator, &collected);
    try std.testing.expectEqual(@as(usize, 1), collected.items.len);
    try std.testing.expectEqual(@as(u128, tag + 1), collected.items[0].state_idx);
    try std.testing.expectEqual(@as(usize, fill_len), collected.items[0].op.len);
}

test "startup tail overlay follows battery priority" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x680;
    const lba = fixture.cfg.wal.lba();
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    var fill_len: usize = lba;
    while (wal.framedLen(fill_len) > lba) fill_len -= 1;
    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, tag + 1, fill_len);
    try testAppendWalRecord(allocator, &records, tag + 2, 20);
    try testWriteBytesAt(path, records.items, 0);
    const file_bytes = records.items;
    const ordinal: u64 = 1;
    const p: u32 = @intCast(file_bytes.len - lba);

    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
    const slot = wal.bufferIdx(ordinal, fixture.cfg.wal.buffers());
    const expected = testTailHeader(p, ordinal, blog.crc32c.hardwareCrc32C(file_bytes), tag + 2);
    const file_tail = file_bytes[@intCast(ordinal * lba)..];

    const cases = [_]struct {
        header: wal.BufferHeader,
        wins: bool,
        kept_state: u128 = 0,
        kept_full: bool = false,
    }{
        .{ .header = testTailHeader(p, ordinal + 1, 1, 2), .wins = false },
        .{ .header = .{ .data_len = lba, .flags = 0, .buffer_seq = ordinal, .crc_running = 1, .snapshot_in_progress = 0, .new_wal_buffer_idx = 0, .last_state = 2, .target_state = 0, ._pad_tail = @splat(0) }, .wins = false },
        .{ .header = .{ .data_len = lba, .flags = wal.FLAG_FILLED, .buffer_seq = ordinal + fixture.cfg.wal.buffers(), .crc_running = 1, .snapshot_in_progress = 0, .new_wal_buffer_idx = 0, .last_state = 2, .target_state = 0, ._pad_tail = @splat(0) }, .wins = false },
        .{ .header = std.mem.zeroes(wal.BufferHeader), .wins = false },
        .{ .header = testTailHeader(p - 1, ordinal, 1, 2), .wins = false },
        .{ .header = testTailHeader(0, ordinal, 1, 2), .wins = false },
        .{ .header = testTailHeader(p, ordinal, 0x12345678, tag + 0x77), .wins = true, .kept_state = tag + 0x77 },
        .{ .header = .{ .data_len = lba, .flags = wal.FLAG_FILLED, .buffer_seq = ordinal, .crc_running = 0x87654321, .snapshot_in_progress = 0, .new_wal_buffer_idx = 0, .last_state = tag + 0x88, .target_state = 0, ._pad_tail = @splat(0) }, .wins = true, .kept_state = tag + 0x88, .kept_full = true },
    };

    for (cases) |case| {
        testClearSlot(area, lba, ordinal, case.header, 0xCC);
        const before = try fixture.ctrl.readWholeFile(path);
        defer allocator.free(before);
        try std.testing.expectEqualSlices(u8, file_bytes, before);

        const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
        defer fixture.ctrl.closeWalWrite(pair, writer);

        if (case.wins) {
            try std.testing.expectEqual(case.header, area.headers[slot]);
            for (area.data[slot * @as(usize, lba) ..][0..lba]) |byte| {
                try std.testing.expectEqual(@as(u8, 0xCC), byte);
            }
            if (case.kept_full) {
                try std.testing.expectEqual(@as(u64, ordinal + 1), writer.current);
                try std.testing.expectEqual(@as(u32, 0), writer.cursor);
            } else {
                try std.testing.expectEqual(ordinal, writer.current);
                try std.testing.expectEqual(p, writer.cursor);
            }
            try std.testing.expectEqual(case.kept_state, writer.head);
        } else {
            try std.testing.expectEqual(expected, area.headers[slot]);
            try std.testing.expectEqualSlices(u8, file_tail, area.data[slot * @as(usize, lba) ..][0..p]);
            try std.testing.expectEqual(ordinal, writer.current);
            try std.testing.expectEqual(p, writer.cursor);
            try std.testing.expectEqual(@as(u128, tag + 2), writer.head);
        }
        const after = try fixture.ctrl.readWholeFile(path);
        defer allocator.free(after);
        try std.testing.expectEqualSlices(u8, file_bytes, after);
    }
}

test "repeated startup with no new writes is idempotent" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x6A0;
    const lba = fixture.cfg.wal.lba();
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, tag + 1, 25);
    try testAppendWalRecord(allocator, &records, tag + 2, 15);
    try testWriteBytesAt(path, records.items, 0);
    const file_bytes = records.items;

    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
    const slot = wal.bufferIdx(0, fixture.cfg.wal.buffers());

    const first = try fixture.ctrl.walOpenWrite(host, index, tag);
    const first_header = area.headers[slot];
    const first_data = try allocator.dupe(u8, area.data[slot * @as(usize, lba) ..][0..lba]);
    defer allocator.free(first_data);
    fixture.ctrl.closeWalWrite(pair, first);

    const second = try fixture.ctrl.walOpenWrite(host, index, tag);
    try std.testing.expectEqual(first_header, area.headers[slot]);
    try std.testing.expectEqualSlices(u8, first_data, area.data[slot * @as(usize, lba) ..][0..lba]);
    try std.testing.expectEqual(@as(u32, @intCast(file_bytes.len)), second.cursor);
    fixture.ctrl.closeWalWrite(pair, second);

    const reader = try fixture.ctrl.walOpenReadStartup(host, index, tag, path);
    try std.testing.expectEqual(first_header, area.headers[slot]);
    try std.testing.expectEqualSlices(u8, first_data, area.data[slot * @as(usize, lba) ..][0..lba]);
    var collected = try testCollectWalRecords(allocator, reader);
    defer testFreeCollectedWalRecords(allocator, &collected);
    fixture.ctrl.walCloseRead(reader);
    try std.testing.expectEqual(@as(usize, 2), collected.items.len);

    const after = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(after);
    try std.testing.expectEqualSlices(u8, file_bytes, after);
}

test "T == 0 and pmem startup opens perform no overlay" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x6C0;
    const lba = fixture.cfg.wal.lba();
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    var fill_len: usize = lba;
    while (wal.framedLen(fill_len) > lba) fill_len -= 1;
    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, tag + 1, fill_len);
    try testWriteBytesAt(path, records.items, 0);

    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
    const kept = testTailHeader(0, 1, 0x1234, tag + 0x55);
    // T == 0: the battery terminator is used as-is, with no file overlay.
    testClearSlot(area, lba, 1, kept, 0x3C);
    const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
    try std.testing.expectEqual(kept, area.headers[1]);
    for (area.data[1 * @as(usize, lba) ..][0..lba]) |byte| {
        try std.testing.expectEqual(@as(u8, 0x3C), byte);
    }
    try std.testing.expectEqual(@as(u64, 1), writer.current);
    try std.testing.expectEqual(@as(u32, 0), writer.cursor);
    try std.testing.expectEqual(@as(u128, tag + 0x55), writer.head);
    fixture.ctrl.closeWalWrite(pair, writer);

    testClearSlot(area, lba, 1, kept, 0x3C);
    const reader = try fixture.ctrl.walOpenReadStartup(host, index, tag, path);
    try std.testing.expectEqual(kept, area.headers[1]);
    for (area.data[1 * @as(usize, lba) ..][0..lba]) |byte| {
        try std.testing.expectEqual(@as(u8, 0x3C), byte);
    }
    var collected = try testCollectWalRecords(allocator, reader);
    defer testFreeCollectedWalRecords(allocator, &collected);
    fixture.ctrl.walCloseRead(reader);
    try std.testing.expectEqual(@as(usize, 1), collected.items.len);
    try std.testing.expectEqual(@as(u128, tag + 1), collected.items[0].state_idx);

    // PMEM: a shmem file tail is never overlaid; the minted ordinal-0
    // terminator remains and the writer starts at the tag.
    var pmem: file.PmemFixture = undefined;
    try pmem.init(1);
    defer pmem.deinit();

    const pmem_tag: u128 = 0x720;
    try pmem.ctrl.ensureIndexDir(0);
    const pmem_path = try testControllerWalPath(&pmem.ctrl, 0, 0, pmem_tag);
    defer allocator.free(pmem_path);
    var tail_records: std.ArrayList(u8) = .empty;
    defer tail_records.deinit(allocator);
    try testAppendWalRecord(allocator, &tail_records, pmem_tag + 1, 30);
    try testWriteBytesAt(pmem_path, tail_records.items, 0);
    const pmem_area = file.pmemPair(&pmem, 0, 0);

    const pmem_writer = try pmem.ctrl.walOpenWrite(0, 0, pmem_tag);
    const minted = testTailHeader(0, 0, 0, pmem_tag);
    try std.testing.expectEqual(minted, pmem_area.headers[0]);
    try std.testing.expectEqual(@as(u64, 0), pmem_writer.current);
    try std.testing.expectEqual(@as(u32, 0), pmem_writer.cursor);
    try std.testing.expectEqual(pmem_tag, pmem_writer.head);
    pmem.ctrl.closeWalWrite(0, pmem_writer);

    const pmem_read_tag: u128 = 0x721;
    const pmem_read_path = try testControllerWalPath(&pmem.ctrl, 0, 0, pmem_read_tag);
    defer allocator.free(pmem_read_path);
    var read_records: std.ArrayList(u8) = .empty;
    defer read_records.deinit(allocator);
    try testAppendWalRecord(allocator, &read_records, pmem_read_tag + 1, 30);
    try testWriteBytesAt(pmem_read_path, read_records.items, 0);
    const stale = testTailHeader(20, 7, 0xBEEF, pmem_read_tag + 9);
    testClearSlot(pmem_area, lba, 0, stale, 0x4D);
    const pmem_reader = try pmem.ctrl.walOpenReadStartup(0, 0, pmem_read_tag, pmem_read_path);
    try std.testing.expectEqual(stale, pmem_area.headers[0]);
    for (pmem_area.data[0..lba]) |byte| {
        try std.testing.expectEqual(@as(u8, 0x4D), byte);
    }
    var pmem_collected = try testCollectWalRecords(allocator, pmem_reader);
    defer testFreeCollectedWalRecords(allocator, &pmem_collected);
    pmem.ctrl.walCloseRead(pmem_reader);
    try std.testing.expectEqual(@as(usize, 0), pmem_collected.items.len);
}

test "runtime opens of old and inactive leaves neither mint nor overlay" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x800;
    const lba = fixture.cfg.wal.lba();
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, tag + 1, 30);
    try testWriteBytesAt(path, records.items, 0);

    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
    const zero_header = std.mem.zeroes(wal.BufferHeader);
    testClearSlot(area, lba, 0, zero_header, 0x7D);

    // Runtime reader of the old/inactive leaf: no mint, no overlay.
    {
        const reader = try fixture.ctrl.walOpenRead(host, index, tag);
        defer fixture.ctrl.walCloseRead(reader);
        try std.testing.expectEqual(zero_header, area.headers[0]);
        for (area.data[0..lba]) |byte| try std.testing.expectEqual(@as(u8, 0x7D), byte);
        var collected = try testCollectWalRecords(allocator, reader);
        defer testFreeCollectedWalRecords(allocator, &collected);
        try std.testing.expectEqual(@as(usize, 0), collected.items.len);
    }

    // Startup open whose supplied active tag disagrees with the leaf name:
    // the overlay guard leaves the battery and tail alone too.
    testClearSlot(area, lba, 0, zero_header, 0x7D);
    {
        const reader = try fixture.ctrl.walOpenReadStartup(host, index, tag + 1, path);
        defer fixture.ctrl.walCloseRead(reader);
        try std.testing.expectEqual(zero_header, area.headers[0]);
        for (area.data[0..lba]) |byte| try std.testing.expectEqual(@as(u8, 0x7D), byte);
        var collected = try testCollectWalRecords(allocator, reader);
        defer testFreeCollectedWalRecords(allocator, &collected);
        try std.testing.expectEqual(@as(usize, 0), collected.items.len);
    }
}

test "startup overlay failures leave the battery untouched and leak no descriptor" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x900;
    const lba = fixture.cfg.wal.lba();
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, tag + 1, 30);
    try testWriteBytesAt(path, records.items, 0);

    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
    const stale = testTailHeader(12, 55, 0xCAFE, tag + 12);
    const fds_before = try testCountOpenFds();

    // Read failure at open: reader opens, battery stays stale, one direct fd
    // stays open (the temporary non-direct fd is closed on failure).
    testClearSlot(area, lba, 0, stale, 0x66);
    fixture.ctrl.test_fail_tail_io = .open;
    {
        const reader = try fixture.ctrl.walOpenReadStartup(host, index, tag, path);
        try std.testing.expectEqual(fds_before + 1, try testCountOpenFds());
        try std.testing.expectEqual(stale, area.headers[0]);
        fixture.ctrl.walCloseRead(reader);
    }
    fixture.ctrl.test_fail_tail_io = .none;
    try std.testing.expectEqual(fds_before, try testCountOpenFds());

    // Read failure in the data phase: same result.
    fixture.ctrl.test_fail_tail_io = .read;
    {
        const reader = try fixture.ctrl.walOpenReadStartup(host, index, tag, path);
        try std.testing.expectEqual(fds_before + 1, try testCountOpenFds());
        try std.testing.expectEqual(stale, area.headers[0]);
        for (area.data[0..lba]) |byte| try std.testing.expectEqual(@as(u8, 0x66), byte);
        fixture.ctrl.walCloseRead(reader);
    }
    fixture.ctrl.test_fail_tail_io = .none;
    try std.testing.expectEqual(fds_before, try testCountOpenFds());

    // Parse failure: a decreasing state chain is unverified data and must not
    // fabricate an overlay.
    const bad_created = try fixture.create(0, 1, 0x901);
    _ = std.os.linux.close(bad_created);
    const bad_path = try testControllerWalPath(&fixture.ctrl, 0, 1, 0x901);
    defer allocator.free(bad_path);
    var bad_records: std.ArrayList(u8) = .empty;
    defer bad_records.deinit(allocator);
    try testAppendWalRecord(allocator, &bad_records, 0x912, 10);
    try testAppendWalRecord(allocator, &bad_records, 0x910, 10);
    try testWriteBytesAt(bad_path, bad_records.items, 0);
    const bad_pair = wal.areaIndex(0, 1, fixture.cfg.wal.hosts());
    const bad_area = wal.Area.init(try fixture.ctrl.walArea(bad_pair), fixture.cfg.wal.buffers(), lba);
    testClearSlot(bad_area, lba, 0, stale, 0x66);
    {
        const reader = try fixture.ctrl.walOpenReadStartup(0, 1, 0x901, bad_path);
        try std.testing.expectEqual(fds_before + 1, try testCountOpenFds());
        try std.testing.expectEqual(stale, bad_area.headers[0]);
        for (bad_area.data[0..lba]) |byte| try std.testing.expectEqual(@as(u8, 0x66), byte);
        fixture.ctrl.walCloseRead(reader);
    }
    try std.testing.expectEqual(fds_before, try testCountOpenFds());

    // Writer startup on a failed read: only the ordinal-0 mint runs; no tail
    // overlay is fabricated and the writer starts empty at the tag.
    testClearSlot(area, lba, 0, std.mem.zeroes(wal.BufferHeader), 0);
    fixture.ctrl.test_fail_tail_io = .open;
    {
        const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
        defer fixture.ctrl.closeWalWrite(pair, writer);
        try std.testing.expectEqual(testTailHeader(0, 0, 0, tag), area.headers[0]);
        try std.testing.expectEqual(@as(u64, 0), writer.current);
        try std.testing.expectEqual(@as(u32, 0), writer.cursor);
        try std.testing.expectEqual(tag, writer.head);
    }
    fixture.ctrl.test_fail_tail_io = .none;
    try std.testing.expectEqual(fds_before, try testCountOpenFds());
}

test "mint interaction: ordinal-0 mint loses to P > 0 and ordinal > 0 fresh slot is stale" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const lba = fixture.cfg.wal.lba();

    // Ordinal 0: the all-zero battery is foreign and minted, then the file's
    // P > 0 tail overwrites the freshly minted terminator.
    {
        const tag: u128 = 0xA00;
        const created = try fixture.create(host, 0, tag);
        _ = std.os.linux.close(created);
        const path = try testControllerWalPath(&fixture.ctrl, host, 0, tag);
        defer allocator.free(path);
        var records: std.ArrayList(u8) = .empty;
        defer records.deinit(allocator);
        try testAppendWalRecord(allocator, &records, tag + 1, 30);
        try testWriteBytesAt(path, records.items, 0);

        const pair = wal.areaIndex(host, 0, fixture.cfg.wal.hosts());
        const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
        @memset(std.mem.asBytes(&area.headers[0]), 0);
        @memset(area.data[0..lba], 0);
        try std.testing.expect(wal.batteryBaseIsForeign(&area.headers[0], tag));

        const writer = try fixture.ctrl.walOpenWrite(host, 0, tag);
        defer fixture.ctrl.closeWalWrite(pair, writer);
        const expected = testTailHeader(
            @intCast(records.items.len),
            0,
            blog.crc32c.hardwareCrc32C(records.items),
            tag + 1,
        );
        try std.testing.expectEqual(expected, area.headers[0]);
        try std.testing.expectEqual(@as(u32, @intCast(records.items.len)), writer.cursor);
    }

    // Ordinal > 0: flushedLen > 0 means no mint, and the all-zero slot at
    // ordinal 1 is stale (not a terminator), so it must not block the overlay.
    {
        const tag: u128 = 0xA10;
        const created = try fixture.create(host, 1, tag);
        _ = std.os.linux.close(created);
        const path = try testControllerWalPath(&fixture.ctrl, host, 1, tag);
        defer allocator.free(path);
        var fill_len: usize = lba;
        while (wal.framedLen(fill_len) > lba) fill_len -= 1;
        var records: std.ArrayList(u8) = .empty;
        defer records.deinit(allocator);
        try testAppendWalRecord(allocator, &records, tag + 1, fill_len);
        try testAppendWalRecord(allocator, &records, tag + 2, 20);
        try testWriteBytesAt(path, records.items, 0);

        const pair = wal.areaIndex(host, 1, fixture.cfg.wal.hosts());
        const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
        @memset(std.mem.asBytes(&area.headers[1]), 0);
        @memset(std.mem.asBytes(&area.headers[0]), 0);
        @memset(area.data[1 * @as(usize, lba) ..][0..lba], 0x5E);
        try std.testing.expectEqual(
            wal.WalkVerdict.stale,
            wal.walkVerdict(&area.headers[1], 1, lba),
        );

        const writer = try fixture.ctrl.walOpenWrite(host, 1, tag);
        defer fixture.ctrl.closeWalWrite(pair, writer);
        const p: u32 = @intCast(records.items.len - lba);
        const expected = testTailHeader(p, 1, blog.crc32c.hardwareCrc32C(records.items), tag + 2);
        try std.testing.expectEqual(expected, area.headers[1]);
        try std.testing.expectEqualSlices(u8, records.items[lba..], area.data[1 * @as(usize, lba) ..][0..p]);
        try std.testing.expectEqual(@as(u64, 1), writer.current);
        try std.testing.expectEqual(p, writer.cursor);
        try std.testing.expectEqual(@as(u128, tag + 2), writer.head);
        // The mint did not touch slot 0 on a nonzero-ordinal file.
        try std.testing.expectEqual(@as(u64, 0), area.headers[0].buffer_seq);
        try std.testing.expectEqual(@as(u32, 0), area.headers[0].data_len);
        try std.testing.expectEqual(@as(u128, 0), area.headers[0].last_state);
    }
}

test "shmem recovery without a battery resumes a T == 0 file end and chains writes" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0xB00;
    const lba = fixture.cfg.wal.lba();
    const lba_usize: usize = lba;
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    // Two 494-byte ops frame to 512 bytes each: exactly one full 1 KiB buffer,
    // so the file ends aligned (T == 0) at ordinal 1.
    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, tag + 1, 494);
    try testAppendWalRecord(allocator, &records, tag + 2, 494);
    try std.testing.expectEqual(lba_usize, records.items.len);
    try testWriteBytesAt(path, records.items, 0);
    const frontier_crc = blog.crc32c.hardwareCrc32C(records.items);

    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
    @memset(area.data, 0);
    @memset(std.mem.sliceAsBytes(area.headers), 0);

    const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
    try std.testing.expectEqual(@as(u64, 1), writer.current);
    try std.testing.expectEqual(@as(u32, 0), writer.cursor);
    try std.testing.expectEqual(@as(u128, tag + 2), writer.head);
    try std.testing.expectEqual(@as(u64, 1), writer.flushed_upto);
    try std.testing.expectEqual(frontier_crc, writer.flushed_crc);
    try std.testing.expectEqual(@as(u128, tag + 2), writer.flushed_state);
    const slot = wal.bufferIdx(1, fixture.cfg.wal.buffers());
    try std.testing.expectEqual(
        testTailHeader(0, 1, frontier_crc, tag + 2),
        area.headers[slot],
    );

    // Append one record that fills the next buffer, flush it, and verify both
    // the on-disk bytes and the replay chain.
    const op_len: usize = lba_usize - 16 - 2; // two-byte uvarint for 1006
    const op = try allocator.alloc(u8, op_len);
    defer allocator.free(op);
    testFillWalOp(op, tag + 3);
    const framed = try wal.encodeRecord(allocator, tag + 3, op);
    defer allocator.free(framed);
    try std.testing.expectEqual(lba_usize, framed.len);

    try writer.write(tag + 3, tag + 2, op);
    try std.testing.expectEqual(@as(u128, tag + 3), writer.head);
    try std.testing.expectEqual(@as(u64, 2), writer.current);
    try std.testing.expectEqual(@as(u32, 0), writer.cursor);
    flushSyncToFile(writer);
    fixture.ctrl.closeWalWrite(pair, writer);

    const bytes = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(bytes);
    try std.testing.expectEqual(2 * lba_usize, bytes.len);
    try std.testing.expectEqualSlices(u8, records.items, bytes[0..lba_usize]);
    try std.testing.expectEqualSlices(u8, framed, bytes[lba_usize..]);

    const reader = try fixture.ctrl.walOpenReadStartup(host, index, tag, path);
    defer fixture.ctrl.walCloseRead(reader);
    var collected = try testCollectWalRecords(allocator, reader);
    defer testFreeCollectedWalRecords(allocator, &collected);
    try std.testing.expectEqual(@as(usize, 3), collected.items.len);
    try std.testing.expectEqual(@as(u128, tag + 1), collected.items[0].state_idx);
    try std.testing.expectEqual(@as(usize, 494), collected.items[0].op.len);
    try std.testing.expectEqual(@as(u128, tag + 2), collected.items[1].state_idx);
    try std.testing.expectEqual(@as(usize, 494), collected.items[1].op.len);
    try std.testing.expectEqual(@as(u128, tag + 3), collected.items[2].state_idx);
    try std.testing.expectEqual(op_len, collected.items[2].op.len);
}

test "shmem recovery without a battery restores a T > 0 tail frontier and cursor" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0xB10;
    const lba = fixture.cfg.wal.lba();
    const lba_usize: usize = lba;
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    // A full buffer followed by a live tail record in the next buffer.
    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, tag + 1, 494);
    try testAppendWalRecord(allocator, &records, tag + 2, 494);
    try testAppendWalRecord(allocator, &records, tag + 3, 20);
    const p: u32 = @intCast(records.items.len - lba_usize);
    try std.testing.expectEqual(@as(u32, 37), p);
    try testWriteBytesAt(path, records.items, 0);
    const frontier_crc = blog.crc32c.hardwareCrc32C(records.items[0..lba_usize]);
    const tail_crc = blog.crc32c.hardwareCrc32C(records.items);

    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
    @memset(area.data, 0);
    @memset(std.mem.sliceAsBytes(area.headers), 0);

    const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
    try std.testing.expectEqual(@as(u64, 1), writer.current);
    try std.testing.expectEqual(p, writer.cursor);
    try std.testing.expectEqual(@as(u128, tag + 3), writer.head);
    try std.testing.expectEqual(@as(u64, 1), writer.flushed_upto);
    try std.testing.expectEqual(frontier_crc, writer.flushed_crc);
    try std.testing.expectEqual(@as(u128, tag + 2), writer.flushed_state);
    const slot = wal.bufferIdx(1, fixture.cfg.wal.buffers());
    try std.testing.expectEqual(testTailHeader(p, 1, tail_crc, tag + 3), area.headers[slot]);
    try std.testing.expectEqualSlices(
        u8,
        records.items[lba_usize..],
        area.data[slot * lba_usize ..][0..p],
    );

    // A write appended after recovery continues the tail's fold and state.
    var next_op: [10]u8 = @splat(0x77);
    const framed_next = try wal.encodeRecord(allocator, tag + 4, &next_op);
    defer allocator.free(framed_next);
    try writer.write(tag + 4, tag + 3, &next_op);
    try std.testing.expectEqual(@as(u128, tag + 4), writer.head);
    const cursor = writer.cursor;
    try std.testing.expectEqual(p + framed_next.len, cursor);
    try std.testing.expectEqual(
        blog.crc32c.composedCrc32C(tail_crc, framed_next),
        area.headers[slot].crc_running,
    );
    try std.testing.expectEqualSlices(
        u8,
        framed_next,
        area.data[slot * lba_usize + p ..][0..framed_next.len],
    );

    // Flush the tail to the file and replay all four records through an
    // independent startup reader.
    try fixture.ctrl.writeWalTail(writer);
    fixture.ctrl.closeWalWrite(pair, writer);

    const bytes = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(bytes);
    try std.testing.expectEqual(lba_usize + cursor, bytes.len);
    try std.testing.expectEqualSlices(u8, records.items[0..lba_usize], bytes[0..lba_usize]);
    try std.testing.expectEqualSlices(
        u8,
        area.data[slot * lba_usize ..][0..cursor],
        bytes[lba_usize..],
    );

    const reader = try fixture.ctrl.walOpenReadStartup(host, index, tag, path);
    defer fixture.ctrl.walCloseRead(reader);
    var collected = try testCollectWalRecords(allocator, reader);
    defer testFreeCollectedWalRecords(allocator, &collected);
    try std.testing.expectEqual(@as(usize, 4), collected.items.len);
    try std.testing.expectEqual(@as(u128, tag + 1), collected.items[0].state_idx);
    try std.testing.expectEqual(@as(u128, tag + 2), collected.items[1].state_idx);
    try std.testing.expectEqual(@as(u128, tag + 3), collected.items[2].state_idx);
    try std.testing.expectEqual(@as(usize, 20), collected.items[2].op.len);
    try std.testing.expectEqual(@as(u128, tag + 4), collected.items[3].state_idx);
    try std.testing.expectEqual(@as(usize, next_op.len), collected.items[3].op.len);
}

test "shmem recovery verifies the closed block at a block boundary" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const lba = fixture.cfg.wal.lba();
    const lba_usize: usize = lba;
    const buffers = fixture.cfg.wal.buffers();
    const tag: u128 = 0xB20;
    const created = try fixture.create(host, 0, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, 0, tag);
    defer allocator.free(path);

    const block = try allocator.alloc(u8, wal.BLOCK);
    defer allocator.free(block);
    @memset(block, 0);
    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(allocator);
    try testAppendWalRecord(allocator, &record, tag + 1, 30);
    @memcpy(block[0..record.items.len], record.items);
    const block_crc = blog.crc32c.hardwareCrc32C(block[0..wal.BLOCK_CONTENT]);
    std.mem.writeInt(u32, block[wal.BLOCK_CONTENT..][0..wal.CRC_LEN], block_crc, .little);
    try testWriteBytesAt(path, block, 0);

    const ordinal: u64 = wal.BLOCK / lba_usize;
    const pair = wal.areaIndex(host, 0, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), buffers, lba);
    @memset(area.data, 0);
    @memset(std.mem.sliceAsBytes(area.headers), 0);

    const writer = try fixture.ctrl.walOpenWrite(host, 0, tag);
    try std.testing.expectEqual(ordinal, writer.current);
    try std.testing.expectEqual(@as(u32, 0), writer.cursor);
    try std.testing.expectEqual(@as(u128, tag + 1), writer.head);
    try std.testing.expectEqual(ordinal, writer.flushed_upto);
    try std.testing.expectEqual(@as(u32, 0), writer.flushed_crc);
    try std.testing.expectEqual(@as(u128, tag + 1), writer.flushed_state);
    const slot = wal.bufferIdx(ordinal, buffers);
    try std.testing.expectEqual(
        testTailHeader(0, ordinal, 0, tag + 1),
        area.headers[slot],
    );
    fixture.ctrl.closeWalWrite(pair, writer);

    // A closed-block CRC mismatch refuses recovery and leaves the tag
    // fallback instead of synthesizing the file's chain.
    block[wal.BLOCK_CONTENT - 1] ^= 0xFF;
    const bad_tag: u128 = 0xB21;
    const bad_created = try fixture.create(host, 1, bad_tag);
    _ = std.os.linux.close(bad_created);
    const bad_path = try testControllerWalPath(&fixture.ctrl, host, 1, bad_tag);
    defer allocator.free(bad_path);
    try testWriteBytesAt(bad_path, block, 0);

    const bad_pair = wal.areaIndex(host, 1, fixture.cfg.wal.hosts());
    const bad_area = wal.Area.init(try fixture.ctrl.walArea(bad_pair), buffers, lba);
    @memset(bad_area.data, 0);
    @memset(std.mem.sliceAsBytes(bad_area.headers), 0);

    const bad_writer = try fixture.ctrl.walOpenWrite(host, 1, bad_tag);
    defer fixture.ctrl.closeWalWrite(bad_pair, bad_writer);
    try std.testing.expectEqual(ordinal, bad_writer.current);
    try std.testing.expectEqual(@as(u32, 0), bad_writer.cursor);
    try std.testing.expectEqual(bad_tag, bad_writer.head);
    try std.testing.expectEqual(@as(u32, 0), bad_writer.flushed_crc);
    try std.testing.expectEqual(bad_tag, bad_writer.flushed_state);
    try std.testing.expectEqual(
        testTailHeader(0, ordinal, 0, bad_tag),
        bad_area.headers[wal.bufferIdx(ordinal, buffers)],
    );
}

test "shmem recovery at a nonzero block requires the previous closed block" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const lba = fixture.cfg.wal.lba();
    const lba_usize: usize = lba;
    const buffers = fixture.cfg.wal.buffers();
    const tag: u128 = 0xB22;

    var record0: std.ArrayList(u8) = .empty;
    defer record0.deinit(allocator);
    try testAppendWalRecord(allocator, &record0, tag + 1, 30);
    var tail_record: std.ArrayList(u8) = .empty;
    defer tail_record.deinit(allocator);
    try testAppendWalRecord(allocator, &tail_record, tag + 2, 20);
    const p: u32 = @intCast(tail_record.items.len);
    try std.testing.expectEqual(@as(u32, 37), p);

    const bytes = try allocator.alloc(u8, wal.BLOCK + tail_record.items.len);
    defer allocator.free(bytes);
    @memset(bytes, 0);
    @memcpy(bytes[0..record0.items.len], record0.items);
    const block_crc = blog.crc32c.hardwareCrc32C(bytes[0..wal.BLOCK_CONTENT]);
    std.mem.writeInt(u32, bytes[wal.BLOCK_CONTENT..][0..wal.CRC_LEN], block_crc, .little);
    @memcpy(bytes[wal.BLOCK..], tail_record.items);

    const created = try fixture.create(host, 0, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, 0, tag);
    defer allocator.free(path);
    try testWriteBytesAt(path, bytes, 0);

    const ordinal: u64 = wal.BLOCK / lba_usize;
    const pair = wal.areaIndex(host, 0, fixture.cfg.wal.hosts());
    const area = wal.Area.init(try fixture.ctrl.walArea(pair), buffers, lba);
    @memset(area.data, 0);
    @memset(std.mem.sliceAsBytes(area.headers), 0);

    const writer = try fixture.ctrl.walOpenWrite(host, 0, tag);
    try std.testing.expectEqual(ordinal, writer.current);
    try std.testing.expectEqual(p, writer.cursor);
    try std.testing.expectEqual(@as(u128, tag + 2), writer.head);
    try std.testing.expectEqual(ordinal, writer.flushed_upto);
    // The block boundary restarts the fold at zero, while the previous closed
    // block supplies the entry state and the tail supplies the final state.
    try std.testing.expectEqual(@as(u32, 0), writer.flushed_crc);
    try std.testing.expectEqual(@as(u128, tag + 1), writer.flushed_state);
    const slot = wal.bufferIdx(ordinal, buffers);
    const tail_crc = blog.crc32c.hardwareCrc32C(tail_record.items);
    try std.testing.expectEqual(
        testTailHeader(p, ordinal, tail_crc, tag + 2),
        area.headers[slot],
    );
    try std.testing.expectEqualSlices(
        u8,
        tail_record.items,
        area.data[slot * lba_usize ..][0..p],
    );
    fixture.ctrl.closeWalWrite(pair, writer);

    // Corrupting the previous closed block invalidates the parse: neither the
    // tail overlay nor a frontier recovery is synthesized.
    bytes[wal.BLOCK_CONTENT - 1] ^= 0xFF;
    const bad_tag: u128 = 0xB23;
    const bad_created = try fixture.create(host, 1, bad_tag);
    _ = std.os.linux.close(bad_created);
    const bad_path = try testControllerWalPath(&fixture.ctrl, host, 1, bad_tag);
    defer allocator.free(bad_path);
    try testWriteBytesAt(bad_path, bytes, 0);

    const bad_pair = wal.areaIndex(host, 1, fixture.cfg.wal.hosts());
    const bad_area = wal.Area.init(try fixture.ctrl.walArea(bad_pair), buffers, lba);
    @memset(bad_area.data, 0);
    @memset(std.mem.sliceAsBytes(bad_area.headers), 0);

    const bad_writer = try fixture.ctrl.walOpenWrite(host, 1, bad_tag);
    defer fixture.ctrl.closeWalWrite(bad_pair, bad_writer);
    try std.testing.expectEqual(ordinal, bad_writer.current);
    try std.testing.expectEqual(@as(u32, 0), bad_writer.cursor);
    try std.testing.expectEqual(bad_tag, bad_writer.head);
    try std.testing.expectEqual(@as(u32, 0), bad_writer.flushed_crc);
    try std.testing.expectEqual(bad_tag, bad_writer.flushed_state);
    try std.testing.expectEqual(
        testTailHeader(0, ordinal, 0, bad_tag),
        bad_area.headers[wal.bufferIdx(ordinal, buffers)],
    );
}

test "shmem recovery without a battery respects a valid battery frontier" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const lba = fixture.cfg.wal.lba();
    const lba_usize: usize = lba;
    const buffers = fixture.cfg.wal.buffers();

    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, 0xC03, 494);
    try testAppendWalRecord(allocator, &records, 0xC04, 494);
    try std.testing.expectEqual(lba_usize, records.items.len);

    // Case 1: the frontier's own valid terminator wins over the file parse.
    {
        const tag: u128 = 0xC00;
        const created = try fixture.create(host, 0, tag);
        _ = std.os.linux.close(created);
        const path = try testControllerWalPath(&fixture.ctrl, host, 0, tag);
        defer allocator.free(path);
        try testWriteBytesAt(path, records.items, 0);

        const pair = wal.areaIndex(host, 0, fixture.cfg.wal.hosts());
        const area = wal.Area.init(try fixture.ctrl.walArea(pair), buffers, lba);
        @memset(area.data, 0);
        @memset(std.mem.sliceAsBytes(area.headers), 0);
        const kept = testTailHeader(0, 1, 0x1234, tag + 0x55);
        testClearSlot(area, lba, 1, kept, 0x3C);

        const writer = try fixture.ctrl.walOpenWrite(host, 0, tag);
        defer fixture.ctrl.closeWalWrite(pair, writer);
        try std.testing.expectEqual(kept, area.headers[1]);
        try std.testing.expectEqual(@as(u64, 1), writer.current);
        try std.testing.expectEqual(@as(u32, 0), writer.cursor);
        try std.testing.expectEqual(@as(u128, tag + 0x55), writer.head);
        try std.testing.expectEqual(@as(u32, 0x1234), writer.flushed_crc);
        try std.testing.expectEqual(@as(u128, tag + 0x55), writer.flushed_state);
    }

    // Case 2: a valid preceding ordinal-0 terminator wins over the file parse.
    {
        const tag: u128 = 0xC01;
        const created = try fixture.create(host, 1, tag);
        _ = std.os.linux.close(created);
        const path = try testControllerWalPath(&fixture.ctrl, host, 1, tag);
        defer allocator.free(path);
        var tagged_records: std.ArrayList(u8) = .empty;
        defer tagged_records.deinit(allocator);
        try testAppendWalRecord(allocator, &tagged_records, tag + 3, 494);
        try testAppendWalRecord(allocator, &tagged_records, tag + 4, 494);
        try testWriteBytesAt(path, tagged_records.items, 0);

        const pair = wal.areaIndex(host, 1, fixture.cfg.wal.hosts());
        const area = wal.Area.init(try fixture.ctrl.walArea(pair), buffers, lba);
        @memset(area.data, 0);
        @memset(std.mem.sliceAsBytes(area.headers), 0);
        testClearSlot(area, lba, 0, testTailHeader(0, 0, 0x5555, tag), 0x22);

        const prev_data = area.data[0..lba_usize];
        const expected_crc = blog.crc32c.composedCrc32C(0x5555, prev_data);
        const writer = try fixture.ctrl.walOpenWrite(host, 1, tag);
        defer fixture.ctrl.closeWalWrite(pair, writer);
        try std.testing.expectEqual(@as(u64, 1), writer.current);
        try std.testing.expectEqual(@as(u32, 0), writer.cursor);
        try std.testing.expectEqual(tag, writer.head);
        try std.testing.expectEqual(expected_crc, writer.flushed_crc);
        try std.testing.expectEqual(tag, writer.flushed_state);
        try std.testing.expectEqual(
            testTailHeader(0, 1, expected_crc, tag),
            area.headers[1],
        );
    }
}

test "pmem ignores file recovery and keeps the tag fallback" {
    const allocator = std.testing.allocator;
    var pmem: file.PmemFixture = undefined;
    try pmem.init(1);
    defer pmem.deinit();

    const tag: u128 = 0xB40;
    const lba = pmem.cfg.wal.lba();
    const lba_usize: usize = lba;
    try pmem.ctrl.ensureIndexDir(0);
    const path = try testControllerWalPath(&pmem.ctrl, 0, 0, tag);
    defer allocator.free(path);

    // A full-only aligned file with two buffers of committed records (T == 0,
    // nonzero ordinal). The battery has never seen this file.
    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(allocator);
    try testAppendWalRecord(allocator, &records, tag + 1, 494);
    try testAppendWalRecord(allocator, &records, tag + 2, 494);
    try testAppendWalRecord(allocator, &records, tag + 3, 494);
    try testAppendWalRecord(allocator, &records, tag + 4, 494);
    try std.testing.expectEqual(2 * lba_usize, records.items.len);
    try testWriteBytesAt(path, records.items, 0);

    const pair_area = file.pmemPair(&pmem, 0, 0);
    const writer = try pmem.ctrl.walOpenWrite(0, 0, tag);
    defer pmem.ctrl.closeWalWrite(0, writer);

    try std.testing.expectEqual(@as(u64, 2), writer.current);
    try std.testing.expectEqual(@as(u32, 0), writer.cursor);
    try std.testing.expectEqual(tag, writer.head);
    try std.testing.expectEqual(@as(u64, 2), writer.flushed_upto);
    try std.testing.expectEqual(@as(u32, 0), writer.flushed_crc);
    try std.testing.expectEqual(tag, writer.flushed_state);
    const slot = wal.bufferIdx(2, pmem.cfg.wal.buffers());
    try std.testing.expectEqual(testTailHeader(0, 2, 0, tag), pair_area.headers[slot]);

    const on_disk = try pmem.ctrl.readWholeFile(path);
    defer allocator.free(on_disk);
    try std.testing.expectEqualSlices(u8, records.items, on_disk);

    var op: [8]u8 = @splat(0x3A);
    try std.testing.expectError(error.WalGap, writer.write(tag + 9, tag + 4, &op));
    try writer.write(tag + 1, tag, &op);
    try std.testing.expectEqual(@as(u128, tag + 1), writer.head);
}

test "shmem abnormal exit preserves a fresher battery tail over an older file tail" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    var live = true;
    defer if (live) fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0xC00;
    const lba = fixture.cfg.wal.lba();
    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    // First run: record A is written as a shutdown tail, so both the battery
    // and the file hold the same tail.
    var op_a: [40]u8 = undefined;
    for (&op_a, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 3);
    var tail_a: []u8 = undefined;
    {
        const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
        try writer.write(tag + 1, tag, &op_a);
        tail_a = try allocator.dupe(u8, writer.bufferData(0)[0..@as(usize, writer.cursor)]);
        try fixture.ctrl.writeWalTail(writer);
        fixture.ctrl.closeWalWrite(pair, writer);
    }
    defer allocator.free(tail_a);

    const file_a = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(file_a);
    try std.testing.expectEqualSlices(u8, tail_a, file_a);

    // Second run starts with the battery intact (process restart without OS
    // reboot). Record B extends the same live tail but is never flushed to the
    // file, which is the state an abnormal process exit leaves behind.
    live = false;
    try testRestartShmemFixture(&fixture, true);
    live = true;

    var op_b: [30]u8 = undefined;
    for (&op_b, 0..) |*byte, i| byte.* = @truncate(i *% 11 +% 5);
    var tail_ab: []u8 = undefined;
    {
        const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
        try writer.write(tag + 2, tag + 1, &op_b);
        tail_ab = try allocator.dupe(u8, writer.bufferData(0)[0..@as(usize, writer.cursor)]);
        fixture.ctrl.closeWalWrite(pair, writer);
    }
    defer allocator.free(tail_ab);

    const stale_file = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(stale_file);
    try std.testing.expectEqualSlices(u8, tail_a, stale_file);
    try std.testing.expect(tail_ab.len > tail_a.len);

    // Third run: the file's older tail is shorter than the battery's fresher
    // tail, so battery priority keeps the battery's two-record tail.
    live = false;
    try testRestartShmemFixture(&fixture, true);
    live = true;

    const area = wal.Area.init(try fixture.ctrl.walArea(pair), fixture.cfg.wal.buffers(), lba);
    const slot = wal.bufferIdx(0, fixture.cfg.wal.buffers());
    const expected_header = testTailHeader(
        @intCast(tail_ab.len),
        0,
        blog.crc32c.hardwareCrc32C(tail_ab),
        tag + 2,
    );
    const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
    try std.testing.expectEqual(@as(u64, 0), writer.current);
    try std.testing.expectEqual(@as(u32, @intCast(tail_ab.len)), writer.cursor);
    try std.testing.expectEqual(@as(u128, tag + 2), writer.head);
    try std.testing.expectEqual(expected_header, area.headers[slot]);
    try std.testing.expectEqualSlices(u8, tail_ab, area.data[slot * @as(usize, lba) ..][0..tail_ab.len]);
    const unchanged_file = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(unchanged_file);
    try std.testing.expectEqualSlices(u8, tail_a, unchanged_file);
    fixture.ctrl.closeWalWrite(pair, writer);

    // The fresher battery tail replays both records.
    const reader = try fixture.ctrl.walOpenRead(host, index, tag);
    defer fixture.ctrl.walCloseRead(reader);
    var collected = try testCollectWalRecords(allocator, reader);
    defer testFreeCollectedWalRecords(allocator, &collected);
    try std.testing.expectEqual(@as(usize, 2), collected.items.len);
    try std.testing.expectEqual(@as(u128, tag + 1), collected.items[0].state_idx);
    try std.testing.expectEqualSlices(u8, &op_a, collected.items[0].op);
    try std.testing.expectEqual(@as(u128, tag + 2), collected.items[1].state_idx);
    try std.testing.expectEqualSlices(u8, &op_b, collected.items[1].op);
}

test "switching a WAL file from shmem to pmem ignores its tail" {
    const allocator = std.testing.allocator;
    var pmem: file.PmemFixture = undefined;
    try pmem.init(1);
    defer pmem.deinit();

    const tag: u128 = 0xD00;
    const lba = pmem.cfg.wal.lba();

    // A shmem run over the same WAL directory leaves a sub-LBA tail in the
    // pair file, then its tmpfs battery is discarded.
    const shm = file.testShmFor(pmem.dir) orelse return error.SkipZigTest;
    var shmem_cfg: config.Config = .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = shm, .dir = pmem.dir, .buffers = 4, .lba = config.kib(1) } },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };
    var sctrl: file.Controller = undefined;
    try sctrl.init(allocator, &shmem_cfg);
    var s_live = true;
    defer if (s_live) sctrl.deinit();

    const path = try testControllerWalPath(&sctrl, 0, 0, tag);
    defer allocator.free(path);
    const raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .DIRECT = true }, 0o644);
    const errno = std.os.linux.errno(raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    _ = std.os.linux.close(@intCast(raw));

    var op: [70]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 3 +% 19);
    var tail: []u8 = undefined;
    {
        const writer = try sctrl.walOpenWrite(0, 0, tag);
        try writer.write(tag + 1, tag, &op);
        tail = try allocator.dupe(u8, writer.bufferData(0)[0..@as(usize, writer.cursor)]);
        try sctrl.writeWalTail(writer);
        sctrl.closeWalWrite(0, writer);
    }
    defer allocator.free(tail);
    const leaving = try sctrl.readWholeFile(path);
    defer allocator.free(leaving);
    try std.testing.expectEqualSlices(u8, tail, leaving);
    try std.testing.expect(tail.len > 0 and tail.len < lba);

    s_live = false;
    sctrl.deinit();

    // Switching to pmem: startup ignores the shmem remainder instead of
    // overlaying it or treating it as data, and leaves the file untouched.
    const pmem_area = file.pmemPair(&pmem, 0, 0);
    const writer = try pmem.ctrl.walOpenWrite(0, 0, tag);
    defer pmem.ctrl.closeWalWrite(0, writer);
    try std.testing.expectEqual(wal.Mode.pmem, pmem.ctrl.wal_mode);
    try std.testing.expectEqual(@as(u64, 0), writer.current);
    try std.testing.expectEqual(@as(u32, 0), writer.cursor);
    try std.testing.expectEqual(tag, writer.head);
    try std.testing.expectEqual(testTailHeader(0, 0, 0, tag), pmem_area.headers[0]);
    const after_startup = try pmem.ctrl.readWholeFile(path);
    defer allocator.free(after_startup);
    try std.testing.expectEqualSlices(u8, tail, after_startup);

    // The pmem writer's own partial tail stays in the battery and never
    // becomes a partial file tail on the open or on any runtime write.
    var op_p: [55]u8 = @splat(0x2D);
    try writer.write(tag + 1, tag, &op_p);
    try std.testing.expect(writer.cursor > 0 and writer.cursor < lba);
    const after_write = try pmem.ctrl.readWholeFile(path);
    defer allocator.free(after_write);
    try std.testing.expectEqualSlices(u8, tail, after_write);
}

test "normal runtime writes flush only full aligned buffers and reads still work" {
    const allocator = std.testing.allocator;
    var fixture: file.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0xE00;
    const lba = fixture.cfg.wal.lba();
    const lba_usize: usize = lba;
    const pair = wal.areaIndex(host, index, fixture.cfg.wal.hosts());
    const created = try fixture.create(host, index, tag);
    _ = std.os.linux.close(created);
    const path = try testControllerWalPath(&fixture.ctrl, host, index, tag);
    defer allocator.free(path);

    const writer = try fixture.ctrl.walOpenWrite(host, index, tag);
    defer fixture.ctrl.closeWalWrite(pair, writer);

    var op1: [100]u8 = undefined;
    for (&op1, 0..) |*byte, i| byte.* = @truncate(i *% 5 +% 1);
    try writer.write(tag + 1, tag, &op1);
    const cursor1: usize = writer.cursor;
    try std.testing.expect(cursor1 > 0 and cursor1 < lba_usize);
    try std.testing.expect(writer.nextFlush() == null);
    try std.testing.expectEqual(@as(u64, 0), try res_handle.fileSize(res_handle.borrow(&writer.fd)));

    // One more record fills the buffer exactly.
    const remaining = lba_usize - cursor1;
    var op2_len = remaining;
    while (wal.framedLen(op2_len) > remaining) op2_len -= 1;
    try std.testing.expectEqual(remaining, wal.framedLen(op2_len));
    const op2 = try allocator.alloc(u8, op2_len);
    defer allocator.free(op2);
    for (op2, 0..) |*byte, i| byte.* = @truncate(i *% 9 +% 2);
    try writer.write(tag + 2, tag + 1, op2);
    try std.testing.expectEqual(@as(u64, 1), writer.current);
    try std.testing.expectEqual(@as(u32, 0), writer.cursor);

    const write_flags = try res_handle.openFlags(res_handle.borrow(&writer.fd));
    try std.testing.expect(write_flags & res_handle.O_DIRECT != 0);

    const full_expected = try allocator.dupe(u8, writer.bufferData(0));
    defer allocator.free(full_expected);

    const flush_op = writer.nextFlush() orelse return error.MissingFlush;
    try std.testing.expectEqual(@as(u64, 0), flush_op.ordinal);
    try std.testing.expectEqual(@as(u64, 0), flush_op.offset);
    try std.testing.expectEqual(lba_usize, flush_op.data.len);
    try std.testing.expectEqual(@as(u64, 0), flush_op.offset % @as(u64, lba));
    try std.testing.expectEqual(@as(usize, 0), flush_op.data.len % lba_usize);

    var done: usize = 0;
    while (done < flush_op.data.len) {
        const at: posix.off_t = @intCast(flush_op.offset + done);
        const res = std.os.linux.pwrite(
            res_handle.borrow(&writer.fd),
            flush_op.data[done..].ptr,
            flush_op.data.len - done,
            at,
        );
        const write_errno = std.os.linux.errno(res);
        if (write_errno != .SUCCESS) return std.posix.unexpectedErrno(write_errno);
        if (res == 0) return error.ShortWrite;
        done += res;
    }
    writer.onFlushDone(.{ .ok = flush_op.data.len });
    try std.testing.expectEqual(@as(u64, 1), writer.flushed_upto);
    const flushed = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(flushed);
    try std.testing.expectEqual(lba_usize, flushed.len);
    try std.testing.expectEqualSlices(u8, full_expected, flushed);

    // A second full buffer flushes at the next LBA-aligned ordinal offset.
    var full2_len = lba_usize;
    while (wal.framedLen(full2_len) > lba_usize) full2_len -= 1;
    try std.testing.expectEqual(lba_usize, wal.framedLen(full2_len));
    const op3 = try allocator.alloc(u8, full2_len);
    defer allocator.free(op3);
    for (op3, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 5);
    try writer.write(tag + 3, tag + 2, op3);
    try std.testing.expectEqual(@as(u64, 2), writer.current);
    try std.testing.expectEqual(@as(u32, 0), writer.cursor);
    const full2_expected = try allocator.dupe(u8, writer.bufferData(1));
    defer allocator.free(full2_expected);

    const flush_op2 = writer.nextFlush() orelse return error.MissingFlush;
    try std.testing.expectEqual(@as(u64, 1), flush_op2.ordinal);
    try std.testing.expectEqual(@as(u64, lba), flush_op2.offset);
    try std.testing.expectEqual(lba_usize, flush_op2.data.len);
    try std.testing.expectEqual(@as(u64, 0), flush_op2.offset % @as(u64, lba));
    try std.testing.expectEqual(@as(usize, 0), flush_op2.data.len % lba_usize);
    done = 0;
    while (done < flush_op2.data.len) {
        const at: posix.off_t = @intCast(flush_op2.offset + done);
        const res = std.os.linux.pwrite(
            res_handle.borrow(&writer.fd),
            flush_op2.data[done..].ptr,
            flush_op2.data.len - done,
            at,
        );
        const write_errno = std.os.linux.errno(res);
        if (write_errno != .SUCCESS) return std.posix.unexpectedErrno(write_errno);
        if (res == 0) return error.ShortWrite;
        done += res;
    }
    writer.onFlushDone(.{ .ok = flush_op2.data.len });
    try std.testing.expectEqual(@as(u64, 2), writer.flushed_upto);
    const flushed2 = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(flushed2);
    try std.testing.expectEqual(2 * lba_usize, flushed2.len);
    try std.testing.expectEqualSlices(u8, full_expected, flushed2[0..lba_usize]);
    try std.testing.expectEqualSlices(u8, full2_expected, flushed2[lba_usize..]);

    // A partial tail stays in the battery: no partial flush is offered and
    // the file keeps its aligned full-buffer length before shutdown.
    var op4: [43]u8 = undefined;
    for (&op4, 0..) |*byte, i| byte.* = @truncate(i *% 17 +% 7);
    try writer.write(tag + 4, tag + 3, &op4);
    try std.testing.expectEqual(@as(u64, 2), writer.current);
    try std.testing.expect(writer.cursor > 0 and writer.cursor < lba);
    try std.testing.expect(writer.nextFlush() == null);
    const before_shutdown = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(before_shutdown);
    try std.testing.expectEqual(2 * lba_usize, before_shutdown.len);
    try std.testing.expectEqualSlices(u8, full_expected, before_shutdown[0..lba_usize]);
    try std.testing.expectEqualSlices(u8, full2_expected, before_shutdown[lba_usize..]);

    // Runtime reads are unchanged: the merged stream replay still delivers
    // the flushed full buffers plus the battery tail.
    const reader = try fixture.ctrl.walOpenRead(host, index, tag);
    defer fixture.ctrl.walCloseRead(reader);
    var collected = try testCollectWalRecords(allocator, reader);
    defer testFreeCollectedWalRecords(allocator, &collected);
    try std.testing.expectEqual(@as(usize, 4), collected.items.len);
    try std.testing.expectEqual(@as(u128, tag + 1), collected.items[0].state_idx);
    try std.testing.expectEqualSlices(u8, &op1, collected.items[0].op);
    try std.testing.expectEqual(@as(u128, tag + 2), collected.items[1].state_idx);
    try std.testing.expectEqualSlices(u8, op2, collected.items[1].op);
    try std.testing.expectEqual(@as(u128, tag + 3), collected.items[2].state_idx);
    try std.testing.expectEqualSlices(u8, op3, collected.items[2].op);
    try std.testing.expectEqual(@as(u128, tag + 4), collected.items[3].state_idx);
    try std.testing.expectEqualSlices(u8, &op4, collected.items[3].op);

    const after_read = try fixture.ctrl.readWholeFile(path);
    defer allocator.free(after_read);
    try std.testing.expectEqual(2 * lba_usize, after_read.len);
    try std.testing.expectEqualSlices(u8, full_expected, after_read[0..lba_usize]);
    try std.testing.expectEqualSlices(u8, full2_expected, after_read[lba_usize..]);
}

test "logic files reach resource management only through the controller" {
    for (file.watched_sources) |source| {
        const hit = file.firstForbidden(source.text) orelse continue;
        std.debug.print(
            "{s}:{d}: `{s}` in a logic file; acquire and release belong to resources.zig " ++
                "(designs/refactor-lifetime-controller.md §M7)\n",
            .{ source.name, hit.line, hit.token },
        );
        return error.ResourceManagementOutsideController;
    }
}

test "the guard tells a forbidden call from its neighbours and from fixtures" {
    const testing = std.testing;

    try testing.expect(file.firstForbidden("const fd = try std.os.linux.open(path, .{}, 0);\n") != null);
    try testing.expect(file.firstForbidden("_ = std.os.linux.close(fd);\n") != null);
    try testing.expect(file.firstForbidden("const s = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);\n") != null);
    try testing.expect(file.firstForbidden("const sock = try zigring.createTCPClientSocket();\n") != null);
    try testing.expect(file.firstForbidden("zigring.pushClose(&ring.sqstream, task, fd);\n") != null);
    try testing.expect(file.firstForbidden("self.allocator.destroy(job);\n") != null);
    try testing.expect(file.firstForbidden("self.allocator.destroy( job );\n") != null);

    // The split is structural: a logic file carries no test block, so a test
    // block pasted into one earns no exemption.
    try testing.expect(file.firstForbidden("test \"x\" {\n    _ = std.os.linux.close(fd);\n}\n") != null);

    // Neighbours that only share a prefix are not the forbidden calls.
    try testing.expect(file.firstForbidden("const fd = try posix.openat(dir, name, .{}, 0);\n") == null);
    try testing.expect(file.firstForbidden("ctx.ctrl.closeFd(fd);\n") == null);
    try testing.expect(file.firstForbidden("_ = ctrl.closeHeld(&pair.fd);\n") == null);
    try testing.expect(file.firstForbidden("self.allocator.destroy(jobs);\n") == null);

    // A hit reports the line and the name it found.
    const hit = file.firstForbidden("// setup\nconst fd = try std.os.linux.openat(path);\n_ = posix.close(fd);\n").?;
    try testing.expectEqual(@as(usize, 3), hit.line);
    try testing.expectEqualStrings("posix.close", hit.token);
}

test "busy force overrides the metrics until the next busy" {
    const testing = std.testing;

    const cfg: config.Config = .{ .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } } };
    const yellow: state.Thresholds = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 };
    const red: state.Thresholds = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 };

    var conn = file.ClientConn{ .compensator_id = 1, .live = true };

    // Without a `Busy` the connection is green.
    try testing.expectEqual(file.ClientConn.Level.green, conn.levelAt(&cfg, yellow, red, 10));

    // The metrics alone put it in red: any parameter over the threshold counts.
    conn.metrics = .{ .cpu = 0.9, .io = 0.1, .mem = 0.1 };
    conn.busy_ns = 10;
    try testing.expectEqual(file.ClientConn.Level.red, conn.levelAt(&cfg, yellow, red, 10));
    conn.metrics = .{ .cpu = 0.1, .io = 0.6, .mem = 0.1 };
    try testing.expectEqual(file.ClientConn.Level.yellow, conn.levelAt(&cfg, yellow, red, 10));

    // `force` wins over the metrics and holds until the next `Busy` carries one.
    conn.metrics.force = .green;
    try testing.expectEqual(file.ClientConn.Level.green, conn.levelAt(&cfg, yellow, red, 10));
    conn.metrics.force = .red;
    try testing.expectEqual(file.ClientConn.Level.red, conn.levelAt(&cfg, yellow, red, 10));

    // A later `Busy` without a force returns the estimate by the metrics.
    conn.metrics = .{ .cpu = 0.9, .io = 0.1, .mem = 0.1 };
    conn.busy_ns = 20;
    try testing.expectEqual(file.ClientConn.Level.red, conn.levelAt(&cfg, yellow, red, 20));
}

test "a stale busy is green" {
    const testing = std.testing;

    const cfg: config.Config = .{ .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } } };
    const yellow: state.Thresholds = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 };
    const red: state.Thresholds = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 };
    const stale_ns: u64 = @intCast(cfg.compensator_metrics_stale.value());

    var conn = file.ClientConn{ .compensator_id = 1, .live = true };
    conn.metrics = .{ .cpu = 0.9, .io = 0.1, .mem = 0.1 };
    conn.busy_ns = 100;

    // One nanosecond before the stale threshold the estimate still holds.
    try testing.expectEqual(file.ClientConn.Level.red, conn.levelAt(&cfg, yellow, red, 100 + stale_ns - 1));
    // At the threshold the connection is green again: there is no hysteresis.
    try testing.expectEqual(file.ClientConn.Level.green, conn.levelAt(&cfg, yellow, red, 100 + stale_ns));
}

test "the client pool keys an address and remembers its dials" {
    const testing = std.testing;

    const count = 2;
    const conns = try testing.allocator.alloc(file.ClientConn, count);
    const bufs = try testing.allocator.alloc(u8, count * 2 * file.client_frame_stride);
    const free = try testing.allocator.alloc(u16, count);
    // The dial list is bounded by the front's table, not by the pool size.
    const pending = try testing.allocator.alloc(file.PendingDial, 4);

    var pool: file.ClientPool = undefined;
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
    const conns = try testing.allocator.alloc(file.ClientConn, count);
    const bufs = try testing.allocator.alloc(u8, count * 2 * file.client_frame_stride);
    const free = try testing.allocator.alloc(u16, count);
    const pending = try testing.allocator.alloc(file.PendingDial, 2);

    var pool: file.ClientPool = undefined;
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
    while (pool.delivery_len < file.ClientPool.max_deliveries) : (session += 1) {
        try testing.expect(pool.addDelivery(session) != null);
    }
    try testing.expectEqual(@as(?*file.Delivery, null), pool.addDelivery(session));
}

test "phase 5 installLogPersistedReplace clears old sections keeps bases monotonic and rejects corrupt atomically" {
    var ctx: file.TestController = .{};
    try ctx.init();
    defer ctx.deinit();

    var dest = try ctx.ctrl.initConsensus(2, 4);
    defer ctx.ctrl.deinitConsensus(&dest);

    const old_registry = [_]state.IsolationRecord{
        .{ .host = 1, .epoch = 2, .slice = 30, .decided = true },
    };
    const old_members = [_]u128{ 31, 32 };
    const old_parked = [_]state.ChainMember{.{ .host = 1, .slice = 33 }};
    const old_chains = [_]state.ChainPersisted{
        .{
            .key = .{ .lost_host = 1, .epoch = 2 },
            .terminal = 30,
            .last_host = 0,
            .last_state = 32,
            .members = &old_members,
            .parked = &old_parked,
        },
    };
    const old_persisted: state.LogPersisted = .{ .registry = &old_registry, .chains = &old_chains };
    try ctx.ctrl.installLogPersisted(dest.logs, 0, &old_persisted);

    var old_frontier = [_]u128{ 40, 41 };
    try ctx.ctrl.installBase(&dest.logs[1], 50, &old_frontier);

    const new_registry = [_]state.IsolationRecord{
        .{ .host = 0, .epoch = 4, .slice = 60, .decided = false },
    };
    const new_members = [_]u128{61};
    const new_parked = [_]state.ChainMember{.{ .host = 1, .slice = 62 }};
    const new_chains = [_]state.ChainPersisted{
        .{
            .key = .{ .lost_host = 0, .epoch = 4 },
            .terminal = 60,
            .last_host = 1,
            .last_state = 61,
            .members = &new_members,
            .parked = &new_parked,
        },
    };
    var new_frontier = [_]u128{ 70, 71 };
    const bases = [_]state.BaseEntry{
        // Host 0 has no base yet: installed.
        .{ .host = 0, .base = .{ .slice = 20, .frontier = &new_frontier } },
        // Host 1's local base is newer: monotonic installBase keeps it.
        .{ .host = 1, .base = .{ .slice = 10, .frontier = &new_frontier } },
    };
    var persisted: state.LogPersisted = .{
        .registry = &new_registry,
        .chains = &new_chains,
        .bases = &bases,
    };

    try ctx.ctrl.installLogPersistedReplace(dest.logs, 0, &persisted);

    try std.testing.expect(dest.logs[0].registry.get(.{ .host = 1, .epoch = 2 }) == null);
    const record = dest.logs[0].registry.get(.{ .host = 0, .epoch = 4 }).?;
    try std.testing.expectEqual(@as(u128, 60), record.slice);
    try std.testing.expect(!record.decided);
    try std.testing.expect(dest.logs[0].chains.get(.{ .lost_host = 1, .epoch = 2 }) == null);
    const chain = dest.logs[0].chains.getPtr(.{ .lost_host = 0, .epoch = 4 }).?;
    try std.testing.expectEqualSlices(u128, &new_members, chain.members.items);
    try std.testing.expectEqualSlices(state.ChainMember, &new_parked, chain.parked.items);

    try std.testing.expectEqual(@as(u128, 20), dest.logs[0].base.?.slice);
    try std.testing.expectEqualSlices(u128, &new_frontier, dest.logs[0].base.?.frontier);
    try std.testing.expectEqual(@as(u128, 50), dest.logs[1].base.?.slice);
    try std.testing.expectEqualSlices(u128, &old_frontier, dest.logs[1].base.?.frontier);

    // Corrupt persisted sections fail validation before clearing anything.
    const bad_registry = [_]state.IsolationRecord{
        .{ .host = 9, .epoch = 0, .slice = 1 },
    };
    var corrupt: state.LogPersisted = .{ .registry = &bad_registry };
    try std.testing.expectError(
        error.CorruptInput,
        ctx.ctrl.installLogPersistedReplace(dest.logs, 0, &corrupt),
    );
    try std.testing.expect(dest.logs[0].registry.get(.{ .host = 0, .epoch = 4 }) != null);
    try std.testing.expect(dest.logs[0].chains.get(.{ .lost_host = 0, .epoch = 4 }) != null);

    var bad_frontier = [_]u128{0};
    const bad_bases = [_]state.BaseEntry{
        .{ .host = 0, .base = .{ .slice = 99, .frontier = &bad_frontier } },
    };
    corrupt = .{ .bases = &bad_bases };
    try std.testing.expectError(
        error.CorruptInput,
        ctx.ctrl.installLogPersistedReplace(dest.logs, 0, &corrupt),
    );
    try std.testing.expectEqual(@as(u128, 20), dest.logs[0].base.?.slice);
}
