//! Tests for `logging.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const blog = @import("blog");
const zigring = @import("zigring");
const slots = @import("slots.zig");
const config = @import("config.zig");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");

const file = @import("logging.zig");
const consensus_driver = @import("consensus_driver.zig");

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "test logging" {
    var cfg: config.Config = .{ .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } } };
    var lt: resources.Controller = undefined;
    try lt.init(std.testing.allocator, &cfg);
    defer lt.deinit();
    var logger = try lt.getInitLogger();
    defer lt.releaseLogger(logger);

    logger.logger.warn("hello", .{ .reply = "world" });
}

/// Redirects the process stderr descriptor to an anonymous memory file while
/// a logger with the JSON sink writes through it. The JSON sink renders to
/// fd 2 synchronously, so reading the file yields exactly the emitted lines.
const StderrCapture = struct {
    file_fd: std.posix.fd_t,
    saved_fd: std.posix.fd_t,
    active: bool = true,

    fn begin() !StderrCapture {
        const raw = std.os.linux.memfd_create("mpy6a-logging-test", 0);
        const mem_errno = std.os.linux.errno(raw);
        if (mem_errno != .SUCCESS) return std.posix.unexpectedErrno(mem_errno);
        const file_fd: std.posix.fd_t = @intCast(raw);
        errdefer _ = std.os.linux.close(file_fd);

        const saved_raw = std.os.linux.dup(2);
        const dup_errno = std.os.linux.errno(saved_raw);
        if (dup_errno != .SUCCESS) return std.posix.unexpectedErrno(dup_errno);
        const saved_fd: std.posix.fd_t = @intCast(saved_raw);
        errdefer _ = std.os.linux.close(saved_fd);

        const replaced = std.os.linux.dup2(file_fd, 2);
        const replace_errno = std.os.linux.errno(replaced);
        if (replace_errno != .SUCCESS) return std.posix.unexpectedErrno(replace_errno);
        return .{ .file_fd = file_fd, .saved_fd = saved_fd };
    }

    fn restore(self: *StderrCapture) !void {
        if (!self.active) return;
        const replaced = std.os.linux.dup2(self.saved_fd, 2);
        const errno = std.os.linux.errno(replaced);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        _ = std.os.linux.close(self.saved_fd);
        self.active = false;
    }

    fn finish(self: *StderrCapture) ![]u8 {
        try self.restore();
        defer _ = std.os.linux.close(self.file_fd);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(std.testing.allocator);
        var buf: [4096]u8 = undefined;
        var offset: usize = 0;
        while (true) {
            const res = std.os.linux.pread(self.file_fd, &buf, buf.len, @intCast(offset));
            const errno = std.os.linux.errno(res);
            if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
            if (res == 0) break;
            try out.appendSlice(std.testing.allocator, buf[0..res]);
            offset += res;
        }
        return out.toOwnedSlice(std.testing.allocator);
    }

    fn cancel(self: *StderrCapture) void {
        if (!self.active) return;
        _ = std.os.linux.dup2(self.saved_fd, 2);
        _ = std.os.linux.close(self.saved_fd);
        _ = std.os.linux.close(self.file_fd);
        self.active = false;
    }
};

