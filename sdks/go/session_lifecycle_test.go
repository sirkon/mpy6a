//go:build acceptance

package mpy6a

import (
	"context"
	"fmt"
	"net"
	"strconv"
	"testing"
	"time"

	"github.com/sirkon/mpy6a/sdks/go/internal/wiretest"
)

const (
	lifecycleDeliveryBuffer = 16

	// lifecycleInflightTimeoutTicks is 2000 * 500us = 1s. The generator's
	// 10ms default expires a subsequent consensus record while the loopback
	// peer link is still waiting out TCP delayed-ACK/Nagle (~40ms observed);
	// this budget keeps client operations from being rejected by the test
	// link's transport latency, not by consensus behaviour.
	lifecycleInflightTimeoutTicks uint64 = 2000
)

// startLifecycleListener starts a reverse compensator listener whose address
// is wired into the generated three-host configs.
func startLifecycleListener(t *testing.T) (Listener, chan acceptanceDelivery, chan error) {
	t.Helper()
	deliveries := make(chan acceptanceDelivery, lifecycleDeliveryBuffer)
	errs := make(chan error, 64)
	listener := acceptanceStartListener(t, deliveries, errs)
	return listener, deliveries, errs
}

func lifecycleCompensatorAddress(listener Listener) string {
	endpoint := listener.Addr()
	return net.JoinHostPort(endpoint.Host, strconv.Itoa(int(endpoint.Port)))
}

// lifecycleWaitPeerLinks waits until every host has a structured log record
// for an established link to each of its peers. Startup readiness only covers
// the front endpoint; a user operation before the peer links are up cannot
// reach quorum, and after a host is killed the survivors need their direct
// link to keep quorum for isolation and the capture chain.
func lifecycleWaitPeerLinks(t *testing.T, cfg *clusterConfig, sup *clusterSupervisor) {
	t.Helper()
	baselines := make([]int, len(sup.hosts))
	lifecycleWaitPeerLinksFrom(t, cfg, sup, baselines)
}

// lifecycleWaitPeerLinksFrom is lifecycleWaitPeerLinks for a restart: each
// host only considers log records at or after its baseline.
func lifecycleWaitPeerLinksFrom(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	baselines []int,
) {
	t.Helper()
	ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(cfg.silenceWindow()))
	defer cancel()
	for i, host := range sup.hosts {
		from := 0
		if i < len(baselines) {
			from = baselines[i]
		}
		for peer := 0; peer < len(sup.hosts); peer++ {
			if peer == i {
				continue
			}
			wantPeer := strconv.Itoa(peer)
			label := fmt.Sprintf("%s established peer link to H%d", host.host.name, peer+1)
			if _, err := host.logs.waitForRecord(ctx, from, label, func(record clusterLogRecord) bool {
				if record.fieldString("host_idx") != wantPeer {
					return false
				}
				return record.Message == "peer link established" ||
					record.Message == "peer link up" ||
					record.eventName() == "peer link established" ||
					record.eventName() == "peer link up"
			}); err != nil {
				t.Fatalf("%s: %v\n%s", label, err, sup.dumpLogs())
			}
		}
	}
}

// lifecycleWaitSelfIsolateComplete waits for one host's structured
// self_isolate completion record after a restart.
func lifecycleWaitSelfIsolateComplete(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	hostIndex int,
	baseline int,
	label string,
) clusterLogRecord {
	t.Helper()
	ctx, cancel := context.WithDeadline(
		context.Background(),
		time.Now().Add(cfg.silenceWindow()+cfg.isolationWindow()),
	)
	defer cancel()
	record, err := sup.hosts[hostIndex].logs.waitForRecord(
		ctx, baseline, label,
		func(r clusterLogRecord) bool {
			return clusterLogRecordMatchesEvent(r, clusterLogEventSelfIsolateComplete) &&
				r.fieldString("lost_host_id") == strconv.Itoa(hostIndex)
		},
	)
	if err != nil {
		t.Fatalf("%s: %v\n%s", label, err, sup.dumpLogs())
	}
	if record.fieldString("outcome") != "applied" ||
		record.fieldString("restart_phase") != "operational" {
		t.Fatalf("%s: unexpected completion record %+v", label, record.Fields)
	}
	return record
}

