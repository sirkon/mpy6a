package wiretest

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"reflect"
	"strings"
	"testing"
)

func testID(seed byte) ID {
	var id ID
	for i := range id {
		id[i] = seed + byte(i)
	}
	return id
}

func rawTestFrame(body []byte) []byte {
	out := make([]byte, FramePrefix+len(body))
	binary.LittleEndian.PutUint16(out[:FramePrefix], uint16(len(body)))
	copy(out[FramePrefix:], body)
	return out
}

func TestOpAndErrorCodeTables(t *testing.T) {
	wantOps := []struct {
		op   Op
		code uint8
		name string
	}{
		{OpHandshake, 0x00, "handshake"},
		{OpHandshakeResult, 0x01, "handshake_result"},
		{OpHandshakeReverse, 0x02, "handshake_reverse"},
		{OpHandshakeReverseResult, 0x03, "handshake_reverse_result"},
		{OpPing, 0x04, "ping"},
		{OpCommitPing, 0x05, "commit_ping"},
		{OpBusy, 0x06, "busy"},
		{OpCloseConn, 0x07, "close_conn"},
		{OpCreate, 0x10, "create"},
		{OpAppend, 0x11, "append"},
		{OpOverwrite, 0x12, "overwrite"},
		{OpCloseSession, 0x13, "close_session"},
		{OpRepeat, 0x14, "repeat"},
		{OpPulse, 0x15, "pulse"},
		{OpCommitCreate, 0x20, "commit_create"},
		{OpCommitAppend, 0x21, "commit_append"},
		{OpCommitOverwrite, 0x22, "commit_overwrite"},
		{OpCommitClose, 0x23, "commit_close"},
		{OpCommitRepeat, 0x24, "commit_repeat"},
		{OpCommitPulse, 0x25, "commit_pulse"},
		{OpCompensationDelivery, 0x30, "compensation_delivery"},
		{OpCommitCompensation, 0x31, "commit_compensation_delivery"},
	}
	if len(AllOps) != len(wantOps) {
		t.Fatalf("AllOps length = %d, want %d", len(AllOps), len(wantOps))
	}
	for i, want := range wantOps {
		if AllOps[i] != want.op {
			t.Fatalf("AllOps[%d] = %s, want %s", i, AllOps[i], want.op)
		}
		if uint8(want.op) != want.code {
			t.Fatalf("%s code = 0x%02x, want 0x%02x", want.name, uint8(want.op), want.code)
		}
		if got := want.op.String(); got != want.name {
			t.Fatalf("Op(0x%02x).String() = %q, want %q", want.code, got, want.name)
		}
		if !want.op.known() {
			t.Fatalf("%s not known", want.name)
		}
	}
	if got := Op(0x40).String(); got == "" {
		t.Fatal("unknown Op String is empty")
	}
	if got := Op(0x40); got.known() {
		t.Fatal("Op(0x40) reported known")
	}

	wantCodes := []struct {
		code ErrorCode
		val  uint16
		name string
	}{
		{CodeInternal, 0x0001, "internal"},
		{CodeProtocolError, 0x0002, "protocol_error"},
		{CodeFrameTooLarge, 0x0003, "frame_too_large"},
		{CodeBadArgument, 0x0004, "bad_argument"},
		{CodeVersionMismatch, 0x0005, "version_mismatch"},
		{CodeBadGreet, 0x0006, "bad_greet"},
		{CodeUnsupportedComp, 0x0007, "unsupported_compensator"},
		{CodeNoIndexAvailable, 0x0008, "no_index_available"},
		{CodePingTimeoutMismatch, 0x0009, "ping_timeout_mismatch"},
		{CodePulseTimeoutMismatch, 0x000A, "pulse_timeout_mismatch"},
		{CodeNotAccepting, 0x000B, "not_accepting"},
		{CodeBackpressured, 0x000C, "backpressured"},
		{CodeConsensusRefused, 0x000D, "consensus_refused"},
		{CodeUnknownCompensator, 0x000E, "unknown_compensator"},
		{CodeUnknownSession, 0x000F, "unknown_session"},
		{CodeForeignIndex, 0x0010, "foreign_index"},
		{CodeSessionTooLarge, 0x0011, "session_too_large"},
	}
	for _, want := range wantCodes {
		if uint16(want.code) != want.val {
			t.Fatalf("%s value = 0x%04x, want 0x%04x", want.name, uint16(want.code), want.val)
		}
		if got := want.code.Name(); got != want.name {
			t.Fatalf("ErrorCode(0x%04x).Name() = %q, want %q", want.val, got, want.name)
		}
	}
	if got := ErrorCode(0x9999).Name(); got != "0x9999" {
		t.Fatalf("unknown error code name = %q", got)
	}
}

