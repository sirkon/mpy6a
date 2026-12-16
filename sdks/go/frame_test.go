package mpy6a

import (
	"bytes"
	"errors"
	"io"
	"reflect"
	"strings"
	"testing"
)

func TestParseFramePrefix(t *testing.T) {
	cases := []struct {
		name       string
		src        []byte
		wantLength uint16
		wantReady  bool
		wantErr    error
	}{
		{"empty", nil, 0, false, nil},
		{"one prefix byte", []byte{0xFE}, 0, false, nil},
		{"max body", []byte{0xFE, 0x0F}, 4094, true, nil},
		{"zero length", []byte{0x00, 0x00, 0x04}, 0, false, errBadFrameLength},
		{"4095 length", []byte{0xFF, 0x0F, 0x04}, 0, false, errBadFrameLength},
		{"65535 length", []byte{0xFF, 0xFF, 0x04}, 0, false, errBadFrameLength},
		{"one byte body missing op", []byte{0x01, 0x00}, 0, false, nil},
		{"one byte ping", []byte{0x01, 0x00, 0x04}, 1, true, nil},
		{"one byte commit_ping", []byte{0x01, 0x00, 0x05}, 1, true, nil},
		{"one byte close_conn", []byte{0x01, 0x00, 0x07}, 1, true, nil},
		{"one byte create", []byte{0x01, 0x00, 0x10}, 0, false, errBadFrameLength},
		{"one byte handshake", []byte{0x01, 0x00, 0x00}, 0, false, errBadFrameLength},
		{"one byte unknown", []byte{0x01, 0x00, 0x40}, 0, false, errBadFrameLength},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			length, ready, err := parseFramePrefix(tc.src)
			if tc.wantErr != nil {
				if !errors.Is(err, tc.wantErr) {
					t.Fatalf("err = %v, want %v", err, tc.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected err: %v", err)
			}
			if length != tc.wantLength || ready != tc.wantReady {
				t.Fatalf("got length=%d ready=%v, want length=%d ready=%v",
					length, ready, tc.wantLength, tc.wantReady)
			}
		})
	}
}

func TestOneByteFrameRule(t *testing.T) {
	for _, op := range []wireOp{opPing, opCommitPing, opCloseConn} {
		frame, err := encodeFrame(op, wireEmpty{})
		if err != nil {
			t.Fatalf("op 0x%02x encode: %v", op, err)
		}
		if len(frame) != framePrefix+1 {
			t.Fatalf("op 0x%02x frame length = %d, want 3", op, len(frame))
		}
		decoded, err := decodeFrame(frame)
		if err != nil || decoded.Op != op {
			t.Fatalf("op 0x%02x decode = %+v, %v", op, decoded, err)
		}
		body, err := readFrame(bytes.NewReader(frame))
		if err != nil || !bytes.Equal(body, []byte{byte(op)}) {
			t.Fatalf("op 0x%02x readFrame = %x, %v", op, body, err)
		}
	}

	for _, op := range []byte{0x00, 0x01, 0x10, 0x11, 0x20, 0x30, 0x40, 0xFF} {
		frame := []byte{0x01, 0x00, op}
		_, err := decodeFrame(frame)
		assertCodecError(t, err, errBadFrameLength, codeProtocolError)

		_, err = readFrame(bytes.NewReader(frame))
		assertCodecError(t, err, errBadFrameLength, codeProtocolError)

		_, err = decodeBody([]byte{op})
		assertCodecError(t, err, errBadFrameLength, codeProtocolError)
	}

	// Argument-free ops still reject a trailing argument byte.
	for _, op := range []wireOp{opPing, opCommitPing, opCloseConn} {
		_, err := decodeBody([]byte{byte(op), 0x00})
		assertCodecError(t, err, errTrailingBytes, codeProtocolError)
	}
}

func TestEncodeFrameToAndFrameLength(t *testing.T) {
	if n, err := frameLength(opPing, wireEmpty{}); err != nil || n != 3 {
		t.Fatalf("frameLength(ping) = %d, %v, want 3", n, err)
	}
	if n, err := frameLength(opAppend, wireAppend{}); err != nil || n != framePrefix+1+16+1 {
		t.Fatalf("frameLength(empty append) = %d, %v", n, err)
	}
	if _, err := frameLength(opPing, wireAppend{}); !errors.Is(err, errInvalidClass) {
		t.Fatalf("frameLength with wrong args error = %v", err)
	}
	if _, err := frameLength(wireOp(0x40), wireEmpty{}); !errors.Is(err, errUnknownOp) {
		t.Fatalf("frameLength with unknown op error = %v", err)
	}

	u := testU128(4, 5)
	args := wireAppend{SessionID: u, Payload: []byte("hello")}
	want, err := encodeFrame(opAppend, args)
	if err != nil {
		t.Fatalf("encodeFrame: %v", err)
	}

	dst := make([]byte, len(want))
	n, err := encodeFrameTo(dst, opAppend, args)
	if err != nil {
		t.Fatalf("encodeFrameTo: %v", err)
	}
	if n != len(want) || !bytes.Equal(dst, want) {
		t.Fatalf("encodeFrameTo = %d, %x, want %d, %x", n, dst, len(want), want)
	}

	larger := make([]byte, len(want)+10)
	n, err = encodeFrameTo(larger, opAppend, args)
	if err != nil || n != len(want) || !bytes.Equal(larger[:n], want) {
		t.Fatalf("encodeFrameTo larger = %d, %v", n, err)
	}

	_, err = encodeFrameTo(make([]byte, len(want)-1), opAppend, args)
	assertCodecError(t, err, errBufferTooSmall, 0)

	_, err = encodeFrameTo(make([]byte, len(want)), opAppend, wirePulse{SessionID: u})
	assertCodecError(t, err, errInvalidClass, 0)
}

