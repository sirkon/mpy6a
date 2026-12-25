//! Tests for `consensus_driver.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const binary = @import("binary.zig");
const cluster_transport = @import("cluster_transport.zig");
const replay_queue = @import("replay_queue.zig");
const resources = @import("resources.zig");
const state = @import("state.zig");
const config = @import("config.zig");
const wal = @import("wal.zig");
const res_handle = @import("resources_handle.zig");

const file = @import("consensus_driver.zig");
const Envelope = cluster_transport.CommitEnvelope;
const posix = std.posix;
const testing = std.testing;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

pub fn createWalFile(ctrl: *resources.Controller, host: u8, index: u16, tag: u128) !void {
    try ctrl.ensureIndexDir(index);
    const dir = try ctrl.indexDirPath(index);
    defer testing.allocator.free(dir);

    const path = try wal.walPath(testing.allocator, dir, host, index, tag);
    defer testing.allocator.free(path);

    const fd_raw = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .DIRECT = true }, 0o644);
    const errno = std.os.linux.errno(fd_raw);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    _ = std.os.linux.close(@intCast(fd_raw));
}

const ReplaySink = struct {
    ctrl: *resources.Controller,
    st: *state.IndexState,
    applied: usize = 0,

    fn applyBody(self: *ReplaySink, slice: u128, body: []const u8) anyerror!void {
        var r = binary.Reader.init(body);
        const decoded = try file.decodeLogBody(&r, &.{});
        switch (decoded.op) {
            .delay => |delay_record| {
                if (slice > self.st.state) self.st.state = slice;
                _ = try self.st.replay_queue.delayHead(delay_record.retry_time);
            },
            else => _ = try file.applyDecoded(self.ctrl, self.st, slice, decoded.op),
        }
        self.applied += 1;
    }

    fn record(self: *ReplaySink, state_idx: u128, op: []const u8) anyerror!void {
        switch (try wal.decodeEntry(op)) {
            .legacy => |body| try self.applyBody(state_idx, body),
            .consensus => |entry| {
                if (entry.kind != .record) return;
                try self.applyBody(entry.slice, entry.body);
            },
        }
    }
};

fn driveReplaySync(reader: *wal.WalReadFile, process: *wal.FileReadProcess, replay: *ReplaySink) !void {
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
            try replay.record(record.state_idx, record.op);
        }
        if (process.done) break;
        pending = try process.advance();
    }
}

test "log body roundtrips every op kind" {
    var frontier = [_]u128{ 0x11, 0x22, 0x33 };
    const ops = [_]file.LogOp{
        .{ .create = .{ .compensator = "marker", .payload = "hello" } },
        .{ .append = .{ .session_id = 7, .payload = "more" } },
        .{ .overwrite = .{ .session_id = 8, .payload = "whole" } },
        .{ .close = .{ .session_id = 9 } },
        .{ .repeat = .{ .session_id = 10, .retry_time = 42, .attempted = false } },
        .{ .compensate = .{ .new_id = 11, .original_id = 12 } },
        .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 13 } },
        .{ .capture = .{ .lost_host_id = 1, .host_id = 2, .host_state_id = 14, .n = 3, .retry_time = 0x1122 } },
        .{ .capture_compensate = .{ .lost_host_id = 1, .host_id = 2, .host_state_id = 15, .n = 4 } },
        .{ .capture_finish = .{ .lost_host_id = 1, .host_id = 2, .host_state_id = 16 } },
        .{ .delay = .{ .retry_time = 0x0102_0304_0506_0708 } },
        .{ .repeat = .{ .session_id = 17, .retry_time = 0x0A0B_0C0D_0E0F_1011, .attempted = true } },
        .{ .repeat = .{ .session_id = 18, .retry_time = 1, .attempted = false } },
        .nop,
        .{ .base = .{ .frontier = &frontier } },
    };

    for (ops) |op| {
        var bytes: [cluster_transport.FRAME_CAP]u8 = undefined;
        var w = binary.Writer.init(&bytes);
        try file.encodeLogBody(&w, op, null);

        var r = binary.Reader.init(bytes[0..w.pos]);
        const decoded = try file.decodeLogBody(&r, &frontier);
        try r.expectEnd();
        try file.expectOpEqual(op, decoded.op);
    }
}

test "an unknown tag is fifteen" {
    var zero = [_]u8{0};
    var zero_reader = binary.Reader.init(&zero);
    try testing.expectError(error.CorruptInput, file.decodeLogBody(&zero_reader, &.{}));

    // Tag 14 is reserved forever and tag 15 is still unknown.
    var reserved = [_]u8{14};
    var reserved_reader = binary.Reader.init(&reserved);
    try testing.expectError(error.CorruptInput, file.decodeLogBody(&reserved_reader, &.{}));

    var unknown = [_]u8{15};
    var unknown_reader = binary.Reader.init(&unknown);
    try testing.expectError(error.CorruptInput, file.decodeLogBody(&unknown_reader, &.{}));
}

test "repeat rejects a bad attempted byte and the old short body" {
    var old_body: [1 + 1 + 17 + 2]u8 = undefined;
    old_body[0] = @backingInt(state.LogOpTag.repeat);
    old_body[1] = 17;
    @memset(old_body[2..19], 0);
    old_body[19] = 0;
    old_body[20] = 0;
    var old_reader = binary.Reader.init(&old_body);
    try testing.expectError(error.CorruptInput, file.decodeLogBody(&old_reader, &.{}));

    var bad_flag: [1 + 1 + 25 + 2]u8 = undefined;
    bad_flag[0] = @backingInt(state.LogOpTag.repeat);
    bad_flag[1] = 25;
    @memset(bad_flag[2..27], 0);
    bad_flag[26] = 2;
    bad_flag[27] = 0;
    bad_flag[28] = 0;
    var bad_reader = binary.Reader.init(&bad_flag);
    try testing.expectError(error.CorruptInput, file.decodeLogBody(&bad_reader, &.{}));
}

test "the log body rejects a tail beyond its payload length" {
    var bytes: [1 + 1 + 16 + 1]u8 = undefined;
    bytes[0] = @backingInt(state.LogOpTag.close);
    bytes[1] = 17;
    @memset(bytes[2..18], 0);
    bytes[18] = 0xAA;

    var r = binary.Reader.init(&bytes);
    try testing.expectError(error.TrailingBytes, file.decodeLogBody(&r, &.{}));
}

test "the envelope bitmap occupies its declared width" {
    var envelope_bytes = [_]u8{ 0b0000_0101, 0xFF };
    const envelope = Envelope{
        .start_state_idx = 21,
        .no_of_decisions = 10,
        .decisions = &envelope_bytes,
    };

    var bytes: [cluster_transport.FRAME_CAP]u8 = undefined;
    var w = binary.Writer.init(&bytes);
    try file.encodeLogBody(&w, .nop, envelope);

    var r = binary.Reader.init(bytes[0..w.pos]);
    const decoded = try file.decodeLogBody(&r, &.{});
    try r.expectEnd();
    try testing.expectEqual(@as(u16, 10), decoded.envelope.?.no_of_decisions);
    try testing.expectEqual(@as(u128, 21), decoded.envelope.?.start_state_idx);
    try testing.expectEqualSlices(
        u8,
        &.{ 0b0000_0101, 0b0000_0011 },
        decoded.envelope.?.decisions,
    );

    envelope_bytes[1] = 0xFF;
    var bad = Envelope{ .no_of_decisions = 4, .decisions = &envelope_bytes };
    var scratch: [cluster_transport.FRAME_CAP]u8 = undefined;
    var bw = binary.Writer.init(&scratch);
    try testing.expectError(error.InvalidEnvelope, file.encodeLogBody(&bw, .nop, bad));
    bad.decisions = &.{};
    var scratch2: [cluster_transport.FRAME_CAP]u8 = undefined;
    var bw2 = binary.Writer.init(&scratch2);
    try testing.expectError(error.InvalidEnvelope, file.encodeLogBody(&bw2, .nop, bad));
}

test "an unknown compensator is recorded and rejected on every replica" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];

    // The name is no longer checked while planning: the record is written and
    // every replica rejects it with the same code, so the reply is an answer
    // from the apply, not a local guess.
    const seq = try fixture.logic.onMutation(0, .{ .create = .{ .compensator = "ghost", .payload = "x" } });
    fixture.logic.commitMutation(seq.slice(), 0, 0);

    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(@as(usize, 0), fixture.set.sessions.count());
    try testing.expectEqual(@as(u128, 1), fixture.set.state);
}

test "commitMutation stamps the author's positions with the frame tick" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(seq.slice(), 0, 13);

    const log = &fixture.logic.logs[0];
    for (seq.slice()) |plan| {
        try testing.expectEqual(@as(u64, 13), log.statusAt(plan.position).placed_tick);
    }
}

test "recover stamps restored positions with tick zero and a terminal status" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var frontier = [_]u128{ 42, 42, 42 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 42, &frontier);

    var body: [cluster_transport.FRAME_CAP]u8 = undefined;
    const committed = [_]u8{1};
    const records = [_]file.RecoveryRecord{
        try file.recoveryRecord(
            .{ .create = .{ .compensator = "marker", .payload = "x" } },
            1,
            .{ .start_state_idx = 1, .no_of_decisions = 1, .decisions = &committed },
            &body,
        ),
    };
    try fixture.logic.recover(&[_]file.RecoveryTail{.{ .host = 0, .records = &records }});

    const log = &fixture.logic.logs[0];
    try testing.expect(log.status.tail > log.status.head);
    var pos = log.status.head;
    while (pos < log.status.tail) : (pos += 1) {
        const slot = log.statusAt(pos);
        try testing.expectEqual(@as(u64, 0), slot.placed_tick);
        try testing.expect(slot.status != .none);
    }
}

test "expireInflight rejects only past the tick limit" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.placeAt(0, .nop, 1, .none, 0);
    const log = &fixture.logic.logs[0];
    const pos = log.status.head;

    try testing.expectEqual(@as(u16, 0), fixture.logic.expireInflight(20));
    try testing.expectEqual(state.OpStatus.none, log.statusAt(pos).status);
    try testing.expectEqual(@as(u64, 0), log.counters.rejected_by_timeout);
    try testing.expectEqual(@as(u64, 0), log.decided_head);

    try testing.expectEqual(@as(u16, 1), fixture.logic.expireInflight(21));
    try testing.expectEqual(state.OpStatus.rejected, log.statusAt(pos).status);
    try testing.expectEqual(@as(u64, 1), log.counters.rejected_by_timeout);
    try testing.expectEqual(pos, log.decided_head);
}

test "expireInflight skips old decisions and stops at a young one" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.placeAt(0, .nop, 1, .committed, 0);
    try fixture.placeAt(0, .nop, 2, .none, 0);
    try fixture.placeAt(0, .nop, 3, .committed, 21);
    try fixture.placeAt(0, .nop, 4, .none, 0);

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(@as(u16, 1), fixture.logic.expireInflight(21));
    try testing.expectEqual(state.OpStatus.committed, log.statusAt(1).status);
    try testing.expectEqual(state.OpStatus.rejected, log.statusAt(2).status);
    try testing.expectEqual(state.OpStatus.committed, log.statusAt(3).status);
    try testing.expectEqual(state.OpStatus.none, log.statusAt(4).status);
    try testing.expectEqual(@as(u64, 1), log.counters.rejected_by_timeout);
}

test "expireInflight leaves foreign logs alone" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.placeAt(1, .nop, 1, .none, 0);
    try testing.expectEqual(@as(u16, 0), fixture.logic.expireInflight(1000));
    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[1].statusAt(1).status);
    try testing.expectEqual(@as(u64, 0), fixture.logic.logs[1].counters.rejected_by_timeout);
}

test "expireInflight counts one timeout rejection per position" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.placeAt(0, .nop, 1, .none, 0);
    try fixture.placeAt(0, .nop, 2, .none, 5);

    try testing.expectEqual(@as(u16, 2), fixture.logic.expireInflight(30));
    try testing.expectEqual(@as(u64, 2), fixture.logic.counters(0).rejected_by_timeout);
}

test "a late confirmation does not undo a timeout rejection" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.placeAt(0, .nop, 1, .none, 0);
    try testing.expectEqual(@as(u16, 1), fixture.logic.expireInflight(21));

    fixture.logic.onDecision(0, 1, .{ .state_id = 1, .decision = .confirmed });

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(state.OpStatus.rejected, log.statusAt(1).status);
    try testing.expectEqual(@as(u64, 1), log.counters.rejected_by_timeout);
    try testing.expectEqual(@as(u64, 0), log.counters.rejected_by_explicit_vote);
}

test "the timeout counter is emitted to the log" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.placeAt(0, .nop, 1, .none, 0);
    try testing.expectEqual(@as(u16, 1), fixture.logic.expireInflight(21));

    var log = file.CounterLog{};
    fixture.logic.logCounters(&log);

    try testing.expectEqual(@as(usize, file.CLUSTER_HOSTS), log.records);
    try testing.expectEqual(@as(u64, 1), log.timeout);
}

test "a late envelope bit does not undo a timeout rejection" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.placeAt(0, .nop, 1, .none, 0);
    try testing.expectEqual(@as(u16, 1), fixture.logic.expireInflight(21));

    // A carrier that arrives after the timeout still calls the position
    // committed: a terminal verdict is never replaced.
    var bits = [_]u8{0b1};
    fixture.logic.onEnvelope(0, .{
        .start_state_idx = 1,
        .no_of_decisions = 1,
        .decisions = &bits,
    });

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(state.OpStatus.rejected, log.statusAt(1).status);
    try testing.expectEqual(@as(u64, 1), log.counters.rejected_by_timeout);
    try testing.expectEqual(@as(u64, 0), log.counters.rejected_by_explicit_vote);
}

test "recover after a timeout restores tick-zero terminal positions" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // A position the ticker rejects before the restart.
    try fixture.placeAt(0, .nop, 1, .none, 0);
    try testing.expectEqual(@as(u16, 1), fixture.logic.expireInflight(21));
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(1).status);

    var frontier = [_]u128{ 42, 42, 42 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 42, &frontier);

    // The restart reads the record back from the WAL tail. With no envelope
    // the standard cold start still rejects it, whatever the ticker decided
    // before the restart.
    var body: [cluster_transport.FRAME_CAP]u8 = undefined;
    const records = [_]file.RecoveryRecord{
        try file.recoveryRecord(
            .{ .create = .{ .compensator = "marker", .payload = "x" } },
            1,
            null,
            &body,
        ),
    };
    try fixture.logic.recover(&[_]file.RecoveryTail{.{ .host = 0, .records = &records }});

    const log = &fixture.logic.logs[0];
    // The applied prefix left the status ring, so its physical slot is what
    // still names the restored position.
    const restored = log.status.retainedAt(1) orelse return error.LostRestoredSlot;
    try testing.expectEqual(@as(u64, 0), restored.placed_tick);
    try testing.expectEqual(state.OpStatus.rejected, restored.status);

    // A terminal position is never expired, and the restart does not reset
    // the counter of the run before it.
    try testing.expectEqual(@as(u16, 0), fixture.logic.expireInflight(10_000));
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).rejected_by_timeout);
}

test "the ring boundary refuses with Backpressured and writes nothing" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try createWalFile(&fixture.ctrl, 0, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(0, 0, 0);
    try testing.expectEqual(writer, try fixture.ctrl.walWriterFor(0, 0));

    const log = &fixture.logic.logs[0];
    while (log.canAccept()) _ = log.pushSlot(0);
    try testing.expect(!log.canAccept());

    const status_len = log.status.len();
    const free_before = fixture.consensus.free_len;

    try testing.expectError(
        error.Backpressured,
        fixture.logic.onMutation(0, .{ .create = .{ .compensator = "marker", .payload = "x" } }),
    );

    try testing.expectEqual(status_len, log.status.len());
    try testing.expectEqual(free_before, fixture.consensus.free_len);
    try testing.expectEqual(@as(u128, 0), writer.head);
    try testing.expectEqual(@as(usize, 0), fixture.set.sessions.count());
}

test "a refused op can be retried in the same session" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];
    const created = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "hello" },
    });
    fixture.logic.commitMutation(created.slice(), 0, 0);

    const session_id = fixture.set.state;
    const session = fixture.set.sessions.get(session_id).?;
    const payload_len = session.data.data.len;

    while (log.canAccept()) _ = log.pushSlot(0);
    const refused_tail = log.status.tail;
    const free_before = fixture.consensus.free_len;

    try testing.expectError(
        error.Backpressured,
        fixture.logic.onMutation(0, .{ .append = .{ .session_id = session_id, .payload = " world" } }),
    );
    try testing.expectEqual(refused_tail, log.status.tail);
    try testing.expectEqual(payload_len, session.data.data.len);
    try testing.expectEqual(free_before, fixture.consensus.free_len);

    while (log.status.len() > 0) {
        log.status.head += 1;
        _ = log.ring.popFront();
    }
    try testing.expect(log.canAccept());

    const retried = try fixture.logic.onMutation(0, .{
        .append = .{ .session_id = session_id, .payload = " world" },
    });
    try testing.expectEqual(refused_tail, retried.items[0].position);
    fixture.logic.commitMutation(retried.slice(), 0, 0);

    const after = fixture.set.sessions.get(session_id).?;
    try testing.expect(after.data.data.len > payload_len);
}

/// Drains a writer's flush batches into its own file synchronously.
fn flushSyncToFile(writer: *wal.WalWriteFile) void {
    while (writer.nextFlush()) |op| {
        var done: usize = 0;
        while (done < op.data.len) {
            const at: std.posix.off_t = @intCast(op.offset + done);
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

const OwnedConsensusEntry = struct {
    kind: wal.ConsensusKind,
    slice: u128,
    position: u64,
    status: wal.ConsensusStatus,
    body: []u8,

    fn deinit(self: *OwnedConsensusEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }
};

fn readConsensusEntries(
    allocator: std.mem.Allocator,
    ctrl: *resources.Controller,
    host: u8,
    index: u16,
    tag: u128,
) ![]OwnedConsensusEntry {
    var list: std.ArrayList(OwnedConsensusEntry) = .empty;
    errdefer {
        for (list.items) |*entry| entry.deinit(allocator);
        list.deinit(allocator);
    }

    const reader = try ctrl.walOpenRead(host, index, tag);
    defer ctrl.walCloseRead(reader);
    const process = try reader.beginRead(allocator, .read_all);
    defer reader.endRead(allocator, process);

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
            switch (try wal.decodeEntry(record.op)) {
                .legacy => {},
                .consensus => |entry| {
                    const body = try allocator.dupe(u8, entry.body);
                    errdefer allocator.free(body);
                    try list.append(allocator, .{
                        .kind = entry.kind,
                        .slice = entry.slice,
                        .position = entry.position,
                        .status = entry.status,
                        .body = body,
                    });
                },
            }
        }
        if (process.done) break;
        pending = try process.advance();
    }
    return list.toOwnedSlice(allocator);
}

fn freeConsensusEntries(allocator: std.mem.Allocator, entries: []OwnedConsensusEntry) void {
    for (entries) |*entry| entry.deinit(allocator);
    allocator.free(entries);
}

fn fillWalToFull(writer: *wal.WalWriteFile) !void {
    var big: [900]u8 = @splat(0xA5);
    while (true) {
        const next = writer.head + 1;
        writer.write(next, writer.head, &big) catch |err| switch (err) {
            error.WalFull => break,
            else => return err,
        };
    }
    // A large record may have needed two buffers while two stayed free. Fill
    // the remaining slack with one-buffer records until even those refuse.
    var small: [64]u8 = @splat(0x5A);
    while (true) {
        const next = writer.head + 1;
        writer.write(next, writer.head, &small) catch |err| switch (err) {
            error.WalFull => return,
            else => return err,
        };
    }
}

test "dev create append overwrite close repeat matches a WAL replay" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.ctrl.initRing(0, 1);
    defer fixture.ctrl.rings[0].deinit();

    try createWalFile(&fixture.ctrl, 0, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(0, 0, 0);
    try testing.expectEqual(writer, try fixture.ctrl.walWriterFor(0, 0));

    const ops = [_]file.LogOp{
        .{ .create = .{ .compensator = "marker", .payload = "hello" } },
        .{ .append = .{ .session_id = 1, .payload = " world" } },
        .{ .overwrite = .{ .session_id = 1, .payload = "bye" } },
        .{ .close = .{ .session_id = 1 } },
        .{ .create = .{ .compensator = "marker", .payload = "queued" } },
        .{ .repeat = .{ .session_id = 5, .retry_time = 7, .attempted = false } },
    };

    var stream_len: usize = 0;
    var applied: usize = 0;
    for (ops) |op| {
        const seq = try fixture.logic.onMutation(0, op);
        const plan = seq.items[0];
        stream_len += wal.framedLen(wal.consensusEntryLen(plan.body.len));
        fixture.logic.commitMutation(seq.slice(), 0, 0);
        try testing.expectEqual(plan.slice, writer.head);
        applied += 1;
    }

    var pad_storage: [2048]u8 = @splat('p');
    const page: usize = fixture.cfg.wal.lba();
    var chosen: ?usize = null;
    var n: usize = 0;
    while (n <= pad_storage.len) : (n += 1) {
        const padded = file.LogOp{ .create = .{ .compensator = "marker", .payload = pad_storage[0..n] } };
        const body_len = try file.encodedBodyLen(padded);
        if ((stream_len + wal.framedLen(wal.consensusEntryLen(body_len))) % page == 0) {
            chosen = n;
            break;
        }
    }
    try testing.expect(chosen != null);

    const last = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = pad_storage[0..chosen.?] },
    });
    fixture.logic.commitMutation(last.slice(), 0, 0);
    applied += 1;
    flushSyncToFile(writer);

    fixture.ctrl.closeWalWrite(0, writer);

    var fresh: state.IndexState = undefined;
    try fixture.ctrl.initIndexState(&fresh);
    defer fixture.ctrl.deinitIndexState(&fresh);

    var replay = ReplaySink{ .ctrl = &fixture.ctrl, .st = &fresh };
    {
        const reader = try fixture.ctrl.walOpenRead(0, 0, 0);
        defer fixture.ctrl.walCloseRead(reader);
        const process = try reader.beginRead(testing.allocator, .read_all);
        defer reader.endRead(testing.allocator, process);
        try driveReplaySync(reader, process, &replay);
        try testing.expect(process.done);
    }

    try testing.expectEqual(applied, replay.applied);
    try file.expectSameState(&fixture.ctrl, &fixture.set, &fresh);
}

test "author plan record is durable before dev apply" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try createWalFile(&fixture.ctrl, 0, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(0, 0, 0);

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "durable" },
    });
    const plan = seq.items[0];
    const expected = try testing.allocator.dupe(u8, plan.body);
    defer testing.allocator.free(expected);

    fixture.logic.commitMutation(seq.slice(), 0, 0);
    try testing.expectEqual(@as(usize, 1), fixture.set.sessions.count());

    flushSyncToFile(writer);
    const entries = try readConsensusEntries(testing.allocator, &fixture.ctrl, 0, 0, 0);
    defer freeConsensusEntries(testing.allocator, entries);

    var records: usize = 0;
    var verdicts: usize = 0;
    for (entries) |entry| {
        switch (entry.kind) {
            .record => {
                records += 1;
                try testing.expectEqual(plan.slice, entry.slice);
                try testing.expectEqual(plan.position, entry.position);
                try testing.expectEqual(wal.ConsensusStatus.committed, entry.status);
                try testing.expectEqualSlices(u8, expected, entry.body);
            },
            .verdict => verdicts += 1,
        }
    }
    try testing.expectEqual(@as(usize, 1), records);
    try testing.expectEqual(@as(usize, 0), verdicts);
}

test "fatal WAL refusal stops accepting an author plan" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try createWalFile(&fixture.ctrl, 0, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(0, 0, 0);
    writer.fault(.IO);

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "refused" },
    });
    fixture.logic.commitMutation(seq.slice(), 0, 0);

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u128, 0), fixture.set.state);
    try testing.expectEqual(@as(usize, 0), fixture.set.sessions.count());
    try testing.expectEqual(@as(?wal.WalError, error.WalFaulted), fixture.logic.walFatal());
    fixture.logic.freePlans(seq.slice());
}

test "transient WalFull leaves an author plan unaccepted and retries" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try createWalFile(&fixture.ctrl, 0, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(0, 0, 0);
    try fillWalToFull(writer);

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "retry" },
    });
    try testing.expectError(error.WalFull, fixture.logic.commitMutationStrict(seq.slice(), 2, 0));

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u128, 0), fixture.sets[0].state);

    flushSyncToFile(writer);
    try fixture.logic.commitMutationStrict(seq.slice(), 2, 0);
    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(state.OpStatus.none, log.statusAt(1).status);

    flushSyncToFile(writer);
    const entries = try readConsensusEntries(testing.allocator, &fixture.ctrl, 0, 0, 0);
    defer freeConsensusEntries(testing.allocator, entries);

    var records: usize = 0;
    var verdicts: usize = 0;
    for (entries) |entry| switch (entry.kind) {
        .record => {
            records += 1;
            try testing.expectEqual(@as(u128, 1), entry.slice);
            try testing.expectEqual(@as(u64, 1), entry.position);
            try testing.expectEqual(wal.ConsensusStatus.none, entry.status);
        },
        .verdict => verdicts += 1,
    };
    try testing.expectEqual(@as(usize, 1), records);
    try testing.expectEqual(@as(usize, 0), verdicts);
}

test "each terminal transition writes exactly one verdict entry" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try createWalFile(&fixture.ctrl, 0, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(0, 0, 0);

    const ops = [_]file.LogOp{
        .{ .create = .{ .compensator = "marker", .payload = "one" } },
        .{ .create = .{ .compensator = "marker", .payload = "two" } },
        .{ .create = .{ .compensator = "marker", .payload = "three" } },
        .{ .create = .{ .compensator = "marker", .payload = "four" } },
        .{ .create = .{ .compensator = "marker", .payload = "five" } },
    };
    var slices: [5]u128 = undefined;
    var i: usize = 0;
    while (i < ops.len) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, ops[i]);
        slices[i] = seq.items[0].slice;
        const placed: u16 = if (i == 2) 1 else if (i == 4) 0 else 2;
        try fixture.logic.commitMutationStrict(seq.slice(), placed, 0);
    }

    // onDecision -> committed
    fixture.logic.onDecisionStrict(0, 1, .{ .state_id = slices[0], .decision = .confirmed }) catch unreachable;
    // onEnvelope -> rejected
    const reject_bits = [_]u8{0};
    try fixture.logic.onEnvelopeStrict(0, .{
        .start_state_idx = slices[1],
        .no_of_decisions = 1,
        .decisions = &reject_bits,
    });
    // delivery loss -> rejected
    try fixture.logic.onLostTaskStrict(0, 3, 1);
    // expiry -> rejected
    try testing.expectEqual(@as(u16, 1), fixture.logic.expireInflight(21));

    // Duplicate / late transitions across the other paths append nothing.
    fixture.logic.onDecision(0, 1, .{ .state_id = slices[0], .decision = .confirmed });
    fixture.logic.onDecision(0, 2, .{ .state_id = slices[0], .decision = .rejected_you_are_late });
    fixture.logic.onEnvelope(0, .{
        .start_state_idx = slices[1],
        .no_of_decisions = 1,
        .decisions = &reject_bits,
    });
    fixture.logic.onLostTask(0, 3, 1);
    fixture.logic.onDecision(0, 2, .{ .state_id = slices[3], .decision = .confirmed });
    try testing.expectEqual(@as(u16, 0), fixture.logic.expireInflight(100));

    flushSyncToFile(writer);
    const entries = try readConsensusEntries(testing.allocator, &fixture.ctrl, 0, 0, 0);
    defer freeConsensusEntries(testing.allocator, entries);

    var record_count: [6]usize = @splat(0);
    var verdict_count: [6]usize = @splat(0);
    var verdict_status: [6]?wal.ConsensusStatus = @splat(null);
    for (entries) |entry| {
        const pos: usize = @intCast(entry.position);
        try testing.expect(pos >= 1 and pos <= 5);
        switch (entry.kind) {
            .record => {
                record_count[pos] += 1;
                try testing.expectEqual(wal.ConsensusStatus.none, entry.status);
            },
            .verdict => {
                verdict_count[pos] += 1;
                verdict_status[pos] = entry.status;
                try testing.expectEqual(slices[pos - 1], entry.slice);
            },
        }
    }
    try testing.expectEqual(@as(usize, 1), record_count[1]);
    try testing.expectEqual(@as(usize, 1), record_count[2]);
    try testing.expectEqual(@as(usize, 1), record_count[3]);
    try testing.expectEqual(@as(usize, 1), record_count[4]);
    try testing.expectEqual(@as(usize, 1), record_count[5]);
    try testing.expectEqual(@as(usize, 1), verdict_count[1]);
    try testing.expectEqual(@as(usize, 1), verdict_count[2]);
    try testing.expectEqual(@as(usize, 1), verdict_count[3]);
    try testing.expectEqual(@as(usize, 1), verdict_count[4]);
    try testing.expectEqual(@as(usize, 1), verdict_count[5]);
    try testing.expectEqual(@as(?wal.ConsensusStatus, .committed), verdict_status[1]);
    try testing.expectEqual(@as(?wal.ConsensusStatus, .rejected), verdict_status[2]);
    try testing.expectEqual(@as(?wal.ConsensusStatus, .rejected), verdict_status[3]);
    try testing.expectEqual(@as(?wal.ConsensusStatus, .rejected), verdict_status[4]);
    try testing.expectEqual(@as(?wal.ConsensusStatus, .rejected), verdict_status[5]);
}

test "two competing isolations do not gather two quorums" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const a = file.LogOp{ .isolate = .{ .host_id = 1, .lost_host_state_id = 7 } };
    const b = file.LogOp{ .isolate = .{ .host_id = 1, .lost_host_state_id = 9 } };

    // A mirror that has seen both competing commands rejects each of them,
    // whatever its own author's position is.
    try fixture.place(0, a, 1, .none);
    try fixture.place(1, b, 1, .none);
    try file.expectVerdict(.rejected_already_isolated, fixture.logic.voteIsolate(1, 7));
    try file.expectVerdict(.rejected_already_isolated, fixture.logic.voteIsolate(1, 9));

    // A mirror that has seen only A confirms it. With q = 2 that gives A the
    // owner's implicit vote plus this one, while B has no second vote.
    var alone: file.ClusterFixture = undefined;
    try alone.init();
    defer alone.deinit();
    try alone.place(0, a, 1, .none);
    try file.expectVerdict(.confirmed, alone.logic.voteIsolate(1, 7));

    // The same terminal slice is the same isolation, not a competitor.
    try alone.place(2, a, 1, .none);
    try file.expectVerdict(.confirmed, alone.logic.voteIsolate(1, 7));
}

test "an applied slice is never above S_final" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "one" } }, 1, .committed);
    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "two" } }, 2, .committed);
    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "three" } }, 3, .none);
    try fixture.place(1, .nop, 4, .none);

    _ = try fixture.logic.onBatchEnd(1);
    try testing.expectEqual(@as(u128, 1), fixture.sets[1].state);
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].sessions.count());

    fixture.logic.logs[1].statusAt(3).status = .committed;
    _ = try fixture.logic.onBatchEnd(1);
    try testing.expectEqual(@as(u128, 2), fixture.sets[1].state);
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].sessions.count());

    // The isolation applied only after the isolated set reached S_final.
    try fixture.place(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 2 } }, 1, .committed);
    try fixture.place(0, .nop, 2, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(u128, 2), fixture.sets[1].terminal);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[1].state));

    // Slice three is above the terminal one and must not reach the state.
    fixture.logic.logs[1].statusAt(4).status = .committed;
    _ = try fixture.logic.onBatchEnd(1);

    try testing.expectEqual(@as(usize, 2), fixture.sets[1].sessions.count());
    try testing.expect(fixture.sets[1].sessions.get(1) != null);
    try testing.expect(fixture.sets[1].sessions.get(2) != null);
    try testing.expect(fixture.sets[1].sessions.get(3) == null);
    try testing.expectEqual(@as(u64, 4), fixture.logic.logs[1].applied_head);
}

test "the epoch rises exactly once" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[1].state = 3;

    try fixture.place(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 2 } }, 1, .committed);
    try fixture.place(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 3 } }, 2, .committed);
    try fixture.place(0, .nop, 3, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[1].state));
    try testing.expectEqual(@as(u128, 2), fixture.sets[1].terminal);
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[0].registry.count());

    const record = fixture.logic.logs[0].registry.get(.{ .host = 1, .epoch = 0 }).?;
    try testing.expectEqual(@as(u128, 2), record.slice);
    try testing.expect(record.decided);
}

