//go:build acceptance

package mpy6a

import (
	"bytes"
	"context"
	"testing"
	"time"
)

func TestAcceptanceExplicitRepeat(t *testing.T) {
	deliveries := make(chan acceptanceDelivery, 4)
	errs := make(chan error, 32)
	listener := acceptanceStartListener(t, deliveries, errs)
	shard := startAcceptanceShard(t, listener.Addr())
	creator := acceptanceConnectCreator(t, shard)

	createChunk := []byte("created-session-chunk")
	appendChunk := []byte{0x00, 0x01, 0x7f, 0x80, 0xfe, 0xff, 'a', 'p', 'p', 'e', 'n', 'd'}
	overwrittenAppend := bytes.Repeat([]byte("pre-overwrite-"), 20)
	overwriteChunk := bytes.Repeat([]byte("OVERWRITE-"), 180)
	finalAppendChunk := bytes.Repeat([]byte{0x10, 0x20, 0x30, 0x40, 0x50}, 480)
	wantChunks := [][]byte{overwriteChunk, finalAppendChunk}

	session, err := creator.Create(context.Background(), acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session: %v\nshard output:\n%s", err, shard.Output())
	}
	originalID := session.OriginalID()
	if got := session.Repeats(); got != 0 {
		t.Fatalf("created session Repeats = %d, want 0", got)
	}
	acceptanceMustAppend(t, shard, session, appendChunk)
	acceptanceMustAppend(t, shard, session, overwrittenAppend)
	acceptanceMustOverwrite(t, shard, session, overwriteChunk)
	acceptanceMustAppend(t, shard, session, finalAppendChunk)

	if err := session.Repeat(context.Background(), 1); err != nil {
		t.Fatalf("repeat session: %v\nshard output:\n%s", err, shard.Output())
	}

	delivery := acceptanceAwaitDelivery(t, deliveries, errs, shard, 15*time.Second)
	acceptanceVerifyDelivery(
		t,
		delivery,
		acceptanceCompensatorName,
		originalID,
		0,
		wantChunks...,
	)
	acceptanceMustCloseSession(t, shard, delivery.session)
}

func TestAcceptanceAbruptCreatorLoss(t *testing.T) {
	deliveries := make(chan acceptanceDelivery, 4)
	errs := make(chan error, 32)
	listener := acceptanceStartListener(t, deliveries, errs)
	shard := startAcceptanceShard(t, listener.Addr())
	creator := acceptanceConnectCreator(t, shard)

	createChunk := bytes.Repeat([]byte("create-"), 200)
	appendChunk1 := bytes.Repeat([]byte{0x00, 0x02, 0x7f, 0x80, 0xfe, 0xff}, 267)
	appendChunk2 := bytes.Repeat([]byte("fill-"), 425)
	wantChunks := [][]byte{createChunk, appendChunk1, appendChunk2}

	session, err := creator.Create(context.Background(), acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session: %v\nshard output:\n%s", err, shard.Output())
	}
	originalID := session.OriginalID()
	acceptanceMustAppend(t, shard, session, appendChunk1)
	acceptanceMustAppend(t, shard, session, appendChunk2)

	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("close creator connection: %v\nshard output:\n%s", err, shard.Output())
	}
	if creator.Err() == nil {
		t.Fatal("creator Err() is nil after voluntary Close")
	}

	delivery := acceptanceAwaitDelivery(t, deliveries, errs, shard, 15*time.Second)
	acceptanceVerifyDelivery(
		t,
		delivery,
		acceptanceCompensatorName,
		originalID,
		0,
		wantChunks...,
	)
	acceptanceMustCloseSession(t, shard, delivery.session)
}
