package wiretest

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

func listenLoopback(t *testing.T) net.Listener {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	t.Cleanup(func() {
		_ = ln.Close()
	})
	return ln
}

func waitTestChan[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case v := <-ch:
		return v
	case <-time.After(6 * time.Second):
		var zero T
		t.Fatal("timed out waiting for test channel")
		return zero
	}
}

func testContext(t *testing.T) context.Context {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	t.Cleanup(cancel)
	return ctx
}

func okHandshakeResult() Frame {
	return Frame{Op: OpHandshakeResult, Args: HandshakeResult{
		IndexID:             1,
		NumIndexes:          2,
		ShardPingTimeoutS:   3,
		ShardPulseTimeoutMs: 2000,
	}}
}

func checkHandshakeFrame(frame Frame, want Handshake) error {
	if frame.Op != OpHandshake {
		return fmt.Errorf("op = %s, want handshake", frame.Op)
	}
	got, ok := frame.Args.(Handshake)
	if !ok {
		return fmt.Errorf("handshake args type %T", frame.Args)
	}
	if got.Version != want.Version || got.Compensator != want.Compensator ||
		got.ClientPingTimeoutS != want.ClientPingTimeoutS ||
		got.ClientPulseRefreshMs != want.ClientPulseRefreshMs ||
		len(got.Excluded) != len(want.Excluded) {
		return fmt.Errorf("handshake = %+v, want %+v", got, want)
	}
	for i := range want.Excluded {
		if got.Excluded[i] != want.Excluded[i] {
			return fmt.Errorf("handshake excluded = %v, want %v", got.Excluded, want.Excluded)
		}
	}
	return nil
}

func TestHandshakeCreatorSuccess(t *testing.T) {
	ln := listenLoopback(t)
	errCh := make(chan error, 1)
	wantHandshake := Handshake{
		Version:              1,
		Excluded:             []uint16{2, 5},
		Compensator:          "",
		ClientPingTimeoutS:   1,
		ClientPulseRefreshMs: 250,
	}
	go func() {
		errCh <- func() error {
			nc, err := ln.Accept()
			if err != nil {
				return err
			}
			defer nc.Close()
			ctx := context.Background()
			frame, err := readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if err := checkHandshakeFrame(frame, wantHandshake); err != nil {
				return err
			}
			if err := writeFrameContext(ctx, nc, okHandshakeResult()); err != nil {
				return err
			}
			frame, err = readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if frame.Op != OpCloseConn {
				return fmt.Errorf("close op = %s, want close_conn", frame.Op)
			}
			return nil
		}()
	}()

	ctx := testContext(t)
	conn, err := DialCreator(ctx, ln.Addr().String(), DialOptions{Excluded: []uint16{2, 5}})
	if err != nil {
		t.Fatalf("DialCreator: %v", err)
	}
	if conn.IndexID != 1 || conn.NumIndexes != 2 ||
		conn.ShardPingTimeoutS != 3 || conn.ShardPulseTimeoutMs != 2000 ||
		conn.ClientPingTimeoutS != 1 || conn.ClientPulseRefreshMs != 250 ||
		conn.CompensatorName != "" || conn.Reverse {
		t.Fatalf("conn metadata = %+v", conn)
	}
	if err := conn.CloseProtocol(ctx); err != nil {
		t.Fatalf("CloseProtocol: %v", err)
	}
	if err := waitTestChan(t, errCh); err != nil {
		t.Fatalf("server: %v", err)
	}
}

