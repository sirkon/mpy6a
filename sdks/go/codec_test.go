package mpy6a

import (
	"bytes"
	"encoding/binary"
	"errors"
	"math"
	"reflect"
	"strings"
	"testing"
)

func testU128(low, high uint64) U128 {
	var v U128
	binary.LittleEndian.PutUint64(v[0:8], low)
	binary.LittleEndian.PutUint64(v[8:16], high)
	return v
}

func assertCodecError(t *testing.T, err error, target error, wantCode uint16) {
	t.Helper()
	if err == nil {
		t.Fatalf("expected an error, got nil")
	}
	var ce *CodecError
	if !errors.As(err, &ce) {
		t.Fatalf("error %v (%T) is not *CodecError", err, err)
	}
	if ce.Code != wantCode {
		t.Fatalf("CodecError.Code = 0x%04x, want 0x%04x (err: %v)", ce.Code, wantCode, err)
	}
	if target != nil && !errors.Is(err, target) {
		t.Fatalf("errors.Is(%v, %v) = false", err, target)
	}
}

func TestWireScalarEncodings(t *testing.T) {
	var buf [32]byte

	{
		w := &wireWriter{dst: buf[:1]}
		if err := w.putU8(0xAB); err != nil {
			t.Fatalf("putU8: %v", err)
		}
		if buf[0] != 0xAB {
			t.Fatalf("u8 = %x", buf[0])
		}
	}
	{
		w := &wireWriter{dst: buf[:2]}
		if err := w.putU16(0xABCD); err != nil {
			t.Fatalf("putU16: %v", err)
		}
		if !bytes.Equal(buf[:2], []byte{0xCD, 0xAB}) {
			t.Fatalf("u16 bytes = %x", buf[:2])
		}
		r := &wireReader{src: buf[:2]}
		if got, err := r.u16(); err != nil || got != 0xABCD {
			t.Fatalf("u16 decode = %x, %v", got, err)
		}
	}
	{
		w := &wireWriter{dst: buf[:4]}
		if err := w.putU32(0xABCDEF01); err != nil {
			t.Fatalf("putU32: %v", err)
		}
		if !bytes.Equal(buf[:4], []byte{0x01, 0xEF, 0xCD, 0xAB}) {
			t.Fatalf("u32 bytes = %x", buf[:4])
		}
		r := &wireReader{src: buf[:4]}
		if got, err := r.u32(); err != nil || got != 0xABCDEF01 {
			t.Fatalf("u32 decode = %x, %v", got, err)
		}
	}
	{
		w := &wireWriter{dst: buf[:8]}
		const value = uint64(0x0102030405060708)
		if err := w.putU64(value); err != nil {
			t.Fatalf("putU64: %v", err)
		}
		want := []byte{0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01}
		if !bytes.Equal(buf[:8], want) {
			t.Fatalf("u64 bytes = %x, want %x", buf[:8], want)
		}
		r := &wireReader{src: buf[:8]}
		if got, err := r.u64(); err != nil || got != value {
			t.Fatalf("u64 decode = %x, %v", got, err)
		}
	}
	{
		w := &wireWriter{dst: buf[:16]}
		value := testU128(0x1112131415161718, 0x0102030405060708)
		if err := w.putU128(value); err != nil {
			t.Fatalf("putU128: %v", err)
		}
		want := []byte{
			0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11,
			0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01,
		}
		if !bytes.Equal(buf[:16], want) {
			t.Fatalf("u128 bytes = %x, want %x", buf[:16], want)
		}
		r := &wireReader{src: buf[:16]}
		if got, err := r.u128(); err != nil || got != value {
			t.Fatalf("u128 decode = %x, %v", got, err)
		}
	}

	// Buffer-too-small writes must not advance the cursor.
	{
		w := &wireWriter{dst: make([]byte, 8)}
		if err := w.putUvarint(300); err != nil {
			t.Fatalf("putUvarint: %v", err)
		}
		if w.pos != 2 {
			t.Fatalf("pos = %d, want 2", w.pos)
		}
		if err := w.putBytes([]byte("abcdef")); !errors.Is(err, errBufferTooSmall) {
			t.Fatalf("putBytes error = %v, want errBufferTooSmall", err)
		}
		if w.pos != 2 {
			t.Fatalf("pos after failed putBytes = %d, want 2", w.pos)
		}
		if err := w.putBytes([]byte("ab")); err != nil {
			t.Fatalf("putBytes: %v", err)
		}
		r := &wireReader{src: w.dst[:w.pos]}
		if v, err := r.uvarint(); err != nil || v != 300 {
			t.Fatalf("uvarint decode = %d, %v", v, err)
		}
		if b, err := r.bytes(); err != nil || !bytes.Equal(b, []byte("ab")) {
			t.Fatalf("bytes decode = %q, %v", b, err)
		}
		if err := r.expectEnd(); err != nil {
			t.Fatalf("expectEnd: %v", err)
		}
	}
}

func TestUvarintBoundariesAndRejection(t *testing.T) {
	values := []uint64{0, 1, 127, 128, 129, 16383, 16384, ^uint64(0)}
	for _, value := range values {
		var buf [10]byte
		n := encodeUvarint(buf[:], value)
		if n != uvarintLen(value) {
			t.Fatalf("uvarint(%d) width = %d, want %d", value, n, uvarintLen(value))
		}
		got, width, err := decodeUvarint(buf[:n])
		if err != nil {
			t.Fatalf("decodeUvarint(%d): %v", value, err)
		}
		if got != value || width != n {
			t.Fatalf("decodeUvarint(%d) = %d, width %d", value, got, width)
		}
	}

	if _, _, err := decodeUvarint(nil); !errors.Is(err, errTruncatedInput) {
		t.Fatalf("empty uvarint error = %v", err)
	}
	if _, _, err := decodeUvarint([]byte{0x80}); !errors.Is(err, errTruncatedInput) {
		t.Fatalf("short uvarint error = %v", err)
	}
	tenContinuations := bytes.Repeat([]byte{0x80}, 10)
	if _, _, err := decodeUvarint(tenContinuations); !errors.Is(err, errCorruptInput) {
		t.Fatalf("unterminated 10-byte uvarint error = %v", err)
	}
	elevenBytes := append(append([]byte{}, tenContinuations...), 0x01)
	if _, _, err := decodeUvarint(elevenBytes); !errors.Is(err, errCorruptInput) {
		t.Fatalf("11-byte uvarint error = %v", err)
	}
	overflow := append(bytes.Repeat([]byte{0x80}, 9), 0x02)
	if _, _, err := decodeUvarint(overflow); !errors.Is(err, errCorruptInput) {
		t.Fatalf("overflowing uvarint error = %v", err)
	}
	maxEncoding := append(bytes.Repeat([]byte{0xff}, 9), 0x01)
	if got, n, err := decodeUvarint(maxEncoding); err != nil || n != 10 || got != ^uint64(0) {
		t.Fatalf("max uvarint = %x, width %d, err %v", got, n, err)
	}

	// A ten-byte encoding whose final byte is > 1 overflows 64 bits.
	if _, _, err := decodeUvarint(append(bytes.Repeat([]byte{0xff}, 9), 0x02)); !errors.Is(err, errCorruptInput) {
		t.Fatalf("10-byte overflow error = %v", err)
	}
	if _, _, err := decodeUvarint(append(bytes.Repeat([]byte{0xff}, 9), 0x01)); err != nil {
		t.Fatalf("10-byte max cannot overflow: %v", err)
	}
}

