//go:build acceptance

package mpy6a

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// appendUvarint appends one unsigned varint in the production snapshot/WAL
// encoding.
func appendUvarint(dst []byte, v uint64) []byte {
	var buf [binary.MaxVarintLen64]byte
	n := binary.PutUvarint(buf[:], v)
	return append(dst, buf[:n]...)
}

// clusterSeedRestartSnapshot writes a valid production snapshot/registry/WAL
// pair for one host pair containing one active old-epoch session. This seeds
// the durable prior state that production startup consumes; it adds no
// production test hook and keeps the on-disk format unchanged.
func clusterSeedRestartSnapshot(
	t *testing.T,
	cfg *clusterConfig,
	hostIndex int,
	tag uint64,
	sessionID U128,
	compensator string,
	chunks ...[]byte,
) {
	t.Helper()
	host := cfg.hosts[hostIndex]
	dir := host.snapshotDir
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatalf("seed restart snapshot: mkdir %s: %v", dir, err)
	}

	var stored []byte
	for _, chunk := range chunks {
		stored = appendUvarint(stored, uint64(len(chunk)))
		stored = append(stored, chunk...)
	}

	var sessionData []byte
	sessionData = append(sessionData, sessionID[:]...)
	sessionData = appendUvarint(sessionData, uint64(len(compensator)))
	sessionData = append(sessionData, compensator...)
	sessionData = binary.LittleEndian.AppendUint32(sessionData, 0)
	sessionData = appendUvarint(sessionData, uint64(len(stored)))
	sessionData = append(sessionData, stored...)

	var snapshot []byte
	snapshot = binary.LittleEndian.AppendUint16(snapshot, 1) // SNAPSHOT_VERSION
	snapshot = appendUvarint(snapshot, 1)                    // session count
	snapshot = append(snapshot, sessionID[:]...)             // session key
	snapshot = appendUvarint(snapshot, uint64(len(sessionData)))
	snapshot = append(snapshot, sessionData...)
	snapshot = appendUvarint(snapshot, 0) // replay queue count
	snapshot = appendUvarint(snapshot, 1) // order count
	snapshot = append(snapshot, sessionID[:]...)
	snapshot = append(snapshot, make([]byte, 16)...)   // terminal slice
	snapshot = appendUvarint(snapshot, 0)              // isolation registry count
	snapshot = appendUvarint(snapshot, 0)              // chain count
	snapshot = append(snapshot, make([]byte, 3*16)...) // applied horizons F=3
	snapshot = appendUvarint(snapshot, 0)              // base count

	tagHex := fmt.Sprintf("%032x", tag)
	snapshotPath := filepath.Join(dir, fmt.Sprintf("snapshot.%d.0.%s", host.hostIndex, tagHex))
	walPath := filepath.Join(dir, fmt.Sprintf("wal.%d.0.%s", host.hostIndex, tagHex))
	if err := os.WriteFile(snapshotPath, snapshot, 0o600); err != nil {
		t.Fatalf("seed restart snapshot: write %s: %v", snapshotPath, err)
	}
	wal, err := os.OpenFile(walPath, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		t.Fatalf("seed restart snapshot: create WAL %s: %v", walPath, err)
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("seed restart snapshot: close WAL %s: %v", walPath, err)
	}
	registryLine := fmt.Sprintf(
		"{\"host_idx\":%d,\"snapshot_path\":%q,\"wal_path\":%q,\"state\":%d}\n",
		host.hostIndex, snapshotPath, walPath, tag,
	)
	registryPath := filepath.Join(dir, "registry.jsonl")
	if err := os.WriteFile(registryPath, []byte(registryLine), 0o600); err != nil {
		t.Fatalf("seed restart snapshot: write registry %s: %v", registryPath, err)
	}
}