func TestHandshakeCreatorRefusalsAndDisconnect(t *testing.T) {
	t.Run("handshake refusal", func(t *testing.T) {
		ln := listenLoopback(t)
		errCh := make(chan error, 1)
		go func() {
			errCh <- func() error {
				nc, err := ln.Accept()
				if err != nil {
					return err
				}
				defer nc.Close()
				ctx := context.Background()
				if _, err := readFrameContext(ctx, nc); err != nil {
					return err
				}
				return writeFrameContext(ctx, nc, Frame{
					Op: OpHandshakeResult,
					Args: HandshakeResult{Err: &CommitError{
						Code: CodeNoIndexAvailable, Description: "no_index_available",
					}},
				})
			}()
		}()

		ctx := testContext(t)
		conn, err := DialCreator(ctx, ln.Addr().String(), DialOptions{})
		if conn != nil {
			t.Fatalf("DialCreator returned conn on refusal: %+v", conn)
		}
		var refusal *Refusal
		if !errors.As(err, &refusal) {
			t.Fatalf("error = %T (%v), want *Refusal", err, err)
		}
		if refusal.Op != OpHandshake || refusal.Code != CodeNoIndexAvailable ||
			refusal.Description != "no_index_available" {
			t.Fatalf("refusal = %+v", refusal)
		}
		if err := waitTestChan(t, errCh); err != nil {
			t.Fatalf("server: %v", err)
		}
	})

	t.Run("version mismatch refusal", func(t *testing.T) {
		ln := listenLoopback(t)
		errCh := make(chan error, 1)
		go func() {
			errCh <- func() error {
				nc, err := ln.Accept()
				if err != nil {
					return err
				}
				defer nc.Close()
				ctx := context.Background()
				frame, err := readFrameContext(ctx, nc)
				if err != nil {
					return err
				}
				hs, ok := frame.Args.(Handshake)
				if !ok || hs.Version != 2 {
					return fmt.Errorf("handshake = %+v, want version 2", frame.Args)
				}
				return writeFrameContext(ctx, nc, Frame{
					Op: OpHandshakeResult,
					Args: HandshakeResult{Err: &CommitError{
						Code: CodeVersionMismatch, Description: "version_mismatch",
					}},
				})
			}()
		}()

		ctx := testContext(t)
		_, err := DialCreator(ctx, ln.Addr().String(), DialOptions{Version: 2})
		var refusal *Refusal
		if !errors.As(err, &refusal) {
			t.Fatalf("error = %T (%v), want *Refusal", err, err)
		}
		if refusal.Code != CodeVersionMismatch {
			t.Fatalf("refusal code = %s, want version_mismatch", refusal.Code)
		}
		if err := waitTestChan(t, errCh); err != nil {
			t.Fatalf("server: %v", err)
		}
	})

	t.Run("shard timeout predicate mismatch", func(t *testing.T) {
		ln := listenLoopback(t)
		errCh := make(chan error, 1)
		go func() {
			errCh <- func() error {
				nc, err := ln.Accept()
				if err != nil {
					return err
				}
				defer nc.Close()
				ctx := context.Background()
				if _, err := readFrameContext(ctx, nc); err != nil {
					return err
				}
				return writeFrameContext(ctx, nc, Frame{
					Op: OpHandshakeResult,
					Args: HandshakeResult{
						IndexID:             0,
						NumIndexes:          1,
						ShardPingTimeoutS:   2, // 2*1 < 2 is false
						ShardPulseTimeoutMs: 2000,
					},
				})
			}()
		}()

		ctx := testContext(t)
		conn, err := DialCreator(ctx, ln.Addr().String(), DialOptions{})
		if err == nil || conn != nil {
			t.Fatalf("DialCreator = %+v, %v, want error", conn, err)
		}
		if !strings.Contains(err.Error(), "shard ping timeout") {
			t.Fatalf("error = %v, want ping timeout predicate failure", err)
		}
		if err := waitTestChan(t, errCh); err != nil {
			t.Fatalf("server: %v", err)
		}
	})

	t.Run("disconnect during handshake", func(t *testing.T) {
		ln := listenLoopback(t)
		errCh := make(chan error, 1)
		go func() {
			errCh <- func() error {
				nc, err := ln.Accept()
				if err != nil {
					return err
				}
				if _, err := readFrameContext(context.Background(), nc); err != nil {
					_ = nc.Close()
					return err
				}
				return nc.Close()
			}()
		}()

		ctx := testContext(t)
		_, err := DialCreator(ctx, ln.Addr().String(), DialOptions{})
		var disc *DisconnectError
		if !errors.As(err, &disc) {
			t.Fatalf("error = %T (%v), want *DisconnectError", err, err)
		}
		if disc.Op != OpHandshake || !errors.Is(err, io.EOF) {
			t.Fatalf("disconnect = %+v, unwrap EOF=%v", disc, errors.Is(err, io.EOF))
		}
		if err := waitTestChan(t, errCh); err != nil {
			t.Fatalf("server: %v", err)
		}
	})

	t.Run("local validation", func(t *testing.T) {
		addr := "127.0.0.1:1"
		if _, err := DialCreator(context.Background(), addr, DialOptions{CompensatorName: "x"}); !errors.Is(err, ErrInvalidArgs) {
			t.Fatalf("creator with name error = %v", err)
		}
		if _, err := DialCompensator(context.Background(), addr, DialOptions{}); !errors.Is(err, ErrInvalidArgs) {
			t.Fatalf("compensator without name error = %v", err)
		}
		if _, err := DialCreator(context.Background(), addr, DialOptions{ClientPingTimeoutS: 65536}); !errors.Is(err, ErrInvalidArgs) {
			t.Fatalf("invalid ping timeout error = %v", err)
		}
		if _, err := DialCreator(context.Background(), addr, DialOptions{ClientPulseRefreshMs: 65536}); !errors.Is(err, ErrInvalidArgs) {
			t.Fatalf("invalid pulse refresh error = %v", err)
		}
		if _, err := DialCompensator(context.Background(), addr, DialOptions{
			CompensatorName: strings.Repeat("c", MaxCompensatorName+1),
		}); !errors.Is(err, ErrInvalidArgs) {
			t.Fatalf("oversized compensator name error = %v", err)
		}
	})
}

func TestHandshakeCompensatorDirectAndAcks(t *testing.T) {
	ln := listenLoopback(t)
	errCh := make(chan error, 1)
	sessionID := testID(0x44)

	go func() {
		errCh <- func() error {
			nc, err := ln.Accept()
			if err != nil {
				return err
			}
			defer nc.Close()
			ctx := context.Background()
			frame, err := readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if err := checkHandshakeFrame(frame, Handshake{
				Version:              1,
				Compensator:          "comp-A",
				ClientPingTimeoutS:   1,
				ClientPulseRefreshMs: 250,
			}); err != nil {
				return err
			}
			if err := writeFrameContext(ctx, nc, okHandshakeResult()); err != nil {
				return err
			}

			frame, err = readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if frame.Op != OpCommitCompensation {
				return fmt.Errorf("ack op = %s, want commit_compensation_delivery", frame.Op)
			}
			ack := frame.Args.(CommitCompensationDelivery)
			if ack.SessionID != sessionID || ack.SeqID != 0 || ack.Err != nil {
				return fmt.Errorf("ack0 = %+v", ack)
			}

			frame, err = readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if frame.Op != OpCommitCompensation {
				return fmt.Errorf("ack error op = %s", frame.Op)
			}
			ackErr := frame.Args.(CommitCompensationDelivery)
			if ackErr.SessionID != sessionID || ackErr.SeqID != 1 ||
				ackErr.Err == nil || ackErr.Err.Code != CodeBadArgument ||
				ackErr.Err.Description != "bad argument" {
				return fmt.Errorf("ack1 error = %+v", ackErr)
			}

			frame, err = readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if frame.Op != OpCloseConn {
				return fmt.Errorf("close op = %s, want close_conn", frame.Op)
			}
			return nil
		}()
	}()

	ctx := testContext(t)
	conn, err := DialCompensator(ctx, ln.Addr().String(), DialOptions{CompensatorName: "comp-A"})
	if err != nil {
		t.Fatalf("DialCompensator: %v", err)
	}
	if conn.CompensatorName != "comp-A" || conn.IndexID != 1 || conn.NumIndexes != 2 {
		t.Fatalf("conn metadata = %+v", conn)
	}
	if err := conn.Ack(ctx, sessionID, 0); err != nil {
		t.Fatalf("Ack: %v", err)
	}
	if err := conn.AckError(ctx, sessionID, 1, &CommitError{
		Code: CodeBadArgument, Description: "bad argument",
	}); err != nil {
		t.Fatalf("AckError: %v", err)
	}
	if err := conn.CloseProtocol(ctx); err != nil {
		t.Fatalf("CloseProtocol: %v", err)
	}
	if err := waitTestChan(t, errCh); err != nil {
		t.Fatalf("server: %v", err)
	}
}

