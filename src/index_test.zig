//! Tests for `index.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const zigring = @import("zigring");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");
const config = @import("config.zig");
const messages = @import("messages.zig");
const state = @import("state.zig");
const binary = @import("binary.zig");
const wal = @import("wal.zig");
const replay_queue = @import("replay_queue.zig");
const cross_task = @import("cross_task.zig");
const slots = @import("slots.zig");
const snapshot = @import("snapshot.zig");
const cluster_transport = @import("cluster_transport.zig");
const consensus_driver = @import("consensus_driver.zig");
const client_protocol = @import("client_protocol.zig");

const file = @import("index.zig");
const posix = std.posix;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

/// Creates (or empties) the WAL file a snapshot would have handed over.
/// Creation itself is elephant-side (`designs/wal-impl.md` §1.1), so the test
/// stands in for it.
pub fn createWalFile(path: [:0]const u8) !posix.fd_t {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .DIRECT = true }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return @intCast(fd_raw);
}

/// The controller, the ring and the client pool a connection test needs: real
/// descriptors, a real fixed-file table and a real service-loop frame.
pub const ClientFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    logger: *resources.LoggerStuff = undefined,
    frame: file.Frame = undefined,
    /// The index's own data set and the consensus machinery a session
    /// operation records through.
    set: state.IndexState = undefined,
    set_ptrs: [1]*state.IndexState = undefined,
    consensus: resources.Controller.Consensus = undefined,
    logic: consensus_driver.IndexLogic = undefined,
    /// The test's ends of the pairs; the index keeps the other ends.
    peers: [4]res_handle.SocketHandle = @splat(.{}),
    peers_len: usize = 0,

    pub fn init(self: *ClientFixture, dir: []const u8) !void {
        try self.initWith(try file.testConfig(dir, 1, 0, .{}));
    }

    pub fn initWith(self: *ClientFixture, cfg: config.Config) !void {
        self.peers = @splat(.{});
        self.peers_len = 0;
        self.cfg = cfg;
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        errdefer self.ctrl.deinit();
        // Ring 0 stands in for the front's ring: a `ClientLink` is posted there
        // and this fixture reads it the way the front would.
        try self.ctrl.initRing(0, 1);
        errdefer self.ctrl.rings[0].deinit();
        try self.ctrl.initRing(1, 1);
        errdefer self.ctrl.rings[1].deinit();
        self.logger = try self.ctrl.getLogger(1);
        try self.ctrl.initClientPool(0);
        try self.ctrl.registerClientFiles(&self.ctrl.rings[1]);
        self.consensus = try self.ctrl.initConsensus(1, self.cfg.ring_ops_exponent);
        try self.ctrl.initIndexState(&self.set);
        self.set_ptrs[0] = &self.set;
        self.logic = consensus_driver.IndexLogic.init(&self.ctrl, &self.consensus, &self.set_ptrs, 0);
        self.frame = file.testFrame(&self.ctrl, 1, self.logger, self.set_slice());
        self.frame.logic = &self.logic;
        self.frame.pool = self.ctrl.clientPool(0);
        self.ctrl.setAccepting(0, true);
    }

    /// The one data set of the fixture, as the frame's slice.
    fn set_slice(self: *ClientFixture) []state.IndexState {
        return @as([*]state.IndexState, @ptrCast(&self.set))[0..1];
    }

    pub fn deinit(self: *ClientFixture) void {
        for (self.peers[0..self.peers_len]) |*held| self.ctrl.closeSocket(held);
        self.ctrl.unregisterClientFiles(&self.ctrl.rings[1]);
        self.ctrl.deinitConsensus(&self.consensus);
        self.ctrl.deinitIndexState(&self.set);
        file.dropTestLogger(&self.ctrl, self.logger);
        self.ctrl.rings[1].deinit();
        self.ctrl.rings[0].deinit();
        self.ctrl.deinit();
    }

    /// A connected pair: the index's end is installed, the test keeps the peer
    /// end.
    pub fn install(self: *ClientFixture, compensator_id: u16, addr_idx: ?u8) !void {
        const fds = try socketPair();
        self.peers[self.peers_len] = self.ctrl.adoptSocket(fds[1]);
        self.peers_len += 1;
        var own = self.ctrl.adoptSocket(fds[0]);
        file.installClientConn(&self.frame, &own, compensator_id, addr_idx, 4, 1800);
    }

    pub fn peer(self: *ClientFixture, idx: usize) posix.fd_t {
        return self.ctrl.borrowSocket(&self.peers[idx]);
    }
};

/// The first live connection of the pool.
pub fn installedSlot(fx: *ClientFixture) u16 {
    const pool = fx.frame.pool.?;
    for (pool.conns, 0..) |*conn, idx| {
        if (conn.live or conn.closing) return @intCast(idx);
    }
    return 0;
}

/// Drives the index ring until it has been quiet for a moment: the receives and
/// the sends the drain arms are submitted and their completions read. The quiet
/// period is what lets an asynchronous completion land before a test asserts.
pub fn driveIndex(fx: *ClientFixture, deadline_ns: u64) void {
    file.driveFrame(&fx.frame, deadline_ns);
}

/// Opens the pair at `host` with the given tag and writes `records` one after
/// another, creating the WAL file the elephant normally creates.
fn testWriter(
    ctrl: *resources.Controller,
    host: u8,
    tag: u128,
    records: u32,
    record_len: usize,
) !void {
    const dir = try ctrl.indexDirPath(0);
    defer ctrl.allocator.free(dir);
    const path = try wal.walPath(ctrl.allocator, dir, host, 0, tag);
    defer ctrl.allocator.free(path);

    const created = try createWalFile(path);
    _ = std.os.linux.close(created);

    const writer = try ctrl.walOpenWrite(host, 0, tag);
    const data = try ctrl.allocator.alloc(u8, record_len);
    defer ctrl.allocator.free(data);
    @memset(data, 0x5a);

    var i: u32 = 0;
    while (i < records) : (i += 1) {
        try writer.write(tag + 1 + i, tag + i, data);
    }
}

/// Creates the WAL file the elephant would have created and opens its writer:
/// the window's old side, registered on its pair.
pub fn openPairWriter(ctrl: *resources.Controller, host: u8, index: u16, tag: u128) !*wal.WalWriteFile {
    try ctrl.ensureIndexDir(index);
    const dir = try ctrl.indexDirPath(index);
    defer ctrl.allocator.free(dir);
    const path = try wal.walPath(ctrl.allocator, dir, host, index, tag);
    defer ctrl.allocator.free(path);
    const fd = try createWalFile(path);
    _ = std.os.linux.close(fd);
    return ctrl.walOpenWrite(host, index, tag);
}

/// The window's new side: the file created the elephant's way, then adopted on
/// temp ring `k`, chained from the clone state.
pub fn adoptWindowWriter(
    ctrl: *resources.Controller,
    host: u8,
    index: u16,
    k: u32,
    tag: u128,
    clone_state: u128,
) !*wal.WalWriteFile {
    try ctrl.ensureIndexDir(index);
    const dir = try ctrl.indexDirPath(index);
    defer ctrl.allocator.free(dir);
    const path = try wal.walPath(ctrl.allocator, dir, host, index, tag);
    defer ctrl.allocator.free(path);
    const fd = try createWalFile(path);
    return ctrl.walAdoptWrite(host, index, k, clone_state, fd);
}

/// The bytes of one file, read back whole.
pub fn readFileBytes(allocator: std.mem.Allocator, path: [:0]const u8) ![]u8 {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    const fd: posix.fd_t = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);

    const size = try res_handle.fileSize(fd);
    const bytes = try allocator.alloc(u8, @intCast(size));
    errdefer allocator.free(bytes);

    var got: usize = 0;
    while (got < bytes.len) {
        const res = std.os.linux.pread(fd, bytes[got..].ptr, bytes.len - got, @intCast(got));
        const read_errno = std.os.linux.errno(res);
        if (read_errno != .SUCCESS) return std.posix.unexpectedErrno(read_errno);
        if (res == 0) break;
        got += res;
    }
    return bytes[0..got];
}

/// Writes `bytes` into `path`, creating or truncating it.
fn writeFileBytes(path: []const u8, bytes: []const u8) !void {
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

/// A controller over a throwaway WAL root and a plain file standing in for the
/// NVDIMM, for the PMEM-shape startup tests.
pub const StartupPmem = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    device: []u8,
    cfg: config.Config,
    ctrl: resources.Controller,
    live: bool = false,

    pub fn init(self: *StartupPmem, hosts: u32) !void {
        const allocator = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{self.tmp.sub_path[0..]});
        errdefer allocator.free(self.dir);
        self.device = try std.fmt.allocPrint(allocator, "{s}/pmem0", .{self.dir});
        errdefer allocator.free(self.device);

        self.cfg = try file.testConfig(self.dir, hosts, 1, .{ .registry_keep = 2 });
        self.cfg.wal = .{ .pmem = .{
            .dir = self.dir,
            .device = self.device,
            .buffers = 8,
            .lba = config.kib(1),
            .hosts = hosts,
        } };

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

        try self.openCtrl();
    }

    fn openCtrl(self: *StartupPmem) !void {
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        self.live = true;
    }

    pub fn reopen(self: *StartupPmem) !void {
        self.ctrl.deinit();
        self.live = false;
        try self.openCtrl();
    }

    pub fn deinit(self: *StartupPmem) void {
        if (self.live) self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        std.testing.allocator.free(self.device);
        self.tmp.cleanup();
    }
};

pub fn fileExists(path: [:0]const u8) bool {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (std.os.linux.errno(fd_raw) != .SUCCESS) return false;
    _ = std.os.linux.close(@intCast(fd_raw));
    return true;
}

/// Writes a chain into battery area `area_idx` and into the WAL file named
/// `file_tag`: records `from..=to`, chained from `start_floor`. The writer is
/// a plain local, never registered on the controller.
pub fn writeJ2Chain(
    ctrl: *resources.Controller,
    host: u8,
    index: u16,
    area_idx: usize,
    file_tag: u128,
    start_floor: u128,
    from: u128,
    to: u128,
) !u128 {
    try ctrl.ensureIndexDir(index);
    const dir = try ctrl.indexDirPath(index);
    defer ctrl.allocator.free(dir);
    const path = try wal.walPath(ctrl.allocator, dir, host, index, file_tag);
    defer ctrl.allocator.free(path);

    const fd = try createWalFile(path);
    var writer = wal.WalWriteFile.init(res_handle.adopt(fd), file.j2Area(ctrl, area_idx), ctrl.cfg.wal, host, index, start_floor);
    file.J2FileSink.install(&writer);

    var s = from;
    while (s <= to) : (s += 1) {
        var op = file.j2Op(s);
        try writer.write(s, writer.head, &op);
    }
    const head = writer.head;
    _ = std.os.linux.close(fd);
    return head;
}

/// Dumps the sessions of `states` under `snapshot.<host>.<index>.<tag>`.
pub fn writeJ2Snapshot(
    ctrl: *resources.Controller,
    host: u8,
    index: u16,
    tag: u128,
    states: []const u128,
) !void {
    var st = try file.j2State(ctrl, states);
    defer ctrl.deinitIndexState(&st);

    var dump: std.ArrayList(u8) = .empty;
    defer dump.deinit(ctrl.allocator);
    try ctrl.dumpIndexState(&st, &.{}, &dump);

    const dir = try ctrl.indexDirPath(index);
    defer ctrl.allocator.free(dir);
    const path = try wal.snapshotPath(ctrl.allocator, dir, host, index, tag);
    defer ctrl.allocator.free(path);
    try writeFileBytes(path, dump.items);
}

/// One crash-table row, built as files plus battery state and then driven
/// through the **full** startup sequence, not only the adoption rule.
pub fn runJ2Row(row: file.J2Row) !void {
    const allocator = std.testing.allocator;

    var f: StartupPmem = undefined;
    try f.init(1);
    defer f.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const k: u32 = 0;
    const old_tag: u128 = 0x10;
    const x: u128 = 0x14;
    const all_states = [_]u128{ 0x11, 0x12, 0x13, 0x14, 0x15, 0x16 };
    const clone_states = [_]u128{ 0x11, 0x12, 0x13, 0x14 };
    const tail_states = [_]u128{ 0x15, 0x16 };
    const pair_idx = wal.areaIndex(host, index, 1);

    try f.ctrl.ensureIndexDir(index);
    try f.ctrl.acquireWalBattery();

    // The old pair: an empty snapshot at its own tag and a WAL that holds the
    // whole history. The registry state is the snapshot's state, the tag.
    try writeJ2Snapshot(&f.ctrl, host, index, old_tag, &.{});
    _ = try writeJ2Chain(&f.ctrl, host, index, pair_idx, old_tag, old_tag, all_states[0], all_states[all_states.len - 1]);

    if (row == .create_to_mark) {
        // The create reply arrived; the handler pass never did, so there is no
        // temp chain: only the empty new file.
        const dir = try f.ctrl.indexDirPath(index);
        defer allocator.free(dir);
        const path = try wal.walPath(allocator, dir, host, index, x);
        defer allocator.free(path);
        const created = try createWalFile(path);
        _ = std.os.linux.close(created);
    } else {
        // The clone's snapshot and the window's chain on temp ring k.
        try writeJ2Snapshot(&f.ctrl, host, index, x, &clone_states);
        const temp_idx = wal.tempAreaIdx(k, f.ctrl.wal_pairs);
        _ = try writeJ2Chain(&f.ctrl, host, index, temp_idx, x, x, tail_states[0], tail_states[1]);
    }

    // The pair area's state at the crash.
    const pair = file.j2Area(&f.ctrl, pair_idx);
    const temp = file.j2Area(&f.ctrl, wal.tempAreaIdx(k, f.ctrl.wal_pairs));
    switch (row) {
        // The old chain is the pair area's from the chain write above.
        .create_to_mark, .mark_to_commit, .commit_to_copy => {},
        .mid_copy => {
            // The copy started and tore: half of the data array and the first
            // two header lines.
            const half = pair.data.len / 2;
            @memcpy(pair.data[0..half], temp.data[0..half]);
            @memcpy(
                std.mem.sliceAsBytes(pair.headers[0..2]),
                std.mem.sliceAsBytes(temp.headers[0..2]),
            );
        },
        .copy_to_clear, .post_swap => {
            @memcpy(pair.data, temp.data);
            @memcpy(std.mem.sliceAsBytes(pair.headers), std.mem.sliceAsBytes(temp.headers));
        },
    }

    // The mark, when the handler pass had published it.
    switch (row) {
        .create_to_mark, .post_swap => {},
        else => try f.ctrl.publishAdoptionMark(host, index, k, x),
    }

    // The registry: the old line wins until the dump's rewrite commits.
    const old_dir = try f.ctrl.indexDirPath(index);
    defer allocator.free(old_dir);
    const old_snapshot = try wal.snapshotPath(allocator, old_dir, host, index, old_tag);
    defer allocator.free(old_snapshot);
    const old_wal = try wal.walPath(allocator, old_dir, host, index, old_tag);
    defer allocator.free(old_wal);
    const new_snapshot = try wal.snapshotPath(allocator, old_dir, host, index, x);
    defer allocator.free(new_snapshot);
    const new_wal = try wal.walPath(allocator, old_dir, host, index, x);
    defer allocator.free(new_wal);
    switch (row) {
        .create_to_mark, .mark_to_commit => try f.ctrl.rewriteRegistry(index, .{
            .host_idx = host,
            .snapshot_path = old_snapshot,
            .wal_path = old_wal,
            .state = old_tag,
        }),
        else => try f.ctrl.rewriteRegistry(index, .{
            .host_idx = host,
            .snapshot_path = new_snapshot,
            .wal_path = new_wal,
            .state = x,
        }),
    }

    // The crash and the full startup sequence: adoption rule, registry,
    // snapshot, writer, (bring-tail) and replay.
    try f.reopen();

    const ring_idx: u16 = 1 + index;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const logger = try f.ctrl.getLogger(ring_idx);
    defer file.dropTestLogger(&f.ctrl, logger);

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);

    try snapshot.recoverPair(&f.ctrl, &f.ctrl.rings[ring_idx], &logger.logger, index, host, &st);

    // Every row converges on the same recovered state: the same sessions and
    // the same walked head, by whichever branch.
    try std.testing.expectEqual(@as(u128, all_states[all_states.len - 1]), st.state);
    try std.testing.expectEqual(all_states.len, st.sessions.count());
    var reference = try file.j2State(&f.ctrl, &all_states);
    defer f.ctrl.deinitIndexState(&reference);
    try file.expectSameSessions(&reference, &st);

    // The mark is gone and the pair's writer resumes from the recovered head.
    try std.testing.expectEqual(@as(u8, 0), file.pairControlLine(&f.ctrl).snapshot_in_progress);
    try std.testing.expectEqual(@as(u128, all_states[all_states.len - 1]), f.ctrl.wal_writers[pair_idx].?.head);

    // The winning line is the old one before the commit and the new one after.
    const entries = (try f.ctrl.loadRegistry(index)).?;
    defer f.ctrl.freeRegistry(entries);
    const winner = resources.Controller.lastLineFor(entries, host).?;
    const expected_tag: u128 = switch (row) {
        .create_to_mark, .mark_to_commit => old_tag,
        else => x,
    };
    try std.testing.expectEqual(expected_tag, wal.walTagFromPath(winner.wal_path).?);
    try std.testing.expectEqual(expected_tag, winner.state);
}

