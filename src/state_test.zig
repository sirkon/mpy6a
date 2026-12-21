//! Tests for `state.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const verztable = @import("verztable");
const binary = @import("binary.zig");
const replay_queue = @import("replay_queue.zig");
const order_list = @import("order_list.zig");

const file = @import("state.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "session ids use index-slice hashing with full-width equality" {
    var sessions: [3]file.Session = undefined;
    var map = file.SessionsMap.init(std.testing.allocator);
    defer map.deinit();

    const a: u128 = 0x0000_0000_0000_0001_0000_0000_0000_0001;
    const b: u128 = 0x0000_0000_0000_0001_0000_0000_0000_0002;
    // Same low 64 bits as `a`, different high bits.
    const c: u128 = 0x0000_0000_0000_0002_0000_0000_0000_0001;

    try map.put(a, &sessions[0]);
    try map.put(b, &sessions[1]);
    try map.put(c, &sessions[2]);

    try std.testing.expectEqual(@as(usize, 3), map.count());
    try std.testing.expectEqual(&sessions[0], map.get(a).?);
    try std.testing.expectEqual(&sessions[1], map.get(b).?);
    try std.testing.expectEqual(&sessions[2], map.get(c).?);
    try std.testing.expect(map.get(0x0000_0000_0000_0002_0000_0000_0000_0002) == null);
}

test "compensator registry hashes by name bytes" {
    var registry = file.CompensatorMap.init(std.testing.allocator);
    defer registry.deinit();

    try registry.put("marker", .{
        .name = "marker",
        .id = 1,
        .addrs = &.{.{ .host = "10.0.0.1", .port = 20301 }},
        .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
        .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
        .backpressure = .respect_red,
    });
    try registry.put("viper", .{
        .name = "viper",
        .id = 2,
        .addrs = &.{.{ .host = "10.0.0.2", .port = 20302 }},
        .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
        .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
        .backpressure = .ignore_red,
    });

    try std.testing.expect(registry.contains("marker"));
    try std.testing.expect(registry.contains("viper"));
    try std.testing.expect(!registry.contains("hermes"));
    try std.testing.expect(!registry.contains("Mark"));
}

test "the digest covers the topology and nothing else" {
    const first = file.CompensatorEndpoint{
        .name = "alpha",
        .id = 1,
        .addrs = &.{
            .{ .host = "10.0.0.1", .port = 20301 },
            .{ .host = "10.0.0.2", .port = 20301 },
        },
        .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
        .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
        .backpressure = .respect_red,
    };
    const base = file.digestCompensators(&.{first});

    // Policy and backpressure shape no slot and no number.
    var tuned = first;
    tuned.yellow = .{ .cpu = 0.1, .io = 0.2, .mem = 0.3 };
    tuned.backpressure = .ignore_red;
    try std.testing.expectEqualSlices(u8, &base, &file.digestCompensators(&.{tuned}));

    // The declared address order is the `addr_idx`, so it is part of the
    // registry.
    var reordered = first;
    reordered.addrs = &.{
        first.addrs[1],
        first.addrs[0],
    };
    try std.testing.expect(!std.mem.eql(u8, &base, &file.digestCompensators(&.{reordered})));

    // A different name is a different registry.
    var renamed = first;
    renamed.name = "beta";
    try std.testing.expect(!std.mem.eql(u8, &base, &file.digestCompensators(&.{renamed})));

    // A different id is a different registry.
    var reidentified = first;
    reidentified.id = 2;
    try std.testing.expect(!std.mem.eql(u8, &base, &file.digestCompensators(&.{reidentified})));
}

test "ring keeps tail minus head at most N" {
    var fixture: file.ConsensusFixture = .{};
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.log;
    const window = log.status.window();
    try std.testing.expectEqual(@as(u64, 15), window);

    var i: u64 = 0;
    while (i < window - 1) : (i += 1) {
        try std.testing.expect(log.canAccept());
        _ = log.pushSlot(0);
    }
    try std.testing.expectEqual(window - 1, log.status.len());
    try std.testing.expect(!log.canAccept());

    // The carrier reserve takes the last slot without widening the window.
    _ = log.pushSlot(0);
    try std.testing.expectEqual(window, log.status.len());
    try std.testing.expect(!log.canAccept());
}

test "status and counters default to a zero tick and no timeout" {
    const slot: file.StatusSlot = .{};
    try std.testing.expectEqual(file.OpStatus.none, slot.status);
    try std.testing.expectEqual(@as(u64, 0), slot.placed_tick);

    const counters: file.Counters = .{};
    try std.testing.expectEqual(@as(u64, 0), counters.rejected_by_timeout);
}

