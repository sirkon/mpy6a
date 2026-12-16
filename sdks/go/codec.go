package mpy6a

import (
	"encoding/binary"
	"errors"
	"math"
)

const (
	// protocolVersion is the only handshake version supported by the wire
	// protocol.
	protocolVersion uint16 = 1

	// maxName is the largest compensator name the registry accepts.
	maxName = 255

	// maxDesc is the largest diagnostic description a commit_error may carry.
	maxDesc = 256

	// maxCompensators is the largest number of declared compensators.
	maxCompensators = 1024
)

// Codec-layer errors. Public codec functions wrap these in *CodecError with
// the wire error code where the protocol defines one.
var (
	errBufferTooSmall     = errors.New("mpy6a: buffer too small")
	errTruncatedInput     = errors.New("mpy6a: truncated input")
	errTrailingBytes      = errors.New("mpy6a: trailing bytes")
	errCorruptInput       = errors.New("mpy6a: corrupt input")
	errUnknownOp          = errors.New("mpy6a: unknown operation")
	errInvalidClass       = errors.New("mpy6a: wrong arguments for operation")
	errInvalidBool        = errors.New("mpy6a: invalid bool")
	errInvalidTag         = errors.New("mpy6a: invalid tag")
	errInvalidDescription = errors.New("mpy6a: invalid description")
	errBadFrameLength     = errors.New("mpy6a: bad frame length")
)

// wireOp is the one-byte operation code at the start of every frame body.
type wireOp uint8

const (
	opHandshake              wireOp = 0x00
	opHandshakeResult        wireOp = 0x01
	opHandshakeReverse       wireOp = 0x02
	opHandshakeReverseResult wireOp = 0x03
	opPing                   wireOp = 0x04
	opCommitPing             wireOp = 0x05
	opBusy                   wireOp = 0x06
	opCloseConn              wireOp = 0x07
	opCreate                 wireOp = 0x10
	opAppend                 wireOp = 0x11
	opOverwrite              wireOp = 0x12
	opCloseSession           wireOp = 0x13
	opRepeat                 wireOp = 0x14
	opPulse                  wireOp = 0x15
	opCommitCreate           wireOp = 0x20
	opCommitAppend           wireOp = 0x21
	opCommitOverwrite        wireOp = 0x22
	opCommitClose            wireOp = 0x23
	opCommitRepeat           wireOp = 0x24
	opCommitPulse            wireOp = 0x25
	opCompensationDelivery   wireOp = 0x30
	opCommitCompensationAck  wireOp = 0x31
)

// opClass is the range class of an operation code.
type opClass uint8

const (
	classControl opClass = iota
	classSession
	classCommit
	classCompensation
)

func (c opClass) String() string {
	switch c {
	case classControl:
		return "control"
	case classSession:
		return "session"
	case classCommit:
		return "commit"
	case classCompensation:
		return "compensation"
	default:
		return "unknown"
	}
}

// classOf returns the class of code, or false when the code is outside all
// four classes (0x40..0xFF).
func classOf(code uint8) (opClass, bool) {
	switch {
	case code <= 0x0F:
		return classControl, true
	case code <= 0x1F:
		return classSession, true
	case code <= 0x2F:
		return classCommit, true
	case code <= 0x3F:
		return classCompensation, true
	default:
		return 0, false
	}
}

// opOf maps an operation code byte to its assigned operation. Unassigned codes
// inside a class range and codes without a class are rejected.
func opOf(code uint8) (wireOp, error) {
	switch wireOp(code) {
	case opHandshake,
		opHandshakeResult,
		opHandshakeReverse,
		opHandshakeReverseResult,
		opPing,
		opCommitPing,
		opBusy,
		opCloseConn,
		opCreate,
		opAppend,
		opOverwrite,
		opCloseSession,
		opRepeat,
		opPulse,
		opCommitCreate,
		opCommitAppend,
		opCommitOverwrite,
		opCommitClose,
		opCommitRepeat,
		opCommitPulse,
		opCompensationDelivery,
		opCommitCompensationAck:
		return wireOp(code), nil
	default:
		return 0, errUnknownOp
	}
}

// isOneByteBodyOp reports whether a one-byte frame body is legal for code.
func isOneByteBodyOp(code uint8) bool {
	switch wireOp(code) {
	case opPing, opCommitPing, opCloseConn:
		return true
	default:
		return false
	}
}

