package wiretest

import (
	"bytes"
	"errors"
	"testing"
)

func TestStoredChunksRoundTrip(t *testing.T) {
	chunks := [][]byte{
		[]byte("abc"),
		[]byte{},
		[]byte("hello"),
		bytes.Repeat([]byte{0x00, 0x7f, 0x80, 0xff}, 100),
	}
	stored := EncodeStoredChunks(chunks...)
	got, err := DecodeStoredChunks(stored)
	if err != nil {
		t.Fatalf("DecodeStoredChunks: %v", err)
	}
	if len(got) != len(chunks) {
		t.Fatalf("got %d chunks, want %d", len(got), len(chunks))
	}
	for i := range chunks {
		if !bytes.Equal(got[i], chunks[i]) {
			t.Fatalf("chunk %d differs: got %d bytes, want %d", i, len(got[i]), len(chunks[i]))
		}
		if got[i] == nil && chunks[i] != nil {
			t.Fatalf("chunk %d became nil", i)
		}
	}

	empty, err := DecodeStoredChunks(nil)
	if err != nil || len(empty) != 0 {
		t.Fatalf("empty stored stream = %v, %v", empty, err)
	}
	oneEmpty, err := DecodeStoredChunks([]byte{0x00})
	if err != nil || len(oneEmpty) != 1 || len(oneEmpty[0]) != 0 {
		t.Fatalf("single empty chunk = %v, %v", oneEmpty, err)
	}

	for _, bad := range [][]byte{
		{0x80},
		{0x05, 'a', 'b'},
		{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80},
	} {
		if _, err := DecodeStoredChunks(bad); !errors.Is(err, ErrStoredStream) {
			t.Fatalf("malformed stored stream %x error = %v", bad, err)
		}
	}
}

func TestDeliveryConstructorsAndAssembler(t *testing.T) {
	session := testID(0x20)
	orig := testID(0x70)
	nested := []byte("chunk-one")
	empty := []byte{}
	last := []byte("chunk-three")
	stored := EncodeStoredChunks(nested, empty, last)

	// Split the stored stream across head and two continuations without
	// respecting chunk boundaries, as the shard sends slices.
	head := HeadDelivery(session, orig, 7, false, stored[:3])
	cont1 := ContinuationDelivery(session, 1, false, stored[3:9])
	cont2 := ContinuationDelivery(session, 2, true, stored[9:])
	if head.MetaTag != 0 || head.OriginalID != orig || head.Repeats != 7 || head.Final {
		t.Fatalf("head constructor = %+v", head)
	}
	if cont1.MetaTag != 1 || cont1.SeqID != 1 || cont1.Final {
		t.Fatalf("cont1 constructor = %+v", cont1)
	}
	if cont2.MetaTag != 1 || cont2.SeqID != 2 || !cont2.Final {
		t.Fatalf("cont2 constructor = %+v", cont2)
	}

	var a DeliveryAssembler
	if err := a.Add(head); err != nil {
		t.Fatalf("add head: %v", err)
	}
	if a.Complete() {
		t.Fatal("assembler complete after non-final head")
	}
	if err := a.Add(cont1); err != nil {
		t.Fatalf("add cont1: %v", err)
	}
	if err := a.Add(cont2); err != nil {
		t.Fatalf("add cont2: %v", err)
	}
	if !a.Complete() {
		t.Fatal("assembler not complete after final continuation")
	}
	if a.SessionID != session || a.OriginalID != orig || a.Repeats != 7 {
		t.Fatalf("assembler metadata = session %s orig %s repeats %d", a.SessionID, a.OriginalID, a.Repeats)
	}
	if !bytes.Equal(a.Stored, stored) {
		t.Fatalf("assembled stored = %x, want %x", a.Stored, stored)
	}
	chunks, err := a.Chunks()
	if err != nil {
		t.Fatalf("assembler Chunks: %v", err)
	}
	if len(chunks) != 3 || !bytes.Equal(chunks[0], nested) ||
		len(chunks[1]) != 0 || !bytes.Equal(chunks[2], last) {
		t.Fatalf("assembler chunks = %#v", chunks)
	}
	if a.SequenceCount() != 3 || len(a.Frames) != 3 {
		t.Fatalf("sequence count = %d, frames = %d", a.SequenceCount(), len(a.Frames))
	}
	if err := a.Add(cont2); err == nil {
		t.Fatal("assembler accepted a frame after final")
	}

	// Final on the head completes immediately.
	var headFinal DeliveryAssembler
	if err := headFinal.Add(HeadDelivery(session, orig, 0, true, stored)); err != nil {
		t.Fatalf("add final head: %v", err)
	}
	if !headFinal.Complete() {
		t.Fatal("assembler not complete after final head")
	}
	if err := headFinal.Add(ContinuationDelivery(session, 1, true, nil)); err == nil {
		t.Fatal("assembler accepted continuation after final head")
	}

	// Metadata violations.
	var bad DeliveryAssembler
	if err := bad.Add(ContinuationDelivery(session, 1, false, nil)); !errors.Is(err, ErrInvalidTag) {
		t.Fatalf("continuation first error = %v", err)
	}
	bad.Reset()
	headWithSeq := HeadDelivery(session, orig, 0, false, nil)
	headWithSeq.SeqID = 1
	if err := bad.Add(headWithSeq); !errors.Is(err, ErrInvalidTag) {
		t.Fatalf("head with seq error = %v", err)
	}
	bad.Reset()
	if err := bad.Add(HeadDelivery(session, orig, 0, false, nil)); err != nil {
		t.Fatalf("add head: %v", err)
	}
	if err := bad.Add(HeadDelivery(session, orig, 0, false, nil)); !errors.Is(err, ErrInvalidTag) {
		t.Fatalf("second head error = %v", err)
	}
	bad.Reset()
	if err := bad.Add(HeadDelivery(session, orig, 0, false, nil)); err != nil {
		t.Fatalf("add head: %v", err)
	}
	if err := bad.Add(ContinuationDelivery(session, 2, false, nil)); err == nil {
		t.Fatal("gap seq_id was accepted")
	}
	bad.Reset()
	if err := bad.Add(HeadDelivery(session, orig, 0, false, nil)); err != nil {
		t.Fatalf("add head: %v", err)
	}
	if err := bad.Add(ContinuationDelivery(testID(0x21), 1, false, nil)); err == nil {
		t.Fatal("session id mismatch was accepted")
	}
}
