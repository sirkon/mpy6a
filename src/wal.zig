//! Write-ahead log: the battery layout, the file naming and the writer.
//!
//! Stages A to E of designs/wal-steps.md: the format constants, the
//! `BufferHeader` control line, the record framing, the block framing and its
//! CRC, the pair/area partition math, the path convention, the writer's
//! admission and copy pipeline over the battery, the stream-driven flush with
//! its stop and its `drain`, and PMEM mode — the battery's publishes through
//! `barrier.zig` and the recovery walk a reopen resumes from. A battery is
//! persistent in both modes: the walk is the one recovery path. The read path
//! lands in the later stages; the format core stays pure — no descriptor, no
//! battery, no ring — and only the writer reaches the ring.
//!
//! The specification is designs/wal-impl.md: §2 for the battery, §3 for the
//! write path, §5 for the read path. One index — a mirror included — owns one
//! WAL file per data set, and a pair `(host_idx, index_idx)` owns one battery
//! area for as long as its index thread lives.

const std = @import("std");
const posix = std.posix;
const blog = @import("blog");
const binary = @import("binary.zig");
const zigring = @import("zigring");
const config = @import("config.zig");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");
const slots = @import("slots.zig");
const barrier = @import("barrier.zig");

/// WAL block: the CRC unit. Records never cross one.
pub const BLOCK: usize = 1 << 20;

/// The block's last bytes hold its running CRC32C.
pub const CRC_LEN: usize = 4;

/// Bytes of a block available to records: `1 MiB - 4`.
pub const BLOCK_CONTENT: usize = BLOCK - CRC_LEN;

/// Size of one `BufferHeader`, one cache line.
pub const HEADER: usize = 64;

/// CRC32C register seed and final XOR, in the reflected Castagnoli convention
/// blog implements: the raw register starts at this value and the result is
/// XORed with it.
///
/// `blog.crc32c` applies both unconditionally, so the value a *fold* starts a
/// block from is `0` — the CRC of an empty prefix — not this constant. Handing
/// the seed to `blog.crc32c.composedCrc32C` would cancel the register init
/// instead of applying it once, and the block's stored CRC would stop matching
/// the whole-block `hardwareCrc32C` the reader verifies with.
pub const crc_seed: u32 = 0xFFFFFFFF;

/// Bit 0 of `BufferHeader.flags`: the buffer holds committed bytes.
pub const FLAG_FILLED: u32 = 1;

/// One buffer's control line: exactly 64 bytes, so one publish is one cache
/// line write and is atomic in practice.
///
/// The field order is pinned by designs/wal-impl.md §2; the adoption fields
/// fill the old pads without growing the line.
pub const BufferHeader = extern struct {
    /// Valid bytes; the full LBA when filled, `0` for the zero-terminator.
    data_len: u32,
    /// Bit 0 = filled.
    flags: u32,
    /// Absolute ordinal of the buffer: its file position divided by the LBA.
    buffer_seq: u64,
    /// Running CRC32C of the open block at this buffer's committed extent.
    crc_running: u32,
    /// The adoption mark: set only on a pair area's control line, zero forever
    /// on every ring line (designs/SNAPSHOTS.md §2.2).
    snapshot_in_progress: u8,
    /// The temp ring a migrating pair's new writer runs on.
    new_wal_buffer_idx: u16,
    /// The `state_idx` of the last record ending in this committed extent.
    ///
    /// The pinned layout puts it right after the adoption fields, at offset 24,
    /// which is only 8-byte aligned; `align(8)` is what makes offset 24 and the
    /// 64-byte total coexist.
    last_state: u128 align(8),
    /// The migrating pair's tag: the state the adoption is replayed from.
    target_state: u128 align(8),
    _pad_tail: [8]u8,

    comptime {
        std.debug.assert(@sizeOf(BufferHeader) == HEADER);
        std.debug.assert(@offsetOf(BufferHeader, "snapshot_in_progress") == 20);
        std.debug.assert(@offsetOf(BufferHeader, "new_wal_buffer_idx") == 22);
        std.debug.assert(@offsetOf(BufferHeader, "last_state") == 24);
        std.debug.assert(@offsetOf(BufferHeader, "target_state") == 40);
    }
};

/// Everything the write path reports. `OutOfMemory` is added by the entry
/// points that allocate.
pub const WalError = error{
    WalFull,
    RecordTooLarge,
    WalGap,
    InvalidStateIdx,
    NoFreeSlots,
    RingFull,
    WalFaulted,
    WalOpen,
    OutOfMemory,
};

/// How the battery is backed.
pub const Mode = enum {
    shmem,
    pmem,

    /// Whether a publish needs a writeback and a fence to become durable. Only
    /// a NVDIMM mapping does; a tmpfs page is the storage itself.
    pub fn hardwareSync(self: Mode) bool {
        return self == .pmem;
    }
};

/// The mode a config block selects.
pub fn modeOf(wal_cfg: config.Wal) Mode {
    return switch (wal_cfg) {
        .shmem => .shmem,
        .pmem => .pmem,
    };
}

// ============================================================================
// Record framing
// ============================================================================

/// The framed length of a record carrying a `data_len`-byte op:
/// `state_idx` (16 LE bytes) + `uvarint(data_len)` + `data_len`.
pub fn framedLen(data_len: usize) usize {
    return 16 + binary.uvarintLen(data_len) + data_len;
}

/// Frames one record: `state_idx` as 16 little-endian bytes, the op's length as
/// a base-128 varint, then the op's bytes.
///
/// The floor is not stored — it is validation input, computed as the previous
/// record's state — and the WAL never looks inside an op, so the frame is the
/// whole format. The uvarint is the one `resources` implements; there is no
/// second copy here. The caller owns the result.
pub fn encodeRecord(allocator: std.mem.Allocator, state_idx: u128, data: []const u8) ![]u8 {
    const framed = try allocator.alloc(u8, framedLen(data.len));
    errdefer allocator.free(framed);

    std.mem.writeInt(u128, framed[0..16], state_idx, .little);
    const len_len = try binary.putUvarint(framed[16..], data.len);
    @memcpy(framed[16 + len_len ..][0..data.len], data);
    return framed;
}

/// Framing validation of the record at the front of `bytes`.
///
/// `len` is the framed length a walker advances by. A record whose bytes run
/// past the given extent is `CorruptInput`: a caller holding a possibly torn
/// tail compares the frame against its extent and drops the remainder rather
/// than parsing it, so a torn tail is a caller-side decision, not an error of
/// its own. `state_idx == 0` is the padding sentinel and the reserved empty
/// state, so it is refused as `InvalidStateIdx`.
pub fn decodeRecord(bytes: []const u8) !struct { state_idx: u128, op: []const u8, len: usize } {
    if (bytes.len < 16) return error.CorruptInput;

    const state_idx = std.mem.readInt(u128, bytes[0..16], .little);
    if (state_idx == 0) return error.InvalidStateIdx;

    const op_len = try binary.getUvarint(bytes[16..]);
    const start = 16 + op_len.len;
    if (op_len.value > bytes.len - start) return error.CorruptInput;

    const len: usize = @intCast(op_len.value);
    return .{ .state_idx = state_idx, .op = bytes[start..][0..len], .len = start + len };
}

// ============================================================================
// Block framing and checksums
// ============================================================================

/// The block an absolute offset falls in.
pub fn blockOf(offset: u64) u64 {
    return offset / BLOCK;
}

/// The offset's position inside its block.
pub fn inBlockOffset(offset: u64) usize {
    return @intCast(offset % BLOCK);
}

/// Content bytes left in the block from `offset` on: the room a record has
/// before the block has to be padded and closed.
///
/// The block's last `CRC_LEN` bytes are the CRC slot, not content. A caller
/// asks from a record's start, which is never inside the slot.
pub fn blockRemain(offset: u64) usize {
    const in_block = inBlockOffset(offset);
    std.debug.assert(in_block <= BLOCK_CONTENT);
    return BLOCK_CONTENT - in_block;
}

/// Whether the buffer boundary at `offset` also ends its block.
///
/// The config validates `1 MiB % lba == 0`, so the CRC slot always lands inside
/// the block's last buffer and every block close is also a buffer fill. That is
/// asserted in the tests instead of handled here.
pub fn closesBlock(offset: u64) bool {
    return offset != 0 and offset % BLOCK == 0;
}

// ============================================================================
// On-disk naming
// ============================================================================

/// Renders `wal.<host_idx>.<index_idx>.<state>` inside `dir`, with `state` as
/// 32 lowercase hex digits — symmetric with the snapshot convention.
///
/// The result is sentinel-terminated so it feeds `open`/`unlink` directly. The
/// tag is an ordered marker, not a content binding: `walTagFromPath` reads it
/// back for the adoption rule and the maintenance tool, while startup takes
/// the base state from the walk (designs/SNAPSHOTS.md §2.3).
pub fn walPath(
    allocator: std.mem.Allocator,
    dir: []const u8,
    host_idx: u8,
    index_idx: u16,
    state: u128,
) ![:0]u8 {
    return std.fmt.allocPrintSentinel(
        allocator,
        "{s}/wal.{d}.{d}.{x:0>32}",
        .{ dir, host_idx, index_idx, state },
        0,
    );
}