func TestHandshakeCompensatorRefusal(t *testing.T) {
	ln := listenLoopback(t)
	errCh := make(chan error, 1)
	go func() {
		errCh <- func() error {
			nc, err := ln.Accept()
			if err != nil {
				return err
			}
			defer nc.Close()
			ctx := context.Background()
			if _, err := readFrameContext(ctx, nc); err != nil {
				return err
			}
			return writeFrameContext(ctx, nc, Frame{
				Op: OpHandshakeResult,
				Args: HandshakeResult{Err: &CommitError{
					Code: CodeUnsupportedComp, Description: "unsupported_compensator",
				}},
			})
		}()
	}()

	ctx := testContext(t)
	conn, err := DialCompensator(ctx, ln.Addr().String(), DialOptions{CompensatorName: "unknown"})
	if conn != nil || err == nil {
		t.Fatalf("DialCompensator = %+v, %v, want refusal", conn, err)
	}
	var refusal *Refusal
	if !errors.As(err, &refusal) {
		t.Fatalf("error = %T (%v), want *Refusal", err, err)
	}
	if refusal.Op != OpHandshake || refusal.Code != CodeUnsupportedComp {
		t.Fatalf("refusal = %+v", refusal)
	}
	if err := waitTestChan(t, errCh); err != nil {
		t.Fatalf("server: %v", err)
	}
}

func TestReverseHandshakeSuccess(t *testing.T) {
	ln := listenLoopback(t)
	ctx := testContext(t)

	type acceptResult struct {
		conn *Conn
		err  error
	}
	resCh := make(chan acceptResult, 1)
	go func() {
		conn, err := AcceptReverse(ctx, ln, ReverseOptions{Compensator: "comp-R"})
		resCh <- acceptResult{conn: conn, err: err}
	}()

	shardConn, err := net.DialTimeout("tcp4", ln.Addr().String(), 2*time.Second)
	if err != nil {
		t.Fatalf("shard dial: %v", err)
	}
	defer shardConn.Close()

	if err := writeFrameContext(ctx, shardConn, Frame{
		Op: OpHandshakeReverse,
		Args: HandshakeReverse{
			Version:             1,
			Compensator:         "comp-R",
			IndexID:             7,
			NumIndexes:          9,
			ShardPingTimeoutS:   3,
			ShardPulseTimeoutMs: 2000,
		},
	}); err != nil {
		t.Fatalf("write handshake_reverse: %v", err)
	}
	reply, err := readFrameContext(ctx, shardConn)
	if err != nil {
		t.Fatalf("read handshake_reverse_result: %v", err)
	}
	if reply.Op != OpHandshakeReverseResult {
		t.Fatalf("reply op = %s, want handshake_reverse_result", reply.Op)
	}
	result := reply.Args.(HandshakeReverseResult)
	if result.Err != nil || result.Compensator != "comp-R" ||
		result.ClientPingTimeoutS != 1 || result.ClientPulseRefreshMs != 250 {
		t.Fatalf("reverse result = %+v", result)
	}

	res := waitTestChan(t, resCh)
	if res.err != nil {
		t.Fatalf("AcceptReverse: %v", res.err)
	}
	if res.conn == nil {
		t.Fatal("AcceptReverse returned nil conn")
	}
	if !res.conn.Reverse || res.conn.CompensatorName != "comp-R" ||
		res.conn.IndexID != 7 || res.conn.NumIndexes != 9 ||
		res.conn.ShardPingTimeoutS != 3 || res.conn.ShardPulseTimeoutMs != 2000 ||
		res.conn.ClientPingTimeoutS != 1 || res.conn.ClientPulseRefreshMs != 250 {
		t.Fatalf("reverse conn metadata = %+v", res.conn)
	}
	if err := res.conn.CloseRaw(); err != nil {
		t.Fatalf("CloseRaw: %v", err)
	}
	if _, err := readFrameContext(ctx, shardConn); !errors.Is(err, io.EOF) {
		t.Fatalf("shard after raw close error = %v, want EOF", err)
	}
}

func writeRawBytes(nc net.Conn, p []byte) error {
	for len(p) > 0 {
		n, err := nc.Write(p)
		if err != nil {
			return err
		}
		if n <= 0 {
			return io.ErrShortWrite
		}
		p = p[n:]
	}
	return nil
}

