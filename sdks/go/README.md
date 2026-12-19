# mpy6a Go client SDK

Go client SDK for the mpy6a client wire protocol. The module path is
`github.com/sirkon/mpy6a/sdks/go`; it uses only the Go standard library and has no
build-time dependency on the Zig tree.

The SDK supports two roles:

- **Direct connections** via `Connect`: create and drive sessions
  on an assigned shard index, and optionally receive compensation deliveries when a
  connection-level compensator name and handler are configured.
- **Reverse listeners** via `Listen`: accept shard-initiated reverse
  connections and handle compensation deliveries for configured compensator names.

## Package layout and single-public-package rule

The module has exactly one public package, `mpy6a`, rooted at `sdks/go`. Every
implementation and test file directly under `sdks/go` declares `package mpy6a`.

- No public package other than `mpy6a` exists anywhere in the module.
- If code is factored into subpackages, those packages must live under
  `sdks/go/internal/...` so the Go toolchain prevents external imports. There are
  currently no public subpackages; `sdks/go/internal/wiretest` is a test-only raw
  wire helper package intended for import only by root acceptance tests.
- Compile-time assertions in `sdk.go` cover the root package's public interfaces,
  error categories, and clock/iterator implementations.
- Wire details and the full contract live in `docs/client-protocol.md` and
  `designs/go-sdk.md`.

## Usage

Import the package with:

```go
import (
    "context"

    mpy6a "github.com/sirkon/mpy6a/sdks/go"
)
```

### Direct connection

```go
ctx := context.Background()
mgr := mpy6a.NewClientManager()
conn, err := mgr.Connect(ctx, mpy6a.ConnectOptions{
    Runtime: mpy6a.RuntimeConfig{
        ClientPingTimeoutS:   4,
        ClientPulseRefreshMs: 1000,
    },
    OnError: func(err error) { log.Printf("mpy6a background error: %v", err) },
}, mpy6a.Endpoint{Host: "127.0.0.1", Port: 9000}, nil)
if err != nil {
    return err
}
defer conn.Close(ctx)

sess, err := conn.Create(ctx, "my-compensator", []byte("first chunk"))
if err != nil {
    return err
}
if err := sess.Append(ctx, []byte("second chunk")); err != nil {
    return err
}
if err := sess.Overwrite(ctx, []byte("replacement chunk")); err != nil {
    return err
}
// Explicitly queue for compensation, or sess.Close(ctx) to delete without compensation.
if err := sess.Repeat(ctx, 30); err != nil {
    return err
}
```

`conn.Index()` returns the zero-based index assigned by the handshake. `Create`
requires a non-empty per-session compensator name; the connection-level
`ConnectOptions.CompensatorName` is independent and does not restrict `Create`.
A connection with an empty handshake compensator name is creator-only and never
receives compensation deliveries.

Compensation does not need a separate channel: a direct connection with a
non-empty handshake compensator name can receive deliveries for that name on the
same connection used for sessions, or on a dedicated connection opened only for
compensation. Pass `ConnectOptions.Compensator` at connect time or install/replace
the callback later with `conn.SetCompensator(...)` before any delivery arrives.
`SetCompensator` is rejected with `LocalError` on a creator-only connection. Reverse
connections accepted by `Listener` remain an alternative delivery path.

### Reverse listener / compensator

```go
ctx := context.Background()
listener, err := mgr.Listen(ctx, mpy6a.ListenOptions{
    Compensators: []string{"my-compensator"},
    Compensator: func(name string, repeats uint64, stored []byte, sess mpy6a.Session) error {
        // stored is the reassembled stored stream, chunk length prefixes included.
        it := mpy6a.Chunks(stored)
        for {
            chunk, ok, err := it.Next()
            if err != nil {
                return err
            }
            if !ok {
                break
            }
            _ = chunk
        }
        // Disposition is explicit: returning nil or an error does not close/repeat.
        return sess.Close(ctx) // or sess.Repeat(ctx, delayS)
    },
    OnError: func(err error) { log.Printf("mpy6a listener error: %v", err) },
}, mpy6a.Endpoint{Host: "127.0.0.1", Port: 0})
if err != nil {
    return err
}
defer listener.Close(ctx)
log.Printf("listening on %s:%d", listener.Addr().Host, listener.Addr().Port)
```