/// Renders `snapshot.<host_idx>.<index_idx>.<state>` inside `dir`, the leaf
/// symmetric with `walPath` (designs/SNAPSHOTS.md §2.3).
///
/// Equal tags pair the two names: `snapshot.h.i.X` belongs with
/// `wal.h.i.X`, and a same-tag retry truncates its own orphan.
pub fn snapshotPath(
    allocator: std.mem.Allocator,
    dir: []const u8,
    host_idx: u8,
    index_idx: u16,
    state: u128,
) ![:0]u8 {
    return std.fmt.allocPrintSentinel(
        allocator,
        "{s}/snapshot.{d}.{d}.{x:0>32}",
        .{ dir, host_idx, index_idx, state },
        0,
    );
}

/// The tag a WAL leaf name carries, or `null` when `path` is not one.
///
/// The inverse of `walPath`'s leaf template: the `wal.` stem plus 32 lowercase
/// hex digits after the last dot. Only the adoption rule's comparison and the
/// maintenance tool read a name back; startup takes the head from the walk,
/// never from a name (§2.3).
pub fn walTagFromPath(path: []const u8) ?u128 {
    const base = std.fs.path.basename(path);
    if (!std.mem.startsWith(u8, base, "wal.")) return null;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    const suffix = base[dot + 1 ..];
    if (suffix.len != 32) return null;
    for (suffix) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return null;
    }
    return std.fmt.parseInt(u128, suffix, 16) catch null;
}

// ============================================================================
// Battery partitioning
// ============================================================================

/// The area a pair's battery lives in.
///
/// Thread-major: `index_idx × hosts + host_idx` of `indexes × hosts` areas.
/// The order is stable across restarts and movable only by the migration
/// toolchain.
pub fn areaIndex(host_idx: u8, index_idx: u16, hosts: u32) usize {
    return @as(usize, index_idx) * hosts + host_idx;
}

/// The alignment every pair's data array needs: one LBA, but never below a
/// page, so a mapped area stays page-aligned too.
pub fn areaGranule(lba: u32, page_size: usize) usize {
    return @max(@as(usize, lba), page_size);
}

/// Size of one area: the data array (`buffers × lba`), the header array
/// (`buffers × 64`), then the 64-byte control line, rounded **up** to the
/// granule so every area's data array starts LBA-aligned wherever the previous
/// one ended.
///
/// A temp ring's area is geometrically identical — control line included, so
/// the areas stay uniform (designs/SNAPSHOTS.md §2.2).
pub fn areaStride(buffers: u32, lba: u32, page_size: usize) usize {
    const raw = @as(usize, buffers) * (@as(usize, lba) + HEADER) + HEADER;
    const granule = areaGranule(lba, page_size);
    return std.mem.alignForward(usize, raw, granule);
}

/// Offset of an area's control line: right after the header array.
pub fn controlLineOffsetInArea(buffers: u32, lba: u32) usize {
    return @as(usize, buffers) * (@as(usize, lba) + HEADER);
}

/// An area's control line — the adoption mark's home (designs/SNAPSHOTS.md
/// §2.2). No writer touches it: the mark's publish is the only rewrite.
pub fn controlLineOf(area: []u8, buffers: u32, lba: u32) *BufferHeader {
    const offset = controlLineOffsetInArea(buffers, lba);
    std.debug.assert(area.len >= offset + HEADER);
    return @ptrCast(@alignCast(area[offset..][0..HEADER].ptr));
}

/// The area a procedure's temp ring `k` lives in: the temp section is appended
/// after the pair areas.
pub fn tempAreaIdx(k: u32, pairs: usize) usize {
    return pairs + k;
}

/// Offset of buffer `buffer_idx`'s data inside its pair's area: the data array
/// comes first, so the offsets are just the slot's ordinal times the LBA.
pub fn dataOffsetInArea(lba: u32, buffer_idx: usize) usize {
    return buffer_idx * @as(usize, lba);
}

/// Offset of buffer `buffer_idx`'s header inside its pair's area: the header
/// array follows the whole data array.
pub fn headerOffsetInArea(buffers: u32, lba: u32, buffer_idx: usize) usize {
    return @as(usize, buffers) * lba + buffer_idx * HEADER;
}

/// The buffer an ordinal lands in: the area's slots form a ring.
pub fn bufferIdx(ordinal: u64, buffers: u32) usize {
    return @intCast(ordinal % buffers);
}

/// Whether `lba` satisfies the direct-I/O constraint a filesystem declared.
/// Zero means the kernel names no constraint; any other value must divide the
/// buffer size, which is also the length and offset granularity.
pub fn dioFits(lba: u32, mem_align: u32, off_align: u32) bool {
    const granule = @max(mem_align, off_align);
    return granule == 0 or lba % granule == 0;
}

// ============================================================================
// The battery
// ============================================================================

/// Size of the whole battery: one area per hosted pair plus one per snapshot
/// slot, the temp section (designs/SNAPSHOTS.md §2.2).
pub fn batterySize(areas: usize, stride: usize) usize {
    return areas * stride;
}

/// One area as its two columnar arrays: the data array first, the header array
/// after it. The 64-byte control line past the headers stays outside the view
/// — no writer touches it (designs/SNAPSHOTS.md §2.2).
pub const Area = struct {
    data: []u8,
    headers: []BufferHeader,

    /// Wires an area's bytes into the two arrays its geometry prescribes.
    pub fn init(bytes: []u8, buffers: u32, lba: u32) Area {
        std.debug.assert(bytes.len >= headerOffsetInArea(buffers, lba, buffers));
        const data = bytes[0..][0 .. @as(usize, buffers) * lba];
        const raw_headers = bytes[headerOffsetInArea(buffers, lba, 0)..][0 .. @as(usize, buffers) * HEADER];
        return .{
            .data = data,
            .headers = @alignCast(std.mem.bytesAsSlice(BufferHeader, raw_headers)),
        };
    }
};

/// Mints an area before a writer is wired to it: a temp ring is reused
/// procedure after procedure and the walk trusts `buffer_seq`, so a previous
/// procedure's stale lines must never be reachable (designs/SNAPSHOTS.md §2.2).
///
/// The header array is zeroed, one barrier lands it, the reserved control line
/// is zeroed, and only then is the ordinal-0 terminator published the
/// `persistHeader` way — zeroed lines classify as stale at any nonzero ordinal,
/// so the terminator is the one line the mint leaves reachable. The data array
/// is untouched: stale bytes are unreachable behind stale headers.
pub fn mintArea(area: []u8, buffers: u32, lba: u32, head_state: u128, mode: Mode) void {
    const view = Area.init(area, buffers, lba);
    @memset(std.mem.sliceAsBytes(view.headers), 0);
    if (mode.hardwareSync()) {
        barrier.clwb(view.headers.ptr, @as(usize, buffers) * HEADER);
        barrier.sfence();
    }

    controlLineOf(area, buffers, lba).* = std.mem.zeroes(BufferHeader);

    const header = &view.headers[0];
    header.* = .{
        .data_len = 0,
        .flags = 0,
        .buffer_seq = 0,
        // The empty block's fold is the CRC of nothing, not the register seed
        // (designs/wal-steps.md §B2's reconciliation).
        .crc_running = 0,
        .snapshot_in_progress = 0,
        .new_wal_buffer_idx = 0,
        .last_state = head_state,
        .target_state = 0,
        ._pad_tail = @splat(0),
    };
    if (mode.hardwareSync()) {
        barrier.clwb(header, @sizeOf(BufferHeader));
        barrier.sfence();
    }
}

/// Whether a battery's ordinal-0 line may belong to a file whose base state is
/// `tag`. A filled buffer, a live tail and metadata no publish produces are all
/// taken as this file's — that is the crash the battery exists to survive. A
/// zero-terminator naming another state, the all-zero line included, is another
/// file's: the battery is minted for `tag` instead of being chained.
pub fn batteryBaseIsForeign(header: *const BufferHeader, tag: u128) bool {
    if (header.flags & FLAG_FILLED != 0 or header.data_len != 0) return false;
    if (header.buffer_seq != 0) return false;
    return header.last_state != tag;
}

/// Mints the area when its ordinal-0 line belongs to another file, so an empty
/// file never chains onto a stranger's head.
pub fn mintIfForeignBase(area: []u8, buffers: u32, lba: u32, tag: u128, mode: Mode) void {
    const view = Area.init(area, buffers, lba);
    if (!batteryBaseIsForeign(&view.headers[0], tag)) return;
    mintArea(area, buffers, lba, tag, mode);
}

// ============================================================================
// The walk
// ============================================================================

/// One row of designs/wal-impl.md §5's walk table: what the control line at the
/// ordinal being walked says about the chain.
pub const WalkVerdict = union(enum) {
    /// `buffer_seq != o`: another lap's or another file's line. Stop.
    stale,
    /// The zero-terminator for `o`: the chain ends here.
    terminator,
    /// A committed full buffer: take all of it and walk on.
    full: u32,
    /// The live tail: take its bytes and stop.
    tail: u32,
    /// Metadata no publish produces: stop, never deliver.
    torn,
};

