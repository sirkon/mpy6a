//! Tests for `main.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const dap = @import("dap");
const zigring = @import("zigring");
const config = @import("config.zig");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");
const messages = @import("messages.zig");
const state = @import("state.zig");
const cluster_transport = @import("cluster_transport.zig");

const file = @import("main.zig");
const max_threads = config.max_threads;
const posix = std.posix;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

/// Binds an ephemeral loopback port, learns its number and releases it. The
/// controllers then bind their own listeners on the returned ports.
pub fn pickLoopbackPort() !u16 {
    const raw = std.os.linux.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    if (std.os.linux.errno(raw) != .SUCCESS) return error.SocketFailed;
    const fd: posix.fd_t = @intCast(raw);
    defer _ = std.os.linux.close(fd);

    var addr = posix.sockaddr.in{
        .family = posix.AF.INET,
        .port = 0,
        .addr = @bitCast(std.Io.net.Ip4Address.loopback(0).bytes),
    };
    const bind_res = std.os.linux.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    if (std.os.linux.errno(bind_res) != .SUCCESS) return error.BindFailed;

    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    const name_res = std.os.linux.getsockname(fd, @ptrCast(&addr), &len);
    if (std.os.linux.errno(name_res) != .SUCCESS) return error.GetSockNameFailed;
    return std.mem.nativeToBig(u16, addr.port);
}

/// The two-shard group: host 0 dials host 1, so the first link travels the
/// full front-accept / greet / verdict path on both sides.
pub const ClusterPair = struct {
    node0: file.HarnessNode = .{},
    node1: file.HarnessNode = .{},

    pub fn init(self: *ClusterPair, tmp: *const std.testing.TmpDir, opts: file.ClusterOptions) !void {
        const dir0 = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/h0", .{tmp.sub_path[0..]});
        const dir1 = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/h1", .{tmp.sub_path[0..]});

        // §6 pins one peer port for the whole group, so the two shards share it
        // and are separated by loopback addresses instead.
        const peer_port = try pickLoopbackPort();

        // The nodes own their directory strings; a failure inside `init`
        // releases them through `HarnessNode.deinit`, which is safe before the
        // controller exists (only the directory is owned by then).
        errdefer self.node0.deinit();
        try self.node0.init(0, "127.0.0.1", "127.0.0.2", peer_port, dir0, opts);
        errdefer self.node1.deinit();
        try self.node1.init(1, "127.0.0.2", "127.0.0.1", peer_port, dir1, opts);
    }

    pub fn start(self: *ClusterPair) !void {
        try self.node0.start();
        try self.node1.start();
    }

    pub fn deinit(self: *ClusterPair) void {
        self.node1.deinit();
        self.node0.deinit();
    }
};

pub fn waitBothUp(pair: *ClusterPair, timeout_ns: u64) !void {
    const deadline = zigring.monotonicNs() + timeout_ns;
    while (zigring.monotonicNs() < deadline) {
        const e0 = file.nodeEntry(&pair.node0, 1);
        const e1 = file.nodeEntry(&pair.node1, 0);
        if (e0 != null and e1 != null and
            file.entryState(e0.?) == .up and file.entryState(e1.?) == .up) return;
        file.sleepNs(500 * std.time.ns_per_us);
    }
    return error.LinkUpTimeout;
}

pub fn waitBothNotUp(pair: *ClusterPair, timeout_ns: u64) !void {
    const deadline = zigring.monotonicNs() + timeout_ns;
    while (zigring.monotonicNs() < deadline) {
        const e0 = file.nodeEntry(&pair.node0, 1);
        const e1 = file.nodeEntry(&pair.node1, 0);
        const dead0 = e0 == null or file.entryState(e0.?) != .up;
        const dead1 = e1 == null or file.entryState(e1.?) != .up;
        if (dead0 and dead1) return;
        file.sleepNs(500 * std.time.ns_per_us);
    }
    return error.LinkStillUp;
}

pub fn connectTcp(host_text: []const u8, port: u16) !posix.fd_t {
    const raw = std.os.linux.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.NONBLOCK, 0);
    if (std.os.linux.errno(raw) != .SUCCESS) return error.SocketFailed;
    const fd: posix.fd_t = @intCast(raw);
    errdefer _ = std.os.linux.close(fd);

    const ip = if (std.mem.eql(u8, host_text, "localhost"))
        std.Io.net.Ip4Address.loopback(port)
    else
        try std.Io.net.Ip4Address.parse(host_text, port);
    var addr = posix.sockaddr.in{
        .family = posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast(ip.bytes),
    };
    const res = std.os.linux.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    const err = std.os.linux.errno(res);
    if (err == .SUCCESS) return fd;
    if (err != .INPROGRESS) return error.ConnectFailed;

    var fds = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
    const n = posix.poll(&fds, 5000) catch return error.ConnectTimedOut;
    if (n == 0) return error.ConnectTimedOut;
    if (fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL) != 0) return error.ConnectFailed;
    return fd;
}

test "a shard shutdown completes with expected == total" {
    // One front and one index: the count is satisfied only when both reported,
    // so an index that kept quiet would hold the process in its soft window.
    const total: u16 = 1 + 1 + 0;
    var stopped: [max_threads]bool = @splat(false);

    try std.testing.expect(file.markStopped(&stopped, total, 1));
    try std.testing.expect(file.markStopped(&stopped, total, 0));
    var done: u16 = 0;
    for (stopped[0..total]) |reported| {
        if (reported) done += 1;
    }
    try std.testing.expectEqual(total, done);
}

test "a duplicate report does not count twice" {
    const total: u16 = 2;
    var stopped: [max_threads]bool = @splat(false);

    try std.testing.expect(file.markStopped(&stopped, total, 1));
    // The same ring reporting again moves nothing ...
    try std.testing.expect(!file.markStopped(&stopped, total, 1));
    // ... and neither does a ring the shard does not have.
    try std.testing.expect(!file.markStopped(&stopped, total, total));
    try std.testing.expect(!stopped[total]);
}

test "the process escalates once after the soft window" {
    var escalation: file.Escalation = .{};
    const window_ticks: u32 = 5;

    // Nothing happens before the soft window closes ...
    for (0..window_ticks - 1) |_| {
        try std.testing.expectEqual(file.Escalation.Step.wait, escalation.onTick(window_ticks));
    }
    // ... the closing tick broadcasts the hard demand exactly once ...
    try std.testing.expectEqual(file.Escalation.Step.broadcast_hard, escalation.onTick(window_ticks));
    for (0..window_ticks - 1) |_| {
        try std.testing.expectEqual(file.Escalation.Step.wait, escalation.onTick(window_ticks));
    }
    // ... and the second window closes on the timeout.
    try std.testing.expectEqual(file.Escalation.Step.timeout, escalation.onTick(window_ticks));
    try std.testing.expect(escalation.escalated);
}

test "a second window turns into ShutdownTimeout" {
    var escalation: file.Escalation = .{};

    // A one-tick window: the first tick broadcasts, the second expires.
    try std.testing.expectEqual(file.Escalation.Step.broadcast_hard, escalation.onTick(1));
    try std.testing.expectEqual(file.Escalation.Step.timeout, escalation.onTick(1));
}

test "a hard demand does not wake a stopped ring" {
    var stopped: [max_threads]bool = @splat(false);
    _ = file.markStopped(&stopped, 3, 1);

    try std.testing.expect(!file.demandAddressed(messages.HardShutdownMsgResult, &stopped, 1));
    try std.testing.expect(file.demandAddressed(messages.HardShutdownMsgResult, &stopped, 0));
    try std.testing.expect(file.demandAddressed(messages.HardShutdownMsgResult, &stopped, 2));

    // The soft demand goes out to everyone, a reported ring included.
    try std.testing.expect(file.demandAddressed(messages.SoftShutdownMsgResult, &stopped, 1));
}

