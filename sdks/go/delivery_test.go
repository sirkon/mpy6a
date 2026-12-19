package mpy6a

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"strings"
	"sync"
	"testing"
	"time"
)

func newDeliveryTestConnection(t *testing.T, clk Clock, onError func(error), handler Compensator) (*connection, net.Conn) {
	t.Helper()
	clientEnd, serverEnd := net.Pipe()
	c := newConnection(clientEnd, clk, onError)
	c.pulseInterval = 5 * time.Millisecond
	if handler != nil {
		c.registerCompensator("comp", handler)
	}
	c.start(time.Hour)
	t.Cleanup(func() {
		_ = serverEnd.Close()
		c.abandon(context.Background())
	})
	return c, serverEnd
}

func deliveryHead(id, original U128, repeats uint64, final bool, payload []byte) wireCompensationDelivery {
	return wireCompensationDelivery{
		SessionID: id,
		Meta:      wireDeliveryHead{OriginalID: original, Repeats: repeats},
		Final:     final,
		Payload:   payload,
	}
}

func deliveryCont(id U128, seq uint64, final bool, payload []byte) wireCompensationDelivery {
	return wireCompensationDelivery{
		SessionID: id,
		Meta:      wireDeliveryContinuation{SeqID: seq},
		Final:     final,
		Payload:   payload,
	}
}

func writeDeliveryFrame(t *testing.T, server net.Conn, args wireCompensationDelivery) {
	t.Helper()
	writeServerFrame(t, server, opCompensationDelivery, args)
}

func readDeliveryAck(t *testing.T, server net.Conn) wireCommitCompensationDelivery {
	t.Helper()
	frame := readNextTestFrame(t, server)
	if frame.Op != opCommitCompensationAck {
		t.Fatalf("frame op = %v, want commit_compensation_delivery", frame.Op)
	}
	args, ok := frame.Args.(wireCommitCompensationDelivery)
	if !ok {
		t.Fatalf("ack args type = %T", frame.Args)
	}
	if args.Err != nil {
		t.Fatalf("ack carried unexpected error: %+v", args.Err)
	}
	return args
}

func expectDeliveryAck(t *testing.T, server net.Conn, id U128, seq uint64) {
	t.Helper()
	args := readDeliveryAck(t, server)
	if args.SessionID != id || args.SeqID != seq {
		t.Fatalf("ack = (session %x, seq %d), want (session %x, seq %d)",
			args.SessionID, args.SeqID, id, seq)
	}
}

func waitDeliveryTerminal(t *testing.T, c *connection) error {
	t.Helper()
	select {
	case <-c.Done():
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for connection terminal state")
	}
	return c.Err()
}

func assertProtocolViolation(t *testing.T, err error) {
	t.Helper()
	var codecErr *CodecError
	if !errors.As(err, &codecErr) {
		t.Fatalf("error = %T (%v), want *CodecError", err, err)
	}
	if codecErr.Code != codeProtocolError {
		t.Fatalf("codec error code = 0x%04x, want protocol_error 0x%04x", codecErr.Code, codeProtocolError)
	}
}

func chunkEncode(payload []byte) []byte {
	var buf bytes.Buffer
	var tmp [binary.MaxVarintLen64]byte
	n := binary.PutUvarint(tmp[:], uint64(len(payload)))
	buf.Write(tmp[:n])
	buf.Write(payload)
	return buf.Bytes()
}

type deliveredResult struct {
	compensator string
	repeats     uint64
	stored      []byte
	session     Session
}

func TestInterleavedDeliveriesAndMetadata(t *testing.T) {
	results := make(chan deliveredResult, 4)
	handler := func(comp string, repeats uint64, stored []byte, sess Session) error {
		results <- deliveredResult{
			compensator: comp,
			repeats:     repeats,
			stored:      append([]byte(nil), stored...),
			session:     sess,
		}
		return nil
	}
	clk := newManualClock()
	_, server := newDeliveryTestConnection(t, clk, nil, handler)

	idA, idB := testSessionID(301), testSessionID(302)
	origA, origB := testSessionID(1301), testSessionID(1302)

	writeDeliveryFrame(t, server, deliveryHead(idA, origA, 2, false, []byte("A0")))
	expectDeliveryAck(t, server, idA, 0)

	writeDeliveryFrame(t, server, deliveryHead(idB, origB, 0, false, []byte("B0")))
	expectDeliveryAck(t, server, idB, 0)

	writeDeliveryFrame(t, server, deliveryCont(idA, 1, false, []byte("A1")))
	expectDeliveryAck(t, server, idA, 1)

	writeDeliveryFrame(t, server, deliveryCont(idB, 1, true, []byte("B1")))
	expectDeliveryAck(t, server, idB, 1)

	// Delivery B is complete while A is still mid-stream.
	resB := waitTestChan(t, results)
	if resB.compensator != "comp" || resB.repeats != 0 || string(resB.stored) != "B0B1" {
		t.Fatalf("delivery B result = comp=%q repeats=%d stored=%q", resB.compensator, resB.repeats, resB.stored)
	}
	if resB.session.OriginalID() != origB || resB.session.Repeats() != 0 {
		t.Fatalf("delivery B session metadata: orig=%x repeats=%d", resB.session.OriginalID(), resB.session.Repeats())
	}

	writeDeliveryFrame(t, server, deliveryCont(idA, 2, true, []byte("A2")))
	expectDeliveryAck(t, server, idA, 2)

	resA := waitTestChan(t, results)
	if resA.compensator != "comp" || resA.repeats != 2 || string(resA.stored) != "A0A1A2" {
		t.Fatalf("delivery A result = comp=%q repeats=%d stored=%q", resA.compensator, resA.repeats, resA.stored)
	}
	if resA.session.OriginalID() != origA || resA.session.Repeats() != 2 {
		t.Fatalf("delivery A session metadata: orig=%x repeats=%d", resA.session.OriginalID(), resA.session.Repeats())
	}
	if got := resA.session.(*session).id; got != idA {
		t.Fatalf("delivery A handle active id = %x, want %x", got, idA)
	}
	if got := resB.session.(*session).id; got != idB {
		t.Fatalf("delivery B handle active id = %x, want %x", got, idB)
	}
}

