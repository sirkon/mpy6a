# Integration Testing Design

Promoted from `.mailbox/integration-testing/2.md`.

## 1. Scope

The integration suite is an executable specification of the three-host shard
`S = (H1, H2, H3)` (replication factor 3, quorum 2).

The whole scenario set is part of the suite. Scenarios whose production dependency is not wired
yet still exist in the suite and call `t.Skip` with a reason naming the missing mechanism and its
source reference. A skip is never silent, and a scenario counts as green only when it actually
ran and passed.

The survivor-side `isolation_window_ms` isolation initiator, the
`isolate` / `capture` / `capture_compensate` / `capture_finish` orchestration, and the
restart-self-isolation per-index startup wiring (recovery, `beginRestart`, quorum-gated
`self_isolate`, split peer/client gates, and structured `startup_recovery` / `self_isolate`
lifecycle events) are wired and active. The remaining out-of-scope production prerequisite is
`OP_DELIVER_LOG` catch-up paired with durable consensus WAL record recovery through
`IndexLogic.recover(tails)` for a lagging or restarted replica (owned by the replica catch-up
design).

## 2. Shard topology and process control

Each test builds a temporary three-host cluster on loopback:

- Hosts use distinct loopback addresses `127.0.0.1`, `127.0.0.2`, `127.0.0.3` (`bind` is the
  host's address), with distinct client ports and one shared `cluster.peer_port`, itself distinct
  from every client port.
- Each host has its own temporary directory for config, WAL and snapshots, its own `wal.shm`
  battery file, `wal = shmem { hosts = 3 ... }`, `host_index = 0 / 1 / 2`, `indexes = 1`,
  `index_cores = { 0 }`, and `cluster.peers` with the host's own slot empty, for example for H1:
  `peers = { "" "127.0.0.2" "127.0.0.3" }`.
- Config and transport formats are not changed for tests. Every generated config is checked with
  `mpy6a config validate` before any process starts.
- The config generator exposes timing knobs with defaults satisfying all validator and handshake
  predicates, in particular `2 * client_ping_timeout_s < shard_ping_timeout`,
  `2 * client_pulse_refresh_ms < shard_pulse_timeout`, and
  `isolation_window_ms > cluster.pulse_timeout`. Suitable defaults: shard ping timeout 3s, shard
  pulse timeout 4s, `compensation_delay = 500ms`, `compensator_delay = 1s`,
  `cluster.pulse_timeout = 1s`, `isolation_window_ms = 2s`; the compensation ticker period is the
  fixed 500ms. Scenarios distinguishing connection loss from pulse expiry rely on
  `compensation_delay` being much smaller than `shard_pulse_timeout`.

The multi-host supervisor controls one process per host:

- `kill` sends `SIGKILL`; `killShard` sends `SIGKILL` to all three processes.
- `restart` launches the same binary with the same config, WAL/snapshot directories and shm file,
  without cleaning any state.
- `pause` / `resume` send `SIGSTOP` / `SIGCONT`.
- `teardown` sends `SIGTERM` only after a test finishes; `SIGTERM` is never used to simulate a
  failure.
- Each process runs in its own process group, its stdout/stderr is captured, and startup readiness
  waits for the client endpoint plus the host's structured startup event, not for a fixed sleep.

The primary and only required launch mode is direct execution of the binary from the Go acceptance
runner (`MPY6A_BIN` or `zig-out/bin/mpy6a`). A Docker wrapper is optional and not part of the first
implementation.

## 3. Test layout and raw wire tooling

All new code lives under `sdks/go` and preserves the module's single-public-package invariant: the
only public package is `mpy6a` at the module root.

- Multi-host supervision, config generation and scenarios are `*_test.go` files in the root
  `mpy6a` package under the `acceptance` build tag (`//go:build acceptance`), alongside the
  existing acceptance harness. A natural split is a cluster harness file, a session lifecycle
  file, a compensation/load file, and a quorum/isolation file.
- The raw wire client/compensator is a private package under `sdks/go/internal/...`
  (for example `sdks/go/internal/wiretest`), imported only by the root acceptance tests. It
  implements the normative client protocol directly: handshake as creator or compensator, raw
  frame encoding/decoding, no automatic pulse, per-frame acknowledgement, closing before the
  final acknowledgement, and checks of delivery metadata (`meta_tag`, `seq_id`, `final`).
- Everything else uses the public Go SDK (`Connect`, `Listen`, session handles, reverse listeners,
  direct connections with `CompensatorName`, `ReportBusy`).
- All new code, test names, log assertions and documentation comments are in English.

## 4. Session lifecycle scenarios

1. **Repeat -> Repeat -> Close.** Run a session on `S` through the SDK and finish it with
   `Repeat`. The first compensation delivery arrives with `OriginalID() = X` and `Repeats() = 0`;
   respond with `Repeat`. The second delivery arrives with the same `OriginalID() = X` and the
   same `Repeats()` value; respond with `Close`. No further delivery of `X` arrives during the
   silence window. A completed delivery followed by a client `Repeat` queues with
   `attempted = false`, so `retry_count` and `Repeats()` do not change; growth of `Repeats()` is
   asserted only after a broken delivery attempt.
2. **Successful `Close`.** A session finished with `Close` produces no compensation delivery
   during the silence window.
3. **Silence without closing the connection.** A raw creator connection creates and drives a
   session, then sends nothing more while keeping TCP open. The session expires after
   `shard_pulse_timeout`; its queue record becomes due at `now + compensation_delay`. No delivery
   occurs before `shard_pulse_timeout` (minus ticker/tolerance margin), and the delivery arrives
   after `shard_pulse_timeout + compensation_delay` plus at most the compensation ticker period
   and margin. The raw client is required because the public Go SDK creator auto-pulses active
   sessions.
4. **Connection drop.** A session is active and the creator connection is closed (the SDK's
   `Close()`/close-conn path or a raw TCP close). The shard queues active sessions of that
   connection with `attempted = false` and due `now + compensation_delay`. A new shard-initiated
   reverse connection from a live host delivers the session after `compensation_delay` and well
   before `shard_pulse_timeout`, which distinguishes this path from scenario 3.
5. **Kill the host owning the session.** A session is active, its owning host is `SIGKILL`ed, and
   a compensation delivery is expected with the same `OriginalID()` and stored chunks. Active;
   synchronized on the stable survivor lifecycle logs and protocol effects.
6. **Kill and restart the whole shard.** A session is active, all three processes are `SIGKILL`ed,
   and the shard is restarted with the same state and paths. A compensation delivery is expected
   with the same `OriginalID()` and payload. Restart-self-isolation startup wiring is present;
   the scenario is skipped until the replica-catch-up prerequisite (`OP_DELIVER_LOG` delivery and
   durable consensus WAL recovery through `IndexLogic.recover(tails)`) lands.

## 5. Compensation delivery and load scenarios

1. **Multi-frame delivery.** Build a session of 10-12 KB within `session_max_bytes = 16384` from
   several `Append`s including an empty chunk, then `Repeat`. The head (`seq_id = 0`) and
   continuations (`seq_id = 1..`) concatenate byte-for-byte into the stored stream, and the
   `Chunks` iterator preserves every chunk boundary, including the empty chunk. A raw compensator
   also verifies the wire metadata (`meta_tag`, `seq_id`, `final`). Runs on the three-host shard.
2. **Overwrite before compensation.** `Create` + several `Append`s + `Overwrite` + `Repeat`
   produces exactly the `Overwrite` chunk in compensation, with no tails of earlier appends. This
   extends the existing overwrite coverage onto the multi-host shard.
3. **Broken compensator delivery mid-stream.** Two live direct compensator connections are
   established for the same compensator name before delivery starts (raw wire connections, so
   either one can be broken before the final acknowledgement). Whichever connection receives the
   first delivery acknowledges the head and a prefix of the continuation frames and then closes
   the socket before acknowledging the final frame. The shard records a failed attempt
   (`attempted = true`, so `retry_count` increases by one) and retries after `compensation_delay`
   on the remaining live connection. The retry has the same `OriginalID()` and
   `Repeats() = previous + 1`, and completes with `Close`. No automatic round-robin address
   failover after a failure is required or asserted.
4. **`ReportBusy` policy.** Under `backpressure = respect_red`, two direct Go SDK connections are
   registered with the same non-empty `CompensatorName` and compensation handlers. One connection
   reports `ReportBusy(..., BusyForce(red))`. New compensation deliveries for that name must go
   to the green connection. Synchronization waits for the shard to reflect the busy report via
   the structured log rather than sleeping.

## 6. Quorum, isolation and host return scenarios

1. **Return of a failed host (`self_isolate` in a new epoch).** With a session on `H1`, `H1` is
   killed; `H2`/`H3` isolate it, capture the session and drive compensation to `Close`; then `H1`
   is restarted with the same state. `H1` waits for chain finalization and does not deliver the
   session again. The waiting phase is observed via structured log events plus the absence of a
   duplicate protocol delivery. Isolation, capture, and restart-self-isolation startup wiring are
   present; the scenario stays skipped until the replica-catch-up prerequisite
   (`OP_DELIVER_LOG` peer record delivery and durable consensus WAL recovery) lands.
2. **Host failure with an already queued session.** A session on `H1` is finished with `Repeat`
   using a finite delay of several seconds, and `H1` is `SIGKILL`ed before the due time. `H2`/`H3`
   capture the replay queue and deliver the session. Queue semantics are unchanged: the absolute
   `retry_time` is moved byte-for-byte and is not recomputed, so delivery must not occur before
   the original absolute `retry_time` and carries the same `OriginalID()` and payload. Active.
3. **Loss of quorum.** `H2` and `H3` are killed, leaving only `H1`. New `Create` / `Append`
   operations must not be confirmed as successful: acceptable outcomes are a protocol refusal
   (`consensus_refused`, `backpressured`), a transport disconnect, or expiration of the test's
   client context in a bounded window. After `H2`/`H3` return and the cluster recovers, no
   compensation with the marker payload of an unsuccessful `Create` may appear in the observation
   window. For an unsuccessful `Append`, a later compensation of that session must contain only
   the previously confirmed chunks and must not contain the tail of the unconfirmed `Append`. The
   refusal assertion is runnable independently; the post-recovery phantom assertion is skipped
   citing the missing rejoin/catch-up mechanism if it is not yet wired.
4. **Fast restart of one host without neighbor isolation.** `H1` is restarted faster than the
   neighbor isolation window (`isolation_window_ms` is configured above `cluster.pulse_timeout`
   and large enough to make the race reproducible) so that the immediate-finalization branch of
   `self_isolate` runs. Structured log records (`startup_recovery`, `self_isolate` branch and
   completion) verify that the branch executed and that compensation is neither duplicated nor
   lost. Active.

## 7. Synchronization and observability

Tests synchronize on protocol-visible effects (operation success/refusal, delivery arrival, absence
of delivery) and on structured shard logs (`logging = { method = json ... }`). Fixed sleeps are not
used as the only synchronization. Log parsing waits for named lifecycle events (isolation start
and finish, `capture_finish`, self-isolate branch, busy state update) with deadlines derived from
configured timeouts. Negative assertions ("delivery does not arrive") use one shared
`silenceWindow` helper computed from the generated config's timeouts (pulse timeout, compensation
delay, isolation window, compensator delay, compensation ticker period, plus margin), never a
standalone hardcoded sleep. No test-only hooks or markers in the production binary are required.
