//! Tests for `snapshot.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const zigring = @import("zigring");
const config = @import("config.zig");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");
const logging = @import("logging.zig");
const messages = @import("messages.zig");
const state = @import("state.zig");
const wal = @import("wal.zig");
const cross_task = @import("cross_task.zig");
const binary = @import("binary.zig");
const consensus_driver = @import("consensus_driver.zig");
const snapshot_transfer = @import("snapshot_transfer.zig");

const file = @import("snapshot.zig");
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

/// Opens the pair at `host` with the given tag and writes `records` one after
/// another, creating the WAL file the elephant normally creates.
pub fn testWriter(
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

pub const WalClassSummary = struct {
    branch: file.ReplayBranch,
    records: usize,
};

/// Reads one current pair WAL and classifies every opaque op through the
/// snapshot's replay branch helper.
pub fn classifyCurrentWal(
    ctrl: *resources.Controller,
    host: u8,
    index: u16,
    tag: u128,
) !WalClassSummary {
    const reader = try ctrl.walOpenRead(host, index, tag);
    defer ctrl.walCloseRead(reader);

    const process = try reader.beginRead(std.testing.allocator, .read_all);
    defer reader.endRead(std.testing.allocator, process);

    var class = file.PairWalClass{};
    var records: usize = 0;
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
            try class.observe(record.op);
            records += 1;
        }
        if (process.done) break;
        pending = try process.advance();
    }
    return .{ .branch = class.branch(), .records = records };
}

pub fn writeFileBytes(path: []const u8, bytes: []const u8) !void {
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

pub fn writeRawFile(path: []const u8, bytes: []const u8) !void {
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
    try res_handle.writeAll(fd, bytes);
}

pub fn readRawFile(path: []const u8) ![]u8 {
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

pub fn pathExists(path: [:0]const u8) bool {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return false;
    _ = std.os.linux.close(@intCast(fd_raw));
    return true;
}

pub fn openRaw(path: [:0]const u8, flags: std.os.linux.O) !posix.fd_t {
    const fd_raw = std.os.linux.open(path, flags, 0);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return @intCast(fd_raw);
}

test "the tick pass ends on each skip guard" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{ .size_barrier = config.mib(1), .interval = config.seconds(1), .slots = 2, .registry_keep = 8 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    try ctrl.ensureIndexDir(0);
    try testWriter(&ctrl, 0, 0x300, 1, 100);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);
    sets[0].state = 0x301;

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    const slots_full = ctrl.snapshot_slots.freeCount();

    // A stopped thread's files do not grow.
    st.serve = .stopped;
    st.tickPass(host);
    try testing.expectEqual(@as(u32, 1), st.ticks);
    try testing.expectEqual(slots_full, ctrl.snapshot_slots.freeCount());
    try testing.expect(st.procedure == null);

    // A frozen window denies the tick just the same.
    st.serve = .frozen;
    st.tickPass(host);
    try testing.expectEqual(@as(u32, 2), st.ticks);
    try testing.expectEqual(slots_full, ctrl.snapshot_slots.freeCount());
    try testing.expect(st.procedure == null);

    // One procedure per index: its own flag ends the pass.
    var job: resources.SnapshotJob = undefined;
    st.serve = .serving;
    st.procedure = &job;
    st.tickPass(host);
    try testing.expectEqual(@as(u32, 3), st.ticks);
    try testing.expectEqual(slots_full, ctrl.snapshot_slots.freeCount());
    try testing.expect(st.procedure == &job);

    // A pending push ends the pass too; the tick never queues.
    st.procedure = null;
    st.pending_push = .{ .slot_idx = 0, .target_ring_idx = 2 };
    st.tickPass(host);
    try testing.expectEqual(@as(u32, 4), st.ticks);
    try testing.expectEqual(slots_full, ctrl.snapshot_slots.freeCount());
    try testing.expect(st.procedure == null);
    st.pending_push = null;
}

test "the tick picks the largest pair and dispatches the create" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 2, 1, .{ .size_barrier = config.mib(1), .interval = config.seconds(1), .slots = 2, .registry_keep = 8 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();
    // The elephant's ring: the dispatch lands there.
    try ctrl.initRing(2, 1);
    defer ctrl.rings[2].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    try ctrl.ensureIndexDir(0);
    try testWriter(&ctrl, 0, 0x300, 1, 100);
    try testWriter(&ctrl, 1, 0x400, 1300, 1000);

    var sets = [_]state.IndexState{ undefined, undefined };
    for (&sets) |*st| try ctrl.initIndexState(st);
    defer for (&sets) |*st| ctrl.deinitIndexState(st);
    sets[0].state = 0x301;
    sets[1].state = 0x402;

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    st.tickPass(host);

    const job = st.procedure orelse return error.SnapshotNotStarted;
    defer {
        ctrl.snapshot_slots.at(job.k).* = .{ .status = .idle, .job = 0 };
        ctrl.snapshot_slots.release(job.k);
        ctrl.releaseSnapshotJob(job);
        st.procedure = null;
    }

    // Host 1 wrote more, so it wins; the tag is its state at the tick.
    try testing.expectEqual(@as(u8, 1), job.host_idx);
    try testing.expectEqual(@as(u128, 0x402), job.tag);
    try testing.expectEqual(@as(u32, 0), job.k);
    try testing.expectEqual(@as(u16, 1), job.ring_idx);

    // The create request rides an ordinary cross-task slot into the elephant's
    // ring, carrying the job handle.
    const cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    const slot_idx: u32 = @intCast(cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(slot_idx).SnapshotCreate.job);
    ctrl.cross_slots.release(slot_idx);
}

test "an exhausted snapshot pool ends the tick quietly" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 0, .{ .size_barrier = config.mib(1), .interval = config.seconds(1), .slots = 1, .registry_keep = 8 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();
    try ctrl.initRing(1, 1);
    defer ctrl.rings[1].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    try ctrl.ensureIndexDir(0);
    try testWriter(&ctrl, 0, 0x300, 1300, 1000);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);
    sets[0].state = 0x301;

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};

    // Rung 0: the process-wide limit is the design working, not a failure.
    const held = try ctrl.snapshot_slots.acquire();
    defer ctrl.snapshot_slots.release(held);

    st.tickPass(host);

    try testing.expectEqual(@as(usize, 0), ctrl.snapshot_slots.freeCount());
    try testing.expect(st.procedure == null);
}

test "a refused dispatch parks in the pending op and the retry lands it" {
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
    try ctrl.initRing(2, 1);
    defer ctrl.rings[2].deinit();

    const logger = try ctrl.getLogger(1);
    defer file.dropTestLogger(&ctrl, logger);

    const host = file.testHost(&ctrl, 1, logger, &.{});
    var st: file.State = .{};
    const cross_full = ctrl.cross_slots.freeCount();
    const fake_job: usize = 0x5a5a;

    // A refused push is a race with the kernel's SQPOLL thread: the producer
    // outruns it in a tight run, but the poller may drain an entry before the
    // dispatch. Retry the run until the dispatch observes the full queue, and
    // consume the messages of the attempts that won the race.
    const spec = std.os.linux.kernel_timespec{ .sec = 0, .nsec = 0 };
    var parked = false;
    var attempt: u32 = 0;
    while (!parked and attempt < 2048) : (attempt += 1) {
        const base: u32 = @truncate(attempt *% cfg.queue_depth);
        var i: u32 = 0;
        var sq_full = false;
        while (i < 4 * cfg.queue_depth) : (i += 1) {
            ctrl.rings[1].ring.pushTimeout(base +% i, &spec, .{}) catch |err| {
                if (err != error.RingFull) return err;
                sq_full = true;
                break;
            };
        }
        try testing.expect(sq_full);

        st.dispatch(host, .{ .SnapshotCreate = .{ .job = fake_job } }, 2);
        if (st.pending_push != null) {
            parked = true;
            break;
        }

        // The push won: consume its message and slot before trying again.
        const sent = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
            return error.SnapshotDispatchTimeout;
        try testing.expectEqual(messages.CrossTaskMessageIdx, sent.taskIdx());
        ctrl.cross_slots.release(@intCast(sent.res));
        while (ctrl.rings[1].ring.popCQE()) |_| {}
    }
    try testing.expect(parked);

    // The push was refused: the slot stayed acquired with its payload written,
    // and the op waits for the next pass.
    try testing.expectEqual(cross_full - 1, ctrl.cross_slots.freeCount());

    // The loop is not parked: draining the completed timeouts frees the SQ and
    // the next pass retries the same slot.
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (st.pending_push != null) {
        if (zigring.monotonicNs() >= deadline) return error.PendingPushTimeout;
        while (ctrl.rings[1].ring.popCQE()) |_| {}
        st.retryPending(host);
        std.atomic.spinLoopHint();
    }
    try testing.expectEqual(cross_full - 1, ctrl.cross_slots.freeCount());

    const cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    const slot_idx: u32 = @intCast(cqe.res);
    try testing.expectEqual(fake_job, ctrl.cross_slots.at(slot_idx).SnapshotCreate.job);
    ctrl.cross_slots.release(slot_idx);
}

test "unwind A clears a published mark, rolls the slot back and dispatches cleanup" {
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

    _ = try openPairWriter(&ctrl, 0, 0, 0x100);

    const k = try ctrl.snapshot_slots.acquire();
    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    defer file.dropTestJob(&ctrl, job);
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    st.procedure = job;

    try ctrl.publishAdoptionMark(0, 0, k, 0x100);
    try testing.expectEqual(@as(u8, 1), file.pairControlLine(&ctrl).snapshot_in_progress);

    st.unwindA(host, job, .{ .mark_published = true, .writer_built = null });

    // The line is clear again: the old pair is the one serving.
    const line = file.pairControlLine(&ctrl);
    try testing.expectEqual(@as(u8, 0), line.snapshot_in_progress);
    try testing.expectEqual(@as(u16, 0), line.new_wal_buffer_idx);
    try testing.expectEqual(@as(u128, 0), line.target_state);

    // The slot rolls back and the procedure's phase names its dispatch.
    try testing.expectEqual(cross_task.SnapshotSlotStatus.rollback, ctrl.snapshot_slots.at(job.k).status);
    try testing.expectEqual(resources.SnapshotPhase.cleanup_sent, job.phase);

    // The flag stays until the terminal `SnapshotDone` (§4).
    try testing.expectEqual(job, st.procedure.?);

    const cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    const slot_idx: u32 = @intCast(cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(slot_idx).SnapshotCleanup.job);
    ctrl.cross_slots.release(slot_idx);
}

test "the handler pass marks, clones, adopts, composites and re-dispatches the dump" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2, .size_barrier = config.mib(1), .interval = config.seconds(1), .registry_keep = 8 });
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

    // The pair has history: its writer chains from the file's tag, with records
    // that end on a buffer boundary so the window's own flush is the one that
    // reaches the file.
    try ctrl.ensureIndexDir(0);
    try testWriter(&ctrl, 0, 0x100, 1100, 1006);
    sets[0].state = 0x101;

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    st.onTick(host);

    const job = st.procedure orelse return error.SnapshotNotStarted;
    defer {
        if (st.window != null) file.dropWindow(host, &st);
        file.dropTestJob(&ctrl, job);
        st.procedure = null;
    }
    try testing.expectEqual(@as(u128, 0x101), job.tag);

    // The elephant's create task, and F1's stand-in: create the file and hand
    // its descriptor back.
    const create_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    const create_slot: u32 = @intCast(create_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(create_slot).SnapshotCreate.job);
    ctrl.cross_slots.release(create_slot);
    const fd = try createWalFile(job.wal_path);

    // The pair kept serving between the tick and the reply: Y is ahead of X.
    sets[0].state = 0x102;
    _ = try ctrl.applyIndexOp(&sets[0], .{ .create = .{ .compensator = "marker", .payload = "served" } });
    try testing.expectEqual(@as(u128, 0x102), sets[0].state);

    st.onReply(host, .{ .SnapshotFd = .{ .fd = fd } });

    // The mark carries (1, k, X) on the pair's control line.
    const line = file.pairControlLine(&ctrl);
    try testing.expectEqual(@as(u8, 1), line.snapshot_in_progress);
    try testing.expectEqual(@as(u16, @intCast(job.k)), line.new_wal_buffer_idx);
    try testing.expectEqual(@as(u128, 0x101), line.target_state);

    // The clone is a deep copy taken at the pair's state; the adopt chained the
    // new writer from Y and put it on temp ring k.
    try testing.expectEqual(@as(u128, 0x102), job.clone.state);
    try testing.expectEqual(@as(u128, 0x102), job.clone.sessions.get(0x102).?.id);
    try testing.expect(!job.fd.isHeld());

    const window = &st.window.?;
    try testing.expectEqual(@as(u128, 0x102), window.new.head);
    try testing.expectEqual(ctrl.wal_writers[0].?, window.old);
    // Both sides flush through the thread's ring, so the assertion below reads
    // what the composite's flushes actually committed.
    const temp_start = wal.tempAreaIdx(job.k, ctrl.wal_pairs) * ctrl.wal_area_stride;
    const temp = wal.Area.init(
        ctrl.wal_battery.?[temp_start..][0..ctrl.wal_area_stride],
        cfg.wal.buffers(),
        cfg.wal.lba(),
    );
    try testing.expectEqual(@intFromPtr(temp.data.ptr), @intFromPtr(window.new.data.ptr));
    try testing.expectEqual(@intFromPtr(temp.headers.ptr), @intFromPtr(window.new.headers.ptr));

    // A write through the composite lands on both sides, new first. The outer
    // key stays non-decreasing across the adoption window: the old side's
    // walked head (1100 records from tag 0x100) is above the slice, so both
    // writers advance to `max(new.head, old.head, slice)`.
    var op: [1006]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 17 +% 3);
    const adoption_key = @max(@max(window.new.head, window.old.head), @as(u128, 0x103));
    try window.write(host, 0x103, &op);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (!window.quiet()) {
        if (zigring.monotonicNs() >= deadline) return error.SnapshotFlushTimeout;
        if (ctrl.rings[1].ring.popCQE()) |cqe| {
            file.stepWindowCQE(&ctrl, host, &st, cqe);
        } else {
            std.atomic.spinLoopHint();
        }
    }
    try testing.expectEqual(adoption_key, window.new.head);
    try testing.expectEqual(adoption_key, window.old.head);

    const old_dir = try ctrl.indexDirPath(0);
    defer testing.allocator.free(old_dir);
    const old_path = try wal.walPath(testing.allocator, old_dir, 0, 0, 0x100);
    defer testing.allocator.free(old_path);
    const old_bytes = try readFileBytes(testing.allocator, old_path);
    defer testing.allocator.free(old_bytes);
    const new_bytes = try readFileBytes(testing.allocator, job.wal_path);
    defer testing.allocator.free(new_bytes);
    try testing.expect(std.mem.indexOf(u8, old_bytes, &op) != null);
    try testing.expect(std.mem.indexOf(u8, new_bytes, &op) != null);

    // The dump is re-dispatched, cursor pick 2.
    try testing.expectEqual(resources.SnapshotPhase.dump_sent, job.phase);
    const dump_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    const dump_slot: u32 = @intCast(dump_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(dump_slot).SnapshotDump.job);
    ctrl.cross_slots.release(dump_slot);
}

test "a clone allocation failure unwinds A, clears the mark and dispatches cleanup" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2, .size_barrier = config.mib(1), .interval = config.seconds(1), .registry_keep = 8 });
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

    try ctrl.ensureIndexDir(0);
    try testWriter(&ctrl, 0, 0x100, 1300, 1000);
    sets[0].state = 0x101;

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    st.onTick(host);

    const job = st.procedure orelse return error.SnapshotNotStarted;
    defer {
        if (st.window != null) file.dropWindow(host, &st);
        file.dropTestJob(&ctrl, job);
        st.procedure = null;
    }

    const create_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    ctrl.cross_slots.release(@intCast(create_cqe.res));
    const fd = try createWalFile(job.wal_path);

    // A served session makes the clone allocate; the poisoned arena refuses it.
    sets[0].state = 0x102;
    _ = try ctrl.applyIndexOp(&sets[0], .{ .create = .{ .compensator = "marker", .payload = "served" } });
    job.arena.deinit();
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    job.arena = std.heap.ArenaAllocator.init(failing.allocator());

    st.onReply(host, .{ .SnapshotFd = .{ .fd = fd } });

    // Rung 3: the mark was published and is cleared again, the descriptor
    // stays with the job for the cleanup elephant, and no window opens.
    const line = file.pairControlLine(&ctrl);
    try testing.expectEqual(@as(u8, 0), line.snapshot_in_progress);
    try testing.expect(st.window == null);
    try testing.expectEqual(fd, res_handle.borrow(&job.fd));
    try testing.expectEqual(cross_task.SnapshotSlotStatus.rollback, ctrl.snapshot_slots.at(job.k).status);
    try testing.expectEqual(resources.SnapshotPhase.cleanup_sent, job.phase);

    const cleanup_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    const cleanup_slot: u32 = @intCast(cleanup_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(cleanup_slot).SnapshotCleanup.job);
    ctrl.cross_slots.release(cleanup_slot);
}

test "an adopt allocation failure unwinds A and the descriptor is already closed" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    // The controller's own allocator is the poisoned one: the adopt's writer
    // object is its next allocation.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var cfg = try file.testConfig(dir, 1, 1, .{ .slots = 2, .size_barrier = config.mib(1), .interval = config.seconds(1), .registry_keep = 8 });
    var ctrl: resources.Controller = undefined;
    try ctrl.init(failing.allocator(), &cfg);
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

    try ctrl.ensureIndexDir(0);
    try testWriter(&ctrl, 0, 0x100, 1100, 1006);
    sets[0].state = 0x101;

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    st.onTick(host);

    const job = st.procedure orelse return error.SnapshotNotStarted;
    defer {
        if (st.window != null) file.dropWindow(host, &st);
        file.dropTestJob(&ctrl, job);
        st.procedure = null;
    }

    const create_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    ctrl.cross_slots.release(@intCast(create_cqe.res));
    const fd = try createWalFile(job.wal_path);

    // The clone of an empty data set allocates nothing; the adopt's writer
    // object is the next allocation and the one refused.
    failing.fail_index = failing.alloc_index;
    st.onReply(host, .{ .SnapshotFd = .{ .fd = fd } });
    failing.fail_index = std.math.maxInt(usize);

    // Rung 4: no window opened, the mark is cleared, and the descriptor the
    // adopt closed is not left in the job for a second close.
    try testing.expect(st.window == null);
    try testing.expect(!job.fd.isHeld());
    try testing.expectEqual(std.os.linux.E.BADF, std.os.linux.errno(
        std.os.linux.fcntl(fd, std.os.linux.F.GETFD, 0),
    ));
    try testing.expectEqual(@as(u8, 0), file.pairControlLine(&ctrl).snapshot_in_progress);
    try testing.expectEqual(cross_task.SnapshotSlotStatus.rollback, ctrl.snapshot_slots.at(job.k).status);
    try testing.expectEqual(resources.SnapshotPhase.cleanup_sent, job.phase);

    const cleanup_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    const cleanup_slot: u32 = @intCast(cleanup_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(cleanup_slot).SnapshotCleanup.job);
    ctrl.cross_slots.release(cleanup_slot);
}

