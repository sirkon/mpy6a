# mpy6a Consensus

This document describes the consensus log, record set, decision machinery,
failure handling, and peer transport implemented in `src/consensus_driver.zig`,
`src/state.zig`, `src/index.zig`, and `src/cluster_transport.zig`. The system
architecture is described in [`architecture-en.md`](architecture-en.md).

## 1. Scope and terminology

- A **replication group** has `F = 2f + 1` hosts, indexed by `host_id: u8`.
  Quorum is `q = F / 2 + 1`.
- A **host in the consensus protocol** is one logical log owner:
  `(host_id, index_id)` for a fixed index. Index `N` on every physical host
  replicates the same set of `F` logs; different index numbers are independent
  consensus participants.
- A **log** belongs to a `(host_id, index_id)` pair and is authored by that
  pair's index thread. Each index thread keeps one replica of every log of its
  replication group: its own data set and one mirror data set per other host.
- The **full state/session identifier** is:

  ```
  host_id: u8 | index_id: u16 | epoch_id: u40 | index: u64
  ```

  `index` is the slice number within the current epoch. A session id is minted
  as the state index of its `create` record. An epoch starts at slice 1 and
  rises by one after an isolation of the corresponding host.
- Each data set (`IndexState`) contains active sessions keyed by current id,
  the compensation `replay_queue`, the session `order` list, the terminal slice
  of the initial isolation (`terminal`), and the applied frontier vector
  (`applied[F]`). Active sessions and the queue are deterministic functions of
  applied log records.
- A **pair WAL** stores the records and terminal verdicts of one log. Tagged
  consensus entries inside the WAL use magic `CLGWAL1\0` and carry either a
  record body with a status or a terminal verdict for an existing position.
  The outer WAL key is a non-decreasing chain revision; the canonical consensus
  slice travels inside the record body.

## 2. Log records and commit envelopes

### Record body

A consensus log record body is encoded as:

```
op_tag: u8 | payload_len: uvarint | payload |
no_of_decisions: u16 | [start_state_idx: u128 | decisions bitmap]?
```

The trailing decision part is a `CommitEnvelope`; a zero `no_of_decisions`
means there is no envelope and nothing follows. The record tags are:

| Tag | Record | Payload |
| --- | --- | --- |
| 1 | `create` | `compensator: bytes`, initial `payload: bytes` |
| 2 | `append` | `session_id: u128`, `payload: bytes` |
| 3 | `overwrite` | `session_id: u128`, replacement `payload: bytes` |
| 4 | `close` | `session_id: u128` |
| 5 | `repeat` | `session_id: u128`, `retry_time: u64`, `attempted: bool` |
| 6 | `compensate` | `new_id: u128`, `original_id: u128` |
| 7 | `isolate` | `host_id: u8`, `lost_host_state_id: u128` |
| 8 | `capture` | `lost_host_id: u8`, `host_id: u8`, `host_state_id: u128`, `n: u32`, `retry_time: u64` |
| 9 | `capture_compensate` | `lost_host_id: u8`, `host_id: u8`, `host_state_id: u128`, `n: u32` |
| 10 | `capture_finish` | `lost_host_id: u8`, `host_id: u8`, `host_state_id: u128` |
| 11 | `nop` | empty; may carry a `CommitEnvelope` |
| 12 | `base` | `frontier[F]: u128` |
| 13 | `delay` | `retry_time: u64` |

Tag 14 is reserved and rejected. `nop` and `base` are non-mutating records.
`repeat.retry_time` and `capture.retry_time` are absolute `CLOCK_REALTIME`
nanosecond deadlines computed by the author; applying a record never reads the
clock, so replicas derive identical queue order and due times. `repeat` with
`attempted = true` is the only operation that increments `retry_count`.
`compensate.new_id` is the slice of the `compensate` record itself, so the
apply path can mint the new session id deterministically.

### Rings, statuses, and backpressure

Each log has two power-of-two rings sized by `ring_ops_exponent` (2^n slots):
an operation ring (`OpEntry`) and a status ring (`StatusSlot`). The usable
window is `2^n - 1`; one slot is reserved for a decision carrier. The current
head is the first live position and the tail is the next free position. The
status ring may be larger than the live window in retained slots; `envelope`
and coverage logic only work on live positions.

