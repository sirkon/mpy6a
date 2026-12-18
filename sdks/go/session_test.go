package mpy6a

import (
	"context"
	"errors"
	"testing"
	"time"
)

func expectNoResult[T any](t *testing.T, ch <-chan T, d time.Duration) {
	t.Helper()
	select {
	case v := <-ch:
		t.Fatalf("unexpected result: %+v", v)
	case <-time.After(d):
	}
}

func TestSessionSerializationBackpressureAndErrors(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)
	id := testSessionID(201)
	sess := createTestSession(t, creator, server, "comp", id)

	first := make(chan error, 1)
	go func() { first <- sess.Append(context.Background(), []byte("first")) }()
	frame := readNextTestFrame(t, server)
	if frame.Op != opAppend {
		t.Fatalf("op = %v, want append", frame.Op)
	}

	// A second mutation must not be written while the first is in flight.
	second := make(chan error, 1)
	go func() { second <- sess.Append(context.Background(), []byte("second")) }()
	next := readFrameAsync(server)
	expectNoTestFrame(t, next, 80*time.Millisecond)

	writeServerFrame(t, server, opCommitAppend, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, first); err != nil {
		t.Fatalf("first append: %v", err)
	}
	frame = waitTestFrame(t, next)
	if frame.Op != opAppend || string(frame.Args.(wireAppend).Payload) != "second" {
		t.Fatalf("second frame = %+v", frame)
	}

	// backpressured is a repeatable protocol error and leaves the session
	// usable.
	writeServerFrame(t, server, opCommitAppend, wireCommitSession{
		SessionID: id,
		Err:       &wireCommitError{Code: codeBackpressured, Description: "backpressured"},
	})
	err := waitTestChan(t, second)
	var proto *ProtocolError
	if !errors.As(err, &proto) {
		t.Fatalf("backpressure error = %T (%v), want *ProtocolError", err, err)
	}
	if proto.Code != codeBackpressured || proto.Description != "backpressured" ||
		!proto.Repeatable || proto.Closes {
		t.Fatalf("backpressure protocol error = %+v", proto)
	}
	if err := creator.Err(); err != nil {
		t.Fatalf("creator.Err() after backpressure = %v, want nil", err)
	}

	third := make(chan error, 1)
	go func() { third <- sess.Append(context.Background(), []byte("third")) }()
	frame = readNextTestFrame(t, server)
	if frame.Op != opAppend || string(frame.Args.(wireAppend).Payload) != "third" {
		t.Fatalf("third frame = %+v", frame)
	}
	writeServerFrame(t, server, opCommitAppend, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, third); err != nil {
		t.Fatalf("append after backpressure: %v", err)
	}

	// session_too_large is terminal and non-closing, fields preserved.
	fourth := make(chan error, 1)
	go func() { fourth <- sess.Overwrite(context.Background(), []byte("too big")) }()
	frame = readNextTestFrame(t, server)
	if frame.Op != opOverwrite {
		t.Fatalf("op = %v, want overwrite", frame.Op)
	}
	writeServerFrame(t, server, opCommitOverwrite, wireCommitSession{
		SessionID: id,
		Err:       &wireCommitError{Code: codeSessionTooLarge, Description: "session_too_large"},
	})
	err = waitTestChan(t, fourth)
	if !errors.As(err, &proto) {
		t.Fatalf("too-large error = %T (%v), want *ProtocolError", err, err)
	}
	if proto.Code != codeSessionTooLarge || proto.Description != "session_too_large" ||
		proto.Repeatable || proto.Closes {
		t.Fatalf("too-large protocol error = %+v", proto)
	}
}

func TestPulseInterleavingAndCommitMatching(t *testing.T) {
	clk := newManualClock()
	creator, server := connectTestCreator(t, pulseTestOptions(clk), clk)
	id := testSessionID(202)
	sess := createTestSession(t, creator, server, "comp", id)

	appendRes := make(chan error, 1)
	go func() { appendRes <- sess.Append(context.Background(), []byte("hold")) }()
	frame := readNextTestFrame(t, server)
	if frame.Op != opAppend {
		t.Fatalf("op = %v, want append", frame.Op)
	}

	// An unsolicited commit_pulse must never satisfy a pending mutation.
	writeServerFrame(t, server, opCommitPulse, wireCommitSession{SessionID: id})
	expectNoResult(t, appendRes, 80*time.Millisecond)

	// Advance the injected clock to fire the session pulse while the append
	// is still in flight; pulses are exempt from the mutation serializer.
	clk.Advance(5 * time.Millisecond)
	pulse := readNextTestFrame(t, server)
	if pulse.Op != opPulse {
		t.Fatalf("op = %v, want pulse", pulse.Op)
	}
	if pulse.Args.(wirePulse).SessionID != id {
		t.Fatalf("pulse session id = %x, want %x", pulse.Args.(wirePulse).SessionID, id)
	}
	writeServerFrame(t, server, opCommitPulse, wireCommitSession{SessionID: id})
	// The matching commit_pulse still does not complete the append wait.
	expectNoResult(t, appendRes, 80*time.Millisecond)

	writeServerFrame(t, server, opCommitAppend, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, appendRes); err != nil {
		t.Fatalf("append: %v", err)
	}

	// The pulse schedule keeps firing until the session closes.
	clk.Advance(5 * time.Millisecond)
	pulse = readNextTestFrame(t, server)
	if pulse.Op != opPulse || pulse.Args.(wirePulse).SessionID != id {
		t.Fatalf("second pulse frame = %+v", pulse)
	}
	writeServerFrame(t, server, opCommitPulse, wireCommitSession{SessionID: id})

	closeRes := make(chan error, 1)
	go func() { closeRes <- sess.Close(context.Background()) }()
	frame = readNextTestFrame(t, server)
	if frame.Op != opCloseSession {
		t.Fatalf("op = %v, want close_session", frame.Op)
	}
	writeServerFrame(t, server, opCommitClose, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, closeRes); err != nil {
		t.Fatalf("Close: %v", err)
	}

	next := readFrameAsync(server)
	clk.Advance(10 * time.Millisecond)
	expectNoTestFrame(t, next, 100*time.Millisecond)
}

