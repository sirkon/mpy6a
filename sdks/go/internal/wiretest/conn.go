package wiretest

import (
	"context"
	"errors"
	"fmt"
	"math"
	"net"
	"sync"
	"time"
)

const (
	// DefaultClientPingTimeoutS is the client ping timeout used when
	// DialOptions leaves ClientPingTimeoutS zero. It satisfies the strict
	// handshake predicate for the acceptance shard's 3s threshold.
	DefaultClientPingTimeoutS uint64 = 1

	// DefaultClientPulseRefreshMs is the client pulse refresh used when
	// DialOptions leaves ClientPulseRefreshMs zero.
	DefaultClientPulseRefreshMs uint64 = 250

	// DefaultHandshakeTimeout bounds a direct or reverse greeting when the
	// options leave HandshakeTimeout zero.
	DefaultHandshakeTimeout = 5 * time.Second
)

// DialOptions configures the raw direct client handshake. The zero value is a
// creator-only connection using protocol-safe liveness defaults.
type DialOptions struct {
	// Version overrides the handshake version (zero selects ProtocolVersion).
	// A non-default value is useful only for refusal tests.
	Version uint16

	// CompensatorName declares a direct compensator connection when non-empty.
	CompensatorName string

	// Excluded lists index ids the client asks the front not to assign.
	Excluded []uint16

	// ClientPingTimeoutS and ClientPulseRefreshMs are sent in the handshake.
	// Zero selects the package defaults.
	ClientPingTimeoutS   uint64
	ClientPulseRefreshMs uint64

	// HandshakeTimeout bounds the greeting; zero selects
	// DefaultHandshakeTimeout.
	HandshakeTimeout time.Duration
}

func (o DialOptions) effectivePing() uint64 {
	if o.ClientPingTimeoutS == 0 {
		return DefaultClientPingTimeoutS
	}
	return o.ClientPingTimeoutS
}

func (o DialOptions) effectivePulse() uint64 {
	if o.ClientPulseRefreshMs == 0 {
		return DefaultClientPulseRefreshMs
	}
	return o.ClientPulseRefreshMs
}

func (o DialOptions) effectiveVersion() uint16 {
	if o.Version == 0 {
		return ProtocolVersion
	}
	return o.Version
}

func validateDialOptions(o DialOptions) (ping, pulse uint64, err error) {
	ping = o.effectivePing()
	pulse = o.effectivePulse()
	if ping < 1 || ping > 65535 {
		return 0, 0, fmt.Errorf("%w: client ping timeout %d out of range 1..65535", ErrInvalidArgs, ping)
	}
	if pulse < 1 || pulse > 65535 {
		return 0, 0, fmt.Errorf("%w: client pulse refresh %d out of range 1..65535", ErrInvalidArgs, pulse)
	}
	if len(o.CompensatorName) > MaxCompensatorName {
		return 0, 0, fmt.Errorf("%w: compensator name length %d exceeds %d", ErrInvalidArgs, len(o.CompensatorName), MaxCompensatorName)
	}
	return ping, pulse, nil
}

// validTimeoutPair checks the strict protocol predicate
// 1 <= client <= 65535 and shard > 2*client with overflow-safe arithmetic.
func validTimeoutPair(client, shard uint64) bool {
	if client < 1 || client > 65535 {
		return false
	}
	if client > math.MaxUint64/2 {
		return false
	}
	return shard > 2*client
}

func handshakeContext(parent context.Context, timeout time.Duration) (context.Context, context.CancelFunc) {
	if parent == nil {
		parent = context.Background()
	}
	if timeout <= 0 {
		timeout = DefaultHandshakeTimeout
	}
	return context.WithTimeout(parent, timeout)
}

func isCodecError(err error) bool {
	for _, target := range []error{
		ErrBadFrameLength,
		ErrTruncated,
		ErrTrailingBytes,
		ErrUnknownOp,
		ErrInvalidArgs,
		ErrInvalidTag,
		ErrInvalidBool,
		ErrInvalidDescription,
		ErrInvalidVarint,
		ErrFrameTooLarge,
	} {
		if errors.Is(err, target) {
			return true
		}
	}
	return false
}

func classifyConnError(ctx context.Context, op Op, err error) error {
	if err == nil {
		return nil
	}
	if ctx != nil && ctx.Err() != nil {
		return ctx.Err()
	}
	if isCodecError(err) {
		return err
	}
	return &DisconnectError{Op: op, Err: err}
}

// runWithContext runs one net.Conn operation and makes context cancellation or
// deadline interrupt blocking I/O by setting an immediate deadline.
func runWithContext(ctx context.Context, nc net.Conn, fn func() error) error {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	var wg sync.WaitGroup
	wg.Add(1)
	stop := context.AfterFunc(ctx, func() {
		defer wg.Done()
		_ = nc.SetDeadline(time.Now())
	})
	err := fn()
	if !stop() {
		wg.Wait()
	}
	_ = nc.SetDeadline(time.Time{})
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return ctxErr
		}
	}
	return err
}

