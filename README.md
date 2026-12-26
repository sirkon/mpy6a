# mpy6a

`mpy6a` is pronounced
["troobah"](https://translate.google.com/?sl=ru&tl=en&text=труба&op=translate).

**mpy6a is a Saga-pattern driver.**

It provides a low-latency, durable, consensus-replicated write-ahead log of intent records grouped
into sessions. A service logs what it is about to do before doing it: if the operation succeeds, the
session is closed; if it fails or its outcome is uncertain, mpy6a schedules the session for
compensation and later delivers the stored records to the service's compensator.

## Why mpy6a

Distributed workflows fail in the gap between performing an action and recording that it happened.
Distributed locks and two-phase commit (2PC) sacrifice availability, while a plain message queue
cannot reconstruct what was already attempted when a client or node crashes mid-flight.

A Saga coordinates a long-running business transaction without distributed locks or 2PC: each step
commits locally and, if a later step fails, earlier steps are undone by compensating transactions.
That model requires durable intent logging and a reliable way to trigger compensation. mpy6a acts as
that coordination engine—it persists the intent behind each step, schedules retries, and delivers
the stored session to the right compensator even when clients or shard hosts fail.

## Working with mpy6a

Every forward operation `M` in your service is paired with a compensating operation `M'`:

1. Before executing `M`, record the intent in an mpy6a session..
2. Execute `M`.
3. If `M` succeeds, call `Close` on the session to delete it without compensation.
4. If `M` fails or its outcome is unknown, call `Repeat` with a delay. Once the delay expires, mpy6a
   delivers the stored session payload to the compensator, which replays it and runs `M`.

`M'` must be idempotent. Compensation delivery is at-least-once, so a compensator may be invoked
multiple times for the same session. Retrying `M` after a partial failure must produce the same
final state as a single successful run.

## Quick start (Go SDK)

Install the Go SDK module (`github.com/sirkon/mpy6a/sdks/go`):

```sh
go get github.com/sirkon/mpy6a/sdks/go
```

The example below assumes a running mpy6a shard with a compensator named `test` registered at
`127.0.0.1:60006`. It creates a session, appends a chunk, schedules compensation in 5 seconds, and
closes the delivered session inside the compensator callback.

```go
package main

import (
	"context"
	"fmt"
	"log"
	"sync"

	mpy6a "github.com/sirkon/mpy6a/sdks/go"
)

func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}

func run() error {
	ctx := context.Background()
	mgr := mpy6a.NewClientManager()

	sc, err := mgr.Connect(ctx, mpy6a.ConnectOptions{
		CompensatorName: "test",
		OnError: func(err error) {
			log.Printf("mpy6a background error: %v", err)
		},
	}, mpy6a.Endpoint{Host: "127.0.0.1", Port: 60006}, nil)
	if err != nil {
		return fmt.Errorf("connect to mpy6a server: %w", err)
	}
	defer sc.Close(ctx)

	var wg sync.WaitGroup
	wg.Add(1)

	err = sc.SetCompensator(func(compensator string, repeats uint64, stored []byte, session mpy6a.Session) error {
		defer wg.Done()

		chunks := mpy6a.Chunks(stored)
		for chunk := range chunks.Iter() {
			fmt.Println(string(chunk))
		}
		if err := chunks.Err(); err != nil {
			return fmt.Errorf("iterate over chunks: %w", err)
		}
		if err := session.Close(ctx); err != nil {
			return fmt.Errorf("close session: %w", err)
		}
		return nil
	})
	if err != nil {
		return fmt.Errorf("set compensator for mpy6a server: %w", err)
	}

	session, err := sc.Create(ctx, "test", []byte("test"))
	if err != nil {
		return fmt.Errorf("create session: %w", err)
	}
	if err := session.Append(ctx, []byte("append")); err != nil {
		return fmt.Errorf("append to session: %w", err)
	}
	if err := session.Repeat(ctx, 5); err != nil {
		return fmt.Errorf("repeat session: %w", err)
	}

	wg.Wait()
	return nil
}
```

After the 5-second delay expires, the shard invokes the compensator callback with the stored chunks
(`test` and `append`). The callback prints them and explicitly closes the session—returning nil
alone does not close or re-queue a delivery. Calling Repeat from inside the callback schedules
another compensation attempt later.

Reverse-listener compensation (`Listen`) is also supported as an alternative delivery mode. See
`sdks/go/README.md` for details on reverse listeners, the error model, liveness settings, and the
full SDK contract.

## How it works

An mpy6a shard consists of `2N + 1` hosts connected by consensus, built on a thread-per-core engine
over Linux `io_uring` (with optional PMEM-backed WAL buffers). Each host leads a pool of replicated
logs, and every `(host, index)` pair maintains its own WAL so committed session state survives
minority host failures.

A session moves through the following lifecycle:

1. **Create**: A client connects to any host in the shard and creates a session with an initial
   payload and a target compensator name. The host assigns an index, replicates session creation
   through consensus, and returns the session ID. Active sessions are held in memory.
2. **Mutate**: The client appends chunks to the session or overwrites its accumulated payload.
   Operations within a single session are strictly sequential (half-duplex) and are acknowledged
   only after being committed through consensus.
3. **Finish or schedule**: The client either calls `Close` to delete the session immediately, or
   `Repeat(delay)` to move it into a durable, time-ordered compensation queue. This queue is part of
   the replicated state and survives restarts and failovers.
4. **Compensate**: Once the delay expires, a host pops the session from the queue, records the state
   transition through consensus, and streams the stored payload to an available compensator
   registered under that name. The compensator replays the chunks and finishes the session with
   `Close` or another `Repeat`.

mpy6a handles failures automatically without leaving sessions stranded:

- **Client disconnect**: If a client disconnects mid-session, all of its active sessions are
  automatically scheduled for delayed retry.
- **Host failure**: If a consensus host becomes unresponsive, the remaining shard nodes isolate it
  and take over its state—queued sessions are adopted into surviving hosts' compensation queues, and
  active sessions are re-queued for retry after a timeout.

## Further reading

- [`sdks/go/README.md`](sdks/go/README.md) — Go SDK: direct connections, reverse listeners,
  compensation delivery, error model, and liveness settings.
- [`docs/client-protocol.md`](docs/client-protocol.md) — client wire protocol and compensator
  contract.

Architecture and internals:

- [`docs/architecture-en.md`](docs/architecture-en.md) — English architecture overview: system
  model, sessions, thread topology, storage, snapshots, catch-up, and operations.
- [`docs/consensus.md`](docs/consensus.md) — English consensus design: records, envelopes,
  quorum decisions, apply invariants, isolation, capture chains, and transport.
- [`docs/compensation-queue.md`](docs/compensation-queue.md) (in Russian) — compensation queue
  blob format, ordering, ticker, and transfer rules.
- [`docs/architecture.md`](docs/architecture.md) (in Russian) — original Russian architecture
  draft, kept as historical reference.
- [`docs/CONSENSUS-TOPOLOGY-AND-TRANSPORT.ru.md`](docs/CONSENSUS-TOPOLOGY-AND-TRANSPORT.ru.md)
  (in Russian) — older consensus topology and transport notes.

## TODO

- **Disk-backed compensation queues:** Compensation queues are currently in-memory only. Large
  queues need to spill to disk (using a simplified LSM-like approach).
- **Shard rebalancing:** Automatic rebalancing across shards.

## Requirements

- **Zig:** 0.17
- **OS:** Linux 7.0.0+ (required for modern `io_uring` features; developed and tested exclusively on
  this version)
- **Storage (optional):** Persistent memory (CXL, NVDIMM, etc.) for hardware-level durability
  (`CLWB`/`SFENCE`); RAM-backed mode (`shmem`) is also supported when durability is provided by
  quorum replication.
