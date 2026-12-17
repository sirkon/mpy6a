package wiretest

import (
	"context"
	"fmt"
	"net"
	"time"
)

// ReverseOptions configures the compensator side of a shard-initiated reverse
// handshake.
type ReverseOptions struct {
	// Compensator, when non-empty, requires the shard's requested name to
	// match it exactly. When empty, any non-empty requested name is accepted
	// and confirmed.
	Compensator string

	// ClientPingTimeoutS and ClientPulseRefreshMs are the values the
	// compensator announces in handshake_reverse_result. Zero selects the
	// package defaults.
	ClientPingTimeoutS   uint64
	ClientPulseRefreshMs uint64

	// HandshakeTimeout bounds the reverse greeting; zero selects
	// DefaultHandshakeTimeout.
	HandshakeTimeout time.Duration
}

func (o ReverseOptions) effectivePing() uint64 {
	if o.ClientPingTimeoutS == 0 {
		return DefaultClientPingTimeoutS
	}
	return o.ClientPingTimeoutS
}

func (o ReverseOptions) effectivePulse() uint64 {
	if o.ClientPulseRefreshMs == 0 {
		return DefaultClientPulseRefreshMs
	}
	return o.ClientPulseRefreshMs
}

func validateReverseOptions(o ReverseOptions) (ping, pulse uint64, err error) {
	ping = o.effectivePing()
	pulse = o.effectivePulse()
	if ping < 1 || ping > 65535 {
		return 0, 0, fmt.Errorf("%w: client ping timeout %d out of range 1..65535", ErrInvalidArgs, ping)
	}
	if pulse < 1 || pulse > 65535 {
		return 0, 0, fmt.Errorf("%w: client pulse refresh %d out of range 1..65535", ErrInvalidArgs, pulse)
	}
	if len(o.Compensator) > MaxCompensatorName {
		return 0, 0, fmt.Errorf("%w: compensator name length %d exceeds %d", ErrInvalidArgs, len(o.Compensator), MaxCompensatorName)
	}
	return ping, pulse, nil
}

func writeReverseRefusal(ctx context.Context, nc net.Conn, code ErrorCode) error {
	return writeFrameContext(ctx, nc, Frame{
		Op: OpHandshakeReverseResult,
		Args: HandshakeReverseResult{
			Err: &CommitError{Code: code, Description: code.Name()},
		},
	})
}

// ReverseHandshake performs the compensator side of a reverse greeting on an
// already accepted connection. On refusal it writes handshake_reverse_result
// with status 1 and returns an error; the caller closes the socket. On
// success the returned Conn carries the confirmed name, shard timeouts, and
// calling index metadata from handshake_reverse.
func ReverseHandshake(parent context.Context, nc net.Conn, opts ReverseOptions) (*Conn, error) {
	ping, pulse, err := validateReverseOptions(opts)
	if err != nil {
		return nil, err
	}
	hctx, cancel := handshakeContext(parent, opts.HandshakeTimeout)
	defer cancel()

	frame, err := readFrameContext(hctx, nc)
	if err != nil {
		if isCodecError(err) && hctx.Err() == nil {
			_ = writeReverseRefusal(hctx, nc, CodeProtocolError)
		}
		return nil, classifyConnError(hctx, OpHandshakeReverse, err)
	}
	if frame.Op != OpHandshakeReverse {
		_ = writeReverseRefusal(hctx, nc, CodeBadGreet)
		return nil, fmt.Errorf("wiretest: reverse handshake: unexpected op %s (sent %s)", frame.Op, CodeBadGreet.Name())
	}
	req, ok := frame.Args.(HandshakeReverse)
	if !ok {
		_ = writeReverseRefusal(hctx, nc, CodeProtocolError)
		return nil, fmt.Errorf("wiretest: reverse handshake: malformed handshake_reverse arguments %T", frame.Args)
	}
	if req.Version != ProtocolVersion {
		_ = writeReverseRefusal(hctx, nc, CodeVersionMismatch)
		return nil, fmt.Errorf("wiretest: reverse handshake: unsupported version %d (sent %s)", req.Version, CodeVersionMismatch.Name())
	}
	if req.Compensator == "" || (opts.Compensator != "" && req.Compensator != opts.Compensator) {
		_ = writeReverseRefusal(hctx, nc, CodeUnsupportedComp)
		return nil, fmt.Errorf("wiretest: reverse handshake: unsupported compensator %q (sent %s)", req.Compensator, CodeUnsupportedComp.Name())
	}
	if !validTimeoutPair(ping, req.ShardPingTimeoutS) {
		_ = writeReverseRefusal(hctx, nc, CodePingTimeoutMismatch)
		return nil, fmt.Errorf(
			"wiretest: reverse handshake: shard ping timeout %d does not satisfy 2*%d < shard (sent %s)",
			req.ShardPingTimeoutS, ping, CodePingTimeoutMismatch.Name(),
		)
	}
	if !validTimeoutPair(pulse, req.ShardPulseTimeoutMs) {
		_ = writeReverseRefusal(hctx, nc, CodePulseTimeoutMismatch)
		return nil, fmt.Errorf(
			"wiretest: reverse handshake: shard pulse timeout %d does not satisfy 2*%d < shard (sent %s)",
			req.ShardPulseTimeoutMs, pulse, CodePulseTimeoutMismatch.Name(),
		)
	}

	confirmed := req.Compensator
	if opts.Compensator != "" {
		confirmed = opts.Compensator
	}
	reply := Frame{Op: OpHandshakeReverseResult, Args: HandshakeReverseResult{
		Compensator:          confirmed,
		ClientPingTimeoutS:   ping,
		ClientPulseRefreshMs: pulse,
	}}
	if err := writeFrameContext(hctx, nc, reply); err != nil {
		return nil, classifyConnError(hctx, OpHandshakeReverse, err)
	}

	conn := &Conn{
		nc:                   nc,
		IndexID:              req.IndexID,
		NumIndexes:           req.NumIndexes,
		CompensatorName:      confirmed,
		ShardPingTimeoutS:    req.ShardPingTimeoutS,
		ShardPulseTimeoutMs:  req.ShardPulseTimeoutMs,
		ClientPingTimeoutS:   ping,
		ClientPulseRefreshMs: pulse,
		Reverse:              true,
	}
	return conn, nil
}

func acceptWithContext(ctx context.Context, ln net.Listener) (net.Conn, error) {
	type result struct {
		nc  net.Conn
		err error
	}
	ch := make(chan result, 1)
	go func() {
		nc, err := ln.Accept()
		ch <- result{nc: nc, err: err}
	}()
	select {
	case res := <-ch:
		if res.err != nil {
			return nil, res.err
		}
		return res.nc, nil
	case <-ctx.Done():
		if tl, ok := ln.(*net.TCPListener); ok {
			_ = tl.SetDeadline(time.Now())
		} else {
			_ = ln.Close()
		}
		res := <-ch
		if tl, ok := ln.(*net.TCPListener); ok {
			_ = tl.SetDeadline(time.Time{})
		}
		if res.nc != nil {
			_ = res.nc.Close()
		}
		return nil, ctx.Err()
	}
}

// AcceptReverse accepts one shard-initiated connection from ln and completes
// the compensator side of the reverse handshake.
func AcceptReverse(ctx context.Context, ln net.Listener, opts ReverseOptions) (*Conn, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	nc, err := acceptWithContext(ctx, ln)
	if err != nil {
		return nil, err
	}
	conn, err := ReverseHandshake(ctx, nc, opts)
	if err != nil {
		_ = nc.Close()
		return nil, err
	}
	return conn, nil
}
