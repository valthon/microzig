//! The starter clusters of ZCL revision 8 (07-5123-08).
//!
//! Each definition is read from two sources, never from memory:
//! - ids, data types, access and mandatory flags: zigpy 2.5.2
//!   (`zigpy/zcl/clusters/general.py`, `measurement.py`);
//! - Cluster Revision, defaults and ranges: the ESP Zigbee SDK v2.1.1 headers
//!   (`esp-zigbee-lib/include/ezbee/zcl/cluster/*_desc.h`, the `*_CLUSTER_REVISION`,
//!   `*_DEFAULT_VALUE`, `*_MIN_VALUE` and `*_MAX_VALUE` macros).
//! Names are the specification's attribute and command names in snake case.
//!
//! A cluster namespace holds `id`, `attributes`, `commands`, `cluster`, and
//! `instance(values)` for the server side (`client()` for the client side).
//! A default or range that is a sentinel ("unknown", "invalid") stays valid
//! as a value: see `zcl.Attribute.valid`.
const zcl = @import("../zcl.zig");
const device = @import("../device.zig");

fn server_instance(comptime cluster: zcl.Cluster, comptime values: zcl.Values(cluster, .server)) device.ClusterInstance {
    return device.instance(cluster, .server, values);
}

fn client_instance(comptime cluster: zcl.Cluster) device.ClusterInstance {
    return device.instance(cluster, .client, .{});
}

/// Basic (0x0000). zigpy `Basic`; ESP `basic_desc.h`, revision 3.
pub const basic = struct {
    pub const id: u16 = 0x0000;

    pub const PowerSource = enum(u8) {
        unknown = 0x00,
        mains_single_phase = 0x01,
        mains_three_phase = 0x02,
        battery = 0x03,
        dc_source = 0x04,
        emergency_mains_always_on = 0x05,
        emergency_mains_transfer_switch = 0x06,
        _,
    };
    pub const PhysicalEnvironment = enum(u8) { unspecified = 0x00, unknown = 0xff, _ };

    pub const attributes = struct {
        pub const zcl_version = zcl.attribute(u8, .{ .cluster = id, .id = 0x0000, .name = "zcl_version", .data_type = .uint8, .mandatory = true, .default = 0x08 });
        pub const application_version = zcl.attribute(u8, .{ .cluster = id, .id = 0x0001, .name = "application_version", .data_type = .uint8, .default = 0x00 });
        pub const stack_version = zcl.attribute(u8, .{ .cluster = id, .id = 0x0002, .name = "stack_version", .data_type = .uint8, .default = 0x00 });
        pub const hw_version = zcl.attribute(u8, .{ .cluster = id, .id = 0x0003, .name = "hw_version", .data_type = .uint8, .default = 0x00 });
        pub const manufacturer_name = zcl.attribute(zcl.String(32), .{ .cluster = id, .id = 0x0004, .name = "manufacturer_name", .data_type = .string });
        pub const model_identifier = zcl.attribute(zcl.String(32), .{ .cluster = id, .id = 0x0005, .name = "model_identifier", .data_type = .string });
        pub const date_code = zcl.attribute(zcl.String(16), .{ .cluster = id, .id = 0x0006, .name = "date_code", .data_type = .string });
        pub const power_source = zcl.attribute(PowerSource, .{ .cluster = id, .id = 0x0007, .name = "power_source", .data_type = .enum8, .mandatory = true, .default = .unknown });
        pub const location_description = zcl.attribute(zcl.String(16), .{ .cluster = id, .id = 0x0010, .name = "location_description", .data_type = .string, .access = .rw });
        pub const physical_environment = zcl.attribute(PhysicalEnvironment, .{ .cluster = id, .id = 0x0011, .name = "physical_environment", .data_type = .enum8, .access = .rw, .default = .unspecified });
        pub const device_enabled = zcl.attribute(bool, .{ .cluster = id, .id = 0x0012, .name = "device_enabled", .data_type = .boolean, .access = .rw, .default = true });
        pub const alarm_mask = zcl.attribute(u8, .{ .cluster = id, .id = 0x0013, .name = "alarm_mask", .data_type = .map8, .access = .rw, .default = 0x00 });
        pub const disable_local_config = zcl.attribute(u8, .{ .cluster = id, .id = 0x0014, .name = "disable_local_config", .data_type = .map8, .access = .rw, .default = 0x00 });
        pub const sw_build_id = zcl.attribute(zcl.String(16), .{ .cluster = id, .id = 0x4000, .name = "sw_build_id", .data_type = .string });
    };

    pub const commands = struct {
        pub const reset_to_factory_defaults: zcl.Command = .{ .cluster = id, .id = 0x00, .name = "reset_to_factory_defaults" };
    };

    pub const cluster: zcl.Cluster = .{
        .id = id,
        .revision = 3,
        .name = "basic",
        .attributes = &.{
            attributes.zcl_version,          attributes.application_version, attributes.stack_version,
            attributes.hw_version,           attributes.manufacturer_name,   attributes.model_identifier,
            attributes.date_code,            attributes.power_source,        attributes.location_description,
            attributes.physical_environment, attributes.device_enabled,      attributes.alarm_mask,
            attributes.disable_local_config, attributes.sw_build_id,
        },
        .commands = &.{commands.reset_to_factory_defaults},
    };

    pub fn instance(comptime values: zcl.Values(cluster, .server)) device.ClusterInstance {
        return server_instance(cluster, values);
    }
    pub fn client() device.ClusterInstance {
        return client_instance(cluster);
    }
};