test "chain ownership derives the self-authored predicate from the holding log" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // A survivor-authored chain lives on the survivor's log.
    const survivor_key = state.ChainKey{ .lost_host = 0, .epoch = 0 };
    const survivor = try fixture.logic.logs[1].chains.getOrPut(survivor_key);
    survivor.value_ptr.* = .{ .terminal = 4, .last_host = 1, .last_state = 1 };
    try testing.expect(!fixture.logic.isSelfAuthoredChain(0, 0));
    const survivor_owner = fixture.logic.chainOwnership(0, 0).?;
    try testing.expectEqual(@as(u8, 1), survivor_owner.author);
    try testing.expect(!survivor_owner.isSelfAuthored());

    // A self-authored chain lives on the lost host's own log.
    const own_key = state.ChainKey{ .lost_host = 1, .epoch = 0 };
    const own = try fixture.logic.logs[1].chains.getOrPut(own_key);
    own.value_ptr.* = .{ .terminal = 4, .last_host = 1, .last_state = 1 };
    try testing.expect(fixture.logic.isSelfAuthoredChain(1, 0));
    const own_owner = fixture.logic.chainOwnership(1, 0).?;
    try testing.expectEqual(@as(u8, 1), own_owner.author);
    try testing.expect(own_owner.isSelfAuthored());
    try testing.expect(fixture.logic.chainOwnership(2, 0) == null);
    try testing.expect(!fixture.logic.isSelfAuthoredChain(2, 0));
}

test "restart probe state resets on beginRestart" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.logic.restart_probe.planned_isolate_host = 0;
    fixture.logic.restart_probe.planned_isolate_position = 3;
    fixture.logic.restart_probe.planned_isolate_slice = 7;
    fixture.logic.restart_probe.planned_isolate_committed = true;
    fixture.logic.restart_probe.attempt_pass = 4;
    fixture.logic.restart_probe.branch = .immediate_finalization;
    fixture.logic.restart_probe.branch_logged = true;
    fixture.logic.restart_probe.finalized = true;

    fixture.logic.beginRestart(0);
    try testing.expectEqual(file.RestartBranch.undecided, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(?u64, null), fixture.logic.restart_probe.planned_isolate_position);
    try testing.expectEqual(@as(?u128, null), fixture.logic.restart_probe.planned_isolate_slice);
    try testing.expect(!fixture.logic.restart_probe.planned_isolate_committed);
    try testing.expectEqual(@as(u64, 0), fixture.logic.restart_probe.attempt_pass);
    try testing.expect(!fixture.logic.restart_probe.branch_logged);
    try testing.expect(!fixture.logic.restart_probe.finalized);
}

test "host restart passes through all four branches" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const own: u8 = 0;

    // Isolate failed: wait for the host's own CaptureFinish.
    fixture.logic.beginRestart(own);
    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    const self_isolation = fixture.logic.restartIsolate(own);
    try testing.expectEqual(own, self_isolation.host_id);
    try testing.expectEqual(fixture.sets[own].state, self_isolation.lost_host_state_id);
    const user_op = file.LogOp{ .create = .{ .compensator = "marker", .payload = "x" } };
    try testing.expectError(error.Backpressured, fixture.logic.admit(own, user_op));

    fixture.logic.restartIsolateFailed();
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try testing.expectError(error.Backpressured, fixture.logic.admit(own, user_op));

    fixture.logic.restartCaptureFinish(1);
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    fixture.logic.restartCaptureFinish(own);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    _ = try fixture.logic.admit(own, user_op);

    // Isolate succeeded, finalization failed: wait for the chain's final
    // command, then finish.
    fixture.logic.beginRestart(own);
    fixture.logic.restartIsolateSucceeded();
    try testing.expectEqual(file.RestartPhase.finalizing, fixture.logic.restartPhase());
    fixture.logic.restartFinalizeFailed();
    try testing.expectEqual(file.RestartPhase.awaiting_finalize, fixture.logic.restartPhase());
    fixture.logic.restartCaptureFinish(own);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());

    // Isolate succeeded, finalization succeeded: positions start from one.
    try fixture.place(own, .nop, 1, .none);
    fixture.logic.beginRestart(own);
    fixture.logic.restartIsolateSucceeded();
    fixture.logic.restartFinalized();
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[own].status.tail);
    _ = try fixture.logic.admit(own, user_op);
}

test "an operation on a session of another epoch is refused before the log" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "old" } }, 1, .committed);
    try fixture.place(1, .nop, 2, .committed);
    _ = try fixture.logic.onBatchEnd(1);
    try testing.expect(fixture.sets[1].sessions.get(1) != null);

    try fixture.place(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1, .committed);
    try fixture.place(0, .nop, 2, .committed);
    _ = try fixture.logic.onBatchEnd(0);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[1].state));

    const tail_before = fixture.logic.logs[1].status.tail;
    const admission = try fixture.logic.admit(1, .{
        .append = .{ .session_id = 1, .payload = "late" },
    });
    try file.expectVerdict(.rejected_you_are_late, admission.verdict);
    try testing.expectEqual(tail_before, fixture.logic.logs[1].status.tail);

    const unknown = try fixture.logic.admit(1, .{
        .close = .{ .session_id = 99 },
    });
    try file.expectVerdict(.rejected_you_are_late, unknown.verdict);
    try testing.expectEqual(tail_before, fixture.logic.logs[1].status.tail);

    const fresh = try fixture.logic.admit(1, .nop);
    try testing.expect(fresh == .ok);
}

test "each session is captured exactly once in order" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 4);
    try testing.expectEqual(@as(u32, 4), fixture.sets[1].order.len());

    try file.isolate(&fixture, 0, 1, 4);
    try testing.expect(fixture.logic.chainOf(1, 0) != null);

    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 4,
        .retry_time = 0x1111,
    } }, 3);
    try fixture.apply(0, .{ .capture_finish = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
    } }, 5);

    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[1].order.len());

    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 4), chain.position);
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u128, 5), chain.last_state);

    // The queue drains in the order list's order: the session ids were minted
    // in that order, and one command gives every blob the same due time.
    try testing.expectEqual(@as(usize, 4), fixture.sets[0].replay_queue.count());
    var want: u128 = 1;
    while (want <= 4) : (want += 1) {
        const blob = (try fixture.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(blob);
        try testing.expectEqual(
            @as(u64, 0x1111),
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );

        const sd = try file.blobSession(&fixture.ctrl, blob);
        defer file.freeSessionData(sd);
        try testing.expectEqual(want, sd.original_id);
    }
}

test "a capture never bumps retry_count even when delivery started" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    const first = fixture.sets[1].sessions.get(1).?;
    first.data.retry_count = 4;
    first.delivery_started = true;
    const second = fixture.sets[1].sessions.get(2).?;
    second.data.retry_count = 2;
    second.delivery_started = true;

    try file.isolate(&fixture, 0, 1, 2);
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = 0x88,
    } }, 3);

    try testing.expectEqual(@as(usize, 2), fixture.sets[0].replay_queue.count());
    while (try fixture.sets[0].replay_queue.pop()) |blob| {
        defer testing.allocator.free(blob);
        try testing.expectEqual(
            @as(u64, 0x88),
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );
        const sd = try file.blobSession(&fixture.ctrl, blob);
        defer file.freeSessionData(sd);
        const want: u32 = switch (sd.original_id) {
            1 => 4,
            2 => 2,
            else => return error.UnknownSession,
        };
        try testing.expectEqual(want, sd.retry_count);
    }
}

test "capture of a mixed order list takes every session" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 3);
    fixture.sets[1].sessions.get(1).?.state = .ExpectOp;
    fixture.sets[1].sessions.get(2).?.state = .ExpectConsensus;
    fixture.sets[1].sessions.get(3).?.state = .ExpectAcceptedFlush;

    try file.isolate(&fixture, 0, 1, 3);
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 3,
        .retry_time = 0x30,
    } }, 3);

    // The runtime state no longer decides the source: everything in the order
    // list is captured.
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 3), fixture.sets[0].replay_queue.count());
}

test "a live capture lands in the capturer's queue with the record's due time" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    try file.isolate(&fixture, 0, 1, 2);

    const due: u64 = 0x0000_00A1_0000_0002;
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = due,
    } }, 3);

    try testing.expectEqual(@as(usize, 2), fixture.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());

    var want: u128 = 1;
    while (want <= 2) : (want += 1) {
        const blob = (try fixture.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(blob);
        try testing.expectEqual(
            due,
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );
        const sd = try file.blobSession(&fixture.ctrl, blob);
        defer file.freeSessionData(sd);
        try testing.expectEqual(want, sd.original_id);
    }
}

test "an isolated host hands both halves of its slice to the capturer" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Three live sessions, one of them queued before the isolation: the slice
    // the capturer has to take is split between the order list and the queue.
    try file.seedSessions(&fixture, 1, 3);
    const queued = try file.queueBeforeIsolation(&fixture, 3, 0x33);
    try testing.expectEqual(@as(u32, 2), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());

    try file.isolate(&fixture, 0, 1, queued);

    // Half one: the live sessions leave the isolated host for the capturer's
    // queue, all at the record's due time.
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = 0x44,
    } }, 3);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 2), fixture.sets[0].replay_queue.count());

    // Half two: the queued blob moves byte for byte and keeps its own due time,
    // because a transfer is a move, not a re-encoding.
    const borrowed = (try fixture.sets[1].replay_queue.peek()).?;
    const before = try testing.allocator.dupe(u8, borrowed);
    defer testing.allocator.free(before);

    try fixture.apply(0, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
    } }, 5);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 3), fixture.sets[0].replay_queue.count());

    // Only now may the chain finish, and it does so with both halves accounted
    // for at the capturer.
    try fixture.apply(0, .{ .capture_finish = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 5,
    } }, 7);
    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u32, 3), chain.position);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());

    // The queued half is due first, so it drains first and still carries the
    // bytes it had before the isolation.
    const first = (try fixture.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(first);
    try testing.expectEqualSlices(u8, before, first);
    try testing.expectEqual(
        @as(u64, 0x33),
        std.mem.readInt(u64, first[replay_queue.RETRY_TIME_OFF..][0..8], .little),
    );

    var want: u128 = 1;
    while (want <= 2) : (want += 1) {
        const blob = (try fixture.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(blob);
        try testing.expectEqual(
            @as(u64, 0x44),
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );
        const sd = try file.blobSession(&fixture.ctrl, blob);
        defer file.freeSessionData(sd);
        try testing.expectEqual(want, sd.original_id);
    }
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());
}

test "a capture queues the head with the record's due time, not with now" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 1);
    try file.isolate(&fixture, 0, 1, 1);

    // Far below any real clock reading: a clock read would push it forward.
    const due: u64 = 1234;
    const before = resources.nowRealtimeNs();
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = due,
    } }, 3);
    const after = resources.nowRealtimeNs();

    try testing.expectEqual(@as(?u64, due), try fixture.sets[0].replay_queue.peekRetryTime());
    try testing.expect(before > due and after > due);
}

test "a captured session is gone from the sessions map and the order list" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 3);
    try file.isolate(&fixture, 0, 1, 3);

    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = 0x10,
    } }, 3);

    try testing.expectEqual(@as(usize, 1), fixture.sets[1].sessions.count());
    try testing.expect(fixture.sets[1].sessions.get(3) != null);
    try testing.expect(fixture.sets[1].sessions.get(1) == null);
    try testing.expectEqual(@as(u32, 1), fixture.sets[1].order.len());
    try testing.expectEqual(@as(?u128, 3), fixture.sets[1].order.front());
    try testing.expectEqual(@as(u32, 2), fixture.logic.chainOf(1, 0).?.position);
}

test "capture never grows the order list" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 3);
    try file.isolate(&fixture, 0, 1, 3);

    const capacity = fixture.sets[1].order.keys.len;
    const before = fixture.sets[1].order.len();
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = 0x10,
    } }, 3);

    try testing.expectEqual(before - 2, fixture.sets[1].order.len());
    try testing.expectEqual(capacity, fixture.sets[1].order.keys.len);
}

test "a capture batch drains in chronological order" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 3);
    try file.isolate(&fixture, 0, 1, 3);

    const due: u64 = 0x7777;
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 3,
        .retry_time = due,
    } }, 3);
    try testing.expectEqual(@as(usize, 3), fixture.sets[0].replay_queue.count());

    // One command gives every session the same due time; the queue breaks the
    // tie by session id, so the batch drains in the order list's order.
    var want: u128 = 1;
    while (want <= 3) : (want += 1) {
        const blob = (try fixture.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(blob);

        try testing.expectEqual(
            due,
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );

        const sd = try file.blobSession(&fixture.ctrl, blob);
        defer file.freeSessionData(sd);
        try testing.expectEqual(want, sd.original_id);
    }
}

test "a capture does not skip a session that was queued before the isolation" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    const queued = try file.queueBeforeIsolation(&fixture, 2, 0x33);
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());

    try file.isolate(&fixture, 0, 1, queued);
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);
    // The order list held only the live session; the queued one stays queued.
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());

    try fixture.apply(0, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
    } }, 5);

    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 2), fixture.sets[0].replay_queue.count());

    // The queued session is due first, so it drains first.
    const first = (try fixture.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(first);
    const second = (try fixture.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(second);

    const first_sd = try file.blobSession(&fixture.ctrl, first);
    defer file.freeSessionData(first_sd);
    const second_sd = try file.blobSession(&fixture.ctrl, second);
    defer file.freeSessionData(second_sd);
    try testing.expectEqual(@as(u128, 2), first_sd.original_id);
    try testing.expectEqual(@as(u128, 1), second_sd.original_id);
}

test "a compensated capture moves blobs without decoding them" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    const queued = try file.queueBeforeIsolation(&fixture, 2, 0x33);
    try file.isolate(&fixture, 0, 1, queued);

    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);

    const borrowed = (try fixture.sets[1].replay_queue.peek()).?;
    const before = try testing.allocator.dupe(u8, borrowed);
    defer testing.allocator.free(before);

    try fixture.apply(0, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
    } }, 5);

    const moved = (try fixture.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(moved);
    try testing.expectEqualSlices(u8, before, moved);
    try testing.expectEqual(@as(u32, 0), try replay_queue.retryCountOf(moved));
    try testing.expectEqualStrings("marker", try replay_queue.compensatorOf(moved));
}

test "a capture finish requires the isolated queue to be empty" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    const queued = try file.queueBeforeIsolation(&fixture, 2, 0x33);
    try file.isolate(&fixture, 0, 1, queued);

    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);

    const finish = file.ChainCommand{
        .kind = .capture_finish,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 0,
    };
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());
    try file.expectVerdict(.rejected_you_are_late, fixture.logic.voteCapture(2, 1, finish));
    try testing.expectError(error.CorruptInput, fixture.logic.applyChainCommand(0, 5, finish, true));

    try fixture.apply(0, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
    } }, 5);
    try file.expectVerdict(.confirmed, fixture.logic.voteCapture(2, 1, .{
        .kind = .capture_finish,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 5,
        .n = 0,
    }));
}

test "two replicas capture one terminal slice into byte-equal queues" {
    var first: file.ClusterFixture = undefined;
    try first.init();
    defer first.deinit();

    var second: file.ClusterFixture = undefined;
    try second.init();
    defer second.deinit();

    try file.seedSessions(&first, 1, 2);
    try file.seedSessions(&second, 1, 2);
    try file.isolate(&first, 0, 1, 2);
    try file.isolate(&second, 0, 1, 2);

    const record = file.LogOp{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 2,
        .retry_time = 0x5151,
    } };
    try first.apply(0, record, 3);
    try second.apply(0, record, 3);

    try testing.expectEqual(@as(usize, 2), first.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 2), second.sets[0].replay_queue.count());

    while (try first.sets[0].replay_queue.pop()) |a| {
        defer testing.allocator.free(a);
        const b = (try second.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, a, b);
    }
    try testing.expectEqual(@as(usize, 0), second.sets[0].replay_queue.count());
}

test "competing capture commands do not make two quorums" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    try file.isolate(&fixture, 0, 1, 2);

    const first = file.ChainCommand{
        .kind = .capture,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
    };
    const second = first;

    // The first command is pending on its author's log; the second one, cast
    // elsewhere, sees it and refuses the same position.
    try fixture.place(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3, .none);
    try file.expectVerdict(.rejected_you_are_late, fixture.logic.voteCapture(2, 1, second));
    try file.expectVerdict(.confirmed, fixture.logic.voteCapture(0, 3, first));

    // A rejected competitor no longer counts.
    fixture.logic.logs[0].statusAt(3).status = .rejected;
    try file.expectVerdict(.confirmed, fixture.logic.voteCapture(2, 1, second));
}

test "a rejected command does not move the position" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    try file.isolate(&fixture, 0, 1, 2);

    try fixture.place(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3, .rejected);
    try fixture.place(0, .nop, 4, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(u32, 0), fixture.logic.chainOf(1, 0).?.position);
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());

    // The next command may reference the rejected record's slice: it sits at
    // the same position as its predecessor.
    const next = file.ChainCommand{
        .kind = .capture,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 2,
    };
    try file.expectVerdict(.confirmed, fixture.logic.voteCapture(2, 1, next));

    try fixture.apply(2, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 2,
        .retry_time = 0x22,
    } }, 1);

    try testing.expectEqual(@as(u32, 2), fixture.logic.chainOf(1, 0).?.position);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(usize, 2), fixture.sets[2].replay_queue.count());
}

test "a rejected capture leaves the queue untouched" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    try file.isolate(&fixture, 0, 1, 2);

    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());

    try fixture.place(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
        .retry_time = 0x22,
    } }, 5, .rejected);
    try fixture.place(0, .nop, 6, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(?u128, 2), fixture.sets[1].order.front());
    try testing.expectEqual(@as(u32, 1), chain.position);

    // The rejected record is an admissible point at the same position.
    try testing.expectEqual(@as(usize, 1), chain.parked.items.len);
    try testing.expectEqual(@as(u8, 0), chain.parked.items[0].host);
    try testing.expectEqual(@as(u128, 5), chain.parked.items[0].slice);
}

test "a rejected capture applied after the chain moved does not stall its log" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    try file.isolate(&fixture, 0, 1, 2);

    // Two commands with the same point. Host 2's copy wins and moves the
    // chain; host 0's copy is rejected and applies later.
    try fixture.apply(2, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 5);
    try testing.expectEqual(@as(u32, 1), fixture.logic.chainOf(1, 0).?.position);

    try fixture.place(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3, .rejected);
    try fixture.place(0, .nop, 4, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    // The rejected record applied instead of blocking on a stale point, and
    // it is no longer an admissible point.
    try testing.expectEqual(@as(u64, 4), fixture.logic.logs[0].applied_head);
    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 1), chain.position);
    try testing.expectEqual(@as(usize, 0), chain.parked.items.len);
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());

    // A follow-up that still references the stale point is refused.
    const stale = file.ChainCommand{
        .kind = .capture,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 3,
        .n = 1,
    };
    try file.expectVerdict(.rejected_you_are_late, fixture.logic.voteCapture(2, 1, stale));
}

test "capture finish is idempotent" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 1);
    try file.isolate(&fixture, 0, 1, 1);
    try fixture.apply(0, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3);

    try fixture.apply(0, .{ .capture_finish = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 3,
    } }, 5);

    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u32, 1), chain.position);

    // A repeat that points at the first finish changes nothing.
    try fixture.logic.applyChainCommand(0, 7, .{
        .kind = .capture_finish,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = 5,
        .n = 0,
    }, true);
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u32, 1), chain.position);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
}

test "compensation mints the new id at apply, not at proposal" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const created = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "hello" },
    });
    fixture.logic.commitMutation(created.slice(), 0, 0);

    const original_id = fixture.set.state;
    const queued = try fixture.logic.onMutation(0, .{
        .repeat = .{ .session_id = original_id, .retry_time = 0, .attempted = false },
    });
    fixture.logic.commitMutation(queued.slice(), 0, 0);

    try testing.expectEqual(@as(usize, 0), fixture.set.sessions.count());
    try testing.expectEqual(@as(usize, 1), fixture.set.replay_queue.count());

    const head = file.DueHead{
        .compensator_id = 1,
        .session_id = original_id,
        .now_ns = resources.nowRealtimeNs(),
    };
    const seq = (try fixture.logic.onWheelTicker(0, head, .suitable)).?;
    const plan = seq.items[seq.len - 1];
    try testing.expectEqual(state.LogOpTag.compensate, plan.kind);
    try testing.expectEqual(@as(usize, 1), fixture.set.replay_queue.count());
    try testing.expect(fixture.set.sessions.get(plan.slice) == null);

    fixture.logic.commitMutation(seq.slice(), 0, 0);

    const session = fixture.set.sessions.get(plan.slice) orelse return error.MissingSession;
    try testing.expectEqual(original_id, session.data.original_id);
    try testing.expectEqual(@as(usize, 0), fixture.set.replay_queue.count());
}

test "compensation resumes on the wheel ticker" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const created = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "hello" },
    });
    fixture.logic.commitMutation(created.slice(), 0, 0);
    const original_id = fixture.set.state;
    const queued = try fixture.logic.onMutation(0, .{
        .repeat = .{ .session_id = original_id, .retry_time = 0, .attempted = false },
    });
    fixture.logic.commitMutation(queued.slice(), 0, 0);

    // A full ring defers the proposal; the queue keeps the blob.
    const log = &fixture.logic.logs[0];
    const head = file.DueHead{
        .compensator_id = 1,
        .session_id = original_id,
        .now_ns = resources.nowRealtimeNs(),
    };
    while (log.canAccept()) _ = log.pushSlot(0);
    try testing.expectError(error.Backpressured, fixture.logic.onWheelTicker(0, head, .suitable));
    try testing.expectEqual(@as(usize, 1), fixture.set.replay_queue.count());

    while (log.status.len() > 0) {
        log.status.head += 1;
        _ = log.ring.popFront();
    }
    try testing.expect(log.canAccept());

    const seq = (try fixture.logic.onWheelTicker(0, head, .suitable)).?;
    const plan = seq.items[seq.len - 1];
    try testing.expectEqual(state.LogOpTag.compensate, plan.kind);
    try testing.expectEqual(@as(usize, 1), fixture.set.replay_queue.count());
}

test "a free address delays the head by the compensator interval" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try file.devCreate(&fixture, "x");
    try file.devApply(&fixture, .{ .repeat = .{ .session_id = id, .retry_time = 1, .attempted = false } });

    const now = resources.nowRealtimeNs();
    const head = file.DueHead{ .compensator_id = 1, .session_id = id, .now_ns = now };
    const seq = (try fixture.logic.onWheelTicker(0, head, .{ .free_addr = 2 })).?;

    try testing.expectEqual(@as(u8, 1), seq.len);
    try testing.expectEqual(state.LogOpTag.delay, seq.items[0].kind);

    fixture.logic.commitMutation(seq.slice(), 0, 0);

    const due = (try fixture.set.replay_queue.peekRetryTime()).?;
    const delay: u64 = @intCast(fixture.ctrl.cfg.compensator_delay.value());
    try testing.expectEqual(now + delay, due);
}

test "the ticker delays the head when the name has no free address" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try file.devCreate(&fixture, "x");
    try file.devApply(&fixture, .{ .repeat = .{ .session_id = id, .retry_time = 1, .attempted = false } });

    const now = resources.nowRealtimeNs();
    const head = file.DueHead{ .compensator_id = 1, .session_id = id, .now_ns = now };
    const seq = (try fixture.logic.onWheelTicker(0, head, .unavailable)).?;

    try testing.expectEqual(@as(u8, 1), seq.len);
    try testing.expectEqual(state.LogOpTag.delay, seq.items[0].kind);

    fixture.logic.commitMutation(seq.slice(), 0, 0);

    const due = (try fixture.set.replay_queue.peekRetryTime()).?;
    const delay: u64 = @intCast(fixture.ctrl.cfg.compensation_delay.value());
    try testing.expectEqual(now + delay, due);
}

test "backpressure leaves the queue and the head untouched and asks for nothing" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try file.devCreate(&fixture, "x");
    try file.devApply(&fixture, .{ .repeat = .{ .session_id = id, .retry_time = 1, .attempted = false } });
    const before = try testing.allocator.dupe(u8, (try fixture.set.replay_queue.peek()).?);
    defer testing.allocator.free(before);

    const log = &fixture.logic.logs[0];
    while (log.canAccept()) _ = log.pushSlot(0);

    const head = file.DueHead{
        .compensator_id = 1,
        .session_id = id,
        .now_ns = resources.nowRealtimeNs(),
    };
    try testing.expectError(error.Backpressured, fixture.logic.onWheelTicker(0, head, .{ .free_addr = 0 }));

    try testing.expectEqual(@as(usize, 1), fixture.set.replay_queue.count());
    try testing.expectEqual(@as(?u64, 1), try fixture.set.replay_queue.peekRetryTime());
    try testing.expectEqualSlices(u8, before, (try fixture.set.replay_queue.peek()).?);
}

test "the ticker plans at most one record per pass" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const first = try file.devCreate(&fixture, "a");
    const second = try file.devCreate(&fixture, "b");
    try file.devApply(&fixture, .{ .repeat = .{ .session_id = first, .retry_time = 1, .attempted = false } });
    try file.devApply(&fixture, .{ .repeat = .{ .session_id = second, .retry_time = 1, .attempted = false } });
    try testing.expectEqual(@as(usize, 2), fixture.set.replay_queue.count());

    const head = file.DueHead{
        .compensator_id = 1,
        .session_id = first,
        .now_ns = resources.nowRealtimeNs(),
    };
    const seq = (try fixture.logic.onWheelTicker(0, head, .suitable)).?;
    try testing.expectEqual(@as(u8, 1), seq.len);
    try testing.expectEqual(state.LogOpTag.compensate, seq.items[0].kind);
}

test "a second pass before the record applies plans nothing" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 0, 1);
    try fixture.apply(0, .{ .repeat = .{ .session_id = 1, .retry_time = 1, .attempted = false } }, 3);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());

    const head = file.DueHead{
        .compensator_id = 1,
        .session_id = 1,
        .now_ns = resources.nowRealtimeNs(),
    };
    const seq = (try fixture.logic.onWheelTicker(0, head, .suitable)).?;
    try testing.expectEqual(state.LogOpTag.compensate, seq.items[0].kind);

    // One link took the delivery task, so the record is on the log and its
    // verdict is still open: the guard blocks another plan.
    fixture.logic.commitMutation(seq.slice(), 1, 0);
    try testing.expect(fixture.logic.tickerGuarded(0, 1));
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
}

test "a decided record lets the ticker plan again" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 0, 1);
    try fixture.apply(0, .{ .repeat = .{ .session_id = 1, .retry_time = 1, .attempted = false } }, 3);

    const head = file.DueHead{
        .compensator_id = 1,
        .session_id = 1,
        .now_ns = resources.nowRealtimeNs(),
    };
    const seq = (try fixture.logic.onWheelTicker(0, head, .suitable)).?;
    const position = seq.items[0].position;
    fixture.logic.commitMutation(seq.slice(), 1, 0);

    // The verdict arrives and the record applies as a rejected no-op, so the
    // head did not move and the ticker may consider it again.
    const log = &fixture.logic.logs[0];
    log.statusAt(position).decide(.rejected);
    log.noteDecided(position);
    try fixture.place(0, .nop, seq.items[0].slice + 1, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expect(!fixture.logic.tickerGuarded(0, 1));
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
    const again = (try fixture.logic.onWheelTicker(0, head, .suitable)).?;
    try testing.expectEqual(state.LogOpTag.compensate, again.items[again.len - 1].kind);
}

test "an applied delay wakes the ticker without waiting for the tick" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 0, 1);
    try fixture.apply(0, .{ .repeat = .{ .session_id = 1, .retry_time = 1, .attempted = false } }, 3);

    const head = file.DueHead{
        .compensator_id = 1,
        .session_id = 1,
        .now_ns = resources.nowRealtimeNs(),
    };
    const seq = (try fixture.logic.onWheelTicker(0, head, .unavailable)).?;
    const position = seq.items[0].position;
    try testing.expectEqual(state.LogOpTag.delay, seq.items[0].kind);
    fixture.logic.commitMutation(seq.slice(), 1, 0);

    const log = &fixture.logic.logs[0];
    log.statusAt(position).decide(.committed);
    log.noteDecided(position);
    try fixture.place(0, .nop, seq.items[0].slice + 1, .committed);
    _ = try fixture.logic.onBatchEnd(0);

    // The applied record released the guard and moved the head's due time.
    try testing.expect(!fixture.logic.tickerGuarded(0, 1));
    try testing.expect((try fixture.sets[0].replay_queue.peekRetryTime()).? > resources.nowRealtimeNs());
}

test "a head without a known compensator is closed" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var payload = [_]u8{ 1, 'x' };
    const sd = state.SessionData{
        .original_id = 77,
        .compensator = "ghost",
        .retry_count = 0,
        .data = .{ .backing = &payload, .len = payload.len },
    };
    const bytes = try fixture.ctrl.encodeSessionData(&sd);
    defer testing.allocator.free(bytes);
    const blob = try fixture.ctrl.makeReplayBlob(1, 77, bytes);
    defer testing.allocator.free(blob);
    try fixture.set.replay_queue.push(blob);

    const head = file.DueHead{
        .compensator_id = 0,
        .session_id = 77,
        .now_ns = resources.nowRealtimeNs(),
    };
    const seq = (try fixture.logic.onWheelTicker(0, head, .suitable)).?;
    const plan = seq.items[seq.len - 1];
    try testing.expectEqual(state.LogOpTag.close, plan.kind);

    var r = binary.Reader.init(plan.body);
    const decoded = try file.decodeLogBody(&r, &.{});
    switch (decoded.op) {
        .close => |record| try testing.expectEqual(@as(u128, 77), record.session_id),
        else => return error.CorruptInput,
    }

    fixture.logic.commitMutation(seq.slice(), 0, 0);
    try testing.expectEqual(@as(usize, 0), fixture.set.replay_queue.count());
}

test "a missing compensator closes whatever the connection state" {
    const conns = [_]file.WheelConn{ .suitable, .{ .free_addr = 4 }, .unavailable };
    for (conns) |conn| {
        var fixture: file.Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();

        const head = file.DueHead{
            .compensator_id = 0,
            .session_id = 77,
            .now_ns = resources.nowRealtimeNs(),
        };
        const seq = (try fixture.logic.onWheelTicker(0, head, conn)).?;
        try testing.expectEqual(state.LogOpTag.close, seq.items[0].kind);
    }
}

test "repeat queues with the record's due time, not with now" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try file.devCreate(&fixture, "x");
    const due: u64 = 987_654;
    try file.devApply(&fixture, .{ .repeat = .{ .session_id = id, .retry_time = due, .attempted = false } });

    try testing.expectEqual(@as(usize, 0), fixture.set.sessions.count());
    try testing.expectEqual(@as(?u64, due), try fixture.set.replay_queue.peekRetryTime());
    try testing.expectEqual(@as(?u128, id), try fixture.set.replay_queue.peekSessionId());
}

test "repeat bumps retry_count only when the record says so" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const quiet = try file.devCreate(&fixture, "a");
    const loud = try file.devCreate(&fixture, "b");
    fixture.set.sessions.get(quiet).?.data.retry_count = 4;
    fixture.set.sessions.get(loud).?.data.retry_count = 4;

    try file.devApply(&fixture, .{ .repeat = .{ .session_id = quiet, .retry_time = 10, .attempted = false } });
    try file.devApply(&fixture, .{ .repeat = .{ .session_id = loud, .retry_time = 20, .attempted = true } });

    try testing.expectEqual(@as(usize, 2), fixture.set.replay_queue.count());

    const first = (try fixture.set.replay_queue.pop()).?;
    defer testing.allocator.free(first);
    try testing.expectEqual(@as(u128, quiet), std.mem.readInt(u128, first[8..][0..16], .little));
    try testing.expectEqual(@as(u32, 4), try replay_queue.retryCountOf(first));

    const second = (try fixture.set.replay_queue.pop()).?;
    defer testing.allocator.free(second);
    try testing.expectEqual(@as(u128, loud), std.mem.readInt(u128, second[8..][0..16], .little));
    try testing.expectEqual(@as(u32, 5), try replay_queue.retryCountOf(second));
}

test "delay moves the head without touching the session data" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try file.devCreate(&fixture, "keep");
    fixture.set.sessions.get(id).?.data.retry_count = 3;
    try file.devApply(&fixture, .{ .repeat = .{ .session_id = id, .retry_time = 10, .attempted = false } });

    const before = try testing.allocator.dupe(u8, (try fixture.set.replay_queue.peek()).?);
    defer testing.allocator.free(before);

    try file.devApply(&fixture, .{ .delay = .{ .retry_time = 50 } });

    const after = (try fixture.set.replay_queue.peek()).?;
    try testing.expectEqual(@as(?u64, 50), try fixture.set.replay_queue.peekRetryTime());
    try testing.expectEqualSlices(u8, before[8..], after[8..]);
    // `retry_count` survives: a delay is not an attempt.
    try testing.expectEqual(@as(u32, 3), try replay_queue.retryCountOf(after));
    try testing.expectEqualStrings("marker", try replay_queue.compensatorOf(after));
}

