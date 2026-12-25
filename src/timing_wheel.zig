//! Timing wheel: a hierarchical O(1) bucket wheel for expiry-ordered payloads.
//!
//! See designs/TIMING_WHEEL.md and TASK-TIMING-WHEEL.md for the normative
//! specification. This module is strictly single-threaded (G1), uses bitwise
//! masking for all ring arithmetic (G3), and keeps every persistent index or
//! counter in `i32`/`u32` (G4).
//!
//! `TimingWheel` is a comptime factory, not a concrete type. Call it with the
//! three shape parameters and it returns a wheel type specialized to them:
//!
//! ```zig
//! const W = TimingWheel(16, 4, 8);
//! const w = try W.init(allocator);
//! ```
//!
//! `M` (slot count), `N` (block capacity) and `L` (inline pool capacity) must
//! each be a power of two and satisfy `1 <= M <= 2^20`, `1 <= N <= 2^20`,
//! `1 <= L <= 2^30`; violations are `@compileError`s raised while instantiating
//! the type. Each returned type re-exports its parameters as `W.M`, `W.N` and
//! `W.L`.

const std = @import("std");

/// NIL sentinel for packed positions and free-chain links.
pub const NIL: i32 = -1;
/// Bit offset of the stripe field inside a u64 handle.
pub const STRIPE_SHIFT: u6 = 32;

/// Handle fields as decoded from the u64 returned by `add_value`.
pub const Handle = struct { stripe: u32, block: u32, slot: u32 };

/// Position fields as decoded from a packed i32 list link.
pub const Pos = struct { block: u32, slot: u32 };

/// Decoded set of payloads returned by `shift`.
pub const ShiftResult = struct { backing: []u64, size: usize };

