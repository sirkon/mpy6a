# Integration testing suite: running, mapping, and follow-ups

This document accompanies `designs/integration-testing.md` and
`designs/integration-testing-plan.md`. It records how to run the Go acceptance
suite, which scenarios are active, which scenarios still skip today, and what
production wiring is required to turn each skip into an active scenario.

## Running the suite

Run commands from `sdks/go` unless noted. The suite needs the `mpy6a` binary; by
default it resolves `zig-out/bin/mpy6a` from the working directory and package
source path walking up to the repository root. `MPY6A_BIN` overrides that path:

```sh
# From repository root: build the shard if needed.
zig build

cd sdks/go
go vet -tags acceptance ./...
go test ./...
go test -tags acceptance ./...
MPY6A_BIN=/absolute/path/to/mpy6a go test -tags acceptance -count=1 ./...

# Repeat the acceptance suite to check timing-sensitive assertions for flakes.
go test -tags acceptance -count=2 ./...
```

Plain `go test ./...` runs unit tests and the untagged skip audit, and does not
require a shard binary. `go test -tags acceptance ./...`
runs the single-host acceptance tests and the three-host integration scenarios.
Each generated host config is validated with `mpy6a config validate` before any
process starts.

A skipped scenario runs `t.Skip` with a reason naming the missing production
mechanism and the source files that own it, so `go test -v -tags acceptance
./...` prints explicit `--- SKIP:` lines. `TestSkipReasonsAudited` is the
meta-test that rejects empty skip reasons, direct skips in acceptance-tagged
tests without source references, and direct acceptance skips that do not name
the remaining out-of-scope prerequisite (replica catch-up via `OP_DELIVER_LOG`
with durable consensus recovery). It also rejects stale skip reasons that still
name restart-self-isolation startup wiring. Dynamic reasons in helper functions
are allowed so the audit does not false-positive on helper skips.

### Cleanup behavior

The cluster generator, supervisor, and single-host acceptance harness register
`t.Cleanup` handlers that:

- stop every shard process group (SIGTERM, then SIGKILL to the process group if
  needed, including SIGCONT first for paused hosts);
- poll until every launched process group is gone, reporting a test error if a
  group survives;
- remove the temporary config/WAL/snapshot root directory; and
- remove each `wal.shm` battery plus its `.meta`, `.meta.tmp`, and `.tmp`
  sidecars from `/dev/shm` (or the temp directory when `/dev/shm` is absent).

Cleanup runs unconditionally on failures. `TestAcceptanceRemoveShmRemovesSidecars`,
`TestAcceptanceShardCleanupRemovesStateAndStopsGroup`,
`TestClusterSupervisorTeardownStopsPausedHost`, and
`TestClusterStateCleanupRemovesTempAndShm` cover these paths.

## Scenario-to-test mapping

The three-host suite lives in package `mpy6a` under `//go:build acceptance` in
`sdks/go/*_test.go`. Raw wire helpers live in `sdks/go/internal/wiretest`.

### Session lifecycle (Phase 4)

| Scenario | Test | Status today |
| --- | --- | --- |
| 4.1 Repeat -> Repeat -> Close | `TestSessionLifecycleRepeatRepeatClose` | Active |
| 4.2 Successful Close | `TestSessionLifecycleSuccessfulClose` | Active |
| 4.3 Silence without closing the connection | `TestSessionLifecycleSilenceWithoutClosing` | Active |
| 4.4 Connection drop | `TestSessionLifecycleConnectionDrop` | Active |
| 4.5 Kill the host owning the session | `TestSessionLifecycleKillOwningHost` | Active |
| 4.6 Kill and restart the whole shard | `TestSessionLifecycleKillAndRestartWholeShard` | Skip (`OP_DELIVER_LOG`/durable consensus recovery) |

### Compensation delivery and load (Phase 5)

| Scenario | Test | Status today |
| --- | --- | --- |
| 5.1 Multi-frame delivery | `TestCompensationMultiFrameDelivery` | Active |
| 5.2 Overwrite before compensation | `TestCompensationOverwriteBeforeCompensation` | Active |
| 5.3 Broken compensator delivery mid-stream | `TestCompensationBrokenCompensatorMidStream` | Active |
| 5.4 `ReportBusy` policy | `TestCompensationReportBusyPolicy` | Active |

### Quorum, isolation and host return (Phase 6)

| Scenario | Test | Status today |
| --- | --- | --- |
| 6.1 Return of a failed host (`self_isolate` in a new epoch) | `TestQuorumIsolationHostReturnSelfIsolate` | Skip (`OP_DELIVER_LOG`/durable consensus recovery) |
| 6.2 Host failure with an already queued session | `TestQuorumIsolationHostFailureQueuedSession` | Active |
| 6.3 Loss of quorum refusal half | `TestQuorumIsolationLossOfQuorumRefusal` | Active |
| 6.3 Loss of quorum post-recovery phantom half | `TestQuorumIsolationLossOfQuorumPostRecoveryPhantom` | Skip (`OP_DELIVER_LOG`/durable consensus recovery) |
| 6.4 Fast restart without neighbor isolation | `TestQuorumIsolationFastRestartWithoutNeighborIsolation` | Active |

