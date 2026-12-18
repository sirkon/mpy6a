//go:build acceptance

package mpy6a

import (
	"bytes"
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
	session, err := creator.Create(context.Background(), acceptanceCompensatorName, confirmedCreate)
	if err != nil {
		t.Fatalf("create session while quorum is healthy: %v\n%s", err, sup.dumpLogs())
	}
	if err := session.Append(context.Background(), confirmedAppend); err != nil {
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
	created, createErr := creator.Create(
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
	appendErr := session.Append(appendCtx, unconfirmedAppendTail)
	cancelAppend()
	quorumAssertOperationNotConfirmed(t, "Append during quorum loss", appendErr)
}

// TestQuorumIsolationLossOfQuorumPostRecoveryPhantom covers the post-recovery
// half of Phase 6 scenario 3. After H2/H3 return and catch up, no compensation
// carries the unsuccessful Create marker, and the later compensation of the
// session with the unsuccessful Append carries only the confirmed chunks.
func TestQuorumIsolationLossOfQuorumPostRecoveryPhantom(t *testing.T) {
	listener, deliveries, errs := startLifecycleListener(t)
	cfg, sup := lifecycleStartCluster(t, listener)
	creator := lifecycleConnectCreator(t, cfg, sup, quorumIsolationHostH1)

	confirmedCreate := []byte("quorum-loss-confirmed-create-chunk")
	confirmedAppend := []byte("quorum-loss-confirmed-append-chunk")
	session, err := creator.Create(context.Background(), acceptanceCompensatorName, confirmedCreate)
	if err != nil {
		t.Fatalf("create session while quorum is healthy: %v\n%s", err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if err := session.Append(context.Background(), confirmedAppend); err != nil {
		t.Fatalf("append confirmed chunk while quorum is healthy: %v\n%s", err, sup.dumpLogs())
	}

	linkBaseline := sup.hosts[quorumIsolationHostH1].logs.mark()
	sup.kill(t, quorumIsolationHostH2)
	sup.kill(t, quorumIsolationHostH3)
	quorumWaitPeerLinkDied(
		t, cfg, sup, quorumIsolationHostH1, quorumIsolationHostH2, linkBaseline,
	)
	quorumWaitPeerLinkDied(
		t, cfg, sup, quorumIsolationHostH1, quorumIsolationHostH3, linkBaseline,
	)

	operationBound := cfg.silenceWindow()

	unconfirmedCreateMarker := []byte("quorum-loss-unconfirmed-create-marker")
	createCtx, cancelCreate := context.WithTimeout(context.Background(), operationBound)
	created, createErr := creator.Create(
		createCtx, acceptanceCompensatorName, unconfirmedCreateMarker,
	)
	cancelCreate()
	if created != nil {
		t.Fatalf("new Create during quorum loss returned a session handle\n%s", sup.dumpLogs())
	}
	quorumAssertOperationNotConfirmed(t, "new Create during quorum loss", createErr)

	unconfirmedAppendTail := []byte("quorum-loss-unconfirmed-append-tail-marker")
	appendCtx, cancelAppend := context.WithTimeout(context.Background(), operationBound)
	appendErr := session.Append(appendCtx, unconfirmedAppendTail)
	cancelAppend()
	quorumAssertOperationNotConfirmed(t, "Append during quorum loss", appendErr)

	restartBaselines := make([]int, len(sup.hosts))
	for i := range sup.hosts {
		restartBaselines[i] = sup.hosts[i].logs.mark()
	}
	sup.restart(t, quorumIsolationHostH2)
	sup.restart(t, quorumIsolationHostH3)
	lifecycleWaitPeerLinksFrom(t, cfg, sup, restartBaselines)

	// Connection loss queues the session from the recovered local state. Any
	// compensation observed after recovery must never carry the unsuccessful
	// Create marker or the unconfirmed Append tail.
	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("close creator connection: %v\n%s", err, sup.dumpLogs())
	}
	deadline := time.Now().Add(cfg.silenceWindow())
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			t.Fatalf("no compensation for the confirmed session after quorum recovery\n%s", sup.dumpLogs())
		}
		delivery := lifecycleAwaitDelivery(
			t, sup, deliveries, errs, remaining,
			"compensation after unsuccessful Append",
		)
		if bytes.Contains(delivery.stored, unconfirmedCreateMarker) {
			t.Fatalf("compensation contains the unsuccessful Create marker payload")
		}
		if bytes.Contains(delivery.stored, unconfirmedAppendTail) {
			t.Fatalf("compensation contains the unconfirmed Append tail")
		}
		if delivery.session.OriginalID() != originalID {
			t.Fatalf(
				"unexpected compensation original id %x, want confirmed session %x",
				delivery.session.OriginalID(), originalID,
			)
		}
		acceptanceVerifyDelivery(
			t, delivery, acceptanceCompensatorName, originalID, 0,
			confirmedCreate, confirmedAppend,
		)
		if err := delivery.session.Close(context.Background()); err != nil {
			t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
		}
		break
	}
	assertSilenceWindowNoDelivery(t, cfg, deliveries, func() string {
		return sup.dumpLogs()
	})
}

// TestQuorumIsolationHostReturnSelfIsolate covers Phase 6 scenario 1: a failed
// host returns with self_isolate in a new epoch, catches up the finished
// survivor chain, leaves its wait branch through normal apply/finish, and does
// not redeliver the already compensated session.
func TestQuorumIsolationHostReturnSelfIsolate(t *testing.T) {
	listener, deliveries, errs := startLifecycleListener(t)
	cfg, sup := lifecycleStartCluster(t, listener)

	const lostHost = quorumIsolationHostH1
	creator := lifecycleConnectCreator(t, cfg, sup, lostHost)
	createChunk := []byte("return-self-isolate-create-chunk")
	appendChunk := []byte("return-self-isolate-append-chunk")

	session, err := creator.Create(context.Background(), acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session on H1: %v\n%s", err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if err := session.Append(context.Background(), appendChunk); err != nil {
		t.Fatalf("append chunk on H1: %v\n%s", err, sup.dumpLogs())
	}
	lifecycleSyncReplicasBeforeKill(t, cfg, sup, creator, lostHost)

	baselines := make([]int, len(sup.hosts))
	for i := range sup.hosts {
		baselines[i] = sup.hosts[i].logs.mark()
	}
	sup.kill(t, lostHost)
	lifecycleAssertSurvivorChainLogs(t, cfg, sup, baselines, lostHost, "capture", "1")

	delivery := lifecycleAwaitDelivery(
		t, sup, deliveries, errs, cfg.silenceWindow(),
		"compensation after survivor capture chain",
	)
	acceptanceVerifyDelivery(
		t, delivery, acceptanceCompensatorName, originalID, 0,
		createChunk, appendChunk,
	)
	if err := delivery.session.Close(context.Background()); err != nil {
		t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
	}

	restartBaselines := make([]int, len(sup.hosts))
	for i := range sup.hosts {
		restartBaselines[i] = sup.hosts[i].logs.mark()
	}
	sup.restart(t, lostHost)
	// Only the restarted host opens new links; the survivors' peer links
	// stayed up throughout (and their earlier link records precede the
	// restart baseline).
	linkCtx, cancelLinks := context.WithDeadline(
		context.Background(),
		time.Now().Add(cfg.silenceWindow()),
	)
	for peer := 0; peer < len(sup.hosts); peer++ {
		if peer == lostHost {
			continue
		}
		wantPeer := strconv.Itoa(peer)
		label := fmt.Sprintf("H%d re-established peer link to H%d", lostHost+1, peer+1)
		if _, err := sup.hosts[lostHost].logs.waitForRecord(
			linkCtx, restartBaselines[lostHost], label,
			func(r clusterLogRecord) bool {
				if r.fieldString("host_idx") != wantPeer {
					return false
				}
				return r.Message == "peer link established" ||
					r.Message == "peer link up" ||
					r.eventName() == "peer link established" ||
					r.eventName() == "peer link up"
			},
		); err != nil {
			cancelLinks()
			t.Fatalf("%s: %v\n%s", label, err, sup.dumpLogs())
		}
	}
	cancelLinks()

	// The returned host catches up the finished survivor chain through normal
	// apply/finish, observes capture_finish, and completes the wait branch.
	waitCtx, cancelWait := context.WithDeadline(
		context.Background(),
		time.Now().Add(cfg.silenceWindow()+cfg.isolationWindow()),
	)
	_, err = sup.hosts[lostHost].logs.waitForRecord(
		waitCtx, restartBaselines[lostHost],
		"H1 catch-up applied survivor capture_finish",
		func(r clusterLogRecord) bool {
			return clusterLogRecordMatchesEvent(r, clusterLogEventCaptureFinish) &&
				r.fieldString("lost_host_id") == strconv.Itoa(lostHost) &&
				r.fieldString("phase") == "apply" &&
				r.fieldString("outcome") == "applied"
		},
	)
	cancelWait()
	if err != nil {
		t.Fatalf("H1 capture_finish after return: %v\n%s", err, sup.dumpLogs())
	}
	lifecycleWaitSelfIsolateComplete(
		t, cfg, sup, lostHost, restartBaselines[lostHost],
		"H1 self_isolate completion after return",
	)
	assertSilenceWindowNoDelivery(t, cfg, deliveries, func() string {
		return sup.dumpLogs()
	})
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
	session, err := creator.Create(context.Background(), acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session on %s: %v\n%s", cfg.hosts[lostHost].name, err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if err := session.Append(context.Background(), appendChunk); err != nil {
		t.Fatalf("append chunk on %s: %v\n%s", cfg.hosts[lostHost].name, err, sup.dumpLogs())
	}
	repeatBefore := time.Now()
	if err := session.Repeat(context.Background(), repeatDelayS); err != nil {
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
	if err := delivery.session.Close(context.Background()); err != nil {
		t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
	}
}

// TestQuorumIsolationFastRestartWithoutNeighborIsolation covers Phase 6
// scenario 4: H1 is restarted faster than isolation_window_ms so the
// immediate-finalization self_isolate branch runs. The durable snapshot seeds
// the recovered active session; synchronization uses the structured startup,
// branch and completion records plus the protocol compensation delivery, and
// the configured isolation window keeps the neighbors from isolating H1.
func TestQuorumIsolationFastRestartWithoutNeighborIsolation(t *testing.T) {
	listener, deliveries, errs := startLifecycleListener(t)
	cfg := generateClusterConfigsWith(t, clusterConfigOptions{
		timing: clusterTiming{
			isolationWindow: 4 * time.Second,
		},
		compensatorAddrs:     []string{lifecycleCompensatorAddress(listener)},
		inflightTimeoutTicks: lifecycleInflightTimeoutTicks,
	})
	sup := startCluster(t, cfg)
	lifecycleWaitPeerLinks(t, cfg, sup)

	creator := lifecycleConnectCreator(t, cfg, sup, quorumIsolationHostH1)
	createChunk := []byte("fast-restart-active-session-chunk")
	createBaselines := make([]int, len(sup.hosts))
	for i := range sup.hosts {
		createBaselines[i] = sup.hosts[i].logs.mark()
	}
	session, err := creator.Create(context.Background(), acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session on H1: %v\n%s", err, sup.dumpLogs())
	}
	originalID := session.OriginalID()

	// Wait until both survivors applied H1's create, its successor Nop and the
	// decision carriers: H1's log tail is then position 5 with last slice 4,
	// which the recovered snapshot tag aligns with.
	lifecycleWaitReplicaAppliedPosition(
		t, cfg, sup, quorumIsolationHostH1, 4, createBaselines,
	)

	baselines := make([]int, len(sup.hosts))
	for i := range sup.hosts {
		baselines[i] = sup.hosts[i].logs.mark()
	}

	// Durable prior state for the restart: one active old-epoch session at the
	// alignment tag 4.
	clusterSeedRestartSnapshot(
		t, cfg, quorumIsolationHostH1, 4, originalID, acceptanceCompensatorName, createChunk,
	)

	sup.kill(t, quorumIsolationHostH1)
	// The seeded snapshot/wal pair is a manually crafted test fixture, so the
	// dead host's battery area from the previous live tag-0 WAL would otherwise
	// be walked as the new tag-4 file's crash chain. Drop the dead host's
	// battery sidecars before restarting it on the seeded tag.
	acceptanceRemoveShm(cfg.hosts[quorumIsolationHostH1].shmPath)
	restartBaseline := sup.hosts[quorumIsolationHostH1].logs.mark()
	sup.restart(t, quorumIsolationHostH1)

	// The restarted H1 must emit startup_recovery, then select the
	// immediate_finalization self_isolate branch, then complete it.
	startupCtx, cancelStartup := context.WithDeadline(
		context.Background(), time.Now().Add(cfg.isolationWindow()),
	)
	startup, err := sup.hosts[quorumIsolationHostH1].logs.waitForRecord(
		startupCtx, restartBaseline, "H1 startup_recovery after restart",
		func(r clusterLogRecord) bool {
			if !clusterLogRecordMatchesEvent(r, clusterLogEventStartupRecovery) {
				return false
			}
			durable, ok := r.fieldBool("durable_prior_state")
			return ok && durable &&
				r.fieldString("host_id") == strconv.Itoa(quorumIsolationHostH1)
		},
	)
	cancelStartup()
	if err != nil {
		t.Fatalf("H1 startup_recovery after restart: %v\n%s", err, sup.dumpLogs())
	}
	if startup.fieldString("restart_phase") != "isolating" {
		t.Fatalf("H1 startup restart_phase = %q, want isolating: %+v",
			startup.fieldString("restart_phase"), startup.Fields)
	}

	branchCtx, cancelBranch := context.WithDeadline(
		context.Background(), time.Now().Add(cfg.silenceWindow()),
	)
	branch, err := sup.hosts[quorumIsolationHostH1].logs.waitForRecord(
		branchCtx, startup.Index+1, "H1 self_isolate immediate_finalization branch",
		func(r clusterLogRecord) bool {
			return clusterLogRecordMatchesEvent(r, clusterLogEventSelfIsolateBranch) &&
				r.fieldString("lost_host_id") == strconv.Itoa(quorumIsolationHostH1) &&
				r.fieldString("branch") == "immediate_finalization"
		},
	)
	cancelBranch()
	if err != nil {
		t.Fatalf("H1 fast-restart branch: %v\n%s", err, sup.dumpLogs())
	}

	completionCtx, cancelCompletion := context.WithDeadline(
		context.Background(), time.Now().Add(cfg.silenceWindow()),
	)
	completion, err := sup.hosts[quorumIsolationHostH1].logs.waitForRecord(
		completionCtx, branch.Index+1, "H1 self_isolate completion",
		func(r clusterLogRecord) bool {
			return clusterLogRecordMatchesEvent(r, clusterLogEventSelfIsolateComplete) &&
				r.fieldString("lost_host_id") == strconv.Itoa(quorumIsolationHostH1)
		},
	)
	cancelCompletion()
	if err != nil {
		t.Fatalf("H1 fast-restart completion: %v\n%s", err, sup.dumpLogs())
	}
	if completion.fieldString("outcome") != "applied" ||
		completion.fieldString("restart_phase") != "operational" {
		t.Fatalf("H1 completion record = %+v", completion.Fields)
	}

	// Compensation is neither lost nor duplicated: the active session is
	// delivered once with its original identity and payload.
	delivery := lifecycleAwaitDelivery(
		t, sup, deliveries, errs, cfg.silenceWindow(),
		"compensation delivery after fast restart",
	)
	acceptanceVerifyDelivery(
		t, delivery, acceptanceCompensatorName, originalID, 0, createChunk,
	)
	if err := delivery.session.Close(context.Background()); err != nil {
		t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
	}
	assertSilenceWindowNoDelivery(t, cfg, deliveries, func() string {
		return sup.dumpLogs()
	})

	// The fast restart completed before the isolation window: neither survivor
	// isolated H1.
	for i := range sup.hosts {
		if i == quorumIsolationHostH1 {
			continue
		}
		for _, record := range sup.hosts[i].logs.snapshot() {
			if record.Index < baselines[i] {
				continue
			}
			if clusterLogRecordMatchesEvent(record, clusterLogEventIsolationStart) &&
				record.fieldString("lost_host_id") == strconv.Itoa(quorumIsolationHostH1) &&
				record.fieldString("phase") == "commit" {
				t.Fatalf(
					"%s authored survivor isolation of H1 during the fast restart window: %+v\n%s",
					cfg.hosts[i].name, record.Fields, sup.dumpLogs(),
				)
			}
		}
	}
}
