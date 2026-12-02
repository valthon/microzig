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
    .interrupts = .{ .USB_LP_CAN1_RX0 = .{ .c = usb_ll.usb_handler } },
};

comptime {
    _ = microzig.export_startup();
}

const ep0_max_packet_size = 64;
const notification_max_packet_size = 64;
const bulk_max_packet_size = 64;

// ============== HID Descriptor ================
const DeviceDescriptor = [_]u8{
    0x12, // bLength
    0x01, // bDescriptorType (Device)
    0x00, 0x02, // bcdUSB 2.00
    0xEF, // bDeviceClass (misc class)
    0x02, // bDeviceSubClass (Common)
    0x01, // bDeviceProtocol (IAD)
    ep0_max_packet_size, // bMaxPacketSize0
    0x55, 0xF0, // idVendor FOSS
    0x00, 0x98, // idProduct (0x9800) CDC
    0x00, 0x01, // bcdDevice 1.00
    0x01, // iManufacturer
    0x02, // iProduct
    0x03, // iSerialNumber
    0x01, // bNumConfigurations
};

const lang_id: descriptor.String = .from_lang(.English);
const prod_id: descriptor.String = .from_str("STM32 CDC example");
const manu_id: descriptor.String = .from_str("MicroZig");
const serial_id: descriptor.String = .from_str("12345");

// USB Configuration Descriptor
const ConfigDescriptor = [_]u8{
    // Configuration Descriptor
    0x09, 0x02, // bLength, bDescriptorType
    0x4B, 0x00, // wTotalLength (75 bytes)
    0x02, // bNumInterfaces
    0x01, // bConfigurationValue
    0x00, // iConfiguration
    0xC0, // bmAttributes: self powered
    0x32, // MaxPower: 100 mA

    // Interface Association Descriptor (IAD)
    0x08, 0x0B, // bLength, bDescriptorType = IAD
    0x00, // bFirstInterface
    0x02, // bInterfaceCount
    0x02, // bFunctionClass: Communications
    0x02, // bFunctionSubClass: Abstract Control Model
    0x00, // bFunctionProtocol: none
    0x00, // iFunction

    // Interface Descriptor (Communication Interface)
    0x09, 0x04, // bLength, bDescriptorType
    0x00, // bInterfaceNumber
    0x00, // bAlternateSetting
    0x01, // bNumEndpoints
    0x02, // bInterfaceClass: Communications
    0x02, // bInterfaceSubClass: Abstract Control Model
    0x00, // bInterfaceProtocol: none
    0x00, // iInterface

    // CDC Header Functional Descriptor
    0x05, 0x24, 0x00, 0x10, 0x01, // bFunctionLength, bDescriptorType, bDescriptorSubType, CDC version

    // CDC ACM Functional Descriptor
    0x04, 0x24, 0x02, 0x06, // bmCapabilities

    // CDC Call Management Functional Descriptor
    0x05, 0x24, 0x01, 0x02, 0x02, // bmCapabilities, bDataInterface

    // CDC Union Functional Descriptor
    0x05, 0x24, 0x06, 0x00, 0x01, // bMasterInterface, bSlaveInterface0

    // Endpoint Descriptor (Interrupt IN)
    0x07, 0x05, // bLength, bDescriptorType
    0x81, // bEndpointAddress: IN, EP1
    0x03, // bmAttributes: Interrupt
    notification_max_packet_size, 0x00, // wMaxPacketSize
    0x01, // bInterval: 1

    // Interface Descriptor (Data Interface)
    0x09, 0x04, // bLength, bDescriptorType
    0x01, // bInterfaceNumber
    0x00, // bAlternateSetting
    0x02, // bNumEndpoints
    0x0A, // bInterfaceClass: CDC Data
    0x00, // bInterfaceSubClass
    0x00, // bInterfaceProtocol
    0x00, // iInterface

    // Endpoint Descriptor (Bulk IN)
    0x07, 0x05, // bLength, bDescriptorType
    0x82, // bEndpointAddress: IN, EP2
    0x02, // bmAttributes: Bulk
    bulk_max_packet_size, 0x00, // wMaxPacketSize
    0x00,

    // Endpoint Descriptor (Bulk OUT)
    0x07, 0x05, // bLength, bDescriptorType
    0x03, // bEndpointAddress: OUT, EP3
    0x02, // bmAttributes: Bulk
    bulk_max_packet_size, 0x00, // wMaxPacketSize
    0x00, // bInterval
};

