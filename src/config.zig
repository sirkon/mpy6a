//! Server configuration.
//!
//! The document is siggy text: a relaxed ZON-like format whose parser maps
//! documents onto Zig types directly. `Manager.fromText` deserializes it
//! straight into `Config`; there is no intermediate representation.
//!
//! Keys are plain names, strings are quoted, lists are blocks separated by
//! spaces or commas, and tagged unions are written as `tag { payload }`:
//!
//! ```text
//! bind = "localhost"
//! port = 7000
//! logging = pretty { dark }
//! index_cores = { 4 5 6 7 }
//! ```
//!
//! `index_cores` is a `CoresMask` value: a block of cores and inclusive ranges
//! (`{ 4..7 }`), expanded into the flat, sorted, deduped `[]const u16` exposed
//! through `CoresMask.cores`.
//!
//! Memory: `Config` is plain data and owns nothing it allocates. The manager
//! holds one arena that backs `bind`, the mask core lists and a `.file`
//! logging path for every document it parsed. `Manager.deinit` releases all of
//! them at once, so every `Config` handed out by the manager must not be used
//! afterwards.

const std = @import("std");
const siggy = @import("siggy");
const zunit = @import("zunit");
const state = @import("state.zig");

/// A byte count written with an optional binary suffix, e.g. `4096` or `4KiB`.
pub const Bytes = zunit.Volume(.b).Siggy;

/// A kibibyte count, e.g. `4KiB`; a bare number is whole kibibytes.
pub const Kib = zunit.Volume(.kib).Siggy;

/// A mebibyte count, e.g. `256MiB`; a bare number is whole mebibytes.
pub const Mib = zunit.Volume(.mib).Siggy;

/// A duration written with a unit suffix, e.g. `8s` or `1h30m`.
pub const Seconds = zunit.Duration(.secs).Siggy;

/// A millisecond duration, e.g. `2000ms`.
pub const Milliseconds = zunit.Duration(.millisecs).Siggy;

/// Builds a `Bytes` value from a raw byte count for literals and defaults.
pub inline fn bytes(n: u128) Bytes {
    return Bytes.fromBase(n) catch unreachable;
}

/// Builds a `Kib` value from a count of kibibytes for literals and defaults.
pub inline fn kib(n: u128) Kib {
    return Kib.fromBase(n) catch unreachable;
}

/// Builds a `Mib` value from a count of mebibytes for literals and defaults.
pub inline fn mib(n: u128) Mib {
    return Mib.fromBase(n) catch unreachable;
}

/// Builds a `Seconds` value from a count of seconds for literals and defaults.
pub inline fn seconds(n: i64) Seconds {
    return Seconds.fromBase(n) catch unreachable;
}

/// Builds a `Milliseconds` value from a count of milliseconds for literals and
/// defaults.
pub inline fn milliseconds(n: i64) Milliseconds {
    return Milliseconds.fromBase(n) catch unreachable;
}

