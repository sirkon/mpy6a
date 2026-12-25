//go:build acceptance

package mpy6a

import (
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

const (
	clusterHostCount = 3

	// clusterCompensationTickerPeriod is fixed by production:
	// src/index.zig wheel_tick_ns = 500ms, not a configuration key.
	clusterCompensationTickerPeriod = 500 * time.Millisecond

	// The defaults below satisfy both the config validator and the client
	// handshake predicates:
	//
	//	2 * client_ping_timeout_s  < shard_ping_timeout
	//	2 * client_pulse_refresh_ms < shard_pulse_timeout
	//	isolation_window_ms > cluster.pulse_timeout
	//	compensation_delay is much smaller than shard_pulse_timeout
	//
	// compensation_delay is a `Seconds` value in src/config.zig, and zunit's
	// Duration(.secs) rejects sub-second durations such as 500ms. The smallest
	// validator-accepted value is therefore 1s; it keeps the connection-loss
	// path well ahead of the 4s session pulse expiry.
	defaultClusterClientPingTimeoutS   uint16 = 1
	defaultClusterClientPulseRefreshMs uint16 = 250
	defaultClusterShardPingTimeout            = 3 * time.Second
	defaultClusterShardPulseTimeout           = 4 * time.Second
	defaultClusterCompensationDelay           = 1 * time.Second
	defaultClusterCompensatorDelay            = 1 * time.Second
	defaultClusterPulseTimeout                = 1 * time.Second
	defaultClusterIsolationWindow             = 2 * time.Second
	defaultClusterDeadlineMargin              = 500 * time.Millisecond

	defaultClusterCompensatorName = acceptanceCompensatorName
	defaultClusterCompensatorAddr = "127.0.0.1:20301"
	defaultClusterInflightTicks   = 20
)

var clusterHostAddresses = [...]string{
	"127.0.0.1",
	"127.0.0.2",
	"127.0.0.3",
}

// clusterTiming holds every timing knob written into the generated configs
// together with the client-side liveness values the Go SDK and raw wire
// helpers announce during the handshake.
type clusterTiming struct {
	clientPingTimeoutS   uint16
	clientPulseRefreshMs uint16
	shardPingTimeout     time.Duration
	shardPulseTimeout    time.Duration
	compensationDelay    time.Duration
	compensatorDelay     time.Duration
	clusterPulseTimeout  time.Duration
	isolationWindow      time.Duration
	deadlineMargin       time.Duration
}

func defaultClusterTiming() clusterTiming {
	return clusterTiming{
		clientPingTimeoutS:   defaultClusterClientPingTimeoutS,
		clientPulseRefreshMs: defaultClusterClientPulseRefreshMs,
		shardPingTimeout:     defaultClusterShardPingTimeout,
		shardPulseTimeout:    defaultClusterShardPulseTimeout,
		compensationDelay:    defaultClusterCompensationDelay,
		compensatorDelay:     defaultClusterCompensatorDelay,
		clusterPulseTimeout:  defaultClusterPulseTimeout,
		isolationWindow:      defaultClusterIsolationWindow,
		deadlineMargin:       defaultClusterDeadlineMargin,
	}
}

type clusterConfigOptions struct {
	timing               clusterTiming
	compensatorName      string
	compensatorAddrs     []string
	inflightTimeoutTicks uint64
	snapshotInterval     time.Duration
	snapshotBarrierMiB   uint64
	sessionMaxBytes      uint64
}

func (o clusterConfigOptions) withDefaults() clusterConfigOptions {
	d := defaultClusterTiming()
	if o.timing.clientPingTimeoutS == 0 {
		o.timing.clientPingTimeoutS = d.clientPingTimeoutS
	}
	if o.timing.clientPulseRefreshMs == 0 {
		o.timing.clientPulseRefreshMs = d.clientPulseRefreshMs
	}
	if o.timing.shardPingTimeout == 0 {
		o.timing.shardPingTimeout = d.shardPingTimeout
	}
	if o.timing.shardPulseTimeout == 0 {
		o.timing.shardPulseTimeout = d.shardPulseTimeout
	}
	if o.timing.compensationDelay == 0 {
		o.timing.compensationDelay = d.compensationDelay
	}
	if o.timing.compensatorDelay == 0 {
		o.timing.compensatorDelay = d.compensatorDelay
	}
	if o.timing.clusterPulseTimeout == 0 {
		o.timing.clusterPulseTimeout = d.clusterPulseTimeout
	}
	if o.timing.isolationWindow == 0 {
		o.timing.isolationWindow = d.isolationWindow
	}
	if o.timing.deadlineMargin == 0 {
		o.timing.deadlineMargin = d.deadlineMargin
	}
	if o.compensatorName == "" {
		o.compensatorName = defaultClusterCompensatorName
	}
	if len(o.compensatorAddrs) == 0 {
		o.compensatorAddrs = []string{defaultClusterCompensatorAddr}
	}
	if o.inflightTimeoutTicks == 0 {
		o.inflightTimeoutTicks = defaultClusterInflightTicks
	}
	if o.snapshotInterval == 0 {
		o.snapshotInterval = 60 * time.Second
	}
	if o.snapshotBarrierMiB == 0 {
		o.snapshotBarrierMiB = 256
	}
	if o.sessionMaxBytes == 0 {
		o.sessionMaxBytes = 16384
	}
	return o
}

// clusterHostConfig is one generated host: its paths, endpoints and the exact
// config text validated through `mpy6a config validate`.
type clusterHostConfig struct {
	name        string
	hostIndex   int
	bind        string
	clientPort  uint16
	peerPort    uint16
	endpoint    Endpoint
	dir         string
	configPath  string
	walDir      string
	snapshotDir string
	shmPath     string
	configText  string
}

// clusterConfig is the generated three-host shard configuration plus the
// timing values its config texts carry.
type clusterConfig struct {
	timing           clusterTiming
	peerPort         uint16
	compensatorName  string
	compensatorAddrs []string
	snapshotInterval time.Duration
	hosts            []clusterHostConfig
}

// snapshotWaitBound bounds how long a test waits for the periodic snapshot
// ticker to run one procedure and publish a registry line. The ticker is
// armed once per process for the configured interval; one wheel ticker period
// and the shared tolerance margin cover scheduling.
func (c *clusterConfig) snapshotWaitBound() time.Duration {
	return c.snapshotInterval + c.compensationTickerPeriod() + c.deadlineMargin()
}

// compensationTickerPeriod is the fixed production wheel ticker period.
func (c *clusterConfig) compensationTickerPeriod() time.Duration {
	return clusterCompensationTickerPeriod
}

// deadlineMargin is the scheduling tolerance added to derived deadlines.
func (c *clusterConfig) deadlineMargin() time.Duration {
	return c.timing.deadlineMargin
}

func (c *clusterConfig) clientPingTimeout() time.Duration {
	return time.Duration(c.timing.clientPingTimeoutS) * time.Second
}

func (c *clusterConfig) clientPulseRefresh() time.Duration {
	return time.Duration(c.timing.clientPulseRefreshMs) * time.Millisecond
}

// pulseExpiryBound bounds how long an idle session can stay active: the shard
// pulse timeout is evaluated on the wheel ticker, so one ticker period and the
// tolerance margin are added.
func (c *clusterConfig) pulseExpiryBound() time.Duration {
	return c.timing.shardPulseTimeout + c.compensationTickerPeriod() + c.deadlineMargin()
}

// compensationDueBound bounds how long a queued session can wait after its
// due time: the compensation ticker plans a due head on its next pass, so the
// configured compensation delay gets one ticker period and the tolerance
// margin.
func (c *clusterConfig) compensationDueBound() time.Duration {
	return c.timing.compensationDelay + c.compensationTickerPeriod() + c.deadlineMargin()
}

// isolationWindow bounds peer-silence detection: isolation is checked on the
// index wheel ticker after the configured isolation window, plus the tolerance
// margin.
func (c *clusterConfig) isolationWindow() time.Duration {
	return c.timing.isolationWindow + c.compensationTickerPeriod() + c.deadlineMargin()
}

// compensatorDelay bounds a queue head delayed while no compensator address is
// available: the delay expires and the next ticker pass replans it, plus the
// tolerance margin.
func (c *clusterConfig) compensatorDelay() time.Duration {
	return c.timing.compensatorDelay + c.compensationTickerPeriod() + c.deadlineMargin()
}

// silenceWindow is the shared upper bound for negative delivery assertions
// ("no delivery in this window"). It sums the configured protocol timeouts
// from which a delivery could still originate, plus one compensation ticker
// period and the tolerance margin. It depends monotonically on every term.
func (c *clusterConfig) silenceWindow() time.Duration {
	return c.timing.shardPulseTimeout +
		c.timing.compensationDelay +
		c.timing.isolationWindow +
		c.timing.compensatorDelay +
		c.compensationTickerPeriod() +
		c.deadlineMargin()
}

func (c *clusterConfig) runtimeConfig() RuntimeConfig {
	return RuntimeConfig{
		ClientPingTimeoutS:   c.timing.clientPingTimeoutS,
		ClientPulseRefreshMs: c.timing.clientPulseRefreshMs,
	}
}

// checkTimingPredicates verifies the handshake and design predicates against
// the timing values that are written into the generated configs.
func (c *clusterConfig) checkTimingPredicates() error {
	ping := c.clientPingTimeout()
	if 2*ping >= c.timing.shardPingTimeout {
		return fmt.Errorf(
			"2 * client_ping_timeout_s (%s) must be < shard_ping_timeout (%s)",
			ping, c.timing.shardPingTimeout,
		)
	}
	pulse := c.clientPulseRefresh()
	if 2*pulse >= c.timing.shardPulseTimeout {
		return fmt.Errorf(
			"2 * client_pulse_refresh_ms (%s) must be < shard_pulse_timeout (%s)",
			pulse, c.timing.shardPulseTimeout,
		)
	}
	if c.timing.isolationWindow <= c.timing.clusterPulseTimeout {
		return fmt.Errorf(
			"isolation_window_ms (%s) must be > cluster.pulse_timeout (%s)",
			c.timing.isolationWindow, c.timing.clusterPulseTimeout,
		)
	}
	if 2*c.timing.compensationDelay >= c.timing.shardPulseTimeout {
		return fmt.Errorf(
			"compensation_delay (%s) must be much smaller than shard_pulse_timeout (%s)",
			c.timing.compensationDelay, c.timing.shardPulseTimeout,
		)
	}
	if c.compensationDueBound() >= c.pulseExpiryBound() {
		return fmt.Errorf(
			"compensation due bound (%s) must stay below pulse expiry bound (%s)",
			c.compensationDueBound(), c.pulseExpiryBound(),
		)
	}
	return nil
}

func clusterSlashPath(path string) string {
	return strings.ReplaceAll(path, `\`, `/`)
}

func clusterFreePort(t *testing.T, host string, excluded map[uint16]struct{}) uint16 {
	t.Helper()
	for attempt := 0; attempt < 128; attempt++ {
		ln, err := net.Listen("tcp4", net.JoinHostPort(host, "0"))
		if err != nil {
			t.Fatalf("cluster config: listen on %s:0: %v", host, err)
		}
		addr, ok := ln.Addr().(*net.TCPAddr)
		_ = ln.Close()
		if !ok || addr.Port <= 0 || addr.Port > 65535 {
			t.Fatalf("cluster config: unexpected listener address %v", addr)
		}
		port := uint16(addr.Port)
		if _, taken := excluded[port]; taken {
			continue
		}
		excluded[port] = struct{}{}
		return port
	}
	t.Fatalf("cluster config: could not allocate a free port on %s", host)
	return 0
}

func clusterSharedPeerPort(t *testing.T, hosts []string, excluded map[uint16]struct{}) uint16 {
	t.Helper()
nextAttempt:
	for attempt := 0; attempt < 128; attempt++ {
		var listeners []net.Listener
		var port uint16
		for i, host := range hosts {
			addr := net.JoinHostPort(host, "0")
			if i > 0 {
				addr = net.JoinHostPort(host, strconv.Itoa(int(port)))
			}
			ln, err := net.Listen("tcp4", addr)
			if err != nil {
				for _, opened := range listeners {
					_ = opened.Close()
				}
				continue nextAttempt
			}
			if i == 0 {
				tcp, ok := ln.Addr().(*net.TCPAddr)
				if !ok || tcp.Port <= 0 || tcp.Port > 65535 {
					_ = ln.Close()
					for _, opened := range listeners {
						_ = opened.Close()
					}
					t.Fatalf("cluster config: unexpected peer listener address %v", tcp)
				}
				port = uint16(tcp.Port)
				if _, taken := excluded[port]; taken {
					_ = ln.Close()
					continue nextAttempt
				}
			}
			listeners = append(listeners, ln)
		}
		for _, ln := range listeners {
			_ = ln.Close()
		}
		if _, taken := excluded[port]; taken {
			continue
		}
		excluded[port] = struct{}{}
		return port
	}
	t.Fatalf("cluster config: could not allocate a shared peer port")
	return 0
}

func clusterPeerListText(names []string) string {
	quoted := make([]string, len(names))
	for i, name := range names {
		quoted[i] = strconv.Quote(name)
	}
	return strings.Join(quoted, " ")
}

func clusterConfigText(host clusterHostConfig, opts clusterConfigOptions, peerPort uint16) string {
	timing := opts.timing
	compensatorName := opts.compensatorName
	compensatorAddrs := opts.compensatorAddrs
	inflightTimeoutTicks := opts.inflightTimeoutTicks
	peerNames := make([]string, clusterHostCount)
	for i := range peerNames {
		if i == host.hostIndex {
			peerNames[i] = ""
		} else {
			peerNames[i] = clusterHostAddresses[i]
		}
	}
	quotedAddrs := make([]string, len(compensatorAddrs))
	for i, addr := range compensatorAddrs {
		quotedAddrs[i] = strconv.Quote(addr)
	}
	return fmt.Sprintf(`bind = %q
port = %d
indexes = 1
index_cores = { 0 }
elephants = 1
host_index = %d
logging = { method = json pool_capacity = 1024 pool_frame_size = 512 }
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
isolation_window_ms = %dms
compensation_delay = %s
inflight_timeout_ticks = %d
client_handshake_timeout = 1s
shard_ping_timeout = %s
shard_pulse_timeout = %dms
session_max_bytes = %d
compensator_delay = %s
compensator_metrics_stale = 30s
compensation_max_attempts = 0
compensation_max_retransmits = 3
compensation_ack_timeout = 1000ms
max_client_conns = 1024
compensator_dials = 64
compensators = fixed {
  %s = {
    id = 1
    conns = fixed { %s }
    policy = { yellow = { cpu = 0.5 mem = 0.5 io = 0.5 } red = { cpu = 0.7 mem = 0.7 io = 0.7 } }
    backpressure = respect_red
  }
}
wal = shmem { dir = %q shm = %q buffers = 32 hosts = %d lba = 4KiB }
snapshots = { interval = %ds size_barrier = %dMiB slots = 8 registry_keep = 8 }
cluster = { peer_port = %d peers = { %s } pulse_timeout = %s }
`,
		host.bind,
		host.clientPort,
		host.hostIndex,
		timing.isolationWindow.Milliseconds(),
		timing.compensationDelay.String(),
		inflightTimeoutTicks,
		timing.shardPingTimeout.String(),
		timing.shardPulseTimeout.Milliseconds(),
		opts.sessionMaxBytes,
		timing.compensatorDelay.String(),
		compensatorName,
		strings.Join(quotedAddrs, " "),
		clusterSlashPath(host.walDir),
		clusterSlashPath(host.shmPath),
		clusterHostCount,
		int64(opts.snapshotInterval/time.Second),
		opts.snapshotBarrierMiB,
		peerPort,
		clusterPeerListText(peerNames),
		timing.clusterPulseTimeout.String(),
	)
}

func clusterShmBase(rootDir string) string {
	if info, err := os.Stat("/dev/shm"); err == nil && info.IsDir() {
		return "/dev/shm"
	}
	return rootDir
}

// writeClusterConfigs creates independent temp state for H1, H2 and H3 and
// writes one validator-shaped config per host. It does not start processes.
func writeClusterConfigs(t *testing.T, opts clusterConfigOptions) *clusterConfig {
	t.Helper()
	opts = opts.withDefaults()

	rootDir, err := os.MkdirTemp("", "mpy6a-cluster-*")
	if err != nil {
		t.Fatalf("cluster config: create root temp dir: %v", err)
	}
	shmBase := clusterShmBase(rootDir)
	shmPrefix := filepath.Base(rootDir)

	cfg := &clusterConfig{
		timing:           opts.timing,
		compensatorName:  opts.compensatorName,
		compensatorAddrs: append([]string(nil), opts.compensatorAddrs...),
		snapshotInterval: opts.snapshotInterval,
		hosts:            make([]clusterHostConfig, 0, clusterHostCount),
	}

	// Register cleanup immediately after creating the temp directory so a
	// port-allocation or config-write failure cannot leak the directory, shm
	// batteries, or their .meta sidecars.
	t.Cleanup(func() {
		for _, host := range cfg.hosts {
			acceptanceRemoveShm(host.shmPath)
		}
		_ = os.RemoveAll(rootDir)
	})

	used := make(map[uint16]struct{}, clusterHostCount+1)
	clientPorts := make([]uint16, clusterHostCount)
	for i := range clientPorts {
		clientPorts[i] = clusterFreePort(t, clusterHostAddresses[i], used)
	}
	peerPort := clusterSharedPeerPort(t, clusterHostAddresses[:], used)
	cfg.peerPort = peerPort

	for i := 0; i < clusterHostCount; i++ {
		hostDir := filepath.Join(rootDir, fmt.Sprintf("h%d", i+1))
		walDir := filepath.Join(hostDir, "wal")
		snapshotDir := filepath.Join(walDir, "index.0")
		if err := os.MkdirAll(snapshotDir, 0o700); err != nil {
			t.Fatalf("cluster config: create host directories for H%d: %v", i+1, err)
		}
		shmPath := filepath.Join(shmBase, fmt.Sprintf("%s-h%d.battery", shmPrefix, i+1))
		host := clusterHostConfig{
			name:        fmt.Sprintf("H%d", i+1),
			hostIndex:   i,
			bind:        clusterHostAddresses[i],
			clientPort:  clientPorts[i],
			peerPort:    peerPort,
			endpoint:    Endpoint{Host: clusterHostAddresses[i], Port: clientPorts[i]},
			dir:         hostDir,
			configPath:  filepath.Join(hostDir, "mpy6a.cfg"),
			walDir:      walDir,
			snapshotDir: snapshotDir,
			shmPath:     shmPath,
		}
		host.configText = clusterConfigText(host, opts, peerPort)
		if err := os.WriteFile(host.configPath, []byte(host.configText), 0o600); err != nil {
			t.Fatalf("cluster config: write %s: %v", host.configPath, err)
		}
		cfg.hosts = append(cfg.hosts, host)
	}
	return cfg
}

func validateConfigFile(t *testing.T, bin, cfgPath, cfgText string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin, "config", "validate", cfgPath)
	cmd.Dir = filepath.Dir(cfgPath)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf(
			"cluster config: validation failed for %s: %v\noutput:\n%s\nconfig:\n%s",
			cfgPath, err, string(out), cfgText,
		)
	}
}

// validateClusterConfigs validates every generated host config through
// `mpy6a config validate` before any process may start.
func validateClusterConfigs(t *testing.T, cfg *clusterConfig) {
	t.Helper()
	bin := acceptanceResolveBinary(t)
	for _, host := range cfg.hosts {
		validateConfigFile(t, bin, host.configPath, host.configText)
	}
}

// generateClusterConfigs generates all three host configs and validates each
// with `mpy6a config validate`.
func generateClusterConfigs(t *testing.T) *clusterConfig {
	t.Helper()
	return generateClusterConfigsWith(t, clusterConfigOptions{})
}

func generateClusterConfigsWith(t *testing.T, opts clusterConfigOptions) *clusterConfig {
	t.Helper()
	cfg := writeClusterConfigs(t, opts)
	validateClusterConfigs(t, cfg)
	return cfg
}

func TestClusterHarnessConfigGeneration(t *testing.T) {
	cfg := generateClusterConfigs(t)

	if len(cfg.hosts) != clusterHostCount {
		t.Fatalf("generated %d hosts, want %d", len(cfg.hosts), clusterHostCount)
	}
	if err := cfg.checkTimingPredicates(); err != nil {
		t.Fatal(err)
	}

	clientPorts := make(map[uint16]string, clusterHostCount)
	dirs := make(map[string]string, clusterHostCount)
	shmPaths := make(map[string]string, clusterHostCount)
	for i, host := range cfg.hosts {
		wantName := fmt.Sprintf("H%d", i+1)
		if host.name != wantName {
			t.Fatalf("host %d name = %q, want %q", i, host.name, wantName)
		}
		if host.bind != clusterHostAddresses[i] {
			t.Fatalf("%s bind = %q, want %q", host.name, host.bind, clusterHostAddresses[i])
		}
		if host.hostIndex != i {
			t.Fatalf("%s host_index = %d, want %d", host.name, host.hostIndex, i)
		}
		if host.peerPort != cfg.peerPort {
			t.Fatalf("%s peer_port = %d, want shared %d", host.name, host.peerPort, cfg.peerPort)
		}
		if host.clientPort == cfg.peerPort {
			t.Fatalf("%s client port %d collides with peer port", host.name, host.clientPort)
		}
		if host.endpoint != (Endpoint{Host: host.bind, Port: host.clientPort}) {
			t.Fatalf("%s endpoint = %+v, want %s:%d", host.name, host.endpoint, host.bind, host.clientPort)
		}
		if other, ok := clientPorts[host.clientPort]; ok {
			t.Fatalf("%s client port %d collides with %s", host.name, host.clientPort, other)
		}
		clientPorts[host.clientPort] = host.name
		if other, ok := dirs[host.dir]; ok {
			t.Fatalf("%s dir %q collides with %s", host.name, host.dir, other)
		}
		dirs[host.dir] = host.name
		if other, ok := shmPaths[host.shmPath]; ok {
			t.Fatalf("%s shm path %q collides with %s", host.name, host.shmPath, other)
		}
		shmPaths[host.shmPath] = host.name
		if !filepath.IsAbs(host.shmPath) {
			t.Fatalf("%s shm path %q is not absolute", host.name, host.shmPath)
		}
		if _, err := os.Stat(host.configPath); err != nil {
			t.Fatalf("%s config path %s: %v", host.name, host.configPath, err)
		}
		if info, err := os.Stat(host.walDir); err != nil || !info.IsDir() {
			t.Fatalf("%s WAL dir %s is not a directory: %v", host.name, host.walDir, err)
		}
		if info, err := os.Stat(host.snapshotDir); err != nil || !info.IsDir() {
			t.Fatalf("%s snapshot dir %s is not a directory: %v", host.name, host.snapshotDir, err)
		}

		expectedPeers := clusterPeerListText([]string{
			peerOrEmpty(0, i),
			peerOrEmpty(1, i),
			peerOrEmpty(2, i),
		})
		for _, want := range []string{
			fmt.Sprintf("bind = %q", host.bind),
			fmt.Sprintf("port = %d", host.clientPort),
			"indexes = 1",
			"index_cores = { 0 }",
			fmt.Sprintf("host_index = %d", i),
			"logging = { method = json",
			fmt.Sprintf("isolation_window_ms = %dms", cfg.timing.isolationWindow.Milliseconds()),
			fmt.Sprintf("compensation_delay = %s", cfg.timing.compensationDelay.String()),
			fmt.Sprintf("shard_ping_timeout = %s", cfg.timing.shardPingTimeout.String()),
			fmt.Sprintf("shard_pulse_timeout = %dms", cfg.timing.shardPulseTimeout.Milliseconds()),
			fmt.Sprintf("compensator_delay = %s", cfg.timing.compensatorDelay.String()),
			"backpressure = respect_red",
			fmt.Sprintf("wal = shmem { dir = %q shm = %q", clusterSlashPath(host.walDir), clusterSlashPath(host.shmPath)),
			fmt.Sprintf("hosts = %d", clusterHostCount),
			fmt.Sprintf("cluster = { peer_port = %d", cfg.peerPort),
			fmt.Sprintf("peers = { %s }", expectedPeers),
			fmt.Sprintf("pulse_timeout = %s", cfg.timing.clusterPulseTimeout.String()),
		} {
			if !strings.Contains(host.configText, want) {
				t.Fatalf("%s config is missing %q:\n%s", host.name, want, host.configText)
			}
		}
	}

	// Validate explicitly again from the test: every generated config must
	// pass `mpy6a config validate` and fail the test otherwise.
	validateClusterConfigs(t, cfg)
}

func peerOrEmpty(index, own int) string {
	if index == own {
		return ""
	}
	return clusterHostAddresses[index]
}

func TestClusterHarnessDeadlineHelpers(t *testing.T) {
	cfg := &clusterConfig{timing: defaultClusterTiming()}

	if got := cfg.compensationTickerPeriod(); got != 500*time.Millisecond {
		t.Fatalf("compensation ticker period = %s, want 500ms", got)
	}
	if got := cfg.deadlineMargin(); got != defaultClusterDeadlineMargin {
		t.Fatalf("deadline margin = %s, want %s", got, defaultClusterDeadlineMargin)
	}
	if got := cfg.pulseExpiryBound(); got <= cfg.timing.shardPulseTimeout {
		t.Fatalf("pulse expiry bound %s must exceed shard_pulse_timeout %s", got, cfg.timing.shardPulseTimeout)
	}
	if got := cfg.compensationDueBound(); got <= cfg.timing.compensationDelay {
		t.Fatalf("compensation due bound %s must exceed compensation_delay %s", got, cfg.timing.compensationDelay)
	}
	if got := cfg.isolationWindow(); got <= cfg.timing.isolationWindow {
		t.Fatalf("isolation window bound %s must exceed isolation_window_ms %s", got, cfg.timing.isolationWindow)
	}
	if got := cfg.compensatorDelay(); got <= cfg.timing.compensatorDelay {
		t.Fatalf("compensator delay bound %s must exceed compensator_delay %s", got, cfg.timing.compensatorDelay)
	}

	// silenceWindow covers every individual derived bound.
	silence := cfg.silenceWindow()
	for name, bound := range map[string]time.Duration{
		"pulse expiry":       cfg.pulseExpiryBound(),
		"compensation due":   cfg.compensationDueBound(),
		"isolation window":   cfg.isolationWindow(),
		"compensator delay":  cfg.compensatorDelay(),
		"compensation delay": cfg.timing.compensationDelay,
		"isolation raw":      cfg.timing.isolationWindow,
	} {
		if silence <= bound {
			t.Fatalf("silenceWindow %s must exceed %s bound %s", silence, name, bound)
		}
	}

	// silenceWindow depends monotonically on each term it is computed from.
	mutations := []struct {
		name   string
		mutate func(*clusterTiming)
	}{
		{"shard_pulse_timeout", func(tm *clusterTiming) { tm.shardPulseTimeout += time.Second }},
		{"compensation_delay", func(tm *clusterTiming) { tm.compensationDelay += time.Second }},
		{"compensator_delay", func(tm *clusterTiming) { tm.compensatorDelay += time.Second }},
		{"isolation_window_ms", func(tm *clusterTiming) { tm.isolationWindow += time.Second }},
		{"deadline_margin", func(tm *clusterTiming) { tm.deadlineMargin += time.Millisecond }},
	}
	for _, tc := range mutations {
		t.Run(tc.name, func(t *testing.T) {
			base := defaultClusterTiming()
			baseCfg := &clusterConfig{timing: base}
			changed := defaultClusterTiming()
			tc.mutate(&changed)
			changedCfg := &clusterConfig{timing: changed}
			if got, want := changedCfg.silenceWindow(), baseCfg.silenceWindow(); got <= want {
				t.Fatalf("silenceWindow did not increase after raising %s: got %s, base %s", tc.name, got, want)
			}
		})
	}

	if cfg.silenceWindow() <= 0 {
		t.Fatal("silenceWindow is not positive")
	}
}