pub fn socketPair() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    const res = std.os.linux.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (std.os.linux.errno(res) != .SUCCESS) return error.SocketPairFailed;
    return fds;
}

pub fn listenLoopback() !struct { fd: posix.fd_t, port: u16 } {
    const fd = try zigring.createTCPServerSocket();
    errdefer _ = std.os.linux.close(fd);

    const ip = std.Io.net.Ip4Address.loopback(0);
    var addr = posix.sockaddr.in{
        .family = posix.AF.INET,
        .port = 0,
        .addr = @bitCast(ip.bytes),
    };

    const bind_res = std.os.linux.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    if (std.os.linux.errno(bind_res) != .SUCCESS) return error.BindFailed;
    const listen_res = std.os.linux.listen(fd, 8);
    if (std.os.linux.errno(listen_res) != .SUCCESS) return error.ListenFailed;

    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    const name_res = std.os.linux.getsockname(fd, @ptrCast(&addr), &len);
    if (std.os.linux.errno(name_res) != .SUCCESS) return error.GetSockNameFailed;

    return .{ .fd = fd, .port = std.mem.nativeToBig(u16, addr.port) };
}

/// Sets up an established link between the entry and a live socket pair: the
/// entry holds one end, the test drives the peer on the other.
pub fn establishedLink(f: *file.LinkFixture) !struct { entry: *cluster_transport.LinkEntry, fds: [2]posix.fd_t } {
    const entry = try f.entry();
    const fds = try socketPair();
    entry.fd = res_handle.adopt(fds[0]);
    entry.state = .up;
    return .{ .entry = entry, .fds = fds };
}

/// Writes one client frame to the fixture's peer end.
pub fn sendOp(fx: *ClientFixture, op: client_protocol.Op, args: client_protocol.Args) !void {
    try sendOpOn(fx, 0, op, args);
}

/// Writes one client frame to the peer end of the connection at `peer_idx`: a
/// test that broke the first connection keeps talking over the one that
/// replaced it.
fn sendOpOn(fx: *ClientFixture, peer_idx: usize, op: client_protocol.Op, args: client_protocol.Args) !void {
    var storage: [client_protocol.FRAME_CAP]u8 = undefined;
    const len = try client_protocol.encodeFrame(&storage, op, args);
    try res_handle.writeAll(fx.peer(peer_idx), storage[0..len]);
}

/// Reads and decodes one answer frame.
pub fn readOp(fx: *ClientFixture, deadline_ns: u64) !file.AnswerView {
    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const len = try file.readAnswer(fx.peer(0), &body, deadline_ns);
    const decoded = try client_protocol.decode(body[0..len]);

    var view: file.AnswerView = .{ .op = decoded.op };
    switch (decoded.args) {
        .commit_create => |value| {
            view.correlation_id = value.correlation_id;
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        .commit_append => |value| {
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        .commit_overwrite => |value| {
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        .commit_close => |value| {
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        .commit_repeat => |value| {
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        .commit_pulse => |value| {
            view.session_id = value.session_id;
            if (value.err) |err| view.code = err.known();
        },
        else => {},
    }
    return view;
}

/// Creates one session through the wire and returns the id its commit named.
pub fn createSession(fx: *ClientFixture, deadline_ns: u64, payload: []const u8) !u128 {
    return createNamed(fx, "marker", payload, deadline_ns);
}

/// Creates one session of `name` through the wire and returns the id its commit
/// named.
pub fn createNamed(fx: *ClientFixture, name: []const u8, payload: []const u8, deadline_ns: u64) !u128 {
    try sendOp(fx, .create, .{ .create = .{
        .correlation_id = 1,
        .compensator = name,
        .payload = payload,
    } });
    driveIndex(fx, deadline_ns);
    const answer = try readOp(fx, deadline_ns);
    try std.testing.expectEqual(client_protocol.Op.commit_create, answer.op);
    try std.testing.expectEqual(@as(?client_protocol.Code, null), answer.code);
    return answer.session_id;
}

/// Parks the session in the replay queue and then lets the driver compensate it
/// under `new_id`: exactly the state a delivery attempt starts from.
pub fn compensateQueued(fx: *ClientFixture, session_id: u128, new_id: u128) !void {
    const parked = try fx.logic.onMutation(0, .{ .repeat = .{
        .session_id = session_id,
        .retry_time = 1,
    } });
    file.commitPlans(&fx.frame, 0, parked.slice());
    file.finishBatch(&fx.frame, 0);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    const compensated = try fx.logic.onMutation(0, .{ .compensate = .{
        .new_id = new_id,
        .original_id = session_id,
    } });
    file.commitPlans(&fx.frame, 0, compensated.slice());
    file.finishBatch(&fx.frame, 0);
    try std.testing.expect(fx.set.sessions.get(new_id) != null);
}

/// Reads and decodes one delivery frame from the fixture's `peer_idx` end.
pub fn readDelivery(fx: *ClientFixture, peer_idx: usize, deadline_ns: u64) !file.DeliveryView {
    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const len = try file.readAnswer(fx.peer(peer_idx), &body, deadline_ns);
    const decoded = try client_protocol.decode(body[0..len]);
    try std.testing.expectEqual(client_protocol.Op.compensation_delivery, decoded.op);

    const value = decoded.args.compensation_delivery;
    var view = file.DeliveryView{
        .session_id = value.session_id,
        .final = value.final,
        .payload_len = value.payload.len,
    };
    switch (value.meta) {
        .head => |head| view.head = head,
        .seq_id => |seq| view.seq_id = seq,
    }
    @memcpy(view.payload[0..value.payload.len], value.payload);
    return view;
}

/// Creates a session of `name` whose stored bytes need more than one delivery
/// frame: a create and `appends` appends of `chunk` bytes each.
pub fn growSession(fx: *ClientFixture, name: []const u8, chunk: []const u8, appends: usize, deadline_ns: u64) !u128 {
    const session_id = try createNamed(fx, name, chunk, deadline_ns);
    var i: usize = 0;
    while (i < appends) : (i += 1) {
        try sendOp(fx, .append, .{ .append = .{ .session_id = session_id, .payload = chunk } });
        driveIndex(fx, deadline_ns);
        const answer = try readOp(fx, deadline_ns);
        try std.testing.expectEqual(client_protocol.Op.commit_append, answer.op);
    }
    return session_id;
}

/// Drives the index until the delivery attempt of `session_id` leaves the pool,
/// or the deadline passes. A completion the kernel has not delivered yet is a
/// reason to keep the loop turning, not a verdict.
pub fn driveUntilGone(fx: *ClientFixture, session_id: u128, deadline_ns: u64) !void {
    while (zigring.monotonicNs() < deadline_ns) {
        if (fx.frame.pool.?.findDelivery(session_id) == null) return;
        while (fx.ctrl.rings[1].ring.popCQE()) |cqe| file.stepCQE(&fx.frame, cqe);
        file.drainClientConns(&fx.frame);
        std.atomic.spinLoopHint();
    }
    if (fx.frame.pool.?.findDelivery(session_id) == null) return;
    return error.DeliveryStillRiding;
}

/// Drives the index until the session is no longer active, or the deadline
/// passes: the applied `park` or `close` the caller waits for is what ends it.
pub fn driveUntilInactive(fx: *ClientFixture, session_id: u128, deadline_ns: u64) !void {
    while (zigring.monotonicNs() < deadline_ns) {
        if (fx.set.sessions.get(session_id) == null) return;
        while (fx.ctrl.rings[1].ring.popCQE()) |cqe| file.stepCQE(&fx.frame, cqe);
        file.drainClientConns(&fx.frame);
        std.atomic.spinLoopHint();
    }
    if (fx.set.sessions.get(session_id) == null) return;
    return error.SessionStillActive;
}

pub fn sendAck(fx: *ClientFixture, session_id: u128, seq_id: u64) !void {
    try sendAckOn(fx, 0, session_id, seq_id);
}

pub fn sendAckOn(fx: *ClientFixture, peer_idx: usize, session_id: u128, seq_id: u64) !void {
    try sendOpOn(fx, peer_idx, .commit_compensation_delivery, .{ .commit_compensation_delivery = .{
        .session_id = session_id,
        .seq_id = seq_id,
    } });
}

/// Writes one acknowledgement that carries a refusal.
pub fn sendAckError(fx: *ClientFixture, session_id: u128, seq_id: u64, code: client_protocol.Code) !void {
    try sendOp(fx, .commit_compensation_delivery, .{ .commit_compensation_delivery = .{
        .session_id = session_id,
        .seq_id = seq_id,
        .err = .{ .code = @backingInt(code), .desc = @tagName(code) },
    } });
}

/// A connection of `compensator_id` that reports itself overloaded.
pub fn installRedConn(fx: *ClientFixture, compensator_id: u16) !void {
    try fx.install(compensator_id, null);
    const pool = fx.frame.pool.?;
    for (pool.conns) |*conn| {
        if (!conn.live or conn.compensator_id != compensator_id) continue;
        conn.metrics.force = .red;
        conn.busy_ns = zigring.monotonicNs();
    }
}

test "the index intake carries no queue" {
    // Every task reaches an index as a completion on its own ring, so the
    // module exports no inbound queue type and nothing can become a second
    // owner of a descriptor or of a shutdown signal. The window cap is the
    // whole replacement configuration.
    try std.testing.expect(!@hasDecl(file, "FrontMessage"));
    try std.testing.expect(!@hasDecl(file, "Inbox"));
    try std.testing.expectEqual(@as(u32, 64), file.queue_batch_k);
}

test "plain-mode records replay into a fresh data set after a reopen" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(
        testing.allocator,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path[0..]},
    );
    defer testing.allocator.free(dir);

    var cfg: config.Config = .{
        .indexes = 1,
        .elephants = 1,
        .queue_depth = 64,
        .cross_task_slots = 8,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = resources.testShmFor(dir) orelse return error.SkipZigTest, .dir = dir, .buffers = 32, .lba = config.kib(1) } },
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
        .compensators = config.Compensators.marker,
    };

    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    // The index thread's own ring carries both the flushes and the replay's
    // block reads, so the test drives the same two submission paths the
    // service loop does.
    try ctrl.initRing(0, 1);
    defer ctrl.rings[0].deinit();
    const ring = &ctrl.rings[0];
    const stream_io = wal.FileReadProcess.Io{ .stream = &ring.sqstream, .slots = &ring.slots };

    // The elephant creates the file under the index directory the pair lives
    // in; the test stands in for it (designs/SNAPSHOTS.md §2.3).
    try ctrl.ensureIndexDir(0);
    const index_dir = try ctrl.indexDirPath(0);
    defer testing.allocator.free(index_dir);

    const path = try wal.walPath(testing.allocator, index_dir, 0, 0, file.e2e_tag);
    defer testing.allocator.free(path);
    const created = try createWalFile(path);
    _ = std.os.linux.close(created);

    var written: [file.e2e_records]u128 = undefined;
    var ops: [file.e2e_records][file.e2e_op_len]u8 = undefined;
    for (&ops, 0..) |*op, i| {
        for (op, 0..) |*byte, j| byte.* = @truncate(j *% 31 +% i *% 7 +% 1);
    }
    for (&written, 0..) |*state_idx, i| state_idx.* = file.e2e_tag + 1 + i;

    {
        const writer = try ctrl.walOpenWrite(0, 0, file.e2e_tag);
        writer.attachStream(&ring.sqstream, &ring.slots);
        for (written, 0..) |state_idx, i| try writer.write(state_idx, writer.head, &ops[i]);
        try testing.expect(!writer.faulted);
        // `closeWalWrite` retries a parked submission and awaits the flush in
        // flight, so the file holds every record once it returns.
        ctrl.closeWalWrite(0, writer);
    }

    var fresh: state.IndexState = undefined;
    try ctrl.initIndexState(&fresh);
    defer ctrl.deinitIndexState(&fresh);

    var reference: state.IndexState = undefined;
    try ctrl.initIndexState(&reference);
    defer ctrl.deinitIndexState(&reference);

    var replay = file.Replay{ .ctrl = &ctrl, .st = &fresh };
    {
        const reader = try ctrl.walOpenRead(0, 0, file.e2e_tag);
        defer ctrl.walCloseRead(reader);
        const process = try reader.beginRead(
            testing.allocator,
            .read_all,
            .{ .ctx = &replay, .apply = file.Replay.apply },
        );
        defer reader.endRead(testing.allocator, process);
        try process.drive(stream_io);
        try testing.expect(process.done);
    }
    try testing.expectEqual(file.e2e_records, replay.applied);

    // The reference: the same ops applied live, in the order they were written.
    for (written, 0..) |state_idx, i| {
        reference.state = state_idx;
        _ = try ctrl.applyIndexOp(&reference, .{ .create = .{ .compensator = "marker", .payload = &ops[i] } });
    }

    try testing.expectEqual(reference.state, fresh.state);
    try testing.expectEqual(reference.sessions.count(), fresh.sessions.count());
    for (written) |state_idx| {
        const want = reference.sessions.get(state_idx) orelse return error.MissingReferenceSession;
        const got = fresh.sessions.get(state_idx) orelse return error.MissingReplayedSession;
        try testing.expectEqual(want.data.original_id, got.data.original_id);
        try testing.expectEqual(want.data.retry_count, got.data.retry_count);
        try testing.expectEqualStrings(want.data.compensator, got.data.compensator);
        try testing.expectEqualSlices(
            u8,
            want.data.data.backing[0..want.data.data.len],
            got.data.data.backing[0..got.data.data.len],
        );
    }
}

test "the index loop drains the CQ through a batch window" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{});
    // Enough room for more than one window in flight.
    cfg.queue_depth = 256;
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    try ctrl.initRing(0, 1);
    defer ctrl.rings[0].deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var frame = file.testFrame(&ctrl, 1, logger, &.{});

    const pending = file.queue_batch_k + 8;
    try file.postQuietCompletions(&ctrl, pending);
    try file.waitCqAtLeast(&ctrl.rings[1].ring, pending, 5 * std.time.ns_per_s);

    // One pass publishes at most one window, even though more is visible: the
    // ring's consumed head moves by the cap and stops there.
    const head_before = ctrl.rings[1].ring.cq_head.*;
    file.drainWindow(&frame);
    try testing.expectEqual(head_before + file.queue_batch_k, ctrl.rings[1].ring.cq_head.*);

    // The next pass takes the remainder.
    file.drainWindow(&frame);
    try testing.expectEqual(head_before + pending, ctrl.rings[1].ring.cq_head.*);

    // An empty ring publishes nothing.
    file.drainWindow(&frame);
    try testing.expectEqual(head_before + pending, ctrl.rings[1].ring.cq_head.*);
}

test "an empty pass parks only when no push is pending" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    try ctrl.initRing(0, 1);
    defer ctrl.rings[0].deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var frame = file.testFrame(&ctrl, 1, logger, &.{});

    // An idle ring with nothing visible may park.
    try testing.expect(file.mayPark(&frame));

    // A deferred snapshot push forbids parking: only this thread would send
    // it, so nothing else can wake the ring on its behalf.
    frame.snap.pending_push = .{ .slot_idx = 0, .target_ring_idx = 2 };
    try testing.expect(!file.mayPark(&frame));
    frame.snap.pending_push = null;

    // A visible completion keeps the pass spinning too.
    try file.postQuietCompletions(&ctrl, 1);
    try file.waitCqAtLeast(&ctrl.rings[1].ring, 1, 5 * std.time.ns_per_s);
    try testing.expect(!file.mayPark(&frame));

    // Once the window is published, the pass may park again.
    file.drainWindow(&frame);
    try testing.expect(file.mayPark(&frame));
}