/// The `compensators` block: one entry per compensator name, sorted by name.
///
/// ```text
/// compensators = fixed {
///   name1 = {
///     id = 1
///     conns = fixed { "10.0.0.2:60009" "10.0.0.3:60009" }
///     policy = {
///       yellow = { cpu = 0.5 mem = 0.5 io = 0.5 }
///       red    = { cpu = 0.7 mem = 0.7 io = 0.7 }
///     }
///     backpressure = respect_red
///   }
/// }
/// ```
///
/// The block is a flat list rather than a dictionary so the canonical order is
/// explicit: names sort by bytes. `id` is declared per entry, is unique, and is
/// the `compensator_id` every host derives from the same document. `conns` keeps
/// its declared order, which is the `addr_idx` of a delivery slot.
pub const Compensators = struct {
    entries: []const Entry = &.{},

    pub const Entry = struct {
        name: []const u8,
        id: u16,
        conns: []const state.NetworkAddr,
        policy: Policy,
        backpressure: state.Backpressure = .respect_red,
    };

    pub const Policy = struct {
        yellow: state.Thresholds,
        red: state.Thresholds,
    };

    /// The one-name registry the fixtures use: `marker` at `10.0.0.1:20301`.
    pub const marker: Compensators = .{ .entries = &.{.{
        .name = "marker",
        .id = 1,
        .conns = &.{.{ .host = "10.0.0.1", .port = 20301 }},
        .policy = .{
            .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
            .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
        },
    }} };

    /// Decodes the `fixed { name = { ... } }` block. Names, addresses and the
    /// entry list are copied into the value arena; malformed entries are
    /// document errors, while the semantic rules (counts, ranges, duplicate
    /// addresses) are `validate`'s.
    pub fn decode(
        self: *Compensators,
        source_arena: std.mem.Allocator,
        value_arena: std.mem.Allocator,
        node: siggy.AstNode,
        diag: *siggy.Diagnostic,
    ) !void {
        const tagged = switch (node) {
            .tagged => |tagged| tagged,
            else => return fail(
                diag,
                source_arena,
                "compensators expects 'fixed {{ name = {{ conns = fixed {{ \"host:port\" }} policy = {{ ... }} }} }}'",
                .{},
            ),
        };
        if (!std.mem.eql(u8, tagged.tag, "fixed")) {
            return fail(
                diag,
                source_arena,
                "'{s}' is not a compensator table, expected 'fixed'",
                .{tagged.tag},
            );
        }

        const assigns = switch (tagged.block.*) {
            .empty => {
                self.entries = &.{};
                return;
            },
            .document => |assigns| assigns,
            else => return fail(
                diag,
                source_arena,
                "compensators expects 'fixed {{ name = {{ ... }} }}'",
                .{},
            ),
        };

        var entries: std.ArrayList(Entry) = .empty;
        for (assigns) |assign| {
            try entries.append(value_arena, try decodeEntry(
                source_arena,
                value_arena,
                assign.key,
                assign.value,
                diag,
            ));
        }

        std.mem.sort(Entry, entries.items, {}, lessThanName);
        self.entries = entries.items;
    }

    /// Emits the canonical `fixed { ... }` block. Names are sorted and
    /// addresses keep their declared order, so the output re-parses into the
    /// same registry.
    pub fn encode(self: Compensators, allocator: std.mem.Allocator) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;

        try w.writeAll("fixed {");
        for (self.entries) |entry| {
            try w.print(" {s} = {{ id = {d} conns = fixed {{", .{ entry.name, entry.id });
            for (entry.conns) |addr| {
                try w.print(" \"{s}:{d}\"", .{ addr.host, addr.port });
            }
            try w.writeAll(" } policy = {");
            try w.print(" yellow = {{ cpu = {d} io = {d} mem = {d} }}", .{
                entry.policy.yellow.cpu,
                entry.policy.yellow.io,
                entry.policy.yellow.mem,
            });
            try w.print(" red = {{ cpu = {d} io = {d} mem = {d} }} }}", .{
                entry.policy.red.cpu,
                entry.policy.red.io,
                entry.policy.red.mem,
            });
            try w.print(" backpressure = {s} }}", .{@tagName(entry.backpressure)});
        }
        try w.writeAll(" }");

        return out.toOwnedSlice();
    }

    fn lessThanName(_: void, a: Entry, b: Entry) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }

    fn decodeEntry(
        source_arena: std.mem.Allocator,
        value_arena: std.mem.Allocator,
        name: []const u8,
        node: siggy.AstNode,
        diag: *siggy.Diagnostic,
    ) !Entry {
        const block = switch (node) {
            .block => |block| block,
            else => return fail(
                diag,
                source_arena,
                "compensator '{s}' expects a block",
                .{name},
            ),
        };
        const fields = switch (block.*) {
            .document => |fields| fields,
            else => return fail(
                diag,
                source_arena,
                "compensator '{s}' expects a block",
                .{name},
            ),
        };

        var id: ?u16 = null;
        var conns: ?[]const state.NetworkAddr = null;
        var policy: ?Policy = null;
        var backpressure: state.Backpressure = .respect_red;

        for (fields) |field| {
            if (std.mem.eql(u8, field.key, "id")) {
                id = try decodeId(source_arena, name, field.value, diag);
            } else if (std.mem.eql(u8, field.key, "conns")) {
                conns = try decodeConns(source_arena, value_arena, name, field.value, diag);
            } else if (std.mem.eql(u8, field.key, "policy")) {
                policy = try decodePolicy(source_arena, name, field.value, diag);
            } else if (std.mem.eql(u8, field.key, "backpressure")) {
                const text = literalText(field.value) orelse return fail(
                    diag,
                    source_arena,
                    "compensator '{s}' expects 'backpressure' to be 'respect_red' or 'ignore_red'",
                    .{name},
                );
                backpressure = std.meta.stringToEnum(state.Backpressure, text) orelse return fail(
                    diag,
                    source_arena,
                    "compensator '{s}' has unknown backpressure '{s}'",
                    .{ name, text },
                );
            } else {
                return fail(
                    diag,
                    source_arena,
                    "compensator '{s}' has unknown key '{s}'",
                    .{ name, field.key },
                );
            }
        }

        return .{
            .name = try value_arena.dupe(u8, name),
            .id = id orelse return fail(
                diag,
                source_arena,
                "compensator '{s}' requires 'id'",
                .{name},
            ),
            .conns = conns orelse return fail(
                diag,
                source_arena,
                "compensator '{s}' requires 'conns'",
                .{name},
            ),
            .policy = policy orelse return fail(
                diag,
                source_arena,
                "compensator '{s}' requires 'policy'",
                .{name},
            ),
            .backpressure = backpressure,
        };
    }

    fn decodeId(
        source_arena: std.mem.Allocator,
        name: []const u8,
        node: siggy.AstNode,
        diag: *siggy.Diagnostic,
    ) !u16 {
        const text = switch (node) {
            .literal => |text| text,
            else => return fail(
                diag,
                source_arena,
                "compensator '{s}' expects 'id' to be a decimal integer literal",
                .{name},
            ),
        };
        if (!isDecimalIntegerLiteral(text)) return fail(
            diag,
            source_arena,
            "compensator '{s}' expects 'id' to be a decimal integer literal",
            .{name},
        );
        return std.fmt.parseInt(u16, text, 10) catch 0;
    }

    fn isDecimalIntegerLiteral(text: []const u8) bool {
        if (text.len == 0) return false;
        var start: usize = 0;
        if (text[0] == '-' or text[0] == '+') {
            start = 1;
            if (text.len == 1) return false;
        }
        for (text[start..]) |c| {
            if (c < '0' or c > '9') return false;
        }
        return true;
    }

    fn decodeConns(
        source_arena: std.mem.Allocator,
        value_arena: std.mem.Allocator,
        name: []const u8,
        node: siggy.AstNode,
        diag: *siggy.Diagnostic,
    ) ![]const state.NetworkAddr {
        const block = switch (node) {
            .tagged => |tagged| if (std.mem.eql(u8, tagged.tag, "fixed"))
                tagged.block
            else
                return fail(
                    diag,
                    source_arena,
                    "compensator '{s}' expects 'conns = fixed {{ \"host:port\" ... }}'",
                    .{name},
                ),
            .block => |block| block,
            else => return fail(
                diag,
                source_arena,
                "compensator '{s}' expects 'conns = fixed {{ \"host:port\" ... }}'",
                .{name},
            ),
        };
        const items = switch (block.*) {
            .empty => return value_arena.alloc(state.NetworkAddr, 0),
            .list => |items| items,
            else => return fail(
                diag,
                source_arena,
                "compensator '{s}' expects 'conns = fixed {{ \"host:port\" ... }}'",
                .{name},
            ),
        };

        const addrs = try value_arena.alloc(state.NetworkAddr, items.len);
        for (items, 0..) |item, idx| {
            const text = literalText(item) orelse return fail(
                diag,
                source_arena,
                "compensator '{s}' conns are quoted \"host:port\" strings",
                .{name},
            );
            const parsed = parseNetworkAddr(text) orelse return fail(
                diag,
                source_arena,
                "compensator '{s}' has an invalid address '{s}', expected an IPv4 \"host:port\"",
                .{ name, text },
            );
            addrs[idx] = .{
                .host = try value_arena.dupe(u8, parsed.host),
                .port = parsed.port,
            };
        }
        return addrs;
    }

    fn decodePolicy(
        source_arena: std.mem.Allocator,
        name: []const u8,
        node: siggy.AstNode,
        diag: *siggy.Diagnostic,
    ) !Policy {
        const fields = switch (node) {
            .block => |block| switch (block.*) {
                .document => |fields| fields,
                else => return fail(
                    diag,
                    source_arena,
                    "compensator '{s}' expects 'policy = {{ yellow = {{ ... }} red = {{ ... }} }}'",
                    .{name},
                ),
            },
            else => return fail(
                diag,
                source_arena,
                "compensator '{s}' expects 'policy = {{ yellow = {{ ... }} red = {{ ... }} }}'",
                .{name},
            ),
        };

        var yellow: ?state.Thresholds = null;
        var red: ?state.Thresholds = null;
        for (fields) |field| {
            if (std.mem.eql(u8, field.key, "yellow")) {
                yellow = try decodeThresholds(source_arena, name, field.value, diag);
            } else if (std.mem.eql(u8, field.key, "red")) {
                red = try decodeThresholds(source_arena, name, field.value, diag);
            } else {
                return fail(
                    diag,
                    source_arena,
                    "compensator '{s}' policy has unknown key '{s}'",
                    .{ name, field.key },
                );
            }
        }

        return .{
            .yellow = yellow orelse return fail(
                diag,
                source_arena,
                "compensator '{s}' policy requires 'yellow'",
                .{name},
            ),
            .red = red orelse return fail(
                diag,
                source_arena,
                "compensator '{s}' policy requires 'red'",
                .{name},
            ),
        };
    }

    fn decodeThresholds(
        source_arena: std.mem.Allocator,
        name: []const u8,
        node: siggy.AstNode,
        diag: *siggy.Diagnostic,
    ) !state.Thresholds {
        const fields = switch (node) {
            .block => |block| switch (block.*) {
                .document => |fields| fields,
                else => return fail(
                    diag,
                    source_arena,
                    "compensator '{s}' expects '{{ cpu = .. io = .. mem = .. }}'",
                    .{name},
                ),
            },
            else => return fail(
                diag,
                source_arena,
                "compensator '{s}' expects '{{ cpu = .. io = .. mem = .. }}'",
                .{name},
            ),
        };

        var thresholds: state.Thresholds = .{ .cpu = 0, .io = 0, .mem = 0 };
        var seen: u3 = 0;
        for (fields) |field| {
            const slot: u3, const bit: u3 = if (std.mem.eql(u8, field.key, "cpu"))
                .{ 0, 1 }
            else if (std.mem.eql(u8, field.key, "io"))
                .{ 1, 2 }
            else if (std.mem.eql(u8, field.key, "mem"))
                .{ 2, 4 }
            else
                return fail(
                    diag,
                    source_arena,
                    "compensator '{s}' threshold has unknown key '{s}'",
                    .{ name, field.key },
                );
            seen |= bit;

            const text = literalText(field.value) orelse return fail(
                diag,
                source_arena,
                "compensator '{s}' threshold '{s}' is not a number",
                .{ name, field.key },
            );
            const value = std.fmt.parseFloat(f32, text) catch return fail(
                diag,
                source_arena,
                "compensator '{s}' threshold '{s}' is not a number: '{s}'",
                .{ name, field.key, text },
            );
            switch (slot) {
                0 => thresholds.cpu = value,
                1 => thresholds.io = value,
                2 => thresholds.mem = value,
                else => unreachable,
            }
        }
        if (seen != 0b111) return fail(
            diag,
            source_arena,
            "compensator '{s}' expects all of cpu, io and mem",
            .{name},
        );

        return thresholds;
    }

    fn literalText(node: siggy.AstNode) ?[]const u8 {
        return switch (node) {
            .literal => |text| text,
            .quoted => |text| text,
            else => null,
        };
    }

    fn fail(
        diag: *siggy.Diagnostic,
        allocator: std.mem.Allocator,
        comptime fmt: []const u8,
        args: anytype,
    ) siggy.ParsingError {
        diag.code = error.Custom;
        diag.message = std.fmt.allocPrint(allocator, fmt, args) catch "";
        return error.Custom;
    }
};

