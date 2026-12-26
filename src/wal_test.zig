//! Tests for `wal.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const blog = @import("blog");
const binary = @import("binary.zig");
const config = @import("config.zig");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");
const barrier = @import("barrier.zig");

const file = @import("wal.zig");
const posix = std.posix;
const testing = std.testing;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

/// Acquires a battery for the fixtures below: `areas × stride` bytes aligned to
/// the area granule. `device` names a mapped device; `null` allocates zeroed
/// ordinary memory, which is what every fixture but the mapping itself wants.
/// Unlike the controller's battery, this one serves arbitrary geometries, so it
/// keeps its own body.
pub fn openTestBattery(
    allocator: std.mem.Allocator,
    lba: u32,
    device: ?[]const u8,
    areas: usize,
    stride: usize,
    page_size: usize,
) ![]u8 {
    const total = file.batterySize(areas, stride);
    const alignment: std.mem.Alignment = .fromByteUnits(file.areaGranule(lba, page_size));

    const device_path = device orelse {
        const raw = allocator.rawAlloc(total, alignment, @returnAddress()) orelse
            return error.OutOfMemory;
        const bytes = raw[0..total];
        @memset(bytes, 0);
        return bytes;
    };

    const path = try allocator.dupeSentinel(u8, device_path, 0);
    defer allocator.free(path);

    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR }, 0);
    const open_errno = std.os.linux.errno(fd_raw);
    if (open_errno != .SUCCESS) return std.posix.unexpectedErrno(open_errno);
    const fd: posix.fd_t = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);

    const size = try res_handle.fileSize(fd);
    if (size < total) return error.WalBatteryTooSmall;

    return try posix.mmap(
        null,
        total,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        fd,
        0,
    );
}

/// Releases a battery acquired by `openTestBattery`: ordinary memory goes back
/// to the allocator, a mapping is unmapped.
pub fn closeTestBattery(
    allocator: std.mem.Allocator,
    lba: u32,
    device: ?[]const u8,
    bytes: []u8,
    page_size: usize,
) void {
    if (device == null) {
        allocator.rawFree(
            bytes,
            .fromByteUnits(file.areaGranule(lba, page_size)),
            @returnAddress(),
        );
    } else {
        _ = std.os.linux.munmap(bytes.ptr, bytes.len);
    }
}

/// One pair's battery with a writer wired on it. The descriptor is a
/// placeholder: this stage's flushes end in the seam, not in the kernel.
pub const Pair = struct {
    /// What the writer sees: the mode decides the publishes and the flush flags.
    wal_cfg: config.Wal,
    /// How the bytes were acquired: `null` is ordinary memory, so a PMEM-shaped
    /// pair is the barrier module's no-op seam over DRAM.
    battery_device: ?[]const u8,
    stride: usize,
    bytes: []u8,
    writer: file.WalWriteFile,

    /// The pair the write-path suite drives: shmem while the barrier's
    /// publishes are real, PMEM-shaped once they are compiled out. That is the
    /// plan's §E1 seam read from the other side: with no writeback left, a
    /// battery of ordinary memory is just memory, so the same suite proves the
    /// mode adds nothing but the persistence.
    ///
    /// `lba` is raw bytes here: these tests cover internal geometry down to a
    /// 512-byte LBA, which a config document can no longer express.
    pub fn acquire(buffers: u32, lba: u32, tag: u128) !Pair {
        if (barrier.enabled) {
            const wal_cfg: config.Wal = .{
                .shmem = .{ .dir = "wal", .shm = "shm", .buffers = buffers, .lba = .{ .raw = lba } },
            };
            return acquireIn(wal_cfg, buffers, lba, tag);
        }
        return acquirePmem(buffers, lba, tag);
    }

    /// A PMEM-shaped pair: the writer publishes through the barrier module and
    /// flushes with `RWF.DSYNC`, over a battery carved out of ordinary memory.
    pub fn acquirePmem(buffers: u32, lba: u32, tag: u128) !Pair {
        const wal_cfg: config.Wal = .{
            .pmem = .{ .dir = "wal", .device = "wal", .buffers = buffers, .lba = .{ .raw = lba } },
        };
        return acquireIn(wal_cfg, buffers, lba, tag);
    }

    fn acquireIn(wal_cfg: config.Wal, buffers: u32, lba: u32, tag: u128) !Pair {
        const device: ?[]const u8 = null;
        const page = std.heap.pageSize();
        const stride = file.areaStride(buffers, lba, page);
        const bytes = try openTestBattery(testing.allocator, lba, device, 1, stride, page);

        var pair = Pair{
            .wal_cfg = wal_cfg,
            .battery_device = device,
            .stride = stride,
            .bytes = bytes,
            .writer = file.WalWriteFile.init(.{}, file.Area.init(bytes, buffers, lba), wal_cfg, 0, 0, tag),
        };
        // What adoption publishes before the registry append: the ordinal-0
        // zero-terminator, carrying the tag as its resume state.
        pair.writer.publishTerminator(0, tag, 0);
        return pair;
    }

    pub fn release(self: *Pair) void {
        closeTestBattery(testing.allocator, self.wal_cfg.lba(), self.battery_device, self.bytes, std.heap.pageSize());
    }
};

/// Creates (or empties) one file of the fixture. The scratch files are cache
/// files by nature: a test mutates them a byte at a time and reads them whole.
fn createFile(path: [:0]const u8) !posix.fd_t {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return @intCast(fd_raw);
}

/// Creates (or empties) the fixture's WAL leaf with `O_DIRECT`: the bytes are
/// written and read the way a live leaf is, so a cached read can never stand in
/// for a direct one.
fn createWalLeaf(path: [:0]const u8) !posix.fd_t {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .DIRECT = true }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return @intCast(fd_raw);
}

/// Opens an existing file through a buffered descriptor. The fixture's
/// byte-level checks take arbitrary buffers and lengths, which a direct
/// descriptor refuses.
fn openBuffered(path: [:0]const u8) !posix.fd_t {
    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR }, 0);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return @intCast(fd_raw);
}