test "a composite event completes only when both sides' flushes cover it" {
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

    // The pair has history: the old writer chains from the file's tag.
    const old = try openPairWriter(&ctrl, 0, 0, 0x100);

    // The window's writer runs on temp ring 0, chained from the clone state Y.
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x101, 0x100);
    defer {
        ctrl.closeWalWrite(null, new);
        ctrl.snapshot_slots.release(k);
    }

    const host = file.testHost(&ctrl, 1, logger, &.{});
    var composite = file.CompositeWriter{
        .new = new,
        .old = old,
        .allocator = std.testing.allocator,
    };
    defer composite.pending.deinit(std.testing.allocator);

    const Wait = struct {
        fn pair(c: *resources.Controller) ![2]zigring.CQE {
            const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
            var got: [2]zigring.CQE = undefined;
            for (&got) |*slot| {
                while (true) {
                    if (c.rings[1].ring.popCQE()) |cqe| {
                        slot.* = cqe;
                        break;
                    }
                    if (zigring.monotonicNs() >= deadline) return error.SnapshotFlushTimeout;
                    std.atomic.spinLoopHint();
                }
            }
            return got;
        }
    };

    // 1006 op bytes frame to exactly one 1 KiB buffer on both sides.
    var op: [1006]u8 = undefined;
    for (&op, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 1);

    try composite.write(host, 0x101, &op);
    try testing.expectEqual(@as(usize, 1), composite.pending.items.len);
    try testing.expect(old.flush_in_flight and new.flush_in_flight);
    try testing.expect(!composite.quiet());

    const first = try Wait.pair(&ctrl);
    var old_cqe: zigring.CQE = undefined;
    var new_cqe: zigring.CQE = undefined;
    for (first) |cqe| {
        const ctx = ctrl.rings[1].slots.get(cqe.taskIdx()).?;
        switch (ctx) {
            .wal_flush => |flush| if (flush.writer == old) {
                old_cqe = cqe;
            } else {
                new_cqe = cqe;
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // Old-side coverage alone completes nothing: the event must be durable in
    // both files or either crash outcome loses it.
    ctrl.rings[1].slots.del(old_cqe.taskIdx());
    old.onFlushDone(.{ .ok = 1024 });
    const old_only = composite.noteFlush(old);
    try testing.expectEqual(@as(usize, 0), old_only.count);
    try testing.expect(old_only.last_end == null);
    try testing.expectEqual(@as(usize, 1), composite.pending.items.len);

    // The new side's flush lands on the same buffer: now it is complete.
    ctrl.rings[1].slots.del(new_cqe.taskIdx());
    new.onFlushDone(.{ .ok = 1024 });
    const both = composite.noteFlush(new);
    try testing.expectEqual(@as(usize, 1), both.count);
    try testing.expectEqual(@as(u64, 1024), both.last_end.?);
    try testing.expectEqual(@as(usize, 0), composite.pending.items.len);
    try testing.expect(composite.quiet());

    // A mid-buffer tail event has no flush of its own; it completes when the
    // buffer it ends in fills and both sides flush it.
    var tail: [100]u8 = undefined;
    @memset(&tail, 0x5a);
    try composite.write(host, 0x102, &tail);
    try testing.expectEqual(@as(usize, 1), composite.pending.items.len);
    try testing.expect(composite.quiet());

    // 889 op bytes frame to 907: 117 + 907 fills the open buffer exactly.
    var filler: [889]u8 = undefined;
    @memset(&filler, 0xa5);
    try composite.write(host, 0x103, &filler);
    try testing.expectEqual(@as(usize, 2), composite.pending.items.len);
    try testing.expect(old.flush_in_flight and new.flush_in_flight);

    const second = try Wait.pair(&ctrl);
    for (second) |cqe| {
        const ctx = ctrl.rings[1].slots.get(cqe.taskIdx()).?;
        switch (ctx) {
            .wal_flush => |flush| if (flush.writer == old) {
                old_cqe = cqe;
            } else {
                new_cqe = cqe;
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // New-side coverage alone still completes nothing.
    ctrl.rings[1].slots.del(new_cqe.taskIdx());
    new.onFlushDone(.{ .ok = 1024 });
    const new_only = composite.noteFlush(new);
    try testing.expectEqual(@as(usize, 0), new_only.count);

    // The old side's covering flush completes both, in write order; the last
    // completed event's pair-side end is the filler's.
    ctrl.rings[1].slots.del(old_cqe.taskIdx());
    old.onFlushDone(.{ .ok = 1024 });
    const rest = composite.noteFlush(old);
    try testing.expectEqual(@as(usize, 2), rest.count);
    try testing.expectEqual(@as(u64, 2048), rest.last_end.?);
    try testing.expectEqual(@as(usize, 0), composite.pending.items.len);
    try testing.expect(composite.quiet());
}

test "the composite adoption window keys both writers ahead of the old head or slice" {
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

    // The new side starts at the clone state; the old side's head is higher.
    const old = try openPairWriter(&ctrl, 0, 0, 0x200);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x100, 0x100);
    defer {
        std.debug.assert(new.isQuiet());
        ctrl.closeWalWrite(null, new);
        ctrl.snapshot_slots.release(k);
    }

    const host = file.testHost(&ctrl, 1, logger, &.{});
    var composite = file.CompositeWriter{
        .new = new,
        .old = old,
        .allocator = testing.allocator,
    };
    defer composite.pending.deinit(testing.allocator);

    var op: [16]u8 = @splat(0x5a);
    try composite.write(host, 0x101, &op);
    try testing.expectEqual(@as(u128, 0x200), new.head);
    try testing.expectEqual(@as(u128, 0x200), old.head);

    try composite.write(host, 0x201, &op);
    try testing.expectEqual(@as(u128, 0x201), new.head);
    try testing.expectEqual(@as(u128, 0x201), old.head);

    // A lower slice never moves either chain backwards.
    try composite.write(host, 0x150, &op);
    try testing.expectEqual(@as(u128, 0x201), new.head);
    try testing.expectEqual(@as(u128, 0x201), old.head);
}

test "the composite adoption window keys both writers ahead of the new head or slice" {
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

    // The new side accepted an event the old side refused: new.head leads.
    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x105, 0x105);
    defer {
        std.debug.assert(new.isQuiet());
        ctrl.closeWalWrite(null, new);
        ctrl.snapshot_slots.release(k);
    }

    const host = file.testHost(&ctrl, 1, logger, &.{});
    var composite = file.CompositeWriter{
        .new = new,
        .old = old,
        .allocator = testing.allocator,
    };
    defer composite.pending.deinit(testing.allocator);

    var op: [16]u8 = @splat(0x5a);
    try composite.write(host, 0x101, &op);
    try testing.expectEqual(@as(u128, 0x105), new.head);
    try testing.expectEqual(@as(u128, 0x105), old.head);

    try composite.write(host, 0x106, &op);
    try testing.expectEqual(@as(u128, 0x106), new.head);
    try testing.expectEqual(@as(u128, 0x106), old.head);

    try composite.write(host, 0x102, &op);
    try testing.expectEqual(@as(u128, 0x106), new.head);
    try testing.expectEqual(@as(u128, 0x106), old.head);
}

test "the composite checks each side's ring resources before writing" {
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

    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x101, 0x100);
    defer {
        std.debug.assert(new.isQuiet());
        ctrl.closeWalWrite(null, new);
        ctrl.snapshot_slots.release(k);
    }

    const host = file.testHost(&ctrl, 1, logger, &.{});
    var composite = file.CompositeWriter{
        .new = new,
        .old = old,
        .allocator = testing.allocator,
    };
    defer composite.pending.deinit(testing.allocator);

    // 1006 op bytes frame to exactly one 1 KiB buffer on both sides.
    var op: [1006]u8 = undefined;
    @memset(&op, 0x55);

    // A full stream window refuses the new side with RingFull before writing.
    while (host.ring.sqstream.pushAccept(-1, 0, .{}) != null) {}
    try testing.expect(!host.ring.sqstream.hasRoom());
    try testing.expectError(error.RingFull, composite.write(host, 0x101, &op));
    try testing.expectEqual(file.CompositeWriter.Side.new, composite.failed_side.?);
    try testing.expectEqual(@as(u128, 0x100), new.head);
    try testing.expectEqual(@as(u128, 0x100), old.head);
    try testing.expectEqual(@as(usize, 0), composite.pending.items.len);
    try testing.expect(new.isQuiet() and old.isQuiet());
    host.ring.sqstream.tail = host.ring.sqstream.head;

    // A full slot table refuses the new side with NoFreeSlots, nothing written.
    const cap: usize = @intCast(host.ring.slots.capacity);
    const taken = try testing.allocator.alloc(u64, cap);
    defer testing.allocator.free(taken);
    for (taken) |*slot| slot.* = try host.ring.slots.add(.idle);
    try testing.expectError(error.NoFreeSlots, composite.write(host, 0x101, &op));
    try testing.expectEqual(file.CompositeWriter.Side.new, composite.failed_side.?);
    try testing.expectEqual(@as(u128, 0x100), new.head);
    try testing.expectEqual(@as(u128, 0x100), old.head);
    try testing.expectEqual(@as(usize, 0), composite.pending.items.len);

    // One free slot lets the new side write and pump its flush, then the old
    // side refuses: the event is not queued and the side reports `.old`.
    const freed = taken[cap - 1];
    host.ring.slots.del(freed);
    try testing.expectError(error.NoFreeSlots, composite.write(host, 0x101, &op));
    try testing.expectEqual(file.CompositeWriter.Side.old, composite.failed_side.?);
    try testing.expectEqual(@as(u128, 0x101), new.head);
    try testing.expectEqual(@as(u128, 0x100), old.head);
    try testing.expectEqual(@as(usize, 0), composite.pending.items.len);
    try testing.expect(new.flush_in_flight);
    try testing.expect(old.isQuiet());
    try testing.expectEqual(new, host.ring.slots.get(freed).?.wal_flush.writer);

    // Release the placeholders; the new side's flush completes and retires.
    for (taken[0 .. cap - 1]) |slot| host.ring.slots.del(slot);
    file.flushWriterOnRing(host.ring, new);
    try testing.expect(new.isQuiet());
    try testing.expectEqual(@as(u64, 1), new.flushed_upto);
    try testing.expectEqual(@as(u64, 0), host.ring.slots.used);
    try testing.expect(new.isQuiet() and old.isQuiet());
}

test "pumpWalFlush parks on a full table and flushWriterOnRing recovers" {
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

    const writer = try openPairWriter(&ctrl, 0, 0, 0x100);
    const host = file.testHost(&ctrl, 1, logger, &.{});

    // One 1006-byte op fills exactly one 1 KiB buffer.
    var op: [1006]u8 = undefined;
    @memset(&op, 0x66);
    try writer.write(0x101, 0x100, &op);

    const cap: usize = @intCast(host.ring.slots.capacity);
    const taken = try testing.allocator.alloc(u64, cap);
    defer testing.allocator.free(taken);
    for (taken) |*slot| slot.* = try host.ring.slots.add(.idle);

    file.pumpWalFlush(host, writer);
    try testing.expect(writer.flush_pending);
    try testing.expect(!writer.flush_in_flight);
    try testing.expectEqual(@as(u64, @intCast(cap)), host.ring.slots.used);

    // Room again: the synchronous runner submits the parked run and retires it.
    for (taken) |slot| host.ring.slots.del(slot);
    file.flushWriterOnRing(host.ring, writer);
    try testing.expect(writer.isQuiet());
    try testing.expectEqual(@as(u64, 1), writer.flushed_upto);
    try testing.expectEqual(@as(u64, 0), host.ring.slots.used);

    std.debug.assert(writer.isQuiet());
    ctrl.closeWalWrite(0, writer);
}

test "unwind B reverts to the old writer, closes the new one and dispatches cleanup" {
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
    const new_fd = res_handle.borrow(&new.fd);

    const job = try ctrl.mintSnapshotJob(0, 0, 0x100, k, 1);
    defer file.dropTestJob(&ctrl, job);
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    st.procedure = job;
    st.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    st.onReply(host, .{ .SnapshotDumpFailed = .{} });
    file.drainToQuiet(&ctrl, host, &st);

    // The pair serves through the old writer again: no window, and a write
    // lands on the old side only.
    try testing.expect(st.window == null);
    try testing.expectEqual(old, ctrl.wal_writers[0].?);
    var op: [494]u8 = undefined;
    @memset(&op, 0x11);
    try old.write(0x101, 0x100, &op);
    try testing.expectEqual(@as(u128, 0x101), old.head);

    // The new writer is closed and gone; its descriptor went back through the
    // sentinel, so the job holds nothing.
    try testing.expectEqual(std.os.linux.E.BADF, std.os.linux.errno(
        std.os.linux.fcntl(new_fd, std.os.linux.F.GETFD, 0),
    ));
    try testing.expect(!job.fd.isHeld());

    const line = file.pairControlLine(&ctrl);
    try testing.expectEqual(@as(u8, 0), line.snapshot_in_progress);
    try testing.expectEqual(cross_task.SnapshotSlotStatus.rollback, ctrl.snapshot_slots.at(k).status);
    try testing.expectEqual(resources.SnapshotPhase.cleanup_sent, job.phase);

    const cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    try testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    const slot_idx: u32 = @intCast(cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(slot_idx).SnapshotCleanup.job);
    ctrl.cross_slots.release(slot_idx);
}

test "an old-side flush fault freezes the front and a new-side fault stops it" {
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

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    st.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    defer {
        file.dropWindow(host, &st);
        ctrl.snapshot_slots.release(k);
    }

    // Rung: an old-side flush fault mid-window freezes; the front guard is the
    // state itself, and the control plane keeps flowing regardless (§5).
    old.faulted = true;
    st.onWriterFault(host, old);
    try testing.expectEqual(file.Serve.frozen, st.serve);
    try testing.expect(st.serve != .serving);

    // A new-side fault is the ordinary terminal stop.
    new.faulted = true;
    st.onWriterFault(host, new);
    try testing.expectEqual(file.Serve.stopped, st.serve);
}

test "the gate drops when the WAL stops" {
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

    const host = file.testHost(&ctrl, 1, logger, &sets);

    // The read fault: the index stops, and the front stops routing here.
    ctrl.setAccepting(0, true);
    var st: file.State = .{};
    st.onReadFault(host);
    try testing.expectEqual(file.Serve.stopped, st.serve);
    try testing.expect(!ctrl.accepts(0));

    // The flush fault outside a window: the same terminal stop, the same
    // closed gate.
    ctrl.setAccepting(0, true);
    st = .{};
    const writer = try openPairWriter(&ctrl, 0, 0, 0x100);
    writer.faulted = true;
    st.onWriterFault(host, writer);
    try testing.expectEqual(file.Serve.stopped, st.serve);
    try testing.expect(!ctrl.accepts(0));
}

test "the gate stays closed after revival" {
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

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    st.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    defer {
        file.dropWindow(host, &st);
        ctrl.snapshot_slots.release(k);
    }

    // The old side freezes the front, and the gate drops with it.
    ctrl.setAccepting(0, true);
    old.faulted = true;
    st.onWriterFault(host, old);
    try testing.expectEqual(file.Serve.frozen, st.serve);
    try testing.expect(!ctrl.accepts(0));

    // The swap retires the faulted old side, so the pair serves again. The
    // gate does not reopen: a revived index drains the sessions it has and
    // takes no new connection until the restart (§6).
    st.revive(host);
    try testing.expectEqual(file.Serve.serving, st.serve);
    try testing.expect(!ctrl.accepts(0));
}

test "the window's old side hitting capacity freezes the front" {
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

    // Fill the old pair up to its one-free-buffer floor: held completions keep
    // the ring the file's.
    const old = try openPairWriter(&ctrl, 0, 0, 0x100);
    var op: [1006]u8 = undefined;
    @memset(&op, 0x33);
    var pair_state: u128 = 0x100;
    var written: u32 = 0;
    while (written < cfg.wal.buffers() - 1) : (written += 1) {
        try old.write(pair_state + 1, pair_state, &op);
        pair_state += 1;
    }
    try testing.expectError(error.WalFull, old.write(pair_state + 1, pair_state, &op));

    // The new side is empty, so the same event is accepted there first and
    // refused by the old side: exactly "cannot serve into the fallback".
    const k = try ctrl.snapshot_slots.acquire();
    const new = try adoptWindowWriter(&ctrl, 0, 0, k, 0x200, pair_state);

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    st.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    defer {
        file.dropWindow(host, &st);
        ctrl.snapshot_slots.release(k);
    }

    try testing.expectError(error.WalFull, st.window.?.write(host, pair_state + 1, &op));
    try testing.expectEqual(file.CompositeWriter.Side.old, st.window.?.failed_side.?);
    try testing.expectEqual(pair_state + 1, st.window.?.new.head);
    try testing.expectEqual(pair_state, st.window.?.old.head);
    file.flushWriterOnRing(&ctrl.rings[1], new);

    st.onWriteError(host, error.WalFull);
    try testing.expectEqual(file.Serve.frozen, st.serve);

    // A protocol answer is never a trigger, and outside a window a fault stops.
    st.serve = .serving;
    st.onWriteError(host, error.RecordTooLarge);
    try testing.expectEqual(file.Serve.serving, st.serve);
    st.onWriteError(host, error.WalGap);
    try testing.expectEqual(file.Serve.serving, st.serve);
}

test "a failed procedure while frozen leaves the stop standing" {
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

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};
    st.procedure = job;
    st.window = .{ .new = new, .old = old, .allocator = ctrl.allocator };
    try ctrl.publishAdoptionMark(0, 0, k, 0x100);

    // The old side froze the front; the dump then failed. No swap is coming,
    // so the freeze stands (§8 rung 10).
    old.faulted = true;
    st.serve = .frozen;
    st.onReply(host, .{ .SnapshotDumpFailed = .{} });
    file.drainToQuiet(&ctrl, host, &st);

    try testing.expectEqual(file.Serve.frozen, st.serve);
    try testing.expect(st.window == null);
    try testing.expectEqual(resources.SnapshotPhase.cleanup_sent, job.phase);
    try testing.expectEqual(cross_task.SnapshotSlotStatus.rollback, ctrl.snapshot_slots.at(k).status);

    const cleanup_cqe = file.cqeBefore(&ctrl.rings[2].ring, zigring.monotonicNs() + 5 * std.time.ns_per_s) orelse
        return error.SnapshotDispatchTimeout;
    const cleanup_slot: u32 = @intCast(cleanup_cqe.res);
    try testing.expectEqual(@intFromPtr(job), ctrl.cross_slots.at(cleanup_slot).SnapshotCleanup.job);
    ctrl.cross_slots.release(cleanup_slot);
}

test "startup recovers a snapshotted pair: snapshot, walked head and replay" {
    const allocator = std.testing.allocator;

    var f: StartupPmem = undefined;
    try f.init(1);
    defer f.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const x: u128 = 0x10;
    const y: u128 = 0x12;

    // The clone at the handler pass: two pre-snapshot sessions, state Y.
    var live: state.IndexState = undefined;
    try f.ctrl.initIndexState(&live);
    defer f.ctrl.deinitIndexState(&live);
    live.state = 0x10;
    _ = try f.ctrl.applyIndexOp(&live, .{ .create = .{ .compensator = "marker", .payload = "pre-a" } });
    live.state = 0x11;
    _ = try f.ctrl.applyIndexOp(&live, .{ .create = .{ .compensator = "marker", .payload = "pre-b" } });
    live.state = y;

    try f.ctrl.ensureIndexDir(index);
    const dir = try f.ctrl.indexDirPath(index);
    defer allocator.free(dir);

    // The elephant's snapshot file, named with the minted tag X.
    const snapshot_path = try wal.snapshotPath(allocator, dir, host, index, x);
    defer allocator.free(snapshot_path);
    var dump: std.ArrayList(u8) = .empty;
    defer dump.deinit(allocator);
    try f.ctrl.dumpIndexState(&live, &.{}, &dump);
    try writeFileBytes(snapshot_path, dump.items);

    // The window's new writer: temp ring `k` over the new WAL file, named X
    // and chained from Y. Two post-snapshot records land there, and the mark
    // still stands at the crash — the crash table's adoption row.
    const wal_path = try wal.walPath(allocator, dir, host, index, x);
    defer allocator.free(wal_path);
    const created = try createWalFile(wal_path);
    _ = std.os.linux.close(created);
    const writer = try f.ctrl.walAdoptWrite(host, index, 0, y, wal_path, try createWalFile(wal_path));
    var op_a = file.postOp(0x41);
    var op_b = file.postOp(0x42);
    try writer.write(y + 1, y, &op_a);
    try writer.write(y + 2, y + 1, &op_b);
    try f.ctrl.publishAdoptionMark(host, index, 0, x);
    f.ctrl.closeWalWrite(null, writer);

    // The registry: two compacted predecessors and the winning line. With
    // `registry_keep = 2` the file holds keep + 1 lines, last one wins.
    const snap_prev = try wal.snapshotPath(allocator, dir, host, index, 0x1);
    defer allocator.free(snap_prev);
    const wal_prev = try wal.walPath(allocator, dir, host, index, 0x1);
    defer allocator.free(wal_prev);
    try f.ctrl.rewriteRegistry(index, .{
        .host_idx = host,
        .snapshot_path = snap_prev,
        .wal_path = wal_prev,
        .state = 1,
    });
    try f.ctrl.rewriteRegistry(index, .{
        .host_idx = host,
        .snapshot_path = snap_prev,
        .wal_path = wal_prev,
        .state = 2,
    });
    try f.ctrl.rewriteRegistry(index, .{
        .host_idx = host,
        .snapshot_path = snapshot_path,
        .wal_path = wal_path,
        .state = y,
    });

    const registry_path = try f.ctrl.registryPath(index);
    defer allocator.free(registry_path);
    const before_registry = try f.ctrl.readWholeFile(registry_path);
    defer allocator.free(before_registry);

    // The crash-and-restart.
    try f.reopen();

    const ring_idx: u16 = 1;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const logger = try f.ctrl.getLogger(ring_idx);
    defer f.ctrl.releaseLogger(logger);

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);

    try file.recoverPair(&f.ctrl, &f.ctrl.rings[ring_idx], &logger.logger, index, host, &st);

    // The walked head is the pair's state, and both post-snapshot records
    // were replayed over the snapshot.
    try std.testing.expectEqual(@as(u128, y + 2), st.state);
    try std.testing.expectEqual(@as(usize, 4), st.sessions.count());
    try std.testing.expect(st.sessions.get(0x10) != null);
    try std.testing.expect(st.sessions.get(0x11) != null);
    try std.testing.expect(st.sessions.get(y + 1) != null);
    try std.testing.expect(st.sessions.get(y + 2) != null);

    // The adoption on restart finished the migration: the pair area is the
    // temp ring's chain and the mark is gone.
    const pair = wal.areaIndex(host, index, f.cfg.wal.hosts());
    try std.testing.expectEqual(@as(u128, y + 2), f.ctrl.wal_writers[pair].?.head);
    const stride = f.ctrl.wal_area_stride;
    const pair_bytes = f.ctrl.wal_battery.?[pair * stride ..][0..stride];
    const temp_bytes = f.ctrl.wal_battery.?[wal.tempAreaIdx(0, f.ctrl.wal_pairs) * stride ..][0..stride];
    try std.testing.expectEqualSlices(u8, temp_bytes, pair_bytes);
    try std.testing.expectEqual(
        @as(u8, 0),
        wal.controlLineOf(pair_bytes, f.cfg.wal.buffers(), f.cfg.wal.lba()).snapshot_in_progress,
    );

    // The registry's compaction holds and recovery leaves it whole.
    const entries = (try f.ctrl.loadRegistry(index)).?;
    defer f.ctrl.freeRegistry(entries);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqual(y, resources.Controller.lastLineFor(entries, host).?.state);

    const after_registry = try f.ctrl.readWholeFile(registry_path);
    defer allocator.free(after_registry);
    try std.testing.expectEqualSlices(u8, before_registry, after_registry);
}