/// Server config structure.
///
/// The owned strings and slices are backed by the manager's arena, so this
/// value must not outlive the manager that produced it.
pub const Config = struct {
    /// Server expo params.
    bind: []const u8 = "localhost",
    port: u16 = 60006,

    /// How many index threads and how they are bound into CPU cores.
    indexes: u16 = 4,
    index_cores: CoresMask = .{ .cores = &.{ 4, 5, 6, 7 } },

    /// How many "elephant" threads for heavy synchronous processing. With
    /// optional CPU affinity cause these things are meant to be interacted
    /// rarely, the cost of cache misses is miniscule compared to their
    /// workload.
    elephants: u16 = 1,

    /// Server internal params.
    host_index: u16 = 0,
    logging: Logging = .{
        .method = .{ .pretty = .dark },
        .pool_capacity = 1024,
        .pool_frame_size = bytes(512),
    },
    queue_depth: u32 = 4096,
    init_timeout: Seconds = seconds(8),
    shutdown_timeout: Seconds = seconds(8),
    cross_task_slots: u32 = 4096,
    accept_backlog: u32 = 1024,

    /// Client handoff table size. `0` means "as `accept_backlog`"; use
    /// `pendingHandoffs` instead of reading the raw value.
    pending_handoffs: u32 = 0,

    sqpoll_threads: u32 = 1,

    ring_slots_capacity: u32 = 4096, // TODO: validation, must a pow of 2.

    /// Consensus parameters. The ring exponent sizes the per-log operation ring
    /// (and the memory budget it implies); `base_interval` is the slice count
    /// after which a `Base` is emitted; `isolation_window_ms` is the silence
    /// grace period measured from the last observed liveness of an established
    /// peer until a survivor proposes `isolate` (not a post-proposal
    /// competitor grace period); `compensation_delay` is the delay before a
    /// captured session is compensated.
    ring_ops_exponent: u8 = 12,
    base_interval: u32 = 1024,
    isolation_window_ms: Milliseconds = milliseconds(2000),
    compensation_delay: Seconds = seconds(10),
    inflight_timeout_ticks: u64 = 20,

    /// Client protocol parameters. `client_handshake_timeout` bounds the direct
    /// and the reverse greetings; `shard_ping_timeout` and
    /// `shard_pulse_timeout` are the shard's own ping and pulse values; the
    /// remaining keys drive the compensation queue and the delivery machine.
    client_handshake_timeout: Seconds = seconds(5),
    shard_ping_timeout: Seconds = seconds(10),
    shard_pulse_timeout: Milliseconds = milliseconds(4000),
    session_max_bytes: Bytes = bytes(16 * 1024),
    compensator_delay: Seconds = seconds(1),
    compensator_metrics_stale: Seconds = seconds(30),
    compensation_max_attempts: u32 = 0,
    compensation_max_retransmits: u8 = 3,
    compensation_ack_timeout: Milliseconds = milliseconds(1000),
    max_client_conns: u16 = 1024,
    compensator_dials: u16 = 64,

    /// The compensator registry: name → addresses and backpressure policy, plus
    /// the declared unique `id`.
    compensators: Compensators = .{},

    /// Write-ahead log parameters. Required: no valid document leaves the WAL
    /// module unopened, so there is no default and no `null` to fall back to.
    wal: Wal,

    /// Snapshot procedure parameters. Every key is omittable.
    snapshots: Snapshots = .{},

    /// Cluster transport parameters. Absent exactly when the WAL group spans
    /// a single host.
    cluster: ?Cluster = null,

    /// Client handoff table size, resolving the `0` default to the accept
    /// backlog. The field itself keeps the raw document value.
    pub fn pendingHandoffs(self: Config) u32 {
        return if (self.pending_handoffs == 0) self.accept_backlog else self.pending_handoffs;
    }
};

