//! Write-ahead log: the battery layout, the file naming and the writer.
//!
//! Stages A to E of designs/wal-steps.md: the format constants, the
//! `BufferHeader` control line, the record framing, the block framing and its
//! CRC, the pair/area partition math, the path convention, the writer's
//! admission and copy pipeline over the battery, its explicit flush state
//! machine, and PMEM mode — the battery's publishes through `barrier.zig` and
//! the recovery walk a reopen resumes from. The walk is the primary recovery
//! path in both modes; in `pmem` the NVDIMM battery outlives the process, while
//! in `shmem` the tmpfs battery is lost on system reboot, so shutdown writes the
//! live tail to the WAL file and startup restores it (or a verified file parse
//! supplies the frontier) before the walk/read — designs/wal-treatment.md. The
//! read path pulls records from its consumers; the format core stays pure — no
//! descriptor, no battery, no ring — and the writer's flushes are pumped by its
//! owner.
//!
//! The specification is designs/wal-impl.md: §2 for the battery, §3 for the
//! write path, §5 for the read path, with the shmem/pmem tail rules in
//! designs/wal-treatment.md. One index — a mirror included — owns one WAL file
//! per data set, and a pair `(host_idx, index_idx)` owns one battery area for as
//! long as its index thread lives.

const std = @import("std");
const posix = std.posix;
const blog = @import("blog");
const binary = @import("binary.zig");
const config = @import("config.zig");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");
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

// Outer WAL frame key rule: `state_idx` is the non-decreasing chain revision,
// not the canonical consensus slice carried inside the opaque `op` bytes. A
// normal consensus append uses `max(writer.head, entry.slice)`; a late verdict
// for an already-superseded slice uses the current writer head. During snapshot
// adoption `CompositeWriter` uses `max(new.head, old.head, slice)` for both
// writers.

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
// Tagged consensus entries
// ============================================================================

// Pair mapping: for a consensus entry, a pair `(host_idx, index_idx)` names the
// consensus log host in `host_idx` (`index_idx` is the index thread's own
// index). Every index thread appends the accepted records and observed terminal
// verdicts of every log it mirrors to that log's pair WAL inside its own
// controller.

/// The magic prefix that tags a consensus entry inside an opaque WAL op.
pub const consensus_magic = "CLGWAL1\x00";
/// Alias spelling for callers that prefer the constant convention of `BLOCK`.
pub const CONSENSUS_MAGIC = consensus_magic;

/// What one tagged consensus entry records.
pub const ConsensusKind = enum(u8) {
    /// A log record body with its current status.
    record = 1,
    /// A terminal verdict for an existing record position (empty body).
    verdict = 2,
};

/// The status carried by a tagged consensus entry.
pub const ConsensusStatus = enum(u8) {
    none = 0,
    committed = 1,
    rejected = 2,
};

/// Fixed bytes before the `body_len` uvarint: magic || kind || slice ||
/// position || status.
const consensus_fixed_len: usize = 8 + 1 + 16 + 8 + 1;

/// Upper bound on a tagged body that can still fit one WAL frame. The frame
/// itself adds 16 bytes of state and at most a 3-byte uvarint for any op this
/// large; the tagged header adds its own fixed bytes and a 3-byte body length.
pub const MAX_CONSENSUS_BODY: usize = BLOCK_CONTENT - 16 - 3 - consensus_fixed_len - 3;

/// One decoded tagged consensus entry. `body` borrows the op bytes it was
/// decoded from and is the exact `encodeLogBody` body.
pub const ConsensusEntry = struct {
    kind: ConsensusKind,
    slice: u128,
    position: u64 = 0,
    status: ConsensusStatus = .none,
    body: []const u8 = &.{},
};

/// One opaque WAL op classified by its tag: untagged bytes are legacy data-set
/// records and keep the existing startup replay path.
pub const DecodedEntry = union(enum) {
    legacy: []const u8,
    consensus: ConsensusEntry,
};

/// The encoded length of a tagged entry carrying a `body_len`-byte body.
pub fn consensusEntryLen(body_len: usize) usize {
    return consensus_fixed_len + binary.uvarintLen(@as(u64, @intCast(body_len))) + body_len;
}

/// Encodes one tagged consensus entry:
/// `magic: 8 || kind: 1 || slice: u128le || position: u64le || status: 1 ||
/// body_len: uvarint || body`.
///
/// The body is copied verbatim: it is the exact `encodeLogBody` result. The
/// caller owns the returned bytes.
pub fn encodeConsensusEntry(allocator: std.mem.Allocator, entry: ConsensusEntry) ![]u8 {
    const body_len: u64 = @intCast(entry.body.len);
    const out = try allocator.alloc(u8, consensusEntryLen(entry.body.len));
    errdefer allocator.free(out);

    @memcpy(out[0..consensus_magic.len], consensus_magic);
    out[consensus_magic.len] = @backingInt(entry.kind);
    _ = binary.putU128(out[9..25], entry.slice) catch unreachable;
    _ = binary.putScalar(out[25..33], entry.position) catch unreachable;
    out[33] = @backingInt(entry.status);
    const len_len = binary.putUvarint(out[consensus_fixed_len..], body_len) catch unreachable;
    @memcpy(out[consensus_fixed_len + len_len ..][0..entry.body.len], entry.body);
    return out;
}

