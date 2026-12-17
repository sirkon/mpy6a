package wiretest

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
)

// Codec sentinel errors. Decode/encode failures wrap these so tests can
// classify malformed or rejected frames with errors.Is.
var (
	ErrBadFrameLength     = errors.New("wiretest: bad frame length")
	ErrTruncated          = errors.New("wiretest: truncated frame or argument")
	ErrTrailingBytes      = errors.New("wiretest: trailing bytes")
	ErrUnknownOp          = errors.New("wiretest: unknown operation")
	ErrInvalidArgs        = errors.New("wiretest: invalid arguments")
	ErrInvalidTag         = errors.New("wiretest: invalid tag")
	ErrInvalidBool        = errors.New("wiretest: invalid bool")
	ErrInvalidDescription = errors.New("wiretest: invalid error description")
	ErrInvalidVarint      = errors.New("wiretest: invalid varint")
	ErrFrameTooLarge      = errors.New("wiretest: frame too large")
)

// bodyBuilder appends encoded arguments to a body buffer.
type bodyBuilder struct {
	b []byte
}

func (w *bodyBuilder) u8(v uint8) {
	w.b = append(w.b, v)
}

func (w *bodyBuilder) u16(v uint16) {
	var buf [2]byte
	binary.LittleEndian.PutUint16(buf[:], v)
	w.b = append(w.b, buf[:]...)
}

func (w *bodyBuilder) u64(v uint64) {
	var buf [8]byte
	binary.LittleEndian.PutUint64(buf[:], v)
	w.b = append(w.b, buf[:]...)
}

func (w *bodyBuilder) u128(v ID) {
	w.b = append(w.b, v[:]...)
}

func (w *bodyBuilder) uvarint(v uint64) {
	var buf [10]byte
	n := encodeUvarint(buf[:], v)
	w.b = append(w.b, buf[:n]...)
}

func (w *bodyBuilder) bytes(v []byte) {
	w.uvarint(uint64(len(v)))
	w.b = append(w.b, v...)
}

func (w *bodyBuilder) boolean(v bool) {
	if v {
		w.u8(1)
		return
	}
	w.u8(0)
}

func (w *bodyBuilder) f32(v float32) {
	var buf [4]byte
	binary.LittleEndian.PutUint32(buf[:], math.Float32bits(v))
	w.b = append(w.b, buf[:]...)
}

func (w *bodyBuilder) raw(v []byte) {
	w.b = append(w.b, v...)
}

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

func uvarintLen(v uint64) int {
	n := 1
	for v >= 0x80 {
		v >>= 7
		n++
	}
	return n
}

func decodeUvarint(src []byte) (uint64, int, error) {
	var value uint64
	var shift uint
	for i := 0; i < len(src); i++ {
		if i >= 10 {
			return 0, 0, fmt.Errorf("%w: overlong", ErrInvalidVarint)
		}
		b := src[i]
		if b < 0x80 {
			if i == 9 && b > 1 {
				return 0, 0, fmt.Errorf("%w: overflows 64 bits", ErrInvalidVarint)
			}
			return value | uint64(b)<<shift, i + 1, nil
		}
		value |= uint64(b&0x7f) << shift
		shift += 7
	}
	if len(src) >= 10 {
		return 0, 0, fmt.Errorf("%w: overlong", ErrInvalidVarint)
	}
	return 0, 0, fmt.Errorf("%w: uvarint", ErrTruncated)
}

// bodyReader consumes one frame body. Byte slices returned by bytes alias the
// source body.
type bodyReader struct {
	src []byte
	pos int
}

func (r *bodyReader) remaining() int {
	if r.pos >= len(r.src) {
		return 0
	}
	return len(r.src) - r.pos
}

func (r *bodyReader) take(n int) ([]byte, error) {
	if n < 0 || r.pos < 0 || r.pos > len(r.src) || n > len(r.src)-r.pos {
		return nil, fmt.Errorf("%w: need %d byte(s), have %d", ErrTruncated, n, r.remaining())
	}
	v := r.src[r.pos : r.pos+n]
	r.pos += n
	return v, nil
}

func (r *bodyReader) u8() (uint8, error) {
	b, err := r.take(1)
	if err != nil {
		return 0, err
	}
	return b[0], nil
}

func (r *bodyReader) u16() (uint16, error) {
	b, err := r.take(2)
	if err != nil {
		return 0, err
	}
	return binary.LittleEndian.Uint16(b), nil
}