/// Upper bound for the number of working threads in one process.
pub const max_threads: u16 = 4096;

/// Snapshot procedure parameters.
///
/// `interval` is the ticker period; `size_barrier` is the pair-size bar a
/// procedure needs to start; `slots` is the process-wide bound on parallel
/// procedures; `registry_keep` is how many registry lines per hosted pair the
/// rewrite keeps.
///
/// ```text
/// snapshots = { interval = 60s size_barrier = 256MiB slots = 8 registry_keep = 8 }
/// ```
pub const Snapshots = struct {
    interval: Seconds = seconds(60),
    size_barrier: Mib = mib(256),
    slots: u32 = 8,
    registry_keep: u32 = 8,
};

/// Cluster transport parameters: the peer endpoint and the link geometry.
///
/// The block is absent when the WAL group spans one host. `peer_port` is the
/// peer listener's port, distinct from the client `port`; `peers` is indexed
/// by `host_index` and the own slot is empty.
///
/// ```text
/// cluster = { peer_port = 7001 peers = { "" "10.0.0.2" "10.0.0.3" } }
/// ```
pub const Cluster = struct {
    peer_port: u16,
    peers: []const []const u8,
    reorder_window: u16 = 16,
    inflight_frames: u16 = 8,
    handshake_slots: u16 = 64,
    handshake_timeout: Seconds = seconds(5),
    pulse_timeout: Seconds = seconds(1),
    keepalive_interval: Seconds = seconds(5),
};

/// Write-ahead log parameters: the mode and the battery geometry.
///
/// `dir` is required in both modes, `shm` only in `shmem` and `device` only in
/// `pmem`; `buffers`, `hosts` and `lba` are omittable and take the documented
/// defaults.
///
/// ```text
/// wal = shmem { dir = "wal" shm = "/dev/shm/mpy6a.battery" buffers = 32 hosts = 1 lba = 4KiB }
/// wal = pmem  { dir = "wal" device = "/dev/dax0.0" }
/// ```
///
/// `hosts` is the size of the index's replication group, which bounds the
/// `host_idx: u8` of the WAL API; `lba` is the buffer size and the flush
/// granularity; `buffers` is the ring depth inside one pair's battery area.
/// `shm` is the battery file on tmpfs; it must be absolute, so its sidecar
/// lands beside it whatever the process's working directory is.
pub const Wal = union(enum) {
    /// Tmpfs battery: the un-flushed tail survives a process crash.
    shmem: struct {
        dir: []const u8,
        shm: []const u8 = "",
        buffers: u32 = 32,
        hosts: u32 = 1,
        lba: Kib = kib(4),
    },
    /// NVDIMM battery: the un-flushed tail survives a process crash.
    pmem: struct {
        dir: []const u8,
        device: []const u8,
        buffers: u32 = 32,
        hosts: u32 = 1,
        lba: Kib = kib(4),
    },

    /// The directory WAL files live in, shared by both modes.
    pub fn dir(self: Wal) []const u8 {
        return switch (self) {
            .shmem => |p| p.dir,
            .pmem => |p| p.dir,
        };
    }

    /// The battery file of the `shmem` mode, empty in `pmem`.
    pub fn shm(self: Wal) []const u8 {
        return switch (self) {
            .shmem => |p| p.shm,
            .pmem => "",
        };
    }

    /// Ring depth inside one pair's battery area.
    pub fn buffers(self: Wal) u32 {
        return switch (self) {
            .shmem => |p| p.buffers,
            .pmem => |p| p.buffers,
        };
    }

    /// Size of the index's replication group.
    pub fn hosts(self: Wal) u32 {
        return switch (self) {
            .shmem => |p| p.hosts,
            .pmem => |p| p.hosts,
        };
    }

    /// Buffer size in bytes, also the flush granularity. Values that do not
    /// fit in `u32` collapse to zero, so validation rejects them.
    pub fn lba(self: Wal) u32 {
        const value = switch (self) {
            .shmem => |p| p.lba,
            .pmem => |p| p.lba,
        };
        const widened = value.value64() catch return 0;
        return std.math.cast(u32, widened) orelse 0;
    }
};

/// Kinds of logging.
///
/// Tagged so the same value round-trips through siggy: `.pretty` selects a
/// colored development sink with a profile, `.json` is payload-free, and
/// `.file` names a file sink and owns its path.
pub const Logging = struct {
    method: union(enum) {
        pretty: enum { light, dark, flat },
        json: void,
        file: []const u8,
    },
    pool_capacity: u32,
    pool_frame_size: Bytes = bytes(512),

    /// Bytes in one frame, the value `blog.BufferPool.init` wants.
    pub fn frameSize(self: Logging) u32 {
        const widened = self.pool_frame_size.value64() catch return 0;
        return std.math.cast(u32, widened) orelse 0;
    }
};