func TestDecodeFrameStrictConsumption(t *testing.T) {
	if decoded, err := decodeFrame([]byte{0x01, 0x00, 0x04}); err != nil || decoded.Op != opPing {
		t.Fatalf("decode ping = %+v, %v", decoded, err)
	}

	truncatedCases := [][]byte{
		nil,
		{0x01},
		{0x01, 0x00},
		{0x05, 0x00, 0x04},
	}
	for _, frame := range truncatedCases {
		_, err := decodeFrame(frame)
		assertCodecError(t, err, errTruncatedInput, codeProtocolError)
	}

	badLengthCases := [][]byte{
		{0x00, 0x00, 0x04},
		{0xFF, 0x0F, 0x04}, // 4095
		{0xFF, 0xFF, 0x04},
		{0x01, 0x00, 0x10},
		{0x01, 0x00, 0x00},
		{0x01, 0x00, 0x40},
	}
	for _, frame := range badLengthCases {
		_, err := decodeFrame(frame)
		assertCodecError(t, err, errBadFrameLength, codeProtocolError)
	}

	// Extra bytes after the declared frame are trailing bytes.
	_, err := decodeFrame([]byte{0x01, 0x00, 0x04, 0x00})
	assertCodecError(t, err, errTrailingBytes, codeProtocolError)

	// Unknown op inside a multi-byte body.
	_, err = decodeFrame([]byte{0x02, 0x00, 0x40, 0x00})
	assertCodecError(t, err, errUnknownOp, codeProtocolError)

	// A pulse body plus an extra byte declared inside the frame is trailing.
	u := testU128(1, 2)
	body := append([]byte{byte(opPulse)}, u[:]...)
	body = append(body, 0x00)
	frame := make([]byte, framePrefix+len(body))
	frame[0] = byte(len(body))
	frame[1] = 0
	copy(frame[framePrefix:], body)
	_, err = decodeFrame(frame)
	assertCodecError(t, err, errTrailingBytes, codeProtocolError)
}

func TestReadFrameExactConsumptionAndCoalescing(t *testing.T) {
	u := testU128(7, 8)
	first := wireAppend{SessionID: u, Payload: []byte("first")}
	second := wireCompensationDelivery{
		SessionID: u,
		Meta:      wireDeliveryHead{OriginalID: testU128(9, 10), Repeats: 2},
		Final:     true,
		Payload:   []byte("second"),
	}

	var stream bytes.Buffer
	if err := writeFrame(&stream, opAppend, first); err != nil {
		t.Fatalf("write first: %v", err)
	}
	if err := writeFrame(&stream, opCompensationDelivery, second); err != nil {
		t.Fatalf("write second: %v", err)
	}
	data := stream.Bytes()

	r := bytes.NewReader(data)
	body1, err := readFrame(r)
	if err != nil {
		t.Fatalf("readFrame first: %v", err)
	}
	decoded1, err := decodeBody(body1)
	if err != nil || decoded1.Op != opAppend || !reflect.DeepEqual(decoded1.Args, first) {
		t.Fatalf("first decoded = %+v, %v", decoded1, err)
	}

	// Exactly one frame was consumed; the second frame remains in the reader.
	firstFrameLen := framePrefix + 1 + 16 + 1 + len(first.Payload)
	if r.Len() != len(data)-firstFrameLen {
		t.Fatalf("reader remaining = %d, want %d", r.Len(), len(data)-firstFrameLen)
	}
	body2, err := readFrame(r)
	if err != nil {
		t.Fatalf("readFrame second: %v", err)
	}
	decoded2, err := decodeBody(body2)
	if err != nil || decoded2.Op != opCompensationDelivery || !reflect.DeepEqual(decoded2.Args, second) {
		t.Fatalf("second decoded = %+v, %v", decoded2, err)
	}
	if r.Len() != 0 {
		t.Fatalf("reader remaining after two frames = %d", r.Len())
	}
	if _, err := readFrame(r); !errors.Is(err, io.EOF) {
		t.Fatalf("EOF readFrame error = %v, want io.EOF", err)
	}

	// One-byte-at-a-time reads reassemble the same frames.
	slow := &oneByteReader{data: data}
	got1, err := readDecodedFrame(slow)
	if err != nil || got1.Op != opAppend || !reflect.DeepEqual(got1.Args, first) {
		t.Fatalf("slow first = %+v, %v", got1, err)
	}
	got2, err := readDecodedFrame(slow)
	if err != nil || got2.Op != opCompensationDelivery || !reflect.DeepEqual(got2.Args, second) {
		t.Fatalf("slow second = %+v, %v", got2, err)
	}
	if _, err := readDecodedFrame(slow); !errors.Is(err, io.EOF) {
		t.Fatalf("slow EOF error = %v, want io.EOF", err)
	}
}