test "retry_count survives delay" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const id = try file.devCreate(&fixture, "x");
    fixture.set.sessions.get(id).?.data.retry_count = 6;
    try file.devApply(&fixture, .{ .repeat = .{ .session_id = id, .retry_time = 10, .attempted = false } });
    try file.devApply(&fixture, .{ .delay = .{ .retry_time = 99 } });

    const head = (try fixture.set.replay_queue.peek()).?;
    try testing.expectEqual(@as(u32, 6), try replay_queue.retryCountOf(head));
    const sd = try file.blobSession(&fixture.ctrl, head);
    defer file.freeSessionData(sd);
    try testing.expectEqual(@as(u32, 6), sd.retry_count);
}

test "delay on an empty queue is a no-op" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.logic.applyDelay(0, 1, .{ .retry_time = 5 });
    try testing.expectEqual(@as(usize, 0), fixture.set.replay_queue.count());
    try testing.expectEqual(@as(u128, 1), fixture.set.state);
}

test "two replicas apply one delay and keep the same order" {
    var first: file.Fixture = undefined;
    try first.init();
    defer first.deinit();

    var second: file.Fixture = undefined;
    try second.init();
    defer second.deinit();

    for ([_]*file.Fixture{ &first, &second }) |fixture| {
        const a = try file.devCreate(fixture, "a");
        const b = try file.devCreate(fixture, "b");
        try file.devApply(fixture, .{ .repeat = .{ .session_id = a, .retry_time = 100, .attempted = false } });
        try file.devApply(fixture, .{ .repeat = .{ .session_id = b, .retry_time = 200, .attempted = false } });
        // The earlier blob moves behind the later one on both replicas.
        try file.devApply(fixture, .{ .delay = .{ .retry_time = 300 } });
    }

    // `b` (due 200) now precedes the delayed `a` (due 300), identically on
    // both replicas, byte for byte.
    const expected = [_]struct { id: u128, due: u64 }{
        .{ .id = 2, .due = 200 },
        .{ .id = 1, .due = 300 },
    };
    for (expected) |want| {
        const a = (try first.set.replay_queue.pop()).?;
        defer testing.allocator.free(a);
        const b = (try second.set.replay_queue.pop()).?;
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, a, b);
        try testing.expectEqual(want.id, std.mem.readInt(u128, a[8..][0..16], .little));
        try testing.expectEqual(want.due, std.mem.readInt(u64, a[0..8], .little));
    }
    try testing.expectEqual(@as(usize, 0), first.set.replay_queue.count());
    try testing.expectEqual(@as(usize, 0), second.set.replay_queue.count());
}

test "the log body rejects a zero capture count" {
    var encode_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var w = binary.Writer.init(&encode_buf);
    try testing.expectError(error.ZeroCount, file.encodeLogBody(&w, .{
        .capture = .{ .lost_host_id = 0, .host_id = 1, .host_state_id = 2, .n = 0, .retry_time = 0 },
    }, null));
    try testing.expectError(error.ZeroCount, file.encodeLogBody(&w, .{
        .capture_compensate = .{ .lost_host_id = 0, .host_id = 1, .host_state_id = 2, .n = 0 },
    }, null));

    var bytes: [1 + 1 + 1 + 1 + 16 + 4]u8 = undefined;
    var bw = binary.Writer.init(&bytes);
    try bw.putScalar(@backingInt(state.LogOpTag.capture));
    try bw.putUvarint(22);
    try bw.putScalar(@as(u8, 0));
    try bw.putScalar(@as(u8, 1));
    try bw.putU128(2);
    try bw.putScalar(@as(u32, 0));

    var r = binary.Reader.init(bytes[0..bw.pos]);
    try testing.expectError(error.ZeroCount, file.decodeLogBody(&r, &.{}));
}

test "a cold start equals continuous operation" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const ops = [_]file.LogOp{
        .{ .create = .{ .compensator = "marker", .payload = "alpha" } },
        .{ .append = .{ .session_id = 1, .payload = "!" } },
        .{ .create = .{ .compensator = "marker", .payload = "beta" } },
        .{ .overwrite = .{ .session_id = 1, .payload = "gamma" } },
        .{ .repeat = .{ .session_id = 3, .retry_time = 5, .attempted = false } },
    };

    // The continuous path applies every op directly.
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, ops[i]);
        fixture.logic.commitMutation(seq.slice(), 0, 0);
    }

    var dump: std.ArrayList(u8) = .empty;
    defer dump.deinit(testing.allocator);
    try fixture.ctrl.dumpIndexState(&fixture.set, &.{}, &dump);

    var loaded = try fixture.ctrl.loadIndexState(dump.items);
    defer fixture.ctrl.deinitLoadedIndex(&loaded);
    // The state is runtime-only: the snapshot's file name carries it.
    loaded.st.state = fixture.set.state;
    try testing.expectEqual(@as(u128, 2), loaded.st.state);
    try testing.expectEqual(@as(u128, 2), loaded.st.applied[0]);

    var bodies: [3][cluster_transport.FRAME_CAP]u8 = undefined;
    var records: [3]file.RecoveryRecord = undefined;
    i = 0;
    while (i < 3) : (i += 1) {
        records[i] = try file.recoveryRecord(ops[2 + i], 3 + i, null, &bodies[i]);
    }

    var cold = try fixture.ctrl.initConsensus(1, fixture.cfg.ring_ops_exponent);
    defer fixture.ctrl.deinitConsensus(&cold);
    var cold_ptrs = [1]*state.IndexState{&loaded.st};
    var cold_logic = file.IndexLogic.init(&fixture.ctrl, &cold, &cold_ptrs, 0);
    try cold_logic.recover(&[_]file.RecoveryTail{.{ .host = 0, .records = &records }});

    // The continuous side catches up on the same records.
    i = 2;
    while (i < ops.len) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, ops[i]);
        fixture.logic.commitMutation(seq.slice(), 0, 0);
    }

    try file.expectSameState(&fixture.ctrl, &fixture.set, &loaded.st);
    try testing.expectEqual(fixture.set.state, loaded.st.state);
    try testing.expectEqual(fixture.set.sessions.count(), loaded.st.sessions.count());
    try testing.expectEqual(fixture.set.replay_queue.count(), loaded.st.replay_queue.count());
}

test "a foreign log tail replay skips slices at or below applied" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var frontier = [_]u128{ 42, 42, 42 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 42, &frontier);

    const host: u8 = 1;
    fixture.sets[host].state = 20;
    fixture.sets[host].applied[host] = 20;

    var body_create: [cluster_transport.FRAME_CAP]u8 = undefined;
    var body_nop: [cluster_transport.FRAME_CAP]u8 = undefined;
    const records = [_]file.RecoveryRecord{
        try file.recoveryRecord(.{ .create = .{ .compensator = "marker", .payload = "late" } }, 20, null, &body_create),
        try file.recoveryRecord(.nop, 21, null, &body_nop),
    };

    try fixture.logic.recover(&[_]file.RecoveryTail{.{ .host = host, .records = &records }});

    // The create at the applied slice was skipped; the nop applied and moved
    // the horizon.
    try testing.expect(fixture.sets[host].sessions.get(20) == null);
    try testing.expectEqual(@as(u128, 21), fixture.sets[host].applied[host]);
    try testing.expectEqual(@as(u128, 20), fixture.sets[host].state);
}

test "truncation never cuts an undecided isolation" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var frontier = [_]u128{ 200, 200, 200 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 200, &frontier);

    fixture.sets[2].state = 10;
    _ = try fixture.ctrl.applyIndexOp(&fixture.sets[2], .{ .create = .{ .compensator = "marker", .payload = "kept" } });

    var bodies: [16][cluster_transport.FRAME_CAP]u8 = undefined;
    var records: [16]file.RecoveryRecord = undefined;
    const committed = [_]u8{1};
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        const slice: u128 = 100 + i;
        const op: file.LogOp = if (i == 0)
            .{ .isolate = .{ .host_id = 2, .lost_host_state_id = 10 } }
        else if (i == 15)
            .{ .isolate = .{ .host_id = 2, .lost_host_state_id = 10 } }
        else
            .nop;

        const envelope: ?file.Envelope = if (i == 0) .{
            .start_state_idx = slice,
            .no_of_decisions = 1,
            .decisions = &committed,
        } else null;

        records[i] = try file.recoveryRecord(op, slice, envelope, &bodies[i]);
    }

    try fixture.logic.recover(&[_]file.RecoveryTail{.{ .host = 0, .records = &records }});

    // The ring window keeps the newest 14 records: the committed isolation
    // in the cut prefix never applied, and the kept undecided one resolved to
    // `rejected`.
    try testing.expectEqual(@as(u128, 0), fixture.sets[2].terminal);
    try testing.expectEqual(@as(u32, 0), state.epochOf(fixture.sets[2].state));
    try testing.expect(fixture.sets[2].sessions.get(10) != null);
}

test "chain history survives until capture finish and the horizons" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const key = state.ChainKey{ .lost_host = 1, .epoch = 2 };
    const got = try fixture.logic.logs[0].chains.getOrPut(key);
    got.value_ptr.* = .{
        .terminal = 10,
        .last_host = 0,
        .last_state = 20,
    };

    var low = [_]u128{ 19, 19, 19 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 19, &low);

    fixture.logic.collectChains();
    try testing.expect(fixture.logic.logs[0].chains.getPtr(key) != null);

    fixture.logic.logs[0].chains.getPtr(key).?.finished = true;
    fixture.logic.collectChains();
    try testing.expect(fixture.logic.logs[0].chains.getPtr(key) != null);

    var high = [_]u128{ 21, 21, 21 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 21, &high);

    fixture.logic.collectChains();
    try testing.expect(fixture.logic.logs[0].chains.getPtr(key) == null);
}

test "a dead log's component is its terminal slice" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Every base still names the dead log's old slice: component one.
    var frontier = [_]u128{ 100, 100, 1 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 200, &frontier);

    try testing.expectEqual(@as(u128, 1), fixture.logic.horizon());

    // Host two was isolated at slice forty and its data set rose an epoch.
    fixture.sets[2].terminal = 40;
    fixture.sets[2].state = state.atEpochStart(
        fixture.sets[2].state,
        state.epochOf(fixture.sets[2].state) + 1,
    );

    // No slice above forty exists on that log, so the stale components in the
    // other frontiers stop pinning the watermark.
    try testing.expectEqual(@as(u128, 40), fixture.logic.horizon());

    // Chain history past that slice releases even though the bases still name
    // the old components.
    const key = state.ChainKey{ .lost_host = 2, .epoch = 0 };
    const got = try fixture.logic.logs[0].chains.getOrPut(key);
    got.value_ptr.* = .{
        .terminal = 40,
        .last_host = 0,
        .last_state = 39,
        .finished = true,
        .parked = .empty,
    };
    fixture.logic.collectChains();
    try testing.expect(fixture.logic.logs[0].chains.getPtr(key) == null);
}

test "recovery ignores a dead log's stale horizon component" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var frontier = [_]u128{ 100, 100, 1 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 200, &frontier);

    fixture.sets[2].terminal = 40;
    fixture.sets[2].state = state.atEpochStart(
        fixture.sets[2].state,
        state.epochOf(fixture.sets[2].state) + 1,
    );

    const committed = [_]u8{1};
    var body_create: [cluster_transport.FRAME_CAP]u8 = undefined;
    var body_nop: [cluster_transport.FRAME_CAP]u8 = undefined;
    const records = [_]file.RecoveryRecord{
        try file.recoveryRecord(
            .{ .create = .{ .compensator = "marker", .payload = "kept" } },
            20,
            .{ .start_state_idx = 20, .no_of_decisions = 1, .decisions = &committed },
            &body_create,
        ),
        try file.recoveryRecord(.nop, 21, null, &body_nop),
    };

    try fixture.logic.recover(&[_]file.RecoveryTail{.{ .host = 0, .records = &records }});

    // Slice twenty sits above the stale component one but below the dead
    // log's terminal slice, so the create applies.
    try testing.expect(fixture.sets[0].sessions.get(20) != null);
    try testing.expectEqual(@as(u128, 21), fixture.sets[0].applied[0]);
}

test "counters are emitted to the log" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const explicit = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "explicit" },
    });
    fixture.logic.commitMutation(explicit.slice(), 2, 0);
    fixture.logic.onDecision(0, 1, .{
        .state_id = explicit.items[0].slice,
        .decision = .rejected_you_are_late,
    });

    const lost = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "lost" },
    });
    fixture.logic.commitMutation(lost.slice(), 2, 0);
    fixture.logic.onLostTask(0, lost.items[0].position, 1);
    fixture.logic.onLostTask(0, lost.items[0].position, 2);

    var log = file.CounterLog{};
    fixture.logic.logCounters(&log);

    try testing.expectEqual(@as(usize, file.CLUSTER_HOSTS), log.records);
    try testing.expectEqual(@as(u64, 2), log.awaiting);
    try testing.expectEqual(@as(u64, 1), log.explicit);
    try testing.expectEqual(@as(u64, 1), log.loss);
}

test "a link death in flight rejects by delivery loss" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(seq.slice(), 2, 0);

    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).positions_awaiting_quorum);

    fixture.logic.onSendDone(0, 1);
    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[0].statusAt(1).status);

    fixture.logic.onLostTask(0, 1, 1);
    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[0].statusAt(1).status);

    fixture.logic.onLostTask(0, 1, 2);
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(1).status);

    const counters = fixture.logic.counters(0);
    try testing.expectEqual(@as(u64, 1), counters.rejected_by_delivery_loss);
    try testing.expectEqual(@as(u64, 0), counters.rejected_by_explicit_vote);

    fixture.logic.onLostTask(0, 1, 2);
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).rejected_by_delivery_loss);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
}

test "a slow quorum holds the applied head" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const create = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(create.slice(), 2, 0);
    const nop = try fixture.logic.onMutation(0, .nop);
    fixture.logic.commitMutation(nop.slice(), 0, 0);

    try testing.expect((try fixture.logic.onBatchEnd(0)) == null);
    try testing.expectEqual(@as(u64, 0), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).positions_awaiting_quorum);

    fixture.logic.onDecision(0, 1, .{
        .state_id = create.items[0].slice,
        .decision = .confirmed,
    });
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(usize, 1), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(u64, 2), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(1).status);
}

test "duplicate and reordered decisions converge" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var slices: [3]u128 = undefined;
    var i: usize = 0;
    while (i < slices.len) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, .{
            .create = .{ .compensator = "marker", .payload = "x" },
        });
        fixture.logic.commitMutation(seq.slice(), 2, 0);
        slices[i] = seq.items[0].slice;
    }
    const nop = try fixture.logic.onMutation(0, .nop);
    fixture.logic.commitMutation(nop.slice(), 0, 0);

    fixture.logic.onDecision(0, 1, .{ .state_id = slices[2], .decision = .confirmed });
    fixture.logic.onDecision(0, 1, .{ .state_id = slices[0], .decision = .confirmed });
    fixture.logic.onDecision(0, 1, .{ .state_id = slices[0], .decision = .confirmed });
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(u64, 0), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());

    fixture.logic.onDecision(0, 1, .{ .state_id = slices[1], .decision = .confirmed });
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expectEqual(@as(usize, 3), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(u64, 4), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(u16, 1), fixture.logic.logs[0].statusAt(1).votes());
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_explicit_vote);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_delivery_loss);
}

test "a full ring refuses before writing and keeps the accepted positions" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];
    const accepted: u64 = log.status.window() - 1;
    var i: u64 = 0;
    while (i < accepted) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, .{
            .create = .{ .compensator = "marker", .payload = "x" },
        });
        fixture.logic.commitMutation(seq.slice(), 2, 0);
    }

    const tail_before = log.status.tail;
    const free_before = fixture.consensus.free_len;
    try testing.expectEqual(accepted, log.counters.positions_awaiting_quorum);

    try testing.expectError(error.Backpressured, fixture.logic.onMutation(0, .nop));
    try testing.expectEqual(tail_before, log.status.tail);
    try testing.expectEqual(free_before, fixture.consensus.free_len);

    var pos: u64 = 1;
    while (pos <= accepted) : (pos += 1) {
        try testing.expectEqual(state.OpStatus.none, log.statusAt(pos).status);
        fixture.logic.onDecision(0, 1, .{ .state_id = pos, .decision = .confirmed });
    }

    const carrier = (try fixture.logic.onBatchEnd(0)).?;
    try testing.expectEqual(state.LogOpTag.nop, carrier.kind);
    fixture.logic.commitMutation(&.{carrier}, 0, 0);
    try testing.expectEqual(@as(u64, 14), log.status.head);

    const next = try fixture.logic.onMutation(0, .nop);
    try testing.expectEqual(@as(u64, 16), next.items[0].position);
}

test "a host restart drops the old epoch's in-flight positions" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "old" },
    });
    fixture.logic.commitMutation(seq.slice(), 2, 0);

    fixture.logic.beginRestart(0);
    try testing.expectError(error.Backpressured, fixture.logic.admit(0, .{
        .create = .{ .compensator = "marker", .payload = "user" },
    }));

    fixture.logic.restartIsolateSucceeded();
    fixture.logic.restartFinalized();

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
    try testing.expectEqual(@as(u64, 1), log.counters.positions_awaiting_quorum);

    fixture.logic.onSendDone(0, 1);
    fixture.logic.onLostTask(0, 1, 1);
    fixture.logic.onDecision(0, 1, .{ .state_id = seq.items[0].slice, .decision = .confirmed });

    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), log.counters.rejected_by_delivery_loss);

    _ = try fixture.logic.admit(0, .{
        .create = .{ .compensator = "marker", .payload = "fresh" },
    });
    const fresh = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "fresh" },
    });
    fixture.logic.commitMutation(fresh.slice(), 2, 0);

    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(state.OpStatus.none, log.statusAt(1).status);
}

test "a base appears under a continuous stream" {
    var fixture: file.Fixture = undefined;
    try fixture.initWithBase(2);
    defer fixture.deinit();

    const first = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "a" },
    });
    try testing.expectEqual(@as(u8, 1), first.len);
    fixture.logic.commitMutation(first.slice(), 0, 0);

    const second = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "b" },
    });
    try testing.expectEqual(@as(u8, 2), second.len);
    try testing.expectEqual(state.LogOpTag.base, second.items[0].kind);
    try testing.expectEqual(@as(u128, 2), second.items[0].slice);
    try testing.expectEqual(@as(u64, 2), second.items[0].position);
    try testing.expectEqual(state.LogOpTag.create, second.items[1].kind);
    try testing.expectEqual(@as(u128, 3), second.items[1].slice);
    try testing.expectEqual(@as(u64, 3), second.items[1].position);

    fixture.logic.commitMutation(second.slice(), 0, 0);

    const base = fixture.logic.logs[0].base.?;
    try testing.expectEqual(@as(u128, 2), base.slice);
    try testing.expectEqual(@as(u128, 1), base.frontier[0]);
    try testing.expectEqual(@as(u128, 3), fixture.set.applied[0]);
    try testing.expectEqual(@as(usize, 2), fixture.set.sessions.count());
}

test "a cluster base applies without waiting for a quorum" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initWithBase(1);
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    try testing.expectEqual(@as(u8, 2), seq.len);
    try testing.expectEqual(state.LogOpTag.base, seq.items[0].kind);
    try testing.expectEqual(state.LogOpTag.create, seq.items[1].kind);
    fixture.logic.commitMutation(seq.slice(), 2, 0);

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(@as(u128, 1), log.base_seq);
    try testing.expect(log.base == null);

    _ = try fixture.logic.onBatchEnd(0);

    try testing.expect(log.base != null);
    try testing.expectEqual(@as(u128, 1), log.base.?.slice);
    try testing.expectEqual(@as(u128, 0), log.base.?.frontier[0]);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(u64, 1), log.applied_head);
}

test "the horizon is monotone" {
    var fixture: file.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];

    var high = [_]u128{9};
    try fixture.ctrl.installBase(log, 10, &high);
    try testing.expectEqual(@as(u128, 9), fixture.logic.horizon());

    var low = [_]u128{1};
    try fixture.ctrl.installBase(log, 5, &low);
    try testing.expectEqual(@as(u128, 9), fixture.logic.horizon());

    var higher = [_]u128{11};
    try fixture.ctrl.installBase(log, 20, &higher);
    try testing.expectEqual(@as(u128, 11), fixture.logic.horizon());
}

test "a base that would need the reserve is deferred" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initWithBase(2);
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];
    var slice: u128 = 1;
    while (slice <= 13) : (slice += 1) {
        try fixture.place(0, .nop, slice, .none);
    }

    const tail_before = log.status.tail;
    const free_before = fixture.consensus.free_len;
    try testing.expectEqual(@as(u64, 14), tail_before);

    try testing.expectError(error.Backpressured, fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    }));
    try testing.expectEqual(tail_before, log.status.tail);
    try testing.expectEqual(free_before, fixture.consensus.free_len);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
}

test "an explicit terminal verdict rejects the position" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(seq.slice(), 2, 0);

    fixture.logic.onDecision(0, 1, .{
        .state_id = seq.items[0].slice,
        .decision = .rejected_you_are_late,
    });
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).rejected_by_explicit_vote);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_delivery_loss);

    fixture.logic.onDecision(0, 2, .{
        .state_id = seq.items[0].slice,
        .decision = .confirmed,
    });
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u64, 1), fixture.logic.counters(0).rejected_by_explicit_vote);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
}

test "a non-terminal update keeps the task alive" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(seq.slice(), 2, 0);

    fixture.logic.onDecision(0, 1, .{
        .state_id = seq.items[0].slice,
        .decision = .rejected_update_yourself,
    });
    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_explicit_vote);

    fixture.logic.onDecision(0, 1, .{
        .state_id = seq.items[0].slice,
        .decision = .confirmed,
    });
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(1).status);
}

test "a placement below the quorum is counted as delivery loss" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const seq = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = "x" },
    });
    fixture.logic.commitMutation(seq.slice(), 0, 0);

    const counters = fixture.logic.counters(0);
    try testing.expectEqual(@as(u64, 0), counters.positions_awaiting_quorum);
    try testing.expectEqual(@as(u64, 1), counters.rejected_by_delivery_loss);
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(1).status);

    _ = try fixture.logic.onBatchEnd(0);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
}

test "an envelope applies its bits in slice order" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var slices: [4]u128 = undefined;
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, .{
            .create = .{ .compensator = "marker", .payload = "x" },
        });
        fixture.logic.commitMutation(seq.slice(), 2, 0);
        slices[i] = seq.items[0].slice;
    }
    const nop = try fixture.logic.onMutation(0, .nop);
    fixture.logic.commitMutation(nop.slice(), 0, 0);
    slices[3] = nop.items[0].slice;

    var bits = [_]u8{0b0000_1101};
    fixture.logic.onEnvelope(0, .{
        .start_state_idx = slices[0],
        .no_of_decisions = 4,
        .decisions = &bits,
    });
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(1).status);
    try testing.expectEqual(state.OpStatus.rejected, fixture.logic.logs[0].statusAt(2).status);
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(3).status);
    try testing.expectEqual(state.OpStatus.committed, fixture.logic.logs[0].statusAt(4).status);

    _ = try fixture.logic.onBatchEnd(0);
    try testing.expectEqual(@as(usize, 2), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(u64, 4), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_explicit_vote);
    try testing.expectEqual(@as(u64, 0), fixture.logic.counters(0).rejected_by_delivery_loss);
}

test "an envelope skips a covered prefix and applies later decisions" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];
    // Four positions: the first two are already decided and covered, as a
    // replica does after applying them independently before the carrier
    // envelope arrives.
    try fixture.place(0, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1, .committed);
    try fixture.place(0, .{ .create = .{ .compensator = "marker", .payload = "b" } }, 2, .committed);
    try fixture.place(0, .{ .create = .{ .compensator = "marker", .payload = "c" } }, 3, .none);
    try fixture.place(0, .nop, 4, .none);
    log.cover(2);
    try testing.expectEqual(@as(u64, 3), log.status.head);

    const bits = [_]u8{0b0000_1111};
    fixture.logic.onEnvelope(0, .{
        .start_state_idx = 1,
        .no_of_decisions = 4,
        .decisions = &bits,
    });
    try testing.expectEqual(state.OpStatus.committed, log.statusAt(3).status);
    try testing.expectEqual(state.OpStatus.committed, log.statusAt(4).status);
}

test "structured logging acceptance contract covers author chain commits" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 3);
    const queued = try file.queueBeforeIsolation(&fixture, 3, 0x33);
    var queued_buf: [40]u8 = undefined;
    const queued_text = try std.fmt.bufPrint(&queued_buf, "{d}", .{queued});
    fixture.logic.carrier = .{};

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    try file.isolate(&fixture, 0, 1, queued);
    const seq1 = (try fixture.logic.onChainTick(100)).?;
    try applyChainPlanStepped(&fixture, &seq1);
    const seq2 = (try fixture.logic.onChainTick(200)).?;
    try applyChainPlanStepped(&fixture, &seq2);
    const seq3 = (try fixture.logic.onChainTick(300)).?;
    try applyChainPlanStepped(&fixture, &seq3);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);

    var start_commit: usize = 0;
    var capture_commits: usize = 0;
    var compensate_commits: usize = 0;
    var finish_commit: usize = 0;
    var isolation_finish: usize = 0;
    for (events) |*event| {
        const name = event.eventName() orelse return error.MissingEventName;
        if (std.mem.eql(u8, name, "isolation_start")) {
            try expectCommonLifecycle(event, "isolation_start", 1, 0, "commit", "applied");
            try testing.expectEqualStrings(queued_text, event.text("cutoff") orelse return error.MissingCutoff);
            try testing.expectEqual(@as(u64, 0), event.number("point_host") orelse return error.MissingPointHost);
            try testing.expectEqualStrings("1", event.text("point_slice") orelse return error.MissingPointSlice);
            start_commit += 1;
        } else if (std.mem.eql(u8, name, "isolation_capture_step")) {
            try expectCommonLifecycle(event, "isolation_capture_step", 1, 0, "commit", "applied");
            const kind = event.text("kind") orelse return error.MissingKind;
            if (std.mem.eql(u8, kind, "capture")) {
                try testing.expectEqual(@as(u64, 2), event.number("n") orelse return error.MissingN);
                capture_commits += 1;
            } else if (std.mem.eql(u8, kind, "capture_compensate")) {
                try testing.expectEqual(@as(u64, 1), event.number("n") orelse return error.MissingN);
                compensate_commits += 1;
            } else return error.UnexpectedKind;
        } else if (std.mem.eql(u8, name, "isolation_capture_finish")) {
            try expectCommonLifecycle(event, "isolation_capture_finish", 1, 0, "commit", "applied");
            try testing.expectEqualStrings("capture_finish", event.text("kind") orelse return error.MissingKind);
            try testing.expectEqual(@as(u64, 0), event.number("n") orelse return error.MissingN);
            finish_commit += 1;
        } else if (std.mem.eql(u8, name, "isolation_finish")) {
            try expectCommonLifecycle(event, "isolation_finish", 1, 0, "apply", "applied");
            isolation_finish += 1;
        } else return error.UnexpectedLifecycleEvent;
    }
    try testing.expectEqual(@as(usize, 1), start_commit);
    try testing.expectEqual(@as(usize, 1), capture_commits);
    try testing.expectEqual(@as(usize, 1), compensate_commits);
    try testing.expectEqual(@as(usize, 1), finish_commit);
    try testing.expectEqual(@as(usize, 1), isolation_finish);
    try testing.expect(fixture.logic.chainOf(1, 0).?.finished);
}

/// Redirects the process stderr descriptor to an anonymous memory file while
/// the JSON logging sink writes lifecycle records. Reading it yields exactly
/// the rendered JSONL lines the configured sink produced.
const LifecycleCapture = struct {
    file_fd: posix.fd_t,
    saved_fd: posix.fd_t,
    active: bool = true,

    fn begin() !LifecycleCapture {
        const raw = std.os.linux.memfd_create("mpy6a-lifecycle-test", 0);
        const mem_errno = std.os.linux.errno(raw);
        if (mem_errno != .SUCCESS) return std.posix.unexpectedErrno(mem_errno);
        const file_fd: posix.fd_t = @intCast(raw);
        errdefer _ = std.os.linux.close(file_fd);

        const saved_raw = std.os.linux.dup(2);
        const dup_errno = std.os.linux.errno(saved_raw);
        if (dup_errno != .SUCCESS) return std.posix.unexpectedErrno(dup_errno);
        const saved_fd: posix.fd_t = @intCast(saved_raw);
        errdefer _ = std.os.linux.close(saved_fd);

        const replaced = std.os.linux.dup2(file_fd, 2);
        const replace_errno = std.os.linux.errno(replaced);
        if (replace_errno != .SUCCESS) return std.posix.unexpectedErrno(replace_errno);
        return .{ .file_fd = file_fd, .saved_fd = saved_fd };
    }

    fn restore(self: *LifecycleCapture) !void {
        if (!self.active) return;
        const replaced = std.os.linux.dup2(self.saved_fd, 2);
        const errno = std.os.linux.errno(replaced);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        _ = std.os.linux.close(self.saved_fd);
        self.active = false;
    }

    fn finish(self: *LifecycleCapture) ![]u8 {
        try self.restore();
        defer _ = std.os.linux.close(self.file_fd);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(testing.allocator);
        var buf: [4096]u8 = undefined;
        var offset: usize = 0;
        while (true) {
            const res = std.os.linux.pread(self.file_fd, &buf, buf.len, @intCast(offset));
            const errno = std.os.linux.errno(res);
            if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
            if (res == 0) break;
            try out.appendSlice(testing.allocator, buf[0..res]);
            offset += res;
        }
        return out.toOwnedSlice(testing.allocator);
    }

    fn cancel(self: *LifecycleCapture) void {
        if (!self.active) return;
        _ = std.os.linux.dup2(self.saved_fd, 2);
        _ = std.os.linux.close(self.saved_fd);
        _ = std.os.linux.close(self.file_fd);
        self.active = false;
    }
};

const CapturedEvent = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn deinit(self: *CapturedEvent) void {
        self.parsed.deinit();
    }

    fn field(self: *const CapturedEvent, name: []const u8) ?std.json.Value {
        return self.parsed.value.object.get(name);
    }

    fn text(self: *const CapturedEvent, name: []const u8) ?[]const u8 {
        const value = self.field(name) orelse return null;
        return switch (value) {
            .string => |s| s,
            else => null,
        };
    }

    fn number(self: *const CapturedEvent, name: []const u8) ?u64 {
        const value = self.field(name) orelse return null;
        return switch (value) {
            .integer => |i| if (i >= 0) @intCast(i) else null,
            else => null,
        };
    }

    fn eventName(self: *const CapturedEvent) ?[]const u8 {
        return self.text("event");
    }
};

fn parseCapturedEvents(text: []const u8) ![]CapturedEvent {
    var events: std.ArrayList(CapturedEvent) = .empty;
    errdefer {
        for (events.items) |*event| event.deinit();
        events.deinit(testing.allocator);
    }

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0) continue;
        try testing.expectEqual(@as(u8, '{'), line[0]);
        try testing.expectEqual(@as(u8, '}'), line[line.len - 1]);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
        try testing.expect(parsed.value == .object);
        try events.append(testing.allocator, .{ .parsed = parsed });
    }
    return events.toOwnedSlice(testing.allocator);
}

fn freeCapturedEvents(events: []CapturedEvent) void {
    for (events) |*event| event.deinit();
    testing.allocator.free(events);
}

fn expectCommonLifecycle(
    event: *const CapturedEvent,
    name: []const u8,
    lost_host: u64,
    epoch: u64,
    phase: []const u8,
    outcome: []const u8,
) !void {
    try testing.expectEqualStrings(name, event.eventName() orelse return error.MissingEventName);
    try testing.expectEqual(@as(u64, 0), event.number("ring_idx") orelse return error.MissingRingIdx);
    try testing.expectEqual(@as(u64, 0), event.number("index_idx") orelse return error.MissingIndexIdx);
    try testing.expectEqual(lost_host, event.number("lost_host_id") orelse return error.MissingLostHost);
    try testing.expectEqual(epoch, event.number("epoch") orelse return error.MissingEpoch);
    try testing.expectEqualStrings(phase, event.text("phase") orelse return error.MissingPhase);
    try testing.expectEqualStrings(outcome, event.text("outcome") orelse return error.MissingOutcome);
}