/// A CPU pinning mask: a sorted, duplicate-free list of core indices produced
/// from one or more core blocks.
///
/// Accepted document forms:
///
/// - a block of items: `{ 0 1 4..9 }` or `{ 0, 1, 4..9 }`
/// - an empty block `{ }`
///
/// An item is either `<int>` or `<int>..<int>`, where the range is inclusive
/// and its first element must not exceed its last. Anything else is a document
/// error reported at the offending item.
pub const CoresMask = struct {
    /// Expanded core indices, sorted ascending and deduplicated.
    cores: []const u16,

    pub const empty: CoresMask = .{ .cores = &.{} };

    /// Decodes a core block. `cores` is copied into the value arena, so the
    /// result outlives the parse.
    pub fn decode(
        self: *CoresMask,
        source_arena: std.mem.Allocator,
        value_arena: std.mem.Allocator,
        node: siggy.AstNode,
        diag: *siggy.Diagnostic,
    ) !void {
        const items = switch (node) {
            .block => |block| switch (block.*) {
                .empty => {
                    self.cores = &.{};
                    return;
                },
                .list => |items| items,
                .document => return fail(
                    diag,
                    source_arena,
                    "core mask expects a list such as '{{ 0 1 4..9 }}'",
                    .{},
                ),
            },
            else => return fail(
                diag,
                source_arena,
                "core mask expects a list such as '{{ 0 1 4..9 }}'",
                .{},
            ),
        };

        var cores: std.ArrayList(u16) = .empty;
        for (items) |item| {
            const text = switch (item) {
                .literal => |literal| literal,
                else => return fail(
                    diag,
                    source_arena,
                    "core mask items are cores or ranges (start..end)",
                    .{},
                ),
            };
            appendItem(source_arena, &cores, text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidMask => return fail(
                    diag,
                    source_arena,
                    "invalid core mask item '{s}', expected a core or an inclusive start..end range",
                    .{text},
                ),
            };
        }

        std.mem.sort(u16, cores.items, {}, std.sort.asc(u16));
        var unique: usize = 0;
        for (cores.items) |core| {
            if (unique == 0 or cores.items[unique - 1] != core) {
                cores.items[unique] = core;
                unique += 1;
            }
        }

        self.cores = try value_arena.dupe(u16, cores.items[0..unique]);
    }

    /// Emits the canonical core block, compressing runs of four or more
    /// consecutive cores into a range, e.g. `{ 0 1 2 4..9 }`. The result is
    /// owned by `allocator`.
    pub fn encode(self: CoresMask, allocator: std.mem.Allocator) ![]const u8 {
        const sorted = try allocator.dupe(u16, self.cores);
        defer allocator.free(sorted);
        std.mem.sort(u16, sorted, {}, std.sort.asc(u16));

        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;

        try w.writeAll("{");
        var i: usize = 0;
        while (i < sorted.len) {
            var j = i;
            while (j + 1 < sorted.len and
                @as(u32, sorted[j + 1]) == @as(u32, sorted[j]) + 1)
            {
                j += 1;
            }

            if (j - i < 3) {
                var k = i;
                while (k <= j) : (k += 1) try w.print(" {d}", .{sorted[k]});
            } else {
                try w.print(" {d}..{d}", .{ sorted[i], sorted[j] });
            }
            i = j + 1;
        }
        try w.writeAll(" }");

        return out.toOwnedSlice();
    }

    fn fail(
        diag: *siggy.Diagnostic,
        allocator: std.mem.Allocator,
        comptime fmt: []const u8,
        args: anytype,
    ) siggy.ParsingError {
        diag.code = error.Custom;
        diag.message = std.fmt.allocPrint(allocator, fmt, args) catch "";
        return error.Custom;
    }

    /// Expands one item, a core or an inclusive `start..end` range.
    fn appendItem(
        allocator: std.mem.Allocator,
        cores: *std.ArrayList(u16),
        text: []const u8,
    ) (std.mem.Allocator.Error || error{InvalidMask})!void {
        if (std.mem.indexOf(u8, text, "..")) |dots| {
            const first = try parseCore(text[0..dots]);
            const last = try parseCore(text[dots + 2 ..]);
            if (first > last) return error.InvalidMask;

            var core: u32 = first;
            while (core <= last) : (core += 1) {
                try cores.append(allocator, @intCast(core));
            }
            return;
        }

        try cores.append(allocator, try parseCore(text));
    }

    fn parseCore(text: []const u8) error{InvalidMask}!u16 {
        if (text.len == 0) return error.InvalidMask;
        return std.fmt.parseInt(u16, text, 10) catch error.InvalidMask;
    }
};

/// Schema-guided parser for `Config`, built once at comptime.
const ConfigParser = siggy.parser(Config);

/// Everything that can go wrong while parsing or validating a configuration.
/// The two `*CoresMask` variants report semantic problems with CPU pinning that
/// only validation can see (bounds, duplicates, count and cross-set overlap).
/// Malformed documents and masks surface as `ParseSiggy`, with the offending
/// token rendered by the siggy diagnostics.
pub const ParseError = error{
    InvalidPort,
    InvalidIndexes,
    InvalidElephants,
    InvalidThreadCount,
    InvalidQueueDepth,
    InvalidInitTimeout,
    InvalidShutdownTimeout,
    InvalidCrossTaskSlots,
    InvalidAcceptBacklog,
    InvalidPendingHandoffs,
    InvalidRingOpsExponent,
    InvalidBaseInterval,
    InvalidIsolationWindow,
    InvalidCompensationDelay,
    InvalidInflightTimeoutTicks,
    InvalidIndexCoresMask,
    InvalidLba,
    InvalidBuffers,
    InvalidHosts,
    InvalidHostIndex,
    InvalidWalDir,
    InvalidWalShm,
    InvalidWalDevice,
    InvalidSnapshotInterval,
    InvalidSizeBarrier,
    InvalidSnapshotSlots,
    InvalidRegistryKeep,
    InvalidPeerPort,
    InvalidPeerCount,
    InvalidOwnPeer,
    InvalidPeerAddress,
    InvalidPeerDuplicate,
    InvalidReorderWindow,
    InvalidInflightFrames,
    InvalidHandshakeSlots,
    InvalidClusterMode,
    InvalidCompensators,
    InvalidCompensatorName,
    InvalidCompensatorId,
    InvalidCompensatorDuplicateId,
    InvalidCompensatorConns,
    InvalidCompensatorPolicy,
    InvalidCompensatorDuplicateAddress,
    InvalidClientHandshakeTimeout,
    InvalidShardPingTimeout,
    InvalidShardPulseTimeout,
    InvalidSessionMaxBytes,
    InvalidCompensatorDelay,
    InvalidCompensatorMetricsStale,
    InvalidCompensationMaxAttempts,
    InvalidCompensationMaxRetransmits,
    InvalidCompensationAckTimeout,
    InvalidMaxClientConns,
    InvalidCompensatorDials,
    OutOfMemory,
    MissingField,
    ParseSiggy,
};

/// CPU count used for the comptime validation of the default document.
pub const check_cpu_cores: u16 = 8;

/// The canonical document the build validates at comptime and `default()`
/// renders.
///
/// `Config` has a required key (`wal`), so there is no `{}` value to validate
/// or stringify: this literal spells the defaults plus the WAL block the dev
/// document carries. A broken value here still fails the build.
pub const canonical = Config{
    .wal = .{ .shmem = .{
        .dir = "wal",
        .shm = "/dev/shm/mpy6a.battery",
        .buffers = 32,
        .hosts = 1,
        .lba = kib(4),
    } },
};

/// CPU count the tests validate against.
pub const test_cpu_count: u16 = check_cpu_cores;