/// Classifies `ordinal`'s control line, row by row of §5's table.
///
/// The rows are the predicate and their order is not free: a line whose
/// `buffer_seq` is not its ordinal belongs to a previous lap or a previous file
/// and stops the walk whatever the rest of it says. After that the terminator,
/// the committed buffer and the live tail are the three shapes the writer's
/// publishes produce, and everything left over is torn metadata.
pub fn walkVerdict(header: *const BufferHeader, ordinal: u64, lba: u32) WalkVerdict {
    if (header.buffer_seq != ordinal) return .stale;
    const filled = header.flags & FLAG_FILLED != 0;
    if (header.data_len == lba and filled) return .{ .full = header.data_len };
    if (header.data_len == 0 and !filled) return .terminator;
    if (header.data_len < lba and !filled) return .{ .tail = header.data_len };
    return .torn;
}

/// The pair every resume needs: the open block's fold and the state the next
/// record must chain from. A control line carries exactly this pair for the
/// extent it starts at (§2's uniform rule), which is what makes a walk of the
/// battery a resume.
pub const Chain = struct {
    crc_running: u32,
    last_state: u128,
};

/// The effective length of a WAL file: every whole buffer, the torn tail of the
/// last one dropped (§3.4). A block is a whole number of buffers, so this also
/// never cuts a block.
pub fn flushedLen(size: u64, lba: u32) u64 {
    return size & ~(@as(u64, lba) - 1);
}

// ============================================================================
// The writer
// ============================================================================

/// Where a writer's flushes go: `WalFlushSink` on a live thread, the
/// synchronous default in a test.
///
/// `room` is the admission pre-check of designs/wal-steps.md §C1 step 5 — a
/// free slot in the table and room in the SQ window, refused as
/// `NoFreeSlots`/`RingFull`. `submit` hands one run of consecutive filled
/// buffers — its first ordinal and how many it holds — to the sink, which
/// answers by calling `flushComplete` on the writer's own thread; the default
/// answers at once, exactly as a synchronous test pump would.
pub const FlushSink = struct {
    ctx: ?*anyopaque = null,
    room: *const fn (ctx: ?*anyopaque, writer: *WalWriteFile) WalError!void = alwaysRoom,
    submit: *const fn (ctx: ?*anyopaque, writer: *WalWriteFile, ordinal: u64, count: u32) void = syncSubmit,
};

/// The plain sink's answer to the pre-check: a battery with no ring behind it
/// can always take one more flush.
fn alwaysRoom(ctx: ?*anyopaque, writer: *WalWriteFile) WalError!void {
    _ = ctx;
    _ = writer;
}

/// The plain sink's submission: nothing to wait for, so the whole run
/// completes inside the call.
fn syncSubmit(ctx: ?*anyopaque, writer: *WalWriteFile, ordinal: u64, count: u32) void {
    _ = ctx;
    _ = ordinal;
    writer.flushComplete(count);
}

/// The thread's flush sink: one SQE per run of filled buffers through its
/// stream window (§3.3), and the slot the admission pre-check took carried
/// into the submission that follows it in the same `write`.
///
/// Exactly one flush is ever in flight, so one reserved and one in-flight slot
/// cover the queue: the writer submits the next run only from the completion of
/// the previous one.
pub const WalFlushSink = struct {
    const Self = @This();

    stream: *zigring.StreamSQ,
    slots: *slots.RingSlots,
    /// The slot taken by a pre-check, waiting for the submission it admitted.
    reserved: ?u64 = null,
    /// The slot of the flush in flight: its completion retires it.
    inflight: ?u64 = null,
    /// How many buffers that flush covers, so its completion retires exactly
    /// them.
    inflight_count: u32 = 0,

    /// The pre-check of §C1 step 5: a slot from the table, then room in the
    /// window. A refusal hands the slot back, so it moves nothing.
    fn room(ctx: ?*anyopaque, writer: *WalWriteFile) WalError!void {
        const self = fromCtx(ctx);
        if (self.reserved == null) {
            self.reserved = self.slots.add(.{ .wal_flush = .{ .writer = writer } }) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.NoFreeSlots,
            };
        }
        if (self.stream.hasRoom()) return;
        self.release();
        return error.RingFull;
    }

    /// One flush: `pushWriteOffset` for the whole run at its first buffer's
    /// file offset, then the stream commits it. `RWF.DSYNC` is unconditional:
    /// the battery outlives the process, so a published terminator must mean
    /// the bytes are on the device, not in a cache the crash takes with it.
    ///
    /// Both failures are backpressure, not OS errors — the window closing and
    /// the table emptying are the states the pre-check guards — so the writer
    /// parks and the drain retries.
    fn submit(ctx: ?*anyopaque, writer: *WalWriteFile, ordinal: u64, count: u32) void {
        const self = fromCtx(ctx);
        if (self.reserved == null) {
            self.reserved = self.slots.add(.{ .wal_flush = .{ .writer = writer } }) catch {
                writer.parkFlush();
                return;
            };
        }
        const task_idx = self.reserved.?;
        self.reserved = null;

        const data = writer.runData(ordinal, count);
        self.stream.pushWriteOffset(
            res_handle.borrow(&writer.fd),
            task_idx,
            ordinal * @as(u64, writer.lba),
            data.ptr,
            data.len,
            .{},
            std.os.linux.RWF.DSYNC,
        ) orelse {
            self.slots.del(task_idx);
            writer.parkFlush();
            return;
        };
        self.stream.commit() catch {
            // The ring cannot publish the submission at all: the flush is lost
            // with nothing to return the error to, so the writer stops.
            self.slots.del(task_idx);
            writer.flush_in_flight = false;
            writer.fault(.IO);
            return;
        };
        self.inflight = task_idx;
        self.inflight_count = count;
    }

    /// Hands back the slot a pre-check took but never used.
    fn release(self: *Self) void {
        if (self.reserved) |task_idx| self.slots.del(task_idx);
        self.reserved = null;
    }

    /// Retires the in-flight flush's slot: its completion arrived.
    fn retire(self: *Self) void {
        if (self.inflight) |task_idx| self.slots.del(task_idx);
        self.inflight = null;
        self.inflight_count = 0;
    }

    fn fromCtx(ctx: ?*anyopaque) *Self {
        return @ptrCast(@alignCast(ctx.?));
    }
};

