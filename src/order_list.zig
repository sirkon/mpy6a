const std = @import("std");

pub const OrderList = struct {
    const SENTINEL: u32 = 0;

    const Link = packed struct(u64) {
        prev: u32,
        next: u32,
    };

    /// The inactive list: no allocation, no entries. A snapshot clone of an
    /// empty data set uses it, so cloning stays allocation-free.
    pub const empty: OrderList = .{
        .allocator = undefined,
        .prevnext = &.{},
        .keys = &.{},
        .end = SENTINEL,
        .count = 0,
    };

    allocator: std.mem.Allocator,
    prevnext: []Link, //
    keys: []align(64) u128,
    end: u32, // First available slot.
    count: u32, // Current size.

    pub fn init(self: *OrderList, allocator: std.mem.Allocator, cap: u32) !void {
        if (cap == 0 or cap == std.math.maxInt(u32)) {
            return error.InvalidCapacity;
        }

        const data_cap = cap + 1; // +1 for SENTINEL = 0

        const prevnext = try allocator.alloc(Link, data_cap);
        errdefer allocator.free(prevnext);

        const keys = try allocator.alignedAlloc(u128, .@"64", data_cap);
        errdefer allocator.free(keys);

        // We have an inital full linked list for the cap.
        for (0..data_cap) |i| {
            const idx: u32 = @intCast(i);
            const prev = if (idx == 0) data_cap - 1 else idx - 1;
            const next = if (idx == data_cap - 1) 0 else idx + 1;
            prevnext[idx] = .{ .prev = prev, .next = next };
        }

        self.allocator = allocator;
        self.prevnext = prevnext;
        self.keys = keys;
        self.end = 1;
        self.count = 0;
    }

    pub fn deinit(self: *OrderList) void {
        if (self.prevnext.len != 0) self.allocator.free(self.prevnext);
        if (self.keys.len != 0) self.allocator.free(self.keys);
    }

    /// Inserts an element right into the end and returns said end index.
    pub inline fn push(self: *OrderList, key: u128) !u32 {
        var idx = self.end;
        if (idx == SENTINEL) {
            try self.grow();
            idx = self.end;
        }

        self.end = self.prevnext[idx].next;
        self.keys[idx] = key;
        self.count += 1;
        return idx;
    }

    /// Doubles the capacity when the free ring is exhausted. Indices already
    /// handed out stay valid: the used entries are copied as is, and only the
    /// new slots join the free ring before `end`.
    fn grow(self: *OrderList) !void {
        const old_data_cap = self.prevnext.len;
        const old_cap = old_data_cap - 1;
        if (old_cap == 0 or old_cap >= std.math.maxInt(u32) / 2) {
            return error.OutOfMemory;
        }
        std.debug.assert(self.end == SENTINEL and self.count == old_cap);

        const new_cap = old_cap * 2;
        const new_data_cap = new_cap + 1;

        const prevnext = try self.allocator.alloc(Link, new_data_cap);
        errdefer self.allocator.free(prevnext);

        const keys = try self.allocator.alignedAlloc(u128, .@"64", new_data_cap);
        errdefer self.allocator.free(keys);

        @memcpy(prevnext[0..old_data_cap], self.prevnext);
        @memcpy(keys[0..old_data_cap], self.keys);

        const first_new: u32 = @intCast(old_data_cap);
        var i: u32 = first_new;
        while (i < new_data_cap) : (i += 1) {
            prevnext[i] = .{
                .prev = if (i == first_new) @intCast(old_cap) else i - 1,
                .next = if (i + 1 == new_data_cap) SENTINEL else i + 1,
            };
        }

        // The last used slot used to point at the sentinel; it now points at
        // the first new free slot. The sentinel's prev closes the circular
        // order over the new tail.
        prevnext[old_cap].next = first_new;
        prevnext[SENTINEL].prev = @intCast(new_data_cap - 1);

        self.allocator.free(self.prevnext);
        self.allocator.free(self.keys);
        self.prevnext = prevnext;
        self.keys = keys;
        self.end = first_new;
    }

    pub inline fn len(self: *const OrderList) u32 {
        return self.count;
    }

    /// The oldest element, without removing it.
    pub inline fn front(self: *const OrderList) ?u128 {
        if (self.count == 0) return null;
        return self.keys[self.prevnext[SENTINEL].next];
    }

    /// Removes and returns the oldest element.
    pub inline fn popFront(self: *OrderList) ?u128 {
        if (self.count == 0) return null;
        const idx = self.prevnext[SENTINEL].next;
        const key = self.keys[idx];
        self.remove(idx);
        return key;
    }

    /// We need to keep an index to remove further.
    pub inline fn remove(self: *OrderList, idx: u32) void {
        std.debug.assert(idx != SENTINEL and idx < self.keys.len);
        self.count -= 1;

        const link = self.prevnext[idx];

        // The last element is easy-peasy.
        if (link.next == self.end) {
            @branchHint(.unlikely);
            self.end = idx;
            return;
        }

        // Generic path: need to rebuild an index.
        self.prevnext[link.prev].next = link.next;
        self.prevnext[link.next].prev = link.prev;

        const tail = self.prevnext[self.end].prev;
        self.prevnext[tail].next = idx;
        self.prevnext[idx] = .{ .prev = tail, .next = self.end };
        self.prevnext[self.end].prev = idx;

        self.end = idx;
    }

    /// Iterate over entries.
    pub const Iterator = struct {
        pool: *const OrderList,
        curr: u32,

        pub inline fn next(it: *Iterator) ?u128 {
            if (it.curr == it.pool.end) return null;
            const key = it.pool.keys[it.curr];
            it.curr = it.pool.prevnext[it.curr].next;
            return key;
        }
    };

    pub inline fn iterator(self: *const OrderList) Iterator {
        return .{
            .pool = self,
            .curr = if (self.count == 0) self.end else self.prevnext[SENTINEL].next,
        };
    }
};