func TestFrameRoundTripAllOps(t *testing.T) {
	id := testID(0x10)
	orig := testID(0x80)
	commitErr := &CommitError{Code: CodeBackpressured, Description: "session busy"}
	frames := []Frame{
		{Op: OpHandshake, Args: Handshake{
			Version:              1,
			Excluded:             []uint16{0, 2, 65535},
			Compensator:          "comp-A",
			ClientPingTimeoutS:   1,
			ClientPulseRefreshMs: 250,
		}},
		{Op: OpHandshakeResult, Args: HandshakeResult{
			IndexID: 2, NumIndexes: 4, ShardPingTimeoutS: 3, ShardPulseTimeoutMs: 2000,
		}},
		{Op: OpHandshakeResult, Args: HandshakeResult{Err: commitErr}},
		{Op: OpHandshakeReverse, Args: HandshakeReverse{
			Version: 1, Compensator: "comp-A", IndexID: 1, NumIndexes: 3,
			ShardPingTimeoutS: 3, ShardPulseTimeoutMs: 2000,
		}},
		{Op: OpHandshakeReverseResult, Args: HandshakeReverseResult{
			Compensator: "comp-A", ClientPingTimeoutS: 1, ClientPulseRefreshMs: 250,
		}},
		{Op: OpHandshakeReverseResult, Args: HandshakeReverseResult{Err: commitErr}},
		{Op: OpPing, Args: Empty{}},
		{Op: OpCommitPing, Args: Empty{}},
		{Op: OpCloseConn, Args: Empty{}},
		{Op: OpBusy, Args: Busy{CPU: 0.25, IO: 0.5, Mem: 0.75, Force: 3}},
		{Op: OpCreate, Args: Create{
			CorrelationID: 99, Compensator: "comp-A", Payload: []byte("create"),
		}},
		{Op: OpAppend, Args: Append{SessionID: id, Payload: []byte("append")}},
		{Op: OpOverwrite, Args: Overwrite{SessionID: id, Payload: []byte{}}},
		{Op: OpCloseSession, Args: CloseSession{SessionID: id}},
		{Op: OpRepeat, Args: Repeat{SessionID: id, TimeoutSecs: 300}},
		{Op: OpPulse, Args: Pulse{SessionID: id}},
		{Op: OpCommitCreate, Args: CommitCreate{CorrelationID: 99, SessionID: id}},
		{Op: OpCommitCreate, Args: CommitCreate{CorrelationID: 99, Err: commitErr}},
		{Op: OpCommitAppend, Args: CommitSession{SessionID: id}},
		{Op: OpCommitOverwrite, Args: CommitSession{SessionID: id, Err: commitErr}},
		{Op: OpCommitClose, Args: CommitSession{SessionID: id}},
		{Op: OpCommitRepeat, Args: CommitSession{SessionID: id, Err: commitErr}},
		{Op: OpCommitPulse, Args: CommitSession{SessionID: id}},
		{Op: OpCompensationDelivery, Args: CompensationDelivery{
			SessionID: id, MetaTag: 0, OriginalID: orig, Repeats: 300, Final: false, Payload: []byte{},
		}},
		{Op: OpCompensationDelivery, Args: CompensationDelivery{
			SessionID: id, MetaTag: 0, OriginalID: orig, Repeats: 0, Final: true, Payload: []byte("all"),
		}},
		{Op: OpCompensationDelivery, Args: CompensationDelivery{
			SessionID: id, MetaTag: 1, SeqID: 300, Final: true, Payload: []byte("tail"),
		}},
		{Op: OpCommitCompensation, Args: CommitCompensationDelivery{SessionID: id, SeqID: 2}},
		{Op: OpCommitCompensation, Args: CommitCompensationDelivery{
			SessionID: id, SeqID: 0, Err: commitErr,
		}},
	}

	seen := make(map[Op]bool)
	for _, frame := range frames {
		seen[frame.Op] = true
		encoded, err := EncodeFrame(frame)
		if err != nil {
			t.Fatalf("EncodeFrame(%s): %v", frame.Op, err)
		}
		if got := int(binary.LittleEndian.Uint16(encoded[:FramePrefix])); got != len(encoded)-FramePrefix {
			t.Fatalf("%s prefix length = %d, want %d", frame.Op, got, len(encoded)-FramePrefix)
		}
		body, err := EncodeBody(frame)
		if err != nil {
			t.Fatalf("EncodeBody(%s): %v", frame.Op, err)
		}
		if !bytes.Equal(body, encoded[FramePrefix:]) {
			t.Fatalf("%s EncodeBody differs from EncodeFrame body", frame.Op)
		}
		decoded, err := DecodeFrame(encoded)
		if err != nil {
			t.Fatalf("DecodeFrame(%s): %v", frame.Op, err)
		}
		if decoded.Op != frame.Op {
			t.Fatalf("decoded op = %s, want %s", decoded.Op, frame.Op)
		}
		if !reflect.DeepEqual(decoded.Args, frame.Args) {
			t.Fatalf("%s decoded args = %#v, want %#v", frame.Op, decoded.Args, frame.Args)
		}
		bodyDecoded, err := DecodeBody(body)
		if err != nil {
			t.Fatalf("DecodeBody(%s): %v", frame.Op, err)
		}
		if bodyDecoded.Op != frame.Op || !reflect.DeepEqual(bodyDecoded.Args, frame.Args) {
			t.Fatalf("%s DecodeBody = %#v", frame.Op, bodyDecoded)
		}
	}
	for _, op := range AllOps {
		if !seen[op] {
			t.Fatalf("round trip did not cover %s", op)
		}
	}
}