func (r *bodyReader) u32() (uint32, error) {
	b, err := r.take(4)
	if err != nil {
		return 0, err
	}
	return binary.LittleEndian.Uint32(b), nil
}

func (r *bodyReader) u64() (uint64, error) {
	b, err := r.take(8)
	if err != nil {
		return 0, err
	}
	return binary.LittleEndian.Uint64(b), nil
}

func (r *bodyReader) u128() (ID, error) {
	var v ID
	b, err := r.take(16)
	if err != nil {
		return v, err
	}
	copy(v[:], b)
	return v, nil
}

func (r *bodyReader) uvarint() (uint64, error) {
	v, n, err := decodeUvarint(r.src[r.pos:])
	if err != nil {
		return 0, err
	}
	r.pos += n
	return v, nil
}

func (r *bodyReader) bytes() ([]byte, error) {
	n, err := r.uvarint()
	if err != nil {
		return nil, err
	}
	if n > uint64(r.remaining()) {
		return nil, fmt.Errorf("%w: bytes length %d exceeds %d remaining", ErrTruncated, n, r.remaining())
	}
	return r.take(int(n))
}

func (r *bodyReader) string() (string, error) {
	b, err := r.bytes()
	if err != nil {
		return "", err
	}
	return string(b), nil
}

func (r *bodyReader) boolean() (bool, error) {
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
		return false, fmt.Errorf("%w: 0x%02x", ErrInvalidBool, b)
	}
}

func (r *bodyReader) f32() (float32, error) {
	bits, err := r.u32()
	if err != nil {
		return 0, err
	}
	return math.Float32frombits(bits), nil
}

func (r *bodyReader) expectEnd() error {
	if r.pos != len(r.src) {
		return fmt.Errorf("%w: %d byte(s)", ErrTrailingBytes, len(r.src)-r.pos)
	}
	return nil
}

func valueArg[T any](op Op, args any) (T, error) {
	var zero T
	if args == nil {
		return zero, fmt.Errorf("%w: %s requires %T", ErrInvalidArgs, op, zero)
	}
	v, ok := args.(T)
	if !ok {
		return zero, fmt.Errorf("%w: %s requires %T, got %T", ErrInvalidArgs, op, zero, args)
	}
	return v, nil
}

func writeCommitError(w *bodyBuilder, e *CommitError) error {
	if e == nil {
		return fmt.Errorf("%w: required commit_error is nil", ErrInvalidArgs)
	}
	if len(e.Description) > MaxDescription {
		return fmt.Errorf("%w: description length %d exceeds %d", ErrInvalidDescription, len(e.Description), MaxDescription)
	}
	w.u16(uint16(e.Code))
	w.raw([]byte(e.Description))
	return nil
}

func writeOptionalCommitError(w *bodyBuilder, e *CommitError) error {
	if e == nil {
		return nil
	}
	return writeCommitError(w, e)
}

