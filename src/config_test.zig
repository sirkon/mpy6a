//! Tests for `config.zig`.
//!
//! The file under test pulls these in through its include hook, so
//! `zig build test` reaches them without this file being a test root of its own.

const std = @import("std");
const siggy = @import("siggy");
const zunit = @import("zunit");
const state = @import("state.zig");

const file = @import("config.zig");
const testing = std.testing;

/// Pulls every test in this file into the binary that compiles the file
/// under test. The argument is that file's container, which is what makes
/// the coupling explicit on both sides.
pub fn run(comptime root: type) void {
    _ = root;
}

test "core masks accept blocks of cores and ranges" {
    var manager = file.testManager();
    defer manager.deinit();

    const text = file.wal_doc ++
        \\indexes = 2
        \\index_cores = { 4, 5 }
    ;
    const config = try manager.fromText(text);

    try testing.expectEqualSlices(u16, &.{ 4, 5 }, config.index_cores.cores);
}

test "core masks serialize back into a compressed core block" {
    const text = try (file.CoresMask{ .cores = &.{ 9, 0, 1, 2, 4, 5, 6, 7, 8 } }).encode(testing.allocator);
    defer testing.allocator.free(text);

    try testing.expectEqualStrings("{ 0 1 2 4..9 }", text);
}

test "core masks normalize order and duplicates" {
    var manager = file.testManager();
    defer manager.deinit();

    const config = try manager.fromText(file.wal_doc ++
        \\indexes = 2
        \\index_cores = { 5 4 4..5 }
    );

    try testing.expectEqualSlices(u16, &.{ 4, 5 }, config.index_cores.cores);
}

test "scalar rules are enforced" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(error.InvalidPort, manager.fromText(file.wal_doc ++ "port = 0"));

    // Malformed masks are parse errors, not validation errors.
    try testing.expectError(
        error.ParseSiggy,
        manager.fromText(file.wal_doc ++ "indexes = 2\nindex_cores = { 5..3 }"),
    );
    try testing.expectError(
        error.ParseSiggy,
        manager.fromText(file.wal_doc ++ "indexes = 2\nindex_cores = { abc }"),
    );
    try testing.expectError(
        error.ParseSiggy,
        manager.fromText(file.wal_doc ++ "indexes = 2\nindex_cores = { 70000 }"),
    );

    // Elephants are not tied to the core count, only to the thread bound.
    try testing.expectError(
        error.InvalidElephants,
        manager.fromText(file.wal_doc ++ "elephants = 0"),
    );
}

test "indexes accepts three on a four-core host" {
    var manager = file.testManagerWithCores(4);
    defer manager.deinit();

    const config = try manager.fromText(file.wal_doc ++
        \\indexes = 3
        \\index_cores = { 1 2 3 }
    );
    try testing.expectEqual(@as(u16, 3), config.indexes);
}

test "indexes accepts the whole core count" {
    var manager = file.testManagerWithCores(4);
    defer manager.deinit();

    const config = try manager.fromText(file.wal_doc ++
        \\indexes = 4
        \\index_cores = { 0..3 }
    );
    try testing.expectEqual(@as(u16, 4), config.indexes);
}

test "indexes above the core count is refused" {
    var manager = file.testManagerWithCores(4);
    defer manager.deinit();

    try testing.expectError(
        error.InvalidIndexes,
        manager.fromText(file.wal_doc ++ "indexes = 5"),
    );
    try testing.expectError(
        error.InvalidIndexes,
        manager.fromText(file.wal_doc ++ "indexes = 0"),
    );
}

test "index_cores is required and matched to indexes" {
    var manager = file.testManager();
    defer manager.deinit();

    // Without the key the default set is used, and it fits four indexes.
    const defaults = try manager.fromText(file.wal_doc ++ "indexes = 4");
    try testing.expectEqualSlices(u16, &.{ 4, 5, 6, 7 }, defaults.index_cores.cores);
    try testing.expectError(
        error.InvalidIndexCoresMask,
        manager.fromText(file.wal_doc ++ "indexes = 3"),
    );

    // The expanded length has to match the index count.
    try testing.expectError(
        error.InvalidIndexCoresMask,
        manager.fromText(file.wal_doc ++ "indexes = 2\nindex_cores = { 4 }"),
    );

    // Cores must exist on the host.
    try testing.expectError(
        error.InvalidIndexCoresMask,
        manager.fromText(file.wal_doc ++ "indexes = 2\nindex_cores = { 8..9 }"),
    );
}

test "the thread bound covers the front, indexes and elephants" {
    var manager = file.testManager();
    defer manager.deinit();

    // `1 + 1 + 4094` is exactly the bound.
    const edge = try manager.fromText(file.wal_doc ++
        \\indexes = 1
        \\index_cores = { 0 }
        \\elephants = 4094
    );
    try testing.expectEqual(@as(u16, 4094), edge.elephants);

    try testing.expectError(
        error.InvalidThreadCount,
        manager.fromText(file.wal_doc ++
            \\indexes = 1
            \\index_cores = { 0 }
            \\elephants = 4095
        ),
    );
}

test "pending_handoffs defaults to accept_backlog" {
    var manager = file.testManager();
    defer manager.deinit();

    const defaults = try manager.fromText(file.wal_doc);
    try testing.expectEqual(@as(u32, 0), defaults.pending_handoffs);
    try testing.expectEqual(defaults.accept_backlog, defaults.pendingHandoffs());

    const tuned = try manager.fromText(file.wal_doc ++ "pending_handoffs = 64");
    try testing.expectEqual(@as(u32, 64), tuned.pendingHandoffs());

    const backlog = try manager.fromText(file.wal_doc ++ "accept_backlog = 512");
    try testing.expectEqual(@as(u32, 512), backlog.pendingHandoffs());
}

test "pending_handoffs above accept_backlog is refused" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(
        error.InvalidPendingHandoffs,
        manager.fromText(file.wal_doc ++ "pending_handoffs = 2048"),
    );
    try testing.expectError(
        error.InvalidPendingHandoffs,
        manager.fromText(file.wal_doc ++ "accept_backlog = 512\npending_handoffs = 1024"),
    );
}