`Listener.Addr()` reports the actual bound endpoint, including the assigned port
when port 0 was requested.

### Busy reporting

Both `Listener` and `Connection` implement `BusyReporter`:

```go
err := conn.ReportBusy(0.25, 0.5, 0.75, mpy6a.BusyForce(0))
```

- `Listener.ReportBusy` broadcasts a `busy` frame to every live reverse connection
  accepted by that listener.
- `Connection.ReportBusy` sends on the direct connection and requires a
  non-empty handshake compensator name; creator-only connections return a
  `LocalError`.
- Fractions must be finite `float32` values in `0..1`; force must be `0..3`
  (`none=0`, `green=1`, `yellow=2`, `red=3`). The SDK performs no automatic metric
  collection and sends no automatic reports.

### Runtime configuration and liveness

`RuntimeConfig.ClientPingTimeoutS` and `ClientPulseRefreshMs` are plain `uint16`
fields with no pointer wrappers:

- Zero selects the protocol-safe default (`4` seconds and `1000` milliseconds).
- Every non-zero value (`1..65535`) is valid.
- Local validation rejects out-of-range values before any handshake or reverse
  result is sent. `RuntimeConfig.Clock` selects an injectable clock; nil selects
  the real clock.

Any inbound bytes reset the connection silence clock. After `ClientPingTimeoutS`
of silence the SDK sends `ping`; if another full `ClientPingTimeoutS` passes without
inbound bytes, the connection fails with a `TimeoutError`. Direct dial/handshake
and reverse greeting reads use a 5-second deadline unless the caller's context
cancels earlier. Both handshake directions verify the strict predicates
`2 * client_ping_timeout_s < shard_ping_timeout_s` and
`2 * client_pulse_refresh_ms < shard_pulse_timeout_ms`.

## Lifecycle and ownership rules

### Connections

- A `Connection` is bound to one physical TCP connection and one assigned shard
  index. There is no transparent reconnect, no automatic retry of
  `backpressured`, `no_index_available`, or `not_accepting`, and no resend of
  requests. All returned errors are surfaced to the caller.
- `Connection.Close(ctx)` abandons the connection after a
  best-effort `close_conn`. After a voluntary close of a live connection,
  `Connection.Err()` reports the local closed sentinel (`*LocalError`), never
  nil. A prior transport failure remains the terminal connection error.
- On connection loss, one terminal error is fanned out to all pending operations,
  session handles, and `Connection.Err()` owned by that connection.
- Connection failure also clears incomplete delivery reassembly state.

### Sessions and payloads

- A created session exposes its own minted id via `OriginalID()` and `Repeats() == 0`.
- A delivered session uses its active delivery id internally for
  `Append`/`Overwrite`/`Close`/`Repeat`/pulses, while `OriginalID()` and `Repeats()`
  return the head frame's original id and repeats count.
- One caller payload operation (`Create`, `Append`, `Overwrite`) produces exactly one
  chunk and one request frame. The SDK never splits payloads automatically. Payloads
  exceeding the exact frame capacity are rejected locally with `LocalError`.
- Server-side session size limits are not duplicated locally; the shard's
  `session_too_large` refusal is returned as a protocol error and leaves the
  session unchanged.
- `Session.Close()` maps to `close_session` (delete without compensation).
  `Session.Repeat(delayS)` maps to `repeat` and requires `delayS > 0`; `Repeat(0)` is
  rejected locally with `LocalError`.
