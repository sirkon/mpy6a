//go:build acceptance

package mpy6a

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// clusterLogEventName names a lifecycle event the acceptance scenarios
// synchronize on. The canonical names follow designs/isolation-full.md and
// designs/integration-testing.md; matching also accepts the production log
// messages that existed before those events gained a structured name.
type clusterLogEventName string

const (
	clusterLogEventStartup         clusterLogEventName = "startup"
	clusterLogEventIsolationStart  clusterLogEventName = "isolation_start"
	clusterLogEventCaptureStep     clusterLogEventName = "isolation_capture_step"
	clusterLogEventIsolationFinish clusterLogEventName = "isolation_finish"
	clusterLogEventCaptureFinish   clusterLogEventName = "capture_finish"
	clusterLogEventSelfIsolate     clusterLogEventName = "self_isolate"
	clusterLogEventBusyStateUpdate clusterLogEventName = "busy_state_update"
	clusterLogEventReplicaApplyLog clusterLogEventName = "consensus replica applied"

	clusterLogEventStartupRecovery     clusterLogEventName = "startup_recovery"
	clusterLogEventSelfIsolateBranch   clusterLogEventName = "self_isolate_branch"
	clusterLogEventSelfIsolateComplete clusterLogEventName = "self_isolate_completed"
)

// clusterLogRecord is one parsed structured JSON log line. Non-JSON lines, such
// as the process's plain startup diagnostics, are dropped by the parser.
type clusterLogRecord struct {
	Index   int
	Stream  string
	Raw     string
	Level   string
	Message string
	Fields  map[string]any
}

// eventName returns the structured lifecycle event name: an explicit event
// field when present, otherwise the human-readable message.
func (r clusterLogRecord) eventName() string {
	for _, key := range []string{"event", "event_name", "lifecycle_event"} {
		if v, ok := r.Fields[key]; ok {
			if s, ok := v.(string); ok && s != "" {
				return s
			}
		}
	}
	return r.Message
}

// fieldString returns one top-level field rendered as text. JSON numbers keep
// their textual form, so large identifiers are not rounded through float64.
func (r clusterLogRecord) fieldString(name string) string {
	v, ok := r.Fields[name]
	if !ok {
		return ""
	}
	switch x := v.(type) {
	case string:
		return x
	case json.Number:
		return x.String()
	case bool:
		return strconv.FormatBool(x)
	case nil:
		return ""
	default:
		return fmt.Sprint(x)
	}
}

// fieldBool returns one top-level boolean field when it is a JSON boolean.
func (r clusterLogRecord) fieldBool(name string) (bool, bool) {
	v, ok := r.Fields[name]
	if !ok {
		return false, false
	}
	b, ok := v.(bool)
	return b, ok
}

// hasStartupRecoveryFields verifies the restart-self-isolation startup record
// contract from designs/restart-self-isolation.md: ring_idx, index_idx,
// host_id, state, epoch, durable_prior_state and restart_phase, with a JSON
// boolean durable flag and textual state/phase fields.
func (r clusterLogRecord) hasStartupRecoveryFields() bool {
	for _, field := range []string{
		"ring_idx", "index_idx", "host_id", "state", "epoch",
		"durable_prior_state", "restart_phase",
	} {
		if _, ok := r.Fields[field]; !ok {
			return false
		}
	}
	if _, ok := r.Fields["state"].(string); !ok {
		return false
	}
	if _, ok := r.fieldBool("durable_prior_state"); !ok {
		return false
	}
	if phase, ok := r.Fields["restart_phase"].(string); !ok || phase == "" {
		return false
	}
	for _, field := range []string{"ring_idx", "index_idx", "host_id", "epoch"} {
		if r.fieldString(field) == "" {
			return false
		}
	}
	return true
}

// hasSelfIsolateBranchFields verifies the branch selection record contract:
// message restart_self_isolate, event self_isolate, the common identity and
// epoch fields, cutoff/point fields and a known branch value.
func (r clusterLogRecord) hasSelfIsolateBranchFields() bool {
	if r.Message != "restart_self_isolate" {
		return false
	}
	for _, field := range []string{
		"ring_idx", "index_idx", "lost_host_id", "epoch",
		"cutoff", "point_host", "point_slice", "branch",
	} {
		if _, ok := r.Fields[field]; !ok {
			return false
		}
	}
	for _, field := range []string{"ring_idx", "index_idx", "lost_host_id", "epoch", "point_host"} {
		if r.fieldString(field) == "" {
			return false
		}
	}
	if _, ok := r.Fields["cutoff"].(string); !ok {
		return false
	}
	if _, ok := r.Fields["point_slice"].(string); !ok {
		return false
	}
	branch, ok := r.Fields["branch"].(string)
	if !ok {
		return false
	}
	return branch == "immediate_finalization" || branch == "await_capture_finish"
}