/// Build a timing wheel type with `ticks` slots, blocks of `blockSize` payload
/// slots, and an inline pool of `readyBlocks` blocks. All three are comptime
/// parameters; the returned type owns no global state, so several differently
/// shaped wheels can coexist in one binary.
pub fn TimingWheel(comptime ticks: comptime_int, comptime blockSize: comptime_int, comptime readyBlocks: comptime_int) type {
    comptime {
        if (!std.math.isPowerOfTwo(ticks)) @compileError("ticks must be a power of two");
        if (!std.math.isPowerOfTwo(blockSize)) @compileError("blockSize must be a power of two");
        if (!std.math.isPowerOfTwo(readyBlocks)) @compileError("readyBlocks must be a power of two");
        if (ticks < 1 or ticks > 0x10_0000) @compileError("ticks must satisfy 1 <= M <= 2^20");
        if (blockSize < 1 or blockSize > 0x10_0000) @compileError("blockSize must satisfy 1 <= N <= 2^20");
        if (readyBlocks < 1 or readyBlocks > 0x4000_0000) @compileError("readyBlocks must fit the i32 free index");
    }

    return struct {
        const Self = @This();

        /// Wheel slot count, fixed at instantiation.
        pub const M = ticks;
        /// Payload slots per block, fixed at instantiation.
        pub const N = blockSize;
        /// Blocks held inline by the pool, fixed at instantiation.
        pub const L = readyBlocks;

        /// Bit width of the slot field: exactly enough for `N` distinct indices.
        pub const SLOT_BITS: u6 = std.math.log2_int(u32, Self.N);
        /// Bit offset of the block field in packed positions: it sits directly
        /// above the slot field, so packing follows `N` rather than the fixed
        /// width of the u64 handle.
        const BLOCK_SHIFT: u6 = SLOT_BITS;
        /// Bit width reserved for the block index. Bit 31 stays clear to keep
        /// packed positions non-negative and `NIL` unambiguous.
        const BLOCK_BITS: u5 = 31 - SLOT_BITS;
        /// Largest block index a stripe can hold.
        pub const MAX_BLOCKS: u32 = @as(u32, 1) << BLOCK_BITS;
        const SLOT_MASK: u32 = (@as(u32, 1) << SLOT_BITS) - 1;

        /// Bit layout of the u64 handle returned by `add_value`:
        /// bits 63..32 stripe (`cursor & (M - 1)` at insertion), bits
        /// `SLOT_BITS + BLOCK_BITS - 1 .. SLOT_BITS` block index inside the
        /// stripe, bits `SLOT_BITS - 1 .. 0` slot index inside that block.
        pub inline fn encode(stripe: u32, block: u32, slot: u32) u64 {
            return (@as(u64, stripe) << STRIPE_SHIFT) |
                (@as(u64, block) << BLOCK_SHIFT) |
                @as(u64, slot);
        }

        pub inline fn decode(h: u64) Handle {
            return .{
                .stripe = @truncate(h >> STRIPE_SHIFT),
                .block = @as(u32, @truncate(h >> BLOCK_SHIFT)) & (MAX_BLOCKS - 1),
                .slot = @as(u32, @truncate(h)) & SLOT_MASK,
            };
        }

        /// Pack a (block, slot) pair into an i32 list link. Bit 31 stays clear
        /// so the NIL sentinel never collides with a real position.
        pub inline fn pack(block: u32, slot: u32) i32 {
            return @bitCast((block << BLOCK_SHIFT) | slot);
        }

        pub inline fn unpack(p: i32) Pos {
            const u: u32 = @bitCast(p);
            return .{ .block = (u >> BLOCK_SHIFT) & (MAX_BLOCKS - 1), .slot = u & SLOT_MASK };
        }

        const Block = struct {
            ids: [Self.N]u64,
            prevs: [Self.N]i32,
            nexts: [Self.N]i32,
            len: i32,
            occupied: i32,
            index: i32,
        };

        const Stripe = struct {
            blocks: []?*Block,
            len: u32,
            last: i32,
        };

        const BlocksPool = struct {
            blocks: [Self.L]Block,
            nexts: [Self.L]i32,
            free: i32,
            allocator: std.mem.Allocator,

            /// Pop a block from the free chain, falling back to the heap when
            /// the static pool is depleted (`free < 0`). Returned blocks always
            /// have `len == 0` and `occupied == 0`.
            fn take_block(pool: *BlocksPool) error{OutOfMemory}!*Block {
                if (pool.free < 0) {
                    const b = try pool.allocator.create(Block);
                    b.* = .{
                        .ids = undefined,
                        .prevs = undefined,
                        .nexts = undefined,
                        .len = 0,
                        .occupied = 0,
                        .index = -1,
                    };
                    return b;
                }
                const idx = pool.free;
                pool.free = pool.nexts[@intCast(idx)];
                pool.nexts[@intCast(idx)] = NIL;
                const b = &pool.blocks[@intCast(idx)];
                b.len = 0;
                b.occupied = 0;
                return b;
            }

            /// Return an outstanding block to the pool. Heap blocks
            /// (`index < 0`) are destroyed instead of linked, since `-1` is not
            /// a valid chain slot.
            fn return_block(pool: *BlocksPool, b: *Block) void {
                if (b.index < 0) {
                    pool.allocator.destroy(b);
                    return;
                }
                pool.nexts[@intCast(b.index)] = pool.free;
                pool.free = b.index;
            }
        };

        slots: [Self.M]*Stripe,
        cursor: u32,
        pool: BlocksPool,
        allocator: std.mem.Allocator,

        /// Heap-allocate and initialize a wheel. The returned object owns inline
        /// pool storage and must never be moved or copied: stripes hold raw
        /// pointers into it.
        pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!*Self {
            const w = try allocator.create(Self);
            errdefer allocator.destroy(w);
            w.allocator = allocator;
            w.cursor = 0;
            w.pool.allocator = allocator;
            w.pool.free = 0;

            var i: usize = 0;
            while (i < Self.L) : (i += 1) {
                w.pool.blocks[i] = .{
                    .ids = undefined,
                    .prevs = undefined,
                    .nexts = undefined,
                    .len = 0,
                    .occupied = 0,
                    .index = @intCast(i),
                };
                w.pool.nexts[i] = if (i + 1 < Self.L) @intCast(i + 1) else NIL;
            }

            var created: usize = 0;
            errdefer for (0..created) |j| allocator.destroy(w.slots[j]);
            while (created < Self.M) : (created += 1) {
                const s = try allocator.create(Stripe);
                s.* = .{ .blocks = &.{}, .len = 0, .last = NIL };
                w.slots[created] = s;
            }
            return w;
        }

        /// Release every owned allocation: outstanding heap blocks, stripe
        /// capacity slices, stripe objects, then the wheel itself (inline pool
        /// storage is freed with it).
        pub fn deinit(self: *Self) void {
            const allocator = self.allocator;
            for (0..Self.M) |i| {
                const s = self.slots[i];
                for (0..s.len) |bi| {
                    if (s.blocks[bi]) |b| {
                        if (b.index < 0) allocator.destroy(b);
                    }
                }
                allocator.free(s.blocks);
                allocator.destroy(s);
            }
            allocator.destroy(self);
        }

        /// Insert `value` into the current stripe and return its position handle.
        /// Fallible operations precede all state commits, so a failed call leaves
        /// the wheel unchanged and is safe to retry.
        pub fn add_value(self: *Self, value: u64) error{OutOfMemory}!u64 {
            const s = self.slots[self.cursor & (Self.M - 1)];

            if (s.len == 0) {
                if (s.blocks.len == 0) {
                    s.blocks = try self.allocator.alloc(?*Block, 1);
                }
                s.blocks[0] = try self.pool.take_block();
                s.len = 1;
            } else {
                const frontier = s.blocks[s.len - 1];
                if (frontier) |b| {
                    if (b.len >= Self.N) {
                        if (s.len == MAX_BLOCKS) {
                            @panic("timing wheel: stripe block index overflow");
                        }
                        if (s.len == s.blocks.len) {
                            s.blocks = try self.allocator.realloc(s.blocks, @as(usize, s.len) + 1);
                        }
                        s.blocks[@as(usize, s.len)] = try self.pool.take_block();
                        s.len += 1;
                    }
                } else {
                    s.blocks[s.len - 1] = try self.pool.take_block();
                }
            }

            const bi: u32 = s.len - 1;
            const b = s.blocks[bi].?;
            const si: u32 = @intCast(b.len);
            b.ids[si] = value;
            const p = pack(bi, si);
            b.prevs[si] = s.last;
            b.nexts[si] = NIL;
            if (s.last != NIL) {
                const q = unpack(s.last);
                s.blocks[q.block].?.nexts[q.slot] = p;
            }
            s.last = p;
            b.len += 1;
            b.occupied += 1;
            return encode(self.cursor & (Self.M - 1), bi, si);
        }

        /// Unlink and remove a live element. Infallible; the block is reclaimed
        /// to the pool once its last element leaves.
        pub fn delete_by_index(self: *Self, handle: u64) void {
            const d = decode(handle);
            const s = self.slots[d.stripe];
            if (std.debug.runtime_safety) {
                std.debug.assert(d.block < s.len);
                std.debug.assert(s.blocks[d.block] != null);
                std.debug.assert(d.slot < @as(u32, @intCast(s.blocks[d.block].?.len)));
            }
            const b = s.blocks[d.block].?;
            const p = pack(d.block, d.slot);
            const prev = b.prevs[d.slot];
            const next = b.nexts[d.slot];
            if (prev != NIL) {
                const q = unpack(prev);
                s.blocks[q.block].?.nexts[q.slot] = next;
            }
            if (next != NIL) {
                const q = unpack(next);
                s.blocks[q.block].?.prevs[q.slot] = prev;
            }
            if (s.last == p) s.last = prev;
            b.prevs[d.slot] = NIL;
            b.nexts[d.slot] = NIL;
            b.occupied -= 1;
            if (b.occupied > 0) return;
            s.blocks[d.block] = null;
            self.pool.return_block(b);
        }

        /// Whether the wheel holds no live entries. Used by the snapshot
        /// install own-host gate: an empty wheel means no session liveness
        /// timer can still reference the data set being replaced.
        pub fn isEmpty(self: *const Self) bool {
            for (self.slots) |s| {
                var bi: usize = 0;
                while (bi < s.len) : (bi += 1) {
                    const b = s.blocks[bi] orelse continue;
                    if (b.occupied > 0) return false;
                }
            }
            return true;
        }

        /// Advance the wheel one tick: drain the matured stripe and deliver its
        /// live payloads. The returned values are an unordered set (newest-first);
        /// callers that need an order sort the slice themselves. `placeholder`
        /// (typically the previous result's `backing`) is grown by `N` per block
        /// as needed. On success ownership returns via `ShiftResult.backing`; on
        /// error the wheel is unchanged but the placeholder is invalid and must
        /// be discarded.
        pub fn shift(self: *Self, placeholder: []u64) error{OutOfMemory}!ShiftResult {
            const target: u32 = (self.cursor +% 1) & (Self.M - 1);
            const s = self.slots[target];
            var backing = placeholder;
            var out: usize = 0;

            var p = s.last;
            while (p != NIL) {
                const q = unpack(p);
                const b = s.blocks[q.block].?;
                if (out == backing.len) {
                    if (backing.len == 0) {
                        backing = try self.allocator.alloc(u64, Self.N);
                    } else {
                        backing = try self.allocator.realloc(backing, backing.len + Self.N);
                    }
                }
                backing[out] = b.ids[q.slot];
                out += 1;
                p = b.prevs[q.slot];
            }

            self.cursor +%= 1;

            var bi: u32 = 1;
            while (bi < s.len) : (bi += 1) {
                if (s.blocks[bi]) |b| {
                    self.pool.return_block(b);
                    s.blocks[bi] = null;
                }
            }

            if (s.len > 0 and s.blocks[0] != null) {
                const b0 = s.blocks[0].?;
                b0.len = 0;
                b0.occupied = 0;
                s.len = 1;
            } else {
                s.len = 0;
            }
            s.last = NIL;
            return .{ .backing = backing, .size = out };
        }
    };
}