// Wire error codes. The numeric namespace is stable and never reused.
const (
	codeInternal             uint16 = 0x0001
	codeProtocolError        uint16 = 0x0002
	codeFrameTooLarge        uint16 = 0x0003
	codeBadArgument          uint16 = 0x0004
	codeVersionMismatch      uint16 = 0x0005
	codeBadGreet             uint16 = 0x0006
	codeUnsupportedComp      uint16 = 0x0007
	codeNoIndexAvailable     uint16 = 0x0008
	codePingTimeoutMismatch  uint16 = 0x0009
	codePulseTimeoutMismatch uint16 = 0x000A
	codeNotAccepting         uint16 = 0x000B
	codeBackpressured        uint16 = 0x000C
	codeConsensusRefused     uint16 = 0x000D
	codeUnknownCompensator   uint16 = 0x000E
	codeUnknownSession       uint16 = 0x000F
	codeForeignIndex         uint16 = 0x0010
	codeSessionTooLarge      uint16 = 0x0011
)

type errorCodeInfo struct {
	Name       string
	Repeatable bool
	Closes     bool
}

// errorCodeInfoOf returns the classification of a wire error code. Unknown
// codes are unclassified: terminal and non-closing.
func errorCodeInfoOf(code uint16) (errorCodeInfo, bool) {
	switch code {
	case codeInternal:
		return errorCodeInfo{Name: "internal"}, true
	case codeProtocolError:
		return errorCodeInfo{Name: "protocol_error", Closes: true}, true
	case codeFrameTooLarge:
		return errorCodeInfo{Name: "frame_too_large", Closes: true}, true
	case codeBadArgument:
		return errorCodeInfo{Name: "bad_argument"}, true
	case codeVersionMismatch:
		return errorCodeInfo{Name: "version_mismatch", Closes: true}, true
	case codeBadGreet:
		return errorCodeInfo{Name: "bad_greet", Closes: true}, true
	case codeUnsupportedComp:
		return errorCodeInfo{Name: "unsupported_compensator"}, true
	case codeNoIndexAvailable:
		return errorCodeInfo{Name: "no_index_available", Repeatable: true}, true
	case codePingTimeoutMismatch:
		return errorCodeInfo{Name: "ping_timeout_mismatch", Closes: true}, true
	case codePulseTimeoutMismatch:
		return errorCodeInfo{Name: "pulse_timeout_mismatch", Closes: true}, true
	case codeNotAccepting:
		return errorCodeInfo{Name: "not_accepting", Repeatable: true}, true
	case codeBackpressured:
		return errorCodeInfo{Name: "backpressured", Repeatable: true}, true
	case codeConsensusRefused:
		return errorCodeInfo{Name: "consensus_refused"}, true
	case codeUnknownCompensator:
		return errorCodeInfo{Name: "unknown_compensator"}, true
	case codeUnknownSession:
		return errorCodeInfo{Name: "unknown_session"}, true
	case codeForeignIndex:
		return errorCodeInfo{Name: "foreign_index"}, true
	case codeSessionTooLarge:
		return errorCodeInfo{Name: "session_too_large"}, true
	default:
		return errorCodeInfo{}, false
	}
}

// wireCommitError is the protocol refusal embedded in a commit frame.
type wireCommitError struct {
	Code        uint16
	Description string
}

func (e wireCommitError) known() (errorCodeInfo, bool) {
	return errorCodeInfoOf(e.Code)
}

func (e wireCommitError) repeatable() bool {
	info, ok := e.known()
	return ok && info.Repeatable
}

func (e wireCommitError) closes() bool {
	info, ok := e.known()
	return ok && info.Closes
}

// protocolError converts the wire refusal into the public ProtocolError,
// preserving the raw code and description. Unknown codes remain terminal and
// non-closing.
func (e wireCommitError) protocolError() *ProtocolError {
	return &ProtocolError{
		Code:        e.Code,
		Description: e.Description,
		Repeatable:  e.repeatable(),
		Closes:      e.closes(),
	}
}

// codecErrorFor maps an internal codec failure into the public CodecError
// taxonomy. Wire/framing defects retain the protocol_error wire code; local
// encoder misuse has no wire code.
func codecErrorFor(err error) error {
	if err == nil {
		return nil
	}
	if _, ok := err.(*CodecError); ok {
		return err
	}

	var code uint16
	switch {
	case errors.Is(err, errTruncatedInput),
		errors.Is(err, errTrailingBytes),
		errors.Is(err, errCorruptInput),
		errors.Is(err, errUnknownOp),
		errors.Is(err, errInvalidTag),
		errors.Is(err, errInvalidBool),
		errors.Is(err, errInvalidDescription),
		errors.Is(err, errBadFrameLength):
		code = codeProtocolError
	}
	return &CodecError{Code: code, Err: err}
}

// wireArgs is the argument payload for one operation.
type wireArgs = any

// Wire argument structures. One per operation layout; commit_append through
// commit_pulse share wireCommitSession.
type wireHandshake struct {
	Version              uint16
	Excluded             []uint16
	Compensator          string
	ClientPingTimeoutS   uint64
	ClientPulseRefreshMs uint64
}