test "reportNotStopped names the missing rings" {
    var stopped: [max_threads]bool = @splat(false);
    _ = file.markStopped(&stopped, 4, 0);
    _ = file.markStopped(&stopped, 4, 2);

    var buf: [max_threads]u16 = undefined;
    const missing = file.missingRings(4, &stopped, &buf);
    try std.testing.expectEqualSlices(u16, &.{ 1, 3 }, missing);

    // The tail beyond `total` is never part of the report.
    var all_stopped: [max_threads]bool = @splat(true);
    try std.testing.expectEqualSlices(u16, &.{}, file.missingRings(2, &all_stopped, &buf));
}

test "awaitStopCause reports a process-stop request with its sender" {
    var f: file.StopFixture = undefined;
    try f.init();
    defer f.deinit();

    var guard = try f.ctrl.openStopGuard();
    defer f.ctrl.closeStopGuard(&guard);

    try f.ctrl.init_ring.ring.pushMsgRingFd(
        f.ctrl.init_ring.ring.fd,
        messages.ProcessStopRequestIdx,
        2,
        .{},
    );

    const cause = try f.ctrl.awaitStopCause(&guard, &f.ctrl.init_ring);
    try std.testing.expect(std.meta.activeTag(cause) == .process_stop);
    try std.testing.expectEqual(@as(u16, 2), cause.process_stop);
}

test "awaitStopCause reports a blocked stop signal" {
    var f: file.StopFixture = undefined;
    try f.init();
    defer f.deinit();

    // Ignoring TERM keeps a failed read from terminating the whole test run
    // when `closeStopGuard` restores the mask.
    const ignore: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    var previous_action: posix.Sigaction = undefined;
    posix.sigaction(posix.SIG.TERM, &ignore, &previous_action);
    defer posix.sigaction(posix.SIG.TERM, &previous_action, null);

    // The guard itself blocks the stop signals and holds the descriptor.
    var guard = try f.ctrl.openStopGuard();
    defer f.ctrl.closeStopGuard(&guard);

    try posix.raise(posix.SIG.TERM);

    const cause = try f.ctrl.awaitStopCause(&guard, &f.ctrl.init_ring);
    try std.testing.expect(std.meta.activeTag(cause) == .signal);
    try std.testing.expectEqual(@as(u32, @backingInt(posix.SIG.TERM)), cause.signal);
}

test "awaitStopCause drops a foreign init-ring completion" {
    var f: file.StopFixture = undefined;
    try f.init();
    defer f.deinit();

    var guard = try f.ctrl.openStopGuard();
    defer f.ctrl.closeStopGuard(&guard);

    try f.ctrl.init_ring.ring.pushMsgRingFd(
        f.ctrl.init_ring.ring.fd,
        messages.InitializedIdx,
        0,
        .{},
    );
    try f.ctrl.init_ring.ring.pushMsgRingFd(
        f.ctrl.init_ring.ring.fd,
        messages.ProcessStopRequestIdx,
        1,
        .{},
    );

    const cause = try f.ctrl.awaitStopCause(&guard, &f.ctrl.init_ring);
    try std.testing.expect(std.meta.activeTag(cause) == .process_stop);
    try std.testing.expectEqual(@as(u16, 1), cause.process_stop);
    try std.testing.expect(f.ctrl.init_ring.ring.popCQE() == null);
}

fn stopMaskHas(sig: posix.SIG) bool {
    var current: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, null, &current);
    return posix.sigismember(&current, sig);
}

test "drainStopSignals consumes every queued stop signal to EAGAIN" {
    // Ignoring the stop signals keeps a failed assertion from killing the test
    // run when `closeStopGuard` restores the mask.
    const ignore: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    var prev_int: posix.Sigaction = undefined;
    var prev_term: posix.Sigaction = undefined;
    var prev_hup: posix.Sigaction = undefined;
    posix.sigaction(posix.SIG.INT, &ignore, &prev_int);
    defer posix.sigaction(posix.SIG.INT, &prev_int, null);
    posix.sigaction(posix.SIG.TERM, &ignore, &prev_term);
    defer posix.sigaction(posix.SIG.TERM, &prev_term, null);
    posix.sigaction(posix.SIG.HUP, &ignore, &prev_hup);
    defer posix.sigaction(posix.SIG.HUP, &prev_hup, null);

    var guard = try resources.openStopGuard();
    defer resources.closeStopGuard(&guard);

    try posix.raise(posix.SIG.INT);
    try posix.raise(posix.SIG.TERM);
    try posix.raise(posix.SIG.HUP);

    const first = try resources.drainStopSignals(&guard);
    try std.testing.expect(first != null);
    const signo = first.?;
    try std.testing.expect(
        signo == @backingInt(posix.SIG.INT) or
            signo == @backingInt(posix.SIG.TERM) or
            signo == @backingInt(posix.SIG.HUP),
    );

    // All queued records were consumed: the next read reaches EAGAIN and the
    // descriptor is no longer readable.
    try std.testing.expectEqual(@as(?u32, null), try resources.drainStopSignals(&guard));
    var fds = [1]posix.pollfd{.{
        .fd = res_handle.borrow(&guard.signal_fd),
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 0), try posix.poll(&fds, 0));
}

test "the signal mask stays blocked through ctrl.deinit until guard close" {
    var before: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, null, &before);
    const before_term = posix.sigismember(&before, posix.SIG.TERM);
    const before_int = posix.sigismember(&before, posix.SIG.INT);
    const before_hup = posix.sigismember(&before, posix.SIG.HUP);

    var guard = try resources.openStopGuard();
    var guard_open = true;
    defer if (guard_open) resources.closeStopGuard(&guard);

    try std.testing.expect(stopMaskHas(posix.SIG.TERM));
    try std.testing.expect(stopMaskHas(posix.SIG.INT));
    try std.testing.expect(stopMaskHas(posix.SIG.HUP));

    var f: file.StopFixture = undefined;
    try f.init();
    f.deinit();

    // `ctrl.deinit()` must not restore the stop mask beneath live resources;
    // the guard is the only owner of that restoration.
    try std.testing.expect(stopMaskHas(posix.SIG.TERM));
    try std.testing.expect(stopMaskHas(posix.SIG.INT));
    try std.testing.expect(stopMaskHas(posix.SIG.HUP));

    resources.closeStopGuard(&guard);
    guard_open = false;

    try std.testing.expectEqual(before_term, stopMaskHas(posix.SIG.TERM));
    try std.testing.expectEqual(before_int, stopMaskHas(posix.SIG.INT));
    try std.testing.expectEqual(before_hup, stopMaskHas(posix.SIG.HUP));
}

test "500 ms and 750 ms timeouts produce one tick and a nonzero init deadline" {
    for ([_]u64{ 500 * std.time.ns_per_ms, 750 * std.time.ns_per_ms }) |timeout_ns| {
        try std.testing.expectEqual(@as(u32, 1), file.tickCount(timeout_ns));
        const spec = file.initDeadlineSpec(timeout_ns);
        try std.testing.expect(spec.sec != 0 or spec.nsec != 0);
        try std.testing.expectEqual(
            @as(i64, @intCast(timeout_ns)),
            spec.sec * std.time.ns_per_s + spec.nsec,
        );
    }

    // Whole-second values keep their existing tick counts.
    try std.testing.expectEqual(@as(u32, 2), file.tickCount(std.time.ns_per_s));
    try std.testing.expectEqual(@as(u32, 16), file.tickCount(8 * std.time.ns_per_s));
}

