# Client SDK Design

Promoted from `.mailbox/client-sdk-creator/3.md`.

This document specifies a language-neutral client SDK contract for the RPC described in
`docs/client-protocol.md`. It defines public behavior, wire mapping, concurrency, error handling,
liveness, and acceptance testing without depending on a particular runtime or concurrency primitive.
The pseudo-Go notation used below is a specification language, not a requirement on the target
language:

```go
type ADT oneof {
	Variant1 Type1
	Variant2 Type2
}

!T = (T, error) // either T or error, never both
!_ = error      // error or success
?T = oneof {
	Some T
	Nil  struct{}
}
u128 = [16]byte = [2]uint64
```

## 1. Scope and protocol mapping

The SDK supports two connection roles:

- **Direct connections** created by `Connect`, used to create and drive sessions on an assigned
  shard index.
- **Reverse connections** accepted by `Listen`, used to receive compensation deliveries dialed by
  a shard. Reverse capability is optional for an SDK deployment; a deployment may run only session
  session creators or only compensators.

The SDK maps directly onto the wire protocol:

- Transport is TCP with u16le length-prefixed frames, a 4094-byte body cap, and protocol version 1.
- `Connect` performs a direct `handshake`. The front selects an index excluding `omitIndices`; the
  connection is bound to that index and every session created over it is owned by that index.
  Sending an operation for a session to another index is refused with `foreign_index`.
- `Listen` accepts shard-initiated `handshake_reverse` dials for configured compensator names and
  answers with `handshake_reverse_result`.
- Each session operation produces one request frame and exactly one commit frame: `create`,
  `append`, `overwrite`, `close_session`, `repeat`, or `pulse`. There is no separate error frame.
- Sessions are half-duplex. Concurrent mutating operations on one session are serialized by the SDK;
  pipelining across distinct sessions on one connection is allowed.
- Stored session bytes are a sequence of chunks, each encoded as a `uvarint` byte-length prefix
  followed by chunk bytes. The server cap is `session_max_bytes`, default 16384 stored bytes.
- `Session.Close()` maps to `close_session`, deleting the session without compensation.
  `Session.Repeat(delayS)` maps to `repeat`, removing the session from the active set and placing
  it in the compensation queue. Closing a `Connection` causes the shard to queue all
  active sessions for compensation; it does not delete them.
- Compensation delivery frames carry the newly minted active session id, `original_id`,
  `repeats`, `seq_id`, `final`, and a payload slice of the stored byte stream including chunk
  length prefixes. Deliveries for different sessions may interleave on one connection. Acks are
  cumulative and must arrive on the same connection generation.
- Compensation delivery leaves the delivered session active after the final acknowledgement. The
  compensator must explicitly finish it with `close_session` or `repeat`, keeping it alive with
  pulses until then.
- Error responses are stable numeric `u16` codes with a description and classification metadata.
  Unknown codes are preserved.

## 2. Public API

