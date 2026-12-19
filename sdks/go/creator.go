package mpy6a

import (
	"context"
	"errors"
	"fmt"
	"sync/atomic"
)

// validatePayloadCapacity rejects a payload that does not fit in a single
// frame for op. The capacity calculation accounts for the frame prefix, op
// byte, fixed arguments, and the payload's own uvarint length prefix.
func validatePayloadCapacity(op wireOp, args wireArgs, payload []byte, label string) error {
	max := payloadMax(op, args)
	if max <= 0 || len(payload) > max {
		return localError(fmt.Sprintf("%s payload length %d exceeds frame capacity %d", label, len(payload), max))
	}
	return nil
}

func validateCreateArgs(compensator string, payload []byte) error {
	if compensator == "" {
		return localError("create compensator name is empty")
	}
	args := wireCreate{Compensator: compensator}
	return validatePayloadCapacity(opCreate, args, payload, "create")
}

func validateAppendArgs(sessionID U128, payload []byte) error {
	args := wireAppend{SessionID: sessionID}
	return validatePayloadCapacity(opAppend, args, payload, "append")
}

func validateOverwriteArgs(sessionID U128, payload []byte) error {
	args := wireOverwrite{SessionID: sessionID}
	return validatePayloadCapacity(opOverwrite, args, payload, "overwrite")
}

// directConnection is the connection-backed Connection handle.
type directConnection struct {
	conn                *connection
	indexID             uint32
	numIndexes          uint16
	opts                ConnectOptions
	pingTimeoutS        uint16
	pulseRefreshMs      uint16
	shardPingTimeoutS   uint64
	shardPulseTimeoutMs uint64
	nextCorr            atomic.Uint64
}

func (c *directConnection) Index() uint32 {
	return c.indexID
}

func (c *directConnection) Err() error {
	return c.conn.Err()
}

func (c *directConnection) SetCompensator(callback Compensator) error {
	if callback == nil {
		return localError("compensator callback is nil")
	}
	if c.opts.CompensatorName == "" {
		return localError("connection has no handshake compensator name")
	}
	if err := c.conn.Err(); err != nil {
		return err
	}
	c.conn.registerCompensator(c.opts.CompensatorName, callback)
	return nil
}

func (c *directConnection) Close(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return c.conn.abandon(ctx)
}

func (c *directConnection) Create(ctx context.Context, compensator string, payload []byte) (Session, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := validateCreateArgs(compensator, payload); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	corr := c.nextCorr.Add(1)
	args := wireCreate{
		CorrelationID: corr,
		Compensator:   compensator,
		Payload:       payload,
	}
	req, err := c.conn.registerPending(pendingKey{kind: pendingCreate, corr: corr})
	if err != nil {
		return nil, err
	}
	outcome, err := c.conn.sendStatus(ctx, opCreate, args)
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil && errors.Is(err, ctxErr) && outcome == sendWritten {
			c.cleanupCancelledCreate(req)
			return nil, ctxErr
		}
		c.conn.cancelPending(req, err)
		if ctxErr := ctx.Err(); ctxErr != nil && errors.Is(err, ctxErr) {
			return nil, ctxErr
		}
		return nil, err
	}

	frame, err := c.conn.awaitPending(ctx, req)
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil && errors.Is(err, ctxErr) {
			c.cleanupCancelledCreate(req)
			return nil, ctxErr
		}
		c.conn.cancelPending(req, err)
		return nil, err
	}
	if frame.Op != opCommitCreate {
		return nil, &CodecError{
			Code: codeProtocolError,
			Err:  fmt.Errorf("mpy6a: unexpected create commit operation 0x%02x", uint8(frame.Op)),
		}
	}
	commit, ok := frame.Args.(wireCommitCreate)
	if !ok {
		return nil, &CodecError{
			Code: codeProtocolError,
			Err:  errors.New("mpy6a: malformed commit_create arguments"),
		}
	}
	if commit.CorrelationID != corr {
		return nil, &CodecError{
			Code: codeProtocolError,
			Err:  fmt.Errorf("mpy6a: commit_create correlation id %d does not match request %d", commit.CorrelationID, corr),
		}
	}
	if commit.Err != nil {
		return nil, commit.Err.protocolError()
	}
	return newSession(c.conn, commit.SessionID, commit.SessionID, 0), nil
}

// cleanupCancelledCreate consumes the late commit_create for a post-write
// cancelled create. If it committed successfully, it immediately closes the
// otherwise-orphaned active session.
func (c *directConnection) cleanupCancelledCreate(req *pendingRequest) {
	c.conn.tasks.spawn(func() {
		select {
		case res := <-req.done:
			if res.err != nil || res.frame.Op != opCommitCreate {
				return
			}
			commit, ok := res.frame.Args.(wireCommitCreate)
			if !ok || commit.Err != nil {
				return
			}
			closeReq, err := c.conn.registerPending(pendingKey{kind: pendingClose, session: commit.SessionID})
			if err != nil {
				return
			}
			connCtx := c.conn.Context()
			if err := c.conn.send(connCtx, opCloseSession, wireCloseSession{SessionID: commit.SessionID}); err != nil {
				c.conn.cancelPending(closeReq, err)
				return
			}
			_, _ = c.conn.awaitPending(connCtx, closeReq)
		case <-c.conn.Done():
		}
	})
}