Phase 2/3 harness coverage is active and needs no shard outcome wiring:
`TestClusterHarnessConfigGeneration`, `TestClusterHarnessDeadlineHelpers`,
`TestClusterLogParserPartialLines`, `TestClusterLogParserInterleavedStreams`,
`TestClusterLogParserNamedEventWaiters`,
`TestClusterLogParserBaselineAndDeadline`,
`TestClusterLogSilenceWindowMonotonicDependence`,
`TestClusterSupervisorStartsKillsRestartsAndTearsDown`,
`TestClusterSupervisorKillShardAndRestartAll`, plus the cleanup tests listed
above. Existing single-host acceptance coverage remains in
`TestAcceptanceExplicitRepeat` and `TestAcceptanceAbruptCreatorLoss`.

## Wired survivor-side mechanisms and remaining out-of-scope skips

The survivor-side mechanisms from `designs/isolation-full.md` are wired:
the `isolation_window_ms` silence detector and elected initiator in
`src/index.zig` / `src/consensus_driver.zig` / `src/cluster_transport.zig`,
the `isolate` / `capture` / `capture_compensate` / `capture_finish` chain
planner and applier in `src/consensus_driver.zig` / `src/resources.zig`, the
stable JSON lifecycle logging in `src/logging.zig` / `src/consensus_driver.zig`,
and survivor restart resumption after snapshot/WAL recovery and link readiness.

The restart-self-isolation startup wiring from
`designs/restart-self-isolation.md` is also wired and active: per-index
startup recovery, `beginRestart` / quorum-gated `restartIsolate`, the split
peer/client accept gates, background suppression, self-authored chain
finalization, recovery of persisted restart chains, and the structured
`startup_recovery` / `self_isolate` branch and completion events. The
restart-self-isolation Go acceptance scenario
`TestQuorumIsolationFastRestartWithoutNeighborIsolation` runs actively, and the
Go log matcher/parser covers the updated `startup_recovery` and `self_isolate`
records without changing `isolation_*` matching.

The three remaining skipped scenarios depend only on the out-of-scope
`replica-catch-up` prerequisite:

**`OP_DELIVER_LOG` catch-up/rejoin plus durable consensus WAL recovery.**
`src/cluster_transport.zig` defines `OP_DELIVER_LOG` (`0x10`),
`OP_DELIVER_LOG_RESPONSE` (`0x11`), and `OP_DELIVER_LOG_COMMIT` (`0x12`), but
there is no catch-up path in `src/index.zig` or `src/consensus_driver.zig`;
a missing record is only logged as `consensus record gap`. Durable consensus
WAL record persistence and `IndexLogic.recover(tails)` startup wiring
(`src/consensus_driver.zig`) are also not wired, so a restarted host or
whole-shard restart cannot align consensus log tails from durable state. This
blocks the post-recovery phantom half of
`TestQuorumIsolationLossOfQuorumPostRecoveryPhantom`, the failed-host return
scenario `TestQuorumIsolationHostReturnSelfIsolate`, and the whole-shard restart
scenario `TestSessionLifecycleKillAndRestartWholeShard`.

## Flipping the remaining skips to active tests

The remaining skipped tests are intentionally placeholders that call `t.Skip`
with the exact dependency list; when the dependency lands, replace the skip
with the scenario body from `designs/integration-testing.md` using the existing
cluster harness, log waiters, and `silenceWindow`:

1. **`OP_DELIVER_LOG` catch-up and durable consensus recovery.** This enables
   `TestQuorumIsolationLossOfQuorumPostRecoveryPhantom` (the refusal half
   already runs independently), `TestQuorumIsolationHostReturnSelfIsolate`
   (needs peer chain record delivery to the returned host), and
   `TestSessionLifecycleKillAndRestartWholeShard` (needs durable consensus log
   recovery across a whole-shard restart). The fast-restart scenario
   `TestQuorumIsolationFastRestartWithoutNeighborIsolation` is already active,
   including the `self_isolate` immediate-finalization branch and
   no-duplicate/no-loss assertions.

The survivor-side scenarios `TestSessionLifecycleKillOwningHost` and
`TestQuorumIsolationHostFailureQueuedSession` are active, as is
`TestQuorumIsolationFastRestartWithoutNeighborIsolation`. They synchronize on
the stable JSON lifecycle events (`isolation_start`, `isolation_capture_step`,
`isolation_capture_finish`, `isolation_finish`) on the author and replica,
plus the structured `consensus replica applied` debug record used to confirm
both survivors applied the losing host's log before SIGKILL. Delivery timing
uses config-derived bounds and the original absolute repeat delay, never a
standalone hardcoded sleep.

When a skip is removed, update this document and the skip audit still enforces
the rule for the remaining skips.

## Timing deviation: `compensation_delay`

The design sketches `compensation_delay = 500ms`, but the production config
validator parses `compensation_delay` as a whole-seconds duration and rejects
sub-second values such as `500ms`. The generated cluster config therefore uses
`compensation_delay = 1s`. It still satisfies the required predicates:
`2 * compensation_delay (2s) < shard_pulse_timeout (4s)`, and the connection-loss
path remains well ahead of pulse expiry. This deviation is documented in
`sdks/go/cluster_harness_test.go` next to the default timing values.