func TestReverseHandshakeRefusals(t *testing.T) {
	cases := []struct {
		name string
		send func(ctx context.Context, nc net.Conn) error
		want ErrorCode
	}{
		{
			name: "wrong compensator name",
			send: func(ctx context.Context, nc net.Conn) error {
				return writeFrameContext(ctx, nc, Frame{
					Op: OpHandshakeReverse,
					Args: HandshakeReverse{
						Version: 1, Compensator: "other", IndexID: 0, NumIndexes: 1,
						ShardPingTimeoutS: 3, ShardPulseTimeoutMs: 2000,
					},
				})
			},
			want: CodeUnsupportedComp,
		},
		{
			name: "version mismatch",
			send: func(ctx context.Context, nc net.Conn) error {
				return writeFrameContext(ctx, nc, Frame{
					Op: OpHandshakeReverse,
					Args: HandshakeReverse{
						Version: 2, Compensator: "comp-R", IndexID: 0, NumIndexes: 1,
						ShardPingTimeoutS: 3, ShardPulseTimeoutMs: 2000,
					},
				})
			},
			want: CodeVersionMismatch,
		},
		{
			name: "ping timeout mismatch",
			send: func(ctx context.Context, nc net.Conn) error {
				return writeFrameContext(ctx, nc, Frame{
					Op: OpHandshakeReverse,
					Args: HandshakeReverse{
						Version: 1, Compensator: "comp-R", IndexID: 0, NumIndexes: 1,
						ShardPingTimeoutS: 2, ShardPulseTimeoutMs: 2000,
					},
				})
			},
			want: CodePingTimeoutMismatch,
		},
		{
			name: "pulse timeout mismatch",
			send: func(ctx context.Context, nc net.Conn) error {
				return writeFrameContext(ctx, nc, Frame{
					Op: OpHandshakeReverse,
					Args: HandshakeReverse{
						Version: 1, Compensator: "comp-R", IndexID: 0, NumIndexes: 1,
						ShardPingTimeoutS: 3, ShardPulseTimeoutMs: 400,
					},
				})
			},
			want: CodePulseTimeoutMismatch,
		},
		{
			name: "wrong first op",
			send: func(ctx context.Context, nc net.Conn) error {
				return writeFrameContext(ctx, nc, Frame{Op: OpPing, Args: Empty{}})
			},
			want: CodeBadGreet,
		},
		{
			name: "malformed greeting frame",
			send: func(ctx context.Context, nc net.Conn) error {
				return writeRawBytes(nc, rawTestFrame([]byte{0x00}))
			},
			want: CodeProtocolError,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ln := listenLoopback(t)
			ctx := testContext(t)
			type acceptResult struct {
				conn *Conn
				err  error
			}
			resCh := make(chan acceptResult, 1)
			go func() {
				conn, err := AcceptReverse(ctx, ln, ReverseOptions{Compensator: "comp-R"})
				resCh <- acceptResult{conn: conn, err: err}
			}()

			shardConn, err := net.DialTimeout("tcp4", ln.Addr().String(), 2*time.Second)
			if err != nil {
				t.Fatalf("shard dial: %v", err)
			}
			defer shardConn.Close()
			if err := tc.send(ctx, shardConn); err != nil {
				t.Fatalf("send greeting: %v", err)
			}
			reply, err := readFrameContext(ctx, shardConn)
			if err != nil {
				t.Fatalf("read refusal: %v", err)
			}
			if reply.Op != OpHandshakeReverseResult {
				t.Fatalf("reply op = %s, want handshake_reverse_result", reply.Op)
			}
			result := reply.Args.(HandshakeReverseResult)
			if result.Err == nil || result.Err.Code != tc.want {
				t.Fatalf("result = %+v, want refusal %s", result, tc.want)
			}
			res := waitTestChan(t, resCh)
			if res.conn != nil || res.err == nil {
				t.Fatalf("AcceptReverse = %+v, %v, want error", res.conn, res.err)
			}
		})
	}
}