test "waitForInitialized disarms the startup deadline" {
    var f: file.StopFixture = undefined;
    try f.init();
    defer f.deinit();
    f.cfg.init_timeout = config.seconds(1);

    try f.ctrl.init_ring.ring.pushMsgRingFd(
        f.ctrl.init_ring.ring.fd,
        messages.InitializedIdx,
        0,
        .{},
    );

    var reported: [max_threads]bool = @splat(false);
    try std.testing.expect(try file.waitForInitialized(&f.ctrl, null, 1, &reported) == null);
    try std.testing.expect(reported[0]);

    // Past the deadline the canceled ticker must leave no completion behind.
    file.sleepNs(1200 * std.time.ns_per_ms);
    try std.testing.expect(f.ctrl.init_ring.ring.popCQE() == null);
}

/// A forked child whose stderr is captured through a pipe. `spawn` returns
/// null in the child after redirecting its stderr; the child body exits with
/// `std.process.exit`.
const ForkedChild = struct {
    pid: posix.pid_t,
    read_fd: posix.fd_t,

    fn spawn() !?ForkedChild {
        var fds: [2]posix.fd_t = undefined;
        const pipe_res = std.os.linux.pipe2(&fds, .{ .CLOEXEC = true });
        if (std.os.linux.errno(pipe_res) != .SUCCESS) return error.PipeFailed;

        const raw_pid = std.os.linux.fork();
        const fork_err = std.os.linux.errno(raw_pid);
        if (fork_err != .SUCCESS) {
            _ = std.os.linux.close(fds[0]);
            _ = std.os.linux.close(fds[1]);
            return error.ForkFailed;
        }
        if (raw_pid == 0) {
            _ = std.os.linux.close(fds[0]);
            const dup_res = std.os.linux.dup2(fds[1], 2);
            if (std.os.linux.errno(dup_res) != .SUCCESS) std.process.exit(97);
            if (fds[1] != 2) _ = std.os.linux.close(fds[1]);
            return null;
        }
        _ = std.os.linux.close(fds[1]);
        return .{ .pid = @intCast(raw_pid), .read_fd = fds[0] };
    }

    fn waitStatus(self: *ForkedChild, timeout_ns: u64) !u32 {
        const deadline = zigring.monotonicNs() + timeout_ns;
        while (true) {
            var status: i32 = 0;
            const rc = std.os.linux.waitpid(self.pid, &status, std.os.linux.W.NOHANG);
            const err = std.os.linux.errno(rc);
            if (err == .SUCCESS) {
                if (rc != 0) return @bitCast(status);
            } else if (err != .INTR) {
                return error.WaitFailed;
            }
            if (zigring.monotonicNs() >= deadline) {
                _ = std.os.linux.kill(self.pid, posix.SIG.KILL);
                _ = std.os.linux.waitpid(self.pid, &status, 0);
                return error.ChildTimeout;
            }
            file.sleepNs(1 * std.time.ns_per_ms);
        }
    }

    fn collect(self: *ForkedChild) ![]u8 {
        defer _ = std.os.linux.close(self.read_fd);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(std.testing.allocator);
        var buf: [4096]u8 = undefined;
        while (true) {
            const rc = std.os.linux.read(self.read_fd, &buf, buf.len);
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return error.ReadFailed;
            if (rc == 0) break;
            try out.appendSlice(std.testing.allocator, buf[0..rc]);
        }
        return out.toOwnedSlice(std.testing.allocator);
    }
};

fn ignoreSignal(sig: posix.SIG) posix.Sigaction {
    const ignore: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    var previous: posix.Sigaction = undefined;
    posix.sigaction(sig, &ignore, &previous);
    return previous;
}

fn restoreSignal(sig: posix.SIG, previous: posix.Sigaction) void {
    posix.sigaction(sig, &previous, null);
}

fn initFixtureRings(f: *file.StopFixture, total: u16) !void {
    for (0..total) |i| {
        try f.ctrl.initRing(@intCast(i), 1);
    }
}

fn deinitFixtureRings(f: *file.StopFixture, total: u16) void {
    for (0..total) |i| {
        f.ctrl.rings[i].deinit();
    }
}

const FlakySender = struct {
    remaining_full: u32 = 0,
    attempts: usize = 0,
    sent: usize = 0,
    last_task_idx: u64 = 0,
    last_res: u32 = 0,

    pub fn push(self: *FlakySender, target_fd: posix.fd_t, task_idx: u64, res: u32) !void {
        _ = target_fd;
        self.attempts += 1;
        if (self.remaining_full > 0) {
            self.remaining_full -= 1;
            return error.RingFull;
        }
        self.sent += 1;
        self.last_task_idx = task_idx;
        self.last_res = res;
    }
};

const UnexpectedSender = struct {
    pub fn push(
        self: *UnexpectedSender,
        target_fd: posix.fd_t,
        task_idx: u64,
        res: u32,
    ) error{Unexpected}!void {
        _ = self;
        _ = target_fd;
        _ = task_idx;
        _ = res;
        return error.Unexpected;
    }
};

const RingResponder = struct {
    const Mode = enum { any_demand, hard_only };

    ctrl: *resources.Controller,
    total: u16,
    mode: Mode,
    running: std.atomic.Value(bool),
    hard_seen: std.atomic.Value(bool),
    reported: [max_threads]bool = @splat(false),
    reported_count: u16 = 0,

    fn run(self: *RingResponder) void {
        while (self.running.load(.acquire) and self.reported_count < self.total) {
            var did_work = false;
            var ring_idx: u16 = 0;
            while (ring_idx < self.total) : (ring_idx += 1) {
                if (self.reported[ring_idx]) continue;
                while (self.ctrl.rings[ring_idx].ring.popCQE()) |cqe| {
                    did_work = true;
                    if (cqe.taskIdx() != messages.ShutdownDemandIdx) continue;
                    if (cqe.res == messages.HardShutdownMsgResult) {
                        self.hard_seen.store(true, .release);
                        self.report(ring_idx);
                    } else if (cqe.res == messages.SoftShutdownMsgResult and self.mode == .any_demand) {
                        self.report(ring_idx);
                    }
                }
            }
            if (!did_work) file.sleepNs(200 * std.time.ns_per_us);
        }
    }

    fn report(self: *RingResponder, ring_idx: u16) void {
        if (self.reported[ring_idx]) return;
        const worker_ring = &self.ctrl.rings[ring_idx];
        while (true) {
            worker_ring.ring.pushMsgRingFd(
                self.ctrl.init_ring.ring.fd,
                messages.ShutdownDoneIdx,
                ring_idx,
                .{},
            ) catch |err| switch (err) {
                error.RingFull => {
                    std.atomic.spinLoopHint();
                    continue;
                },
                error.Unexpected => {},
            };
            break;
        }
        worker_ring.submitPending();
        self.reported[ring_idx] = true;
        self.reported_count += 1;
    }
};

const SignalTimer = struct {
    pid: posix.pid_t,
    tid: posix.pid_t,
    delay_ns: u64,

    fn run(self: *SignalTimer) void {
        file.sleepNs(self.delay_ns);
        _ = std.os.linux.tgkill(self.pid, self.tid, posix.SIG.TERM);
    }
};

