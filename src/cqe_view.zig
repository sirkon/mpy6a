//! The completion vocabulary of one index ring.
//!
//! `of` projects one `zigring.CQE` onto the event it represents, using only the
//! completion and the two context tables the index thread already has. The
//! projection is read-only: it never retires a slot, never releases a
//! cross-task slot, never resyncs a ring, never logs and never submits.
//!
//! `of` is the only place on the index path that reads a raw `zigring.CQE`:
//! `index.zig` dispatches on the view, not on the completion.

const std = @import("std");
const zigring = @import("zigring");
const cluster_transport = @import("cluster_transport.zig");
const client_protocol = @import("client_protocol.zig");
const cross_task = @import("cross_task.zig");
const cross_task_slots = @import("cross_task_slots.zig");
const messages = @import("messages.zig");
const slots = @import("slots.zig");
const wal = @import("wal.zig");

pub const ShutdownKind = enum { soft, hard, unknown };

/// The link identity every peer-link event carries.
pub const Link = struct {
    host_idx: u8,
    epoch: u32,
};

/// A cross-task payload copied out of its slot by value, with the slot the
/// dispatcher releases before the leaf runs.
fn CrossTaskSlot(comptime T: type) type {
    return struct {
        cross_slot: u32,
        payload: T,
    };
}

pub const Ignored = struct { task_idx: u64 };

pub const Reject = struct {
    task_idx: u64,
    errno: std.os.linux.E,
    /// False while a repeating ticker is still armed: the slot outlives this
    /// completion.
    final: bool,
};

pub const ShutdownDemand = struct { kind: ShutdownKind, res: i32 };

pub const ClientRecv = struct { task_idx: u64, conn: u16, got: usize };
pub const ClientConn = struct { task_idx: u64, conn: u16 };
pub const ClientSend = struct { task_idx: u64, conn: u16, sent: usize };

pub const LinkEvent = struct { task_idx: u64, link: Link };
pub const Sent = struct { task_idx: u64, link: Link, sent: usize };
pub const Got = struct { task_idx: u64, link: Link, got: usize };
pub const KeepaliveTick = struct { task_idx: u64, link: Link, final: bool };
pub const FrameSend = struct {
    task_idx: u64,
    link: Link,
    record: ?slots.PlacedRecord,
    sent: usize,
};

pub const WalFlush = struct { task_idx: u64, writer: *wal.WalWriteFile, wrote: u64 };
pub const WalRead = struct {
    task_idx: u64,
    process: *wal.FileReadProcess,
    offset: u64,
    got: usize,
};

pub const CQEView = union(enum) {
    /// Nothing to dispatch: a reserved index this ring does not model, a slot
    /// this ring does not own, or a `task_idx` with no slot. `task_idx` is
    /// still carried: the dispatcher retires the slot for every non-reserved
    /// index, exactly as today's leaves do.
    ignored: Ignored,

    /// Any completion with `res < 0`, for whatever was not classified above.
    /// The reaction stays per-operation and lives in the slot: the dispatcher
    /// reads that context before the slot is retired and hands it to the
    /// reject branch.
    ioring_reject: Reject,

    /// Reserved control indices (`messages.zig`).
    control: union(enum) {
        start_work: void,
        shutdown_demand: ShutdownDemand,
        wheel_tick: void,
        inflight_tick: void,
    },

    /// This index's client connections: fixed-file completions and the
    /// cross-task hand-overs.
    client: union(enum) {
        link: CrossTaskSlot(cross_task.Payload.ClientLink),
        compensation_link: CrossTaskSlot(cross_task.Payload.CompensationLink),
        compensation_link_failed: CrossTaskSlot(cross_task.Payload.CompensationLinkFailed),
        recv: ClientRecv,
        /// `res == 0`: the peer closed the connection.
        recv_closed: ClientConn,
        send: ClientSend,
        close: ClientConn,
    },

    /// The peer transport and its handshake.
    p2p_consensus: union(enum) {
        link: CrossTaskSlot(cross_task.Payload.PeerLink),
        connect: LinkEvent,
        connect_deadline: LinkEvent,
        greet_send: Sent,
        verdict_read: Got,
        /// `res == 0`: the peer closed before the verdict.
        verdict_closed: LinkEvent,
        reply_deadline: LinkEvent,
        retry_timer: LinkEvent,
        greeting_send: Sent,
        peer_close: LinkEvent,
        keepalive_tick: KeepaliveTick,
        predicate_timeout: LinkEvent,
        pulse: Sent,
        frame_send: FrameSend,
        frame_recv: Got,
        /// `res == 0`: the peer closed.
        frame_closed: LinkEvent,
    },

    /// The WAL operations the index arms on its own ring.
    wal: union(enum) {
        flush: WalFlush,
        file_read: WalRead,
    },

    /// The snapshot procedure: its ticker and the elephant's replies.
    snapshot: union(enum) {
        tick: void,
        reply: struct { cross_slot: u32, task: cross_task.CrossTask },
    },
};