```go
type Endpoint struct {
	Host string
	Port uint16
}

type Clock interface {
	Now() time.Time
	NewTimer(d time.Duration) Timer
	NewTicker(d time.Duration) Ticker
}

type BusyForce u8 // none=0, green=1, yellow=2, red=3

type RuntimeConfig struct {
	// Optional overrides; protocol-safe defaults are used when zero/absent.
	ClientPingTimeoutS   uint16 // default 4; valid range 1..65535
	ClientPulseRefreshMs uint16 // default 1000; valid range 1..65535

	// Optional injectable clock/timer for deterministic tests.
	Clock Clock
}

type ConnectOptions struct {
	// Connection-level compensator name sent in `handshake`; empty for creator-only connections.
	// Non-empty makes this connection eligible for compensation delivery for that name.
	// Does not restrict Connection.Create.
	CompensatorName string
	// Optional handler for delivered sessions. It may also be installed or replaced
	// later with Connection.SetCompensator; a handler must be installed before a
	// delivery arrives.
	Compensator Compensator
	// Optional liveness defaults/overrides.
	Runtime RuntimeConfig
}

type ListenOptions struct {
	// Names served on reverse handshakes; each must match a configured compensator.
	Compensators []string
	// Callback invoked for delivered sessions for any served name.
	Compensator Compensator
	// Optional liveness defaults/overrides.
	Runtime RuntimeConfig
}

type BusyReporter interface {
	// Reports local load to the shard. No automatic metric collection is performed;
	// a handle that never calls ReportBusy remains green.
	ReportBusy(cpu, io, mem f32, force BusyForce) !_
}

type ClientManager interface {
	// Direct connection. omitIndices are excluded in handshake.
	Connect(opts ConnectOptions, ep Endpoint, omitIndices []uint32) !Connection
	// Reverse listener; returns immediately with a closeable handle.
	Listen(opts ListenOptions, ep Endpoint) !Listener
}

type Listener interface {
	BusyReporter
	Close() !_
	Addr() Endpoint
}

type Connection interface {
	BusyReporter
	// Assigned index id from handshake_result.
	Index() uint32

	// Per-session compensator name is mandatory and non-empty; payload is one chunk.
	Create(compensator string, payload []byte) !Session

	// Installs or replaces the compensation callback for the compensator name
	// declared in the handshake. Rejected for creator-only connections that
	// declared no name.
	SetCompensator(callback Compensator) !_

	// Non-blocking poll of the terminal connection error; nil while the connection is live.
	Err() !_

	// Abandons the connection; the shard queues active sessions for compensation.
	Close() !_
}

type Session interface {
	// For created sessions: its own minted id. For delivered sessions: original_id from head.
	OriginalID() u128

	Append(payload []byte) !_
	Overwrite(payload []byte) !_
	Close() !_              // close_session: delete without compensation
	Repeat(delayS uint32) !_ // repeat: leave active set, queue compensation after delayS

	// Delivered sessions only: metadata from the head frame; 0 for created sessions.
	Repeats() u64
}

// Delivery callback. Stored bytes are the concatenated stored stream with intact
// uvarint chunk prefixes.
type Compensator func(compensator string, repeats u64, stored []byte, session Session) !_
```

The active delivery `session_id` stays internal to the `Session` handle and is used for
acknowledgements, `close_session`, `repeat`, and `pulse`.

## 3. Compensation delivery contract

### 3.1 Callback data

The SDK reassembles all `compensation_delivery` frames for one session in sequence order into the
raw stored byte stream: a `[]byte` containing each chunk's `uvarint` length prefix followed by its
bytes. It does not pre-materialize a slice of chunks. Instead it exposes a zero-allocation iterator
over the stored stream that yields `[uvarint(len)][raw]` chunks.

The callback receives the compensator name, `repeats` from the delivery head, the stored byte
stream, and the `Session` handle.

- `Session.OriginalID()` returns `original_id` for delivered sessions and the session's own minted
  id for sessions created by `Create`.
- `Session.Repeats()` returns the head `repeats` for delivered sessions and `0` for created
  sessions.

### 3.2 Disposition

Disposition is explicit and owned by the callback:

- Returning success does not auto-close the delivered session.
- Returning an error does not auto-repeat it; callback errors are only surfaced or logged by the
  SDK.
- The SDK automatically pulses a delivered session while its callback runs. Auto-pulsing stops once
  the callback completes `Session.Close()` or `Session.Repeat()`, or the connection dies.

### 3.3 Acknowledgement and concurrency

- Head and continuation frames are acknowledged cumulatively as they arrive during reassembly.
- The callback is invoked only after the final frame has been acknowledged.
- Callbacks run concurrently across deliveries by default.
- A slow callback must not block acknowledgements or other deliveries on the connection. Frame
  writes are serialized per connection.
- Callbacks may call back into the SDK, including session operations and creating new sessions.

## 4. Operations, errors, and concurrency

