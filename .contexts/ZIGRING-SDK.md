# AGENTS-SDK.md

Public API usage guide for `zigring`. For the internals, build commands and
maintenance conventions, see `AGENTS.md`.

## What it is

`zigring` is a small, libc-backed Zig wrapper around Linux `io_uring`. It is a **library**, not an executable. Consumers
add it as a package and import the
single public module:

```zig
const zigring = @import("zigring");
const Ring = zigring.Ring;
```

Requirements and constraints:

- **Zig 0.17.0** (see `minimum_zig_version` in `build.zig.zon`).
- **Linux only**, and **libc is mandatory**: the build sets `link_libc = true`
  because the threading wrappers call real `pthread_*` symbols. Do not remove it.
- The ring uses **SQPOLL**, so a dedicated kernel thread polls the submission
  queue and submissions usually cost no syscall.

In your `build.zig`, the dependency must keep `link_libc`:

```zig
const dep = b.dependency("zigring", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zigring", dep.module("zigring"));
exe.root_module.link_libc = true;
```

## Public surface at a glance

Re-exported from `src/root.zig` (`file:line` is where the alias lives):

| Symbol                                           | Kind              | Purpose                                                   |
| ------------------------------------------------ | ----------------- | --------------------------------------------------------- |
| `Ring`                                           | struct            | The io_uring itself: submit, complete, park.              |
| `Factory`                                        | struct            | Thread-safe ring allocator over bounded kernel pollers.   |
| `CQE`                                            | extern struct     | A completion; byte-for-byte layout of `io_uring_cqe`.     |
| `TaskFlags`                                      | packed struct(u8) | Per-SQE flags (`link`, `drain`, `skip_success`, ...).     |
| `BufferSizeClass`                                | enum(u16)         | Size classes for registered / provided buffers.           |
| `BatchSQ`                                        | struct            | Batched submission window (`Ring.batchedSQ`).             |
| `StreamSQ`                                       | struct            | Reusable submission window (`Ring.streamedSQ`).           |
| `BatchCQ`                                        | struct            | Batched completion window (`Ring.batchedCQ`).             |
| `ReorderBuffer`                                  | struct            | Restores in-order delivery from out-of-order completions. |
| `Slots(T)`                                       | generic           | Dense `u64` index allocator for trivially copyable `T`.   |
| `BufferSlots`                                    | struct            | Dense index allocator over fixed-size byte buffers.       |
| `Mutex`, `CondVar`, `Thread`                     | structs           | Thin libc `pthread_*` wrappers.                           |
| `nowNs`, `monotonicNs`                           | functions         | vDSO time reads (`u64` nanoseconds).                      |
| `createTCPServerSocket`, `createTCPClientSocket` | functions         | `SOCK_CLOEXEC` TCP socket helpers.                        |
| `pageSize`                                       | const             | `4096`.                                                   |
| `fireAndForgetTaskIdx`                           | const             | `maxInt(u64)`; task id for fire-and-forget ops.           |

Anything reachable only through the private files (`ProvidedBufferPool`, the
`filesRegisterSyscall` plumbing) is an implementation detail and not part of the
public contract. Everything on `Ring` and the exported aliases above is.

## The core loop

Completion-driven flow: call a `push*` method to arm an operation, then drain
completions with `popCQE` (hot path) and fall back to `park` (cold path, one
syscall) only when it returns null. Check the ring every iteration before
sleeping. Use `checkCQNotEmpty` when you only need to know whether completions
are pending without consuming any (e.g. to decide whether to drain at all).

```zig
const std = @import("std");
const linux = std.os.linux;
const zigring = @import("zigring");
const Ring = zigring.Ring;

fn waitOne(ring: *Ring) zigring.CQE {
    while (true) {
        if (ring.popCQE()) |cqe| return cqe;
        ring.park();
    }
}

pub fn main() !void {
    var ring: Ring = undefined;
    try ring.init(64, null); // queueDepth must be a power of two
    defer ring.deinit();

    // Arm an operation. `taskIdx` is opaque user data echoed back in the CQE.
    const taskIdx: u64 = 1;
    try ring.pushListen(sockFd, taskIdx, 128, .{});

    const cqe = waitOne(&ring);
    if (cqe.taskIdx() == taskIdx and cqe.res < 0) {
        return error.OperationFailed;
    }
}
```

## `Ring`: signatures and gotchas

```zig
pub fn init(self: *Self, queueDepth: u32, attachFd: ?posix.fd_t) !void;
pub fn deinit(self: *Self) void;
```

- `init` requires a **power-of-two** `queueDepth`, else
  `error.ZigRingRequiresDepthPowOf2`; any setup failure is
  `error.ZigRingSetupFailed`.
