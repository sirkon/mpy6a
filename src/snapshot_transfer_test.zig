//! Tests for `snapshot_transfer.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const cluster_transport = @import("cluster_transport.zig");
const state = @import("state.zig");
const resources = @import("resources.zig");
const wal = @import("wal.zig");
const snapshot = @import("snapshot.zig");

const file = @import("snapshot_transfer.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "snapshot header round-trips at little-endian boundaries" {
    const testing = std.testing;

    const cases = [_]file.Header{
        .{ .host_idx = 0, .index_idx = 0, .state = 0, .dump_len = 0 },
        .{
            .host_idx = 255,
            .index_idx = 65535,
            .state = std.math.maxInt(u128),
            .dump_len = std.math.maxInt(u64),
        },
        .{
            .host_idx = 1,
            .index_idx = 0x1234,
            .state = 0x00112233445566778899aabbccddeeff,
            .dump_len = 0x0102030405060708,
        },
    };

    for (cases) |header| {
        var buf: [file.HEADER_LEN]u8 = undefined;
        const len = try file.encodeHeader(&buf, header);
        try testing.expectEqual(@as(usize, file.HEADER_LEN), len);

        // The fixed field offsets, checked independently of the decoder.
        try testing.expectEqual(header.host_idx, buf[0]);
        try testing.expectEqual(header.index_idx, std.mem.readInt(u16, buf[1..3], .little));
        try testing.expectEqual(
            @as(u64, @truncate(header.state)),
            std.mem.readInt(u64, buf[3..11], .little),
        );
        try testing.expectEqual(
            @as(u64, @truncate(header.state >> 64)),
            std.mem.readInt(u64, buf[11..19], .little),
        );
        try testing.expectEqual(header.dump_len, std.mem.readInt(u64, buf[19..27], .little));

        const decoded = try file.decodeHeader(&buf);
        try testing.expectEqual(header.host_idx, decoded.host_idx);
        try testing.expectEqual(header.index_idx, decoded.index_idx);
        try testing.expectEqual(header.state, decoded.state);
        try testing.expectEqual(header.dump_len, decoded.dump_len);
    }

    // One known header spells out the full 27-byte little-endian wire image.
    var known: [file.HEADER_LEN]u8 = undefined;
    _ = try file.encodeHeader(&known, .{
        .host_idx = 0xAB,
        .index_idx = 0x1234,
        .state = 0x112233445566778899aabbccddeeff00,
        .dump_len = 0x0102030405060708,
    });
    const expected = [_]u8{
        0xAB, 0x34, 0x12,
        0x00, 0xFF, 0xEE,
        0xDD, 0xCC, 0xBB,
        0xAA, 0x99, 0x88,
        0x77, 0x66, 0x55,
        0x44, 0x33, 0x22,
        0x11, 0x08, 0x07,
        0x06, 0x05, 0x04,
        0x03, 0x02, 0x01,
    };
    try testing.expectEqualSlices(u8, &expected, &known);
}

test "snapshot header codec rejects short, oversized and trailing buffers" {
    const testing = std.testing;

    const header = file.Header{
        .host_idx = 9,
        .index_idx = 0x5678,
        .state = 0xfeedface,
        .dump_len = 42,
    };

    var short: [file.HEADER_LEN - 1]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, file.encodeHeader(&short, header));

    // A larger destination is accepted; only the 27-byte prefix is the header.
    var larger: [file.HEADER_LEN + 4]u8 = @splat(0xAA);
    const len = try file.encodeHeader(&larger, header);
    try testing.expectEqual(@as(usize, file.HEADER_LEN), len);
    try testing.expectEqual(@as(u8, 0xAA), larger[file.HEADER_LEN]);
    try testing.expectEqual(@as(u8, 0xAA), larger[file.HEADER_LEN + 3]);

    var encoded: [file.HEADER_LEN]u8 = undefined;
    _ = try file.encodeHeader(&encoded, header);

    // Every truncation, including an empty buffer, is refused strictly.
    var n: usize = 0;
    while (n < file.HEADER_LEN) : (n += 1) {
        try testing.expectError(error.TruncatedInput, file.decodeHeader(encoded[0..n]));
    }

    // A trailing byte after the fixed header is also refused strictly.
    var extra: [file.HEADER_LEN + 1]u8 = undefined;
    @memcpy(extra[0..file.HEADER_LEN], &encoded);
    extra[file.HEADER_LEN] = 0;
    try testing.expectError(error.TrailingBytes, file.decodeHeader(&extra));

    var extra_two: [file.HEADER_LEN + 2]u8 = undefined;
    @memcpy(extra_two[0..file.HEADER_LEN], &encoded);
    extra_two[file.HEADER_LEN] = 0;
    extra_two[file.HEADER_LEN + 1] = 0;
    try testing.expectError(error.TrailingBytes, file.decodeHeader(&extra_two));
}

