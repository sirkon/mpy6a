//go:build acceptance

package mpy6a

import (
	"bytes"
	"context"
	"encoding/base64"
	"net"
	"strconv"
	"testing"
	"time"

	"github.com/sirkon/mpy6a/sdks/go/internal/wiretest"
)

// compensationUnusedCompensatorAddr is a syntactically valid configured
// compensator address with no listener behind it. Direct compensator
// connections are live in these scenarios, so the shard never needs to dial a
// reverse connection; if it ever tries, the dial is refused immediately
// instead of reaching another test's listener.
const compensationUnusedCompensatorAddr = "127.0.0.1:1"

// compensationAddress renders a host endpoint as the "host:port" address used
// by raw wire dials.
func compensationAddress(ep Endpoint) string {
	return net.JoinHostPort(ep.Host, strconv.Itoa(int(ep.Port)))
}

// compensationStartCluster generates and validates the three-host configs with
// the given compensator address, starts the shard, and waits for every host's
// structured peer-link record before returning.
func compensationStartCluster(t *testing.T, compensatorAddr string) (*clusterConfig, *clusterSupervisor) {
	t.Helper()
	cfg := generateClusterConfigsWith(t, clusterConfigOptions{
		compensatorAddrs:     []string{compensatorAddr},
		inflightTimeoutTicks: lifecycleInflightTimeoutTicks,
	})
	sup := startCluster(t, cfg)
	lifecycleWaitPeerLinks(t, cfg, sup)
	return cfg, sup
}

// compensationRepeatDeliveryTimeout bounds a queued session's delivery when a
// direct compensator connection is already live: the client repeat delay, the
// compensation due bound (delay + ticker + margin), and one extra tolerance
// margin for consensus apply/scheduling.
func compensationRepeatDeliveryTimeout(cfg *clusterConfig, delayS uint32) time.Duration {
	return time.Duration(delayS)*time.Second +
		cfg.compensationDueBound() +
		cfg.deadlineMargin()
}

// compensationDialRawCompensator opens a direct raw compensator connection to
// one host and returns it. The connection sends no automatic pulse; callers
// read frames and answer pings explicitly through the wiretest helpers.
func compensationDialRawCompensator(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	hostIndex int,
) *wiretest.Conn {
	t.Helper()
	address := compensationAddress(cfg.hosts[hostIndex].endpoint)
	ctx, cancel := context.WithTimeout(context.Background(), cfg.silenceWindow())
	defer cancel()
	conn, err := wiretest.DialCompensator(ctx, address, wiretest.DialOptions{
		CompensatorName:      acceptanceCompensatorName,
		ClientPingTimeoutS:   uint64(cfg.timing.clientPingTimeoutS),
		ClientPulseRefreshMs: uint64(cfg.timing.clientPulseRefreshMs),
	})
	if err != nil {
		t.Fatalf(
			"dial raw compensator to %s (%s): %v\n%s",
			cfg.hosts[hostIndex].name, address, err, sup.dumpLogs(),
		)
	}
	t.Cleanup(func() {
		_ = conn.CloseRaw()
	})
	return conn
}

// compensationWaitInstalledCompensators waits until the host's structured log
// records the expected number of installed direct compensator connections
// (compensator_id != 0). This synchronizes on the shard's pool registration
// rather than assuming Connect returning is enough.
func compensationWaitInstalledCompensators(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	hostIndex int,
	baseline int,
	count int,
) {
	t.Helper()
	ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(cfg.silenceWindow()))
	defer cancel()
	from := baseline
	for i := 0; i < count; i++ {
		label := "compensator connection installed"
		record, err := sup.hosts[hostIndex].logs.waitForRecord(ctx, from, label, func(r clusterLogRecord) bool {
			if r.Message != "client connection installed" && r.eventName() != "client connection installed" {
				return false
			}
			return r.fieldString("compensator_id") != "" && r.fieldString("compensator_id") != "0"
		})
		if err != nil {
			t.Fatalf(
				"%s: wait installed compensator %d/%d: %v\n%s",
				cfg.hosts[hostIndex].name, i+1, count, err, sup.dumpLogs(),
			)
		}
		from = record.Index + 1
	}
}