/// A synthetic WAL file over a pair's battery.
///
/// Records go through a real writer, and every buffer its flush submits is
/// copied to the file at that buffer's own offset — exactly where a live ring
/// would put it — so the file holds what a running system leaves behind. A
/// flush held back leaves its buffer in the battery, which is the chain a PMEM
/// read appends to the file's bytes.
pub const Synth = struct {
    pair: Pair,
    tmp: std.testing.TmpDir,
    root: []u8,
    path: [:0]u8,
    fd: posix.fd_t,
    /// The same file through a buffered descriptor: the byte-level checks and
    /// the corruption writes take arbitrary buffers and lengths.
    inspect: posix.fd_t,
    /// The first ordinal whose flush is held back instead of written and
    /// completed.
    hold_from: u64 = std.math.maxInt(u64),

    pub fn init(self: *Synth, buffers: u32, lba: u32, tag: u128, pmem: bool) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();

        self.root = try std.fmt.allocPrint(
            testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        errdefer testing.allocator.free(self.root);

        self.path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/wal", .{self.root}, 0);
        errdefer testing.allocator.free(self.path);

        // The fixture flushes and reads the leaf directly, so the filesystem
        // has to take this geometry. A host whose declared granule it cannot
        // divide is skipped, not served quietly from the cache.
        const root_z = try testing.allocator.dupeSentinel(u8, self.root, 0);
        defer testing.allocator.free(root_z);
        const dir_fd_raw = std.os.linux.open(root_z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
        const dir_errno = std.os.linux.errno(dir_fd_raw);
        if (dir_errno != .SUCCESS) return std.posix.unexpectedErrno(dir_errno);
        const dir_fd: posix.fd_t = @intCast(dir_fd_raw);
        defer _ = std.os.linux.close(dir_fd);
        const probe = try res_handle.dioAlign(dir_fd);
        if (!file.dioFits(lba, probe.mem, probe.off)) return error.SkipZigTest;

        self.fd = try createWalLeaf(self.path);
        errdefer _ = std.os.linux.close(self.fd);

        self.inspect = try openBuffered(self.path);
        errdefer _ = std.os.linux.close(self.inspect);

        self.hold_from = std.math.maxInt(u64);
        self.pair = if (pmem)
            try Pair.acquirePmem(buffers, lba, tag)
        else
            try Pair.acquire(buffers, lba, tag);
        self.pair.writer.fd = res_handle.adopt(self.fd);
    }

    pub fn deinit(self: *Synth) void {
        _ = std.os.linux.close(self.inspect);
        _ = std.os.linux.close(self.fd);
        self.pair.release();
        testing.allocator.free(self.path);
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Another file beside the WAL one, for the inputs a test mutates.
    pub fn scratch(self: *Synth, name: []const u8) !posix.fd_t {
        const scratch_path = try std.fmt.allocPrintSentinel(
            testing.allocator,
            "{s}/{s}",
            .{ self.root, name },
            0,
        );
        defer testing.allocator.free(scratch_path);
        return createFile(scratch_path);
    }

    /// Writes one flush run at its own offset and completes it, so the file
    /// sees exactly the bytes a live flush would have written.
    ///
    /// The descriptor is direct: the write takes the slice as it lies. That
    /// works because the run starts on an LBA multiple of the area's granule
    /// and is a whole number of LBAs long — not because this call rounds
    /// anything — so an allocation with a narrower granule would fail here
    /// instead of quietly buffering.
    ///
    /// A run reaching a held ordinal is neither written nor completed at all:
    /// the hold means "these buffers are still only in the battery", and the
    /// kernel cannot cut one submission into two writes.
    fn pumpFlush(self: *Synth) void {
        while (self.pair.writer.nextFlush()) |op| {
            const count: u32 = @intCast(op.data.len / self.pair.writer.lba);
            if (op.ordinal + count > self.hold_from) return;
            const at: posix.off_t = @intCast(op.offset);
            const res = std.os.linux.pwrite(self.fd, op.data.ptr, op.data.len, at);
            std.debug.assert(std.os.linux.errno(res) == .SUCCESS);
            self.pair.writer.onFlushDone(.{ .ok = @intCast(res) });
        }
    }

    /// Appends one record, chaining from the writer's own head.
    pub fn write(self: *Synth, state: u128, op: []u8) !void {
        try self.pair.writer.write(state, self.pair.writer.head, op);
        self.pumpFlush();
    }

    /// The read side over the file: `O_DIRECT`, the way a live leaf is read. A
    /// cache-backed fallback is not offered — the fixture has to prove the
    /// direct path, and a host that refuses the geometry is skipped at `init`.
    /// A non-null `area` appends the battery's chain.
    pub fn openRead(self: *Synth, area: ?file.Area) !file.WalReadFile {
        // The fsync makes the buffered writes visible to an `O_DIRECT` read:
        // that path does not consult the page cache.
        _ = std.os.linux.fsync(self.fd);

        const fd_raw = std.os.linux.open(self.path, .{ .ACCMODE = .RDONLY, .DIRECT = true }, 0);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        return file.WalReadFile.init(@intCast(fd_raw), self.pair.wal_cfg, area, 0, 0, self.pair.writer.tag);
    }
};

/// Drives a writer's flush state machine by hand: `hold` leaves a submitted
/// run in flight for the test to complete, while a synchronous harness retires
/// every run inside `pump`.
const FlushHarness = struct {
    writer: *file.WalWriteFile,
    submits: usize = 0,
    retired: usize = 0,
    last_ordinal: u64 = 0,
    last_count: u32 = 0,
    hold: bool = true,

    fn init(writer: *file.WalWriteFile, hold: bool) FlushHarness {
        return .{ .writer = writer, .hold = hold };
    }

    fn pump(self: *FlushHarness) void {
        while (true) {
            const op = self.writer.nextFlush() orelse return;
            const count: u32 = @intCast(op.data.len / self.writer.lba);
            self.submits += 1;
            self.last_ordinal = op.ordinal;
            self.last_count = count;
            if (self.hold) return;
            self.complete();
        }
    }

    fn complete(self: *FlushHarness) void {
        const count = self.writer.inflight_count;
        self.writer.onFlushDone(.{ .ok = @as(u64, count) * self.writer.lba });
        self.retired += count;
    }

    fn write(self: *FlushHarness, new_state: u128, floor: u128, data: []u8) !void {
        try self.writer.write(new_state, floor, data);
        self.pump();
    }
};

/// Fills the fixture's file with buffer-sized records and answers the states it
/// wrote.
pub fn fillRecords(synth: *Synth, states: []u128, base: u128) !void {
    var op: [file.fill_op]u8 = undefined;
    for (states, 0..) |*state, i| {
        state.* = base + 1 + @as(u128, i);
        file.recordOp(&op, state.*, 0);
        try synth.write(state.*, &op);
    }
}

test "records round-trip through their framing" {
    // The op lengths cross the uvarint byte counts: 1 byte up to 127, 2 up to
    // 16383, 3 from 16384 on.
    const op_lens = [_]usize{ 0, 1, 127, 128, 16383, 16384 };
    const state: u128 = 0x112233445566778899aabbccddeeff00;

    for (op_lens) |op_len| {
        const op = try testing.allocator.alloc(u8, op_len);
        defer testing.allocator.free(op);
        for (op, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 1);

        const framed = try file.encodeRecord(testing.allocator, state, op);
        defer testing.allocator.free(framed);
        try testing.expectEqual(file.framedLen(op_len), framed.len);

        const decoded = try file.decodeRecord(framed);
        try testing.expectEqual(state, decoded.state_idx);
        try testing.expectEqualSlices(u8, op, decoded.op);
        try testing.expectEqual(framed.len, decoded.len);
    }
}

test "a record frames its state, its length and its op" {
    const framed = try file.encodeRecord(testing.allocator, 0x0102, "ab");
    defer testing.allocator.free(framed);

    // A one-byte uvarint for a two-byte op.
    try testing.expectEqual(@as(usize, 16 + 1 + 2), framed.len);
    // The state is little-endian: its low byte comes first.
    try testing.expectEqual(@as(u8, 0x02), framed[0]);
    try testing.expectEqual(@as(u8, 0x01), framed[1]);
    for (framed[2..16]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    try testing.expectEqual(@as(u8, 2), framed[16]);
    try testing.expectEqualStrings("ab", framed[17..]);

    // An empty op still carries its length byte.
    const empty = try file.encodeRecord(testing.allocator, 0x0102, "");
    defer testing.allocator.free(empty);
    try testing.expectEqual(@as(usize, 17), empty.len);
    try testing.expectEqual(@as(u8, 0), empty[16]);
    try testing.expectEqual(@as(usize, 0), (try file.decodeRecord(empty)).op.len);
}

test "a torn frame and a zero state are refused" {
    var op = [_]u8{ 9, 9, 9 };
    const framed = try file.encodeRecord(testing.allocator, 0x42, &op);
    defer testing.allocator.free(framed);

    // Every strict prefix of a whole frame is a torn tail.
    for (0..framed.len) |cut| {
        try testing.expectError(error.CorruptInput, file.decodeRecord(framed[0..cut]));
    }

    // State 0 is the padding sentinel and the reserved empty state.
    var zero: [24]u8 = @splat(0);
    try testing.expectError(error.InvalidStateIdx, file.decodeRecord(&zero));

    // A varint that never terminates runs off the extent.
    var overlong: [32]u8 = @splat(0);
    overlong[0] = 1;
    @memset(overlong[16..27], 0x80);
    try testing.expectError(error.CorruptInput, file.decodeRecord(&overlong));
}

test "framed lengths match the uvarint widths" {
    try testing.expectEqual(@as(usize, 16 + 1 + 0), file.framedLen(0));
    try testing.expectEqual(@as(usize, 16 + 1 + 127), file.framedLen(127));
    try testing.expectEqual(@as(usize, 16 + 2 + 128), file.framedLen(128));
    try testing.expectEqual(@as(usize, 16 + 2 + 16383), file.framedLen(16383));
    try testing.expectEqual(@as(usize, 16 + 3 + 16384), file.framedLen(16384));
}

test "tagged consensus entries round-trip every shape" {
    const kinds = [_]file.ConsensusKind{ .record, .verdict };
    const statuses = [_]file.ConsensusStatus{ .none, .committed, .rejected };
    const body_lens = [_]usize{ 0, 1, 127, 128, 16383, 16384 };
    const slices = [_]u128{
        1,
        0x0102030405060708090a0b0c0d0e0f10,
        std.math.maxInt(u128),
    };
    const positions = [_]u64{
        0,
        1,
        0x0102030405060708,
        std.math.maxInt(u64),
    };

    var case_idx: usize = 0;
    for (kinds) |kind| {
        for (statuses) |status| {
            for (body_lens) |body_len| {
                const body = try testing.allocator.alloc(u8, body_len);
                defer testing.allocator.free(body);
                for (body, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% case_idx);

                const entry = file.ConsensusEntry{
                    .kind = kind,
                    .slice = slices[case_idx % slices.len],
                    .position = positions[case_idx % positions.len],
                    .status = status,
                    .body = body,
                };
                const encoded = try file.encodeConsensusEntry(testing.allocator, entry);
                defer testing.allocator.free(encoded);

                try testing.expectEqual(file.consensusEntryLen(body_len), encoded.len);
                try testing.expect(file.isTaggedConsensus(encoded));

                const decoded = try file.decodeConsensusEntry(encoded);
                try testing.expectEqual(entry.kind, decoded.kind);
                try testing.expectEqual(entry.slice, decoded.slice);
                try testing.expectEqual(entry.position, decoded.position);
                try testing.expectEqual(entry.status, decoded.status);
                try testing.expectEqualSlices(u8, body, decoded.body);

                switch (try file.decodeEntry(encoded)) {
                    .consensus => |tagged| {
                        try testing.expectEqual(entry.kind, tagged.kind);
                        try testing.expectEqual(entry.slice, tagged.slice);
                        try testing.expectEqual(entry.position, tagged.position);
                        try testing.expectEqual(entry.status, tagged.status);
                        try testing.expectEqualSlices(u8, body, tagged.body);
                    },
                    .legacy => return error.TestUnexpectedResult,
                }
                case_idx += 1;
            }
        }
    }

    // Untagged frames stay legacy data-set records.
    const legacy = "legacy data-set op";
    switch (try file.decodeEntry(legacy)) {
        .legacy => |op| try testing.expectEqualStrings(legacy, op),
        .consensus => return error.TestUnexpectedResult,
    }
}

test "malformed tagged consensus entries are refused" {
    const body = "abc";
    const valid = try file.encodeConsensusEntry(testing.allocator, .{
        .kind = .record,
        .slice = 0x1234,
        .position = 9,
        .status = .committed,
        .body = body,
    });
    defer testing.allocator.free(valid);

    var scratch: [64]u8 = undefined;
    const restore = struct {
        fn run(dst: []u8, src: []const u8) void {
            @memcpy(dst[0..src.len], src);
        }
    };

    // Bad magic is refused by the strict tagged decoder.
    restore.run(&scratch, valid);
    scratch[0] ^= 1;
    try testing.expectError(error.CorruptInput, file.decodeConsensusEntry(scratch[0..valid.len]));
    restore.run(&scratch, valid);
    scratch[7] = '2';
    try testing.expectError(error.CorruptInput, file.decodeConsensusEntry(scratch[0..valid.len]));

    // Unknown kind (including the reserved zero).
    for ([_]u8{ 0, 3, 255 }) |bad_kind| {
        restore.run(&scratch, valid);
        scratch[8] = bad_kind;
        try testing.expectError(error.CorruptInput, file.decodeConsensusEntry(scratch[0..valid.len]));
        try testing.expectError(error.CorruptInput, file.decodeEntry(scratch[0..valid.len]));
    }

    // Invalid status.
    restore.run(&scratch, valid);
    scratch[33] = 3;
    try testing.expectError(error.CorruptInput, file.decodeConsensusEntry(scratch[0..valid.len]));

    // Every strict prefix is a truncated entry.
    for (0..valid.len) |cut| {
        try testing.expectError(error.CorruptInput, file.decodeConsensusEntry(valid[0..cut]));
    }

    // Trailing bytes after the body are not part of the format.
    restore.run(&scratch, valid);
    scratch[valid.len] = 0;
    try testing.expectError(error.CorruptInput, file.decodeConsensusEntry(scratch[0 .. valid.len + 1]));

    // A body length beyond the remaining bytes is truncated/oversized.
    restore.run(&scratch, valid);
    scratch[34] = body.len + 1;
    try testing.expectError(error.CorruptInput, file.decodeConsensusEntry(scratch[0..valid.len]));

    // A noncanonical varint (3 encoded in two bytes) is refused.
    restore.run(&scratch, valid);
    scratch[34] = 0x83;
    scratch[35] = 0x00;
    @memcpy(scratch[36..][0..body.len], body);
    try testing.expectError(error.CorruptInput, file.decodeConsensusEntry(scratch[0 .. 34 + 2 + body.len]));

    // A body length above the WAL frame bound is oversized.
    restore.run(&scratch, valid);
    const huge_len = binary.putUvarint(scratch[34..], file.MAX_CONSENSUS_BODY + 1) catch unreachable;
    try testing.expectError(error.CorruptInput, file.decodeConsensusEntry(scratch[0 .. 34 + huge_len]));
}

test "consensus append helpers keep the outer WAL key non-decreasing" {
    var pair = try Pair.acquire(8, 1024, 0x100);
    defer pair.release();
    const writer = &pair.writer;

    const body_a = [_]u8{ 1, 2, 3 };
    const body_b = [_]u8{ 4, 5, 6, 7 };

    const first = try file.appendConsensusRecord(testing.allocator, writer, .{
        .kind = .record,
        .slice = 0x102,
        .position = 7,
        .status = .none,
        .body = &body_a,
    });
    try testing.expectEqual(@as(u128, 0x102), first);
    try testing.expectEqual(@as(u128, 0x102), writer.head);

    const second = try file.appendConsensusRecord(testing.allocator, writer, .{
        .kind = .record,
        .slice = 0x105,
        .position = 8,
        .status = .committed,
        .body = &body_b,
    });
    try testing.expectEqual(@as(u128, 0x105), second);
    try testing.expectEqual(@as(u128, 0x105), writer.head);

    // A verdict for an older slice stays at the current writer head.
    const normal_verdict = try file.appendConsensusVerdict(testing.allocator, writer, .{
        .kind = .verdict,
        .slice = 0x103,
        .position = 0,
        .status = .committed,
    });
    try testing.expectEqual(@as(u128, 0x105), normal_verdict);
    try testing.expectEqual(@as(u128, 0x105), writer.head);

    const late_verdict = try file.appendLateConsensusVerdict(testing.allocator, writer, .{
        .kind = .verdict,
        .slice = 0x101,
        .position = 0,
        .status = .rejected,
    });
    try testing.expectEqual(@as(u128, 0x105), late_verdict);
    try testing.expectEqual(@as(u128, 0x105), writer.head);

    // The late mode uses the writer head even when handed a higher slice.
    const probe = file.ConsensusEntry{ .kind = .verdict, .slice = 0x900, .status = .committed };
    try testing.expectEqual(@as(u128, 0x105), file.consensusAppendState(writer, probe, .late_verdict));
    try testing.expectEqual(@as(u128, 0x900), file.consensusAppendState(writer, probe, .normal));

    const third = try file.appendConsensusRecord(testing.allocator, writer, .{
        .kind = .record,
        .slice = 0x106,
        .position = 9,
        .status = .rejected,
        .body = &body_a,
    });
    try testing.expectEqual(@as(u128, 0x106), third);
    try testing.expectEqual(@as(u128, 0x106), writer.head);

    const expected_states = [_]u128{ 0x102, 0x105, 0x105, 0x105, 0x106 };
    const expected_kinds = [_]file.ConsensusKind{ .record, .record, .verdict, .verdict, .record };
    const expected_slices = [_]u128{ 0x102, 0x105, 0x103, 0x101, 0x106 };
    const expected_statuses = [_]file.ConsensusStatus{ .none, .committed, .committed, .rejected, .rejected };

    var offset: usize = 0;
    var index: usize = 0;
    while (offset < writer.cursor) : (index += 1) {
        const record = try file.decodeRecord(writer.data[offset..writer.cursor]);
        try testing.expectEqual(expected_states[index], record.state_idx);
        const entry = switch (try file.decodeEntry(record.op)) {
            .consensus => |value| value,
            .legacy => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(expected_kinds[index], entry.kind);
        try testing.expectEqual(expected_slices[index], entry.slice);
        try testing.expectEqual(expected_statuses[index], entry.status);
        offset += record.len;
    }
    try testing.expectEqual(expected_states.len, index);
}

test "padding a block's tail closes it on a buffer boundary" {
    const lbas = [_]u32{ 512, 1024, 4096, 16384, 65536, 1 << 20 };

    for (lbas) |lba| {
        // Validated in the config: a block close is always a buffer fill.
        try testing.expectEqual(@as(usize, 0), file.BLOCK % lba);
        const buffers = file.BLOCK / lba;

        var ordinal: u64 = 0;
        while (ordinal < 3 * buffers) : (ordinal += 1) {
            const offset = ordinal * lba;
            try testing.expectEqual(offset / file.BLOCK, file.blockOf(offset));
            try testing.expectEqual(
                @as(usize, @intCast((ordinal % buffers) * lba)),
                file.inBlockOffset(offset),
            );
            try testing.expectEqual(offset != 0 and file.inBlockOffset(offset) == 0, file.closesBlock(offset));

            // Padding the content remainder plus the CRC slot fills whole
            // buffers, so the slot never straddles two of them.
            const remain = file.blockRemain(offset);
            const closed_at = offset + remain + file.CRC_LEN;
            try testing.expectEqual(@as(usize, file.BLOCK), file.inBlockOffset(offset) + remain + file.CRC_LEN);
            try testing.expectEqual(@as(usize, 0), (remain + file.CRC_LEN) % lba);
            try testing.expect(file.closesBlock(closed_at));
            // The next record starts at the next block's first buffer.
            try testing.expectEqual(@as(usize, file.BLOCK_CONTENT), file.blockRemain(closed_at));
        }
    }

    try testing.expect(!file.closesBlock(0));
    try testing.expect(file.closesBlock(file.BLOCK));
    try testing.expect(file.closesBlock(3 * file.BLOCK));
    try testing.expect(!file.closesBlock(file.BLOCK - file.CRC_LEN));
}

test "the largest record a block holds is exactly BLOCK_CONTENT" {
    // 16 + uvarint + op == 1 MiB - 4: the op length that lands exactly, with
    // the three-byte uvarint such an op's length needs.
    const exact = file.BLOCK_CONTENT - 16 - 3;
    try testing.expectEqual(@as(usize, 3), binary.uvarintLen(exact));
    try testing.expectEqual(file.BLOCK_CONTENT, file.framedLen(exact));
    try testing.expectEqual(file.blockRemain(0), file.framedLen(exact));

    // One byte more fits no block, fresh or not.
    try testing.expect(file.framedLen(exact + 1) > file.blockRemain(0));
    try testing.expect(file.framedLen(exact + 1) > file.blockRemain(file.BLOCK));
}

test "the seeded fold composes over random splits" {
    var prng = std.Random.DefaultPrng.init(0x00C0_FFEE_1234_5678);
    const random = prng.random();

    var whole: [4096]u8 = undefined;
    random.bytes(&whole);

    // The fold's start of a block prefix is the CRC of nothing, which is zero.
    try testing.expectEqual(@as(u32, 0), blog.crc32c.hardwareCrc32C(whole[0..0]));
    try testing.expectEqual(
        blog.crc32c.hardwareCrc32C(whole[0..64]),
        blog.crc32c.composedCrc32C(0, whole[0..64]),
    );

    for (0..200) |_| {
        const a_len = random.intRangeAtMost(usize, 0, whole.len);
        const b_len = random.intRangeAtMost(usize, 0, whole.len - a_len);
        const total = a_len + b_len;
        const a = whole[0..a_len];
        const b = whole[a_len..][0..b_len];

        try testing.expectEqual(
            blog.crc32c.hardwareCrc32C(whole[0..total]),
            blog.crc32c.composedCrc32C(blog.crc32c.hardwareCrc32C(a), b),
        );

        // The same bytes folded piece by piece give the same CRC.
        var piecewise: u32 = 0;
        var split: usize = 0;
        while (split < total) {
            const piece_len = random.intRangeAtMost(usize, 1, total - split);
            piecewise = blog.crc32c.composedCrc32C(piecewise, whole[split..][0..piece_len]);
            split += piece_len;
        }
        try testing.expectEqual(blog.crc32c.hardwareCrc32C(whole[0..total]), piecewise);
    }
}

test "wal paths render 32 lowercase hex digits of the state" {
    const path = try file.walPath(testing.allocator, "wal", 3, 7, 0xABCDEF);
    defer testing.allocator.free(path);

    try testing.expectEqualStrings("wal/wal.3.7.00000000000000000000000000abcdef", path);
}

test "wal paths zero-pad a full-width state" {
    const state: u128 = 0x000102030405060708090a0b0c0d0e0f;
    const path = try file.walPath(testing.allocator, "/var/lib/mpy6a", 0, 0, state);
    defer testing.allocator.free(path);

    try testing.expectEqualStrings(
        "/var/lib/mpy6a/wal.0.0.000102030405060708090a0b0c0d0e0f",
        path,
    );
}

test "the pair area index is thread-major" {
    // Two indexes over three hosts: every index owns a contiguous run of
    // areas, hosts inside it.
    try testing.expectEqual(@as(usize, 0), file.areaIndex(0, 0, 3));
    try testing.expectEqual(@as(usize, 2), file.areaIndex(2, 0, 3));
    try testing.expectEqual(@as(usize, 3), file.areaIndex(0, 1, 3));
    try testing.expectEqual(@as(usize, 5), file.areaIndex(2, 1, 3));
}

test "area strides keep every pair's data array LBA-aligned" {
    const page_sizes = [_]usize{ 4096, 16384 };
    const lbas = [_]u32{ 512, 1024, 4096, 16384, 1 << 20 };
    const buffer_counts = [_]u32{ 2, 3, 7, 32, 64 };

    for (page_sizes) |page| {
        for (lbas) |lba| {
            const granule = file.areaGranule(lba, page);
            try testing.expectEqual(@max(@as(usize, lba), page), granule);

            for (buffer_counts) |buffers| {
                const stride = file.areaStride(buffers, lba, page);

                // The stride is a granule multiple, so the next pair's data
                // array starts as aligned as this one.
                try testing.expectEqual(@as(usize, 0), stride % granule);

                // Both columnar arrays fit inside the area.
                const headers_end = file.headerOffsetInArea(buffers, lba, buffers);
                try testing.expect(headers_end <= stride);

                for (0..buffers) |idx| {
                    const data_at = file.dataOffsetInArea(lba, idx);
                    try testing.expectEqual(@as(usize, 0), data_at % lba);
                    try testing.expect(data_at + lba <= file.headerOffsetInArea(buffers, lba, 0));

                    const header_at = file.headerOffsetInArea(buffers, lba, idx);
                    try testing.expectEqual(@as(usize, 0), header_at % 16);
                    try testing.expect(header_at + file.HEADER <= stride);
                }
            }
        }
    }
}

test "buffer indexes wrap at the ring depth" {
    try testing.expectEqual(@as(usize, 0), file.bufferIdx(0, 32));
    try testing.expectEqual(@as(usize, 31), file.bufferIdx(31, 32));
    try testing.expectEqual(@as(usize, 0), file.bufferIdx(32, 32));
    try testing.expectEqual(@as(usize, 1), file.bufferIdx(33, 32));
    // 2^64 - 1 is a multiple of 3, and the ring wraps to its first slot.
    try testing.expectEqual(@as(usize, 0), file.bufferIdx(std.math.maxInt(u64), 3));
}

test "dioFits refuses an lba the device cannot take" {
    // No declared constraint: every power of two is fine.
    try testing.expect(file.dioFits(4096, 0, 0));
    // Either field constrains the granule, and the larger one decides.
    try testing.expect(!file.dioFits(1024, 4096, 4096));
    try testing.expect(file.dioFits(8192, 4096, 0));
    try testing.expect(!file.dioFits(8192, 0, 16384));
}

test "the area stride hosts a control line after the header array" {
    const page_sizes = [_]usize{ 4096, 16384 };
    const lbas = [_]u32{ 512, 1024, 4096, 16384, 1 << 20 };
    const buffer_counts = [_]u32{ 4, 7, 32, 64 };
    const pairs: usize = 3;
    const slot_count: usize = 5;

    for (page_sizes) |page| {
        for (lbas) |lba| {
            for (buffer_counts) |buffers| {
                const stride = file.areaStride(buffers, lba, page);
                const control_at = file.controlLineOffsetInArea(buffers, lba);

                // The control line sits right after the header array and fits
                // inside the area, 8-byte aligned like the struct it holds.
                try testing.expectEqual(file.headerOffsetInArea(buffers, lba, buffers), control_at);
                try testing.expectEqual(@as(usize, 0), control_at % 8);
                try testing.expect(control_at + file.HEADER <= stride);

                // The battery is one area per pair plus one per temp ring.
                const last_temp = file.tempAreaIdx(@intCast(slot_count - 1), pairs);
                try testing.expectEqual(pairs + slot_count, last_temp + 1);
                try testing.expectEqual((pairs + slot_count) * stride, file.batterySize(last_temp + 1, stride));
            }
        }
    }
}

test "the mint kills a stale temp ring and publishes the ordinal-0 terminator" {
    const page = std.heap.pageSize();
    const wal_cfg: config.Wal = .{ .shmem = .{ .dir = "wal", .shm = "shm", .buffers = 4, .lba = config.kib(1) } };
    const stride = file.areaStride(4, 1024, page);

    const bytes = try openTestBattery(testing.allocator, wal_cfg.lba(), null, 1, stride, page);
    defer closeTestBattery(testing.allocator, wal_cfg.lba(), null, bytes, page);

    const area = file.Area.init(bytes, 4, 1024);

    // A used ring from a previous procedure: stale lines and a live mark.
    @memset(std.mem.sliceAsBytes(area.headers), 0xFF);
    @memset(area.data, 0x5A);
    file.controlLineOf(bytes, 4, 1024).* = .{
        .data_len = 0,
        .flags = 0,
        .buffer_seq = 9,
        .crc_running = 3,
        .snapshot_in_progress = 1,
        .new_wal_buffer_idx = 2,
        .last_state = 0xDEAD,
        .target_state = 0xBEEF,
        ._pad_tail = @splat(0),
    };

    file.mintArea(bytes, 4, 1024, 0x777, .shmem);

    for (0..4) |ordinal| {
        switch (file.walkVerdict(&area.headers[ordinal], ordinal, 1024)) {
            .terminator => try testing.expectEqual(@as(usize, 0), ordinal),
            .stale => {},
            else => return error.TestUnexpectedResult,
        }
    }
    const header = area.headers[0];
    try testing.expectEqual(@as(u64, 0), header.buffer_seq);
    try testing.expectEqual(@as(u32, 0), header.data_len);
    try testing.expectEqual(@as(u32, 0), header.flags);
    try testing.expectEqual(@as(u32, 0), header.crc_running);
    try testing.expectEqual(@as(u128, 0x777), header.last_state);
    try testing.expectEqual(@as(u128, 0), header.target_state);
    try testing.expectEqual(@as(u8, 0), file.controlLineOf(bytes, 4, 1024).snapshot_in_progress);
    // The data array is not zeroed: stale bytes hide behind stale headers.
    try testing.expectEqual(@as(u8, 0x5A), area.data[0]);

    // A second mint over a ring the writer used re-kills every line it left.
    var writer = file.WalWriteFile.init(.{}, area, wal_cfg, 0, 0, 0x777);
    var data: [3]u8 = .{ 1, 2, 3 };
    try writer.write(0x778, 0x777, &data);
    try testing.expectEqual(@as(u64, 0), area.headers[0].buffer_seq);

    file.mintArea(bytes, 4, 1024, 0x800, .shmem);
    try testing.expectEqual(@as(u128, 0x800), area.headers[0].last_state);
    for (0..4) |ordinal| {
        switch (file.walkVerdict(&area.headers[ordinal], ordinal, 1024)) {
            .terminator => try testing.expectEqual(@as(usize, 0), ordinal),
            .stale => {},
            else => return error.TestUnexpectedResult,
        }
    }
}

test "the walk never reaches the temp section" {
    const page = std.heap.pageSize();
    const wal_cfg: config.Wal = .{ .shmem = .{ .dir = "wal", .shm = "shm", .buffers = 4, .lba = config.kib(1) } };
    const stride = file.areaStride(4, 1024, page);

    // Two areas: a minted pair area, then a temp ring carrying a chain that
    // would look continuable if the walk crossed the area boundary.
    const bytes = try openTestBattery(testing.allocator, wal_cfg.lba(), null, 2, stride, page);
    defer closeTestBattery(testing.allocator, wal_cfg.lba(), null, bytes, page);

    file.mintArea(bytes[0..stride], 4, 1024, 0x10, .shmem);
    const temp = file.Area.init(bytes[stride..][0..stride], 4, 1024);
    for (temp.headers, 0..) |*header, ordinal| {
        header.* = .{
            .data_len = 1024,
            .flags = file.FLAG_FILLED,
            .buffer_seq = ordinal,
            .crc_running = 0,
            .snapshot_in_progress = 0,
            .new_wal_buffer_idx = 0,
            .last_state = 0,
            .target_state = 0,
            ._pad_tail = @splat(0),
        };
    }

    const pair_area = file.Area.init(bytes[0..stride], 4, 1024);
    const reader = file.WalReadFile.init(-1, wal_cfg, pair_area, 0, 0, 0x10);
    // The pair's stream ends at its own terminator; the temp ring behind it is
    // reached only through a writer wired to it or the adoption mark.
    try testing.expectEqual(@as(u64, 0), file.chainLen(&reader, 0));
}

test "a foreign ordinal-0 terminator mints the battery for its tag" {
    const page = std.heap.pageSize();
    const wal_cfg: config.Wal = .{ .shmem = .{ .dir = "wal", .shm = "shm", .buffers = 4, .lba = config.kib(1) } };
    const stride = file.areaStride(4, 1024, page);

    const bytes = try openTestBattery(testing.allocator, wal_cfg.lba(), null, 1, stride, page);
    defer closeTestBattery(testing.allocator, wal_cfg.lba(), null, bytes, page);

    // Another file's terminator: a zero-length, unfilled line at ordinal 0
    // whose state is not this file's tag.
    file.mintArea(bytes, 4, 1024, 0x777, .shmem);
    try testing.expect(file.batteryBaseIsForeign(&file.Area.init(bytes, 4, 1024).headers[0], 0x888));

    file.mintIfForeignBase(bytes, 4, 1024, 0x888, .shmem);

    const header = file.Area.init(bytes, 4, 1024).headers[0];
    try testing.expectEqual(@as(u128, 0x888), header.last_state);
    try testing.expectEqual(@as(u32, 0), header.data_len);
    try testing.expectEqual(@as(u32, 0), header.flags);
    try testing.expectEqual(@as(u64, 0), header.buffer_seq);
}

test "a recoverable ordinal-0 tail is not minted" {
    const page = std.heap.pageSize();
    const wal_cfg: config.Wal = .{ .shmem = .{ .dir = "wal", .shm = "shm", .buffers = 4, .lba = config.kib(1) } };
    const stride = file.areaStride(4, 1024, page);

    const bytes = try openTestBattery(testing.allocator, wal_cfg.lba(), null, 1, stride, page);
    defer closeTestBattery(testing.allocator, wal_cfg.lba(), null, bytes, page);

    // The crash the battery exists to survive: a live tail at ordinal 0. Its
    // state says nothing about the file's tag, so it must be taken as this
    // file's and left alone.
    const area = file.Area.init(bytes, 4, 1024);
    area.headers[0] = .{
        .data_len = 128,
        .flags = 0,
        .buffer_seq = 0,
        .crc_running = 7,
        .snapshot_in_progress = 0,
        .new_wal_buffer_idx = 0,
        .last_state = 0x777,
        .target_state = 0,
        ._pad_tail = @splat(0),
    };
    @memset(area.data[0..128], 0x5a);

    try testing.expect(!file.batteryBaseIsForeign(&area.headers[0], 0x888));
    file.mintIfForeignBase(bytes, 4, 1024, 0x888, .shmem);

    const header = file.Area.init(bytes, 4, 1024).headers[0];
    try testing.expectEqual(@as(u128, 0x777), header.last_state);
    try testing.expectEqual(@as(u32, 128), header.data_len);
    try testing.expectEqual(@as(u32, 7), header.crc_running);
    var expected: [128]u8 = undefined;
    @memset(&expected, 0x5a);
    try testing.expectEqualSlices(u8, &expected, area.data[0..128]);
}

test "the fixture's battery is allocated zeroed and carved by stride" {
    const page = std.heap.pageSize();
    const wal_cfg: config.Wal = .{ .shmem = .{ .dir = "wal", .shm = "shm", .buffers = 4, .lba = config.kib(4) } };
    const pairs: usize = 3;
    const stride = file.areaStride(4, 4096, page);

    const bytes = try openTestBattery(testing.allocator, wal_cfg.lba(), null, pairs, stride, page);
    defer closeTestBattery(testing.allocator, wal_cfg.lba(), null, bytes, page);

    try testing.expectEqual(file.batterySize(pairs, stride), bytes.len);
    try testing.expectEqual(@as(usize, 0), @intFromPtr(bytes.ptr) % file.areaGranule(4096, page));
    for (bytes) |byte| try testing.expectEqual(@as(u8, 0), byte);

    // Every pair's area yields the two columnar arrays, headers empty.
    for (0..pairs) |pair| {
        const area = file.Area.init(bytes[pair * stride ..][0..stride], 4, 4096);
        try testing.expectEqual(@as(usize, 4 * 4096), area.data.len);
        try testing.expectEqual(@as(usize, 4), area.headers.len);
        try testing.expectEqual(@as(usize, 0), @intFromPtr(area.data.ptr) % 4096);
        for (area.headers) |header| {
            try testing.expectEqual(@as(u32, 0), header.data_len);
            try testing.expectEqual(@as(u64, 0), header.buffer_seq);
        }
    }
}

test "a header publish overwrites the whole control line" {
    const page = std.heap.pageSize();
    const wal_cfg: config.Wal = .{ .shmem = .{ .dir = "wal", .shm = "shm", .buffers = 4, .lba = config.kib(4) } };
    const stride = file.areaStride(4, 4096, page);

    const bytes = try openTestBattery(testing.allocator, wal_cfg.lba(), null, 1, stride, page);
    defer closeTestBattery(testing.allocator, wal_cfg.lba(), null, bytes, page);

    var writer = file.WalWriteFile.init(.{}, file.Area.init(bytes, 4, 4096), wal_cfg, 0, 0, 0x1234);

    // A line that still carries a previous procedure's mark: the publish
    // rewrites it whole, so no ring line can ever expose migration state.
    writer.headers[file.bufferIdx(3, 4)] = .{
        .data_len = 17,
        .flags = 0,
        .buffer_seq = 3,
        .crc_running = 9,
        .snapshot_in_progress = 1,
        .new_wal_buffer_idx = 5,
        .last_state = 0xDEAD,
        .target_state = 0xBEEF,
        ._pad_tail = @splat(0xFF),
    };

    // Ordinal 3 sits inside block 0, so the resume pair carries a running
    // value, not the register seed.
    writer.publishTerminator(3, 0x5678, 0x1234_5678);
    const header = writer.headers[file.bufferIdx(3, 4)];
    try testing.expectEqual(@as(u32, 0), header.data_len);
    try testing.expectEqual(@as(u32, 0), header.flags);
    try testing.expectEqual(@as(u64, 3), header.buffer_seq);
    try testing.expectEqual(@as(u32, 0x1234_5678), header.crc_running);
    try testing.expectEqual(@as(u128, 0x5678), header.last_state);
    // Adoption state is zero forever on a ring line.
    try testing.expectEqual(@as(u8, 0), header.snapshot_in_progress);
    try testing.expectEqual(@as(u16, 0), header.new_wal_buffer_idx);
    try testing.expectEqual(@as(u128, 0), header.target_state);

    // The buffer's data lives at the offset its ordinal prescribes.
    try testing.expectEqual(@as(usize, 3 * 4096), @intFromPtr(writer.bufferData(3).ptr) - @intFromPtr(writer.data.ptr));
    try testing.expectEqual(@as(usize, 0), @intFromPtr(writer.bufferData(4).ptr) - @intFromPtr(writer.data.ptr));
}

test "the control line keeps its pinned layout with the adoption fields" {
    try testing.expectEqual(@as(usize, file.HEADER), @sizeOf(file.BufferHeader));
    try testing.expectEqual(@as(usize, 0), @offsetOf(file.BufferHeader, "data_len"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(file.BufferHeader, "buffer_seq"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(file.BufferHeader, "crc_running"));
    try testing.expectEqual(@as(usize, 20), @offsetOf(file.BufferHeader, "snapshot_in_progress"));
    try testing.expectEqual(@as(usize, 22), @offsetOf(file.BufferHeader, "new_wal_buffer_idx"));
    try testing.expectEqual(@as(usize, 24), @offsetOf(file.BufferHeader, "last_state"));
    try testing.expectEqual(@as(usize, 40), @offsetOf(file.BufferHeader, "target_state"));
    try testing.expectEqual(@as(usize, 8), @sizeOf(@FieldType(file.BufferHeader, "_pad_tail")));
}

test "a fresh writer chains from its tag" {
    const page = std.heap.pageSize();
    const shmem_cfg: config.Wal = .{ .shmem = .{ .dir = "wal", .shm = "shm", .buffers = 4, .lba = config.kib(1) } };
    const pmem: config.Wal = .{ .pmem = .{ .dir = "wal", .device = "/dev/dax0.0", .buffers = 4, .lba = config.kib(1) } };
    const stride = file.areaStride(4, 1024, page);

    // The area's shape does not depend on the mode, so one plain allocation
    // serves the field wiring of both.
    const bytes = try openTestBattery(testing.allocator, shmem_cfg.lba(), null, 1, stride, page);
    defer closeTestBattery(testing.allocator, shmem_cfg.lba(), null, bytes, page);

    const area = file.Area.init(bytes, 4, 1024);
    const writer = file.WalWriteFile.init(.{}, area, shmem_cfg, 1, 2, 0xAA);
    try testing.expectEqual(@as(u128, 0xAA), writer.tag);
    try testing.expectEqual(@as(u128, 0xAA), writer.head);
    try testing.expectEqual(@as(u64, 0), writer.flushed_upto);
    try testing.expect(!writer.flush_in_flight);
    try testing.expect(!writer.flush_pending);
    try testing.expect(!writer.faulted);
    try testing.expect(writer.mode == .shmem);
    try testing.expect(file.WalWriteFile.init(.{}, area, pmem, 1, 2, 0xAA).mode == .pmem);
}

test "the admission guards refuse without moving anything" {
    const page = std.heap.pageSize();
    const wal_cfg: config.Wal = .{ .shmem = .{ .dir = "wal", .shm = "shm", .buffers = 4, .lba = config.kib(1) } };
    const stride = file.areaStride(4, 1024, page);

    const bytes = try openTestBattery(testing.allocator, wal_cfg.lba(), null, 1, stride, page);
    defer closeTestBattery(testing.allocator, wal_cfg.lba(), null, bytes, page);

    var writer = file.WalWriteFile.init(.{}, file.Area.init(bytes, 4, 1024), wal_cfg, 0, 0, 0x10);
    writer.publishTerminator(0, 0x10, 0);
    const before = writer.headers[0];

    var op = [_]u8{ 1, 2, 3 };
    try testing.expectError(error.WalGap, writer.write(0x12, 0x11, &op));
    try testing.expectError(error.InvalidStateIdx, writer.write(0, 0x10, &op));
    try testing.expectEqual(@as(u128, 0x10), writer.head);
    try testing.expectEqualSlices(
        u8,
        std.mem.asBytes(&before),
        std.mem.asBytes(&writer.headers[0]),
    );

    writer.faulted = true;
    try testing.expectError(error.WalFaulted, writer.write(0x12, 0x10, &op));
    try testing.expectEqual(@as(u128, 0x10), writer.head);
}

test "a record lands in the current buffer and commits last" {
    var pair = try Pair.acquire(4, 512, 0x100);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);
    var log = file.PublishLog{};
    pair.writer.publish_log = &log;

    const data = try file.payload(testing.allocator, 5, 1);
    defer testing.allocator.free(data);
    const framed = try file.encodeRecord(testing.allocator, 0x101, data);
    defer testing.allocator.free(framed);

    try harness.write(0x101, 0x100, data);
    try testing.expectEqual(@as(u128, 0x101), pair.writer.head);

    // The op-start buffer's control line is the commit: the record's length,
    // its fold and its state.
    const header = pair.writer.headers[0];
    try testing.expectEqual(@as(u64, 0), header.buffer_seq);
    try testing.expectEqual(@as(u32, @intCast(framed.len)), header.data_len);
    try testing.expectEqual(@as(u32, 0), header.flags);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(framed), header.crc_running);
    try testing.expectEqual(@as(u128, 0x101), header.last_state);
    try testing.expectEqual(@as(u32, @intCast(framed.len)), pair.writer.cursor);
    try testing.expectEqualSlices(u8, framed, pair.writer.bufferData(0)[0..framed.len]);

    // Nothing else was published, and that publish was the last one.
    try testing.expectEqual(@as(usize, 1), log.len);
    try testing.expectEqual(@as(u64, 0), log.entries[0].seq);
    try testing.expectEqual(@as(u32, @intCast(framed.len)), log.entries[0].data_len);
}

test "trackedExtent counts the buffered tail" {
    var pair = try Pair.acquire(8, 512, 0x100);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, false);

    try testing.expectEqual(@as(u64, 0), pair.writer.trackedExtent());

    const small = try file.payload(testing.allocator, 5, 1);
    defer testing.allocator.free(small);
    try harness.write(0x101, 0x100, small);
    try testing.expectEqual(
        @as(u64, @intCast(file.framedLen(small.len))),
        pair.writer.trackedExtent(),
    );

    // A record spanning into the next buffer moves the extent with it.
    const big = try file.payload(testing.allocator, 700, 2);
    defer testing.allocator.free(big);
    try harness.write(0x102, 0x101, big);
    try testing.expectEqual(
        pair.writer.current * pair.writer.lba + pair.writer.cursor,
        pair.writer.trackedExtent(),
    );
    try testing.expectEqual(
        @as(u64, @intCast(file.framedLen(small.len) + file.framedLen(big.len))),
        pair.writer.trackedExtent(),
    );
}

test "a record spanning buffers publishes the successors first" {
    var pair = try Pair.acquire(4, 512, 0x10);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);
    var log = file.PublishLog{};
    pair.writer.publish_log = &log;

    const data = try file.payload(testing.allocator, 700, 3);
    defer testing.allocator.free(data);
    const framed = try file.encodeRecord(testing.allocator, 0x11, data);
    defer testing.allocator.free(framed);
    // 16 bytes of state, a two-byte length and 700 bytes: 718, so the record
    // fills the first buffer and leaves 206 bytes in the second.
    try testing.expectEqual(@as(usize, 718), framed.len);

    try harness.write(0x11, 0x10, data);

    // The predecessor is a whole buffer holding no record end, so it carries
    // the state the write started from.
    const first = pair.writer.headers[0];
    try testing.expectEqual(@as(u32, 512), first.data_len);
    try testing.expectEqual(file.FLAG_FILLED, first.flags);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(framed[0..512]), first.crc_running);
    try testing.expectEqual(@as(u128, 0x10), first.last_state);

    // The successor holds the record's end: a live tail with its fold and its
    // state.
    const second = pair.writer.headers[1];
    try testing.expectEqual(@as(u32, 206), second.data_len);
    try testing.expectEqual(@as(u32, 0), second.flags);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(framed), second.crc_running);
    try testing.expectEqual(@as(u128, 0x11), second.last_state);
    try testing.expectEqualSlices(u8, framed, pair.writer.data[0 .. 512 + 206]);

    // The successor's terminator was persisted before its own bytes were
    // committed, and the op-start buffer's commit came last.
    try testing.expectEqual(@as(usize, 3), log.len);
    try testing.expectEqual(@as(u64, 1), log.entries[0].seq);
    try testing.expectEqual(@as(u32, 0), log.entries[0].data_len);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(framed[0..512]), log.entries[0].crc);
    try testing.expectEqual(@as(u64, 1), log.entries[1].seq);
    try testing.expectEqual(@as(u32, 206), log.entries[1].data_len);
    try testing.expectEqual(@as(u64, 0), log.entries[2].seq);
    try testing.expectEqual(@as(u32, 512), log.entries[2].data_len);
    try testing.expect(log.entries[2].filled);
}

