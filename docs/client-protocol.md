# Client wire protocol

This document describes the binary protocol clients and compensators use to talk to an mpy6a shard
over TCP. It is derived from the implementation in `src/client_protocol.zig`, `src/front.zig`, and
`src/index.zig`.

Companion documents:

- `docs/client-protocol-acceptance.md`: acceptance criteria and behavior tests.
- `docs/compensation-queue.md`: how queued sessions are stored and scheduled.

## 1. Transport and framing

The protocol runs over a TCP byte stream. Frames may be split across reads or coalesced in one read;
a receiver reassembles them from the stream.

Every frame is:

```
+--------------------------+----------------------------------+
| length: u16 little-endian| body: exactly `length` bytes     |
+--------------------------+----------------------------------+
```

- The length prefix covers the body only. It does not include the two prefix bytes.
- The body begins with a one-byte `op_code` followed by the operation arguments.
- A frame body is at least 1 byte and at most 4094 bytes. The complete frame, prefix included, is at
  most 4096 bytes (`FRAME_CAP`).
- A length of 0, or a length above 4094, is a framing error.
- A one-byte body is legal only for the argument-free operations: `ping` (`0x04`), `commit_ping`
  (`0x05`), and `close_conn` (`0x07`). Any other one-byte frame is a framing error.
- After `length` bytes of body have been read, no bytes belong to the frame. Extra bytes of body are
  a decoder error (`TrailingBytes`).

The server sends one frame at a time on a connection and processes received frames in order. A
client may pipeline requests, but half-duplex rules apply per session (see §8).

## 2. Encoding conventions

All multi-byte integers are little-endian.

| Notation  | Encoding                                                                    |
| --------- | --------------------------------------------------------------------------- |
| `u8`      | One byte.                                                                   |
| `u16le`   | Unsigned 16-bit integer, little-endian.                                     |
| `u32le`   | Unsigned 32-bit integer, little-endian.                                     |
| `u64le`   | Unsigned 64-bit integer, little-endian.                                     |
| `u128le`  | Unsigned 128-bit integer as two little-endian `u64` halves, low half first. |
| `uvarint` | Unsigned base-128 varint, 7 bits per byte, high bit set on non-final bytes. |
| `bytes`   | `uvarint` byte length followed by that many raw bytes.                      |
| `bool`    | One byte: `0x00` is false, `0x01` is true. Any other value is an error.     |
| `f32le`   | IEEE-754 binary32 bit pattern stored as little-endian `u32le`.              |

A `uvarint` must terminate within 10 bytes and must not overflow 64 bits. Truncated or overlong
varints are decoder errors.

### 2.1 `commit_error`

A `commit_error` is a protocol refusal:

```
u16le     code
rawbytes  desc, without a length prefix, occupying the rest of the frame
```

The description is the tail of the frame. It may contain 0 to 256 bytes; more than 256 bytes is a
decoder error. No bytes may follow the description.

Where an error is optional (the `commit_append` through `commit_pulse` frames and
`commit_compensation_delivery`), the encoding is:

- Empty remainder of the frame: success, no error.
- Non-empty remainder: a `commit_error`. A remainder of exactly one byte is truncated and therefore
  a protocol error.

In `handshake_result`, `handshake_reverse_result`, and `commit_create`, the error is selected by an
explicit status byte instead.

Unknown error codes are preserved on the wire. They are terminal for the client, should be logged,
and are neither repeatable nor connection-closing by classification.

## 3. Operation codes

The first byte of every body is an `op_code`. Codes are grouped into four classes; codes from `0x40`
upward have no class and are rejected as unknown operations.

| Range        | Class        |
| ------------ | ------------ |
| `0x00..0x0F` | control      |
| `0x10..0x1F` | session      |
| `0x20..0x2F` | commit       |
| `0x30..0x3F` | compensation |
| `0x40..0xFF` | unassigned   |

Unassigned codes inside a class range are also rejected by the decoder. A malformed frame, unknown
operation, bad tag, bad bool, bad length, truncated argument, or trailing body byte produces
`protocol_error`.