func TestCumulativeAckOrderingAndCallbackAfterFinalAck(t *testing.T) {
	started := make(chan string, 4)
	handler := func(_ string, _ uint64, stored []byte, _ Session) error {
		started <- string(stored)
		return nil
	}
	clk := newManualClock()
	_, server := newDeliveryTestConnection(t, clk, nil, handler)
	id, orig := testSessionID(311), testSessionID(1311)

	// Head frame acknowledgement arrives before continuations are considered.
	writeDeliveryFrame(t, server, deliveryHead(id, orig, 1, false, []byte("head-")))
	expectDeliveryAck(t, server, id, 0)
	select {
	case got := <-started:
		t.Fatalf("callback started before final frame: %q", got)
	case <-time.After(40 * time.Millisecond):
	}

	// Write the final frame but do not read its ack yet. The client read loop
	// must block writing the ack and must not launch the callback.
	writeDeliveryFrame(t, server, deliveryCont(id, 1, true, []byte("tail")))
	select {
	case got := <-started:
		t.Fatalf("callback started before final ack was read on the wire: %q", got)
	case <-time.After(60 * time.Millisecond):
	}
	expectDeliveryAck(t, server, id, 1)
	got := waitTestChan(t, started)
	if got != "head-tail" {
		t.Fatalf("callback stored = %q, want head-tail", got)
	}

	// Single-frame final head follows the same ack-before-callback rule.
	id2, orig2 := testSessionID(312), testSessionID(1312)
	writeDeliveryFrame(t, server, deliveryHead(id2, orig2, 0, true, []byte("solo")))
	select {
	case got := <-started:
		t.Fatalf("single-frame callback started before final ack: %q", got)
	case <-time.After(60 * time.Millisecond):
	}
	expectDeliveryAck(t, server, id2, 0)
	if got := waitTestChan(t, started); got != "solo" {
		t.Fatalf("single-frame callback stored = %q, want solo", got)
	}
}

func TestDuplicateRetransmitsAckedWithoutAppending(t *testing.T) {
	results := make(chan deliveredResult, 4)
	handler := func(_ string, repeats uint64, stored []byte, sess Session) error {
		results <- deliveredResult{
			repeats: repeats,
			stored:  append([]byte(nil), stored...),
			session: sess,
		}
		return nil
	}
	clk := newManualClock()
	_, server := newDeliveryTestConnection(t, clk, nil, handler)
	id, orig := testSessionID(321), testSessionID(1321)

	writeDeliveryFrame(t, server, deliveryHead(id, orig, 3, false, []byte("H")))
	expectDeliveryAck(t, server, id, 0)

	writeDeliveryFrame(t, server, deliveryCont(id, 1, false, []byte("1")))
	expectDeliveryAck(t, server, id, 1)

	// Duplicate head and duplicate continuation are re-acknowledged
	// cumulatively without appending bytes.
	writeDeliveryFrame(t, server, deliveryHead(id, orig, 3, false, []byte("H")))
	expectDeliveryAck(t, server, id, 1)
	writeDeliveryFrame(t, server, deliveryCont(id, 1, false, []byte("1")))
	expectDeliveryAck(t, server, id, 1)

	writeDeliveryFrame(t, server, deliveryCont(id, 2, true, []byte("2")))
	expectDeliveryAck(t, server, id, 2)

	res := waitTestChan(t, results)
	if string(res.stored) != "H12" || res.repeats != 3 {
		t.Fatalf("delivery result = repeats %d stored %q", res.repeats, res.stored)
	}

	// A late duplicate of the final frame or head is still acknowledged and
	// does not invoke the callback a second time.
	writeDeliveryFrame(t, server, deliveryCont(id, 2, true, []byte("2")))
	expectDeliveryAck(t, server, id, 2)
	writeDeliveryFrame(t, server, deliveryHead(id, orig, 3, false, []byte("H")))
	expectDeliveryAck(t, server, id, 2)
	select {
	case extra := <-results:
		t.Fatalf("duplicate delivery invoked callback again: %+v", extra)
	case <-time.After(80 * time.Millisecond):
	}
}

