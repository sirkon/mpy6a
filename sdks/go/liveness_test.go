package mpy6a

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"
)

type manualClock struct {
	mu     sync.Mutex
	now    time.Time
	timers []*manualTimer
	resets int
}

func newManualClock() *manualClock {
	return &manualClock{now: time.Unix(1000000, 0)}
}

func (c *manualClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *manualClock) NewTimer(d time.Duration) Timer {
	c.mu.Lock()
	defer c.mu.Unlock()
	t := &manualTimer{
		clock:    c,
		ch:       make(chan time.Time, 1),
		deadline: c.now.Add(d),
		active:   true,
	}
	c.timers = append(c.timers, t)
	if d <= 0 {
		t.active = false
		t.ch <- c.now
	}
	return t
}

func (c *manualClock) NewTicker(d time.Duration) Ticker {
	return &manualTicker{ch: make(chan time.Time)}
}

func (c *manualClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
	now := c.now
	for _, t := range c.timers {
		if t.active && !t.deadline.After(now) {
			t.active = false
			select {
			case t.ch <- now:
			default:
			}
		}
	}
}

func (c *manualClock) activeTimers() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	n := 0
	for _, t := range c.timers {
		if t.active {
			n++
		}
	}
	return n
}

func (c *manualClock) waitActive(t *testing.T, want int) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if c.activeTimers() >= want {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %d active manual timers (have %d)", want, c.activeTimers())
		}
		time.Sleep(time.Millisecond)
	}
}

func (c *manualClock) resetCount() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.resets
}

func (c *manualClock) waitResets(t *testing.T, want int) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if c.resetCount() >= want {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %d timer resets (have %d)", want, c.resetCount())
		}
		time.Sleep(time.Millisecond)
	}
}

type manualTimer struct {
	clock    *manualClock
	ch       chan time.Time
	deadline time.Time
	active   bool
}

func (t *manualTimer) C() <-chan time.Time {
	return t.ch
}

func (t *manualTimer) Stop() bool {
	c := t.clock
	c.mu.Lock()
	defer c.mu.Unlock()
	was := t.active
	t.active = false
	return was
}

func (t *manualTimer) Reset(d time.Duration) bool {
	c := t.clock
	c.mu.Lock()
	defer c.mu.Unlock()
	was := t.active
	select {
	case <-t.ch:
	default:
	}
	t.deadline = c.now.Add(d)
	t.active = true
	c.resets++
	if d <= 0 {
		t.active = false
		select {
		case t.ch <- c.now:
		default:
		}
	}
	return was
}

type manualTicker struct {
	ch chan time.Time
}

func (t *manualTicker) C() <-chan time.Time {
	return t.ch
}

func (t *manualTicker) Stop() {}

type frameRead struct {
	frame decodedFrame
	err   error
}

func readFrameAsync(r interface {
	Read([]byte) (int, error)
}) <-chan frameRead {
	ch := make(chan frameRead, 1)
	go func() {
		frame, err := readDecodedFrame(r)
		ch <- frameRead{frame: frame, err: err}
	}()
	return ch
}

func TestLivenessPingAfterSilenceAndDeadShardTimeout(t *testing.T) {
	clk := newManualClock()
	timeout := 2 * time.Second
	c, server := newTestConnection(t, clk, timeout)
	clk.waitActive(t, 1)

	pending, err := c.registerPending(pendingKey{kind: pendingPulse, session: testSessionID(1)})
	if err != nil {
		t.Fatalf("registerPending: %v", err)
	}

	clk.Advance(timeout)
	pingRead := waitTestChan(t, readFrameAsync(server))
	if pingRead.err != nil {
		t.Fatalf("reading client ping: %v", pingRead.err)
	}
	if pingRead.frame.Op != opPing {
		t.Fatalf("client frame op = %v, want ping", pingRead.frame.Op)
	}
	if err := c.Err(); err != nil {
		t.Fatalf("connection failed after first silence window: %v", err)
	}

	clk.Advance(timeout)
	_, pendingErr := c.awaitPending(context.Background(), pending)
	if pendingErr == nil {
		t.Fatal("pending request was not failed by liveness timeout")
	}
	var timeoutErr *TimeoutError
	if !errors.As(pendingErr, &timeoutErr) {
		t.Fatalf("pending error = %T (%v), want *TimeoutError", pendingErr, pendingErr)
	}
	term := c.Err()
	if term == nil {
		t.Fatal("Err() returned nil after liveness timeout")
	}
	if !errors.As(term, &timeoutErr) {
		t.Fatalf("Err() = %T (%v), want *TimeoutError", term, term)
	}
	if pendingErr != term {
		t.Fatalf("pending error %v != terminal error %v", pendingErr, term)
	}
	// The peer sees the connection close.
	eofRead := waitTestChan(t, readFrameAsync(server))
	if eofRead.err == nil {
		t.Fatal("server read succeeded after client timeout close")
	}
}

func TestLivenessInboundResetsSilenceAndAnswersPing(t *testing.T) {
	clk := newManualClock()
	timeout := 2 * time.Second
	c, server := newTestConnection(t, clk, timeout)
	clk.waitActive(t, 1)

	// Silence window 1: client sends ping.
	clk.Advance(timeout)
	read := waitTestChan(t, readFrameAsync(server))
	if read.err != nil {
		t.Fatalf("reading first client ping: %v", read.err)
	}
	if read.frame.Op != opPing {
		t.Fatalf("first client frame = %v, want ping", read.frame.Op)
	}

	// Server ping is answered with commit_ping and resets inbound silence.
	if err := writeAll(server, mustEncodeTestFrame(t, opPing, wireEmpty{})); err != nil {
		t.Fatalf("write server ping: %v", err)
	}
	reply := waitTestChan(t, readFrameAsync(server))
	if reply.err != nil {
		t.Fatalf("reading commit_ping: %v", reply.err)
	}
	if reply.frame.Op != opCommitPing {
		t.Fatalf("reply op = %v, want commit_ping", reply.frame.Op)
	}
	// One reset from sending our ping, one from inbound activity.
	clk.waitResets(t, 2)

	// The inbound frame cleared the outstanding ping, so after another full
	// silence window the client sends a fresh ping instead of failing.
	clk.Advance(timeout)
	read = waitTestChan(t, readFrameAsync(server))
	if read.err != nil {
		t.Fatalf("reading second client ping (connection may have failed early): %v", read.err)
	}
	if read.frame.Op != opPing {
		t.Fatalf("second client frame = %v, want ping", read.frame.Op)
	}
	if err := c.Err(); err != nil {
		t.Fatalf("connection failed after inbound reset: %v", err)
	}

	// A second full silence window without inbound bytes now fails.
	clk.Advance(timeout)
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if err := c.Err(); err != nil {
			var timeoutErr *TimeoutError
			if !errors.As(err, &timeoutErr) {
				t.Fatalf("Err() = %T (%v), want *TimeoutError", err, err)
			}
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("connection did not fail after two silence windows")
}