### 3.1 Complete op table

Direction in the table uses `C` for client or compensator, and `S` for shard server (front or
index).

| Code | Op                             | Direction | Arguments                                                                                   |
| ---- | ------------------------------ | --------- | ------------------------------------------------------------------------------------------- |
| 0x00 | `handshake`                    | C -> S    | version, excluded set, compensator name, client ping timeout, client pulse refresh          |
| 0x01 | `handshake_result`             | S -> C    | status; on success index id, index count, shard timeouts; on error `commit_error`           |
| 0x02 | `handshake_reverse`            | S -> C    | version, requested name, caller index id/count, shard timeouts                              |
| 0x03 | `handshake_reverse_result`     | C -> S    | status; on success name, client ping timeout, client pulse refresh; on error `commit_error` |
| 0x04 | `ping`                         | both      | none                                                                                        |
| 0x05 | `commit_ping`                  | C -> S    | none                                                                                        |
| 0x06 | `busy`                         | C -> S    | cpu, io, mem load fractions, force level                                                    |
| 0x07 | `close_conn`                   | C -> S    | none                                                                                        |
| 0x10 | `create`                       | C -> S    | correlation id, compensator name, initial payload                                           |
| 0x11 | `append`                       | C -> S    | session id, chunk payload                                                                   |
| 0x12 | `overwrite`                    | C -> S    | session id, replacement payload                                                             |
| 0x13 | `close_session`                | C -> S    | session id                                                                                  |
| 0x14 | `repeat`                       | C -> S    | session id, timeout seconds                                                                 |
| 0x15 | `pulse`                        | C -> S    | session id                                                                                  |
| 0x20 | `commit_create`                | S -> C    | correlation id, status; on success session id; on error `commit_error`                      |
| 0x21 | `commit_append`                | S -> C    | session id, optional `commit_error` tail                                                    |
| 0x22 | `commit_overwrite`             | S -> C    | session id, optional `commit_error` tail                                                    |
| 0x23 | `commit_close`                 | S -> C    | session id, optional `commit_error` tail                                                    |
| 0x24 | `commit_repeat`                | S -> C    | session id, optional `commit_error` tail                                                    |
| 0x25 | `commit_pulse`                 | S -> C    | session id, optional `commit_error` tail                                                    |
| 0x30 | `compensation_delivery`        | S -> C    | session id, delivery metadata, final flag, payload chunk                                    |
| 0x31 | `commit_compensation_delivery` | C -> S    | session id, cumulative acknowledged sequence, optional `commit_error` tail                  |

## 4. Control operations

### 4.1 `handshake` (0x00)

```
u16le      version
uvarint    excluded_count
u16le[]    excluded_index_id, repeated excluded_count times
bytes      compensator_name (may be empty)
uvarint    client_ping_timeout_s
uvarint    client_pulse_refresh_ms
```

The direct greeting is the first frame on a newly accepted client connection.

- `version` must equal `1`. Any other value is refused with `version_mismatch`.
- `compensator_name` may be empty. If it is non-empty, it must name a configured compensator;
  otherwise the greeting is refused with `unsupported_compensator`.
- `excluded_index_id` values name indexes the client does not want to be assigned to. Values outside
  the configured index range are ignored.
- Ping and pulse values must satisfy:
    - `1 <= client_ping_timeout_s <= 65535` and `2 * client_ping_timeout_s < shard_ping_timeout_s`
    - `1 <= client_pulse_refresh_ms <= 65535` and
      `2 * client_pulse_refresh_ms < shard_pulse_timeout_ms`

    Violations are refused with `ping_timeout_mismatch` or `pulse_timeout_mismatch` respectively.
    The comparisons are strict.

### 4.2 `handshake_result` (0x01)

```
u8         status
if status == 0:
  u16le    index_id
  u16le    num_indexes
  uvarint  shard_ping_timeout_s
  uvarint  shard_pulse_timeout_ms
if status == 1:
  commit_error
```

