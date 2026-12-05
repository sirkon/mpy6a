//! Descriptor handles, the ownership transitions over them and the plain
//! input/output helpers that work on the number.
//!
//! This leaf imports only `std`: it knows nothing about the controller, so any
//! file may use it without pulling the controller in. The descriptor itself is
//! still a plain number on the wire and in the OS table; the handle only
//! records who owns it in the code. Every helper here is *use* except
//! `syncAll`, the commit point: it is management, so only `resources.zig`
//! calls it.
//!
//! `OwnedFd.fd` is written by this file alone, plus the default `-1` the
//! struct constructors leave behind. Zig has no private fields, so nothing
//! stops another file from assigning `.fd` by hand; that rule is enforced by
//! review, not by the compiler, and the M7 guard watches acquire/release and
//! the destruction of owning objects instead.

const std = @import("std");
const posix = std.posix;

/// A descriptor this code owns. `-1` means "not held".
pub const OwnedFd = struct {
    fd: posix.fd_t = -1,

    pub fn isHeld(self: OwnedFd) bool {
        return self.fd >= 0;
    }
};

pub const FileHandle = OwnedFd;
pub const SocketHandle = OwnedFd;

/// Take a number nobody else owns. The caller must hand over a live `fd`.
pub fn adopt(fd: posix.fd_t) OwnedFd {
    std.debug.assert(fd >= 0);
    return .{ .fd = fd };
}

/// Hand the number to the caller, keeping ownership with them; the field
/// becomes `-1`.
pub fn take(held: *OwnedFd) posix.fd_t {
    const fd = held.fd;
    held.fd = -1;
    return fd;
}

/// Close and clear; a no-op while nothing is held.
pub fn close(held: *OwnedFd) std.os.linux.E {
    if (!held.isHeld()) return .SUCCESS;
    const err = std.os.linux.errno(std.os.linux.close(held.fd));
    held.fd = -1;
    return err;
}

/// Move ownership inside the logic: `dst` receives the number, `src` empties.
/// The caller must have released `dst` first.
pub fn move(dst: *OwnedFd, src: *OwnedFd) void {
    if (dst == src) return;
    dst.fd = src.fd;
    src.fd = -1;
}

/// Read the number without changing ownership. Valid for borrowed descriptors
/// only: the borrower never closes or hands it over.
pub fn borrow(held: *const OwnedFd) posix.fd_t {
    return held.fd;
}

/// Writes every byte of `bytes` into `fd`.
pub fn writeAll(fd: posix.fd_t, bytes: []const u8) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const res = std.os.linux.write(fd, bytes[done..].ptr, bytes.len - done);
        const errno = std.os.linux.errno(res);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        if (res == 0) return error.WriteZero;
        done += res;
    }
}

/// The commit point: `fdatasync`. Only `resources.zig` calls this.
pub fn syncAll(fd: posix.fd_t) !void {
    const errno = std.os.linux.errno(std.os.linux.fdatasync(fd));
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
}

/// Reads exactly `dst.len` bytes at `offset`. A short read is a torn file.
pub fn readFully(fd: posix.fd_t, dst: []u8, offset: u64) !void {
    var got: usize = 0;
    while (got < dst.len) {
        const at: posix.off_t = @intCast(offset + got);
        const res = std.os.linux.pread(fd, dst[got..].ptr, dst.len - got, at);
        const errno = std.os.linux.errno(res);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        if (res == 0) return error.EndOfStream;
        got += res;
    }
}

/// Writes all of `bytes` at `offset`.
pub fn pwriteAll(fd: posix.fd_t, bytes: []const u8, offset: u64) !void {
    var put: usize = 0;
    while (put < bytes.len) {
        const at: posix.off_t = @intCast(offset + put);
        const res = std.os.linux.pwrite(fd, bytes[put..].ptr, bytes.len - put, at);
        const errno = std.os.linux.errno(res);
        if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
        put += res;
    }
}