func TestPulseStopsOnRepeat(t *testing.T) {
	clk := newManualClock()
	creator, server := connectTestCreator(t, pulseTestOptions(clk), clk)
	id := testSessionID(203)
	sess := createTestSession(t, creator, server, "comp", id)

	repeatRes := make(chan error, 1)
	go func() { repeatRes <- sess.Repeat(context.Background(), 7) }()
	frame := readNextTestFrame(t, server)
	if frame.Op != opRepeat {
		t.Fatalf("op = %v, want repeat", frame.Op)
	}
	args := frame.Args.(wireRepeat)
	if args.SessionID != id || args.TimeoutSecs != 7 {
		t.Fatalf("repeat args = %+v", args)
	}
	writeServerFrame(t, server, opCommitRepeat, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, repeatRes); err != nil {
		t.Fatalf("Repeat: %v", err)
	}

	next := readFrameAsync(server)
	clk.Advance(15 * time.Millisecond)
	expectNoTestFrame(t, next, 100*time.Millisecond)
}

func TestPulseStopsOnTerminalSessionFailure(t *testing.T) {
	clk := newManualClock()
	creator, server := connectTestCreator(t, pulseTestOptions(clk), clk)
	id := testSessionID(204)
	sess := createTestSession(t, creator, server, "comp", id)

	appendRes := make(chan error, 1)
	go func() { appendRes <- sess.Append(context.Background(), []byte("gone")) }()
	frame := readNextTestFrame(t, server)
	if frame.Op != opAppend {
		t.Fatalf("op = %v, want append", frame.Op)
	}
	writeServerFrame(t, server, opCommitAppend, wireCommitSession{
		SessionID: id,
		Err:       &wireCommitError{Code: codeUnknownSession, Description: "unknown_session"},
	})
	err := waitTestChan(t, appendRes)
	var proto *ProtocolError
	if !errors.As(err, &proto) {
		t.Fatalf("error = %T (%v), want *ProtocolError", err, err)
	}
	if proto.Code != codeUnknownSession || proto.Repeatable || proto.Closes {
		t.Fatalf("protocol error = %+v", proto)
	}

	next := readFrameAsync(server)
	clk.Advance(15 * time.Millisecond)
	expectNoTestFrame(t, next, 100*time.Millisecond)
}

func TestPulseStopsOnTerminalPulseRefusal(t *testing.T) {
	clk := newManualClock()
	opts := pulseTestOptions(clk)
	errCh := make(chan error, 1)
	opts.OnError = func(err error) {
		select {
		case errCh <- err:
		default:
		}
	}
	creator, server := connectTestCreator(t, opts, clk)
	id := testSessionID(205)
	sess := createTestSession(t, creator, server, "comp", id)
	_ = sess

	clk.Advance(5 * time.Millisecond)
	pulse := readNextTestFrame(t, server)
	if pulse.Op != opPulse {
		t.Fatalf("op = %v, want pulse", pulse.Op)
	}
	writeServerFrame(t, server, opCommitPulse, wireCommitSession{
		SessionID: id,
		Err:       &wireCommitError{Code: codeUnknownSession, Description: "unknown_session"},
	})
	gotErr := waitTestChan(t, errCh)
	var proto *ProtocolError
	if !errors.As(gotErr, &proto) || proto.Code != codeUnknownSession {
		t.Fatalf("pulse error = %T (%v), want unknown_session ProtocolError", gotErr, gotErr)
	}

	next := readFrameAsync(server)
	clk.Advance(15 * time.Millisecond)
	expectNoTestFrame(t, next, 100*time.Millisecond)
}

