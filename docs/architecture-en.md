# mpy6a Architecture

mpy6a is a Saga-pattern driver. It provides durable, replicated "mini-WALs" —
sessions — in which clients record intents before performing external work. If
the work succeeds, the client closes the session. If it fails or its outcome is
uncertain, the client asks for the session to be replayed after a delay so a
compensator can undo the work.

This document describes the current implementation. Where old design notes
disagree with the code, the code is authoritative. The consensus protocol is
described separately in [`consensus.md`](consensus.md); the client wire protocol
is in [`client-protocol.md`](client-protocol.md).

## 1. System model

- A **shard** is a federation of independent replication groups. Interaction
  between shards is intended to be minimal (offline rebalancing and load
  distribution); there is no live cross-shard transaction protocol.
- A **replication group** has `F = 2f + 1` hosts connected by peer links for
  quorum confirmation. `F` is configured by `wal.hosts`; the local host is
  `host_index`.
- Each host is one process with one **front** thread, `indexes` **index**
  threads, and `elephants` **elephant** threads. An index thread owns one
  replicated data set and one WAL log per host of the replication group, for
  its own `index_id`. Thus a physical server holds `F * indexes` WAL files.
- A **session** is a durable intent log owned by one index. Its data is a list
  of length-prefixed chunks and metadata: the original session id, compensator
  name, retry count, and stored bytes.
- A **compensator** is a named service configured in `compensators`. The
  session's compensator receives its stored bytes when compensation is due.

The client-facing pseudo-Go API is:

```go
// `!T` means `(T, error)`; `!_` means `error`.
type Client interface {
    Create(compensator string, payload []byte) !Session
}

type SessionClient interface {
    Append(payload []byte) !_
    Overwrite(payload []byte) !_
    Close() !_
    Repeat(secs uint32) !_
}

func CompensationHandler(origSessionID u128, compensationsCount u32,
    assembledPayload []byte, session SessionClient) !_
```

Operations within one session are strictly sequential (half-duplex). A client
waits for the commit reply before sending the next mutating operation on that
session. The `pulse` operation is the one exception: it is a liveness refresh
that does not wait for in-flight work.

### Failure handling summary

- **Client disconnect / connection close**: active sessions owned by the
  connection are queued for compensation by the next server pass with
  `repeat{attempted = false}` and a due time of `now + compensation_delay`.
- **Session pulse expiry**: the session is queued with `repeat` carrying
  `attempted = delivery_started`, so an already-started delivery counts as a
  failed attempt.
- **Host failure**: survivors isolate the lost host in its current epoch,
  freeze its state at a cutoff, and run a capture chain that moves its active
  sessions and compensation queue to a surviving host. The restarted host
  re-isolates its old epoch before serving client traffic again.
- **Compensator failure, refusal, or red backpressure**: delivery is retried
  with `repeat`; retry accounting is part of the replicated state.

## 2. Client and session model

### Identifiers

The canonical full state/session identifier is 128 bits:

```
host_id: u8 | index_id: u16 | epoch_id: u40 | index: u64
```

`index` is the slice number within the current epoch. A session id is minted
from the current state index when the session is created; the owning index is
encoded in `index_id`. A full state index is also used for log positions and as
the `state_id` of a consensus record.

A session's persisted data (`SessionData`) is:

| Field | Meaning |
| --- | --- |
| `original_id: u128` | Original session id, preserved across compensation generations. |
| `compensator` | Name of the configured compensator service. |
| `retry_count: u32` | Number of failed compensation attempts; starts at 0. |
| `data` | Stored chunks, each encoded as `uvarint(len) || payload`. |

Runtime session fields include the current id, `index_idx` (slice at which the
current operation was accepted), `upgrade_idx` (next id after the operation
completes), `wheel_idx` (pulse-wheel handle), `order_idx` (slot in the capture
order list), `last_active_ns`, `delivery_started`, and the owning connection
pool slot plus generation. The client dispatcher states are `ExpectOp`,
`ExpectConsensus`, and `ExpectAcceptedFlush`; these are runtime states and are
not part of the snapshot.

### Session lifecycle and connection affinity

