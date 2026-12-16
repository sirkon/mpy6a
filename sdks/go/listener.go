package mpy6a

import (
	"context"
	"errors"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"
)

// listener serves reverse compensation connections dialed by a shard. The
// returned handle owns the listening socket, a set of live reverse
// connections, and the goroutines that service them.
type listener struct {
	opts    ListenOptions
	ln      net.Listener
	clock   Clock
	pingS   uint16
	pulseMs uint16
	names   map[string]struct{}
	addr    Endpoint

	ctx    context.Context
	cancel context.CancelFunc

	mu          sync.Mutex
	closing     bool
	pending     map[net.Conn]struct{}
	live        map[*connection]string
	closeSignal chan struct{}

	wg           sync.WaitGroup
	closeOnce    sync.Once
	shutdownDone chan struct{}
}

func validateListenEndpoint(ep Endpoint) error {
	if strings.TrimSpace(ep.Host) == "" {
		return localError("endpoint host is empty")
	}
	return nil
}

func validateListenOptions(opts ListenOptions) error {
	if err := validateRuntimeConfig(opts.Runtime); err != nil {
		return err
	}
	if len(opts.Compensators) > maxCompensators {
		return localError("too many listener compensators")
	}
	if len(opts.Compensators) > 0 && opts.Compensator == nil {
		return localError("listener requires a non-nil compensator")
	}
	for _, name := range opts.Compensators {
		if name == "" {
			return localError("listener compensator name is empty")
		}
		if len(name) > maxName {
			return localError("listener compensator name exceeds 255 bytes")
		}
	}
	return nil
}

func (m *clientManager) Listen(opts ListenOptions, ep Endpoint) (Listener, error) {
	return m.ListenContext(context.Background(), opts, ep)
}

func (m *clientManager) ListenContext(ctx context.Context, opts ListenOptions, ep Endpoint) (Listener, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := validateListenEndpoint(ep); err != nil {
		return nil, err
	}
	if err := validateListenOptions(opts); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	address := net.JoinHostPort(ep.Host, strconv.Itoa(int(ep.Port)))
	var lc net.ListenConfig
	ln, err := lc.Listen(ctx, "tcp", address)
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxErr
		}
		return nil, &TransportError{Err: err}
	}
	if ctxErr := ctx.Err(); ctxErr != nil {
		_ = ln.Close()
		return nil, ctxErr
	}

	bound, err := endpointOfAddr(ln.Addr(), ep.Host)
	if err != nil {
		_ = ln.Close()
		return nil, err
	}

	lctx, cancel := context.WithCancel(ctx)
	names := make(map[string]struct{}, len(opts.Compensators))
	for _, name := range opts.Compensators {
		names[name] = struct{}{}
	}
	l := &listener{
		opts:         opts,
		ln:           ln,
		clock:        opts.Runtime.effectiveClock(),
		pingS:        opts.Runtime.effectivePingTimeoutS(),
		pulseMs:      opts.Runtime.effectivePulseRefreshMs(),
		names:        names,
		addr:         bound,
		ctx:          lctx,
		cancel:       cancel,
		pending:      make(map[net.Conn]struct{}),
		live:         make(map[*connection]string),
		closeSignal:  make(chan struct{}),
		shutdownDone: make(chan struct{}),
	}
	l.wg.Add(2)
	go l.acceptLoop()
	go l.contextWatcher(ctx)
	if err := ctx.Err(); err != nil {
		l.startShutdown()
		<-l.shutdownDone
		return nil, err
	}
	return l, nil
}

func endpointOfAddr(addr net.Addr, fallbackHost string) (Endpoint, error) {
	host, portStr, err := net.SplitHostPort(addr.String())
	if err != nil {
		if tcp, ok := addr.(*net.TCPAddr); ok {
			host = tcp.IP.String()
			portStr = strconv.Itoa(tcp.Port)
		} else {
			return Endpoint{}, &TransportError{Err: err}
		}
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port < 0 || port > 65535 {
		return Endpoint{}, localError("listener returned an invalid TCP port")
	}
	if host == "" {
		host = fallbackHost
	}
	return Endpoint{Host: host, Port: uint16(port)}, nil
}

func (l *listener) Addr() Endpoint {
	return l.addr
}

func (l *listener) isClosing() bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.closing
}

// reportError delivers err to the optional user error hook asynchronously so
// accept/greeting goroutines never block on user code and the hook may re-enter
// the SDK (including closing the listener).
func (l *listener) reportError(err error) {
	if err == nil {
		return
	}
	fn := l.opts.OnError
	if fn == nil {
		return
	}
	go fn(err)
}

func (l *listener) acceptLoop() {
	defer l.wg.Done()
	for {
		nc, err := l.ln.Accept()
		if err != nil {
			if l.isClosing() {
				return
			}
			l.reportError(&TransportError{Err: err})
			l.startShutdown()
			return
		}
		nc = newOnceConn(nc)
		l.mu.Lock()
		if l.closing {
			l.mu.Unlock()
			_ = nc.Close()
			return
		}
		if l.pending == nil {
			l.pending = make(map[net.Conn]struct{})
		}
		l.pending[nc] = struct{}{}
		l.wg.Add(1)
		l.mu.Unlock()
		go l.greet(nc)
	}
}

// contextWatcher ties the listener lifetime to the context passed to
// ListenContext: cancelling that context initiates the same shutdown as
// Listener.Close.
func (l *listener) contextWatcher(parent context.Context) {
	defer l.wg.Done()
	select {
	case <-parent.Done():
		l.startShutdown()
	case <-l.closeSignal:
	}
}

func (l *listener) removeConn(c *connection) {
	l.mu.Lock()
	if l.live != nil {
		delete(l.live, c)
	}
	l.mu.Unlock()
}