test "a pair WAL with mixed legacy and tagged entries selects consensus replay" {
    var f: file.StartupPlain = undefined;
    try f.init();
    defer f.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x100;
    const writer = try openPairWriter(&f.ctrl, host, index, tag);

    var legacy_a = file.postOp(0x41);
    var legacy_b = file.postOp(0x42);
    try writer.write(0x101, writer.head, &legacy_a);

    const body = "record-body";
    const outer = try wal.appendConsensusRecord(std.testing.allocator, writer, .{
        .kind = .record,
        .slice = 0x102,
        .position = 1,
        .status = .committed,
        .body = body,
    });
    try std.testing.expectEqual(@as(u128, 0x102), outer);

    try writer.write(0x103, writer.head, &legacy_b);

    const summary = try classifyCurrentWal(&f.ctrl, host, index, tag);
    try std.testing.expectEqual(@as(usize, 3), summary.records);
    try std.testing.expectEqual(file.ReplayBranch.consensus, summary.branch);
}

test "untagged legacy WAL entries stay on the legacy replay path" {
    var f: file.StartupPlain = undefined;
    try f.init();
    defer f.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x200;
    const writer = try openPairWriter(&f.ctrl, host, index, tag);

    var op_a = file.postOp(0x51);
    var op_b = file.postOp(0x52);
    try writer.write(0x201, writer.head, &op_a);
    try writer.write(0x202, writer.head, &op_b);

    const summary = try classifyCurrentWal(&f.ctrl, host, index, tag);
    try std.testing.expectEqual(@as(usize, 2), summary.records);
    try std.testing.expectEqual(file.ReplayBranch.legacy, summary.branch);
}

test "startup recovery re-captures the stream window after the landing handshake" {
    var f: file.StartupPlain = undefined;
    try f.init();
    defer f.deinit();

    const ring_idx: u16 = 1;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const ring = &f.ctrl.rings[ring_idx];

    try std.testing.expectEqual(ring.ring.sq_tail.*, ring.sqstream.tail);

    // The INITIALIZED report: a direct submission that moves the ring's tail
    // past the window captured at ring creation.
    try ring.ring.pushMsgRingFd(ring.ring.fd, messages.StartWorkIdx, 0, .{});
    try std.testing.expect(ring.sqstream.tail != ring.ring.sq_tail.*);

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);

    const logger = try f.ctrl.getLogger(ring_idx);
    defer f.ctrl.releaseLogger(logger);

    // No registry: the pair starts empty, and the recovery's first act is the
    // re-capture the later replay and the loop's flushes rely on.
    try file.recoverPair(&f.ctrl, ring, &logger.logger, 0, 0, &st);

    try std.testing.expectEqual(ring.ring.sq_tail.*, ring.sqstream.tail);
}

test "startup with an absent registry starts the pair empty" {
    var f: file.StartupPlain = undefined;
    try f.init();
    defer f.deinit();

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);
    st.state = 0x55;

    const ring_idx: u16 = 1;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const logger = try f.ctrl.getLogger(ring_idx);
    defer f.ctrl.releaseLogger(logger);

    try file.recoverPair(&f.ctrl, &f.ctrl.rings[ring_idx], &logger.logger, 0, 0, &st);

    // State 0, no writer: startup does not scan (§7.3).
    try std.testing.expectEqual(@as(u128, 0), st.state);
    try std.testing.expectEqual(@as(usize, 0), st.sessions.count());
    try std.testing.expect(f.ctrl.wal_writers[0] == null);
}

test "startup's corrupt registry line is a returned fatality" {
    var f: file.StartupPlain = undefined;
    try f.init();
    defer f.deinit();

    try f.ctrl.ensureIndexDir(0);
    const registry_path = try f.ctrl.registryPath(0);
    defer std.testing.allocator.free(registry_path);
    try writeFileBytes(registry_path, "not json at all\n");

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);

    const ring_idx: u16 = 1;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const logger = try f.ctrl.getLogger(ring_idx);
    defer f.ctrl.releaseLogger(logger);

    try std.testing.expectError(
        error.RegistryCorrupt,
        file.recoverPair(&f.ctrl, &f.ctrl.rings[ring_idx], &logger.logger, 0, 0, &st),
    );
}

test "startup surfaces a missing WAL file raw" {
    var f: file.StartupPlain = undefined;
    try f.init();
    defer f.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    try f.ctrl.ensureIndexDir(index);
    const dir = try f.ctrl.indexDirPath(index);
    defer std.testing.allocator.free(dir);

    var empty: state.IndexState = undefined;
    try f.ctrl.initIndexState(&empty);
    defer f.ctrl.deinitIndexState(&empty);
    var dump: std.ArrayList(u8) = .empty;
    defer dump.deinit(std.testing.allocator);
    try f.ctrl.dumpIndexState(&empty, &.{}, &dump);

    const snapshot_path = try wal.snapshotPath(std.testing.allocator, dir, host, index, 0x10);
    defer std.testing.allocator.free(snapshot_path);
    try writeFileBytes(snapshot_path, dump.items);

    // The line names a WAL that was never created: the raw open error is the
    // startup fatality, never a repair.
    const wal_path = try wal.walPath(std.testing.allocator, dir, host, index, 0x10);
    defer std.testing.allocator.free(wal_path);
    try f.ctrl.rewriteRegistry(index, .{
        .host_idx = host,
        .snapshot_path = snapshot_path,
        .wal_path = wal_path,
        .state = 0x20,
    });

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);

    const ring_idx: u16 = 1;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const logger = try f.ctrl.getLogger(ring_idx);
    defer f.ctrl.releaseLogger(logger);

    try std.testing.expectError(
        error.FileNotFound,
        file.recoverPair(&f.ctrl, &f.ctrl.rings[ring_idx], &logger.logger, index, host, &st),
    );
}

test "create truncates a stale prefix and replies the descriptor" {
    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();

    const job = try file.mintJob(&f, 0x2a);
    defer f.ctrl.releaseSnapshotJob(job);

    try f.ctrl.ensureIndexDir(0);
    try writeRawFile(job.wal_path, "garbage prefix that must not survive");

    var el = f.elephant();
    el.createSnapshot(job);

    const reply = try file.recvReply(&f.ctrl, file.replyDeadline());
    const fd = switch (reply) {
        .SnapshotFd => |r| r.fd,
        else => return error.UnexpectedReply,
    };
    try std.testing.expect(!job.fd.isHeld());
    try std.testing.expectEqual(@as(u64, 0), try res_handle.fileSize(fd));

    const on_disk = try readRawFile(job.wal_path);
    defer std.testing.allocator.free(on_disk);
    try std.testing.expectEqual(@as(usize, 0), on_disk.len);

    _ = std.os.linux.close(fd);
}

test "create failure replies SnapshotCreateFailed and holds no descriptor" {
    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();

    const job = try file.mintJob(&f, 0x2b);
    defer f.ctrl.releaseSnapshotJob(job);

    // A directory where the file belongs makes the open fail.
    try f.ctrl.ensureIndexDir(0);
    const made = std.os.linux.errno(std.os.linux.mkdir(job.wal_path, 0o755));
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, made);

    var el = f.elephant();
    el.createSnapshot(job);

    const reply = try file.recvReply(&f.ctrl, file.replyDeadline());
    try std.testing.expectEqual(cross_task.CrossTask.SnapshotCreateFailed, std.meta.activeTag(reply));
    try std.testing.expect(!job.fd.isHeld());
    try std.testing.expectEqual(f.ctrl.snapshot_slots.freeCount(), f.ctrl.snapshot_slots.tasks.len - 1);
}

test "dump writes the final name, commits the registry line and replies" {
    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();

    const tag: u128 = 0x2c;
    const state_y: u128 = tag + 5;
    const job = try file.mintJob(&f, tag);
    defer f.ctrl.releaseSnapshotJob(job);
    try file.makeClone(&f, job, state_y);
    try f.ctrl.ensureIndexDir(0);

    var el = f.elephant();
    el.dumpSnapshot(job);

    const reply = try file.recvReply(&f.ctrl, file.replyDeadline());
    try std.testing.expectEqual(cross_task.CrossTask.SnapshotDumped, std.meta.activeTag(reply));

    const bytes = try readRawFile(job.snapshot_path);
    defer std.testing.allocator.free(bytes);
    var loaded = try f.ctrl.loadIndexState(bytes);
    defer f.ctrl.deinitLoadedIndex(&loaded);
    try std.testing.expectEqual(@as(usize, 1), loaded.st.sessions.count());
    try std.testing.expect(loaded.st.sessions.get(state_y) != null);

    const entries = (try f.ctrl.loadRegistry(0)).?;
    defer f.ctrl.freeRegistry(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(@as(u8, 0), entries[0].host_idx);
    try std.testing.expectEqual(state_y, entries[0].state);
    try std.testing.expectEqualStrings(job.snapshot_path, entries[0].snapshot_path);
    try std.testing.expectEqualStrings(job.wal_path, entries[0].wal_path);
}

test "a dump compacts a pre-existing multi-line registry" {
    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();

    var line: usize = 0;
    while (line < 5) : (line += 1) {
        try f.ctrl.rewriteRegistry(0, .{
            .host_idx = 0,
            .snapshot_path = @constCast("old-snapshot"),
            .wal_path = @constCast("old-wal"),
            .state = @intCast(line),
        });
    }

    const tag: u128 = 0x2d;
    const job = try file.mintJob(&f, tag);
    defer f.ctrl.releaseSnapshotJob(job);
    try file.makeClone(&f, job, tag);

    var el = f.elephant();
    el.dumpSnapshot(job);
    try std.testing.expectEqual(cross_task.CrossTask.SnapshotDumped, std.meta.activeTag(try file.recvReply(&f.ctrl, file.replyDeadline())));

    const entries = (try f.ctrl.loadRegistry(0)).?;
    defer f.ctrl.freeRegistry(entries);
    // `registry_keep` retained lines plus the new one.
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqual(tag, entries[entries.len - 1].state);
}

test "a registry rewrite failure replies SnapshotAbandon and keeps the old file" {
    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();

    try f.ctrl.rewriteRegistry(0, .{
        .host_idx = 0,
        .snapshot_path = @constCast("kept-snapshot"),
        .wal_path = @constCast("kept-wal"),
        .state = 7,
    });
    const registry = try f.ctrl.registryPath(0);
    defer std.testing.allocator.free(registry);
    const before = try readRawFile(registry);
    defer std.testing.allocator.free(before);

    // The staging leaf occupied by a directory refuses the rewrite's open.
    const pending = try f.ctrl.registryPendingPath(0);
    defer std.testing.allocator.free(pending);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.mkdir(pending, 0o755)));

    const job = try file.mintJob(&f, 0x2e);
    defer f.ctrl.releaseSnapshotJob(job);
    try file.makeClone(&f, job, 0x2e);

    var el = f.elephant();
    el.dumpSnapshot(job);
    try std.testing.expectEqual(cross_task.CrossTask.SnapshotAbandon, std.meta.activeTag(try file.recvReply(&f.ctrl, file.replyDeadline())));

    const after = try readRawFile(registry);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a corrupt registry requests a process stop and sends no reply" {
    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();

    try f.ctrl.ensureIndexDir(0);
    const registry = try f.ctrl.registryPath(0);
    defer std.testing.allocator.free(registry);
    try writeRawFile(registry, "not a registry line\n");

    const job = try file.mintJob(&f, 0x2f);
    defer f.ctrl.releaseSnapshotJob(job);
    try file.makeClone(&f, job, 0x2f);

    var el = f.elephant();
    el.dumpSnapshot(job);

    const cqe = file.cqeWithin(&f.ctrl.init_ring.ring, file.replyDeadline()) orelse return error.MissingStopRequest;
    try std.testing.expectEqual(messages.ProcessStopRequestIdx, cqe.taskIdx());
    try std.testing.expectEqual(@as(i32, file.elephant_ring_idx), @as(i32, @intCast(cqe.res)));
    try std.testing.expect(f.ctrl.rings[file.index_ring_idx].ring.popCQE() == null);
}

test "a dump failure replies SnapshotDumpFailed and frees the arena" {
    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();

    const job = try file.mintJob(&f, 0x30);
    defer f.ctrl.releaseSnapshotJob(job);
    try file.makeClone(&f, job, 0x30);

    // A directory at the snapshot leaf makes the write fail.
    try f.ctrl.ensureIndexDir(0);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.mkdir(job.snapshot_path, 0o755)));

    var el = f.elephant();
    el.dumpSnapshot(job);
    try std.testing.expectEqual(cross_task.CrossTask.SnapshotDumpFailed, std.meta.activeTag(try file.recvReply(&f.ctrl, file.replyDeadline())));
    try std.testing.expectEqual(
        @as(?[]resources.Controller.RegistryEntry, null),
        try f.ctrl.loadRegistry(0),
    );
}

test "close is terminal: the old fd dies, the slot returns, the job is gone" {
    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();

    const job = try file.mintJob(&f, 0x31);
    const k = job.k;
    const old_fd = try openRaw("/dev/null", .{ .ACCMODE = .RDONLY });
    job.old_fd = res_handle.adopt(old_fd);
    f.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var el = f.elephant();
    el.closeSnapshot(job);

    try std.testing.expect(file.fdIsClosed(old_fd));
    try std.testing.expectEqual(f.ctrl.snapshot_slots.tasks.len, f.ctrl.snapshot_slots.freeCount());
    try std.testing.expectEqual(cross_task.CrossTask.SnapshotDone, std.meta.activeTag(try file.recvReply(&f.ctrl, file.replyDeadline())));
}

