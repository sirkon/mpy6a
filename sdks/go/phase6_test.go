package mpy6a

import (
	"context"
	"errors"
	"fmt"
	"net"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type countingCloseConn struct {
	net.Conn
	closes atomic.Int32
}

func (c *countingCloseConn) Close() error {
	c.closes.Add(1)
	return c.Conn.Close()
}

func TestConnectFailureClosesSocketOnce(t *testing.T) {
	cases := []struct {
		name   string
		server func(net.Conn)
	}{
		{
			name: "eof after handshake",
			server: func(nc net.Conn) {
				_, _ = readDecodedFrame(nc)
				_ = nc.Close()
			},
		},
		{
			name: "malformed reply",
			server: func(nc net.Conn) {
				if _, err := readDecodedFrame(nc); err != nil {
					return
				}
				// Declared length 2 with a truncated u16 version argument.
				_ = writeAll(nc, []byte{2, 0, byte(opHandshakeResult), 0})
			},
		},
		{
			name: "wrong reply op",
			server: func(nc net.Conn) {
				if _, err := readDecodedFrame(nc); err != nil {
					return
				}
				frame, err := encodeFrame(opPing, wireEmpty{})
				if err == nil {
					_ = writeAll(nc, frame)
				}
			},
		},
		{
			name: "handshake refusal",
			server: func(nc net.Conn) {
				if _, err := readDecodedFrame(nc); err != nil {
					return
				}
				frame, err := encodeFrame(opHandshakeResult, wireHandshakeResult{
					Err: &wireCommitError{Code: codeNotAccepting, Description: "not_accepting"},
				})
				if err == nil {
					_ = writeAll(nc, frame)
				}
			},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			clientEnd, serverEnd := net.Pipe()
			counted := &countingCloseConn{Conn: clientEnd}
			m := &clientManager{dial: func(context.Context, string, string) (net.Conn, error) {
				return counted, nil
			}}
			serverDone := make(chan struct{})
			go func() {
				defer close(serverDone)
				defer serverEnd.Close()
				tc.server(serverEnd)
			}()
			creator, err := m.Connect(context.Background(), validConnectOptions(), validEndpoint(), nil)
			if creator != nil {
				t.Fatal("Connect returned a creator on failed handshake")
			}
			if err == nil {
				t.Fatal("Connect returned nil error")
			}
			waitTestChan(t, serverDone)
			// Allow the deferred Close in Connect to run.
			deadline := time.Now().Add(2 * time.Second)
			for counted.closes.Load() == 0 {
				if time.Now().After(deadline) {
					t.Fatal("client socket was never closed on failed handshake")
				}
				time.Sleep(time.Millisecond)
			}
			time.Sleep(20 * time.Millisecond)
			if got := counted.closes.Load(); got != 1 {
				t.Fatalf("socket Close calls = %d, want 1", got)
			}
		})
	}
}

func TestCreatorCloseCancellationDuringClose(t *testing.T) {
	clientEnd, serverEnd := net.Pipe()
	m := &clientManager{dial: func(context.Context, string, string) (net.Conn, error) {
		return clientEnd, nil
	}}
	release := make(chan struct{})
	serverDone := make(chan struct{})
	go func() {
		defer close(serverDone)
		defer serverEnd.Close()
		if _, err := readDecodedFrame(serverEnd); err != nil {
			return
		}
		reply := mustEncodeTestFrame(t, opHandshakeResult, wireHandshakeResult{
			IndexID:             0,
			NumIndexes:          1,
			ShardPingTimeoutS:   9,
			ShardPulseTimeoutMs: 2001,
		})
		if err := writeAll(serverEnd, reply); err != nil {
			return
		}
		// Deliberately do not read close_conn so the best-effort send blocks.
		<-release
	}()
	opts := pulseTestOptions(newManualClock())
	creator, err := m.Connect(context.Background(), opts, validEndpoint(), nil)
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if err := creator.Close(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("Close = %v, want context.DeadlineExceeded", err)
	}
	// Shutdown continues in the background and settles on the closed sentinel.
	deadline := time.Now().Add(2 * time.Second)
	for {
		if err := creator.Err(); err != nil {
			if !errors.Is(err, errClosed) {
				t.Fatalf("Err after cancelled Close = %v, want closed sentinel", err)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("connection did not close after cancelled Close")
		}
		time.Sleep(time.Millisecond)
	}
	close(release)
	waitTestChan(t, serverDone)
	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("subsequent Close: %v", err)
	}
}

