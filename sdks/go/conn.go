package mpy6a

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"
)

const closeConnBestEffortTimeout = 100 * time.Millisecond

// errConnectionClosed is a local transport-style failure used when a send
// cannot be queued because the connection has already been closed.
var errConnectionClosed = errors.New("mpy6a: connection closed")

// errClosedCreator is the local sentinel returned by SessionCreator.Err after
// a voluntary Close.
var errClosedCreator = &LocalError{Err: errClosed}

// onceConn makes Close idempotent across handshake watchers, listener
// teardown, and connection failure paths so each socket is closed exactly once.
type onceConn struct {
	net.Conn
	once sync.Once
}

func newOnceConn(nc net.Conn) net.Conn {
	if nc == nil {
		return nil
	}
	if _, ok := nc.(*onceConn); ok {
		return nc
	}
	return &onceConn{Conn: nc}
}

func (c *onceConn) Close() error {
	var err error
	c.once.Do(func() {
		err = c.Conn.Close()
	})
	return err
}

// connectionTasks tracks internal helper goroutines (cancelled-create cleanup,
// cancelled-mutation drains, and scheduled-pulse reply handling) so shutdown
// can join them without waiting for user callbacks.
type connectionTasks struct {
	mu       sync.Mutex
	stopping bool
	wg       sync.WaitGroup
}

func (t *connectionTasks) spawn(fn func()) bool {
	t.mu.Lock()
	if t.stopping {
		t.mu.Unlock()
		return false
	}
	t.wg.Add(1)
	t.mu.Unlock()
	go func() {
		defer t.wg.Done()
		fn()
	}()
	return true
}

func (t *connectionTasks) stop() {
	t.mu.Lock()
	t.stopping = true
	t.mu.Unlock()
}

func (t *connectionTasks) stopAndWait() {
	t.mu.Lock()
	t.stopping = true
	t.mu.Unlock()
	t.wg.Wait()
}

// writePriority selects the writer queue. Control frames and delivery
// acknowledgements go to the high-priority queue so they are not starved by a
// backlog of session traffic.
type writePriority uint8

const (
	priorityNormal writePriority = iota
	priorityControl
)

type writeStatus uint8

const (
	writeQueued writeStatus = iota
	writeStarted
	writeCanceled
)

// writeItem is one encoded frame queued for the serialized writer.
type writeItem struct {
	frame      []byte
	background bool
	done       chan struct{}
	once       sync.Once
	err        error
	status     writeStatus // guarded by connection.writeMu
}

func (it *writeItem) complete(err error) {
	it.once.Do(func() {
		it.err = err
		if it.done != nil {
			close(it.done)
		}
	})
}

func writePriorityFor(op wireOp) writePriority {
	switch op {
	case opHandshake, opHandshakeResult, opHandshakeReverse, opHandshakeReverseResult,
		opPing, opCommitPing, opCloseConn, opBusy, opCommitCompensationAck:
		return priorityControl
	default:
		return priorityNormal
	}
}

// pendingKind distinguishes commit replies that share a session id.
type pendingKind uint8

const (
	pendingCreate pendingKind = iota + 1
	pendingAppend
	pendingOverwrite
	pendingClose
	pendingRepeat
	pendingPulse
)

// pendingKey identifies one pending request. Create requests are matched by
// correlation id; session commits by session id and operation kind.
type pendingKey struct {
	kind    pendingKind
	corr    uint64
	session U128
}

type pendingResult struct {
	frame decodedFrame
	err   error
}

type pendingRequest struct {
	key  pendingKey
	done chan pendingResult
	once sync.Once
}

func (r *pendingRequest) complete(res pendingResult) {
	r.once.Do(func() {
		r.done <- res
	})
}

func pendingKindForCommit(op wireOp) (pendingKind, bool) {
	switch op {
	case opCommitCreate:
		return pendingCreate, true
	case opCommitAppend:
		return pendingAppend, true
	case opCommitOverwrite:
		return pendingOverwrite, true
	case opCommitClose:
		return pendingClose, true
	case opCommitRepeat:
		return pendingRepeat, true
	case opCommitPulse:
		return pendingPulse, true
	default:
		return 0, false
	}
}

func (c *connection) pendingKeyForCommit(frame decodedFrame) (pendingKey, bool) {
	kind, ok := pendingKindForCommit(frame.Op)
	if !ok {
		return pendingKey{}, false
	}
	if frame.Op == opCommitCreate {
		args, ok := frame.Args.(wireCommitCreate)
		if !ok {
			return pendingKey{}, false
		}
		return pendingKey{kind: pendingCreate, corr: args.CorrelationID}, true
	}
	args, ok := frame.Args.(wireCommitSession)
	if !ok {
		return pendingKey{}, false
	}
	return pendingKey{kind: kind, session: args.SessionID}, true
}