- `attachFd`, when non-null, makes this ring share another ring's kernel poller (`IORING_SETUP_ATTACH_WQ`). The
  referenced ring must outlive this one.
- Call `deinit` to unmap the three regions, close the fd and tear down every
  provided buffer pool. `deinit` does **not** free memory returned by
  `registerBuffers`; that mapping is caller-owned (see below).
- **A `Ring` is not thread-safe.** Use one ring per submitting thread; the
  `Factory` is the thread-safe way to hand rings out.

### Submitting (`push*`)

Every `push*` returns an error union; `push*` on a full ring returns
`error.RingFull`. All buffers, paths, `timespec`s and sockaddrs handed to a
`push*` are read by the kernel **asynchronously**: they must stay valid and
unchanged until the matching completion is consumed.

| Signature                                                                       | Operation               | Notes                                         |
| ------------------------------------------------------------------------------- | ----------------------- | --------------------------------------------- |
| `pushWrite(targetFd, taskIdx, dataPtr, len, flags, rw_flags)`                   | `WRITE`                 | Short writes possible; check `res`.           |
| `pushWriteOffset(targetFd, taskIdx, fileOffset, dataPtr, len, flags, rw_flags)` | `WRITE` at `fileOffset` | Leaves the file position untouched.           |
| `pushWritev(targetFd, taskIdx, iovecs, flags, rw_flags)`                        | `WRITEV`                | Gathers `iovecs`; short writes possible.      |
| `pushRead(targetFd, taskIdx, dst, flags)`                                       | `READ`                  | Short reads possible; check `res`.            |
| `pushReadv(targetFd, taskIdx, iovecs, flags)`                                   | `READV`                 | Scatters into `iovecs`; short reads possible. |
| `pushSend(targetFd, taskIdx, dataPtr, len, flags)`                              | `SEND`                  | Copied send.                                  |
| `pushRecv(targetFd, taskIdx, buf, flags)`                                       | `RECV`                  | Caller buffer.                                |
| `pushSendFixed(slot, taskIdx, dataPtr, len, flags)`                             | `SEND` on a fixed slot  | See "Registered files".                       |
| `pushRecvFixed(slot, taskIdx, buf, flags)`                                      | `RECV` on a fixed slot  | See "Registered files".                       |
| `pushSendZC(targetFd, taskIdx, dataPtr, len, bufIndex, msgFlags, flags)`        | `SEND_ZC`               | Two CQEs; needs `registerBuffers`.            |
| `pushReadZC(targetFd, taskIdx, size, flags)`                                    | `READ` + buffer select  | Needs a registered pool.                      |
| `pushRecvZC(targetFd, taskIdx, size, flags)`                                    | `RECV` + buffer select  | Needs a registered pool.                      |
| `pushRecvMultishotZC(targetFd, taskIdx, size, flags)`                           | multishot `RECV`        | One per fd; keeps emitting CQEs.              |
| `pushAcceptMultishot(listenFd, taskIdx, flags)`                                 | multishot `ACCEPT`      | One per fd; keeps emitting CQEs.              |
| `pushAccept(listenFd, taskIdx, flags)`                                          | `ACCEPT`                | One-shot; `res` is a new fd.                  |
| `pushOpenDir(taskIdx, baseDirFd, subPath, flags)`                               | `OPENAT` `O_PATH`       | `subPath` is NUL-terminated.                  |
| `pushOpenFile(taskIdx, dirFd, fileName, opts, flags)`                           | `OPENAT`                | `O_CLOEXEC` forced; `opts` is `linux.O`.      |
| `pushClose(taskIdx, targetFd, flags)`                                           | `CLOSE`                 | Do not use `targetFd` after pushing.          |
| `pushCloseFixed(taskIdx, slot, flags)`                                          | close-direct `CLOSE`    | Closes the file *and* frees the slot.         |
| `pushRename(taskIdx, baseDirFd, oldName, newName, flags)`                       | `RENAMEAT`              | Both names NUL-terminated.                    |
| `pushListen(socketFd, taskIdx, backlog, flags)`                                 | `LISTEN`                | Socket must be bound.                         |
| `pushBindIp4(fd, user_data, ip_str, port, flags)`                               | `BIND`                  | Deprecated: frame-local address, see below.   |
| `pushConnectIp4(fd, user_data, ip_str, port, flags)`                            | `CONNECT`               | Deprecated: frame-local address, see below.   |
| `pushBindIp6(fd, user_data, ip_str, port, flags)`                               | `BIND`                  | Deprecated: frame-local address, see below.   |
| `pushConnectIp6(fd, user_data, ip_str, port, flags)`                            | `CONNECT`               | Deprecated: frame-local address, see below.   |
| `pushBindAddr(fd, taskIdx, addr, len, flags)`                                   | `BIND`                  | Caller-owned address; the safe form.          |
| `pushConnectAddr(fd, taskIdx, addr, len, flags)`                                | `CONNECT`               | Caller-owned address; the safe form.          |
| `pushBindAddrFixed(slot, taskIdx, addr, len, flags)`                            | `BIND` on a fixed slot  | Caller-owned address.                         |
| `pushConnectAddrFixed(slot, taskIdx, addr, len, flags)`                         | `CONNECT` on fixed slot | Caller-owned address.                         |
| `pushConnectIp4Fixed(slot, taskIdx, ip_str, port, flags)`                       | `CONNECT` on fixed slot | Sugar; frame-local address, see below.        |
| `pushMsgRing(targetRing, taskIdx, msgResult, flags)`                            | `MSG_RING`              | Wakes another *ring; no local CQE.            |
| `pushMsgRingFd(targetRingFd, taskIdx, msgResult, flags)`                        | `MSG_RING`              | Same, but takes the target ring fd.           |
| `pushTimeout(taskIdx, timespecPtr, flags)`                                      | `TIMEOUT`               | Standalone timer.                             |
| `pushTimeoutForOp(timespecPtr, taskIdx, flags)`                                 | `LINK_TIMEOUT`          | Must share a batch with its op.               |