// lifecycleWaitStableEvent waits for one stable lifecycle event on a host and
// asserts the complete stable field contract from designs/isolation-full.md.
func lifecycleWaitStableEvent(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	hostIndex int,
	baseline int,
	event string,
	phase string,
	outcome string,
	label string,
	extra func(clusterLogRecord) bool,
) clusterLogRecord {
	t.Helper()
	ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(cfg.silenceWindow()))
	defer cancel()
	record, err := sup.hosts[hostIndex].logs.waitForRecord(
		ctx, baseline, label,
		func(r clusterLogRecord) bool {
			if r.eventName() != event || !r.hasStableLifecycleFields(event) {
				return false
			}
			if r.fieldString("phase") != phase || r.fieldString("outcome") != outcome {
				return false
			}
			return extra == nil || extra(r)
		},
	)
	if err != nil {
		t.Fatalf("%s: %v\n%s", label, err, sup.dumpLogs())
	}
	clusterLogRequireStableLifecycle(t, record, event, phase, outcome)
	return record
}

// lifecycleSyncReplicasBeforeKill makes both survivors apply every record on
// the losing host's log before that host is killed. It creates and closes a
// short-lived sync session on the owning host and waits for each survivor's
// structured "consensus replica applied" record for the close (LogOpTag value
// 4, src/state.zig), which can only be applied after all earlier records on
// the same log. Closing the sync session leaves no extra active or queued
// session for the capture chain to move.
func lifecycleSyncReplicasBeforeKill(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	creator SessionCreator,
	lostHost int,
) {
	t.Helper()
	baselines := make([]int, len(sup.hosts))
	for i := range sup.hosts {
		baselines[i] = sup.hosts[i].logs.mark()
	}
	syncSession, err := creator.Create(context.Background(), acceptanceCompensatorName, []byte("lifecycle-sync-before-kill"))
	if err != nil {
		t.Fatalf("create sync session before kill: %v\n%s", err, sup.dumpLogs())
	}
	if err := syncSession.Close(context.Background()); err != nil {
		t.Fatalf("close sync session before kill: %v\n%s", err, sup.dumpLogs())
	}
	wantHost := strconv.Itoa(lostHost)
	for i := range sup.hosts {
		if i == lostHost {
			continue
		}
		label := fmt.Sprintf("%s applied replica close marker for H%d", cfg.hosts[i].name, lostHost+1)
		ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(cfg.silenceWindow()))
		_, err := sup.hosts[i].logs.waitForRecord(ctx, baselines[i], label, func(r clusterLogRecord) bool {
			return clusterLogRecordMatchesEvent(r, clusterLogEventReplicaApplyLog) &&
				r.fieldString("host_idx") == wantHost &&
				r.fieldString("kind") == "4"
		})
		cancel()
		if err != nil {
			t.Fatalf("%s: %v\n%s", label, err, sup.dumpLogs())
		}
	}
}