func TestUnknownProtocolCodeOnSessionOperation(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)
	id := testSessionID(601)
	sess := createTestSession(t, creator, server, "comp", id)

	res := make(chan error, 1)
	go func() { res <- sess.Append(context.Background(), []byte("payload")) }()
	frame := readNextTestFrame(t, server)
	if frame.Op != opAppend {
		t.Fatalf("op = %v, want append", frame.Op)
	}
	writeServerFrame(t, server, opCommitAppend, wireCommitSession{
		SessionID: id,
		Err:       &wireCommitError{Code: 0x8888, Description: "mystery code"},
	})
	err := waitTestChan(t, res)
	var proto *ProtocolError
	if !errors.As(err, &proto) {
		t.Fatalf("error = %T (%v), want *ProtocolError", err, err)
	}
	if proto.Code != 0x8888 || proto.Description != "mystery code" || proto.Repeatable || proto.Closes {
		t.Fatalf("unknown protocol error = %+v", proto)
	}
	if !errors.Is(err, proto) {
		t.Fatal("errors.Is failed for unknown protocol error")
	}
	wrapped := fmt.Errorf("operation failed: %w", err)
	var wrappedProto *ProtocolError
	if !errors.As(wrapped, &wrappedProto) || wrappedProto.Code != 0x8888 {
		t.Fatalf("errors.As through wrap failed: %T %v", wrapped, wrapped)
	}
	if !strings.Contains(err.Error(), "8888") || !strings.Contains(err.Error(), "mystery code") {
		t.Fatalf("unknown protocol error message = %q", err.Error())
	}
}

func TestPostWriteCancelledRepeatLateCommitStopsPulse(t *testing.T) {
	clk := newManualClock()
	creator, server := connectTestCreator(t, pulseTestOptions(clk), clk)
	id := testSessionID(602)
	sess := createTestSession(t, creator, server, "comp", id)

	ctx, cancel := context.WithCancel(context.Background())
	res := make(chan error, 1)
	go func() { res <- sess.Repeat(ctx, 9) }()
	frame := readNextTestFrame(t, server)
	if frame.Op != opRepeat || frame.Args.(wireRepeat).TimeoutSecs != 9 {
		t.Fatalf("repeat frame = %+v", frame)
	}
	cancel()
	if err := waitTestChan(t, res); !errors.Is(err, context.Canceled) {
		t.Fatalf("post-write cancelled repeat = %v, want context.Canceled", err)
	}
	writeServerFrame(t, server, opCommitRepeat, wireCommitSession{SessionID: id})

	impl := sess.(*session)
	deadline := time.Now().Add(2 * time.Second)
	for len(impl.sem) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("serializer was not released after late repeat commit")
		}
		time.Sleep(time.Millisecond)
	}
	next := readFrameAsync(server)
	clk.Advance(20 * time.Millisecond)
	expectNoTestFrame(t, next, 100*time.Millisecond)
}

func TestCancelledMutationConnectionFailureReleasesSerializer(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)
	id := testSessionID(603)
	sess := createTestSession(t, creator, server, "comp", id)

	ctx, cancel := context.WithCancel(context.Background())
	res := make(chan error, 1)
	go func() { res <- sess.Append(ctx, []byte("pending")) }()
	if frame := readNextTestFrame(t, server); frame.Op != opAppend {
		t.Fatalf("op = %v, want append", frame.Op)
	}
	cancel()
	if err := waitTestChan(t, res); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled append = %v, want context.Canceled", err)
	}
	_ = server.Close()
	term := creator.Err()
	deadline := time.Now().Add(2 * time.Second)
	for term == nil {
		if time.Now().After(deadline) {
			t.Fatal("connection did not fail")
		}
		time.Sleep(time.Millisecond)
		term = creator.Err()
	}
	// The drain task releases the serializer and the next operation returns the
	// terminal connection error instead of hanging.
	if err := sess.Append(context.Background(), []byte("after")); err != term {
		t.Fatalf("append after connection failure = %v, want %v", err, term)
	}
	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("Close: %v", err)
	}
}