Gotchas:

- **Write family `rw_flags`**: every write push (`pushWrite`, `pushWriteOffset`,
  `pushWritev`, and their `BatchSQ`/`StreamSQ` mirrors) takes a trailing
  `rw_flags: u32` forwarded verbatim into `sqe.rw_flags` — pass `0` for none,
  `linux.RWF.DSYNC`/`RWF.SYNC` for persistence semantics, etc.
- **Multishot ops**: while `CQE.hasMore()` is set the operation stays armed and
  keeps producing CQEs; the final CQE clears it (on error or cancel). Only one
  multishot receive per fd (a second fails with `-EBUSY`).
- **`pushSendZC`** additionally requires buffers registered with
  `registerBuffers`; `bufIndex` is the index into that registration.
- **`pushTimeout`** reports expiry as success (`IORING_TIMEOUT_ETIME_SUCCESS`),
  so `res == 0`, not `-ETIME`.
- **`pushTimeoutForOp`** guards the operation submitted immediately before it.
  Push both in the _same_ `batchedSQ` batch, otherwise the kernel rejects the
  SQE with `-EINVAL`. See "Linked timeout" below.
- **`pushMsgRing`/`pushMsgRingFd`** never produce a local completion
  (`skip_success`); the target ring sees a CQE whose `res` is `msgResult` and
  whose `taskIdx` is this call's `taskIdx`.
- **Socket addresses**: `pushBindAddr`/`pushConnectAddr` and their fixed forms
  take a pointer the kernel reads while the SQE is processed, so the address
  must outlive the CQE. Build it with `Ring.sockaddrIn4`/`Ring.sockaddrIn6` into
  a record you own:

  ```zig
  const Dial = struct { addr: posix.sockaddr.in };

  var dial = Dial{ .addr = try Ring.sockaddrIn4("127.0.0.1", 60013) };
  try ring.pushConnectAddr(fd, 1, @ptrCast(&dial.addr), @sizeOf(posix.sockaddr.in), .{});
  // `dial` must stay alive and unchanged until the CQE
  ```

  The `pushBindIp4`/`pushConnectIp4`/`pushBindIp6`/`pushConnectIp6` sugar builds
  the address in its own frame. It is **deprecated and unsafe under SQPOLL** (the
  poller may read the address after the frame is gone), it exists only for the
  integration tests, and it goes away in the next major version. Move to the
  `*Addr` pair plus `sockaddrIn4`/`sockaddrIn6`.
- Some operations are offloaded to io-wq internally (`pushOpenDir`,
  `pushOpenFile`, `pushClose`, `pushCloseFixed`, `pushRename` use
  `IOSQE_ASYNC`), which keeps SQPOLL from sleeping on blocking work.

### Completing

```zig
pub fn popCQE(self: *Self) ?CQE;      // null when the CQ is empty
pub fn park(self: *Self) void;        // blocking wait for >=1 event
pub fn batchedCQ(self: *Self) ?BatchCQ; // null when there is nothing to drain
pub inline fn checkCQNotEmpty(self: *Self) bool; // non-consuming readiness poll
```