test "snapshot header validation rejects target and length mismatches without allocation" {
    const testing = std.testing;

    // Validation takes no allocator and touches no buffer: an invalid header
    // fails purely, before any dump bytes can be allocated for the transfer.
    const header = file.Header{
        .host_idx = 2,
        .index_idx = 7,
        .state = 0xfeed,
        .dump_len = 64,
    };
    try file.validateHeader(header, 2, 7, 0);
    try file.validateHeader(header, 2, 7, 63);
    try file.validateHeader(header, 2, 7, 64);

    try testing.expectError(error.HostMismatch, file.validateHeader(header, 1, 7, 0));
    try testing.expectError(error.IndexMismatch, file.validateHeader(header, 2, 8, 0));
    try testing.expectError(error.LengthMismatch, file.validateHeader(header, 2, 7, 65));
    try testing.expectError(error.LengthMismatch, file.validateReceivedLength(header, 65));

    try file.validateCompleteLength(header, 64);
    try testing.expectError(error.LengthMismatch, file.validateCompleteLength(header, 63));
    try testing.expectError(error.LengthMismatch, file.validateCompleteLength(header, 65));

    // An empty dump is complete at zero and accepts no received byte.
    const empty = file.Header{ .host_idx = 0, .index_idx = 0, .state = 1, .dump_len = 0 };
    try file.validateHeader(empty, 0, 0, 0);
    try file.validateCompleteLength(empty, 0);
    try testing.expectError(error.LengthMismatch, file.validateHeader(empty, 0, 0, 1));
    try testing.expectError(error.LengthMismatch, file.validateCompleteLength(empty, 1));

    // A received-buffer length that cannot fit the declared dump length fails
    // on every wrong target combination too.
    const large = file.Header{
        .host_idx = 255,
        .index_idx = 65535,
        .state = std.math.maxInt(u128),
        .dump_len = std.math.maxInt(u64),
    };
    try testing.expectError(error.HostMismatch, file.validateHeader(large, 0, 65535, 0));
    try testing.expectError(error.IndexMismatch, file.validateHeader(large, 255, 0, 0));
    if (@sizeOf(usize) >= @sizeOf(u64)) {
        try file.validateReceivedLength(large, std.math.maxInt(usize));
    } else {
        try testing.expectError(error.Overflow, file.validateReceivedLength(large, std.math.maxInt(usize)));
    }
}