func TestBytesBoolAndFloat32Primitives(t *testing.T) {
	var buf [64]byte
	{
		w := &wireWriter{dst: buf[:]}
		value := []byte("hello, varint")
		if err := w.putBytes(value); err != nil {
			t.Fatalf("putBytes: %v", err)
		}
		if w.pos != len(value)+1 {
			t.Fatalf("putBytes width = %d, want %d", w.pos, len(value)+1)
		}
		r := &wireReader{src: buf[:w.pos]}
		got, err := r.bytes()
		if err != nil || !bytes.Equal(got, value) {
			t.Fatalf("bytes = %q, %v", got, err)
		}
		if err := r.expectEnd(); err != nil {
			t.Fatalf("expectEnd: %v", err)
		}
		// The decoded slice aliases the input body.
		if len(got) > 0 && &got[0] != &buf[1] {
			t.Fatal("decoded bytes do not alias the source")
		}
		if _, err := (&wireReader{src: buf[:w.pos-1]}).bytes(); !errors.Is(err, errTruncatedInput) {
			t.Fatalf("truncated bytes error = %v", err)
		}
		if _, err := (&wireReader{src: []byte{0x05, 'a', 'b'}}).bytes(); !errors.Is(err, errTruncatedInput) {
			t.Fatalf("short payload error = %v", err)
		}
		if err := (&wireWriter{dst: buf[:2]}).putBytes([]byte("abcdef")); !errors.Is(err, errBufferTooSmall) {
			t.Fatalf("short dst bytes error = %v", err)
		}
	}
	{
		for _, v := range []bool{false, true} {
			var b [1]byte
			w := &wireWriter{dst: b[:]}
			if err := w.putBool(v); err != nil {
				t.Fatalf("putBool(%v): %v", v, err)
			}
			want := byte(0)
			if v {
				want = 1
			}
			if b[0] != want {
				t.Fatalf("bool bytes = %x, want %x", b[0], want)
			}
			r := &wireReader{src: b[:]}
			if got, err := r.boolean(); err != nil || got != v {
				t.Fatalf("bool decode = %v, %v", got, err)
			}
		}
		if _, err := (&wireReader{src: []byte{2}}).boolean(); !errors.Is(err, errInvalidBool) {
			t.Fatalf("bad bool error = %v", err)
		}
		if _, err := (&wireReader{src: []byte{}}).boolean(); !errors.Is(err, errTruncatedInput) {
			t.Fatalf("truncated bool error = %v", err)
		}
	}
	{
		values := []float32{0, 1, 1.5, -2.25, math.Float32frombits(0x7fc00001)}
		for _, v := range values {
			var b [4]byte
			w := &wireWriter{dst: b[:]}
			if err := w.putF32(v); err != nil {
				t.Fatalf("putF32(%v): %v", v, err)
			}
			want := math.Float32bits(v)
			if got := binary.LittleEndian.Uint32(b[:]); got != want {
				t.Fatalf("f32 bits = %08x, want %08x", got, want)
			}
			r := &wireReader{src: b[:]}
			got, err := r.f32()
			if err != nil || math.Float32bits(got) != want {
				t.Fatalf("f32 decode = %v (%08x), %v", got, math.Float32bits(got), err)
			}
		}
	}
	{
		r := &wireReader{src: []byte{0x01, 0x02}}
		if _, err := r.u8(); err != nil {
			t.Fatalf("u8: %v", err)
		}
		if err := r.expectEnd(); !errors.Is(err, errTrailingBytes) {
			t.Fatalf("trailing error = %v", err)
		}
	}
}

func TestOpClassesAndAssignments(t *testing.T) {
	for code := 0; code < 256; code++ {
		c := uint8(code)
		class, ok := classOf(c)
		switch {
		case c <= 0x0F:
			if !ok || class != classControl {
				t.Fatalf("classOf(0x%02x) = %v, %v, want control", c, class, ok)
			}
		case c <= 0x1F:
			if !ok || class != classSession {
				t.Fatalf("classOf(0x%02x) = %v, %v, want session", c, class, ok)
			}
		case c <= 0x2F:
			if !ok || class != classCommit {
				t.Fatalf("classOf(0x%02x) = %v, %v, want commit", c, class, ok)
			}
		case c <= 0x3F:
			if !ok || class != classCompensation {
				t.Fatalf("classOf(0x%02x) = %v, %v, want compensation", c, class, ok)
			}
		default:
			if ok {
				t.Fatalf("classOf(0x%02x) = %v, want no class", c, class)
			}
		}
	}

	assigned := map[uint8]wireOp{
		0x00: opHandshake,
		0x01: opHandshakeResult,
		0x02: opHandshakeReverse,
		0x03: opHandshakeReverseResult,
		0x04: opPing,
		0x05: opCommitPing,
		0x06: opBusy,
		0x07: opCloseConn,
		0x10: opCreate,
		0x11: opAppend,
		0x12: opOverwrite,
		0x13: opCloseSession,
		0x14: opRepeat,
		0x15: opPulse,
		0x20: opCommitCreate,
		0x21: opCommitAppend,
		0x22: opCommitOverwrite,
		0x23: opCommitClose,
		0x24: opCommitRepeat,
		0x25: opCommitPulse,
		0x30: opCompensationDelivery,
		0x31: opCommitCompensationAck,
	}
	if len(assigned) != 22 {
		t.Fatalf("assigned op count = %d, want 22", len(assigned))
	}
	for code := 0; code < 256; code++ {
		c := uint8(code)
		op, err := opOf(c)
		want, ok := assigned[c]
		if ok {
			if err != nil || op != want {
				t.Fatalf("opOf(0x%02x) = 0x%02x, %v, want 0x%02x", c, op, err, want)
			}
			if _, ok := classOf(c); !ok {
				t.Fatalf("assigned op 0x%02x has no class", c)
			}
		} else if !errors.Is(err, errUnknownOp) {
			t.Fatalf("opOf(0x%02x) error = %v, want errUnknownOp", c, err)
		}
	}
	for _, c := range []uint8{0x08, 0x0F, 0x16, 0x1F, 0x26, 0x2F, 0x32, 0x3F, 0x40, 0xFF} {
		if _, err := opOf(c); !errors.Is(err, errUnknownOp) {
			t.Fatalf("opOf(0x%02x) error = %v, want errUnknownOp", c, err)
		}
	}

	for _, c := range []uint8{0x04, 0x05, 0x07} {
		if !isOneByteBodyOp(c) {
			t.Fatalf("isOneByteBodyOp(0x%02x) = false, want true", c)
		}
	}
	for _, c := range []uint8{0x00, 0x01, 0x06, 0x10, 0x20, 0x30, 0x40, 0xFF} {
		if isOneByteBodyOp(c) {
			t.Fatalf("isOneByteBodyOp(0x%02x) = true, want false", c)
		}
	}
}

