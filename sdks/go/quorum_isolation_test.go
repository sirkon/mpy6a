//go:build acceptance

package mpy6a

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"testing"
	"time"
)

const (
	quorumIsolationHostH1 = 0
	quorumIsolationHostH2 = 1
	quorumIsolationHostH3 = 2
)

// quorumWaitPeerLinkDied waits for the surviving host's structured log to
// record that its peer link to peerIndex died. The deadline is derived from the
// generated config so the wait is bounded by protocol timing rather than a
// standalone sleep.
func quorumWaitPeerLinkDied(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	hostIndex int,
	peerIndex int,
	baseline int,
) clusterLogRecord {
	t.Helper()
	ctx, cancel := context.WithDeadline(
		context.Background(), time.Now().Add(cfg.silenceWindow()),
	)
	defer cancel()
	label := fmt.Sprintf(
		"%s observed peer H%d link death",
		cfg.hosts[hostIndex].name, peerIndex+1,
	)
	wantPeer := strconv.Itoa(peerIndex)
	record, err := sup.hosts[hostIndex].logs.waitForRecord(
		ctx, baseline, label,
		func(r clusterLogRecord) bool {
			if r.Message != "peer link died" && r.eventName() != "peer link died" {
				return false
			}
			return r.fieldString("host_idx") == wantPeer
		},
	)
	if err != nil {
		t.Fatalf("%s: %v\n%s", label, err, sup.dumpLogs())
	}
	return record
}

// quorumAssertOperationNotConfirmed asserts that a client operation offered
// without quorum was not confirmed. The design accepts a protocol refusal
// (consensus_refused or backpressured), a transport disconnect, or expiration
// of the test's bounded client context.
func quorumAssertOperationNotConfirmed(t *testing.T, label string, err error) {
	t.Helper()
	if err == nil {
		t.Fatalf(
			"%s was confirmed; a shard without quorum must not confirm new Create/Append operations",
			label,
		)
	}
	var protocolErr *ProtocolError
	if errors.As(err, &protocolErr) {
		switch protocolErr.Code {
		case codeConsensusRefused, codeBackpressured:
			return
		default:
			t.Fatalf(
				"%s: protocol refusal code 0x%04x (%s), want consensus_refused (0x%04x) or backpressured (0x%04x)",
				label, protocolErr.Code, protocolErr.Description,
				codeConsensusRefused, codeBackpressured,
			)
		}
	}
	var transportErr *TransportError
	if errors.As(err, &transportErr) {
		return
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return
	}
	t.Fatalf(
		"%s: unexpected error %T (%v); want consensus_refused, backpressured, transport disconnect, or bounded context expiry",
		label, err, err,
	)
}

// TestQuorumIsolationLossOfQuorumRefusal covers the independently runnable
// refusal half of Phase 6 scenario 3. A session is established while the shard
// is healthy; H2 and H3 are killed, leaving only H1. A new Create and an
// Append on the existing session must not be confirmed.
func TestQuorumIsolationLossOfQuorumRefusal(t *testing.T) {
	cfg, sup := compensationStartCluster(t, compensationUnusedCompensatorAddr)
	creator := lifecycleConnectCreator(t, cfg, sup, quorumIsolationHostH1)

	confirmedCreate := []byte("quorum-loss-confirmed-create-chunk")
	confirmedAppend := []byte("quorum-loss-confirmed-append-chunk")
	session, err := creator.Create(acceptanceCompensatorName, confirmedCreate)
	if err != nil {
		t.Fatalf("create session while quorum is healthy: %v\n%s", err, sup.dumpLogs())
	}
	if err := session.Append(confirmedAppend); err != nil {
		t.Fatalf("append confirmed chunk while quorum is healthy: %v\n%s", err, sup.dumpLogs())
	}

	// Kill both neighbors and wait for H1 to record the link deaths before
	// offering operations that require a quorum.
	linkBaseline := sup.hosts[quorumIsolationHostH1].logs.mark()
	sup.kill(t, quorumIsolationHostH2)
	sup.kill(t, quorumIsolationHostH3)
	quorumWaitPeerLinkDied(
		t, cfg, sup, quorumIsolationHostH1, quorumIsolationHostH2, linkBaseline,
	)
	quorumWaitPeerLinkDied(
		t, cfg, sup, quorumIsolationHostH1, quorumIsolationHostH3, linkBaseline,
	)

	// A bounded client context derives its deadline from the generated
	// config; reaching it without a commit is an accepted non-confirmation
	// outcome, never a success.
	operationBound := cfg.silenceWindow()

	unconfirmedCreate := []byte("quorum-loss-unconfirmed-create-marker")
	createCtx, cancelCreate := context.WithTimeout(context.Background(), operationBound)
	created, createErr := creator.CreateContext(
		createCtx, acceptanceCompensatorName, unconfirmedCreate,
	)
	cancelCreate()
	if created != nil {
		t.Fatalf(
			"new Create during quorum loss returned a session handle despite refusal/disconnect/expiry\n%s",
			sup.dumpLogs(),
		)
	}
	quorumAssertOperationNotConfirmed(t, "new Create during quorum loss", createErr)

	unconfirmedAppendTail := []byte("quorum-loss-unconfirmed-append-tail-marker")
	appendCtx, cancelAppend := context.WithTimeout(context.Background(), operationBound)
	appendErr := session.AppendContext(appendCtx, unconfirmedAppendTail)
	cancelAppend()
	quorumAssertOperationNotConfirmed(t, "Append during quorum loss", appendErr)
}