func TestSlowCallbackDoesNotDelayAckOrOtherDeliveries(t *testing.T) {
	slowEntered := make(chan struct{})
	slowRelease := make(chan struct{})
	var slowOnce sync.Once
	releaseSlow := func() { slowOnce.Do(func() { close(slowRelease) }) }
	t.Cleanup(releaseSlow)

	slowDone := make(chan struct{})
	fastDone := make(chan struct{})
	handler := func(_ string, _ uint64, stored []byte, _ Session) error {
		switch string(stored) {
		case "slow":
			close(slowEntered)
			<-slowRelease
			close(slowDone)
		case "fast0fast1":
			close(fastDone)
		default:
			return fmt.Errorf("unexpected stored %q", stored)
		}
		return nil
	}
	clk := newManualClock()
	_, server := newDeliveryTestConnection(t, clk, nil, handler)
	slowID, slowOrig := testSessionID(331), testSessionID(1331)
	fastID, fastOrig := testSessionID(332), testSessionID(1332)

	writeDeliveryFrame(t, server, deliveryHead(slowID, slowOrig, 0, true, []byte("slow")))
	expectDeliveryAck(t, server, slowID, 0)
	waitTestChan(t, slowEntered)

	// Auto-pulsing is already active and continues while the callback blocks.
	clk.Advance(5 * time.Millisecond)
	pulse := readNextTestFrame(t, server)
	if pulse.Op != opPulse || pulse.Args.(wirePulse).SessionID != slowID {
		t.Fatalf("pulse during callback = %+v, want pulse for %x", pulse, slowID)
	}
	writeServerFrame(t, server, opCommitPulse, wireCommitSession{SessionID: slowID})

	// While the first callback is still blocked, the read loop must keep
	// acknowledging and dispatching the second delivery.
	writeDeliveryFrame(t, server, deliveryHead(fastID, fastOrig, 0, false, []byte("fast0")))
	expectDeliveryAck(t, server, fastID, 0)
	writeDeliveryFrame(t, server, deliveryCont(fastID, 1, true, []byte("fast1")))
	expectDeliveryAck(t, server, fastID, 1)
	waitTestChan(t, fastDone)

	// The read loop still answers protocol liveness traffic.
	writeServerFrame(t, server, opPing, wireEmpty{})
	reply := readNextTestFrame(t, server)
	if reply.Op != opCommitPing {
		t.Fatalf("reply op = %v, want commit_ping", reply.Op)
	}

	releaseSlow()
	waitTestChan(t, slowDone)
}

func TestConcurrentCallbacks(t *testing.T) {
	entered := make(chan string, 2)
	release := make(chan struct{})
	done := make(chan string, 2)
	var releaseOnce sync.Once
	releaseAll := func() { releaseOnce.Do(func() { close(release) }) }
	t.Cleanup(releaseAll)

	handler := func(_ string, _ uint64, stored []byte, _ Session) error {
		entered <- string(stored)
		<-release
		done <- string(stored)
		return nil
	}
	clk := newManualClock()
	_, server := newDeliveryTestConnection(t, clk, nil, handler)
	idA, origA := testSessionID(341), testSessionID(1341)
	idB, origB := testSessionID(342), testSessionID(1342)

	writeDeliveryFrame(t, server, deliveryHead(idA, origA, 0, true, []byte("A")))
	expectDeliveryAck(t, server, idA, 0)
	if got := waitTestChan(t, entered); got != "A" {
		t.Fatalf("first entered = %q, want A", got)
	}

	// Both callbacks must be inside the handler at the same time; if
	// callbacks were serialized this frame's callback could not enter.
	writeDeliveryFrame(t, server, deliveryHead(idB, origB, 0, true, []byte("B")))
	expectDeliveryAck(t, server, idB, 0)
	if got := waitTestChan(t, entered); got != "B" {
		t.Fatalf("second entered = %q, want B", got)
	}

	releaseAll()
	got := map[string]bool{}
	got[waitTestChan(t, done)] = true
	got[waitTestChan(t, done)] = true
	if !got["A"] || !got["B"] {
		t.Fatalf("completed callbacks = %v, want A and B", got)
	}
}

func TestCallbackReentersSDK(t *testing.T) {
	type reenterResult struct {
		appendErr error
		orig      U128
		repeats   uint64
	}
	callbackDone := make(chan reenterResult, 1)
	handler := func(_ string, repeats uint64, stored []byte, sess Session) error {
		err := sess.Append(context.Background(), []byte("from-callback"))
		callbackDone <- reenterResult{
			appendErr: err,
			orig:      sess.OriginalID(),
			repeats:   sess.Repeats(),
		}
		_ = stored
		return nil
	}
	clk := newManualClock()
	_, server := newDeliveryTestConnection(t, clk, nil, handler)
	id, orig := testSessionID(351), testSessionID(1351)

	writeDeliveryFrame(t, server, deliveryHead(id, orig, 4, true, []byte("stored")))
	expectDeliveryAck(t, server, id, 0)

	// The callback's Append re-enters the connection engine and uses the
	// active delivery session id, not the original id.
	frame := readNextTestFrame(t, server)
	if frame.Op != opAppend {
		t.Fatalf("callback frame op = %v, want append", frame.Op)
	}
	appendArgs := frame.Args.(wireAppend)
	if appendArgs.SessionID != id || string(appendArgs.Payload) != "from-callback" {
		t.Fatalf("callback append args = session %x payload %q", appendArgs.SessionID, appendArgs.Payload)
	}
	writeServerFrame(t, server, opCommitAppend, wireCommitSession{SessionID: id})

	res := waitTestChan(t, callbackDone)
	if res.appendErr != nil {
		t.Fatalf("callback Append: %v", res.appendErr)
	}
	if res.orig != orig || res.repeats != 4 {
		t.Fatalf("callback session metadata = orig %x repeats %d", res.orig, res.repeats)
	}
}