/// Power Configuration (0x0001), mains and the first battery. zigpy
/// `PowerConfiguration` marks no attribute mandatory; the ESP descriptor
/// `ezb_zcl_power_config_cluster_config_t` creates some by default, which is
/// that SDK's choice, not the specification's. ESP `power_config_desc.h`,
/// revision 2.
pub const power_configuration = struct {
    pub const id: u16 = 0x0001;

    pub const BatterySize = enum(u8) {
        no_battery = 0x00,
        built_in = 0x01,
        other = 0x02,
        aa = 0x03,
        aaa = 0x04,
        c = 0x05,
        d = 0x06,
        cr2 = 0x07,
        cr123a = 0x08,
        unknown = 0xff,
        _,
    };

    pub const attributes = struct {
        pub const mains_voltage = zcl.attribute(u16, .{ .cluster = id, .id = 0x0000, .name = "mains_voltage", .data_type = .uint16, .default = 0xffff });
        pub const mains_frequency = zcl.attribute(u8, .{ .cluster = id, .id = 0x0001, .name = "mains_frequency", .data_type = .uint8 });
        pub const mains_alarm_mask = zcl.attribute(u8, .{ .cluster = id, .id = 0x0010, .name = "mains_alarm_mask", .data_type = .map8, .access = .rw, .default = 0x00 });
        pub const mains_voltage_min_threshold = zcl.attribute(u16, .{ .cluster = id, .id = 0x0011, .name = "mains_voltage_min_threshold", .data_type = .uint16, .access = .rw, .default = 0x0000 });
        pub const mains_voltage_max_threshold = zcl.attribute(u16, .{ .cluster = id, .id = 0x0012, .name = "mains_voltage_max_threshold", .data_type = .uint16, .access = .rw, .default = 0xffff });
        pub const mains_voltage_dwell_trip_point = zcl.attribute(u16, .{ .cluster = id, .id = 0x0013, .name = "mains_voltage_dwell_trip_point", .data_type = .uint16, .access = .rw, .default = 0x0000 });
        pub const battery_voltage = zcl.attribute(u8, .{ .cluster = id, .id = 0x0020, .name = "battery_voltage", .data_type = .uint8 });
        pub const battery_percentage_remaining = zcl.attribute(u8, .{ .cluster = id, .id = 0x0021, .name = "battery_percentage_remaining", .data_type = .uint8, .access = .rp, .default = 0x00 });
        pub const battery_manufacturer = zcl.attribute(zcl.String(16), .{ .cluster = id, .id = 0x0030, .name = "battery_manufacturer", .data_type = .string, .access = .rw });
        pub const battery_size = zcl.attribute(BatterySize, .{ .cluster = id, .id = 0x0031, .name = "battery_size", .data_type = .enum8, .access = .rw, .default = .unknown });
        pub const battery_a_hr_rating = zcl.attribute(u16, .{ .cluster = id, .id = 0x0032, .name = "battery_a_hr_rating", .data_type = .uint16, .access = .rw });
        pub const battery_quantity = zcl.attribute(u8, .{ .cluster = id, .id = 0x0033, .name = "battery_quantity", .data_type = .uint8, .access = .rw });
        pub const battery_rated_voltage = zcl.attribute(u8, .{ .cluster = id, .id = 0x0034, .name = "battery_rated_voltage", .data_type = .uint8, .access = .rw });
        pub const battery_alarm_mask = zcl.attribute(u8, .{ .cluster = id, .id = 0x0035, .name = "battery_alarm_mask", .data_type = .map8, .access = .rw, .default = 0x00 });
        pub const battery_voltage_min_threshold = zcl.attribute(u8, .{ .cluster = id, .id = 0x0036, .name = "battery_voltage_min_threshold", .data_type = .uint8, .access = .rw, .default = 0x00 });
        pub const battery_alarm_state = zcl.attribute(u32, .{ .cluster = id, .id = 0x003e, .name = "battery_alarm_state", .data_type = .map32, .default = 0x00 });
    };

    pub const cluster: zcl.Cluster = .{
        .id = id,
        .revision = 2,
        .name = "power_configuration",
        .attributes = &.{
            attributes.mains_voltage,               attributes.mains_frequency,              attributes.mains_alarm_mask,
            attributes.mains_voltage_min_threshold, attributes.mains_voltage_max_threshold,  attributes.mains_voltage_dwell_trip_point,
            attributes.battery_voltage,             attributes.battery_percentage_remaining, attributes.battery_manufacturer,
            attributes.battery_size,                attributes.battery_a_hr_rating,          attributes.battery_quantity,
            attributes.battery_rated_voltage,       attributes.battery_alarm_mask,           attributes.battery_voltage_min_threshold,
            attributes.battery_alarm_state,
        },
    };

    pub fn instance(comptime values: zcl.Values(cluster, .server)) device.ClusterInstance {
        return server_instance(cluster, values);
    }
    pub fn client() device.ClusterInstance {
        return client_instance(cluster);
    }
};