type wireHandshakeResult struct {
	IndexID             uint16
	NumIndexes          uint16
	ShardPingTimeoutS   uint64
	ShardPulseTimeoutMs uint64
	Err                 *wireCommitError
}

type wireHandshakeReverse struct {
	Version             uint16
	Compensator         string
	IndexID             uint16
	NumIndexes          uint16
	ShardPingTimeoutS   uint64
	ShardPulseTimeoutMs uint64
}

type wireHandshakeReverseResult struct {
	Compensator          string
	ClientPingTimeoutS   uint64
	ClientPulseRefreshMs uint64
	Err                  *wireCommitError
}

type wireEmpty struct{}

type wireBusy struct {
	CPU   float32
	IO    float32
	Mem   float32
	Force BusyForce
}

type wireCreate struct {
	CorrelationID uint64
	Compensator   string
	Payload       []byte
}

type wireAppend struct {
	SessionID U128
	Payload   []byte
}

type wireOverwrite struct {
	SessionID U128
	Payload   []byte
}

type wireCloseSession struct {
	SessionID U128
}

type wireRepeat struct {
	SessionID   U128
	TimeoutSecs uint64
}

type wirePulse struct {
	SessionID U128
}

type wireCommitCreate struct {
	CorrelationID uint64
	SessionID     U128
	Err           *wireCommitError
}

type wireCommitSession struct {
	SessionID U128
	Err       *wireCommitError
}

// wireDeliveryMeta is the metadata oneof of compensation_delivery.
type wireDeliveryMeta interface {
	deliveryMetaTag() uint8
}

type wireDeliveryHead struct {
	OriginalID U128
	Repeats    uint64
}

func (wireDeliveryHead) deliveryMetaTag() uint8 { return 0 }

type wireDeliveryContinuation struct {
	SeqID uint64
}

func (wireDeliveryContinuation) deliveryMetaTag() uint8 { return 1 }

type wireCompensationDelivery struct {
	SessionID U128
	Meta      wireDeliveryMeta
	Final     bool
	Payload   []byte
}

type wireCommitCompensationDelivery struct {
	SessionID U128
	SeqID     uint64
	Err       *wireCommitError
}

// decodedFrame is one parsed frame: its operation and typed arguments.
type decodedFrame struct {
	Op   wireOp
	Args wireArgs
}

// --- Encoding primitives -------------------------------------------------

// wireSink is the common surface of the byte writer and the size counter, so
// one writeArgs function both sizes and encodes a frame body.
type wireSink interface {
	putU8(uint8) error
	putU16(uint16) error
	putU32(uint32) error
	putU64(uint64) error
	putU128(U128) error
	putUvarint(uint64) error
	putBytes([]byte) error
	putBool(bool) error
	putF32(float32) error
	putRaw([]byte) error
}

type wireWriter struct {
	dst []byte
	pos int
}

func (w *wireWriter) ensure(n int) error {
	if n < 0 || w.pos < 0 || w.pos > len(w.dst) || n > len(w.dst)-w.pos {
		return errBufferTooSmall
	}
	return nil
}

func (w *wireWriter) putU8(v uint8) error {
	if err := w.ensure(1); err != nil {
		return err
	}
	w.dst[w.pos] = v
	w.pos++
	return nil
}

func (w *wireWriter) putU16(v uint16) error {
	if err := w.ensure(2); err != nil {
		return err
	}
	binary.LittleEndian.PutUint16(w.dst[w.pos:], v)
	w.pos += 2
	return nil
}

func (w *wireWriter) putU32(v uint32) error {
	if err := w.ensure(4); err != nil {
		return err
	}
	binary.LittleEndian.PutUint32(w.dst[w.pos:], v)
	w.pos += 4
	return nil
}

func (w *wireWriter) putU64(v uint64) error {
	if err := w.ensure(8); err != nil {
		return err
	}
	binary.LittleEndian.PutUint64(w.dst[w.pos:], v)
	w.pos += 8
	return nil
}

// putU128 writes the U128 little-endian, low half first. U128 itself stores
// those sixteen wire-order bytes, so encoding preserves their order.
func (w *wireWriter) putU128(v U128) error {
	if err := w.ensure(16); err != nil {
		return err
	}
	copy(w.dst[w.pos:w.pos+16], v[:])
	w.pos += 16
	return nil
}

func (w *wireWriter) putUvarint(v uint64) error {
	n := uvarintLen(v)
	if err := w.ensure(n); err != nil {
		return err
	}
	w.pos += encodeUvarint(w.dst[w.pos:], v)
	return nil
}

func (w *wireWriter) putBytes(v []byte) error {
	prefix := uvarintLen(uint64(len(v)))
	if err := w.ensure(prefix + len(v)); err != nil {
		return err
	}
	w.pos += encodeUvarint(w.dst[w.pos:], uint64(len(v)))
	copy(w.dst[w.pos:], v)
	w.pos += len(v)
	return nil
}