test "broadcastStartWork spins through RingFull" {
    var f: file.StopFixture = undefined;
    try f.init();
    defer f.deinit();

    const total: u16 = 3;
    for (0..total) |i| f.ctrl.rings[i].ring.fd = @intCast(10 + i);

    // Six refusals: the first ring spins through all six before succeeding,
    // the next two succeed on their first attempt.
    var sender = FlakySender{ .remaining_full = 6 };
    try file.broadcastStartWorkWith(&f.ctrl, total, 42, &sender);

    try std.testing.expectEqual(@as(usize, 3), sender.sent);
    try std.testing.expectEqual(@as(usize, 9), sender.attempts);
    try std.testing.expectEqual(messages.StartWorkIdx, sender.last_task_idx);
    try std.testing.expectEqual(@as(u32, 42), sender.last_res);
}

test "broadcastDemand spins through RingFull and skips stopped rings" {
    var f: file.StopFixture = undefined;
    try f.init();
    defer f.deinit();

    const total: u16 = 3;
    for (0..total) |i| f.ctrl.rings[i].ring.fd = @intCast(20 + i);

    var stopped: [max_threads]bool = @splat(false);
    _ = file.markStopped(&stopped, total, 1);

    var sender = FlakySender{ .remaining_full = 1 };
    try file.broadcastDemandWith(&f.ctrl, total, &stopped, messages.HardShutdownMsgResult, &sender);

    // Ring 1 already reported and is skipped; ring 0 hit RingFull once, ring 2
    // succeeded on the first try.
    try std.testing.expectEqual(@as(usize, 2), sender.sent);
    try std.testing.expectEqual(@as(usize, 3), sender.attempts);
    try std.testing.expectEqual(messages.ShutdownDemandIdx, sender.last_task_idx);
    try std.testing.expectEqual(messages.HardShutdownMsgResult, sender.last_res);

    var failing = UnexpectedSender{};
    try std.testing.expectError(
        error.Unexpected,
        file.broadcastDemandWith(&f.ctrl, total, &stopped, messages.HardShutdownMsgResult, &failing),
    );
}

test "a successful shutdown leaves no stale ShutdownTickIdx on the init ring" {
    var f: file.StopFixture = undefined;
    try f.init();
    defer f.deinit();
    const total: u16 = 3;
    var rings_ready: u16 = 0;
    defer {
        var i: u16 = 0;
        while (i < rings_ready) : (i += 1) f.ctrl.rings[i].deinit();
    }
    try initFixtureRings(&f, total);
    rings_ready = total;

    var responder = RingResponder{
        .ctrl = &f.ctrl,
        .total = total,
        .mode = .any_demand,
        .running = std.atomic.Value(bool).init(true),
        .hard_seen = std.atomic.Value(bool).init(false),
    };
    const responder_thread = try std.Thread.spawn(.{}, RingResponder.run, .{&responder});
    defer {
        responder.running.store(false, .release);
        responder_thread.join();
    }

    try file.shutdown(&f.ctrl, total);

    // A canceled ticker's final completion may race the return; wait past the
    // tick interval and verify the reused init ring stayed completely clean.
    try std.testing.expect(f.ctrl.init_ring.ring.popCQE() == null);
    file.sleepNs(1200 * std.time.ns_per_ms);
    try std.testing.expect(f.ctrl.init_ring.ring.popCQE() == null);
}

test "a repeated signal during the soft window triggers the hard broadcast immediately" {
    var f: file.StopFixture = undefined;
    try f.init();
    defer f.deinit();
    f.cfg.shutdown_timeout = config.seconds(1);

    const total: u16 = 3;
    var rings_ready: u16 = 0;
    defer {
        var i: u16 = 0;
        while (i < rings_ready) : (i += 1) f.ctrl.rings[i].deinit();
    }
    try initFixtureRings(&f, total);
    rings_ready = total;

    const previous_term = ignoreSignal(posix.SIG.TERM);
    defer restoreSignal(posix.SIG.TERM, previous_term);

    var guard = try resources.openStopGuard();
    defer resources.closeStopGuard(&guard);

    var responder = RingResponder{
        .ctrl = &f.ctrl,
        .total = total,
        .mode = .hard_only,
        .running = std.atomic.Value(bool).init(true),
        .hard_seen = std.atomic.Value(bool).init(false),
    };
    const responder_thread = try std.Thread.spawn(.{}, RingResponder.run, .{&responder});
    defer {
        responder.running.store(false, .release);
        responder_thread.join();
    }

    var timer = SignalTimer{
        .pid = std.os.linux.getpid(),
        .tid = std.os.linux.gettid(),
        .delay_ns = 100 * std.time.ns_per_ms,
    };
    const timer_thread = try std.Thread.spawn(.{}, SignalTimer.run, .{&timer});
    defer timer_thread.join();

    const started_at = zigring.monotonicNs();
    try file.shutdownWith(&f.ctrl, total, .{ .guard = &guard });
    const elapsed = zigring.monotonicNs() - started_at;

    // The soft window is 1 s (two 500 ms ticks); the repeated signal must cut
    // it immediately, so the hard-only responder reports around 100 ms.
    try std.testing.expect(responder.hard_seen.load(.acquire));
    try std.testing.expect(elapsed < 750 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(?u32, null), try resources.drainStopSignals(&guard));
}

test "a fatal process stop during the soft window escalates to hard immediately" {
    var f: file.StopFixture = undefined;
    try f.init();
    defer f.deinit();
    f.cfg.shutdown_timeout = config.seconds(1);

    const total: u16 = 3;
    var rings_ready: u16 = 0;
    defer {
        var i: u16 = 0;
        while (i < rings_ready) : (i += 1) f.ctrl.rings[i].deinit();
    }
    try initFixtureRings(&f, total);
    rings_ready = total;

    var responder = RingResponder{
        .ctrl = &f.ctrl,
        .total = total,
        .mode = .hard_only,
        .running = std.atomic.Value(bool).init(true),
        .hard_seen = std.atomic.Value(bool).init(false),
    };
    const responder_thread = try std.Thread.spawn(.{}, RingResponder.run, .{&responder});
    defer {
        responder.running.store(false, .release);
        responder_thread.join();
    }

    // The elephant's fatal request lands on the init ring right after the
    // soft demand; shutdown must escalate on it instead of waiting the 1 s
    // soft window.
    try f.ctrl.init_ring.ring.pushMsgRingFd(
        f.ctrl.init_ring.ring.fd,
        messages.ProcessStopRequestIdx,
        2,
        .{},
    );
    const started_at = zigring.monotonicNs();
    try file.shutdownWith(&f.ctrl, total, .{});
    const elapsed = zigring.monotonicNs() - started_at;

    try std.testing.expect(responder.hard_seen.load(.acquire));
    try std.testing.expect(elapsed < 750 * std.time.ns_per_ms);
}

test "a fatal process stop starts hard shutdown immediately" {
    var f: file.StopFixture = undefined;
    try f.init();
    defer f.deinit();
    f.cfg.shutdown_timeout = config.seconds(1);

    const total: u16 = 3;
    var rings_ready: u16 = 0;
    defer {
        var i: u16 = 0;
        while (i < rings_ready) : (i += 1) f.ctrl.rings[i].deinit();
    }
    try initFixtureRings(&f, total);
    rings_ready = total;

    var responder = RingResponder{
        .ctrl = &f.ctrl,
        .total = total,
        .mode = .hard_only,
        .running = std.atomic.Value(bool).init(true),
        .hard_seen = std.atomic.Value(bool).init(false),
    };
    const responder_thread = try std.Thread.spawn(.{}, RingResponder.run, .{&responder});
    defer {
        responder.running.store(false, .release);
        responder_thread.join();
    }

    // The same cause the elephant's corrupt-registry fatality posts.
    const cause = resources.StopCause{ .process_stop = 2 };
    const started_at = zigring.monotonicNs();
    try file.shutdownForCause(&f.ctrl, total, cause, .{});
    const elapsed = zigring.monotonicNs() - started_at;

    // The soft window is 1 s; a fatal process stop must skip it entirely.
    try std.testing.expect(responder.hard_seen.load(.acquire));
    try std.testing.expect(elapsed < 750 * std.time.ns_per_ms);
}