/// Identify (0x0003). zigpy `Identify`; ESP `identify_desc.h`, revision 2.
pub const identify = struct {
    pub const id: u16 = 0x0003;

    pub const EffectIdentifier = enum(u8) {
        blink = 0x00,
        breathe = 0x01,
        okay = 0x02,
        channel_change = 0x0b,
        finish_effect = 0xfe,
        stop_effect = 0xff,
        _,
    };
    pub const EffectVariant = enum(u8) { default = 0x00, _ };

    pub const attributes = struct {
        pub const identify_time = zcl.attribute(u16, .{ .cluster = id, .id = 0x0000, .name = "identify_time", .data_type = .uint16, .access = .rw, .mandatory = true, .default = 0x0000 });
    };

    pub const commands = struct {
        pub const identify: zcl.Command = .{ .cluster = id, .id = 0x00, .name = "identify", .Payload = struct { identify_time: u16 }, .fields = &.{.uint16} };
        pub const identify_query: zcl.Command = .{ .cluster = id, .id = 0x01, .name = "identify_query" };
        pub const trigger_effect: zcl.Command = .{ .cluster = id, .id = 0x40, .name = "trigger_effect", .Payload = struct { effect_identifier: EffectIdentifier, effect_variant: EffectVariant }, .fields = &.{ .enum8, .enum8 } };
        pub const identify_query_response: zcl.Command = .{ .cluster = id, .id = 0x00, .side = .client, .name = "identify_query_response", .Payload = struct { timeout: u16 }, .fields = &.{.uint16}, .response_to = 0x01 };
    };

    pub const cluster: zcl.Cluster = .{
        .id = id,
        .revision = 2,
        .name = "identify",
        .attributes = &.{attributes.identify_time},
        .commands = &.{ commands.identify, commands.identify_query, commands.trigger_effect, commands.identify_query_response },
    };

    pub fn instance(comptime values: zcl.Values(cluster, .server)) device.ClusterInstance {
        return server_instance(cluster, values);
    }
    pub fn client() device.ClusterInstance {
        return client_instance(cluster);
    }
};

