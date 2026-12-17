//go:build acceptance

package mpy6a

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

const (
	// These two bounds mirror the generated cluster config text in
	// cluster_harness_test.go: `init_timeout = 4s` and `shutdown_timeout = 2s`.
	clusterProcessInitTimeout     = 4 * time.Second
	clusterProcessShutdownTimeout = 2 * time.Second

	// clusterEndpointPollInterval only paces retries after the structured
	// startup event has already been observed; the readiness deadline itself
	// is derived from the config.
	clusterEndpointPollInterval = 10 * time.Millisecond
)

// clusterHostProcess owns one host's process lives over the test: starting,
// signalling, waiting, and the structured log stream across restarts.
type clusterHostProcess struct {
	host   clusterHostConfig
	bin    string
	logs   *clusterLogParser
	output *acceptanceBuffer
	stdout *clusterLogWriter
	stderr *clusterLogWriter

	mu      sync.Mutex
	cmd     *exec.Cmd
	done    chan struct{}
	waitErr error
	pid     int
	pids    []int
	paused  bool
}

func (h *clusterHostProcess) launch() error {
	h.mu.Lock()
	if h.done != nil {
		select {
		case <-h.done:
		default:
			h.mu.Unlock()
			return fmt.Errorf("%s is already running (pid %d)", h.host.name, h.pid)
		}
	}
	h.mu.Unlock()

	cmd := exec.Command(h.bin, "run", "-c", h.host.configPath)
	cmd.Dir = h.host.dir
	cmd.Stdout = h.stdout
	cmd.Stderr = h.stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start %s: %w", h.bin, err)
	}
	done := make(chan struct{})
	h.mu.Lock()
	h.cmd = cmd
	h.done = done
	h.waitErr = nil
	h.pid = cmd.Process.Pid
	h.pids = append(h.pids, h.pid)
	h.paused = false
	h.mu.Unlock()

	go func() {
		err := cmd.Wait()
		h.mu.Lock()
		h.waitErr = err
		h.mu.Unlock()
		close(done)
	}()
	return nil
}

func (h *clusterHostProcess) running() bool {
	h.mu.Lock()
	done := h.done
	h.mu.Unlock()
	if done == nil {
		return false
	}
	select {
	case <-done:
		return false
	default:
		return true
	}
}

func (h *clusterHostProcess) processID() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.pid
}

// processIDs returns every process id ever launched for this host so teardown
// can verify all of their process groups are gone, including groups from
// earlier restarts.
func (h *clusterHostProcess) processIDs() []int {
	h.mu.Lock()
	defer h.mu.Unlock()
	out := make([]int, len(h.pids))
	copy(out, h.pids)
	return out
}

func (h *clusterHostProcess) exitError() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.waitErr
}

func (h *clusterHostProcess) isPaused() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.paused
}

func (h *clusterHostProcess) signal(sig syscall.Signal) error {
	h.mu.Lock()
	cmd := h.cmd
	done := h.done
	pid := h.pid
	h.mu.Unlock()
	if cmd == nil || cmd.Process == nil || done == nil {
		return fmt.Errorf("%s has not been started", h.host.name)
	}
	select {
	case <-done:
		return fmt.Errorf("%s has already exited", h.host.name)
	default:
	}
	// Each process owns its process group; signal the group so no descendant
	// can outlive a killed host.
	if err := syscall.Kill(-pid, sig); err == nil {
		return nil
	}
	return cmd.Process.Signal(sig)
}

// waitExitFor waits for the current process to be reaped within timeout.
func (h *clusterHostProcess) waitExitFor(timeout time.Duration) bool {
	h.mu.Lock()
	done := h.done
	h.mu.Unlock()
	if done == nil {
		return true
	}
	select {
	case <-done:
		return true
	default:
	}
	if timeout < 0 {
		timeout = 0
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-done:
		return true
	case <-timer.C:
		return false
	}
}

// clusterSupervisor owns one process per generated host. Its operations use
// signals only as the design specifies: SIGKILL for failure injection,
// SIGSTOP/SIGCONT for freeze, and SIGTERM only in teardown after the test.
type clusterSupervisor struct {
	cfg   *clusterConfig
	bin   string
	hosts []*clusterHostProcess

	teardownOnce sync.Once
	teardownErr  error
}