// lifecycleAssertSurvivorChainLogs verifies the stable author-commit and
// replica-apply lifecycle records for the survivor capture chain after a lost
// host, including the first chain command kind and count.
func lifecycleAssertSurvivorChainLogs(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	baselines []int,
	lostHost int,
	firstKind string,
	firstN string,
) {
	t.Helper()
	survivors := make([]int, 0, len(sup.hosts)-1)
	for i := range sup.hosts {
		if i != lostHost {
			survivors = append(survivors, i)
		}
	}
	if len(survivors) != 2 {
		t.Fatalf("expected two survivors for 3-host isolation, got %v", survivors)
	}
	author := survivors[0]
	replica := survivors[1]
	wantLost := strconv.Itoa(lostHost)
	wantEpoch := "0"

	common := func(r clusterLogRecord) bool {
		return r.fieldString("lost_host_id") == wantLost && r.fieldString("epoch") == wantEpoch
	}
	startAuthor := lifecycleWaitStableEvent(
		t, cfg, sup, author, baselines[author],
		"isolation_start", "commit", "applied",
		fmt.Sprintf("%s isolated commit", cfg.hosts[author].name), common,
	)
	if startAuthor.fieldString("cutoff") == "" || startAuthor.fieldString("point_host") == "" ||
		startAuthor.fieldString("point_slice") == "" {
		t.Fatalf("isolation_start commit missing cutoff/point fields: %+v", startAuthor.Fields)
	}
	startReplica := lifecycleWaitStableEvent(
		t, cfg, sup, replica, baselines[replica],
		"isolation_start", "apply", "applied",
		fmt.Sprintf("%s isolated apply", cfg.hosts[replica].name), common,
	)
	if startReplica.fieldString("cutoff") != startAuthor.fieldString("cutoff") {
		t.Fatalf(
			"replica isolation_start cutoff = %q, want author %q",
			startReplica.fieldString("cutoff"), startAuthor.fieldString("cutoff"),
		)
	}

	stepPoint := func(r clusterLogRecord) bool {
		return common(r) && r.fieldString("kind") == firstKind && r.fieldString("n") == firstN
	}
	stepAuthor := lifecycleWaitStableEvent(
		t, cfg, sup, author, baselines[author],
		"isolation_capture_step", "commit", "applied",
		fmt.Sprintf("%s %s commit", cfg.hosts[author].name, firstKind), stepPoint,
	)
	stepReplica := lifecycleWaitStableEvent(
		t, cfg, sup, replica, baselines[replica],
		"isolation_capture_step", "apply", "applied",
		fmt.Sprintf("%s %s apply", cfg.hosts[replica].name, firstKind), stepPoint,
	)
	if stepAuthor.fieldString("point_host") != strconv.Itoa(author) ||
		stepReplica.fieldString("point_host") != strconv.Itoa(author) ||
		stepAuthor.fieldString("point_slice") == "" ||
		stepReplica.fieldString("point_slice") == "" {
		t.Fatalf(
			"capture step point fields author=%+v replica=%+v",
			stepAuthor.Fields, stepReplica.Fields,
		)
	}

	finishPoint := func(r clusterLogRecord) bool { return common(r) }
	finishAuthor := lifecycleWaitStableEvent(
		t, cfg, sup, author, baselines[author],
		"isolation_capture_finish", "commit", "applied",
		fmt.Sprintf("%s capture_finish commit", cfg.hosts[author].name), finishPoint,
	)
	finishReplica := lifecycleWaitStableEvent(
		t, cfg, sup, replica, baselines[replica],
		"isolation_capture_finish", "apply", "applied",
		fmt.Sprintf("%s capture_finish apply", cfg.hosts[replica].name), finishPoint,
	)
	if finishAuthor.fieldString("kind") != "capture_finish" ||
		finishAuthor.fieldString("n") != "0" ||
		finishReplica.fieldString("kind") != "capture_finish" ||
		finishReplica.fieldString("n") != "0" {
		t.Fatalf(
			"capture_finish fields author=%+v replica=%+v",
			finishAuthor.Fields, finishReplica.Fields,
		)
	}

	for _, hostIndex := range survivors {
		lifecycleWaitStableEvent(
			t, cfg, sup, hostIndex, baselines[hostIndex],
			"isolation_finish", "apply", "applied",
			fmt.Sprintf("%s isolation_finish apply", cfg.hosts[hostIndex].name), common,
		)
	}
}

// lifecycleStartCluster generates and validates the three-host configs with
// the listener address as the compensator endpoint, starts the shard, and
// waits for the three-host consensus links to come up.
func lifecycleStartCluster(t *testing.T, listener Listener) (*clusterConfig, *clusterSupervisor) {
	t.Helper()
	cfg := generateClusterConfigsWith(t, clusterConfigOptions{
		compensatorAddrs:     []string{lifecycleCompensatorAddress(listener)},
		inflightTimeoutTicks: lifecycleInflightTimeoutTicks,
	})
	sup := startCluster(t, cfg)
	lifecycleWaitPeerLinks(t, cfg, sup)
	return cfg, sup
}