func (w *wireWriter) putBool(v bool) error {
	if v {
		return w.putU8(1)
	}
	return w.putU8(0)
}

func (w *wireWriter) putF32(v float32) error {
	return w.putU32(math.Float32bits(v))
}

func (w *wireWriter) putRaw(v []byte) error {
	if err := w.ensure(len(v)); err != nil {
		return err
	}
	copy(w.dst[w.pos:], v)
	w.pos += len(v)
	return nil
}

type wireSizer struct {
	pos int
}

func (s *wireSizer) putU8(uint8) error   { s.pos++; return nil }
func (s *wireSizer) putU16(uint16) error { s.pos += 2; return nil }
func (s *wireSizer) putU32(uint32) error { s.pos += 4; return nil }
func (s *wireSizer) putU64(uint64) error { s.pos += 8; return nil }
func (s *wireSizer) putU128(U128) error  { s.pos += 16; return nil }
func (s *wireSizer) putUvarint(v uint64) error {
	s.pos += uvarintLen(v)
	return nil
}
func (s *wireSizer) putBytes(v []byte) error {
	s.pos += uvarintLen(uint64(len(v))) + len(v)
	return nil
}
func (s *wireSizer) putBool(bool) error   { s.pos++; return nil }
func (s *wireSizer) putF32(float32) error { s.pos += 4; return nil }
func (s *wireSizer) putRaw(v []byte) error {
	s.pos += len(v)
	return nil
}

// wireReader decodes one body. Byte slices returned by bytes alias the source
// body.
type wireReader struct {
	src []byte
	pos int
}

func (r *wireReader) remaining() int {
	if r.pos >= len(r.src) {
		return 0
	}
	return len(r.src) - r.pos
}

func (r *wireReader) take(n int) ([]byte, error) {
	if n < 0 || r.pos < 0 || r.pos > len(r.src) || n > len(r.src)-r.pos {
		return nil, errTruncatedInput
	}
	v := r.src[r.pos : r.pos+n]
	r.pos += n
	return v, nil
}

func (r *wireReader) u8() (uint8, error) {
	b, err := r.take(1)
	if err != nil {
		return 0, err
	}
	return b[0], nil
}

func (r *wireReader) u16() (uint16, error) {
	b, err := r.take(2)
	if err != nil {
		return 0, err
	}
	return binary.LittleEndian.Uint16(b), nil
}

func (r *wireReader) u32() (uint32, error) {
	b, err := r.take(4)
	if err != nil {
		return 0, err
	}
	return binary.LittleEndian.Uint32(b), nil
}

func (r *wireReader) u64() (uint64, error) {
	b, err := r.take(8)
	if err != nil {
		return 0, err
	}
	return binary.LittleEndian.Uint64(b), nil
}

func (r *wireReader) u128() (U128, error) {
	var v U128
	b, err := r.take(16)
	if err != nil {
		return v, err
	}
	copy(v[:], b)
	return v, nil
}

func (r *wireReader) uvarint() (uint64, error) {
	v, n, err := decodeUvarint(r.src[r.pos:])
	if err != nil {
		return 0, err
	}
	r.pos += n
	return v, nil
}

func (r *wireReader) bytes() ([]byte, error) {
	n, err := r.uvarint()
	if err != nil {
		return nil, err
	}
	if n > uint64(r.remaining()) {
		return nil, errTruncatedInput
	}
	return r.take(int(n))
}

func (r *wireReader) string() (string, error) {
	b, err := r.bytes()
	if err != nil {
		return "", err
	}
	return string(b), nil
}

func (r *wireReader) boolean() (bool, error) {
	b, err := r.u8()
	if err != nil {
		return false, err
	}
	switch b {
	case 0:
		return false, nil
	case 1:
		return true, nil
	default:
		return false, errInvalidBool
	}
}

func (r *wireReader) f32() (float32, error) {
	bits, err := r.u32()
	if err != nil {
		return 0, err
	}
	return math.Float32frombits(bits), nil
}

func (r *wireReader) expectEnd() error {
	if r.pos != len(r.src) {
		return errTrailingBytes
	}
	return nil
}

// uvarintLen returns the encoded width of v as a base-128 uvarint.
func uvarintLen(v uint64) int {
	n := 1
	for v >= 0x80 {
		v >>= 7
		n++
	}
	return n
}

// encodeUvarint writes v into dst, which must have room for uvarintLen(v)
// bytes, and returns the number of bytes written.
func encodeUvarint(dst []byte, v uint64) int {
	i := 0
	for v >= 0x80 {
		dst[i] = byte(v) | 0x80
		v >>= 7
		i++
	}
	dst[i] = byte(v)
	return i + 1
}