func newClusterSupervisor(t *testing.T, cfg *clusterConfig) *clusterSupervisor {
	t.Helper()
	bin := acceptanceResolveBinary(t)
	sup := &clusterSupervisor{
		cfg:   cfg,
		bin:   bin,
		hosts: make([]*clusterHostProcess, len(cfg.hosts)),
	}
	for i, hostCfg := range cfg.hosts {
		logs := newClusterLogParser()
		output := &acceptanceBuffer{}
		host := &clusterHostProcess{
			host:   hostCfg,
			bin:    bin,
			logs:   logs,
			output: output,
		}
		host.stdout = &clusterLogWriter{parser: logs, stream: "stdout", raw: output}
		host.stderr = &clusterLogWriter{parser: logs, stream: "stderr", raw: output}
		sup.hosts[i] = host
	}
	return sup
}

// startCluster builds the supervisor, starts every host, waits for readiness
// on all of them, and registers teardown after the test completes.
func startCluster(t *testing.T, cfg *clusterConfig) *clusterSupervisor {
	t.Helper()
	sup := newClusterSupervisor(t, cfg)
	t.Cleanup(func() {
		if err := sup.teardownChecked(); err != nil {
			t.Errorf("cluster supervisor teardown: %v", err)
		}
	})
	sup.start(t)
	return sup
}

func (s *clusterSupervisor) hostAt(t *testing.T, index int) *clusterHostProcess {
	t.Helper()
	if index < 0 || index >= len(s.hosts) {
		t.Fatalf("cluster supervisor: host index %d out of range [0,%d)", index, len(s.hosts))
	}
	return s.hosts[index]
}

func (s *clusterSupervisor) start(t *testing.T) {
	t.Helper()
	baselines := make([]int, len(s.hosts))
	for i, host := range s.hosts {
		baselines[i] = host.logs.mark()
		if err := host.launch(); err != nil {
			t.Fatalf("cluster supervisor: launch %s: %v\n%s", host.host.name, err, s.dumpLogs())
		}
	}
	for i := range s.hosts {
		s.waitReady(t, i, baselines[i])
	}
}

// kill sends SIGKILL to one host and waits for it to be reaped. Killing an
// already exited host is a no-op; state directories and shm are untouched.
func (s *clusterSupervisor) kill(t *testing.T, hostIndex int) {
	t.Helper()
	host := s.hostAt(t, hostIndex)
	if !host.running() {
		return
	}
	if err := host.signal(syscall.SIGKILL); err != nil {
		t.Fatalf("cluster supervisor: SIGKILL %s: %v", host.host.name, err)
	}
	if !host.waitExitFor(s.cfg.silenceWindow()) {
		t.Fatalf(
			"cluster supervisor: %s did not exit after SIGKILL\n%s",
			host.host.name, s.dumpLogs(),
		)
	}
	host.mu.Lock()
	host.paused = false
	host.mu.Unlock()
}

// killShard sends SIGKILL to all three hosts.
func (s *clusterSupervisor) killShard(t *testing.T) {
	t.Helper()
	for i := range s.hosts {
		s.kill(t, i)
	}
}

// restart launches the same binary with the same config, WAL/snapshot
// directories and shm path, without cleaning any state, then waits for
// readiness using the new process's startup event.
func (s *clusterSupervisor) restart(t *testing.T, hostIndex int) {
	t.Helper()
	host := s.hostAt(t, hostIndex)
	if host.running() {
		t.Fatalf("cluster supervisor: cannot restart %s while it is still running; kill it first", host.host.name)
	}
	baseline := host.logs.mark()
	if err := host.launch(); err != nil {
		t.Fatalf("cluster supervisor: restart %s: %v\n%s", host.host.name, err, s.dumpLogs())
	}
	s.waitReady(t, hostIndex, baseline)
}

func (s *clusterSupervisor) pause(t *testing.T, hostIndex int) {
	t.Helper()
	host := s.hostAt(t, hostIndex)
	if err := host.signal(syscall.SIGSTOP); err != nil {
		t.Fatalf("cluster supervisor: SIGSTOP %s: %v", host.host.name, err)
	}
	host.mu.Lock()
	host.paused = true
	host.mu.Unlock()
}

func (s *clusterSupervisor) resume(t *testing.T, hostIndex int) {
	t.Helper()
	host := s.hostAt(t, hostIndex)
	if err := host.signal(syscall.SIGCONT); err != nil {
		t.Fatalf("cluster supervisor: SIGCONT %s: %v", host.host.name, err)
	}
	host.mu.Lock()
	host.paused = false
	host.mu.Unlock()
}

