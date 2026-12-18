package mpy6a

import (
	"context"
	"errors"
	"fmt"
	"math"
	"net"
	"strings"
	"testing"
	"time"
)

func connectTestCreator(t *testing.T, opts ConnectOptions, clk Clock) (SessionCreator, net.Conn) {
	t.Helper()
	clientEnd, serverEnd := net.Pipe()
	m := &clientManager{dial: func(ctx context.Context, network, address string) (net.Conn, error) {
		return clientEnd, nil
	}}
	if opts.Runtime.Clock == nil {
		opts.Runtime.Clock = clk
	}
	hsDone := make(chan error, 1)
	go func() {
		frame, err := readDecodedFrame(serverEnd)
		if err != nil {
			hsDone <- err
			return
		}
		if frame.Op != opHandshake {
			hsDone <- fmt.Errorf("first op = %v, want handshake", frame.Op)
			return
		}
		pingS := opts.Runtime.effectivePingTimeoutS()
		pulseMs := opts.Runtime.effectivePulseRefreshMs()
		reply := mustEncodeTestFrame(t, opHandshakeResult, wireHandshakeResult{
			IndexID:             1,
			NumIndexes:          3,
			ShardPingTimeoutS:   uint64(pingS)*2 + 1,
			ShardPulseTimeoutMs: uint64(pulseMs)*2 + 1,
		})
		hsDone <- writeAll(serverEnd, reply)
	}()
	creator, err := m.Connect(context.Background(), opts, validEndpoint(), nil)
	if err != nil {
		_ = serverEnd.Close()
		t.Fatalf("Connect: %v", err)
	}
	if err := waitTestChan(t, hsDone); err != nil {
		_ = serverEnd.Close()
		t.Fatalf("handshake server: %v", err)
	}
	t.Cleanup(func() {
		_ = serverEnd.Close()
		_ = creator.Close(context.Background())
	})
	return creator, serverEnd
}

func pulseTestOptions(clk Clock) ConnectOptions {
	return ConnectOptions{
		Runtime: RuntimeConfig{
			ClientPingTimeoutS:   4,
			ClientPulseRefreshMs: 5,
			Clock:                clk,
		},
	}
}

func waitTestFrame(t *testing.T, ch <-chan frameRead) decodedFrame {
	t.Helper()
	r := waitTestChan(t, ch)
	if r.err != nil {
		t.Fatalf("read server frame: %v", r.err)
	}
	return r.frame
}

func readNextTestFrame(t *testing.T, server net.Conn) decodedFrame {
	t.Helper()
	return waitTestFrame(t, readFrameAsync(server))
}

func expectNoTestFrame(t *testing.T, ch <-chan frameRead, d time.Duration) {
	t.Helper()
	select {
	case r := <-ch:
		if r.err != nil {
			t.Fatalf("expected no frame, got read error: %v", r.err)
		}
		t.Fatalf("unexpected frame op=%v args=%+v", r.frame.Op, r.frame.Args)
	case <-time.After(d):
	}
}

func writeServerFrame(t *testing.T, server net.Conn, op wireOp, args wireArgs) {
	t.Helper()
	if err := writeAll(server, mustEncodeTestFrame(t, op, args)); err != nil {
		t.Fatalf("write server frame op=%v: %v", op, err)
	}
}

type sessionResult struct {
	session Session
	err     error
}

func startTestCreate(t *testing.T, creator SessionCreator, compensator string, payload []byte) <-chan sessionResult {
	t.Helper()
	ch := make(chan sessionResult, 1)
	go func() {
		s, err := creator.Create(context.Background(), compensator, payload)
		ch <- sessionResult{session: s, err: err}
	}()
	return ch
}

func createTestSession(t *testing.T, creator SessionCreator, server net.Conn, compensator string, id U128) Session {
	t.Helper()
	ch := startTestCreate(t, creator, compensator, nil)
	frame := readNextTestFrame(t, server)
	if frame.Op != opCreate {
		t.Fatalf("frame op = %v, want create", frame.Op)
	}
	args, ok := frame.Args.(wireCreate)
	if !ok {
		t.Fatalf("create args type %T", frame.Args)
	}
	writeServerFrame(t, server, opCommitCreate, wireCommitCreate{
		CorrelationID: args.CorrelationID,
		SessionID:     id,
	})
	res := waitTestChan(t, ch)
	if res.err != nil {
		t.Fatalf("Create: %v", res.err)
	}
	return res.session
}