test "isolation lifecycle emits the full JSON contract on author and replica" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 3);
    const queued = try file.queueBeforeIsolation(&fixture, 3, 0x33);
    const isolate_op: file.LogOp = .{ .isolate = .{ .host_id = 1, .lost_host_state_id = queued } };

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    // Author commit: the author's own log carries the record and its commit
    // event is emitted as soon as the plan is committed.
    const seq = try fixture.logic.onMutation(0, isolate_op);
    try testing.expectEqual(@as(u8, 1), seq.len);
    try testing.expectEqual(state.LogOpTag.isolate, seq.items[0].kind);
    fixture.logic.commitMutation(seq.slice(), 2, 0);

    // Replica apply: the same isolate record applied on host 2 opens the
    // chain there; every chain command below is applied by that replica.
    try fixture.apply(2, isolate_op, seq.items[0].slice);
    try fixture.apply(2, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 2,
        .host_state_id = seq.items[0].slice,
        .n = 2,
        .retry_time = 0x44,
    } }, 3);
    try fixture.apply(2, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 2,
        .host_state_id = 3,
        .n = 1,
    } }, 5);
    try fixture.apply(2, .{ .capture_finish = .{
        .lost_host_id = 1,
        .host_id = 2,
        .host_state_id = 5,
    } }, 7);

    // A chain that is not yet past the horizon survives; GC itself is tested
    // separately below and must never emit another finish.
    fixture.logic.collectChains();

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);

    var starts: usize = 0;
    var steps: usize = 0;
    var finishes: usize = 0;
    var isolation_finishes: usize = 0;
    for (events) |*event| {
        const name = event.eventName() orelse return error.MissingEventName;
        if (std.mem.eql(u8, name, "isolation_start")) {
            try expectCommonLifecycle(event, "isolation_start", 1, 0, if (starts == 0) "commit" else "apply", "applied");
            try testing.expectEqualStrings("4", event.text("cutoff") orelse return error.MissingCutoff);
            try testing.expectEqual(if (starts == 0) @as(u64, 0) else @as(u64, 2), event.number("point_host") orelse return error.MissingPointHost);
            try testing.expectEqualStrings("1", event.text("point_slice") orelse return error.MissingPointSlice);
            starts += 1;
        } else if (std.mem.eql(u8, name, "isolation_capture_step")) {
            try expectCommonLifecycle(event, "isolation_capture_step", 1, 0, "apply", "applied");
            if (steps == 0) {
                try testing.expectEqualStrings("capture", event.text("kind") orelse return error.MissingKind);
                try testing.expectEqual(@as(u64, 2), event.number("n") orelse return error.MissingN);
                try testing.expectEqualStrings("1", event.text("point_slice") orelse return error.MissingPointSlice);
            } else {
                try testing.expectEqualStrings("capture_compensate", event.text("kind") orelse return error.MissingKind);
                try testing.expectEqual(@as(u64, 1), event.number("n") orelse return error.MissingN);
                try testing.expectEqualStrings("3", event.text("point_slice") orelse return error.MissingPointSlice);
            }
            try testing.expectEqual(@as(u64, 2), event.number("point_host") orelse return error.MissingPointHost);
            steps += 1;
        } else if (std.mem.eql(u8, name, "isolation_capture_finish")) {
            try expectCommonLifecycle(event, "isolation_capture_finish", 1, 0, "apply", "applied");
            try testing.expectEqualStrings("capture_finish", event.text("kind") orelse return error.MissingKind);
            try testing.expectEqual(@as(u64, 0), event.number("n") orelse return error.MissingN);
            try testing.expectEqual(@as(u64, 2), event.number("point_host") orelse return error.MissingPointHost);
            try testing.expectEqualStrings("5", event.text("point_slice") orelse return error.MissingPointSlice);
            finishes += 1;
        } else if (std.mem.eql(u8, name, "isolation_finish")) {
            try expectCommonLifecycle(event, "isolation_finish", 1, 0, "apply", "applied");
            isolation_finishes += 1;
        } else {
            return error.UnexpectedLifecycleEvent;
        }
    }

    try testing.expectEqual(@as(usize, 2), starts);
    try testing.expectEqual(@as(usize, 2), steps);
    try testing.expectEqual(@as(usize, 1), finishes);
    try testing.expectEqual(@as(usize, 1), isolation_finishes);
}

test "a rejected isolate emits rejection and creates no chain events" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    const isolate_op: file.LogOp = .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 4 } };
    try fixture.place(2, isolate_op, 1, .rejected);
    try fixture.place(2, .nop, 2, .committed);
    _ = try fixture.logic.onBatchEnd(2);

    try testing.expect(fixture.logic.chainOf(1, 0) == null);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);

    try testing.expectEqual(@as(usize, 1), events.len);
    const event = &events[0];
    try expectCommonLifecycle(event, "isolation_start", 1, 0, "apply", "rejected");
    try testing.expectEqualStrings("4", event.text("cutoff") orelse return error.MissingCutoff);
    try testing.expectEqual(@as(u64, 2), event.number("point_host") orelse return error.MissingPointHost);
    try testing.expectEqualStrings("1", event.text("point_slice") orelse return error.MissingPointSlice);
}

test "a rejected chain record still emits its stable capture step" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    try fixture.apply(2, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 2 } }, 1);

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    try fixture.place(2, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 2,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, 3, .rejected);
    try fixture.place(2, .nop, 4, .committed);
    _ = try fixture.logic.onBatchEnd(2);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);

    try testing.expectEqual(@as(usize, 1), events.len);
    try expectCommonLifecycle(&events[0], "isolation_capture_step", 1, 0, "apply", "rejected");
    try testing.expectEqualStrings("capture", events[0].text("kind") orelse return error.MissingKind);
    try testing.expectEqual(@as(u64, 1), events[0].number("n") orelse return error.MissingN);
    try testing.expectEqual(@as(u64, 2), events[0].number("point_host") orelse return error.MissingPointHost);
    try testing.expectEqualStrings("1", events[0].text("point_slice") orelse return error.MissingPointSlice);
}

test "a chain apply failure emits outcome err with stable fields" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    try fixture.apply(2, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 2 } }, 1);

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    try fixture.place(2, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 2,
        .host_state_id = 1,
        .n = 9,
        .retry_time = 0x11,
    } }, 3, .committed);
    try fixture.place(2, .nop, 4, .committed);
    try testing.expectError(error.CorruptInput, fixture.logic.onBatchEnd(2));

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);

    try testing.expectEqual(@as(usize, 1), events.len);
    try expectCommonLifecycle(&events[0], "isolation_capture_step", 1, 0, "apply", "err");
    try testing.expectEqualStrings("capture", events[0].text("kind") orelse return error.MissingKind);
    try testing.expectEqual(@as(u64, 9), events[0].number("n") orelse return error.MissingN);
    try testing.expectEqual(@as(u64, 2), events[0].number("point_host") orelse return error.MissingPointHost);
    try testing.expectEqualStrings("1", events[0].text("point_slice") orelse return error.MissingPointSlice);
}

test "operational isolation event is structured JSON with a dedup key" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    const emitter = fixture.logic.lifecycle orelse return error.MissingLifecycle;
    emitter.operational(
        .{ .lost_host_id = 1, .epoch = 2 },
        .failover,
        "next survivor adopted the chain",
        0xdead_beef,
    );

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);

    try testing.expectEqual(@as(usize, 1), events.len);
    const event = &events[0];
    try testing.expectEqualStrings(
        "isolation_operational",
        event.eventName() orelse return error.MissingEventName,
    );
    try testing.expectEqual(@as(u64, 0), event.number("ring_idx") orelse return error.MissingRingIdx);
    try testing.expectEqual(@as(u64, 0), event.number("index_idx") orelse return error.MissingIndexIdx);
    try testing.expectEqual(@as(u64, 1), event.number("lost_host_id") orelse return error.MissingLostHost);
    try testing.expectEqual(@as(u64, 2), event.number("epoch") orelse return error.MissingEpoch);
    try testing.expectEqualStrings("failover", event.text("op") orelse return error.MissingOp);
    try testing.expectEqualStrings("next survivor adopted the chain", event.text("detail") orelse return error.MissingDetail);
    try testing.expectEqual(@as(u64, 0xdead_beef), event.number("dedup_key") orelse return error.MissingDedupKey);
}

test "chain GC emits no isolation_finish event" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const key = state.ChainKey{ .lost_host = 1, .epoch = 2 };
    const got = try fixture.logic.logs[0].chains.getOrPut(key);
    got.value_ptr.* = .{
        .terminal = 10,
        .last_host = 0,
        .last_state = 20,
        .finished = true,
    };

    var high = [_]u128{ 21, 21, 21 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 21, &high);

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    fixture.logic.collectChains();
    try testing.expect(fixture.logic.logs[0].chains.getPtr(key) == null);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);
    try testing.expectEqual(@as(usize, 0), events.len);
}

test "an apply-fenced chain record emits its rejection after decoding" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    try fixture.apply(2, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 2 } }, 1);

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    // An epoch above the current one is fenced out at application.
    const future_slice: u128 = @as(u128, 1) << 64;
    try fixture.place(2, .{ .capture = .{
        .lost_host_id = 1,
        .host_id = 2,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x11,
    } }, future_slice, .committed);
    try fixture.place(2, .nop, future_slice + 1, .committed);
    _ = try fixture.logic.onBatchEnd(2);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);

    try testing.expectEqual(@as(usize, 1), events.len);
    try expectCommonLifecycle(&events[0], "isolation_capture_step", 1, 0, "apply", "rejected");
    try testing.expectEqualStrings("capture", events[0].text("kind") orelse return error.MissingKind);
    try testing.expectEqual(@as(u64, 1), events[0].number("n") orelse return error.MissingN);
    try testing.expectEqual(@as(u64, 2), events[0].number("point_host") orelse return error.MissingPointHost);
    try testing.expectEqualStrings("1", events[0].text("point_slice") orelse return error.MissingPointSlice);
}

test "a planning failure emits outcome err for a lifecycle record" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const log = &fixture.logic.logs[0];
    const accepted: u64 = log.status.window() - 1;
    var i: u64 = 0;
    while (i < accepted) : (i += 1) {
        const seq = try fixture.logic.onMutation(0, .{
            .create = .{ .compensator = "marker", .payload = "x" },
        });
        fixture.logic.commitMutation(seq.slice(), 2, 0);
    }

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    try testing.expectError(error.Backpressured, fixture.logic.onMutation(0, .{
        .isolate = .{ .host_id = 1, .lost_host_state_id = 4 },
    }));

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);

    try testing.expectEqual(@as(usize, 1), events.len);
    try expectCommonLifecycle(&events[0], "isolation_start", 1, 0, "commit", "err");
    try testing.expectEqualStrings("4", events[0].text("cutoff") orelse return error.MissingCutoff);
    _ = events[0].number("point_host") orelse return error.MissingPointHost;
    _ = events[0].text("point_slice") orelse return error.MissingPointSlice;
}

fn makeView(reachable: []const u8, silent: []const u8) file.SurvivorView {
    var view = file.SurvivorView{};
    for (reachable) |host| view.reachable.set(host);
    for (silent) |host| view.silent.set(host);
    return view;
}

fn isolatePlan(plan: file.Plan) !file.Isolate {
    var r = binary.Reader.init(plan.body);
    const decoded = try file.decodeLogBody(&r, &.{});
    return switch (decoded.op) {
        .isolate => |record| record,
        else => error.ExpectedIsolate,
    };
}

const wide_hosts: u8 = 5;
const wide_peers = [_][]const u8{
    "127.0.0.1",
    "127.0.0.1",
    "127.0.0.1",
    "127.0.0.1",
    "127.0.0.1",
};

/// A five-host fixture for survivor tests that need quorum to survive the
/// loss of one target and the initiator (quorum is three of five).
const WideFixture = struct {
    tmp: std.testing.TmpDir = undefined,
    dir: []u8 = &.{},
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    consensus: resources.Controller.Consensus = undefined,
    sets: [wide_hosts]state.IndexState = undefined,
    pointers: [wide_hosts]*state.IndexState = undefined,
    logger: *resources.LoggerStuff = undefined,
    logic: file.IndexLogic = undefined,

    fn init(self: *WideFixture, own: u16) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.dir = try std.fmt.allocPrint(
            testing.allocator,
            ".zig-cache/tmp/{s}",
            .{self.tmp.sub_path[0..]},
        );
        const shm = resources.testShmFor(self.dir) orelse return error.SkipZigTest;
        self.cfg = .{
            .indexes = 1,
            .elephants = 1,
            .queue_depth = 64,
            .cross_task_slots = 8,
            .sqpoll_threads = 1,
            .ring_slots_capacity = 4096,
            .ring_ops_exponent = 4,
            .base_interval = 1024,
            .host_index = own,
            .wal = .{ .shmem = .{
                .shm = shm,
                .dir = self.dir,
                .buffers = 32,
                .hosts = wide_hosts,
                .lba = config.kib(1),
            } },
            .logging = .{
                .method = .{ .json = {} },
                .pool_capacity = 64,
                .pool_frame_size = config.bytes(1024),
            },
            .cluster = .{
                .peer_port = 0,
                .peers = &wide_peers,
            },
            .compensators = config.Compensators.marker,
        };
        try self.ctrl.init(testing.allocator, &self.cfg);
        self.logger = try self.ctrl.getInitLogger();
        self.consensus = try self.ctrl.initConsensus(wide_hosts, self.cfg.ring_ops_exponent);
        for (&self.sets, 0..) |*st, idx| {
            try self.ctrl.initIndexState(st);
            self.pointers[idx] = st;
        }
        self.logic = file.IndexLogic.init(&self.ctrl, &self.consensus, &self.pointers, 0);
        self.logic.lifecycle = file.LifecycleEmitter.init(self.logger, 0, 0);
    }

    fn deinit(self: *WideFixture) void {
        self.logic.deinitIsolation();
        self.ctrl.deinitConsensus(&self.consensus);
        for (&self.sets) |*st| self.ctrl.deinitIndexState(st);
        self.ctrl.releaseLogger(self.logger);
        self.ctrl.deinit();
        testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    fn place(
        self: *WideFixture,
        host: u8,
        op: file.LogOp,
        slice: u128,
        status: state.OpStatus,
    ) !void {
        const log = &self.logic.logs[host];
        const pushed = log.pushSlot(0);
        pushed.slot.status = status;
        if (status != .none) log.noteDecided(pushed.pos);

        const entry = log.entry(pushed.pos);
        const buffer = try self.ctrl.allocOpBuffer(&self.consensus);
        var w = binary.Writer.init(buffer);
        try file.encodeLogBody(&w, op, null);
        entry.* = .{ .slice = slice, .body = buffer[0..w.pos], .kind = file.tagOf(op) };
    }

    fn apply(self: *WideFixture, host: u8, op: file.LogOp, slice: u128) !void {
        try self.place(host, op, slice, .committed);
        try self.place(host, .nop, slice + 1, .committed);
        _ = try self.logic.onBatchEnd(host);
    }
};

test "lowest non-silent survivor proposes once and higher survivors do not" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const view = makeView(&.{ 0, 1 }, &.{2});
    const seq = (try fixture.logic.onSurvivorTick(view, 100)).?;
    try testing.expectEqual(@as(u8, 1), seq.len);
    const record = try isolatePlan(seq.items[0]);
    try testing.expectEqual(@as(u8, 2), record.host_id);
    try testing.expectEqual(@as(u128, 0), record.lost_host_state_id);

    fixture.logic.commitMutation(seq.slice(), 1, 0);
    // A second pass before the planned isolation is decided must not author a
    // competing record for the same target.
    try testing.expect((try fixture.logic.onSurvivorTick(view, 200)) == null);
    try testing.expectEqual(@as(usize, 1), fixture.logic.isolation.targets.items.len);
    const target = fixture.logic.isolation.targets.items[0];
    try testing.expectEqual(@as(u8, 2), target.lost_host);
    try testing.expectEqual(@as(u32, 0), target.epoch);
    try testing.expectEqual(file.SurvivorRole.initiator, target.role);
    try testing.expectEqual(@as(?u8, 0), target.elected_host);
    try testing.expectEqual(@as(?u128, 0), target.cutoff);
    try testing.expectEqual(@as(?u64, 1), target.isolate_position);

    // A higher survivor elects host 0 and observes without authoring.
    var higher: WideFixture = undefined;
    try higher.init(1);
    defer higher.deinit();

    const higher_view = makeView(&.{ 0, 1, 2 }, &.{4});
    try testing.expect((try higher.logic.onSurvivorTick(higher_view, 100)) == null);
    try testing.expectEqual(@as(u64, 1), higher.logic.logs[1].status.tail);
    try testing.expectEqual(@as(usize, 1), higher.logic.isolation.targets.items.len);
    const observed = higher.logic.isolation.targets.items[0];
    try testing.expectEqual(file.SurvivorRole.observer, observed.role);
    try testing.expectEqual(@as(?u8, 0), observed.elected_host);
    try testing.expectEqual(@as(?u64, null), observed.isolate_position);
}

test "quorum is required and losing quorum stops new proposals" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Host 0 with two silent peers: only self is reachable, below quorum 2.
    var view = makeView(&.{0}, &.{ 1, 2 });
    try testing.expect((try fixture.logic.onSurvivorTick(view, 1)) == null);
    try testing.expectEqual(@as(usize, 2), fixture.logic.isolation.targets.items.len);
    for (fixture.logic.isolation.targets.items) |target| {
        try testing.expectEqual(file.SurvivorRole.observer, target.role);
        try testing.expectEqual(@as(?u8, null), target.elected_host);
        try testing.expectEqual(@as(?u64, null), target.isolate_position);
    }
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);

    // Host 2 is reachable again: quorum 2 holds and the lowest silent target
    // is proposed.
    view = makeView(&.{ 0, 2 }, &.{1});
    const seq = (try fixture.logic.onSurvivorTick(view, 2)).?;
    const record = try isolatePlan(seq.items[0]);
    try testing.expectEqual(@as(u8, 1), record.host_id);
    fixture.logic.commitMutation(seq.slice(), 1, 0);

    // Quorum is lost again: no new proposal for the other silent target.
    view = makeView(&.{0}, &.{ 1, 2 });
    try testing.expect((try fixture.logic.onSurvivorTick(view, 3)) == null);
    try testing.expectEqual(@as(u64, 2), fixture.logic.logs[0].status.tail);
    var stage_two_planned = false;
    for (fixture.logic.isolation.targets.items) |target| {
        if (target.lost_host == 2 and target.isolate_position != null) stage_two_planned = true;
    }
    try testing.expect(!stage_two_planned);
}

test "next-lowest survivor adopts the chain when the initiator fails" {
    var fixture: WideFixture = undefined;
    try fixture.init(1);
    defer fixture.deinit();

    // Lost host 4 has two applied sessions; host 1 already observes it silent
    // and keeps a pending observer target for epoch 0.
    try fixture.apply(4, .{ .create = .{ .compensator = "marker", .payload = "x" } }, 1);
    try fixture.apply(4, .{ .create = .{ .compensator = "marker", .payload = "y" } }, 3);

    const before = makeView(&.{ 0, 1, 2, 3 }, &.{4});
    try testing.expect((try fixture.logic.onSurvivorTick(before, 10)) == null);
    try testing.expectEqual(@as(usize, 1), fixture.logic.isolation.targets.items.len);
    try testing.expectEqual(file.SurvivorRole.observer, fixture.logic.isolation.targets.items[0].role);

    // Host 0 wins the initiator role and applies the isolation, opening the
    // chain in its log's replica.
    try fixture.apply(0, .{ .isolate = .{ .host_id = 4, .lost_host_state_id = 2 } }, 1);
    try testing.expect(fixture.logic.chainOf(4, 0) != null);

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    // Host 0 fails; host 1 is now the lowest reachable survivor with quorum
    // (1, 2, 3 = three of five) and adopts the already-applied chain.
    const after = makeView(&.{ 1, 2, 3 }, &.{4});
    try testing.expect((try fixture.logic.onSurvivorTick(after, 20)) == null);
    try testing.expectEqual(@as(usize, 1), fixture.logic.isolation.targets.items.len);
    const target = fixture.logic.isolation.targets.items[0];
    try testing.expectEqual(file.SurvivorRole.adopter, target.role);
    try testing.expectEqual(@as(?u8, 1), target.elected_host);
    try testing.expectEqual(@as(?u8, 0), target.applied_host);
    try testing.expectEqual(@as(?u128, 1), target.applied_slice);
    // Adoption does not author a second isolation for the same silent host.
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[1].status.tail);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);
    var failovers: usize = 0;
    for (events) |*event| {
        const name = event.eventName() orelse continue;
        if (!std.mem.eql(u8, name, "isolation_operational")) continue;
        if (!std.mem.eql(u8, event.text("op") orelse "", "failover")) continue;
        try testing.expectEqual(@as(u64, 4), event.number("lost_host_id") orelse return error.MissingLostHost);
        try testing.expectEqual(@as(u64, 0), event.number("epoch") orelse return error.MissingEpoch);
        failovers += 1;
    }
    try testing.expectEqual(@as(usize, 1), failovers);
}

test "independent index drivers keep independent targets and decisions" {
    var first: file.ClusterFixture = undefined;
    try first.init();
    defer first.deinit();
    var second: file.ClusterFixture = undefined;
    try second.init();
    defer second.deinit();

    const first_seq = (try first.logic.onSurvivorTick(makeView(&.{ 0, 1 }, &.{2}), 10)).?;
    const second_seq = (try second.logic.onSurvivorTick(makeView(&.{ 0, 2 }, &.{1}), 10)).?;

    const first_record = try isolatePlan(first_seq.items[0]);
    const second_record = try isolatePlan(second_seq.items[0]);
    try testing.expectEqual(@as(u8, 2), first_record.host_id);
    try testing.expectEqual(@as(u8, 1), second_record.host_id);
    try testing.expectEqual(@as(u8, 2), first.logic.isolation.targets.items[0].lost_host);
    try testing.expectEqual(@as(u8, 1), second.logic.isolation.targets.items[0].lost_host);
    // Each driver holds only its own pending target.
    try testing.expectEqual(@as(usize, 1), first.logic.isolation.targets.items.len);
    try testing.expectEqual(@as(usize, 1), second.logic.isolation.targets.items.len);
}

test "multiple silent targets are proposed in ascending host order" {
    var fixture: WideFixture = undefined;
    try fixture.init(0);
    defer fixture.deinit();

    // Host 1 has one applied session, host 3 has two.
    try fixture.apply(1, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1);
    try fixture.apply(3, .{ .create = .{ .compensator = "marker", .payload = "b" } }, 1);
    try fixture.apply(3, .{ .create = .{ .compensator = "marker", .payload = "c" } }, 3);

    const view = makeView(&.{ 0, 2, 4 }, &.{ 1, 3 });
    const first_seq = (try fixture.logic.onSurvivorTick(view, 10)).?;
    const first_record = try isolatePlan(first_seq.items[0]);
    try testing.expectEqual(@as(u8, 1), first_record.host_id);
    try testing.expectEqual(@as(u128, 1), first_record.lost_host_state_id);
    fixture.logic.commitMutation(first_seq.slice(), 2, 0);

    const second_seq = (try fixture.logic.onSurvivorTick(view, 20)).?;
    const second_record = try isolatePlan(second_seq.items[0]);
    try testing.expectEqual(@as(u8, 3), second_record.host_id);
    try testing.expectEqual(@as(u128, 3), second_record.lost_host_state_id);
    fixture.logic.commitMutation(second_seq.slice(), 2, 0);

    // Both targets now have an in-flight isolate; a third pass plans nothing.
    try testing.expect((try fixture.logic.onSurvivorTick(view, 30)) == null);
}

test "a lagging replica holds off on an unapplied position and proposes the caught-up cutoff" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    try testing.expectEqual(@as(u128, 2), fixture.sets[1].state);

    // A decided record at slice 4 has no successor verdict yet: it is seen
    // but unapplied, so the cutoff must not be proposed at slice 2.
    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "z" } }, 4, .committed);
    _ = try fixture.logic.onBatchEnd(1);
    try testing.expectEqual(@as(u128, 2), fixture.sets[1].state);
    try testing.expect(!fixture.logic.replicaReadyForIsolation(1));

    const view = makeView(&.{ 0, 2 }, &.{1});
    try testing.expect((try fixture.logic.onSurvivorTick(view, 10)) == null);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 1), fixture.logic.isolation.targets.items.len);
    const pending = fixture.logic.isolation.targets.items[0];
    try testing.expectEqual(file.SurvivorRole.initiator, pending.role);
    try testing.expectEqual(@as(?u128, null), pending.cutoff);
    try testing.expectEqual(@as(?u64, null), pending.isolate_position);

    // The successor arrives and the record applies; the cutoff is now slice 4.
    try fixture.place(1, .nop, 5, .committed);
    _ = try fixture.logic.onBatchEnd(1);
    try testing.expectEqual(@as(u128, 4), fixture.sets[1].state);
    try testing.expect(fixture.logic.replicaReadyForIsolation(1));

    const seq = (try fixture.logic.onSurvivorTick(view, 20)).?;
    const record = try isolatePlan(seq.items[0]);
    try testing.expectEqual(@as(u8, 1), record.host_id);
    try testing.expectEqual(@as(u128, 4), record.lost_host_state_id);
}

test "a known log gap holds off the cutoff until catch-up reaches it" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    // A record at position 6 arrived past the local tail: positions 4..6 are
    // now known to be missing.
    fixture.logic.logs[1].noteSeen(6);
    try testing.expect(!fixture.logic.replicaReadyForIsolation(1));

    const view = makeView(&.{ 0, 2 }, &.{1});
    try testing.expect((try fixture.logic.onSurvivorTick(view, 10)) == null);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(?u128, null), fixture.logic.isolation.targets.items[0].cutoff);

    // Catch-up fills the gap and applies every non-rejected position.
    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "z" } }, 4, .committed);
    try fixture.place(1, .nop, 5, .committed);
    try fixture.place(1, .nop, 6, .committed);
    _ = try fixture.logic.onBatchEnd(1);
    try testing.expectEqual(@as(u128, 4), fixture.sets[1].state);
    try testing.expect(fixture.logic.replicaReadyForIsolation(1));

    const seq = (try fixture.logic.onSurvivorTick(view, 20)).?;
    const record = try isolatePlan(seq.items[0]);
    try testing.expectEqual(@as(u8, 1), record.host_id);
    try testing.expectEqual(@as(u128, 4), record.lost_host_state_id);
}

test "a never-established peer is never proposed" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Host 1 is neither reachable nor silent: its link never reached `.up`.
    const view = makeView(&.{ 0, 2 }, &.{});
    try testing.expect((try fixture.logic.onSurvivorTick(view, 10)) == null);
    try testing.expectEqual(@as(usize, 0), fixture.logic.isolation.targets.items.len);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
}

test "a returning host self-isolation wins the race and creates no capture chain" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    const view = makeView(&.{ 0, 2 }, &.{1});
    const seq = (try fixture.logic.onSurvivorTick(view, 10)).?;
    const record = try isolatePlan(seq.items[0]);
    try testing.expectEqual(@as(u8, 1), record.host_id);
    try testing.expectEqual(@as(u128, 2), record.lost_host_state_id);
    fixture.logic.commitMutation(seq.slice(), 1, 0);

    // The returning host 1 has a competing pending self-isolation of the same
    // epoch with a different terminal slice; replicas reject the survivor's
    // proposal and the vote path reports the competition.
    try fixture.place(1, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 7 } }, 7, .none);
    try testing.expectEqual(
        cluster_transport.DecisionKind.rejected_you_are_late,
        fixture.logic.voteIsolate(1, 2),
    );

    fixture.logic.onDecision(0, 2, .{
        .state_id = seq.items[0].slice,
        .decision = .rejected_you_are_late,
    });
    _ = try fixture.logic.onBatchEnd(0);

    try testing.expect(fixture.logic.chainOf(1, 0) == null);
    try testing.expectEqual(@as(u128, 0), fixture.sets[1].terminal);
    try testing.expectEqual(@as(u128, 2), fixture.sets[1].state);

    // The host is reachable again: the pending target is cancelled and no
    // competing isolate or chain is authored.
    try testing.expect((try fixture.logic.onSurvivorTick(makeView(&.{ 0, 1, 2 }, &.{}), 20)) == null);
    try testing.expectEqual(@as(usize, 0), fixture.logic.isolation.targets.items.len);
    try testing.expect(fixture.logic.chainOf(1, 0) == null);
}

/// Moves the status ring's covered prefix in tests that apply records without
/// a carrier envelope. Keeps the ring window from filling across long chains.
fn coverTestStatus(logic: anytype, host: u8) void {
    const log = &logic.logs[host];
    if (log.applied_head <= log.status.head) return;
    // Leave the latest applied position uncovered, the way a live carrier
    // leaves one pending record for the next envelope.
    const count_u64 = log.applied_head - log.status.head;
    if (count_u64 == 0 or count_u64 > log.status.len()) return;
    log.cover(@intCast(count_u64));
}

fn applyChainPlanStepped(fixture: anytype, seq: *const file.PlanSeq) !void {
    const plan = seq.items[seq.len - 1];
    fixture.logic.commitMutation(seq.slice(), 2, 0);

    var voter: u8 = 0;
    while (voter < fixture.logic.logs.len) : (voter += 1) {
        if (voter == plan.host) continue;
        fixture.logic.onDecision(plan.host, voter, .{
            .state_id = plan.slice,
            .decision = .confirmed,
        });
        if (fixture.logic.logs[plan.host].statusAt(plan.position).status == .committed) break;
    }

    const nop = try fixture.logic.onMutation(plan.host, .nop);
    fixture.logic.commitMutation(nop.slice(), 0, 0);
    try fixture.logic.applyBatch(plan.host);
    coverTestStatus(&fixture.logic, plan.host);
}

/// Applies a self-authored chain plan through the direct test apply path. A
/// self-authored chain lives on the restarted host's own log whose positions
/// still belong to the old epoch until finalization, so the test path applies
/// the decoded command at its stamped slice instead of driving position-indexed
/// decision votes.
fn applyPlannedSelfChain(fixture: anytype, seq: *const file.PlanSeq) !void {
    for (seq.slice()) |plan| {
        if (plan.kind == .base) {
            fixture.ctrl.freeOpBuffer(&fixture.consensus, plan.body);
            continue;
        }
        const op = try planLogOp(plan);
        defer fixture.ctrl.freeOpBuffer(&fixture.consensus, plan.body);
        try fixture.apply(plan.host, op, plan.slice);
    }
}

/// Applies a planned own restart/chain record through the normal decision and
/// application path. A self-authored chain continues on the old log positions
/// with new-epoch slices, so the full state id routes the decision rather than
/// the low-bit position.
fn completeOwnRestartPlan(fixture: anytype, seq: *const file.PlanSeq, voter: u8) !void {
    const plan = seq.items[seq.len - 1];
    fixture.logic.commitMutation(seq.slice(), 2, 0);
    if (fixture.logic.logs[plan.host].statusAt(plan.position).status == .none) {
        fixture.logic.onDecision(plan.host, voter, .{
            .state_id = plan.slice,
            .decision = .confirmed,
        });
    }
    const nop = try fixture.logic.onMutation(plan.host, .nop);
    fixture.logic.commitMutation(nop.slice(), 0, 0);
    try fixture.logic.applyBatch(plan.host);
    coverTestStatus(&fixture.logic, plan.host);
}

fn planLogOp(plan: file.Plan) !file.LogOp {
    var r = binary.Reader.init(plan.body);
    const decoded = try file.decodeLogBody(&r, &.{});
    return decoded.op;
}

fn seedDirectSessions(fixture: anytype, host: u8, count: u32) !void {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        fixture.sets[host].state += 1;
        _ = try fixture.ctrl.applyIndexOp(&fixture.sets[host], .{
            .create = .{ .compensator = "marker", .payload = "x" },
        });
    }
}

test "chain fixture drives applied isolation through capture to capture_finish" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 3);
    const queued = try file.queueBeforeIsolation(&fixture, 3, 0x33);
    try testing.expectEqual(@as(u32, 2), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());
    try file.isolate(&fixture, 0, 1, queued);
    try testing.expect(fixture.logic.chainOf(1, 0) != null);
    fixture.logic.carrier = .{};

    const now: u64 = 1_234_567_890;
    const delay_ns: u64 = @intCast(fixture.cfg.compensation_delay.value());

    const seq1 = (try fixture.logic.onChainTick(now)).?;
    try testing.expectEqual(@as(usize, 1), seq1.len);
    const plan1 = seq1.items[0];
    const op1 = try planLogOp(plan1);
    switch (op1) {
        .capture => |capture| {
            try testing.expectEqual(@as(u8, 1), capture.lost_host_id);
            try testing.expectEqual(@as(u8, 0), capture.host_id);
            try testing.expectEqual(@as(u128, 1), capture.host_state_id);
            try testing.expectEqual(@as(u32, 2), capture.n);
            try testing.expectEqual(now +% delay_ns, capture.retry_time);
        },
        else => return error.ExpectedCapture,
    }
    try applyChainPlanStepped(&fixture, &seq1);
    try testing.expectEqual(@as(u32, 2), fixture.logic.chainOf(1, 0).?.position);

    const seq2 = (try fixture.logic.onChainTick(now + 500)).?;
    const plan2 = seq2.items[0];
    const op2 = try planLogOp(plan2);
    switch (op2) {
        .capture_compensate => |capture| {
            try testing.expectEqual(@as(u8, 1), capture.lost_host_id);
            try testing.expectEqual(@as(u8, 0), capture.host_id);
            try testing.expectEqual(plan1.slice, capture.host_state_id);
            try testing.expectEqual(@as(u32, 1), capture.n);
        },
        else => return error.ExpectedCaptureCompensate,
    }
    try applyChainPlanStepped(&fixture, &seq2);
    try testing.expectEqual(@as(u32, 3), fixture.logic.chainOf(1, 0).?.position);

    const seq3 = (try fixture.logic.onChainTick(now + 1000)).?;
    const plan3 = seq3.items[0];
    const op3 = try planLogOp(plan3);
    switch (op3) {
        .capture_finish => |capture| {
            try testing.expectEqual(@as(u8, 1), capture.lost_host_id);
            try testing.expectEqual(@as(u8, 0), capture.host_id);
            try testing.expectEqual(plan2.slice, capture.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try applyChainPlanStepped(&fixture, &seq3);

    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u32, 3), chain.position);
    try testing.expectEqual(plan3.slice, chain.last_state);
    try testing.expectEqual(@as(usize, 3), fixture.sets[0].replay_queue.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());
}