// teardownChecked sends SIGTERM to every still-running host, waits the
// configured shutdown window, and falls back to SIGKILL only for processes that
// refuse to exit. It then verifies that every process group ever launched for
// each host is gone, killing any residual group and returning an error if a
// group survives. It is idempotent and safe to register with t.Cleanup.
func (s *clusterSupervisor) teardownChecked() error {
	s.teardownOnce.Do(func() {
		var errs []error
		var live []*clusterHostProcess
		for _, host := range s.hosts {
			if !host.running() {
				continue
			}
			live = append(live, host)
			if host.isPaused() {
				_ = host.signal(syscall.SIGCONT)
			}
			_ = host.signal(syscall.SIGTERM)
		}

		deadline := time.Now().Add(clusterProcessShutdownTimeout)
		for _, host := range live {
			remaining := time.Until(deadline)
			if remaining < 0 {
				remaining = 0
			}
			if host.waitExitFor(remaining) {
				continue
			}
			_ = host.signal(syscall.SIGKILL)
			if !host.waitExitFor(s.cfg.silenceWindow()) {
				errs = append(
					errs,
					fmt.Errorf("%s did not exit after teardown SIGKILL", host.host.name),
				)
			}
		}

		for _, host := range s.hosts {
			if host.running() {
				_ = host.signal(syscall.SIGKILL)
				if !host.waitExitFor(s.cfg.silenceWindow()) {
					errs = append(
						errs,
						fmt.Errorf("%s is still running after teardown", host.host.name),
					)
				}
			}
			for _, pid := range host.processIDs() {
				if !processGroupAlive(pid) {
					continue
				}
				_ = syscall.Kill(-pid, syscall.SIGKILL)
				if !waitProcessGroupGone(pid, s.cfg.silenceWindow()) {
					errs = append(
						errs,
						fmt.Errorf(
							"%s process group %d still alive after SIGKILL",
							host.host.name, pid,
						),
					)
				}
			}
			host.logs.close()
		}
		s.teardownErr = errors.Join(errs...)
	})
	return s.teardownErr
}

func (s *clusterSupervisor) teardown() {
	_ = s.teardownChecked()
}

func (s *clusterSupervisor) waitReady(t *testing.T, hostIndex, baseline int) {
	t.Helper()
	host := s.hostAt(t, hostIndex)
	deadline := time.Now().Add(clusterProcessInitTimeout + s.cfg.deadlineMargin())
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()

	// Cancel the log wait promptly if the process exits during startup.
	go func() {
		host.mu.Lock()
		done := host.done
		host.mu.Unlock()
		if done == nil {
			return
		}
		select {
		case <-done:
			cancel()
		case <-ctx.Done():
		}
	}()

	if _, err := host.logs.waitForNamedEvent(ctx, baseline, clusterLogEventStartup); err != nil {
		if !host.running() {
			t.Fatalf(
				"cluster supervisor: %s exited during startup (%v)\nconfig:\n%s\noutput:\n%s",
				host.host.name, host.exitError(), host.host.configText, host.output.String(),
			)
		}
		t.Fatalf(
			"cluster supervisor: %s did not emit a structured startup event within deadline: %v\nconfig:\n%s\noutput:\n%s",
			host.host.name, err, host.host.configText, host.output.String(),
		)
	}

	if err := s.waitEndpointReachable(ctx, host.host.endpoint); err != nil {
		if !host.running() {
			t.Fatalf(
				"cluster supervisor: %s exited during startup (%v)\noutput:\n%s",
				host.host.name, host.exitError(), host.output.String(),
			)
		}
		t.Fatalf(
			"cluster supervisor: %s client endpoint %s not ready: %v\noutput:\n%s",
			host.host.name, net.JoinHostPort(host.host.endpoint.Host, strconv.Itoa(int(host.host.endpoint.Port))), err, host.output.String(),
		)
	}
}