1. The front accepts a TCP connection, performs the direct handshake, chooses
   an accepting index round-robin among the configured indexes (excluding the
   client's excluded index ids), and hands the socket to that index. The index
   exclusively owns the socket from the first frame after the handshake.
2. `create` is recorded in the owning index's log, replicated through
   consensus, and committed. The assigned session id is the record's state
   index. The compensator name must name a configured compensator.
3. `append` adds one chunk; `overwrite` replaces all stored chunks with one;
   `close_session` removes the active session and its data without scheduling
   compensation; `repeat(timeout_secs)` moves the active session into the
   compensation queue with an absolute due time.
4. Active sessions are held in memory. A session id owned by another index is
   refused with `foreign_index`; an inactive id is refused with
   `unknown_session`. The configured `session_max_bytes` caps stored bytes
   including chunk length prefixes.
5. A client connection can also declare a compensator name in the handshake.
   The shard may then use that connection for outgoing compensation deliveries
   for that compensator, or dial one of the compensator's configured addresses
   and perform a reverse greeting.

### Liveness, load reports, and half-duplex gates

- Connection-level ping uses `shard_ping_timeout`. After one full silent period
  the shard sends `ping`; after a second silent period it closes the connection.
  The client's `client_ping_timeout_s` must be strictly below half the shard
  timeout.
- Session-level liveness uses `shard_pulse_timeout`. The client refreshes active
  sessions with `pulse`; the configured `client_pulse_refresh_ms` must be
  strictly below half the shard timeout. A session's idle timer is armed on
  create, refreshed on operation traffic and compensation progress, and queues
  the session on expiry.
- While one mutating operation is in flight on a session, another
  `append`/`overwrite`/`close_session`/`repeat` for that session is refused with
  `backpressured` without writing a record. `pulse` is always allowed.
- A client or compensator connection may send `busy` reports (`cpu`, `io`,
  `mem` fractions and a `force` level). A report older than
  `compensator_metrics_stale` is treated as green. A red connection is skipped
  for new deliveries when the compensator's backpressure policy is
  `respect_red`, and allowed when it is `ignore_red`. Among allowed connections
  the shard chooses the best load class and then a session-seeded connection.
- Closing a connection does not delete its active sessions; the next pass
  queues them for compensation. A session rebound to another connection stays
  active. Teardown at shutdown places no `repeat` records.

### Compensation delivery

When the queue head is due, the index records a `compensate{new_id,
original_id}` record. Applying it removes the queued blob, creates an active
session under `new_id`, and makes it a live compensation delivery on the owning
index.

- Delivery is chunked with `compensation_delivery`. The first frame is the head
  (sequence 0, carrying `original_id` and `repeats`); later frames carry
  explicit sequence numbers and continuation payload chunks. `final` marks the
  last byte of stored data.
- `commit_compensation_delivery` is cumulative: acknowledging sequence `n`
  confirms all frames up to `n`. Acknowledgements must arrive on the same
  connection generation that carried the delivery.
- An acknowledgement deadline (`compensation_ack_timeout`, default 1 s) starts
  when the oldest unconfirmed frame is sent. On expiry the shard resends from
  the last confirmed sequence plus one, up to
  `compensation_max_retransmits` retransmits (default 3); a following expiry
  fails the attempt.
- A failed attempt records `repeat{session_id, retry_time, attempted}` with a
  due time of `now + compensation_delay`. `attempted` is true iff the head
  frame was already sent; only `attempted = true` increments `retry_count`.
  If `compensation_max_attempts` is non-zero and the failed attempt count
  reaches it, the session is closed terminally instead of being queued.
- A delivery without an allowed connection is not started; it is queued again
  with `attempted = false` after a delay.
- Successful final acknowledgement leaves the session active under the new id;
  the compensator must finish it with `close_session` or `repeat`, keeping it
  alive with `pulse` while it works.

### Compensation queue

The compensation queue is part of the applied replicated state
(`IndexState.replay_queue`), not a cache. Two replicas that applied the same
records hold byte-identical queues in the same order.

- Ordering is the numeric pair `(retry_time, session_id)`. `retry_time` is an
  absolute `CLOCK_REALTIME` nanosecond deadline computed by the record author;
  applying a record never reads the clock.
- A blob is `retry_time: u64 | session_id: u128 | uvarint(len) || SessionData`.
- A session enters the queue through applied records only: client `repeat`,
  pulse expiry, failed delivery, connection break, `capture` (active sessions),
  or `capture_compensate` (already queued blobs moved byte-for-byte without
  changing their due time).
- `delay{retry_time}` moves only the archived head's due time forward. It is
  planned by the index ticker, not by a separate consensus role.
- The index has a fixed 500 ms wheel ticker. One pass examines the due head
  and plans at most one of: `close` if the compensator name is no longer in the
  registry, `compensate` if a suitable connection exists, `delay` after
  requesting a reverse dial if a free compensator address exists, or `delay`
  with `compensation_delay` otherwise. A guard avoids planning a second record
  while the previous plan for the same head is undecided.
- The queue currently lives only in memory as part of `IndexState`. Its entire
  contents are included in snapshots and rebuilt from WAL replay, but there is
  no dedicated disk-backed queue structure yet; large queues are bounded by
  RAM, and disk spilling (a simplified LSM-like structure) is planned.

## 3. Shard and host architecture

### Shard and terminology

A shard is `F = 2f + 1` hosts connected by peer links; quorum is `F/2 + 1`.
Within a consensus protocol, a "host" is the logical pair `(host_id, index_id)`
for a fixed index: index `N` on one physical host talks only to index `N` on
the other hosts. Different index numbers do not share consensus state, so each
index thread is effectively an independent consensus participant.

### Threads and io_uring

Host work is built on `io_uring`. Each subject — the single front, every index,
and every elephant — owns an `io_uring` ring. Index threads are pinned to the
cores in `index_cores`; the front and elephants are unpinned. The kernel
polling thread count is `sqpoll_threads` (used to avoid `sys_enter` on
fast-path submissions). Cross-thread work is passed through preallocated
cross-task slots and io_uring messages; hot paths stay thread-local without
locks or atomics.

Thread roles, in ring order:

- **Front** (ring 0): accepts client connections and peer connections,
  performs the initial handshake, and hands sockets to the selected index. It
  also performs compensator reverse dials on request and returns the connected
  link to the index.
- **Indexes** (one per configured index): own data sets and consensus logs for
  every host of the replication group at that index; process client protocol
  frames; plan and apply consensus records; write and flush WALs; run the pulse
  wheel, compensation ticker, capture-chain ticker, survivor/isolation ticker,
  restart state machine, catch-up requester/responder, and snapshot control
  plane.
- **Elephants**: background workers for blocking or heavy work, currently
  snapshot file operations (create/dump/cleanup, received-snapshot adoption)
  and other cross-task work. They hold no session state and communicate through
  cross-task slots.

### Front routing

- Client connections: the front parses the greeting, checks version, declared
  compensator name and timeout predicates, and chooses an index round-robin
  over non-excluded indexes whose accept gate is open. It sends
  `handshake_result` and hands the socket exclusively to that index. The index
  never sees the greeting again; it starts at the next frame.
- Peer connections: the front accepts on the peer listener, parses the greet,
  validates version, `host_idx`, `index_idx`, `ring_ops_exponent`, and the
  compensator registry digest, sends the reply, and hands the socket to the
  index thread named by the peer's `index_idx`.
- Compensator reverse dials: an index that wants a connection to a compensator
  address posts a `CompensationRequest`; the front dials the address, sends
  `handshake_reverse`, validates the reply, and posts either `CompensationLink`
  or `CompensationLinkFailed` back to the index. One live connection occupies
  each `(compensator_id, addr_idx)` slot.
- The front never reads or writes application payloads after a socket is handed
  over. `close_conn` and protocol errors are handled by the owning index.

### Process startup and shutdown

Startup runs in two phases: worker threads are spawned and report
`INITIALIZED`; the process then creates the client listener (and the peer
listener when `cluster` is configured), broadcasts `START_WORK`, and waits for
a stop signal or a runtime fatality. Shutdown has a soft phase that lets
started operations drain and a hard phase that stops at the next completion
boundary; each index flushes WAL tails (in `shmem` mode) and closes links
before reporting done.

## 4. Storage architecture

### WAL modes and layout

Every pair `(host_id, index_id)` has its own WAL file (one per logical host slot
of an index), written through a battery of `buffers` slots of `lba` bytes. The
two modes are:

- **`shmem`**: the battery is a tmpfs file (default path configured by `shm`,
  e.g. `/dev/shm/mpy6a.battery`). It survives a process crash but not a reboot.
  On shutdown the live tail is written to the WAL file and restored at startup;
  if the battery loses its frontier, a verified file parse supplies recovery.
- **`pmem`**: the battery is a persistent-memory device (`device`, e.g. a DAX
  device). It survives a process crash; writes publish through `CLWB`/`SFENCE`
  so durability does not depend on quorum alone.

WAL details:

- A WAL is divided into 1 MiB CRC32C-protected blocks; records never cross a
  block. A record is framed as `state_idx: u128 | uvarint(len) | op bytes`.
  The outer `state_idx` is a non-decreasing chain revision, while the canonical
  consensus slice travels inside the record body for consensus entries.
- Each battery area has a data array, one 64-byte `BufferHeader` per buffer,
  and a 64-byte control line used for snapshot adoption marks. Header
  publication is commit-last: data is written before the header that makes it
  visible.
- A writer keeps at most one flush in flight, uses direct/`RWF_DSYNC` writes,
  and walks the battery/control lines on reopen to find the valid prefix,
  torn tail, or terminator. Recovery rejects torn metadata and stops at a
  terminator or stale lap.
- Consensus entries are tagged inside the opaque WAL op with `CLGWAL1\0` and
  carry either a record body with its status or a terminal verdict for an
  existing position. Untagged WAL ops follow the legacy data-set replay path.

### Snapshots

Snapshots are local and performed without consensus. Parameters are
`snapshots.interval`, `snapshots.size_barrier`, `snapshots.slots` (process-wide
parallel procedure limit), and `snapshots.registry_keep`.

A procedure begins when a pair's live writer extent reaches `size_barrier` and
a slot is available. The ticker selects one pair, fixes its state tag `X`,
and runs:

1. The owning index clones the pair's `IndexState` (sessions, compensation
   queue, order list, terminal slice, applied horizons) and its own log's
   consensus sections (isolation registry, capture chains, last `Base`
   horizons). The clone is passed to an elephant.
