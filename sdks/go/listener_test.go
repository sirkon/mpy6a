package mpy6a

import (
	"context"
	"encoding/binary"
	"errors"
	"math"
	"net"
	"strconv"
	"testing"
	"time"
)

func testHandler(ch chan<- deliveredResult) Compensator {
	if ch == nil {
		return func(string, uint64, []byte, Session) error { return nil }
	}
	return func(comp string, repeats uint64, stored []byte, sess Session) error {
		ch <- deliveredResult{
			compensator: comp,
			repeats:     repeats,
			stored:      append([]byte(nil), stored...),
			session:     sess,
		}
		return nil
	}
}

func listenForTest(t *testing.T, opts ListenOptions, handler Compensator, clk Clock) *listener {
	t.Helper()
	if clk == nil {
		clk = newManualClock()
	}
	if opts.Runtime.Clock == nil {
		opts.Runtime.Clock = clk
	}
	if opts.Compensator == nil {
		opts.Compensator = handler
	}
	if len(opts.Compensators) == 0 {
		opts.Compensators = []string{"compA", "compB"}
	}
	m := &clientManager{}
	l, err := m.Listen(context.Background(), opts, Endpoint{Host: "127.0.0.1", Port: 0})
	if err != nil {
		t.Fatalf("Listen: %v", err)
	}
	t.Cleanup(func() {
		_ = l.Close(context.Background())
	})
	return l.(*listener)
}

func dialListener(t *testing.T, ep Endpoint) net.Conn {
	t.Helper()
	nc, err := net.DialTimeout("tcp", net.JoinHostPort(ep.Host, strconv.Itoa(int(ep.Port))), 2*time.Second)
	if err != nil {
		t.Fatalf("dial listener %v: %v", ep, err)
	}
	t.Cleanup(func() { _ = nc.Close() })
	return nc
}

func sendReverseGreeting(t *testing.T, nc net.Conn, req wireHandshakeReverse) wireHandshakeReverseResult {
	t.Helper()
	if err := nc.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatalf("SetDeadline: %v", err)
	}
	if err := writeAll(nc, mustEncodeTestFrame(t, opHandshakeReverse, req)); err != nil {
		t.Fatalf("write handshake_reverse: %v", err)
	}
	frame, err := readDecodedFrame(nc)
	if err != nil {
		t.Fatalf("read handshake_reverse_result: %v", err)
	}
	if frame.Op != opHandshakeReverseResult {
		t.Fatalf("reply op = %v, want handshake_reverse_result", frame.Op)
	}
	res, ok := frame.Args.(wireHandshakeReverseResult)
	if !ok {
		t.Fatalf("reply args type = %T", frame.Args)
	}
	if err := nc.SetDeadline(time.Time{}); err != nil {
		t.Fatalf("clear deadline: %v", err)
	}
	return res
}

func validReverseRequest(name string) wireHandshakeReverse {
	return wireHandshakeReverse{
		Version:             protocolVersion,
		Compensator:         name,
		IndexID:             1,
		NumIndexes:          2,
		ShardPingTimeoutS:   9,
		ShardPulseTimeoutMs: 2001,
	}
}

func TestListenerBindAddressAndReverseDelivery(t *testing.T) {
	results := make(chan deliveredResult, 1)
	l := listenForTest(t, ListenOptions{Compensators: []string{"compA", "compB"}}, testHandler(results), nil)
	addr := l.Addr()
	if addr.Host != "127.0.0.1" || addr.Port == 0 {
		t.Fatalf("Addr() = %+v, want 127.0.0.1 with assigned port", addr)
	}

	nc := dialListener(t, addr)
	res := sendReverseGreeting(t, nc, validReverseRequest("compA"))
	if res.Err != nil {
		t.Fatalf("reverse handshake refused: %+v", res.Err)
	}
	if res.Compensator != "compA" || res.ClientPingTimeoutS != 4 || res.ClientPulseRefreshMs != 1000 {
		t.Fatalf("reverse result = %+v", res)
	}

	id, orig := testSessionID(901), testSessionID(1901)
	stored := chunkEncode([]byte("hello"))
	if err := writeAll(nc, mustEncodeTestFrame(t, opCompensationDelivery, deliveryHead(id, orig, 3, true, stored))); err != nil {
		t.Fatalf("write delivery: %v", err)
	}
	expectDeliveryAck(t, nc, id, 0)

	got := waitTestChan(t, results)
	if got.compensator != "compA" || got.repeats != 3 || string(got.stored) != string(stored) {
		t.Fatalf("delivery = %+v stored=%x", got, got.stored)
	}
	if got.session.OriginalID() != orig || got.session.Repeats() != 3 {
		t.Fatalf("delivered session metadata = (%x, %d)", got.session.OriginalID(), got.session.Repeats())
	}
}