/// On/Off (0x0006). zigpy `OnOff`; ESP `on_off_desc.h`, revision 2.
pub const on_off = struct {
    pub const id: u16 = 0x0006;

    pub const OffEffectIdentifier = enum(u8) { delayed_all_off = 0x00, dying_light = 0x01, _ };
    pub const StartUpOnOff = enum(u8) { off = 0x00, on = 0x01, toggle = 0x02, previous = 0xff, _ };
    pub const OnOffControl = packed struct(u8) { accept_only_when_on: bool = false, reserved: u7 = 0 };

    pub const attributes = struct {
        pub const on_off = zcl.attribute(bool, .{ .cluster = id, .id = 0x0000, .name = "on_off", .data_type = .boolean, .access = .rps, .mandatory = true, .default = false });
        pub const global_scene_control = zcl.attribute(bool, .{ .cluster = id, .id = 0x4000, .name = "global_scene_control", .data_type = .boolean, .default = true });
        pub const on_time = zcl.attribute(u16, .{ .cluster = id, .id = 0x4001, .name = "on_time", .data_type = .uint16, .access = .rw, .default = 0x0000 });
        pub const off_wait_time = zcl.attribute(u16, .{ .cluster = id, .id = 0x4002, .name = "off_wait_time", .data_type = .uint16, .access = .rw, .default = 0x0000 });
        pub const start_up_on_off = zcl.attribute(StartUpOnOff, .{ .cluster = id, .id = 0x4003, .name = "start_up_on_off", .data_type = .enum8, .access = .rw, .default = .off });
    };

    pub const commands = struct {
        pub const off: zcl.Command = .{ .cluster = id, .id = 0x00, .name = "off" };
        pub const on: zcl.Command = .{ .cluster = id, .id = 0x01, .name = "on" };
        pub const toggle: zcl.Command = .{ .cluster = id, .id = 0x02, .name = "toggle" };
        pub const off_with_effect: zcl.Command = .{ .cluster = id, .id = 0x40, .name = "off_with_effect", .Payload = struct { effect_identifier: OffEffectIdentifier, effect_variant: u8 }, .fields = &.{ .enum8, .uint8 } };
        pub const on_with_recall_global_scene: zcl.Command = .{ .cluster = id, .id = 0x41, .name = "on_with_recall_global_scene" };
        pub const on_with_timed_off: zcl.Command = .{ .cluster = id, .id = 0x42, .name = "on_with_timed_off", .Payload = struct { on_off_control: OnOffControl, on_time: u16, off_wait_time: u16 }, .fields = &.{ .map8, .uint16, .uint16 } };
    };

    pub const cluster: zcl.Cluster = .{
        .id = id,
        .revision = 2,
        .name = "on_off",
        .attributes = &.{ attributes.on_off, attributes.global_scene_control, attributes.on_time, attributes.off_wait_time, attributes.start_up_on_off },
        .commands = &.{ commands.off, commands.on, commands.toggle, commands.off_with_effect, commands.on_with_recall_global_scene, commands.on_with_timed_off },
    };

    pub fn instance(comptime values: zcl.Values(cluster, .server)) device.ClusterInstance {
        return server_instance(cluster, values);
    }
    pub fn client() device.ClusterInstance {
        return client_instance(cluster);
    }
};