2. The elephant creates the new WAL file under its final name (truncate +
   sync) and returns the descriptor. The index opens a composite writer that
   duplicates subsequent events to the new and old WALs, new side first. An
   event completes only when both sides' flushes cover it.
3. The elephant dumps the clone and consensus sections into the snapshot file
   and atomically rewrites the index's `registry.jsonl` line with the new
   snapshot path, WAL path, and state tag (`pending` + sync + rename). This
   registry line is the commit point.
4. On success the index swaps to the new WAL and retires the old files; on a
   dump/registry failure it reverts to the old writer and cleans up the new
   files. A create failure unwinds without a writer. An old-side WAL fault
   freezes the front; a new-side or terminal WAL fault stops the thread. A
   corrupt registry is a process-level fatality.
5. Snapshot files contain the full dumped state: version 1, sessions, replay
   queue, order list, terminal slice, isolation registry, capture chains,
   applied horizons, and the last `Base` of every log. The snapshot's file name
   carries the state tag.

The registry retains the last `registry_keep` lines per hosted host; the last
line naming a host wins. Startup runs an adoption rule first so a crash between
a snapshot adoption's commit point and the pair-area copy is completed forward.

### Catch-up and snapshot transfer

A lagging index catches up a mirrored log from a peer in two phases:

1. **Log streaming**: `OP_DELIVER_LOG` requests records after a known state.
   The responder serves from its live in-memory ring when the requested range
   is still resident, otherwise from the pair WAL after the snapshot retention
   floor. Delivery is stop-and-wait in bounded chunks with
   `DELIVER_LOG_RESPONSE` and `DELIVER_LOG_COMMIT`. If the request is below the
   responder's floor, it answers `out_of_date` with the floor state.