func TestPulseTimerStopsOnConnectionLoss(t *testing.T) {
	clk := newManualClock()
	creator, server := connectTestCreator(t, pulseTestOptions(clk), clk)
	id := testSessionID(206)
	_ = createTestSession(t, creator, server, "comp", id)
	clk.waitActive(t, 2)

	_ = server.Close()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if creator.Err() != nil && clk.activeTimers() == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("timers not stopped after connection loss: err=%v active=%d", creator.Err(), clk.activeTimers())
		}
		time.Sleep(time.Millisecond)
	}
}

func TestPreWriteCancellationAbortsLocally(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)
	id := testSessionID(207)
	sess := createTestSession(t, creator, server, "comp", id)

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := creator.Create(ctx, "comp", nil); !errors.Is(err, context.Canceled) {
		t.Fatalf("Create pre-cancel = %v, want context.Canceled", err)
	}
	if err := sess.Append(ctx, []byte("x")); !errors.Is(err, context.Canceled) {
		t.Fatalf("Append pre-cancel = %v, want context.Canceled", err)
	}
	if err := sess.Overwrite(ctx, []byte("x")); !errors.Is(err, context.Canceled) {
		t.Fatalf("Overwrite pre-cancel = %v, want context.Canceled", err)
	}
	if err := sess.Close(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("Close pre-cancel = %v, want context.Canceled", err)
	}
	if err := sess.Repeat(ctx, 1); !errors.Is(err, context.Canceled) {
		t.Fatalf("Repeat pre-cancel = %v, want context.Canceled", err)
	}

	next := readFrameAsync(server)
	expectNoTestFrame(t, next, 100*time.Millisecond)
}

func TestPostWriteCancelledMutationHoldsSerializer(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)
	id := testSessionID(208)
	sess := createTestSession(t, creator, server, "comp", id)

	ctx, cancel := context.WithCancel(context.Background())
	first := make(chan error, 1)
	go func() { first <- sess.Append(ctx, []byte("first")) }()
	frame := readNextTestFrame(t, server)
	if frame.Op != opAppend || string(frame.Args.(wireAppend).Payload) != "first" {
		t.Fatalf("first append frame = %+v", frame)
	}

	// Pre-write cancellation while waiting for the serializer must abort
	// locally without writing.
	waitCtx, waitCancel := context.WithTimeout(context.Background(), 25*time.Millisecond)
	err := sess.Append(waitCtx, []byte("waiting"))
	waitCancel()
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("serializer-wait cancellation = %v, want context.DeadlineExceeded", err)
	}

	// Cancel after the first append is already written.
	cancel()
	err = waitTestChan(t, first)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("post-write cancelled append = %v, want context.Canceled", err)
	}

	// Serialization stays occupied until the late commit is consumed.
	second := make(chan error, 1)
	go func() { second <- sess.Append(context.Background(), []byte("second")) }()
	next := readFrameAsync(server)
	expectNoTestFrame(t, next, 100*time.Millisecond)

	writeServerFrame(t, server, opCommitAppend, wireCommitSession{SessionID: id})
	frame = waitTestFrame(t, next)
	if frame.Op != opAppend || string(frame.Args.(wireAppend).Payload) != "second" {
		t.Fatalf("second append frame = %+v", frame)
	}
	writeServerFrame(t, server, opCommitAppend, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, second); err != nil {
		t.Fatalf("second append: %v", err)
	}

	// The connection and session remain healthy after consuming the late
	// commit.
	third := make(chan error, 1)
	go func() { third <- sess.Append(context.Background(), []byte("third")) }()
	frame = readNextTestFrame(t, server)
	if frame.Op != opAppend || string(frame.Args.(wireAppend).Payload) != "third" {
		t.Fatalf("third append frame = %+v", frame)
	}
	writeServerFrame(t, server, opCommitAppend, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, third); err != nil {
		t.Fatalf("third append: %v", err)
	}
}

func TestPostWriteCancelledCloseLateCommitStopsPulse(t *testing.T) {
	clk := newManualClock()
	creator, server := connectTestCreator(t, pulseTestOptions(clk), clk)
	id := testSessionID(209)
	sess := createTestSession(t, creator, server, "comp", id)

	ctx, cancel := context.WithCancel(context.Background())
	closeRes := make(chan error, 1)
	go func() { closeRes <- sess.Close(ctx) }()
	frame := readNextTestFrame(t, server)
	if frame.Op != opCloseSession {
		t.Fatalf("op = %v, want close_session", frame.Op)
	}
	cancel()
	if err := waitTestChan(t, closeRes); !errors.Is(err, context.Canceled) {
		t.Fatalf("post-write cancelled close = %v, want context.Canceled", err)
	}
	writeServerFrame(t, server, opCommitClose, wireCommitSession{SessionID: id})

	// Wait until the drain goroutine has consumed the late commit and
	// released the serializer (which happens after the pulse is stopped).
	impl := sess.(*session)
	deadline := time.Now().Add(2 * time.Second)
	for len(impl.sem) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("serializer was not released after late close commit")
		}
		time.Sleep(time.Millisecond)
	}

	next := readFrameAsync(server)
	clk.Advance(15 * time.Millisecond)
	expectNoTestFrame(t, next, 100*time.Millisecond)
}
