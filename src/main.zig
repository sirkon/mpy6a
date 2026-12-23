//! mpy6a shard entry point.
//!
//! The CLI is a single optional option: the path of the siggy configuration.
//! Everything else is the two-phase startup process described in
//! docs/startup-en-reworked.md: build the shared state, start every thread,
//! collect their `INITIALIZED` reports, create the server socket, broadcast
//! `START_WORK`, and then run the shutdown choreography on a signal.

const std = @import("std");
const posix = std.posix;
const dap = @import("dap");
const zigring = @import("zigring");

const config = @import("config.zig");
const resources = @import("resources.zig");
const res_handle = @import("resources_handle.zig");
const messages = @import("messages.zig");

/// Path used when `-c/--config` is not given.
const default_config_path = "mpy6a.cfg";

const cliDecl = .{
    .run = dap.Command(
        .{ .help = "Run mpy6a with the given config file." },
        .{
            .config = dap.Flag([]const u8){
                .short = "c",
                .default = dap.defaultValue([]const u8, default_config_path),
                .validation = dap.Validate.stringNotEmpty,
                .help = "Path to the configuration file.",
                .completion = .{ .fs = .{} },
            },
        },
    ),
    .config = dap.Command(
        .{
            .help = "A set of commands to show config, validate config and so on.",
        },
        .{
            .show_dev = dap.Command(
                .{
                    .name = "show-dev",
                    .help = "Print the default development configuration file into the stdout and exit.",
                },
                .{},
            ),
            .validate = dap.Command(
                .{
                    .help = "Validate config file.",
                },
                .{
                    .path = dap.Argument([]const u8){
                        .validation = dap.Validate.stringNotEmpty,
                        .help = "Path to the configuration file.",
                    },
                },
            ),
        },
    ),
    .completion = dap.Command(
        .{
            .help = "Show or install shell completion for mpy6a.",
        },
        .{
            .install = dap.Flag(bool){
                .short = "i",
                .help = "Install completion for the shell of choice instead of showing it off.",
            },
            .shell = dap.Argument(dap.Completion.ShellType){
                .help = "Shell type of choice.",
            },
        },
    ),
    .version = dap.Command(
        .{ .help = "Show current mpy6a version." },
        .{},
    ),
};

const CLI = dap.generate(
    dap.App{
        .name = "mpy6a",
        .help = "mpy6a distributed WAL.",
        .help_renderer = .{
            .highlight = .color,
        },
    },
    cliDecl,
);

/// TODO make computable by using build.zig.zon info.
const version = "mpy6a 0.0.0";

/// Prints the version and a short blessing of the build.
fn printVersion(io: std.Io) void {
    var buf: [128]u8 = undefined;
    var file_writer = std.Io.File.stdout().writer(io, &buf);
    _ = file_writer.interface.writeAll(version ++ "\n") catch {};
    _ = file_writer.interface.flush() catch {};
}

/// Prints the default configuration document to standard out.
fn printDefaultConfig(allocator: std.mem.Allocator, io: std.Io) !void {
    var manager = config.Manager().init(allocator, io, config.check_cpu_cores);
    defer manager.deinit();
    const document = try manager.default();
    defer allocator.free(document);

    var buf: [4096]u8 = undefined;
    var file_writer = std.Io.File.stdout().writer(io, &buf);
    try file_writer.interface.writeAll(document);
    try file_writer.interface.flush();
}

/// Output completion script to standard out.
fn printCompletion(io: std.Io, completion: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var file_writer = std.Io.File.stdout().writer(io, &buf);
    try file_writer.interface.writeAll(completion);
    try file_writer.interface.flush();
}

pub fn main(init: std.process.Init) !void {
    // Capture the stop signals before parsing, config loading, controller
    // initialization or any thread creation: workers inherit the blocked mask.
    // The guard lives here and has one cleanup path after `runShard` finishes
    // `ctrl.deinit()`.
    var guard = try resources.openStopGuard();
    const exit_code = runMain(init, &guard) catch |err| {
        resources.closeStopGuard(&guard);
        return err;
    };
    resources.closeStopGuard(&guard);
    if (exit_code != 0) std.process.exit(exit_code);
}