2. **Snapshot transfer**: when a responder answers `out_of_date` with a
   snapshot floor strictly ahead of the requester's local frontier, the
   requester requests `DELIVER_SNAPSHOT` from that peer. The
   responder pins a committed snapshot line and its descriptor and streams a
   header (`host_idx`, `index_idx`, `state`, `dump_len`), dump chunks, and a
   terminating empty `.log` chunk. The receiver validates that
   the snapshot is strictly ahead of its local applied frontier and not older
   in epoch, then performs durable adoption: write the snapshot, create the new
   tagged WAL, publish the pair-area adoption mark, and rewrite the registry as
   the commit point; an elephant performs the file I/O and the index completes
   the in-memory install. After the install, ordinary log catch-up resumes from
   the new frontier if a gap remains.

Catch-up triggers on peer link establishment and after local recovery when the
applied frontier is behind a known or observed frontier. The requester prefers
the log's author first, then eligible peers in ascending host id order, with
bounded backoff and cancellation when a source becomes silent, isolated, or
disconnected.

### Startup recovery

For each pair, recovery runs in this order: the snapshot adoption rule, the
last registry line for the host, the snapshot load (installing its data set and
consensus sections), opening the pair WAL writer and walking the battery (with
the `shmem` file fallback), bring-tail for an aborted adoption, and replay.

