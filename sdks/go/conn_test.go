package mpy6a

import (
	"context"
	"errors"
	"fmt"
	"net"
	"sync"
	"testing"
	"time"
)

func testSessionID(v int) U128 {
	var id U128
	for i := 0; i < 8; i++ {
		id[i] = byte(v >> (8 * i))
	}
	return id
}

func newTestConnection(t *testing.T, clk Clock, pingTimeout time.Duration) (*connection, net.Conn) {
	t.Helper()
	clientEnd, serverEnd := net.Pipe()
	c := newConnection(clientEnd, clk, nil)
	c.start(pingTimeout)
	t.Cleanup(func() {
		_ = serverEnd.Close()
		c.abandon(context.Background())
	})
	return c, serverEnd
}

func TestConnectionSerializedConcurrentSends(t *testing.T) {
	clk := newManualClock()
	c, server := newTestConnection(t, clk, time.Hour)

	const count = 32
	serverFrames := make(chan decodedFrame, count)
	serverDone := make(chan error, 1)
	go func() {
		for i := 0; i < count; i++ {
			frame, err := readDecodedFrame(server)
			if err != nil {
				serverDone <- err
				return
			}
			serverFrames <- frame
		}
		serverDone <- nil
	}()

	errCh := make(chan error, count)
	var wg sync.WaitGroup
	for i := 0; i < count; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			errCh <- c.send(context.Background(), opPulse, wirePulse{SessionID: testSessionID(i + 1)})
		}(i)
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		if err != nil {
			t.Fatalf("send: %v", err)
		}
	}

	seen := make(map[U128]int, count)
	for i := 0; i < count; i++ {
		frame := waitTestChan(t, serverFrames)
		if frame.Op != opPulse {
			t.Fatalf("frame op = %v, want pulse", frame.Op)
		}
		args := frame.Args.(wirePulse)
		seen[args.SessionID]++
	}
	if len(seen) != count {
		t.Fatalf("received %d distinct session ids, want %d", len(seen), count)
	}
	for i := 0; i < count; i++ {
		id := testSessionID(i + 1)
		if seen[id] != 1 {
			t.Fatalf("session id %x seen %d times, want 1", id, seen[id])
		}
	}
	if err := waitTestChan(t, serverDone); err != nil {
		t.Fatalf("server read: %v", err)
	}
}

type blockingWriteConn struct {
	net.Conn
	once    sync.Once
	started chan struct{}
	release chan struct{}
}

func (b *blockingWriteConn) Write(p []byte) (int, error) {
	b.once.Do(func() {
		close(b.started)
		<-b.release
	})
	return b.Conn.Write(p)
}

func TestConnectionWriteFairnessControlPriority(t *testing.T) {
	clientEnd, serverEnd := net.Pipe()
	wrapped := &blockingWriteConn{
		Conn:    clientEnd,
		started: make(chan struct{}),
		release: make(chan struct{}),
	}
	clk := newManualClock()
	c := newConnection(wrapped, clk, nil)
	c.start(time.Hour)
	t.Cleanup(func() {
		_ = serverEnd.Close()
		c.abandon(context.Background())
	})

	c.sendAsync(opPulse, wirePulse{SessionID: testSessionID(1)})
	waitTestChan(t, wrapped.started)
	for i := 2; i <= 5; i++ {
		c.sendAsync(opPulse, wirePulse{SessionID: testSessionID(i)})
	}
	c.sendAsync(opCommitPing, wireEmpty{})
	close(wrapped.release)

	first := readTestFrame(t, serverEnd)
	if first.Op != opPulse || first.Args.(wirePulse).SessionID != testSessionID(1) {
		t.Fatalf("first frame = %+v, want pulse 1", first)
	}
	second := readTestFrame(t, serverEnd)
	if second.Op != opCommitPing {
		t.Fatalf("second frame op = %v, want control commit_ping before queued pulses", second.Op)
	}
	for i := 2; i <= 5; i++ {
		frame := readTestFrame(t, serverEnd)
		if frame.Op != opPulse || frame.Args.(wirePulse).SessionID != testSessionID(i) {
			t.Fatalf("frame %d = %+v, want pulse %d", i, frame, i)
		}
	}
}

func TestConnectionPendingDispatchPartialAndCoalesced(t *testing.T) {
	clk := newManualClock()
	c, server := newTestConnection(t, clk, time.Hour)
	id := testSessionID(7)

	createReq, err := c.registerPending(pendingKey{kind: pendingCreate, corr: 42})
	if err != nil {
		t.Fatalf("register create: %v", err)
	}
	pulseReq, err := c.registerPending(pendingKey{kind: pendingPulse, session: id})
	if err != nil {
		t.Fatalf("register pulse: %v", err)
	}

	// Deliver the first commit byte-by-byte to exercise stream reassembly.
	createFrame := mustEncodeTestFrame(t, opCommitCreate, wireCommitCreate{
		CorrelationID: 42,
		SessionID:     id,
	})
	for i := range createFrame {
		if err := writeAll(server, createFrame[i:i+1]); err != nil {
			t.Fatalf("write partial header: %v", err)
		}
	}
	ctx := context.Background()
	frame, err := c.awaitPending(ctx, createReq)
	if err != nil {
		t.Fatalf("await create: %v", err)
	}
	if frame.Op != opCommitCreate {
		t.Fatalf("create commit op = %v", frame.Op)
	}
	args := frame.Args.(wireCommitCreate)
	if args.CorrelationID != 42 || args.SessionID != id || args.Err != nil {
		t.Fatalf("create commit args = %+v", args)
	}

	// Coalesce the next commit and a server ping in one write.
	pulseFrame := mustEncodeTestFrame(t, opCommitPulse, wireCommitSession{SessionID: id})
	pingFrame := mustEncodeTestFrame(t, opPing, wireEmpty{})
	coalesced := append(append([]byte{}, pulseFrame...), pingFrame...)
	if err := writeAll(server, coalesced); err != nil {
		t.Fatalf("write coalesced frames: %v", err)
	}
	frame, err = c.awaitPending(ctx, pulseReq)
	if err != nil {
		t.Fatalf("await pulse: %v", err)
	}
	if frame.Op != opCommitPulse {
		t.Fatalf("pulse commit op = %v", frame.Op)
	}
	if got := frame.Args.(wireCommitSession).SessionID; got != id {
		t.Fatalf("pulse commit session = %x, want %x", got, id)
	}
	reply := readTestFrame(t, server)
	if reply.Op != opCommitPing {
		t.Fatalf("ping reply op = %v, want commit_ping", reply.Op)
	}
}

