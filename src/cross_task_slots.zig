const std = @import("std");
const zigring = @import("zigring");
const cross_task = @import("cross_task.zig");

/// Fixed-size slot allocator for payload values that travel between OS
/// threads.
///
/// Capacity is chosen once at `init` and never changes afterwards: every slot
/// comes from one preallocated array and the free slots are threaded through a
/// free-list, so `acquire` and `release` never touch the backing allocator.
/// A libc mutex guards `head`, `tail` and `nexts`, making the allocator itself
/// safe to share between threads; the values stored in the slots are not
/// synchronized in any way.
///
/// The pool is parametrized over its payload: `CrossTask` values ride the
/// process-wide `cross_slots`, snapshot slot statuses ride `snapshot_slots`
/// (designs/SNAPSHOTS.md §2.1).
pub fn SlotPool(comptime Payload: type) type {
    return struct {
        const Self = @This();

        /// Returned by `acquire` when every slot is currently handed out.
        pub const AcquireError = error{CrossTaskFull};

        /// Backing allocator, kept so `deinit` can hand the slices back.
        allocator: std.mem.Allocator,
        /// Slots handed out by `acquire`. Values are left untouched by this type.
        tasks: []Payload,
        /// Index of the first free slot, -1 when every slot is handed out.
        head: i32,
        /// Index of the last free slot, only meaningful while `head >= 0`.
        tail: i32,
        /// `nexts[i]` is the free slot after `i`, or -1 when `i` ends the list.
        nexts: []i32,
        /// Guards `head`, `tail` and `nexts`.
        mutex: zigring.Mutex,

        /// Allocates `n` slots, all free, in hand-out order.
        ///
        /// `n` must be at least 1; the returned allocator owns the slices, so
        /// `deinit` must be called on the same instance, and the peer threads must
        /// have stopped before that happens.
        pub fn init(self: *Self, allocator: std.mem.Allocator, n: usize) !void {
            // An empty table has no valid head/tail pair (head would start at 0,
            // one past the last free slot), and an index must fit in i32.
            if (n == 0 or n > std.math.maxInt(i32)) return error.InvalidSize;

            const tasks = try allocator.alloc(Payload, n);
            errdefer allocator.free(tasks);

            const nexts = try allocator.alloc(i32, n);
            errdefer allocator.free(nexts);

            var i: usize = 0;
            while (i + 1 < n) : (i += 1) {
                nexts[i] = @intCast(i + 1);
            }
            nexts[n - 1] = -1;

            self.* = .{
                .allocator = allocator,
                .tasks = tasks,
                .head = 0,
                .tail = @intCast(n - 1),
                .nexts = nexts,
                .mutex = undefined,
            };
            self.mutex.init();
        }

        /// Destroys the mutex and returns the slices to the allocator.
        ///
        /// The caller must ensure no other thread still uses the allocator.
        pub fn deinit(self: *Self) void {
            self.mutex.deinit();
            self.allocator.free(self.tasks);
            self.allocator.free(self.nexts);
        }

        /// Pops the first free slot and returns its index, or `error.CrossTaskFull`
        /// when all `n` slots are currently handed out.
        ///
        /// The slot's memory is uninitialized and owned by the caller until the
        /// index is passed to `release`. Only `acquire` and `release` may touch the
        /// slot in the meantime; `at` exposes the pointer the caller writes through.
        pub fn acquire(self: *Self) AcquireError!u32 {
            self.mutex.lock();
            defer self.mutex.unlock();

            const i = self.head;
            if (i < 0) return error.CrossTaskFull;

            const index: usize = @intCast(i);
            self.head = self.nexts[index];
            return @intCast(index);
        }

        /// The payload stored in slot `i`.
        ///
        /// `i` must be an index currently handed out by `acquire`; the returned
        /// pointer stays valid until `i` is released.
        pub fn at(self: *Self, i: u32) *Payload {
            return &self.tasks[i];
        }

        /// Returns slot `i` to the free-list, appending it after the current tail so
        /// freed slots are handed back in release order.
        ///
        /// `i` must be an index currently handed out by `acquire`; releasing any
        /// other index is a caller bug that would splice the free-list onto itself,
        /// so it is left unchecked.
        pub fn release(self: *Self, i: u32) void {
            self.mutex.lock();
            defer self.mutex.unlock();

            self.nexts[i] = -1;
            const idx: i32 = @intCast(i);
            if (self.head < 0) {
                self.head = idx;
                self.tail = idx;
            } else {
                self.nexts[@intCast(self.tail)] = idx;
                self.tail = idx;
            }
        }

        /// Number of slots currently on the free-list; bounded so a corrupted list
        /// makes a test fail instead of hanging.
        pub fn freeCount(self: *const Self) usize {
            return self.freeCountUnlocked();
        }

        /// Number of slots currently handed out, read under the pool mutex so
        /// another thread's acquire/release cannot race the walk.
        pub fn inUseCount(self: *Self) usize {
            self.mutex.lock();
            defer self.mutex.unlock();
            const free = self.freeCountUnlocked();
            return if (free > self.tasks.len) 0 else self.tasks.len - free;
        }

        fn freeCountUnlocked(self: *const Self) usize {
            var count: usize = 0;
            var cur = self.head;
            while (cur >= 0) : (cur = self.nexts[@intCast(cur)]) {
                count += 1;
                if (count > self.tasks.len) return count;
            }
            return count;
        }
    };
}

/// The cross-thread task pool every thread of the shard shares.
pub const CrossTaskSlots = SlotPool(cross_task.CrossTask);

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

comptime {
    if (@import("builtin").is_test) {
        @import("cross_task_slots_test.zig").run(@This());
    }
}