test "cross_task_slots must cover handoffs and handshakes" {
    var manager = file.testManager();
    defer manager.deinit();

    // The pending client handoffs alone.
    try testing.expectError(
        error.InvalidCrossTaskSlots,
        manager.fromText(file.wal_doc ++ "cross_task_slots = 64\npending_handoffs = 128"),
    );
    // Plus the peer handshake slots once the group spans hosts.
    try testing.expectError(
        error.InvalidCrossTaskSlots,
        manager.fromText(file.cluster_doc ++
            \\cluster = { peer_port = 7001 peers = { "" "10.0.0.2" "10.0.0.3" } }
            \\pending_handoffs = 1
            \\cross_task_slots = 64
        ),
    );
}

test "the removed front keys are parse errors" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(error.ParseSiggy, manager.fromText(file.wal_doc ++ "fronts = 2"));
    try testing.expectError(
        error.ParseSiggy,
        manager.fromText(file.wal_doc ++ "front_cores = { 2 3 }"),
    );
}

test "a config with index_inbox_capacity is a parse error" {
    var manager = file.testManager();
    defer manager.deinit();

    // The index no longer has an inbound queue, so the key that sized it is
    // gone from the document instead of being silently accepted.
    try testing.expectError(
        error.ParseSiggy,
        manager.fromText(file.wal_doc ++ "index_inbox_capacity = 1024"),
    );
}

test "malformed documents are reported as parse errors" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(error.ParseSiggy, manager.fromText(file.wal_doc ++ "frobnicate = 1"));
    try testing.expectError(error.ParseSiggy, manager.fromText(file.wal_doc ++ "port = 1\nport = 2"));
    try testing.expectError(error.ParseSiggy, manager.fromText(file.wal_doc ++ "port = 1, bind = \"x\""));
    try testing.expectError(error.ParseSiggy, manager.fromText(file.wal_doc ++ ".port = 1"));
}

test "the wal block is a required key" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(error.MissingField, manager.fromText("port = 7000"));
    try testing.expectError(
        error.MissingField,
        manager.fromText("port = 7000\nwal = shmem { buffers = 8 }"),
    );
    try testing.expectError(
        error.MissingField,
        manager.fromText("port = 7000\nwal = pmem { dir = \"wal\" }"),
    );
}

test "the dev document parses" {
    var manager = file.testManager();
    defer manager.deinit();

    const dev =
        \\bind = "localhost"
        \\port = 60006
        \\indexes = 4
        \\index_cores = { 4..7 }
        \\elephants = 1
        \\host_index = 0
        \\logging = { method = pretty { dark } pool_capacity = 1024 pool_frame_size = 512 }
        \\queue_depth = 4096
        \\init_timeout = 8s
        \\shutdown_timeout = 8s
        \\cross_task_slots = 4096
        \\accept_backlog = 1024
        \\pending_handoffs = 256
        \\sqpoll_threads = 1
        \\ring_slots_capacity = 4096
        \\wal = shmem { dir = "wal" shm = "/dev/shm/mpy6a.cfg" buffers = 32 hosts = 1 lba = 4KiB }
        \\snapshots = { interval = 60s size_barrier = 256MiB slots = 8 registry_keep = 8 }
    ;
    const config = try manager.fromText(dev);

    try testing.expect(config.wal == .shmem);
    try testing.expectEqualStrings("wal", config.wal.dir());
    try testing.expectEqual(@as(u32, 32), config.wal.buffers());
    try testing.expectEqual(@as(u32, 1), config.wal.hosts());
    try testing.expectEqual(@as(u32, 4096), config.wal.lba());
    try testing.expectEqual(@as(u32, 512), config.logging.frameSize());
    try testing.expectEqual(60 * std.time.ns_per_s, config.snapshots.interval.value());
    try testing.expectEqual(@as(u128, 268435456), config.snapshots.size_barrier.value());
    try testing.expectEqual(@as(u32, 8), config.snapshots.slots);
    try testing.expectEqual(@as(u32, 8), config.snapshots.registry_keep);
    try testing.expectEqual(@as(u16, 4), config.indexes);
    try testing.expectEqual(@as(u32, 256), config.pendingHandoffs());
}

test "wal geometry defaults to the documented values" {
    var manager = file.testManager();
    defer manager.deinit();

    const shmem = try manager.fromText("wal = shmem { dir = \"wal\" shm = \"/dev/shm/mpy6a.cfg\" }");
    try testing.expect(shmem.wal == .shmem);
    try testing.expectEqual(@as(u32, 32), shmem.wal.buffers());
    try testing.expectEqual(@as(u32, 1), shmem.wal.hosts());
    try testing.expectEqual(@as(u32, 4096), shmem.wal.lba());

    const pmem = try manager.fromText("wal = pmem { dir = \"wal\" device = \"/dev/dax0.0\" lba = 4KiB }");
    try testing.expect(std.meta.activeTag(pmem.wal) == .pmem);
    try testing.expectEqualStrings("/dev/dax0.0", pmem.wal.pmem.device);
    try testing.expectEqual(@as(u32, 32), pmem.wal.buffers());
    try testing.expectEqual(@as(u32, 4096), pmem.wal.lba());
}