func TestListenerReverseHandshakeRefusals(t *testing.T) {
	results := make(chan deliveredResult, 1)
	l := listenForTest(t, ListenOptions{Compensators: []string{"compA"}}, testHandler(results), nil)

	cases := []struct {
		name     string
		write    func(net.Conn) error
		wantCode uint16
	}{
		{
			name: "malformed frame",
			write: func(nc net.Conn) error {
				// Declared body length 2: op handshake_reverse plus a truncated u16 version.
				return writeAll(nc, []byte{2, 0, byte(opHandshakeReverse), 0})
			},
			wantCode: codeProtocolError,
		},
		{
			name: "wrong first operation",
			write: func(nc net.Conn) error {
				return writeAll(nc, mustEncodeTestFrame(t, opPing, wireEmpty{}))
			},
			wantCode: codeBadGreet,
		},
		{
			name: "version mismatch",
			write: func(nc net.Conn) error {
				req := validReverseRequest("compA")
				req.Version = 2
				return writeAll(nc, mustEncodeTestFrame(t, opHandshakeReverse, req))
			},
			wantCode: codeVersionMismatch,
		},
		{
			name: "unknown compensator",
			write: func(nc net.Conn) error {
				return writeAll(nc, mustEncodeTestFrame(t, opHandshakeReverse, validReverseRequest("compX")))
			},
			wantCode: codeUnsupportedComp,
		},
		{
			name: "empty compensator",
			write: func(nc net.Conn) error {
				return writeAll(nc, mustEncodeTestFrame(t, opHandshakeReverse, validReverseRequest("")))
			},
			wantCode: codeUnsupportedComp,
		},
		{
			name: "ping timeout equality",
			write: func(nc net.Conn) error {
				req := validReverseRequest("compA")
				req.ShardPingTimeoutS = 8
				return writeAll(nc, mustEncodeTestFrame(t, opHandshakeReverse, req))
			},
			wantCode: codePingTimeoutMismatch,
		},
		{
			name: "ping timeout below twice client",
			write: func(nc net.Conn) error {
				req := validReverseRequest("compA")
				req.ShardPingTimeoutS = 7
				return writeAll(nc, mustEncodeTestFrame(t, opHandshakeReverse, req))
			},
			wantCode: codePingTimeoutMismatch,
		},
		{
			name: "pulse timeout equality",
			write: func(nc net.Conn) error {
				req := validReverseRequest("compA")
				req.ShardPulseTimeoutMs = 2000
				return writeAll(nc, mustEncodeTestFrame(t, opHandshakeReverse, req))
			},
			wantCode: codePulseTimeoutMismatch,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			nc := dialListener(t, l.Addr())
			if err := nc.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
				t.Fatalf("SetDeadline: %v", err)
			}
			if err := tc.write(nc); err != nil {
				t.Fatalf("write greeting: %v", err)
			}
			frame, err := readDecodedFrame(nc)
			if err != nil {
				t.Fatalf("read refusal: %v", err)
			}
			if frame.Op != opHandshakeReverseResult {
				t.Fatalf("refusal op = %v, want handshake_reverse_result", frame.Op)
			}
			res, ok := frame.Args.(wireHandshakeReverseResult)
			if !ok || res.Err == nil {
				t.Fatalf("refusal result = %+v, want commit_error", frame.Args)
			}
			if res.Err.Code != tc.wantCode {
				t.Fatalf("refusal code = 0x%04x, want 0x%04x", res.Err.Code, tc.wantCode)
			}
			// The listener closes the socket after writing the refusal.
			if _, err := readDecodedFrame(nc); err == nil {
				t.Fatal("connection remained open after refusal")
			}
		})
	}

	// The listener still accepts a valid connection after refusals.
	nc := dialListener(t, l.Addr())
	res := sendReverseGreeting(t, nc, validReverseRequest("compA"))
	if res.Err != nil {
		t.Fatalf("valid handshake after refusals refused: %+v", res.Err)
	}
}