test "structured JSON sink writes one complete object per line" {
    var cfg: config.Config = .{ .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } } };
    cfg.logging = .{
        .method = .{ .json = {} },
        .pool_capacity = 64,
        .pool_frame_size = config.bytes(1024),
    };
    var lt: resources.Controller = undefined;
    try lt.init(std.testing.allocator, &cfg);
    defer lt.deinit();
    var logger = try lt.getInitLogger();
    defer lt.releaseLogger(logger);

    var capture = try StderrCapture.begin();
    defer capture.cancel();

    const fields = [_]file.Field{
        .{ .name = "event", .value = .{ .string = "isolation_start" } },
        .{ .name = "ring_idx", .value = .{ .uint = 3 } },
        .{ .name = "index_idx", .value = .{ .uint = 2 } },
        .{ .name = "lost_host_id", .value = .{ .uint = 1 } },
        .{ .name = "epoch", .value = .{ .uint = 7 } },
        .{ .name = "cutoff", .value = .{ .string = "340282366920938463463374607431768211455" } },
        .{ .name = "point_host", .value = .{ .uint = 2 } },
        .{ .name = "point_slice", .value = .{ .string = "12345678901234567890" } },
        .{ .name = "phase", .value = .{ .string = "commit" } },
        .{ .name = "outcome", .value = .{ .string = "applied" } },
        .{ .name = "durable_prior_state", .value = .{ .boolean = true } },
    };
    file.writeStructured(&logger.logger, "isolation_start", &fields);

    const step_fields = [_]file.Field{
        .{ .name = "event", .value = .{ .string = "isolation_capture_step" } },
        .{ .name = "ring_idx", .value = .{ .uint = 3 } },
        .{ .name = "index_idx", .value = .{ .uint = 2 } },
        .{ .name = "lost_host_id", .value = .{ .uint = 1 } },
        .{ .name = "epoch", .value = .{ .uint = 7 } },
        .{ .name = "point_host", .value = .{ .uint = 2 } },
        .{ .name = "point_slice", .value = .{ .string = "12345678901234567890" } },
        .{ .name = "kind", .value = .{ .string = "capture_compensate" } },
        .{ .name = "n", .value = .{ .uint = 64 } },
        .{ .name = "phase", .value = .{ .string = "apply" } },
        .{ .name = "outcome", .value = .{ .string = "rejected" } },
    };
    file.writeStructured(&logger.logger, "isolation_capture_step", &step_fields);

    const text = try capture.finish();
    defer std.testing.allocator.free(text);

    var lines = std.mem.splitScalar(u8, text, '\n');
    var count: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0) continue;
        try std.testing.expectEqual(@as(u8, '{'), line[0]);
        try std.testing.expectEqual(@as(u8, '}'), line[line.len - 1]);

        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
        const obj = parsed.value.object;
        if (count == 0) {
            try std.testing.expectEqualStrings("isolation_start", obj.get("event").?.string);
            try std.testing.expectEqual(@as(i64, 3), obj.get("ring_idx").?.integer);
            try std.testing.expectEqual(@as(i64, 2), obj.get("index_idx").?.integer);
            try std.testing.expectEqual(@as(i64, 1), obj.get("lost_host_id").?.integer);
            try std.testing.expectEqual(@as(i64, 7), obj.get("epoch").?.integer);
            try std.testing.expectEqualStrings(
                "340282366920938463463374607431768211455",
                obj.get("cutoff").?.string,
            );
            try std.testing.expectEqual(@as(i64, 2), obj.get("point_host").?.integer);
            try std.testing.expectEqualStrings("12345678901234567890", obj.get("point_slice").?.string);
            try std.testing.expectEqualStrings("commit", obj.get("phase").?.string);
            try std.testing.expectEqualStrings("applied", obj.get("outcome").?.string);
            try std.testing.expect(obj.get("durable_prior_state").?.bool);
        } else {
            try std.testing.expectEqualStrings("isolation_capture_step", obj.get("event").?.string);
            try std.testing.expectEqualStrings("capture_compensate", obj.get("kind").?.string);
            try std.testing.expectEqual(@as(i64, 64), obj.get("n").?.integer);
            try std.testing.expectEqualStrings("apply", obj.get("phase").?.string);
            try std.testing.expectEqualStrings("rejected", obj.get("outcome").?.string);
        }
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "structured startup and self-isolate lifecycle records match the JSONL contract" {
    var cfg: config.Config = .{ .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } } };
    cfg.logging = .{
        .method = .{ .json = {} },
        .pool_capacity = 64,
        .pool_frame_size = config.bytes(1024),
    };
    var lt: resources.Controller = undefined;
    try lt.init(std.testing.allocator, &cfg);
    defer lt.deinit();
    var logger = try lt.getInitLogger();
    defer lt.releaseLogger(logger);

    var capture = try StderrCapture.begin();
    defer capture.cancel();

    const startup_fields = [_]file.Field{
        .{ .name = "event", .value = .{ .string = "startup_recovery" } },
        .{ .name = "ring_idx", .value = .{ .uint = 3 } },
        .{ .name = "index_idx", .value = .{ .uint = 2 } },
        .{ .name = "host_id", .value = .{ .uint = 1 } },
        .{ .name = "state", .value = .{ .string = "340282366920938463463374607431768211455" } },
        .{ .name = "epoch", .value = .{ .uint = 7 } },
        .{ .name = "durable_prior_state", .value = .{ .boolean = true } },
        .{ .name = "restart_phase", .value = .{ .string = "isolating" } },
    };
    file.writeStructured(&logger.logger, "startup_recovery", &startup_fields);

    const branch_fields = [_]file.Field{
        .{ .name = "event", .value = .{ .string = "self_isolate" } },
        .{ .name = "ring_idx", .value = .{ .uint = 3 } },
        .{ .name = "index_idx", .value = .{ .uint = 2 } },
        .{ .name = "lost_host_id", .value = .{ .uint = 1 } },
        .{ .name = "epoch", .value = .{ .uint = 7 } },
        .{ .name = "cutoff", .value = .{ .string = "12345678901234567890" } },
        .{ .name = "point_host", .value = .{ .uint = 2 } },
        .{ .name = "point_slice", .value = .{ .string = "12345678901234567891" } },
        .{ .name = "branch", .value = .{ .string = "immediate_finalization" } },
    };
    file.writeStructured(&logger.logger, "restart_self_isolate", &branch_fields);

    const complete_fields = [_]file.Field{
        .{ .name = "event", .value = .{ .string = "self_isolate" } },
        .{ .name = "ring_idx", .value = .{ .uint = 3 } },
        .{ .name = "index_idx", .value = .{ .uint = 2 } },
        .{ .name = "lost_host_id", .value = .{ .uint = 1 } },
        .{ .name = "epoch", .value = .{ .uint = 7 } },
        .{ .name = "outcome", .value = .{ .string = "applied" } },
        .{ .name = "restart_phase", .value = .{ .string = "operational" } },
    };
    file.writeStructured(&logger.logger, "restart_self_isolate", &complete_fields);

    const text = try capture.finish();
    defer std.testing.allocator.free(text);

    var lines = std.mem.splitScalar(u8, text, '\n');
    var count: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0) continue;
        try std.testing.expectEqual(@as(u8, '{'), line[0]);
        try std.testing.expectEqual(@as(u8, '}'), line[line.len - 1]);

        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
        const obj = parsed.value.object;
        switch (count) {
            0 => {
                try std.testing.expectEqualStrings("startup_recovery", obj.get("event").?.string);
                try std.testing.expectEqualStrings("startup_recovery", obj.get("message").?.string);
                try std.testing.expectEqual(@as(i64, 3), obj.get("ring_idx").?.integer);
                try std.testing.expectEqual(@as(i64, 2), obj.get("index_idx").?.integer);
                try std.testing.expectEqual(@as(i64, 1), obj.get("host_id").?.integer);
                try std.testing.expectEqualStrings(
                    "340282366920938463463374607431768211455",
                    obj.get("state").?.string,
                );
                try std.testing.expectEqual(@as(i64, 7), obj.get("epoch").?.integer);
                try std.testing.expect(obj.get("durable_prior_state").?.bool);
                try std.testing.expectEqualStrings("isolating", obj.get("restart_phase").?.string);
            },
            1 => {
                try std.testing.expectEqualStrings("self_isolate", obj.get("event").?.string);
                try std.testing.expectEqualStrings("restart_self_isolate", obj.get("message").?.string);
                try std.testing.expectEqual(@as(i64, 3), obj.get("ring_idx").?.integer);
                try std.testing.expectEqual(@as(i64, 2), obj.get("index_idx").?.integer);
                try std.testing.expectEqual(@as(i64, 1), obj.get("lost_host_id").?.integer);
                try std.testing.expectEqual(@as(i64, 7), obj.get("epoch").?.integer);
                try std.testing.expectEqualStrings("12345678901234567890", obj.get("cutoff").?.string);
                try std.testing.expectEqual(@as(i64, 2), obj.get("point_host").?.integer);
                try std.testing.expectEqualStrings("12345678901234567891", obj.get("point_slice").?.string);
                try std.testing.expectEqualStrings("immediate_finalization", obj.get("branch").?.string);
            },
            2 => {
                try std.testing.expectEqualStrings("self_isolate", obj.get("event").?.string);
                try std.testing.expectEqualStrings("applied", obj.get("outcome").?.string);
                try std.testing.expectEqualStrings("operational", obj.get("restart_phase").?.string);
                try std.testing.expectEqual(@as(i64, 1), obj.get("lost_host_id").?.integer);
                try std.testing.expectEqual(@as(i64, 7), obj.get("epoch").?.integer);
            },
            else => return error.UnexpectedRecord,
        }
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}