`status = 0` means the client was assigned to index `index_id` out of `num_indexes` configured
indexes. `index_id` is zero-based. The shard timeouts are returned so the client can verify the
timeout predicates itself.

`status = 1` is a refusal. The server writes the frame and closes the TCP connection. The `desc`
normally carries the symbolic code name, but clients must branch on the numeric `code`.

Index selection is round-robin over configured indexes that are not in the exclusion list and whose
accept gate is open.

- If every index is excluded (`candidate count == 0`), the refusal is `no_index_available`.
- If the front is draining, or no non-excluded index is accepting connections, the refusal is
  `not_accepting`.
- A non-handshake first frame is refused with `bad_greet`.
- An undecodable first frame or bad frame length is refused with `protocol_error`.
- If the complete greeting frame does not arrive within `client_handshake_timeout`, the socket is
  closed without sending any frame.

After a successful greeting, the front hands the socket to the selected index. The index begins
reading at the first frame after the greeting; the greeting itself is not replayed to the index.

### 4.3 `handshake_reverse` (0x02)

When a queued session is ready for compensation, the shard dials one of the compensator's configured
addresses. On that new connection the server sends:

```
u16le      version
bytes      compensator_name (requested name)
u16le      index_id
u16le      num_indexes
uvarint    shard_ping_timeout_s
uvarint    shard_pulse_timeout_ms
```

`index_id` and `num_indexes` identify the calling index. The whole reverse dial, from TCP connect
through receiving the reply, is bounded by `client_handshake_timeout`.

### 4.4 `handshake_reverse_result` (0x03)

The compensator answers the reverse greeting with:

```
u8         status
if status == 0:
  bytes    compensator_name (confirmed name)
  uvarint  client_ping_timeout_s
  uvarint  client_pulse_refresh_ms
if status == 1:
  commit_error
```

The confirmed name must match the requested name exactly. Ping and pulse values are checked against
the same strict predicates as §4.1. Any refusal, name mismatch, invalid frame, or timeout closes the
socket and reports the dial as failed; the queued session is retried later by the server.

A successful connection is adopted into the index connection pool under the key
`(compensator_id, addr_idx)`. Only one live connection may occupy that key; a later connection for
the same key is closed.

### 4.5 `ping` (0x04) and `commit_ping` (0x05)

Both frames have no arguments, giving a one-byte body (plus the length prefix).

- The shard sends `ping` when a client connection has been silent for one whole
  `shard_ping_timeout_s`.
- The client answers a `ping` with `commit_ping`.
- A client may also send `ping`; the shard answers it with `commit_ping`.
- Receiving `commit_ping` at the shard updates liveness only and produces no reply.
- If the connection remains silent for a second whole `shard_ping_timeout_s` after the shard sent
  `ping` (no frame or received bytes arrive), the shard closes the connection.

Any received bytes reset the connection silence clock.

### 4.6 `busy` (0x06)

A client connection, normally one declared as a compensator, reports its local load:

```
f32le      cpu
f32le      io
f32le      mem
u8         force
```

- `cpu`, `io`, and `mem` are load fractions in the range `0..1`.
- `force` values:
    - `0`: none, use the metrics
    - `1`: green
    - `2`: yellow
    - `3`: red

Any other `force` value is a protocol error.

`busy` has no reply frame. The latest report on a connection determines its load class for
compensation delivery selection:

1. If `compensator_id` is zero (the client declared no name), the connection is green.
2. If `force` is not none, it overrides the metrics until the next `busy` frame.
3. If the last `busy` is older than `compensator_metrics_stale`, the connection is green.
4. Otherwise the highest metric against the configured compensator thresholds decides red, then
   yellow, then green (comparison is `>=`).

A red connection is skipped for new delivery attempts when the compensator's policy is
`respect_red`; it may still be used when the policy is `ignore_red`. Among allowed connections, the
shard picks the best load class and then a session-seeded connection within that class.

### 4.7 `close_conn` (0x07)