/// One data set's write side: a descriptor, the pair's battery view and the
/// chain state that keeps the records contiguous.
///
/// The tag is the file's base state — the state its first record must chain
/// from — and `head` is the state the next record must chain from. At open they
/// coincide; the recovery walk supersedes `head` from the battery's chain in the
/// later stages.
pub const WalWriteFile = struct {
    const Self = @This();

    fd: res_handle.FileHandle,
    host_idx: u8,
    index_idx: u16,
    /// The file's name tag, opaque to the writer.
    tag: u128,
    /// The state the next record must chain from.
    head: u128,

    /// The pair's data array: `buffers` slots of `lba` bytes each.
    data: []u8,
    /// The pair's control lines, one per data slot.
    headers: []BufferHeader,
    lba: u32,
    buffers: u32,
    /// The battery's mode: `pmem` adds `CLWB`/`SFENCE` to every publish, since
    /// its storage needs the writeback; `shmem` relies on the page being the
    /// storage and publishes with plain stores. Both flush with `RWF.DSYNC`.
    mode: Mode,

    /// The first ordinal whose buffer has no flush outstanding.
    flushed_upto: u64 = 0,
    /// At most one flush is ever in flight (§3.3).
    flush_in_flight: bool = false,
    /// A submission was refused by backpressure: the drain retries it.
    flush_pending: bool = false,
    /// An OS error stopped this writer; it refuses everything from then on.
    faulted: bool = false,
    /// The ordinal of the buffer receiving bytes now.
    current: u64 = 0,
    /// Bytes already written into the current buffer.
    cursor: u32 = 0,
    /// Set once `drain` ran; the writer is unusable afterwards.
    closed: bool = false,
    /// The last committed state at or before `flushed_upto`'s extent 0: the
    /// `last_state` a resume there continues from, so the zero-terminator a
    /// completed flush publishes can carry it.
    flushed_state: u128,
    /// The fold of the block containing `flushed_upto`, at its extent 0.
    flushed_crc: u32 = 0,
    /// Where this writer's flushes go: the synchronous default until
    /// `attachStream` wires the thread's ring.
    sink: FlushSink = .{},
    /// Observes the persistence of every control line publish — the writeback
    /// and the fence in PMEM mode happen first — so a test can assert the
    /// commit-last order.
    persist_hook: ?*const fn (writer: *Self, header: *BufferHeader) void = null,
    /// The thread's logger, when it has one: the stop's diagnostic goes here
    /// (§3.5). Null where nothing logs.
    logger: ?*resources.LoggerStuff = null,
    /// The thread's stream window, when flushes leave through the ring:
    /// `drain` awaits its last completion there. Null with the synchronous
    /// sink, where a submission completes inside its own call.
    stream: ?*zigring.StreamSQ = null,
    /// The ring sink's own state, installed by `attachStream` together with
    /// `stream` and `sink`.
    ring_sink: WalFlushSink = undefined,

    /// Wires a pair's battery area into a writer over `fd`.
    pub fn init(
        fd: res_handle.FileHandle,
        area: Area,
        wal_cfg: config.Wal,
        host_idx: u8,
        index_idx: u16,
        state: u128,
    ) Self {
        return .{
            .fd = fd,
            .host_idx = host_idx,
            .index_idx = index_idx,
            .tag = state,
            .head = state,
            .data = area.data,
            .headers = area.headers,
            .lba = wal_cfg.lba(),
            .buffers = wal_cfg.buffers(),
            .mode = modeOf(wal_cfg),
            .flushed_state = state,
        };
    }

    /// Wires this writer's flushes through the thread's stream window: every
    /// completed run of buffers leaves as one `pushWriteOffset` SQE from the
    /// writer's own slot, with `RWF.DSYNC` (§3.3).
    ///
    /// Call it once the writer sits at its final address: the sink is reached
    /// through a pointer into the writer itself.
    pub fn attachStream(self: *Self, stream: *zigring.StreamSQ, ring_slots: *slots.RingSlots) void {
        self.stream = stream;
        self.ring_sink = .{ .stream = stream, .slots = ring_slots };
        self.sink = .{
            .ctx = &self.ring_sink,
            .room = WalFlushSink.room,
            .submit = WalFlushSink.submit,
        };
    }

    /// Recovers the chain a reopen resumes from: the battery's own chain (§3.4).
    ///
    /// The battery outlives the process, so a reopen has one source: `size` is
    /// the file's length and its effective length counts the buffers the file
    /// itself has flushed, so the walk starts at the first buffer it has not and
    /// stops where §5's table stops — a stale control line, the zero-terminator,
    /// the live tail, torn metadata. The line it stopped at yields the resume
    /// point: `current` and `cursor` are the buffer and the byte the next record
    /// starts at, `head` is the state it must chain from, and the stopped line
    /// carries the fold to continue its block with.
    ///
    /// A stop on a line this file never published — a stale lap or torn
    /// metadata — republishes it as its zero-terminator first, so the battery's
    /// core invariant (a data area receives bytes only after its control line is
    /// a terminator for its ordinal) holds for the resumed writer too.
    pub fn walk(self: *Self, size: u64) !void {
        const flushed = flushedLen(size, self.lba) / self.lba;

        // The flush frontier's pair: what the first reclamation of the resumed
        // writer publishes, and the resume point when the walk cannot move.
        const frontier = self.flushFrontier(flushed);
        self.flushed_upto = flushed;
        self.flushed_crc = frontier.crc_running;
        self.flushed_state = frontier.last_state;

        var ordinal = flushed;
        var cursor: u32 = 0;
        var chain = frontier;
        // Whether the stopped line is already a valid zero-terminator for its
        // ordinal: the live tail continues in place, the terminator needs
        // nothing, and a stale or torn line is republished below.
        var line_is_current = true;

        chain_walk: while (true) {
            const header = &self.headers[bufferIdx(ordinal, self.buffers)];
            switch (walkVerdict(header, ordinal, self.lba)) {
                .stale, .torn => {
                    line_is_current = false;
                    break :chain_walk;
                },
                .terminator => {
                    chain = .{ .crc_running = header.crc_running, .last_state = header.last_state };
                    break :chain_walk;
                },
                .tail => |len| {
                    cursor = len;
                    chain = .{ .crc_running = header.crc_running, .last_state = header.last_state };
                    break :chain_walk;
                },
                .full => {
                    // A committed full buffer: its own fold and state are the
                    // pair of its successor's extent 0, and a block opening
                    // restarts the fold there.
                    chain = .{
                        .crc_running = if (closesBlock((ordinal + 1) * @as(u64, self.lba)))
                            0
                        else
                            header.crc_running,
                        .last_state = header.last_state,
                    };
                    ordinal += 1;
                },
            }
        }

        if (!line_is_current) self.publishTerminator(ordinal, chain.last_state, chain.crc_running);

        self.current = ordinal;
        self.cursor = cursor;
        self.head = chain.last_state;
    }

    /// The pair a resume from `ordinal`'s extent 0 continues from, read across
    /// the flush frontier.
    ///
    /// The usual shape is the frontier's own line: a completed flush leaves the
    /// flushed ordinal's slot holding exactly that per-tuple terminator. A crash
    /// that left committed buffers in the battery overwrites it, and then the
    /// pair is the preceding ordinal's — its reclaiming terminator is still in
    /// its slot and its bytes are still in the data array, since the ring
    /// reaches that slot again only `buffers` ordinals later. With neither
    /// readable the writer's own start is the answer: the empty fold, and the
    /// tag as the base.
    fn flushFrontier(self: *const Self, ordinal: u64) Chain {
        if (ordinal == 0) return .{ .crc_running = 0, .last_state = self.tag };

        const own = &self.headers[bufferIdx(ordinal, self.buffers)];
        if (walkVerdict(own, ordinal, self.lba) == .terminator) {
            return .{ .crc_running = own.crc_running, .last_state = own.last_state };
        }

        const prev_ordinal = ordinal - 1;
        const prev = &self.headers[bufferIdx(prev_ordinal, self.buffers)];
        if (walkVerdict(prev, prev_ordinal, self.lba) != .terminator) {
            return .{ .crc_running = 0, .last_state = self.tag };
        }
        const prev_data = self.data[bufferIdx(prev_ordinal, self.buffers) * self.lba ..][0..self.lba];
        return .{
            .crc_running = if (closesBlock(ordinal * @as(u64, self.lba)))
                0
            else
                blog.crc32c.composedCrc32C(prev.crc_running, prev_data),
            .last_state = prev.last_state,
        };
    }

    /// The data of one buffer slot, at the offset its flush will use.
    pub fn bufferData(self: *Self, ordinal: u64) []u8 {
        const idx = bufferIdx(ordinal, self.buffers);
        return self.data[idx * self.lba ..][0..self.lba];
    }

    /// The data of a run of consecutive buffers: one aligned slice, so a
    /// coalesced flush is one write. A run never crosses the ring's wrap, so
    /// its slots are contiguous in the array.
    pub fn runData(self: *Self, ordinal: u64, count: u32) []u8 {
        const idx = bufferIdx(ordinal, self.buffers);
        std.debug.assert(count >= 1 and idx + count <= self.buffers);
        const start = idx * @as(usize, self.lba);
        return self.data[start..][0 .. @as(usize, count) * self.lba];
    }

    /// Publishes the zero-terminator for `ordinal`: `data_len = 0`, `filled`
    /// clear, and the state a resume from this ordinal continues from.
    ///
    /// Every path that makes a buffer current publishes one first (§2's
    /// uniform rule): a data area only ever receives bytes after its control
    /// line has been persisted as a zero-terminator for its ordinal.
    pub fn publishTerminator(self: *Self, ordinal: u64, last_state: u128, crc_running: u32) void {
        self.publishCommit(ordinal, 0, crc_running, last_state);
    }

    /// Stages one buffer's control line in the battery: `data_len` bytes
    /// committed at `crc_running`, and `last_state` as the state of the last
    /// record ending inside that extent.
    ///
    /// `filled` follows `data_len`: a full buffer is filled, a zero-terminator
    /// and a live tail are not. The whole line is rewritten, so a stale lap
    /// cannot leak a field into the new one — adoption state included: no ring
    /// line ever carries a migration mark.
    fn writeHeader(
        self: *Self,
        ordinal: u64,
        data_len: u32,
        crc_running: u32,
        last_state: u128,
    ) *BufferHeader {
        const header = &self.headers[bufferIdx(ordinal, self.buffers)];
        header.* = .{
            .data_len = data_len,
            .flags = if (data_len == self.lba) FLAG_FILLED else 0,
            .buffer_seq = ordinal,
            .crc_running = crc_running,
            .snapshot_in_progress = 0,
            .new_wal_buffer_idx = 0,
            .last_state = last_state,
            .target_state = 0,
            ._pad_tail = @splat(0),
        };
        return header;
    }

    /// Stages a control line and persists it: the publish every path but the
    /// write's commit point ends with.
    fn publishCommit(
        self: *Self,
        ordinal: u64,
        data_len: u32,
        crc_running: u32,
        last_state: u128,
    ) void {
        self.persistHeader(self.writeHeader(ordinal, data_len, crc_running, last_state));
    }

    /// Persistence seam for control-line publishes: PMEM mode writes the line
    /// back and fences it here (§2), which is what makes one publish one
    /// atomic-in-practice cache line. A tmpfs page is the storage, so its
    /// publish is a plain store.
    fn persistHeader(self: *Self, header: *BufferHeader) void {
        if (self.mode.hardwareSync()) {
            barrier.clwb(header, @sizeOf(BufferHeader));
            barrier.sfence();
        }
        if (self.persist_hook) |hook| hook(self, header);
    }

    /// The data half of the PMEM publish (§3.2 step 4): the bytes just copied
    /// into a buffer are written back and fenced before anything chains on
    /// them. A tmpfs page drops out here — its durability starts at the flush.
    fn persistData(self: *Self, bytes: []const u8) void {
        if (!self.mode.hardwareSync()) return;
        barrier.clwb(bytes.ptr, bytes.len);
        barrier.sfence();
    }

    /// Appends one record to the log.
    ///
    /// Admission (`designs/wal-steps.md` §C1) runs in its pinned order and
    /// finishes before a single byte or control line moves, so every refusal
    /// leaves the writer exactly as it was. The copy then never splits a record
    /// across a block boundary (§C2), gives every successor its zero-terminator
    /// before any of its bytes, and publishes the buffer that was current at the
    /// start last — that publish is the write's commit point.
    pub fn write(self: *Self, new_state_idx: u128, floor_state_idx: u128, data: []u8) WalError!void {
        // Admission step 1: a stopped or a closed writer refuses everything.
        if (self.faulted or self.closed) return error.WalFaulted;
        // Step 2: the record must chain from the last accepted one, and state 0
        // stays reserved for "no records yet". Both refusals move nothing.
        if (floor_state_idx != self.head) return error.WalGap;
        if (new_state_idx == 0) return error.InvalidStateIdx;

        const lba: u64 = self.lba;
        const framed = framedLen(data.len);
        // Step 3: a record that cannot fill a fresh block never fits one.
        if (framed > BLOCK_CONTENT) return error.RecordTooLarge;

        const start = self.current * lba + @as(u64, self.cursor);
        const content_remain = blockRemain(start);
        // A record that overruns the block's content remainder zero-pads the
        // whole remainder and closes the block with its CRC: padding plus the
        // CRC slot is a buffer multiple, so the record starts the next block.
        const pad = if (framed > content_remain) content_remain + CRC_LEN else 0;
        const end = start + pad + framed;
        const last = (end - 1) / lba;

        // Step 4: the fundamental rule — after this write at least one buffer
        // stays free, so an exact fill of the last free one is `WalFull`.
        const touched: usize = @intCast(last - self.current + 1);
        if (self.freeBuffers() <= touched) return error.WalFull;

        // Step 5: the flush this write will submit is checked now, while
        // nothing has moved. The check and the submission happen in one call on
        // one thread, so a pre-checked submission cannot fail.
        const submits = self.flushed_upto >= self.current and
            (self.flushed_upto + 1) * lba <= end;
        if (submits and !self.flush_in_flight and !self.flush_pending) try self.flushRoom();

        // The copy. The open block's fold continues from the cursor, whose
        // running value the current buffer's control line already carries.
        var crc: u32 = self.headers[bufferIdx(self.current, self.buffers)].crc_running;
        const start_ordinal = self.current;
        // Set once the buffer current at the start filled: its publish waits
        // for the end of the write (commit-last).
        var deferred = false;

        if (pad != 0) {
            self.appendZeros(content_remain, &crc, start_ordinal, &deferred);
            std.debug.assert(self.lba - self.cursor == CRC_LEN);
            // The block's CRC lands in its last four bytes, inside its last
            // buffer, and is not part of its own content.
            var slot: [CRC_LEN]u8 = undefined;
            std.mem.writeInt(u32, &slot, crc, .little);
            self.append(&slot, false, &crc, start_ordinal, &deferred, self.head, self.head);
        }
        self.appendRecord(new_state_idx, data, &crc, start_ordinal, &deferred);

        // The buffer holding the record's end carries its state. When the
        // record ended exactly on a buffer boundary that publish already
        // happened in `closeBuffer`.
        if (self.cursor != 0) {
            self.publishCommit(self.current, self.cursor, crc, new_state_idx);
        }

        // Commit-last: the buffer current at the start persists after every
        // successor, and that publish is the commit point.
        if (deferred) self.persistHeader(&self.headers[bufferIdx(start_ordinal, self.buffers)]);

        // Accept.
        self.head = new_state_idx;
        self.driveFlush();
    }

    /// Copies `src` into the current buffer, committing the buffer when it
    /// fills.
    ///
    /// `fold` counts the bytes into the open block's CRC — `false` only for the
    /// CRC slot itself, which is not its own content. A buffer that fills
    /// carries `carry` as its `last_state`, or `final_carry` when this piece's
    /// last byte is what filled it: that is how a record's state lands in the
    /// buffer it ends in.
    fn append(
        self: *Self,
        src: []const u8,
        fold: bool,
        crc: *u32,
        start_ordinal: u64,
        deferred: *bool,
        carry: u128,
        final_carry: u128,
    ) void {
        var rest = src;
        while (rest.len > 0) {
            const room: usize = self.lba - self.cursor;
            const take = @min(rest.len, room);
            const piece = rest[0..take];
            const dst = self.bufferData(self.current)[self.cursor..][0..take];
            @memcpy(dst, piece);
            self.persistData(dst);
            if (fold) crc.* = blog.crc32c.composedCrc32C(crc.*, piece);
            self.cursor += @intCast(take);
            rest = rest[take..];
            if (self.cursor == self.lba) {
                self.closeBuffer(crc, start_ordinal, deferred, if (rest.len == 0) final_carry else carry);
            }
        }
    }

    /// Zero-pads a block's content remainder. Zeros count into the block's CRC
    /// like any other byte.
    fn appendZeros(self: *Self, len: usize, crc: *u32, start_ordinal: u64, deferred: *bool) void {
        var left = len;
        while (left > 0) {
            const room: usize = self.lba - self.cursor;
            const take = @min(left, room);
            const dst = self.bufferData(self.current)[self.cursor..][0..take];
            @memset(dst, 0);
            self.persistData(dst);
            crc.* = blog.crc32c.composedCrc32C(crc.*, dst);
            self.cursor += @intCast(take);
            left -= take;
            if (self.cursor == self.lba) self.closeBuffer(crc, start_ordinal, deferred, self.head);
        }
    }

    /// Frames one record and copies it in: the state as 16 little-endian
    /// bytes, the op's length as a uvarint, then the op — no frame is built in
    /// a buffer of its own.
    fn appendRecord(
        self: *Self,
        state_idx: u128,
        data: []const u8,
        crc: *u32,
        start_ordinal: u64,
        deferred: *bool,
    ) void {
        var frame: [16 + 10]u8 = undefined;
        std.mem.writeInt(u128, frame[0..16], state_idx, .little);
        const len_len = binary.putUvarint(frame[16..], data.len) catch unreachable;
        // A zero-length record ends on its own length byte.
        const frame_carry = if (data.len == 0) state_idx else self.head;
        self.append(frame[0 .. 16 + len_len], true, crc, start_ordinal, deferred, self.head, frame_carry);
        self.append(data, true, crc, start_ordinal, deferred, self.head, state_idx);
    }

    /// Commits the buffer that just filled and makes its successor current.
    ///
    /// The successor is current only once its zero-terminator is persisted —
    /// the battery's core invariant: a data area never receives bytes before
    /// its control line is a terminator for its ordinal (§2).
    fn closeBuffer(self: *Self, crc: *u32, start_ordinal: u64, deferred: *bool, last_state: u128) void {
        const ordinal = self.current;
        if (ordinal == start_ordinal) {
            // Commit-last: this buffer was current at the write's start, so its
            // persistence is the commit point and waits for the write's end.
            _ = self.writeHeader(ordinal, self.lba, crc.*, last_state);
            deferred.* = true;
        } else {
            self.publishCommit(ordinal, self.lba, crc.*, last_state);
        }

        const next = ordinal + 1;
        self.current = next;
        self.cursor = 0;
        // A block opening restarts the fold: the block's first buffer carries
        // the CRC of nothing, which is zero, not the register seed.
        if (closesBlock(next * @as(u64, self.lba))) crc.* = 0;
        self.publishTerminator(next, last_state, crc.*);
    }

    /// The tracked write extent of this writer, buffered tail included: the
    /// byte offset the next record starts at. Thread-local, no syscalls, no
    /// statx — the tick's size metric (designs/SNAPSHOTS.md §1.2).
    pub fn trackedExtent(self: *const Self) u64 {
        return self.current * self.lba + self.cursor;
    }

    /// Buffers a write can still take: no bytes committed and no flush
    /// outstanding. The fundamental rule keeps at least one of them free.
    pub fn freeBuffers(self: *const Self) usize {
        var free: usize = 0;
        for (self.headers) |header| {
            if (header.data_len == 0 and header.flags & FLAG_FILLED == 0) free += 1;
        }
        return free;
    }

    /// Whether `ordinal`'s slot holds a filled, committed buffer of this lap.
    fn isFilled(self: *const Self, ordinal: u64) bool {
        const header = self.headers[bufferIdx(ordinal, self.buffers)];
        return header.buffer_seq == ordinal and header.flags & FLAG_FILLED != 0;
    }

    /// The admission pre-check of the submission this write will make.
    pub fn flushRoom(self: *Self) WalError!void {
        const sink = self.sink;
        return sink.room(sink.ctx, self);
    }

    /// Hands one run of filled buffers to the sink. At most one flush is ever
    /// in flight, so the flag is set here, before the sink can answer.
    fn submitFlush(self: *Self, ordinal: u64, count: u32) void {
        std.debug.assert(!self.flush_in_flight);
        self.flush_in_flight = true;
        self.sink.submit(self.sink.ctx, self, ordinal, count);
    }

    /// How many buffers the pending flush covers: the consecutive filled ones
    /// from `flushed_upto`, stopping at the ring's wrap because a slot array is
    /// contiguous only up to its end.
    fn flushRun(self: *const Self) u32 {
        var count: u32 = 0;
        var ordinal = self.flushed_upto;
        while (count < self.buffers and self.isFilled(ordinal)) {
            if (count != 0 and bufferIdx(ordinal, self.buffers) == 0) break;
            count += 1;
            ordinal += 1;
        }
        return count;
    }

    /// Submits the oldest run of filled buffers' flush when nothing is in
    /// flight, and parks `flush_pending` when the sink has no room for it:
    /// backpressure is not an error, only a delay.
    ///
    /// Public for the window's bounded drain (§3.4): a parked submission has no
    /// completion owed to it, so the drain retries it as its own completions
    /// reopen the ring.
    pub fn driveFlush(self: *Self) void {
        if (self.flush_in_flight) return;
        if (!self.isFilled(self.flushed_upto)) {
            self.flush_pending = false;
            return;
        }
        self.flushRoom() catch {
            self.flush_pending = true;
            return;
        };
        self.flush_pending = false;
        const count = self.flushRun();
        std.debug.assert(count != 0);
        self.submitFlush(self.flushed_upto, count);
    }

    /// The run of `count` buffers starting at `flushed_upto` completed: each
    /// buffer's slot becomes the zero-terminator for its ordinal, the queue
    /// advances and the next run submits.
    ///
    /// The terminators go out in ascending ordinal — data first, then the line,
    /// exactly as one buffer at a time would have — and each carries the pair a
    /// resume *from* its ordinal continues from (§2).
    pub fn flushComplete(self: *Self, count: u32) void {
        std.debug.assert(self.flush_in_flight);
        std.debug.assert(count >= 1);
        for (0..count) |_| self.retireOne();
        self.flush_in_flight = false;

        // The next run submits if its first buffer is marked filled.
        self.driveFlush();
    }

    /// One buffer of a completed run: its terminator, then the queue's pair and
    /// frontier.
    fn retireOne(self: *Self) void {
        const ordinal = self.flushed_upto;
        const header = &self.headers[bufferIdx(ordinal, self.buffers)];
        std.debug.assert(header.flags & FLAG_FILLED != 0);

        // Read the resume pair of the successor before the overwrite below: the
        // state committed inside this buffer and the fold at its end.
        const next_state = header.last_state;
        const next_crc = if (closesBlock((ordinal + 1) * @as(u64, self.lba))) 0 else header.crc_running;

        self.publishTerminator(ordinal, self.flushed_state, self.flushed_crc);

        self.flushed_state = next_state;
        self.flushed_crc = next_crc;
        self.flushed_upto = ordinal + 1;
    }

    /// One flush completion: its slot retires, and then either the queue
    /// advances or the writer stops.
    ///
    /// A negative `res` is the kernel's errno — a real OS error with no caller
    /// to return it to, so it is not retried (§3.3) and ends the writer (§3.5).
    /// A short run is the same stop: the terminators of the buffers it did not
    /// cover would claim bytes the file never took.
    pub fn flushResult(self: *Self, cqe: zigring.CQE) void {
        std.debug.assert(self.flush_in_flight);
        var count: u32 = 1;
        if (self.stream != null) {
            std.debug.assert(self.ring_sink.inflight == cqe.taskIdx());
            count = self.ring_sink.inflight_count;
            self.ring_sink.retire();
        }
        if (cqe.res < 0) return self.fault(cqe.errno());
        const wrote: u64 = @intCast(cqe.res);
        if (wrote != @as(u64, count) * self.lba) return self.fault(.IO);
        self.flushComplete(count);
    }

    /// The stop (§3.5): an OS error ends this writer for good. Every later
    /// write refuses with `WalFaulted`, nothing is retried and nothing is
    /// repaired until the process restarts; the control plane keeps working.
    ///
    /// Only the flush and the read paths reach it — backpressure, `WalFull`,
    /// `RecordTooLarge`, `WalGap` and `WalOpen` are protocol answers, not
    /// faults.
    pub fn fault(self: *Self, errno: std.os.linux.E) void {
        if (self.faulted) return;
        self.faulted = true;
        self.flush_in_flight = false;
        self.flush_pending = false;
        if (self.logger) |stuff| stuff.logger.err("wal writer stopped", .{
            .host_idx = self.host_idx,
            .index_idx = self.index_idx,
            .errno = @backingInt(errno),
        });
    }

    /// Parks a submission the sink could not make: the drain retries it, so a
    /// momentarily full window or table delays the flush instead of losing it.
    fn parkFlush(self: *Self) void {
        self.flush_in_flight = false;
        self.flush_pending = true;
    }

    /// Waits for the flush in flight on the caller's ring: `popCQE` first,
    /// `park` only once the CQ is empty.
    ///
    /// A completion that is not this writer's flush cannot be stepped here —
    /// `close` owns the flush queue, the thread's own drain owns everything
    /// else — so its slot retires and the completion is dropped.
    fn awaitFlush(self: *Self) void {
        const stream = self.stream orelse return;
        while (self.flush_in_flight) {
            const cqe = stream.ring.popCQE() orelse {
                stream.ring.park();
                continue;
            };
            if (self.ring_sink.inflight) |flush_task| {
                if (cqe.taskIdx() == flush_task) {
                    self.flushResult(cqe);
                    continue;
                }
            }
            self.ring_sink.slots.del(cqe.taskIdx());
        }
    }

    /// Drives every filled buffer's flush to its completion: the bring-tail's
    /// flush-then-append (designs/SNAPSHOTS.md §3.6).
    ///
    /// Startup-safe by contract: the caller is the thread that just opened the
    /// writer, before service, so no other writer shares its ring and a
    /// completion that is not this writer's flush can only be an already
    /// retired slot. Like `close`, it retries a parked submission and waits on
    /// the ring in flight; unlike `close`, it leaves the writer usable.
    pub fn flushAndWait(self: *Self) void {
        while (true) {
            if (self.flush_pending and !self.flush_in_flight) self.driveFlush();
            if (self.flush_in_flight) {
                self.awaitFlush();
                continue;
            }
            if (!self.flush_pending) return;

            // Nothing is in flight and no room could be taken: publish what
            // is pending and re-read the window, then wait for a completion.
            const stream = self.stream orelse return;
            stream.commit() catch return;
            const cqe = stream.ring.popCQE() orelse {
                stream.ring.park();
                continue;
            };
            if (self.ring_sink.inflight) |flush_task| {
                if (cqe.taskIdx() == flush_task) {
                    self.flushResult(cqe);
                    continue;
                }
            }
            self.ring_sink.slots.del(cqe.taskIdx());
        }
    }

    /// Drains the flush queue; releasing the descriptor belongs to the
    /// controller (§1.1).
    ///
    /// A parked submission gets its retry, the flush still in flight is awaited
    /// on the caller's ring, and the queue's slots retire with it. Best effort
    /// under a fault: a stopped writer has no completion left to wait for. The
    /// battery stays where it is — it belongs to the index thread, not to the
    /// file (§A3).
    pub fn drain(self: *Self) void {
        if (self.closed) return;
        self.closed = true;

        if (self.flush_pending and !self.flush_in_flight) self.driveFlush();
        self.awaitFlush();
        if (self.stream != null) {
            self.ring_sink.release();
            self.ring_sink.retire();
        }
    }
};