func TestCancelledCreateConnectionFailureCleanupJoined(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)
	ctx, cancel := context.WithCancel(context.Background())
	resCh := make(chan sessionResult, 1)
	go func() {
		s, err := creator.Create(ctx, "comp", []byte("orphan"))
		resCh <- sessionResult{session: s, err: err}
	}()
	if frame := readNextTestFrame(t, server); frame.Op != opCreate {
		t.Fatalf("op = %v, want create", frame.Op)
	}
	cancel()
	res := waitTestChan(t, resCh)
	if res.session != nil || !errors.Is(res.err, context.Canceled) {
		t.Fatalf("cancelled create = (%v, %v)", res.session, res.err)
	}
	// Connection loss before the create commits must release the cleanup task.
	_ = server.Close()
	deadline := time.Now().Add(2 * time.Second)
	for creator.Err() == nil {
		if time.Now().After(deadline) {
			t.Fatal("connection did not fail")
		}
		time.Sleep(time.Millisecond)
	}
	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("Close: %v", err)
	}
}

func TestListenerCloseFromDeliveryCallbackReentrant(t *testing.T) {
	l := listenForTest(t, ListenOptions{Compensators: []string{"compA"}}, testHandler(nil), nil)
	closeErrCh := make(chan error, 1)
	afterErrCh := make(chan error, 1)
	handler := func(_ string, _ uint64, _ []byte, sess Session) error {
		err := l.Close(context.Background())
		closeErrCh <- err
		afterErrCh <- sess.Append(context.Background(), []byte("after-close"))
		return nil
	}
	l.opts.Compensator = handler
	nc := dialListener(t, l.Addr())
	res := sendReverseGreeting(t, nc, validReverseRequest("compA"))
	if res.Err != nil {
		t.Fatalf("reverse handshake: %+v", res.Err)
	}
	id, orig := testSessionID(604), testSessionID(1604)
	writeDeliveryFrame(t, nc, deliveryHead(id, orig, 0, true, chunkEncode([]byte("x"))))
	expectDeliveryAck(t, nc, id, 0)
	if err := waitTestChan(t, closeErrCh); err != nil {
		t.Fatalf("Close from callback: %v", err)
	}
	if err := waitTestChan(t, afterErrCh); err == nil {
		t.Fatal("session operation succeeded after listener close")
	} else {
		var local *LocalError
		if !errors.As(err, &local) {
			t.Fatalf("post-close session error = %T (%v), want *LocalError", err, err)
		}
	}
}

func TestCreatorOnErrorReentrantClose(t *testing.T) {
	opts := pulseTestOptions(newManualClock())
	opts.CompensatorName = "compA"
	callbackErr := errors.New("callback failed")
	opts.Compensator = func(string, uint64, []byte, Session) error {
		return callbackErr
	}
	onErrorCh := make(chan error, 1)
	var creator SessionCreator
	var once sync.Once
	opts.OnError = func(err error) {
		once.Do(func() {
			onErrorCh <- err
			_ = creator.Close(context.Background())
		})
	}
	var server net.Conn
	creator, server = connectTestCreator(t, opts, nil)
	id, orig := testSessionID(605), testSessionID(1605)
	writeDeliveryFrame(t, server, deliveryHead(id, orig, 0, true, chunkEncode([]byte("x"))))
	expectDeliveryAck(t, server, id, 0)
	got := waitTestChan(t, onErrorCh)
	if !errors.Is(got, callbackErr) {
		t.Fatalf("OnError = %v, want %v", got, callbackErr)
	}
	deadline := time.Now().Add(2 * time.Second)
	for creator.Err() == nil {
		if time.Now().After(deadline) {
			t.Fatal("creator did not close from OnError callback")
		}
		time.Sleep(time.Millisecond)
	}
	if err := creator.Err(); !errors.Is(err, errClosed) {
		t.Fatalf("creator.Err() = %v, want closed sentinel", err)
	}
}