func TestCreateValidationAndPayloadBoundaries(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)

	// Invalid creates must fail locally before any frame is sent.
	if _, err := creator.Create(context.Background(), "", nil); err == nil {
		t.Fatal("Create with empty compensator returned nil error")
	} else {
		var local *LocalError
		if !errors.As(err, &local) {
			t.Fatalf("empty compensator error = %T (%v), want *LocalError", err, err)
		}
	}
	longName := strings.Repeat("a", 255)
	if _, err := creator.Create(context.Background(), longName, make([]byte, 3827)); err == nil {
		t.Fatal("Create with oversized payload returned nil error")
	} else {
		var local *LocalError
		if !errors.As(err, &local) {
			t.Fatalf("oversized create error = %T (%v), want *LocalError", err, err)
		}
	}
	next := readFrameAsync(server)
	expectNoTestFrame(t, next, 80*time.Millisecond)

	// The exact maximum payload for a 255-byte compensator name is 3826.
	createCh := startTestCreate(t, creator, longName, make([]byte, 3826))
	frame := waitTestFrame(t, next)
	if frame.Op != opCreate {
		t.Fatalf("frame op = %v, want create", frame.Op)
	}
	createArgs := frame.Args.(wireCreate)
	if createArgs.Compensator != longName || len(createArgs.Payload) != 3826 {
		t.Fatalf("create args: comp len=%d payload len=%d", len(createArgs.Compensator), len(createArgs.Payload))
	}
	id := testSessionID(41)
	writeServerFrame(t, server, opCommitCreate, wireCommitCreate{
		CorrelationID: createArgs.CorrelationID,
		SessionID:     id,
	})
	res := waitTestChan(t, createCh)
	if res.err != nil {
		t.Fatalf("Create at exact capacity: %v", res.err)
	}
	sess := res.session
	if sess.OriginalID() != id || sess.Repeats() != 0 {
		t.Fatalf("session metadata: id=%x repeats=%d", sess.OriginalID(), sess.Repeats())
	}

	// Append/overwrite boundaries: 4075 fits, 4076 is local error.
	if err := sess.Append(context.Background(), make([]byte, 4076)); err == nil {
		t.Fatal("oversized append returned nil error")
	} else {
		var local *LocalError
		if !errors.As(err, &local) {
			t.Fatalf("oversized append error = %T (%v), want *LocalError", err, err)
		}
	}
	next = readFrameAsync(server)
	expectNoTestFrame(t, next, 80*time.Millisecond)

	appendRes := make(chan error, 1)
	go func() { appendRes <- sess.Append(context.Background(), make([]byte, 4075)) }()
	frame = waitTestFrame(t, next)
	if frame.Op != opAppend {
		t.Fatalf("frame op = %v, want append", frame.Op)
	}
	if got := len(frame.Args.(wireAppend).Payload); got != 4075 {
		t.Fatalf("append payload len = %d, want 4075", got)
	}
	writeServerFrame(t, server, opCommitAppend, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, appendRes); err != nil {
		t.Fatalf("Append at exact capacity: %v", err)
	}

	if err := sess.Overwrite(context.Background(), make([]byte, 4076)); err == nil {
		t.Fatal("oversized overwrite returned nil error")
	} else {
		var local *LocalError
		if !errors.As(err, &local) {
			t.Fatalf("oversized overwrite error = %T (%v), want *LocalError", err, err)
		}
	}
	next = readFrameAsync(server)
	expectNoTestFrame(t, next, 80*time.Millisecond)

	overwriteRes := make(chan error, 1)
	go func() { overwriteRes <- sess.Overwrite(context.Background(), make([]byte, 4075)) }()
	frame = waitTestFrame(t, next)
	if frame.Op != opOverwrite {
		t.Fatalf("frame op = %v, want overwrite", frame.Op)
	}
	if got := len(frame.Args.(wireOverwrite).Payload); got != 4075 {
		t.Fatalf("overwrite payload len = %d, want 4075", got)
	}
	writeServerFrame(t, server, opCommitOverwrite, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, overwriteRes); err != nil {
		t.Fatalf("Overwrite at exact capacity: %v", err)
	}

	if err := sess.Repeat(context.Background(), 0); err == nil {
		t.Fatal("Repeat(0) returned nil error")
	} else {
		var local *LocalError
		if !errors.As(err, &local) {
			t.Fatalf("Repeat(0) error = %T (%v), want *LocalError", err, err)
		}
	}
	next = readFrameAsync(server)
	expectNoTestFrame(t, next, 80*time.Millisecond)
}