test "the cross-task arm releases the slot it read" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    // Ring 0 sends, ring 1 is the index's own.
    try ctrl.initRing(0, 1);
    defer ctrl.rings[0].deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var frame = file.testFrame(&ctrl, 1, logger, &.{});

    // A synthetic in-flight procedure: `SnapshotDone` is its terminal reply.
    var job: resources.SnapshotJob = undefined;
    frame.snap.procedure = &job;

    const full = ctrl.cross_slots.freeCount();
    const slot_idx = try ctrl.cross_slots.acquire();
    ctrl.cross_slots.at(slot_idx).* = .{ .SnapshotDone = .{} };

    try ctrl.rings[0].ring.pushMsgRingFd(
        ctrl.rings[1].ring.fd,
        messages.CrossTaskMessageIdx,
        slot_idx,
        .{},
    );

    const cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.CrossTaskCqeTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    try testing.expectEqual(slot_idx, @as(u32, @intCast(cqe.res)));

    file.stepCQE(&frame, cqe);

    // The arm released the slot on read and the terminal reply cleared the
    // procedure.
    try testing.expectEqual(full, ctrl.cross_slots.freeCount());
    try testing.expect(frame.snap.procedure == null);
}

test "an index adopts a client link into its pool" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const fds = try socketPair();
    fx.peers[fx.peers_len] = fx.ctrl.adoptSocket(fds[1]);
    fx.peers_len += 1;
    var front = fx.ctrl.adoptSocket(fds[0]);

    const full = fx.ctrl.cross_slots.freeCount();
    const slot_idx = try fx.ctrl.cross_slots.acquire();
    fx.ctrl.cross_slots.at(slot_idx).* = .{ .ClientLink = .{
        .fd = fx.ctrl.borrowSocket(&front),
        .index_idx = 0,
        .compensator_id = 1,
        .ping_timeout_s = 4,
        .pulse_refresh_ms = 1800,
    } };
    // The post is the ownership transfer: the front keeps nothing.
    fx.ctrl.disownSocket(&front);

    try fx.ctrl.rings[0].ring.pushMsgRingFd(
        fx.ctrl.rings[1].ring.fd,
        messages.CrossTaskMessageIdx,
        slot_idx,
        .{},
    );

    const cqe = file.cqeBefore(&fx.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ClientLinkCqeTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    file.stepCQE(&fx.frame, cqe);

    // The common dispatch released the slot before the branch adopted the
    // number, and the number it adopted went into the pool.
    try testing.expectEqual(full, fx.ctrl.cross_slots.freeCount());
    const pool = fx.frame.pool.?;
    try testing.expectEqual(@as(usize, 3), pool.free_len);
    const conn = pool.at(installedSlot(&fx)).?;
    try testing.expect(conn.live);
    try testing.expectEqual(@as(u16, 1), conn.compensator_id);
    try testing.expectEqual(@as(?u8, null), conn.addr_idx);
    try testing.expectEqual(@as(u16, 4), conn.ping_timeout_s);
    try testing.expectEqual(@as(u16, 1800), conn.pulse_refresh_ms);
    // The connection is not closed behind the hand-over: the peer end stays
    // writable.
    const byte = [1]u8{'x'};
    try res_handle.writeAll(fx.peer(0), &byte);
}

test "a ping is answered with a commit ping on the fixed-file slot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);

    var ping_storage: [8]u8 = undefined;
    const ping_len = try client_protocol.encodeFrame(&ping_storage, .ping, .ping);
    try res_handle.writeAll(fx.peer(0), ping_storage[0..ping_len]);
    driveIndex(&fx, deadline);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try file.readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.commit_ping, decoded.op);
}

test "a partial frame is reassembled from two reads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const slot = installedSlot(&fx);

    // The prefix lands first, the op byte only on the second write.
    var ping_storage: [8]u8 = undefined;
    const ping_len = try client_protocol.encodeFrame(&ping_storage, .ping, .ping);
    try res_handle.writeAll(fx.peer(0), ping_storage[0..client_protocol.FRAME_PREFIX]);
    driveIndex(&fx, deadline);
    try std.testing.expectEqual(
        @as(usize, client_protocol.FRAME_PREFIX),
        fx.frame.pool.?.at(slot).?.filled,
    );

    try res_handle.writeAll(fx.peer(0), ping_storage[client_protocol.FRAME_PREFIX..ping_len]);
    driveIndex(&fx, deadline);
    try std.testing.expectEqual(@as(usize, 0), fx.frame.pool.?.at(slot).?.filled);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try file.readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.commit_ping, decoded.op);
}

test "an unknown op code closes the connection after a protocol error frame" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(0, null);

    // `0x7f` belongs to no class at all.
    const bad = [_]u8{ 0x01, 0x00, 0x7f };
    try res_handle.writeAll(fx.peer(0), &bad);
    driveIndex(&fx, deadline);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try file.readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.commit_repeat, decoded.op);
    const refusal = switch (decoded.args) {
        .commit_repeat => |value| value.err,
        else => return error.UnexpectedAnswer,
    };
    try std.testing.expectEqual(
        @backingInt(client_protocol.Code.protocol_error),
        (refusal orelse return error.ExpectedRefusal).code,
    );

    // Then the close: the frame's completion starts it, and the close-direct
    // completion frees the slot and the descriptor.
    driveIndex(&fx, deadline);
    try std.testing.expectEqual(@as(usize, 4), fx.frame.pool.?.free_len);
    try std.testing.expect(try file.readsEndOfStream(fx.peer(0)));
}

test "the index starts at the first frame after the greeting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // The front performed the greeting, so the index's first frame is already a
    // session operation. It is not a greeting and must not be read as one.
    try fx.install(1, null);

    var storage: [64]u8 = undefined;
    const len = try client_protocol.encodeFrame(&storage, .pulse, .{ .pulse = .{ .session_id = 7 } });
    try res_handle.writeAll(fx.peer(0), storage[0..len]);
    driveIndex(&fx, deadline);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try file.readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.commit_pulse, decoded.op);
    const answer = switch (decoded.args) {
        .commit_pulse => |value| value,
        else => return error.UnexpectedAnswer,
    };
    try std.testing.expectEqual(@as(u128, 7), answer.session_id);

    // The connection stays open: an unservable session operation is an answer,
    // not a protocol violation.
    try std.testing.expect(fx.frame.pool.?.at(installedSlot(&fx)).?.live);
}

test "a silent client is closed after two shard ping timeouts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const pool = fx.frame.pool.?;
    const conn = pool.at(installedSlot(&fx)).?;
    conn.last_frame_ns = zigring.monotonicNs();

    // Before the timeout nothing happens.
    file.sweepClientConns(&fx.frame, conn.last_frame_ns + 1);
    try std.testing.expect(conn.live);
    try std.testing.expect(!conn.ping_sent);

    // The first whole timeout sends a ping and starts the second window.
    const ping_ns: u64 = @intCast(fx.cfg.shard_ping_timeout.value());
    file.sweepClientConns(&fx.frame, conn.last_frame_ns + ping_ns);
    try std.testing.expect(conn.live);
    try std.testing.expect(conn.ping_sent);

    // A whole second timeout without a commit closes it.
    file.sweepClientConns(&fx.frame, conn.last_frame_ns + ping_ns);
    try std.testing.expect(!conn.live);
    try std.testing.expect(conn.closing);

    driveIndex(&fx, deadline);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try file.readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.ping, decoded.op);
}

test "a duplicate pool key closes the later connection and logs it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try fx.install(1, 2);
    const first = installedSlot(&fx);

    // The second connection names the same address: it is closed at once and
    // the pool keeps the first one.
    const fds = try socketPair();
    fx.peers[fx.peers_len] = fx.ctrl.adoptSocket(fds[1]);
    fx.peers_len += 1;
    var second = fx.ctrl.adoptSocket(fds[0]);
    file.installClientConn(&fx.frame, &second, 1, 2, 4, 1800);
    try std.testing.expect(!second.isHeld());

    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(fx.peer(1), &byte));

    const pool = fx.frame.pool.?;
    try std.testing.expectEqual(@as(usize, 3), pool.free_len);
    try std.testing.expectEqual(@as(?u16, first), pool.findKey(1, 2));
}

test "a failed dial drops the request and claims no slot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const pool = fx.frame.pool.?;
    pool.notePending(1, 2);
    try std.testing.expectEqual(@as(usize, 1), pool.pending_len);

    file.onCompensationLinkFailed(&fx.frame, .{ .index_idx = 0, .compensator_id = 1, .addr_idx = 2 });
    try std.testing.expectEqual(@as(usize, 0), pool.pending_len);

    // Nothing was installed and no slot was claimed: the failure is a line in
    // the log, not a connection.
    try std.testing.expectEqual(@as(usize, 4), pool.free_len);
}

test "a compensation link takes the address its request named" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const pool = fx.frame.pool.?;
    pool.notePending(1, 2);

    const fds = try socketPair();
    fx.peers[fx.peers_len] = fx.ctrl.adoptSocket(fds[1]);
    fx.peers_len += 1;
    var front = fx.ctrl.adoptSocket(fds[0]);

    file.onCompensationLink(&fx.frame, .{
        .fd = fx.ctrl.borrowSocket(&front),
        .index_idx = 0,
        .compensator_id = 1,
        .ping_timeout_s = 4,
        .pulse_refresh_ms = 1800,
    });
    fx.ctrl.disownSocket(&front);

    try std.testing.expectEqual(@as(usize, 0), pool.pending_len);
    const slot = installedSlot(&fx);
    const conn = pool.at(slot).?;
    try std.testing.expect(conn.live);
    try std.testing.expectEqual(@as(?u8, 2), conn.addr_idx);
    try std.testing.expectEqual(@as(?u16, slot), pool.findKey(1, 2));
}

test "the ticker asks for an address before it compensates" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    // No connection yet: the name has one free address and no suitable link.
    try std.testing.expect(!file.suitableConn(&fx.frame, 1));
    try std.testing.expectEqual(@as(?u8, 0), file.freeAddress(&fx.frame, 1));

    // Asking for it posts one request to the front and remembers the address.
    file.requestAddress(&fx.frame, 1, 0);
    const pool = fx.frame.pool.?;
    try std.testing.expectEqual(@as(usize, 1), pool.pending_len);

    // A live connection at that address makes the name suitable and the address
    // claimed.
    try fx.install(1, 0);
    try std.testing.expect(file.suitableConn(&fx.frame, 1));
    try std.testing.expectEqual(@as(?u8, null), file.freeAddress(&fx.frame, 1));
}

test "a client link with a foreign index is closed" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var frame = file.testFrame(&ctrl, 1, logger, &.{});
    try testing.expectEqual(@as(u16, 0), frame.index_idx);

    const fds = try socketPair();
    var front = ctrl.adoptSocket(fds[0]);
    var peer = ctrl.adoptSocket(fds[1]);
    defer ctrl.closeSocket(&peer);

    // The message was addressed to this ring's number, so a payload that names
    // another index is a miss the receiver refuses instead of adopting.
    file.onClientLink(&frame, .{ .fd = ctrl.takeSocket(&front), .index_idx = 1 });

    try testing.expect(!front.isHeld());
    try testing.expect(try file.readsEndOfStream(ctrl.borrowSocket(&peer)));
}

test "a client link is closed while the WAL is not serving" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    // A stopped and a frozen WAL both deny the front intake, and both leave the
    // descriptor closed and the peer with end of stream.
    for ([_]snapshot.Serve{ .stopped, .frozen }) |serve| {
        var frame = file.testFrame(&ctrl, 1, logger, &.{});
        frame.snap.serve = serve;
        // Only the WAL path is under test here, so the gate stays open.
        ctrl.setAccepting(frame.index_idx, true);

        const pair = try socketPair();
        var handed = ctrl.adoptSocket(pair[0]);
        var watcher = ctrl.adoptSocket(pair[1]);
        defer ctrl.closeSocket(&watcher);

        file.onClientLink(&frame, .{ .fd = ctrl.takeSocket(&handed), .index_idx = 0 });

        try testing.expect(!handed.isHeld());
        try testing.expect(try file.readsEndOfStream(ctrl.borrowSocket(&watcher)));
    }
}

test "a client link is closed while the index drains" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    // The other two refusals of §3.3: the soft drain still has sessions to
    // close, and the final drain already closed every link.
    for ([_]bool{ false, true }) |closed| {
        var frame = file.testFrame(&ctrl, 1, logger, &.{});
        frame.soft_draining = !closed;
        frame.links_closed = closed;
        // The drain alone is under test, so the gate stays open.
        ctrl.setAccepting(frame.index_idx, true);

        const pair = try socketPair();
        var handed = ctrl.adoptSocket(pair[0]);
        var watcher = ctrl.adoptSocket(pair[1]);
        defer ctrl.closeSocket(&watcher);

        file.onClientLink(&frame, .{ .fd = ctrl.takeSocket(&handed), .index_idx = 0 });

        try testing.expect(!handed.isHeld());
        try testing.expect(try file.readsEndOfStream(ctrl.borrowSocket(&watcher)));
    }
}

test "a client link is closed when the gate is closed" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var frame = file.testFrame(&ctrl, 1, logger, &.{});
    // The gate was never opened, and the WAL is serving every session: the
    // refusal here is the gate's own, not the WAL's.
    try testing.expect(!ctrl.accepts(frame.index_idx));
    try testing.expectEqual(snapshot.Serve.serving, frame.snap.serve);

    const pair = try socketPair();
    var handed = ctrl.adoptSocket(pair[0]);
    var watcher = ctrl.adoptSocket(pair[1]);
    defer ctrl.closeSocket(&watcher);

    file.onClientLink(&frame, .{ .fd = ctrl.takeSocket(&handed), .index_idx = 0 });

    try testing.expect(!handed.isHeld());
    try testing.expect(try file.readsEndOfStream(ctrl.borrowSocket(&watcher)));
}

test "a soft demand drains the index without closing sessions" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: file.DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();
    try fixture.openSession();

    try fixture.demand(messages.SoftShutdownMsgResult);

    // The drain is announced, not carried out: the hard stop is not taken and
    // the links stay up for the session that is still open.
    try testing.expect(fixture.frame.soft_draining);
    try testing.expect(!fixture.frame.stopping);
    try testing.expect(!fixture.frame.links_closed);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].sessions.count());
}

test "a hard demand stops the index at once" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: file.DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();
    try fixture.openSession();

    try fixture.demand(messages.HardShutdownMsgResult);

    // The loop takes the open session down on its next pass; the handler only
    // raises the flag, so nothing here waits for the drain.
    try testing.expect(fixture.frame.stopping);
}

test "a repeated demand does not reset the drain" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: file.DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();
    try fixture.openSession();

    try fixture.demand(messages.SoftShutdownMsgResult);
    try fixture.demand(messages.SoftShutdownMsgResult);
    try testing.expect(fixture.frame.soft_draining);
    try testing.expect(!fixture.frame.stopping);

    // A hard demand after a soft one keeps both flags, and a later soft demand
    // cannot put the stop back: the drain runs one way only.
    try fixture.demand(messages.HardShutdownMsgResult);
    try fixture.demand(messages.SoftShutdownMsgResult);
    try testing.expect(fixture.frame.soft_draining);
    try testing.expect(fixture.frame.stopping);
    try testing.expect(!fixture.frame.links_closed);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].sessions.count());
}

test "the gate drops on soft drain" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: file.DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();
    try fixture.openSession();

    // The gate opens at startup, before `INITIALIZED`; the front can route here.
    fixture.ctrl.setAccepting(fixture.frame.index_idx, true);
    try testing.expect(fixture.ctrl.accepts(0));

    try fixture.demand(messages.SoftShutdownMsgResult);

    // New sessions stop at the gate, while the open one keeps the drain going.
    try testing.expect(!fixture.ctrl.accepts(0));
    try testing.expect(fixture.frame.soft_draining);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].sessions.count());
}

test "an index reports its stop to the process" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: file.DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();

    // The report leaves for the init ring, the same ring the front and the
    // elephants report to. No front relays it any more, and no front has to
    // wait for it.
    file.reportDone(&fixture.ctrl, &fixture.ctrl.rings[1], fixture.frame.ring_idx);

    const cqe = file.cqeBefore(&fixture.ctrl.init_ring.ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ShutdownDoneCqeTimeout;
    try testing.expectEqual(messages.ShutdownDoneIdx, cqe.taskIdx());
    try testing.expectEqual(@as(i32, 1), cqe.res);
}