test "wal rules are enforced" {
    var manager = file.testManager();
    defer manager.deinit();

    // lba: power of two, inside [4 KiB, 1 MiB], dividing a block exactly.
    try testing.expectError(
        error.InvalidLba,
        manager.fromText("wal = shmem { dir = \"wal\" lba = 0KiB }"),
    );
    try testing.expectError(
        error.InvalidLba,
        manager.fromText("wal = shmem { dir = \"wal\" lba = 3KiB }"),
    );
    try testing.expectError(
        error.InvalidLba,
        manager.fromText("wal = shmem { dir = \"wal\" lba = 2048KiB }"),
    );
    // A bare count below one KiB is not a whole kibibyte: the parser refuses it.
    try testing.expectError(
        error.ParseSiggy,
        manager.fromText("wal = shmem { dir = \"wal\" lba = 512 }"),
    );

    // A file's ring keeps at least four buffers: a current one, a free one,
    // and room for the bring-tail's flush-then-append.
    try testing.expectError(
        error.InvalidBuffers,
        manager.fromText("wal = shmem { dir = \"wal\" buffers = 1 }"),
    );
    try testing.expectError(
        error.InvalidBuffers,
        manager.fromText("wal = shmem { dir = \"wal\" buffers = 3 }"),
    );
    _ = try manager.fromText("wal = shmem { dir = \"wal\" shm = \"/dev/shm/mpy6a.cfg\" buffers = 4 }");

    // host_idx is a u8, so a group cannot be wider than 256.
    try testing.expectError(
        error.InvalidHosts,
        manager.fromText("wal = shmem { dir = \"wal\" hosts = 257 }"),
    );
    try testing.expectError(
        error.InvalidHosts,
        manager.fromText("wal = shmem { dir = \"wal\" hosts = 0 }"),
    );

    // This bounds the own host slot, previously checked ad hoc in index.zig.
    try testing.expectError(
        error.InvalidHostIndex,
        manager.fromText("wal = shmem { dir = \"wal\" hosts = 1 }\nhost_index = 1"),
    );

    try testing.expectError(
        error.InvalidWalDir,
        manager.fromText("wal = shmem { dir = \"\" }"),
    );
    // The registry embeds the directory verbatim in JSONL.
    try testing.expectError(
        error.InvalidWalDir,
        manager.fromText("wal = shmem { dir = \"wa\\\"l\" }"),
    );
    try testing.expectError(
        error.InvalidWalDir,
        manager.fromText("wal = shmem { dir = \"wa\\\\l\" }"),
    );
    // A buffer narrower than a page cannot keep every direct read aligned.
    try testing.expectError(
        error.InvalidLba,
        manager.fromText("wal = shmem { dir = \"wal\" shm = \"/dev/shm/x\" lba = 1KiB }"),
    );

    // The battery path is absolute and JSONL-safe: the sidecar sits beside it.
    try testing.expectError(
        error.InvalidWalShm,
        manager.fromText("wal = shmem { dir = \"wal\" }"),
    );
    try testing.expectError(
        error.InvalidWalShm,
        manager.fromText("wal = shmem { dir = \"wal\" shm = \"shm\" }"),
    );
    try testing.expectError(
        error.InvalidWalShm,
        manager.fromText("wal = shmem { dir = \"wal\" shm = \"/dev/shm/wa\\\"l\" }"),
    );
    try testing.expectError(
        error.InvalidWalShm,
        manager.fromText("wal = shmem { dir = \"wal\" shm = \"/dev/shm/wa\\\\l\" }"),
    );

    try testing.expectError(
        error.InvalidWalDevice,
        manager.fromText("wal = pmem { dir = \"wal\" device = \"\" }"),
    );
}

test "snapshots default to the documented values and accept every key" {
    var manager = file.testManager();
    defer manager.deinit();

    const defaults = try manager.fromText(file.wal_doc);
    try testing.expectEqual(60 * std.time.ns_per_s, defaults.snapshots.interval.value());
    try testing.expectEqual(@as(u128, 268435456), defaults.snapshots.size_barrier.value());
    try testing.expectEqual(@as(u32, 8), defaults.snapshots.slots);
    try testing.expectEqual(@as(u32, 8), defaults.snapshots.registry_keep);

    const tuned = try manager.fromText(file.wal_doc ++
        \\snapshots = { interval = 5s size_barrier = 4MiB slots = 16 registry_keep = 2 }
    );
    try testing.expectEqual(5 * std.time.ns_per_s, tuned.snapshots.interval.value());
    try testing.expectEqual(@as(u128, 4194304), tuned.snapshots.size_barrier.value());
    try testing.expectEqual(@as(u32, 16), tuned.snapshots.slots);
    try testing.expectEqual(@as(u32, 2), tuned.snapshots.registry_keep);

    const partial = try manager.fromText(file.wal_doc ++
        \\snapshots = { slots = 2 }
    );
    try testing.expectEqual(@as(u32, 2), partial.snapshots.slots);
    try testing.expectEqual(60 * std.time.ns_per_s, partial.snapshots.interval.value());
}

test "snapshot rules are enforced" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(
        error.InvalidSnapshotInterval,
        manager.fromText(file.wal_doc ++ "snapshots = { interval = 0s }"),
    );
    try testing.expectError(
        error.InvalidSizeBarrier,
        manager.fromText(file.wal_doc ++ "snapshots = { size_barrier = 0 }"),
    );
    // The mark's `new_wal_buffer_idx: u16` bounds the slot pool.
    try testing.expectError(
        error.InvalidSnapshotSlots,
        manager.fromText(file.wal_doc ++ "snapshots = { slots = 0 }"),
    );
    try testing.expectError(
        error.InvalidSnapshotSlots,
        manager.fromText(file.wal_doc ++ "snapshots = { slots = 65536 }"),
    );
    try testing.expectError(
        error.InvalidRegistryKeep,
        manager.fromText(file.wal_doc ++ "snapshots = { registry_keep = 0 }"),
    );

    const edge = try manager.fromText(file.wal_doc ++ "snapshots = { slots = 65535 }");
    try testing.expectEqual(@as(u32, 65535), edge.snapshots.slots);
}