func TestCreateCorrelationMatchingAndConcurrentPipelining(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)

	// Two concurrent creates. The server answers in reverse order; matching by
	// correlation id must still pair the right payload with the right session.
	type createCall struct {
		comp    string
		payload []byte
		ch      <-chan sessionResult
	}
	calls := []createCall{
		{comp: "alpha", payload: []byte("one"), ch: startTestCreate(t, creator, "alpha", []byte("one"))},
		{comp: "beta", payload: []byte("two"), ch: startTestCreate(t, creator, "beta", []byte("two"))},
	}
	createFrames := make([]wireCreate, 0, 2)
	for i := 0; i < 2; i++ {
		frame := readNextTestFrame(t, server)
		if frame.Op != opCreate {
			t.Fatalf("op = %v, want create", frame.Op)
		}
		createFrames = append(createFrames, frame.Args.(wireCreate))
	}
	if createFrames[0].CorrelationID == createFrames[1].CorrelationID {
		t.Fatal("create correlation ids are not unique")
	}
	firstID := testSessionID(101)
	secondID := testSessionID(102)
	idForComp := map[string]U128{"alpha": firstID, "beta": secondID}
	// Answer the second received request first.
	for i := len(createFrames) - 1; i >= 0; i-- {
		comp := createFrames[i].Compensator
		if _, ok := idForComp[comp]; !ok {
			t.Fatalf("unexpected create compensator %q", comp)
		}
		writeServerFrame(t, server, opCommitCreate, wireCommitCreate{
			CorrelationID: createFrames[i].CorrelationID,
			SessionID:     idForComp[comp],
		})
	}

	results := make([]sessionResult, 2)
	results[0] = waitTestChan(t, calls[0].ch)
	results[1] = waitTestChan(t, calls[1].ch)
	if results[0].err != nil || results[1].err != nil {
		t.Fatalf("create errors: %v, %v", results[0].err, results[1].err)
	}
	s1, s2 := results[0].session, results[1].session
	if s1.OriginalID() != firstID || s2.OriginalID() != secondID {
		t.Fatalf("session ids: s1=%x s2=%x", s1.OriginalID(), s2.OriginalID())
	}

	// Distinct sessions may pipeline: both appends must reach the server
	// before either commit is sent.
	err1 := make(chan error, 1)
	err2 := make(chan error, 1)
	go func() { err1 <- s1.Append(context.Background(), []byte("a")) }()
	go func() { err2 <- s2.Append(context.Background(), []byte("b")) }()
	var f1, f2 decodedFrame
	f1 = readNextTestFrame(t, server)
	f2 = readNextTestFrame(t, server)
	if f1.Op != opAppend || f2.Op != opAppend {
		t.Fatalf("ops = (%v, %v), want append", f1.Op, f2.Op)
	}
	if f1.Args.(wireAppend).SessionID == f2.Args.(wireAppend).SessionID {
		t.Fatal("pipelined appends carried the same session id")
	}
	writeServerFrame(t, server, opCommitAppend, wireCommitSession{SessionID: firstID})
	writeServerFrame(t, server, opCommitAppend, wireCommitSession{SessionID: secondID})
	if err := waitTestChan(t, err1); err != nil {
		t.Fatalf("s1 append: %v", err)
	}
	if err := waitTestChan(t, err2); err != nil {
		t.Fatalf("s2 append: %v", err)
	}
}