test "the repeating ticker produces SnapshotTickIdx completions" {
    const testing = std.testing;

    var ring: zigring.Ring = undefined;
    try ring.init(64, null);
    defer ring.deinit();

    var spec = std.os.linux.kernel_timespec{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
    try ring.pushTicker(messages.SnapshotTickIdx, &spec, 0, .{});

    var fired: u32 = 0;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (fired < 2) {
        const cqe = file.cqeBefore(&ring, deadline) orelse return error.SnapshotTickTimeout;
        if (cqe.taskIdx() != messages.SnapshotTickIdx) continue;
        try testing.expectEqual(std.os.linux.E.TIME, cqe.errno());
        try testing.expect(cqe.hasMore());
        fired += 1;
    }

    const cancel_idx: u64 = 0x1000;
    try ring.pushCancel(cancel_idx, messages.SnapshotTickIdx, .{});

    var saw_cancel = false;
    var saw_end = false;
    const cancel_deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (!saw_cancel or !saw_end) {
        const cqe = file.cqeBefore(&ring, cancel_deadline) orelse return error.SnapshotCancelTimeout;
        if (cqe.taskIdx() == cancel_idx) {
            if (cqe.res == 0) {
                saw_cancel = true;
            } else {
                // A shot raced the request's re-arm and the cancel matched
                // nothing: ask again. The ticker is unlimited, so it is still
                // there to find.
                try ring.pushCancel(cancel_idx, messages.SnapshotTickIdx, .{});
            }
        } else if (cqe.taskIdx() == messages.SnapshotTickIdx) {
            // The final completion of the canceled ticker.
            try testing.expect(!cqe.hasMore());
            try testing.expectEqual(std.os.linux.E.CANCELED, cqe.errno());
            saw_end = true;
        }
    }
}

test "the drain routes the snapshot tick to the tick pass" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var frame = file.testFrame(&ctrl, 1, logger, &.{});
    // A stopped thread makes the pass end after its skip guard: the counter is
    // the routing spy.
    frame.snap.serve = .stopped;

    file.stepCQE(&frame, .{ .user_data = messages.SnapshotTickIdx, .res = 0, .flags = 0 });

    try testing.expectEqual(@as(u32, 1), frame.snap.ticks);
    try testing.expect(frame.snap.procedure == null);
}

test "the bounded drain waits for both writers' in-flight flushes" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);
    old.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);
    new.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    defer {
        file.dropWindow(&frame);
        ctrl.snapshot_slots.release(k);
    }

    var op: [1006]u8 = undefined;
    @memset(&op, 0x22);
    try frame.snap.window.?.write(0x101, &op);
    try testing.expect(!frame.snap.window.?.quiet());
    try testing.expect(old.flush_in_flight and new.flush_in_flight);

    file.pumpWindow(&frame);

    // Both completions were stepped through the ordinary dispatch; the writers
    // are quiet and the events they carried are complete.
    try testing.expect(frame.snap.window.?.quiet());
    try testing.expect(!old.flush_in_flight and !old.flush_pending);
    try testing.expect(!new.flush_in_flight and !new.flush_pending);
    try testing.expectEqual(@as(u64, 1), old.flushed_upto);
    try testing.expectEqual(@as(u64, 1), new.flushed_upto);
    try testing.expectEqual(@as(usize, 0), frame.snap.window.?.pending.items.len);
}

test "the completion pass drains, copies, rewires, clears, revives and closes" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();
    try ctrl.initRing(2, 1);
    defer ctrl.rings[2].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);

    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    defer file.dropTestJob(&ctrl, job);
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    frame.snap.procedure = job;
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    // A window event: both sides' synchronous sinks make it durable at once.
    var op: [494]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 5);
    try frame.snap.window.?.write(0x101, &op);

    // The pair area's arrays before the copy: what the swap must reproduce.
    const buffers = cfg.wal.buffers();
    const arrays_len = buffers * cfg.wal.lba() + buffers * @sizeOf(wal.BufferHeader);
    const temp_start = wal.tempAreaIdx(k, ctrl.wal_pairs) * ctrl.wal_area_stride;
    const expected = try testing.allocator.dupe(
        u8,
        ctrl.wal_battery.?[temp_start..][0..arrays_len],
    );
    defer testing.allocator.free(expected);

    // An old-side fault had frozen the front before the completion arrived.
    old.faulted = true;
    frame.snap.serve = .frozen;
    const old_fd = res_handle.borrow(&old.fd);

    frame.snap.onReply(frame.host(), .{ .SnapshotDumped = .{} });
    file.pumpWindow(&frame);

    // The pair area is temp ring k's data and header arrays, byte for byte.
    const pair_bytes = ctrl.wal_battery.?[0..ctrl.wal_area_stride];
    try testing.expectEqualSlices(u8, expected, pair_bytes[0..arrays_len]);

    // The new writer is rewired onto the pair area and registered as its
    // writer; a further write lands there.
    const registered = ctrl.wal_writers[0].?;
    try testing.expectEqual(new, registered);
    try testing.expectEqual(@intFromPtr(pair_bytes.ptr), @intFromPtr(registered.data.ptr));
    var small: [10]u8 = undefined;
    @memset(&small, 0x77);
    try registered.write(0x102, 0x101, &small);
    try testing.expect(std.mem.indexOf(u8, pair_bytes, &small) != null);

    // The mark is gone, the old descriptor moved to the job and is still open,
    // and the final close is dispatched.
    const line = file.pairControlLine(&ctrl);
    try testing.expectEqual(@as(u8, 0), line.snapshot_in_progress);
    try testing.expectEqual(old_fd, res_handle.borrow(&job.old_fd));
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(
        std.os.linux.fcntl(old_fd, std.os.linux.F.GETFD, 0),
    ));
    try testing.expectEqual(resources.SnapshotPhase.close_sent, job.phase);
    try testing.expect(frame.snap.window == null);

    const close_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, close_cqe.taskIdx());
    const close_slot: u32 = @intCast(close_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(close_slot).SnapshotClose.job);
    ctrl.cross_slots.release(close_slot);

    // The swap revived the frozen front: the old writer is retired from the
    // live set, and the surviving one is healthy.
    try testing.expectEqual(snapshot.Serve.serving, frame.snap.serve);

    // A relapse after the swap finds no window and stops terminally.
    registered.faulted = true;
    frame.snap.onWriterFault(frame.host(), registered);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);

    // The terminal reply clears the in-flight flag.
    frame.snap.onReply(frame.host(), .{ .SnapshotDone = .{} });
    try testing.expect(frame.snap.procedure == null);
}

test "recordFits is the pair's lba boundary" {
    const testing = std.testing;

    // 494 op bytes frame to exactly one 512-byte buffer; one more does not.
    try testing.expect(file.recordFits(512, 494));
    try testing.expect(!file.recordFits(512, 495));
    try testing.expect(file.recordFits(512, 0));

    // The 1 MiB structural cap is a separate, unchanged refusal: this record
    // passes the lba check and the WAL itself answers `RecordTooLarge` for it.
    const lba: u32 = 1 << 20;
    const fits_op = lba - 16 - 3;
    try testing.expect(file.recordFits(lba, fits_op));
    try testing.expect(!file.recordFits(lba, fits_op + 1));
    try testing.expect(wal.framedLen(fits_op) > wal.BLOCK_CONTENT);
}

test "the drain retries a flush backpressure parked" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    defer {
        file.dropWindow(&frame);
        ctrl.snapshot_slots.release(k);
    }

    // The old side's admission pre-check passes, its submission is parked.
    file.ParkOnceSink.reset();
    file.ParkOnceSink.install(old);

    var op: [1006]u8 = undefined;
    @memset(&op, 0x44);
    try frame.snap.window.?.write(0x101, &op);
    try testing.expect(old.flush_pending);
    try testing.expect(!old.flush_in_flight);
    try testing.expect(!frame.snap.window.?.quiet());

    file.pumpWindow(&frame);

    // The retry took the parked submission, which completed synchronously: no
    // completion was owed to the drain.
    try testing.expectEqual(@as(u32, 3), file.ParkOnceSink.calls);
    try testing.expect(!old.flush_pending);
    try testing.expectEqual(@as(u64, 1), old.flushed_upto);
    try testing.expect(frame.snap.window.?.quiet());
}

test "a coalesced flush takes one ring slot for the whole run" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{});
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    // The writer flushes through the real ring, so the run is a real SQE.
    const pair = try openPairWriter(&ctrl, 0, 0, 0x200);
    pair.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

    // A record framing to exactly two buffers fills both in one write, so the
    // queue offers them as one run.
    const op = try testing.allocator.alloc(u8, 2 * @as(usize, pair.lba) - 18);
    defer testing.allocator.free(op);
    @memset(op, 0x77);

    try pair.write(0x201, 0x200, op);
    try testing.expect(pair.flush_in_flight);
    try testing.expect(!pair.flush_pending);
    try testing.expectEqual(@as(u32, 2), pair.ring_sink.inflight_count);

    // One slot holds the whole run: the queue carries one flush entry, not one
    // per buffer.
    var live: usize = 0;
    for (ctrl.rings[1].slots.slots.slots) |element| {
        if (!element.exists) continue;
        if (std.meta.activeTag(element.value) == .wal_flush) live += 1;
    }
    try testing.expectEqual(@as(usize, 1), live);

    while (pair.flush_in_flight) {
        const cqe = ctrl.rings[1].ring.popCQE() orelse {
            ctrl.rings[1].ring.park();
            continue;
        };
        pair.flushResult(cqe);
    }

    // One completion retired both buffers, and the slot with them.
    try testing.expectEqual(@as(u64, 2), pair.flushed_upto);
    var after: usize = 0;
    for (ctrl.rings[1].slots.slots.slots) |element| {
        if (!element.exists) continue;
        if (std.meta.activeTag(element.value) == .wal_flush) after += 1;
    }
    try testing.expectEqual(@as(usize, 0), after);
}

test "a reply-triggered drain waits for the committed batch cursor" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();
    try ctrl.initRing(2, 1);
    defer ctrl.rings[2].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    // A live window and a procedure, exactly as the completion test builds
    // them, but on the real ring so the batch window is exercised.
    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    old.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);
    new.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    defer file.dropTestJob(&ctrl, job);
    job.phase = .dump_sent;
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    frame.snap.procedure = job;
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    // The dump reply lands first: wait for its completion before the window
    // submits anything, so the CQ order is deterministic.
    const slot_idx = try ctrl.cross_slots.acquire();
    ctrl.cross_slots.at(slot_idx).* = .{ .SnapshotDumped = .{} };
    try ctrl.rings[2].ring.pushMsgRingFd(
        ctrl.rings[1].ring.fd,
        messages.CrossTaskMessageIdx,
        slot_idx,
        .{},
    );
    const reply_deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (ctrl.rings[1].ring.cq_tail.* -% ctrl.rings[1].ring.cq_head.* == 0) {
        if (zigring.monotonicNs() >= reply_deadline) return error.SnapshotReplyTimeout;
        std.atomic.spinLoopHint();
    }

    // One event through the window, so the CQ now holds
    // [reply, flush-completion].
    var op: [1006]u8 = undefined;
    @memset(&op, 0x66);
    try frame.snap.window.?.write(0x101, &op);
    try testing.expect(old.flush_in_flight and new.flush_in_flight);
    const flush_deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (ctrl.rings[1].ring.cq_tail.* -% ctrl.rings[1].ring.cq_head.* < 3) {
        if (zigring.monotonicNs() >= flush_deadline) return error.SnapshotFlushTimeout;
        std.atomic.spinLoopHint();
    }

    // The CQ window consumes the reply but does not publish its cursor yet.
    const before = ctrl.rings[1].ring.cq_head.*;
    var batch = ctrl.rings[1].ring.batchedCQ(file.queue_batch_k) orelse return error.MissingBatch;
    const reply = batch.popCQE() orelse return error.MissingCqe;
    try testing.expectEqual(messages.CrossTaskMessageIdx, reply.taskIdx());
    file.stepCQE(&frame, reply);
    try batch.commit();

    // The reply armed the continuation and was handled once: the head moved
    // exactly one completion forward, and the swap waits for the pump.
    try testing.expectEqual(before + 1, ctrl.rings[1].ring.cq_head.*);
    try testing.expectEqual(snapshot.Drain.swap, frame.snap.drain.?);
    try testing.expectEqual(resources.SnapshotPhase.dump_sent, job.phase);
    try testing.expectEqual(cross_task.SnapshotSlotStatus.in_flight, ctrl.snapshot_slots.at(k).status);
    try testing.expect(!ctrl.rings[2].ring.checkCQNotEmpty());

    // A duplicate completion of the same event is ignored, never re-entered.
    frame.snap.onReply(frame.host(), .{ .SnapshotDumped = .{} });
    try testing.expectEqual(snapshot.Drain.swap, frame.snap.drain.?);
    try testing.expectEqual(resources.SnapshotPhase.dump_sent, job.phase);

    // The pump finishes the swap outside the batch: each flush is consumed
    // once and exactly one final close is sent.
    file.drainPump(&frame);
    try testing.expect(frame.snap.drain == null);
    try testing.expect(frame.snap.window == null);
    try testing.expectEqual(resources.SnapshotPhase.close_sent, job.phase);
    // The retired old writer is gone; the surviving one carries the event and
    // the single flush the pump consumed.
    try testing.expectEqual(new, ctrl.wal_writers[0].?);
    try testing.expectEqual(@as(u64, 1), new.flushed_upto);
    try testing.expectEqual(@as(u128, 0x101), new.head);

    const close_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    const close_slot: u32 = @intCast(close_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(close_slot).SnapshotClose.job);
    ctrl.cross_slots.release(close_slot);
    try testing.expect(ctrl.rings[2].ring.popCQE() == null);
}