/// One decoded client frame: one variant per `client_protocol.Args` entry the
/// index serves. Names follow the wire table, except `delivery_ack`, which
/// names the meaning of `commit_compensation_delivery`.
pub const ClientFrame = union(enum) {
    ping: void,
    commit_ping: void,
    busy: client_protocol.Metrics,
    close_conn: void,
    pulse: struct { session_id: u128 },
    create: struct {
        compensator: []const u8,
        payload: []const u8,
        correlation_id: u64,
    },
    append: struct { session_id: u128, payload: []const u8 },
    overwrite: struct { session_id: u128, payload: []const u8 },
    close_session: struct { session_id: u128 },
    repeat: struct { session_id: u128, timeout_secs: u64 },
    delivery_ack: struct {
        session_id: u128,
        seq_id: u64,
        err: ?client_protocol.CommitError,
    },
    /// A frame the codec refused, or a server-to-client op sent by a client.
    invalid: struct { code: client_protocol.Code },

    /// Projects one decoded frame. Every borrowed slice stays valid only until
    /// the dispatch that received it returns; `frame_bytes` is the frame body
    /// the decode read from, and the constructors check the borrowing against
    /// it in a debug build.
    pub fn fromDecoded(decoded: client_protocol.Decoded, frame_bytes: []const u8) ClientFrame {
        return switch (decoded.args) {
            .ping => .{ .ping = {} },
            .commit_ping => .{ .commit_ping = {} },
            .busy => |metrics| .{ .busy = metrics },
            .close_conn => .{ .close_conn = {} },
            .pulse => |pulse| .{ .pulse = .{ .session_id = pulse.session_id } },
            .create => |create| blk: {
                assertContained(frame_bytes, create.compensator);
                assertContained(frame_bytes, create.payload);
                break :blk .{ .create = .{
                    .compensator = create.compensator,
                    .payload = create.payload,
                    .correlation_id = create.correlation_id,
                } };
            },
            .append => |append| blk: {
                assertContained(frame_bytes, append.payload);
                break :blk .{ .append = .{
                    .session_id = append.session_id,
                    .payload = append.payload,
                } };
            },
            .overwrite => |overwrite| blk: {
                assertContained(frame_bytes, overwrite.payload);
                break :blk .{ .overwrite = .{
                    .session_id = overwrite.session_id,
                    .payload = overwrite.payload,
                } };
            },
            .close_session => |close| .{ .close_session = .{ .session_id = close.session_id } },
            .repeat => |repeat| .{ .repeat = .{
                .session_id = repeat.session_id,
                .timeout_secs = repeat.timeout_secs,
            } },
            .commit_compensation_delivery => |ack| blk: {
                if (ack.err) |err| assertContained(frame_bytes, err.desc);
                break :blk .{ .delivery_ack = .{
                    .session_id = ack.session_id,
                    .seq_id = ack.seq_id,
                    .err = ack.err,
                } };
            },
            // A server-to-client op, or a greeting after the greeting: no
            // client sends one, so the frame is at fault.
            .handshake,
            .handshake_result,
            .handshake_reverse,
            .handshake_reverse_result,
            .commit_create,
            .commit_append,
            .commit_overwrite,
            .commit_close,
            .commit_repeat,
            .commit_pulse,
            .compensation_delivery,
            => .{ .invalid = .{ .code = .protocol_error } },
        };
    }
};