test "capture batch is capped at 64 and respects smaller remaining sources" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedDirectSessions(&fixture, 1, 65);
    try file.isolate(&fixture, 0, 1, 65);
    fixture.logic.carrier = .{};

    const now: u64 = 5_000_000_000;
    const seq1 = (try fixture.logic.onChainTick(now)).?;
    const op1 = try planLogOp(seq1.items[0]);
    switch (op1) {
        .capture => |capture| try testing.expectEqual(@as(u32, 64), capture.n),
        else => return error.ExpectedCapture,
    }
    try applyChainPlanStepped(&fixture, &seq1);
    try testing.expectEqual(@as(u32, 64), fixture.logic.chainOf(1, 0).?.position);
    try testing.expectEqual(@as(u32, 1), fixture.sets[1].order.len());

    const seq2 = (try fixture.logic.onChainTick(now + 500)).?;
    const op2 = try planLogOp(seq2.items[0]);
    switch (op2) {
        .capture => |capture| try testing.expectEqual(@as(u32, 1), capture.n),
        else => return error.ExpectedCapture,
    }
    try applyChainPlanStepped(&fixture, &seq2);
    try testing.expectEqual(@as(u32, 65), fixture.logic.chainOf(1, 0).?.position);
}

test "capture batch respects a small source below the cap" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedDirectSessions(&fixture, 1, 3);
    try file.isolate(&fixture, 0, 1, 3);
    fixture.logic.carrier = .{};

    const seq = (try fixture.logic.onChainTick(100)).?;
    const op = try planLogOp(seq.items[0]);
    switch (op) {
        .capture => |capture| try testing.expectEqual(@as(u32, 3), capture.n),
        else => return error.ExpectedCapture,
    }
}

test "capture stamps retry_time from plan time plus compensation delay" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedDirectSessions(&fixture, 1, 1);
    try file.isolate(&fixture, 0, 1, 1);
    fixture.logic.carrier = .{};

    const delay_ns: u64 = @intCast(fixture.cfg.compensation_delay.value());
    const plan_time: u64 = 9_876_543_210;
    const seq = (try fixture.logic.onChainTick(plan_time)).?;
    const op = try planLogOp(seq.items[0]);
    switch (op) {
        .capture => |capture| {
            try testing.expectEqual(plan_time +% delay_ns, capture.retry_time);
        },
        else => return error.ExpectedCapture,
    }
}

test "capture_compensate moves blobs byte-for-byte without recomputing retry_time" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 1);
    const due: u64 = 0x1234_5678_9abc;
    const queued = try file.queueBeforeIsolation(&fixture, 1, due);
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[1].order.len());
    try file.isolate(&fixture, 0, 1, queued);
    fixture.logic.carrier = .{};

    const seq = (try fixture.logic.onChainTick(7_000_000_000)).?;
    const op = try planLogOp(seq.items[0]);
    switch (op) {
        .capture_compensate => |capture| {
            try testing.expectEqual(@as(u8, 1), capture.lost_host_id);
            try testing.expectEqual(@as(u32, 1), capture.n);
        },
        else => return error.ExpectedCaptureCompensate,
    }

    const borrowed = (try fixture.sets[1].replay_queue.peek()).?;
    const before = try testing.allocator.dupe(u8, borrowed);
    defer testing.allocator.free(before);

    try applyChainPlanStepped(&fixture, &seq);

    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
    const moved = (try fixture.sets[0].replay_queue.peek()).?;
    try testing.expectEqualSlices(u8, before, moved);
    try testing.expectEqual(due, std.mem.readInt(u64, moved[replay_queue.RETRY_TIME_OFF..][0..8], .little));
}

test "empty capture sources still plan capture_finish immediately" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.apply(1, .{ .create = .{ .compensator = "marker", .payload = "x" } }, 1);
    const id = fixture.sets[1].state;
    try fixture.apply(1, .{ .close = .{ .session_id = id } }, 3);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());
    const terminal = fixture.sets[1].state;
    try testing.expect(terminal > 0);
    try file.isolate(&fixture, 0, 1, terminal);
    fixture.logic.carrier = .{};

    const seq = (try fixture.logic.onChainTick(42)).?;
    const op = try planLogOp(seq.items[0]);
    switch (op) {
        .capture_finish => |finish| {
            try testing.expectEqual(@as(u8, 1), finish.lost_host_id);
            try testing.expectEqual(@as(u8, 0), finish.host_id);
            try testing.expectEqual(@as(u128, 1), finish.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try applyChainPlanStepped(&fixture, &seq);
    try testing.expect(fixture.logic.chainOf(1, 0).?.finished);
}

test "next chain command is not planned until the prior applied point is visible" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    const queued = try file.queueBeforeIsolation(&fixture, 2, 0x33);
    try file.isolate(&fixture, 0, 1, queued);
    fixture.logic.carrier = .{};

    const seq1 = (try fixture.logic.onChainTick(100)).?;
    const plan1 = seq1.items[0];
    const op1 = try planLogOp(plan1);
    try testing.expect(op1 == .capture);

    // The first plan is committed but undecided: no second record may be
    // authored for the same chain position.
    fixture.logic.commitMutation(seq1.slice(), 2, 0);
    const tail_after_first = fixture.logic.logs[0].status.tail;
    try testing.expect((try fixture.logic.onChainTick(200)) == null);
    try testing.expectEqual(tail_after_first, fixture.logic.logs[0].status.tail);

    // Decided but not yet applied: still waits for the applied point.
    fixture.logic.onDecision(0, 1, .{
        .state_id = plan1.slice,
        .decision = .confirmed,
    });
    try testing.expect((try fixture.logic.onChainTick(300)) == null);
    try testing.expectEqual(tail_after_first, fixture.logic.logs[0].status.tail);

    // Apply the first command with its successor; the next plan now starts
    // from the first command's applied slice.
    const nop = try fixture.logic.onMutation(0, .nop);
    fixture.logic.commitMutation(nop.slice(), 0, 0);
    try fixture.logic.applyBatch(0);
    coverTestStatus(&fixture.logic, 0);

    const seq2 = (try fixture.logic.onChainTick(400)).?;
    const plan2 = seq2.items[0];
    const op2 = try planLogOp(plan2);
    switch (op2) {
        .capture_compensate => |capture| {
            try testing.expectEqual(plan1.slice, capture.host_state_id);
            try testing.expectEqual(@as(u32, 1), capture.n);
        },
        else => return error.ExpectedCaptureCompensate,
    }
    try testing.expect(plan2.position > plan1.position);
}

test "at most one chain record per pass round-robins across two lost hosts" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedDirectSessions(&fixture, 1, 1);
    try seedDirectSessions(&fixture, 2, 1);
    try fixture.apply(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1);
    try fixture.apply(0, .{ .isolate = .{ .host_id = 2, .lost_host_state_id = 1 } }, 3);
    try testing.expect(fixture.logic.chainOf(1, 0) != null);
    try testing.expect(fixture.logic.chainOf(2, 0) != null);
    fixture.logic.carrier = .{};

    var last_lost: ?u8 = null;
    var planned_total: usize = 0;
    var round: usize = 0;
    while (round < 4) : (round += 1) {
        const seq = (try fixture.logic.onChainTick(100 + round)).?;
        try testing.expectEqual(@as(usize, 1), seq.len);
        const op = try planLogOp(seq.items[0]);
        const lost = switch (op) {
            .capture => |record| record.lost_host_id,
            .capture_finish => |record| record.lost_host_id,
            else => return error.ExpectedChainCommand,
        };
        if (last_lost) |previous| try testing.expect(lost != previous);
        last_lost = lost;
        planned_total += 1;
        try applyChainPlanStepped(&fixture, &seq);
    }
    try testing.expectEqual(@as(usize, 4), planned_total);
    try testing.expect(fixture.logic.chainOf(1, 0).?.finished);
    try testing.expect(fixture.logic.chainOf(2, 0).?.finished);
}

test "applied chain continues to finish after the isolated host reconnects" {
    var fixture: WideFixture = undefined;
    try fixture.init(1);
    defer fixture.deinit();

    try seedDirectSessions(&fixture, 0, 1);
    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 1 } }, 1);
    try testing.expect(fixture.logic.chainOf(0, 0) != null);
    fixture.logic.carrier = .{};

    // The isolated host is back: it is now the lowest reachable host, but the
    // already-applied chain stays with its capturer and continues.
    const reconnected = makeView(&.{ 0, 1, 2, 3, 4 }, &.{});
    try testing.expect((try fixture.logic.onSurvivorTick(reconnected, 10)) == null);

    const seq1 = (try fixture.logic.onChainTick(100)).?;
    const op1 = try planLogOp(seq1.items[0]);
    switch (op1) {
        .capture => |capture| try testing.expectEqual(@as(u8, 0), capture.lost_host_id),
        else => return error.ExpectedCapture,
    }
    try applyChainPlanStepped(&fixture, &seq1);

    const seq2 = (try fixture.logic.onChainTick(200)).?;
    const op2 = try planLogOp(seq2.items[0]);
    switch (op2) {
        .capture_finish => |finish| try testing.expectEqual(@as(u8, 0), finish.lost_host_id),
        else => return error.ExpectedCaptureFinish,
    }
    try applyChainPlanStepped(&fixture, &seq2);
    try testing.expect(fixture.logic.chainOf(0, 0).?.finished);
}

test "rejected isolation creates no chain and plans no capture" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try seedDirectSessions(&fixture, 1, 1);
    try fixture.place(0, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } }, 1, .rejected);
    try fixture.place(0, .nop, 2, .committed);
    try fixture.logic.applyBatch(0);
    coverTestStatus(&fixture.logic, 0);

    try testing.expect(fixture.logic.chainOf(1, 0) == null);
    const tail_before = fixture.logic.logs[0].status.tail;
    try testing.expect((try fixture.logic.onChainTick(100)) == null);
    try testing.expectEqual(tail_before, fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u32, 1), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());
}

fn countOperationalOp(events: []const CapturedEvent, op: []const u8) usize {
    var count: usize = 0;
    for (events) |*event| {
        if (!std.mem.eql(u8, event.eventName() orelse "", "isolation_operational")) continue;
        if (std.mem.eql(u8, event.text("op") orelse "", op)) count += 1;
    }
    return count;
}

fn fillOwnLogToBackpressure(fixture: anytype) !void {
    fixture.logic.carrier = .{};
    const log = &fixture.logic.logs[0];
    while (log.canAccept()) {
        const seq = try fixture.logic.onMutation(0, .nop);
        fixture.logic.commitMutation(seq.slice(), 0, 0);
    }
}

test "backpressured isolate plan retries with bounded pacing and deduplicated logs" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 1);
    try fillOwnLogToBackpressure(&fixture);
    const log = &fixture.logic.logs[0];
    const tail_before = log.status.tail;

    const view = makeView(&.{ 0, 2 }, &.{1});
    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    try testing.expectError(error.Backpressured, fixture.logic.onSurvivorTick(view, 10));
    try testing.expectEqual(tail_before, log.status.tail);

    var round: usize = 0;
    while (round < 12) : (round += 1) {
        const result = fixture.logic.onSurvivorTick(view, 20 + round);
        if (result) |maybe| {
            try testing.expect(maybe == null);
        } else |err| {
            try testing.expectEqual(error.Backpressured, err);
        }
    }
    try testing.expectEqual(tail_before, log.status.tail);
    try testing.expectEqual(@as(usize, 1), fixture.logic.isolation.targets.items.len);
    const target = &fixture.logic.isolation.targets.items[0];
    try testing.expect(target.backpressured);
    try testing.expect(target.retry_backoff_ticks != 0);
    try testing.expect(target.retry_backoff_ticks <= file.retry_backoff_cap);

    // Capacity returns: the pending target plans without waiting for the
    // backoff to expire, and no duplicate record was authored before it.
    log.cover(1);
    const seq = (try fixture.logic.onSurvivorTick(view, 100)).?;
    try testing.expectEqual(tail_before, seq.items[seq.len - 1].position);
    const op = try planLogOp(seq.items[seq.len - 1]);
    switch (op) {
        .isolate => |record| try testing.expectEqual(@as(u8, 1), record.host_id),
        else => return error.ExpectedIsolate,
    }
    fixture.logic.commitMutation(seq.slice(), 0, 0);
    try testing.expectEqual(tail_before + 1, log.status.tail);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);
    try testing.expectEqual(@as(usize, 1), countOperationalOp(events, "retry"));
    try testing.expectEqual(@as(usize, 1), countOperationalOp(events, "recovery"));
}

test "backpressured chain plan retries with bounded pacing and deduplicated logs" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 1);
    try file.isolate(&fixture, 0, 1, 1);
    fixture.logic.carrier = .{};
    try testing.expect(fixture.logic.chainOf(1, 0) != null);

    try fillOwnLogToBackpressure(&fixture);
    const log = &fixture.logic.logs[0];
    const tail_before = log.status.tail;

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    try testing.expectError(error.Backpressured, fixture.logic.onChainTick(100));
    try testing.expectEqual(tail_before, log.status.tail);

    var round: usize = 0;
    while (round < 12) : (round += 1) {
        const result = fixture.logic.onChainTick(200 + round);
        if (result) |maybe| {
            try testing.expect(maybe == null);
        } else |err| {
            try testing.expectEqual(error.Backpressured, err);
        }
    }
    try testing.expectEqual(tail_before, log.status.tail);
    try testing.expectEqual(@as(usize, 1), fixture.logic.isolation.chains.items.len);
    const drive = &fixture.logic.isolation.chains.items[0];
    try testing.expect(drive.backpressured);
    try testing.expect(drive.retry_backoff_ticks != 0);
    try testing.expect(drive.retry_backoff_ticks <= file.retry_backoff_cap);

    log.cover(1);
    const seq = (try fixture.logic.onChainTick(1000)).?;
    const plan = seq.items[seq.len - 1];
    try testing.expectEqual(tail_before, plan.position);
    const op = try planLogOp(plan);
    switch (op) {
        .capture => |record| {
            try testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(@as(u128, 1), record.host_state_id);
            try testing.expectEqual(@as(u32, 1), record.n);
        },
        else => return error.ExpectedCapture,
    }

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);
    try testing.expectEqual(@as(usize, 1), countOperationalOp(events, "retry"));
    try testing.expectEqual(@as(usize, 1), countOperationalOp(events, "recovery"));
}

test "rejected isolation re-proposes while the peer stays silent" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 1);
    const view = makeView(&.{ 0, 2 }, &.{1});
    const first = (try fixture.logic.onSurvivorTick(view, 10)).?;
    const first_plan = first.items[0];
    try testing.expectEqual(state.LogOpTag.isolate, first_plan.kind);
    fixture.logic.commitMutation(first.slice(), 0, 0);
    const log = &fixture.logic.logs[0];
    try testing.expectEqual(state.OpStatus.rejected, log.statusAt(first_plan.position).status);
    const tail_after_reject = log.status.tail;

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    // The first pass after rejection re-reads link/silence state and waits
    // for the next retry step before authoring again.
    try testing.expect((try fixture.logic.onSurvivorTick(view, 20)) == null);
    try testing.expectEqual(tail_after_reject, log.status.tail);
    const target = &fixture.logic.isolation.targets.items[0];
    try testing.expectEqual(@as(?u64, null), target.isolate_position);
    try testing.expect(target.proposal_rejected);

    // The peer is still silent and no isolation applied: re-propose once.
    const second = (try fixture.logic.onSurvivorTick(view, 30)).?;
    const second_plan = second.items[second.len - 1];
    try testing.expectEqual(tail_after_reject, second_plan.position);
    const op = try planLogOp(second_plan);
    switch (op) {
        .isolate => |record| {
            try testing.expectEqual(@as(u8, 1), record.host_id);
            try testing.expectEqual(@as(u128, 1), record.lost_host_state_id);
        },
        else => return error.ExpectedIsolate,
    }
    fixture.logic.commitMutation(second.slice(), 0, 0);
    try testing.expectEqual(tail_after_reject + 1, log.status.tail);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);
    try testing.expectEqual(@as(usize, 1), countOperationalOp(events, "retry"));
    try testing.expectEqual(@as(usize, 1), countOperationalOp(events, "recovery"));
}

test "rejected isolation is abandoned when a competing isolation won the epoch" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 1);
    const terminal = fixture.sets[1].state;
    const view = makeView(&.{ 0, 2 }, &.{1});
    const first = (try fixture.logic.onSurvivorTick(view, 10)).?;
    const first_plan = first.items[0];
    fixture.logic.commitMutation(first.slice(), 0, 0);
    const log = &fixture.logic.logs[0];
    try testing.expectEqual(state.OpStatus.rejected, log.statusAt(first_plan.position).status);
    const tail_after_reject = log.status.tail;

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    // The returning host's self-isolation wins the same epoch while the
    // survivor's proposal is rejected.
    try fixture.apply(2, .{ .isolate = .{ .host_id = 1, .lost_host_state_id = terminal } }, 1);
    try testing.expect(fixture.logic.chainOf(1, 0) != null);

    try testing.expect((try fixture.logic.onSurvivorTick(view, 20)) == null);
    try testing.expectEqual(tail_after_reject, log.status.tail);
    const target = &fixture.logic.isolation.targets.items[0];
    try testing.expect(target.abandoned);
    try testing.expectEqual(@as(?u64, null), target.isolate_position);

    // Later ticks keep the abandonment: no competing isolate is authored.
    try testing.expect((try fixture.logic.onSurvivorTick(view, 30)) == null);
    try testing.expectEqual(tail_after_reject, log.status.tail);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);
    try testing.expectEqual(@as(usize, 1), countOperationalOp(events, "abandonment"));
}

test "stale chain command falls back to the current applied point" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 1);
    try file.isolate(&fixture, 0, 1, 1);
    fixture.logic.carrier = .{};
    try testing.expect(fixture.logic.chainOf(1, 0) != null);

    const seq1 = (try fixture.logic.onChainTick(100)).?;
    const plan1 = seq1.items[seq1.len - 1];
    try testing.expectEqual(state.LogOpTag.capture, plan1.kind);
    fixture.logic.commitMutation(seq1.slice(), 0, 0);
    const log = &fixture.logic.logs[0];
    try testing.expectEqual(state.OpStatus.rejected, log.statusAt(plan1.position).status);
    const tail_after_reject = log.status.tail;

    const seq2 = (try fixture.logic.onChainTick(200)).?;
    const plan2 = seq2.items[seq2.len - 1];
    try testing.expectEqual(tail_after_reject, plan2.position);
    try testing.expect(plan2.slice != plan1.slice);
    const chain = fixture.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 0), chain.position);
    const op = try planLogOp(plan2);
    switch (op) {
        .capture => |record| {
            // The replacement command points at the chain's applied point,
            // not at the rejected plan's stale slice.
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(@as(u128, 1), record.host_state_id);
            try testing.expectEqual(@as(u32, 1), record.n);
        },
        else => return error.ExpectedCapture,
    }
    try testing.expectEqual(@as(usize, 1), fixture.logic.isolation.chains.items.len);
}

test "initiator loss mid-chain is adopted and finishes without duplicate captures" {
    var fixture: WideFixture = undefined;
    try fixture.init(1);
    defer fixture.deinit();

    try fixture.apply(4, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1);
    try fixture.apply(4, .{ .create = .{ .compensator = "marker", .payload = "b" } }, 3);
    try testing.expectEqual(@as(u32, 2), fixture.sets[4].order.len());
    const terminal = fixture.sets[4].state;

    // Host 1 observes the silent target before host 0 wins the isolation and
    // then fails.
    const before = makeView(&.{ 0, 1, 2, 3 }, &.{4});
    try testing.expect((try fixture.logic.onSurvivorTick(before, 5)) == null);
    try testing.expectEqual(@as(usize, 1), fixture.logic.isolation.targets.items.len);
    try fixture.apply(0, .{ .isolate = .{ .host_id = 4, .lost_host_state_id = terminal } }, 1);
    try testing.expect(fixture.logic.chainOf(4, 0) != null);
    const initial_chain = fixture.logic.chainOf(4, 0).?;
    try testing.expectEqual(@as(u8, 0), initial_chain.last_host);
    try testing.expectEqual(@as(u128, 1), initial_chain.last_state);
    fixture.logic.carrier = .{};

    // Host 0 authored the isolation and then failed; host 1 is the lowest
    // remaining non-silent survivor and adopts from the applied point.
    const after = makeView(&.{ 1, 2, 3 }, &.{4});
    try testing.expect((try fixture.logic.onSurvivorTick(after, 10)) == null);
    const target = fixture.logic.isolation.targets.items[0];
    try testing.expectEqual(file.SurvivorRole.adopter, target.role);
    try testing.expectEqual(@as(?u8, 1), target.elected_host);

    const seq1 = (try fixture.logic.onChainTick(100)).?;
    const plan1 = seq1.items[seq1.len - 1];
    const op1 = try planLogOp(plan1);
    switch (op1) {
        .capture => |record| {
            try testing.expectEqual(@as(u8, 4), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(@as(u128, 1), record.host_state_id);
            try testing.expectEqual(@as(u32, 2), record.n);
        },
        else => return error.ExpectedCapture,
    }
    try applyChainPlanStepped(&fixture, &seq1);
    const moved = fixture.logic.chainOf(4, 0).?;
    try testing.expectEqual(@as(u8, 1), moved.last_host);
    try testing.expectEqual(@as(u32, 2), moved.position);
    try testing.expectEqual(@as(u32, 2), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[4].order.len());

    const seq2 = (try fixture.logic.onChainTick(200)).?;
    const plan2 = seq2.items[seq2.len - 1];
    const op2 = try planLogOp(plan2);
    switch (op2) {
        .capture_finish => |finish| {
            try testing.expectEqual(@as(u8, 4), finish.lost_host_id);
            try testing.expectEqual(@as(u8, 1), finish.host_id);
            try testing.expectEqual(moved.last_state, finish.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try applyChainPlanStepped(&fixture, &seq2);
    try testing.expect(fixture.logic.chainOf(4, 0).?.finished);
    try testing.expectEqual(@as(u32, 2), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(u32, 0), fixture.sets[4].order.len());

    // No duplicate capture and no rewritten isolation on the adopter's log.
    var reg = fixture.logic.logs[1].registry.iterator();
    try testing.expect(reg.next() == null);
}

test "two silent targets progress as independent chains round-robin" {
    var fixture: WideFixture = undefined;
    try fixture.init(0);
    defer fixture.deinit();

    try fixture.apply(1, .{ .create = .{ .compensator = "marker", .payload = "a" } }, 1);
    try fixture.apply(3, .{ .create = .{ .compensator = "marker", .payload = "b" } }, 1);
    fixture.logic.carrier = .{};
    const view = makeView(&.{ 0, 2, 4 }, &.{ 1, 3 });

    const iso1 = (try fixture.logic.onSurvivorTick(view, 10)).?;
    try testing.expectEqual(state.LogOpTag.isolate, iso1.items[iso1.len - 1].kind);
    try applyChainPlanStepped(&fixture, &iso1);
    try testing.expect(fixture.logic.chainOf(1, 0) != null);

    const iso2 = (try fixture.logic.onSurvivorTick(view, 20)).?;
    try testing.expectEqual(state.LogOpTag.isolate, iso2.items[iso2.len - 1].kind);
    try applyChainPlanStepped(&fixture, &iso2);
    try testing.expect(fixture.logic.chainOf(3, 0) != null);
    fixture.logic.carrier = .{};

    const seq1 = (try fixture.logic.onChainTick(100)).?;
    const lost1 = switch (try planLogOp(seq1.items[seq1.len - 1])) {
        .capture => |record| record.lost_host_id,
        else => return error.ExpectedCapture,
    };
    try applyChainPlanStepped(&fixture, &seq1);

    const seq2 = (try fixture.logic.onChainTick(200)).?;
    const lost2 = switch (try planLogOp(seq2.items[seq2.len - 1])) {
        .capture => |record| record.lost_host_id,
        else => return error.ExpectedCapture,
    };
    try testing.expect(lost1 != lost2);
    try applyChainPlanStepped(&fixture, &seq2);

    // Both independent chains reach capture_finish.
    var round: usize = 0;
    while (round < 2) : (round += 1) {
        const seq = (try fixture.logic.onChainTick(300 + round)).?;
        switch (try planLogOp(seq.items[seq.len - 1])) {
            .capture_finish => {},
            else => return error.ExpectedCaptureFinish,
        }
        try applyChainPlanStepped(&fixture, &seq);
    }
    try testing.expect(fixture.logic.chainOf(1, 0).?.finished);
    try testing.expect(fixture.logic.chainOf(3, 0).?.finished);
}

/// Restores `source`'s snapshotted data sets and consensus sections into a
/// fresh `target` driver, keeping the target's chain-drive gate closed until
/// the caller runs the survivor recovery scan.
fn restoreSnapshotsInto(target: anytype, source: anytype) !void {
    target.logic.beginRecovery();
    for (0..source.sets.len) |host| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const persisted = try source.ctrl.cloneLogPersisted(
            source.logic.logs,
            @intCast(host),
            arena.allocator(),
        );
        var dump: std.ArrayList(u8) = .empty;
        defer dump.deinit(testing.allocator);
        try source.ctrl.dumpIndexState(&source.sets[host], &persisted, &dump);

        var loaded = try target.ctrl.loadIndexState(dump.items);
        target.ctrl.deinitIndexState(&target.sets[host]);
        target.sets[host] = loaded.st;
        target.sets[host].state = source.sets[host].state;
        target.ctrl.installLogPersisted(
            target.logic.logs,
            @intCast(host),
            &loaded.log,
        ) catch |err| {
            target.ctrl.freeLogPersisted(&loaded.log);
            return err;
        };
        target.ctrl.freeLogPersisted(&loaded.log);
    }
}

test "restored unfinished chain resumes at moved position and skips captured sessions and queue entries" {
    var source: file.ClusterFixture = undefined;
    try source.init();
    defer source.deinit();

    // Two active sessions and two queued entries on the lost host.
    try file.seedSessions(&source, 1, 4);
    _ = try file.queueBeforeIsolation(&source, 3, 0x33);
    const queued_b = try file.queueBeforeIsolation(&source, 4, 0x44);
    try testing.expectEqual(@as(u32, 2), source.sets[1].order.len());
    try testing.expectEqual(@as(usize, 2), source.sets[1].replay_queue.count());
    try file.isolate(&source, 0, 1, queued_b);
    source.logic.carrier = .{};

    // Apply the first capture and one of the two capture_compensate entries.
    const capture_seq = (try source.logic.onChainTick(100)).?;
    try applyChainPlanStepped(&source, &capture_seq);
    const chain_after_capture = source.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 2), chain_after_capture.position);
    try testing.expectEqual(@as(usize, 2), source.sets[0].replay_queue.count());
    const capture_slice = chain_after_capture.last_state;

    try source.place(0, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = capture_slice,
        .n = 1,
    } }, 5, .committed);
    try source.place(0, .nop, 6, .committed);
    _ = try source.logic.onBatchEnd(0);
    coverTestStatus(&source.logic, 0);
    const moved = source.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 3), moved.position);
    try testing.expectEqual(@as(usize, 1), source.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 3), source.sets[0].replay_queue.count());
    try testing.expectEqual(@as(u32, 0), source.sets[1].order.len());
    const moved_last_state = moved.last_state;

    var target: file.ClusterFixture = undefined;
    try target.init();
    defer target.deinit();
    try restoreSnapshotsInto(&target, &source);

    // The restored chain is gated closed until the survivor recovery pass.
    try testing.expect((try target.logic.onChainTick(200)) == null);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);

    const view = makeView(&.{ 0, 2 }, &.{1});
    try testing.expect(try target.logic.resumeRecoveredChains(view, 200));
    try testing.expectEqual(@as(usize, 1), target.logic.isolation.chains.items.len);
    try testing.expect(target.logic.isolation.chains.items[0].recovered);
    try testing.expectEqual(@as(usize, 1), target.logic.isolation.targets.items.len);

    const restored = target.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 3), restored.position);
    try testing.expectEqual(@as(u8, 0), restored.last_host);
    try testing.expectEqual(moved_last_state, restored.last_state);
    try testing.expectEqual(@as(u32, 0), target.sets[1].order.len());
    try testing.expectEqual(@as(usize, 1), target.sets[1].replay_queue.count());

    // The next command is the remaining compensate with the recorded queue
    // count, pointing at the recovered last applied position, never at the
    // isolate and never recapturing already-moved entries.
    const seq = (try target.logic.onChainTick(300)).?;
    const op = try planLogOp(seq.items[seq.len - 1]);
    switch (op) {
        .capture_compensate => |record| {
            try testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(moved_last_state, record.host_state_id);
            try testing.expectEqual(@as(u32, 1), record.n);
        },
        else => return error.ExpectedCaptureCompensate,
    }
    target.logic.commitMutation(seq.slice(), 2, 0);
    try testing.expectEqual(@as(u64, 2), target.logic.logs[0].status.tail);
    const authored = target.logic.logs[0].entry(1);
    try testing.expectEqual(state.LogOpTag.capture_compensate, authored.kind);
}

test "restored isolation before any capture resumes with the first capture command" {
    var source: file.ClusterFixture = undefined;
    try source.init();
    defer source.deinit();

    try file.seedSessions(&source, 1, 2);
    try file.isolate(&source, 0, 1, 2);
    source.logic.carrier = .{};
    const chain = source.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 0), chain.position);
    const isolate_state = chain.last_state;

    var target: file.ClusterFixture = undefined;
    try target.init();
    defer target.deinit();
    try restoreSnapshotsInto(&target, &source);

    const view = makeView(&.{ 0, 2 }, &.{1});
    try testing.expect(try target.logic.resumeRecoveredChains(view, 10));
    try testing.expectEqual(@as(usize, 1), target.logic.isolation.chains.items.len);
    try testing.expectEqual(@as(usize, 1), target.logic.logs[0].registry.count());

    const seq = (try target.logic.onChainTick(100)).?;
    const op = try planLogOp(seq.items[seq.len - 1]);
    switch (op) {
        .capture => |record| {
            try testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(isolate_state, record.host_state_id);
            try testing.expectEqual(@as(u32, 2), record.n);
        },
        else => return error.ExpectedCapture,
    }
    // No isolate was rewritten on the restarted survivor.
    target.logic.commitMutation(seq.slice(), 2, 0);
    try testing.expectEqual(@as(u64, 2), target.logic.logs[0].status.tail);
    try testing.expectEqual(state.LogOpTag.capture, target.logic.logs[0].entry(1).kind);
}

test "restored mid-capture_compensate resumes with the remaining queue count" {
    var source: file.ClusterFixture = undefined;
    try source.init();
    defer source.deinit();

    try file.seedSessions(&source, 1, 3);
    _ = try file.queueBeforeIsolation(&source, 1, 0x11);
    _ = try file.queueBeforeIsolation(&source, 2, 0x22);
    _ = try file.queueBeforeIsolation(&source, 3, 0x33);
    try testing.expectEqual(@as(usize, 3), source.sets[1].replay_queue.count());
    const terminal = source.sets[1].state;
    try file.isolate(&source, 0, 1, terminal);
    source.logic.carrier = .{};

    // One compensate command has taken one of the three queue entries.
    const chain_before = source.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u128, 1), chain_before.last_state);
    try source.place(0, .{ .capture_compensate = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = chain_before.last_state,
        .n = 1,
    } }, 3, .committed);
    try source.place(0, .nop, 4, .committed);
    _ = try source.logic.onBatchEnd(0);
    coverTestStatus(&source.logic, 0);
    const after_one = source.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 1), after_one.position);
    try testing.expectEqual(@as(usize, 2), source.sets[1].replay_queue.count());
    const point = after_one.last_state;

    var target: file.ClusterFixture = undefined;
    try target.init();
    defer target.deinit();
    try restoreSnapshotsInto(&target, &source);

    const view = makeView(&.{ 0, 2 }, &.{1});
    try testing.expect(try target.logic.resumeRecoveredChains(view, 10));
    try testing.expectEqual(@as(usize, 2), target.sets[1].replay_queue.count());

    const seq = (try target.logic.onChainTick(200)).?;
    const op = try planLogOp(seq.items[seq.len - 1]);
    switch (op) {
        .capture_compensate => |record| {
            try testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(point, record.host_state_id);
            try testing.expectEqual(@as(u32, 2), record.n);
        },
        else => return error.ExpectedCaptureCompensate,
    }
    try applyChainPlanStepped(&target, &seq);
    const finished_queue = target.logic.chainOf(1, 0).?;
    try testing.expectEqual(@as(u32, 3), finished_queue.position);
    try testing.expectEqual(@as(usize, 0), target.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 3), target.sets[0].replay_queue.count());
}

