package mpy6a

import (
	"context"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"sync/atomic"
	"testing"
	"time"
)

func validConnectOptions() ConnectOptions {
	return ConnectOptions{
		CompensatorName: "comp-A",
		Compensator:     func(string, uint64, []byte, Session) error { return nil },
		Runtime:         RuntimeConfig{ClientPingTimeoutS: 3, ClientPulseRefreshMs: 500},
	}
}

func validEndpoint() Endpoint {
	return Endpoint{Host: "127.0.0.1", Port: 12345}
}

func singlePipeDialer(client net.Conn, calls *atomic.Int32) dialFunc {
	return func(ctx context.Context, network, address string) (net.Conn, error) {
		calls.Add(1)
		return client, nil
	}
}

func mustEncodeTestFrame(t *testing.T, op wireOp, args wireArgs) []byte {
	t.Helper()
	frame, err := encodeFrame(op, args)
	if err != nil {
		t.Fatalf("encodeFrame(%v): %v", op, err)
	}
	return frame
}

func readTestFrame(t *testing.T, r io.Reader) decodedFrame {
	t.Helper()
	frame, err := readDecodedFrame(r)
	if err != nil {
		t.Fatalf("readDecodedFrame: %v", err)
	}
	return frame
}

func waitTestChan[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case v := <-ch:
		return v
	case <-time.After(3 * time.Second):
		var zero T
		t.Fatal("timed out waiting for test channel")
		return zero
	}
}

func TestConnectValidation(t *testing.T) {
	cases := []struct {
		name string
		opts ConnectOptions
		ep   Endpoint
		omit []uint32
	}{
		{
			name: "empty host",
			opts: validConnectOptions(),
			ep:   Endpoint{Host: "", Port: 1234},
		},
		{
			name: "zero port",
			opts: validConnectOptions(),
			ep:   Endpoint{Host: "127.0.0.1", Port: 0},
		},
		{
			name: "compensator name without handler",
			opts: ConnectOptions{CompensatorName: "comp-A"},
			ep:   validEndpoint(),
		},
		{
			name: "compensator name too long",
			opts: ConnectOptions{
				CompensatorName: string(make([]byte, 256)),
				Compensator:     func(string, uint64, []byte, Session) error { return nil },
			},
			ep: validEndpoint(),
		},
		{
			name: "omit index out of u16 range",
			opts: validConnectOptions(),
			ep:   validEndpoint(),
			omit: []uint32{1, 70000},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var calls atomic.Int32
			m := &clientManager{dial: func(ctx context.Context, network, address string) (net.Conn, error) {
				calls.Add(1)
				return nil, errors.New("dial should not be called")
			}}
			creator, err := m.Connect(context.Background(), tc.opts, tc.ep, tc.omit)
			if err == nil {
				t.Fatal("Connect returned nil error")
			}
			if creator != nil {
				t.Fatal("Connect returned a creator")
			}
			var local *LocalError
			if !errors.As(err, &local) {
				t.Fatalf("error = %T (%v), want *LocalError", err, err)
			}
			if calls.Load() != 0 {
				t.Fatalf("dial called %d times, want 0", calls.Load())
			}
		})
	}
}

func TestValidateRuntimeConfig(t *testing.T) {
	for _, rc := range []RuntimeConfig{
		{},
		{ClientPingTimeoutS: 1, ClientPulseRefreshMs: 1},
		{ClientPingTimeoutS: 65535, ClientPulseRefreshMs: 65535},
	} {
		if err := validateRuntimeConfig(rc); err != nil {
			t.Fatalf("validateRuntimeConfig(%+v): %v", rc, err)
		}
	}
}

