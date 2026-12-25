//! Snapshot transfer primitives shared by the requester and responder.
//!
//! The snapshot stream carries one fixed 27-byte little-endian header first,
//! then dump bytes split into chunks of at most `cluster_transport.CHUNK_DATA_MAX`
//! bytes, and finally one empty `.log` chunk terminating the transfer. This
//! module owns the header codec, the transfer constants, the zero-copy dump
//! chunk cursor and the pure header validation the receiver runs before it
//! allocates a dump buffer. The wire payload codecs, `cluster_transport.VERSION`
//! and the snapshot dump format are untouched.

const std = @import("std");
const posix = std.posix;

const binary = @import("binary.zig");
const cluster_transport = @import("cluster_transport.zig");
const consensus_driver = @import("consensus_driver.zig");
const res_handle = @import("resources_handle.zig");
const resources = @import("resources.zig");
const state = @import("state.zig");
const wal = @import("wal.zig");

/// The fixed size of the snapshot header on the wire:
/// `host_idx: u8`, `index_idx: u16`, `state: u128`, `dump_len: u64`.
pub const HEADER_LEN: usize = 27;

/// The largest dump byte count one `.snapshot` response carries. It is the
/// existing transport chunk limit, not a new protocol constant.
pub const DUMP_CHUNK_MAX: usize = cluster_transport.CHUNK_DATA_MAX;

/// A `.snapshot` response arm is never final; only the terminating empty `.log`
/// chunk is final.
pub const SNAPSHOT_FINAL: bool = false;

/// The phases of one snapshot transfer. `header` carries the fixed header,
/// `data` carries dump bytes and `final_log` is the empty terminating `.log`
/// chunk.
pub const Phase = enum { header, data, final_log };

/// The snapshot header carried by the first `.snapshot` response.
pub const Header = struct {
    host_idx: u8,
    index_idx: u16,
    state: u128,
    dump_len: u64,
};

/// The header's fixed wire offsets, packed without alignment padding.
const host_offset: usize = 0;
const index_offset: usize = 1;
const state_offset: usize = 3;
const dump_len_offset: usize = 19;

comptime {
    std.debug.assert(HEADER_LEN == 27);
    std.debug.assert(DUMP_CHUNK_MAX == 4063);
    std.debug.assert(HEADER_LEN == 1 + 2 + 16 + 8);
    std.debug.assert(host_offset + 1 == index_offset);
    std.debug.assert(index_offset + 2 == state_offset);
    std.debug.assert(state_offset + 16 == dump_len_offset);
    std.debug.assert(dump_len_offset + 8 == HEADER_LEN);
}

/// Encodes `header` little-endian at `dst[0..HEADER_LEN]` and returns the
/// header length. A destination shorter than the fixed header is
/// `error.BufferTooSmall`; extra destination capacity is left untouched.
pub fn encodeHeader(dst: []u8, header: Header) binary.Error!usize {
    if (dst.len < HEADER_LEN) return error.BufferTooSmall;
    _ = try binary.putScalar(dst[host_offset..][0..1], header.host_idx);
    _ = try binary.putScalar(dst[index_offset..][0..2], header.index_idx);
    _ = try binary.putU128(dst[state_offset..][0..16], header.state);
    _ = try binary.putScalar(dst[dump_len_offset..][0..8], header.dump_len);
    return HEADER_LEN;
}

/// Strictly decodes a snapshot header. Short input is `error.TruncatedInput`
/// and any trailing byte after the 27-byte header is `error.TrailingBytes`.
pub fn decodeHeader(src: []const u8) binary.Error!Header {
    if (src.len < HEADER_LEN) return error.TruncatedInput;
    if (src.len > HEADER_LEN) return error.TrailingBytes;
    return .{
        .host_idx = try binary.getScalar(u8, src[host_offset..][0..1]),
        .index_idx = try binary.getScalar(u16, src[index_offset..][0..2]),
        .state = try binary.getU128(src[state_offset..][0..16]),
        .dump_len = try binary.getScalar(u64, src[dump_len_offset..][0..8]),
    };
}

/// A `.snapshot` response chunk: the fixed header or dump bytes. The arm always
/// has `final = false`, as the transport enforces too.
pub fn snapshotDelivery(data: []const u8) cluster_transport.SnapshotDelivery {
    return .{ .snapshot = .{ .data = data, .final = SNAPSHOT_FINAL } };
}

/// The one terminating `.log` chunk: empty and final.
pub fn finalLogDelivery() cluster_transport.SnapshotDelivery {
    return .{ .log = .{ .data = &.{}, .final = true } };
}