// hasSelfIsolateCompletionFields verifies the finalization follow-up record:
// event self_isolate, message restart_self_isolate, outcome applied and
// restart_phase operational with the identity and epoch fields.
func (r clusterLogRecord) hasSelfIsolateCompletionFields() bool {
	if r.Message != "restart_self_isolate" {
		return false
	}
	for _, field := range []string{
		"ring_idx", "index_idx", "lost_host_id", "epoch",
		"outcome", "restart_phase",
	} {
		if _, ok := r.Fields[field]; !ok {
			return false
		}
	}
	if r.fieldString("outcome") != "applied" || r.fieldString("restart_phase") != "operational" {
		return false
	}
	for _, field := range []string{"ring_idx", "index_idx", "lost_host_id", "epoch"} {
		if r.fieldString(field) == "" {
			return false
		}
	}
	return true
}

// hasStableLifecycleFields verifies the stable structured-log contract from
// designs/isolation-full.md: every lifecycle record carries the common fields
// plus the event-specific point/cutoff/kind/n fields and phase/outcome values.
func (r clusterLogRecord) hasStableLifecycleFields(event string) bool {
	for _, field := range []string{
		"ring_idx", "index_idx", "lost_host_id", "epoch", "phase", "outcome",
	} {
		if _, ok := r.Fields[field]; !ok {
			return false
		}
	}
	phase := r.fieldString("phase")
	outcome := r.fieldString("outcome")
	if phase != "commit" && phase != "apply" {
		return false
	}
	if outcome != "applied" && outcome != "rejected" && outcome != "err" {
		return false
	}
	switch event {
	case "isolation_start":
		for _, field := range []string{"cutoff", "point_host", "point_slice"} {
			if _, ok := r.Fields[field]; !ok {
				return false
			}
		}
		return true
	case "isolation_capture_step":
		for _, field := range []string{"point_host", "point_slice", "kind", "n"} {
			if _, ok := r.Fields[field]; !ok {
				return false
			}
		}
		kind := r.fieldString("kind")
		return kind == "capture" || kind == "capture_compensate"
	case "isolation_capture_finish":
		for _, field := range []string{"point_host", "point_slice", "kind", "n"} {
			if _, ok := r.Fields[field]; !ok {
				return false
			}
		}
		return r.fieldString("kind") == "capture_finish" && r.fieldString("n") == "0"
	case "isolation_finish":
		return true
	default:
		return false
	}
}

// clusterLogRequireStableLifecycle asserts the stable event name, common
// fields, event fields, phase and outcome on one parsed lifecycle record.
func clusterLogRequireStableLifecycle(
	t *testing.T,
	record clusterLogRecord,
	wantEvent string,
	wantPhase string,
	wantOutcome string,
) {
	t.Helper()
	if got := record.fieldString("event"); got != wantEvent {
		t.Fatalf("lifecycle event field = %q, want %q: %+v", got, wantEvent, record.Fields)
	}
	if !record.hasStableLifecycleFields(wantEvent) {
		t.Fatalf("lifecycle record %q is missing stable fields: %+v", wantEvent, record.Fields)
	}
	if got := record.fieldString("phase"); got != wantPhase {
		t.Fatalf("lifecycle %q phase = %q, want %q: %+v", wantEvent, got, wantPhase, record.Fields)
	}
	if got := record.fieldString("outcome"); got != wantOutcome {
		t.Fatalf("lifecycle %q outcome = %q, want %q: %+v", wantEvent, got, wantOutcome, record.Fields)
	}
}