No arguments. Requests an orderly connection close. The shard closes the connection; no reply frame
is sent.

Closing a connection does not delete its sessions. Active sessions owned by that connection are
queued for compensation by the next server pass with a `repeat` record carrying `attempted = false`
and a due time of now plus `compensation_delay`; a session already rebound to another connection
remains active. Delivery attempts on the closing connection fail (see §6.3).

## 5. Session operations

### 5.1 `create` (0x10)

```
u64le   correlation_id
bytes   compensator_name
bytes   payload
```

Creates a session on the owning index. `correlation_id` is echoed in `commit_create`.
`compensator_name` must name a configured compensator; it may be empty only for the protocol codec,
but a create with an empty or unknown name is refused with `unknown_compensator`. `payload` may be
empty.

### 5.2 `append` (0x11)

```
u128le  session_id
bytes   payload
```

Appends one chunk to the session's stored data. The stored form is the payload prefixed with its
`uvarint` byte length.

### 5.3 `overwrite` (0x12)

```
u128le  session_id
bytes   payload
```

Replaces the session's entire stored data with one chunk (payload with its `uvarint` length prefix).

### 5.4 `close_session` (0x13)

```
u128le  session_id
```

Removes an active session and its stored data without scheduling compensation. A queued session is
no longer active, so the client-facing operation on its id returns `unknown_session`.

### 5.5 `repeat` (0x14)

```
u128le  session_id
uvarint timeout_secs
```

Queues the active session for compensation with a due time of the author's current real time plus
`timeout_secs` and `attempted = false`. `timeout_secs` must be greater than zero; zero is refused
with `bad_argument` without writing a record. Very large values saturate at the maximum `u64`
nanosecond deadline.

A successful `commit_repeat` means the session has left the active set and remains queued for
compensation with that due time.

### 5.6 `pulse` (0x15)

```
u128le  session_id
```

Refreshes the session's liveness timer. It does not write a log record, does not wait for an
in-flight operation on the session, and does not change the session's half-duplex state. A `pulse`
on an active session is answered immediately with `commit_pulse`.

### 5.7 Commit replies

Every accepted session operation produces exactly one commit frame. There is no separate error
frame.

`commit_create` (`0x20`):

```
u64le  correlation_id
u8     status
if status == 0:
  u128le session_id
if status == 1:
  commit_error
```

`commit_append` (`0x21`), `commit_overwrite` (`0x22`), `commit_close` (`0x23`), `commit_repeat`
(`0x24`), `commit_pulse` (`0x25`):

```
u128le        session_id
optional      commit_error tail (empty means success)
```

For an operation that was accepted into the log, the reply is emitted after the operation's record
has been applied. Local gates may refuse an operation before it is logged; the client still receives
the corresponding commit frame with its error.

### 5.8 Session semantics and errors

- Sessions are owned by the index that minted their id. Sending an operation for a session owned by
  another index returns `foreign_index`.
- An operation naming a session that is not active returns `unknown_session`.
- Active sessions are half-duplex: while an operation on a session is in flight (waiting for its
  record to apply, or a create waiting for its answer to be sent), another `append`, `overwrite`,
  `close_session`, or `repeat` on that session returns `backpressured` without writing a record. The
  operation may be retried later. `pulse` does not obey this exclusion.
- The session size cap is `session_max_bytes` (default 16384 bytes) over stored bytes, counting each
  chunk's `uvarint` length prefix. `create`, `append`, and `overwrite` that would exceed the cap
  return `session_too_large` and leave the session unchanged. `overwrite` checks the replacement
  chunk alone.
- A create with an unknown or empty compensator name is recorded and refused with
  `unknown_compensator`; `commit_create` has status `1`, `session_id` absent.
- `consensus_refused` means the consensus layer refused admission of the operation.
- `bad_argument` means an argument check failed before the operation was recorded, such as `repeat`
  with `timeout_secs = 0`.
- A refusal that says it is repeatable (`backpressured`) may be retried; other errors are terminal
  for that operation.

