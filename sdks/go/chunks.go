package mpy6a

import (
	"encoding/binary"
	"errors"
)

var (
	errTruncatedChunkLength  = errors.New("truncated chunk length prefix")
	errChunkLengthOverflow   = errors.New("chunk length prefix overflows 64 bits")
	errTruncatedChunkPayload = errors.New("chunk payload is truncated")
)

// ChunkIterator iterates over chunks in a stored session byte stream.
type ChunkIterator interface {
	Next() (payload []byte, ok bool, err error)
	Err() error
}

// Chunks returns a zero-allocation iterator over the chunk stream in stored.
// Each payload aliases stored.
func Chunks(stored []byte) ChunkIterator {
	return &chunkIterator{stored: stored}
}

type chunkIterator struct {
	stored []byte
	off    int
	err    error
	done   bool
}

func (it *chunkIterator) Next() ([]byte, bool, error) {
	if it.err != nil {
		return nil, false, it.err
	}
	if it.done {
		return nil, false, nil
	}
	if it.off == len(it.stored) {
		it.done = true
		return nil, false, nil
	}

	rest := it.stored[it.off:]
	n, width := binary.Uvarint(rest)
	if width == 0 {
		it.err = &CodecError{Err: errTruncatedChunkLength}
		return nil, false, it.err
	}
	if width < 0 {
		it.err = &CodecError{Err: errChunkLengthOverflow}
		return nil, false, it.err
	}

	start := it.off + width
	if n > uint64(len(it.stored)-start) {
		it.err = &CodecError{Err: errTruncatedChunkPayload}
		return nil, false, it.err
	}
	end := start + int(n)
	it.off = end
	return it.stored[start:end], true, nil
}

func (it *chunkIterator) Err() error {
	return it.err
}