/// Level Control (0x0008). zigpy `LevelControl`; ESP `level_desc.h`, revision 3.
pub const level_control = struct {
    pub const id: u16 = 0x0008;

    pub const MoveMode = enum(u8) { up = 0x00, down = 0x01, _ };
    pub const Options = packed struct(u8) { execute_if_off: bool = false, couple_color_temp_to_level: bool = false, reserved: u6 = 0 };

    pub const attributes = struct {
        pub const current_level = zcl.attribute(u8, .{ .cluster = id, .id = 0x0000, .name = "current_level", .data_type = .uint8, .access = .rps, .mandatory = true, .default = 0xff });
        pub const remaining_time = zcl.attribute(u16, .{ .cluster = id, .id = 0x0001, .name = "remaining_time", .data_type = .uint16, .default = 0x0000 });
        pub const min_level = zcl.attribute(u8, .{ .cluster = id, .id = 0x0002, .name = "min_level", .data_type = .uint8, .default = 0x00 });
        pub const max_level = zcl.attribute(u8, .{ .cluster = id, .id = 0x0003, .name = "max_level", .data_type = .uint8, .default = 0xff });
        pub const current_frequency = zcl.attribute(u16, .{ .cluster = id, .id = 0x0004, .name = "current_frequency", .data_type = .uint16, .access = .rps, .default = 0x0000 });
        pub const min_frequency = zcl.attribute(u16, .{ .cluster = id, .id = 0x0005, .name = "min_frequency", .data_type = .uint16, .default = 0x0000 });
        pub const max_frequency = zcl.attribute(u16, .{ .cluster = id, .id = 0x0006, .name = "max_frequency", .data_type = .uint16, .default = 0x0000 });
        pub const options = zcl.attribute(Options, .{ .cluster = id, .id = 0x000f, .name = "options", .data_type = .map8, .access = .rw, .default = .{} });
        pub const on_off_transition_time = zcl.attribute(u16, .{ .cluster = id, .id = 0x0010, .name = "on_off_transition_time", .data_type = .uint16, .access = .rw, .default = 0x0000 });
        pub const on_level = zcl.attribute(u8, .{ .cluster = id, .id = 0x0011, .name = "on_level", .data_type = .uint8, .access = .rw, .default = 0xff });
        pub const on_transition_time = zcl.attribute(u16, .{ .cluster = id, .id = 0x0012, .name = "on_transition_time", .data_type = .uint16, .access = .rw, .default = 0xffff, .min = 0x0000, .max = 0xfffe });
        pub const off_transition_time = zcl.attribute(u16, .{ .cluster = id, .id = 0x0013, .name = "off_transition_time", .data_type = .uint16, .access = .rw, .default = 0xffff, .min = 0x0000, .max = 0xfffe });
        pub const default_move_rate = zcl.attribute(u8, .{ .cluster = id, .id = 0x0014, .name = "default_move_rate", .data_type = .uint8, .access = .rw, .min = 0x00, .max = 0xfe });
        pub const start_up_current_level = zcl.attribute(u8, .{ .cluster = id, .id = 0x4000, .name = "start_up_current_level", .data_type = .uint8, .access = .rw });
    };

    pub const commands = struct {
        pub const move_to_level: zcl.Command = .{ .cluster = id, .id = 0x00, .name = "move_to_level", .Payload = struct { level: u8, transition_time: u16, options_mask: ?Options = null, options_override: ?Options = null }, .fields = &.{ .uint8, .uint16, .map8, .map8 } };
        pub const move: zcl.Command = .{ .cluster = id, .id = 0x01, .name = "move", .Payload = struct { move_mode: MoveMode, rate: u8, options_mask: ?Options = null, options_override: ?Options = null }, .fields = &.{ .enum8, .uint8, .map8, .map8 } };
        pub const step: zcl.Command = .{ .cluster = id, .id = 0x02, .name = "step", .Payload = struct { step_mode: MoveMode, step_size: u8, transition_time: u16, options_mask: ?Options = null, options_override: ?Options = null }, .fields = &.{ .enum8, .uint8, .uint16, .map8, .map8 } };
        pub const stop: zcl.Command = .{ .cluster = id, .id = 0x03, .name = "stop", .Payload = struct { options_mask: ?Options = null, options_override: ?Options = null }, .fields = &.{ .map8, .map8 } };
        pub const move_to_level_with_on_off: zcl.Command = .{ .cluster = id, .id = 0x04, .name = "move_to_level_with_on_off", .Payload = move_to_level.Payload, .fields = move_to_level.fields };
        pub const move_with_on_off: zcl.Command = .{ .cluster = id, .id = 0x05, .name = "move_with_on_off", .Payload = move.Payload, .fields = move.fields };
        pub const step_with_on_off: zcl.Command = .{ .cluster = id, .id = 0x06, .name = "step_with_on_off", .Payload = step.Payload, .fields = step.fields };
        pub const stop_with_on_off: zcl.Command = .{ .cluster = id, .id = 0x07, .name = "stop_with_on_off", .Payload = stop.Payload, .fields = stop.fields };
        pub const move_to_closest_frequency: zcl.Command = .{ .cluster = id, .id = 0x08, .name = "move_to_closest_frequency", .Payload = struct { frequency: u16 }, .fields = &.{.uint16} };
    };

    pub const cluster: zcl.Cluster = .{
        .id = id,
        .revision = 3,
        .name = "level_control",
        .attributes = &.{
            attributes.current_level,     attributes.remaining_time,         attributes.min_level,
            attributes.max_level,         attributes.current_frequency,      attributes.min_frequency,
            attributes.max_frequency,     attributes.options,                attributes.on_off_transition_time,
            attributes.on_level,          attributes.on_transition_time,     attributes.off_transition_time,
            attributes.default_move_rate, attributes.start_up_current_level,
        },
        .commands = &.{
            commands.move_to_level,             commands.move,             commands.step,             commands.stop,
            commands.move_to_level_with_on_off, commands.move_with_on_off, commands.step_with_on_off, commands.stop_with_on_off,
            commands.move_to_closest_frequency,
        },
    };

    pub fn instance(comptime values: zcl.Values(cluster, .server)) device.ClusterInstance {
        return server_instance(cluster, values);
    }
    pub fn client() device.ClusterInstance {
        return client_instance(cluster);
    }
};