- `popCQE` advances the CQ head, freeing the slot for the kernel. Leaving
  completions unread eventually stalls the CQ.
- `checkCQNotEmpty` reports whether at least one completion is waiting without
  consuming it, so it is a cheap way to poll for readiness before committing to
  a `popCQE`/`batchedCQ` drain. It performs the same acquire load of the CQ tail
  as `popCQE`, so a `true` result guarantees the next pop sees a completion.
- Hot path order: `popCQE` first, `park` only when it returned null. `park`
  costs a syscall. It retries `EINTR` internally; any other error panics.
- `park` is safe with an empty SQ: it requests events and wakes a parked SQPOLL
  thread without submitting anything.

### `CQE` methods

```zig
pub inline fn taskIdx(self: CQE) u64;   // user_data, identifies the op
pub inline fn result(self: CQE) usize;  // res bit-cast to usize
pub inline fn errno(self: CQE) linux.E; // res interpreted as errno
pub inline fn hasBuffer(self: CQE) bool; // provided buffer selected
pub inline fn bid(self: CQE) u16;        // provided buffer id
pub inline fn hasMore(self: CQE) bool;    // multishot still armed
pub inline fn hasNotif(self: CQE) bool;   // SEND_ZC buffer is reusable
```

A negative `res` is a negated errno; compare with `linux.E` values. `hasNotif`
is the **second** CQE of a `SEND_ZC`.

## Provided buffers (kernel buffer selection)

Register a pool per size class, then use the `*ZC` buffer-select operations.
The kernel picks a buffer and reports it; return it exactly once when done.

```zig
try ring.regiterSizeClassReceiveBuffer(.net, 256); // entries = power of two
try ring.pushRecvZC(sockFd, 7, .net, .{});

const cqe = waitOne(&ring);
if (cqe.hasBuffer()) {
const buf = ring.buffer(.net, cqe.bid()) orelse unreachable;
const n = cqe.result();
consume(buf[0..n]);
ring.releaseBuffer(.net, cqe.bid()); // exactly once, or the pool drains
}
```

- `regiterSizeClassReceiveBuffer(sizeClass, entries)`: `entries` must be a power
  of two; at most one pool per size class, a second call returns
  `error.BufferOfSizeAlreadyInitialized`.
- Buffer-select ops (`pushReadZC`, `pushRecvZC`, `pushRecvMultishotZC`) return
  `error.BufferPoolNotInitialized` if the class was never registered.
- Every completion with `hasBuffer()` carries a borrowed `bid()` that must be
  `releaseBuffer`ed exactly once. Forget it and the pool drains, after which
  multishot receives start failing with `-ENOBUFS`. There is no automatic
  refill.
- `ring.buffer(sizeClass, bid)` returns a borrowed slice valid until the buffer
  is released; do not free it. Only the first `cqe.result()` bytes hold data.
- The pool is owned and freed by the ring itself; do not free it.

**Note the spelling:** the method is `regiterSizeClassReceiveBuffer` (missing
`s`). It is load-bearing public API, do not rename it.

## Zero-copy send (`SEND_ZC`)

```zig
const mem = try ring.registerBuffers(.tiny, 4); // caller owns this mmap
defer posix.munmap(mem); // NOT ring.deinit()

const bufIndex: u16 = 1;
const off = @as(usize, bufIndex) * BufferSizeClass.tiny.size() + 16;
@memcpy(mem[off .. off + payload.len], payload);
try ring.pushSendZC(fd, 10, mem.ptr + off, payload.len, bufIndex, 0, .{});
```

- `registerBuffers(sizeClass, entries)` mmaps `entries * size` bytes (huge
  pages preferred, regular-page fallback) and registers them as io_uring fixed
  buffers. The returned slice is a raw mmap **owned by the caller**: release it
  with `posix.munmap`, not `deinit`. The kernel pins the pages while in flight.
  The slice length is rounded up to the mapping page size and may exceed the
  registered bytes; the whole returned slice is what gets `munmap`ed.
- `pushSendZC` produces **two** completions: the first has `hasMore()` set and
  reports bytes queued (buffer still pinned), the second has `hasNotif()` set
  and means the buffer is reusable. Do not modify or reuse the buffer until the
  `hasNotif` CQE arrives.
- `msgFlags` are regular `MSG_*` flags (e.g. `MSG_NOSIGNAL`).

## Registered files (fixed files)

A ring can hold a table of file descriptors and then address **slots** of that
table instead of raw fds. This is what makes churning connections cheap: one
slot update replaces a whole-table re-registration.

```zig
pub fn registerFiles(self: *Self, fds: []const posix.fd_t) !void;
pub fn updateFiles(self: *Self, start: u16, fds: []const posix.fd_t) !void;
pub fn unregisterFiles(self: *Self) !void;
```

