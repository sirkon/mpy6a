package mpy6a

import (
	"errors"
	"fmt"
)

// ProtocolError is a protocol refusal returned by the shard. Code and
// Description are preserved exactly from the wire, including for unknown error
// codes. Known codes classify Repeatable and Closes per the protocol table;
// unknown codes are terminal (Repeatable=false) and non-closing
// (Closes=false). All fields are retained and errors.As matches *ProtocolError.
type ProtocolError struct {
	Code        uint16 // raw wire error code, including unknown values
	Description string // raw diagnostic description from the wire
	Repeatable  bool   // true only for known repeatable refusals
	Closes      bool   // true only for known connection-closing refusals
}

func (e *ProtocolError) Error() string {
	if e == nil {
		return "<nil>"
	}
	if e.Description == "" {
		return fmt.Sprintf("mpy6a: protocol error 0x%04x", e.Code)
	}
	return fmt.Sprintf("mpy6a: protocol error 0x%04x: %s", e.Code, e.Description)
}

// Is matches another *ProtocolError carrying the same raw code, description,
// and classification.
func (e *ProtocolError) Is(target error) bool {
	t, ok := target.(*ProtocolError)
	if !ok || e == nil || t == nil {
		return false
	}
	return e.Code == t.Code && e.Description == t.Description &&
		e.Repeatable == t.Repeatable && e.Closes == t.Closes
}

// TransportError wraps an I/O failure on the underlying connection or listener
// socket. The wrapped cause is available through Unwrap, so errors.Is and
// errors.As work through the cause as well as the *TransportError category.
type TransportError struct {
	Err error
}

func (e *TransportError) Error() string {
	if e == nil {
		return "<nil>"
	}
	if e.Err == nil {
		return "mpy6a: transport error"
	}
	return "mpy6a: transport error: " + e.Err.Error()
}

func (e *TransportError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Err
}

// TimeoutError represents a timeout or an expired deadline, including the
// five-second handshake deadline and client liveness failures. The wrapped
// cause is available through Unwrap for errors.Is/errors.As.
type TimeoutError struct {
	Err error
}

func (e *TimeoutError) Error() string {
	if e == nil {
		return "<nil>"
	}
	if e.Err == nil {
		return "mpy6a: timeout"
	}
	return "mpy6a: timeout: " + e.Err.Error()
}

func (e *TimeoutError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Err
}

// LocalError represents local argument or state failures, including the
// closed-creator sentinel, invalid busy reporting arguments, and listener
// shutdown errors. The wrapped cause is available through Unwrap.
type LocalError struct {
	Err error
}

func (e *LocalError) Error() string {
	if e == nil {
		return "<nil>"
	}
	if e.Err == nil {
		return "mpy6a: local error"
	}
	return "mpy6a: local error: " + e.Err.Error()
}

func (e *LocalError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Err
}

// CodecError represents a malformed frame or another protocol violation. Code
// retains the wire error code where one exists (for wire/framing violations
// this is protocol_error); zero means no wire code. Err is the underlying
// decode/validation cause and is exposed through Unwrap.
type CodecError struct {
	Code uint16
	Err  error
}

func (e *CodecError) Error() string {
	if e == nil {
		return "<nil>"
	}
	msg := "mpy6a: codec error"
	if e.Code != 0 {
		msg = fmt.Sprintf("mpy6a: codec error (code 0x%04x)", e.Code)
	}
	if e.Err == nil {
		return msg
	}
	return msg + ": " + e.Err.Error()
}

func (e *CodecError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Err
}

// Is matches another *CodecError with the same wire code; when the target
// carries a cause, both the code and the cause must match.
func (e *CodecError) Is(target error) bool {
	t, ok := target.(*CodecError)
	if !ok || e == nil || t == nil {
		return false
	}
	if e.Code != t.Code {
		return false
	}
	if t.Err == nil {
		return true
	}
	return e.Err != nil && errors.Is(e.Err, t.Err)
}

var errClosed = errors.New("session creator closed")

func localError(msg string) error {
	return &LocalError{Err: errors.New(msg)}
}
