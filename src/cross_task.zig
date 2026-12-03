//! Cross-thread task payloads.
//!
//! A `CrossTask` travels inside a `CrossTaskSlots` slot: the sender acquires a
//! slot, writes the union there, and posts `MSG_RING` with the reserved
//! `messages.CrossTaskMessageIdx` as the `taskIdx` and the slot index as the
//! `msg_result`. The receiver sees that CQE on its own ring, reads the slot and
//! releases it.
//!
//! Not every piece of cross-thread traffic needs a slot: tiny control
//! notifications (init acknowledgements, stop reports, shutdown demands that
//! fit in a single word) travel as a reserved `taskIdx` plus a one-word
//! `msg_result`. Slots are reserved for payloads that do not fit in the two
//! `u64` words a `MSG_RING` CQE carries, which in the skeleton means the
//! server-socket descriptor distribution and the accepted-client hand-over.

const std = @import("std");
const posix = std.posix;
const messages = @import("messages.zig");

/// Kept as the neutral, zero-information payload so tests and unused slots have
/// something valid to hold. `zigring.Slots` stores values by copy and never
/// runs a destructor, so every variant must be plain data.
pub const CrossTaskPlaceholder = struct {};

/// CrossTask descriptor for tasks that travel between different OS threads.
pub const CrossTask = union(enum) {
    /// Process -> worker: the listening socket. The skeleton sends it in the
    /// `res` word of the `START_WORK` broadcast instead of through a slot; the
    /// variant stays part of the vocabulary for senders that need a slot.
    ServerSocket: struct {
        fd: posix.fd_t,
    },

    /// Index -> elephant: create the new WAL file.
    SnapshotCreate: struct {
        job: usize,
    },

    /// Index -> elephant: dump the clone and commit the registry line.
    SnapshotDump: struct {
        job: usize,
    },

    /// Index -> elephant: unwind cleanup.
    SnapshotCleanup: struct {
        job: usize,
    },

    /// Index -> elephant: final close of the old fd.
    SnapshotClose: struct {
        job: usize,
    },

    /// Elephant -> index: the create reply, the fd alone.
    SnapshotFd: struct {
        fd: posix.fd_t,
    },

    /// Elephant -> index: the create failed.
    SnapshotCreateFailed: struct {},

    /// Elephant -> index: the dump and its registry line are committed.
    SnapshotDumped: struct {},

    /// Elephant -> index: the dump failed.
    SnapshotDumpFailed: struct {},

    /// Elephant -> index: the registry rewrite failed.
    SnapshotAbandon: struct {},

    /// Elephant -> index: terminal reply; the in-flight flag clears on it.
    SnapshotDone: struct {},

    /// Index -> front: dial one address of a compensator name on the index's
    /// behalf (§9.1 of the client protocol). The index names the exact
    /// `addr_idx` because it already holds the rest of the name's addresses;
    /// the front refuses a number its registry does not have.
    CompensationRequest: struct {
        compensator_id: u16,
        index_idx: u16,
        addr_idx: u8,
    },

    /// Front -> index: an accepted client socket. The front hands the
    /// descriptor over once and never touches it again; `index_idx` is the
    /// receiver's self-check, because the message is addressed to ring
    /// `1 + index_idx` and a miss would silently start the session elsewhere.
    ///
    /// `compensator_id` is the name the connection declared, `0` when it
    /// declared none, and the two timeouts are the ones the greeting settled.
    ClientLink: struct {
        fd: posix.fd_t,
        index_idx: u16,
        compensator_id: u16 = 0,
        ping_timeout_s: u16 = 0,
        pulse_refresh_ms: u16 = 0,
    },

    /// Front -> index: the dial and the reverse greeting succeeded. The
    /// descriptor is handed over once; the two timeouts are the compensator's
    /// own values, which the index keeps the link alive with.
    CompensationLink: struct {
        fd: posix.fd_t,
        index_idx: u16,
        compensator_id: u16,
        ping_timeout_s: u16,
        pulse_refresh_ms: u16,
    },

    /// Front -> index: the dial failed for one address. The reason stays in the
    /// front's log; the index only needs to know it must not expect the link.
    CompensationLinkFailed: struct {
        index_idx: u16,
        compensator_id: u16,
        addr_idx: u8,
    },

    /// Front -> index: a promoted peer socket. The front hands the descriptor
    /// over once and never touches it again; `source_ok` is the reduced
    /// `getpeername` verdict, since the four address bytes do not fit the slot.
    PeerLink: struct {
        fd: posix.fd_t,
        host_idx: u8,
        index_idx: u16,
        version: u16,
        ring_ops_exponent: u8,
        source_ok: bool,
    },

    /// Process -> front: the shared peer listener. The client listener travels
    /// in the `START_WORK` broadcast `res` word; the peer listener is posted
    /// through a slot before the broadcast, only when `hosts > 1`.
    PeerServerSocket: struct {
        fd: posix.fd_t,
    },
};