/// CLI and config handling, returning the process exit code so `main` can
/// restore the signal mask on every early exit.
fn runMain(init: std.process.Init, guard: *const resources.StopGuard) !u8 {
    const allocator = init.gpa;
    const io = init.io;

    const arena = init.arena.allocator();

    const argv = try init.minimal.args.toSlice(arena);
    const args = argv[1..];

    var diag: dap.Diag = .{};
    defer diag.deinit(arena);

    var cli = try CLI.parse(arena, init, null, args, &diag);
    defer CLI.deinit(&cli, arena);
    var config_path: []const u8 = undefined;
    if (CLI.command(cli)) |cmd| switch (cmd) {
        .run => |c| {
            config_path = c.config;
        },
        .config => |c| {
            if (CLI.command(c)) |scmd| switch (scmd) {
                .show_dev => {
                    try printDefaultConfig(allocator, init.io);
                    return 0;
                },
                .validate => |v| {
                    var manager = config.Manager().init(allocator, io, config.check_cpu_cores);
                    defer manager.deinit();
                    _ = manager.fromFile(v.path) catch |err| {
                        std.debug.print("invalid config file {s}: {s}\n", .{ v.path, @errorName(err) });
                        return 2;
                    };
                    var buf: [256]u8 = undefined;
                    var file_writer = std.Io.File.stdout().writer(io, &buf);
                    try file_writer.interface.print("config {s} is valid\n", .{v.path});
                    try file_writer.interface.flush();
                    return 0;
                },
            };

            try CLI.usage(c);
            std.debug.print("\x1b[1;91mno config subcommand specified\x1b[0m\n", .{});
            return 1;
        },
        .completion => |c| {
            const shell_type: dap.Completion.Shell = switch (c.shell.view) {
                .bash => .bash,
                .zsh => .zsh,
                .fish => .fish,
            };
            const completion = CLI.completion(arena, "mpy6a", shell_type, &CLI.default_locale);

            if (c.install) {
                try completion.install(io, init.minimal.environ);
                return 0;
            }

            try completion.show(io);
            return 0;
        },
        .version => {
            printVersion(init.io);
            return 0;
        },
    } else {
        std.debug.print("\x1b[1;91mno command specified\x1b[0m\n", .{});
        try CLI.usage(cli);
        return 1;
    }

    // The CPU count comes from here, not from the config: the startup runner
    // owns the host query and hands the bound down to the parser.
    const cpu_cores = std.Thread.getCpuCount() catch {
        std.debug.print("could not determine the host CPU count\n", .{});
        return 2;
    };

    var cfg_manager = config.Manager().init(allocator, io, @intCast(cpu_cores));
    defer cfg_manager.deinit();
    const cfg = cfg_manager.fromFile(config_path) catch |err| {
        std.debug.print("failed to load config file {s}: {s}\n", .{ config_path, @errorName(err) });
        return 2;
    };

    std.debug.print(
        "bind {s}:{d}, indexes {d}, elephants {d}, host_index {d}\n",
        .{ cfg.bind, cfg.port, cfg.indexes, cfg.elephants, cfg.host_index },
    );

    runShard(allocator, &cfg, guard) catch |err| {
        std.debug.print("shard failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

/// Runs one shard instance to completion: phase A, launch, signal wait, phase
/// B shutdown. Returns only once every working thread has been joined.
pub fn runShard(
    allocator: std.mem.Allocator,
    cfg: *const config.Config,
    guard: *const resources.StopGuard,
) !void {
    var ctrl: resources.Controller = undefined;
    try ctrl.init(allocator, cfg);
    defer ctrl.deinit();

    const total: u16 = 1 + cfg.indexes + cfg.elephants;

    // A partial spawn failure can leave live workers behind; do not let a
    // `try` unwind into `ctrl.deinit()` while they are alive.
    ctrl.spawnThreads() catch |err| {
        std.debug.print("startup failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };

    var reported: [max_threads]bool = @splat(false);

    const initial_cause = waitForInitialized(&ctrl, guard, total, &reported) catch |err| {
        // The doc makes a startup timeout fatal: there is no graceful
        // degradation, and tearing the shared state down under live workers
        // would be worse than exiting.
        std.debug.print("startup failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };

    var listen_sock: res_handle.SocketHandle = .{};
    defer ctrl.closeSocket(&listen_sock);
    var peer_sock: res_handle.SocketHandle = .{};
    defer ctrl.closeSocket(&peer_sock);

    var stopped: [max_threads]bool = @splat(false);

    // After `spawnThreads`, no error may unwind into `ctrl.deinit()` with live
    // threads. Every failure in launch/wait/shutdown goes through one cleanup
    // path: best-effort hard broadcast, bounded wait for every report, join.
    runShardLive(&ctrl, cfg, guard, total, initial_cause, &listen_sock, &peer_sock, &stopped) catch |err| {
        std.debug.print("shutdown failed: {s}\n", .{@errorName(err)});
        cleanupAfterFailure(&ctrl, total, &stopped);
        return err;
    };

    // Every worker has reported done, so joining cannot block.
    ctrl.joinThreads();
}

/// The post-spawn part of `runShard`: launch, wait for the stop cause, then the
/// shutdown choreography. Errors are returned to `runShard`, which owns the
/// single cleanup path while workers are alive.
fn runShardLive(
    ctrl: *resources.Controller,
    cfg: *const config.Config,
    guard: *const resources.StopGuard,
    total: u16,
    initial_cause: ?resources.StopCause,
    listen_sock: *res_handle.SocketHandle,
    peer_sock: *res_handle.SocketHandle,
    stopped: *[max_threads]bool,
) !void {
    if (initial_cause == null) {
        listen_sock.* = try ctrl.createServerSocket();

        // The peer listener exists exactly when the replication group spans
        // more than one host. Its descriptor travels to the fronts through a
        // slot, and it is closed only after every front has stopped, so no arm
        // outlives the listener.
        if (cfg.cluster != null) peer_sock.* = try ctrl.createPeerServerSocket();

        if (cfg.cluster != null) try postPeerListener(ctrl, total, ctrl.borrowSocket(peer_sock));

        try broadcastStartWork(ctrl, total, ctrl.borrowSocket(listen_sock));
    }

    // The process thread now waits for a stop cause: a stop signal or a
    // `ProcessStopRequestIdx` from an elephant's runtime fatality. A signal
    // observed during phase A already supplied the cause and skipped launch.
    const cause = initial_cause orelse try ctrl.awaitStopCause(guard, &ctrl.init_ring);
    switch (cause) {
        .signal => |signo| std.debug.print("stop requested by signal {d}\n", .{signo}),
        .process_stop => |ring_idx| std.debug.print(
            "stop requested by {s}#{d}\n",
            .{ ctrl.roleOf(ring_idx).name(), ring_idx },
        ),
    }

    try shutdownForCause(ctrl, total, cause, .{
        .guard = guard,
        .stopped = stopped,
    });
}

/// Turns a stop cause into the shutdown choreography: a fatal elephant
/// `ProcessStopRequestIdx` skips the soft window and starts hard immediately.
pub fn shutdownForCause(
    ctrl: *resources.Controller,
    total: u16,
    cause: resources.StopCause,
    opts: ShutdownOptions,
) !void {
    var effective = opts;
    effective.start_hard = std.meta.activeTag(cause) == .process_stop;
    return shutdownWith(ctrl, total, effective);
}

/// The single cleanup path for a failure after workers are live: best-effort
/// hard broadcast to every ring that has not reported, a bounded wait for the
/// remaining `ShutdownDoneIdx` reports, then join. If reports do not arrive in
/// time the process leaves through the fatal timeout path without touching
/// `ctrl.deinit()` or the signal mask.
fn cleanupAfterFailure(
    ctrl: *resources.Controller,
    total: u16,
    stopped: *[max_threads]bool,
) void {
    broadcastDemandBestEffort(ctrl, total, stopped, messages.HardShutdownMsgResult);
    if (!waitForShutdownDoneBounded(ctrl, total, stopped)) {
        fatalShutdownTimeout(ctrl, total, stopped);
    }
    ctrl.joinThreads();
}

/// Best-effort hard demand broadcast used by the failure cleanup path. Push
/// failures are ignored for the other rings; the bounded report wait still
/// decides whether joining is safe.
fn broadcastDemandBestEffort(
    ctrl: *resources.Controller,
    total: u16,
    stopped: *const [max_threads]bool,
    res: u32,
) void {
    const sender = RingSender{ .ring = &ctrl.init_ring.ring };
    var ring_idx: u16 = 0;
    while (ring_idx < total) : (ring_idx += 1) {
        if (!demandAddressed(res, stopped, ring_idx)) continue;
        pushMsgRingRetry(
            sender,
            ctrl.rings[ring_idx].ring.fd,
            messages.ShutdownDemandIdx,
            res,
        ) catch {};
    }
}

/// Waits at most one shutdown window for all remaining reports. Only the init
/// ring is polled; a hung worker's own ring or log sink is never touched.
fn waitForShutdownDoneBounded(
    ctrl: *resources.Controller,
    total: u16,
    stopped: *[max_threads]bool,
) bool {
    var done: u16 = 0;
    for (stopped[0..total]) |reported| {
        if (reported) done += 1;
    }
    if (done >= total) return true;

    const window_ticks = tickCount(@intCast(ctrl.cfg.shutdown_timeout.value()));
    const deadline = zigring.monotonicNs() + @as(u64, window_ticks) * tick_ns;

    while (done < total) {
        const now = zigring.monotonicNs();
        if (now >= deadline) return false;
        const remaining_ns = deadline - now;
        const remaining_ms: i32 = @intCast(@min(
            @as(u64, std.math.maxInt(i32)),
            @max(@as(u64, 1), @divTrunc(remaining_ns, std.time.ns_per_ms)),
        ));

        var fds = [1]posix.pollfd{.{
            .fd = ctrl.init_ring.ring.fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const ready = posix.poll(&fds, remaining_ms) catch return false;
        if (ready == 0) continue;
        if (fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL) != 0) return false;
        if (fds[0].revents & posix.POLL.IN == 0) continue;

        while (ctrl.init_ring.ring.popCQE()) |cqe| {
            if (cqe.taskIdx() != messages.ShutdownDoneIdx) continue;
            if (cqe.res < 0 or cqe.res > std.math.maxInt(u16)) continue;
            const sender_ring_idx: u16 = @intCast(cqe.res);
            if (!markStopped(stopped, total, sender_ring_idx)) continue;
            done += 1;
            if (done >= total) return true;
        }
    }
    return true;
}

/// Upper bound for the number of working threads in one process, shared with
/// `config.validate`.
const max_threads = config.max_threads;

/// Blocks on the init ring until every worker reports `INITIALIZED`. A timeout
/// applies; on expiry the roles that did not report are named and the process
/// exits fatally.
///
/// When `guard` is present the stop descriptor is polled alongside the init
/// ring. A stop cause observed during phase A is remembered, but the wait still
/// collects every remaining `INITIALIZED` report (up to `init_timeout`) before
/// returning it: sending `MSG_RING` into an uninitialized ring is unsafe. A
/// non-null return tells `runShard` to skip launch and go directly to shutdown.
pub fn waitForInitialized(
    ctrl: *resources.Controller,
    guard: ?*const resources.StopGuard,
    total: u16,
    reported: *[max_threads]bool,
) !?resources.StopCause {
    ctrl.init_deadline_spec = initDeadlineSpec(@intCast(ctrl.cfg.init_timeout.value()));
    try pushTickerRetry(&ctrl.init_ring.ring, messages.InitTimeoutIdx, &ctrl.init_deadline_spec, 1);

    var stop_cause: ?resources.StopCause = null;
    var seen: u16 = 0;
    while (seen < total) {
        const ready = try pollInitFds(ctrl, guard);
        if (ready.signal_ready) try noteStopSignal(guard, &stop_cause);

        if (!ready.ring_ready) continue;
        while (ctrl.init_ring.ring.popCQE()) |cqe| {
            const task_idx = cqe.taskIdx();

            if (task_idx == messages.InitTimeoutIdx) {
                reportMissing(ctrl, total, reported);
                return error.InitTimeout;
            }
            if (task_idx == messages.InitializedIdx) {
                // `res` is the sender's ring index, its slot in every shared array.
                if (!validRingIdx(cqe.res, total)) continue;
                const ring_idx: u16 = @intCast(cqe.res);
                if (reported[ring_idx]) continue;
                reported[ring_idx] = true;
                seen += 1;
                if (seen >= total) break;
                continue;
            }
            if (task_idx == messages.ProcessStopRequestIdx) {
                if (!validRingIdx(cqe.res, total)) {
                    std.debug.print("process-stop request has an invalid sender: {d}\n", .{cqe.res});
                } else if (stop_cause == null) {
                    stop_cause = .{ .process_stop = @intCast(cqe.res) };
                }
                continue;
            }
        }
    }

    // Every ring reported before the deadline, so disarm the ticker: leaving
    // it armed would fire later on the idle init ring and surface to
    // `awaitStopCause` as a foreign completion.
    const cancel_idx = try ctrl.init_ring.slots.add(.{ .timeout = .{} });
    defer ctrl.init_ring.slots.del(cancel_idx);
    try pushCancelRetry(&ctrl.init_ring.ring, cancel_idx, messages.InitTimeoutIdx);

    var cancel_done = false;
    var deadline_done = false;
    while (!cancel_done or !deadline_done) {
        const ready = try pollInitFds(ctrl, guard);
        if (ready.signal_ready) try noteStopSignal(guard, &stop_cause);
        if (!ready.ring_ready) continue;

        while (ctrl.init_ring.ring.popCQE()) |cqe| {
            const task_idx = cqe.taskIdx();
            if (task_idx == cancel_idx) {
                cancel_done = true;
            } else if (task_idx == messages.InitTimeoutIdx) {
                // A canceled ticker still delivers its final completion, even when
                // the cancel races its expiry.
                deadline_done = true;
            } else if (task_idx == messages.ProcessStopRequestIdx) {
                if (validRingIdx(cqe.res, total) and stop_cause == null) {
                    stop_cause = .{ .process_stop = @intCast(cqe.res) };
                }
            }
            if (cancel_done and deadline_done) break;
        }
    }

    return stop_cause;
}

const InitPoll = struct {
    signal_ready: bool,
    ring_ready: bool,
};

/// Parks on the init ring and, when present, the stop descriptor.
fn pollInitFds(
    ctrl: *resources.Controller,
    guard: ?*const resources.StopGuard,
) !InitPoll {
    var fds = [2]posix.pollfd{
        .{ .fd = ctrl.init_ring.ring.fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = -1, .events = 0, .revents = 0 },
    };
    var nfds: usize = 1;
    if (guard) |g| {
        fds[1] = .{
            .fd = res_handle.borrow(&g.signal_fd),
            .events = posix.POLL.IN,
            .revents = 0,
        };
        nfds = 2;
    }

    const broken = posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL;
    while (true) {
        _ = try posix.poll(fds[0..nfds], -1);
        if (fds[0].revents & broken != 0) return error.InitRingClosed;
        if (nfds == 2 and fds[1].revents & broken != 0) return error.SignalFdClosed;

        const ring_ready = fds[0].revents & posix.POLL.IN != 0;
        const signal_ready = nfds == 2 and fds[1].revents & posix.POLL.IN != 0;
        if (!ring_ready and !signal_ready) {
            fds[0].revents = 0;
            if (nfds == 2) fds[1].revents = 0;
            continue;
        }
        return .{ .signal_ready = signal_ready, .ring_ready = ring_ready };
    }
}

/// Drains a pending stop signal into `cause`, keeping the first remembered
/// cause when one is already set.
fn noteStopSignal(guard: ?*const resources.StopGuard, cause: *?resources.StopCause) !void {
    const g = guard orelse return;
    if (try resources.drainStopSignals(g)) |signo| {
        if (cause.* == null) cause.* = .{ .signal = signo };
    }
}

fn reportMissing(ctrl: *resources.Controller, total: u16, reported: *const [max_threads]bool) void {
    std.debug.print("startup timed out; missing reports:", .{});
    var ring_idx: u16 = 0;
    while (ring_idx < total) : (ring_idx += 1) {
        if (reported[ring_idx]) continue;
        std.debug.print(" {s}#{d}", .{ ctrl.roleOf(ring_idx).name(), ring_idx });
    }
    std.debug.print("\n", .{});
}

/// A push surface over the init ring, kept as a small value so the broadcast
/// loops can be driven by a fake sender in the `RingFull` retry tests.
const RingSender = struct {
    ring: *zigring.Ring,

    fn push(self: RingSender, target_fd: posix.fd_t, task_idx: u64, res: u32) !void {
        try self.ring.pushMsgRingFd(target_fd, task_idx, res, .{});
    }
};

/// Sends one `MSG_RING` through `sender`, spinning on a full SQ like
/// `postPeerListener`. Any other error (including `Unexpected`) is propagated
/// to the caller's cleanup path instead of being swallowed.
fn pushMsgRingRetry(
    sender: anytype,
    target_fd: posix.fd_t,
    task_idx: u64,
    res: u32,
) !void {
    while (true) {
        sender.push(target_fd, task_idx, res) catch |err| {
            if (err == error.RingFull) {
                std.atomic.spinLoopHint();
                continue;
            }
            return err;
        };
        return;
    }
}

/// Arms a ticker with the same `RingFull` spin-retry the process thread uses
/// for its messages.
fn pushTickerRetry(
    ring: *zigring.Ring,
    task_idx: u64,
    spec: *const std.os.linux.kernel_timespec,
    ticks: u32,
) !void {
    while (true) {
        ring.pushTicker(task_idx, spec, ticks, .{}) catch |err| {
            if (err == error.RingFull) {
                std.atomic.spinLoopHint();
                continue;
            }
            return err;
        };
        return;
    }
}

/// Pushes a cancel with the same spin-retry.
fn pushCancelRetry(ring: *zigring.Ring, task_idx: u64, target_task_idx: u64) !void {
    while (true) {
        ring.pushCancel(task_idx, target_task_idx, .{}) catch |err| {
            if (err == error.RingFull) {
                std.atomic.spinLoopHint();
                continue;
            }
            return err;
        };
        return;
    }
}

/// Hands the shared peer listener to every front through the cross-task pool.
///
/// This runs before `broadcastStartWork`, and both messages are pushed from the
/// init ring into the same front ring, so io_uring's per-source ordering is what
/// lets the front arm its peer accept on the descriptor it just stored.
fn postPeerListener(ctrl: *resources.Controller, total: u16, peer_fd: posix.fd_t) !void {
    var ring_idx: u16 = 0;
    while (ring_idx < total) : (ring_idx += 1) {
        if (std.meta.activeTag(ctrl.roleOf(ring_idx)) != .front) continue;

        const slot_idx = try ctrl.cross_slots.acquire();
        ctrl.cross_slots.at(slot_idx).* = .{ .PeerServerSocket = .{ .fd = peer_fd } };

        // The front's ring is live: a full SQ is the spin-retry the house rule
        // reserves for the process thread.
        try pushMsgRingRetry(
            RingSender{ .ring = &ctrl.init_ring.ring },
            ctrl.rings[ring_idx].ring.fd,
            messages.CrossTaskMessageIdx,
            slot_idx,
        );
    }
}

/// Sends `START_WORK(socket_fd)` into every worker ring. The main ring has
/// already observed one `INITIALIZED` per worker, and io_uring preserves the
/// order inside each ring, so this single message is a safe launch barrier.
fn broadcastStartWork(ctrl: *resources.Controller, total: u16, listen_fd: posix.fd_t) !void {
    return broadcastStartWorkWith(ctrl, total, listen_fd, RingSender{ .ring = &ctrl.init_ring.ring });
}

/// Testable `broadcastStartWork` core: every push goes through `sender` so the
/// `RingFull` spin-retry can be exercised without racing the kernel SQPOLL.
pub fn broadcastStartWorkWith(
    ctrl: *resources.Controller,
    total: u16,
    listen_fd: posix.fd_t,
    sender: anytype,
) !void {
    var ring_idx: u16 = 0;
    while (ring_idx < total) : (ring_idx += 1) {
        try pushMsgRingRetry(
            sender,
            ctrl.rings[ring_idx].ring.fd,
            messages.StartWorkIdx,
            // The socket fd travels in `res`.
            @intCast(listen_fd),
        );
    }
}

/// Whether a completion's `res` names a ring of this shard: negative values
/// and indices outside `total` are rejected before any cast or lookup.
fn validRingIdx(res: i32, total: u16) bool {
    return res >= 0 and @as(u32, @intCast(res)) < @as(u32, total);
}

/// Marks one `ShutdownDoneIdx` report. Returns `false` when the report names a
/// ring outside the shard or one that already reported, so a duplicate never
/// counts towards `expected` twice.
pub fn markStopped(stopped: *[max_threads]bool, total: u16, sender_ring_idx: u16) bool {
    if (sender_ring_idx >= total or stopped[sender_ring_idx]) return false;
    stopped[sender_ring_idx] = true;
    return true;
}

/// How often the process polices the shutdown windows.
const tick_ns: u64 = 500 * std.time.ns_per_ms;

/// Number of timer ticks for a timeout, with a floor of one so a timeout
/// shorter than (or equal to) one tick still fires once instead of panicking
/// on a zero/divisible-only deadline.
pub fn tickCount(timeout_ns: u64) u32 {
    return @intCast(@max(@as(u64, 1), @divTrunc(timeout_ns, tick_ns)));
}

/// Builds the one-shot init deadline from nanoseconds without assuming the
/// value is a whole number of seconds; the result is always non-zero.
pub fn initDeadlineSpec(timeout_ns: u64) std.os.linux.kernel_timespec {
    const ns: u64 = @max(@as(u64, 1), timeout_ns);
    return .{
        .sec = @intCast(@divTrunc(ns, std.time.ns_per_s)),
        .nsec = @intCast(@rem(ns, std.time.ns_per_s)),
    };
}

/// The process-side escalation clock: one soft window, one hard broadcast, a
/// second window, then a timeout.
pub const Escalation = struct {
    pub const Step = enum { wait, broadcast_hard, timeout };

    ticks: u32 = 0,
    escalated: bool = false,

    /// Counts one tick and says what the shutdown loop does with it. The
    /// counter restarts after the hard broadcast, so both windows are measured
    /// in the same ticks.
    pub fn onTick(self: *Escalation, window_ticks: u32) Step {
        self.ticks += 1;
        if (self.ticks < window_ticks) return .wait;
        self.ticks = 0;
        if (self.escalated) return .timeout;
        self.escalated = true;
        return .broadcast_hard;
    }

    /// A repeated stop signal closes the soft window immediately: the hard
    /// broadcast goes out now and the second window starts fresh.
    pub fn escalateNow(self: *Escalation) void {
        self.ticks = 0;
        self.escalated = true;
    }
};

/// Whether a demand of this kind is addressed to `ring_idx`. The soft demand
/// reaches every ring, reported or not; the hard one skips the rings that
/// already reported, so a stopped worker is never woken again.
pub fn demandAddressed(res: u32, stopped: *const [max_threads]bool, ring_idx: u16) bool {
    return res == messages.SoftShutdownMsgResult or !stopped[ring_idx];
}

/// Sends one kind of demand into every addressed ring.
fn broadcastDemand(ctrl: *resources.Controller, total: u16, stopped: *const [max_threads]bool, res: u32) !void {
    return broadcastDemandWith(ctrl, total, stopped, res, RingSender{ .ring = &ctrl.init_ring.ring });
}

/// Testable `broadcastDemand` core.
pub fn broadcastDemandWith(
    ctrl: *resources.Controller,
    total: u16,
    stopped: *const [max_threads]bool,
    res: u32,
    sender: anytype,
) !void {
    var ring_idx: u16 = 0;
    while (ring_idx < total) : (ring_idx += 1) {
        if (!demandAddressed(res, stopped, ring_idx)) continue;
        try pushMsgRingRetry(
            sender,
            ctrl.rings[ring_idx].ring.fd,
            messages.ShutdownDemandIdx,
            res,
        );
    }
}

/// Options for the shutdown choreography. `guard` enables repeated-signal
/// escalation during the soft window; `start_hard` skips the soft window (a
/// fatal `ProcessStopRequestIdx`); `stopped` receives the report bitmap so the
/// caller's failure cleanup can address only rings that have not reported.
pub const ShutdownOptions = struct {
    guard: ?*const resources.StopGuard = null,
    start_hard: bool = false,
    stopped: ?*[max_threads]bool = null,
};

/// Arms the 500 ms shutdown window ticker.
fn armShutdownTicker(ctrl: *resources.Controller) !void {
    ctrl.shutdown_tick_spec = .{ .sec = 0, .nsec = tick_ns };
    try pushTickerRetry(&ctrl.init_ring.ring, messages.ShutdownTickIdx, &ctrl.shutdown_tick_spec, 0);
}

/// Disarms the shutdown ticker on a successful shutdown: pushes a cancel
/// through a cancel slot, waits for both the cancel's own completion and the
/// ticker's final (non-`hasMore`) completion, then drains any residual
/// `ShutdownTickIdx` completions so a reused init ring stays clean.
fn disarmShutdownTicker(ctrl: *resources.Controller, ticker_final_seen: bool) !void {
    const cancel_idx = try ctrl.init_ring.slots.add(.{ .timeout = .{} });
    defer ctrl.init_ring.slots.del(cancel_idx);

    try pushCancelRetry(&ctrl.init_ring.ring, cancel_idx, messages.ShutdownTickIdx);

    var cancel_done = false;
    var ticker_done = ticker_final_seen;
    while (!cancel_done or !ticker_done) {
        const cqe = waitOne(&ctrl.init_ring.ring);
        const task_idx = cqe.taskIdx();
        if (task_idx == cancel_idx) {
            cancel_done = true;
        } else if (task_idx == messages.ShutdownTickIdx) {
            // A canceled multishot ticker still delivers its final completion;
            // only the CQE without `hasMore` is that final one.
            if (!cqe.hasMore()) ticker_done = true;
        }
    }

    // Drain completions already queued before the cancel (earlier ticks,
    // duplicate reports) so the next owner of the init ring sees none of them.
    while (ctrl.init_ring.ring.popCQE()) |_| {}
}

/// The process-side shutdown: one soft window, one hard broadcast to the rings
/// that have not reported, a second window, then the fatal timeout path. Every
/// thread of the shard reports to the init ring on its own account, indexes
/// included.
pub fn shutdown(ctrl: *resources.Controller, total: u16) !void {
    return shutdownWith(ctrl, total, .{});
}

pub fn shutdownWith(
    ctrl: *resources.Controller,
    total: u16,
    opts: ShutdownOptions,
) !void {
    // Every worker gets the demand, indexes included: an index stops on its own
    // schedule instead of waiting for its front to relay the signal. Both kinds
    // travel as the demand's `res`.
    var stopped: [max_threads]bool = @splat(false);
    if (opts.stopped) |out| out.* = stopped;

    // Every thread of the shard reports to this ring, indexes included; the
    // front has nothing left to relay.
    const expected: u16 = total;
    const window_ticks: u32 = tickCount(@intCast(ctrl.cfg.shutdown_timeout.value()));

    var escalation: Escalation = .{};
    var ticker_armed = false;
    var ticker_final_seen = false;
    errdefer if (ticker_armed) disarmShutdownTicker(ctrl, ticker_final_seen) catch {};

    if (opts.start_hard) {
        // A fatal `ProcessStopRequestIdx` skips the soft window entirely and
        // reaches every ring immediately; the escalation clock starts in the
        // hard window so the remaining window is still bounded.
        try armShutdownTicker(ctrl);
        ticker_armed = true;
        escalation.escalateNow();
        try broadcastDemand(ctrl, total, &stopped, messages.HardShutdownMsgResult);
    } else {
        try broadcastDemand(ctrl, total, &stopped, messages.SoftShutdownMsgResult);
        // Deadline ticker: one tick every 500 ms, policed from the moment the
        // demand was broadcast.
        try armShutdownTicker(ctrl);
        ticker_armed = true;
    }

    var done: u16 = 0;
    while (done < expected) {
        const ready = try pollInitFds(ctrl, opts.guard);
        var repeated_signal: ?u32 = null;
        var fatal_process_stop = false;
        if (ready.signal_ready) {
            if (opts.guard) |g| repeated_signal = try resources.drainStopSignals(g);
        }

        if (ready.ring_ready) {
            while (ctrl.init_ring.ring.popCQE()) |cqe| {
                const task_idx = cqe.taskIdx();
                if (task_idx == messages.ShutdownDoneIdx) {
                    if (cqe.res < 0 or cqe.res > std.math.maxInt(u16)) continue;
                    // `res` is the sender's ring index, its slot in every
                    // shared array. A repeated report names an already marked
                    // slot, so it never moves the count a second time.
                    const sender_ring_idx: u16 = @intCast(cqe.res);
                    if (!markStopped(&stopped, total, sender_ring_idx)) continue;
                    if (opts.stopped) |out| out.* = stopped;
                    done += 1;
                    if (done >= expected) break;
                    continue;
                }
                if (task_idx == messages.ShutdownTickIdx) {
                    if (!cqe.hasMore()) ticker_final_seen = true;
                    switch (escalation.onTick(window_ticks)) {
                        .wait => {},
                        .broadcast_hard => try broadcastDemand(ctrl, total, &stopped, messages.HardShutdownMsgResult),
                        .timeout => fatalShutdownTimeout(ctrl, total, &stopped),
                    }
                    continue;
                }
                if (task_idx == messages.ProcessStopRequestIdx) {
                    if (!validRingIdx(cqe.res, total)) {
                        std.debug.print("process-stop request has an invalid sender: {d}\n", .{cqe.res});
                    } else if (!fatal_process_stop) {
                        fatal_process_stop = true;
                        const ring_idx: u16 = @intCast(cqe.res);
                        std.debug.print(
                            "stop requested by {s}#{d}\n",
                            .{ ctrl.roleOf(ring_idx).name(), ring_idx },
                        );
                    }
                }
            }
        }

        if (done >= expected) break;

        // A repeated SIGINT/SIGTERM or a fatal `ProcessStopRequestIdx` from an
        // elephant closes the soft window immediately and broadcasts the hard
        // demand to every ring that has not reported.
        if ((repeated_signal != null or fatal_process_stop) and !escalation.escalated) {
            escalation.escalateNow();
            try broadcastDemand(ctrl, total, &stopped, messages.HardShutdownMsgResult);
        }
    }

    // Disarm before returning so the reused init ring has no stale ticker
    // completions and a mask restoration cannot kill the finishing process.
    ticker_armed = false;
    try disarmShutdownTicker(ctrl, ticker_final_seen);
    if (opts.guard) |g| _ = try resources.drainStopSignals(g);
}

/// Fills `buf` with the rings that have not reported, in ring order.
pub fn missingRings(total: u16, stopped: *const [max_threads]bool, buf: []u16) []u16 {
    var len: usize = 0;
    var ring_idx: u16 = 0;
    while (ring_idx < total and len < buf.len) : (ring_idx += 1) {
        if (stopped[ring_idx]) continue;
        buf[len] = ring_idx;
        len += 1;
    }
    return buf[0..len];
}

fn reportNotStopped(ctrl: *resources.Controller, total: u16, stopped: *const [max_threads]bool) void {
    var buf: [max_threads]u16 = undefined;
    std.debug.print("shutdown timed out; still running:", .{});
    for (missingRings(total, stopped, &buf)) |ring_idx| {
        std.debug.print(" {s}#{d}", .{ ctrl.roleOf(ring_idx).name(), ring_idx });
    }
    std.debug.print("\n", .{});
}

/// The fatal timeout path: both shutdown windows expired and at least one
/// worker is genuinely hung. Print the missing rings synchronously to stderr,
/// flush only process-local diagnostics (there is no buffered process log to
/// pump; a hung worker's ring and file log sink are deliberately not polled),
/// then exit 1 without `ctrl.deinit()` or restoring the signal mask.
fn fatalShutdownTimeout(
    ctrl: *resources.Controller,
    total: u16,
    stopped: *const [max_threads]bool,
) noreturn {
    reportNotStopped(ctrl, total, stopped);
    std.process.exit(1);
}

/// Blocks until the ring yields one completion.
fn waitOne(ring: *zigring.Ring) zigring.CQE {
    while (true) {
        if (ring.popCQE()) |cqe| return cqe;
        ring.park();
    }
}

const state = @import("state.zig");
const cluster_transport = @import("cluster_transport.zig");

pub const StopFixture = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,

    pub fn init(self: *StopFixture) !void {
        self.cfg = .{
            .indexes = 1,
            .elephants = 1,
            .queue_depth = 64,
            .cross_task_slots = 8,
            .sqpoll_threads = 1,
            .ring_slots_capacity = 4096,
            .wal = .{ .shmem = .{ .shm = "shm", .dir = "wal" } },
            .logging = .{
                .method = .{ .json = {} },
                .pool_capacity = 64,
                .pool_frame_size = config.bytes(1024),
            },
        };
        try self.ctrl.init(std.testing.allocator, &self.cfg);
    }

    pub fn deinit(self: *StopFixture) void {
        self.ctrl.deinit();
    }
};

// ============================================================================
// Stage K: the end-to-end transport harness and its scenarios
// ============================================================================
//
// Two independent controllers run in one process, each a full shard with one
// front, one index, its own ring set, WAL directory, client listener and peer
// listener. The harness performs the same startup choreography `runShard`
// does, minus the signal park: phase A, the barrier, both listeners, the peer
// listener hand-over, `START_WORK`, then either a demand-driven shutdown or a
// direct hard drain. The link tables are read through volatile loads because
// the scenarios observe them from the test thread while the shard threads
// write them; that is exactly the "waits on the in-process link tables" shape
// §K1 names.

pub const ClusterOptions = struct {
    keepalive_interval: config.Seconds = config.seconds(5),
    pulse_timeout: config.Seconds = config.seconds(1),
    handshake_timeout: config.Seconds = config.seconds(5),
    init_timeout: config.Seconds = config.seconds(10),
    shutdown_timeout: config.Seconds = config.seconds(5),
};

pub fn sleepNs(ns: u64) void {
    const spec = std.os.linux.timespec{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    _ = std.os.linux.nanosleep(&spec, null);
}

/// One controller of the harness: a complete shard with its own threads and
/// listeners. `peer_port` is the group's single peer port (§6): the two shards
/// share it and are separated by their loopback addresses, because the config
/// has one `peer_port` for the whole replication group.
pub const HarnessNode = struct {
    cfg: config.Config = undefined,
    ctrl: resources.Controller = undefined,
    peers: [2][]const u8 = .{ "", "" },
    bind: []const u8 = "127.0.0.1",
    dir: []u8 = &.{},
    inited: bool = false,
    started: bool = false,
    stopped: bool = false,
    listen_sock: res_handle.SocketHandle = .{},
    peer_sock: res_handle.SocketHandle = .{},
    total: u16 = 2,
    peer_port: u16 = 0,

    pub fn init(
        self: *HarnessNode,
        own: u16,
        bind: []const u8,
        peer_addr: []const u8,
        peer_port: u16,
        dir: []u8,
        opts: ClusterOptions,
    ) !void {
        self.dir = dir;
        self.peer_port = peer_port;
        self.bind = bind;
        self.peers[own] = "";
        self.peers[1 - own] = peer_addr;
        self.cfg = .{
            .bind = bind,
            // The client endpoint is unused by these tests; the kernel hands
            // out an ephemeral port so two controllers cannot collide.
            .port = 0,
            .indexes = 1,
            .index_cores = .{ .cores = &.{0} },
            .elephants = 0,
            .host_index = own,
            .queue_depth = 64,
            .init_timeout = opts.init_timeout,
            .shutdown_timeout = opts.shutdown_timeout,
            .cross_task_slots = 64,
            .sqpoll_threads = 1,
            .ring_slots_capacity = 4096,
            .wal = .{ .shmem = .{ .shm = resources.testShmFor(dir) orelse return error.SkipZigTest, .dir = dir, .hosts = 2 } },
            .snapshots = .{},
            .cluster = .{
                .peer_port = peer_port,
                .peers = self.peers[0..],
                .handshake_timeout = opts.handshake_timeout,
                .pulse_timeout = opts.pulse_timeout,
                .keepalive_interval = opts.keepalive_interval,
            },
            .logging = .{
                .method = .{ .json = {} },
                .pool_capacity = 64,
                .pool_frame_size = config.bytes(1024),
            },
        };
        try self.ctrl.init(std.testing.allocator, &self.cfg);
        self.inited = true;
    }

    /// The `runShard` startup, minus the signal park: threads, the barrier,
    /// both listeners, the peer hand-over before `START_WORK`.
    pub fn start(self: *HarnessNode) !void {
        try self.ctrl.spawnThreads();
        self.started = true;

        var reported: [max_threads]bool = @splat(false);
        _ = try waitForInitialized(&self.ctrl, null, self.total, &reported);

        self.listen_sock = try self.ctrl.createServerSocket();
        self.peer_sock = try self.ctrl.createPeerServerSocket();
        try postPeerListener(&self.ctrl, self.total, self.ctrl.borrowSocket(&self.peer_sock));
        try broadcastStartWork(&self.ctrl, self.total, self.ctrl.borrowSocket(&self.listen_sock));
    }

    pub fn stopSoft(self: *HarnessNode) !void {
        if (!self.started or self.stopped) return;
        try shutdown(&self.ctrl, self.total);
        self.stopped = true;
    }

    /// Waits for this shard's `ShutdownDone` reports on its init ring, one per
    /// thread, and returns once every one of them arrived. Used by the
    /// hard-drain scenario, which sends a hard demand instead of the soft
    /// broadcast.
    pub fn waitDone(self: *HarnessNode, timeout_ns: u64) !void {
        const deadline = zigring.monotonicNs() + timeout_ns;
        var stopped: [max_threads]bool = @splat(false);
        var done: u16 = 0;
        while (zigring.monotonicNs() < deadline) {
            if (self.ctrl.init_ring.ring.popCQE()) |cqe| {
                if (cqe.taskIdx() == messages.ShutdownDoneIdx and
                    markStopped(&stopped, self.total, @intCast(cqe.res)))
                {
                    done += 1;
                    if (done == self.total) {
                        self.stopped = true;
                        return;
                    }
                }
                continue;
            }
            sleepNs(1 * std.time.ns_per_ms);
        }
        return error.ShutdownDoneTimeout;
    }

    pub fn join(self: *HarnessNode) void {
        if (!self.started) return;
        self.ctrl.joinThreads();
        self.started = false;
    }

    pub fn deinit(self: *HarnessNode) void {
        if (self.inited) {
            if (self.started) {
                // A failed test must not leave the shard running: the demand
                // path is bounded by `shutdown_timeout`. If even that fails the
                // threads are left to the process exit rather than joined live.
                self.stopSoft() catch return;
                self.join();
            }
            self.ctrl.closeSocket(&self.listen_sock);
            self.ctrl.closeSocket(&self.peer_sock);
            self.ctrl.deinit();
            self.inited = false;
        }
        if (self.dir.len != 0) {
            std.testing.allocator.free(self.dir);
            self.dir = &.{};
        }
    }
};

pub fn volatileLoad(comptime T: type, ptr: *T) T {
    return @as(*volatile T, @ptrCast(ptr)).*;
}

pub fn nodeEntry(node: *HarnessNode, peer_host: u8) ?*cluster_transport.LinkEntry {
    if (node.ctrl.link_tables.len == 0) return null;
    const table = &node.ctrl.link_tables[0];
    if (peer_host >= table.entries.len) return null;
    return volatileLoad(?*cluster_transport.LinkEntry, &table.entries[peer_host]);
}

pub fn entryState(entry: *cluster_transport.LinkEntry) cluster_transport.LinkState {
    return volatileLoad(cluster_transport.LinkState, &entry.state);
}

pub fn entryEpoch(entry: *cluster_transport.LinkEntry) u32 {
    return volatileLoad(u32, &entry.epoch);
}

pub fn entrySeq(entry: *cluster_transport.LinkEntry) u64 {
    return volatileLoad(u64, &entry.seq_abs);
}

pub fn waitEntryUp(node: *HarnessNode, peer_host: u8, timeout_ns: u64) !*cluster_transport.LinkEntry {
    const deadline = zigring.monotonicNs() + timeout_ns;
    while (zigring.monotonicNs() < deadline) {
        if (nodeEntry(node, peer_host)) |entry| {
            if (entryState(entry) == .up) return entry;
        }
        sleepNs(500 * std.time.ns_per_us);
    }
    return error.LinkUpTimeout;
}

pub fn waitCandidateParked(node: *HarnessNode, peer_host: u8, timeout_ns: u64) !void {
    const deadline = zigring.monotonicNs() + timeout_ns;
    while (zigring.monotonicNs() < deadline) {
        if (nodeEntry(node, peer_host)) |entry| {
            if (volatileLoad(cluster_transport.LinkState, &entry.candidate_state) == .parked) return;
        }
        sleepNs(200 * std.time.ns_per_us);
    }
    return error.CandidateNotParked;
}

fn waitFd(fd: posix.fd_t, events: i16, timeout_ms: i32) !void {
    var fds = [1]posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    const n = posix.poll(&fds, timeout_ms) catch return error.PollFailed;
    if (n == 0) return error.IoTimeout;
    if (fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL) != 0) return error.IoClosed;
}

fn writeAll(fd: posix.fd_t, src: []const u8, timeout_ms: i32) !void {
    var written: usize = 0;
    while (written < src.len) {
        const rc = std.os.linux.write(fd, src[written..].ptr, src.len - written);
        const err = std.os.linux.errno(rc);
        if (err == .SUCCESS) {
            written += rc;
            continue;
        }
        if (err == .AGAIN) {
            try waitFd(fd, posix.POLL.OUT, timeout_ms);
            continue;
        }
        return error.WriteFailed;
    }
}

fn readAll(fd: posix.fd_t, dst: []u8, timeout_ms: i32) !void {
    var got: usize = 0;
    while (got < dst.len) {
        const rc = std.os.linux.read(fd, dst[got..].ptr, dst.len - got);
        const err = std.os.linux.errno(rc);
        if (err == .SUCCESS) {
            if (rc == 0) return error.EndOfStream;
            got += rc;
            continue;
        }
        if (err == .AGAIN) {
            try waitFd(fd, posix.POLL.IN, timeout_ms);
            continue;
        }
        return error.ReadFailed;
    }
}

pub fn sendGreet(
    fd: posix.fd_t,
    host_idx: u8,
    index_idx: u16,
    ring_ops_exponent: u8,
    compensators_digest: [cluster_transport.DIGEST_LEN]u8,
) !void {
    var bytes: [cluster_transport.GREET_LEN]u8 = undefined;
    cluster_transport.encodeGreet(.{
        .version = cluster_transport.VERSION,
        .host_idx = host_idx,
        .index_idx = index_idx,
        .ring_ops_exponent = ring_ops_exponent,
        .compensators_digest = compensators_digest,
    }, &bytes);
    try writeAll(fd, &bytes, 5000);
}

pub fn readReply(fd: posix.fd_t) !cluster_transport.Reply {
    var bytes: [cluster_transport.REPLY_LEN]u8 = undefined;
    try readAll(fd, &bytes, 5000);
    return cluster_transport.decodeReply(&bytes) catch error.BadReply;
}

comptime {
    if (@import("builtin").is_test) {
        @import("main_test.zig").run(@This());
    }
}