test "cleanup unlinks both files, closes the live fd and tolerates absences" {
    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();

    try f.ctrl.ensureIndexDir(0);

    // First: files and descriptors present.
    const job = try file.mintJob(&f, 0x32);
    const k = job.k;
    const wal_path = try std.testing.allocator.dupeSentinel(u8, job.wal_path, 0);
    defer std.testing.allocator.free(wal_path);
    const snapshot_path = try std.testing.allocator.dupeSentinel(u8, job.snapshot_path, 0);
    defer std.testing.allocator.free(snapshot_path);
    try writeRawFile(wal_path, "wal");
    try writeRawFile(snapshot_path, "snapshot");
    const live_fd = try openRaw(wal_path, .{ .ACCMODE = .RDONLY });
    job.fd = res_handle.adopt(live_fd);
    f.ctrl.snapshot_slots.at(k).* = .{ .status = .rollback, .job = @intFromPtr(job) };

    var el = f.elephant();
    el.cleanupSnapshot(job);

    try std.testing.expect(!pathExists(wal_path));
    try std.testing.expect(!pathExists(snapshot_path));
    try std.testing.expect(file.fdIsClosed(live_fd));
    try std.testing.expectEqual(cross_task.CrossTask.SnapshotDone, std.meta.activeTag(try file.recvReply(&f.ctrl, file.replyDeadline())));
    try std.testing.expectEqual(f.ctrl.snapshot_slots.tasks.len, f.ctrl.snapshot_slots.freeCount());

    // Second: nothing on disk, no descriptors held: still a clean unwind.
    const bare = try file.mintJob(&f, 0x33);
    f.ctrl.snapshot_slots.at(bare.k).* = .{ .status = .rollback, .job = @intFromPtr(bare) };
    el.cleanupSnapshot(bare);
    try std.testing.expectEqual(cross_task.CrossTask.SnapshotDone, std.meta.activeTag(try file.recvReply(&f.ctrl, file.replyDeadline())));
    try std.testing.expectEqual(f.ctrl.snapshot_slots.tasks.len, f.ctrl.snapshot_slots.freeCount());
}

test "snapshot restore of an unfinished chain resumes from its moved position" {
    const testing = std.testing;
    const hosts = 3;

    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);

    var dumps: [hosts]std.ArrayList(u8) = @splat(.empty);
    defer for (&dumps) |*d| d.deinit(testing.allocator);
    var src_states: [hosts]u128 = @splat(0);

    {
        const src_cfg = try file.testConfig(src_dir, hosts, 0, .{});
        var src_ctrl: resources.Controller = undefined;
        try src_ctrl.init(testing.allocator, &src_cfg);
        defer src_ctrl.deinit();
        var src_consensus = try src_ctrl.initConsensus(hosts, src_cfg.ring_ops_exponent);
        defer src_ctrl.deinitConsensus(&src_consensus);

        var sets: [hosts]state.IndexState = undefined;
        for (&sets) |*st| try src_ctrl.initIndexState(st);
        defer for (&sets) |*st| src_ctrl.deinitIndexState(st);

        // One remaining active session on the lost host; the already-captured
        // session is gone from its order list.
        sets[1].state = 4;
        _ = try src_ctrl.applyIndexOp(&sets[1], .{
            .create = .{ .compensator = "marker", .payload = "remaining" },
        });
        sets[1].terminal = 3;
        src_states[1] = sets[1].state;

        var members = [_]u128{ 1, 3 };
        var parked = [_]state.ChainMember{.{ .host = 1, .slice = 3 }};
        var chains = [_]state.ChainPersisted{.{
            .key = .{ .lost_host = 1, .epoch = 0 },
            .terminal = 3,
            .position = 1,
            .last_host = 1,
            .last_state = 3,
            .finished = false,
            .members = &members,
            .parked = &parked,
        }};
        const persisted = state.LogPersisted{ .chains = &chains };

        // The chain lives in host 0's snapshot (its author log); host 1's
        // snapshot carries the data set.
        try src_ctrl.dumpIndexState(&sets[0], &persisted, &dumps[0]);
        try src_ctrl.dumpIndexState(&sets[1], &.{}, &dumps[1]);
    }

    var tgt_tmp = testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    const tgt_cfg = try file.testConfig(tgt_dir, hosts, 0, .{});

    var tgt_ctrl: resources.Controller = undefined;
    try tgt_ctrl.init(testing.allocator, &tgt_cfg);
    defer tgt_ctrl.deinit();
    var consensus = try tgt_ctrl.initConsensus(hosts, tgt_cfg.ring_ops_exponent);
    defer tgt_ctrl.deinitConsensus(&consensus);

    var sets: [hosts]state.IndexState = undefined;
    for (&sets) |*st| try tgt_ctrl.initIndexState(st);
    defer for (&sets) |*st| tgt_ctrl.deinitIndexState(st);
    var ptrs: [hosts]*state.IndexState = undefined;
    for (&sets, 0..) |*st, i| ptrs[i] = st;

    var logic = consensus_driver.IndexLogic.init(&tgt_ctrl, &consensus, &ptrs, 0);
    defer logic.deinitIsolation();
    logic.beginRecovery();

    for (0..2) |host| {
        var loaded = try tgt_ctrl.loadIndexState(dumps[host].items);
        tgt_ctrl.deinitIndexState(&sets[host]);
        sets[host] = loaded.st;
        sets[host].state = src_states[host];
        tgt_ctrl.installLogPersisted(
            logic.logs,
            @intCast(host),
            &loaded.log,
        ) catch |err| {
            tgt_ctrl.freeLogPersisted(&loaded.log);
            return err;
        };
        tgt_ctrl.freeLogPersisted(&loaded.log);
    }

    // The persisted unfinished chain recovered from the snapshot carries its
    // moved position, last applied point, members and parked point.
    const recovered = logic.chainOf(1, 0) orelse return error.MissingRecoveredChain;
    try testing.expect(!recovered.finished);
    try testing.expectEqual(@as(u32, 1), recovered.position);
    try testing.expectEqual(@as(u8, 1), recovered.last_host);
    try testing.expectEqual(@as(u128, 3), recovered.last_state);
    try testing.expectEqual(@as(usize, 2), recovered.members.items.len);
    try testing.expectEqual(@as(usize, 1), recovered.parked.items.len);

    // Resumption waits for the recovery scan and link readiness.
    try testing.expect((try logic.onChainTick(10)) == null);

    var view = consensus_driver.SurvivorView{};
    view.reachable.set(0);
    view.reachable.set(2);
    view.silent.set(1);
    try testing.expect(try logic.resumeRecoveredChains(view, 20));
    try testing.expectEqual(@as(usize, 1), logic.isolation.chains.items.len);

    // The next command is a capture of the one remaining session, pointing at
    // the recorded moved chain point (slice 3), not at the isolate (slice 1).
    const seq = (try logic.onChainTick(100)).?;
    const plan = seq.items[seq.len - 1];
    var r = binary.Reader.init(plan.body);
    const decoded = try consensus_driver.decodeLogBody(&r, &.{});
    switch (decoded.op) {
        .capture => |record| {
            try testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try testing.expectEqual(@as(u8, 1), record.host_id);
            try testing.expectEqual(@as(u128, 3), record.host_state_id);
            try testing.expectEqual(@as(u32, 1), record.n);
        },
        else => return error.ExpectedCapture,
    }
}

test "snapshot restore preserves a finished self-authored chain and its ownership" {
    const testing = std.testing;
    const hosts = 3;

    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);

    var dumps: [hosts]std.ArrayList(u8) = @splat(.empty);
    defer for (&dumps) |*d| d.deinit(testing.allocator);
    var src_states: [hosts]u128 = @splat(0);

    {
        const src_cfg = try file.testConfig(src_dir, hosts, 0, .{});
        var src_ctrl: resources.Controller = undefined;
        try src_ctrl.init(testing.allocator, &src_cfg);
        defer src_ctrl.deinit();
        var src_consensus = try src_ctrl.initConsensus(hosts, src_cfg.ring_ops_exponent);
        defer src_ctrl.deinitConsensus(&src_consensus);

        var sets: [hosts]state.IndexState = undefined;
        for (&sets) |*st| try src_ctrl.initIndexState(st);
        defer for (&sets) |*st| src_ctrl.deinitIndexState(st);

        sets[1].state = 5;
        sets[1].terminal = 3;
        src_states[1] = sets[1].state;

        var members = [_]u128{ 1, 3, 5 };
        var chains = [_]state.ChainPersisted{.{
            .key = .{ .lost_host = 1, .epoch = 0 },
            .terminal = 3,
            .position = 2,
            .last_host = 1,
            .last_state = 5,
            .finished = true,
            .members = &members,
            .parked = &.{},
        }};
        const persisted = state.LogPersisted{ .chains = &chains };

        // The finished chain lives in the lost host's own snapshot: host 1's
        // log replica is the opening isolate author, so ownership derives the
        // self-authored predicate after restore.
        try src_ctrl.dumpIndexState(&sets[1], &persisted, &dumps[1]);
        try src_ctrl.dumpIndexState(&sets[0], &.{}, &dumps[0]);
    }

    var tgt_tmp = testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    const tgt_cfg = try file.testConfig(tgt_dir, hosts, 0, .{});

    var tgt_ctrl: resources.Controller = undefined;
    try tgt_ctrl.init(testing.allocator, &tgt_cfg);
    defer tgt_ctrl.deinit();
    var consensus = try tgt_ctrl.initConsensus(hosts, tgt_cfg.ring_ops_exponent);
    defer tgt_ctrl.deinitConsensus(&consensus);

    var sets: [hosts]state.IndexState = undefined;
    for (&sets) |*st| try tgt_ctrl.initIndexState(st);
    defer for (&sets) |*st| tgt_ctrl.deinitIndexState(st);
    var ptrs: [hosts]*state.IndexState = undefined;
    for (&sets, 0..) |*st, i| ptrs[i] = st;

    var logic = consensus_driver.IndexLogic.init(&tgt_ctrl, &consensus, &ptrs, 0);
    defer logic.deinitIsolation();
    logic.beginRecovery();

    for (0..2) |host| {
        var loaded = try tgt_ctrl.loadIndexState(dumps[host].items);
        tgt_ctrl.deinitIndexState(&sets[host]);
        sets[host] = loaded.st;
        sets[host].state = src_states[host];
        tgt_ctrl.installLogPersisted(
            logic.logs,
            @intCast(host),
            &loaded.log,
        ) catch |err| {
            tgt_ctrl.freeLogPersisted(&loaded.log);
            return err;
        };
        tgt_ctrl.freeLogPersisted(&loaded.log);
    }

    const ownership = logic.chainOwnership(1, 0) orelse return error.MissingRecoveredChain;
    try testing.expectEqual(@as(u8, 1), ownership.author);
    try testing.expect(ownership.isSelfAuthored());
    try testing.expect(logic.isSelfAuthoredChain(1, 0));
    const recovered = ownership.chain;
    try testing.expect(recovered.finished);
    try testing.expectEqual(@as(u32, 2), recovered.position);
    try testing.expectEqual(@as(u8, 1), recovered.last_host);
    try testing.expectEqual(@as(u128, 5), recovered.last_state);
    try testing.expectEqual(@as(usize, 3), recovered.members.items.len);

    // Finished chains are restored as finished: the recovery scan creates no
    // drive and the chain is never driven again.
    var view = consensus_driver.SurvivorView{};
    view.reachable.set(0);
    view.reachable.set(2);
    view.silent.set(1);
    try testing.expect(try logic.resumeRecoveredChains(view, 20));
    try testing.expectEqual(@as(usize, 0), logic.isolation.chains.items.len);
    try testing.expectEqual(@as(usize, 0), logic.isolation.targets.items.len);
    const tail_before = logic.logs[1].status.tail;
    try testing.expect((try logic.onChainTick(100)) == null);
    try testing.expectEqual(tail_before, logic.logs[1].status.tail);
    try testing.expect(logic.chainOf(1, 0).?.finished);
}

/// Applies one self-authored restart chain plan through the normal decision
/// and application path on the restored index driver.
fn applyRestoredOwnPlan(logic: *consensus_driver.IndexLogic, seq: *const consensus_driver.PlanSeq, voter: u8) !void {
    const plan = seq.items[seq.len - 1];
    logic.commitMutation(seq.slice(), 2, 0);
    if (logic.logs[plan.host].statusAt(plan.position).status == .none) {
        logic.onDecision(plan.host, voter, .{
            .state_id = plan.slice,
            .decision = .confirmed,
        });
    }
    const nop = try logic.onMutation(plan.host, .nop);
    logic.commitMutation(nop.slice(), 0, 0);
    try logic.applyBatch(plan.host);
    const log = &logic.logs[plan.host];
    if (log.applied_head > log.status.head) {
        const count = log.applied_head - log.status.head;
        if (count <= log.status.len()) log.cover(@intCast(count));
    }
}