func TestCallbackExplicitCloseStopsPulse(t *testing.T) {
	clk := newManualClock()
	var mu sync.Mutex
	handlerErr := error(nil)
	callbackDone := make(chan struct{})
	handler := func(_ string, _ uint64, _ []byte, sess Session) error {
		err := sess.Close(context.Background())
		mu.Lock()
		handlerErr = err
		mu.Unlock()
		close(callbackDone)
		return nil
	}
	_, server := newDeliveryTestConnection(t, clk, nil, handler)
	id, orig := testSessionID(361), testSessionID(1361)

	writeDeliveryFrame(t, server, deliveryHead(id, orig, 0, true, []byte("data")))
	expectDeliveryAck(t, server, id, 0)

	frame := readNextTestFrame(t, server)
	if frame.Op != opCloseSession {
		t.Fatalf("callback close op = %v, want close_session", frame.Op)
	}
	if frame.Args.(wireCloseSession).SessionID != id {
		t.Fatalf("close_session id = %x, want active id %x", frame.Args.(wireCloseSession).SessionID, id)
	}
	writeServerFrame(t, server, opCommitClose, wireCommitSession{SessionID: id})
	waitTestChan(t, callbackDone)
	mu.Lock()
	err := handlerErr
	mu.Unlock()
	if err != nil {
		t.Fatalf("callback Close: %v", err)
	}

	next := readFrameAsync(server)
	clk.Advance(15 * time.Millisecond)
	expectNoTestFrame(t, next, 100*time.Millisecond)
}

func TestCallbackExplicitRepeatStopsPulse(t *testing.T) {
	clk := newManualClock()
	var mu sync.Mutex
	handlerErr := error(nil)
	callbackDone := make(chan struct{})
	handler := func(_ string, _ uint64, _ []byte, sess Session) error {
		err := sess.Repeat(context.Background(), 7)
		mu.Lock()
		handlerErr = err
		mu.Unlock()
		close(callbackDone)
		return nil
	}
	_, server := newDeliveryTestConnection(t, clk, nil, handler)
	id, orig := testSessionID(362), testSessionID(1362)

	writeDeliveryFrame(t, server, deliveryHead(id, orig, 1, true, []byte("data")))
	expectDeliveryAck(t, server, id, 0)

	frame := readNextTestFrame(t, server)
	if frame.Op != opRepeat {
		t.Fatalf("callback repeat op = %v, want repeat", frame.Op)
	}
	args := frame.Args.(wireRepeat)
	if args.SessionID != id || args.TimeoutSecs != 7 {
		t.Fatalf("repeat args = %+v", args)
	}
	writeServerFrame(t, server, opCommitRepeat, wireCommitSession{SessionID: id})
	waitTestChan(t, callbackDone)
	mu.Lock()
	err := handlerErr
	mu.Unlock()
	if err != nil {
		t.Fatalf("callback Repeat: %v", err)
	}

	next := readFrameAsync(server)
	clk.Advance(15 * time.Millisecond)
	expectNoTestFrame(t, next, 100*time.Millisecond)
}

func TestPostReturnAutoPulseSuccessAndNoImplicitDisposition(t *testing.T) {
	clk := newManualClock()
	sessionCh := make(chan Session, 1)
	callbackDone := make(chan struct{})
	handler := func(_ string, _ uint64, _ []byte, sess Session) error {
		sessionCh <- sess
		close(callbackDone)
		return nil
	}
	_, server := newDeliveryTestConnection(t, clk, nil, handler)
	id, orig := testSessionID(371), testSessionID(1371)

	writeDeliveryFrame(t, server, deliveryHead(id, orig, 0, true, []byte("data")))
	expectDeliveryAck(t, server, id, 0)
	waitTestChan(t, callbackDone)
	sess := waitTestChan(t, sessionCh)

	// Returning successfully performs no implicit close or repeat.
	next := readFrameAsync(server)
	expectNoTestFrame(t, next, 80*time.Millisecond)

	// Auto-pulsing continues after callback return.
	clk.Advance(5 * time.Millisecond)
	frame := waitTestFrame(t, next)
	if frame.Op != opPulse || frame.Args.(wirePulse).SessionID != id {
		t.Fatalf("post-return pulse = %+v, want pulse for %x", frame, id)
	}
	writeServerFrame(t, server, opCommitPulse, wireCommitSession{SessionID: id})

	// It keeps pulsing until an explicit Close completes.
	clk.Advance(5 * time.Millisecond)
	frame = readNextTestFrame(t, server)
	if frame.Op != opPulse || frame.Args.(wirePulse).SessionID != id {
		t.Fatalf("second post-return pulse = %+v, want pulse for %x", frame, id)
	}
	writeServerFrame(t, server, opCommitPulse, wireCommitSession{SessionID: id})

	closeRes := make(chan error, 1)
	go func() { closeRes <- sess.Close(context.Background()) }()
	frame = readNextTestFrame(t, server)
	if frame.Op != opCloseSession || frame.Args.(wireCloseSession).SessionID != id {
		t.Fatalf("explicit close frame = %+v", frame)
	}
	writeServerFrame(t, server, opCommitClose, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, closeRes); err != nil {
		t.Fatalf("explicit Close: %v", err)
	}

	next = readFrameAsync(server)
	clk.Advance(15 * time.Millisecond)
	expectNoTestFrame(t, next, 100*time.Millisecond)
}