```zig
// Register once: slot 0 is the listener, the rest start empty (`-1`).
try ring.registerFiles(&[_]posix.fd_t{ listenFd, -1, -1, -1 });

// A connection arrives; put it into slot 1 with one syscall.
try ring.updateFiles(1, &[_]posix.fd_t{clientFd});

// Talk to it through the slot.
var buf: [1024]u8 = undefined;
try ring.pushRecvFixed(1, 9, buf[0..], .{});
try ring.pushSendFixed(1, 10, payload.ptr, payload.len, .{});

// Close it and free the slot in one operation.
try ring.pushCloseFixed(11, 1, .{});
```

- `registerFiles` is synchronous: the slice is read during the syscall and is
  not needed afterwards. `-1` marks an empty slot, so sparse tables with holes
  are legal; slot `i` is `fds[i]`. Once registered, the kernel holds its own
  reference to every file, so the raw fds may be closed while the table lives.
- `updateFiles(start, fds)` replaces `fds.len` slots from `start` in one syscall:
  `-1` clears a slot, a real fd fills it. The window must fit inside the table
  and be at most `IORING_MAX_FILES_UPDATE` (32768) entries. A **partial
  application is a success** (the kernel stops at the first failing slot and
  reports how many it applied), exactly like liburing.
- `unregisterFiles()` drops the whole table. Never call it with fixed operations
  in flight: they complete with `-EBADF`.
- **No local validation.** The table size, the occupancy of its slots and their
  indices are the caller's business. Out-of-range or empty slots come back as
  `-EBADF` in the CQE; registration failures are the coarse
  `error.RegisterFilesFailed`, `error.UpdateFilesFailed` and
  `error.UnregisterFilesFailed` (see the error reference).
- **`pushCloseFixed` is a close-direct**: the slot index travels in the SQE's
  file-index field as `slot + 1`, and one successful CQE both closes the file and
  frees the slot. After `res == 0` the slot can be reused by `updateFiles`
  without `unregisterFiles`, and a later `updateFiles(slot, -1)` is a correct
  no-op. Do not touch the slot between the push and the CQE, except to push
  another close on it.
- **The fixed pushes add `IOSQE_FIXED_FILE` themselves**, so passing
  `TaskFlags{ .fixed_file = true }` as well is harmless. `pushCloseFixed` is the
  exception: it clears the bit, because the kernel rejects it for `io_close_prep`.
- `pushRecvFixed`/`pushSendFixed` keep the buffer-lifetime rule of
  `pushRecv`/`pushSend`: the buffer must live until the CQE.
- `pushCancel` by `user_data` matches fixed operations unchanged; there is no
  fd-based cancel.
- **`deinit` does not unregister**: closing the ring fd releases the table, but
  asynchronously (the SQPOLL thread exits first), so a port owned by a
  registered listener can stay busy for a moment. Call `unregisterFiles` when
  the files must be gone before `deinit` returns.
- Registered files do **not** make a ring thread-safe: still one ring per
  submitting thread.

Not in this version: direct accept (`IORING_FILE_INDEX_ALLOC`), multishot
receive on a fixed file, fixed `pushSendZC`, fixed `pushRead`/`pushWrite`, and
fd-based cancel.

## Batched submission and consumption

`batchedSQ` reserves SQEs without publishing them; `commit` flushes them with a
single kernel wakeup. `batchedCQ` reads completions without advancing the ring
head; `commit` publishes the advanced head.

```zig
var batch = ring.batchedSQ() orelse return error.RingFull;
if (batch.pushSend(fd, 1, ptr, len, .{}) == null) return error.BatchFull;
try batch.commit();
```

- `BatchSQ` exposes only `pushWrite`, `pushWriteOffset`, `pushSend`,
  `pushSendZC`, `pushAccept`, `pushTicker`, `pushTimeoutForOp`, `pushCancel` and
  the four fixed pushes `pushSendFixed`, `pushRecvFixed`, `pushCloseFixed` and
  `pushConnectIp4Fixed`; each returns `?void` (null when full, nothing reserved).
  The write pushes take the same trailing `rw_flags` as `Ring.pushWrite`.
  It has **no** read/recv/open/close/listen/bind/connect/msgring/standalone-timeout
  helpers, and the unfixed counterparts of the fixed pushes are not there either.
- A batched `pushConnectIp4Fixed` builds its address in the method's frame, so it
  is only valid for SQEs the kernel consumes before `commit` returns. Do not use
  it in SQPOLL code; build the address yourself instead.