test "cluster accepts the three-host example" {
    var manager = file.testManager();
    defer manager.deinit();

    const config = try manager.fromText(file.cluster_doc ++
        \\cluster = { peer_port = 7001 peers = { "" "10.0.0.2" "10.0.0.3" } }
    );

    const cluster = config.cluster orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 7001), cluster.peer_port);
    try testing.expectEqual(@as(usize, 3), cluster.peers.len);
    try testing.expectEqualStrings("", cluster.peers[0]);
    try testing.expectEqualStrings("10.0.0.2", cluster.peers[1]);
    try testing.expectEqualStrings("10.0.0.3", cluster.peers[2]);
    try testing.expectEqual(@as(u16, 16), cluster.reorder_window);
    try testing.expectEqual(@as(u16, 8), cluster.inflight_frames);
    try testing.expectEqual(@as(u16, 64), cluster.handshake_slots);
    try testing.expectEqual(5 * std.time.ns_per_s, cluster.handshake_timeout.value());
    try testing.expectEqual(std.time.ns_per_s, cluster.pulse_timeout.value());
    try testing.expectEqual(5 * std.time.ns_per_s, cluster.keepalive_interval.value());

    // Any slot may be the own one.
    const peer = try manager.fromText(
        "wal = shmem { dir = \"wal\" shm = \"/dev/shm/mpy6a.cfg\" hosts = 3 }\nhost_index = 1\n" ++
            "cluster = { peer_port = 7001 peers = { \"10.0.0.1\" \"\" \"10.0.0.3\" } }",
    );
    try testing.expectEqualStrings("", peer.cluster.?.peers[1]);

    // Every key is tunable.
    const tuned = try manager.fromText(file.cluster_doc ++
        \\cluster = { peer_port = 7001 peers = { "" "10.0.0.2" "10.0.0.3" }
        \\    reorder_window = 32 inflight_frames = 16 handshake_slots = 4
        \\    handshake_timeout = 2s pulse_timeout = 2s keepalive_interval = 10s }
        \\isolation_window_ms = 2500ms
    );
    const geometry = tuned.cluster.?;
    try testing.expectEqual(@as(u16, 32), geometry.reorder_window);
    try testing.expectEqual(@as(u16, 16), geometry.inflight_frames);
    try testing.expectEqual(@as(u16, 4), geometry.handshake_slots);
    try testing.expectEqual(2 * std.time.ns_per_s, geometry.handshake_timeout.value());
    try testing.expectEqual(2 * std.time.ns_per_s, geometry.pulse_timeout.value());
    try testing.expectEqual(10 * std.time.ns_per_s, geometry.keepalive_interval.value());
    try testing.expectEqual(2500 * std.time.ns_per_ms, tuned.isolation_window_ms.value());

    // A single-host group carries no block.
    const solo = try manager.fromText(file.wal_doc);
    try testing.expect(solo.cluster == null);
}

test "cluster rules are enforced" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(
        error.InvalidPeerPort,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 0 peers = { \"\" \"10.0.0.2\" \"10.0.0.3\" } }"),
    );
    // The peer endpoint must not collide with the client one.
    try testing.expectError(
        error.InvalidPeerPort,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 60006 peers = { \"\" \"10.0.0.2\" \"10.0.0.3\" } }"),
    );
    // The peer table has one slot per host.
    try testing.expectError(
        error.InvalidPeerCount,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"10.0.0.2\" } }"),
    );
    // The own slot stays empty.
    try testing.expectError(
        error.InvalidOwnPeer,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"10.0.0.1\" \"10.0.0.2\" \"10.0.0.3\" } }"),
    );
    // Every other entry is present and parseable.
    try testing.expectError(
        error.InvalidPeerAddress,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"\" \"10.0.0.3\" } }"),
    );
    try testing.expectError(
        error.InvalidPeerAddress,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"host-two\" \"10.0.0.3\" } }"),
    );
    // Duplicates are rejected, including aliases of one loopback address.
    try testing.expectError(
        error.InvalidPeerDuplicate,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"10.0.0.2\" \"10.0.0.2\" } }"),
    );
    try testing.expectError(
        error.InvalidPeerDuplicate,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"localhost\" \"localhost\" } }"),
    );
    // The reorder window is a power of two of at least two.
    try testing.expectError(
        error.InvalidReorderWindow,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"10.0.0.2\" \"10.0.0.3\" } reorder_window = 1 }"),
    );
    try testing.expectError(
        error.InvalidReorderWindow,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"10.0.0.2\" \"10.0.0.3\" } reorder_window = 3 }"),
    );
    // Inflight frames are at least one and no wider than the window.
    try testing.expectError(
        error.InvalidInflightFrames,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"10.0.0.2\" \"10.0.0.3\" } inflight_frames = 0 }"),
    );
    try testing.expectError(
        error.InvalidInflightFrames,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"10.0.0.2\" \"10.0.0.3\" } inflight_frames = 17 }"),
    );
    // At least one handshake slot per peer link.
    try testing.expectError(
        error.InvalidHandshakeSlots,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"10.0.0.2\" \"10.0.0.3\" } handshake_slots = 0 }"),
    );
    // The cross-task pool covers the handoff table plus the handshake slots.
    try testing.expectError(
        error.InvalidCrossTaskSlots,
        manager.fromText(file.cluster_doc ++
            "cluster = { peer_port = 7001 peers = { \"\" \"10.0.0.2\" \"10.0.0.3\" } }" ++
            "\npending_handoffs = 1\ncross_task_slots = 64"),
    );
    // A multi-host group requires the block, a single-host one forbids it.
    try testing.expectError(
        error.InvalidClusterMode,
        manager.fromText("wal = shmem { dir = \"wal\" shm = \"/dev/shm/mpy6a.cfg\" hosts = 2 }\nhost_index = 0"),
    );
    try testing.expectError(
        error.InvalidClusterMode,
        manager.fromText(file.wal_doc ++ "cluster = { peer_port = 7001 peers = { \"\" } }"),
    );
}

test "consensus keys default to the documented values" {
    var manager = file.testManager();
    defer manager.deinit();

    const config = try manager.fromText(file.wal_doc);
    try testing.expectEqual(@as(u8, 12), config.ring_ops_exponent);
    try testing.expectEqual(@as(u32, 1024), config.base_interval);
    try testing.expectEqual(2000 * std.time.ns_per_ms, config.isolation_window_ms.value());
    try testing.expectEqual(10 * std.time.ns_per_s, config.compensation_delay.value());
    try testing.expectEqual(@as(u64, 20), config.inflight_timeout_ticks);
}

test "config parses and bounds inflight timeout ticks" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(
        error.InvalidInflightTimeoutTicks,
        manager.fromText(file.wal_doc ++ "inflight_timeout_ticks = 0"),
    );

    const one = try manager.fromText(file.wal_doc ++ "inflight_timeout_ticks = 1");
    try testing.expectEqual(@as(u64, 1), one.inflight_timeout_ticks);

    const custom = try manager.fromText(file.wal_doc ++ "inflight_timeout_ticks = 7");
    try testing.expectEqual(@as(u64, 7), custom.inflight_timeout_ticks);
}