func TestPostReturnAutoPulseAfterCallbackError(t *testing.T) {
	clk := newManualClock()
	callbackErr := errors.New("callback failed")
	onErrorCh := make(chan error, 4)
	sessionCh := make(chan Session, 1)
	callbackDone := make(chan struct{})
	handler := func(_ string, _ uint64, _ []byte, sess Session) error {
		sessionCh <- sess
		close(callbackDone)
		return callbackErr
	}
	_, server := newDeliveryTestConnection(t, clk, func(err error) {
		onErrorCh <- err
	}, handler)
	id, orig := testSessionID(381), testSessionID(1381)

	writeDeliveryFrame(t, server, deliveryHead(id, orig, 0, true, []byte("data")))
	expectDeliveryAck(t, server, id, 0)
	waitTestChan(t, callbackDone)
	if got := waitTestChan(t, onErrorCh); !errors.Is(got, callbackErr) {
		t.Fatalf("OnError = %v, want callback error %v", got, callbackErr)
	}
	sess := waitTestChan(t, sessionCh)

	// Callback error must not close or repeat the session.
	next := readFrameAsync(server)
	expectNoTestFrame(t, next, 80*time.Millisecond)

	// Auto-pulsing still continues after an error return.
	clk.Advance(5 * time.Millisecond)
	frame := waitTestFrame(t, next)
	if frame.Op != opPulse || frame.Args.(wirePulse).SessionID != id {
		t.Fatalf("pulse after callback error = %+v, want pulse for %x", frame, id)
	}
	writeServerFrame(t, server, opCommitPulse, wireCommitSession{SessionID: id})

	// Explicit Close still stops it.
	closeRes := make(chan error, 1)
	go func() { closeRes <- sess.Close(context.Background()) }()
	frame = readNextTestFrame(t, server)
	if frame.Op != opCloseSession || frame.Args.(wireCloseSession).SessionID != id {
		t.Fatalf("explicit close frame = %+v", frame)
	}
	writeServerFrame(t, server, opCommitClose, wireCommitSession{SessionID: id})
	if err := waitTestChan(t, closeRes); err != nil {
		t.Fatalf("explicit Close: %v", err)
	}
}

func TestCallbackPanicRecoveredAndConnectionSurvives(t *testing.T) {
	clk := newManualClock()
	onErrorCh := make(chan error, 4)
	callbackDone := make(chan struct{})
	secondDone := make(chan string, 1)
	handler := func(_ string, _ uint64, stored []byte, _ Session) error {
		switch string(stored) {
		case "panic-now":
			close(callbackDone)
			panic("boom")
		default:
			secondDone <- string(stored)
		}
		return nil
	}
	_, server := newDeliveryTestConnection(t, clk, func(err error) {
		onErrorCh <- err
	}, handler)
	id, orig := testSessionID(391), testSessionID(1391)

	writeDeliveryFrame(t, server, deliveryHead(id, orig, 0, true, []byte("panic-now")))
	expectDeliveryAck(t, server, id, 0)
	waitTestChan(t, callbackDone)
	gotErr := waitTestChan(t, onErrorCh)
	if !strings.Contains(gotErr.Error(), "boom") {
		t.Fatalf("panic error = %v, want mention of boom", gotErr)
	}

	// Connection goroutines are still alive and serve further traffic.
	writeServerFrame(t, server, opPing, wireEmpty{})
	reply := readNextTestFrame(t, server)
	if reply.Op != opCommitPing {
		t.Fatalf("ping reply op = %v, want commit_ping", reply.Op)
	}

	// A second delivery still dispatches normally.
	id2, orig2 := testSessionID(392), testSessionID(1392)
	writeDeliveryFrame(t, server, deliveryHead(id2, orig2, 0, true, []byte("ok")))
	expectDeliveryAck(t, server, id2, 0)
	if got := waitTestChan(t, secondDone); got != "ok" {
		t.Fatalf("second delivery stored = %q, want ok", got)
	}

	// Both active sessions keep pulsing after the panic.
	clk.Advance(5 * time.Millisecond)
	pulsed := map[U128]bool{}
	for i := 0; i < 2; i++ {
		frame := readNextTestFrame(t, server)
		if frame.Op != opPulse {
			t.Fatalf("frame op = %v, want pulse after recovered panic", frame.Op)
		}
		pulseID := frame.Args.(wirePulse).SessionID
		pulsed[pulseID] = true
		writeServerFrame(t, server, opCommitPulse, wireCommitSession{SessionID: pulseID})
	}
	if !pulsed[id] || !pulsed[id2] {
		t.Fatalf("pulses observed for %v, want both %x and %x", pulsed, id, id2)
	}
}

