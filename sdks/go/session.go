package mpy6a

import (
	"context"
	"errors"
	"sync"
	"time"
)

// pulseCmdKind identifies scheduler commands.
type pulseCmdKind uint8

const (
	pulseCmdAdd pulseCmdKind = iota
	pulseCmdRemove
)

type pulseCommand struct {
	kind    pulseCmdKind
	session U128
	ack     chan struct{}
}

// pulseScheduler owns the per-session pulse timers for one connection. It is
// connection-scoped so all timers stop when the connection is lost.
type pulseScheduler struct {
	conn     *connection
	interval time.Duration
	clock    Clock
	cmds     chan pulseCommand
}

func newPulseScheduler(conn *connection, interval time.Duration) *pulseScheduler {
	if interval <= 0 {
		interval = time.Duration(defaultClientPulseRefreshMs) * time.Millisecond
	}
	return &pulseScheduler{
		conn:     conn,
		interval: interval,
		clock:    conn.clock,
		cmds:     make(chan pulseCommand, 16),
	}
}

func (s *pulseScheduler) request(kind pulseCmdKind, id U128) {
	cmd := pulseCommand{kind: kind, session: id, ack: make(chan struct{})}
	select {
	case s.cmds <- cmd:
	case <-s.conn.done:
		return
	}
	select {
	case <-cmd.ack:
	case <-s.conn.done:
	}
}

func (s *pulseScheduler) run() {
	defer s.conn.wg.Done()

	due := make(map[U128]time.Time)
	var timer Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	var timerCh <-chan time.Time

	arm := func() {
		if len(due) == 0 {
			if timer != nil {
				timer.Stop()
			}
			timerCh = nil
			return
		}
		var earliest time.Time
		first := true
		for _, at := range due {
			if first || at.Before(earliest) {
				earliest = at
				first = false
			}
		}
		wait := earliest.Sub(s.clock.Now())
		if wait < 0 {
			wait = 0
		}
		if timer == nil {
			timer = s.clock.NewTimer(wait)
		} else {
			resetTimer(timer, wait)
		}
		timerCh = timer.C()
	}

	for {
		select {
		case <-s.conn.done:
			return
		case <-s.conn.ctx.Done():
			return
		case cmd := <-s.cmds:
			switch cmd.kind {
			case pulseCmdAdd:
				due[cmd.session] = s.clock.Now().Add(s.interval)
			case pulseCmdRemove:
				delete(due, cmd.session)
			}
			arm()
			close(cmd.ack)
		case <-timerCh:
			now := s.clock.Now()
			var fired []U128
			for id, at := range due {
				if !at.After(now) {
					fired = append(fired, id)
					due[id] = now.Add(s.interval)
				}
			}
			arm()
			for _, id := range fired {
				s.conn.sendScheduledPulse(id)
			}
		}
	}
}

func (c *connection) startSessionPulse(id U128) {
	if c.pulseSched != nil {
		c.pulseSched.request(pulseCmdAdd, id)
	}
}

func (c *connection) stopSessionPulse(id U128) {
	if c.pulseSched != nil {
		c.pulseSched.request(pulseCmdRemove, id)
	}
}

func (c *connection) sendScheduledPulse(id U128) {
	if c.Err() != nil {
		return
	}
	req, err := c.registerPending(pendingKey{kind: pendingPulse, session: id})
	if err != nil {
		return
	}
	c.sendAsync(opPulse, wirePulse{SessionID: id})
	c.tasks.spawn(func() {
		select {
		case res := <-req.done:
			if res.err != nil {
				c.reportError(res.err)
				return
			}
			if res.frame.Op != opCommitPulse {
				c.reportError(&CodecError{
					Code: codeProtocolError,
					Err:  errors.New("mpy6a: unexpected pulse commit frame"),
				})
				return
			}
			args, ok := res.frame.Args.(wireCommitSession)
			if !ok {
				c.reportError(&CodecError{
					Code: codeProtocolError,
					Err:  errors.New("mpy6a: malformed commit_pulse arguments"),
				})
				return
			}
			if args.Err != nil {
				pe := args.Err.protocolError()
				c.reportError(pe)
				if !pe.Repeatable {
					c.stopSessionPulse(id)
				}
			}
		case <-c.done:
		}
	})
}

// session is the connection-backed Session handle. Mutating operations are
// serialized by sem; pulses run independently on the connection scheduler.
type session struct {
	conn       *connection
	id         U128
	originalID U128
	repeats    uint64

	sem           chan struct{}
	pulseStopOnce sync.Once
}

func newSession(conn *connection, activeID, originalID U128, repeats uint64) *session {
	s := &session{
		conn:       conn,
		id:         activeID,
		originalID: originalID,
		repeats:    repeats,
		sem:        make(chan struct{}, 1),
	}
	s.sem <- struct{}{}
	if conn != nil {
		conn.startSessionPulse(activeID)
	}
	return s
}

func (s *session) OriginalID() U128 {
	return s.originalID
}