## 6. Compensation delivery

When a queued session becomes due and the index decides to deliver it, the index creates an active
session (a new session id) carrying the queued data and original metadata, then sends the data to a
connection declared with the session's compensator name.

### 6.1 `compensation_delivery` (0x30)

```
u128le    session_id
u8        meta_tag
if meta_tag == 0:            // head frame, sequence 0
  u128le  original_id
  uvarint repeats
if meta_tag == 1:            // continuation
  uvarint seq_id
bool      final
bytes     payload
```

- `session_id` is the active session id being compensated (the newly minted session), not the
  original id. It is the id the compensator uses for acknowledgements and for subsequent
  `close_session` / `repeat` / `pulse` calls.
- The first frame of a delivery has `meta_tag = 0` and is implicitly sequence number 0. It carries
  `original_id`, the id of the original session before any generation crossing, and `repeats`, the
  session's retry/generation count (`retry_count`, starting at 0 and incremented on failed delivery
  attempts).
- Every later frame has `meta_tag = 1` and carries its explicit sequence number `seq_id`, starting
  at 1.
- `final` is true on the frame that carries the last stored byte of the session. It may be true on
  the head frame if the entire payload fits in one frame.
- `payload` is a slice of the session's stored bytes, including the `uvarint` length prefixes of its
  chunks. The compensator must concatenate payloads in sequence order to reconstruct the stored byte
  stream. The payload is split so that each frame stays within `FRAME_CAP`; the exact per-frame
  capacity depends on the metadata widths (see `payloadMax`).

The head frame must be acknowledged before any continuation is sent. After the head is confirmed,
continuations may be sent back to back, limited only by the connection's single send buffer.
Multiple deliveries for different sessions may interleave on one connection; each frame names its
session.

### 6.2 `commit_compensation_delivery` (0x31)

```
u128le        session_id
uvarint       seq_id
optional      commit_error tail (empty means success)
```

This is the compensator's cumulative acknowledgement:

- `seq_id = 0` acknowledges the head frame.
- `seq_id = n` acknowledges every frame with sequence number up to and including `n`.
- An acknowledgement that is less than or equal to the last confirmed sequence is stale and ignored.
- An acknowledgement greater than the sequence number of the final frame fails the attempt.
- A non-empty error tail (any `commit_error`) also fails the attempt.
- A successful acknowledgement resets the retransmit counter and the acknowledgement deadline.
- Confirming the final frame completes the attempt. The session remains active and starts its
  session pulse timer; the compensator is expected to finish it with `close_session` (discard) or
  `repeat` (schedule another compensation), and to keep it alive with `pulse` meanwhile.

Acknowledgements must arrive on the same connection and connection generation that carried the
delivery frames.

### 6.3 Retransmission and failure

- The server starts an acknowledgement deadline (`compensation_ack_timeout`, default 1000 ms) when
  the oldest unconfirmed frame is sent. The deadline is not restarted merely because more frames are
  sent.
- If the deadline expires without an acknowledgement, the server resends starting from the last
  confirmed sequence plus one (or the head if nothing has been confirmed). Each resend increments
  the retransmit count.
- If the retransmit count reaches `compensation_max_retransmits` (default 3) and the deadline
  expires again, the attempt fails.
- An explicit error in an acknowledgement, an acknowledgement beyond the end, closing the delivery
  connection, or losing the connection also fails the attempt.

Disposition of a failed attempt:

- The failure is recorded as `repeat{ session_id, retry_time, attempted }` with a due time of now
  plus `compensation_delay`. `attempted` is true if and only if the head frame was already sent
  (the attempt started).
- An attempt with `attempted = true` queues the session and increments its retry count by one.
- If no delivery started (for example, no allowed connection because of `respect_red` and a red
  connection), the session is queued again with `attempted = false` and its retry count is not
  incremented.
- If the attempt started, `compensation_max_attempts` is non-zero, and the failed attempt count
  `retry_count + 1` reaches that limit, the session is closed terminally instead of being queued:
  its stored data is deleted.