func TestDeliveryBufferOwnershipRetainedSlices(t *testing.T) {
	type retained struct {
		stored []byte
		chunks [][]byte
	}
	retainedCh := make(chan retained, 4)
	callbackDone := make(chan struct{}, 4)
	handler := func(_ string, _ uint64, stored []byte, _ Session) error {
		it := Chunks(stored)
		var chunks [][]byte
		for payload := range it.Iter() {
			chunks = append(chunks, payload)
		}
		if err := it.Err(); err != nil {
			return err
		}
		retainedCh <- retained{stored: stored, chunks: chunks}
		callbackDone <- struct{}{}
		return nil
	}
	clk := newManualClock()
	_, server := newDeliveryTestConnection(t, clk, nil, handler)

	firstStream := append(chunkEncode([]byte("first")), chunkEncode([]byte("chunk"))...)
	secondStream := append(chunkEncode([]byte("SECON")), chunkEncode([]byte("CHUNK"))...)
	if len(firstStream) != len(secondStream) {
		t.Fatal("test setup: streams must have equal length")
	}

	id1, orig1 := testSessionID(401), testSessionID(1401)
	writeDeliveryFrame(t, server, deliveryHead(id1, orig1, 0, false, firstStream[:3]))
	expectDeliveryAck(t, server, id1, 0)
	writeDeliveryFrame(t, server, deliveryCont(id1, 1, true, firstStream[3:]))
	expectDeliveryAck(t, server, id1, 1)
	waitTestChan(t, callbackDone)
	first := waitTestChan(t, retainedCh)

	// Run a second delivery with same-sized payload while the first
	// callback's retained slices must remain valid.
	id2, orig2 := testSessionID(402), testSessionID(1402)
	writeDeliveryFrame(t, server, deliveryHead(id2, orig2, 0, true, secondStream))
	expectDeliveryAck(t, server, id2, 0)
	waitTestChan(t, callbackDone)
	second := waitTestChan(t, retainedCh)

	if string(first.stored) != string(firstStream) {
		t.Fatalf("first stored buffer changed: %q, want %q", first.stored, firstStream)
	}
	if len(first.chunks) != 2 || string(first.chunks[0]) != "first" || string(first.chunks[1]) != "chunk" {
		t.Fatalf("first retained chunks = %q", first.chunks)
	}
	if string(second.stored) != string(secondStream) {
		t.Fatalf("second stored = %q, want %q", second.stored, secondStream)
	}
	if &first.stored[0] == &second.stored[0] {
		t.Fatal("two deliveries shared the same assembled buffer")
	}
	// Mutating the second callback's buffer must not affect the first.
	second.stored[0] ^= 0xff
	if string(first.stored) != string(firstStream) {
		t.Fatalf("mutating second buffer changed first: %q", first.stored)
	}
}

func TestDeliveredChunksBoundariesAndEmptyChunks(t *testing.T) {
	type iterResult struct {
		chunks [][]byte
		err    error
	}
	results := make(chan iterResult, 4)
	handler := func(_ string, _ uint64, stored []byte, _ Session) error {
		it := Chunks(stored)
		var chunks [][]byte
		for payload := range it.Iter() {
			chunks = append(chunks, append([]byte(nil), payload...))
		}
		if err := it.Err(); err != nil {
			results <- iterResult{err: err}
			return nil
		}
		results <- iterResult{chunks: chunks}
		return nil
	}
	clk := newManualClock()
	_, server := newDeliveryTestConnection(t, clk, nil, handler)

	empty := []byte{}
	big := bytes.Repeat([]byte{'z'}, 130)
	stream := append(chunkEncode(empty), chunkEncode([]byte("a"))...)
	stream = append(stream, chunkEncode(empty)...)
	stream = append(stream, chunkEncode(big)...)
	stream = append(stream, chunkEncode(empty)...)

	// Split the stream at arbitrary offsets including inside the 2-byte
	// uvarint length prefix of the 130-byte chunk.
	offsets := []int{0, 1, 2, 4, 8, len(stream)}
	id, orig := testSessionID(411), testSessionID(1411)
	for i := 0; i < len(offsets)-1; i++ {
		part := stream[offsets[i]:offsets[i+1]]
		final := i == len(offsets)-2
		if i == 0 {
			writeDeliveryFrame(t, server, deliveryHead(id, orig, 0, final, part))
		} else {
			writeDeliveryFrame(t, server, deliveryCont(id, uint64(i), final, part))
		}
		expectDeliveryAck(t, server, id, uint64(i))
	}
	res := waitTestChan(t, results)
	if res.err != nil {
		t.Fatalf("delivered chunks error: %v", res.err)
	}
	want := [][]byte{{}, []byte("a"), {}, big, {}}
	if len(res.chunks) != len(want) {
		t.Fatalf("chunks count = %d, want %d", len(res.chunks), len(want))
	}
	for i := range want {
		if !bytes.Equal(res.chunks[i], want[i]) {
			t.Fatalf("chunk %d = %q, want %q", i, res.chunks[i], want[i])
		}
	}

	// Empty stored stream yields no chunks and no error.
	id2, orig2 := testSessionID(412), testSessionID(1412)
	writeDeliveryFrame(t, server, deliveryHead(id2, orig2, 0, true, nil))
	expectDeliveryAck(t, server, id2, 0)
	res = waitTestChan(t, results)
	if res.err != nil || len(res.chunks) != 0 {
		t.Fatalf("empty stored result = chunks %d err %v", len(res.chunks), res.err)
	}
}