func TestErrorCodeNamespaceAndTaxonomy(t *testing.T) {
	type infoCase struct {
		code       uint16
		name       string
		repeatable bool
		closes     bool
	}
	cases := []infoCase{
		{codeInternal, "internal", false, false},
		{codeProtocolError, "protocol_error", false, true},
		{codeFrameTooLarge, "frame_too_large", false, true},
		{codeBadArgument, "bad_argument", false, false},
		{codeVersionMismatch, "version_mismatch", false, true},
		{codeBadGreet, "bad_greet", false, true},
		{codeUnsupportedComp, "unsupported_compensator", false, false},
		{codeNoIndexAvailable, "no_index_available", true, false},
		{codePingTimeoutMismatch, "ping_timeout_mismatch", false, true},
		{codePulseTimeoutMismatch, "pulse_timeout_mismatch", false, true},
		{codeNotAccepting, "not_accepting", true, false},
		{codeBackpressured, "backpressured", true, false},
		{codeConsensusRefused, "consensus_refused", false, false},
		{codeUnknownCompensator, "unknown_compensator", false, false},
		{codeUnknownSession, "unknown_session", false, false},
		{codeForeignIndex, "foreign_index", false, false},
		{codeSessionTooLarge, "session_too_large", false, false},
	}
	for _, tc := range cases {
		info, ok := errorCodeInfoOf(tc.code)
		if !ok {
			t.Fatalf("errorCodeInfoOf(0x%04x) unknown", tc.code)
		}
		if info.Name != tc.name || info.Repeatable != tc.repeatable || info.Closes != tc.closes {
			t.Fatalf("errorCodeInfoOf(0x%04x) = %+v, want %s repeatable=%v closes=%v",
				tc.code, info, tc.name, tc.repeatable, tc.closes)
		}
		wireErr := wireCommitError{Code: tc.code, Description: "desc"}
		if wireErr.repeatable() != tc.repeatable || wireErr.closes() != tc.closes {
			t.Fatalf("wireCommitError flags for 0x%04x = repeatable %v closes %v",
				tc.code, wireErr.repeatable(), wireErr.closes())
		}
		pe := wireErr.protocolError()
		var asErr error = pe
		var target *ProtocolError
		if !errors.As(asErr, &target) {
			t.Fatalf("errors.As failed for code 0x%04x", tc.code)
		}
		if target.Code != tc.code || target.Description != "desc" ||
			target.Repeatable != tc.repeatable || target.Closes != tc.closes {
			t.Fatalf("ProtocolError for 0x%04x = %+v", tc.code, target)
		}
	}

	for _, code := range []uint16{0x0000, 0x0012, 0x9999, 0xFFFF} {
		if _, ok := errorCodeInfoOf(code); ok {
			t.Fatalf("unknown code 0x%04x classified as known", code)
		}
		wireErr := wireCommitError{Code: code, Description: "unknown"}
		if wireErr.repeatable() || wireErr.closes() {
			t.Fatalf("unknown code 0x%04x must be terminal and non-closing", code)
		}
		pe := wireErr.protocolError()
		if pe.Code != code || pe.Description != "unknown" || pe.Repeatable || pe.Closes {
			t.Fatalf("unknown code ProtocolError = %+v", pe)
		}
	}

	// Unknown codes survive a full encode/decode roundtrip unchanged.
	u := testU128(1, 2)
	frame, err := encodeFrame(opCommitClose, wireCommitSession{
		SessionID: u,
		Err:       &wireCommitError{Code: 0x9999, Description: "unknown code"},
	})
	if err != nil {
		t.Fatalf("encode: %v", err)
	}
	decoded, err := decodeFrame(frame)
	if err != nil {
		t.Fatalf("decode: %v", err)
	}
	commit := decoded.Args.(wireCommitSession)
	if commit.Err == nil || commit.Err.Code != 0x9999 || commit.Err.Description != "unknown code" {
		t.Fatalf("decoded unknown error = %+v", commit.Err)
	}
	if pe := commit.Err.protocolError(); pe.Code != 0x9999 || pe.Repeatable || pe.Closes {
		t.Fatalf("decoded unknown ProtocolError = %+v", pe)
	}
}