test "snapshot restore after self-isolate apply resumes own chain without another isolate or epoch rise" {
    const testing = std.testing;
    const hosts = 3;

    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);

    var dumps: [hosts]std.ArrayList(u8) = @splat(.empty);
    defer for (&dumps) |*d| d.deinit(testing.allocator);
    var src_states: [hosts]u128 = @splat(0);

    {
        const src_cfg = try file.testConfig(src_dir, hosts, 0, .{});
        var src_ctrl: resources.Controller = undefined;
        try src_ctrl.init(testing.allocator, &src_cfg);
        defer src_ctrl.deinit();
        var src_consensus = try src_ctrl.initConsensus(hosts, src_cfg.ring_ops_exponent);
        defer src_ctrl.deinitConsensus(&src_consensus);

        var sets: [hosts]state.IndexState = undefined;
        for (&sets) |*st| try src_ctrl.initIndexState(st);
        defer for (&sets) |*st| src_ctrl.deinitIndexState(st);

        // Two old-epoch active sessions survived the self-isolate apply.
        sets[0].state = 1;
        _ = try src_ctrl.applyIndexOp(&sets[0], .{
            .create = .{ .compensator = "marker", .payload = "a" },
        });
        sets[0].state = 2;
        _ = try src_ctrl.applyIndexOp(&sets[0], .{
            .create = .{ .compensator = "marker", .payload = "b" },
        });
        const terminal: u128 = sets[0].state;
        const isolate_slice: u128 = terminal + 1;
        sets[0].terminal = terminal;
        sets[0].state = state.atEpochStart(sets[0].state, 1);
        src_states[0] = sets[0].state;

        var registry = [_]state.IsolationRecord{.{
            .host = 0,
            .epoch = 0,
            .slice = terminal,
            .decided = true,
        }};
        var members = [_]u128{isolate_slice};
        var chains = [_]state.ChainPersisted{.{
            .key = .{ .lost_host = 0, .epoch = 0 },
            .terminal = terminal,
            .position = 0,
            .last_host = 0,
            .last_state = isolate_slice,
            .finished = false,
            .members = &members,
            .parked = &.{},
        }};
        const persisted = state.LogPersisted{ .registry = &registry, .chains = &chains };

        // Host 0's own snapshot carries the data set, registry, and chain.
        try src_ctrl.dumpIndexState(&sets[0], &persisted, &dumps[0]);
        try src_ctrl.dumpIndexState(&sets[1], &.{}, &dumps[1]);
        try src_ctrl.dumpIndexState(&sets[2], &.{}, &dumps[2]);
    }

    var tgt_tmp = testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    var tgt_cfg = try file.testConfig(tgt_dir, hosts, 0, .{});
    const restart_peers = [_][]const u8{ "127.0.0.1", "127.0.0.1", "127.0.0.1" };
    tgt_cfg.cluster = .{ .peer_port = 0, .peers = &restart_peers };

    var tgt_ctrl: resources.Controller = undefined;
    try tgt_ctrl.init(testing.allocator, &tgt_cfg);
    defer tgt_ctrl.deinit();
    var consensus = try tgt_ctrl.initConsensus(hosts, tgt_cfg.ring_ops_exponent);
    defer tgt_ctrl.deinitConsensus(&consensus);

    var sets: [hosts]state.IndexState = undefined;
    for (&sets) |*st| try tgt_ctrl.initIndexState(st);
    defer for (&sets) |*st| tgt_ctrl.deinitIndexState(st);
    var ptrs: [hosts]*state.IndexState = undefined;
    for (&sets, 0..) |*st, i| ptrs[i] = st;

    var logic = consensus_driver.IndexLogic.init(&tgt_ctrl, &consensus, &ptrs, 0);
    defer logic.deinitIsolation();
    logic.beginRecovery();

    for (0..hosts) |host| {
        var loaded = try tgt_ctrl.loadIndexState(dumps[host].items);
        tgt_ctrl.deinitIndexState(&sets[host]);
        sets[host] = loaded.st;
        sets[host].state = src_states[host];
        tgt_ctrl.installLogPersisted(logic.logs, @intCast(host), &loaded.log) catch |err| {
            tgt_ctrl.freeLogPersisted(&loaded.log);
            return err;
        };
        tgt_ctrl.freeLogPersisted(&loaded.log);
    }

    const terminal: u128 = 2;
    try testing.expectEqual(@as(u32, 1), state.epochOf(sets[0].state));
    try testing.expectEqual(terminal, sets[0].terminal);
    try testing.expectEqual(@as(usize, 2), sets[0].order.len());
    const recovered = logic.chainOwnership(0, 0) orelse return error.MissingRecoveredChain;
    try testing.expect(recovered.isSelfAuthored());
    try testing.expect(!recovered.chain.finished);

    logic.beginRestart(0);
    try testing.expectEqual(consensus_driver.RestartPhase.finalizing, logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.immediate_finalization, logic.restart_probe.branch);
    try testing.expect(!logic.restart_probe.finalized);
    try testing.expect(!logic.recoveryDone());
    // Crash recovery must not author a second self_isolate.
    try testing.expectEqual(@as(u64, 1), logic.logs[0].status.tail);
    try testing.expectEqual(@as(u32, 1), state.epochOf(sets[0].state));

    const capture_seq = (try logic.onChainTick(1_000_000_000)).?;
    const capture_plan = capture_seq.items[capture_seq.len - 1];
    var capture_reader = binary.Reader.init(capture_plan.body);
    const capture_decoded = try consensus_driver.decodeLogBody(&capture_reader, &.{});
    switch (capture_decoded.op) {
        .capture => |record| {
            try testing.expectEqual(@as(u8, 0), record.lost_host_id);
            try testing.expectEqual(@as(u32, 2), record.n);
        },
        else => return error.ExpectedCapture,
    }
    try applyRestoredOwnPlan(&logic, &capture_seq, 1);
    try testing.expectEqual(@as(usize, 0), sets[0].order.len());
    try testing.expectEqual(@as(usize, 2), sets[0].replay_queue.count());
    try testing.expectEqual(@as(u32, 1), state.epochOf(sets[0].state));
    try testing.expectEqual(terminal, sets[0].terminal);

    const finish_seq = (try logic.onChainTick(1_000_000_500)).?;
    const finish_plan = finish_seq.items[finish_seq.len - 1];
    var finish_reader = binary.Reader.init(finish_plan.body);
    const finish_decoded = try consensus_driver.decodeLogBody(&finish_reader, &.{});
    switch (finish_decoded.op) {
        .capture_finish => |record| {
            try testing.expectEqual(@as(u8, 0), record.lost_host_id);
            try testing.expectEqual(capture_plan.slice, record.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try applyRestoredOwnPlan(&logic, &finish_seq, 1);

    try testing.expectEqual(consensus_driver.RestartPhase.operational, logic.restartPhase());
    try testing.expect(logic.restart_probe.finalized);
    try testing.expect(logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(u64, 1), logic.logs[0].status.tail);
    try testing.expectEqual(@as(u64, 0), logic.logs[0].applied_head);
    try testing.expectEqual(@as(u32, 1), state.epochOf(sets[0].state));
    try testing.expectEqual(terminal, sets[0].terminal);
    try testing.expectEqual(@as(usize, 2), sets[0].replay_queue.count());
    // The survivor recovery gate stays closed for the Phase 4 startup step.
    try testing.expect(!logic.recoveryDone());
    try testing.expect((try logic.onChainTick(2_000_000_000)) == null);
    try testing.expectEqual(@as(u64, 1), logic.logs[0].status.tail);
}

test "snapshot restore of a finished self-authored chain finalizes idempotently" {
    const testing = std.testing;
    const hosts = 3;

    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);

    var dumps: [hosts]std.ArrayList(u8) = @splat(.empty);
    defer for (&dumps) |*d| d.deinit(testing.allocator);
    var src_states: [hosts]u128 = @splat(0);

    const terminal: u128 = 3;
    const new_epoch_start = state.atEpochStart(4, 1);
    const finish_slice = new_epoch_start + 2;

    {
        const src_cfg = try file.testConfig(src_dir, hosts, 0, .{});
        var src_ctrl: resources.Controller = undefined;
        try src_ctrl.init(testing.allocator, &src_cfg);
        defer src_ctrl.deinit();
        var src_consensus = try src_ctrl.initConsensus(hosts, src_cfg.ring_ops_exponent);
        defer src_ctrl.deinitConsensus(&src_consensus);

        var sets: [hosts]state.IndexState = undefined;
        for (&sets) |*st| try src_ctrl.initIndexState(st);
        defer for (&sets) |*st| src_ctrl.deinitIndexState(st);

        sets[0].terminal = terminal;
        sets[0].state = new_epoch_start;
        src_states[0] = sets[0].state;

        var registry = [_]state.IsolationRecord{.{
            .host = 0,
            .epoch = 0,
            .slice = terminal,
            .decided = true,
        }};
        var members = [_]u128{ 1, finish_slice };
        var chains = [_]state.ChainPersisted{.{
            .key = .{ .lost_host = 0, .epoch = 0 },
            .terminal = terminal,
            .position = 1,
            .last_host = 0,
            .last_state = finish_slice,
            .finished = true,
            .members = &members,
            .parked = &.{},
        }};
        const persisted = state.LogPersisted{ .registry = &registry, .chains = &chains };

        try src_ctrl.dumpIndexState(&sets[0], &persisted, &dumps[0]);
        try src_ctrl.dumpIndexState(&sets[1], &.{}, &dumps[1]);
        try src_ctrl.dumpIndexState(&sets[2], &.{}, &dumps[2]);
    }

    var tgt_tmp = testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    var tgt_cfg = try file.testConfig(tgt_dir, hosts, 0, .{});
    const restart_peers = [_][]const u8{ "127.0.0.1", "127.0.0.1", "127.0.0.1" };
    tgt_cfg.cluster = .{ .peer_port = 0, .peers = &restart_peers };

    var tgt_ctrl: resources.Controller = undefined;
    try tgt_ctrl.init(testing.allocator, &tgt_cfg);
    defer tgt_ctrl.deinit();
    var consensus = try tgt_ctrl.initConsensus(hosts, tgt_cfg.ring_ops_exponent);
    defer tgt_ctrl.deinitConsensus(&consensus);

    var sets: [hosts]state.IndexState = undefined;
    for (&sets) |*st| try tgt_ctrl.initIndexState(st);
    defer for (&sets) |*st| tgt_ctrl.deinitIndexState(st);
    var ptrs: [hosts]*state.IndexState = undefined;
    for (&sets, 0..) |*st, i| ptrs[i] = st;

    var logic = consensus_driver.IndexLogic.init(&tgt_ctrl, &consensus, &ptrs, 0);
    defer logic.deinitIsolation();
    logic.beginRecovery();

    for (0..hosts) |host| {
        var loaded = try tgt_ctrl.loadIndexState(dumps[host].items);
        tgt_ctrl.deinitIndexState(&sets[host]);
        sets[host] = loaded.st;
        sets[host].state = src_states[host];
        tgt_ctrl.installLogPersisted(logic.logs, @intCast(host), &loaded.log) catch |err| {
            tgt_ctrl.freeLogPersisted(&loaded.log);
            return err;
        };
        tgt_ctrl.freeLogPersisted(&loaded.log);
    }

    try testing.expect(logic.chainOwnership(0, 0).?.isSelfAuthored());
    try testing.expect(logic.chainOf(0, 0).?.finished);

    logic.beginRestart(0);
    try testing.expectEqual(consensus_driver.RestartPhase.operational, logic.restartPhase());
    try testing.expect(logic.restart_probe.finalized);
    try testing.expectEqual(consensus_driver.RestartBranch.immediate_finalization, logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 1), logic.logs[0].status.tail);
    try testing.expectEqual(@as(u32, 1), state.epochOf(sets[0].state));
    try testing.expectEqual(terminal, sets[0].terminal);
    try testing.expectEqual(@as(usize, 2), logic.chainOf(0, 0).?.members.items.len);
    try testing.expect(!logic.recoveryDone());

    // Overlapping finalization calls and a chain tick stay idempotent: no
    // second reset, no new chain command and no duplicate finish event.
    logic.restartFinalized();
    logic.restartCaptureFinish(0);
    logic.reconcileRestart(0);
    try testing.expectEqual(consensus_driver.RestartPhase.operational, logic.restartPhase());
    try testing.expectEqual(@as(u64, 1), logic.logs[0].status.tail);
    try testing.expect((try logic.onChainTick(100)) == null);
    try testing.expectEqual(@as(u64, 1), logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 2), logic.chainOf(0, 0).?.members.items.len);
    try testing.expect(logic.chainOf(0, 0).?.finished);
    try testing.expect(!logic.recoveryDone());
}

// ============================================================================
// Phase 5: wait-for-capture restart across snapshot recovery
// ============================================================================

fn seedSnapshotWaitData(ctrl: *resources.Controller, st: *state.IndexState) !u128 {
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

test "snapshot restore of peer mid-chain isolation enters wait branch without duplicate own isolate" {
    const testing = std.testing;
    const hosts = 3;

    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);

    var dumps: [hosts]std.ArrayList(u8) = @splat(.empty);
    defer for (&dumps) |*d| d.deinit(testing.allocator);
    var src_states: [hosts]u128 = @splat(0);

    {
        const src_cfg = try file.testConfig(src_dir, hosts, 0, .{});
        var src_ctrl: resources.Controller = undefined;
        try src_ctrl.init(testing.allocator, &src_cfg);
        defer src_ctrl.deinit();
        var src_consensus = try src_ctrl.initConsensus(hosts, src_cfg.ring_ops_exponent);
        defer src_ctrl.deinitConsensus(&src_consensus);

        var sets: [hosts]state.IndexState = undefined;
        for (&sets) |*st| try src_ctrl.initIndexState(st);
        defer for (&sets) |*st| src_ctrl.deinitIndexState(st);

        const terminal = try seedSnapshotWaitData(&src_ctrl, &sets[0]);
        // The peer chain already applied only the active-session capture;
        // the pre-existing queued blob still awaits capture_compensate.
        try src_ctrl.enqueueCapturedSessions(&sets[0], &sets[1], 1, 0x44);
        sets[0].terminal = terminal;
        sets[0].state = state.atEpochStart(sets[0].state, 1);
        src_states[0] = sets[0].state;

        var registry = [_]state.IsolationRecord{.{
            .host = 0,
            .epoch = 0,
            .slice = terminal,
            .decided = true,
        }};
        var members = [_]u128{ 1, 3 };
        var chains = [_]state.ChainPersisted{.{
            .key = .{ .lost_host = 0, .epoch = 0 },
            .terminal = terminal,
            .position = 1,
            .last_host = 1,
            .last_state = 3,
            .finished = false,
            .members = &members,
            .parked = &.{},
        }};
        const persisted = state.LogPersisted{ .registry = &registry, .chains = &chains };
        // The chain lives on host 1's log (the peer isolation author).
        try src_ctrl.dumpIndexState(&sets[0], &.{}, &dumps[0]);
        try src_ctrl.dumpIndexState(&sets[1], &persisted, &dumps[1]);
        try src_ctrl.dumpIndexState(&sets[2], &.{}, &dumps[2]);
    }

    var tgt_tmp = testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    var tgt_cfg = try file.testConfig(tgt_dir, hosts, 0, .{});
    const restart_peers = [_][]const u8{ "127.0.0.1", "127.0.0.1", "127.0.0.1" };
    tgt_cfg.cluster = .{ .peer_port = 0, .peers = &restart_peers };

    var tgt_ctrl: resources.Controller = undefined;
    try tgt_ctrl.init(testing.allocator, &tgt_cfg);
    defer tgt_ctrl.deinit();
    var consensus = try tgt_ctrl.initConsensus(hosts, tgt_cfg.ring_ops_exponent);
    defer tgt_ctrl.deinitConsensus(&consensus);

    var sets: [hosts]state.IndexState = undefined;
    for (&sets) |*st| try tgt_ctrl.initIndexState(st);
    defer for (&sets) |*st| tgt_ctrl.deinitIndexState(st);
    var ptrs: [hosts]*state.IndexState = undefined;
    for (&sets, 0..) |*st, i| ptrs[i] = st;

    var logic = consensus_driver.IndexLogic.init(&tgt_ctrl, &consensus, &ptrs, 0);
    defer logic.deinitIsolation();
    logic.beginRecovery();

    for (0..hosts) |host| {
        var loaded = try tgt_ctrl.loadIndexState(dumps[host].items);
        tgt_ctrl.deinitIndexState(&sets[host]);
        sets[host] = loaded.st;
        sets[host].state = src_states[host];
        tgt_ctrl.installLogPersisted(logic.logs, @intCast(host), &loaded.log) catch |err| {
            tgt_ctrl.freeLogPersisted(&loaded.log);
            return err;
        };
        tgt_ctrl.freeLogPersisted(&loaded.log);
    }

    const ownership = logic.chainOwnership(0, 0) orelse return error.MissingRecoveredChain;
    try testing.expectEqual(@as(u8, 1), ownership.author);
    try testing.expect(!ownership.isSelfAuthored());
    try testing.expect(!ownership.chain.finished);
    try testing.expectEqual(@as(u32, 1), ownership.chain.position);
    try testing.expectEqual(@as(u128, 3), ownership.chain.last_state);
    try testing.expectEqual(@as(u32, 1), state.epochOf(sets[0].state));
    try testing.expectEqual(@as(u128, 5), sets[0].terminal);
    try testing.expectEqual(@as(usize, 0), sets[0].order.len());
    try testing.expectEqual(@as(usize, 1), sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 1), sets[1].replay_queue.count());

    // Startup reconciliation of the recovered peer isolation plus unfinished
    // chain enters the wait branch without authoring an own isolate or chain.
    logic.beginRestart(0);
    logic.reconcileRestart(0);
    try testing.expectEqual(consensus_driver.RestartPhase.awaiting_capture, logic.restartPhase());
    try testing.expectEqual(consensus_driver.RestartBranch.await_capture_finish, logic.restart_probe.branch);
    try testing.expect(!logic.clientReady());
    try testing.expectEqual(@as(u64, 1), logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 0), logic.logs[0].chains.count());
    try testing.expectEqual(@as(usize, 1), logic.logs[1].chains.count());
    try testing.expectEqual(@as(usize, 2), ownership.chain.members.items.len);
    var view = consensus_driver.SurvivorView{};
    view.reachable.set(0);
    view.reachable.set(1);
    try testing.expect((try logic.onRestartTick(view, 1_000)) == null);
    try testing.expectEqual(@as(u64, 1), logic.logs[0].status.tail);
    try testing.expectEqual(consensus_driver.RestartPhase.awaiting_capture, logic.restartPhase());
}

test "snapshot restore of finished peer chain finalizes directly without redelivery" {
    const testing = std.testing;
    const hosts = 3;

    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const src_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{src_tmp.sub_path[0..]});
    defer testing.allocator.free(src_dir);

    var dumps: [hosts]std.ArrayList(u8) = @splat(.empty);
    defer for (&dumps) |*d| d.deinit(testing.allocator);
    var src_states: [hosts]u128 = @splat(0);

    {
        const src_cfg = try file.testConfig(src_dir, hosts, 0, .{});
        var src_ctrl: resources.Controller = undefined;
        try src_ctrl.init(testing.allocator, &src_cfg);
        defer src_ctrl.deinit();
        var src_consensus = try src_ctrl.initConsensus(hosts, src_cfg.ring_ops_exponent);
        defer src_ctrl.deinitConsensus(&src_consensus);

        var sets: [hosts]state.IndexState = undefined;
        for (&sets) |*st| try src_ctrl.initIndexState(st);
        defer for (&sets) |*st| src_ctrl.deinitIndexState(st);

        const terminal = try seedSnapshotWaitData(&src_ctrl, &sets[0]);
        // Peer chain captured the active session and compensated the queued
        // blob byte-for-byte into the survivor's queue, then finished.
        try src_ctrl.enqueueCapturedSessions(&sets[0], &sets[1], 1, 0x44);
        try src_ctrl.moveQueue(&sets[0], &sets[1], 1);
        sets[0].terminal = terminal;
        sets[0].state = state.atEpochStart(sets[0].state, 1);
        src_states[0] = sets[0].state;

        var registry = [_]state.IsolationRecord{.{
            .host = 0,
            .epoch = 0,
            .slice = terminal,
            .decided = true,
        }};
        var members = [_]u128{ 1, 3, 5, 7 };
        var chains = [_]state.ChainPersisted{.{
            .key = .{ .lost_host = 0, .epoch = 0 },
            .terminal = terminal,
            .position = 3,
            .last_host = 1,
            .last_state = 7,
            .finished = true,
            .members = &members,
            .parked = &.{},
        }};
        const persisted = state.LogPersisted{ .registry = &registry, .chains = &chains };
        try src_ctrl.dumpIndexState(&sets[0], &.{}, &dumps[0]);
        try src_ctrl.dumpIndexState(&sets[1], &persisted, &dumps[1]);
        try src_ctrl.dumpIndexState(&sets[2], &.{}, &dumps[2]);
    }

    var tgt_tmp = testing.tmpDir(.{});
    defer tgt_tmp.cleanup();
    const tgt_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tgt_tmp.sub_path[0..]});
    defer testing.allocator.free(tgt_dir);
    var tgt_cfg = try file.testConfig(tgt_dir, hosts, 0, .{});
    const restart_peers = [_][]const u8{ "127.0.0.1", "127.0.0.1", "127.0.0.1" };
    tgt_cfg.cluster = .{ .peer_port = 0, .peers = &restart_peers };

    var tgt_ctrl: resources.Controller = undefined;
    try tgt_ctrl.init(testing.allocator, &tgt_cfg);
    defer tgt_ctrl.deinit();
    var consensus = try tgt_ctrl.initConsensus(hosts, tgt_cfg.ring_ops_exponent);
    defer tgt_ctrl.deinitConsensus(&consensus);

    var sets: [hosts]state.IndexState = undefined;
    for (&sets) |*st| try tgt_ctrl.initIndexState(st);
    defer for (&sets) |*st| tgt_ctrl.deinitIndexState(st);
    var ptrs: [hosts]*state.IndexState = undefined;
    for (&sets, 0..) |*st, i| ptrs[i] = st;

    var logic = consensus_driver.IndexLogic.init(&tgt_ctrl, &consensus, &ptrs, 0);
    defer logic.deinitIsolation();
    logic.beginRecovery();

    for (0..hosts) |host| {
        var loaded = try tgt_ctrl.loadIndexState(dumps[host].items);
        tgt_ctrl.deinitIndexState(&sets[host]);
        sets[host] = loaded.st;
        sets[host].state = src_states[host];
        tgt_ctrl.installLogPersisted(logic.logs, @intCast(host), &loaded.log) catch |err| {
            tgt_ctrl.freeLogPersisted(&loaded.log);
            return err;
        };
        tgt_ctrl.freeLogPersisted(&loaded.log);
    }

    try testing.expect(logic.chainOwnership(0, 0) != null);
    try testing.expect(!logic.isSelfAuthoredChain(0, 0));
    try testing.expect(logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(usize, 2), sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), sets[0].sessions.count());

    logic.beginRestart(0);
    logic.reconcileRestart(0);
    try testing.expectEqual(consensus_driver.RestartPhase.operational, logic.restartPhase());
    try testing.expect(logic.restart_probe.finalized);
    try testing.expectEqual(consensus_driver.RestartBranch.await_capture_finish, logic.restart_probe.branch);
    try testing.expect(logic.clientReady());
    try testing.expectEqual(@as(u64, 1), logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 0), logic.logs[0].chains.count());
    try testing.expectEqual(@as(usize, 1), logic.logs[1].chains.count());
    try testing.expectEqual(@as(usize, 2), sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), sets[0].replay_queue.count());
    try testing.expectEqual(@as(?u64, 0x33), try sets[1].replay_queue.peekRetryTime());

    // Direct finalization runs no redelivery pass: no chain plan, no restart
    // isolate and no session compensation record is authored.
    try testing.expect((try logic.onChainTick(100)) == null);
    var view = consensus_driver.SurvivorView{};
    view.reachable.set(0);
    view.reachable.set(1);
    try testing.expect((try logic.onRestartTick(view, 200)) == null);
    logic.reconcileRestart(0);
    logic.restartFinalized();
    logic.restartCaptureFinish(0);
    try testing.expectEqual(@as(u64, 1), logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 2), sets[1].replay_queue.count());
    try testing.expectEqual(consensus_driver.RestartPhase.operational, logic.restartPhase());
}