- `Connection.Close()` does not close individual sessions; active sessions are
  queued for compensation by the shard when the connection closes.

### Compensation deliveries and callback ownership

- Delivery frames are acknowledged cumulatively as head and continuation frames
  arrive. Acknowledgements are written on the wire before any callback starts for
  that delivery, and the callback starts only after the final frame has been
  acknowledged.
- Duplicate/retransmitted frames are acknowledged without appending bytes again.
  Sequence gaps, continuation-before-head, conflicting metadata, or malformed
  metadata are protocol violations that fail the connection with a `CodecError`.
- Callbacks run concurrently across deliveries, outside the connection read loop.
  Slow callbacks do not delay acknowledgements or other deliveries. Callbacks may
  re-enter the SDK, including session operations and nested closes.
- Disposition is explicit and callback-owned: returning `nil` or an error never
  auto-closes or auto-repeats the delivered session. Callback errors and recovered
  panics are reported through `OnError` and never kill connection goroutines.
- Auto-pulsing for a delivered session starts once the final delivery is
  acknowledged and continues after the callback returns (whether it returned nil or
  an error) until an explicit `Session.Close()` or `Session.Repeat()` completes, a
  terminal session failure occurs, or the connection fails. Returning without a
  disposition is never an implicit repeat.
- Ownership of each delivery's assembled `stored` buffer transfers to the callback.
  Callbacks may retain `stored` and slices returned by `Chunks`; the SDK will not
  mutate or reuse them.
- `Chunks(stored)` is a zero-allocation iterator over `[uvarint(len)][chunk]`
  entries: each payload aliases `stored`. Empty chunks are supported and malformed
  streams are reported through `Next`/`Err` as `CodecError`.

### Listener shutdown

`Listener.Close(ctx)`:

- stops accepting new reverse connections;
- closes pending greeting sockets and active reverse connections;
- cancels and clears in-flight delivery reassembly;
- joins internal I/O, scheduler, and helper goroutines without waiting for user
  callbacks or user `OnError` handlers.

Cancelling the context passed to `Listen` triggers the same shutdown. A
pre-cancelled `Close` returns the context error locally without closing the
listener; cancellation after shutdown starts returns the context error while
shutdown continues in the background.

## Error model

All exported error categories support `errors.Is` and `errors.As`.

| Type | Meaning |
| --- | --- |
| `*ProtocolError` | Protocol refusal from the shard. Carries raw `Code uint16`, raw `Description string`, `Repeatable bool`, and `Closes bool`. |
| `*TransportError` | I/O or transport failure; wraps the underlying cause via `Unwrap`. |
| `*TimeoutError` | Timeout or expired deadline, including the 5-second handshake deadline and client liveness failure; wraps its cause. |
| `*LocalError` | Local argument/state failure, including the closed-connection sentinel, invalid busy arguments, payload/argument validation, and listener-closed errors; wraps its cause. |
| `*CodecError` | Malformed frames or protocol violations. `Code` retains the wire error code where one exists (`protocol_error` for framing/decoding defects, or the mismatch code for handshake timeout predicate failures); zero means no wire code. |

`ProtocolError` preserves unknown numeric codes unchanged:

- Known codes are classified with `Repeatable` and `Closes` from the protocol table:
  `internal`, `protocol_error`, `frame_too_large`, `bad_argument`, `version_mismatch`,
  `bad_greet`, `unsupported_compensator`, `no_index_available`,
  `ping_timeout_mismatch`, `pulse_timeout_mismatch`, `not_accepting`,
  `backpressured`, `consensus_refused`, `unknown_compensator`, `unknown_session`,
  `foreign_index`, and `session_too_large`.
- Unknown codes remain terminal (`Repeatable=false`) and non-closing
  (`Closes=false`) while retaining their raw `Code` and `Description`.

Notable validation behavior:

- `backpressured`, `no_index_available`, and `not_accepting` are surfaced as
  repeatable protocol errors; the SDK never retries them transparently.