### 4.1 Synchronous operations

Every session operation that produces a commit frame is synchronous from the caller's perspective:
it returns success or a typed error after the matching commit frame is processed. `Create` returns
`(Session, error)` directly.

`Connection.Err()` is a non-blocking poll of the terminal connection error: it returns nil
while the connection is live and the transport error after the connection fails. It does not report
the last per-operation error.

### 4.2 Backpressure and concurrency

- `backpressured` is not retried transparently. It is surfaced as a repeatable protocol error so
  callers control retry policy.
- Mutating operations are serialized per `Session` inside the SDK; `pulse` is exempt.
- Distinct sessions may pipeline concurrently on one connection.
- `ClientManager`, `Connection`, `Session`, and `Listener` are safe for concurrent use.
- Caller-driven cancellation is supported where the language provides it.

### 4.3 Error taxonomy

The public error surface has distinct categories:

- **Protocol refusal:** raw numeric `u16` code, description, `repeatable` flag, and `closes` flag.
  Unknown codes are preserved as terminal and non-closing. Named constants or helpers for known
  codes are encouraged but must never lose unknown `u16` values.
- **Transport/IO failure.**
- **Timeout or cancellation.**
- **Local argument or state error.**
- **Codec or protocol violation.**

## 5. Liveness, timeouts, and delivery registration

### 5.1 Timeout configuration

`RuntimeConfig` supplies optional `ClientPingTimeoutS` (default 4) and
`ClientPulseRefreshMs` (default 1000), overridable on `Connect` and `Listen`. Both fields are
`uint16`; the SDK validates `1 <= value <= 65535` locally before sending any handshake or reverse
result. Zero or out-of-range values are local argument errors. The wire encoding is a `uvarint`,
which is lossless for this domain.

Timeout predicates are strict:

- `2 * client_ping_timeout_s < shard_ping_timeout_s`
- `2 * client_pulse_refresh_ms < shard_pulse_timeout_ms`

Direct and reverse handshakes order the fields differently:

- **Direct `handshake`:** the client sends its timeout values before receiving `handshake_result`.
  On success, `handshake_result` returns the shard thresholds and the SDK verifies both predicates;
  failure is reported as a codec/liveness mismatch. A refusal such as `ping_timeout_mismatch` or
  `pulse_timeout_mismatch` is surfaced as a typed protocol error with no automatic reconnect or
  retry.
- **Reverse `handshake_reverse`:** the shard sends its thresholds first. The client validates its
  configured values against the strict predicates before replying. If validation fails, it answers
  `handshake_reverse_result` with `status = 1` and the corresponding `commit_error`
  (`ping_timeout_mismatch` or `pulse_timeout_mismatch`) and closes the connection; the dial fails.

### 5.2 Timer ownership

The SDK owns connection `ping` / `commit_ping` and per-session `pulse` timers transparently.
It answers shard `ping` with `commit_ping` and sends its own `ping` after client-side silence to
detect a dead shard. An injectable clock/timer abstraction is optional and recommended for
deterministic unit tests, not required in the public surface.

### 5.3 `Listen` lifecycle and delivery handlers

`Listen` returns a closeable `Listener` handle rather than blocking forever. It binds `ep` and
serves every name in `ListenOptions.Compensators`. `Close()` stops accepting new reverse
connections and drains or cancels in-flight connections. A reverse greeting requesting a name not
in the configured set is rejected with `unsupported_compensator`.

Compensation deliveries do not require a separate compensation channel: any direct `Connect`
connection whose handshake announced a non-empty `CompensatorName` is eligible for deliveries for
that name, whether it also creates sessions or is opened solely as a dedicated compensator
connection. Reverse connections accepted by `Listen` remain an alternative for shards that dial
the compensator. The callback may be supplied in `ConnectOptions.Compensator` or installed (and
replaced) later with `Connection.SetCompensator`; it must be installed before the first delivery
arrives. A creator-only connection with an empty handshake name never receives deliveries, and
calling `SetCompensator` on it is a local error.