test "restored finished chain drives nothing and emits no duplicate isolation_finish" {
    var source: file.ClusterFixture = undefined;
    try source.init();
    defer source.deinit();

    try file.seedSessions(&source, 1, 1);
    try file.isolate(&source, 0, 1, 1);
    source.logic.carrier = .{};
    const seq = (try source.logic.onChainTick(100)).?;
    try applyChainPlanStepped(&source, &seq);
    const seq_finish = (try source.logic.onChainTick(200)).?;
    try applyChainPlanStepped(&source, &seq_finish);
    try testing.expect(source.logic.chainOf(1, 0).?.finished);

    var target: file.ClusterFixture = undefined;
    try target.init();
    defer target.deinit();
    try restoreSnapshotsInto(&target, &source);

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    const view = makeView(&.{ 0, 2 }, &.{1});
    try testing.expect(try target.logic.resumeRecoveredChains(view, 300));
    try testing.expectEqual(@as(usize, 0), target.logic.isolation.chains.items.len);
    try testing.expect(target.logic.chainOf(1, 0).?.finished);
    const tail_before = target.logic.logs[0].status.tail;
    try testing.expect((try target.logic.onChainTick(400)) == null);
    try testing.expectEqual(tail_before, target.logic.logs[0].status.tail);
    // GC remains the existing behavior: a finished chain with horizon below
    // it is collected without emitting a finish event.
    target.logic.collectChains();

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);
    var isolation_finishes: usize = 0;
    for (events) |*event| {
        if (std.mem.eql(u8, event.eventName() orelse "", "isolation_finish")) {
            isolation_finishes += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), isolation_finishes);
}

test "non-elected survivor does not resume a restored chain" {
    var source: file.ClusterFixture = undefined;
    try source.init();
    defer source.deinit();

    try file.seedSessions(&source, 2, 1);
    try file.isolate(&source, 0, 2, 1);
    source.logic.carrier = .{};

    var target: file.ClusterFixture = undefined;
    try target.initAsHost(1024, 1);
    defer target.deinit();
    try restoreSnapshotsInto(&target, &source);

    // Host 0 is reachable and is the lowest non-silent survivor; host 1 is an
    // observer and must not author chain records for the restored chain.
    const view = makeView(&.{ 0, 1 }, &.{2});
    try testing.expect(try target.logic.resumeRecoveredChains(view, 10));
    try testing.expectEqual(@as(usize, 0), target.logic.isolation.chains.items.len);
    try testing.expectEqual(@as(usize, 1), target.logic.isolation.targets.items.len);
    const observed = target.logic.isolation.targets.items[0];
    try testing.expectEqual(file.SurvivorRole.observer, observed.role);
    try testing.expectEqual(@as(?u8, 0), observed.elected_host);

    const tail_before = target.logic.logs[1].status.tail;
    try testing.expect((try target.logic.onChainTick(100)) == null);
    try testing.expectEqual(tail_before, target.logic.logs[1].status.tail);
    var reg = target.logic.logs[1].registry.iterator();
    try testing.expect(reg.next() == null);
}

test "recovered chain resumption waits for snapshot recovery and link readiness ordering" {
    var source: file.ClusterFixture = undefined;
    try source.init();
    defer source.deinit();

    try file.seedSessions(&source, 1, 1);
    try file.isolate(&source, 0, 1, 1);
    source.logic.carrier = .{};

    var target: file.ClusterFixture = undefined;
    try target.init();
    defer target.deinit();

    // Link readiness is absent before any snapshot is loaded: the scan does
    // not complete and the gate stays closed.
    target.logic.beginRecovery();
    const own_only = makeView(&.{0}, &.{1});
    try testing.expect(!try target.logic.resumeRecoveredChains(own_only, 10));
    try testing.expect(!target.logic.recoveryDone());

    try restoreSnapshotsInto(&target, &source);
    try testing.expect(!target.logic.recoveryDone());
    try testing.expect((try target.logic.onChainTick(20)) == null);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);

    // Snapshot is installed but links are still not ready for quorum: no
    // resumption and no planning yet.
    try testing.expect(!try target.logic.resumeRecoveredChains(own_only, 30));
    try testing.expectEqual(@as(usize, 0), target.logic.isolation.chains.items.len);
    try testing.expect((try target.logic.onChainTick(40)) == null);
    try testing.expectEqual(@as(u64, 1), target.logic.logs[0].status.tail);

    // Links reach quorum; the recovery scan resumes the chain and the planner
    // may author from the restored applied point.
    const ready = makeView(&.{ 0, 2 }, &.{1});
    try testing.expect(try target.logic.resumeRecoveredChains(ready, 50));
    try testing.expect(target.logic.recoveryDone());
    const seq = (try target.logic.onChainTick(60)).?;
    const op = try planLogOp(seq.items[seq.len - 1]);
    switch (op) {
        .capture => |record| try testing.expectEqual(@as(u32, 1), record.n),
        else => return error.ExpectedCapture,
    }
}

test "recover path restores an unfinished chain behind the recovery gate" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Build a WAL tail with an applied isolation on host 0 and a committed
    // session on host 1.
    var body_iso: [cluster_transport.FRAME_CAP]u8 = undefined;
    var body_nop: [cluster_transport.FRAME_CAP]u8 = undefined;
    var body_create: [cluster_transport.FRAME_CAP]u8 = undefined;
    const committed = [_]u8{1};
    const iso_records = [_]file.RecoveryRecord{
        try file.recoveryRecord(
            .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } },
            1,
            .{ .start_state_idx = 1, .no_of_decisions = 1, .decisions = &committed },
            &body_iso,
        ),
        try file.recoveryRecord(.nop, 2, null, &body_nop),
    };
    const lost_records = [_]file.RecoveryRecord{
        try file.recoveryRecord(
            .{ .create = .{ .compensator = "marker", .payload = "x" } },
            1,
            .{ .start_state_idx = 1, .no_of_decisions = 1, .decisions = &committed },
            &body_create,
        ),
        try file.recoveryRecord(.nop, 2, null, &body_nop),
    };
    var frontier = [_]u128{ 64, 64, 64 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 64, &frontier);

    try fixture.logic.recover(&[_]file.RecoveryTail{
        .{ .host = 0, .records = &iso_records },
        .{ .host = 1, .records = &lost_records },
    });
    try testing.expect(fixture.logic.chainOf(1, 0) != null);
    try testing.expectEqual(@as(u32, 0), fixture.logic.chainOf(1, 0).?.position);
    try testing.expect(!fixture.logic.recoveryDone());
    const tail_before = fixture.logic.logs[0].status.tail;
    try testing.expect((try fixture.logic.onChainTick(100)) == null);
    try testing.expectEqual(tail_before, fixture.logic.logs[0].status.tail);

    const view = makeView(&.{ 0, 2 }, &.{1});
    try testing.expect(try fixture.logic.resumeRecoveredChains(view, 200));
    const seq = (try fixture.logic.onChainTick(300)).?;
    const op = try planLogOp(seq.items[seq.len - 1]);
    switch (op) {
        .capture => |record| {
            try testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try testing.expectEqual(@as(u32, 1), record.n);
        },
        else => return error.ExpectedCapture,
    }
}

/// Queues one active session of `host` with an absolute due time through the
/// existing repeat enqueue path, returning the slice the record consumed.
fn queueOnHost(fixture: *file.ClusterFixture, host: u8, id: u128, due: u64) !u128 {
    const slice = fixture.sets[host].state + 1;
    try fixture.apply(host, .{ .repeat = .{
        .session_id = id,
        .retry_time = due,
        .attempted = false,
    } }, slice);
    return slice;
}

/// Applies a self-authored isolation on `own`'s own log at the current
/// terminal slice. The chain lives in `own`'s log, so ownership derives the
/// self-authored predicate without any persisted field.
fn selfAuthoredIsolate(fixture: *file.ClusterFixture, own: u8, terminal: u128) !u128 {
    const isolate_slice = terminal + 100;
    try fixture.apply(own, .{ .isolate = .{
        .host_id = own,
        .lost_host_state_id = terminal,
    } }, isolate_slice);
    try testing.expect(fixture.logic.isSelfAuthoredChain(own, state.epochOf(terminal)));
    fixture.logic.carrier = .{};
    return isolate_slice;
}

test "self-authored planner captures order then finishes and never compensates" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 0, 3);
    // One session is already queued before the own isolation; its blob must
    // survive every self-authored chain step byte for byte.
    const due_pre: u64 = 0x33;
    _ = try queueOnHost(&fixture, 0, 3, due_pre);
    try testing.expectEqual(@as(u32, 2), fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
    const pre_blob = (try fixture.sets[0].replay_queue.peek()).?;
    const pre_bytes = try testing.allocator.dupe(u8, pre_blob);
    defer testing.allocator.free(pre_bytes);

    const terminal = fixture.sets[0].state;
    const isolate_slice = try selfAuthoredIsolate(&fixture, 0, terminal);
    const chain = fixture.logic.chainOf(0, 0).?;
    try testing.expectEqual(isolate_slice, chain.last_state);
    try testing.expect(!chain.finished);

    const delay_ns: u64 = @intCast(fixture.cfg.compensation_delay.value());
    const now: u64 = 1_234_567_890;
    const seq1 = (try fixture.logic.onChainTick(now)).?;
    const plan1 = seq1.items[seq1.len - 1];
    const op1 = try planLogOp(plan1);
    switch (op1) {
        .capture => |capture| {
            try testing.expectEqual(@as(u8, 0), capture.lost_host_id);
            try testing.expectEqual(@as(u8, 0), capture.host_id);
            try testing.expectEqual(@as(u128, isolate_slice), capture.host_state_id);
            try testing.expectEqual(@as(u32, 2), capture.n);
            try testing.expectEqual(now +% delay_ns, capture.retry_time);
        },
        else => return error.ExpectedCapture,
    }
    try applyPlannedSelfChain(&fixture, &seq1);

    try testing.expectEqual(@as(u32, 0), fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 3), fixture.sets[0].replay_queue.count());
    const kept = (try fixture.sets[0].replay_queue.peek()).?;
    try testing.expectEqualSlices(u8, pre_bytes, kept);
    try testing.expectEqual(due_pre, std.mem.readInt(u64, kept[replay_queue.RETRY_TIME_OFF..][0..8], .little));

    // The own order list is empty while the own replay queue still holds the
    // pre-existing blob and the two just-captured blobs: the planner must
    // choose finish, never compensate.
    const seq2 = (try fixture.logic.onChainTick(now + 500)).?;
    const plan2 = seq2.items[seq2.len - 1];
    const op2 = try planLogOp(plan2);
    switch (op2) {
        .capture_finish => |finish| {
            try testing.expectEqual(@as(u8, 0), finish.lost_host_id);
            try testing.expectEqual(@as(u8, 0), finish.host_id);
            try testing.expectEqual(plan1.slice, finish.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try applyPlannedSelfChain(&fixture, &seq2);
    try testing.expect(fixture.logic.chainOf(0, 0).?.finished);

    // Drain the queue: the pre-existing blob is unchanged and due first; the
    // captured blobs carry the stamped plan due time in order.
    const first = (try fixture.sets[0].replay_queue.pop()).?;
    defer testing.allocator.free(first);
    try testing.expectEqualSlices(u8, pre_bytes, first);
    try testing.expectEqual(due_pre, std.mem.readInt(u64, first[replay_queue.RETRY_TIME_OFF..][0..8], .little));

    var want: u128 = 1;
    while (want <= 2) : (want += 1) {
        const blob = (try fixture.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(blob);
        try testing.expectEqual(
            now +% delay_ns,
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );
        const sd = try file.blobSession(&fixture.ctrl, blob);
        defer file.freeSessionData(sd);
        try testing.expectEqual(want, sd.original_id);
    }
}

test "survivor planner keeps capture, compensate, finish order" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    const queued = try file.queueBeforeIsolation(&fixture, 2, 0x33);
    try file.isolate(&fixture, 0, 1, queued);
    fixture.logic.carrier = .{};
    try testing.expect(!fixture.logic.isSelfAuthoredChain(1, 0));

    const seq1 = (try fixture.logic.onChainTick(100)).?;
    const plan1 = seq1.items[seq1.len - 1];
    switch (try planLogOp(plan1)) {
        .capture => |record| {
            try testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(@as(u32, 1), record.n);
        },
        else => return error.ExpectedCapture,
    }
    try applyChainPlanStepped(&fixture, &seq1);

    const seq2 = (try fixture.logic.onChainTick(200)).?;
    const plan2 = seq2.items[seq2.len - 1];
    switch (try planLogOp(plan2)) {
        .capture_compensate => |record| {
            try testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(plan1.slice, record.host_state_id);
            try testing.expectEqual(@as(u32, 1), record.n);
        },
        else => return error.ExpectedCaptureCompensate,
    }
    try applyChainPlanStepped(&fixture, &seq2);

    const seq3 = (try fixture.logic.onChainTick(300)).?;
    const plan3 = seq3.items[seq3.len - 1];
    switch (try planLogOp(plan3)) {
        .capture_finish => |record| {
            try testing.expectEqual(@as(u8, 1), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(plan2.slice, record.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try applyChainPlanStepped(&fixture, &seq3);
    try testing.expect(fixture.logic.chainOf(1, 0).?.finished);
}

test "self-authored capture_finish admitted with non-empty own queue and rejected on survivor chain" {
    // Self-authored chain: empty order list, non-empty own replay queue.
    var own_fixture: file.ClusterFixture = undefined;
    try own_fixture.init();
    defer own_fixture.deinit();

    try file.seedSessions(&own_fixture, 0, 1);
    _ = try selfAuthoredIsolate(&own_fixture, 0, own_fixture.sets[0].state);
    const own_capture = (try own_fixture.logic.onChainTick(1_000)).?;
    const own_capture_slice = own_capture.items[own_capture.len - 1].slice;
    try applyPlannedSelfChain(&own_fixture, &own_capture);
    try testing.expectEqual(@as(u32, 0), own_fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 1), own_fixture.sets[0].replay_queue.count());

    const own_finish = file.ChainCommand{
        .kind = .capture_finish,
        .lost_host = 0,
        .host_id = 0,
        .host_state_id = own_capture_slice,
        .n = 0,
    };
    try file.expectVerdict(.confirmed, own_fixture.logic.voteCapture(2, 1, own_finish));
    const own_finish_slice = own_fixture.sets[0].state + 5;
    try own_fixture.logic.applyChainCommand(0, own_finish_slice, own_finish, true);
    try testing.expect(own_fixture.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(usize, 1), own_fixture.sets[0].replay_queue.count());

    // Survivor-driven chain with the same empty order and non-empty queue
    // still rejects finish.
    var survivor_fixture: file.ClusterFixture = undefined;
    try survivor_fixture.init();
    defer survivor_fixture.deinit();

    try file.seedSessions(&survivor_fixture, 1, 1);
    const queued = try file.queueBeforeIsolation(&survivor_fixture, 1, 0x33);
    try file.isolate(&survivor_fixture, 0, 1, queued);
    try testing.expect(!survivor_fixture.logic.isSelfAuthoredChain(1, 0));
    try testing.expectEqual(@as(u32, 0), survivor_fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 1), survivor_fixture.sets[1].replay_queue.count());

    const survivor_chain = survivor_fixture.logic.chainOf(1, 0).?;
    const survivor_finish = file.ChainCommand{
        .kind = .capture_finish,
        .lost_host = 1,
        .host_id = 0,
        .host_state_id = survivor_chain.last_state,
        .n = 0,
    };
    try file.expectVerdict(.rejected_you_are_late, survivor_fixture.logic.voteCapture(2, 1, survivor_finish));
    try testing.expectError(
        error.CorruptInput,
        survivor_fixture.logic.applyChainCommand(0, 5, survivor_finish, true),
    );
}

test "self-authored capture_finish requires an empty order list" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 0, 1);
    const terminal = fixture.sets[0].state;
    const isolate_slice = try selfAuthoredIsolate(&fixture, 0, terminal);
    try testing.expectEqual(@as(u32, 1), fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());

    const finish = file.ChainCommand{
        .kind = .capture_finish,
        .lost_host = 0,
        .host_id = 0,
        .host_state_id = isolate_slice,
        .n = 0,
    };
    try file.expectVerdict(.rejected_you_are_late, fixture.logic.voteCapture(2, 1, finish));
    try testing.expectError(error.CorruptInput, fixture.logic.applyChainCommand(0, 102, finish, true));

    // The apply admission gate refuses a committed finish while the order
    // list is non-empty even with an empty replay queue.
    const finish_slice = fixture.sets[0].state + 10;
    const applied_before = fixture.logic.logs[0].applied_head;
    try fixture.place(0, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 0,
        .host_state_id = isolate_slice,
    } }, finish_slice, .committed);
    try fixture.place(0, .nop, finish_slice + 1, .committed);
    try fixture.logic.applyBatch(0);
    try testing.expectEqual(applied_before, fixture.logic.logs[0].applied_head);
    try testing.expect(!fixture.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(u32, 1), fixture.sets[0].order.len());
}

test "self-authored chain finalizes once with non-empty replay queue and no session loss" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 0, 4);
    fixture.logic.beginRestart(0);
    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    const terminal = fixture.sets[0].state;
    const isolate_slice = try selfAuthoredIsolate(&fixture, 0, terminal);
    try testing.expectEqual(@as(u8, 0), fixture.logic.chainOf(0, 0).?.last_host);
    try testing.expectEqual(isolate_slice, fixture.logic.chainOf(0, 0).?.last_state);
    fixture.logic.restartIsolateSucceeded();
    try testing.expectEqual(file.RestartPhase.finalizing, fixture.logic.restartPhase());

    const delay_ns: u64 = @intCast(fixture.cfg.compensation_delay.value());
    const now: u64 = 2_000_000_000;
    const capture_seq = (try fixture.logic.onChainTick(now)).?;
    const capture_plan = capture_seq.items[capture_seq.len - 1];
    switch (try planLogOp(capture_plan)) {
        .capture => |record| {
            try testing.expectEqual(@as(u32, 4), record.n);
            try testing.expectEqual(now +% delay_ns, record.retry_time);
        },
        else => return error.ExpectedCapture,
    }
    try applyPlannedSelfChain(&fixture, &capture_seq);
    try testing.expectEqual(@as(u32, 0), fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(usize, 4), fixture.sets[0].replay_queue.count());

    const finish_seq = (try fixture.logic.onChainTick(now + 500)).?;
    const finish_plan = finish_seq.items[finish_seq.len - 1];
    switch (try planLogOp(finish_plan)) {
        .capture_finish => |record| {
            try testing.expectEqual(capture_plan.slice, record.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try applyPlannedSelfChain(&fixture, &finish_seq);

    // Finalization ran once through apply, reset the own log for the new
    // epoch, and entered operational.
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u64, 0), fixture.logic.logs[0].applied_head);
    const chain = fixture.logic.chainOf(0, 0).?;
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u32, 4), chain.position);
    try testing.expectEqual(@as(u32, 0), fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(usize, 4), fixture.sets[0].replay_queue.count());

    // All four old-epoch sessions are in the own queue exactly once, due at
    // now + compensation_delay, with retry_count untouched.
    var seen: [5]bool = @splat(false);
    var popped: usize = 0;
    while (popped < 4) : (popped += 1) {
        const blob = (try fixture.sets[0].replay_queue.pop()).?;
        defer testing.allocator.free(blob);
        try testing.expectEqual(
            now +% delay_ns,
            std.mem.readInt(u64, blob[replay_queue.RETRY_TIME_OFF..][0..8], .little),
        );
        const sd = try file.blobSession(&fixture.ctrl, blob);
        defer file.freeSessionData(sd);
        try testing.expectEqual(@as(u32, 0), sd.retry_count);
        try testing.expect(sd.original_id >= 1 and sd.original_id <= 4);
        try testing.expect(!seen[@intCast(sd.original_id)]);
        seen[@intCast(sd.original_id)] = true;
    }
    try testing.expect(seen[1] and seen[2] and seen[3] and seen[4]);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());

    // User operations are admitted again, and an already-operational host
    // does not reset the fresh log on a repeated finalization call.
    const admission = try fixture.logic.admit(0, .{
        .create = .{ .compensator = "marker", .payload = "fresh" },
    });
    try testing.expect(admission == .ok);
    const fresh = try fixture.logic.onMutation(0, .nop);
    fixture.logic.commitMutation(fresh.slice(), 0, 0);
    try testing.expectEqual(@as(u64, 2), fixture.logic.logs[0].status.tail);
    fixture.logic.restartFinalized();
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expectEqual(@as(u64, 2), fixture.logic.logs[0].status.tail);
}

test "survivor finish ends wait branches without self-authored finalization" {
    // Phase finalizing: a survivor chain finish must not act as the own
    // fast-restart finalization.
    var finalizing: file.ClusterFixture = undefined;
    try finalizing.initAsHost(1024, 1);
    defer finalizing.deinit();

    try finalizing.apply(1, .{ .create = .{ .compensator = "marker", .payload = "x" } }, 1);
    const closed_id = finalizing.sets[1].state;
    try finalizing.apply(1, .{ .close = .{ .session_id = closed_id } }, 2);
    const terminal = finalizing.sets[1].state;
    try finalizing.apply(0, .{ .isolate = .{
        .host_id = 1,
        .lost_host_state_id = terminal,
    } }, 1);
    try testing.expect(!finalizing.logic.isSelfAuthoredChain(1, 0));
    finalizing.logic.beginRestart(1);
    finalizing.logic.restartIsolateSucceeded();
    try testing.expectEqual(file.RestartPhase.finalizing, finalizing.logic.restartPhase());
    const own_tail_before = finalizing.logic.logs[1].status.tail;
    finalizing.logic.carrier = .{};
    try finalizing.apply(0, .{ .capture_finish = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
    } }, 3);
    try testing.expect(finalizing.logic.chainOf(1, 0).?.finished);
    try testing.expectEqual(file.RestartPhase.finalizing, finalizing.logic.restartPhase());
    try testing.expectEqual(own_tail_before, finalizing.logic.logs[1].status.tail);

    // Phase awaiting_capture: the same survivor finish ends the wait branch
    // through restartCaptureFinish and resets the lost host's own log.
    var waiting: file.ClusterFixture = undefined;
    try waiting.initAsHost(1024, 1);
    defer waiting.deinit();

    try waiting.apply(1, .{ .create = .{ .compensator = "marker", .payload = "x" } }, 1);
    const waiting_id = waiting.sets[1].state;
    try waiting.apply(1, .{ .close = .{ .session_id = waiting_id } }, 2);
    const waiting_terminal = waiting.sets[1].state;
    try waiting.apply(0, .{ .isolate = .{
        .host_id = 1,
        .lost_host_state_id = waiting_terminal,
    } }, 1);
    try testing.expect(!waiting.logic.isSelfAuthoredChain(1, 0));
    waiting.logic.beginRestart(1);
    waiting.logic.restartIsolateFailed();
    try testing.expectEqual(file.RestartPhase.awaiting_capture, waiting.logic.restartPhase());
    const survivor_tail_before = waiting.logic.logs[0].status.tail;
    waiting.logic.carrier = .{};
    try waiting.apply(0, .{ .capture_finish = .{
        .lost_host_id = 1,
        .host_id = 0,
        .host_state_id = 1,
    } }, 3);
    try testing.expect(waiting.logic.chainOf(1, 0).?.finished);
    try testing.expectEqual(file.RestartPhase.operational, waiting.logic.restartPhase());
    try testing.expectEqual(@as(u64, 1), waiting.logic.logs[1].status.tail);
    try testing.expect(waiting.logic.logs[0].status.tail > survivor_tail_before);
}

test "restart epoch expectation is durable state plus one and cutoff is not shifted" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 0, 2);
    const durable = fixture.sets[0].state;
    try testing.expectEqual(@as(u32, 0), state.epochOf(durable));

    // A higher prior registry entry must not shift the expected epoch.
    const higher = try fixture.logic.logs[0].registry.getOrPut(.{ .host = 0, .epoch = 5 });
    higher.value_ptr.* = .{ .host = 0, .epoch = 5, .slice = 99, .decided = true };

    fixture.logic.beginRestart(0);
    try testing.expectEqual(@as(u32, 1), fixture.logic.restart.epoch);
    try testing.expectEqual(durable, fixture.logic.restartIsolate(0).lost_host_state_id);

    // A recovered durable epoch itself plus one is the expectation.
    fixture.sets[0].state = state.atEpochStart(durable, 2);
    fixture.logic.beginRestart(0);
    try testing.expectEqual(@as(u32, 3), fixture.logic.restart.epoch);
    try testing.expectEqual(fixture.sets[0].state, fixture.logic.restartIsolate(0).lost_host_state_id);
}

test "own isolate applies then self-authored chain finalizes through the normal decision path" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 0, 2);
    const durable = fixture.sets[0].state;
    const view = makeView(&.{ 0, 1 }, &.{});
    fixture.logic.beginRestart(0);

    const isolate_seq = (try fixture.logic.onRestartTick(view, 1_000)).?;
    const isolate_plan = isolate_seq.items[isolate_seq.len - 1];
    const isolate = try isolatePlan(isolate_plan);
    try testing.expectEqual(@as(u8, 0), isolate.host_id);
    try testing.expectEqual(durable, isolate.lost_host_state_id);
    try testing.expectEqual(@as(?u64, isolate_plan.position), fixture.logic.restart_probe.planned_isolate_position);
    try testing.expect(!fixture.logic.restart_probe.planned_isolate_committed);

    try completeOwnRestartPlan(&fixture, &isolate_seq, 1);
    try testing.expect(fixture.logic.restart_probe.planned_isolate_committed);
    try testing.expectEqual(file.RestartPhase.finalizing, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.immediate_finalization, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(durable, fixture.sets[0].terminal);
    const chain = fixture.logic.chainOf(0, 0) orelse return error.MissingOwnChain;
    try testing.expect(fixture.logic.isSelfAuthoredChain(0, 0));
    try testing.expectEqual(@as(u8, 0), chain.last_host);
    try testing.expectEqual(isolate_plan.slice, chain.last_state);
    try testing.expectEqual(@as(u32, 0), chain.position);

    const capture_seq = (try fixture.logic.onChainTick(2_000_000_000)).?;
    const capture_plan = capture_seq.items[capture_seq.len - 1];
    switch (try planLogOp(capture_plan)) {
        .capture => |record| {
            try testing.expectEqual(@as(u8, 0), record.lost_host_id);
            try testing.expectEqual(@as(u8, 0), record.host_id);
            try testing.expectEqual(isolate_plan.slice, record.host_state_id);
            try testing.expectEqual(@as(u32, 2), record.n);
        },
        else => return error.ExpectedCapture,
    }
    try completeOwnRestartPlan(&fixture, &capture_seq, 1);
    try testing.expectEqual(@as(u32, 2), chain.position);
    try testing.expectEqual(@as(u32, 0), fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 2), fixture.sets[0].replay_queue.count());

    const finish_seq = (try fixture.logic.onChainTick(2_000_000_500)).?;
    const finish_plan = finish_seq.items[finish_seq.len - 1];
    switch (try planLogOp(finish_plan)) {
        .capture_finish => |record| {
            try testing.expectEqual(capture_plan.slice, record.host_state_id);
        },
        else => return error.ExpectedCaptureFinish,
    }
    try completeOwnRestartPlan(&fixture, &finish_seq, 1);

    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expect(fixture.logic.restart_probe.finalized);
    try testing.expect(chain.finished);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u64, 0), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(durable, fixture.sets[0].terminal);
    try testing.expectEqual(@as(usize, 2), fixture.sets[0].replay_queue.count());

    const tail_before = fixture.logic.logs[0].status.tail;
    try testing.expect((try fixture.logic.onRestartTick(view, 3_000)) == null);
    try testing.expectEqual(tail_before, fixture.logic.logs[0].status.tail);
}

test "peer isolate wins own restart and enters awaiting_capture" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    const view = makeView(&.{ 0, 1 }, &.{});
    fixture.logic.beginRestart(0);

    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 2 } }, 1);
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    try testing.expect(!fixture.logic.isSelfAuthoredChain(0, 0));
    try testing.expectEqual(@as(u8, 1), fixture.logic.chainOwnership(0, 0).?.author);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(@as(u128, 2), fixture.sets[0].terminal);

    const own_tail = fixture.logic.logs[0].status.tail;
    try testing.expect((try fixture.logic.onRestartTick(view, 100)) == null);
    try testing.expectEqual(own_tail, fixture.logic.logs[0].status.tail);

    fixture.logic.carrier = .{};
    try fixture.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
    } }, 3);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expect(fixture.logic.restart_probe.finalized);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
}

test "own isolate rejected after quorum enters awaiting_capture" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    const view = makeView(&.{ 0, 1 }, &.{});
    fixture.logic.beginRestart(0);

    const seq = (try fixture.logic.onRestartTick(view, 100)).?;
    const plan = seq.items[seq.len - 1];
    fixture.logic.commitMutation(seq.slice(), 2, 0);
    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[0].statusAt(plan.position).status);

    fixture.logic.onDecision(0, 1, .{
        .state_id = plan.slice,
        .decision = .rejected_you_are_late,
    });
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    try testing.expect(fixture.logic.chainOwnership(0, 0) == null);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].counters.rejected_by_explicit_vote);
}

test "restart isolate retries quorum loss with bounded pacing and no duplicate authoring" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    fixture.logic.beginRestart(0);
    const no_quorum = makeView(&.{0}, &.{});
    const quorum = makeView(&.{ 0, 1 }, &.{});

    try testing.expect((try fixture.logic.onRestartTick(no_quorum, 100)) == null);
    try testing.expectEqual(@as(u64, 1), fixture.logic.restart_probe.attempt_pass);
    try testing.expectEqual(@as(u64, 1), fixture.logic.restart_probe.retry_backoff_ticks);
    try testing.expectEqual(@as(u64, 1), fixture.logic.restart_probe.retry_last_pass);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(file.RestartBranch.undecided, fixture.logic.restart_probe.branch);

    try testing.expect((try fixture.logic.onRestartTick(no_quorum, 200)) == null);
    try testing.expectEqual(@as(u64, 2), fixture.logic.restart_probe.retry_backoff_ticks);

    // Backoff of two passes: quorum returning on the next pass still waits.
    try testing.expect((try fixture.logic.onRestartTick(quorum, 300)) == null);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);

    const seq = (try fixture.logic.onRestartTick(quorum, 400)).?;
    const plan = seq.items[seq.len - 1];
    const isolate = try isolatePlan(plan);
    try testing.expectEqual(@as(u8, 0), isolate.host_id);
    try testing.expectEqual(@as(u128, 2), isolate.lost_host_state_id);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.undecided, fixture.logic.restart_probe.branch);

    // Still planned/in-flight: another tick authors no duplicate record.
    try testing.expect((try fixture.logic.onRestartTick(quorum, 500)) == null);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
}

test "backpressured restart isolate retries without branch change or duplicate authoring" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    var slice: u128 = 1;
    while (fixture.logic.logs[0].canAccept()) : (slice += 1) {
        try fixture.place(0, .nop, slice, .committed);
    }
    try testing.expect(!fixture.logic.logs[0].canAccept());
    const filled_tail = fixture.logic.logs[0].status.tail;
    fixture.logic.beginRestart(0);
    const view = makeView(&.{ 0, 1 }, &.{});

    try testing.expectError(error.Backpressured, fixture.logic.onRestartTick(view, 100));
    try testing.expect(fixture.logic.restart_probe.backpressured);
    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.undecided, fixture.logic.restart_probe.branch);
    try testing.expectEqual(filled_tail, fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(?u64, null), fixture.logic.restart_probe.planned_isolate_position);

    try fixture.logic.applyBatch(0);
    coverTestStatus(&fixture.logic, 0);
    try testing.expect(fixture.logic.logs[0].canAccept());

    const seq = (try fixture.logic.onRestartTick(view, 200)).?;
    const plan = seq.items[seq.len - 1];
    const isolate = try isolatePlan(plan);
    try testing.expectEqual(@as(u8, 0), isolate.host_id);
    try testing.expectEqual(@as(u128, 2), isolate.lost_host_state_id);
    try testing.expectEqual(filled_tail, plan.position);
    try testing.expect(!fixture.logic.restart_probe.backpressured);
    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.undecided, fixture.logic.restart_probe.branch);

    const tail_before = fixture.logic.logs[0].status.tail;
    try testing.expect((try fixture.logic.onRestartTick(view, 300)) == null);
    try testing.expectEqual(tail_before, fixture.logic.logs[0].status.tail);
}