/// Test instantiations. `Small` is the original 16x4x8 wheel; `Tiny` proves the
/// factory really specializes on its parameters instead of ignoring them.
/// `Wide` exercises a block capacity beyond 2^16, which the slot field must
/// track rather than assume a fixed 16-bit width.
pub const Small = TimingWheel(16, 4, 8);
pub const Tiny = TimingWheel(4, 2, 4);
pub const Big = TimingWheel(1024, 64, 16);
pub const Wide = TimingWheel(4, 1 << 17, 1);

/// Assert every invariant of Section 2. Test-only helper.
pub fn checkInvariants(comptime W: type, w: *W) void {
    const pool = &w.pool;

    // P1, P3
    if (pool.free != NIL) {
        std.debug.assert(pool.free >= 0 and pool.free < W.L);
    }
    for (0..W.L) |i| {
        const nx = pool.nexts[i];
        if (nx != NIL) std.debug.assert(nx >= 0 and nx < W.L);
    }

    // P2: chain integrity, reset state, distinct indices.
    {
        var seen: [W.L]bool = @splat(false);
        var chain_len: usize = 0;
        var idx = pool.free;
        while (idx != NIL) {
            std.debug.assert(idx >= 0 and idx < W.L);
            const ui: usize = @intCast(idx);
            std.debug.assert(!seen[ui]);
            seen[ui] = true;
            chain_len += 1;
            std.debug.assert(pool.blocks[ui].index == @as(i32, @intCast(ui)));
            idx = pool.nexts[ui];
        }
        std.debug.assert(chain_len <= W.L);
    }

    for (0..W.M) |si| {
        const s = w.slots[si];

        // S1
        std.debug.assert(s.blocks.len >= s.len);
        std.debug.assert(s.len <= W.MAX_BLOCKS);

        // S2, P4, P5
        for (0..s.len) |bi| {
            if (s.blocks[bi]) |b| {
                if (b.index >= 0) {
                    const uidx: usize = @intCast(b.index);
                    std.debug.assert(uidx < W.L);
                    std.debug.assert(&pool.blocks[uidx] == b);
                } else {
                    std.debug.assert(b.index == -1);
                }
            }
        }

        // S6: sealed non-frontier blocks are full.
        if (s.len > 0) {
            for (0..s.len - 1) |bi| {
                if (s.blocks[bi]) |b| std.debug.assert(b.len == W.N);
            }
        }

        // S6, S7: counters and their sum.
        var occ: usize = 0;
        for (0..s.len) |bi| {
            if (s.blocks[bi]) |b| {
                std.debug.assert(b.occupied >= 0);
                std.debug.assert(b.len >= 0);
                std.debug.assert(b.occupied <= b.len);
                std.debug.assert(b.len <= W.N);
                occ += @intCast(b.occupied);
            }
        }
        std.debug.assert(occ <= s.len * W.N);

        // S4, S8: reverse `prevs` walk from the tail; verify link symmetry,
        // strict lexicographic descent (so forward `nexts` order is strictly
        // increasing), and cycle freedom.
        var live: usize = 0;
        var expected_next: i32 = NIL;
        var min_p: i64 = std.math.maxInt(i64);
        var p = s.last;
        while (p != NIL) {
            const q = W.unpack(p);
            std.debug.assert(q.block < s.len);
            const b = s.blocks[q.block] orelse std.debug.panic("timing wheel: dead list link", .{});
            std.debug.assert(q.slot < @as(u32, @intCast(b.len)));
            std.debug.assert(b.nexts[q.slot] == expected_next);
            const up: i64 = @intCast(@as(u32, @bitCast(p)));
            std.debug.assert(up < min_p);
            min_p = up;
            expected_next = p;
            live += 1;
            std.debug.assert(live <= s.len * W.N);
            p = b.prevs[q.slot];
        }
        std.debug.assert(live == occ);

        // Forward walk from the head (smallest position) checking `prevs`.
        if (live > 0) {
            var q = W.unpack(@bitCast(@as(u32, @intCast(min_p))));
            var expected_prev: i32 = NIL;
            var walk: usize = 0;
            while (true) {
                const b = s.blocks[q.block].?;
                std.debug.assert(b.prevs[q.slot] == expected_prev);
                walk += 1;
                const nxp = b.nexts[q.slot];
                if (nxp == NIL) break;
                expected_prev = W.pack(q.block, q.slot);
                q = W.unpack(nxp);
            }
            std.debug.assert(walk == live);
        }

        // S5: empty list iff NIL tail; retained empty block is legal.
        if (s.last == NIL) std.debug.assert(live == 0);
        if (live == 0 and s.len == 1) {
            if (s.blocks[0]) |b0| std.debug.assert(b0.len == 0 and b0.occupied == 0);
        }
    }
}