/// Where a read operation delivers its records (§5).
///
/// The state travels beside the op because the caller sets its own `st.state`
/// from it before applying — `applyIndexOp`'s contract, and the reason the
/// sink is not just the op's bytes.
pub const ReadSink = struct {
    ctx: ?*anyopaque = null,
    apply: *const fn (ctx: ?*anyopaque, state_idx: u128, op: []const u8) anyerror!void,
};

/// One read operation over a `WalReadFile`: the handle a `file_read` slot
/// carries, so its completion steps the walk it belongs to.
///
/// The merged stream is the file's flushed bytes `[0, file_len)` followed by
/// the battery's chain. It is parsed in block-sized pieces; a closed block ends
/// at its padding, everything else is framed alone.
pub const FileReadProcess = struct {
    const Self = @This();

    /// What one operation was asked for.
    pub const Task = union(enum) {
        /// The no-alternative readout: every committed record from the start.
        read_all,
        /// Deliver every record whose state is at or past this one.
        seek_then_read: u128,
    };

    /// Which half of the state machine the next completion steps.
    pub const State = enum { seek, read };

    /// Where the operation's block reads go: the thread's stream window and
    /// slot table on a live ring. The synchronous driver has neither.
    pub const Io = struct {
        stream: *zigring.StreamSQ,
        slots: *slots.RingSlots,
    };

    /// One block read to arm: where it starts and where it lands.
    pub const Request = struct {
        offset: u64,
        dst: []u8,
    };

    /// The file this operation walks.
    file: *WalReadFile,
    task: Task,
    state: State,
    sink: ReadSink,

    /// One block of the merged stream lands here: the file half first, the
    /// battery half copied in behind it.
    buf: []u8,
    /// Bytes of `buf` this block occupies.
    avail: usize = 0,
    /// Bytes of this block the file holds; the rest is battery bytes.
    file_part: usize = 0,
    /// The merged stream's file half: the file's effective length.
    file_len: u64 = 0,
    /// The merged stream's end: `file_len` plus the battery's chain.
    extent: u64 = 0,
    /// The block being armed, loaded or parsed.
    block: u64 = 0,
    /// Seek window: blocks still to probe, and the last probe whose first
    /// record was at or below the target.
    lo: u64 = 0,
    hi: u64 = 0,
    best: ?u64 = null,
    /// Set once the readout has nothing left to deliver.
    done: bool = false,

    /// Steps the state machine as far as it goes without a completion.
    ///
    /// A block made only of battery bytes never reaches the ring — the chain's
    /// half is plain `memcpy` — so it is delivered here and the walk moves on
    /// inside the call. The answer is the block read to arm, or null once
    /// everything the stream holds was delivered.
    pub fn advance(self: *Self) anyerror!?Request {
        while (!self.done) {
            switch (self.state) {
                .seek => {
                    if (self.lo < self.hi) {
                        self.block = (self.lo + self.hi) / 2;
                        return self.stage();
                    }
                    // Converged: the readout starts at the last block found at
                    // or below the target, or at the first record when no block
                    // was.
                    self.state = .read;
                    self.block = self.best orelse 0;
                },
                .read => {
                    if (self.block * BLOCK >= self.extent) {
                        self.done = true;
                        return null;
                    }
                    if (self.stage()) |request| return request;
                    try self.consume(0);
                },
            }
        }
        return null;
    }

    /// A block read landed: `file_bytes` bytes of the block's file half are in
    /// the buffer. The seek probes the block's first record, the readout
    /// parses it.
    pub fn consume(self: *Self, file_bytes: usize) anyerror!void {
        // A short read means the file ended early: the bytes it never returned
        // are not part of the stream.
        self.avail -= self.file_part - file_bytes;
        switch (self.state) {
            .seek => self.probe(),
            .read => {
                try self.parse(self.avail);
                self.block += 1;
            },
        }
    }

    /// Drives the operation to its end.
    ///
    /// With a ring every block read leaves as one `pushReadOffset` through the
    /// stream window and its completion steps the walk — §5's startup driver,
    /// pumping `popCQE`/`park` on the owning index thread. Without one the same
    /// steps run against `pread`, which is how a buffered filesystem and a
    /// logic test read the same stream.
    pub fn drive(self: *Self, io: ?Io) anyerror!void {
        while (true) {
            const request = try self.advance() orelse break;
            const file_bytes = if (io) |ring| try self.ringRead(ring, request) else try self.pread(request);
            try self.consume(file_bytes);
        }
    }

    /// One completion of a read this operation armed: the slot retires, the
    /// block lands and the next read arms on the same stream.
    pub fn onCQE(self: *Self, io: Io, cqe: zigring.CQE) anyerror!void {
        io.slots.del(cqe.taskIdx());
        if (cqe.res < 0) return error.IO;
        try self.consume(@intCast(cqe.res));
        if (try self.advance()) |request| try self.arm(io, request);
    }

    /// Stages `self.block`: the battery half is copied into the buffer and the
    /// file half's read is returned, or null when the block lies entirely in
    /// the battery.
    fn stage(self: *Self) ?Request {
        const start = self.block * BLOCK;
        const avail: usize = @intCast(@min(BLOCK, self.extent - start));
        const file_part: usize = @intCast(@min(avail, self.file_len -| start));
        self.avail = avail;
        self.file_part = file_part;
        if (avail > file_part) self.copyChain(self.buf[file_part..avail], start + file_part);
        if (file_part == 0) return null;
        // Every read this process arms is a direct one, so its length must be a
        // multiple of the LBA: `flushedLen` rounds the file down to one, and
        // `BLOCK` is a multiple by `validateWal`'s rule, which leaves both
        // sources of `file_part` aligned.
        std.debug.assert(file_part % @as(usize, self.file.lba) == 0);
        return .{ .offset = start, .dst = self.buf[0..file_part] };
    }

    /// One seek probe: a mebibyte boundary is always a record start, so the
    /// block's first record decides which half of the window the target falls
    /// in.
    fn probe(self: *Self) void {
        const target = switch (self.task) {
            .seek_then_read => |state_idx| state_idx,
            .read_all => unreachable,
        };

        var first: ?u128 = null;
        if (self.avail != 0) {
            if (decodeRecord(self.buf[0..self.avail])) |record| {
                first = record.state_idx;
            } else |_| {}
        }

        if (first) |state_idx| {
            if (state_idx <= target) {
                self.best = self.block;
                self.lo = self.block + 1;
                return;
            }
        }
        self.hi = self.block;
    }

    /// Parses one block of the merged stream and delivers its records.
    ///
    /// A closed block's CRC match ends parsing at its padding — a padding run
    /// parses as state 0, the reserved empty state framing refuses — and the
    /// walk goes on with the next block. Everything else is framed alone: a
    /// record that does not fit is torn, dropped, and the readout stops there.
    /// Nothing is ever repaired.
    fn parse(self: *Self, avail: usize) anyerror!void {
        const bytes = self.buf[0..avail];
        const closed = avail == BLOCK and closedBlock(bytes);
        const limit = if (closed) BLOCK_CONTENT else avail;

        var pos: usize = 0;
        while (pos < limit) {
            const record = decodeRecord(bytes[pos..limit]) catch {
                if (!closed) self.done = true;
                return;
            };
            try self.deliver(record.state_idx, record.op);
            pos += record.len;
        }
    }

    /// Hands one record to the sink, unless the operation seeks past it. No
    /// arithmetic is done on the state: a jump is legitimate inside one file.
    fn deliver(self: *Self, state_idx: u128, op: []const u8) anyerror!void {
        switch (self.task) {
            .read_all => {},
            .seek_then_read => |target| if (state_idx < target) return,
        }
        try self.sink.apply(self.sink.ctx, state_idx, op);
    }

    /// Copies the battery's chain into the block: the merged stream's second
    /// half is plain `memcpy`, never ring traffic.
    fn copyChain(self: *Self, dst: []u8, offset: u64) void {
        const area = self.file.area orelse return;
        const lba: usize = self.file.lba;
        var copied: usize = 0;
        var at = offset;
        while (copied < dst.len) {
            const ordinal = at / lba;
            const within: usize = @intCast(at % lba);
            const take = @min(dst.len - copied, lba - within);
            const slot = area.data[bufferIdx(ordinal, self.file.buffers) * lba + within ..][0..take];
            @memcpy(dst[copied..][0..take], slot);
            copied += take;
            at += take;
        }
    }

    /// Arms one block read: a slot from the thread's table, the SQE through the
    /// stream window, then the commit that publishes it. Reads carry no
    /// `rw_flags`, and never go through a direct `Ring.push*` — the stream owns
    /// this ring's submission cursor (§F2).
    fn arm(self: *Self, io: Io, request: Request) anyerror!void {
        const task_idx = io.slots.add(.{ .file_read = .{
            .file_process = self,
            .offset = request.offset,
            .buf = request.dst,
        } }) catch return error.NoFreeSlots;

        if (io.stream.pushReadOffset(self.file.fd, task_idx, request.offset, request.dst, .{}) == null) {
            io.slots.del(task_idx);
            return error.RingFull;
        }
        io.stream.commit() catch |err| {
            io.slots.del(task_idx);
            return err;
        };
    }

    /// Arms the read and waits for its completion on the caller's ring.
    ///
    /// A completion that is not this operation's read cannot be stepped here —
    /// the thread's own drain owns everything else — so its slot retires and
    /// the walk waits on.
    fn ringRead(self: *Self, io: Io, request: Request) anyerror!usize {
        while (true) {
            self.arm(io, request) catch |err| switch (err) {
                // The window is momentarily full: nothing was reserved, so the
                // commit slides it and the same read is armed again.
                error.RingFull => {
                    try io.stream.commit();
                    continue;
                },
                else => return err,
            };
            break;
        }

        while (true) {
            const cqe = io.stream.ring.popCQE() orelse {
                io.stream.ring.park();
                continue;
            };
            const mine = if (io.slots.get(cqe.taskIdx())) |ctx| switch (ctx) {
                .file_read => |read| read.file_process == self,
                else => false,
            } else false;
            io.slots.del(cqe.taskIdx());
            if (!mine) continue;
            if (cqe.res < 0) return error.IO;
            return @intCast(cqe.res);
        }
    }

    /// The synchronous driver: one `pread` of the block's file half.
    fn pread(self: *Self, request: Request) anyerror!usize {
        const at: posix.off_t = @intCast(request.offset);
        const res = std.os.linux.pread(self.file.fd, request.dst.ptr, request.dst.len, at);
        const errno = std.os.linux.errno(res);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        return res;
    }
};