// connection is the transport engine for one direct or reverse TCP socket.
// A single read loop dispatches inbound frames, a single writer loop
// serializes outbound frames with priority for control/ack traffic, and a
// single liveness loop owns the silence timers.
type connection struct {
	nc      net.Conn
	clock   Clock
	onError func(error)

	ctx    context.Context
	cancel context.CancelFunc
	done   chan struct{}
	wg     sync.WaitGroup

	// Terminal state, written once by fail.
	failOnce    sync.Once
	errMu       sync.Mutex
	terminalErr error
	closing     bool

	// Serialized write path.
	writeMu     sync.Mutex
	controlQ    []*writeItem
	normalQ     []*writeItem
	writeClosed bool
	writeWake   chan struct{}

	// Pending request dispatch.
	pendingMu sync.Mutex
	pending   map[pendingKey][]*pendingRequest

	// Connection owners (session handles, etc.) notified once on failure.
	watchMu     sync.Mutex
	watchers    map[uint64]func(error)
	nextWatchID uint64

	// Liveness activity coalescing.
	activity        chan struct{}
	activityMu      sync.Mutex
	activityPending bool
	activityTime    time.Time

	// Per-session pulse scheduling (owned by the connection).
	pulseInterval time.Duration
	pulseSched    *pulseScheduler

	// Compensation delivery reassembly and callback dispatch (Phase 4).
	delivery *deliveryManager

	// Internal helper goroutines and shutdown completion.
	tasks        connectionTasks
	closeOnce    sync.Once
	shutdownDone chan struct{}
}

func newConnection(nc net.Conn, clock Clock, onError func(error)) *connection {
	ctx, cancel := context.WithCancel(context.Background())
	c := &connection{
		nc:           nc,
		clock:        resolveClock(clock),
		onError:      onError,
		ctx:          ctx,
		cancel:       cancel,
		done:         make(chan struct{}),
		writeWake:    make(chan struct{}, 1),
		pending:      make(map[pendingKey][]*pendingRequest),
		watchers:     make(map[uint64]func(error)),
		activity:     make(chan struct{}, 1),
		shutdownDone: make(chan struct{}),
	}
	c.delivery = newDeliveryManager(c)
	return c
}

// start launches the read, write, liveness, and pulse-scheduler loops.
// pingTimeout is the effective ClientPingTimeoutS duration.
func (c *connection) start(pingTimeout time.Duration) {
	interval := c.pulseInterval
	if interval <= 0 {
		interval = time.Duration(defaultClientPulseRefreshMs) * time.Millisecond
	}
	c.pulseSched = newPulseScheduler(c, interval)
	c.wg.Add(4)
	go c.writeLoop()
	go c.readLoop()
	go c.livenessLoop(pingTimeout)
	go c.pulseSched.run()
}

// Err returns the terminal connection error, or nil while the connection is
// live.
func (c *connection) Err() error {
	c.errMu.Lock()
	defer c.errMu.Unlock()
	return c.terminalErr
}

// Done returns a channel closed when the connection reaches its terminal
// state.
func (c *connection) Done() <-chan struct{} {
	return c.done
}

// Context returns the connection-scoped context, cancelled on terminal
// failure or close.
func (c *connection) Context() context.Context {
	return c.ctx
}

// reportError delivers err to the optional user error hook asynchronously so
// internal I/O, scheduler, and delivery goroutines never block on user code and
// the hook may re-enter the SDK (including closing the connection).
func (c *connection) reportError(err error) {
	if err == nil {
		return
	}
	fn := c.onError
	if fn == nil {
		return
	}
	go fn(err)
}

// fail records one terminal error and fans it out to all pending requests,
// queued writes, and registered owners. It is idempotent.
func (c *connection) fail(err error) error {
	if err == nil {
		err = &TransportError{Err: errConnectionClosed}
	}
	c.failOnce.Do(func() {
		c.errMu.Lock()
		if c.closing {
			err = errClosedCreator
		}
		c.terminalErr = err
		c.errMu.Unlock()

		c.tasks.stop()
		close(c.done)
		c.cancel()
		_ = c.nc.Close()

		c.failAllPending(err)
		c.failQueuedWrites(err)
		if c.delivery != nil {
			c.delivery.clear()
		}
		c.notifyWatchers(err)
	})
	return c.Err()
}

