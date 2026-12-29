//! Internal register load. The caller owns the counter and serializes the
//! write. The guard keeps the folded time seed (C6 TRM v1.2 §13.4.1).
const SYSTIMER = @import("microzig").chip.peripherals.SYSTIMER;
const Unit = @import("systimer.zig").Unit;

pub inline fn load(self: Unit, value: u52) void {
    const LOAD: @TypeOf(&SYSTIMER.UNIT0_LOAD) = switch (self) {
        .unit0 => &SYSTIMER.UNIT0_LOAD,
        .unit1 => @ptrCast(&SYSTIMER.UNIT1_LOAD),
    };
    const LO: @TypeOf(&SYSTIMER.UNIT0_LOAD_LO) = switch (self) {
        .unit0 => &SYSTIMER.UNIT0_LOAD_LO,
        .unit1 => @ptrCast(&SYSTIMER.UNIT1_LOAD_LO),
    };
    const HI: @TypeOf(&SYSTIMER.UNIT0_LOAD_HI) = switch (self) {
        .unit0 => &SYSTIMER.UNIT0_LOAD_HI,
        .unit1 => @ptrCast(&SYSTIMER.UNIT1_LOAD_HI),
    };

    LO.write(.{ .TIMER_UNIT0_LOAD_LO = @truncate(value) });
    HI.write(.{ .TIMER_UNIT0_LOAD_HI = @truncate(value >> 32) });
    LOAD.write(.{ .TIMER_UNIT0_LOAD = 1 });
}