// lifecycleWaitReplicaAppliedPosition waits until both configured survivors
// have applied the source host's log through the given position, proving the
// source log tail the restarted host must align with. Deadlines derive from
// the generated config.
func lifecycleWaitReplicaAppliedPosition(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	sourceHost int,
	position int,
	baselines []int,
) {
	t.Helper()
	wantHost := strconv.Itoa(sourceHost)
	wantPosition := strconv.Itoa(position)
	for i := range sup.hosts {
		if i == sourceHost {
			continue
		}
		label := fmt.Sprintf(
			"%s applied replica of H%d through position %d",
			cfg.hosts[i].name, sourceHost+1, position,
		)
		ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(cfg.silenceWindow()))
		_, err := sup.hosts[i].logs.waitForRecord(ctx, baselines[i], label, func(r clusterLogRecord) bool {
			return clusterLogRecordMatchesEvent(r, clusterLogEventReplicaApplyLog) &&
				r.fieldString("host_idx") == wantHost &&
				r.fieldString("position") == wantPosition
		})
		cancel()
		if err != nil {
			t.Fatalf("%s: %v\n%s", label, err, sup.dumpLogs())
		}
	}
}

type clusterRegistryLine struct {
	HostIdx      int         `json:"host_idx"`
	SnapshotPath string      `json:"snapshot_path"`
	WalPath      string      `json:"wal_path"`
	State        json.Number `json:"state"`
}

// clusterReadRegistryHost returns the last committed registry line for host
// from one index directory. A missing registry is an empty answer; a malformed
// line is an error because rewriteRegistry publishes whole renamed files.
func clusterReadRegistryHost(path string, host int) (clusterRegistryLine, bool, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return clusterRegistryLine{}, false, nil
		}
		return clusterRegistryLine{}, false, err
	}
	var last clusterRegistryLine
	found := false
	for _, raw := range strings.Split(string(data), "\n") {
		line := strings.TrimSpace(raw)
		if line == "" {
			continue
		}
		dec := json.NewDecoder(strings.NewReader(line))
		dec.UseNumber()
		var entry clusterRegistryLine
		if err := dec.Decode(&entry); err != nil {
			return clusterRegistryLine{}, false, fmt.Errorf("decode registry line %q: %w", line, err)
		}
		if entry.HostIdx == host {
			last = entry
			found = true
		}
	}
	return last, found, nil
}