func TestListenerOnErrorReentrantClose(t *testing.T) {
	panicCh := make(chan error, 1)
	opts := ListenOptions{
		Compensators: []string{"compA"},
		Runtime:      RuntimeConfig{Clock: newManualClock()},
		Compensator: func(string, uint64, []byte, Session) error {
			panic("listener callback boom")
		},
	}
	l := listenForTest(t, opts, opts.Compensator, nil)
	l.opts.OnError = func(err error) {
		panicCh <- err
		_ = l.Close(context.Background())
	}
	nc := dialListener(t, l.Addr())
	res := sendReverseGreeting(t, nc, validReverseRequest("compA"))
	if res.Err != nil {
		t.Fatalf("reverse handshake: %+v", res.Err)
	}
	id, orig := testSessionID(606), testSessionID(1606)
	writeDeliveryFrame(t, nc, deliveryHead(id, orig, 0, true, chunkEncode([]byte("x"))))
	expectDeliveryAck(t, nc, id, 0)
	got := waitTestChan(t, panicCh)
	if !strings.Contains(got.Error(), "listener callback boom") {
		t.Fatalf("OnError panic report = %v", got)
	}
	if err := l.Close(context.Background()); err != nil {
		t.Fatalf("Close after OnError reentrant close: %v", err)
	}
}

// stressFrameServer answers client requests for the concurrency stress test.
// Writes go through a dedicated writer goroutine so the synchronous net.Pipe
// read loop never blocks while the client's read loop is writing a frame.
type stressFrameServer struct {
	conn    net.Conn
	out     chan []byte
	done    chan struct{}
	written chan struct{}
	nextID  atomic.Uint64
}

func newStressFrameServer(conn net.Conn) *stressFrameServer {
	return &stressFrameServer{
		conn:    conn,
		out:     make(chan []byte, 128),
		done:    make(chan struct{}),
		written: make(chan struct{}),
	}
}

func (s *stressFrameServer) send(op wireOp, args wireArgs) error {
	frame, err := encodeFrame(op, args)
	if err != nil {
		return err
	}
	select {
	case s.out <- frame:
		return nil
	case <-s.done:
		return errors.New("stress server closed")
	}
}

func (s *stressFrameServer) writer() {
	defer close(s.written)
	for {
		select {
		case frame := <-s.out:
			if err := writeAll(s.conn, frame); err != nil {
				return
			}
		case <-s.done:
			return
		}
	}
}

func (s *stressFrameServer) run() {
	go s.writer()
	defer close(s.done)
	for {
		frame, err := readDecodedFrame(s.conn)
		if err != nil {
			return
		}
		switch frame.Op {
		case opCreate:
			a := frame.Args.(wireCreate)
			id := testSessionID(int(s.nextID.Add(1)) + 500)
			_ = s.send(opCommitCreate, wireCommitCreate{CorrelationID: a.CorrelationID, SessionID: id})
		case opAppend:
			a := frame.Args.(wireAppend)
			_ = s.send(opCommitAppend, wireCommitSession{SessionID: a.SessionID})
		case opOverwrite:
			a := frame.Args.(wireOverwrite)
			_ = s.send(opCommitOverwrite, wireCommitSession{SessionID: a.SessionID})
		case opCloseSession:
			a := frame.Args.(wireCloseSession)
			_ = s.send(opCommitClose, wireCommitSession{SessionID: a.SessionID})
		case opRepeat:
			a := frame.Args.(wireRepeat)
			_ = s.send(opCommitRepeat, wireCommitSession{SessionID: a.SessionID})
		case opPulse:
			a := frame.Args.(wirePulse)
			_ = s.send(opCommitPulse, wireCommitSession{SessionID: a.SessionID})
		case opPing:
			_ = s.send(opCommitPing, wireEmpty{})
		case opCloseConn:
			return
		case opCommitCompensationAck, opBusy, opCommitPing:
			// No reply.
		}
	}
}

