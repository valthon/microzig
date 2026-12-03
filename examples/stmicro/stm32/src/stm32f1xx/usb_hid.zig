//NOTE: This is just an experimental test, USB HAL for the F1 family is not complete.
//NOTE: THIS EXAMPLE ONLY RUNS IN RELEASE BUILDS, debug builds add too much overhead and USB ends up missing response timing

const std = @import("std");
const microzig = @import("microzig");

const stm32 = microzig.hal;
const rcc = stm32.rcc;
const gpio = stm32.gpio;
const time = stm32.time;
const Duration = microzig.drivers.time.Duration;
const usb_ll = stm32.usb.usb_ll;
const descriptor = microzig.core.usb.descriptor;

const EP_Control = usb_ll.EP_Control;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{
        .USB_LP_CAN1_RX0 = .{ .c = usb_ll.usb_handler },
    },
};

comptime {
    _ = microzig.export_startup();
}

const ep0_max_packet_size = 64;
const report_max_packet_size = 8;

// ============== HID Descriptor ================
const DeviceDescriptor = [18]u8{
    0x12, // bLength
    0x01, // bDescriptorType (Device)
    0x10, 0x01, // bcdUSB (USB 1.1)
    0x00, // bDeviceClass (Defined at Interface)
    0x00, // bDeviceSubClass
    0x00, // bDeviceProtocol
    ep0_max_packet_size, // bMaxPacketSize0
    0x55, 0xF0, // idVendor FOSS
    0x01, 0x98, // idProduct (0x9801) HID
    0x00, 0x01, // bcdDevice (1.00)
    0x01, // iManufacturer (String Index 1)
    0x02, // iProduct (String Index 2)
    0x03, // iSerialNumber (Index 3)
    0x01, // bNumConfigurations
};

const lang_id: descriptor.String = .from_lang(.English);
const prod_id: descriptor.String = .from_str("STM32 HID example");
const manu_id: descriptor.String = .from_str("MicroZig");
const serial_id: descriptor.String = .from_str("12345");

const ConfigurationDescriptor = [34]u8{
    // Configuration Descriptor (9 bytes)
    0x09, // bLength
    0x02, // bDescriptorType (Configuration)
    0x22, 0x00, // wTotalLength (34 bytes)
    0x01, // bNumInterfaces
    0x01, // bConfigurationValue
    0x00, // iConfiguration (None)
    0x80, // bmAttributes (Bus Powered)
    0x32, // bMaxPower (100 mA)

    // Interface Descriptor (9 bytes)
    0x09, // bLength
    0x04, // bDescriptorType (Interface)
    0x00, // bInterfaceNumber
    0x00, // bAlternateSetting
    0x01, // bNumEndpoints
    0x03, // bInterfaceClass (HID)
    0x01, // bInterfaceSubClass (Boot Interface)
    0x01, // bInterfaceProtocol (Keyboard)
    0x00, // iInterface (None)

    // HID Descriptor (9 bytes)
    0x09, // bLength
    0x21, // bDescriptorType (HID)
    0x11, 0x01, // bcdHID (1.11)
    0x00, // bCountryCode (Not Supported)
    0x01, // bNumDescriptors
    0x22, // bDescriptorType (Report)
    0x3F, 0x00, // wDescriptorLength (62 bytes)

    // Endpoint Descriptor (7 bytes)
    0x07, // bLength
    0x05, // bDescriptorType (Endpoint)
    0x81, // bEndpointAddress (EP1 IN)
    0x03, // bmAttributes (Interrupt)
    report_max_packet_size, 0x00, // wMaxPacketSize
    0x0A, // bInterval (10 ms)
};