// clusterLogRecordMatchesEvent maps a named acceptance event onto the stable
// structured event names and fields. Lifecycle waiters require the complete
// stable field set so a partial or human-readable line cannot satisfy them.
func clusterLogRecordMatchesEvent(r clusterLogRecord, name clusterLogEventName) bool {
	event := r.eventName()
	msg := r.Message
	switch name {
	case clusterLogEventStartup:
		// Startup readiness is distinct from the diagnostic startup_recovery
		// lifecycle record: the latter must never satisfy a readiness waiter.
		if event == string(clusterLogEventStartupRecovery) ||
			msg == string(clusterLogEventStartupRecovery) {
			return false
		}
		if event == "startup" || event == "front started" || event == "accept armed" ||
			event == "peer accept armed" || strings.HasPrefix(event, "startup_") {
			return true
		}
		return msg == "front started" || msg == "accept armed" || msg == "peer accept armed" || msg == "startup"
	case clusterLogEventStartupRecovery:
		return (event == string(clusterLogEventStartupRecovery) ||
			msg == string(clusterLogEventStartupRecovery)) &&
			r.hasStartupRecoveryFields()
	case clusterLogEventSelfIsolateBranch:
		return event == "self_isolate" && r.hasSelfIsolateBranchFields()
	case clusterLogEventSelfIsolateComplete:
		return event == "self_isolate" && r.hasSelfIsolateCompletionFields()
	case clusterLogEventIsolationStart:
		return (event == "isolation_start" || msg == "isolation_start") &&
			r.hasStableLifecycleFields("isolation_start")
	case clusterLogEventCaptureStep:
		return (event == "isolation_capture_step" || msg == "isolation_capture_step") &&
			r.hasStableLifecycleFields("isolation_capture_step")
	case clusterLogEventIsolationFinish:
		return (event == "isolation_finish" || msg == "isolation_finish") &&
			r.hasStableLifecycleFields("isolation_finish")
	case clusterLogEventCaptureFinish:
		return (event == "isolation_capture_finish" ||
			event == "capture_finish" ||
			msg == "isolation_capture_finish" ||
			msg == "capture_finish") &&
			r.hasStableLifecycleFields("isolation_capture_finish")
	case clusterLogEventReplicaApplyLog:
		return event == string(clusterLogEventReplicaApplyLog) ||
			msg == string(clusterLogEventReplicaApplyLog)
	case clusterLogEventSelfIsolate:
		for _, value := range []string{
			event,
			msg,
			r.fieldString("branch"),
			r.fieldString("kind"),
			r.fieldString("phase"),
		} {
			lower := strings.ToLower(value)
			if strings.Contains(lower, "self_isolate") ||
				strings.Contains(lower, "self-isolate") ||
				strings.Contains(lower, "self isolate") {
				return true
			}
		}
		return false
	case clusterLogEventBusyStateUpdate:
		if event == "client reported its load" || msg == "client reported its load" {
			return true
		}
		for _, value := range []string{
			event,
			msg,
			r.fieldString("event"),
			r.fieldString("kind"),
		} {
			if value == "busy_state_update" ||
				value == "busy_state_updated" ||
				value == "busy_state" {
				return true
			}
		}
		return strings.Contains(strings.ToLower(msg), "busy state")
	default:
		want := string(name)
		return event == want || msg == want || r.fieldString("event") == want
	}
}

// clusterLogParser incrementally parses compact JSONL output from a shard.
// Each stream keeps its own partial-line buffer, so stdout and stderr writes
// cannot splice into one another even when they interleave. Waiters are
// woken on new records and always return on their context deadline.
type clusterLogParser struct {
	mu            sync.Mutex
	records       []clusterLogRecord
	partial       map[string]*bytes.Buffer
	notify        chan struct{}
	closed        bool
	droppedLines  int
	maxPartialLen int
}

func newClusterLogParser() *clusterLogParser {
	return &clusterLogParser{
		partial:       make(map[string]*bytes.Buffer),
		notify:        make(chan struct{}),
		maxPartialLen: 1 << 20,
	}
}

// feed appends bytes from one output stream and emits every complete line.
func (p *clusterLogParser) feed(stream string, data []byte) {
	if len(data) == 0 {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()

	buf := p.partial[stream]
	if buf == nil {
		buf = &bytes.Buffer{}
		p.partial[stream] = buf
	}

	added := false
	for len(data) > 0 {
		idx := bytes.IndexByte(data, '\n')
		if idx < 0 {
			buf.Write(data)
			if buf.Len() > p.maxPartialLen {
				// An unterminated line beyond the guard is not a valid log
				// record; discard it rather than growing without bound.
				buf.Reset()
				p.droppedLines++
			}
			break
		}
		if buf.Len() != 0 {
			buf.Write(data[:idx])
			line := append([]byte(nil), buf.Bytes()...)
			buf.Reset()
			if p.ingestLineLocked(stream, line) {
				added = true
			}
		} else if p.ingestLineLocked(stream, data[:idx]) {
			added = true
		}
		data = data[idx+1:]
	}
	if added {
		p.signalLocked()
	}
}

func (p *clusterLogParser) ingestLineLocked(stream string, line []byte) bool {
	line = bytes.TrimSuffix(line, []byte("\r"))
	trimmed := bytes.TrimSpace(line)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return false
	}

	dec := json.NewDecoder(bytes.NewReader(trimmed))
	dec.UseNumber()
	var fields map[string]any
	if err := dec.Decode(&fields); err != nil {
		p.droppedLines++
		return false
	}
	if fields == nil {
		p.droppedLines++
		return false
	}
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		p.droppedLines++
		return false
	}

	record := clusterLogRecord{
		Index:  len(p.records),
		Stream: stream,
		Raw:    string(line),
		Fields: fields,
	}
	if v, ok := fields["level"].(string); ok {
		record.Level = v
	}
	if v, ok := fields["message"].(string); ok {
		record.Message = v
	}
	p.records = append(p.records, record)
	return true
}