func TestRawCreatorOperationsAndResponses(t *testing.T) {
	ln := listenLoopback(t)
	errCh := make(chan error, 1)
	sessionID := testID(0x42)

	go func() {
		errCh <- func() error {
			nc, err := ln.Accept()
			if err != nil {
				return err
			}
			defer nc.Close()
			ctx := context.Background()
			frame, err := readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if frame.Op != OpHandshake {
				return fmt.Errorf("first op = %s", frame.Op)
			}
			if err := writeFrameContext(ctx, nc, okHandshakeResult()); err != nil {
				return err
			}

			for {
				frame, err := readFrameContext(ctx, nc)
				if err != nil {
					return err
				}
				switch frame.Op {
				case OpCloseConn:
					return nil

				case OpCreate:
					args := frame.Args.(Create)
					var commit CommitCreate
					commit.CorrelationID = args.CorrelationID
					if args.Compensator == "bad" {
						commit.Err = &CommitError{Code: CodeUnknownCompensator, Description: "unknown_compensator"}
					} else {
						if args.Compensator != "comp-A" || !bytes.Equal(args.Payload, []byte("init")) {
							return fmt.Errorf("create args = %+v", args)
						}
						commit.SessionID = sessionID
					}
					if err := writeFrameContext(ctx, nc, Frame{Op: OpCommitCreate, Args: commit}); err != nil {
						return err
					}

				case OpAppend:
					args := frame.Args.(Append)
					var commitErr *CommitError
					switch string(args.Payload) {
					case "refuse":
						commitErr = &CommitError{Code: CodeSessionTooLarge, Description: "session_too_large"}
					case "unknown":
						commitErr = &CommitError{Code: CodeUnknownSession, Description: "unknown_session"}
					}
					if err := writeFrameContext(ctx, nc, Frame{
						Op:   OpCommitAppend,
						Args: CommitSession{SessionID: args.SessionID, Err: commitErr},
					}); err != nil {
						return err
					}

				case OpOverwrite:
					args := frame.Args.(Overwrite)
					var commitErr *CommitError
					if string(args.Payload) == "refuse" {
						commitErr = &CommitError{Code: CodeBackpressured, Description: "backpressured"}
					}
					if err := writeFrameContext(ctx, nc, Frame{
						Op:   OpCommitOverwrite,
						Args: CommitSession{SessionID: args.SessionID, Err: commitErr},
					}); err != nil {
						return err
					}

				case OpRepeat:
					args := frame.Args.(Repeat)
					var commitErr *CommitError
					if args.TimeoutSecs == 0 {
						commitErr = &CommitError{Code: CodeBadArgument, Description: "bad_argument"}
					}
					if err := writeFrameContext(ctx, nc, Frame{
						Op:   OpCommitRepeat,
						Args: CommitSession{SessionID: args.SessionID, Err: commitErr},
					}); err != nil {
						return err
					}

				case OpPulse:
					args := frame.Args.(Pulse)
					if err := writeFrameContext(ctx, nc, Frame{
						Op:   OpCommitPulse,
						Args: CommitSession{SessionID: args.SessionID},
					}); err != nil {
						return err
					}

				case OpCloseSession:
					args := frame.Args.(CloseSession)
					if err := writeFrameContext(ctx, nc, Frame{
						Op:   OpCommitClose,
						Args: CommitSession{SessionID: args.SessionID},
					}); err != nil {
						return err
					}

				default:
					return fmt.Errorf("unexpected op %s", frame.Op)
				}
			}
		}()
	}()

	ctx := testContext(t)
	conn, err := DialCreator(ctx, ln.Addr().String(), DialOptions{})
	if err != nil {
		t.Fatalf("DialCreator: %v", err)
	}

	assertRefusal := func(err error, op Op, code ErrorCode) {
		t.Helper()
		var refusal *Refusal
		if !errors.As(err, &refusal) {
			t.Fatalf("error = %T (%v), want *Refusal", err, err)
		}
		if refusal.Op != op || refusal.Code != code {
			t.Fatalf("refusal = %+v, want op %s code %s", refusal, op, code)
		}
	}

	id, err := conn.Create(ctx, "comp-A", []byte("init"))
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	if id != sessionID {
		t.Fatalf("Create id = %s, want %s", id, sessionID)
	}
	if _, err := conn.Create(ctx, "bad", []byte("x")); err != nil {
		assertRefusal(err, OpCreate, CodeUnknownCompensator)
	} else {
		t.Fatal("Create with bad compensator succeeded")
	}

	if err := conn.Append(ctx, id, []byte("data")); err != nil {
		t.Fatalf("Append: %v", err)
	}
	if err := conn.Append(ctx, id, []byte("refuse")); err != nil {
		assertRefusal(err, OpAppend, CodeSessionTooLarge)
	} else {
		t.Fatal("refused Append succeeded")
	}
	if err := conn.Append(ctx, id, []byte("unknown")); err != nil {
		assertRefusal(err, OpAppend, CodeUnknownSession)
	} else {
		t.Fatal("unknown-session Append succeeded")
	}

	if err := conn.Overwrite(ctx, id, []byte("overwrite")); err != nil {
		t.Fatalf("Overwrite: %v", err)
	}
	if err := conn.Overwrite(ctx, id, []byte("refuse")); err != nil {
		assertRefusal(err, OpOverwrite, CodeBackpressured)
	} else {
		t.Fatal("refused Overwrite succeeded")
	}

	if err := conn.Repeat(ctx, id, 5); err != nil {
		t.Fatalf("Repeat: %v", err)
	}
	if err := conn.Repeat(ctx, id, 0); err != nil {
		assertRefusal(err, OpRepeat, CodeBadArgument)
	} else {
		t.Fatal("Repeat(0) succeeded")
	}

	if err := conn.Pulse(ctx, id); err != nil {
		t.Fatalf("Pulse: %v", err)
	}
	if err := conn.CloseSession(ctx, id); err != nil {
		t.Fatalf("CloseSession: %v", err)
	}
	if err := conn.CloseProtocol(ctx); err != nil {
		t.Fatalf("CloseProtocol: %v", err)
	}
	if err := waitTestChan(t, errCh); err != nil {
		t.Fatalf("server: %v", err)
	}
}

func TestRawCreatorDisconnectInspection(t *testing.T) {
	ln := listenLoopback(t)
	errCh := make(chan error, 1)
	go func() {
		errCh <- func() error {
			nc, err := ln.Accept()
			if err != nil {
				return err
			}
			defer nc.Close()
			ctx := context.Background()
			if _, err := readFrameContext(ctx, nc); err != nil {
				return err
			}
			if err := writeFrameContext(ctx, nc, okHandshakeResult()); err != nil {
				return err
			}
			frame, err := readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if frame.Op != OpAppend {
				return fmt.Errorf("op = %s, want append", frame.Op)
			}
			return nil
		}()
	}()

	ctx := testContext(t)
	conn, err := DialCreator(ctx, ln.Addr().String(), DialOptions{})
	if err != nil {
		t.Fatalf("DialCreator: %v", err)
	}
	err = conn.Append(ctx, testID(1), []byte("data"))
	if err == nil {
		t.Fatal("Append succeeded despite server disconnect")
	}
	var disc *DisconnectError
	if !errors.As(err, &disc) {
		t.Fatalf("error = %T (%v), want *DisconnectError", err, err)
	}
	if disc.Op != OpAppend || !errors.Is(err, io.EOF) {
		t.Fatalf("disconnect = %+v, unwrap EOF=%v", disc, errors.Is(err, io.EOF))
	}
	if err := waitTestChan(t, errCh); err != nil {
		t.Fatalf("server: %v", err)
	}
}