func TestConnectHandshakeSuccess(t *testing.T) {
	clientEnd, serverEnd := net.Pipe()
	clk := newManualClock()
	var calls atomic.Int32
	m := &clientManager{dial: singlePipeDialer(clientEnd, &calls)}

	handshakeCh := make(chan wireHandshake, 1)
	closeConnCh := make(chan struct{}, 1)
	serverDone := make(chan error, 1)
	go func() {
		defer serverEnd.Close()
		frame, err := readDecodedFrame(serverEnd)
		if err != nil {
			serverDone <- err
			return
		}
		if frame.Op != opHandshake {
			serverDone <- fmt.Errorf("first op = %v, want handshake", frame.Op)
			return
		}
		handshakeCh <- frame.Args.(wireHandshake)
		reply := mustEncodeTestFrame(t, opHandshakeResult, wireHandshakeResult{
			IndexID:             2,
			NumIndexes:          5,
			ShardPingTimeoutS:   7,
			ShardPulseTimeoutMs: 1001,
		})
		if err := writeAll(serverEnd, reply); err != nil {
			serverDone <- err
			return
		}
		for {
			frame, err := readDecodedFrame(serverEnd)
			if err != nil {
				serverDone <- err
				return
			}
			if frame.Op == opCloseConn {
				closeConnCh <- struct{}{}
				serverDone <- nil
				return
			}
			serverDone <- fmt.Errorf("unexpected op %v", frame.Op)
			return
		}
	}()

	opts := validConnectOptions()
	opts.Runtime.Clock = clk
	creator, err := m.Connect(context.Background(), opts, validEndpoint(), []uint32{1, 4})
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}
	hs := waitTestChan(t, handshakeCh)
	if hs.Version != 1 {
		t.Fatalf("handshake version = %d, want 1", hs.Version)
	}
	if len(hs.Excluded) != 2 || hs.Excluded[0] != 1 || hs.Excluded[1] != 4 {
		t.Fatalf("excluded = %v, want [1 4]", hs.Excluded)
	}
	if hs.Compensator != "comp-A" {
		t.Fatalf("compensator = %q, want comp-A", hs.Compensator)
	}
	if hs.ClientPingTimeoutS != 3 || hs.ClientPulseRefreshMs != 500 {
		t.Fatalf("timeouts = (%d, %d), want (3, 500)", hs.ClientPingTimeoutS, hs.ClientPulseRefreshMs)
	}
	if calls.Load() != 1 {
		t.Fatalf("dial calls = %d, want 1", calls.Load())
	}
	if creator.Index() != 2 {
		t.Fatalf("Index() = %d, want 2", creator.Index())
	}
	if err := creator.Err(); err != nil {
		t.Fatalf("Err() = %v, want nil", err)
	}
	sc, ok := creator.(*sessionCreator)
	if !ok {
		t.Fatalf("creator type = %T", creator)
	}
	if sc.numIndexes != 5 || sc.shardPingTimeoutS != 7 || sc.shardPulseTimeoutMs != 1001 {
		t.Fatalf("creator metadata = %+v", sc)
	}

	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("Close: %v", err)
	}
	waitTestChan(t, closeConnCh)
	if err := waitTestChan(t, serverDone); err != nil {
		t.Fatalf("server: %v", err)
	}
	err = creator.Err()
	if err == nil {
		t.Fatal("Err() after Close returned nil")
	}
	var local *LocalError
	if !errors.As(err, &local) {
		t.Fatalf("Err() after Close = %T (%v), want *LocalError", err, err)
	}
	if !errors.Is(err, errClosed) {
		t.Fatalf("Err() after Close = %v, want closed sentinel", err)
	}
	if creator.Index() != 2 {
		t.Fatalf("Index() after Close = %d, want 2", creator.Index())
	}
}