For a tagged consensus WAL the pair builds a recovery tail of records and
verdicts and installs it through the consensus driver. Recovery derives
verdicts from explicit tagged statuses, deterministic `Nop`/`Base` rules, and
envelopes, with the horizon watermark rejecting records above the safe
frontier; unresolved tails apply as rejected. A cold/recovered index then
either re-isolates its durable epoch (clustered mode with durable prior state)
or becomes operational immediately (cold start, `dev`, or single-host mode),
and queues catch-up for logs whose applied frontier is behind the observed one.

## 5. Configuration and operations

### Selected configuration keys (defaults)

The document format is siggy text. `wal` is required; all other blocks have
defaults. Validation rules are in `src/config.zig`.

| Section | Key | Default | Meaning |
| --- | --- | --- | --- |
| server | `bind` / `port` | `localhost` / `60006` | Client listener. |
| server | `indexes` | `4` | Index threads. |
| server | `index_cores` | `{4,5,6,7}` | Cores for index threads (`indexes` entries, distinct). |
| server | `elephants` | `1` | Background worker threads. |
| server | `host_index` | `0` | This host's index inside the replication group. |
| server | `queue_depth` | `4096` | Ring queue depth. |
| server | `init_timeout` / `shutdown_timeout` | `8s` / `8s` | Startup and shutdown bounds. |
| server | `cross_task_slots` / `accept_backlog` | `4096` / `1024` | Cross-thread slots and accept backlog. |
| server | `pending_handoffs` | `0` (accept backlog) | Client handoff table size. |
| server | `sqpoll_threads` | `1` | Kernel SQPOLL thread count. |
| server | `ring_slots_capacity` | `4096` | Per-ring task slot capacity. |
| consensus | `ring_ops_exponent` | `12` | Log operation-ring exponent (`2^n` slots, range `4..14`). |
| consensus | `base_interval` | `1024` | Slices between `Base` records. |
| consensus | `isolation_window_ms` | `2000ms` | Silence before a survivor proposes isolation. |
| consensus | `compensation_delay` | `10s` | Delay before a captured/session-queue retry. |
| consensus | `inflight_timeout_ticks` | `20` | In-flight consensus position expiry. |
| client | `client_handshake_timeout` | `5s` | Bound on direct/reverse handshakes. |
| client | `shard_ping_timeout` | `10s` | Connection silence threshold. |
| client | `shard_pulse_timeout` | `4000ms` | Session liveness timeout. |
| client | `session_max_bytes` | `16384` | Maximum stored session bytes. |
| client | `compensator_delay` | `1s` | Delay when dialing a compensator or retrying a busy address. |
| client | `compensator_metrics_stale` | `30s` | Age after which `busy` metrics are green. |
| client | `compensation_max_attempts` | `0` | Failed-attempt cap (0 = unlimited). |
| client | `compensation_max_retransmits` | `3` | Delivery retransmit cap. |
| client | `compensation_ack_timeout` | `1000ms` | Delivery acknowledgement deadline. |
| client | `max_client_conns` | `1024` | Per-index client connection cap. |
| client | `compensator_dials` | `64` | Front's concurrent outbound dial cap. |
| WAL | `wal = shmem { ... }` / `pmem { ... }` | required | `dir`; `shmem.shm` or `pmem.device`; `buffers = 32`, `hosts = 1`, `lba = 4KiB`. |
| snapshots | `interval` / `size_barrier` | `60s` / `256MiB` | Snapshot tick and start threshold. |
| snapshots | `slots` / `registry_keep` | `8` / `8` | Process-wide procedures / registry lines per host. |
| cluster | `peer_port`, `peers` | required when `hosts > 1` | Peer listener port and per-host IPv4/`localhost` list (own slot empty). |
| cluster | `reorder_window` / `inflight_frames` | `16` / `8` | Reorder window (power of two) and in-flight send buffers. |
| cluster | `handshake_slots` / `handshake_timeout` | `64` / `5s` | Peer handshake table and timeout. |
| cluster | `pulse_timeout` / `keepalive_interval` | `1s` / `5s` | Link liveness and keepalive. |
| compensators | `name = { id, conns, policy, backpressure }` | empty | Static registry: unique `id`, ordered addresses, yellow/red thresholds, `respect_red` or `ignore_red`. |