func TestRawCreatorSilenceHasNoAutomaticPulse(t *testing.T) {
	ln := listenLoopback(t)
	errCh := make(chan error, 1)
	ready := make(chan struct{})
	silentElapsed := make(chan struct{})
	sessionID := testID(0x55)

	go func() {
		errCh <- func() error {
			nc, err := ln.Accept()
			if err != nil {
				return err
			}
			defer nc.Close()
			ctx := context.Background()
			frame, err := readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if frame.Op != OpHandshake {
				return fmt.Errorf("first op = %s", frame.Op)
			}
			if err := writeFrameContext(ctx, nc, okHandshakeResult()); err != nil {
				return err
			}
			frame, err = readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if frame.Op != OpCreate {
				return fmt.Errorf("create op = %s", frame.Op)
			}
			create := frame.Args.(Create)
			if err := writeFrameContext(ctx, nc, Frame{
				Op: OpCommitCreate,
				Args: CommitCreate{
					CorrelationID: create.CorrelationID,
					SessionID:     sessionID,
				},
			}); err != nil {
				return err
			}
			close(ready)

			silentCtx, cancel := context.WithTimeout(ctx, 150*time.Millisecond)
			frame, err = readFrameContext(silentCtx, nc)
			cancel()
			if err == nil {
				return fmt.Errorf("raw creator sent unsolicited frame %s during silence", frame.Op)
			}
			if !errors.Is(err, context.DeadlineExceeded) {
				return fmt.Errorf("silence read error = %v, want deadline exceeded", err)
			}
			close(silentElapsed)

			frame, err = readFrameContext(ctx, nc)
			if err == nil {
				return fmt.Errorf("raw close sent frame %s, want EOF without close_conn", frame.Op)
			}
			if !errors.Is(err, io.EOF) {
				return fmt.Errorf("raw close read error = %v, want EOF", err)
			}
			return nil
		}()
	}()

	ctx := testContext(t)
	// A short pulse refresh makes any accidental automatic pulse scheduler
	// visible inside the bounded silence window.
	conn, err := DialCreator(ctx, ln.Addr().String(), DialOptions{ClientPulseRefreshMs: 20})
	if err != nil {
		t.Fatalf("DialCreator: %v", err)
	}
	id, err := conn.Create(ctx, "comp-A", []byte("data"))
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	if id != sessionID {
		t.Fatalf("create id = %s, want %s", id, sessionID)
	}
	waitTestChan(t, ready)
	waitTestChan(t, silentElapsed)
	if err := conn.CloseRaw(); err != nil {
		t.Fatalf("CloseRaw: %v", err)
	}
	if err := waitTestChan(t, errCh); err != nil {
		t.Fatalf("server: %v", err)
	}
}

func TestRawCompensatorExplicitAckAndEarlyClose(t *testing.T) {
	ln := listenLoopback(t)
	errCh := make(chan error, 1)
	sessionID := testID(0x77)
	orig := testID(0x99)
	chunks := [][]byte{[]byte("chunk-one"), {}, []byte("chunk-three")}
	stored := EncodeStoredChunks(chunks...)
	headPayload := stored[:4]
	cont1Payload := stored[4:10]
	cont2Payload := stored[10:]

	go func() {
		errCh <- func() error {
			nc, err := ln.Accept()
			if err != nil {
				return err
			}
			defer nc.Close()
			ctx := context.Background()
			frame, err := readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if err := checkHandshakeFrame(frame, Handshake{
				Version:              1,
				Compensator:          "comp-C",
				ClientPingTimeoutS:   1,
				ClientPulseRefreshMs: 250,
			}); err != nil {
				return err
			}
			if err := writeFrameContext(ctx, nc, okHandshakeResult()); err != nil {
				return err
			}

			if err := writeFrameContext(ctx, nc, Frame{
				Op:   OpCompensationDelivery,
				Args: HeadDelivery(sessionID, orig, 2, false, headPayload),
			}); err != nil {
				return err
			}
			ack0, err := readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if ack0.Op != OpCommitCompensation {
				return fmt.Errorf("first ack op = %s", ack0.Op)
			}
			a0 := ack0.Args.(CommitCompensationDelivery)
			if a0.SessionID != sessionID || a0.SeqID != 0 || a0.Err != nil {
				return fmt.Errorf("ack0 = %+v", a0)
			}

			if err := writeFrameContext(ctx, nc, Frame{
				Op:   OpCompensationDelivery,
				Args: ContinuationDelivery(sessionID, 1, false, cont1Payload),
			}); err != nil {
				return err
			}
			ack1, err := readFrameContext(ctx, nc)
			if err != nil {
				return err
			}
			if ack1.Op != OpCommitCompensation {
				return fmt.Errorf("second ack op = %s", ack1.Op)
			}
			a1 := ack1.Args.(CommitCompensationDelivery)
			if a1.SessionID != sessionID || a1.SeqID != 1 || a1.Err != nil {
				return fmt.Errorf("ack1 = %+v", a1)
			}

			if err := writeFrameContext(ctx, nc, Frame{
				Op:   OpCompensationDelivery,
				Args: ContinuationDelivery(sessionID, 2, true, cont2Payload),
			}); err != nil {
				return err
			}

			// No final ack and no close_conn: the client must close raw TCP.
			frame, err = readFrameContext(ctx, nc)
			if err == nil {
				return fmt.Errorf("received frame %s after final frame, want raw close", frame.Op)
			}
			if !errors.Is(err, io.EOF) {
				return fmt.Errorf("final read error = %v, want EOF", err)
			}
			return nil
		}()
	}()

	ctx := testContext(t)
	conn, err := DialCompensator(ctx, ln.Addr().String(), DialOptions{CompensatorName: "comp-C"})
	if err != nil {
		t.Fatalf("DialCompensator: %v", err)
	}

	var assembler DeliveryAssembler
	head, err := conn.ReadDelivery(ctx)
	if err != nil {
		t.Fatalf("ReadDelivery head: %v", err)
	}
	if head.MetaTag != 0 || head.SessionID != sessionID || head.OriginalID != orig ||
		head.Repeats != 2 || head.SeqID != 0 || head.Final ||
		!bytes.Equal(head.Payload, headPayload) {
		t.Fatalf("head delivery = %+v", head)
	}
	if err := assembler.Add(head); err != nil {
		t.Fatalf("assembler head: %v", err)
	}
	if err := conn.AckDelivery(ctx, head); err != nil {
		t.Fatalf("ack head: %v", err)
	}

	cont1, err := conn.ReadDelivery(ctx)
	if err != nil {
		t.Fatalf("ReadDelivery cont1: %v", err)
	}
	if cont1.MetaTag != 1 || cont1.SeqID != 1 || cont1.Final ||
		!bytes.Equal(cont1.Payload, cont1Payload) {
		t.Fatalf("cont1 delivery = %+v", cont1)
	}
	if err := assembler.Add(cont1); err != nil {
		t.Fatalf("assembler cont1: %v", err)
	}
	if err := conn.AckDelivery(ctx, cont1); err != nil {
		t.Fatalf("ack cont1: %v", err)
	}

	cont2, err := conn.ReadDelivery(ctx)
	if err != nil {
		t.Fatalf("ReadDelivery cont2: %v", err)
	}
	if cont2.MetaTag != 1 || cont2.SeqID != 2 || !cont2.Final ||
		!bytes.Equal(cont2.Payload, cont2Payload) {
		t.Fatalf("cont2 delivery = %+v", cont2)
	}
	if err := assembler.Add(cont2); err != nil {
		t.Fatalf("assembler cont2: %v", err)
	}
	if !assembler.Complete() || !bytes.Equal(assembler.Stored, stored) {
		t.Fatalf("assembler complete=%v stored=%x want %x", assembler.Complete(), assembler.Stored, stored)
	}
	gotChunks, err := assembler.Chunks()
	if err != nil {
		t.Fatalf("assembler chunks: %v", err)
	}
	if len(gotChunks) != len(chunks) {
		t.Fatalf("got %d chunks, want %d", len(gotChunks), len(chunks))
	}
	for i := range chunks {
		if !bytes.Equal(gotChunks[i], chunks[i]) {
			t.Fatalf("chunk %d differs", i)
		}
	}

	// Close before acknowledging the final frame: no final ack, no close_conn.
	if err := conn.CloseRaw(); err != nil {
		t.Fatalf("CloseRaw: %v", err)
	}
	if err := waitTestChan(t, errCh); err != nil {
		t.Fatalf("server: %v", err)
	}
}