test "the headers carry the head a recovery resumes from" {
    var pair = try Pair.acquire(16, 512, 0x50);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    const data = try file.payload(testing.allocator, 1800, 5);
    defer testing.allocator.free(data);

    var state: u128 = 0x50;
    for (0..3) |_| {
        try harness.write(state + 1, state, data);
        state += 1;
    }
    try testing.expectEqual(state, pair.writer.head);

    // The newest control line holds the last committed record's state, so a
    // walk that trusts the chain recovers the writer's head from it.
    var newest: file.BufferHeader = pair.writer.headers[0];
    for (pair.writer.headers) |header| {
        if (header.data_len == 0 and header.flags & file.FLAG_FILLED == 0) continue;
        if (header.buffer_seq > newest.buffer_seq or newest.data_len == 0) newest = header;
    }
    try testing.expectEqual(pair.writer.current, newest.buffer_seq);
    try testing.expectEqual(pair.writer.cursor, newest.data_len);
    try testing.expectEqual(pair.writer.head, newest.last_state);
}

test "a block's tail is padded and closed with its CRC" {
    // A block holds sixteen buffers of this geometry, so the whole block stays
    // in the battery for the CRC check.
    var pair = try Pair.acquire(32, 65536, 0x200);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    const data = try file.payload(testing.allocator, 60000, 9);
    defer testing.allocator.free(data);
    const framed_len = file.framedLen(data.len);
    try testing.expectEqual(@as(usize, 60019), framed_len);

    var state: u128 = 0x200;
    // Records while they still fit the open block's content remainder.
    while (file.blockRemain(pair.writer.current * 65536 + pair.writer.cursor) >= framed_len) {
        try harness.write(state + 1, state, data);
        state += 1;
    }
    try testing.expectEqual(@as(u128, 0x200 + 17), pair.writer.head);
    const last_ordinal = pair.writer.current;
    try testing.expectEqual(@as(u64, 15), last_ordinal);
    const pad_start = last_ordinal * 65536 + pair.writer.cursor;
    try testing.expectEqual(
        @as(usize, @intCast(file.BLOCK - file.CRC_LEN - pad_start)),
        file.blockRemain(pad_start),
    );

    // The record that does not fit pads the block's tail and starts the next
    // block's first buffer.
    const before_pad = try testing.allocator.dupe(u8, pair.writer.data[pad_start..][0 .. file.BLOCK - file.CRC_LEN - pad_start]);
    defer testing.allocator.free(before_pad);
    try harness.write(state + 1, state, data);
    state += 1;

    try testing.expectEqual(@as(u64, 16), pair.writer.current);
    try testing.expectEqual(@as(u32, @intCast(framed_len)), pair.writer.cursor);

    // The padding is zeros and the block's last four bytes are its CRC.
    for (before_pad) |byte| try testing.expectEqual(@as(u8, 0), byte);
    const stored = std.mem.readInt(u32, pair.writer.data[file.BLOCK - file.CRC_LEN ..][0..file.CRC_LEN], .little);
    const content = pair.writer.data[0 .. file.BLOCK - file.CRC_LEN];
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(content), stored);

    // The block's last buffer commits the whole CRC; the next block's first
    // buffer starts its fold from zero.
    const closing = pair.writer.headers[file.bufferIdx(last_ordinal, 32)];
    try testing.expectEqual(@as(u64, last_ordinal), closing.buffer_seq);
    try testing.expectEqual(@as(u32, 65536), closing.data_len);
    try testing.expectEqual(stored, closing.crc_running);
    try testing.expectEqual(@as(u128, 0x200 + 17), closing.last_state);

    const opening = pair.writer.headers[file.bufferIdx(16, 32)];
    try testing.expectEqual(@as(u64, 16), opening.buffer_seq);
    try testing.expectEqual(@as(u32, @intCast(framed_len)), opening.data_len);
    try testing.expectEqual(@as(u32, 0), opening.flags);
    try testing.expectEqual(@as(u128, 0x200 + 18), opening.last_state);
    // The record's frame is the new block's first bytes.
    const frame = try file.encodeRecord(testing.allocator, state, data);
    defer testing.allocator.free(frame);
    try testing.expectEqualSlices(u8, frame, pair.writer.bufferData(16)[0..frame.len]);
}