/// Factory for the config manager type.
///
/// The returned type parses, validates and owns configuration. Building it
/// validates the default `Config` against `check_cpu_cores` at comptime, so a
/// broken default fails the build.
///
/// Validation is one code path used both at comptime (for the default) and at
/// runtime (for a parsed document, with the host's real core count from the
/// manager instance).
///
/// ## Validation rules.
///
/// Scalar rules:
///
/// - `port > 0`
/// - `1 <= indexes <= cpu_cores`
/// - `elephants >= 1`
/// - `1 + indexes + elephants <= max_threads`
/// - `queue_depth` is a power of two
/// - `init_timeout > 0`
/// - `shutdown_timeout > 0`
/// - `cross_task_slots` is a power of two and covers
///   `pendingHandoffs() + handshake_slots`
/// - `accept_backlog` is a power of two
/// - `1 <= pendingHandoffs() <= accept_backlog`
/// - `4 <= ring_ops_exponent <= 14`
/// - `base_interval >= 1`
/// - `isolation_window_ms > 0`
/// - `compensation_delay > 0`
/// - `inflight_timeout_ticks >= 1`
/// - `client_handshake_timeout > 0`
/// - `shard_ping_timeout > 0`
/// - `shard_pulse_timeout > 0`
/// - `session_max_bytes > 0`
/// - `compensator_delay > 0`
/// - `compensator_metrics_stale > 0`
/// - `compensation_max_attempts` is `0` (no limit) or any positive budget
/// - `compensation_max_retransmits >= 1`
/// - `compensation_ack_timeout > 0`
/// - `max_client_conns >= 1`
/// - `compensator_dials >= 1`
///
/// Rules for `compensators`:
///
/// - at most 1024 names
/// - every name is 1..=255 bytes and the entries are strictly ascending (the
///   decoder sorts them, so a duplicate name is a non-ascending pair)
/// - every name has 1..=255 `conns` addresses
/// - `0 <= yellow < red <= 1` on `cpu`, `io` and `mem`
/// - every address parses as `"IPv4:port"` or `"localhost:port"` with a
///   non-zero port, and no `host:port` appears under two names
///
/// Rules for `wal`:
///
/// - `lba` is a power of two in `[1 KiB, 1 MiB]` and divides 1 MiB exactly
/// - `buffers >= 4` (a current buffer, a free buffer, and room for the
///   bring-tail's flush-then-append)
/// - `1 <= hosts <= 256` (`host_idx: u8` bounds it)
/// - `host_index < hosts`
/// - `dir` is non-empty, and so is `device` in PMEM mode
/// - `dir` carries no `"` and no `\`: the registry embeds it verbatim in JSONL
///
/// Rules for `snapshots`:
///
/// - `interval > 0`
/// - `size_barrier >= 1 MiB`
/// - `1 <= slots <= 65535` (the mark's `new_wal_buffer_idx: u16` bounds it)
/// - `registry_keep >= 1`
///
/// Rules for `cluster`, present exactly when `wal.hosts() > 1`:
///
/// - `peer_port > 0` and `peer_port != port`
/// - `peers.len == wal.hosts()`
/// - `peers[host_index]` is empty
/// - every other entry is non-empty and a parseable IPv4 address or
///   `localhost`
/// - no two peer entries name the same address
/// - `reorder_window` is a power of two in `[2, 65535]`
/// - `1 <= inflight_frames <= reorder_window`
/// - `handshake_slots >= 1`
/// - `isolation_window_ms` is above `pulse_timeout`
///
/// Rules for `index_cores`:
///
/// - every core is less than `cpu_cores`
/// - no core repeats
/// - the expanded length matches `indexes`
pub fn Manager() type {
    comptime {
        validate(canonical, check_cpu_cores) catch |err| {
            @compileError("canonical Config is invalid: " ++ @errorName(err));
        };
    }

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        io: std.Io,
        cpu_cores: u16,

        /// Receives parse diagnostics. `null` renders them to stderr.
        printer: ?siggy.Printer = null,

        /// Backs every value handed out by `fromText` and `fromFile`. One
        /// arena for the manager's lifetime keeps earlier configs valid.
        arena: std.heap.ArenaAllocator,

        pub fn init(allocator: std.mem.Allocator, io: std.Io, cpu_cores: u16) Self {
            return .{
                .allocator = allocator,
                .io = io,
                .cpu_cores = cpu_cores,
                .arena = .init(allocator),
            };
        }

        /// Releases the arena and with it every `Config` produced so far.
        /// Those values must not be used afterwards.
        pub fn deinit(self: *Self) void {
            self.arena.deinit();
            self.* = undefined;
        }

        /// Parses the given siggy text into a `Config`.
        ///
        /// The returned value borrows from the manager's arena, so `bind`, the
        /// masks and a `.file` logging path stay valid until `deinit`. The
        /// source text itself is only borrowed for the duration of the call.
        pub fn fromText(self: *Self, data: []const u8) ParseError!Config {
            var parser: ConfigParser = undefined;
            try parser.init(self.allocator, self.arena.allocator(), self.printer);

            const config = parser.parse(data) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.MissingField => return error.MissingField,
                else => return error.ParseSiggy,
            };

            try validate(config, self.cpu_cores);
            try validateCompensatorAddresses(config.compensators, self.allocator);
            return config;
        }

        /// Reads the file at `path` and parses it with `fromText`.
        pub fn fromFile(self: *Self, path: []const u8) (ParseError || std.Io.Dir.ReadFileAllocError)!Config {
            const data = try std.Io.Dir.readFileAlloc(
                std.Io.Dir.cwd(),
                self.io,
                path,
                self.allocator,
                .limited(max_config_bytes),
            );
            defer self.allocator.free(data);
            return self.fromText(data);
        }

        /// Renders the default document as siggy text. The caller owns the
        /// result and frees it with the manager's allocator.
        pub fn default(self: *Self) std.mem.Allocator.Error![]const u8 {
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();

            var parser: ConfigParser = undefined;
            try parser.init(self.allocator, scratch.allocator(), self.printer);

            const text = parser.stringify(canonical);
            if (parser.diagnostic != null) return error.OutOfMemory;

            return self.allocator.dupe(u8, text);
        }
    };
}

/// Upper bound for a configuration document, in bytes.
const max_config_bytes: usize = 32768;

