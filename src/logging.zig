//! Logging setup for the whole process.
//!
//! Standard error is the only destination for now. Every thread builds its own
//! `Scoped` logger: its own frame pool, its own `PrettySink` and therefore its
//! own render scratch space, plus a handle onto the one shared `FdWriter` that
//! owns the descriptor. Render state is per thread, but the final write to the
//! descriptor is serialised with `std.debug`'s stderr lock: the process also
//! prints lifecycle messages with `std.debug.print`, and without the shared
//! lock those records can land in the middle of a rendered frame.
//!
//! Records are deliberately not ordered between threads. Each record leaves as
//! one `write(2)` while the lock is held, so a caller cannot observe a splice
//! even if the kernel returns a short write. Swapping `Writer` for an
//! io_uring-backed sink later needs no change at the call sites.
//!
//! `blog`'s sinks are typed over the non-thread-safe pool (`BufferPool(false)`),
//! which is another reason the pool is per thread: a single shared pool would
//! not type-check against `PrettySink` at all.

const std = @import("std");
const blog = @import("blog");
const zigring = @import("zigring");
const slots = @import("slots.zig");
const config = @import("config.zig");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");

pub const Logger = blog.Logger(blog.BufferPool, Sink);

/// One field of a `writeStructured` record. `uint` is encoded as a JSON number,
/// `boolean` as a JSON boolean, and `string` as a JSON string (never as a
/// base64 `sliceUint8`).
pub const FieldValue = union(enum) {
    uint: u64,
    boolean: bool,
    string: []const u8,
};

pub const Field = struct {
    name: []const u8,
    value: FieldValue,
};

fn varintLen(value: usize) usize {
    var v = value;
    var len: usize = 1;
    while (v >= 0x80) : (v >>= 7) len += 1;
    return len;
}

fn fieldEncodedSize(field: Field) usize {
    var total: usize = 1 + varintLen(field.name.len) + field.name.len;
    switch (field.value) {
        .uint => total += 8,
        .boolean => total += 1,
        .string => |text| total += varintLen(text.len) + text.len,
    }
    return total;
}

/// Writes one structured log record through `logger`'s configured sink with
/// explicit field kinds. Unlike a typed Zig attribute struct, a runtime
/// `[]const u8` field is encoded as `ValueKind.string` rather than the JSON
/// sink's base64 `sliceUint8`, so lifecycle phase/outcome/kind and 128-bit
/// identifiers stay readable.
pub fn writeStructured(logger: anytype, comptime message: []const u8, fields: []const Field) void {
    var fields_size: usize = 0;
    for (fields) |field| fields_size += fieldEncodedSize(field);

    const payload_len = 2 + 8 + 1 + 1 +
        varintLen(message.len) + message.len +
        logger.prefix.len + fields_size;
    const width = blog.logger.headerWidth(payload_len);
    const total = width + payload_len;

    const buf = logger.pool.get(total) catch {
        _ = logger.dropped.fetchAdd(1, .monotonic);
        return;
    };

    var pos: usize = width;
    std.mem.writeInt(u16, buf[pos..][0..2], blog.consts.version, .little);
    pos += 2;
    std.mem.writeInt(u64, buf[pos..][0..8], resources.nowRealtimeNs(), .little);
    pos += 8;
    buf[pos] = @backingInt(blog.consts.logLevel.info);
    pos += 1;
    buf[pos] = 0; // location placeholder
    pos += 1;

    var cur: [*]u8 = buf.ptr + pos;
    cur = blog.appendVarint(cur, message.len);
    @memcpy(cur[0..message.len], message);
    cur += message.len;

    if (logger.prefix.len > 0) {
        @memcpy(cur[0..logger.prefix.len], logger.prefix);
        cur += logger.prefix.len;
    }

    for (fields) |field| {
        switch (field.value) {
            .uint => |value| {
                cur[0] = @backingInt(blog.consts.ValueKind.uint64);
                cur += 1;
                cur = blog.appendVarint(cur, field.name.len);
                @memcpy(cur[0..field.name.len], field.name);
                cur += field.name.len;
                var bytes: [8]u8 = undefined;
                std.mem.writeInt(u64, &bytes, value, .little);
                @memcpy(cur[0..8], &bytes);
                cur += 8;
            },
            .boolean => |value| {
                cur[0] = @backingInt(blog.consts.ValueKind.bool);
                cur += 1;
                cur = blog.appendVarint(cur, field.name.len);
                @memcpy(cur[0..field.name.len], field.name);
                cur += field.name.len;
                cur[0] = if (value) 1 else 0;
                cur += 1;
            },
            .string => |text| {
                cur[0] = @backingInt(blog.consts.ValueKind.string);
                cur += 1;
                cur = blog.appendVarint(cur, field.name.len);
                @memcpy(cur[0..field.name.len], field.name);
                cur += field.name.len;
                cur = blog.appendVarint(cur, text.len);
                @memcpy(cur[0..text.len], text);
                cur += text.len;
            },
        }
    }
    std.debug.assert(@intFromPtr(cur) - @intFromPtr(buf.ptr) == total);

    buf[0] = 0xFF;
    const checksum = blog.crc32c.hardwareCrc32C(buf[width..][0..payload_len]);
    std.mem.writeInt(u32, buf[1..][0..4], checksum, .little);
    buf[5] = 0xFE;
    _ = blog.appendVarint(buf.ptr + 6, payload_len);

    _ = logger.sink.write(logger.pool, buf[0..total]) catch {
        _ = logger.dropped.fetchAdd(1, .monotonic);
        return;
    };
}