test "tagged consensus entries coalesce into ordered recovery tails" {
    const allocator = std.testing.allocator;
    const body_a = [_]u8{ 0xaa, 0x01 };
    const body_b = [_]u8{ 0xbb, 0x02 };

    var entries = [_]wal.ConsensusEntry{
        .{ .kind = .record, .slice = 202, .position = 2, .status = .none, .body = &body_b },
        .{ .kind = .record, .slice = 101, .position = 1, .status = .none, .body = &body_a },
        .{ .kind = .verdict, .slice = 101, .position = 1, .status = .rejected },
        .{ .kind = .verdict, .slice = 101, .position = 1, .status = .committed },
        .{ .kind = .verdict, .slice = 202, .position = 2, .status = .rejected },
    };
    const tail = try file.buildConsensusTail(allocator, 0, &entries, 0);
    defer {
        for (tail.records) |record| if (record.body.len != 0) allocator.free(record.body);
        allocator.free(tail.records);
    }
    try std.testing.expect(tail.has_positions);
    try std.testing.expectEqual(@as(usize, 2), tail.records.len);
    try std.testing.expectEqual(@as(u128, 101), tail.records[0].slice);
    try std.testing.expectEqual(@as(?u64, 1), tail.records[0].position);
    try std.testing.expectEqual(@as(?state.OpStatus, .committed), tail.records[0].status);
    try std.testing.expectEqualSlices(u8, &body_a, tail.records[0].body);
    try std.testing.expectEqual(@as(u128, 202), tail.records[1].slice);
    try std.testing.expectEqual(@as(?u64, 2), tail.records[1].position);
    try std.testing.expectEqual(@as(?state.OpStatus, .rejected), tail.records[1].status);
    try std.testing.expectEqualSlices(u8, &body_b, tail.records[1].body);

    // Records at or below the restored applied horizon are dropped.
    const trimmed = try file.buildConsensusTail(allocator, 0, &entries, 101);
    defer {
        for (trimmed.records) |record| if (record.body.len != 0) allocator.free(record.body);
        allocator.free(trimmed.records);
    }
    try std.testing.expect(trimmed.has_positions);
    try std.testing.expectEqual(@as(usize, 1), trimmed.records.len);
    try std.testing.expectEqual(@as(u128, 202), trimmed.records[0].slice);
    try std.testing.expectEqual(@as(?u64, 2), trimmed.records[0].position);

    // Positionless tagged records keep WAL order and sequential placement.
    const legacy_entries = [_]wal.ConsensusEntry{
        .{ .kind = .record, .slice = 10, .status = .none, .body = &body_a },
        .{ .kind = .record, .slice = 11, .status = .committed, .body = &body_b },
    };
    const legacy = try file.buildConsensusTail(allocator, 1, &legacy_entries, 0);
    defer {
        for (legacy.records) |record| if (record.body.len != 0) allocator.free(record.body);
        allocator.free(legacy.records);
    }
    try std.testing.expect(!legacy.has_positions);
    try std.testing.expectEqual(@as(usize, 2), legacy.records.len);
    try std.testing.expectEqual(@as(u128, 10), legacy.records[0].slice);
    try std.testing.expectEqual(@as(?state.OpStatus, null), legacy.records[0].status);
    try std.testing.expectEqual(@as(u128, 11), legacy.records[1].slice);
    try std.testing.expectEqual(@as(?state.OpStatus, .committed), legacy.records[1].status);
}

test "extractTaggedEntries classifies mixed ops and builds consensus tails" {
    const allocator = std.testing.allocator;
    const legacy = file.postOp(0x31);
    const tagged = try wal.encodeConsensusEntry(allocator, .{
        .kind = .record,
        .slice = 0x55,
        .position = 3,
        .status = .committed,
        .body = "abc",
    });
    defer allocator.free(tagged);

    const ops = [_][]const u8{ legacy[0..], tagged };
    var class = file.PairWalClass{};
    var entries: std.ArrayList(wal.ConsensusEntry) = .empty;
    defer entries.deinit(allocator);
    try file.extractTaggedEntries(allocator, &entries, &ops, &class);
    try std.testing.expectEqual(file.ReplayBranch.consensus, class.branch());
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expectEqual(@as(u128, 0x55), entries.items[0].slice);

    const tail = try file.buildConsensusTail(allocator, 2, entries.items, 0);
    defer {
        for (tail.records) |record| if (record.body.len != 0) allocator.free(record.body);
        allocator.free(tail.records);
    }
    try std.testing.expect(tail.has_positions);
    try std.testing.expectEqual(@as(usize, 1), tail.records.len);
    try std.testing.expectEqual(@as(?u64, 3), tail.records[0].position);
    try std.testing.expectEqualSlices(u8, "abc", tail.records[0].body);
}

test "untagged legacy WAL replays through the old startup path and returns no consensus tail" {
    const allocator = std.testing.allocator;
    var f: file.StartupPlain = undefined;
    try f.init();
    defer f.deinit();

    const ring_idx: u16 = 1;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const logger = try f.ctrl.getLogger(ring_idx);
    defer f.ctrl.releaseLogger(logger);

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x300;

    var empty: state.IndexState = undefined;
    try f.ctrl.initIndexState(&empty);
    defer f.ctrl.deinitIndexState(&empty);
    var dump: std.ArrayList(u8) = .empty;
    defer dump.deinit(allocator);
    try f.ctrl.dumpIndexState(&empty, &.{}, &dump);

    try f.ctrl.ensureIndexDir(index);
    const dir = try f.ctrl.indexDirPath(index);
    defer allocator.free(dir);
    const snapshot_path = try wal.snapshotPath(allocator, dir, host, index, tag);
    defer allocator.free(snapshot_path);
    try writeFileBytes(snapshot_path, dump.items);

    const writer = try openPairWriter(&f.ctrl, host, index, tag);
    var op_a = file.postOp(0x61);
    var op_b = file.postOp(0x62);
    try writer.write(tag + 1, writer.head, op_a[0..]);
    try writer.write(tag + 2, writer.head, op_b[0..]);
    file.flushWriterOnRing(&f.ctrl.rings[ring_idx], writer);
    f.ctrl.closeWalWrite(0, writer);

    const wal_path = try wal.walPath(allocator, dir, host, index, tag);
    defer allocator.free(wal_path);
    try f.ctrl.rewriteRegistry(index, .{
        .host_idx = host,
        .snapshot_path = snapshot_path,
        .wal_path = wal_path,
        .state = tag,
    });

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);

    const tail = try file.recoverPairIntoWithOutcomeAndTails(
        &f.ctrl,
        &f.ctrl.rings[ring_idx],
        &logger.logger,
        index,
        host,
        &st,
        &.{},
        null,
        allocator,
    );
    try std.testing.expect(tail == null);

    // The untagged WAL moved the data set through the walked head.
    try std.testing.expectEqual(tag + 2, st.state);
    try std.testing.expect(st.sessions.get(tag + 1) != null);
    try std.testing.expect(st.sessions.get(tag + 2) != null);
}

test "startup replay opens the winning leaf by its exact registry WAL path" {
    const allocator = std.testing.allocator;
    var f: file.StartupPlain = undefined;
    try f.init();
    defer f.deinit();

    const ring_idx: u16 = 1;
    try f.ctrl.initRing(ring_idx, 1);
    defer f.ctrl.rings[ring_idx].deinit();
    const logger = try f.ctrl.getLogger(ring_idx);
    defer f.ctrl.releaseLogger(logger);

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x280;

    var empty: state.IndexState = undefined;
    try f.ctrl.initIndexState(&empty);
    defer f.ctrl.deinitIndexState(&empty);
    var dump: std.ArrayList(u8) = .empty;
    defer dump.deinit(allocator);
    try f.ctrl.dumpIndexState(&empty, &.{}, &dump);

    try f.ctrl.ensureIndexDir(index);
    const dir = try f.ctrl.indexDirPath(index);
    defer allocator.free(dir);
    const snapshot_path = try wal.snapshotPath(allocator, dir, host, index, tag);
    defer allocator.free(snapshot_path);
    try writeFileBytes(snapshot_path, dump.items);

    // The canonical tag path exists for the writer, but the registry's
    // winning leaf is an alternate spelling carrying the same trailing tag.
    const canonical_path = try wal.walPath(allocator, dir, host, index, tag);
    defer allocator.free(canonical_path);
    const canonical_fd = try createWalFile(canonical_path);
    _ = std.os.linux.close(canonical_fd);

    const winning_path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/wal.alt.{d}.{d}.{x:0>32}",
        .{ dir, host, index, tag },
        0,
    );
    defer allocator.free(winning_path);
    const op_a = file.postOp(0x61);
    const op_b = file.postOp(0x62);
    const rec_a = try wal.encodeRecord(allocator, tag + 1, &op_a);
    defer allocator.free(rec_a);
    const rec_b = try wal.encodeRecord(allocator, tag + 2, &op_b);
    defer allocator.free(rec_b);
    var wal_bytes: std.ArrayList(u8) = .empty;
    defer wal_bytes.deinit(allocator);
    try wal_bytes.appendSlice(allocator, rec_a);
    try wal_bytes.appendSlice(allocator, rec_b);
    try writeFileBytes(winning_path, wal_bytes.items);

    try f.ctrl.rewriteRegistry(index, .{
        .host_idx = host,
        .snapshot_path = snapshot_path,
        .wal_path = winning_path,
        .state = tag,
    });

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);

    const tail = try file.recoverPairIntoWithOutcomeAndTails(
        &f.ctrl,
        &f.ctrl.rings[ring_idx],
        &logger.logger,
        index,
        host,
        &st,
        &.{},
        null,
        allocator,
    );
    try std.testing.expect(tail == null);

    // If the startup reader reconstructed the canonical path from the tag it
    // would see the empty file and replay nothing. Opening the exact registry
    // path restores and replays both tail records.
    try std.testing.expectEqual(tag + 2, st.state);
    try std.testing.expect(st.sessions.get(tag + 1) != null);
    try std.testing.expect(st.sessions.get(tag + 2) != null);
    const pair = wal.areaIndex(host, index, f.cfg.wal.hosts());
    const area = wal.Area.init(try f.ctrl.walArea(pair), f.cfg.wal.buffers(), f.cfg.wal.lba());
    try std.testing.expectEqual(@as(u32, @intCast(wal_bytes.items.len)), area.headers[0].data_len);
    try std.testing.expectEqual(@as(u64, 0), area.headers[0].buffer_seq);
    try std.testing.expectEqual(@as(u128, tag + 2), area.headers[0].last_state);
}

// ============================================================================
// Phase 4: durable adoption through elephant
// ============================================================================

fn adoptionDump(ctrl: *resources.Controller, state_y: u128, payload: []const u8) ![]u8 {
    var st: state.IndexState = undefined;
    try ctrl.initIndexState(&st);
    defer ctrl.deinitIndexState(&st);
    st.state = state_y;
    if (payload.len != 0) {
        _ = try ctrl.applyIndexOp(&st, .{
            .create = .{ .compensator = "marker", .payload = payload },
        });
    }
    return snapshot_transfer.testSnapshotDump(ctrl, &st, null);
}

fn adoptionHeader(host_idx: u8, index_idx: u16, state_y: u128, dump_len: usize) snapshot_transfer.Header {
    return .{
        .host_idx = host_idx,
        .index_idx = index_idx,
        .state = state_y,
        .dump_len = @intCast(dump_len),
    };
}

fn expectFileBytes(path: []const u8, expected: []const u8) !void {
    const bytes = try readRawFile(path);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, expected, bytes);
}

fn expectFileLen(path: []const u8, expected: usize) !void {
    const bytes = try readRawFile(path);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(expected, bytes.len);
}

fn flushWriterToFile(writer: *wal.WalWriteFile) void {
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

const AdoptionFixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    cfg: config.Config,
    ctrl: resources.Controller,
    logger: *resources.LoggerStuff,
    sets: [2]state.IndexState,

    fn init(self: *AdoptionFixture, slots: u32) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.dir = try std.fmt.allocPrint(
            std.testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        errdefer std.testing.allocator.free(self.dir);
        self.cfg = try file.testConfig(self.dir, 2, 1, .{ .slots = slots, .registry_keep = 2 });
        self.cfg.session_max_bytes = config.bytes(1024 * 1024);
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        errdefer self.ctrl.deinit();
        try self.ctrl.initRing(1, 1);
        errdefer self.ctrl.rings[1].deinit();
        try self.ctrl.initRing(2, 1);
        self.logger = try self.ctrl.getLogger(1);
        for (&self.sets) |*st| try self.ctrl.initIndexState(st);
    }

    fn deinit(self: *AdoptionFixture) void {
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        self.ctrl.releaseLogger(self.logger);
        self.ctrl.rings[2].deinit();
        self.ctrl.rings[1].deinit();
        self.ctrl.deinit();
        std.testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    fn host(self: *AdoptionFixture) file.Host {
        return .{
            .ctrl = &self.ctrl,
            .ring = &self.ctrl.rings[1],
            .log = &self.logger.logger,
            .ring_idx = 1,
            .index_idx = 0,
            .data_sets = &self.sets,
        };
    }

    fn elephant(self: *AdoptionFixture) file.Elephant {
        return .{ .ctrl = &self.ctrl, .log = &self.logger.logger, .ring_idx = 2 };
    }

    fn paths(self: *AdoptionFixture, host_idx: u8, tag: u128) !struct { snapshot: [:0]u8, wal: [:0]u8 } {
        try self.ctrl.ensureIndexDir(0);
        const dir = try self.ctrl.indexDirPath(0);
        defer self.ctrl.allocator.free(dir);
        return .{
            .snapshot = try wal.snapshotPath(self.ctrl.allocator, dir, host_idx, 0, tag),
            .wal = try wal.walPath(self.ctrl.allocator, dir, host_idx, 0, tag),
        };
    }
};

fn pairMark(ctrl: *resources.Controller, host_idx: u8, index_idx: u16) *wal.BufferHeader {
    const pair = wal.areaIndex(host_idx, index_idx, ctrl.cfg.wal.hosts());
    const area = ctrl.walArea(pair) catch unreachable;
    return wal.controlLineOf(area, ctrl.cfg.wal.buffers(), ctrl.cfg.wal.lba());
}

fn popElephantCrossTask(f: *AdoptionFixture) !cross_task.CrossTask {
    const cqe = file.cqeBefore(&f.ctrl.rings[2].ring, zigring.monotonicNs() + 2 * std.time.ns_per_s) orelse
        return error.ElephantDispatchTimeout;
    try std.testing.expectEqual(messages.CrossTaskMessageIdx, cqe.taskIdx());
    const slot_idx: u32 = @intCast(cqe.res);
    const task = f.ctrl.cross_slots.at(slot_idx).*;
    f.ctrl.cross_slots.release(slot_idx);
    return task;
}

fn readIndexReply(f: anytype) !cross_task.CrossTask {
    return file.recvReply(&f.ctrl, file.replyDeadline());
}

fn adoptionPathsDeinit(f: *AdoptionFixture, p: anytype) void {
    f.ctrl.allocator.free(p.snapshot);
    f.ctrl.allocator.free(p.wal);
}

test "phase 4 elephant adoption writes snapshot, empty WAL, then registry in order and retries through a seam" {
    const testing = std.testing;

    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ctrl.ensureIndexDir(0);

    const dir = try f.ctrl.indexDirPath(0);
    defer testing.allocator.free(dir);

    const old_tag: u128 = 0x50;
    const old_snapshot = try wal.snapshotPath(testing.allocator, dir, 0, 0, old_tag);
    defer testing.allocator.free(old_snapshot);
    const old_wal = try wal.walPath(testing.allocator, dir, 0, 0, old_tag);
    defer testing.allocator.free(old_wal);
    try writeRawFile(old_snapshot, "old-snapshot-bytes");
    try writeRawFile(old_wal, "old-wal-bytes");
    try f.ctrl.rewriteRegistry(0, .{
        .host_idx = 0,
        .snapshot_path = old_snapshot,
        .wal_path = old_wal,
        .state = old_tag,
    });
    const registry_path = try f.ctrl.registryPath(0);
    defer testing.allocator.free(registry_path);
    const old_registry = try readRawFile(registry_path);
    defer testing.allocator.free(old_registry);
    const old_snapshot_bytes = try readRawFile(old_snapshot);
    defer testing.allocator.free(old_snapshot_bytes);
    const old_wal_bytes = try readRawFile(old_wal);
    defer testing.allocator.free(old_wal_bytes);

    const new_tag: u128 = 0x70;
    const dump = try adoptionDump(&f.ctrl, new_tag, "received-snapshot");
    defer testing.allocator.free(dump);

    const k = try f.ctrl.snapshot_slots.acquire();
    const job = try f.ctrl.mintSnapshotAdoptionJob(0, 0, file.index_ring_idx, k, new_tag, dump);
    f.ctrl.snapshotAdoptionSlot(0, 0).* = job;
    defer {
        f.ctrl.snapshotAdoptionSlot(0, 0).* = null;
        f.ctrl.releaseSnapshotAdoptionJob(job);
    }
    f.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var el = f.elephant();

    // Seam before the snapshot write: nothing was written.
    f.ctrl.test_fail_adoption_step = .snapshot_write;
    el.adoptSnapshot(job);
    var reply = try readIndexReply(&f);
    try testing.expectEqual(cross_task.CrossTask.SnapshotAdoptFailed, std.meta.activeTag(reply));
    try testing.expectEqual(resources.AdoptionFailure.snapshot_write_failed, job.failure.?);
    try testing.expect(!pathExists(job.snapshot_path));
    try testing.expect(!pathExists(job.wal_path));
    try expectFileBytes(registry_path, old_registry);
    try testing.expectEqual(@as(u8, 0), pairMark(&f.ctrl, 0, 0).snapshot_in_progress);

    // Seam after the snapshot write: snapshot exists, WAL and registry do not.
    f.ctrl.test_fail_adoption_step = .after_snapshot_write;
    el.adoptSnapshot(job);
    reply = try readIndexReply(&f);
    try testing.expectEqual(cross_task.CrossTask.SnapshotAdoptFailed, std.meta.activeTag(reply));
    try testing.expectEqual(resources.AdoptionFailure.wal_create_failed, job.failure.?);
    try expectFileBytes(job.snapshot_path, dump);
    try testing.expect(!pathExists(job.wal_path));
    try expectFileBytes(registry_path, old_registry);
    try testing.expectEqual(@as(u8, 0), pairMark(&f.ctrl, 0, 0).snapshot_in_progress);

    // Seam after the WAL create: snapshot and empty WAL exist, registry stays
    // old, and the pre-commit failure clears the mark it published.
    f.ctrl.test_fail_adoption_step = .after_wal_create;
    el.adoptSnapshot(job);
    reply = try readIndexReply(&f);
    try testing.expectEqual(cross_task.CrossTask.SnapshotAdoptFailed, std.meta.activeTag(reply));
    try testing.expectEqual(resources.AdoptionFailure.registry_rewrite_failed, job.failure.?);
    try expectFileLen(job.wal_path, 0);
    try testing.expect(!job.fd.isHeld());
    try expectFileBytes(registry_path, old_registry);
    try testing.expectEqual(@as(u8, 0), pairMark(&f.ctrl, 0, 0).snapshot_in_progress);

    // Retry without the seam: same-tag files are truncated and the registry
    // commit lands; the old pair's files remain untouched.
    f.ctrl.test_fail_adoption_step = .none;
    el.adoptSnapshot(job);
    reply = try readIndexReply(&f);
    try testing.expectEqual(cross_task.CrossTask.SnapshotAdopted, std.meta.activeTag(reply));
    try testing.expect(job.committed);
    try testing.expect(job.failure == null);
    try testing.expect(job.fd.isHeld());
    try expectFileBytes(job.snapshot_path, dump);
    try expectFileLen(job.wal_path, 0);
    const mark = pairMark(&f.ctrl, 0, 0);
    try testing.expectEqual(@as(u8, 1), mark.snapshot_in_progress);
    try testing.expectEqual(@as(u16, @intCast(k)), mark.new_wal_buffer_idx);
    try testing.expectEqual(new_tag, mark.target_state);

    const entries = (try f.ctrl.loadRegistry(0)).?;
    defer f.ctrl.freeRegistry(entries);
    const winning = resources.Controller.lastLineFor(entries, 0).?;
    try testing.expectEqual(new_tag, winning.state);
    try testing.expectEqualStrings(job.snapshot_path, winning.snapshot_path);
    try testing.expectEqualStrings(job.wal_path, winning.wal_path);

    try expectFileBytes(old_snapshot, old_snapshot_bytes);
    try expectFileBytes(old_wal, old_wal_bytes);
}

test "phase 4 same-tag adoption overwrites stale orphan files" {
    const testing = std.testing;

    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ctrl.ensureIndexDir(0);

    const dir = try f.ctrl.indexDirPath(0);
    defer testing.allocator.free(dir);
    const tag: u128 = 0x80;
    const stale_snapshot = try wal.snapshotPath(testing.allocator, dir, 0, 0, tag);
    defer testing.allocator.free(stale_snapshot);
    const stale_wal = try wal.walPath(testing.allocator, dir, 0, 0, tag);
    defer testing.allocator.free(stale_wal);
    try writeRawFile(stale_snapshot, "stale-snapshot-must-be-truncated");
    try writeRawFile(stale_wal, "stale-wal-bytes-must-be-truncated");

    const dump = try adoptionDump(&f.ctrl, tag, "fresh");
    defer testing.allocator.free(dump);

    const k = try f.ctrl.snapshot_slots.acquire();
    const job = try f.ctrl.mintSnapshotAdoptionJob(0, 0, file.index_ring_idx, k, tag, dump);
    f.ctrl.snapshotAdoptionSlot(0, 0).* = job;
    defer {
        f.ctrl.snapshotAdoptionSlot(0, 0).* = null;
        f.ctrl.releaseSnapshotAdoptionJob(job);
    }
    f.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var el = f.elephant();
    el.adoptSnapshot(job);
    try testing.expectEqual(
        cross_task.CrossTask.SnapshotAdopted,
        std.meta.activeTag(try readIndexReply(&f)),
    );

    const written = try readRawFile(job.snapshot_path);
    defer testing.allocator.free(written);
    try testing.expectEqualSlices(u8, dump, written);
    try expectFileLen(job.wal_path, 0);
    const entries = (try f.ctrl.loadRegistry(0)).?;
    defer f.ctrl.freeRegistry(entries);
    try testing.expectEqual(tag, resources.Controller.lastLineFor(entries, 0).?.state);
}

test "phase 4 restart after registry commit recovers the new snapshot and WAL leaving the old WAL orphan" {
    const testing = std.testing;

    var f: StartupPmem = undefined;
    try f.init(1);
    defer f.deinit();

    const old_tag: u128 = 0x60;
    const new_tag: u128 = 0x70;

    try f.ctrl.ensureIndexDir(0);
    const dir = try f.ctrl.indexDirPath(0);
    defer testing.allocator.free(dir);
    const old_snapshot = try wal.snapshotPath(testing.allocator, dir, 0, 0, old_tag);
    defer testing.allocator.free(old_snapshot);
    const old_wal = try wal.walPath(testing.allocator, dir, 0, 0, old_tag);
    defer testing.allocator.free(old_wal);
    const new_snapshot = try wal.snapshotPath(testing.allocator, dir, 0, 0, new_tag);
    defer testing.allocator.free(new_snapshot);
    const new_wal = try wal.walPath(testing.allocator, dir, 0, 0, new_tag);
    defer testing.allocator.free(new_wal);

    var old_wal_bytes: []u8 = &.{};
    defer if (old_wal_bytes.len != 0) testing.allocator.free(old_wal_bytes);

    {
        try f.ctrl.initRing(1, 1);
        defer f.ctrl.rings[1].deinit();
        const logger = try f.ctrl.getLogger(1);
        defer f.ctrl.releaseLogger(logger);

        try writeRawFile(old_snapshot, "old-snapshot");
        try f.ctrl.rewriteRegistry(0, .{
            .host_idx = 0,
            .snapshot_path = old_snapshot,
            .wal_path = old_wal,
            .state = old_tag,
        });

        const old_writer = try openPairWriter(&f.ctrl, 0, 0, old_tag);
        // 16-byte frame + length + 1006 bytes = 1024 bytes, exactly one buffer.
        var old_data: [1006]u8 = undefined;
        @memset(&old_data, 0x33);
        try old_writer.write(old_tag + 1, old_tag, &old_data);
        flushWriterToFile(old_writer);
        old_wal_bytes = try readRawFile(old_wal);
        try testing.expect(old_wal_bytes.len != 0);

        const dump = try adoptionDump(&f.ctrl, new_tag, "restart-new");
        defer testing.allocator.free(dump);
        const k = try f.ctrl.snapshot_slots.acquire();
        const job = try f.ctrl.mintSnapshotAdoptionJob(0, 0, 1, k, new_tag, dump);
        // The controller owns the job across the restart cleanup; deinit releases it.
        f.ctrl.snapshotAdoptionSlot(0, 0).* = job;
        f.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

        var el = file.Elephant{ .ctrl = &f.ctrl, .log = &logger.logger, .ring_idx = 1 };
        el.adoptSnapshot(job);
        const reply = try file.recvReply(&f.ctrl, file.replyDeadline());
        try testing.expectEqual(cross_task.CrossTask.SnapshotAdopted, std.meta.activeTag(reply));
        try testing.expect(job.committed);

        // Crash after the registry commit, before the index's step-5 switch: the
        // old writer still owns the pair and the old WAL file is untouched.
        try testing.expectEqual(old_writer, f.ctrl.wal_writers[0].?);
        try expectFileBytes(old_wal, old_wal_bytes);
        f.ctrl.closeWalWrite(0, old_writer);
    }

    // Restart over the same directory and PMEM device.
    try f.reopen();
    try f.ctrl.initRing(1, 1);
    defer f.ctrl.rings[1].deinit();
    const logger2 = try f.ctrl.getLogger(1);
    defer f.ctrl.releaseLogger(logger2);

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);
    try file.recoverPair(&f.ctrl, &f.ctrl.rings[1], &logger2.logger, 0, 0, &st);

    try testing.expectEqual(new_tag, st.state);
    try testing.expect(st.sessions.get(new_tag) != null);
    const writer = f.ctrl.wal_writers[0].?;
    try testing.expectEqual(new_tag, writer.tag);
    try testing.expectEqual(new_tag, writer.head);
    try expectFileBytes(old_wal, old_wal_bytes);
    try expectFileLen(new_wal, 0);
    const entries = (try f.ctrl.loadRegistry(0)).?;
    defer f.ctrl.freeRegistry(entries);
    const winning = resources.Controller.lastLineFor(entries, 0).?;
    try testing.expectEqual(new_tag, winning.state);
    try testing.expectEqualStrings(new_snapshot, winning.snapshot_path);
    try testing.expectEqualStrings(new_wal, winning.wal_path);
}