func TestListenerGreetingDeadline(t *testing.T) {
	clk := newManualClock()
	l := listenForTest(t, ListenOptions{Compensators: []string{"compA"}}, testHandler(nil), clk)
	nc := dialListener(t, l.Addr())
	clk.waitActive(t, 1)
	clk.Advance(directHandshakeTimeout)
	if err := nc.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatalf("SetReadDeadline: %v", err)
	}
	var b [1]byte
	if n, err := nc.Read(b[:]); err == nil || n != 0 {
		t.Fatalf("read after greeting deadline = (%d, %v), want closed socket", n, err)
	}
}

func TestListenerCloseAndJoiningWithoutWaitingCallbacks(t *testing.T) {
	// A pre-cancelled Close aborts locally without closing.
	l := listenForTest(t, ListenOptions{Compensators: []string{"compA"}}, testHandler(nil), nil)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := l.Close(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("pre-cancelled Close = %v, want context.Canceled", err)
	}
	// The listener remains usable after an aborted close.
	ncCheck := dialListener(t, l.Addr())
	res := sendReverseGreeting(t, ncCheck, validReverseRequest("compA"))
	if res.Err != nil {
		t.Fatalf("handshake after aborted close: %+v", res.Err)
	}
	_ = ncCheck.Close()

	// A callback that blocks forever must not delay Listener.Close.
	started := make(chan struct{})
	release := make(chan struct{})
	callbackDone := make(chan struct{})
	handler := func(string, uint64, []byte, Session) error {
		close(started)
		<-release
		close(callbackDone)
		return nil
	}
	// Replace the cleanup listener with one using the blocking callback.
	blocking := listenForTest(t, ListenOptions{Compensators: []string{"compA"}}, handler, nil)
	nc := dialListener(t, blocking.Addr())
	res = sendReverseGreeting(t, nc, validReverseRequest("compA"))
	if res.Err != nil {
		t.Fatalf("handshake on blocking listener: %+v", res.Err)
	}
	id, orig := testSessionID(911), testSessionID(1911)
	if err := writeAll(nc, mustEncodeTestFrame(t, opCompensationDelivery, deliveryHead(id, orig, 0, true, chunkEncode([]byte("x"))))); err != nil {
		t.Fatalf("write delivery: %v", err)
	}
	expectDeliveryAck(t, nc, id, 0)
	waitTestChan(t, started)

	// Also have a pending greeting connection that never sends anything.
	pending := dialListener(t, blocking.Addr())
	time.Sleep(20 * time.Millisecond)

	closeCh := make(chan error, 1)
	closeCtx, closeCancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer closeCancel()
	go func() { closeCh <- blocking.Close(closeCtx) }()
	select {
	case err := <-closeCh:
		if err != nil {
			t.Fatalf("Close: %v", err)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("Close waited for user callback")
	}

	if err := nc.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatalf("SetReadDeadline: %v", err)
	}
	if _, err := nc.Read(make([]byte, 1)); err == nil {
		t.Fatal("active reverse connection remained open after Close")
	}
	if err := pending.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatalf("SetReadDeadline: %v", err)
	}
	if _, err := pending.Read(make([]byte, 1)); err == nil {
		t.Fatal("pending greeting connection remained open after Close")
	}

	// New dials are refused after the listener socket is closed.
	if next, err := net.DialTimeout("tcp", net.JoinHostPort(blocking.Addr().Host, strconv.Itoa(int(blocking.Addr().Port))), 200*time.Millisecond); err == nil {
		_ = next.Close()
		t.Fatal("listener accepted a new connection after Close")
	}

	select {
	case <-callbackDone:
		t.Fatal("callback completed before it was released")
	default:
	}
	close(release)
	waitTestChan(t, callbackDone)

	if err := blocking.Close(context.Background()); err != nil {
		t.Fatalf("second Close: %v", err)
	}
}