func TestEveryOperationRoundtrips(t *testing.T) {
	u1 := testU128(0x1112131415161718, 0x0102030405060708)
	u2 := testU128(0x2122232425262728, 0x030405060708090A)

	cases := []struct {
		name string
		op   wireOp
		args wireArgs
	}{
		{"handshake", opHandshake, wireHandshake{
			Version:              protocolVersion,
			Excluded:             []uint16{0, ^uint16(0)},
			Compensator:          "svc",
			ClientPingTimeoutS:   4,
			ClientPulseRefreshMs: 1800,
		}},
		{"handshake extrema", opHandshake, wireHandshake{
			Version:              protocolVersion,
			Excluded:             nil,
			Compensator:          strings.Repeat("n", maxName),
			ClientPingTimeoutS:   0,
			ClientPulseRefreshMs: ^uint64(0),
		}},
		{"handshake_result success", opHandshakeResult, wireHandshakeResult{
			IndexID:             2,
			NumIndexes:          5,
			ShardPingTimeoutS:   10,
			ShardPulseTimeoutMs: 4000,
		}},
		{"handshake_result refusal", opHandshakeResult, wireHandshakeResult{
			Err: &wireCommitError{Code: codeVersionMismatch, Description: "version_mismatch"},
		}},
		{"handshake_reverse", opHandshakeReverse, wireHandshakeReverse{
			Version:             protocolVersion,
			Compensator:         "svc",
			IndexID:             1,
			NumIndexes:          3,
			ShardPingTimeoutS:   10,
			ShardPulseTimeoutMs: 4000,
		}},
		{"handshake_reverse_result success", opHandshakeReverseResult, wireHandshakeReverseResult{
			Compensator:          "svc",
			ClientPingTimeoutS:   4,
			ClientPulseRefreshMs: 1800,
		}},
		{"handshake_reverse_result refusal", opHandshakeReverseResult, wireHandshakeReverseResult{
			Err: &wireCommitError{Code: codeUnsupportedComp, Description: "unsupported_compensator"},
		}},
		{"ping", opPing, wireEmpty{}},
		{"commit_ping", opCommitPing, wireEmpty{}},
		{"busy", opBusy, wireBusy{CPU: 0.5, IO: 0.25, Mem: 0.75, Force: 2}},
		{"close_conn", opCloseConn, wireEmpty{}},
		{"create", opCreate, wireCreate{CorrelationID: 7, Compensator: "svc", Payload: []byte("abc")}},
		{"append", opAppend, wireAppend{SessionID: u1, Payload: []byte("abc")}},
		{"overwrite", opOverwrite, wireOverwrite{SessionID: u1, Payload: []byte("xyz")}},
		{"close_session", opCloseSession, wireCloseSession{SessionID: u1}},
		{"repeat", opRepeat, wireRepeat{SessionID: u1, TimeoutSecs: 9}},
		{"pulse", opPulse, wirePulse{SessionID: u1}},
		{"commit_create success", opCommitCreate, wireCommitCreate{CorrelationID: 7, SessionID: u2}},
		{"commit_create refusal", opCommitCreate, wireCommitCreate{
			CorrelationID: 7,
			Err:           &wireCommitError{Code: codeUnknownCompensator, Description: "no name"},
		}},
		{"commit_append success", opCommitAppend, wireCommitSession{SessionID: u1}},
		{"commit_append error", opCommitAppend, wireCommitSession{
			SessionID: u1,
			Err:       &wireCommitError{Code: codeBackpressured, Description: "backpressured"},
		}},
		{"commit_overwrite success", opCommitOverwrite, wireCommitSession{SessionID: u1}},
		{"commit_overwrite error", opCommitOverwrite, wireCommitSession{
			SessionID: u1,
			Err:       &wireCommitError{Code: codeUnknownSession},
		}},
		{"commit_close success", opCommitClose, wireCommitSession{SessionID: u1}},
		{"commit_close error", opCommitClose, wireCommitSession{
			SessionID: u1,
			Err:       &wireCommitError{Code: codeSessionTooLarge, Description: "too large"},
		}},
		{"commit_repeat success", opCommitRepeat, wireCommitSession{SessionID: u1}},
		{"commit_repeat error", opCommitRepeat, wireCommitSession{
			SessionID: u1,
			Err:       &wireCommitError{Code: codeBadArgument, Description: "timeout_secs = 0"},
		}},
		{"commit_pulse success", opCommitPulse, wireCommitSession{SessionID: u1}},
		{"commit_pulse error", opCommitPulse, wireCommitSession{
			SessionID: u1,
			Err:       &wireCommitError{Code: codeForeignIndex},
		}},
		{"compensation head", opCompensationDelivery, wireCompensationDelivery{
			SessionID: u1,
			Meta:      wireDeliveryHead{OriginalID: u2, Repeats: 2},
			Final:     true,
			Payload:   []byte("abc"),
		}},
		{"compensation continuation", opCompensationDelivery, wireCompensationDelivery{
			SessionID: u1,
			Meta:      wireDeliveryContinuation{SeqID: 7},
			Final:     false,
			Payload:   []byte("def"),
		}},
		{"commit_compensation_delivery success", opCommitCompensationAck, wireCommitCompensationDelivery{
			SessionID: u1,
			SeqID:     2,
		}},
		{"commit_compensation_delivery error", opCommitCompensationAck, wireCommitCompensationDelivery{
			SessionID: u1,
			SeqID:     3,
			Err:       &wireCommitError{Code: codeBackpressured, Description: "busy"},
		}},
	}

	seen := make(map[wireOp]bool)
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			frame, err := encodeFrame(tc.op, tc.args)
			if err != nil {
				t.Fatalf("encodeFrame: %v", err)
			}
			if len(frame) > frameCap {
				t.Fatalf("frame length %d exceeds cap %d", len(frame), frameCap)
			}
			if len(frame) < framePrefix+1 {
				t.Fatalf("frame too short: %d", len(frame))
			}
			bodyLen := int(binary.LittleEndian.Uint16(frame[:framePrefix]))
			if bodyLen != len(frame)-framePrefix {
				t.Fatalf("prefix length = %d, actual body = %d", bodyLen, len(frame)-framePrefix)
			}
			if wireOp(frame[framePrefix]) != tc.op {
				t.Fatalf("op byte = 0x%02x, want 0x%02x", frame[framePrefix], tc.op)
			}

			decoded, err := decodeFrame(frame)
			if err != nil {
				t.Fatalf("decodeFrame: %v", err)
			}
			if decoded.Op != tc.op {
				t.Fatalf("decoded op = 0x%02x, want 0x%02x", decoded.Op, tc.op)
			}
			if !reflect.DeepEqual(decoded.Args, tc.args) {
				t.Fatalf("decoded args = %#v, want %#v", decoded.Args, tc.args)
			}

			bodyDecoded, err := decodeBody(frame[framePrefix:])
			if err != nil {
				t.Fatalf("decodeBody: %v", err)
			}
			if bodyDecoded.Op != tc.op || !reflect.DeepEqual(bodyDecoded.Args, tc.args) {
				t.Fatalf("decodeBody = %#v", bodyDecoded)
			}

			body := make([]byte, len(frame)-framePrefix)
			n, err := encodeBody(body, tc.op, tc.args)
			if err != nil {
				t.Fatalf("encodeBody: %v", err)
			}
			if n != len(body) || !bytes.Equal(body, frame[framePrefix:]) {
				t.Fatalf("encodeBody output differs from encodeFrame: n=%d want=%d", n, len(body))
			}
			seen[tc.op] = true
		})
	}

	for code := 0; code < 256; code++ {
		c := uint8(code)
		op, err := opOf(c)
		if err != nil {
			continue
		}
		if !seen[op] {
			t.Fatalf("op 0x%02x was not covered by the roundtrip table", c)
		}
	}
}

func TestGoldenFrameBytes(t *testing.T) {
	cases := []struct {
		name string
		op   wireOp
		args wireArgs
		want []byte
	}{
		{"ping", opPing, wireEmpty{}, []byte{0x01, 0x00, 0x04}},
		{"commit_ping", opCommitPing, wireEmpty{}, []byte{0x01, 0x00, 0x05}},
		{"close_conn", opCloseConn, wireEmpty{}, []byte{0x01, 0x00, 0x07}},
	}
	for _, tc := range cases {
		frame, err := encodeFrame(tc.op, tc.args)
		if err != nil {
			t.Fatalf("%s: %v", tc.name, err)
		}
		if !bytes.Equal(frame, tc.want) {
			t.Fatalf("%s frame = %x, want %x", tc.name, frame, tc.want)
		}
	}

	u := testU128(0x1112131415161718, 0x0102030405060708)
	wantCloseSession := []byte{0x11, 0x00, 0x13}
	wantCloseSession = append(wantCloseSession,
		0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11,
		0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01,
	)
	frame, err := encodeFrame(opCloseSession, wireCloseSession{SessionID: u})
	if err != nil {
		t.Fatalf("close_session: %v", err)
	}
	if !bytes.Equal(frame, wantCloseSession) {
		t.Fatalf("close_session frame = %x, want %x", frame, wantCloseSession)
	}

	// Busy uses little-endian IEEE-754 bit patterns and a one-byte force.
	busy, err := encodeFrame(opBusy, wireBusy{CPU: 0.5, IO: 0.25, Mem: 1, Force: 3})
	if err != nil {
		t.Fatalf("busy: %v", err)
	}
	wantBusy := []byte{0x0e, 0x00, 0x06}
	for _, f := range []float32{0.5, 0.25, 1} {
		var b [4]byte
		binary.LittleEndian.PutUint32(b[:], math.Float32bits(f))
		wantBusy = append(wantBusy, b[:]...)
	}
	wantBusy = append(wantBusy, 3)
	if !bytes.Equal(busy, wantBusy) {
		t.Fatalf("busy frame = %x, want %x", busy, wantBusy)
	}
}

