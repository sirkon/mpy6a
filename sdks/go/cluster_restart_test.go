//go:build acceptance

package mpy6a

import (
	"context"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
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