test "a completed flush publishes the reclaiming terminator" {
    var pair = try Pair.acquire(4, 512, 0x20);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, false);
    var log = file.PublishLog{};
    pair.writer.publish_log = &log;

    // 494 op bytes frame to exactly one buffer.
    const data = try file.payload(testing.allocator, 494, 7);
    defer testing.allocator.free(data);
    try testing.expectEqual(@as(usize, 512), file.framedLen(data.len));

    try harness.write(0x21, 0x20, data);
    try testing.expectEqual(@as(usize, 1), harness.submits);
    try testing.expectEqual(@as(u64, 0), harness.last_ordinal);
    try testing.expectEqual(@as(u64, 1), pair.writer.flushed_upto);
    try testing.expect(!pair.writer.flush_in_flight);
    try testing.expect(!pair.writer.flush_pending);

    // The flushed slot is a zero-terminator for its own ordinal again, carrying
    // the pair a resume from it continues from: the tag and the CRC of nothing.
    const header = pair.writer.headers[0];
    try testing.expectEqual(@as(u64, 0), header.buffer_seq);
    try testing.expectEqual(@as(u32, 0), header.data_len);
    try testing.expectEqual(@as(u32, 0), header.flags);
    try testing.expectEqual(@as(u32, 0), header.crc_running);
    try testing.expectEqual(@as(u128, 0x20), header.last_state);

    // Fill the ring until the writer laps back onto the reclaimed slot.
    var state: u128 = 0x21;
    while (pair.writer.current < 4) : (state += 1) {
        try harness.write(state + 1, state, data);
    }
    // The next write lands on the ring's first slot again, at ordinal 4.
    try harness.write(state + 1, state, data);
    const frame = try file.encodeRecord(testing.allocator, state + 1, data);
    defer testing.allocator.free(frame);
    try testing.expectEqual(@as(u64, 5), pair.writer.current);
    try testing.expectEqual(@as(u64, 4), pair.writer.headers[0].buffer_seq);
    try testing.expectEqualSlices(u8, frame, pair.writer.bufferData(4)[0..frame.len]);
}

test "a parked flush is retried by the next pump" {
    var pair = try Pair.acquire(4, 512, 0x60);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    const data = try file.payload(testing.allocator, 494, 6);
    defer testing.allocator.free(data);
    const tail = try file.payload(testing.allocator, 494, 7);
    defer testing.allocator.free(tail);

    // Two records fill two buffers; the first flush stays in flight.
    try harness.write(0x61, 0x60, data);
    try harness.write(0x62, 0x61, tail);
    try testing.expectEqual(@as(usize, 1), harness.submits);
    try testing.expect(pair.writer.flush_in_flight);
    try testing.expect(!pair.writer.flush_pending);

    // Its completion leaves the second run ready, and a full window refuses
    // the next submission: backpressure parks it instead of losing it.
    harness.complete();
    try testing.expectEqual(@as(u64, 1), pair.writer.flushed_upto);
    try testing.expect(!pair.writer.flush_in_flight);
    const op = pair.writer.nextFlush().?;
    try testing.expectEqual(@as(u64, 1), op.ordinal);
    pair.writer.parkFlush();
    try testing.expect(pair.writer.flush_pending);
    try testing.expect(!pair.writer.flush_in_flight);
    try testing.expect(!pair.writer.isQuiet());

    // Room again: the next pump retries the parked submission.
    harness.pump();
    try testing.expectEqual(@as(usize, 2), harness.submits);
    try testing.expectEqual(@as(u64, 1), harness.last_ordinal);
    try testing.expect(!pair.writer.flush_pending);
    try testing.expect(pair.writer.flush_in_flight);
}

test "wouldFlush is a pure guarded predicate" {
    var pair = try Pair.acquire(4, 512, 0x30);
    defer pair.release();

    // 494 op bytes frame to exactly one buffer, so this write fills buffer 0.
    const big = try file.payload(testing.allocator, 494, 1);
    defer testing.allocator.free(big);
    const small = try file.payload(testing.allocator, 10, 2);
    defer testing.allocator.free(small);

    var snapshot = try file.Snapshot.take(&pair.writer);
    defer snapshot.deinit();

    try testing.expect(pair.writer.wouldFlush(big.len));
    try testing.expect(!pair.writer.wouldFlush(small.len));
    try snapshot.expectUnchanged(&pair.writer);

    pair.writer.faulted = true;
    try testing.expect(!pair.writer.wouldFlush(big.len));
    pair.writer.faulted = false;

    pair.writer.closed = true;
    try testing.expect(!pair.writer.wouldFlush(big.len));
    pair.writer.closed = false;

    pair.writer.flush_in_flight = true;
    try testing.expect(!pair.writer.wouldFlush(big.len));
    pair.writer.flush_in_flight = false;

    pair.writer.flush_pending = true;
    try testing.expect(!pair.writer.wouldFlush(big.len));
    pair.writer.flush_pending = false;

    try snapshot.expectUnchanged(&pair.writer);
}

test "the cost and capacity refusals change nothing" {
    // Two buffers: the fundamental rule bites on the second write.
    var pair = try Pair.acquire(2, 512, 0x40);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    const filler = try file.payload(testing.allocator, 494, 2);
    defer testing.allocator.free(filler);
    try harness.write(0x41, 0x40, filler);

    var snapshot = try file.Snapshot.take(&pair.writer);
    defer snapshot.deinit();

    // The next record would take the last free buffer.
    const more = try file.payload(testing.allocator, 100, 3);
    defer testing.allocator.free(more);
    try testing.expectError(error.WalFull, harness.write(0x42, 0x41, more));
    try snapshot.expectUnchanged(&pair.writer);

    // A record that cannot fill a fresh block.
    const huge = try file.payload(testing.allocator, file.BLOCK_CONTENT, 4);
    defer testing.allocator.free(huge);
    try testing.expectError(error.RecordTooLarge, harness.write(0x42, 0x41, huge));
    try snapshot.expectUnchanged(&pair.writer);

    // The chain guards.
    try testing.expectError(error.WalGap, harness.write(0x42, 0x40, more));
    try snapshot.expectUnchanged(&pair.writer);
    try testing.expectError(error.InvalidStateIdx, harness.write(0, 0x41, more));
    try snapshot.expectUnchanged(&pair.writer);
    try testing.expectEqual(@as(u64, 0), pair.writer.flushed_upto);
}

test "writes keep the chain and the terminator invariant" {
    var pair = try Pair.acquire(8, 512, 0x1000);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, false);
    var log = file.PublishLog{};
    pair.writer.publish_log = &log;

    var prng = std.Random.DefaultPrng.init(0x5EED_1234);
    const random = prng.random();
    const data = try testing.allocator.alloc(u8, 1500);
    defer testing.allocator.free(data);

    var state: u128 = 0x1000;
    for (0..200) |_| {
        const len = random.intRangeAtMost(usize, 0, data.len);
        for (data[0..len], 0..) |*byte, i| byte.* = @truncate(i *% 13 +% @as(usize, @intCast(state & 0xff)));

        const start_ordinal = pair.writer.current;
        const published = log.len;
        const retired = harness.retired;

        try harness.write(state + 1, state, data[0..len]);
        state += 1;

        // The record was accepted and its chain closed.
        try testing.expectEqual(state, pair.writer.head);
        try testing.expect(pair.writer.freeBuffers() >= 1);

        // The current buffer's line agrees with the writer's own cursor, and a
        // full line is always a whole buffer.
        const header = pair.writer.headers[file.bufferIdx(pair.writer.current, 8)];
        try testing.expectEqual(pair.writer.current, header.buffer_seq);
        try testing.expectEqual(pair.writer.cursor, header.data_len);
        try testing.expect(header.flags & file.FLAG_FILLED == 0);
        try testing.expectEqual(state, header.last_state);
        for (pair.writer.headers) |line| {
            if (line.flags & file.FLAG_FILLED != 0) try testing.expectEqual(@as(u32, 512), line.data_len);
        }

        // Commit-last: the write's own publishes end with the commit of the
        // buffer that was current at its start — the reclamation publishes that
        // follow every completed flush excluded, one per retired buffer.
        const reclaimed = harness.retired - retired;
        try testing.expect(log.len - reclaimed > published);
        try testing.expectEqual(start_ordinal, log.entries[log.len - 1 - reclaimed].seq);
    }

    // The first publish of an ordinal is its zero-terminator: a data area only
    // receives bytes after its control line says so (§2's uniform publish
    // rule). Ordinal 0's terminator was published by the fixture, before this
    // log began.
    var checked: usize = 0;
    for (log.entries[0..log.len], 0..) |entry, i| {
        var j = i;
        var seen = false;
        while (j > 0) {
            j -= 1;
            if (log.entries[j].seq == entry.seq) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        try testing.expect(entry.data_len == 0 or entry.seq == 0);
        checked += 1;
    }
    try testing.expect(checked > 0);
}

test "a record ending at a block's content end closes it next" {
    var pair = try Pair.acquire(32, 65536, 0x300);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    // The largest record a block holds frames to exactly `1 MiB - 4`, leaving
    // the block's last four bytes for its CRC.
    const data = try file.payload(testing.allocator, file.BLOCK_CONTENT - 16 - 3, 11);
    defer testing.allocator.free(data);
    try testing.expectEqual(file.BLOCK_CONTENT, file.framedLen(data.len));
    try harness.write(0x301, 0x300, data);

    try testing.expectEqual(@as(u64, 15), pair.writer.current);
    try testing.expectEqual(@as(u32, 65532), pair.writer.cursor);
    try testing.expectEqual(@as(usize, 0), file.blockRemain(15 * 65536 + pair.writer.cursor));

    // The next write pads nothing: the block's content is full, so only its CRC
    // is left to write, in the block's last buffer.
    const small = try file.payload(testing.allocator, 8, 12);
    defer testing.allocator.free(small);
    try harness.write(0x302, 0x301, small);

    const stored = std.mem.readInt(u32, pair.writer.data[file.BLOCK - file.CRC_LEN ..][0..file.CRC_LEN], .little);
    const content = pair.writer.data[0 .. file.BLOCK - file.CRC_LEN];
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(content), stored);

    const closing = pair.writer.headers[file.bufferIdx(15, 32)];
    try testing.expectEqual(@as(u64, 15), closing.buffer_seq);
    try testing.expectEqual(@as(u32, 65536), closing.data_len);
    try testing.expectEqual(stored, closing.crc_running);
    try testing.expectEqual(@as(u128, 0x301), closing.last_state);

    // The record after it starts the next block's first buffer.
    try testing.expectEqual(@as(u64, 16), pair.writer.current);
    try testing.expectEqual(@as(u32, @intCast(file.framedLen(small.len))), pair.writer.cursor);
}

test "never two flushes in flight" {
    var pair = try Pair.acquire(4, 512, 0x70);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    // 494 op bytes frame to exactly one buffer, so every write fills one.
    const data = try file.payload(testing.allocator, 494, 3);
    defer testing.allocator.free(data);

    var state: u128 = 0x70;
    for (0..3) |_| {
        try harness.write(state + 1, state, data);
        state += 1;
        // The completion is held, so the first flush stays the only one
        // submitted: the queue waits for it instead of overtaking it.
        try testing.expect(pair.writer.flush_in_flight);
        try testing.expect(!pair.writer.flush_pending);
    }
    try testing.expectEqual(@as(usize, 1), harness.submits);
    try testing.expectEqual(@as(u64, 0), pair.writer.flushed_upto);

    // Every completion submits exactly the next run, and the queue ends empty
    // rather than submitting buffers that hold no flush.
    harness.complete();
    try testing.expect(!pair.writer.flush_in_flight);
    harness.pump();
    try testing.expectEqual(@as(usize, 2), harness.submits);
    try testing.expectEqual(@as(u64, 1), harness.last_ordinal);
    try testing.expectEqual(@as(u32, 2), harness.last_count);
    try testing.expect(pair.writer.flush_in_flight);

    // The two pending buffers went out as one run, so one completion retires
    // both of them.
    harness.complete();
    harness.pump();
    try testing.expectEqual(@as(usize, 2), harness.submits);
    try testing.expect(!pair.writer.flush_in_flight);
    try testing.expectEqual(@as(u64, 3), pair.writer.flushed_upto);
}

test "a flush coalesces the consecutive filled buffers of one lap" {
    var pair = try Pair.acquire(4, 512, 0xA0);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    // A record framing to exactly two buffers fills both in one call, so the
    // writer yields one flush run of two instead of two flushes.
    const data = try file.payload(testing.allocator, 2 * 512 - 18, 5);
    defer testing.allocator.free(data);
    try harness.write(0xA1, 0xA0, data);

    try testing.expectEqual(@as(u64, 2), pair.writer.current);
    try testing.expectEqual(@as(usize, 1), harness.submits);
    try testing.expectEqual(@as(u64, 0), harness.last_ordinal);
    try testing.expectEqual(@as(u32, 2), harness.last_count);
}

test "a coalesced completion publishes one terminator per buffer, in order" {
    var pair = try Pair.acquire(4, 512, 0xA8);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);
    var log = file.PublishLog{};
    pair.writer.publish_log = &log;

    const data = try file.payload(testing.allocator, 2 * 512 - 18, 9);
    defer testing.allocator.free(data);
    try harness.write(0xA9, 0xA8, data);
    try testing.expectEqual(@as(u32, 2), harness.last_count);

    const before = log.len;
    harness.complete();

    // One completion retires the whole run: each buffer's line became its own
    // zero-terminator, and the frontier moved by the run's length. The pairs
    // went out in ascending ordinal, so a crash between two of them never
    // leaves a hole.
    for (0..2) |ordinal| {
        const entry = log.entries[before + ordinal];
        try testing.expectEqual(@as(u64, ordinal), entry.seq);
        try testing.expectEqual(@as(u32, 0), entry.data_len);
        try testing.expect(!entry.filled);
    }
    try testing.expectEqual(before + 2, log.len);
    try testing.expectEqual(@as(u64, 2), pair.writer.flushed_upto);
    try testing.expectEqual(@as(u128, 0xA9), pair.writer.flushed_state);
}

test "a run never crosses the ring's wrap" {
    var pair = try Pair.acquire(4, 512, 0xB8);
    defer pair.release();

    // Two records that fill exactly one buffer each, flushed at once: the
    // frontier reaches ordinal 2.
    var harness = FlushHarness.init(&pair.writer, false);

    const data = try file.payload(testing.allocator, 494, 4);
    defer testing.allocator.free(data);

    var state: u128 = 0xB8;
    for (0..2) |_| {
        try harness.write(state + 1, state, data);
        state += 1;
    }
    try testing.expectEqual(@as(u64, 2), pair.writer.flushed_upto);

    // Held from here: buffer 2 fills and submits, then buffers 3 and 0 fill
    // while that flush is in flight — ordinal 4 wraps into the first slot.
    harness.hold = true;
    for (0..3) |_| {
        try harness.write(state + 1, state, data);
        state += 1;
    }
    try testing.expectEqual(@as(u64, 5), pair.writer.current);
    try testing.expectEqual(@as(u64, 2), harness.last_ordinal);
    try testing.expectEqual(@as(u32, 1), harness.last_count);

    // Its completion leaves the next run ready; a full window parks it, and
    // the retry takes only the one that fits the ring's tail.
    harness.complete();
    try testing.expectEqual(@as(u64, 3), pair.writer.flushed_upto);
    const op = pair.writer.nextFlush().?;
    try testing.expectEqual(@as(u64, 3), op.ordinal);
    try testing.expectEqual(@as(usize, 512), op.data.len);
    pair.writer.parkFlush();
    try testing.expect(pair.writer.flush_pending);

    harness.pump();
    try testing.expectEqual(@as(u64, 3), harness.last_ordinal);
    try testing.expectEqual(@as(u32, 1), harness.last_count);
    try testing.expect(!pair.writer.flush_pending);

    // Retired, the buffer across the wrap is its own run: a new SQE.
    harness.complete();
    harness.pump();
    try testing.expectEqual(@as(u64, 4), harness.last_ordinal);
    try testing.expectEqual(@as(u32, 1), harness.last_count);
}

test "the floor chains from the tag base and from the empty state" {
    const data = try file.payload(testing.allocator, 8, 5);
    defer testing.allocator.free(data);

    // A rotated file: its base is the tag, so its first record chains from the
    // tag and from nothing else.
    var rotated = try Pair.acquire(4, 512, 0x80);
    defer rotated.release();
    var rotated_harness = FlushHarness.init(&rotated.writer, false);

    try testing.expectError(error.WalGap, rotated_harness.write(0x81, 0, data));
    try rotated_harness.write(0x81, 0x80, data);
    try testing.expectEqual(@as(u128, 0x81), rotated.writer.head);
    try testing.expectError(error.WalGap, rotated_harness.write(0x82, 0x80, data));

    // A brand-new data set: the tag is the empty state, so the first record
    // ever chains from 0 and only from 0.
    var fresh = try Pair.acquire(4, 512, 0);
    defer fresh.release();
    var fresh_harness = FlushHarness.init(&fresh.writer, false);

    try testing.expectError(error.WalGap, fresh_harness.write(0x11, 0x10, data));
    try fresh_harness.write(0x11, 0, data);
    try testing.expectEqual(@as(u128, 0x11), fresh.writer.head);
    try testing.expectError(error.WalGap, fresh_harness.write(0x12, 0, data));
}