/// One decoded peer frame. `record` borrows the reorder slot, so the same
/// dispatch-scoped lifetime applies as for `ClientFrame`.
pub const PeerFrame = union(enum) {
    pulse: void,
    pulse_ack: void,
    decision: cluster_transport.DecisionPayload,
    record: cluster_transport.FrameView,
    /// A consensus/control code this build does not know: `.retry` today.
    unknown_op: u8,
    /// A frame the transport cannot use, whole or inside: `.death` today.
    malformed: Malformed,

    /// The transport failures that make a frame unusable: the frame itself
    /// could not be split, or the decision payload inside it did not decode.
    pub const Malformed = cluster_transport.DecodeFrameError || cluster_transport.PayloadError;

    /// Projects one split frame. Every borrowed slice stays valid only until
    /// the dispatch that received it returns; `frame_bytes` is the frame the
    /// view was split from, and the borrowing is checked against it in a debug
    /// build.
    pub fn fromView(view: cluster_transport.FrameView, frame_bytes: []const u8) PeerFrame {
        assertContained(frame_bytes, view.payload);
        if (view.envelope) |envelope| assertContained(frame_bytes, envelope.decisions);

        return switch (view.op_code) {
            cluster_transport.OP_PULSE => .{ .pulse = {} },
            cluster_transport.OP_PULSE_ACK => .{ .pulse_ack = {} },
            cluster_transport.OP_DECISION => blk: {
                const decision = cluster_transport.decodeDecision(view.payload) catch |err|
                    break :blk .{ .malformed = err };
                break :blk .{ .decision = decision };
            },
            cluster_transport.OP_CREATE,
            cluster_transport.OP_APPEND,
            cluster_transport.OP_OVERWRITE,
            cluster_transport.OP_CLOSE,
            cluster_transport.OP_REPEAT,
            cluster_transport.OP_COMPENSATE,
            cluster_transport.OP_ISOLATE,
            cluster_transport.OP_CAPTURE,
            cluster_transport.OP_CAPTURE_COMPENSATE,
            cluster_transport.OP_CAPTURE_FINISH,
            cluster_transport.OP_NOP,
            cluster_transport.OP_BASE,
            cluster_transport.OP_DELAY,
            cluster_transport.OP_PARK,
            => .{ .record = view },
            else => .{ .unknown_op = view.op_code },
        };
    }
};

pub const Context = struct {
    ring_slots: *slots.RingSlots,
    cross_slots: *cross_task_slots.CrossTaskSlots,
};

/// Projects one completion onto the event it represents. Read-only: never
/// retires a slot, never releases a cross-task slot, never resyncs a ring,
/// never logs, never pushes.
pub fn of(ctx: Context, cqe: zigring.CQE) CQEView {
    const task_idx = cqe.taskIdx();
    if (isReserved(task_idx)) return reservedView(ctx, cqe);
    if (cqe.res < 0) return reject(cqe);

    const task = ctx.ring_slots.get(task_idx) orelse
        return .{ .ignored = .{ .task_idx = task_idx } };
    return trackedView(task_idx, task, cqe) orelse
        .{ .ignored = .{ .task_idx = task_idx } };
}

/// Whether `task_idx` is one of the reserved control values. Reserved values
/// sit far above every slot index, and the check runs before the slot table so
/// a control message can never be mistaken for a tracked operation.
pub fn isReserved(task_idx: u64) bool {
    for (messages.reserved_task_indices) |reserved| {
        if (task_idx == reserved) return true;
    }
    return false;
}

/// A switch without `else`: a new `TaskCtx` variant fails the build here
/// before it can silently fall through the projection.
pub fn ownedByIndex(tag: std.meta.Tag(slots.TaskCtx)) bool {
    return switch (tag) {
        .wal_flush,
        .file_read,
        .greeting_send,
        .frame_send,
        .frame_recv,
        .peer_close,
        .pulse,
        .predicate_timeout,
        .keepalive_tick,
        .connect,
        .connect_deadline,
        .greet_send,
        .verdict_read,
        .reply_deadline,
        .retry_timer,
        .client_recv,
        .client_send,
        .client_close,
        .timeout,
        => true,
        .idle,
        .accept,
        .peer_accept,
        .greet_read,
        .greet_deadline,
        .reply_send,
        .recv,
        .close,
        .accept_once,
        .logging,
        .comp_connect,
        .comp_greet_send,
        .comp_greet_read,
        .comp_reply_read,
        .comp_deadline,
        .client_greet_read,
        .client_ack_send,
        .client_deadline,
        => false,
    };
}