func readFrameContext(ctx context.Context, nc net.Conn) (Frame, error) {
	var frame Frame
	err := runWithContext(ctx, nc, func() error {
		f, err := ReadFrame(nc)
		if err != nil {
			return err
		}
		frame = f
		return nil
	})
	if err != nil {
		return Frame{}, err
	}
	return frame, nil
}

func writeFrameContext(ctx context.Context, nc net.Conn, f Frame) error {
	frameBytes, err := EncodeFrame(f)
	if err != nil {
		return err
	}
	return runWithContext(ctx, nc, func() error {
		for len(frameBytes) > 0 {
			n, err := nc.Write(frameBytes)
			if err != nil {
				return err
			}
			if n <= 0 || n > len(frameBytes) {
				return fmt.Errorf("wiretest: short write: %d of %d bytes", n, len(frameBytes))
			}
			frameBytes = frameBytes[n:]
		}
		return nil
	})
}

// Conn is one raw wire connection after its handshake. It performs no
// background pulse scheduling or automatic protocol traffic; ReadFrame returns
// whatever the shard sends and WriteFrame sends exactly one frame. A Conn is
// intended for sequential use from one test goroutine.
type Conn struct {
	nc net.Conn

	// Handshake-derived metadata. IndexID and NumIndexes come from the direct
	// handshake_result or the reverse handshake_reverse frame; shard timeouts
	// come from the same frame.
	IndexID              uint16
	NumIndexes           uint16
	CompensatorName      string
	ShardPingTimeoutS    uint64
	ShardPulseTimeoutMs  uint64
	ClientPingTimeoutS   uint64
	ClientPulseRefreshMs uint64
	Reverse              bool

	nextCorrelation uint64
}

func newConn(nc net.Conn, opts DialOptions, ping, pulse uint64) *Conn {
	return &Conn{
		nc:                   nc,
		CompensatorName:      opts.CompensatorName,
		ClientPingTimeoutS:   ping,
		ClientPulseRefreshMs: pulse,
	}
}

// DialDirect dials address and performs the direct handshake, returning a raw
// connection with no automatic pulse or background reader. CompensatorName
// selects a compensator-capable direct connection; empty selects a creator.
func DialDirect(ctx context.Context, address string, opts DialOptions) (*Conn, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	ping, pulse, err := validateDialOptions(opts)
	if err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	var d net.Dialer
	nc, err := d.DialContext(ctx, "tcp", address)
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxErr
		}
		return nil, err
	}
	conn, err := handshakeDirect(ctx, nc, opts, ping, pulse)
	if err != nil {
		_ = nc.Close()
		return nil, err
	}
	return conn, nil
}

// DialCreator performs a direct creator handshake. The compensator name must
// be empty; use DialCompensator for a compensator-capable direct connection.
func DialCreator(ctx context.Context, address string, opts DialOptions) (*Conn, error) {
	if opts.CompensatorName != "" {
		return nil, fmt.Errorf("%w: creator handshake requires an empty compensator name", ErrInvalidArgs)
	}
	return DialDirect(ctx, address, opts)
}

// DialCompensator performs a direct handshake with a non-empty compensator
// name, making the connection eligible for compensation deliveries.
func DialCompensator(ctx context.Context, address string, opts DialOptions) (*Conn, error) {
	if opts.CompensatorName == "" {
		return nil, fmt.Errorf("%w: compensator handshake requires a non-empty compensator name", ErrInvalidArgs)
	}
	return DialDirect(ctx, address, opts)
}

func handshakeDirect(parent context.Context, nc net.Conn, opts DialOptions, ping, pulse uint64) (*Conn, error) {
	hctx, cancel := handshakeContext(parent, opts.HandshakeTimeout)
	defer cancel()

	req := Frame{Op: OpHandshake, Args: Handshake{
		Version:              opts.effectiveVersion(),
		Excluded:             opts.Excluded,
		Compensator:          opts.CompensatorName,
		ClientPingTimeoutS:   ping,
		ClientPulseRefreshMs: pulse,
	}}
	if err := writeFrameContext(hctx, nc, req); err != nil {
		return nil, classifyConnError(hctx, OpHandshake, err)
	}
	reply, err := readFrameContext(hctx, nc)
	if err != nil {
		return nil, classifyConnError(hctx, OpHandshake, err)
	}
	if reply.Op != OpHandshakeResult {
		return nil, fmt.Errorf("wiretest: unexpected handshake response %s", reply.Op)
	}
	result, ok := reply.Args.(HandshakeResult)
	if !ok {
		return nil, fmt.Errorf("wiretest: malformed handshake_result arguments %T", reply.Args)
	}
	if result.Err != nil {
		return nil, &Refusal{
			Op:          OpHandshake,
			Code:        result.Err.Code,
			Description: result.Err.Description,
		}
	}
	if !validTimeoutPair(ping, result.ShardPingTimeoutS) {
		return nil, fmt.Errorf(
			"wiretest: shard ping timeout %d does not satisfy 2*%d < shard",
			result.ShardPingTimeoutS, ping,
		)
	}
	if !validTimeoutPair(pulse, result.ShardPulseTimeoutMs) {
		return nil, fmt.Errorf(
			"wiretest: shard pulse timeout %d does not satisfy 2*%d < shard",
			result.ShardPulseTimeoutMs, pulse,
		)
	}

	conn := newConn(nc, opts, ping, pulse)
	conn.IndexID = result.IndexID
	conn.NumIndexes = result.NumIndexes
	conn.ShardPingTimeoutS = result.ShardPingTimeoutS
	conn.ShardPulseTimeoutMs = result.ShardPulseTimeoutMs
	return conn, nil
}

