package mpy6a

import (
	"errors"
	"time"
)

var errLivenessTimeout = errors.New("mpy6a: connection liveness timeout")

// touch records inbound activity for the liveness loop. Any received bytes
// reset the inbound silence clock. Only coalesced wakeups are sent through the
// channel; the timestamp is kept so a delayed wakeup still measures silence
// from when the bytes actually arrived.
func (c *connection) touch() {
	now := c.clock.Now()
	c.activityMu.Lock()
	c.activityPending = true
	c.activityTime = now
	c.activityMu.Unlock()
	select {
	case c.activity <- struct{}{}:
	default:
	}
}

func (c *connection) takeActivity() (time.Time, bool) {
	c.activityMu.Lock()
	defer c.activityMu.Unlock()
	if !c.activityPending {
		return time.Time{}, false
	}
	at := c.activityTime
	c.activityPending = false
	return at, true
}

func resetTimer(timer Timer, d time.Duration) {
	select {
	case <-timer.C():
	default:
	}
	timer.Reset(d)
}

// livenessLoop implements client-side connection liveness with the injected
// clock:
//
//   - any inbound frame resets inbound silence;
//   - after pingTimeout of silence the client sends ping;
//   - after another full pingTimeout without inbound bytes the connection
//     fails with TimeoutError.
func (c *connection) livenessLoop(pingTimeout time.Duration) {
	defer c.wg.Done()
	if pingTimeout <= 0 {
		pingTimeout = time.Duration(defaultClientPingTimeoutS) * time.Second
	}
	timer := c.clock.NewTimer(pingTimeout)
	defer timer.Stop()

	pingOutstanding := false

	applyActivity := func() bool {
		at, ok := c.takeActivity()
		if !ok {
			return false
		}
		pingOutstanding = false
		remaining := pingTimeout - c.clock.Now().Sub(at)
		if remaining < 0 {
			remaining = 0
		}
		resetTimer(timer, remaining)
		return true
	}

	drainActivity := func() {
		for {
			select {
			case <-c.activity:
			default:
				return
			}
		}
	}

	for {
		select {
		case <-c.done:
			return
		case <-c.ctx.Done():
			return
		case <-c.activity:
			applyActivity()
		case <-timer.C():
			// Any new inbound bytes, including a coalesced notification that
			// arrived alongside the timer, win over the timeout transition.
			drainActivity()
			if applyActivity() {
				continue
			}
			if !pingOutstanding {
				pingOutstanding = true
				resetTimer(timer, pingTimeout)
				c.sendAsync(opPing, wireEmpty{})
			} else {
				c.fail(&TimeoutError{Err: errLivenessTimeout})
				return
			}
		}
	}
}
