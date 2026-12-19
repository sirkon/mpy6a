package mpy6a

import (
	"fmt"
	"sync"
)

// deliveryManager owns per-connection compensation delivery reassembly and
// callback dispatch. Inbound delivery frames are processed by the connection
// read loop; callbacks always run on separate goroutines so slow user code
// never delays acknowledgements or the read loop.
type deliveryManager struct {
	conn *connection

	mu              sync.Mutex
	compensatorName string
	callback        Compensator
	deliveries      map[U128]*deliveryState
}

// deliveryState tracks one active delivery session's reassembly state.
type deliveryState struct {
	originalID U128
	repeats    uint64
	headFinal  bool
	stored     []byte
	lastSeq    uint64
	final      bool
	finalSeq   uint64
	dispatched bool
}

func newDeliveryManager(conn *connection) *deliveryManager {
	return &deliveryManager{
		conn:       conn,
		deliveries: make(map[U128]*deliveryState),
	}
}

// registerCompensator installs the declared/confirmed compensator name and
// optional callback used for inbound compensation deliveries on this connection.
// It is the internal registration hook wired by the listener, direct connection
// setup, and Connection.SetCompensator.
func (m *deliveryManager) registerCompensator(name string, callback Compensator) {
	m.mu.Lock()
	m.compensatorName = name
	m.callback = callback
	m.mu.Unlock()
}

// clear drops all in-flight reassembly state when the connection terminates,
// releasing buffered partial delivery payloads.
func (m *deliveryManager) clear() {
	m.mu.Lock()
	m.deliveries = make(map[U128]*deliveryState)
	m.mu.Unlock()
}

// registerCompensator is the connection-level hook for wiring the delivery
// consumer. Direct and reverse handshakes call it once the compensator name is
// confirmed, and Connection.SetCompensator calls it to install or replace the
// callback. Tests use it to script delivery frames on a live connection.
func (c *connection) registerCompensator(name string, callback Compensator) {
	if c.delivery != nil {
		c.delivery.registerCompensator(name, callback)
	}
}

func deliveryProtocolViolation(format string, args ...any) error {
	return &CodecError{
		Code: codeProtocolError,
		Err:  fmt.Errorf("mpy6a: compensation delivery: "+format, args...),
	}
}

// handleFrame consumes one decoded compensation_delivery frame. It performs
// reassembly and writes the cumulative acknowledgement synchronously on the
// read goroutine; callbacks are dispatched asynchronously only after the
// final frame's acknowledgement has been written.
func (m *deliveryManager) handleFrame(args wireCompensationDelivery) error {
	id := args.SessionID
	head, isHead := args.Meta.(wireDeliveryHead)
	cont, isCont := args.Meta.(wireDeliveryContinuation)
	if !isHead && !isCont {
		return deliveryProtocolViolation("unknown metadata for session %x", id)
	}

	m.mu.Lock()
	callback := m.callback
	compName := m.compensatorName
	if callback == nil {
		m.mu.Unlock()
		return deliveryProtocolViolation("session %x delivered without a registered compensator", id)
	}

	st := m.deliveries[id]
	var (
		ackSeq     uint64
		dispatch   bool
		stored     []byte
		originalID U128
		repeats    uint64
	)

	if isHead {
		if st == nil {
			st = &deliveryState{
				originalID: head.OriginalID,
				repeats:    head.Repeats,
				headFinal:  args.Final,
				lastSeq:    0,
				finalSeq:   0,
			}
			st.stored = append(st.stored, args.Payload...)
			if args.Final {
				st.final = true
				st.finalSeq = 0
			}
			m.deliveries[id] = st
			ackSeq = 0
			if args.Final {
				st.dispatched = true
				stored = st.stored
				st.stored = nil
				dispatch = true
				originalID = st.originalID
				repeats = st.repeats
			}
		} else {
			// A repeated head is a retransmission of sequence 0. It must
			// describe the same delivery; bytes are not appended again.
			if st.originalID != head.OriginalID || st.repeats != head.Repeats || st.headFinal != args.Final {
				m.mu.Unlock()
				return deliveryProtocolViolation("conflicting head metadata for session %x", id)
			}
			ackSeq = st.lastSeq
		}
	} else {
		seq := cont.SeqID
		if seq == 0 {
			m.mu.Unlock()
			return deliveryProtocolViolation("continuation with sequence 0 for session %x", id)
		}
		if st == nil {
			m.mu.Unlock()
			return deliveryProtocolViolation("continuation before head for session %x", id)
		}

		switch {
		case seq <= st.lastSeq:
			// Duplicate retransmit: acknowledge the cumulative sequence
			// without appending bytes. Final metadata must still agree with
			// the frame originally received at that sequence.
			if args.Final {
				if !st.final || seq != st.finalSeq {
					m.mu.Unlock()
					return deliveryProtocolViolation("conflicting final metadata for duplicate sequence %d of session %x", seq, id)
				}
			} else if st.final && seq == st.finalSeq {
				m.mu.Unlock()
				return deliveryProtocolViolation("duplicate final frame lacks final flag for session %x", id)
			}
			ackSeq = st.lastSeq
		case seq == st.lastSeq+1:
			if st.final {
				m.mu.Unlock()
				return deliveryProtocolViolation("continuation sequence %d beyond final sequence %d for session %x", seq, st.finalSeq, id)
			}
			st.stored = append(st.stored, args.Payload...)
			st.lastSeq = seq
			ackSeq = seq
			if args.Final {
				st.final = true
				st.finalSeq = seq
				st.dispatched = true
				stored = st.stored
				st.stored = nil
				dispatch = true
				originalID = st.originalID
				repeats = st.repeats
			}
		default:
			expected := st.lastSeq + 1
			m.mu.Unlock()
			return deliveryProtocolViolation("sequence gap for session %x: got %d, want %d", id, seq, expected)
		}
	}
	m.mu.Unlock()

	if err := m.sendAck(id, ackSeq); err != nil {
		return err
	}
	if dispatch {
		m.dispatchCallback(id, compName, callback, originalID, repeats, stored)
	}
	return nil
}

func (m *deliveryManager) sendAck(id U128, seq uint64) error {
	c := m.conn
	err := c.send(c.Context(), opCommitCompensationAck, wireCommitCompensationDelivery{
		SessionID: id,
		SeqID:     seq,
	})
	if err == nil {
		return nil
	}
	if term := c.Err(); term != nil {
		return term
	}
	return err
}

func (m *deliveryManager) dispatchCallback(
	sessionID U128,
	compName string,
	callback Compensator,
	originalID U128,
	repeats uint64,
	stored []byte,
) {
	c := m.conn
	go func() {
		defer func() {
			if r := recover(); r != nil {
				c.reportError(fmt.Errorf("mpy6a: compensator callback panic: %v", r))
			}
		}()
		// The delivered handle uses the active delivery session id
		// internally while exposing the head's original id and repeats.
		sess := newSession(c, sessionID, originalID, repeats)
		if err := callback(compName, repeats, stored, sess); err != nil {
			c.reportError(err)
		}
	}()
}