- `BatchCQ.popCQE()` returns null once the captured tail is reached.
- `commit` on either batch may return an error from `posix.unexpectedErrno`.

### Streaming submission

`StreamSQ` is the long-lived counterpart of `BatchSQ`. It is initialized **in
place** (no return value, matching the rest of the API) and its `commit`
re-reads the ring's live head and tail, so the same handle survives many
submission rounds instead of being a one-shot window:

```zig
var stream: zigring.StreamSQ = undefined;
ring.streamedSQ(&stream);
while (stream.pushSend(fd, 1, ptr, len, .{}) == null) try stream.commit();
try stream.commit();
```

Its push surface and `?void` return convention match `BatchSQ`; every push
returns null while the window is full, and `commit` slides the window forward.
The write pushes take the same trailing `rw_flags` as `Ring.pushWrite`, and the
same four fixed pushes (`pushSendFixed`, `pushRecvFixed`, `pushCloseFixed`,
`pushConnectIp4Fixed`) are available with identical encoding.

`hasRoom` is the side-effect-free pre-check for the window:

```zig
if (!stream.hasRoom()) try stream.commit(); // make room before pushing
```

It applies exactly the occupancy test the pushes use against the head captured
at open (or by the last `commit`): true means the next push reserves an SQE,
false means it would return null.

### Linked timeout (canonical batch usage)

The guard must travel in the same submission batch as the operation it guards,
which is exactly why `batchedSQ` exists:

```zig
const spec = linux.kernel_timespec{ .sec = 1, .nsec = 0 };
var batch = ring.batchedSQ() orelse return error.RingFull;
_ = batch.pushAccept(sockFd, 2, TaskFlags.expectNext()); // next op is linked
_ = batch.pushTimeoutForOp(&spec, 3, .{});
try batch.commit();
```

`TaskFlags.expectNext()` sets `link` on the guarded op. On expiry the accept's
CQE reports `-ECANCELED` and the timeout CQE reports success (`res == 0`).

## `Factory`: threads and pollers

```zig
pub fn init(self: *Self, allocator: std.mem.Allocator, max_poller_threads: u32) !void;
pub fn deinit(self: *Self) void;
pub fn acquireRing(self: *Self, ring: *Ring, queueDepth: u32, weight: u32) !void;
```

Thread-safe. `acquireRing` picks the poller with the least accumulated `weight`
and attaches a new ring to it (`IORING_SETUP_ATTACH_WQ`); it starts a new poller
only while fewer than `max_poller_threads` exist and the best one still has load.
`weight` is your estimate of how much work the ring will do. The factory owns no
rings; the caller owns the storage passed to `acquireRing` and deinits each
`Ring`. The **master ring** (the first one in a group) must outlive every ring
attached to it, since attached rings share its kernel poller fd.

Every constructor in this library is in place: `init`/`spawn`/`acquireRing` take
a `*Self` as their first argument and write into it, so the object is never
returned by value. Declare the object (`undefined`) and pass its address. `init`
on the factory is in place in particular because it embeds a `pthread.Mutex` and
pthreads forbids copying an initialized mutex:

```zig
var mgr: Factory = undefined;
try mgr.init(allocator, 2);
defer mgr.deinit();
var ring: Ring = undefined;
try mgr.acquireRing(&ring, 4096, 1);
defer ring.deinit();
```

## `TaskFlags`

```zig
pub const TaskFlags = packed struct(u8) {
    fixed_file: bool = false,
    drain: bool = false,
    link: bool = false,
    hard_link: bool = false,
    force_async: bool = false,
    buffer_select: bool = false,
    skip_success: bool = false,
    pub inline fn flags(self: TaskFlags) u8;
    pub inline fn expectNext() TaskFlags; // { .link = true }
};
```

Pass `.{}` for defaults. `skip_success` suppresses the completion on success;
use with care for operations whose buffer/pointer you must reclaim (e.g.
timeouts), since it also hides the signal that the pointer is no longer needed.
`buffer_select` is set automatically by the `*ZC` buffer-select ops. `fixed_file`
is set automatically by the `*Fixed` pushes; set it by hand only when you address
a table slot through an operation that has no fixed variant, e.g.
`pushListen(slot, 1, 128, .{ .fixed_file = true })`.

## Timers

```zig
const spec = linux.kernel_timespec{ .sec = 0, .nsec = 500_000_000 }; // 500 ms
try ring.pushTimeout(taskIdx, &spec, .{});
```

Relative to submission unless flagged absolute (`linux.IORING_TIMEOUT_ABS`), and
expiry is reported as success by default. `spec` must stay valid until the
completion is consumed.

## `BufferSizeClass`

