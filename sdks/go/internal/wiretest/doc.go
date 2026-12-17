// Package wiretest provides raw wire-protocol helpers for mpy6a acceptance
// tests.
//
// The package is internal to the sdks/go module and is intended to be imported
// only from tests. It implements the normative client protocol directly:
// creator- and compensator-side handshakes, raw frame encoding/decoding,
// creator session operations, explicit per-frame compensation acknowledgements,
// early close without a protocol close, and delivery metadata inspection.
//
// Connections created here run no background pulse timer and send no automatic
// session frames. Session liveness remains under the caller's control, which
// lets acceptance tests keep a creator connection open and silent while the
// shard's pulse timer expires.
package wiretest