func TestConnectHandshakeRefusal(t *testing.T) {
	cases := []struct {
		name       string
		wireErr    wireCommitError
		wantCode   uint16
		repeatable bool
		closes     bool
	}{
		{
			name:       "no index available",
			wireErr:    wireCommitError{Code: codeNoIndexAvailable, Description: "no_index_available"},
			wantCode:   codeNoIndexAvailable,
			repeatable: true,
			closes:     false,
		},
		{
			name:       "unknown code preserved",
			wireErr:    wireCommitError{Code: 0x7777, Description: "mystery"},
			wantCode:   0x7777,
			repeatable: false,
			closes:     false,
		},
		{
			name:       "closing refusal",
			wireErr:    wireCommitError{Code: codeVersionMismatch, Description: "version_mismatch"},
			wantCode:   codeVersionMismatch,
			repeatable: false,
			closes:     true,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			clientEnd, serverEnd := net.Pipe()
			var calls atomic.Int32
			m := &clientManager{dial: singlePipeDialer(clientEnd, &calls)}
			serverDone := make(chan error, 1)
			go func() {
				defer serverEnd.Close()
				if _, err := readDecodedFrame(serverEnd); err != nil {
					serverDone <- err
					return
				}
				werr := tc.wireErr
				reply := mustEncodeTestFrame(t, opHandshakeResult, wireHandshakeResult{Err: &werr})
				if err := writeAll(serverEnd, reply); err != nil {
					serverDone <- err
					return
				}
				serverDone <- nil
			}()
			creator, err := m.Connect(context.Background(), validConnectOptions(), validEndpoint(), nil)
			if creator != nil {
				t.Fatal("Connect returned a creator on refusal")
			}
			var proto *ProtocolError
			if !errors.As(err, &proto) {
				t.Fatalf("error = %T (%v), want *ProtocolError", err, err)
			}
			if proto.Code != tc.wantCode || proto.Description != tc.wireErr.Description ||
				proto.Repeatable != tc.repeatable || proto.Closes != tc.closes {
				t.Fatalf("protocol error = %+v", proto)
			}
			if calls.Load() != 1 {
				t.Fatalf("dial calls = %d, want 1 (no retry)", calls.Load())
			}
			if err := waitTestChan(t, serverDone); err != nil {
				t.Fatalf("server: %v", err)
			}
		})
	}
}

func TestConnectStrictPredicateMismatch(t *testing.T) {
	cases := []struct {
		name       string
		pingS      uint16
		pulseMs    uint16
		shardPing  uint64
		shardPulse uint64
		wantCode   uint16
	}{
		{
			name:       "ping equality is not strict",
			pingS:      4,
			pulseMs:    1000,
			shardPing:  8,
			shardPulse: 2001,
			wantCode:   codePingTimeoutMismatch,
		},
		{
			name:       "ping below twice client",
			pingS:      4,
			pulseMs:    1000,
			shardPing:  7,
			shardPulse: 2001,
			wantCode:   codePingTimeoutMismatch,
		},
		{
			name:       "pulse equality is not strict",
			pingS:      4,
			pulseMs:    1000,
			shardPing:  9,
			shardPulse: 2000,
			wantCode:   codePulseTimeoutMismatch,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			clientEnd, serverEnd := net.Pipe()
			var calls atomic.Int32
			m := &clientManager{dial: singlePipeDialer(clientEnd, &calls)}
			serverDone := make(chan error, 1)
			go func() {
				defer serverEnd.Close()
				if _, err := readDecodedFrame(serverEnd); err != nil {
					serverDone <- err
					return
				}
				reply := mustEncodeTestFrame(t, opHandshakeResult, wireHandshakeResult{
					IndexID:             0,
					NumIndexes:          1,
					ShardPingTimeoutS:   tc.shardPing,
					ShardPulseTimeoutMs: tc.shardPulse,
				})
				serverDone <- writeAll(serverEnd, reply)
			}()
			opts := ConnectOptions{Runtime: RuntimeConfig{ClientPingTimeoutS: tc.pingS, ClientPulseRefreshMs: tc.pulseMs}}
			creator, err := m.Connect(context.Background(), opts, validEndpoint(), nil)
			if creator != nil {
				t.Fatal("Connect returned a creator on predicate mismatch")
			}
			var codec *CodecError
			if !errors.As(err, &codec) {
				t.Fatalf("error = %T (%v), want *CodecError", err, err)
			}
			if codec.Code != tc.wantCode {
				t.Fatalf("codec code = 0x%04x, want 0x%04x", codec.Code, tc.wantCode)
			}
			if calls.Load() != 1 {
				t.Fatalf("dial calls = %d, want 1", calls.Load())
			}
			if err := waitTestChan(t, serverDone); err != nil {
				t.Fatalf("server: %v", err)
			}
		})
	}
}

func TestStrictTimeoutPredicateOverflowSafe(t *testing.T) {
	if !strictTimeoutOK(65535, math.MaxUint64) {
		t.Fatal("2*65535 < MaxUint64 should hold")
	}
	if strictTimeoutOK(65535, 2*65535) {
		t.Fatal("strict predicate must reject equality")
	}
	if !strictTimeoutOK(65535, 2*65535+1) {
		t.Fatal("strict predicate should accept one above 2*client")
	}
	if strictTimeoutOK(0, math.MaxUint64) {
		t.Fatal("zero client timeout must fail")
	}
	if strictTimeoutOK(math.MaxUint16+1, math.MaxUint64) {
		t.Fatal("client timeout above 65535 must fail")
	}
}