test "the end-to-end plain-mode procedure commits, swaps and replays" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);

    // The barrier is 1 MiB, so the two large records below fire the tick; the
    // interval is irrelevant because the test calls `tickPass` directly.
    var cfg = try file.testConfig(dir, 1, 1, .{ .size_barrier = config.mib(1), .interval = config.seconds(3600), .slots = 2, .registry_keep = 8 });
    cfg.wal = .{ .shmem = .{ .shm = resources.testShmFor(dir) orelse return error.SkipZigTest, .dir = dir, .buffers = 2048, .hosts = 1, .lba = config.kib(1) } };
    const states = [_]u128{ 0x101, 0x102, 0x103, 0x104, 0x105 };
    const old_tag: u128 = 0x100;
    const elephant_ring: u16 = 1 + cfg.indexes;

    // 19 framing bytes plus a 600 KiB payload fills exactly 600 one-KiB
    // buffers, so the record ends on a buffer boundary and is durable at once.
    const big_op_len: usize = 600 * 1024 - 19;
    const op = try allocator.alloc(u8, big_op_len);
    defer allocator.free(op);
    for (op, 0..) |*byte, i| byte.* = @truncate(i *% 17 +% 1);

    var saved_wal: ?[:0]u8 = null;
    var saved_snapshot: ?[:0]u8 = null;
    var saved_old: ?[:0]u8 = null;
    defer if (saved_wal) |path| allocator.free(path);
    defer if (saved_snapshot) |path| allocator.free(path);
    defer if (saved_old) |path| allocator.free(path);
    var saved_k: u32 = 0;

    {
        var ctrl: resources.Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        try ctrl.initRing(1, 1);
        defer ctrl.rings[1].deinit();
        try ctrl.initRing(elephant_ring, 1);
        defer ctrl.rings[elephant_ring].deinit();

        const logger = try ctrl.getLogger(1);
        defer file.dropTestLogger(&ctrl, logger);

        var el = snapshot.Elephant{ .ctrl = &ctrl, .log = &logger.logger, .ring_idx = elephant_ring };

        var sets = [_]state.IndexState{undefined};
        try ctrl.initIndexState(&sets[0]);
        defer ctrl.deinitIndexState(&sets[0]);

        // The pre-procedure pair: a WAL under an earlier tag, serving through
        // the index's own ring, exactly as the loop wires it.
        const pair = try openPairWriter(&ctrl, 0, 0, old_tag);
        pair.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

        var frame = file.testFrame(&ctrl, 1, logger, &sets);
        const slots_full = ctrl.snapshot_slots.freeCount();

        // Two records before the tick; drain each so the next one has buffers.
        var i: usize = 0;
        while (i < 2) : (i += 1) {
            try pair.write(states[i], pair.head, op);
            sets[0].state = states[i];
            _ = try ctrl.applyIndexOp(&sets[0], .{ .create = .{ .compensator = "marker", .payload = op } });
            file.drainWriterQuiet(&frame, pair);
        }
        try testing.expectEqual(@as(u128, states[1]), sets[0].state);

        // The tick: the pair is over the barrier and its state is the tag X.
        frame.snap.onTick(frame.host());
        const job = frame.snap.procedure orelse return error.SnapshotNotStarted;
        var job_live = true;
        defer if (job_live) file.dropTestJob(&ctrl, job);
        try testing.expectEqual(@as(u128, states[1]), job.tag);

        // The pair keeps serving between the tick and the create reply: the
        // clone state Y is ahead of the name tag X.
        try pair.write(states[2], pair.head, op);
        sets[0].state = states[2];
        _ = try ctrl.applyIndexOp(&sets[0], .{ .create = .{ .compensator = "marker", .payload = op } });
        file.drainWriterQuiet(&frame, pair);

        // F1, the real handler: the create request's slot is released on read.
        const create_cqe = file.cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        try testing.expectEqual(messages.CrossTaskMessageIdx, create_cqe.taskIdx());
        const create_slot: u32 = @intCast(create_cqe.res);
        try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(create_slot).SnapshotCreate.job);
        ctrl.cross_slots.release(create_slot);
        el.createSnapshot(job);
        saved_wal = try allocator.dupeSentinel(u8, job.wal_path, 0);
        saved_snapshot = try allocator.dupeSentinel(u8, job.snapshot_path, 0);
        saved_k = job.k;

        // The fd reply lands on the index ring; the ordinary dispatch runs the
        // handler pass: mark, clone, adopt, composite, dump dispatch.
        const fd_cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        file.stepCQE(&frame, fd_cqe);
        const window = &(frame.snap.window orelse return error.SnapshotWindowMissing);
        try testing.expectEqual(@as(u128, states[2]), job.clone.state);

        // One window event: new first, then old, both through the ring.
        try window.write(states[3], op);
        file.pumpWindow(&frame);
        try testing.expect(window.quiet());
        try testing.expectEqual(@as(u128, states[3]), window.new.head);
        try testing.expectEqual(@as(u128, states[3]), window.old.head);

        // F2, the real handler: the dump, the registry commit and the reply.
        const dump_cqe = file.cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        const dump_slot: u32 = @intCast(dump_cqe.res);
        try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(dump_slot).SnapshotDump.job);
        ctrl.cross_slots.release(dump_slot);
        el.dumpSnapshot(job);

        // The completion: the drain, the copy, the clear, the revival and the
        // close dispatch.
        const dumped_cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        file.stepCQE(&frame, dumped_cqe);
        file.pumpWindow(&frame);
        try testing.expect(frame.snap.window == null);
        try testing.expectEqual(resources.SnapshotPhase.close_sent, job.phase);

        // F3, the real handler: the old fd's close and the terminal reply.
        const close_cqe = file.cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        const close_slot: u32 = @intCast(close_cqe.res);
        try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(close_slot).SnapshotClose.job);
        ctrl.cross_slots.release(close_slot);
        el.closeSnapshot(job);
        job_live = false;

        const done_cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        file.stepCQE(&frame, done_cqe);
        try testing.expect(frame.snap.procedure == null);

        // The registry holds exactly one line: the new WAL and snapshot, with
        // the clone state Y.
        const entries = (try ctrl.loadRegistry(0)) orelse return error.RegistryMissing;
        defer ctrl.freeRegistry(entries);
        try testing.expectEqual(@as(usize, 1), entries.len);
        try testing.expectEqual(@as(u128, states[2]), entries[0].state);
        try testing.expectEqualStrings(saved_wal.?, entries[0].wal_path);
        try testing.expectEqualStrings(saved_snapshot.?, entries[0].snapshot_path);

        // The old WAL still exists on disk, but no line names it.
        const index_dir = try ctrl.indexDirPath(0);
        defer allocator.free(index_dir);
        saved_old = try wal.walPath(allocator, index_dir, 0, 0, old_tag);
        try testing.expect(fileExists(saved_old.?));
        try testing.expect(!std.mem.eql(u8, saved_old.?, entries[0].wal_path));

        // The snapshot loads and equals the pair at clone time: the three
        // sessions written before the window's event.
        const snapshot_bytes = try readFileBytes(allocator, saved_snapshot.?);
        defer allocator.free(snapshot_bytes);
        var loaded = try ctrl.loadIndexState(snapshot_bytes);
        defer ctrl.deinitLoadedIndex(&loaded);
        try testing.expectEqual(@as(u128, 0), loaded.st.state);
        try file.expectSameSessions(&sets[0], &loaded.st);

        // The surviving writer is the pair area's, not temp ring k's: the ring
        // is dead to the thread.
        const pair_idx = wal.areaIndex(0, 0, cfg.wal.hosts());
        const pair_bytes = ctrl.wal_battery.?[pair_idx * ctrl.wal_area_stride ..][0..ctrl.wal_area_stride];
        const temp_start = wal.tempAreaIdx(saved_k, ctrl.wal_pairs) * ctrl.wal_area_stride;
        const temp_bytes = ctrl.wal_battery.?[temp_start..][0..ctrl.wal_area_stride];
        const registered = ctrl.wal_writers[pair_idx].?;
        try testing.expectEqual(@intFromPtr(pair_bytes.ptr), @intFromPtr(registered.data.ptr));
        try testing.expect(@intFromPtr(registered.data.ptr) != @intFromPtr(temp_bytes.ptr));

        // The new writer serves further writes: the floor chains from the
        // window's head.
        try registered.write(states[4], registered.head, op);
        file.drainWriterQuiet(&frame, registered);
        try testing.expectEqual(@as(u128, states[4]), registered.head);

        // The procedure is over to its true end: the flag is clear and the
        // slot is back in the pool.
        try testing.expectEqual(slots_full, ctrl.snapshot_slots.freeCount());
    }

    // The restart: a fresh Controller over the same files replays the WAL over
    // the snapshot and reconstructs every session the procedure wrote.
    {
        var ctrl: resources.Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        try ctrl.initRing(1, 1);
        defer ctrl.rings[1].deinit();
        const logger = try ctrl.getLogger(1);
        defer file.dropTestLogger(&ctrl, logger);

        var st: state.IndexState = undefined;
        try ctrl.initIndexState(&st);
        defer ctrl.deinitIndexState(&st);

        try snapshot.recoverPair(&ctrl, &ctrl.rings[1], &logger.logger, 0, 0, &st);

        try testing.expectEqual(@as(u128, states[4]), st.state);
        try testing.expectEqual(@as(usize, 5), st.sessions.count());
        for (states) |state_idx| {
            try testing.expect(st.sessions.get(state_idx) != null);
        }
    }
}

test "the six crash-table rows all recover through the full startup sequence" {
    const rows = [_]file.J2Row{
        .create_to_mark,
        .mark_to_commit,
        .commit_to_copy,
        .mid_copy,
        .copy_to_clear,
        .post_swap,
    };
    for (rows) |row| try runJ2Row(row);
}

test "startup's bring-tail recovers the inter-write cut's surplus record" {
    const allocator = std.testing.allocator;

    var f: StartupPmem = undefined;
    try f.init(1);
    defer f.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const k: u32 = 0;
    const old_tag: u128 = 0x10;
    const x: u128 = 0x14;
    const old_states = [_]u128{ 0x11, 0x12, 0x13, 0x14, 0x15, 0x16 };
    const clone_states = [_]u128{ 0x11, 0x12, 0x13, 0x14 };
    const pair_idx = wal.areaIndex(host, index, 1);

    try f.ctrl.ensureIndexDir(index);
    try f.ctrl.acquireWalBattery();

    try writeJ2Snapshot(&f.ctrl, host, index, old_tag, &.{});
    _ = try writeJ2Chain(&f.ctrl, host, index, pair_idx, old_tag, old_tag, old_states[0], old_states[old_states.len - 1]);
    try writeJ2Snapshot(&f.ctrl, host, index, x, &clone_states);

    // The cut: the new side holds one record the old side never got.
    const temp_idx = wal.tempAreaIdx(k, f.ctrl.wal_pairs);
    _ = try writeJ2Chain(&f.ctrl, host, index, temp_idx, x, x, 0x15, 0x17);
    try f.ctrl.publishAdoptionMark(host, index, k, x);

    const dir = try f.ctrl.indexDirPath(index);
    defer allocator.free(dir);
    const old_snapshot = try wal.snapshotPath(allocator, dir, host, index, old_tag);
    defer allocator.free(old_snapshot);
    const old_wal = try wal.walPath(allocator, dir, host, index, old_tag);
    defer allocator.free(old_wal);
    try f.ctrl.rewriteRegistry(index, .{
        .host_idx = host,
        .snapshot_path = old_snapshot,
        .wal_path = old_wal,
        .state = old_tag,
    });

    try f.reopen();

    const ring_idx: u16 = 1 + index;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const logger = try f.ctrl.getLogger(ring_idx);
    defer file.dropTestLogger(&f.ctrl, logger);

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);

    try snapshot.recoverPair(&f.ctrl, &f.ctrl.rings[ring_idx], &logger.logger, index, host, &st);

    // The surplus is home: the old chain replays it, once, after the abort.
    try std.testing.expectEqual(@as(u128, 0x17), st.state);
    try std.testing.expectEqual(@as(usize, 7), st.sessions.count());
    var reference = try file.j2State(&f.ctrl, &.{ 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17 });
    defer f.ctrl.deinitIndexState(&reference);
    try file.expectSameSessions(&reference, &st);
    try std.testing.expectEqual(@as(u128, 0x17), f.ctrl.wal_writers[pair_idx].?.head);
}

test "the freeze ladder drains the window, revives at the swap and stops on relapse" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();
    try ctrl.initRing(2, 1);
    defer ctrl.rings[2].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    // Both sides flush through the real ring: the drain has real completions
    // to step, not synchronous no-ops.
    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    old.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);
    new.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    var job_live = true;
    defer if (job_live) file.dropTestJob(&ctrl, job);
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    frame.snap.procedure = job;
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    var op: [1006]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 17 +% 1);
    try frame.snap.window.?.write(0x101, &op);
    try testing.expect(old.flush_in_flight and new.flush_in_flight);

    // The old side faults mid-window: the front freezes, the window serves on.
    old.faulted = true;
    frame.snap.onWriterFault(frame.host(), old);
    try testing.expectEqual(snapshot.Serve.frozen, frame.snap.serve);

    // The completion pass's bounded drain steps the real flushes before the
    // copy; the swap retires the faulted writer and revives the front.
    frame.snap.onReply(frame.host(), .{ .SnapshotDumped = .{} });
    file.pumpWindow(&frame);
    try testing.expect(frame.snap.window == null);
    try testing.expectEqual(snapshot.Serve.serving, frame.snap.serve);
    try testing.expectEqual(resources.SnapshotPhase.close_sent, job.phase);

    var el = snapshot.Elephant{ .ctrl = &ctrl, .log = &logger.logger, .ring_idx = 2 };
    const close_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    const close_slot: u32 = @intCast(close_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(close_slot).SnapshotClose.job);
    ctrl.cross_slots.release(close_slot);
    el.closeSnapshot(job);
    job_live = false;

    const done_cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotReplyTimeout;
    file.stepCQE(&frame, done_cqe);
    try testing.expect(frame.snap.procedure == null);

    // A relapse after the swap finds no window and stops terminally.
    const live = ctrl.wal_writers[0].?;
    live.faulted = true;
    frame.snap.onWriterFault(frame.host(), live);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);
}

test "a stop mid-window completes the procedure on the control plane" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();
    try ctrl.initRing(2, 1);
    defer ctrl.rings[2].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    old.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);
    new.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    var job_live = true;
    defer if (job_live) file.dropTestJob(&ctrl, job);
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    frame.snap.procedure = job;
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    var op = file.j2Op(0x101);
    try frame.snap.window.?.write(0x101, &op);

    // A new-side flush fault is the ordinary terminal stop; ticks skip the
    // thread, but the procedure still completes on the control plane (rung 10).
    new.faulted = true;
    frame.snap.onWriterFault(frame.host(), new);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);

    frame.snap.onReply(frame.host(), .{ .SnapshotDumped = .{} });
    file.pumpWindow(&frame);
    try testing.expect(frame.snap.window == null);
    try testing.expectEqual(resources.SnapshotPhase.close_sent, job.phase);

    // The final close lands and the terminal reply clears the flag. The stop
    // stands: no swap revives a stopped thread.
    var el = snapshot.Elephant{ .ctrl = &ctrl, .log = &logger.logger, .ring_idx = 2 };
    const close_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    ctrl.cross_slots.release(@intCast(close_cqe.res));
    el.closeSnapshot(job);
    job_live = false;

    const done_cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotReplyTimeout;
    file.stepCQE(&frame, done_cqe);
    try testing.expect(frame.snap.procedure == null);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);
}

test "a failed registry rename leaves the old line winning and recovery-correct" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .size_barrier = config.mib(1), .interval = config.seconds(3600), .slots = 2, .registry_keep = 8 });
    cfg.wal = .{ .shmem = .{ .shm = resources.testShmFor(dir) orelse return error.SkipZigTest, .dir = dir, .buffers = 2048, .hosts = 1, .lba = config.kib(1) } };
    const old_tag: u128 = 0x100;
    const states = [_]u128{ 0x101, 0x102, 0x103, 0x104 };
    const elephant_ring: u16 = 1 + cfg.indexes;

    // 19 framing bytes plus a 600 KiB payload fills exactly 600 one-KiB
    // buffers, so the record ends on a buffer boundary and is durable at once.
    const big_op_len: usize = 600 * 1024 - 19;
    const op = try allocator.alloc(u8, big_op_len);
    defer allocator.free(op);
    for (op, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 3);

    var old_wal_path: ?[:0]u8 = null;
    var fixed_registry: ?[]u8 = null;
    defer if (old_wal_path) |path| allocator.free(path);
    defer if (fixed_registry) |bytes| allocator.free(bytes);

    {
        var ctrl: resources.Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        try ctrl.initRing(1, 1);
        defer ctrl.rings[1].deinit();
        try ctrl.initRing(elephant_ring, 1);
        defer ctrl.rings[elephant_ring].deinit();

        const logger = try ctrl.getLogger(1);
        defer file.dropTestLogger(&ctrl, logger);

        var el = snapshot.Elephant{ .ctrl = &ctrl, .log = &logger.logger, .ring_idx = elephant_ring };

        var sets = [_]state.IndexState{undefined};
        try ctrl.initIndexState(&sets[0]);
        defer ctrl.deinitIndexState(&sets[0]);

        const pair = try openPairWriter(&ctrl, 0, 0, old_tag);
        pair.attachStream(&ctrl.rings[1].sqstream, &ctrl.rings[1].slots);

        // A prior committed line names the old pair.
        const index_dir = try ctrl.indexDirPath(0);
        defer allocator.free(index_dir);
        const old_snapshot = try wal.snapshotPath(allocator, index_dir, 0, 0, old_tag);
        defer allocator.free(old_snapshot);
        old_wal_path = try wal.walPath(allocator, index_dir, 0, 0, old_tag);
        try writeJ2Snapshot(&ctrl, 0, 0, old_tag, &.{});
        try ctrl.rewriteRegistry(0, .{
            .host_idx = 0,
            .snapshot_path = old_snapshot,
            .wal_path = old_wal_path.?,
            .state = old_tag,
        });
        const registry_path = try ctrl.registryPath(0);
        defer allocator.free(registry_path);
        fixed_registry = try readFileBytes(allocator, registry_path);

        var frame = file.testFrame(&ctrl, 1, logger, &sets);

        var i: usize = 0;
        while (i < 2) : (i += 1) {
            try pair.write(states[i], pair.head, op);
            sets[0].state = states[i];
            _ = try ctrl.applyIndexOp(&sets[0], .{ .create = .{ .compensator = "marker", .payload = op } });
            file.drainWriterQuiet(&frame, pair);
        }

        frame.snap.onTick(frame.host());
        const job = frame.snap.procedure orelse return error.SnapshotNotStarted;
        var job_live = true;
        defer if (job_live) file.dropTestJob(&ctrl, job);

        try pair.write(states[2], pair.head, op);
        sets[0].state = states[2];
        _ = try ctrl.applyIndexOp(&sets[0], .{ .create = .{ .compensator = "marker", .payload = op } });
        file.drainWriterQuiet(&frame, pair);

        const create_cqe = file.cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        ctrl.cross_slots.release(@intCast(create_cqe.res));
        el.createSnapshot(job);

        const fd_cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        file.stepCQE(&frame, fd_cqe);

        try frame.snap.window.?.write(states[3], op);
        file.pumpWindow(&frame);

        // The rewrite's pending write succeeds; the rename is where it fails.
        ctrl.test_fail_registry_rename = true;
        const dump_cqe = file.cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        ctrl.cross_slots.release(@intCast(dump_cqe.res));
        el.dumpSnapshot(job);
        ctrl.test_fail_registry_rename = false;

        const abandon_cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        file.stepCQE(&frame, abandon_cqe);
        file.pumpWindow(&frame);

        // Unwind B: the window reverts, the new writer closes and cleanup is
        // dispatched. The committed line never changed.
        try testing.expect(frame.snap.window == null);
        try testing.expectEqual(resources.SnapshotPhase.cleanup_sent, job.phase);
        try testing.expect(file.pairControlLine(&ctrl).snapshot_in_progress == 0);

        const cleanup_cqe = file.cqeBefore(&ctrl.rings[elephant_ring].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        ctrl.cross_slots.release(@intCast(cleanup_cqe.res));
        el.cleanupSnapshot(job);
        job_live = false;

        const done_cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotReplyTimeout;
        file.stepCQE(&frame, done_cqe);
        try testing.expect(frame.snap.procedure == null);

        // The pending staging file is junk; the fixed registry still carries
        // the old line, byte for byte.
        const pending = try ctrl.registryPendingPath(0);
        defer allocator.free(pending);
        try testing.expect(fileExists(pending));
        const after_registry_path = try ctrl.registryPath(0);
        defer allocator.free(after_registry_path);
        const after = try readFileBytes(allocator, after_registry_path);
        defer allocator.free(after);
        try testing.expectEqualSlices(u8, fixed_registry.?, after);
        try testing.expect(fileExists(old_wal_path.?));
    }

    // Recovery is correct on the previous pair: every durable event was
    // written to it too (new first, then old), so nothing is lost.
    {
        var ctrl: resources.Controller = undefined;
        try ctrl.init(allocator, &cfg);
        defer ctrl.deinit();

        try ctrl.initRing(1, 1);
        defer ctrl.rings[1].deinit();
        const logger = try ctrl.getLogger(1);
        defer file.dropTestLogger(&ctrl, logger);

        var st: state.IndexState = undefined;
        try ctrl.initIndexState(&st);
        defer ctrl.deinitIndexState(&st);

        try snapshot.recoverPair(&ctrl, &ctrl.rings[1], &logger.logger, 0, 0, &st);

        try testing.expectEqual(@as(u128, states[3]), st.state);
        try testing.expectEqual(states.len, st.sessions.count());
        var reference: state.IndexState = undefined;
        try ctrl.initIndexState(&reference);
        defer ctrl.deinitIndexState(&reference);
        for (states) |s| {
            reference.state = s;
            _ = try ctrl.applyIndexOp(&reference, .{ .create = .{ .compensator = "marker", .payload = op } });
        }
        try file.expectSameSessions(&reference, &st);
    }
}