test "pushSlot stamps the placement tick" {
    var fixture: file.ConsensusFixture = .{};
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.log;
    const first = log.pushSlot(7);
    try std.testing.expectEqual(@as(u64, 7), first.slot.placed_tick);

    const second = log.pushSlot(8);
    try std.testing.expectEqual(@as(u64, 8), second.slot.placed_tick);
    try std.testing.expect(second.slot.placed_tick >= first.slot.placed_tick);
}

test "a bit is set once" {
    var slot: file.StatusSlot = .{};
    slot.notePlaced(2, 3);
    slot.confirm(1, 3);
    slot.confirm(1, 3);
    try std.testing.expectEqual(@as(u16, 1), slot.votes());
    try std.testing.expectEqual(file.OpStatus.none, slot.status);

    slot.confirm(2, 3);
    try std.testing.expectEqual(@as(u16, 2), slot.votes());
    try std.testing.expectEqual(file.OpStatus.committed, slot.status);
}

test "hopes never shrinks on a repeated send" {
    var slot: file.StatusSlot = .{};
    slot.notePlaced(2, 3);
    slot.noteSendDone();
    slot.noteSendDone();
    try std.testing.expectEqual(@as(u16, 2), slot.hopes);

    slot.loseTask(1, 3);
    try std.testing.expectEqual(@as(u16, 1), slot.hopes);
    slot.loseTask(1, 3);
    try std.testing.expectEqual(@as(u16, 0), slot.hopes);
    try std.testing.expectEqual(file.OpStatus.rejected, slot.status);
}

test "none never enters an envelope" {
    var fixture: file.ConsensusFixture = .{};
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.log;
    const first = log.pushSlot(0);
    _ = log.pushSlot(0);
    const third = log.pushSlot(0);

    log.statusAt(first.pos).decide(.committed);
    log.noteSolved(first.pos);
    log.statusAt(third.pos).decide(.rejected);
    log.noteSolved(third.pos);

    try std.testing.expectEqual(@as(u16, 1), log.envelopeCount());

    var bits = [_]u8{ 0xAA, 0xAA };
    try std.testing.expectEqual(@as(u16, 1), log.envelopeBits(&bits));
    try std.testing.expectEqual(@as(u8, 1), bits[0]);
    try std.testing.expectEqual(@as(u8, 0xAA), bits[1]);

    log.cover(1);
    try std.testing.expectEqual(@as(u16, 0), log.envelopeCount());
    try std.testing.expectEqual(@as(u64, 1), log.applied_head);
}