/// Temperature Measurement (0x0402), in 0.01 °C. zigpy `TemperatureMeasurement`;
/// ESP `temperature_measurement_desc.h`, revision 3. 0x8000 is "invalid".
pub const temperature_measurement = struct {
    pub const id: u16 = 0x0402;

    pub const attributes = struct {
        pub const measured_value = zcl.attribute(i16, .{ .cluster = id, .id = 0x0000, .name = "measured_value", .data_type = .int16, .access = .rp, .mandatory = true, .default = -0x8000 });
        pub const min_measured_value = zcl.attribute(i16, .{ .cluster = id, .id = 0x0001, .name = "min_measured_value", .data_type = .int16, .mandatory = true, .default = -0x8000, .min = -27315, .max = 0x7ffe });
        pub const max_measured_value = zcl.attribute(i16, .{ .cluster = id, .id = 0x0002, .name = "max_measured_value", .data_type = .int16, .mandatory = true, .default = -0x8000, .min = -27314, .max = 0x7fff });
        pub const tolerance = zcl.attribute(u16, .{ .cluster = id, .id = 0x0003, .name = "tolerance", .data_type = .uint16, .min = 0x0000, .max = 0x0800 });
    };

    pub const cluster: zcl.Cluster = .{
        .id = id,
        .revision = 3,
        .name = "temperature_measurement",
        .attributes = &.{ attributes.measured_value, attributes.min_measured_value, attributes.max_measured_value, attributes.tolerance },
    };

    pub fn instance(comptime values: zcl.Values(cluster, .server)) device.ClusterInstance {
        return server_instance(cluster, values);
    }
    pub fn client() device.ClusterInstance {
        return client_instance(cluster);
    }
};