/// State of one snapshot slot: set by the index at the tick (`in_flight`) and
/// when an unwind dispatches cleanup (`rollback`), cleared by the releasing
/// elephant before `release(k)`.
pub const SnapshotSlotStatus = enum(u8) { idle, in_flight, rollback };

/// The snapshot slot payload: the procedure's status and its job handle.
pub const SnapshotSlot = struct {
    status: SnapshotSlotStatus,
    job: usize,
};

comptime {
    // Slot values are stored by copy and never destroyed, so a `CrossTask` may
    // not own heap memory.
    const union_info = @typeInfo(CrossTask).@"union";
    for (union_info.field_names, union_info.field_types) |field_name, field_type| {
        switch (@typeInfo(field_type)) {
            .void, .int, .bool, .@"struct", .@"enum" => {},
            else => @compileError("CrossTask variant '" ++ field_name ++
                "' must be plain data, found " ++ @typeName(field_type)),
        }
    }
    std.debug.assert(@sizeOf(CrossTask) <= 16);
    std.debug.assert(@sizeOf(SnapshotSlot) <= 16);
    // Both client-side payloads are three words each: the descriptor (or the
    // address number) plus the fields a pool keys or arms a link with. The tag
    // still fits the same sixteen bytes as the peer payload.
    std.debug.assert(@sizeOf(@FieldType(CrossTask, "ClientLink")) == 12);
    std.debug.assert(@sizeOf(@FieldType(CrossTask, "CompensationLink")) == 12);
    // The request and the failure report are two `u16` fields and one `u8`:
    // six bytes once the pair's alignment pads the tail.
    std.debug.assert(@sizeOf(@FieldType(CrossTask, "CompensationRequest")) == 6);
    std.debug.assert(@sizeOf(@FieldType(CrossTask, "CompensationLinkFailed")) == 6);
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "variants round-trip through a slot" {
    var slots: @import("cross_task_slots.zig").CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 6);
    defer slots.deinit();

    const a = try slots.acquire();
    slots.at(a).* = .{ .ServerSocket = .{ .fd = 42 } };
    try expectEqual(@as(posix.fd_t, 42), slots.at(a).ServerSocket.fd);

    // One snapshot request and one reply per direction.
    const e = try slots.acquire();
    slots.at(e).* = .{ .SnapshotCreate = .{ .job = @intFromPtr(&slots) } };
    try expectEqual(@as(usize, @intFromPtr(&slots)), slots.at(e).SnapshotCreate.job);

    const f = try slots.acquire();
    slots.at(f).* = .{ .SnapshotFd = .{ .fd = 9 } };
    try expectEqual(@as(posix.fd_t, 9), slots.at(f).SnapshotFd.fd);

    // The peer vocabulary: a promoted link and the shared peer listener.
    const g = try slots.acquire();
    slots.at(g).* = .{ .PeerLink = .{
        .fd = 11,
        .host_idx = 2,
        .index_idx = 3,
        .version = @import("cluster_transport.zig").VERSION,
        .ring_ops_exponent = 12,
        .source_ok = true,
    } };
    const link = slots.at(g).PeerLink;
    try expectEqual(@as(posix.fd_t, 11), link.fd);
    try expectEqual(@as(u8, 2), link.host_idx);
    try expectEqual(@as(u16, 3), link.index_idx);
    try expectEqual(@import("cluster_transport.zig").VERSION, link.version);
    try expectEqual(@as(u8, 12), link.ring_ops_exponent);
    try expect(link.source_ok);

    const h = try slots.acquire();
    slots.at(h).* = .{ .PeerServerSocket = .{ .fd = 12 } };
    try expectEqual(@as(posix.fd_t, 12), slots.at(h).PeerServerSocket.fd);

    const i = try slots.acquire();
    slots.at(i).* = .{ .ClientLink = .{ .fd = 13, .index_idx = 4 } };
    try expectEqual(@as(posix.fd_t, 13), slots.at(i).ClientLink.fd);
    try expectEqual(@as(u16, 4), slots.at(i).ClientLink.index_idx);

    try std.testing.expectError(error.CrossTaskFull, slots.acquire());
}