// compensationLogText decodes a string-valued structured log field. The JSON
// logger renders string context values as standard base64 (for example the
// busy force field "red" appears as "cmVk").
func compensationLogText(value string) string {
	decoded, err := base64.StdEncoding.DecodeString(value)
	if err != nil {
		return value
	}
	return string(decoded)
}

// compensationWaitLogRecord waits for one matching structured record on a host
// using a config-derived deadline.
func compensationWaitLogRecord(
	t *testing.T,
	sup *clusterSupervisor,
	hostIndex int,
	baseline int,
	label string,
	timeout time.Duration,
	match func(clusterLogRecord) bool,
) clusterLogRecord {
	t.Helper()
	ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(timeout))
	defer cancel()
	record, err := sup.hosts[hostIndex].logs.waitForRecord(ctx, baseline, label, match)
	if err != nil {
		t.Fatalf("%s: %v\n%s", label, err, sup.dumpLogs())
	}
	return record
}

// compensationWaitDelivered waits for the shard's structured completion log of
// a successful compensation delivery on a host.
func compensationWaitDelivered(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	hostIndex int,
	baseline int,
	label string,
) clusterLogRecord {
	t.Helper()
	return compensationWaitLogRecord(t, sup, hostIndex, baseline, label, cfg.silenceWindow(), func(r clusterLogRecord) bool {
		return r.Message == "compensation delivered" || r.eventName() == "compensation delivered"
	})
}

// compensationAssertChunks checks the public Chunks iterator against the
// expected chunk list, preserving every boundary including empty chunks.
func compensationAssertChunks(t *testing.T, label string, stored []byte, wantChunks [][]byte) {
	t.Helper()
	it := Chunks(stored)
	for i, want := range wantChunks {
		payload, ok, err := it.Next()
		if err != nil {
			t.Fatalf("%s: Chunks.Next chunk %d: %v", label, i, err)
		}
		if !ok {
			t.Fatalf("%s: Chunks ended before chunk %d (want %d bytes)", label, i, len(want))
		}
		if !bytes.Equal(payload, want) {
			t.Fatalf(
				"%s: Chunks chunk %d differs: got %d bytes, want %d bytes\ngot:  %x\nwant: %x",
				label, i, len(payload), len(want), payload, want,
			)
		}
	}
	payload, ok, err := it.Next()
	if err != nil {
		t.Fatalf("%s: Chunks.Next after expected chunks: %v", label, err)
	}
	if ok {
		t.Fatalf("%s: Chunks returned unexpected extra chunk of %d bytes: %x", label, len(payload), payload)
	}
	if err := it.Err(); err != nil {
		t.Fatalf("%s: Chunks.Err = %v", label, err)
	}
}