const DeviceQualifierDescriptor = [_]u8{
    0x0A, // bLength = 10
    0x06, // bDescriptorType = DEVICE_QUALIFIER (6)
    0x00, 0x02, // bcdUSB = 0x0200 (USB 2.0)
    0x02, // bDeviceClass (idem ao Device Descriptor)
    0x00, // bDeviceSubClass
    0x00, // bDeviceProtocol
    ep0_max_packet_size, // bMaxPacketSize0
    0x01, // bNumConfigurations = 1
    0x00, // bReserved (sempre 0)
};

const dev_serial_state: [10]u8 = .{ 0xA1, 0x20, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };

// ============== HID Descriptor ================

//==========CDC Serial Types ============

const StopBits = enum(u8) {
    @"1" = 0,
    @"1.5" = 1,
    @"2" = 2,
    _,
};

const Parity = enum(u8) {
    None = 0,
    Odd = 1,
    Even = 2,
    Mark = 3,
    Space = 4,
    _,
};

const Encoding = struct {
    baudrate: u32,
    stopbits: StopBits,
    parity: Parity,
    data: u8,

    fn from_pkg(pkg: []const u8) !Encoding {
        if (pkg.len < 7) return error.InvalidEncoding;
        var enc: Encoding = undefined;
        const baudbyte_1: u32 = pkg[3];
        const baudbyte_2: u32 = pkg[2];
        const baudbyte_3: u32 = pkg[1];
        const baudbyte_4: u32 = pkg[0];
        const stp = pkg[4];
        const parity = pkg[5];
        const db = pkg[6];
        enc.baudrate = (baudbyte_1) | (baudbyte_2 << 8) | (baudbyte_3 << 16) | (baudbyte_4 << 24);
        enc.stopbits = @fromBackingInt(stp);
        enc.parity = @fromBackingInt(parity);
        enc.data = db;
        return enc;
    }
};

const SerialState = packed struct(u8) {
    DTR: u1,
    RTS: u1,
    _res: u6,
};
//==========CDC Serial Types ============

//=============== USB DATA =================
var USB_RX_BUFFER: [64]u8 = undefined;
var cdc_fifo: microzig.utilities.CircularBuffer(u8, 64) = .empty;
var device_addr: ?u7 = null;
var remain_pkg: ?[]const u8 = null;
var config: bool = false;
var reset_generation: u32 = 0;
var cdc_coding: bool = false;
var serial_config: Encoding = undefined;
var serial_state: SerialState = undefined;
var cdc_send: bool = false;
var line_pkg: [7]u8 = .{ 0x00, 0xC2, 0x01, 0x00, 0x00, 0x00, 0x08 };
//=============== USB DATA =================

//=============== USB FUNC =================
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
        0x02 => &ConfigDescriptor,
        0x03 => get_string(setup[2]),
        0x06 => &DeviceQualifierDescriptor,
        else => return,
    };

    const length = @min(buffer.len, descriptor_length);
    const max = endpoint0.tx_buffer_size;
    if (length < max) {
        epc.USB_send(buffer[0..length], .force_data1) catch unreachable;
    } else {
        epc.USB_send(buffer[0..max], .force_data1) catch unreachable;
        remain_pkg = buffer[max..];
    }
}

fn set_addr(receive_addr: u7, epc: EP_Control) void {
    device_addr = receive_addr;
    epc.ZLP(.force_data1) catch unreachable;
}

fn clear_control_transfer() void {
    device_addr = null;
    remain_pkg = null;
    cdc_coding = false;
}

fn ep0_setup(epc: EP_Control, _: ?*anyopaque) void {
    clear_control_transfer();
    const setup = epc.USB_read(.no_change) catch unreachable;
    if (setup.len != 8) {
        return;
    }

    switch (setup[1]) {
        //Generic USB requests
        0x06 => get_descriptor(setup, epc),
        0x05 => set_addr(@intCast(setup[2]), epc),
        0x09 => {
            epc.ZLP(.force_data1) catch unreachable;
            config = true;
        },

        //CDC request
        0x20 => {
            epc.set_status(.RX, .Valid, .force_data1) catch unreachable;
            cdc_coding = true;
        },
        0x21 => {
            epc.USB_send(&line_pkg, .force_data1) catch unreachable;
        },
        0x22 => {
            epc.ZLP(.force_data1) catch unreachable;
            serial_state = @bitCast(setup[2]);
        },
        else => {
            epc.ZLP(.force_data1) catch unreachable;
        },
    }
}

fn ep0_rx(epc: EP_Control, _: ?*anyopaque) void {
    const rev = epc.USB_read(.no_change) catch unreachable;
    if (cdc_coding) {
        const ep1 = usb_ll.EP_Control.EPC1;
        epc.ZLP(.force_data1) catch unreachable;
        ep1.USB_send(&dev_serial_state, .force_data0) catch unreachable;

        cdc_coding = false;
        std.mem.copyForwards(u8, &line_pkg, rev);
        serial_config = Encoding.from_pkg(rev) catch unreachable;

        return;
    }
    //epc.set_status(.RX, .Valid, .force_data0) catch unreachable;
}