func TestOptionalCommitErrorTail(t *testing.T) {
	u := testU128(9, 9)
	baseFrame, err := encodeFrame(opCommitAppend, wireCommitSession{SessionID: u})
	if err != nil {
		t.Fatalf("encode base: %v", err)
	}
	if len(baseFrame) != framePrefix+1+16 {
		t.Fatalf("base frame length = %d", len(baseFrame))
	}
	base := append([]byte{}, baseFrame[framePrefix:]...)
	decoded, err := decodeBody(base)
	if err != nil {
		t.Fatalf("decode base: %v", err)
	}
	if decoded.Args.(wireCommitSession).Err != nil {
		t.Fatal("base commit unexpectedly has an error")
	}

	// A one-byte remainder is truncated.
	one := append(append([]byte{}, base...), 0x01)
	_, err = decodeBody(one)
	assertCodecError(t, err, errTruncatedInput, codeProtocolError)

	// A code with no description is legal.
	two := append(append([]byte{}, base...), 0x04, 0x00)
	decoded, err = decodeBody(two)
	if err != nil {
		t.Fatalf("decode two-byte tail: %v", err)
	}
	commit := decoded.Args.(wireCommitSession)
	if commit.Err == nil || commit.Err.Code != codeBadArgument || commit.Err.Description != "" {
		t.Fatalf("decoded error = %+v", commit.Err)
	}

	// Description occupies the remainder of the frame with no prefix.
	tail := make([]byte, 2+255)
	binary.LittleEndian.PutUint16(tail[:2], codeInternal)
	for i := 2; i < len(tail); i++ {
		tail[i] = 'd'
	}
	full := append(append([]byte{}, base...), tail...)
	decoded, err = decodeBody(full)
	if err != nil {
		t.Fatalf("decode description tail: %v", err)
	}
	if got := decoded.Args.(wireCommitSession).Err; got == nil || len(got.Description) != 255 {
		t.Fatalf("decoded description = %+v", got)
	}

	// Exactly 256 description bytes is the cap; 257 is rejected on decode.
	capTail := make([]byte, 2+maxDesc)
	binary.LittleEndian.PutUint16(capTail[:2], codeInternal)
	for i := 2; i < len(capTail); i++ {
		capTail[i] = 'd'
	}
	atCap := append(append([]byte{}, base...), capTail...)
	decoded, err = decodeBody(atCap)
	if err != nil {
		t.Fatalf("decode capped description: %v", err)
	}
	if got := len(decoded.Args.(wireCommitSession).Err.Description); got != maxDesc {
		t.Fatalf("description length = %d, want %d", got, maxDesc)
	}
	overTail := make([]byte, 2+maxDesc+1)
	binary.LittleEndian.PutUint16(overTail[:2], codeInternal)
	for i := 2; i < len(overTail); i++ {
		overTail[i] = 'd'
	}
	over := append(append([]byte{}, base...), overTail...)
	_, err = decodeBody(over)
	assertCodecError(t, err, errInvalidDescription, codeProtocolError)

	// Encoding refuses descriptions above the cap too.
	desc256 := strings.Repeat("d", maxDesc)
	if _, err := encodeFrame(opCommitClose, wireCommitSession{
		SessionID: u,
		Err:       &wireCommitError{Code: codeInternal, Description: desc256},
	}); err != nil {
		t.Fatalf("encode 256-byte description: %v", err)
	}
	desc257 := strings.Repeat("d", maxDesc+1)
	_, err = encodeFrame(opCommitClose, wireCommitSession{
		SessionID: u,
		Err:       &wireCommitError{Code: codeInternal, Description: desc257},
	})
	assertCodecError(t, err, errInvalidDescription, codeProtocolError)
}