const ReportDescriptor = [63]u8{
    0x05, 0x01, // Usage Page (Generic Desktop)
    0x09, 0x06, // Usage (Keyboard)
    0xA1, 0x01, // Collection (Application)

    // Modifier Keys (Shift, Ctrl, Alt, etc)
    0x05, 0x07, // Usage Page (Key Codes)
    0x19, 0xE0, // Usage Minimum (0xE0)
    0x29, 0xE7, // Usage Maximum (0xE7)
    0x15, 0x00, // Logical Minimum (0)
    0x25, 0x01, // Logical Maximum (1)
    0x75, 0x01, // Report Size (1 bit)
    0x95, 0x08, // Report Count (8 bits)
    0x81, 0x02, // Input (Data, Var, Abs)

    // Reserved (1 byte)
    0x95, 0x01, // Report Count (1)
    0x75, 0x08, // Report Size (8)
    0x81, 0x01, // Input (Const)

    // Key Array (6 bytes)
    0x95, 0x06, // Report Count (6)
    0x75, 0x08, // Report Size (8)
    0x15, 0x00, // Logical Minimum (0)
    0x25, 0x65, // Logical Maximum (101)
    0x05, 0x07, // Usage Page (Key Codes)
    0x19, 0x00, // Usage Minimum (0)
    0x29, 0x65, // Usage Maximum (101)
    0x81, 0x00, // Input (Data, Array)

    // Output (LEDs: Caps Lock, Num Lock, etc)
    0x95, 0x05, // Report Count (5)
    0x75, 0x01, // Report Size (1)
    0x05, 0x08, // Usage Page (LEDs)
    0x19, 0x01, // Usage Minimum (1)
    0x29, 0x05, // Usage Maximum (5)
    0x91, 0x02, // Output (Data, Var, Abs)

    // Reserved (3 bits)
    0x95, 0x01, // Report Count (1)
    0x75, 0x03, // Report Size (3)
    0x91, 0x01, // Output (Const)
    0xC0, // End Collection
};

// ============== HID Descriptor ================

//=============== USB DATA =================
var EP0_RX_BUFFER: [64]u8 = undefined;
var USB_RX_BUFFER: [64]u8 = undefined;
var hid_send: [8]u8 = @splat(0);
var to_report: bool = false;
var device_addr: ?u7 = null;
var config: bool = false;
//=============== USB DATA =================

fn get_string(index: usize) []const u8 {
    return switch (index) {
        0 => lang_id.data,
        1 => manu_id.data,
        2 => prod_id.data,
        3 => serial_id.data,
        else => &[_]u8{},
    };
}

//TODO port USB driver from RPxxxx USB HAL
fn get_descriptor(setup: []const u8, epc: EP_Control) void {
    const descriptor_type = setup[3];
    const descriptor_length: u16 = @as(u16, setup[6]) | (@as(u16, setup[7]) << 8);

    const buffer: []const u8 = switch (descriptor_type) {
        0x01 => &DeviceDescriptor,
        0x02 => &ConfigurationDescriptor,
        0x03 => get_string(setup[2]),
        0x22 => &ReportDescriptor,
        else => {
            return;
        },
    };

    const length = @min(buffer.len, descriptor_length);

    epc.USB_send(buffer[0..length], .force_data1) catch unreachable;
}

fn set_addr(receive_addr: u7, epc: EP_Control) void {
    device_addr = receive_addr;
    epc.ZLP(.force_data1) catch unreachable;
}

fn ep0_setup(epc: EP_Control, _: ?*anyopaque) void {
    device_addr = null;
    const setup = epc.read_buffer(&EP0_RX_BUFFER) catch unreachable;
    if (setup.len == 0) {
        return;
    }

    switch (setup[1]) {
        0x06 => get_descriptor(setup, epc),
        0x05 => set_addr(@intCast(setup[2]), epc),
        0x09 => {
            epc.ZLP(.force_data1) catch unreachable;
            config = true;
            to_report = false;
        },
        else => {
            epc.ZLP(.force_data1) catch unreachable;
        },
    }
}

fn ep0_rx(epc: EP_Control, _: ?*anyopaque) void {
    epc.set_status(.RX, .Valid, .no_change) catch unreachable;
}

fn ep0_tx(epc: EP_Control, _: ?*anyopaque) void {
    if (device_addr) |addr| {
        device_addr = null;
        usb_ll.set_addr(addr);
    }
    epc.set_status(.RX, .Valid, .no_change) catch unreachable;
}

fn ep1_tx(epc: EP_Control, _: ?*anyopaque) void {
    to_report = false;
    epc.set_status(.TX, .Nak, .no_change) catch unreachable;
}

const endpoint0 = usb_ll.Endpoint{
    .ep_control = .EPC0,
    .endpoint = 0,
    .ep_type = .Control,
    .ep_kind = false,
    .rx_reset_state = .Valid,
    .tx_reset_state = .Nak,
    .rx_buffer_size = .from_bytes(ep0_max_packet_size),
    .tx_buffer_size = ep0_max_packet_size,
    .tx_max_packet_size = ep0_max_packet_size,
    .rx_callback = ep0_rx,
    .tx_callback = ep0_tx,
    .setup_callback = ep0_setup,
};