// decodeUvarint decodes a base-128 varint of at most ten bytes without
// overflowing 64 bits.
func decodeUvarint(src []byte) (uint64, int, error) {
	var value uint64
	var shift uint
	for i := 0; i < len(src); i++ {
		if i >= 10 {
			return 0, 0, errCorruptInput
		}
		b := src[i]
		if b < 0x80 {
			if i == 9 && b > 1 {
				return 0, 0, errCorruptInput
			}
			return value | uint64(b)<<shift, i + 1, nil
		}
		value |= uint64(b&0x7f) << shift
		shift += 7
	}
	if len(src) >= 10 {
		return 0, 0, errCorruptInput
	}
	return 0, 0, errTruncatedInput
}

// --- Body codec ----------------------------------------------------------

// writeCommitError writes a commit_error: u16 code and raw tail description.
func writeCommitError(w wireSink, e *wireCommitError) error {
	if e == nil {
		return nil
	}
	if len(e.Description) > maxDesc {
		return errInvalidDescription
	}
	if err := w.putU16(e.Code); err != nil {
		return err
	}
	return w.putRaw([]byte(e.Description))
}

func writeOptionalCommitError(w wireSink, e *wireCommitError) error {
	if e == nil {
		return nil
	}
	return writeCommitError(w, e)
}

func writeCommitSession(w wireSink, args wireArgs) error {
	v, ok := args.(wireCommitSession)
	if !ok {
		return errInvalidClass
	}
	if err := w.putU128(v.SessionID); err != nil {
		return err
	}
	return writeOptionalCommitError(w, v.Err)
}

func writeArgs(op wireOp, w wireSink, args wireArgs) error {
	switch op {
	case opHandshake:
		v, ok := args.(wireHandshake)
		if !ok {
			return errInvalidClass
		}
		if err := w.putU16(v.Version); err != nil {
			return err
		}
		if err := w.putUvarint(uint64(len(v.Excluded))); err != nil {
			return err
		}
		for _, id := range v.Excluded {
			if err := w.putU16(id); err != nil {
				return err
			}
		}
		if err := w.putBytes([]byte(v.Compensator)); err != nil {
			return err
		}
		if err := w.putUvarint(v.ClientPingTimeoutS); err != nil {
			return err
		}
		return w.putUvarint(v.ClientPulseRefreshMs)

	case opHandshakeResult:
		v, ok := args.(wireHandshakeResult)
		if !ok {
			return errInvalidClass
		}
		if v.Err != nil {
			if err := w.putU8(1); err != nil {
				return err
			}
			return writeCommitError(w, v.Err)
		}
		if err := w.putU8(0); err != nil {
			return err
		}
		if err := w.putU16(v.IndexID); err != nil {
			return err
		}
		if err := w.putU16(v.NumIndexes); err != nil {
			return err
		}
		if err := w.putUvarint(v.ShardPingTimeoutS); err != nil {
			return err
		}
		return w.putUvarint(v.ShardPulseTimeoutMs)

	case opHandshakeReverse:
		v, ok := args.(wireHandshakeReverse)
		if !ok {
			return errInvalidClass
		}
		if err := w.putU16(v.Version); err != nil {
			return err
		}
		if err := w.putBytes([]byte(v.Compensator)); err != nil {
			return err
		}
		if err := w.putU16(v.IndexID); err != nil {
			return err
		}
		if err := w.putU16(v.NumIndexes); err != nil {
			return err
		}
		if err := w.putUvarint(v.ShardPingTimeoutS); err != nil {
			return err
		}
		return w.putUvarint(v.ShardPulseTimeoutMs)

	case opHandshakeReverseResult:
		v, ok := args.(wireHandshakeReverseResult)
		if !ok {
			return errInvalidClass
		}
		if v.Err != nil {
			if err := w.putU8(1); err != nil {
				return err
			}
			return writeCommitError(w, v.Err)
		}
		if err := w.putU8(0); err != nil {
			return err
		}
		if err := w.putBytes([]byte(v.Compensator)); err != nil {
			return err
		}
		if err := w.putUvarint(v.ClientPingTimeoutS); err != nil {
			return err
		}
		return w.putUvarint(v.ClientPulseRefreshMs)

	case opPing, opCommitPing, opCloseConn:
		if _, ok := args.(wireEmpty); !ok {
			return errInvalidClass
		}
		return nil

	case opBusy:
		v, ok := args.(wireBusy)
		if !ok {
			return errInvalidClass
		}
		if uint8(v.Force) > 3 {
			return errInvalidTag
		}
		if err := w.putF32(v.CPU); err != nil {
			return err
		}
		if err := w.putF32(v.IO); err != nil {
			return err
		}
		if err := w.putF32(v.Mem); err != nil {
			return err
		}
		return w.putU8(uint8(v.Force))

	case opCreate:
		v, ok := args.(wireCreate)
		if !ok {
			return errInvalidClass
		}
		if err := w.putU64(v.CorrelationID); err != nil {
			return err
		}
		if err := w.putBytes([]byte(v.Compensator)); err != nil {
			return err
		}
		return w.putBytes(v.Payload)

	case opAppend:
		v, ok := args.(wireAppend)
		if !ok {
			return errInvalidClass
		}
		if err := w.putU128(v.SessionID); err != nil {
			return err
		}
		return w.putBytes(v.Payload)

	case opOverwrite:
		v, ok := args.(wireOverwrite)
		if !ok {
			return errInvalidClass
		}
		if err := w.putU128(v.SessionID); err != nil {
			return err
		}
		return w.putBytes(v.Payload)

	case opCloseSession:
		v, ok := args.(wireCloseSession)
		if !ok {
			return errInvalidClass
		}
		return w.putU128(v.SessionID)

	case opRepeat:
		v, ok := args.(wireRepeat)
		if !ok {
			return errInvalidClass
		}
		if err := w.putU128(v.SessionID); err != nil {
			return err
		}
		return w.putUvarint(v.TimeoutSecs)

	case opPulse:
		v, ok := args.(wirePulse)
		if !ok {
			return errInvalidClass
		}
		return w.putU128(v.SessionID)

	case opCommitCreate:
		v, ok := args.(wireCommitCreate)
		if !ok {
			return errInvalidClass
		}
		if err := w.putU64(v.CorrelationID); err != nil {
			return err
		}
		if v.Err != nil {
			if err := w.putU8(1); err != nil {
				return err
			}
			return writeCommitError(w, v.Err)
		}
		if err := w.putU8(0); err != nil {
			return err
		}
		return w.putU128(v.SessionID)

	case opCommitAppend, opCommitOverwrite, opCommitClose, opCommitRepeat, opCommitPulse:
		return writeCommitSession(w, args)

	case opCompensationDelivery:
		v, ok := args.(wireCompensationDelivery)
		if !ok {
			return errInvalidClass
		}
		if err := w.putU128(v.SessionID); err != nil {
			return err
		}
		switch m := v.Meta.(type) {
		case wireDeliveryHead:
			if err := w.putU8(0); err != nil {
				return err
			}
			if err := w.putU128(m.OriginalID); err != nil {
				return err
			}
			if err := w.putUvarint(m.Repeats); err != nil {
				return err
			}
		case wireDeliveryContinuation:
			if err := w.putU8(1); err != nil {
				return err
			}
			if err := w.putUvarint(m.SeqID); err != nil {
				return err
			}
		default:
			return errInvalidTag
		}
		if err := w.putBool(v.Final); err != nil {
			return err
		}
		return w.putBytes(v.Payload)

	case opCommitCompensationAck:
		v, ok := args.(wireCommitCompensationDelivery)
		if !ok {
			return errInvalidClass
		}
		if err := w.putU128(v.SessionID); err != nil {
			return err
		}
		if err := w.putUvarint(v.SeqID); err != nil {
			return err
		}
		return writeOptionalCommitError(w, v.Err)

	default:
		return errUnknownOp
	}
}