type oneByteReader struct {
	data []byte
	pos  int
}

func (r *oneByteReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if r.pos >= len(r.data) {
		return 0, io.EOF
	}
	p[0] = r.data[r.pos]
	r.pos++
	return 1, nil
}

func TestReadFrameErrorsAndLimits(t *testing.T) {
	// Bad prefix lengths are rejected before any body is read.
	for _, prefix := range [][]byte{
		{0x00, 0x00},
		{0xFF, 0x0F},
		{0xFF, 0xFF},
	} {
		_, err := readFrame(bytes.NewReader(prefix))
		assertCodecError(t, err, errBadFrameLength, codeProtocolError)
	}

	// Partial prefix and partial body surface as I/O truncation.
	if _, err := readFrame(bytes.NewReader(nil)); !errors.Is(err, io.EOF) {
		t.Fatalf("empty read error = %v, want io.EOF", err)
	}
	if _, err := readFrame(bytes.NewReader([]byte{0xFE})); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("partial prefix error = %v, want io.ErrUnexpectedEOF", err)
	}
	if _, err := readFrame(bytes.NewReader([]byte{0x05, 0x00, 0x04})); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("partial body error = %v, want io.ErrUnexpectedEOF", err)
	}

	// A malformed body is mapped to a CodecError by readDecodedFrame.
	_, err := readDecodedFrame(bytes.NewReader([]byte{0x02, 0x00, 0x40, 0x00}))
	assertCodecError(t, err, errUnknownOp, codeProtocolError)

	// The largest legal frame (4094-byte body) reads cleanly.
	name := strings.Repeat("n", maxName)
	payload := bytes.Repeat([]byte{'p'}, 3826)
	args := wireCreate{CorrelationID: 1, Compensator: name, Payload: payload}
	frame, err := encodeFrame(opCreate, args)
	if err != nil {
		t.Fatalf("encode max create: %v", err)
	}
	if len(frame) != frameCap {
		t.Fatalf("max frame len = %d, want %d", len(frame), frameCap)
	}
	decoded, err := readDecodedFrame(bytes.NewReader(frame))
	if err != nil || decoded.Op != opCreate || !reflect.DeepEqual(decoded.Args, args) {
		t.Fatalf("read max create = %+v, %v", decoded, err)
	}
}

type failWriter struct {
	err   error
	calls int
}

func (w *failWriter) Write(p []byte) (int, error) {
	w.calls++
	return 0, w.err
}

type chunkWriter struct {
	buf bytes.Buffer
	max int
}

func (w *chunkWriter) Write(p []byte) (int, error) {
	if w.max > 0 && len(p) > w.max {
		p = p[:w.max]
	}
	return w.buf.Write(p)
}

type zeroWriter struct{}

func (zeroWriter) Write([]byte) (int, error) { return 0, nil }

func TestWriteFrame(t *testing.T) {
	u := testU128(3, 4)
	args := wireCreate{CorrelationID: 99, Compensator: "svc", Payload: []byte("payload")}
	want, err := encodeFrame(opCreate, args)
	if err != nil {
		t.Fatalf("encodeFrame: %v", err)
	}

	// A writer that accepts a few bytes per call must receive the whole frame.
	cw := &chunkWriter{max: 3}
	if err := writeFrame(cw, opCreate, args); err != nil {
		t.Fatalf("writeFrame chunked: %v", err)
	}
	if !bytes.Equal(cw.buf.Bytes(), want) {
		t.Fatalf("chunked write = %x, want %x", cw.buf.Bytes(), want)
	}

	// Writer errors are returned as-is.
	sentinel := errors.New("write failed")
	fw := &failWriter{err: sentinel}
	if err := writeFrame(fw, opPulse, wirePulse{SessionID: u}); !errors.Is(err, sentinel) {
		t.Fatalf("writeFrame error = %v, want sentinel", err)
	}
	if fw.calls != 1 {
		t.Fatalf("writer calls = %d, want 1", fw.calls)
	}

	// Invalid arguments fail before any write happens.
	fw = &failWriter{err: sentinel}
	err = writeFrame(fw, opPulse, wireAppend{SessionID: u})
	assertCodecError(t, err, errInvalidClass, 0)
	if fw.calls != 0 {
		t.Fatalf("writer called %d times for invalid frame", fw.calls)
	}

	// A writer returning (0, nil) is an ErrShortWrite.
	if err := writeFrame(zeroWriter{}, opPing, wireEmpty{}); !errors.Is(err, io.ErrShortWrite) {
		t.Fatalf("zero writer error = %v, want io.ErrShortWrite", err)
	}
}