test "random accept vote and loss scripts match the reference model" {
    var fixture: file.ConsensusFixture = .{};
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.log;
    const q: u16 = 2; // F = 3: owner plus one mirror.
    var model = file.Reference{ .q = q, .window = log.status.window() };

    var prng = std.Random.DefaultPrng.init(0x5EED_C0DE_1234_5678);
    const random = prng.random();

    const steps = 500;
    var step: usize = 0;
    while (step < steps) : (step += 1) {
        switch (random.uintLessThan(u8, 7)) {
            0, 1 => {
                if (log.status.len() >= log.status.window()) continue;
                if (!log.canAccept()) continue;

                try std.testing.expect(model.tail <= model.head + model.window - 2);
                try std.testing.expectEqual(model.tail, log.status.tail);

                const pos = model.tail;
                const mutating = random.boolean();
                const placed = random.uintLessThan(u16, 3);

                const pushed = log.pushSlot(0);
                try std.testing.expectEqual(pos, pushed.pos);
                log.entry(pos).kind = if (mutating) .append else .nop;
                pushed.slot.notePlaced(placed, q);

                model.slots[pos] = .{ .mutating = mutating, .hopes = placed };
                model.tail += 1;
                model.settle(pos);
                if (pushed.slot.status != .none) {
                    log.noteSolved(pos);
                    model.noteSolved(pos);
                }
            },
            2, 3 => {
                const live = model.tail - model.head;
                if (live == 0) continue;
                const pos = model.head + random.uintLessThan(u64, live);
                if (model.slots[pos].status != .none) continue;

                const host: u8 = 1 + random.uintLessThan(u8, 2);
                log.statusAt(pos).confirm(host, q);
                if (log.statusAt(pos).status != .none) log.noteSolved(pos);

                model.slots[pos].confirmed |= file.mirrorBit(host);
                model.settle(pos);
                if (model.slots[pos].status != .none) model.noteSolved(pos);
            },
            4 => {
                const live = model.tail - model.head;
                if (live == 0) continue;
                const pos = model.head + random.uintLessThan(u64, live);
                if (model.slots[pos].status != .none) continue;

                const host: u8 = 1 + random.uintLessThan(u8, 2);
                log.statusAt(pos).loseTask(host, q);
                if (log.statusAt(pos).status != .none) log.noteSolved(pos);

                const slot = &model.slots[pos];
                if ((slot.confirmed & file.mirrorBit(host)) == 0 and slot.hopes > 0) {
                    slot.hopes -= 1;
                    model.settle(pos);
                    if (slot.status != .none) model.noteSolved(pos);
                }
            },
            5 => {
                log.advanceApplied();
                model.advance();

                const count = log.envelopeCount();
                try std.testing.expectEqual(model.resolvedPrefix(), count);
                if (count == 0) continue;

                var bits = [_]u8{ 0xAA, 0xAA, 0xAA };
                try std.testing.expectEqual(count, log.envelopeBits(&bits));

                var i: u16 = 0;
                while (i < count) : (i += 1) {
                    const want: u8 = if (model.slots[model.head + i].status == .committed) 1 else 0;
                    const got: u8 = (bits[i / 8] >> @intCast(i % 8)) & 1;
                    try std.testing.expectEqual(want, got);
                }

                log.cover(count);
                model.last_covered = model.head + count - 1;
                model.head += count;
            },
            else => {
                log.advanceApplied();
                model.advance();
            },
        }

        try std.testing.expectEqual(model.tail, log.status.tail);
        try std.testing.expectEqual(model.head, log.status.head);
        try std.testing.expectEqual(model.applied, log.applied_head);
        try std.testing.expectEqual(model.decided, log.decided_head);
        try std.testing.expectEqual(model.pending, log.pending);
        try std.testing.expectEqual(model.last_covered, log.last_covered);
        try std.testing.expect(log.status.len() <= log.status.window());
        try std.testing.expectEqual(model.resolvedPrefix(), log.envelopeCount());
        if (model.last_covered != 0) {
            try std.testing.expect(model.applied + 1 >= model.last_covered);
        }

        var pos = model.head;
        while (pos < model.tail) : (pos += 1) {
            const want = model.slots[pos];
            const got = log.status.atConst(pos);
            try std.testing.expectEqual(want.status, got.status);
            try std.testing.expectEqual(want.hopes, got.hopes);
            try std.testing.expectEqual(want.confirmed, got.confirmed);

            const entry = log.ring.retainedAt(pos).?;
            try std.testing.expectEqual(want.mutating, entry.kind.mutatesState());
        }
    }
}

test "state ids split into host, index, epoch and slice fields" {
    const host: u128 = 1;
    const index_id: u128 = 2;
    const epoch: u128 = 3;
    const slice: u128 = 5;
    const id = (host << 120) | (index_id << 104) | (epoch << 64) | slice;

    try std.testing.expectEqual(@as(u32, 3), file.epochOf(id));
    try std.testing.expectEqual(@as(u64, 5), file.sliceOf(id));
    try std.testing.expectEqual(@as(u16, 2), file.indexIdOf(id));

    const next = file.atEpochStart(id, 4);
    try std.testing.expectEqual(@as(u32, 4), file.epochOf(next));
    try std.testing.expectEqual(@as(u64, 0), file.sliceOf(next));
    try std.testing.expectEqual(host, next >> 120);
    try std.testing.expectEqual(index_id, (next >> 104) & 0xFFFF);
    try std.testing.expect(next > id);
}

test "beginEpoch restarts the cursors and clears the slots" {
    var fixture: file.ConsensusFixture = .{};
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.log;
    const first = log.pushSlot(9);
    first.slot.decide(.committed);
    log.noteDecided(first.pos);
    log.entry(first.pos).body = &.{};

    log.beginEpoch();

    try std.testing.expectEqual(@as(u64, 1), log.status.head);
    try std.testing.expectEqual(@as(u64, 1), log.status.tail);
    try std.testing.expectEqual(@as(u64, 0), log.decided_head);
    try std.testing.expectEqual(@as(u64, 0), log.applied_head);
    try std.testing.expectEqual(@as(?u64, null), log.pending);
    try std.testing.expectEqual(@as(u64, 0), log.last_covered);
    const slot = 1 & log.status.mask;
    try std.testing.expectEqual(file.OpStatus.none, log.status.slots[@intCast(slot)].status);
    try std.testing.expectEqual(@as(u64, 0), log.status.slots[@intCast(slot)].placed_tick);
    try std.testing.expectEqual(file.LogOpTag.nop, log.ring.slots[@intCast(slot)].kind);
}
