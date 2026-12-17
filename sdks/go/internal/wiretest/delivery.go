package wiretest

import (
	"errors"
	"fmt"
)

var (
	// ErrStoredStream reports a malformed length-prefixed stored chunk stream.
	ErrStoredStream = errors.New("wiretest: malformed stored chunk stream")
)

// EncodeStoredChunks builds the stored session byte stream: each chunk
// prefixed with its uvarint byte length.
func EncodeStoredChunks(chunks ...[]byte) []byte {
	var out []byte
	for _, chunk := range chunks {
		var buf [10]byte
		n := encodeUvarint(buf[:], uint64(len(chunk)))
		out = append(out, buf[:n]...)
		out = append(out, chunk...)
	}
	return out
}

// DecodeStoredChunks splits a stored session byte stream into its chunks,
// preserving every boundary including empty chunks. Returned slices alias
// stored.
func DecodeStoredChunks(stored []byte) ([][]byte, error) {
	var chunks [][]byte
	pos := 0
	for pos < len(stored) {
		n, width, err := decodeUvarint(stored[pos:])
		if err != nil {
			return nil, fmt.Errorf("%w: length at offset %d: %v", ErrStoredStream, pos, err)
		}
		pos += width
		if n > uint64(len(stored)-pos) {
			return nil, fmt.Errorf(
				"%w: chunk length %d at offset %d exceeds %d remaining byte(s)",
				ErrStoredStream, n, pos, len(stored)-pos,
			)
		}
		end := pos + int(n)
		chunks = append(chunks, stored[pos:end])
		pos = end
	}
	return chunks, nil
}

// DeliveryAssembler validates compensation_delivery metadata and reassembles
// the stored byte stream across frames. The head must have meta_tag 0; each
// continuation must have meta_tag 1 and the next consecutive seq_id; no frame
// may follow a final frame.
type DeliveryAssembler struct {
	SessionID  ID
	OriginalID ID
	Repeats    uint64
	Frames     []CompensationDelivery
	Stored     []byte

	complete bool
}

// Add validates and appends one delivery frame.
func (a *DeliveryAssembler) Add(d CompensationDelivery) error {
	if a.complete {
		return fmt.Errorf("wiretest: delivery frame after final frame")
	}
	seq := uint64(len(a.Frames))
	if seq == 0 {
		if d.MetaTag != 0 {
			return fmt.Errorf("%w: first delivery frame meta_tag %d, want head 0", ErrInvalidTag, d.MetaTag)
		}
		if d.SeqID != 0 {
			return fmt.Errorf("%w: head frame carries seq_id %d", ErrInvalidTag, d.SeqID)
		}
		a.SessionID = d.SessionID
		a.OriginalID = d.OriginalID
		a.Repeats = d.Repeats
	} else {
		if d.MetaTag != 1 {
			return fmt.Errorf("%w: frame %d meta_tag %d, want continuation 1", ErrInvalidTag, seq, d.MetaTag)
		}
		if d.SeqID != seq {
			return fmt.Errorf("wiretest: continuation seq_id %d, want %d", d.SeqID, seq)
		}
		if d.SessionID != a.SessionID {
			return fmt.Errorf(
				"wiretest: frame %d session id %s does not match head session id %s",
				seq, d.SessionID, a.SessionID,
			)
		}
	}
	a.Frames = append(a.Frames, d)
	a.Stored = append(a.Stored, d.Payload...)
	if d.Final {
		a.complete = true
	}
	return nil
}

// Complete reports whether a frame with final=true has been added.
func (a *DeliveryAssembler) Complete() bool {
	return a.complete
}

// SequenceCount returns the number of frames added so far.
func (a *DeliveryAssembler) SequenceCount() int {
	return len(a.Frames)
}

// Chunks splits the reassembled stored stream into chunks.
func (a *DeliveryAssembler) Chunks() ([][]byte, error) {
	return DecodeStoredChunks(a.Stored)
}

// Reset clears all reassembly state.
func (a *DeliveryAssembler) Reset() {
	*a = DeliveryAssembler{}
}