func (p *clusterLogParser) signalLocked() {
	close(p.notify)
	p.notify = make(chan struct{})
}

// mark returns the index of the next record to be parsed. It is the baseline
// for waiters that must ignore output from an earlier process life.
func (p *clusterLogParser) mark() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.records)
}

func (p *clusterLogParser) snapshot() []clusterLogRecord {
	p.mu.Lock()
	defer p.mu.Unlock()
	out := make([]clusterLogRecord, len(p.records))
	copy(out, p.records)
	return out
}

func (p *clusterLogParser) hasNamedEvent(from int, name clusterLogEventName) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if from < 0 {
		from = 0
	}
	for i := from; i < len(p.records); i++ {
		if clusterLogRecordMatchesEvent(p.records[i], name) {
			return true
		}
	}
	return false
}

// waitForRecord blocks until a matching record appears at or after from, the
// context expires, or the parser is closed.
func (p *clusterLogParser) waitForRecord(
	ctx context.Context,
	from int,
	label string,
	match func(clusterLogRecord) bool,
) (clusterLogRecord, error) {
	if from < 0 {
		from = 0
	}
	searched := from
	for {
		p.mu.Lock()
		for i := searched; i < len(p.records); i++ {
			if match(p.records[i]) {
				record := p.records[i]
				p.mu.Unlock()
				return record, nil
			}
		}
		searched = len(p.records)
		if p.closed {
			p.mu.Unlock()
			return clusterLogRecord{}, fmt.Errorf("log wait for %s: parser closed", label)
		}
		notify := p.notify
		p.mu.Unlock()

		select {
		case <-ctx.Done():
			return clusterLogRecord{}, fmt.Errorf("log wait for %s: %w", label, ctx.Err())
		case <-notify:
		}
	}
}

// waitForNamedEvent waits for one of the named lifecycle events. The caller
// supplies the context deadline, normally derived from the generated config.
func (p *clusterLogParser) waitForNamedEvent(
	ctx context.Context,
	from int,
	name clusterLogEventName,
) (clusterLogRecord, error) {
	return p.waitForRecord(ctx, from, string(name), func(r clusterLogRecord) bool {
		return clusterLogRecordMatchesEvent(r, name)
	})
}

// close flushes complete unterminated trailing lines, marks the parser closed
// and wakes every waiter so none can hang after teardown.
func (p *clusterLogParser) close() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	for stream, buf := range p.partial {
		if buf.Len() != 0 {
			p.ingestLineLocked(stream, buf.Bytes())
			buf.Reset()
		}
	}
	p.closed = true
	p.signalLocked()
}

// clusterLogWriter is an io.Writer adapter for one process output stream. It
// keeps raw output for failure diagnostics and feeds the structured parser.
type clusterLogWriter struct {
	parser *clusterLogParser
	stream string
	raw    *acceptanceBuffer
}

func (w *clusterLogWriter) Write(p []byte) (int, error) {
	if w.raw != nil {
		_, _ = w.raw.Write(p)
	}
	if w.parser != nil {
		if w.stream == "" {
			w.parser.feed("stderr", p)
		} else {
			w.parser.feed(w.stream, p)
		}
	}
	return len(p), nil
}

// assertSilenceWindowNoDelivery is the shared negative-assertion helper for
// "no compensation delivery arrives" claims. The window comes from the
// generated config and includes the fixed ticker period and tolerance margin.
func assertSilenceWindowNoDelivery(
	t *testing.T,
	cfg *clusterConfig,
	deliveries <-chan acceptanceDelivery,
	detail func() string,
) {
	t.Helper()
	window := cfg.silenceWindow()
	timer := time.NewTimer(window)
	defer timer.Stop()
	select {
	case delivery := <-deliveries:
		message := fmt.Sprintf(
			"unexpected compensation delivery during silenceWindow %s: compensator=%q repeats=%d original=%x",
			window, delivery.compensator, delivery.repeats, delivery.session.OriginalID(),
		)
		if detail != nil {
			if text := detail(); text != "" {
				message += "\n" + text
			}
		}
		t.Fatal(message)
	case <-timer.C:
	}
}