test "link loss on restart isolate retries the same proposal with bounded pacing" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    const view = makeView(&.{ 0, 1 }, &.{});
    fixture.logic.beginRestart(0);
    const seq = (try fixture.logic.onRestartTick(view, 100)).?;
    const plan = seq.items[seq.len - 1];
    fixture.logic.commitMutation(seq.slice(), 2, 0);

    fixture.logic.onLostTask(0, plan.position, 1);
    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    fixture.logic.onLostTask(0, plan.position, 2);

    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.undecided, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(?u64, null), fixture.logic.restart_probe.planned_isolate_position);
    try testing.expectEqual(@as(u64, 1), fixture.logic.restart_probe.retry_backoff_ticks);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].counters.rejected_by_delivery_loss);

    const retried = (try fixture.logic.onRestartTick(view, 200)).?;
    const retry_plan = retried.items[retried.len - 1];
    const isolate = try isolatePlan(retry_plan);
    try testing.expectEqual(@as(u8, 0), isolate.host_id);
    try testing.expectEqual(@as(u128, 2), isolate.lost_host_state_id);
    try testing.expectEqual(plan.position + 1, retry_plan.position);
    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.undecided, fixture.logic.restart_probe.branch);
}

test "inflight timeout on restart isolate retries without changing branch" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    const view = makeView(&.{ 0, 1 }, &.{});
    fixture.logic.beginRestart(0);
    const seq = (try fixture.logic.onRestartTick(view, 100)).?;
    const plan = seq.items[seq.len - 1];
    fixture.logic.commitMutation(seq.slice(), 2, 5);

    const rejected = fixture.logic.expireInflight(5 + fixture.ctrl.cfg.inflight_timeout_ticks + 1);
    try testing.expect(rejected >= 1);
    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.undecided, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(?u64, null), fixture.logic.restart_probe.planned_isolate_position);
    try testing.expectEqual(@as(u64, 1), fixture.logic.restart_probe.retry_backoff_ticks);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].counters.rejected_by_timeout);

    const retried = (try fixture.logic.onRestartTick(view, 200)).?;
    const retry_plan = retried.items[retried.len - 1];
    const isolate = try isolatePlan(retry_plan);
    try testing.expectEqual(@as(u8, 0), isolate.host_id);
    try testing.expectEqual(@as(u128, 2), isolate.lost_host_state_id);
    try testing.expectEqual(plan.position + 1, retry_plan.position);
    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.undecided, fixture.logic.restart_probe.branch);
}

test "voteIsolate retains same-terminal duplicate allowance" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    try fixture.place(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 2 } }, 1, .none);
    try fixture.place(2, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 2 } }, 1, .none);
    try file.expectVerdict(.confirmed, fixture.logic.voteIsolate(0, 2));
}

test "duplicate own isolate opens no second chain and raises no second epoch" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    const view = makeView(&.{ 0, 1 }, &.{});
    fixture.logic.beginRestart(0);
    const seq = (try fixture.logic.onRestartTick(view, 100)).?;
    try completeOwnRestartPlan(&fixture, &seq, 1);
    try testing.expectEqual(file.RestartPhase.finalizing, fixture.logic.restartPhase());
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[0].chains.count());
    const chain = fixture.logic.chainOf(0, 0).?;
    const members_before = chain.members.items.len;

    // A duplicate own isolate at the same terminal slice passes the apply
    // fence (slice <= terminal) but must not open another chain or epoch.
    try fixture.apply(0, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 2 } }, 2);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(@as(u128, 2), fixture.sets[0].terminal);
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[0].chains.count());
    try testing.expect(fixture.logic.logs[0].chains.get(.{ .lost_host = 0, .epoch = 1 }) == null);
    try testing.expectEqual(members_before, fixture.logic.chainOf(0, 0).?.members.items.len);
    try testing.expectEqual(file.RestartPhase.finalizing, fixture.logic.restartPhase());
}

test "same-terminal duplicate chain authored by another host enters wait branch without own chain" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    fixture.logic.beginRestart(0);

    // Competing peer isolation wins the epoch and owns the chain.
    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 2 } }, 1);
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try testing.expectEqual(@as(u8, 1), fixture.logic.chainOwnership(0, 0).?.author);
    fixture.logic.carrier = .{};

    // Same-terminal duplicate on the restarted host's own log is authoritative
    // through the existing chain: no duplicate own chain is opened or driven.
    try fixture.apply(0, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 2 } }, 2);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(@as(u128, 2), fixture.sets[0].terminal);
    try testing.expectEqual(@as(usize, 0), fixture.logic.logs[0].chains.count());
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[1].chains.count());
    try testing.expect(!fixture.logic.isSelfAuthoredChain(0, 0));
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    try testing.expect((try fixture.logic.onChainTick(100)) == null);
}

test "peer capture_finish before own rejection observation stays operational and never regresses" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initAsHost(1024, 0);
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 2 } }, 1);
    fixture.logic.carrier = .{};
    try testing.expectEqual(@as(u8, 1), fixture.logic.chainOwnership(0, 0).?.author);

    // Starting from the recovered peer isolation, the own rejection has not
    // been observed yet.
    fixture.logic.beginRestart(0);
    try testing.expectEqual(file.RestartPhase.isolating, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.undecided, fixture.logic.restart_probe.branch);

    try fixture.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
    } }, 3);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expect(fixture.logic.restart_probe.finalized);
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);

    // The late rejection observation cannot regress to awaiting_capture.
    fixture.logic.restartIsolateFailed();
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    fixture.logic.reconcileRestart(0);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    fixture.logic.restartCaptureFinish(0);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
}

test "restored finished own chain finalizes idempotently and emits no duplicate finish event" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initAsHost(1024, 0);
    defer fixture.deinit();

    const new_epoch_start = state.atEpochStart(@as(u128, 3), 1);
    fixture.sets[0].state = new_epoch_start;
    fixture.sets[0].terminal = 2;
    const finish_slice = new_epoch_start + 2;
    const chain = try fixture.logic.logs[0].chains.getOrPut(.{ .lost_host = 0, .epoch = 0 });
    chain.value_ptr.* = .{
        .terminal = 2,
        .position = 1,
        .last_host = 0,
        .last_state = finish_slice,
        .finished = true,
    };
    try chain.value_ptr.members.append(testing.allocator, 1);
    try chain.value_ptr.members.append(testing.allocator, finish_slice);

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    fixture.logic.beginRestart(0);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expect(fixture.logic.restart_probe.finalized);
    try testing.expectEqual(file.RestartBranch.immediate_finalization, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(@as(u128, 2), fixture.sets[0].terminal);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 2), fixture.logic.chainOf(0, 0).?.members.items.len);

    fixture.logic.restartFinalized();
    fixture.logic.reconcileRestart(0);
    fixture.logic.restartCaptureFinish(0);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expect((try fixture.logic.onChainTick(100)) == null);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);
    var isolation_finishes: usize = 0;
    var capture_finishes: usize = 0;
    for (events) |*event| {
        const name = event.eventName() orelse continue;
        if (std.mem.eql(u8, name, "isolation_finish")) isolation_finishes += 1;
        if (std.mem.eql(u8, name, "isolation_capture_finish")) capture_finishes += 1;
    }
    try testing.expectEqual(@as(usize, 0), isolation_finishes);
    try testing.expectEqual(@as(usize, 0), capture_finishes);
}

test "restart lifecycle emitter writes exact startup recovery and self isolate branch fields" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const emitter = fixture.logic.lifecycle orelse return error.MissingLifecycleEmitter;
    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    emitter.startupRecovery(1, 12345678901234567890, 7, true, .isolating);
    emitter.selfIsolateBranch(
        1,
        7,
        12345678901234567891,
        .{ .point_host = 2, .point_slice = 340282366920938463463374607431768211455 },
        .immediate_finalization,
    );
    emitter.selfIsolateCompleted(1, 7);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);
    try testing.expectEqual(@as(usize, 3), events.len);

    // startup_recovery: every required field, JSON boolean durable flag.
    try testing.expectEqualStrings("startup_recovery", events[0].eventName() orelse return error.MissingEvent);
    try testing.expectEqualStrings("startup_recovery", events[0].text("message") orelse return error.MissingMessage);
    try testing.expectEqual(@as(u64, 0), events[0].number("ring_idx") orelse return error.MissingRingIdx);
    try testing.expectEqual(@as(u64, 0), events[0].number("index_idx") orelse return error.MissingIndexIdx);
    try testing.expectEqual(@as(u64, 1), events[0].number("host_id") orelse return error.MissingHostId);
    try testing.expectEqualStrings("12345678901234567890", events[0].text("state") orelse return error.MissingState);
    try testing.expectEqual(@as(u64, 7), events[0].number("epoch") orelse return error.MissingEpoch);
    try testing.expect(events[0].field("durable_prior_state").?.bool);
    try testing.expectEqualStrings("isolating", events[0].text("restart_phase") orelse return error.MissingPhase);

    // Branch selection: message restart_self_isolate, event self_isolate.
    try testing.expectEqualStrings("self_isolate", events[1].eventName() orelse return error.MissingEvent);
    try testing.expectEqualStrings("restart_self_isolate", events[1].text("message") orelse return error.MissingMessage);
    try testing.expectEqual(@as(u64, 0), events[1].number("ring_idx") orelse return error.MissingRingIdx);
    try testing.expectEqual(@as(u64, 0), events[1].number("index_idx") orelse return error.MissingIndexIdx);
    try testing.expectEqual(@as(u64, 1), events[1].number("lost_host_id") orelse return error.MissingLostHost);
    try testing.expectEqual(@as(u64, 7), events[1].number("epoch") orelse return error.MissingEpoch);
    try testing.expectEqualStrings("12345678901234567891", events[1].text("cutoff") orelse return error.MissingCutoff);
    try testing.expectEqual(@as(u64, 2), events[1].number("point_host") orelse return error.MissingPointHost);
    try testing.expectEqualStrings(
        "340282366920938463463374607431768211455",
        events[1].text("point_slice") orelse return error.MissingPointSlice,
    );
    try testing.expectEqualStrings("immediate_finalization", events[1].text("branch") orelse return error.MissingBranch);

    // Completion follow-up: same event, outcome applied, operational phase.
    try testing.expectEqualStrings("self_isolate", events[2].eventName() orelse return error.MissingEvent);
    try testing.expectEqualStrings("restart_self_isolate", events[2].text("message") orelse return error.MissingMessage);
    try testing.expectEqual(@as(u64, 1), events[2].number("lost_host_id") orelse return error.MissingLostHost);
    try testing.expectEqual(@as(u64, 7), events[2].number("epoch") orelse return error.MissingEpoch);
    try testing.expectEqualStrings("applied", events[2].text("outcome") orelse return error.MissingOutcome);
    try testing.expectEqualStrings("operational", events[2].text("restart_phase") orelse return error.MissingPhase);
}

test "own restart emits immediate_finalization branch event once and completion follow-up" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 0, 1);
    const terminal = fixture.sets[0].state;
    fixture.logic.beginRestart(0);
    const view = makeView(&.{ 0, 1 }, &.{});

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    const isolate_seq = (try fixture.logic.onRestartTick(view, 1_000)).?;
    const isolate_plan = isolate_seq.items[isolate_seq.len - 1];
    const isolate = try isolatePlan(isolate_plan);
    try testing.expectEqual(terminal, isolate.lost_host_state_id);
    try completeOwnRestartPlan(&fixture, &isolate_seq, 1);

    try testing.expectEqual(file.RestartPhase.finalizing, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.immediate_finalization, fixture.logic.restart_probe.branch);

    const capture_seq = (try fixture.logic.onChainTick(2_000_000_000)).?;
    try completeOwnRestartPlan(&fixture, &capture_seq, 1);
    const finish_seq = (try fixture.logic.onChainTick(2_000_000_500)).?;
    try completeOwnRestartPlan(&fixture, &finish_seq, 1);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);

    var branches: usize = 0;
    var completions: usize = 0;
    for (events) |*event| {
        const name = event.eventName() orelse continue;
        if (!std.mem.eql(u8, name, "self_isolate")) continue;
        if (event.field("branch") != null) {
            branches += 1;
            try testing.expectEqualStrings("restart_self_isolate", event.text("message") orelse return error.MissingMessage);
            try testing.expectEqual(@as(u64, 0), event.number("lost_host_id") orelse return error.MissingLostHost);
            try testing.expectEqual(@as(u64, 1), event.number("epoch") orelse return error.MissingEpoch);
            const cutoff_buf = try std.fmt.allocPrint(testing.allocator, "{d}", .{terminal});
            defer testing.allocator.free(cutoff_buf);
            try testing.expectEqualStrings(cutoff_buf, event.text("cutoff") orelse return error.MissingCutoff);
            try testing.expectEqual(@as(u64, 0), event.number("point_host") orelse return error.MissingPointHost);
            const slice_buf = try std.fmt.allocPrint(testing.allocator, "{d}", .{isolate_plan.slice});
            defer testing.allocator.free(slice_buf);
            try testing.expectEqualStrings(slice_buf, event.text("point_slice") orelse return error.MissingPointSlice);
            try testing.expectEqualStrings("immediate_finalization", event.text("branch") orelse return error.MissingBranch);
        } else if (event.field("outcome") != null) {
            completions += 1;
            try testing.expectEqualStrings("applied", event.text("outcome") orelse return error.MissingOutcome);
            try testing.expectEqualStrings("operational", event.text("restart_phase") orelse return error.MissingPhase);
        }
    }
    try testing.expectEqual(@as(usize, 1), branches);
    try testing.expectEqual(@as(usize, 1), completions);
}

test "peer isolation emits await_capture_finish branch event once and completion follow-up" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    fixture.logic.beginRestart(0);

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 2 } }, 1);
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    fixture.logic.carrier = .{};

    try fixture.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
    } }, 3);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expect(fixture.logic.restart_probe.finalized);

    // Later reconciliations never emit a second branch or completion record.
    fixture.logic.reconcileRestart(0);
    fixture.logic.restartFinalized();
    fixture.logic.restartCaptureFinish(0);

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);

    var branches: usize = 0;
    var completions: usize = 0;
    for (events) |*event| {
        const name = event.eventName() orelse continue;
        if (!std.mem.eql(u8, name, "self_isolate")) continue;
        if (event.field("branch") != null) {
            branches += 1;
            try testing.expectEqualStrings("restart_self_isolate", event.text("message") orelse return error.MissingMessage);
            try testing.expectEqual(@as(u64, 0), event.number("lost_host_id") orelse return error.MissingLostHost);
            try testing.expectEqual(@as(u64, 1), event.number("epoch") orelse return error.MissingEpoch);
            try testing.expectEqualStrings("2", event.text("cutoff") orelse return error.MissingCutoff);
            try testing.expectEqual(@as(u64, 1), event.number("point_host") orelse return error.MissingPointHost);
            try testing.expectEqualStrings("1", event.text("point_slice") orelse return error.MissingPointSlice);
            try testing.expectEqualStrings("await_capture_finish", event.text("branch") orelse return error.MissingBranch);
        } else if (event.field("outcome") != null) {
            completions += 1;
            try testing.expectEqualStrings("applied", event.text("outcome") orelse return error.MissingOutcome);
            try testing.expectEqualStrings("operational", event.text("restart_phase") orelse return error.MissingPhase);
        }
    }
    try testing.expectEqual(@as(usize, 1), branches);
    try testing.expectEqual(@as(usize, 1), completions);
}

// ============================================================================
// Phase 5: wait-for-capture replicated application and replication boundary
// ============================================================================

/// Seeds host `host`'s old epoch with three created sessions, one closed
/// session, and one session already queued for replay: active session 3,
/// queued session 2 with its absolute retry time, closed session 1, terminal
/// state 5. Shared by the wait-branch replicated apply fixtures.
fn seedWaitOldEpoch(fixture: *file.ClusterFixture, host: u8) !u128 {
    const st = &fixture.sets[host];
    st.state = 1;
    _ = try fixture.ctrl.applyIndexOp(st, .{ .create = .{ .compensator = "marker", .payload = "a" } });
    st.state = 2;
    _ = try fixture.ctrl.applyIndexOp(st, .{ .create = .{ .compensator = "marker", .payload = "b" } });
    st.state = 3;
    _ = try fixture.ctrl.applyIndexOp(st, .{ .create = .{ .compensator = "marker", .payload = "c" } });
    st.state = 4;
    _ = try fixture.ctrl.applyIndexOp(st, .{ .close = .{ .session_id = 1 } });
    st.state = 5;
    _ = try fixture.ctrl.applyIndexOp(st, .{ .repeat = .{
        .session_id = 2,
        .retry_time = 0x33,
        .attempted = false,
    } });
    return 5;
}

test "replicated peer isolate capture compensate and finish end awaiting capture and open readiness" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initAsHost(1024, 0);
    defer fixture.deinit();

    const terminal = try seedWaitOldEpoch(&fixture, 0);
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
    try testing.expect(fixture.sets[0].sessions.get(1) == null);

    fixture.logic.beginRestart(0);
    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 1);
    fixture.logic.carrier = .{};
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(u8, 1), fixture.logic.chainOwnership(0, 0).?.author);
    try testing.expect(!fixture.logic.isSelfAuthoredChain(0, 0));

    // A peer capture moves only the active old-epoch session's order entry
    // into the survivor's queue; the queued session stays where it was.
    try fixture.apply(1, .{ .capture = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());

    const queued_blob = try testing.allocator.dupe(u8, (try fixture.sets[0].replay_queue.peek()).?);
    defer testing.allocator.free(queued_blob);

    // Peer capture_compensate moves the remaining queued blob byte-for-byte.
    try fixture.apply(1, .{ .capture_compensate = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 3,
        .n = 1,
    } }, 5);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].replay_queue.count());
    const handles = try fixture.sets[1].replay_queue.snapshotHandles();
    defer testing.allocator.free(handles);
    var moved_verbatim = false;
    for (handles) |blob| {
        if (std.mem.eql(u8, blob, queued_blob)) moved_verbatim = true;
    }
    try testing.expect(moved_verbatim);

    // The peer finish ends the wait through restartCaptureFinish: operational,
    // own log reset for the new epoch, no old-epoch delivery state left on the
    // restarted host and only the one peer chain in existence.
    try fixture.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 5,
    } }, 7);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expect(fixture.logic.restart_probe.finalized);
    try testing.expect(fixture.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u64, 0), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(terminal, fixture.sets[0].terminal);
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].sessions.count());
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[1].chains.count());
    try testing.expectEqual(@as(usize, 0), fixture.logic.logs[0].chains.count());

    // Already captured/queued/closed old-epoch sessions are not delivered
    // again: operational reconciliations and chain planning author nothing.
    fixture.logic.reconcileRestart(0);
    fixture.logic.restartFinalized();
    fixture.logic.restartCaptureFinish(0);
    try testing.expect((try fixture.logic.onChainTick(100)) == null);
    try testing.expect((try fixture.logic.onRestartTick(makeView(&.{ 0, 1 }, &.{}), 200)) == null);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].replay_queue.count());
}

test "late own rejection decisions after peer capture_finish never regress operational" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initAsHost(1024, 0);
    defer fixture.deinit();

    fixture.sets[0].state = 5;
    fixture.logic.beginRestart(0);
    const view = makeView(&.{ 0, 1 }, &.{});
    const own_seq = (try fixture.logic.onRestartTick(view, 1_000)).?;
    const own_plan = own_seq.items[own_seq.len - 1];
    const own_isolate = try isolatePlan(own_plan);
    try testing.expectEqual(@as(u8, 0), own_isolate.host_id);
    try testing.expectEqual(@as(u128, 5), own_isolate.lost_host_state_id);
    fixture.logic.commitMutation(own_seq.slice(), 1, 0);
    try testing.expectEqual(state.OpStatus.none, fixture.logic.logs[0].statusAt(own_plan.position).status);

    // The peer isolation and its capture_finish apply while this host is still
    // waiting for its own isolate's verdict; the finish moves it operational.
    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 5 } }, 1);
    fixture.logic.carrier = .{};
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try fixture.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
    } }, 3);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expect(fixture.logic.restart_probe.finalized);
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);

    // The late rejection reaches both decision-routing paths with the planned
    // full slice; neither transitions the operational host back into waiting.
    fixture.logic.onDecision(0, 1, .{
        .state_id = own_plan.slice,
        .decision = .rejected_you_are_late,
    });
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    const rejected_bits = [_]u8{0};
    fixture.logic.onEnvelope(0, .{
        .start_state_idx = own_plan.slice,
        .no_of_decisions = 1,
        .decisions = &rejected_bits,
    });
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    fixture.logic.restartIsolateFailed();
    fixture.logic.reconcileRestart(0);
    fixture.logic.restartCaptureFinish(0);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
}

test "restart after peer isolation mid-chain waits and finalizes without duplicate own chain" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initAsHost(1024, 0);
    defer fixture.deinit();

    const terminal = try seedWaitOldEpoch(&fixture, 0);
    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 1);
    fixture.logic.carrier = .{};
    try fixture.apply(1, .{ .capture = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);
    try testing.expect(fixture.logic.chainOwnership(0, 0) != null);
    try testing.expect(!fixture.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());

    // Startup sees the recovered peer isolation and unfinished chain: it
    // enters the wait branch and authors no own isolate or second chain.
    fixture.logic.beginRestart(0);
    fixture.logic.reconcileRestart(0);
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 0), fixture.logic.logs[0].chains.count());
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[1].chains.count());
    const view = makeView(&.{ 0, 1 }, &.{});
    try testing.expect((try fixture.logic.onRestartTick(view, 1_000)) == null);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);

    // The peer chain resumes from the captured point through compensate and
    // finish; finish finalizes the restarted host without a duplicate isolate.
    try fixture.apply(1, .{ .capture_compensate = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 3,
        .n = 1,
    } }, 5);
    try fixture.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 5,
    } }, 7);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expect(fixture.logic.restart_probe.finalized);
    try testing.expect(fixture.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 0), fixture.logic.logs[0].chains.count());
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[1].chains.count());
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].order.len());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());
}

test "restart after finished peer chain finalizes directly without redelivering sessions" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initAsHost(1024, 0);
    defer fixture.deinit();

    const terminal = try seedWaitOldEpoch(&fixture, 0);
    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 1);
    fixture.logic.carrier = .{};
    try fixture.apply(1, .{ .capture = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
        .n = 1,
        .retry_time = 0x44,
    } }, 3);
    try fixture.apply(1, .{ .capture_compensate = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 3,
        .n = 1,
    } }, 5);
    try fixture.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 5,
    } }, 7);
    try testing.expect(fixture.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].replay_queue.count());

    fixture.logic.beginRestart(0);
    fixture.logic.reconcileRestart(0);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expect(fixture.logic.restart_probe.finalized);
    try testing.expectEqual(file.RestartBranch.await_capture_finish, fixture.logic.restart_probe.branch);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 0), fixture.logic.logs[0].chains.count());
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[1].chains.count());
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].replay_queue.count());
    try testing.expectEqual(@as(usize, 0), fixture.sets[0].order.len());

    // Direct finalization performs no redelivery pass: no chain plan, no
    // restart isolate and no session compensation record is authored.
    try testing.expect((try fixture.logic.onChainTick(100)) == null);
    try testing.expect((try fixture.logic.onRestartTick(makeView(&.{ 0, 1 }, &.{}), 200)) == null);
    fixture.logic.reconcileRestart(0);
    fixture.logic.restartFinalized();
    fixture.logic.restartCaptureFinish(0);
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].replay_queue.count());
}

test "duplicate same-terminal peer isolation and duplicate own isolate are idempotent" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initAsHost(1024, 0);
    defer fixture.deinit();

    const terminal: u128 = 5;
    fixture.sets[0].state = terminal;
    fixture.logic.beginRestart(0);
    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 1);
    fixture.logic.carrier = .{};
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    const chain_before = fixture.logic.chainOf(0, 0).?;
    const members_before = chain_before.members.items.len;

    // Another same-terminal isolation on the same author log and on another
    // host's log applies idempotently: no second epoch, terminal or chain.
    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 3);
    try fixture.apply(2, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 1);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(terminal, fixture.sets[0].terminal);
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[1].chains.count());
    try testing.expectEqual(@as(usize, 0), fixture.logic.logs[2].chains.count());
    try testing.expectEqual(members_before, fixture.logic.chainOf(0, 0).?.members.items.len);
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());

    // Finish the peer chain, then apply a duplicate own isolate record: the
    // operational host keeps one epoch, one finished chain and no own chain.
    try fixture.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
    } }, 5);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try fixture.apply(0, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = terminal } }, 1);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(terminal, fixture.sets[0].terminal);
    try testing.expectEqual(@as(usize, 0), fixture.logic.logs[0].chains.count());
    try testing.expectEqual(@as(usize, 1), fixture.logic.logs[1].chains.count());
    try testing.expect(fixture.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
}

test "survivor chain for another lost host still drives bytes and lifecycle after own wait restart operational" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initAsHost(1024, 0);
    defer fixture.deinit();

    // Own restart resolves through the wait branch to .operational.
    fixture.sets[0].state = 1;
    fixture.logic.beginRestart(0);
    try fixture.apply(1, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 1 } }, 1);
    fixture.logic.carrier = .{};
    try testing.expectEqual(file.RestartPhase.awaiting_capture, fixture.logic.restartPhase());
    try fixture.apply(1, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 1,
        .host_state_id = 1,
    } }, 3);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());
    try testing.expectEqual(@as(u64, 1), fixture.logic.logs[0].status.tail);
    fixture.logic.carrier = .{};

    // Another lost host (host 2) has an active session and a pre-existing queued
    // blob. Its survivor chain is authored on this host's own log after the
    // restarted host reached .operational.
    const terminal = try seedWaitOldEpoch(&fixture, 2);
    try testing.expectEqual(@as(usize, 1), fixture.sets[2].order.len());
    try testing.expectEqual(@as(usize, 1), fixture.sets[2].replay_queue.count());
    const queued_blob = try testing.allocator.dupe(u8, (try fixture.sets[2].replay_queue.peek()).?);
    defer testing.allocator.free(queued_blob);

    var capture = try LifecycleCapture.begin();
    defer capture.cancel();

    try fixture.apply(0, .{ .isolate = .{ .host_id = 2, .lost_host_state_id = terminal } }, 1);
    try testing.expect(fixture.logic.chainOf(2, 0) != null);
    try testing.expect(!fixture.logic.isSelfAuthoredChain(2, 0));
    fixture.logic.carrier = .{};

    const capture_seq = (try fixture.logic.onChainTick(100)).?;
    try applyChainPlanStepped(&fixture, &capture_seq);
    try testing.expectEqual(@as(usize, 0), fixture.sets[2].order.len());
    try testing.expectEqual(@as(usize, 1), fixture.sets[0].replay_queue.count());

    const compensate_seq = (try fixture.logic.onChainTick(200)).?;
    try applyChainPlanStepped(&fixture, &compensate_seq);
    try testing.expectEqual(@as(usize, 0), fixture.sets[2].replay_queue.count());
    try testing.expectEqual(@as(usize, 2), fixture.sets[0].replay_queue.count());
    const handles = try fixture.sets[0].replay_queue.snapshotHandles();
    defer testing.allocator.free(handles);
    var moved_verbatim = false;
    for (handles) |blob| {
        if (std.mem.eql(u8, blob, queued_blob)) moved_verbatim = true;
    }
    try testing.expect(moved_verbatim);

    const finish_seq = (try fixture.logic.onChainTick(300)).?;
    try applyChainPlanStepped(&fixture, &finish_seq);
    try testing.expect(fixture.logic.chainOf(2, 0).?.finished);
    try testing.expectEqual(file.RestartPhase.operational, fixture.logic.restartPhase());

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const events = try parseCapturedEvents(text);
    defer freeCapturedEvents(events);
    var capture_steps: usize = 0;
    var compensate_steps: usize = 0;
    var capture_finish_commits: usize = 0;
    var capture_finish_applies: usize = 0;
    var isolation_finishes: usize = 0;
    for (events) |*event| {
        const name = event.eventName() orelse continue;
        if (std.mem.eql(u8, name, "isolation_capture_step")) {
            const kind = event.text("kind") orelse return error.MissingKind;
            if (std.mem.eql(u8, kind, "capture")) capture_steps += 1;
            if (std.mem.eql(u8, kind, "capture_compensate")) compensate_steps += 1;
        } else if (std.mem.eql(u8, name, "isolation_capture_finish")) {
            const phase = event.text("phase") orelse return error.MissingPhase;
            if (std.mem.eql(u8, phase, "apply")) {
                try expectCommonLifecycle(event, "isolation_capture_finish", 2, 0, "apply", "applied");
                capture_finish_applies += 1;
            } else if (std.mem.eql(u8, phase, "commit")) {
                try expectCommonLifecycle(event, "isolation_capture_finish", 2, 0, "commit", "applied");
                capture_finish_commits += 1;
            } else return error.UnexpectedPhase;
        } else if (std.mem.eql(u8, name, "isolation_finish")) {
            try expectCommonLifecycle(event, "isolation_finish", 2, 0, "apply", "applied");
            isolation_finishes += 1;
        }
    }
    try testing.expect(capture_steps > 0);
    try testing.expect(compensate_steps > 0);
    try testing.expectEqual(@as(usize, 1), capture_finish_commits);
    // An authored chain command already emitted its commit record on this
    // log; applying it does not emit a duplicate apply event.
    try testing.expectEqual(@as(usize, 0), capture_finish_applies);
    try testing.expectEqual(@as(usize, 1), isolation_finishes);
}

// ============================================================================
// Phase 6: production hardening regressions
// ============================================================================

test "phase 6 self-isolation candidate on own log is voteable while later records still reject" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 1;
    try fixture.place(0, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 1 } }, 2, .none);
    try file.expectVerdict(.confirmed, fixture.logic.voteIsolate(0, 1));

    // Any other pending record of the isolated host above the cutoff still
    // blocks the isolation.
    try fixture.place(0, .nop, 3, .none);
    try file.expectVerdict(.rejected_you_are_late, fixture.logic.voteIsolate(0, 1));
}

test "phase 6 self-authored isolate applies on own log when cutoff includes trailing nops" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.sets[0].state = 1;
    try fixture.place(0, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 3 } }, 4, .committed);
    try fixture.place(0, .nop, 5, .committed);
    try fixture.logic.applyBatch(0);

    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expectEqual(@as(u128, 3), fixture.sets[0].terminal);
    const ownership = fixture.logic.chainOwnership(0, 0) orelse return error.MissingOwnChain;
    try testing.expect(ownership.isSelfAuthored());
    try testing.expectEqual(@as(u128, 4), ownership.chain.last_state);
}

test "phase 6 mirrored self-authored finish resets the replica log once" {
    var peer: file.ClusterFixture = undefined;
    try peer.initAsHost(1024, 1);
    defer peer.deinit();

    peer.sets[0].state = 2;
    try peer.apply(0, .{ .isolate = .{ .host_id = 0, .lost_host_state_id = 2 } }, 1);
    peer.logic.carrier = .{};
    try testing.expect(peer.logic.isSelfAuthoredChain(0, 0));
    try testing.expectEqual(@as(?u8, 0), peer.logic.chainOwnership(0, 0).?.author);
    try testing.expectEqual(@as(usize, 1), peer.logic.logs[0].chains.count());

    const finish_slice = state.atEpochStart(@as(u128, 1), 1) + 7;
    try peer.apply(0, .{ .capture_finish = .{
        .lost_host_id = 0,
        .host_id = 0,
        .host_state_id = 1,
    } }, finish_slice);
    peer.logic.carrier = .{};

    try testing.expect(peer.logic.chainOf(0, 0).?.finished);
    try testing.expectEqual(@as(usize, 1), peer.logic.logs[0].chains.count());
    try testing.expectEqual(@as(u64, 1), peer.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u64, 0), peer.logic.logs[0].applied_head);
    try testing.expectEqual(@as(u32, 1), state.epochOf(peer.sets[0].state));
    try testing.expectEqual(@as(u128, 2), peer.sets[0].terminal);
}