func TestDualBrokenCompensatorHelpers(t *testing.T) {
	ln := listenLoopback(t)
	errCh := make(chan error, 1)
	orig := testID(0x99)
	active1 := testID(0x11)
	active2 := testID(0x22)
	chunks := [][]byte{[]byte("part-A"), []byte("part-B"), []byte("part-C")}
	stored := EncodeStoredChunks(chunks...)
	split1, split2 := 4, 11
	const compName = "comp-dual"

	acceptCompensator := func(ctx context.Context) (net.Conn, error) {
		nc, err := ln.Accept()
		if err != nil {
			return nil, err
		}
		frame, err := readFrameContext(ctx, nc)
		if err != nil {
			_ = nc.Close()
			return nil, err
		}
		if frame.Op != OpHandshake {
			_ = nc.Close()
			return nil, fmt.Errorf("op = %s, want handshake", frame.Op)
		}
		hs := frame.Args.(Handshake)
		if hs.Compensator != compName {
			_ = nc.Close()
			return nil, fmt.Errorf("compensator = %q, want %q", hs.Compensator, compName)
		}
		if err := writeFrameContext(ctx, nc, okHandshakeResult()); err != nil {
			_ = nc.Close()
			return nil, err
		}
		return nc, nil
	}

	readAck := func(ctx context.Context, nc net.Conn, session ID, seq uint64) error {
		frame, err := readFrameContext(ctx, nc)
		if err != nil {
			return err
		}
		if frame.Op != OpCommitCompensation {
			return fmt.Errorf("ack op = %s", frame.Op)
		}
		ack := frame.Args.(CommitCompensationDelivery)
		if ack.SessionID != session || ack.SeqID != seq || ack.Err != nil {
			return fmt.Errorf("ack = %+v, want session %s seq %d", ack, session, seq)
		}
		return nil
	}

	sendAttempt := func(
		ctx context.Context,
		nc net.Conn,
		session ID,
		repeats uint64,
		beforeFinal func() error,
	) error {
		if err := writeFrameContext(ctx, nc, Frame{
			Op:   OpCompensationDelivery,
			Args: HeadDelivery(session, orig, repeats, false, stored[:split1]),
		}); err != nil {
			return err
		}
		if err := readAck(ctx, nc, session, 0); err != nil {
			return err
		}
		if err := writeFrameContext(ctx, nc, Frame{
			Op:   OpCompensationDelivery,
			Args: ContinuationDelivery(session, 1, false, stored[split1:split2]),
		}); err != nil {
			return err
		}
		if err := readAck(ctx, nc, session, 1); err != nil {
			return err
		}
		if err := writeFrameContext(ctx, nc, Frame{
			Op:   OpCompensationDelivery,
			Args: ContinuationDelivery(session, 2, true, stored[split2:]),
		}); err != nil {
			return err
		}
		return beforeFinal()
	}

	go func() {
		errCh <- func() error {
			ctx := context.Background()
			nc1, err := acceptCompensator(ctx)
			if err != nil {
				return fmt.Errorf("accept first compensator: %w", err)
			}
			defer nc1.Close()
			nc2, err := acceptCompensator(ctx)
			if err != nil {
				return fmt.Errorf("accept second compensator: %w", err)
			}
			defer nc2.Close()

			if err := sendAttempt(ctx, nc1, active1, 0, func() error {
				frame, err := readFrameContext(ctx, nc1)
				if err == nil {
					return fmt.Errorf("first connection sent frame %s after final, want raw close", frame.Op)
				}
				if !errors.Is(err, io.EOF) {
					return fmt.Errorf("first connection close error = %v, want EOF", err)
				}
				return nil
			}); err != nil {
				return fmt.Errorf("first attempt: %w", err)
			}

			if err := sendAttempt(ctx, nc2, active2, 1, func() error {
				if err := readAck(ctx, nc2, active2, 2); err != nil {
					return fmt.Errorf("final ack: %w", err)
				}
				frame, err := readFrameContext(ctx, nc2)
				if err != nil {
					return err
				}
				if frame.Op != OpCloseSession {
					return fmt.Errorf("disposition op = %s, want close_session", frame.Op)
				}
				closeArgs := frame.Args.(CloseSession)
				if closeArgs.SessionID != active2 {
					return fmt.Errorf("close_session id = %s, want %s", closeArgs.SessionID, active2)
				}
				return writeFrameContext(ctx, nc2, Frame{
					Op:   OpCommitClose,
					Args: CommitSession{SessionID: active2},
				})
			}); err != nil {
				return fmt.Errorf("second attempt: %w", err)
			}
			return nil
		}()
	}()

	ctx := testContext(t)
	conn1, err := DialCompensator(ctx, ln.Addr().String(), DialOptions{CompensatorName: compName})
	if err != nil {
		t.Fatalf("DialCompensator first: %v", err)
	}
	conn2, err := DialCompensator(ctx, ln.Addr().String(), DialOptions{CompensatorName: compName})
	if err != nil {
		t.Fatalf("DialCompensator second: %v", err)
	}

	readAndAckContinuation := func(conn *Conn, assembler *DeliveryAssembler, wantSeq uint64, wantFinal bool) error {
		d, err := conn.ReadDelivery(ctx)
		if err != nil {
			return err
		}
		if d.MetaTag != 1 || d.SeqID != wantSeq || d.Final != wantFinal {
			return fmt.Errorf("continuation = %+v, want seq %d final %v", d, wantSeq, wantFinal)
		}
		if err := assembler.Add(d); err != nil {
			return err
		}
		if err := conn.AckDelivery(ctx, d); err != nil {
			return err
		}
		return nil
	}

	// First connection breaks after acknowledging head and one continuation.
	var assembler1 DeliveryAssembler
	head1, err := conn1.ReadDelivery(ctx)
	if err != nil {
		t.Fatalf("first head: %v", err)
	}
	if head1.MetaTag != 0 || head1.SessionID != active1 || head1.OriginalID != orig ||
		head1.Repeats != 0 || head1.Final {
		t.Fatalf("first head = %+v", head1)
	}
	if err := assembler1.Add(head1); err != nil {
		t.Fatalf("assembler1 head: %v", err)
	}
	if err := conn1.AckDelivery(ctx, head1); err != nil {
		t.Fatalf("ack first head: %v", err)
	}
	if err := readAndAckContinuation(conn1, &assembler1, 1, false); err != nil {
		t.Fatalf("first continuation: %v", err)
	}
	cont2, err := conn1.ReadDelivery(ctx)
	if err != nil {
		t.Fatalf("first final frame: %v", err)
	}
	if cont2.MetaTag != 1 || cont2.SeqID != 2 || !cont2.Final {
		t.Fatalf("first final frame = %+v", cont2)
	}
	if err := assembler1.Add(cont2); err != nil {
		t.Fatalf("assembler1 final: %v", err)
	}
	if !assembler1.Complete() || !bytes.Equal(assembler1.Stored, stored) {
		t.Fatalf("first attempt stored = %x, want %x", assembler1.Stored, stored)
	}
	if err := conn1.CloseRaw(); err != nil {
		t.Fatalf("close first connection raw: %v", err)
	}

	// Retry arrives on the second live connection with the same original id
	// and Repeats = previous + 1.
	var assembler2 DeliveryAssembler
	head2, err := conn2.ReadDelivery(ctx)
	if err != nil {
		t.Fatalf("retry head: %v", err)
	}
	if head2.MetaTag != 0 || head2.SessionID != active2 || head2.OriginalID != orig ||
		head2.Repeats != 1 || head2.Final {
		t.Fatalf("retry head = %+v", head2)
	}
	if err := assembler2.Add(head2); err != nil {
		t.Fatalf("assembler2 head: %v", err)
	}
	if err := conn2.AckDelivery(ctx, head2); err != nil {
		t.Fatalf("ack retry head: %v", err)
	}
	if err := readAndAckContinuation(conn2, &assembler2, 1, false); err != nil {
		t.Fatalf("retry continuation 1: %v", err)
	}
	cont2b, err := conn2.ReadDelivery(ctx)
	if err != nil {
		t.Fatalf("retry final: %v", err)
	}
	if cont2b.MetaTag != 1 || cont2b.SeqID != 2 || !cont2b.Final {
		t.Fatalf("retry final = %+v", cont2b)
	}
	if err := assembler2.Add(cont2b); err != nil {
		t.Fatalf("assembler2 final: %v", err)
	}
	if err := conn2.AckDelivery(ctx, cont2b); err != nil {
		t.Fatalf("ack retry final: %v", err)
	}
	if !assembler2.Complete() || !bytes.Equal(assembler2.Stored, stored) {
		t.Fatalf("retry stored = %x, want %x", assembler2.Stored, stored)
	}
	chunks2, err := assembler2.Chunks()
	if err != nil || len(chunks2) != len(chunks) {
		t.Fatalf("retry chunks = %v, %v", chunks2, err)
	}
	for i := range chunks {
		if !bytes.Equal(chunks2[i], chunks[i]) {
			t.Fatalf("retry chunk %d differs", i)
		}
	}
	if err := conn2.CloseSession(ctx, active2); err != nil {
		t.Fatalf("CloseSession delivered session: %v", err)
	}
	if err := waitTestChan(t, errCh); err != nil {
		t.Fatalf("server: %v", err)
	}
}