// clusterWaitHostSnapshot waits until hostIndex publishes a committed snapshot
// registry line for logHost with the requested state (or any nonzero state when
// wantState is empty), with both the snapshot and WAL files present.
func clusterWaitHostSnapshot(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	hostIndex int,
	logHost int,
	wantState string,
) clusterRegistryLine {
	t.Helper()
	registryPath := filepath.Join(cfg.hosts[hostIndex].snapshotDir, "registry.jsonl")
	deadline := time.Now().Add(cfg.snapshotWaitBound() + cfg.silenceWindow())
	for {
		entry, ok, err := clusterReadRegistryHost(registryPath, logHost)
		if err != nil {
			t.Fatalf(
				"%s registry %s: %v\n%s",
				cfg.hosts[hostIndex].name, registryPath, err, sup.dumpLogs(),
			)
		}
		if ok {
			state := entry.State.String()
			want := wantState != "" && state == wantState
			anyState := wantState == "" && state != "0"
			if want || anyState {
				if snapInfo, snapErr := os.Stat(entry.SnapshotPath); snapErr == nil && snapInfo.Size() > 0 {
					if walInfo, walErr := os.Stat(entry.WalPath); walErr == nil && !walInfo.IsDir() {
						return entry
					}
				}
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf(
				"%s did not publish snapshot state %q for host %d within %s\n%s",
				cfg.hosts[hostIndex].name, wantState, logHost, cfg.snapshotWaitBound()+cfg.silenceWindow(),
				sup.dumpLogs(),
			)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// clusterWipeHostDurableState removes one stopped host's snapshot/WAL index
// directory and shared-memory battery sidecars, leaving its config and paths
// intact so restart starts cold and must catch up from peers.
func clusterWipeHostDurableState(t *testing.T, host clusterHostConfig) {
	t.Helper()
	if err := os.RemoveAll(host.snapshotDir); err != nil {
		t.Fatalf("wipe %s snapshot dir %s: %v", host.name, host.snapshotDir, err)
	}
	if err := os.MkdirAll(host.snapshotDir, 0o700); err != nil {
		t.Fatalf("recreate %s snapshot dir %s: %v", host.name, host.snapshotDir, err)
	}
	acceptanceRemoveShm(host.shmPath)
}

func clusterWaitCatchUpCompleted(
	t *testing.T,
	cfg *clusterConfig,
	sup *clusterSupervisor,
	hostIndex int,
	baseline int,
	logHost int,
	wantState string,
) clusterLogRecord {
	t.Helper()
	ctx, cancel := context.WithDeadline(
		context.Background(), time.Now().Add(cfg.silenceWindow()+cfg.snapshotWaitBound()),
	)
	defer cancel()
	label := fmt.Sprintf(
		"%s catch_up_completed for H%d via snapshot",
		cfg.hosts[hostIndex].name, logHost+1,
	)
	wantLogHost := strconv.Itoa(logHost)
	record, err := sup.hosts[hostIndex].logs.waitForRecord(
		ctx, baseline, label,
		func(r clusterLogRecord) bool {
			event := r.eventName()
			if event != "catch_up_completed" && r.Message != "catch_up_completed" {
				return false
			}
			return r.fieldString("log_host_id") == wantLogHost &&
				r.fieldString("outcome") == "caught_up" &&
				r.fieldString("from_state_id") == "0" &&
				r.fieldString("to_state_id") == wantState
		},
	)
	if err != nil {
		t.Fatalf("%s: %v\n%s", label, err, sup.dumpLogs())
	}
	return record
}

// TestClusterRestartLaggingHostCatchesUpThroughSnapshot covers the Phase 8 Go
// acceptance path: H1 is stopped and restarted with a cold durable state while
// H2/H3 hold a committed snapshot of H1's log above the 1 MiB size barrier.
// H1 must receive that snapshot over the peer transport (OP_DELIVER_SNAPSHOT),
// durably adopt it, install the same state/log horizon, and report the
// snapshot bytes through the existing catch_up_completed event.
func TestClusterRestartLaggingHostCatchesUpThroughSnapshot(t *testing.T) {
	const hostIndex = 0
	const logHost = 0
	const overwriteOps = 360
	const payloadLen = 3400

	cfg := generateClusterConfigsWith(t, clusterConfigOptions{
		timing: clusterTiming{
			isolationWindow: 10 * time.Second,
		},
		compensatorAddrs:     []string{compensationUnusedCompensatorAddr},
		inflightTimeoutTicks: lifecycleInflightTimeoutTicks,
		snapshotInterval:     5 * time.Second,
		snapshotBarrierMiB:   1,
		sessionMaxBytes:      16384,
	})
	sup := startCluster(t, cfg)
	lifecycleWaitPeerLinks(t, cfg, sup)
	creator := lifecycleConnectCreator(t, cfg, sup, hostIndex)

	payload := bytes.Repeat([]byte("snapshot-catchup-"), 300)[:payloadLen]
	session, err := creator.Create(context.Background(), acceptanceCompensatorName, payload)
	if err != nil {
		t.Fatalf("create snapshot-catchup session: %v\n%s", err, sup.dumpLogs())
	}
	for op := 1; op <= overwriteOps; op++ {
		if err := session.Overwrite(context.Background(), payload); err != nil {
			t.Fatalf("snapshot-catchup overwrite %d: %v\n%s", op, err, sup.dumpLogs())
		}
	}
	if err := session.Close(context.Background()); err != nil {
		t.Fatalf("close snapshot-catchup session: %v\n%s", err, sup.dumpLogs())
	}
	// Wait until both survivors have applied every record through a final
	// close marker: the next periodic snapshot tick then tags the final state
	// and its new tagged WAL stays empty.
	lifecycleSyncReplicasBeforeKill(t, cfg, sup, creator, hostIndex)

	peer1 := clusterWaitHostSnapshot(t, cfg, sup, 1, logHost, "")
	snapshotState := peer1.State.String()
	peer2 := clusterWaitHostSnapshot(t, cfg, sup, 2, logHost, snapshotState)
	if peer2.State.String() != snapshotState {
		t.Fatalf(
			"peer snapshots disagree: H2 state %s, H3 state %s",
			snapshotState, peer2.State.String(),
		)
	}
	for i, peer := range []int{1, 2} {
		_ = i
		entry := peer1
		if peer == 1 {
			entry = peer2
		}
		walInfo, err := os.Stat(entry.WalPath)
		if err != nil {
			t.Fatalf("measure %s snapshot WAL %s: %v", cfg.hosts[peer].name, entry.WalPath, err)
		}
		if walInfo.Size() != 0 {
			t.Fatalf(
				"%s snapshot at state %s did not cover the final log horizon: WAL %s has %d bytes",
				cfg.hosts[peer].name, snapshotState, entry.WalPath, walInfo.Size(),
			)
		}
	}

	// Restart H1 without its durable state: its only path to the snapshot
	// state is peer delivery plus adoption.
	sup.kill(t, hostIndex)
	clusterWipeHostDurableState(t, cfg.hosts[hostIndex])
	restartBaselines := make([]int, len(sup.hosts))
	for i := range sup.hosts {
		restartBaselines[i] = sup.hosts[i].logs.mark()
	}
	sup.restart(t, hostIndex)
	// Only the restarted host opens new links; the survivors' peer link
	// between each other stayed up and emitted no post-baseline record.
	linkCtx, cancelLinks := context.WithDeadline(
		context.Background(), time.Now().Add(cfg.silenceWindow()),
	)
	for peer := 0; peer < len(sup.hosts); peer++ {
		if peer == hostIndex {
			continue
		}
		wantPeer := strconv.Itoa(peer)
		label := fmt.Sprintf("H1 re-established peer link to H%d", peer+1)
		if _, err := sup.hosts[hostIndex].logs.waitForRecord(
			linkCtx, restartBaselines[hostIndex], label,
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

	adopted := clusterWaitHostSnapshot(t, cfg, sup, hostIndex, logHost, snapshotState)
	if adopted.State.String() != snapshotState {
		t.Fatalf("H1 adopted state %s, want %s", adopted.State.String(), snapshotState)
	}
	if !strings.HasPrefix(adopted.SnapshotPath, cfg.hosts[hostIndex].snapshotDir) ||
		!strings.HasPrefix(adopted.WalPath, cfg.hosts[hostIndex].snapshotDir) {
		t.Fatalf(
			"H1 adopted snapshot paths are not local: snapshot=%q wal=%q dir=%q",
			adopted.SnapshotPath, adopted.WalPath, cfg.hosts[hostIndex].snapshotDir,
		)
	}
	adoptedSnapInfo, err := os.Stat(adopted.SnapshotPath)
	if err != nil {
		t.Fatalf("measure H1 adopted snapshot %s: %v", adopted.SnapshotPath, err)
	}
	if adoptedSnapInfo.Size() <= 0 {
		t.Fatalf("H1 adopted snapshot %s is empty", adopted.SnapshotPath)
	}
	adoptedWalInfo, err := os.Stat(adopted.WalPath)
	if err != nil {
		t.Fatalf("measure H1 adopted WAL %s: %v", adopted.WalPath, err)
	}
	if adoptedWalInfo.Size() != 0 {
		t.Fatalf(
			"H1 adopted WAL %s has %d bytes at snapshot horizon %s, want empty base WAL",
			adopted.WalPath, adoptedWalInfo.Size(), snapshotState,
		)
	}
	// The final surviving registry lines still name the same state and log
	// horizon.
	for _, peer := range []int{1, 2} {
		entry := clusterWaitHostSnapshot(t, cfg, sup, peer, logHost, snapshotState)
		if entry.State.String() != snapshotState {
			t.Fatalf("peer H%d state changed to %s, want %s", peer+1, entry.State.String(), snapshotState)
		}
	}

	completed := clusterWaitCatchUpCompleted(
		t, cfg, sup, hostIndex, restartBaselines[hostIndex], logHost, snapshotState,
	)
	if completed.fieldString("bytes") != strconv.FormatInt(adoptedSnapInfo.Size(), 10) {
		t.Fatalf(
			"H1 catch_up_completed bytes = %q, want snapshot dump size %d: %+v",
			completed.fieldString("bytes"), adoptedSnapInfo.Size(), completed.Fields,
		)
	}
	if _, hasPhase := completed.Fields["phase"]; hasPhase {
		t.Fatalf("catch_up_completed introduced an unexpected phase field: %+v", completed.Fields)
	}
}
