//! The fixture images the BLE RAM check is tested on.
pub const Case = enum {
    /// Every callback and everything it reaches stays in RAM.
    clean,
    /// One branch leaves a pointer unknown and the other points it at flash; both reach a load.
    branch_join,
    /// A flash address passed in a0 to a tail-called RAM helper that reads through it.
    tail_call_argument,
    /// A flash pointer spilled to the stack, reloaded into another register and read.
    stack_spill,
    /// A RAM data object holding a flash address that a callback reads through.
    data_pointer,
    /// A call into a flash function that is not a documented exit.
    flash_call,
    /// A `lui` past the end of flash whose load offset reaches back into it.
    numeric_address,
};