// ReadFrame reads exactly one frame from the connection. Server pings are
// returned to the caller, not answered automatically.
func (c *Conn) ReadFrame(ctx context.Context) (Frame, error) {
	return readFrameContext(ctx, c.nc)
}

// WriteFrame writes exactly one raw frame to the connection.
func (c *Conn) WriteFrame(ctx context.Context, f Frame) error {
	return writeFrameContext(ctx, c.nc, f)
}

// CloseRaw closes the TCP socket without sending close_conn, so the shard sees
// an abrupt connection loss.
func (c *Conn) CloseRaw() error {
	return c.nc.Close()
}

// CloseProtocol sends close_conn and then closes the local socket. The shard
// sends no reply frame.
func (c *Conn) CloseProtocol(ctx context.Context) error {
	err := c.WriteFrame(ctx, Frame{Op: OpCloseConn, Args: Empty{}})
	closeErr := c.nc.Close()
	if err != nil {
		return err
	}
	return closeErr
}

// Busy sends a busy report frame. The shard sends no reply.
func (c *Conn) Busy(ctx context.Context, cpu, io, mem float32, force uint8) error {
	return c.WriteFrame(ctx, Frame{Op: OpBusy, Args: Busy{
		CPU: cpu, IO: io, Mem: mem, Force: force,
	}})
}

func (c *Conn) roundTrip(ctx context.Context, op Op, request Frame, accept func(Frame) error) error {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := c.WriteFrame(ctx, request); err != nil {
		return classifyConnError(ctx, op, err)
	}
	for {
		frame, err := c.ReadFrame(ctx)
		if err != nil {
			return classifyConnError(ctx, op, err)
		}
		if frame.Op == OpPing {
			if err := c.WriteFrame(ctx, Frame{Op: OpCommitPing, Args: Empty{}}); err != nil {
				return classifyConnError(ctx, op, err)
			}
			continue
		}
		return accept(frame)
	}
}

func checkCommitSession(op Op, expected Op, wantID ID, frame Frame) error {
	if frame.Op != expected {
		return fmt.Errorf("wiretest: unexpected frame %s while waiting for %s", frame.Op, expected)
	}
	args, ok := frame.Args.(CommitSession)
	if !ok {
		return fmt.Errorf("wiretest: malformed %s arguments %T", expected, frame.Args)
	}
	if args.SessionID != wantID {
		return fmt.Errorf("wiretest: %s session id %s does not match request %s", expected, args.SessionID, wantID)
	}
	if args.Err != nil {
		return &Refusal{Op: op, Code: args.Err.Code, Description: args.Err.Description}
	}
	return nil
}

// Create sends create and waits for the matching commit_create. A shard
// refusal is returned as *Refusal; a lost connection as *DisconnectError.
func (c *Conn) Create(ctx context.Context, compensator string, payload []byte) (ID, error) {
	c.nextCorrelation++
	corr := c.nextCorrelation
	var id ID
	op := OpCreate
	err := c.roundTrip(ctx, op,
		Frame{Op: op, Args: Create{
			CorrelationID: corr,
			Compensator:   compensator,
			Payload:       payload,
		}},
		func(frame Frame) error {
			if frame.Op != OpCommitCreate {
				return fmt.Errorf("wiretest: unexpected frame %s while waiting for commit_create", frame.Op)
			}
			args, ok := frame.Args.(CommitCreate)
			if !ok {
				return fmt.Errorf("wiretest: malformed commit_create arguments %T", frame.Args)
			}
			if args.CorrelationID != corr {
				return fmt.Errorf("wiretest: commit_create correlation %d does not match %d", args.CorrelationID, corr)
			}
			if args.Err != nil {
				return &Refusal{Op: op, Code: args.Err.Code, Description: args.Err.Description}
			}
			id = args.SessionID
			return nil
		})
	if err != nil {
		return ID{}, err
	}
	return id, nil
}