func TestStatusByteVariants(t *testing.T) {
	// handshake_result success carries shard timeouts.
	frame, err := encodeFrame(opHandshakeResult, wireHandshakeResult{
		IndexID:             2,
		NumIndexes:          5,
		ShardPingTimeoutS:   10,
		ShardPulseTimeoutMs: 4000,
	})
	if err != nil {
		t.Fatalf("encode handshake_result: %v", err)
	}
	if frame[framePrefix+1] != 0 {
		t.Fatalf("handshake_result status = %d, want 0", frame[framePrefix+1])
	}
	decoded, err := decodeFrame(frame)
	if err != nil {
		t.Fatalf("decode handshake_result: %v", err)
	}
	hr := decoded.Args.(wireHandshakeResult)
	if hr.IndexID != 2 || hr.NumIndexes != 5 || hr.ShardPingTimeoutS != 10 ||
		hr.ShardPulseTimeoutMs != 4000 || hr.Err != nil {
		t.Fatalf("handshake_result = %+v", hr)
	}

	// handshake_result refusal uses status 1 and a commit_error.
	frame, err = encodeFrame(opHandshakeResult, wireHandshakeResult{
		Err: &wireCommitError{Code: codeNoIndexAvailable, Description: "no_index_available"},
	})
	if err != nil {
		t.Fatalf("encode refusal: %v", err)
	}
	if frame[framePrefix+1] != 1 {
		t.Fatalf("refusal status = %d, want 1", frame[framePrefix+1])
	}
	decoded, err = decodeFrame(frame)
	if err != nil {
		t.Fatalf("decode refusal: %v", err)
	}
	hr = decoded.Args.(wireHandshakeResult)
	if hr.Err == nil || hr.Err.Code != codeNoIndexAvailable || hr.Err.Description != "no_index_available" {
		t.Fatalf("refusal = %+v", hr.Err)
	}
	if hr.ShardPingTimeoutS != 0 || hr.ShardPulseTimeoutMs != 0 || hr.IndexID != 0 {
		t.Fatalf("refusal carries success fields: %+v", hr)
	}

	// handshake_reverse_result branches on the same status byte.
	frame, err = encodeFrame(opHandshakeReverseResult, wireHandshakeReverseResult{
		Compensator:          "svc",
		ClientPingTimeoutS:   4,
		ClientPulseRefreshMs: 1800,
	})
	if err != nil {
		t.Fatalf("encode reverse result: %v", err)
	}
	decoded, err = decodeFrame(frame)
	if err != nil {
		t.Fatalf("decode reverse result: %v", err)
	}
	rr := decoded.Args.(wireHandshakeReverseResult)
	if rr.Compensator != "svc" || rr.ClientPingTimeoutS != 4 || rr.ClientPulseRefreshMs != 1800 || rr.Err != nil {
		t.Fatalf("reverse result = %+v", rr)
	}
	frame, err = encodeFrame(opHandshakeReverseResult, wireHandshakeReverseResult{
		Err: &wireCommitError{Code: codePingTimeoutMismatch},
	})
	if err != nil {
		t.Fatalf("encode reverse refusal: %v", err)
	}
	if frame[framePrefix+1] != 1 {
		t.Fatalf("reverse refusal status = %d, want 1", frame[framePrefix+1])
	}
	decoded, err = decodeFrame(frame)
	if err != nil {
		t.Fatalf("decode reverse refusal: %v", err)
	}
	if rr := decoded.Args.(wireHandshakeReverseResult); rr.Err == nil || rr.Err.Code != codePingTimeoutMismatch {
		t.Fatalf("reverse refusal = %+v", rr.Err)
	}

	// commit_create success and refusal.
	frame, err = encodeFrame(opCommitCreate, wireCommitCreate{CorrelationID: 7, SessionID: testU128(11, 0)})
	if err != nil {
		t.Fatalf("encode commit_create: %v", err)
	}
	if frame[framePrefix+1+8] != 0 {
		t.Fatalf("commit_create status = %d, want 0", frame[framePrefix+1+8])
	}
	decoded, err = decodeFrame(frame)
	if err != nil {
		t.Fatalf("decode commit_create: %v", err)
	}
	cc := decoded.Args.(wireCommitCreate)
	if cc.CorrelationID != 7 || cc.SessionID != testU128(11, 0) || cc.Err != nil {
		t.Fatalf("commit_create success = %+v", cc)
	}
	frame, err = encodeFrame(opCommitCreate, wireCommitCreate{
		CorrelationID: 7,
		Err:           &wireCommitError{Code: codeUnknownCompensator, Description: "no name"},
	})
	if err != nil {
		t.Fatalf("encode commit_create refusal: %v", err)
	}
	if frame[framePrefix+1+8] != 1 {
		t.Fatalf("commit_create refusal status = %d, want 1", frame[framePrefix+1+8])
	}
	decoded, err = decodeFrame(frame)
	if err != nil {
		t.Fatalf("decode commit_create refusal: %v", err)
	}
	cc = decoded.Args.(wireCommitCreate)
	if cc.CorrelationID != 7 || cc.SessionID != (U128{}) ||
		cc.Err == nil || cc.Err.Code != codeUnknownCompensator || cc.Err.Description != "no name" {
		t.Fatalf("commit_create refusal = %+v", cc)
	}
}