func lifecycleConnectCreator(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	hostIndex int,
) SessionCreator {
	t.Helper()
	endpoint := cfg.hosts[hostIndex].endpoint
	creator, err := NewClientManager().Connect(context.Background(), ConnectOptions{Runtime: cfg.runtimeConfig()}, endpoint, nil)
	if err != nil {
		t.Fatalf(
			"connect creator to %s (%s:%d): %v\n%s",
			cfg.hosts[hostIndex].name, endpoint.Host, endpoint.Port, err, sup.dumpLogs(),
		)
	}
	t.Cleanup(func() {
		_ = creator.Close(context.Background())
	})
	return creator
}

func lifecycleAwaitDelivery(
	t *testing.T,
	sup *clusterSupervisor,
	deliveries <-chan acceptanceDelivery,
	errs <-chan error,
	timeout time.Duration,
	label string,
) acceptanceDelivery {
	t.Helper()
	if timeout <= 0 {
		t.Fatalf("%s: non-positive delivery deadline %s\n%s", label, timeout, sup.dumpLogs())
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case delivery := <-deliveries:
		return delivery
	case <-timer.C:
		t.Fatalf(
			"%s: no compensation delivery within %s\nlistener errors: %v\n%s",
			label, timeout, acceptanceDrainErrors(errs), sup.dumpLogs(),
		)
		return acceptanceDelivery{}
	}
}

// lifecycleAssertNoDeliveryBefore is the config-derived lower-bound assertion
// for scenarios that distinguish a path from an earlier delivery trigger.
func lifecycleAssertNoDeliveryBefore(
	t *testing.T,
	deliveries <-chan acceptanceDelivery,
	window time.Duration,
	label string,
) {
	t.Helper()
	if window <= 0 {
		return
	}
	timer := time.NewTimer(window)
	defer timer.Stop()
	select {
	case delivery := <-deliveries:
		t.Fatalf(
			"%s: delivery arrived before the configured lower bound %s: original=%x repeats=%d",
			label, window, delivery.session.OriginalID(), delivery.repeats,
		)
	case <-timer.C:
	}
}

// TestSessionLifecycleRepeatRepeatClose covers Phase 4 scenario 1: the first
// delivery carries the original id and repeats 0, a client Repeat from the
// completed delivery queues with attempted=false (so retry_count/Repeats do
// not grow), and the second delivery repeats the same metadata until Close.
func TestSessionLifecycleRepeatRepeatClose(t *testing.T) {
	listener, deliveries, errs := startLifecycleListener(t)
	cfg, sup := lifecycleStartCluster(t, listener)
	creator := lifecycleConnectCreator(t, cfg, sup, 0)

	createChunk := []byte("repeat-repeat-close-create-chunk")
	appendChunk := []byte("repeat-repeat-close-append-chunk")

	session, err := creator.Create(context.Background(), acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session: %v\n%s", err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if got := session.Repeats(); got != 0 {
		t.Fatalf("created session Repeats = %d, want 0", got)
	}
	if err := session.Append(context.Background(), appendChunk); err != nil {
		t.Fatalf("append chunk: %v\n%s", err, sup.dumpLogs())
	}

	const repeatDelayS uint32 = 1
	if err := session.Repeat(context.Background(), repeatDelayS); err != nil {
		t.Fatalf("repeat session: %v\n%s", err, sup.dumpLogs())
	}

	// The first delivery needs a fresh reverse connection, so the reverse-dial
	// address request may add one compensator_delay before the compensate record.
	repeatTimeout := time.Duration(repeatDelayS)*time.Second +
		cfg.compensationDueBound() + cfg.compensatorDelay()
	first := lifecycleAwaitDelivery(t, sup, deliveries, errs, repeatTimeout, "first delivery")
	acceptanceVerifyDelivery(
		t, first, acceptanceCompensatorName, originalID, 0, createChunk, appendChunk,
	)
	if first.repeats != 0 || first.session.Repeats() != 0 {
		t.Fatalf(
			"first delivery repeats = %d / session %d, want 0: an active-session Repeat queues with attempted=false",
			first.repeats, first.session.Repeats(),
		)
	}

	// A completed delivery is active again. A client Repeat queues it with
	// attempted=false, so retry_count and the delivered Repeats must not grow.
	if err := first.session.Repeat(context.Background(), repeatDelayS); err != nil {
		t.Fatalf("repeat delivered session: %v\n%s", err, sup.dumpLogs())
	}

	second := lifecycleAwaitDelivery(t, sup, deliveries, errs, repeatTimeout, "second delivery")
	acceptanceVerifyDelivery(
		t, second, acceptanceCompensatorName, originalID, first.repeats, createChunk, appendChunk,
	)
	if second.session.OriginalID() != first.session.OriginalID() {
		t.Fatalf(
			"second delivery OriginalID = %x, want the same original %x",
			second.session.OriginalID(), first.session.OriginalID(),
		)
	}
	if second.repeats != first.repeats || second.session.Repeats() != first.session.Repeats() {
		t.Fatalf(
			"second delivery repeats = %d / session %d, want unchanged %d / %d: client Repeat must queue with attempted=false",
			second.repeats, second.session.Repeats(), first.repeats, first.session.Repeats(),
		)
	}

	if err := second.session.Close(context.Background()); err != nil {
		t.Fatalf("close second delivered session: %v\n%s", err, sup.dumpLogs())
	}

	assertSilenceWindowNoDelivery(t, cfg, deliveries, func() string {
		return sup.dumpLogs()
	})
}