test "config rejects an exponent outside 4..14" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(
        error.InvalidRingOpsExponent,
        manager.fromText(file.wal_doc ++ "ring_ops_exponent = 3"),
    );
    try testing.expectError(
        error.InvalidRingOpsExponent,
        manager.fromText(file.wal_doc ++ "ring_ops_exponent = 15"),
    );

    const bottom = try manager.fromText(file.wal_doc ++ "ring_ops_exponent = 4");
    try testing.expectEqual(@as(u8, 4), bottom.ring_ops_exponent);
    const top = try manager.fromText(file.wal_doc ++ "ring_ops_exponent = 14");
    try testing.expectEqual(@as(u8, 14), top.ring_ops_exponent);
}

test "config rejects a zero base interval" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(
        error.InvalidBaseInterval,
        manager.fromText(file.wal_doc ++ "base_interval = 0"),
    );
    const one = try manager.fromText(file.wal_doc ++ "base_interval = 1");
    try testing.expectEqual(@as(u32, 1), one.base_interval);
}

test "config rejects a non-positive compensation delay" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(
        error.InvalidCompensationDelay,
        manager.fromText(file.wal_doc ++ "compensation_delay = 0s"),
    );
    try testing.expectError(
        error.InvalidCompensationDelay,
        manager.fromText(file.wal_doc ++ "compensation_delay = -1s"),
    );
    const one = try manager.fromText(file.wal_doc ++ "compensation_delay = 1s");
    try testing.expectEqual(std.time.ns_per_s, one.compensation_delay.value());
}

test "config rejects an isolation window not above the pulse timeout" {
    var manager = file.testManager();
    defer manager.deinit();

    const cluster = file.cluster_doc ++
        \\cluster = { peer_port = 7001 peers = { "" "10.0.0.2" "10.0.0.3" } }
    ;
    // The default pulse timeout is one second, so one second is not above it.
    try testing.expectError(
        error.InvalidIsolationWindow,
        manager.fromText(cluster ++ "isolation_window_ms = 1000ms"),
    );
    try testing.expectError(
        error.InvalidIsolationWindow,
        manager.fromText(file.wal_doc ++ "isolation_window_ms = 0ms"),
    );

    const tuned = try manager.fromText(cluster ++ "isolation_window_ms = 1001ms");
    try testing.expectEqual(1001 * std.time.ns_per_ms, tuned.isolation_window_ms.value());
}

test "silence-window defaults and existing validated configs remain valid" {
    var manager = file.testManager();
    defer manager.deinit();

    const cluster_text = file.cluster_doc ++
        \\cluster = { peer_port = 7001 peers = { "" "10.0.0.2" "10.0.0.3" } }
    ;

    // The default silence window is the documented 2s grace period and is
    // above the default 1s cluster pulse timeout.
    const defaults = try manager.fromText(cluster_text);
    try testing.expectEqual(2000 * std.time.ns_per_ms, defaults.isolation_window_ms.value());
    const cluster = defaults.cluster orelse return error.TestUnexpectedResult;
    try testing.expect(defaults.isolation_window_ms.value() > cluster.pulse_timeout.value());
    try testing.expectEqual(5 * std.time.ns_per_s, cluster.keepalive_interval.value());

    // Existing configurations with a window just above pulse_timeout remain
    // valid, and no new validation is imposed on keepalive_interval.
    const small = try manager.fromText(cluster_text ++ "isolation_window_ms = 1001ms");
    try testing.expectEqual(1001 * std.time.ns_per_ms, small.isolation_window_ms.value());
    try testing.expectEqual(5 * std.time.ns_per_s, small.cluster.?.keepalive_interval.value());

    const fast_keepalive = try manager.fromText(file.cluster_doc ++
        \\cluster = { peer_port = 7001 peers = { "" "10.0.0.2" "10.0.0.3" } keepalive_interval = 1s }
        \\isolation_window_ms = 1001ms
    );
    try testing.expectEqual(1 * std.time.ns_per_s, fast_keepalive.cluster.?.keepalive_interval.value());
    try testing.expectEqual(1001 * std.time.ns_per_ms, fast_keepalive.isolation_window_ms.value());

    // A single-host document keeps the consensus default without a cluster
    // block.
    const solo = try manager.fromText(file.wal_doc);
    try testing.expectEqual(2000 * std.time.ns_per_ms, solo.isolation_window_ms.value());
    try testing.expect(solo.cluster == null);
}

test "the compensators block parses the documented example" {
    var manager = file.testManager();
    defer manager.deinit();

    const config = try manager.fromText(file.wal_doc ++ file.compensators_doc);
    const entries = config.compensators.entries;
    try testing.expectEqual(@as(usize, 2), entries.len);

    // Names come back in byte order regardless of the document order.
    try testing.expectEqualStrings("marker", entries[0].name);
    try testing.expectEqualStrings("viper", entries[1].name);
    try testing.expectEqual(@as(u16, 1), entries[0].id);
    try testing.expectEqual(@as(u16, 2), entries[1].id);

    // `conns` keeps its declared order: that is the `addr_idx`.
    try testing.expectEqual(@as(usize, 2), entries[1].conns.len);
    try testing.expectEqualStrings("10.0.0.2", entries[1].conns[0].host);
    try testing.expectEqual(@as(u16, 60009), entries[1].conns[0].port);
    try testing.expectEqualStrings("10.0.0.3", entries[1].conns[1].host);

    try testing.expectEqual(@as(f32, 0.9), entries[0].policy.red.cpu);
    try testing.expectEqual(state.Backpressure.ignore_red, entries[0].backpressure);
    // The omitted key takes the documented default.
    try testing.expectEqual(state.Backpressure.respect_red, entries[1].backpressure);
}

test "conns is required and non-empty" {
    var manager = file.testManager();
    defer manager.deinit();

    const empty_conns =
        file.wal_doc ++
        \\compensators = fixed { a = { id = 1 conns = fixed { } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } } }
        ;
    try testing.expectError(error.InvalidCompensatorConns, manager.fromText(empty_conns));

    const no_conns =
        file.wal_doc ++
        \\compensators = fixed { a = { id = 1 policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } } }
        ;
    try testing.expectError(error.ParseSiggy, manager.fromText(no_conns));

    const no_policy =
        file.wal_doc ++
        \\compensators = fixed { a = { id = 1 conns = fixed { "10.0.0.1:1" } } }
        ;
    try testing.expectError(error.ParseSiggy, manager.fromText(no_policy));
}