The retry count also travels in the next head frame as `repeats`.

## 7. Error codes

All error codes are stable `u16le` values. The numeric namespace never reuses meanings.

| Code   | Name                      | Repeatable | Closes | Meaning                                                                    |
| ------ | ------------------------- | ---------- | ------ | -------------------------------------------------------------------------- |
| 0x0001 | `internal`                | no         | no     | Internal failure while serving the operation.                              |
| 0x0002 | `protocol_error`          | no         | yes    | Malformed frame, unknown op, bad tag/bool/length, truncated or trailing.   |
| 0x0003 | `frame_too_large`         | no         | yes    | Frame or receive buffer exceeds `FRAME_CAP`.                               |
| 0x0004 | `bad_argument`            | no         | no     | Argument rejected before logging, e.g. `repeat` timeout of zero.           |
| 0x0005 | `version_mismatch`        | no         | yes    | Handshake version is not supported.                                        |
| 0x0006 | `bad_greet`               | no         | yes    | First frame is not a `handshake`.                                          |
| 0x0007 | `unsupported_compensator` | no         | no     | Greeting declared a non-empty name absent from the registry.               |
| 0x0008 | `no_index_available`      | yes        | no     | Every configured index was excluded by the client.                         |
| 0x0009 | `ping_timeout_mismatch`   | no         | yes    | Client ping timeout does not satisfy the shard predicate.                  |
| 0x000A | `pulse_timeout_mismatch`  | no         | yes    | Client pulse refresh does not satisfy the shard predicate.                 |
| 0x000B | `not_accepting`           | yes        | no     | No accepting index, or the front/index is draining.                        |
| 0x000C | `backpressured`           | yes        | no     | Session already has an operation in flight, or log admission backpressure. |
| 0x000D | `consensus_refused`       | no         | no     | Consensus admission refused the operation.                                 |
| 0x000E | `unknown_compensator`     | no         | no     | Create named an empty or unconfigured compensator.                         |
| 0x000F | `unknown_session`         | no         | no     | Session id is not active.                                                  |
| 0x0010 | `foreign_index`           | no         | no     | Session id belongs to another index.                                       |
| 0x0011 | `session_too_large`       | no         | no     | Stored session bytes would exceed `session_max_bytes`.                     |

Notes:

- Handshake refusals (`handshake_result` with `status = 1`) always close the TCP connection after
  the refusal frame is written, regardless of the `closes` column above.
- On a protocol violation after the handshake, the index sends one diagnostic `commit_repeat` frame
  with `session_id = 0` and the error code, then closes the connection.
- On a protocol violation during the initial greeting, the front sends `handshake_result` with
  `status = 1` and the error code, then closes the connection.
- A greeting timeout closes without a frame.

## 8. Liveness, sessions, and connection state

### 8.1 Connection ping

- The shard uses `shard_ping_timeout_s` (default 10 s) as its connection silence threshold.
- After one threshold of silence, the shard sends `ping`.
- After a second threshold without received traffic, the shard closes the connection.
- Any received bytes reset the silence clock.
- The client's `client_ping_timeout_s` must be strictly less than half the shard threshold, so the
  client can detect a silent shard and reconnect before the shard's own two-window close.

### 8.2 Session pulse

- The shard uses `shard_pulse_timeout_ms` (default 4000 ms) as the session liveness timeout.
- The client announces `client_pulse_refresh_ms`, which must be strictly less than half the shard
  timeout.
- While a session is active, the client should send `pulse` for it at its refresh interval and wait
  for `commit_pulse`.
- The idle session timer is also armed when the session is created (when the successful
  `commit_create` is sent), when a compensation is started, and is refreshed around compensation
  delivery and acknowledgements.
- When a session's timer expires, the index queues it for compensation with a `repeat` record: its
  due time is now plus `compensation_delay` and its `attempted` is `delivery_started`, so the retry
  count is bumped if a delivery attempt had already started.

### 8.3 Connection close and session fate