test "nextFlush hands out one run and onFlushDone retires it" {
    var pair = try Pair.acquire(4, 512, 0xC0);
    defer pair.release();

    var log = file.PublishLog{};
    pair.writer.publish_log = &log;

    const data = try file.payload(testing.allocator, 494, 5);
    defer testing.allocator.free(data);
    try pair.writer.write(0xC1, 0xC0, data);

    // The write itself never starts a flush.
    try testing.expect(pair.writer.isQuiet());
    try testing.expect(!pair.writer.flush_in_flight);

    const op = pair.writer.nextFlush().?;
    try testing.expectEqual(@as(u64, 0), op.ordinal);
    try testing.expectEqual(@as(u64, 0), op.offset);
    try testing.expectEqual(@as(usize, 512), op.data.len);
    try testing.expectEqualSlices(u8, pair.writer.bufferData(0), op.data);
    try testing.expect(pair.writer.flush_in_flight);
    try testing.expectEqual(@as(u32, 1), pair.writer.inflight_count);
    try testing.expect(!pair.writer.isQuiet());
    try testing.expect(pair.writer.nextFlush() == null);

    const before = log.len;
    pair.writer.onFlushDone(.{ .ok = 512 });
    try testing.expect(!pair.writer.flush_in_flight);
    try testing.expectEqual(@as(u32, 0), pair.writer.inflight_count);
    try testing.expect(pair.writer.isQuiet());
    try testing.expectEqual(@as(u64, 1), pair.writer.flushed_upto);

    // The retired buffer's slot is its zero-terminator again.
    const header = pair.writer.headers[0];
    try testing.expectEqual(@as(u64, 0), header.buffer_seq);
    try testing.expectEqual(@as(u32, 0), header.data_len);
    try testing.expectEqual(@as(u32, 0), header.flags);
    try testing.expectEqual(before + 1, log.len);
    try testing.expectEqual(@as(u64, 0), log.entries[before].seq);
    try testing.expectEqual(@as(u32, 0), log.entries[before].data_len);
}

test "onFlushDone faults a short write without retiring" {
    var pair = try Pair.acquire(4, 512, 0xD0);
    defer pair.release();

    const data = try file.payload(testing.allocator, 2 * 512 - 18, 6);
    defer testing.allocator.free(data);
    try pair.writer.write(0xD1, 0xD0, data);

    const op = pair.writer.nextFlush().?;
    try testing.expectEqual(@as(u64, 0), op.ordinal);
    try testing.expectEqual(@as(usize, 1024), op.data.len);
    try testing.expectEqual(@as(u32, 2), pair.writer.inflight_count);

    pair.writer.onFlushDone(.{ .ok = 1023 });
    try testing.expect(pair.writer.faulted);
    try testing.expect(!pair.writer.flush_in_flight);
    try testing.expectEqual(@as(u32, 0), pair.writer.inflight_count);
    try testing.expectEqual(@as(u64, 0), pair.writer.flushed_upto);
    try testing.expectEqual(@as(u32, 512), pair.writer.headers[0].data_len);
    try testing.expectEqual(@as(u32, 512), pair.writer.headers[1].data_len);
}

test "a flush's OS error stops the writer" {
    var pair = try Pair.acquire(4, 512, 0x90);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    // 494 op bytes frame to exactly one buffer.
    const data = try file.payload(testing.allocator, 494, 4);
    defer testing.allocator.free(data);

    try harness.write(0x91, 0x90, data);
    try testing.expect(pair.writer.flush_in_flight);

    // The completion carries the kernel's errno: a real OS error, so the flush
    // is not retried and the writer stops.
    pair.writer.onFlushDone(.{ .err = .IO });
    try testing.expect(pair.writer.faulted);
    try testing.expect(!pair.writer.flush_in_flight);
    try testing.expect(!pair.writer.flush_pending);
    try testing.expect(pair.writer.isQuiet());
    try testing.expectEqual(@as(u32, 0), pair.writer.inflight_count);
    try testing.expectEqual(@as(usize, 1), harness.submits);

    // From here everything is refused and nothing moved.
    try testing.expectError(error.WalFaulted, harness.write(0x92, 0x91, data));
    try testing.expectEqual(@as(u128, 0x91), pair.writer.head);
}

test "parkFlush clears on nextFlush and isQuiet tracks both flags" {
    var pair = try Pair.acquire(4, 512, 0xB0);
    defer pair.release();

    const data = try file.payload(testing.allocator, 494, 6);
    defer testing.allocator.free(data);
    try pair.writer.write(0xB1, 0xB0, data);

    const op = pair.writer.nextFlush().?;
    try testing.expectEqual(@as(u64, 0), op.ordinal);
    try testing.expectEqual(@as(u32, 1), pair.writer.inflight_count);
    try testing.expect(!pair.writer.isQuiet());

    pair.writer.parkFlush();
    try testing.expect(pair.writer.flush_pending);
    try testing.expect(!pair.writer.flush_in_flight);
    try testing.expectEqual(@as(u32, 0), pair.writer.inflight_count);
    try testing.expect(!pair.writer.isQuiet());

    const retried = pair.writer.nextFlush().?;
    try testing.expectEqual(@as(u64, 0), retried.ordinal);
    try testing.expect(!pair.writer.flush_pending);
    try testing.expect(pair.writer.flush_in_flight);
    pair.writer.onFlushDone(.{ .ok = 512 });
    try testing.expect(pair.writer.isQuiet());

    // With no filled buffer ready, nextFlush clears a stale parked flag.
    pair.writer.parkFlush();
    try testing.expect(pair.writer.flush_pending);
    try testing.expect(pair.writer.nextFlush() == null);
    try testing.expect(!pair.writer.flush_pending);
    try testing.expect(pair.writer.isQuiet());
}

test "the write path runs on a PMEM-shaped battery" {
    // The pair's mode is PMEM — publishes go through the barrier module — while
    // its bytes are ordinary memory, which is exactly the shape the barrier's
    // no-op seam admits.
    var pair = try Pair.acquirePmem(4, 512, 0x200);
    defer pair.release();

    try testing.expect(pair.writer.mode == .pmem);

    var harness = FlushHarness.init(&pair.writer, false);
    var log = file.PublishLog{};
    pair.writer.publish_log = &log;

    const data = try file.payload(testing.allocator, 700, 1);
    defer testing.allocator.free(data);
    const framed = try file.encodeRecord(testing.allocator, 0x201, data);
    defer testing.allocator.free(framed);

    try harness.write(0x201, 0x200, data);
    try harness.write(0x202, 0x201, data);

    // 718 bytes of frame per record: the first fills buffer 0 and leaves 206
    // bytes in buffer 1, the second takes the rest of buffer 1 and leaves 412 in
    // buffer 2. Both filled buffers flushed and reclaimed, so their lines are
    // zero-terminators again and only the tail holds bytes.
    try testing.expectEqual(@as(u64, 2), pair.writer.flushed_upto);
    try testing.expectEqual(@as(usize, 2), harness.submits);

    const first = pair.writer.headers[0];
    try testing.expectEqual(@as(u64, 0), first.buffer_seq);
    try testing.expectEqual(@as(u32, 0), first.data_len);
    try testing.expectEqual(@as(u32, 0), first.flags);

    const second = pair.writer.headers[1];
    try testing.expectEqual(@as(u64, 1), second.buffer_seq);
    try testing.expectEqual(@as(u32, 0), second.data_len);
    try testing.expectEqual(@as(u32, 0), second.flags);

    const tail = pair.writer.headers[2];
    try testing.expectEqual(@as(u64, 2), tail.buffer_seq);
    try testing.expectEqual(@as(u32, 412), tail.data_len);
    try testing.expectEqual(@as(u32, 0), tail.flags);
    try testing.expectEqual(@as(u128, 0x202), tail.last_state);
    try testing.expectEqualSlices(
        u8,
        framed[306..],
        pair.writer.data[2 * 512 ..][0..412],
    );

    // The barrier seam does not hide the publishes: the publish log still
    // records every control line, and the last of them is the reclamation the
    // final flush published.
    try testing.expect(log.len > 0);
    try testing.expectEqual(@as(u32, 0), log.entries[log.len - 1].data_len);

    // The synchronous runs left the writer quiet.
    try testing.expect(pair.writer.isQuiet());
}

test "a PMEM-shaped battery pads and closes a block" {
    // Sixteen 64 KiB buffers hold one block, so the tail padding and the
    // block's CRC land in the battery where the check can read them — the one
    // data publish the mode changes.
    var pair = try Pair.acquirePmem(32, 65536, 0xA00);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    const data = try file.payload(testing.allocator, 60000, 9);
    defer testing.allocator.free(data);

    var state: u128 = 0xA00;
    while (file.blockRemain(pair.writer.current * 65536 + pair.writer.cursor) >= file.framedLen(data.len)) {
        try harness.write(state + 1, state, data);
        state += 1;
    }
    // The record that does not fit pads the block's tail, writes its CRC and
    // opens the next block at its first buffer.
    try harness.write(state + 1, state, data);
    state += 1;
    try testing.expectEqual(@as(u64, 16), pair.writer.current);

    // The block's stored CRC still matches its content, and the closing buffer
    // carries it as its fold — the writeback of the padded zeros did not disturb
    // either.
    const stored = std.mem.readInt(u32, pair.writer.data[file.BLOCK - file.CRC_LEN ..][0..file.CRC_LEN], .little);
    try testing.expectEqual(
        blog.crc32c.hardwareCrc32C(pair.writer.data[0 .. file.BLOCK - file.CRC_LEN]),
        stored,
    );
    const closing = pair.writer.headers[file.bufferIdx(15, 32)];
    try testing.expectEqual(@as(u64, 15), closing.buffer_seq);
    try testing.expectEqual(@as(u32, 65536), closing.data_len);
    try testing.expectEqual(stored, closing.crc_running);

    // The next block's first buffer folds from the CRC of nothing.
    const opening = pair.writer.headers[file.bufferIdx(16, 32)];
    try testing.expectEqual(@as(u64, 16), opening.buffer_seq);
    try testing.expectEqual(@as(u32, 0), opening.flags);
    try testing.expectEqual(@as(u128, state), opening.last_state);
}

test "the walk resumes where the battery's chain stopped" {
    var pair = try Pair.acquirePmem(8, 512, 0x300);
    defer pair.release();

    // Held completions: nothing is flushed, so the battery holds the whole
    // chain and the walk reads it from the ordinal the empty file ends at.
    var harness = FlushHarness.init(&pair.writer, true);

    const data = try file.payload(testing.allocator, 700, 3);
    defer testing.allocator.free(data);
    try harness.write(0x301, 0x300, data);
    try harness.write(0x302, 0x301, data);

    var reopened = file.WalWriteFile.init(.{}, file.Area.init(pair.bytes, 8, 512), pair.wal_cfg, 0, 0, 0x300);
    try reopened.walk(0);

    // The live writer is mid-tail in buffer 2; the reopened one must land on the
    // same ordinal, byte and chain head, with the same fold to continue from.
    try testing.expectEqual(pair.writer.current, reopened.current);
    try testing.expectEqual(pair.writer.cursor, reopened.cursor);
    try testing.expectEqual(pair.writer.head, reopened.head);
    try testing.expectEqual(@as(u64, 2), reopened.current);
    try testing.expectEqual(@as(u32, 412), reopened.cursor);
    try testing.expectEqual(@as(u128, 0x302), reopened.head);
    try testing.expectEqual(@as(u64, 0), reopened.flushed_upto);

    // The recovered fold is the one the tail's line carries, so the next record
    // continues the block instead of restarting it.
    const fold = reopened.headers[2].crc_running;
    const next = try file.payload(testing.allocator, 40, 4);
    defer testing.allocator.free(next);
    const framed = try file.encodeRecord(testing.allocator, 0x303, next);
    defer testing.allocator.free(framed);

    try reopened.write(0x303, 0x302, next);
    try testing.expectEqual(@as(u128, 0x303), reopened.head);
    try testing.expectEqual(
        blog.crc32c.composedCrc32C(fold, framed),
        reopened.headers[2].crc_running,
    );
}

test "a stale lap stops the walk and republishes the line it stopped on" {
    var pair = try Pair.acquirePmem(4, 512, 0x400);
    defer pair.release();

    // Completed flushes, so every filled buffer is reclaimed: the ring laps
    // after four of them and slot 0 comes to hold ordinal 4's line.
    var harness = FlushHarness.init(&pair.writer, false);

    // 494 op bytes frame to exactly one buffer.
    const data = try file.payload(testing.allocator, 494, 5);
    defer testing.allocator.free(data);

    var state: u128 = 0x400;
    for (0..5) |_| {
        try harness.write(state + 1, state, data);
        state += 1;
    }
    try testing.expectEqual(@as(u64, 4), pair.writer.headers[0].buffer_seq);

    // A file that flushed nothing: the walk starts at ordinal 0 and finds the
    // line of a previous lap there, so it stops and delivers nothing.
    var reopened = file.WalWriteFile.init(.{}, file.Area.init(pair.bytes, 4, 512), pair.wal_cfg, 0, 0, 0x400);
    try reopened.walk(0);

    try testing.expectEqual(@as(u64, 0), reopened.current);
    try testing.expectEqual(@as(u32, 0), reopened.cursor);
    try testing.expectEqual(@as(u128, 0x400), reopened.head);

    // The stale line was republished as ordinal 0's zero-terminator before the
    // writer could put a byte behind it.
    const header = reopened.headers[0];
    try testing.expectEqual(@as(u64, 0), header.buffer_seq);
    try testing.expectEqual(@as(u32, 0), header.data_len);
    try testing.expectEqual(@as(u32, 0), header.flags);
    try testing.expectEqual(@as(u128, 0x400), header.last_state);
    try testing.expectEqual(@as(u32, 0), header.crc_running);
}

test "a torn commit stops the walk before its successor" {
    var pair = try Pair.acquirePmem(4, 512, 0x500);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    // The ordinal-0 terminator adoption published, before any record.
    const adopted = pair.writer.headers[0];
    try testing.expectEqual(@as(u128, 0x500), adopted.last_state);

    // 700 op bytes frame to 718: buffer 0 fills, buffer 1 holds the tail. The
    // successors publish first and the op-start buffer's commit comes last, so
    // dropping that last publish is exactly a torn crash.
    const data = try file.payload(testing.allocator, 700, 6);
    defer testing.allocator.free(data);
    try harness.write(0x501, 0x500, data);
    try testing.expectEqual(@as(u32, 206), pair.writer.headers[1].data_len);

    pair.writer.headers[0] = adopted;

    var reopened = file.WalWriteFile.init(.{}, file.Area.init(pair.bytes, 4, 512), pair.wal_cfg, 0, 0, 0x500);
    try reopened.walk(0);

    // The walk stops on the terminator the commit never replaced: the
    // successor's bytes are never delivered, and the writer resumes at the
    // buffer the crash left current.
    try testing.expectEqual(@as(u64, 0), reopened.current);
    try testing.expectEqual(@as(u32, 0), reopened.cursor);
    try testing.expectEqual(@as(u128, 0x500), reopened.head);
    try testing.expectEqual(@as(u32, 206), pair.writer.headers[1].data_len);
}

test "a second generation's terminator reclaims the pair's ring" {
    var pair = try Pair.acquirePmem(4, 512, 0x600);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    const data = try file.payload(testing.allocator, 700, 7);
    defer testing.allocator.free(data);
    try harness.write(0x601, 0x600, data);
    try testing.expectEqual(@as(u32, 206), pair.writer.headers[1].data_len);

    // The swap's publish: the new file's ordinal-0 terminator goes over the old
    // file's ring, before the registry append that makes the new file visible.
    pair.writer.publishTerminator(0, 0x700, 0);

    var reopened = file.WalWriteFile.init(.{}, file.Area.init(pair.bytes, 4, 512), pair.wal_cfg, 0, 0, 0x700);
    try reopened.walk(0);

    // The new generation starts at its own tag: the previous file's committed
    // tail is still in the battery behind it and the walk never takes it.
    try testing.expectEqual(@as(u64, 0), reopened.current);
    try testing.expectEqual(@as(u32, 0), reopened.cursor);
    try testing.expectEqual(@as(u128, 0x700), reopened.head);
    try testing.expectEqual(@as(u32, 206), pair.writer.headers[1].data_len);

    // Its first record chains from the new tag, not from the old file's head.
    try testing.expectError(error.WalGap, reopened.write(0x702, 0x601, data));
    try reopened.write(0x702, 0x700, data);
    try testing.expectEqual(@as(u128, 0x702), reopened.head);

    // The successor's terminator carries the new generation's base, and the
    // record's end lands in the tail behind it.
    try testing.expectEqual(@as(u128, 0x700), reopened.headers[0].last_state);
    try testing.expectEqual(@as(u32, 206), reopened.headers[1].data_len);
    try testing.expectEqual(@as(u128, 0x702), reopened.headers[1].last_state);
}

test "a committed buffer past the file's flush frontier keeps the frontier pair" {
    var pair = try Pair.acquirePmem(8, 512, 0x800);
    defer pair.release();

    var harness = FlushHarness.init(&pair.writer, true);

    // Two records of 718 bytes commit buffers 0 and 1 and leave the tail in
    // buffer 2, none of them flushed: the file is empty, so the frontier is
    // ordinal 0.
    const data = try file.payload(testing.allocator, 700, 8);
    defer testing.allocator.free(data);
    try harness.write(0x801, 0x800, data);
    try harness.write(0x802, 0x801, data);

    // Reconciled against the live writer's own queue: with the frontier at
    // ordinal 0 the pair is the file's base, and the walk still lands on the
    // tail.
    var reopened = file.WalWriteFile.init(.{}, file.Area.init(pair.bytes, 8, 512), pair.wal_cfg, 0, 0, 0x800);
    try reopened.walk(0);
    try testing.expectEqual(pair.writer.flushed_state, reopened.flushed_state);
    try testing.expectEqual(pair.writer.flushed_crc, reopened.flushed_crc);
    try testing.expectEqual(@as(u128, 0x800), reopened.flushed_state);

    // Now let the first flush through: the live writer's first reclamation
    // publishes the frontier pair, which is what the reopened writer would
    // publish too.
    harness.complete();
    try testing.expectEqual(@as(u128, 0x800), pair.writer.headers[0].last_state);
    try testing.expectEqual(@as(u32, 0), pair.writer.headers[0].crc_running);
}