func TestCreateRefusalClassificationAndCreatorStillUsable(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)

	ch := startTestCreate(t, creator, "comp", nil)
	frame := readNextTestFrame(t, server)
	args := frame.Args.(wireCreate)
	writeServerFrame(t, server, opCommitCreate, wireCommitCreate{
		CorrelationID: args.CorrelationID,
		Err:           &wireCommitError{Code: 0x7777, Description: "mystery"},
	})
	res := waitTestChan(t, ch)
	if res.session != nil {
		t.Fatal("Create returned a session on refusal")
	}
	var proto *ProtocolError
	if !errors.As(res.err, &proto) {
		t.Fatalf("error = %T (%v), want *ProtocolError", res.err, res.err)
	}
	if proto.Code != 0x7777 || proto.Description != "mystery" || proto.Repeatable || proto.Closes {
		t.Fatalf("unknown protocol error = %+v", proto)
	}
	if err := creator.Err(); err != nil {
		t.Fatalf("creator.Err() after per-op refusal = %v, want nil", err)
	}

	// A known refusal preserves its raw fields and classification too.
	ch = startTestCreate(t, creator, "comp", nil)
	frame = readNextTestFrame(t, server)
	args = frame.Args.(wireCreate)
	writeServerFrame(t, server, opCommitCreate, wireCommitCreate{
		CorrelationID: args.CorrelationID,
		Err:           &wireCommitError{Code: codeUnknownCompensator, Description: "unknown_compensator"},
	})
	res = waitTestChan(t, ch)
	if !errors.As(res.err, &proto) {
		t.Fatalf("error = %T (%v), want *ProtocolError", res.err, res.err)
	}
	if proto.Code != codeUnknownCompensator || proto.Description != "unknown_compensator" ||
		proto.Repeatable || proto.Closes {
		t.Fatalf("known protocol error = %+v", proto)
	}

	// The connection remains usable after refusals.
	sess := createTestSession(t, creator, server, "comp", testSessionID(55))
	if sess.OriginalID() != testSessionID(55) {
		t.Fatalf("OriginalID = %x", sess.OriginalID())
	}
}

func TestCreatorCloseClosedSentinelAndContextCancellation(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)
	closeConn := make(chan error, 1)
	go func() {
		frame, err := readDecodedFrame(server)
		if err != nil {
			closeConn <- err
			return
		}
		if frame.Op != opCloseConn {
			closeConn <- fmt.Errorf("op = %v, want close_conn", frame.Op)
			return
		}
		closeConn <- nil
	}()

	// A pre-cancelled Close aborts locally without closing.
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := creator.Close(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("pre-cancelled Close = %v, want context.Canceled", err)
	}
	if err := creator.Err(); err != nil {
		t.Fatalf("Err() after aborted close = %v, want nil", err)
	}

	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("Close: %v", err)
	}
	if err := waitTestChan(t, closeConn); err != nil {
		t.Fatalf("server close_conn: %v", err)
	}
	err := creator.Err()
	if err == nil {
		t.Fatal("Err() after Close returned nil")
	}
	if !errors.Is(err, errClosed) {
		t.Fatalf("Err() after Close = %v, want closed sentinel", err)
	}
	var local *LocalError
	if !errors.As(err, &local) {
		t.Fatalf("Err() after Close = %T, want *LocalError", err)
	}
	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("second Close: %v", err)
	}
	if _, err := creator.Create(context.Background(), "comp", nil); !errors.Is(err, errClosed) {
		t.Fatalf("Create after Close = %v, want closed sentinel", err)
	}
	if creator.Index() != 1 {
		t.Fatalf("Index() after Close = %d, want 1", creator.Index())
	}
}

func TestPostWriteCancelledCreateClosesOrphan(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)

	ctx, cancel := context.WithCancel(context.Background())
	resCh := make(chan sessionResult, 1)
	go func() {
		s, err := creator.Create(ctx, "comp", []byte("orphan"))
		resCh <- sessionResult{session: s, err: err}
	}()
	frame := readNextTestFrame(t, server)
	if frame.Op != opCreate {
		t.Fatalf("op = %v, want create", frame.Op)
	}
	args := frame.Args.(wireCreate)
	cancel()

	res := waitTestChan(t, resCh)
	if res.session != nil {
		t.Fatal("cancelled Create returned a session")
	}
	if !errors.Is(res.err, context.Canceled) {
		t.Fatalf("Create error = %v, want context.Canceled", res.err)
	}

	// The create commits after cancellation; SDK must immediately close the
	// minted session.
	orphanID := testSessionID(77)
	writeServerFrame(t, server, opCommitCreate, wireCommitCreate{
		CorrelationID: args.CorrelationID,
		SessionID:     orphanID,
	})
	closeFrame := readNextTestFrame(t, server)
	if closeFrame.Op != opCloseSession {
		t.Fatalf("follow-up op = %v, want close_session", closeFrame.Op)
	}
	if closeFrame.Args.(wireCloseSession).SessionID != orphanID {
		t.Fatalf("close_session id = %x, want %x", closeFrame.Args.(wireCloseSession).SessionID, orphanID)
	}
	writeServerFrame(t, server, opCommitClose, wireCommitSession{SessionID: orphanID})

	// The connection remains usable and the close commit was matched.
	sess := createTestSession(t, creator, server, "comp", testSessionID(78))
	if sess.OriginalID() != testSessionID(78) {
		t.Fatalf("next session id = %x", sess.OriginalID())
	}
	if err := creator.Err(); err != nil {
		t.Fatalf("creator.Err() = %v, want nil", err)
	}
}