func writeArgs(w *bodyBuilder, op Op, args any) error {
	switch op {
	case OpHandshake:
		v, err := valueArg[Handshake](op, args)
		if err != nil {
			return err
		}
		w.u16(v.Version)
		w.uvarint(uint64(len(v.Excluded)))
		for _, id := range v.Excluded {
			w.u16(id)
		}
		w.bytes([]byte(v.Compensator))
		w.uvarint(v.ClientPingTimeoutS)
		w.uvarint(v.ClientPulseRefreshMs)
		return nil

	case OpHandshakeResult:
		v, err := valueArg[HandshakeResult](op, args)
		if err != nil {
			return err
		}
		if v.Err != nil {
			w.u8(1)
			return writeCommitError(w, v.Err)
		}
		w.u8(0)
		w.u16(v.IndexID)
		w.u16(v.NumIndexes)
		w.uvarint(v.ShardPingTimeoutS)
		w.uvarint(v.ShardPulseTimeoutMs)
		return nil

	case OpHandshakeReverse:
		v, err := valueArg[HandshakeReverse](op, args)
		if err != nil {
			return err
		}
		w.u16(v.Version)
		w.bytes([]byte(v.Compensator))
		w.u16(v.IndexID)
		w.u16(v.NumIndexes)
		w.uvarint(v.ShardPingTimeoutS)
		w.uvarint(v.ShardPulseTimeoutMs)
		return nil

	case OpHandshakeReverseResult:
		v, err := valueArg[HandshakeReverseResult](op, args)
		if err != nil {
			return err
		}
		if v.Err != nil {
			w.u8(1)
			return writeCommitError(w, v.Err)
		}
		w.u8(0)
		w.bytes([]byte(v.Compensator))
		w.uvarint(v.ClientPingTimeoutS)
		w.uvarint(v.ClientPulseRefreshMs)
		return nil

	case OpPing, OpCommitPing, OpCloseConn:
		if args == nil {
			return nil
		}
		switch args.(type) {
		case Empty, *Empty:
			return nil
		default:
			return fmt.Errorf("%w: %s requires Empty arguments, got %T", ErrInvalidArgs, op, args)
		}

	case OpBusy:
		v, err := valueArg[Busy](op, args)
		if err != nil {
			return err
		}
		if v.Force > 3 {
			return fmt.Errorf("%w: busy force %d", ErrInvalidTag, v.Force)
		}
		w.f32(v.CPU)
		w.f32(v.IO)
		w.f32(v.Mem)
		w.u8(v.Force)
		return nil

	case OpCreate:
		v, err := valueArg[Create](op, args)
		if err != nil {
			return err
		}
		w.u64(v.CorrelationID)
		w.bytes([]byte(v.Compensator))
		w.bytes(v.Payload)
		return nil

	case OpAppend:
		v, err := valueArg[Append](op, args)
		if err != nil {
			return err
		}
		w.u128(v.SessionID)
		w.bytes(v.Payload)
		return nil

	case OpOverwrite:
		v, err := valueArg[Overwrite](op, args)
		if err != nil {
			return err
		}
		w.u128(v.SessionID)
		w.bytes(v.Payload)
		return nil

	case OpCloseSession:
		v, err := valueArg[CloseSession](op, args)
		if err != nil {
			return err
		}
		w.u128(v.SessionID)
		return nil

	case OpRepeat:
		v, err := valueArg[Repeat](op, args)
		if err != nil {
			return err
		}
		w.u128(v.SessionID)
		w.uvarint(v.TimeoutSecs)
		return nil

	case OpPulse:
		v, err := valueArg[Pulse](op, args)
		if err != nil {
			return err
		}
		w.u128(v.SessionID)
		return nil

	case OpCommitCreate:
		v, err := valueArg[CommitCreate](op, args)
		if err != nil {
			return err
		}
		w.u64(v.CorrelationID)
		if v.Err != nil {
			w.u8(1)
			return writeCommitError(w, v.Err)
		}
		w.u8(0)
		w.u128(v.SessionID)
		return nil

	case OpCommitAppend, OpCommitOverwrite, OpCommitClose, OpCommitRepeat, OpCommitPulse:
		v, err := valueArg[CommitSession](op, args)
		if err != nil {
			return err
		}
		w.u128(v.SessionID)
		return writeOptionalCommitError(w, v.Err)

	case OpCompensationDelivery:
		v, err := valueArg[CompensationDelivery](op, args)
		if err != nil {
			return err
		}
		w.u128(v.SessionID)
		switch v.MetaTag {
		case 0:
			w.u8(0)
			w.u128(v.OriginalID)
			w.uvarint(v.Repeats)
		case 1:
			w.u8(1)
			w.uvarint(v.SeqID)
		default:
			return fmt.Errorf("%w: delivery meta_tag %d", ErrInvalidTag, v.MetaTag)
		}
		w.boolean(v.Final)
		w.bytes(v.Payload)
		return nil

	case OpCommitCompensation:
		v, err := valueArg[CommitCompensationDelivery](op, args)
		if err != nil {
			return err
		}
		w.u128(v.SessionID)
		w.uvarint(v.SeqID)
		return writeOptionalCommitError(w, v.Err)

	default:
		return fmt.Errorf("%w: 0x%02x", ErrUnknownOp, uint8(op))
	}
}

// EncodeBody encodes one frame body: the operation byte followed by its
// arguments.
func EncodeBody(f Frame) ([]byte, error) {
	if !f.Op.known() {
		return nil, fmt.Errorf("%w: 0x%02x", ErrUnknownOp, uint8(f.Op))
	}
	w := &bodyBuilder{b: make([]byte, 0, 64)}
	w.u8(uint8(f.Op))
	if err := writeArgs(w, f.Op, f.Args); err != nil {
		return nil, err
	}
	if len(w.b) == 1 && !f.Op.allowsEmptyBody() {
		return nil, fmt.Errorf("%w: one-byte body for %s", ErrBadFrameLength, f.Op)
	}
	if len(w.b) > MaxFrameBody {
		return nil, fmt.Errorf("%w: body length %d exceeds %d", ErrFrameTooLarge, len(w.b), MaxFrameBody)
	}
	return w.b, nil
}