// Append sends append and waits for commit_append.
func (c *Conn) Append(ctx context.Context, sessionID ID, payload []byte) error {
	op := OpAppend
	return c.roundTrip(ctx, op,
		Frame{Op: op, Args: Append{SessionID: sessionID, Payload: payload}},
		func(frame Frame) error {
			return checkCommitSession(op, OpCommitAppend, sessionID, frame)
		})
}

// Overwrite sends overwrite and waits for commit_overwrite.
func (c *Conn) Overwrite(ctx context.Context, sessionID ID, payload []byte) error {
	op := OpOverwrite
	return c.roundTrip(ctx, op,
		Frame{Op: op, Args: Overwrite{SessionID: sessionID, Payload: payload}},
		func(frame Frame) error {
			return checkCommitSession(op, OpCommitOverwrite, sessionID, frame)
		})
}

// CloseSession sends close_session and waits for commit_close.
func (c *Conn) CloseSession(ctx context.Context, sessionID ID) error {
	op := OpCloseSession
	return c.roundTrip(ctx, op,
		Frame{Op: op, Args: CloseSession{SessionID: sessionID}},
		func(frame Frame) error {
			return checkCommitSession(op, OpCommitClose, sessionID, frame)
		})
}

// Repeat sends repeat and waits for commit_repeat. TimeoutSecs is sent as
// given, including zero for refusal tests.
func (c *Conn) Repeat(ctx context.Context, sessionID ID, timeoutSecs uint64) error {
	op := OpRepeat
	return c.roundTrip(ctx, op,
		Frame{Op: op, Args: Repeat{SessionID: sessionID, TimeoutSecs: timeoutSecs}},
		func(frame Frame) error {
			return checkCommitSession(op, OpCommitRepeat, sessionID, frame)
		})
}

// Pulse sends pulse and waits for commit_pulse. It is explicit so raw tests
// retain full control over session liveness.
func (c *Conn) Pulse(ctx context.Context, sessionID ID) error {
	op := OpPulse
	return c.roundTrip(ctx, op,
		Frame{Op: op, Args: Pulse{SessionID: sessionID}},
		func(frame Frame) error {
			return checkCommitSession(op, OpCommitPulse, sessionID, frame)
		})
}

// Ack sends commit_compensation_delivery acknowledging sequence seqID for
// sessionID. It is always explicit; the connection never acknowledges frames
// on its own.
func (c *Conn) Ack(ctx context.Context, sessionID ID, seqID uint64) error {
	return c.AckError(ctx, sessionID, seqID, nil)
}

// AckError sends commit_compensation_delivery with an explicit commit_error
// tail, which fails the delivery attempt at the shard.
func (c *Conn) AckError(ctx context.Context, sessionID ID, seqID uint64, commitErr *CommitError) error {
	return c.WriteFrame(ctx, Frame{
		Op: OpCommitCompensation,
		Args: CommitCompensationDelivery{
			SessionID: sessionID,
			SeqID:     seqID,
			Err:       commitErr,
		},
	})
}

// AckDelivery acknowledges d using its implicit head sequence (0) or its
// explicit continuation seq_id.
func (c *Conn) AckDelivery(ctx context.Context, d CompensationDelivery) error {
	switch d.MetaTag {
	case 0:
		return c.Ack(ctx, d.SessionID, 0)
	case 1:
		return c.Ack(ctx, d.SessionID, d.SeqID)
	default:
		return fmt.Errorf("%w: delivery meta_tag %d", ErrInvalidTag, d.MetaTag)
	}
}

// ReadDelivery reads frames until one compensation_delivery frame arrives,
// answering connection pings with commit_ping. It never acknowledges the
// delivery; the caller decides the cumulative ack sequence or early close.
func (c *Conn) ReadDelivery(ctx context.Context) (CompensationDelivery, error) {
	op := OpCompensationDelivery
	for {
		frame, err := c.ReadFrame(ctx)
		if err != nil {
			return CompensationDelivery{}, classifyConnError(ctx, op, err)
		}
		switch frame.Op {
		case OpPing:
			if err := c.WriteFrame(ctx, Frame{Op: OpCommitPing, Args: Empty{}}); err != nil {
				return CompensationDelivery{}, classifyConnError(ctx, op, err)
			}
			continue
		case OpCompensationDelivery:
			args, ok := frame.Args.(CompensationDelivery)
			if !ok {
				return CompensationDelivery{}, fmt.Errorf("wiretest: malformed compensation_delivery arguments %T", frame.Args)
			}
			return args, nil
		default:
			return CompensationDelivery{}, fmt.Errorf(
				"wiretest: unexpected frame %s while waiting for compensation_delivery", frame.Op,
			)
		}
	}
}
