// A G1 positive control, appended by g1.py to a copy of src/ct.zig: a function of the core
// exported under its own name, without the core's symbol prefix, with a loop over a data byte.
// G1 gates the core by section, so the function's conditional branch fails it:
// conditional_branches.

pub export fn control_exported(x: *const [32]u8) u32 {
    var acc: u32 = 0;
    var i: u32 = 0;
    while (i < x[0]) : (i += 1) acc +%= x[i & 31] *% i;
    return acc;
}
