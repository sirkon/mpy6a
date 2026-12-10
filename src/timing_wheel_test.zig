//! Tests for `timing_wheel.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");

const file = @import("timing_wheel.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "16x4x8 wheel: empty shift, pool depletion, reclaimed frontier" {
    try file.testWheelShape(file.Small);
}

test "4x2x4 wheel: empty shift, pool depletion, reclaimed frontier" {
    try file.testWheelShape(file.Tiny);
}

test "1024x64x16 wheel: empty shift, pool depletion, reclaimed frontier" {
    try file.testWheelShape(file.Big);
}

test "factory re-exports its shape parameters" {
    try std.testing.expectEqual(16, file.Small.M);
    try std.testing.expectEqual(4, file.Small.N);
    try std.testing.expectEqual(8, file.Small.L);
    try std.testing.expectEqual(4, file.Tiny.M);
    try std.testing.expectEqual(2, file.Tiny.N);
    try std.testing.expectEqual(4, file.Tiny.L);
    try std.testing.expectEqual(1024, file.Big.M);
    try std.testing.expectEqual(64, file.Big.N);
    try std.testing.expectEqual(16, file.Big.L);
}

test "block sizes follow N and pool sizes follow L" {
    try std.testing.expectEqual(16 * file.Small.N + 16, @sizeOf(@TypeOf(@as(file.Small, undefined).pool.blocks[0])));
    try std.testing.expectEqual(16 * file.Tiny.N + 16, @sizeOf(@TypeOf(@as(file.Tiny, undefined).pool.blocks[0])));
    try std.testing.expectEqual(16 * file.Big.N + 16, @sizeOf(@TypeOf(@as(file.Big, undefined).pool.blocks[0])));
    try std.testing.expectEqual(8 * file.Small.M, @sizeOf(@TypeOf(@as(file.Small, undefined).slots)));
    try std.testing.expectEqual(8 * file.Tiny.M, @sizeOf(@TypeOf(@as(file.Tiny, undefined).slots)));
    try std.testing.expectEqual(8 * file.Big.M, @sizeOf(@TypeOf(@as(file.Big, undefined).slots)));
}

test "packing tracks N instead of a fixed 16-bit slot field" {
    try std.testing.expectEqual(@as(u6, 2), file.Small.SLOT_BITS);
    try std.testing.expectEqual(@as(u6, 17), file.Wide.SLOT_BITS);

    inline for (.{ file.Small, file.Tiny, file.Big, file.Wide }) |W| {
        const slot: u32 = W.N - 1;
        try std.testing.expectEqual(slot, W.unpack(W.pack(0, slot)).slot);
        try std.testing.expectEqual(slot, W.unpack(W.pack(W.MAX_BLOCKS - 1, slot)).slot);
        try std.testing.expectEqual(W.MAX_BLOCKS - 1, W.unpack(W.pack(W.MAX_BLOCKS - 1, slot)).block);
        try std.testing.expect(W.pack(W.MAX_BLOCKS - 1, slot) >= 0);
        try std.testing.expectEqual(@as(u32, W.N - 1), W.decode(W.encode(7, 0, slot)).slot);
    }

    // A slot index past 2^16 must survive a Wide round trip.
    try std.testing.expectEqual(@as(u32, 0x1_FFFF), file.Wide.unpack(file.Wide.pack(3, 0x1_FFFF)).slot);
}

test "wide block capacity round-trips through add and shift" {
    const a = std.testing.allocator;
    const w = try file.Wide.init(a);
    defer w.deinit();

    for (0..file.Wide.N + 1) |i| _ = try w.add_value(@intCast(i));
    file.checkInvariants(file.Wide, w);
    try std.testing.expectEqual(@as(u32, 2), w.slots[0].len);
    try std.testing.expectEqual(@as(i32, file.Wide.N), w.slots[0].blocks[0].?.len);

    var backing: []u64 = &.{};
    defer file.freeBacking(a, backing);
    var i: usize = 0;
    while (i < file.Wide.M - 1) : (i += 1) backing = (try w.shift(backing)).backing;
    const r = try w.shift(backing);
    backing = r.backing;
    try std.testing.expectEqual(@as(usize, file.Wide.N + 1), r.size);
    file.checkInvariants(file.Wide, w);
}