pub fn freeBacking(a: std.mem.Allocator, b: []u64) void {
    if (b.len > 0) a.free(b);
}

/// Parameterized shared test bodies: one instantiation per wheel shape below.
pub fn testWheelShape(comptime W: type) !void {
    const a = std.testing.allocator;

    {
        const w = try W.init(a);
        defer w.deinit();
        checkInvariants(W, w);
        const r = try w.shift(&.{});
        try std.testing.expectEqual(@as(usize, 0), r.size);
        try std.testing.expectEqual(@as(usize, 0), r.backing.len);
        try std.testing.expectEqual(@as(u32, 1), w.cursor);
        checkInvariants(W, w);
    }

    {
        const w = try W.init(a);
        defer w.deinit();
        for (0..W.L * W.N + 1) |i| _ = try w.add_value(@intCast(i));
        checkInvariants(W, w);
        try std.testing.expectEqual(@as(u32, W.L + 1), w.slots[0].len);
        try std.testing.expectEqual(NIL, w.pool.free);
        try std.testing.expectEqual(@as(i32, -1), w.slots[0].blocks[W.L].?.index);

        var backing: []u64 = &.{};
        defer freeBacking(a, backing);
        var i: usize = 0;
        while (i < W.M - 1) : (i += 1) backing = (try w.shift(backing)).backing;
        const r = try w.shift(backing);
        backing = r.backing;
        try std.testing.expectEqual(@as(usize, W.L * W.N + 1), r.size);
        try std.testing.expectEqual(@as(u32, W.M), w.cursor);
        checkInvariants(W, w);
    }

    {
        const w = try W.init(a);
        defer w.deinit();
        var handles: [W.N + 1]u64 = undefined;
        for (0..W.N + 1) |i| handles[i] = try w.add_value(@intCast(i));
        checkInvariants(W, w);
        try std.testing.expectEqual(@as(u32, 2), w.slots[0].len);
        w.delete_by_index(handles[W.N]);
        checkInvariants(W, w);
        try std.testing.expect(w.slots[0].blocks[1] == null);
        _ = try w.add_value(999);
        checkInvariants(W, w);
        try std.testing.expectEqual(@as(i32, 1), w.slots[0].blocks[1].?.len);
    }
}

// Testing scenario where we:
//
//  Slot 0 <- 1, 2, 3.
//
//  Shift to 1 with no elements.
//  Slot 1 <- 4, 5, 6
//  Remove 2 from Slot 0.
//  Remove 6 from Slot 1.
//
//  Shift to 2 with no elements.
//  Remove 4 from Slot 1.
//  Slot 2 <- 7, 8
//  Remove 8 from Slot 2.
//  Remove 7 from Slot 2.
//
//  Shift to 3 with no elements
//
//  Shift to 0 with {1, 2} back again.
//  Shift to 1 with {5}
//  Shift to 2 with no elements.
//  Shift to 3 with no elements.
//  Shift to 0 with no elements and back to once .

// for testing purposes only.
pub fn expectSet(values: ShiftResult, expect: []u64) !void {
    const data = values.backing[0..values.size];

    std.mem.sort(u64, data, {}, std.sort.asc(u64));
    std.mem.sort(u64, expect, {}, std.sort.asc(u64));
    try std.testing.expectEqualSlices(u64, expect, data);
}

comptime {
    if (@import("builtin").is_test) {
        @import("timing_wheel_test.zig").run(@This());
    }
}