/// The byte size behind `fd` — a WAL file's length or the PMEM device's
/// capacity. `statx` is the only stat family call the platform layer still
/// offers on Linux; `AT.EMPTY_PATH` targets the descriptor itself.
pub fn fileSize(fd: posix.fd_t) !u64 {
    var stx: std.os.linux.Statx = undefined;
    const res = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .SIZE = true }, &stx);
    const errno = std.os.linux.errno(res);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return stx.size;
}

/// The direct-I/O granularity a filesystem declares: user buffers on one side,
/// file offsets and lengths on the other. Zero means the kernel names no
/// constraint, which is what the filesystems this code runs on report.
pub const DioAlign = struct {
    mem: u32 = 0,
    off: u32 = 0,
};

/// Probes the direct-I/O alignment of the filesystem behind `fd` — the
/// directory a leaf will live in, usually. `STATX_DIOALIGN` is a field the
/// kernel fills only when the filesystem has an opinion; `AT.EMPTY_PATH`
/// targets the descriptor itself, like `fileSize`.
pub fn dioAlign(fd: posix.fd_t) !DioAlign {
    var stx: std.os.linux.Statx = undefined;
    const res = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .DIOALIGN = true }, &stx);
    const errno = std.os.linux.errno(res);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return .{ .mem = stx.dio_mem_align, .off = stx.dio_offset_align };
}

/// `O_DIRECT` as `F_GETFL` reports it. `std` models open flags as booleans and
/// offers no mask, so the kernel's value is spelled here; it is the same on
/// every Linux ABI this code runs on.
pub const O_DIRECT: i32 = 0o40000;

/// The file-status flags behind `fd` — what the open actually asked for. A test
/// uses this to prove a leaf is direct instead of trusting the call site.
pub fn openFlags(fd: posix.fd_t) !i32 {
    const res = std.os.linux.fcntl(fd, std.os.linux.F.GETFL, 0);
    const errno = std.os.linux.errno(res);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return @intCast(res);
}

/// Takes an exclusive, non-blocking lock on `fd`. The lock lives exactly as long
/// as the descriptor, so closing the battery hands it to the next process;
/// `false` means someone else holds it. The constants have no `std` names.
pub fn tryLockExclusive(fd: posix.fd_t) !bool {
    const LOCK_EX: i32 = 2;
    const LOCK_NB: i32 = 4;
    const errno = std.os.linux.errno(std.os.linux.flock(fd, LOCK_EX | LOCK_NB));
    return switch (errno) {
        .SUCCESS => true,
        .AGAIN => false,
        else => std.posix.unexpectedErrno(errno),
    };
}

/// The filesystem type behind `fd` (`f_type` of `statfs`). The syscall has no
/// wrapper in `std` — only its number — so the buffer is raw and the type is
/// its first eight bytes, which is where the kernel writes it on every ABI this
/// code runs on.
pub fn fileSystemType(fd: posix.fd_t) !i64 {
    var buf = std.mem.zeroes([120]u8);
    const res = std.os.linux.syscall2(.fstatfs, @as(usize, @intCast(fd)), @intFromPtr(&buf));
    const errno = std.os.linux.errno(res);
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
    return std.mem.bytesToValue(i64, buf[0..8]);
}

/// Sets the size of `fd`'s file, zero-extending it.
pub fn truncateFile(fd: posix.fd_t, length: u64) !void {
    const errno = std.os.linux.errno(std.os.linux.ftruncate(fd, @intCast(length)));
    if (errno != .SUCCESS) return std.posix.unexpectedErrno(errno);
}

/// Reserves `length` bytes for `fd`'s file, so a battery too large for its
/// tmpfs is refused at the start rather than on the first publish. `NoSpaceLeft`
/// is kept apart from the rest: it is the one refusal the battery contract
/// names.
pub fn allocateFile(fd: posix.fd_t, length: u64) !void {
    const errno = std.os.linux.errno(std.os.linux.fallocate(fd, 0, 0, @intCast(length)));
    if (errno != .SUCCESS) return switch (errno) {
        .NOSPC => error.NoSpaceLeft,
        else => std.posix.unexpectedErrno(errno),
    };
}