test "the dialer greets and installs the link on an ok verdict" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    const listener = try listenLoopback();
    defer _ = std.os.linux.close(listener.fd);

    var f: file.LinkFixture = undefined;
    try f.initOnPort(dir, listener.port);
    defer f.deinit();

    file.dialPeers(&f.frame);

    const accepted_raw = std.os.linux.accept(listener.fd, null, null);
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(accepted_raw));
    const peer: posix.fd_t = @intCast(accepted_raw);
    defer _ = std.os.linux.close(peer);

    const entry = f.ctrl.link_tables[0].get(1).?;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.pumpDial(&f.frame, .{ .entry = entry, .step = .greeted }, deadline);
    try testing.expect(entry.greet_task != null);

    var greet_bytes: [cluster_transport.GREET_LEN]u8 = undefined;
    try file.readExact(peer, &greet_bytes);
    const greet = cluster_transport.decodeGreet(&greet_bytes);
    try testing.expectEqual(cluster_transport.VERSION, greet.version);
    try testing.expectEqual(@as(u8, 0), greet.host_idx);
    try testing.expectEqual(@as(u16, 0), greet.index_idx);
    try testing.expectEqual(f.ctrl.cfg.ring_ops_exponent, greet.ring_ops_exponent);

    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = 1,
        .index_idx = 0,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .verdict = .ok,
        .compensators_digest = f.ctrl.compensators_digest,
    }, &reply_bytes);
    try file.writeExact(peer, &reply_bytes);

    file.pumpDial(&f.frame, .{ .entry = entry, .step = .up }, deadline);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expectEqual(cluster_transport.RETRY_MIN, entry.retry_backoff);
    // The handshake proved the peer alive: the dialer's side arms the
    // keepalive on `up` (§4.8).
    try testing.expect(entry.keepalive_task != null);
    file.cancelKeepalive(&f.frame, entry);
}

test "a non-ok verdict closes the dial and arms the retry" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    const listener = try listenLoopback();
    defer _ = std.os.linux.close(listener.fd);

    var f: file.LinkFixture = undefined;
    try f.initOnPort(dir, listener.port);
    defer f.deinit();

    file.dialPeers(&f.frame);

    const accepted_raw = std.os.linux.accept(listener.fd, null, null);
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(accepted_raw));
    const peer: posix.fd_t = @intCast(accepted_raw);
    defer _ = std.os.linux.close(peer);

    const entry = f.ctrl.link_tables[0].get(1).?;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.pumpDial(&f.frame, .{ .entry = entry, .step = .greeted }, deadline);
    try testing.expect(entry.greet_task != null);

    var greet_bytes: [cluster_transport.GREET_LEN]u8 = undefined;
    try file.readExact(peer, &greet_bytes);

    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = 1,
        .index_idx = 0,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .verdict = .host_index_squatting,
        .compensators_digest = f.ctrl.compensators_digest,
    }, &reply_bytes);
    try file.writeExact(peer, &reply_bytes);

    file.pumpDial(&f.frame, .{ .entry = entry, .step = .retry }, deadline);
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(entry.retry_task != null);
    try testing.expectEqual(cluster_transport.RETRY_MIN * 2, entry.retry_backoff);
}

test "the dial backoff doubles to the cap" {
    try std.testing.expectEqual(cluster_transport.RETRY_MIN * 2, file.nextBackoff(cluster_transport.RETRY_MIN));
    try std.testing.expectEqual(cluster_transport.RETRY_MAX, file.nextBackoff(cluster_transport.RETRY_MAX));
    try std.testing.expectEqual(cluster_transport.RETRY_MAX, file.nextBackoff(cluster_transport.RETRY_MAX / 2));
}

test "the send path encodes a frame and advances the sequence" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const entry = try f.entry();
    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);
    entry.fd = res_handle.adopt(fds[0]);
    entry.state = .up;

    try file.sendFrame(&f.frame, entry, cluster_transport.OP_PULSE_ACK, &.{}, null);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expect(entry.sendBusy(0));

    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const got = try std.posix.read(fds[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.FRAME_MIN), got);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, buf[0..2], .little));
    try testing.expectEqual(@as(u16, cluster_transport.FRAME_MIN), std.mem.readInt(u16, buf[2..4], .little));
    try testing.expectEqual(cluster_transport.OP_PULSE_ACK, buf[21]);

    const cqe = file.cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SendCqeTimeout;
    file.onFrameSend(&f.frame, entry, entry.epoch, cqe);
    try testing.expect(!entry.sendBusy(0));
    try testing.expectEqual(@as(?u64, null), entry.send_task[0]);
}

test "the send path reports backpressure when every buffer is busy" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const entry = try f.entry();
    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);
    entry.fd = res_handle.adopt(fds[0]);
    entry.state = .up;

    var seq: u16 = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, true);
    try testing.expectError(
        error.Backpressure,
        file.sendFrame(&f.frame, entry, cluster_transport.OP_PULSE_ACK, &.{}, null),
    );
}

test "the drain delivers a committed frame and advances the cursor" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const entry = try f.entry();
    entry.state = .up;

    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_PULSE_ACK,
        .op_payload = &.{},
    });
    try entry.reorder.push(0, wire[0..len]);

    file.drainFrames(&f.frame, entry);
    try testing.expect(entry.acked);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
}

test "an unknown op code is a link death and a consensus op is retried" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const entry = try f.entry();
    entry.state = .up;

    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    var len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_PULSE,
        .op_payload = &.{},
    });
    // `0x80..0xFF` has no class, so no encoder emits it; a hostile peer can.
    wire[21] = 0x80;
    try testing.expectEqual(file.DispatchResult.death, file.dispatchFrame(&f.frame, entry, wire[0..len]));

    // A consensus op is retried until the class switch lands (§8.1).
    len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_CREATE,
        .op_payload = &.{},
        .state_id = 1,
        .prev_state_id = 0,
    });
    try testing.expectEqual(file.DispatchResult.retry, file.dispatchFrame(&f.frame, entry, wire[0..len]));
}

test "a valid peer link is greeted ok and goes up on the send completion" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);

    file.onPeerLink(&f.frame, .{
        .fd = fds[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });

    const entry = f.ctrl.link_tables[0].get(1) orelse return error.MissingLinkEntry;
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    const reply = try cluster_transport.decodeReply(&entry.reply);
    try testing.expectEqual(cluster_transport.Verdict.ok, reply.verdict);
    try testing.expectEqual(f.ctrl.cfg.ring_ops_exponent, reply.ring_ops_exponent);

    var buf: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(fds[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);

    const cqe = file.cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.GreetingCqeTimeout;
    file.onGreetingSend(&f.frame, entry, entry.epoch, cqe);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expect(entry.recv_task != null);
    // The acceptor arms its own keepalive on the same transition.
    try testing.expect(entry.keepalive_task != null);
    file.cancelKeepalive(&f.frame, entry);
}

test "a peer link with a bad source is rejected with peer_address_mismatch" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);

    file.onPeerLink(&f.frame, .{
        .fd = fds[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = false,
    });

    const entry = f.ctrl.link_tables[0].get(1) orelse return error.MissingLinkEntry;
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    const reply = try cluster_transport.decodeReply(&entry.reply);
    try testing.expectEqual(cluster_transport.Verdict.peer_address_mismatch, reply.verdict);

    var buf: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(fds[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);

    const cqe = file.cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.GreetingCqeTimeout;
    file.onGreetingSend(&f.frame, entry, entry.epoch, cqe);
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
}

test "a peer link with a foreign ring exponent is rejected" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);

    file.onPeerLink(&f.frame, .{
        .fd = fds[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent + 1,
        .source_ok = true,
    });

    const entry = f.ctrl.link_tables[0].get(1) orelse return error.MissingLinkEntry;
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    const reply = try cluster_transport.decodeReply(&entry.reply);
    try testing.expectEqual(cluster_transport.Verdict.ring_ops_mismatch, reply.verdict);

    var buf: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(fds[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);

    const cqe = file.cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.GreetingCqeTimeout;
    file.onGreetingSend(&f.frame, entry, entry.epoch, cqe);
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
}

test "the peer link check reads the accept gate" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    // A WAL that left `.serving` and a soft drain both drop the gate, so a
    // candidate arriving then is refused on the spot: no entry is created and
    // the peer reads end of stream.
    f.ctrl.setAccepting(f.frame.index_idx, false);
    try testing.expectEqual(snapshot.Serve.serving, f.frame.snap.serve);

    const refused = try socketPair();
    defer _ = std.os.linux.close(refused[1]);
    file.onPeerLink(&f.frame, .{
        .fd = refused[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });

    try testing.expect(f.ctrl.link_tables[0].get(1) == null);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try std.posix.read(refused[1], &byte));

    // The same candidate goes up once the gate opens: the check reads the
    // gate itself, not the WAL state it is derived from.
    f.ctrl.setAccepting(f.frame.index_idx, true);
    const accepted = try socketPair();
    defer _ = std.os.linux.close(accepted[1]);
    file.onPeerLink(&f.frame, .{
        .fd = accepted[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });

    const entry = f.ctrl.link_tables[0].get(1) orelse return error.MissingLinkEntry;
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);

    var buf: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(accepted[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);
    try testing.expectEqual(cluster_transport.Verdict.ok, (try cluster_transport.decodeReply(&buf)).verdict);

    const cqe = file.cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.GreetingCqeTimeout;
    file.onGreetingSend(&f.frame, entry, entry.epoch, cqe);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    file.cancelKeepalive(&f.frame, entry);
}

test "a duplicate candidate parks without a receive arm and probes the link" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    const cand = try socketPair();
    defer _ = std.os.linux.close(cand[1]);

    file.onPeerLink(&f.frame, .{
        .fd = cand[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });

    // The established link is untouched and still `up`; the candidate is
    // parked with its socket and without a receive arm of its own.
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expectEqual(cluster_transport.LinkState.parked, entry.candidate_state);
    try testing.expectEqual(cand[0], res_handle.borrow(&entry.candidate_fd));
    try testing.expectEqual(@as(?u64, null), entry.recv_task);
    try testing.expect(entry.predicate_task != null);

    // The probe is a pulse on the established link, consuming a `seq_id`.
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const got = try std.posix.read(live.fds[1], &wire);
    try testing.expectEqual(@as(usize, cluster_transport.FRAME_MIN), got);
    try testing.expectEqual(cluster_transport.OP_PULSE, wire[21]);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, wire[0..2], .little));
}

test "an acknowledged probe rejects the candidate and keeps the link" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    const cand = try socketPair();
    defer _ = std.os.linux.close(cand[1]);

    file.onPeerLink(&f.frame, .{
        .fd = cand[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });
    try testing.expectEqual(cluster_transport.LinkState.parked, entry.candidate_state);

    // The peer answers the pulse: the acknowledgement is any inbound frame,
    // here delivered through the link's own reorder stream.
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_PULSE_ACK,
        .op_payload = &.{},
    });
    try entry.reorder.push(0, wire[0..len]);
    entry.pushed_absolute = 1;

    file.drainLinks(&f.frame);

    // The link survives, its clock is cancelled, and the candidate is answered.
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.candidate_state);
    try testing.expectEqual(@as(?u64, null), entry.predicate_task);
    // The acknowledgement is shared with the keepalive clock (§4.8): rejecting
    // the candidate must not spend it.
    try testing.expect(entry.acked);

    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(cand[1], &reply_bytes);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);
    const reply = try cluster_transport.decodeReply(&reply_bytes);
    try testing.expectEqual(cluster_transport.Verdict.host_index_squatting, reply.verdict);

    // The candidate is closed only after its verdict left whole.
    const reply_task = entry.candidate_reply_task orelse return error.MissingCandidateReply;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (entry.candidate_reply_task != null) {
        const cqe = file.cqeBefore(&f.ctrl.rings[1].ring, deadline) orelse return error.CqeTimeout;
        if (cqe.taskIdx() == reply_task) {
            file.onPulse(&f.frame, entry, cqe);
        } else {
            file.stepCQE(&f.frame, cqe);
        }
    }
    try testing.expect(!entry.candidate_fd.isHeld());
    try testing.expectEqual(cluster_transport.LinkState.none, entry.candidate_state);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expect(entry.fd.isHeld());
}

test "a timed-out probe installs the candidate at absolute zero" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;
    const old_fd = live.fds[0];
    const old_epoch = entry.epoch;

    // Frames from the old connection moved both counters off zero.
    entry.seq_abs = 7;
    entry.delivered = 3;
    entry.pushed_absolute = 5;
    const old_wire = try cluster_transport.encodeFrame(entry.sendBuffer(0), .{
        .seq_id = 6,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_PULSE_ACK,
        .op_payload = &.{},
    });
    try entry.reorder.push(2, entry.sendBuffer(0)[0..old_wire]);
    entry.pushed_absolute = 3;

    const cand = try socketPair();
    defer _ = std.os.linux.close(cand[1]);

    file.onPeerLink(&f.frame, .{
        .fd = cand[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });
    const predicate_task = entry.predicate_task orelse return error.MissingPredicateTimer;

    // The deadline fires before any acknowledgement arrives.
    file.onPredicateTimeout(&f.frame, entry, old_epoch, .{
        .user_data = predicate_task,
        .res = 0,
        .flags = 0,
    });

    // The candidate owns the link now and the old connection is retired.
    try testing.expectEqual(cand[0], res_handle.borrow(&entry.fd));
    try testing.expect(res_handle.borrow(&entry.fd) != old_fd);
    try testing.expect(!entry.candidate_fd.isHeld());
    try testing.expectEqual(cluster_transport.LinkState.none, entry.candidate_state);
    try testing.expectEqual(old_epoch +% 1, entry.epoch);
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(@as(u64, 0), entry.delivered);
    try testing.expectEqual(@as(u64, 0), entry.pushed_absolute);
    try testing.expectEqual(@as(u64, 0), entry.reorder.wave);

    const reply = try cluster_transport.decodeReply(&entry.reply);
    try testing.expectEqual(cluster_transport.Verdict.ok, reply.verdict);

    // The greeting goes `up` on its own completion, with a fresh receive.
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (entry.state != .up) {
        const cqe = file.cqeBefore(&f.ctrl.rings[1].ring, deadline) orelse return error.CqeTimeout;
        file.stepCQE(&f.frame, cqe);
    }
    try testing.expect(entry.recv_task != null);
}