/// Whether a header names the target pair and whether `received_len` bytes can
/// belong to a transfer of `header.dump_len` bytes.
pub const HeaderError = error{
    HostMismatch,
    IndexMismatch,
    LengthMismatch,
    Overflow,
};

/// Pure validation of a decoded header against the target pair and the bytes
/// received so far. It reads no allocator, so an invalid combination is
/// rejected before any dump buffer is allocated. `received_len` may be less
/// than `dump_len` mid-transfer; it may never exceed it.
pub fn validateHeader(
    header: Header,
    target_host_idx: u8,
    target_index_idx: u16,
    received_len: usize,
) HeaderError!void {
    if (header.host_idx != target_host_idx) return error.HostMismatch;
    if (header.index_idx != target_index_idx) return error.IndexMismatch;
    try validateReceivedLength(header, received_len);
}

/// Checks that `received_len` bytes do not exceed the declared dump length.
pub fn validateReceivedLength(header: Header, received_len: usize) HeaderError!void {
    if (header.dump_len > @as(u64, std.math.maxInt(usize))) return error.Overflow;
    const received: u64 = std.math.cast(u64, received_len) orelse return error.Overflow;
    if (received > header.dump_len) return error.LengthMismatch;
}

/// Checks that `received_len` is exactly the declared dump length, the
/// completion check run after the last data chunk.
pub fn validateCompleteLength(header: Header, received_len: usize) HeaderError!void {
    try validateReceivedLength(header, received_len);
    const received: u64 = std.math.cast(u64, received_len) orelse return error.Overflow;
    if (received != header.dump_len) return error.LengthMismatch;
}

/// The failures of the zero-copy dump cursor. `OffsetPastDump` is an offset
/// beyond `dump_len`, `LengthMismatch` is a sliced buffer whose size disagrees
/// with the declared dump length, and `Overflow` is a checked arithmetic carry.
pub const DumpError = error{
    OffsetPastDump,
    LengthMismatch,
    Overflow,
};

/// One zero-copy dump chunk. `bytes` borrows the caller's dump slice; sending
/// it and then assigning `next_offset` to the cursor never copies the dump.
pub const DumpChunk = struct {
    offset: u64,
    bytes: []const u8,
    next_offset: u64,
};

/// Splits a dump into `DUMP_CHUNK_MAX`-byte slices without mutating the cursor:
/// the caller advances only after the chunk has been sent successfully. The
/// first chunk is the header's, so a dump slice always starts at offset 0.
pub const DumpCursor = struct {
    dump_len: u64,
    offset: u64 = 0,

    pub fn init(dump_len: u64) DumpCursor {
        return .{ .dump_len = dump_len, .offset = 0 };
    }

    /// Bytes of the dump not yet sent.
    pub fn remaining(self: *const DumpCursor) u64 {
        if (self.offset >= self.dump_len) return 0;
        return self.dump_len - self.offset;
    }

    /// Whether every dump byte has been sent and the final `.log` chunk is due.
    pub fn done(self: *const DumpCursor) bool {
        return self.offset == self.dump_len;
    }

    /// How many bytes the next data chunk carries: 0 at the end, otherwise at
    /// most `DUMP_CHUNK_MAX`.
    pub fn nextLen(self: *const DumpCursor) DumpError!usize {
        if (self.offset > self.dump_len) return error.OffsetPastDump;
        const left = self.dump_len - self.offset;
        return std.math.cast(usize, @min(left, @as(u64, DUMP_CHUNK_MAX))) orelse error.Overflow;
    }

    /// Advances past a successfully sent chunk. The addition is checked and
    /// may not run past `dump_len`.
    pub fn advance(self: *DumpCursor, amount: usize) DumpError!void {
        if (self.offset > self.dump_len) return error.OffsetPastDump;
        const next = std.math.add(u64, self.offset, amount) catch return error.Overflow;
        if (next > self.dump_len) return error.LengthMismatch;
        self.offset = next;
    }
};