func TestPayloadCapacityBoundaries(t *testing.T) {
	name := strings.Repeat("n", maxName)
	payload := bytes.Repeat([]byte{'p'}, frameCap)
	u := testU128(0x1112131415161718, 0x0102030405060708)

	// create: 2 prefix + 1 op + 8 corr + (2 + 255 name) fixed => 3826 payload.
	createArgs := wireCreate{CorrelationID: 0, Compensator: name}
	if got := payloadMax(opCreate, createArgs); got != 3826 {
		t.Fatalf("create payloadMax = %d, want 3826", got)
	}
	createMax := wireCreate{CorrelationID: 0, Compensator: name, Payload: payload[:3826]}
	if got := payloadMax(opCreate, createMax); got != 3826 {
		t.Fatalf("create payloadMax with full payload = %d, want 3826", got)
	}
	if n, err := frameLength(opCreate, createMax); err != nil || n != frameCap {
		t.Fatalf("create frameLength = %d, %v, want %d", n, err, frameCap)
	}
	frame, err := encodeFrame(opCreate, createMax)
	if err != nil {
		t.Fatalf("encode max create: %v", err)
	}
	if len(frame) != frameCap {
		t.Fatalf("max create frame length = %d, want %d", len(frame), frameCap)
	}
	decoded, err := decodeFrame(frame)
	if err != nil {
		t.Fatalf("decode max create: %v", err)
	}
	gotCreate := decoded.Args.(wireCreate)
	if gotCreate.Compensator != name || len(gotCreate.Payload) != 3826 {
		t.Fatalf("decoded max create name=%d payload=%d", len(gotCreate.Compensator), len(gotCreate.Payload))
	}
	_, err = encodeFrame(opCreate, wireCreate{CorrelationID: 0, Compensator: name, Payload: payload[:3827]})
	assertCodecError(t, err, errBadFrameLength, codeProtocolError)

	// append and overwrite: 2 + 1 + 16 + 2 + 4075 = 4096.
	for _, tc := range []struct {
		name string
		op   wireOp
		args wireArgs
		max  int
	}{
		{"append", opAppend, wireAppend{SessionID: u}, 4075},
		{"overwrite", opOverwrite, wireOverwrite{SessionID: u}, 4075},
	} {
		if got := payloadMax(tc.op, tc.args); got != tc.max {
			t.Fatalf("%s payloadMax = %d, want %d", tc.name, got, tc.max)
		}
		var full wireArgs
		switch tc.op {
		case opAppend:
			full = wireAppend{SessionID: u, Payload: payload[:tc.max]}
		case opOverwrite:
			full = wireOverwrite{SessionID: u, Payload: payload[:tc.max]}
		}
		if n, err := frameLength(tc.op, full); err != nil || n != frameCap {
			t.Fatalf("%s frameLength = %d, %v, want %d", tc.name, n, err, frameCap)
		}
		frame, err := encodeFrame(tc.op, full)
		if err != nil {
			t.Fatalf("%s encode: %v", tc.name, err)
		}
		if len(frame) != frameCap {
			t.Fatalf("%s frame length = %d, want %d", tc.name, len(frame), frameCap)
		}
		decoded, err := decodeFrame(frame)
		if err != nil {
			t.Fatalf("%s decode: %v", tc.name, err)
		}
		var gotPayload []byte
		switch v := decoded.Args.(type) {
		case wireAppend:
			gotPayload = v.Payload
		case wireOverwrite:
			gotPayload = v.Payload
		default:
			t.Fatalf("%s decoded args type = %T", tc.name, decoded.Args)
		}
		if len(gotPayload) != tc.max {
			t.Fatalf("%s decoded payload = %d, want %d", tc.name, len(gotPayload), tc.max)
		}
		switch tc.op {
		case opAppend:
			_, err = encodeFrame(opAppend, wireAppend{SessionID: u, Payload: payload[:tc.max+1]})
		case opOverwrite:
			_, err = encodeFrame(opOverwrite, wireOverwrite{SessionID: u, Payload: payload[:tc.max+1]})
		}
		assertCodecError(t, err, errBadFrameLength, codeProtocolError)
	}

	// Compensation delivery head: repeats width affects capacity.
	headArgs := wireCompensationDelivery{
		SessionID: u,
		Meta:      wireDeliveryHead{OriginalID: u, Repeats: 16383},
		Final:     false,
	}
	if got := payloadMax(opCompensationDelivery, headArgs); got != 4055 {
		t.Fatalf("head payloadMax = %d, want 4055", got)
	}
	headZeroWidth := wireCompensationDelivery{
		SessionID: u,
		Meta:      wireDeliveryHead{OriginalID: u, Repeats: 0},
		Final:     false,
	}
	if got := payloadMax(opCompensationDelivery, headZeroWidth); got != 4056 {
		t.Fatalf("head(0 repeats) payloadMax = %d, want 4056", got)
	}
	headMax := wireCompensationDelivery{
		SessionID: u,
		Meta:      wireDeliveryHead{OriginalID: u, Repeats: 16383},
		Final:     true,
		Payload:   payload[:4055],
	}
	if n, err := frameLength(opCompensationDelivery, headMax); err != nil || n != frameCap {
		t.Fatalf("head frameLength = %d, %v, want %d", n, err, frameCap)
	}
	frame, err = encodeFrame(opCompensationDelivery, headMax)
	if err != nil {
		t.Fatalf("encode max head: %v", err)
	}
	if len(frame) != frameCap {
		t.Fatalf("max head frame length = %d, want %d", len(frame), frameCap)
	}
	decoded, err = decodeFrame(frame)
	if err != nil {
		t.Fatalf("decode max head: %v", err)
	}
	gotHead := decoded.Args.(wireCompensationDelivery)
	if len(gotHead.Payload) != 4055 || !gotHead.Final || gotHead.Meta != (wireDeliveryHead{OriginalID: u, Repeats: 16383}) {
		t.Fatalf("decoded max head = meta %+v final %v payload %d", gotHead.Meta, gotHead.Final, len(gotHead.Payload))
	}
	headOver := headMax
	headOver.Payload = payload[:4056]
	_, err = encodeFrame(opCompensationDelivery, headOver)
	assertCodecError(t, err, errBadFrameLength, codeProtocolError)

	// Compensation delivery continuation: seq_id width affects capacity.
	seqArgs := wireCompensationDelivery{
		SessionID: u,
		Meta:      wireDeliveryContinuation{SeqID: 16383},
		Final:     false,
	}
	if got := payloadMax(opCompensationDelivery, seqArgs); got != 4071 {
		t.Fatalf("continuation payloadMax = %d, want 4071", got)
	}
	seqZeroWidth := wireCompensationDelivery{
		SessionID: u,
		Meta:      wireDeliveryContinuation{SeqID: 0},
		Final:     false,
	}
	if got := payloadMax(opCompensationDelivery, seqZeroWidth); got != 4072 {
		t.Fatalf("continuation(0 seq) payloadMax = %d, want 4072", got)
	}
	seqMax := wireCompensationDelivery{
		SessionID: u,
		Meta:      wireDeliveryContinuation{SeqID: 16383},
		Final:     true,
		Payload:   payload[:4071],
	}
	if n, err := frameLength(opCompensationDelivery, seqMax); err != nil || n != frameCap {
		t.Fatalf("continuation frameLength = %d, %v, want %d", n, err, frameCap)
	}
	frame, err = encodeFrame(opCompensationDelivery, seqMax)
	if err != nil {
		t.Fatalf("encode max continuation: %v", err)
	}
	if len(frame) != frameCap {
		t.Fatalf("max continuation frame length = %d, want %d", len(frame), frameCap)
	}
	decoded, err = decodeFrame(frame)
	if err != nil {
		t.Fatalf("decode max continuation: %v", err)
	}
	gotCont := decoded.Args.(wireCompensationDelivery)
	if len(gotCont.Payload) != 4071 || !gotCont.Final || gotCont.Meta != (wireDeliveryContinuation{SeqID: 16383}) {
		t.Fatalf("decoded max continuation = meta %+v final %v payload %d", gotCont.Meta, gotCont.Final, len(gotCont.Payload))
	}
	seqOver := seqMax
	seqOver.Payload = payload[:4072]
	_, err = encodeFrame(opCompensationDelivery, seqOver)
	assertCodecError(t, err, errBadFrameLength, codeProtocolError)

	// Ops without payload have zero payload capacity.
	for _, tc := range []struct {
		op   wireOp
		args wireArgs
	}{
		{opPing, wireEmpty{}},
		{opPing, wireEmpty{}},
		{opBusy, wireBusy{}},
		{opPulse, wirePulse{SessionID: u}},
		{opCommitAppend, wireCommitSession{SessionID: u}},
	} {
		if got := payloadMax(tc.op, tc.args); got != 0 {
			t.Fatalf("payloadMax(0x%02x) = %d, want 0", tc.op, got)
		}
	}
	if got := payloadMax(opPing, wireEmpty{}); got != 0 {
		t.Fatalf("payloadMax(ping) = %d, want 0", got)
	}
}

func TestWrongArgsAndCodecErrorMapping(t *testing.T) {
	u := testU128(1, 2)
	_, err := encodeFrame(opAppend, wireEmpty{})
	assertCodecError(t, err, errInvalidClass, 0)

	_, err = encodeFrame(opPing, wireAppend{SessionID: u})
	assertCodecError(t, err, errInvalidClass, 0)

	_, err = encodeFrame(opCreate, wireHandshake{})
	assertCodecError(t, err, errInvalidClass, 0)

	_, err = encodeFrame(opCommitAppend, wireCommitCreate{CorrelationID: 1})
	assertCodecError(t, err, errInvalidClass, 0)

	_, err = encodeBody(make([]byte, 4), opPulse, wirePulse{SessionID: u})
	assertCodecError(t, err, errBufferTooSmall, 0)

	_, err = encodeFrameTo(make([]byte, 2), opPing, wireEmpty{})
	assertCodecError(t, err, errBufferTooSmall, 0)

	// Bad frame length maps to the protocol_error wire code.
	_, err = encodeFrame(opCreate, wireCreate{
		Compensator: strings.Repeat("n", maxName),
		Payload:     bytes.Repeat([]byte{'p'}, 3827),
	})
	assertCodecError(t, err, errBadFrameLength, codeProtocolError)

	// Local encoder misuse is a CodecError with no wire code.
	_, err = encodeFrame(wireOp(0x40), wireEmpty{})
	assertCodecError(t, err, errUnknownOp, codeProtocolError)
}