// TestQuorumIsolationLossOfQuorumPostRecoveryPhantom covers the post-recovery
// half of Phase 6 scenario 3. It stays skipped until replica catch-up/rejoin
// through OP_DELIVER_LOG is wired.
func TestQuorumIsolationLossOfQuorumPostRecoveryPhantom(t *testing.T) {
	t.Skip("loss-of-quorum post-recovery phantom assertion requires missing production mechanism: replica catch-up/rejoin via OP_DELIVER_LOG is not wired: src/cluster_transport.zig defines OP_DELIVER_LOG (0x10), OP_DELIVER_LOG_RESPONSE (0x11), and OP_DELIVER_LOG_COMMIT (0x12), but no catch-up path exists in src/index.zig (a missing record only logs 'consensus record gap') or src/consensus_driver.zig; expected after H2/H3 return and recovery no compensation with the unsuccessful Create marker payload, and a later compensation of the unsuccessful Append containing only previously confirmed chunks and not the unconfirmed tail")
}

// TestQuorumIsolationHostReturnSelfIsolate covers Phase 6 scenario 1: return
// of a failed host with self_isolate in a new epoch. It stays skipped until
// production isolation, capture, and startup/self-isolate wiring exist.
func TestQuorumIsolationHostReturnSelfIsolate(t *testing.T) {
	t.Skip("return of failed host (self_isolate in new epoch) requires missing production mechanism: beginRestart/restartIsolate startup wiring in src/consensus_driver.zig is never invoked at process startup; expected H1 to wait for chain finalization without redelivering the session, observed via isolation_start/isolation_capture_finish/isolation_finish/self_isolate structured logs and silenceWindow")
}

// TestQuorumIsolationHostFailureQueuedSession covers Phase 6 scenario 2: a
// session on H1 is finished with Repeat and a finite delay, H1 is SIGKILLed
// before the due time, and H2/H3 capture the replay queue with
// capture_compensate. The moved blob keeps its absolute retry_time, so the
// delivery carries the same OriginalID and payload and arrives no earlier
// than the original retry_time. The test synchronizes on stable structured
// lifecycle events and a protocol-visible pre-kill replica apply marker; the
// lower/upper timing bounds are derived from the generated config and repeat
// delay, never a standalone hardcoded sleep.
func TestQuorumIsolationHostFailureQueuedSession(t *testing.T) {
	listener, deliveries, errs := startLifecycleListener(t)
	cfg, sup := lifecycleStartCluster(t, listener)

	const lostHost = 0
	const repeatDelayS uint32 = 6
	creator := lifecycleConnectCreator(t, cfg, sup, lostHost)

	createChunk := []byte("queued-session-create-chunk")
	appendChunk := []byte("queued-session-append-chunk")
	session, err := creator.Create(acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session on %s: %v\n%s", cfg.hosts[lostHost].name, err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if err := session.Append(appendChunk); err != nil {
		t.Fatalf("append chunk on %s: %v\n%s", cfg.hosts[lostHost].name, err, sup.dumpLogs())
	}
	repeatBefore := time.Now()
	if err := session.Repeat(repeatDelayS); err != nil {
		t.Fatalf("repeat session on %s: %v\n%s", cfg.hosts[lostHost].name, err, sup.dumpLogs())
	}
	repeatAfter := time.Now()

	lifecycleSyncReplicasBeforeKill(t, cfg, sup, creator, lostHost)

	baselines := make([]int, len(sup.hosts))
	for i := range sup.hosts {
		baselines[i] = sup.hosts[i].logs.mark()
	}
	sup.kill(t, lostHost)
	lifecycleAssertSurvivorChainLogs(t, cfg, sup, baselines, lostHost, "capture_compensate", "1")

	repeatDelay := time.Duration(repeatDelayS) * time.Second
	// The record carried an absolute retry_time computed after repeatBefore,
	// so delivery must not arrive before repeatBefore + delay (with the shared
	// tolerance margin). The retry_time was computed before repeatAfter
	// returned, so delivery must arrive by repeatAfter + delay plus the
	// compensation and reverse-dial bounds.
	lowerBound := repeatBefore.Add(repeatDelay - cfg.deadlineMargin())
	if window := time.Until(lowerBound); window > 0 {
		lifecycleAssertNoDeliveryBefore(t, deliveries, window, "queued session absolute retry_time")
	}
	latest := repeatAfter.Add(
		repeatDelay +
			cfg.compensationDueBound() +
			cfg.compensatorDelay() +
			cfg.deadlineMargin(),
	)
	delivery := lifecycleAwaitDelivery(
		t, sup, deliveries, errs, time.Until(latest),
		"delivery after queued session capture_compensate",
	)
	if arrived := time.Now(); arrived.Before(lowerBound) {
		t.Fatalf(
			"queued session delivery arrived %s after Repeat start, want not before original retry_time bound %s",
			arrived.Sub(repeatBefore), lowerBound.Sub(repeatBefore),
		)
	}
	acceptanceVerifyDelivery(
		t, delivery, acceptanceCompensatorName, originalID, 0, createChunk, appendChunk,
	)
	if err := delivery.session.Close(); err != nil {
		t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
	}
}

// TestQuorumIsolationFastRestartWithoutNeighborIsolation covers Phase 6
// scenario 4: H1 restarted faster than isolation_window_ms so the
// immediate-finalization self_isolate branch runs. It stays skipped until
// beginRestart/restartIsolate startup wiring exists.
func TestQuorumIsolationFastRestartWithoutNeighborIsolation(t *testing.T) {
	t.Skip("fast restart without neighbor isolation requires missing production mechanism: beginRestart/restartIsolate startup wiring in src/consensus_driver.zig is never invoked at process startup and the immediate-finalization self_isolate branch has no production trigger or structured log; expected the configured isolation window above cluster.pulse_timeout, H1 restarted inside that window, and self_isolate immediate-finalization logs verifying compensation is neither duplicated nor lost")
}