```zig
pub const BufferSizeClass = enum(u16) { tiny, small, net, page, big, huge };
```

| Class   | Bytes |
| ------- | ----- |
| `tiny`  | 128   |
| `small` | 512   |
| `net`   | 2048  |
| `page`  | 4096  |
| `big`   | 16384 |
| `huge`  | 65536 |

`size()` returns the byte size; `bgid()` returns the enum value used as the
kernel buffer group id.

## `ReorderBuffer`

Restores ordering when completions arrive out of order (for example across
multishot or concurrent ops). Items are tagged with an absolute sequence index
and released only once every earlier index has arrived.

```zig
var rb: ReorderBuffer = undefined;
try rb.init(allocator, 128, 21); // size pow2, <= 0xFFFF
defer rb.deinit();

rb.push(seqIdx, bytes) catch |err| switch (err) {
error.OutdatedFrame, error.FramesAreTooFarAway => return err,
else => return err,
};

if (rb.peekHeadCond(nextExpected)) |frame| {
// ... attempt work, keep the frame if you fail ...
rb.dropHead();
}
// or: if (rb.popHeadCond(nextExpected)) |frame| { ... } // removes it
```

- `size` (the reorder window) must be a power of two and at most `0xFFFF`, else
  `error.ReorderBufferSizeMustBeAPowOf2` / `error.ReorderBufferNoMoreThan32KibItems`.
  Backing storage is `2 * size` slots.
- `push` requires `data.len == itemSize`; copies the data in. An index below the
  current wave is `error.OutdatedFrame`, one `size` or more ahead is
  `error.FramesAreTooFarAway`.
- Returned slices (`popHeadCond`, `peekHeadCond`) are borrowed views valid only
  until a later `push` reuses the slot or `deinit` runs. Do not free them.
- `peekHeadCond` + `dropHead` lets you retry a failed operation without losing
  the frame; `popHeadCond` removes it immediately.

## `Slots(T)` and `BufferSlots`

Both hand out dense `u64` indices that are stable until `del`, with a root
table of `capacity` slots plus up to `childCount` lazily created child tables,
for `capacity * (1 + childCount)` values total.

```zig
var slots: Slots(u64) = undefined;
try slots.init(allocator, 4096, 1); // cap pow2, >= 4096
defer slots.deinit();
const i = try slots.add(42);
_ = slots.get(i); // ?u64
slots.del(i);

var bufs: BufferSlots = undefined;
try bufs.init(allocator, 16384, 32, 4); // 16384 * 32-byte buffers, 4 children
defer bufs.deinit();
const add = try bufs.addSlot(); // { .idx, .slice } aliases backing memory
@memcpy(add.slice, payload);
const j = try bufs.alloc(); // index only
```

- `capacity` must be a power of two and at least 4096 (`error.CapacityMustBePowerOfTwo`, `error.CapacityTooSmall`);
  `element_size`
  must be non-zero (`error.ElementSizeCannotBeZero`). Full tables return
  `error.NoFreeSlots`.
- `Slots(T)`: values are stored **by copy**, no destructor ever runs, so `T`
  must be trivially copyable and own nothing.
- `BufferSlots` slices alias the backing allocation: mutate freely, never free,
  and treat them as invalid after `del`/`deinit`. Reused slots are **not**
  zeroed.
- `Slots.add` returns `u64`; `get` is O (1) via shift/mask. `del` on an
  out-of-range or already-free index is a silent no-op.

## Threading wrappers

```zig
pub const Mutex = struct { init(*Mutex)/deinit, lock, unlock };
pub const CondVar = struct { init(*CondVar)/deinit, wait(mutex), signal, broadcast };
pub const Thread = struct {
    pub fn spawn(self: *Thread, context: anytype, comptime f: anytype) !void;
    pub fn join(self: Thread) void;
    pub fn setAffinity(self: Thread, coreId: u32) !void;
    pub fn setSelfAffinity(coreId: u32) !void;
};
```

- `Mutex`/`CondVar` embed the raw pthread object inline: they must live at a
  stable address, matching init/lock/wait/destroy on the same memory. Do not
  copy or move them once possibly contended.
- `init` takes the object by pointer and initializes it in place (there is no
  value-returning form), so the pthread object is never returned by value.
  Initialize a local or embedded field with `obj.init()`.
- `CondVar.wait` must be called holding the mutex and always inside a loop that
  re-checks the predicate (wakeups may be spurious). `signal`/`broadcast` do
  not hand off the mutex.
- `Thread.spawn(self, context, f)`: `context` may be a pointer (the pointee must
  outlive the thread until `join`) or `void`/`null`. Failure returns
  `error.ThreadSpawnFailed`. Every successful spawn needs exactly one `join`
  (not from the thread itself), else resources leak.