test "catch-up lifecycle structured records match the JSONL contract" {
    var cfg: config.Config = .{ .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } } };
    cfg.logging = .{
        .method = .{ .json = {} },
        .pool_capacity = 64,
        .pool_frame_size = config.bytes(1024),
    };
    var lt: resources.Controller = undefined;
    try lt.init(std.testing.allocator, &cfg);
    defer lt.deinit();
    const logger = try lt.getInitLogger();
    defer lt.releaseLogger(logger);

    var capture = try StderrCapture.begin();
    defer capture.cancel();

    const emitter = consensus_driver.LifecycleEmitter.init(logger, 3, 2);
    const max_u128: u128 = 340282366920938463463374607431768211455;
    emitter.catchUpStarted(1, 4, max_u128, 12345678901234567890);
    emitter.catchUpStarted(2, null, 0, 0);
    emitter.catchUpProgress(1, 4, 5, 12345, max_u128, 9999999999999999999);
    emitter.catchUpCompleted(
        1,
        "caught_up",
        5,
        12345,
        max_u128,
        9999999999999999999,
    );
    emitter.catchUpCompleted(2, "already_caught_up", 0, 0, 7, 7);
    emitter.catchUpFailed(1, 4, "delivery_failure", "wal_read_error");
    emitter.catchUpFailed(2, null, "unrepairable", "known gap: all peers silent or isolated");

    const text = try capture.finish();
    defer std.testing.allocator.free(text);

    var lines = std.mem.splitScalar(u8, text, '\n');
    var count: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0) continue;
        try std.testing.expectEqual(@as(u8, '{'), line[0]);
        try std.testing.expectEqual(@as(u8, '}'), line[line.len - 1]);

        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
        const obj = parsed.value.object;
        try std.testing.expectEqual(@as(i64, 3), obj.get("ring_idx").?.integer);
        try std.testing.expectEqual(@as(i64, 2), obj.get("index_idx").?.integer);
        switch (count) {
            0 => {
                try std.testing.expectEqualStrings("catch_up_started", obj.get("event").?.string);
                try std.testing.expectEqualStrings("catch_up_started", obj.get("message").?.string);
                try std.testing.expectEqual(@as(i64, 1), obj.get("log_host_id").?.integer);
                try std.testing.expectEqual(@as(i64, 4), obj.get("peer_host_id").?.integer);
                try std.testing.expectEqualStrings(
                    "340282366920938463463374607431768211455",
                    obj.get("from_state_id").?.string,
                );
                try std.testing.expectEqualStrings("12345678901234567890", obj.get("to_state_id").?.string);
                try std.testing.expectEqual(@as(i64, 0), obj.get("records").?.integer);
                try std.testing.expectEqual(@as(i64, 0), obj.get("bytes").?.integer);
                try std.testing.expectEqual(@as(usize, 12), obj.count());
            },
            1 => {
                try std.testing.expectEqualStrings("catch_up_started", obj.get("event").?.string);
                try std.testing.expectEqualStrings("catch_up_started", obj.get("message").?.string);
                try std.testing.expectEqual(@as(i64, 2), obj.get("log_host_id").?.integer);
                try std.testing.expect(obj.get("peer_host_id") == null);
                try std.testing.expectEqualStrings("0", obj.get("from_state_id").?.string);
                try std.testing.expectEqualStrings("0", obj.get("to_state_id").?.string);
                try std.testing.expectEqual(@as(i64, 0), obj.get("records").?.integer);
                try std.testing.expectEqual(@as(i64, 0), obj.get("bytes").?.integer);
                try std.testing.expectEqual(@as(usize, 11), obj.count());
            },
            2 => {
                try std.testing.expectEqualStrings("catch_up_progress", obj.get("event").?.string);
                try std.testing.expectEqualStrings("catch_up_progress", obj.get("message").?.string);
                try std.testing.expectEqual(@as(i64, 1), obj.get("log_host_id").?.integer);
                try std.testing.expectEqual(@as(i64, 4), obj.get("peer_host_id").?.integer);
                try std.testing.expectEqual(@as(i64, 5), obj.get("records").?.integer);
                try std.testing.expectEqual(@as(i64, 12345), obj.get("bytes").?.integer);
                try std.testing.expectEqualStrings(
                    "340282366920938463463374607431768211455",
                    obj.get("from_state_id").?.string,
                );
                try std.testing.expectEqualStrings("9999999999999999999", obj.get("to_state_id").?.string);
                try std.testing.expectEqual(@as(usize, 12), obj.count());
            },
            3 => {
                try std.testing.expectEqualStrings("catch_up_completed", obj.get("event").?.string);
                try std.testing.expectEqualStrings("catch_up_completed", obj.get("message").?.string);
                try std.testing.expectEqual(@as(i64, 1), obj.get("log_host_id").?.integer);
                try std.testing.expectEqualStrings("caught_up", obj.get("outcome").?.string);
                try std.testing.expectEqual(@as(i64, 5), obj.get("records").?.integer);
                try std.testing.expectEqual(@as(i64, 12345), obj.get("bytes").?.integer);
                try std.testing.expectEqualStrings(
                    "340282366920938463463374607431768211455",
                    obj.get("from_state_id").?.string,
                );
                try std.testing.expectEqualStrings("9999999999999999999", obj.get("to_state_id").?.string);
                try std.testing.expectEqual(@as(usize, 12), obj.count());
            },
            4 => {
                try std.testing.expectEqualStrings("catch_up_completed", obj.get("event").?.string);
                try std.testing.expectEqualStrings("already_caught_up", obj.get("outcome").?.string);
                try std.testing.expectEqual(@as(i64, 2), obj.get("log_host_id").?.integer);
                try std.testing.expectEqual(@as(i64, 0), obj.get("records").?.integer);
                try std.testing.expectEqual(@as(i64, 0), obj.get("bytes").?.integer);
                try std.testing.expectEqualStrings("7", obj.get("from_state_id").?.string);
                try std.testing.expectEqualStrings("7", obj.get("to_state_id").?.string);
                try std.testing.expectEqual(@as(usize, 12), obj.count());
            },
            5 => {
                try std.testing.expectEqualStrings("catch_up_failed", obj.get("event").?.string);
                try std.testing.expectEqualStrings("catch_up_failed", obj.get("message").?.string);
                try std.testing.expectEqual(@as(i64, 1), obj.get("log_host_id").?.integer);
                try std.testing.expectEqual(@as(i64, 4), obj.get("peer_host_id").?.integer);
                try std.testing.expectEqualStrings("delivery_failure", obj.get("outcome").?.string);
                try std.testing.expectEqualStrings("wal_read_error", obj.get("reason").?.string);
                try std.testing.expectEqual(@as(usize, 10), obj.count());
            },
            6 => {
                try std.testing.expectEqualStrings("catch_up_failed", obj.get("event").?.string);
                try std.testing.expectEqual(@as(i64, 2), obj.get("log_host_id").?.integer);
                try std.testing.expect(obj.get("peer_host_id") == null);
                try std.testing.expectEqualStrings("unrepairable", obj.get("outcome").?.string);
                try std.testing.expectEqualStrings(
                    "known gap: all peers silent or isolated",
                    obj.get("reason").?.string,
                );
                try std.testing.expectEqual(@as(usize, 9), obj.count());
            },
            else => return error.UnexpectedRecord,
        }
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 7), count);
}