/// Whether `slice` is a subrange of `bytes`. Every borrowed field a view
/// carries must satisfy this: the frame buffer it points into is only valid
/// for the dispatch that received it.
pub fn containedIn(bytes: []const u8, slice: []const u8) bool {
    const base = @intFromPtr(bytes.ptr);
    const start = @intFromPtr(slice.ptr);
    if (start < base) return false;
    const offset = start - base;
    if (offset > bytes.len) return false;
    return slice.len <= bytes.len - offset;
}

fn assertContained(bytes: []const u8, slice: []const u8) void {
    // An empty slice may point anywhere: a decoder that found no bytes has
    // nothing borrowed and nothing to check.
    if (slice.len == 0) return;
    std.debug.assert(containedIn(bytes, slice));
}

fn reject(cqe: zigring.CQE) CQEView {
    return .{ .ioring_reject = .{
        .task_idx = cqe.taskIdx(),
        .errno = cqe.errno(),
        .final = !cqe.hasMore(),
    } };
}

fn reservedView(ctx: Context, cqe: zigring.CQE) CQEView {
    return switch (cqe.taskIdx()) {
        // The launch broadcast is a no-op for an index: it ignores the socket
        // fd and keeps working off its own ring.
        messages.StartWorkIdx => .{ .control = .{ .start_work = {} } },
        messages.ShutdownDemandIdx => .{ .control = .{ .shutdown_demand = .{
            .kind = shutdownKind(cqe.res),
            .res = cqe.res,
        } } },
        messages.WheelTickIdx => .{ .control = .{ .wheel_tick = {} } },
        messages.InflightTickIdx => .{ .control = .{ .inflight_tick = {} } },
        messages.SnapshotTickIdx => .{ .snapshot = .{ .tick = {} } },
        messages.CrossTaskMessageIdx => crossTaskView(ctx, cqe),
        else => .{ .ignored = .{ .task_idx = cqe.taskIdx() } },
    };
}

fn shutdownKind(res: i32) ShutdownKind {
    return switch (res) {
        messages.SoftShutdownMsgResult => .soft,
        messages.HardShutdownMsgResult => .hard,
        // `MSG_RING` hands the sender's `msg_result` over verbatim, so an
        // unknown value is a vocabulary mismatch, not a stop.
        else => .unknown,
    };
}

fn crossTaskView(ctx: Context, cqe: zigring.CQE) CQEView {
    // A negative `res` is corruption, not an event: the slot is invalid, so
    // there is nothing to copy out and nothing to release.
    if (cqe.res < 0) return reject(cqe);

    const slot: u32 = @intCast(cqe.res);
    // Copied by value: releasing the slot is the dispatcher's business, and
    // the view must not point into a slot the dispatcher may already have
    // handed back.
    const task = ctx.cross_slots.at(slot).*;

    return switch (task) {
        .ClientLink => |payload| .{ .client = .{ .link = .{
            .cross_slot = slot,
            .payload = payload,
        } } },
        .CompensationLink => |payload| .{ .client = .{ .compensation_link = .{
            .cross_slot = slot,
            .payload = payload,
        } } },
        .CompensationLinkFailed => |payload| .{ .client = .{ .compensation_link_failed = .{
            .cross_slot = slot,
            .payload = payload,
        } } },
        .PeerLink => |payload| .{ .p2p_consensus = .{ .link = .{
            .cross_slot = slot,
            .payload = payload,
        } } },
        // Everything else is the elephant's reply to the snapshot procedure.
        else => .{ .snapshot = .{ .reply = .{
            .cross_slot = slot,
            .task = task,
        } } },
    };
}

/// The link identity of a context that reached the ring through its slot.
pub fn linkOf(ctx: anytype) Link {
    return .{ .host_idx = ctx.host_idx, .epoch = ctx.epoch };
}