// TestSessionLifecycleSuccessfulClose covers Phase 4 scenario 2: a session
// finished with Close is deleted without compensation.
func TestSessionLifecycleSuccessfulClose(t *testing.T) {
	listener, deliveries, _ := startLifecycleListener(t)
	cfg, sup := lifecycleStartCluster(t, listener)
	creator := lifecycleConnectCreator(t, cfg, sup, 0)

	session, err := creator.Create(context.Background(), acceptanceCompensatorName, []byte("successful-close-create"))
	if err != nil {
		t.Fatalf("create session: %v\n%s", err, sup.dumpLogs())
	}
	if err := session.Append(context.Background(), []byte("successful-close-append")); err != nil {
		t.Fatalf("append chunk: %v\n%s", err, sup.dumpLogs())
	}
	if err := session.Close(context.Background()); err != nil {
		t.Fatalf("close session: %v\n%s", err, sup.dumpLogs())
	}

	assertSilenceWindowNoDelivery(t, cfg, deliveries, func() string {
		return sup.dumpLogs()
	})
}

// TestSessionLifecycleSilenceWithoutClosing covers Phase 4 scenario 3: a raw
// creator connection drives a session and then stays open and silent. The
// session expires only after shard_pulse_timeout and is delivered after the
// configured compensation delay plus the ticker bound.
func TestSessionLifecycleSilenceWithoutClosing(t *testing.T) {
	listener, _, _ := startLifecycleListener(t)
	cfg, sup := lifecycleStartCluster(t, listener)
	endpoint := cfg.hosts[0].endpoint

	// A live direct compensator connection on H1 makes the queued session
	// deliverable as soon as its compensation delay expires, without adding
	// the reverse-dial compensator_delay to the expected bound.
	deliveries := make(chan acceptanceDelivery, lifecycleDeliveryBuffer)
	errs := make(chan error, 64)
	compensator, err := NewClientManager().Connect(context.Background(), ConnectOptions{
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
			select {
			case errs <- err:
			default:
			}
		},
	}, endpoint, nil)
	if err != nil {
		t.Fatalf("connect direct compensator to %s: %v\n%s", cfg.hosts[0].name, err, sup.dumpLogs())
	}
	t.Cleanup(func() {
		_ = compensator.Close(context.Background())
	})

	address := net.JoinHostPort(endpoint.Host, strconv.Itoa(int(endpoint.Port)))
	ctx, cancel := context.WithTimeout(context.Background(), cfg.silenceWindow())
	defer cancel()

	raw, err := wiretest.DialCreator(ctx, address, wiretest.DialOptions{
		ClientPingTimeoutS:   uint64(cfg.timing.clientPingTimeoutS),
		ClientPulseRefreshMs: uint64(cfg.timing.clientPulseRefreshMs),
	})
	if err != nil {
		t.Fatalf("dial raw creator to %s: %v\n%s", address, err, sup.dumpLogs())
	}
	t.Cleanup(func() {
		_ = raw.CloseRaw()
	})

	createChunk := []byte("silence-without-closing-create-chunk")
	appendChunk := []byte("silence-without-closing-append-chunk")

	rawID, err := raw.Create(ctx, acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("raw create session: %v\n%s", err, sup.dumpLogs())
	}
	if err := raw.Append(ctx, rawID, appendChunk); err != nil {
		t.Fatalf("raw append chunk: %v\n%s", err, sup.dumpLogs())
	}
	// The raw connection sends nothing more from here, so the session pulse
	// expires after shard_pulse_timeout.
	lastActivity := time.Now()

	lowerBound := cfg.timing.shardPulseTimeout - cfg.deadlineMargin()
	lifecycleAssertNoDeliveryBefore(t, deliveries, lowerBound, "silence without closing")

	upperBound := cfg.timing.shardPulseTimeout +
		cfg.timing.compensationDelay +
		cfg.compensationTickerPeriod() +
		cfg.deadlineMargin()
	remaining := time.Until(lastActivity.Add(upperBound))
	delivery := lifecycleAwaitDelivery(
		t, sup, deliveries, errs, remaining,
		"delivery after pulse expiry and compensation delay",
	)
	arrived := time.Now()
	if arrived.Before(lastActivity.Add(lowerBound)) {
		t.Fatalf(
			"delivery arrived %s after last activity, want not before %s",
			arrived.Sub(lastActivity), lowerBound,
		)
	}
	if arrived.After(lastActivity.Add(upperBound)) {
		t.Fatalf(
			"delivery arrived %s after last activity, want by %s",
			arrived.Sub(lastActivity), upperBound,
		)
	}

	acceptanceVerifyDelivery(
		t, delivery, acceptanceCompensatorName, U128(rawID), 0, createChunk, appendChunk,
	)
	if err := delivery.session.Close(context.Background()); err != nil {
		t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
	}
}