test "a client link payload roundtrips through a slot" {
    var slots: @import("cross_task_slots.zig").CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 1);
    defer slots.deinit();

    // Every field survives the hand-over: the descriptor the receiver adopts,
    // the index it checks itself against and the name and timeouts the
    // greeting settled.
    const slot = try slots.acquire();
    slots.at(slot).* = .{ .ClientLink = .{
        .fd = 21,
        .index_idx = 2,
        .compensator_id = 7,
        .ping_timeout_s = 4,
        .pulse_refresh_ms = 1800,
    } };

    const link = slots.at(slot).ClientLink;
    try expectEqual(@as(posix.fd_t, 21), link.fd);
    try expectEqual(@as(u16, 2), link.index_idx);
    try expectEqual(@as(u16, 7), link.compensator_id);
    try expectEqual(@as(u16, 4), link.ping_timeout_s);
    try expectEqual(@as(u16, 1800), link.pulse_refresh_ms);
    try expectEqual(@as(usize, 12), @sizeOf(@FieldType(CrossTask, "ClientLink")));
}

test "the link payload and the union stay within sixteen bytes" {
    // The index keys its pool by the name and the address number, and arms the
    // link with the compensator's own two timeouts: all of it travels in the
    // three words the slot holds.
    try expectEqual(@as(usize, 12), @sizeOf(@FieldType(CrossTask, "CompensationLink")));
    try expectEqual(@as(usize, 6), @sizeOf(@FieldType(CrossTask, "CompensationRequest")));
    try expectEqual(@as(usize, 6), @sizeOf(@FieldType(CrossTask, "CompensationLinkFailed")));
    try expect(@sizeOf(CrossTask) <= 16);

    var slots: @import("cross_task_slots.zig").CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 4);
    defer slots.deinit();

    const request = try slots.acquire();
    slots.at(request).* = .{ .CompensationRequest = .{ .compensator_id = 3, .index_idx = 1, .addr_idx = 2 } };
    try expectEqual(@as(u16, 3), slots.at(request).CompensationRequest.compensator_id);
    try expectEqual(@as(u16, 1), slots.at(request).CompensationRequest.index_idx);
    try expectEqual(@as(u8, 2), slots.at(request).CompensationRequest.addr_idx);

    const link = try slots.acquire();
    slots.at(link).* = .{ .CompensationLink = .{
        .fd = 31,
        .index_idx = 1,
        .compensator_id = 3,
        .ping_timeout_s = 4,
        .pulse_refresh_ms = 1800,
    } };
    const payload = slots.at(link).CompensationLink;
    try expectEqual(@as(posix.fd_t, 31), payload.fd);
    try expectEqual(@as(u16, 1), payload.index_idx);
    try expectEqual(@as(u16, 3), payload.compensator_id);
    try expectEqual(@as(u16, 4), payload.ping_timeout_s);
    try expectEqual(@as(u16, 1800), payload.pulse_refresh_ms);

    const failed = try slots.acquire();
    slots.at(failed).* = .{ .CompensationLinkFailed = .{ .index_idx = 1, .compensator_id = 3, .addr_idx = 2 } };
    try expectEqual(@as(u8, 2), slots.at(failed).CompensationLinkFailed.addr_idx);
}

