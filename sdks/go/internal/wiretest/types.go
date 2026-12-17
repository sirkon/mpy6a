package wiretest

import (
	"encoding/hex"
	"fmt"
)

const (
	// ProtocolVersion is the only handshake version supported by the wire
	// protocol.
	ProtocolVersion uint16 = 1

	// FrameCap is the largest complete frame, length prefix included.
	FrameCap = 4096

	// FramePrefix is the two-byte little-endian body length prefix.
	FramePrefix = 2

	// MaxFrameBody is the largest legal frame body.
	MaxFrameBody = FrameCap - FramePrefix

	// MaxDescription is the largest diagnostic description a commit_error may
	// carry.
	MaxDescription = 256

	// MaxCompensatorName is the largest compensator name the registry accepts.
	MaxCompensatorName = 255
)

// ID is a 128-bit session identifier in wire order (low u64 half first).
type ID [16]byte

func (id ID) String() string {
	return hex.EncodeToString(id[:])
}

// Op is the one-byte operation code at the start of every frame body.
type Op uint8

const (
	OpHandshake              Op = 0x00
	OpHandshakeResult        Op = 0x01
	OpHandshakeReverse       Op = 0x02
	OpHandshakeReverseResult Op = 0x03
	OpPing                   Op = 0x04
	OpCommitPing             Op = 0x05
	OpBusy                   Op = 0x06
	OpCloseConn              Op = 0x07
	OpCreate                 Op = 0x10
	OpAppend                 Op = 0x11
	OpOverwrite              Op = 0x12
	OpCloseSession           Op = 0x13
	OpRepeat                 Op = 0x14
	OpPulse                  Op = 0x15
	OpCommitCreate           Op = 0x20
	OpCommitAppend           Op = 0x21
	OpCommitOverwrite        Op = 0x22
	OpCommitClose            Op = 0x23
	OpCommitRepeat           Op = 0x24
	OpCommitPulse            Op = 0x25
	OpCompensationDelivery   Op = 0x30
	OpCommitCompensation     Op = 0x31
)

// AllOps lists every assigned operation code in numeric order.
var AllOps = []Op{
	OpHandshake,
	OpHandshakeResult,
	OpHandshakeReverse,
	OpHandshakeReverseResult,
	OpPing,
	OpCommitPing,
	OpBusy,
	OpCloseConn,
	OpCreate,
	OpAppend,
	OpOverwrite,
	OpCloseSession,
	OpRepeat,
	OpPulse,
	OpCommitCreate,
	OpCommitAppend,
	OpCommitOverwrite,
	OpCommitClose,
	OpCommitRepeat,
	OpCommitPulse,
	OpCompensationDelivery,
	OpCommitCompensation,
}

func (op Op) known() bool {
	switch op {
	case OpHandshake,
		OpHandshakeResult,
		OpHandshakeReverse,
		OpHandshakeReverseResult,
		OpPing,
		OpCommitPing,
		OpBusy,
		OpCloseConn,
		OpCreate,
		OpAppend,
		OpOverwrite,
		OpCloseSession,
		OpRepeat,
		OpPulse,
		OpCommitCreate,
		OpCommitAppend,
		OpCommitOverwrite,
		OpCommitClose,
		OpCommitRepeat,
		OpCommitPulse,
		OpCompensationDelivery,
		OpCommitCompensation:
		return true
	default:
		return false
	}
}

func (op Op) allowsEmptyBody() bool {
	switch op {
	case OpPing, OpCommitPing, OpCloseConn:
		return true
	default:
		return false
	}
}