func TestListenerContextCancellationStopsListener(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	l, err := (&clientManager{}).Listen(ctx, ListenOptions{
		Compensators: []string{"compA"},
		Compensator:  testHandler(nil),
		Runtime:      RuntimeConfig{Clock: newManualClock()},
	}, Endpoint{Host: "127.0.0.1", Port: 0})
	if err != nil {
		t.Fatalf("Listen: %v", err)
	}
	addr := l.Addr()
	cancel()
	deadline := time.Now().Add(2 * time.Second)
	for {
		nc, err := net.DialTimeout("tcp", net.JoinHostPort(addr.Host, strconv.Itoa(int(addr.Port))), 100*time.Millisecond)
		if err != nil {
			break
		}
		_ = nc.Close()
		if time.Now().After(deadline) {
			_ = l.Close(context.Background())
			t.Fatal("listener still accepting after context cancellation")
		}
		time.Sleep(5 * time.Millisecond)
	}
	if err := l.Close(context.Background()); err != nil {
		t.Fatalf("Close after context cancel: %v", err)
	}

	pre, preCancel := context.WithCancel(context.Background())
	preCancel()
	if _, err := (&clientManager{}).Listen(pre, ListenOptions{
		Compensators: []string{"compA"},
		Compensator:  testHandler(nil),
	}, Endpoint{Host: "127.0.0.1", Port: 0}); !errors.Is(err, context.Canceled) {
		t.Fatalf("pre-cancelled Listen = %v, want context.Canceled", err)
	}
}

func TestListenerValidation(t *testing.T) {
	m := &clientManager{}
	cases := []struct {
		name string
		opts ListenOptions
		ep   Endpoint
	}{
		{"empty host", ListenOptions{Compensators: []string{"a"}, Compensator: testHandler(nil)}, Endpoint{Host: "", Port: 0}},
		{"missing handler", ListenOptions{Compensators: []string{"a"}}, Endpoint{Host: "127.0.0.1", Port: 0}},
		{"empty name", ListenOptions{Compensators: []string{""}, Compensator: testHandler(nil)}, Endpoint{Host: "127.0.0.1", Port: 0}},
		{"name too long", ListenOptions{Compensators: []string{string(make([]byte, 256))}, Compensator: testHandler(nil)}, Endpoint{Host: "127.0.0.1", Port: 0}},
		{"too many names", ListenOptions{Compensators: make([]string, maxCompensators+1), Compensator: testHandler(nil)}, Endpoint{Host: "127.0.0.1", Port: 0}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := m.Listen(context.Background(), tc.opts, tc.ep); err == nil {
				t.Fatal("Listen returned nil error")
			} else {
				var local *LocalError
				if !errors.As(err, &local) {
					t.Fatalf("error = %T (%v), want *LocalError", err, err)
				}
			}
		})
	}
}

func TestDirectDeliveryRegistrationAndCreatorOnly(t *testing.T) {
	// Direct connection with a non-empty compensator name and handler receives
	// deliveries through the same pipeline.
	results := make(chan deliveredResult, 1)
	clk := newManualClock()
	opts := pulseTestOptions(clk)
	opts.CompensatorName = "compA"
	opts.Compensator = testHandler(results)
	_, server := connectTestCreator(t, opts, clk)

	id, orig := testSessionID(921), testSessionID(1921)
	stored := chunkEncode([]byte("direct"))
	writeDeliveryFrame(t, server, deliveryHead(id, orig, 1, true, stored))
	expectDeliveryAck(t, server, id, 0)
	got := waitTestChan(t, results)
	if got.compensator != "compA" || got.repeats != 1 || string(got.stored) != string(stored) {
		t.Fatalf("direct delivery = %+v stored=%x", got, got.stored)
	}
	if got.session.OriginalID() != orig || got.session.Repeats() != 1 {
		t.Fatalf("direct delivered session metadata = (%x, %d)", got.session.OriginalID(), got.session.Repeats())
	}

	// A creator-only connection never receives deliveries, even if a handler
	// was supplied; a delivery frame is a protocol violation on that link.
	noDeliver := make(chan struct{}, 1)
	creatorOpts := pulseTestOptions(newManualClock())
	creatorOpts.CompensatorName = ""
	creatorOpts.Compensator = func(string, uint64, []byte, Session) error {
		noDeliver <- struct{}{}
		return nil
	}
	creatorOnly, serverOnly := connectTestCreator(t, creatorOpts, nil)
	id2, orig2 := testSessionID(922), testSessionID(1922)
	writeDeliveryFrame(t, serverOnly, deliveryHead(id2, orig2, 0, true, chunkEncode([]byte("nope"))))
	select {
	case <-noDeliver:
		t.Fatal("creator-only connection invoked compensator callback")
	case <-time.After(100 * time.Millisecond):
	}
	select {
	case <-creatorOnly.(*directConnection).conn.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("creator-only connection did not fail on delivery protocol violation")
	}
	var codecErr *CodecError
	if err := creatorOnly.Err(); !errors.As(err, &codecErr) || codecErr.Code != codeProtocolError {
		t.Fatalf("creator-only terminal error = %T (%v), want protocol_error", err, err)
	}
}