func TestConnectionLossTerminalPropagation(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)
	id := testSessionID(88)
	sess := createTestSession(t, creator, server, "comp", id)

	firstRes := make(chan error, 1)
	secondRes := make(chan error, 1)
	go func() { firstRes <- sess.Append(context.Background(), []byte("first")) }()
	frame := readNextTestFrame(t, server)
	if frame.Op != opAppend {
		t.Fatalf("op = %v, want append", frame.Op)
	}
	// Second append waits on the per-session serializer.
	go func() { secondRes <- sess.Append(context.Background(), []byte("second")) }()
	time.Sleep(10 * time.Millisecond)
	_ = server.Close()

	err1 := waitTestChan(t, firstRes)
	err2 := waitTestChan(t, secondRes)
	for i, err := range []error{err1, err2} {
		var transport *TransportError
		if !errors.As(err, &transport) {
			t.Fatalf("append %d error = %T (%v), want *TransportError", i, err, err)
		}
	}
	term := creator.Err()
	if term == nil {
		t.Fatal("creator.Err() = nil after connection loss")
	}
	var transport *TransportError
	if !errors.As(term, &transport) {
		t.Fatalf("creator.Err() = %T (%v), want *TransportError", term, term)
	}
	if err1 != term || err2 != term {
		t.Fatalf("pending appends did not receive the same terminal error: %v / %v / %v", err1, err2, term)
	}
	if err := sess.Append(context.Background(), []byte("after")); err != term {
		t.Fatalf("append after loss = %v, want %v", err, term)
	}
	if _, err := creator.Create(context.Background(), "comp", nil); err != term {
		t.Fatalf("Create after loss = %v, want %v", err, term)
	}
}

func TestCreatorReportBusyValidationAndSend(t *testing.T) {
	clk := newManualClock()
	creatorOnly, serverOnly := connectTestCreator(t, pulseTestOptions(clk), nil)
	if err := creatorOnly.ReportBusy(0, 0, 0, 0); err == nil {
		t.Fatal("ReportBusy on creator-only connection returned nil error")
	} else {
		var local *LocalError
		if !errors.As(err, &local) {
			t.Fatalf("creator-only ReportBusy = %T (%v), want *LocalError", err, err)
		}
	}
	_ = serverOnly

	opts := pulseTestOptions(clk)
	opts.CompensatorName = "compA"
	opts.Compensator = func(string, uint64, []byte, Session) error { return nil }
	creator, server := connectTestCreator(t, opts, clk)

	bad := []struct {
		name       string
		cpu, io, m float32
		force      BusyForce
	}{
		{"nan cpu", float32(math.NaN()), 0, 0, 0},
		{"inf mem", 0, 0, float32(math.Inf(1)), 0},
		{"cpu below zero", -0.1, 0, 0, 0},
		{"io above one", 0, 1.1, 0, 0},
		{"force above three", 0, 0, 0, BusyForce(4)},
	}
	for _, tc := range bad {
		t.Run(tc.name, func(t *testing.T) {
			if err := creator.ReportBusy(tc.cpu, tc.io, tc.m, tc.force); err == nil {
				t.Fatal("invalid ReportBusy returned nil error")
			} else {
				var local *LocalError
				if !errors.As(err, &local) {
					t.Fatalf("error = %T (%v), want *LocalError", err, err)
				}
			}
		})
	}
	next := readFrameAsync(server)
	expectNoTestFrame(t, next, 50*time.Millisecond)

	busyRes := make(chan error, 1)
	go func() { busyRes <- creator.ReportBusy(0.25, 0.5, 0.75, BusyForce(2)) }()
	frame := waitTestFrame(t, next)
	if frame.Op != opBusy {
		t.Fatalf("op = %v, want busy", frame.Op)
	}
	args := frame.Args.(wireBusy)
	if args.CPU != 0.25 || args.IO != 0.5 || args.Mem != 0.75 || args.Force != BusyForce(2) {
		t.Fatalf("busy args = %+v", args)
	}
	if err := waitTestChan(t, busyRes); err != nil {
		t.Fatalf("ReportBusy: %v", err)
	}
}