func (op Op) String() string {
	switch op {
	case OpHandshake:
		return "handshake"
	case OpHandshakeResult:
		return "handshake_result"
	case OpHandshakeReverse:
		return "handshake_reverse"
	case OpHandshakeReverseResult:
		return "handshake_reverse_result"
	case OpPing:
		return "ping"
	case OpCommitPing:
		return "commit_ping"
	case OpBusy:
		return "busy"
	case OpCloseConn:
		return "close_conn"
	case OpCreate:
		return "create"
	case OpAppend:
		return "append"
	case OpOverwrite:
		return "overwrite"
	case OpCloseSession:
		return "close_session"
	case OpRepeat:
		return "repeat"
	case OpPulse:
		return "pulse"
	case OpCommitCreate:
		return "commit_create"
	case OpCommitAppend:
		return "commit_append"
	case OpCommitOverwrite:
		return "commit_overwrite"
	case OpCommitClose:
		return "commit_close"
	case OpCommitRepeat:
		return "commit_repeat"
	case OpCommitPulse:
		return "commit_pulse"
	case OpCompensationDelivery:
		return "compensation_delivery"
	case OpCommitCompensation:
		return "commit_compensation_delivery"
	default:
		return fmt.Sprintf("op(0x%02x)", uint8(op))
	}
}

// ErrorCode is a stable numeric wire error code. Unknown codes are preserved.
type ErrorCode uint16

const (
	CodeInternal             ErrorCode = 0x0001
	CodeProtocolError        ErrorCode = 0x0002
	CodeFrameTooLarge        ErrorCode = 0x0003
	CodeBadArgument          ErrorCode = 0x0004
	CodeVersionMismatch      ErrorCode = 0x0005
	CodeBadGreet             ErrorCode = 0x0006
	CodeUnsupportedComp      ErrorCode = 0x0007
	CodeNoIndexAvailable     ErrorCode = 0x0008
	CodePingTimeoutMismatch  ErrorCode = 0x0009
	CodePulseTimeoutMismatch ErrorCode = 0x000A
	CodeNotAccepting         ErrorCode = 0x000B
	CodeBackpressured        ErrorCode = 0x000C
	CodeConsensusRefused     ErrorCode = 0x000D
	CodeUnknownCompensator   ErrorCode = 0x000E
	CodeUnknownSession       ErrorCode = 0x000F
	CodeForeignIndex         ErrorCode = 0x0010
	CodeSessionTooLarge      ErrorCode = 0x0011
)

// Name returns the symbolic protocol name for known codes and a numeric
// representation for unknown codes.
func (c ErrorCode) Name() string {
	switch c {
	case CodeInternal:
		return "internal"
	case CodeProtocolError:
		return "protocol_error"
	case CodeFrameTooLarge:
		return "frame_too_large"
	case CodeBadArgument:
		return "bad_argument"
	case CodeVersionMismatch:
		return "version_mismatch"
	case CodeBadGreet:
		return "bad_greet"
	case CodeUnsupportedComp:
		return "unsupported_compensator"
	case CodeNoIndexAvailable:
		return "no_index_available"
	case CodePingTimeoutMismatch:
		return "ping_timeout_mismatch"
	case CodePulseTimeoutMismatch:
		return "pulse_timeout_mismatch"
	case CodeNotAccepting:
		return "not_accepting"
	case CodeBackpressured:
		return "backpressured"
	case CodeConsensusRefused:
		return "consensus_refused"
	case CodeUnknownCompensator:
		return "unknown_compensator"
	case CodeUnknownSession:
		return "unknown_session"
	case CodeForeignIndex:
		return "foreign_index"
	case CodeSessionTooLarge:
		return "session_too_large"
	default:
		return fmt.Sprintf("0x%04x", uint16(c))
	}
}

func (c ErrorCode) String() string {
	return c.Name()
}

// CommitError is the protocol refusal carried in a commit frame.
type CommitError struct {
	Code        ErrorCode
	Description string
}

func (e *CommitError) Error() string {
	if e == nil {
		return "<nil>"
	}
	if e.Description == "" {
		return fmt.Sprintf("wiretest: protocol error 0x%04x", uint16(e.Code))
	}
	return fmt.Sprintf("wiretest: protocol error 0x%04x: %s", uint16(e.Code), e.Description)
}