func (c *connection) failAllPending(err error) {
	c.pendingMu.Lock()
	pending := c.pending
	c.pending = make(map[pendingKey][]*pendingRequest)
	c.pendingMu.Unlock()
	for _, list := range pending {
		for _, req := range list {
			req.complete(pendingResult{err: err})
		}
	}
}

func (c *connection) failQueuedWrites(err error) {
	c.writeMu.Lock()
	c.writeClosed = true
	control := c.controlQ
	normal := c.normalQ
	c.controlQ = nil
	c.normalQ = nil
	for _, item := range control {
		if item.status == writeQueued {
			item.status = writeCanceled
		}
	}
	for _, item := range normal {
		if item.status == writeQueued {
			item.status = writeCanceled
		}
	}
	c.writeMu.Unlock()

	for _, item := range control {
		item.complete(err)
	}
	for _, item := range normal {
		item.complete(err)
	}
}

func (c *connection) notifyWatchers(err error) {
	c.watchMu.Lock()
	watchers := c.watchers
	c.watchers = make(map[uint64]func(error))
	c.watchMu.Unlock()
	for _, fn := range watchers {
		fn(err)
	}
}

// onTerminal registers fn to be called once with the terminal connection
// error. If the connection has already failed, fn is called immediately.
func (c *connection) onTerminal(fn func(error)) func() {
	if fn == nil {
		return func() {}
	}
	c.watchMu.Lock()
	if err := c.Err(); err != nil {
		c.watchMu.Unlock()
		fn(err)
		return func() {}
	}
	c.nextWatchID++
	id := c.nextWatchID
	c.watchers[id] = fn
	c.watchMu.Unlock()
	return func() {
		c.watchMu.Lock()
		delete(c.watchers, id)
		c.watchMu.Unlock()
	}
}

func (c *connection) enqueueWrite(item *writeItem, priority writePriority) bool {
	c.writeMu.Lock()
	if c.writeClosed {
		c.writeMu.Unlock()
		return false
	}
	item.status = writeQueued
	if priority == priorityControl {
		c.controlQ = append(c.controlQ, item)
	} else {
		c.normalQ = append(c.normalQ, item)
	}
	c.writeMu.Unlock()
	select {
	case c.writeWake <- struct{}{}:
	default:
	}
	return true
}

func removeWriteItem(q []*writeItem, item *writeItem) []*writeItem {
	for i, candidate := range q {
		if candidate == item {
			copy(q[i:], q[i+1:])
			q[len(q)-1] = nil
			return q[:len(q)-1]
		}
	}
	return q
}

// cancelQueuedWrite removes item if it has not started writing. It reports
// whether the item had already started (in which case the write completes on
// its own and the item is not completed with err here).
func (c *connection) cancelQueuedWrite(item *writeItem, err error) (started bool) {
	c.writeMu.Lock()
	removed := false
	if item.status == writeQueued {
		if c.controlQ != nil {
			before := len(c.controlQ)
			c.controlQ = removeWriteItem(c.controlQ, item)
			if removed = len(c.controlQ) != before; removed {
				item.status = writeCanceled
			}
		}
		if !removed && c.normalQ != nil {
			before := len(c.normalQ)
			c.normalQ = removeWriteItem(c.normalQ, item)
			if removed = len(c.normalQ) != before; removed {
				item.status = writeCanceled
			}
		}
	}
	started = item.status == writeStarted
	c.writeMu.Unlock()
	if removed {
		item.complete(err)
	}
	return started
}

func (c *connection) writeItemStarted(item *writeItem) bool {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	return item.status == writeStarted
}

type sendOutcome uint8

const (
	sendNotWritten sendOutcome = iota
	sendWritten
)

func (c *connection) popWrite() *writeItem {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.writeClosed {
		return nil
	}
	if len(c.controlQ) > 0 {
		item := c.controlQ[0]
		c.controlQ[0] = nil
		c.controlQ = c.controlQ[1:]
		item.status = writeStarted
		return item
	}
	if len(c.normalQ) > 0 {
		item := c.normalQ[0]
		c.normalQ[0] = nil
		c.normalQ = c.normalQ[1:]
		item.status = writeStarted
		return item
	}
	return nil
}

func (c *connection) writeLoop() {
	defer c.wg.Done()
	for {
		item := c.popWrite()
		if item == nil {
			select {
			case <-c.done:
				return
			case <-c.writeWake:
				continue
			}
		}
		if err := writeAll(c.nc, item.frame); err != nil {
			term := c.fail(&TransportError{Err: err})
			item.complete(term)
			if item.background {
				c.reportError(term)
			}
			return
		}
		item.complete(nil)
	}
}