func TestStressConcurrentSessionsCallbacksBusyAndClose(t *testing.T) {
	clk := newManualClock()
	opts := pulseTestOptions(clk)
	opts.Runtime.ClientPingTimeoutS = 60
	opts.CompensatorName = "compA"

	var errMu sync.Mutex
	var recorded []error
	record := func(err error) {
		if err == nil {
			return
		}
		errMu.Lock()
		recorded = append(recorded, err)
		errMu.Unlock()
	}

	var callbackWG sync.WaitGroup
	opts.Compensator = func(comp string, repeats uint64, stored []byte, sess Session) error {
		defer callbackWG.Done()
		if comp != "compA" {
			record(fmt.Errorf("callback compensator = %q", comp))
		}
		if err := sess.Append(context.Background(), []byte("cb-"+string(stored))); err != nil {
			record(err)
			return nil
		}
		if len(stored)%3 == 0 {
			if err := sess.Repeat(context.Background(), 2); err != nil {
				record(err)
			}
		}
		return nil
	}

	creator, server := connectTestCreator(t, opts, clk)
	srv := newStressFrameServer(server)
	go srv.run()

	stopAdvance := make(chan struct{})
	var advWG sync.WaitGroup
	advWG.Add(1)
	go func() {
		defer advWG.Done()
		for {
			select {
			case <-stopAdvance:
				return
			default:
				clk.Advance(5 * time.Millisecond)
				time.Sleep(time.Millisecond)
			}
		}
	}()

	const numSessions = 10
	const opsPerSession = 8
	var sessionWG sync.WaitGroup
	for i := 0; i < numSessions; i++ {
		sessionWG.Add(1)
		go func(i int) {
			defer sessionWG.Done()
			sess, err := creator.Create(context.Background(), "compA", []byte(fmt.Sprintf("init-%d", i)))
			if err != nil {
				record(err)
				return
			}
			for j := 0; j < opsPerSession; j++ {
				if j%2 == 0 {
					err = sess.Append(context.Background(), []byte(fmt.Sprintf("s%d-%d", i, j)))
				} else {
					err = sess.Overwrite(context.Background(), []byte(fmt.Sprintf("o%d-%d", i, j)))
				}
				if err != nil {
					record(err)
					return
				}
			}
			switch i % 4 {
			case 0:
				record(sess.Close(context.Background()))
			case 1:
				record(sess.Repeat(context.Background(), 3))
			}
		}(i)
	}

	var busyWG sync.WaitGroup
	busyWG.Add(1)
	go func() {
		defer busyWG.Done()
		for i := 0; i < 60; i++ {
			record(creator.ReportBusy(0.25, 0.5, 0.75, BusyForce(i%4)))
		}
	}()

	const numDeliveries = 8
	callbackWG.Add(numDeliveries)
	for i := 0; i < numDeliveries; i++ {
		id := testSessionID(1700 + i)
		orig := testSessionID(2700 + i)
		stored := chunkEncode([]byte(fmt.Sprintf("delivery-%d", i)))
		if err := srv.send(opCompensationDelivery, deliveryHead(id, orig, uint64(i), true, stored)); err != nil {
			callbackWG.Done()
			record(err)
		}
	}

	sessionWG.Wait()
	busyWG.Wait()
	callbackDone := make(chan struct{})
	go func() { callbackWG.Wait(); close(callbackDone) }()
	select {
	case <-callbackDone:
	case <-time.After(2 * time.Second):
		errMu.Lock()
		snapshot := append([]error(nil), recorded...)
		errMu.Unlock()
		t.Fatalf("callbacks did not complete; creator.Err=%v srvDone=%v errs=%v", creator.Err(), isClosed(srv.done), snapshot)
	}
	close(stopAdvance)
	advWG.Wait()

	errMu.Lock()
	errs := append([]error(nil), recorded...)
	errMu.Unlock()
	if len(errs) > 0 {
		t.Fatalf("stress operations failed: %v", errs)
	}

	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("Close: %v", err)
	}
	select {
	case <-srv.done:
	case <-time.After(3 * time.Second):
		t.Fatal("stress server did not observe close_conn")
	}
	select {
	case <-srv.written:
	case <-time.After(3 * time.Second):
		t.Fatal("stress server writer did not stop")
	}
}