// Refusal reports a shard refusal received in a handshake or commit response.
type Refusal struct {
	Op          Op
	Code        ErrorCode
	Description string
}

func (r *Refusal) Error() string {
	if r == nil {
		return "<nil>"
	}
	if r.Description == "" {
		return fmt.Sprintf("wiretest: %s refused with %s (0x%04x)", r.Op, r.Code.Name(), uint16(r.Code))
	}
	return fmt.Sprintf("wiretest: %s refused with %s (0x%04x): %s", r.Op, r.Code.Name(), uint16(r.Code), r.Description)
}

// DisconnectError reports a transport failure while waiting for a response.
type DisconnectError struct {
	Op  Op
	Err error
}

func (e *DisconnectError) Error() string {
	if e == nil {
		return "<nil>"
	}
	if e.Err == nil {
		return fmt.Sprintf("wiretest: connection lost while waiting for %s", e.Op)
	}
	return fmt.Sprintf("wiretest: connection lost while waiting for %s: %v", e.Op, e.Err)
}

func (e *DisconnectError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Err
}

// Frame pairs an operation code with its typed arguments. Arguments always use
// the value types declared below.
type Frame struct {
	Op   Op
	Args any
}

// Empty is the argument type of argument-free operations.
type Empty struct{}

type Handshake struct {
	Version              uint16
	Excluded             []uint16
	Compensator          string
	ClientPingTimeoutS   uint64
	ClientPulseRefreshMs uint64
}

type HandshakeResult struct {
	IndexID             uint16
	NumIndexes          uint16
	ShardPingTimeoutS   uint64
	ShardPulseTimeoutMs uint64
	Err                 *CommitError
}

type HandshakeReverse struct {
	Version             uint16
	Compensator         string
	IndexID             uint16
	NumIndexes          uint16
	ShardPingTimeoutS   uint64
	ShardPulseTimeoutMs uint64
}

type HandshakeReverseResult struct {
	Compensator          string
	ClientPingTimeoutS   uint64
	ClientPulseRefreshMs uint64
	Err                  *CommitError
}

type Busy struct {
	CPU   float32
	IO    float32
	Mem   float32
	Force uint8
}

type Create struct {
	CorrelationID uint64
	Compensator   string
	Payload       []byte
}

type Append struct {
	SessionID ID
	Payload   []byte
}

type Overwrite struct {
	SessionID ID
	Payload   []byte
}

type CloseSession struct {
	SessionID ID
}

type Repeat struct {
	SessionID   ID
	TimeoutSecs uint64
}

type Pulse struct {
	SessionID ID
}

type CommitCreate struct {
	CorrelationID uint64
	SessionID     ID
	Err           *CommitError
}

type CommitSession struct {
	SessionID ID
	Err       *CommitError
}

type CompensationDelivery struct {
	SessionID  ID
	MetaTag    uint8
	OriginalID ID     // head frame only (MetaTag == 0)
	Repeats    uint64 // head frame only (MetaTag == 0)
	SeqID      uint64 // continuation only (MetaTag == 1)
	Final      bool
	Payload    []byte
}

// HeadDelivery builds a head compensation_delivery frame (meta_tag = 0).
func HeadDelivery(sessionID, originalID ID, repeats uint64, final bool, payload []byte) CompensationDelivery {
	return CompensationDelivery{
		SessionID:  sessionID,
		MetaTag:    0,
		OriginalID: originalID,
		Repeats:    repeats,
		Final:      final,
		Payload:    payload,
	}
}

// ContinuationDelivery builds a continuation compensation_delivery frame
// (meta_tag = 1).
func ContinuationDelivery(sessionID ID, seqID uint64, final bool, payload []byte) CompensationDelivery {
	return CompensationDelivery{
		SessionID: sessionID,
		MetaTag:   1,
		SeqID:     seqID,
		Final:     final,
		Payload:   payload,
	}
}

type CommitCompensationDelivery struct {
	SessionID ID
	SeqID     uint64
	Err       *CommitError
}