/// Sink for blog.Logger. Borrows its values.
pub const Sink = union(enum) {
    const Self = @This();

    const Pretty = struct {
        sink: blog.PrettySink(blog.FdWriter),
        writer: blog.FdWriter,
    };
    const Json = struct {
        sink: blog.JsonSink(blog.FdWriter),
        writer: blog.FdWriter,
    };
    const File = struct {
        sink: IouringSink,
        fd: res_handle.OwnedFd,
    };

    pretty: *Pretty,
    json: *Json,
    file: *File,

    pub fn write(self: *Self, bufpool: *blog.BufferPool, buf: []const u8) blog.WriteError!usize {
        switch (self.*) {
            .pretty => |pretty| {
                @branchHint(.cold);
                _ = std.debug.lockStderr(&.{});
                defer std.debug.unlockStderr();
                return pretty.sink.write(bufpool, buf);
            },
            .json => |json| {
                @branchHint(.cold);
                _ = std.debug.lockStderr(&.{});
                defer std.debug.unlockStderr();
                return json.sink.write(bufpool, buf);
            },
            .file => |file| {
                @branchHint(.likely);
                return file.sink.write(bufpool, buf);
            },
        }
    }

    pub fn init(self: *Self, lt: *resources.Controller, cfg: config.Logging, ring: *resources.RingStuff) !void {
        switch (cfg.method) {
            .pretty => |pretty| {
                const branch = try lt.allocator.create(Sink.Pretty);
                branch.* = .{
                    .sink = undefined,
                    .writer = undefined,
                };

                branch.writer.init(2);
                const profile: blog.ColorProfile = switch (pretty) {
                    .dark => .dark,
                    .light => .light,
                    .flat => .plain,
                };
                branch.sink.init(lt.allocator, profile, &branch.writer);
                self.* = .{
                    .pretty = branch,
                };
            },
            .json => {
                const branch = try lt.allocator.create(Sink.Json);
                branch.* = .{
                    .sink = undefined,
                    .writer = undefined,
                };

                branch.writer.init(2);
                branch.sink.init(lt.allocator, &branch.writer);
                self.* = .{
                    .json = branch,
                };
            },
            .file => |file| {
                const f = try lt.createLogFile(file);
                const branch = try lt.allocator.create(Sink.File);
                branch.* = .{
                    .sink = .{
                        .fd = res_handle.borrow(&f),
                        .stream = &ring.sqstream,
                        .slots = &ring.slots,
                    },
                    .fd = f,
                };
                self.* = .{
                    .file = branch,
                };
            },
        }
    }

    pub fn deinit(self: *Self, allocator: std.mem.Allocator, ctrl: *resources.Controller) void {
        switch (self.*) {
            .pretty => |pretty| {
                pretty.sink.deinit();
                allocator.destroy(pretty);
            },
            .json => |json| {
                json.sink.deinit();
                allocator.destroy(json);
            },
            .file => |file| {
                _ = ctrl.closeHeld(&file.fd);
                allocator.destroy(file);
            },
        }
    }
};

/// Sink for blog to write into io_uring backed output stream.
///
/// TODO support design described in designs/LOG_ROTATION.md
pub const IouringSink = struct {
    const Self = @This();

    fd: std.posix.fd_t,
    stream: *zigring.StreamSQ,
    slots: *slots.RingSlots,

    pub fn write(self: *Self, pool: *blog.BufferPool, buf: []const u8) blog.WriteError!usize {
        defer _ = pool.put(@constCast(buf));

        const task_idx = self.slots.add(.{ .logging = .{
            .buf = @constCast(buf),
        } }) catch |err| {
            std.debug.print("failed to get slot for logging: {}", .{err});
            return blog.WriteError.WriteFailed;
        };

        // CQ processor should get .logging task on the completion and release
        // the buffer stored in the context.
        _ = self.stream.pushWrite(self.fd, task_idx, buf.ptr, buf.len, .{}, 0);

        return buf.len;
    }
};

comptime {
    if (@import("builtin").is_test) {
        @import("logging_test.zig").run(@This());
    }
}
