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
	for chunk := range it.Iter() {
		got = append(got, chunk)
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

	// Repeated Iter after clean EOF yields nothing and Err stays nil.
	for chunk := range it.Iter() {
		t.Fatalf("repeated Iter after clean EOF yielded %q", chunk)
	}
	if err := it.Err(); err != nil {
		t.Fatalf("Err after clean EOF = %v", err)
	}

	first := Chunks(stored)
	for chunk := range first.Iter() {
		if !bytes.Equal(chunk, []byte("abc")) {
			t.Fatalf("first Iter chunk = %q, want abc", chunk)
		}
		break
	}

	for _, bad := range [][]byte{
		{0x80},           // truncated length prefix
		{0x05, 'a', 'b'}, // truncated payload
		{0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01}, // overflow
	} {
		it := Chunks(bad)
		for chunk := range it.Iter() {
			t.Fatalf("malformed stream %x yielded %q", bad, chunk)
		}
		err := it.Err()
		var codec *CodecError
		if !errors.As(err, &codec) {
			t.Fatalf("malformed stream %x: Err() = %v, want CodecError", bad, err)
		}
		if got := it.Err(); got != err {
			t.Fatalf("malformed stream %x: repeated Err() = %v, want %v", bad, got, err)
		}
		for chunk := range it.Iter() {
			t.Fatalf("malformed stream %x: Iter after error yielded %q", bad, chunk)
		}
		if got := it.Err(); got != err {
			t.Fatalf("malformed stream %x: Err() after Iter = %v, want %v", bad, got, err)
		}
	}
}

func TestChunksIterStateful(t *testing.T) {
	// Early break advances past the yielded chunk, and later Iter calls
	// resume from the current offset rather than restarting from zero.
	t.Run("resume after break", func(t *testing.T) {
		stream := append(chunkEncode([]byte("one")), chunkEncode([]byte("two"))...)
		stream = append(stream, chunkEncode([]byte("three"))...)
		it := Chunks(stream)

		var first []byte
		for chunk := range it.Iter() {
			first = chunk
			break
		}
		if string(first) != "one" {
			t.Fatalf("first chunk = %q, want one", first)
		}
		if err := it.Err(); err != nil {
			t.Fatalf("Err after break = %v", err)
		}

		var second []byte
		for chunk := range it.Iter() {
			second = chunk
			break
		}
		if string(second) != "two" {
			t.Fatalf("second chunk = %q, want two", second)
		}
		if err := it.Err(); err != nil {
			t.Fatalf("Err after second break = %v", err)
		}

		var rest [][]byte
		for chunk := range it.Iter() {
			rest = append(rest, chunk)
		}
		if len(rest) != 1 || string(rest[0]) != "three" {
			t.Fatalf("remaining chunks = %q, want [three]", rest)
		}
		if err := it.Err(); err != nil {
			t.Fatalf("Err after clean end = %v", err)
		}

		for chunk := range it.Iter() {
			t.Fatalf("Iter after clean end yielded %q", chunk)
		}
		if err := it.Err(); err != nil {
			t.Fatalf("Err after clean end = %v", err)
		}
	})

	// Breaking before a malformed suffix leaves Err nil because the suffix
	// was never decoded; a later Iter resumes and reports the error.
	t.Run("break before malformed suffix", func(t *testing.T) {
		stream := append(chunkEncode([]byte("ok")), 0x05)
		it := Chunks(stream)

		for chunk := range it.Iter() {
			if string(chunk) != "ok" {
				t.Fatalf("prefix chunk = %q, want ok", chunk)
			}
			break
		}
		if err := it.Err(); err != nil {
			t.Fatalf("Err after break before malformed suffix = %v", err)
		}

		for chunk := range it.Iter() {
			t.Fatalf("Iter after break yielded %q, want malformed error", chunk)
		}
		err := it.Err()
		var codec *CodecError
		if !errors.As(err, &codec) {
			t.Fatalf("Err after resuming malformed suffix = %v, want CodecError", err)
		}
		if got := it.Err(); got != err {
			t.Fatalf("repeated Err() = %v, want %v", got, err)
		}
	})

	// A valid prefix followed by a malformed entry yields the prefix then
	// stops and reveals the *CodecError through post-loop Err.
	t.Run("valid prefix then malformed", func(t *testing.T) {
		stream := append(chunkEncode([]byte("first")), chunkEncode([]byte("second"))...)
		stream = append(stream, 0x03, 'a') // truncated payload
		it := Chunks(stream)

		var got [][]byte
		for chunk := range it.Iter() {
			got = append(got, chunk)
		}
		if len(got) != 2 || string(got[0]) != "first" || string(got[1]) != "second" {
			t.Fatalf("prefix chunks = %q, want [first second]", got)
		}
		err := it.Err()
		var codec *CodecError
		if !errors.As(err, &codec) {
			t.Fatalf("Err = %v, want CodecError", err)
		}
		if got := it.Err(); got != err {
			t.Fatalf("repeated Err() = %v, want %v", got, err)
		}
		for chunk := range it.Iter() {
			t.Fatalf("Iter after sticky error yielded %q", chunk)
		}
		if got := it.Err(); got != err {
			t.Fatalf("Err after Iter = %v, want %v", got, err)
		}
	})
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