func (s *clusterSupervisor) waitEndpointReachable(ctx context.Context, endpoint Endpoint) error {
	address := net.JoinHostPort(endpoint.Host, strconv.Itoa(int(endpoint.Port)))
	dialer := net.Dialer{}
	for {
		conn, err := dialer.DialContext(ctx, "tcp4", address)
		if err == nil {
			_ = conn.Close()
			return nil
		}
		if ctx.Err() != nil {
			return fmt.Errorf("%w (last dial error: %v)", ctx.Err(), err)
		}
		timer := time.NewTimer(clusterEndpointPollInterval)
		select {
		case <-ctx.Done():
			timer.Stop()
			return fmt.Errorf("%w (last dial error: %v)", ctx.Err(), err)
		case <-timer.C:
		}
	}
}

func (s *clusterSupervisor) dumpLogs() string {
	var b strings.Builder
	for _, host := range s.hosts {
		fmt.Fprintf(&b, "--- %s output ---\n%s\n", host.host.name, host.output.String())
	}
	return b.String()
}

// TestClusterSupervisorStartsKillsRestartsAndTearsDown is the Phase 3 exit
// gate: a three-host cluster reaches readiness on all hosts, a host is killed
// and restarted without losing its directories/shm/config, and teardown is
// clean.
func TestClusterSupervisorStartsKillsRestartsAndTearsDown(t *testing.T) {
	cfg := generateClusterConfigs(t)
	sup := startCluster(t, cfg)

	// Readiness observed on every host: running process, startup event in the
	// structured log, and live endpoint all confirmed by startCluster.
	for i, host := range sup.hosts {
		if !host.running() {
			t.Fatalf("%s is not running after start", host.host.name)
		}
		if !host.logs.hasNamedEvent(0, clusterLogEventStartup) {
			t.Fatalf("%s parsed output has no startup event:\n%s", host.host.name, host.output.String())
		}
		if host.processID() <= 0 {
			t.Fatalf("%s has no pid", host.host.name)
		}
		if i != 0 && len(host.host.walDir) == 0 {
			t.Fatalf("%s has empty wal dir", host.host.name)
		}
	}

	// Exercise pause/resume on H2 without disturbing the rest of the cluster.
	sup.pause(t, 1)
	if !sup.hosts[1].running() {
		t.Fatal("H2 exited while paused")
	}
	sup.resume(t, 1)
	if !sup.hosts[1].running() || sup.hosts[1].isPaused() {
		t.Fatal("H2 did not resume")
	}

	const victim = 0
	markerPath := filepath.Join(cfg.hosts[victim].snapshotDir, "phase3-state-marker")
	markerText := []byte("mpy6a phase 3 preserved state\n")
	if err := os.WriteFile(markerPath, markerText, 0o600); err != nil {
		t.Fatalf("write state marker in %s: %v", cfg.hosts[victim].snapshotDir, err)
	}
	oldPID := sup.hosts[victim].processID()
	oldConfig, err := os.ReadFile(cfg.hosts[victim].configPath)
	if err != nil {
		t.Fatalf("read victim config before kill: %v", err)
	}
	if err := os.WriteFile(cfg.hosts[victim].walDir+"/phase3-wal-marker", markerText, 0o600); err != nil {
		t.Fatalf("write WAL state marker: %v", err)
	}
	if _, err := os.Stat(cfg.hosts[victim].shmPath); err != nil {
		t.Fatalf("victim shm %s missing before kill: %v", cfg.hosts[victim].shmPath, err)
	}

	sup.kill(t, victim)
	if sup.hosts[victim].running() {
		t.Fatalf("H1 still reported running after kill")
	}
	if _, err := os.Stat(markerPath); err != nil {
		t.Fatalf("kill must not clean snapshot state: %v", err)
	}
	if _, err := os.Stat(cfg.hosts[victim].shmPath); err != nil {
		t.Fatalf("kill must not remove shm: %v", err)
	}

	sup.restart(t, victim)
	if !sup.hosts[victim].running() {
		t.Fatal("H1 is not running after restart")
	}
	if newPID := sup.hosts[victim].processID(); newPID == oldPID {
		t.Fatalf("H1 restart reused pid %d; expected a new process", newPID)
	}
	if got, err := os.ReadFile(markerPath); err != nil || string(got) != string(markerText) {
		t.Fatalf("snapshot state marker lost across restart: data=%q err=%v", got, err)
	}
	if got, err := os.ReadFile(cfg.hosts[victim].walDir + "/phase3-wal-marker"); err != nil || string(got) != string(markerText) {
		t.Fatalf("WAL state marker lost across restart: data=%q err=%v", got, err)
	}
	if newConfig, err := os.ReadFile(cfg.hosts[victim].configPath); err != nil || string(newConfig) != string(oldConfig) {
		t.Fatalf("config changed across restart: err=%v", err)
	}
	if _, err := os.Stat(cfg.hosts[victim].shmPath); err != nil {
		t.Fatalf("shm %s missing after restart: %v", cfg.hosts[victim].shmPath, err)
	}
	startupRecords := 0
	for _, record := range sup.hosts[victim].logs.snapshot() {
		if clusterLogRecordMatchesEvent(record, clusterLogEventStartup) {
			startupRecords++
		}
	}
	if startupRecords < 2 {
		t.Fatalf("H1 parsed %d startup records after restart, want at least 2:\n%s", startupRecords, sup.hosts[victim].output.String())
	}

	// Teardown after the test work: SIGTERM, wait, and verify every host is
	// gone. A second call is idempotent through t.Cleanup.
	if err := sup.teardownChecked(); err != nil {
		t.Fatalf("teardown: %v", err)
	}
	for _, host := range sup.hosts {
		if host.running() {
			t.Fatalf("%s still running after teardown\n%s", host.host.name, sup.dumpLogs())
		}
		if err := host.exitError(); err != nil {
			// SIGTERM is the graceful path: a clean exit should have no error.
			// Report the raw output for diagnosis if the shard did not stop cleanly.
			t.Fatalf("%s did not exit cleanly on SIGTERM: %v\n%s", host.host.name, err, sup.dumpLogs())
		}
	}
}