func TestClusterLogParserPartialLines(t *testing.T) {
	parser := newClusterLogParser()
	defer parser.close()

	line := `{"time":12,"level":"I","message":"front started","ring_idx":0}` + "\n"
	// Split one record across several writes, including in the middle of keys.
	for _, chunk := range []string{line[:7], line[7:29], line[29:51], line[51:]} {
		parser.feed("stderr", []byte(chunk))
	}
	// Non-JSON process diagnostics and malformed objects must be ignored.
	parser.feed("stderr", []byte("bind 127.0.0.1:60000, indexes 1\n"))
	parser.feed("stderr", []byte(`{"message":`+"\n"))
	parser.feed("stderr", []byte(`{"message":"index started","ring_idx":1}`+"\r\n"))

	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	record, err := parser.waitForNamedEvent(ctx, 0, clusterLogEventStartup)
	if err != nil {
		t.Fatalf("wait startup: %v", err)
	}
	if record.Message != "front started" || record.fieldString("ring_idx") != "0" {
		t.Fatalf("unexpected startup record: %+v", record)
	}
	if len(parser.snapshot()) != 2 {
		t.Fatalf("parsed %d records, want 2 (one valid non-startup after malformed)", len(parser.snapshot()))
	}
}

func TestClusterLogParserInterleavedStreams(t *testing.T) {
	parser := newClusterLogParser()
	defer parser.close()

	stdoutWriter := &clusterLogWriter{parser: parser, stream: "stdout"}
	stderrWriter := &clusterLogWriter{parser: parser, stream: "stderr"}

	stdoutLine := `{"time":1,"level":"I","event":"isolation_finish","ring_idx":0,"index_idx":0,"lost_host_id":1,"epoch":0,"phase":"apply","outcome":"applied"}` + "\n"
	stderrLine := `{"time":2,"level":"I","event":"isolation_capture_finish","ring_idx":0,"index_idx":0,"lost_host_id":1,"epoch":0,"point_host":1,"point_slice":"1","kind":"capture_finish","n":0,"phase":"apply","outcome":"applied"}` + "\n"

	// Interleave fragments from two streams; each stream's partial buffer must
	// stay independent.
	if _, err := stdoutWriter.Write([]byte(stdoutLine[:20])); err != nil {
		t.Fatal(err)
	}
	if _, err := stderrWriter.Write([]byte(stderrLine[:25])); err != nil {
		t.Fatal(err)
	}
	if _, err := stdoutWriter.Write([]byte(stdoutLine[20:])); err != nil {
		t.Fatal(err)
	}
	if _, err := stderrWriter.Write([]byte(stderrLine[25:])); err != nil {
		t.Fatal(err)
	}

	records := parser.snapshot()
	if len(records) != 2 {
		t.Fatalf("parsed %d records, want 2: %+v", len(records), records)
	}
	if records[0].Stream != "stdout" || records[1].Stream != "stderr" {
		t.Fatalf("stream attribution = %q, %q; want stdout, stderr", records[0].Stream, records[1].Stream)
	}

	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if _, err := parser.waitForNamedEvent(ctx, 0, clusterLogEventIsolationFinish); err != nil {
		t.Fatalf("wait isolation finish: %v", err)
	}
	if _, err := parser.waitForNamedEvent(ctx, 0, clusterLogEventCaptureFinish); err != nil {
		t.Fatalf("wait capture finish: %v", err)
	}
}