func TestStressConnectionFailureConcurrentOperations(t *testing.T) {
	creator, server := connectTestCreator(t, pulseTestOptions(newManualClock()), nil)
	id := testSessionID(700)
	sess := createTestSession(t, creator, server, "comp", id)

	const appenders = 16
	const creators = 6
	errs := make(chan error, appenders+creators)
	for i := 0; i < appenders; i++ {
		go func(i int) {
			errs <- sess.Append(context.Background(), []byte(fmt.Sprintf("a%d", i)))
		}(i)
	}
	// Wait for one append frame so at least one operation is in flight before
	// the connection disappears.
	if frame := readNextTestFrame(t, server); frame.Op != opAppend {
		t.Fatalf("first op = %v, want append", frame.Op)
	}
	for i := 0; i < creators; i++ {
		go func(i int) {
			_, err := creator.Create(context.Background(), "comp", []byte(fmt.Sprintf("c%d", i)))
			errs <- err
		}(i)
	}
	// Give pending registrations a moment to queue.
	time.Sleep(10 * time.Millisecond)
	_ = server.Close()
	term := waitTerminalError(t, creator)

	for i := 0; i < appenders+creators; i++ {
		err := waitTestChan(t, errs)
		if err == nil {
			t.Fatalf("operation %d succeeded after connection failure", i)
		}
		if err != term {
			t.Fatalf("operation %d error = %v, want terminal %v", i, err, term)
		}
	}
	if _, err := creator.Create(context.Background(), "comp", nil); err != term {
		t.Fatalf("Create after failure = %v, want %v", err, term)
	}
	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("Close: %v", err)
	}
}

func isClosed(ch <-chan struct{}) bool {
	select {
	case <-ch:
		return true
	default:
		return false
	}
}

func waitTerminalError(t *testing.T, creator SessionCreator) error {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if err := creator.Err(); err != nil {
			return err
		}
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for terminal connection error")
		}
		time.Sleep(time.Millisecond)
	}
}

func TestStressListenerBusyAndCloseConcurrent(t *testing.T) {
	l := listenForTest(t, ListenOptions{Compensators: []string{"compA"}}, testHandler(nil), nil)
	const numConns = 4
	for i := 0; i < numConns; i++ {
		nc := dialListener(t, l.Addr())
		res := sendReverseGreeting(t, nc, validReverseRequest("compA"))
		if res.Err != nil {
			t.Fatalf("reverse handshake %d: %+v", i, res.Err)
		}
		go func(nc net.Conn) {
			for {
				if _, err := readDecodedFrame(nc); err != nil {
					return
				}
			}
		}(nc)
	}
	stop := make(chan struct{})
	var wg sync.WaitGroup
	errCh := make(chan error, 16)
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				select {
				case <-stop:
					return
				default:
				}
				if err := l.ReportBusy(0.1, 0.2, 0.3, BusyForce(0)); err != nil {
					var local *LocalError
					if !errors.As(err, &local) {
						select {
						case errCh <- err:
						default:
						}
					}
					return
				}
			}
		}()
	}
	time.Sleep(20 * time.Millisecond)
	closeDone := make(chan error, 1)
	go func() { closeDone <- l.Close(context.Background()) }()
	if err := waitTestChan(t, closeDone); err != nil {
		t.Fatalf("Close: %v", err)
	}
	close(stop)
	wg.Wait()
	select {
	case err := <-errCh:
		t.Fatalf("unexpected ReportBusy error during close: %T %v", err, err)
	default:
	}
}