func TestMalformedDecodeInputs(t *testing.T) {
	u := testU128(1, 2)
	uBytes := u[:]

	badBoolFrame, err := encodeFrame(opCompensationDelivery, wireCompensationDelivery{
		SessionID: u,
		Meta:      wireDeliveryHead{OriginalID: u, Repeats: 0},
		Final:     true,
	})
	if err != nil {
		t.Fatalf("encode delivery: %v", err)
	}
	badBoolBody := append([]byte{}, badBoolFrame[framePrefix:]...)
	// op(1) + session(16) + tag(1) + original_id(16) + repeats varint(1)
	finalPos := 1 + 16 + 1 + 16 + 1
	if badBoolBody[finalPos] != 1 {
		t.Fatalf("expected final flag at %d, got %d", finalPos, badBoolBody[finalPos])
	}
	badBoolBody[finalPos] = 2
	goodBoolBody := append([]byte{}, badBoolBody...)
	goodBoolBody[finalPos] = 0

	appendSessionBytes := func(extra ...byte) []byte {
		body := make([]byte, 0, 1+16+len(extra))
		body = append(body, byte(opCommitAppend))
		body = append(body, uBytes...)
		body = append(body, extra...)
		return body
	}

	commitCreateSuccessTrailing := make([]byte, 0, 1+8+1+16+1)
	commitCreateSuccessTrailing = append(commitCreateSuccessTrailing, byte(opCommitCreate))
	commitCreateSuccessTrailing = append(commitCreateSuccessTrailing, make([]byte, 8)...)
	commitCreateSuccessTrailing = append(commitCreateSuccessTrailing, 0x00)
	commitCreateSuccessTrailing = append(commitCreateSuccessTrailing, uBytes...)
	commitCreateSuccessTrailing = append(commitCreateSuccessTrailing, 0x00)

	makeDescBody := func(op byte, prefix []byte, descLen int) []byte {
		body := make([]byte, 0, len(prefix)+2+descLen)
		body = append(body, op)
		body = append(body, prefix...)
		var code [2]byte
		binary.LittleEndian.PutUint16(code[:], codeInternal)
		body = append(body, code[:]...)
		for i := 0; i < descLen; i++ {
			body = append(body, 'd')
		}
		return body
	}

	handshakeOverlongVarint := []byte{byte(opHandshake), 0x01, 0x00}
	handshakeOverlongVarint = append(handshakeOverlongVarint, bytes.Repeat([]byte{0x80}, 10)...)
	handshakeOverlongVarint = append(handshakeOverlongVarint, 0x01)

	handshakeOverflowVarint := []byte{byte(opHandshake), 0x01, 0x00}
	handshakeOverflowVarint = append(handshakeOverflowVarint, bytes.Repeat([]byte{0xff}, 9)...)
	handshakeOverflowVarint = append(handshakeOverflowVarint, 0x02)

	cases := []struct {
		name   string
		data   []byte
		target error
	}{
		{"empty body", nil, errBadFrameLength},
		{"one-byte handshake", []byte{byte(opHandshake)}, errBadFrameLength},
		{"one-byte create", []byte{byte(opCreate)}, errBadFrameLength},
		{"one-byte unknown", []byte{0x40}, errBadFrameLength},
		{"unknown op with arg", []byte{0x40, 0x00}, errUnknownOp},
		{"unassigned control op", []byte{0x08, 0x00}, errUnknownOp},
		{"unassigned session op", []byte{0x16, 0x00}, errUnknownOp},
		{"unassigned commit op", []byte{0x26, 0x00}, errUnknownOp},
		{"unassigned compensation op", []byte{0x32, 0x00}, errUnknownOp},
		{"truncated append session id", []byte{byte(opAppend), 0x00}, errTruncatedInput},
		{"truncated create correlation", []byte{byte(opCreate), 0x00, 0x00}, errTruncatedInput},
		{"truncated pulse", []byte{byte(opPulse), 0x01}, errTruncatedInput},
		{"truncated handshake", []byte{byte(opHandshake), 0x01, 0x00}, errTruncatedInput},
		{"truncated handshake excluded", []byte{byte(opHandshake), 0x01, 0x00, 0x02}, errTruncatedInput},
		{"overlong handshake varint", handshakeOverlongVarint, errCorruptInput},
		{"overflow handshake varint", handshakeOverflowVarint, errCorruptInput},
		{"bad handshake_result status", []byte{byte(opHandshakeResult), 0x02}, errInvalidTag},
		{"bad reverse status", []byte{byte(opHandshakeReverseResult), 0x02}, errInvalidTag},
		{"handshake_result missing error", []byte{byte(opHandshakeResult), 0x01}, errTruncatedInput},
		{"reverse_result missing error", []byte{byte(opHandshakeReverseResult), 0x01}, errTruncatedInput},
		{"commit_create bad status", []byte{
			byte(opCommitCreate),
			0, 0, 0, 0, 0, 0, 0, 0, // correlation id
			0x02,
		}, errInvalidTag},
		{"commit_create missing error", []byte{
			byte(opCommitCreate),
			0, 0, 0, 0, 0, 0, 0, 0,
			0x01,
		}, errTruncatedInput},
		{"commit_create success trailing", commitCreateSuccessTrailing, errTrailingBytes},
		{"busy bad force", []byte{
			byte(opBusy),
			0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
			0x04,
		}, errInvalidTag},
		{"delivery bad tag", append(append([]byte{byte(opCompensationDelivery)}, uBytes...), 0x02),
			errInvalidTag},
		{"delivery bad bool", badBoolBody, errInvalidBool},
		{"commit_append one-byte tail", appendSessionBytes(0x01), errTruncatedInput},
		{"pulse trailing", append(append([]byte{byte(opPulse)}, uBytes...), 0x00), errTrailingBytes},
		{"ping trailing", []byte{byte(opPing), 0x00}, errTrailingBytes},
		{"append payload trailing", append(append(append([]byte{byte(opAppend)}, uBytes...), 0x01, 'x'), 0x00), errTrailingBytes},
		{"commit_close description too long",
			makeDescBody(byte(opCommitClose), uBytes, maxDesc+1), errInvalidDescription},
		{"handshake_result description too long",
			makeDescBody(byte(opHandshakeResult), []byte{0x01}, maxDesc+1), errInvalidDescription},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := decodeBody(tc.data)
			assertCodecError(t, err, tc.target, codeProtocolError)
		})
	}

	if _, err := decodeBody(make([]byte, maxFrameBody+1)); !errors.Is(err, errBadFrameLength) {
		t.Fatalf("oversized body error = %v", err)
	}

	// Bad bool from a real encoded frame and its decoded-good counterpart.
	if _, err := decodeBody(badBoolBody); !errors.Is(err, errInvalidBool) {
		t.Fatalf("bad bool error = %v", err)
	}
	decoded, err := decodeBody(goodBoolBody)
	if err != nil {
		t.Fatalf("decode good bool: %v", err)
	}
	if decoded.Args.(wireCompensationDelivery).Final {
		t.Fatal("false final flag decoded as true")
	}
}