func (s *session) Repeats() uint64 {
	return s.repeats
}

func (s *session) stopPulse() {
	s.pulseStopOnce.Do(func() {
		if s.conn != nil {
			s.conn.stopSessionPulse(s.id)
		}
	})
}

func (s *session) acquireSerializer(ctx context.Context) error {
	select {
	case <-s.sem:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	case <-s.conn.Done():
		return s.conn.Err()
	}
}

func (s *session) releaseSerializer() {
	s.sem <- struct{}{}
}

func pendingKindForOp(op wireOp) pendingKind {
	switch op {
	case opAppend:
		return pendingAppend
	case opOverwrite:
		return pendingOverwrite
	case opCloseSession:
		return pendingClose
	case opRepeat:
		return pendingRepeat
	default:
		return 0
	}
}

func (s *session) applyMutationCommit(op wireOp, frame decodedFrame) error {
	if frame.Op != opCommitAppend && frame.Op != opCommitOverwrite &&
		frame.Op != opCommitClose && frame.Op != opCommitRepeat {
		return &CodecError{
			Code: codeProtocolError,
			Err:  errors.New("mpy6a: unexpected session commit operation"),
		}
	}
	args, ok := frame.Args.(wireCommitSession)
	if !ok {
		return &CodecError{
			Code: codeProtocolError,
			Err:  errors.New("mpy6a: malformed session commit arguments"),
		}
	}
	if args.Err != nil {
		pe := args.Err.protocolError()
		if !pe.Repeatable {
			s.stopPulse()
		}
		return pe
	}
	if op == opCloseSession || op == opRepeat {
		s.stopPulse()
	}
	return nil
}

// drainCancelledMutation keeps the session serializer occupied after a
// post-write cancellation until the pending commit is consumed or the
// connection fails, then releases the serializer.
func (s *session) drainCancelledMutation(req *pendingRequest, op wireOp) bool {
	return s.conn.tasks.spawn(func() {
		defer s.releaseSerializer()
		select {
		case res := <-req.done:
			if res.err == nil {
				_ = s.applyMutationCommit(op, res.frame)
			}
		case <-s.conn.Done():
			select {
			case res := <-req.done:
				if res.err == nil {
					_ = s.applyMutationCommit(op, res.frame)
				}
			default:
			}
		}
	})
}

func (s *session) mutate(ctx context.Context, op wireOp, args wireArgs, validate func() error) error {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := validate(); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.acquireSerializer(ctx); err != nil {
		return err
	}
	handedOff := false
	defer func() {
		if !handedOff {
			s.releaseSerializer()
		}
	}()

	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.conn.Err(); err != nil {
		return err
	}
	key := pendingKey{kind: pendingKindForOp(op), session: s.id}
	req, err := s.conn.registerPending(key)
	if err != nil {
		return err
	}
	outcome, err := s.conn.sendStatus(ctx, op, args)
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil && errors.Is(err, ctxErr) && outcome == sendWritten {
			handedOff = s.drainCancelledMutation(req, op)
			return ctxErr
		}
		s.conn.cancelPending(req, err)
		if ctxErr := ctx.Err(); ctxErr != nil && errors.Is(err, ctxErr) {
			return ctxErr
		}
		return err
	}

	frame, err := s.conn.awaitPending(ctx, req)
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil && errors.Is(err, ctxErr) {
			handedOff = s.drainCancelledMutation(req, op)
			return ctxErr
		}
		s.conn.cancelPending(req, err)
		return err
	}
	return s.applyMutationCommit(op, frame)
}

func (s *session) Append(payload []byte) error {
	return s.AppendContext(context.Background(), payload)
}

func (s *session) AppendContext(ctx context.Context, payload []byte) error {
	return s.mutate(ctx, opAppend, wireAppend{SessionID: s.id, Payload: payload}, func() error {
		return validateAppendArgs(s.id, payload)
	})
}

func (s *session) Overwrite(payload []byte) error {
	return s.OverwriteContext(context.Background(), payload)
}

func (s *session) OverwriteContext(ctx context.Context, payload []byte) error {
	return s.mutate(ctx, opOverwrite, wireOverwrite{SessionID: s.id, Payload: payload}, func() error {
		return validateOverwriteArgs(s.id, payload)
	})
}

func (s *session) Close() error {
	return s.CloseContext(context.Background())
}

func (s *session) CloseContext(ctx context.Context) error {
	return s.mutate(ctx, opCloseSession, wireCloseSession{SessionID: s.id}, func() error {
		return nil
	})
}

func (s *session) Repeat(delayS uint32) error {
	return s.RepeatContext(context.Background(), delayS)
}

func (s *session) RepeatContext(ctx context.Context, delayS uint32) error {
	return s.mutate(ctx, opRepeat, wireRepeat{SessionID: s.id, TimeoutSecs: uint64(delayS)}, func() error {
		if delayS == 0 {
			return localError("repeat timeout must be greater than zero")
		}
		return nil
	})
}