test "a stop signal in phase A skips launch and reaches normal shutdown" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir);
    const shm = resources.testShmFor(dir) orelse return error.SkipZigTest;
    defer resources.testShmUnlink(shm);

    const cfg: config.Config = .{
        // An unbindable address: if launch were not skipped, creating the
        // server socket would fail and runShard would return an error.
        .bind = "not-an-ip",
        .port = 0,
        .indexes = 1,
        .index_cores = .{ .cores = &.{0} },
        .elephants = 0,
        .queue_depth = 64,
        .cross_task_slots = 64,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = shm, .dir = dir } },
        .snapshots = .{},
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };

    const maybe_child = try ForkedChild.spawn();
    if (maybe_child == null) {
        _ = ignoreSignal(posix.SIG.TERM);
        const guard = resources.openStopGuard() catch std.process.exit(2);
        var guard_mut = guard;
        posix.raise(posix.SIG.TERM) catch std.process.exit(3);
        file.runShard(std.heap.c_allocator, &cfg, &guard_mut) catch |err| {
            std.debug.print("runShard failed: {s}\n", .{@errorName(err)});
            std.process.exit(4);
        };
        resources.closeStopGuard(&guard_mut);
        std.process.exit(0);
    }

    var child = maybe_child.?;
    const status = child.waitStatus(15 * std.time.ns_per_s) catch |err| {
        std.debug.print("child wait failed: {s}\n", .{@errorName(err)});
        return err;
    };
    const output = try child.collect();
    defer std.testing.allocator.free(output);

    if (!std.os.linux.W.IFEXITED(status) or std.os.linux.W.EXITSTATUS(status) != 0) {
        std.debug.print("phase A child output:\n{s}\n", .{output});
        return error.ChildFailed;
    }
}

test "both shutdown windows expiring print missingRings and exit 1 without ctrl.deinit" {
    const maybe_child = try ForkedChild.spawn();
    if (maybe_child == null) {
        _ = ignoreSignal(posix.SIG.TERM);
        _ = ignoreSignal(posix.SIG.INT);

        var f: file.StopFixture = undefined;
        f.init() catch std.process.exit(2);
        f.cfg.shutdown_timeout = config.seconds(1);

        const guard = resources.openStopGuard() catch std.process.exit(3);
        var guard_mut = guard;
        defer {
            std.debug.print("GUARD_CLOSED\n", .{});
            resources.closeStopGuard(&guard_mut);
        }

        const total: u16 = 3;
        var rings_ready: u16 = 0;
        defer {
            std.debug.print("DEINIT\n", .{});
            var i: u16 = 0;
            while (i < rings_ready) : (i += 1) f.ctrl.rings[i].deinit();
            f.deinit();
        }
        initFixtureRings(&f, total) catch std.process.exit(4);
        rings_ready = total;

        var stopped: [max_threads]bool = @splat(false);
        file.shutdownWith(&f.ctrl, total, .{ .guard = &guard_mut, .stopped = &stopped }) catch |err| {
            std.debug.print("RETURNED_ERR {s}\n", .{@errorName(err)});
            std.process.exit(5);
        };
        std.debug.print("RETURNED_OK\n", .{});
        std.process.exit(6);
    }

    var child = maybe_child.?;
    const status = child.waitStatus(15 * std.time.ns_per_s) catch |err| {
        std.debug.print("child wait failed: {s}\n", .{@errorName(err)});
        return err;
    };
    const output = try child.collect();
    defer std.testing.allocator.free(output);

    try std.testing.expect(std.os.linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u8, 1), std.os.linux.W.EXITSTATUS(status));
    try std.testing.expect(std.mem.indexOf(u8, output, "shutdown timed out") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "front#0") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "index#1") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "elephant#2") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "DEINIT") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "GUARD_CLOSED") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "RETURNED") == null);
}

test "u128 high-bits collision" {
    var sessions: [3]state.Session = undefined;
    var t = state.SessionsMap.init(std.testing.allocator);
    defer t.deinit();

    // Keys differing ONLY in the high 64 bits. The vendored AutoHashFn would
    // panic on these; the session map hashes the index slice and keeps
    // full-width equality.
    const first: u128 = 0x0000_0000_0000_0001_0000_0000_0000_0001;
    const second: u128 = 0x0000_0000_0000_0001_0000_0000_0000_0002;
    const third: u128 = 0x0000_0000_0000_0002_0000_0000_0000_0001;

    try t.put(first, &sessions[0]);
    try t.put(second, &sessions[1]);
    try t.put(third, &sessions[2]);

    try std.testing.expectEqual(&sessions[0], t.get(first).?);
    try std.testing.expectEqual(&sessions[1], t.get(second).?);
    try std.testing.expectEqual(&sessions[2], t.get(third).?);
}

test "index gates open after startup recovery and readiness" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg: config.Config = .{
        .bind = "127.0.0.1",
        .port = 0,
        .indexes = 1,
        .index_cores = .{ .cores = &.{0} },
        .elephants = 0,
        .queue_depth = 64,
        .cross_task_slots = 64,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = resources.testShmFor(dir) orelse return error.SkipZigTest, .dir = dir } },
        .snapshots = .{},
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };

    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    // Both per-index gates start closed: nothing is accepted before the index
    // thread finishes WAL recovery and opens them.
    try testing.expect(!ctrl.acceptsClient(0));
    try testing.expect(!ctrl.acceptsPeer(0));

    try ctrl.spawnThreads();

    const total: u16 = 1 + cfg.indexes + cfg.elephants;
    var reported: [max_threads]bool = @splat(false);
    try std.testing.expect(try file.waitForInitialized(&ctrl, null, total, &reported) == null);

    // `runThread` no longer opens the gate before `INITIALIZED`; the index
    // thread opens the peer gate after WAL recovery and the client gate on
    // operational readiness. Cold start/dev mode is immediately operational
    // (`.idle`), so the client gate opens once recovery completes.
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (!ctrl.acceptsClient(0) and zigring.monotonicNs() < deadline) {
        file.sleepNs(50 * std.time.ns_per_us);
    }
    try testing.expect(ctrl.acceptsPeer(0));
    try testing.expect(ctrl.acceptsClient(0));

    try file.shutdown(&ctrl, total);
    ctrl.joinThreads();
}

