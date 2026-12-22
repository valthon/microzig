const microzig = @import("microzig");
const register = &microzig.chip.peripherals.EXTEND.EXTEND_CTR;

/// Preserve the W1C lock-up reset cause during control updates (RM V2.5
/// §33.2.1). Only a caller explicitly supplying the flag acknowledges it.
pub fn modify(fields: anytype) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    var value = register.read();
    if (@hasField(@TypeOf(value), "LOCKUP_RSTF")) value.LOCKUP_RSTF = 0;
    if (@hasField(@TypeOf(value), "LKUPRST")) value.LKUPRST = 0;
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field|
        @field(value, field) = @field(fields, field);
    register.write(value);
}