test "the fixture's leaf is direct on both sides" {
    var synth: Synth = undefined;
    try synth.init(8, 65536, 0x9200, false);
    defer synth.deinit();

    const leaf_flags = try res_handle.openFlags(synth.fd);
    try testing.expect(leaf_flags & res_handle.O_DIRECT != 0);

    const reader = try synth.openRead(null);
    defer _ = std.os.linux.close(reader.fd);
    const read_flags = try res_handle.openFlags(reader.fd);
    try testing.expect(read_flags & res_handle.O_DIRECT != 0);
}

/// Collects what a walk delivers, so a readout can be compared with what went
/// in.
const Delivered = struct {
    states: [128]u128 = undefined,
    ops: [128][]u8 = undefined,
    len: usize = 0,

    fn record(self: *Delivered, state_idx: u128, op: []const u8) anyerror!void {
        if (self.len >= self.states.len) return error.DeliveredTooMany;
        self.states[self.len] = state_idx;
        self.ops[self.len] = try testing.allocator.dupe(u8, op);
        self.len += 1;
    }

    pub fn deinit(self: *Delivered) void {
        for (self.ops[0..self.len]) |op| testing.allocator.free(op);
        self.len = 0;
    }
};

fn driveSync(reader: *file.WalReadFile, process: *file.FileReadProcess, delivered: *Delivered) !void {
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
            try delivered.record(record.state_idx, record.op);
        }
        if (process.done) break;
        pending = try process.advance();
    }
}

test "a synthetic file reads back every record it holds" {
    try testing.expectEqual(@as(usize, 65536), file.framedLen(file.fill_op));

    var synth: Synth = undefined;
    try synth.init(8, 65536, 0x1000, false);
    defer synth.deinit();

    var written: [64]u128 = undefined;
    try fillRecords(&synth, &written, 0x1000);

    var reader = try synth.openRead(null);
    defer _ = std.os.linux.close(reader.fd);

    var delivered: Delivered = .{};
    defer delivered.deinit();

    const process = try reader.beginRead(testing.allocator, .read_all);
    defer reader.endRead(testing.allocator, process);
    try driveSync(&reader, process, &delivered);

    try testing.expect(process.done);
    try testing.expectEqual(written.len, delivered.len);

    var op: [file.fill_op]u8 = undefined;
    for (written, 0..) |state, i| {
        try testing.expectEqual(state, delivered.states[i]);
        file.recordOp(&op, state, 0);
        try testing.expectEqualSlices(u8, &op, delivered.ops[i]);
    }
}

test "a pulled block steps the process and ends the walk" {
    var synth: Synth = undefined;
    try synth.init(8, 65536, 0x9000, false);
    defer synth.deinit();

    // Fifteen buffer-sized records: the whole stream fits one block and ends
    // inside it, so the completion of that block ends the walk with nothing
    // left to arm.
    var written: [15]u128 = undefined;
    try fillRecords(&synth, &written, 0x9000);

    var reader = try synth.openRead(null);
    defer _ = std.os.linux.close(reader.fd);

    var delivered: Delivered = .{};
    defer delivered.deinit();

    const process = try reader.beginRead(testing.allocator, .read_all);
    defer reader.endRead(testing.allocator, process);

    const request = (try process.advance()).?;
    try res_handle.readFully(reader.fd, request.dst, request.offset);
    process.consume(request.dst.len);
    try testing.expectEqual(@as(u64, 0), process.block);

    while (try process.nextRecord()) |record| {
        try delivered.record(record.state_idx, record.op);
    }
    try testing.expectEqual(@as(u64, 1), process.block);
    try testing.expectEqual(null, try process.advance());

    try testing.expect(process.done);
    try testing.expectEqual(written.len, delivered.len);
    try testing.expectEqualSlices(u128, &written, delivered.states[0..written.len]);
}

test "a block's tail asks for a length the device accepts" {
    var synth: Synth = undefined;
    try synth.init(8, 65536, 0x9100, false);
    defer synth.deinit();

    // Twenty 64 KiB records: fifteen fit the first block's content, the
    // sixteenth overruns it by four bytes and is pushed past a padding buffer,
    // so the file is one full block plus five buffers — the second read is a
    // tail. Its length has to be an LBA multiple even though the block is not
    // one.
    var written: [20]u128 = undefined;
    try fillRecords(&synth, &written, 0x9100);

    var reader = try synth.openRead(null);
    defer _ = std.os.linux.close(reader.fd);

    var delivered: Delivered = .{};
    defer delivered.deinit();

    const process = try reader.beginRead(testing.allocator, .read_all);
    defer reader.endRead(testing.allocator, process);

    var requests: usize = 0;
    var tail: ?usize = null;
    var pending = try process.advance();
    while (!process.done) {
        if (pending) |request| {
            try testing.expectEqual(@as(u64, 0), request.offset % file.BLOCK);
            try testing.expectEqual(@as(usize, 0), request.dst.len % 65536);
            if (request.offset == file.BLOCK) tail = request.dst.len;
            try res_handle.readFully(reader.fd, request.dst, request.offset);
            process.consume(request.dst.len);
            requests += 1;
            pending = null;
        }
        while (try process.nextRecord()) |record| {
            try delivered.record(record.state_idx, record.op);
        }
        if (process.done) break;
        pending = try process.advance();
    }

    try testing.expect(process.done);
    try testing.expectEqual(@as(usize, 2), requests);
    try testing.expectEqual(@as(?usize, 5 * 65536), tail);
    try testing.expectEqual(written.len, delivered.len);
}

test "the seek converges on the block the target's record starts in" {
    var synth: Synth = undefined;
    try synth.init(8, 65536, 0x2000, false);
    defer synth.deinit();

    // A state jump inside the file: a state is not a position, and the search
    // is plain integer compare over record starts.
    var states: [64]u128 = undefined;
    var op: [file.fill_op]u8 = undefined;
    for (&states, 0..) |*state, i| {
        state.* = 0x2000 + 1 + @as(u128, i) + if (i >= 20) @as(u128, 0x1_0000) else 0;
        file.recordOp(&op, state.*, 0);
        try synth.write(state.*, &op);
    }

    var reader = try synth.openRead(null);
    defer _ = std.os.linux.close(reader.fd);

    const cases = [_]struct { target: u128, first: usize }{
        .{ .target = states[0], .first = 0 },
        .{ .target = states[19], .first = 19 },
        // A state that was never written: it falls in the jump's gap.
        .{ .target = states[19] + 1, .first = 20 },
        .{ .target = states[20], .first = 20 },
        .{ .target = states[31], .first = 31 },
        .{ .target = states[63], .first = 63 },
    };

    for (cases) |case| {
        var delivered: Delivered = .{};
        defer delivered.deinit();

        const process = try reader.beginRead(
            testing.allocator,
            .{ .seek_then_read = case.target },
        );
        defer reader.endRead(testing.allocator, process);
        try driveSync(&reader, process, &delivered);

        try testing.expectEqual(states.len - case.first, delivered.len);
        for (states[case.first..], 0..) |state, i| {
            try testing.expectEqual(state, delivered.states[i]);
        }
    }
}

test "the seek stops at the file's own edges" {
    var synth: Synth = undefined;
    try synth.init(8, 65536, 0x3000, false);
    defer synth.deinit();

    var states: [20]u128 = undefined;
    try fillRecords(&synth, &states, 0x3000);

    var reader = try synth.openRead(null);
    defer _ = std.os.linux.close(reader.fd);

    // Below the first record: the readout is the whole file.
    {
        var delivered: Delivered = .{};
        defer delivered.deinit();

        const process = try reader.beginRead(
            testing.allocator,
            .{ .seek_then_read = states[0] - 1 },
        );
        defer reader.endRead(testing.allocator, process);
        try driveSync(&reader, process, &delivered);

        try testing.expectEqual(states.len, delivered.len);
        try testing.expectEqual(states[0], delivered.states[0]);
    }

    // Past the last one: an empty delivery, nothing pulled.
    {
        var delivered: Delivered = .{};
        defer delivered.deinit();

        const process = try reader.beginRead(
            testing.allocator,
            .{ .seek_then_read = states[states.len - 1] + 1 },
        );
        defer reader.endRead(testing.allocator, process);
        try driveSync(&reader, process, &delivered);

        try testing.expect(process.done);
        try testing.expectEqual(@as(usize, 0), delivered.len);
    }
}

test "the merged stream continues into the battery's chain" {
    var synth: Synth = undefined;
    try synth.init(8, 65536, 0x4000, true);
    defer synth.deinit();

    var written: [6]u128 = undefined;
    var op: [file.fill_op]u8 = undefined;
    for (&written, 0..) |*state, i| {
        state.* = 0x4000 + 1 + @as(u128, i);
        file.recordOp(&op, state.*, 0);
        try synth.write(state.*, &op);
        // The first four buffers reach the file; the rest stay in the battery,
        // as a crash after their commits leaves them.
        if (i == 3) synth.hold_from = synth.pair.writer.current;
    }

    // The file alone holds the first four records: the tail was never flushed.
    {
        var reader = try synth.openRead(null);
        defer _ = std.os.linux.close(reader.fd);

        var delivered: Delivered = .{};
        defer delivered.deinit();

        const process = try reader.beginRead(testing.allocator, .read_all);
        defer reader.endRead(testing.allocator, process);
        try driveSync(&reader, process, &delivered);

        try testing.expectEqual(@as(usize, 4), delivered.len);
        try testing.expectEqualSlices(u128, written[0..4], delivered.states[0..4]);
    }

    // The merged stream adds the battery's chain: six records, in order.
    {
        var reader = try synth.openRead(file.Area.init(synth.pair.bytes, 8, 65536));
        defer _ = std.os.linux.close(reader.fd);

        var delivered: Delivered = .{};
        defer delivered.deinit();

        const process = try reader.beginRead(testing.allocator, .read_all);
        defer reader.endRead(testing.allocator, process);
        try driveSync(&reader, process, &delivered);

        try testing.expect(process.done);
        try testing.expectEqual(written.len, delivered.len);
        try testing.expectEqualSlices(u128, &written, delivered.states[0..written.len]);

        var expected: [file.fill_op]u8 = undefined;
        for (written, 0..) |state, i| {
            file.recordOp(&expected, state, 0);
            try testing.expectEqualSlices(u8, &expected, delivered.ops[i]);
        }
    }
}

test "a zero state ends the readout and is never delivered" {
    var synth: Synth = undefined;
    try synth.init(8, 65536, 0x5000, false);
    defer synth.deinit();

    var states: [46]u128 = undefined;
    try fillRecords(&synth, &states, 0x5000);

    // The twentieth record's state zeroed inside a closed block: its CRC no
    // longer matches, so the block is framed alone and the reserved empty
    // state stops the readout there.
    const blank: [16]u8 = @splat(0);
    try res_handle.pwriteAll(synth.inspect, &blank, file.syntheticOffset(20, 65536));

    var reader = try synth.openRead(null);
    defer _ = std.os.linux.close(reader.fd);

    var delivered: Delivered = .{};
    defer delivered.deinit();

    const process = try reader.beginRead(testing.allocator, .read_all);
    defer reader.endRead(testing.allocator, process);
    try driveSync(&reader, process, &delivered);

    try testing.expect(process.done);
    try testing.expectEqual(@as(usize, 20), delivered.len);
    try testing.expectEqualSlices(u128, states[0..20], delivered.states[0..20]);
}

test "truncations and byte flips never panic, and stop" {
    var synth: Synth = undefined;
    try synth.init(8, 65536, 0x6000, false);
    defer synth.deinit();

    var states: [46]u128 = undefined;
    try fillRecords(&synth, &states, 0x6000);

    const size: usize = @intCast(try res_handle.fileSize(synth.fd));
    const content = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(content);
    try res_handle.readFully(synth.inspect, content, 0);

    const scratch = try synth.scratch("mutated");
    defer _ = std.os.linux.close(scratch);

    var reader = file.WalReadFile.init(scratch, synth.pair.wal_cfg, null, 0, 0, 0x6000);
    var delivered: Delivered = .{};
    defer delivered.deinit();

    // Truncations at the offsets framing and block boundaries straddle.
    const cuts = [_]usize{
        0,    1,     15,    16,    17,      512,
        4096, 65535, 65536, 65537, 1048575, 1048576,
    };
    for (cuts) |cut| {
        if (cut >= size) continue;
        try file.mutate(scratch, content, cut, null);

        const process = try reader.beginRead(testing.allocator, .read_all);
        defer reader.endRead(testing.allocator, process);
        try driveSync(&reader, process, &delivered);

        try testing.expect(process.done);
        for (delivered.states[0..delivered.len]) |state| try testing.expect(state != 0);
        delivered.deinit();
    }

    // Single byte flips: a record's state, its length field, the middle of an
    // op, a block's CRC, and the open tail block.
    const flips = [_]usize{
        0,       8,       16,       17, 65536 + 16, 65536 + 1000,
        1048575, 1048576, size - 1,
    };
    for (flips) |at| {
        if (at >= size) continue;
        try file.mutate(scratch, content, size, at);

        const process = try reader.beginRead(testing.allocator, .read_all);
        defer reader.endRead(testing.allocator, process);
        try driveSync(&reader, process, &delivered);

        try testing.expect(process.done);
        for (delivered.states[0..delivered.len]) |state| try testing.expect(state != 0);
        delivered.deinit();
    }
}

// ============================================================================
// Tail parsing and overlay (designs/wal-treatment.md §§2–3)
// ============================================================================

const tail_lba: u32 = 512;

fn allocZeroed(allocator: std.mem.Allocator, len: usize) ![]u8 {
    const bytes = try allocator.alloc(u8, len);
    @memset(bytes, 0);
    return bytes;
}

/// Writes a record header at `at` and returns its header length (state plus
/// length varint), without touching the op bytes.
fn putTestFrameHeader(buf: []u8, at: usize, state_idx: u128, op_len: usize) usize {
    std.mem.writeInt(u128, buf[at..][0..16], state_idx, .little);
    const len_len = binary.putUvarint(buf[at + 16 ..], op_len) catch unreachable;
    return 16 + len_len;
}

/// Appends one zero-filled record frame and returns its framed length.
fn appendTestFrame(buf: []u8, pos: *usize, state_idx: u128, op_len: usize) usize {
    const at = pos.*;
    const header = putTestFrameHeader(buf, at, state_idx, op_len);
    @memset(buf[at + header ..][0..op_len], 0);
    const framed = header + op_len;
    pos.* = at + framed;
    return framed;
}

/// Zero-pads the block at `block_index` and writes its CRC.
fn closeTestBlock(buf: []u8, block_index: usize, pos: *usize) void {
    const start = block_index * file.BLOCK;
    const content_end = start + file.BLOCK_CONTENT;
    std.debug.assert(pos.* <= content_end);
    @memset(buf[pos.*..content_end], 0);
    const crc = blog.crc32c.hardwareCrc32C(buf[start..content_end]);
    std.mem.writeInt(u32, buf[content_end..][0..file.CRC_LEN], crc, .little);
    pos.* = start + file.BLOCK;
}

fn testHeader(data_len: u32, flags: u32, seq: u64, crc: u32, state: u128) file.BufferHeader {
    return .{
        .data_len = data_len,
        .flags = flags,
        .buffer_seq = seq,
        .crc_running = crc,
        .snapshot_in_progress = 0,
        .new_wal_buffer_idx = 0,
        .last_state = state,
        .target_state = 0,
        ._pad_tail = @splat(0),
    };
}

fn testTailParse(
    ordinal: u64,
    valid_prefix: u32,
    crc_running: u32,
    last_state: u128,
    base_chain: file.Chain,
) file.TailParse {
    const base = ordinal * @as(u64, tail_lba);
    return .{
        .size = base + 200,
        .remainder = 200,
        .base = base,
        .ordinal = ordinal,
        .valid_prefix = valid_prefix,
        .crc_running = crc_running,
        .last_state = last_state,
        .entry = .{ .crc_running = 0, .last_state = 0x1234 },
        .base_chain = base_chain,
    };
}

test "tail parse finds P > 0 in the first block across an LBA boundary" {
    const tag: u128 = 0x05;
    const buf = try allocZeroed(testing.allocator, file.BLOCK);
    defer testing.allocator.free(buf);

    var pos: usize = 0;
    // 117 bytes, then a 418-byte record ends at 535: base is 512, so the
    // second record spans the tail base and 23 bytes are valid tail.
    try testing.expectEqual(@as(usize, 117), appendTestFrame(buf, &pos, 0x10, 100));
    try testing.expectEqual(@as(usize, 418), appendTestFrame(buf, &pos, 0x11, 400));
    const size: usize = pos;
    try testing.expectEqual(@as(usize, 535), size);

    const parsed = try file.parseTail(buf[0..size], 0, tail_lba, tag);
    try testing.expectEqual(@as(u64, size), parsed.size);
    try testing.expectEqual(@as(u32, 23), parsed.remainder);
    try testing.expectEqual(@as(u64, 512), parsed.base);
    try testing.expectEqual(@as(u64, 1), parsed.ordinal);
    try testing.expectEqual(@as(u32, 23), parsed.valid_prefix);
    try testing.expectEqual(@as(u128, 0x11), parsed.last_state);
    try testing.expectEqual(@as(u32, 0), parsed.entry.crc_running);
    try testing.expectEqual(tag, parsed.entry.last_state);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(buf[0..size]), parsed.crc_running);
    // The second record spans base: the tail buffer's entry state is the first
    // record's state while the CRC folds every aligned byte through base.
    try testing.expectEqual(@as(u128, 0x10), parsed.base_chain.last_state);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(buf[0..512]), parsed.base_chain.crc_running);
}