test "stage K: the greet establishes the link on both shards" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pair: ClusterPair = .{};
    try pair.init(&tmp, .{});
    defer pair.deinit();

    const started_at = zigring.monotonicNs();
    try pair.start();
    try waitBothUp(&pair, 10 * std.time.ns_per_s);

    // §K1: the first dial lands without a retry, inside the handshake bound.
    const less_than_backoff_bound = zigring.monotonicNs() - started_at < cluster_transport.RETRY_MAX;
    try std.testing.expect(less_than_backoff_bound);

    const e0 = file.nodeEntry(&pair.node0, 1).?;
    const e1 = file.nodeEntry(&pair.node1, 0).?;
    try std.testing.expectEqual(cluster_transport.LinkState.up, file.entryState(e0));
    try std.testing.expectEqual(cluster_transport.LinkState.up, file.entryState(e1));
    try std.testing.expect(e0.fd.isHeld() and e1.fd.isHeld());
    try std.testing.expect(file.volatileLoad(?u64, &e0.connect_task) == null);
    try std.testing.expect(file.volatileLoad(?u64, &e0.verdict_task) == null);
    try std.testing.expect(file.volatileLoad(?u64, &e0.retry_task) == null);
    try std.testing.expect(file.volatileLoad(?u64, &e1.keepalive_task) != null);
    try std.testing.expect(file.volatileLoad(?u64, &e0.keepalive_task) != null);
    try std.testing.expectEqual(cluster_transport.RETRY_MIN, e0.retry_backoff);

    try pair.node0.stopSoft();
    try pair.node1.stopSoft();
    try std.testing.expectEqual(cluster_transport.LinkState.none, file.entryState(e0));
    try std.testing.expectEqual(cluster_transport.LinkState.none, file.entryState(e1));
    try std.testing.expect(!e0.fd.isHeld() and !e1.fd.isHeld());
}

test "cold start gates open for clients and peers after recovery" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pair: ClusterPair = .{};
    try pair.init(&tmp, .{});
    defer pair.deinit();

    try pair.start();
    try waitBothUp(&pair, 10 * std.time.ns_per_s);

    // Cold start is `.idle`/immediately operational: after recovery both the
    // peer gate (for replication) and the client gate are open on both hosts.
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while ((!pair.node0.ctrl.acceptsClient(0) or !pair.node1.ctrl.acceptsClient(0)) and
        zigring.monotonicNs() < deadline)
    {
        file.sleepNs(50 * std.time.ns_per_us);
    }
    try std.testing.expect(pair.node0.ctrl.acceptsPeer(0));
    try std.testing.expect(pair.node1.ctrl.acceptsPeer(0));
    try std.testing.expect(pair.node0.ctrl.acceptsClient(0));
    try std.testing.expect(pair.node1.ctrl.acceptsClient(0));

    try pair.node0.stopSoft();
    try pair.node1.stopSoft();
}

test "stage K: the keepalive pulses round trip and both links stay up" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pair: ClusterPair = .{};
    try pair.init(&tmp, .{ .keepalive_interval = config.seconds(1) });
    defer pair.deinit();

    try pair.start();
    try waitBothUp(&pair, 10 * std.time.ns_per_s);

    const e0 = file.nodeEntry(&pair.node0, 1).?;
    const e1 = file.nodeEntry(&pair.node1, 0).?;
    const epoch0 = file.entryEpoch(e0);
    const epoch1 = file.entryEpoch(e1);
    const sent0 = file.entrySeq(e0);
    const sent1 = file.entrySeq(e1);

    // Three keepalive periods: each tick sends one pulse (and the peer one
    // acknowledgement), and a tick that finds no acknowledgement kills the
    // link. Staying up across three periods is the round trip.
    file.sleepNs(3200 * std.time.ns_per_ms);

    try std.testing.expectEqual(cluster_transport.LinkState.up, file.entryState(e0));
    try std.testing.expectEqual(cluster_transport.LinkState.up, file.entryState(e1));
    try std.testing.expectEqual(epoch0, file.entryEpoch(e0));
    try std.testing.expectEqual(epoch1, file.entryEpoch(e1));
    try std.testing.expect(file.entrySeq(e0) >= sent0 + 2);
    try std.testing.expect(file.entrySeq(e1) >= sent1 + 2);

    try pair.node0.stopSoft();
    try pair.node1.stopSoft();
}

test "stage K: a duplicate greet while the link is up is answered host_index_squatting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pair: ClusterPair = .{};
    try pair.init(&tmp, .{});
    defer pair.deinit();

    try pair.start();
    try waitBothUp(&pair, 10 * std.time.ns_per_s);

    const e0 = file.nodeEntry(&pair.node0, 1).?;
    const e1 = file.nodeEntry(&pair.node1, 0).?;
    const epoch0 = file.entryEpoch(e0);
    const epoch1 = file.entryEpoch(e1);
    const fd0 = res_handle.borrow(&e0.fd);
    const fd1 = res_handle.borrow(&e1.fd);

    const intruder = try connectTcp(pair.node1.bind, pair.node1.peer_port);
    defer _ = std.os.linux.close(intruder);
    try file.sendGreet(intruder, 0, 0, config.canonical.ring_ops_exponent, pair.node1.ctrl.compensators_digest);

    const reply = try file.readReply(intruder);
    try std.testing.expectEqual(cluster_transport.Verdict.host_index_squatting, reply.verdict);
    try std.testing.expectEqual(@as(u16, 0), reply.index_idx);

    // The established link is untouched: same epoch, same descriptor, up.
    try std.testing.expectEqual(cluster_transport.LinkState.up, file.entryState(e0));
    try std.testing.expectEqual(cluster_transport.LinkState.up, file.entryState(e1));
    try std.testing.expectEqual(epoch0, file.entryEpoch(e0));
    try std.testing.expectEqual(epoch1, file.entryEpoch(e1));
    try std.testing.expectEqual(fd0, res_handle.borrow(&e0.fd));
    try std.testing.expectEqual(fd1, res_handle.borrow(&e1.fd));
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (file.volatileLoad(cluster_transport.LinkState, &e1.candidate_state) != .none) {
        if (zigring.monotonicNs() >= deadline) return error.CandidateSettleTimeout;
        file.sleepNs(200 * std.time.ns_per_us);
    }

    try pair.node0.stopSoft();
    try pair.node1.stopSoft();
}

test "stage K: a timed-out probe promotes the candidate at absolute zero" {
    // The acceptor is the higher host, so it never dials. The test itself is
    // the lower host: it dials with a raw socket, completes a greet, then lets
    // the probe for the second greet time out by never acknowledging it. That
    // is the §3.4 replacement with a dialer the test can silence.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/acceptor", .{tmp.sub_path[0..]});
    const port = try pickLoopbackPort();

    var node: file.HarnessNode = .{};
    try node.init(1, "127.0.0.2", "127.0.0.1", port, dir, .{ .keepalive_interval = config.seconds(30) });
    defer node.deinit();
    try node.start();

    // The peer gate opens only after the index thread's WAL recovery; the
    // client gate follows operational readiness independently.
    const gate_deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (!node.ctrl.acceptsPeer(0) and zigring.monotonicNs() < gate_deadline) {
        file.sleepNs(50 * std.time.ns_per_us);
    }
    try std.testing.expect(node.ctrl.acceptsPeer(0));

    const live = try connectTcp(node.bind, node.peer_port);
    defer _ = std.os.linux.close(live);
    try file.sendGreet(live, 0, 0, config.canonical.ring_ops_exponent, node.ctrl.compensators_digest);
    const first = try file.readReply(live);
    try std.testing.expectEqual(cluster_transport.Verdict.ok, first.verdict);

    const entry = try file.waitEntryUp(&node, 0, 5 * std.time.ns_per_s);
    const epoch_before = file.entryEpoch(entry);

    const candidate = try connectTcp(node.bind, node.peer_port);
    defer _ = std.os.linux.close(candidate);
    try file.sendGreet(candidate, 0, 0, config.canonical.ring_ops_exponent, node.ctrl.compensators_digest);

    // The dialer's side stops reading: `SHUT_RD` acknowledges nothing to the
    // peer and sends no FIN, so the parked candidate has no receive arm and
    // the probe on the live link goes unanswered. It must time out.
    try file.waitCandidateParked(&node, 0, 5 * std.time.ns_per_s);
    _ = std.os.linux.shutdown(live, @intCast(posix.SHUT.RD));
    const reply = try file.readReply(candidate);
    try std.testing.expectEqual(cluster_transport.Verdict.ok, reply.verdict);

    // The `ok` bytes leave before their send completion moves the link to
    // `up`; the completion is what installs it.
    const promoted = try file.waitEntryUp(&node, 0, 5 * std.time.ns_per_s);
    try std.testing.expectEqual(entry, promoted);

    // §3.4: the replacement bumps the epoch twice (the death and the up), and
    // the stream restarts at absolute zero with nothing replayed.
    try std.testing.expectEqual(cluster_transport.LinkState.up, file.entryState(entry));
    try std.testing.expect(file.entryEpoch(entry) >= epoch_before + 2);
    try std.testing.expectEqual(@as(u64, 0), file.entrySeq(entry));
    try std.testing.expectEqual(@as(u64, 0), file.volatileLoad(u64, &entry.pushed_absolute));
    try std.testing.expectEqual(@as(u64, 0), file.volatileLoad(u64, &entry.delivered));
    try std.testing.expect(file.volatileLoad(cluster_transport.LinkState, &entry.candidate_state) == .none);

    try node.stopSoft();
}