`cluster` must be absent when `wal.hosts() == 1` and present exactly when
`wal.hosts() > 1`. `isolation_window_ms` must exceed `cluster.pulse_timeout`.
`compensators` has at most 1024 names of 1..255 bytes, each with 1..255
addresses; address order defines `addr_idx`, and `policy`/`backpressure` do not
take part in the registry digest.

### Runtime mode

Single-host/`dev` mode is selected by the absence of `cluster` (equivalently
`wal.hosts() == 1`). In `dev` mode there are no peer links; every accepted
record is committed immediately and applied, and `Nop`/`Base`/envelope decision
machinery is not used for quorum. WAL durability and snapshots still apply.
The CLI is `mpy6a run [-c path]` (default `mpy6a.cfg`), `mpy6a config
show-dev` to print the development configuration, and `mpy6a config validate`.

### Platform requirements and observability

- **OS/runtime**: Linux 7.0.0+ with the required `io_uring` features; Zig 0.17.
  The implementation is Linux-specific (`io_uring`, `/dev/shm`, Linux system
  calls), not Harmony OS.
- **Storage**: `shmem` tmpfs battery works without special hardware when
  quorum durability is sufficient; `pmem` (CXL/NVDIMM/DAX) provides
  hardware-level durability.
- **Observability**: structured lifecycle logs (pretty or JSON logging) and
  in-memory per-log counters emitted by the index batch loop:
  `positions_awaiting_quorum`, `rejected_by_explicit_vote`,
  `rejected_by_delivery_loss`, `rejected_by_timeout`. There is no external
  metrics subsystem; counters are cumulative per process and not persisted.
  Isolation, capture-chain, restart, catch-up, and snapshot transitions emit
  structured lifecycle events with deduplication.

### Known limitations / status

- Compensation queues are currently in-memory only (persisted through
  snapshots and WAL replay); disk spilling with an LSM-like structure is
  planned.
- Automatic shard rebalancing is not implemented.
- The compensator registry is static configuration; there is no runtime
  resolver for compensator endpoints.
- Accepted operations require the consensus quorum in clustered mode; a
  minority host cannot serve writes until it rejoins and catches up, by design.

## 6. Cross-references

- [`consensus.md`](consensus.md) — consensus log records, quorum decisions,
  apply invariants, isolation/capture chains, horizons, transport, and catch-up.
- [`client-protocol.md`](client-protocol.md) — client and compensator wire
  protocol, error codes, liveness, and delivery details.
- [`compensation-queue.md`](compensation-queue.md) (in Russian) — detailed
  queue blob format, ordering, ticker, and transfer rules.
- [`architecture.md`](architecture.md) (in Russian) — original Russian
  architecture draft, kept as historical reference.
- [`consensus-network-protocol.md`](consensus-network-protocol.md) and
  [`CONSENSUS-TOPOLOGY-AND-TRANSPORT.ru.md`](CONSENSUS-TOPOLOGY-AND-TRANSPORT.ru.md)
  (in Russian) — older protocol notes; the current layout is in
  [`consensus.md`](consensus.md) and `src/cluster_transport.zig`.