// TestCompensationMultiFrameDelivery covers Phase 5 scenario 1: a 10-12 KB
// session built from several Appends including an empty chunk is delivered as
// a head plus continuations byte-for-byte, the public Chunks iterator keeps
// every boundary including the empty chunk, and a raw compensator verifies the
// wire metadata (meta_tag, seq_id, final) on the three-host shard.
func TestCompensationMultiFrameDelivery(t *testing.T) {
	cfg, sup := compensationStartCluster(t, compensationUnusedCompensatorAddr)

	emptyChunk := []byte{}
	// Each chunk stays below the consensus record frame bound
	// (cluster_transport.maxPayload for ring_ops_exponent = 12), while the
	// concatenated stored stream crosses several compensation frames.
	chunks := [][]byte{
		bytes.Repeat([]byte("A"), 3000),
		bytes.Repeat([]byte("B"), 3000),
		emptyChunk,
		bytes.Repeat([]byte("C"), 3000),
		bytes.Repeat([]byte("D"), 3000),
	}
	stored := wiretest.EncodeStoredChunks(chunks...)
	if len(stored) < 10*1024 || len(stored) > 12*1024 {
		t.Fatalf("test stream size = %d bytes, want 10-12 KB", len(stored))
	}
	if len(stored) > 16384 {
		t.Fatalf("test stream size = %d bytes, exceeds session_max_bytes 16384", len(stored))
	}

	for hostIndex := 0; hostIndex < clusterHostCount; hostIndex++ {
		hostIndex := hostIndex
		t.Run(cfg.hosts[hostIndex].name, func(t *testing.T) {
			creator := lifecycleConnectCreator(t, cfg, sup, hostIndex)
			rawComp := compensationDialRawCompensator(t, cfg, sup, hostIndex)

			session, err := creator.Create(context.Background(), acceptanceCompensatorName, chunks[0])
			if err != nil {
				t.Fatalf("create session on %s: %v\n%s", cfg.hosts[hostIndex].name, err, sup.dumpLogs())
			}
			originalID := session.OriginalID()
			for i, chunk := range chunks[1:] {
				if err := session.Append(context.Background(), chunk); err != nil {
					t.Fatalf("append chunk %d (%d bytes): %v\n%s", i+1, len(chunk), err, sup.dumpLogs())
				}
			}
			const repeatDelayS uint32 = 1
			if err := session.Repeat(context.Background(), repeatDelayS); err != nil {
				t.Fatalf("repeat session: %v\n%s", err, sup.dumpLogs())
			}

			deadline := time.Now().Add(compensationRepeatDeliveryTimeout(cfg, repeatDelayS) + cfg.silenceWindow())
			ctx, cancel := context.WithDeadline(context.Background(), deadline)
			defer cancel()

			// The first frame must be the head with implicit seq_id 0 and
			// continuations must follow; check the head before acknowledging so
			// the ack order is driven by the protocol state machine.
			head, err := rawComp.ReadDelivery(ctx)
			if err != nil {
				t.Fatalf("read head on %s: %v\n%s", cfg.hosts[hostIndex].name, err, sup.dumpLogs())
			}
			if head.MetaTag != 0 {
				t.Fatalf("head meta_tag = %d, want 0", head.MetaTag)
			}
			if head.SeqID != 0 {
				t.Fatalf("head seq_id = %d, want implicit 0", head.SeqID)
			}
			if head.OriginalID != wiretest.ID(originalID) {
				t.Fatalf("head original_id = %s, want %s", head.OriginalID, originalID)
			}
			if head.Repeats != 0 {
				t.Fatalf("head repeats = %d, want 0", head.Repeats)
			}
			if head.Final {
				t.Fatalf("head final = true for a %d-byte stream; want continuation frames", len(stored))
			}
			var assembler wiretest.DeliveryAssembler
			if err := assembler.Add(head); err != nil {
				t.Fatalf("assembler head: %v", err)
			}
			if err := rawComp.Ack(ctx, head.SessionID, 0); err != nil {
				t.Fatalf("ack head seq_id 0: %v", err)
			}

			expectedSeq := uint64(1)
			continuations := 0
			var deliveredBaseline int
			for {
				frame, err := rawComp.ReadDelivery(ctx)
				if err != nil {
					t.Fatalf("read continuation seq %d: %v\n%s", expectedSeq, err, sup.dumpLogs())
				}
				if frame.SessionID != head.SessionID {
					t.Fatalf("continuation session id = %s, want %s", frame.SessionID, head.SessionID)
				}
				if frame.MetaTag != 1 {
					t.Fatalf("continuation meta_tag = %d, want 1", frame.MetaTag)
				}
				if frame.SeqID != expectedSeq {
					t.Fatalf("continuation seq_id = %d, want %d", frame.SeqID, expectedSeq)
				}
				if err := assembler.Add(frame); err != nil {
					t.Fatalf("assembler continuation seq %d: %v", expectedSeq, err)
				}
				if frame.Final {
					deliveredBaseline = sup.hosts[hostIndex].logs.mark()
				}
				if err := rawComp.Ack(ctx, frame.SessionID, frame.SeqID); err != nil {
					t.Fatalf("ack seq_id %d: %v", frame.SeqID, err)
				}
				if frame.Final {
					break
				}
				continuations++
				expectedSeq++
			}
			if continuations == 0 {
				t.Fatal("delivery had no continuation frames before final")
			}
			if !assembler.Complete() {
				t.Fatal("assembler not complete after final frame")
			}
			if assembler.OriginalID != wiretest.ID(originalID) {
				t.Fatalf("assembled original_id = %s, want %s", assembler.OriginalID, originalID)
			}
			if assembler.Repeats != 0 {
				t.Fatalf("assembled repeats = %d, want 0", assembler.Repeats)
			}
			if !bytes.Equal(assembler.Stored, stored) {
				t.Fatalf(
					"assembled stored stream differs: got %d bytes, want %d bytes",
					len(assembler.Stored), len(stored),
				)
			}
			compensationAssertChunks(t, "multi-frame delivery", assembler.Stored, chunks)
			asmChunks, err := assembler.Chunks()
			if err != nil {
				t.Fatalf("assembler.Chunks: %v", err)
			}
			if len(asmChunks) != len(chunks) {
				t.Fatalf("assembler chunk count = %d, want %d", len(asmChunks), len(chunks))
			}
			for i := range chunks {
				if !bytes.Equal(asmChunks[i], chunks[i]) {
					t.Fatalf("assembler chunk %d differs from expected", i)
				}
			}

			compensationWaitDelivered(t, cfg, sup, hostIndex, deliveredBaseline, "multi-frame delivered log")
			if err := rawComp.CloseSession(ctx, head.SessionID); err != nil {
				t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
			}
		})
	}
}