func TestClusterLogParserNamedEventWaiters(t *testing.T) {
	parser := newClusterLogParser()
	defer parser.close()

	lines := []string{
		// The diagnostic restart startup record precedes readiness and must
		// not satisfy the startup readiness waiter.
		`{"level":"I","message":"startup_recovery","event":"startup_recovery","ring_idx":0,"index_idx":0,"host_id":0,"state":"3","epoch":0,"durable_prior_state":true,"restart_phase":"isolating"}`,
		`{"level":"I","message":"front started","ring_idx":0}`,
		`{"level":"I","event":"isolation_start","ring_idx":0,"index_idx":0,"lost_host_id":1,"epoch":2,"cutoff":"2","point_host":1,"point_slice":"1","phase":"commit","outcome":"applied"}`,
		`{"level":"I","event":"self_isolate","message":"restart_self_isolate","ring_idx":0,"index_idx":0,"lost_host_id":1,"epoch":2,"cutoff":"2","point_host":1,"point_slice":"4","branch":"immediate_finalization"}`,
		`{"level":"I","event":"isolation_capture_finish","ring_idx":0,"index_idx":0,"lost_host_id":1,"epoch":2,"point_host":1,"point_slice":"3","kind":"capture_finish","n":0,"phase":"apply","outcome":"applied"}`,
		`{"level":"I","event":"isolation_finish","ring_idx":0,"index_idx":0,"lost_host_id":1,"epoch":2,"phase":"apply","outcome":"applied"}`,
		`{"level":"I","event":"self_isolate","message":"restart_self_isolate","ring_idx":0,"index_idx":0,"lost_host_id":1,"epoch":2,"outcome":"applied","restart_phase":"operational"}`,
		`{"level":"I","message":"client reported its load","force":"red"}`,
	}
	for _, line := range lines {
		parser.feed("stderr", []byte(line+"\n"))
	}

	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()

	startupRecovery, err := parser.waitForNamedEvent(ctx, 0, clusterLogEventStartupRecovery)
	if err != nil {
		t.Fatalf("startup_recovery waiter: %v", err)
	}
	if startupRecovery.fieldString("host_id") != "0" ||
		startupRecovery.fieldString("state") != "3" ||
		startupRecovery.fieldString("restart_phase") != "isolating" {
		t.Fatalf("startup_recovery fields: %+v", startupRecovery.Fields)
	}
	if durable, ok := startupRecovery.fieldBool("durable_prior_state"); !ok || !durable {
		t.Fatalf("startup_recovery durable_prior_state: %+v", startupRecovery.Fields)
	}

	startup, err := parser.waitForNamedEvent(ctx, 0, clusterLogEventStartup)
	if err != nil {
		t.Fatalf("startup waiter: %v", err)
	}
	if startup.Message != "front started" {
		t.Fatalf("startup waiter matched %+v, want front started readiness", startup)
	}
	if startup.Index <= startupRecovery.Index {
		t.Fatalf("startup waiter index %d must follow startup_recovery index %d", startup.Index, startupRecovery.Index)
	}
	start, err := parser.waitForNamedEvent(ctx, startup.Index+1, clusterLogEventIsolationStart)
	if err != nil {
		t.Fatalf("isolation_start waiter: %v", err)
	}
	clusterLogRequireStableLifecycle(t, start, "isolation_start", "commit", "applied")
	if start.fieldString("lost_host_id") != "1" || start.fieldString("epoch") != "2" {
		t.Fatalf("isolation_start fields: %+v", start.Fields)
	}
	self, err := parser.waitForNamedEvent(ctx, start.Index+1, clusterLogEventSelfIsolateBranch)
	if err != nil {
		t.Fatalf("self_isolate branch waiter: %v", err)
	}
	if self.fieldString("branch") != "immediate_finalization" {
		t.Fatalf("self_isolate branch = %q", self.fieldString("branch"))
	}
	if self.fieldString("lost_host_id") != "1" || self.fieldString("cutoff") != "2" ||
		self.fieldString("point_host") != "1" || self.fieldString("point_slice") != "4" {
		t.Fatalf("self_isolate branch fields: %+v", self.Fields)
	}
	finish, err := parser.waitForNamedEvent(ctx, self.Index+1, clusterLogEventCaptureFinish)
	if err != nil {
		t.Fatalf("capture_finish waiter: %v", err)
	}
	clusterLogRequireStableLifecycle(t, finish, "isolation_capture_finish", "apply", "applied")
	if finish.fieldString("kind") != "capture_finish" {
		t.Fatalf("capture_finish kind = %q", finish.fieldString("kind"))
	}
	isoFinish, err := parser.waitForNamedEvent(ctx, finish.Index+1, clusterLogEventIsolationFinish)
	if err != nil {
		t.Fatalf("isolation_finish waiter: %v", err)
	}
	clusterLogRequireStableLifecycle(t, isoFinish, "isolation_finish", "apply", "applied")
	completion, err := parser.waitForNamedEvent(ctx, isoFinish.Index+1, clusterLogEventSelfIsolateComplete)
	if err != nil {
		t.Fatalf("self_isolate completion waiter: %v", err)
	}
	if completion.eventName() != "self_isolate" ||
		completion.fieldString("outcome") != "applied" ||
		completion.fieldString("restart_phase") != "operational" {
		t.Fatalf("self_isolate completion fields: %+v", completion.Fields)
	}
	if !clusterLogRecordMatchesEvent(completion, clusterLogEventSelfIsolate) {
		t.Fatalf("broad self_isolate matcher must keep matching the completion record: %+v", completion.Fields)
	}
	busy, err := parser.waitForNamedEvent(ctx, completion.Index+1, clusterLogEventBusyStateUpdate)
	if err != nil {
		t.Fatalf("busy state waiter: %v", err)
	}
	if busy.fieldString("force") != "red" {
		t.Fatalf("busy force = %q", busy.fieldString("force"))
	}
}