/// Whether a full block is closed: its last four bytes are the CRC32C of its
/// content, padding included (§4). A mismatch — or a block the merged stream
/// does not fill — is read by framing alone.
fn closedBlock(bytes: []const u8) bool {
    if (bytes.len != BLOCK) return false;
    const stored = std.mem.readInt(u32, bytes[BLOCK_CONTENT..][0..CRC_LEN], .little);
    return stored == blog.crc32c.hardwareCrc32C(bytes[0..BLOCK_CONTENT]);
}

/// The battery's half of the merged stream: the chain from ordinal `from` on,
/// walked by §5's predicate, in bytes. Plain mode has no chain — its battery is
/// DRAM and gone after a restart.
pub fn chainLen(file: *const WalReadFile, from: u64) u64 {
    const area = file.area orelse return 0;
    const lba: u64 = file.lba;

    var len: u64 = 0;
    var ordinal = from;
    // The slots ring, and a chain one file writes can never lap it: the writer
    // keeps one buffer free, so it stops at the terminator before the wrap.
    var lap: u32 = 0;
    while (lap < file.buffers) : (lap += 1) {
        const header = &area.headers[bufferIdx(ordinal, file.buffers)];
        switch (walkVerdict(header, ordinal, file.lba)) {
            .full => len += lba,
            .tail => |data_len| return len + data_len,
            else => return len,
        }
        ordinal += 1;
    }
    return len;
}

