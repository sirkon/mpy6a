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

    fn record(self: *ReplaySink, state_idx: u128, body: []const u8) anyerror!void {
        var r = binary.Reader.init(body);
        const decoded = try file.decodeLogBody(&r, &.{});
        switch (decoded.op) {
            .delay => |delay_record| {
                if (state_idx > self.st.state) self.st.state = state_idx;
                _ = try self.st.replay_queue.delayHead(delay_record.retry_time);
            },
            else => _ = try file.applyDecoded(self.ctrl, self.st, state_idx, decoded.op),
        }
        self.applied += 1;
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

fn writeSyncToFile(writer: *wal.WalWriteFile, state_idx: u128, floor: u128, op: []u8) !void {
    try writer.write(state_idx, floor, op);
    flushSyncToFile(writer);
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
        try writeSyncToFile(writer, plan.slice, plan.floor, plan.body);
        try testing.expectEqual(plan.slice, writer.head);
        stream_len += wal.framedLen(plan.body.len);
        fixture.logic.commitMutation(seq.slice(), 0, 0);
        applied += 1;
    }

    var pad_storage: [2048]u8 = @splat('p');
    const page: usize = fixture.cfg.wal.lba();
    var chosen: ?usize = null;
    var n: usize = 0;
    while (n <= pad_storage.len) : (n += 1) {
        const padded = file.LogOp{ .create = .{ .compensator = "marker", .payload = pad_storage[0..n] } };
        const body_len = try file.encodedBodyLen(padded);
        if ((stream_len + wal.framedLen(body_len)) % page == 0) {
            chosen = n;
            break;
        }
    }
    try testing.expect(chosen != null);

    const last = try fixture.logic.onMutation(0, .{
        .create = .{ .compensator = "marker", .payload = pad_storage[0..chosen.?] },
    });
    try writeSyncToFile(writer, last.items[0].slice, last.items[0].floor, last.items[0].body);
    fixture.logic.commitMutation(last.slice(), 0, 0);
    applied += 1;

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
