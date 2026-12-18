//go:build acceptance

package mpy6a

import (
	"bytes"
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

const (
	acceptanceCompensatorName = "acceptance"
	acceptancePingTimeoutS    = 1
	acceptancePulseRefreshMs  = 250
	acceptanceShardPingS      = 3
	acceptanceShardPulseMs    = 2000
)

var acceptanceRuntime = RuntimeConfig{
	ClientPingTimeoutS:   acceptancePingTimeoutS,
	ClientPulseRefreshMs: acceptancePulseRefreshMs,
}

type acceptanceBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (b *acceptanceBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.b.Write(p)
}

func (b *acceptanceBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.b.String()
}

type acceptanceShard struct {
	bin      string
	cfgPath  string
	tempDir  string
	shmPath  string
	endpoint Endpoint
	output   *acceptanceBuffer

	cmd      *exec.Cmd
	done     chan struct{}
	waitErr  error
	stopOnce sync.Once
	stopErr  error
	shmBase  string
}

func acceptanceIsExecutable(path string) bool {
	info, err := os.Stat(path)
	if err != nil {
		return false
	}
	if info.IsDir() {
		return false
	}
	return info.Mode().Perm()&0o111 != 0
}

func acceptanceResolveBinary(t *testing.T) string {
	t.Helper()
	name := os.Getenv("MPY6A_BIN")
	if name == "" {
		name = filepath.Join("zig-out", "bin", "mpy6a")
	}
	if filepath.IsAbs(name) {
		if acceptanceIsExecutable(name) {
			return name
		}
		t.Fatalf("acceptance: MPY6A_BIN %q is not an executable file", name)
	}

	var starts []string
	if wd, err := os.Getwd(); err == nil {
		starts = append(starts, wd)
	}
	if _, file, _, ok := runtime.Caller(0); ok {
		starts = append(starts, filepath.Dir(file))
	}

	seen := make(map[string]struct{})
	var searched []string
	for _, start := range starts {
		dir := start
		for {
			candidate := filepath.Join(dir, name)
			if _, ok := seen[candidate]; !ok {
				seen[candidate] = struct{}{}
				searched = append(searched, candidate)
				if acceptanceIsExecutable(candidate) {
					return candidate
				}
			}
			parent := filepath.Dir(dir)
			if parent == dir {
				break
			}
			dir = parent
		}
	}
	t.Fatalf(
		"acceptance: mpy6a binary %q not found or not executable; set MPY6A_BIN or build it with zig build (searched: %s)",
		name, strings.Join(searched, ", "),
	)
	return ""
}

func acceptanceFreePort(t *testing.T) uint16 {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("acceptance: allocate free TCP port: %v", err)
	}
	defer ln.Close()
	addr, ok := ln.Addr().(*net.TCPAddr)
	if !ok || addr.Port <= 0 || addr.Port > 65535 {
		t.Fatalf("acceptance: unexpected listener address %v", ln.Addr())
	}
	return uint16(addr.Port)
}

