package mpy6a

import (
	"encoding/binary"
	"io"
)

const (
	// frameCap is the largest complete frame, length prefix included.
	frameCap = 4096

	// framePrefix is the two-byte little-endian body length prefix.
	framePrefix = 2

	// maxFrameBody is the largest legal frame body.
	maxFrameBody = frameCap - framePrefix // 4094
)

// parseFramePrefix inspects a buffer that starts at a frame boundary. It
// returns ready=false when more bytes are needed to validate the prefix (or,
// for a one-byte body, the op byte). A zero length, a length above 4094, or a
// one-byte body whose op is not argument-free is errBadFrameLength.
func parseFramePrefix(src []byte) (length uint16, ready bool, err error) {
	if len(src) < framePrefix {
		return 0, false, nil
	}
	length = binary.LittleEndian.Uint16(src[:framePrefix])
	if length == 0 || int(length) > maxFrameBody {
		return 0, false, errBadFrameLength
	}
	if length == 1 {
		if len(src) < framePrefix+1 {
			return 0, false, nil
		}
		if !isOneByteBodyOp(src[framePrefix]) {
			return 0, false, errBadFrameLength
		}
	}
	return length, true, nil
}

// frameLength returns the complete frame length (prefix included) for op and
// args, or an error when the arguments are invalid.
func frameLength(op wireOp, args wireArgs) (int, error) {
	n, err := bodyLen(op, args)
	if err != nil {
		return 0, err
	}
	return framePrefix + n, nil
}

// encodeFrame encodes op and args into a complete frame: u16le body length,
// op byte, arguments.
func encodeFrame(op wireOp, args wireArgs) ([]byte, error) {
	total, err := frameLength(op, args)
	if err != nil {
		return nil, codecErrorFor(err)
	}
	if total > frameCap {
		return nil, codecErrorFor(errBadFrameLength)
	}
	buf := make([]byte, total)
	n, err := encodeFrameTo(buf, op, args)
	if err != nil {
		return nil, err
	}
	return buf[:n], nil
}

// encodeFrameTo writes a complete frame into dst and returns its length.
func encodeFrameTo(dst []byte, op wireOp, args wireArgs) (int, error) {
	total, err := frameLength(op, args)
	if err != nil {
		return 0, codecErrorFor(err)
	}
	if total > frameCap {
		return 0, codecErrorFor(errBadFrameLength)
	}
	if len(dst) < total {
		return 0, codecErrorFor(errBufferTooSmall)
	}
	body := dst[framePrefix:total]
	n, err := encodeBody(body, op, args)
	if err != nil {
		return 0, err
	}
	binary.LittleEndian.PutUint16(dst[:framePrefix], uint16(n))
	return framePrefix + n, nil
}

// decodeFrame parses one complete frame. The declared length must match the
// supplied slice exactly: short slices are truncated, longer slices have
// trailing bytes.
func decodeFrame(frame []byte) (decodedFrame, error) {
	if len(frame) < framePrefix {
		return decodedFrame{}, codecErrorFor(errTruncatedInput)
	}
	length := binary.LittleEndian.Uint16(frame[:framePrefix])
	if length == 0 || int(length) > maxFrameBody {
		return decodedFrame{}, codecErrorFor(errBadFrameLength)
	}
	total := framePrefix + int(length)
	if len(frame) < total {
		return decodedFrame{}, codecErrorFor(errTruncatedInput)
	}
	if len(frame) > total {
		return decodedFrame{}, codecErrorFor(errTrailingBytes)
	}
	body := frame[framePrefix:total]
	if len(body) == 1 && !isOneByteBodyOp(body[0]) {
		return decodedFrame{}, codecErrorFor(errBadFrameLength)
	}
	return decodeBody(body)
}

// readFrame reads exactly one frame body from r, using the u16le length
// prefix. The returned slice excludes the prefix. Framing violations are
// codec errors; I/O failures are returned as-is.
func readFrame(r io.Reader) ([]byte, error) {
	var prefix [framePrefix]byte
	if _, err := io.ReadFull(r, prefix[:]); err != nil {
		return nil, err
	}
	length := binary.LittleEndian.Uint16(prefix[:])
	if length == 0 || int(length) > maxFrameBody {
		return nil, codecErrorFor(errBadFrameLength)
	}
	body := make([]byte, int(length))
	if _, err := io.ReadFull(r, body); err != nil {
		return nil, err
	}
	if length == 1 && !isOneByteBodyOp(body[0]) {
		return nil, codecErrorFor(errBadFrameLength)
	}
	return body, nil
}

// readDecodedFrame reads and decodes one frame from r.
func readDecodedFrame(r io.Reader) (decodedFrame, error) {
	body, err := readFrame(r)
	if err != nil {
		return decodedFrame{}, err
	}
	return decodeBody(body)
}

// writeFrame encodes op and args and writes one complete frame to w.
func writeFrame(w io.Writer, op wireOp, args wireArgs) error {
	frame, err := encodeFrame(op, args)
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