fn ep0_tx(epc: EP_Control, _: ?*anyopaque) void {
    if (device_addr) |addr| {
        usb_ll.set_addr(addr);
        device_addr = null;
    } else if (remain_pkg) |pkg| {
        const length = pkg.len;
        const max = endpoint0.tx_buffer_size;
        if (length < max) {
            epc.USB_send(pkg, .no_change) catch unreachable;
            remain_pkg = null;
        } else {
            epc.USB_send(pkg[0..max], .no_change) catch unreachable;
            remain_pkg = pkg[max..];
        }
        return;
    }
    epc.set_status(.RX, .Valid, .no_change) catch unreachable;
}

fn ep1_tx(epc: EP_Control, _: ?*anyopaque) void {
    //This function is responsible for sending the status of our serial device (CTS and RTS)
    //This example does not use these features, so there is nothing to notify the host.

    epc.USB_send(&dev_serial_state, .no_change) catch unreachable;
}

fn ep2_tx(_: EP_Control, _: ?*anyopaque) void {
    cdc_send = false;
}

fn ep3_rx(epc: EP_Control, _: ?*anyopaque) void {
    const recv = epc.USB_read(.no_change) catch unreachable;
    const free_data = cdc_fifo.get_writable_len();
    const to_write = @min(recv.len, free_data);
    cdc_fifo.write_assume_capacity(recv[0..to_write]);
}

//=============== USB FUNC =================

//================= main example =================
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
    .rx_reset_state = .Nak,
    .tx_reset_state = .Nak,
    .rx_buffer_size = .{ .block_qtd = 0 }, //no RX buffer for IN endpoint
    .tx_buffer_size = notification_max_packet_size,
    .tx_max_packet_size = notification_max_packet_size,
    .tx_callback = ep1_tx,
};

//BULK IN
const endpoint2 = usb_ll.Endpoint{
    .ep_control = .EPC2,
    .endpoint = 2,
    .ep_type = .Bulk,
    .ep_kind = false,
    .rx_reset_state = .Nak,
    .tx_reset_state = .Nak,
    .rx_buffer_size = .{ .block_qtd = 0 }, //no RX buffer for IN endpoint
    .tx_buffer_size = bulk_max_packet_size,
    .tx_max_packet_size = bulk_max_packet_size,
    .tx_callback = ep2_tx,
};

//BULK OUT

const endpoint3 = usb_ll.Endpoint{
    .ep_control = .EPC3,
    .endpoint = 3,
    .ep_type = .Bulk,
    .ep_kind = false,
    .rx_reset_state = .Valid,
    .tx_reset_state = .Nak,
    .rx_buffer_size = .from_bytes(bulk_max_packet_size),
    .rx_max_packet_size = bulk_max_packet_size,
    .tx_buffer_size = 0, //no TX buffer for OUT endpoint
    .rx_callback = ep3_rx,
};

fn bus_reset(_: ?*anyopaque) void {
    clear_control_transfer();
    config = false;
    reset_generation +%= 1;
    cdc_send = false;
    cdc_fifo.reset();
    usb_ll.default_reset_handler();
}

const usb_conf = usb_ll.Config{
    .endpoints = &.{ endpoint0, endpoint1, endpoint2, endpoint3 },
    .RX_buffer = &USB_RX_BUFFER,
    .reset_callback = bus_reset,
};

const CDC_Read = struct {
    bytes: []const u8,
    generation: u32,
};

fn start_cdc_write(msg: CDC_Read) bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // A fresh configuration can already be active when the foreground resumes.
    if (!config or msg.generation != reset_generation) return false;
    cdc_send = true;
    EP_Control.EPC2.USB_send(msg.bytes, .no_change) catch unreachable;
    return true;
}

fn CDC_write(msg: CDC_Read) void {
    if (!start_cdc_write(msg)) return;
    while (true) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!cdc_send) return;
    }
}