func readOptionalCommitError(r *wireReader) (*wireCommitError, error) {
	rem := r.remaining()
	if rem == 0 {
		return nil, nil
	}
	if rem < 2 {
		return nil, errTruncatedInput
	}
	code, err := r.u16()
	if err != nil {
		return nil, err
	}
	desc := r.src[r.pos:]
	if len(desc) > maxDesc {
		return nil, errInvalidDescription
	}
	r.pos = len(r.src)
	return &wireCommitError{Code: code, Description: string(desc)}, nil
}

func readRequiredCommitError(r *wireReader) (*wireCommitError, error) {
	e, err := readOptionalCommitError(r)
	if err != nil {
		return nil, err
	}
	if e == nil {
		return nil, errTruncatedInput
	}
	return e, nil
}

func readCommitSession(r *wireReader) (wireCommitSession, error) {
	var v wireCommitSession
	var err error
	v.SessionID, err = r.u128()
	if err != nil {
		return v, err
	}
	v.Err, err = readOptionalCommitError(r)
	if err != nil {
		return v, err
	}
	return v, nil
}

func decodeArgs(op wireOp, r *wireReader) (wireArgs, error) {
	switch op {
	case opHandshake:
		var v wireHandshake
		var err error
		if v.Version, err = r.u16(); err != nil {
			return nil, err
		}
		count, err := r.uvarint()
		if err != nil {
			return nil, err
		}
		if count > uint64(r.remaining()/2) {
			return nil, errTruncatedInput
		}
		if count > 0 {
			v.Excluded = make([]uint16, int(count))
			for i := range v.Excluded {
				if v.Excluded[i], err = r.u16(); err != nil {
					return nil, err
				}
			}
		}
		if v.Compensator, err = r.string(); err != nil {
			return nil, err
		}
		if v.ClientPingTimeoutS, err = r.uvarint(); err != nil {
			return nil, err
		}
		if v.ClientPulseRefreshMs, err = r.uvarint(); err != nil {
			return nil, err
		}
		return v, nil

	case opHandshakeResult:
		status, err := r.u8()
		if err != nil {
			return nil, err
		}
		switch status {
		case 0:
			var v wireHandshakeResult
			if v.IndexID, err = r.u16(); err != nil {
				return nil, err
			}
			if v.NumIndexes, err = r.u16(); err != nil {
				return nil, err
			}
			if v.ShardPingTimeoutS, err = r.uvarint(); err != nil {
				return nil, err
			}
			if v.ShardPulseTimeoutMs, err = r.uvarint(); err != nil {
				return nil, err
			}
			return v, nil
		case 1:
			e, err := readRequiredCommitError(r)
			if err != nil {
				return nil, err
			}
			return wireHandshakeResult{Err: e}, nil
		default:
			return nil, errInvalidTag
		}

	case opHandshakeReverse:
		var v wireHandshakeReverse
		var err error
		if v.Version, err = r.u16(); err != nil {
			return nil, err
		}
		if v.Compensator, err = r.string(); err != nil {
			return nil, err
		}
		if v.IndexID, err = r.u16(); err != nil {
			return nil, err
		}
		if v.NumIndexes, err = r.u16(); err != nil {
			return nil, err
		}
		if v.ShardPingTimeoutS, err = r.uvarint(); err != nil {
			return nil, err
		}
		if v.ShardPulseTimeoutMs, err = r.uvarint(); err != nil {
			return nil, err
		}
		return v, nil

	case opHandshakeReverseResult:
		status, err := r.u8()
		if err != nil {
			return nil, err
		}
		switch status {
		case 0:
			var v wireHandshakeReverseResult
			if v.Compensator, err = r.string(); err != nil {
				return nil, err
			}
			if v.ClientPingTimeoutS, err = r.uvarint(); err != nil {
				return nil, err
			}
			if v.ClientPulseRefreshMs, err = r.uvarint(); err != nil {
				return nil, err
			}
			return v, nil
		case 1:
			e, err := readRequiredCommitError(r)
			if err != nil {
				return nil, err
			}
			return wireHandshakeReverseResult{Err: e}, nil
		default:
			return nil, errInvalidTag
		}

	case opPing, opCommitPing, opCloseConn:
		return wireEmpty{}, nil

	case opBusy:
		var v wireBusy
		var err error
		if v.CPU, err = r.f32(); err != nil {
			return nil, err
		}
		if v.IO, err = r.f32(); err != nil {
			return nil, err
		}
		if v.Mem, err = r.f32(); err != nil {
			return nil, err
		}
		force, err := r.u8()
		if err != nil {
			return nil, err
		}
		if force > 3 {
			return nil, errInvalidTag
		}
		v.Force = BusyForce(force)
		return v, nil

	case opCreate:
		var v wireCreate
		var err error
		if v.CorrelationID, err = r.u64(); err != nil {
			return nil, err
		}
		if v.Compensator, err = r.string(); err != nil {
			return nil, err
		}
		if v.Payload, err = r.bytes(); err != nil {
			return nil, err
		}
		return v, nil

	case opAppend:
		var v wireAppend
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		if v.Payload, err = r.bytes(); err != nil {
			return nil, err
		}
		return v, nil

	case opOverwrite:
		var v wireOverwrite
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		if v.Payload, err = r.bytes(); err != nil {
			return nil, err
		}
		return v, nil

	case opCloseSession:
		var v wireCloseSession
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		return v, nil

	case opRepeat:
		var v wireRepeat
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		if v.TimeoutSecs, err = r.uvarint(); err != nil {
			return nil, err
		}
		return v, nil

	case opPulse:
		var v wirePulse
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		return v, nil

	case opCommitCreate:
		corr, err := r.u64()
		if err != nil {
			return nil, err
		}
		status, err := r.u8()
		if err != nil {
			return nil, err
		}
		switch status {
		case 0:
			var v wireCommitCreate
			v.CorrelationID = corr
			if v.SessionID, err = r.u128(); err != nil {
				return nil, err
			}
			return v, nil
		case 1:
			e, err := readRequiredCommitError(r)
			if err != nil {
				return nil, err
			}
			return wireCommitCreate{CorrelationID: corr, Err: e}, nil
		default:
			return nil, errInvalidTag
		}

	case opCommitAppend, opCommitOverwrite, opCommitClose, opCommitRepeat, opCommitPulse:
		return readCommitSession(r)

	case opCompensationDelivery:
		var v wireCompensationDelivery
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		tag, err := r.u8()
		if err != nil {
			return nil, err
		}
		switch tag {
		case 0:
			var head wireDeliveryHead
			if head.OriginalID, err = r.u128(); err != nil {
				return nil, err
			}
			if head.Repeats, err = r.uvarint(); err != nil {
				return nil, err
			}
			v.Meta = head
		case 1:
			var cont wireDeliveryContinuation
			if cont.SeqID, err = r.uvarint(); err != nil {
				return nil, err
			}
			v.Meta = cont
		default:
			return nil, errInvalidTag
		}
		if v.Final, err = r.boolean(); err != nil {
			return nil, err
		}
		if v.Payload, err = r.bytes(); err != nil {
			return nil, err
		}
		return v, nil

	case opCommitCompensationAck:
		var v wireCommitCompensationDelivery
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		if v.SeqID, err = r.uvarint(); err != nil {
			return nil, err
		}
		if v.Err, err = readOptionalCommitError(r); err != nil {
			return nil, err
		}
		return v, nil

	default:
		return nil, errUnknownOp
	}
}