func TestClusterSupervisorKillShardAndRestartAll(t *testing.T) {
	cfg := generateClusterConfigs(t)
	sup := startCluster(t, cfg)
	sup.killShard(t)
	for _, host := range sup.hosts {
		if host.running() {
			t.Fatalf("%s still running after killShard", host.host.name)
		}
	}
	for i := range sup.hosts {
		sup.restart(t, i)
	}
	for _, host := range sup.hosts {
		if !host.running() {
			t.Fatalf("%s not running after shard restart", host.host.name)
		}
	}
	if err := sup.teardownChecked(); err != nil {
		t.Fatalf("teardown: %v", err)
	}
	for _, host := range sup.hosts {
		if host.running() {
			t.Fatalf("%s still running after teardown", host.host.name)
		}
	}
}

// TestClusterSupervisorTeardownStopsPausedHost ensures teardown resumes and
// terminates a SIGSTOPed host instead of leaving its process group alive.
func TestClusterSupervisorTeardownStopsPausedHost(t *testing.T) {
	cfg := generateClusterConfigs(t)
	sup := startCluster(t, cfg)

	sup.pause(t, 1)
	if err := sup.teardownChecked(); err != nil {
		t.Fatalf("teardown with paused host: %v", err)
	}
	for _, host := range sup.hosts {
		if host.running() {
			t.Fatalf("%s still running after teardown", host.host.name)
		}
		for _, pid := range host.processIDs() {
			if processGroupAlive(pid) {
				t.Fatalf("%s process group %d still alive after teardown", host.host.name, pid)
			}
		}
	}
}

// TestClusterStateCleanupRemovesTempAndShm verifies test cleanup removes the
// cluster temp tree, shm batteries and their .meta sidecars after a subtest
// finishes, even when the supervisor ran real hosts.
func TestClusterStateCleanupRemovesTempAndShm(t *testing.T) {
	var rootDir string
	var shmPaths []string
	t.Run("run", func(t *testing.T) {
		cfg := generateClusterConfigs(t)
		startCluster(t, cfg)
		rootDir = filepath.Dir(cfg.hosts[0].dir)
		for _, host := range cfg.hosts {
			shmPaths = append(shmPaths, host.shmPath)
		}
	})
	if _, err := os.Stat(rootDir); !os.IsNotExist(err) {
		t.Fatalf("cluster temp root %s was not removed by cleanup: %v", rootDir, err)
	}
	for _, shmPath := range shmPaths {
		for _, path := range []string{
			shmPath,
			shmPath + ".meta",
			shmPath + ".meta.tmp",
			shmPath + ".tmp",
		} {
			if _, err := os.Stat(path); !os.IsNotExist(err) {
				t.Fatalf("cluster shm artifact %s was not removed by cleanup: %v", path, err)
			}
		}
	}
}
