package mpy6a

import "context"

const (
	defaultClientPingTimeoutS   uint16 = 4
	defaultClientPulseRefreshMs uint16 = 1000
)

// Endpoint is a TCP host/port pair.
type Endpoint struct {
	Host string
	Port uint16
}

// BusyForce overrides metric-based load classification: none=0, green=1,
// yellow=2, red=3.
type BusyForce uint8

// RuntimeConfig carries liveness timing overrides and an optional clock.
type RuntimeConfig struct {
	ClientPingTimeoutS   uint16 // 0 -> default 4; nonzero 1..65535
	ClientPulseRefreshMs uint16 // 0 -> default 1000; nonzero 1..65535
	Clock                Clock  // nil -> real clock
}

// ConnectOptions configures a direct connection.
type ConnectOptions struct {
	CompensatorName string
	Compensator     Compensator // required non-nil when CompensatorName is non-empty
	Runtime         RuntimeConfig
	OnError         func(error) // nil discards
}

// ListenOptions configures a reverse listener.
type ListenOptions struct {
	Compensators []string
	Compensator  Compensator
	Runtime      RuntimeConfig
	OnError      func(error) // nil discards
}

// BusyReporter reports local load to the shard.
type BusyReporter interface {
	ReportBusy(cpu, io, mem float32, force BusyForce) error
}

// ClientManager creates direct connections and reverse listeners.
type ClientManager interface {
	Connect(ctx context.Context, opts ConnectOptions, ep Endpoint, omitIndices []uint32) (Connection, error)
	Listen(ctx context.Context, opts ListenOptions, ep Endpoint) (Listener, error)
}

// Listener serves reverse compensation connections.
type Listener interface {
	BusyReporter
	Addr() Endpoint
	Close(ctx context.Context) error
}

// Connection is a direct shard connection bound to its assigned shard index.
// It creates and drives sessions, and can also receive compensation deliveries
// when its handshake declared a non-empty compensator name.
type Connection interface {
	BusyReporter
	Index() uint32
	Create(ctx context.Context, compensator string, payload []byte) (Session, error)
	// SetCompensator installs or replaces the compensation callback for the
	// compensator name declared in the handshake. It is rejected for a
	// creator-only connection that declared no name.
	SetCompensator(callback Compensator) error
	Err() error
	Close(ctx context.Context) error
}

// Session drives one active session.
type Session interface {
	OriginalID() U128
	Repeats() uint64
	Append(ctx context.Context, payload []byte) error
	Overwrite(ctx context.Context, payload []byte) error
	Close(ctx context.Context) error
	Repeat(ctx context.Context, delayS uint32) error
}

// Compensator handles a compensation delivery.
type Compensator func(compensator string, repeats uint64, stored []byte, session Session) error

func (c RuntimeConfig) effectivePingTimeoutS() uint16 {
	if c.ClientPingTimeoutS == 0 {
		return defaultClientPingTimeoutS
	}
	return c.ClientPingTimeoutS
}

func (c RuntimeConfig) effectivePulseRefreshMs() uint16 {
	if c.ClientPulseRefreshMs == 0 {
		return defaultClientPulseRefreshMs
	}
	return c.ClientPulseRefreshMs
}

func (c RuntimeConfig) effectiveClock() Clock {
	return resolveClock(c.Clock)
}

// NewClientManager returns the SDK client manager.
func NewClientManager() ClientManager {
	return &clientManager{}
}

// Compile-time assertions for the public API.
var (
	_ error = (*ProtocolError)(nil)
	_ error = (*TransportError)(nil)
	_ error = (*TimeoutError)(nil)
	_ error = (*LocalError)(nil)
	_ error = (*CodecError)(nil)

	_ Clock  = (*realClock)(nil)
	_ Clock  = realClock{}
	_ Timer  = (*realTimer)(nil)
	_ Ticker = (*realTicker)(nil)

	_ ClientManager = (*clientManager)(nil)
	_ Listener      = (*listener)(nil)
	_ Connection    = (*directConnection)(nil)
	_ Session       = (*session)(nil)
	_ BusyReporter  = (*listener)(nil)
	_ BusyReporter  = (*directConnection)(nil)
	_ ChunkIterator = (*chunkIterator)(nil)
)