test "stage K: a dead link closes the higher side and the lower host redials at zero" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pair: ClusterPair = .{};
    try pair.init(&tmp, .{ .keepalive_interval = config.seconds(30) });
    defer pair.deinit();

    try pair.start();
    try waitBothUp(&pair, 10 * std.time.ns_per_s);

    const e0 = file.nodeEntry(&pair.node0, 1).?;
    const e1 = file.nodeEntry(&pair.node1, 0).?;
    const epoch0 = file.entryEpoch(e0);
    const epoch1 = file.entryEpoch(e1);

    // Kill the higher host's side. It closes and waits; only the lower host
    // has a retry timer, so the re-established pair is its own dial. (The
    // keepalive-miss arm of the same death is unit-tested in `src/index.zig`:
    // over loopback a one-sided shutdown is the only silent death available.)
    const higher_fd = res_handle.borrow(&e1.fd);
    try std.testing.expect(higher_fd >= 0);
    _ = std.os.linux.shutdown(higher_fd, @intCast(posix.SHUT.RD));

    try waitBothNotUp(&pair, 5 * std.time.ns_per_s);
    try waitBothUp(&pair, 10 * std.time.ns_per_s);

    const e0_again = file.nodeEntry(&pair.node0, 1).?;
    const e1_again = file.nodeEntry(&pair.node1, 0).?;
    try std.testing.expect(file.entryEpoch(e0_again) > epoch0);
    try std.testing.expect(file.entryEpoch(e1_again) > epoch1);

    // §3.4: the replacement restarts the stream at absolute zero.
    try std.testing.expectEqual(@as(u64, 0), file.entrySeq(e0_again));
    try std.testing.expectEqual(@as(u64, 0), file.volatileLoad(u64, &e0_again.pushed_absolute));
    try std.testing.expectEqual(@as(u64, 0), file.volatileLoad(u64, &e0_again.delivered));
    try std.testing.expectEqual(@as(u64, 0), file.entrySeq(e1_again));
    try std.testing.expectEqual(@as(u64, 0), file.volatileLoad(u64, &e1_again.pushed_absolute));
    try std.testing.expectEqual(@as(u64, 0), file.volatileLoad(u64, &e1_again.delivered));

    // The lower host's backoff was reset by the successful redial; the higher
    // host never held a dial arm or a retry at all.
    try std.testing.expectEqual(cluster_transport.RETRY_MIN, e0_again.retry_backoff);
    try std.testing.expect(file.volatileLoad(?u64, &e0_again.connect_task) == null);
    try std.testing.expect(file.volatileLoad(?u64, &e0_again.retry_task) == null);
    try std.testing.expect(file.volatileLoad(?u64, &e1_again.connect_task) == null);
    try std.testing.expect(file.volatileLoad(?u64, &e1_again.retry_task) == null);

    try pair.node0.stopSoft();
    try pair.node1.stopSoft();
}

test "stage K: soft teardown closes the links before the drain report" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pair: ClusterPair = .{};
    try pair.init(&tmp, .{});
    defer pair.deinit();

    try pair.start();
    try waitBothUp(&pair, 10 * std.time.ns_per_s);

    const e0 = file.nodeEntry(&pair.node0, 1).?;
    const e1 = file.nodeEntry(&pair.node1, 0).?;

    // `shutdown` counts one report per thread of the shard, so it returns only
    // because the front and the index both reported, not because of a timer.
    try std.testing.expectEqual(@as(u16, 1 + 1), pair.node0.total);

    try pair.node0.stopSoft();
    try pair.node1.stopSoft();

    // Every thread reports on its own account: the index closes every link
    // before its report (§3.7), and the front neither waits for the index nor
    // relays its stop.
    try std.testing.expectEqual(cluster_transport.LinkState.none, file.entryState(e0));
    try std.testing.expectEqual(cluster_transport.LinkState.none, file.entryState(e1));
    try std.testing.expect(!e0.fd.isHeld() and !e1.fd.isHeld());
    try std.testing.expect(file.volatileLoad(?u64, &e0.keepalive_task) == null);
    try std.testing.expect(file.volatileLoad(?u64, &e0.recv_task) == null);
    try std.testing.expect(file.volatileLoad(?u64, &e1.keepalive_task) == null);
    try std.testing.expect(file.volatileLoad(?u64, &e1.recv_task) == null);
}

test "stage K: hard teardown closes the links immediately and both shards exit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pair: ClusterPair = .{};
    try pair.init(&tmp, .{});
    defer pair.deinit();

    try pair.start();
    try waitBothUp(&pair, 10 * std.time.ns_per_s);

    const e0 = file.nodeEntry(&pair.node0, 1).?;
    const e1 = file.nodeEntry(&pair.node1, 0).?;

    // A direct hard demand on every ring of each shard: the real trigger is
    // the process' escalation, but a session-free skeleton cannot keep a soft
    // drain open, so the hard branch is driven here exactly as the escalation
    // drives it, one `MSG_RING` per ring. The front gets its own demand: it
    // does not wait for its index any more, it reports alongside it.
    const drain_started = zigring.monotonicNs();
    for ([_]*file.HarnessNode{ &pair.node0, &pair.node1 }) |node| {
        var ring_idx: u16 = 0;
        while (ring_idx < node.total) : (ring_idx += 1) {
            try node.ctrl.init_ring.ring.pushMsgRingFd(
                node.ctrl.rings[ring_idx].ring.fd,
                messages.ShutdownDemandIdx,
                messages.HardShutdownMsgResult,
                .{},
            );
        }
    }

    // One report per thread of the shard: the front and the index both count.
    try pair.node0.waitDone(10 * std.time.ns_per_s);
    try pair.node1.waitDone(10 * std.time.ns_per_s);
    // "Immediately": one pass, not the soft drain's session wait.
    try std.testing.expect(zigring.monotonicNs() - drain_started < 2 * std.time.ns_per_s);

    try std.testing.expectEqual(cluster_transport.LinkState.none, file.entryState(e0));
    try std.testing.expectEqual(cluster_transport.LinkState.none, file.entryState(e1));
    try std.testing.expect(!e0.fd.isHeld() and !e1.fd.isHeld());

    pair.node0.join();
    pair.node1.join();
}