func TestClusterLogParserRestartLifecycleContract(t *testing.T) {
	parser := newClusterLogParser()
	defer parser.close()

	lines := []string{
		// Missing required field and wrong durable type must not match.
		`{"level":"I","message":"startup_recovery","event":"startup_recovery","ring_idx":0,"index_idx":0,"host_id":0,"state":"3","epoch":0,"restart_phase":"isolating"}`,
		`{"level":"I","message":"startup_recovery","event":"startup_recovery","ring_idx":0,"index_idx":0,"host_id":0,"state":"3","epoch":0,"durable_prior_state":"true","restart_phase":"isolating"}`,
		// Branch missing point_slice, unknown branch and valid branch.
		`{"level":"I","event":"self_isolate","message":"restart_self_isolate","ring_idx":0,"index_idx":0,"lost_host_id":0,"epoch":1,"cutoff":"3","point_host":0,"branch":"immediate_finalization"}`,
		`{"level":"I","event":"self_isolate","message":"restart_self_isolate","ring_idx":0,"index_idx":0,"lost_host_id":0,"epoch":1,"cutoff":"3","point_host":0,"point_slice":"4","branch":"await_capture"}`,
		// Completion with the wrong outcome and a valid completion.
		`{"level":"I","event":"self_isolate","message":"restart_self_isolate","ring_idx":0,"index_idx":0,"lost_host_id":0,"epoch":1,"outcome":"rejected","restart_phase":"operational"}`,
		// A startup readiness record still matches startup.
		`{"level":"I","message":"front started","ring_idx":0}`,
	}
	for _, line := range lines {
		parser.feed("stderr", []byte(line+"\n"))
	}
	records := parser.snapshot()
	startupMatches := 0
	recoveryMatches := 0
	branchMatches := 0
	completionMatches := 0
	for _, record := range records {
		if clusterLogRecordMatchesEvent(record, clusterLogEventStartup) {
			startupMatches++
			if record.Message != "front started" {
				t.Fatalf("startup matcher matched non-readiness record: %+v", record)
			}
		}
		if clusterLogRecordMatchesEvent(record, clusterLogEventStartupRecovery) {
			recoveryMatches++
		}
		if clusterLogRecordMatchesEvent(record, clusterLogEventSelfIsolateBranch) {
			branchMatches++
		}
		if clusterLogRecordMatchesEvent(record, clusterLogEventSelfIsolateComplete) {
			completionMatches++
		}
	}
	if startupMatches != 1 || recoveryMatches != 0 || branchMatches != 0 || completionMatches != 0 {
		t.Fatalf(
			"invalid lifecycle records matched: startup=%d recovery=%d branch=%d completion=%d",
			startupMatches, recoveryMatches, branchMatches, completionMatches,
		)
	}

	// Valid records satisfy their exact contracts.
	valid := []string{
		`{"level":"I","message":"startup_recovery","event":"startup_recovery","ring_idx":0,"index_idx":0,"host_id":0,"state":"3","epoch":0,"durable_prior_state":false,"restart_phase":"idle"}`,
		`{"level":"I","event":"self_isolate","message":"restart_self_isolate","ring_idx":0,"index_idx":0,"lost_host_id":0,"epoch":1,"cutoff":"3","point_host":0,"point_slice":"4","branch":"await_capture_finish"}`,
		`{"level":"I","event":"self_isolate","message":"restart_self_isolate","ring_idx":0,"index_idx":0,"lost_host_id":0,"epoch":1,"outcome":"applied","restart_phase":"operational"}`,
	}
	parser2 := newClusterLogParser()
	defer parser2.close()
	for _, line := range valid {
		parser2.feed("stderr", []byte(line+"\n"))
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if _, err := parser2.waitForNamedEvent(ctx, 0, clusterLogEventStartupRecovery); err != nil {
		t.Fatalf("valid startup_recovery waiter: %v", err)
	}
	branch, err := parser2.waitForNamedEvent(ctx, 0, clusterLogEventSelfIsolateBranch)
	if err != nil {
		t.Fatalf("valid branch waiter: %v", err)
	}
	if branch.fieldString("branch") != "await_capture_finish" {
		t.Fatalf("valid branch = %q", branch.fieldString("branch"))
	}
	completion, err := parser2.waitForNamedEvent(ctx, branch.Index+1, clusterLogEventSelfIsolateComplete)
	if err != nil {
		t.Fatalf("valid completion waiter: %v", err)
	}
	if completion.fieldString("outcome") != "applied" {
		t.Fatalf("valid completion = %+v", completion.Fields)
	}
}

func TestClusterLogParserBaselineAndDeadline(t *testing.T) {
	parser := newClusterLogParser()
	defer parser.close()

	parser.feed("stderr", []byte(`{"level":"I","message":"front started"}`+"\n"))
	baseline := parser.mark()

	// The earlier startup record is before the baseline and must not match.
	shortCtx, cancelShort := context.WithTimeout(context.Background(), 25*time.Millisecond)
	defer cancelShort()
	began := time.Now()
	if _, err := parser.waitForNamedEvent(shortCtx, baseline, clusterLogEventStartup); err == nil {
		t.Fatal("waiter matched a record before the baseline")
	} else if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("deadline error = %v, want context.DeadlineExceeded", err)
	}
	if elapsed := time.Since(began); elapsed > time.Second {
		t.Fatalf("deadline waiter took %s, want bounded by context", elapsed)
	}

	// A record arriving after the baseline wakes a waiter immediately.
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	done := make(chan clusterLogRecord, 1)
	errs := make(chan error, 1)
	go func() {
		record, err := parser.waitForNamedEvent(ctx, baseline, clusterLogEventStartup)
		if err != nil {
			errs <- err
			return
		}
		done <- record
	}()
	parser.feed("stderr", []byte(`{"level":"I","message":"front started"}`+"\n"))
	select {
	case record := <-done:
		if record.Index < baseline {
			t.Fatalf("matched pre-baseline record index %d (baseline %d)", record.Index, baseline)
		}
	case err := <-errs:
		t.Fatalf("waiter after feed: %v", err)
	case <-ctx.Done():
		t.Fatalf("waiter did not wake on new record: %v", ctx.Err())
	}
}

