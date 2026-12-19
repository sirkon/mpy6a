package mpy6a

import (
	"encoding/binary"
	"errors"
	"iter"
)

var (
	errTruncatedChunkLength  = errors.New("truncated chunk length prefix")
	errChunkLengthOverflow   = errors.New("chunk length prefix overflows 64 bits")
	errTruncatedChunkPayload = errors.New("chunk payload is truncated")
)

// ChunkIterator iterates over chunks in a stored session byte stream.
type ChunkIterator interface {
	Iter() iter.Seq[[]byte]
	Err() error
}

// Chunks returns an iterator over the chunk stream in stored. Iteration has
// zero allocation per chunk and each yielded payload aliases stored.
func Chunks(stored []byte) ChunkIterator {
	return &chunkIterator{stored: stored}
}

type chunkIterator struct {
	stored []byte
	off    int
	err    error
	done   bool
}

func (it *chunkIterator) Iter() iter.Seq[[]byte] {
	return func(yield func([]byte) bool) {
		if it.err != nil || it.done {
			return
		}
		for it.off < len(it.stored) {
			rest := it.stored[it.off:]
			n, width := binary.Uvarint(rest)
			if width == 0 {
				it.err = &CodecError{Err: errTruncatedChunkLength}
				return
			}
			if width < 0 {
				it.err = &CodecError{Err: errChunkLengthOverflow}
				return
			}

			start := it.off + width
			if n > uint64(len(it.stored)-start) {
				it.err = &CodecError{Err: errTruncatedChunkPayload}
				return
			}
			end := start + int(n)
			it.off = end
			if !yield(it.stored[start:end]) {
				return
			}
		}
		it.done = true
	}
}

func (it *chunkIterator) Err() error {
	return it.err
}