// TestSessionLifecycleConnectionDrop covers Phase 4 scenario 4: closing the
// creator connection queues its active sessions with attempted=false and due
// now+compensation_delay, and a fresh shard-initiated reverse connection
// delivers them well before shard_pulse_timeout.
func TestSessionLifecycleConnectionDrop(t *testing.T) {
	listener, deliveries, errs := startLifecycleListener(t)
	cfg, sup := lifecycleStartCluster(t, listener)
	creator := lifecycleConnectCreator(t, cfg, sup, 0)

	createChunk := []byte("connection-drop-create-chunk")
	appendChunk := []byte("connection-drop-append-chunk")

	session, err := creator.Create(context.Background(), acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session: %v\n%s", err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if err := session.Append(context.Background(), appendChunk); err != nil {
		t.Fatalf("append chunk: %v\n%s", err, sup.dumpLogs())
	}

	if err := creator.Close(context.Background()); err != nil {
		t.Fatalf("close creator connection: %v\n%s", err, sup.dumpLogs())
	}
	closedAt := time.Now()

	lowerBound := cfg.timing.compensationDelay - cfg.deadlineMargin()
	lifecycleAssertNoDeliveryBefore(t, deliveries, lowerBound, "connection drop")

	upperBound := cfg.timing.shardPulseTimeout - cfg.deadlineMargin()
	remaining := time.Until(closedAt.Add(upperBound))
	delivery := lifecycleAwaitDelivery(
		t, sup, deliveries, errs, remaining,
		"reverse delivery after connection drop",
	)
	arrived := time.Now()
	if arrived.After(closedAt.Add(upperBound)) {
		t.Fatalf(
			"delivery arrived %s after connection close, want before shard_pulse_timeout bound %s",
			arrived.Sub(closedAt), upperBound,
		)
	}

	acceptanceVerifyDelivery(
		t, delivery, acceptanceCompensatorName, originalID, 0, createChunk, appendChunk,
	)
	if delivery.repeats != 0 || delivery.session.Repeats() != 0 {
		t.Fatalf(
			"connection-drop delivery repeats = %d / session %d, want 0: connection loss queues with attempted=false",
			delivery.repeats, delivery.session.Repeats(),
		)
	}

	if err := delivery.session.Close(context.Background()); err != nil {
		t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
	}
}