func TestChunksBoundariesAndMalformed(t *testing.T) {
	// Empty stream: no chunks, no error, repeated Iter stays empty.
	it := Chunks(nil)
	for chunk := range it.Iter() {
		t.Fatalf("empty stream Iter yielded %q", chunk)
	}
	if err := it.Err(); err != nil {
		t.Fatalf("empty stream Err = %v", err)
	}
	for chunk := range it.Iter() {
		t.Fatalf("empty stream second Iter yielded %q", chunk)
	}
	if err := it.Err(); err != nil {
		t.Fatalf("empty stream second Err = %v", err)
	}

	// Empty chunks at the start, middle and end with varint-width boundaries.
	chunks := [][]byte{nil, {1}, bytes.Repeat([]byte{2}, 127), bytes.Repeat([]byte{3}, 128), nil}
	var stream []byte
	for _, c := range chunks {
		stream = append(stream, chunkEncode(c)...)
	}
	it = Chunks(stream)
	i := 0
	for payload := range it.Iter() {
		if i >= len(chunks) {
			t.Fatalf("unexpected extra chunk %q", payload)
		}
		want := chunks[i]
		if !bytes.Equal(payload, want) {
			t.Fatalf("chunk %d = %q, want %q", i, payload, want)
		}
		if len(payload) > 0 && &payload[0] != &stream[chunkPayloadOffset(stream, i)] {
			t.Fatalf("chunk %d does not alias stored stream", i)
		}
		i++
	}
	if i != len(chunks) {
		t.Fatalf("got %d chunks, want %d", i, len(chunks))
	}
	if err := it.Err(); err != nil {
		t.Fatalf("Err = %v", err)
	}
	// Repeated Iter after clean EOF yields nothing.
	for chunk := range it.Iter() {
		t.Fatalf("Iter after clean EOF yielded %q", chunk)
	}
	if err := it.Err(); err != nil {
		t.Fatalf("Err after clean EOF = %v", err)
	}

	// Malformed streams report CodecError through Err, stay failed on
	// repeated Err calls, and every later Iter yields nothing.
	malformed := []struct {
		bad        []byte
		wantPrefix [][]byte
	}{
		{[]byte{0x80}, nil},       // truncated length prefix
		{[]byte{0x03, 'a'}, nil},  // truncated payload
		{[]byte{0x80, 0x80}, nil}, // truncated multi-byte prefix
		{[]byte{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01}, nil}, // overlong/overflow
		{append(chunkEncode([]byte("ok")), 0x05), [][]byte{[]byte("ok")}},               // trailing truncated chunk
	}
	for _, tc := range malformed {
		it := Chunks(tc.bad)
		var got [][]byte
		for chunk := range it.Iter() {
			got = append(got, chunk)
		}
		if len(got) != len(tc.wantPrefix) {
			t.Fatalf("malformed %x yielded %d chunks, want %d", tc.bad, len(got), len(tc.wantPrefix))
		}
		for i := range tc.wantPrefix {
			if !bytes.Equal(got[i], tc.wantPrefix[i]) {
				t.Fatalf("malformed %x chunk %d = %q, want %q", tc.bad, i, got[i], tc.wantPrefix[i])
			}
		}
		err := it.Err()
		var codecErr *CodecError
		if !errors.As(err, &codecErr) {
			t.Fatalf("malformed %x error = %T, want CodecError", tc.bad, err)
		}
		if got := it.Err(); got != err {
			t.Fatalf("malformed %x Err() = %v, want %v", tc.bad, got, err)
		}
		for chunk := range it.Iter() {
			t.Fatalf("malformed %x Iter after error yielded %q", tc.bad, chunk)
		}
		if got := it.Err(); got != err {
			t.Fatalf("malformed %x Err() after Iter = %v, want %v", tc.bad, got, err)
		}
	}
}

// chunkPayloadOffset returns the byte offset of chunk i's payload in stream.
func chunkPayloadOffset(stream []byte, i int) int {
	off := 0
	for j := 0; ; j++ {
		n, width := binary.Uvarint(stream[off:])
		if j == i {
			return off + width
		}
		off += width + int(n)
	}
}

func TestConnectDirectDeliveryRegistration(t *testing.T) {
	results := make(chan deliveredResult, 1)
	opts := pulseTestOptions(newManualClock())
	opts.CompensatorName = "direct-comp"
	opts.Compensator = func(comp string, repeats uint64, stored []byte, sess Session) error {
		results <- deliveredResult{
			compensator: comp,
			repeats:     repeats,
			stored:      append([]byte(nil), stored...),
			session:     sess,
		}
		return nil
	}
	_, server := connectTestCreator(t, opts, nil)
	id, orig := testSessionID(431), testSessionID(1431)
	writeDeliveryFrame(t, server, deliveryHead(id, orig, 2, true, []byte("direct")))
	expectDeliveryAck(t, server, id, 0)
	res := waitTestChan(t, results)
	if res.compensator != "direct-comp" || res.repeats != 2 || string(res.stored) != "direct" {
		t.Fatalf("direct delivery result = comp=%q repeats=%d stored=%q", res.compensator, res.repeats, res.stored)
	}
	if res.session.OriginalID() != orig || res.session.Repeats() != 2 {
		t.Fatalf("direct delivered session metadata: orig=%x repeats=%d", res.session.OriginalID(), res.session.Repeats())
	}
}