/// Relative Humidity Measurement (0x0405), in 0.01 %. zigpy `RelativeHumidity`;
/// ESP `rel_humidity_measurement_desc.h`, revision 2. 0xffff is "invalid".
pub const relative_humidity_measurement = struct {
    pub const id: u16 = 0x0405;

    pub const attributes = struct {
        pub const measured_value = zcl.attribute(u16, .{ .cluster = id, .id = 0x0000, .name = "measured_value", .data_type = .uint16, .access = .rp, .mandatory = true, .default = 0xffff });
        pub const min_measured_value = zcl.attribute(u16, .{ .cluster = id, .id = 0x0001, .name = "min_measured_value", .data_type = .uint16, .mandatory = true, .default = 0xffff, .min = 0x0000, .max = 0x270f });
        pub const max_measured_value = zcl.attribute(u16, .{ .cluster = id, .id = 0x0002, .name = "max_measured_value", .data_type = .uint16, .mandatory = true, .default = 0xffff, .min = 0x0001, .max = 0x2710 });
        pub const tolerance = zcl.attribute(u16, .{ .cluster = id, .id = 0x0003, .name = "tolerance", .data_type = .uint16, .min = 0x0000, .max = 0x0800 });
    };

    pub const cluster: zcl.Cluster = .{
        .id = id,
        .revision = 2,
        .name = "relative_humidity_measurement",
        .attributes = &.{ attributes.measured_value, attributes.min_measured_value, attributes.max_measured_value, attributes.tolerance },
    };

    pub fn instance(comptime values: zcl.Values(cluster, .server)) device.ClusterInstance {
        return server_instance(cluster, values);
    }
    pub fn client() device.ClusterInstance {
        return client_instance(cluster);
    }
};

const std = @import("std");

test "starter clusters satisfy the declaration rules" {
    const dev: device.Device = comptime .{ .role = .router, .endpoints = &.{.{
        .id = 1,
        .device_id = 0x0100,
        .servers = &.{
            basic.instance(.{ .manufacturer_name = .init("MicroZig"), .model_identifier = .init("light"), .power_source = .mains_single_phase }),
            power_configuration.instance(.{ .battery_percentage_remaining = 200 }),
            identify.instance(.{}),
            on_off.instance(.{ .on_off = false }),
            level_control.instance(.{ .current_level = 0x80 }),
            temperature_measurement.instance(.{ .min_measured_value = -4000, .max_measured_value = 12500 }),
            relative_humidity_measurement.instance(.{}),
        },
        .clients = &.{ on_off.client(), identify.client() },
    }} };
    try std.testing.expectEqual(@as(?[]const u8, null), comptime device.check(dev));
}

test "instances take the mandatory defaults and the Cluster Revision" {
    const ci = comptime on_off.instance(.{});
    try std.testing.expectEqual(@as(usize, 2), ci.values.len);
    try std.testing.expectEqual(@as(u16, 0xfffd), ci.values[0].attribute.id);
    try std.testing.expectEqual(@as(u16, 2), comptime ci.values[0].get());
    try std.testing.expectEqual(false, comptime ci.values[1].get());
    const named = comptime basic.instance(.{ .model_identifier = .init("light") });
    try std.testing.expectEqualStrings("light", comptime blk: {
        const v = named.values[2].get();
        break :blk v.data[0..v.len];
    });
}

test "command payloads of the starter clusters encode as zigpy's schemas" {
    var out: [8]u8 = undefined;
    const n = try zcl.codec.encode_payload(on_off.commands.on_with_timed_off, .{ .on_off_control = .{ .accept_only_when_on = true }, .on_time = 0x0102, .off_wait_time = 0x0304 }, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x02, 0x01, 0x04, 0x03 }, out[0..n]);
    const step = try zcl.codec.decode_payload(level_control.commands.step, &.{ 0x01, 0x10, 0x0a, 0x00 });
    try std.testing.expectEqual(level_control.MoveMode.down, step.step_mode);
    try std.testing.expectEqual(@as(?level_control.Options, null), step.options_mask);
}