test "dump chunks split at 0, 1, 4062, 4063 and 4064 bytes without copying" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const lengths = [_]usize{ 0, 1, 4062, 4063, 4064, 8126, 4063 * 2 + 17 };
    for (lengths) |length| {
        const dump = try allocator.alloc(u8, length);
        defer allocator.free(dump);
        for (dump, 0..) |*byte, idx| byte.* = @truncate((idx % 251) + 1);

        var cursor = file.DumpCursor.init(@intCast(length));
        var sent: usize = 0;
        var chunks: usize = 0;
        while (true) {
            const next = try file.nextDumpChunk(dump, cursor);
            if (next == null) break;
            const chunk = next.?;

            const expected_len = @min(file.DUMP_CHUNK_MAX, length - sent);
            try testing.expectEqual(@as(u64, @intCast(sent)), chunk.offset);
            try testing.expectEqual(expected_len, chunk.bytes.len);
            try testing.expectEqual(@as(u64, @intCast(sent + expected_len)), chunk.next_offset);
            try testing.expectEqual(expected_len, try cursor.nextLen());
            try testing.expectEqualSlices(u8, dump[sent..][0..expected_len], chunk.bytes);

            // Zero-copy: the chunk is a view inside the original dump buffer.
            const dump_start = @intFromPtr(dump.ptr);
            const chunk_start = @intFromPtr(chunk.bytes.ptr);
            try testing.expect(chunk_start >= dump_start);
            try testing.expect(chunk_start + chunk.bytes.len <= dump_start + dump.len);

            // Splitting is pure: the cursor only moves through advance.
            try testing.expectEqual(@as(u64, @intCast(sent)), cursor.offset);
            try cursor.advance(chunk.bytes.len);
            try testing.expectEqual(chunk.next_offset, cursor.offset);

            sent += chunk.bytes.len;
            chunks += 1;
        }

        try testing.expectEqual(length, sent);
        try testing.expect(cursor.done());
        try testing.expectEqual(@as(u64, 0), cursor.remaining());
        try testing.expectEqual(@as(usize, 0), try cursor.nextLen());
        try testing.expect((try file.nextDumpChunk(dump, cursor)) == null);

        const expected_chunks: usize = if (length == 0) 0 else (length + file.DUMP_CHUNK_MAX - 1) / file.DUMP_CHUNK_MAX;
        try testing.expectEqual(expected_chunks, chunks);

        // The boundary sizes have their exact chunk shapes.
        switch (length) {
            0 => try testing.expectEqual(@as(usize, 0), chunks),
            1 => try testing.expectEqual(@as(usize, 1), chunks),
            4062 => try testing.expectEqual(@as(usize, 1), chunks),
            4063 => try testing.expectEqual(@as(usize, 1), chunks),
            4064 => try testing.expectEqual(@as(usize, 2), chunks),
            else => {},
        }
    }

    // The exact 4064-byte split is 4063 followed by 1 byte.
    const dump_4064 = try allocator.alloc(u8, 4064);
    defer allocator.free(dump_4064);
    @memset(dump_4064, 0x5a);
    var cursor = file.DumpCursor.init(4064);
    const first = (try file.nextDumpChunk(dump_4064, cursor)).?;
    try testing.expectEqual(@as(usize, 4063), first.bytes.len);
    try testing.expectEqual(@as(u64, 4063), first.next_offset);
    try cursor.advance(first.bytes.len);
    const second = (try file.nextDumpChunk(dump_4064, cursor)).?;
    try testing.expectEqual(@as(usize, 1), second.bytes.len);
    try testing.expectEqual(@as(u64, 4064), second.next_offset);
    try cursor.advance(second.bytes.len);
    try testing.expect(cursor.done());
}

test "dump cursor enforces exact length, bounds and checked advancement" {
    const testing = std.testing;

    var cursor = file.DumpCursor.init(10);
    try cursor.advance(4);
    try testing.expectEqual(@as(u64, 6), cursor.remaining());
    try testing.expectEqual(@as(usize, 6), try cursor.nextLen());
    try cursor.advance(6);
    try testing.expect(cursor.done());
    try testing.expectError(error.LengthMismatch, cursor.advance(1));

    // Advancing past the declared dump length is refused.
    var overshoot = file.DumpCursor.init(10);
    try testing.expectError(error.LengthMismatch, overshoot.advance(11));
    try testing.expectEqual(@as(u64, 0), overshoot.offset);

    // A dump slice whose length disagrees with the cursor is a length mismatch.
    const nine: [9]u8 = @splat(0);
    try testing.expectError(error.LengthMismatch, file.nextDumpChunk(&nine, overshoot));
    const ten: [10]u8 = @splat(0);
    const done = file.DumpCursor{ .dump_len = 10, .offset = 10 };
    try testing.expect((try file.nextDumpChunk(&ten, done)) == null);

    // An offset already beyond the dump length is reported on every read.
    var past = file.DumpCursor{ .dump_len = 10, .offset = 11 };
    try testing.expectError(error.OffsetPastDump, past.nextLen());
    try testing.expectError(error.OffsetPastDump, past.advance(0));
    try testing.expectError(error.OffsetPastDump, file.nextDumpChunk(&ten, past));

    // Checked addition: advancing near u64 max cannot wrap.
    var overflow = file.DumpCursor{
        .dump_len = std.math.maxInt(u64),
        .offset = std.math.maxInt(u64) - 1,
    };
    try testing.expectError(error.Overflow, overflow.advance(2));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), overflow.offset);
}