- A protocol refusal is terminal for that operation; `backpressured` leaves the
  session usable for a caller-driven retry.
- Runtime config validation, payload capacity checks (including frame prefix, op,
  fixed arguments, and the payload length varint), empty create compensator name,
  `Repeat(0)`, busy fraction/force validation, and `omitIndices` values above
  `65535` are rejected locally with `LocalError` before any frame is written.

`ConnectOptions.OnError` and `ListenOptions.OnError` receive callback errors,
recovered callback panics, pulse failures, and background write failures. They are
invoked asynchronously and may re-enter the SDK; nil discards errors. Callback
errors never close or repeat a session.

## Concurrency guarantees

- `ClientManager`, `Connection`, `Session`, and `Listener` are safe for
  concurrent use.
- Each connection has one read loop, one serialized write loop, one liveness loop,
  and one connection-owned pulse scheduler. Frame writes are serialized per
  connection; control traffic and delivery acknowledgements/ping replies use a
  higher-priority write queue so they are not starved by normal queued traffic.
- Session-mutating operations are serialized per `Session`. `pulse` is exempt from
  the serializer and may interleave with a pending mutation. Distinct sessions may
  pipeline concurrently on one connection.
- Requests are matched by correlation id for `create` and by session id plus commit
  operation kind for mutations; `commit_pulse` never satisfies a mutation wait.
- `Connection.Create` supports concurrent pipelined creates matched by
  correlation id.
- The read loop never runs a user callback and never waits for callback
  completion. User callbacks and `OnError` handlers are never invoked while an
  internal lock is held.
- `OnError` handlers, callbacks, and session operations can re-enter the SDK
  without deadlock.
- Per-session pulses are owned by the connection and stop on `Close`, `Repeat`,
  terminal session failure, or connection loss.

## Cancellation semantics

All transport operations (`Connect`, `Listen`, `Create`, `Append`, `Overwrite`,
`Close`, `Repeat`) take a context as their first argument.

Semantics:

- **Before writing:** cancellation aborts locally with the context error and sends
  no frame.
- **After writing:** the method returns the context error to the caller, but the
  pending commit is still consumed. Per-session serialization remains occupied
  until that commit arrives or the connection fails. A late successful commit for
  a cancelled `Close`/`Repeat` still stops pulsing.
- **Cancelled create cleanup:** if a `Create` that already wrote its
  `create` frame is cancelled and the `create` later commits successfully, the SDK
  immediately sends `close_session` for the minted session to avoid an orphan
  active session.
- **Connection cancellation:** `Connect` aborts dialing/handshake and closes
  the socket once; `Listen` cancellation triggers listener shutdown.
- `Close` cancellation bounds only how long the caller waits for shutdown;
  shutdown continues in the background. Pre-cancelled closes return the context
  error without initiating shutdown.

## Testing

Run all commands from `sdks/go` unless noted.

Unit tests do not require a shard binary and do not run `acceptance`-tagged
integration scenarios:

```sh
go test ./...
```

Acceptance tests are guarded by the `acceptance` build tag and cover both the
single-host acceptance harness and the three-host integration suite described in
`designs/integration-testing.md`. The suite launches isolated dev-mode shards
using `MPY6A_BIN` (default `zig-out/bin/mpy6a`, resolved relative to the working
directory and package paths up to the repository root). Build the shard from the
repository root with `zig build`, or point at an existing executable:

```sh
MPY6A_BIN=/absolute/path/to/mpy6a go test -tags acceptance ./...
```

Standard acceptance and hardening commands:

```sh
go vet -tags acceptance ./...
go test -tags acceptance ./...
MPY6A_BIN=/absolute/path/to/mpy6a go test -tags acceptance -count=1 ./...

# Repeat the suite to check timing-sensitive scenarios for flakes.
go test -tags acceptance -count=2 ./...
```