test "phase 4 adoption corrupt registry requests a process stop and sends no reply" {
    const testing = std.testing;

    var f: file.ElephantFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ctrl.ensureIndexDir(0);
    const registry = try f.ctrl.registryPath(0);
    defer testing.allocator.free(registry);
    try writeRawFile(registry, "not a registry line\n");

    const dump = try adoptionDump(&f.ctrl, 0x71, "corrupt-registry");
    defer testing.allocator.free(dump);
    const k = try f.ctrl.snapshot_slots.acquire();
    const job = try f.ctrl.mintSnapshotAdoptionJob(0, 0, file.index_ring_idx, k, 0x71, dump);
    f.ctrl.snapshotAdoptionSlot(0, 0).* = job;
    defer {
        f.ctrl.snapshotAdoptionSlot(0, 0).* = null;
        f.ctrl.releaseSnapshotAdoptionJob(job);
    }
    f.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

    var el = f.elephant();
    el.adoptSnapshot(job);

    const cqe = file.cqeWithin(&f.ctrl.init_ring.ring, file.replyDeadline()) orelse
        return error.MissingStopRequest;
    try testing.expectEqual(messages.ProcessStopRequestIdx, cqe.taskIdx());
    try testing.expect(f.ctrl.rings[file.index_ring_idx].ring.popCQE() == null);
    try testing.expect(!job.fd.isHeld());
}

test "phase 4 adoption pre-dispatch validation busy procedure temp slot and second adoption defer without local change" {
    const testing = std.testing;

    var f: AdoptionFixture = undefined;
    try f.init(2);
    defer f.deinit();
    const host = f.host();
    var st: file.State = .{};

    const state_y: u128 = 0x90;
    const dump = try adoptionDump(&f.ctrl, state_y, "validated");
    defer testing.allocator.free(dump);
    const header = adoptionHeader(0, 0, state_y, dump.len);
    const paths = try f.paths(0, state_y);
    defer adoptionPathsDeinit(&f, paths);
    const registry_path = try f.ctrl.registryPath(0);
    defer testing.allocator.free(registry_path);

    const free_before = f.ctrl.snapshot_slots.freeCount();

    // Header mismatch and dump validation reject before any disk write.
    try testing.expectEqual(
        file.State.AdoptionStartResult.invalid_header,
        st.startAdoption(host, 1, header, dump),
    );
    try testing.expectEqual(
        file.State.AdoptionStartResult.invalid_header,
        st.startAdoption(host, 0, adoptionHeader(0, 0, 0, dump.len), dump),
    );
    try testing.expectEqual(
        file.State.AdoptionStartResult.invalid_header,
        st.startAdoption(host, 0, adoptionHeader(0, 1, state_y, dump.len), dump),
    );
    try testing.expectEqual(
        file.State.AdoptionStartResult.invalid_header,
        st.startAdoption(host, 0, adoptionHeader(0, 0, state_y, dump.len - 1), dump),
    );
    try testing.expectEqual(
        file.State.AdoptionStartResult.unsupported_version,
        st.startAdoption(host, 0, adoptionHeader(0, 0, state_y, 2), &.{ 0xff, 0xff }),
    );
    try testing.expectEqual(
        file.State.AdoptionStartResult.corrupt_dump,
        st.startAdoption(host, 0, adoptionHeader(0, 0, state_y, 4), &.{ 1, 0, 0xff, 0xff }),
    );
    // Stale/older-epoch headers are rejected before any disk write or dispatch.
    f.sets[0].applied[0] = state_y;
    try testing.expectEqual(
        file.State.AdoptionStartResult.stale,
        st.startAdoption(host, 0, header, dump),
    );
    f.sets[0].applied[0] = 0;
    f.sets[0].state = (@as(u128, 1) << 64) | 1;
    try testing.expectEqual(
        file.State.AdoptionStartResult.stale,
        st.startAdoption(host, 0, header, dump),
    );
    f.sets[0].state = 0;
    f.sets[0].terminal = (@as(u128, 1) << 64) | 1;
    try testing.expectEqual(
        file.State.AdoptionStartResult.stale,
        st.startAdoption(host, 0, header, dump),
    );
    f.sets[0].terminal = 0;
    try testing.expect(!pathExists(paths.snapshot));
    try testing.expect(!pathExists(paths.wal));
    try testing.expectEqual(@as(?[]resources.Controller.RegistryEntry, null), try f.ctrl.loadRegistry(0));
    try testing.expectEqual(free_before, f.ctrl.snapshot_slots.freeCount());

    // A busy local snapshot procedure defers under each guard.
    var dummy_job: resources.SnapshotJob = undefined;
    st.procedure = &dummy_job;
    try testing.expectEqual(
        file.State.AdoptionStartResult.deferred_busy,
        st.startAdoption(host, 0, header, dump),
    );
    st.procedure = null;
    var dummy_writer: wal.WalWriteFile = undefined;
    st.window = .{ .new = &dummy_writer, .old = &dummy_writer, .allocator = testing.allocator };
    try testing.expectEqual(
        file.State.AdoptionStartResult.deferred_busy,
        st.startAdoption(host, 0, header, dump),
    );
    st.window = null;
    st.pending_push = .{ .slot_idx = 0, .target_ring_idx = 2 };
    try testing.expectEqual(
        file.State.AdoptionStartResult.deferred_busy,
        st.startAdoption(host, 0, header, dump),
    );
    st.pending_push = null;
    try testing.expect(!pathExists(paths.snapshot));
    try testing.expect(!pathExists(paths.wal));

    // No temp ring slot: defer with no job, no slot change and no files.
    var held_slots: [2]u32 = undefined;
    var held: usize = 0;
    while (f.ctrl.snapshot_slots.freeCount() != 0) : (held += 1) {
        held_slots[held] = try f.ctrl.snapshot_slots.acquire();
    }
    try testing.expectEqual(@as(usize, 0), f.ctrl.snapshot_slots.freeCount());
    try testing.expectEqual(
        file.State.AdoptionStartResult.deferred_no_slot,
        st.startAdoption(host, 0, header, dump),
    );
    try testing.expect(f.ctrl.snapshotAdoptionSlot(0, 0).* == null);
    var i: usize = 0;
    while (i < held) : (i += 1) f.ctrl.snapshot_slots.release(held_slots[i]);
    try testing.expectEqual(free_before, f.ctrl.snapshot_slots.freeCount());
    try testing.expect(!pathExists(paths.snapshot));
    try testing.expect(!pathExists(paths.wal));

    // A second adoption for the same pair defers while the first is active.
    try testing.expectEqual(
        file.State.AdoptionStartResult.started,
        st.startAdoption(host, 0, header, dump),
    );
    const job = f.ctrl.snapshotAdoptionSlot(0, 0).*.?;
    try testing.expectEqual(file.State.AdoptionStartResult.deferred_active, st.startAdoption(host, 0, header, dump));
    try testing.expectEqual(job, f.ctrl.snapshotAdoptionSlot(0, 0).*.?);
    try testing.expect(f.ctrl.snapshotAdoptionActiveFor(0, 0));
    try testing.expectEqual(@as(usize, 1), f.ctrl.snapshot_slots.inUseCount());
    try testing.expect(!pathExists(job.snapshot_path));
    try testing.expect(!pathExists(job.wal_path));

    // Consume the dispatched request and release the job/slot.
    const task = try popElephantCrossTask(&f);
    try testing.expectEqual(cross_task.CrossTask.SnapshotAdopt, std.meta.activeTag(task));
    f.ctrl.snapshotAdoptionSlot(0, 0).* = null;
    f.ctrl.releaseSnapshotAdoptionJob(job);
    try testing.expectEqual(@as(usize, 0), f.ctrl.snapshot_slots.inUseCount());
}

test "phase 4 adoption IO failures map to reasons leave old pair valid and keep the elephant as the writer" {
    const testing = std.testing;

    var f: AdoptionFixture = undefined;
    try f.init(2);
    defer f.deinit();
    const host = f.host();
    var st: file.State = .{};

    const old_tag: u128 = 0x40;
    const state_y: u128 = 0x70;
    try f.ctrl.ensureIndexDir(0);
    const old_paths = try f.paths(0, old_tag);
    defer adoptionPathsDeinit(&f, old_paths);
    const old_snapshot_path = old_paths.snapshot;
    const old_wal_path = old_paths.wal;
    try writeRawFile(old_snapshot_path, "old-snapshot");
    const old_writer = try openPairWriter(&f.ctrl, 0, 0, old_tag);
    var old_data: [1006]u8 = undefined;
    @memset(&old_data, 0x22);
    try old_writer.write(old_tag + 1, old_tag, &old_data);
    flushWriterToFile(old_writer);
    try f.ctrl.rewriteRegistry(0, .{
        .host_idx = 0,
        .snapshot_path = old_snapshot_path,
        .wal_path = old_wal_path,
        .state = old_tag,
    });
    const registry_path = try f.ctrl.registryPath(0);
    defer testing.allocator.free(registry_path);
    const old_registry = try readRawFile(registry_path);
    defer testing.allocator.free(old_registry);
    const old_wal_bytes = try readRawFile(old_wal_path);
    defer testing.allocator.free(old_wal_bytes);

    const dump = try adoptionDump(&f.ctrl, state_y, "io-failure");
    defer testing.allocator.free(dump);
    const header = adoptionHeader(0, 0, state_y, dump.len);

    const cases = [_]struct {
        step: resources.AdoptionTestStep,
        direct_io: bool,
        registry_rename: bool,
        want: resources.AdoptionFailure,
    }{
        .{ .step = .snapshot_write, .direct_io = false, .registry_rename = false, .want = .snapshot_write_failed },
        .{ .step = .wal_create, .direct_io = false, .registry_rename = false, .want = .wal_create_failed },
        .{ .step = .none, .direct_io = true, .registry_rename = false, .want = .wal_create_failed },
        .{ .step = .registry_rewrite, .direct_io = false, .registry_rename = false, .want = .registry_rewrite_failed },
        .{ .step = .none, .direct_io = false, .registry_rename = true, .want = .registry_rewrite_failed },
    };
    for (cases) |case| {
        f.ctrl.test_fail_adoption_step = case.step;
        f.ctrl.test_fail_direct_io = case.direct_io;
        f.ctrl.test_fail_registry_rename = case.registry_rename;

        try testing.expectEqual(
            file.State.AdoptionStartResult.started,
            st.startAdoption(host, 0, header, dump),
        );
        const job = f.ctrl.snapshotAdoptionSlot(0, 0).*.?;
        const task = try popElephantCrossTask(&f);
        try testing.expectEqual(cross_task.CrossTask.SnapshotAdopt, std.meta.activeTag(task));
        var el = f.elephant();
        switch (task) {
            .SnapshotAdopt => |req| try testing.expect(el.handle(.{ .SnapshotAdopt = req })),
            else => unreachable,
        }
        const reply = try readIndexReply(&f);
        try testing.expectEqual(cross_task.CrossTask.SnapshotAdoptFailed, std.meta.activeTag(reply));
        try testing.expectEqual(case.want, job.failure.?);
        try testing.expect(!job.committed);
        st.resync(host);
        st.onReply(host, reply);
        try testing.expectEqual(resources.SnapshotAdoptionPhase.failed, job.phase);
        try testing.expect(!f.ctrl.snapshotAdoptionActiveFor(0, 0));
        try testing.expect(!job.slot_held);
        try testing.expectEqual(old_writer, f.ctrl.wal_writers[0].?);
        try expectFileBytes(registry_path, old_registry);
        try expectFileBytes(old_wal_path, old_wal_bytes);

        f.ctrl.test_fail_adoption_step = .none;
        f.ctrl.test_fail_direct_io = false;
        f.ctrl.test_fail_registry_rename = false;
    }

    const last = f.ctrl.snapshotAdoptionSlot(0, 0).*.?;
    f.ctrl.snapshotAdoptionSlot(0, 0).* = null;
    f.ctrl.releaseSnapshotAdoptionJob(last);
}