// DecodeBody decodes one frame body and requires every byte to be consumed.
func DecodeBody(body []byte) (Frame, error) {
	if len(body) == 0 || len(body) > MaxFrameBody {
		return Frame{}, fmt.Errorf("%w: body length %d", ErrBadFrameLength, len(body))
	}
	op := Op(body[0])
	if len(body) == 1 && !op.allowsEmptyBody() {
		return Frame{}, fmt.Errorf("%w: one-byte body for 0x%02x", ErrBadFrameLength, body[0])
	}
	if !op.known() {
		return Frame{}, fmt.Errorf("%w: 0x%02x", ErrUnknownOp, body[0])
	}
	r := &bodyReader{src: body, pos: 1}
	args, err := readArgs(op, r)
	if err != nil {
		return Frame{}, fmt.Errorf("%s: %w", op, err)
	}
	if err := r.expectEnd(); err != nil {
		return Frame{}, fmt.Errorf("%s: %w", op, err)
	}
	return Frame{Op: op, Args: args}, nil
}

func readOptionalCommitError(r *bodyReader) (*CommitError, error) {
	rem := r.remaining()
	if rem == 0 {
		return nil, nil
	}
	if rem < 2 {
		return nil, fmt.Errorf("%w: optional commit_error remainder is %d byte(s)", ErrTruncated, rem)
	}
	code, err := r.u16()
	if err != nil {
		return nil, err
	}
	desc, err := r.take(r.remaining())
	if err != nil {
		return nil, err
	}
	if len(desc) > MaxDescription {
		return nil, fmt.Errorf("%w: description length %d exceeds %d", ErrInvalidDescription, len(desc), MaxDescription)
	}
	return &CommitError{Code: ErrorCode(code), Description: string(desc)}, nil
}

func readRequiredCommitError(r *bodyReader) (*CommitError, error) {
	e, err := readOptionalCommitError(r)
	if err != nil {
		return nil, err
	}
	if e == nil {
		return nil, fmt.Errorf("%w: required commit_error", ErrTruncated)
	}
	return e, nil
}

func readArgs(op Op, r *bodyReader) (any, error) {
	switch op {
	case OpHandshake:
		var v Handshake
		var err error
		if v.Version, err = r.u16(); err != nil {
			return nil, err
		}
		count, err := r.uvarint()
		if err != nil {
			return nil, err
		}
		if count > uint64(r.remaining()/2) {
			return nil, fmt.Errorf("%w: excluded count %d", ErrTruncated, count)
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

	case OpHandshakeResult:
		status, err := r.u8()
		if err != nil {
			return nil, err
		}
		switch status {
		case 0:
			var v HandshakeResult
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
			return HandshakeResult{Err: e}, nil
		default:
			return nil, fmt.Errorf("%w: handshake_result status %d", ErrInvalidTag, status)
		}

	case OpHandshakeReverse:
		var v HandshakeReverse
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

	case OpHandshakeReverseResult:
		status, err := r.u8()
		if err != nil {
			return nil, err
		}
		switch status {
		case 0:
			var v HandshakeReverseResult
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
			return HandshakeReverseResult{Err: e}, nil
		default:
			return nil, fmt.Errorf("%w: handshake_reverse_result status %d", ErrInvalidTag, status)
		}

	case OpPing, OpCommitPing, OpCloseConn:
		return Empty{}, nil

	case OpBusy:
		var v Busy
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
			return nil, fmt.Errorf("%w: busy force %d", ErrInvalidTag, force)
		}
		v.Force = force
		return v, nil

	case OpCreate:
		var v Create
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

	case OpAppend:
		var v Append
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		if v.Payload, err = r.bytes(); err != nil {
			return nil, err
		}
		return v, nil

	case OpOverwrite:
		var v Overwrite
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		if v.Payload, err = r.bytes(); err != nil {
			return nil, err
		}
		return v, nil

	case OpCloseSession:
		var v CloseSession
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		return v, nil

	case OpRepeat:
		var v Repeat
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		if v.TimeoutSecs, err = r.uvarint(); err != nil {
			return nil, err
		}
		return v, nil

	case OpPulse:
		var v Pulse
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		return v, nil

	case OpCommitCreate:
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
			var v CommitCreate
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
			return CommitCreate{CorrelationID: corr, Err: e}, nil
		default:
			return nil, fmt.Errorf("%w: commit_create status %d", ErrInvalidTag, status)
		}

	case OpCommitAppend, OpCommitOverwrite, OpCommitClose, OpCommitRepeat, OpCommitPulse:
		var v CommitSession
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		if v.Err, err = readOptionalCommitError(r); err != nil {
			return nil, err
		}
		return v, nil

	case OpCompensationDelivery:
		var v CompensationDelivery
		var err error
		if v.SessionID, err = r.u128(); err != nil {
			return nil, err
		}
		tag, err := r.u8()
		if err != nil {
			return nil, err
		}
		v.MetaTag = tag
		switch tag {
		case 0:
			if v.OriginalID, err = r.u128(); err != nil {
				return nil, err
			}
			if v.Repeats, err = r.uvarint(); err != nil {
				return nil, err
			}
		case 1:
			if v.SeqID, err = r.uvarint(); err != nil {
				return nil, err
			}
		default:
			return nil, fmt.Errorf("%w: delivery meta_tag %d", ErrInvalidTag, tag)
		}
		if v.Final, err = r.boolean(); err != nil {
			return nil, err
		}
		if v.Payload, err = r.bytes(); err != nil {
			return nil, err
		}
		return v, nil

	case OpCommitCompensation:
		var v CommitCompensationDelivery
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
		return nil, fmt.Errorf("%w: 0x%02x", ErrUnknownOp, uint8(op))
	}
}