/// Validates a parsed config against a CPU count. No allocation, so the same
/// function serves the comptime default check and the runtime `fromText`.
pub fn validate(config: Config, cpu_cores: u16) ParseError!void {
    if (config.port == 0) return error.InvalidPort;

    if (config.indexes == 0 or config.indexes > cpu_cores) {
        return error.InvalidIndexes;
    }
    if (config.elephants == 0) return error.InvalidElephants;

    // The subjects are the front, every index and every elephant; the sum is
    // counted wide so it is checked before anything narrows it to `u16`.
    const subjects: u32 = 1 + @as(u32, config.indexes) + config.elephants;
    if (subjects > max_threads) return error.InvalidThreadCount;

    if (config.queue_depth == 0 or !std.math.isPowerOfTwo(config.queue_depth)) {
        return error.InvalidQueueDepth;
    }
    if (config.init_timeout.value() <= 0) return error.InvalidInitTimeout;
    if (config.shutdown_timeout.value() <= 0) return error.InvalidShutdownTimeout;

    // The pool carries every pending client handoff plus the peer handshake
    // slots the front keeps in flight.
    const handshakes: u32 = if (config.cluster) |cluster| cluster.handshake_slots else 0;
    if (config.cross_task_slots == 0 or
        !std.math.isPowerOfTwo(config.cross_task_slots) or
        config.cross_task_slots < config.pendingHandoffs() + handshakes)
    {
        return error.InvalidCrossTaskSlots;
    }

    if (config.accept_backlog == 0 or !std.math.isPowerOfTwo(config.accept_backlog)) {
        return error.InvalidAcceptBacklog;
    }
    if (config.pendingHandoffs() > config.accept_backlog) {
        return error.InvalidPendingHandoffs;
    }

    if (config.ring_ops_exponent < 4 or config.ring_ops_exponent > 14) {
        return error.InvalidRingOpsExponent;
    }
    if (config.base_interval < 1) return error.InvalidBaseInterval;
    if (config.isolation_window_ms.value() <= 0) return error.InvalidIsolationWindow;
    if (config.compensation_delay.value() <= 0) return error.InvalidCompensationDelay;
    if (config.inflight_timeout_ticks < 1) return error.InvalidInflightTimeoutTicks;

    if (config.client_handshake_timeout.value() <= 0) {
        return error.InvalidClientHandshakeTimeout;
    }
    if (config.shard_ping_timeout.value() <= 0) return error.InvalidShardPingTimeout;
    if (config.shard_pulse_timeout.value() <= 0) return error.InvalidShardPulseTimeout;
    if ((config.session_max_bytes.value64() catch 0) == 0) return error.InvalidSessionMaxBytes;
    if (config.compensator_delay.value() <= 0) return error.InvalidCompensatorDelay;
    if (config.compensator_metrics_stale.value() <= 0) {
        return error.InvalidCompensatorMetricsStale;
    }
    // `0` attempts means "no limit", and every other `u32` is a valid budget,
    // so `InvalidCompensationMaxAttempts` has no reachable value here; it stays
    // in the error set because the rule set is spelled out.
    if (config.compensation_max_retransmits < 1) {
        return error.InvalidCompensationMaxRetransmits;
    }
    if (config.compensation_ack_timeout.value() <= 0) {
        return error.InvalidCompensationAckTimeout;
    }
    if (config.max_client_conns < 1) return error.InvalidMaxClientConns;
    if (config.compensator_dials < 1) return error.InvalidCompensatorDials;

    try validateCompensators(config.compensators);
    try validateWal(config.wal, config.host_index);
    try validateSnapshots(config.snapshots);
    try validateCluster(config);

    try validateCores(
        config.index_cores.cores,
        config.indexes,
        cpu_cores,
        error.InvalidIndexCoresMask,
    );
}

/// The 1 MiB WAL block every `lba` has to divide.
const wal_block: u32 = 1 << 20;

/// Compensator rules that need no allocation: the table size, the names, the
/// address count under a name, and the policy ranges. `decode` has already
/// sorted the entries, so duplicate names show up as a non-ascending pair.
/// No allocation, so it serves both the comptime check and `fromText`.
pub fn validateCompensators(compensators: Compensators) ParseError!void {
    if (compensators.entries.len > state.MAX_COMPENSATORS) {
        return error.InvalidCompensators;
    }

    for (compensators.entries, 0..) |entry, idx| {
        if (entry.name.len == 0 or entry.name.len > state.MAX_COMPENSATOR_NAME) {
            return error.InvalidCompensatorName;
        }
        if (idx > 0 and
            std.mem.order(u8, compensators.entries[idx - 1].name, entry.name) != .lt)
        {
            return error.InvalidCompensatorName;
        }

        if (entry.id == 0) return error.InvalidCompensatorId;
        for (compensators.entries[0..idx]) |previous| {
            if (previous.id == entry.id) return error.InvalidCompensatorDuplicateId;
        }

        if (entry.conns.len == 0 or entry.conns.len > state.MAX_COMPENSATOR_ADDRS) {
            return error.InvalidCompensatorConns;
        }

        if (!validThresholds(entry.policy.yellow, entry.policy.red)) {
            return error.InvalidCompensatorPolicy;
        }
    }
}

/// `0 <= yellow < red <= 1` on every parameter, and no NaN.
fn validThresholds(yellow: state.Thresholds, red: state.Thresholds) bool {
    return validBand(yellow.cpu, red.cpu) and
        validBand(yellow.io, red.io) and
        validBand(yellow.mem, red.mem);
}

fn validBand(yellow: f32, red: f32) bool {
    if (std.math.isNan(yellow) or std.math.isNan(red)) return false;
    return yellow >= 0 and yellow < red and red <= 1;
}

/// WAL rules: the battery geometry the whole write path is built on, plus the
/// host slot the index group addresses. No allocation, so it serves both the
/// comptime check and the runtime `fromText`.
fn validateWal(wal: Wal, host_index: u16) ParseError!void {
    const lba = wal.lba();
    // A power of two of at least a page: the WAL leaf is read directly, and a
    // buffer narrower than a page cannot make every tail read page-aligned.
    if (lba < 4096 or lba > wal_block or !std.math.isPowerOfTwo(lba) or wal_block % lba != 0) {
        return error.InvalidLba;
    }
    if (wal.buffers() < 4) return error.InvalidBuffers;
    if (wal.hosts() < 1 or wal.hosts() > 256) return error.InvalidHosts;
    if (host_index >= wal.hosts()) return error.InvalidHostIndex;
    // The registry embeds these paths verbatim in JSONL, so a quote or a
    // backslash would make every line unparseable.
    if (wal.dir().len == 0 or
        std.mem.indexOfScalar(u8, wal.dir(), '"') != null or
        std.mem.indexOfScalar(u8, wal.dir(), '\\') != null)
    {
        return error.InvalidWalDir;
    }
    switch (wal) {
        .shmem => |shmem| {
            // The sidecar lives beside the battery, so the path cannot depend on
            // the process's working directory.
            if (shmem.shm.len == 0 or !std.fs.path.isAbsolute(shmem.shm)) {
                return error.InvalidWalShm;
            }
            if (std.mem.indexOfScalar(u8, shmem.shm, '"') != null or
                std.mem.indexOfScalar(u8, shmem.shm, '\\') != null)
            {
                return error.InvalidWalShm;
            }
        },
        .pmem => |pmem| if (pmem.device.len == 0) return error.InvalidWalDevice,
    }
}

/// Snapshot procedure rules: the ticker period, the size bar, the process-wide
/// slot bound and the registry compaction knob. No allocation, so it serves
/// both the comptime check and the runtime `fromText`.
fn validateSnapshots(snapshots: Snapshots) ParseError!void {
    if (snapshots.interval.value() <= 0) return error.InvalidSnapshotInterval;
    if (snapshots.size_barrier.value() < 1024 * 1024) return error.InvalidSizeBarrier;
    if (snapshots.slots < 1 or snapshots.slots > 65535) return error.InvalidSnapshotSlots;
    if (snapshots.registry_keep < 1) return error.InvalidRegistryKeep;
}