func TestCapturedFramesDecode(t *testing.T) {
	// handshake_result success: status 0, index 2, indexes 1, ping 3, pulse 2000.
	hs := rawTestFrame([]byte{0x01, 0x00, 0x02, 0x00, 0x01, 0x00, 0x03, 0xD0, 0x0F})
	frame, err := DecodeFrame(hs)
	if err != nil {
		t.Fatalf("decode handshake_result: %v", err)
	}
	if frame.Op != OpHandshakeResult {
		t.Fatalf("op = %s", frame.Op)
	}
	result := frame.Args.(HandshakeResult)
	if result.IndexID != 2 || result.NumIndexes != 1 ||
		result.ShardPingTimeoutS != 3 || result.ShardPulseTimeoutMs != 2000 || result.Err != nil {
		t.Fatalf("handshake_result = %+v", result)
	}

	// handshake_result refusal with tail description.
	refusalBody := []byte{0x01, 0x01, 0x08, 0x00}
	refusalBody = append(refusalBody, []byte("no_index_available")...)
	frame, err = DecodeFrame(rawTestFrame(refusalBody))
	if err != nil {
		t.Fatalf("decode handshake refusal: %v", err)
	}
	refusal := frame.Args.(HandshakeResult)
	if refusal.Err == nil || refusal.Err.Code != CodeNoIndexAvailable ||
		refusal.Err.Description != "no_index_available" {
		t.Fatalf("handshake refusal = %+v", refusal)
	}

	// commit_append with optional error tail.
	var sid ID
	sid[0] = 0xAA
	commitBody := append([]byte{0x21}, sid[:]...)
	commitBody = append(commitBody, 0x0C, 0x00)
	commitBody = append(commitBody, []byte("backpressured")...)
	frame, err = DecodeFrame(rawTestFrame(commitBody))
	if err != nil {
		t.Fatalf("decode commit_append refusal: %v", err)
	}
	commit := frame.Args.(CommitSession)
	if commit.SessionID != sid || commit.Err == nil ||
		commit.Err.Code != CodeBackpressured || commit.Err.Description != "backpressured" {
		t.Fatalf("commit_append refusal = %+v", commit)
	}

	// compensation_delivery head: session aa.., tag 0, original bb..,
	// repeats 128 encoded as 0x80 0x01, final true, payload "hi".
	var orig ID
	orig[0] = 0xBB
	headBody := []byte{byte(OpCompensationDelivery)}
	headBody = append(headBody, sid[:]...)
	headBody = append(headBody, 0x00)
	headBody = append(headBody, orig[:]...)
	headBody = append(headBody, 0x80, 0x01, 0x01, 0x02, 'h', 'i')
	frame, err = DecodeFrame(rawTestFrame(headBody))
	if err != nil {
		t.Fatalf("decode delivery head: %v", err)
	}
	head := frame.Args.(CompensationDelivery)
	if head.SessionID != sid || head.MetaTag != 0 || head.OriginalID != orig ||
		head.Repeats != 128 || head.SeqID != 0 || !head.Final ||
		!bytes.Equal(head.Payload, []byte("hi")) {
		t.Fatalf("delivery head = %+v", head)
	}

	// compensation_delivery continuation: seq_id 300 = 0xAC 0x02, final false,
	// empty payload.
	contBody := []byte{byte(OpCompensationDelivery)}
	contBody = append(contBody, sid[:]...)
	contBody = append(contBody, 0x01, 0xAC, 0x02, 0x00, 0x00)
	frame, err = DecodeFrame(rawTestFrame(contBody))
	if err != nil {
		t.Fatalf("decode delivery continuation: %v", err)
	}
	cont := frame.Args.(CompensationDelivery)
	if cont.SessionID != sid || cont.MetaTag != 1 || cont.SeqID != 300 ||
		cont.Final || len(cont.Payload) != 0 {
		t.Fatalf("delivery continuation = %+v", cont)
	}
}

