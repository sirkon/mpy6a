package mpy6a

import (
	"context"
	"errors"
	"fmt"
	"math"
	"net"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const directHandshakeTimeout = 5 * time.Second

var errHandshakeDeadline = errors.New("mpy6a: direct handshake deadline exceeded")

type dialFunc func(ctx context.Context, network, address string) (net.Conn, error)

type clientManager struct {
	dial dialFunc
}

func (m *clientManager) dialContext(ctx context.Context, network, address string) (net.Conn, error) {
	if m.dial != nil {
		return m.dial(ctx, network, address)
	}
	var d net.Dialer
	return d.DialContext(ctx, network, address)
}

func validateEndpoint(ep Endpoint) error {
	if strings.TrimSpace(ep.Host) == "" {
		return localError("endpoint host is empty")
	}
	if ep.Port == 0 {
		return localError("endpoint port is zero")
	}
	return nil
}

func validateRuntimeConfig(rc RuntimeConfig) error {
	// Zero selects the protocol default; any nonzero uint16 is in 1..65535.
	// The int64 comparisons keep the range check explicit.
	if v := int64(rc.ClientPingTimeoutS); v != 0 && (v < 1 || v > 65535) {
		return localError("client ping timeout out of range 1..65535")
	}
	if v := int64(rc.ClientPulseRefreshMs); v != 0 && (v < 1 || v > 65535) {
		return localError("client pulse refresh out of range 1..65535")
	}
	return nil
}

func validateConnectOptions(opts ConnectOptions) error {
	if opts.CompensatorName != "" && opts.Compensator == nil {
		return localError("compensator name requires a non-nil compensator")
	}
	if len(opts.CompensatorName) > maxName {
		return localError("compensator name exceeds 255 bytes")
	}
	return validateRuntimeConfig(opts.Runtime)
}

func convertOmitIndices(omit []uint32) ([]uint16, error) {
	if len(omit) == 0 {
		return nil, nil
	}
	out := make([]uint16, len(omit))
	for i, v := range omit {
		if v > math.MaxUint16 {
			return nil, localError("omit index does not fit in u16")
		}
		out[i] = uint16(v)
	}
	return out, nil
}

// strictTimeoutOK reports whether clientTimeout satisfies the strict protocol
// predicate 1 <= clientTimeout <= 65535 and 2*clientTimeout < shardTimeout,
// using overflow-safe arithmetic.
func strictTimeoutOK(clientTimeout, shardTimeout uint64) bool {
	if clientTimeout < 1 || clientTimeout > math.MaxUint16 {
		return false
	}
	if clientTimeout > math.MaxUint64/2 {
		return false
	}
	return shardTimeout > 2*clientTimeout
}

func verifyHandshakeTimeouts(pingS, pulseMs uint16, result wireHandshakeResult) error {
	if !strictTimeoutOK(uint64(pingS), result.ShardPingTimeoutS) {
		return &CodecError{
			Code: codePingTimeoutMismatch,
			Err: fmt.Errorf(
				"mpy6a: client ping timeout %d does not satisfy 2*client < shard ping timeout %d",
				pingS, result.ShardPingTimeoutS,
			),
		}
	}
	if !strictTimeoutOK(uint64(pulseMs), result.ShardPulseTimeoutMs) {
		return &CodecError{
			Code: codePulseTimeoutMismatch,
			Err: fmt.Errorf(
				"mpy6a: client pulse refresh %d does not satisfy 2*client < shard pulse timeout %d",
				pulseMs, result.ShardPulseTimeoutMs,
			),
		}
	}
	return nil
}

// handshakeWatch enforces the direct handshake deadline with the injected
// clock while also observing caller context cancellation. Cancellation or
// timeout closes the socket to unblock dial/read/write.
type handshakeWatch struct {
	ctx      context.Context
	cancel   context.CancelFunc
	timer    Timer
	timedOut atomic.Bool
	stopCh   chan struct{}
	doneCh   chan struct{}
	stopOnce sync.Once
	mu       sync.Mutex
	conn     net.Conn
	finished bool
}

func newHandshakeWatch(parent context.Context, clock Clock, timeout time.Duration) *handshakeWatch {
	ctx, cancel := context.WithCancel(parent)
	w := &handshakeWatch{
		ctx:    ctx,
		cancel: cancel,
		timer:  clock.NewTimer(timeout),
		stopCh: make(chan struct{}),
		doneCh: make(chan struct{}),
	}
	go func() {
		defer close(w.doneCh)
		select {
		case <-w.timer.C():
			w.timedOut.Store(true)
			cancel()
		case <-parent.Done():
			cancel()
		case <-w.stopCh:
			return
		}
		w.mu.Lock()
		if !w.finished && w.conn != nil {
			_ = w.conn.Close()
		}
		w.mu.Unlock()
	}()
	return w
}

func (w *handshakeWatch) attach(conn net.Conn) {
	w.mu.Lock()
	w.conn = conn
	if !w.finished && w.ctx.Err() != nil {
		_ = conn.Close()
	}
	w.mu.Unlock()
}

func (w *handshakeWatch) finish() {
	w.stopOnce.Do(func() {
		w.mu.Lock()
		w.finished = true
		w.mu.Unlock()
		close(w.stopCh)
		w.timer.Stop()
		w.cancel()
	})
	<-w.doneCh
}

func (w *handshakeWatch) classify(parent context.Context, err error) error {
	if cerr := parent.Err(); cerr != nil {
		return cerr
	}
	if w.timedOut.Load() {
		return &TimeoutError{Err: errHandshakeDeadline}
	}
	var ce *CodecError
	if errors.As(err, &ce) {
		return err
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return err
	}
	return &TransportError{Err: err}
}

func (m *clientManager) Connect(opts ConnectOptions, ep Endpoint, omitIndices []uint32) (SessionCreator, error) {
	return m.ConnectContext(context.Background(), opts, ep, omitIndices)
}

func (m *clientManager) ConnectContext(ctx context.Context, opts ConnectOptions, ep Endpoint, omitIndices []uint32) (SessionCreator, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := validateEndpoint(ep); err != nil {
		return nil, err
	}
	if err := validateConnectOptions(opts); err != nil {
		return nil, err
	}
	excluded, err := convertOmitIndices(omitIndices)
	if err != nil {
		return nil, err
	}

	pingS := opts.Runtime.effectivePingTimeoutS()
	pulseMs := opts.Runtime.effectivePulseRefreshMs()
	clock := opts.Runtime.effectiveClock()

	args := wireHandshake{
		Version:              protocolVersion,
		Excluded:             excluded,
		Compensator:          opts.CompensatorName,
		ClientPingTimeoutS:   uint64(pingS),
		ClientPulseRefreshMs: uint64(pulseMs),
	}
	frame, err := encodeFrame(opHandshake, args)
	if err != nil {
		return nil, &LocalError{Err: fmt.Errorf("mpy6a: invalid handshake arguments: %w", err)}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	watch := newHandshakeWatch(ctx, clock, directHandshakeTimeout)
	finishWatch := true
	defer func() {
		if finishWatch {
			watch.finish()
		}
	}()

	address := net.JoinHostPort(ep.Host, strconv.Itoa(int(ep.Port)))
	nc, err := m.dialContext(watch.ctx, "tcp", address)
	if err != nil {
		if nc != nil {
			_ = nc.Close()
		}
		return nil, watch.classify(ctx, err)
	}
	nc = newOnceConn(nc)
	watch.attach(nc)
	handedOff := false
	defer func() {
		if !handedOff {
			_ = nc.Close()
		}
	}()

	if err := writeAll(nc, frame); err != nil {
		return nil, watch.classify(ctx, err)
	}
	reply, err := readDecodedFrame(nc)
	if err != nil {
		return nil, watch.classify(ctx, err)
	}
	// Stop the deadline watcher before validating/handing the socket to the
	// connection engine so a simultaneous timer tick cannot close it.
	watch.finish()
	finishWatch = false
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if watch.timedOut.Load() {
		return nil, &TimeoutError{Err: errHandshakeDeadline}
	}

	if reply.Op != opHandshakeResult {
		return nil, &CodecError{
			Code: codeProtocolError,
			Err:  fmt.Errorf("mpy6a: unexpected handshake response operation 0x%02x", uint8(reply.Op)),
		}
	}
	result, ok := reply.Args.(wireHandshakeResult)
	if !ok {
		return nil, &CodecError{
			Code: codeProtocolError,
			Err:  errors.New("mpy6a: malformed handshake_result arguments"),
		}
	}
	if result.Err != nil {
		return nil, result.Err.protocolError()
	}
	if err := verifyHandshakeTimeouts(pingS, pulseMs, result); err != nil {
		return nil, err
	}

	conn := newConnection(nc, clock, opts.OnError)
	if opts.CompensatorName != "" && opts.Compensator != nil {
		conn.registerCompensator(opts.CompensatorName, opts.Compensator)
	}
	conn.pulseInterval = time.Duration(pulseMs) * time.Millisecond
	creator := &sessionCreator{
		conn:                conn,
		indexID:             uint32(result.IndexID),
		numIndexes:          result.NumIndexes,
		opts:                opts,
		pingTimeoutS:        pingS,
		pulseRefreshMs:      pulseMs,
		shardPingTimeoutS:   result.ShardPingTimeoutS,
		shardPulseTimeoutMs: result.ShardPulseTimeoutMs,
	}
	handedOff = true
	conn.start(time.Duration(pingS) * time.Second)
	return creator, nil
}
