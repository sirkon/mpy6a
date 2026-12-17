# Integration testing suite: running, mapping, and follow-ups

This document accompanies `designs/integration-testing.md` and
`designs/integration-testing-plan.md`. It records how to run the Go acceptance
suite, which scenarios are active, and the production wiring that enabled the
formerly skipped scenarios.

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

A skipped scenario would run `t.Skip` with a reason naming the missing
production mechanism and the source files that own it, so `go test -v -tags
acceptance ./...` prints explicit `--- SKIP:` lines. All production
prerequisites tracked by this suite are now wired, so no acceptance test skips.
`TestSkipReasonsAudited` is the meta-test that rejects empty skip reasons,
direct skips in acceptance-tagged tests without source references, and any new
direct acceptance skip whose reason does not name a newly introduced missing
mechanism. Dynamic reasons in helper functions are allowed so the audit does
not false-positive on helper skips.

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
| 4.6 Kill and restart the whole shard | `TestSessionLifecycleKillAndRestartWholeShard` | Active |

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
| 6.1 Return of a failed host (`self_isolate` in a new epoch) | `TestQuorumIsolationHostReturnSelfIsolate` | Active |
| 6.2 Host failure with an already queued session | `TestQuorumIsolationHostFailureQueuedSession` | Active |
| 6.3 Loss of quorum refusal half | `TestQuorumIsolationLossOfQuorumRefusal` | Active |
| 6.3 Loss of quorum post-recovery phantom half | `TestQuorumIsolationLossOfQuorumPostRecoveryPhantom` | Active |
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

## Wired production mechanisms and completed acceptance coverage

The survivor-side mechanisms from `designs/isolation-full.md` are wired:
the `isolation_window_ms` silence detector and elected initiator in
`src/index.zig` / `src/consensus_driver.zig` / `src/cluster_transport.zig`,
the `isolate` / `capture` / `capture_compensate` / `capture_finish` chain
planner and applier in `src/consensus_driver.zig` / `src/resources.zig`, the
stable JSON lifecycle logging in `src/logging.zig` / `src/consensus_driver.zig`,
and survivor restart resumption after snapshot/WAL recovery and link readiness.

The restart-self-isolation startup wiring from
`designs/restart-self-isolation.md` is wired and active: per-index startup
recovery, `beginRestart` / quorum-gated `restartIsolate`, the split peer/client
accept gates, background suppression, self-authored chain finalization,
recovery of persisted restart chains, and the structured `startup_recovery` /
`self_isolate` branch and completion events. The restart-self-isolation Go
acceptance scenario `TestQuorumIsolationFastRestartWithoutNeighborIsolation`
runs actively, and the Go log matcher/parser covers the updated
`startup_recovery` and `self_isolate` records without changing `isolation_*`
matching.

The replica catch-up and durable consensus recovery prerequisite is now wired
as well: tagged record/verdict persistence in each log host's pair WAL (with a
fresh tag-0 pair WAL opened for clustered pairs before the first snapshot),
the single `IndexLogic.recover(tails)` startup pass after all pairs load,
requester/responder catch-up over `OP_DELIVER_LOG`, `OP_DELIVER_LOG_RESPONSE`,
and `OP_DELIVER_LOG_COMMIT`, snapshot transport anti-stall handling, and the
structured catch-up lifecycle events.

The three formerly skipped scenarios are active and pass with the existing
harness, protocol effects, and structured JSON logs:

- `TestQuorumIsolationLossOfQuorumPostRecoveryPhantom`
- `TestQuorumIsolationHostReturnSelfIsolate`
- `TestSessionLifecycleKillAndRestartWholeShard`

No acceptance scenario is skipped today; the skip audit enforces a non-empty
literal reason naming a production source reference and a newly missing
mechanism if a skip is ever introduced again.

## Timing deviation: `compensation_delay`

The design sketches `compensation_delay = 500ms`, but the production config
validator parses `compensation_delay` as a whole-seconds duration and rejects
sub-second values such as `500ms`. The generated cluster config therefore uses
`compensation_delay = 1s`. It still satisfies the required predicates:
`2 * compensation_delay (2s) < shard_pulse_timeout (4s)`, and the connection-loss
path remains well ahead of pulse expiry. This deviation is documented in
`sdks/go/cluster_harness_test.go` next to the default timing values.