func TestConnectionSetCompensatorAfterConnect(t *testing.T) {
	results := make(chan deliveredResult, 1)
	opts := pulseTestOptions(newManualClock())
	opts.CompensatorName = "direct-comp"
	conn, server := connectTestCreator(t, opts, nil)

	callbackErr := errors.New("first callback")
	if err := conn.SetCompensator(func(string, uint64, []byte, Session) error {
		return callbackErr
	}); err != nil {
		t.Fatalf("SetCompensator: %v", err)
	}
	if err := conn.SetCompensator(func(comp string, repeats uint64, stored []byte, sess Session) error {
		results <- deliveredResult{
			compensator: comp,
			repeats:     repeats,
			stored:      append([]byte(nil), stored...),
			session:     sess,
		}
		return nil
	}); err != nil {
		t.Fatalf("SetCompensator replacement: %v", err)
	}

	id, orig := testSessionID(432), testSessionID(1432)
	writeDeliveryFrame(t, server, deliveryHead(id, orig, 4, true, []byte("late")))
	expectDeliveryAck(t, server, id, 0)
	res := waitTestChan(t, results)
	if res.compensator != "direct-comp" || res.repeats != 4 || string(res.stored) != "late" {
		t.Fatalf("delivery result = comp=%q repeats=%d stored=%q", res.compensator, res.repeats, res.stored)
	}
	if res.session.OriginalID() != orig || res.session.Repeats() != 4 {
		t.Fatalf("delivered session metadata: orig=%x repeats=%d", res.session.OriginalID(), res.session.Repeats())
	}
}

func TestConnectionSetCompensatorValidation(t *testing.T) {
	creatorOnly, _ := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)
	noop := func(string, uint64, []byte, Session) error { return nil }
	if err := creatorOnly.SetCompensator(noop); err == nil {
		t.Fatal("SetCompensator on creator-only connection returned nil error")
	} else {
		var local *LocalError
		if !errors.As(err, &local) {
			t.Fatalf("creator-only SetCompensator error = %T (%v), want *LocalError", err, err)
		}
	}

	opts := pulseTestOptions(newManualClock())
	opts.CompensatorName = "direct-comp"
	named, _ := connectTestCreator(t, opts, nil)
	if err := named.SetCompensator(nil); err == nil {
		t.Fatal("SetCompensator(nil) returned nil error")
	} else {
		var local *LocalError
		if !errors.As(err, &local) {
			t.Fatalf("nil callback error = %T (%v), want *LocalError", err, err)
		}
	}
	if err := named.Close(context.Background()); err != nil {
		t.Fatalf("Close: %v", err)
	}
	if err := named.SetCompensator(noop); !errors.Is(err, errClosed) {
		t.Fatalf("SetCompensator after Close = %v, want closed sentinel", err)
	}
}

func TestDeliveryProtocolViolations(t *testing.T) {
	newViolationCase := func(t *testing.T, setup func(t *testing.T, c *connection, server net.Conn), handler Compensator) (*connection, net.Conn) {
		t.Helper()
		clk := newManualClock()
		c, server := newDeliveryTestConnection(t, clk, nil, handler)
		setup(t, c, server)
		err := waitDeliveryTerminal(t, c)
		assertProtocolViolation(t, err)
		return c, server
	}

	t.Run("continuation before head", func(t *testing.T) {
		calls := make(chan struct{}, 1)
		handler := func(string, uint64, []byte, Session) error { calls <- struct{}{}; return nil }
		newViolationCase(t, func(t *testing.T, c *connection, server net.Conn) {
			id := testSessionID(421)
			writeDeliveryFrame(t, server, deliveryCont(id, 1, true, []byte("x")))
		}, handler)
		select {
		case <-calls:
			t.Fatal("callback ran on protocol violation")
		default:
		}
	})

	t.Run("continuation sequence zero", func(t *testing.T) {
		handler := func(string, uint64, []byte, Session) error { return nil }
		newViolationCase(t, func(t *testing.T, c *connection, server net.Conn) {
			id, orig := testSessionID(422), testSessionID(1422)
			writeDeliveryFrame(t, server, deliveryHead(id, orig, 0, false, []byte("h")))
			expectDeliveryAck(t, server, id, 0)
			writeDeliveryFrame(t, server, deliveryCont(id, 0, false, []byte("bad")))
		}, handler)
	})

	t.Run("sequence gap", func(t *testing.T) {
		handler := func(string, uint64, []byte, Session) error { return nil }
		newViolationCase(t, func(t *testing.T, c *connection, server net.Conn) {
			id, orig := testSessionID(423), testSessionID(1423)
			writeDeliveryFrame(t, server, deliveryHead(id, orig, 0, false, []byte("h")))
			expectDeliveryAck(t, server, id, 0)
			writeDeliveryFrame(t, server, deliveryCont(id, 2, true, []byte("gap")))
		}, handler)
	})

	t.Run("conflicting head metadata", func(t *testing.T) {
		handler := func(string, uint64, []byte, Session) error { return nil }
		newViolationCase(t, func(t *testing.T, c *connection, server net.Conn) {
			id, orig := testSessionID(424), testSessionID(1424)
			writeDeliveryFrame(t, server, deliveryHead(id, orig, 0, false, []byte("h")))
			expectDeliveryAck(t, server, id, 0)
			writeDeliveryFrame(t, server, deliveryHead(id, testSessionID(9999), 0, false, []byte("h")))
		}, handler)
	})

	t.Run("no compensator registered", func(t *testing.T) {
		clk := newManualClock()
		c, server := newDeliveryTestConnection(t, clk, nil, nil)
		writeDeliveryFrame(t, server, deliveryHead(testSessionID(425), testSessionID(1425), 0, true, []byte("x")))
		err := waitDeliveryTerminal(t, c)
		assertProtocolViolation(t, err)
	})
}
