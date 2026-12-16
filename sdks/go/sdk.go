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
	Connect(opts ConnectOptions, ep Endpoint, omitIndices []uint32) (SessionCreator, error)
	ConnectContext(ctx context.Context, opts ConnectOptions, ep Endpoint, omitIndices []uint32) (SessionCreator, error)
	Listen(opts ListenOptions, ep Endpoint) (Listener, error)
	ListenContext(ctx context.Context, opts ListenOptions, ep Endpoint) (Listener, error)
}

// Listener serves reverse compensation connections.
type Listener interface {
	BusyReporter
	Addr() Endpoint
	Close() error
	CloseContext(ctx context.Context) error
}

// SessionCreator creates sessions on its assigned shard index.
type SessionCreator interface {
	BusyReporter
	Index() uint32
	Create(compensator string, payload []byte) (Session, error)
	CreateContext(ctx context.Context, compensator string, payload []byte) (Session, error)
	Err() error
	Close() error
	CloseContext(ctx context.Context) error
}

// Session drives one active session.
type Session interface {
	OriginalID() U128
	Repeats() uint64
	Append(payload []byte) error
	AppendContext(ctx context.Context, payload []byte) error
	Overwrite(payload []byte) error
	OverwriteContext(ctx context.Context, payload []byte) error
	Close() error
	CloseContext(ctx context.Context) error
	Repeat(delayS uint32) error
	RepeatContext(ctx context.Context, delayS uint32) error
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

	_ ClientManager  = (*clientManager)(nil)
	_ Listener       = (*listener)(nil)
	_ SessionCreator = (*sessionCreator)(nil)
	_ Session        = (*session)(nil)
	_ BusyReporter   = (*listener)(nil)
	_ BusyReporter   = (*sessionCreator)(nil)
	_ ChunkIterator  = (*chunkIterator)(nil)
)