test "recover applies canonical positioned explicit statuses across log hosts" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var frontier = [_]u128{ 1000, 1000, 1000 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 1000, &frontier);

    var bodies: [5][cluster_transport.FRAME_CAP]u8 = undefined;
    const accepted = [_]u8{1};
    var rec0 = try file.recoveryRecord(
        .{ .create = .{ .compensator = "marker", .payload = "five" } },
        11,
        null,
        &bodies[0],
    );
    rec0.position = 5;
    rec0.status = .committed;
    var rec1 = try file.recoveryRecord(
        .{ .create = .{ .compensator = "marker", .payload = "six" } },
        12,
        null,
        &bodies[1],
    );
    rec1.position = 6;
    rec1.status = .rejected;
    var rec2 = try file.recoveryRecord(.nop, 13, null, &bodies[2]);
    rec2.position = 7;
    rec2.status = .committed;

    var rec3 = try file.recoveryRecord(
        .{ .create = .{ .compensator = "marker", .payload = "twentyone" } },
        21,
        .{ .start_state_idx = 21, .no_of_decisions = 1, .decisions = &accepted },
        &bodies[3],
    );
    rec3.position = 10;
    var rec4 = try file.recoveryRecord(.nop, 22, null, &bodies[4]);
    rec4.position = 11;
    rec4.status = .committed;

    const recs0 = [_]file.RecoveryRecord{ rec0, rec1, rec2 };
    const recs1 = [_]file.RecoveryRecord{ rec3, rec4 };
    try fixture.logic.recover(&[_]file.RecoveryTail{
        .{ .host = 0, .records = &recs0, .has_positions = true },
        .{ .host = 1, .records = &recs1, .has_positions = true },
    });

    const log0 = &fixture.logic.logs[0];
    try testing.expectEqual(@as(u64, 8), log0.status.tail);
    try testing.expectEqual(@as(u64, 7), log0.decided_head);
    try testing.expectEqual(@as(u64, 7), log0.applied_head);
    try testing.expectEqual(@as(u128, 11), log0.ring.retainedAt(5).?.slice);
    try testing.expectEqual(@as(u128, 12), log0.ring.retainedAt(6).?.slice);
    try testing.expectEqual(@as(u128, 13), log0.ring.retainedAt(7).?.slice);
    try testing.expectEqual(state.LogOpTag.create, log0.ring.retainedAt(5).?.kind);
    try testing.expectEqual(state.OpStatus.committed, log0.status.retainedAt(5).?.status);
    try testing.expectEqual(state.OpStatus.rejected, log0.status.retainedAt(6).?.status);
    try testing.expectEqual(state.OpStatus.committed, log0.status.retainedAt(7).?.status);
    try testing.expect(fixture.sets[0].sessions.get(11) != null);
    try testing.expect(fixture.sets[0].sessions.get(12) == null);

    const log1 = &fixture.logic.logs[1];
    try testing.expectEqual(@as(u64, 12), log1.status.tail);
    try testing.expectEqual(@as(u64, 11), log1.decided_head);
    try testing.expectEqual(@as(u64, 11), log1.applied_head);
    try testing.expectEqual(@as(u128, 21), log1.ring.retainedAt(10).?.slice);
    try testing.expectEqual(@as(u128, 22), log1.ring.retainedAt(11).?.slice);
    try testing.expectEqual(state.OpStatus.committed, log1.status.retainedAt(10).?.status);
    try testing.expectEqual(state.OpStatus.committed, log1.status.retainedAt(11).?.status);
    try testing.expect(fixture.sets[1].sessions.get(21) != null);
}

test "recover keeps newest canonical window, enforces watermark and never cuts an isolation" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var frontier = [_]u128{ 110, 110, 110 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 110, &frontier);

    var bodies: [16][cluster_transport.FRAME_CAP]u8 = undefined;
    var records: [16]file.RecoveryRecord = undefined;
    const committed_bits = [_]u8{1};
    const rejected_bits = [_]u8{0};

    var i: usize = 0;
    while (i < 16) : (i += 1) {
        const slice: u128 = 100 + i;
        const position: u64 = 10 + i;
        const op: file.LogOp = switch (i) {
            0 => .{ .isolate = .{ .host_id = 2, .lost_host_state_id = 1 } },
            2 => .nop,
            3 => .{ .create = .{ .compensator = "marker", .payload = "rejected" } },
            4 => .{ .create = .{ .compensator = "marker", .payload = "kept" } },
            else => .nop,
        };
        const envelope: ?file.Envelope = switch (i) {
            2 => .{ .start_state_idx = slice, .no_of_decisions = 1, .decisions = &rejected_bits },
            3 => .{ .start_state_idx = slice, .no_of_decisions = 1, .decisions = &committed_bits },
            else => null,
        };
        records[i] = try file.recoveryRecord(op, slice, envelope, &bodies[i]);
        records[i].position = position;
        records[i].status = switch (i) {
            2 => null, // Nop overrides the envelope's rejected bit.
            3 => .rejected, // explicit terminal status overrides the committed bit.
            5 => .rejected, // explicit terminal status overrides Nop/Base committed.
            else => .committed,
        };
    }

    try fixture.logic.recover(&[_]file.RecoveryTail{.{ .host = 0, .records = &records, .has_positions = true }});

    const log = &fixture.logic.logs[0];
    // Two oldest records were cut, so the ring is seeded at position twelve.
    try testing.expectEqual(@as(u64, 26), log.status.tail);
    try testing.expectEqual(@as(u64, 26), log.status.head);
    try testing.expectEqual(@as(u64, 26), log.ring.head);
    try testing.expectEqual(@as(u64, 25), log.applied_head);
    try testing.expect(log.ring.retainedAt(10) == null);
    try testing.expectEqual(@as(u128, 102), log.ring.retainedAt(12).?.slice);
    try testing.expectEqual(state.OpStatus.committed, log.status.retainedAt(12).?.status);
    try testing.expectEqual(state.OpStatus.rejected, log.status.retainedAt(13).?.status);
    try testing.expectEqual(state.OpStatus.committed, log.status.retainedAt(14).?.status);
    try testing.expectEqual(state.OpStatus.rejected, log.status.retainedAt(15).?.status);
    // Slice 115 sits above the watermark 110 despite its explicit commit.
    try testing.expectEqual(state.OpStatus.rejected, log.status.retainedAt(25).?.status);

    try testing.expect(fixture.sets[0].sessions.get(104) != null);
    try testing.expect(fixture.sets[0].sessions.get(103) == null);
    // The cut isolation never entered a ring and never applied.
    try testing.expectEqual(@as(u128, 0), fixture.sets[2].terminal);
    try testing.expectEqual(@as(u32, 0), state.epochOf(fixture.sets[2].state));
    try testing.expectEqual(@as(usize, 0), fixture.logic.logs[0].registry.count());
}

test "recover reaches a cross-log fixed point from positioned explicit tails" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var frontier = [_]u128{ 1000, 1000, 1000 };
    for (fixture.logic.logs) |*log| try fixture.ctrl.installBase(log, 1000, &frontier);

    var bodies: [4][cluster_transport.FRAME_CAP]u8 = undefined;
    var iso = try file.recoveryRecord(
        .{ .isolate = .{ .host_id = 1, .lost_host_state_id = 1 } },
        1,
        null,
        &bodies[0],
    );
    iso.position = 1;
    iso.status = .committed;
    var iso_nop = try file.recoveryRecord(.nop, 2, null, &bodies[1]);
    iso_nop.position = 2;
    iso_nop.status = .committed;
    var create = try file.recoveryRecord(
        .{ .create = .{ .compensator = "marker", .payload = "x" } },
        1,
        null,
        &bodies[2],
    );
    create.position = 1;
    create.status = .committed;
    var create_nop = try file.recoveryRecord(.nop, 2, null, &bodies[3]);
    create_nop.position = 2;
    create_nop.status = .committed;

    const recs0 = [_]file.RecoveryRecord{ iso, iso_nop };
    const recs1 = [_]file.RecoveryRecord{ create, create_nop };
    try fixture.logic.recover(&[_]file.RecoveryTail{
        .{ .host = 0, .records = &recs0, .has_positions = true },
        .{ .host = 1, .records = &recs1, .has_positions = true },
    });

    try testing.expect(fixture.logic.chainOf(1, 0) != null);
    try testing.expect(fixture.sets[1].sessions.get(1) != null);
    try testing.expectEqual(@as(u64, 2), fixture.logic.logs[0].applied_head);
    try testing.expectEqual(@as(u64, 2), fixture.logic.logs[1].applied_head);
    try testing.expectEqual(@as(u64, 3), fixture.logic.logs[0].status.tail);
    try testing.expectEqual(@as(u64, 3), fixture.logic.logs[1].status.tail);
}

fn fillSlackFull(writer: *wal.WalWriteFile) !void {
    const tiny = [_]u8{0};
    while (true) {
        const next = writer.head + 1;
        writer.write(next, writer.head, @constCast(&tiny)) catch |err| switch (err) {
            error.WalFull => return,
            else => return err,
        };
    }
}

fn encodeCatchUpTestBody(op: file.LogOp, dst: []u8) ![]const u8 {
    var w = binary.Writer.init(dst);
    try file.encodeLogBody(&w, op, null);
    return dst[0..w.pos];
}

test "phase 5 rejected catch-up record advances frontier without data-set state mutation" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // Seed one live session on host 1 through the normal apply path.
    try fixture.place(1, .{ .create = .{ .compensator = "marker", .payload = "keep" } }, 1, .committed);
    try fixture.place(1, .nop, 2, .committed);
    _ = try fixture.logic.onBatchEnd(1);
    const session = fixture.sets[1].sessions.get(1) orelse return error.MissingSession;
    const payload_len = session.data.data.len;

    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body = try encodeCatchUpTestBody(.{
        .append = .{ .session_id = 1, .payload = "must-not-apply" },
    }, &body_buf);

    const result = try fixture.logic.installCatchUpRecord(1, 3, 2, body);
    try testing.expectEqual(file.CatchUpInstallOutcome.installed, result.outcome);
    try testing.expectEqual(@as(u64, 3), result.position);

    const log = &fixture.logic.logs[1];
    try testing.expectEqual(@as(u64, 4), log.status.tail);
    try testing.expectEqual(@as(u64, 3), log.applied_head);
    try testing.expectEqual(state.OpStatus.rejected, log.statusAt(3).status);
    try testing.expectEqual(@as(u16, 0), log.statusAt(3).hopes);
    try testing.expectEqual(@as(u16, 0), log.statusAt(3).votes());
    try testing.expect(log.statusAt(3).verdict_written);
    try testing.expectEqual(@as(u128, 3), fixture.sets[1].applied[1]);

    // Data-set state is untouched: no session change, no order/replay change.
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].sessions.count());
    const after = fixture.sets[1].sessions.get(1) orelse return error.MissingSession;
    try testing.expectEqual(payload_len, after.data.data.len);
    try testing.expectEqual(@as(usize, 1), fixture.sets[1].order.len());
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].replay_queue.count());
    try testing.expectEqual(@as(u128, 1), fixture.sets[1].state);
    try testing.expectEqual(@as(u64, 0), log.counters.positions_awaiting_quorum);
}

test "phase 5 catch-up duplicate is a no-op and conflicting status fails without mutation" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try createWalFile(&fixture.ctrl, 1, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(1, 0, 0);

    var body1_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var body2_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body1 = try encodeCatchUpTestBody(.{
        .create = .{ .compensator = "marker", .payload = "one" },
    }, &body1_buf);
    const body2 = try encodeCatchUpTestBody(.nop, &body2_buf);

    const first = try fixture.logic.installCatchUpRecord(1, 1, 1, body1);
    try testing.expectEqual(file.CatchUpInstallOutcome.installed, first.outcome);
    const second = try fixture.logic.installCatchUpRecord(1, 2, 1, body2);
    try testing.expectEqual(file.CatchUpInstallOutcome.installed, second.outcome);

    const log = &fixture.logic.logs[1];
    try testing.expectEqual(@as(u64, 3), log.status.tail);
    try testing.expectEqual(@as(u64, 2), log.applied_head);
    try testing.expectEqual(@as(u128, 1), fixture.sets[1].state);
    try testing.expect(fixture.sets[1].sessions.get(1) != null);

    flushSyncToFile(writer);
    const before = try readConsensusEntries(testing.allocator, &fixture.ctrl, 1, 0, 0);
    defer freeConsensusEntries(testing.allocator, before);
    try testing.expectEqual(@as(usize, 2), before.len);
    for (before) |e| {
        try testing.expectEqual(wal.ConsensusKind.record, e.kind);
        try testing.expectEqual(wal.ConsensusStatus.committed, e.status);
    }

    const dup = try fixture.logic.installCatchUpRecord(1, 1, 1, body1);
    try testing.expectEqual(file.CatchUpInstallOutcome.duplicate, dup.outcome);
    try testing.expectEqual(@as(u64, 1), dup.position);
    try testing.expectEqual(@as(u64, 3), log.status.tail);
    try testing.expectEqual(@as(u64, 2), log.applied_head);
    try testing.expectEqual(@as(u128, 1), fixture.sets[1].state);

    try testing.expectError(
        error.ConflictingStatus,
        fixture.logic.installCatchUpRecord(1, 1, 2, body1),
    );
    try testing.expectEqual(@as(u64, 3), log.status.tail);
    try testing.expectEqual(@as(u64, 2), log.applied_head);
    try testing.expectEqual(@as(u128, 1), fixture.sets[1].state);
    try testing.expectEqual(state.OpStatus.committed, log.status.retainedAt(1).?.status);

    flushSyncToFile(writer);
    const after = try readConsensusEntries(testing.allocator, &fixture.ctrl, 1, 0, 0);
    defer freeConsensusEntries(testing.allocator, after);
    try testing.expectEqual(@as(usize, 2), after.len);
}

test "phase 5 catch-up committed records use normal apply and epoch fences" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var create_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const create_body = try encodeCatchUpTestBody(.{
        .create = .{ .compensator = "marker", .payload = "ok" },
    }, &create_buf);
    const nop_body = try encodeCatchUpTestBody(.nop, &nop_buf);

    // A committed mutating record waits for its successor's verdict.
    _ = try fixture.logic.installCatchUpRecord(1, 1, 1, create_body);
    const log = &fixture.logic.logs[1];
    try testing.expectEqual(@as(u64, 0), log.applied_head);
    try testing.expectEqual(@as(?u64, 1), log.pending);
    try testing.expect(fixture.sets[1].sessions.get(1) == null);
    _ = try fixture.logic.installCatchUpRecord(1, 2, 1, nop_body);
    try testing.expectEqual(@as(u64, 2), log.applied_head);
    try testing.expectEqual(@as(u128, 1), fixture.sets[1].state);
    try testing.expect(fixture.sets[1].sessions.get(1) != null);

    // Raise the data set's epoch past terminal slice 2: an old-epoch record
    // above the terminal is fenced out and applies as rejected, while a new
    // epoch record applies normally.
    fixture.sets[1].terminal = 2;
    fixture.sets[1].state = state.atEpochStart(fixture.sets[1].state, 1);
    const epoch_base = fixture.sets[1].state;

    var body3_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var body4_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body3 = try encodeCatchUpTestBody(.{
        .create = .{ .compensator = "marker", .payload = "fenced" },
    }, &body3_buf);
    const body4 = try encodeCatchUpTestBody(.nop, &body4_buf);
    _ = try fixture.logic.installCatchUpRecord(1, 3, 1, body3);
    _ = try fixture.logic.installCatchUpRecord(1, 4, 1, body4);
    try testing.expectEqual(@as(u64, 4), log.applied_head);
    try testing.expect(fixture.sets[1].sessions.get(3) == null);
    try testing.expectEqual(epoch_base, fixture.sets[1].state);
    try testing.expectEqual(@as(u128, 4), fixture.sets[1].applied[1]);

    const new_slice = epoch_base + 5;
    var new_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    var next_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const new_body = try encodeCatchUpTestBody(.{
        .create = .{ .compensator = "marker", .payload = "new-epoch" },
    }, &new_buf);
    const next_body = try encodeCatchUpTestBody(.nop, &next_buf);
    _ = try fixture.logic.installCatchUpRecord(1, new_slice, 1, new_body);
    _ = try fixture.logic.installCatchUpRecord(1, new_slice + 1, 1, next_body);
    try testing.expectEqual(@as(u64, 6), log.applied_head);
    try testing.expectEqual(new_slice, fixture.sets[1].state);
    try testing.expect(fixture.sets[1].sessions.get(new_slice) != null);
    try testing.expectEqual(@as(usize, 2), fixture.sets[1].sessions.count());
}

test "phase 5 catch-up WAL refusal blocks install and retries without partial state" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try createWalFile(&fixture.ctrl, 1, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(1, 0, 0);
    try fillWalToFull(writer);
    try fillSlackFull(writer);

    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body = try encodeCatchUpTestBody(.{
        .create = .{ .compensator = "marker", .payload = "retry" },
    }, &body_buf);

    const log = &fixture.logic.logs[1];
    const head_before = writer.head;
    const free_before = fixture.consensus.free_len;

    try testing.expectError(error.WalFull, fixture.logic.installCatchUpRecord(1, 1, 1, body));
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
    try testing.expectEqual(@as(u64, 0), log.ring.len());
    try testing.expectEqual(free_before, fixture.consensus.free_len);
    try testing.expectEqual(head_before, writer.head);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(u128, 0), fixture.sets[1].applied[1]);
    try testing.expect(fixture.logic.walBackpressured());

    flushSyncToFile(writer);
    const retried = try fixture.logic.installCatchUpRecord(1, 1, 1, body);
    try testing.expectEqual(file.CatchUpInstallOutcome.installed, retried.outcome);
    try testing.expectEqual(@as(u64, 2), log.status.tail);
    try testing.expectEqual(@as(u64, 0), log.applied_head); // waits for successor
    try testing.expectEqual(@as(u128, 0), fixture.sets[1].applied[1]);
    try testing.expect(!fixture.logic.walBackpressured());

    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodeCatchUpTestBody(.nop, &nop_buf);
    _ = try fixture.logic.installCatchUpRecord(1, 2, 1, nop_body);
    try testing.expectEqual(@as(u64, 2), log.applied_head);
    try testing.expectEqual(@as(u128, 2), fixture.sets[1].applied[1]);
    try testing.expect(fixture.sets[1].sessions.get(1) != null);

    flushSyncToFile(writer);
    const entries = try readConsensusEntries(testing.allocator, &fixture.ctrl, 1, 0, 0);
    defer freeConsensusEntries(testing.allocator, entries);
    var records: usize = 0;
    var verdicts: usize = 0;
    for (entries) |e| switch (e.kind) {
        .record => {
            records += 1;
            try testing.expectEqual(wal.ConsensusStatus.committed, e.status);
        },
        .verdict => verdicts += 1,
    };
    try testing.expectEqual(@as(usize, 2), records);
    try testing.expectEqual(@as(usize, 0), verdicts);
}

test "phase 5 catch-up fatal WAL refusal stops without state mutation" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try createWalFile(&fixture.ctrl, 1, 0, 0);
    const writer = try fixture.ctrl.walOpenWrite(1, 0, 0);
    writer.fault(.IO);

    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body = try encodeCatchUpTestBody(.{
        .create = .{ .compensator = "marker", .payload = "fatal" },
    }, &body_buf);

    const log = &fixture.logic.logs[1];
    try testing.expectError(error.WalFaulted, fixture.logic.installCatchUpRecord(1, 1, 2, body));
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
    try testing.expectEqual(@as(usize, 0), fixture.sets[1].sessions.count());
    try testing.expectEqual(@as(?wal.WalError, error.WalFaulted), fixture.logic.walFatal());
}

test "phase 5 catch-up anonymous body and status validation" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var body_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const body = try encodeCatchUpTestBody(.nop, &body_buf);
    try testing.expectError(error.InvalidStatus, fixture.logic.installCatchUpRecord(1, 1, 0, body));
    try testing.expectError(error.InvalidStatus, fixture.logic.installCatchUpRecord(1, 1, 3, body));
    try testing.expectError(error.InvalidBody, fixture.logic.installCatchUpRecord(1, 1, 1, &.{}));
    const bogus = [_]u8{ 0xff, 0xff };
    try testing.expectError(error.InvalidBody, fixture.logic.installCatchUpRecord(1, 1, 1, &bogus));

    const log = &fixture.logic.logs[1];
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
}

test "phase 5 catch-up self-authored new-epoch continuation places until finalization reset" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initAsHost(1024, 1);
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    try fixture.place(0, .{ .isolate = .{
        .host_id = 0,
        .lost_host_state_id = 2,
    } }, 1, .committed);
    try fixture.place(0, .nop, 2, .committed);
    try fixture.logic.applyBatch(0);

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(@as(u64, 3), log.status.tail);
    try testing.expectEqual(@as(u64, 2), log.applied_head);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expect(fixture.logic.chainOf(0, 0).?.finished == false);

    const epoch_base = fixture.sets[0].state;
    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodeCatchUpTestBody(.nop, &nop_buf);

    // The first new-epoch slices have low bits 1 and 2 while the mirrored
    // log positions continue at 3 and 4 until finalization resets the log.
    const first = try fixture.logic.installCatchUpRecord(0, epoch_base + 1, 1, nop_body);
    try testing.expectEqual(file.CatchUpInstallOutcome.installed, first.outcome);
    try testing.expectEqual(@as(u64, 3), first.position);
    const second = try fixture.logic.installCatchUpRecord(0, epoch_base + 2, 1, nop_body);
    try testing.expectEqual(@as(u64, 4), second.position);
    try testing.expectEqual(@as(u64, 5), log.status.tail);
    try testing.expectEqual(epoch_base + 1, log.ring.retainedAt(3).?.slice);
    try testing.expectEqual(epoch_base + 2, log.ring.retainedAt(4).?.slice);
    try testing.expectEqual(@as(u64, 4), log.applied_head);

    var finish_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const finish_body = try encodeCatchUpTestBody(.{
        .capture_finish = .{ .lost_host_id = 0, .host_id = 0, .host_state_id = 1 },
    }, &finish_buf);
    const finish = try fixture.logic.installCatchUpRecord(0, epoch_base + 3, 1, finish_body);
    try testing.expectEqual(@as(u64, 5), finish.position);
    const tail_nop = try fixture.logic.installCatchUpRecord(0, epoch_base + 4, 1, nop_body);
    try testing.expectEqual(@as(u64, 6), tail_nop.position);

    try testing.expect(fixture.logic.chainOf(0, 0).?.finished);
    // Finalization resets the mirrored log to position one.
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 1), log.status.head);
    try testing.expectEqual(@as(u64, 1), log.ring.tail);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
}


// ============================================================================
// Phase 8: isolation gates, restart continuation, and epoch-reset boundary
// ============================================================================

test "phase 8 catch-up install closes the isolation hold-off only when the gap is applied" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try file.seedSessions(&fixture, 1, 2);
    // A seen position 6 past the local tail blocks any cutoff.
    fixture.logic.logs[1].noteSeen(6);
    try testing.expect(!fixture.logic.replicaReadyForIsolation(1));
    try testing.expectEqual(@as(?file.Isolate, null), fixture.logic.proposedIsolation(1));

    var create_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const create_body = try encodeCatchUpTestBody(.{
        .create = .{ .compensator = "marker", .payload = "gap" },
    }, &create_buf);
    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodeCatchUpTestBody(.nop, &nop_buf);

    // Catch-up installs canonical positions 4..6; the mutating record at 4
    // needs its successor verdict before it applies.
    try testing.expectEqual(
        file.CatchUpInstallOutcome.installed,
        (try fixture.logic.installCatchUpRecord(1, 4, 1, create_body)).outcome,
    );
    try testing.expect(!fixture.logic.replicaReadyForIsolation(1));
    try testing.expectEqual(@as(?file.Isolate, null), fixture.logic.proposedIsolation(1));
    try testing.expectEqual(
        file.CatchUpInstallOutcome.installed,
        (try fixture.logic.installCatchUpRecord(1, 5, 1, nop_body)).outcome,
    );
    try testing.expectEqual(
        file.CatchUpInstallOutcome.installed,
        (try fixture.logic.installCatchUpRecord(1, 6, 1, nop_body)).outcome,
    );
    try testing.expect(fixture.logic.replicaReadyForIsolation(1));
    const proposal = fixture.logic.proposedIsolation(1) orelse return error.MissingProposal;
    try testing.expectEqual(@as(u128, 4), proposal.lost_host_state_id);

    // A further committed-but-unapplied position above the frontier holds the
    // cutoff again instead of proposing a stale one.
    var create2_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const create2_body = try encodeCatchUpTestBody(.{
        .create = .{ .compensator = "marker", .payload = "held" },
    }, &create2_buf);
    try testing.expectEqual(
        file.CatchUpInstallOutcome.installed,
        (try fixture.logic.installCatchUpRecord(1, 7, 1, create2_body)).outcome,
    );
    try testing.expect(!fixture.logic.replicaReadyForIsolation(1));
    try testing.expectEqual(@as(?file.Isolate, null), fixture.logic.proposedIsolation(1));
    try testing.expectEqual(
        file.CatchUpInstallOutcome.installed,
        (try fixture.logic.installCatchUpRecord(1, 8, 1, nop_body)).outcome,
    );
    try testing.expect(fixture.logic.replicaReadyForIsolation(1));
    try testing.expectEqual(@as(u128, 7), fixture.logic.proposedIsolation(1).?.lost_host_state_id);
}

test "phase 8 self-authored continuation is intact until finalization resets the log generation" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.initAsHost(1024, 1);
    defer fixture.deinit();

    fixture.sets[0].state = 2;
    try fixture.place(0, .{ .isolate = .{
        .host_id = 0,
        .lost_host_state_id = 2,
    } }, 1, .committed);
    try fixture.place(0, .nop, 2, .committed);
    try fixture.logic.applyBatch(0);

    const log = &fixture.logic.logs[0];
    try testing.expectEqual(@as(u64, 3), log.status.tail);
    try testing.expectEqual(@as(u64, 2), log.applied_head);
    try testing.expectEqual(@as(u32, 1), state.epochOf(fixture.sets[0].state));
    try testing.expect(!fixture.logic.chainOf(0, 0).?.finished);
    const gen_before = fixture.logic.logResetGeneration(0);

    const epoch_base = fixture.sets[0].state;
    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodeCatchUpTestBody(.nop, &nop_buf);

    // New-epoch slices continue on the old mirrored positions until the
    // self-authored finish resets the log.
    const first = try fixture.logic.installCatchUpRecord(0, epoch_base + 1, 1, nop_body);
    try testing.expectEqual(@as(u64, 3), first.position);
    const second = try fixture.logic.installCatchUpRecord(0, epoch_base + 2, 1, nop_body);
    try testing.expectEqual(@as(u64, 4), second.position);
    try testing.expectEqual(gen_before, fixture.logic.logResetGeneration(0));
    try testing.expectEqual(@as(u64, 5), log.status.tail);
    try testing.expectEqual(epoch_base + 1, log.ring.retainedAt(3).?.slice);
    try testing.expectEqual(epoch_base + 2, log.ring.retainedAt(4).?.slice);

    var finish_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const finish_body = try encodeCatchUpTestBody(.{
        .capture_finish = .{ .lost_host_id = 0, .host_id = 0, .host_state_id = 1 },
    }, &finish_buf);
    const finish = try fixture.logic.installCatchUpRecord(0, epoch_base + 3, 1, finish_body);
    try testing.expectEqual(@as(u64, 5), finish.position);
    // The committed capture_finish is a mutating chain command: it applies
    // once its successor verdict exists, still on the old mirrored position.
    const tail_nop = try fixture.logic.installCatchUpRecord(0, epoch_base + 4, 1, nop_body);
    try testing.expectEqual(@as(u64, 6), tail_nop.position);
    try testing.expect(fixture.logic.chainOf(0, 0).?.finished);
    // Finalization resets the mirrored log and bumps the reset generation.
    try testing.expectEqual(@as(u64, 1), log.status.tail);
    try testing.expectEqual(@as(u64, 1), log.status.head);
    try testing.expectEqual(@as(u64, 0), log.applied_head);
    try testing.expectEqual(gen_before +% 1, fixture.logic.logResetGeneration(0));
}

test "phase 5 installSnapshotSections resets the log seed state and reconciles runtime refs" {
    var fixture: file.ClusterFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 1;
    const log = &fixture.logic.logs[host];
    const free_before = fixture.consensus.free_len;

    // A live buffered record plus pending state, and own-log runtime marks.
    const pushed = log.pushSlot(0);
    const buffer = try fixture.ctrl.allocOpBuffer(&fixture.consensus);
    @memset(buffer[0..32], 0x3c);
    log.entry(pushed.pos).* = .{ .slice = 0x90, .body = buffer[0..32], .kind = .nop };
    log.pending = pushed.pos;
    log.known_high = pushed.pos + 5;

    const own: u8 = 0;
    try fixture.logic.isolation.chains.append(std.testing.allocator, .{
        .lost_host = host,
        .epoch = 0,
        .planned_host = host,
        .planned_position = pushed.pos,
        .planned_slice = 0x90,
        .planned_kind = .capture,
    });
    try fixture.logic.isolation.chains.append(std.testing.allocator, .{
        .lost_host = 2,
        .epoch = 5,
    });
    try fixture.logic.isolation.targets.append(std.testing.allocator, .{
        .lost_host = host,
        .epoch = 0,
        .planned_host = host,
        .planned_position = pushed.pos,
        .planned_slice = 0x90,
        .applied_host = host,
        .applied_slice = 0x91,
    });
    fixture.logic.ticker_last = .{ .position = 1, .session_id = 7 };
    fixture.logic.carrier = .{ .position = 1, .count = 1 };
    fixture.logic.pending_epoch_reset = host;
    fixture.logic.lifecycle_committed[0] = .{ .host = host, .slice = 0x90 };
    fixture.logic.lifecycle_committed[1] = .{ .host = 0, .slice = 0x55 };
    fixture.logic.lifecycle_committed_len = 2;

    const new_members = [_]u128{0x42};
    const new_chains = [_]state.ChainPersisted{
        .{
            .key = .{ .lost_host = host, .epoch = 0 },
            .terminal = 0x41,
            .last_host = 0,
            .last_state = 0x42,
            .members = &new_members,
        },
    };
    var frontier = [_]u128{ 0x50, 0x50, 0x50 };
    const bases = [_]state.BaseEntry{
        .{ .host = 0, .base = .{ .slice = 0x50, .frontier = &frontier } },
    };
    const persisted: state.LogPersisted = .{
        .chains = &new_chains,
        .bases = &bases,
    };

    const gen_before = fixture.logic.logResetGeneration(host);
    try fixture.logic.installSnapshotSections(host, &persisted);

    try std.testing.expectEqual(free_before, fixture.consensus.free_len);
    try std.testing.expectEqual(@as(u64, 1), log.status.tail);
    try std.testing.expectEqual(@as(u64, 0), log.applied_head);
    try std.testing.expectEqual(@as(u64, 0), log.known_high);
    try std.testing.expectEqual(@as(?u64, null), log.pending);
    try std.testing.expectEqual(gen_before +% 1, fixture.logic.logResetGeneration(host));

    // Replaced sections and monotonic base on the other log.
    try std.testing.expectEqual(@as(u128, 0x42), log.chains.getPtr(.{ .lost_host = host, .epoch = 0 }).?.last_state);
    try std.testing.expectEqual(@as(u128, 0x50), fixture.logic.logs[0].base.?.slice);

    // Runtime refs pointing at the replaced mirror log are cleared/rebound.
    try std.testing.expectEqual(@as(usize, 1), fixture.logic.isolation.chains.items.len);
    try std.testing.expectEqual(@as(?u8, null), fixture.logic.isolation.chains.items[0].planned_host);
    try std.testing.expectEqual(@as(?u8, null), fixture.logic.isolation.targets.items[0].planned_host);
    try std.testing.expectEqual(@as(?u8, null), fixture.logic.isolation.targets.items[0].applied_host);
    try std.testing.expectEqual(@as(?u8, null), fixture.logic.pending_epoch_reset);
    try std.testing.expectEqual(@as(usize, 1), fixture.logic.lifecycle_committed_len);
    try std.testing.expectEqual(@as(u8, 0), fixture.logic.lifecycle_committed[0].host);
    // Mirror install leaves the own log's carrier/ticker/compensated marks.
    try std.testing.expectEqual(@as(u16, 1), fixture.logic.carrier.count);
    try std.testing.expect(fixture.logic.ticker_last != null);
    try std.testing.expectEqual(@as(u8, 0), own);

    // Next canonical record seeds at its position without a Gap.
    var nop_buf: [cluster_transport.FRAME_CAP]u8 = undefined;
    const nop_body = try encodeCatchUpTestBody(.nop, &nop_buf);
    const state_y: u128 = 0x100;
    const installed = try fixture.logic.installCatchUpRecord(host, state_y + 1, 1, nop_body);
    try std.testing.expectEqual(file.CatchUpInstallOutcome.installed, installed.outcome);
    try std.testing.expectEqual(@as(u64, state_y + 1), installed.position);
    try std.testing.expectEqual(@as(u128, state_y + 1), log.ring.retainedAt(@intCast(state_y + 1)).?.slice);
}