func TestConnectionErrorFanOut(t *testing.T) {
	clk := newManualClock()
	c, server := newTestConnection(t, clk, time.Hour)
	id := testSessionID(9)

	reqs := []*pendingRequest{}
	keys := []pendingKey{
		{kind: pendingCreate, corr: 1},
		{kind: pendingPulse, session: id},
		{kind: pendingAppend, session: id},
	}
	for _, key := range keys {
		req, err := c.registerPending(key)
		if err != nil {
			t.Fatalf("registerPending: %v", err)
		}
		reqs = append(reqs, req)
	}
	watchedCh := make(chan error, 1)
	c.onTerminal(func(err error) {
		watchedCh <- err
	})

	_ = server.Close()

	var firstErr error
	for i, req := range reqs {
		_, err := c.awaitPending(context.Background(), req)
		if err == nil {
			t.Fatalf("pending %d returned nil error on connection failure", i)
		}
		var transport *TransportError
		if !errors.As(err, &transport) {
			t.Fatalf("pending %d error = %T (%v), want *TransportError", i, err, err)
		}
		if i == 0 {
			firstErr = err
		} else if err != firstErr {
			t.Fatalf("pending %d got a different terminal error", i)
		}
	}
	term := c.Err()
	if term == nil {
		t.Fatal("Err() returned nil after connection loss")
	}
	if term != firstErr {
		t.Fatalf("Err() = %v is not the fanned-out pending error %v", term, firstErr)
	}
	watched := waitTestChan(t, watchedCh)
	if watched != term {
		t.Fatalf("terminal watcher got %v, want %v", watched, term)
	}
	if err := c.send(context.Background(), opPing, wireEmpty{}); err != term {
		t.Fatalf("send after failure = %v, want same terminal error %v", err, term)
	}
}

func TestConnectionCloseReturnsClosedSentinel(t *testing.T) {
	clk := newManualClock()
	c, server := newTestConnection(t, clk, time.Hour)
	serverDone := make(chan error, 1)
	go func() {
		frame, err := readDecodedFrame(server)
		if err != nil {
			serverDone <- err
			return
		}
		if frame.Op != opCloseConn {
			serverDone <- fmt.Errorf("op = %v, want close_conn", frame.Op)
			return
		}
		serverDone <- nil
	}()
	c.abandon(context.Background())
	if err := waitTestChan(t, serverDone); err != nil {
		t.Fatalf("server: %v", err)
	}
	err := c.Err()
	if !errors.Is(err, errClosed) {
		t.Fatalf("Err() = %v, want closed sentinel", err)
	}
}

func TestSessionCreatorErrFansOutConnectionLoss(t *testing.T) {
	clientEnd, serverEnd := net.Pipe()
	clk := newManualClock()
	var calls int
	m := &clientManager{dial: func(ctx context.Context, network, address string) (net.Conn, error) {
		calls++
		return clientEnd, nil
	}}
	serverDone := make(chan error, 1)
	go func() {
		defer serverEnd.Close()
		if _, err := readDecodedFrame(serverEnd); err != nil {
			serverDone <- err
			return
		}
		reply := mustEncodeTestFrame(t, opHandshakeResult, wireHandshakeResult{
			IndexID:             3,
			NumIndexes:          4,
			ShardPingTimeoutS:   9,
			ShardPulseTimeoutMs: 2001,
		})
		serverDone <- writeAll(serverEnd, reply)
	}()
	opts := validConnectOptions()
	opts.Runtime.Clock = clk
	creator, err := m.Connect(context.Background(), opts, validEndpoint(), nil)
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}
	if err := waitTestChan(t, serverDone); err != nil {
		t.Fatalf("server: %v", err)
	}

	var term error
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if term = creator.Err(); term != nil {
			break
		}
		time.Sleep(time.Millisecond)
	}
	if term == nil {
		t.Fatal("creator.Err() stayed nil after shard closed the connection")
	}
	var transport *TransportError
	if !errors.As(term, &transport) {
		t.Fatalf("creator.Err() = %T (%v), want *TransportError", term, term)
	}
	if again := creator.Err(); again != term {
		t.Fatalf("creator.Err() changed from %v to %v", term, again)
	}
	if calls != 1 {
		t.Fatalf("dial calls = %d, want 1", calls)
	}
}