func TestRepeatedConnectCloseNoLeaks(t *testing.T) {
	runtime.GC()
	baseline := runtime.NumGoroutine()

	for cycle := 0; cycle < 40; cycle++ {
		clk := newManualClock()
		clientEnd, serverEnd := net.Pipe()
		m := &clientManager{dial: func(context.Context, string, string) (net.Conn, error) {
			return clientEnd, nil
		}}
		opts := pulseTestOptions(clk)
		opts.Runtime.Clock = clk
		serverDone := make(chan struct{})
		go func() {
			defer close(serverDone)
			defer serverEnd.Close()
			if _, err := readDecodedFrame(serverEnd); err != nil {
				return
			}
			reply := mustEncodeTestFrame(t, opHandshakeResult, wireHandshakeResult{
				IndexID:             0,
				NumIndexes:          1,
				ShardPingTimeoutS:   9,
				ShardPulseTimeoutMs: 2001,
			})
			if err := writeAll(serverEnd, reply); err != nil {
				return
			}
			for {
				frame, err := readDecodedFrame(serverEnd)
				if err != nil {
					return
				}
				switch frame.Op {
				case opCreate:
					a := frame.Args.(wireCreate)
					resp := mustEncodeTestFrame(t, opCommitCreate, wireCommitCreate{
						CorrelationID: a.CorrelationID,
						SessionID:     testSessionID(1800 + cycle),
					})
					if err := writeAll(serverEnd, resp); err != nil {
						return
					}
				case opPulse:
					a := frame.Args.(wirePulse)
					resp := mustEncodeTestFrame(t, opCommitPulse, wireCommitSession{SessionID: a.SessionID})
					if err := writeAll(serverEnd, resp); err != nil {
						return
					}
				case opCloseConn:
					return
				}
			}
		}()
		creator, err := m.Connect(context.Background(), opts, validEndpoint(), nil)
		if err != nil {
			_ = serverEnd.Close()
			t.Fatalf("cycle %d Connect: %v", cycle, err)
		}
		if _, err := creator.Create(context.Background(), "comp", []byte("x")); err != nil {
			_ = serverEnd.Close()
			t.Fatalf("cycle %d Create: %v", cycle, err)
		}
		if err := creator.Close(context.Background()); err != nil {
			_ = serverEnd.Close()
			t.Fatalf("cycle %d Close: %v", cycle, err)
		}
		waitTestChan(t, serverDone)
		if active := clk.activeTimers(); active != 0 {
			t.Fatalf("cycle %d active timers after Close = %d, want 0", cycle, active)
		}
	}
	waitGoroutinesAtMost(t, baseline+3)
}

func TestRepeatedListenerCloseNoLeaks(t *testing.T) {
	runtime.GC()
	baseline := runtime.NumGoroutine()

	for cycle := 0; cycle < 15; cycle++ {
		clk := newManualClock()
		delivered := make(chan struct{}, 1)
		handler := func(string, uint64, []byte, Session) error {
			delivered <- struct{}{}
			return nil
		}
		opts := ListenOptions{
			Compensators: []string{"compA"},
			Compensator:  handler,
			Runtime:      RuntimeConfig{Clock: clk},
		}
		l, err := (&clientManager{}).Listen(context.Background(), opts, Endpoint{Host: "127.0.0.1", Port: 0})
		if err != nil {
			t.Fatalf("cycle %d Listen: %v", cycle, err)
		}
		nc := dialListener(t, l.Addr())
		res := sendReverseGreeting(t, nc, validReverseRequest("compA"))
		if res.Err != nil {
			_ = l.Close(context.Background())
			t.Fatalf("cycle %d reverse handshake: %+v", cycle, res.Err)
		}
		id, orig := testSessionID(1900+cycle), testSessionID(2900+cycle)
		writeDeliveryFrame(t, nc, deliveryHead(id, orig, 0, true, chunkEncode([]byte("x"))))
		expectDeliveryAck(t, nc, id, 0)
		waitTestChan(t, delivered)

		// A pending greeting connection exercises the handshake watcher timer.
		pending := dialListener(t, l.Addr())
		if err := l.Close(context.Background()); err != nil {
			_ = pending.Close()
			t.Fatalf("cycle %d Close: %v", cycle, err)
		}
		_ = pending.Close()
		_ = nc.Close()
		if active := clk.activeTimers(); active != 0 {
			t.Fatalf("cycle %d active timers after Close = %d, want 0", cycle, active)
		}
	}
	waitGoroutinesAtMost(t, baseline+4)
}