func writeAll(w io.Writer, p []byte) error {
	for len(p) > 0 {
		n, err := w.Write(p)
		if n < 0 || n > len(p) {
			return io.ErrShortWrite
		}
		if n > 0 {
			p = p[n:]
		}
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
	}
	return nil
}

// send encodes one frame and writes it through the serialized writer. If ctx
// cancels before the item starts writing it is removed from the queue; if it
// has already started, the write is allowed to finish and ctx.Err is
// returned.
func (c *connection) send(ctx context.Context, op wireOp, args wireArgs) error {
	_, err := c.sendStatus(ctx, op, args)
	return err
}

// sendStatus is send plus whether the frame had already started writing when
// an error (notably context cancellation) was returned. Callers use this to
// distinguish pre-write cancellation from post-write cancellation.
func (c *connection) sendStatus(ctx context.Context, op wireOp, args wireArgs) (sendOutcome, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return sendNotWritten, err
	}
	if err := c.Err(); err != nil {
		return sendNotWritten, err
	}
	frame, err := encodeFrame(op, args)
	if err != nil {
		return sendNotWritten, err
	}
	item := &writeItem{frame: frame, done: make(chan struct{})}
	if !c.enqueueWrite(item, writePriorityFor(op)) {
		if err := c.Err(); err != nil {
			return sendNotWritten, err
		}
		return sendNotWritten, &TransportError{Err: errConnectionClosed}
	}
	select {
	case <-item.done:
		if item.err != nil {
			if c.writeItemStarted(item) {
				return sendWritten, item.err
			}
			return sendNotWritten, item.err
		}
		return sendWritten, nil
	case <-ctx.Done():
		started := c.cancelQueuedWrite(item, ctx.Err())
		if started {
			return sendWritten, ctx.Err()
		}
		return sendNotWritten, ctx.Err()
	case <-c.done:
		// item was enqueued before this select, and fail always completes
		// queued or started write items, so waiting for item.done is safe and
		// tells us whether the frame actually started writing.
		<-item.done
		if item.err != nil {
			if c.writeItemStarted(item) {
				return sendWritten, item.err
			}
			return sendNotWritten, item.err
		}
		return sendWritten, nil
	}
}

// sendAsync queues a background frame. Write failures are reported through
// OnError and fail the connection; the caller never blocks on the write.
func (c *connection) sendAsync(op wireOp, args wireArgs) {
	frame, err := encodeFrame(op, args)
	if err != nil {
		c.reportError(err)
		return
	}
	item := &writeItem{frame: frame, background: true}
	if !c.enqueueWrite(item, writePriorityFor(op)) {
		return
	}
}

type activityReader struct {
	r     io.Reader
	touch func()
}

func (a *activityReader) Read(p []byte) (int, error) {
	n, err := a.r.Read(p)
	if n > 0 {
		a.touch()
	}
	return n, err
}

func classifyReadError(err error) error {
	var ce *CodecError
	if errors.As(err, &ce) {
		return err
	}
	return &TransportError{Err: err}
}

func (c *connection) readLoop() {
	defer c.wg.Done()
	reader := &activityReader{r: c.nc, touch: c.touch}
	for {
		body, err := readFrame(reader)
		if err != nil {
			c.fail(classifyReadError(err))
			return
		}
		c.touch()
		frame, err := decodeBody(body)
		if err != nil {
			c.fail(err)
			return
		}
		if err := c.handleFrame(frame); err != nil {
			c.fail(err)
			return
		}
	}
}

func (c *connection) handleFrame(frame decodedFrame) error {
	switch frame.Op {
	case opPing:
		c.sendAsync(opCommitPing, wireEmpty{})
	case opCommitPing:
		// Liveness reset is handled by the read activity hook.
	case opCommitCreate, opCommitAppend, opCommitOverwrite, opCommitClose, opCommitRepeat, opCommitPulse:
		if !c.dispatchCommit(frame) && frame.Op != opCommitPulse {
			return &CodecError{
				Code: codeProtocolError,
				Err:  fmt.Errorf("mpy6a: unexpected commit operation 0x%02x", uint8(frame.Op)),
			}
		}
	case opCompensationDelivery:
		args, ok := frame.Args.(wireCompensationDelivery)
		if !ok {
			return &CodecError{
				Code: codeProtocolError,
				Err:  fmt.Errorf("mpy6a: malformed compensation_delivery arguments"),
			}
		}
		return c.delivery.handleFrame(args)
	default:
		return &CodecError{
			Code: codeProtocolError,
			Err:  fmt.Errorf("mpy6a: unexpected inbound operation 0x%02x", uint8(frame.Op)),
		}
	}
	return nil
}