func TestListenerBusyBroadcastAndEncoding(t *testing.T) {
	clk := newManualClock()
	l := listenForTest(t, ListenOptions{Compensators: []string{"compA", "compB"}}, testHandler(nil), clk)

	ncA := dialListener(t, l.Addr())
	resA := sendReverseGreeting(t, ncA, validReverseRequest("compA"))
	if resA.Err != nil {
		t.Fatalf("compA handshake: %+v", resA.Err)
	}
	ncB := dialListener(t, l.Addr())
	resB := sendReverseGreeting(t, ncB, validReverseRequest("compB"))
	if resB.Err != nil {
		t.Fatalf("compB handshake: %+v", resB.Err)
	}

	// Invalid arguments return LocalError and emit no frame.
	bad := []struct {
		name         string
		cpu, io, mem float32
		force        BusyForce
	}{
		{"nan cpu", float32(math.NaN()), 0, 0, 0},
		{"inf io", 0, float32(math.Inf(1)), 0, 0},
		{"negative mem", 0, 0, -0.001, 0},
		{"cpu above one", 1.001, 0, 0, 0},
		{"force four", 0, 0, 0, BusyForce(4)},
		{"force high", 0, 0, 0, BusyForce(255)},
	}
	for _, tc := range bad {
		t.Run(tc.name, func(t *testing.T) {
			err := l.ReportBusy(tc.cpu, tc.io, tc.mem, tc.force)
			if err == nil {
				t.Fatal("invalid ReportBusy returned nil")
			}
			var local *LocalError
			if !errors.As(err, &local) {
				t.Fatalf("error = %T (%v), want *LocalError", err, err)
			}
		})
	}
	for _, nc := range []net.Conn{ncA, ncB} {
		if err := nc.SetReadDeadline(time.Now().Add(60 * time.Millisecond)); err != nil {
			t.Fatalf("SetReadDeadline: %v", err)
		}
		var b [1]byte
		if _, err := nc.Read(b[:]); err == nil {
			t.Fatal("invalid ReportBusy wrote a frame")
		}
		if err := nc.SetReadDeadline(time.Time{}); err != nil {
			t.Fatalf("clear deadline: %v", err)
		}
	}

	// Broadcast and verify exact force encodings none=0 green=1 yellow=2 red=3.
	for _, force := range []BusyForce{0, 1, 2, 3} {
		if err := l.ReportBusy(0.25, 0.5, 0.75, force); err != nil {
			t.Fatalf("ReportBusy(force=%d): %v", force, err)
		}
		for label, nc := range map[string]net.Conn{"A": ncA, "B": ncB} {
			if err := nc.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
				t.Fatalf("%s SetReadDeadline: %v", label, err)
			}
			body, err := readFrame(nc)
			if err != nil {
				t.Fatalf("%s read busy frame: %v", label, err)
			}
			if len(body) != 14 || wireOp(body[0]) != opBusy {
				t.Fatalf("%s busy body len=%d op=0x%02x, want len 14 op busy", label, len(body), body[0])
			}
			if binary.LittleEndian.Uint32(body[1:5]) != math.Float32bits(0.25) ||
				binary.LittleEndian.Uint32(body[5:9]) != math.Float32bits(0.5) ||
				binary.LittleEndian.Uint32(body[9:13]) != math.Float32bits(0.75) {
				t.Fatalf("%s busy fraction encoding = %x", label, body[1:13])
			}
			if body[13] != uint8(force) {
				t.Fatalf("%s busy force byte = %d, want %d", label, body[13], uint8(force))
			}
			// Decode too, to check the float32 values round-trip.
			raw := make([]byte, 2+len(body))
			binary.LittleEndian.PutUint16(raw[:2], uint16(len(body)))
			copy(raw[2:], body)
			frame, err := decodeFrame(raw)
			if err != nil {
				t.Fatalf("%s decode busy: %v", label, err)
			}
			args := frame.Args.(wireBusy)
			if args.CPU != 0.25 || args.IO != 0.5 || args.Mem != 0.75 || args.Force != force {
				t.Fatalf("%s busy args = %+v", label, args)
			}
		}
	}
}