// argsLen returns the encoded size of args, excluding the op byte.
func argsLen(op wireOp, args wireArgs) (int, error) {
	var s wireSizer
	if err := writeArgs(op, &s, args); err != nil {
		return 0, err
	}
	return s.pos, nil
}

// bodyLen returns the encoded body size including the op byte.
func bodyLen(op wireOp, args wireArgs) (int, error) {
	if got, err := opOf(uint8(op)); err != nil || got != op {
		return 0, errUnknownOp
	}
	n, err := argsLen(op, args)
	if err != nil {
		return 0, err
	}
	return 1 + n, nil
}

// encodeBody writes op and args into dst without the length prefix.
func encodeBody(dst []byte, op wireOp, args wireArgs) (int, error) {
	n, err := bodyLen(op, args)
	if err != nil {
		return 0, codecErrorFor(err)
	}
	if n > maxFrameBody {
		return 0, codecErrorFor(errBadFrameLength)
	}
	if len(dst) < n {
		return 0, codecErrorFor(errBufferTooSmall)
	}
	w := &wireWriter{dst: dst[:n]}
	if err := w.putU8(uint8(op)); err != nil {
		return 0, codecErrorFor(err)
	}
	if err := writeArgs(op, w, args); err != nil {
		return 0, codecErrorFor(err)
	}
	return w.pos, nil
}