test "a keepalive tick sends a pulse and clears the acknowledgement" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    file.armKeepalive(&f.frame, entry);
    const task = entry.keepalive_task orelse return error.MissingKeepalive;
    // The handshake is the first acknowledgement the clock spends.
    try testing.expect(entry.acked);
    try testing.expectEqual(
        @as(i64, @intCast(@divTrunc(f.cfg.cluster.?.keepalive_interval.value(), std.time.ns_per_s))),
        @as(i64, entry.keepalive_spec.sec),
    );

    // A normal tick: the multishot is still armed, so `hasMore` stays set.
    file.onKeepaliveTick(&f.frame, entry, entry.epoch, .{
        .user_data = task,
        .res = -@as(i32, @intCast(@backingInt(std.os.linux.E.TIME))),
        .flags = 2,
    });

    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expect(!entry.acked);
    try testing.expect(!entry.keepalive_pending);
    try testing.expectEqual(task, entry.keepalive_task.?);

    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const got = try std.posix.read(live.fds[1], &wire);
    try testing.expectEqual(@as(usize, cluster_transport.FRAME_MIN), got);
    try testing.expectEqual(cluster_transport.OP_PULSE, wire[21]);

    // The peer's acknowledgement re-arms the flag for the next tick.
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 1, .state = 0 },
        .op_code = cluster_transport.OP_PULSE_ACK,
        .op_payload = &.{},
    });
    try entry.reorder.push(0, wire[0..len]);
    entry.pushed_absolute = 1;
    file.drainLinks(&f.frame);
    try testing.expect(entry.acked);

    file.cancelKeepalive(&f.frame, entry);
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
}

test "a keepalive tick without an acknowledgement kills the link" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    file.armKeepalive(&f.frame, entry);
    const task = entry.keepalive_task orelse return error.MissingKeepalive;
    entry.acked = false;

    file.onKeepaliveTick(&f.frame, entry, entry.epoch, .{
        .user_data = task,
        .res = -@as(i32, @intCast(@backingInt(std.os.linux.E.TIME))),
        .flags = 2,
    });

    // §3.6's teardown ran: the descriptor is retired, the stream returns to
    // absolute zero and the ticker is canceled.
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
    try testing.expect(!entry.keepalive_pending);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
}

test "the canceled keepalive's final completion releases its slot" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    file.armKeepalive(&f.frame, entry);
    const task = entry.keepalive_task orelse return error.MissingKeepalive;
    file.cancelKeepalive(&f.frame, entry);
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
    try testing.expect(f.frame.ring.slots.get(task) != null);

    // The kernel's final completion of a canceled unlimited ticker.
    file.onKeepaliveTick(&f.frame, entry, entry.epoch, .{
        .user_data = task,
        .res = -@as(i32, @intCast(@backingInt(std.os.linux.E.CANCELED))),
        .flags = 0,
    });
    try testing.expect(f.frame.ring.slots.get(task) == null);
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
}

test "a backpressured keepalive pulse is retried on the next pass" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;

    file.armKeepalive(&f.frame, entry);
    var seq: u16 = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, true);

    file.sendKeepalivePulse(&f.frame, entry);
    // Nothing left the ring, so the acknowledgement is not spent yet.
    try testing.expect(entry.keepalive_pending);
    try testing.expect(entry.acked);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);

    seq = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, false);
    file.drainLinks(&f.frame);
    try testing.expect(!entry.keepalive_pending);
    try testing.expect(!entry.acked);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);

    file.cancelKeepalive(&f.frame, entry);
}

test "the drain closes every link and reaps the close completions" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const live = try establishedLink(&f);
    defer _ = std.os.linux.close(live.fds[1]);
    const entry = live.entry;
    file.armKeepalive(&f.frame, entry);

    // A duplicate candidate parked by the switch predicate is a descriptor the
    // entry still owns, so the drain must retire it too.
    const cand = try socketPair();
    defer _ = std.os.linux.close(cand[1]);
    file.onPeerLink(&f.frame, .{
        .fd = cand[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });
    try testing.expectEqual(cluster_transport.LinkState.parked, entry.candidate_state);

    // One packet the link had queued, so the drain meets a live send too.
    try file.sendFrame(&f.frame, entry, cluster_transport.OP_PULSE, &.{}, null);

    file.teardownLinks(&f.frame);

    // §3.7: both descriptors are retired, the link is dead and the stream
    // state returns to absolute zero; the ticker is gone.
    try testing.expect(f.frame.links_closed);
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    try testing.expect(!entry.candidate_fd.isHeld());
    try testing.expectEqual(cluster_transport.LinkState.none, entry.candidate_state);
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(@as(u64, 0), entry.reorder.wave);

    // The closes are SQEs of their own: step them until the kernel reports both
    // descriptors gone, which proves the completions were reaped, not leaked.
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (zigring.monotonicNs() < deadline) {
        if (f.frame.ring.ring.popCQE()) |cqe| {
            file.stepCQE(&f.frame, cqe);
            continue;
        }
        if (file.fdClosed(live.fds[0]) and file.fdClosed(cand[0])) break;
        std.atomic.spinLoopHint();
    }
    try testing.expect(file.fdClosed(live.fds[0]));
    try testing.expect(file.fdClosed(cand[0]));
}

test "a hand-over that raced the drain is closed, never greeted" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const cand = try socketPair();
    defer _ = std.os.linux.close(cand[1]);

    file.closeLinks(&f.frame);
    file.onPeerLink(&f.frame, .{
        .fd = cand[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });

    // The final drain's hand-over is a plain close: no entry, no greeting.
    try testing.expect(file.fdClosed(cand[0]));
    try testing.expect(f.ctrl.link_tables[0].get(1) == null);
}

test "a client create is recorded through the driver and applied on every replica" {
    const testing = std.testing;

    var author: file.ReplicaFixture = undefined;
    try author.init(0);
    defer author.deinit();
    var replica: file.ReplicaFixture = undefined;
    try replica.init(1);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const to_replica = try author.attach(1, outward);

    const inward = try socketPair();
    defer _ = std.os.linux.close(inward[1]);
    const to_author = try replica.attach(0, inward);

    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // The client's create enters the recording path: the author admits it,
    // plans the record, commits it and hands it to the link. Nothing is applied
    // yet, because the mirror has not voted.
    file.recordClientOp(&author.frame, author.frame.pool.?, 0, .{
        .op = .create,
        .args = .{ .create = .{ .correlation_id = 11, .compensator = "marker", .payload = "hello" } },
    });
    try testing.expectEqual(@as(u64, 3), author.logic.logs[0].status.tail);
    try testing.expectEqual(state.OpStatus.none, author.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u16, 1), author.logic.logs[0].statusAt(1).hopes);
    try testing.expectEqual(state.OpStatus.committed, author.logic.logs[0].statusAt(2).status);
    try testing.expectEqual(@as(usize, 0), author.frame.data_sets[0].sessions.count());

    // The record and the `Nop` successor the depth-one queue needs.
    var record: [cluster_transport.FRAME_CAP]u8 = undefined;
    var successor: [cluster_transport.FRAME_CAP]u8 = undefined;
    try testing.expect(file.pumpSends(&author.frame, to_replica, deadline));
    const record_len = try file.readFrame(outward[1], &record);
    const successor_len = try file.readFrame(outward[1], &successor);
    try testing.expectEqual(cluster_transport.OP_CREATE, record[21]);
    try testing.expectEqual(cluster_transport.OP_NOP, successor[21]);
    try testing.expectEqual(@backingInt(state.LogOpTag.create), record[22]);

    // The replica places both on its copy of the author's log: the record waits
    // for the author's envelope, the successor is decided by its type.
    try to_author.reorder.push(0, record[0..record_len]);
    file.drainFrames(&replica.frame, to_author);
    try testing.expectEqual(@as(u64, 2), replica.logic.logs[0].status.tail);
    try testing.expectEqual(state.OpStatus.none, replica.logic.logs[0].statusAt(1).status);

    try to_author.reorder.push(1, successor[0..successor_len]);
    file.drainFrames(&replica.frame, to_author);
    try testing.expectEqual(@as(u64, 3), replica.logic.logs[0].status.tail);
    try testing.expectEqual(state.OpStatus.committed, replica.logic.logs[0].statusAt(2).status);
    // A replica authors nothing on a foreign log.
    try testing.expectEqual(@as(usize, 0), replica.frame.data_sets[0].sessions.count());

    // The vote reaches the author: the position is at quorum, the record
    // applies and the carrier that tells the replica is written.
    var vote: [cluster_transport.FRAME_CAP]u8 = undefined;
    try testing.expect(file.pumpSends(&replica.frame, to_author, deadline));
    const vote_len = try file.readFrame(inward[1], &vote);
    try testing.expectEqual(cluster_transport.OP_DECISION, vote[21]);

    try to_replica.reorder.push(0, vote[0..vote_len]);
    file.drainFrames(&author.frame, to_replica);
    try testing.expectEqual(@as(usize, 1), author.frame.data_sets[0].sessions.count());
    try testing.expectEqual(@as(u128, 1), author.frame.data_sets[0].state);

    // The carrier carries the author's decision bits to the replica, which
    // applies the very same record.
    var carrier: [cluster_transport.FRAME_CAP]u8 = undefined;
    try testing.expect(file.pumpSends(&author.frame, to_replica, deadline));
    const carrier_len = try file.readFrame(outward[1], &carrier);
    try testing.expectEqual(cluster_transport.OP_NOP, carrier[21]);

    try to_author.reorder.push(2, carrier[0..carrier_len]);
    file.drainFrames(&replica.frame, to_author);
    try testing.expectEqual(@as(usize, 1), replica.frame.data_sets[0].sessions.count());
    try testing.expectEqual(author.frame.data_sets[0].state, replica.frame.data_sets[0].state);
}

test "a duplicate consensus record is placed once and voted once" {
    const testing = std.testing;

    var author: file.ReplicaFixture = undefined;
    try author.init(0);
    defer author.deinit();
    var replica: file.ReplicaFixture = undefined;
    try replica.init(1);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const to_replica = try author.attach(1, outward);

    const inward = try socketPair();
    defer _ = std.os.linux.close(inward[1]);
    const to_author = try replica.attach(0, inward);

    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.recordClientOp(&author.frame, author.frame.pool.?, 0, .{
        .op = .create,
        .args = .{ .create = .{ .correlation_id = 3, .compensator = "marker", .payload = "x" } },
    });

    var record: [cluster_transport.FRAME_CAP]u8 = undefined;
    var successor: [cluster_transport.FRAME_CAP]u8 = undefined;
    try testing.expect(file.pumpSends(&author.frame, to_replica, deadline));
    const record_len = try file.readFrame(outward[1], &record);
    _ = try file.readFrame(outward[1], &successor);

    try to_author.reorder.push(0, record[0..record_len]);
    file.drainFrames(&replica.frame, to_author);
    try testing.expectEqual(@as(u64, 2), replica.logic.logs[0].status.tail);

    // A resent frame names a position the replica already carries: it is
    // consumed without a second placement or a second vote.
    const votes_before = to_author.seq_abs;
    try to_author.reorder.push(1, record[0..record_len]);
    file.drainFrames(&replica.frame, to_author);
    try testing.expectEqual(@as(u64, 2), replica.logic.logs[0].status.tail);
    try testing.expectEqual(votes_before, to_author.seq_abs);
}

test "a create is answered only once its record applied" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    const pool = fx.frame.pool.?;

    try fx.install(1, null);
    const tail_before = fx.logic.logs[0].status.tail;

    try sendOp(&fx, .create, .{ .create = .{
        .correlation_id = 9,
        .compensator = "marker",
        .payload = "abc",
    } });

    // Nothing is applied yet, so nothing can be answered: the answer queue is
    // fed by the apply, not by the receive.
    file.answerReady(&fx.frame);
    try std.testing.expectEqual(@as(usize, 0), pool.answer_len);
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);

    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_create, answer.op);
    try std.testing.expectEqual(@as(?client_protocol.Code, null), answer.code);
    try std.testing.expectEqual(@as(u64, 9), answer.correlation_id);
    try std.testing.expect(answer.session_id != 0);
    // The answer carries the id the record minted, and the session exists.
    try std.testing.expect(fx.set.sessions.get(answer.session_id) != null);
    try std.testing.expect(fx.logic.logs[0].status.tail > tail_before);
    // The answer is where the session's liveness clock starts and its flush
    // window closes.
    try std.testing.expect(fx.set.sessions.get(answer.session_id).?.wheel_idx != state.Session.no_wheel_handle);
    try std.testing.expectEqual(state.Session.State.ExpectOp, fx.set.sessions.get(answer.session_id).?.state);
    try std.testing.expectEqual(@as(usize, 0), pool.pending_ops_len);
}

test "a zero repeat timeout is a bad argument and writes no record" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "");
    const tail_before = fx.logic.logs[0].status.tail;

    try sendOp(&fx, .repeat, .{ .repeat = .{ .session_id = session_id, .timeout_secs = 0 } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_repeat, answer.op);
    try std.testing.expectEqual(client_protocol.Code.bad_argument, answer.code.?);
    // Nothing was written and the session stayed active.
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
}

test "an op on a session that is not active is recorded and rejected" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    fx.set.state = 40;
    const outcome = try fx.ctrl.applyIndexOp(&fx.set, .{
        .append = .{ .session_id = 40, .payload = "lost" },
    });
    try std.testing.expectEqual(client_protocol.Code.unknown_session, outcome.rejected);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());

    // The record path reads the same answer from the same bits: the record is
    // written and the apply refuses it.
    const seq = try fx.logic.onMutation(0, .{ .append = .{ .session_id = 40, .payload = "lost" } });
    fx.logic.commitMutation(seq.slice(), 0);
    try std.testing.expectEqual(@as(u64, 2), fx.logic.logs[0].status.tail);
    try std.testing.expectEqual(@as(u128, 41), fx.set.state);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
}

test "a create with an unknown name is recorded and refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(0, null);
    try sendOp(&fx, .create, .{ .create = .{
        .correlation_id = 3,
        .compensator = "ghost",
        .payload = "x",
    } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_create, answer.op);
    try std.testing.expectEqual(client_protocol.Code.unknown_compensator, answer.code.?);
    try std.testing.expectEqual(@as(u64, 3), answer.correlation_id);
    try std.testing.expectEqual(@as(u128, 0), answer.session_id);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    // The name was not checked while planning: the record is on the log.
    try std.testing.expectEqual(@as(u64, 2), fx.logic.logs[0].status.tail);
}

test "a session id of another index is foreign" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "here");
    const tail_before = fx.logic.logs[0].status.tail;

    // The same slice, stamped with another index's number.
    const foreign = (@as(u128, 2) << 104) | session_id;
    try std.testing.expectEqual(@as(u16, 2), state.indexIdOf(foreign));

    // The apply refuses the same id with the same code.
    const applied = try fx.ctrl.applyIndexOp(&fx.set, .{
        .append = .{ .session_id = foreign, .payload = "no" },
    });
    try std.testing.expectEqual(client_protocol.Code.foreign_index, applied.rejected);

    try sendOp(&fx, .append, .{ .append = .{ .session_id = foreign, .payload = "no" } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_append, answer.op);
    try std.testing.expectEqual(client_protocol.Code.foreign_index, answer.code.?);
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);
    // The foreign id named no local session and changed nothing.
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expect(fx.set.sessions.get(foreign) == null);
}

test "an append past the session limit leaves the session unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    fx.cfg.session_max_bytes = config.bytes(8);
    const session_id = try createSession(&fx, deadline, "abcd");
    const session = fx.set.sessions.get(session_id).?;
    const stored = session.data.data.len;
    const tail_before = fx.logic.logs[0].status.tail;

    try sendOp(&fx, .append, .{ .append = .{ .session_id = session_id, .payload = "0123456789" } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_append, answer.op);
    try std.testing.expectEqual(client_protocol.Code.session_too_large, answer.code.?);
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);
    try std.testing.expectEqual(stored, session.data.data.len);
}