// TestCompensationOverwriteBeforeCompensation covers Phase 5 scenario 2:
// Create + several Appends + Overwrite + Repeat yields only the Overwrite
// chunk in compensation, with no tails of earlier appends.
func TestCompensationOverwriteBeforeCompensation(t *testing.T) {
	listener, deliveries, errs := startLifecycleListener(t)
	cfg, sup := lifecycleStartCluster(t, listener)
	creator := lifecycleConnectCreator(t, cfg, sup, 0)

	createChunk := bytes.Repeat([]byte("create-before-overwrite-"), 40)
	appendChunk1 := bytes.Repeat([]byte("append-one-"), 200)
	appendChunk2 := bytes.Repeat([]byte("append-two-"), 200)
	overwriteChunk := bytes.Repeat([]byte("OVERWRITE-"), 64)

	session, err := creator.Create(context.Background(), acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session: %v\n%s", err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if err := session.Append(context.Background(), appendChunk1); err != nil {
		t.Fatalf("append chunk 1: %v\n%s", err, sup.dumpLogs())
	}
	if err := session.Append(context.Background(), appendChunk2); err != nil {
		t.Fatalf("append chunk 2: %v\n%s", err, sup.dumpLogs())
	}
	if err := session.Overwrite(context.Background(), overwriteChunk); err != nil {
		t.Fatalf("overwrite session: %v\n%s", err, sup.dumpLogs())
	}
	const repeatDelayS uint32 = 1
	if err := session.Repeat(context.Background(), repeatDelayS); err != nil {
		t.Fatalf("repeat session: %v\n%s", err, sup.dumpLogs())
	}

	timeout := time.Duration(repeatDelayS)*time.Second +
		cfg.compensationDueBound() +
		cfg.compensatorDelay()
	delivery := lifecycleAwaitDelivery(
		t, sup, deliveries, errs, timeout,
		"overwrite compensation delivery",
	)
	acceptanceVerifyDelivery(
		t, delivery, acceptanceCompensatorName, originalID, 0, overwriteChunk,
	)
	if !bytes.Equal(delivery.stored, acceptanceStored(overwriteChunk)) {
		t.Fatalf(
			"overwrite delivery stored %d bytes, want only the overwrite chunk (%d bytes)",
			len(delivery.stored), len(acceptanceStored(overwriteChunk)),
		)
	}
	if err := delivery.session.Close(context.Background()); err != nil {
		t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
	}
}

type compensationRawEvent struct {
	connIndex int
	delivery  wiretest.CompensationDelivery
	err       error
	at        time.Time
}

func compensationAwaitRawEvent(
	t *testing.T,
	sup *clusterSupervisor,
	events <-chan compensationRawEvent,
	timeout time.Duration,
	label string,
) compensationRawEvent {
	t.Helper()
	if timeout < 0 {
		timeout = 0
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case event := <-events:
		return event
	case <-timer.C:
		t.Fatalf("%s: no raw compensation event within %s\n%s", label, timeout, sup.dumpLogs())
		return compensationRawEvent{}
	}
}

