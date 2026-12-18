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
                    return;
                },
                .validate => |v| {
                    var manager = config.Manager().init(allocator, io, config.check_cpu_cores);
                    defer manager.deinit();
                    _ = manager.fromFile(v.path) catch |err| {
                        std.debug.print("invalid config file {s}: {s}\n", .{ v.path, @errorName(err) });
                        std.process.exit(2);
                    };
                    var buf: [256]u8 = undefined;
                    var file_writer = std.Io.File.stdout().writer(io, &buf);
                    try file_writer.interface.print("config {s} is valid\n", .{v.path});
                    try file_writer.interface.flush();
                    return;
                },
            };

            try CLI.usage(c);
            std.debug.print("\x1b[1;91mno config subcommand specified\x1b[0m\n", .{});
            std.process.exit(1);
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
                return;
            }

            try completion.show(io);
            return;
        },
        .version => {
            printVersion(init.io);
            return;
        },
    } else {
        std.debug.print("\x1b[1;91mno command specified\x1b[0m\n", .{});
        try CLI.usage(cli);
        std.process.exit(1);
    }

    // The CPU count comes from here, not from the config: the startup runner
    // owns the host query and hands the bound down to the parser.
    const cpu_cores = std.Thread.getCpuCount() catch {
        std.debug.print("could not determine the host CPU count\n", .{});
        std.process.exit(2);
    };

    var cfg_manager = config.Manager().init(allocator, io, @intCast(cpu_cores));
    defer cfg_manager.deinit();
    const cfg = cfg_manager.fromFile(config_path) catch |err| {
        std.debug.print("failed to load config file {s}: {s}\n", .{ config_path, @errorName(err) });
        std.process.exit(2);
    };

    std.debug.print(
        "bind {s}:{d}, indexes {d}, elephants {d}, host_index {d}\n",
        .{ cfg.bind, cfg.port, cfg.indexes, cfg.elephants, cfg.host_index },
    );

    runShard(allocator, &cfg) catch |err| {
        std.debug.print("shard failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

/// Runs one shard instance to completion: phase A, launch, signal wait, phase
/// B shutdown. Returns only once every working thread has been joined.
fn runShard(allocator: std.mem.Allocator, cfg: *const config.Config) !void {
    var ctrl: resources.Controller = undefined;
    try ctrl.init(allocator, cfg);
    defer ctrl.deinit();

    // Block the stop signals in the process thread before any worker starts:
    // pthreads inherit the mask, so no worker can swallow one.
    var guard = try ctrl.openStopGuard();
    defer ctrl.closeStopGuard(&guard);

    const total: u16 = 1 + cfg.indexes + cfg.elephants;

    try ctrl.spawnThreads();

    var reported: [max_threads]bool = @splat(false);

    waitForInitialized(&ctrl, total, &reported) catch |err| {
        // The doc makes a startup timeout fatal: there is no graceful
        // degradation, and tearing the shared state down under live workers
        // would be worse than exiting.
        std.debug.print("startup failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };

    var listen_sock = try ctrl.createServerSocket();
    defer ctrl.closeSocket(&listen_sock);

    // The peer listener exists exactly when the replication group spans more
    // than one host. Its descriptor travels to the fronts through a slot, and
    // it is closed only after every front has stopped, so no arm outlives the
    // listener.
    var peer_sock: res_handle.SocketHandle = .{};
    if (cfg.cluster != null) peer_sock = try ctrl.createPeerServerSocket();
    defer ctrl.closeSocket(&peer_sock);

    if (cfg.cluster != null) try postPeerListener(&ctrl, total, ctrl.borrowSocket(&peer_sock));

    try broadcastStartWork(&ctrl, total, ctrl.borrowSocket(&listen_sock));

    // The process thread now waits for a stop cause: a stop signal or a
    // `ProcessStopRequestIdx` from an elephant's runtime fatality.
    switch (try ctrl.awaitStopCause(&guard, &ctrl.init_ring)) {
        .signal => |signo| std.debug.print("stop requested by signal {d}\n", .{signo}),
        .process_stop => |ring_idx| std.debug.print(
            "stop requested by {s}#{d}\n",
            .{ ctrl.roleOf(ring_idx).name(), ring_idx },
        ),
    }

    shutdown(&ctrl, total) catch |err| {
        std.debug.print("shutdown failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };

    // Every worker has reported done, so joining cannot block.
    ctrl.joinThreads();
}

/// Upper bound for the number of working threads in one process, shared with
/// `config.validate`.
const max_threads = config.max_threads;

/// Blocks on the init ring until every worker reports `INITIALIZED`. A timeout
/// applies; on expiry the roles that did not report are named and the process
/// exits fatally.
pub fn waitForInitialized(ctrl: *resources.Controller, total: u16, reported: *[max_threads]bool) !void {
    // A one-shot multishot timer is the portable deadline: `pushTimeout` with
    // a zero `len` is rejected by the kernel in this zigring version.
    ctrl.init_deadline_spec = .{
        .sec = @intCast(@divExact(ctrl.cfg.init_timeout.value(), std.time.ns_per_s)),
        .nsec = 0,
    };
    try ctrl.init_ring.ring.pushTicker(messages.InitTimeoutIdx, &ctrl.init_deadline_spec, 1, .{});

    var seen: u16 = 0;
    while (seen < total) {
        const cqe = waitOne(&ctrl.init_ring.ring);
        const task_idx = cqe.taskIdx();

        if (task_idx == messages.InitTimeoutIdx) {
            reportMissing(ctrl, total, reported);
            return error.InitTimeout;
        }
        if (task_idx == messages.InitializedIdx) {
            // `res` is the sender's ring index, its slot in every shared array.
            const ring_idx: u16 = @intCast(cqe.res);
            if (ring_idx >= total or reported[ring_idx]) continue;
            reported[ring_idx] = true;
            seen += 1;
        }
    }

    // Every ring reported before the deadline, so disarm the ticker: leaving
    // it armed would fire later on the idle init ring and surface to
    // `awaitStopCause` as a foreign completion.
    const cancel_idx = try ctrl.init_ring.slots.add(.{ .timeout = .{} });
    defer ctrl.init_ring.slots.del(cancel_idx);
    try ctrl.init_ring.ring.pushCancel(cancel_idx, messages.InitTimeoutIdx, .{});

    var cancel_done = false;
    var deadline_done = false;
    while (!cancel_done or !deadline_done) {
        const cqe = waitOne(&ctrl.init_ring.ring);
        const task_idx = cqe.taskIdx();
        if (task_idx == cancel_idx) {
            cancel_done = true;
        } else if (task_idx == messages.InitTimeoutIdx) {
            // A canceled ticker still delivers its final completion, even when
            // the cancel races its expiry.
            deadline_done = true;
        }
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
        while (true) {
            ctrl.init_ring.ring.pushMsgRingFd(
                ctrl.rings[ring_idx].ring.fd,
                messages.CrossTaskMessageIdx,
                slot_idx,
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
    }
}

/// Sends `START_WORK(socket_fd)` into every worker ring. The main ring has
/// already observed one `INITIALIZED` per worker, and io_uring preserves the
/// order inside each ring, so this single message is a safe launch barrier.
fn broadcastStartWork(ctrl: *resources.Controller, total: u16, listen_fd: posix.fd_t) !void {
    var ring_idx: u16 = 0;
    while (ring_idx < total) : (ring_idx += 1) {
        try ctrl.init_ring.ring.pushMsgRingFd(
            ctrl.rings[ring_idx].ring.fd,
            messages.StartWorkIdx,
            // The socket fd travels in `res`.
            @intCast(listen_fd),
            .{},
        );
    }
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
};

/// Whether a demand of this kind is addressed to `ring_idx`. The soft demand
/// reaches every ring, reported or not; the hard one skips the rings that
/// already reported, so a stopped worker is never woken again.
pub fn demandAddressed(res: u32, stopped: *const [max_threads]bool, ring_idx: u16) bool {
    return res == messages.SoftShutdownMsgResult or !stopped[ring_idx];
}

/// Sends one kind of demand into every addressed ring.
fn broadcastDemand(ctrl: *resources.Controller, total: u16, stopped: *const [max_threads]bool, res: u32) !void {
    var ring_idx: u16 = 0;
    while (ring_idx < total) : (ring_idx += 1) {
        if (!demandAddressed(res, stopped, ring_idx)) continue;
        try ctrl.init_ring.ring.pushMsgRingFd(
            ctrl.rings[ring_idx].ring.fd,
            messages.ShutdownDemandIdx,
            res,
            .{},
        );
    }
}

/// The process-side shutdown: one soft window, one hard broadcast to the rings
/// that have not reported, a second window, then a report of what is still
/// running and an error. Every thread of the shard reports to the init ring on
/// its own account, indexes included.
pub fn shutdown(ctrl: *resources.Controller, total: u16) !void {
    // Every worker gets the demand, indexes included: an index stops on its own
    // schedule instead of waiting for its front to relay the signal. Both kinds
    // travel as the demand's `res`.
    var stopped: [max_threads]bool = @splat(false);
    try broadcastDemand(ctrl, total, &stopped, messages.SoftShutdownMsgResult);

    // Deadline ticker: one tick every 500 ms, policed from the moment the
    // demand was broadcast.
    ctrl.shutdown_tick_spec = .{ .sec = 0, .nsec = tick_ns };
    try ctrl.init_ring.ring.pushTicker(messages.ShutdownTickIdx, &ctrl.shutdown_tick_spec, 0, .{});

    // Every thread of the shard reports to this ring, indexes included; the
    // front has nothing left to relay.
    const expected: u16 = total;
    const window_ticks: u32 = @intCast(@divExact(ctrl.cfg.shutdown_timeout.value(), tick_ns));

    var done: u16 = 0;
    var escalation: Escalation = .{};

    while (done < expected) {
        const cqe = waitOne(&ctrl.init_ring.ring);
        if (cqe.taskIdx() == messages.ShutdownDoneIdx) {
            // `res` is the sender's ring index, its slot in every shared array.
            // A repeated report names a slot that is already marked, so it
            // never moves the count a second time.
            const sender_ring_idx: u16 = @intCast(cqe.res);
            if (!markStopped(&stopped, total, sender_ring_idx)) continue;
            done += 1;
            continue;
        }
        if (cqe.taskIdx() == messages.ShutdownTickIdx) {
            switch (escalation.onTick(window_ticks)) {
                .wait => {},
                .broadcast_hard => try broadcastDemand(ctrl, total, &stopped, messages.HardShutdownMsgResult),
                .timeout => {
                    reportNotStopped(ctrl, total, &stopped);
                    return error.ShutdownTimeout;
                },
            }
        }
    }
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
        try waitForInitialized(&self.ctrl, self.total, &reported);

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
