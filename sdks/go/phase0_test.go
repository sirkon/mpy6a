package mpy6a

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"testing"
	"time"
)

func TestRuntimeConfigDefaults(t *testing.T) {
	var zero RuntimeConfig
	if got := zero.effectivePingTimeoutS(); got != 4 {
		t.Fatalf("default ping timeout = %d, want 4", got)
	}
	if got := zero.effectivePulseRefreshMs(); got != 1000 {
		t.Fatalf("default pulse refresh = %d, want 1000", got)
	}
	if got := zero.effectiveClock(); got == nil {
		t.Fatal("effectiveClock returned nil")
	}

	for _, v := range []uint16{1, 42, 65535} {
		cfg := RuntimeConfig{ClientPingTimeoutS: v, ClientPulseRefreshMs: v}
		if got := cfg.effectivePingTimeoutS(); got != v {
			t.Fatalf("ping timeout = %d, want %d", got, v)
		}
		if got := cfg.effectivePulseRefreshMs(); got != v {
			t.Fatalf("pulse refresh = %d, want %d", got, v)
		}
	}

	clk := &fakeClock{}
	cfg := RuntimeConfig{Clock: clk}
	if got := cfg.effectiveClock(); got != clk {
		t.Fatal("effectiveClock did not return injected clock")
	}
}

type fakeClock struct{}

func (*fakeClock) Now() time.Time                 { return time.Time{} }
func (*fakeClock) NewTimer(time.Duration) Timer   { return nil }
func (*fakeClock) NewTicker(time.Duration) Ticker { return nil }

func TestErrorTaxonomy(t *testing.T) {
	cause := errors.New("cause")

	cases := []struct {
		name  string
		err   error
		check func(t *testing.T, err error)
	}{
		{
			name: "protocol",
			err:  fmt.Errorf("wrapped: %w", &ProtocolError{Code: 0x000c, Description: "backpressured", Repeatable: true}),
			check: func(t *testing.T, err error) {
				var target *ProtocolError
				if !errors.As(err, &target) {
					t.Fatal("errors.As failed")
				}
				if target.Code != 0x000c || target.Description != "backpressured" || !target.Repeatable || target.Closes {
					t.Fatalf("unexpected protocol error: %+v", target)
				}
			},
		},
		{
			name: "transport",
			err:  &TransportError{Err: cause},
			check: func(t *testing.T, err error) {
				var target *TransportError
				if !errors.As(err, &target) {
					t.Fatal("errors.As failed")
				}
				if !errors.Is(err, cause) {
					t.Fatal("errors.Is failed for cause")
				}
			},
		},
		{
			name: "timeout",
			err:  &TimeoutError{Err: cause},
			check: func(t *testing.T, err error) {
				var target *TimeoutError
				if !errors.As(err, &target) {
					t.Fatal("errors.As failed")
				}
				if !errors.Is(err, cause) {
					t.Fatal("errors.Is failed for cause")
				}
			},
		},
		{
			name: "local",
			err:  &LocalError{Err: errClosed},
			check: func(t *testing.T, err error) {
				var target *LocalError
				if !errors.As(err, &target) {
					t.Fatal("errors.As failed")
				}
				if !errors.Is(err, errClosed) {
					t.Fatal("errors.Is failed for closed sentinel")
				}
			},
		},
		{
			name: "codec",
			err:  &CodecError{Code: 0x0002, Err: cause},
			check: func(t *testing.T, err error) {
				var target *CodecError
				if !errors.As(err, &target) {
					t.Fatal("errors.As failed")
				}
				if target.Code != 0x0002 {
					t.Fatalf("code = %d, want 2", target.Code)
				}
				if !errors.Is(err, cause) {
					t.Fatal("errors.Is failed for cause")
				}
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if tc.err.Error() == "" {
				t.Fatal("empty error string")
			}
			tc.check(t, tc.err)
		})
	}
}

func TestChunks(t *testing.T) {
	stored := []byte{0x03, 'a', 'b', 'c', 0x00, 0x05, 'h', 'e', 'l', 'l', 'o'}
	it := Chunks(stored)
	var got [][]byte
	for {
		payload, ok, err := it.Next()
		if err != nil {
			t.Fatalf("Next: %v", err)
		}
		if !ok {
			break
		}
		got = append(got, payload)
	}
	if err := it.Err(); err != nil {
		t.Fatalf("Err: %v", err)
	}
	want := [][]byte{[]byte("abc"), []byte(""), []byte("hello")}
	if len(got) != len(want) {
		t.Fatalf("got %d chunks, want %d", len(got), len(want))
	}
	for i := range want {
		if !bytes.Equal(got[i], want[i]) {
			t.Fatalf("chunk %d = %q, want %q", i, got[i], want[i])
		}
	}
	if len(got) > 0 && &got[0][0] != &stored[1] {
		t.Fatal("payload does not alias stored buffer")
	}

	if _, ok, err := Chunks(stored).Next(); err != nil || !ok {
		t.Fatalf("first Next() = ok %v, err %v", ok, err)
	}

	for _, bad := range [][]byte{
		{0x80},           // truncated length prefix
		{0x05, 'a', 'b'}, // truncated payload
		{0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01}, // overflow
	} {
		it := Chunks(bad)
		if _, ok, err := it.Next(); ok || err == nil {
			t.Fatalf("malformed stream %x: ok=%v err=%v", bad, ok, err)
		}
		var codec *CodecError
		if !errors.As(it.Err(), &codec) {
			t.Fatalf("malformed stream %x: Err() = %v, want CodecError", bad, it.Err())
		}
	}
}

func TestNewClientManagerContextStubs(t *testing.T) {
	m := NewClientManager()
	if m == nil {
		t.Fatal("NewClientManager returned nil")
	}
	if _, err := m.Connect(context.Background(), ConnectOptions{}, Endpoint{}, nil); err == nil {
		t.Fatal("Connect stub returned nil error")
	} else {
		var local *LocalError
		if !errors.As(err, &local) {
			t.Fatalf("Connect stub error = %T, want *LocalError", err)
		}
	}
	if _, err := m.Listen(context.Background(), ListenOptions{}, Endpoint{}); err == nil {
		t.Fatal("Listen stub returned nil error")
	}
}