test "tail parse reports P == 0 and keeps the chain at base" {
    const tag: u128 = 0x06;
    const buf = try allocZeroed(testing.allocator, tail_lba + 10);
    defer testing.allocator.free(buf);

    var pos: usize = 0;
    // 16 + 2 + 494 = 512: the last intact record ends exactly at base.
    try testing.expectEqual(@as(usize, 512), appendTestFrame(buf, &pos, 0x20, 494));
    // Ten trailing bytes cannot frame a record header: torn suffix, P == 0.
    @memset(buf[512..], 0xAB);
    const size: usize = 522;

    const parsed = try file.parseTail(buf[0..size], 0, tail_lba, tag);
    try testing.expectEqual(@as(u64, size), parsed.size);
    try testing.expectEqual(@as(u32, 10), parsed.remainder);
    try testing.expectEqual(@as(u64, 512), parsed.base);
    try testing.expectEqual(@as(u32, 0), parsed.valid_prefix);
    try testing.expectEqual(@as(u128, 0x20), parsed.last_state);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(buf[0..512]), parsed.crc_running);
    try testing.expectEqual(parsed.crc_running, parsed.base_chain.crc_running);
    try testing.expectEqual(@as(u128, 0x20), parsed.base_chain.last_state);
}

test "a torn frame before base keeps the CRC chain at base for P == 0" {
    const buf = try allocZeroed(testing.allocator, 532);
    defer testing.allocator.free(buf);

    var pos: usize = 0;
    try testing.expectEqual(@as(usize, 117), appendTestFrame(buf, &pos, 0x21, 100));
    // A frame whose op claims 1000 bytes but the file ends at 532: torn. Its
    // header begins before base (512), so the chain at base must still fold
    // those aligned bytes while the state stays at the last intact record.
    const header = putTestFrameHeader(buf, 117, 0x22, 1000);
    try testing.expectEqual(@as(usize, 18), header);
    @memset(buf[117 + header .. 532], 0x5A);

    const parsed = try file.parseTail(buf[0..532], 0, tail_lba, 0x07);
    try testing.expectEqual(@as(u32, 20), parsed.remainder);
    try testing.expectEqual(@as(u32, 0), parsed.valid_prefix);
    try testing.expectEqual(@as(u128, 0x21), parsed.last_state);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(buf[0..512]), parsed.crc_running);
    try testing.expectEqual(parsed.crc_running, parsed.base_chain.crc_running);
    try testing.expectEqual(@as(u128, 0x21), parsed.base_chain.last_state);
}

test "a torn suffix after a valid tail record is discarded silently" {
    const buf = try allocZeroed(testing.allocator, 560);
    defer testing.allocator.free(buf);

    var pos: usize = 0;
    try testing.expectEqual(@as(usize, 117), appendTestFrame(buf, &pos, 0x40, 100));
    try testing.expectEqual(@as(usize, 418), appendTestFrame(buf, &pos, 0x41, 400));
    try testing.expectEqual(@as(usize, 535), pos);
    const header = putTestFrameHeader(buf, 535, 0x42, 100);
    try testing.expectEqual(@as(usize, 17), header);
    @memset(buf[535 + header ..], 0xCC);

    const parsed = try file.parseTail(buf[0..560], 0, tail_lba, 0x08);
    try testing.expectEqual(@as(u32, 48), parsed.remainder);
    try testing.expectEqual(@as(u64, 512), parsed.base);
    try testing.expectEqual(@as(u32, 23), parsed.valid_prefix);
    try testing.expectEqual(@as(u128, 0x41), parsed.last_state);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(buf[0..535]), parsed.crc_running);
    try testing.expectEqual(@as(u128, 0x40), parsed.base_chain.last_state);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(buf[0..512]), parsed.base_chain.crc_running);
}

test "malformed frames, zero states, and decreasing states are refused" {
    // An overflowing u64 varint is malformed, not a torn suffix.
    {
        const buf = try allocZeroed(testing.allocator, 53);
        defer testing.allocator.free(buf);

        var pos: usize = 0;
        try testing.expectEqual(@as(usize, 27), appendTestFrame(buf, &pos, 0x50, 10));
        std.mem.writeInt(u128, buf[27..][0..16], 0x51, .little);
        @memset(buf[27 + 16 ..][0..9], 0x80);
        buf[27 + 16 + 9] = 0x02;

        try testing.expectError(error.MalformedFrame, file.parseTail(buf[0..53], 0, tail_lba, 0));
    }

    // The reserved zero state is refused rather than read as padding in an
    // open block.
    {
        const buf = try allocZeroed(testing.allocator, 51);
        defer testing.allocator.free(buf);

        var pos: usize = 0;
        try testing.expectEqual(@as(usize, 27), appendTestFrame(buf, &pos, 0x60, 10));
        @memset(buf[27..], 0);

        try testing.expectError(error.InvalidStateIdx, file.parseTail(buf[0..51], 0, tail_lba, 0));
    }

    // Equal adjacent states are valid and update last_state; a decrease is a
    // state-order violation.
    {
        const buf = try allocZeroed(testing.allocator, 54);
        defer testing.allocator.free(buf);

        var pos: usize = 0;
        try testing.expectEqual(@as(usize, 27), appendTestFrame(buf, &pos, 0x70, 10));
        try testing.expectEqual(@as(usize, 27), appendTestFrame(buf, &pos, 0x70, 10));

        const parsed = try file.parseTail(buf[0..54], 0, tail_lba, 0x01);
        try testing.expectEqual(@as(u128, 0x70), parsed.last_state);
        try testing.expectEqual(@as(u32, 54), parsed.valid_prefix);
    }
    {
        const buf = try allocZeroed(testing.allocator, 54);
        defer testing.allocator.free(buf);

        var pos: usize = 0;
        try testing.expectEqual(@as(usize, 27), appendTestFrame(buf, &pos, 0x72, 10));
        try testing.expectEqual(@as(usize, 27), appendTestFrame(buf, &pos, 0x71, 10));

        try testing.expectError(error.StateOrder, file.parseTail(buf[0..54], 0, tail_lba, 0));
    }
}

test "a record frame crossing the block content end is refused" {
    // One record fills the block up to 14 bytes before the content end; a
    // minimum 17-byte frame then starts there and ends three bytes into the
    // CRC slot at BLOCK - 1 (which is a valid file size with a tail).
    const size: usize = file.BLOCK - 1;
    const buf = try allocZeroed(testing.allocator, size);
    defer testing.allocator.free(buf);

    const op_len: usize = file.BLOCK - 37;
    const header = putTestFrameHeader(buf, 0, 0x80, op_len);
    try testing.expectEqual(@as(usize, 16 + 3), header);
    const first_end = header + op_len;
    try testing.expectEqual(file.BLOCK - 18, first_end);

    var pos: usize = first_end;
    try testing.expectEqual(@as(usize, 17), appendTestFrame(buf, &pos, 0x81, 0));
    try testing.expectEqual(size, pos);

    try testing.expectError(error.BlockCrossing, file.parseTail(buf, 0, tail_lba, 0));
}

test "nonzero block verifies the previous CRC and resets the fold at the boundary" {
    const tag: u128 = 0x999;
    const size: usize = file.BLOCK + 836;
    const buf = try allocZeroed(testing.allocator, size);
    defer testing.allocator.free(buf);

    var pos: usize = 0;
    try testing.expectEqual(@as(usize, 37), appendTestFrame(buf, &pos, 0x100, 20));
    closeTestBlock(buf, 0, &pos);
    try testing.expectEqual(@as(usize, file.BLOCK), pos);

    try testing.expectEqual(@as(usize, 418), appendTestFrame(buf, &pos, 0x101, 400));
    try testing.expectEqual(@as(usize, 418), appendTestFrame(buf, &pos, 0x102, 400));
    try testing.expectEqual(size, pos);

    // Parsing only the last block cannot recover its entry state.
    try testing.expectError(
        error.MissingBlock,
        file.parseTail(buf[file.BLOCK..size], file.BLOCK, tail_lba, tag),
    );

    const parsed = try file.parseTail(buf[0..size], 0, tail_lba, tag);
    try testing.expectEqual(@as(u32, 324), parsed.remainder);
    try testing.expectEqual(@as(u64, file.BLOCK + 512), parsed.base);
    try testing.expectEqual(@as(u64, file.BLOCK / tail_lba + 1), parsed.ordinal);
    try testing.expectEqual(@as(u32, 324), parsed.valid_prefix);
    try testing.expectEqual(@as(u128, 0x100), parsed.entry.last_state);
    try testing.expectEqual(@as(u32, 0), parsed.entry.crc_running);
    try testing.expectEqual(@as(u128, 0x102), parsed.last_state);
    try testing.expectEqual(@as(u128, 0x101), parsed.base_chain.last_state);
    // A block boundary resets the CRC: the fold covers block 1 only.
    const block1 = buf[file.BLOCK..size];
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(block1), parsed.crc_running);
    try testing.expectEqual(blog.crc32c.hardwareCrc32C(block1[0..512]), parsed.base_chain.crc_running);
    try testing.expect(parsed.crc_running != blog.crc32c.hardwareCrc32C(buf[0..file.BLOCK_CONTENT]));

    // The chain entry really comes from the previous closed block, with or
    // without a trailing tag.
    std.mem.writeInt(u128, buf[0..16], 0x200, .little);
    const changed_crc = blog.crc32c.hardwareCrc32C(buf[0..file.BLOCK_CONTENT]);
    std.mem.writeInt(u32, buf[file.BLOCK_CONTENT..][0..file.CRC_LEN], changed_crc, .little);
    try testing.expectError(error.StateOrder, file.parseTail(buf[0..size], 0, tail_lba, tag));

    // A previous-block CRC mismatch invalidates the parse entirely.
    buf[20] ^= 0xFF;
    try testing.expectError(error.ClosedBlockCrcMismatch, file.parseTail(buf[0..size], 0, tail_lba, tag));
}

test "T == 0 parses aligned files without a tail overlay" {
    // Open final block ending on an LBA boundary.
    {
        const buf = try allocZeroed(testing.allocator, tail_lba);
        defer testing.allocator.free(buf);

        var pos: usize = 0;
        // 16 + 2 + 494 = 512.
        try testing.expectEqual(@as(usize, 512), appendTestFrame(buf, &pos, 0x30, 494));

        const parsed = try file.parseTail(buf[0..tail_lba], 0, tail_lba, 0x01);
        try testing.expectEqual(@as(u32, 0), parsed.remainder);
        try testing.expectEqual(@as(u64, tail_lba), parsed.base);
        try testing.expectEqual(@as(u64, 1), parsed.ordinal);
        try testing.expectEqual(@as(u32, 0), parsed.valid_prefix);
        try testing.expectEqual(@as(u128, 0x30), parsed.last_state);
        try testing.expectEqual(blog.crc32c.hardwareCrc32C(buf), parsed.crc_running);
        try testing.expectEqual(parsed.crc_running, parsed.base_chain.crc_running);
        try testing.expectEqual(@as(u128, 0x30), parsed.base_chain.last_state);
    }

    // A closed final block resets the fold for the next block while keeping the
    // chain state from its last record.
    {
        const buf = try allocZeroed(testing.allocator, file.BLOCK);
        defer testing.allocator.free(buf);

        var pos: usize = 0;
        try testing.expectEqual(@as(usize, 37), appendTestFrame(buf, &pos, 0x90, 20));
        closeTestBlock(buf, 0, &pos);
        try testing.expectEqual(@as(usize, file.BLOCK), pos);

        const parsed = try file.parseTail(buf, 0, tail_lba, 0x77);
        try testing.expectEqual(@as(u32, 0), parsed.remainder);
        try testing.expectEqual(@as(u64, file.BLOCK), parsed.base);
        try testing.expectEqual(@as(u64, file.BLOCK / tail_lba), parsed.ordinal);
        try testing.expectEqual(@as(u32, 0), parsed.valid_prefix);
        try testing.expectEqual(@as(u128, 0x90), parsed.last_state);
        try testing.expectEqual(@as(u32, 0), parsed.crc_running);
        try testing.expectEqual(@as(u32, 0), parsed.base_chain.crc_running);
        try testing.expectEqual(@as(u128, 0x90), parsed.base_chain.last_state);
        try testing.expectEqual(@as(u128, 0x77), parsed.entry.last_state);
    }

    // The empty file has the tag at its base.
    {
        const empty: [0]u8 = .{};
        const parsed = try file.parseTail(&empty, 0, tail_lba, 0x78);
        try testing.expectEqual(@as(u64, 0), parsed.size);
        try testing.expectEqual(@as(u32, 0), parsed.valid_prefix);
        try testing.expectEqual(@as(u128, 0x78), parsed.last_state);
        try testing.expectEqual(@as(u128, 0x78), parsed.base_chain.last_state);
    }
}

test "closed final blocks enforce the state chain and block CRC" {
    // A decreasing pair inside the closed final block is a chain violation even
    // with a matching block CRC.
    {
        const buf = try allocZeroed(testing.allocator, file.BLOCK);
        defer testing.allocator.free(buf);
        var pos: usize = 0;
        try testing.expectEqual(@as(usize, 37), appendTestFrame(buf, &pos, 0x11, 20));
        try testing.expectEqual(@as(usize, 37), appendTestFrame(buf, &pos, 0x10, 20));
        closeTestBlock(buf, 0, &pos);
        try testing.expectError(error.StateOrder, file.parseTail(buf, 0, tail_lba, 0x10));
    }

    // The first record must also continue the entry chain (the tag at block 0).
    {
        const buf = try allocZeroed(testing.allocator, file.BLOCK);
        defer testing.allocator.free(buf);
        var pos: usize = 0;
        try testing.expectEqual(@as(usize, 37), appendTestFrame(buf, &pos, 0x11, 20));
        closeTestBlock(buf, 0, &pos);
        try testing.expectError(error.StateOrder, file.parseTail(buf, 0, tail_lba, 0x12));
    }
}

test "battery priority accepts only a same-ordinal line with extent >= P" {
    const page = std.heap.pageSize();
    const buffers: u32 = 4;
    const lba: u32 = tail_lba;
    const stride = file.areaStride(buffers, lba, page);
    const bytes = try openTestBattery(testing.allocator, lba, null, 1, stride, page);
    defer closeTestBattery(testing.allocator, lba, null, bytes, page);
    const area = file.Area.init(bytes, buffers, lba);

    const ordinal: u64 = 3;
    const valid_prefix: u32 = 100;
    const parsed = testTailParse(ordinal, valid_prefix, 0x1111, 0x2222, .{
        .crc_running = 0xAAAA,
        .last_state = 0xBBBB,
    });
    const slot = file.bufferIdx(ordinal, buffers);
    const slot_data = area.data[slot * @as(usize, lba) ..][0..lba];

    var tail: [200]u8 = undefined;
    for (&tail, 0..) |*byte, i| byte.* = @truncate(i * 3 + 7);

    const cases = [_]struct { header: file.BufferHeader, wins: bool }{
        // Valid full, tail >= P, and tail == P win.
        .{ .header = testHeader(lba, file.FLAG_FILLED, ordinal, 1, 2), .wins = true },
        .{ .header = testHeader(150, 0, ordinal, 1, 2), .wins = true },
        .{ .header = testHeader(100, 0, ordinal, 1, 2), .wins = true },
        // Shorter valid tail and zero-extent terminator lose for P > 0.
        .{ .header = testHeader(99, 0, ordinal, 1, 2), .wins = false },
        .{ .header = testHeader(0, 0, ordinal, 1, 2), .wins = false },
        // Stale/foreign ordinal, torn forms, and a fresh zero line lose.
        .{ .header = testHeader(150, 0, ordinal + 1, 1, 2), .wins = false },
        .{ .header = testHeader(lba, file.FLAG_FILLED, ordinal + buffers, 1, 2), .wins = false },
        .{ .header = testHeader(lba, 0, ordinal, 1, 2), .wins = false },
        .{ .header = testHeader(100, file.FLAG_FILLED, ordinal, 1, 2), .wins = false },
        .{ .header = testHeader(lba + 1, 0, ordinal, 1, 2), .wins = false },
        .{ .header = testHeader(0, 0, 0, 0, 0), .wins = false },
    };

    for (cases) |case| {
        area.headers[slot] = case.header;
        @memset(slot_data, 0xCC);

        try testing.expectEqual(
            case.wins,
            file.batteryWins(&area.headers[slot], ordinal, lba, valid_prefix),
        );
        const result = file.applyTailOverlay(area, lba, &parsed, &tail);
        if (case.wins) {
            try testing.expectEqual(file.TailOverlay.battery_kept, result);
            try testing.expectEqual(case.header, area.headers[slot]);
            try testing.expectEqual(@as(u8, 0xCC), slot_data[0]);
        } else {
            try testing.expectEqual(file.TailOverlay.applied, result);
            try testing.expectEqual(@as(u32, valid_prefix), area.headers[slot].data_len);
            try testing.expectEqual(@as(u32, 0), area.headers[slot].flags);
            try testing.expectEqual(ordinal, area.headers[slot].buffer_seq);
            try testing.expectEqual(@as(u32, 0x1111), area.headers[slot].crc_running);
            try testing.expectEqual(@as(u128, 0x2222), area.headers[slot].last_state);
            try testing.expectEqualSlices(u8, tail[0..valid_prefix], slot_data[0..valid_prefix]);
            try testing.expectEqual(@as(u8, 0xCC), slot_data[valid_prefix]);
        }
    }
}

test "overlay replaces exactly P bytes, zeroes adoption fields, and is idempotent" {
    const page = std.heap.pageSize();
    const buffers: u32 = 4;
    const lba: u32 = tail_lba;
    const stride = file.areaStride(buffers, lba, page);
    const bytes = try openTestBattery(testing.allocator, lba, null, 1, stride, page);
    defer closeTestBattery(testing.allocator, lba, null, bytes, page);
    const area = file.Area.init(bytes, buffers, lba);

    const ordinal: u64 = 2;
    const valid_prefix: u32 = 120;
    const parsed = testTailParse(ordinal, valid_prefix, 0x3333, 0x4444, .{
        .crc_running = 0x5555,
        .last_state = 0x6666,
    });
    const slot = file.bufferIdx(ordinal, buffers);
    const slot_data = area.data[slot * @as(usize, lba) ..][0..lba];

    // A stale line carrying adoption garbage and an old prefix in the data.
    area.headers[slot] = .{
        .data_len = 130,
        .flags = file.FLAG_FILLED,
        .buffer_seq = ordinal + 17,
        .crc_running = 0xDEAD,
        .snapshot_in_progress = 1,
        .new_wal_buffer_idx = 7,
        .last_state = 0xBEEF,
        .target_state = 0xCAFE,
        ._pad_tail = @splat(0xFF),
    };
    @memset(slot_data, 0xCC);

    var tail: [200]u8 = undefined;
    for (&tail, 0..) |*byte, i| byte.* = @truncate(i * 5 + 3);

    try testing.expectEqual(file.TailOverlay.applied, file.applyTailOverlay(area, lba, &parsed, &tail));
    const header = area.headers[slot];
    try testing.expectEqual(@as(u32, valid_prefix), header.data_len);
    try testing.expectEqual(@as(u32, 0), header.flags);
    try testing.expectEqual(ordinal, header.buffer_seq);
    try testing.expectEqual(@as(u32, 0x3333), header.crc_running);
    try testing.expectEqual(@as(u128, 0x4444), header.last_state);
    try testing.expectEqual(@as(u8, 0), header.snapshot_in_progress);
    try testing.expectEqual(@as(u16, 0), header.new_wal_buffer_idx);
    try testing.expectEqual(@as(u128, 0), header.target_state);
    for (header._pad_tail) |byte| try testing.expectEqual(@as(u8, 0), byte);
    // Exactly P bytes were copied; bytes beyond data_len are untouched.
    try testing.expectEqualSlices(u8, tail[0..valid_prefix], slot_data[0..valid_prefix]);
    for (slot_data[valid_prefix..]) |byte| try testing.expectEqual(@as(u8, 0xCC), byte);

    // Repeated startup with no new writes is a no-op even if handed other
    // file bytes.
    var other_tail: [200]u8 = undefined;
    @memset(&other_tail, 0xEE);
    try testing.expectEqual(
        file.TailOverlay.battery_kept,
        file.applyTailOverlay(area, lba, &parsed, &other_tail),
    );
    try testing.expectEqual(header, area.headers[slot]);
    try testing.expectEqualSlices(u8, tail[0..valid_prefix], slot_data[0..valid_prefix]);
}