/// The read side of one WAL file: the descriptor and the pair's geometry.
/// Every read operation mints its own `FileReadProcess`, so several can walk
/// one file — a reader beside a live writer included (§5's concurrency rule).
pub const WalReadFile = struct {
    const Self = @This();

    fd: posix.fd_t,
    host_idx: u8,
    index_idx: u16,
    /// The file's name tag: the state every record in it chains on top of.
    tag: u128,
    lba: u32,
    buffers: u32,
    /// The pair's battery area — the merged stream's second half. Null is a
    /// reader with no battery behind it, a shape only a test wants.
    area: ?Area,

    /// Opens a reader over `fd`, wired to the pair's geometry. `area` is the
    /// pair's battery area, or null where a test reads the file alone.
    pub fn init(
        fd: posix.fd_t,
        wal_cfg: config.Wal,
        area: ?Area,
        host_idx: u8,
        index_idx: u16,
        tag: u128,
    ) Self {
        return .{
            .fd = fd,
            .host_idx = host_idx,
            .index_idx = index_idx,
            .tag = tag,
            .lba = wal_cfg.lba(),
            .buffers = wal_cfg.buffers(),
            .area = area,
        };
    }

    /// Mints one read operation over this file: `read_all`, or a seek to a
    /// state and a readout from there. The caller owns the result and releases
    /// it with `endRead`; the walk is driven by `drive` (and stepped by
    /// `onCQE` on a live ring).
    pub fn beginRead(
        self: *Self,
        allocator: std.mem.Allocator,
        task: FileReadProcess.Task,
        sink: ReadSink,
    ) !*FileReadProcess {
        const page = std.heap.pageSize();
        const raw = allocator.rawAlloc(BLOCK, .fromByteUnits(page), @returnAddress()) orelse
            return error.OutOfMemory;
        const buf = raw[0..BLOCK];
        errdefer allocator.rawFree(buf, .fromByteUnits(page), @returnAddress());

        const process = try allocator.create(FileReadProcess);
        errdefer allocator.destroy(process);

        const file_len = flushedLen(try res_handle.fileSize(self.fd), self.lba);
        const file_blocks = (file_len + BLOCK - 1) / BLOCK;
        process.* = .{
            .file = self,
            .task = task,
            .state = .read,
            .sink = sink,
            .buf = buf,
            .file_len = file_len,
            .extent = file_len + chainLen(self, file_len / self.lba),
            .lo = 0,
            .hi = file_blocks,
        };
        // A seek has nothing to search when no block starts inside the file's
        // flushed half: the stream starts at its first record either way.
        switch (task) {
            .seek_then_read => if (file_blocks != 0) {
                process.state = .seek;
            },
            .read_all => {},
        }
        return process;
    }

    /// Releases a read operation's block buffer.
    pub fn endRead(self: *Self, allocator: std.mem.Allocator, process: *FileReadProcess) void {
        _ = self;
        const page = std.heap.pageSize();
        allocator.rawFree(process.buf, .fromByteUnits(page), @returnAddress());
        allocator.destroy(process);
    }
};