/// Redirects stderr to an anonymous memory file while a JSON-sink logger
/// writes startup lifecycle records from worker threads.
const MainStartupCapture = struct {
    file_fd: posix.fd_t,
    saved_fd: posix.fd_t,
    active: bool = true,

    fn begin() !MainStartupCapture {
        const raw = std.os.linux.memfd_create("mpy6a-main-startup-test", 0);
        const mem_errno = std.os.linux.errno(raw);
        if (mem_errno != .SUCCESS) return posix.unexpectedErrno(mem_errno);
        const file_fd: posix.fd_t = @intCast(raw);
        errdefer _ = std.os.linux.close(file_fd);

        const saved_raw = std.os.linux.dup(2);
        const dup_errno = std.os.linux.errno(saved_raw);
        if (dup_errno != .SUCCESS) return posix.unexpectedErrno(dup_errno);
        const saved_fd: posix.fd_t = @intCast(saved_raw);
        errdefer _ = std.os.linux.close(saved_fd);

        const replaced = std.os.linux.dup2(file_fd, 2);
        const replace_errno = std.os.linux.errno(replaced);
        if (replace_errno != .SUCCESS) return posix.unexpectedErrno(replace_errno);
        return .{ .file_fd = file_fd, .saved_fd = saved_fd };
    }

    fn restore(self: *MainStartupCapture) !void {
        if (!self.active) return;
        const replaced = std.os.linux.dup2(self.saved_fd, 2);
        const errno = std.os.linux.errno(replaced);
        if (errno != .SUCCESS) return posix.unexpectedErrno(errno);
        _ = std.os.linux.close(self.saved_fd);
        self.active = false;
    }

    fn finish(self: *MainStartupCapture) ![]u8 {
        try self.restore();
        defer _ = std.os.linux.close(self.file_fd);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(std.testing.allocator);
        var buf: [4096]u8 = undefined;
        var offset: usize = 0;
        while (true) {
            const res = std.os.linux.pread(self.file_fd, &buf, buf.len, @intCast(offset));
            const errno = std.os.linux.errno(res);
            if (errno != .SUCCESS) return posix.unexpectedErrno(errno);
            if (res == 0) break;
            try out.appendSlice(std.testing.allocator, buf[0..res]);
            offset += res;
        }
        return out.toOwnedSlice(std.testing.allocator);
    }

    fn cancel(self: *MainStartupCapture) void {
        if (!self.active) return;
        _ = std.os.linux.dup2(self.saved_fd, 2);
        _ = std.os.linux.close(self.saved_fd);
        _ = std.os.linux.close(self.file_fd);
        self.active = false;
    }
};

const MainStartupCounts = struct {
    startup_recovery: usize = 0,
    self_isolate: usize = 0,
    hosts_seen: [256]bool = @splat(false),
};

fn scanMainStartupRecords(text: []const u8, want_durable: bool, want_phase: []const u8) !MainStartupCounts {
    var counts: MainStartupCounts = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0) continue;
        if (line[0] != '{' or line[line.len - 1] != '}') continue;
        const parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;
        const event = obj.get("event") orelse continue;
        if (event != .string) continue;
        if (std.mem.eql(u8, event.string, "startup_recovery")) {
            counts.startup_recovery += 1;
            try std.testing.expect(obj.get("ring_idx") != null);
            try std.testing.expect(obj.get("index_idx") != null);
            const host_id = obj.get("host_id") orelse return error.MissingHostId;
            try std.testing.expect(host_id == .integer);
            try std.testing.expect(host_id.integer >= 0 and host_id.integer < 256);
            counts.hosts_seen[@intCast(host_id.integer)] = true;
            try std.testing.expect(obj.get("state") != null);
            try std.testing.expect(obj.get("epoch") != null);
            const durable = obj.get("durable_prior_state") orelse return error.MissingDurable;
            try std.testing.expect(durable == .bool);
            try std.testing.expectEqual(want_durable, durable.bool);
            const phase = obj.get("restart_phase") orelse return error.MissingPhase;
            try std.testing.expect(phase == .string);
            try std.testing.expectEqualStrings(want_phase, phase.string);
        } else if (std.mem.eql(u8, event.string, "self_isolate")) {
            counts.self_isolate += 1;
        }
    }
    return counts;
}

test "cold start emits idle startup recovery, no isolate, and opens clients after recovery" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var pair: ClusterPair = .{};
    try pair.init(&tmp, .{});
    defer pair.deinit();

    var capture = try MainStartupCapture.begin();
    defer capture.cancel();

    try pair.start();
    try waitBothUp(&pair, 10 * std.time.ns_per_s);
    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while ((!pair.node0.ctrl.acceptsClient(0) or !pair.node1.ctrl.acceptsClient(0)) and
        zigring.monotonicNs() < deadline)
    {
        file.sleepNs(50 * std.time.ns_per_us);
    }
    try std.testing.expect(pair.node0.ctrl.acceptsPeer(0));
    try std.testing.expect(pair.node1.ctrl.acceptsPeer(0));
    try std.testing.expect(pair.node0.ctrl.acceptsClient(0));
    try std.testing.expect(pair.node1.ctrl.acceptsClient(0));

    const text = try capture.finish();
    defer std.testing.allocator.free(text);
    const counts = try scanMainStartupRecords(text, false, "idle");
    try std.testing.expectEqual(@as(usize, 2), counts.startup_recovery);
    try std.testing.expect(counts.hosts_seen[0]);
    try std.testing.expect(counts.hosts_seen[1]);
    try std.testing.expectEqual(@as(usize, 0), counts.self_isolate);

    try pair.node0.stopSoft();
    try pair.node1.stopSoft();
}

test "dev mode startup emits idle recovery and opens clients with no restart phase" {
    const testing = std.testing;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer testing.allocator.free(dir);

    var cfg: config.Config = .{
        .bind = "127.0.0.1",
        .port = 0,
        .indexes = 1,
        .index_cores = .{ .cores = &.{0} },
        .elephants = 0,
        .queue_depth = 64,
        .cross_task_slots = 64,
        .sqpoll_threads = 1,
        .ring_slots_capacity = 4096,
        .wal = .{ .shmem = .{ .shm = resources.testShmFor(dir) orelse return error.SkipZigTest, .dir = dir } },
        .snapshots = .{},
        .logging = .{
            .method = .{ .json = {} },
            .pool_capacity = 64,
            .pool_frame_size = config.bytes(1024),
        },
    };

    var ctrl: resources.Controller = undefined;
    try ctrl.init(testing.allocator, &cfg);
    defer ctrl.deinit();

    var capture = try MainStartupCapture.begin();
    defer capture.cancel();

    try ctrl.spawnThreads();

    const total: u16 = 1 + cfg.indexes + cfg.elephants;
    var reported: [max_threads]bool = @splat(false);
    try std.testing.expect(try file.waitForInitialized(&ctrl, null, total, &reported) == null);

    const deadline = zigring.monotonicNs() + 5 * std.time.ns_per_s;
    while (!ctrl.acceptsClient(0) and zigring.monotonicNs() < deadline) {
        file.sleepNs(50 * std.time.ns_per_us);
    }
    try testing.expect(ctrl.acceptsPeer(0));
    try testing.expect(ctrl.acceptsClient(0));

    const text = try capture.finish();
    defer testing.allocator.free(text);
    const counts = try scanMainStartupRecords(text, false, "idle");
    try testing.expectEqual(@as(usize, 1), counts.startup_recovery);
    try testing.expect(counts.hosts_seen[0]);
    try testing.expectEqual(@as(usize, 0), counts.self_isolate);

    try file.shutdown(&ctrl, total);
    ctrl.joinThreads();
}