- `setAffinity` returns `error.CpuIdOutOfRange` or
  `error.SetCpuAffinityFailed`.

```zig
const worker = struct {
    fn run(state: *Shared) void { /* ... */ }
}.run;
var t: Thread = undefined;
try t.spawn(&state, worker);
t.join();
```

## Time and sockets

```zig
pub fn nowNs() u64;        // wall clock, Unix ns (vDSO)
pub fn monotonicNs() u64;  // monotonic ns, for elapsed-time deltas
```

```zig
pub fn createTCPServerSocket() !posix.fd_t;          // SO_REUSEADDR pre-set
pub fn createTCPClientSocket(opts: ?u32) !posix.fd_t; // opts = TCP option, e.g. linux.TCP.NODELAY
```

Both create `AF_INET` / `SOCK_STREAM` / `IPPROTO.TCP` sockets with
`SOCK_CLOEXEC`. The returned fd is caller-owned; close it with `Ring.pushClose`
or `close(2)`. Typical server sequence: `createTCPServerSocket` ->
`sockaddrIn4` into an owned record -> `pushBindAddr` -> `pushListen` ->
`pushAcceptMultishot`. On the `setsockopt`
failure path of `createTCPClientSocket` the fd is not closed by the helper (caller-visible leak on error); the server
helper does close on that path.

## Error reference

| Error                                                                                                                                 | Raised by                       |
| ------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------- |
| `error.ZigRingRequiresDepthPowOf2`                                                                                                    | `Ring.init`                     |
| `error.ZigRingSetupFailed`                                                                                                            | `Ring.init`                     |
| `error.RegisterBuffersFailed`                                                                                                         | `Ring.registerBuffers`          |
| `error.RegisterFilesFailed`                                                                                                           | `Ring.registerFiles`            |
| `error.UpdateFilesFailed`                                                                                                             | `Ring.updateFiles`              |
| `error.UnregisterFilesFailed`                                                                                                         | `Ring.unregisterFiles`          |
| `error.BufferOfSizeAlreadyInitialized`                                                                                                | `regiterSizeClassReceiveBuffer` |
| `error.BufferPoolNotInitialized`                                                                                                      | buffer-select `push*`           |
| `error.RingFull`                                                                                                                      | any `Ring.push*`                |
| `error.CapacityMustBePowerOfTwo`, `error.CapacityTooSmall`, `error.ElementSizeCannotBeZero`, `error.NoFreeSlots`                      | `Slots` / `BufferSlots`         |
| `error.ReorderBufferSizeMustBeAPowOf2`, `error.ReorderBufferNoMoreThan32KibItems`, `error.OutdatedFrame`, `error.FramesAreTooFarAway` | `ReorderBuffer`                 |
| `error.ThreadSpawnFailed`, `error.CpuIdOutOfRange`, `error.SetCpuAffinityFailed`                                                      | `Thread`                        |

## Gotcha checklist

- **Pointer lifetime**: every buffer/path/`timespec`/sockaddr passed to a
  `push*` must stay valid and unchanged until its `CQE` is consumed. For the
  vectored ops that includes both the iovec array and every segment it points to.
- **Return provided buffers exactly once** with `releaseBuffer`, or the pool
  drains and multishot recv starts returning `-ENOBUFS`.
- **`SEND_ZC` yields two CQEs** (`hasMore`, then `hasNotif`); the registered
  buffer is pinned until the `hasNotif` one.
- **The fixed-file table is yours**: indices, occupancy and size are your
  responsibility, nothing is validated locally, and each coarse registration
  error covers every kernel errno for that call. A partial `updateFiles` window
  counts as success.
- **`pushCloseFixed` frees the slot**: after its `res == 0` the slot can be reused
  by `updateFiles`; do not use it in between, and never `unregisterFiles` with
  fixed operations in flight.
- **Socket addresses live until the CQE**: build them with
  `Ring.sockaddrIn4`/`sockaddrIn6` in a record you own. The `*Ip4`/`*Ip6` sugar
  is frame-local, deprecated, and unsafe under SQPOLL.
- **Linked timeout must be in the same batch** as the op it guards, else
  `-EINVAL`.
- **Hot path first**: `popCQE` / `batchedCQ` before `park`; use
  `checkCQNotEmpty` to probe readiness without consuming.
- **One ring per thread**; the `Factory` is the thread-safe allocator.
- **Check `res`** every time: short reads/writes and negative errnos are normal.
- Do not rename the misspelled public names (`regiterSizeClassReceiveBuffer`).