func TestFrameMalformedAndLimits(t *testing.T) {
	id := testID(1)
	sid := append([]byte{byte(OpRepeat)}, id[:]...)

	t.Run("decode errors", func(t *testing.T) {
		cases := []struct {
			name  string
			frame []byte
			want  error
		}{
			{"empty", nil, ErrTruncated},
			{"one prefix byte", []byte{0x01}, ErrTruncated},
			{"zero length", []byte{0x00, 0x00, 0x04}, ErrBadFrameLength},
			{"length 4095", []byte{0xFF, 0x0F, 0x04}, ErrBadFrameLength},
			{"truncated body", []byte{0x05, 0x00, 0x04}, ErrTruncated},
			{"trailing bytes", []byte{0x01, 0x00, 0x04, 0x00}, ErrTrailingBytes},
			{"one-byte create", []byte{0x01, 0x00, 0x10}, ErrBadFrameLength},
			{"one-byte unknown", []byte{0x01, 0x00, 0x40}, ErrBadFrameLength},
			{"multi-byte unknown outside class", []byte{0x02, 0x00, 0x40, 0x00}, ErrUnknownOp},
			{"multi-byte unassigned inside class", []byte{0x02, 0x00, 0x08, 0x00}, ErrUnknownOp},
		}
		for _, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				_, err := DecodeFrame(tc.frame)
				if !errors.Is(err, tc.want) {
					t.Fatalf("DecodeFrame error = %v, want %v", err, tc.want)
				}
			})
		}
	})

	t.Run("body errors", func(t *testing.T) {
		if _, err := DecodeBody(nil); !errors.Is(err, ErrBadFrameLength) {
			t.Fatalf("empty body error = %v", err)
		}
		if _, err := DecodeBody([]byte{0x04, 0x00}); !errors.Is(err, ErrTrailingBytes) {
			t.Fatalf("ping trailing body error = %v", err)
		}
		if _, err := DecodeBody([]byte{0x01, 0x02}); !errors.Is(err, ErrInvalidTag) {
			t.Fatalf("bad handshake_result status error = %v", err)
		}
		if _, err := DecodeBody([]byte{0x01, 0x01}); !errors.Is(err, ErrTruncated) {
			t.Fatalf("missing required commit_error error = %v", err)
		}

		// Optional commit_error remainder of exactly one byte is truncated.
		badCommit := append([]byte{0x21}, id[:]...)
		badCommit = append(badCommit, 0x00)
		if _, err := DecodeBody(badCommit); !errors.Is(err, ErrTruncated) {
			t.Fatalf("one-byte optional error error = %v", err)
		}

		// Bad delivery meta_tag.
		badTag := append([]byte{byte(OpCompensationDelivery)}, id[:]...)
		badTag = append(badTag, 0x02)
		if _, err := DecodeBody(badTag); !errors.Is(err, ErrInvalidTag) {
			t.Fatalf("bad delivery tag error = %v", err)
		}

		// Bad bool in delivery final flag.
		badBool := append([]byte{byte(OpCompensationDelivery)}, id[:]...)
		badBool = append(badBool, 0x00)
		badBool = append(badBool, id[:]...)
		badBool = append(badBool, 0x00, 0x02, 0x00)
		if _, err := DecodeBody(badBool); !errors.Is(err, ErrInvalidBool) {
			t.Fatalf("bad delivery final bool error = %v", err)
		}

		// Bad busy force.
		busyBody := []byte{byte(OpBusy)}
		busyBody = append(busyBody, make([]byte, 12)...)
		busyBody = append(busyBody, 0x04)
		if _, err := DecodeBody(busyBody); !errors.Is(err, ErrInvalidTag) {
			t.Fatalf("bad busy force error = %v", err)
		}

		// Truncated and overlong/overflow varints in repeat timeout.
		truncatedVarint := append([]byte{byte(OpRepeat)}, id[:]...)
		truncatedVarint = append(truncatedVarint, 0x80)
		if _, err := DecodeBody(truncatedVarint); !errors.Is(err, ErrTruncated) {
			t.Fatalf("truncated varint error = %v", err)
		}
		overlongVarint := append([]byte{byte(OpRepeat)}, id[:]...)
		overlongVarint = append(overlongVarint, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80)
		if _, err := DecodeBody(overlongVarint); !errors.Is(err, ErrInvalidVarint) {
			t.Fatalf("overlong varint error = %v", err)
		}
		overflowVarint := append([]byte{byte(OpRepeat)}, id[:]...)
		overflowVarint = append(overflowVarint, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02)
		if _, err := DecodeBody(overflowVarint); !errors.Is(err, ErrInvalidVarint) {
			t.Fatalf("overflow varint error = %v", err)
		}

		// Description longer than 256 bytes is refused on decode.
		longDesc := []byte{byte(OpHandshakeResult), 0x01, 0x02, 0x00}
		longDesc = append(longDesc, []byte(strings.Repeat("x", MaxDescription+1))...)
		if _, err := DecodeBody(longDesc); !errors.Is(err, ErrInvalidDescription) {
			t.Fatalf("long description error = %v", err)
		}
	})

	t.Run("encode errors", func(t *testing.T) {
		if _, err := EncodeFrame(Frame{Op: Op(0x40), Args: Empty{}}); !errors.Is(err, ErrUnknownOp) {
			t.Fatalf("unknown op encode error = %v", err)
		}
		if _, err := EncodeFrame(Frame{Op: OpPing, Args: Append{}}); !errors.Is(err, ErrInvalidArgs) {
			t.Fatalf("wrong args encode error = %v", err)
		}
		if _, err := EncodeFrame(Frame{Op: OpBusy, Args: Busy{Force: 4}}); !errors.Is(err, ErrInvalidTag) {
			t.Fatalf("bad busy force encode error = %v", err)
		}
		if _, err := EncodeFrame(Frame{
			Op: OpHandshakeResult,
			Args: HandshakeResult{Err: &CommitError{
				Code: CodeInternal, Description: strings.Repeat("x", MaxDescription+1),
			}},
		}); !errors.Is(err, ErrInvalidDescription) {
			t.Fatalf("long description encode error = %v", err)
		}
		if _, err := EncodeFrame(Frame{
			Op:   OpAppend,
			Args: Append{SessionID: id, Payload: make([]byte, MaxFrameBody)},
		}); !errors.Is(err, ErrFrameTooLarge) {
			t.Fatalf("oversized frame encode error = %v", err)
		}
		if _, err := EncodeFrame(Frame{
			Op:   OpCompensationDelivery,
			Args: CompensationDelivery{SessionID: id, MetaTag: 2},
		}); !errors.Is(err, ErrInvalidTag) {
			t.Fatalf("bad delivery tag encode error = %v", err)
		}
	})

	_ = sid
}

