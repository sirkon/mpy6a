package mpy6a

import (
	"bytes"
	"testing"
)

func FuzzDecodeFrame(f *testing.F) {
	u := testU128(0x1112131415161718, 0x0102030405060708)
	seeds := []struct {
		op   wireOp
		args wireArgs
	}{
		{opPing, wireEmpty{}},
		{opCommitPing, wireEmpty{}},
		{opCloseConn, wireEmpty{}},
		{opHandshake, wireHandshake{
			Version:              protocolVersion,
			Excluded:             []uint16{0, 1, 65535},
			Compensator:          "svc",
			ClientPingTimeoutS:   4,
			ClientPulseRefreshMs: 1800,
		}},
		{opHandshakeResult, wireHandshakeResult{
			IndexID: 1, NumIndexes: 3, ShardPingTimeoutS: 10, ShardPulseTimeoutMs: 4000,
		}},
		{opHandshakeResult, wireHandshakeResult{
			Err: &wireCommitError{Code: codeNoIndexAvailable, Description: "no_index_available"},
		}},
		{opHandshakeReverse, wireHandshakeReverse{
			Version: protocolVersion, Compensator: "svc", IndexID: 1, NumIndexes: 3,
			ShardPingTimeoutS: 10, ShardPulseTimeoutMs: 4000,
		}},
		{opHandshakeReverseResult, wireHandshakeReverseResult{
			Compensator: "svc", ClientPingTimeoutS: 4, ClientPulseRefreshMs: 1800,
		}},
		{opBusy, wireBusy{CPU: 0.5, IO: 0.25, Mem: 0.75, Force: 2}},
		{opCreate, wireCreate{CorrelationID: 7, Compensator: "svc", Payload: []byte("abc")}},
		{opAppend, wireAppend{SessionID: u, Payload: []byte("abc")}},
		{opOverwrite, wireOverwrite{SessionID: u, Payload: []byte("abc")}},
		{opCommitCreate, wireCommitCreate{CorrelationID: 7, SessionID: u}},
		{opCommitCreate, wireCommitCreate{
			CorrelationID: 7,
			Err:           &wireCommitError{Code: codeUnknownCompensator, Description: "no name"},
		}},
		{opCommitAppend, wireCommitSession{SessionID: u}},
		{opCommitClose, wireCommitSession{
			SessionID: u,
			Err:       &wireCommitError{Code: codeSessionTooLarge, Description: "too large"},
		}},
		{opCompensationDelivery, wireCompensationDelivery{
			SessionID: u,
			Meta:      wireDeliveryHead{OriginalID: u, Repeats: 2},
			Final:     true,
			Payload:   []byte("abc"),
		}},
		{opCompensationDelivery, wireCompensationDelivery{
			SessionID: u,
			Meta:      wireDeliveryContinuation{SeqID: 9},
			Final:     false,
			Payload:   []byte("def"),
		}},
		{opCommitCompensationAck, wireCommitCompensationDelivery{SessionID: u, SeqID: 2}},
	}
	for _, seed := range seeds {
		frame, err := encodeFrame(seed.op, seed.args)
		if err == nil {
			f.Add(frame)
		}
	}
	f.Add([]byte{})
	f.Add([]byte{0x00})
	f.Add([]byte{0x00, 0x00})
	f.Add([]byte{0x01, 0x00, 0x04})
	f.Add([]byte{0x01, 0x00, 0x10})
	f.Add([]byte{0xFE, 0x0F})
	f.Add([]byte{0xFF, 0x0F, 0x04})
	f.Add(bytes.Repeat([]byte{0x80}, 11))
	f.Add(bytes.Repeat([]byte{0xff}, 32))

	f.Fuzz(func(t *testing.T, data []byte) {
		if len(data) > 8192 {
			data = data[:8192]
		}
		// None of these may panic on arbitrary input.
		_, _ = decodeFrame(data)
		_, _ = decodeBody(data)
		r := bytes.NewReader(data)
		if body, err := readFrame(r); err == nil {
			_, _ = decodeBody(body)
		}
		if decoded, err := decodeFrame(data); err == nil {
			// A frame the decoder accepts must be encodable again.
			if _, err := encodeFrame(decoded.Op, decoded.Args); err != nil {
				t.Fatalf("re-encode of decoded frame failed: %v", err)
			}
		}
	})
}

func FuzzDecodeUvarint(f *testing.F) {
	f.Add([]byte{})
	f.Add([]byte{0x00})
	f.Add([]byte{0x7f})
	f.Add([]byte{0x80, 0x01})
	f.Add(bytes.Repeat([]byte{0xff}, 9))
	f.Add(bytes.Repeat([]byte{0x80}, 11))
	f.Add(append(bytes.Repeat([]byte{0xff}, 9), 0x01))

	f.Fuzz(func(t *testing.T, data []byte) {
		if len(data) > 64 {
			data = data[:64]
		}
		value, width, err := decodeUvarint(data)
		if err != nil {
			if width != 0 {
				t.Fatalf("error width = %d, want 0", width)
			}
			return
		}
		if width < 1 || width > 10 || width > len(data) {
			t.Fatalf("decoded width = %d for %d bytes", width, len(data))
		}
		var buf [10]byte
		n := encodeUvarint(buf[:], value)
		if n != uvarintLen(value) {
			t.Fatalf("encode width = %d, want %d", n, uvarintLen(value))
		}
		got, gotWidth, err := decodeUvarint(buf[:n])
		if err != nil || got != value || gotWidth != n {
			t.Fatalf("roundtrip = %x, %d, %v", got, gotWidth, err)
		}
	})
}