- `close_conn`, a TCP close, or an error close marks the connection closed and ends it. The next
  server pass queues the active sessions owned by that connection with
  `repeat{ attempted = false }` and a due time of now plus `compensation_delay`. Closing does not
  delete sessions, and a session rebound to another connection remains active.
- Sessions remain active until their owning connection is closed, their session pulse expires, or
  the client explicitly sends `close_session` or `repeat`.
- Connection loss while a compensation delivery is active fails that delivery attempt (see §6.3).

### 8.4 Reconnect and index affinity

- The client chooses which index to avoid via the handshake exclusion list. The server picks an
  accepting index and returns its `index_id`.
- Session ids are opaque to the client. Operations must be sent to the index that owns the session;
  an id owned by another index produces `foreign_index`.
- A compensator connection is associated with the name declared in the greeting (direct connection)
  or confirmed in the reverse greeting (dialed connection). Compensation deliveries are sent only on
  connections declared or confirmed for the session's compensator name.

## 9. Size limits and frame capacity

- Maximum frame including the two-byte prefix: 4096 bytes.
- Maximum body: 4094 bytes.
- Compensator names in the registry: 1 to 255 bytes.
- Error descriptions: 0 to 256 bytes.
- Default session stored-byte cap: 16384 bytes (`session_max_bytes`), counting per-chunk `uvarint`
  length prefixes.
- Maximum compensators: 1024.
- Maximum configured addresses per compensator name: 255 (the address index fits in a `u8`).

For operations carrying a payload, the maximum payload length is the largest value satisfying:

```
2 + 1 + fixed_args_len + uvarintLen(payload_len) + payload_len <= 4096
```

where `fixed_args_len` is the encoded size of all arguments except the payload bytes. Examples from
the codec tests:

- `append` and `overwrite` with a 16-byte `session_id`: 4075 payload bytes.
- `create` with a 255-byte compensator name: 3826 payload bytes.
- `compensation_delivery` head: about 4055 payload bytes at the tested metadata widths.
- `compensation_delivery` continuation: about 4071 payload bytes at the tested metadata widths.

The exact head/continuation capacity depends on the varint widths of `repeats`, `seq_id`, and other
metadata.

## 10. Server tuning defaults

These values come from `src/config.zig` defaults; deployments may override them. They are included
because several are observable through the wire protocol or affect when the server takes action.

| Setting                        | Default | Effect                                                          |
| ------------------------------ | ------- | --------------------------------------------------------------- |
| `client_handshake_timeout`     | 5 s     | Deadline for direct and reverse greetings.                      |
| `shard_ping_timeout`           | 10 s    | Connection silence threshold before `ping`, and close window.   |
| `shard_pulse_timeout`          | 4000 ms | Idle session timeout before queueing.                           |
| `compensation_delay`           | 10 s    | Delay before a queued or failed session is retried.             |
| `compensation_max_attempts`    | 0       | `0` means unlimited; otherwise closes after this many failures. |
| `compensation_max_retransmits` | 3       | Unacknowledged resend budget per delivery attempt.              |
| `compensation_ack_timeout`     | 1000 ms | Deadline for the oldest unconfirmed delivery frame.             |
| `compensator_metrics_stale`    | 30 s    | Age after which a connection's `busy` report is stale (green).  |
| `session_max_bytes`            | 16384   | Stored-byte cap of one session.                                 |
| `max_client_conns`             | 1024    | Connection pool size per index.                                 |
| `compensator_dials`            | 64      | Outstanding reverse dials per front.                            |

## 11. Implementation map

- Codec, op numbers, error codes, frame limits: `src/client_protocol.zig`.
- Encoding primitives (LE scalars, `u128`, varints, length-prefixed bytes): `src/binary.zig`.
- Direct and reverse handshakes, index selection: `src/front.zig`.
- Session gates, half-duplex rules, pulse wheel, delivery machine: `src/index.zig`.
- Connection pool, load classification, pending answers, delivery state: `src/resources.zig`.