test "id is required" {
    var manager = file.testManager();
    defer manager.deinit();

    const missing =
        file.wal_doc ++
        \\compensators = fixed { a = { conns = fixed { "10.0.0.1:1" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } } }
        ;
    try testing.expectError(error.ParseSiggy, manager.fromText(missing));
}

test "explicit and sparse compensator ids are accepted" {
    var manager = file.testManager();
    defer manager.deinit();

    const doc =
        \\compensators = fixed {
        \\  a = { id = 7 conns = fixed { "10.0.0.1:1" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\  b = { id = 65535 conns = fixed { "10.0.0.2:2" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\}
    ;
    const config = try manager.fromText(file.wal_doc ++ doc);
    try testing.expectEqual(@as(usize, 2), config.compensators.entries.len);
    try testing.expectEqual(@as(u16, 7), config.compensators.entries[0].id);
    try testing.expectEqual(@as(u16, 65535), config.compensators.entries[1].id);
}

test "out-of-range numeric compensator ids are semantic errors" {
    var manager = file.testManager();
    defer manager.deinit();

    const values = [_][]const u8{ "0", "-1", "65536", "999999999999999999999999999999" };
    for (values) |value| {
        const doc = try std.fmt.allocPrint(
            testing.allocator,
            "{s}compensators = fixed {{ a = {{ id = {s} conns = fixed {{ \"10.0.0.1:1\" }} policy = {{ yellow = {{ cpu = 0.5 io = 0.5 mem = 0.5 }} red = {{ cpu = 0.7 io = 0.7 mem = 0.7 }} }} }} }}\n",
            .{ file.wal_doc, value },
        );
        defer testing.allocator.free(doc);
        try testing.expectError(error.InvalidCompensatorId, manager.fromText(doc));
    }
}

test "non-numeric and quoted compensator ids are parse errors" {
    var manager = file.testManager();
    defer manager.deinit();

    const values = [_][]const u8{ "abc", "1.5", "\"1\"" };
    for (values) |value| {
        const doc = try std.fmt.allocPrint(
            testing.allocator,
            "{s}compensators = fixed {{ a = {{ id = {s} conns = fixed {{ \"10.0.0.1:1\" }} policy = {{ yellow = {{ cpu = 0.5 io = 0.5 mem = 0.5 }} red = {{ cpu = 0.7 io = 0.7 mem = 0.7 }} }} }} }}\n",
            .{ file.wal_doc, value },
        );
        defer testing.allocator.free(doc);
        try testing.expectError(error.ParseSiggy, manager.fromText(doc));
    }
}

test "duplicate compensator ids are refused" {
    var manager = file.testManager();
    defer manager.deinit();

    const doc =
        \\compensators = fixed {
        \\  a = { id = 5 conns = fixed { "10.0.0.1:1" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\  b = { id = 5 conns = fixed { "10.0.0.2:2" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\}
    ;
    try testing.expectError(error.InvalidCompensatorDuplicateId, manager.fromText(file.wal_doc ++ doc));
}

test "programmatic configs validate compensator ids" {
    const policy = file.Compensators.Policy{
        .yellow = .{ .cpu = 0.5, .io = 0.5, .mem = 0.5 },
        .red = .{ .cpu = 0.7, .io = 0.7, .mem = 0.7 },
    };
    const conns_a = [_]state.NetworkAddr{.{ .host = "10.0.0.1", .port = 1 }};
    const conns_b = [_]state.NetworkAddr{.{ .host = "10.0.0.2", .port = 2 }};

    var cfg = file.canonical;
    cfg.compensators = .{ .entries = &.{.{
        .name = "a",
        .id = 0,
        .conns = &conns_a,
        .policy = policy,
    }} };
    try testing.expectError(error.InvalidCompensatorId, file.validate(cfg, file.check_cpu_cores));

    cfg.compensators = .{ .entries = &.{
        .{ .name = "a", .id = 1, .conns = &conns_a, .policy = policy },
        .{ .name = "b", .id = 1, .conns = &conns_b, .policy = policy },
    } };
    try testing.expectError(error.InvalidCompensatorDuplicateId, file.validate(cfg, file.check_cpu_cores));
}

test "a name longer than 255 bytes is refused" {
    var manager = file.testManager();
    defer manager.deinit();

    const long: [256]u8 = @splat('a');
    var doc: std.Io.Writer.Allocating = .init(testing.allocator);
    defer doc.deinit();
    const w = &doc.writer;
    try w.writeAll(file.wal_doc);
    try w.writeAll("compensators = fixed { ");
    try w.writeAll(long[0..]);
    try w.writeAll(" = { id = 1 conns = fixed { \"10.0.0.1:1\" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } } }\n");

    try testing.expectError(error.InvalidCompensatorName, manager.fromText(doc.written()));
}

test "more than 255 addresses is refused" {
    var manager = file.testManager();
    defer manager.deinit();

    var doc: std.Io.Writer.Allocating = .init(testing.allocator);
    defer doc.deinit();
    const w = &doc.writer;
    try w.writeAll(file.wal_doc);
    try w.writeAll("compensators = fixed { a = { id = 1 conns = fixed {");
    for (0..256) |idx| {
        try w.print(" \"10.0.0.{d}:1\"", .{idx % 256});
    }
    try w.writeAll(" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } } }");

    try testing.expectError(error.InvalidCompensatorConns, manager.fromText(doc.written()));
}

test "one name may list one host on several ports" {
    var manager = file.testManager();
    defer manager.deinit();

    const doc =
        \\compensators = fixed {
        \\  a = { id = 1 conns = fixed { "10.0.0.1:1" "10.0.0.1:2" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\}
    ;
    const config = try manager.fromText(file.wal_doc ++ doc);
    try testing.expectEqual(@as(usize, 2), config.compensators.entries[0].conns.len);

    // The same host is a different service on another port, so two names may
    // share it as long as no `host:port` repeats.
    const split =
        \\compensators = fixed {
        \\  a = { id = 1 conns = fixed { "10.0.0.1:1" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\  b = { id = 2 conns = fixed { "10.0.0.1:2" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\}
    ;
    const both = try manager.fromText(file.wal_doc ++ split);
    try testing.expectEqual(@as(usize, 2), both.compensators.entries.len);
}

test "an address under two names is refused" {
    var manager = file.testManager();
    defer manager.deinit();

    const doc =
        \\compensators = fixed {
        \\  a = { id = 1 conns = fixed { "10.0.0.1:1" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\  b = { id = 2 conns = fixed { "10.0.0.1:1" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\}
    ;
    try testing.expectError(error.InvalidCompensatorDuplicateAddress, manager.fromText(file.wal_doc ++ doc));

    // `localhost` and its loopback literal are the same address.
    const alias =
        \\compensators = fixed {
        \\  a = { id = 1 conns = fixed { "localhost:1" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\  b = { id = 2 conns = fixed { "127.0.0.1:1" } policy = { yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } }
        \\}
    ;
    try testing.expectError(error.InvalidCompensatorDuplicateAddress, manager.fromText(file.wal_doc ++ alias));
}

test "policy keeps zero at or below yellow and yellow below red" {
    var manager = file.testManager();
    defer manager.deinit();

    const prefix = file.wal_doc ++ "compensators = fixed { a = { id = 1 conns = fixed { \"10.0.0.1:1\" } policy = { ";
    // Yellow above red on one parameter.
    try testing.expectError(
        error.InvalidCompensatorPolicy,
        manager.fromText(prefix ++ "yellow = { cpu = 0.8 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } } }"),
    );
    // Red above one.
    try testing.expectError(
        error.InvalidCompensatorPolicy,
        manager.fromText(prefix ++ "yellow = { cpu = 0.5 io = 0.5 mem = 0.5 } red = { cpu = 1.1 io = 0.7 mem = 0.7 } } } }"),
    );
    // Negative yellow.
    try testing.expectError(
        error.InvalidCompensatorPolicy,
        manager.fromText(prefix ++ "yellow = { cpu = -0.1 io = 0.5 mem = 0.5 } red = { cpu = 0.7 io = 0.7 mem = 0.7 } } } }"),
    );
    // The full band is legal: zero at yellow and one at red.
    const edge = try manager.fromText(prefix ++
        "yellow = { cpu = 0 io = 0 mem = 0 } red = { cpu = 1 io = 1 mem = 1 } } } }");
    try testing.expectEqual(@as(f32, 0), edge.compensators.entries[0].policy.yellow.cpu);
    try testing.expectEqual(@as(f32, 1), edge.compensators.entries[0].policy.red.cpu);
}

test "the digest is independent of the document order of names" {
    var manager = file.testManager();
    defer manager.deinit();

    const reversed =
        \\compensators = fixed {
        \\  marker = {
        \\    id = 1
        \\    conns = fixed { "10.0.0.1:60009" }
        \\    policy = { yellow = { cpu = 0.2 mem = 0.2 io = 0.2 } red = { cpu = 0.9 mem = 0.9 io = 0.9 } }
        \\    backpressure = ignore_red
        \\  }
        \\  viper = {
        \\    id = 2
        \\    conns = fixed { "10.0.0.2:60009" "10.0.0.3:60009" }
        \\    policy = { yellow = { cpu = 0.5 mem = 0.5 io = 0.5 } red = { cpu = 0.7 mem = 0.7 io = 0.7 } }
        \\  }
        \\}
    ;

    const first = try manager.fromText(file.wal_doc ++ file.compensators_doc);
    const second = try manager.fromText(file.wal_doc ++ reversed);
    try testing.expectEqualSlices(u8, &file.digestOf(first.compensators), &file.digestOf(second.compensators));

    // Two hosts rendering the same document agree too.
    const rendered = try first.compensators.encode(testing.allocator);
    defer testing.allocator.free(rendered);
    try testing.expect(std.mem.indexOf(u8, rendered, "marker = { id = 1 conns") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "viper = { id = 2 conns") != null);
    const again_doc = try std.fmt.allocPrint(testing.allocator, "{s}compensators = {s}\n", .{ file.wal_doc, rendered });
    defer testing.allocator.free(again_doc);
    const again = try manager.fromText(again_doc);
    try testing.expectEqualSlices(u8, &file.digestOf(first.compensators), &file.digestOf(again.compensators));
}

test "changing only an id changes the digest" {
    var manager = file.testManager();
    defer manager.deinit();

    const reidentified =
        \\compensators = fixed {
        \\  viper = {
        \\    id = 3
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

    const first = try manager.fromText(file.wal_doc ++ file.compensators_doc);
    const second = try manager.fromText(file.wal_doc ++ reidentified);
    try testing.expect(!std.mem.eql(
        u8,
        &file.digestOf(first.compensators),
        &file.digestOf(second.compensators),
    ));
}

test "a reordered conns list under one name changes the digest" {
    var manager = file.testManager();
    defer manager.deinit();

    const reordered =
        \\compensators = fixed {
        \\  viper = {
        \\    id = 2
        \\    conns = fixed { "10.0.0.3:60009" "10.0.0.2:60009" }
        \\    policy = { yellow = { cpu = 0.5 mem = 0.5 io = 0.5 } red = { cpu = 0.7 mem = 0.7 io = 0.7 } }
        \\  }
        \\}
    ;

    const sorted = try manager.fromText(file.wal_doc ++ file.compensators_doc);
    const shuffled = try manager.fromText(file.wal_doc ++ reordered);
    try testing.expect(!std.mem.eql(
        u8,
        &file.digestOf(sorted.compensators),
        &file.digestOf(shuffled.compensators),
    ));
}

test "the client protocol keys take the documented defaults" {
    var manager = file.testManager();
    defer manager.deinit();

    const config = try manager.fromText(file.wal_doc);
    try testing.expectEqual(5 * std.time.ns_per_s, config.client_handshake_timeout.value());
    try testing.expectEqual(10 * std.time.ns_per_s, config.shard_ping_timeout.value());
    try testing.expectEqual(4000 * std.time.ns_per_ms, config.shard_pulse_timeout.value());
    try testing.expectEqual(@as(u128, 16 * 1024), config.session_max_bytes.value64() catch 0);
    try testing.expectEqual(1 * std.time.ns_per_s, config.compensator_delay.value());
    try testing.expectEqual(30 * std.time.ns_per_s, config.compensator_metrics_stale.value());
    try testing.expectEqual(@as(u32, 0), config.compensation_max_attempts);
    try testing.expectEqual(@as(u8, 3), config.compensation_max_retransmits);
    try testing.expectEqual(1000 * std.time.ns_per_ms, config.compensation_ack_timeout.value());
    try testing.expectEqual(@as(u16, 1024), config.max_client_conns);
    try testing.expectEqual(@as(u16, 64), config.compensator_dials);
    try testing.expectEqual(@as(usize, 0), config.compensators.entries.len);
}

test "zero timeouts and sizes are refused" {
    var manager = file.testManager();
    defer manager.deinit();

    try testing.expectError(
        error.InvalidClientHandshakeTimeout,
        manager.fromText(file.wal_doc ++ "client_handshake_timeout = 0s"),
    );
    try testing.expectError(
        error.InvalidShardPingTimeout,
        manager.fromText(file.wal_doc ++ "shard_ping_timeout = 0s"),
    );
    try testing.expectError(
        error.InvalidShardPulseTimeout,
        manager.fromText(file.wal_doc ++ "shard_pulse_timeout = 0ms"),
    );
    try testing.expectError(
        error.InvalidSessionMaxBytes,
        manager.fromText(file.wal_doc ++ "session_max_bytes = 0"),
    );
    try testing.expectError(
        error.InvalidCompensatorDelay,
        manager.fromText(file.wal_doc ++ "compensator_delay = 0s"),
    );
    try testing.expectError(
        error.InvalidCompensatorMetricsStale,
        manager.fromText(file.wal_doc ++ "compensator_metrics_stale = 0s"),
    );
    try testing.expectError(
        error.InvalidCompensationMaxRetransmits,
        manager.fromText(file.wal_doc ++ "compensation_max_retransmits = 0"),
    );
    try testing.expectError(
        error.InvalidCompensationAckTimeout,
        manager.fromText(file.wal_doc ++ "compensation_ack_timeout = 0ms"),
    );
    try testing.expectError(
        error.InvalidMaxClientConns,
        manager.fromText(file.wal_doc ++ "max_client_conns = 0"),
    );
    try testing.expectError(
        error.InvalidCompensatorDials,
        manager.fromText(file.wal_doc ++ "compensator_dials = 0"),
    );
}

test "the rendered default document re-parses" {
    var manager = file.testManager();
    defer manager.deinit();

    const text = try manager.default();
    defer testing.allocator.free(text);

    try testing.expect(std.mem.indexOf(u8, text, "snapshots") != null);
    try testing.expect(std.mem.indexOf(u8, text, "interval = 60s") != null);
    try testing.expect(std.mem.indexOf(u8, text, "lba = 4KiB") != null);
    try testing.expect(std.mem.indexOf(u8, text, "pool_frame_size = 512") != null);
    try testing.expect(std.mem.indexOf(u8, text, "size_barrier = 256MiB") != null);
    try testing.expect(std.mem.indexOf(u8, text, "inflight_timeout_ticks = 20") != null);
    // `index_cores` stays in the rendered document even though it has a
    // default, while the removed keys are gone.
    try testing.expect(std.mem.indexOf(u8, text, "index_cores = { 4..7 }") != null);
    try testing.expect(std.mem.indexOf(u8, text, "pending_handoffs = 0") != null);
    // The client protocol keys and the empty registry block are part of the
    // default document, and each re-parses into its documented default.
    try testing.expect(std.mem.indexOf(u8, text, "client_handshake_timeout = 5s") != null);
    try testing.expect(std.mem.indexOf(u8, text, "shard_ping_timeout = 10s") != null);
    try testing.expect(std.mem.indexOf(u8, text, "shard_pulse_timeout = 4000ms") != null);
    try testing.expect(std.mem.indexOf(u8, text, "session_max_bytes = 16384") != null);
    try testing.expect(std.mem.indexOf(u8, text, "compensators = fixed { }") != null);
    try testing.expect(std.mem.indexOf(u8, text, "fronts") == null);
    try testing.expect(std.mem.indexOf(u8, text, "front_cores") == null);
    try testing.expect(std.mem.indexOf(u8, text, "index_inbox_capacity") == null);
    // The canonical document keeps a single host, so no cluster block is
    // rendered.
    try testing.expect(std.mem.indexOf(u8, text, "cluster") == null);

    const config = try manager.fromText(text);
    try testing.expect(config.wal == .shmem);
    try testing.expectEqualStrings("wal", config.wal.dir());
    try testing.expectEqual(@as(u32, 32), config.wal.buffers());
    try testing.expectEqual(@as(u32, 1), config.wal.hosts());
    try testing.expectEqual(@as(u32, 4096), config.wal.lba());
    try testing.expectEqual(@as(u32, 512), config.logging.frameSize());
    try testing.expectEqual(60 * std.time.ns_per_s, config.snapshots.interval.value());
    try testing.expectEqual(@as(u128, 268435456), config.snapshots.size_barrier.value());
    try testing.expectEqual(@as(u32, 8), config.snapshots.slots);
    try testing.expectEqual(@as(u32, 8), config.snapshots.registry_keep);
    try testing.expectEqual(@as(u16, 60006), config.port);
    try testing.expectEqual(@as(usize, 0), config.compensators.entries.len);
}

test "the repository config document parses" {
    var manager = file.testManager();
    defer manager.deinit();

    // `mpy6a.cfg` is the document the daemon starts from by default, so it must
    // stay a valid document: the registry block and every client key included.
    const config = try manager.fromFile("mpy6a.cfg");

    try testing.expectEqual(@as(usize, 1), config.compensators.entries.len);
    try testing.expectEqualStrings("test", config.compensators.entries[0].name);
    try testing.expectEqual(@as(u16, 1), config.compensators.entries[0].id);
    try testing.expectEqual(@as(usize, 1), config.compensators.entries[0].conns.len);
    try testing.expectEqual(state.Backpressure.respect_red, config.compensators.entries[0].backpressure);
    try testing.expectEqual(5 * std.time.ns_per_s, config.client_handshake_timeout.value());
    try testing.expectEqual(@as(u16, 1024), config.max_client_conns);
    try testing.expectEqual(@as(u16, 64), config.compensator_dials);
}
