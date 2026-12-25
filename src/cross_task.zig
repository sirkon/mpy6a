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

/// Named payloads of the cross-task variants that have a struct body. Naming
/// them lets the CQE view refer to a payload type by name instead of looking
/// the field type up.
pub const Payload = struct {
    /// Index -> front: dial one address of a compensator name on the index's
    /// behalf (§9.1 of the client protocol). The index names the exact
    /// `addr_idx` because it already holds the rest of the name's addresses;
    /// the front refuses a number its registry does not have.
    pub const CompensationRequest = struct {
        compensator_id: u16,
        index_idx: u16,
        addr_idx: u8,
    };

    /// Front -> index: an accepted client socket. The front hands the
    /// descriptor over once and never touches it again; `index_idx` is the
    /// receiver's self-check, because the message is addressed to ring
    /// `1 + index_idx` and a miss would silently start the session elsewhere.
    ///
    /// `compensator_id` is the name the connection declared, `0` when it
    /// declared none, and the two timeouts are the ones the greeting settled.
    pub const ClientLink = struct {
        fd: posix.fd_t,
        index_idx: u16,
        compensator_id: u16 = 0,
        ping_timeout_s: u16 = 0,
        pulse_refresh_ms: u16 = 0,
    };

    /// Front -> index: the dial and the reverse greeting succeeded. The
    /// descriptor is handed over once; the two timeouts are the compensator's
    /// own values, which the index keeps the link alive with.
    pub const CompensationLink = struct {
        fd: posix.fd_t,
        index_idx: u16,
        compensator_id: u16,
        ping_timeout_s: u16,
        pulse_refresh_ms: u16,
    };

    /// Front -> index: the dial failed for one address. The reason stays in the
    /// front's log; the index only needs to know it must not expect the link.
    pub const CompensationLinkFailed = struct {
        index_idx: u16,
        compensator_id: u16,
        addr_idx: u8,
    };

    /// Front -> index: a promoted peer socket. The front hands the descriptor
    /// over once and never touches it again; `source_ok` is the reduced
    /// `getpeername` verdict, since the four address bytes do not fit the slot.
    pub const PeerLink = struct {
        fd: posix.fd_t,
        host_idx: u8,
        index_idx: u16,
        version: u16,
        ring_ops_exponent: u8,
        source_ok: bool,
    };
};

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

    /// Index -> elephant: durable adoption of a received snapshot dump. The
    /// job context holds the dump, paths, tag and outcome; only its handle
    /// travels in the slot.
    SnapshotAdopt: struct {
        job: usize,
    },

    /// Elephant -> index: the snapshot and empty WAL were written and the
    /// registry commit landed; the job context carries the WAL descriptor.
    SnapshotAdopted: struct {
        job: usize,
    },

    /// Elephant -> index: adoption failed before the registry commit; the
    /// mapped reason sits in the job context.
    SnapshotAdoptFailed: struct {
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

    /// Index -> front: dial one address of a compensator name.
    CompensationRequest: Payload.CompensationRequest,

    /// Front -> index: an accepted client socket.
    ClientLink: Payload.ClientLink,

    /// Front -> index: the dial and the reverse greeting succeeded.
    CompensationLink: Payload.CompensationLink,

    /// Front -> index: the dial failed for one address.
    CompensationLinkFailed: Payload.CompensationLinkFailed,

    /// Front -> index: a promoted peer socket.
    PeerLink: Payload.PeerLink,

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
    std.debug.assert(@sizeOf(Payload.ClientLink) == 12);
    std.debug.assert(@sizeOf(Payload.CompensationLink) == 12);
    // The request and the failure report are two `u16` fields and one `u8`:
    // six bytes once the pair's alignment pads the tail.
    std.debug.assert(@sizeOf(Payload.CompensationRequest) == 6);
    std.debug.assert(@sizeOf(Payload.CompensationLinkFailed) == 6);
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

comptime {
    if (@import("builtin").is_test) {
        @import("cross_task_test.zig").run(@This());
    }
}