test "a second op on the same session is backpressured and writes nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "a");
    const session = fx.set.sessions.get(session_id).?;

    // The first operation is still in flight: the record is not applied yet.
    session.state = .ExpectConsensus;
    const tail_before = fx.logic.logs[0].status.tail;

    try sendOp(&fx, .append, .{ .append = .{ .session_id = session_id, .payload = "b" } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_append, answer.op);
    try std.testing.expectEqual(client_protocol.Code.backpressured, answer.code.?);
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);
    try std.testing.expectEqual(state.Session.State.ExpectConsensus, session.state);
}

test "a pulse resets the session timer and keeps its state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "a");
    const session = fx.set.sessions.get(session_id).?;

    session.last_active_ns = 1;
    session.state = .ExpectConsensus;

    try sendOp(&fx, .pulse, .{ .pulse = .{ .session_id = session_id } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);

    try std.testing.expectEqual(client_protocol.Op.commit_pulse, answer.op);
    try std.testing.expectEqual(@as(?client_protocol.Code, null), answer.code);
    try std.testing.expect(session.last_active_ns > 1);
    try std.testing.expect(session.wheel_idx != state.Session.no_wheel_handle);
    // Liveness only: the in-flight operation stays in flight.
    try std.testing.expectEqual(state.Session.State.ExpectConsensus, session.state);
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
}

test "a dropped session is parked only by the pulse expiry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "abandoned");
    const session = fx.set.sessions.get(session_id).?;
    // The client went away long before this tick.
    session.last_active_ns = 1;

    // The wheel matures the stripe one full turn after the session joined it.
    var i: usize = 0;
    while (i < 8) : (i += 1) file.tickSessionWheel(&fx.frame, zigring.monotonicNs());

    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    // A second pass finds nothing more to park.
    i = 0;
    while (i < 8) : (i += 1) file.tickSessionWheel(&fx.frame, zigring.monotonicNs());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
}

test "a closed connection parks nothing and scans nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "kept");
    const session = fx.set.sessions.get(session_id).?;
    const handle_before = session.wheel_idx;
    const tail_before = fx.logic.logs[0].status.tail;

    try sendOp(&fx, .close_conn, .close_conn);
    driveIndex(&fx, deadline);

    // The session survives the connection: it is parked by its pulse, not by
    // the close, and no scan touched the queue.
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
    try std.testing.expectEqual(handle_before, session.wheel_idx);
    try std.testing.expectEqual(@as(u64, tail_before), fx.logic.logs[0].status.tail);
}

test "a repeat parks the session at the deadline its record carries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "repeat me");

    const before = resources.nowRealtimeNs();
    try sendOp(&fx, .repeat, .{ .repeat = .{ .session_id = session_id, .timeout_secs = 60 } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);
    const after = resources.nowRealtimeNs();

    try std.testing.expectEqual(client_protocol.Op.commit_repeat, answer.op);
    try std.testing.expectEqual(@as(?client_protocol.Code, null), answer.code);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    // The due time is the author's now plus the client's interval: it is in
    // the record, so every replica parks into the same order.
    const due = (try fx.set.replay_queue.peekRetryTime()).?;
    try std.testing.expect(due >= before + 60 * std.time.ns_per_s);
    try std.testing.expect(due <= after + 60 * std.time.ns_per_s);
}

test "the head frame carries the original id and the repeats" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "one");
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    const head = try readDelivery(&fx, 0, deadline);

    // The compensator is told which session it is really compensating and how
    // many generations it has behind it, not the id the compensation minted.
    try std.testing.expectEqual(@as(u128, 1000), head.session_id);
    const meta = head.head orelse return error.ExpectedHead;
    try std.testing.expectEqual(session_id, meta.original_id);
    try std.testing.expectEqual(@as(u64, 0), meta.repeats);
    try std.testing.expect(head.final);
}

test "the payload is the stored bytes, chunk prefixes included" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "ab");
    try sendOp(&fx, .append, .{ .append = .{ .session_id = session_id, .payload = "cde" } });
    driveIndex(&fx, deadline);
    const appended = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_append, appended.op);

    try compensateQueued(&fx, session_id, 1000);
    driveIndex(&fx, deadline);
    const head = try readDelivery(&fx, 0, deadline);

    // The chunks travel as they are stored: each prefixed by its own length, so
    // the compensator can check its data.
    const stored = [_]u8{ 2, 'a', 'b', 3, 'c', 'd', 'e' };
    try std.testing.expectEqualSlices(u8, &stored, head.payloadBytes());
}

test "an ack of zero confirms the head" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.initWith(try file.testConfigLongAck(dir));
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    const chunk = try std.testing.allocator.alloc(u8, 3000);
    defer std.testing.allocator.free(chunk);
    @memset(chunk, 'a');

    try fx.install(1, null);
    const session_id = try growSession(&fx, "marker", chunk, 1, deadline);
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    const head = try readDelivery(&fx, 0, deadline);
    try std.testing.expect(head.head != null);
    try std.testing.expect(!head.final);

    // The head is acknowledged before the first continuation leaves, so the
    // attempt waits with nothing confirmed.
    const delivery = fx.frame.pool.?.findDelivery(1000) orelse return error.MissingDelivery;
    try std.testing.expectEqual(@as(?u64, null), delivery.confirmed);
    try std.testing.expectEqual(@as(u64, 0), delivery.sent);

    try sendAck(&fx, 1000, 0);
    driveIndex(&fx, deadline);
    const next = try readDelivery(&fx, 0, deadline);
    try std.testing.expectEqual(@as(u64, 1), next.seq_id);
    try std.testing.expect(next.final);
}

test "acks are cumulative and a stale ack is ignored" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.initWith(try file.testConfigLongAck(dir));
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    const chunk = try std.testing.allocator.alloc(u8, 3000);
    defer std.testing.allocator.free(chunk);
    @memset(chunk, 'a');

    try fx.install(1, null);
    const session_id = try growSession(&fx, "marker", chunk, 2, deadline);
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);

    // The head's confirmation opens the pipeline: both continuations go out
    // without waiting for their own acknowledgements.
    try sendAck(&fx, 1000, 0);
    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);
    _ = try readDelivery(&fx, 0, deadline);

    // One ack of the second continuation closes the head and the first too.
    try sendAck(&fx, 1000, 2);
    try driveUntilGone(&fx, 1000, deadline);
    try std.testing.expect(fx.set.sessions.get(1000) != null);

    // A late repetition of an older value changes nothing: the attempt is over
    // and the session waits for its client.
    try sendAck(&fx, 1000, 0);
    driveIndex(&fx, deadline);
    try std.testing.expect(fx.set.sessions.get(1000) != null);
}

test "a lost frame is resent from the last confirmed sequence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.initWith(try file.testConfigLongAck(dir));
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    const chunk = try std.testing.allocator.alloc(u8, 3000);
    defer std.testing.allocator.free(chunk);
    @memset(chunk, 'a');

    try fx.install(1, null);
    const session_id = try growSession(&fx, "marker", chunk, 2, deadline);
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);
    try sendAck(&fx, 1000, 0);
    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);
    _ = try readDelivery(&fx, 0, deadline);

    // The acknowledgement of the first continuation never arrives: the frame is
    // owed again, and the resend starts at the last confirmed sequence.
    const delivery = fx.frame.pool.?.findDelivery(1000) orelse return error.MissingDelivery;
    try std.testing.expectEqual(@as(?u64, 0), delivery.confirmed);
    delivery.ack_due_ns = 1;

    driveIndex(&fx, deadline);
    const resent = try readDelivery(&fx, 0, deadline);
    try std.testing.expectEqual(@as(u64, 1), resent.seq_id);
    try std.testing.expectEqual(@as(u8, 1), delivery.retransmits);
}

test "a commit error parks the session and counts one failed attempt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "failing");
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);

    // A refusal in the acknowledgement is a broken attempt, not a reason to
    // resend forever: the session parks with one more retry behind it.
    try sendAckError(&fx, 1000, 0, .internal);
    try driveUntilInactive(&fx, 1000, deadline);

    try std.testing.expect(fx.frame.pool.?.findDelivery(1000) == null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    const blob = (try fx.set.replay_queue.peek()).?;
    try std.testing.expectEqual(@as(u32, 1), try replay_queue.retryCountOf(blob));
}

test "the attempt limit closes the session terminally" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{});
    cfg.compensation_max_attempts = 1;

    var fx: ClientFixture = undefined;
    try fx.initWith(cfg);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "doomed");
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);
    try sendAckError(&fx, 1000, 0, .internal);
    try driveUntilInactive(&fx, 1000, deadline);

    // The budget is one failed delivery: it is spent, so the session leaves with
    // its chunks instead of going back to the queue.
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
}

test "respect_red parks without delivering, ignore_red delivers to a red link" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    const policy = config.Compensators.Policy{
        .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
        .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
    };
    var cfg = try file.testConfig(dir, 1, 0, .{});
    cfg.compensators = .{ .entries = &.{
        .{
            .name = "loose",
            .conns = &.{.{ .host = "10.0.0.2", .port = 20302 }},
            .policy = policy,
            .backpressure = .ignore_red,
        },
        .{
            .name = "strict",
            .conns = &.{.{ .host = "10.0.0.1", .port = 20301 }},
            .policy = policy,
            .backpressure = .respect_red,
        },
    } };

    var fx: ClientFixture = undefined;
    try fx.initWith(cfg);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // `loose` is the first name of the alphabet, so its id is one.
    try installRedConn(&fx, 1);
    try installRedConn(&fx, 2);

    const loose = try createNamed(&fx, "loose", "ok", deadline);
    const strict = try createNamed(&fx, "strict", "no", deadline);
    try compensateQueued(&fx, loose, 1000);
    try compensateQueued(&fx, strict, 2000);

    try driveUntilInactive(&fx, 2000, deadline);

    // The strict name refuses to deliver to a red connection: the session goes
    // back to the queue without a bump, because no attempt had begun.
    try std.testing.expect(fx.frame.pool.?.findDelivery(2000) == null);
    try std.testing.expect(fx.set.sessions.get(2000) == null);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    const parked = (try fx.set.replay_queue.peek()).?;
    try std.testing.expectEqual(@as(u32, 0), try replay_queue.retryCountOf(parked));

    // The loose name takes the red connection anyway, and its session stays
    // where it is, so only the strict one is in the queue.
    const head = try readDelivery(&fx, 0, deadline);
    try std.testing.expectEqual(@as(u128, 1000), head.session_id);
    try std.testing.expect(fx.set.sessions.get(1000) != null);
}

test "two deliveries on one connection interleave and stay separate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.initWith(try file.testConfigLongAck(dir));
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    const chunk = try std.testing.allocator.alloc(u8, 3000);
    defer std.testing.allocator.free(chunk);
    @memset(chunk, 'a');

    try fx.install(1, null);
    const first = try growSession(&fx, "marker", chunk, 2, deadline);
    const second = try growSession(&fx, "marker", chunk, 2, deadline);
    try compensateQueued(&fx, first, 1000);
    try compensateQueued(&fx, second, 2000);

    // Both heads ride the one connection the name has.
    driveIndex(&fx, deadline);
    const head_a = try readDelivery(&fx, 0, deadline);
    const head_b = try readDelivery(&fx, 0, deadline);
    try std.testing.expect(head_a.head != null and head_b.head != null);
    try std.testing.expect(head_a.session_id != head_b.session_id);

    try sendAck(&fx, 1000, 0);
    try sendAck(&fx, 2000, 0);
    driveIndex(&fx, deadline);

    // Two continuations per session, interleaved on the wire. Each session keeps
    // its own sequence, so the order the frames share means nothing.
    var seq_a: [2]u64 = undefined;
    var seq_b: [2]u64 = undefined;
    var seen_a: usize = 0;
    var seen_b: usize = 0;
    var frames: usize = 0;
    while (seen_a < seq_a.len or seen_b < seq_b.len) : (frames += 1) {
        if (frames == 16) return error.TooManyDeliveryFrames;
        const frame = try readDelivery(&fx, 0, deadline);
        if (frame.session_id == 1000) {
            seq_a[seen_a] = frame.seq_id;
            seen_a += 1;
        } else {
            seq_b[seen_b] = frame.seq_id;
            seen_b += 1;
        }
    }
    try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, &seq_a);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, &seq_b);

    // Each acknowledgement settles its own session only.
    try sendAck(&fx, 1000, 2);
    try driveUntilGone(&fx, 1000, deadline);
    try std.testing.expect(fx.frame.pool.?.findDelivery(2000) != null);

    try sendAck(&fx, 2000, 2);
    try driveUntilGone(&fx, 2000, deadline);
    try std.testing.expect(fx.set.sessions.get(1000) != null);
    try std.testing.expect(fx.set.sessions.get(2000) != null);
}

test "a session that lost its client is delivered after its pulse expires" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // The client writes one session and then its connection dies. The break
    // itself parks nothing: the session stays active with its bytes.
    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "ab");
    try sendOp(&fx, .append, .{ .append = .{ .session_id = session_id, .payload = "cde" } });
    driveIndex(&fx, deadline);
    const appended = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_append, appended.op);

    try sendOp(&fx, .close_conn, .close_conn);
    driveIndex(&fx, deadline);
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());

    // The pulse runs out one full turn of the wheel later and the session
    // parks with the author's due time.
    fx.set.sessions.get(session_id).?.last_active_ns = 1;
    var i: usize = 0;
    while (i < 8) : (i += 1) file.tickSessionWheel(&fx.frame, zigring.monotonicNs());
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    // The parked flush waits for its due time; here it has already passed.
    try file.ageQueueHead(&fx.set.replay_queue);

    // A replacement connection of the same name is what the ticker finds: the
    // tick plans one compensation and the machine delivers the stored bytes.
    try fx.install(1, null);
    file.onWheelTick(&fx.frame);
    driveIndex(&fx, deadline);

    const head = try readDelivery(&fx, 1, deadline);
    const meta = head.head orelse return error.ExpectedHead;
    try std.testing.expectEqual(session_id, meta.original_id);
    try std.testing.expect(head.session_id != session_id);
    const stored = [_]u8{ 2, 'a', 'b', 3, 'c', 'd', 'e' };
    try std.testing.expectEqualSlices(u8, &stored, head.payloadBytes());

    // The compensation is a live session of its own until it is confirmed, and
    // the queue stays empty throughout.
    try sendAckOn(&fx, 1, head.session_id, 0);
    try driveUntilGone(&fx, head.session_id, deadline);
    try std.testing.expect(fx.set.sessions.get(head.session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
}

test "a parked session is delivered after the index restarts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "persisted");
    try sendOp(&fx, .repeat, .{ .repeat = .{ .session_id = session_id, .timeout_secs = 60 } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_repeat, answer.op);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    const due = (try fx.set.replay_queue.peekRetryTime()).?;

    // The restart: the durable dump keeps the queue and the due time in it, and
    // a fresh log and driver start from nothing else.
    var dump: std.ArrayList(u8) = .empty;
    defer dump.deinit(std.testing.allocator);
    try fx.ctrl.dumpIndexState(&fx.set, &.{}, &dump);

    var loaded = try fx.ctrl.loadIndexState(dump.items);
    defer fx.ctrl.deinitLoadedIndex(&loaded);
    var cold = try fx.ctrl.initConsensus(1, fx.cfg.ring_ops_exponent);
    defer fx.ctrl.deinitConsensus(&cold);
    var cold_ptrs = [1]*state.IndexState{&loaded.st};
    var cold_logic = consensus_driver.IndexLogic.init(&fx.ctrl, &cold, &cold_ptrs, 0);

    const slice = @as([*]state.IndexState, @ptrCast(&loaded.st))[0..1];
    var frame = file.testFrame(&fx.ctrl, 1, fx.logger, slice);
    frame.logic = &cold_logic;
    frame.pool = fx.frame.pool.?;

    // The restored head still carries its own due time, so it orders the same
    // way it did before the restart. The restart itself outlasted that time.
    try std.testing.expectEqual(due, (try loaded.st.replay_queue.peekRetryTime()).?);
    try file.ageQueueHead(&loaded.st.replay_queue);

    file.onWheelTick(&frame);
    file.driveFrame(&frame, deadline);

    const head = try readDelivery(&fx, 0, deadline);
    const meta = head.head orelse return error.ExpectedHead;
    try std.testing.expectEqual(session_id, meta.original_id);
    try std.testing.expectEqualSlices(u8, &.{ 9, 'p', 'e', 'r', 's', 'i', 's', 't', 'e', 'd' }, head.payloadBytes());
    try std.testing.expectEqual(@as(usize, 0), loaded.st.replay_queue.count());

    try sendAck(&fx, head.session_id, 0);
    file.driveFrame(&frame, deadline);
    try std.testing.expect(loaded.st.sessions.get(head.session_id) != null);
}
