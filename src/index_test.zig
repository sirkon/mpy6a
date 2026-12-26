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
const snapshot_transfer = @import("snapshot_transfer.zig");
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

/// Drains a writer's flush batches into its own file synchronously.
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

const Replay = struct {
    ctrl: *resources.Controller,
    st: *state.IndexState,
    applied: usize = 0,

    fn record(self: *Replay, state_idx: u128, op: []const u8) anyerror!void {
        self.st.state = state_idx;
        _ = try self.ctrl.applyIndexOp(self.st, .{ .create = .{ .compensator = "marker", .payload = op } });
        self.applied += 1;
    }
};

fn driveReplaySync(reader: *wal.WalReadFile, process: *wal.FileReadProcess, replay: *Replay) !void {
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
            try replay.record(record.state_idx, record.op);
        }
        if (process.done) break;
        pending = try process.advance();
    }
}

/// Collects only the outer state indices of one read: enough to prove a
/// recovered chain replays in order without allocating record bodies.
fn collectWalStates(allocator: std.mem.Allocator, reader: *wal.WalReadFile) !std.ArrayList(u128) {
    var list: std.ArrayList(u128) = .empty;
    errdefer list.deinit(allocator);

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
            try list.append(allocator, record.state_idx);
        }
        if (process.done) break;
        pending = try process.advance();
    }
    return list;
}

/// Finds the slot carrying `writer`'s flush, if one is live.
fn walFlushTask(ring_slots: *slots.RingSlots, writer: *wal.WalWriteFile) ?u64 {
    var i: u64 = 0;
    while (i < ring_slots.capacity) : (i += 1) {
        const ctx = ring_slots.get(i) orelse continue;
        switch (ctx) {
            .wal_flush => |flush| if (flush.writer == writer) return i,
            else => {},
        }
    }
    return null;
}

const OwnedConsensusEntry = struct {
    kind: wal.ConsensusKind,
    slice: u128,
    position: u64,
    status: wal.ConsensusStatus,
    body: []u8,

    fn deinit(self: *OwnedConsensusEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }
};

fn readConsensusEntries(
    allocator: std.mem.Allocator,
    ctrl: *resources.Controller,
    host: u8,
    index: u16,
    tag: u128,
) ![]OwnedConsensusEntry {
    var list: std.ArrayList(OwnedConsensusEntry) = .empty;
    errdefer {
        for (list.items) |*entry| entry.deinit(allocator);
        list.deinit(allocator);
    }

    const reader = try ctrl.walOpenRead(host, index, tag);
    defer ctrl.walCloseRead(reader);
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
            switch (try wal.decodeEntry(record.op)) {
                .legacy => {},
                .consensus => |entry| {
                    const body = try allocator.dupe(u8, entry.body);
                    errdefer allocator.free(body);
                    try list.append(allocator, .{
                        .kind = entry.kind,
                        .slice = entry.slice,
                        .position = entry.position,
                        .status = entry.status,
                        .body = body,
                    });
                },
            }
        }
        if (process.done) break;
        pending = try process.advance();
    }
    return list.toOwnedSlice(allocator);
}

fn freeConsensusEntries(allocator: std.mem.Allocator, entries: []OwnedConsensusEntry) void {
    for (entries) |*entry| entry.deinit(allocator);
    allocator.free(entries);
}

fn fillWalToFull(writer: *wal.WalWriteFile) !void {
    var big: [900]u8 = @splat(0xA5);
    while (true) {
        const next = writer.head + 1;
        writer.write(next, writer.head, &big) catch |err| switch (err) {
            error.WalFull => break,
            else => return err,
        };
    }
    // A large record may have needed two buffers while two stayed free. Fill
    // the remaining slack with one-buffer records until even those refuse.
    var small: [64]u8 = @splat(0x5A);
    while (true) {
        const next = writer.head + 1;
        writer.write(next, writer.head, &small) catch |err| switch (err) {
            error.WalFull => return,
            else => return err,
        };
    }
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
        self.logic.attachWalContext(&self.frame.snap, &self.ctrl.rings[1], &self.logger.logger, 1);
        self.frame.pool = self.ctrl.clientPool(0);
        self.ctrl.setAccepting(0, true);
    }

    /// The one data set of the fixture, as the frame's slice.
    fn set_slice(self: *ClientFixture) []state.IndexState {
        return @as([*]state.IndexState, @ptrCast(&self.set))[0..1];
    }

    pub fn deinit(self: *ClientFixture) void {
        self.frame.deinitCatchUp();
        self.logic.deinitIsolation();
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
        while (writer.nextFlush()) |op| writer.onFlushDone(.{ .ok = op.data.len });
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
    return ctrl.walAdoptWrite(host, index, k, clone_state, path, fd);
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

/// Writes `bytes` at `offset` in `path` without truncating the rest of it.
fn writeFileBytesAt(path: [:0]const u8, offset: u64, bytes: []const u8) !void {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    const fd: posix.fd_t = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);
    try res_handle.pwriteAll(fd, bytes, offset);
}

/// Asserts `path` contains exactly `expected`.
fn expectFileBytes(path: [:0]const u8, expected: []const u8) !void {
    const bytes = try readFileBytes(std.testing.allocator, path);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, expected, bytes);
}

/// The writer fields a best-effort tail operation must never move.
const TailFlushWriterState = struct {
    current: u64,
    cursor: u32,
    flushed_upto: u64,
    flushed_state: u128,
    flushed_crc: u32,
    head: u128,
    faulted: bool,
    closed: bool,
    flush_in_flight: bool,
    flush_pending: bool,
    path_ptr: usize,

    fn capture(writer: *const wal.WalWriteFile) TailFlushWriterState {
        return .{
            .current = writer.current,
            .cursor = writer.cursor,
            .flushed_upto = writer.flushed_upto,
            .flushed_state = writer.flushed_state,
            .flushed_crc = writer.flushed_crc,
            .head = writer.head,
            .faulted = writer.faulted,
            .closed = writer.closed,
            .flush_in_flight = writer.flush_in_flight,
            .flush_pending = writer.flush_pending,
            .path_ptr = if (writer.path) |path| @intFromPtr(path.ptr) else 0,
        };
    }

    fn expectUnchanged(self: TailFlushWriterState, writer: *const wal.WalWriteFile) !void {
        try std.testing.expectEqual(self.current, writer.current);
        try std.testing.expectEqual(self.cursor, writer.cursor);
        try std.testing.expectEqual(self.flushed_upto, writer.flushed_upto);
        try std.testing.expectEqual(self.flushed_state, writer.flushed_state);
        try std.testing.expectEqual(self.flushed_crc, writer.flushed_crc);
        try std.testing.expectEqual(self.head, writer.head);
        try std.testing.expectEqual(self.faulted, writer.faulted);
        try std.testing.expectEqual(self.closed, writer.closed);
        try std.testing.expectEqual(self.flush_in_flight, writer.flush_in_flight);
        try std.testing.expectEqual(self.flush_pending, writer.flush_pending);
        const path_ptr = if (writer.path) |path| @intFromPtr(path.ptr) else 0;
        try std.testing.expectEqual(self.path_ptr, path_ptr);
    }
};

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

    var s = from;
    while (s <= to) : (s += 1) {
        var op = file.j2Op(s);
        try writeSyncToFile(&writer, s, writer.head, &op);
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
    entry.markUp(zigring.monotonicNs());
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
    return readOpOn(fx, 0, deadline_ns);
}

/// Reads and decodes one answer frame from the peer end at `peer_idx`.
pub fn readOpOn(fx: *ClientFixture, peer_idx: usize, deadline_ns: u64) !file.AnswerView {
    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const len = try file.readAnswer(fx.peer(peer_idx), &body, deadline_ns);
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

/// Asserts the single queued blob repeats `session_id` with `want_retry_count`
/// and the author's compensation delay between the two clock reads.
pub fn expectQueuedRepeat(
    fx: *ClientFixture,
    session_id: u128,
    want_retry_count: u32,
    before_ns: u64,
    after_ns: u64,
) !void {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    const blob = (try fx.set.replay_queue.peek()) orelse return error.MissingQueuedBlob;
    const sd = try consensus_driver.blobSession(&fx.ctrl, blob);
    defer consensus_driver.freeSessionData(sd);
    try testing.expectEqual(session_id, sd.original_id);
    try testing.expectEqual(want_retry_count, sd.retry_count);
    const delay_ns: u64 = @intCast(@max(fx.cfg.compensation_delay.value(), 0));
    const due = (try fx.set.replay_queue.peekRetryTime()).?;
    try testing.expect(due >= std.math.add(u64, before_ns, delay_ns) catch std.math.maxInt(u64));
    try testing.expect(due <= std.math.add(u64, after_ns, delay_ns) catch std.math.maxInt(u64));
}

/// Drives the connection's completions until its slot is no longer live,
/// without running a `drainClientConns` pass in between.
fn pumpUntilConnClosed(fx: *ClientFixture, slot: u16, deadline_ns: u64) !void {
    const pool = fx.frame.pool.?;
    while (zigring.monotonicNs() < deadline_ns) {
        while (fx.ctrl.rings[1].ring.popCQE()) |cqe| file.stepCQE(&fx.frame, cqe);
        const conn = pool.at(slot) orelse return;
        if (!conn.live) return;
        std.atomic.spinLoopHint();
    }
    return error.ConnectionStillLive;
}

/// Queues the session in the replay queue and then lets the driver compensate it
/// under `new_id`: exactly the state a delivery attempt starts from.
pub fn compensateQueued(fx: *ClientFixture, session_id: u128, new_id: u128) !void {
    const queued = try fx.logic.onMutation(0, .{ .repeat = .{
        .session_id = session_id,
        .retry_time = 1,
        .attempted = false,
    } });
    file.commitPlans(&fx.frame, 0, queued.slice());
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
/// passes: the applied `repeat` or `close` the caller waits for is what ends it.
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

    // The index's own ring is initialized so the replay test runs against the
    // same controller shape the service loop sees.
    try ctrl.initRing(0, 1);
    defer ctrl.rings[0].deinit();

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
        for (written, 0..) |state_idx, i| try writeSyncToFile(writer, state_idx, writer.head, &ops[i]);
        try testing.expect(!writer.faulted);
        ctrl.closeWalWrite(0, writer);
    }

    var fresh: state.IndexState = undefined;
    try ctrl.initIndexState(&fresh);
    defer ctrl.deinitIndexState(&fresh);

    var reference: state.IndexState = undefined;
    try ctrl.initIndexState(&reference);
    defer ctrl.deinitIndexState(&reference);

    var replay = Replay{ .ctrl = &ctrl, .st = &fresh };
    {
        const reader = try ctrl.walOpenRead(0, 0, file.e2e_tag);
        defer ctrl.walCloseRead(reader);
        const process = try reader.beginRead(testing.allocator, .read_all);
        defer reader.endRead(testing.allocator, process);
        try driveReplaySync(reader, process, &replay);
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

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "kept");
    const before = resources.nowRealtimeNs();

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
    const after = resources.nowRealtimeNs();
    try std.testing.expectEqual(@as(usize, 4), fx.frame.pool.?.free_len);
    try std.testing.expect(try file.readsEndOfStream(fx.peer(0)));
    try expectQueuedRepeat(&fx, session_id, 0, before, after);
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
    const session_id = try createSession(&fx, deadline, "silent");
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

    const before = resources.nowRealtimeNs();
    driveIndex(&fx, deadline);
    const after = resources.nowRealtimeNs();

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try file.readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.ping, decoded.op);
    try expectQueuedRepeat(&fx, session_id, 0, before, after);
}

test "a client receive lands its bytes and re-arms the read" {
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
    const slot = installedSlot(&fx);
    const conn = pool.at(slot).?;
    conn.ping_sent = true;
    conn.last_frame_ns = 0;

    // Only the prefix: one receive that delivered bytes but no whole frame, so
    // the leaf appends them and arms the next receive instead of serving.
    var storage: [8]u8 = undefined;
    _ = try client_protocol.encodeFrame(&storage, .ping, .ping);
    try res_handle.writeAll(fx.peer(0), storage[0..client_protocol.FRAME_PREFIX]);
    driveIndex(&fx, deadline);

    try std.testing.expectEqual(@as(usize, client_protocol.FRAME_PREFIX), conn.filled);
    // A delivered read is traffic: both clocks of the liveness sweep move back.
    try std.testing.expect(!conn.ping_sent);
    try std.testing.expect(conn.last_frame_ns != 0);
    // The completed receive is gone and the connection holds a fresh arm.
    try std.testing.expect(conn.recv_task != null);
    try std.testing.expect(conn.live);
}

test "a client receive reports the peer's close as an ended connection" {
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
    const session_id = try createSession(&fx, deadline, "eof");
    const before = resources.nowRealtimeNs();

    // The peer half-closes its write side: the armed receive completes with a
    // zero result, which the projection reads as `recv_closed`. The close is
    // orderly, so the completion is not a fault.
    try std.testing.expectEqual(
        std.os.linux.E.SUCCESS,
        std.os.linux.errno(std.os.linux.shutdown(fx.peer(0), 1)),
    );
    driveIndex(&fx, deadline);
    const after = resources.nowRealtimeNs();

    // The close-direct completion then returns the pool slot, which clears the
    // connection and hands the descriptor over to the close.
    try std.testing.expect(!conn.live);
    try std.testing.expectEqual(@as(usize, 4), pool.free_len);
    try std.testing.expect(try file.readsEndOfStream(fx.peer(0)));
    try expectQueuedRepeat(&fx, session_id, 0, before, after);
}

test "a rejected client receive closes the connection" {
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
    const session_id = try createSession(&fx, deadline, "rejected");
    const task = conn.recv_task orelse return error.ExpectedArmedRecv;
    const before = resources.nowRealtimeNs();

    // The kernel refuses the armed receive. The reject branch is routed by the
    // slot, so the connection it names is still readable when the refusal
    // arrives: the ring slot is already retired, the connection is not.
    file.stepCQE(&fx.frame, .{
        .user_data = task,
        .res = -@as(i32, @intCast(@backingInt(std.os.linux.E.IO))),
        .flags = 0,
    });
    try std.testing.expect(!conn.live);
    try std.testing.expect(conn.closing);

    // The connection is closing and the close-direct returns its slot. The
    // peer sees no end of stream here: the completion was refused, not
    // delivered, so the receive the kernel still holds pins the socket.
    driveIndex(&fx, deadline);
    const after = resources.nowRealtimeNs();
    try std.testing.expect(!conn.live);
    try std.testing.expectEqual(@as(usize, 4), pool.free_len);
    try expectQueuedRepeat(&fx, session_id, 0, before, after);
}

test "a whole client answer clears the send buffer" {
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

    // The answer to one ping is one send that leaves whole: the buffer is free
    // for the next answer and the connection stays open.
    try sendOp(&fx, .ping, .ping);
    driveIndex(&fx, deadline);

    try std.testing.expectEqual(@as(usize, 0), conn.send_len);
    try std.testing.expectEqual(@as(?u64, null), conn.send_task);
    try std.testing.expect(conn.live);

    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const body_len = try file.readAnswer(fx.peer(0), &body, deadline);
    const decoded = try client_protocol.decode(body[0..body_len]);
    try std.testing.expectEqual(client_protocol.Op.commit_ping, decoded.op);
}

test "a short client answer closes the connection" {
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
    const session_id = try createSession(&fx, deadline, "short-send");

    // A send that leaves less than the queued frame: the peer would wait for a
    // body that never comes, so the connection goes. The completion is
    // synthetic; the state it names is the pool's own.
    const task = try fx.ctrl.rings[1].slots.add(.{ .client_send = .{ .conn = installedSlot(&fx) } });
    conn.send_len = 32;
    conn.send_task = task;
    file.stepCQE(&fx.frame, .{ .user_data = task, .res = 16, .flags = 0 });

    try std.testing.expectEqual(@as(usize, 0), conn.send_len);
    try std.testing.expect(!conn.live);
    try std.testing.expect(conn.closing);

    const before = resources.nowRealtimeNs();
    driveIndex(&fx, deadline);
    const after = resources.nowRealtimeNs();
    try std.testing.expectEqual(@as(usize, 4), pool.free_len);
    try std.testing.expect(try file.readsEndOfStream(fx.peer(0)));
    try expectQueuedRepeat(&fx, session_id, 0, before, after);
}

test "a rejected client answer closes the connection" {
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
    const session_id = try createSession(&fx, deadline, "rejected-send");

    // A refused send: routed by the slot, so the connection it belonged to is
    // named by the context, not by the completion.
    const task = try fx.ctrl.rings[1].slots.add(.{ .client_send = .{ .conn = installedSlot(&fx) } });
    conn.send_len = 32;
    conn.send_task = task;
    file.stepCQE(&fx.frame, .{
        .user_data = task,
        .res = -@as(i32, @intCast(@backingInt(std.os.linux.E.PIPE))),
        .flags = 0,
    });

    try std.testing.expectEqual(@as(usize, 0), conn.send_len);
    try std.testing.expectEqual(@as(?u64, null), conn.send_task);
    try std.testing.expect(!conn.live);
    try std.testing.expect(conn.closing);

    const before = resources.nowRealtimeNs();
    driveIndex(&fx, deadline);
    const after = resources.nowRealtimeNs();
    try std.testing.expectEqual(@as(usize, 4), pool.free_len);
    try std.testing.expect(try file.readsEndOfStream(fx.peer(0)));
    try expectQueuedRepeat(&fx, session_id, 0, before, after);
}

test "the client close-direct frees the pool slot" {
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

    // The client asks for its own close: the index arms the close-direct, and
    // only its completion returns the slot to the pool.
    try sendOp(&fx, .close_conn, .{ .close_conn = {} });
    driveIndex(&fx, deadline);

    try std.testing.expect(!conn.live);
    try std.testing.expectEqual(@as(usize, 4), pool.free_len);
    try std.testing.expect(try file.readsEndOfStream(fx.peer(0)));
}

test "a rejected client close-direct still frees the pool slot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try fx.install(1, null);
    const pool = fx.frame.pool.?;
    const slot = installedSlot(&fx);
    const conn = pool.at(slot).?;

    // The refusal of a close-direct: the connection is already in its closing
    // state and the completion is the one the kernel would refuse. The slot is
    // the dispatcher's to retire, and the leaf's failure line costs nothing.
    const task = try fx.ctrl.rings[1].slots.add(.{ .client_close = .{ .conn = slot } });
    conn.live = false;
    conn.closing = true;
    conn.recv_task = null;
    file.stepCQE(&fx.frame, .{
        .user_data = task,
        .res = -@as(i32, @intCast(@backingInt(std.os.linux.E.BADF))),
        .flags = 0,
    });

    // Nothing re-arms on this path, so the retired number stays retired.
    try std.testing.expect(fx.ctrl.rings[1].slots.get(task) == null);
    // The pool takes the slot back: a refused close never strands a pool
    // entry. The socket itself outlives the plain close, because the
    // fixed-file table still holds its reference.
    try std.testing.expectEqual(@as(usize, 4), pool.free_len);
    try std.testing.expect(!conn.live);
    try std.testing.expect(!conn.closing);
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

test "a corrupt registry process stop and hard demand drop the waiting snapshot procedure" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2, .registry_keep = 2 });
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

    var frame = file.testFrame(&ctrl, 1, logger, &sets);

    // The index is in the dump step, waiting for the elephant's F2 reply.
    const k = try ctrl.snapshot_slots.acquire();
    const job = try ctrl.mintSnapshotJob(0, 0, 0x2f, k, 1);
    defer {
        ctrl.snapshot_slots.at(k).status = .idle;
        ctrl.snapshot_slots.release(k);
        ctrl.releaseSnapshotJob(job);
    }
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
    job.phase = .dump_sent;
    frame.snap.procedure = job;

    var live: state.IndexState = undefined;
    try ctrl.initIndexState(&live);
    defer ctrl.deinitIndexState(&live);
    live.state = 0x2f;
    _ = try ctrl.applyIndexOp(&live, .{ .create = .{ .compensator = "marker", .payload = "snapshotted" } });
    job.clone = try ctrl.cloneIndexState(&live, job.arena.allocator());

    try ctrl.ensureIndexDir(0);
    const registry = try ctrl.registryPath(0);
    defer testing.allocator.free(registry);
    try resources.writeRawFile(registry, "not a registry line\n");

    var el = snapshot.Elephant{ .ctrl = &ctrl, .log = &logger.logger, .ring_idx = 2 };
    el.dumpSnapshot(job);

    // The elephant asks the process to stop and sends no reply to the index.
    const stop = file.cqeBefore(&ctrl.init_ring.ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.MissingStopRequest;
    try testing.expectEqual(messages.ProcessStopRequestIdx, stop.taskIdx());
    try testing.expectEqual(@as(i32, 2), stop.res);
    try testing.expect(ctrl.rings[1].ring.popCQE() == null);

    // Main turns that request into an immediate hard demand. The index drops
    // the procedure instead of waiting for a reply that will never come.
    try ctrl.init_ring.ring.pushMsgRingFd(
        ctrl.rings[1].ring.fd,
        messages.ShutdownDemandIdx,
        messages.HardShutdownMsgResult,
        .{},
    );
    const demand = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ShutdownDemandCqeTimeout;
    try testing.expectEqual(messages.ShutdownDemandIdx, demand.taskIdx());
    file.stepCQE(&frame, demand);

    try testing.expect(frame.stopping);
    try testing.expect(frame.snap.procedure == null);
    try testing.expect(frame.snap.drain == null);
    try testing.expect(frame.snap.pending_push == null);

    // A late dump completion cannot re-arm a continuation for the dropped job.
    frame.snap.onReply(frame.host(), .{ .SnapshotDumped = .{} });
    try testing.expect(frame.snap.drain == null);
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

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    defer {
        file.dropWindow(&frame);
        ctrl.snapshot_slots.release(k);
    }

    var op: [1006]u8 = undefined;
    @memset(&op, 0x22);
    try frame.snap.window.?.write(frame.host(), 0x101, &op);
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

    // A window event: both sides' pumped flushes make it durable at once.
    var op: [494]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 5);
    try frame.snap.window.?.write(frame.host(), 0x101, &op);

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

    // A filled run whose submission was refused is parked, not lost.
    var op: [1006]u8 = undefined;
    @memset(&op, 0x44);
    try old.write(0x101, 0x100, &op);
    old.parkFlush();
    try testing.expect(old.flush_pending);
    try testing.expect(!old.flush_in_flight);
    try testing.expect(!frame.snap.window.?.quiet());

    file.pumpWindow(&frame);

    // The drain's retry submits the parked run and its completion retires it.
    try testing.expect(!old.flush_pending);
    try testing.expectEqual(@as(u64, 1), old.flushed_upto);
    try testing.expect(frame.snap.window.?.quiet());
}

test "pumpWalFlush parks on ring backpressure and retries cleanly" {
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

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const writer = try openPairWriter(&ctrl, 0, 0, 0x4500);
    var frame = file.testFrame(&ctrl, 1, logger, &sets);

    // Two 494-byte ops frame to one 1024-byte buffer, leaving a filled run for
    // the next pump.
    var op: [494]u8 = undefined;
    @memset(&op, 0x45);
    try writer.write(0x4501, 0x4500, &op);
    try writer.write(0x4502, 0x4501, &op);

    // A full slot table: nextFlush consumed the run, the add fails, and the
    // writer parks without leaking a slot.
    const cap: usize = @intCast(frame.ring.slots.capacity);
    const taken = try testing.allocator.alloc(u64, cap);
    defer testing.allocator.free(taken);
    for (taken) |*slot| slot.* = try frame.ring.slots.add(.idle);
    try testing.expect(!frame.ring.slots.hasFree());

    file.pumpWalFlush(&frame, writer);
    try testing.expect(writer.flush_pending);
    try testing.expect(!writer.flush_in_flight);
    try testing.expectEqual(@as(u32, 0), writer.inflight_count);
    try testing.expectEqual(@as(u64, @intCast(cap)), frame.ring.slots.used);
    try testing.expect(walFlushTask(&frame.ring.slots, writer) == null);

    // Free the table: the retry submits the parked run and it completes.
    for (taken) |slot| frame.ring.slots.del(slot);
    file.pumpWalFlush(&frame, writer);
    try testing.expect(!writer.flush_pending);
    try testing.expect(writer.flush_in_flight);
    try testing.expectEqual(@as(u32, 1), writer.inflight_count);
    const task_idx = walFlushTask(&frame.ring.slots, writer) orelse return error.MissingFlushSlot;
    const wrote = @as(u64, writer.inflight_count) * @as(u64, writer.lba);
    file.stepCQE(&frame, .{ .user_data = task_idx, .res = @intCast(wrote), .flags = 0 });
    try testing.expect(writer.isQuiet());
    try testing.expectEqual(@as(u64, 1), writer.flushed_upto);
    try testing.expectEqual(@as(u64, 0), frame.ring.slots.used);

    // A full stream window: the slot is taken, the push fails, the slot comes
    // back, and the writer parks.
    try writer.write(0x4503, 0x4502, &op);
    try writer.write(0x4504, 0x4503, &op);
    while (frame.ring.sqstream.pushAccept(-1, 0, .{}) != null) {}
    try testing.expect(!frame.ring.sqstream.hasRoom());

    file.pumpWalFlush(&frame, writer);
    try testing.expect(writer.flush_pending);
    try testing.expect(!writer.flush_in_flight);
    try testing.expectEqual(@as(u64, 0), frame.ring.slots.used);
    try testing.expect(walFlushTask(&frame.ring.slots, writer) == null);

    // The uncommitted entries never reached the kernel; rewind the window and
    // let the next pump recover the parked run.
    frame.ring.sqstream.tail = frame.ring.sqstream.head;
    file.pumpWalFlush(&frame, writer);
    try testing.expect(writer.flush_in_flight);
    const retry_task = walFlushTask(&frame.ring.slots, writer) orelse return error.MissingFlushSlot;
    const retry_wrote = @as(u64, writer.inflight_count) * @as(u64, writer.lba);
    file.stepCQE(&frame, .{ .user_data = retry_task, .res = @intCast(retry_wrote), .flags = 0 });
    try testing.expect(writer.isQuiet());
    try testing.expectEqual(@as(u64, 2), writer.flushed_upto);

    std.debug.assert(writer.isQuiet());
    ctrl.closeWalWrite(0, writer);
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

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);
    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);
    var frame = file.testFrame(&ctrl, 1, logger, &sets);

    // The writer flushes through the real ring, so the run is a real SQE.
    const pair = try openPairWriter(&ctrl, 0, 0, 0x200);

    // A record framing to exactly two buffers fills both in one write, so the
    // queue offers them as one run.
    const op = try testing.allocator.alloc(u8, 2 * @as(usize, pair.lba) - 18);
    defer testing.allocator.free(op);
    @memset(op, 0x77);

    try pair.write(0x201, 0x200, op);
    file.pumpWalFlush(&frame, pair);
    try testing.expect(pair.flush_in_flight);
    try testing.expect(!pair.flush_pending);
    try testing.expectEqual(@as(u32, 2), pair.inflight_count);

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
        file.stepCQE(&frame, cqe);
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
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);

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
    try frame.snap.window.?.write(frame.host(), 0x101, &op);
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
    batch.commit();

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
        try window.write(frame.host(), states[3], op);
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
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);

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
    try frame.snap.window.?.write(frame.host(), 0x101, &op);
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
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);

    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    var job_live = true;
    defer if (job_live) file.dropTestJob(&ctrl, job);
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    frame.snap.procedure = job;
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    var op = file.j2Op(0x101);
    try frame.snap.window.?.write(frame.host(), 0x101, &op);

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

        try frame.snap.window.?.write(frame.host(), states[3], op);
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

/// A dial entry mid-handshake at `epoch`: the index holds one end of a live
/// socket pair, the test the other, so the greet and the verdict travel real
/// bytes while the completions stay under the test's control.
fn dialGreeting(f: *file.LinkFixture, epoch: u32) !struct {
    entry: *cluster_transport.LinkEntry,
    peer: posix.fd_t,
} {
    const entry = try f.entry();
    const fds = try socketPair();
    entry.fd = res_handle.adopt(fds[0]);
    entry.epoch = epoch;
    entry.state = .greeting;
    return .{ .entry = entry, .peer = fds[1] };
}

/// Steps completions until the one for `task` has been dispatched: the cancels
/// a leaf submits settle in the same ring, so the order is not fixed.
fn stepUntilTask(f: *file.LinkFixture, task: u64) !void {
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (zigring.monotonicNs() < deadline) {
        const cqe = f.ctrl.rings[1].ring.popCQE() orelse {
            std.atomic.spinLoopHint();
            continue;
        };
        file.stepCQE(&f.frame, cqe);
        if (cqe.taskIdx() == task) return;
    }
    return error.CqeTimeout;
}

test "the dial's connect, greet and verdict completions take the link up" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const dial = try dialGreeting(&f, 4);
    const entry = dial.entry;
    defer _ = std.os.linux.close(dial.peer);

    const connect_idx = try f.ctrl.rings[1].slots.add(.{ .connect = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.connect_task = connect_idx;

    // A completed connect: the dispatcher retires the slot before the leaf, and
    // the greet send the leaf arms takes the freed index back.
    file.stepCQE(&f.frame, .{ .user_data = connect_idx, .res = 0, .flags = 0 });
    try testing.expectEqual(@as(?u64, null), entry.connect_task);
    const greet_task = entry.greet_task orelse return error.MissingGreetTask;
    try testing.expectEqual(connect_idx, greet_task);

    var greet_bytes: [cluster_transport.GREET_LEN]u8 = undefined;
    try file.readExact(dial.peer, &greet_bytes);
    const greet = cluster_transport.decodeGreet(&greet_bytes);
    try testing.expectEqual(@as(u8, 0), greet.host_idx);
    try testing.expectEqual(@as(u16, 0), greet.index_idx);
    try testing.expectEqual(cluster_transport.VERSION, greet.version);

    // The greet's own completion arms the verdict read and its bound.
    try stepUntilTask(&f, greet_task);
    try testing.expectEqual(@as(?u64, null), entry.greet_task);
    try testing.expect(entry.verdict_task != null);
    try testing.expect(entry.verdict_deadline_task != null);
    const verdict_task = entry.verdict_task.?;

    // The peer's verdict arrives whole: the read completes and the link is up.
    var reply_bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    cluster_transport.encodeReply(.{
        .version = cluster_transport.VERSION,
        .host_idx = 1,
        .index_idx = 0,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .verdict = .ok,
        .compensators_digest = f.ctrl.compensators_digest,
    }, &reply_bytes);
    try file.writeExact(dial.peer, &reply_bytes);

    try stepUntilTask(&f, verdict_task);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    // Entering `up` initializes monotonic liveness on the dialer path.
    try testing.expect(entry.ever_up);
    try testing.expect(entry.last_seen_ns != null);
    try testing.expectEqual(@as(?u64, null), entry.silence_since_ns);
    try testing.expect(!entry.silent);
    try testing.expectEqual(@as(?u64, null), entry.verdict_task);
    // Settling the read took the verdict's bound with it.
    try testing.expectEqual(@as(?u64, null), entry.verdict_deadline_task);
    try testing.expect(entry.keepalive_task != null);
    file.cancelKeepalive(&f.frame, entry);
}

test "a refused connect fails the dial and reuses its retired slot" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const dial = try dialGreeting(&f, 4);
    const entry = dial.entry;
    defer _ = std.os.linux.close(dial.peer);

    const connect_idx = try f.ctrl.rings[1].slots.add(.{ .connect = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.connect_task = connect_idx;

    const refused = -@as(i32, @intCast(@backingInt(std.os.linux.E.CONNREFUSED)));
    file.stepCQE(&f.frame, .{ .user_data = connect_idx, .res = refused, .flags = 0 });

    // `failDial`: the descriptor is retired, the state reset and the retry
    // armed.
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    try testing.expectEqual(@as(?u64, null), entry.connect_task);
    try testing.expectEqual(@as(?u64, null), entry.greet_task);
    try testing.expect(entry.retry_task != null);
    try testing.expectEqual(cluster_transport.RETRY_MIN * 2, entry.retry_backoff);
    // The connect's context is gone from its index before the reject leaf ran:
    // the close `failDial` submits took the freed slot back.
    const reused = f.ctrl.rings[1].slots.get(connect_idx) orelse return error.RetiredSlotMissing;
    try testing.expect(std.meta.activeTag(reused) != .connect);
}

test "the connect bound fails the dial when it expires" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const dial = try dialGreeting(&f, 4);
    const entry = dial.entry;
    defer _ = std.os.linux.close(dial.peer);

    const connect_idx = try f.ctrl.rings[1].slots.add(.{ .connect = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.connect_task = connect_idx;
    const bound = try f.ctrl.rings[1].slots.add(.{ .connect_deadline = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.connect_deadline_task = bound;

    file.stepCQE(&f.frame, .{ .user_data = bound, .res = 0, .flags = 0 });

    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expectEqual(@as(?u64, null), entry.connect_task);
    try testing.expectEqual(@as(?u64, null), entry.connect_deadline_task);
    try testing.expect(entry.retry_task != null);
    // The bound's context left its index before the leaf: the cancel the leaf
    // submits took the freed slot back.
    const reused = f.ctrl.rings[1].slots.get(bound) orelse return error.RetiredSlotMissing;
    try testing.expect(std.meta.activeTag(reused) != .connect_deadline);
}

test "a short greet send fails the dial" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const dial = try dialGreeting(&f, 4);
    const entry = dial.entry;
    defer _ = std.os.linux.close(dial.peer);

    const greet_idx = try f.ctrl.rings[1].slots.add(.{ .greet_send = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.greet_task = greet_idx;

    // One byte short of the greet: the peer cannot answer, so the dial fails.
    file.stepCQE(&f.frame, .{
        .user_data = greet_idx,
        .res = @intCast(cluster_transport.GREET_LEN - 1),
        .flags = 0,
    });

    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    try testing.expectEqual(@as(?u64, null), entry.greet_task);
    try testing.expectEqual(@as(?u64, null), entry.verdict_task);
    try testing.expect(entry.retry_task != null);
}

test "a refused greet send fails the dial" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const dial = try dialGreeting(&f, 4);
    const entry = dial.entry;
    defer _ = std.os.linux.close(dial.peer);

    const greet_idx = try f.ctrl.rings[1].slots.add(.{ .greet_send = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.greet_task = greet_idx;

    const broken = -@as(i32, @intCast(@backingInt(std.os.linux.E.PIPE)));
    file.stepCQE(&f.frame, .{ .user_data = greet_idx, .res = broken, .flags = 0 });

    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expectEqual(@as(?u64, null), entry.greet_task);
    try testing.expect(entry.retry_task != null);
    const reused = f.ctrl.rings[1].slots.get(greet_idx) orelse return error.RetiredSlotMissing;
    try testing.expect(std.meta.activeTag(reused) != .greet_send);
}

test "a partial verdict read re-arms the read" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const dial = try dialGreeting(&f, 4);
    const entry = dial.entry;
    defer _ = std.os.linux.close(dial.peer);

    const read_idx = try f.ctrl.rings[1].slots.add(.{ .verdict_read = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.verdict_task = read_idx;

    file.stepCQE(&f.frame, .{ .user_data = read_idx, .res = 3, .flags = 0 });

    try testing.expectEqual(@as(usize, 3), entry.verdict_filled);
    // The read is armed again for the rest of the reply, and the freed index is
    // the first one handed back.
    try testing.expectEqual(read_idx, entry.verdict_task orelse return error.MissingVerdictTask);
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
}

test "a zero verdict read is the peer closing before the verdict" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const dial = try dialGreeting(&f, 4);
    const entry = dial.entry;
    defer _ = std.os.linux.close(dial.peer);

    const read_idx = try f.ctrl.rings[1].slots.add(.{ .verdict_read = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.verdict_task = read_idx;

    file.stepCQE(&f.frame, .{ .user_data = read_idx, .res = 0, .flags = 0 });

    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expectEqual(@as(?u64, null), entry.verdict_task);
    try testing.expect(entry.retry_task != null);
}

test "a refused verdict read fails the dial" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const dial = try dialGreeting(&f, 4);
    const entry = dial.entry;
    defer _ = std.os.linux.close(dial.peer);

    const read_idx = try f.ctrl.rings[1].slots.add(.{ .verdict_read = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.verdict_task = read_idx;

    const reset = -@as(i32, @intCast(@backingInt(std.os.linux.E.CONNRESET)));
    file.stepCQE(&f.frame, .{ .user_data = read_idx, .res = reset, .flags = 0 });

    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    try testing.expectEqual(@as(?u64, null), entry.verdict_task);
    // The read's context is gone from its index before the reject leaf ran.
    const reused = f.ctrl.rings[1].slots.get(read_idx) orelse return error.RetiredSlotMissing;
    try testing.expect(std.meta.activeTag(reused) != .verdict_read);
}

test "the verdict bound fails the dial when it expires" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const dial = try dialGreeting(&f, 4);
    const entry = dial.entry;
    defer _ = std.os.linux.close(dial.peer);

    const bound = try f.ctrl.rings[1].slots.add(.{ .reply_deadline = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.verdict_deadline_task = bound;

    file.stepCQE(&f.frame, .{ .user_data = bound, .res = 0, .flags = 0 });

    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expectEqual(@as(?u64, null), entry.verdict_deadline_task);
    try testing.expect(entry.retry_task != null);
    const reused = f.ctrl.rings[1].slots.get(bound) orelse return error.RetiredSlotMissing;
    try testing.expect(std.meta.activeTag(reused) != .reply_deadline);
}

test "the retry timer starts the next attempt" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    // The dial failed earlier: no socket, no state, only the timer.
    const entry = try f.entry();
    entry.epoch = 4;
    const retry_idx = try f.ctrl.rings[1].slots.add(.{ .retry_timer = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    entry.retry_task = retry_idx;

    file.stepCQE(&f.frame, .{ .user_data = retry_idx, .res = 0, .flags = 0 });

    try testing.expectEqual(@as(?u64, null), entry.retry_task);
    // `startDial` bumped the epoch and armed the connect with its bound, taking
    // the timer's retired index for the bound.
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    try testing.expectEqual(@as(u32, 5), entry.epoch);
    try testing.expect(entry.connect_task != null);
    try testing.expectEqual(retry_idx, entry.connect_deadline_task orelse return error.MissingBound);
}

test "the dial timers do nothing once their field is cleared" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const dial = try dialGreeting(&f, 4);
    const entry = dial.entry;
    defer _ = std.os.linux.close(dial.peer);

    const canceled = -@as(i32, @intCast(@backingInt(std.os.linux.E.CANCELED)));

    // `failDial` clears both bounds before its cancels land: the rejected
    // deadlines find a stale task number and leave the entry alone.
    const connect_bound = try f.ctrl.rings[1].slots.add(.{ .connect_deadline = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    file.stepCQE(&f.frame, .{ .user_data = connect_bound, .res = canceled, .flags = 0 });
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    try testing.expect(entry.fd.isHeld());
    try testing.expectEqual(@as(?u64, null), entry.retry_task);

    const reply_bound = try f.ctrl.rings[1].slots.add(.{ .reply_deadline = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    file.stepCQE(&f.frame, .{ .user_data = reply_bound, .res = canceled, .flags = 0 });
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    try testing.expect(entry.fd.isHeld());
    try testing.expectEqual(@as(?u64, null), entry.retry_task);
}

test "a canceled retry timer starts no dial" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const entry = try f.entry();
    entry.epoch = 4;
    const retry_idx = try f.ctrl.rings[1].slots.add(.{ .retry_timer = .{
        .host_idx = 1,
        .epoch = 4,
    } });
    // The field is already gone, as it is after the timer fired or the dial
    // failed: the cancellation has nothing to restart.
    const canceled = -@as(i32, @intCast(@backingInt(std.os.linux.E.CANCELED)));
    file.stepCQE(&f.frame, .{ .user_data = retry_idx, .res = canceled, .flags = 0 });

    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expectEqual(@as(?u64, null), entry.connect_task);
    try testing.expectEqual(@as(?u64, null), entry.retry_task);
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
    file.stepCQE(&f.frame, cqe);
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
    file.stepCQE(&f.frame, cqe);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    // The acceptor's greeting path initializes the same liveness fields.
    try testing.expect(entry.ever_up);
    try testing.expect(entry.last_seen_ns != null);
    try testing.expectEqual(@as(?u64, null), entry.silence_since_ns);
    try testing.expect(!entry.silent);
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
    file.stepCQE(&f.frame, cqe);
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
    file.stepCQE(&f.frame, cqe);
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
}

test "the peer link check reads the peer accept gate" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    // The peer gate is independent of the client gate: closing it refuses a
    // candidate on the spot with no entry created and end of stream for the
    // peer, even while the client gate stays open.
    f.ctrl.setPeerAccepting(f.frame.index_idx, false);
    try testing.expect(f.ctrl.acceptsClient(f.frame.index_idx));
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

    // The same candidate goes up once the peer gate opens: the check reads the
    // peer gate itself, not the WAL state or the client gate.
    f.ctrl.setPeerAccepting(f.frame.index_idx, true);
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
    file.stepCQE(&f.frame, cqe);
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
    try testing.expect(entry.candidate_reply_task != null);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (entry.candidate_reply_task != null) {
        const cqe = file.cqeBefore(&f.ctrl.rings[1].ring, deadline) orelse return error.CqeTimeout;
        file.stepCQE(&f.frame, cqe);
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

    // The deadline fires before any acknowledgement arrives. The leaf is called
    // directly: its freshness check is the epoch the deadline was armed with,
    // and `of` can only hand over the epoch the slot still holds (§9.3). The
    // dispatcher's retirement is spelled out because the call bypasses it.
    f.ctrl.rings[1].slots.del(predicate_task);
    file.onPredicateTimeout(&f.frame, entry, .{
        .task_idx = predicate_task,
        .link = .{ .host_idx = 1, .epoch = old_epoch },
    });

    // The candidate owns the link now and the old connection is retired.
    try testing.expectEqual(cand[0], res_handle.borrow(&entry.fd));
    try testing.expect(res_handle.borrow(&entry.fd) != old_fd);
    try testing.expect(!entry.candidate_fd.isHeld());
    try testing.expectEqual(cluster_transport.LinkState.none, entry.candidate_state);
    try testing.expectEqual(old_epoch +% 1, entry.epoch);
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    // The predicate timeout left the established link by recording the
    // failure moment; the candidate's greeting has not cleared it yet.
    try testing.expect(entry.ever_up);
    try testing.expect(entry.silence_since_ns != null);
    try testing.expect(entry.last_seen_ns != null);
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
    // The promoted link's `.up` greeting reset liveness and cleared the
    // failure window recorded when the old link died.
    try testing.expect(entry.ever_up);
    try testing.expectEqual(@as(?u64, null), entry.silence_since_ns);
    try testing.expect(entry.last_seen_ns != null);
    try testing.expect(!entry.silent);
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
    // Defaults: 5s configured is capped below half of the 2s isolation window.
    try testing.expectEqual(@as(i64, 999_999_999), entry.keepalive_spec.sec * std.time.ns_per_s + entry.keepalive_spec.nsec);

    // A normal tick of the multishot: the kernel reports it as `res = 0` with
    // `IORING_CQE_F_MORE`, so the slot outlives the tick.
    file.stepCQE(&f.frame, .{ .user_data = task, .res = 0, .flags = 2 });

    try testing.expect(f.frame.ring.slots.get(task) != null);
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

    // The kernel reports the tick of the still-armed multishot as `res = 0`
    // with `IORING_CQE_F_MORE`.
    file.stepCQE(&f.frame, .{ .user_data = task, .res = 0, .flags = 2 });

    // §3.6's teardown ran: the descriptor is retired, the stream returns to
    // absolute zero and the ticker is canceled.
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
    try testing.expect(!entry.keepalive_pending);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    // A keepalive failure starts the silence window at the failure moment.
    try testing.expect(entry.ever_up);
    try testing.expect(entry.silence_since_ns != null);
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

    // The kernel's final completion of a canceled unlimited ticker: the cancel
    // is the only tick that arrives with a negative `res`, and it is final.
    file.stepCQE(&f.frame, .{
        .user_data = task,
        .res = -@as(i32, @intCast(@backingInt(std.os.linux.E.CANCELED))),
        .flags = 0,
    });
    try testing.expect(f.frame.ring.slots.get(task) == null);
    try testing.expectEqual(@as(?u64, null), entry.keepalive_task);
}

test "a peer close records the silence failure moment" {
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
    entry.markUp(100);

    const task = try f.ctrl.rings[1].slots.add(.{ .frame_recv = .{
        .host_idx = 1,
        .epoch = entry.epoch,
    } });
    entry.recv_task = task;
    file.onFrameClosed(&f.frame, entry, .{
        .task_idx = task,
        .link = .{ .host_idx = 1, .epoch = entry.epoch },
    });

    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    try testing.expect(entry.ever_up);
    try testing.expectEqual(@as(?u64, 100), entry.last_seen_ns);
    try testing.expect(entry.silence_since_ns != null);
}

test "a refused receive kills the link" {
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

    const task = try f.ctrl.rings[1].slots.add(.{ .frame_recv = .{
        .host_idx = 1,
        .epoch = entry.epoch,
    } });
    entry.recv_task = task;

    const reset = -@as(i32, @intCast(@backingInt(std.os.linux.E.CONNRESET)));
    file.stepCQE(&f.frame, .{ .user_data = task, .res = reset, .flags = 0 });

    // The stream cannot continue: the descriptor is retired and the link dies.
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    try testing.expectEqual(@as(?u64, null), entry.recv_task);
    // A receive error starts the silence window at the failure moment.
    try testing.expect(entry.ever_up);
    try testing.expect(entry.silence_since_ns != null);
    // The read's context is gone from its index before the reject leaf ran.
    const reused = f.frame.ring.slots.get(task) orelse return error.RetiredSlotMissing;
    try testing.expect(std.meta.activeTag(reused) != .frame_recv);
}

test "a refused frame send loses its record and kills the link" {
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

    // A real log gives the carried record a position whose delivery hope the
    // refusal must spend: two hosts, so a lost task is out of quorum reach.
    var consensus = try f.ctrl.initConsensus(2, f.cfg.ring_ops_exponent);
    defer f.ctrl.deinitConsensus(&consensus);
    var states = [2]*state.IndexState{ &f.sets[0], &f.sets[1] };
    var logic = consensus_driver.IndexLogic.init(&f.ctrl, &consensus, &states, 0);
    f.frame.logic = &logic;

    const placed = logic.logs[0].pushSlot(0);
    placed.slot.notePlaced(1, 2);

    const task = try f.ctrl.rings[1].slots.add(.{ .frame_send = .{
        .host_idx = 1,
        .epoch = entry.epoch,
        .record = .{ .host = 0, .position = placed.pos },
    } });
    entry.setSendBusy(0, true);
    entry.send_task[0] = task;

    const broken = -@as(i32, @intCast(@backingInt(std.os.linux.E.PIPE)));
    file.stepCQE(&f.frame, .{ .user_data = task, .res = broken, .flags = 0 });

    // `onLostTask` ran: the position is decided by the loss, not by a vote.
    try testing.expectEqual(state.OpStatus.rejected, logic.logs[0].statusAt(placed.pos).status);
    try testing.expectEqual(@as(u64, 1), logic.logs[0].counters.rejected_by_delivery_loss);
    // Then `killLink`: the buffer is free again and the link is dead.
    try testing.expectEqual(@as(?u64, null), entry.send_task[0]);
    try testing.expect(!entry.sendBusy(0));
    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(!entry.fd.isHeld());
    // A send error also starts the silence window at the failure moment.
    try testing.expect(entry.ever_up);
    try testing.expect(entry.silence_since_ns != null);
    const reused = f.frame.ring.slots.get(task) orelse return error.RetiredSlotMissing;
    try testing.expect(std.meta.activeTag(reused) != .frame_send);
}

test "a canceled probe clock does nothing" {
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
        .ring_ops_exponent = f.cfg.ring_ops_exponent,
        .source_ok = true,
    });
    const task = entry.predicate_task orelse return error.MissingPredicateTimer;
    try testing.expectEqual(cluster_transport.LinkState.parked, entry.candidate_state);

    // `resolveProbe` and `dropCandidate` clear the field before their cancel
    // lands, so the rejected completion finds a stale task number: it retires
    // the slot and leaves the link, the candidate and the clock alone.
    entry.predicate_task = null;
    const canceled = -@as(i32, @intCast(@backingInt(std.os.linux.E.CANCELED)));
    file.stepCQE(&f.frame, .{ .user_data = task, .res = canceled, .flags = 0 });

    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expectEqual(cluster_transport.LinkState.parked, entry.candidate_state);
    try testing.expect(entry.fd.isHeld());
    try testing.expectEqual(cand[0], res_handle.borrow(&entry.candidate_fd));
    try testing.expectEqual(@as(?u64, null), entry.predicate_task);
    try testing.expect(f.frame.ring.slots.get(task) == null);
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

test "a consumed inbound frame refreshes link liveness" {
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
    entry.markUp(1);

    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_PULSE_ACK,
        .op_payload = &.{},
    });
    try entry.reorder.push(0, wire[0..len]);
    entry.pushed_absolute = 1;

    const before = zigring.monotonicNs();
    file.drainFrames(&f.frame, entry);
    const after = zigring.monotonicNs();

    try testing.expect(entry.acked);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    const seen = entry.last_seen_ns orelse return error.MissingLiveness;
    try testing.expect(seen >= before);
    try testing.expect(seen <= after);
    try testing.expectEqual(@as(?u64, null), entry.silence_since_ns);
    try testing.expect(!entry.silent);
}

test "partial bytes and invalid frames do not refresh link liveness" {
    const testing = std.testing;

    {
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
        entry.markUp(1234);

        const recv_task = try f.ctrl.rings[1].slots.add(.{ .frame_recv = .{
            .host_idx = 1,
            .epoch = entry.epoch,
        } });
        entry.recv_task = recv_task;
        file.onFrameRecv(&f.frame, entry, .{
            .task_idx = recv_task,
            .link = .{ .host_idx = 1, .epoch = entry.epoch },
            .got = 2,
        });

        // Two header bytes are only a partial frame.
        try testing.expectEqual(@as(usize, 2), entry.filled_hdr);
        try testing.expectEqual(@as(?u64, 1234), entry.last_seen_ns);
        try testing.expectEqual(@as(?u64, null), entry.silence_since_ns);
    }

    {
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
        entry.markUp(4321);

        var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
        const len = try cluster_transport.encodeFrame(&wire, .{
            .seq_id = 0,
            .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
            .op_code = cluster_transport.OP_PULSE,
            .op_payload = &.{},
        });
        wire[21] = 0x80;
        try entry.reorder.push(0, wire[0..len]);
        entry.pushed_absolute = 1;

        file.drainFrames(&f.frame, entry);

        // The invalid frame killed the link without refreshing liveness; its
        // failure moment is recorded instead.
        try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
        try testing.expectEqual(@as(?u64, 4321), entry.last_seen_ns);
        try testing.expect(entry.silence_since_ns != null);
    }
}

test "link silence crosses the threshold after exactly the isolation window" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    try testing.expectEqual(@as(u64, 2 * std.time.ns_per_s), window_ns);

    const entry = try f.entry();
    entry.state = .up;
    entry.markUp(10_000);

    file.sweepLinkSilence(&f.frame, 10_000 + window_ns - 1);
    try testing.expect(!entry.silent);
    file.sweepLinkSilence(&f.frame, 10_000 + window_ns);
    try testing.expect(entry.silent);

    // Liveness refreshes reset the threshold to the new observation.
    entry.refreshLiveness(20_000);
    file.sweepLinkSilence(&f.frame, 20_000 + window_ns - 1);
    try testing.expect(!entry.silent);
    file.sweepLinkSilence(&f.frame, 20_000 + window_ns);
    try testing.expect(entry.silent);
}

test "a failed established link isolates at the failure time plus the window" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const entry = try f.entry();
    entry.state = .up;
    entry.markUp(10);

    const failure_at: u64 = 5_000_000_000;
    file.killLinkAt(&f.frame, entry, "peer closed", failure_at);

    try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    try testing.expect(entry.ever_up);
    try testing.expectEqual(@as(?u64, 10), entry.last_seen_ns);
    try testing.expectEqual(@as(?u64, failure_at), entry.silence_since_ns);

    file.sweepLinkSilence(&f.frame, failure_at + window_ns - 1);
    try testing.expect(!entry.silent);
    file.sweepLinkSilence(&f.frame, failure_at + window_ns);
    try testing.expect(entry.silent);
}

test "a reconnect before expiry cancels the pending silence target" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const entry = try f.entry();
    entry.state = .up;
    entry.markUp(0);
    const failure_at: u64 = 1_000_000_000;
    file.killLinkAt(&f.frame, entry, "peer closed", failure_at);

    // The failure window is running but has not expired yet.
    file.sweepLinkSilence(&f.frame, failure_at + window_ns - 1);
    try testing.expect(!entry.silent);

    // The reconnect reaches `.up` before expiry and resets liveness.
    const reconnect_at = failure_at + window_ns / 2;
    entry.state = .up;
    entry.markUp(reconnect_at);
    try testing.expectEqual(@as(?u64, null), entry.silence_since_ns);
    try testing.expectEqual(@as(?u64, reconnect_at), entry.last_seen_ns);
    try testing.expect(!entry.silent);

    // The old pending target is gone; only a fresh full window can mark it.
    file.sweepLinkSilence(&f.frame, failure_at + window_ns);
    try testing.expect(!entry.silent);
    file.sweepLinkSilence(&f.frame, reconnect_at + window_ns - 1);
    try testing.expect(!entry.silent);
    file.sweepLinkSilence(&f.frame, reconnect_at + window_ns);
    try testing.expect(entry.silent);
}

test "a never-established link is never a silence target" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const entry = try f.entry();
    entry.state = .greeting; // a cold dial still handshaking
    const far_future = 100_000_000_000_000;

    file.sweepLinkSilence(&f.frame, far_future);
    try testing.expect(!entry.ever_up);
    try testing.expectEqual(@as(?u64, null), entry.last_seen_ns);
    try testing.expectEqual(@as(?u64, null), entry.silence_since_ns);
    try testing.expect(!entry.silent);

    entry.state = .none; // between dial retries
    file.sweepLinkSilence(&f.frame, far_future);
    try testing.expect(!entry.silent);
}

test "link silence sweep is independent per index link table" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.initOnPortWithIndexes(dir, 7001, 2);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    var frame0 = f.frame;
    var frame1 = f.frame;
    frame1.index_idx = 1;

    const entry0 = try f.ctrl.link_tables[0].acquire(1, 0);
    entry0.state = .up;
    entry0.markUp(0);
    const entry1 = try f.ctrl.link_tables[1].acquire(1, 1);
    entry1.state = .up;
    entry1.markUp(0);

    const failure_at: u64 = 1_000_000;
    file.killLinkAt(&frame0, entry0, "peer closed", failure_at);
    entry1.refreshLiveness(failure_at); // index 1's link stays healthy

    // Index 0 sees only its failed link; index 1's healthy link is untouched.
    file.sweepLinkSilence(&frame0, failure_at + window_ns);
    try testing.expect(entry0.silent);
    try testing.expect(!entry1.silent);

    // Even if index 1's link is stale, index 0's sweep never marks it.
    entry1.last_seen_ns = 0;
    file.sweepLinkSilence(&frame0, failure_at + window_ns);
    try testing.expect(entry0.silent);
    try testing.expect(!entry1.silent);

    // The other index sweeps its own table only.
    entry0.silent = false;
    file.sweepLinkSilence(&frame1, failure_at + window_ns);
    try testing.expect(entry1.silent);
    try testing.expect(!entry0.silent);

    // An entry in this table whose index_idx names another index is skipped.
    entry0.index_idx = 1;
    entry0.silent = false;
    file.sweepLinkSilence(&frame0, failure_at + window_ns);
    try testing.expect(!entry0.silent);
}

test "the 500 ms wheel tick sweeps link silence" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const entry = try f.entry();
    entry.state = .up;

    entry.markUp(zigring.monotonicNs());
    file.onWheelTick(&f.frame);
    try testing.expect(!entry.silent);

    const stale_start = zigring.monotonicNs() -| (window_ns + 1);
    entry.markUp(stale_start);
    file.onWheelTick(&f.frame);
    try testing.expect(entry.silent);
}

test "silence detection latency is bounded by one 500 ms wheel tick" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const tick_ns: u64 = 500 * std.time.ns_per_ms;
    const entry = try f.entry();
    entry.state = .up;
    entry.markUp(1_000_000_000);

    const failure_at: u64 = 7_123_456_789;
    file.killLinkAt(&f.frame, entry, "keepalive not acknowledged", failure_at);
    const threshold = failure_at + window_ns;
    const first_tick = ((threshold + tick_ns - 1) / tick_ns) * tick_ns;
    try testing.expect(first_tick >= threshold);

    // The tick just before the threshold must not mark the link.
    file.sweepLinkSilence(&f.frame, first_tick - tick_ns);
    try testing.expect(!entry.silent);
    // The first wheel tick at or after the threshold marks it, so detection
    // latency is strictly less than one 500 ms tick past the window.
    file.sweepLinkSilence(&f.frame, first_tick);
    try testing.expect(entry.silent);
    try testing.expect(first_tick - threshold < tick_ns);
}

test "the effective keepalive cadence is capped below half the isolation window" {
    const testing = std.testing;
    const window_ns: i64 = 2000 * std.time.ns_per_ms;
    const configured_ns: i64 = 5 * std.time.ns_per_s;

    // Defaults: 5s configured is capped at (2s - 1ns) / 2.
    try testing.expectEqual(@as(i64, 999_999_999), file.effectiveKeepaliveNs(configured_ns, window_ns));

    // A configured interval below the cap stays unchanged.
    try testing.expectEqual(@as(i64, 250_000_000), file.effectiveKeepaliveNs(250_000_000, window_ns));
    try testing.expectEqual(@as(i64, 999_999_998), file.effectiveKeepaliveNs(999_999_998, window_ns));

    // Tiny windows floor the half and clamp to at least 1 ns.
    try testing.expectEqual(@as(i64, 1), file.effectiveKeepaliveNs(configured_ns, 0));
    try testing.expectEqual(@as(i64, 1), file.effectiveKeepaliveNs(configured_ns, 1));
    try testing.expectEqual(@as(i64, 1), file.effectiveKeepaliveNs(configured_ns, 2));
    try testing.expectEqual(@as(i64, 1), file.effectiveKeepaliveNs(configured_ns, 3));
    try testing.expectEqual(@as(i64, 1), file.effectiveKeepaliveNs(configured_ns, 4));
    try testing.expectEqual(@as(i64, 2), file.effectiveKeepaliveNs(configured_ns, 5));
    try testing.expectEqual(@as(i64, 1), file.effectiveKeepaliveNs(1, 2000 * std.time.ns_per_ms));
}

test "armKeepalive keeps a configured interval below the cap" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    // 3s window caps at 1,499,999,999 ns; a 1s configured interval stays 1s.
    f.cfg.isolation_window_ms = config.milliseconds(3000);
    f.cfg.cluster.?.keepalive_interval = config.seconds(1);
    const entry = try f.entry();
    entry.state = .up;
    entry.markUp(0);

    file.armKeepalive(&f.frame, entry);
    try testing.expectEqual(@as(i64, 1), entry.keepalive_spec.sec);
    try testing.expectEqual(@as(i64, 0), entry.keepalive_spec.nsec);
    file.cancelKeepalive(&f.frame, entry);
}

test "an idle healthy link never reaches silence under the capped keepalive" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const keepalive_ns: u64 = @intCast(file.effectiveKeepaliveNs(
        f.cfg.cluster.?.keepalive_interval.value(),
        f.cfg.isolation_window_ms.value(),
    ));
    try testing.expectEqual(@as(u64, 999_999_999), keepalive_ns);
    try testing.expect(keepalive_ns * 2 < window_ns);

    const entry = try f.entry();
    entry.state = .up;
    entry.markUp(0);

    // Simulate the idle link's keepalive acknowledgements arriving at the
    // effective cadence while the 500 ms wheel sweeps every tick for several
    // windows.
    const tick_ns: u64 = 500 * std.time.ns_per_ms;
    const horizon = 6 * window_ns;
    var now: u64 = 0;
    var next_refresh: u64 = keepalive_ns;
    while (now <= horizon) : (now += tick_ns) {
        while (next_refresh <= now) : (next_refresh += keepalive_ns) {
            entry.refreshLiveness(next_refresh);
        }
        file.sweepLinkSilence(&f.frame, now);
        try testing.expect(!entry.silent);
    }
}

test "a failed established link reaches silence at the configured window" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const entry = try f.entry();
    entry.state = .up;
    entry.markUp(0);

    const failure_at: u64 = 7_000_000_000;
    file.killLinkAt(&f.frame, entry, "keepalive not acknowledged", failure_at);
    file.sweepLinkSilence(&f.frame, failure_at + window_ns - 1);
    try testing.expect(!entry.silent);
    file.sweepLinkSilence(&f.frame, failure_at + window_ns);
    try testing.expect(entry.silent);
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

test "a replica stamps a foreign record with the frame tick" {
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
        .args = .{ .create = .{ .correlation_id = 5, .compensator = "marker", .payload = "x" } },
    });

    var record: [cluster_transport.FRAME_CAP]u8 = undefined;
    var successor: [cluster_transport.FRAME_CAP]u8 = undefined;
    try testing.expect(file.pumpSends(&author.frame, to_replica, deadline));
    const record_len = try file.readFrame(outward[1], &record);
    _ = try file.readFrame(outward[1], &successor);

    replica.frame.inflight_tick = 42;
    try to_author.reorder.push(0, record[0..record_len]);
    file.drainFrames(&replica.frame, to_author);

    try testing.expectEqual(@as(u64, 42), replica.logic.logs[0].statusAt(1).placed_tick);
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
    fx.logic.commitMutation(seq.slice(), 0, 0);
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

test "a dropped session is queued only by the pulse expiry" {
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

    // A second pass finds nothing more to queue.
    i = 0;
    while (i < 8) : (i += 1) file.tickSessionWheel(&fx.frame, zigring.monotonicNs());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
}

test "a closed connection repeats its active session with attempted false" {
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
    const before = resources.nowRealtimeNs();

    try sendOp(&fx, .close_conn, .close_conn);
    driveIndex(&fx, deadline);
    const after = resources.nowRealtimeNs();

    // The close itself writes nothing; the pass after it queues the session
    // with the author's compensation delay and no failed-attempt bump.
    try std.testing.expect(fx.set.sessions.get(session_id) == null);
    try expectQueuedRepeat(&fx, session_id, 0, before, after);

    // Further passes find no second record for the session.
    const tail = fx.logic.logs[0].status.tail;
    driveIndex(&fx, deadline);
    try std.testing.expectEqual(tail, fx.logic.logs[0].status.tail);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
}

test "a repeat queues the session at the deadline its record carries" {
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
    // the record, so every replica queues into the same order.
    const due = (try fx.set.replay_queue.peekRetryTime()).?;
    try std.testing.expect(due >= before + 60 * std.time.ns_per_s);
    try std.testing.expect(due <= after + 60 * std.time.ns_per_s);
}

test "a client repeat carries attempted false and leaves retry_count alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "quiet");
    const session = fx.set.sessions.get(session_id).?;
    session.data.retry_count = 3;
    session.delivery_started = true;

    try sendOp(&fx, .repeat, .{ .repeat = .{ .session_id = session_id, .timeout_secs = 5 } });
    driveIndex(&fx, deadline);
    const answer = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_repeat, answer.op);
    try std.testing.expectEqual(@as(?client_protocol.Code, null), answer.code);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    const blob = (try fx.set.replay_queue.peek()).?;
    try std.testing.expectEqual(@as(u32, 3), try replay_queue.retryCountOf(blob));
}

test "a pulse expiry carries attempted from delivery_started" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const quiet_id = try createSession(&fx, deadline, "quiet");
    const loud_id = try createSession(&fx, deadline, "loud");
    const quiet = fx.set.sessions.get(quiet_id).?;
    quiet.data.retry_count = 2;
    quiet.delivery_started = false;
    quiet.last_active_ns = 1;
    const loud = fx.set.sessions.get(loud_id).?;
    loud.data.retry_count = 2;
    loud.delivery_started = true;
    loud.last_active_ns = 1;

    var i: usize = 0;
    while (i < 8) : (i += 1) file.tickSessionWheel(&fx.frame, zigring.monotonicNs());
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 2), fx.set.replay_queue.count());

    var seen: usize = 0;
    while (try fx.set.replay_queue.pop()) |blob| {
        defer std.testing.allocator.free(blob);
        const sd = try consensus_driver.blobSession(&fx.ctrl, blob);
        defer consensus_driver.freeSessionData(sd);
        if (sd.original_id == quiet_id) {
            try std.testing.expectEqual(@as(u32, 2), sd.retry_count);
        } else if (sd.original_id == loud_id) {
            try std.testing.expectEqual(@as(u32, 3), sd.retry_count);
        } else return error.UnknownSession;
        seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), seen);
}

test "a create binds the session to the sender connection" {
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
    const conn = fx.frame.pool.?.at(slot).?;
    const session_id = try createSession(&fx, deadline, "owned");
    const session = fx.set.sessions.get(session_id).?;
    try std.testing.expectEqual(slot, session.owner_conn_idx);
    try std.testing.expectEqual(conn.generation, session.owner_generation);
}

test "pulse append and overwrite rebind the session to their connection" {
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
    const first_slot = installedSlot(&fx);
    const first_gen = pool.at(first_slot).?.generation;
    const session_id = try createSession(&fx, deadline, "owned");
    const session = fx.set.sessions.get(session_id).?;

    try fx.install(1, null);
    var second_slot: ?u16 = null;
    for (pool.conns, 0..) |*conn, idx| {
        if (!conn.live or idx == first_slot) continue;
        second_slot = @intCast(idx);
        break;
    }
    const second = second_slot orelse return error.MissingSecondConn;
    const second_gen = pool.at(second).?.generation;
    try std.testing.expect(second != first_slot);

    try sendOpOn(&fx, 1, .pulse, .{ .pulse = .{ .session_id = session_id } });
    driveIndex(&fx, deadline);
    const pulse_answer = try readOpOn(&fx, 1, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_pulse, pulse_answer.op);
    try std.testing.expectEqual(second, session.owner_conn_idx);
    try std.testing.expectEqual(second_gen, session.owner_generation);

    try sendOpOn(&fx, 0, .append, .{ .append = .{ .session_id = session_id, .payload = "a" } });
    driveIndex(&fx, deadline);
    const append_answer = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_append, append_answer.op);
    try std.testing.expectEqual(first_slot, session.owner_conn_idx);
    try std.testing.expectEqual(first_gen, session.owner_generation);

    try sendOpOn(&fx, 1, .overwrite, .{ .overwrite = .{ .session_id = session_id, .payload = "b" } });
    driveIndex(&fx, deadline);
    const overwrite_answer = try readOpOn(&fx, 1, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_overwrite, overwrite_answer.op);
    try std.testing.expectEqual(second, session.owner_conn_idx);
    try std.testing.expectEqual(second_gen, session.owner_generation);

    // Closing the old connection does not touch a session rebound elsewhere.
    try sendOpOn(&fx, 0, .close_conn, .close_conn);
    driveIndex(&fx, deadline);
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(second, session.owner_conn_idx);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
}

test "a completed delivery binds the session to the delivery connection" {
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
    const generation = fx.frame.pool.?.at(slot).?.generation;
    const session_id = try createSession(&fx, deadline, "delivered");
    try compensateQueued(&fx, session_id, 1000);

    driveIndex(&fx, deadline);
    const head = try readDelivery(&fx, 0, deadline);
    try std.testing.expect(head.final);
    try sendAck(&fx, 1000, 0);
    try driveUntilGone(&fx, 1000, deadline);

    const session = fx.set.sessions.get(1000) orelse return error.MissingSession;
    try std.testing.expectEqual(slot, session.owner_conn_idx);
    try std.testing.expectEqual(generation, session.owner_generation);
    try std.testing.expect(session.delivery_started);

    // Once the attempt left the pool, the connection closing later is a plain
    // broken-owner repeat: attempted is false even though a delivery started,
    // so the retry count stays where it was.
    const before = resources.nowRealtimeNs();
    try sendOp(&fx, .close_conn, .close_conn);
    driveIndex(&fx, deadline);
    const after = resources.nowRealtimeNs();
    try std.testing.expect(fx.set.sessions.get(1000) == null);
    try expectQueuedRepeat(&fx, session_id, 0, before, after);
}

test "a backpressured repeat or close keeps the session owner" {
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
    const slot = installedSlot(&fx);
    const generation = pool.at(slot).?.generation;
    const session_id = try createSession(&fx, deadline, "busy");
    const session = fx.set.sessions.get(session_id).?;

    const log = &fx.logic.logs[0];
    while (log.canAccept()) _ = log.pushSlot(0);

    try sendOp(&fx, .repeat, .{ .repeat = .{ .session_id = session_id, .timeout_secs = 5 } });
    driveIndex(&fx, deadline);
    const repeat_answer = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_repeat, repeat_answer.op);
    try std.testing.expectEqual(client_protocol.Code.backpressured, repeat_answer.code.?);
    try std.testing.expectEqual(slot, session.owner_conn_idx);
    try std.testing.expectEqual(generation, session.owner_generation);

    try sendOp(&fx, .close_session, .{ .close_session = .{ .session_id = session_id } });
    driveIndex(&fx, deadline);
    const close_answer = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_close, close_answer.op);
    try std.testing.expectEqual(client_protocol.Code.backpressured, close_answer.code.?);
    try std.testing.expectEqual(slot, session.owner_conn_idx);
    try std.testing.expectEqual(generation, session.owner_generation);
}

test "placing repeat or close clears the runtime owner" {
    var author: file.ReplicaFixture = undefined;
    try author.init(0);
    defer author.deinit();

    const st = &author.sets[0];
    st.state = 1;
    const first = try author.ctrl.applyIndexOp(st, .{
        .create = .{ .compensator = "marker", .payload = "one" },
    });
    const first_id = first.applied orelse return error.MissingSession;
    const first_session = st.sessions.get(first_id).?;
    first_session.state = .ExpectOp;
    first_session.owner_conn_idx = 0;
    first_session.owner_generation = 7;

    st.state = 10;
    const second = try author.ctrl.applyIndexOp(st, .{
        .create = .{ .compensator = "marker", .payload = "two" },
    });
    const second_id = second.applied orelse return error.MissingSession;
    const second_session = st.sessions.get(second_id).?;
    second_session.state = .ExpectOp;
    second_session.owner_conn_idx = 0;
    second_session.owner_generation = 7;

    const pool = author.frame.pool.?;
    pool.at(0).?.generation = 7;

    file.recordClientOp(&author.frame, pool, 0, .{
        .op = .repeat,
        .args = .{ .repeat = .{ .session_id = first_id, .timeout_secs = 5 } },
    });
    try std.testing.expectEqual(state.Session.no_owner, first_session.owner_conn_idx);
    try std.testing.expectEqual(@as(u32, 0), first_session.owner_generation);
    try std.testing.expect(st.sessions.get(first_id) != null);

    file.recordClientOp(&author.frame, pool, 0, .{
        .op = .close_session,
        .args = .{ .close_session = .{ .session_id = second_id } },
    });
    try std.testing.expectEqual(state.Session.no_owner, second_session.owner_conn_idx);
    try std.testing.expectEqual(@as(u32, 0), second_session.owner_generation);
    try std.testing.expect(st.sessions.get(second_id) != null);
}

test "a delivery without a connection settles unstarted and never closes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{});
    cfg.compensation_max_attempts = 1;

    var fx: ClientFixture = undefined;
    try fx.initWith(cfg);
    defer fx.deinit();

    fx.set.state = 1;
    const created = try fx.ctrl.applyIndexOp(&fx.set, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    const session_id = created.applied orelse return error.MissingSession;
    try compensateQueued(&fx, session_id, 1000);

    // No connection of the name exists: attach fails the attempt before its
    // head ever leaves, and the next pass settles it as an unstarted repeat
    // rather than a terminal close.
    file.drainClientConns(&fx.frame);
    file.drainClientConns(&fx.frame);

    try std.testing.expect(fx.frame.pool.?.findDelivery(1000) == null);
    try std.testing.expect(fx.set.sessions.get(1000) == null);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    const blob = (try fx.set.replay_queue.peek()).?;
    try std.testing.expectEqual(@as(u32, 0), try replay_queue.retryCountOf(blob));
}

test "a backpressured delivery settlement stays failed and retries" {
    const testing = std.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    fx.set.state = 1;
    const created = try fx.ctrl.applyIndexOp(&fx.set, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    const session_id = created.applied orelse return error.MissingSession;
    const session = fx.set.sessions.get(session_id).?;
    session.data.retry_count = 2;
    session.delivery_started = true;

    const pool = fx.frame.pool.?;
    const delivery = pool.addDelivery(session_id) orelse return error.DeliveryListFull;
    delivery.stage = .failed;
    delivery.started = true;

    const log = &fx.logic.logs[0];
    while (log.canAccept()) _ = log.pushSlot(0);
    const tail_before = log.status.tail;

    file.drainClientConns(&fx.frame);

    // The record could not be placed: the attempt keeps its failed stage and
    // its verdict for the next pass.
    const kept = pool.findDelivery(session_id) orelse return error.DeliveryLost;
    try testing.expectEqual(resources.Delivery.Stage.failed, kept.stage);
    try testing.expect(kept.started);
    try std.testing.expectEqual(tail_before, log.status.tail);
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());

    // Release the log again and the next pass places the record.
    log.status.head = log.status.tail;
    log.ring.head = log.ring.tail;
    file.drainClientConns(&fx.frame);

    try std.testing.expect(pool.findDelivery(session_id) == null);
    try std.testing.expect(fx.set.sessions.get(session_id) == null);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    const blob = (try fx.set.replay_queue.peek()).?;
    try std.testing.expectEqual(@as(u32, 3), try replay_queue.retryCountOf(blob));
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

test "a commit error queues the session and counts one failed attempt" {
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
    // resend forever: the session is queued with one more retry behind it.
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

test "respect_red queues without delivering, ignore_red delivers to a red link" {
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
            .id = 1,
            .conns = &.{.{ .host = "10.0.0.2", .port = 20302 }},
            .policy = policy,
            .backpressure = .ignore_red,
        },
        .{
            .name = "strict",
            .id = 2,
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
    const queued = (try fx.set.replay_queue.peek()).?;
    try std.testing.expectEqual(@as(u32, 0), try replay_queue.retryCountOf(queued));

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

    // The client writes one session and then its connection dies. The pass
    // after the close moves the session into the queue with its bytes.
    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "ab");
    try sendOp(&fx, .append, .{ .append = .{ .session_id = session_id, .payload = "cde" } });
    driveIndex(&fx, deadline);
    const appended = try readOp(&fx, deadline);
    try std.testing.expectEqual(client_protocol.Op.commit_append, appended.op);

    const before = resources.nowRealtimeNs();
    try sendOp(&fx, .close_conn, .close_conn);
    driveIndex(&fx, deadline);
    const after = resources.nowRealtimeNs();
    try std.testing.expect(fx.set.sessions.get(session_id) == null);
    try expectQueuedRepeat(&fx, session_id, 0, before, after);

    // The queued flush waits for its due time; here it has already passed.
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

test "a queued session is delivered after the index restarts" {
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

fn queueSession(fx: *ClientFixture, name: []const u8, session_id: u128, retry_time: u64) !void {
    var payload = [_]u8{ 1, 'x' };
    const sd = state.SessionData{
        .original_id = session_id,
        .compensator = name,
        .retry_count = 0,
        .data = .{ .backing = &payload, .len = payload.len },
    };
    const bytes = try fx.ctrl.encodeSessionData(&sd);
    defer std.testing.allocator.free(bytes);
    const blob = try fx.ctrl.makeReplayBlob(retry_time, session_id, bytes);
    defer std.testing.allocator.free(blob);
    try fx.set.replay_queue.push(blob);
}

test "peekDueHead reads the due head without mutating or planning" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try queueSession(&fx, "marker", 77, 1);
    const before_blob = try std.testing.allocator.dupe(u8, (try fx.set.replay_queue.peek()).?);
    defer std.testing.allocator.free(before_blob);
    const tail_before = fx.logic.logs[0].status.tail;

    const before = resources.nowRealtimeNs();
    const head = (try fx.frame.peekDueHead(0)).?;
    const after = resources.nowRealtimeNs();

    try std.testing.expectEqual(@as(u16, 1), head.compensator_id);
    try std.testing.expectEqual(@as(u128, 77), head.session_id);
    try std.testing.expect(head.now_ns >= before);
    try std.testing.expect(head.now_ns <= after);
    try std.testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    try std.testing.expectEqualSlices(u8, before_blob, (try fx.set.replay_queue.peek()).?);
    try std.testing.expect(!fx.logic.tickerGuarded(0, 77));
}

test "peekDueHead returns null for empty, future, and guarded heads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try std.testing.expect((try fx.frame.peekDueHead(0)) == null);

    try queueSession(&fx, "marker", 77, std.math.maxInt(u64));
    try std.testing.expect((try fx.frame.peekDueHead(0)) == null);

    // Replace the future head with a due one, then arm the ticker guard.
    const removed = (try fx.set.replay_queue.pop()).?;
    std.testing.allocator.free(removed);
    try queueSession(&fx, "marker", 77, 1);

    const log = &fx.logic.logs[0];
    const pos = log.status.tail;
    _ = log.pushSlot(0);
    fx.logic.ticker_last = .{ .position = pos, .session_id = 77 };
    try std.testing.expect(fx.logic.tickerGuarded(0, 77));
    try std.testing.expect((try fx.frame.peekDueHead(0)) == null);
}

test "peekDueHead keeps a missing compensator as an id-zero head" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try queueSession(&fx, "ghost", 77, 1);
    const head = (try fx.frame.peekDueHead(0)).?;
    try std.testing.expectEqual(@as(u16, 0), head.compensator_id);
    try std.testing.expectEqual(@as(u128, 77), head.session_id);
}

test "peekDueHead propagates corrupt queue input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const blob = replay_queue.testBlob(1, 77);
    try fx.set.replay_queue.push(&blob);
    try std.testing.expectError(error.CorruptInput, fx.frame.peekDueHead(0));
}

test "a failed ticker plan requests no address" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try queueSession(&fx, "marker", 77, 1);
    const log = &fx.logic.logs[0];
    while (log.canAccept()) _ = log.pushSlot(0);

    const free_before = fx.ctrl.cross_slots.freeCount();
    const pending_before = fx.frame.pool.?.pending_len;

    file.onWheelTick(&fx.frame);

    try std.testing.expectEqual(pending_before, fx.frame.pool.?.pending_len);
    try std.testing.expectEqual(free_before, fx.ctrl.cross_slots.freeCount());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    try std.testing.expectEqual(@as(?u64, 1), try fx.set.replay_queue.peekRetryTime());
}

test "a ticker pass with no due head requests no address" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const free_before = fx.ctrl.cross_slots.freeCount();
    const tail_before = fx.logic.logs[0].status.tail;

    try queueSession(&fx, "marker", 77, std.math.maxInt(u64));
    file.onWheelTick(&fx.frame);

    try std.testing.expectEqual(@as(usize, 0), fx.frame.pool.?.pending_len);
    try std.testing.expectEqual(free_before, fx.ctrl.cross_slots.freeCount());
    try std.testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);
}

test "a peek error requests no address" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const blob = replay_queue.testBlob(1, 77);
    try fx.set.replay_queue.push(&blob);
    const free_before = fx.ctrl.cross_slots.freeCount();

    file.onWheelTick(&fx.frame);

    try std.testing.expectEqual(@as(usize, 0), fx.frame.pool.?.pending_len);
    try std.testing.expectEqual(free_before, fx.ctrl.cross_slots.freeCount());
}

test "a free address delay is committed before the dial request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try queueSession(&fx, "marker", 77, 1);
    file.onWheelTick(&fx.frame);

    const pool = fx.frame.pool.?;
    try std.testing.expectEqual(@as(usize, 1), pool.pending_len);
    try std.testing.expectEqual(@as(u16, 1), pool.pending[0].compensator_id);
    try std.testing.expectEqual(@as(u8, 0), pool.pending[0].addr_idx);
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    try std.testing.expect((try fx.set.replay_queue.peekRetryTime()).? > resources.nowRealtimeNs());
}

test "a ticker closes a head whose compensator left the registry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try queueSession(&fx, "ghost", 77, 1);
    const tail_before = fx.logic.logs[0].status.tail;
    file.onWheelTick(&fx.frame);

    try std.testing.expect(fx.logic.logs[0].status.tail > tail_before);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
    try std.testing.expectEqual(@as(usize, 0), fx.frame.pool.?.pending_len);
}

/// Posts the already-filled cross-task `slot_idx` from `from_ring` to the
/// index's ring and returns the completion it produced. The dispatcher releases
/// the slot on read, exactly as the front and the elephant expect.
fn postCrossTask(ctrl: *resources.Controller, from_ring: u16, slot_idx: u32) !zigring.CQE {
    try ctrl.rings[from_ring].ring.pushMsgRingFd(
        ctrl.rings[1].ring.fd,
        messages.CrossTaskMessageIdx,
        slot_idx,
        .{},
    );
    const cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.CrossTaskCqeTimeout;
    try std.testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    return cqe;
}

test "the control arms and the snapshot tick take no completion slot" {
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
    // A stopped thread ends the tick pass after its counter: the counter is the
    // routing spy.
    frame.snap.serve = .stopped;

    // A tracked slot the reserved completions must not touch.
    const live = try ctrl.rings[1].slots.add(.{ .timeout = .{} });

    // The launch broadcast is a no-op for an index: it ignores the socket fd.
    file.stepCQE(&frame, .{ .user_data = messages.StartWorkIdx, .res = 0, .flags = 0 });
    // The wheel tick runs its sweeps; with no pool and no driver it finds
    // nothing to do.
    file.stepCQE(&frame, .{ .user_data = messages.WheelTickIdx, .res = 0, .flags = 0 });
    // The snapshot tick reaches the tick pass.
    file.stepCQE(&frame, .{ .user_data = messages.SnapshotTickIdx, .res = 0, .flags = 0 });

    try testing.expectEqual(@as(u32, 1), frame.snap.ticks);
    try testing.expect(ctrl.rings[1].slots.get(live) != null);
    try testing.expect(!frame.soft_draining);
    try testing.expect(!frame.stopping);
}

test "the in-flight tick CQE counts one tick per completion" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    try testing.expectEqual(@as(u64, 0), replica.frame.inflight_tick);
    file.stepCQE(&replica.frame, .{ .user_data = messages.InflightTickIdx, .res = 0, .flags = 0 });
    try testing.expectEqual(@as(u64, 1), replica.frame.inflight_tick);
    file.stepCQE(&replica.frame, .{ .user_data = messages.InflightTickIdx, .res = 0, .flags = 0 });
    try testing.expectEqual(@as(u64, 2), replica.frame.inflight_tick);
}

test "the in-flight tick does nothing without a driver" {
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
    try testing.expect(frame.logic == null);

    file.stepCQE(&frame, .{ .user_data = messages.InflightTickIdx, .res = 0, .flags = 0 });

    try testing.expectEqual(@as(u64, 0), frame.inflight_tick);
}

/// The `user_data` of the submission the ring queued last, read back from the
/// SQE array the tail names.
fn lastSQEUserData(ring: *zigring.Ring) u64 {
    const tail = ring.sq_tail.*;
    return ring.sq_entries[(tail -% 1) & ring.sq_mask].user_data;
}

test "the in-flight ticker is not armed in dev" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    // The driver is attached, but `dev` has no cluster to replicate to.
    try testing.expect(fx.frame.logic != null);
    try testing.expect(fx.frame.ctrl.cfg.cluster == null);

    const tail_before = fx.frame.ring.ring.sq_tail.*;
    file.armInflightTicker(&fx.frame);
    try testing.expectEqual(tail_before, fx.frame.ring.ring.sq_tail.*);
}

test "the in-flight ticker is not armed without a driver" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    // A cluster is configured, but nothing to expire.
    try testing.expect(replica.frame.ctrl.cfg.cluster != null);
    replica.frame.logic = null;

    const tail_before = replica.frame.ring.ring.sq_tail.*;
    file.armInflightTicker(&replica.frame);
    try testing.expectEqual(tail_before, replica.frame.ring.ring.sq_tail.*);
}

test "the in-flight ticker is armed once consensus is connected" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    try testing.expect(replica.frame.logic != null);
    try testing.expect(replica.frame.ctrl.cfg.cluster != null);

    const tail_before = replica.frame.ring.ring.sq_tail.*;
    file.armInflightTicker(&replica.frame);

    // One unlimited timeout SQE on the reserved index, with its own spec.
    try testing.expectEqual(tail_before +% 1, replica.frame.ring.ring.sq_tail.*);
    try testing.expectEqual(messages.InflightTickIdx, lastSQEUserData(&replica.frame.ring.ring));
    try testing.expectEqual(@as(i64, 0), replica.frame.ring.inflight_tick_spec.sec);
    try testing.expectEqual(@as(i64, 500 * std.time.ns_per_us), replica.frame.ring.inflight_tick_spec.nsec);
}

test "the in-flight tick expires a waiting position and ends the batch" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const logic = &replica.logic;
    const log = &logic.logs[0];

    // A `Nop` the type decides, then a mutating record whose quorum is still
    // out of reach: the second position stays `.none` and is what the tick
    // expires.
    const nop = try logic.onMutation(0, .nop);
    logic.commitMutation(nop.slice(), 1, 0);
    const create = try logic.onMutation(0, .{ .create = .{ .compensator = "marker", .payload = "x" } });
    logic.commitMutation(create.slice(), 1, 0);
    const target = log.statusAt(2);
    try testing.expectEqual(state.OpStatus.none, target.status);
    try testing.expectEqual(@as(u64, 0), target.placed_tick);

    // The handler counts first: a position placed at `N` is rejected only by
    // the tick after `N + limit`.
    replica.frame.inflight_tick = replica.cfg.inflight_timeout_ticks;
    file.stepCQE(&replica.frame, .{ .user_data = messages.InflightTickIdx, .res = 0, .flags = 0 });

    // The slot may already have been covered by the carrier this batch wrote,
    // so the captured pointer is what still names the rejected position.
    try testing.expectEqual(state.OpStatus.rejected, target.status);
    try testing.expectEqual(@as(u64, 1), log.counters.rejected_by_timeout);
    // `finishBatch` ran: the depth-one queue applied past the rejected
    // position and a successor `Nop` followed it.
    try testing.expect(log.applied_head >= 2);
    try testing.expect(log.status.tail > 3);
    try testing.expect(replica.frame.wheel_due);
}

test "the in-flight tick refuses the client op and the replica takes the bit zero" {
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

    // A client connection needs the author's fixed-file table, which a plain
    // replication fixture does not otherwise use.
    try author.ctrl.registerClientFiles(&author.ctrl.rings[1]);
    defer author.ctrl.unregisterClientFiles(&author.ctrl.rings[1]);
    const client = try socketPair();
    defer _ = std.os.linux.close(client[1]);
    var own = author.ctrl.adoptSocket(client[0]);
    file.installClientConn(&author.frame, &own, 1, null, 4, 1800);

    const pool = author.frame.pool.?;
    var conn_slot: u16 = 0;
    while (conn_slot < pool.conns.len) : (conn_slot += 1) {
        if (pool.at(conn_slot).?.live) break;
    }
    try testing.expect(conn_slot < pool.conns.len);

    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    const etime = -@as(i32, @backingInt(std.os.linux.E.TIME));

    // The client's create is recorded under the tick the thread has already
    // counted; its successor `Nop` is decided by its type.
    author.frame.inflight_tick = 5;
    file.recordClientOp(&author.frame, pool, conn_slot, .{
        .op = .create,
        .args = .{ .create = .{ .correlation_id = 21, .compensator = "marker", .payload = "hello" } },
    });

    const log = &author.logic.logs[0];
    try testing.expectEqual(@as(u64, 3), log.status.tail);
    const target = log.statusAt(1);
    try testing.expectEqual(state.OpStatus.none, target.status);
    try testing.expectEqual(@as(u64, 5), target.placed_tick);
    try testing.expectEqual(state.OpStatus.committed, log.statusAt(2).status);
    try testing.expectEqual(@as(u64, 1), log.counters.positions_awaiting_quorum);

    var record: [cluster_transport.FRAME_CAP]u8 = undefined;
    var successor: [cluster_transport.FRAME_CAP]u8 = undefined;
    try testing.expect(file.pumpSends(&author.frame, to_replica, deadline));
    const record_len = try file.readFrame(outward[1], &record);
    const successor_len = try file.readFrame(outward[1], &successor);

    // The replica places both, but its vote never reaches the author, so the
    // position stays in flight there.
    try to_author.reorder.push(0, record[0..record_len]);
    file.drainFrames(&replica.frame, to_author);
    try to_author.reorder.push(1, successor[0..successor_len]);
    file.drainFrames(&replica.frame, to_author);

    const replica_log = &replica.logic.logs[0];
    const replica_target = replica_log.statusAt(1);
    try testing.expectEqual(state.OpStatus.none, replica_target.status);
    try testing.expectEqual(@as(u64, 0), replica_target.placed_tick);

    // A replica never expires the author's log by its own count: only the
    // author's envelope can decide a foreign position.
    replica.frame.inflight_tick = 1000;
    file.stepCQE(&replica.frame, .{ .user_data = messages.InflightTickIdx, .res = etime, .flags = 0 });
    try testing.expectEqual(state.OpStatus.none, replica_target.status);
    try testing.expectEqual(@as(u64, 0), replica_log.counters.rejected_by_timeout);

    // One tick past the limit the author rejects its own waiting position.
    author.frame.inflight_tick = 5 + author.cfg.inflight_timeout_ticks;
    file.stepCQE(&author.frame, .{ .user_data = messages.InflightTickIdx, .res = etime, .flags = 0 });

    try testing.expectEqual(state.OpStatus.rejected, target.status);
    try testing.expectEqual(@as(u64, 1), log.counters.rejected_by_timeout);
    // `positions_awaiting_quorum` counts placements and never shrinks.
    try testing.expectEqual(@as(u64, 1), log.counters.positions_awaiting_quorum);
    // The batch applied the refused record and wrote its carrier.
    try testing.expectEqual(@as(u64, 2), log.applied_head);
    try testing.expectEqual(@as(usize, 0), author.frame.data_sets[0].sessions.count());

    // The client hears the refusal on the operation it recorded.
    try testing.expect(file.pumpSends(&author.frame, to_replica, deadline));
    var body: [client_protocol.FRAME_CAP]u8 = undefined;
    const answer_len = try file.readAnswer(client[1], &body, deadline);
    const answer = try client_protocol.decode(body[0..answer_len]);
    try testing.expectEqual(client_protocol.Op.commit_create, answer.op);
    try testing.expectEqual(client_protocol.Code.consensus_refused, answer.args.commit_create.err.?.known().?);
    try testing.expectEqual(@as(u64, 21), answer.args.commit_create.correlation_id);

    // The carrier the batch wrote carries bit zero for the rejected position,
    // so the replica applies the same refusal without deciding anything.
    var carrier: [cluster_transport.FRAME_CAP]u8 = undefined;
    const carrier_len = try file.readFrame(outward[1], &carrier);
    try testing.expectEqual(cluster_transport.OP_NOP, carrier[21]);
    try to_author.reorder.push(2, carrier[0..carrier_len]);
    file.drainFrames(&replica.frame, to_author);

    try testing.expectEqual(state.OpStatus.rejected, replica_target.status);
    try testing.expectEqual(@as(u64, 0), replica_log.counters.rejected_by_timeout);
    try testing.expectEqual(@as(usize, 0), replica.frame.data_sets[0].sessions.count());
}

test "an unknown shutdown demand is only a log line" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fixture: file.DemandFixture = .{};
    try fixture.init(dir);
    defer fixture.deinit();

    // `MSG_RING` hands the sender's `msg_result` over verbatim: a value the
    // vocabulary does not know is a line in the log, not a stop. The demand
    // still travels the ordinary dispatch: `DemandFixture.demand` posts it and
    // steps the completion.
    try fixture.demand(7);
    try testing.expect(!fixture.frame.soft_draining);
    try testing.expect(!fixture.frame.stopping);
}

test "an ignored completion retires its slot unless the index is reserved" {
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

    // A standalone timeout projects to `.ignored`: its slot is a real one and
    // the common retirement takes it, exactly as the old `.timeout` row did.
    const timeout = try ctrl.rings[1].slots.add(.{ .timeout = .{} });
    file.stepCQE(&frame, .{ .user_data = timeout, .res = 0, .flags = 0 });
    try testing.expect(ctrl.rings[1].slots.get(timeout) == null);

    // A reserved index projects to `.ignored` too, but a slot at that index
    // would belong to another owner: a live tracked slot survives it.
    const live = try ctrl.rings[1].slots.add(.{ .timeout = .{} });
    file.stepCQE(&frame, .{ .user_data = messages.InitializedIdx, .res = 0, .flags = 0 });
    try testing.expect(ctrl.rings[1].slots.get(live) != null);
    ctrl.rings[1].slots.del(live);
}

test "a rejection retires its slot only when the completion is final" {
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
    const canceled = -@as(i32, @intCast(@backingInt(std.os.linux.E.CANCELED)));

    // A still-armed repeating operation keeps its slot: the next tick owns it.
    const ticker = try ctrl.rings[1].slots.add(.{ .timeout = .{} });
    file.stepCQE(&frame, .{ .user_data = ticker, .res = canceled, .flags = 2 });
    try testing.expect(ctrl.rings[1].slots.get(ticker) != null);

    // The final rejection retires it, and the `.timeout` context makes the
    // reaction a no-op: the slot is already gone when the reject branch runs.
    file.stepCQE(&frame, .{ .user_data = ticker, .res = canceled, .flags = 0 });
    try testing.expect(ctrl.rings[1].slots.get(ticker) == null);

    // A reserved index with a negative `res` owns no slot at all: the old path
    // panicked on the cast, this one is a silent no-op.
    const live = try ctrl.rings[1].slots.add(.{ .timeout = .{} });
    file.stepCQE(&frame, .{ .user_data = messages.CrossTaskMessageIdx, .res = canceled, .flags = 0 });
    try testing.expect(ctrl.rings[1].slots.get(live) != null);
    ctrl.rings[1].slots.del(live);
}

test "a missing link entry leaves no completion slot busy" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();

    // No entry for host 1 was ever promoted, so the leaf cannot run. The slot
    // is the dispatcher's to retire before the leaf, so nothing stays busy.
    try testing.expect(f.ctrl.link_tables[0].get(1) == null);
    const task = try f.ctrl.rings[1].slots.add(.{ .greet_send = .{ .host_idx = 1, .epoch = 0 } });
    file.stepCQE(&f.frame, .{
        .user_data = task,
        .res = @intCast(cluster_transport.GREET_LEN),
        .flags = 0,
    });
    try testing.expect(f.ctrl.rings[1].slots.get(task) == null);
}

test "a compensation hand-over frees its cross slot before the pool takes the number" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const pool = fx.frame.pool.?;
    // The dial this index asked for: the reply names the same address.
    pool.notePending(1, 2);

    const fds = try socketPair();
    fx.peers[fx.peers_len] = fx.ctrl.adoptSocket(fds[1]);
    fx.peers_len += 1;
    var front = fx.ctrl.adoptSocket(fds[0]);

    const full = fx.ctrl.cross_slots.freeCount();
    const slot_idx = try fx.ctrl.cross_slots.acquire();
    fx.ctrl.cross_slots.at(slot_idx).* = .{ .CompensationLink = .{
        .fd = fx.ctrl.borrowSocket(&front),
        .index_idx = 0,
        .compensator_id = 1,
        .ping_timeout_s = 4,
        .pulse_refresh_ms = 1800,
    } };
    // The post is the ownership transfer: the front keeps nothing.
    fx.ctrl.disownSocket(&front);

    file.stepCQE(&fx.frame, try postCrossTask(&fx.ctrl, 0, slot_idx));

    // Released by the dispatcher before the leaf: the payload survived the
    // release and the address it named was claimed by the new connection.
    try testing.expectEqual(full, fx.ctrl.cross_slots.freeCount());
    try testing.expectEqual(@as(usize, 0), pool.pending_len);
    const slot = installedSlot(&fx);
    try testing.expectEqual(@as(?u8, 2), pool.at(slot).?.addr_idx);
    try testing.expectEqual(@as(?u16, slot), pool.findKey(1, 2));
}

test "a failed compensation hand-over frees its cross slot" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const pool = fx.frame.pool.?;
    pool.notePending(1, 2);

    const full = fx.ctrl.cross_slots.freeCount();
    const slot_idx = try fx.ctrl.cross_slots.acquire();
    fx.ctrl.cross_slots.at(slot_idx).* = .{ .CompensationLinkFailed = .{
        .index_idx = 0,
        .compensator_id = 1,
        .addr_idx = 2,
    } };

    file.stepCQE(&fx.frame, try postCrossTask(&fx.ctrl, 0, slot_idx));

    // The slot is the dispatcher's to release, and the leaf's only effect is
    // dropping the address: no connection was claimed.
    try testing.expectEqual(full, fx.ctrl.cross_slots.freeCount());
    try testing.expectEqual(@as(usize, 0), pool.pending_len);
    try testing.expectEqual(@as(usize, 4), pool.free_len);
}

test "a peer link hand-over frees its cross slot before the greeting is armed" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: file.LinkFixture = undefined;
    try f.init(dir);
    defer f.deinit();
    // The fixture owns one ring; the hand-over is posted from another, as the
    // front posts it.
    try f.ctrl.initRing(0, 1);
    defer f.ctrl.rings[0].deinit();

    const fds = try socketPair();
    defer _ = std.os.linux.close(fds[1]);

    const full = f.ctrl.cross_slots.freeCount();
    const slot_idx = try f.ctrl.cross_slots.acquire();
    f.ctrl.cross_slots.at(slot_idx).* = .{ .PeerLink = .{
        .fd = fds[0],
        .host_idx = 1,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    } };

    file.stepCQE(&f.frame, try postCrossTask(&f.ctrl, 0, slot_idx));

    // Released before the leaf; the payload survived the release, so the link
    // entry the leaf adopted names the greeting it armed.
    try testing.expectEqual(full, f.ctrl.cross_slots.freeCount());
    const entry = f.ctrl.link_tables[0].get(1) orelse return error.MissingLinkEntry;
    try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
    try testing.expect(entry.greeting_task != null);
}

test "the snapshot reply's cross slot is free before the reply leaf runs" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2, .registry_keep = 8 });
    // One cross-task slot only: the reply's own. The reply leaf re-dispatches
    // the `SnapshotDump` task to the elephant through the same pool, so that
    // acquire can only succeed once the dispatcher has released the reply's
    // slot.
    cfg.cross_task_slots = 1;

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

    // The pair writer the reply's pass chains the new file from.
    _ = try openPairWriter(&ctrl, 0, 0, 0x100);

    const k = try ctrl.snapshot_slots.acquire();
    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    defer file.dropTestJob(&ctrl, job);
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    frame.snap.procedure = job;

    // The elephant's create reply: a descriptor for the procedure's new file.
    const fd = try createWalFile(job.wal_path);
    const slot_idx = try ctrl.cross_slots.acquire();
    ctrl.cross_slots.at(slot_idx).* = .{ .SnapshotFd = .{ .fd = fd } };

    // The elephant replies from its own ring.
    file.stepCQE(&frame, try postCrossTask(&ctrl, 2, slot_idx));

    // The leaf ran and reached the same one-slot pool: the dump task is on the
    // elephant's ring. With the reply's slot still held, the leaf's dispatch
    // would have found no slot and the completion below would never exist.
    const dump_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, dump_cqe.taskIdx());
    const dump_slot: u32 = @intCast(dump_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(dump_slot).SnapshotDump.job);
    ctrl.cross_slots.release(dump_slot);

    file.dropWindow(&frame);
}

// ============================================================================
// The WAL bridge (§4.3)
// ============================================================================

/// A WAL file of framed records, opened for reading with no battery behind it.
///
/// Sixteen records of `record_len` bytes fill one block's content exactly, so
/// eighteen of them leave the walk a second block to arm: what a `file_read`
/// completion needs to step.
const WalReadFixture = struct {
    path: [:0]u8,
    fd: posix.fd_t,
    reader: wal.WalReadFile,

    /// `framedLen(op_len) == record_len`: 16 state bytes + 3 length bytes.
    const op_len: usize = 65517;
    const record_len: usize = 65536;
    const records: usize = 18;
    const tag: u128 = 0x4200;

    fn init(self: *WalReadFixture, dir: []const u8, wal_cfg: config.Wal) !void {
        const testing = std.testing;
        // The geometry the walk depends on: sixteen records fill one block.
        std.debug.assert(wal.framedLen(op_len) == record_len);
        std.debug.assert(16 * record_len == wal.BLOCK);

        const bytes = try testing.allocator.alloc(u8, records * record_len);
        defer testing.allocator.free(bytes);

        const op = try testing.allocator.alloc(u8, op_len);
        defer testing.allocator.free(op);
        @memset(op, 0x42);

        for (0..records) |i| {
            const framed = try wal.encodeRecord(testing.allocator, tag + 1 + i, op);
            defer testing.allocator.free(framed);
            std.debug.assert(framed.len == record_len);
            @memcpy(bytes[i * record_len ..][0..record_len], framed);
        }

        self.path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/read.wal", .{dir}, 0);
        errdefer testing.allocator.free(self.path);
        try writeFileBytes(self.path, bytes);

        const raw = std.os.linux.open(self.path, .{ .ACCMODE = .RDONLY }, 0);
        const errno = std.os.linux.errno(raw);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        self.fd = @intCast(raw);
        // No battery: the merged stream is the file's bytes alone.
        self.reader = wal.WalReadFile.init(self.fd, wal_cfg, null, 0, 0, tag);
    }

    fn deinit(self: *WalReadFixture) void {
        _ = std.os.linux.close(self.fd);
        std.testing.allocator.free(self.path);
    }
};

test "a WAL flush completion through the view advances the window" {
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

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    // A live window: both sides flush through the index's own ring, so each
    // holds a real `.wal_flush` slot to complete.
    const old = try openPairWriter(&ctrl, 0, 0, 0x4100);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x4100, 0x4100);

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    frame.snap.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    defer {
        file.dropWindow(&frame);
        ctrl.snapshot_slots.release(k);
    }

    // One event: both sides have a flush in flight.
    var op: [1006]u8 = undefined;
    @memset(&op, 0x41);
    try frame.snap.window.?.write(frame.host(), 0x4101, &op);
    try testing.expect(old.flush_in_flight and new.flush_in_flight);

    // The old side's completion lands: its queue advances, but the event is not
    // durable yet because the new side has not covered it.
    const old_task = walFlushTask(&frame.ring.slots, old) orelse return error.MissingFlushSlot;
    const old_wrote = @as(u64, old.inflight_count) * @as(u64, old.lba);
    file.stepCQE(&frame, .{ .user_data = old_task, .res = @intCast(old_wrote), .flags = 0 });
    try testing.expectEqual(@as(u64, 1), old.flushed_upto);
    try testing.expect(!old.flush_in_flight);
    try testing.expectEqual(@as(usize, 1), frame.snap.window.?.pending.items.len);
    try testing.expect(frame.ring.slots.get(old_task) == null);

    // The new side's completion then delivers the event: that is `onFlush`
    // reading both frontiers.
    const new_task = walFlushTask(&frame.ring.slots, new) orelse return error.MissingFlushSlot;
    const new_wrote = @as(u64, new.inflight_count) * @as(u64, new.lba);
    file.stepCQE(&frame, .{ .user_data = new_task, .res = @intCast(new_wrote), .flags = 0 });
    try testing.expectEqual(@as(u64, 1), new.flushed_upto);
    try testing.expectEqual(@as(usize, 0), frame.snap.window.?.pending.items.len);
    try testing.expect(frame.snap.window.?.quiet());
    try testing.expectEqual(snapshot.Serve.serving, frame.snap.serve);
    try testing.expect(frame.ring.slots.get(new_task) == null);
}

test "a WAL flush fault through the view stops the thread" {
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

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const writer = try openPairWriter(&ctrl, 0, 0, 0x4300);

    var frame = file.testFrame(&ctrl, 1, logger, &sets);

    // Two 494-byte ops frame to one 1024-byte buffer, so the second fills it and
    // the flush leaves.
    var op: [file.e2e_op_len]u8 = undefined;
    @memset(&op, 0x43);
    try writer.write(0x4301, 0x4300, &op);
    try writer.write(0x4302, 0x4301, &op);
    file.pumpWalFlush(&frame, writer);
    try testing.expect(writer.flush_in_flight);
    const task_idx = walFlushTask(&frame.ring.slots, writer) orelse return error.MissingFlushSlot;

    // A refused flush: the errno reaches `onFlushDone`, which stops the writer,
    // and `onWriterFault` stops the thread with it.
    const errno: i32 = @intCast(@backingInt(std.os.linux.E.IO));
    file.stepCQE(&frame, .{ .user_data = task_idx, .res = -errno, .flags = 0 });

    try testing.expect(writer.faulted);
    try testing.expect(!writer.flush_in_flight);
    try testing.expectEqual(@as(u64, 0), writer.flushed_upto);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);
    try testing.expect(frame.ring.slots.get(task_idx) == null);
}

test "a WAL read completion through the view lands a block and arms the next" {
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

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    var read: WalReadFixture = undefined;
    try read.init(dir, cfg.wal);
    defer read.deinit();

    var frame = file.testFrame(&ctrl, 1, logger, &sets);

    const process = try read.reader.beginRead(testing.allocator, .read_all);
    defer read.reader.endRead(testing.allocator, process);

    // The first block the walk asks for, loaded the way the device would load
    // it: the completion carries only the count.
    const request = (try process.advance()) orelse return error.NoBlockArmed;
    try testing.expectEqual(@as(u64, 0), request.offset);
    try testing.expectEqual(wal.BLOCK, request.dst.len);
    try res_handle.readFully(read.fd, request.dst, request.offset);

    const task_idx = try frame.ring.slots.add(.{ .file_read = .{
        .file_process = process,
        .offset = request.offset,
        .buf = request.dst,
    } });
    file.stepCQE(&frame, .{ .user_data = task_idx, .res = @intCast(request.dst.len), .flags = 0 });

    // The block landed, was drained, and the next one armed on the index the
    // dispatcher retired.
    try testing.expectEqual(process.parse_limit, process.parse_pos);
    try testing.expectEqual(@as(u64, 1), process.block);
    const armed = frame.ring.slots.get(task_idx) orelse return error.NextBlockMissing;
    try testing.expectEqual(slots.TaskCtx.file_read, std.meta.activeTag(armed));
    try testing.expectEqual(wal.BLOCK, armed.file_read.offset);
    try testing.expectEqual(@as(usize, 2 * 65536), armed.file_read.buf.len);

    // That arm is a real read on the ring: its own completion ends the walk.
    const next = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.WalReadCqeTimeout;
    try testing.expectEqual(task_idx, next.taskIdx());
    file.stepCQE(&frame, next);

    try testing.expect(process.done);
    try testing.expectEqual(@as(u64, 2), process.block);
    try testing.expect(frame.ring.slots.get(task_idx) == null);
}

test "a WAL read fault through the view stops the thread" {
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

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    var read: WalReadFixture = undefined;
    try read.init(dir, cfg.wal);
    defer read.deinit();

    var frame = file.testFrame(&ctrl, 1, logger, &sets);

    const process = try read.reader.beginRead(testing.allocator, .read_all);
    defer read.reader.endRead(testing.allocator, process);

    // The slot a block read holds; a refused completion retires it and stops
    // the walk before a block is stepped.
    var block: [1024]u8 = undefined;
    const task_idx = try frame.ring.slots.add(.{ .file_read = .{
        .file_process = process,
        .offset = 0,
        .buf = &block,
    } });

    const errno: i32 = @intCast(@backingInt(std.os.linux.E.IO));
    file.stepCQE(&frame, .{ .user_data = task_idx, .res = -errno, .flags = 0 });

    try testing.expect(!process.done);
    try testing.expectEqual(@as(usize, 0), process.parse_pos);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);
    try testing.expect(frame.ring.slots.get(task_idx) == null);
}

test "consecutive WAL completions never alias a slot" {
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

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);

    const writer = try openPairWriter(&ctrl, 0, 0, 0x4400);

    var frame = file.testFrame(&ctrl, 1, logger, &sets);

    // Four ops fill two buffers: the first flush leaves while the second buffer
    // waits filled, so the first completion arms the second flush.
    var op: [file.e2e_op_len]u8 = undefined;
    @memset(&op, 0x44);
    try writer.write(0x4401, 0x4400, &op);
    try writer.write(0x4402, 0x4401, &op);
    file.pumpWalFlush(&frame, writer);
    try writer.write(0x4403, 0x4402, &op);
    try writer.write(0x4404, 0x4403, &op);

    const first_task = walFlushTask(&frame.ring.slots, writer) orelse return error.MissingFlushSlot;
    const first_wrote = @as(u64, writer.inflight_count) * @as(u64, writer.lba);
    file.stepCQE(&frame, .{ .user_data = first_task, .res = @intCast(first_wrote), .flags = 0 });

    // The completion retired its slot once and the writer re-armed on it, so
    // the table is whole; but a second `del` would also have left the index on
    // the free list, and these two probes would then receive it while a live
    // flush still owns it.
    try testing.expect(writer.flush_in_flight);
    try testing.expectEqual(first_task, walFlushTask(&frame.ring.slots, writer).?);
    var probes: [2]u64 = undefined;
    for (&probes) |*probe| probe.* = try frame.ring.slots.add(.idle);
    try testing.expect(probes[0] != probes[1]);
    for (probes) |probe| {
        try testing.expect(probe != first_task);
        frame.ring.slots.del(probe);
    }

    // The second flush completes on the same index: freed exactly once, it is
    // the next index the table hands out.
    const second_task = walFlushTask(&frame.ring.slots, writer) orelse return error.MissingFlushSlot;
    const second_wrote = @as(u64, writer.inflight_count) * @as(u64, writer.lba);
    file.stepCQE(&frame, .{ .user_data = second_task, .res = @intCast(second_wrote), .flags = 0 });

    try testing.expect(!writer.flush_in_flight);
    try testing.expectEqual(@as(u64, 2), writer.flushed_upto);
    const back = try frame.ring.slots.add(.idle);
    defer frame.ring.slots.del(back);
    try testing.expectEqual(second_task, back);
    const other = try frame.ring.slots.add(.idle);
    frame.ring.slots.del(other);
    try testing.expect(other != second_task);
}

test "closing a pooled compensator connection repeats its active session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, 0);
    try std.testing.expect(fx.frame.pool.?.findKey(1, 0) != null);
    const session_id = try createSession(&fx, deadline, "pooled");
    const before = resources.nowRealtimeNs();

    try sendOp(&fx, .close_conn, .close_conn);
    driveIndex(&fx, deadline);
    const after = resources.nowRealtimeNs();

    try std.testing.expect(fx.set.sessions.get(session_id) == null);
    try expectQueuedRepeat(&fx, session_id, 0, before, after);
}

test "teardown at stop places no repeat records" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const session_id = try createSession(&fx, deadline, "teardown");
    const tail_before = fx.logic.logs[0].status.tail;

    fx.frame.stopping = true;
    file.teardownLinks(&fx.frame);
    driveIndex(&fx, deadline);

    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
    try std.testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);
}

test "a connection break queues at most one repeat per pass" {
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
    _ = try createSession(&fx, deadline, "one");
    _ = try createSession(&fx, deadline, "two");

    try sendOp(&fx, .close_conn, .close_conn);
    try pumpUntilConnClosed(&fx, slot, deadline);
    try std.testing.expectEqual(@as(usize, 2), fx.set.sessions.count());

    file.drainClientConns(&fx.frame);
    try std.testing.expectEqual(@as(usize, 1), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());

    file.drainClientConns(&fx.frame);
    try std.testing.expectEqual(@as(usize, 0), fx.set.sessions.count());
    try std.testing.expectEqual(@as(usize, 2), fx.set.replay_queue.count());
}

test "a backpressured broken-owner repeat keeps the owner for the next pass" {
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
    const slot = installedSlot(&fx);
    const generation = pool.at(slot).?.generation;
    const session_id = try createSession(&fx, deadline, "busy");
    const session = fx.set.sessions.get(session_id).?;

    const log = &fx.logic.logs[0];
    while (log.canAccept()) _ = log.pushSlot(0);
    const tail_before = log.status.tail;

    try sendOp(&fx, .close_conn, .close_conn);
    try pumpUntilConnClosed(&fx, slot, deadline);
    file.drainClientConns(&fx.frame);

    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(slot, session.owner_conn_idx);
    try std.testing.expectEqual(generation, session.owner_generation);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
    try std.testing.expectEqual(tail_before, log.status.tail);

    log.status.head = log.status.tail;
    log.ring.head = log.ring.tail;
    const before = resources.nowRealtimeNs();
    file.drainClientConns(&fx.frame);
    const after = resources.nowRealtimeNs();

    try std.testing.expect(fx.set.sessions.get(session_id) == null);
    try expectQueuedRepeat(&fx, session_id, 0, before, after);
}

test "a live delivery is the only transition source on a broken connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.initWith(try file.testConfigLongAck(dir));
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    const pool = fx.frame.pool.?;

    try fx.install(1, null);
    const slot = installedSlot(&fx);
    const session_id = try createSession(&fx, deadline, "delivering");
    const session = fx.set.sessions.get(session_id).?;
    session.data.retry_count = 2;
    session.delivery_started = true;

    const delivery = pool.addDelivery(session_id) orelse return error.DeliveryListFull;
    delivery.started = true;

    try sendOp(&fx, .close_conn, .close_conn);
    try pumpUntilConnClosed(&fx, slot, deadline);

    // The pending attempt moves to failed in this pass; the owner scan sees a
    // live delivery and leaves the transition to `deliverySettle`.
    const tail_before = fx.logic.logs[0].status.tail;
    file.drainClientConns(&fx.frame);
    try std.testing.expect(fx.set.sessions.get(session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());
    try std.testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);
    try std.testing.expectEqual(resources.Delivery.Stage.failed, pool.findDelivery(session_id).?.stage);

    // The next pass settles it with attempted = true: the retry count grows,
    // which the owner scan's repeat would not have done.
    const before = resources.nowRealtimeNs();
    file.drainClientConns(&fx.frame);
    const after = resources.nowRealtimeNs();
    try std.testing.expect(pool.findDelivery(session_id) == null);
    try std.testing.expect(fx.set.sessions.get(session_id) == null);
    try expectQueuedRepeat(&fx, session_id, 3, before, after);
}

test "a snapshot session without an owner is not scanned on a connection break" {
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
    const session_id = try createSession(&fx, deadline, "snap");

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

    // The restore carries the session without any connection binding.
    const restored = loaded.st.sessions.get(session_id) orelse return error.MissingSession;
    try std.testing.expectEqual(state.Session.no_owner, restored.owner_conn_idx);
    try std.testing.expectEqual(@as(u32, 0), restored.owner_generation);

    try sendOp(&fx, .close_conn, .close_conn);
    try pumpUntilConnClosed(&fx, slot, deadline);
    const tail_before = cold.logs[0].status.tail;
    file.drainClientConns(&frame);

    try std.testing.expect(loaded.st.sessions.get(session_id) != null);
    try std.testing.expectEqual(@as(usize, 0), loaded.st.replay_queue.count());
    try std.testing.expectEqual(tail_before, cold.logs[0].status.tail);
}

const survivor_peers_0 = [_][]const u8{ "", "127.0.0.1", "127.0.0.1" };
const survivor_peers_1 = [_][]const u8{ "127.0.0.1", "", "127.0.0.1" };
const survivor_peers_2 = [_][]const u8{ "127.0.0.1", "127.0.0.1", "" };

fn survivorPeers(own: u16) []const []const u8 {
    return switch (own) {
        0 => &survivor_peers_0,
        1 => &survivor_peers_1,
        else => &survivor_peers_2,
    };
}

/// A three-host index fixture with the consensus driver wired, for the
/// production silence-sweep and wheel-tick survivor paths.
const SurvivorFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    consensus: resources.Controller.Consensus = undefined,
    logger: *resources.LoggerStuff = undefined,
    sets: [3]state.IndexState = undefined,
    pointers: [3]*state.IndexState = undefined,
    logic: consensus_driver.IndexLogic = undefined,
    frame: file.Frame = undefined,
    peer_fds: [3]posix.fd_t = .{ -1, -1, -1 },

    fn init(self: *SurvivorFixture, dir: []const u8, own: u16, index_idx: u16, indexes: u16) !void {
        self.cfg = try file.testConfig(dir, 3, 0, .{});
        self.cfg.indexes = indexes;
        self.cfg.host_index = own;
        self.cfg.cluster = .{
            .peer_port = 0,
            .peers = survivorPeers(own),
        };

        try self.ctrl.init(std.testing.allocator, &self.cfg);
        try self.ctrl.initRing(1, 1);
        self.logger = try self.ctrl.getLogger(1);
        for (&self.sets, 0..) |*st, idx| {
            try self.ctrl.initIndexState(st);
            self.pointers[idx] = st;
        }
        self.consensus = try self.ctrl.initConsensus(3, self.cfg.ring_ops_exponent);
        self.logic = consensus_driver.IndexLogic.init(&self.ctrl, &self.consensus, &self.pointers, index_idx);
        self.logic.lifecycle = consensus_driver.LifecycleEmitter.init(self.logger, 1, index_idx);
        self.frame = file.testFrame(&self.ctrl, 1, self.logger, &self.sets);
        self.frame.index_idx = index_idx;
        self.frame.logs = self.consensus.logs;
        self.frame.logic = &self.logic;
        self.ctrl.setAccepting(index_idx, true);
    }

    fn deinit(self: *SurvivorFixture) void {
        for (self.peer_fds) |fd| {
            if (fd >= 0) _ = std.os.linux.close(fd);
        }
        self.frame.deinitCatchUp();
        self.logic.deinitIsolation();
        self.ctrl.deinitConsensus(&self.consensus);
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        file.dropTestLogger(&self.ctrl, self.logger);
        self.ctrl.rings[1].deinit();
        self.ctrl.deinit();
    }

    fn table(self: *SurvivorFixture) *resources.LinkTable {
        return &self.ctrl.link_tables[self.frame.index_idx];
    }

    /// Installs an established healthy link backed by a live socket pair so
    /// a published record has a real destination.
    fn attachHealthy(self: *SurvivorFixture, host: u8, up_at_ns: u64) !*cluster_transport.LinkEntry {
        const fds = try socketPair();
        self.peer_fds[host] = fds[1];
        const entry = try self.table().acquire(host, self.frame.index_idx);
        entry.fd = res_handle.adopt(fds[0]);
        entry.state = .up;
        entry.markUp(up_at_ns);
        return entry;
    }

    /// Installs an established link that failed at `failure_at_ns` and has
    /// not reached the silence threshold until `failure_at_ns + window`.
    fn attachFailed(self: *SurvivorFixture, host: u8, failure_at_ns: u64) !*cluster_transport.LinkEntry {
        const entry = try self.table().acquire(host, self.frame.index_idx);
        entry.state = .up;
        entry.markUp(0);
        entry.markFailed(failure_at_ns);
        entry.state = .none;
        return entry;
    }

    /// Installs a link that has never reached `.up` (a cold-start dial).
    fn attachNeverUp(self: *SurvivorFixture, host: u8) !*cluster_transport.LinkEntry {
        const entry = try self.table().acquire(host, self.frame.index_idx);
        entry.state = .greeting;
        return entry;
    }

    fn place(
        self: *SurvivorFixture,
        host: u8,
        op: consensus_driver.LogOp,
        slice: u128,
        status: state.OpStatus,
    ) !void {
        const log = &self.logic.logs[host];
        const pushed = log.pushSlot(0);
        pushed.slot.status = status;
        if (status != .none) log.noteDecided(pushed.pos);

        const entry = log.entry(pushed.pos);
        const buffer = try self.ctrl.allocOpBuffer(&self.consensus);
        var w = binary.Writer.init(buffer);
        try consensus_driver.encodeLogBody(&w, op, null);
        entry.* = .{ .slice = slice, .body = buffer[0..w.pos], .kind = consensus_driver.tagOf(op) };
    }

    fn apply(self: *SurvivorFixture, host: u8, op: consensus_driver.LogOp, slice: u128) !void {
        try self.place(host, op, slice, .committed);
        try self.place(host, .nop, slice + 1, .committed);
        _ = try self.logic.onBatchEnd(host);
    }

    fn pumpSends(self: *SurvivorFixture) !void {
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        for (self.table().entries) |maybe| {
            const entry = maybe orelse continue;
            if (entry.state != .up) continue;
            if (!file.pumpSends(&self.frame, entry, deadline)) return error.SendTimeout;
        }
    }
};

fn isolateRecordOf(entry: *const state.OpEntry) !consensus_driver.Isolate {
    var r = binary.Reader.init(entry.body);
    const decoded = try consensus_driver.decodeLogBody(&r, &.{});
    return switch (decoded.op) {
        .isolate => |record| record,
        else => error.ExpectedIsolate,
    };
}

test "silence sweep writes one isolate from the lowest survivor with quorum" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    const healthy = try f.attachHealthy(1, now);
    _ = try f.attachFailed(2, now - window_ns);

    file.sweepLinkSilence(&f.frame, now);

    try std.testing.expectEqual(cluster_transport.LinkState.up, healthy.state);
    try std.testing.expectEqual(@as(u64, 2), f.logic.logs[0].status.tail);
    const entry = f.logic.logs[0].entry(1);
    try std.testing.expectEqual(state.LogOpTag.isolate, entry.kind);
    const record = try isolateRecordOf(entry);
    try std.testing.expectEqual(@as(u8, 2), record.host_id);
    try std.testing.expectEqual(@as(u128, 0), record.lost_host_state_id);

    try std.testing.expectEqual(@as(usize, 1), f.logic.isolation.targets.items.len);
    const target = f.logic.isolation.targets.items[0];
    try std.testing.expectEqual(@as(u8, 2), target.lost_host);
    try std.testing.expectEqual(consensus_driver.SurvivorRole.initiator, target.role);
    try std.testing.expectEqual(@as(?u8, 0), target.elected_host);
    try std.testing.expectEqual(@as(?u128, 0), target.cutoff);
    try std.testing.expectEqual(@as(?u64, 1), target.isolate_position);

    // The next sweep sees the in-flight isolate and authors no duplicate.
    file.sweepLinkSilence(&f.frame, now + 1);
    try std.testing.expectEqual(@as(u64, 2), f.logic.logs[0].status.tail);
    try f.pumpSends();
}

test "a higher survivor observes the elected initiator without authoring" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 1, 0, 1);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    _ = try f.attachHealthy(0, now);
    _ = try f.attachFailed(2, now - window_ns);

    file.sweepLinkSilence(&f.frame, now);

    try std.testing.expectEqual(@as(u64, 1), f.logic.logs[1].status.tail);
    try std.testing.expectEqual(@as(usize, 1), f.logic.isolation.targets.items.len);
    const target = f.logic.isolation.targets.items[0];
    try std.testing.expectEqual(@as(u8, 2), target.lost_host);
    try std.testing.expectEqual(consensus_driver.SurvivorRole.observer, target.role);
    try std.testing.expectEqual(@as(?u8, 0), target.elected_host);
    try std.testing.expectEqual(@as(?u64, null), target.isolate_position);
}

test "silence sweep requires quorum before writing an isolate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    _ = try f.attachFailed(1, now - window_ns);
    _ = try f.attachFailed(2, now - window_ns);

    file.sweepLinkSilence(&f.frame, now);

    try std.testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);
    try std.testing.expectEqual(@as(usize, 2), f.logic.isolation.targets.items.len);
    for (f.logic.isolation.targets.items) |target| {
        try std.testing.expectEqual(consensus_driver.SurvivorRole.observer, target.role);
        try std.testing.expectEqual(@as(?u8, null), target.elected_host);
        try std.testing.expectEqual(@as(?u64, null), target.isolate_position);
    }
}

test "a never-established link is never a sweep target" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    const sweep_now = now + window_ns * 4;
    const cold = try f.attachNeverUp(1);
    _ = try f.attachHealthy(2, sweep_now);

    file.sweepLinkSilence(&f.frame, sweep_now);

    try std.testing.expect(!cold.ever_up);
    try std.testing.expect(!cold.silent);
    try std.testing.expectEqual(@as(usize, 0), f.logic.isolation.targets.items.len);
    try std.testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);
}

test "a reconnect before proposal cancels the pending target" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    _ = try f.attachNeverUp(1); // no quorum while peer 2 is silent
    const failed = try f.attachFailed(2, now - window_ns);

    file.sweepLinkSilence(&f.frame, now);
    try std.testing.expect(failed.silent);
    try std.testing.expectEqual(@as(usize, 1), f.logic.isolation.targets.items.len);
    try std.testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);

    failed.state = .up;
    failed.markUp(now + 1);
    file.sweepLinkSilence(&f.frame, now + 2);

    try std.testing.expect(!failed.silent);
    try std.testing.expectEqual(@as(usize, 0), f.logic.isolation.targets.items.len);
    try std.testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);
}

test "independent indices make independent sweep decisions" {
    var tmp0 = std.testing.tmpDir(.{});
    defer tmp0.cleanup();
    const dir0 = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp0.sub_path[0..]});
    defer std.testing.allocator.free(dir0);
    var tmp1 = std.testing.tmpDir(.{});
    defer tmp1.cleanup();
    const dir1 = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp1.sub_path[0..]});
    defer std.testing.allocator.free(dir1);

    var first: SurvivorFixture = undefined;
    try first.init(dir0, 0, 0, 2);
    defer first.deinit();
    var second: SurvivorFixture = undefined;
    try second.init(dir1, 0, 1, 2);
    defer second.deinit();

    const window_ns: u64 = @intCast(first.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    _ = try first.attachHealthy(1, now);
    _ = try first.attachFailed(2, now - window_ns);
    _ = try second.attachFailed(1, now - window_ns);
    _ = try second.attachHealthy(2, now);

    file.sweepLinkSilence(&first.frame, now);
    file.sweepLinkSilence(&second.frame, now);

    try std.testing.expectEqual(@as(u64, 2), first.logic.logs[0].status.tail);
    try std.testing.expectEqual(@as(u64, 2), second.logic.logs[0].status.tail);
    const first_record = try isolateRecordOf(first.logic.logs[0].entry(1));
    const second_record = try isolateRecordOf(second.logic.logs[0].entry(1));
    try std.testing.expectEqual(@as(u8, 2), first_record.host_id);
    try std.testing.expectEqual(@as(u8, 1), second_record.host_id);
    try std.testing.expectEqual(@as(u8, 2), first.logic.isolation.targets.items[0].lost_host);
    try std.testing.expectEqual(@as(u8, 1), second.logic.isolation.targets.items[0].lost_host);
    try first.pumpSends();
    try second.pumpSends();
}

test "silence sweep holds off on a log gap until catch-up fills it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    _ = try f.attachHealthy(1, now);
    _ = try f.attachFailed(2, now - window_ns);

    // A record was seen past the local tail of host 2's log replica: the
    // cutoff cannot be proposed until the missing position is applied.
    f.logic.logs[2].noteSeen(1);
    file.sweepLinkSilence(&f.frame, now);

    try std.testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);
    try std.testing.expectEqual(@as(usize, 1), f.logic.isolation.targets.items.len);
    const pending = f.logic.isolation.targets.items[0];
    try std.testing.expectEqual(consensus_driver.SurvivorRole.initiator, pending.role);
    try std.testing.expectEqual(@as(?u128, null), pending.cutoff);
    try std.testing.expectEqual(@as(?u64, null), pending.isolate_position);

    // Catch-up fills and applies position 1; the target now proposes slice 1.
    try f.apply(2, .{ .create = .{ .compensator = "marker", .payload = "x" } }, 1);
    try std.testing.expectEqual(@as(u128, 1), f.sets[2].state);
    try std.testing.expect(f.logic.replicaReadyForIsolation(2));

    file.sweepLinkSilence(&f.frame, now + 1);
    try std.testing.expectEqual(@as(u64, 2), f.logic.logs[0].status.tail);
    const record = try isolateRecordOf(f.logic.logs[0].entry(1));
    try std.testing.expectEqual(@as(u8, 2), record.host_id);
    try std.testing.expectEqual(@as(u128, 1), record.lost_host_state_id);
    try f.pumpSends();
}

test "the wheel tick drives survivor selection on its own clock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now = zigring.monotonicNs();
    _ = try f.attachHealthy(1, now);
    _ = try f.attachFailed(2, now -| window_ns);

    file.onWheelTick(&f.frame);

    try std.testing.expectEqual(@as(u64, 2), f.logic.logs[0].status.tail);
    const record = try isolateRecordOf(f.logic.logs[0].entry(1));
    try std.testing.expectEqual(@as(u8, 2), record.host_id);
    try f.pumpSends();
}

fn seedSurvivorDirect(f: *SurvivorFixture, host: u8, count: u32) !void {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        f.sets[host].state += 1;
        _ = try f.ctrl.applyIndexOp(&f.sets[host], .{
            .create = .{ .compensator = "marker", .payload = "x" },
        });
    }
}

fn survivorChainOpOf(entry: *const state.OpEntry) !consensus_driver.LogOp {
    var r = binary.Reader.init(entry.body);
    const decoded = try consensus_driver.decodeLogBody(&r, &.{});
    return decoded.op;
}

/// Completes the chain record most recently committed on this thread's own
/// log through the same decision/apply/wake path production uses.
fn completeSurvivorChainPlan(f: *SurvivorFixture) !void {
    const log = &f.logic.logs[0];
    if (log.status.tail <= log.status.head) return error.NoChainPlan;
    const pos = log.status.tail - 1;
    const slice = log.entry(pos).slice;
    if (log.statusAt(pos).status == .none) {
        f.logic.onDecision(0, 1, .{
            .state_id = slice,
            .decision = .confirmed,
        });
    }
    const nop = try f.logic.onMutation(0, .nop);
    f.logic.commitMutation(nop.slice(), 0, 0);
    file.finishBatch(&f.frame, 0);
    try f.pumpSends();
}

/// Completes the latest own-log chain plan (which may be on any configured
/// own host, including the restarted host in crash-recovery tests).
fn completeOwnRestartChainPlan(f: *SurvivorFixture) !void {
    const own: u8 = @intCast(f.cfg.host_index);
    const log = &f.logic.logs[own];
    if (log.status.tail <= log.status.head) return error.NoChainPlan;
    const pos = log.status.tail - 1;
    const slice = log.entry(pos).slice;
    if (log.statusAt(pos).status == .none) {
        const voter: u8 = if (own == 0) 1 else 0;
        f.logic.onDecision(own, voter, .{
            .state_id = slice,
            .decision = .confirmed,
        });
    }
    const nop = try f.logic.onMutation(own, .nop);
    f.logic.commitMutation(nop.slice(), 0, 0);
    file.finishBatch(&f.frame, own);
    try f.pumpSends();
}

test "index chain tick drives an applied isolation through capture_finish" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1);
    try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "b" } }, 3);
    try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "c" } }, 5);
    try f.apply(1, .{ .repeat = .{ .session_id = 5, .retry_time = 0x33, .attempted = false } }, 7);
    try std.testing.expectEqual(@as(u32, 2), f.sets[1].order.len());
    try std.testing.expectEqual(@as(usize, 1), f.sets[1].replay_queue.count());
    try f.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 7 } }, 1);
    try std.testing.expect(f.logic.chainOf(1, 0) != null);
    f.logic.carrier = .{};
    _ = try f.attachHealthy(2, zigring.monotonicNs());

    const now: u64 = 1_000_000_000;
    const delay_ns: u64 = @intCast(f.cfg.compensation_delay.value());

    var tail_before = f.logic.logs[0].status.tail;
    file.chainTickAt(&f.frame, now);
    try std.testing.expectEqual(tail_before + 1, f.logic.logs[0].status.tail);
    const op1 = try survivorChainOpOf(f.logic.logs[0].entry(tail_before));
    switch (op1) {
        .capture => |capture| {
            try std.testing.expectEqual(@as(u8, 1), capture.lost_host_id);
            try std.testing.expectEqual(@as(u8, 0), capture.host_id);
            try std.testing.expectEqual(@as(u128, 1), capture.host_state_id);
            try std.testing.expectEqual(@as(u32, 2), capture.n);
            try std.testing.expectEqual(now +% delay_ns, capture.retry_time);
        },
        else => return error.ExpectedCapture,
    }
    try completeSurvivorChainPlan(&f);
    try std.testing.expect(f.frame.wheel_due);

    tail_before = f.logic.logs[0].status.tail;
    file.chainTickAt(&f.frame, now + 500);
    try std.testing.expectEqual(tail_before + 1, f.logic.logs[0].status.tail);
    const op2 = try survivorChainOpOf(f.logic.logs[0].entry(tail_before));
    switch (op2) {
        .capture_compensate => |capture| {
            try std.testing.expectEqual(@as(u8, 1), capture.lost_host_id);
            try std.testing.expectEqual(@as(u8, 0), capture.host_id);
            try std.testing.expectEqual(@as(u128, 3), capture.host_state_id);
            try std.testing.expectEqual(@as(u32, 1), capture.n);
        },
        else => return error.ExpectedCaptureCompensate,
    }
    try completeSurvivorChainPlan(&f);

    tail_before = f.logic.logs[0].status.tail;
    file.chainTickAt(&f.frame, now + 1000);
    try std.testing.expectEqual(tail_before + 1, f.logic.logs[0].status.tail);
    const op3 = try survivorChainOpOf(f.logic.logs[0].entry(tail_before));
    const last_before_finish = f.logic.chainOf(1, 0).?.last_state;
    switch (op3) {
        .capture_finish => |finish| {
            try std.testing.expectEqual(@as(u8, 1), finish.lost_host_id);
            // The finish points at the prior applied command slice.
            try std.testing.expectEqual(last_before_finish, finish.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try completeSurvivorChainPlan(&f);

    const chain = f.logic.chainOf(1, 0).?;
    try std.testing.expect(chain.finished);
    try std.testing.expectEqual(@as(u32, 3), chain.position);
    try std.testing.expectEqual(@as(usize, 3), f.sets[0].replay_queue.count());
    try std.testing.expectEqual(@as(usize, 0), f.sets[1].replay_queue.count());
    try std.testing.expectEqual(@as(u32, 0), f.sets[1].order.len());
}

test "index chain scheduling plans one record per pass round-robin across two lost hosts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    try seedSurvivorDirect(&f, 1, 1);
    try seedSurvivorDirect(&f, 2, 1);
    try f.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1);
    try f.apply(0, .{ .isolate = .{ .host_id = 2, .lost_host_state_id = 1 } }, 3);
    try std.testing.expect(f.logic.chainOf(1, 0) != null);
    try std.testing.expect(f.logic.chainOf(2, 0) != null);
    f.logic.carrier = .{};
    _ = try f.attachHealthy(2, zigring.monotonicNs());

    const tail0 = f.logic.logs[0].status.tail;
    file.chainTickAt(&f.frame, 100);
    try std.testing.expectEqual(tail0 + 1, f.logic.logs[0].status.tail);
    const op1 = try survivorChainOpOf(f.logic.logs[0].entry(tail0));
    const lost1 = switch (op1) {
        .capture => |record| record.lost_host_id,
        else => return error.ExpectedCapture,
    };
    try std.testing.expect(lost1 == 1 or lost1 == 2);

    file.chainTickAt(&f.frame, 200);
    try std.testing.expectEqual(tail0 + 2, f.logic.logs[0].status.tail);
    const op2 = try survivorChainOpOf(f.logic.logs[0].entry(tail0 + 1));
    const lost2 = switch (op2) {
        .capture => |record| record.lost_host_id,
        else => return error.ExpectedCapture,
    };
    try std.testing.expect(lost2 != lost1);
    try std.testing.expect(lost2 == 1 or lost2 == 2);

    // Both chains have an in-flight command: no third record is authored.
    file.chainTickAt(&f.frame, 300);
    try std.testing.expectEqual(tail0 + 2, f.logic.logs[0].status.tail);
    try f.pumpSends();
}

test "index chain continues to finish after the isolated host reconnects" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    try seedSurvivorDirect(&f, 1, 1);
    try f.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1);
    f.logic.carrier = .{};
    const now: u64 = 10_000_000_000;
    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    _ = try f.attachHealthy(2, now);
    const reconnected = try f.attachFailed(1, now - window_ns);
    reconnected.state = .up;
    reconnected.markUp(now + 1);
    file.sweepLinkSilence(&f.frame, now + 2);
    try std.testing.expect(!reconnected.silent);

    file.chainTickAt(&f.frame, 100);
    const op1 = try survivorChainOpOf(f.logic.logs[0].entry(f.logic.logs[0].status.tail - 1));
    try std.testing.expect(op1 == .capture);
    try completeSurvivorChainPlan(&f);

    file.chainTickAt(&f.frame, 200);
    const op2 = try survivorChainOpOf(f.logic.logs[0].entry(f.logic.logs[0].status.tail - 1));
    try std.testing.expect(op2 == .capture_finish);
    try completeSurvivorChainPlan(&f);
    try std.testing.expect(f.logic.chainOf(1, 0).?.finished);
}

test "full chain captures active and queued sessions across a returning host race" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    // Three active sessions, then one moves to the replay queue: two remain
    // active and one is queued with its own absolute due time.
    try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1);
    try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "b" } }, 3);
    try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "c" } }, 5);
    try f.apply(1, .{ .repeat = .{ .session_id = 5, .retry_time = 0x33, .attempted = false } }, 7);
    try std.testing.expectEqual(@as(u32, 2), f.sets[1].order.len());
    try std.testing.expectEqual(@as(usize, 1), f.sets[1].replay_queue.count());
    try f.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 7 } }, 1);
    f.logic.carrier = .{};

    const now: u64 = 10_000_000_000;
    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    _ = try f.attachHealthy(2, now);
    const returning = try f.attachFailed(1, now - window_ns);
    // The isolated host reconnects after the isolation applied and before
    // the first chain command: the chain must continue and the returning
    // link is healthy, not a new pending target.
    returning.state = .up;
    returning.markUp(now + 1);
    file.sweepLinkSilence(&f.frame, now + 2);
    try std.testing.expect(!returning.silent);

    file.chainTickAt(&f.frame, 100);
    const op1 = try survivorChainOpOf(f.logic.logs[0].entry(f.logic.logs[0].status.tail - 1));
    switch (op1) {
        .capture => |capture| {
            try std.testing.expectEqual(@as(u8, 1), capture.lost_host_id);
            try std.testing.expectEqual(@as(u32, 2), capture.n);
        },
        else => return error.ExpectedCapture,
    }
    try completeSurvivorChainPlan(&f);

    file.chainTickAt(&f.frame, 200);
    const op2 = try survivorChainOpOf(f.logic.logs[0].entry(f.logic.logs[0].status.tail - 1));
    switch (op2) {
        .capture_compensate => |capture| {
            try std.testing.expectEqual(@as(u8, 1), capture.lost_host_id);
            try std.testing.expectEqual(@as(u32, 1), capture.n);
        },
        else => return error.ExpectedCaptureCompensate,
    }
    try completeSurvivorChainPlan(&f);

    file.chainTickAt(&f.frame, 300);
    const op3 = try survivorChainOpOf(f.logic.logs[0].entry(f.logic.logs[0].status.tail - 1));
    try std.testing.expect(op3 == .capture_finish);
    try completeSurvivorChainPlan(&f);

    const chain = f.logic.chainOf(1, 0).?;
    try std.testing.expect(chain.finished);
    try std.testing.expectEqual(@as(u32, 3), chain.position);
    try std.testing.expectEqual(@as(u32, 0), f.sets[1].order.len());
    try std.testing.expectEqual(@as(usize, 0), f.sets[1].replay_queue.count());
    // Two captured active sessions plus the queued replay entry land in the
    // capturer's queue; the queued entry keeps its original absolute due time
    // and sorts ahead of the later-captured sessions.
    try std.testing.expectEqual(@as(usize, 3), f.sets[0].replay_queue.count());
    try std.testing.expectEqual(@as(?u64, 0x33), try f.sets[0].replay_queue.peekRetryTime());
    try f.pumpSends();
}

test "index rejected isolation creates no chain and authors no capture" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    try seedSurvivorDirect(&f, 1, 1);
    try f.place(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1, .rejected);
    try f.place(0, .nop, 2, .committed);
    try f.logic.applyBatch(0);
    try std.testing.expect(f.logic.chainOf(1, 0) == null);

    const tail_before = f.logic.logs[0].status.tail;
    file.chainTickAt(&f.frame, 100);
    try std.testing.expectEqual(tail_before, f.logic.logs[0].status.tail);
    try std.testing.expectEqual(@as(u32, 1), f.sets[1].order.len());
    try std.testing.expectEqual(@as(usize, 0), f.sets[0].replay_queue.count());
}

test "wheel due and wheel tick drive chain planning through the production loop" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    try seedSurvivorDirect(&f, 1, 1);
    try f.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1);
    f.logic.carrier = .{};
    _ = try f.attachHealthy(2, zigring.monotonicNs());

    const delay_ns: u64 = @intCast(f.cfg.compensation_delay.value());
    const before = resources.nowRealtimeNs();
    const tail_before = f.logic.logs[0].status.tail;
    file.onWheelDue(&f.frame);
    const after = resources.nowRealtimeNs();
    try std.testing.expectEqual(tail_before + 1, f.logic.logs[0].status.tail);
    const op1 = try survivorChainOpOf(f.logic.logs[0].entry(tail_before));
    switch (op1) {
        .capture => |capture| {
            try std.testing.expect(capture.retry_time >= before +% delay_ns);
            try std.testing.expect(capture.retry_time <= after +% delay_ns);
        },
        else => return error.ExpectedCapture,
    }
    try completeSurvivorChainPlan(&f);
    try std.testing.expect(f.frame.wheel_due);

    const tail_next = f.logic.logs[0].status.tail;
    file.onWheelTick(&f.frame);
    try std.testing.expectEqual(tail_next + 1, f.logic.logs[0].status.tail);
    const op2 = try survivorChainOpOf(f.logic.logs[0].entry(tail_next));
    try std.testing.expect(op2 == .capture_finish);
    try f.pumpSends();
}

const wide_survivor_hosts: u8 = 5;
const wide_survivor_peer_sets = [_][5][]const u8{
    .{ "", "127.0.0.1", "127.0.0.1", "127.0.0.1", "127.0.0.1" },
    .{ "127.0.0.1", "", "127.0.0.1", "127.0.0.1", "127.0.0.1" },
    .{ "127.0.0.1", "127.0.0.1", "", "127.0.0.1", "127.0.0.1" },
    .{ "127.0.0.1", "127.0.0.1", "127.0.0.1", "", "127.0.0.1" },
    .{ "127.0.0.1", "127.0.0.1", "127.0.0.1", "127.0.0.1", "" },
};

fn wideSurvivorPeers(own: u16) []const []const u8 {
    return &wide_survivor_peer_sets[own % wide_survivor_hosts];
}

/// Five-host survivor fixture for production-loop adoption and multi-target
/// scheduling: quorum changes from 2 to 3 and the group can lose both the
/// silent target and the failed initiator while keeping a quorum.
const WideSurvivorFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    consensus: resources.Controller.Consensus = undefined,
    logger: *resources.LoggerStuff = undefined,
    sets: [wide_survivor_hosts]state.IndexState = undefined,
    pointers: [wide_survivor_hosts]*state.IndexState = undefined,
    logic: consensus_driver.IndexLogic = undefined,
    frame: file.Frame = undefined,
    peer_fds: [wide_survivor_hosts]posix.fd_t = @splat(-1),

    fn init(self: *WideSurvivorFixture, dir: []const u8, own: u16, index_idx: u16, indexes: u16) !void {
        self.cfg = try file.testConfig(dir, wide_survivor_hosts, 0, .{});
        self.cfg.indexes = indexes;
        self.cfg.host_index = own;
        self.cfg.cluster = .{
            .peer_port = 0,
            .peers = wideSurvivorPeers(own),
        };

        try self.ctrl.init(std.testing.allocator, &self.cfg);
        try self.ctrl.initRing(1, 1);
        self.logger = try self.ctrl.getLogger(1);
        for (&self.sets, 0..) |*st, idx| {
            try self.ctrl.initIndexState(st);
            self.pointers[idx] = st;
        }
        self.consensus = try self.ctrl.initConsensus(wide_survivor_hosts, self.cfg.ring_ops_exponent);
        self.logic = consensus_driver.IndexLogic.init(&self.ctrl, &self.consensus, &self.pointers, index_idx);
        self.logic.lifecycle = consensus_driver.LifecycleEmitter.init(self.logger, 1, index_idx);
        self.frame = file.testFrame(&self.ctrl, 1, self.logger, self.sets[0..]);
        self.frame.index_idx = index_idx;
        self.frame.logs = self.consensus.logs;
        self.frame.logic = &self.logic;
        self.ctrl.setAccepting(index_idx, true);
    }

    fn deinit(self: *WideSurvivorFixture) void {
        for (self.peer_fds) |fd| {
            if (fd >= 0) _ = std.os.linux.close(fd);
        }
        self.frame.deinitCatchUp();
        self.logic.deinitIsolation();
        self.ctrl.deinitConsensus(&self.consensus);
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        file.dropTestLogger(&self.ctrl, self.logger);
        self.ctrl.rings[1].deinit();
        self.ctrl.deinit();
    }

    fn table(self: *WideSurvivorFixture) *resources.LinkTable {
        return &self.ctrl.link_tables[self.frame.index_idx];
    }

    fn attachHealthy(self: *WideSurvivorFixture, host: u8, up_at_ns: u64) !*cluster_transport.LinkEntry {
        const fds = try socketPair();
        self.peer_fds[host] = fds[1];
        const entry = try self.table().acquire(host, self.frame.index_idx);
        entry.fd = res_handle.adopt(fds[0]);
        entry.state = .up;
        entry.markUp(up_at_ns);
        return entry;
    }

    fn attachFailed(self: *WideSurvivorFixture, host: u8, failure_at_ns: u64) !*cluster_transport.LinkEntry {
        const entry = try self.table().acquire(host, self.frame.index_idx);
        entry.state = .up;
        entry.markUp(0);
        entry.markFailed(failure_at_ns);
        entry.state = .none;
        return entry;
    }

    fn place(
        self: *WideSurvivorFixture,
        host: u8,
        op: consensus_driver.LogOp,
        slice: u128,
        status: state.OpStatus,
    ) !void {
        const log = &self.logic.logs[host];
        const pushed = log.pushSlot(0);
        pushed.slot.status = status;
        if (status != .none) log.noteDecided(pushed.pos);

        const entry = log.entry(pushed.pos);
        const buffer = try self.ctrl.allocOpBuffer(&self.consensus);
        var w = binary.Writer.init(buffer);
        try consensus_driver.encodeLogBody(&w, op, null);
        entry.* = .{ .slice = slice, .body = buffer[0..w.pos], .kind = consensus_driver.tagOf(op) };
    }

    fn apply(self: *WideSurvivorFixture, host: u8, op: consensus_driver.LogOp, slice: u128) !void {
        try self.place(host, op, slice, .committed);
        try self.place(host, .nop, slice + 1, .committed);
        _ = try self.logic.onBatchEnd(host);
    }

    fn pumpSends(self: *WideSurvivorFixture) !void {
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        for (self.table().entries) |maybe| {
            const entry = maybe orelse continue;
            if (entry.state != .up) continue;
            if (!file.pumpSends(&self.frame, entry, deadline)) return error.SendTimeout;
        }
    }
};

fn coverWideStatus(f: *WideSurvivorFixture, host: u8) void {
    const log = &f.logic.logs[host];
    if (log.applied_head <= log.status.head) return;
    const count_u64 = log.applied_head - log.status.head;
    if (count_u64 == 0 or count_u64 > log.status.len()) return;
    log.cover(@intCast(count_u64));
}

/// Completes the most recently committed plan on `f`'s own log through the
/// production decision, apply and wake path.
fn completeWideOwnPlan(f: *WideSurvivorFixture) !void {
    const own: u8 = @intCast(f.cfg.host_index);
    const log = &f.logic.logs[own];
    if (log.status.tail <= log.status.head) return error.NoChainPlan;
    const pos = log.status.tail - 1;
    const slice = log.entry(pos).slice;
    if (log.statusAt(pos).status == .none) {
        var voter: u8 = 0;
        while (voter < wide_survivor_hosts) : (voter += 1) {
            if (voter == own) continue;
            f.logic.onDecision(own, voter, .{
                .state_id = slice,
                .decision = .confirmed,
            });
            if (log.statusAt(pos).status == .committed) break;
        }
    }
    const nop = try f.logic.onMutation(own, .nop);
    f.logic.commitMutation(nop.slice(), 0, 0);
    file.finishBatch(&f.frame, own);
    coverWideStatus(f, own);
    f.logic.carrier = .{};
    try f.pumpSends();
}

fn applyWidePlan(f: *WideSurvivorFixture, seq: *const consensus_driver.PlanSeq) !void {
    const plan = seq.items[seq.len - 1];
    f.logic.commitMutation(seq.slice(), 2, 0);
    var voter: u8 = 0;
    while (voter < wide_survivor_hosts) : (voter += 1) {
        if (voter == plan.host) continue;
        f.logic.onDecision(plan.host, voter, .{
            .state_id = plan.slice,
            .decision = .confirmed,
        });
        if (f.logic.logs[plan.host].statusAt(plan.position).status == .committed) break;
    }
    const nop = try f.logic.onMutation(plan.host, .nop);
    f.logic.commitMutation(nop.slice(), 0, 0);
    try f.logic.applyBatch(plan.host);
    coverWideStatus(f, plan.host);
    f.logic.carrier = .{};
}

test "index rejected isolation re-proposes while the peer stays silent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    _ = try f.attachHealthy(1, now);
    _ = try f.attachFailed(2, now - window_ns);

    file.sweepLinkSilence(&f.frame, now);
    const log = &f.logic.logs[0];
    try std.testing.expectEqual(@as(u64, 2), log.status.tail);
    const first_slice = log.entry(1).slice;
    f.logic.onDecision(0, 1, .{
        .state_id = first_slice,
        .decision = .rejected_you_are_late,
    });
    try std.testing.expectEqual(state.OpStatus.rejected, log.statusAt(1).status);
    const tail_after_reject = log.status.tail;

    // The first pass after rejection re-reads silence and waits for the next
    // retry step instead of authoring a duplicate immediately.
    file.sweepLinkSilence(&f.frame, now + 1);
    try std.testing.expectEqual(tail_after_reject, log.status.tail);
    const target = &f.logic.isolation.targets.items[0];
    try std.testing.expect(target.proposal_rejected);
    try std.testing.expectEqual(@as(?u64, null), target.isolate_position);

    file.sweepLinkSilence(&f.frame, now + 2);
    try std.testing.expectEqual(tail_after_reject + 1, log.status.tail);
    try std.testing.expectEqual(state.LogOpTag.isolate, log.entry(tail_after_reject).kind);
    try std.testing.expectEqual(@as(?u64, tail_after_reject), target.isolate_position);
    try f.pumpSends();
}

test "index rejected isolation is abandoned when a competing isolation won" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    _ = try f.attachHealthy(1, now);
    _ = try f.attachFailed(2, now - window_ns);

    file.sweepLinkSilence(&f.frame, now);
    const log = &f.logic.logs[0];
    const first_slice = log.entry(1).slice;
    f.logic.onDecision(0, 1, .{
        .state_id = first_slice,
        .decision = .rejected_you_are_late,
    });
    const tail_after_reject = log.status.tail;

    // Host 1's isolation of host 2 wins the epoch while host 0's proposal is
    // rejected; the local target is abandoned for that epoch.
    try f.apply(1, .{ .isolate = .{ .host_id = 2, .lost_host_state_id = 0 } }, 1);
    try std.testing.expect(f.logic.chainOf(2, 0) != null);

    file.sweepLinkSilence(&f.frame, now + 1);
    try std.testing.expectEqual(tail_after_reject, log.status.tail);
    const target = &f.logic.isolation.targets.items[0];
    try std.testing.expect(target.abandoned);
    try std.testing.expectEqual(@as(?u64, null), target.isolate_position);

    file.sweepLinkSilence(&f.frame, now + 2);
    try std.testing.expectEqual(tail_after_reject, log.status.tail);
}

test "index backpressured survivor plan retries without duplicate authoring" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    _ = try f.attachHealthy(1, now);
    _ = try f.attachFailed(2, now - window_ns);
    try seedSurvivorDirect(&f, 2, 1);

    f.logic.carrier = .{};
    const log = &f.logic.logs[0];
    while (log.canAccept()) {
        const seq = try f.logic.onMutation(0, .nop);
        f.logic.commitMutation(seq.slice(), 0, 0);
    }
    // Keep the recovery attempt to the isolate itself rather than a periodic
    // base plan that needs a second reserved slot.
    log.base_seq = std.math.maxInt(u128);
    const tail_before = log.status.tail;

    file.sweepLinkSilence(&f.frame, now);
    try std.testing.expectEqual(tail_before, log.status.tail);
    const target = &f.logic.isolation.targets.items[0];
    try std.testing.expect(target.backpressured);
    try std.testing.expect(target.retry_backoff_ticks != 0);

    var round: usize = 0;
    while (round < 12) : (round += 1) {
        file.sweepLinkSilence(&f.frame, now + 10 + round);
        try std.testing.expectEqual(tail_before, log.status.tail);
    }
    try std.testing.expect(target.retry_backoff_ticks <= consensus_driver.retry_backoff_cap);

    log.cover(1);
    file.sweepLinkSilence(&f.frame, now + 100);
    try std.testing.expectEqual(tail_before + 1, log.status.tail);
    try std.testing.expectEqual(state.LogOpTag.isolate, log.entry(tail_before).kind);
    try std.testing.expectEqual(@as(?u64, tail_before), target.isolate_position);
    try f.pumpSends();
}

test "index stale chain command continues from the current applied point" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1);
    try f.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1);
    f.logic.carrier = .{};
    _ = try f.attachHealthy(2, zigring.monotonicNs());

    const log = &f.logic.logs[0];
    const tail_before = log.status.tail;
    file.chainTickAt(&f.frame, 100);
    try std.testing.expectEqual(tail_before + 1, log.status.tail);
    const rejected_slice = log.entry(tail_before).slice;
    try std.testing.expectEqual(state.LogOpTag.capture, log.entry(tail_before).kind);
    f.logic.onDecision(0, 2, .{
        .state_id = rejected_slice,
        .decision = .rejected_you_are_late,
    });
    try std.testing.expectEqual(state.OpStatus.rejected, log.statusAt(tail_before).status);

    file.chainTickAt(&f.frame, 200);
    try std.testing.expectEqual(tail_before + 2, log.status.tail);
    const op = try survivorChainOpOf(log.entry(tail_before + 1));
    switch (op) {
        .capture => |record| {
            try std.testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try std.testing.expectEqual(@as(u8, 0), record.host_id);
            try std.testing.expectEqual(@as(u128, 1), record.host_state_id);
            try std.testing.expectEqual(@as(u32, 1), record.n);
        },
        else => return error.ExpectedCapture,
    }
    try std.testing.expectEqual(@as(u32, 0), f.logic.chainOf(1, 0).?.position);
    try f.pumpSends();
}

test "index initiator loss mid-chain is adopted and finishes without duplicate captures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: WideSurvivorFixture = undefined;
    try f.init(dir, 1, 0, 1);
    defer f.deinit();

    try f.apply(4, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1);
    try f.apply(4, .{ .create = .{ .compensator = "marker", .payload = "b" } }, 3);
    f.logic.carrier = .{};
    try std.testing.expectEqual(@as(u32, 2), f.sets[4].order.len());
    const terminal = f.sets[4].state;

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    const initiator = try f.attachHealthy(0, now);
    const survivor2 = try f.attachHealthy(2, now);
    const survivor3 = try f.attachHealthy(3, now);
    _ = try f.attachFailed(4, now - window_ns);

    // Host 1 observes the target before host 0 applies the isolation.
    file.sweepLinkSilence(&f.frame, now);
    try std.testing.expectEqual(@as(usize, 1), f.logic.isolation.targets.items.len);
    try std.testing.expectEqual(consensus_driver.SurvivorRole.observer, f.logic.isolation.targets.items[0].role);
    try std.testing.expectEqual(@as(u64, 1), f.logic.logs[1].status.tail);

    // Host 0 fails mid-chain but has not yet crossed its own silence window;
    // it is unreachable, not yet a silent isolation target.
    const after = now + window_ns;
    initiator.markFailed(after - window_ns / 2);
    initiator.state = .none;
    try f.apply(0, .{ .isolate = .{ .host_id = 4, .lost_host_state_id = terminal } }, 1);
    try std.testing.expect(f.logic.chainOf(4, 0) != null);
    f.logic.carrier = .{};

    // Host 0 failed; host 1 is now the lowest non-silent survivor and adopts.
    // Healthy peers keep exchanging keepalives, so refresh their liveness.
    survivor2.markUp(after);
    survivor3.markUp(after);
    try std.testing.expect(!initiator.isSilentAt(after, window_ns));
    file.sweepLinkSilence(&f.frame, after);
    try std.testing.expect(!initiator.silent);
    const target = &f.logic.isolation.targets.items[0];
    try std.testing.expectEqual(consensus_driver.SurvivorRole.adopter, target.role);
    try std.testing.expectEqual(@as(?u8, 1), target.elected_host);
    try std.testing.expectEqual(@as(u64, 1), f.logic.logs[1].status.tail);

    file.chainTickAt(&f.frame, 100);
    try std.testing.expectEqual(@as(u64, 2), f.logic.logs[1].status.tail);
    switch (try survivorChainOpOf(f.logic.logs[1].entry(1))) {
        .capture => |record| {
            try std.testing.expectEqual(@as(u8, 4), record.lost_host_id);
            try std.testing.expectEqual(@as(u8, 0), record.host_id);
            try std.testing.expectEqual(@as(u128, 1), record.host_state_id);
            try std.testing.expectEqual(@as(u32, 2), record.n);
        },
        else => return error.ExpectedCapture,
    }
    try completeWideOwnPlan(&f);
    try std.testing.expectEqual(@as(u8, 1), f.logic.chainOf(4, 0).?.last_host);
    try std.testing.expectEqual(@as(u32, 2), f.logic.chainOf(4, 0).?.position);
    try std.testing.expectEqual(@as(u32, 2), f.sets[1].replay_queue.count());
    try std.testing.expectEqual(@as(u32, 0), f.sets[4].order.len());

    file.chainTickAt(&f.frame, 200);
    switch (try survivorChainOpOf(f.logic.logs[1].entry(f.logic.logs[1].status.tail - 1))) {
        .capture_finish => |finish| {
            try std.testing.expectEqual(@as(u8, 4), finish.lost_host_id);
            try std.testing.expectEqual(@as(u8, 1), finish.host_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try completeWideOwnPlan(&f);
    try std.testing.expect(f.logic.chainOf(4, 0).?.finished);
    try std.testing.expectEqual(@as(u32, 2), f.sets[1].replay_queue.count());
    try std.testing.expectEqual(@as(u32, 0), f.sets[4].order.len());

    var reg = f.logic.logs[1].registry.iterator();
    try std.testing.expect(reg.next() == null);
}

test "index two silent targets progress as independent chains round-robin" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);

    var f: WideSurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1);
    try f.apply(3, .{ .create = .{ .compensator = "marker", .payload = "b" } }, 1);
    f.logic.carrier = .{};

    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    _ = try f.attachHealthy(2, now);
    _ = try f.attachHealthy(4, now);
    _ = try f.attachFailed(1, now - window_ns);
    _ = try f.attachFailed(3, now - window_ns);
    const log = &f.logic.logs[0];

    file.sweepLinkSilence(&f.frame, now);
    try std.testing.expectEqual(@as(usize, 2), f.logic.isolation.targets.items.len);
    try std.testing.expectEqual(state.LogOpTag.isolate, log.entry(1).kind);
    try completeWideOwnPlan(&f);
    try std.testing.expect(f.logic.chainOf(1, 0) != null);

    file.sweepLinkSilence(&f.frame, now + 1);
    const second_iso_pos = log.status.tail - 1;
    try std.testing.expectEqual(state.LogOpTag.isolate, log.entry(second_iso_pos).kind);
    try completeWideOwnPlan(&f);
    try std.testing.expect(f.logic.chainOf(3, 0) != null);

    file.chainTickAt(&f.frame, 100);
    const lost1 = switch (try survivorChainOpOf(log.entry(log.status.tail - 1))) {
        .capture => |record| record.lost_host_id,
        else => return error.ExpectedCapture,
    };
    try completeWideOwnPlan(&f);

    file.chainTickAt(&f.frame, 200);
    const lost2 = switch (try survivorChainOpOf(log.entry(log.status.tail - 1))) {
        .capture => |record| record.lost_host_id,
        else => return error.ExpectedCapture,
    };
    try std.testing.expect(lost1 != lost2);
    try completeWideOwnPlan(&f);

    var round: usize = 0;
    while (round < 2) : (round += 1) {
        file.chainTickAt(&f.frame, 300 + round);
        switch (try survivorChainOpOf(log.entry(log.status.tail - 1))) {
            .capture_finish => {},
            else => return error.ExpectedCaptureFinish,
        }
        try completeWideOwnPlan(&f);
    }
    try std.testing.expect(f.logic.chainOf(1, 0).?.finished);
    try std.testing.expect(f.logic.chainOf(3, 0).?.finished);
}

/// Restores a survivor's snapshotted data sets and consensus sections into a
/// fresh survivor driver behind the recovery gate.
fn restoreSurvivorSnapshots(target: *SurvivorFixture, source: *SurvivorFixture) !void {
    target.logic.beginRecovery();
    for (0..source.sets.len) |host| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const persisted = try source.ctrl.cloneLogPersisted(
            source.logic.logs,
            @intCast(host),
            arena.allocator(),
        );
        var dump: std.ArrayList(u8) = .empty;
        defer dump.deinit(std.testing.allocator);
        try source.ctrl.dumpIndexState(&source.sets[host], &persisted, &dump);

        var loaded = try target.ctrl.loadIndexState(dump.items);
        target.ctrl.deinitIndexState(&target.sets[host]);
        target.sets[host] = loaded.st;
        target.sets[host].state = source.sets[host].state;
        target.ctrl.installLogPersisted(
            target.logic.logs,
            @intCast(host),
            &loaded.log,
        ) catch |err| {
            target.ctrl.freeLogPersisted(&loaded.log);
            return err;
        };
        target.ctrl.freeLogPersisted(&loaded.log);
    }
}

test "index survivor recovery waits for link readiness then resumes at the recovered point" {
    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer std.testing.allocator.free(src_dir);
    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer std.testing.allocator.free(tgt_dir);

    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();

    // Lost host 1 has one active session and one queued entry. Capture moves
    // the active session to host 0 and leaves the queue entry for compensate.
    try seedSurvivorDirect(&source, 1, 2);
    try source.apply(1, .{ .repeat = .{
        .session_id = 2,
        .retry_time = 0x55,
        .attempted = false,
    } }, 3);
    try std.testing.expectEqual(@as(u32, 1), source.sets[1].order.len());
    try std.testing.expectEqual(@as(usize, 1), source.sets[1].replay_queue.count());
    try source.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 3 } }, 1);
    source.logic.carrier = .{};

    const now: u64 = 10_000_000_000;
    _ = try source.attachHealthy(2, now);
    file.chainTickAt(&source.frame, 100);
    try completeSurvivorChainPlan(&source);
    const source_chain = source.logic.chainOf(1, 0).?;
    try std.testing.expectEqual(@as(u32, 1), source_chain.position);
    try std.testing.expectEqual(@as(usize, 1), source.sets[1].replay_queue.count());
    try std.testing.expectEqual(@as(usize, 1), source.sets[0].replay_queue.count());
    const moved_point = source_chain.last_state;

    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try restoreSurvivorSnapshots(&target, &source);

    try std.testing.expect(!target.logic.recoveryDone());
    try std.testing.expect(target.logic.chainOf(1, 0) != null);
    const tail_before = target.logic.logs[0].status.tail;

    // No link readiness yet: the recovery scan does not run and the chain is
    // not driven even when the wheel tick is invoked.
    file.sweepLinkSilence(&target.frame, now);
    try std.testing.expectEqual(tail_before, target.logic.logs[0].status.tail);
    try std.testing.expect(!target.logic.recoveryDone());

    // A healthy peer gives quorum; the wheel sweep resumes the chain and the
    // same tick's chain pass plans the next command from the moved point.
    _ = try target.attachHealthy(2, now);
    file.sweepLinkSilence(&target.frame, now);
    try std.testing.expect(target.logic.recoveryDone());
    try std.testing.expectEqual(@as(usize, 1), target.logic.isolation.chains.items.len);
    try std.testing.expectEqual(@as(u64, tail_before), target.logic.logs[0].status.tail);

    file.chainTickAt(&target.frame, 300);
    try std.testing.expectEqual(tail_before + 1, target.logic.logs[0].status.tail);
    const planned = target.logic.logs[0].entry(tail_before);
    try std.testing.expectEqual(state.LogOpTag.capture_compensate, planned.kind);
    const op = try survivorChainOpOf(planned);
    switch (op) {
        .capture_compensate => |record| {
            try std.testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try std.testing.expectEqual(@as(u8, 0), record.host_id);
            try std.testing.expectEqual(moved_point, record.host_state_id);
            try std.testing.expectEqual(@as(u32, 1), record.n);
        },
        else => return error.ExpectedCaptureCompensate,
    }
    // The restored isolate was not rewritten and the captured session was not
    // recaptured: only the remaining queue entry is planned.
    var reg = target.logic.logs[0].registry.iterator();
    try std.testing.expect(reg.next() != null);
    try std.testing.expect(reg.next() == null);
    try std.testing.expectEqual(@as(usize, 1), target.sets[1].replay_queue.count());
    try std.testing.expectEqual(@as(u32, 0), target.sets[1].order.len());
    try target.pumpSends();
}

test "survivor restart after capture_compensate resumes at capture_finish without recapturing" {
    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer std.testing.allocator.free(src_dir);
    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer std.testing.allocator.free(tgt_dir);

    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();

    try source.apply(1, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1);
    try source.apply(1, .{ .create = .{ .compensator = "marker", .payload = "b" } }, 3);
    try source.apply(1, .{ .repeat = .{ .session_id = 3, .retry_time = 0x55, .attempted = false } }, 5);
    try source.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 5 } }, 1);
    source.logic.carrier = .{};
    const now: u64 = 10_000_000_000;
    _ = try source.attachHealthy(2, now);
    file.chainTickAt(&source.frame, 100);
    try completeSurvivorChainPlan(&source);
    file.chainTickAt(&source.frame, 200);
    try completeSurvivorChainPlan(&source);
    const source_chain = source.logic.chainOf(1, 0).?;
    try std.testing.expect(!source_chain.finished);
    try std.testing.expectEqual(@as(u32, 2), source_chain.position);
    try std.testing.expectEqual(@as(usize, 2), source.sets[0].replay_queue.count());
    const moved_point = source_chain.last_state;

    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try restoreSurvivorSnapshots(&target, &source);
    _ = try target.attachHealthy(2, now);

    const tail_before = target.logic.logs[0].status.tail;
    file.sweepLinkSilence(&target.frame, now);
    try std.testing.expect(target.logic.recoveryDone());
    try std.testing.expectEqual(@as(usize, 1), target.logic.isolation.chains.items.len);
    file.chainTickAt(&target.frame, 300);
    try std.testing.expectEqual(tail_before + 1, target.logic.logs[0].status.tail);
    const planned = target.logic.logs[0].entry(tail_before);
    try std.testing.expectEqual(state.LogOpTag.capture_finish, planned.kind);
    const op = try survivorChainOpOf(planned);
    switch (op) {
        .capture_finish => |finish| {
            try std.testing.expectEqual(@as(u8, 1), finish.lost_host_id);
            try std.testing.expectEqual(@as(u8, 0), finish.host_id);
            try std.testing.expectEqual(moved_point, finish.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try completeSurvivorChainPlan(&target);
    try std.testing.expect(target.logic.chainOf(1, 0).?.finished);
    try std.testing.expectEqual(@as(usize, 2), target.sets[0].replay_queue.count());
    try std.testing.expectEqual(@as(usize, 0), target.sets[1].replay_queue.count());
    try target.pumpSends();
}

test "index restored finished chain drives nothing after restart" {
    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer std.testing.allocator.free(src_dir);
    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer std.testing.allocator.free(tgt_dir);

    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();

    try seedSurvivorDirect(&source, 1, 1);
    try source.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1);
    source.logic.carrier = .{};
    const now: u64 = 10_000_000_000;
    _ = try source.attachHealthy(2, now);
    file.chainTickAt(&source.frame, 100);
    try completeSurvivorChainPlan(&source);
    file.chainTickAt(&source.frame, 200);
    try completeSurvivorChainPlan(&source);
    try std.testing.expect(source.logic.chainOf(1, 0).?.finished);

    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try restoreSurvivorSnapshots(&target, &source);
    _ = try target.attachHealthy(2, now);

    const tail_before = target.logic.logs[0].status.tail;
    file.sweepLinkSilence(&target.frame, now);
    try std.testing.expect(target.logic.recoveryDone());
    try std.testing.expectEqual(@as(usize, 0), target.logic.isolation.chains.items.len);
    file.chainTickAt(&target.frame, 300);
    try std.testing.expectEqual(tail_before, target.logic.logs[0].status.tail);
    try std.testing.expect(target.logic.chainOf(1, 0).?.finished);
}

test "multiple lost hosts across independent indexes schedule chains independently" {
    var tmp0 = std.testing.tmpDir(.{});
    defer tmp0.cleanup();
    const dir0 = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp0.sub_path[0..]});
    defer std.testing.allocator.free(dir0);
    var tmp1 = std.testing.tmpDir(.{});
    defer tmp1.cleanup();
    const dir1 = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp1.sub_path[0..]});
    defer std.testing.allocator.free(dir1);

    var first: WideSurvivorFixture = undefined;
    try first.init(dir0, 0, 0, 2);
    defer first.deinit();
    var second: WideSurvivorFixture = undefined;
    try second.init(dir1, 0, 1, 2);
    defer second.deinit();

    for ([_]*WideSurvivorFixture{ &first, &second }) |f| {
        for ([_]u8{ 3, 4 }) |lost| {
            f.sets[lost].state += 1;
            _ = try f.ctrl.applyIndexOp(&f.sets[lost], .{
                .create = .{ .compensator = "marker", .payload = "x" },
            });
        }
        try f.apply(0, .{ .isolate = .{ .host_id = 3, .lost_host_state_id = 1 } }, 1);
        try f.apply(0, .{ .isolate = .{ .host_id = 4, .lost_host_state_id = 1 } }, 3);
        f.logic.carrier = .{};
        _ = try f.attachHealthy(1, 1000);
        _ = try f.attachHealthy(2, 1000);
    }

    var tail_first = first.logic.logs[0].status.tail;
    var tail_second = second.logic.logs[0].status.tail;
    file.chainTickAt(&first.frame, 100);
    file.chainTickAt(&second.frame, 100);
    try std.testing.expectEqual(tail_first + 1, first.logic.logs[0].status.tail);
    try std.testing.expectEqual(tail_second + 1, second.logic.logs[0].status.tail);
    const first_a = try survivorChainOpOf(second.logic.logs[0].entry(tail_second));
    const first_b = try survivorChainOpOf(first.logic.logs[0].entry(tail_first));
    const first_lost = switch (first_b) {
        .capture => |record| record.lost_host_id,
        else => return error.ExpectedCapture,
    };
    const second_lost = switch (first_a) {
        .capture => |record| record.lost_host_id,
        else => return error.ExpectedCapture,
    };
    try std.testing.expect(first_lost == 3 or first_lost == 4);
    try std.testing.expect(second_lost == 3 or second_lost == 4);

    tail_first = first.logic.logs[0].status.tail;
    tail_second = second.logic.logs[0].status.tail;
    file.chainTickAt(&first.frame, 200);
    file.chainTickAt(&second.frame, 200);
    try std.testing.expectEqual(tail_first + 1, first.logic.logs[0].status.tail);
    try std.testing.expectEqual(tail_second + 1, second.logic.logs[0].status.tail);
    const next_first = try survivorChainOpOf(first.logic.logs[0].entry(tail_first));
    const next_second = try survivorChainOpOf(second.logic.logs[0].entry(tail_second));
    const next_lost_first = switch (next_first) {
        .capture => |record| record.lost_host_id,
        else => return error.ExpectedCapture,
    };
    const next_lost_second = switch (next_second) {
        .capture => |record| record.lost_host_id,
        else => return error.ExpectedCapture,
    };
    try std.testing.expect(next_lost_first != first_lost);
    try std.testing.expect(next_lost_second != second_lost);
    // Each index thread authored only into its own log.
    try std.testing.expectEqual(@as(u64, 1), first.logic.logs[1].status.tail);
    try std.testing.expectEqual(@as(u64, 1), second.logic.logs[1].status.tail);
    try first.pumpSends();
    try second.pumpSends();
}

test "index restart crash recovery resumes own chain while recovery gate stays closed" {
    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer std.testing.allocator.free(src_dir);
    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer std.testing.allocator.free(tgt_dir);

    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 1, 0, 1);
    defer source.deinit();

    try seedSurvivorDirect(&source, 1, 2);
    try source.apply(1, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 2 } }, 3);
    source.logic.carrier = .{};
    try std.testing.expect(source.logic.isSelfAuthoredChain(1, 0));
    try std.testing.expect(!source.logic.chainOf(1, 0).?.finished);
    try std.testing.expectEqual(@as(u32, 1), state.epochOf(source.sets[1].state));
    try std.testing.expectEqual(@as(u128, 2), source.sets[1].terminal);
    try std.testing.expectEqual(@as(u32, 2), source.sets[1].order.len());

    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 1, 0, 1);
    defer target.deinit();
    try restoreSurvivorSnapshots(&target, &source);

    try std.testing.expect(target.logic.isSelfAuthoredChain(1, 0));
    try std.testing.expect(!target.logic.recoveryDone());
    try std.testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[1].state));
    try std.testing.expectEqual(@as(u128, 2), target.sets[1].terminal);

    const now: u64 = 10_000_000_000;
    _ = try target.attachHealthy(2, now);
    target.logic.beginRestart(1);
    try std.testing.expectEqual(consensus_driver.RestartPhase.finalizing, target.logic.restartPhase());
    try std.testing.expect(target.logic.restart_probe.branch == .immediate_finalization);
    try std.testing.expect(!target.logic.recoveryDone());
    // No second self_isolate was authored; the chain resumes from its applied
    // isolate point.
    try std.testing.expectEqual(@as(u64, 1), target.logic.logs[1].status.tail);

    file.chainTickAt(&target.frame, 100);
    try std.testing.expectEqual(@as(u64, 3), target.logic.logs[1].status.tail);
    try std.testing.expectEqual(state.LogOpTag.base, target.logic.logs[1].entry(1).kind);
    try std.testing.expectEqual(state.LogOpTag.capture, target.logic.logs[1].entry(2).kind);
    try completeOwnRestartChainPlan(&target);
    try std.testing.expectEqual(@as(u32, 0), target.sets[1].order.len());
    try std.testing.expectEqual(@as(usize, 2), target.sets[1].replay_queue.count());
    try std.testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[1].state));

    file.chainTickAt(&target.frame, 200);
    try std.testing.expectEqual(state.LogOpTag.capture_finish, target.logic.logs[1].entry(target.logic.logs[1].status.tail - 1).kind);
    try completeOwnRestartChainPlan(&target);

    try std.testing.expectEqual(consensus_driver.RestartPhase.operational, target.logic.restartPhase());
    try std.testing.expect(target.logic.restart_probe.finalized);
    try std.testing.expect(target.logic.chainOf(1, 0).?.finished);
    try std.testing.expectEqual(@as(u64, 1), target.logic.logs[1].status.tail);
    try std.testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[1].state));
    try std.testing.expectEqual(@as(u128, 2), target.sets[1].terminal);
    try std.testing.expectEqual(@as(usize, 2), target.sets[1].replay_queue.count());
    // Phase 4 owns clearing the recovery gate.
    try std.testing.expect(!target.logic.recoveryDone());
    file.chainTickAt(&target.frame, 300);
    try std.testing.expectEqual(@as(u64, 1), target.logic.logs[1].status.tail);
}

test "index restored finished own chain finalizes idempotently with no chain plan" {
    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer std.testing.allocator.free(src_dir);
    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer std.testing.allocator.free(tgt_dir);

    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 1, 0, 1);
    defer source.deinit();

    const new_epoch_start = state.atEpochStart(@as(u128, 3), 1);
    const finish_slice = new_epoch_start + 2;
    source.sets[1].terminal = 2;
    source.sets[1].state = new_epoch_start;
    const registry = try source.logic.logs[1].registry.getOrPut(.{ .host = 1, .epoch = 0 });
    registry.value_ptr.* = .{ .host = 1, .epoch = 0, .slice = 2, .decided = true };
    const chain = try source.logic.logs[1].chains.getOrPut(.{ .lost_host = 1, .epoch = 0 });
    chain.value_ptr.* = .{
        .terminal = 2,
        .position = 1,
        .last_host = 1,
        .last_state = finish_slice,
        .finished = true,
    };
    try chain.value_ptr.members.append(source.ctrl.allocator, 1);
    try chain.value_ptr.members.append(source.ctrl.allocator, finish_slice);

    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 1, 0, 1);
    defer target.deinit();
    try restoreSurvivorSnapshots(&target, &source);

    try std.testing.expect(target.logic.isSelfAuthoredChain(1, 0));
    try std.testing.expect(target.logic.chainOf(1, 0).?.finished);
    const members_before = target.logic.chainOf(1, 0).?.members.items.len;

    target.logic.beginRestart(1);
    try std.testing.expectEqual(consensus_driver.RestartPhase.operational, target.logic.restartPhase());
    try std.testing.expect(target.logic.restart_probe.finalized);
    try std.testing.expect(target.logic.restart_probe.branch == .immediate_finalization);
    try std.testing.expect(!target.logic.recoveryDone());
    try std.testing.expectEqual(@as(u64, 1), target.logic.logs[1].status.tail);
    try std.testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[1].state));
    try std.testing.expectEqual(@as(u128, 2), target.sets[1].terminal);

    // Repeated finalization and chain passes drive nothing and emit no
    // duplicate finish: the restored chain keeps its finished shape.
    target.logic.restartFinalized();
    target.logic.restartCaptureFinish(1);
    target.logic.reconcileRestart(0);
    try std.testing.expectEqual(consensus_driver.RestartPhase.operational, target.logic.restartPhase());
    file.chainTickAt(&target.frame, 100);
    try std.testing.expectEqual(@as(u64, 1), target.logic.logs[1].status.tail);
    try std.testing.expectEqual(members_before, target.logic.chainOf(1, 0).?.members.items.len);
    try std.testing.expect(target.logic.chainOf(1, 0).?.finished);
    try std.testing.expect(!target.logic.recoveryDone());
}

const restart_phases = [_]consensus_driver.RestartPhase{
    .isolating,
    .awaiting_capture,
    .finalizing,
    .awaiting_finalize,
};

test "restart phases suppress compensation, session wheel, chain, and deliveries" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    try fx.install(1, null);

    const queued_id = try createSession(&fx, deadline, "queued");
    const wheel_id = try createSession(&fx, deadline, "wheel");
    const deliver_id = try createSession(&fx, deadline, "deliver");

    // A pending outbound delivery (record applied, not yet pumped) and a due
    // replay-queue head plus an abandoned active session on the pulse wheel.
    try compensateQueued(&fx, deliver_id, 1000);
    const repeat_seq = try fx.logic.onMutation(0, .{ .repeat = .{
        .session_id = queued_id,
        .retry_time = 1,
        .attempted = false,
    } });
    file.commitPlans(&fx.frame, 0, repeat_seq.slice());
    file.finishBatch(&fx.frame, 0);
    try testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    const head = (try fx.frame.peekDueHead(0)) orelse return error.MissingDueHead;
    const wheel_session = fx.set.sessions.get(wheel_id) orelse return error.MissingSession;
    wheel_session.last_active_ns = 1;

    for (restart_phases) |phase| {
        fx.logic.beginRestart(0);
        fx.logic.restart.phase = phase;
        try testing.expect(fx.logic.restartBackgroundSuppressed());

        const tail_before = fx.logic.logs[0].status.tail;
        const queue_before = fx.set.replay_queue.count();
        const sessions_before = fx.set.sessions.count();

        file.compensationTick(&fx.frame);
        try testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);
        try testing.expect((try fx.logic.onWheelTicker(0, head, .suitable)) == null);
        file.chainTickAt(&fx.frame, resources.nowRealtimeNs());
        try testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);
        file.onWheelDue(&fx.frame);
        file.onWheelTick(&fx.frame);
        try testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);

        // The session pulse wheel does not expire the abandoned session.
        var i: usize = 0;
        while (i < 8) : (i += 1) file.tickSessionWheel(&fx.frame, zigring.monotonicNs());
        try testing.expect(fx.set.sessions.get(wheel_id) != null);
        try testing.expectEqual(sessions_before, fx.set.sessions.count());
        try testing.expectEqual(queue_before, fx.set.replay_queue.count());

        // The pending compensated delivery is not started or sent.
        file.drainClientConns(&fx.frame);
        try testing.expectEqual(@as(usize, 0), fx.frame.pool.?.delivery_len);
        try testing.expect(fx.frame.pool.?.findDelivery(1000) == null);
        try testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);
    }

    // Once operational, the same background work resumes: compensation plans
    // a record and the pending delivery starts.
    fx.logic.restart.phase = .operational;
    file.syncClientReadiness(&fx.frame);
    try testing.expect(fx.ctrl.acceptsClient(0));
    const tail_before = fx.logic.logs[0].status.tail;
    file.compensationTick(&fx.frame);
    try testing.expect(fx.logic.logs[0].status.tail > tail_before);
    file.drainClientConns(&fx.frame);
    try testing.expect(fx.frame.pool.?.delivery_len != 0);
    try testing.expect(fx.frame.pool.?.findDelivery(1000) != null);
}

test "restart phases suppress survivor chain ticking and survivor scheduling" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    try seedSurvivorDirect(&f, 1, 1);
    try f.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1);
    f.logic.carrier = .{};
    _ = try f.attachHealthy(2, zigring.monotonicNs());

    const log = &f.logic.logs[0];
    const chain_tail = log.status.tail;
    for (restart_phases) |phase| {
        f.logic.beginRestart(0);
        f.logic.restart.phase = phase;
        const before = log.status.tail;
        file.chainTickAt(&f.frame, 100);
        file.onWheelDue(&f.frame);
        file.onWheelTick(&f.frame);
        try testing.expectEqual(before, log.status.tail);
        try testing.expectEqual(@as(u32, 1), f.sets[1].order.len());
        try testing.expectEqual(@as(usize, 0), f.sets[0].replay_queue.count());
    }
    f.logic.restart.phase = .operational;
    file.chainTickAt(&f.frame, 100);
    try testing.expectEqual(chain_tail + 1, log.status.tail);
    try f.pumpSends();

    var s_tmp = std.testing.tmpDir(.{});
    defer s_tmp.cleanup();
    const s_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{s_tmp.sub_path[0..]});
    defer testing.allocator.free(s_dir);

    var g: SurvivorFixture = undefined;
    try g.init(s_dir, 0, 0, 1);
    defer g.deinit();

    const window_ns: u64 = @intCast(g.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    _ = try g.attachHealthy(1, now);
    _ = try g.attachFailed(2, now - window_ns);

    for (restart_phases) |phase| {
        g.logic.beginRestart(0);
        g.logic.restart.phase = phase;
        file.sweepLinkSilence(&g.frame, now);
        try testing.expectEqual(@as(u64, 1), g.logic.logs[0].status.tail);
        try testing.expectEqual(@as(usize, 0), g.logic.isolation.targets.items.len);
        const view = consensus_driver.SurvivorView{};
        try testing.expect((try g.logic.onSurvivorTick(view, now)) == null);
    }
}

test "restart phases suppress survivor recovery scheduling" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    const now: u64 = 10_000_000_000;
    _ = try f.attachHealthy(1, now);
    _ = try f.attachHealthy(2, now);

    f.logic.beginRecovery();
    for (restart_phases) |phase| {
        f.logic.beginRestart(0);
        f.logic.restart.phase = phase;
        file.resumeSurvivorChains(&f.frame, now);
        try testing.expect(!f.logic.recoveryDone());
    }
    f.logic.restart.phase = .operational;
    file.resumeSurvivorChains(&f.frame, now);
    try testing.expect(f.logic.recoveryDone());
}

test "restart suppression and client readiness are per index thread" {
    const testing = std.testing;

    var tmp0 = std.testing.tmpDir(.{});
    defer tmp0.cleanup();
    const dir0 = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp0.sub_path[0..]});
    defer testing.allocator.free(dir0);
    var tmp1 = std.testing.tmpDir(.{});
    defer tmp1.cleanup();
    const dir1 = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp1.sub_path[0..]});
    defer testing.allocator.free(dir1);

    var first: SurvivorFixture = undefined;
    try first.init(dir0, 0, 0, 2);
    defer first.deinit();
    var second: SurvivorFixture = undefined;
    try second.init(dir1, 0, 1, 2);
    defer second.deinit();

    const window_ns: u64 = @intCast(first.cfg.isolation_window_ms.value());
    const now: u64 = 10_000_000_000;
    for ([_]*SurvivorFixture{ &first, &second }) |f| {
        _ = try f.attachHealthy(1, now);
        _ = try f.attachFailed(2, now - window_ns);
        f.ctrl.setClientAccepting(f.frame.index_idx, false);
        f.ctrl.setPeerAccepting(f.frame.index_idx, true);
    }

    // Index 0 is in a non-operational restart; index 1 is cold/idle.
    first.logic.beginRestart(0);
    first.logic.restart.phase = .isolating;
    file.sweepLinkSilence(&first.frame, now);
    file.sweepLinkSilence(&second.frame, now);
    try testing.expectEqual(@as(u64, 1), first.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 0), first.logic.isolation.targets.items.len);
    try testing.expectEqual(@as(u64, 2), second.logic.logs[0].status.tail);

    file.syncClientReadiness(&first.frame);
    file.syncClientReadiness(&second.frame);
    try testing.expect(!first.ctrl.acceptsClient(0));
    try testing.expect(first.ctrl.acceptsPeer(0));
    try testing.expect(second.ctrl.acceptsClient(1));
    try testing.expect(second.ctrl.acceptsPeer(1));

    // The restarted index opens its client gate only at `.operational`.
    for (restart_phases) |phase| {
        first.logic.restart.phase = phase;
        file.syncClientReadiness(&first.frame);
        try testing.expect(!first.ctrl.acceptsClient(0));
        try testing.expect(first.ctrl.acceptsPeer(0));
    }
    first.logic.restart.phase = .operational;
    file.syncClientReadiness(&first.frame);
    try testing.expect(first.ctrl.acceptsClient(0));
    try first.pumpSends();
    try second.pumpSends();
}

test "restart non-operational phase refuses index client links even if gate is stale" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();
    f.logic.beginRestart(0);
    f.logic.restart.phase = .awaiting_capture;
    f.ctrl.setClientAccepting(0, true);

    const pair = try socketPair();
    var handed = f.ctrl.adoptSocket(pair[0]);
    var watcher = f.ctrl.adoptSocket(pair[1]);
    defer f.ctrl.closeSocket(&watcher);

    file.onClientLink(&f.frame, .{ .fd = f.ctrl.takeSocket(&handed), .index_idx = 0 });
    try testing.expect(!handed.isHeld());
    try testing.expect(try file.readsEndOfStream(f.ctrl.borrowSocket(&watcher)));
}

test "peer link handshakes are accepted during every non-operational restart phase" {
    const testing = std.testing;

    for (restart_phases) |phase| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        defer testing.allocator.free(dir);

        var f: SurvivorFixture = undefined;
        try f.init(dir, 0, 0, 1);
        defer f.deinit();

        f.logic.beginRestart(0);
        f.logic.restart.phase = phase;
        f.ctrl.setPeerAccepting(0, true);
        f.ctrl.setClientAccepting(0, false);

        const pair = try socketPair();
        defer _ = std.os.linux.close(pair[1]);
        file.onPeerLink(&f.frame, .{
            .fd = pair[0],
            .host_idx = 1,
            .index_idx = 0,
            .version = cluster_transport.VERSION,
            .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
            .source_ok = true,
        });
        const entry = f.ctrl.link_tables[0].get(1) orelse return error.MissingLinkEntry;
        try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
        var buf: [cluster_transport.REPLY_LEN]u8 = undefined;
        const got = try std.posix.read(pair[1], &buf);
        try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);
        try testing.expectEqual(cluster_transport.Verdict.ok, (try cluster_transport.decodeReply(&buf)).verdict);

        const cqe = file.cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.GreetingCqeTimeout;
        file.stepCQE(&f.frame, cqe);
        try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
        try testing.expect(!f.ctrl.acceptsClient(0));
        try testing.expect(f.ctrl.acceptsPeer(0));
        file.cancelKeepalive(&f.frame, entry);
        f.ctrl.closeSocket(&entry.fd);
    }
}

test "peer record apply and consensus voting continue during restart suppression" {
    const testing = std.testing;

    for (restart_phases) |phase| {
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

        replica.logic.beginRestart(1);
        replica.logic.restart.phase = phase;
        replica.ctrl.setPeerAccepting(replica.frame.index_idx, true);
        replica.ctrl.setClientAccepting(replica.frame.index_idx, true);
        try testing.expect(replica.logic.restartBackgroundSuppressed());
        try testing.expect(!replica.logic.clientReady());

        file.recordClientOp(&author.frame, author.frame.pool.?, 0, .{
            .op = .create,
            .args = .{ .create = .{
                .correlation_id = 1,
                .compensator = "marker",
                .payload = "peer",
            } },
        });

        var record: [cluster_transport.FRAME_CAP]u8 = undefined;
        var successor: [cluster_transport.FRAME_CAP]u8 = undefined;
        try testing.expect(file.pumpSends(&author.frame, to_replica, deadline));
        const record_len = try file.readFrame(outward[1], &record);
        const successor_len = try file.readFrame(outward[1], &successor);
        try testing.expectEqual(cluster_transport.OP_CREATE, record[21]);
        try testing.expectEqual(cluster_transport.OP_NOP, successor[21]);

        try to_author.reorder.push(0, record[0..record_len]);
        file.drainFrames(&replica.frame, to_author);
        try testing.expectEqual(@as(u64, 2), replica.logic.logs[0].status.tail);
        try testing.expectEqual(state.OpStatus.none, replica.logic.logs[0].statusAt(1).status);

        try to_author.reorder.push(1, successor[0..successor_len]);
        file.drainFrames(&replica.frame, to_author);
        try testing.expectEqual(@as(u64, 3), replica.logic.logs[0].status.tail);

        // The suppressed replica still votes on the inbound peer record.
        var vote: [cluster_transport.FRAME_CAP]u8 = undefined;
        try testing.expect(file.pumpSends(&replica.frame, to_author, deadline));
        const vote_len = try file.readFrame(inward[1], &vote);
        try testing.expectEqual(cluster_transport.OP_DECISION, vote[21]);
        try to_replica.reorder.push(0, vote[0..vote_len]);
        file.drainFrames(&author.frame, to_replica);
        try testing.expectEqual(@as(usize, 1), author.frame.data_sets[0].sessions.count());
        try testing.expectEqual(@as(u128, 1), author.frame.data_sets[0].state);

        // The author's carrier applies the replicated record on the suppressed
        // replica too, while its restart phase stays non-operational.
        var carrier: [cluster_transport.FRAME_CAP]u8 = undefined;
        try testing.expect(file.pumpSends(&author.frame, to_replica, deadline));
        const carrier_len = try file.readFrame(outward[1], &carrier);
        try testing.expectEqual(cluster_transport.OP_NOP, carrier[21]);
        try to_author.reorder.push(2, carrier[0..carrier_len]);
        file.drainFrames(&replica.frame, to_author);
        try testing.expectEqual(@as(usize, 1), replica.frame.data_sets[0].sessions.count());
        try testing.expectEqual(author.frame.data_sets[0].state, replica.frame.data_sets[0].state);
        try testing.expect(replica.logic.restartBackgroundSuppressed());
        try testing.expect(!replica.ctrl.acceptsClient(replica.frame.index_idx));
        try testing.expect(replica.ctrl.acceptsPeer(replica.frame.index_idx));
    }
}

test "client readiness turns on automatically when the index reaches operational" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    fx.ctrl.setClientAccepting(fx.frame.index_idx, false);
    fx.ctrl.setPeerAccepting(fx.frame.index_idx, true);
    fx.logic.beginRestart(0);
    fx.logic.restart.phase = .finalizing;

    // While non-operational, a wheel pass keeps the client gate closed and
    // the peer gate open.
    file.onWheelTick(&fx.frame);
    try testing.expect(!fx.ctrl.acceptsClient(fx.frame.index_idx));
    try testing.expect(fx.ctrl.acceptsPeer(fx.frame.index_idx));

    // Reaching `.operational` turns readiness on through the production wheel
    // path without a separate gate write.
    fx.logic.restartFinalized();
    try testing.expect(fx.logic.restartPhase() == .operational);
    file.onWheelTick(&fx.frame);
    try testing.expect(fx.ctrl.acceptsClient(fx.frame.index_idx));
    try testing.expect(fx.ctrl.acceptsPeer(fx.frame.index_idx));
}

test "dev mode client readiness opens immediately after recovery" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .idle), fx.logic.restartPhase());
    try testing.expect(fx.logic.clientReady());
    fx.ctrl.setClientAccepting(fx.frame.index_idx, false);
    fx.ctrl.setPeerAccepting(fx.frame.index_idx, true);
    file.syncClientReadiness(&fx.frame);
    try testing.expect(fx.ctrl.acceptsClient(fx.frame.index_idx));
    // Client readiness never touches the independent peer gate.
    try testing.expect(fx.ctrl.acceptsPeer(fx.frame.index_idx));
}

// ============================================================================
// Phase 4: per-index startup order, restart wiring and lifecycle events
// ============================================================================

const StartupLogCapture = struct {
    file_fd: posix.fd_t,
    saved_fd: posix.fd_t,
    active: bool = true,

    fn begin() !StartupLogCapture {
        const raw = std.os.linux.memfd_create("mpy6a-startup-test", 0);
        const mem_errno = std.os.linux.errno(raw);
        if (mem_errno != .SUCCESS) return std.posix.unexpectedErrno(mem_errno);
        const file_fd: posix.fd_t = @intCast(raw);
        errdefer _ = std.os.linux.close(file_fd);

        const saved_raw = std.os.linux.dup(2);
        const dup_errno = std.os.linux.errno(saved_raw);
        if (dup_errno != .SUCCESS) return std.posix.unexpectedErrno(dup_errno);
        const saved_fd: posix.fd_t = @intCast(saved_raw);
        errdefer _ = std.os.linux.close(saved_fd);

        const replaced = std.os.linux.dup2(file_fd, 2);
        const replace_errno = std.os.linux.errno(replaced);
        if (replace_errno != .SUCCESS) return std.posix.unexpectedErrno(replace_errno);
        return .{ .file_fd = file_fd, .saved_fd = saved_fd };
    }

    fn restore(self: *StartupLogCapture) !void {
        if (!self.active) return;
        const replaced = std.os.linux.dup2(self.saved_fd, 2);
        const errno = std.os.linux.errno(replaced);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        _ = std.os.linux.close(self.saved_fd);
        self.active = false;
    }

    fn finish(self: *StartupLogCapture) ![]u8 {
        try self.restore();
        defer _ = std.os.linux.close(self.file_fd);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(std.testing.allocator);
        var buf: [4096]u8 = undefined;
        var offset: usize = 0;
        while (true) {
            const res = std.os.linux.pread(self.file_fd, &buf, buf.len, @intCast(offset));
            const errno = std.os.linux.errno(res);
            if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
            if (res == 0) break;
            try out.appendSlice(std.testing.allocator, buf[0..res]);
            offset += res;
        }
        return out.toOwnedSlice(std.testing.allocator);
    }

    fn cancel(self: *StartupLogCapture) void {
        if (!self.active) return;
        _ = std.os.linux.dup2(self.saved_fd, 2);
        _ = std.os.linux.close(self.saved_fd);
        _ = std.os.linux.close(self.file_fd);
        self.active = false;
    }
};

const StartupLogRecord = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn deinit(self: *StartupLogRecord) void {
        self.parsed.deinit();
    }

    fn field(self: *const StartupLogRecord, name: []const u8) ?std.json.Value {
        return self.parsed.value.object.get(name);
    }

    fn text(self: *const StartupLogRecord, name: []const u8) ?[]const u8 {
        const value = self.field(name) orelse return null;
        return switch (value) {
            .string => |s| s,
            else => null,
        };
    }

    fn number(self: *const StartupLogRecord, name: []const u8) ?u64 {
        const value = self.field(name) orelse return null;
        return switch (value) {
            .integer => |i| if (i >= 0) @intCast(i) else null,
            else => null,
        };
    }

    fn boolean(self: *const StartupLogRecord, name: []const u8) ?bool {
        const value = self.field(name) orelse return null;
        return switch (value) {
            .bool => |b| b,
            else => null,
        };
    }

    fn eventName(self: *const StartupLogRecord) ?[]const u8 {
        return self.text("event");
    }
};

fn parseStartupLogRecords(text: []const u8) ![]StartupLogRecord {
    var records: std.ArrayList(StartupLogRecord) = .empty;
    errdefer {
        for (records.items) |*record| record.deinit();
        records.deinit(std.testing.allocator);
    }

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0) continue;
        try std.testing.expectEqual(@as(u8, '{'), line[0]);
        try std.testing.expectEqual(@as(u8, '}'), line[line.len - 1]);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        try std.testing.expect(parsed.value == .object);
        try records.append(std.testing.allocator, .{ .parsed = parsed });
    }
    return records.toOwnedSlice(std.testing.allocator);
}

fn freeStartupLogRecords(records: []StartupLogRecord) void {
    for (records) |*record| record.deinit();
    std.testing.allocator.free(records);
}

/// Typed logger byte slices land in the JSON sink as base64 strings. Compare
/// the expected readable text after decoding, while still accepting plain
/// strings for fields already emitted as `ValueKind.string`.
fn expectLogTextEquals(record: *const StartupLogRecord, name: []const u8, expected: []const u8) !void {
    const raw = record.text(name) orelse return error.MissingField;
    if (std.mem.eql(u8, raw, expected)) return;
    var buf: [128]u8 = undefined;
    const size = std.base64.standard.Decoder.calcSizeForSlice(raw) catch return error.TestExpectedEqual;
    if (size > buf.len) return error.TestUnexpectedResult;
    try std.base64.standard.Decoder.decode(buf[0..size], raw);
    try std.testing.expectEqualStrings(expected, buf[0..size]);
}

fn expectStartupRecoveryRecord(
    record: *const StartupLogRecord,
    ring_idx: u64,
    index_idx: u64,
    host_id: u64,
    state_text: []const u8,
    epoch: u64,
    durable: bool,
    phase: []const u8,
) !void {
    try std.testing.expectEqualStrings("startup_recovery", record.eventName() orelse return error.MissingEvent);
    try std.testing.expectEqualStrings("startup_recovery", record.text("message") orelse "startup_recovery");
    try std.testing.expectEqual(ring_idx, record.number("ring_idx") orelse return error.MissingRingIdx);
    try std.testing.expectEqual(index_idx, record.number("index_idx") orelse return error.MissingIndexIdx);
    try std.testing.expectEqual(host_id, record.number("host_id") orelse return error.MissingHostId);
    try std.testing.expectEqualStrings(state_text, record.text("state") orelse return error.MissingState);
    try std.testing.expectEqual(epoch, record.number("epoch") orelse return error.MissingEpoch);
    try std.testing.expectEqual(durable, record.boolean("durable_prior_state") orelse return error.MissingDurable);
    try std.testing.expectEqualStrings(phase, record.text("restart_phase") orelse return error.MissingPhase);
}

/// Writes `source`'s per-host data sets and consensus sections as recoverable
/// snapshot/registry/empty-WAL pairs in `target`'s index directory.
fn writeRecoveredStartupPairs(target: *SurvivorFixture, source: *SurvivorFixture) !void {
    const allocator = std.testing.allocator;
    const index_idx = target.frame.index_idx;
    try target.ctrl.ensureIndexDir(index_idx);
    const dir = try target.ctrl.indexDirPath(index_idx);
    defer allocator.free(dir);

    for (0..source.sets.len) |host| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const persisted = try source.ctrl.cloneLogPersisted(
            source.logic.logs,
            @intCast(host),
            arena.allocator(),
        );
        var dump: std.ArrayList(u8) = .empty;
        defer dump.deinit(allocator);
        try source.ctrl.dumpIndexState(&source.sets[host], &persisted, &dump);

        const tag = source.sets[host].state;
        const snapshot_path = try wal.snapshotPath(allocator, dir, @intCast(host), index_idx, tag);
        defer allocator.free(snapshot_path);
        try target.ctrl.writeSnapshotDump(snapshot_path, dump.items);

        const wal_path = try wal.walPath(allocator, dir, @intCast(host), index_idx, tag);
        defer allocator.free(wal_path);
        const fd = try createWalFile(wal_path);
        _ = std.os.linux.close(fd);

        try target.ctrl.rewriteRegistry(index_idx, .{
            .host_idx = @intCast(host),
            .snapshot_path = @constCast(snapshot_path),
            .wal_path = @constCast(wal_path),
            .state = tag,
        });
    }
}

/// Runs the production per-pair recovery boundary for every host pair of the
/// target index thread, gathers consensus tails and calls `recover` once, then
/// returns the aggregated durable-prior-state outcome.
fn recoverStartupPairs(target: *SurvivorFixture) !snapshot.RecoveryOutcome {
    target.logic.beginRecovery();
    var outcome: snapshot.RecoveryOutcome = .{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tails: std.ArrayList(consensus_driver.RecoveryTail) = .empty;
    defer tails.deinit(std.testing.allocator);
    const hosts = target.cfg.wal.hosts();
    for (0..hosts) |host| {
        const tail = try snapshot.recoverPairIntoWithOutcomeAndTails(
            &target.ctrl,
            &target.ctrl.rings[1],
            &target.logger.logger,
            target.frame.index_idx,
            @intCast(host),
            &target.sets[host],
            target.consensus.logs,
            &outcome,
            arena.allocator(),
        );
        if (tail) |value| try tails.append(std.testing.allocator, value);
    }
    try target.logic.recover(tails.items);
    return outcome;
}

fn encodeTestLogBody(
    dst: []u8,
    op: consensus_driver.LogOp,
    envelope: ?consensus_driver.Envelope,
) ![]u8 {
    var w = binary.Writer.init(dst);
    try consensus_driver.encodeLogBody(&w, op, envelope);
    return dst[0..w.pos];
}

fn writeTaggedTestRecord(
    writer: *wal.WalWriteFile,
    op: consensus_driver.LogOp,
    slice: u128,
    position: u64,
    status: wal.ConsensusStatus,
    body_buf: []u8,
) !void {
    const body = try encodeTestLogBody(body_buf, op, null);
    _ = try wal.appendConsensusRecord(std.testing.allocator, writer, .{
        .kind = .record,
        .slice = slice,
        .position = position,
        .status = status,
        .body = body,
    });
}

fn writeTaggedTestVerdict(
    writer: *wal.WalWriteFile,
    slice: u128,
    position: u64,
    status: wal.ConsensusStatus,
) !void {
    _ = try wal.appendConsensusVerdict(std.testing.allocator, writer, .{
        .kind = .verdict,
        .slice = slice,
        .position = position,
        .status = status,
        .body = &.{},
    });
}

fn latestOwnLogOp(f: *SurvivorFixture) !consensus_driver.LogOp {
    const own: u8 = @intCast(f.cfg.host_index);
    const log = &f.logic.logs[own];
    if (log.status.tail <= log.status.head) return error.NoLogEntry;
    return survivorChainOpOf(log.entry(log.status.tail - 1));
}

test "startup entry condition requires clustered durable prior state" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    // Dev mode (cluster absent, single host) never enters the restart state
    // machine even with durable prior state.
    var dev: ClientFixture = undefined;
    try dev.init(dir);
    defer dev.deinit();
    try testing.expect(!file.restartEntryCondition(&dev.ctrl, .{ .durable_prior_state = true }));
    try testing.expect(!file.restartEntryCondition(&dev.ctrl, .{}));

    // A single-host group is unchanged even if a cluster block is presented.
    var sh_tmp = std.testing.tmpDir(.{});
    defer sh_tmp.cleanup();
    const sh_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{sh_tmp.sub_path[0..]});
    defer testing.allocator.free(sh_dir);
    var sh_cfg = try file.testConfig(sh_dir, 1, 0, .{});
    sh_cfg.cluster = .{ .peer_port = 7001, .peers = &[_][]const u8{""} };
    var sh_ctrl: resources.Controller = undefined;
    try sh_ctrl.init(testing.allocator, &sh_cfg);
    defer sh_ctrl.deinit();
    try testing.expect(!file.restartEntryCondition(&sh_ctrl, .{ .durable_prior_state = true }));

    // A clustered group enters only when recovery found durable prior state.
    var c_tmp = std.testing.tmpDir(.{});
    defer c_tmp.cleanup();
    const c_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{c_tmp.sub_path[0..]});
    defer testing.allocator.free(c_dir);
    var clustered: SurvivorFixture = undefined;
    try clustered.init(c_dir, 0, 0, 1);
    defer clustered.deinit();
    try testing.expect(!file.restartEntryCondition(&clustered.ctrl, .{}));
    try testing.expect(file.restartEntryCondition(&clustered.ctrl, .{ .durable_prior_state = true }));
}

test "cold start emits no restart phase or isolate and opens clients immediately" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    f.ctrl.setClientAccepting(f.frame.index_idx, false);
    f.ctrl.setPeerAccepting(f.frame.index_idx, true);

    var capture = try StartupLogCapture.begin();
    defer capture.cancel();

    file.beginIndexStartup(&f.frame, .{});
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .idle), f.logic.restartPhase());
    try testing.expect(!f.frame.restart_armed);
    // Client readiness follows the idle/operational phase immediately after
    // recovery, not the diagnostic event.
    file.syncClientReadiness(&f.frame);
    try testing.expect(f.ctrl.acceptsClient(f.frame.index_idx));
    try testing.expect(f.ctrl.acceptsPeer(f.frame.index_idx));

    const tail_before = f.logic.logs[0].status.tail;
    file.onWheelTick(&f.frame);
    try testing.expectEqual(tail_before, f.logic.logs[0].status.tail);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .idle), f.logic.restartPhase());

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const records = try parseStartupLogRecords(text);
    defer freeStartupLogRecords(records);

    var startup_count: usize = 0;
    var self_isolate_count: usize = 0;
    for (records) |*record| {
        if (record.eventName()) |name| {
            if (std.mem.eql(u8, name, "startup_recovery")) {
                try expectStartupRecoveryRecord(record, 1, 0, 0, "0", 0, false, "idle");
                startup_count += 1;
            }
            if (std.mem.eql(u8, name, "self_isolate")) self_isolate_count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), startup_count);
    try testing.expectEqual(@as(usize, 0), self_isolate_count);
}

test "durable prior state begins restart after recovery before link readiness and emits startup_recovery" {
    const testing = std.testing;

    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);
    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);

    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();
    try seedSurvivorDirect(&source, 0, 2);

    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try writeRecoveredStartupPairs(&target, &source);
    const outcome = try recoverStartupPairs(&target);
    try testing.expect(outcome.durable_prior_state);
    try testing.expectEqual(@as(u128, 2), target.sets[0].state);
    try testing.expectEqual(@as(usize, 2), target.sets[0].sessions.count());
    try testing.expect(!target.logic.recoveryDone());

    target.ctrl.setClientAccepting(target.frame.index_idx, false);
    target.ctrl.setPeerAccepting(target.frame.index_idx, true);

    var capture = try StartupLogCapture.begin();
    defer capture.cancel();

    file.beginIndexStartup(&target.frame, outcome);
    try testing.expect(target.frame.restart_armed);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), target.logic.restartPhase());
    try testing.expectEqual(@as(u8, 0), target.logic.restart.host);
    try testing.expectEqual(@as(u32, 1), target.logic.restart.epoch);
    try testing.expectEqual(@as(u128, 2), target.logic.restartIsolate(0).lost_host_state_id);

    // No links are ready yet: the thread stays in .isolating and plans no
    // restartIsolate without its link view reaching quorum.
    file.syncClientReadiness(&target.frame);
    try testing.expect(!target.ctrl.acceptsClient(target.frame.index_idx));
    const tail_before = target.logic.logs[0].status.tail;
    file.onWheelTick(&target.frame);
    try testing.expectEqual(tail_before, target.logic.logs[0].status.tail);
    try testing.expectEqual(consensus_driver.RestartBranch.undecided, target.logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 1), target.logic.restart_probe.attempt_pass);
    try testing.expectEqual(@as(u32, 1), target.logic.restart_probe.retry_backoff_ticks);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const records = try parseStartupLogRecords(text);
    defer freeStartupLogRecords(records);

    var startup_count: usize = 0;
    var self_isolate_count: usize = 0;
    for (records) |*record| {
        if (record.eventName()) |name| {
            if (std.mem.eql(u8, name, "startup_recovery")) {
                try expectStartupRecoveryRecord(record, 1, 0, 0, "2", 0, true, "isolating");
                startup_count += 1;
            }
            if (std.mem.eql(u8, name, "self_isolate")) self_isolate_count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), startup_count);
    try testing.expectEqual(@as(usize, 0), self_isolate_count);
}

test "restart wheel does not plan without quorum and paces transient retries without branch change" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    f.sets[0].state = 2;
    f.ctrl.setClientAccepting(f.frame.index_idx, false);
    file.beginIndexStartup(&f.frame, .{ .durable_prior_state = true });
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), f.logic.restartPhase());

    // Two wheel passes without quorum: no isolate is planned, the retry
    // backoff grows, and the branch stays undecided.
    const tail_before = f.logic.logs[0].status.tail;
    file.onWheelTick(&f.frame);
    file.onWheelTick(&f.frame);
    try testing.expectEqual(tail_before, f.logic.logs[0].status.tail);
    try testing.expectEqual(consensus_driver.RestartBranch.undecided, f.logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 2), f.logic.restart_probe.attempt_pass);
    try testing.expectEqual(@as(u32, 2), f.logic.restart_probe.retry_backoff_ticks);
    try testing.expect(f.logic.restart_probe.retry_backoff_ticks <= consensus_driver.retry_backoff_cap);

    // Quorum returns; bounded pacing holds the next pass, the following pass
    // plans the own isolate once.
    _ = try f.attachHealthy(2, zigring.monotonicNs());
    file.onWheelTick(&f.frame);
    try testing.expectEqual(tail_before, f.logic.logs[0].status.tail);
    file.onWheelTick(&f.frame);
    try testing.expectEqual(tail_before + 1, f.logic.logs[0].status.tail);
    const planned = try latestOwnLogOp(&f);
    switch (planned) {
        .isolate => |record| {
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(@as(u128, 2), record.lost_host_state_id);
        },
        else => return error.ExpectedIsolate,
    }
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), f.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.undecided, f.logic.restart_probe.branch);

    // A lost delivery task is transient: the probe retires the plan for a paced
    // retry of the same cutoff without selecting a branch.
    const planned_pos = f.logic.restart_probe.planned_isolate_position orelse return error.MissingPlanPosition;
    f.logic.onLostTask(0, planned_pos, 2);
    f.logic.onLostTask(0, planned_pos, 2);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), f.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.undecided, f.logic.restart_probe.branch);
    try testing.expectEqual(@as(?u64, null), f.logic.restart_probe.planned_isolate_position);

    file.onWheelTick(&f.frame);
    const retried = try latestOwnLogOp(&f);
    switch (retried) {
        .isolate => |record| {
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(@as(u128, 2), record.lost_host_state_id);
        },
        else => return error.ExpectedIsolate,
    }
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), f.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.undecided, f.logic.restart_probe.branch);

    // An inflight timeout is transient too: rejected on the inflight tick,
    // retried on a later wheel tick with the same cutoff and branch.
    f.frame.inflight_tick = f.cfg.inflight_timeout_ticks + 1;
    file.onInflightTick(&f.frame);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), f.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.undecided, f.logic.restart_probe.branch);
    try testing.expectEqual(@as(?u64, null), f.logic.restart_probe.planned_isolate_position);

    file.onWheelTick(&f.frame);
    const after_timeout = try latestOwnLogOp(&f);
    switch (after_timeout) {
        .isolate => |record| {
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(@as(u128, 2), record.lost_host_state_id);
        },
        else => return error.ExpectedIsolate,
    }
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), f.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.undecided, f.logic.restart_probe.branch);
    try f.pumpSends();
}

test "startup fast restart orders recovery, beginRestart, quorum isolate, branch event, finalization, then survivor gate" {
    const testing = std.testing;

    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);
    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);

    // Recovered durable state: two active own sessions plus an unfinished
    // survivor chain for another lost host (host 1) on the own log.
    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();
    try seedSurvivorDirect(&source, 0, 2);
    try seedSurvivorDirect(&source, 1, 1);
    try source.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1);
    source.logic.carrier = .{};

    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try writeRecoveredStartupPairs(&target, &source);
    const outcome = try recoverStartupPairs(&target);
    try testing.expect(outcome.durable_prior_state);
    try testing.expectEqual(@as(u128, 2), target.sets[0].state);
    try testing.expectEqual(@as(usize, 2), target.sets[0].sessions.count());
    try testing.expect(target.logic.chainOf(1, 0) != null);
    try testing.expect(!target.logic.chainOf(1, 0).?.finished);
    try testing.expect(!target.logic.recoveryDone());

    target.ctrl.setClientAccepting(target.frame.index_idx, false);
    target.ctrl.setPeerAccepting(target.frame.index_idx, true);

    var capture = try StartupLogCapture.begin();
    defer capture.cancel();

    file.beginIndexStartup(&target.frame, outcome);
    file.syncClientReadiness(&target.frame);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), target.logic.restartPhase());
    try testing.expect(!target.ctrl.acceptsClient(target.frame.index_idx));

    // Quorum-gated isolate: no plan without quorum, then one planned and
    // committed through the normal mutation/publication path.
    const before_quorum = target.logic.logs[0].status.tail;
    file.onWheelTick(&target.frame);
    try testing.expectEqual(before_quorum, target.logic.logs[0].status.tail);
    const now = zigring.monotonicNs();
    _ = try target.attachHealthy(2, now);
    file.onWheelTick(&target.frame);
    try testing.expectEqual(before_quorum + 1, target.logic.logs[0].status.tail);
    const isolate_plan_index = target.logic.logs[0].status.tail - 1;
    const isolate_slice = target.logic.logs[0].entry(isolate_plan_index).slice;
    switch (try latestOwnLogOp(&target)) {
        .isolate => |record| {
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(@as(u128, 2), record.lost_host_state_id);
        },
        else => return error.ExpectedIsolate,
    }

    try completeOwnRestartChainPlan(&target);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .finalizing), target.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.immediate_finalization, target.logic.restart_probe.branch);
    try testing.expect(target.logic.restart_probe.branch_logged);
    try testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[0].state));
    try testing.expectEqual(@as(u128, 2), target.sets[0].terminal);
    try testing.expect(target.logic.isSelfAuthoredChain(0, 0));
    try testing.expect(!target.logic.recoveryDone());
    try testing.expect(!target.ctrl.acceptsClient(target.frame.index_idx));
    // No survivor drive for host 1 before the own branch is operational.
    for (target.logic.isolation.chains.items) |drive| {
        try testing.expect(drive.lost_host == 0);
    }

    const delay_ns: u64 = @intCast(target.cfg.compensation_delay.value());
    const capture_time: u64 = 1_000_000_000;
    file.chainTickAt(&target.frame, capture_time);
    switch (try latestOwnLogOp(&target)) {
        .capture => |record| {
            try testing.expectEqual(@as(u8, 0), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(@as(u32, 2), record.n);
            try testing.expectEqual(capture_time +% delay_ns, record.retry_time);
        },
        else => return error.ExpectedCapture,
    }
    try completeOwnRestartChainPlan(&target);
    try testing.expectEqual(@as(u32, 0), target.sets[0].order.len());
    try testing.expectEqual(@as(usize, 2), target.sets[0].replay_queue.count());
    const capture_slice = target.logic.chainOf(0, 0).?.last_state;

    file.chainTickAt(&target.frame, capture_time + 500);
    switch (try latestOwnLogOp(&target)) {
        .capture_finish => |record| {
            try testing.expectEqual(@as(u8, 0), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(capture_slice, record.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try completeOwnRestartChainPlan(&target);

    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), target.logic.restartPhase());
    try testing.expect(target.logic.restart_probe.finalized);
    try testing.expect(target.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);
    // Client gate opens at .operational, but survivor recovery stays gated
    // until the explicit step 5 settle pass.
    try testing.expect(target.ctrl.acceptsClient(target.frame.index_idx));
    try testing.expect(!target.logic.recoveryDone());
    for (target.logic.isolation.chains.items) |drive| {
        try testing.expect(drive.lost_host == 0);
    }

    file.settleOperationalStartup(&target.frame, 2_000_000);
    try testing.expect(target.logic.recoveryDone());
    var found_lost_drive = false;
    for (target.logic.isolation.chains.items) |drive| {
        if (drive.lost_host == 1) found_lost_drive = true;
    }
    try testing.expect(found_lost_drive);
    var found_lost_target = false;
    for (target.logic.isolation.targets.items) |pending| {
        if (pending.lost_host == 1) found_lost_target = true;
    }
    try testing.expect(found_lost_target);

    // After the gate opens the recovered survivor chain is planned from its
    // applied position.
    const log_tail_after_settle = target.logic.logs[0].status.tail;
    file.chainTickAt(&target.frame, 2_100_000);
    try testing.expectEqual(log_tail_after_settle + 1, target.logic.logs[0].status.tail);
    switch (try latestOwnLogOp(&target)) {
        .capture => |record| try testing.expectEqual(@as(u8, 1), record.lost_host_id),
        else => return error.ExpectedCapture,
    }
    try target.pumpSends();

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const records = try parseStartupLogRecords(text);
    defer freeStartupLogRecords(records);

    var startup_index: ?usize = null;
    var branch_index: ?usize = null;
    var completion_index: ?usize = null;
    var branch_count: usize = 0;
    for (records, 0..) |*record, idx| {
        const event = record.eventName() orelse continue;
        if (std.mem.eql(u8, event, "startup_recovery")) {
            try testing.expect(startup_index == null);
            try expectStartupRecoveryRecord(record, 1, 0, 0, "2", 0, true, "isolating");
            startup_index = idx;
        } else if (std.mem.eql(u8, event, "self_isolate")) {
            if (record.field("branch") != null) {
                branch_count += 1;
                branch_index = idx;
                try testing.expectEqualStrings("restart_self_isolate", record.text("message") orelse return error.MissingMessage);
                try testing.expectEqual(@as(u64, 1), record.number("ring_idx") orelse return error.MissingRingIdx);
                try testing.expectEqual(@as(u64, 0), record.number("index_idx") orelse return error.MissingIndexIdx);
                try testing.expectEqual(@as(u64, 0), record.number("lost_host_id") orelse return error.MissingLostHost);
                try testing.expectEqual(@as(u64, 1), record.number("epoch") orelse return error.MissingEpoch);
                try testing.expectEqualStrings("2", record.text("cutoff") orelse return error.MissingCutoff);
                try testing.expectEqual(@as(u64, 0), record.number("point_host") orelse return error.MissingPointHost);
                const slice_buf = try std.fmt.allocPrint(testing.allocator, "{d}", .{isolate_slice});
                defer testing.allocator.free(slice_buf);
                try testing.expectEqualStrings(slice_buf, record.text("point_slice") orelse return error.MissingPointSlice);
                try testing.expectEqualStrings("immediate_finalization", record.text("branch") orelse return error.MissingBranch);
            } else if (record.field("outcome") != null) {
                completion_index = idx;
                try testing.expectEqualStrings("restart_self_isolate", record.text("message") orelse return error.MissingMessage);
                try testing.expectEqual(@as(u64, 1), record.number("ring_idx") orelse return error.MissingRingIdx);
                try testing.expectEqual(@as(u64, 0), record.number("index_idx") orelse return error.MissingIndexIdx);
                try testing.expectEqual(@as(u64, 0), record.number("lost_host_id") orelse return error.MissingLostHost);
                try testing.expectEqual(@as(u64, 1), record.number("epoch") orelse return error.MissingEpoch);
                try testing.expectEqualStrings("applied", record.text("outcome") orelse return error.MissingOutcome);
                try testing.expectEqualStrings("operational", record.text("restart_phase") orelse return error.MissingPhase);
            }
        }
    }
    try testing.expectEqual(@as(usize, 1), branch_count);
    const s_idx = startup_index orelse return error.MissingStartupEvent;
    const b_idx = branch_index orelse return error.MissingBranchEvent;
    const c_idx = completion_index orelse return error.MissingCompletionEvent;
    try testing.expect(s_idx < b_idx);
    try testing.expect(b_idx < c_idx);
}

test "startup wait branch selects await_capture_finish and gates survivor duties until operational" {
    const testing = std.testing;

    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);
    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);

    // Recovered durable state: two active own sessions plus an unfinished
    // survivor chain for host 2 on the own log.
    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();
    try seedSurvivorDirect(&source, 0, 2);
    try seedSurvivorDirect(&source, 2, 1);
    try source.apply(0, .{ .isolate = .{ .host_id = 2, .lost_host_state_id = 1 } }, 1);
    source.logic.carrier = .{};

    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try writeRecoveredStartupPairs(&target, &source);
    const outcome = try recoverStartupPairs(&target);
    try testing.expect(outcome.durable_prior_state);
    try testing.expectEqual(@as(u128, 2), target.sets[0].state);
    try testing.expectEqual(@as(usize, 2), target.sets[0].sessions.count());
    try testing.expect(target.logic.chainOf(2, 0) != null);
    try testing.expect(!target.logic.chainOf(2, 0).?.finished);

    target.ctrl.setClientAccepting(target.frame.index_idx, false);
    target.ctrl.setPeerAccepting(target.frame.index_idx, true);

    var capture = try StartupLogCapture.begin();
    defer capture.cancel();

    file.beginIndexStartup(&target.frame, outcome);
    file.syncClientReadiness(&target.frame);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), target.logic.restartPhase());
    try testing.expect(!target.ctrl.acceptsClient(target.frame.index_idx));

    const window_ns: u64 = @intCast(target.cfg.isolation_window_ms.value());
    const now = zigring.monotonicNs();
    const before_quorum = target.logic.logs[0].status.tail;
    file.onWheelTick(&target.frame);
    try testing.expectEqual(before_quorum, target.logic.logs[0].status.tail);

    // Quorum through host 1; host 2 is the silent recovered lost target.
    _ = try target.attachHealthy(1, now);
    _ = try target.attachFailed(2, now -| window_ns);
    file.onWheelTick(&target.frame);
    try testing.expectEqual(before_quorum + 1, target.logic.logs[0].status.tail);
    switch (try latestOwnLogOp(&target)) {
        .isolate => |record| {
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(@as(u128, 2), record.lost_host_state_id);
        },
        else => return error.ExpectedIsolate,
    }

    // Peer isolation wins the epoch on host 1's log: branch selection emits
    // await_capture_finish and the own probe never opens an own chain.
    try target.place(1, .{ .isolate = .{
        .host_id = 0,
        .lost_host_state_id = 2,
    } }, 1, .committed);
    try target.place(1, .nop, 2, .committed);
    file.finishBatch(&target.frame, 1);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), target.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.await_capture_finish, target.logic.restart_probe.branch);
    try testing.expect(target.logic.restart_probe.branch_logged);
    try testing.expectEqual(@as(u8, 1), target.logic.chainOwnership(0, 0).?.author);
    try testing.expect(!target.logic.isSelfAuthoredChain(0, 0));
    try testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[0].state));
    try testing.expectEqual(@as(u128, 2), target.sets[0].terminal);
    try testing.expect(!target.ctrl.acceptsClient(target.frame.index_idx));
    try testing.expect(!target.logic.recoveryDone());

    // No survivor scheduling, drive or chain ticking before .operational.
    file.sweepLinkSilence(&target.frame, now + 1);
    try testing.expectEqual(@as(usize, 0), target.logic.isolation.targets.items.len);
    try testing.expectEqual(@as(usize, 0), target.logic.isolation.chains.items.len);
    const waiting_tail = target.logic.logs[0].status.tail;
    file.chainTickAt(&target.frame, 500);
    try testing.expectEqual(waiting_tail, target.logic.logs[0].status.tail);
    try testing.expect(!target.logic.recoveryDone());

    // The survivor chain on host 1 captures the own sessions and finishes.
    // Applying peer records (host 1 is a foreign log) goes through the
    // production finishBatch path, which opens the client gate at .operational.
    try target.place(1, .{ .capture = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
        .n = 2,
        .retry_time = 0x99,
    } }, 3, .committed);
    try target.place(1, .nop, 4, .committed);
    file.finishBatch(&target.frame, 1);
    try testing.expectEqual(@as(usize, 0), target.sets[0].order.len());
    try testing.expectEqual(@as(usize, 2), target.sets[1].replay_queue.count());
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), target.logic.restartPhase());

    try target.place(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 3,
    } }, 5, .committed);
    try target.place(1, .nop, 6, .committed);
    file.finishBatch(&target.frame, 1);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), target.logic.restartPhase());
    try testing.expect(target.logic.restart_probe.finalized);
    try testing.expect(target.logic.chainOf(0, 0).?.finished);
    try testing.expect(target.ctrl.acceptsClient(target.frame.index_idx));
    // Survivor recovery gate is still closed until the step 5 settle pass.
    try testing.expect(!target.logic.recoveryDone());
    try testing.expectEqual(@as(usize, 0), target.logic.isolation.chains.items.len);

    file.settleOperationalStartup(&target.frame, 2_000_000);
    try testing.expect(target.logic.recoveryDone());
    var found_lost_drive = false;
    for (target.logic.isolation.chains.items) |drive| {
        if (drive.lost_host == 2) found_lost_drive = true;
    }
    try testing.expect(found_lost_drive);
    const recovered_tail = target.logic.logs[0].status.tail;
    file.chainTickAt(&target.frame, 2_100_000);
    try testing.expect(target.logic.logs[0].status.tail > recovered_tail);
    switch (try latestOwnLogOp(&target)) {
        .capture => |record| try testing.expectEqual(@as(u8, 2), record.lost_host_id),
        else => return error.ExpectedCapture,
    }
    try target.pumpSends();

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const records = try parseStartupLogRecords(text);
    defer freeStartupLogRecords(records);

    var startup_index: ?usize = null;
    var branch_index: ?usize = null;
    var completion_index: ?usize = null;
    var branch_count: usize = 0;
    for (records, 0..) |*record, idx| {
        const event = record.eventName() orelse continue;
        if (std.mem.eql(u8, event, "startup_recovery")) {
            try testing.expect(startup_index == null);
            try expectStartupRecoveryRecord(record, 1, 0, 0, "2", 0, true, "isolating");
            startup_index = idx;
        } else if (std.mem.eql(u8, event, "self_isolate")) {
            if (record.field("branch") != null) {
                branch_count += 1;
                branch_index = idx;
                try testing.expectEqualStrings("restart_self_isolate", record.text("message") orelse return error.MissingMessage);
                try testing.expectEqual(@as(u64, 1), record.number("ring_idx") orelse return error.MissingRingIdx);
                try testing.expectEqual(@as(u64, 0), record.number("index_idx") orelse return error.MissingIndexIdx);
                try testing.expectEqual(@as(u64, 0), record.number("lost_host_id") orelse return error.MissingLostHost);
                try testing.expectEqual(@as(u64, 1), record.number("epoch") orelse return error.MissingEpoch);
                try testing.expectEqualStrings("2", record.text("cutoff") orelse return error.MissingCutoff);
                try testing.expectEqual(@as(u64, 1), record.number("point_host") orelse return error.MissingPointHost);
                try testing.expectEqualStrings("1", record.text("point_slice") orelse return error.MissingPointSlice);
                try testing.expectEqualStrings("await_capture_finish", record.text("branch") orelse return error.MissingBranch);
            } else if (record.field("outcome") != null) {
                completion_index = idx;
                try testing.expectEqualStrings("restart_self_isolate", record.text("message") orelse return error.MissingMessage);
                try testing.expectEqual(@as(u64, 1), record.number("ring_idx") orelse return error.MissingRingIdx);
                try testing.expectEqual(@as(u64, 0), record.number("index_idx") orelse return error.MissingIndexIdx);
                try testing.expectEqual(@as(u64, 0), record.number("lost_host_id") orelse return error.MissingLostHost);
                try testing.expectEqual(@as(u64, 1), record.number("epoch") orelse return error.MissingEpoch);
                try testing.expectEqualStrings("applied", record.text("outcome") orelse return error.MissingOutcome);
                try testing.expectEqualStrings("operational", record.text("restart_phase") orelse return error.MissingPhase);
            }
        }
    }
    try testing.expectEqual(@as(usize, 1), branch_count);
    const s_idx = startup_index orelse return error.MissingStartupEvent;
    const b_idx = branch_index orelse return error.MissingBranchEvent;
    const c_idx = completion_index orelse return error.MissingCompletionEvent;
    try testing.expect(s_idx < b_idx);
    try testing.expect(b_idx < c_idx);
}

test "startup restart state and readiness are independent across index threads" {
    const testing = std.testing;

    var tmp0 = std.testing.tmpDir(.{});
    defer tmp0.cleanup();
    const dir0 = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp0.sub_path[0..]});
    defer testing.allocator.free(dir0);
    var tmp1 = std.testing.tmpDir(.{});
    defer tmp1.cleanup();
    const dir1 = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp1.sub_path[0..]});
    defer testing.allocator.free(dir1);

    var first: SurvivorFixture = undefined;
    try first.init(dir0, 0, 0, 2);
    defer first.deinit();
    var second: SurvivorFixture = undefined;
    try second.init(dir1, 0, 1, 2);
    defer second.deinit();

    first.sets[0].state = 2;
    first.ctrl.setClientAccepting(0, false);
    second.ctrl.setClientAccepting(1, false);

    var capture = try StartupLogCapture.begin();
    defer capture.cancel();

    file.beginIndexStartup(&first.frame, .{ .durable_prior_state = true });
    file.beginIndexStartup(&second.frame, .{});
    file.syncClientReadiness(&first.frame);
    file.syncClientReadiness(&second.frame);

    try testing.expect(first.frame.restart_armed);
    try testing.expect(!second.frame.restart_armed);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), first.logic.restartPhase());
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .idle), second.logic.restartPhase());
    try testing.expect(!first.ctrl.acceptsClient(0));
    try testing.expect(second.ctrl.acceptsClient(1));

    // The restarted index thread plans its own isolate at quorum while the
    // cold peer index thread remains untouched.
    const now = zigring.monotonicNs();
    _ = try first.attachHealthy(2, now);
    _ = try second.attachHealthy(2, now);
    file.onWheelTick(&first.frame);
    file.onWheelTick(&second.frame);
    try testing.expectEqual(@as(u64, 2), first.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u64, 1), second.logic.logs[0].status.tail);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), first.logic.restartPhase());
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .idle), second.logic.restartPhase());
    try first.pumpSends();
    try second.pumpSends();

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const records = try parseStartupLogRecords(text);
    defer freeStartupLogRecords(records);

    var first_seen = false;
    var second_seen = false;
    for (records) |*record| {
        const event = record.eventName() orelse continue;
        if (!std.mem.eql(u8, event, "startup_recovery")) continue;
        const index_idx = record.number("index_idx") orelse return error.MissingIndexIdx;
        if (index_idx == 0) {
            try expectStartupRecoveryRecord(record, 1, 0, 0, "2", 0, true, "isolating");
            first_seen = true;
        } else if (index_idx == 1) {
            try expectStartupRecoveryRecord(record, 1, 1, 0, "0", 0, false, "idle");
            second_seen = true;
        }
    }
    try testing.expect(first_seen);
    try testing.expect(second_seen);
}

test "recovery outcome reports durable prior state presence without an on-disk field" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    var outcome = snapshot.RecoveryOutcome{};
    outcome.observePair(false, &f.sets[0], f.logic.logs);
    try testing.expect(!outcome.durable_prior_state);

    // Winning snapshot/registry alone counts.
    outcome.noteWinningSnapshot();
    try testing.expect(outcome.durable_prior_state);

    // Recovered nonzero state.
    outcome = .{};
    f.sets[0].state = 3;
    outcome.observePair(false, &f.sets[0], f.logic.logs);
    try testing.expect(outcome.durable_prior_state);
    f.sets[0].state = 0;

    // Terminal slice.
    outcome = .{};
    f.sets[0].terminal = 1;
    outcome.observePair(false, &f.sets[0], f.logic.logs);
    try testing.expect(outcome.durable_prior_state);
    f.sets[0].terminal = 0;

    // Recovered isolation registry on a log replica.
    outcome = .{};
    const reg_key = state.IsolationKey{ .host = 1, .epoch = 0 };
    const reg = try f.logic.logs[0].registry.getOrPut(reg_key);
    reg.value_ptr.* = .{ .host = 1, .epoch = 0, .slice = 1, .decided = true };
    outcome.observePair(false, &f.sets[0], f.logic.logs);
    try testing.expect(outcome.durable_prior_state);
    _ = f.logic.logs[0].registry.remove(reg_key);

    // Recovered chain history on a log replica.
    outcome = .{};
    const chain_key = state.ChainKey{ .lost_host = 1, .epoch = 0 };
    _ = try f.logic.logs[0].chains.getOrPut(chain_key);
    outcome.observePair(false, &f.sets[0], f.logic.logs);
    try testing.expect(outcome.durable_prior_state);
    _ = f.logic.logs[0].chains.remove(chain_key);

    // Active sessions with a nonzero order list.
    outcome = .{};
    try seedSurvivorDirect(&f, 0, 1);
    f.sets[0].state = 0;
    outcome.observePair(false, &f.sets[0], f.logic.logs);
    try testing.expect(outcome.durable_prior_state);
}

test "recovered peer-authored isolation resolves wait and finished chains at startup" {
    const testing = std.testing;

    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);

    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();
    source.sets[0].state = 2;
    try source.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 2 } }, 1);
    source.logic.carrier = .{};
    try testing.expectEqual(@as(u8, 1), source.logic.chainOwnership(0, 0).?.author);
    try testing.expect(!source.logic.chainOf(0, 0).?.finished);
    const wait_state = source.sets[0].state;
    const wait_state_buf = try std.fmt.allocPrint(testing.allocator, "{d}", .{wait_state});
    defer testing.allocator.free(wait_state_buf);

    var wait_tmp = std.testing.tmpDir(.{});
    defer wait_tmp.cleanup();
    const wait_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{wait_tmp.sub_path[0..]});
    defer testing.allocator.free(wait_dir);
    var wait_target: SurvivorFixture = undefined;
    try wait_target.init(wait_dir, 0, 0, 1);
    defer wait_target.deinit();
    try writeRecoveredStartupPairs(&wait_target, &source);
    const wait_outcome = try recoverStartupPairs(&wait_target);
    try testing.expect(wait_outcome.durable_prior_state);

    var wait_capture = try StartupLogCapture.begin();
    defer wait_capture.cancel();
    file.beginIndexStartup(&wait_target.frame, wait_outcome);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), wait_target.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.await_capture_finish, wait_target.logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 1), wait_target.logic.logs[0].status.tail);
    try testing.expect(wait_target.logic.chainOwnership(0, 0) != null);
    try testing.expect(wait_target.logic.logs[0].chains.count() == 0);
    const wait_text = try wait_capture.finish();
    defer testing.allocator.free(wait_text);
    const wait_records = try parseStartupLogRecords(wait_text);
    defer freeStartupLogRecords(wait_records);
    var wait_branches: usize = 0;
    var wait_startups: usize = 0;
    for (wait_records) |*record| {
        const event = record.eventName() orelse continue;
        if (std.mem.eql(u8, event, "startup_recovery")) {
            try expectStartupRecoveryRecord(record, 1, 0, 0, wait_state_buf, 1, true, "isolating");
            wait_startups += 1;
        } else if (std.mem.eql(u8, event, "self_isolate")) {
            if (record.field("branch") != null) wait_branches += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), wait_startups);
    try testing.expectEqual(@as(usize, 1), wait_branches);

    // Finish the peer-authored chain in the source and recover again: startup
    // resolves directly to operational without authoring an own isolate.
    try source.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
    } }, 3);
    source.logic.carrier = .{};
    try testing.expect(source.logic.chainOf(0, 0).?.finished);

    var done_tmp = std.testing.tmpDir(.{});
    defer done_tmp.cleanup();
    const done_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{done_tmp.sub_path[0..]});
    defer testing.allocator.free(done_dir);
    var done_target: SurvivorFixture = undefined;
    try done_target.init(done_dir, 0, 0, 1);
    defer done_target.deinit();
    try writeRecoveredStartupPairs(&done_target, &source);
    const done_outcome = try recoverStartupPairs(&done_target);
    try testing.expect(done_outcome.durable_prior_state);

    var done_capture = try StartupLogCapture.begin();
    defer done_capture.cancel();
    file.beginIndexStartup(&done_target.frame, done_outcome);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), done_target.logic.restartPhase());
    try testing.expect(done_target.logic.restart_probe.finalized);
    try testing.expectEqual(@as(u64, 1), done_target.logic.logs[0].status.tail);
    const done_text = try done_capture.finish();
    defer testing.allocator.free(done_text);
    const done_records = try parseStartupLogRecords(done_text);
    defer freeStartupLogRecords(done_records);
    var done_branches: usize = 0;
    var done_completions: usize = 0;
    for (done_records) |*record| {
        const event = record.eventName() orelse continue;
        if (!std.mem.eql(u8, event, "self_isolate")) continue;
        if (record.field("branch") != null) done_branches += 1;
        if (record.field("outcome") != null) done_completions += 1;
    }
    try testing.expectEqual(@as(usize, 1), done_branches);
    try testing.expectEqual(@as(usize, 1), done_completions);
}

// ============================================================================
// Phase 5: wait-for-capture replicated application and replication boundary
// ============================================================================

fn seedWaitOldEpochState(
    ctrl: *resources.Controller,
    st: *state.IndexState,
) !u128 {
    st.state = 1;
    _ = try ctrl.applyIndexOp(st, .{ .create = .{ .compensator = "marker", .payload = "a" } });
    st.state = 2;
    _ = try ctrl.applyIndexOp(st, .{ .create = .{ .compensator = "marker", .payload = "b" } });
    st.state = 3;
    _ = try ctrl.applyIndexOp(st, .{ .create = .{ .compensator = "marker", .payload = "c" } });
    st.state = 4;
    _ = try ctrl.applyIndexOp(st, .{ .close = .{ .session_id = 1 } });
    st.state = 5;
    _ = try ctrl.applyIndexOp(st, .{ .repeat = .{
        .session_id = 2,
        .retry_time = 0x33,
        .attempted = false,
    } });
    return 5;
}

fn waitReplicaFrameCode(op: consensus_driver.LogOp) u8 {
    return switch (op) {
        .create => cluster_transport.OP_CREATE,
        .append => cluster_transport.OP_APPEND,
        .overwrite => cluster_transport.OP_OVERWRITE,
        .close => cluster_transport.OP_CLOSE,
        .repeat => cluster_transport.OP_REPEAT,
        .compensate => cluster_transport.OP_COMPENSATE,
        .isolate => cluster_transport.OP_ISOLATE,
        .capture => cluster_transport.OP_CAPTURE,
        .capture_compensate => cluster_transport.OP_CAPTURE_COMPENSATE,
        .capture_finish => cluster_transport.OP_CAPTURE_FINISH,
        .nop => cluster_transport.OP_NOP,
        .base => cluster_transport.OP_BASE,
        .delay => cluster_transport.OP_DELAY,
    };
}

/// Feeds one peer-authored consensus record through the normal frame dispatch
/// path (`onRecordFrame`/`onConsensusFrame`) and completes the vote send. This
/// is the existing replicated peer-application path, not a catch-up message.
fn feedReplicaConsensusFrame(
    f: *file.ReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    seq_id: u16,
    op: consensus_driver.LogOp,
    slice: u128,
    prev: u128,
) !void {
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    var w = binary.Writer.init(&payload);
    try consensus_driver.encodeLogBody(&w, op, null);
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = seq_id,
        .vector_clock_frame = .{ .host_idx = entry.host_idx, .state = 0 },
        .op_code = waitReplicaFrameCode(op),
        .op_payload = payload[0..w.pos],
        .state_id = slice,
        .prev_state_id = prev,
    });
    try entry.reorder.push(seq_id, wire[0..len]);
    file.drainFrames(&f.frame, entry);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    if (!file.pumpSends(&f.frame, entry, deadline)) return error.SendTimeout;
}

test "replicated peer isolate capture compensate finish ends wait and opens client readiness" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const terminal = try seedWaitOldEpochState(&replica.ctrl, &replica.sets[0]);
    replica.ctrl.setClientAccepting(replica.frame.index_idx, false);
    replica.ctrl.setPeerAccepting(replica.frame.index_idx, true);
    replica.logic.beginRestart(0);

    // The own isolate is planned, then rejected through the full-slice
    // envelope routing path, selecting the wait branch.
    var view = consensus_driver.SurvivorView{};
    view.reachable.set(0);
    view.reachable.set(1);
    const own_seq = (try replica.logic.onRestartTick(view, 1_000)).?;
    const own_plan = own_seq.items[own_seq.len - 1];
    replica.logic.commitMutation(own_seq.slice(), 1, 0);
    const rejected_bits = [_]u8{0};
    replica.logic.onEnvelope(0, .{
        .start_state_idx = own_plan.slice,
        .no_of_decisions = 1,
        .decisions = &rejected_bits,
    });
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), replica.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.await_capture_finish, replica.logic.restart_probe.branch);
    try testing.expect(!replica.ctrl.acceptsClient(replica.frame.index_idx));
    try testing.expect(replica.ctrl.acceptsPeer(replica.frame.index_idx));
    try testing.expectEqual(@as(u32, 0), state.epochOf(replica.sets[0].state));

    const inward = try socketPair();
    defer _ = std.os.linux.close(inward[1]);
    const author_entry = try replica.attach(1, inward);

    var seq_id: u16 = 0;
    // Peer isolate at slice 1, Nop successor at slice 2.
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .{
        .isolate = .{ .host_id = 0, .lost_host_state_id = terminal },
    }, 1, 0);
    seq_id += 1;
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .nop, 2, 1);
    seq_id += 1;
    // Decisions route by the full slice while positions still run old epoch.
    replica.logic.onDecision(1, 0, .{ .state_id = 1, .decision = .confirmed });
    file.finishBatch(&replica.frame, 1);
    try testing.expectEqual(@as(u64, 3), replica.logic.logs[1].status.tail);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), replica.logic.restartPhase());
    try testing.expectEqual(@as(u8, 1), replica.logic.chainOwnership(0, 0).?.author);
    try testing.expectEqual(@as(u32, 1), state.epochOf(replica.sets[0].state));
    try testing.expectEqual(terminal, replica.sets[0].terminal);
    try testing.expectEqual(@as(usize, 1), replica.sets[0].order.len());
    try testing.expectEqual(@as(usize, 1), replica.sets[0].replay_queue.count());
    try testing.expect(!replica.ctrl.acceptsClient(replica.frame.index_idx));

    // Peer capture at slice 3: active old-epoch session leaves the order list
    // and enters the survivor's queue; the pre-existing queue blob stays on
    // the restarted host for capture_compensate.
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .{
        .capture = .{
            .lost_host_id = 0,
            .host_id = 1,
            .host_state_id = 1,
            .n = 1,
            .retry_time = 0x44,
        },
    }, 3, 2);
    seq_id += 1;
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .nop, 4, 3);
    seq_id += 1;
    const accept_bits = [_]u8{1};
    replica.logic.onEnvelope(1, .{
        .start_state_idx = 3,
        .no_of_decisions = 1,
        .decisions = &accept_bits,
    });
    file.finishBatch(&replica.frame, 1);
    try testing.expectEqual(@as(usize, 0), replica.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), replica.sets[0].sessions.count());
    try testing.expectEqual(@as(usize, 1), replica.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 1), replica.sets[1].replay_queue.count());
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), replica.logic.restartPhase());
    try testing.expect(!replica.ctrl.acceptsClient(replica.frame.index_idx));

    const queued_blob = try testing.allocator.dupe(u8, (try replica.sets[0].replay_queue.peek()).?);
    defer testing.allocator.free(queued_blob);

    // Peer capture_compensate at slice 5 moves the queued blob byte-for-byte.
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .{
        .capture_compensate = .{
            .lost_host_id = 0,
            .host_id = 1,
            .host_state_id = 3,
            .n = 1,
        },
    }, 5, 4);
    seq_id += 1;
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .nop, 6, 5);
    seq_id += 1;
    replica.logic.onEnvelope(1, .{
        .start_state_idx = 5,
        .no_of_decisions = 1,
        .decisions = &accept_bits,
    });
    file.finishBatch(&replica.frame, 1);
    try testing.expectEqual(@as(usize, 0), replica.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 2), replica.sets[1].replay_queue.count());
    const handles = try replica.sets[1].replay_queue.snapshotHandles();
    defer testing.allocator.free(handles);
    var moved_verbatim = false;
    for (handles) |blob| {
        if (std.mem.eql(u8, blob, queued_blob)) moved_verbatim = true;
    }
    try testing.expect(moved_verbatim);
    try testing.expectEqual(@as(?u64, 0x33), try replica.sets[1].replay_queue.peekRetryTime());

    // Peer capture_finish at slice 7 ends the wait through finishBatch:
    // operational, own log reset, client gate opened.
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .{
        .capture_finish = .{
            .lost_host_id = 0,
            .host_id = 1,
            .host_state_id = 5,
        },
    }, 7, 6);
    seq_id += 1;
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .nop, 8, 7);
    replica.logic.onEnvelope(1, .{
        .start_state_idx = 7,
        .no_of_decisions = 1,
        .decisions = &accept_bits,
    });
    file.finishBatch(&replica.frame, 1);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), replica.logic.restartPhase());
    try testing.expect(replica.logic.restart_probe.finalized);
    try testing.expect(replica.logic.chainOf(0, 0).?.finished);
    try testing.expect(replica.ctrl.acceptsClient(replica.frame.index_idx));
    try testing.expect(replica.ctrl.acceptsPeer(replica.frame.index_idx));
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u64, 0), replica.logic.logs[0].applied_head);
    try testing.expectEqual(@as(usize, 0), replica.logic.logs[0].chains.count());
    try testing.expectEqual(@as(usize, 1), replica.logic.logs[1].chains.count());
    try testing.expectEqual(state.atEpochStart(terminal, 1), replica.sets[0].state);
    try testing.expectEqual(terminal, replica.sets[0].terminal);
    try testing.expectEqual(@as(usize, 0), replica.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), replica.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), replica.sets[0].sessions.count());
    try testing.expectEqual(@as(usize, 2), replica.sets[1].replay_queue.count());

    // Already captured/queued/closed old-epoch sessions are not delivered
    // again after the wait ends.
    file.compensationTick(&replica.frame);
    file.onWheelDue(&replica.frame);
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 2), replica.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), replica.sets[0].sessions.count());
}

test "replicated capture_finish before own rejection observation stays operational" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    replica.sets[0].state = 5;
    replica.ctrl.setClientAccepting(replica.frame.index_idx, false);
    replica.ctrl.setPeerAccepting(replica.frame.index_idx, true);
    replica.logic.beginRestart(0);

    var view = consensus_driver.SurvivorView{};
    view.reachable.set(0);
    view.reachable.set(1);
    const own_seq = (try replica.logic.onRestartTick(view, 1_000)).?;
    const own_plan = own_seq.items[own_seq.len - 1];
    replica.logic.commitMutation(own_seq.slice(), 1, 0);

    const inward = try socketPair();
    defer _ = std.os.linux.close(inward[1]);
    const author_entry = try replica.attach(1, inward);

    var seq_id: u16 = 0;
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .{
        .isolate = .{ .host_id = 0, .lost_host_state_id = 5 },
    }, 1, 0);
    seq_id += 1;
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .nop, 2, 1);
    seq_id += 1;
    replica.logic.onDecision(1, 0, .{ .state_id = 1, .decision = .confirmed });
    file.finishBatch(&replica.frame, 1);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), replica.logic.restartPhase());

    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .{
        .capture_finish = .{
            .lost_host_id = 0,
            .host_id = 1,
            .host_state_id = 1,
        },
    }, 3, 2);
    seq_id += 1;
    try feedReplicaConsensusFrame(&replica, author_entry, seq_id, .nop, 4, 3);
    const accept_bits = [_]u8{1};
    replica.logic.onEnvelope(1, .{
        .start_state_idx = 3,
        .no_of_decisions = 1,
        .decisions = &accept_bits,
    });
    file.finishBatch(&replica.frame, 1);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), replica.logic.restartPhase());
    try testing.expect(replica.logic.restart_probe.finalized);
    try testing.expect(replica.ctrl.acceptsClient(replica.frame.index_idx));
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[0].status.tail);

    // The late own rejection through both routing paths cannot regress.
    const reject_bits = [_]u8{0};
    replica.logic.onDecision(0, 1, .{
        .state_id = own_plan.slice,
        .decision = .rejected_you_are_late,
    });
    replica.logic.onEnvelope(0, .{
        .start_state_idx = own_plan.slice,
        .no_of_decisions = 1,
        .decisions = &reject_bits,
    });
    replica.logic.restartIsolateFailed();
    replica.logic.reconcileRestart(0);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), replica.logic.restartPhase());
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[0].status.tail);
    try testing.expect(replica.ctrl.acceptsClient(replica.frame.index_idx));
}

test "restart after recovered peer mid-chain waits and finalizes on replicated finish" {
    const testing = std.testing;

    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);
    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);

    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();
    const terminal = try seedWaitOldEpochState(&source.ctrl, &source.sets[0]);
    try source.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 1);
    source.logic.carrier = .{};
    try source.apply(1, .{ .capture = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);
    source.logic.carrier = .{};
    try testing.expect(!source.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(usize, 1), source.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 1), source.sets[1].replay_queue.count());

    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try writeRecoveredStartupPairs(&target, &source);
    const outcome = try recoverStartupPairs(&target);
    try testing.expect(outcome.durable_prior_state);
    try testing.expect(!target.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(usize, 1), target.sets[0].replay_queue.count());

    target.ctrl.setClientAccepting(target.frame.index_idx, false);
    target.ctrl.setPeerAccepting(target.frame.index_idx, true);
    file.beginIndexStartup(&target.frame, outcome);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), target.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.await_capture_finish, target.logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 0), target.logic.logs[0].chains.count());
    try testing.expectEqual(@as(usize, 1), target.logic.logs[1].chains.count());
    try testing.expect(!target.ctrl.acceptsClient(target.frame.index_idx));
    file.onWheelTick(&target.frame);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), target.logic.restartPhase());

    // Replicated peer records resume the chain from its recovered mid-chain
    // point and finish it; no duplicate own isolate or chain is authored.
    try target.place(1, .{ .capture_compensate = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 3,
        .n = 1,
    } }, 5, .committed);
    try target.place(1, .nop, 6, .committed);
    file.finishBatch(&target.frame, 1);
    try testing.expectEqual(@as(usize, 0), target.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 2), target.sets[1].replay_queue.count());
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), target.logic.restartPhase());

    try target.place(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 5,
    } }, 7, .committed);
    try target.place(1, .nop, 8, .committed);
    file.finishBatch(&target.frame, 1);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), target.logic.restartPhase());
    try testing.expect(target.logic.restart_probe.finalized);
    try testing.expect(target.logic.chainOf(0, 0).?.finished);
    try testing.expect(target.ctrl.acceptsClient(target.frame.index_idx));
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 0), target.logic.logs[0].chains.count());
    try testing.expectEqual(@as(usize, 1), target.logic.logs[1].chains.count());
    try testing.expectEqual(@as(usize, 2), target.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), target.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), target.sets[0].order.len());
    file.onWheelDue(&target.frame);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);
    try target.pumpSends();
}

test "phase 4 every transport op and reserved code is consumed from the delivery cursor" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);

    const ops = [_]u8{
        cluster_transport.OP_DELIVER_LOG,
        cluster_transport.OP_DELIVER_LOG_RESPONSE,
        cluster_transport.OP_DELIVER_LOG_COMMIT,
        cluster_transport.OP_DELIVER_SNAPSHOT,
        cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE,
        cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT,
        0x16,
        0x17,
        0x18,
        0x19,
        0x1a,
        0x1b,
        0x1c,
        0x1d,
        0x1e,
        0x1f,
    };

    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    var seq_abs: u64 = 0;
    for (ops) |op| {
        var plen: usize = 0;
        switch (op) {
            cluster_transport.OP_DELIVER_LOG => plen = try cluster_transport.encodeDeliverLog(&payload, .{
                .host_id = 1,
                .after_state_id = 0x1234,
            }),
            cluster_transport.OP_DELIVER_LOG_RESPONSE => plen = try cluster_transport.encodeDeliverLogResponse(&payload, .{
                .host_id = 1,
                .seq_id = 0,
                .data = .{ .log_data = .{ .data = "", .final = true } },
            }),
            cluster_transport.OP_DELIVER_LOG_COMMIT => plen = try cluster_transport.encodeDeliverLogCommit(&payload, .{
                .host_id = 1,
                .seq_id = 0,
            }),
            cluster_transport.OP_DELIVER_SNAPSHOT => plen = try cluster_transport.encodeDeliverSnapshot(&payload, .{
                .host_id = 1,
            }),
            cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE => plen = try cluster_transport.encodeDeliverSnapshotResponse(&payload, .{
                .host_id = 1,
                .seq_id = 0,
                .data = .{ .delivery_failure = .{ .diag = "unexpected" } },
            }),
            cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT => plen = try cluster_transport.encodeDeliverSnapshotCommit(&payload, .{
                .host_id = 1,
                .seq_id = 0,
            }),
            else => plen = 0,
        }

        const len = try cluster_transport.encodeFrame(&wire, .{
            .seq_id = @truncate(seq_abs),
            .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
            .op_code = op,
            .op_payload = payload[0..plen],
        });
        try entry.reorder.push(seq_abs, wire[0..len]);
        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(seq_abs + 1, entry.delivered);
        try testing.expect(entry.reorder.peekHeadCond(entry.delivered) == null);
        try testing.expectEqual(@as(u64, 1), replica.logic.logs[1].status.tail);
        try testing.expectEqual(@as(u64, 0), replica.logic.logs[1].applied_head);
        try testing.expectEqual(@as(u128, 0), replica.frame.data_sets[0].state);
        seq_abs += 1;
    }

    // The one snapshot request submitted its deferred reply; settle the send.
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
}

test "phase 4 malformed transport payloads are consumed without stalling" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);

    const ops = [_]u8{
        cluster_transport.OP_DELIVER_LOG,
        cluster_transport.OP_DELIVER_LOG_RESPONSE,
        cluster_transport.OP_DELIVER_LOG_COMMIT,
        cluster_transport.OP_DELIVER_SNAPSHOT,
        cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE,
        cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT,
    };
    const malformed = [_]u8{ 0xff, 0xff };

    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    var seq_abs: u64 = 0;
    for (ops) |op| {
        const len = try cluster_transport.encodeFrame(&wire, .{
            .seq_id = @truncate(seq_abs),
            .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
            .op_code = op,
            .op_payload = &malformed,
        });
        try entry.reorder.push(seq_abs, wire[0..len]);
        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(seq_abs + 1, entry.delivered);
        try testing.expect(entry.reorder.peekHeadCond(entry.delivered) == null);
        seq_abs += 1;
    }

    // A malformed snapshot request gets no reply and leaves the link live.
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
}

test "phase 2 snapshot source failure replies once with no_snapshot and retries backpressure" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    const plen = try cluster_transport.encodeDeliverSnapshot(&payload, .{ .host_id = log_host });
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 0,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_SNAPSHOT,
        .op_payload = payload[0..plen],
    });
    try entry.reorder.push(0, wire[0..len]);

    // Every send buffer busy: the request stays at the cursor and returns
    // retry without sending anything, then succeeds as soon as a buffer frees.
    var seq: u16 = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, true);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 0), entry.delivered);
    try testing.expect(entry.reorder.peekHeadCond(entry.delivered) != null);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqualStrings(
        "no_snapshot",
        file.responderSnapshotSessionFor(&replica.frame, entry, log_host).?.pending_failure.?,
    );

    seq = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, false);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);

    var reply: [cluster_transport.FRAME_CAP]u8 = undefined;
    const reply_len = try file.readFrame(outward[1], &reply);
    const view = try cluster_transport.decodeFrame(reply[0..reply_len]);
    try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE, view.op_code);
    const decoded = try cluster_transport.decodeDeliverSnapshotResponse(view.payload);
    try testing.expectEqual(log_host, decoded.host_id);
    try testing.expectEqual(@as(u32, 0), decoded.seq_id);
    switch (decoded.data) {
        .delivery_failure => |failure| {
            try testing.expectEqualStrings("no_snapshot", failure.diag);
        },
        else => return error.ExpectedDeliveryFailure,
    }

    // The frame was consumed at submission: draining again sends no second
    // reply.
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));

    // An unreadable snapshot request payload is consumed with a warning and
    // sends no reply at all.
    const malformed = [_]u8{ 0xff, 0xff };
    const bad_len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = 1,
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_SNAPSHOT,
        .op_payload = &malformed,
    });
    try entry.reorder.push(1, wire[0..bad_len]);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 2), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
}

test "phase 4 unexpected snapshot responses and commits are consumed with warnings" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);

    const malformed = [_]u8{0xff};
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    var seq_abs: u64 = 0;

    // Valid response and commit payloads plus malformed ones: all consumed,
    // none answered, state untouched.
    const variants = [_]struct { op: u8, valid: bool }{
        .{ .op = cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE, .valid = true },
        .{ .op = cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE, .valid = false },
        .{ .op = cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, .valid = true },
        .{ .op = cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, .valid = false },
    };
    for (variants) |variant| {
        var plen: usize = 0;
        if (variant.valid) {
            plen = switch (variant.op) {
                cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE => try cluster_transport.encodeDeliverSnapshotResponse(&payload, .{
                    .host_id = 2,
                    .seq_id = 3,
                    .data = .{ .log = .{ .data = "x", .final = true } },
                }),
                cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT => try cluster_transport.encodeDeliverSnapshotCommit(&payload, .{
                    .host_id = 2,
                    .seq_id = 3,
                }),
                else => unreachable,
            };
        } else {
            @memcpy(payload[0..malformed.len], &malformed);
            plen = malformed.len;
        }

        const len = try cluster_transport.encodeFrame(&wire, .{
            .seq_id = @truncate(seq_abs),
            .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
            .op_code = variant.op,
            .op_payload = payload[0..plen],
        });
        try entry.reorder.push(seq_abs, wire[0..len]);
        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(seq_abs + 1, entry.delivered);
        try testing.expectEqual(@as(u64, 0), entry.seq_abs);
        try testing.expectEqual(@as(u64, 1), replica.logic.logs[1].status.tail);
        try testing.expectEqual(@as(u128, 0), replica.frame.data_sets[0].state);
        seq_abs += 1;
    }
}

// ============================================================================
// Phase 2: responder snapshot source selection, sessions, and source errors
// ============================================================================

const SnapshotReplyKind = enum { snapshot, log, delivery_failure };

const SnapshotReply = struct {
    host_id: u8,
    seq_id: u32,
    kind: SnapshotReplyKind,
    data: []const u8 = &.{},
    final: bool = false,
    diag: []const u8 = "",
    frame_len: usize = 0,
};

fn readSnapshotReply(fd: posix.fd_t, buf: []u8) !SnapshotReply {
    const len = try file.readFrame(fd, buf);
    const view = try cluster_transport.decodeFrame(buf[0..len]);
    try std.testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE, view.op_code);
    const decoded = try cluster_transport.decodeDeliverSnapshotResponse(view.payload);
    var reply = SnapshotReply{
        .host_id = decoded.host_id,
        .seq_id = decoded.seq_id,
        .kind = .snapshot,
        .frame_len = len,
    };
    switch (decoded.data) {
        .snapshot => |arm| {
            reply.kind = .snapshot;
            reply.data = arm.data;
            reply.final = arm.final;
        },
        .log => |arm| {
            reply.kind = .log;
            reply.data = arm.data;
            reply.final = arm.final;
        },
        .delivery_failure => |arm| {
            reply.kind = .delivery_failure;
            reply.diag = arm.diag;
        },
    }
    return reply;
}

const SnapshotPaths = struct {
    dir: []u8,
    snapshot: [:0]u8,
    wal_path: [:0]u8,

    fn deinit(self: *SnapshotPaths, allocator: std.mem.Allocator) void {
        allocator.free(self.dir);
        allocator.free(self.snapshot);
        allocator.free(self.wal_path);
    }
};

fn snapshotPaths(f: *file.ReplicaFixture, host: u8, tag: u128) !SnapshotPaths {
    const allocator = std.testing.allocator;
    try f.ctrl.ensureIndexDir(f.frame.index_idx);
    const dir = try f.ctrl.indexDirPath(f.frame.index_idx);
    errdefer allocator.free(dir);
    const snapshot_path = try wal.snapshotPath(allocator, dir, host, f.frame.index_idx, tag);
    errdefer allocator.free(snapshot_path);
    const wal_path = try wal.walPath(allocator, dir, host, f.frame.index_idx, tag);
    return .{ .dir = dir, .snapshot = snapshot_path, .wal_path = wal_path };
}

fn buildSnapshotDump(f: *file.ReplicaFixture, payload: []const u8) ![]u8 {
    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);
    st.state = 0x42;
    if (payload.len != 0) {
        _ = try f.ctrl.applyIndexOp(&st, .{
            .create = .{ .compensator = "marker", .payload = payload },
        });
    }
    return snapshot_transfer.testSnapshotDump(&f.ctrl, &st, null);
}

fn installSnapshotSourceFor(
    ctrl: *resources.Controller,
    frame: *file.Frame,
    host: u8,
    tag: u128,
    state_id: u128,
    dump_bytes: ?[]const u8,
    records: []const snapshot_transfer.TestWalRecord,
) !SnapshotPaths {
    const allocator = std.testing.allocator;
    try ctrl.ensureIndexDir(frame.index_idx);
    const dir = try ctrl.indexDirPath(frame.index_idx);
    errdefer allocator.free(dir);
    const snapshot_path = try wal.snapshotPath(allocator, dir, host, frame.index_idx, tag);
    errdefer allocator.free(snapshot_path);
    const wal_path = try wal.walPath(allocator, dir, host, frame.index_idx, tag);
    var paths = SnapshotPaths{
        .dir = dir,
        .snapshot = snapshot_path,
        .wal_path = wal_path,
    };
    errdefer paths.deinit(allocator);
    if (dump_bytes) |bytes| try writeFileBytes(paths.snapshot, bytes);
    if (records.len == 0) {
        const fd = try createWalFile(paths.wal_path);
        _ = std.os.linux.close(fd);
    } else {
        try snapshot_transfer.testWriteWalTail(ctrl, host, frame.index_idx, tag, records);
    }
    try ctrl.rewriteRegistry(frame.index_idx, .{
        .host_idx = host,
        .snapshot_path = paths.snapshot,
        .wal_path = paths.wal_path,
        .state = state_id,
    });
    return paths;
}

fn installSnapshotSource(
    f: *file.ReplicaFixture,
    host: u8,
    tag: u128,
    state_id: u128,
    dump_bytes: ?[]const u8,
    records: []const snapshot_transfer.TestWalRecord,
) !SnapshotPaths {
    return installSnapshotSourceFor(
        &f.ctrl,
        &f.frame,
        host,
        tag,
        state_id,
        dump_bytes,
        records,
    );
}

fn pushDeliverSnapshotFrame(
    entry: *cluster_transport.LinkEntry,
    abs: u64,
    host_id: u8,
) !void {
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    const plen = try cluster_transport.encodeDeliverSnapshot(&payload, .{ .host_id = host_id });
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = @truncate(abs),
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_SNAPSHOT,
        .op_payload = payload[0..plen],
    });
    try entry.reorder.push(abs, wire[0..len]);
}

fn pushSnapshotCommitFrame(
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    seq_id: u32,
    abs: u64,
) !void {
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    const plen = try cluster_transport.encodeDeliverSnapshotCommit(&payload, .{
        .host_id = host_id,
        .seq_id = seq_id,
    });
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = @truncate(abs),
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT,
        .op_payload = payload[0..plen],
    });
    try entry.reorder.push(abs, wire[0..len]);
}

fn commitSnapshotSequence(
    f: *file.ReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
    seq_id: u32,
) !void {
    const abs = entry.delivered;
    try pushSnapshotCommitFrame(entry, host_id, seq_id, abs);
    file.drainFrames(&f.frame, entry);
    try std.testing.expectEqual(abs + 1, entry.delivered);
}

fn readPumpedSnapshotReply(
    f: *file.ReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    peer_fd: posix.fd_t,
    buf: []u8,
) !SnapshotReply {
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    try std.testing.expect(file.pumpSends(&f.frame, entry, deadline));
    return readSnapshotReply(peer_fd, buf);
}

fn sendAndDrainSnapshotRequest(
    f: *file.ReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    host_id: u8,
) !void {
    try pushDeliverSnapshotFrame(entry, entry.delivered, host_id);
    file.drainFrames(&f.frame, entry);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    try std.testing.expect(file.pumpSends(&f.frame, entry, deadline));
}

/// Drives the complete snapshot response stream after a request has already
/// been drained and its header submitted: reads the header, commits it, reads
/// and commits every dump chunk, then reads and commits the empty final `.log`
/// chunk. Asserts byte-for-byte reassembly and returns the data chunk count.
fn finishSnapshotTransfer(
    f: *file.ReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    peer_fd: posix.fd_t,
    host_id: u8,
    state_id: u128,
    expected_dump: []const u8,
) !usize {
    const testing = std.testing;
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;

    var reply = try readPumpedSnapshotReply(f, entry, peer_fd, &buf);
    try testing.expectEqual(host_id, reply.host_id);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, reply.kind);
    try testing.expect(!reply.final);
    try testing.expectEqual(@as(usize, snapshot_transfer.HEADER_LEN), reply.data.len);
    const header = try snapshot_transfer.decodeHeader(reply.data);
    try testing.expectEqual(host_id, header.host_idx);
    try testing.expectEqual(f.frame.index_idx, header.index_idx);
    try testing.expectEqual(state_id, header.state);
    try testing.expectEqual(@as(u64, @intCast(expected_dump.len)), header.dump_len);
    try commitSnapshotSequence(f, entry, host_id, 0);

    var covered: usize = 0;
    var chunks: usize = 0;
    while (true) {
        reply = try readPumpedSnapshotReply(f, entry, peer_fd, &buf);
        try testing.expectEqual(host_id, reply.host_id);
        try testing.expectEqual(@as(u32, @intCast(chunks + 1)), reply.seq_id);
        switch (reply.kind) {
            .snapshot => {
                try testing.expect(!reply.final);
                const expected_len = @min(snapshot_transfer.DUMP_CHUNK_MAX, expected_dump.len - covered);
                try testing.expectEqual(expected_len, reply.data.len);
                const end = covered + reply.data.len;
                try testing.expect(end <= expected_dump.len);
                try testing.expectEqualSlices(u8, expected_dump[covered..end], reply.data);
                const seq = reply.seq_id;
                covered = end;
                chunks += 1;
                try commitSnapshotSequence(f, entry, host_id, seq);
            },
            .log => {
                try testing.expect(reply.final);
                try testing.expectEqual(@as(usize, 0), reply.data.len);
                try commitSnapshotSequence(f, entry, host_id, reply.seq_id);
                break;
            },
            .delivery_failure => return error.UnexpectedDeliveryFailure,
        }
    }
    try testing.expectEqual(expected_dump.len, covered);
    return chunks;
}

fn expectSnapshotFailureReply(
    f: *file.ReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    peer_fd: posix.fd_t,
    host_id: u8,
    diag: []const u8,
) !void {
    const testing = std.testing;
    const delivered_before = entry.delivered;
    const sent_before = entry.seq_abs;
    try sendAndDrainSnapshotRequest(f, entry, host_id);
    try testing.expectEqual(delivered_before + 1, entry.delivered);
    try testing.expectEqual(sent_before + 1, entry.seq_abs);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    try testing.expect(file.pumpSends(&f.frame, entry, deadline));
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const reply = try readSnapshotReply(peer_fd, &buf);
    try testing.expectEqual(host_id, reply.host_id);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.delivery_failure, reply.kind);
    try testing.expectEqualStrings(diag, reply.diag);
    // Consumed at submission: a second drain sends no duplicate failure.
    file.drainFrames(&f.frame, entry);
    try testing.expectEqual(sent_before + 1, entry.seq_abs);
    if (file.responderSnapshotSessionFor(&f.frame, entry, host_id)) |session| {
        try testing.expect(!session.active);
        try testing.expect(session.pending_failure == null);
        try testing.expect(!session.snapshot_fd.isHeld());
    }
}

test "phase 2 snapshot source selection pins registry snapshot wal fd and cursor state" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const tag: u128 = 0x101;
    const state_id: u128 = 0x101;

    const dump = try buildSnapshotDump(&replica, "phase2 source");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, tag, state_id, dump, &.{});
    defer paths.deinit(testing.allocator);

    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    // The first response carries the fixed 27-byte header with final=false.
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    var reply_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &reply_buf);
    try testing.expectEqual(log_host, reply.host_id);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, reply.kind);
    try testing.expect(!reply.final);
    try testing.expectEqual(@as(usize, snapshot_transfer.HEADER_LEN), reply.data.len);
    const decoded_header = try snapshot_transfer.decodeHeader(reply.data);
    try testing.expectEqual(log_host, decoded_header.host_idx);
    try testing.expectEqual(replica.frame.index_idx, decoded_header.index_idx);
    try testing.expectEqual(state_id, decoded_header.state);
    try testing.expectEqual(@as(u64, dump.len), decoded_header.dump_len);

    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    try testing.expect(session.active);
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expect(session.awaiting_commit);
    try testing.expectEqual(state_id, session.state);
    try testing.expectEqual(tag, session.tag);
    try testing.expectEqualStrings(paths.wal_path, session.wal_path.?);
    try testing.expectEqual(@as(u64, dump.len), session.dump_len);
    try testing.expectEqual(log_host, session.header.host_idx);
    try testing.expectEqual(replica.frame.index_idx, session.header.index_idx);
    try testing.expectEqual(state_id, session.header.state);
    try testing.expectEqual(@as(u64, dump.len), session.header.dump_len);
    try testing.expectEqual(snapshot_transfer.Phase.header, session.phase);
    try testing.expectEqual(@as(u64, dump.len), session.dump_cursor.dump_len);
    try testing.expectEqual(@as(u64, 0), session.dump_cursor.offset);
    try testing.expect(session.pending_failure == null);
    try testing.expect(session.snapshot_fd.isHeld());
    const pinned_fd = res_handle.borrow(&session.snapshot_fd);
    try testing.expect(!file.fdClosed(pinned_fd));
}

test "phase 2 snapshot no_snapshot on missing host line and empty state zero line" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    // No registry line names the host at all.
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "no_snapshot");

    // A committed line with state 0 is an empty source, not a snapshot source.
    const dump = try buildSnapshotDump(&replica, "empty state source");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, 0x55, 0, dump, &.{});
    defer paths.deinit(testing.allocator);
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "no_snapshot");
}

test "phase 2 snapshot registry_read_error for corrupt and short registry" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);

    try replica.ctrl.ensureIndexDir(replica.frame.index_idx);
    const registry = try replica.ctrl.registryPath(replica.frame.index_idx);
    defer testing.allocator.free(registry);

    try resources.writeRawFile(registry, "not a registry line\n");
    try expectSnapshotFailureReply(&replica, entry, outward[1], 1, "registry_read_error");

    try resources.writeRawFile(registry, "{\"host_idx\":1");
    try expectSnapshotFailureReply(&replica, entry, outward[1], 1, "registry_read_error");
}

test "phase 2 snapshot registry_read_error for unreadable registry" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);

    try replica.ctrl.ensureIndexDir(replica.frame.index_idx);
    const registry = try replica.ctrl.registryPath(replica.frame.index_idx);
    defer testing.allocator.free(registry);
    try testing.expectEqual(
        std.os.linux.E.SUCCESS,
        std.os.linux.errno(std.os.linux.mkdir(registry, 0o755)),
    );
    try expectSnapshotFailureReply(&replica, entry, outward[1], 1, "registry_read_error");
}

test "phase 2 snapshot snapshot_read_error for missing unreadable truncated wrong-version and invalid dumps" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    // Missing snapshot file.
    var paths = try installSnapshotSource(&replica, log_host, 0x201, 0x201, null, &.{});
    defer paths.deinit(testing.allocator);
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "snapshot_read_error");

    const dump = try buildSnapshotDump(&replica, "valid dump");
    defer testing.allocator.free(dump);

    // Truncated dump.
    try writeFileBytes(paths.snapshot, dump[0..@min(dump.len, 3)]);
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "snapshot_read_error");

    // Wrong snapshot version.
    const wrong_version = try testing.allocator.dupe(u8, dump);
    defer testing.allocator.free(wrong_version);
    wrong_version[0] +%= 1;
    try writeFileBytes(paths.snapshot, wrong_version);
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "snapshot_read_error");

    // Structurally invalid dump: valid header with trailing garbage.
    const trailing = try testing.allocator.alloc(u8, dump.len + 1);
    defer testing.allocator.free(trailing);
    @memcpy(trailing[0..dump.len], dump);
    trailing[dump.len] = 0;
    try writeFileBytes(paths.snapshot, trailing);
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "snapshot_read_error");

    // Unreadable snapshot path: a directory where the dump leaf belongs.
    _ = std.os.linux.unlink(paths.snapshot);
    try testing.expectEqual(
        std.os.linux.E.SUCCESS,
        std.os.linux.errno(std.os.linux.mkdir(paths.snapshot, 0o755)),
    );
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "snapshot_read_error");
}

test "phase 2 snapshot wal_read_error for missing malformed-tag and unreadable WAL" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    const dump = try buildSnapshotDump(&replica, "wal error dump");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, 0x301, 0x301, dump, &.{});
    defer paths.deinit(testing.allocator);

    // Missing tagged WAL file.
    _ = std.os.linux.unlink(paths.wal_path);
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "wal_read_error");

    // Registry WAL path with no parseable tag.
    const bad_wal = try testing.allocator.dupe(u8, "wal.1.0.not-a-tag");
    defer testing.allocator.free(bad_wal);
    try replica.ctrl.rewriteRegistry(replica.frame.index_idx, .{
        .host_idx = log_host,
        .snapshot_path = paths.snapshot,
        .wal_path = bad_wal,
        .state = 0x301,
    });
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "wal_read_error");

    // Unreadable tagged WAL: a directory at the WAL leaf.
    try testing.expectEqual(
        std.os.linux.E.SUCCESS,
        std.os.linux.errno(std.os.linux.mkdir(paths.wal_path, 0o755)),
    );
    try replica.ctrl.rewriteRegistry(replica.frame.index_idx, .{
        .host_idx = log_host,
        .snapshot_path = paths.snapshot,
        .wal_path = paths.wal_path,
        .state = 0x301,
    });
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "wal_read_error");
}

test "phase 2 snapshot accepts an undecided WAL tail without streaming it" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    const dump = try buildSnapshotDump(&replica, "undecided tail dump");
    defer testing.allocator.free(dump);
    const records = [_]snapshot_transfer.TestWalRecord{
        .{ .slice = 0x401, .position = 1, .status = .committed, .op = .nop },
        .{ .slice = 0x402, .position = 2, .status = .rejected, .op = .nop },
        // No terminal status: an undecided tail record must stay readable.
        .{ .slice = 0x403, .position = 3, .op = .nop },
    };
    var paths = try installSnapshotSource(
        &replica,
        log_host,
        0x410,
        0x410,
        dump,
        &records,
    );
    defer paths.deinit(testing.allocator);

    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    try testing.expect(session.active);
    try testing.expectEqual(@as(u128, 0x410), session.state);
    try testing.expectEqual(@as(u128, 0x410), session.tag);
    try testing.expectEqual(@as(u64, dump.len), session.dump_len);
    try testing.expect(session.pending_failure == null);

    // The whole stream is only the dump bytes and the empty final `.log`
    // chunk: the undecided WAL tail neither rejects the source nor leaks into
    // the transfer.
    _ = try finishSnapshotTransfer(&replica, entry, outward[1], log_host, 0x410, dump);
    try testing.expect(!session.active);
    try testing.expect(!session.snapshot_fd.isHeld());
}

test "phase 2 snapshot pending failure marker retries the same reply after a source appears" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    var seq: u16 = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, true);
    try pushDeliverSnapshotFrame(entry, entry.delivered, log_host);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 0), entry.delivered);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    const pending = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    try testing.expectEqualStrings("no_snapshot", pending.pending_failure.?);

    // While the retry is pending, a valid source appears. The pending reply
    // must stay the same `no_snapshot` failure rather than re-selecting.
    const dump = try buildSnapshotDump(&replica, "appears during backpressure");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, 0x501, 0x501, dump, &.{});
    defer paths.deinit(testing.allocator);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 0), entry.delivered);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqualStrings("no_snapshot", pending.pending_failure.?);

    seq = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, false);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const reply = try readSnapshotReply(outward[1], &buf);
    try testing.expectEqual(log_host, reply.host_id);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.delivery_failure, reply.kind);
    try testing.expectEqualStrings("no_snapshot", reply.diag);
    try testing.expect(!pending.active);
    try testing.expect(pending.pending_failure == null);

    // A repeated request now sees the new source and starts at seq_id 0.
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    try testing.expectEqual(@as(u64, 2), entry.delivered);
    try testing.expectEqual(@as(u64, 2), entry.seq_abs);
    try testing.expect(pending.active);
    try testing.expectEqual(@as(u32, 0), pending.seq_id);
    try testing.expect(pending.awaiting_commit);
    try testing.expectEqual(@as(u128, 0x501), pending.state);
    try testing.expectEqual(@as(u128, 0x501), pending.tag);
    const header_reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(@as(u32, 0), header_reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, header_reply.kind);
    try testing.expectEqual(@as(usize, snapshot_transfer.HEADER_LEN), header_reply.data.len);
}

test "phase 2 snapshot source pinning survives registry rewrite and concurrent local procedure" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    const dump_old = try buildSnapshotDump(&replica, "old source");
    defer testing.allocator.free(dump_old);
    var paths_old = try installSnapshotSource(&replica, log_host, 0x601, 0x601, dump_old, &.{});
    defer paths_old.deinit(testing.allocator);

    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const first_header = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(@as(u32, 0), first_header.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, first_header.kind);
    try testing.expectEqual(@as(usize, snapshot_transfer.HEADER_LEN), first_header.data.len);
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    try testing.expect(session.active);
    try testing.expect(session.awaiting_commit);
    const pinned_fd = res_handle.borrow(&session.snapshot_fd);
    try testing.expectEqual(@as(u128, 0x601), session.state);
    try testing.expectEqual(@as(u128, 0x601), session.tag);
    try testing.expectEqual(@as(u64, dump_old.len), session.dump_len);

    // A newer committed registry line must not change the started session.
    const dump_new = try buildSnapshotDump(&replica, "newer source with more bytes");
    defer testing.allocator.free(dump_new);
    var paths_new = try installSnapshotSource(&replica, log_host, 0x602, 0x602, dump_new, &.{});
    defer paths_new.deinit(testing.allocator);

    // A concurrent local snapshot procedure (its clone/files are not a
    // committed registry source) must not change the pin either.
    const k = try replica.ctrl.snapshot_slots.acquire();
    const job = try replica.ctrl.mintSnapshotJob(log_host, replica.frame.index_idx, 0x603, k, 1);
    replica.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
    replica.frame.snap.procedure = job;
    defer {
        replica.frame.snap.procedure = null;
        replica.ctrl.snapshot_slots.at(k).status = .idle;
        replica.ctrl.snapshot_slots.release(k);
        replica.ctrl.releaseSnapshotJob(job);
    }
    try writeFileBytes(job.snapshot_path, dump_new);
    const job_wal = try createWalFile(job.wal_path);
    _ = std.os.linux.close(job_wal);

    try testing.expect(session.active);
    try testing.expectEqual(@as(u128, 0x601), session.state);
    try testing.expectEqual(@as(u128, 0x601), session.tag);
    try testing.expectEqualStrings(paths_old.wal_path, session.wal_path.?);
    try testing.expectEqual(@as(u64, dump_old.len), session.dump_len);
    try testing.expectEqual(@as(u64, dump_old.len), session.header.dump_len);
    try testing.expectEqual(@as(u128, 0x601), session.header.state);
    try testing.expectEqual(pinned_fd, res_handle.borrow(&session.snapshot_fd));
    try testing.expect(!file.fdClosed(pinned_fd));

    // A repeated request replaces the session at seq_id 0 with the newest
    // committed line.
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    try testing.expectEqual(@as(u64, 2), entry.delivered);
    try testing.expectEqual(@as(u64, 2), entry.seq_abs);
    try testing.expect(session.active);
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expect(session.awaiting_commit);
    try testing.expectEqual(snapshot_transfer.Phase.header, session.phase);
    try testing.expectEqual(@as(u128, 0x602), session.state);
    try testing.expectEqual(@as(u128, 0x602), session.tag);
    try testing.expectEqualStrings(paths_new.wal_path, session.wal_path.?);
    try testing.expectEqual(@as(u64, dump_new.len), session.dump_len);
    const second_header = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(@as(u32, 0), second_header.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, second_header.kind);

    // Replacing the session closes the previous pinned descriptor even when
    // the new request has no source left.
    const replaced_fd = res_handle.borrow(&session.snapshot_fd);
    const registry = try replica.ctrl.registryPath(replica.frame.index_idx);
    defer testing.allocator.free(registry);
    _ = std.os.linux.unlink(registry);
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "no_snapshot");
    try testing.expect(file.fdClosed(replaced_fd));
    try testing.expect(!session.active);
    try testing.expect(!session.snapshot_fd.isHeld());
}

test "phase 2 snapshot never uses an uncommitted local snapshot procedure as source" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    try replica.ctrl.ensureIndexDir(replica.frame.index_idx);
    const k = try replica.ctrl.snapshot_slots.acquire();
    const job = try replica.ctrl.mintSnapshotJob(log_host, replica.frame.index_idx, 0x701, k, 1);
    replica.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
    replica.frame.snap.procedure = job;
    defer {
        replica.frame.snap.procedure = null;
        replica.ctrl.snapshot_slots.at(k).status = .idle;
        replica.ctrl.snapshot_slots.release(k);
        replica.ctrl.releaseSnapshotJob(job);
    }

    const dump = try buildSnapshotDump(&replica, "procedure only dump");
    defer testing.allocator.free(dump);
    try writeFileBytes(job.snapshot_path, dump);
    const job_wal = try createWalFile(job.wal_path);
    _ = std.os.linux.close(job_wal);

    // No registry line exists: the in-progress procedure is not a source.
    try expectSnapshotFailureReply(&replica, entry, outward[1], log_host, "no_snapshot");
}

test "phase 2 snapshot malformed request consumes without reply and unknown or ineligible peer cleans up" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    const dump = try buildSnapshotDump(&replica, "session cleanup source");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, 0x801, 0x801, dump, &.{});
    defer paths.deinit(testing.allocator);

    // Malformed request: consumed with a warning, no reply, existing session
    // stays pinned.
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    try testing.expect(session.active);
    const pinned_fd = res_handle.borrow(&session.snapshot_fd);
    const malformed = [_]u8{ 0xff, 0xff };
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const bad_len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = @truncate(entry.delivered),
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_SNAPSHOT,
        .op_payload = &malformed,
    });
    try entry.reorder.push(entry.delivered, wire[0..bad_len]);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 2), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expect(session.active);
    try testing.expect(!file.fdClosed(pinned_fd));

    // Unknown host id >= logic.logs.len consumes with warning and clears the
    // link's sessions, closing the pinned descriptor.
    try pushDeliverSnapshotFrame(entry, entry.delivered, 99);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 3), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expect(entry.runtime_state == null);
    try testing.expect(file.fdClosed(pinned_fd));

    // Ineligible peer: same consumption and cleanup behavior.
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    const session2 = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    try testing.expect(session2.active);
    const pinned_fd2 = res_handle.borrow(&session2.snapshot_fd);
    entry.silent = true;
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    try testing.expectEqual(@as(u64, 5), entry.delivered);
    try testing.expectEqual(@as(u64, 2), entry.seq_abs);
    try testing.expect(entry.runtime_state == null);
    try testing.expect(file.fdClosed(pinned_fd2));
}

test "phase 2 snapshot session cleanup on clear reset link death and teardown" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    const dump = try buildSnapshotDump(&replica, "lifecycle cleanup source");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, 0x901, 0x901, dump, &.{});
    defer paths.deinit(testing.allocator);

    // clearRuntimeState
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    const s1 = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    const fd1 = res_handle.borrow(&s1.snapshot_fd);
    entry.clearRuntimeState();
    try testing.expect(entry.runtime_state == null);
    try testing.expect(file.fdClosed(fd1));

    // Connection replacement resets the link the same way.
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    const s2 = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    const fd2 = res_handle.borrow(&s2.snapshot_fd);
    entry.resetConnection();
    try testing.expect(entry.runtime_state == null);
    try testing.expect(file.fdClosed(fd2));

    // Link death.
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    const s3 = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    const fd3 = res_handle.borrow(&s3.snapshot_fd);
    file.killLinkAt(&replica.frame, entry, "phase 2 death", zigring.monotonicNs());
    try testing.expect(entry.runtime_state == null);
    try testing.expect(file.fdClosed(fd3));

    // Teardown on a fresh link.
    {
        var replica2: file.ReplicaFixture = undefined;
        try replica2.init(0);
        defer replica2.deinit();

        const outward2 = try socketPair();
        defer _ = std.os.linux.close(outward2[1]);
        const entry2 = try replica2.attach(1, outward2);
        var paths2 = try installSnapshotSource(&replica2, log_host, 0x902, 0x902, dump, &.{});
        defer paths2.deinit(testing.allocator);

        try sendAndDrainSnapshotRequest(&replica2, entry2, log_host);
        const s4 = file.responderSnapshotSessionFor(&replica2.frame, entry2, log_host) orelse return error.MissingSnapshotSession;
        const fd4 = res_handle.borrow(&s4.snapshot_fd);
        file.teardownLinks(&replica2.frame);
        try testing.expect(entry2.runtime_state == null);
        try testing.expect(file.fdClosed(fd4));

        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        while (zigring.monotonicNs() < deadline) {
            if (replica2.frame.ring.ring.popCQE()) |cqe| {
                file.stepCQE(&replica2.frame, cqe);
                continue;
            }
            if (file.fdClosed(outward2[0])) break;
            std.atomic.spinLoopHint();
        }
    }
}

test "phase 2 snapshot responder deinit closes pinned fd and frees buffers" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    const dump = try buildSnapshotDump(&replica, "deinit cleanup source");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, 0xA01, 0xA01, dump, &.{});
    defer paths.deinit(testing.allocator);

    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    const pinned_fd = res_handle.borrow(&session.snapshot_fd);
    try testing.expect(!file.fdClosed(pinned_fd));

    replica.deinit();
    try testing.expect(file.fdClosed(pinned_fd));
}

// ============================================================================
// Phase 3: responder snapshot stream protocol, commits, and backpressure
// ============================================================================

fn buildLargeSnapshotDump(f: *file.ReplicaFixture, payload_len: usize) ![]u8 {
    const allocator = std.testing.allocator;
    const payload = try allocator.alloc(u8, payload_len);
    defer allocator.free(payload);
    for (payload, 0..) |*byte, idx| byte.* = @truncate((idx * 7 + 3) % 251);
    return buildSnapshotDump(f, payload);
}

fn setAllSnapshotSendBusy(entry: *cluster_transport.LinkEntry, busy: bool) void {
    var seq: u16 = 0;
    while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, busy);
}

fn expectSnapshotHeaderReply(
    reply: SnapshotReply,
    host_id: u8,
    index_idx: u16,
    state_id: u128,
    dump_len: u64,
) !void {
    const testing = std.testing;
    try testing.expectEqual(host_id, reply.host_id);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, reply.kind);
    try testing.expect(!reply.final);
    try testing.expectEqual(@as(usize, snapshot_transfer.HEADER_LEN), reply.data.len);
    const header = try snapshot_transfer.decodeHeader(reply.data);
    try testing.expectEqual(host_id, header.host_idx);
    try testing.expectEqual(index_idx, header.index_idx);
    try testing.expectEqual(state_id, header.state);
    try testing.expectEqual(dump_len, header.dump_len);
}

test "phase 3 snapshot socket stream sends header chunks commits and final empty log" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const state_id: u128 = 0x1101;

    const dump = try buildLargeSnapshotDump(&replica, 9000);
    defer testing.allocator.free(dump);
    try testing.expect(dump.len > 2 * snapshot_transfer.DUMP_CHUNK_MAX);
    var paths = try installSnapshotSource(&replica, log_host, 0x1101, state_id, dump, &.{});
    defer paths.deinit(testing.allocator);

    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);

    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    const chunks = try finishSnapshotTransfer(
        &replica,
        entry,
        outward[1],
        log_host,
        state_id,
        dump,
    );
    const expected_chunks = (dump.len + snapshot_transfer.DUMP_CHUNK_MAX - 1) /
        snapshot_transfer.DUMP_CHUNK_MAX;
    try testing.expectEqual(expected_chunks, chunks);
    try testing.expect(chunks >= 3);
    try testing.expect(!session.active);
    try testing.expect(!session.snapshot_fd.isHeld());
}

test "phase 3 snapshot dump_len zero sends header then final empty log without WAL bytes" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const state_id: u128 = 0x1201;
    const tag: u128 = 0x1201;

    const dump = try buildSnapshotDump(&replica, "zero dump source");
    defer testing.allocator.free(dump);
    const records = [_]snapshot_transfer.TestWalRecord{
        .{ .slice = 0x1202, .position = 1, .status = .committed, .op = .nop },
        .{ .slice = 0x1203, .position = 2, .status = .rejected, .op = .nop },
        .{ .slice = 0x1204, .position = 3, .op = .nop },
    };
    var paths = try installSnapshotSource(&replica, log_host, tag, state_id, dump, &records);
    defer paths.deinit(testing.allocator);

    // Hold the header send so the pinned session can be inspected before the
    // stream starts, then model a zero-byte dump header on the same session.
    setAllSnapshotSendBusy(entry, true);
    try pushDeliverSnapshotFrame(entry, entry.delivered, log_host);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 0), entry.delivered);
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    try testing.expect(session.active);
    try testing.expect(session.request_retry);
    const pinned_fd = res_handle.borrow(&session.snapshot_fd);
    session.dump_len = 0;
    session.header.dump_len = 0;
    session.dump_cursor = snapshot_transfer.DumpCursor.init(0);

    setAllSnapshotSendBusy(entry, false);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);

    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try expectSnapshotHeaderReply(
        reply,
        log_host,
        replica.frame.index_idx,
        state_id,
        0,
    );
    try testing.expectEqual(snapshot_transfer.Phase.header, session.phase);

    // Committing the header advances straight to the empty final `.log` chunk.
    try commitSnapshotSequence(&replica, entry, log_host, 0);
    try testing.expectEqual(@as(u64, 2), entry.seq_abs);
    reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(log_host, reply.host_id);
    try testing.expectEqual(@as(u32, 1), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.log, reply.kind);
    try testing.expect(reply.final);
    try testing.expectEqual(@as(usize, 0), reply.data.len);
    try testing.expectEqual(snapshot_transfer.Phase.final_log, session.phase);
    try testing.expect(session.awaiting_commit);

    try commitSnapshotSequence(&replica, entry, log_host, 1);
    try testing.expectEqual(@as(u64, 2), entry.seq_abs);
    try testing.expect(!session.active);
    try testing.expect(!session.snapshot_fd.isHeld());
    try testing.expect(file.fdClosed(pinned_fd));
}

test "phase 3 snapshot backpressure at header chunk final and commit keeps cursor and seq" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const state_id: u128 = 0x1301;

    const dump = try buildLargeSnapshotDump(&replica, 5000);
    defer testing.allocator.free(dump);
    try testing.expect(dump.len > snapshot_transfer.DUMP_CHUNK_MAX);
    try testing.expect(dump.len < 2 * snapshot_transfer.DUMP_CHUNK_MAX);
    var paths = try installSnapshotSource(&replica, log_host, 0x1301, state_id, dump, &.{});
    defer paths.deinit(testing.allocator);

    // Backpressure on the request: the frame replays without restarting or
    // re-pinning the source.
    setAllSnapshotSendBusy(entry, true);
    try pushDeliverSnapshotFrame(entry, entry.delivered, log_host);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 0), entry.delivered);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    try testing.expect(session.active);
    try testing.expect(session.request_retry);
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expectEqual(@as(u64, 0), session.dump_cursor.offset);
    try testing.expectEqual(snapshot_transfer.Phase.header, session.phase);
    const pinned_fd = res_handle.borrow(&session.snapshot_fd);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 0), entry.delivered);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expect(session.request_retry);
    try testing.expectEqual(pinned_fd, res_handle.borrow(&session.snapshot_fd));

    setAllSnapshotSendBusy(entry, false);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expect(session.awaiting_commit);
    try testing.expect(!session.request_retry);
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expectEqual(@as(u64, 0), session.dump_cursor.offset);

    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try expectSnapshotHeaderReply(reply, log_host, replica.frame.index_idx, state_id, @intCast(dump.len));

    // Backpressure while sending the next response after the header commit:
    // the commit frame replays and neither offset nor seq moves.
    setAllSnapshotSendBusy(entry, true);
    const commit_header_abs = entry.delivered;
    try pushSnapshotCommitFrame(entry, log_host, 0, commit_header_abs);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_header_abs, entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expectEqual(@as(u64, 0), session.dump_cursor.offset);
    try testing.expect(session.next_pending);
    try testing.expect(session.awaiting_commit);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_header_abs, entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expectEqual(@as(u64, 0), session.dump_cursor.offset);

    setAllSnapshotSendBusy(entry, false);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_header_abs + 1, entry.delivered);
    try testing.expectEqual(@as(u64, 2), entry.seq_abs);
    const first_len: usize = @intCast(session.pending_chunk_len);
    try testing.expectEqual(@as(usize, snapshot_transfer.DUMP_CHUNK_MAX), first_len);
    try testing.expectEqual(snapshot_transfer.Phase.data, session.phase);
    try testing.expectEqual(@as(u32, 1), session.seq_id);
    try testing.expectEqual(@as(u64, 0), session.dump_cursor.offset);
    try testing.expect(!session.next_pending);

    reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(@as(u32, 1), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, reply.kind);
    try testing.expect(!reply.final);
    try testing.expectEqual(first_len, reply.data.len);
    try testing.expectEqualSlices(u8, dump[0..first_len], reply.data);
    var covered: usize = first_len;

    // Backpressure on the chunk commit: offset stays at the sent chunk's start
    // and seq stays on the sent chunk until the next response is submitted.
    setAllSnapshotSendBusy(entry, true);
    const commit_chunk_abs = entry.delivered;
    try pushSnapshotCommitFrame(entry, log_host, 1, commit_chunk_abs);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_chunk_abs, entry.delivered);
    try testing.expectEqual(@as(u64, 2), entry.seq_abs);
    try testing.expectEqual(@as(u32, 1), session.seq_id);
    try testing.expectEqual(@as(u64, 0), session.dump_cursor.offset);
    try testing.expect(session.next_pending);

    setAllSnapshotSendBusy(entry, false);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_chunk_abs + 1, entry.delivered);
    try testing.expectEqual(@as(u64, 3), entry.seq_abs);
    try testing.expectEqual(snapshot_transfer.Phase.data, session.phase);
    try testing.expectEqual(@as(u32, 2), session.seq_id);
    try testing.expectEqual(@as(u64, @intCast(first_len)), session.dump_cursor.offset);
    const second_len: usize = @intCast(session.pending_chunk_len);
    try testing.expectEqual(dump.len - first_len, second_len);

    reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(@as(u32, 2), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, reply.kind);
    try testing.expect(!reply.final);
    try testing.expectEqual(second_len, reply.data.len);
    try testing.expectEqualSlices(u8, dump[covered..][0..second_len], reply.data);
    covered += second_len;
    try testing.expectEqual(dump.len, covered);

    // Backpressure while sending the final empty `.log` chunk after the last
    // data commit: the cursor stays on the last data chunk.
    setAllSnapshotSendBusy(entry, true);
    const commit_last_abs = entry.delivered;
    try pushSnapshotCommitFrame(entry, log_host, 2, commit_last_abs);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_last_abs, entry.delivered);
    try testing.expectEqual(@as(u64, 3), entry.seq_abs);
    try testing.expectEqual(@as(u32, 2), session.seq_id);
    try testing.expectEqual(@as(u64, @intCast(first_len)), session.dump_cursor.offset);
    try testing.expectEqual(snapshot_transfer.Phase.data, session.phase);
    try testing.expect(session.next_pending);

    setAllSnapshotSendBusy(entry, false);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_last_abs + 1, entry.delivered);
    try testing.expectEqual(@as(u64, 4), entry.seq_abs);
    try testing.expectEqual(snapshot_transfer.Phase.final_log, session.phase);
    try testing.expectEqual(@as(u32, 3), session.seq_id);
    try testing.expectEqual(@as(u64, @intCast(dump.len)), session.dump_cursor.offset);
    try testing.expect(!session.next_pending);

    reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(@as(u32, 3), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.log, reply.kind);
    try testing.expect(reply.final);
    try testing.expectEqual(@as(usize, 0), reply.data.len);

    try commitSnapshotSequence(&replica, entry, log_host, 3);
    try testing.expectEqual(@as(u64, 4), entry.seq_abs);
    try testing.expect(!session.active);
    try testing.expect(!session.snapshot_fd.isHeld());
    try testing.expect(file.fdClosed(pinned_fd));
}

test "phase 3 snapshot commit mismatch stale and malformed commits do not advance" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const state_id: u128 = 0x1401;

    const dump = try buildSnapshotDump(&replica, "commit discipline source");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, 0x1401, state_id, dump, &.{});
    defer paths.deinit(testing.allocator);

    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try expectSnapshotHeaderReply(reply, log_host, replica.frame.index_idx, state_id, @intCast(dump.len));
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    const sends_before = entry.seq_abs;

    // Wrong sequence number: consumed, ignored, no response.
    const mismatch_abs = entry.delivered;
    try pushSnapshotCommitFrame(entry, log_host, 7, mismatch_abs);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(mismatch_abs + 1, entry.delivered);
    try testing.expectEqual(sends_before, entry.seq_abs);
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expect(session.awaiting_commit);
    try testing.expectEqual(snapshot_transfer.Phase.header, session.phase);

    // Unknown host id: stale, consumed, no response.
    const unknown_abs = entry.delivered;
    try pushSnapshotCommitFrame(entry, 99, 0, unknown_abs);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(unknown_abs + 1, entry.delivered);
    try testing.expectEqual(sends_before, entry.seq_abs);
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expect(session.awaiting_commit);

    // No session for this valid host id: stale, consumed, no response.
    const other_host_abs = entry.delivered;
    try pushSnapshotCommitFrame(entry, 0, 0, other_host_abs);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(other_host_abs + 1, entry.delivered);
    try testing.expectEqual(sends_before, entry.seq_abs);

    // Malformed commit payload: consumed with warning, session untouched.
    const malformed = [_]u8{ 0xff, 0xff };
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const bad_abs = entry.delivered;
    const bad_len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = @truncate(bad_abs),
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT,
        .op_payload = &malformed,
    });
    try entry.reorder.push(bad_abs, wire[0..bad_len]);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(bad_abs + 1, entry.delivered);
    try testing.expectEqual(sends_before, entry.seq_abs);
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expect(session.awaiting_commit);
    try testing.expectEqual(@as(u64, 0), session.dump_cursor.offset);

    // The matching commit finally advances and sends the first data chunk.
    try commitSnapshotSequence(&replica, entry, log_host, 0);
    try testing.expectEqual(sends_before + 1, entry.seq_abs);
    try testing.expectEqual(snapshot_transfer.Phase.data, session.phase);
    try testing.expectEqual(@as(u32, 1), session.seq_id);
    reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(@as(u32, 1), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, reply.kind);
    try testing.expect(!reply.final);
    try testing.expectEqualSlices(u8, dump, reply.data);

    // Completing the transfer: commit data, final empty log, commit final.
    try commitSnapshotSequence(&replica, entry, log_host, 1);
    reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(@as(u32, 2), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.log, reply.kind);
    try testing.expect(reply.final);
    try commitSnapshotSequence(&replica, entry, log_host, 2);
    try testing.expect(!session.active);
    try testing.expect(!session.snapshot_fd.isHeld());
}

test "phase 3 snapshot read error closes fd and sends one delivery_failure with backpressure retry" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const state_id: u128 = 0x1501;

    const dump = try buildSnapshotDump(&replica, "read error source");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, 0x1501, state_id, dump, &.{});
    defer paths.deinit(testing.allocator);

    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const header_reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try expectSnapshotHeaderReply(
        header_reply,
        log_host,
        replica.frame.index_idx,
        state_id,
        @intCast(dump.len),
    );
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    const pinned_fd = res_handle.borrow(&session.snapshot_fd);

    // Truncate the file behind the pinned descriptor so the next data read
    // fails; hold sends backpressured so the failure reply must retry.
    try writeFileBytes(paths.snapshot, "");
    setAllSnapshotSendBusy(entry, true);
    const commit_abs = entry.delivered;
    const sends_before = entry.seq_abs;
    try pushSnapshotCommitFrame(entry, log_host, 0, commit_abs);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_abs, entry.delivered);
    try testing.expectEqual(sends_before, entry.seq_abs);
    try testing.expect(session.active);
    try testing.expectEqualStrings("snapshot_read_error", session.pending_failure.?);
    try testing.expectEqual(@as(u32, 1), session.pending_failure_seq);
    try testing.expect(file.fdClosed(pinned_fd));

    // Replaying the commit retries the same failure without duplicating it or
    // spinning past the cursor.
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_abs, entry.delivered);
    try testing.expectEqual(sends_before, entry.seq_abs);
    try testing.expectEqualStrings("snapshot_read_error", session.pending_failure.?);

    setAllSnapshotSendBusy(entry, false);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_abs + 1, entry.delivered);
    try testing.expectEqual(sends_before + 1, entry.seq_abs);
    try testing.expect(!session.active);
    try testing.expect(session.pending_failure == null);
    try testing.expect(!session.snapshot_fd.isHeld());

    const reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(log_host, reply.host_id);
    try testing.expectEqual(@as(u32, 1), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.delivery_failure, reply.kind);
    try testing.expectEqualStrings("snapshot_read_error", reply.diag);

    // One failure for the exchange: draining again sends nothing more.
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(sends_before + 1, entry.seq_abs);
}

test "phase 3 snapshot terminal send failure clears session and closes fd and repeat starts at zero" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const state_id: u128 = 0x1601;

    const dump = try buildSnapshotDump(&replica, "send failure source");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, 0x1601, state_id, dump, &.{});
    defer paths.deinit(testing.allocator);

    // Pin the session under backpressure before its header send fails.
    setAllSnapshotSendBusy(entry, true);
    try pushDeliverSnapshotFrame(entry, entry.delivered, log_host);
    file.drainFrames(&replica.frame, entry);
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;
    const fd1 = res_handle.borrow(&session.snapshot_fd);
    session.test_send_failure = true;
    setAllSnapshotSendBusy(entry, false);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expect(!session.active);
    try testing.expect(!session.snapshot_fd.isHeld());
    try testing.expect(file.fdClosed(fd1));

    // A repeated request starts clean at seq_id 0 and pins a fresh fd.
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    try testing.expectEqual(@as(u64, 2), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const header_reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try expectSnapshotHeaderReply(
        header_reply,
        log_host,
        replica.frame.index_idx,
        state_id,
        @intCast(dump.len),
    );
    try testing.expect(session.active);
    try testing.expect(session.awaiting_commit);
    const fd2 = res_handle.borrow(&session.snapshot_fd);

    // A matching commit whose next response send fails terminally also clears
    // the session and closes the descriptor.
    session.test_send_failure = true;
    const commit_abs = entry.delivered;
    const sends_before = entry.seq_abs;
    try pushSnapshotCommitFrame(entry, log_host, 0, commit_abs);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(commit_abs + 1, entry.delivered);
    try testing.expectEqual(sends_before, entry.seq_abs);
    try testing.expect(!session.active);
    try testing.expect(!session.snapshot_fd.isHeld());
    try testing.expect(file.fdClosed(fd2));

    // Another repeated request again starts at seq_id 0.
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    try testing.expectEqual(sends_before + 1, entry.seq_abs);
    try testing.expect(session.active);
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expect(session.awaiting_commit);
    const again = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try expectSnapshotHeaderReply(
        again,
        log_host,
        replica.frame.index_idx,
        state_id,
        @intCast(dump.len),
    );
}

test "phase 3 snapshot repeated request resets to seq zero mid-transfer" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const state_id: u128 = 0x1701;

    const dump = try buildLargeSnapshotDump(&replica, 5000);
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(&replica, log_host, 0x1701, state_id, dump, &.{});
    defer paths.deinit(testing.allocator);

    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try expectSnapshotHeaderReply(reply, log_host, replica.frame.index_idx, state_id, @intCast(dump.len));
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse return error.MissingSnapshotSession;

    try commitSnapshotSequence(&replica, entry, log_host, 0);
    reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(@as(u32, 1), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, reply.kind);
    try testing.expectEqual(@as(usize, snapshot_transfer.DUMP_CHUNK_MAX), reply.data.len);

    // A repeated request while chunk seq 1 is outstanding replaces the session
    // and restarts the stream at seq 0. The replacement pins a live fd (the old
    // fd number may be reused, so closure is proven by the source-pinning test
    // that replaces the session with no source left).
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    try testing.expect(session.active);
    try testing.expect(session.snapshot_fd.isHeld());
    try testing.expectEqual(@as(u32, 0), session.seq_id);
    try testing.expect(session.awaiting_commit);
    try testing.expectEqual(snapshot_transfer.Phase.header, session.phase);
    try testing.expectEqual(@as(u64, 0), session.dump_cursor.offset);

    reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try expectSnapshotHeaderReply(reply, log_host, replica.frame.index_idx, state_id, @intCast(dump.len));

    // The restarted stream replays dump bytes from offset 0.
    try commitSnapshotSequence(&replica, entry, log_host, 0);
    reply = try readPumpedSnapshotReply(&replica, entry, outward[1], &buf);
    try testing.expectEqual(@as(u32, 1), reply.seq_id);
    try testing.expectEqual(SnapshotReplyKind.snapshot, reply.kind);
    try testing.expectEqual(@as(usize, snapshot_transfer.DUMP_CHUNK_MAX), reply.data.len);
    try testing.expectEqualSlices(
        u8,
        dump[0..snapshot_transfer.DUMP_CHUNK_MAX],
        reply.data,
    );
}

// ============================================================================
// Phase 6: production wiring verification and focused regressions
// ============================================================================

fn expectRecordExactKeys(record: *const StartupLogRecord, keys: []const []const u8) !void {
    const obj = record.parsed.value.object;
    try std.testing.expectEqual(keys.len + 3, obj.count());
    for ([_][]const u8{ "time", "level", "message" }) |base| {
        try std.testing.expect(record.field(base) != null);
    }
    for (keys) |key| {
        try std.testing.expect(record.field(key) != null);
    }
}

test "phase 6 cold start versus durable prior restart across index threads and multiple indices" {
    const testing = std.testing;

    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);
    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();
    try seedSurvivorDirect(&source, 0, 1);
    try testing.expectEqual(@as(u128, 1), source.sets[0].state);

    var index_idx: u16 = 0;
    while (index_idx < 2) : (index_idx += 1) {
        var cold_tmp = std.testing.tmpDir(.{});
        defer cold_tmp.cleanup();
        const cold_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{cold_tmp.sub_path[0..]});
        defer testing.allocator.free(cold_dir);
        var cold: SurvivorFixture = undefined;
        try cold.init(cold_dir, 0, index_idx, 2);
        defer cold.deinit();
        cold.ctrl.setClientAccepting(index_idx, false);
        cold.ctrl.setPeerAccepting(index_idx, true);
        const other: u16 = 1 - index_idx;
        cold.ctrl.setClientAccepting(other, true);

        file.beginIndexStartup(&cold.frame, .{});
        try testing.expectEqual(@as(?consensus_driver.RestartPhase, .idle), cold.logic.restartPhase());
        try testing.expect(!cold.frame.restart_armed);
        file.syncClientReadiness(&cold.frame);
        try testing.expect(cold.ctrl.acceptsClient(index_idx));
        try testing.expect(cold.ctrl.acceptsClient(other));
        try testing.expect(cold.ctrl.acceptsPeer(index_idx));
        try testing.expectEqual(@as(u64, 1), cold.logic.logs[0].status.tail);

        var durable_tmp = std.testing.tmpDir(.{});
        defer durable_tmp.cleanup();
        const durable_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{durable_tmp.sub_path[0..]});
        defer testing.allocator.free(durable_dir);
        var durable: SurvivorFixture = undefined;
        try durable.init(durable_dir, 0, index_idx, 2);
        defer durable.deinit();
        try writeRecoveredStartupPairs(&durable, &source);
        const outcome = try recoverStartupPairs(&durable);
        try testing.expect(outcome.durable_prior_state);
        try testing.expectEqual(@as(u128, 1), durable.sets[0].state);
        try testing.expectEqual(@as(usize, 1), durable.sets[0].sessions.count());

        durable.ctrl.setClientAccepting(index_idx, false);
        durable.ctrl.setPeerAccepting(index_idx, true);
        durable.ctrl.setClientAccepting(other, true);
        file.beginIndexStartup(&durable.frame, outcome);
        try testing.expect(durable.frame.restart_armed);
        try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), durable.logic.restartPhase());
        try testing.expectEqual(@as(u8, 0), durable.logic.restart.host);
        try testing.expectEqual(@as(u32, 1), durable.logic.restart.epoch);
        try testing.expectEqual(@as(u128, 1), durable.logic.restartIsolate(0).lost_host_state_id);

        file.syncClientReadiness(&durable.frame);
        try testing.expect(!durable.ctrl.acceptsClient(index_idx));
        try testing.expect(durable.ctrl.acceptsClient(other));
        try testing.expect(durable.ctrl.acceptsPeer(index_idx));
        try testing.expectEqual(@as(u64, 1), durable.logic.logs[0].status.tail);
    }
}

test "phase 6 fast restart preserves active sessions and preexisting replay queue entries" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();

    // Active session 2 and a pre-existing queued session 1 whose blob and
    // absolute retry_time must survive the fast restart byte-for-byte.
    f.sets[0].state = 1;
    _ = try f.ctrl.applyIndexOp(&f.sets[0], .{ .create = .{ .compensator = "marker", .payload = "a" } });
    f.sets[0].state = 2;
    _ = try f.ctrl.applyIndexOp(&f.sets[0], .{ .create = .{ .compensator = "marker", .payload = "b" } });
    f.sets[0].state = 3;
    _ = try f.ctrl.applyIndexOp(&f.sets[0], .{ .repeat = .{
        .session_id = 1,
        .retry_time = 0x33,
        .attempted = false,
    } });
    try testing.expectEqual(@as(u32, 1), f.sets[0].order.len());
    try testing.expectEqual(@as(usize, 1), f.sets[0].sessions.count());
    try testing.expectEqual(@as(usize, 1), f.sets[0].replay_queue.count());
    const pre_blob = try testing.allocator.dupe(u8, (try f.sets[0].replay_queue.peek()).?);
    defer testing.allocator.free(pre_blob);

    f.ctrl.setClientAccepting(0, false);
    f.ctrl.setPeerAccepting(0, true);
    file.beginIndexStartup(&f.frame, .{ .durable_prior_state = true });
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), f.logic.restartPhase());

    const now = zigring.monotonicNs();
    _ = try f.attachHealthy(2, now);
    file.onWheelTick(&f.frame);
    try testing.expect(f.logic.logs[0].status.tail > 1);
    try completeOwnRestartChainPlan(&f);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .finalizing), f.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.immediate_finalization, f.logic.restart_probe.branch);
    try testing.expectEqual(@as(usize, 1), f.sets[0].replay_queue.count());

    const delay_ns: u64 = @intCast(f.cfg.compensation_delay.value());
    const capture_time: u64 = 2_000_000_000;
    file.chainTickAt(&f.frame, capture_time);
    try completeOwnRestartChainPlan(&f);
    try testing.expectEqual(@as(u32, 0), f.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), f.sets[0].sessions.count());
    try testing.expectEqual(@as(usize, 2), f.sets[0].replay_queue.count());

    file.chainTickAt(&f.frame, capture_time + 500);
    try completeOwnRestartChainPlan(&f);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), f.logic.restartPhase());
    try testing.expect(f.logic.restart_probe.finalized);
    try testing.expect(f.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 2), f.sets[0].replay_queue.count());
    try testing.expectEqual(@as(u32, 0), f.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), f.sets[0].sessions.count());

    // Pre-existing blob byte-for-byte with original retry_time; captured
    // active session due at plan time + compensation_delay, both exactly once.
    const first = (try f.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(first);
    try testing.expectEqualSlices(u8, pre_blob, first);
    try testing.expectEqual(@as(u64, 0x33), std.mem.readInt(u64, first[replay_queue.RETRY_TIME_OFF..][0..8], .little));
    const first_sd = try consensus_driver.blobSession(&f.ctrl, first);
    defer consensus_driver.freeSessionData(first_sd);
    try testing.expectEqual(@as(u128, 1), first_sd.original_id);

    const second = (try f.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(second);
    try testing.expectEqual(
        capture_time +% delay_ns,
        std.mem.readInt(u64, second[replay_queue.RETRY_TIME_OFF..][0..8], .little),
    );
    const second_sd = try consensus_driver.blobSession(&f.ctrl, second);
    defer consensus_driver.freeSessionData(second_sd);
    try testing.expectEqual(@as(u128, 2), second_sd.original_id);
    try testing.expectEqual(@as(u32, 0), second_sd.retry_count);
    try testing.expectEqual(@as(usize, 0), f.sets[0].replay_queue.count());

    // Immediate finalization already happened with a non-empty own queue and
    // no further chain command or duplicate capture is authored.
    const tail_after = f.logic.logs[0].status.tail;
    file.chainTickAt(&f.frame, capture_time + 1000);
    try testing.expectEqual(tail_after, f.logic.logs[0].status.tail);
    try testing.expect(f.logic.chainOf(0, 0).?.finished);
}

test "phase 6 wait for capture before and after rejection observation does not duplicate delivery" {
    const testing = std.testing;

    // (a) capture_finish after the own rejection observation: normal wait
    // branch; captured active session and queued session move once, the closed
    // session is absent, and operational delivery authors nothing.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        defer testing.allocator.free(dir);
        var f: SurvivorFixture = undefined;
        try f.init(dir, 0, 0, 1);
        defer f.deinit();

        const terminal = try seedWaitOldEpochState(&f.ctrl, &f.sets[0]);
        f.ctrl.setClientAccepting(0, false);
        f.ctrl.setPeerAccepting(0, true);
        f.logic.beginRestart(0);
        var view = consensus_driver.SurvivorView{};
        view.reachable.set(0);
        view.reachable.set(1);
        const own_seq = (try f.logic.onRestartTick(view, 1_000)).?;
        const own_plan = own_seq.items[own_seq.len - 1];
        f.logic.commitMutation(own_seq.slice(), 1, 0);
        const reject_bits = [_]u8{0};
        f.logic.onEnvelope(0, .{
            .start_state_idx = own_plan.slice,
            .no_of_decisions = 1,
            .decisions = &reject_bits,
        });
        try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), f.logic.restartPhase());
        try testing.expectEqual(consensus_driver.RestartBranch.await_capture_finish, f.logic.restart_probe.branch);

        try f.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 1);
        f.logic.carrier = .{};
        try f.apply(1, .{ .capture = .{
            .lost_host_id = 0,
            .host_id = 1,
            .host_state_id = 1,
            .n = 1,
            .retry_time = 0x44,
        } }, 3);
        f.logic.carrier = .{};
        try f.apply(1, .{ .capture_compensate = .{
            .lost_host_id = 0,
            .host_id = 1,
            .host_state_id = 3,
            .n = 1,
        } }, 5);
        f.logic.carrier = .{};
        try f.apply(1, .{ .capture_finish = .{
            .lost_host_id = 0,
            .host_id = 1,
            .host_state_id = 5,
        } }, 7);
        f.logic.carrier = .{};

        try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), f.logic.restartPhase());
        try testing.expect(f.logic.restart_probe.finalized);
        try testing.expectEqual(@as(usize, 0), f.sets[0].order.len());
        try testing.expectEqual(@as(usize, 0), f.sets[0].sessions.count());
        try testing.expectEqual(@as(usize, 0), f.sets[0].replay_queue.count());
        try testing.expectEqual(@as(usize, 2), f.sets[1].replay_queue.count());
        try testing.expectEqual(@as(u32, 1), state.epochOf(f.sets[0].state));
        try testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);

        file.compensationTick(&f.frame);
        file.onWheelDue(&f.frame);
        try testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);
        try testing.expectEqual(@as(usize, 0), f.sets[0].sessions.count());
        try testing.expectEqual(@as(usize, 0), f.sets[0].replay_queue.count());
        try testing.expectEqual(@as(usize, 2), f.sets[1].replay_queue.count());
    }

    // (b) capture_finish before the own rejection observation: the host stays
    // operational and the late rejection never regresses or reshapes state.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        defer testing.allocator.free(dir);
        var f: SurvivorFixture = undefined;
        try f.init(dir, 0, 0, 1);
        defer f.deinit();

        f.sets[0].state = 5;
        const terminal: u128 = 5;
        f.logic.beginRestart(0);
        var view = consensus_driver.SurvivorView{};
        view.reachable.set(0);
        view.reachable.set(1);
        const own_seq = (try f.logic.onRestartTick(view, 1_000)).?;
        const own_plan = own_seq.items[own_seq.len - 1];
        f.logic.commitMutation(own_seq.slice(), 1, 0);

        try f.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 1);
        f.logic.carrier = .{};
        try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), f.logic.restartPhase());
        try testing.expectEqual(consensus_driver.RestartBranch.await_capture_finish, f.logic.restart_probe.branch);
        try f.apply(1, .{ .capture_finish = .{
            .lost_host_id = 0,
            .host_id = 1,
            .host_state_id = 1,
        } }, 3);
        f.logic.carrier = .{};
        try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), f.logic.restartPhase());
        try testing.expect(f.logic.restart_probe.finalized);
        try testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);
        try testing.expectEqual(@as(u32, 1), state.epochOf(f.sets[0].state));

        // Late own rejection via full-slice decision and envelope paths.
        f.logic.onDecision(0, 1, .{
            .state_id = own_plan.slice,
            .decision = .rejected_you_are_late,
        });
        const reject_bits = [_]u8{0};
        f.logic.onEnvelope(0, .{
            .start_state_idx = own_plan.slice,
            .no_of_decisions = 1,
            .decisions = &reject_bits,
        });
        f.logic.restartIsolateFailed();
        f.logic.restartCaptureFinish(0);
        try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), f.logic.restartPhase());
        try testing.expectEqual(consensus_driver.RestartBranch.await_capture_finish, f.logic.restart_probe.branch);
        try testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);
        try testing.expectEqual(@as(u32, 1), state.epochOf(f.sets[0].state));
        try testing.expectEqual(@as(usize, 0), f.sets[0].order.len());
        try testing.expectEqual(@as(usize, 0), f.sets[0].sessions.count());
        try testing.expectEqual(@as(usize, 0), f.sets[0].replay_queue.count());
    }
}

test "phase 6 crash after own self-isolate apply resumes without second epoch or isolate" {
    const testing = std.testing;

    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);
    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 1, 0, 1);
    defer source.deinit();

    try seedSurvivorDirect(&source, 1, 2);
    try source.apply(1, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 2 } }, 3);
    source.logic.carrier = .{};
    try testing.expect(source.logic.isSelfAuthoredChain(1, 0));
    try testing.expect(!source.logic.chainOf(1, 0).?.finished);
    try testing.expectEqual(@as(u32, 1), state.epochOf(source.sets[1].state));
    try testing.expectEqual(@as(u128, 2), source.sets[1].terminal);
    try testing.expectEqual(@as(u32, 2), source.sets[1].order.len());

    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 1, 0, 1);
    defer target.deinit();
    try writeRecoveredStartupPairs(&target, &source);
    const outcome = try recoverStartupPairs(&target);
    try testing.expect(outcome.durable_prior_state);

    target.ctrl.setClientAccepting(0, false);
    target.ctrl.setPeerAccepting(0, true);
    var capture = try StartupLogCapture.begin();
    defer capture.cancel();
    file.beginIndexStartup(&target.frame, outcome);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .finalizing), target.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.immediate_finalization, target.logic.restart_probe.branch);
    try testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[1].state));
    try testing.expectEqual(@as(u128, 2), target.sets[1].terminal);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[1].status.tail);
    try testing.expect(!target.logic.recoveryDone());

    // The own chain resumes, but no second isolate is authored.
    _ = try target.attachHealthy(0, zigring.monotonicNs());
    file.onWheelTick(&target.frame);
    try testing.expect(target.logic.logs[1].status.tail > 1);
    switch (try latestOwnLogOp(&target)) {
        .capture => {},
        else => return error.ExpectedCapture,
    }
    try testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[1].state));

    try completeOwnRestartChainPlan(&target);
    try testing.expectEqual(@as(u32, 0), target.sets[1].order.len());
    try testing.expectEqual(@as(usize, 2), target.sets[1].replay_queue.count());
    file.chainTickAt(&target.frame, 200);
    try completeOwnRestartChainPlan(&target);

    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), target.logic.restartPhase());
    try testing.expect(target.logic.restart_probe.finalized);
    try testing.expect(target.logic.chainOf(1, 0).?.finished);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[1].status.tail);
    try testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[1].state));
    try testing.expectEqual(@as(u128, 2), target.sets[1].terminal);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const records = try parseStartupLogRecords(text);
    defer freeStartupLogRecords(records);
    var branches: usize = 0;
    var completions: usize = 0;
    for (records) |*record| {
        const event = record.eventName() orelse continue;
        if (!std.mem.eql(u8, event, "self_isolate")) continue;
        if (record.field("branch") != null) branches += 1;
        if (record.field("outcome") != null) completions += 1;
    }
    try testing.expectEqual(@as(usize, 1), branches);
    try testing.expectEqual(@as(usize, 1), completions);
}

test "phase 6 crash during waiting resumes and finalizes without second epoch or isolate" {
    const testing = std.testing;

    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);
    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();

    const terminal = try seedWaitOldEpochState(&source.ctrl, &source.sets[0]);
    try source.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 1);
    source.logic.carrier = .{};
    try testing.expectEqual(@as(u32, 1), state.epochOf(source.sets[0].state));
    try testing.expect(!source.logic.chainOf(0, 0).?.finished);

    var tgt_tmp = std.testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try writeRecoveredStartupPairs(&target, &source);
    const outcome = try recoverStartupPairs(&target);
    try testing.expect(outcome.durable_prior_state);

    target.ctrl.setClientAccepting(0, false);
    target.ctrl.setPeerAccepting(0, true);
    file.beginIndexStartup(&target.frame, outcome);
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), target.logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.await_capture_finish, target.logic.restart_probe.branch);
    try testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[0].state));
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);
    try testing.expect(!target.ctrl.acceptsClient(0));

    // The own isolate probe stays silent after crash during waiting.
    file.onWheelTick(&target.frame);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[0].state));

    // Peer capture, compensate and finish end the wait and open readiness; no
    // second epoch or isolate is authored and the old epoch sessions do not
    // reappear for delivery.
    try target.apply(1, .{ .capture = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);
    target.logic.carrier = .{};
    try target.apply(1, .{ .capture_compensate = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 3,
        .n = 1,
    } }, 5);
    target.logic.carrier = .{};
    try target.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 5,
    } }, 7);
    target.logic.carrier = .{};
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), target.logic.restartPhase());
    try testing.expect(target.logic.restart_probe.finalized);
    try testing.expect(target.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(u32, 1), state.epochOf(target.sets[0].state));
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);
    file.syncClientReadiness(&target.frame);
    try testing.expect(target.ctrl.acceptsClient(0));
    try testing.expectEqual(@as(usize, 0), target.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), target.sets[0].sessions.count());
    try testing.expectEqual(@as(usize, 0), target.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 2), target.sets[1].replay_queue.count());
}

test "phase 6 lower-numbered peer dials restarted host while client handshakes are refused" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    // The restarted host is host 1; its lower-numbered peer host 0 is the only
    // dialer, so the inbound peer gate is the sole path to quorum.
    var f: SurvivorFixture = undefined;
    try f.init(dir, 1, 0, 1);
    defer f.deinit();
    f.sets[1].state = 2;
    f.ctrl.setClientAccepting(0, false);
    f.ctrl.setPeerAccepting(0, true);
    file.beginIndexStartup(&f.frame, .{ .durable_prior_state = true });
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), f.logic.restartPhase());
    try testing.expect(!f.ctrl.acceptsClient(0));
    try testing.expect(f.ctrl.acceptsPeer(0));

    const pair = try socketPair();
    defer _ = std.os.linux.close(pair[1]);
    file.onPeerLink(&f.frame, .{
        .fd = pair[0],
        .host_idx = 0,
        .index_idx = 0,
        .version = cluster_transport.VERSION,
        .ring_ops_exponent = f.ctrl.cfg.ring_ops_exponent,
        .source_ok = true,
    });
    const entry = f.ctrl.link_tables[0].get(0) orelse return error.MissingLinkEntry;
    var buf: [cluster_transport.REPLY_LEN]u8 = undefined;
    const got = try std.posix.read(pair[1], &buf);
    try testing.expectEqual(@as(usize, cluster_transport.REPLY_LEN), got);
    try testing.expectEqual(cluster_transport.Verdict.ok, (try cluster_transport.decodeReply(&buf)).verdict);
    const cqe = file.cqeBefore(&f.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.GreetingCqeTimeout;
    file.stepCQE(&f.frame, cqe);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    try testing.expect(!f.ctrl.acceptsClient(0));

    // The accepted lower-peer link forms quorum and lets the restarted host
    // plan its own self-isolate without any client acceptance.
    const tail_before = f.logic.logs[1].status.tail;
    file.onWheelTick(&f.frame);
    try testing.expectEqual(tail_before + 1, f.logic.logs[1].status.tail);
    switch (try latestOwnLogOp(&f)) {
        .isolate => |record| {
            try testing.expectEqual(@as(u8, 1), record.host_id);
            try testing.expectEqual(@as(u128, 2), record.lost_host_state_id);
        },
        else => return error.ExpectedIsolate,
    }
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .isolating), f.logic.restartPhase());
    try testing.expect(!f.ctrl.acceptsClient(0));
    try testing.expect(f.ctrl.acceptsPeer(0));
    file.cancelKeepalive(&f.frame, entry);
    f.ctrl.closeSocket(&entry.fd);
}

test "phase 6 structured restart lifecycle event contract" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();
    try seedSurvivorDirect(&f, 0, 1);
    f.ctrl.setClientAccepting(0, false);
    f.ctrl.setPeerAccepting(0, true);

    var capture = try StartupLogCapture.begin();
    defer capture.cancel();
    file.beginIndexStartup(&f.frame, .{ .durable_prior_state = true });
    _ = try f.attachHealthy(2, zigring.monotonicNs());
    file.onWheelTick(&f.frame);
    try completeOwnRestartChainPlan(&f);
    file.chainTickAt(&f.frame, 1_000_000);
    try completeOwnRestartChainPlan(&f);
    file.chainTickAt(&f.frame, 1_000_500);
    try completeOwnRestartChainPlan(&f);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const records = try parseStartupLogRecords(text);
    defer freeStartupLogRecords(records);

    const startup_expected = [_][]const u8{
        "event",               "ring_idx",      "index_idx", "host_id", "state", "epoch",
        "durable_prior_state", "restart_phase",
    };
    const branch_expected = [_][]const u8{
        "event",  "ring_idx",   "index_idx",   "lost_host_id", "epoch",
        "cutoff", "point_host", "point_slice", "branch",
    };
    const complete_expected = [_][]const u8{
        "event",   "ring_idx",      "index_idx", "lost_host_id", "epoch",
        "outcome", "restart_phase",
    };
    var startups: usize = 0;
    var branches: usize = 0;
    var completions: usize = 0;
    var startup_idx: ?usize = null;
    var branch_idx: ?usize = null;
    var completion_idx: ?usize = null;
    for (records, 0..) |*record, idx| {
        const event = record.eventName() orelse continue;
        if (std.mem.eql(u8, event, "startup_recovery")) {
            try expectRecordExactKeys(record, &startup_expected);
            try expectStartupRecoveryRecord(record, 1, 0, 0, "1", 0, true, "isolating");
            startups += 1;
            startup_idx = idx;
        } else if (std.mem.eql(u8, event, "self_isolate")) {
            if (record.field("branch") != null) {
                try expectRecordExactKeys(record, &branch_expected);
                try testing.expectEqualStrings("restart_self_isolate", record.text("message") orelse return error.MissingMessage);
                try testing.expectEqual(@as(u64, 0), record.number("lost_host_id") orelse return error.MissingLostHost);
                try testing.expectEqualStrings("immediate_finalization", record.text("branch") orelse return error.MissingBranch);
                branches += 1;
                branch_idx = idx;
            } else if (record.field("outcome") != null) {
                try expectRecordExactKeys(record, &complete_expected);
                try testing.expectEqualStrings("restart_self_isolate", record.text("message") orelse return error.MissingMessage);
                try testing.expectEqualStrings("applied", record.text("outcome") orelse return error.MissingOutcome);
                try testing.expectEqualStrings("operational", record.text("restart_phase") orelse return error.MissingPhase);
                completions += 1;
                completion_idx = idx;
            }
        }
    }
    try testing.expectEqual(@as(usize, 1), startups);
    try testing.expectEqual(@as(usize, 1), branches);
    try testing.expectEqual(@as(usize, 1), completions);
    const s_i = startup_idx orelse return error.MissingStartup;
    const b_i = branch_idx orelse return error.MissingBranch;
    const c_i = completion_idx orelse return error.MissingCompletion;
    try testing.expect(s_i < b_i);
    try testing.expect(b_i < c_i);
}

fn pushTestRecordFrame(
    f: *file.ReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    seq_id: u16,
    op: consensus_driver.LogOp,
    slice: u128,
    prev: u128,
) !void {
    _ = f;
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    var w = binary.Writer.init(&payload);
    try consensus_driver.encodeLogBody(&w, op, null);
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = seq_id,
        .vector_clock_frame = .{ .host_idx = entry.host_idx, .state = 0 },
        .op_code = waitReplicaFrameCode(op),
        .op_payload = payload[0..w.pos],
        .state_id = slice,
        .prev_state_id = prev,
    });
    try entry.reorder.push(seq_id, wire[0..len]);
}

test "author plan is durable before publish and retries after transient WalFull" {
    const testing = std.testing;

    var author: file.ReplicaFixture = undefined;
    try author.init(0);
    defer author.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try author.attach(1, outward);

    const writer = try openPairWriter(&author.ctrl, 0, 0, 0);
    try fillWalToFull(writer);

    const seq = try author.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "durable-before-publish" },
    });
    const plans = seq.slice();
    const plan = plans[0];

    file.commitPlans(&author.frame, 0, plans);
    try testing.expectEqual(@as(u64, 1), author.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u128, 0), author.sets[0].state);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(snapshot.Serve.serving, author.frame.snap.serve);

    flushSyncToFile(writer);
    file.commitPlans(&author.frame, 0, plans);
    try testing.expectEqual(@as(u64, 2), author.logic.logs[0].status.tail);
    try testing.expectEqual(state.OpStatus.none, author.logic.logs[0].statusAt(1).status);

    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    try testing.expect(file.pumpSends(&author.frame, entry, deadline));
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    _ = try file.readFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_CREATE, frame_buf[21]);

    file.drainWriterQuiet(&author.frame, writer);
    const entries = try readConsensusEntries(testing.allocator, &author.ctrl, 0, 0, 0);
    defer freeConsensusEntries(testing.allocator, entries);

    var records: usize = 0;
    var verdicts: usize = 0;
    for (entries) |e| switch (e.kind) {
        .record => {
            records += 1;
            try testing.expectEqual(plan.slice, e.slice);
            try testing.expectEqual(plan.position, e.position);
            try testing.expectEqual(wal.ConsensusStatus.none, e.status);
        },
        .verdict => verdicts += 1,
    };
    try testing.expectEqual(@as(usize, 1), records);
    try testing.expectEqual(@as(usize, 0), verdicts);
}

test "mirrored record is durable before slot push and vote; Nop and Base are committed" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(1);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(0, outward);
    const log = &replica.logic.logs[0];

    const writer = try openPairWriter(&replica.ctrl, 0, 0, 0);
    try fillWalToFull(writer);

    // A record under a full WAL is refused as transient and stays at the
    // delivery cursor: no slot pushed, no vote queued.
    try pushTestRecordFrame(&replica, entry, 0, .{
        .create = .{ .compensator = "marker", .payload = "mirror" },
    }, 1, 0);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expect(replica.logic.walBackpressured());

    // Flush frees WAL room; the same frame reprocesses and is accepted/voted.
    flushSyncToFile(writer);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(state.OpStatus.none, log.statusAt(1).status);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);

    // Deterministic Nop and Base records are persisted committed and need no
    // vote.
    try pushTestRecordFrame(&replica, entry, 1, .nop, 2, 1);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 3), log.status.tail);
    try testing.expectEqual(state.OpStatus.committed, log.statusAt(2).status);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);

    const frontier = [_]u128{ 0, 0 };
    try pushTestRecordFrame(&replica, entry, 2, .{ .base = .{ .frontier = &frontier } }, 3, 2);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 4), log.status.tail);
    try testing.expectEqual(state.OpStatus.committed, log.statusAt(3).status);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);

    file.drainWriterQuiet(&replica.frame, writer);
    const entries = try readConsensusEntries(testing.allocator, &replica.ctrl, 0, 0, 0);
    defer freeConsensusEntries(testing.allocator, entries);

    var pos1: usize = 0;
    var pos2: usize = 0;
    var pos3: usize = 0;
    var verdicts: usize = 0;
    for (entries) |e| switch (e.kind) {
        .record => switch (e.position) {
            1 => {
                pos1 += 1;
                try testing.expectEqual(wal.ConsensusStatus.none, e.status);
                try testing.expect(e.body.len != 0);
            },
            2 => {
                pos2 += 1;
                try testing.expectEqual(wal.ConsensusStatus.committed, e.status);
            },
            3 => {
                pos3 += 1;
                try testing.expectEqual(wal.ConsensusStatus.committed, e.status);
            },
            else => {},
        },
        .verdict => verdicts += 1,
    };
    try testing.expectEqual(@as(usize, 1), pos1);
    try testing.expectEqual(@as(usize, 1), pos2);
    try testing.expectEqual(@as(usize, 1), pos3);
    try testing.expectEqual(@as(usize, 0), verdicts);
}

test "fatal WAL refusal on a mirrored record stops serving" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(1);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(0, outward);
    const log = &replica.logic.logs[0];

    const writer = try openPairWriter(&replica.ctrl, 0, 0, 0);
    writer.fault(.IO);

    try pushTestRecordFrame(&replica, entry, 0, .{
        .create = .{ .compensator = "marker", .payload = "fatal" },
    }, 1, 0);
    file.drainFrames(&replica.frame, entry);

    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(snapshot.Serve.stopped, replica.frame.snap.serve);
    try testing.expectEqual(@as(?wal.WalError, error.WalFaulted), replica.logic.walFatal());
}

test "startup consensus WAL recovers committed rejected and verdict-coalesced records across hosts" {
    const testing = std.testing;

    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);
    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();
    var source_frontier = [_]u128{ 100, 100, 100 };
    for (source.logic.logs) |*log| try source.ctrl.installBase(log, 100, &source_frontier);

    var tgt_tmp = testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try writeRecoveredStartupPairs(&target, &source);

    const hosts = target.cfg.wal.hosts();
    const index_idx = target.frame.index_idx;
    var bodies: [6][cluster_transport.FRAME_CAP]u8 = undefined;
    {
        const writer = try target.ctrl.walOpenWrite(0, index_idx, 0);
        try writeTaggedTestRecord(writer, .{ .create = .{ .compensator = "marker", .payload = "five" } }, 5, 5, .committed, &bodies[0]);
        try writeTaggedTestRecord(writer, .{ .create = .{ .compensator = "marker", .payload = "six" } }, 6, 6, .none, &bodies[1]);
        try writeTaggedTestVerdict(writer, 6, 6, .rejected);
        try writeTaggedTestRecord(writer, .nop, 7, 7, .none, &bodies[2]);
        try writeTaggedTestVerdict(writer, 7, 7, .committed);
        flushSyncToFile(writer);
        target.ctrl.closeWalWrite(wal.areaIndex(0, index_idx, hosts), writer);
    }
    {
        const writer = try target.ctrl.walOpenWrite(1, index_idx, 0);
        try writeTaggedTestRecord(writer, .{ .create = .{ .compensator = "marker", .payload = "ten" } }, 10, 10, .committed, &bodies[3]);
        try writeTaggedTestRecord(writer, .nop, 11, 11, .committed, &bodies[4]);
        flushSyncToFile(writer);
        target.ctrl.closeWalWrite(wal.areaIndex(1, index_idx, hosts), writer);
    }

    const outcome = try recoverStartupPairs(&target);
    try testing.expect(outcome.durable_prior_state);

    const log0 = &target.logic.logs[0];
    try testing.expectEqual(@as(u64, 8), log0.status.tail);
    try testing.expectEqual(@as(u64, 7), log0.decided_head);
    try testing.expectEqual(@as(u64, 7), log0.applied_head);
    try testing.expectEqual(@as(u128, 5), log0.ring.retainedAt(5).?.slice);
    try testing.expectEqual(@as(u128, 6), log0.ring.retainedAt(6).?.slice);
    try testing.expectEqual(@as(u128, 7), log0.ring.retainedAt(7).?.slice);
    try testing.expectEqual(state.OpStatus.committed, log0.status.retainedAt(5).?.status);
    try testing.expectEqual(state.OpStatus.rejected, log0.status.retainedAt(6).?.status);
    try testing.expectEqual(state.OpStatus.committed, log0.status.retainedAt(7).?.status);
    try testing.expect(target.sets[0].sessions.get(5) != null);
    try testing.expect(target.sets[0].sessions.get(6) == null);

    const log1 = &target.logic.logs[1];
    try testing.expectEqual(@as(u64, 12), log1.status.tail);
    try testing.expectEqual(@as(u64, 11), log1.applied_head);
    try testing.expectEqual(@as(u128, 10), log1.ring.retainedAt(10).?.slice);
    try testing.expectEqual(@as(u128, 11), log1.ring.retainedAt(11).?.slice);
    try testing.expect(target.sets[1].sessions.get(10) != null);
}

test "snapshot rotation plus consensus WAL restores base and replays only post-snapshot records" {
    const testing = std.testing;

    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);
    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();
    var source_frontier = [_]u128{ 1000, 1000, 1000 };
    for (source.logic.logs) |*log| try source.ctrl.installBase(log, 1000, &source_frontier);
    source.sets[0].state = 100;
    source.sets[0].applied[0] = 100;

    var tgt_tmp = testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try writeRecoveredStartupPairs(&target, &source);

    const hosts = target.cfg.wal.hosts();
    const index_idx = target.frame.index_idx;
    var bodies: [3][cluster_transport.FRAME_CAP]u8 = undefined;
    {
        const writer = try target.ctrl.walOpenWrite(0, index_idx, 100);
        // Pre-snapshot record (slice at the restored horizon) is dropped.
        try writeTaggedTestRecord(writer, .{ .create = .{ .compensator = "marker", .payload = "old" } }, 99, 99, .committed, &bodies[0]);
        // Post-snapshot records: position 101 is undecided in the WAL and
        // becomes committed through its coalesced verdict.
        try writeTaggedTestRecord(writer, .{ .create = .{ .compensator = "marker", .payload = "new" } }, 101, 101, .none, &bodies[1]);
        try writeTaggedTestVerdict(writer, 101, 101, .committed);
        try writeTaggedTestRecord(writer, .nop, 102, 102, .committed, &bodies[2]);
        flushSyncToFile(writer);
        target.ctrl.closeWalWrite(wal.areaIndex(0, index_idx, hosts), writer);
    }

    target.logic.beginRecovery();
    var outcome: snapshot.RecoveryOutcome = .{};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tails: std.ArrayList(consensus_driver.RecoveryTail) = .empty;
    defer tails.deinit(testing.allocator);
    for (0..hosts) |host| {
        const tail = try snapshot.recoverPairIntoWithOutcomeAndTails(
            &target.ctrl,
            &target.ctrl.rings[1],
            &target.logger.logger,
            index_idx,
            @intCast(host),
            &target.sets[host],
            target.consensus.logs,
            &outcome,
            arena.allocator(),
        );
        if (tail) |value| try tails.append(testing.allocator, value);
    }
    try testing.expectEqual(@as(usize, 1), tails.items.len);
    try testing.expect(tails.items[0].has_positions);

    // The companion keeps the snapshot base in the data-set state instead of
    // assigning the WAL writer's walked head (102).
    try testing.expectEqual(@as(u128, 100), target.sets[0].state);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);

    try target.logic.recover(tails.items);

    try testing.expectEqual(@as(u128, 101), target.sets[0].state);
    try testing.expectEqual(@as(u128, 102), target.sets[0].applied[0]);
    try testing.expect(target.sets[0].sessions.get(101) != null);
    try testing.expect(target.sets[0].sessions.get(99) == null);

    const log = &target.logic.logs[0];
    try testing.expectEqual(@as(u64, 103), log.status.tail);
    try testing.expectEqual(@as(u64, 102), log.decided_head);
    try testing.expectEqual(@as(u64, 102), log.applied_head);
    // Ring positions match the author's canonical positions.
    try testing.expectEqual(@as(u128, 101), log.ring.retainedAt(101).?.slice);
    try testing.expectEqual(state.LogOpTag.create, log.ring.retainedAt(101).?.kind);
    try testing.expectEqual(@as(u128, 102), log.ring.retainedAt(102).?.slice);
    try testing.expectEqual(state.OpStatus.committed, log.status.retainedAt(101).?.status);
    try testing.expectEqual(state.OpStatus.committed, log.status.retainedAt(102).?.status);

    // Startup proceeds after recovery with the recovered state.
    file.beginIndexStartup(&target.frame, outcome);
    try testing.expectEqual(@as(u128, 101), target.logic.restartIsolate(0).lost_host_state_id);
    try testing.expectEqual(@as(u64, 103), target.logic.logs[0].status.tail);
}

test "fresh clustered startup opens tag-0 pair WALs and recovers consensus entries without a registry" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var target: SurvivorFixture = undefined;
    try target.init(dir, 0, 0, 1);
    var started = true;
    defer if (started) target.deinit();

    // Cold clustered startup with no snapshot/registry yet: every host pair
    // still opens its own tag-0 pair WAL so accepted records are durable.
    const cold_outcome = try recoverStartupPairs(&target);
    try testing.expect(!cold_outcome.durable_prior_state);
    const index_idx = target.frame.index_idx;
    for (0..target.cfg.wal.hosts()) |host| {
        const writer = try target.ctrl.walWriterFor(@intCast(host), index_idx);
        try testing.expectEqual(@as(u128, 0), writer.head);
        try testing.expectEqual(@as(u128, 0), writer.tag);
    }

    var bodies: [4][cluster_transport.FRAME_CAP]u8 = undefined;
    {
        const writer = try target.ctrl.walWriterFor(0, index_idx);
        try writeTaggedTestRecord(writer, .{ .create = .{ .compensator = "marker", .payload = "fresh" } }, 1, 1, .none, &bodies[0]);
        try writeTaggedTestVerdict(writer, 1, 1, .committed);
        try writeTaggedTestRecord(writer, .nop, 2, 2, .committed, &bodies[1]);
        // Fill a whole WAL buffer so the fixture's released battery does not
        // stand in for the persistent file across the simulated restart.
        var slice: u128 = 3;
        var pos: u64 = 3;
        while (pos <= 80) : ({
            slice += 1;
            pos += 1;
        }) {
            try writeTaggedTestRecord(writer, .nop, slice, pos, .committed, &bodies[1]);
        }
        flushSyncToFile(writer);
    }
    {
        const writer = try target.ctrl.walWriterFor(1, index_idx);
        try writeTaggedTestRecord(writer, .{ .create = .{ .compensator = "marker", .payload = "mirror" } }, 1, 1, .committed, &bodies[2]);
        try writeTaggedTestRecord(writer, .nop, 2, 2, .committed, &bodies[3]);
        var slice: u128 = 3;
        var pos: u64 = 3;
        while (pos <= 80) : ({
            slice += 1;
            pos += 1;
        }) {
            try writeTaggedTestRecord(writer, .nop, slice, pos, .committed, &bodies[3]);
        }
        flushSyncToFile(writer);
    }

    // Process restart over the same directories: the tag-0 WALs are recovered
    // even though no snapshot/registry line exists.
    target.deinit();
    started = false;
    target = undefined;
    try target.init(dir, 0, 0, 1);
    started = true;

    const outcome = try recoverStartupPairs(&target);
    try testing.expect(outcome.durable_prior_state);
    try testing.expect(target.logic.logs[0].status.tail > 3);
    try testing.expect(target.logic.logs[0].applied_head >= 2);
    try testing.expect(target.sets[0].state >= 1);
    try testing.expect(target.sets[0].sessions.get(1) != null);

    try testing.expect(target.logic.logs[1].status.tail > 3);
    try testing.expect(target.logic.logs[1].applied_head >= 2);
    try testing.expect(target.sets[1].sessions.get(1) != null);

    file.beginIndexStartup(&target.frame, outcome);
    try testing.expect(target.frame.restart_armed);
}

test "startup recovery reaches a cross-log fixed point before beginIndexStartup" {
    const testing = std.testing;

    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);
    var source: SurvivorFixture = undefined;
    try source.init(src_dir, 0, 0, 1);
    defer source.deinit();
    var source_frontier = [_]u128{ 100, 100, 100 };
    for (source.logic.logs) |*log| try source.ctrl.installBase(log, 100, &source_frontier);

    var tgt_tmp = testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    var target: SurvivorFixture = undefined;
    try target.init(tgt_dir, 0, 0, 1);
    defer target.deinit();
    try writeRecoveredStartupPairs(&target, &source);

    const hosts = target.cfg.wal.hosts();
    const index_idx = target.frame.index_idx;
    var bodies: [4][cluster_transport.FRAME_CAP]u8 = undefined;
    {
        const writer = try target.ctrl.walOpenWrite(0, index_idx, 0);
        try writeTaggedTestRecord(writer, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1, 1, .committed, &bodies[0]);
        try writeTaggedTestRecord(writer, .nop, 2, 2, .committed, &bodies[1]);
        flushSyncToFile(writer);
        target.ctrl.closeWalWrite(wal.areaIndex(0, index_idx, hosts), writer);
    }
    {
        const writer = try target.ctrl.walOpenWrite(1, index_idx, 0);
        try writeTaggedTestRecord(writer, .{ .create = .{ .compensator = "marker", .payload = "x" } }, 1, 1, .committed, &bodies[2]);
        try writeTaggedTestRecord(writer, .nop, 2, 2, .committed, &bodies[3]);
        flushSyncToFile(writer);
        target.ctrl.closeWalWrite(wal.areaIndex(1, index_idx, hosts), writer);
    }

    const outcome = try recoverStartupPairs(&target);
    try testing.expect(target.logic.chainOf(1, 0) != null);
    try testing.expect(target.sets[1].sessions.get(1) != null);
    try testing.expectEqual(@as(u64, 2), target.logic.logs[0].applied_head);
    try testing.expectEqual(@as(u64, 2), target.logic.logs[1].applied_head);
    try testing.expectEqual(@as(u64, 3), target.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u64, 3), target.logic.logs[1].status.tail);

    file.beginIndexStartup(&target.frame, outcome);
    try testing.expect(target.logic.chainOf(1, 0) != null);
    try testing.expect(target.sets[1].sessions.get(1) != null);
    try testing.expectEqual(@as(u64, 3), target.logic.logs[0].status.tail);
}

/// Fills the remaining slack with one-byte legacy records until even the
/// smallest framed record is refused with `WalFull`.
fn fillSlackFull(writer: *wal.WalWriteFile) !void {
    const tiny = [_]u8{0};
    while (true) {
        const next = writer.head + 1;
        writer.write(next, writer.head, @constCast(&tiny)) catch |err| switch (err) {
            error.WalFull => return,
            else => return err,
        };
    }
}

fn encodePhase5CatchUpBody(op: consensus_driver.LogOp, dst: []u8) ![]const u8 {
    var w = binary.Writer.init(dst);
    try consensus_driver.encodeLogBody(&w, op, null);
    return dst[0..w.pos];
}

test "phase 5 catch-up rejected install creates no phantom session tail vote or decision" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);

    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body = try encodePhase5CatchUpBody(.{
        .create = .{ .compensator = "marker", .payload = "phantom" },
    }, &body_buf);

    const result = try replica.logic.installCatchUpRecord(1, 1, 2, body);
    try testing.expectEqual(consensus_driver.CatchUpInstallOutcome.installed, result.outcome);
    file.finishBatch(&replica.frame, 1);

    const log = &replica.logic.logs[1];
    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(@as(u64, 1), log.applied_head);
    try testing.expectEqual(state.OpStatus.rejected, log.status.retainedAt(1).?.status);
    try testing.expectEqual(@as(u16, 0), log.status.retainedAt(1).?.hopes);
    try testing.expectEqual(@as(u16, 0), log.status.retainedAt(1).?.votes());
    try testing.expectEqual(@as(usize, 0), replica.sets[1].sessions.count());
    try testing.expectEqual(@as(usize, 0), replica.sets[1].order.len());
    try testing.expectEqual(@as(usize, 0), replica.sets[1].replay_queue.count());
    try testing.expectEqual(@as(u128, 0), replica.sets[1].state);
    try testing.expectEqual(@as(u128, 1), replica.sets[1].applied[1]);
    // No vote or decision frame was sent back to the author.
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
}

test "phase 5 catch-up restart wait commands use foreign-log apply and finish" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const terminal = try seedWaitOldEpochState(&replica.ctrl, &replica.sets[0]);
    replica.ctrl.setClientAccepting(replica.frame.index_idx, false);
    replica.ctrl.setPeerAccepting(replica.frame.index_idx, true);
    replica.logic.beginRestart(0);

    var view = consensus_driver.SurvivorView{};
    view.reachable.set(0);
    view.reachable.set(1);
    const own_seq = (try replica.logic.onRestartTick(view, 1_000)).?;
    const own_plan = own_seq.items[own_seq.len - 1];
    replica.logic.commitMutation(own_seq.slice(), 1, 0);
    const rejected_bits = [_]u8{0};
    replica.logic.onEnvelope(0, .{
        .start_state_idx = own_plan.slice,
        .no_of_decisions = 1,
        .decisions = &rejected_bits,
    });
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), replica.logic.restartPhase());

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);

    var bodies: [8][cluster_transport.FRAME_CAP]u8 = undefined;
    const ops = [_]consensus_driver.LogOp{
        .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } },
        .nop,
        .{ .capture = .{ .lost_host_id = 0, .host_id = 1, .host_state_id = 1, .n = 1, .retry_time = 0x44 } },
        .nop,
        .{ .capture_compensate = .{ .lost_host_id = 0, .host_id = 1, .host_state_id = 3, .n = 1 } },
        .nop,
        .{ .capture_finish = .{ .lost_host_id = 0, .host_id = 1, .host_state_id = 5 } },
        .nop,
    };
    var i: usize = 0;
    while (i < ops.len) : (i += 1) {
        const body = try encodePhase5CatchUpBody(ops[i], &bodies[i]);
        const slice: u128 = i + 1;
        const result = try replica.logic.installCatchUpRecord(1, slice, 1, body);
        try testing.expectEqual(consensus_driver.CatchUpInstallOutcome.installed, result.outcome);
        file.finishBatch(&replica.frame, 1);
    }

    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), replica.logic.restartPhase());
    try testing.expect(replica.logic.restart_probe.finalized);
    try testing.expect(replica.logic.chainOf(0, 0).?.finished);
    try testing.expect(replica.ctrl.acceptsClient(replica.frame.index_idx));
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[0].status.tail);
    try testing.expectEqual(state.atEpochStart(terminal, 1), replica.sets[0].state);
    try testing.expectEqual(terminal, replica.sets[0].terminal);
    try testing.expectEqual(@as(usize, 0), replica.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), replica.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 2), replica.sets[1].replay_queue.count());
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
}

test "phase 5 catch-up WAL refusal blocks install and apply and retries cleanly" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);

    const writer = try openPairWriter(&replica.ctrl, 1, 0, 0);
    try fillWalToFull(writer);
    fillSlackFull(writer) catch return error.TestUnexpectedResult;

    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body = try encodePhase5CatchUpBody(.{
        .create = .{ .compensator = "marker", .payload = "retry" },
    }, &body_buf);

    const log = &replica.logic.logs[1];
    const free_before = replica.consensus.free_len;
    try testing.expectError(error.WalFull, replica.logic.installCatchUpRecord(1, 1, 2, body));
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
    try testing.expectEqual(@as(u64, 0), log.ring.len());
    try testing.expectEqual(free_before, replica.consensus.free_len);
    try testing.expectEqual(@as(usize, 0), replica.sets[1].sessions.count());
    try testing.expectEqual(@as(u128, 0), replica.sets[1].applied[1]);
    try testing.expect(replica.logic.walBackpressured());
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);

    flushSyncToFile(writer);
    const retried = try replica.logic.installCatchUpRecord(1, 1, 2, body);
    try testing.expectEqual(consensus_driver.CatchUpInstallOutcome.installed, retried.outcome);
    file.finishBatch(&replica.frame, 1);
    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(@as(u64, 1), log.applied_head);
    try testing.expectEqual(@as(u128, 1), replica.sets[1].applied[1]);
    try testing.expectEqual(@as(usize, 0), replica.sets[1].sessions.count());
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);

    // Covered, still-retained positions keep duplicate/conflict checks.
    const duplicate = try replica.logic.installCatchUpRecord(1, 1, 2, body);
    try testing.expectEqual(consensus_driver.CatchUpInstallOutcome.duplicate, duplicate.outcome);
    try testing.expectEqual(@as(u64, 1), duplicate.position);
    try testing.expectError(error.ConflictingStatus, replica.logic.installCatchUpRecord(1, 1, 1, body));
    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(@as(u64, 1), log.applied_head);
    try testing.expectEqual(@as(u128, 1), replica.sets[1].applied[1]);

    flushSyncToFile(writer);
    const entries = try readConsensusEntries(testing.allocator, &replica.ctrl, 1, 0, 0);
    defer freeConsensusEntries(testing.allocator, entries);
    var records: usize = 0;
    var verdicts: usize = 0;
    for (entries) |e| switch (e.kind) {
        .record => {
            records += 1;
            try testing.expectEqual(wal.ConsensusStatus.rejected, e.status);
        },
        .verdict => verdicts += 1,
    };
    try testing.expectEqual(@as(usize, 1), records);
    try testing.expectEqual(@as(usize, 0), verdicts);
}

// ============================================================================
// Phase 6: catch-up responder tests
// ============================================================================

fn placeResponderRaw(
    f: *file.ReplicaFixture,
    host: u8,
    slice: u128,
    status: state.OpStatus,
    body: []const u8,
) !void {
    const log = &f.logic.logs[host];
    const pushed = log.pushSlot(0);
    pushed.slot.status = status;
    if (status != .none) log.noteDecided(pushed.pos);
    const buffer = try f.ctrl.allocOpBuffer(&f.consensus);
    @memcpy(buffer[0..body.len], body);
    log.entry(pushed.pos).* = .{
        .slice = slice,
        .body = buffer[0..body.len],
        .kind = .nop,
    };
}

fn placeResponderOp(
    f: *file.ReplicaFixture,
    host: u8,
    op: consensus_driver.LogOp,
    slice: u128,
    status: state.OpStatus,
) !void {
    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var w = binary.Writer.init(&body_buf);
    try consensus_driver.encodeLogBody(&w, op, null);
    try placeResponderRaw(f, host, slice, status, body_buf[0..w.pos]);
}

fn pushDeliverLogFrame(
    entry: *cluster_transport.LinkEntry,
    abs: u64,
    host_id: u8,
    after_state_id: u128,
) !void {
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    const plen = try cluster_transport.encodeDeliverLog(&payload, .{
        .host_id = host_id,
        .after_state_id = after_state_id,
    });
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = @truncate(abs),
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_LOG,
        .op_payload = payload[0..plen],
    });
    try entry.reorder.push(abs, wire[0..len]);
}

fn pushDeliverCommitFrame(
    entry: *cluster_transport.LinkEntry,
    abs: u64,
    host_id: u8,
    seq_id: u32,
) !void {
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    const plen = try cluster_transport.encodeDeliverLogCommit(&payload, .{
        .host_id = host_id,
        .seq_id = seq_id,
    });
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = @truncate(abs),
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_LOG_COMMIT,
        .op_payload = payload[0..plen],
    });
    try entry.reorder.push(abs, wire[0..len]);
}

const ReplyKind = enum { log_data, out_of_date, delivery_failure };

const ResponderReply = struct {
    host_id: u8,
    seq_id: u32,
    kind: ReplyKind,
    data: []const u8 = &.{},
    final: bool = false,
    state_id: u128 = 0,
    diag: []const u8 = "",
    frame_len: usize = 0,
};

fn readResponderReply(fd: posix.fd_t, buf: []u8) !ResponderReply {
    const len = try file.readFrame(fd, buf);
    const view = try cluster_transport.decodeFrame(buf[0..len]);
    try std.testing.expectEqual(cluster_transport.OP_DELIVER_LOG_RESPONSE, view.op_code);
    const decoded = try cluster_transport.decodeDeliverLogResponse(view.payload);
    var reply = ResponderReply{
        .host_id = decoded.host_id,
        .seq_id = decoded.seq_id,
        .kind = .log_data,
        .frame_len = len,
    };
    switch (decoded.data) {
        .log_data => |arm| {
            reply.kind = .log_data;
            reply.data = arm.data;
            reply.final = arm.final;
        },
        .out_of_date => |arm| {
            reply.kind = .out_of_date;
            reply.state_id = arm.state_id;
        },
        .delivery_failure => |arm| {
            reply.kind = .delivery_failure;
            reply.diag = arm.diag;
        },
    }
    return reply;
}

fn sendAndDrainRequest(
    f: *file.ReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    abs: u64,
    host_id: u8,
    after_state_id: u128,
) !void {
    try pushDeliverLogFrame(entry, abs, host_id, after_state_id);
    file.drainFrames(&f.frame, entry);
}

fn sendAndDrainCommit(
    f: *file.ReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    abs: u64,
    host_id: u8,
    seq_id: u32,
) !void {
    try pushDeliverCommitFrame(entry, abs, host_id, seq_id);
    file.drainFrames(&f.frame, entry);
}

test "phase 6 responder serves resident ring records then WAL records and empty history is out_of_date 0" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    // A fresh responder with no ring and no WAL has no history at all.
    var response_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    try sendAndDrainRequest(&replica, entry, 0, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    var reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(@as(u8, log_host), reply.host_id);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expectEqual(ReplyKind.out_of_date, reply.kind);
    try testing.expectEqual(@as(u128, 0), reply.state_id);

    // Resident ring records, terminal and with always-due payloads.
    try placeResponderOp(&replica, log_host, .{
        .create = .{ .compensator = "marker", .payload = "ring-one" },
    }, 1, .committed);
    try placeResponderOp(&replica, log_host, .{
        .create = .{ .compensator = "marker", .payload = "ring-two" },
    }, 2, .rejected);

    try sendAndDrainRequest(&replica, entry, entry.delivered, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expect(reply.final);
    try testing.expect(reply.frame_len <= cluster_transport.FRAME_CAP);
    var records: [4]cluster_transport.LogStreamRecord = undefined;
    var parser = cluster_transport.LogStreamParser{};
    const parsed = try parser.parse(reply.data, &records);
    try testing.expectEqual(@as(usize, 2), parsed.records);
    try testing.expectEqual(@as(u128, 1), records[0].slice);
    try testing.expectEqual(cluster_transport.LogStreamStatus.committed, records[0].status);
    try testing.expectEqual(@as(u128, 2), records[1].slice);
    try testing.expectEqual(cluster_transport.LogStreamStatus.rejected, records[1].status);
    try testing.expectEqualStrings("ring-one", blk: {
        var r = binary.Reader.init(records[0].body);
        const decoded = try consensus_driver.decodeLogBody(&r, &.{});
        break :blk switch (decoded.op) {
            .create => |v| v.payload,
            else => unreachable,
        };
    });

    // Commit the final chunk to close the session, then an already caught-up
    // request gets an empty log_data final at seq 0.
    try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    try sendAndDrainRequest(&replica, entry, entry.delivered, log_host, 2);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expect(reply.final);
    try testing.expectEqual(@as(usize, 0), reply.data.len);
    try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));

    // WAL source: write the same records durably, then clear the in-memory
    // ring so the responder must read the pair WAL.
    const writer = try openPairWriter(&replica.ctrl, log_host, 0, 0);
    var body_bufs: [2][cluster_transport.FRAME_CAP]u8 = undefined;
    try writeTaggedTestRecord(writer, .{
        .create = .{ .compensator = "marker", .payload = "wal-one" },
    }, 1, 1, .committed, &body_bufs[0]);
    try writeTaggedTestRecord(writer, .{
        .create = .{ .compensator = "marker", .payload = "wal-two" },
    }, 2, 2, .rejected, &body_bufs[1]);
    flushSyncToFile(writer);
    const log = &replica.logic.logs[log_host];
    log.ring.head = 1;
    log.ring.tail = 1;
    log.status.head = 1;
    log.status.tail = 1;
    @memset(log.ring.slots, .{});
    @memset(log.status.slots, .{});

    try sendAndDrainRequest(&replica, entry, entry.delivered, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expect(reply.final);
    parser = .{};
    const parsed_wal = try parser.parse(reply.data, &records);
    try testing.expectEqual(@as(usize, 2), parsed_wal.records);
    try testing.expectEqual(@as(u128, 1), records[0].slice);
    try testing.expectEqual(cluster_transport.LogStreamStatus.committed, records[0].status);
    try testing.expectEqual(@as(u128, 2), records[1].slice);
    try testing.expectEqual(cluster_transport.LogStreamStatus.rejected, records[1].status);
}

test "phase 6 responder reports the snapshot floor via out_of_date" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    const writer = try openPairWriter(&replica.ctrl, log_host, 0, 100);
    _ = writer;
    const snap_path = try wal.snapshotPath(testing.allocator, "snapdir", log_host, 0, 100);
    defer testing.allocator.free(snap_path);
    const wal_path = try wal.walPath(testing.allocator, "waldir", log_host, 0, 100);
    defer testing.allocator.free(wal_path);
    try replica.ctrl.rewriteRegistry(0, .{
        .host_idx = log_host,
        .snapshot_path = @constCast(snap_path),
        .wal_path = @constCast(wal_path),
        .state = 100,
    });

    var response_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    try sendAndDrainRequest(&replica, entry, 0, log_host, 99);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    var reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.out_of_date, reply.kind);
    try testing.expectEqual(@as(u128, 100), reply.state_id);

    // At the floor with no post-snapshot records the responder reports
    // caught-up with an empty final stream.
    try sendAndDrainRequest(&replica, entry, entry.delivered, log_host, 100);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expect(reply.final);
    try testing.expectEqual(@as(usize, 0), reply.data.len);
}

test "phase 6 responder chunks at CHUNK_DATA_MAX and within FRAME_CAP with final true" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    var body: [4050]u8 = undefined;
    @memset(&body, 0xAB);
    try placeResponderRaw(&replica, log_host, 1, .committed, &body);

    var response_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    try sendAndDrainRequest(&replica, entry, 0, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    var reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expect(!reply.final);
    try testing.expectEqual(cluster_transport.CHUNK_DATA_MAX, reply.data.len);
    try testing.expect(reply.frame_len <= cluster_transport.FRAME_CAP);

    var assembled: [4600]u8 = undefined;
    var assembled_len: usize = 0;
    @memcpy(assembled[assembled_len..][0..reply.data.len], reply.data);
    assembled_len += reply.data.len;

    try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expectEqual(@as(u32, 1), reply.seq_id);
    try testing.expect(reply.final);
    try testing.expect(reply.data.len > 0 and reply.data.len <= cluster_transport.CHUNK_DATA_MAX);
    try testing.expect(reply.frame_len <= cluster_transport.FRAME_CAP);
    @memcpy(assembled[assembled_len..][0..reply.data.len], reply.data);
    assembled_len += reply.data.len;

    var parser = cluster_transport.LogStreamParser{};
    var records: [2]cluster_transport.LogStreamRecord = undefined;
    const parsed = try parser.parse(assembled[0..assembled_len], &records);
    try testing.expectEqual(@as(usize, 1), parsed.records);
    try testing.expectEqual(@as(u128, 1), records[0].slice);
    try testing.expectEqual(@as(usize, 4050), records[0].body.len);
    try testing.expectEqualSlices(u8, &body, records[0].body);
    try testing.expectEqual(@as(usize, assembled_len), parsed.consumed);

    try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 1);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    try testing.expectEqual(@as(u64, 2), entry.seq_abs);
}

test "phase 6 responder stops at an undecided tail after tail chunks and never blesses it" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    try placeResponderOp(&replica, log_host, .nop, 1, .committed);
    try placeResponderRaw(&replica, log_host, 2, .none, "undecided");

    var response_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    try sendAndDrainRequest(&replica, entry, 0, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    var reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expect(!reply.final);
    var parser = cluster_transport.LogStreamParser{};
    var records: [2]cluster_transport.LogStreamRecord = undefined;
    const parsed = try parser.parse(reply.data, &records);
    try testing.expectEqual(@as(usize, 1), parsed.records);
    try testing.expectEqual(@as(u128, 1), records[0].slice);

    try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.delivery_failure, reply.kind);
    try testing.expectEqual(@as(u32, 1), reply.seq_id);
    try testing.expectEqualStrings("undecided_tail", reply.diag);

    // Terminating failure has no commit; a later commit is stale and ignored.
    const before = entry.seq_abs;
    try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 1);
    try testing.expectEqual(before, entry.seq_abs);
}

test "phase 6 responder repeated request resets seq 0, stale commits ignored, cursor advances only after commit" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    var body_a: [5000]u8 = undefined;
    @memset(&body_a, 0x11);
    // Two records whose combined stream exceeds one chunk.
    try placeResponderRaw(&replica, log_host, 1, .committed, body_a[0..2600]);
    try placeResponderRaw(&replica, log_host, 2, .committed, body_a[0..2600]);

    var response_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    try sendAndDrainRequest(&replica, entry, 0, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    var reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expect(!reply.final);

    // A stale commit must not advance the cursor or send anything.
    const sends_before = entry.seq_abs;
    try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 1);
    try testing.expectEqual(sends_before, entry.seq_abs);

    // A repeated request replaces the session and restarts at seq 0 from the
    // requested cursor.
    try sendAndDrainRequest(&replica, entry, entry.delivered, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
    try testing.expect(!reply.final);

    // The matching commit advances to seq 1.
    try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expectEqual(@as(u32, 1), reply.seq_id);
    try testing.expect(reply.final);

    // Committing the final chunk closes the session; another commit is stale.
    try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 1);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    const final_sends = entry.seq_abs;
    try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 1);
    try testing.expectEqual(final_sends, entry.seq_abs);
}

test "phase 6 responder does not serve ineligible silent or isolated peers" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    try placeResponderOp(&replica, log_host, .nop, 1, .committed);

    // Silent link.
    entry.silent = true;
    try sendAndDrainRequest(&replica, entry, 0, log_host, 0);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    entry.silent = false;

    // Non-up link.
    entry.state = .none;
    try sendAndDrainRequest(&replica, entry, entry.delivered, log_host, 0);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    entry.state = .up;

    // Host isolated by the cluster isolation registry.
    const registry = &replica.logic.logs[0].registry;
    const got = try registry.getOrPut(.{ .host = 1, .epoch = 0 });
    got.value_ptr.* = .{
        .host = 1,
        .epoch = 0,
        .slice = 0,
        .decided = true,
    };
    try sendAndDrainRequest(&replica, entry, entry.delivered, log_host, 0);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
}

test "phase 6 responder serves a returning host whose isolation raised its epoch" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;

    try placeResponderOp(&replica, log_host, .nop, 1, .committed);

    // The old epoch's isolation record names host 1, while its recovered
    // state has advanced to the new epoch waiting for chain finalization.
    const registry = &replica.logic.logs[0].registry;
    const got = try registry.getOrPut(.{ .host = 1, .epoch = 0 });
    got.value_ptr.* = .{
        .host = 1,
        .epoch = 0,
        .slice = 0,
        .decided = true,
    };
    replica.sets[1].state = state.atEpochStart(replica.sets[1].state, 1);

    try sendAndDrainRequest(&replica, entry, 0, log_host, 0);
    try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
    var response_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const reply = try readResponderReply(outward[1], &response_buf);
    try testing.expectEqual(ReplyKind.log_data, reply.kind);
    try testing.expectEqual(@as(u32, 0), reply.seq_id);
}

test "phase 6 responder WAL read error and send pressure diagnose without stalling the link" {
    const testing = std.testing;

    // WAL read error: the pair writer supplies the WAL tag, but the leaf file
    // is gone when the request reads it.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();

        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const log_host: u8 = 1;

        const writer = try openPairWriter(&replica.ctrl, log_host, 0, 0);
        _ = writer;
        try replica.ctrl.delete(log_host, 0, 0);

        var response_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        try sendAndDrainRequest(&replica, entry, 0, log_host, 0);
        try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
        const reply = try readResponderReply(outward[1], &response_buf);
        try testing.expectEqual(ReplyKind.delivery_failure, reply.kind);
        try testing.expectEqualStrings("wal_read_error", reply.diag);
        try testing.expectEqual(@as(u64, 1), entry.delivered);
        try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    }

    // Send pressure: all send buffers busy first, then after a buffer frees
    // the responder emits a diagnostic failure instead of leaving the frame
    // at the delivery cursor.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();

        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const log_host: u8 = 1;

        try placeResponderOp(&replica, log_host, .nop, 1, .committed);

        var seq: u16 = 0;
        while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, true);
        try sendAndDrainRequest(&replica, entry, 0, log_host, 0);
        try testing.expectEqual(@as(u64, 0), entry.delivered);
        try testing.expectEqual(@as(u64, 0), entry.seq_abs);
        seq = 0;
        while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, false);

        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(@as(u64, 1), entry.delivered);
        try testing.expectEqual(@as(u64, 1), entry.seq_abs);
        try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
        var response_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const reply = try readResponderReply(outward[1], &response_buf);
        try testing.expectEqual(ReplyKind.delivery_failure, reply.kind);
        try testing.expectEqualStrings("send_pressure", reply.diag);
        try testing.expectEqual(cluster_transport.LinkState.up, entry.state);
    }
}

// ============================================================================
// Phase 7: catch-up requester reassembly, triggers, selection, scheduling
// ============================================================================

const SentCatchFrame = struct {
    op: u8,
    host_id: u8 = 0,
    seq_id: u32 = 0,
    after_state_id: u128 = 0,
};

fn readSentCatchFrame(fd: posix.fd_t, buf: []u8) !SentCatchFrame {
    const len = try file.readFrame(fd, buf);
    const view = try cluster_transport.decodeFrame(buf[0..len]);
    switch (view.op_code) {
        cluster_transport.OP_DELIVER_LOG => {
            const decoded = try cluster_transport.decodeDeliverLog(view.payload);
            return .{
                .op = view.op_code,
                .host_id = decoded.host_id,
                .after_state_id = decoded.after_state_id,
            };
        },
        cluster_transport.OP_DELIVER_LOG_COMMIT => {
            const decoded = try cluster_transport.decodeDeliverLogCommit(view.payload);
            return .{
                .op = view.op_code,
                .host_id = decoded.host_id,
                .seq_id = decoded.seq_id,
            };
        },
        cluster_transport.OP_DELIVER_SNAPSHOT => {
            const decoded = try cluster_transport.decodeDeliverSnapshot(view.payload);
            return .{
                .op = view.op_code,
                .host_id = decoded.host_id,
                .seq_id = 0,
            };
        },
        cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT => {
            const decoded = try cluster_transport.decodeDeliverSnapshotCommit(view.payload);
            return .{
                .op = view.op_code,
                .host_id = decoded.host_id,
                .seq_id = decoded.seq_id,
            };
        },
        else => return .{ .op = view.op_code },
    }
}

fn pushDeliverResponseFrame(
    entry: *cluster_transport.LinkEntry,
    abs: u64,
    host_id: u8,
    seq_id: u32,
    delivery: cluster_transport.LogDelivery,
) !void {
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    const plen = try cluster_transport.encodeDeliverLogResponse(&payload, .{
        .host_id = host_id,
        .seq_id = seq_id,
        .data = delivery,
    });
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = @truncate(abs),
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_LOG_RESPONSE,
        .op_payload = payload[0..plen],
    });
    try entry.reorder.push(abs, wire[0..len]);
}

fn pushDeliverCommitInboundFrame(
    entry: *cluster_transport.LinkEntry,
    abs: u64,
    host_id: u8,
    seq_id: u32,
) !void {
    var payload: [32]u8 = undefined;
    const plen = try cluster_transport.encodeDeliverLogCommit(&payload, .{
        .host_id = host_id,
        .seq_id = seq_id,
    });
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = @truncate(abs),
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_LOG_COMMIT,
        .op_payload = payload[0..plen],
    });
    try entry.reorder.push(abs, wire[0..len]);
}

fn pushDecisionInboundFrame(
    entry: *cluster_transport.LinkEntry,
    abs: u64,
    state_id: u128,
    decision: cluster_transport.DecisionKind,
) !void {
    var payload: [32]u8 = undefined;
    const plen = try cluster_transport.encodeDecision(&payload, .{
        .state_id = state_id,
        .decision = decision,
    });
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = @truncate(abs),
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DECISION,
        .op_payload = payload[0..plen],
    });
    try entry.reorder.push(abs, wire[0..len]);
}

fn appendStreamNop(
    stream: []u8,
    pos: *usize,
    slice: u128,
    status: cluster_transport.LogStreamStatus,
) !void {
    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body = try encodePhase5CatchUpBody(.nop, &body_buf);
    const n = try cluster_transport.encodeLogStreamRecord(stream[pos.*..], .{
        .slice = slice,
        .status = status,
        .body = body,
    });
    pos.* += n;
}

test "phase 7 requester reassembles split headers and bodies with stop-and-wait commit order" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const request = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);
    try testing.expectEqual(log_host, request.host_id);
    try testing.expectEqual(@as(u128, 0), request.after_state_id);

    var body1_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body1 = try encodePhase5CatchUpBody(.nop, &body1_buf);
    var body2_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body2 = try encodePhase5CatchUpBody(.{
        .create = .{ .compensator = "marker", .payload = "rejected-body" },
    }, &body2_buf);

    var rec1_buf: [cluster_transport.LOG_STREAM_BODY_MAX + 32]u8 = undefined;
    const rec1_len = try cluster_transport.encodeLogStreamRecord(&rec1_buf, .{
        .slice = 1,
        .status = .committed,
        .body = body1,
    });
    var rec2_buf: [cluster_transport.LOG_STREAM_BODY_MAX + 32]u8 = undefined;
    const rec2_len = try cluster_transport.encodeLogStreamRecord(&rec2_buf, .{
        .slice = 2,
        .status = .rejected,
        .body = body2,
    });

    var stream: [cluster_transport.CHUNK_DATA_MAX * 2]u8 = undefined;
    @memcpy(stream[0..rec1_len], rec1_buf[0..rec1_len]);
    @memcpy(stream[rec1_len..][0..rec2_len], rec2_buf[0..rec2_len]);
    const total = rec1_len + rec2_len;

    const rec2_header_len = blk: {
        const hdr = try cluster_transport.decodeLogStreamHeader(rec2_buf[0..rec2_len]);
        break :blk hdr.header_len;
    };
    const split0: usize = 5; // inside record 1's fixed header
    const split1: usize = rec1_len + rec2_header_len / 2; // inside record 2's header
    const split2: usize = rec1_len + rec2_header_len + body2.len / 2; // inside record 2's body

    const log = &replica.logic.logs[log_host];

    // Chunk 0: partial header only. No record can be placed, but the chunk is
    // consumed and committed at seq 0.
    try pushDeliverResponseFrame(entry, 0, log_host, 0, .{ .log_data = .{
        .data = stream[0..split0],
        .final = false,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 2), entry.seq_abs);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit0 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit0.op);
    try testing.expectEqual(log_host, commit0.host_id);
    try testing.expectEqual(@as(u32, 0), commit0.seq_id);

    // Chunk 1: finishes record 1 and starts record 2's header. Record 1 is
    // placed and applied, committed at seq 1; record 2 is not yet complete.
    try pushDeliverResponseFrame(entry, 1, log_host, 1, .{ .log_data = .{
        .data = stream[split0..split1],
        .final = false,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 1), log.applied_head);
    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(@as(u64, 3), entry.seq_abs);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit1 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit1.op);
    try testing.expectEqual(@as(u32, 1), commit1.seq_id);

    // Chunk 2: finishes the header and half the body of record 2. Still only
    // record 1 is applied, and the partial body stays in the reassembly buffer.
    try pushDeliverResponseFrame(entry, 2, log_host, 2, .{ .log_data = .{
        .data = stream[split1..split2],
        .final = false,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 1), log.applied_head);
    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(@as(u64, 4), entry.seq_abs);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit2 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit2.op);
    try testing.expectEqual(@as(u32, 2), commit2.seq_id);

    // Chunk 3: finishes record 2 with final=true. The rejected record applies
    // through the rejected branch without mutating data-set state; commit 3
    // closes the request.
    try pushDeliverResponseFrame(entry, 3, log_host, 3, .{ .log_data = .{
        .data = stream[split2..total],
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 2), log.applied_head);
    try testing.expectEqual(@as(u64, 3), log.status.tail);
    try testing.expectEqual(state.OpStatus.rejected, log.status.retainedAt(2).?.status);
    try testing.expectEqual(@as(usize, 0), replica.sets[log_host].sessions.count());
    try testing.expectEqual(@as(u128, 2), replica.sets[log_host].applied[log_host]);
    try testing.expectEqual(@as(u64, 5), entry.seq_abs);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit3 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit3.op);
    try testing.expectEqual(@as(u32, 3), commit3.seq_id);

    const rq = &replica.frame.requester.?.logs[log_host];
    try testing.expect(!rq.session.active);
    try testing.expect(!rq.wanted);
    try testing.expect(rq.completed);
    try testing.expectEqual(@as(u64, 2), rq.records);
    try testing.expectEqual(@as(u128, 0), rq.from_state_id);
    try testing.expectEqual(@as(u128, 2), rq.to_state_id);
}

test "phase 7 requester withholds commit while placement is backpressured and retries from applied cursor" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    _ = try readSentCatchFrame(outward[1], &frame_buf);

    const writer = try openPairWriter(&replica.ctrl, log_host, 0, 0);
    try fillWalToFull(writer);
    fillSlackFull(writer) catch return error.TestUnexpectedResult;

    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body = try encodePhase5CatchUpBody(.nop, &body_buf);
    var stream: [cluster_transport.LOG_STREAM_BODY_MAX + 32]u8 = undefined;
    const stream_len = try cluster_transport.encodeLogStreamRecord(&stream, .{
        .slice = 1,
        .status = .committed,
        .body = body,
    });

    try pushDeliverResponseFrame(entry, 0, log_host, 0, .{ .log_data = .{
        .data = stream[0..stream_len],
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    const log = &replica.logic.logs[log_host];
    const rq = &replica.frame.requester.?.logs[log_host];
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expect(rq.session.active);
    try testing.expect(rq.session.blocked_local);
    try testing.expect(!rq.session.commit_pending);
    try testing.expectEqual(@as(usize, 0), replica.sets[log_host].sessions.count());

    // Free the WAL, then retry on the requester pass: placement succeeds and
    // only now does the commit go out.
    flushSyncToFile(writer);
    file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(@as(u64, 1), log.applied_head);
    try testing.expectEqual(@as(u64, 2), entry.seq_abs);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit.op);
    try testing.expectEqual(@as(u32, 0), commit.seq_id);
    try testing.expect(!rq.session.active);
    try testing.expect(rq.completed);
}

test "phase 7 requester skips duplicate and already applied records" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

    var create_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const create_body = try encodePhase5CatchUpBody(.{
        .create = .{ .compensator = "marker", .payload = "once" },
    }, &create_buf);
    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodePhase5CatchUpBody(.nop, &nop_buf);

    var first_stream: [cluster_transport.LOG_STREAM_BODY_MAX + 64]u8 = undefined;
    var first_len: usize = 0;
    const r1 = try cluster_transport.encodeLogStreamRecord(first_stream[first_len..], .{
        .slice = 1,
        .status = .committed,
        .body = create_body,
    });
    first_len += r1;
    const r2 = try cluster_transport.encodeLogStreamRecord(first_stream[first_len..], .{
        .slice = 2,
        .status = .committed,
        .body = nop_body,
    });
    first_len += r2;

    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    _ = try readSentCatchFrame(outward[1], &frame_buf);
    try pushDeliverResponseFrame(entry, 0, log_host, 0, .{ .log_data = .{
        .data = first_stream[0..first_len],
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit0 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit0.op);
    try testing.expectEqual(@as(u64, 2), replica.logic.logs[log_host].applied_head);
    try testing.expectEqual(@as(usize, 1), replica.sets[log_host].sessions.count());

    // A later request starts from the applied frontier (slice 2). A responder
    // that resends the already applied slice 1 as a duplicate is skipped; the
    // new slice 3 still installs.
    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 2_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const request = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);
    try testing.expectEqual(@as(u128, 2), request.after_state_id);

    var second_stream: [cluster_transport.LOG_STREAM_BODY_MAX + 128]u8 = undefined;
    var second_len: usize = 0;
    const d1 = try cluster_transport.encodeLogStreamRecord(second_stream[second_len..], .{
        .slice = 1,
        .status = .committed,
        .body = create_body,
    });
    second_len += d1;
    const d2 = try cluster_transport.encodeLogStreamRecord(second_stream[second_len..], .{
        .slice = 3,
        .status = .committed,
        .body = nop_body,
    });
    second_len += d2;
    try pushDeliverResponseFrame(entry, 1, log_host, 0, .{ .log_data = .{
        .data = second_stream[0..second_len],
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit1 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit1.op);
    try testing.expectEqual(@as(u32, 0), commit1.seq_id);
    try testing.expectEqual(@as(u64, 4), replica.logic.logs[log_host].status.tail);
    try testing.expectEqual(@as(u64, 3), replica.logic.logs[log_host].applied_head);
    try testing.expectEqual(@as(usize, 1), replica.sets[log_host].sessions.count());
}

test "phase 7 requester consumes stale responses and commits and resets on sequence mismatch" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

    // No active request: an unsolicited response is consumed and ignored.
    try pushDeliverResponseFrame(entry, 0, log_host, 0, .{ .log_data = .{
        .data = "",
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 1), entry.delivered);
    try testing.expectEqual(@as(u64, 0), entry.seq_abs);
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[log_host].status.tail);

    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    _ = try readSentCatchFrame(outward[1], &frame_buf);
    const rq = &replica.frame.requester.?.logs[log_host];
    try testing.expect(rq.session.active);
    try testing.expectEqual(@as(u32, 0), rq.session.seq_id);

    // A response with the wrong sequence number resets the active request.
    try pushDeliverResponseFrame(entry, 1, log_host, 1, .{ .log_data = .{
        .data = "",
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 2), entry.delivered);
    try testing.expect(!rq.session.active);
    try testing.expect(rq.wanted);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[log_host].status.tail);

    // A stale inbound commit for the responder path is also consumed without
    // stalling or answering.
    try pushDeliverCommitInboundFrame(entry, 2, log_host, 0);
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u64, 3), entry.delivered);
    try testing.expectEqual(@as(u64, 1), entry.seq_abs);

    // The next requester pass re-issues from seq 0.
    file.catchUpTickAt(&replica.frame, 1_000_000_001);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const retry = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, retry.op);
    try testing.expectEqual(log_host, retry.host_id);
    try testing.expect(rq.session.active);
    try testing.expectEqual(@as(u32, 0), rq.session.seq_id);
}

test "phase 7 peer rotation prefers author then ascending host_id and handles out_of_date and delivery_failure" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: WideSurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();
    const now = zigring.monotonicNs();
    const e1 = try f.attachHealthy(1, now);
    const e2 = try f.attachHealthy(2, now);
    const e3 = try f.attachHealthy(3, now);

    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const log_host: u8 = 3;
    // Put the local frontier at 50 so the injected out_of_date state_id is not
    // strictly ahead of it: these are the ordinary rotation rules, not the
    // snapshot trigger.
    f.sets[log_host].applied[log_host] = 50;
    f.sets[log_host].state = 50;
    file.queueCatchUpLog(&f.frame, log_host);
    file.catchUpTickAt(&f.frame, now);

    // Author (host 3) is preferred first.
    try testing.expect(file.pumpSends(&f.frame, e3, now + 5 * std.time.ns_per_s));
    const first = try readSentCatchFrame(f.peer_fds[3], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, first.op);
    try testing.expectEqual(@as(u8, log_host), first.host_id);
    try testing.expectEqual(@as(u128, 50), first.after_state_id);

    // out_of_date from the author rotates to the lowest other host (1).
    try pushDeliverResponseFrame(e3, 0, log_host, 0, .{ .out_of_date = .{ .state_id = 50 } });
    file.drainFrames(&f.frame, e3);
    const rq = &f.frame.requester.?.logs[log_host];
    try testing.expectEqual(@as(u128, 50), rq.last_out_of_date_state_id);
    try testing.expectEqual(@as(?u8, 1), rq.last_peer);
    try testing.expectEqual(@as(u32, 0), rq.failure_events);
    try testing.expect(!rq.all_out_of_date);
    try testing.expect(file.pumpSends(&f.frame, e1, now + 5 * std.time.ns_per_s));
    const second = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, second.op);
    try testing.expectEqual(log_host, second.host_id);

    // delivery_failure from host 1 rotates to host 2.
    try pushDeliverResponseFrame(e1, 0, log_host, 0, .{ .delivery_failure = .{ .diag = "wal_read_error" } });
    file.drainFrames(&f.frame, e1);
    try testing.expectEqual(file.CatchUpOutcome.delivery_failure, rq.last_failure);
    try testing.expectEqual(@as(?u8, 2), rq.last_peer);
    try testing.expect(file.pumpSends(&f.frame, e2, now + 5 * std.time.ns_per_s));
    const third = try readSentCatchFrame(f.peer_fds[2], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, third.op);
    try testing.expectEqual(log_host, third.host_id);

    // out_of_date from host 2 exhausts the eligible set. Host 1 failed with
    // delivery_failure, so this is not an all-out_of_date failure, and the
    // requester enters bounded backoff instead of sending immediately.
    try pushDeliverResponseFrame(e2, 0, log_host, 0, .{ .out_of_date = .{ .state_id = 50 } });
    file.drainFrames(&f.frame, e2);
    try testing.expect(rq.round_exhausted);
    try testing.expect(!rq.all_out_of_date);
    try testing.expectEqual(@as(u32, 1), rq.failure_events);
    try testing.expect(rq.next_attempt_ns > zigring.monotonicNs() - std.time.s_per_day);
    try testing.expect(rq.backoff_ns >= cluster_transport.RETRY_MIN);
    try testing.expect(rq.backoff_ns <= cluster_transport.RETRY_MAX);
    try testing.expectEqual(@as(u64, 1), e1.seq_abs);
    try testing.expectEqual(@as(u64, 1), e2.seq_abs);
    try testing.expectEqual(@as(u64, 1), e3.seq_abs);

    // When the author has no link, the other eligible hosts are considered in
    // ascending host_id order starting at the lowest.
    file.queueCatchUpLog(&f.frame, 4);
    file.catchUpTickAt(&f.frame, zigring.monotonicNs());
    try testing.expect(file.pumpSends(&f.frame, e1, now + 5 * std.time.ns_per_s));
    const fourth = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, fourth.op);
    try testing.expectEqual(@as(u8, 4), fourth.host_id);
}

test "phase 7 requester backoff grows within RETRY_MIN and RETRY_MAX on wheel ticks" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const timeout_ns: u64 = @intCast(@max(replica.cfg.cluster.?.handshake_timeout.value(), 0));
    try testing.expect(timeout_ns > 0);

    file.queueCatchUpLog(&replica.frame, log_host);
    var start_now: u64 = 1_000_000_000;
    file.catchUpTickAt(&replica.frame, start_now);
    const rq = &replica.frame.requester.?.logs[log_host];
    try testing.expect(rq.session.active);
    try testing.expectEqual(cluster_transport.RETRY_MIN, rq.backoff_ns);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));

    var delay = cluster_transport.RETRY_MIN;
    var iter: usize = 0;
    while (iter < 7) : (iter += 1) {
        const expire_at = start_now + timeout_ns + 1;
        file.catchUpTickAt(&replica.frame, expire_at);
        try testing.expectEqual(file.CatchUpOutcome.timeout, rq.last_failure);
        try testing.expect(!rq.session.active);
        try testing.expect(rq.round_exhausted);
        try testing.expectEqual(expire_at + delay, rq.next_attempt_ns);
        delay = file.nextBackoff(delay);
        try testing.expectEqual(delay, rq.backoff_ns);
        try testing.expect(delay >= cluster_transport.RETRY_MIN);
        try testing.expect(delay <= cluster_transport.RETRY_MAX);

        const sends_before = entry.seq_abs;
        if (delay > 0) {
            file.catchUpTickAt(&replica.frame, rq.next_attempt_ns - 1);
            try testing.expectEqual(sends_before, entry.seq_abs);
        }
        const retry_at = rq.next_attempt_ns;
        file.catchUpTickAt(&replica.frame, retry_at);
        try testing.expect(rq.session.active);
        try testing.expectEqual(sends_before + 1, entry.seq_abs);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        start_now = retry_at;
    }
    try testing.expectEqual(cluster_transport.RETRY_MAX, delay);
}

test "phase 7 triggers queue on link-up, gap observation, post-recovery lag and local absence" {
    const testing = std.testing;

    // Link-up queues every replicated log and the wheel pass sends each.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        file.catchUpOnLinkUp(&replica.frame, 1);
        const req_state = replica.frame.requester orelse return error.MissingRequester;
        try testing.expect(req_state.logs[0].wanted);
        try testing.expect(req_state.logs[1].wanted);
        try testing.expectEqual(@as(u64, 0), entry.seq_abs);

        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const a = try readSentCatchFrame(outward[1], &frame_buf);
        const b = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expect(a.op == cluster_transport.OP_DELIVER_LOG and b.op == cluster_transport.OP_DELIVER_LOG);
        try testing.expect(a.host_id != b.host_id);
    }

    // Gap observation keeps noteSeen and queues the observed log.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(1);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(0, outward);
        try placeResponderOp(&replica, 0, .nop, 1, .committed);
        try pushTestRecordFrame(&replica, entry, 0, .nop, 3, 0);
        file.drainFrames(&replica.frame, entry);
        try testing.expect(replica.logic.logs[0].known_high >= 3);
        const req_state = replica.frame.requester orelse return error.MissingRequester;
        try testing.expect(req_state.logs[0].wanted);
    }

    // Post-recovery lag queues when the applied frontier is behind the
    // recovered/observed frontier.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        try placeResponderOp(&replica, 1, .nop, 1, .committed);
        file.beginIndexStartup(&replica.frame, .{});
        const req_state = replica.frame.requester orelse return error.MissingRequester;
        try testing.expect(req_state.logs[1].wanted);
        try testing.expect(!req_state.logs[0].wanted);
    }

    // Decision referencing a locally absent slice queues the log.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        try pushDecisionInboundFrame(entry, 0, 5, .confirmed);
        file.drainFrames(&replica.frame, entry);
        const req_state = replica.frame.requester orelse return error.MissingRequester;
        try testing.expect(req_state.logs[0].wanted);
    }

    // Envelope referencing a locally absent slice queues the foreign log.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(1);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(0, outward);
        const bits = [_]u8{1};
        var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
        var w = binary.Writer.init(&payload);
        try consensus_driver.encodeLogBody(&w, .nop, .{
            .start_state_idx = 5,
            .no_of_decisions = 1,
            .decisions = &bits,
        });
        var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
        const len = try cluster_transport.encodeFrame(&wire, .{
            .seq_id = 0,
            .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
            .op_code = cluster_transport.OP_NOP,
            .op_payload = payload[0..w.pos],
            .state_id = 1,
            .prev_state_id = 0,
        });
        try entry.reorder.push(0, wire[0..len]);
        file.drainFrames(&replica.frame, entry);
        const req_state = replica.frame.requester orelse return error.MissingRequester;
        try testing.expect(req_state.logs[0].wanted);
    }
}

test "phase 7 concurrent distinct log hosts multiplex on one peer link" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

    file.queueCatchUpLog(&replica.frame, 0);
    file.queueCatchUpLog(&replica.frame, 1);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const req_a = try readSentCatchFrame(outward[1], &frame_buf);
    const req_b = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expect(req_a.op == cluster_transport.OP_DELIVER_LOG);
    try testing.expect(req_b.op == cluster_transport.OP_DELIVER_LOG);
    try testing.expect(req_a.host_id != req_b.host_id);

    const rt = replica.frame.requester orelse return error.MissingRequester;
    try testing.expect(rt.logs[0].session.active);
    try testing.expect(rt.logs[1].session.active);
    try testing.expectEqual(@as(u32, 0), rt.logs[0].session.seq_id);
    try testing.expectEqual(@as(u32, 0), rt.logs[1].session.seq_id);
    try testing.expectEqual(@as(u8, 1), rt.logs[0].session.peer);
    try testing.expectEqual(@as(u8, 1), rt.logs[1].session.peer);

    // Complete log 1 first; log 0 stays independently in flight.
    try pushDeliverResponseFrame(entry, 0, 1, 0, .{ .log_data = .{ .data = "", .final = true } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(!rt.logs[1].session.active);
    try testing.expect(rt.logs[1].completed);
    try testing.expect(rt.logs[0].session.active);
    try testing.expect(rt.logs[0].session.awaiting_response);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit1 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit1.op);
    try testing.expectEqual(@as(u8, 1), commit1.host_id);
    try testing.expectEqual(@as(u32, 0), commit1.seq_id);

    try pushDeliverResponseFrame(entry, 1, 0, 0, .{ .log_data = .{ .data = "", .final = true } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(!rt.logs[0].session.active);
    try testing.expect(rt.logs[0].completed);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit0 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit0.op);
    try testing.expectEqual(@as(u8, 0), commit0.host_id);
    try testing.expectEqual(@as(u32, 0), commit0.seq_id);
}

test "phase 7 malformed stream fails without state mutation and rotates" {
    const testing = std.testing;

    const Variant = enum { invalid_status, oversized_body, corrupt_length, out_of_order_slice, truncated_final };
    const variants = [_]Variant{ .invalid_status, .oversized_body, .corrupt_length, .out_of_order_slice, .truncated_final };

    for (variants) |variant| {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const log_host: u8 = 1;
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);

        var stream: [512]u8 = undefined;
        var len: usize = 0;
        switch (variant) {
            .invalid_status => {
                // A valid first record followed by a non-terminal status: the
                // whole buffer is validated before anything installs.
                try appendStreamNop(&stream, &len, 1, .committed);
                const at = len;
                @memset(stream[at..][0..16], 0);
                stream[at + 16] = 0; // none is not a terminal stream status
                stream[at + 17] = 0;
                len += 18;
            },
            .oversized_body => {
                const at = len;
                @memset(stream[at..][0..16], 0);
                stream[at] = 2;
                stream[at + 16] = 1; // committed
                // uvarint 5000 (> LOG_STREAM_BODY_MAX)
                stream[at + 17] = 0x88;
                stream[at + 18] = 0x27;
                len += 19;
            },
            .corrupt_length => {
                const at = len;
                @memset(stream[at..][0..16], 0);
                stream[at] = 2;
                stream[at + 16] = 1;
                // Ten continuation bytes: corrupt/overflowing varint.
                @memset(stream[at + 17 .. at + 27], 0x80);
                len += 27;
            },
            .out_of_order_slice => {
                try appendStreamNop(&stream, &len, 2, .committed);
                try appendStreamNop(&stream, &len, 1, .committed);
            },
            .truncated_final => {
                // A valid complete first record followed by an incomplete
                // header on the final chunk: reject before installing anything.
                try appendStreamNop(&stream, &len, 1, .committed);
                @memset(stream[len..][0..10], 0);
                len += 10;
            },
        }

        try pushDeliverResponseFrame(entry, 0, log_host, 0, .{ .log_data = .{
            .data = stream[0..len],
            .final = true,
        } });
        file.drainFrames(&replica.frame, entry);

        const log = &replica.logic.logs[log_host];
        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expectEqual(@as(u64, 1), log.status.tail);
        try testing.expectEqual(@as(u64, 0), log.applied_head);
        try testing.expectEqual(@as(usize, 0), replica.sets[log_host].sessions.count());
        try testing.expectEqual(@as(u128, 0), replica.sets[log_host].applied[log_host]);
        try testing.expectEqual(@as(u64, 1), entry.seq_abs);
        try testing.expectEqual(file.CatchUpOutcome.protocol_error, rq.last_failure);
        try testing.expect(!rq.session.active);
        try testing.expect(rq.wanted);
    }
}

test "phase 7 all candidates out_of_date emits one deduplicated failure and no convergence" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: SurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();
    const now = zigring.monotonicNs();
    const e1 = try f.attachHealthy(1, now);
    const e2 = try f.attachHealthy(2, now);
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

    var capture = try StartupLogCapture.begin();
    const log_host: u8 = 2; // author 2, then other eligible host 1
    // The local frontier equals the injected out_of_date state_id: ordinary
    // out_of_date handling and all-candidates accounting, no snapshot trigger.
    f.sets[log_host].applied[log_host] = 77;
    f.sets[log_host].state = 77;
    file.queueCatchUpLog(&f.frame, log_host);
    file.catchUpTickAt(&f.frame, now);
    try testing.expect(file.pumpSends(&f.frame, e2, now + 5 * std.time.ns_per_s));
    const req2 = try readSentCatchFrame(f.peer_fds[2], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, req2.op);
    try testing.expectEqual(log_host, req2.host_id);

    try pushDeliverResponseFrame(e2, 0, log_host, 0, .{ .out_of_date = .{ .state_id = 77 } });
    file.drainFrames(&f.frame, e2);
    const rq = &f.frame.requester.?.logs[log_host];
    try testing.expectEqual(@as(u32, 0), rq.failure_events);
    try testing.expect(!rq.all_out_of_date);
    try testing.expectEqual(@as(?u8, 1), rq.last_peer);

    try testing.expect(file.pumpSends(&f.frame, e1, now + 5 * std.time.ns_per_s));
    const req1 = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, req1.op);
    try pushDeliverResponseFrame(e1, 0, log_host, 0, .{ .out_of_date = .{ .state_id = 77 } });
    file.drainFrames(&f.frame, e1);
    try testing.expect(rq.all_out_of_date);
    try testing.expectEqual(@as(u32, 1), rq.failure_events);
    try testing.expectEqual(@as(u128, 77), rq.last_out_of_date_state_id);
    try testing.expect(rq.wanted);
    try testing.expect(!rq.completed);
    try testing.expectEqual(@as(u64, 0), f.logic.logs[log_host].status.tail - 1);
    try testing.expectEqual(@as(u64, 0), f.logic.logs[log_host].applied_head);

    // Retrying on a later wheel pass re-asks all candidates; the same failure
    // at the same cursor is deduplicated.
    const retry_at = rq.next_attempt_ns;
    file.catchUpTickAt(&f.frame, retry_at);
    try testing.expect(file.pumpSends(&f.frame, e2, now + 5 * std.time.ns_per_s));
    const retry_req = try readSentCatchFrame(f.peer_fds[2], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, retry_req.op);
    try pushDeliverResponseFrame(e2, e2.delivered, log_host, 0, .{ .out_of_date = .{ .state_id = 77 } });
    file.drainFrames(&f.frame, e2);
    try pushDeliverResponseFrame(e1, e1.delivered, log_host, 0, .{ .out_of_date = .{ .state_id = 77 } });
    try testing.expect(file.pumpSends(&f.frame, e1, now + 5 * std.time.ns_per_s));
    _ = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
    file.drainFrames(&f.frame, e1);
    try testing.expectEqual(@as(u32, 1), rq.failure_events);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const records = try parseStartupLogRecords(text);
    defer freeStartupLogRecords(records);
    var failed_events: usize = 0;
    var completed_events: usize = 0;
    for (records) |*record| {
        const event = record.eventName() orelse continue;
        if (std.mem.eql(u8, event, "catch_up_failed")) {
            try testing.expectEqualStrings("out_of_date", record.text("outcome") orelse return error.MissingOutcome);
            try testing.expectEqual(@as(u64, log_host), record.number("log_host_id") orelse return error.MissingLogHost);
            failed_events += 1;
        } else if (std.mem.eql(u8, event, "catch_up_completed")) {
            completed_events += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), failed_events);
    try testing.expectEqual(@as(usize, 0), completed_events);
}

// ============================================================================
// Phase 8: isolation, capture, restart, and epoch-reset interaction
// ============================================================================

test "phase 8 catch-up stays active during every restart phase and peer gate stays open" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const phases = [_]consensus_driver.RestartPhase{
        .isolating,
        .awaiting_capture,
        .finalizing,
        .awaiting_finalize,
    };
    var i: usize = 0;
    while (i < phases.len) : (i += 1) {
        replica.logic.restart = .{ .phase = phases[i], .host = 0, .epoch = 1 };
        replica.logic.restart_probe.reset();
        replica.ctrl.setClientAccepting(replica.frame.index_idx, false);
        replica.ctrl.setPeerAccepting(replica.frame.index_idx, true);

        try testing.expect(file.backgroundSuppressed(&replica.frame));
        try testing.expect(!file.clientReady(&replica.frame));
        try testing.expect(replica.ctrl.acceptsPeer(replica.frame.index_idx));

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000 + @as(u64, i) * 1_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const request = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);
        try testing.expectEqual(log_host, request.host_id);

        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expect(rq.session.active);
        try testing.expectEqual(@as(u8, 1), rq.session.peer);
        try testing.expectEqual(@as(u32, 0), rq.session.seq_id);

        const abs = entry.delivered;
        try pushDeliverResponseFrame(entry, abs, log_host, 0, .{ .log_data = .{
            .data = "",
            .final = true,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const commit = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit.op);
        try testing.expectEqual(@as(u32, 0), commit.seq_id);
        try testing.expect(rq.completed);
        try testing.expect(!rq.wanted);
    }
    try testing.expect(replica.ctrl.acceptsPeer(replica.frame.index_idx));
    try testing.expect(!replica.ctrl.acceptsClient(replica.frame.index_idx));
}

test "phase 8 catch-up returns a waiting host from awaiting_capture through normal apply and finish" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const terminal = try seedWaitOldEpochState(&replica.ctrl, &replica.sets[0]);
    replica.ctrl.setClientAccepting(replica.frame.index_idx, false);
    replica.ctrl.setPeerAccepting(replica.frame.index_idx, true);
    replica.logic.beginRestart(0);

    var view = consensus_driver.SurvivorView{};
    view.reachable.set(0);
    view.reachable.set(1);
    const own_seq = (try replica.logic.onRestartTick(view, 1_000)).?;
    const own_plan = own_seq.items[own_seq.len - 1];
    replica.logic.commitMutation(own_seq.slice(), 1, 0);
    const rejected_bits = [_]u8{0};
    replica.logic.onEnvelope(0, .{
        .start_state_idx = own_plan.slice,
        .no_of_decisions = 1,
        .decisions = &rejected_bits,
    });
    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .awaiting_capture), replica.logic.restartPhase());
    try testing.expect(!replica.logic.clientReady());
    try testing.expect(file.backgroundSuppressed(&replica.frame));

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const request = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);
    try testing.expectEqual(log_host, request.host_id);
    try testing.expectEqual(@as(u128, 0), request.after_state_id);

    const ops = [_]consensus_driver.LogOp{
        .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } },
        .nop,
        .{ .capture = .{ .lost_host_id = 0, .host_id = 1, .host_state_id = 1, .n = 1, .retry_time = 0x44 } },
        .nop,
        .{ .capture_compensate = .{ .lost_host_id = 0, .host_id = 1, .host_state_id = 3, .n = 1 } },
        .nop,
        .{ .capture_finish = .{ .lost_host_id = 0, .host_id = 1, .host_state_id = 5 } },
        .nop,
    };
    var bodies: [8][cluster_transport.FRAME_CAP]u8 = undefined;
    var stream: [cluster_transport.CHUNK_DATA_MAX]u8 = undefined;
    var stream_len: usize = 0;
    var idx: usize = 0;
    while (idx < ops.len) : (idx += 1) {
        const body = try encodePhase5CatchUpBody(ops[idx], &bodies[idx]);
        const n = try cluster_transport.encodeLogStreamRecord(stream[stream_len..], .{
            .slice = idx + 1,
            .status = .committed,
            .body = body,
        });
        stream_len += n;
    }

    try pushDeliverResponseFrame(entry, 0, log_host, 0, .{ .log_data = .{
        .data = stream[0..stream_len],
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit.op);
    try testing.expectEqual(@as(u32, 0), commit.seq_id);

    try testing.expectEqual(@as(?consensus_driver.RestartPhase, .operational), replica.logic.restartPhase());
    try testing.expect(replica.logic.restart_probe.finalized);
    try testing.expect(replica.ctrl.acceptsClient(replica.frame.index_idx));
    try testing.expect(replica.ctrl.acceptsPeer(replica.frame.index_idx));
    try testing.expect(replica.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[0].status.tail);
    try testing.expectEqual(state.atEpochStart(terminal, 1), replica.sets[0].state);
}

test "phase 8 link silence death and isolation cancel the active request and rotate peers" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var f: WideSurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();
    const now: u64 = 10_000_000_000;
    const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
    const sweep_at = now + window_ns;
    const e1 = try f.attachHealthy(1, sweep_at);
    const e2 = try f.attachHealthy(2, sweep_at);
    const e3 = try f.attachHealthy(3, 0);
    const e4 = try f.attachHealthy(4, sweep_at);
    const log_host: u8 = 3;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

    // A known gap keeps the survivor target held so the sweep cancels only
    // the catch-up request.
    f.logic.logs[log_host].noteSeen(1);
    file.queueCatchUpLog(&f.frame, log_host);
    file.catchUpTickAt(&f.frame, now);
    try testing.expect(file.pumpSends(&f.frame, e3, deadline));
    const first = try readSentCatchFrame(f.peer_fds[3], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, first.op);
    const rq = &f.frame.requester.?.logs[log_host];
    try testing.expectEqual(@as(u8, 3), rq.session.peer);

    // Silence: the sweep marks the link silent, cancels the request and
    // rotates to the lowest eligible peer; a stale response is rejected.
    file.sweepLinkSilence(&f.frame, sweep_at);
    try testing.expect(e3.silent);
    try testing.expectEqual(@as(u8, 1), rq.session.peer);
    try testing.expectEqual(@as(u32, 0), rq.session.seq_id);
    try testing.expectEqual(file.CatchUpOutcome.link_lost, rq.last_failure);
    try testing.expect(file.pumpSends(&f.frame, e1, deadline));
    const rotated = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, rotated.op);
    try pushDeliverResponseFrame(e3, e3.delivered, log_host, 0, .{ .log_data = .{
        .data = "",
        .final = true,
    } });
    file.drainFrames(&f.frame, e3);
    try testing.expectEqual(@as(u8, 1), rq.session.peer);
    try testing.expectEqual(@as(u64, 1), f.logic.logs[log_host].status.tail);

    // Link death: killing the source rotates to the next healthy host.
    file.killLinkAt(&f.frame, e1, "test death", sweep_at + 1);
    try testing.expectEqual(@as(u8, 2), rq.session.peer);
    try testing.expectEqual(file.CatchUpOutcome.link_lost, rq.last_failure);
    try testing.expect(file.pumpSends(&f.frame, e2, deadline));
    const after_death = try readSentCatchFrame(f.peer_fds[2], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, after_death.op);
    try pushDeliverResponseFrame(e1, e1.delivered, log_host, 0, .{ .log_data = .{
        .data = "",
        .final = true,
    } });
    file.drainFrames(&f.frame, e1);
    try testing.expectEqual(@as(u8, 2), rq.session.peer);

    // Create a responder session on the link that is about to be isolated.
    try f.place(4, .nop, 1, .committed);
    try pushDeliverLogFrame(e2, e2.delivered, 4, 0);
    file.drainFrames(&f.frame, e2);
    try testing.expect(e2.runtime_state != null);

    // Isolation: the registry marks the source isolated; the next apply pass
    // cancels the request, clears that link's responder session and rotates.
    const registry = &f.logic.logs[0].registry;
    const got = try registry.getOrPut(.{ .host = 2, .epoch = 0 });
    got.value_ptr.* = .{
        .host = 2,
        .epoch = 0,
        .slice = 0,
        .decided = true,
    };
    file.finishBatch(&f.frame, 0);
    try testing.expectEqual(@as(u8, 4), rq.session.peer);
    try testing.expectEqual(file.CatchUpOutcome.isolation, rq.last_failure);
    try testing.expect(e2.runtime_state == null);
    try testing.expect(file.pumpSends(&f.frame, e4, deadline));
    const after_isolation = try readSentCatchFrame(f.peer_fds[4], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, after_isolation.op);
    try pushDeliverResponseFrame(e2, e2.delivered, log_host, 0, .{ .log_data = .{
        .data = "",
        .final = true,
    } });
    file.drainFrames(&f.frame, e2);
    try testing.expectEqual(@as(u8, 4), rq.session.peer);
    try testing.expectEqual(@as(u64, 1), f.logic.logs[log_host].status.tail);
}

test "phase 8 isolation holds on a repairable gap, closes via catch-up, and holds unrepairable" {
    const testing = std.testing;

    // Repairable: a healthy peer serves the gap through the catch-up requester
    // and the survivor proposes the cutoff only after the applied frontier
    // reaches the known high water mark.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        defer testing.allocator.free(dir);
        var f: SurvivorFixture = undefined;
        try f.init(dir, 0, 0, 1);
        defer f.deinit();
        const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
        const now: u64 = 10_000_000_000;
        const e1 = try f.attachHealthy(1, now);
        _ = try f.attachFailed(2, now - window_ns);
        f.logic.logs[2].noteSeen(1);

        file.sweepLinkSilence(&f.frame, now);
        const pending = &f.logic.isolation.targets.items[0];
        try testing.expectEqual(consensus_driver.SurvivorRole.initiator, pending.role);
        try testing.expectEqual(@as(?u128, null), pending.cutoff);
        try testing.expect(!f.logic.replicaReadyForIsolation(2));
        try testing.expectEqual(@as(?consensus_driver.Isolate, null), f.logic.proposedIsolation(2));
        try testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);

        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        file.queueCatchUpLog(&f.frame, 2);
        file.catchUpTickAt(&f.frame, now + 1);
        try testing.expect(file.pumpSends(&f.frame, e1, deadline));
        const request = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);
        try testing.expectEqual(@as(u8, 2), request.host_id);

        var body1_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const body1 = try encodePhase5CatchUpBody(.{
            .create = .{ .compensator = "marker", .payload = "gap" },
        }, &body1_buf);
        var body2_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const body2 = try encodePhase5CatchUpBody(.nop, &body2_buf);
        var stream: [cluster_transport.LOG_STREAM_BODY_MAX * 2]u8 = undefined;
        var stream_len: usize = 0;
        stream_len += try cluster_transport.encodeLogStreamRecord(stream[stream_len..], .{
            .slice = 1,
            .status = .committed,
            .body = body1,
        });
        stream_len += try cluster_transport.encodeLogStreamRecord(stream[stream_len..], .{
            .slice = 2,
            .status = .committed,
            .body = body2,
        });
        try pushDeliverResponseFrame(e1, e1.delivered, 2, 0, .{ .log_data = .{
            .data = stream[0..stream_len],
            .final = true,
        } });
        file.drainFrames(&f.frame, e1);
        try testing.expectEqual(@as(u128, 1), f.sets[2].state);
        try testing.expect(f.logic.replicaReadyForIsolation(2));
        const proposal = f.logic.proposedIsolation(2) orelse return error.MissingProposal;
        try testing.expectEqual(@as(u128, 1), proposal.lost_host_state_id);

        file.sweepLinkSilence(&f.frame, now + 2);
        try testing.expectEqual(@as(u64, 2), f.logic.logs[0].status.tail);
        const record = try isolateRecordOf(f.logic.logs[0].entry(1));
        try testing.expectEqual(@as(u8, 2), record.host_id);
        try testing.expectEqual(@as(u128, 1), record.lost_host_state_id);
        try f.pumpSends();
    }

    // Unrepairable: every other eligible source is silent or isolated. The
    // hold-off stays without a stale cutoff and one deduplicated failure is
    // recorded across retries.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        defer testing.allocator.free(dir);
        var f: SurvivorFixture = undefined;
        try f.init(dir, 0, 0, 1);
        defer f.deinit();
        const window_ns: u64 = @intCast(f.cfg.isolation_window_ms.value());
        const now: u64 = 10_000_000_000;
        _ = try f.attachHealthy(1, now);
        _ = try f.attachFailed(2, now - window_ns);
        f.logic.logs[2].noteSeen(1);
        const registry = &f.logic.logs[0].registry;
        const got = try registry.getOrPut(.{ .host = 1, .epoch = 0 });
        got.value_ptr.* = .{ .host = 1, .epoch = 0, .slice = 0, .decided = true };

        var capture = try StartupLogCapture.begin();
        defer capture.cancel();

        file.sweepLinkSilence(&f.frame, now);
        try testing.expect(!f.logic.replicaReadyForIsolation(2));
        try testing.expectEqual(@as(?consensus_driver.Isolate, null), f.logic.proposedIsolation(2));
        const pending = &f.logic.isolation.targets.items[0];
        try testing.expectEqual(@as(?u128, null), pending.cutoff);
        try testing.expectEqual(@as(?u64, null), pending.isolate_position);

        file.queueCatchUpLog(&f.frame, 2);
        file.catchUpTickAt(&f.frame, now + 1);
        const rq = &f.frame.requester.?.logs[2];
        try testing.expectEqual(file.CatchUpOutcome.unrepairable, rq.last_failure);
        try testing.expectEqual(@as(u32, 1), rq.failure_events);
        const retry_at = rq.next_attempt_ns;
        file.catchUpTickAt(&f.frame, retry_at);
        try testing.expectEqual(@as(u32, 1), rq.failure_events);
        try testing.expectEqual(@as(?u128, null), pending.cutoff);
        try testing.expectEqual(@as(?u64, null), pending.isolate_position);
        try testing.expectEqual(@as(u64, 1), f.logic.logs[0].status.tail);

        const text = try capture.finish();
        defer testing.allocator.free(text);
        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        var failed_events: usize = 0;
        for (records) |*record| {
            if (record.eventName()) |name| {
                if (!std.mem.eql(u8, name, "catch_up_failed")) continue;
                try testing.expectEqualStrings("unrepairable", record.text("outcome") orelse return error.MissingOutcome);
                try testing.expectEqual(@as(u64, 2), record.number("log_host_id") orelse return error.MissingLogHost);
                failed_events += 1;
            }
        }
        try testing.expectEqual(@as(usize, 1), failed_events);
    }
}

test "phase 8 epoch reset cancels requester and responder sessions and reissues from the frontier" {
    const testing = std.testing;

    // Requester: an active request is canceled by resetLogForEpoch, stale
    // chunks are discarded, and the next request starts at the restored
    // applied frontier.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();

        const log_host: u8 = 1;
        var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const nop_body = try encodePhase5CatchUpBody(.nop, &nop_buf);
        _ = try replica.logic.installCatchUpRecord(log_host, 1, 1, nop_body);
        try testing.expectEqual(@as(u128, 1), replica.sets[log_host].applied[log_host]);

        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const request = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(@as(u128, 1), request.after_state_id);
        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expect(rq.session.active);

        // Epoch reset through the normal finishBatch flush path.
        replica.logic.pending_epoch_reset = log_host;
        file.finishBatch(&replica.frame, log_host);
        try testing.expectEqual(@as(u64, 1), replica.logic.logs[log_host].status.tail);
        try testing.expectEqual(@as(u64, 0), replica.logic.logs[log_host].applied_head);
        try testing.expectEqual(@as(u128, 1), replica.sets[log_host].applied[log_host]);
        try testing.expect(!rq.session.active);
        try testing.expectEqual(@as(usize, 0), rq.session.buffer_len);
        try testing.expectEqual(@as(?u128, null), rq.session.parser.last_slice);
        try testing.expect(rq.strict_after_reset);
        try testing.expect(rq.wanted);

        // A stale response arriving before re-issue is ignored.
        var stale_buf: [cluster_transport.LOG_STREAM_BODY_MAX + 64]u8 = undefined;
        const stale_len = try cluster_transport.encodeLogStreamRecord(&stale_buf, .{
            .slice = 1,
            .status = .committed,
            .body = nop_body,
        });
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{ .log_data = .{
            .data = stale_buf[0..stale_len],
            .final = true,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(@as(u64, 1), replica.logic.logs[log_host].status.tail);
        try testing.expect(!rq.session.active);

        // The next pass re-issues from the restored applied frontier.
        file.catchUpTickAt(&replica.frame, 1_000_000_001);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const reissued = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, reissued.op);
        try testing.expectEqual(@as(u128, 1), reissued.after_state_id);
        try testing.expect(rq.session.active);
        try testing.expectEqual(@as(u32, 0), rq.session.seq_id);

        // A stale slice from before the reset is discarded even when its
        // sequence number matches the re-issued request.
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{ .log_data = .{
            .data = stale_buf[0..stale_len],
            .final = true,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(@as(u64, 1), replica.logic.logs[log_host].status.tail);
        try testing.expectEqual(@as(u64, 0), replica.logic.logs[log_host].applied_head);
        try testing.expectEqual(@as(u128, 1), replica.sets[log_host].applied[log_host]);
        try testing.expect(!rq.session.active);
        try testing.expectEqual(@as(usize, 0), rq.session.buffer_len);
        try testing.expect(rq.strict_after_reset);
        try testing.expect(rq.wanted);

        file.catchUpTickAt(&replica.frame, 1_000_000_002);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const reissued_again = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, reissued_again.op);
        try testing.expectEqual(@as(u128, 1), reissued_again.after_state_id);
    }

    // Responder: resetLogForEpoch clears sessions for that log on every link;
    // a stale commit no longer advances the send cursor.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();

        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const log_host: u8 = 1;
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        var body_a: [5000]u8 = undefined;
        @memset(&body_a, 0x11);
        try placeResponderRaw(&replica, log_host, 1, .committed, body_a[0..2600]);
        try placeResponderRaw(&replica, log_host, 2, .committed, body_a[0..2600]);

        var response_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        try sendAndDrainRequest(&replica, entry, 0, log_host, 0);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const reply = try readResponderReply(outward[1], &response_buf);
        try testing.expectEqual(ReplyKind.log_data, reply.kind);
        try testing.expectEqual(@as(u32, 0), reply.seq_id);
        try testing.expect(!reply.final);
        try testing.expect(entry.runtime_state != null);
        const sends_after_response = entry.seq_abs;

        replica.logic.pending_epoch_reset = log_host;
        replica.logic.flushPendingEpochReset(log_host);
        try testing.expectEqual(@as(u64, 1), replica.logic.logs[log_host].status.tail);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expectEqual(@as(u64, 1), replica.logic.logs[log_host].status.tail);

        try sendAndDrainCommit(&replica, entry, entry.delivered, log_host, 0);
        try testing.expectEqual(sends_after_response, entry.seq_abs);
    }
}

// ============================================================================
// Phase 9: structured lifecycle logging and deduplication
// ============================================================================

fn countCatchUpEvents(records: []const StartupLogRecord, event: []const u8) usize {
    var count: usize = 0;
    for (records) |*record| {
        const name = record.eventName() orelse continue;
        if (std.mem.eql(u8, name, event)) count += 1;
    }
    return count;
}

fn findCatchUpEvent(
    records: []const StartupLogRecord,
    event: []const u8,
    nth: usize,
) ?*const StartupLogRecord {
    var count: usize = 0;
    for (records) |*record| {
        const name = record.eventName() orelse continue;
        if (!std.mem.eql(u8, name, event)) continue;
        if (count == nth) return record;
        count += 1;
    }
    return null;
}

test "phase 9 requester lifecycle start progress completion shapes and both outcomes" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();
    replica.logic.lifecycle = consensus_driver.LifecycleEmitter.init(replica.logger, 1, 0);

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const log_host: u8 = 1;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodePhase5CatchUpBody(.nop, &body_buf);
    var stream: [cluster_transport.LOG_STREAM_BODY_MAX * 2 + 128]u8 = undefined;
    var stream_len: usize = 0;
    const rec1_len = try cluster_transport.encodeLogStreamRecord(stream[stream_len..], .{
        .slice = 1,
        .status = .committed,
        .body = nop_body,
    });
    stream_len += rec1_len;
    const rec2_len = try cluster_transport.encodeLogStreamRecord(stream[stream_len..], .{
        .slice = 2,
        .status = .committed,
        .body = nop_body,
    });
    stream_len += rec2_len;

    var capture = try StartupLogCapture.begin();
    defer capture.cancel();

    // Request 1: two non-empty chunks, each committed with stop-and-wait.
    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const req1 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, req1.op);

    try pushDeliverResponseFrame(entry, 0, log_host, 0, .{ .log_data = .{
        .data = stream[0..rec1_len],
        .final = false,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit0 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit0.op);
    try testing.expectEqual(@as(u32, 0), commit0.seq_id);

    try pushDeliverResponseFrame(entry, 1, log_host, 1, .{ .log_data = .{
        .data = stream[rec1_len..stream_len],
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit1 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit1.op);
    try testing.expectEqual(@as(u32, 1), commit1.seq_id);
    try testing.expectEqual(@as(u128, 2), replica.sets[log_host].applied[log_host]);

    // Request 2: already caught up gets an immediate empty final chunk.
    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 2_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const req2 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, req2.op);
    try testing.expectEqual(@as(u128, 2), req2.after_state_id);

    try pushDeliverResponseFrame(entry, 2, log_host, 0, .{ .log_data = .{
        .data = "",
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const commit2 = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG_COMMIT, commit2.op);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const records = try parseStartupLogRecords(text);
    defer freeStartupLogRecords(records);

    try testing.expectEqual(@as(usize, 2), countCatchUpEvents(records, "catch_up_started"));
    try testing.expectEqual(@as(usize, 3), countCatchUpEvents(records, "catch_up_progress"));
    try testing.expectEqual(@as(usize, 2), countCatchUpEvents(records, "catch_up_completed"));
    try testing.expectEqual(@as(usize, 0), countCatchUpEvents(records, "catch_up_failed"));

    const started1 = findCatchUpEvent(records, "catch_up_started", 0) orelse return error.MissingEvent;
    try testing.expectEqualStrings("catch_up_started", started1.text("message") orelse return error.MissingMessage);
    try testing.expectEqual(@as(u64, 1), started1.number("ring_idx") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, 0), started1.number("index_idx") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, log_host), started1.number("log_host_id") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, 1), started1.number("peer_host_id") orelse return error.MissingField);
    try testing.expectEqualStrings("0", started1.text("from_state_id") orelse return error.MissingField);
    try testing.expectEqualStrings("0", started1.text("to_state_id") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, 0), started1.number("records") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, 0), started1.number("bytes") orelse return error.MissingField);

    const progress1 = findCatchUpEvent(records, "catch_up_progress", 0) orelse return error.MissingEvent;
    try testing.expectEqualStrings("catch_up_progress", progress1.text("message") orelse return error.MissingMessage);
    try testing.expectEqual(@as(u64, 1), progress1.number("peer_host_id") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, 1), progress1.number("records") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, rec1_len), progress1.number("bytes") orelse return error.MissingField);
    try testing.expectEqualStrings("0", progress1.text("from_state_id") orelse return error.MissingField);
    try testing.expectEqualStrings("1", progress1.text("to_state_id") orelse return error.MissingField);

    const progress2 = findCatchUpEvent(records, "catch_up_progress", 1) orelse return error.MissingEvent;
    try testing.expectEqual(@as(u64, 2), progress2.number("records") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, rec1_len + rec2_len), progress2.number("bytes") orelse return error.MissingField);
    try testing.expectEqualStrings("2", progress2.text("to_state_id") orelse return error.MissingField);

    const completed1 = findCatchUpEvent(records, "catch_up_completed", 0) orelse return error.MissingEvent;
    try testing.expectEqualStrings("catch_up_completed", completed1.text("message") orelse return error.MissingMessage);
    try testing.expectEqualStrings("caught_up", completed1.text("outcome") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, 2), completed1.number("records") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, rec1_len + rec2_len), completed1.number("bytes") orelse return error.MissingField);
    try testing.expectEqualStrings("0", completed1.text("from_state_id") orelse return error.MissingField);
    try testing.expectEqualStrings("2", completed1.text("to_state_id") orelse return error.MissingField);
    try testing.expect(completed1.field("peer_host_id") == null);

    const started2 = findCatchUpEvent(records, "catch_up_started", 1) orelse return error.MissingEvent;
    try testing.expectEqualStrings("2", started2.text("from_state_id") orelse return error.MissingField);
    try testing.expectEqualStrings("2", started2.text("to_state_id") orelse return error.MissingField);

    const progress3 = findCatchUpEvent(records, "catch_up_progress", 2) orelse return error.MissingEvent;
    try testing.expectEqual(@as(u64, 0), progress3.number("records") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, 0), progress3.number("bytes") orelse return error.MissingField);
    try testing.expectEqualStrings("2", progress3.text("from_state_id") orelse return error.MissingField);
    try testing.expectEqualStrings("2", progress3.text("to_state_id") orelse return error.MissingField);

    const completed2 = findCatchUpEvent(records, "catch_up_completed", 1) orelse return error.MissingEvent;
    try testing.expectEqualStrings("already_caught_up", completed2.text("outcome") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, 0), completed2.number("records") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, 0), completed2.number("bytes") orelse return error.MissingField);
    try testing.expectEqualStrings("2", completed2.text("from_state_id") orelse return error.MissingField);
    try testing.expectEqualStrings("2", completed2.text("to_state_id") orelse return error.MissingField);
}

test "phase 9 failure dedup suppresses wheel retries and re-emits on source cursor progress completion change" {
    const testing = std.testing;

    // Source change: timeout on peer 2 then peer 1 emits one failure each.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        defer testing.allocator.free(dir);
        var f: WideSurvivorFixture = undefined;
        try f.init(dir, 0, 0, 1);
        defer f.deinit();
        const now: u64 = 10_000_000_000;
        const timeout_ns: u64 = @intCast(@max(f.cfg.cluster.?.handshake_timeout.value(), 0));
        const e1 = try f.attachHealthy(1, now);
        const e2 = try f.attachHealthy(2, now);
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const log_host: u8 = 2;
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        var capture = try StartupLogCapture.begin();
        defer capture.cancel();

        file.queueCatchUpLog(&f.frame, log_host);
        file.catchUpTickAt(&f.frame, now);
        try testing.expect(file.pumpSends(&f.frame, e2, deadline));
        _ = try readSentCatchFrame(f.peer_fds[2], &frame_buf);

        const expire1 = now + timeout_ns + 1;
        file.catchUpTickAt(&f.frame, expire1);
        try testing.expect(file.pumpSends(&f.frame, e1, deadline));
        const rotated = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
        try testing.expectEqual(log_host, rotated.host_id);

        const expire2 = expire1 + timeout_ns + 1;
        file.catchUpTickAt(&f.frame, expire2);

        const text = try capture.finish();
        defer testing.allocator.free(text);
        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        try testing.expectEqual(@as(usize, 2), countCatchUpEvents(records, "catch_up_failed"));
        const fail1 = findCatchUpEvent(records, "catch_up_failed", 0) orelse return error.MissingEvent;
        try testing.expectEqual(@as(u64, 2), fail1.number("peer_host_id") orelse return error.MissingField);
        try testing.expectEqualStrings("timeout", fail1.text("outcome") orelse return error.MissingField);
        try testing.expectEqual(@as(u64, log_host), fail1.number("log_host_id") orelse return error.MissingField);
        const fail2 = findCatchUpEvent(records, "catch_up_failed", 1) orelse return error.MissingEvent;
        try testing.expectEqual(@as(u64, 1), fail2.number("peer_host_id") orelse return error.MissingField);
        try testing.expectEqualStrings("timeout", fail2.text("outcome") orelse return error.MissingField);
    }

    // Cursor change: an applied frontier change re-emits the same failure.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        replica.logic.lifecycle = consensus_driver.LifecycleEmitter.init(replica.logger, 1, 0);
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const log_host: u8 = 1;
        const timeout_ns: u64 = @intCast(@max(replica.cfg.cluster.?.handshake_timeout.value(), 0));
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

        var capture = try StartupLogCapture.begin();
        defer capture.cancel();

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];
        file.catchUpTickAt(&replica.frame, 1_000_000_000 + timeout_ns + 1);
        try testing.expectEqual(@as(u32, 1), rq.failure_events);

        var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const nop_body = try encodePhase5CatchUpBody(.nop, &nop_buf);
        _ = try replica.logic.installCatchUpRecord(log_host, 1, 1, nop_body);
        file.finishBatch(&replica.frame, log_host);
        try testing.expectEqual(@as(u128, 1), replica.sets[log_host].applied[log_host]);

        const retry_at = rq.next_attempt_ns;
        file.catchUpTickAt(&replica.frame, retry_at);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const retry = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(@as(u128, 1), retry.after_state_id);
        file.catchUpTickAt(&replica.frame, retry_at + timeout_ns + 1);
        try testing.expectEqual(@as(u32, 2), rq.failure_events);

        const text = try capture.finish();
        defer testing.allocator.free(text);
        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        try testing.expectEqual(@as(usize, 2), countCatchUpEvents(records, "catch_up_failed"));
    }

    // Identical retries are suppressed; progress re-emits the same failure
    // even when the applied cursor has not moved.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        replica.logic.lifecycle = consensus_driver.LifecycleEmitter.init(replica.logger, 1, 0);
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const log_host: u8 = 1;
        const timeout_ns: u64 = @intCast(@max(replica.cfg.cluster.?.handshake_timeout.value(), 0));
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

        var capture = try StartupLogCapture.begin();
        defer capture.cancel();

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];
        file.catchUpTickAt(&replica.frame, 1_000_000_000 + timeout_ns + 1);
        try testing.expectEqual(@as(u32, 1), rq.failure_events);

        // Same source, outcome and cursor across a wheel retry: suppressed.
        const retry_at = rq.next_attempt_ns;
        file.catchUpTickAt(&replica.frame, retry_at);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const expire2 = retry_at + timeout_ns + 1;
        file.catchUpTickAt(&replica.frame, expire2);
        try testing.expectEqual(@as(u32, 1), rq.failure_events);

        // A committed partial chunk emits progress (no record installed yet)
        // and clears the failure dedup mark for the next timeout.
        const retry_at2 = rq.next_attempt_ns;
        file.catchUpTickAt(&replica.frame, retry_at2);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        var partial_buf: [cluster_transport.LOG_STREAM_BODY_MAX + 32]u8 = undefined;
        var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const nop_body = try encodePhase5CatchUpBody(.nop, &nop_buf);
        _ = try cluster_transport.encodeLogStreamRecord(&partial_buf, .{
            .slice = 1,
            .status = .committed,
            .body = nop_body,
        });
        try pushDeliverResponseFrame(entry, 0, log_host, 0, .{ .log_data = .{
            .data = partial_buf[0..5],
            .final = false,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        file.catchUpTickAt(&replica.frame, rq.session.deadline_ns + 1);
        try testing.expectEqual(@as(u32, 2), rq.failure_events);

        const text = try capture.finish();
        defer testing.allocator.free(text);
        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        try testing.expectEqual(@as(usize, 2), countCatchUpEvents(records, "catch_up_failed"));
        try testing.expectEqual(@as(usize, 1), countCatchUpEvents(records, "catch_up_progress"));
    }

    // Completion clears the dedup mark: the same failure on the next request
    // at the same cursor and source emits again.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        replica.logic.lifecycle = consensus_driver.LifecycleEmitter.init(replica.logger, 1, 0);
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const log_host: u8 = 1;
        const timeout_ns: u64 = @intCast(@max(replica.cfg.cluster.?.handshake_timeout.value(), 0));
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

        var capture = try StartupLogCapture.begin();
        defer capture.cancel();

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];
        file.catchUpTickAt(&replica.frame, 1_000_000_000 + timeout_ns + 1);
        try testing.expectEqual(@as(u32, 1), rq.failure_events);

        const retry_at = rq.next_attempt_ns;
        file.catchUpTickAt(&replica.frame, retry_at);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, 0, log_host, 0, .{ .log_data = .{
            .data = "",
            .final = true,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expect(rq.completed);

        file.queueCatchUpLog(&replica.frame, log_host);
        const next_at = retry_at + timeout_ns + 2;
        file.catchUpTickAt(&replica.frame, next_at);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        file.catchUpTickAt(&replica.frame, next_at + timeout_ns + 1);
        try testing.expectEqual(@as(u32, 2), rq.failure_events);

        const text = try capture.finish();
        defer testing.allocator.free(text);
        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        try testing.expectEqual(@as(usize, 2), countCatchUpEvents(records, "catch_up_failed"));
        try testing.expectEqual(@as(usize, 1), countCatchUpEvents(records, "catch_up_completed"));
    }
}

test "phase 9 responder failure logs once and maps to requester failure diagnostic without duplicate events" {
    const testing = std.testing;

    // Responder side: WAL read failure logs once and replies with
    // delivery_failure{diag = "wal_read_error"}.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const log_host: u8 = 1;

        const writer = try openPairWriter(&replica.ctrl, log_host, 0, 0);
        _ = writer;
        try replica.ctrl.delete(log_host, 0, 0);

        var capture = try StartupLogCapture.begin();
        defer capture.cancel();

        try sendAndDrainRequest(&replica, entry, 0, log_host, 0);
        try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
        var response_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const reply = try readResponderReply(outward[1], &response_buf);
        try testing.expectEqual(ReplyKind.delivery_failure, reply.kind);
        try testing.expectEqualStrings("wal_read_error", reply.diag);

        const text = try capture.finish();
        defer testing.allocator.free(text);
        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        var wal_errors: usize = 0;
        for (records) |*record| {
            const message = record.text("message") orelse continue;
            if (std.mem.eql(u8, message, "wal read failed")) wal_errors += 1;
        }
        try testing.expectEqual(@as(usize, 1), wal_errors);
        try testing.expectEqual(@as(usize, 0), countCatchUpEvents(records, "catch_up_failed"));
    }

    // Requester side: the diagnostic maps to one catch_up_failed event with
    // no duplicate lifecycle records.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        replica.logic.lifecycle = consensus_driver.LifecycleEmitter.init(replica.logger, 1, 0);
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const log_host: u8 = 1;
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

        var capture = try StartupLogCapture.begin();
        defer capture.cancel();

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, 0, log_host, 0, .{ .delivery_failure = .{
            .diag = "wal_read_error",
        } });
        file.drainFrames(&replica.frame, entry);

        const text = try capture.finish();
        defer testing.allocator.free(text);
        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        try testing.expectEqual(@as(usize, 1), countCatchUpEvents(records, "catch_up_started"));
        try testing.expectEqual(@as(usize, 1), countCatchUpEvents(records, "catch_up_failed"));
        try testing.expectEqual(@as(usize, 0), countCatchUpEvents(records, "catch_up_completed"));
        const failed = findCatchUpEvent(records, "catch_up_failed", 0) orelse return error.MissingEvent;
        try testing.expectEqual(@as(u64, log_host), failed.number("log_host_id") orelse return error.MissingField);
        try testing.expectEqual(@as(u64, 1), failed.number("peer_host_id") orelse return error.MissingField);
        try testing.expectEqualStrings("delivery_failure", failed.text("outcome") orelse return error.MissingField);
        try testing.expectEqualStrings("wal_read_error", failed.text("reason") orelse return error.MissingField);
        try testing.expectEqualStrings("catch_up_failed", failed.text("message") orelse return error.MissingMessage);
    }
}

// ============================================================================
// Phase 5: index soft quiescing
// ============================================================================

test "soft draining refuses creates and client repeats on a live connection" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const slot = installedSlot(&fx);
    const pool = fx.frame.pool.?;
    const session_id = try createSession(&fx, deadline, "live");
    const tail_before = fx.logic.logs[0].status.tail;
    const sessions_before = fx.set.sessions.count();

    fx.frame.soft_draining = true;

    // A create is refused with the repeatable protocol code, not a close.
    try sendOp(&fx, .create, .{ .create = .{
        .correlation_id = 21,
        .compensator = "marker",
        .payload = "new",
    } });
    driveIndex(&fx, deadline);
    const create_answer = try readOp(&fx, deadline);
    try testing.expectEqual(client_protocol.Op.commit_create, create_answer.op);
    try testing.expectEqual(client_protocol.Code.not_accepting, create_answer.code.?);
    try testing.expectEqual(@as(u64, 21), create_answer.correlation_id);
    try testing.expect(pool.at(slot).?.live);
    try testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);
    try testing.expectEqual(sessions_before, fx.set.sessions.count());

    // A client repeat is refused too, even before the argument checks.
    try sendOp(&fx, .repeat, .{ .repeat = .{ .session_id = session_id, .timeout_secs = 0 } });
    driveIndex(&fx, deadline);
    const repeat_answer = try readOp(&fx, deadline);
    try testing.expectEqual(client_protocol.Op.commit_repeat, repeat_answer.op);
    try testing.expectEqual(client_protocol.Code.not_accepting, repeat_answer.code.?);
    try testing.expect(pool.at(slot).?.live);
    try testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);
    try testing.expect(fx.set.sessions.get(session_id) != null);
    try testing.expectEqual(@as(usize, 0), fx.set.replay_queue.count());

    // The same live connection still serves an existing session's operation.
    try sendOp(&fx, .append, .{ .append = .{ .session_id = session_id, .payload = "more" } });
    driveIndex(&fx, deadline);
    const append_answer = try readOp(&fx, deadline);
    try testing.expectEqual(client_protocol.Op.commit_append, append_answer.op);
    try testing.expectEqual(@as(?client_protocol.Code, null), append_answer.code);
    try testing.expect(pool.at(slot).?.live);
}

test "soft draining allows existing session operations and control frames" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try fx.install(1, null);
    const slot = installedSlot(&fx);
    const pool = fx.frame.pool.?;
    const keep_id = try createSession(&fx, deadline, "keep");
    const close_id = try createSession(&fx, deadline, "close");

    fx.frame.soft_draining = true;

    try sendOp(&fx, .append, .{ .append = .{ .session_id = keep_id, .payload = "add" } });
    driveIndex(&fx, deadline);
    const append_answer = try readOp(&fx, deadline);
    try testing.expectEqual(client_protocol.Op.commit_append, append_answer.op);
    try testing.expectEqual(@as(?client_protocol.Code, null), append_answer.code);

    try sendOp(&fx, .overwrite, .{ .overwrite = .{ .session_id = keep_id, .payload = "new" } });
    driveIndex(&fx, deadline);
    const overwrite_answer = try readOp(&fx, deadline);
    try testing.expectEqual(client_protocol.Op.commit_overwrite, overwrite_answer.op);
    try testing.expectEqual(@as(?client_protocol.Code, null), overwrite_answer.code);

    try sendOp(&fx, .pulse, .{ .pulse = .{ .session_id = keep_id } });
    driveIndex(&fx, deadline);
    const pulse_answer = try readOp(&fx, deadline);
    try testing.expectEqual(client_protocol.Op.commit_pulse, pulse_answer.op);
    try testing.expectEqual(@as(?client_protocol.Code, null), pulse_answer.code);

    try sendOp(&fx, .ping, .ping);
    driveIndex(&fx, deadline);
    const ping_answer = try readOp(&fx, deadline);
    try testing.expectEqual(client_protocol.Op.commit_ping, ping_answer.op);

    try sendOp(&fx, .busy, .{ .busy = .{ .cpu = 0.1, .io = 0.2, .mem = 0.3 } });
    driveIndex(&fx, deadline);
    try testing.expect(pool.at(slot).?.live);

    try sendOp(&fx, .close_session, .{ .close_session = .{ .session_id = close_id } });
    driveIndex(&fx, deadline);
    const close_answer = try readOp(&fx, deadline);
    try testing.expectEqual(client_protocol.Op.commit_close, close_answer.op);
    try testing.expectEqual(@as(?client_protocol.Code, null), close_answer.code);
    try testing.expect(fx.set.sessions.get(close_id) == null);

    try sendOp(&fx, .close_conn, .close_conn);
    driveIndex(&fx, deadline);
    try testing.expect(!pool.at(slot).?.live);
    // Closing the connection is not refused; its owner session is repeated
    // internally so the outcome reaches the log even under the soft drain.
    try testing.expect(fx.set.sessions.get(keep_id) == null);
    try testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
}

test "a soft-draining compensation tick plans no record and sends no request" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    try queueSession(&fx, "marker", 77, 1);
    const tail_before = fx.logic.logs[0].status.tail;
    const free_before = fx.ctrl.cross_slots.freeCount();
    const pending_before = fx.frame.pool.?.pending_len;
    const queue_before = try testing.allocator.dupe(u8, (try fx.set.replay_queue.peek()).?);
    defer testing.allocator.free(queue_before);

    fx.frame.soft_draining = true;
    file.compensationTick(&fx.frame);

    try testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);
    try testing.expectEqual(free_before, fx.ctrl.cross_slots.freeCount());
    try testing.expectEqual(pending_before, fx.frame.pool.?.pending_len);
    try testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    try testing.expectEqualSlices(u8, queue_before, (try fx.set.replay_queue.peek()).?);

    // The same due head plans and requests once the soft drain is lifted, so
    // the suppression is the gate and not an empty queue.
    fx.frame.soft_draining = false;
    file.compensationTick(&fx.frame);
    try testing.expect(fx.logic.logs[0].status.tail > tail_before);
    try testing.expectEqual(@as(usize, 1), fx.frame.pool.?.pending_len);
}

test "soft draining starts no delivery while riding ones finish and pending stays" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.initWith(try file.testConfigLongAck(dir));
    defer fx.deinit();
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    const pool = fx.frame.pool.?;

    try fx.install(1, null);
    const ride_id = try createSession(&fx, deadline, "ride");
    const timeout_id = try createSession(&fx, deadline, "timeout");
    const pending_id = try createSession(&fx, deadline, "pending");

    try compensateQueued(&fx, ride_id, 1000);
    try compensateQueued(&fx, timeout_id, 3000);
    driveIndex(&fx, deadline);
    _ = try readDelivery(&fx, 0, deadline);
    _ = try readDelivery(&fx, 0, deadline);
    try testing.expectEqual(resources.Delivery.Stage.riding, pool.findDelivery(1000).?.stage);
    try testing.expectEqual(resources.Delivery.Stage.riding, pool.findDelivery(3000).?.stage);

    // One compensated session not yet picked up, and one pool attempt already
    // `.pending`, both present when the soft drain starts.
    try compensateQueued(&fx, pending_id, 2000);
    const pending = pool.addDelivery(2000) orelse return error.DeliveryListFull;
    try testing.expectEqual(resources.Delivery.Stage.pending, pending.stage);
    try testing.expectEqual(@as(usize, 1), fx.logic.compensated_len);

    const tail_before = fx.logic.logs[0].status.tail;
    fx.frame.soft_draining = true;
    file.drainClientConns(&fx.frame);

    // No new delivery starts and the driver's compensated mention is not taken.
    try testing.expectEqual(resources.Delivery.Stage.pending, pool.findDelivery(2000).?.stage);
    try testing.expectEqual(@as(usize, 1), fx.logic.compensated_len);
    try testing.expectEqual(@as(usize, 3), pool.delivery_len);
    try testing.expectEqual(tail_before, fx.logic.logs[0].status.tail);

    // A riding attempt completes under the soft drain.
    try sendAck(&fx, 1000, 0);
    driveIndex(&fx, deadline);
    try testing.expect(pool.findDelivery(1000) == null);
    try testing.expect(fx.set.sessions.get(1000) != null);

    // A riding attempt times out and its terminal repeat is still recorded, so
    // the outcome of the started attempt reaches the log.
    const timed_out = pool.findDelivery(3000) orelse return error.MissingDelivery;
    timed_out.ack_due_ns = 1;
    timed_out.retransmits = @intCast(fx.cfg.compensation_max_retransmits);
    file.drainClientConns(&fx.frame);
    try testing.expectEqual(resources.Delivery.Stage.failed, pool.findDelivery(3000).?.stage);
    file.drainClientConns(&fx.frame);
    try testing.expect(pool.findDelivery(3000) == null);
    try testing.expect(fx.set.sessions.get(3000) == null);
    try testing.expectEqual(@as(usize, 1), fx.set.replay_queue.count());
    const blob = (try fx.set.replay_queue.peek()).?;
    try testing.expectEqual(@as(u32, 1), try replay_queue.retryCountOf(blob));

    // The pending attempt is still untouched and the compensated mention is
    // still unpicked, so both survive the drain.
    try testing.expectEqual(resources.Delivery.Stage.pending, pool.findDelivery(2000).?.stage);
    try testing.expectEqual(@as(usize, 1), fx.logic.compensated_len);
    try testing.expect(fx.set.sessions.get(2000) != null);
}

test "soft drain withholds the report until riding, snapshot and WAL tails settle" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const pool = fx.frame.pool.?;
    fx.frame.soft_draining = true;

    // An open session withholds the report.
    fx.set.state = 1;
    _ = try fx.ctrl.applyIndexOp(&fx.set, .{
        .create = .{ .compensator = "marker", .payload = "open" },
    });
    try testing.expect(!file.softDrainReady(&fx.frame));
    try testing.expect(!file.finishSoftDrain(&fx.frame));
    _ = try fx.ctrl.applyIndexOp(&fx.set, .{ .close = .{ .session_id = 1 } });
    try testing.expect(file.softDrainReady(&fx.frame));

    // A riding delivery withholds the report.
    const delivery = pool.addDelivery(999) orelse return error.DeliveryListFull;
    delivery.stage = .riding;
    try testing.expect(!file.softDrainReady(&fx.frame));
    try testing.expect(!file.finishSoftDrain(&fx.frame));
    pool.removeDelivery(pool.deliveryIndexOf(999) orelse return error.MissingDelivery);

    // An active snapshot procedure withholds the report until its terminal
    // reply clears it.
    const k = try fx.ctrl.snapshot_slots.acquire();
    const job = try fx.ctrl.mintSnapshotJob(0, 0, 0x77, k, fx.frame.ring_idx);
    fx.frame.snap.procedure = job;
    try testing.expect(!file.softDrainReady(&fx.frame));
    try testing.expect(!file.finishSoftDrain(&fx.frame));
    fx.frame.snap.procedure = null;
    file.dropTestJob(&fx.ctrl, job);

    // An unflushed WAL tail on this index's own writer withholds the report.
    const writer = try openPairWriter(&fx.ctrl, 0, 0, 0x6000);
    var op: [494]u8 = undefined;
    @memset(&op, 0x66);
    try writer.write(0x6001, 0x6000, &op);
    try writer.write(0x6002, 0x6001, &op);
    file.pumpWalFlush(&fx.frame, writer);
    try testing.expect(writer.flush_in_flight);
    try testing.expect(!file.softDrainReady(&fx.frame));
    try testing.expect(!file.finishSoftDrain(&fx.frame));
    try testing.expect(!fx.ctrl.init_ring.ring.checkCQNotEmpty());

    // Once the tail flush completes, the report goes out.
    file.drainWriterQuiet(&fx.frame, writer);
    try testing.expect(writer.isQuiet());
    try testing.expect(file.softDrainReady(&fx.frame));
    try testing.expect(file.finishSoftDrain(&fx.frame));
    const cqe = file.cqeBefore(&fx.ctrl.init_ring.ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ShutdownDoneCqeTimeout;
    try testing.expectEqual(messages.ShutdownDoneIdx, cqe.taskIdx());
    try testing.expectEqual(@as(i32, 1), cqe.res);
}

test "index soft reportDone does not precede the snapshot procedure's terminal reply" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: file.DemandFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    // A started procedure holds its snapshot slot and the index frame tracks it
    // until the elephant's terminal `SnapshotDone` reply is consumed.
    const k = try fx.ctrl.snapshot_slots.acquire();
    const job = try fx.ctrl.mintSnapshotJob(0, 0, 0x88, k, fx.frame.ring_idx);
    fx.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
    fx.frame.snap.procedure = job;

    try fx.demand(messages.SoftShutdownMsgResult);
    try testing.expect(fx.frame.soft_draining);
    try testing.expect(!file.softDrainReady(&fx.frame));
    try testing.expect(!file.finishSoftDrain(&fx.frame));
    try testing.expect(fx.ctrl.init_ring.ring.popCQE() == null);

    // The terminal elephant releases the pool slot before replying; the index
    // still withholds its report because the procedure has not seen the reply.
    fx.ctrl.snapshot_slots.at(k).status = .idle;
    fx.ctrl.snapshot_slots.release(k);
    try testing.expect(!file.softDrainReady(&fx.frame));
    try testing.expect(!file.finishSoftDrain(&fx.frame));
    try testing.expect(fx.ctrl.init_ring.ring.popCQE() == null);

    // The elephant's terminal reply arrives as an ordinary cross-task message.
    const slot_idx = try fx.ctrl.cross_slots.acquire();
    fx.ctrl.cross_slots.at(slot_idx).* = .{ .SnapshotDone = .{} };
    try fx.ctrl.rings[0].ring.pushMsgRingFd(
        fx.ctrl.rings[1].ring.fd,
        messages.CrossTaskMessageIdx,
        slot_idx,
        .{},
    );
    const reply = file.cqeBefore(&fx.ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.TerminalReplyCqeTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, reply.taskIdx());
    try testing.expect(!file.softDrainReady(&fx.frame));
    file.stepCQE(&fx.frame, reply);
    try testing.expect(fx.frame.snap.procedure == null);
    fx.ctrl.releaseSnapshotJob(job);

    // Only after the terminal reply does the soft report go out.
    try testing.expect(file.softDrainReady(&fx.frame));
    try testing.expect(file.finishSoftDrain(&fx.frame));
    const done = file.cqeBefore(&fx.ctrl.init_ring.ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ShutdownDoneCqeTimeout;
    try testing.expectEqual(messages.ShutdownDoneIdx, done.taskIdx());
    try testing.expectEqual(@as(i32, 1), done.res);
}

test "the shutdown tail flush skips other indices, blocked and faulted writers" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const writer = try openPairWriter(&fx.ctrl, 0, 0, 0x6100);
    var op: [494]u8 = undefined;
    @memset(&op, 0x61);

    try writer.write(0x6101, 0x6100, &op);
    try writer.write(0x6102, 0x6101, &op);
    file.pumpWalFlush(&fx.frame, writer);
    try testing.expect(writer.flush_in_flight);

    // A writer owned by another index is never touched by this index's flush.
    writer.index_idx = 1;
    file.flushOwnWalTails(&fx.frame);
    try testing.expect(writer.flush_in_flight);
    writer.index_idx = 0;

    // The reporting index's own tail drains within the bound.
    file.flushOwnWalTails(&fx.frame);
    try testing.expect(writer.isQuiet());
    try testing.expectEqual(@as(u64, 1), writer.flushed_upto);

    // A parked flush whose submission is blocked by a full slot table is
    // skipped immediately instead of hanging the stop.
    try writer.write(0x6103, 0x6102, &op);
    try writer.write(0x6104, 0x6103, &op);
    const cap: usize = @intCast(fx.frame.ring.slots.capacity);
    const taken = try testing.allocator.alloc(u64, cap);
    defer testing.allocator.free(taken);
    for (taken) |*slot| slot.* = try fx.frame.ring.slots.add(.idle);
    file.pumpWalFlush(&fx.frame, writer);
    try testing.expect(writer.flush_pending and !writer.flush_in_flight);
    file.flushOwnWalTails(&fx.frame);
    try testing.expect(writer.flush_pending);
    for (taken) |slot| fx.frame.ring.slots.del(slot);

    // Freeing the slots lets the bounded flush retry and finish the tail.
    file.flushOwnWalTails(&fx.frame);
    try testing.expect(writer.isQuiet());
    try testing.expectEqual(@as(u64, 2), writer.flushed_upto);

    // A faulted writer is skipped too.
    writer.faulted = true;
    writer.flush_pending = true;
    file.flushOwnWalTails(&fx.frame);
    try testing.expect(writer.flush_pending);
    writer.flush_pending = false;
    writer.faulted = false;
}

test "shutdown partial tail flush writes the current tail in shmem" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const tag: u128 = 0x6200;
    const writer = try openPairWriter(&fx.ctrl, 0, 0, tag);
    var op: [130]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 19 +% 7);
    try writer.write(tag + 1, tag, &op);

    try testing.expectEqual(@as(u64, 0), writer.current);
    try testing.expectEqual(@as(u64, 0), writer.flushed_upto);
    try testing.expect(writer.cursor > 0 and writer.cursor < writer.lba);
    const expected = try testing.allocator.dupe(u8, writer.bufferData(0)[0..@as(usize, writer.cursor)]);
    defer testing.allocator.free(expected);
    const writer_state = TailFlushWriterState.capture(writer);

    file.flushOwnWalTails(&fx.frame);
    try writer_state.expectUnchanged(writer);
    try expectFileBytes(writer.path.?, expected);
}

test "shutdown partial tail flush truncates a shorter new tail at the current offset" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const tag: u128 = 0x6300;
    const writer = try openPairWriter(&fx.ctrl, 0, 0, tag);
    var full: [494]u8 = @splat(0x63);
    try writer.write(tag + 1, tag, &full);
    try writer.write(tag + 2, tag + 1, &full);
    try testing.expectEqual(@as(u64, 1), writer.current);
    try testing.expectEqual(@as(u32, 0), writer.cursor);

    file.pumpWalFlush(&fx.frame, writer);
    try testing.expect(writer.flush_in_flight);
    file.drainWriterQuiet(&fx.frame, writer);
    try testing.expect(writer.isQuiet());
    try testing.expectEqual(@as(u64, 1), writer.flushed_upto);

    const prefix = try readFileBytes(testing.allocator, writer.path.?);
    defer testing.allocator.free(prefix);
    const base: u64 = writer.current * @as(u64, writer.lba);
    try testing.expectEqual(@as(usize, @intCast(base)), prefix.len);

    var tail_op: [51]u8 = @splat(0x64);
    try writer.write(tag + 3, tag + 2, &tail_op);
    try testing.expectEqual(@as(u64, 1), writer.current);
    try testing.expect(writer.cursor > 0 and writer.cursor < writer.lba);
    const expected = try testing.allocator.dupe(u8, writer.bufferData(writer.current)[0..@as(usize, writer.cursor)]);
    defer testing.allocator.free(expected);

    // An older, longer suffix the shutdown tail write must shorten.
    const old_suffix: [512]u8 = @splat(0xCC);
    try writeFileBytesAt(writer.path.?, base, &old_suffix);
    const before = try readFileBytes(testing.allocator, writer.path.?);
    defer testing.allocator.free(before);
    try testing.expectEqual(@as(usize, @intCast(base + old_suffix.len)), before.len);

    const writer_state = TailFlushWriterState.capture(writer);
    file.flushOwnWalTailsUntil(&fx.frame, zigring.monotonicNs() + 5 * std.time.ns_per_s);
    try writer_state.expectUnchanged(writer);

    const bytes = try readFileBytes(testing.allocator, writer.path.?);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, @intCast(base + writer.cursor)), bytes.len);
    try testing.expectEqualSlices(u8, prefix, bytes[0..@intCast(base)]);
    try testing.expectEqualSlices(u8, expected, bytes[@intCast(base)..]);
}

test "shutdown partial tail flush skips faulted, closed, gapped and budget-expired writers" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const tag: u128 = 0x6400;
    const writer = try openPairWriter(&fx.ctrl, 0, 0, tag);
    var op: [90]u8 = @splat(0x64);
    try writer.write(tag + 1, tag, &op);
    try testing.expect(writer.cursor > 0);
    try testing.expectEqual(writer.current, writer.flushed_upto);
    const path = writer.path.?;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // A faulted writer is not written.
    writer.faulted = true;
    var writer_state = TailFlushWriterState.capture(writer);
    file.flushOwnWalTailsUntil(&fx.frame, deadline);
    try writer_state.expectUnchanged(writer);
    try expectFileBytes(path, &.{});
    writer.faulted = false;

    // A closed writer is not written.
    writer.closed = true;
    writer_state = TailFlushWriterState.capture(writer);
    file.flushOwnWalTailsUntil(&fx.frame, deadline);
    try writer_state.expectUnchanged(writer);
    try expectFileBytes(path, &.{});
    writer.closed = false;

    // A writer whose full-buffer frontier is behind the current buffer is not
    // written: the tail would leave a gap in the file.
    writer.flushed_upto = writer.current + 1;
    writer_state = TailFlushWriterState.capture(writer);
    file.flushOwnWalTailsUntil(&fx.frame, deadline);
    try writer_state.expectUnchanged(writer);
    try expectFileBytes(path, &.{});
    writer.flushed_upto = writer.current;

    // An expired shared budget skips the writer too.
    writer_state = TailFlushWriterState.capture(writer);
    file.flushOwnWalTailsUntil(&fx.frame, 0);
    try writer_state.expectUnchanged(writer);
    try expectFileBytes(path, &.{});

    // With the budget restored the same tail lands unchanged.
    writer_state = TailFlushWriterState.capture(writer);
    file.flushOwnWalTailsUntil(&fx.frame, deadline);
    try writer_state.expectUnchanged(writer);
    const expected = try testing.allocator.dupe(u8, writer.bufferData(0)[0..@as(usize, writer.cursor)]);
    defer testing.allocator.free(expected);
    try expectFileBytes(path, expected);
}

test "shutdown partial tail flush is skipped entirely in pmem" {
    const testing = std.testing;

    var f: StartupPmem = undefined;
    try f.init(1);
    defer f.deinit();
    try f.ctrl.initRing(1, 1);
    defer f.ctrl.rings[1].deinit();

    const logger = try f.ctrl.getLogger(1);
    defer file.dropTestLogger(&f.ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try f.ctrl.initIndexState(&sets[0]);
    defer f.ctrl.deinitIndexState(&sets[0]);

    var frame = file.testFrame(&f.ctrl, 1, logger, &sets);
    try testing.expectEqual(wal.Mode.pmem, f.ctrl.wal_mode);

    const tag: u128 = 0x6500;
    const writer = try openPairWriter(&f.ctrl, 0, 0, tag);
    var op: [96]u8 = @splat(0x65);
    try writer.write(tag + 1, tag, &op);
    try testing.expect(writer.cursor > 0);
    try testing.expectEqual(writer.current, writer.flushed_upto);

    const writer_state = TailFlushWriterState.capture(writer);
    file.flushOwnWalTailsUntil(&frame, zigring.monotonicNs() + 5 * std.time.ns_per_s);
    try writer_state.expectUnchanged(writer);
    try expectFileBytes(writer.path.?, &.{});
}

test "shutdown tail flush includes an active window's new writer in both phases" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const old_tag: u128 = 0x6600;
    const old = try openPairWriter(&fx.ctrl, 0, 0, old_tag);
    const k = try fx.ctrl.snapshot_slots.acquire();
    const new_tag: u128 = 0x6610;
    const new = try adoptWindowWriter(&fx.ctrl, 0, 0, k, new_tag, new_tag);
    fx.frame.snap.window = .{ .new = new, .old = old, .allocator = fx.ctrl.allocator };
    defer {
        file.dropWindow(&fx.frame);
        fx.ctrl.snapshot_slots.release(k);
    }

    var old_op: [80]u8 = @splat(0x66);
    try old.write(old_tag + 1, old_tag, &old_op);
    try testing.expect(old.cursor > 0);
    try testing.expectEqual(old.current, old.flushed_upto);

    // The new writer has a full buffer in flight and a partial tail behind it:
    // phase 1 must complete the full-buffer flush and phase 2 the tail.
    var full: [494]u8 = @splat(0x67);
    try new.write(new_tag + 1, new_tag, &full);
    try new.write(new_tag + 2, new_tag + 1, &full);
    var new_tail: [61]u8 = @splat(0x68);
    try new.write(new_tag + 3, new_tag + 2, &new_tail);
    try testing.expectEqual(@as(u64, 1), new.current);
    try testing.expect(new.cursor > 0 and new.cursor < new.lba);
    file.pumpWalFlush(&fx.frame, new);
    try testing.expect(new.flush_in_flight);
    try testing.expectEqual(@as(u64, 0), new.flushed_upto);

    const old_expected = try testing.allocator.dupe(u8, old.bufferData(0)[0..@as(usize, old.cursor)]);
    defer testing.allocator.free(old_expected);
    const full_expected = try testing.allocator.dupe(u8, new.bufferData(0));
    defer testing.allocator.free(full_expected);
    const new_expected = try testing.allocator.dupe(u8, new.bufferData(new.current)[0..@as(usize, new.cursor)]);
    defer testing.allocator.free(new_expected);

    file.flushOwnWalTailsUntil(&fx.frame, zigring.monotonicNs() + 5 * std.time.ns_per_s);

    // Phase 1 drained the new writer's full buffer; phase 2 wrote both tails.
    try testing.expect(new.isQuiet());
    try testing.expectEqual(@as(u64, 1), new.flushed_upto);
    try testing.expectEqual(@as(u64, 1), new.current);
    try expectFileBytes(old.path.?, old_expected);

    const new_bytes = try readFileBytes(testing.allocator, new.path.?);
    defer testing.allocator.free(new_bytes);
    const base: usize = @intCast(new.lba);
    try testing.expectEqual(base + new_expected.len, new_bytes.len);
    try testing.expectEqualSlices(u8, full_expected, new_bytes[0..base]);
    try testing.expectEqualSlices(u8, new_expected, new_bytes[base..]);
}

test "shutdown tail I/O errors are logged and do not abort shutdown or advance writer state" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const tag: u128 = 0x6700;
    const writer = try openPairWriter(&fx.ctrl, 0, 0, tag);
    var op: [73]u8 = @splat(0x69);
    try writer.write(tag + 1, tag, &op);
    try testing.expect(writer.cursor > 0);
    try testing.expectEqual(writer.current, writer.flushed_upto);
    const writer_state = TailFlushWriterState.capture(writer);

    const stages = [_]resources.TailIoStage{ .open, .write, .truncate, .sync };
    for (stages) |stage| {
        fx.ctrl.test_fail_tail_io = stage;
        var capture = try StartupLogCapture.begin();
        defer capture.cancel();

        file.flushOwnWalTailsUntil(&fx.frame, zigring.monotonicNs() + 5 * std.time.ns_per_s);
        fx.ctrl.test_fail_tail_io = .none;
        const text = try capture.finish();
        defer testing.allocator.free(text);

        try writer_state.expectUnchanged(writer);

        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        var failures: usize = 0;
        for (records) |*record| {
            const message = record.text("message") orelse continue;
            if (!std.mem.eql(u8, message, "wal tail flush failed")) continue;
            failures += 1;
            try testing.expect(record.text("err") != null);
            try testing.expectEqual(@as(?u64, 0), record.number("index_idx"));
        }
        try testing.expectEqual(@as(usize, 1), failures);
    }

    // An error during shutdown still lets the hard stop tear down and report.
    fx.ctrl.test_fail_tail_io = .write;
    file.finishHardStop(&fx.frame);
    fx.ctrl.test_fail_tail_io = .none;
    try writer_state.expectUnchanged(writer);

    const done = file.cqeBefore(&fx.ctrl.init_ring.ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ShutdownDoneCqeTimeout;
    try testing.expectEqual(messages.ShutdownDoneIdx, done.taskIdx());
    try testing.expectEqual(@as(i32, 1), done.res);
}

test "shutdown full-buffer phase still drains under an expired tail budget" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: ClientFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();

    const tag: u128 = 0x6800;
    const writer = try openPairWriter(&fx.ctrl, 0, 0, tag);
    var full: [494]u8 = @splat(0x6A);
    try writer.write(tag + 1, tag, &full);
    try writer.write(tag + 2, tag + 1, &full);
    var tail_op: [47]u8 = @splat(0x6B);
    try writer.write(tag + 3, tag + 2, &tail_op);
    try testing.expectEqual(@as(u64, 1), writer.current);
    try testing.expect(writer.flushed_upto == 0 and writer.cursor > 0);

    file.pumpWalFlush(&fx.frame, writer);
    try testing.expect(writer.flush_in_flight);
    const wait_deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (!fx.frame.ring.ring.checkCQNotEmpty()) {
        if (zigring.monotonicNs() >= wait_deadline) return error.FlushCqeTimeout;
        std.atomic.spinLoopHint();
    }

    // The full-buffer completion is ready, so the unchanged first phase drains
    // it even though the shared tail budget is already expired; the tail phase
    // then skips without moving writer state.
    const writer_state = TailFlushWriterState.capture(writer);
    file.flushOwnWalTailsUntil(&fx.frame, 0);
    try testing.expect(writer.isQuiet());
    try testing.expectEqual(@as(u64, 1), writer.flushed_upto);
    try testing.expectEqual(writer_state.current, writer.current);
    try testing.expectEqual(writer_state.cursor, writer.cursor);
    // The full-buffer phase advances the frontier to the state its buffer
    // closed at; the skipped tail phase moves no writer field beyond that.
    try testing.expectEqual(@as(u128, tag + 2), writer.flushed_state);
    try testing.expectEqual(writer_state.head, writer.head);

    const full_expected = try testing.allocator.dupe(u8, writer.bufferData(0));
    defer testing.allocator.free(full_expected);
    try expectFileBytes(writer.path.?, full_expected);

    // With a live budget the same writer's tail follows.
    const tail_expected = try testing.allocator.dupe(u8, writer.bufferData(1)[0..@as(usize, writer.cursor)]);
    defer testing.allocator.free(tail_expected);
    file.flushOwnWalTailsUntil(&fx.frame, zigring.monotonicNs() + 5 * std.time.ns_per_s);
    const bytes = try readFileBytes(testing.allocator, writer.path.?);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(full_expected.len + tail_expected.len, bytes.len);
    try testing.expectEqualSlices(u8, full_expected, bytes[0..full_expected.len]);
    try testing.expectEqualSlices(u8, tail_expected, bytes[full_expected.len..]);
}

test "shmem tail lifecycle: shutdown, battery loss, aligned overwrite, truncation and idempotent restarts" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x10000;
    const lba: usize = 1024;
    const lba_u32: u32 = @intCast(lba);
    const pair = wal.areaIndex(host, index, 1);

    var first_tail: ?[]u8 = null;
    defer if (first_tail) |bytes| allocator.free(bytes);
    var saved_header: wal.BufferHeader = undefined;
    var saved_slot_data: ?[]u8 = null;
    defer if (saved_slot_data) |bytes| allocator.free(bytes);
    var saved_file: ?[]u8 = null;
    defer if (saved_file) |bytes| allocator.free(bytes);

    // Run 1: write a partial tail and shut down through the tail flush. The
    // tmpfs battery is discarded with the fixture's controller teardown.
    {
        var fx: file.DemandFixture = .{};
        try fx.init(dir);
        defer fx.deinit();

        const writer = try openPairWriter(&fx.ctrl, host, index, tag);
        var op: [110]u8 = undefined;
        for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% 5);
        try writer.write(tag + 1, tag, &op);
        try testing.expectEqual(@as(u64, 0), writer.current);
        try testing.expect(writer.cursor > 0 and writer.cursor < lba);
        first_tail = try allocator.dupe(u8, writer.bufferData(0)[0..@as(usize, writer.cursor)]);

        const writer_state = TailFlushWriterState.capture(writer);
        file.flushOwnWalTailsUntil(&fx.frame, zigring.monotonicNs() + 5 * std.time.ns_per_s);
        try writer_state.expectUnchanged(writer);
        const bytes = try readFileBytes(allocator, writer.path.?);
        defer allocator.free(bytes);
        try testing.expectEqual(first_tail.?.len, bytes.len);
        try testing.expectEqualSlices(u8, first_tail.?, bytes);
        fx.ctrl.closeWalWrite(pair, writer);
    }

    // Run 2: a fresh battery restores the file tail, the writer fills the
    // buffer and the normal aligned flush overwrites the tail with the whole
    // buffer. A later shorter tail truncates the stale longer suffix.
    {
        var fx: file.DemandFixture = .{};
        try fx.init(dir);
        defer fx.deinit();

        const writer = try fx.ctrl.walOpenWrite(host, index, tag);
        try testing.expectEqual(@as(u64, 0), writer.current);
        try testing.expectEqual(@as(u32, @intCast(first_tail.?.len)), writer.cursor);
        try testing.expectEqual(@as(u128, tag + 1), writer.head);

        const remaining = lba - first_tail.?.len;
        var fill_len = remaining;
        while (wal.framedLen(fill_len) > remaining) fill_len -= 1;
        try testing.expectEqual(remaining, wal.framedLen(fill_len));
        const fill_op = try allocator.alloc(u8, fill_len);
        defer allocator.free(fill_op);
        for (fill_op, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 11);
        try writer.write(tag + 2, tag + 1, fill_op);
        try testing.expectEqual(@as(u64, 1), writer.current);
        try testing.expectEqual(@as(u32, 0), writer.cursor);

        const full_expected = try allocator.dupe(u8, writer.bufferData(0));
        defer allocator.free(full_expected);

        file.pumpWalFlush(&fx.frame, writer);
        try testing.expect(writer.flush_in_flight);
        file.drainWriterQuiet(&fx.frame, writer);
        try testing.expect(writer.isQuiet());
        try testing.expectEqual(@as(u64, 1), writer.flushed_upto);
        const after_flush = try readFileBytes(allocator, writer.path.?);
        defer allocator.free(after_flush);
        try testing.expectEqual(lba, after_flush.len);
        try testing.expectEqualSlices(u8, full_expected, after_flush);

        var short_op: [50]u8 = undefined;
        for (&short_op, 0..) |*byte, i| byte.* = @truncate(i *% 19 +% 3);
        try writer.write(tag + 3, tag + 2, &short_op);
        try testing.expectEqual(@as(u64, 1), writer.current);
        try testing.expect(writer.cursor > 0 and writer.cursor < lba);
        const short_expected = try allocator.dupe(
            u8,
            writer.bufferData(1)[0..@as(usize, writer.cursor)],
        );
        defer allocator.free(short_expected);

        // Seed a longer stale suffix the shutdown writes must shorten.
        var stale_suffix: [400]u8 = @splat(0xCC);
        try writeFileBytesAt(writer.path.?, @as(u64, lba), &stale_suffix);

        file.flushOwnWalTailsUntil(&fx.frame, zigring.monotonicNs() + 5 * std.time.ns_per_s);
        const after_tail = try readFileBytes(allocator, writer.path.?);
        saved_file = try allocator.dupe(u8, after_tail);
        defer allocator.free(after_tail);
        try testing.expectEqual(lba + short_expected.len, after_tail.len);
        try testing.expectEqualSlices(u8, full_expected, after_tail[0..lba]);
        try testing.expectEqualSlices(u8, short_expected, after_tail[lba..]);

        const area = wal.Area.init(try fx.ctrl.walArea(pair), fx.cfg.wal.buffers(), lba_u32);
        const slot = wal.bufferIdx(1, fx.cfg.wal.buffers());
        saved_header = area.headers[slot];
        saved_slot_data = try allocator.dupe(u8, area.data[slot * lba ..][0..lba]);
        fx.ctrl.closeWalWrite(pair, writer);
    }

    // Run 3: with the battery discarded again, the file tail is recovered and
    // the battery/file are exactly what run 2 left; the records still replay.
    {
        var fx: file.DemandFixture = .{};
        try fx.init(dir);
        defer fx.deinit();

        const writer = try fx.ctrl.walOpenWrite(host, index, tag);
        try testing.expectEqual(@as(u64, 1), writer.current);
        try testing.expectEqual(@as(u64, 1), writer.flushed_upto);
        try testing.expectEqual(@as(u128, tag + 3), writer.head);
        const area = wal.Area.init(try fx.ctrl.walArea(pair), fx.cfg.wal.buffers(), lba_u32);
        const slot = wal.bufferIdx(1, fx.cfg.wal.buffers());
        try testing.expectEqual(saved_header, area.headers[slot]);
        try testing.expectEqualSlices(u8, saved_slot_data.?, area.data[slot * lba ..][0..lba]);
        const bytes = try readFileBytes(allocator, writer.path.?);
        defer allocator.free(bytes);
        try testing.expectEqualSlices(u8, saved_file.?, bytes);
        fx.ctrl.closeWalWrite(pair, writer);

        const dir_path = try fx.ctrl.indexDirPath(index);
        defer allocator.free(dir_path);
        const path = try wal.walPath(allocator, dir_path, host, index, tag);
        defer allocator.free(path);
        const reader = try fx.ctrl.walOpenReadStartup(host, index, tag, path);
        defer fx.ctrl.walCloseRead(reader);
        var states = try collectWalStates(allocator, reader);
        defer states.deinit(allocator);
        try testing.expectEqual(@as(usize, 3), states.items.len);
        try testing.expectEqual(@as(u128, tag + 1), states.items[0]);
        try testing.expectEqual(@as(u128, tag + 2), states.items[1]);
        try testing.expectEqual(@as(u128, tag + 3), states.items[2]);
        try testing.expectEqual(saved_header, area.headers[slot]);
        try testing.expectEqualSlices(u8, saved_slot_data.?, area.data[slot * lba ..][0..lba]);
        const after_reader = try readFileBytes(allocator, path);
        defer allocator.free(after_reader);
        try testing.expectEqualSlices(u8, saved_file.?, after_reader);
    }

    // Run 4: a second restart with no writes changes nothing.
    {
        var fx: file.DemandFixture = .{};
        try fx.init(dir);
        defer fx.deinit();

        const writer = try fx.ctrl.walOpenWrite(host, index, tag);
        try testing.expectEqual(@as(u64, 1), writer.current);
        try testing.expectEqual(@as(u128, tag + 3), writer.head);
        const area = wal.Area.init(try fx.ctrl.walArea(pair), fx.cfg.wal.buffers(), lba_u32);
        const slot = wal.bufferIdx(1, fx.cfg.wal.buffers());
        try testing.expectEqual(saved_header, area.headers[slot]);
        try testing.expectEqualSlices(u8, saved_slot_data.?, area.data[slot * lba ..][0..lba]);
        const bytes = try readFileBytes(allocator, writer.path.?);
        defer allocator.free(bytes);
        try testing.expectEqualSlices(u8, saved_file.?, bytes);
        fx.ctrl.closeWalWrite(pair, writer);
    }
}

test "soft drain flushes the shmem partial tail and reports done" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: file.DemandFixture = .{};
    try fx.init(dir);
    defer fx.deinit();

    const tag: u128 = 0x11000;
    const writer = try openPairWriter(&fx.ctrl, 0, 0, tag);
    var op: [80]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 11 +% 9);
    try writer.write(tag + 1, tag, &op);
    try testing.expect(writer.cursor > 0 and writer.cursor < writer.lba);
    const expected = try testing.allocator.dupe(u8, writer.bufferData(0)[0..@as(usize, writer.cursor)]);
    defer testing.allocator.free(expected);
    const writer_state = TailFlushWriterState.capture(writer);

    fx.frame.soft_draining = true;
    try testing.expect(file.softDrainReady(&fx.frame));
    try testing.expect(file.finishSoftDrain(&fx.frame));

    try writer_state.expectUnchanged(writer);
    try expectFileBytes(writer.path.?, expected);
    const done = file.cqeBefore(&fx.ctrl.init_ring.ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ShutdownDoneCqeTimeout;
    try testing.expectEqual(messages.ShutdownDoneIdx, done.taskIdx());
    try testing.expectEqual(@as(i32, 1), done.res);

    fx.ctrl.closeWalWrite(0, writer);
}

test "hard stop with an open snapshot window flushes pair and adopted window.new tails" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: file.DemandFixture = .{};
    try fx.init(dir);
    defer fx.deinit();

    const old_tag: u128 = 0x12000;
    const new_tag: u128 = 0x12010;
    const k = try fx.ctrl.snapshot_slots.acquire();
    const old = try openPairWriter(&fx.ctrl, 0, 0, old_tag);
    const new = try adoptWindowWriter(&fx.ctrl, 0, 0, k, new_tag, new_tag);
    fx.frame.snap.window = .{ .new = new, .old = old, .allocator = fx.ctrl.allocator };
    defer {
        file.dropWindow(&fx.frame);
        fx.ctrl.snapshot_slots.release(k);
    }

    var old_op: [60]u8 = @splat(0x31);
    try old.write(old_tag + 1, old_tag, &old_op);
    var new_op: [70]u8 = @splat(0x32);
    try new.write(new_tag + 1, new_tag, &new_op);
    const old_expected = try testing.allocator.dupe(u8, old.bufferData(0)[0..@as(usize, old.cursor)]);
    defer testing.allocator.free(old_expected);
    const new_expected = try testing.allocator.dupe(u8, new.bufferData(0)[0..@as(usize, new.cursor)]);
    defer testing.allocator.free(new_expected);
    const old_state = TailFlushWriterState.capture(old);
    const new_state = TailFlushWriterState.capture(new);

    // The open snapshot window forbids a soft drain report, so the soft path
    // returns false and writes neither tail.
    fx.frame.soft_draining = true;
    try testing.expect(!file.softDrainReady(&fx.frame));
    try testing.expect(!file.finishSoftDrain(&fx.frame));
    try expectFileBytes(old.path.?, &.{});
    try expectFileBytes(new.path.?, &.{});

    // Hard stop reaches the same flush over the pair writer and the window's
    // adopted new writer, then reports done.
    file.finishHardStop(&fx.frame);
    try old_state.expectUnchanged(old);
    try new_state.expectUnchanged(new);
    try expectFileBytes(old.path.?, old_expected);
    try expectFileBytes(new.path.?, new_expected);
    const done = file.cqeBefore(&fx.ctrl.init_ring.ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ShutdownDoneCqeTimeout;
    try testing.expectEqual(messages.ShutdownDoneIdx, done.taskIdx());
    try testing.expectEqual(@as(i32, 1), done.res);
}

test "shutdown tail failures log each stage and leave writer and battery unchanged" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var fx: file.DemandFixture = .{};
    try fx.init(dir);
    defer fx.deinit();

    const tag: u128 = 0x13000;
    const writer = try openPairWriter(&fx.ctrl, 0, 0, tag);
    var op: [73]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 5 +% 17);
    try writer.write(tag + 1, tag, &op);
    try testing.expect(writer.cursor > 0);

    const pair = wal.areaIndex(0, 0, 1);
    const area_before = try testing.allocator.dupe(u8, try fx.ctrl.walArea(pair));
    defer testing.allocator.free(area_before);
    const writer_state = TailFlushWriterState.capture(writer);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    const stages = [_]resources.TailIoStage{ .open, .write, .truncate, .sync };
    for (stages) |stage| {
        fx.ctrl.test_fail_tail_io = stage;
        var capture = try StartupLogCapture.begin();
        defer capture.cancel();
        file.flushOwnWalTailsUntil(&fx.frame, deadline);
        fx.ctrl.test_fail_tail_io = .none;
        const text = try capture.finish();
        defer testing.allocator.free(text);

        try writer_state.expectUnchanged(writer);
        try testing.expectEqualSlices(u8, area_before, try fx.ctrl.walArea(pair));

        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        const expected_err = switch (stage) {
            .open => "TailOpen",
            .write => "TailWrite",
            .truncate => "TailTruncate",
            .sync => "TailSync",
            else => unreachable,
        };
        var failures: usize = 0;
        for (records) |*record| {
            const message = record.text("message") orelse continue;
            if (!std.mem.eql(u8, message, "wal tail flush failed")) continue;
            failures += 1;
            try expectLogTextEquals(record, "err", expected_err);
            try testing.expectEqual(@as(?u64, 0), record.number("index_idx"));
        }
        try testing.expectEqual(@as(usize, 1), failures);
    }

    // Expired shared budget: skipped and logged, still no state or battery
    // change.
    {
        var capture = try StartupLogCapture.begin();
        defer capture.cancel();
        file.flushOwnWalTailsUntil(&fx.frame, 0);
        const text = try capture.finish();
        defer testing.allocator.free(text);

        try writer_state.expectUnchanged(writer);
        try testing.expectEqualSlices(u8, area_before, try fx.ctrl.walArea(pair));

        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        var skips: usize = 0;
        for (records) |*record| {
            const message = record.text("message") orelse continue;
            if (!std.mem.eql(u8, message, "wal tail flush skipped")) continue;
            skips += 1;
            try expectLogTextEquals(record, "reason", "budget_expired");
        }
        try testing.expectEqual(@as(usize, 1), skips);
    }

    // Unavailable path: remove the WAL file behind the writer; the non-direct
    // open failure is logged, and nothing else moves.
    const unlinked = std.os.linux.errno(std.os.linux.unlink(writer.path.?));
    try testing.expectEqual(std.os.linux.E.SUCCESS, unlinked);
    {
        var capture = try StartupLogCapture.begin();
        defer capture.cancel();
        file.flushOwnWalTailsUntil(&fx.frame, deadline);
        const text = try capture.finish();
        defer testing.allocator.free(text);

        try writer_state.expectUnchanged(writer);
        try testing.expectEqualSlices(u8, area_before, try fx.ctrl.walArea(pair));

        const records = try parseStartupLogRecords(text);
        defer freeStartupLogRecords(records);
        var failures: usize = 0;
        for (records) |*record| {
            const message = record.text("message") orelse continue;
            if (!std.mem.eql(u8, message, "wal tail flush failed")) continue;
            failures += 1;
            try expectLogTextEquals(record, "err", "TailOpen");
        }
        try testing.expectEqual(@as(usize, 1), failures);
    }

    fx.ctrl.closeWalWrite(pair, writer);
}

test "pmem startup and shutdown never produce a partial tail" {
    const testing = std.testing;

    var f: StartupPmem = undefined;
    try f.init(1);
    defer f.deinit();
    try f.ctrl.initRing(1, 1);
    defer f.ctrl.rings[1].deinit();

    const logger = try f.ctrl.getLogger(1);
    defer file.dropTestLogger(&f.ctrl, logger);

    var sets = [_]state.IndexState{undefined};
    try f.ctrl.initIndexState(&sets[0]);
    defer f.ctrl.deinitIndexState(&sets[0]);

    var frame = file.testFrame(&f.ctrl, 1, logger, &sets);
    try testing.expectEqual(wal.Mode.pmem, f.ctrl.wal_mode);

    const tag: u128 = 0x14000;
    try f.ctrl.ensureIndexDir(0);
    const dir_path = try f.ctrl.indexDirPath(0);
    defer testing.allocator.free(dir_path);
    const path = try wal.walPath(testing.allocator, dir_path, 0, 0, tag);
    defer testing.allocator.free(path);
    const created_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .DIRECT = true }, 0o644);
    const created_errno = std.os.linux.errno(created_raw);
    if (created_errno != .SUCCESS) return std.posix.unexpectedErrno(created_errno);
    _ = std.os.linux.close(@intCast(created_raw));

    // A shmem-style file remainder from an earlier mode run: pmem must neither
    // overlay it nor treat it as data.
    var seed_op: [40]u8 = @splat(0x44);
    const seed_record = try wal.encodeRecord(testing.allocator, tag + 1, &seed_op);
    defer testing.allocator.free(seed_record);
    try writeFileBytes(path, seed_record);

    const writer = try f.ctrl.walOpenWrite(0, 0, tag);
    try testing.expectEqual(@as(u64, 0), writer.current);
    try testing.expectEqual(@as(u32, 0), writer.cursor);
    try testing.expectEqual(tag, writer.head);
    try expectFileBytes(path, seed_record);

    // Its own partial tail stays in the battery; no partial file tail appears
    // on the write or on the shutdown flush.
    var op: [60]u8 = @splat(0x45);
    try writer.write(tag + 1, tag, &op);
    try testing.expect(writer.cursor > 0 and writer.cursor < writer.lba);
    try expectFileBytes(path, seed_record);
    const writer_state = TailFlushWriterState.capture(writer);
    file.flushOwnWalTailsUntil(&frame, zigring.monotonicNs() + 5 * std.time.ns_per_s);
    try writer_state.expectUnchanged(writer);
    try expectFileBytes(path, seed_record);

    f.ctrl.closeWalWrite(0, writer);
}

test "soft draining suppresses snapshot procedures while chain and catch-up continue" {
    const testing = std.testing;

    // Snapshot ticker: a writer over the barrier would start a procedure, but
    // the soft drain suppresses both the tick and the late arm.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        defer testing.allocator.free(dir);

        var cfg = try file.testConfig(dir, 1, 1, .{
            .size_barrier = config.mib(1),
            .interval = config.seconds(3600),
            .slots = 2,
        });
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

        var frame = file.testFrame(&ctrl, 1, logger, &sets);
        const writer = try openPairWriter(&ctrl, 0, 0, 0x7000);
        writer.current = @intCast(@divFloor(config.mib(1).value(), @as(u64, writer.lba)) + 1);
        const free_slots = ctrl.snapshot_slots.freeCount();

        frame.soft_draining = true;
        frame.ring.tick_spec = .{ .sec = 0, .nsec = 0 };
        snapshot.armTicker(frame.host());
        try testing.expect(frame.ring.tick_spec.sec == 0 and frame.ring.tick_spec.nsec == 0);
        frame.snap.onTick(frame.host());
        try testing.expectEqual(@as(u32, 1), frame.snap.ticks);
        try testing.expect(frame.snap.procedure == null);
        try testing.expectEqual(free_slots, ctrl.snapshot_slots.freeCount());
        try testing.expect(ctrl.rings[2].ring.popCQE() == null);

        // Outside the drain the same extent starts a procedure, proving the
        // suppression is what kept it from starting above.
        frame.soft_draining = false;
        frame.snap.onTick(frame.host());
        const job = frame.snap.procedure orelse return error.SnapshotNotStarted;
        try testing.expectEqual(free_slots - 1, ctrl.snapshot_slots.freeCount());
        const create_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        try testing.expectEqual(messages.CrossTaskMessageIdx, create_cqe.taskIdx());
        const create_slot: u32 = @intCast(create_cqe.res);
        try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(create_slot).SnapshotCreate.job);
        ctrl.cross_slots.release(create_slot);
        frame.snap.procedure = null;
        file.dropTestJob(&ctrl, job);
    }

    // Chain tick continues under soft draining.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        defer testing.allocator.free(dir);

        var f: SurvivorFixture = undefined;
        try f.init(dir, 0, 0, 1);
        defer f.deinit();

        try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1);
        try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "b" } }, 3);
        try f.apply(1, .{ .create = .{ .compensator = "marker", .payload = "c" } }, 5);
        try f.apply(1, .{ .repeat = .{ .session_id = 5, .retry_time = 0x33, .attempted = false } }, 7);
        try f.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 7 } }, 1);
        try testing.expect(f.logic.chainOf(1, 0) != null);
        f.logic.carrier = .{};
        _ = try f.attachHealthy(2, zigring.monotonicNs());

        f.frame.soft_draining = true;
        const tail_before = f.logic.logs[0].status.tail;
        file.chainTickAt(&f.frame, 1_000_000_000);
        try testing.expectEqual(tail_before + 1, f.logic.logs[0].status.tail);
        const op = try survivorChainOpOf(f.logic.logs[0].entry(tail_before));
        switch (op) {
            .capture => {},
            else => return error.ExpectedCapture,
        }
        try f.pumpSends();
    }

    // Catch-up requesting continues under soft draining.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();

        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        replica.frame.soft_draining = true;
        file.queueCatchUpLog(&replica.frame, 1);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const request = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);
        try testing.expectEqual(@as(u8, 1), request.host_id);
    }
}

test "a hard demand leaves a queued snapshot tick without a replacement procedure" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{
        .size_barrier = config.mib(1),
        .interval = config.seconds(3600),
        .slots = 2,
    });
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

    var frame = file.testFrame(&ctrl, 1, logger, &sets);
    const writer = try openPairWriter(&ctrl, 0, 0, 0x7100);
    writer.current = @intCast(@divFloor(config.mib(1).value(), @as(u64, writer.lba)) + 1);
    const free_slots = ctrl.snapshot_slots.freeCount();

    file.stepCQE(&frame, .{
        .user_data = messages.ShutdownDemandIdx,
        .res = messages.HardShutdownMsgResult,
        .flags = 0,
    });
    try testing.expect(frame.stopping);
    try testing.expectEqual(snapshot.Serve.stopped, frame.snap.serve);

    // A tick still queued behind the demand cannot start a replacement.
    frame.snap.onTick(frame.host());
    try testing.expect(frame.snap.procedure == null);
    try testing.expectEqual(free_slots, ctrl.snapshot_slots.freeCount());
    try testing.expect(ctrl.rings[2].ring.popCQE() == null);
}

// ============================================================================
// Phase 4: durable adoption gate and index shutdown behavior
// ============================================================================

test "phase 4 adoption gate blocks tail record install until step 5 switches the pair" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);

    const log_host: u8 = 1;
    const idx = replica.frame.index_idx;
    const k = try replica.ctrl.snapshot_slots.acquire();
    const job = try replica.ctrl.mintSnapshotAdoptionJob(log_host, idx, 1, k, 0x99, &.{});
    replica.ctrl.snapshotAdoptionSlot(log_host, idx).* = job;
    defer {
        replica.ctrl.snapshotAdoptionSlot(log_host, idx).* = null;
        replica.ctrl.releaseSnapshotAdoptionJob(job);
    }
    replica.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
    job.phase = .elephant;
    try testing.expect(replica.ctrl.snapshotAdoptionActiveFor(log_host, idx));
    try testing.expect(file.snapshotInstallBlocked(&replica.frame, log_host));

    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodePhase5CatchUpBody(.nop, &nop_buf);

    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const request = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);
    const rq = &replica.frame.requester.?.logs[log_host];
    try testing.expect(rq.session.active);

    var stream: [cluster_transport.LOG_STREAM_BODY_MAX + 64]u8 = undefined;
    const stream_len = try cluster_transport.encodeLogStreamRecord(&stream, .{
        .slice = 1,
        .status = .committed,
        .body = nop_body,
    });
    try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{ .log_data = .{
        .data = stream[0..stream_len],
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);

    // Buffered, not installed and not committed: the pair WAL was not touched.
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[log_host].status.tail);
    try testing.expectEqual(@as(u64, 0), replica.logic.logs[log_host].applied_head);
    try testing.expectEqual(@as(u128, 0), replica.sets[log_host].state);
    try testing.expect(rq.session.blocked_local);
    try testing.expectEqual(@as(usize, stream_len), rq.session.buffer_len);
    try testing.expect(!rq.session.commit_pending);
    try testing.expectError(
        error.Backpressured,
        replica.logic.installCatchUpRecord(log_host, 1, 1, nop_body),
    );
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[log_host].status.tail);

    // Step 5 clears the gate; the wheel retry installs and commits the record.
    job.phase = .switched;
    replica.ctrl.snapshot_slots.at(k).status = .idle;
    replica.ctrl.snapshot_slots.release(k);
    job.slot_held = false;
    try testing.expect(!replica.ctrl.snapshotAdoptionActiveFor(log_host, idx));
    try testing.expect(!file.snapshotInstallBlocked(&replica.frame, log_host));
    file.catchUpTickAt(&replica.frame, 1_000_000_001);
    try testing.expectEqual(@as(u64, 2), replica.logic.logs[log_host].status.tail);
    try testing.expectEqual(@as(u64, 1), replica.logic.logs[log_host].applied_head);
    try testing.expect(!rq.session.blocked_local);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
}

test "phase 4 index soft drain waits for active adoption and hard shutdown discards only queued work" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);
    var fx: file.DemandFixture = undefined;
    try fx.init(dir);
    defer fx.deinit();
    const idx = fx.frame.index_idx;

    // Soft drain stays withheld while an adoption is pending or committed-but-
    // not-switched, then reports ready once its step 5 clears the gate.
    const k = try fx.ctrl.snapshot_slots.acquire();
    const job = try fx.ctrl.mintSnapshotAdoptionJob(0, idx, 1, k, 0x93, &.{});
    fx.ctrl.snapshotAdoptionSlot(0, idx).* = job;
    fx.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
    job.phase = .switch_pending;
    fx.frame.soft_draining = true;
    try testing.expect(!file.softDrainReady(&fx.frame));
    job.phase = .switched;
    fx.ctrl.snapshot_slots.at(k).status = .idle;
    fx.ctrl.snapshot_slots.release(k);
    job.slot_held = false;
    try testing.expect(file.softDrainReady(&fx.frame));
    fx.ctrl.snapshotAdoptionSlot(0, idx).* = null;
    fx.ctrl.releaseSnapshotAdoptionJob(job);
    fx.frame.soft_draining = false;

    // Hard shutdown leaves an in-flight adoption for exit/recovery.
    const k_inflight = try fx.ctrl.snapshot_slots.acquire();
    const inflight = try fx.ctrl.mintSnapshotAdoptionJob(0, idx, 1, k_inflight, 0x94, &.{});
    fx.ctrl.snapshotAdoptionSlot(0, idx).* = inflight;
    fx.ctrl.snapshot_slots.at(k_inflight).* = .{ .status = .in_flight, .job = @intFromPtr(inflight) };
    inflight.phase = .switch_pending;
    try fx.demand(messages.HardShutdownMsgResult);
    try testing.expect(fx.frame.stopping);
    try testing.expectEqual(inflight, fx.ctrl.snapshotAdoptionSlot(0, idx).*.?);
    try testing.expectEqual(resources.SnapshotAdoptionPhase.switch_pending, inflight.phase);
    try testing.expect(fx.ctrl.snapshot_slots.inUseCount() != 0);
    fx.ctrl.snapshotAdoptionSlot(0, idx).* = null;
    fx.ctrl.releaseSnapshotAdoptionJob(inflight);

    // A queued, never-dispatched adoption is discarded atomically: slot back,
    // no job left behind.
    fx.frame.stopping = false;
    const k_queued = try fx.ctrl.snapshot_slots.acquire();
    const queued = try fx.ctrl.mintSnapshotAdoptionJob(0, idx, 1, k_queued, 0x95, &.{});
    fx.ctrl.snapshotAdoptionSlot(0, idx).* = queued;
    fx.ctrl.snapshot_slots.at(k_queued).* = .{ .status = .in_flight, .job = @intFromPtr(queued) };
    queued.phase = .queued;
    try fx.demand(messages.HardShutdownMsgResult);
    try testing.expect(fx.ctrl.snapshotAdoptionSlot(0, idx).* == null);
    try testing.expectEqual(@as(usize, 0), fx.ctrl.snapshot_slots.inUseCount());
}

// ============================================================================
// Phase 5: in-memory install and runtime safety
// ============================================================================

const SnapshotCreateSpec = struct {
    id: u128,
    payload: []const u8,
};

const SnapshotDumpSpec = struct {
    state_id: u128,
    terminal: u128 = 0,
    applied: ?[]const u128 = null,
    create_session: ?SnapshotCreateSpec = null,
    registry: []const state.IsolationRecord = &.{},
    chains: []const state.ChainPersisted = &.{},
    bases: []const state.BaseEntry = &.{},
};

fn buildSnapshotDumpWith(ctrl: *resources.Controller, spec: SnapshotDumpSpec) ![]u8 {
    var st: state.IndexState = undefined;
    try ctrl.initIndexState(&st);
    defer ctrl.deinitIndexState(&st);

    if (spec.create_session) |create| {
        st.state = create.id;
        _ = try ctrl.applyIndexOp(&st, .{
            .create = .{ .compensator = "marker", .payload = create.payload },
        });
    }
    st.state = spec.state_id;
    st.terminal = spec.terminal;
    if (spec.applied) |applied| {
        try std.testing.expectEqual(st.applied.len, applied.len);
        @memcpy(st.applied, applied);
    }
    const persisted: state.LogPersisted = .{
        .registry = spec.registry,
        .chains = spec.chains,
        .bases = spec.bases,
    };
    return snapshot_transfer.testSnapshotDump(ctrl, &st, &persisted);
}

fn snapshotHeaderFor(host_idx: u8, index_idx: u16, state_y: u128, dump_len: usize) snapshot_transfer.Header {
    return .{
        .host_idx = host_idx,
        .index_idx = index_idx,
        .state = state_y,
        .dump_len = @intCast(dump_len),
    };
}

fn placeLogBodyForTest(
    replica: *file.ReplicaFixture,
    host: u8,
    slice: u128,
    kind: state.LogOpTag,
    body_len: usize,
) !u64 {
    const log = &replica.logic.logs[host];
    const pushed = log.pushSlot(0);
    const buffer = try replica.ctrl.allocOpBuffer(&replica.consensus);
    @memset(buffer[0..body_len], 0x5a);
    log.entry(pushed.pos).* = .{
        .slice = slice,
        .body = buffer[0..body_len],
        .kind = kind,
    };
    return pushed.pos;
}

test "phase 5 snapshot install rejects stale epoch header and applied length without mutation and resumes log catch-up" {
    const testing = std.testing;

    const log_host: u8 = 1;

    // Stale applied frontier, older epoch and older local terminal: each
    // rejection leaves state unchanged and queues ordinary log catch-up.
    for ([_]u2{ 0, 1, 2 }) |case| {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();

        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);

        const state_y: u128 = 0x100;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{
            .state_id = state_y,
            .create_session = .{ .id = 0x90, .payload = "snapshot-session" },
        });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

        // Local marker state/log that must survive every rejected install.
        replica.sets[log_host].state = 0x40;
        replica.sets[log_host].terminal = 0x20;
        replica.sets[log_host].applied[0] = 0x30;
        replica.sets[log_host].applied[log_host] = 0x80;
        switch (case) {
            0 => replica.sets[log_host].applied[log_host] = state_y,
            1 => replica.sets[log_host].state = (@as(u128, 1) << 64) | 0x40,
            2 => replica.sets[log_host].terminal = (@as(u128, 1) << 64) | 0x20,
            else => unreachable,
        }
        const old_tail = replica.logic.logs[log_host].status.tail;
        const old_rcvd: u128 = replica.sets[log_host].applied[log_host];

        const result = file.installAdoptedSnapshot(&replica.frame, log_host, header, dump);
        try testing.expectEqual(
            if (case == 0) file.SnapshotInstallResult.stale_state else file.SnapshotInstallResult.older_epoch,
            result,
        );
        try testing.expectEqual(file.SnapshotInstallResult.diag(result), "stale");
        try testing.expectEqual(old_tail, replica.logic.logs[log_host].status.tail);
        try testing.expectEqual(old_rcvd, replica.sets[log_host].applied[log_host]);
        try testing.expectEqual(@as(usize, 0), replica.sets[log_host].sessions.count());

        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expect(rq.wanted);
        try testing.expect(!rq.completed);
        try testing.expectEqualStrings("stale", rq.diag());

        // Ordinary OP_DELIVER_LOG resumes from the unchanged applied frontier.
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const request = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);
        try testing.expectEqual(log_host, request.host_id);
        try testing.expectEqual(old_rcvd, request.after_state_id);
    }

    // Header target mismatch: rejected before loading with state unchanged.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();

        const state_y: u128 = 0x200;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        replica.sets[log_host].state = 0x10;
        replica.sets[log_host].applied[log_host] = 0x20;
        const wrong_index = snapshotHeaderFor(log_host, replica.frame.index_idx + 1, state_y, dump.len);
        const result = file.installAdoptedSnapshot(&replica.frame, log_host, wrong_index, dump);
        try testing.expectEqual(file.SnapshotInstallResult.header_mismatch, result);
        try testing.expectEqual(@as(u128, 0x10), replica.sets[log_host].state);
        try testing.expectEqual(@as(u128, 0x20), replica.sets[log_host].applied[log_host]);
        try testing.expect(replica.frame.requester.?.logs[log_host].wanted);

        const wrong_host = snapshotHeaderFor(log_host + 1, replica.frame.index_idx, state_y, dump.len);
        const result_host = file.installAdoptedSnapshot(&replica.frame, log_host, wrong_host, dump);
        try testing.expectEqual(file.SnapshotInstallResult.header_mismatch, result_host);
        try testing.expectEqual(@as(u128, 0x10), replica.sets[log_host].state);

        // Wrong applied-vector length: provided through the loaded entry point.
        var loaded = try replica.ctrl.loadIndexState(dump);
        replica.ctrl.allocator.free(loaded.st.applied);
        loaded.st.applied = try replica.ctrl.allocator.alloc(u128, 1);
        loaded.st.applied[0] = 0;
        const good_header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);
        const result_len = file.installLoadedSnapshot(&replica.frame, log_host, good_header, &loaded);
        try testing.expectEqual(file.SnapshotInstallResult.applied_len_mismatch, result_len);
        try testing.expectEqual(@as(u128, 0x10), replica.sets[log_host].state);
        try testing.expectEqual(@as(u128, 0x20), replica.sets[log_host].applied[log_host]);
        try testing.expectEqual(@as(usize, 0), replica.sets[log_host].sessions.count());

        // An active adoption keeps the Phase 4 gate closed for install.
        const k = try replica.ctrl.snapshot_slots.acquire();
        const job = try replica.ctrl.mintSnapshotAdoptionJob(log_host, replica.frame.index_idx, 1, k, state_y, dump);
        job.phase = .elephant;
        replica.ctrl.snapshotAdoptionSlot(log_host, replica.frame.index_idx).* = job;
        replica.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
        defer {
            replica.ctrl.snapshotAdoptionSlot(log_host, replica.frame.index_idx).* = null;
            replica.ctrl.releaseSnapshotAdoptionJob(job);
        }
        try testing.expect(file.snapshotInstallBlocked(&replica.frame, log_host));
        const pending = file.installAdoptedSnapshot(&replica.frame, log_host, good_header, dump);
        try testing.expectEqual(file.SnapshotInstallResult.adoption_pending, pending);
        try testing.expectEqual(@as(u128, 0x10), replica.sets[log_host].state);
        try testing.expectEqual(@as(u128, 0x20), replica.sets[log_host].applied[log_host]);
    }
}

test "phase 5 snapshot install replaces state atomically preserving pointer and merges horizons and sections" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const log_host: u8 = 1;
    const state_y: u128 = 0x300;
    const old_ptr = &replica.sets[log_host];
    try testing.expectEqual(old_ptr, replica.logic.states[log_host]);

    // Local state before the install: an old session, horizons and consensus
    // sections that the snapshot must replace.
    replica.sets[log_host].state = 0x120;
    replica.sets[log_host].terminal = 0x100;
    replica.sets[log_host].applied[0] = 0x190; // above the snapshot's 0x150
    replica.sets[log_host].applied[log_host] = 0x140;
    replica.sets[log_host].state = 0x15;
    _ = try replica.ctrl.applyIndexOp(&replica.sets[log_host], .{
        .create = .{ .compensator = "marker", .payload = "old-session" },
    });

    const old_registry = [_]state.IsolationRecord{
        .{ .host = 0, .epoch = 7, .slice = 0x11, .decided = true },
    };
    const old_members = [_]u128{ 0x12, 0x13 };
    const old_parked = [_]state.ChainMember{.{ .host = 0, .slice = 0x14 }};
    const old_chains = [_]state.ChainPersisted{
        .{
            .key = .{ .lost_host = 0, .epoch = 7 },
            .terminal = 0x11,
            .last_host = 0,
            .last_state = 0x13,
            .members = &old_members,
            .parked = &old_parked,
        },
    };
    const old_persisted: state.LogPersisted = .{ .registry = &old_registry, .chains = &old_chains };
    try replica.ctrl.installLogPersisted(replica.logic.logs, log_host, &old_persisted);
    var old_frontier = [_]u128{ 0x40, 0x41 };
    try replica.ctrl.installBase(&replica.logic.logs[0], 0x100, &old_frontier);
    try replica.ctrl.installBase(&replica.logic.logs[log_host], 0x50, &old_frontier);

    const new_registry = [_]state.IsolationRecord{
        .{ .host = 0, .epoch = 9, .slice = 0x21, .decided = true },
    };
    const new_members = [_]u128{0x22};
    const new_parked = [_]state.ChainMember{.{ .host = 1, .slice = 0x23 }};
    const new_chains = [_]state.ChainPersisted{
        .{
            .key = .{ .lost_host = 0, .epoch = 9 },
            .terminal = 0x21,
            .last_host = 1,
            .last_state = 0x22,
            .members = &new_members,
            .parked = &new_parked,
        },
    };
    var snapshot_frontier = [_]u128{ 0x150, 0x140 };
    const snapshot_bases = [_]state.BaseEntry{
        // Lower than the local base of log 0: monotonic base keeps 0x100.
        .{ .host = 0, .base = .{ .slice = 0x90, .frontier = &snapshot_frontier } },
        // Higher than the local base of the target log: replaces 0x50.
        .{ .host = log_host, .base = .{ .slice = 0x200, .frontier = &snapshot_frontier } },
    };
    const snapshot_applied = [_]u128{ 0x150, 0x140 };
    const dump = try buildSnapshotDumpWith(&replica.ctrl, .{
        .state_id = state_y,
        .terminal = 0x110,
        .applied = &snapshot_applied,
        .create_session = .{ .id = 0x2f0, .payload = "new-session" },
        .registry = &new_registry,
        .chains = &new_chains,
        .bases = &snapshot_bases,
    });
    defer testing.allocator.free(dump);
    const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

    const result = file.installAdoptedSnapshot(&replica.frame, log_host, header, dump);
    try testing.expectEqual(file.SnapshotInstallResult.installed, result);

    // Pointer identity: states[log_host] and the logic pointer are unchanged.
    try testing.expectEqual(old_ptr, &replica.sets[log_host]);
    try testing.expectEqual(old_ptr, replica.logic.states[log_host]);
    try testing.expectEqual(state_y, replica.sets[log_host].state);
    try testing.expectEqual(@as(u128, 0x110), replica.sets[log_host].terminal);

    // Diagonal becomes Y; other components keep the maximum.
    try testing.expectEqual(state_y, replica.sets[log_host].applied[log_host]);
    try testing.expectEqual(@as(u128, 0x190), replica.sets[log_host].applied[0]);

    // State sessions are the snapshot's, not the old set.
    try testing.expectEqual(@as(usize, 1), replica.sets[log_host].sessions.count());
    try testing.expect(replica.sets[log_host].sessions.get(0x2f0) != null);
    try testing.expect(replica.sets[log_host].sessions.get(0x2f0 - 1) == null);

    // Registry and chains are replaced, old lists freed (leak-checked).
    try testing.expect(replica.logic.logs[log_host].registry.get(.{ .host = 0, .epoch = 7 }) == null);
    const got_record = replica.logic.logs[log_host].registry.get(.{ .host = 0, .epoch = 9 }).?;
    try testing.expectEqual(@as(u128, 0x21), got_record.slice);
    try testing.expect(replica.logic.logs[log_host].chains.get(.{ .lost_host = 0, .epoch = 7 }) == null);
    const chain = replica.logic.logs[log_host].chains.getPtr(.{ .lost_host = 0, .epoch = 9 }).?;
    try testing.expectEqual(@as(u128, 0x22), chain.last_state);
    try testing.expectEqualSlices(u128, &new_members, chain.members.items);
    try testing.expectEqualSlices(state.ChainMember, &new_parked, chain.parked.items);

    // Bases update monotonically.
    try testing.expectEqual(@as(u128, 0x100), replica.logic.logs[0].base.?.slice);
    try testing.expectEqualSlices(u128, &old_frontier, replica.logic.logs[0].base.?.frontier);
    try testing.expectEqual(@as(u128, 0x200), replica.logic.logs[log_host].base.?.slice);
    try testing.expectEqualSlices(u128, &snapshot_frontier, replica.logic.logs[log_host].base.?.frontier);
}

test "phase 5 snapshot install resets log ring buffers pending and seeds canonical position" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const log_host: u8 = 1;
    const state_y: u128 = 0x500;
    const free_before = replica.consensus.free_len;

    const log = &replica.logic.logs[log_host];
    // A live record with an op buffer plus a pending mutation and a seen
    // position beyond the ring: the reset must release all of them.
    const pos1 = try placeLogBodyForTest(&replica, log_host, 0x101, .create, 64);
    const pos2 = try placeLogBodyForTest(&replica, log_host, 0x102, .append, 64);
    log.statusAt(pos1).status = .committed;
    log.statusAt(pos2).status = .committed;
    log.noteDecided(pos2);
    log.applied_head = pos1;
    log.pending = pos2;
    log.known_high = pos2 + 10;
    // An applied position's body was freed when it applied before popFront.
    replica.ctrl.freeOpBuffer(&replica.consensus, log.entry(pos1).body);
    log.entry(pos1).body = &.{};
    _ = log.ring.popFront();
    try testing.expectEqual(free_before - 1, replica.consensus.free_len);

    const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
    defer testing.allocator.free(dump);
    const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

    const result = file.installAdoptedSnapshot(&replica.frame, log_host, header, dump);
    try testing.expectEqual(file.SnapshotInstallResult.installed, result);
    try testing.expectEqual(free_before, replica.consensus.free_len);
    try testing.expectEqual(@as(u64, 1), log.status.head);
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 1), log.ring.head);
    try testing.expectEqual(@as(u64, 1), log.ring.tail);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
    try testing.expectEqual(@as(u64, 0), log.known_high);
    try testing.expectEqual(@as(?u64, null), log.pending);
    // Every physical slot was cleared; position 1 is outside the empty ring
    // so inspect the slots directly rather than through the range-checked at().
    for (log.status.slots) |slot| {
        try testing.expectEqual(state.OpStatus.none, slot.status);
        try testing.expectEqual(@as(u64, 0), slot.placed_tick);
    }

    // The next canonical record seeds its position through .place/.seed with
    // no Gap.
    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodePhase5CatchUpBody(.nop, &nop_buf);
    const installed = try replica.logic.installCatchUpRecord(log_host, state_y + 1, 1, nop_body);
    try testing.expectEqual(consensus_driver.CatchUpInstallOutcome.installed, installed.outcome);
    try testing.expectEqual(@as(u64, state_y + 1), installed.position);
    try testing.expectEqual(@as(u64, state_y + 2), log.status.tail);
    try testing.expectEqual(@as(u128, state_y + 1), log.ring.retainedAt(@intCast(state_y + 1)).?.slice);
}

test "phase 5 snapshot install self-authored old-epoch continuation seeds without ring-position match" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const own: u8 = 0;
    const epoch_base: u128 = (@as(u128, 1) << 64);
    // Local log: an old epoch's positions continue with new-epoch slices until
    // finalization would reset the log (slices epoch|1, epoch|2 at old
    // positions 3 and 4). The applied frontier is epoch|1.
    const log = &replica.logic.logs[own];
    _ = try placeLogBodyForTest(&replica, own, 1, .nop, 16);
    _ = try placeLogBodyForTest(&replica, own, 2, .nop, 16);
    _ = try placeLogBodyForTest(&replica, own, epoch_base | 1, .nop, 16);
    _ = try placeLogBodyForTest(&replica, own, epoch_base | 2, .nop, 16);
    log.status.tail = 5;
    log.ring.tail = 5;
    log.status.head = 5;
    log.ring.head = 5;
    log.applied_head = 3;
    log.decided_head = 4;
    log.known_high = 4;
    replica.sets[own].state = epoch_base | 0;
    replica.sets[own].applied[own] = epoch_base | 1;

    // The snapshot's Y is epoch|2, strictly ahead of the applied frontier; the
    // snapshot epoch equals the local epoch.
    const state_y = epoch_base | 2;
    const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
    defer testing.allocator.free(dump);
    const header = snapshotHeaderFor(own, replica.frame.index_idx, state_y, dump.len);

    const result = file.installAdoptedSnapshot(&replica.frame, own, header, dump);
    try testing.expectEqual(file.SnapshotInstallResult.installed, result);
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 1), log.ring.tail);

    // The next self-authored continuation is epoch|3. Before the reset its
    // old mirrored position would have been 5; the empty log seeds canonical
    // position 3 via .seed instead of requiring slice==ring position.
    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodePhase5CatchUpBody(.nop, &nop_buf);
    const installed = try replica.logic.installCatchUpRecord(own, epoch_base | 3, 1, nop_body);
    try testing.expectEqual(consensus_driver.CatchUpInstallOutcome.installed, installed.outcome);
    try testing.expectEqual(@as(u64, 3), installed.position);
    try testing.expectEqual(@as(u64, 4), log.status.tail);
    try testing.expectEqual(epoch_base | 3, log.ring.retainedAt(3).?.slice);
    try testing.expectEqual(@as(u64, 3), log.applied_head);
    try testing.expectEqual(epoch_base | 3, replica.sets[own].applied[own]);
}

test "phase 5 snapshot install reset generation cancels old requester and responder sessions" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const log_host: u8 = 1;
    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(log_host, outward);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    // Start a real ordinary catch-up requester session against peer 1.
    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(replica.frame.requester.?.logs[log_host].session.active);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    _ = try readSentCatchFrame(outward[1], &frame_buf);

    // Also pin a live responder snapshot session for the same log host.
    const dump_for_source = try buildSnapshotDumpWith(&replica.ctrl, .{
        .state_id = 0x60,
        .create_session = .{ .id = 0x50, .payload = "source-snapshot" },
    });
    defer testing.allocator.free(dump_for_source);
    var paths = try installSnapshotSource(
        &replica,
        log_host,
        0x60,
        0x60,
        dump_for_source,
        &.{},
    );
    defer paths.deinit(testing.allocator);
    try sendAndDrainSnapshotRequest(&replica, entry, log_host);
    const responder = file.responderSnapshotSessionFor(&replica.frame, entry, log_host).?;
    try testing.expect(responder.active);
    try testing.expect(responder.snapshot_fd.isHeld());
    _ = try readPumpedSnapshotReply(&replica, entry, outward[1], &frame_buf);

    const gen_before = replica.logic.logResetGeneration(log_host);
    const state_y: u128 = 0x700;
    const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
    defer testing.allocator.free(dump);
    const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

    const result = file.installAdoptedSnapshot(&replica.frame, log_host, header, dump);
    try testing.expectEqual(file.SnapshotInstallResult.installed, result);
    try testing.expectEqual(gen_before +% 1, replica.logic.logResetGeneration(log_host));

    // The reset generation cancelled both sides for this log host.
    try testing.expect(!replica.frame.requester.?.logs[log_host].session.active);
    try testing.expectEqual(@as(usize, 0), replica.frame.requester.?.logs[log_host].session.buffer_len);
    try testing.expect(!responder.active);
    try testing.expect(!responder.snapshot_fd.isHeld());
    try testing.expect(responder.wal_path == null);
}

test "phase 5 snapshot install queues OP_DELIVER_LOG from new frontier while gap remains and completes without a gap" {
    const testing = std.testing;

    // Gap remains: the requester knew a target above Y; install keeps it not
    // caught up and queues ordinary log catch-up from the new applied Y.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();

        const log_host: u8 = 1;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        const state_y: u128 = 0x800;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

        file.queueCatchUpLog(&replica.frame, log_host);
        const rq = &replica.frame.requester.?.logs[log_host];
        rq.wanted = true;
        rq.to_state_id = state_y + 10;
        rq.completed = false;

        const result = file.installAdoptedSnapshot(&replica.frame, log_host, header, dump);
        try testing.expectEqual(file.SnapshotInstallResult.installed, result);
        try testing.expect(!rq.completed);
        try testing.expect(rq.wanted);

        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const request = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);
        try testing.expectEqual(log_host, request.host_id);
        try testing.expectEqual(state_y, request.after_state_id);
    }

    // No known gap: the install marks the requester's attempt complete using
    // the existing catch-up completion path and queues no new request.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();

        const log_host: u8 = 1;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        const state_y: u128 = 0x900;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

        file.queueCatchUpLog(&replica.frame, log_host);
        const rq = &replica.frame.requester.?.logs[log_host];
        rq.wanted = true;
        rq.to_state_id = state_y;
        rq.completed = false;

        const result = file.installAdoptedSnapshot(&replica.frame, log_host, header, dump);
        try testing.expectEqual(file.SnapshotInstallResult.installed, result);
        try testing.expect(rq.completed);
        try testing.expect(!rq.wanted);

        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expectEqual(@as(u64, 0), entry.seq_abs);
        _ = deadline;
    }
}

test "phase 5 snapshot install own_state_busy for each busy condition and success in clean window" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const own: u8 = 0;
    const state_y: u128 = 0xa00;
    const dump = try buildSnapshotDumpWith(&replica.ctrl, .{
        .state_id = state_y,
        .create_session = .{ .id = 0x9f0, .payload = "own-install" },
    });
    defer testing.allocator.free(dump);
    const header = snapshotHeaderFor(own, replica.frame.index_idx, state_y, dump.len);
    const pool = replica.frame.pool.?;

    const expect_busy = struct {
        fn call(rep: *file.ReplicaFixture, h: snapshot_transfer.Header, bytes: []const u8) !void {
            const res = file.installAdoptedSnapshot(&rep.frame, 0, h, bytes);
            try testing.expectEqual(file.SnapshotInstallResult.own_state_busy, res);
            try testing.expectEqualStrings("own_state_busy", file.SnapshotInstallResult.diag(res));
            try testing.expect(rep.frame.requester != null);
            try testing.expectEqualStrings("own_state_busy", rep.frame.requester.?.logs[0].diag());
        }
    }.call;

    // 1. Active local session.
    replica.sets[own].state = 1;
    _ = try replica.ctrl.applyIndexOp(&replica.sets[own], .{
        .create = .{ .compensator = "marker", .payload = "active" },
    });
    try testing.expectEqual(@as(usize, 1), replica.sets[own].sessions.count());
    try expect_busy(&replica, header, dump);
    try testing.expectEqual(@as(u128, 1), replica.sets[own].state);
    try testing.expectEqual(@as(usize, 1), replica.sets[own].sessions.count());
    _ = try replica.ctrl.applyIndexOp(&replica.sets[own], .{ .close = .{ .session_id = 1 } });

    // 2. Pending op.
    pool.notePendingOp(.{ .host = own, .position = 1, .generation = 0, .conn_idx = 0 });
    try testing.expectEqual(@as(usize, 1), pool.pending_ops_len);
    try expect_busy(&replica, header, dump);
    try testing.expectEqual(@as(u128, 1), replica.sets[own].state);
    _ = pool.takePendingOp(own, 1);
    try testing.expectEqual(@as(usize, 0), pool.pending_ops_len);

    // 3. Queued answer.
    pool.pushAnswer(.{ .generation = 0, .conn_idx = 0, .op = .ping });
    try testing.expectEqual(@as(usize, 1), pool.answer_len);
    try expect_busy(&replica, header, dump);
    try testing.expectEqual(@as(u128, 1), replica.sets[own].state);
    pool.dropAnswer();
    try testing.expectEqual(@as(usize, 0), pool.answer_len);

    // 4. Riding delivery; a pending delivery does not block the gate.
    const pending_delivery = pool.addDelivery(0x1234).?;
    pending_delivery.stage = .pending;
    const riding = pool.addDelivery(0x2234).?;
    riding.stage = .riding;
    try expect_busy(&replica, header, dump);
    try testing.expectEqual(@as(u128, 1), replica.sets[own].state);
    pool.removeDelivery(pool.deliveryIndexOf(0x2234).?);
    try testing.expect(pool.findDelivery(0x2234) == null);

    // 5. Active timing-wheel entry.
    const handle = try replica.frame.ring.wheel.?.add_value(0x77);
    try testing.expect(!replica.frame.ring.wheel.?.isEmpty());
    const res_wheel = file.installAdoptedSnapshot(&replica.frame, own, header, dump);
    try testing.expectEqual(file.SnapshotInstallResult.own_state_busy, res_wheel);
    try testing.expectEqual(@as(u128, 1), replica.sets[own].state);
    replica.frame.ring.wheel.?.delete_by_index(handle);
    try testing.expect(replica.frame.ring.wheel.?.isEmpty());

    // Clean restart window: the install succeeds and keeps pointer identity.
    const ptr = &replica.sets[own];
    const res_clean = file.installAdoptedSnapshot(&replica.frame, own, header, dump);
    try testing.expectEqual(file.SnapshotInstallResult.installed, res_clean);
    try testing.expectEqual(ptr, &replica.sets[own]);
    try testing.expectEqual(ptr, replica.logic.states[own]);
    try testing.expectEqual(state_y, replica.sets[own].state);
    try testing.expect(replica.sets[own].sessions.get(0x9f0) != null);
    try testing.expectEqual(state_y, replica.sets[own].applied[own]);
}

test "phase 5 snapshot install mirror reconciles runtime chain and isolation refs" {
    const testing = std.testing;

    var replica: file.ReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const log_host: u8 = 1;
    const state_y: u128 = 0xc00;

    // Snapshot chains include lost_host 0 epoch 0, owned by the replaced log.
    const new_members = [_]u128{0x31};
    const new_chains = [_]state.ChainPersisted{
        .{
            .key = .{ .lost_host = 0, .epoch = 0 },
            .terminal = 0x30,
            .last_host = 0,
            .last_state = 0x31,
            .members = &new_members,
        },
    };
    const dump = try buildSnapshotDumpWith(&replica.ctrl, .{
        .state_id = state_y,
        .chains = &new_chains,
    });
    defer testing.allocator.free(dump);
    const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

    // Runtime chain drives: one for a chain that survives in the snapshot's
    // replaced log, one for a chain that disappears.
    try replica.logic.isolation.chains.append(testing.allocator, .{
        .lost_host = 0,
        .epoch = 0,
        .planned_host = log_host,
        .planned_position = 7,
        .planned_slice = 0x33,
        .planned_kind = .capture,
        .recovery_command_logged = true,
    });
    try replica.logic.isolation.chains.append(testing.allocator, .{
        .lost_host = 0,
        .epoch = 5,
    });

    // Runtime survivor targets with points into the replaced host/state.
    try replica.logic.isolation.targets.append(testing.allocator, .{
        .lost_host = log_host,
        .epoch = 0,
        .planned_host = log_host,
        .planned_position = 9,
        .planned_slice = 0x44,
        .isolate_position = 9,
        .isolate_slice = 0x44,
        .applied_host = log_host,
        .applied_slice = 0x45,
    });
    try replica.logic.isolation.targets.append(testing.allocator, .{
        .lost_host = 0,
        .epoch = 0,
        .applied_host = log_host,
        .applied_slice = 0x46,
    });

    const result = file.installAdoptedSnapshot(&replica.frame, log_host, header, dump);
    try testing.expectEqual(file.SnapshotInstallResult.installed, result);

    // The vanished chain's drive is gone; the surviving drive's plan pointing
    // at the replaced log is cleared and rebound for the next tick.
    try testing.expectEqual(@as(usize, 1), replica.logic.isolation.chains.items.len);
    const drive = replica.logic.isolation.chains.items[0];
    try testing.expectEqual(@as(u8, 0), drive.lost_host);
    try testing.expectEqual(@as(u32, 0), drive.epoch);
    try testing.expectEqual(@as(?u8, null), drive.planned_host);
    try testing.expectEqual(@as(?u64, null), drive.planned_position);
    try testing.expectEqual(@as(?u128, null), drive.planned_slice);
    try testing.expect(!drive.recovery_command_logged);

    // Target references into the replaced host/state are cleared.
    const target0 = replica.logic.isolation.targets.items[0];
    try testing.expectEqual(@as(?u8, null), target0.planned_host);
    try testing.expectEqual(@as(?u64, null), target0.planned_position);
    try testing.expectEqual(@as(?u128, null), target0.planned_slice);
    try testing.expectEqual(@as(?u64, null), target0.isolate_position);
    try testing.expectEqual(@as(?u128, null), target0.isolate_slice);
    try testing.expectEqual(@as(?u8, null), target0.applied_host);
    try testing.expectEqual(@as(?u128, null), target0.applied_slice);

    const target1 = replica.logic.isolation.targets.items[1];
    try testing.expectEqual(@as(?u8, null), target1.applied_host);
    try testing.expectEqual(@as(?u128, null), target1.applied_slice);

    // No runtime container holds a pointer into the old replaced chains.
    try testing.expect(replica.logic.logs[log_host].chains.get(.{ .lost_host = 0, .epoch = 5 }) == null);
    try testing.expect(replica.logic.logs[log_host].chains.get(.{ .lost_host = 0, .epoch = 0 }) != null);
}

test "phase 5 snapshot adoption install then simulated restart recovers new snapshot" {
    const testing = std.testing;

    var f: StartupPmem = undefined;
    try f.init(1);
    defer f.deinit();

    const host: u8 = 0;
    const index_idx: u16 = 0;
    const old_tag: u128 = 0x50;
    const state_y: u128 = 0xd00;

    try f.ctrl.initRing(1, 1);
    try f.ctrl.initRing(2, 1);
    const logger = try f.ctrl.getLogger(1);
    var sets = [_]state.IndexState{undefined};
    try f.ctrl.initIndexState(&sets[0]);
    var pointers = [_]*state.IndexState{&sets[0]};
    var consensus = try f.ctrl.initConsensus(1, f.cfg.ring_ops_exponent);
    var logic = consensus_driver.IndexLogic.init(&f.ctrl, &consensus, &pointers, index_idx);
    var frame = file.testFrame(&f.ctrl, 1, logger, &sets);
    frame.index_idx = index_idx;
    frame.logs = consensus.logs;
    frame.logic = &logic;
    logic.attachWalContext(&frame.snap, &f.ctrl.rings[1], &logger.logger, 1);

    try f.ctrl.ensureIndexDir(index_idx);
    const dir = try f.ctrl.indexDirPath(index_idx);
    defer testing.allocator.free(dir);
    const old_wal = try wal.walPath(testing.allocator, dir, host, index_idx, old_tag);
    defer testing.allocator.free(old_wal);
    const old_fd = try createWalFile(old_wal);
    _ = std.os.linux.close(old_fd);
    _ = try f.ctrl.walOpenWrite(host, index_idx, old_tag);

    const dump = try buildSnapshotDumpWith(&f.ctrl, .{
        .state_id = state_y,
        .create_session = .{ .id = 0xcf0, .payload = "restart-recovered" },
    });
    defer testing.allocator.free(dump);
    const header = snapshotHeaderFor(host, index_idx, state_y, dump.len);

    // Duck-type the Phase 4 adoption start through the controller job, the
    // elephant's durable steps, and the index step-5 switch to `.switched`.
    const k = try f.ctrl.snapshot_slots.acquire();
    const job = try f.ctrl.mintSnapshotAdoptionJob(host, index_idx, 1, k, state_y, dump);
    job.phase = .elephant;
    f.ctrl.snapshotAdoptionSlot(host, index_idx).* = job;
    f.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };
    var el = snapshot.Elephant{ .ctrl = &f.ctrl, .log = &logger.logger, .ring_idx = 1 };
    el.adoptSnapshot(job);
    const reply = try snapshot.recvReply(&f.ctrl, snapshot.replyDeadline());
    try testing.expectEqual(cross_task.CrossTask.SnapshotAdopted, std.meta.activeTag(reply));
    frame.snap.onReply(frame.host(), reply);
    try testing.expectEqual(resources.SnapshotAdoptionPhase.switch_pending, job.phase);
    frame.snap.pumpAdoptions(frame.host());
    try testing.expectEqual(resources.SnapshotAdoptionPhase.switched, job.phase);

    const result = file.installAdoptedSnapshotFromJob(&frame, host, header, job);
    try testing.expectEqual(file.SnapshotInstallResult.installed, result);
    try testing.expect(f.ctrl.snapshotAdoptionSlot(host, index_idx).* == null);
    try testing.expectEqual(state_y, sets[0].state);
    try testing.expect(sets[0].sessions.get(0xcf0) != null);

    // Tear the live frame down and reopen the durable files.
    frame.deinitCatchUp();
    logic.deinitIsolation();
    f.ctrl.deinitConsensus(&consensus);
    f.ctrl.deinitIndexState(&sets[0]);
    f.ctrl.releaseLogger(logger);
    f.ctrl.rings[2].deinit();
    f.ctrl.rings[1].deinit();
    try f.reopen();

    try f.ctrl.initRing(1, 1);
    defer f.ctrl.rings[1].deinit();
    const logger2 = try f.ctrl.getLogger(1);
    defer f.ctrl.releaseLogger(logger2);
    var recovered: state.IndexState = undefined;
    try f.ctrl.initIndexState(&recovered);
    defer f.ctrl.deinitIndexState(&recovered);
    var recovered_consensus = try f.ctrl.initConsensus(1, f.cfg.ring_ops_exponent);
    defer f.ctrl.deinitConsensus(&recovered_consensus);

    var outcome: snapshot.RecoveryOutcome = .{};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = try snapshot.recoverPairIntoWithOutcomeAndTails(
        &f.ctrl,
        &f.ctrl.rings[1],
        &logger2.logger,
        index_idx,
        host,
        &recovered,
        recovered_consensus.logs,
        &outcome,
        arena.allocator(),
    );

    // The new snapshot is the recovery source: its state and session return,
    // and the pair writer resumes at the new tag/head.
    try testing.expectEqual(state_y, recovered.state);
    try testing.expect(recovered.sessions.get(0xcf0) != null);
    const writer = f.ctrl.walWriterFor(host, index_idx) catch null;
    if (writer) |w| {
        try testing.expectEqual(state_y, w.tag);
        try testing.expectEqual(state_y, w.head);
    }
    const entries = (try f.ctrl.loadRegistry(index_idx)).?;
    defer f.ctrl.freeRegistry(entries);
    try testing.expectEqual(state_y, resources.Controller.lastLineFor(entries, host).?.state);
}

// ============================================================================
// Phase 6: requester trigger, snapshot transfer, and install integration
// ============================================================================

fn pushDeliverSnapshotResponseFrame(
    entry: *cluster_transport.LinkEntry,
    abs: u64,
    host_id: u8,
    seq_id: u32,
    delivery: cluster_transport.SnapshotDelivery,
) !void {
    var payload: [cluster_transport.FRAME_CAP]u8 = undefined;
    const plen = try cluster_transport.encodeDeliverSnapshotResponse(&payload, .{
        .host_id = host_id,
        .seq_id = seq_id,
        .data = delivery,
    });
    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try cluster_transport.encodeFrame(&wire, .{
        .seq_id = @truncate(abs),
        .vector_clock_frame = .{ .host_idx = 0, .state = 0 },
        .op_code = cluster_transport.OP_DELIVER_SNAPSHOT_RESPONSE,
        .op_payload = payload[0..plen],
    });
    try entry.reorder.push(abs, wire[0..len]);
}

const SnapshotReplicaFixture = struct {
    tmp: std.testing.TmpDir = undefined,
    dir: []u8 = &.{},
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    logger: *resources.LoggerStuff = undefined,
    consensus: resources.Controller.Consensus = undefined,
    sets: [2]state.IndexState = undefined,
    pointers: [2]*state.IndexState = undefined,
    logic: consensus_driver.IndexLogic = undefined,
    frame: file.Frame = undefined,

    fn init(self: *SnapshotReplicaFixture, own: u16) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(
            std.testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        self.cfg = try file.testConfig(self.dir, 2, 1, .{});
        self.cfg.host_index = own;
        self.cfg.cluster = .{
            .peer_port = 0,
            .peers = if (own == 0) &[_][]const u8{ "", "127.0.0.1" } else &[_][]const u8{ "127.0.0.1", "" },
        };

        try self.ctrl.init(std.testing.allocator, &self.cfg);
        try self.ctrl.initRing(1, 1);
        errdefer self.ctrl.rings[1].deinit();
        try self.ctrl.initRing(2, 1);
        errdefer self.ctrl.rings[2].deinit();
        self.logger = try self.ctrl.getLogger(1);
        for (&self.sets, 0..) |*st, idx| {
            try self.ctrl.initIndexState(st);
            self.pointers[idx] = st;
        }
        self.consensus = try self.ctrl.initConsensus(2, self.cfg.ring_ops_exponent);
        self.logic = consensus_driver.IndexLogic.init(&self.ctrl, &self.consensus, &self.pointers, 0);
        self.frame = file.testFrame(&self.ctrl, 1, self.logger, &self.sets);
        self.frame.logs = self.consensus.logs;
        self.frame.logic = &self.logic;
        self.logic.attachWalContext(&self.frame.snap, &self.ctrl.rings[1], &self.logger.logger, 1);
        try self.ctrl.initClientPool(self.frame.index_idx);
        self.frame.pool = self.ctrl.clientPool(self.frame.index_idx);
        self.ctrl.setClientAccepting(self.frame.index_idx, true);
        self.ctrl.setPeerAccepting(self.frame.index_idx, true);
    }

    fn deinit(self: *SnapshotReplicaFixture) void {
        self.frame.deinitCatchUp();
        self.logic.deinitIsolation();
        self.ctrl.deinitConsensus(&self.consensus);
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        file.dropTestLogger(&self.ctrl, self.logger);
        self.ctrl.rings[2].deinit();
        self.ctrl.rings[1].deinit();
        self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    fn attach(self: *SnapshotReplicaFixture, peer: u8, fds: [2]posix.fd_t) !*cluster_transport.LinkEntry {
        const entry = try self.ctrl.link_tables[0].acquire(peer, self.frame.index_idx);
        entry.fd = res_handle.adopt(fds[0]);
        entry.state = .up;
        entry.markUp(zigring.monotonicNs());
        return entry;
    }
};

fn popSnapshotAdoptTask(fx: *SnapshotReplicaFixture) !cross_task.CrossTask {
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    const cqe = file.cqeBefore(&fx.ctrl.rings[2].ring, deadline) orelse return error.SnapshotDispatchTimeout;
    try std.testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    const slot_idx: u32 = @intCast(cqe.res);
    const task = fx.ctrl.cross_slots.at(slot_idx).*;
    fx.ctrl.cross_slots.release(slot_idx);
    return task;
}

fn runSnapshotAdoptionElephant(fx: *SnapshotReplicaFixture, task: cross_task.CrossTask) !void {
    var el = snapshot.Elephant{ .ctrl = &fx.ctrl, .log = &fx.logger.logger, .ring_idx = 2 };
    switch (task) {
        .SnapshotAdopt => |req| try std.testing.expect(el.handle(.{ .SnapshotAdopt = req })),
        else => return error.UnexpectedTask,
    }
    const reply = try snapshot.recvReply(&fx.ctrl, snapshot.replyDeadline());
    fx.frame.snap.onReply(fx.frame.host(), reply);
}

fn sendSnapshotHeaderResponse(
    fx: *SnapshotReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    peer_fd: posix.fd_t,
    log_host: u8,
    header: snapshot_transfer.Header,
) !void {
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    var hdr_buf: [snapshot_transfer.HEADER_LEN]u8 = undefined;
    const hdr_len = try snapshot_transfer.encodeHeader(&hdr_buf, header);
    const abs = entry.delivered;
    try pushDeliverSnapshotResponseFrame(entry, abs, log_host, 0, .{ .snapshot = .{
        .data = hdr_buf[0..hdr_len],
        .final = false,
    } });
    file.drainFrames(&fx.frame, entry);
    try std.testing.expectEqual(abs + 1, entry.delivered);
    try std.testing.expect(file.pumpSends(&fx.frame, entry, deadline));
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const commit = try readSentCatchFrame(peer_fd, &buf);
    try std.testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, commit.op);
    try std.testing.expectEqual(log_host, commit.host_id);
    try std.testing.expectEqual(@as(u32, 0), commit.seq_id);
}

fn sendSnapshotDumpResponses(
    fx: *SnapshotReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    peer_fd: posix.fd_t,
    log_host: u8,
    dump: []const u8,
) !void {
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    var cursor = snapshot_transfer.DumpCursor.init(@intCast(dump.len));
    var seq: u32 = 1;
    while (try snapshot_transfer.nextDumpChunk(dump, cursor)) |chunk| {
        const abs = entry.delivered;
        try pushDeliverSnapshotResponseFrame(entry, abs, log_host, seq, .{ .snapshot = .{
            .data = chunk.bytes,
            .final = false,
        } });
        file.drainFrames(&fx.frame, entry);
        try std.testing.expectEqual(abs + 1, entry.delivered);
        try std.testing.expect(file.pumpSends(&fx.frame, entry, deadline));
        var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const commit = try readSentCatchFrame(peer_fd, &buf);
        try std.testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, commit.op);
        try std.testing.expectEqual(log_host, commit.host_id);
        try std.testing.expectEqual(seq, commit.seq_id);
        cursor.offset = chunk.next_offset;
        seq += 1;
    }
    const abs = entry.delivered;
    try pushDeliverSnapshotResponseFrame(entry, abs, log_host, seq, .{
        .log = .{ .data = "", .final = true },
    });
    file.drainFrames(&fx.frame, entry);
    try std.testing.expectEqual(abs + 1, entry.delivered);
    try std.testing.expect(file.pumpSends(&fx.frame, entry, deadline));
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const commit = try readSentCatchFrame(peer_fd, &buf);
    try std.testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, commit.op);
    try std.testing.expectEqual(log_host, commit.host_id);
    try std.testing.expectEqual(seq, commit.seq_id);
}

test "phase 6 requester out_of_date ahead runs snapshot adopt install and log catch-up" {
    const testing = std.testing;

    var replica: SnapshotReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const log_host: u8 = 1;
    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try replica.ctrl.ensureIndexDir(0);
    const old_writer = try openPairWriter(&replica.ctrl, log_host, 0, 0x40);
    _ = old_writer;

    const state_y: u128 = 0x500;
    var payload: [5000]u8 = undefined;
    @memset(&payload, 0x6b);
    const dump = try buildSnapshotDumpWith(&replica.ctrl, .{
        .state_id = state_y,
        .create_session = .{ .id = 0x4f0, .payload = &payload },
    });
    defer testing.allocator.free(dump);
    try testing.expect(dump.len > snapshot_transfer.DUMP_CHUNK_MAX);
    const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

    // Applied is zero: the trigger compares against the pair state fallback.
    replica.sets[log_host].state = 0x100;
    try testing.expectEqual(@as(u128, 0), replica.sets[log_host].applied[log_host]);
    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const request = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);
    try testing.expectEqual(log_host, request.host_id);
    try testing.expectEqual(@as(u128, 0), request.after_state_id);

    const rq = &replica.frame.requester.?.logs[log_host];
    try testing.expect(rq.session.active);
    rq.to_state_id = state_y + 10;
    try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
        .out_of_date = .{ .state_id = state_y },
    });
    file.drainFrames(&replica.frame, entry);

    // Trigger switched to snapshot phase and requested from the same peer at
    // seq 0; the ordinary log session is gone.
    try testing.expect(!rq.session.active);
    try testing.expect(rq.snapshot.active);
    try testing.expectEqual(@as(u8, 1), rq.snapshot.peer);
    try testing.expectEqual(@as(u32, 0), rq.snapshot.seq_id);
    try testing.expect(rq.snapshot.awaiting_response);
    try testing.expect(rq.snapshot.log_buffer != null);
    try testing.expect(rq.snapshot.log_buffer.?.ptr != rq.buffer.?.ptr);
    try testing.expectEqual(@as(u128, state_y), rq.last_out_of_date_state_id);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const snapshot_request = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT, snapshot_request.op);
    try testing.expectEqual(log_host, snapshot_request.host_id);

    // A stale old log response while the snapshot transfer is active is
    // ignored and does not touch the snapshot state or buffers.
    try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{ .log_data = .{
        .data = "",
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(@as(u32, 0), rq.snapshot.seq_id);
    try testing.expectEqual(@as(usize, 0), rq.snapshot.dump.items.len);

    // Header then dump chunks then empty final log; every accepted chunk is
    // committed before seq advances and snapshot bytes land in bytes.
    try sendSnapshotHeaderResponse(&replica, entry, outward[1], log_host, header);
    try testing.expectEqual(@as(u32, 1), rq.snapshot.seq_id);
    try testing.expect(rq.snapshot.header != null);
    try sendSnapshotDumpResponses(&replica, entry, outward[1], log_host, dump);
    try testing.expectEqual(dump.len, rq.snapshot.dump.items.len);
    try testing.expectEqual(@as(u64, @intCast(dump.len)), rq.bytes);

    // Final commit started durable adoption; the job is on the elephant ring.
    try testing.expect(rq.snapshot.active);
    try testing.expect(rq.snapshot.adoption_started);
    try testing.expectEqual(@as(u64, 0), rq.snapshot.deadline_ns);
    const task = try popSnapshotAdoptTask(&replica);
    try testing.expectEqual(cross_task.CrossTask.SnapshotAdopt, std.meta.activeTag(task));
    const job = replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx).?;
    try testing.expectEqual(@as(u128, state_y), job.tag);

    try runSnapshotAdoptionElephant(&replica, task);
    try testing.expectEqual(resources.SnapshotAdoptionPhase.switch_pending, job.phase);

    // While elephant work is outstanding no network chunk deadline may fire.
    file.catchUpTickAt(&replica.frame, zigring.monotonicNs() + 60 * std.time.ns_per_s);
    try testing.expect(rq.snapshot.active);
    try testing.expectEqual(file.CatchUpOutcome.none, rq.last_failure);

    replica.frame.snap.pumpAdoptions(replica.frame.host());
    try testing.expectEqual(resources.SnapshotAdoptionPhase.switched, job.phase);

    // Install succeeds atomically, clears the transfer and buffers, releases
    // the job and queues ordinary log catch-up from the new applied frontier.
    file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
    try testing.expect(!rq.snapshot.active);
    try testing.expect(!rq.snapshot.adoption_started);
    try testing.expect(rq.snapshot.dump.items.len == 0);
    try testing.expect(rq.snapshot.log_buffer == null);
    try testing.expect(replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx) == null);
    try testing.expectEqual(state_y, replica.sets[log_host].state);
    try testing.expect(replica.sets[log_host].sessions.get(0x4f0) != null);
    try testing.expect(!rq.completed);
    try testing.expect(rq.wanted);

    // Stale old snapshot response after install is ignored.
    const reply_before = entry.seq_abs;
    var hdr_buf: [snapshot_transfer.HEADER_LEN]u8 = undefined;
    const hdr_len = try snapshot_transfer.encodeHeader(&hdr_buf, header);
    try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 0, .{ .snapshot = .{
        .data = hdr_buf[0..hdr_len],
        .final = false,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(reply_before, entry.seq_abs);
    try testing.expectEqual(state_y, replica.sets[log_host].state);

    file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const resume_request = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, resume_request.op);
    try testing.expectEqual(log_host, resume_request.host_id);
    try testing.expectEqual(state_y, resume_request.after_state_id);

    // A stale old log response after install is discarded through the reset
    // generation and does not roll the installed frontier back.
    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodePhase5CatchUpBody(.nop, &nop_buf);
    var stale_log: [cluster_transport.LOG_STREAM_BODY_MAX + 64]u8 = undefined;
    const stale_len = try cluster_transport.encodeLogStreamRecord(&stale_log, .{
        .slice = 1,
        .status = .committed,
        .body = nop_body,
    });
    try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{ .log_data = .{
        .data = stale_log[0..stale_len],
        .final = true,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expectEqual(state_y, replica.sets[log_host].state);
    try testing.expect(!rq.session.active);
    try testing.expect(rq.strict_after_reset);
}

test "phase 6 requester out_of_date zero or not ahead does not request snapshot" {
    const testing = std.testing;

    const cases = [_]struct { applied: u128, state: u128, reported: u128 }{
        .{ .applied = 0, .state = 0, .reported = 0 },
        .{ .applied = 0, .state = 0x100, .reported = 0x100 },
        .{ .applied = 0x200, .state = 0x200, .reported = 0x100 },
    };
    for (cases) |case| {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();

        const log_host: u8 = 1;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        replica.sets[log_host].applied[log_host] = case.applied;
        replica.sets[log_host].state = case.state;
        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        const request = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, request.op);

        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = case.reported },
        });
        file.drainFrames(&replica.frame, entry);
        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expect(!rq.snapshot.active);
        try testing.expect(!rq.session.active);
        try testing.expectEqual(file.CatchUpOutcome.out_of_date, rq.last_failure);
        try testing.expectEqual(@as(u128, case.reported), rq.last_out_of_date_state_id);
        try testing.expect(rq.round_exhausted);
        try testing.expect(rq.next_attempt_ns > 1_000_000_000);
        try testing.expectEqual(@as(u64, 1), entry.seq_abs);
    }
}

test "phase 6 requester snapshot protocol validates seq arms lengths and backpressure" {
    const testing = std.testing;

    const log_host: u8 = 1;

    // Wrong seq is stale and advances nothing; malformed arms and overflow are
    // protocol errors that clear buffers and mark the peer tried.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        try replica.ctrl.ensureIndexDir(0);
        _ = try openPairWriter(&replica.ctrl, log_host, 0, 0x40);
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = 0x300 });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, 0x300, dump.len);

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = 0x300 },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expect(rq.snapshot.active);

        // Wrong seq response is ignored: no commit, no seq advance.
        var hdr_buf: [snapshot_transfer.HEADER_LEN]u8 = undefined;
        const hdr_len = try snapshot_transfer.encodeHeader(&hdr_buf, header);
        const sends_before = entry.seq_abs;
        try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 1, .{ .snapshot = .{
            .data = hdr_buf[0..hdr_len],
            .final = false,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(sends_before, entry.seq_abs);
        try testing.expectEqual(@as(u32, 0), rq.snapshot.seq_id);
        try testing.expect(rq.snapshot.awaiting_response);
        try testing.expect(rq.snapshot.dump.items.len == 0);

        // Wrong header length is a protocol error before allocation.
        try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 0, .{ .snapshot = .{
            .data = hdr_buf[0..10],
            .final = false,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(!rq.snapshot.active);
        try testing.expect(rq.snapshot.log_buffer == null);
        try testing.expectEqual(file.CatchUpOutcome.protocol_error, rq.last_failure);
        try testing.expect(rq.tried[0] & (@as(u64, 1) << log_host) != 0);
    }

    // Commit backpressure keeps commit_pending and seq unchanged until the
    // wheel retry succeeds; early/non-final/non-empty log arms and overflow
    // are rejected.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        try replica.ctrl.ensureIndexDir(0);
        _ = try openPairWriter(&replica.ctrl, log_host, 0, 0x41);
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = 0x310 });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, 0x310, dump.len);

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = 0x310 },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];

        // Backpressure on the header commit: no send, seq stays 0, awaiting
        // false, commit_pending retained for the wheel.
        const sends_before = entry.seq_abs;
        var seq: u16 = 0;
        while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, true);
        var hdr_buf: [snapshot_transfer.HEADER_LEN]u8 = undefined;
        const hdr_len = try snapshot_transfer.encodeHeader(&hdr_buf, header);
        try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 0, .{ .snapshot = .{
            .data = hdr_buf[0..hdr_len],
            .final = false,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(rq.snapshot.commit_pending);
        try testing.expect(!rq.snapshot.awaiting_response);
        try testing.expectEqual(@as(u32, 0), rq.snapshot.seq_id);
        try testing.expectEqual(sends_before, entry.seq_abs);

        seq = 0;
        while (seq < entry.inflight) : (seq += 1) entry.setSendBusy(seq, false);
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const header_commit = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, header_commit.op);
        try testing.expectEqual(@as(u32, 0), header_commit.seq_id);
        try testing.expectEqual(@as(u32, 1), rq.snapshot.seq_id);
        try testing.expect(rq.snapshot.awaiting_response);

        // Early non-empty log arm is a protocol error.
        try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 1, .{
            .log = .{ .data = "x", .final = true },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(!rq.snapshot.active);
        try testing.expect(rq.snapshot.log_buffer == null);
        try testing.expectEqual(file.CatchUpOutcome.protocol_error, rq.last_failure);
    }

    // Non-final and non-empty final log arms after an empty dump are rejected,
    // and an oversized data chunk is rejected against dump_len.
    for ([_]u2{ 0, 1, 2, 3 }) |case| {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        const state_y: u128 = 0x320;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(
            log_host,
            replica.frame.index_idx,
            state_y,
            switch (case) {
                0 => dump.len,
                1 => 1,
                else => 0,
            },
        );
        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = state_y },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];
        try sendSnapshotHeaderResponse(&replica, entry, outward[1], log_host, header);
        const sends_before_bad = entry.seq_abs;

        const bad_delivery: cluster_transport.SnapshotDelivery = switch (case) {
            0 => .{ .log = .{ .data = "", .final = true } }, // log before dump done
            1 => .{ .snapshot = .{ .data = "xx", .final = false } }, // overflow past dump_len=1
            2 => .{ .log = .{ .data = "x", .final = true } }, // non-empty final log
            3 => .{ .log = .{ .data = "", .final = false } }, // non-final log
        };
        try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 1, bad_delivery);
        file.drainFrames(&replica.frame, entry);
        try testing.expect(!rq.snapshot.active);
        try testing.expectEqual(file.CatchUpOutcome.protocol_error, rq.last_failure);
        try testing.expectEqual(sends_before_bad, entry.seq_abs);
    }
}

test "phase 6 snapshot timeout link loss isolation and no-snapshot rotate with backoff" {
    const testing = std.testing;

    // Single peer timeout clears partial buffers and retries after backoff.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const log_host: u8 = 1;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        const timeout_ns: u64 = @intCast(@max(replica.cfg.cluster.?.handshake_timeout.value(), 0));

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = 0x400 },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expect(rq.snapshot.active);

        // Put partial bytes in the dump buffer then time out.
        var hdr_buf: [snapshot_transfer.HEADER_LEN]u8 = undefined;
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, 0x400, 8);
        const hdr_len = try snapshot_transfer.encodeHeader(&hdr_buf, header);
        try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 0, .{ .snapshot = .{
            .data = hdr_buf[0..hdr_len],
            .final = false,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 1, .{ .snapshot = .{
            .data = "part",
            .final = false,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(@as(usize, 4), rq.snapshot.dump.items.len);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const part_commit = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, part_commit.op);
        try testing.expectEqual(@as(u32, 1), part_commit.seq_id);
        const snap_deadline = rq.snapshot.deadline_ns;
        file.catchUpTickAt(&replica.frame, snap_deadline + 1);
        try testing.expect(!rq.snapshot.active);
        try testing.expect(rq.snapshot.dump.items.len == 0);
        try testing.expect(rq.snapshot.log_buffer == null);
        try testing.expectEqual(file.CatchUpOutcome.timeout, rq.last_failure);
        try testing.expect(rq.round_exhausted);
        try testing.expect(rq.tried[0] & (1 << log_host) != 0);
        try testing.expect(rq.next_attempt_ns > snap_deadline);
        try testing.expectEqual(@as(u128, 0), replica.sets[log_host].state);

        // After backoff the ordinary request is retried.
        file.catchUpTickAt(&replica.frame, rq.next_attempt_ns);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const retry = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, retry.op);
        _ = timeout_ns;
    }

    // Link loss cancels an active snapshot transfer and keeps local state.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const log_host: u8 = 1;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = 0x410 },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expect(rq.snapshot.active);
        entry.state = .none;
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try testing.expect(!rq.snapshot.active);
        try testing.expectEqual(file.CatchUpOutcome.link_lost, rq.last_failure);
        try testing.expectEqual(@as(u128, 0), replica.sets[log_host].state);
    }

    // Isolation of the source peer cancels the active snapshot transfer.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const log_host: u8 = 1;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = 0x420 },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expect(rq.snapshot.active);

        const got = try replica.logic.logs[0].registry.getOrPut(.{ .host = 1, .epoch = 0 });
        got.value_ptr.* = .{ .host = 1, .epoch = 0, .slice = 0, .decided = true };
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try testing.expect(!rq.snapshot.active);
        try testing.expectEqual(file.CatchUpOutcome.isolation, rq.last_failure);
        try testing.expect(rq.tried[0] & (@as(u64, 1) << log_host) != 0);
        try testing.expectEqual(@as(u128, 0), replica.sets[log_host].state);
    }

    // No-snapshot delivery_failure rotates to the next peer and a single peer
    // stays on bounded wheel backoff rather than sticking.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        defer testing.allocator.free(dir);
        var f: WideSurvivorFixture = undefined;
        try f.init(dir, 0, 0, 1);
        defer f.deinit();
        const now = zigring.monotonicNs();
        const e1 = try f.attachHealthy(1, now);
        const e2 = try f.attachHealthy(2, now);
        const log_host: u8 = 3;
        const deadline = now + 5 * std.time.ns_per_s;
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

        file.queueCatchUpLog(&f.frame, log_host);
        file.catchUpTickAt(&f.frame, now);
        try testing.expect(file.pumpSends(&f.frame, e1, deadline));
        _ = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
        try pushDeliverResponseFrame(e1, 0, log_host, 0, .{ .out_of_date = .{ .state_id = 0x500 } });
        file.drainFrames(&f.frame, e1);
        const rq = &f.frame.requester.?.logs[log_host];
        try testing.expect(rq.snapshot.active);
        try testing.expectEqual(@as(u8, 1), rq.snapshot.peer);
        try testing.expect(file.pumpSends(&f.frame, e1, deadline));
        const snap_req = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT, snap_req.op);

        // no_snapshot from peer 1 rotates to peer 2 with an ordinary log
        // request from the unchanged frontier.
        try pushDeliverSnapshotResponseFrame(e1, e1.delivered, log_host, 0, .{
            .delivery_failure = .{ .diag = "no_snapshot" },
        });
        file.drainFrames(&f.frame, e1);
        try testing.expectEqual(file.CatchUpOutcome.delivery_failure, rq.last_failure);
        try testing.expectEqualStrings("no_snapshot", rq.diag());
        try testing.expect(rq.tried[0] & (1 << 1) != 0);
        try testing.expect(!rq.snapshot.active);
        try testing.expect(rq.session.active);
        try testing.expectEqual(@as(u8, 2), rq.session.peer);
        try testing.expect(file.pumpSends(&f.frame, e2, deadline));
        const log_req2 = try readSentCatchFrame(f.peer_fds[2], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, log_req2.op);

        // Peer 2 answers out_of_date ahead, so it receives the snapshot
        // request and then fails with no_snapshot as well.
        try pushDeliverResponseFrame(e2, e2.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = 0x500 },
        });
        file.drainFrames(&f.frame, e2);
        try testing.expect(rq.snapshot.active);
        try testing.expectEqual(@as(u8, 2), rq.snapshot.peer);
        try testing.expect(file.pumpSends(&f.frame, e2, deadline));
        const snap_req2 = try readSentCatchFrame(f.peer_fds[2], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT, snap_req2.op);
        try pushDeliverSnapshotResponseFrame(e2, e2.delivered, log_host, 0, .{
            .delivery_failure = .{ .diag = "no_snapshot" },
        });
        file.drainFrames(&f.frame, e2);
        try testing.expect(!rq.snapshot.active);
        try testing.expect(rq.round_exhausted);
        try testing.expect(rq.backoff_ns >= cluster_transport.RETRY_MIN);
        try testing.expect(rq.next_attempt_ns > 0);
        const retry_at = rq.next_attempt_ns;
        file.catchUpTickAt(&f.frame, retry_at);
        try testing.expect(file.pumpSends(&f.frame, e1, deadline));
        const retry = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, retry.op);
    }
}

test "phase 6 snapshot requester one active transfer ignores non-source and wrong-host responses" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);
    var f: WideSurvivorFixture = undefined;
    try f.init(dir, 0, 0, 1);
    defer f.deinit();
    const now = zigring.monotonicNs();
    const e1 = try f.attachHealthy(1, now);
    const e2 = try f.attachHealthy(2, now);
    const log_host: u8 = 3;
    const deadline = now + 5 * std.time.ns_per_s;
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;

    file.queueCatchUpLog(&f.frame, log_host);
    file.catchUpTickAt(&f.frame, now);
    try testing.expect(file.pumpSends(&f.frame, e1, deadline));
    _ = try readSentCatchFrame(f.peer_fds[1], &frame_buf);
    try pushDeliverResponseFrame(e1, 0, log_host, 0, .{ .out_of_date = .{ .state_id = 0x600 } });
    file.drainFrames(&f.frame, e1);
    const rq = &f.frame.requester.?.logs[log_host];
    try testing.expect(rq.snapshot.active);
    try testing.expect(file.pumpSends(&f.frame, e1, deadline));
    _ = try readSentCatchFrame(f.peer_fds[1], &frame_buf);

    // A snapshot response from a non-source peer is ignored before any
    // validation or buffering; exactly one transfer remains active.
    var hdr_buf: [snapshot_transfer.HEADER_LEN]u8 = undefined;
    const header = snapshotHeaderFor(log_host, f.frame.index_idx, 0x600, 0);
    const hdr_len = try snapshot_transfer.encodeHeader(&hdr_buf, header);
    try pushDeliverSnapshotResponseFrame(e2, e2.delivered, log_host, 0, .{ .snapshot = .{
        .data = hdr_buf[0..hdr_len],
        .final = false,
    } });
    file.drainFrames(&f.frame, e2);
    try testing.expect(rq.snapshot.active);
    try testing.expectEqual(@as(u8, 1), rq.snapshot.peer);
    try testing.expectEqual(@as(u32, 0), rq.snapshot.seq_id);
    try testing.expect(rq.snapshot.awaiting_response);
    try testing.expect(rq.snapshot.header == null);
    try testing.expect(rq.snapshot.dump.items.len == 0);

    // A response naming a different log host is also unsolicited and ignored.
    try pushDeliverSnapshotResponseFrame(e1, e1.delivered, 2, 0, .{ .snapshot = .{
        .data = hdr_buf[0..hdr_len],
        .final = false,
    } });
    file.drainFrames(&f.frame, e1);
    try testing.expect(rq.snapshot.active);
    try testing.expectEqual(@as(u32, 0), rq.snapshot.seq_id);
    try testing.expect(rq.snapshot.header == null);
}

test "phase 6 snapshot adoption failure stale own_state_busy and cancellation" {
    const testing = std.testing;

    // Adoption failure before commit discards the transfer, releases the job
    // and rotates with backoff.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const log_host: u8 = 1;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        try replica.ctrl.ensureIndexDir(0);
        _ = try openPairWriter(&replica.ctrl, log_host, 0, 0x42);
        const state_y: u128 = 0x600;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = state_y },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];

        try sendSnapshotHeaderResponse(&replica, entry, outward[1], log_host, header);
        try sendSnapshotDumpResponses(&replica, entry, outward[1], log_host, dump);

        replica.ctrl.test_fail_adoption_step = .snapshot_write;
        const task = try popSnapshotAdoptTask(&replica);
        try runSnapshotAdoptionElephant(&replica, task);
        replica.ctrl.test_fail_adoption_step = .none;
        const job = replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx).?;
        try testing.expectEqual(resources.SnapshotAdoptionPhase.failed, job.phase);
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try testing.expect(!rq.snapshot.active);
        try testing.expect(replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx) == null);
        try testing.expectEqual(file.CatchUpOutcome.delivery_failure, rq.last_failure);
        try testing.expectEqual(@as(u128, 0), replica.sets[log_host].state);
        try testing.expect(rq.round_exhausted);
    }

    // Install rejection (stale Y during adoption) releases the job and keeps
    // state unchanged while rotating.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const log_host: u8 = 1;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        try replica.ctrl.ensureIndexDir(0);
        _ = try openPairWriter(&replica.ctrl, log_host, 0, 0x43);
        const state_y: u128 = 0x700;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = state_y },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];

        try sendSnapshotHeaderResponse(&replica, entry, outward[1], log_host, header);
        try sendSnapshotDumpResponses(&replica, entry, outward[1], log_host, dump);
        const task = try popSnapshotAdoptTask(&replica);
        try runSnapshotAdoptionElephant(&replica, task);
        replica.frame.snap.pumpAdoptions(replica.frame.host());
        try testing.expectEqual(resources.SnapshotAdoptionPhase.switched, replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx).?.phase);

        // The local frontier advanced while adoption was outstanding.
        replica.sets[log_host].applied[log_host] = state_y;
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try testing.expect(!rq.snapshot.active);
        try testing.expect(replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx) == null);
        try testing.expectEqualStrings("stale", rq.diag());
        try testing.expectEqual(file.CatchUpOutcome.delivery_failure, rq.last_failure);
        try testing.expect(rq.wanted);
        try testing.expectEqual(state_y, replica.sets[log_host].applied[log_host]);
    }

    // own_state_busy on own host sets the diagnostic, keeps backoff, releases
    // the job and restores ordinary catch-up.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(1);
        defer replica.deinit();
        const own: u8 = 1;
        const peer: u8 = 0;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(peer, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        try replica.ctrl.ensureIndexDir(0);
        _ = try openPairWriter(&replica.ctrl, own, 0, 0x44);
        const state_y: u128 = 0x800;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(own, replica.frame.index_idx, state_y, dump.len);

        file.queueCatchUpLog(&replica.frame, own);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, own, 0, .{
            .out_of_date = .{ .state_id = state_y },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[own];

        try sendSnapshotHeaderResponse(&replica, entry, outward[1], own, header);
        try sendSnapshotDumpResponses(&replica, entry, outward[1], own, dump);
        const task = try popSnapshotAdoptTask(&replica);
        try runSnapshotAdoptionElephant(&replica, task);
        replica.frame.snap.pumpAdoptions(replica.frame.host());
        try testing.expectEqual(resources.SnapshotAdoptionPhase.switched, replica.ctrl.snapshotAdoptionFor(own, replica.frame.index_idx).?.phase);

        const handle = try replica.frame.ring.wheel.?.add_value(0x77);
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try testing.expect(!rq.snapshot.active);
        try testing.expect(replica.ctrl.snapshotAdoptionFor(own, replica.frame.index_idx) == null);
        try testing.expectEqualStrings("own_state_busy", rq.diag());
        try testing.expect(rq.tried[0] & (1 << peer) != 0);
        try testing.expect(rq.next_attempt_ns > 0);
        try testing.expectEqual(@as(u128, 0), replica.sets[own].state);
        replica.frame.ring.wheel.?.delete_by_index(handle);

        file.catchUpTickAt(&replica.frame, rq.next_attempt_ns);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        const resumed = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, resumed.op);
        try testing.expectEqual(own, resumed.host_id);
    }

    // Link loss during adoption cancels the transfer without installing or
    // corrupting the committed durable files.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const log_host: u8 = 1;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        try replica.ctrl.ensureIndexDir(0);
        _ = try openPairWriter(&replica.ctrl, log_host, 0, 0x45);
        const state_y: u128 = 0x900;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = state_y },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];

        try sendSnapshotHeaderResponse(&replica, entry, outward[1], log_host, header);
        try sendSnapshotDumpResponses(&replica, entry, outward[1], log_host, dump);
        const task = try popSnapshotAdoptTask(&replica);
        try testing.expectEqual(resources.SnapshotAdoptionPhase.elephant, replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx).?.phase);

        entry.state = .none;
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try testing.expect(!rq.snapshot.active);
        try testing.expect(rq.snapshot.dump.items.len == 0);
        try testing.expectEqual(file.CatchUpOutcome.link_lost, rq.last_failure);
        try testing.expectEqual(@as(u128, 0), replica.sets[log_host].state);

        // The elephant result is authoritative for disk/recovery; the
        // cancelled transfer neither installs nor corrupts the committed files.
        try runSnapshotAdoptionElephant(&replica, task);
        replica.frame.snap.pumpAdoptions(replica.frame.host());
        const job = replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx).?;
        try testing.expectEqual(resources.SnapshotAdoptionPhase.switched, job.phase);
        try testing.expectEqual(@as(u128, 0), replica.sets[log_host].state);
        const entries = (try replica.ctrl.loadRegistry(0)).?;
        defer replica.ctrl.freeRegistry(entries);
        try testing.expectEqual(state_y, resources.Controller.lastLineFor(entries, log_host).?.state);
        replica.ctrl.snapshotAdoptionSlot(log_host, replica.frame.index_idx).* = null;
        replica.ctrl.releaseSnapshotAdoptionJob(job);
    }

    // Epoch reset during adoption cancels the transfer as well.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const log_host: u8 = 1;
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(1, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        try replica.ctrl.ensureIndexDir(0);
        _ = try openPairWriter(&replica.ctrl, log_host, 0, 0x46);
        const state_y: u128 = 0xa00;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = state_y },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];

        try sendSnapshotHeaderResponse(&replica, entry, outward[1], log_host, header);
        try sendSnapshotDumpResponses(&replica, entry, outward[1], log_host, dump);
        const task = try popSnapshotAdoptTask(&replica);
        replica.logic.pending_epoch_reset = log_host;
        replica.logic.flushPendingEpochReset(log_host);
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try testing.expect(!rq.snapshot.active);
        try testing.expect(rq.snapshot.log_buffer == null);
        try testing.expectEqual(@as(u128, 0), replica.sets[log_host].state);
        const job = replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx).?;
        replica.ctrl.snapshotAdoptionSlot(log_host, replica.frame.index_idx).* = null;
        replica.ctrl.releaseSnapshotAdoptionJob(job);
        _ = task;
    }
}

/// Relays one frame currently readable on `from_fd` into the receiver's
/// reorder buffer, preserving arrival order across real socket writes.
fn relaySocketFrameToPeer(
    from_fd: posix.fd_t,
    to_entry: *cluster_transport.LinkEntry,
    abs: *u64,
) !bool {
    var fds = [_]posix.pollfd{.{
        .fd = from_fd,
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    const ready = try posix.poll(&fds, 0);
    if (ready == 0) return false;
    if ((fds[0].revents & posix.POLL.IN) == 0) return false;
    var buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const len = try file.readFrame(from_fd, &buf);
    try to_entry.reorder.push(abs.*, buf[0..len]);
    abs.* += 1;
    return true;
}

test "phase 8 two-index socket end-to-end snapshot transfer and log catch-up" {
    const testing = std.testing;

    const socks = try socketPair();
    var requester: SnapshotReplicaFixture = undefined;
    try requester.init(0);
    defer {
        file.teardownLinks(&requester.frame);
        requester.deinit();
    }
    var responder: SnapshotReplicaFixture = undefined;
    try responder.init(1);
    defer {
        file.teardownLinks(&responder.frame);
        responder.deinit();
    }
    requester.logic.lifecycle = consensus_driver.LifecycleEmitter.init(requester.logger, 1, 0);

    const log_host: u8 = 1;
    const req_entry = try requester.attach(1, .{ socks[0], socks[1] });
    const resp_entry = try responder.attach(0, .{ socks[1], socks[0] });
    try requester.ctrl.ensureIndexDir(0);
    _ = try openPairWriter(&requester.ctrl, log_host, 0, 0x40);

    const state_y: u128 = 0x2101;
    var payload: [5000]u8 = undefined;
    for (&payload, 0..) |*byte, idx| byte.* = @truncate((idx * 13 + 5) % 251);
    const dump = try buildSnapshotDumpWith(&responder.ctrl, .{
        .state_id = state_y,
        .create_session = .{ .id = 0x2100, .payload = &payload },
    });
    defer testing.allocator.free(dump);
    try testing.expect(dump.len > snapshot_transfer.DUMP_CHUNK_MAX);
    const records = [_]snapshot_transfer.TestWalRecord{
        .{ .slice = state_y + 1, .position = 1, .status = .committed, .op = .nop },
    };
    var paths = try installSnapshotSourceFor(
        &responder.ctrl,
        &responder.frame,
        log_host,
        state_y,
        state_y,
        dump,
        &records,
    );
    defer paths.deinit(testing.allocator);

    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodePhase5CatchUpBody(.nop, &nop_buf);
    var stream_buf: [cluster_transport.LOG_STREAM_BODY_MAX + 64]u8 = undefined;
    const log_record_len = try cluster_transport.encodeLogStreamRecord(&stream_buf, .{
        .slice = state_y + 1,
        .status = .committed,
        .body = nop_body,
    });

    var capture = try StartupLogCapture.begin();
    defer capture.cancel();

    file.queueCatchUpLog(&requester.frame, log_host);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    var a_to_b: u64 = 0;
    var b_to_a: u64 = 0;
    var gap_forced = false;
    var adoption_done = false;
    var settle_rounds: usize = 0;
    var iterations: usize = 0;
    const rq = &requester.frame.requester.?.logs[log_host];
    while (iterations < 50000) : (iterations += 1) {
        if (zigring.monotonicNs() >= deadline) return error.TwoIndexSocketTimeout;
        file.catchUpTickAt(&requester.frame, zigring.monotonicNs());
        if (!file.pumpSends(&requester.frame, req_entry, deadline)) return error.RequesterSendTimeout;
        if (!file.pumpSends(&responder.frame, resp_entry, deadline)) return error.ResponderSendTimeout;

        const req_fd = res_handle.borrow(&req_entry.fd);
        const resp_fd = res_handle.borrow(&resp_entry.fd);
        // A writes on req_fd (readable on resp_fd) and B writes on resp_fd
        // (readable on req_fd); relay each real wire frame to its receiver.
        while (try relaySocketFrameToPeer(resp_fd, resp_entry, &a_to_b)) {}
        while (try relaySocketFrameToPeer(req_fd, req_entry, &b_to_a)) {}

        file.drainFrames(&requester.frame, req_entry);
        file.drainFrames(&responder.frame, resp_entry);

        // Mark one known log tail above Y so the install sees a remaining gap
        // and resumes ordinary OP_DELIVER_LOG over the same socket.
        if (rq.snapshot.active and !rq.snapshot.adoption_started and !gap_forced) {
            rq.to_state_id = state_y + 1;
            gap_forced = true;
        }
        if (rq.snapshot.adoption_started and !adoption_done) {
            if (!file.pumpSends(&requester.frame, req_entry, deadline)) return error.RequesterSendTimeout;
            const task = try popSnapshotAdoptTask(&requester);
            try runSnapshotAdoptionElephant(&requester, task);
            requester.frame.snap.pumpAdoptions(requester.frame.host());
            adoption_done = true;
        }
        if (rq.completed and !rq.session.active and !rq.snapshot.active) {
            settle_rounds += 1;
            if (settle_rounds >= 2) break;
        }
        std.atomic.spinLoopHint();
    }
    try testing.expect(iterations < 50000);
    const resp_session = file.responderSnapshotSessionFor(&responder.frame, resp_entry, log_host) orelse return error.MissingSnapshotSession;
    try testing.expect(!resp_session.active);
    try testing.expect(!resp_session.snapshot_fd.isHeld());

    // Installed snapshot state and the resumed log record both reached the
    // target, with the real wire delivering header/chunks/commits/empty log.
    try testing.expectEqual(state_y, requester.sets[log_host].state);
    try testing.expect(requester.sets[log_host].sessions.get(0x2100) != null);
    try testing.expectEqual(state_y + 1, requester.sets[log_host].applied[log_host]);
    try testing.expectEqual(@as(u64, state_y + 2), requester.logic.logs[log_host].status.tail);
    try testing.expectEqual(@as(u64, state_y + 1), requester.logic.logs[log_host].applied_head);
    try testing.expect(rq.completed);
    try testing.expect(!rq.wanted);
    try testing.expectEqual(@as(u64, 1), rq.records);
    try testing.expectEqual(@as(u64, @intCast(dump.len + log_record_len)), rq.bytes);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const log_records = try parseStartupLogRecords(text);
    defer freeStartupLogRecords(log_records);
    try testing.expectEqual(@as(usize, 1), countCatchUpEvents(log_records, "catch_up_started"));
    try testing.expectEqual(@as(usize, 0), countCatchUpEvents(log_records, "catch_up_failed"));
    try testing.expectEqual(@as(usize, 1), countCatchUpEvents(log_records, "catch_up_completed"));
    // Only the existing catch-up event vocabulary appears; no phase field or
    // new event type is introduced by the snapshot phase.
    var progress_with_snapshot_bytes: usize = 0;
    for (log_records) |*record| {
        const event = record.eventName() orelse continue;
        if (!std.mem.startsWith(u8, event, "catch_up_")) continue;
        try testing.expect(
            std.mem.eql(u8, event, "catch_up_started") or
                std.mem.eql(u8, event, "catch_up_progress") or
                std.mem.eql(u8, event, "catch_up_completed") or
                std.mem.eql(u8, event, "catch_up_failed"),
        );
        try testing.expect(record.field("phase") == null);
        if (std.mem.eql(u8, event, "catch_up_progress") and
            record.number("bytes") == @as(u64, @intCast(dump.len)))
        {
            progress_with_snapshot_bytes += 1;
        }
    }
    try testing.expect(progress_with_snapshot_bytes >= 1);
    const completed = findCatchUpEvent(log_records, "catch_up_completed", 0) orelse return error.MissingEvent;
    try testing.expectEqualStrings("caught_up", completed.text("outcome") orelse return error.MissingField);
    try testing.expectEqual(@as(u64, 1), completed.number("records") orelse return error.MissingField);
    try testing.expectEqual(
        @as(u64, @intCast(dump.len + log_record_len)),
        completed.number("bytes") orelse return error.MissingField,
    );
    try testing.expectEqualStrings("0", completed.text("from_state_id") orelse return error.MissingField);
    var to_buf: [39]u8 = undefined;
    try testing.expectEqualStrings(
        std.fmt.bufPrint(&to_buf, "{d}", .{state_y + 1}) catch unreachable,
        completed.text("to_state_id") orelse return error.MissingField,
    );
    try expectRecordExactKeys(completed, &.{
        "event",
        "ring_idx",
        "index_idx",
        "log_host_id",
        "outcome",
        "records",
        "bytes",
        "from_state_id",
        "to_state_id",
    });
}

// ============================================================================
// Phase 7: lifecycle, anti-stall, and cleanup hardening
// ============================================================================

const Phase7Sides = struct {
    session: *file.SnapshotResponderSession,
    pinned_fd: posix.fd_t,
    paths: SnapshotPaths,

    fn deinit(self: *Phase7Sides) void {
        self.paths.deinit(std.testing.allocator);
    }
};

/// Primes both halves of a snapshot exchange on one link: a live responder
/// session holding a pinned dump fd/header exchange, and an active requester
/// transfer that has accepted a header and a partial dump chunk (so its dump
/// and log-phase buffers are allocated and non-empty).
fn primePhase7Sides(
    replica: *file.ReplicaFixture,
    entry: *cluster_transport.LinkEntry,
    peer_fd: posix.fd_t,
    log_host: u8,
) !Phase7Sides {
    const testing = std.testing;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    const source_state: u128 = 0x901;
    const dump = try buildSnapshotDump(replica, "phase7 lifecycle source");
    defer testing.allocator.free(dump);
    var paths = try installSnapshotSource(replica, log_host, source_state, source_state, dump, &.{});
    errdefer paths.deinit(testing.allocator);

    try sendAndDrainSnapshotRequest(replica, entry, log_host);
    const session = file.responderSnapshotSessionFor(&replica.frame, entry, log_host) orelse
        return error.MissingSnapshotSession;
    const pinned_fd = res_handle.borrow(&session.snapshot_fd);
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const header_reply = try readPumpedSnapshotReply(replica, entry, peer_fd, &frame_buf);
    try testing.expectEqual(SnapshotReplyKind.snapshot, header_reply.kind);
    try testing.expectEqual(@as(u32, 0), header_reply.seq_id);

    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    var catch_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const log_req = try readSentCatchFrame(peer_fd, &catch_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_LOG, log_req.op);

    const remote_state: u128 = 0x999;
    try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
        .out_of_date = .{ .state_id = remote_state },
    });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const snapshot_req = try readSentCatchFrame(peer_fd, &catch_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT, snapshot_req.op);
    const rq = &replica.frame.requester.?.logs[log_host];
    try testing.expect(rq.snapshot.active);

    var hdr_buf: [snapshot_transfer.HEADER_LEN]u8 = undefined;
    const response_header = snapshotHeaderFor(log_host, replica.frame.index_idx, remote_state, 8);
    const hdr_len = try snapshot_transfer.encodeHeader(&hdr_buf, response_header);
    try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 0, .{ .snapshot = .{
        .data = hdr_buf[0..hdr_len],
        .final = false,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const header_commit = try readSentCatchFrame(peer_fd, &catch_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, header_commit.op);
    try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 1, .{ .snapshot = .{
        .data = "part",
        .final = false,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    const part_commit = try readSentCatchFrame(peer_fd, &catch_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, part_commit.op);
    try testing.expectEqual(@as(usize, 4), rq.snapshot.dump.items.len);
    try testing.expect(rq.snapshot.log_buffer != null);

    return .{ .session = session, .pinned_fd = pinned_fd, .paths = paths };
}

fn expectPhase7RequesterCleaned(replica: *file.ReplicaFixture, log_host: u8) !void {
    const testing = std.testing;
    const rq = &replica.frame.requester.?.logs[log_host];
    try testing.expect(!rq.snapshot.active);
    try testing.expect(rq.snapshot.dump.items.len == 0);
    try testing.expect(rq.snapshot.log_buffer == null);
}

/// The responder snapshot table may be freed outright (link reset) or merely
/// emptied in place (shutdown), so this checks the descriptor closure only and
/// leaves session-pointer checks to the caller that knows which path ran.
fn expectPhase7SidesCleaned(replica: *file.ReplicaFixture, sides: *Phase7Sides, log_host: u8) !void {
    try expectPhase7RequesterCleaned(replica, log_host);
    try std.testing.expect(file.fdClosed(sides.pinned_fd));
}

fn stepPhase7ShutdownDemand(replica: *file.ReplicaFixture, result: u32) !void {
    const ctrl = &replica.ctrl;
    try ctrl.init_ring.ring.pushMsgRingFd(
        ctrl.rings[1].ring.fd,
        messages.ShutdownDemandIdx,
        result,
        .{},
    );
    const cqe = file.cqeBefore(&ctrl.rings[1].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.ShutdownDemandCqeTimeout;
    try std.testing.expectEqual(messages.ShutdownDemandIdx, cqe.taskIdx());
    file.stepCQE(&replica.frame, cqe);
}

test "phase 7 snapshot link death replacement silence and isolation clean both sides mid-stream" {
    const testing = std.testing;
    const log_host: u8 = 1;

    // Link death while both sides are mid-stream.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);
        var sides = try primePhase7Sides(&replica, entry, outward[1], log_host);
        defer sides.deinit();

        file.killLinkAt(&replica.frame, entry, "phase7 link death", zigring.monotonicNs());
        try expectPhase7SidesCleaned(&replica, &sides, log_host);
        try testing.expect(entry.runtime_state == null);
        try testing.expectEqual(cluster_transport.LinkState.none, entry.state);
    }

    // Connection replacement via a parked candidate promoted on probe timeout.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);
        var sides = try primePhase7Sides(&replica, entry, outward[1], log_host);
        defer sides.deinit();

        const cand = try socketPair();
        defer _ = std.os.linux.close(cand[1]);
        const old_epoch = entry.epoch;
        file.onPeerLink(&replica.frame, .{
            .fd = cand[0],
            .host_idx = log_host,
            .index_idx = 0,
            .version = cluster_transport.VERSION,
            .ring_ops_exponent = replica.cfg.ring_ops_exponent,
            .source_ok = true,
        });
        try testing.expectEqual(cluster_transport.LinkState.parked, entry.candidate_state);
        const predicate_task = entry.predicate_task orelse return error.MissingPredicateTimer;
        replica.ctrl.rings[1].slots.del(predicate_task);
        file.onPredicateTimeout(&replica.frame, entry, .{
            .task_idx = predicate_task,
            .link = .{ .host_idx = log_host, .epoch = old_epoch },
        });

        try expectPhase7SidesCleaned(&replica, &sides, log_host);
        try testing.expect(entry.runtime_state == null);
        try testing.expectEqual(cluster_transport.LinkState.greeting, entry.state);
        try testing.expectEqual(cand[0], res_handle.borrow(&entry.fd));
        try testing.expectEqual(old_epoch +% 1, entry.epoch);

        // Let the greeting send complete so the fixture leaves no queued arm.
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        while (entry.state != .up) {
            const cqe = file.cqeBefore(&replica.ctrl.rings[1].ring, deadline) orelse return error.CqeTimeout;
            file.stepCQE(&replica.frame, cqe);
        }
    }

    // Silence sweep cancels both sides once the isolation window elapses.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);
        var sides = try primePhase7Sides(&replica, entry, outward[1], log_host);
        defer sides.deinit();

        const window_ns: u64 = @intCast(replica.cfg.isolation_window_ms.value());
        const seen = entry.last_seen_ns orelse return error.MissingLiveness;
        file.sweepLinkSilence(&replica.frame, seen + window_ns);
        try testing.expect(entry.silent);
        try expectPhase7SidesCleaned(&replica, &sides, log_host);
        try testing.expect(entry.runtime_state == null);
    }

    // Isolation registry entry cancels both sides on the next catch-up pass.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);
        var sides = try primePhase7Sides(&replica, entry, outward[1], log_host);
        defer sides.deinit();

        const got = try replica.logic.logs[0].registry.getOrPut(.{ .host = log_host, .epoch = 0 });
        got.value_ptr.* = .{ .host = log_host, .epoch = 0, .slice = 0, .decided = true };
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try expectPhase7SidesCleaned(&replica, &sides, log_host);
        try testing.expect(entry.runtime_state == null);
        try testing.expect(!replica.frame.requester.?.logs[log_host].snapshot.active);
    }
}

test "phase 7 snapshot soft and hard shutdown cancel active responder and requester sessions" {
    const testing = std.testing;
    const log_host: u8 = 1;

    // Soft demand cancels both snapshot sides immediately and frees buffers/fds.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);
        var sides = try primePhase7Sides(&replica, entry, outward[1], log_host);
        defer sides.deinit();

        try stepPhase7ShutdownDemand(&replica, messages.SoftShutdownMsgResult);
        try testing.expect(replica.frame.soft_draining);
        try testing.expect(replica.frame.snapshot_transfers_closed);
        try expectPhase7SidesCleaned(&replica, &sides, log_host);
        const stopped = file.responderSnapshotSessionFor(&replica.frame, entry, log_host).?;
        try testing.expect(!stopped.active);
        try testing.expect(!stopped.snapshot_fd.isHeld());
        try testing.expect(stopped.wal_path == null);
        try testing.expect(!replica.frame.stopping);
    }

    // Hard demand cancels both sides immediately too, before the loop exits.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);
        var sides = try primePhase7Sides(&replica, entry, outward[1], log_host);
        defer sides.deinit();

        try stepPhase7ShutdownDemand(&replica, messages.HardShutdownMsgResult);
        try testing.expect(replica.frame.stopping);
        try testing.expect(replica.frame.snapshot_transfers_closed);
        try expectPhase7SidesCleaned(&replica, &sides, log_host);
        const stopped = file.responderSnapshotSessionFor(&replica.frame, entry, log_host).?;
        try testing.expect(!stopped.active);
        try testing.expect(!stopped.snapshot_fd.isHeld());
        try testing.expect(stopped.wal_path == null);

        // A peer snapshot request after shutdown is consumed without pinning a
        // new descriptor or starting a stream.
        const sent_before = entry.seq_abs;
        const delivered_before = entry.delivered;
        try pushDeliverSnapshotFrame(entry, entry.delivered, log_host);
        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(delivered_before + 1, entry.delivered);
        try testing.expectEqual(sent_before, entry.seq_abs);
        const remaining = file.responderSnapshotSessionFor(&replica.frame, entry, log_host);
        try testing.expect(remaining == null or !remaining.?.active);
    }
}

test "phase 7 requester snapshot backpressure at every send point recovers without duplication or leaks" {
    const testing = std.testing;

    var replica: SnapshotReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const log_host: u8 = 1;
    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(1, outward);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;

    try replica.ctrl.ensureIndexDir(0);
    _ = try openPairWriter(&replica.ctrl, log_host, 0, 0x47);
    const state_y: u128 = 0xb00;
    var payload: [5000]u8 = undefined;
    @memset(&payload, 0x7c);
    const dump = try buildSnapshotDumpWith(&replica.ctrl, .{
        .state_id = state_y,
        .create_session = .{ .id = 0xaf0, .payload = &payload },
    });
    defer testing.allocator.free(dump);
    try testing.expect(dump.len > snapshot_transfer.DUMP_CHUNK_MAX);
    const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    _ = try readSentCatchFrame(outward[1], &frame_buf);
    const rq = &replica.frame.requester.?.logs[log_host];

    // Backpressure on the snapshot request itself: the phase switches, no
    // frame is lost or duplicated, and the wheel retries the same request.
    setAllSnapshotSendBusy(entry, true);
    const sends_before_request = entry.seq_abs;
    try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
        .out_of_date = .{ .state_id = state_y },
    });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(rq.snapshot.active);
    try testing.expect(rq.snapshot.request_send_pending);
    try testing.expect(!rq.snapshot.awaiting_response);
    try testing.expectEqual(sends_before_request, entry.seq_abs);
    file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
    try testing.expect(rq.snapshot.request_send_pending);
    try testing.expectEqual(sends_before_request, entry.seq_abs);
    setAllSnapshotSendBusy(entry, false);
    file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    try testing.expectEqual(sends_before_request + 1, entry.seq_abs);
    const request = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT, request.op);
    try testing.expect(!rq.snapshot.request_send_pending);
    try testing.expect(rq.snapshot.awaiting_response);
    try testing.expectEqual(@as(u32, 0), rq.snapshot.seq_id);

    // Backpressure on the header commit.
    setAllSnapshotSendBusy(entry, true);
    var hdr_buf: [snapshot_transfer.HEADER_LEN]u8 = undefined;
    const hdr_len = try snapshot_transfer.encodeHeader(&hdr_buf, header);
    const sends_before_header_commit = entry.seq_abs;
    try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 0, .{ .snapshot = .{
        .data = hdr_buf[0..hdr_len],
        .final = false,
    } });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(rq.snapshot.commit_pending);
    try testing.expect(!rq.snapshot.awaiting_response);
    try testing.expectEqual(@as(u32, 0), rq.snapshot.seq_id);
    try testing.expectEqual(sends_before_header_commit, entry.seq_abs);
    file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
    try testing.expect(rq.snapshot.commit_pending);
    try testing.expectEqual(sends_before_header_commit, entry.seq_abs);
    setAllSnapshotSendBusy(entry, false);
    file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    try testing.expectEqual(sends_before_header_commit + 1, entry.seq_abs);
    const header_commit = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, header_commit.op);
    try testing.expectEqual(@as(u32, 0), header_commit.seq_id);
    try testing.expectEqual(@as(u32, 1), rq.snapshot.seq_id);

    // Backpressure on every dump-chunk commit, then the final `.log` commit.
    var cursor = snapshot_transfer.DumpCursor.init(@intCast(dump.len));
    var seq: u32 = 1;
    while (try snapshot_transfer.nextDumpChunk(dump, cursor)) |chunk| {
        setAllSnapshotSendBusy(entry, true);
        const sends_before = entry.seq_abs;
        try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, seq, .{ .snapshot = .{
            .data = chunk.bytes,
            .final = false,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(rq.snapshot.commit_pending);
        try testing.expectEqual(seq, rq.snapshot.commit_seq);
        try testing.expectEqual(seq, rq.snapshot.seq_id);
        try testing.expectEqual(sends_before, entry.seq_abs);
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try testing.expectEqual(sends_before, entry.seq_abs);
        setAllSnapshotSendBusy(entry, false);
        file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        try testing.expectEqual(sends_before + 1, entry.seq_abs);
        const commit = try readSentCatchFrame(outward[1], &frame_buf);
        try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, commit.op);
        try testing.expectEqual(seq, commit.seq_id);
        try testing.expect(!rq.snapshot.commit_pending);
        try testing.expectEqual(seq + 1, rq.snapshot.seq_id);
        cursor.offset = chunk.next_offset;
        seq += 1;
    }

    setAllSnapshotSendBusy(entry, true);
    const sends_before_final = entry.seq_abs;
    try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, seq, .{
        .log = .{ .data = "", .final = true },
    });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(rq.snapshot.commit_pending);
    try testing.expect(rq.snapshot.commit_final);
    try testing.expectEqual(seq, rq.snapshot.commit_seq);
    try testing.expectEqual(sends_before_final, entry.seq_abs);
    setAllSnapshotSendBusy(entry, false);
    file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    try testing.expectEqual(sends_before_final + 1, entry.seq_abs);
    const final_commit = try readSentCatchFrame(outward[1], &frame_buf);
    try testing.expectEqual(cluster_transport.OP_DELIVER_SNAPSHOT_COMMIT, final_commit.op);
    try testing.expectEqual(seq, final_commit.seq_id);
    try testing.expect(rq.snapshot.adoption_started);

    // The adopted dump installs cleanly and releases every buffer/job slot.
    const task = try popSnapshotAdoptTask(&replica);
    try runSnapshotAdoptionElephant(&replica, task);
    replica.frame.snap.pumpAdoptions(replica.frame.host());
    file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
    try testing.expectEqual(state_y, replica.sets[log_host].state);
    try testing.expect(!rq.snapshot.active);
    try testing.expect(rq.snapshot.dump.items.len == 0);
    try testing.expect(rq.snapshot.log_buffer == null);
    try testing.expect(replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx) == null);
    try testing.expectEqual(@as(usize, 0), replica.ctrl.snapshot_slots.inUseCount());
}

test "phase 7 snapshot wheel timeout awaits response commit and selection then stale frames after reset are ignored" {
    const testing = std.testing;
    const log_host: u8 = 1;

    // Timeout after path selection while the snapshot request cannot leave.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        try replica.ctrl.ensureIndexDir(0);
        _ = try openPairWriter(&replica.ctrl, log_host, 0, 0x48);
        const state_y: u128 = 0xc00;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];

        setAllSnapshotSendBusy(entry, true);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = state_y },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(rq.snapshot.active);
        try testing.expect(rq.snapshot.request_send_pending);
        const snap_deadline = rq.snapshot.deadline_ns;
        file.catchUpTickAt(&replica.frame, snap_deadline + 1);
        try testing.expect(!rq.snapshot.active);
        try testing.expect(rq.snapshot.dump.items.len == 0);
        try testing.expect(rq.snapshot.log_buffer == null);
        try testing.expectEqual(file.CatchUpOutcome.timeout, rq.last_failure);
        try testing.expectEqual(@as(u128, 0), replica.sets[log_host].state);
        setAllSnapshotSendBusy(entry, false);
    }

    // Timeout while awaiting the header response.
    {
        var replica: SnapshotReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);

        file.queueCatchUpLog(&replica.frame, log_host);
        file.catchUpTickAt(&replica.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = 0xd00 },
        });
        file.drainFrames(&replica.frame, entry);
        try testing.expect(file.pumpSends(&replica.frame, entry, zigring.monotonicNs() + 5 * std.time.ns_per_s));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expect(rq.snapshot.active);
        try testing.expect(rq.snapshot.awaiting_response);
        const snap_deadline = rq.snapshot.deadline_ns;
        file.catchUpTickAt(&replica.frame, snap_deadline + 1);
        try testing.expect(!rq.snapshot.active);
        try testing.expect(rq.snapshot.log_buffer == null);
        try testing.expectEqual(file.CatchUpOutcome.timeout, rq.last_failure);
        try testing.expect(rq.tried[0] & (@as(u64, 1) << log_host) != 0);
        try testing.expect(rq.next_attempt_ns > snap_deadline);
    }

    // Timeout while a data-chunk commit is backpressured.
    {
        var fx: SnapshotReplicaFixture = undefined;
        try fx.init(0);
        defer fx.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try fx.attach(log_host, outward);
        const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
        try fx.ctrl.ensureIndexDir(0);
        _ = try openPairWriter(&fx.ctrl, log_host, 0, 0x49);
        const state_y: u128 = 0xe00;
        const dump = try buildSnapshotDumpWith(&fx.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, fx.frame.index_idx, state_y, dump.len);

        file.queueCatchUpLog(&fx.frame, log_host);
        file.catchUpTickAt(&fx.frame, 1_000_000_000);
        try testing.expect(file.pumpSends(&fx.frame, entry, deadline));
        var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
            .out_of_date = .{ .state_id = state_y },
        });
        file.drainFrames(&fx.frame, entry);
        try testing.expect(file.pumpSends(&fx.frame, entry, deadline));
        _ = try readSentCatchFrame(outward[1], &frame_buf);
        const rq = &fx.frame.requester.?.logs[log_host];
        try sendSnapshotHeaderResponse(&fx, entry, outward[1], log_host, header);

        setAllSnapshotSendBusy(entry, true);
        const sends_before = entry.seq_abs;
        try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 1, .{ .snapshot = .{
            .data = "part",
            .final = false,
        } });
        file.drainFrames(&fx.frame, entry);
        try testing.expect(rq.snapshot.commit_pending);
        try testing.expect(rq.snapshot.dump.items.len != 0);
        try testing.expectEqual(sends_before, entry.seq_abs);
        const snap_deadline = rq.snapshot.deadline_ns;
        file.catchUpTickAt(&fx.frame, snap_deadline + 1);
        try testing.expect(!rq.snapshot.active);
        try testing.expect(!rq.snapshot.commit_pending);
        try testing.expect(rq.snapshot.dump.items.len == 0);
        try testing.expect(rq.snapshot.log_buffer == null);
        try testing.expectEqual(file.CatchUpOutcome.timeout, rq.last_failure);
        try testing.expectEqual(@as(u128, 0), fx.sets[log_host].state);
        setAllSnapshotSendBusy(entry, false);
    }

    // Stale snapshot response and commit after an install reset are ignored
    // with no reply and no state/buffer resurrection.
    {
        var replica: file.ReplicaFixture = undefined;
        try replica.init(0);
        defer replica.deinit();
        const outward = try socketPair();
        defer _ = std.os.linux.close(outward[1]);
        const entry = try replica.attach(log_host, outward);
        var sides = try primePhase7Sides(&replica, entry, outward[1], log_host);
        defer sides.deinit();

        const state_y: u128 = 0x700;
        const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
        defer testing.allocator.free(dump);
        const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);
        const result = file.installAdoptedSnapshot(&replica.frame, log_host, header, dump);
        try testing.expectEqual(file.SnapshotInstallResult.installed, result);
        try testing.expectEqual(state_y, replica.sets[log_host].state);

        // The install reset generation cleared both old sessions and buffers.
        const rq = &replica.frame.requester.?.logs[log_host];
        try testing.expect(!rq.snapshot.active);
        try testing.expect(rq.snapshot.log_buffer == null);
        try testing.expect(!sides.session.active);
        try testing.expect(!sides.session.snapshot_fd.isHeld());
        try testing.expect(file.fdClosed(sides.pinned_fd));

        const sent_before = entry.seq_abs;
        var stale_hdr: [snapshot_transfer.HEADER_LEN]u8 = undefined;
        const stale_len = try snapshot_transfer.encodeHeader(&stale_hdr, header);
        try pushDeliverSnapshotResponseFrame(entry, entry.delivered, log_host, 0, .{ .snapshot = .{
            .data = stale_hdr[0..stale_len],
            .final = false,
        } });
        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(sent_before, entry.seq_abs);
        try testing.expectEqual(state_y, replica.sets[log_host].state);

        const stale_commit_abs = entry.delivered;
        try pushSnapshotCommitFrame(entry, log_host, 0, stale_commit_abs);
        file.drainFrames(&replica.frame, entry);
        try testing.expectEqual(stale_commit_abs + 1, entry.delivered);
        try testing.expectEqual(sent_before, entry.seq_abs);
        try testing.expect(!sides.session.active);
        try testing.expectEqual(state_y, replica.sets[log_host].state);
        try testing.expect(rq.snapshot.dump.items.len == 0);
    }
}

test "phase 7 orphaned settled adoption jobs are reaped after a canceled transfer" {
    const testing = std.testing;

    var replica: SnapshotReplicaFixture = undefined;
    try replica.init(0);
    defer replica.deinit();

    const log_host: u8 = 1;
    const outward = try socketPair();
    defer _ = std.os.linux.close(outward[1]);
    const entry = try replica.attach(log_host, outward);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    try replica.ctrl.ensureIndexDir(0);
    _ = try openPairWriter(&replica.ctrl, log_host, 0, 0x4a);
    const state_y: u128 = 0xf00;
    const dump = try buildSnapshotDumpWith(&replica.ctrl, .{ .state_id = state_y });
    defer testing.allocator.free(dump);
    const header = snapshotHeaderFor(log_host, replica.frame.index_idx, state_y, dump.len);

    file.queueCatchUpLog(&replica.frame, log_host);
    file.catchUpTickAt(&replica.frame, 1_000_000_000);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    var frame_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    _ = try readSentCatchFrame(outward[1], &frame_buf);
    try pushDeliverResponseFrame(entry, entry.delivered, log_host, 0, .{
        .out_of_date = .{ .state_id = state_y },
    });
    file.drainFrames(&replica.frame, entry);
    try testing.expect(file.pumpSends(&replica.frame, entry, deadline));
    _ = try readSentCatchFrame(outward[1], &frame_buf);
    const rq = &replica.frame.requester.?.logs[log_host];

    try sendSnapshotHeaderResponse(&replica, entry, outward[1], log_host, header);
    try sendSnapshotDumpResponses(&replica, entry, outward[1], log_host, dump);
    const task = try popSnapshotAdoptTask(&replica);
    try testing.expect(replica.frame.requester.?.logs[log_host].snapshot.adoption_started);

    // The link loss cancels the requester while the elephant still owns the
    // adoption; its later settlement leaves a job nobody awaits.
    entry.state = .none;
    file.catchUpTickAt(&replica.frame, zigring.monotonicNs());
    try testing.expect(!rq.snapshot.active);
    try testing.expect(rq.snapshot.dump.items.len == 0);
    try testing.expect(rq.snapshot.log_buffer == null);

    try runSnapshotAdoptionElephant(&replica, task);
    replica.frame.snap.pumpAdoptions(replica.frame.host());
    const job = replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx).?;
    try testing.expectEqual(resources.SnapshotAdoptionPhase.switched, job.phase);

    file.reapSettledSnapshotAdoptions(&replica.frame);
    try testing.expect(replica.ctrl.snapshotAdoptionFor(log_host, replica.frame.index_idx) == null);
    try testing.expectEqual(@as(usize, 0), replica.ctrl.snapshot_slots.inUseCount());
    try testing.expectEqual(@as(u128, 0), replica.sets[log_host].state);
}