test "shift on an untouched wheel is quiet" {
    const a = std.testing.allocator;
    const w = try file.Small.init(a);
    defer w.deinit();

    file.checkInvariants(file.Small, w);
    const r = try w.shift(&.{});
    try std.testing.expectEqual(@as(usize, 0), r.size);
    try std.testing.expectEqual(@as(usize, 0), r.backing.len);
    try std.testing.expectEqual(@as(u32, 1), w.cursor);
    file.checkInvariants(file.Small, w);
}

test "round trip, delete, and M-shift lifetime" {
    const a = std.testing.allocator;
    const w = try file.Small.init(a);
    defer w.deinit();

    const h0 = try w.add_value(100);
    const h1 = try w.add_value(200);
    try std.testing.expectEqual(@as(u32, 0), file.Small.decode(h0).stripe);
    try std.testing.expectEqual(@as(u32, 0), file.Small.decode(h1).stripe);
    file.checkInvariants(file.Small, w);

    w.delete_by_index(h0);
    file.checkInvariants(file.Small, w);

    var backing: []u64 = &.{};
    defer file.freeBacking(a, backing);

    var i: usize = 0;
    while (i < file.Small.M - 1) : (i += 1) {
        const r = try w.shift(backing);
        backing = r.backing;
        try std.testing.expectEqual(@as(usize, 0), r.size);
    }

    const r = try w.shift(backing);
    backing = r.backing;
    try std.testing.expectEqual(@as(usize, 1), r.size);
    try std.testing.expectEqual(@as(u64, 200), r.backing[0]);
    try std.testing.expectEqual(@as(u32, file.Small.M), w.cursor);
    file.checkInvariants(file.Small, w);
}

test "block rollover grows the stripe slice" {
    const a = std.testing.allocator;
    const w = try file.Small.init(a);
    defer w.deinit();

    for (0..file.Small.N + 1) |i| {
        _ = try w.add_value(@intCast(i));
        file.checkInvariants(file.Small, w);
    }
    try std.testing.expectEqual(@as(u32, 2), w.slots[0].len);
    try std.testing.expectEqual(@as(usize, 2), w.slots[0].blocks.len);
    try std.testing.expectEqual(@as(i32, file.Small.N), w.slots[0].blocks[0].?.len);
    try std.testing.expectEqual(@as(i32, 1), w.slots[0].blocks[1].?.len);
}

test "pool depletion falls back to the heap" {
    const a = std.testing.allocator;
    const w = try file.Small.init(a);
    defer w.deinit();

    for (0..file.Small.L * file.Small.N + 1) |i| {
        _ = try w.add_value(@intCast(i));
        file.checkInvariants(file.Small, w);
    }
    try std.testing.expectEqual(@as(u32, file.Small.L + 1), w.slots[0].len);
    try std.testing.expectEqual(file.NIL, w.pool.free);
    try std.testing.expectEqual(@as(i32, -1), w.slots[0].blocks[file.Small.L].?.index);
    file.checkInvariants(file.Small, w);
}

test "reclaimed frontier block is reused" {
    const a = std.testing.allocator;
    const w = try file.Small.init(a);
    defer w.deinit();

    var handles: [file.Small.N + 1]u64 = undefined;
    for (0..file.Small.N + 1) |i| handles[i] = try w.add_value(@intCast(i));
    file.checkInvariants(file.Small, w);
    try std.testing.expectEqual(@as(u32, 2), w.slots[0].len);

    w.delete_by_index(handles[file.Small.N]);
    file.checkInvariants(file.Small, w);
    try std.testing.expect(w.slots[0].blocks[1] == null);
    try std.testing.expectEqual(@as(u32, 2), w.slots[0].len);

    _ = try w.add_value(999);
    file.checkInvariants(file.Small, w);
    try std.testing.expect(w.slots[0].blocks[1] != null);
    try std.testing.expectEqual(@as(i32, 1), w.slots[0].blocks[1].?.len);
}