test "the snapshot requests carry a job and the replies carry status alone" {
    var slots: @import("cross_task_slots.zig").CrossTaskSlots = undefined;
    try slots.init(std.testing.allocator, 16);
    defer slots.deinit();

    const requests = [_]CrossTask{
        .{ .SnapshotCreate = .{ .job = 1 } },
        .{ .SnapshotDump = .{ .job = 2 } },
        .{ .SnapshotCleanup = .{ .job = 3 } },
        .{ .SnapshotClose = .{ .job = 4 } },
    };
    for (requests, 0..) |request, i| {
        const idx = try slots.acquire();
        slots.at(idx).* = request;
        const job = switch (slots.at(idx).*) {
            .SnapshotCreate => |p| p.job,
            .SnapshotDump => |p| p.job,
            .SnapshotCleanup => |p| p.job,
            .SnapshotClose => |p| p.job,
            else => unreachable,
        };
        try expectEqual(std.meta.activeTag(request), std.meta.activeTag(slots.at(idx).*));
        try expectEqual(i + 1, job);
    }

    const replies = [_]CrossTask{
        .{ .SnapshotCreateFailed = .{} },
        .{ .SnapshotDumped = .{} },
        .{ .SnapshotDumpFailed = .{} },
        .{ .SnapshotAbandon = .{} },
        .{ .SnapshotDone = .{} },
    };
    for (replies) |reply| {
        const idx = try slots.acquire();
        slots.at(idx).* = reply;
        // Stored by copy: the slot holds the variant's tag, not a destructor.
        try expectEqual(std.meta.activeTag(reply), std.meta.activeTag(slots.at(idx).*));
    }
}

test "the snapshot slot payload is two words" {
    try expect(@sizeOf(SnapshotSlot) <= 16);
    const slot = SnapshotSlot{ .status = .in_flight, .job = 42 };
    try expectEqual(SnapshotSlotStatus.in_flight, slot.status);
    try expectEqual(@as(usize, 42), slot.job);
    try expectEqual(@as(usize, 1), @backingInt(SnapshotSlotStatus.in_flight));
    try expectEqual(@as(usize, 2), @backingInt(SnapshotSlotStatus.rollback));
    try expectEqual(@as(usize, 0), @backingInt(SnapshotSlotStatus.idle));
}

test "a shutdown demand travels without a slot" {
    // The demand and the stop report are control messages: a reserved
    // `taskIdx` plus one word of `res`, never a `CrossTaskSlots` entry. The
    // slot-borne shutdown vocabulary is gone with the per-front drain.
    try expect(messages.isReserved(messages.ShutdownDemandIdx));
    try expect(messages.isReserved(messages.ShutdownDoneIdx));
    try expect(!@hasField(CrossTask, "ShutdownDemand"));
    try expect(!@hasField(CrossTask, "SoftShutdown"));
    try expect(!@hasField(CrossTask, "IndexDrained"));
}

test "control codes stay positive and below the payload space" {
    // `MSG_RING` hands the sender's `msg_result` over verbatim, so a control
    // code must stay positive (an errno is negative) and below the old
    // payload-less wakeup base.
    try expect(messages.ShutdownTickMsgResult > 0);
    try expect(messages.ShutdownTickMsgResult < messages.control_msg_result_limit);
}