/// Cluster transport rules: the peer endpoint, the replication-group sized
/// peer table and the link geometry. The block is present exactly when the
/// group spans more than one host. No allocation, so it serves both the
/// comptime check and the runtime `fromText`.
fn validateCluster(config: Config) ParseError!void {
    const hosts = config.wal.hosts();
    const cluster = config.cluster orelse {
        if (hosts > 1) return error.InvalidClusterMode;
        return;
    };
    if (hosts == 1) return error.InvalidClusterMode;

    if (cluster.peer_port == 0 or cluster.peer_port == config.port) {
        return error.InvalidPeerPort;
    }
    if (cluster.peers.len != @as(usize, hosts)) return error.InvalidPeerCount;

    const own = config.host_index;
    if (cluster.peers[own].len != 0) return error.InvalidOwnPeer;

    var parsed: [256]std.Io.net.Ip4Address = undefined;
    for (cluster.peers, 0..) |peer, idx| {
        if (idx == own) continue;
        parsed[idx] = parsePeerAddress(peer) orelse return error.InvalidPeerAddress;
        for (0..idx) |earlier| {
            if (earlier == own) continue;
            if (std.mem.eql(u8, &parsed[earlier].bytes, &parsed[idx].bytes)) {
                return error.InvalidPeerDuplicate;
            }
        }
    }

    if (cluster.reorder_window < 2 or
        !std.math.isPowerOfTwo(cluster.reorder_window))
    {
        return error.InvalidReorderWindow;
    }
    if (cluster.inflight_frames < 1 or
        cluster.inflight_frames > cluster.reorder_window)
    {
        return error.InvalidInflightFrames;
    }
    if (cluster.handshake_slots < 1) return error.InvalidHandshakeSlots;
    if (config.isolation_window_ms.value() <= cluster.pulse_timeout.value()) {
        return error.InvalidIsolationWindow;
    }
}

/// Parses one peer table entry: an IPv4 literal, or `localhost` folded to the
/// loopback address the listener itself accepts.
fn parsePeerAddress(text: []const u8) ?std.Io.net.Ip4Address {
    if (std.mem.eql(u8, text, "localhost")) {
        return std.Io.net.Ip4Address.loopback(0);
    }
    return std.Io.net.Ip4Address.parse(text, 0) catch null;
}

/// Parses one `"host:port"` compensator address. The host is an IPv4 literal
/// or `localhost`; the port is non-zero.
fn parseNetworkAddr(text: []const u8) ?state.NetworkAddr {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return null;
    const host = text[0..colon];
    if (parsePeerAddress(host) == null) return null;
    const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return null;
    if (port == 0) return null;
    return .{ .host = host, .port = port };
}

/// The registry rules that need allocation: every configured address parses,
/// and one `host:port` cannot serve two names, or a connection could not be
/// attributed. The same host under two names on different ports is two
/// services and stays legal. Called from `fromText`, so the comptime check of
/// the default document stays allocation-free.
fn validateCompensatorAddresses(
    compensators: Compensators,
    allocator: std.mem.Allocator,
) ParseError!void {
    const Key = struct { host: [4]u8, port: u16 };

    var owner: std.AutoHashMapUnmanaged(Key, []const u8) = .empty;
    defer owner.deinit(allocator);

    for (compensators.entries) |entry| {
        for (entry.conns) |addr| {
            const parsed = parsePeerAddress(addr.host) orelse return error.InvalidCompensatorConns;
            const key: Key = .{ .host = parsed.bytes, .port = addr.port };
            const slot = try owner.getOrPut(allocator, key);
            if (slot.found_existing) {
                if (!std.mem.eql(u8, slot.value_ptr.*, entry.name)) {
                    return error.InvalidCompensatorDuplicateAddress;
                }
                continue;
            }
            slot.value_ptr.* = entry.name;
        }
    }
}

/// Checks a single core set: bounds, uniqueness and expanded length.
fn validateCores(
    cores: []const u16,
    expected: u16,
    cpu_cores: u16,
    err: ParseError,
) ParseError!void {
    if (cores.len != @as(usize, expected)) return err;

    for (cores, 0..) |core, i| {
        if (core >= cpu_cores) return err;
        for (cores[0..i]) |prev| {
            if (prev == core) return err;
        }
    }
}

const testing = std.testing;
const ManagerType = Manager();

/// Tests expect parse failures; keep their diagnostics out of the output.
fn silentPrinter(allocator: std.mem.Allocator, diag: *siggy.Diagnostics) anyerror!void {
    _ = allocator;
    _ = diag;
}

pub fn testManagerWithCores(cpu_cores: u16) ManagerType {
    var manager = ManagerType.init(testing.allocator, testing.io, cpu_cores);
    manager.printer = silentPrinter;
    return manager;
}

pub fn testManager() ManagerType {
    return testManagerWithCores(test_cpu_count);
}

/// `wal` is a required key, so every test document carries it; prepending the
/// block keeps the text of each test focused on the rule it exercises.
pub const wal_doc = "wal = shmem { dir = \"wal\" shm = \"/dev/shm/mpy6a.cfg\" }\n";

/// The three-host group of the §6 example, dialing from host 0.
pub const cluster_doc = "wal = shmem { dir = \"wal\" shm = \"/dev/shm/mpy6a.cfg\" hosts = 3 }\nhost_index = 0\n";

/// The `compensators` block of the design's §10 example, with the names in the
/// wrong order on purpose: the decoder canonicalizes by name.
pub const compensators_doc =
    \\compensators = fixed {
    \\  viper = {
    \\    id = 2
    \\    conns = fixed { "10.0.0.2:60009" "10.0.0.3:60009" }
    \\    policy = { yellow = { cpu = 0.5 mem = 0.5 io = 0.5 } red = { cpu = 0.7 mem = 0.7 io = 0.7 } }
    \\  }
    \\  marker = {
    \\    id = 1
    \\    conns = fixed { "10.0.0.1:60009" }
    \\    policy = { yellow = { cpu = 0.2 mem = 0.2 io = 0.2 } red = { cpu = 0.9 mem = 0.9 io = 0.9 } }
    \\    backpressure = ignore_red
    \\  }
    \\}
;

/// The digest a controller derives from a parsed block, exactly as
/// `Controller.init` does.
pub fn digestOf(compensators: Compensators) [32]u8 {
    var endpoints: [state.MAX_COMPENSATORS]state.CompensatorEndpoint = undefined;
    for (compensators.entries, 0..) |entry, idx| {
        endpoints[idx] = .{
            .name = entry.name,
            .id = entry.id,
            .addrs = entry.conns,
            .yellow = entry.policy.yellow,
            .red = entry.policy.red,
            .backpressure = entry.backpressure,
        };
    }
    return state.digestCompensators(endpoints[0..compensators.entries.len]);
}

comptime {
    if (@import("builtin").is_test) {
        @import("config_test.zig").run(@This());
    }
}