The connection-level `CompensatorName` and per-session create name are independent:

- `ConnectOptions.CompensatorName` selects the connection's pooling and delivery identity; it does
  not restrict `Connection.Create`.
- A direct connection announcing `CompensatorName = "A"` may call `Create("B", payload)` for any
  configured compensator `"B"`, just like a creator-only connection.
- `Create` validates only that its `compensator` argument is non-empty; whether the name is
  configured is decided by the server (`unknown_compensator`).
- A non-empty handshake name must be in the shard registry; otherwise the handshake is refused with
  `unsupported_compensator` and the connection closes.

## 6. Connection lifecycle and payload policy

### 6.1 Connection lifecycle

A `Connection` is bound to one physical connection and assigned index. There is no transparent
reconnect and no automatic retry of `no_index_available` or `not_accepting`. On connection loss,
all `Session` handles owned by that connection fail terminally with a transport error.

`Connection.Close()` abandons the connection; the shard queues its active sessions for
compensation (`attempted = false`, due `now + compensation_delay`). `Session.Close()` deletes a
single session without compensation.

### 6.2 Payload and argument validation

One API call produces exactly one protocol chunk. The SDK never splits `Create`, `Append`, or
`Overwrite` payloads automatically. It rejects locally any payload that exceeds the exact frame
capacity, accounting for varint widths and frame headers, before sending. `Overwrite` follows the
same one-call-one-chunk rule.

The SDK also rejects locally:

- an empty compensator name on `Create`,
- `Repeat(0)`,
- index values outside `0..65535`.

An empty compensator name on `Connect` is allowed for creator-only connections. Session-cap
checks are left to the server's `session_too_large` response.

### 6.3 Load reporting

Both compensator-capable handles expose `ReportBusy(cpu, io, mem f32, force BusyForce) !_` through
`BusyReporter`:

- `Listener.ReportBusy` reports local load to every live reverse-compensation connection accepted
  by that listener.
- `Connection.ReportBusy` sends the report on its single direct connection and requires a
  non-empty handshake compensator name; calling it on a creator-only connection is a local
  argument/state error.
- The SDK performs no automatic metric collection. A connection that never reports is green.
- Local validation rejects non-finite fractions, fractions outside `0..1`, and `force` outside
  `0..3`; the shard still validates the frame. `BusyForce` encodes `none=0`, `green=1`, `yellow=2`,
  `red=3`.

## 7. Acceptance testing

Testing runs against a shard in dev mode. A shard is in dev mode when its config has no `cluster`
block; the default `mpy6a.cfg` is such a solo shard. The SDK listener address or addresses are
listed in the compensator registry of the dev config. Tests may override liveness and compensation
timing knobs in the dev config to keep the suite fast.

Two scenarios are mandatory behavioral requirements:

1. **Explicit repeat:** create a session with a non-empty per-session compensator name, append and
   overwrite chunks, call `Session.Repeat(delayS)`, then wait for the shard's reverse dial to the
   `Listener`, callback invocation, and reconstructed data. Finish by calling `Session.Close()` on
   the delivered handle.
2. **Abrupt connection loss:** create and fill a session, then close or kill the creator connection
   (or send `close_conn`) while the compensator listener remains active. Wait for the shard to
   reverse-dial after its connection-loss queueing pass and `compensation_delay`. An abrupt TCP
   disconnect or `close_conn` queues active sessions on the next shard pass with due time
   `now + compensation_delay`; `shard_pulse_timeout` applies only when the socket remains open and
   silent.

Both scenarios assert:

- byte-exact reconstructed stored stream,
- intact chunk boundaries through the zero-allocation chunk iterator,
- `Session.OriginalID()`,
- `repeats`.

These scenarios are specified in language-neutral behavioral terms. A machine-runnable conformance
adapter contract is optional; each SDK may provide native tests implementing the written scenarios
against the dev shard.