`OpStatus` is `none`, `committed`, or `rejected`. A `StatusSlot` holds:

- `confirmed: u256` — one bit per mirror host that confirmed this position.
  Host id is the bit index; the author's own vote is implicit and takes no bit.
- `hopes: u16` — count of delivery tasks whose vote may still arrive.
- `status` — terminal fate once known.
- `placed_tick` and a runtime `verdict_written` marker (never snapshotted).

A completed frame send is not a vote; only a mirror `Decision` changes
`confirmed`. Repeated confirmations are idempotent through the bit mask. A lost
delivery task reduces `hopes` only if that mirror has not confirmed and the
hope is still counted; a repeated loss of the same task cannot reduce it twice.

The fate rule is:

```
if 1 + popcount(confirmed) >= q          -> committed
else if 1 + popcount(confirmed) + hopes < q -> rejected
else                                      -> none
```

Explicit mirror rejections are terminal immediately. `rejected_update_yourself`
is non-terminal and keeps the delivery task alive for retry; other rejection
kinds (`rejected_you_are_late`, `data_integrity_violated`,
`rejected_already_isolated`) reject the position.

`onMutation` refuses with `error.Backpressured` before touching any ring when
there is not enough room for the record plus a decision carrier; a material
record plus a `Base` planned in the same pass is checked as one sequence.
`dev` mode has no quorum, no carriers, and no mirror tasks; a record is decided
immediately on the log.

### Commit envelope and carriers

A `CommitEnvelope` carries the contiguous resolved prefix of a log's status
ring:

```
start_state_idx: u128
no_of_decisions: u16
decisions: ceil(no_of_decisions / 8) bytes  // bit 1 = committed, 0 = rejected
```

`start_state_idx` is the slice of the status-ring head at build time. Bit 0 is
the head position. The bitmap ends at the first `none` status: an undecided
position never enters an envelope. On decode, unused high bits of the last
byte are ignored; the explicit count disambiguates them.

Envelopes are published in `nop` records (decision carriers) built at batch end
by the author. A carrier covers the resolved prefix that is also applied or
ready to be covered; after it is written, the covered positions leave the
status ring (`status.head` advances). A carrier's own bit is delivered by a
later carrier, which is sufficient because `nop` changes no state. In `dev`
mode no carriers are built.

`Base` records serve as the periodic horizon marker: `onMutation` plans one
before a material record when `base_interval` slices have elapsed since the
last `base` (or the installed base) on that log. Its payload is a vector of
`F` applied frontiers, computed from the author's applied state. `Base` is
non-mutating and deterministically committed; `installBase` ignores a `Base`
whose slice is not greater than the installed one, making the horizon map
monotone. `Base` does not carry a `CommitEnvelope`.

## 3. Commit, propagation, and apply

### Admission

`IndexLogic.admit` runs before planning a user mutation:

- A user operation is refused with `Backpressured` while the host's own
  restart phase is neither `idle` nor `operational`.
- For `append`, `overwrite`, `close`, and `repeat`, the session must be active
  in the local data set and its epoch must equal the data set's current epoch;
  otherwise the operation gets a terminal `rejected_you_are_late` verdict
  without consuming a slice.
- Planning also fences a slice the terminal cutoff has already invalidated and
  enforces the ring capacity described above.

### Durable admission, placement, and decision

`commitMutationStrict` makes records durable before exposing any ring position:

1. Every planned record is persisted to the pair WAL with status `none`, except
   `dev`, `nop`, and `base`, which are persisted as `committed`.
2. If placement already determines an ordinary record's fate (for example a
   single-replica quorum commits immediately, or `1 + placed < q` rejects by
   delivery loss), a separate durable verdict entry is written before the ring
   is exposed.
3. Both rings are pushed; the status slot is initialized with `placed` mirror
   delivery tasks (`notePlaced`). If the fate is still `none`, the counter
   `positions_awaiting_quorum` increments; if rejected immediately, the
   delivery-loss counter increments.
4. The record is published to mirror links with its canonical slice,
   `prev_state_id` (the plan floor), and body. A link that does not fit the
   record is treated as a lost delivery task for that mirror.