/// Whether `op` begins with the consensus magic tag.
pub fn isTaggedConsensus(op: []const u8) bool {
    return op.len >= consensus_magic.len and std.mem.eql(u8, op[0..consensus_magic.len], consensus_magic);
}

/// Strict decode of one tagged consensus entry.
///
/// Bad magic, an unknown kind, an invalid status, a truncated header or body,
/// an oversized body, a noncanonical body-length varint or trailing bytes after
/// the body are all `CorruptInput`. The returned body borrows `op`.
pub fn decodeConsensusEntry(op: []const u8) !ConsensusEntry {
    if (!isTaggedConsensus(op)) return error.CorruptInput;
    if (op.len < consensus_fixed_len) return error.CorruptInput;

    const kind = std.enums.fromInt(ConsensusKind, op[8]) orelse return error.CorruptInput;
    const slice = binary.getU128(op[9..25]) catch return error.CorruptInput;
    const position = binary.getScalar(u64, op[25..33]) catch return error.CorruptInput;
    const status = std.enums.fromInt(ConsensusStatus, op[33]) orelse return error.CorruptInput;

    const body_len_raw = binary.getUvarint(op[consensus_fixed_len..]) catch return error.CorruptInput;
    if (binary.uvarintLen(body_len_raw.value) != body_len_raw.len) return error.CorruptInput;
    const body_len = std.math.cast(usize, body_len_raw.value) orelse return error.CorruptInput;
    if (body_len > MAX_CONSENSUS_BODY) return error.CorruptInput;

    const body_start = consensus_fixed_len + body_len_raw.len;
    if (body_len > op.len - body_start) return error.CorruptInput;
    if (body_start + body_len != op.len) return error.CorruptInput;

    return .{
        .kind = kind,
        .slice = slice,
        .position = position,
        .status = status,
        .body = op[body_start..][0..body_len],
    };
}

/// Classifies one opaque WAL op. Untagged bytes are legacy data-set records;
/// a tagged op is decoded strictly, so a malformed tagged entry propagates
/// `CorruptInput` instead of silently falling back to legacy replay.
pub fn decodeEntry(op: []const u8) !DecodedEntry {
    if (!isTaggedConsensus(op)) return .{ .legacy = op };
    return .{ .consensus = try decodeConsensusEntry(op) };
}

/// How an append chooses the outer WAL frame's `state_idx`.
pub const ConsensusAppendMode = enum {
    /// Normal append: `max(writer.head, entry.slice)`.
    normal,
    /// Late verdict for an already-superseded slice: the current writer head,
    /// so the outer chain never moves backwards.
    late_verdict,
};

/// The outer WAL frame key for a consensus append.
pub fn consensusAppendState(writer: *const WalWriteFile, entry: ConsensusEntry, mode: ConsensusAppendMode) u128 {
    return switch (mode) {
        .normal => @max(writer.head, entry.slice),
        .late_verdict => writer.head,
    };
}

/// Appends one tagged consensus entry through a log host's pair writer.
///
/// The outer frame key follows the shared WAL chain rule; the canonical slice
/// rides inside the tagged op. The entry's own `kind` is encoded verbatim.
pub fn appendConsensusEntry(
    allocator: std.mem.Allocator,
    writer: *WalWriteFile,
    entry: ConsensusEntry,
    mode: ConsensusAppendMode,
) !u128 {
    const encoded = try encodeConsensusEntry(allocator, entry);
    defer allocator.free(encoded);

    const state_idx = consensusAppendState(writer, entry, mode);
    try writer.write(state_idx, writer.head, encoded);
    return state_idx;
}

/// Appends a `record` entry using `max(writer.head, entry.slice)`.
pub fn appendConsensusRecord(
    allocator: std.mem.Allocator,
    writer: *WalWriteFile,
    entry: ConsensusEntry,
) !u128 {
    var tagged = entry;
    tagged.kind = .record;
    return appendConsensusEntry(allocator, writer, tagged, .normal);
}

/// Appends a `verdict` entry using `max(writer.head, entry.slice)`.
pub fn appendConsensusVerdict(
    allocator: std.mem.Allocator,
    writer: *WalWriteFile,
    entry: ConsensusEntry,
) !u128 {
    var tagged = entry;
    tagged.kind = .verdict;
    return appendConsensusEntry(allocator, writer, tagged, .normal);
}