test "snapshot transfer constants and delivery arms keep snapshot non-final" {
    const testing = std.testing;

    try testing.expectEqual(@as(usize, 27), file.HEADER_LEN);
    try testing.expectEqual(@as(usize, 4063), file.DUMP_CHUNK_MAX);
    try testing.expectEqual(cluster_transport.CHUNK_DATA_MAX, file.DUMP_CHUNK_MAX);
    try testing.expectEqual(false, file.SNAPSHOT_FINAL);

    const phases = [_]file.Phase{ .header, .data, .final_log };
    try testing.expectEqual(@as(usize, 3), phases.len);
    try testing.expectEqualStrings("header", @tagName(file.Phase.header));
    try testing.expectEqualStrings("data", @tagName(file.Phase.data));
    try testing.expectEqualStrings("final_log", @tagName(file.Phase.final_log));

    var wire: [cluster_transport.FRAME_CAP]u8 = undefined;

    const snapshot_arm = file.snapshotDelivery("chunk");
    switch (snapshot_arm) {
        .snapshot => |arm| {
            try testing.expectEqualStrings("chunk", arm.data);
            try testing.expect(!arm.final);
        },
        else => return error.ExpectedSnapshotArm,
    }
    const encoded_len = try cluster_transport.encodeSnapshotDelivery(&wire, snapshot_arm);
    const decoded = try cluster_transport.decodeSnapshotDelivery(wire[0..encoded_len]);
    switch (decoded) {
        .snapshot => |arm| {
            try testing.expectEqualStrings("chunk", arm.data);
            try testing.expect(!arm.final);
        },
        else => return error.ExpectedSnapshotArm,
    }

    const final_log_arm = file.finalLogDelivery();
    switch (final_log_arm) {
        .log => |arm| {
            try testing.expectEqualStrings("", arm.data);
            try testing.expect(arm.final);
        },
        else => return error.ExpectedLogArm,
    }
    const final_len = try cluster_transport.encodeSnapshotDelivery(&wire, final_log_arm);
    const decoded_final = try cluster_transport.decodeSnapshotDelivery(wire[0..final_len]);
    switch (decoded_final) {
        .log => |arm| {
            try testing.expectEqualStrings("", arm.data);
            try testing.expect(arm.final);
        },
        else => return error.ExpectedLogArm,
    }
}

test "test registry line builder renders a line the controller accepts" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var fixture: resources.RegistryFixture = undefined;
    try fixture.init(2, 3);
    defer fixture.deinit();

    try fixture.ctrl.ensureIndexDir(0);
    const registry_path = try fixture.ctrl.registryPath(0);
    defer allocator.free(registry_path);

    const snapshot_path = "snapshot.1.0.0000000000000000000000000000002a";
    const wal_path = "wal.1.0.0000000000000000000000000000002a";
    const state_id: u128 = 0x0123456789abcdeffedcba9876543210;

    const line = try file.testRegistryLine(allocator, 1, snapshot_path, wal_path, state_id);
    defer allocator.free(line);
    try testing.expect(std.mem.endsWith(u8, line, "\n"));

    try resources.writeRawFile(registry_path, line);
    const entries = (try fixture.ctrl.loadRegistry(0)).?;
    defer fixture.ctrl.freeRegistry(entries);

    try testing.expectEqual(@as(usize, 1), entries.len);
    const entry = resources.Controller.lastLineFor(entries, 1).?;
    try testing.expectEqual(@as(u8, 1), entry.host_idx);
    try testing.expectEqualStrings(snapshot_path, entry.snapshot_path);
    try testing.expectEqualStrings(wal_path, entry.wal_path);
    try testing.expectEqual(state_id, entry.state);
}