Mirror votes arrive as `Decision` frames carrying `state_id` and
`DecisionKind`. When a terminal transition is predicted by a vote or a delivery
loss, the author writes a tagged WAL verdict entry once (`verdict_written`),
then applies the status transition. `noteDecided` advances `decided_head`.
Mirror replicas also learn decisions from record envelopes; a decision bit
persists a verdict if the position is still `none`, then applies the terminal
status and advances `decided_head`.

`onDecision` / `onEnvelope` / `onLostTask` are idempotent: duplicate votes,
reordered decisions, duplicate deliveries, and repeated loss reports converge
to the same statuses.

### Deferred apply

Application is from `applied_head + 1` onward, in slice order. A position
applies when its status is terminal, subject to:

- A committed **mutating** record waits until the successor position's status
  is terminal (depth-one `pending`). This preserves verdict-before-apply: a
  committed mutation is not applied until the log has a decided successor, so
  its verdict has a place in the stream before the record leaves the ring.
- A rejected record or a committed non-mutating record (`nop`, `base`) applies
  without waiting for a successor.
- A committed `isolate` waits until the isolated data set's state has reached
  `lost_host_state_id` (except for a self-authored isolation on the isolated
  host's own log, which already applied every earlier record on that log).
- A committed chain command (`capture`, `capture_compensate`,
  `capture_finish`) waits until its chain exists and its parent point is the
  chain's current committed point; a `capture_finish` also waits until the
  order list (and the foreign chain's replay queue) is empty.
- Rejected mutating records advance the log cursor and the applied horizon but
  do not mutate the session data set. A record fenced out by the current epoch
  likewise applies as a no-op.

`applyPosition` records the applied horizon for every data set of the thread
(`noteApplied`) and frees the record's operation buffer. Every processed
position, including rejected ones, moves the applied frontier so replay and
catch-up skip it later.

### State-machine determinism

`applyDecoded` depends only on the record body, its verdict, and the applied
state:

- `create` allocates the session id from the slice, stores the compensator
  name, original id, zero retry count, and initial chunk.
- `append` adds a chunk; `overwrite` replaces all chunks; `close` removes the
  active session; `repeat` queues the session with the record's absolute due
  time and increments `retry_count` only when `attempted` and the session was
  active.
- `compensate` pops the queue head, decodes its blob, and creates an active
  compensation session under `new_id` with the original metadata.
- `delay` moves the queued head's due time forward; an empty queue is a no-op,
  and a due time at or below the head is `CorruptInput`.
- `capture` enqueues `n` active sessions from the order list into the
  capturing data set's queue with the record's due time and
  `attempted = false`, without changing `retry_count`.
- `capture_compensate` moves `n` queued blobs byte-for-byte from the lost
  data set to the capturing data set's queue, preserving their due times.
- `capture_finish` requires the sources to be exhausted and marks the chain
  finished.

The result of an applied record (success or a commit error such as
`unknown_session` or `foreign_index`) is deterministic and identical on all
replicas. Replaying a log from zero on any live replica produces byte-identical
state and the same applied vector as every other replica at that frontier.

### Apply invariants

1. **Verdict-before-apply.** A mutating record is not applied until its
   verdict is terminal and, for a committed mutation, its successor verdict is
   known (deferred apply). A rejected record has no effect. An isolated host's
   unresolved tail is closed by the horizon watermark at recovery.
2. **Per-log sequential order.** Within one log, positions apply strictly in
   slice order with no gaps (`prev_state_id` chaining and `applied_head + 1`).
   Rejected records advance the cursor without changing session state.
3. **Cutoff consistency.** If `isolate(host = H, lost_host_state_id = C)` is
   committed, then for H's log in that epoch the applied state never passes C:
   a record with epoch above the current epoch, or with an old epoch and slice
   above `terminal`, is fenced from mutating state. Slice `C` is the last
   applied state of the isolated host's epoch.
4. **Single isolation per `(host, epoch)`.** At most one isolation is approved
   for a host and epoch. `voteIsolate` refuses a competing isolation whose
   cutoff differs, whether it is already in an isolation registry (decided) or
   is a non-rejected record in any log's live ring (pending). A duplicate
   isolation with the same cutoff is idempotent. A conflicting approved
   isolation cannot gather quorum; applying one is a protocol violation.
5. **Causal chain integrity.** A chain command applies only when its chain
   exists and its parent point is the chain's current point. Rejected commands
   move no position and are parked as admissible points for a later follow-up
   command. A self-authored restart chain requires the old epoch's log to be
   consumed to the cutoff and, when one exists, the previous isolation's finish
   to be applied.
6. **Horizon watermark.** The horizon is the minimum component across the last
   `Base` of every log; a log whose data set rose past an isolation contributes
   its terminal slice instead of its frozen horizon component, and a log
   without a `Base` contributes its snapshot/applied state. Recovery applies
   only records at or below the minimum horizon and rejects unresolved records
   above it. Finished chain histories are garbage-collected only after every
   log's horizon passes the chain's last committed record.
7. **State-machine equivalence.** The apply path never distinguishes whether a
   record came from the network, WAL replay, catch-up, or a snapshot; it uses
   only the record, its verdict, and the chain/registry state.

## 4. Failure handling

### Link liveness and isolation election

Peer links carry keepalive `Pulse`/`PulseAck` frames and vector-clock entries.
A link records `ever_up`, `last_seen_ns`, and `silence_since_ns`. The silence
window starts at the last observed liveness while a link is up; after the link
leaves `.up`, the window starts at the failure moment. A link that never
reached `.up` is never an isolation target. When silence reaches
`isolation_window_ms`, the index's wheel sweep marks the link silent and builds
a `SurvivorView` of reachable (up, non-silent) hosts and silent hosts.

Isolation proposal rules:

- The proposer must see at least a quorum of reachable hosts.
- The elected initiator is the lowest-numbered reachable non-silent host for
  that target; only that host authors the isolate record.
- The local replica of the lost host's log must be ready for isolation: every
  position it has seen up to `known_high` is applied or rejected, with no
  decided-but-unapplied non-rejected record and no observed gap beyond the
  local tail. The proposed cutoff is `states[lost_host].state`, never a stale
  frontier.
- The target epoch is the epoch of the locally applied state for the lost host.
  One pending target is kept per silent host; if a host reconnects before an
  isolation applied, the target is cancelled. Retries are paced in wheel passes
  with bounded backoff (1, 2, 4, 8, 16 passes, saturated).

If another winning isolation for the same `(host, epoch)` appears while the
proposal is pending or after it is rejected, the competing proposal is
abandoned. A transient refusal (no quorum, link loss, timeout, backpressure,
undecided record) retires the in-flight plan and retries the same proposal;
an explicit rejection changes the host to the wait-for-capture branch where
applicable.

### Isolation voting and application

A mirror receives an `isolate` record and votes via `voteIsolate`:

- The isolated host's local epoch must equal the cutoff's epoch; otherwise
  `rejected_you_are_late`.
- The mirror rejects `rejected_you_are_late` if any non-rejected record of the
  isolated host's log has a slice above the proposed cutoff in that epoch,
  except a matching isolation record with the same cutoff (this allows a
  host's self-isolation record to live on its own log).
- The mirror rejects `rejected_already_isolated` if any author's isolation
  registry has a different cutoff for the same `(host, epoch)`, or if any live
  non-rejected `isolate` record in any log proposes a different cutoff for that
  `(host, epoch)`.
- Otherwise it confirms.

Applying a committed isolation records `(host, epoch) -> cutoff` in the
author's `IsolationRegistry`, sets the target data set's `terminal` to the
cutoff, and advances the target's state to the start of `epoch + 1` (slice
counter reset to 0 in the new epoch prefix). The epoch rises exactly once; a
duplicate isolation for the same epoch does not rise again. The author's log
opens the capture chain for `(host, epoch)` when the epoch actually rises.

### Capture chain

An isolation freezes the lost host's state at `terminal = S_final`. Survivors
must drain the frozen state before it can be discarded: active sessions and
queued compensation blobs. This is done through a chain of quorum records whose
parent point is the chain's current applied point.

- A **`capture`** record takes up to `capture_batch_max` (64) active sessions
  from the lost data set's `order` list and enqueues them into the capturing
  data set's compensation queue with a shared due time `author_now +
  compensation_delay` and `attempted = false`, without bumping `retry_count`.
- A **`capture_compensate`** record moves up to 64 blobs byte-for-byte from the
  lost data set's `replay_queue` into the capturer's queue, preserving due
  times. It is not used for a self-authored chain.
- A **`capture_finish`** record is admissible when the order list is empty and,
  for a foreign chain, the lost host's replay queue is also empty. A
  self-authored chain (a restarted host capturing itself from its own old
  epoch) may finish with its own replay queue non-empty; those sessions remain
  queued on the same host.
- Chain commands are voted by `voteCapture`: the chain must exist for the
  lost host's terminal epoch, the command's parent point must be the current
  point, `n` must be positive and no greater than the source length, and no
  other applied or pending command for the same chain may share the parent
  point. A competing command gets `rejected_you_are_late`.
- Applying a committed command validates the same conditions, moves the
  sessions/queue entries, advances `chain.position` by `n`, records the new
  point, and clears parked rejected points. Applying a rejected command moves
  nothing and parks its point if it was current; parked points remain
  admissible as the parent of a follow-up command. A rejected command never
  blocks the chain.
- `capture_finish` marks the chain finished. The chain history is retained
  until `horizon()` passes its last committed record; then it is released.
  The chain map and isolation registry are part of the snapshot and are
  restored on recovery.

The chain is owned by the log replica of its opening isolation's author; the
`ChainState` carries `terminal`, `position`, `last_host`/`last_state`,
`finished`, applied member slices, and parked rejected points. Survivors drive
at most one chain command per pass in round-robin order across unfinished
chains.

### Base horizons and garbage collection

`Base` records capture a stable frontier for recovery and privacy of history.
The applied horizon map is the last `Base` of each log. `horizon()` takes the
minimum over logs, substituting a dead log's terminal slice once its epoch has
risen and falling back to the data set's applied component for a log without a
`Base`. Recovery treats this as the safe watermark: records above it are
unresolved and apply as rejected. It is also the chain-GC watermark and the
bound used to prune history.

### Restart and rejoin

When a host restarts with durable prior state in clustered mode, the index
enters the own-restart state machine instead of serving clients:

1. The durable epoch is the epoch of the recovered state; the expected next
   epoch is one greater. If the host's own `isolate` and self-authored chain
   already applied before the crash, the recovered chain is resumed and the
   host goes directly to finalization.
2. Otherwise `beginRestart` enters `.isolating`. On wheel passes it plans a
   self-authored `isolate{host_id = own, lost_host_state_id = own current
   state}` when quorum is reachable, retrying transient failures with bounded
   pass-based backoff. User operations are refused while the phase is not
   `operational`; outbound compensation, chain ticks, survivor scheduling, and
   client connections are suppressed.
3. **Immediate finalization branch:** if the self-isolation succeeds and the
   chain is self-authored (the host applied its own isolate or already owns the
   self-authored chain), the host drives its own chain and finalizes when the
   chain's `capture_finish` applies. Finalization resets the host's log
   positions to start at 1 in the new epoch; the epoch itself rose when the
   isolation was applied.
4. **Wait-for-capture branch:** if the self-isolation was explicitly rejected
   or a competing isolation already owns the epoch, the host waits until the
   peer-authored chain's `capture_finish` reaches it through normal replicated
   application or log catch-up. Reaching `capture_finish` ends the wait and
   completes the restart. A selected branch never changes afterwards.
5. All four restart outcomes (self-isolate, wait `CaptureFinish`, finalize, and
   operational) are covered by tests; a restart drops in-flight positions from
   the previous epoch.

Survivor chains recovered from snapshots are resumed by
`resumeRecoveredChains` after startup recovery and link readiness, and only
after the local host's own restart reaches `.operational`.

## 5. Transport and catch-up

### Topology and handshake

- Each index `i` on host `h` links to index `i` on the other hosts. The lower
  `host_id` dials the higher one; the higher host uses the established
  connection's reply channel. A full mesh therefore has `indexes * (F - 1)`
  peer links.
- Peer connections are accepted by the front on `cluster.peer_port`, greeted,
  validated, and handed to the target index. A duplicate connection for the
  same `(peer host, index)` triggers a probe of the established link and
  replaces it if the old link fails the probe.
- Greet fields are `version: u16` (currently 2), `host_idx: u8`,
  `index_idx: u16`, `ring_ops_exponent: u8`, and a 32-byte SHA-256 digest of
  the compensator registry topology. The reply repeats these plus a verdict:
  `ok`, `host_index_squatting`, `internal_error`, `version_mismatch`,
  `unknown_index`, `not_accepting`, `peer_address_mismatch`, `invalid_host`,
  `ring_ops_mismatch`, or `compensators_mismatch`. The registry digest is the
  canonical name/id/address list; policy and backpressure do not participate.
- Outbound dial retries use exponential backoff from 100 ms to 5 s, reset on a
  successful link. Link state is `none`, `greeting`, `parked`, or `up`.

### Frame model

Each link carries framed messages containing a cyclic sequence number, one
rotating vector-clock entry `(host_idx, state)`, an operation code, an optional
payload, and — for consensus-class frames — `state_id`, `prev_state_id`, and an
optional `CommitEnvelope` tail. Exact byte offsets, field widths, op-code
values, and payload encodings are specified by the codecs in
`src/cluster_transport.zig` and the protocol notes linked below; this section
covers the protocol semantics.

- The sequence number is a 16-bit cyclic value that the receiver lifts to an
  absolute index through the reorder window (`cluster.reorder_window`, a power
  of two; default 16). Out-of-order frames wait in a reorder buffer; duplicates
  and stale frames are ignored. `inflight_frames` send buffers bound in-flight
  send work per link.
- The vector-clock entry carries one host's frontier per frame; the sender
  rotates the host so peers exchange all frontier components without a bulk
  message.
- Frames belong to three classes determined by the operation code: control
  (`Pulse`, `PulseAck`, `EmergencyStop`, `Decision`), transport (`DeliverLog`,
  `DeliverLogResponse`, `DeliverLogCommit`, `DeliverSnapshot`,
  `DeliverSnapshotResponse`, `DeliverSnapshotCommit`), and consensus records
  (`Create`, `Append`, `Overwrite`, `Close`, `Repeat`, `Compensate`, `Isolate`,
  `Capture`, `CaptureCompensate`, `Nop`, `CaptureFinish`, `Base`, `Delay`).
- Consensus record frames carry the record slice as `state_id`, the previous
  slice/floor as `prev_state_id`, and the canonical log body as the payload.
  The record body remains the canonical representation.
- A `Decision` frame payload carries `state_id` and a `DecisionKind`:
  `confirmed`, `rejected_update_yourself`, `rejected_you_are_late`,
  `data_integrity_violated`, or `rejected_already_isolated`. There are no
  separate `Ack`/`Nack` operations; a verdict reaches replicas both by direct
  decisions and through commit envelopes.
- Peer liveness uses `Pulse`/`PulseAck` and a keepalive ticker on every
  established link. The effective keepalive period is capped below half of
  `isolation_window_ms`. A pulse send failure, missing acknowledgement, or
  link error fails the link; silent links become isolation targets at the
  window threshold and cannot serve as catch-up sources.

### Log catch-up

Catch-up runs per mirrored log host in the index's requester:

- Triggers: every peer link entering `.up` queues all logs; post-recovery
  queues any log whose `applied_head` is behind `known_high`/tail.
- Source selection: the log's author when reachable and eligible, then other
  eligible hosts in ascending host id order, excluding self and already-tried
  candidates in the current round. Retries use bounded backoff; a source that
  becomes silent, isolated, or disconnected is cancelled.
- Exchange: `DELIVER_LOG{host_id, after_state_id}` starts a stop-and-wait
  session. The responder chooses the live ring when the range is resident,
  otherwise the pair WAL after the snapshot retention floor. Each response is
  a `LogDelivery` oneof: `log_data{data, final}`, `out_of_date{state_id}`, or
  `delivery_failure{diag}`. Data chunks are bounded by the transport frame
  limit. The requester commits each chunk with `DELIVER_LOG_COMMIT{host_id,
  seq_id}` before the responder advances. The stream is terminated by a final
  chunk.
- Installation: received records/verdicts are installed into the local log
  rings idempotently (duplicate/stale positions are no-ops; a terminal status
  can update an existing undecided position). They are also persisted as
  tagged consensus WAL entries. A successful install resumes ordinary log
  catch-up after any snapshot install.
- If the requested `after_state_id` is below the responder's snapshot floor,
  the responder answers `out_of_date` with the floor. When that floor is
  non-zero and strictly ahead of the requester's local snapshot frontier, the
  requester switches to snapshot transfer against the same peer. Otherwise the
  attempt fails and rotates; if every reachable peer answered `out_of_date`,
  an out-of-date failure is recorded and the requester backs off.

### Snapshot transfer and adoption

- The requester switches to `DELIVER_SNAPSHOT{host_id}` when log history is
  unavailable. The responder pins the committed registry line and snapshot
  descriptor for the session so a concurrent local snapshot cannot change the
  source mid-transfer.
- The stream begins with a header carrying `host_idx`, `index_idx`,
  `state`, and `dump_len`, followed by dump chunks as
  `SnapshotDelivery.snapshot{data, final=false}` arms, then one terminating
  empty `SnapshotDelivery.log{data="", final=true}` chunk. Each response is
  committed with `DELIVER_SNAPSHOT_COMMIT{host_id, seq_id}`. Snapshot response
  arms are never final; only the terminating `.log` arm is final.
- The receiver validates the header against the target pair, requires the dump
  length to match exactly, and checks the state preconditions: the snapshot's
  state must be strictly ahead of the local diagonal applied frontier; its
  epoch must not be older than the local state, applied frontier, or terminal
  epoch; and the dump's applied vector must have exactly `F` components.
  Invalid or stale snapshots are rejected before any disk write.
- Durable adoption (performed by an elephant): write the snapshot dump with
  truncate and sync, create/truncate the tagged WAL and sync it, mint temp
  battery ring `k`, publish the pair-area adoption mark
  (`snapshot_in_progress`, `new_wal_buffer_idx`, `target_state`), then rewrite
  the index registry line with the new snapshot path, WAL path, and state tag
  (pending + sync + rename). This registry rewrite is the commit point.
- Index step 5 completes the switch: install the snapshot's data set and
  consensus sections into memory, adopt the new writer over the pair area
  with the crash-safe forward copy, and retire the old files. If the new
  snapshot leaves a known log gap, ordinary catch-up resumes from the
  installed applied frontier.
- On startup the adoption rule runs before any pair open: a committed registry
  line with a pair-area adoption mark completes the pair copy forward; an
  aborted adoption before the commit is cleaned up. Snapshot and WAL file tags
  encode the base state; `SNAPSHOT_VERSION` and the transport frame version are
  currently 1 and 2 respectively.

## 6. Constants, dev mode, and known limitations

- Quorum `q = F / 2 + 1`; `F` is `wal.hosts` (1..256); `host_idx` is `u8`.
- Log ring window `2^ring_ops_exponent - 1`, with one slot reserved as the
  carrier reserve; `ring_ops_exponent` defaults to 12 and must be 4..14.
- `base_interval` defaults to 1024 slices.
- `capture_batch_max` is 64 sessions per `capture`/`capture_compensate`.
- Survivor/chain retry backoff is capped at 5 wheel passes (1, 2, 4, 8, 16).
- Frame and transfer limits, the snapshot header, and the frame layout are
  constants of the transport codec; snapshot version is 1 and cluster
  transport version is 2.
- WAL blocks are 1 MiB with CRC32C; headers are 64 bytes.

**Dev / single-host mode.** When `config.cluster` is absent (equivalently
`wal.hosts() == 1`), there are no peer links and no quorum. Every accepted
record is committed immediately, applies immediately, and emits no carrier
envelope. The restart/rejoin state machine is not armed for dev or single-host
cold starts. WAL persistence and snapshots still run.

**Known limitations.** The compensation queue is in-memory only and has no
dedicated disk spill yet; automatic shard rebalancing is not implemented; the
compensator registry is static; and the historical documents
[`consensus-network-protocol.md`](consensus-network-protocol.md) and
[`CONSENSUS-TOPOLOGY-AND-TRANSPORT.ru.md`](CONSENSUS-TOPOLOGY-AND-TRANSPORT.ru.md)
(in Russian) describe older wire layouts. The source files and this document
are the current reference.