fn trackedView(task_idx: u64, task: slots.TaskCtx, cqe: zigring.CQE) ?CQEView {
    const res: usize = @intCast(cqe.res);

    return switch (task) {
        // A flush in flight: its completion reclaims the buffer and advances
        // the writer's queue. Whether `wrote` is a whole number of blocks is
        // the leaf's check, not the projection's.
        .wal_flush => |flush| .{ .wal = .{ .flush = .{
            .task_idx = task_idx,
            .writer = flush.writer,
            .wrote = @intCast(cqe.res),
        } } },
        .file_read => |read| .{ .wal = .{ .file_read = .{
            .task_idx = task_idx,
            .process = read.file_process,
            .offset = read.offset,
            .got = res,
        } } },
        .greeting_send => |send| .{ .p2p_consensus = .{ .greeting_send = .{
            .task_idx = task_idx,
            .link = linkOf(send),
            .sent = res,
        } } },
        .frame_send => |send| .{ .p2p_consensus = .{ .frame_send = .{
            .task_idx = task_idx,
            .link = linkOf(send),
            .record = send.record,
            .sent = res,
        } } },
        .frame_recv => |recv| if (cqe.res == 0)
            .{ .p2p_consensus = .{ .frame_closed = .{
                .task_idx = task_idx,
                .link = linkOf(recv),
            } } }
        else
            .{ .p2p_consensus = .{ .frame_recv = .{
                .task_idx = task_idx,
                .link = linkOf(recv),
                .got = res,
            } } },
        .peer_close => |close| .{ .p2p_consensus = .{ .peer_close = .{
            .task_idx = task_idx,
            .link = linkOf(close),
        } } },
        .pulse => |pulse| .{ .p2p_consensus = .{ .pulse = .{
            .task_idx = task_idx,
            .link = linkOf(pulse),
            .sent = res,
        } } },
        .predicate_timeout => |deadline| .{ .p2p_consensus = .{ .predicate_timeout = .{
            .task_idx = task_idx,
            .link = linkOf(deadline),
        } } },
        .keepalive_tick => |tick| .{ .p2p_consensus = .{ .keepalive_tick = .{
            .task_idx = task_idx,
            .link = linkOf(tick),
            .final = !cqe.hasMore(),
        } } },
        .connect => |dial| .{ .p2p_consensus = .{ .connect = .{
            .task_idx = task_idx,
            .link = linkOf(dial),
        } } },
        .connect_deadline => |deadline| .{ .p2p_consensus = .{ .connect_deadline = .{
            .task_idx = task_idx,
            .link = linkOf(deadline),
        } } },
        .greet_send => |send| .{ .p2p_consensus = .{ .greet_send = .{
            .task_idx = task_idx,
            .link = linkOf(send),
            .sent = res,
        } } },
        .verdict_read => |read| if (cqe.res == 0)
            .{ .p2p_consensus = .{ .verdict_closed = .{
                .task_idx = task_idx,
                .link = linkOf(read),
            } } }
        else
            .{ .p2p_consensus = .{ .verdict_read = .{
                .task_idx = task_idx,
                .link = linkOf(read),
                .got = res,
            } } },
        .reply_deadline => |deadline| .{ .p2p_consensus = .{ .reply_deadline = .{
            .task_idx = task_idx,
            .link = linkOf(deadline),
        } } },
        .retry_timer => |retry| .{ .p2p_consensus = .{ .retry_timer = .{
            .task_idx = task_idx,
            .link = linkOf(retry),
        } } },
        .client_recv => |recv| if (cqe.res == 0)
            .{ .client = .{ .recv_closed = .{
                .task_idx = task_idx,
                .conn = recv.conn,
            } } }
        else
            .{ .client = .{ .recv = .{
                .task_idx = task_idx,
                .conn = recv.conn,
                .got = res,
            } } },
        .client_send => |send| .{ .client = .{ .send = .{
            .task_idx = task_idx,
            .conn = send.conn,
            .sent = res,
        } } },
        .client_close => |close| .{ .client = .{ .close = .{
            .task_idx = task_idx,
            .conn = close.conn,
        } } },
        // Owned by this ring, but there is nothing to dispatch: the completion
        // only retires the slot.
        .timeout => null,
        // Front-owned variants and `idle` never reach this ring's dispatcher.
        .idle,
        .accept,
        .peer_accept,
        .greet_read,
        .greet_deadline,
        .reply_send,
        .recv,
        .close,
        .accept_once,
        .logging,
        .comp_connect,
        .comp_greet_send,
        .comp_greet_read,
        .comp_reply_read,
        .comp_deadline,
        .client_greet_read,
        .client_ack_send,
        .client_deadline,
        => null,
    };
}

comptime {
    if (@import("builtin").is_test) {
        @import("cqe_view_test.zig").run(@This());
    }
}