func waitGoroutinesAtMost(t *testing.T, limit int) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for {
		runtime.GC()
		if n := runtime.NumGoroutine(); n <= limit {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("goroutine leak: have %d, want <= %d", runtime.NumGoroutine(), limit)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestConnectDialDeadlineStopsTimerAndTimesOut(t *testing.T) {
	clk := newManualClock()
	dialStarted := make(chan struct{})
	var calls atomic.Int32
	m := &clientManager{dial: func(ctx context.Context, network, address string) (net.Conn, error) {
		calls.Add(1)
		close(dialStarted)
		<-ctx.Done()
		return nil, ctx.Err()
	}}
	opts := pulseTestOptions(clk)
	opts.Runtime.Clock = clk
	type result struct {
		creator SessionCreator
		err     error
	}
	resCh := make(chan result, 1)
	go func() {
		creator, err := m.Connect(context.Background(), opts, validEndpoint(), nil)
		resCh <- result{creator: creator, err: err}
	}()
	waitTestChan(t, dialStarted)
	clk.Advance(directHandshakeTimeout - time.Millisecond)
	select {
	case res := <-resCh:
		t.Fatalf("Connect returned before dial deadline: creator=%v err=%v", res.creator, res.err)
	case <-time.After(30 * time.Millisecond):
	}
	clk.Advance(time.Millisecond)
	res := waitTestChan(t, resCh)
	if res.creator != nil {
		t.Fatal("Connect returned creator after dial deadline")
	}
	var timeout *TimeoutError
	if !errors.As(res.err, &timeout) {
		t.Fatalf("dial deadline error = %T (%v), want *TimeoutError", res.err, res.err)
	}
	if calls.Load() != 1 {
		t.Fatalf("dial calls = %d, want 1", calls.Load())
	}
	if active := clk.activeTimers(); active != 0 {
		t.Fatalf("active timers after dial deadline = %d, want 0", active)
	}
}

func TestErrorCategoryMatching(t *testing.T) {
	cause := errors.New("cause")

	protocol := &ProtocolError{Code: 0x9999, Description: "mystery", Repeatable: false, Closes: false}
	if !errors.Is(fmt.Errorf("wrap: %w", protocol), &ProtocolError{Code: 0x9999, Description: "mystery"}) {
		t.Fatal("ProtocolError Is match failed")
	}

	codec := &CodecError{Code: codeProtocolError, Err: cause}
	if !errors.Is(codec, &CodecError{Code: codeProtocolError}) {
		t.Fatal("CodecError code match failed")
	}
	if !errors.Is(codec, cause) {
		t.Fatal("CodecError cause match failed")
	}
	if errors.Is(codec, &CodecError{Code: codePingTimeoutMismatch}) {
		t.Fatal("CodecError matched a different wire code")
	}

	for name, err := range map[string]error{
		"transport": &TransportError{Err: cause},
		"timeout":   &TimeoutError{Err: cause},
		"local":     &LocalError{Err: cause},
		"codec":     &CodecError{Err: cause},
	} {
		wrapped := fmt.Errorf("outer: %w", err)
		if !errors.Is(wrapped, cause) {
			t.Fatalf("%s: errors.Is through wrap failed", name)
		}
	}
}