/// Appends a late `verdict` entry at the current writer head rather than
/// moving the outer chain backwards for an already-superseded slice.
pub fn appendLateConsensusVerdict(
    allocator: std.mem.Allocator,
    writer: *WalWriteFile,
    entry: ConsensusEntry,
) !u128 {
    var tagged = entry;
    tagged.kind = .verdict;
    return appendConsensusEntry(allocator, writer, tagged, .late_verdict);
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

/// A bounded tail parse failure (`designs/wal-treatment.md` §§2–3). A torn
/// suffix is deliberately not an error: the parser stops silently and reports
/// the intact prefix length `P`. Everything else that makes the chain
/// untrustworthy is refused here, and no overlay or frontier may be synthesized
/// from a refused parse.
pub const TailError = error{
    /// `decodeRecord` found the reserved zero `state_idx`.
    InvalidStateIdx,
    /// A fully framed record's `state_idx` is below the preceding record's.
    StateOrder,
    /// A frame header is corrupt (for example an overflowing length varint),
    /// as opposed to a frame cut short by the file end.
    MalformedFrame,
    /// A record frame extends across the end of its block's content area.
    BlockCrossing,
    /// A fully closed block's stored CRC32C does not match its content.
    ClosedBlockCrcMismatch,
    /// A closed block that should hold framed records is malformed.
    MalformedBlock,
    /// The in-memory window does not cover the last block and, when needed, its
    /// preceding closed block.
    MissingBlock,
};

/// The pure result of parsing a WAL file's final block and its sub-LBA tail
/// (`designs/wal-treatment.md` §3). The bounded parser produces it without file
/// I/O; these are exactly the facts the startup overlay and frontier recovery
/// consume.
///
/// `base_chain` is the chain at the start of the tail buffer (`base`), while
/// `crc_running`/`last_state` are the chain at `base + valid_prefix`: through
/// the last intact record for `P > 0`, or the chain at `base` for `P == 0`.
/// For `T == 0` the parse still yields the chain at the file's aligned end, so
/// the same helper can serve closed-block and frontier recovery.
pub const TailParse = struct {
    /// File size `S` in bytes.
    size: u64,
    /// Sub-LBA remainder `T = S % lba`.
    remainder: u32,
    /// Tail base offset `base = S - T`.
    base: u64,
    /// Tail buffer ordinal `base / lba`.
    ordinal: u64,
    /// Valid tail prefix length `P`, in `[0, remainder]`.
    valid_prefix: u32,
    /// Chain at `base + valid_prefix`: the running CRC32C through the end of
    /// the last intact record for `P > 0`, or the chain at `base` for `P == 0`.
    crc_running: u32,
    /// `state_idx` of the last intact record, or the entry state when the last
    /// block has no intact record.
    last_state: u128,
    /// Chain state at entry to the last block. `crc_running` is always `0`
    /// (a block boundary restarts the fold); `last_state` is the previous
    /// closed block's last record state, or `tag` for block 0.
    entry: Chain,
    /// Chain at `base`, the start of the tail buffer: the fold of the last
    /// block's content through `base`, and the state of the last record ending
    /// at or before `base` (or the entry state).
    base_chain: Chain,
};

/// The battery-independent frontier recovery a verified file parse supplies to
/// a `shmem` writer (`designs/wal-treatment.md` §5). It is only consulted when
/// the battery holds no trusted header/frontier at `ordinal`; a valid battery
/// header always wins.
///
/// `size` is the file size the parse covered and `ordinal` is
/// `flushedLen(size, lba) / lba`, the buffer where the chain resumes. `chain`
/// is the chain at that ordinal's extent 0: for `T > 0` the start of the tail
/// buffer, and for `T == 0` the file's aligned end.
pub const FrontierRecovery = struct {
    size: u64,
    ordinal: u64,
    chain: Chain,
};

/// Turns a successful tail parse into the frontier recovery a writer consumes.
pub fn frontierRecovery(parse: *const TailParse) FrontierRecovery {
    return .{
        .size = parse.size,
        .ordinal = parse.ordinal,
        .chain = parse.base_chain,
    };
}

/// Parses a file window `bytes` covering `[file_offset, file_offset + bytes.len)`
/// where the window ends exactly at the file's end and starts on a block
/// boundary. The window must contain the final block, and for a nonzero final
/// block its preceding fully closed block.
///
/// Records in the final (open) block are decoded with `decodeRecord`; a new CRC
/// fold starts at the block boundary while the state chain continues from the
/// previous closed block's last record state, or `tag` for block 0. The state
/// chain is non-decreasing (`state_idx >= prev`), not strictly increasing.
///
/// The final block with a tail is never closed, so its CRC slot is not
/// inspected. The preceding fully closed block is CRC-verified and its last
/// record supplies the entry state; a CRC failure refuses the parse instead of
/// trusting its chain. A record whose framed length runs past the file end is a
/// torn suffix: parsing stops there, and `valid_prefix` reports the intact tail
/// prefix `P = max(0, end_of_last_intact_record - base)`.
pub fn parseTail(
    bytes: []const u8,
    file_offset: u64,
    lba: u32,
    tag: u128,
) TailError!TailParse {
    std.debug.assert(lba != 0 and BLOCK % lba == 0);
    if (file_offset % BLOCK != 0) return error.MissingBlock;

    const size: u64 = file_offset + @as(u64, @intCast(bytes.len));
    const remainder: u32 = @intCast(size % lba);
    const base: u64 = size - remainder;
    const ordinal: u64 = base / lba;

    if (remainder == 0) {
        if (size == 0) {
            const entry = Chain{ .crc_running = 0, .last_state = tag };
            return .{
                .size = 0,
                .remainder = 0,
                .base = 0,
                .ordinal = 0,
                .valid_prefix = 0,
                .crc_running = 0,
                .last_state = tag,
                .entry = entry,
                .base_chain = entry,
            };
        }

        const last_block_index = blockOf(size - 1);
        const last_block_start = last_block_index * BLOCK;
        if (last_block_start < file_offset) return error.MissingBlock;
        const block_rel: usize = @intCast(last_block_start - file_offset);
        const entry = try entryChain(bytes, file_offset, last_block_index, tag);

        if (size == last_block_start + BLOCK) {
            // The final block is itself fully closed: verify its CRC, check its
            // records continue the state chain from `entry`, and take its last
            // record state. The next block starts at `base` with a fresh fold.
            if (bytes.len < block_rel or bytes.len - block_rel < BLOCK) return error.MissingBlock;
            const closed = try parseClosedBlock(bytes[block_rel..][0..BLOCK], entry.last_state);
            const chain = Chain{ .crc_running = 0, .last_state = closed.last_state };
            return .{
                .size = size,
                .remainder = 0,
                .base = size,
                .ordinal = ordinal,
                .valid_prefix = 0,
                .crc_running = chain.crc_running,
                .last_state = chain.last_state,
                .entry = entry,
                .base_chain = chain,
            };
        }

        const block_bytes = bytes[block_rel..];
        const info = try parseOpenBlock(block_bytes, block_bytes.len, entry);
        return .{
            .size = size,
            .remainder = 0,
            .base = size,
            .ordinal = ordinal,
            .valid_prefix = 0,
            .crc_running = info.chain.crc_running,
            .last_state = info.chain.last_state,
            .entry = entry,
            .base_chain = info.base_chain,
        };
    }

    const last_block_index = blockOf(base);
    const last_block_start = last_block_index * BLOCK;
    if (last_block_start < file_offset) return error.MissingBlock;
    const block_rel: usize = @intCast(last_block_start - file_offset);
    if (block_rel > bytes.len) return error.MissingBlock;
    const block_bytes = bytes[block_rel..];
    if (block_bytes.len > BLOCK) return error.MalformedBlock;

    const entry = try entryChain(bytes, file_offset, last_block_index, tag);
    const base_rel: usize = @intCast(base - last_block_start);
    const info = try parseOpenBlock(block_bytes, base_rel, entry);

    return .{
        .size = size,
        .remainder = remainder,
        .base = base,
        .ordinal = ordinal,
        .valid_prefix = info.valid_prefix,
        .crc_running = info.chain.crc_running,
        .last_state = info.chain.last_state,
        .entry = entry,
        .base_chain = info.base_chain,
    };
}

const ClosedBlockParse = struct {
    last_state: u128,
};

const OpenBlockParse = struct {
    valid_prefix: u32,
    chain: Chain,
    base_chain: Chain,
};

/// The chain at entry to `block_index`: `tag` at block 0, otherwise the last
/// record state of the CRC-verified previous closed block.
fn entryChain(
    bytes: []const u8,
    file_offset: u64,
    block_index: u64,
    tag: u128,
) TailError!Chain {
    if (block_index == 0) return .{ .crc_running = 0, .last_state = tag };

    const prev_block_start = (block_index - 1) * BLOCK;
    if (prev_block_start < file_offset) return error.MissingBlock;
    const rel: usize = @intCast(prev_block_start - file_offset);
    if (rel > bytes.len or bytes.len - rel < BLOCK) return error.MissingBlock;
    // The block before the previous one is outside the bounded window, so only
    // the records inside this closed block are checked against each other; the
    // final block's first record is checked against the returned state.
    const closed = try parseClosedBlock(bytes[rel..][0..BLOCK], null);
    return .{ .crc_running = 0, .last_state = closed.last_state };
}

/// Parses one fully closed block: verifies its stored CRC over the content area,
/// requires its records to keep the chain non-decreasing (against
/// `prev_state` when supplied, then across adjacent records), and returns its
/// last record state. Padding is the zero remainder after the last framed
/// record.
fn parseClosedBlock(block: []const u8, prev_state: ?u128) TailError!ClosedBlockParse {
    std.debug.assert(block.len == BLOCK);
    const stored = std.mem.readInt(u32, block[BLOCK_CONTENT..][0..CRC_LEN], .little);
    if (stored != blog.crc32c.hardwareCrc32C(block[0..BLOCK_CONTENT])) {
        return error.ClosedBlockCrcMismatch;
    }

    var pos: usize = 0;
    var earlier: ?u128 = prev_state;
    var last_state: u128 = 0;
    var have_record = false;
    while (pos < BLOCK_CONTENT) {
        const remaining = block[pos..BLOCK_CONTENT];
        if (allZero(remaining)) break;
        const rec = decodeRecord(remaining) catch |err| switch (err) {
            error.InvalidStateIdx => return error.InvalidStateIdx,
            error.CorruptInput => return error.MalformedBlock,
            else => return error.MalformedBlock,
        };
        if (earlier) |prev| {
            if (rec.state_idx < prev) return error.StateOrder;
        }
        earlier = rec.state_idx;
        last_state = rec.state_idx;
        have_record = true;
        pos += rec.len;
    }
    if (!have_record) return error.MalformedBlock;
    return .{ .last_state = last_state };
}

/// Parses the final open block (possibly with a tail) from its block start
/// through the file end. `base_rel` is the tail base relative to the block
/// start, and is the end of the block's aligned bytes.
fn parseOpenBlock(
    block_bytes: []const u8,
    base_rel: usize,
    entry: Chain,
) TailError!OpenBlockParse {
    std.debug.assert(base_rel <= block_bytes.len);

    var pos: usize = 0;
    var prev_state = entry.last_state;
    var last_state = entry.last_state;
    var state_at_base = entry.last_state;
    var last_end: usize = 0;

    while (pos < block_bytes.len) {
        const remaining = block_bytes[pos..];
        const rec = decodeRecord(remaining) catch |err| switch (err) {
            error.InvalidStateIdx => return error.InvalidStateIdx,
            error.CorruptInput => {
                // A corrupt varint is malformed; a frame that merely runs off
                // the file end is the normal torn suffix.
                if (malformedFrame(remaining)) return error.MalformedFrame;
                break;
            },
            else => return error.MalformedFrame,
        };

        const end = pos + rec.len;
        if (end > BLOCK_CONTENT) return error.BlockCrossing;
        if (rec.state_idx < prev_state) return error.StateOrder;
        prev_state = rec.state_idx;
        last_state = rec.state_idx;
        last_end = end;
        if (end <= base_rel) state_at_base = rec.state_idx;
        pos = end;
    }

    const valid_prefix: u32 = if (last_end > base_rel) @intCast(last_end - base_rel) else 0;
    const target_rel = if (valid_prefix > 0) last_end else base_rel;
    const base_crc = foldPrefix(block_bytes[0..base_rel]);
    const target_crc = if (target_rel == base_rel) base_crc else foldPrefix(block_bytes[0..target_rel]);

    return .{
        .valid_prefix = valid_prefix,
        .chain = .{ .crc_running = target_crc, .last_state = last_state },
        .base_chain = .{ .crc_running = base_crc, .last_state = state_at_base },
    };
}

fn foldPrefix(bytes: []const u8) u32 {
    if (bytes.len == 0) return 0;
    return blog.crc32c.composedCrc32C(0, bytes);
}

fn allZero(bytes: []const u8) bool {
    for (bytes) |byte| if (byte != 0) return false;
    return true;
}

fn headerIsZero(header: *const BufferHeader) bool {
    if (header.data_len != 0 or header.flags != 0 or header.buffer_seq != 0) return false;
    if (header.crc_running != 0 or header.snapshot_in_progress != 0 or header.new_wal_buffer_idx != 0) return false;
    if (header.last_state != 0 or header.target_state != 0) return false;
    return allZero(&header._pad_tail);
}

/// Whether `decodeRecord`'s `CorruptInput` on `remaining` came from a malformed
/// length varint rather than a frame simply cut off by the file end.
fn malformedFrame(remaining: []const u8) bool {
    if (remaining.len < 16) return false;
    var i: usize = 16;
    var shift: u32 = 0;
    while (i < remaining.len) : (i += 1) {
        const byte = remaining[i];
        if (shift >= 64) return true;
        const bits: u64 = byte & 0x7f;
        if (shift == 63 and bits > 1) return true;
        if (byte & 0x80 == 0) return false;
        shift += 7;
    }
    return false;
}

/// The extent of a battery line when it is a valid `full`, `tail`, or
/// `terminator` for `ordinal`; `null` for stale, foreign, or torn metadata.
/// This is exactly `walkVerdict`'s accepted forms, with the terminator's
/// extent being zero.
pub fn batteryTailExtent(
    header: *const BufferHeader,
    ordinal: u64,
    lba: u32,
) ?u32 {
    return switch (walkVerdict(header, ordinal, lba)) {
        .full => |len| len,
        .tail => |len| len,
        .terminator => 0,
        .stale, .torn => null,
    };
}

/// Battery priority (`designs/wal-treatment.md` §3): the battery wins only when
/// the slot at `ordinal` is a valid `full`/`tail`/`terminator` line of that
/// same ordinal with extent at least the file's valid tail prefix `P`. A
/// shorter valid tail, a zero-extent terminator when `P > 0`, and any
/// stale/foreign/torn line all lose. When `P == 0`, a valid terminator has
/// extent `0 >= P` and therefore wins (the operation is idempotent).
pub fn batteryWins(
    header: *const BufferHeader,
    ordinal: u64,
    lba: u32,
    valid_prefix: u32,
) bool {
    const extent = batteryTailExtent(header, ordinal, lba) orelse return false;
    return extent >= valid_prefix;
}

/// What `applyTailOverlay` did to the battery slot.
pub const TailOverlay = enum {
    /// `T == 0`: there is no sub-LBA tail to overlay.
    no_tail,
    /// The battery slot already holds a valid same-ordinal line with extent at
    /// least `P`; the file leaves it untouched.
    battery_kept,
    /// The file's tail (or the `P == 0` terminator) replaced the slot.
    applied,
};

/// Applies the pure startup overlay policy to `area` from a parse and the
/// file's tail bytes starting at `parse.base`.
///
/// For `P > 0`, copies exactly `P` bytes into the slot's data and synthesizes
/// the header (`data_len = P`, `flags = 0`, `buffer_seq = ordinal`, the parsed
/// `crc_running`/`last_state`, and zero adoption fields). For `P == 0`, copies
/// no data and synthesizes the matching terminator. The two prefixes are never
/// merged and bytes beyond `data_len` are left untouched.
pub fn applyTailOverlay(
    area: Area,
    lba: u32,
    parse: *const TailParse,
    file_tail: []const u8,
) TailOverlay {
    if (parse.remainder == 0) return .no_tail;
    const buffers: u32 = @intCast(area.headers.len);
    std.debug.assert(area.data.len == @as(usize, buffers) * @as(usize, lba));
    std.debug.assert(parse.valid_prefix <= parse.remainder);
    std.debug.assert(parse.valid_prefix <= file_tail.len);

    const slot = bufferIdx(parse.ordinal, buffers);
    const header = &area.headers[slot];
    if (batteryWins(header, parse.ordinal, lba, parse.valid_prefix)) {
        return .battery_kept;
    }

    const p: usize = parse.valid_prefix;
    if (p > 0) {
        const dst = area.data[slot * @as(usize, lba) ..][0..p];
        @memcpy(dst, file_tail[0..p]);
    }
    header.* = .{
        .data_len = parse.valid_prefix,
        .flags = 0,
        .buffer_seq = parse.ordinal,
        .crc_running = parse.crc_running,
        .snapshot_in_progress = 0,
        .new_wal_buffer_idx = 0,
        .last_state = parse.last_state,
        .target_state = 0,
        ._pad_tail = @splat(0),
    };
    return .applied;
}

/// The effective length of a WAL file: every whole buffer, the torn tail of the
/// last one dropped (§3.4). A block is a whole number of buffers, so this also
/// never cuts a block.
pub fn flushedLen(size: u64, lba: u32) u64 {
    return size & ~(@as(u64, lba) - 1);
}

// ============================================================================
// The writer
// ============================================================================

/// One flush handed to the ring: a run of consecutive filled buffers starting
/// at `ordinal`, at its file `offset`, as one aligned slice.
pub const FlushOp = struct {
    ordinal: u64,
    offset: u64,
    data: []u8,
};

/// One flush completion handed back to the writer.
pub const FlushDone = union(enum) {
    ok: u64,
    err: std.os.linux.E,
};

/// One data set's write side: a descriptor, the pair's battery view and the
/// chain state that keeps the records contiguous.
///
/// The tag is the file's base state — the state its first record must chain
/// from — and `head` is the state the next record must chain from. At open they
/// coincide; the recovery walk supersedes `head` from the battery's chain (or,
/// in `shmem` when the battery lost its frontier, the verified file recovery of
/// designs/wal-treatment.md §5) in the later stages.
pub const WalWriteFile = struct {
    const Self = @This();

    fd: res_handle.FileHandle,
    host_idx: u8,
    index_idx: u16,
    /// The file's name tag, opaque to the writer.
    tag: u128,
    /// The state the next record must chain from.
    head: u128,
    /// Owned copy of the exact WAL leaf path, when the controller that built
    /// this writer supplied one for the temporary non-direct tail operations.
    /// `null` stays valid for pure tests that never perform a tail operation;
    /// the owning controller frees it on every close, retire, release and
    /// deinit path.
    path: ?[:0]u8 = null,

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
    /// A submission was refused by backpressure: the caller retries it.
    flush_pending: bool = false,
    /// How many buffers the flush in flight covers.
    inflight_count: u32 = 0,
    /// An OS error stopped this writer; it refuses everything from then on.
    faulted: bool = false,
    /// The ordinal of the buffer receiving bytes now.
    current: u64 = 0,
    /// Bytes already written into the current buffer.
    cursor: u32 = 0,
    /// Set once the writer is closed; the writer is unusable afterwards.
    closed: bool = false,
    /// The last committed state at or before `flushed_upto`'s extent 0: the
    /// `last_state` a resume there continues from, so the zero-terminator a
    /// completed flush publishes can carry it.
    flushed_state: u128,
    /// The fold of the block containing `flushed_upto`, at its extent 0.
    flushed_crc: u32 = 0,
    /// Optional battery-independent frontier recovery from a verified file
    /// parse. Set only by the controller for `shmem` startup; `pmem` and pure
    /// tests leave it null unless they exercise recovery directly.
    recovery: ?FrontierRecovery = null,
    /// Optional observer of every control line publish — the writeback and the
    /// fence in PMEM mode happen first — so a test can assert the commit-last
    /// order.
    publish_log: ?*PublishLog = null,
    /// The thread's logger, when it has one: the stop's diagnostic goes here
    /// (§3.5). Null where nothing logs.
    logger: ?*resources.LoggerStuff = null,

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

    /// Recovers the chain a reopen resumes from: the battery's own chain (§3.4),
    /// with the `shmem` file fallback of designs/wal-treatment.md §5.
    ///
    /// In `pmem` the battery outlives the process and is the one source. In
    /// `shmem` the tmpfs battery can be lost on reboot; the startup overlay has
    /// already restored a sub-LBA tail into the battery before this walk
    /// (designs/wal-treatment.md §3), and `recovery` supplies a verified file
    /// parse when the battery has no trusted frontier. `size` is the file's
    /// length and its effective length counts the buffers the file itself has
    /// flushed, so the walk starts at the first buffer it has not and stops where
    /// §5's table stops — a stale control line, the zero-terminator, the live
    /// tail, torn metadata. The line it stopped at yields the resume point:
    /// `current` and `cursor` are the buffer and the byte the next record starts
    /// at, `head` is the state it must chain from, and the stopped line carries
    /// the fold to continue its block with.
    ///
    /// A stop on a line this file never published — a stale lap or torn
    /// metadata — republishes it as its zero-terminator first, so the battery's
    /// core invariant (a data area receives bytes only after its control line is
    /// a terminator for its ordinal) holds for the resumed writer too.
    ///
    /// When the battery holds no trusted frontier at `flushed`, an optional
    /// verified file recovery (`recovery`, set only for `shmem` startup) supplies
    /// the pair: for `T > 0` the chain at the start of the tail buffer, and for
    /// `T == 0` the chain at the file's aligned end. A valid battery header is
    /// never overridden; it is only a fallback.
    pub fn walk(self: *Self, size: u64) !void {
        const flushed = flushedLen(size, self.lba) / self.lba;

        const recovery: ?FrontierRecovery = blk: {
            const parsed = self.recovery orelse break :blk null;
            if (parsed.size != size or parsed.ordinal != flushed) break :blk null;
            break :blk parsed;
        };

        // The flush frontier's pair: what the first reclamation of the resumed
        // writer publishes, and the resume point when the walk cannot move.
        const frontier = self.flushFrontier(flushed, recovery);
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
    /// reaches that slot again only `buffers` ordinals later.
    ///
    /// A valid battery header always wins: its own terminator, or the preceding
    /// terminator chain. Only when neither is readable does the verified file
    /// recovery (`recovery`, set only for `shmem` startup by
    /// designs/wal-treatment.md §5), when present, supply the pair; `pmem` never
    /// carries one, so with neither readable its fallback stays the empty fold
    /// and the tag as the base.
    fn flushFrontier(self: *const Self, ordinal: u64, recovery: ?FrontierRecovery) Chain {
        if (self.batteryFrontier(ordinal)) |chain| return chain;
        if (recovery) |parsed| return parsed.chain;
        return .{ .crc_running = 0, .last_state = self.tag };
    }

    /// The frontier pair the battery itself can prove at `ordinal`, or `null`
    /// when neither the ordinal's own terminator nor its predecessor's is a
    /// usable line. An ordinal-0 all-zero line is an uninitialized/foreign
    /// zeroed slot, not this file's frontier; a published terminator line,
    /// whatever state it carries, is trusted.
    fn batteryFrontier(self: *const Self, ordinal: u64) ?Chain {
        if (ordinal == 0) return .{ .crc_running = 0, .last_state = self.tag };

        const own = &self.headers[bufferIdx(ordinal, self.buffers)];
        if (self.frontierTerminator(own, ordinal)) |chain| return chain;

        const prev_ordinal = ordinal - 1;
        const prev = &self.headers[bufferIdx(prev_ordinal, self.buffers)];
        const prev_chain = self.frontierTerminator(prev, prev_ordinal) orelse return null;
        const prev_data = self.data[bufferIdx(prev_ordinal, self.buffers) * self.lba ..][0..self.lba];
        return .{
            .crc_running = if (closesBlock(ordinal * @as(u64, self.lba)))
                0
            else
                blog.crc32c.composedCrc32C(prev_chain.crc_running, prev_data),
            .last_state = prev_chain.last_state,
        };
    }

    /// The chain a terminator line carries, when it is a valid frontier line
    /// for this file. An all-zero ordinal-0 line is an uninitialized slot (the
    /// empty battery), not a published frontier, so it yields no trust.
    fn frontierTerminator(self: *const Self, header: *const BufferHeader, ordinal: u64) ?Chain {
        if (walkVerdict(header, ordinal, self.lba) != .terminator) return null;
        if (ordinal == 0 and headerIsZero(header)) return null;
        return .{ .crc_running = header.crc_running, .last_state = header.last_state };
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
        if (self.publish_log) |log| log.record(header);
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

    /// Whether a write of `data_len` bytes would need the ring to check
    /// resources and start a flush after copying. Pure: no mutations.
    pub fn wouldFlush(self: *const Self, data_len: usize) bool {
        if (self.faulted or self.closed or self.flush_in_flight or self.flush_pending) return false;
        const lba: u64 = self.lba;
        const framed = framedLen(data_len);
        const start = self.current * lba + @as(u64, self.cursor);
        const content_remain = blockRemain(start);
        const pad = if (framed > content_remain) content_remain + CRC_LEN else 0;
        const end = start + pad + framed;
        return self.flushed_upto >= self.current and (self.flushed_upto + 1) * lba <= end;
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

    /// Takes the oldest run of filled buffers for a flush. The caller submits
    /// it on the ring and answers with `onFlushDone`.
    pub fn nextFlush(self: *Self) ?FlushOp {
        if (self.faulted or self.closed or self.flush_in_flight) return null;
        if (!self.isFilled(self.flushed_upto)) {
            self.flush_pending = false;
            return null;
        }
        const count = self.flushRun();
        std.debug.assert(count != 0);
        const ordinal = self.flushed_upto;
        self.flush_in_flight = true;
        self.flush_pending = false;
        self.inflight_count = count;
        return .{
            .ordinal = ordinal,
            .offset = ordinal * @as(u64, self.lba),
            .data = self.runData(ordinal, count),
        };
    }

    /// One flush completion: retire the run on success, or stop the writer on
    /// an OS error or short write.
    pub fn onFlushDone(self: *Self, done: FlushDone) void {
        std.debug.assert(self.flush_in_flight);
        switch (done) {
            .err => |errno| {
                self.inflight_count = 0;
                self.fault(errno);
                return;
            },
            .ok => |wrote| {
                const count = self.inflight_count;
                std.debug.assert(count >= 1);
                if (wrote != @as(u64, count) * self.lba) {
                    self.inflight_count = 0;
                    self.fault(.IO);
                    return;
                }
                for (0..count) |_| self.retireOne();
                self.inflight_count = 0;
                self.flush_in_flight = false;
            },
        }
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
        self.inflight_count = 0;
        if (self.logger) |stuff| stuff.logger.err("wal writer stopped", .{
            .host_idx = self.host_idx,
            .index_idx = self.index_idx,
            .errno = @backingInt(errno),
        });
    }

    /// Parks a submission the caller could not make: the next pump retries it,
    /// so a momentarily full window or table delays the flush instead of losing
    /// it.
    pub fn parkFlush(self: *Self) void {
        self.flush_in_flight = false;
        self.flush_pending = true;
        self.inflight_count = 0;
    }

    /// Whether no flush is in flight or waiting to be submitted.
    pub fn isQuiet(self: *const Self) bool {
        return !self.flush_in_flight and !self.flush_pending;
    }
};

/// One read operation over a `WalReadFile`: the handle a `file_read` slot
/// carries, so its completion steps the walk it belongs to.
///
/// The merged stream is the file's flushed bytes `[0, file_len)` followed by
/// the battery's chain. In `shmem` the startup overlay has already restored the
/// file's valid sub-LBA tail into that battery chain (designs/wal-treatment.md
/// §3); `pmem` never overlays a tail and ignores any file remainder through
/// `flushedLen` (§4). It is parsed in block-sized pieces; a closed block ends at
/// its padding, everything else is framed alone.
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

    /// One record pulled out of the current block.
    pub const Record = struct {
        state_idx: u128,
        op: []const u8,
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
    /// Whether the current block ended at its padding, computed once per block.
    block_closed: bool = false,
    /// Cursor into the current block's readable bytes.
    parse_pos: usize = 0,
    /// End of the current block's readable bytes.
    parse_limit: usize = 0,
    /// Whether the current block's exhaustion was already counted.
    block_advanced: bool = true,
    /// Set once the readout has nothing left to deliver.
    done: bool = false,

    /// Steps the state machine as far as it goes without a completion.
    ///
    /// A block made only of battery bytes never reaches the ring — the chain's
    /// half is plain `memcpy` — so it is staged and consumed here; the caller
    /// drains it with `nextRecord` before advancing again. The answer is the
    /// block read to arm, or null when the next block is already prepared or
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
                    // Never overwrite a block whose records have not been read
                    // out yet.
                    if (self.parse_pos < self.parse_limit) return null;
                    if (self.stage()) |request| return request;
                    self.consume(0);
                    return null;
                },
            }
        }
        return null;
    }

    /// A block read landed: `file_bytes` bytes of the block's file half are in
    /// the buffer. The seek probes the block's first record, the readout
    /// prepares the block for `nextRecord`.
    pub fn consume(self: *Self, file_bytes: usize) void {
        // A short read means the file ended early: the bytes it never returned
        // are not part of the stream.
        self.avail -= self.file_part - file_bytes;
        self.file_part = file_bytes;
        switch (self.state) {
            .seek => self.probe(),
            .read => {
                self.block_closed = closedBlock(self.buf[0..self.avail]);
                self.parse_pos = 0;
                self.parse_limit = if (self.block_closed) BLOCK_CONTENT else self.avail;
                self.block_advanced = false;
            },
        }
    }

    /// Pulls one record out of the current block.
    ///
    /// A closed block's CRC match ends parsing at its padding and the walk goes
    /// on with the next block. Everything else is framed alone: a record that
    /// does not fit is torn, dropped, and the readout stops there. Nothing is
    /// ever repaired.
    pub fn nextRecord(self: *Self) anyerror!?Record {
        if (self.state != .read) return null;
        while (self.parse_pos < self.parse_limit) {
            const record = decodeRecord(self.buf[self.parse_pos..self.parse_limit]) catch {
                self.parse_pos = self.parse_limit;
                if (!self.block_closed) self.done = true;
                break;
            };
            self.parse_pos += record.len;
            switch (self.task) {
                .read_all => {},
                .seek_then_read => |target| if (record.state_idx < target) continue,
            }
            return .{ .state_idx = record.state_idx, .op = record.op };
        }
        if (self.done) return null;
        if (!self.block_advanced) {
            self.block += 1;
            self.block_advanced = true;
        }
        return null;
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
/// walked by §5's predicate, in bytes. In `shmem`, a battery lost to reboot is
/// restored from the file's valid tail at startup (designs/wal-treatment.md
/// §3); `pmem` never overlays a tail and ignores any sub-LBA remainder through
/// `flushedLen` (§4).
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
/// Runtime opens are overlay-free; only the controller's startup reader
/// (`walOpenReadStartup`) restores a `shmem` tail before the first read
/// (designs/wal-treatment.md §3).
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
    /// it with `endRead`; the walk is driven by `advance`, `consume` and
    /// `nextRecord`.
    pub fn beginRead(
        self: *Self,
        allocator: std.mem.Allocator,
        task: FileReadProcess.Task,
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

/// Records every persisted control line in order, so a test can assert the
/// terminator-before-commit rule and the commit-last shape.
pub const PublishLog = struct {
    pub const Entry = struct {
        seq: u64,
        data_len: u32,
        crc: u32,
        filled: bool,
        last_state: u128,
    };

    entries: [4096]Entry = undefined,
    len: usize = 0,

    pub fn reset(self: *PublishLog) void {
        self.len = 0;
    }

    pub fn record(self: *PublishLog, header: *const BufferHeader) void {
        if (self.len >= self.entries.len) return;
        self.entries[self.len] = .{
            .seq = header.buffer_seq,
            .data_len = header.data_len,
            .crc = header.crc_running,
            .filled = header.flags & FLAG_FILLED != 0,
            .last_state = header.last_state,
        };
        self.len += 1;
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