// TestSessionLifecycleKillOwningHost covers Phase 4 scenario 5: a session is
// active on H1, H1 is SIGKILLed, and the surviving H2/H3 hosts isolate it,
// drive capture through capture_finish, and deliver the same OriginalID and
// stored chunks. Synchronization uses the stable structured lifecycle events
// on the author and replica and waits for a protocol-visible replica apply
// marker before the kill; no fixed sleep is used.
func TestSessionLifecycleKillOwningHost(t *testing.T) {
	listener, deliveries, errs := startLifecycleListener(t)
	cfg, sup := lifecycleStartCluster(t, listener)

	const lostHost = 0
	creator := lifecycleConnectCreator(t, cfg, sup, lostHost)

	createChunk := []byte("kill-owning-host-create-chunk")
	appendChunk := []byte("kill-owning-host-append-chunk")
	session, err := creator.Create(context.Background(), acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session on %s: %v\n%s", cfg.hosts[lostHost].name, err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if err := session.Append(context.Background(), appendChunk); err != nil {
		t.Fatalf("append chunk on %s: %v\n%s", cfg.hosts[lostHost].name, err, sup.dumpLogs())
	}

	lifecycleSyncReplicasBeforeKill(t, cfg, sup, creator, lostHost)

	baselines := make([]int, len(sup.hosts))
	for i := range sup.hosts {
		baselines[i] = sup.hosts[i].logs.mark()
	}
	sup.kill(t, lostHost)
	lifecycleAssertSurvivorChainLogs(t, cfg, sup, baselines, lostHost, "capture", "1")

	timeout := cfg.compensationDueBound() + cfg.compensatorDelay() + cfg.deadlineMargin()
	delivery := lifecycleAwaitDelivery(
		t, sup, deliveries, errs, timeout,
		"delivery after kill owning host capture",
	)
	acceptanceVerifyDelivery(
		t, delivery, acceptanceCompensatorName, originalID, 0, createChunk, appendChunk,
	)
	if err := delivery.session.Close(context.Background()); err != nil {
		t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
	}
}

// TestSessionLifecycleKillAndRestartWholeShard covers Phase 4 scenario 6:
// an active session survives SIGKILL of the whole shard and restart with the
// same state and paths, delivering the same OriginalID and payload from the
// recovered consensus WAL state.
func TestSessionLifecycleKillAndRestartWholeShard(t *testing.T) {
	listener, deliveries, errs := startLifecycleListener(t)
	cfg, sup := lifecycleStartCluster(t, listener)

	const ownerHost = 0
	creator := lifecycleConnectCreator(t, cfg, sup, ownerHost)
	createChunk := []byte("whole-shard-restart-create-chunk")
	appendChunk := []byte("whole-shard-restart-append-chunk")

	session, err := creator.Create(context.Background(), acceptanceCompensatorName, createChunk)
	if err != nil {
		t.Fatalf("create session on H1: %v\n%s", err, sup.dumpLogs())
	}
	originalID := session.OriginalID()
	if err := session.Append(context.Background(), appendChunk); err != nil {
		t.Fatalf("append chunk on H1: %v\n%s", err, sup.dumpLogs())
	}
	lifecycleSyncReplicasBeforeKill(t, cfg, sup, creator, ownerHost)

	sup.killShard(t)
	baselines := make([]int, len(sup.hosts))
	for i := range sup.hosts {
		baselines[i] = sup.hosts[i].logs.mark()
	}
	for i := range sup.hosts {
		sup.restart(t, i)
	}
	lifecycleWaitPeerLinksFrom(t, cfg, sup, baselines)

	lifecycleWaitSelfIsolateComplete(
		t, cfg, sup, ownerHost, baselines[ownerHost],
		"H1 self_isolate completion after whole shard restart",
	)

	delivery := lifecycleAwaitDelivery(
		t, sup, deliveries, errs, cfg.silenceWindow(),
		"compensation delivery after whole shard restart",
	)
	acceptanceVerifyDelivery(
		t, delivery, acceptanceCompensatorName, originalID, 0, createChunk, appendChunk,
	)
	if err := delivery.session.Close(context.Background()); err != nil {
		t.Fatalf("close delivered session: %v\n%s", err, sup.dumpLogs())
	}
	assertSilenceWindowNoDelivery(t, cfg, deliveries, func() string {
		return sup.dumpLogs()
	})
}