fn CDC_read(buf: []u8, timeout: ?Duration) !CDC_Read {
    const deadline = microzig.drivers.time.Deadline.init_relative(time.get_time_since_boot(), timeout);
    const generation = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        break :blk reset_generation;
    };
    var index: usize = 0;
    while (index < buf.len) {
        const byte = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (!config) return error.NotConfigured;
            if (generation != reset_generation) return error.SessionReset;
            break :blk cdc_fifo.pop();
        };
        if (byte) |value| {
            buf[index] = value;
            index += 1;
        } else if (deadline.is_reached_by(time.get_time_since_boot())) {
            break;
        }
    }
    if (index == 0) {
        return error.Timeout;
    }

    return .{ .bytes = buf[0..index], .generation = generation };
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
    led.set_output_mode(.general_purpose_push_pull, .max_50MHz);
    cdc_fifo.reset();

    //NOTE: the stm32f103 does not have an internal 1.5k pull-up resistor for USB, you must add one externally
    usb_ll.usb_init(usb_conf, Duration.from_ms(25));
    var recv_byte: [64]u8 = undefined;
    while (true) {
        led.toggle();
        const recv = CDC_read(&recv_byte, Duration.from_ms(10)) catch continue;
        CDC_write(recv);
    }
}

test "CDC retires pending state on SETUP and reset" {
    const host = microzig.testing_usb;
    const usb_irq = microzig_options.interrupts.USB_LP_CAN1_RX0.c;
    const Interleave = struct {
        fn configure() void {
            host.load_ep0(&.{ 0, 9, 1, 0, 0, 0, 0, 0 });
            host.raise_ep0_setup();
            usb_irq();
        }

        fn reset_and_reconfigure() void {
            host.raise_reset();
            usb_irq();
            configure();
            cdc_fifo.write_assume_capacity("new");
        }
    };

    try host.start(usb_conf);
    defer host.stop();

    device_addr = 42;
    remain_pkg = "old descriptor data";
    cdc_coding = true;
    host.load_ep0(&.{});
    ep0_setup(.EPC0, null);

    try std.testing.expectEqual(@as(?u7, null), device_addr);
    try std.testing.expectEqual(@as(?[]const u8, null), remain_pkg);
    try std.testing.expect(!cdc_coding);

    // CDC bus reset clears the session and releases the writer.
    usb_ll.set_addr(12);
    device_addr = 42;
    remain_pkg = "old descriptor data";
    cdc_coding = true;
    config = true;
    cdc_send = true;
    try cdc_fifo.write("old");
    var recv_buf: [3]u8 = undefined;
    const old = try CDC_read(&recv_buf, null);
    try std.testing.expectEqualStrings("old", old.bytes);
    try cdc_fifo.write("old bytes");
    host.raise_reset();
    usb_irq();

    try std.testing.expectEqual(@as(u7, 0), host.address());
    try std.testing.expectEqual(@as(?u7, null), device_addr);
    try std.testing.expectEqual(@as(?[]const u8, null), remain_pkg);
    try std.testing.expect(!cdc_coding);
    try std.testing.expect(!config);
    try std.testing.expect(!cdc_send);
    try std.testing.expect(cdc_fifo.is_empty());

    Interleave.configure();
    try std.testing.expect(config);
    const pma_before = host.pma_words;
    try std.testing.expect(!start_cdc_write(old));
    try std.testing.expect(!cdc_send);
    try std.testing.expectEqual(pma_before, host.pma_words);

    try cdc_fifo.write("new");
    const fresh = try CDC_read(&recv_buf, null);
    try std.testing.expectEqualStrings("new", fresh.bytes);
    try std.testing.expect(start_cdc_write(fresh));
    try std.testing.expect(cdc_send);
    ep2_tx(.EPC2, null);

    // The first section captures the generation. The second dequeues the old byte.
    try cdc_fifo.write("x");
    host.interrupt_after_critical_sections(2, Interleave.reset_and_reconfigure);
    var partial: [4]u8 = undefined;
    try std.testing.expectError(error.SessionReset, CDC_read(&partial, .from_us(0)));
    try std.testing.expectEqual(@as(u8, 'x'), partial[0]);
    try std.testing.expect(!cdc_send);
    const after_partial = try CDC_read(&recv_buf, .from_us(0));
    try std.testing.expectEqualStrings("new", after_partial.bytes);

    // Between the final dequeue and the return, the original generation still owns the byte.
    try cdc_fifo.write("y");
    host.interrupt_after_critical_sections(2, Interleave.reset_and_reconfigure);
    var last_byte: [1]u8 = undefined;
    const interrupted = try CDC_read(&last_byte, .from_us(0));
    try std.testing.expectEqualStrings("y", interrupted.bytes);
    try std.testing.expect(config);
    const pma_after_reset = host.pma_words;
    try std.testing.expect(!start_cdc_write(interrupted));
    try std.testing.expect(!cdc_send);
    try std.testing.expectEqual(pma_after_reset, host.pma_words);
    const after_final = try CDC_read(&recv_buf, .from_us(0));
    try std.testing.expectEqualStrings("new", after_final.bytes);
}