func TestConnectPreCanceled(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	var calls atomic.Int32
	m := &clientManager{dial: func(ctx context.Context, network, address string) (net.Conn, error) {
		calls.Add(1)
		return nil, errors.New("dial should not be called")
	}}
	creator, err := m.Connect(ctx, validConnectOptions(), validEndpoint(), nil)
	if creator != nil {
		t.Fatal("Connect returned creator")
	}
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("error = %v, want context.Canceled", err)
	}
	if calls.Load() != 0 {
		t.Fatalf("dial calls = %d, want 0", calls.Load())
	}
}

func TestConnectCancellationDuringHandshake(t *testing.T) {
	clientEnd, serverEnd := net.Pipe()
	var calls atomic.Int32
	m := &clientManager{dial: singlePipeDialer(clientEnd, &calls)}
	ctx, cancel := context.WithCancel(context.Background())
	handshakeRead := make(chan struct{})
	serverDone := make(chan struct{})
	go func() {
		defer close(serverDone)
		defer serverEnd.Close()
		if _, err := readDecodedFrame(serverEnd); err != nil {
			return
		}
		close(handshakeRead)
		_, _ = io.Copy(io.Discard, serverEnd)
	}()

	type result struct {
		creator SessionCreator
		err     error
	}
	resultCh := make(chan result, 1)
	go func() {
		creator, err := m.Connect(ctx, validConnectOptions(), validEndpoint(), nil)
		resultCh <- result{creator: creator, err: err}
	}()

	waitTestChan(t, handshakeRead)
	cancel()
	res := waitTestChan(t, resultCh)
	if res.creator != nil {
		t.Fatal("Connect returned creator after cancellation")
	}
	if !errors.Is(res.err, context.Canceled) {
		t.Fatalf("error = %v, want context.Canceled", res.err)
	}
	waitTestChan(t, serverDone)
}

func TestConnectCancellationDuringDial(t *testing.T) {
	started := make(chan struct{})
	m := &clientManager{dial: func(ctx context.Context, network, address string) (net.Conn, error) {
		close(started)
		<-ctx.Done()
		return nil, ctx.Err()
	}}
	ctx, cancel := context.WithCancel(context.Background())
	type result struct {
		creator SessionCreator
		err     error
	}
	resultCh := make(chan result, 1)
	go func() {
		creator, err := m.Connect(ctx, validConnectOptions(), validEndpoint(), nil)
		resultCh <- result{creator: creator, err: err}
	}()
	waitTestChan(t, started)
	cancel()
	res := waitTestChan(t, resultCh)
	if res.creator != nil {
		t.Fatal("Connect returned creator after dial cancellation")
	}
	if !errors.Is(res.err, context.Canceled) {
		t.Fatalf("error = %v, want context.Canceled", res.err)
	}
}

func TestHandshakeDeadlineFiveSeconds(t *testing.T) {
	clientEnd, serverEnd := net.Pipe()
	clk := newManualClock()
	var calls atomic.Int32
	m := &clientManager{dial: singlePipeDialer(clientEnd, &calls)}
	handshakeRead := make(chan struct{})
	serverDone := make(chan struct{})
	go func() {
		defer close(serverDone)
		defer serverEnd.Close()
		if _, err := readDecodedFrame(serverEnd); err != nil {
			return
		}
		close(handshakeRead)
		_, _ = io.Copy(io.Discard, serverEnd)
	}()

	type result struct {
		creator SessionCreator
		err     error
	}
	resultCh := make(chan result, 1)
	opts := validConnectOptions()
	opts.Runtime.Clock = clk
	go func() {
		creator, err := m.Connect(context.Background(), opts, validEndpoint(), nil)
		resultCh <- result{creator: creator, err: err}
	}()

	waitTestChan(t, handshakeRead)
	clk.Advance(4999 * time.Millisecond)
	select {
	case res := <-resultCh:
		t.Fatalf("Connect returned before deadline: creator=%v err=%v", res.creator, res.err)
	default:
	}
	clk.Advance(time.Millisecond)
	res := waitTestChan(t, resultCh)
	if res.creator != nil {
		t.Fatal("Connect returned creator after deadline")
	}
	var timeout *TimeoutError
	if !errors.As(res.err, &timeout) {
		t.Fatalf("error = %T (%v), want *TimeoutError", res.err, res.err)
	}
	if calls.Load() != 1 {
		t.Fatalf("dial calls = %d, want 1", calls.Load())
	}
	waitTestChan(t, serverDone)
}