const endpoint1 = usb_ll.Endpoint{
    .ep_control = .EPC1,
    .endpoint = 1,
    .ep_type = .Interrupt,
    .ep_kind = false,
    .tx_reset_state = .Nak,
    .rx_buffer_size = .from_bytes(0),
    .tx_buffer_size = 16,
    .tx_max_packet_size = report_max_packet_size,
    .tx_callback = ep1_tx,
};

fn bus_reset(_: ?*anyopaque) void {
    device_addr = null;
    config = false;
    to_report = false;
    usb_ll.default_reset_handler();
}

const usb_conf = usb_ll.Config{
    .endpoints = &.{ endpoint0, endpoint1 },
    .RX_buffer = &USB_RX_BUFFER,
    .reset_callback = bus_reset,
};

//TODO: full HID report function
fn report(keys: []const u8) void {
    const len = @min(keys.len, 5);
    while (true) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!config) return;
        if (to_report) continue;

        std.mem.copyForwards(u8, hid_send[3..], keys[0..len]);
        to_report = true;
        EP_Control.EPC1.USB_send(&hid_send, .no_change) catch unreachable;
        return;
    }
}

pub fn main() !void {
    _ = try rcc.apply(.{
        .PLLSourceVirtual = .HSE_Div_PREDIV,
        .PLLMUL = .Mul9,
        .SYSCLKSource = .PLL1_P,
        .APB1CLKDivider = .Div2,
        .USBPrescaler = .Div1_5,
        .flags = .{
            .HSEOscillator = true,
            .USBUsed_ForRCC = true,
        },
    });

    rcc.enable_clock(.GPIOA);
    rcc.enable_clock(.GPIOB);
    rcc.enable_clock(.GPIOC);
    rcc.enable_clock(.TIM2);
    rcc.enable_clock(.USB);
    time.init_timer(.TIM2);

    const led = gpio.Pin.from_port(.B, 2);

    //NOTE: the stm32f103 does not have an internal 1.5k pull-up resistor for USB, you must add one externally
    usb_ll.usb_init(usb_conf, Duration.from_ms(25));
    led.set_output_mode(.general_purpose_push_pull, .max_50MHz);
    while (true) {
        time.sleep_ms(1000);
        led.toggle();
        report(&.{ 0xb, 0x8, 0xf });
        report(&.{ 0, 0, 0, 0, 0, 0 });
        report(&.{ 0xf, 0x12, 0x2c });
        report(&.{ 0, 0, 0, 0, 0, 0 });
        report(&.{ 0x1a, 0x12, 0x15, 0xf, 0x7 });
        report(&.{ 0, 0, 0, 0, 0, 0 });
        report(&.{0x28});
        report(&.{ 0, 0, 0, 0, 0, 0 });
    }
}

test "HID retires pending state on SETUP, completion and reset" {
    const host = microzig.testing_usb;
    try host.start(usb_conf);
    defer host.stop();

    usb_ll.set_addr(0);
    host.load_ep0(&.{ 0, 5, 42, 0, 0, 0, 0, 0 });
    ep0_setup(.EPC0, null);
    try std.testing.expectEqual(@as(u7, 0), host.address());

    host.load_ep0(&.{ 0, 9, 1, 0, 0, 0, 0, 0 });
    ep0_setup(.EPC0, null);
    ep0_tx(.EPC0, null);
    try std.testing.expectEqual(@as(u7, 0), host.address());

    // HID status completion applies an address once.
    host.load_ep0(&.{ 0, 5, 42, 0, 0, 0, 0, 0 });
    ep0_setup(.EPC0, null);
    ep0_tx(.EPC0, null);
    try std.testing.expectEqual(@as(u7, 42), host.address());
    try std.testing.expectEqual(@as(?u7, null), device_addr);

    // HID bus reset clears the session and releases a pending report.
    usb_ll.set_addr(12);
    device_addr = 42;
    config = true;
    to_report = true;
    host.raise_reset();
    microzig_options.interrupts.USB_LP_CAN1_RX0.c();

    try std.testing.expectEqual(@as(u7, 0), host.address());
    try std.testing.expectEqual(@as(?u7, null), device_addr);
    try std.testing.expect(!config);
    try std.testing.expect(!to_report);
}
