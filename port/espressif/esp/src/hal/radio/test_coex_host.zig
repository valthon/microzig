pub const rtos_host_probe = {};
pub const ets_timer = opaque {};
pub const OSI_FUNCS_TIME_BLOCKING = 0xffffffff;
pub const options = struct {
    pub const hal = struct {
        pub const radio = struct {
            pub const radios = struct {
                pub const ble = true;
                pub fn coexistence() bool {
                    return true;
                }
            };
        };
        pub const rtos = struct {
            const TickFrequency = enum(u32) { _ };
            pub const tick_freq: TickFrequency = @fromBackingInt(100);
            pub const priority_bits = 4;
            pub const ready_queue_force_no_buckets = false;
            pub const preempt_same_priority_tasks_on_tick = false;
            pub const cpu_interrupt = struct {
                pub fn set_pending(pending: bool) void {
                    if (pending) yield_requests += 1;
                }
            };
        };
    };
};
pub const cpu = struct {
    pub const csr = struct {
        pub const mscratch = struct {
            pub fn read_raw() usize {
                return 1;
            }
        };
    };
};
pub const interrupt = struct {
    pub fn enter_critical_section() @This() {
        return .{};
    }

    pub fn leave(_: @This()) void {}
};
pub var yield_requests: usize = 0;
pub var bitmap: u32 = 0;
pub fn coex_schm_status_bit_set(kind: u32, bits: u32) void {
    if (kind == 1) bitmap |= bits;
}
pub fn coex_schm_status_bit_clear(kind: u32, bits: u32) void {
    if (kind == 1) bitmap &= ~bits;
}
