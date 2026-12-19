package mpy6a

import (
	"context"
	"math"
)

// validateBusyArgs validates local busy-report arguments before any frame is
// encoded or sent. Fractions must be finite float32 values in 0..1 and force
// must be none=0, green=1, yellow=2, or red=3.
func validateBusyArgs(cpu, io, mem float32, force BusyForce) error {
	for _, f := range []struct {
		name string
		val  float32
	}{
		{"cpu", cpu}, {"io", io}, {"mem", mem},
	} {
		if math.IsNaN(float64(f.val)) || math.IsInf(float64(f.val), 0) {
			return localError("busy " + f.name + " fraction must be finite")
		}
		if f.val < 0 || f.val > 1 {
			return localError("busy " + f.name + " fraction out of range 0..1")
		}
	}
	if force > BusyForce(3) {
		return localError("busy force out of range 0..3")
	}
	return nil
}

func busyArgs(cpu, io, mem float32, force BusyForce) wireBusy {
	return wireBusy{CPU: cpu, IO: io, Mem: mem, Force: force}
}

// ReportBusy sends a busy frame on the direct connection. It is only legal
// when the connection handshake declared a non-empty compensator name;
// creator-only connections return a LocalError and send nothing.
func (c *directConnection) ReportBusy(cpu, io, mem float32, force BusyForce) error {
	if err := validateBusyArgs(cpu, io, mem, force); err != nil {
		return err
	}
	if c.opts.CompensatorName == "" {
		return localError("report busy requires a non-empty handshake compensator name")
	}
	return c.conn.send(context.Background(), opBusy, busyArgs(cpu, io, mem, force))
}