func TestReadFrameStreamReassemblyAndCoalescing(t *testing.T) {
	id := testID(0x30)
	first := Frame{Op: OpAppend, Args: Append{SessionID: id, Payload: []byte("first")}}
	second := Frame{Op: OpCompensationDelivery, Args: HeadDelivery(id, testID(0x60), 2, true, []byte("second"))}

	var stream bytes.Buffer
	if err := WriteFrame(&stream, first); err != nil {
		t.Fatalf("WriteFrame first: %v", err)
	}
	if err := WriteFrame(&stream, second); err != nil {
		t.Fatalf("WriteFrame second: %v", err)
	}
	data := stream.Bytes()

	reader := bytes.NewReader(data)
	got1, err := ReadFrame(reader)
	if err != nil {
		t.Fatalf("ReadFrame first: %v", err)
	}
	if got1.Op != first.Op || !reflect.DeepEqual(got1.Args, first.Args) {
		t.Fatalf("first frame = %#v", got1)
	}
	got2, err := ReadFrame(reader)
	if err != nil {
		t.Fatalf("ReadFrame second: %v", err)
	}
	if got2.Op != second.Op || !reflect.DeepEqual(got2.Args, second.Args) {
		t.Fatalf("second frame = %#v", got2)
	}
	if reader.Len() != 0 {
		t.Fatalf("reader remaining = %d", reader.Len())
	}
	if _, err := ReadFrame(reader); !errors.Is(err, io.EOF) {
		t.Fatalf("ReadFrame at EOF error = %v", err)
	}

	// Truncated stream after the length prefix returns io.ErrUnexpectedEOF.
	firstBytes, err := EncodeFrame(first)
	if err != nil {
		t.Fatalf("EncodeFrame: %v", err)
	}
	if _, err := ReadFrame(bytes.NewReader(firstBytes[:len(firstBytes)-1])); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("truncated ReadFrame error = %v", err)
	}

	// Stream-level invalid prefix length is reported before reading a body.
	if _, err := ReadFrame(bytes.NewReader([]byte{0x00, 0x00})); !errors.Is(err, ErrBadFrameLength) {
		t.Fatalf("zero length ReadFrame error = %v", err)
	}
}