func TestConnectPartialHandshakeRead(t *testing.T) {
	clientEnd, serverEnd := net.Pipe()
	clk := newManualClock()
	var calls atomic.Int32
	m := &clientManager{dial: singlePipeDialer(clientEnd, &calls)}
	serverDone := make(chan error, 1)
	closeConnCh := make(chan struct{}, 1)
	go func() {
		defer serverEnd.Close()
		if _, err := readDecodedFrame(serverEnd); err != nil {
			serverDone <- err
			return
		}
		reply := mustEncodeTestFrame(t, opHandshakeResult, wireHandshakeResult{
			IndexID:             1,
			NumIndexes:          2,
			ShardPingTimeoutS:   9,
			ShardPulseTimeoutMs: 2001,
		})
		for i := range reply {
			if err := writeAll(serverEnd, reply[i:i+1]); err != nil {
				serverDone <- err
				return
			}
		}
		for {
			frame, err := readDecodedFrame(serverEnd)
			if err != nil {
				serverDone <- err
				return
			}
			if frame.Op == opCloseConn {
				closeConnCh <- struct{}{}
				serverDone <- nil
				return
			}
			serverDone <- fmt.Errorf("unexpected op %v", frame.Op)
			return
		}
	}()
	opts := validConnectOptions()
	opts.Runtime.Clock = clk
	creator, err := m.Connect(context.Background(), opts, validEndpoint(), nil)
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}
	if creator.Index() != 1 {
		t.Fatalf("Index() = %d, want 1", creator.Index())
	}
	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("Close: %v", err)
	}
	waitTestChan(t, closeConnCh)
	if err := waitTestChan(t, serverDone); err != nil {
		t.Fatalf("server: %v", err)
	}
}

func TestConnectCoalescedHandshakeAndPing(t *testing.T) {
	clientEnd, serverEnd := net.Pipe()
	clk := newManualClock()
	var calls atomic.Int32
	m := &clientManager{dial: singlePipeDialer(clientEnd, &calls)}
	serverDone := make(chan error, 1)
	closeConnCh := make(chan struct{}, 1)
	pingSeen := make(chan struct{})
	go func() {
		defer serverEnd.Close()
		if _, err := readDecodedFrame(serverEnd); err != nil {
			serverDone <- err
			return
		}
		reply := mustEncodeTestFrame(t, opHandshakeResult, wireHandshakeResult{
			IndexID:             0,
			NumIndexes:          1,
			ShardPingTimeoutS:   9,
			ShardPulseTimeoutMs: 2001,
		})
		ping := mustEncodeTestFrame(t, opPing, wireEmpty{})
		if err := writeAll(serverEnd, append(reply, ping...)); err != nil {
			serverDone <- err
			return
		}
		frame, err := readDecodedFrame(serverEnd)
		if err != nil {
			serverDone <- err
			return
		}
		if frame.Op != opCommitPing {
			serverDone <- fmt.Errorf("reply op = %v, want commit_ping", frame.Op)
			return
		}
		close(pingSeen)
		for {
			frame, err := readDecodedFrame(serverEnd)
			if err != nil {
				serverDone <- err
				return
			}
			if frame.Op == opCloseConn {
				closeConnCh <- struct{}{}
				serverDone <- nil
				return
			}
			serverDone <- fmt.Errorf("unexpected op %v", frame.Op)
			return
		}
	}()
	opts := validConnectOptions()
	opts.Runtime.Clock = clk
	creator, err := m.Connect(context.Background(), opts, validEndpoint(), nil)
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}
	waitTestChan(t, pingSeen)
	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("Close: %v", err)
	}
	waitTestChan(t, closeConnCh)
	if err := waitTestChan(t, serverDone); err != nil {
		t.Fatalf("server: %v", err)
	}
}