test "P == 0 overlays a terminator, keeps a valid terminator, and is idempotent" {
    const page = std.heap.pageSize();
    const buffers: u32 = 4;
    const lba: u32 = tail_lba;
    const stride = file.areaStride(buffers, lba, page);
    const bytes = try openTestBattery(testing.allocator, lba, null, 1, stride, page);
    defer closeTestBattery(testing.allocator, lba, null, bytes, page);
    const area = file.Area.init(bytes, buffers, lba);

    const ordinal: u64 = 3;
    const parsed = testTailParse(ordinal, 0, 0x7777, 0x8888, .{
        .crc_running = 0x9999,
        .last_state = 0xAAAA,
    });
    const slot = file.bufferIdx(ordinal, buffers);
    const slot_data = area.data[slot * @as(usize, lba) ..][0..lba];

    // A stale zero line at a nonzero ordinal is stale, not a terminator, and
    // loses to the file's P == 0 terminator. No data bytes are touched.
    area.headers[slot] = std.mem.zeroes(file.BufferHeader);
    @memset(slot_data, 0x5A);
    const empty: [0]u8 = .{};
    try testing.expectEqual(file.TailOverlay.applied, file.applyTailOverlay(area, lba, &parsed, &empty));
    const header = area.headers[slot];
    try testing.expectEqual(@as(u32, 0), header.data_len);
    try testing.expectEqual(@as(u32, 0), header.flags);
    try testing.expectEqual(ordinal, header.buffer_seq);
    try testing.expectEqual(@as(u32, 0x7777), header.crc_running);
    try testing.expectEqual(@as(u128, 0x8888), header.last_state);
    for (slot_data) |byte| try testing.expectEqual(@as(u8, 0x5A), byte);

    // The synthesized terminator now satisfies extent 0 >= 0: repeated overlay
    // is a no-op.
    try testing.expectEqual(file.TailOverlay.battery_kept, file.applyTailOverlay(area, lba, &parsed, &empty));
    try testing.expectEqual(header, area.headers[slot]);

    // An existing valid same-ordinal terminator with a different chain is
    // preserved: the battery wins at P == 0.
    const kept = testHeader(0, 0, ordinal, 0x1234, 0x5678);
    area.headers[slot] = kept;
    @memset(slot_data, 0x6B);
    try testing.expectEqual(file.TailOverlay.battery_kept, file.applyTailOverlay(area, lba, &parsed, &empty));
    try testing.expectEqual(kept, area.headers[slot]);
    for (slot_data) |byte| try testing.expectEqual(@as(u8, 0x6B), byte);

    // At P == 0 a valid full or non-empty tail also wins; a torn line and a
    // foreign ordinal lose.
    const p0_cases = [_]struct { header: file.BufferHeader, wins: bool }{
        .{ .header = testHeader(lba, file.FLAG_FILLED, ordinal, 1, 2), .wins = true },
        .{ .header = testHeader(10, 0, ordinal, 1, 2), .wins = true },
        .{ .header = testHeader(0, 0, ordinal + 1, 1, 2), .wins = false },
        .{ .header = testHeader(lba, 0, ordinal, 1, 2), .wins = false },
    };
    for (p0_cases) |case| {
        area.headers[slot] = case.header;
        @memset(slot_data, 0x7C);
        const result = file.applyTailOverlay(area, lba, &parsed, &empty);
        if (case.wins) {
            try testing.expectEqual(file.TailOverlay.battery_kept, result);
            try testing.expectEqual(case.header, area.headers[slot]);
        } else {
            try testing.expectEqual(file.TailOverlay.applied, result);
            try testing.expectEqual(@as(u32, 0), area.headers[slot].data_len);
            try testing.expectEqual(ordinal, area.headers[slot].buffer_seq);
            try testing.expectEqual(@as(u32, 0x7777), area.headers[slot].crc_running);
            try testing.expectEqual(@as(u128, 0x8888), area.headers[slot].last_state);
        }
        for (slot_data) |byte| try testing.expectEqual(@as(u8, 0x7C), byte);
    }
}

test "T == 0 performs no tail overlay and leaves the battery untouched" {
    const page = std.heap.pageSize();
    const buffers: u32 = 4;
    const lba: u32 = tail_lba;
    const stride = file.areaStride(buffers, lba, page);
    const bytes = try openTestBattery(testing.allocator, lba, null, 1, stride, page);
    defer closeTestBattery(testing.allocator, lba, null, bytes, page);
    const area = file.Area.init(bytes, buffers, lba);

    var header = testHeader(200, 0, 2, 0x1234, 0x5678);
    header.snapshot_in_progress = 1;
    area.headers[2] = header;
    @memset(area.data[2 * @as(usize, lba) ..][0..lba], 0x3C);

    const parsed = file.TailParse{
        .size = 2 * @as(u64, lba),
        .remainder = 0,
        .base = 2 * @as(u64, lba),
        .ordinal = 2,
        .valid_prefix = 0,
        .crc_running = 0,
        .last_state = 0x1111,
        .entry = .{ .crc_running = 0, .last_state = 0x1234 },
        .base_chain = .{ .crc_running = 0, .last_state = 0x1111 },
    };
    const tail: [0]u8 = .{};
    try testing.expectEqual(file.TailOverlay.no_tail, file.applyTailOverlay(area, lba, &parsed, &tail));
    try testing.expectEqual(header, area.headers[2]);
    for (area.data[2 * @as(usize, lba) ..][0..lba]) |byte| {
        try testing.expectEqual(@as(u8, 0x3C), byte);
    }
}

test "batteryless walk recovers the T > 0 tail frontier and cursor" {
    const page = std.heap.pageSize();
    const buffers: u32 = 4;
    const lba: u32 = tail_lba;
    const stride = file.areaStride(buffers, lba, page);
    const bytes = try openTestBattery(testing.allocator, lba, null, 1, stride, page);
    defer closeTestBattery(testing.allocator, lba, null, bytes, page);
    const area = file.Area.init(bytes, buffers, lba);
    const wal_cfg: config.Wal = .{
        .shmem = .{ .dir = "wal", .shm = "shm", .buffers = buffers, .lba = .{ .raw = lba } },
    };
    const tag: u128 = 0x1234;

    // The overlay has already placed the tail line at ordinal 1; the battery
    // has no terminator/frontier of its own anywhere.
    area.headers[1] = testHeader(23, 0, 1, 0xAAAA, 0x2222);
    @memset(area.data[1 * @as(usize, lba) ..][0..23], 0x5A);

    const parsed = file.TailParse{
        .size = lba + 23,
        .remainder = 23,
        .base = lba,
        .ordinal = 1,
        .valid_prefix = 23,
        .crc_running = 0xAAAA,
        .last_state = 0x2222,
        .entry = .{ .crc_running = 0, .last_state = tag },
        .base_chain = .{ .crc_running = 0xBBBB, .last_state = 0x1111 },
    };

    var writer = file.WalWriteFile.init(.{}, area, wal_cfg, 0, 0, tag);
    writer.recovery = file.frontierRecovery(&parsed);
    try writer.walk(parsed.size);

    try testing.expectEqual(@as(u64, 1), writer.flushed_upto);
    try testing.expectEqual(@as(u64, 1), writer.current);
    try testing.expectEqual(@as(u32, 23), writer.cursor);
    try testing.expectEqual(@as(u128, 0x2222), writer.head);
    try testing.expectEqual(@as(u32, 0xBBBB), writer.flushed_crc);
    try testing.expectEqual(@as(u128, 0x1111), writer.flushed_state);
    try testing.expectEqual(testHeader(23, 0, 1, 0xAAAA, 0x2222), area.headers[1]);

    var op: [4]u8 = .{ 'a', 'b', 'c', 'd' };
    const framed = try file.encodeRecord(testing.allocator, 0x2223, &op);
    defer testing.allocator.free(framed);
    try writer.write(0x2223, 0x2222, &op);
    try testing.expectEqual(@as(u128, 0x2223), writer.head);
    try testing.expectEqual(
        blog.crc32c.composedCrc32C(0xAAAA, framed),
        area.headers[1].crc_running,
    );
}

test "batteryless walk recovers a T == 0 aligned end and chains from it" {
    const page = std.heap.pageSize();
    const buffers: u32 = 4;
    const lba: u32 = tail_lba;
    const stride = file.areaStride(buffers, lba, page);
    const bytes = try openTestBattery(testing.allocator, lba, null, 1, stride, page);
    defer closeTestBattery(testing.allocator, lba, null, bytes, page);
    const area = file.Area.init(bytes, buffers, lba);
    const wal_cfg: config.Wal = .{
        .shmem = .{ .dir = "wal", .shm = "shm", .buffers = buffers, .lba = .{ .raw = lba } },
    };
    const tag: u128 = 0x4321;

    const parsed = file.TailParse{
        .size = 2 * @as(u64, lba),
        .remainder = 0,
        .base = 2 * @as(u64, lba),
        .ordinal = 2,
        .valid_prefix = 0,
        .crc_running = 0xCCCC,
        .last_state = 0x3333,
        .entry = .{ .crc_running = 0, .last_state = tag },
        .base_chain = .{ .crc_running = 0xDDDD, .last_state = 0x3333 },
    };

    var writer = file.WalWriteFile.init(.{}, area, wal_cfg, 0, 0, tag);
    writer.recovery = file.frontierRecovery(&parsed);
    try writer.walk(parsed.size);

    try testing.expectEqual(@as(u64, 2), writer.flushed_upto);
    try testing.expectEqual(@as(u64, 2), writer.current);
    try testing.expectEqual(@as(u32, 0), writer.cursor);
    try testing.expectEqual(@as(u128, 0x3333), writer.head);
    try testing.expectEqual(@as(u32, 0xDDDD), writer.flushed_crc);
    try testing.expectEqual(@as(u128, 0x3333), writer.flushed_state);
    try testing.expectEqual(testHeader(0, 0, 2, 0xDDDD, 0x3333), area.headers[2]);

    var op: [5]u8 = .{ 'h', 'e', 'l', 'l', 'o' };
    const framed = try file.encodeRecord(testing.allocator, 0x3334, &op);
    defer testing.allocator.free(framed);
    try writer.write(0x3334, 0x3333, &op);
    try testing.expectEqual(@as(u128, 0x3334), writer.head);
    try testing.expectEqual(
        blog.crc32c.composedCrc32C(0xDDDD, framed),
        area.headers[2].crc_running,
    );
}

test "batteryless walk ignores an uninitialized ordinal-0 line and uses recovery" {
    const page = std.heap.pageSize();
    const buffers: u32 = 4;
    const lba: u32 = tail_lba;
    const stride = file.areaStride(buffers, lba, page);
    const bytes = try openTestBattery(testing.allocator, lba, null, 1, stride, page);
    defer closeTestBattery(testing.allocator, lba, null, bytes, page);
    const area = file.Area.init(bytes, buffers, lba);
    const wal_cfg: config.Wal = .{
        .shmem = .{ .dir = "wal", .shm = "shm", .buffers = buffers, .lba = .{ .raw = lba } },
    };
    const tag: u128 = 0x44;

    // Ordinal 1 is the first nonzero frontier: an all-zero ordinal-0 slot is
    // foreign, not this file's preceding terminator.
    const parsed = file.TailParse{
        .size = lba,
        .remainder = 0,
        .base = lba,
        .ordinal = 1,
        .valid_prefix = 0,
        .crc_running = 0,
        .last_state = 0x5555,
        .entry = .{ .crc_running = 0, .last_state = tag },
        .base_chain = .{ .crc_running = 0xABCD, .last_state = 0x5555 },
    };
    var writer = file.WalWriteFile.init(.{}, area, wal_cfg, 0, 0, tag);
    writer.recovery = file.frontierRecovery(&parsed);
    try writer.walk(parsed.size);
    try testing.expectEqual(@as(u64, 1), writer.current);
    try testing.expectEqual(@as(u32, 0), writer.cursor);
    try testing.expectEqual(@as(u128, 0x5555), writer.head);
    try testing.expectEqual(@as(u32, 0xABCD), writer.flushed_crc);
    try testing.expectEqual(@as(u128, 0x5555), writer.flushed_state);
}

test "a valid battery header wins over file recovery" {
    const page = std.heap.pageSize();
    const buffers: u32 = 4;
    const lba: u32 = tail_lba;
    const stride = file.areaStride(buffers, lba, page);
    const bytes = try openTestBattery(testing.allocator, lba, null, 1, stride, page);
    defer closeTestBattery(testing.allocator, lba, null, bytes, page);
    const area = file.Area.init(bytes, buffers, lba);
    const wal_cfg: config.Wal = .{
        .shmem = .{ .dir = "wal", .shm = "shm", .buffers = buffers, .lba = .{ .raw = lba } },
    };
    const tag: u128 = 0x44;

    const parsed = file.TailParse{
        .size = 2 * @as(u64, lba),
        .remainder = 0,
        .base = 2 * @as(u64, lba),
        .ordinal = 2,
        .valid_prefix = 0,
        .crc_running = 0,
        .last_state = 0x8888,
        .entry = .{ .crc_running = 0, .last_state = tag },
        .base_chain = .{ .crc_running = 0x9999, .last_state = 0x8888 },
    };

    // The frontier's own terminator wins.
    area.headers[2] = testHeader(0, 0, 2, 0x1234, 0x7777);
    var writer = file.WalWriteFile.init(.{}, area, wal_cfg, 0, 0, tag);
    writer.recovery = file.frontierRecovery(&parsed);
    try writer.walk(parsed.size);
    try testing.expectEqual(@as(u128, 0x7777), writer.head);
    try testing.expectEqual(@as(u32, 0x1234), writer.flushed_crc);
    try testing.expectEqual(@as(u128, 0x7777), writer.flushed_state);
    try testing.expectEqual(testHeader(0, 0, 2, 0x1234, 0x7777), area.headers[2]);

    // The preceding ordinal's terminator chain wins when the frontier slot is
    // stale.
    @memset(std.mem.sliceAsBytes(area.headers), 0);
    area.headers[1] = testHeader(0, 0, 1, 0x5555, 0x6666);
    @memset(area.data[1 * @as(usize, lba) ..][0..lba], 0x33);
    writer = file.WalWriteFile.init(.{}, area, wal_cfg, 0, 0, tag);
    writer.recovery = file.frontierRecovery(&parsed);
    try writer.walk(parsed.size);
    const prev_data = area.data[1 * @as(usize, lba) ..][0..lba];
    const expected_crc = blog.crc32c.composedCrc32C(0x5555, prev_data);
    try testing.expectEqual(@as(u128, 0x6666), writer.head);
    try testing.expectEqual(expected_crc, writer.flushed_crc);
    try testing.expectEqual(@as(u128, 0x6666), writer.flushed_state);
    try testing.expectEqual(testHeader(0, 0, 2, expected_crc, 0x6666), area.headers[2]);
}

test "the snapshot leaf mirrors the wal leaf" {
    const allocator = testing.allocator;

    const snap = try file.snapshotPath(allocator, "/root/index.3", 2, 7, 0xDEADBEEF);
    defer allocator.free(snap);
    try testing.expectEqualStrings(
        "/root/index.3/snapshot.2.7.000000000000000000000000deadbeef",
        snap,
    );

    const wal_leaf = try file.walPath(allocator, "/root/index.3", 2, 7, 0xDEADBEEF);
    defer allocator.free(wal_leaf);

    // Equal tags pair the two names: their 32-hex tails are byte-equal.
    const tag = file.walTagFromPath(wal_leaf) orelse return error.UnparsedTag;
    try testing.expectEqual(@as(u128, 0xDEADBEEF), tag);
    try testing.expectEqualStrings(wal_leaf[wal_leaf.len - 32 ..], snap[snap.len - 32 ..]);

    // A same-tag retry renders byte-equal names, so it truncates its own
    // orphan instead of leaving a second one behind.
    const again = try file.snapshotPath(allocator, "/root/index.3", 2, 7, 0xDEADBEEF);
    defer allocator.free(again);
    try testing.expectEqualStrings(snap, again);
}

test "walTagFromPath round-trips every edge of the state range" {
    const allocator = testing.allocator;
    const tags = [_]u128{ 0, 1, 0x2000, 0xDEADBEEF, std.math.maxInt(u128) };
    for (tags) |tag| {
        const path = try file.walPath(allocator, "wal", 255, 65535, tag);
        defer allocator.free(path);
        try testing.expectEqual(tag, file.walTagFromPath(path) orelse return error.UnparsedTag);
    }
}

test "walTagFromPath rejects every other spelling" {
    const rejected = [_][]const u8{
        // The snapshot leaf is the other stem.
        "wal/snapshot.0.0.000000000000000000000000deadbeef",
        // Too short and too long.
        "wal/wal.0.0.deadbeef",
        "wal/wal.0.0.0000000000000000000000000deadbeef",
        // Non-hex and uppercase digits.
        "wal/wal.0.0.000000000000000000000000deadbeeg",
        "wal/wal.0.0.000000000000000000000000DEADBEEF",
        // No leaf at all.
        "wal",
        "",
    };
    for (rejected) |path| try testing.expectEqual(null, file.walTagFromPath(path));
}