The single-host generated dev config has no `cluster` block, points the
compensator registry at the Go listener, uses test-safe liveness/compensation
timings that still satisfy the strict predicates, allocates a free port, uses
temporary WAL/shm paths, and cleans up the child process and files
unconditionally. The three-host suite generates `H1`/`H2`/`H3` configs on
`127.0.0.1`/`127.0.0.2`/`127.0.0.3`, validates every config with
`mpy6a config validate`, and removes temp trees plus `/dev/shm` batteries and
their `.meta`/`.meta.tmp`/`.tmp` sidecars. Every child runs in its own process
group; teardown stops all groups even on failure.

### Expected skips today

A skipped scenario is explicitly reported as `--- SKIP:` with a reason naming
the missing production mechanism and source files. `TestSkipReasonsAudited` is
an untagged meta-test that rejects empty skip reasons, rejects direct skips in
acceptance-tagged tests without a `src/*.zig` reference or known mechanism name,
and does not flag dynamic helper skip reasons.

The remaining skipped integration tests are placeholders for the single
out-of-scope `replica-catch-up` prerequisite (`OP_DELIVER_LOG` delivery paired
with durable consensus WAL recovery through `IndexLogic.recover(tails)`). The
survivor-side isolation/capture mechanisms and restart-self-isolation startup
wiring are wired and active:

| Test | Scenario | Missing production mechanism | Source references |
| --- | --- | --- | --- |
| `TestSessionLifecycleKillAndRestartWholeShard` | Phase 4.6 kill and restart whole shard | `OP_DELIVER_LOG` catch-up plus durable consensus WAL recovery (`IndexLogic.recover(tails)`) | `src/cluster_transport.zig`, `src/index.zig`, `src/consensus_driver.zig` |
| `TestQuorumIsolationHostReturnSelfIsolate` | Phase 6.1 failed host returns | `OP_DELIVER_LOG` catch-up plus durable consensus WAL recovery (`IndexLogic.recover(tails)`) | `src/cluster_transport.zig`, `src/index.zig`, `src/consensus_driver.zig` |
| `TestQuorumIsolationLossOfQuorumPostRecoveryPhantom` | Phase 6.3 post-recovery phantom half | `OP_DELIVER_LOG` catch-up plus durable consensus WAL recovery (`IndexLogic.recover(tails)`) | `src/cluster_transport.zig`, `src/index.zig`, `src/consensus_driver.zig` |

The Phase 4.1-4.5, Phase 5.1-5.4, Phase 6.2, Phase 6.3 refusal-half, and
Phase 6.4 fast-restart-without-neighbor-isolation scenarios run actively. The
restart-startup scenarios emit and assert the structured `startup_recovery` and
`self_isolate` branch/completion records; the lifecycle scenarios synchronize
on the stable JSON lifecycle events (`isolation_start`, `isolation_capture_step`,
`isolation_capture_finish`, `isolation_finish`) on the author and replica and
on the structured `consensus replica applied` debug record before killing a
host. The harness uses `compensation_delay = 1s` rather than the design
sketch's 500ms because the production validator accepts whole seconds only; see
`cluster_harness_test.go` and `docs/integration-testing-followups.md`.

### Scenario mapping and follow-ups

`docs/integration-testing-followups.md` at the repository root records the full
scenario-to-test mapping, the remaining out-of-scope production prerequisite,
cleanup coverage, and the order for replacing each skip with an active scenario
body as replica catch-up and durable consensus recovery land.

Formatting, vetting, race tests, and fuzz smoke tests:

```sh
gofmt -l .
go vet ./...
go test -race ./...
go test -run=^$ -fuzz=FuzzDecodeFrame -fuzztime=5s .
go test -run=^$ -fuzz=FuzzDecodeUvarint -fuzztime=5s .
```

`gofmt -l .` should print nothing. The fuzz smoke commands run the seed corpus plus
a short fuzzing pass; they require no shard binary.