test "delete head, middle, and tail" {
    const a = std.testing.allocator;
    const w = try file.Small.init(a);
    defer w.deinit();

    const h0 = try w.add_value(1);
    const h1 = try w.add_value(2);
    const h2 = try w.add_value(3);
    file.checkInvariants(file.Small, w);

    w.delete_by_index(h1);
    file.checkInvariants(file.Small, w);
    w.delete_by_index(h0);
    file.checkInvariants(file.Small, w);
    w.delete_by_index(h2);
    file.checkInvariants(file.Small, w);

    try std.testing.expectEqual(file.NIL, w.slots[0].last);
    try std.testing.expect(w.slots[0].blocks[0] == null);
    try std.testing.expectEqual(@as(u32, 1), w.slots[0].len);
}

test "shift retains the first block and preserves buffer capacity" {
    const a = std.testing.allocator;
    const w = try file.Small.init(a);
    defer w.deinit();

    _ = try w.add_value(11);
    _ = try w.add_value(22);
    file.checkInvariants(file.Small, w);

    var backing: []u64 = &.{};
    defer file.freeBacking(a, backing);

    var i: usize = 0;
    while (i < file.Small.M) : (i += 1) {
        const r = try w.shift(backing);
        backing = r.backing;
    }
    try std.testing.expectEqual(@as(u32, file.Small.M), w.cursor);
    file.checkInvariants(file.Small, w);

    const s = w.slots[0];
    try std.testing.expectEqual(@as(u32, 1), s.len);
    try std.testing.expect(s.blocks[0] != null);
    try std.testing.expectEqual(@as(i32, 0), s.blocks[0].?.len);
    try std.testing.expectEqual(@as(i32, 0), s.blocks[0].?.occupied);
    try std.testing.expectEqual(file.NIL, s.last);
}

test "shift grows the buffer and returns the drained set" {
    const a = std.testing.allocator;
    const w = try file.Small.init(a);
    defer w.deinit();

    for (0..file.Small.N + 1) |i| _ = try w.add_value(1000 + @as(u64, i));

    var backing: []u64 = &.{};
    defer file.freeBacking(a, backing);

    var i: usize = 0;
    while (i < file.Small.M - 1) : (i += 1) backing = (try w.shift(backing)).backing;
    const r = try w.shift(backing);
    backing = r.backing;

    try std.testing.expectEqual(@as(usize, file.Small.N + 1), r.size);
    var seen: [file.Small.N + 1]bool = @splat(false);
    for (r.backing[0..r.size]) |v| {
        try std.testing.expect(v >= 1000 and v < 1000 + file.Small.N + 1);
        seen[@intCast(v - 1000)] = true;
    }
    for (seen) |s| try std.testing.expect(s);
    file.checkInvariants(file.Small, w);
}

test "fuzz add/delete/shift against a shadow model" {
    const a = std.testing.allocator;
    const w = try file.Small.init(a);
    defer w.deinit();

    var prng = std.Random.DefaultPrng.init(0x1234_5678_9ABC_DEF0);
    const rnd = prng.random();

    const Entry = struct { handle: u64, value: u64, stripe: u32 };
    var shadow: std.ArrayList(Entry) = .empty;
    defer shadow.deinit(a);
    var backing: []u64 = &.{};
    defer file.freeBacking(a, backing);

    var op: usize = 0;
    while (op < 5000) : (op += 1) {
        const choice = rnd.uintLessThan(u32, 10);
        if (shadow.items.len == 0 or choice < 4) {
            const value = rnd.int(u64);
            const h = try w.add_value(value);
            const stripe: u32 = w.cursor & (file.Small.M - 1);
            try std.testing.expectEqual(@as(u32, @truncate(h >> file.STRIPE_SHIFT)), stripe);
            try shadow.append(a, .{ .handle = h, .value = value, .stripe = stripe });
        } else if (choice < 7) {
            const idx = rnd.uintLessThan(usize, shadow.items.len);
            w.delete_by_index(shadow.items[idx].handle);
            _ = shadow.orderedRemove(idx);
        } else {
            const target: u32 = (w.cursor +% 1) & (file.Small.M - 1);
            const r = try w.shift(backing);
            backing = r.backing;

            var expected: std.ArrayList(u64) = .empty;
            defer expected.deinit(a);
            for (shadow.items) |e| {
                if (e.stripe == target) try expected.append(a, e.value);
            }
            try std.testing.expectEqual(expected.items.len, r.size);

            // Order is unspecified: match each returned value against the
            // expected multiset and strike it off.
            for (r.backing[0..r.size]) |v| {
                var found = false;
                for (expected.items, 0..) |ev, ei| {
                    if (ev == v) {
                        _ = expected.orderedRemove(ei);
                        found = true;
                        break;
                    }
                }
                try std.testing.expect(found);
            }
            try std.testing.expectEqual(@as(usize, 0), expected.items.len);

            var j: usize = 0;
            while (j < shadow.items.len) {
                if (shadow.items[j].stripe == target) {
                    _ = shadow.orderedRemove(j);
                } else j += 1;
            }
        }
        file.checkInvariants(file.Small, w);
    }
}