const testing = std.testing;

// ============================================================================
// The write path (stage C)
// ============================================================================

/// The sink the tests drive by hand: `room` can refuse, `submit` counts the
/// run it was handed and completes it at once unless `hold` is set. A held
/// sink is how a test sees the battery's committed lines without the
/// reclamation that follows a completed flush.
pub const TestSink = struct {
    pub var submits: usize = 0;
    /// Buffers retired by the completions this sink made: a coalesced run
    /// retires as many as it holds in one submission.
    pub var retired: usize = 0;
    pub var last_ordinal: u64 = 0;
    pub var last_count: u32 = 0;
    pub var hold: bool = true;
    pub var refusal: ?WalError = null;

    pub fn reset(hold_completions: bool) void {
        submits = 0;
        retired = 0;
        last_ordinal = 0;
        last_count = 0;
        hold = hold_completions;
        refusal = null;
    }

    fn room(ctx: ?*anyopaque, writer: *WalWriteFile) WalError!void {
        _ = ctx;
        _ = writer;
        if (refusal) |err| return err;
    }

    fn submit(ctx: ?*anyopaque, writer: *WalWriteFile, ordinal: u64, count: u32) void {
        _ = ctx;
        std.debug.assert(writer.flush_in_flight);
        submits += 1;
        last_ordinal = ordinal;
        last_count = count;
        if (hold) return;
        retired += count;
        writer.flushComplete(count);
    }

    pub fn install(writer: *WalWriteFile) void {
        writer.sink = .{ .room = room, .submit = submit };
    }
};

/// Records every persisted control line in order, so a test can assert the
/// terminator-before-commit rule and the commit-last shape.
pub const PublishLog = struct {
    const Entry = struct {
        seq: u64,
        data_len: u32,
        crc: u32,
        filled: bool,
        last_state: u128,
    };

    pub var entries: [4096]Entry = undefined;
    pub var len: usize = 0;

    pub fn reset() void {
        len = 0;
    }

    fn hook(writer: *WalWriteFile, header: *BufferHeader) void {
        _ = writer;
        if (len >= entries.len) return;
        entries[len] = .{
            .seq = header.buffer_seq,
            .data_len = header.data_len,
            .crc = header.crc_running,
            .filled = header.flags & FLAG_FILLED != 0,
            .last_state = header.last_state,
        };
        len += 1;
    }

    pub fn install(writer: *WalWriteFile) void {
        writer.persist_hook = hook;
    }
};

/// Everything an admission refusal must leave untouched: every control line
/// plus the writer's own scalars.
pub const Snapshot = struct {
    headers: []BufferHeader,
    head: u128,
    current: u64,
    cursor: u32,
    flushed_upto: u64,
    free: usize,

    pub fn take(writer: *const WalWriteFile) !Snapshot {
        return .{
            .headers = try testing.allocator.dupe(BufferHeader, writer.headers),
            .head = writer.head,
            .current = writer.current,
            .cursor = writer.cursor,
            .flushed_upto = writer.flushed_upto,
            .free = writer.freeBuffers(),
        };
    }

    pub fn deinit(self: *Snapshot) void {
        testing.allocator.free(self.headers);
    }

    pub fn expectUnchanged(self: *const Snapshot, writer: *const WalWriteFile) !void {
        try testing.expectEqual(self.head, writer.head);
        try testing.expectEqual(self.current, writer.current);
        try testing.expectEqual(self.cursor, writer.cursor);
        try testing.expectEqual(self.flushed_upto, writer.flushed_upto);
        try testing.expectEqual(self.free, writer.freeBuffers());
        for (self.headers, writer.headers) |before, after| {
            try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&after));
        }
    }
};

/// An op payload of `len` bytes, seeded so different records differ.
pub fn payload(allocator: std.mem.Allocator, len: usize, seed: u8) ![]u8 {
    const data = try allocator.alloc(u8, len);
    for (data, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% seed);
    return data;
}

// ============================================================================
// The flush over the ring (stage D)
// ============================================================================

// ============================================================================
// PMEM mode (stage E)
// ============================================================================

// ============================================================================
// The read path (stage F)
// ============================================================================

/// One record exactly fills one 64 KiB buffer of the geometry these tests use:
/// the state's 16 bytes and the three-byte length field are the rest.
pub const fill_op: usize = 65536 - 16 - 3;

/// The op one record carries, seeded by its own state, so a readout is checked
/// without keeping every byte that went in.
pub fn recordOp(buf: []u8, state: u128, salt: u8) void {
    const seed: u8 = @as(u8, @truncate(state)) +% salt;
    for (buf, 0..) |*byte, i| byte.* = @truncate(i *% 37 +% @as(usize, seed));
}

/// The file offset of record `index` in the fixture's layout: whole buffers per
/// record, one padding buffer closing each block.
pub fn syntheticOffset(index: usize, lba: u32) u64 {
    const per_block = BLOCK / lba - 1;
    return @as(u64, index / per_block) * BLOCK + @as(u64, index % per_block) * lba;
}

/// Collects what a walk delivers, so a readout can be compared with what went
/// in.
pub const Delivered = struct {
    states: [128]u128 = undefined,
    ops: [128][]u8 = undefined,
    len: usize = 0,

    fn sink(ctx: ?*anyopaque, state_idx: u128, op: []const u8) anyerror!void {
        const self: *Delivered = @ptrCast(@alignCast(ctx.?));
        if (self.len >= self.states.len) return error.DeliveredTooMany;
        self.states[self.len] = state_idx;
        self.ops[self.len] = try testing.allocator.dupe(u8, op);
        self.len += 1;
    }

    pub fn deinit(self: *Delivered) void {
        for (self.ops[0..self.len]) |op| testing.allocator.free(op);
        self.len = 0;
    }

    pub fn drain(self: *Delivered) ReadSink {
        return .{ .ctx = self, .apply = sink };
    }
};

/// Rewrites the scratch file with the first `len` bytes of `content`, flipping
/// the byte at `flip` when there is one.
pub fn mutate(scratch: posix.fd_t, content: []const u8, len: usize, flip: ?usize) !void {
    const errno = std.os.linux.errno(std.os.linux.ftruncate(scratch, 0));
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    try res_handle.pwriteAll(scratch, content[0..len], 0);

    const at = flip orelse return;
    if (at >= len) return;
    const flipped = [_]u8{content[at] ^ 0xFF};
    try res_handle.pwriteAll(scratch, &flipped, at);
}

comptime {
    if (@import("builtin").is_test) {
        @import("wal_test.zig").run(@This());
    }
}