// TestCompensationBrokenCompensatorMidStream covers Phase 5 scenario 3: two
// live raw direct compensator connections with the same name are established
// before delivery; whichever receives the first delivery acknowledges the head
// and a continuation prefix and closes before the final ack. The failed attempt
// records attempted=true (retry_count grows by one), and after compensation_delay
// the retry arrives on the remaining live connection with the same OriginalID
// and Repeats = previous + 1, completed with Close.
func TestCompensationBrokenCompensatorMidStream(t *testing.T) {
	cfg, sup := compensationStartCluster(t, compensationUnusedCompensatorAddr)
	creator := lifecycleConnectCreator(t, cfg, sup, 0)

	chunks := [][]byte{
		bytes.Repeat([]byte("H"), 3000),
		bytes.Repeat([]byte("C"), 3000),
		bytes.Repeat([]byte("T"), 3000),
	}
	stored := wiretest.EncodeStoredChunks(chunks...)

	session, err := creator.Create(context.Background(), acceptanceCompensatorName, chunks[0])
	if err != nil {
		t.Fatalf("create session: %v\n%s", err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if err := session.Append(context.Background(), chunks[1]); err != nil {
		t.Fatalf("append chunk 1: %v\n%s", err, sup.dumpLogs())
	}
	if err := session.Append(context.Background(), chunks[2]); err != nil {
		t.Fatalf("append chunk 2: %v\n%s", err, sup.dumpLogs())
	}

	// Establish both direct compensator connections before starting delivery.
	installBaseline := sup.hosts[0].logs.mark()
	connA := compensationDialRawCompensator(t, cfg, sup, 0)
	connB := compensationDialRawCompensator(t, cfg, sup, 0)
	conns := []*wiretest.Conn{connA, connB}
	compensationWaitInstalledCompensators(t, cfg, sup, 0, installBaseline, 2)

	readerCtx, cancelReaders := context.WithDeadline(
		context.Background(), time.Now().Add(2*cfg.silenceWindow()),
	)
	defer cancelReaders()

	events := make(chan compensationRawEvent, 4)
	for i, conn := range conns {
		go func(i int, conn *wiretest.Conn) {
			delivery, err := conn.ReadDelivery(readerCtx)
			events <- compensationRawEvent{
				connIndex: i,
				delivery:  delivery,
				err:       err,
				at:        time.Now(),
			}
		}(i, conn)
	}

	const repeatDelayS uint32 = 1
	if err := session.Repeat(context.Background(), repeatDelayS); err != nil {
		t.Fatalf("repeat session: %v\n%s", err, sup.dumpLogs())
	}

	first := compensationAwaitRawEvent(
		t, sup, events, compensationRepeatDeliveryTimeout(cfg, repeatDelayS), "first delivery to one raw compensator",
	)
	if first.err != nil {
		t.Fatalf("first delivery read error: %v\n%s", first.err, sup.dumpLogs())
	}
	selectedIndex := first.connIndex
	selected := conns[selectedIndex]
	head := first.delivery
	if head.MetaTag != 0 || head.SeqID != 0 {
		t.Fatalf("first head meta_tag/seq_id = %d/%d, want 0/0", head.MetaTag, head.SeqID)
	}
	if head.OriginalID != wiretest.ID(originalID) {
		t.Fatalf("first head original_id = %s, want %s", head.OriginalID, originalID)
	}
	if head.Repeats != 0 {
		t.Fatalf("first head repeats = %d, want 0", head.Repeats)
	}
	if head.Final {
		t.Fatal("first head final = true, want multi-frame delivery")
	}

	var firstAsm wiretest.DeliveryAssembler
	if err := firstAsm.Add(head); err != nil {
		t.Fatalf("first assembler head: %v", err)
	}
	if err := selected.Ack(readerCtx, head.SessionID, 0); err != nil {
		t.Fatalf("first ack head: %v", err)
	}

	expectedSeq := uint64(1)
	ackedPrefix := 0
	var finalFrame wiretest.CompensationDelivery
	for {
		frame, err := selected.ReadDelivery(readerCtx)
		if err != nil {
			t.Fatalf("first continuation seq %d: %v\n%s", expectedSeq, err, sup.dumpLogs())
		}
		if frame.SessionID != head.SessionID {
			t.Fatalf("first continuation session id = %s, want %s", frame.SessionID, head.SessionID)
		}
		if frame.MetaTag != 1 {
			t.Fatalf("first continuation meta_tag = %d, want 1", frame.MetaTag)
		}
		if frame.SeqID != expectedSeq {
			t.Fatalf("first continuation seq_id = %d, want %d", frame.SeqID, expectedSeq)
		}
		if err := firstAsm.Add(frame); err != nil {
			t.Fatalf("first assembler continuation seq %d: %v", expectedSeq, err)
		}
		if frame.Final {
			finalFrame = frame
			break
		}
		if err := selected.Ack(readerCtx, frame.SessionID, frame.SeqID); err != nil {
			t.Fatalf("first ack continuation seq %d: %v", frame.SeqID, err)
		}
		ackedPrefix++
		expectedSeq++
	}
	if ackedPrefix == 0 {
		t.Fatal("first attempt acknowledged no continuation prefix before final frame")
	}
	if !finalFrame.Final {
		t.Fatal("first attempt did not observe a final frame")
	}
	if !firstAsm.Complete() {
		t.Fatal("first assembler not complete after final frame")
	}
	if !bytes.Equal(firstAsm.Stored, stored) {
		t.Fatalf("first assembled stored differs: got %d bytes, want %d", len(firstAsm.Stored), len(stored))
	}
	compensationAssertChunks(t, "first delivery prefix", firstAsm.Stored, chunks)

	// Close the receiving connection without acknowledging the final frame.
	failBaseline := sup.hosts[0].logs.mark()
	if err := selected.CloseRaw(); err != nil {
		t.Fatalf("close broken compensator connection: %v", err)
	}
	closedAt := time.Now()

	failedRecord := compensationWaitLogRecord(
		t, sup, 0, failBaseline, "failed delivery attempt log", cfg.silenceWindow(),
		func(r clusterLogRecord) bool {
			return r.Message == "compensation delivery did not complete" ||
				r.eventName() == "compensation delivery did not complete"
		},
	)
	if failedRecord.fieldString("started") != "true" {
		t.Fatalf(
			"failed attempt log started = %q, want true: %+v",
			failedRecord.fieldString("started"), failedRecord.Fields,
		)
	}
	if failedRecord.fieldString("attempts") != "1" {
		t.Fatalf(
			"failed attempt log attempts = %q, want 1: %+v",
			failedRecord.fieldString("attempts"), failedRecord.Fields,
		)
	}

	retryLowerBound := closedAt.Add(cfg.timing.compensationDelay - cfg.deadlineMargin())
	retryUpperBound := closedAt.Add(cfg.compensationDueBound() + cfg.deadlineMargin())
	retryEvent := compensationAwaitRawEvent(
		t, sup, events, time.Until(retryUpperBound), "retry delivery after broken attempt",
	)
	if retryEvent.err != nil {
		t.Fatalf("retry delivery read error: %v\n%s", retryEvent.err, sup.dumpLogs())
	}
	if retryEvent.connIndex == selectedIndex {
		t.Fatalf("retry arrived on the closed connection index %d, want remaining live connection", retryEvent.connIndex)
	}
	if retryEvent.at.Before(retryLowerBound) {
		t.Fatalf(
			"retry arrived %s after close, want not before compensation_delay bound %s",
			retryEvent.at.Sub(closedAt), retryLowerBound.Sub(closedAt),
		)
	}
	if retryEvent.at.After(retryUpperBound) {
		t.Fatalf(
			"retry arrived %s after close, want by %s",
			retryEvent.at.Sub(closedAt), retryUpperBound.Sub(closedAt),
		)
	}

	retryConn := conns[retryEvent.connIndex]
	retryHead := retryEvent.delivery
	if retryHead.MetaTag != 0 || retryHead.SeqID != 0 {
		t.Fatalf("retry head meta_tag/seq_id = %d/%d, want 0/0", retryHead.MetaTag, retryHead.SeqID)
	}
	if retryHead.OriginalID != wiretest.ID(originalID) {
		t.Fatalf("retry head original_id = %s, want %s", retryHead.OriginalID, originalID)
	}
	wantRetryRepeats := head.Repeats + 1
	if retryHead.Repeats != wantRetryRepeats {
		t.Fatalf(
			"retry head repeats = %d, want %d (previous %d + 1 from attempted=true)",
			retryHead.Repeats, wantRetryRepeats, head.Repeats,
		)
	}
	if retryHead.Final {
		t.Fatal("retry head final = true, want multi-frame retry delivery")
	}

	var retryAsm wiretest.DeliveryAssembler
	if err := retryAsm.Add(retryHead); err != nil {
		t.Fatalf("retry assembler head: %v", err)
	}
	if err := retryConn.Ack(readerCtx, retryHead.SessionID, 0); err != nil {
		t.Fatalf("retry ack head: %v", err)
	}
	expectedSeq = 1
	retryContinuations := 0
	deliveredBaseline := sup.hosts[0].logs.mark()
	for {
		frame, err := retryConn.ReadDelivery(readerCtx)
		if err != nil {
			t.Fatalf("retry continuation seq %d: %v\n%s", expectedSeq, err, sup.dumpLogs())
		}
		if frame.SessionID != retryHead.SessionID {
			t.Fatalf("retry continuation session id = %s, want %s", frame.SessionID, retryHead.SessionID)
		}
		if frame.MetaTag != 1 {
			t.Fatalf("retry continuation meta_tag = %d, want 1", frame.MetaTag)
		}
		if frame.SeqID != expectedSeq {
			t.Fatalf("retry continuation seq_id = %d, want %d", frame.SeqID, expectedSeq)
		}
		if err := retryAsm.Add(frame); err != nil {
			t.Fatalf("retry assembler continuation seq %d: %v", expectedSeq, err)
		}
		if err := retryConn.Ack(readerCtx, frame.SessionID, frame.SeqID); err != nil {
			t.Fatalf("retry ack seq_id %d: %v", frame.SeqID, err)
		}
		if frame.Final {
			break
		}
		retryContinuations++
		expectedSeq++
	}
	if retryContinuations == 0 {
		t.Fatal("retry delivery had no continuation frames before final")
	}
	if !retryAsm.Complete() {
		t.Fatal("retry assembler not complete after final frame")
	}
	if retryAsm.OriginalID != wiretest.ID(originalID) {
		t.Fatalf("retry assembled original_id = %s, want %s", retryAsm.OriginalID, originalID)
	}
	if retryAsm.Repeats != wantRetryRepeats {
		t.Fatalf("retry assembled repeats = %d, want %d", retryAsm.Repeats, wantRetryRepeats)
	}
	if !bytes.Equal(retryAsm.Stored, stored) {
		t.Fatalf("retry assembled stored differs: got %d bytes, want %d", len(retryAsm.Stored), len(stored))
	}
	compensationAssertChunks(t, "retry delivery", retryAsm.Stored, chunks)

	compensationWaitDelivered(t, cfg, sup, 0, deliveredBaseline, "retry compensation delivered log")
	if err := retryConn.CloseSession(readerCtx, retryHead.SessionID); err != nil {
		t.Fatalf("close retried delivered session: %v\n%s", err, sup.dumpLogs())
	}
}

// compensationConnectDirectCompensator opens a Go SDK direct connection with
// a non-empty CompensatorName and a callback that forwards deliveries to ch.
func compensationConnectDirectCompensator(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	hostIndex int,
	label string,
	deliveries chan<- acceptanceDelivery,
	errs chan<- error,
) SessionCreator {
	t.Helper()
	opts := ConnectOptions{
		CompensatorName: acceptanceCompensatorName,
		Compensator: func(compensator string, repeats uint64, stored []byte, session Session) error {
			select {
			case deliveries <- acceptanceDelivery{
				compensator: compensator,
				repeats:     repeats,
				stored:      stored,
				session:     session,
			}:
			default:
			}
			return nil
		},
		Runtime: cfg.runtimeConfig(),
		OnError: func(err error) {
			if errs == nil {
				return
			}
			select {
			case errs <- err:
			default:
			}
		},
	}
	creator, err := NewClientManager().Connect(context.Background(), opts, cfg.hosts[hostIndex].endpoint, nil)
	if err != nil {
		t.Fatalf(
			"%s: connect direct compensator to %s: %v\n%s",
			label, cfg.hosts[hostIndex].name, err, sup.dumpLogs(),
		)
	}
	t.Cleanup(func() {
		_ = creator.Close(context.Background())
	})
	return creator
}

// TestCompensationReportBusyPolicy covers Phase 5 scenario 4: under
// backpressure = respect_red, two direct Go SDK connections with the same
// non-empty CompensatorName are registered; one reports
// ReportBusy(..., BusyForce(red)) and new deliveries go to the green
// connection. The test synchronizes on the shard's structured busy-state log
// event rather than sleeping.
func TestCompensationReportBusyPolicy(t *testing.T) {
	cfg, sup := compensationStartCluster(t, compensationUnusedCompensatorAddr)

	greenDeliveries := make(chan acceptanceDelivery, 4)
	redDeliveries := make(chan acceptanceDelivery, 4)
	errs := make(chan error, 64)

	installBaseline := sup.hosts[0].logs.mark()
	green := compensationConnectDirectCompensator(
		t, cfg, sup, 0, "green direct compensator", greenDeliveries, errs,
	)
	red := compensationConnectDirectCompensator(
		t, cfg, sup, 0, "red direct compensator", redDeliveries, errs,
	)
	compensationWaitInstalledCompensators(t, cfg, sup, 0, installBaseline, 2)

	if err := green.Err(); err != nil {
		t.Fatalf("green compensator connection failed before busy report: %v\n%s", err, sup.dumpLogs())
	}
	if err := red.Err(); err != nil {
		t.Fatalf("red compensator connection failed before busy report: %v\n%s", err, sup.dumpLogs())
	}

	busyBaseline := sup.hosts[0].logs.mark()
	// BusyForce(3) is red; the low metrics prove the force override selects red.
	if err := red.ReportBusy(0.1, 0.1, 0.1, BusyForce(3)); err != nil {
		t.Fatalf("report busy red: %v\n%s", err, sup.dumpLogs())
	}
	busyRecord := compensationWaitLogRecord(
		t, sup, 0, busyBaseline, "busy state update log", cfg.silenceWindow(),
		func(r clusterLogRecord) bool {
			return clusterLogRecordMatchesEvent(r, clusterLogEventBusyStateUpdate) &&
				compensationLogText(r.fieldString("force")) == "red"
		},
	)
	if got := compensationLogText(busyRecord.fieldString("force")); got != "red" {
		t.Fatalf("busy state update force = %q, want red: %+v", got, busyRecord.Fields)
	}

	creator := lifecycleConnectCreator(t, cfg, sup, 0)
	greenChunk := bytes.Repeat([]byte("G"), 1800)
	appendChunk := bytes.Repeat([]byte("D"), 1200)
	session, err := creator.Create(context.Background(), acceptanceCompensatorName, greenChunk)
	if err != nil {
		t.Fatalf("create session: %v\n%s", err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if err := session.Append(context.Background(), appendChunk); err != nil {
		t.Fatalf("append chunk: %v\n%s", err, sup.dumpLogs())
	}
	const repeatDelayS uint32 = 1
	if err := session.Repeat(context.Background(), repeatDelayS); err != nil {
		t.Fatalf("repeat session: %v\n%s", err, sup.dumpLogs())
	}

	timeout := compensationRepeatDeliveryTimeout(cfg, repeatDelayS)
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	var delivery acceptanceDelivery
	select {
	case delivery = <-greenDeliveries:
	case wrong := <-redDeliveries:
		t.Fatalf(
			"compensation delivery went to the red connection: repeats=%d original=%x\n%s",
			wrong.repeats, wrong.session.OriginalID(), sup.dumpLogs(),
		)
	case <-timer.C:
		t.Fatalf(
			"green connection got no compensation delivery within %s\nlistener errors: %v\n%s",
			timeout, acceptanceDrainErrors(errs), sup.dumpLogs(),
		)
	}

	if err := green.Err(); err != nil {
		t.Fatalf("green compensator connection failed: %v\n%s", err, sup.dumpLogs())
	}
	if err := red.Err(); err != nil {
		t.Fatalf("red compensator connection failed: %v\n%s", err, sup.dumpLogs())
	}
	acceptanceVerifyDelivery(
		t, delivery, acceptanceCompensatorName, originalID, 0, greenChunk, appendChunk,
	)
	select {
	case wrong := <-redDeliveries:
		t.Fatalf(
			"red connection received an unexpected delivery: repeats=%d original=%x",
			wrong.repeats, wrong.session.OriginalID(),
		)
	default:
	}
	if err := delivery.session.Close(context.Background()); err != nil {
		t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
	}
}