func (c *connection) dispatchCommit(frame decodedFrame) bool {
	key, ok := c.pendingKeyForCommit(frame)
	if !ok {
		return false
	}
	c.pendingMu.Lock()
	list := c.pending[key]
	if len(list) == 0 {
		c.pendingMu.Unlock()
		return false
	}
	req := list[0]
	if len(list) == 1 {
		delete(c.pending, key)
	} else {
		c.pending[key] = list[1:]
	}
	c.pendingMu.Unlock()
	req.complete(pendingResult{frame: frame})
	return true
}

// registerPending records a pending request, ready to be completed by the
// read loop when its commit frame arrives.
func (c *connection) registerPending(key pendingKey) (*pendingRequest, error) {
	c.pendingMu.Lock()
	defer c.pendingMu.Unlock()
	if err := c.Err(); err != nil {
		return nil, err
	}
	req := &pendingRequest{key: key, done: make(chan pendingResult, 1)}
	c.pending[key] = append(c.pending[key], req)
	return req, nil
}

// awaitPending waits for a registered request's commit. Cancelling ctx returns
// the context error while leaving the pending request registered so a late
// commit is still consumed (the Phase 3 post-write cancellation contract).
func (c *connection) awaitPending(ctx context.Context, req *pendingRequest) (decodedFrame, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	select {
	case res := <-req.done:
		if res.err != nil {
			return decodedFrame{}, res.err
		}
		return res.frame, nil
	case <-ctx.Done():
		return decodedFrame{}, ctx.Err()
	case <-c.done:
		select {
		case res := <-req.done:
			if res.err != nil {
				return decodedFrame{}, res.err
			}
			return res.frame, nil
		default:
			return decodedFrame{}, c.Err()
		}
	}
}

// cancelPending removes a still-pending request (used for pre-write
// cancellation) and completes it with err.
func (c *connection) cancelPending(req *pendingRequest, err error) {
	if err == nil {
		err = context.Canceled
	}
	c.pendingMu.Lock()
	list := c.pending[req.key]
	removed := false
	for i, candidate := range list {
		if candidate == req {
			list = append(list[:i], list[i+1:]...)
			removed = true
			break
		}
	}
	if removed {
		if len(list) == 0 {
			delete(c.pending, req.key)
		} else {
			c.pending[req.key] = list
		}
	}
	c.pendingMu.Unlock()
	if removed {
		req.complete(pendingResult{err: err})
	}
}

// startShutdown launches the idempotent connection shutdown. Voluntary closes
// mark the connection closing before starting so a concurrent transport
// failure resolves to the local closed sentinel, then attempt a best-effort
// close_conn. Non-voluntary closes fail immediately with term.
func (c *connection) startShutdown(term error, voluntary bool) {
	if term == nil {
		term = &TransportError{Err: errConnectionClosed}
	}
	c.closeOnce.Do(func() {
		if voluntary {
			c.errMu.Lock()
			c.closing = true
			alreadyFailed := c.terminalErr != nil
			c.errMu.Unlock()
			go func() {
				defer close(c.shutdownDone)
				if !alreadyFailed {
					ctx, cancel := context.WithTimeout(context.Background(), closeConnBestEffortTimeout)
					_ = c.send(ctx, opCloseConn, wireEmpty{})
					cancel()
				}
				c.fail(errClosedCreator)
				c.wg.Wait()
				c.tasks.stopAndWait()
			}()
			return
		}
		go func() {
			defer close(c.shutdownDone)
			c.fail(term)
			c.wg.Wait()
			c.tasks.stopAndWait()
		}()
	})
}

func (c *connection) startVoluntaryShutdown() {
	c.startShutdown(errClosedCreator, true)
}

// abandon performs a voluntary close and waits until all internal loops and
// helper goroutines have been joined.
func (c *connection) abandon() {
	c.startVoluntaryShutdown()
	<-c.shutdownDone
}

// abandonContext performs a voluntary close but allows the caller to stop
// waiting when ctx is cancelled; shutdown continues in the background.
func (c *connection) abandonContext(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	c.startVoluntaryShutdown()
	select {
	case <-c.shutdownDone:
		return nil
	default:
	}
	select {
	case <-c.shutdownDone:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// closeLocal terminates the connection immediately with err without sending a
// close_conn frame, then joins the connection's internal loops and helper
// goroutines.
func (c *connection) closeLocal(err error) {
	if err == nil {
		err = &TransportError{Err: errConnectionClosed}
	}
	c.startShutdown(err, false)
	<-c.shutdownDone
}