test "OrderedU128Pool basic flow" {
    var pool: OrderList = undefined;
    try pool.init(std.testing.allocator, 10);
    defer pool.deinit();

    const h1 = try pool.push(100);
    const h2 = try pool.push(200);
    const h3 = try pool.push(300);

    pool.remove(h2); // Remove mid by an index.
    const h4 = try pool.push(400);
    _ = .{ h1, h3, h4 };

    var it = pool.iterator();
    try std.testing.expectEqual(@as(?u128, 100), it.next());
    try std.testing.expectEqual(@as(?u128, 300), it.next());
    try std.testing.expectEqual(@as(?u128, 400), it.next());
    try std.testing.expectEqual(@as(?u128, null), it.next());
}

test "order list grows and keeps indices" {
    var pool: OrderList = undefined;
    try pool.init(std.testing.allocator, 4);
    defer pool.deinit();

    var indices: [12]u32 = undefined;
    for (&indices, 0..) |*idx, i| {
        idx.* = try pool.push(@intCast(1000 + i));
    }

    // The first four indices are the original ones; growth appends new slots,
    // it never renumbers what the map already references.
    for (indices, 0..) |idx, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i + 1)), idx);
    }
    try std.testing.expectEqual(@as(u32, 12), pool.len());

    var it = pool.iterator();
    var expected: u128 = 1000;
    while (it.next()) |key| : (expected += 1) {
        try std.testing.expectEqual(expected, key);
    }
    try std.testing.expectEqual(@as(u128, 1012), expected);

    // A removal after growth frees its index for a later push without moving
    // any surviving entry.
    pool.remove(indices[2]);
    const reused = try pool.push(2000);
    try std.testing.expectEqual(@as(u32, 3), reused);
    try std.testing.expectEqual(@as(u32, 12), pool.len());
}

test "order list pops the front" {
    var pool: OrderList = undefined;
    try pool.init(std.testing.allocator, 4);
    defer pool.deinit();

    _ = try pool.push(7);
    _ = try pool.push(8);
    _ = try pool.push(9);

    try std.testing.expectEqual(@as(?u128, 7), pool.front());
    try std.testing.expectEqual(@as(?u128, 7), pool.popFront());
    try std.testing.expectEqual(@as(?u128, 8), pool.front());
    try std.testing.expectEqual(@as(?u128, 8), pool.popFront());
    try std.testing.expectEqual(@as(?u128, 9), pool.popFront());
    try std.testing.expectEqual(@as(?u128, null), pool.front());
    try std.testing.expectEqual(@as(?u128, null), pool.popFront());
    try std.testing.expectEqual(@as(u32, 0), pool.len());
}

test "an empty order list yields nothing" {
    var pool: OrderList = undefined;
    try pool.init(std.testing.allocator, 4);
    defer pool.deinit();

    var it = pool.iterator();
    try std.testing.expectEqual(@as(?u128, null), it.next());
}