// EncodeFrame encodes a complete frame: u16le body length followed by the
// body. The length prefix excludes its own two bytes.
func EncodeFrame(f Frame) ([]byte, error) {
	body, err := EncodeBody(f)
	if err != nil {
		return nil, err
	}
	out := make([]byte, FramePrefix+len(body))
	binary.LittleEndian.PutUint16(out[:FramePrefix], uint16(len(body)))
	copy(out[FramePrefix:], body)
	return out, nil
}

// DecodeFrame decodes one complete frame. The slice must contain exactly one
// frame; short slices are ErrTruncated and extra bytes are ErrTrailingBytes.
func DecodeFrame(frame []byte) (Frame, error) {
	if len(frame) < FramePrefix {
		return Frame{}, fmt.Errorf("%w: %d byte(s)", ErrTruncated, len(frame))
	}
	length := binary.LittleEndian.Uint16(frame[:FramePrefix])
	if length == 0 || int(length) > MaxFrameBody {
		return Frame{}, fmt.Errorf("%w: declared body length %d", ErrBadFrameLength, length)
	}
	total := FramePrefix + int(length)
	if len(frame) < total {
		return Frame{}, fmt.Errorf("%w: want %d bytes, have %d", ErrTruncated, total, len(frame))
	}
	if len(frame) > total {
		return Frame{}, fmt.Errorf("%w: %d byte(s) after frame", ErrTrailingBytes, len(frame)-total)
	}
	return DecodeBody(frame[FramePrefix:total])
}

// ReadFrame reads exactly one frame from r, reassembling it from the stream.
func ReadFrame(r io.Reader) (Frame, error) {
	var prefix [FramePrefix]byte
	if _, err := io.ReadFull(r, prefix[:]); err != nil {
		return Frame{}, err
	}
	length := binary.LittleEndian.Uint16(prefix[:])
	if length == 0 || int(length) > MaxFrameBody {
		return Frame{}, fmt.Errorf("%w: declared body length %d", ErrBadFrameLength, length)
	}
	body := make([]byte, int(length))
	if _, err := io.ReadFull(r, body); err != nil {
		return Frame{}, err
	}
	return DecodeBody(body)
}

// WriteFrame encodes f and writes one complete frame to w.
func WriteFrame(w io.Writer, f Frame) error {
	frame, err := EncodeFrame(f)
	if err != nil {
		return err
	}
	for len(frame) > 0 {
		n, err := w.Write(frame)
		if err != nil {
			return err
		}
		if n <= 0 || n > len(frame) {
			return io.ErrShortWrite
		}
		frame = frame[n:]
	}
	return nil
}