func reverseRefusalFrame(code uint16) ([]byte, error) {
	desc := "protocol_error"
	if info, ok := errorCodeInfoOf(code); ok {
		desc = info.Name
	}
	return encodeFrame(opHandshakeReverseResult, wireHandshakeReverseResult{
		Err: &wireCommitError{Code: code, Description: desc},
	})
}

func (l *listener) writeReverseRefusal(nc net.Conn, code uint16) {
	frame, err := reverseRefusalFrame(code)
	if err != nil {
		return
	}
	_ = writeAll(nc, frame)
}

func (l *listener) greet(nc net.Conn) {
	defer l.wg.Done()

	adopted := false
	watch := newHandshakeWatch(l.ctx, l.clock, directHandshakeTimeout)
	watchFinished := false
	finishWatch := func() {
		if !watchFinished {
			watchFinished = true
			watch.finish()
		}
	}
	defer func() {
		if !adopted {
			l.mu.Lock()
			if l.pending != nil {
				delete(l.pending, nc)
			}
			l.mu.Unlock()
			_ = nc.Close()
		}
		finishWatch()
	}()
	watch.attach(nc)

	frame, err := readDecodedFrame(nc)
	if err != nil {
		var ce *CodecError
		if errors.As(err, &ce) && !watch.timedOut.Load() && l.ctx.Err() == nil {
			l.writeReverseRefusal(nc, codeProtocolError)
		}
		return
	}

	if frame.Op != opHandshakeReverse {
		l.writeReverseRefusal(nc, codeBadGreet)
		return
	}
	req, ok := frame.Args.(wireHandshakeReverse)
	if !ok {
		l.writeReverseRefusal(nc, codeProtocolError)
		return
	}
	if req.Version != protocolVersion {
		l.writeReverseRefusal(nc, codeVersionMismatch)
		return
	}
	if _, ok := l.names[req.Compensator]; !ok {
		l.writeReverseRefusal(nc, codeUnsupportedComp)
		return
	}
	if !strictTimeoutOK(uint64(l.pingS), req.ShardPingTimeoutS) {
		l.writeReverseRefusal(nc, codePingTimeoutMismatch)
		return
	}
	if !strictTimeoutOK(uint64(l.pulseMs), req.ShardPulseTimeoutMs) {
		l.writeReverseRefusal(nc, codePulseTimeoutMismatch)
		return
	}

	result, err := encodeFrame(opHandshakeReverseResult, wireHandshakeReverseResult{
		Compensator:          req.Compensator,
		ClientPingTimeoutS:   uint64(l.pingS),
		ClientPulseRefreshMs: uint64(l.pulseMs),
	})
	if err != nil {
		l.reportError(err)
		return
	}
	if err := writeAll(nc, result); err != nil {
		if !watch.timedOut.Load() && l.ctx.Err() == nil {
			l.reportError(&TransportError{Err: err})
		}
		return
	}
	finishWatch()
	if l.ctx.Err() != nil || watch.timedOut.Load() {
		return
	}

	confirmed := req.Compensator
	conn := newConnection(nc, l.clock, l.opts.OnError)
	conn.registerCompensator(confirmed, l.opts.Compensator)
	conn.pulseInterval = time.Duration(l.pulseMs) * time.Millisecond
	conn.onTerminal(func(error) {
		l.removeConn(conn)
	})

	l.mu.Lock()
	if l.closing {
		l.mu.Unlock()
		return
	}
	if l.pending != nil {
		delete(l.pending, nc)
	}
	if l.live == nil {
		l.live = make(map[*connection]string)
	}
	l.live[conn] = confirmed
	adopted = true
	conn.start(time.Duration(l.pingS) * time.Second)
	l.mu.Unlock()
}

// startShutdown begins the idempotent listener shutdown. It stops accepting,
// closes pending greeting sockets, cancels the listener context, and abandons
// every live reverse connection while joining internal goroutines in the
// background. Callers wait on shutdownDone (possibly with a context deadline).
func (l *listener) startShutdown() {
	l.closeOnce.Do(func() {
		l.mu.Lock()
		l.closing = true
		l.cancel()
		pending := make([]net.Conn, 0, len(l.pending))
		for nc := range l.pending {
			pending = append(pending, nc)
		}
		l.pending = nil
		live := make([]*connection, 0, len(l.live))
		for c := range l.live {
			live = append(live, c)
		}
		l.live = nil
		close(l.closeSignal)
		l.mu.Unlock()

		if l.ln != nil {
			_ = l.ln.Close()
		}
		for _, nc := range pending {
			_ = nc.Close()
		}

		go func() {
			var connWG sync.WaitGroup
			for _, c := range live {
				connWG.Add(1)
				go func(c *connection) {
					defer connWG.Done()
					c.closeLocal(localError("listener closed"))
				}(c)
			}
			connWG.Wait()
			l.wg.Wait()
			close(l.shutdownDone)
		}()
	})
}

func (l *listener) Close() error {
	return l.CloseContext(context.Background())
}

func (l *listener) CloseContext(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	l.startShutdown()
	select {
	case <-l.shutdownDone:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (l *listener) ReportBusy(cpu, io, mem float32, force BusyForce) error {
	if err := validateBusyArgs(cpu, io, mem, force); err != nil {
		return err
	}
	args := wireBusy{CPU: cpu, IO: io, Mem: mem, Force: force}

	l.mu.Lock()
	conns := make([]*connection, 0, len(l.live))
	for c := range l.live {
		conns = append(conns, c)
	}
	l.mu.Unlock()

	var firstErr error
	for _, c := range conns {
		if err := c.send(context.Background(), opBusy, args); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}
