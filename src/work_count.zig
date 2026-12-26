//! Steps taken by the walks over member chains, counted in test builds so
//! tests can tell linear work from quadratic without timing anything.

pub var steps: usize = 0;

pub inline fn step() void {
    if (@import("builtin").is_test) steps += 1;
}