/// The zero-copy next chunk of `dump`, or `null` once `cursor` is at the exact
/// dump end. `dump.len` must equal `cursor.dump_len`; the returned slice
/// borrows `dump` and the cursor is not modified.
pub fn nextDumpChunk(dump: []const u8, cursor: DumpCursor) DumpError!?DumpChunk {
    const declared = std.math.cast(usize, cursor.dump_len) orelse return error.Overflow;
    if (dump.len != declared) return error.LengthMismatch;
    if (cursor.offset > cursor.dump_len) return error.OffsetPastDump;
    if (cursor.offset == cursor.dump_len) return null;

    const start = std.math.cast(usize, cursor.offset) orelse return error.Overflow;
    const len = try cursor.nextLen();
    const end = std.math.add(usize, start, len) catch return error.Overflow;
    if (end > dump.len) return error.LengthMismatch;
    const next = std.math.add(u64, cursor.offset, len) catch return error.Overflow;
    return .{
        .offset = cursor.offset,
        .bytes = dump[start..end],
        .next_offset = next,
    };
}

// ============================================================================
// Test-only builders
// ============================================================================

/// One record the test WAL tail builder writes into a tagged pair WAL.
///
/// `status` is `.committed` or `.rejected` for a decided record and `.none`
/// for an undecided tail record.
pub const TestWalRecord = struct {
    slice: u128,
    position: u64,
    status: wal.ConsensusStatus = .none,
    op: consensus_driver.LogOp = .nop,
};

/// Test-only: renders one valid registry line exactly as `rewriteRegistry`
/// does, newline included.
pub fn testRegistryLine(
    allocator: std.mem.Allocator,
    host_idx: u8,
    snapshot_path: []const u8,
    wal_path: []const u8,
    state_id: u128,
) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"host_idx\":{d},\"snapshot_path\":\"{s}\",\"wal_path\":\"{s}\",\"state\":{d}}}\n",
        .{ host_idx, snapshot_path, wal_path, state_id },
    );
}

/// Test-only: encodes `st` and its consensus sections into a fresh dump with
/// the production `dumpIndexState`. The returned bytes use the state's own
/// allocator (`st.replay_queue.allocator`). `persisted` may be null for an
/// empty consensus section.
pub fn testSnapshotDump(
    ctrl: *resources.Controller,
    st: *const state.IndexState,
    persisted: ?*const state.LogPersisted,
) ![]u8 {
    const allocator = st.replay_queue.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const empty: state.LogPersisted = .{};
    try ctrl.dumpIndexState(st, persisted orelse &empty, &out);
    return try out.toOwnedSlice(allocator);
}

/// Test-only: creates or truncates the tagged pair WAL for
/// `(host_idx, index_idx, tag)` and writes `records` as tagged consensus
/// record entries, flushing every filled buffer to the file. The live tail
/// follows the production WAL rule and stays in the pair's battery area until
/// a buffer fills, so readers opened through the controller see it.
pub fn testWriteWalTail(
    ctrl: *resources.Controller,
    host_idx: u8,
    index_idx: u16,
    tag: u128,
    records: []const TestWalRecord,
) !void {
    const pair = wal.areaIndex(host_idx, index_idx, ctrl.cfg.wal.hosts());
    if (ctrl.wal_writers[pair]) |existing| {
        if (!existing.isQuiet()) return error.WalWriterNotQuiet;
        ctrl.closeWalWrite(pair, existing);
    }

    try ctrl.ensureIndexDir(index_idx);
    const dir = try ctrl.indexDirPath(index_idx);
    defer ctrl.allocator.free(dir);
    const path = try wal.walPath(ctrl.allocator, dir, host_idx, index_idx, tag);
    defer ctrl.allocator.free(path);

    const area = try ctrl.walArea(pair);
    wal.mintArea(area, ctrl.cfg.wal.buffers(), ctrl.cfg.wal.lba(), tag, wal.modeOf(ctrl.cfg.wal));
    try truncateWalFile(path);

    const writer = try ctrl.walOpenWrite(host_idx, index_idx, tag);
    defer ctrl.closeWalWrite(pair, writer);

    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    for (records) |record| {
        var bw = binary.Writer.init(&body_buf);
        try consensus_driver.encodeLogBody(&bw, record.op, null);
        _ = try wal.appendConsensusRecord(ctrl.allocator, writer, .{
            .kind = .record,
            .slice = record.slice,
            .position = record.position,
            .status = record.status,
            .body = body_buf[0..bw.pos],
        });
        flushWriterSync(writer);
    }
    flushWriterSync(writer);
}

fn truncateWalFile(path: [:0]const u8) !void {
    const fd_raw = std.os.linux.open(path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .TRUNC = true,
        .DIRECT = true,
    }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    _ = std.os.linux.close(@intCast(fd_raw));
}

fn flushWriterSync(writer: *wal.WalWriteFile) void {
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

comptime {
    if (@import("builtin").is_test) {
        @import("snapshot_transfer_test.zig").run(@This());
    }
}