test "fuzz on the tiny wheel exercises wrap-around every few ticks" {
    const a = std.testing.allocator;
    const w = try file.Tiny.init(a);
    defer w.deinit();

    var prng = std.Random.DefaultPrng.init(0x0BAD_C0DE_DEAD_BEEF);
    const rnd = prng.random();

    const Entry = struct { handle: u64, value: u64, stripe: u32 };
    var shadow: std.ArrayList(Entry) = .empty;
    defer shadow.deinit(a);
    var backing: []u64 = &.{};
    defer file.freeBacking(a, backing);

    var op: usize = 0;
    while (op < 2000) : (op += 1) {
        const choice = rnd.uintLessThan(u32, 10);
        if (shadow.items.len == 0 or choice < 4) {
            const value = rnd.int(u64);
            const h = try w.add_value(value);
            const stripe: u32 = w.cursor & (file.Tiny.M - 1);
            try std.testing.expectEqual(@as(u32, @truncate(h >> file.STRIPE_SHIFT)), stripe);
            try shadow.append(a, .{ .handle = h, .value = value, .stripe = stripe });
        } else if (choice < 7) {
            const idx = rnd.uintLessThan(usize, shadow.items.len);
            w.delete_by_index(shadow.items[idx].handle);
            _ = shadow.orderedRemove(idx);
        } else {
            const target: u32 = (w.cursor +% 1) & (file.Tiny.M - 1);
            const r = try w.shift(backing);
            backing = r.backing;

            var expected: std.ArrayList(u64) = .empty;
            defer expected.deinit(a);
            for (shadow.items) |e| {
                if (e.stripe == target) try expected.append(a, e.value);
            }
            try std.testing.expectEqual(expected.items.len, r.size);

            for (r.backing[0..r.size]) |v| {
                var found = false;
                for (expected.items, 0..) |ev, ei| {
                    if (ev == v) {
                        _ = expected.orderedRemove(ei);
                        found = true;
                        break;
                    }
                }
                try std.testing.expect(found);
            }
            try std.testing.expectEqual(@as(usize, 0), expected.items.len);

            var j: usize = 0;
            while (j < shadow.items.len) {
                if (shadow.items[j].stripe == target) {
                    _ = shadow.orderedRemove(j);
                } else j += 1;
            }
        }
        file.checkInvariants(file.Tiny, w);
    }
}