func acceptanceConfigText(port uint16, listener Endpoint, walDir, shmPath string) string {
	listenerAddr := net.JoinHostPort(listener.Host, strconv.Itoa(int(listener.Port)))
	walDir = strings.ReplaceAll(walDir, `\`, `/`)
	shmPath = strings.ReplaceAll(shmPath, `\`, `/`)
	return fmt.Sprintf(`bind = "127.0.0.1"
port = %d
indexes = 1
index_cores = { 0 }
elephants = 1
host_index = 0
logging = { method = pretty { dark } pool_capacity = 1024 pool_frame_size = 512 }
queue_depth = 4096
init_timeout = 4s
shutdown_timeout = 2s
cross_task_slots = 4096
accept_backlog = 1024
pending_handoffs = 0
sqpoll_threads = 1
ring_slots_capacity = 4096
ring_ops_exponent = 12
base_interval = 1024
isolation_window_ms = 2000ms
compensation_delay = 1s
inflight_timeout_ticks = 20
client_handshake_timeout = 1s
shard_ping_timeout = %ds
shard_pulse_timeout = %dms
session_max_bytes = 16384
compensator_delay = 1s
compensator_metrics_stale = 30s
compensation_max_attempts = 0
compensation_max_retransmits = 3
compensation_ack_timeout = 1000ms
max_client_conns = 1024
compensator_dials = 64
compensators = fixed {
  %s = {
    conns = fixed { "%s" }
    policy = { yellow = { cpu = 0.5 mem = 0.5 io = 0.5 } red = { cpu = 0.7 mem = 0.7 io = 0.7 } }
    backpressure = respect_red
  }
}
wal = shmem { dir = "%s" shm = "%s" buffers = 32 hosts = 1 lba = 4KiB }
snapshots = { interval = 60s size_barrier = 256MiB slots = 8 registry_keep = 8 }
`, port, acceptanceShardPingS, acceptanceShardPulseMs, acceptanceCompensatorName, listenerAddr, walDir, shmPath)
}

func acceptanceRemoveShm(shmPath string) {
	if shmPath == "" {
		return
	}
	_ = os.Remove(shmPath)
	_ = os.Remove(shmPath + ".meta")
	_ = os.Remove(shmPath + ".meta.tmp")
	_ = os.Remove(shmPath + ".tmp")
}

const processGroupPollInterval = 10 * time.Millisecond

// processGroupAlive reports whether any process still belongs to the process
// group identified by pid. SIGKILL to a process group is asynchronous, so
// cleanup polls this instead of assuming the group disappeared with its
// leader.
func processGroupAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(-pid, 0)
	return err == nil || err == syscall.EPERM
}

func waitProcessGroupGone(pid int, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout)
	for {
		if !processGroupAlive(pid) {
			return true
		}
		if !time.Now().Before(deadline) {
			return false
		}
		time.Sleep(processGroupPollInterval)
	}
}

func (s *acceptanceShard) signal(sig syscall.Signal) {
	if s.cmd == nil || s.cmd.Process == nil {
		return
	}
	if s.cmd.SysProcAttr != nil && s.cmd.SysProcAttr.Setpgid {
		if err := syscall.Kill(-s.cmd.Process.Pid, sig); err == nil {
			return
		}
	}
	_ = s.cmd.Process.Signal(sig)
}

func (s *acceptanceShard) waitDone(timeout time.Duration) bool {
	if timeout <= 0 {
		select {
		case <-s.done:
			return true
		default:
			return false
		}
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-s.done:
		return true
	case <-timer.C:
		return false
	}
}

func (s *acceptanceShard) ensureGroupGone(pid int) error {
	if !processGroupAlive(pid) {
		return nil
	}
	_ = syscall.Kill(-pid, syscall.SIGKILL)
	if waitProcessGroupGone(pid, 5*time.Second) {
		return nil
	}
	return fmt.Errorf("process group %d still alive after SIGKILL", pid)
}

func (s *acceptanceShard) stopProcess() error {
	if s.cmd == nil || s.cmd.Process == nil {
		return nil
	}
	pid := s.cmd.Process.Pid
	if s.waitDone(0) {
		return s.ensureGroupGone(pid)
	}
	s.signal(syscall.SIGTERM)
	if s.waitDone(8 * time.Second) {
		return s.ensureGroupGone(pid)
	}
	s.signal(syscall.SIGKILL)
	if !s.waitDone(5 * time.Second) {
		_ = syscall.Kill(-pid, syscall.SIGKILL)
		if !s.waitDone(5 * time.Second) {
			return fmt.Errorf("shard process %d did not exit after SIGKILL", pid)
		}
	}
	return s.ensureGroupGone(pid)
}

func (s *acceptanceShard) stop() error {
	s.stopOnce.Do(func() {
		s.stopErr = s.stopProcess()
	})
	return s.stopErr
}

func (s *acceptanceShard) Output() string {
	return s.output.String()
}

func startAcceptanceShard(t *testing.T, listener Endpoint) *acceptanceShard {
	t.Helper()
	bin := acceptanceResolveBinary(t)

	tempDir, err := os.MkdirTemp("", "mpy6a-accept-*")
	if err != nil {
		t.Fatalf("acceptance: create temp dir: %v", err)
	}
	shmBase := "/dev/shm"
	if info, err := os.Stat(shmBase); err != nil || !info.IsDir() {
		shmBase = tempDir
	}
	shmPath := filepath.Join(shmBase, filepath.Base(tempDir)+".battery")

	var shard *acceptanceShard
	t.Cleanup(func() {
		if shard != nil {
			if err := shard.stop(); err != nil {
				t.Errorf("acceptance: stop shard: %v", err)
			}
		}
		acceptanceRemoveShm(shmPath)
		_ = os.RemoveAll(tempDir)
	})

	port := acceptanceFreePort(t)
	cfgPath := filepath.Join(tempDir, "mpy6a.cfg")
	walDir := filepath.Join(tempDir, "wal")
	cfgText := acceptanceConfigText(port, listener, walDir, shmPath)
	if err := os.WriteFile(cfgPath, []byte(cfgText), 0o600); err != nil {
		t.Fatalf("acceptance: write config %s: %v", cfgPath, err)
	}

	validateCtx, cancelValidate := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancelValidate()
	validate := exec.CommandContext(validateCtx, bin, "config", "validate", cfgPath)
	validate.Dir = tempDir
	validateOut, err := validate.CombinedOutput()
	if err != nil {
		t.Fatalf(
			"acceptance: shard config validation failed for %s: %v\noutput:\n%s\nconfig:\n%s",
			cfgPath, err, string(validateOut), cfgText,
		)
	}

	output := &acceptanceBuffer{}
	cmd := exec.Command(bin, "run", "-c", cfgPath)
	cmd.Dir = tempDir
	cmd.Stdout = output
	cmd.Stderr = output
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		t.Fatalf("acceptance: start shard %s: %v\nconfig:\n%s", bin, err, cfgText)
	}

	s := &acceptanceShard{
		bin:      bin,
		cfgPath:  cfgPath,
		tempDir:  tempDir,
		shmPath:  shmPath,
		endpoint: Endpoint{Host: "127.0.0.1", Port: port},
		output:   output,
		cmd:      cmd,
		done:     make(chan struct{}),
		shmBase:  shmBase,
	}
	shard = s
	go func() {
		s.waitErr = cmd.Wait()
		close(s.done)
	}()

	address := net.JoinHostPort("127.0.0.1", strconv.Itoa(int(port)))
	deadline := time.Now().Add(15 * time.Second)
	for {
		select {
		case <-s.done:
			t.Fatalf(
				"acceptance: shard exited during startup (%v)\nbinary: %s\nconfig:\n%s\noutput:\n%s",
				s.waitErr, bin, cfgText, output.String(),
			)
		default:
		}
		conn, err := net.DialTimeout("tcp4", address, 200*time.Millisecond)
		if err == nil {
			_ = conn.Close()
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf(
				"acceptance: shard did not start listening on %s within deadline: %v\nbinary: %s\nconfig:\n%s\noutput:\n%s",
				address, err, bin, cfgText, output.String(),
			)
		}
		time.Sleep(50 * time.Millisecond)
	}
	return s
}

func acceptanceStored(chunks ...[]byte) []byte {
	var out []byte
	for _, chunk := range chunks {
		out = appendUvarintTest(out, uint64(len(chunk)))
		out = append(out, chunk...)
	}
	return out
}

func appendUvarintTest(dst []byte, v uint64) []byte {
	for v >= 0x80 {
		dst = append(dst, byte(v)|0x80)
		v >>= 7
	}
	return append(dst, byte(v))
}

type acceptanceDelivery struct {
	compensator string
	repeats     uint64
	stored      []byte
	session     Session
}

func acceptanceStartListener(t *testing.T, deliveries chan<- acceptanceDelivery, errs chan<- error) Listener {
	t.Helper()
	opts := ListenOptions{
		Compensators: []string{acceptanceCompensatorName},
		Compensator: func(compensator string, repeats uint64, stored []byte, session Session) error {
			d := acceptanceDelivery{
				compensator: compensator,
				repeats:     repeats,
				stored:      stored,
				session:     session,
			}
			select {
			case deliveries <- d:
			default:
			}
			return nil
		},
		Runtime: acceptanceRuntime,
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
	listener, err := NewClientManager().Listen(context.Background(), opts, Endpoint{Host: "127.0.0.1", Port: 0})
	if err != nil {
		t.Fatalf("acceptance: start listener: %v", err)
	}
	t.Cleanup(func() {
		_ = listener.Close(context.Background())
	})
	return listener
}

func acceptanceConnectCreator(t *testing.T, shard *acceptanceShard) SessionCreator {
	t.Helper()
	creator, err := NewClientManager().Connect(context.Background(), ConnectOptions{Runtime: acceptanceRuntime}, shard.endpoint, nil)
	if err != nil {
		t.Fatalf("acceptance: connect creator to %+v: %v\nshard output:\n%s", shard.endpoint, err, shard.Output())
	}
	t.Cleanup(func() {
		_ = creator.Close(context.Background())
	})
	return creator
}

func acceptanceDrainErrors(errs <-chan error) []string {
	if errs == nil {
		return nil
	}
	var out []string
	for {
		select {
		case err := <-errs:
			out = append(out, err.Error())
		default:
			return out
		}
	}
}

func acceptanceAwaitDelivery(
	t *testing.T,
	deliveries <-chan acceptanceDelivery,
	errs <-chan error,
	shard *acceptanceShard,
	timeout time.Duration,
) acceptanceDelivery {
	t.Helper()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case d := <-deliveries:
		return d
	case <-timer.C:
		t.Fatalf(
			"acceptance: no compensation callback within %s\nlistener errors: %v\nshard output:\n%s",
			timeout, acceptanceDrainErrors(errs), shard.Output(),
		)
	}
	return acceptanceDelivery{}
}

func acceptanceVerifyDelivery(
	t *testing.T,
	d acceptanceDelivery,
	wantCompensator string,
	wantOriginalID U128,
	wantRepeats uint64,
	wantChunks ...[]byte,
) {
	t.Helper()
	if d.compensator != wantCompensator {
		t.Fatalf("callback compensator = %q, want %q", d.compensator, wantCompensator)
	}
	if got := d.session.OriginalID(); got != wantOriginalID {
		t.Fatalf("delivered session OriginalID = %x, want %x", got, wantOriginalID)
	}
	if d.repeats != wantRepeats {
		t.Fatalf("callback repeats = %d, want %d", d.repeats, wantRepeats)
	}
	if got := d.session.Repeats(); got != wantRepeats {
		t.Fatalf("delivered session Repeats = %d, want %d", got, wantRepeats)
	}

	wantStored := acceptanceStored(wantChunks...)
	if !bytes.Equal(d.stored, wantStored) {
		t.Fatalf(
			"delivered stored stream differs: got %d bytes, want %d bytes\ngot:  %x\nwant: %x",
			len(d.stored), len(wantStored), d.stored, wantStored,
		)
	}

	it := Chunks(d.stored)
	for i, wantChunk := range wantChunks {
		payload, ok, err := it.Next()
		if err != nil {
			t.Fatalf("Chunks.Next chunk %d: %v", i, err)
		}
		if !ok {
			t.Fatalf("Chunks ended before chunk %d (want %d bytes)", i, len(wantChunk))
		}
		if !bytes.Equal(payload, wantChunk) {
			t.Fatalf("Chunks chunk %d = %x, want %x", i, payload, wantChunk)
		}
	}
	payload, ok, err := it.Next()
	if err != nil {
		t.Fatalf("Chunks.Next after expected chunks: %v", err)
	}
	if ok {
		t.Fatalf("Chunks returned unexpected extra chunk of %d bytes: %x", len(payload), payload)
	}
	if err := it.Err(); err != nil {
		t.Fatalf("Chunks.Err = %v", err)
	}
}

func acceptanceMustCloseSession(t *testing.T, shard *acceptanceShard, session Session) {
	t.Helper()
	if err := session.Close(context.Background()); err != nil {
		t.Fatalf("close delivered session: %v\nshard output:\n%s", err, shard.Output())
	}
}

func acceptanceMustAppend(t *testing.T, shard *acceptanceShard, session Session, payload []byte) {
	t.Helper()
	if err := session.Append(context.Background(), payload); err != nil {
		t.Fatalf("append payload (%d bytes): %v\nshard output:\n%s", len(payload), err, shard.Output())
	}
}

func acceptanceMustOverwrite(t *testing.T, shard *acceptanceShard, session Session, payload []byte) {
	t.Helper()
	if err := session.Overwrite(context.Background(), payload); err != nil {
		t.Fatalf("overwrite payload (%d bytes): %v\nshard output:\n%s", len(payload), err, shard.Output())
	}
}

func TestAcceptanceRemoveShmRemovesSidecars(t *testing.T) {
	dir := t.TempDir()
	shmPath := filepath.Join(dir, "fixture.battery")
	artifacts := []string{
		shmPath,
		shmPath + ".meta",
		shmPath + ".meta.tmp",
		shmPath + ".tmp",
	}
	for _, path := range artifacts {
		if err := os.WriteFile(path, []byte("artifact"), 0o600); err != nil {
			t.Fatalf("write shm artifact %s: %v", path, err)
		}
	}
	keep := filepath.Join(dir, "unrelated")
	if err := os.WriteFile(keep, []byte("keep"), 0o600); err != nil {
		t.Fatalf("write unrelated file: %v", err)
	}

	acceptanceRemoveShm(shmPath)
	for _, path := range artifacts {
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatalf("shm artifact %s still exists after cleanup: %v", path, err)
		}
	}
	if _, err := os.Stat(keep); err != nil {
		t.Fatalf("cleanup removed unrelated file %s: %v", keep, err)
	}
}

// TestAcceptanceShardCleanupRemovesStateAndStopsGroup verifies the single-host
// acceptance shard cleanup stops the process group and removes its temp tree,
// shm battery and .meta sidecar when the owning subtest completes.
func TestAcceptanceShardCleanupRemovesStateAndStopsGroup(t *testing.T) {
	var tempDir string
	var shmPath string
	var pid int
	t.Run("run", func(t *testing.T) {
		deliveries := make(chan acceptanceDelivery, 4)
		errs := make(chan error, 32)
		listener := acceptanceStartListener(t, deliveries, errs)
		shard := startAcceptanceShard(t, listener.Addr())
		tempDir = shard.tempDir
		shmPath = shard.shmPath
		pid = shard.cmd.Process.Pid
		if _, err := os.Stat(shmPath); err != nil {
			t.Fatalf("running shard has no shm battery at %s: %v", shmPath, err)
		}
	})

	if _, err := os.Stat(tempDir); !os.IsNotExist(err) {
		t.Fatalf("acceptance temp dir %s was not removed by cleanup: %v", tempDir, err)
	}
	for _, path := range []string{
		shmPath,
		shmPath + ".meta",
		shmPath + ".meta.tmp",
		shmPath + ".tmp",
	} {
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatalf("acceptance shm artifact %s was not removed by cleanup: %v", path, err)
		}
	}
	if processGroupAlive(pid) {
		t.Fatalf("acceptance shard process group %d still alive after cleanup", pid)
	}
	if waitProcessGroupGone(pid, time.Second) == false {
		t.Fatalf("acceptance shard process group %d did not disappear", pid)
	}
}