test "phase 4 adoption fdatasync and large writes happen on the elephant thread not the index thread" {
    const testing = std.testing;

    var f: AdoptionFixture = undefined;
    try f.init(2);
    defer f.deinit();
    const host = f.host();
    var st: file.State = .{};

    const state_y: u128 = 0x77;
    var payload: [16 * 1024]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 7 +% 1);
    const dump = try adoptionDump(&f.ctrl, state_y, &payload);
    defer testing.allocator.free(dump);
    try testing.expect(dump.len > snapshot_transfer.DUMP_CHUNK_MAX);
    const header = adoptionHeader(0, 0, state_y, dump.len);
    const paths = try f.paths(0, state_y);
    defer adoptionPathsDeinit(&f, paths);

    f.ctrl.test_snapshot_file_writes.store(0, .monotonic);
    f.ctrl.test_snapshot_syncs.store(0, .monotonic);
    f.ctrl.test_snapshot_io_tid.store(0, .monotonic);

    try testing.expectEqual(
        file.State.AdoptionStartResult.started,
        st.startAdoption(host, 0, header, dump),
    );
    const job = f.ctrl.snapshotAdoptionSlot(0, 0).*.?;

    // The index-side validation/dispatch performed no durable file I/O and
    // touched no local files; only the elephant runs the large writes/syncs.
    try testing.expectEqual(@as(u32, 0), f.ctrl.test_snapshot_file_writes.load(.acquire));
    try testing.expectEqual(@as(u32, 0), f.ctrl.test_snapshot_syncs.load(.acquire));
    try testing.expect(!pathExists(paths.snapshot));
    try testing.expect(!pathExists(paths.wal));

    const task = try popElephantCrossTask(&f);
    try testing.expectEqual(cross_task.CrossTask.SnapshotAdopt, std.meta.activeTag(task));

    const Ctx = struct {
        ctrl: *resources.Controller,
        log: *logging.Logger,
        job: *resources.SnapshotAdoptionJob,
        tid: i32 = 0,
        fn run(ctx: *@This()) void {
            ctx.tid = @intCast(std.os.linux.gettid());
            var el = file.Elephant{ .ctrl = ctx.ctrl, .log = ctx.log, .ring_idx = 2 };
            el.adoptSnapshot(ctx.job);
        }
    };
    const main_tid: i32 = @intCast(std.os.linux.gettid());
    var ctx = Ctx{ .ctrl = &f.ctrl, .log = &f.logger.logger, .job = job };
    const thread = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
    thread.join();

    const reply = try readIndexReply(&f);
    try testing.expectEqual(cross_task.CrossTask.SnapshotAdopted, std.meta.activeTag(reply));
    try testing.expect(f.ctrl.test_snapshot_file_writes.load(.acquire) >= 2);
    try testing.expect(f.ctrl.test_snapshot_syncs.load(.acquire) >= 2);
    const io_tid = f.ctrl.test_snapshot_io_tid.load(.acquire);
    try testing.expectEqual(ctx.tid, io_tid);
    try testing.expect(io_tid != main_tid);
    try expectFileLen(paths.snapshot, dump.len);
    try expectFileLen(paths.wal, 0);

    st.resync(host);
    st.onReply(host, reply);
    f.ctrl.snapshotAdoptionSlot(0, 0).* = null;
    f.ctrl.releaseSnapshotAdoptionJob(job);
}

test "phase 4 index step 5 waits for the old writer, switches the pair, retries a failed copy and keeps the old WAL orphan" {
    const testing = std.testing;

    var f: AdoptionFixture = undefined;
    try f.init(2);
    defer f.deinit();
    const host = f.host();
    var st: file.State = .{};

    const old_tag: u128 = 0x40;
    const state_y: u128 = 0x70;
    try f.ctrl.ensureIndexDir(0);
    const old_paths = try f.paths(0, old_tag);
    defer adoptionPathsDeinit(&f, old_paths);
    const old_snapshot_path = old_paths.snapshot;
    try writeRawFile(old_snapshot_path, "old-snapshot");
    const old_writer = try openPairWriter(&f.ctrl, 0, 0, old_tag);
    const old_fd = res_handle.borrow(&old_writer.fd);

    // One flushed buffer, then one filled buffer still awaiting its flush:
    // step 5 must drain the old writer's flush/in-flight completion first.
    var data: [1006]u8 = undefined;
    @memset(&data, 0x21);
    try old_writer.write(old_tag + 1, old_tag, &data);
    flushWriterToFile(old_writer);
    @memset(&data, 0x22);
    try old_writer.write(old_tag + 2, old_tag + 1, &data);
    try testing.expect(old_writer.isQuiet());
    try testing.expectEqual(@as(u64, 1), old_writer.flushed_upto);

    try f.ctrl.rewriteRegistry(0, .{
        .host_idx = 0,
        .snapshot_path = old_paths.snapshot,
        .wal_path = old_paths.wal,
        .state = old_tag,
    });

    const dump = try adoptionDump(&f.ctrl, state_y, "step5");
    defer testing.allocator.free(dump);
    const header = adoptionHeader(0, 0, state_y, dump.len);
    const new_paths = try f.paths(0, state_y);
    defer adoptionPathsDeinit(&f, new_paths);

    try testing.expectEqual(
        file.State.AdoptionStartResult.started,
        st.startAdoption(host, 0, header, dump),
    );
    const job = f.ctrl.snapshotAdoptionSlot(0, 0).*.?;
    defer {
        f.ctrl.snapshotAdoptionSlot(0, 0).* = null;
        f.ctrl.releaseSnapshotAdoptionJob(job);
    }

    const task = try popElephantCrossTask(&f);
    var el = f.elephant();
    switch (task) {
        .SnapshotAdopt => |req| try testing.expect(el.handle(.{ .SnapshotAdopt = req })),
        else => unreachable,
    }
    const reply = try readIndexReply(&f);
    try testing.expectEqual(cross_task.CrossTask.SnapshotAdopted, std.meta.activeTag(reply));
    st.resync(host);
    st.onReply(host, reply);
    try testing.expectEqual(resources.SnapshotAdoptionPhase.switch_pending, job.phase);
    try testing.expect(f.ctrl.snapshotAdoptionActiveFor(0, 0));
    try testing.expect(job.slot_held);
    try testing.expectEqual(@as(u8, 1), pairMark(&f.ctrl, 0, 0).snapshot_in_progress);
    try testing.expectEqual(state_y, pairMark(&f.ctrl, 0, 0).target_state);

    // First pump kicks the old writer's pending flush; no switch yet.
    st.pumpAdoptions(host);
    try testing.expectEqual(resources.SnapshotAdoptionPhase.switch_pending, job.phase);
    try testing.expectEqual(old_writer, f.ctrl.wal_writers[0].?);
    try testing.expect(job.switch_writer == null);
    try testing.expect(f.ctrl.snapshotAdoptionActiveFor(0, 0));

    // Drain the flush completion through the existing ring machinery.
    var saw_completion = false;
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (!saw_completion) {
        if (f.ctrl.rings[1].ring.popCQE()) |cqe| {
            file.stepWindowCQE(&f.ctrl, host, &st, cqe);
            saw_completion = true;
            break;
        }
        if (zigring.monotonicNs() >= deadline) return error.FlushCompletionTimeout;
        std.atomic.spinLoopHint();
    }
    try testing.expect(old_writer.isQuiet());

    // A failed pair-area copy before the switch keeps the old writer and the
    // pending retry state; the next pass succeeds.
    f.ctrl.test_fail_adoption_pair_copy = true;
    st.pumpAdoptions(host);
    try testing.expectEqual(resources.SnapshotAdoptionPhase.switch_pending, job.phase);
    try testing.expectEqual(old_writer, f.ctrl.wal_writers[0].?);
    try testing.expect(job.switch_writer != null);
    try testing.expect(f.ctrl.snapshotAdoptionActiveFor(0, 0));

    _ = f.ctrl.test_fail_adoption_pair_copy;
    st.pumpAdoptions(host);
    try testing.expectEqual(resources.SnapshotAdoptionPhase.switched, job.phase);
    try testing.expect(!f.ctrl.snapshotAdoptionActiveFor(0, 0));
    try testing.expect(!job.slot_held);
    try testing.expect(job.switch_writer == null);
    try testing.expectEqual(@as(u8, 0), pairMark(&f.ctrl, 0, 0).snapshot_in_progress);
    const new_writer = f.ctrl.wal_writers[0].?;
    try testing.expect(new_writer != old_writer);
    try testing.expectEqual(state_y, new_writer.tag);
    try testing.expectEqual(state_y, new_writer.head);
    try testing.expect(file.fdIsClosed(old_fd));
    try testing.expectEqual(@as(usize, 0), f.ctrl.snapshot_slots.inUseCount());

    const old_bytes_after_switch = try readRawFile(old_paths.wal);
    defer testing.allocator.free(old_bytes_after_switch);
    try testing.expect(old_bytes_after_switch.len != 0);

    // The pair writer now writes the new tagged WAL; the old WAL file stays
    // untouched as an orphan.
    var tail_data: [1006]u8 = undefined;
    @memset(&tail_data, 0x55);
    try new_writer.write(state_y + 1, state_y, &tail_data);
    flushWriterToFile(new_writer);
    try expectFileBytes(old_paths.wal, old_bytes_after_switch);
    const new_wal_bytes = try readRawFile(new_paths.wal);
    defer testing.allocator.free(new_wal_bytes);
    try testing.expect(new_wal_bytes.len != 0);
}

test "phase 4 queued adoption retries dispatch after cross-task backpressure" {
    const testing = std.testing;

    var f: AdoptionFixture = undefined;
    try f.init(2);
    defer f.deinit();
    const host = f.host();
    var st: file.State = .{};

    const state_y: u128 = 0xa0;
    const dump = try adoptionDump(&f.ctrl, state_y, "queued-dispatch");
    defer testing.allocator.free(dump);
    const header = adoptionHeader(0, 0, state_y, dump.len);
    const paths = try f.paths(0, state_y);
    defer adoptionPathsDeinit(&f, paths);

    // Fill every cross-task slot so the first dispatch is refused.
    const free_cross = f.ctrl.cross_slots.freeCount();
    const held = try testing.allocator.alloc(u32, free_cross);
    defer testing.allocator.free(held);
    var acquired: usize = 0;
    while (acquired < held.len) : (acquired += 1) {
        held[acquired] = try f.ctrl.cross_slots.acquire();
    }
    try testing.expectEqual(@as(usize, 0), f.ctrl.cross_slots.freeCount());

    try testing.expectEqual(
        file.State.AdoptionStartResult.started,
        st.startAdoption(host, 0, header, dump),
    );
    const job = f.ctrl.snapshotAdoptionSlot(0, 0).*.?;
    defer {
        f.ctrl.snapshotAdoptionSlot(0, 0).* = null;
        f.ctrl.releaseSnapshotAdoptionJob(job);
    }
    try testing.expectEqual(resources.SnapshotAdoptionPhase.queued, job.phase);
    try testing.expect(f.ctrl.rings[2].ring.popCQE() == null);
    try testing.expect(!pathExists(paths.snapshot));
    try testing.expect(!pathExists(paths.wal));

    // One slot returns; the next pass dispatches the queued request once.
    f.ctrl.cross_slots.release(held[0]);
    var i: usize = 1;
    while (i < held.len) : (i += 1) f.ctrl.cross_slots.release(held[i]);
    st.pumpAdoptions(host);
    try testing.expectEqual(resources.SnapshotAdoptionPhase.elephant, job.phase);
    const task = try popElephantCrossTask(&f);
    switch (task) {
        .SnapshotAdopt => |req| try testing.expectEqual(@intFromPtr(job), req.job),
        else => return error.UnexpectedTask,
    }
}

test "phase 4 active adoption defers a local snapshot tick" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg = try file.testConfig(dir, 1, 1, .{
        .size_barrier = config.mib(1),
        .interval = config.seconds(1),
        .slots = 2,
        .registry_keep = 8,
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

    try ctrl.ensureIndexDir(0);
    try testWriter(&ctrl, 0, 0x300, 1300, 1000);

    var sets = [_]state.IndexState{undefined};
    try ctrl.initIndexState(&sets[0]);
    defer ctrl.deinitIndexState(&sets[0]);
    sets[0].state = 0x301;

    const host = file.testHost(&ctrl, 1, logger, &sets);
    var st: file.State = .{};

    const k = try ctrl.snapshot_slots.acquire();
    const adoption = try ctrl.mintSnapshotAdoptionJob(0, 0, 1, k, 0x777, &.{});
    ctrl.snapshotAdoptionSlot(0, 0).* = adoption;
    defer {
        ctrl.snapshotAdoptionSlot(0, 0).* = null;
        ctrl.releaseSnapshotAdoptionJob(adoption);
    }
    ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(adoption) };
    adoption.phase = .elephant;

    const free_before = ctrl.snapshot_slots.freeCount();
    st.tickPass(host);
    try testing.expectEqual(@as(u32, 1), st.ticks);
    try testing.expect(st.procedure == null);
    try testing.expect(st.pending_push == null);
    try testing.expectEqual(free_before, ctrl.snapshot_slots.freeCount());
    try testing.expect(ctrl.rings[2].ring.popCQE() == null);

    // Switched on disk but not yet installed in memory: the local tick must
    // still wait so it cannot tag the old data set over the committed line.
    adoption.phase = .switched;
    st.tickPass(host);
    try testing.expectEqual(@as(u32, 2), st.ticks);
    try testing.expect(st.procedure == null);
    try testing.expectEqual(free_before, ctrl.snapshot_slots.freeCount());
    try testing.expect(ctrl.rings[2].ring.popCQE() == null);
}

test "phase 4 restart after commit recovers through the adoption mark over a full unflushed old buffer" {
    const testing = std.testing;

    var f: StartupPmem = undefined;
    try f.init(1);
    defer f.deinit();

    const old_tag: u128 = 0x60;
    const new_tag: u128 = 0x70;

    try f.ctrl.ensureIndexDir(0);
    const dir = try f.ctrl.indexDirPath(0);
    defer testing.allocator.free(dir);
    const old_snapshot = try wal.snapshotPath(testing.allocator, dir, 0, 0, old_tag);
    defer testing.allocator.free(old_snapshot);
    const old_wal = try wal.walPath(testing.allocator, dir, 0, 0, old_tag);
    defer testing.allocator.free(old_wal);
    const new_snapshot = try wal.snapshotPath(testing.allocator, dir, 0, 0, new_tag);
    defer testing.allocator.free(new_snapshot);
    const new_wal = try wal.walPath(testing.allocator, dir, 0, 0, new_tag);
    defer testing.allocator.free(new_wal);

    {
        try f.ctrl.initRing(1, 1);
        defer f.ctrl.rings[1].deinit();
        const logger = try f.ctrl.getLogger(1);
        defer f.ctrl.releaseLogger(logger);

        try writeRawFile(old_snapshot, "old-snapshot");
        try f.ctrl.rewriteRegistry(0, .{
            .host_idx = 0,
            .snapshot_path = old_snapshot,
            .wal_path = old_wal,
            .state = old_tag,
        });

        const old_writer = try openPairWriter(&f.ctrl, 0, 0, old_tag);
        // Exactly one full buffer, left unflushed: the pair battery has a
        // filled ordinal-0 line while the old WAL file is still empty.
        var old_data: [1006]u8 = undefined;
        @memset(&old_data, 0x33);
        try old_writer.write(old_tag + 1, old_tag, &old_data);
        try testing.expectEqual(@as(u64, 1), old_writer.current);
        try testing.expectEqual(@as(u64, 0), (try res_handle.fileSize(res_handle.borrow(&old_writer.fd))));

        const dump = try adoptionDump(&f.ctrl, new_tag, "mark-recovery");
        defer testing.allocator.free(dump);
        const k = try f.ctrl.snapshot_slots.acquire();
        const job = try f.ctrl.mintSnapshotAdoptionJob(0, 0, 1, k, new_tag, dump);
        f.ctrl.snapshotAdoptionSlot(0, 0).* = job;
        f.ctrl.snapshot_slots.at(k).* = .{ .status = .in_flight, .job = @intFromPtr(job) };

        var el = file.Elephant{ .ctrl = &f.ctrl, .log = &logger.logger, .ring_idx = 1 };
        el.adoptSnapshot(job);
        const reply = try file.recvReply(&f.ctrl, file.replyDeadline());
        try testing.expectEqual(cross_task.CrossTask.SnapshotAdopted, std.meta.activeTag(reply));
        try testing.expect(job.committed);
        const mark = pairMark(&f.ctrl, 0, 0);
        try testing.expectEqual(@as(u8, 1), mark.snapshot_in_progress);
        try testing.expectEqual(new_tag, mark.target_state);
        try testing.expectEqual(@as(u16, @intCast(k)), mark.new_wal_buffer_idx);

        // Crash after the commit, before index step 5: the old writer still
        // owns the pair and its WAL is still empty.
        try testing.expectEqual(old_writer, f.ctrl.wal_writers[0].?);
        try testing.expectEqual(@as(u64, 0), (try res_handle.fileSize(res_handle.borrow(&old_writer.fd))));
    }

    try f.reopen();
    try f.ctrl.initRing(1, 1);
    defer f.ctrl.rings[1].deinit();
    const logger2 = try f.ctrl.getLogger(1);
    defer f.ctrl.releaseLogger(logger2);

    var st: state.IndexState = undefined;
    try f.ctrl.initIndexState(&st);
    defer f.ctrl.deinitIndexState(&st);
    try file.recoverPair(&f.ctrl, &f.ctrl.rings[1], &logger2.logger, 0, 0, &st);

    try testing.expectEqual(new_tag, st.state);
    try testing.expect(st.sessions.get(new_tag) != null);
    const writer = f.ctrl.wal_writers[0].?;
    try testing.expectEqual(new_tag, writer.tag);
    try testing.expectEqual(new_tag, writer.head);
    try testing.expectEqual(@as(u64, 0), writer.current);
    try testing.expectEqual(@as(u64, 0), writer.cursor);
    try testing.expectEqual(@as(u8, 0), pairMark(&f.ctrl, 0, 0).snapshot_in_progress);
    try expectFileLen(old_wal, 0);
    try expectFileLen(new_wal, 0);
    const entries = (try f.ctrl.loadRegistry(0)).?;
    defer f.ctrl.freeRegistry(entries);
    try testing.expectEqual(new_tag, resources.Controller.lastLineFor(entries, 0).?.state);
}