// decodeBody parses a frame body: op byte followed by its arguments. The
// body must be 1..4094 bytes and every byte must be consumed.
func decodeBody(body []byte) (decodedFrame, error) {
	if len(body) == 0 || len(body) > maxFrameBody {
		return decodedFrame{}, codecErrorFor(errBadFrameLength)
	}
	if len(body) == 1 && !isOneByteBodyOp(body[0]) {
		return decodedFrame{}, codecErrorFor(errBadFrameLength)
	}

	r := &wireReader{src: body}
	code, err := r.u8()
	if err != nil {
		return decodedFrame{}, codecErrorFor(err)
	}
	op, err := opOf(code)
	if err != nil {
		return decodedFrame{}, codecErrorFor(err)
	}
	args, err := decodeArgs(op, r)
	if err != nil {
		return decodedFrame{}, codecErrorFor(err)
	}
	if err := r.expectEnd(); err != nil {
		return decodedFrame{}, codecErrorFor(err)
	}
	return decodedFrame{Op: op, Args: args}, nil
}

// payloadOf returns the payload slice for ops that carry one.
func payloadOf(op wireOp, args wireArgs) ([]byte, bool) {
	switch op {
	case opCreate:
		v, ok := args.(wireCreate)
		return v.Payload, ok
	case opAppend:
		v, ok := args.(wireAppend)
		return v.Payload, ok
	case opOverwrite:
		v, ok := args.(wireOverwrite)
		return v.Payload, ok
	case opCompensationDelivery:
		v, ok := args.(wireCompensationDelivery)
		return v.Payload, ok
	default:
		return nil, false
	}
}

// payloadMax returns the largest payload length keeping the complete frame,
// prefix included, within frameCap. It accounts for the op byte, every fixed
// argument and the payload's own uvarint length prefix. Ops without a payload
// return 0.
func payloadMax(op wireOp, args wireArgs) int {
	payload, ok := payloadOf(op, args)
	if !ok {
		return 0
	}
	n, err := argsLen(op, args)
	if err != nil {
		return 0
	}
	field := uvarintLen(uint64(len(payload))) + len(payload)
	fixed := n - field
	room := frameCap - framePrefix - 1 - fixed
	if room < 1 {
		return 0
	}
	max := room
	for max >= 0 && max+uvarintLen(uint64(max)) > room {
		max--
	}
	if max < 0 {
		return 0
	}
	return max
}