test "init is leak-free at every allocation failure" {
    var fail: usize = 0;
    while (fail < file.Small.M + 2) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail });
        const a = fa.allocator();
        if (file.Small.init(a)) |w| {
            try std.testing.expect(fail > file.Small.M);
            w.deinit();
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "add OOM on stripe slice growth preserves state" {
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = fa.allocator();
    const w = try file.Small.init(a);
    defer w.deinit();

    for (0..file.Small.N) |i| _ = try w.add_value(@intCast(i));
    file.checkInvariants(file.Small, w);
    const len_before = w.slots[0].len;

    fa.fail_index = fa.alloc_index;
    fa.resize_fail_index = fa.resize_index;
    try std.testing.expectError(error.OutOfMemory, w.add_value(7));
    try std.testing.expectEqual(len_before, w.slots[0].len);
    file.checkInvariants(file.Small, w);

    fa.fail_index = std.math.maxInt(usize);
    fa.resize_fail_index = std.math.maxInt(usize);
    _ = try w.add_value(7);
    file.checkInvariants(file.Small, w);
    try std.testing.expectEqual(len_before + 1, w.slots[0].len);
}

test "heap fallback OOM preserves state" {
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = fa.allocator();
    const w = try file.Small.init(a);
    defer w.deinit();

    for (0..file.Small.L * file.Small.N) |i| _ = try w.add_value(@intCast(i));
    try std.testing.expectEqual(file.NIL, w.pool.free);
    file.checkInvariants(file.Small, w);

    const r = try w.shift(&.{});
    try std.testing.expectEqual(@as(usize, 0), r.size);

    // Let the fresh stripe's slice allocation succeed, then fail the heap
    // block allocation on the depleted pool.
    fa.fail_index = fa.alloc_index + 1;
    try std.testing.expectError(error.OutOfMemory, w.add_value(42));
    file.checkInvariants(file.Small, w);
    try std.testing.expectEqual(@as(u32, 0), w.slots[1].len);
    try std.testing.expectEqual(@as(usize, 1), w.slots[1].blocks.len);

    fa.fail_index = std.math.maxInt(usize);
    _ = try w.add_value(42);
    file.checkInvariants(file.Small, w);
    try std.testing.expectEqual(@as(u32, 1), w.slots[1].len);
}

test "shift OOM leaves the wheel unchanged and is retry-safe" {
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = fa.allocator();
    const w = try file.Small.init(a);
    defer w.deinit();

    _ = try w.add_value(0xCAFE);
    file.checkInvariants(file.Small, w);

    var backing: []u64 = &.{};
    defer file.freeBacking(a, backing);
    var i: usize = 0;
    while (i < file.Small.M - 1) : (i += 1) backing = (try w.shift(backing)).backing;
    try std.testing.expectEqual(@as(u32, file.Small.M - 1), w.cursor);

    fa.fail_index = fa.alloc_index;
    fa.resize_fail_index = fa.resize_index;
    try std.testing.expectError(error.OutOfMemory, w.shift(backing));
    try std.testing.expectEqual(@as(u32, file.Small.M - 1), w.cursor);
    file.checkInvariants(file.Small, w);
    try std.testing.expectEqual(@as(u32, 1), w.slots[0].len);

    fa.fail_index = std.math.maxInt(usize);
    fa.resize_fail_index = std.math.maxInt(usize);
    const r = try w.shift(backing);
    backing = r.backing;
    try std.testing.expectEqual(@as(usize, 1), r.size);
    try std.testing.expectEqual(@as(u64, 0xCAFE), r.backing[0]);
    try std.testing.expectEqual(@as(u32, file.Small.M), w.cursor);
    file.checkInvariants(file.Small, w);
}

test "finally human usage test" {
    var w = try file.TimingWheel(4, 2, 16).init(std.testing.allocator);
    defer w.deinit();

    const emptyArray = &[_]u64{};
    var backing = file.ShiftResult{
        .backing = emptyArray,
        .size = 0,
    };

    // Slot 0
    _ = try w.add_value(1);
    const idx12 = try w.add_value(2);
    _ = try w.add_value(3);

    // Slot 1
    backing = try w.shift(backing.backing);
    try file.expectSet(backing, emptyArray);
    const idx21 = try w.add_value(4);
    _ = try w.add_value(5);
    const idx23 = try w.add_value(6);
    w.delete_by_index(idx12);
    w.delete_by_index(idx23);

    // Slot 2
    backing = try w.shift(backing.backing);
    try file.expectSet(backing, emptyArray);
    w.delete_by_index(idx21);
    const idx31 = try w.add_value(7);
    const idx32 = try w.add_value(8);
    w.delete_by_index(idx32);
    w.delete_by_index(idx31);

    // Slot 3
    backing = try w.shift(backing.backing);
    try file.expectSet(backing, emptyArray);

    // Slot 0
    var expectTick4 = [_]u64{ 1, 3 };
    backing = try w.shift(backing.backing);
    try file.expectSet(backing, &expectTick4);

    // Slot 1
    var expectTick5 = [_]u64{5};
    backing = try w.shift(backing.backing);
    try file.expectSet(backing, &expectTick5);

    // Slot 2
    backing = try w.shift(backing.backing);
    try file.expectSet(backing, emptyArray);

    // Slot 3
    backing = try w.shift(backing.backing);
    try file.expectSet(backing, emptyArray);

    // Slot 0
    backing = try w.shift(backing.backing);
    try file.expectSet(backing, emptyArray);

    std.testing.allocator.free(backing.backing);
}