test "test snapshot dump builder round-trips through loadIndexState" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var fixture: resources.RegistryFixture = undefined;
    try fixture.init(2, 3);
    defer fixture.deinit();

    var st: state.IndexState = undefined;
    try fixture.ctrl.initIndexState(&st);
    defer fixture.ctrl.deinitIndexState(&st);

    st.state = 0x2aa;
    st.terminal = 0x1bb;
    st.applied[1] = 0x2aa;

    const dump = try file.testSnapshotDump(&fixture.ctrl, &st, null);
    defer allocator.free(dump);

    try testing.expect(dump.len >= 2);
    try testing.expectEqual(
        state.SNAPSHOT_VERSION,
        std.mem.readInt(u16, dump[0..2], .little),
    );

    var loaded = try fixture.ctrl.loadIndexState(dump);
    defer fixture.ctrl.deinitLoadedIndex(&loaded);

    // The loader leaves the tag state to be restored from the registry line.
    try testing.expectEqual(@as(u128, 0), loaded.st.state);
    try testing.expectEqual(st.terminal, loaded.st.terminal);
    try testing.expectEqual(st.applied.len, loaded.st.applied.len);
    try testing.expectEqual(st.applied[1], loaded.st.applied[1]);
}

test "test WAL tail builder writes decided and undecided tagged records" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var fixture: resources.WalFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const host: u8 = 0;
    const index: u16 = 0;
    const tag: u128 = 0x55;
    const records = [_]file.TestWalRecord{
        .{ .slice = 0x101, .position = 1, .status = .committed, .op = .nop },
        .{
            .slice = 0x102,
            .position = 2,
            .status = .rejected,
            .op = .{ .create = .{ .compensator = "marker", .payload = "hello" } },
        },
        // No terminal status: an undecided tail record.
        .{ .slice = 0x103, .position = 3, .op = .nop },
    };
    try file.testWriteWalTail(&fixture.ctrl, host, index, tag, &records);

    const reader = try fixture.ctrl.walOpenRead(host, index, tag);
    defer fixture.ctrl.walCloseRead(reader);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var builder = snapshot.ConsensusTailBuilder.init(arena.allocator(), host);
    defer builder.deinit();

    const process = try reader.beginRead(allocator, .read_all);
    defer reader.endRead(allocator, process);

    var pending = try process.advance();
    var seen: usize = 0;
    while (!process.done) {
        if (pending) |request| {
            const res = std.os.linux.pread(
                reader.fd,
                request.dst.ptr,
                request.dst.len,
                @intCast(request.offset),
            );
            const errno = std.os.linux.errno(res);
            if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
            process.consume(res);
            pending = null;
        }
        while (try process.nextRecord()) |record| {
            const entry = switch (try wal.decodeEntry(record.op)) {
                .legacy => return error.UnexpectedLegacyEntry,
                .consensus => |decoded| decoded,
            };
            try builder.observe(entry);
            seen += 1;
        }
        if (process.done) break;
        pending = try process.advance();
    }

    try testing.expectEqual(@as(usize, 3), seen);
    const tail = try builder.finish(0);
    try testing.expect(tail.has_positions);
    try testing.expectEqual(@as(usize, 3), tail.records.len);

    try testing.expectEqual(@as(u128, 0x101), tail.records[0].slice);
    try testing.expectEqual(@as(?u64, 1), tail.records[0].position);
    try testing.expectEqual(@as(?state.OpStatus, .committed), tail.records[0].status);
    try testing.expectEqual(@as(u128, 0x102), tail.records[1].slice);
    try testing.expectEqual(@as(?u64, 2), tail.records[1].position);
    try testing.expectEqual(@as(?state.OpStatus, .rejected), tail.records[1].status);
    try testing.expectEqual(@as(u128, 0x103), tail.records[2].slice);
    try testing.expectEqual(@as(?u64, 3), tail.records[2].position);
    try testing.expectEqual(@as(?state.OpStatus, null), tail.records[2].status);
}
