//! What the OpenThread adapter needs of a radio. This file imports neither
//! OpenThread nor C, so a port's host tests can hold their driver to it.
const Radio = @import("microzig").drivers.base.IEEE802154_Radio;

/// Of every node. One with CSL needs timed operations too.
pub const required = Radio.Capabilities{
    .ack_timeout = true,
    .csma_backoff = true,
    .sleep_to_tx = true,
    .rx_on_when_idle = true,
    .src_match = true,
    .enhanced_ack = true,
    .transmit_security = true,
    .receive_after_transmit = true,
};
/// Optional in the radio interface, but a node calls them.
pub const required_calls = .{
    "set_rx_on_when_idle",
    "set_src_match_enabled",
    "add_src_match",
    "remove_src_match",
    "clear_src_match",
    "set_mac_keys",
    "raise_frame_counter",
    "set_ack_probing",
    "set_accept_unaddressed",
};
/// Only a node with CSL makes these calls.
pub const required_csl_calls = .{
    "receive_at",
    "set_csl",
    "set_csl_sample_time",
    "clock_accuracy",
    "tx_at_lateness_us",
};

/// The first capability or call that `radio` lacks.
pub fn missing(radio: Radio) ?[]const u8 {
    const caps = radio.capabilities();
    if (!caps.transmit_timing) return "transmit_timing";
    if (!caps.receive_timing) return "receive_timing";
    inline for (required_csl_calls) |name| {
        if (@field(radio.vtable, name) == null) return name;
    }
    return missing_without_csl(radio);
}

/// `missing`, for a node built without CSL, the only user of timed operations.
pub fn missing_without_csl(radio: Radio) ?[]const u8 {
    const caps = radio.capabilities();
    inline for (@typeInfo(Radio.Capabilities).@"struct".field_names) |name| {
        if (@FieldType(Radio.Capabilities, name) == bool and @field(required, name) and !@field(caps, name)) return name;
    }
    inline for (required_calls) |name| {
        if (@field(radio.vtable, name) == null) return name;
    }
    if (caps.energy_scan and radio.vtable.energy_scan == null) return "energy_scan";
    if (caps.alternate_short_address and radio.vtable.set_alternate_short_address == null) return "set_alternate_short_address";
    return null;
}

pub fn check(radio: Radio) error{Unsupported}!void {
    if (missing(radio) != null) return error.Unsupported;
}

pub fn check_without_csl(radio: Radio) error{Unsupported}!void {
    if (missing_without_csl(radio) != null) return error.Unsupported;
}