func TestClusterLogSilenceWindowMonotonicDependence(t *testing.T) {
	baseCfg := &clusterConfig{timing: defaultClusterTiming()}
	base := baseCfg.silenceWindow()
	want := baseCfg.timing.shardPulseTimeout +
		baseCfg.timing.compensationDelay +
		baseCfg.timing.isolationWindow +
		baseCfg.timing.compensatorDelay +
		baseCfg.compensationTickerPeriod() +
		baseCfg.deadlineMargin()
	if base != want {
		t.Fatalf("silenceWindow = %s, want sum of config terms, ticker and margin %s", base, want)
	}

	const delta = 250 * time.Millisecond
	cases := []struct {
		name   string
		mutate func(*clusterTiming)
	}{
		{"shard_pulse_timeout", func(tm *clusterTiming) { tm.shardPulseTimeout += delta }},
		{"compensation_delay", func(tm *clusterTiming) { tm.compensationDelay += delta }},
		{"isolation_window_ms", func(tm *clusterTiming) { tm.isolationWindow += delta }},
		{"compensator_delay", func(tm *clusterTiming) { tm.compensatorDelay += delta }},
		{"deadline_margin", func(tm *clusterTiming) { tm.deadlineMargin += delta }},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			timing := defaultClusterTiming()
			tc.mutate(&timing)
			changed := (&clusterConfig{timing: timing}).silenceWindow()
			if changed != base+delta {
				t.Fatalf("raising %s by %s changed silenceWindow from %s to %s, want %s",
					tc.name, delta, base, changed, base+delta)
			}
			if changed <= base {
				t.Fatalf("silenceWindow did not increase monotonically for %s", tc.name)
			}
		})
	}

	// The fixed 500ms compensation ticker and the tolerance margin are both
	// part of the window even when every configured timeout is zero.
	tickerOnly := (&clusterConfig{timing: clusterTiming{deadlineMargin: 7 * time.Millisecond}}).silenceWindow()
	wantTickerOnly := clusterCompensationTickerPeriod + 7*time.Millisecond
	if tickerOnly != wantTickerOnly {
		t.Fatalf("zero-timeout silenceWindow = %s, want ticker+margin %s", tickerOnly, wantTickerOnly)
	}
}
