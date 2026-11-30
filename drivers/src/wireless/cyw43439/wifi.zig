const std = @import("std");
const NVRAM = @import("nvram.zig").NVRAM;
const Bus = @import("bus.zig");
const ioctl = @import("ioctl.zig");
const mem = std.mem;

const log = std.log.scoped(.cyw43_wifi);

const Self = @This();

bus: *Bus,
request_id: u16 = 0,
credit: u8 = 0,
tx_sequence: u8 = 0,
log_state: LogState = .{},

event_log: EventLog = .{},
join_state: JoinState = .none,
role: Role = .none,
ap_undo: ApUndo = .{},
response_wait: u32 = ioctl.response_wait,
// Null outside a station leave; otherwise records a disconnect seen during either wait.
station_leave_event: ?bool = null,
scan_data: Scan = .{},
err: ?anyerror = null,

const ioctl_request_bytes_len = 1024;
// Control/join polling can also receive full Ethernet frames. Reserve the
// maximum u11 packet length rounded to a word, plus the trailing SPI status.
const ioctl_response_bytes_len = 2048 + @sizeOf(u32);
// Keep restart progress bounded even when the receive queue stays busy.
const station_response_packet_limit = 32;

pub const InitOptions = struct {
    country: Country = .{},

    // List of available countries:
    // https://github.com/georgerobotics/cyw43-driver/blob/13004039ffe127519f33824bf7d240e1f23fbdcd/src/cyw43_country.h#L59
    pub const Country = struct {
        code: [2]u8 = "XX".*, // Worldwide
        revision: i32 = -1,
    };
};

/// Recover a constructed driver using the port's power sequence.
pub fn restart(
    self: *Self,
    opt: InitOptions,
    mac: *[6]u8,
    context: *anyopaque,
    power_cycle: *const fn (*anyopaque) anyerror!void,
) !void {
    self.abort_scan();
    // The chip can be associated while its link-up event is still queued.
    if (self.role == .station) {
        self.disassociate_station(station_response_packet_limit) catch |err| {
            log.warn("station leave before restart failed: {}", .{err});
        };
    }
    try power_cycle(context);
    const bus = self.bus;
    const state: ScanState = if (self.scan_data.state == .aborted) .aborted else .none;
    self.* = .{ .bus = bus, .scan_data = .{ .state = state } };
    bus.* = .{ .spi = bus.spi, .sleep_ms = bus.sleep_ms };
    mac.* = @splat(0);
    try bus.init();
    try self.load_firmware(opt);
    mac.* = try self.read_mac();
}

/// Initialize fresh storage with `bus` already assigned and initialized.
pub fn init(self: *Self, opt: InitOptions) !void {
    self.* = .{ .bus = self.bus };
    try self.load_firmware(opt);
}

fn load_firmware(self: *Self, opt: InitOptions) !void {
    const bus = self.bus;

    { // Init ALP (Active Low Power) clock
        _ = bus.write_int(u8, .backplane, Bus.backplane.chip_clock_csr, Bus.backplane.alp_avail_req);
        _ = bus.write_int(u8, .backplane, Bus.backplane.function2_watermark, 0x10);
        const watermark = bus.read_int(u8, .backplane, Bus.backplane.function2_watermark);
        if (watermark != 0x10) {
            log.warn("unexpected watermark {x}", .{watermark});
            return error.Cyw43Watermark;
        }
        // waiting for clock...
        while (bus.read_int(u8, .backplane, Bus.backplane.chip_clock_csr) & Bus.backplane.alp_avail == 0) {}
        // clear request for ALP
        bus.write_int(u8, .backplane, Bus.backplane.chip_clock_csr, 0);

        // const chip_id = bus.read_int(u16, .backplane, chip.pmu_base_address);
        // log.debug("chip ID: 0x{X}", .{chip_id});
    }

    { // Upload firmware
        self.core_disable(.wlan);
        self.core_reset(.socram);

        // this is 4343x specific stuff: Disable remap for SRAM_3
        bus.write_int(u32, .backplane, chip.socsram_base_address + 0x10, 3);
        bus.write_int(u32, .backplane, chip.socsram_base_address + 0x44, 0);

        const firmware = @embedFile("../cyw43/firmware/43439A0_7_95_88.bin");
        bus.backplane_write(chip.atcm_ram_base_address, firmware);
    }

    { // Load nvram
        const nvram_len = ((NVRAM.len + 3) >> 2) * 4; // Round up to 4 bytes.
        const addr_magic = chip.atcm_ram_base_address + chip.chip_ram_size - 4;
        const addr = addr_magic - nvram_len;
        bus.backplane_write(addr, NVRAM);

        const nvram_len_words: u32 = nvram_len >> 2;
        const nvram_len_magic = (~nvram_len_words << 16) | nvram_len_words;
        bus.write_int(u32, .backplane, addr_magic, nvram_len_magic);
    }

    // Starting up core...
    self.core_reset(.wlan);
    try self.core_is_up(.wlan);

    // Wait until HT clock is available; takes about 29ms
    while (bus.read_int(u8, .backplane, Bus.backplane.chip_clock_csr) & 0x80 == 0) {}

    { // Set up the interrupt mask and enable interrupts
        const sdio_int_host_mask: u32 = 0x24;
        const i_hmb_sw_mask: u32 = 0x000000f0;
        bus.write_int(
            u32,
            .backplane,
            chip.sdiod_core_base_address + sdio_int_host_mask,
            i_hmb_sw_mask,
        );
        bus.write_int(u16, .bus, Bus.reg.interrupt_enable, @bitCast(Bus.IRQ{ .f2_packet_available = true }));
    }

    // "Lower F2 Watermark to avoid DMA Hang in F2 when SD Clock is stopped."
    bus.write_int(u8, .backplane, Bus.backplane.function2_watermark, 0x20);

    // Waiting for F2 to be ready...
    while (true) {
        const status: BusStatus = @bitCast(bus.read_int(u32, .bus, Bus.reg.status));
        if (status.f2_rx_ready) break;
    }

    { // Clear pad pulls
        bus.write_int(u8, .backplane, Bus.backplane.pull_up, 0);
        _ = bus.read_int(u8, .backplane, Bus.backplane.pull_up);
    }

    { // start HT clock
        bus.write_int(u8, .backplane, Bus.backplane.chip_clock_csr, 0x10);
        while (bus.read_int(u8, .backplane, Bus.backplane.chip_clock_csr) & 0x80 == 0) {}
    }

    { // Load Country Locale Matrix (CLM)
        const data = @embedFile("../cyw43/firmware/43439A0_clm.bin");

        const CLM_LoadControl = extern struct {
            flag: u16 = 0,
            typ: u16 = 2,
            len: u32 = 0,
            crc: u32 = 0,
        };

        var nbytes: usize = 0;
        while (nbytes < data.len) {
            const head_len = @sizeOf(CLM_LoadControl);
            var clr: CLM_LoadControl = .{};
            var chunk: [ioctl_request_bytes_len - 64]u8 = undefined;
            const n = @min(chunk.len - head_len, data.len - nbytes);
            clr.flag = 1 << 12 | (if (nbytes > 0) @as(u16, 0) else 2) | (if (nbytes + n >= data.len) @as(u16, 4) else 0);
            clr.len = n;
            @memcpy(chunk[0..head_len], mem.asBytes(&clr));
            @memcpy(chunk[head_len..][0..n], data[nbytes..][0..n]);
            try self.set_var("clmload", chunk[0 .. head_len + n]);
            nbytes += n;
        }
    }

    { // Clear data unavail error
        const val = bus.read_int(u16, .bus, Bus.reg.interrupt);
        if (val & 1 > 0)
            bus.write_int(u16, .bus, Bus.reg.interrupt, val);
    }

    { // Set sleep KSO (keep SDIO on), cyw43_kso_set
        bus.write_int(u8, .backplane, Bus.backplane.sleep_csr, 1);
        bus.write_int(u8, .backplane, Bus.backplane.sleep_csr, 1);
        _ = bus.read_int(u8, .backplane, Bus.backplane.sleep_csr);
    }

    try self.configure(opt);
    self.log_init();
}

fn configure(self: *Self, opt: InitOptions) !void {
    { // cyw43_ll_wifi_on

        { // Set country
            const code = opt.country.code;
            var val = extern struct {
                abbrev: [4]u8,
                revision: i32,
                code: [4]u8,
            }{
                .abbrev = .{ code[0], code[1], 0, 0 },
                .revision = opt.country.revision,
                .code = .{ code[0], code[1], 0, 0 },
            };
            self.set_var("country", mem.asBytes(&val)) catch |err| switch (err) {
                error.Cyw43InvalidCommandStatus => {
                    log.warn(
                        "invalid country code: {s}, revision: {}",
                        .{ opt.country.code, opt.country.revision },
                    );
                    return error.Cyw43InvalidCountryCode;
                },
                else => return err,
            };
        }

        // Set antenna to chip antenna
        try self.set_cmd(.set_antdiv, &.{0});

        { // Set some WiFi config
            try self.set_var("bus:txglom", &.{0x00});
            // The unbracketed write returns -5 and leaves apsta at 0 on the Pico 2 W.
            try self.set_var_tolerant("apsta", &.{0x01}, 0xFFFFFFFB);
            try self.set_var("ampdu_ba_wsize", &.{0x08});
            try self.set_var("ampdu_mpdu", &.{0x04});
            // The Pico 2 W returns -5 for this write. Its read-back is unmeasured.
            try self.set_var_tolerant("ampdu_rx_factor", &.{0x00}, 0xFFFFFFFB);
            self.sleep_ms(150);
        }

        try self.enable_events(&.{
            .join,
            .assoc,
            .reassoc,
            .set_ssid,
            .link,
            .auth,
            .psk_sup,
            .disassoc_ind,
            .disassoc,
            .deauth_ind,
            .escan_result,
        });

        // Set the interface as "up"
        try self.set_cmd(.up, &.{});
    }

    { // Set power mode parameters cyw43_ll_wifi_pm
        try self.set_var("pm2_sleep_ret", &.{0xc8});
        try self.set_var("bcn_li_bcn", &.{1});
        try self.set_var("bcn_li_dtim", &.{1});
        try self.set_var("assoc_listen", &.{0x0a});
        try self.set_cmd(.set_gmode, &.{1}); // auto
        try self.set_cmd(.set_band, &.{0}); // any
        // try self.set_cmd(.set_pm, &.{2});// power mode
    }
}

fn enable_events(self: *Self, events: []const ioctl.EventType) !void {
    const mask = ioctl.EventType.mask(events);
    try self.set_var("bsscfg:event_msgs", &mask);
    self.sleep_ms(50);
}

fn core_disable(self: *Self, core: Core) void {
    const base = core.base_addr();
    // Dummy read?
    _ = self.bus.read_int(u8, .backplane, base + ai.resetctrl_offset);
    // Check it isn't already reset
    const r = self.bus.read_int(u8, .backplane, base + ai.resetctrl_offset);
    if (r & ai.resetctrl_bit_reset != 0) {
        return;
    }
    self.bus.write_int(u8, .backplane, base + ai.ioctrl_offset, 0);
    _ = self.bus.read_int(u8, .backplane, base + ai.ioctrl_offset);
    self.sleep_ms(1);
    self.bus.write_int(u8, .backplane, base + ai.resetctrl_offset, ai.resetctrl_bit_reset);
    _ = self.bus.read_int(u8, .backplane, base + ai.resetctrl_offset);
}

fn core_reset(self: *Self, core: Core) void {
    self.core_disable(core);
    const base = core.base_addr();
    self.bus.write_int(u8, .backplane, base + ai.ioctrl_offset, ai.ioctrl_bit_fgc | ai.ioctrl_bit_clock_en);
    _ = self.bus.read_int(u8, .backplane, base + ai.ioctrl_offset);
    self.bus.write_int(u8, .backplane, base + ai.resetctrl_offset, 0);
    self.sleep_ms(1);
    self.bus.write_int(u8, .backplane, base + ai.ioctrl_offset, ai.ioctrl_bit_clock_en);
    _ = self.bus.read_int(u8, .backplane, base + ai.ioctrl_offset);
    self.sleep_ms(1);
}

fn core_is_up(self: *Self, core: Core) !void {
    const base = core.base_addr();
    const io = self.bus.read_int(u8, .backplane, base + ai.ioctrl_offset);
    if (io & (ai.ioctrl_bit_fgc | ai.ioctrl_bit_clock_en) != ai.ioctrl_bit_clock_en) {
        log.warn("core_is_up fail due to bad ioctrl 0x{X}", .{io});
        return error.Cyw43CoreIsUp;
    }
    const r = self.bus.read_int(u8, .backplane, base + ai.resetctrl_offset);
    if (r & (ai.resetctrl_bit_reset) != 0) {
        log.warn("core_is_up fail due to bad resetctrl 0x{X}", .{r});
        return error.Cyw43CoreIsUp;
    }
}

fn log_init(self: *Self) void {
    const addr = chip.atcm_ram_base_address + chip.chip_ram_size - 4 - chip.socram_srmem_size;
    const shared_addr = self.bus.read_int(u32, .backplane, addr);
    var shared: SharedMemData = undefined;
    self.bus.backplane_read(shared_addr, std.mem.asBytes(&shared));
    self.log_state.addr = shared.console_addr + 8;
}

pub fn log_read(self: *Self) void {
    const chip_log = std.log.scoped(.cyw43_chip);

    var shared: SharedMemLog = undefined;
    self.bus.backplane_read(self.log_state.addr, std.mem.asBytes(&shared));
    if (shared.idx == self.log_state.idx) return;

    var buf: [1024]u8 align(4) = undefined;
    self.bus.backplane_read(shared.buf, &buf);
    if (shared.idx == 0 or buf[shared.idx - 1] != '\n') return;

    const tail = if (shared.idx < self.log_state.idx) buf.len else shared.idx;
    var iter = mem.splitAny(u8, buf[self.log_state.idx..tail], &.{ '\r', '\n' });
    while (iter.next()) |line| {
        if (line.len == 0) continue;
        chip_log.debug("{s}", .{line});
    }
    self.log_state.idx = if (tail == buf.len) 0 else tail;
}

pub fn set_var(self: *Self, name: []const u8, data: []const u8) !void {
    try self.request(.set_var, name, data);
    _ = try self.response_poll(.set_var, null, null, null);
}

fn set_var_tolerant(self: *Self, name: []const u8, data: []const u8, accepted_status: u32) !void {
    try self.request(.set_var, name, data);
    _ = try self.response_poll(.set_var, null, accepted_status, null);
}

pub fn set_cmd(self: *Self, cmd: ioctl.Cmd, data: []const u8) !void {
    try self.request(cmd, "", data);
    _ = try self.response_poll(cmd, null, null, null);
}

pub fn get_var(self: *Self, name: []const u8, data: []u8) !usize {
    try self.request(.get_var, name, data);
    return try self.response_poll(.get_var, data, null, null);
}

fn request(self: *Self, cmd: ioctl.Cmd, name: []const u8, data: []const u8) !void {
    self.request_id +%= 1;
    self.tx_sequence +%= 1;
    var words: [ioctl_request_bytes_len / 4]u32 = undefined;
    var writer: std.Io.Writer = .fixed(mem.sliceAsBytes(words[1..]));
    try ioctl.request(
        &writer,
        cmd,
        name,
        data,
        self.request_id,
        self.tx_sequence,
    );
    const bytes_len = writer.buffered().len;
    const words_len = ((bytes_len + 3) >> 2) + 1;
    self.bus.write(.wlan, 0, @intCast(bytes_len), words[0..words_len]);
}

fn response_poll(
    self: *Self,
    cmd: ioctl.Cmd,
    data: ?[]u8,
    accepted_status: ?u32,
    packet_limit: ?usize,
) !usize {
    var bytes: [ioctl_response_bytes_len]u8 align(4) = undefined;
    var delay: usize = 0;
    var packets_left = packet_limit;
    while (delay < self.response_wait and packets_left != 0) {
        var rsp, _ = try self.read(&bytes) orelse {
            self.sleep_ms(ioctl.response_poll_interval);
            delay += ioctl.response_poll_interval;
            continue;
        };
        if (packets_left) |*remaining| remaining.* -= 1;
        switch (rsp.sdp.channel()) {
            .control => {
                const cdc = rsp.cdc();
                if (cdc.id != self.request_id) continue;
                if (cdc.cmd != cmd) {
                    log.warn("expected command {} reply, received {}", .{ cmd, cdc.cmd });
                    return error.Cyw43UnexpectedCommand;
                }
                if (!cdc.status_ok() and accepted_status != cdc.status) {
                    log.warn("command {} failed with status {}", .{ cdc.cmd, cdc.status });
                    return error.Cyw43InvalidCommandStatus;
                }
                if (data) |d| {
                    const rsp_data = rsp.data();
                    const n = @min(rsp_data.len, d.len);
                    @memcpy(d[0..n], rsp_data[0..n]);
                    return n;
                }
                return 0;
            },
            .event => self.handle_event(&rsp),
            .data => {},
        }
    }
    log.warn("ioctl: missing response in response_poll", .{});
    return error.Cyw43NoResponse;
}

pub const JoinOptions = struct {
    security: Security = .wpa2_psk,
    wait_ms: u32 = 30 * 1000,

    pub const Security = enum {
        open,
        wpa_psk,
        wpa2_psk,
        wpa3_sae,
    };
};

/// Checks what `join` and `start_ap` encode into fixed buffers: an SSID of 1 to 32 bytes, and a
/// password of 8 to 63 characters for WPA and WPA2 (IEEE 802.11, Annex J.4; 64 would be a hex
/// PSK, which `set_wsec_pmk` is not told about) or of 8 to `ioctl.sae_pwd_max_len` bytes for
/// WPA3 SAE. Open networks take no password. `Security` is `JoinOptions.Security` or
/// `ApOptions.Security`.
fn check_credentials(
    comptime Security: type,
    ssid: []const u8,
    pwd: []const u8,
    security: Security,
) error{ InvalidSsid, InvalidPassphrase }!void {
    if (ssid.len == 0 or ssid.len > 32) return error.InvalidSsid;
    const min_pwd_len = 8;
    const max_pwd_len: usize = switch (security) {
        .open => return,
        .wpa_psk, .wpa2_psk => ioctl.pwd_max_len,
        .wpa3_sae => ioctl.sae_pwd_max_len,
    };
    if (pwd.len < min_pwd_len or pwd.len > max_pwd_len) return error.InvalidPassphrase;
}

pub fn join(self: *Self, ssid: []const u8, pwd: []const u8, opt: JoinOptions) !JoinPoller {
    try check_credentials(JoinOptions.Security, ssid, pwd, opt.security);
    try self.require_no_ap();
    if (self.role == .station) try self.disassociate_station(null);
    self.begin(.station);

    self.configure_join(pwd, opt) catch |err| {
        self.reset_join_state();
        return err;
    };

    var buf: [4 + 32]u8 = undefined;
    const data = ioctl.encode_ssid(&buf, ssid);
    self.start_role_events(if (opt.security == .open) .{ .psk_sup = .success } else .{});
    self.set_cmd(.set_ssid, data) catch |err| {
        // Only a rejection for set_ssid itself rules out the new association.
        if (err == error.Cyw43InvalidCommandStatus) self.reset_join_state();
        return err;
    };
    return .{ .parent = self };
}

fn configure_join(self: *Self, pwd: []const u8, opt: JoinOptions) !void {
    var buf: [64]u8 = @splat(0); // space for 10 addresses
    // Enable multicast
    {
        @memcpy(buf[0..4], &[_]u8{ 0x01, 0x00, 0x00, 0x00 }); // number of addresses
        @memcpy(buf[4..][0..6], &[_]u8{ 0x01, 0x00, 0x5E, 0x00, 0x00, 0xFB }); // address
        try self.set_var("mcast_list", &buf);
        self.sleep_ms(50);
    }

    try self.set_cmd(.set_wsec, &.{switch (opt.security) {
        .wpa_psk => 2,
        .wpa2_psk, .wpa3_sae => 6,
        .open => 0,
    }});
    switch (opt.security) {
        .open => {
            try self.set_var("bsscfg:sup_wpa", &.{ 0, 0, 0, 0, 0, 0, 0, 0 });
        },
        else => {
            try self.set_var("bsscfg:sup_wpa", &.{ 0, 0, 0, 0, 1, 0, 0, 0 });
            try self.set_var("bsscfg:sup_wpa2_eapver", &.{ 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff });
            try self.set_var("bsscfg:sup_wpa_tmo", &.{ 0, 0, 0, 0, 0xc4, 0x09, 0, 0 });
        },
    }
    self.sleep_ms(2);

    switch (opt.security) {
        .open => {},
        .wpa3_sae => {
            var sae_buf: [ioctl.sae_pwd_encoded_len]u8 = undefined;
            try self.set_var("sae_password", ioctl.encode_sae_pwd(&sae_buf, pwd));
        },
        else => {
            var pwd_buf: [ioctl.pwd_encoded_max_len]u8 = undefined;
            try self.set_cmd(.set_wsec_pmk, ioctl.encode_pwd(&pwd_buf, pwd));
        },
    }
    try self.set_cmd(.set_infra, &.{1});

    try self.set_cmd(.set_auth, &.{switch (opt.security) {
        .wpa3_sae => 3,
        else => 0,
    }});
    try self.set_var("mfp", &.{switch (opt.security) {
        .wpa_psk => 0,
        .wpa2_psk => 1,
        .wpa3_sae => 2,
        .open => 0,
    }});
    try self.set_cmd(.set_wpa_auth, switch (opt.security) {
        .wpa_psk => &.{ 0x04, 0, 0, 0 },
        .wpa2_psk => &.{ 0x80, 0, 0, 0 },
        .wpa3_sae => &.{ 0, 0, 0x04, 0 },
        .open => &.{ 0, 0, 0, 0 },
    });
}

pub fn connected(self: Self) bool {
    return self.join_state == .joined;
}

pub const JoinPoller = struct {
    parent: *Self,

    // Typical events flow:
    //
    // Join to open network events:
    //   [1.824251] type: .auth,     status: .success
    //   [1.859136] type: .assoc,    status: .success
    //   [1.876234] type: .link,     status: .success
    //   [1.893244] type: .join,     status: .success
    //   [1.910249] type: .set_ssid, status: .success
    //
    // Join to wpa2 network events:
    //   [4.039611] type: .auth,     status: .success
    //   [4.073556] type: .assoc,    status: .success
    //   [4.090268] type: .link,     status: .success
    //   [4.106842] type: .psk_sup,  status: .unsolicited
    //   [4.124026] type: .join,     status: .success
    //   [4.140596] type: .set_ssid, status: .success
    //
    // On disconnect:
    //   [10.410040] type: .deauth_ind, status: .success
    //   [11.456022] type: .auth,       status: .fail
    //   [20.875620] type: .link,       status: .success
    //
    // On reconnect:
    //   [39.896166] type: .auth,    status: .success
    //   [39.910309] type: .reassoc, status: .success
    //   [39.917245] type: .link,    status: .success
    //   [40.202375] type: .join,    status: .success
    //
    // Joining with wrong password:
    //   [3.759191] type: .auth,     status: .success
    //   [3.785954] type: .assoc,    status: .success
    //   [3.802674] type: .link,     status: .success
    //   [3.829335] type: .join,     status: .success
    //   [3.845951] type: .set_ssid, status: .success
    //   [6.276576] type: .psk_sup,  status: .partial
    //   [6.283378] error: error.Cyw43WpaHandshake
    //
    // Wrong network ssid
    // [1.555841] type: .set_ssid, status: .no_networks
    // [1.563185] error: error.Cyw43SetSsid
    //
    // Wrong security open/wpa_psk/wpa3_sae instead of wpa2_psk
    // [1.525449] type: .set_ssid, status: .fail
    // [1.532186] error: error.Cyw43SetSsid
    //
    pub fn poll(jp: *JoinPoller) !bool {
        try jp.check_role();
        try jp.check_failure();
        if (jp.parent.join_state == .joining) {
            try jp.parent.poll();
            try jp.check_failure();
        }
        return jp.parent.join_state == .joining;
    }

    pub fn wait(jp: *JoinPoller, wait_ms: u32) !void {
        try jp.check_role();
        try jp.check_failure();
        var delay: u32 = 0;
        while (delay < wait_ms and try jp.poll()) {
            jp.parent.sleep_ms(ioctl.response_poll_interval);
            delay +|= ioctl.response_poll_interval;
        }
        if (jp.parent.join_state == .joined) return;
        return error.Cyw43JoinTimeout;
    }

    fn check_failure(jp: *const JoinPoller) !void {
        // The event log can recover during a wait after recording the join's failure.
        if (jp.parent.err) |err| return err;
        if (jp.parent.join_state == .disjoined) try jp.parent.event_log.err();
    }

    fn check_role(jp: *const JoinPoller) error{Cyw43JoinSuperseded}!void {
        switch (jp.parent.role) {
            .none, .station => {},
            .access_point, .ap_teardown => return error.Cyw43JoinSuperseded,
        }
    }
};

pub const ApOptions = struct {
    security: Security = .wpa2_psk,
    channel: u8 = 5,

    pub const Security = enum {
        open,
        wpa_psk,
        wpa2_psk,
        wpa3_sae,
    };
};

pub fn start_ap(
    self: *Self,
    ssid: []const u8,
    pwd: []const u8,
    opt: ApOptions,
) !void {
    try check_credentials(ApOptions.Security, ssid, pwd, opt.security);
    if (opt.channel < 1 or opt.channel > 14) {
        log.warn("Channel must be between 1 and 14. Channel was {}.", .{opt.channel});
        return error.InvalidChannel;
    }

    try self.require_no_ap();
    if (self.role == .station) try self.disassociate_station(null);
    self.response_wait = ioctl.ap_start_response_wait;
    defer self.response_wait = ioctl.response_wait;
    self.begin(.access_point);

    self.configure_ap(ssid, pwd, opt) catch |start_err| {
        self.teardown_ap() catch |undo_err| {
            log.warn("start_ap failed ({}), AP rollback pending ({})", .{ start_err, undo_err });
            return error.Cyw43ApTeardownPending;
        };
        return start_err;
    };
}

fn configure_ap(self: *Self, ssid: []const u8, pwd: []const u8, opt: ApOptions) !void {
    // Fits the encoded SSID, the WPA2 passphrase and the encoded SAE password.
    var buf: [@max(64 + @sizeOf(u32) * 2, ioctl.sae_pwd_encoded_len)]u8 = undefined;
    try self.set_cmd(.set_auth, &.{0});
    self.sleep_ms(10);

    self.ap_undo.ap = true;
    try self.set_cmd(.set_ap, &.{1});
    self.sleep_ms(10);

    try self.set_var("bsscfg:ssid", ioctl.encode_ap_ssid(&buf, ssid));
    self.sleep_ms(10);

    try self.set_cmd(.set_channel, std.mem.asBytes(&@as(u32, opt.channel)));
    self.sleep_ms(10);

    const wsec: u32 = switch (opt.security) {
        .open => 0,
        else => 4,
    };
    try self.set_var("bsscfg:wsec", std.mem.asBytes(&[_]u32{ 0, wsec }));
    self.sleep_ms(10);

    try self.set_var("mfp", &.{switch (opt.security) {
        .open, .wpa_psk, .wpa2_psk => 0, // none
        .wpa3_sae => 2, // required
    }});
    self.sleep_ms(10);

    const wpa_auth: [8]u8 = [4]u8{ 0, 0, 0, 0 } ++ switch (opt.security) {
        .wpa_psk => [4]u8{ 0x04, 0, 0, 0 },
        .wpa2_psk => [4]u8{ 0x80, 0, 0, 0 },
        .wpa3_sae => [4]u8{ 0, 0, 0x04, 0 },
        .open => [4]u8{ 0, 0, 0, 0 },
    };
    try self.set_var("bsscfg:wpa_auth", &wpa_auth);
    self.sleep_ms(10);

    if (opt.security != .open) {
        self.sleep_ms(100);
    }
    switch (opt.security) {
        .open => {},
        .wpa_psk, .wpa2_psk => try self.set_cmd(.set_wsec_pmk, ioctl.encode_pwd(buf[0..ioctl.pwd_encoded_max_len], pwd)),
        .wpa3_sae => try self.set_var("sae_password", ioctl.encode_sae_pwd(buf[0..ioctl.sae_pwd_encoded_len], pwd)),
    }
    self.sleep_ms(10);
    try self.set_var("2g_mrate", std.mem.asBytes(&@as(u32, 11_000_000 / 500_000)));
    self.sleep_ms(10);

    self.start_role_events(.{ .auth = .success, .psk_sup = .success, .set_ssid = .success });
    self.ap_undo.bss = true;
    try self.set_var("bss", std.mem.asBytes(&[_]u32{ 0, 1 }));
    self.sleep_ms(10);
}

pub fn stop_ap(self: *Self) !void {
    switch (self.role) {
        .none, .station => return,
        .access_point, .ap_teardown => {},
    }
    self.abort_scan();
    self.response_wait = ioctl.ap_start_response_wait;
    defer self.response_wait = ioctl.response_wait;
    try self.teardown_ap();
}

fn teardown_ap(self: *Self) !void {
    self.role = .ap_teardown;
    self.err = null;
    self.join_state = .none;
    self.event_log = .{};
    if (self.ap_undo.bss) {
        try self.set_var("bss", mem.asBytes(&[_]u32{ 0, 0 }));
        self.ap_undo.bss = false;
        self.sleep_ms(10);
    }
    if (self.ap_undo.ap) {
        try self.set_cmd(.set_ap, &.{0});
        self.ap_undo.ap = false;
        self.sleep_ms(10);
    }
    self.reset_join_state();
}

fn require_no_ap(self: *const Self) error{ Cyw43ApActive, Cyw43ApTeardownPending }!void {
    switch (self.role) {
        .none, .station => {},
        .access_point => return error.Cyw43ApActive,
        .ap_teardown => return error.Cyw43ApTeardownPending,
    }
}

fn disassociate_station(self: *Self, packet_limit: ?usize) !void {
    self.abort_scan();
    const poll_budget = ioctl.ap_start_response_wait / ioctl.response_poll_interval;
    // Reconcile queued events before writing. If traffic prevents a drain, use
    // the full settle budget because a queued disconnect could still be stale.
    const drained = for (0..poll_budget) |_| {
        const more = self.poll_pending(true) catch |err| {
            log.warn("station leave queue read failed: {}", .{err});
            continue;
        };
        if (!more) break true;
    } else false;

    self.response_wait = ioctl.ap_start_response_wait;
    defer self.response_wait = ioctl.response_wait;
    try self.request(.disassoc, "", &.{});
    if (drained) self.station_leave_event = false;
    defer self.station_leave_event = null;
    _ = try self.response_poll(.disassoc, null, null, packet_limit);
    for (0..poll_budget + 1) |i| {
        if (self.station_leave_event == true) return;
        if (i != 0) self.sleep_ms(ioctl.response_poll_interval);
        _ = self.poll_pending(true) catch |err| {
            log.warn("station disconnect event read failed: {}", .{err});
            continue;
        };
    }
}

/// Enter the role in `.joining` so reads can re-arm the interrupt while waiting for replies.
fn begin(self: *Self, role: Role) void {
    self.abort_scan();
    self.join_state = .joining;
    self.role = role;
}

/// Begin counting events at the request that starts the association or BSS.
fn start_role_events(self: *Self, marks: EventLog) void {
    self.err = null;
    self.event_log = marks;
    self.join_state = .joining;
}

fn reset_join_state(self: *Self) void {
    self.err = null;
    self.event_log = .{};
    self.join_state = .none;
    self.role = .none;
}

pub fn poll(self: *Self) !void {
    _ = try self.poll_pending(false);
}

fn poll_pending(self: *Self, quiet: bool) !bool {
    var bytes: [ioctl_response_bytes_len]u8 align(4) = undefined;
    var rsp, const more = try self.read(&bytes) orelse return false;
    switch (rsp.sdp.channel()) {
        .event => self.handle_event(&rsp),
        else => if (!quiet) self.log_response(&rsp),
    }
    return more;
}

fn handle_event(self: *Self, rsp: *ioctl.Response) void {
    const evt = (rsp.event() orelse return).msg;
    const event_log = &self.event_log;
    const state = EventLog.EventState.from;
    const debug_log = false;
    if (debug_log)
        log.debug(
            "handle event type: {}, status: {} ",
            .{ evt.event_type, evt.status },
        );
    switch (evt.event_type) {
        .escan_result => return self.scan_data.handle_event(rsp, evt),
        .none => return,
        else => {},
    }
    // Join events count only while a join or access point is in progress; late events after
    // stop_ap or a failed start must not rebuild a state nobody asked for.
    if (self.role == .none or self.role == .ap_teardown) return;
    if (self.station_leave_event != null and evt.status == .success) {
        switch (evt.event_type) {
            .disassoc, .disassoc_ind => self.station_leave_event = true,
            .link => if (evt.flags & 1 == 0) {
                self.station_leave_event = true;
            },
            else => {},
        }
    }
    switch (evt.event_type) {
        .link => {
            event_log.link = state(evt.status == .success and evt.flags & 1 > 0);
        },
        // start_ap marks auth, psk_sup and set_ssid done itself, so an access point ignores
        // these events and follows only the link.
        .psk_sup => if (self.role == .station) {
            event_log.psk_sup =
                state(evt.status == .success or evt.status == .unsolicited);
        },
        .assoc, .reassoc => {
            event_log.assoc = state(evt.status == .success);
        },
        .disassoc_ind, .disassoc => {
            event_log.assoc = .fail;
        },
        .auth => if (self.role == .station) {
            switch (evt.status) {
                .success => event_log.auth = .success,
                .timeout, .no_ack, .unsolicited => return,
                else => event_log.auth = .fail,
            }
        },
        .deauth_ind => {
            // An access point gets one for every station that leaves; only a
            // station's own deauthentication ends its association.
            if (self.role == .station) event_log.auth = .fail;
        },
        .set_ssid => if (self.role == .station) {
            event_log.set_ssid = state(evt.status == .success);
        },
        .join => {
            event_log.join = state(evt.status == .success);
        },
        else => {
            log.warn(
                "unhandled event type: {}, status: {} ",
                .{ evt.event_type, evt.status },
            );
            return;
        },
    }
    // A join stays in progress until an essential event decides it; an event such as assoc
    // arriving before any essential one must not make it look idle.
    const new_state = switch (event_log.join_state()) {
        .none => .joining,
        else => |s| s,
    };
    if (debug_log and new_state != self.join_state) {
        log.debug("state changed old: {}, new: {}", .{ self.join_state, new_state });
        log.debug("event log: {}", .{self.event_log});
    }
    // A failed station join is reported through err; an access point whose link drops just
    // reports the link down until the chip raises it again.
    if (self.role == .station and self.err == null and self.join_state == .joining and new_state == .disjoined) {
        event_log.err() catch |err| {
            self.err = err;
        };
    }
    self.join_state = new_state;
}

const ScanParams = extern struct {
    version: u32 = 1,
    action: u16 = 1,
    sync_id: u16,

    // ssid to scan for, 0 - all
    ssid_len: u32 = 0,
    ssid: [32]u8 = @splat(0),

    bssid: [6]u8 = @splat(0xff),
    bss_type: u8 = 2, // 2 - bss type any
    scan_type: u8 = 0, // 0=active, 1=passive

    nprobes: u32 = 0xff_ff_ff_ff,
    active_time: u32 = 0xff_ff_ff_ff,
    passive_time: u32 = 0xff_ff_ff_ff,
    home_time: u32 = 0xff_ff_ff_ff,

    channel_num: u32 = 0,
    channel_list: [1]u16 = @splat(0),
};

/// Start a scan and return its poller.
pub fn scan(self: *Self) !ScanPoller {
    self.scan_data.id +%= 1;
    self.scan_data.reset_results(.running);
    errdefer self.scan_data.reset_results(.fail);
    const params: ScanParams = .{ .sync_id = self.scan_data.id };
    try self.set_var("escan", mem.asBytes(&params));
    return .{ .parent = self };
}

fn abort_scan(self: *Self) void {
    if (self.scan_data.state == .running) self.scan_data.state = .aborted;
}

/// Take the next result. Its SSID slice borrows storage from the driver.
pub fn take_scan_result(self: *Self) ?ScanResult {
    return self.scan_data.take_result();
}

/// Reads the driver's current scan, even when a later call started it.
pub const ScanPoller = struct {
    parent: *Self,

    /// Returns true while the scan is running or has results to drain.
    /// Call result() after each true return to consume the next result.
    pub fn poll(sp: *ScanPoller) !bool {
        const active = &sp.parent.scan_data;
        if (active.count != 0) return true;
        if (active.overflowed) {
            active.overflowed = false;
            return error.Cyw43ScanResultsOverflow;
        }
        if (active.state == .running) try sp.parent.poll();
        // One read can enqueue a result or finish the scan.
        return active.state == .running;
    }

    pub fn result(sp: *ScanPoller) ?ScanResult {
        const active = &sp.parent.scan_data;
        results: while (active.take_result()) |res| {
            for (active.seen[0..active.seen_count]) |mac| {
                if (mem.eql(u8, &mac, &res.ap_mac)) continue :results;
            }
            active.seen[active.seen_next] = res.ap_mac;
            active.seen_next +%= 1;
            active.seen_count = @min(active.seen_count + 1, active.seen.len);
            return res;
        }
        return null;
    }

    pub fn state(sp: ScanPoller) ScanState {
        return sp.parent.scan_data.state;
    }
};

const Scan = struct {
    const Entry = struct {
        ssid_buf: [32]u8 = @splat(0),
        ssid_len: u8 = 0,
        ap_mac: [6]u8 = @splat(0),
        security: ioctl.Security = .{},
        channel: u16 = 0,
    };

    id: u16 = 0,
    state: ScanState = .none,
    // Buffer a burst consumed by an ioctl wait. On overflow keep the queued
    // results and let the poller report that additional results were lost.
    entries: [4]Entry = @splat(.{}),
    head: u2 = 0,
    count: u3 = 0,
    overflowed: bool = false,

    // Recent BSSIDs already delivered through a poller.
    seen: [8][6]u8 = @splat(@splat(0)),
    seen_next: u3 = 0,
    seen_count: u4 = 0,

    fn reset_results(self: *Scan, state: ScanState) void {
        self.state = state;
        self.head = 0;
        self.count = 0;
        self.overflowed = false;
        self.seen_next = 0;
        self.seen_count = 0;
    }

    fn handle_event(self: *Scan, rsp: *ioctl.Response, evt: ioctl.EventMessage) void {
        if (self.state != .running) return;
        const next_state: ScanState = switch (evt.status) {
            .partial => .running,
            .success => .success,
            .abort, .newscan, .newassoc, .ccxfastrm, .cs_abort => .aborted,
            .fail, .timeout, .no_networks, .no_ack, .unsolicited, .attempt, .hquiet, .suppress, .nochans => .fail,
            _ => .fail, // Unnamed firmware status.
        };
        if (rsp.escan_sync_id(evt.datalen)) |sync_id| {
            if (self.id != sync_id) return;
        } else if (next_state == .running) {
            return;
        }

        self.state = next_state;
        if (evt.status != .partial) return;

        const res, const security = rsp.event_scan_result(evt.datalen) catch |err| {
            log.warn("failed to parse scan result {}", .{err});
            return;
        };
        if (res.ssid_len == 0 or res.ssid_len > res.ssid.len) return;
        if (self.count == self.entries.len) {
            self.overflowed = true;
            return;
        }
        const tail = self.head +% @as(u2, @intCast(self.count));
        self.entries[tail] = .{
            .ssid_buf = res.ssid,
            .ssid_len = res.ssid_len,
            .ap_mac = res.bssid,
            .security = security,
            .channel = res.channel,
        };
        self.count += 1;
    }

    fn take_result(self: *Scan) ?ScanResult {
        if (self.count == 0) return null;
        const entry = &self.entries[self.head];
        self.head +%= 1;
        self.count -= 1;
        return .{
            .ssid = entry.ssid_buf[0..entry.ssid_len],
            .ssid_buf = entry.ssid_buf,
            .ap_mac = entry.ap_mac,
            .security = entry.security,
            .channel = entry.channel,
        };
    }
};

// show unexpected command response
fn log_response(self: Self, rsp: *ioctl.Response) void {
    switch (rsp.sdp.channel()) {
        .event => {
            const evt = (rsp.event() orelse return).msg;
            if (evt.event_type == .none and evt.status == .success)
                return;
            log.debug(
                "unhandled event type: {}, status: {} ",
                .{ evt.event_type, evt.status },
            );
        },
        .control => {
            log.warn("unexpected command response:", .{});
            log.warn("  bus: {}", .{rsp.sdp});
            log.warn("  cdc: {}", .{rsp.cdc()});
            log.warn("  data: {x}", .{rsp.data()});
        },
        .data => {
            if (self.join_state == .joining) return;
            if (@import("builtin").is_test) IoctlFake.unexpected_data_warnings += 1;
            log.warn("unexpected data:", .{});
            log.warn("  bus: {}", .{rsp.sdp});
            log.warn("  bdc: {}", .{rsp.bdc()});
            log.warn("  data: {x}", .{rsp.data()});
        },
    }
}

fn sleep_ms(self: Self, delay: u32) void {
    self.bus.sleep_ms(delay);
}

/// buffer.len should be 1540 bytes. Last 4 bytes are for the status which is
/// written after each read. 22 bytes at the start is bus header, 18 bytes header
/// + 4 bytes padding. After that is layer 2, ethernet, packet; 14 bytes of
/// ethernet header and 1500 bytes of layer 3 mtu.
///
///   22 bytes bus header (18 + padding)
///   14 bytes ethernet header
/// 1500 bytes layer 3 mtu
///    4 bytes status
/// 1540 bytes total
///
/// Layer 2 header+payload position is passed to the caller. First return
/// argument is start of that data in the buffer second is length.
pub fn recv_zc(self: *Self, buffer: []u8) !struct { usize, usize, bool } {
    while (true) {
        var rsp, const rx_ready = try self.read(buffer) orelse return .{ 0, 0, false };
        switch (rsp.sdp.channel()) {
            .data => {
                if (self.role == .ap_teardown) continue;
                const head, const len = rsp.data_pos();
                if (len == 0) continue;
                return .{ head, len, rx_ready };
            },
            .event => self.handle_event(&rsp),
            else => self.log_response(&rsp),
        }
    }
}

/// Buffer has to have 22 bytes headroom for ioctl command (4 bytes) and bus
/// header (18 bytes). After that layer 2 should be prepared, 14 bytes ethernet
/// header and up to 1500 bytes layer 3 mtu.
///
///    22 bytes headroom for ioctl command and bus header
///    14 bytes ethernet header
///  1500 bytes layer 3 mtu
///  1536 bytes total
///
/// Buffer has to be 4 bytes aligned and it will be extended in as_words to the
/// word boundary!
pub fn send_zc(self: *Self, buffer: []u8) anyerror!void {
    const eth_frame_len = buffer.len - 22;
    // add bus header
    self.tx_sequence +%= 1;
    const tx_header: ioctl.TxHeader = .init(@intCast(eth_frame_len), self.tx_sequence);
    var writer: std.Io.Writer = .fixed(buffer[4..][0..18]);
    try writer.writeStruct(tx_header, .little);

    // bus write
    const bytes_len = 18 + eth_frame_len;
    const words_len = ((bytes_len + 3) >> 2) + 1; // round and add 1 for bus command

    self.bus.write(.wlan, 0, @intCast(bytes_len), as_words(buffer, words_len));
}

pub fn has_credit(self: *Self) bool {
    return self.tx_sequence != self.credit and (self.credit -% self.tx_sequence) & 0x80 == 0;
}

// Use the cyw43 driver's gSPI status retry budget for consecutive frame discards.
// https://github.com/georgerobotics/cyw43-driver/blob/dd7568229f3bf7a37737b9e1ef250c26efe75b23/src/cyw43_ll.c#L991-L1010
const f2_discard_limit = 1000;

// Read packet from the WiFi chip. Returns bus response and indication if there
// is more data packets available. Returns null if there are no packets ready.
fn read(self: *Self, buffer: []u8) !?struct { ioctl.Response, bool } {
    var status = self.read_bus_status();
    var discards: usize = 0;
    defer {
        if ((status.f2_interrupt or discards != 0) and !status.f2_packet_available and self.join_state != .none) {
            self.bus.spi.irq_cleared();
        }
    }
    while (status.f2_packet_available and status.packet_length == 0) : (discards += 1) {
        if (discards == f2_discard_limit) {
            // Re-arm the host IRQ so the pending frame can wake the next poll.
            self.bus.spi.irq_cleared();
            return error.Cyw43F2RecoveryExhausted;
        }
        self.bus.write_int(u8, .backplane, Bus.backplane.frame_control, 1);
        status = self.read_bus_status();
    }
    if (!status.f2_packet_available) return null;
    const words_len: usize = ((status.packet_length + 3) >> 2) + 1; // includes the status word
    if (words_len > buffer.len / @sizeOf(u32)) return error.Cyw43ReceiveBufferTooSmall;
    const words = as_words(buffer, words_len);
    self.bus.read(.wlan, 0, status.packet_length, words);
    const packet = mem.sliceAsBytes(words)[0..status.packet_length];
    status = @bitCast(words[words.len - 1]);
    const rsp = try ioctl.response(packet);
    self.credit = rsp.sdp.credit;
    return .{ rsp, status.f2_packet_available };
}

fn as_words(bytes: []u8, len: usize) []u32 {
    var words: []u32 = undefined;
    words.ptr = @ptrCast(@alignCast(@constCast(bytes.ptr)));
    words.len = len;
    return words;
}

fn read_bus_status(self: *Self) BusStatus {
    return @bitCast(self.bus.read_int(u32, .bus, Bus.reg.status));
}

pub fn gpio_enable(self: *Self, pin: u2) void {
    self.bus.write_int(u32, .backplane, chip.gpio.enable, @as(u32, 1) << pin);
}

pub fn gpio_toggle(self: *Self, pin: u2) void {
    var reg = self.bus.read_int(u32, .backplane, chip.gpio.output);
    reg = reg ^ @as(u32, 1) << pin;
    self.bus.write_int(u32, .backplane, chip.gpio.output, reg);
}

pub fn gpio_put(self: *Self, pin: u2, value: u1) void {
    var reg = self.bus.read_int(u32, .backplane, chip.gpio.output);
    reg = (reg & ~(@as(u32, 1) << pin)) | (@as(u32, value) << pin);
    self.bus.write_int(u32, .backplane, chip.gpio.output, reg);
}

// to set gpio pin by sending command
pub fn gpio_out(self: *Self, pin: u2, on: bool) !void {
    var data: [8]u8 = @splat(0);
    data[0] = @as(u8, 1) << pin;
    data[4] = if (on) 1 else 0;
    try self.set_var("gpioout", &data);
}

fn show_clm_ver(self: *Self) !void {
    var data: [128]u8 = @splat(0);
    const n = try self.get_var("clmver", &data);
    var iter = mem.splitScalar(u8, data[0..n], 0x0a);
    log.debug("clmver:", .{});
    while (iter.next()) |line| {
        if (line.len == 0 or line[0] == 0x00) continue;
        log.debug("  {s}", .{line});
    }
}

pub fn read_mac(self: *Self) ![6]u8 {
    var mac: [6]u8 = @splat(0);
    const n = try self.get_var("cur_etheraddr", &mac);
    if (n != mac.len) {
        log.warn("read_mac unexpected read bytes: {}", .{n});
        return error.ReadMacFailed;
    }
    return mac;
}

// ref: datasheet 'Table 5. gSPI Status Field Details'
const BusStatus = packed struct {
    data_not_available: bool, //  The requested read data is not available.
    underflow: bool, //           FIFO underflow occurred due to current (F2, F3) read command.
    overflow: bool, //            FIFO overflow occurred due to current (F1, F2, F3) write command.
    f2_interrupt: bool, //        F2 channel interrupt.
    _reserved1: u1,
    f2_rx_ready: bool, //         F2 FIFO is ready to receive data (FIFO empty).
    _reserved2: u2,
    f2_packet_available: bool, // Packet is available/ready in F2 TX FIFO.
    packet_length: u11, //        Length of packet available in F2 FIFO,
    _reserved3: u12,
};

pub const ScanResult = struct {
    ssid: []const u8 = &.{},
    ap_mac: [6]u8 = @splat(0),
    security: ioctl.Security = .{},
    channel: u16 = 0,
    ssid_buf: [32]u8 = @splat(0),
};

pub const ScanState = enum {
    none,
    running,
    success,
    fail,
    aborted,
};

// Log of the join events
const EventLog = packed struct {
    pub const EventState = enum(u2) {
        none = 0b00,
        success = 0b01,
        fail = 0b10,

        fn from(ok: bool) EventState {
            return if (ok) .success else .fail;
        }
    };

    // essential join events
    auth: EventState = .none,
    link: EventState = .none,
    psk_sup: EventState = .none,
    set_ssid: EventState = .none,
    // other join events
    assoc: EventState = .none,
    join: EventState = .none,

    pub fn err(e: EventLog) !void {
        if (e.auth == .fail) return error.Cyw43Authentication;
        if (e.link == .fail) return error.Cyw43LinkDown;
        if (e.psk_sup == .fail) return error.Cyw43WpaHandshake;
        if (e.set_ssid == .fail) return error.Cyw43SetSsid;
    }

    pub fn join_state(e: EventLog) JoinState {
        var i: u12 = @bitCast(e);
        i &= 0b00_00_11_11_11_11; // filter essential join events
        const fail_mask = 0b10_10_10_10;
        const succ_mask = 0b01_01_01_01;
        if (i == 0) return .none;
        if (i & fail_mask > 0) return .disjoined; // any failed
        if (i & succ_mask == succ_mask) return .joined; // all success
        return .joining;
    }
};

pub const Role = enum {
    /// No station join or access point is in progress.
    none,
    station,
    access_point,
    ap_teardown,
};

const ApUndo = packed struct {
    ap: bool = false,
    bss: bool = false,
};

pub const JoinState = enum {
    none,
    joining,
    joined,
    disjoined,
};

const testing = std.testing;

test "events to join_state" {
    var e: EventLog = .{};
    try testing.expectEqual(.none, e.join_state());
    e.auth = .success;
    try testing.expectEqual(.joining, e.join_state());
    e.link = .success;
    e.psk_sup = .success;
    try testing.expectEqual(.joining, e.join_state());
    try testing.expectEqual(0b00_01_01_01, @as(u12, @bitCast(e)));
    e.set_ssid = .success;
    try testing.expectEqual(.joined, e.join_state());
    e.auth = .fail;
    try testing.expectEqual(.disjoined, e.join_state());
    e.auth = .none;
    try testing.expectEqual(.joining, e.join_state());
    e.auth = .success;
    try testing.expectEqual(.joined, e.join_state());
}

// CYW43439 chip values
const chip = struct {
    const wrapper_register_offset: u32 = 0x100000;

    const arm_core_base_address: u32 = 0x18003000 + wrapper_register_offset;
    const socsram_base_address: u32 = 0x18004000;
    const bluetooth_base_address: u32 = 0x19000000;
    const socsram_wrapper_base_address: u32 = 0x18004000 + wrapper_register_offset;
    const sdiod_core_base_address: u32 = 0x18002000;
    const pmu_base_address: u32 = 0x18000000;
    const chip_ram_size: u32 = 512 * 1024;
    const atcm_ram_base_address: u32 = 0;
    const socram_srmem_size: u32 = 64 * 1024;
    const chanspec_band_mask: u32 = 0xc000;
    const chanspec_band_2g: u32 = 0x0000;
    const chanspec_band_5g: u32 = 0xc000;
    const chanspec_band_shift: u32 = 14;
    const chanspec_bw_10: u32 = 0x0800;
    const chanspec_bw_20: u32 = 0x1000;
    const chanspec_bw_40: u32 = 0x1800;
    const chanspec_bw_mask: u32 = 0x3800;
    const chanspec_bw_shift: u32 = 11;
    const chanspec_ctl_sb_lower: u32 = 0x0000;
    const chanspec_ctl_sb_upper: u32 = 0x0100;
    const chanspec_ctl_sb_none: u32 = 0x0000;
    const chanspec_ctl_sb_mask: u32 = 0x0700;

    const gpio = struct {
        pub const output = (pmu_base_address + 0x64);
        pub const enable = (pmu_base_address + 0x68);
    };
};

// Broadcom AMBA (Advanced Microcontroller Bus Architecture) Interconnect
const ai = struct {
    const ioctrl_offset: u32 = 0x408;
    const ioctrl_bit_fgc: u8 = 0x0002;
    const ioctrl_bit_clock_en: u8 = 0x0001;
    const ioctrl_bit_cpuhalt: u8 = 0x0020;

    const resetctrl_offset: u32 = 0x800;
    const resetctrl_bit_reset: u8 = 1;

    const resetstatus_offset: u32 = 0x804;
};

const Core = enum(u2) {
    wlan = 0,
    socram = 1,
    sdiod = 2,

    fn base_addr(self: Core) u32 {
        return switch (self) {
            .wlan => chip.arm_core_base_address,
            .socram => chip.socsram_wrapper_base_address,
            .sdiod => chip.sdiod_core_base_address,
        };
    }
};

const LogState = struct {
    addr: u32 = 0,
    idx: usize = 0,
};

const SharedMemData = extern struct {
    flags: u32,
    trap_addr: u32,
    assert_exp_addr: u32,
    assert_file_addr: u32,
    assert_line: u32,
    console_addr: u32,
    msgtrace_addr: u32,
    fwid: u32,
};

const SharedMemLog = extern struct {
    buf: u32,
    buf_size: u32,
    idx: u32,
    out_idx: u32,
};

fn event_response(packet: []u8, event_type: ioctl.EventType, flags: u16) !ioctl.Response {
    // Same layout as ioctl's "padded WiFi event is decoded" test.
    const head = 22;
    @memset(packet, 0);
    std.mem.writeInt(u16, packet[0..2], @intCast(packet.len), .little);
    std.mem.writeInt(u16, packet[2..4], ~@as(u16, @intCast(packet.len)), .little);
    packet[5] = 1; // event channel
    packet[7] = 14;
    packet[14] = 0x20;
    packet[17] = 1; // BDC padding in words
    std.mem.writeInt(u16, packet[head + 12 ..][0..2], 0x886c, .big);
    @memcpy(packet[head + 19 ..][0..3], &[_]u8{ 0, 0x10, 0x18 });
    std.mem.writeInt(u16, packet[head + 26 ..][0..2], flags, .big);
    std.mem.writeInt(u32, packet[head + 28 ..][0..4], @backingInt(event_type), .big);
    return ioctl.Response.init(packet);
}

test "deauth_ind ends a station association but not an access point" {
    var bus: Bus = undefined;
    var packet: [22 + 256]u8 = undefined;
    const joined: EventLog = .{ .auth = .success, .link = .success, .psk_sup = .success, .set_ssid = .success };

    var station: Self = .{ .bus = &bus, .event_log = joined, .join_state = .joined, .role = .station };
    var rsp = try event_response(&packet, .deauth_ind, 0);
    station.handle_event(&rsp);
    try testing.expectEqual(.fail, station.event_log.auth);
    try testing.expectEqual(.disjoined, station.join_state);

    var ap: Self = .{ .bus = &bus, .event_log = joined, .join_state = .joined, .role = .access_point };
    rsp = try event_response(&packet, .deauth_ind, 0);
    ap.handle_event(&rsp);
    try testing.expectEqual(.success, ap.event_log.auth);
    try testing.expectEqual(.joined, ap.join_state);
}

test "an access point link drop sets no error and recovers" {
    var bus: Bus = undefined;
    var packet: [22 + 256]u8 = undefined;
    var ap: Self = .{ .bus = &bus };
    ap.begin(.access_point);
    ap.event_log.set_ssid = .success;
    ap.event_log.psk_sup = .success;
    ap.event_log.auth = .success;
    var rsp = try event_response(&packet, .link, 0);
    ap.handle_event(&rsp);
    try testing.expectEqual(.disjoined, ap.join_state);
    try testing.expectEqual(null, ap.err);
    rsp = try event_response(&packet, .link, 1);
    ap.handle_event(&rsp);
    try testing.expectEqual(.joined, ap.join_state);
    try testing.expectEqual(null, ap.err);
}

test "an access point follows only its link, not station join events" {
    var bus: Bus = undefined;
    var packet: [22 + 256]u8 = undefined;
    var ap: Self = .{ .bus = &bus };
    ap.begin(.access_point);
    ap.event_log.set_ssid = .success;
    ap.event_log.psk_sup = .success;
    ap.event_log.auth = .success;
    var rsp = try event_response(&packet, .link, 1);
    ap.handle_event(&rsp);
    try testing.expectEqual(.joined, ap.join_state);
    for ([_]ioctl.EventType{ .auth, .psk_sup, .set_ssid }) |event_type| {
        _ = try event_response(&packet, event_type, 0);
        std.mem.writeInt(u32, packet[22 + 32 ..][0..4], @backingInt(ioctl.EventStatus.fail), .big);
        rsp = try ioctl.Response.init(&packet);
        ap.handle_event(&rsp);
        try testing.expectEqual(.joined, ap.join_state);
        try testing.expectEqual(null, ap.err);
    }
}

test "join events during pending AP teardown are ignored" {
    var fixture: LifecycleFixture = undefined;
    fixture.init(&.{
        .{ .request = ap_ssid, .reply = rejected },
        .{ .request = ap_off, .reply = .timeout },
    });
    const wifi = &fixture.wifi;
    try testing.expectError(error.Cyw43ApTeardownPending, wifi.start_ap("ap", "", .{ .security = .open }));
    try testing.expectEqual(.ap_teardown, wifi.role);
    var packet: [22 + 256]u8 = undefined;
    var rsp = try event_response(&packet, .link, 1);
    wifi.handle_event(&rsp);
    rsp = try event_response(&packet, .deauth_ind, 0);
    wifi.handle_event(&rsp);
    try testing.expectEqual(.none, wifi.join_state);
    try testing.expectEqual(EventLog{}, wifi.event_log);
    try testing.expectEqual(null, wifi.err);
}

test "a finished AP teardown leaves no join state behind" {
    var fixture: LifecycleFixture = undefined;
    fixture.init(&.{});
    try fixture.start_open_ap();
    fixture.fake.queue_event(.{ .kind = .link, .flags = 1 });
    try fixture.wifi.poll();
    try testing.expectEqual(.joined, fixture.wifi.join_state);

    try fixture.wifi.stop_ap();
    fixture.fake.queue_event(.{ .kind = .link, .flags = 1 });
    try fixture.wifi.poll();
    try fixture.expect_idle();
}

test "a driver with no join or access point ignores join events but takes scan results" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    _ = try f.wifi.scan();
    for ([_]ioctl.EventType{ .link, .auth, .psk_sup, .set_ssid, .assoc, .join, .deauth_ind }) |event_type|
        try f.poll_events(&.{.{ .kind = event_type, .flags = 1 }});
    try testing.expectEqual(.none, f.wifi.join_state);
    try testing.expectEqual(EventLog{}, f.wifi.event_log);
    try f.poll_events(&.{scan_done});
    try testing.expectEqual(.success, f.wifi.scan_data.state);
}

test "a station join survives scan and association events before any essential event" {
    var bus: Bus = undefined;
    var packet: [22 + 256]u8 = undefined;
    for ([_]ioctl.EventType{ .escan_result, .assoc, .join }) |first| {
        var wifi: Self = .{ .bus = &bus };
        wifi.begin(.station);
        var rsp = try event_response(&packet, first, 0);
        wifi.handle_event(&rsp);
        try testing.expectEqual(.joining, wifi.join_state);
        for ([_]ioctl.EventType{ .auth, .psk_sup, .set_ssid }) |event_type| {
            rsp = try event_response(&packet, event_type, 0);
            wifi.handle_event(&rsp);
        }
        rsp = try event_response(&packet, .link, 1);
        wifi.handle_event(&rsp);
        try testing.expectEqual(.joined, wifi.join_state);
        try testing.expectEqual(null, wifi.err);
    }
}

test "join and start_ap reject credentials their buffers cannot hold" {
    const long: [ioctl.sae_pwd_max_len + 1]u8 = @splat('p');
    try check_credentials(JoinOptions.Security, long[0..32], "", .open);
    try testing.expectError(error.InvalidSsid, check_credentials(JoinOptions.Security, "", "", .open));
    try testing.expectError(error.InvalidSsid, check_credentials(JoinOptions.Security, long[0..33], "", .open));
    try check_credentials(JoinOptions.Security, "net", &long, .open); // an open network ignores the password
    for ([_]JoinOptions.Security{ .wpa_psk, .wpa2_psk }) |security| {
        try testing.expectError(error.InvalidPassphrase, check_credentials(JoinOptions.Security, "net", long[0..7], security));
        try check_credentials(JoinOptions.Security, "net", long[0..8], security);
        try check_credentials(JoinOptions.Security, "net", long[0..ioctl.pwd_max_len], security);
        try testing.expectError(error.InvalidPassphrase, check_credentials(JoinOptions.Security, "net", long[0 .. ioctl.pwd_max_len + 1], security));
    }
    try testing.expectError(error.InvalidPassphrase, check_credentials(JoinOptions.Security, "net", long[0..7], .wpa3_sae));
    try check_credentials(JoinOptions.Security, "net", long[0..ioctl.sae_pwd_max_len], .wpa3_sae);
    try testing.expectError(error.InvalidPassphrase, check_credentials(JoinOptions.Security, "net", &long, .wpa3_sae));
    // An access point takes the same limits.
    const ap_sae: ApOptions.Security = .wpa3_sae;
    try check_credentials(ApOptions.Security, "net", long[0..ioctl.sae_pwd_max_len], ap_sae);
    try testing.expectError(error.InvalidPassphrase, check_credentials(ApOptions.Security, "net", &long, ap_sae));
    const ap_wpa2: ApOptions.Security = .wpa2_psk;
    try check_credentials(ApOptions.Security, "net", long[0..ioctl.pwd_max_len], ap_wpa2);
    try testing.expectError(error.InvalidPassphrase, check_credentials(ApOptions.Security, "net", long[0 .. ioctl.pwd_max_len + 1], ap_wpa2));

    // join and start_ap check before they touch the bus or the join state.
    var bus: Bus = undefined;
    var wifi: Self = .{ .bus = &bus };
    try testing.expectError(error.InvalidPassphrase, wifi.join("net", &long, .{ .security = .wpa3_sae }));
    try testing.expectError(error.InvalidPassphrase, wifi.join("net", long[0 .. ioctl.pwd_max_len + 1], .{ .security = .wpa2_psk }));
    try testing.expectError(error.InvalidSsid, wifi.join(long[0..33], "password", .{}));
    try testing.expectError(error.InvalidPassphrase, wifi.start_ap("net", &long, .{ .security = .wpa3_sae }));
    try testing.expectError(error.InvalidSsid, wifi.start_ap(long[0..33], "password", .{}));
    try testing.expectEqual(.none, wifi.join_state);
    try testing.expectEqual(.none, wifi.role);
}

test "receive capacity rejects oversized packets and polls full Ethernet frames" {
    const Mock = struct {
        packet_reads: usize = 0,
        fn read(ptr: *anyopaque, words: []u32) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (words.len == 2) {
                words[0] = @as(u32, 1) << 8 | @as(u32, 1500) << 9;
                words[1] = 0;
                return;
            }
            self.packet_reads += 1;
            @memset(words, 0);
            const bytes = mem.sliceAsBytes(words);
            std.mem.writeInt(u16, bytes[0..2], 1500, .little);
            std.mem.writeInt(u16, bytes[2..4], ~@as(u16, 1500), .little);
            bytes[5] = 2; // data channel
            bytes[7] = 12; // SDPCM header length
        }
        fn write(_: *anyopaque, _: []u32) void {
            unreachable;
        }
        fn irq(_: *anyopaque) void {}
        fn sleep(_: u32) void {}
    };
    var mock: Mock = .{};
    var bus: Bus = .{
        .spi = .{ .ptr = &mock, .vtable = &.{ .read = Mock.read, .write = Mock.write, .irq_cleared = Mock.irq } },
        .sleep_ms = Mock.sleep,
    };
    var wifi: Self = .{ .bus = &bus, .join_state = .joining };
    var small: [1024]u8 align(4) = undefined;
    try testing.expectError(error.Cyw43ReceiveBufferTooSmall, wifi.read(&small));
    try testing.expectEqual(@as(usize, 0), mock.packet_reads);
    try wifi.poll();
    try testing.expectEqual(@as(usize, 1), mock.packet_reads);
}

const IoctlFake = struct {
    const Request = struct {
        cmd: ioctl.Cmd,
        id: u16 = 0,
        name: []const u8 = "",
        data: []const u8 = "",

        fn matches(expected: Request, actual: Request) bool {
            return expected.cmd == actual.cmd and mem.eql(u8, expected.name, actual.name) and
                mem.startsWith(u8, actual.data, expected.data);
        }
    };

    const Event = struct {
        kind: ioctl.EventType,
        flags: u16 = 0,
        status: ioctl.EventStatus = .success,
        reason: u32 = 0,
        scan_id: ?u16 = null,
        escan_payload: EscanPayload = .complete,
        ssid: []const u8 = "",
        ssid_len: ?u8 = null,
    };

    const EscanPayload = enum {
        complete,
        missing,
        short_declared_header,
        short_received_header,
        truncated_tail,
    };

    const Reply = union(enum) {
        status: u32,
        timeout,
        malformed,
        wrong_cmd,
    };

    const Step = struct {
        request: Request,
        reply: Reply = .{ .status = 0 },
        events: []const Event = &.{},
        events_after_reply_ms: ?u32 = null,
        data_frame: bool = false,
    };

    const event_packet_len = 22 + 256;

    const Packet = struct {
        bytes: [event_packet_len]u8 = @splat(0),
        len: u11,
        repeats: usize = 1,
        ready_at_ms: u32 = 0,
        ends_association: bool = false,
    };

    const StateAtRequest = struct {
        role: Role,
        undo: ApUndo,
        join_state: JoinState,
        event_log: EventLog,
        err: ?anyerror,
        scan_state: ScanState,
        elapsed_ms: u32,
        packet_reads: usize,
    };

    wifi: ?*const Self = null,
    state_at_request: [64]StateAtRequest = undefined,
    steps: []const Step = &.{},
    packets: [8]Packet = undefined,
    pending: usize = 0,
    packet_reads: usize = 0,
    frame_discards: usize = 0,
    irq_pending: bool = false,
    irq_rearms: usize = 0,
    requests: [64]Request = undefined,
    request_bytes: [64][256]u8 = undefined,
    request_count: usize = 0,
    last_scan_id: u16 = 0,
    associated: bool = false,

    // Bus.sleep_ms carries no context. Host tests run serially.
    var slept: u32 = 0;
    var unexpected_data_warnings: usize = 0;

    fn bus(self: *IoctlFake) Bus {
        slept = 0;
        return .{
            .spi = .{
                .ptr = self,
                .vtable = &.{ .read = IoctlFake.read, .write = IoctlFake.write, .irq_cleared = irq_cleared },
            },
            .sleep_ms = sleep,
        };
    }

    fn read(ptr: *anyopaque, words: []u32) void {
        const self: *IoctlFake = @ptrCast(@alignCast(ptr));
        const function = (words[0] >> 28) & 3;
        @memset(words, 0);
        switch (function) {
            0 => words[0] = self.packet_status(),
            1 => {}, // A zero watermark makes init fail before the clock polls.
            2 => {
                const packet = self.packets[0];
                if (packet.ends_association) self.associated = false;
                @memcpy(mem.sliceAsBytes(words)[0..packet.len], packet.bytes[0..packet.len]);
                self.remove_packet();
                self.packet_reads += 1;
                words[words.len - 1] = self.packet_status();
            },
            else => unreachable,
        }
    }

    fn packet_status(self: *const IoctlFake) u32 {
        if (self.pending == 0) return if (self.irq_pending) @as(u32, 1) << 3 else 0;
        if (slept < self.packets[0].ready_at_ms) return 0;
        return @as(u32, 1) << 8 | @as(u32, self.packets[0].len) << 9;
    }

    fn write(ptr: *anyopaque, words: []u32) void {
        const self: *IoctlFake = @ptrCast(@alignCast(ptr));
        const command = words[0];
        words[0] = 0;
        const addr: u17 = @truncate(command >> 11);
        if ((command >> 28) & 3 == 1 and addr == Bus.backplane.frame_control) {
            std.debug.assert(command & 0x7ff == 1 and words[1] == 1);
            std.debug.assert(self.pending > 0 and self.packets[0].len == 0);
            self.remove_packet();
            self.frame_discards += 1;
            return;
        }
        if ((command >> 28) & 3 != 2) return;

        const len: u11 = @truncate(command);
        const bytes = self.request_bytes[self.request_count][0..len];
        @memcpy(bytes, mem.sliceAsBytes(words[1..])[0..len]);
        const cmd: ioctl.Cmd = @fromBackingInt(@intCast(mem.readInt(u32, bytes[12..16], .little)));
        const id = mem.readInt(u16, bytes[22..24], .little);
        const payload = bytes[28..];
        const name = if (cmd == .set_var or cmd == .get_var) mem.sliceTo(payload, 0) else "";
        const data = if (name.len == 0) payload else payload[name.len + 1 ..];
        const sent: Request = .{ .cmd = cmd, .id = id, .name = name, .data = data };
        self.requests[self.request_count] = sent;
        if (self.wifi) |wifi| self.state_at_request[self.request_count] = .{
            .role = wifi.role,
            .undo = wifi.ap_undo,
            .join_state = wifi.join_state,
            .event_log = wifi.event_log,
            .err = wifi.err,
            .scan_state = wifi.scan_data.state,
            .elapsed_ms = slept,
            .packet_reads = self.packet_reads,
        };
        self.request_count += 1;
        if (cmd == .set_var and mem.eql(u8, name, "escan"))
            self.last_scan_id = mem.readInt(u16, data[6..8], .little);

        var step: Step = .{ .request = sent };
        if (self.steps.len != 0 and self.steps[0].request.matches(sent)) {
            step = self.steps[0];
            self.steps = self.steps[1..];
        } else if (cmd == .disassoc) {
            step.events = &.{disassociated};
        } else if (cmd == .set_var and mem.eql(u8, name, "mfp") and self.associated) {
            step.reply = .{ .status = 0xFFFFFFFB };
        }
        if (step.events_after_reply_ms == null)
            for (step.events) |evt| self.queue_event(evt);
        if (step.data_frame) self.queue_data();
        switch (step.reply) {
            .status => |status| self.queue_reply(cmd, id, status),
            .timeout => {},
            .malformed => {
                const packet = self.queue(28, 0);
                packet[0] = 0;
            },
            .wrong_cmd => self.queue_reply(.down, id, 0),
        }
        if (step.events_after_reply_ms) |delay| {
            for (step.events) |evt| {
                self.queue_event(evt);
                self.packets[self.pending - 1].ready_at_ms = slept + delay;
            }
        }
    }

    fn queue(self: *IoctlFake, len: u11, channel: u8) []u8 {
        const packet = &self.packets[self.pending];
        packet.* = .{ .len = len };
        self.pending += 1;
        mem.writeInt(u16, packet.bytes[0..2], len, .little);
        mem.writeInt(u16, packet.bytes[2..4], ~@as(u16, len), .little);
        packet.bytes[5] = channel;
        packet.bytes[7] = 12;
        return packet.bytes[0..len];
    }

    fn queue_reply(self: *IoctlFake, cmd: ioctl.Cmd, id: u16, status: u32) void {
        const bytes = self.queue(28, 0);
        mem.writeInt(u32, bytes[12..16], @backingInt(cmd), .little);
        mem.writeInt(u16, bytes[22..24], id, .little);
        mem.writeInt(u32, bytes[24..28], status, .little);
    }

    fn queue_event(self: *IoctlFake, event: Event) void {
        const bytes = self.queue(event_packet_len, 1);
        self.packets[self.pending - 1].ends_association = event.status == .success and switch (event.kind) {
            .disassoc, .disassoc_ind => true,
            .link => event.flags & 1 == 0,
            else => false,
        };
        _ = event_response(bytes, event.kind, event.flags) catch unreachable;
        const message_offset = 22 + 24; // SDPCM and BDC, Ethernet and vendor headers.
        const message = bytes[message_offset..][0..@sizeOf(ioctl.EventMessage)];
        mem.writeInt(u32, message[@offsetOf(ioctl.EventMessage, "status")..][0..4], @backingInt(event.status), .big);
        mem.writeInt(u32, message[@offsetOf(ioctl.EventMessage, "reason")..][0..4], event.reason, .big);
        if (event.kind == .escan_result) {
            const header_len = @sizeOf(@FieldType(ioctl.EventScanResult, "hdr"));
            const payload_len: u32 = if (event.status == .partial) @sizeOf(ioctl.EventScanResult) else header_len;
            const declared_len: u32 = switch (event.escan_payload) {
                .complete, .short_received_header => payload_len,
                .missing => 0,
                .short_declared_header => header_len - 1,
                .truncated_tail => payload_len + 1,
            };
            const received_len: u32 = switch (event.escan_payload) {
                .complete, .short_declared_header, .truncated_tail => payload_len,
                .missing => 0,
                .short_received_header => header_len - 1,
            };
            const len: u11 = @intCast(message_offset + message.len + received_len);
            self.packets[self.pending - 1].len = len;
            mem.writeInt(u16, bytes[0..2], len, .little);
            mem.writeInt(u16, bytes[2..4], ~@as(u16, len), .little);
            mem.writeInt(u32, message[@offsetOf(ioctl.EventMessage, "datalen")..][0..4], declared_len, .big);
            const payload = bytes[message_offset + message.len ..][0..payload_len];
            mem.writeInt(u32, payload[0..4], payload_len, .little);
            mem.writeInt(u32, payload[4..8], 109, .little);
            mem.writeInt(u16, payload[8..10], event.scan_id orelse self.last_scan_id, .little);
            if (event.status == .partial) {
                mem.writeInt(u16, payload[10..12], 1, .little);
                mem.writeInt(u32, payload[12..16], 109, .little);
                mem.writeInt(u32, payload[16..20], payload_len - header_len, .little);
                const ssid_offset = @offsetOf(ioctl.EventScanResult, "ssid");
                payload[@offsetOf(ioctl.EventScanResult, "ssid_len")] = event.ssid_len orelse @intCast(event.ssid.len);
                @memcpy(payload[ssid_offset..][0..event.ssid.len], event.ssid);
                const bssid_bytes = event.ssid[0..@min(6, event.ssid.len)];
                @memcpy(payload[@offsetOf(ioctl.EventScanResult, "bssid")..][0..bssid_bytes.len], bssid_bytes);
                mem.writeInt(u16, payload[@offsetOf(ioctl.EventScanResult, "channel")..][0..2], 6, .little);
                mem.writeInt(u16, payload[@offsetOf(ioctl.EventScanResult, "ie_offset")..][0..2], @intCast(payload_len - header_len), .little);
            }
        }
    }

    fn queue_data(self: *IoctlFake) void {
        const packet = self.queue(32, 2);
        packet[12] = 0x20;
    }

    fn queue_unusable_packets(self: *IoctlFake, count: usize) void {
        self.packets[self.pending] = .{ .len = 0, .repeats = count };
        self.pending += 1;
    }

    fn remove_packet(self: *IoctlFake) void {
        self.packets[0].repeats -= 1;
        if (self.packets[0].repeats != 0) return;
        self.pending -= 1;
        for (0..self.pending) |i| self.packets[i] = self.packets[i + 1];
    }

    fn irq_cleared(ptr: *anyopaque) void {
        const self: *IoctlFake = @ptrCast(@alignCast(ptr));
        if (self.pending == 0) self.irq_pending = false;
        self.irq_rearms += 1;
    }

    fn sleep(delay: u32) void {
        slept += delay;
    }

    fn expect_requests(self: *const IoctlFake, start: usize, expected: []const Request) !void {
        try testing.expectEqual(expected.len, self.request_count - start);
        for (expected, self.requests[start..self.request_count]) |want, got| {
            try testing.expectEqual(want.cmd, got.cmd);
            try testing.expectEqualStrings(want.name, got.name);
            const name_len = if (want.name.len == 0) 0 else want.name.len + 1;
            const data_len = if (want.data.len == 0) 0 else @max(4, want.data.len);
            const padded_len = mem.alignForward(usize, name_len + data_len, 4);
            try testing.expectEqual(padded_len - name_len, got.data.len);
            try testing.expectEqualSlices(u8, want.data, got.data[0..want.data.len]);
            for (got.data[want.data.len..]) |byte| try testing.expectEqual(0, byte);
        }
    }
};

test "only init's apsta and ampdu_rx_factor tolerate 0xFFFFFFFB" {
    const commands: []const IoctlFake.Request = &.{
        .{ .cmd = .set_var, .name = "country" },
        .{ .cmd = .set_antdiv },
        .{ .cmd = .set_var, .name = "bus:txglom" },
        .{ .cmd = .set_var, .name = "apsta" },
        .{ .cmd = .set_var, .name = "ampdu_ba_wsize" },
        .{ .cmd = .set_var, .name = "ampdu_mpdu" },
        .{ .cmd = .set_var, .name = "ampdu_rx_factor" },
        .{ .cmd = .set_var, .name = "bsscfg:event_msgs" },
        .{ .cmd = .up },
        .{ .cmd = .set_var, .name = "pm2_sleep_ret" },
        .{ .cmd = .set_var, .name = "bcn_li_bcn" },
        .{ .cmd = .set_var, .name = "bcn_li_dtim" },
        .{ .cmd = .set_var, .name = "assoc_listen" },
        .{ .cmd = .set_gmode },
        .{ .cmd = .set_band },
    };
    for (commands, 0..) |sent, i| {
        var fake: IoctlFake = .{ .steps = &.{.{ .request = sent, .reply = .{ .status = 0xFFFFFFFB } }} };
        var bus = fake.bus();
        var wifi: Self = .{ .bus = &bus };

        if (i == 3 or i == 6) {
            try wifi.configure(.{});
            try testing.expectEqual(commands.len, fake.request_count);
        } else {
            const expected = if (i == 0) error.Cyw43InvalidCountryCode else error.Cyw43InvalidCommandStatus;
            try testing.expectError(expected, wifi.configure(.{}));
            try testing.expectEqual(i + 1, fake.request_count);
        }
        try testing.expectEqual(0, fake.steps.len);
        for (commands[0..fake.request_count], fake.requests[0..fake.request_count]) |want, got|
            try testing.expect(want.matches(got));
    }
}

test "a 0xFFFFFFFB reply fails a raw set_var" {
    var fake: IoctlFake = .{ .steps = &.{.{
        .request = .{ .cmd = .set_var, .name = "apsta" },
        .reply = .{ .status = 0xFFFFFFFB },
    }} };
    var bus = fake.bus();
    var wifi: Self = .{ .bus = &bus };
    try testing.expectError(error.Cyw43InvalidCommandStatus, wifi.set_var("apsta", &.{1}));
}

test "a wrong command reply does not report an invalid country" {
    var fake: IoctlFake = .{ .steps = &.{.{
        .request = .{ .cmd = .set_var, .name = "country" },
        .reply = .wrong_cmd,
    }} };
    var bus = fake.bus();
    var wifi: Self = .{ .bus = &bus };
    try testing.expectError(error.Cyw43UnexpectedCommand, wifi.configure(.{}));
    try testing.expectEqual(1, fake.request_count);
}

test "init's tolerant set_var accepts only 0 and 0xFFFFFFFB" {
    const sent: IoctlFake.Request = .{ .cmd = .set_var, .name = "apsta" };
    var fake: IoctlFake = .{ .steps = &.{
        .{ .request = sent },
        .{ .request = sent, .reply = .{ .status = 0xFFFFFFFB } },
        .{ .request = sent, .reply = .{ .status = 0xFFFFFFFF } },
    } };
    var bus = fake.bus();
    var wifi: Self = .{ .bus = &bus };
    try wifi.set_var_tolerant("apsta", &.{1}, 0xFFFFFFFB);
    try wifi.set_var_tolerant("apsta", &.{1}, 0xFFFFFFFB);
    try testing.expectError(error.Cyw43InvalidCommandStatus, wifi.set_var_tolerant("apsta", &.{1}, 0xFFFFFFFB));
}

const ap_auth: IoctlFake.Request = .{ .cmd = .set_auth, .data = &.{0} };
const ap_on: IoctlFake.Request = .{ .cmd = .set_ap, .data = &.{1} };
const ap_off: IoctlFake.Request = .{ .cmd = .set_ap, .data = &.{0} };
const ap_ssid: IoctlFake.Request = .{ .cmd = .set_var, .name = "bsscfg:ssid" };
const bss_on: IoctlFake.Request = .{ .cmd = .set_var, .name = "bss", .data = &.{ 0, 0, 0, 0, 1, 0, 0, 0 } };
const bss_off: IoctlFake.Request = .{ .cmd = .set_var, .name = "bss", .data = &.{ 0, 0, 0, 0, 0, 0, 0, 0 } };
const leave_station: IoctlFake.Request = .{ .cmd = .disassoc };
const disassociated: IoctlFake.Event = .{ .kind = .disassoc };
const station_infra: IoctlFake.Request = .{ .cmd = .set_infra };
const station_ssid: IoctlFake.Request = .{ .cmd = .set_ssid };
const rejected: IoctlFake.Reply = .{ .status = 0xFFFFFFFF };
const link_up: IoctlFake.Event = .{ .kind = .link, .flags = 1 };
const link_down: IoctlFake.Event = .{ .kind = .link };
const deauth: IoctlFake.Event = .{ .kind = .deauth_ind };
const escan: IoctlFake.Request = .{ .cmd = .set_var, .name = "escan" };
const scan_done: IoctlFake.Event = .{ .kind = .escan_result };
const wpa_events = [_]IoctlFake.Event{ link_up, .{ .kind = .auth }, .{ .kind = .psk_sup }, .{ .kind = .set_ssid } };
const open_events = [_]IoctlFake.Event{ link_up, .{ .kind = .auth }, .{ .kind = .set_ssid } };

const LifecycleFixture = struct {
    fake: IoctlFake,
    bus_inst: Bus,
    wifi: Self,

    fn init(self: *LifecycleFixture, steps: []const IoctlFake.Step) void {
        self.fake = .{ .steps = steps, .wifi = &self.wifi };
        self.bus_inst = self.fake.bus();
        self.wifi = .{ .bus = &self.bus_inst };
    }

    fn start_open_ap(self: *LifecycleFixture) !void {
        try self.wifi.start_ap("ap", "", .{ .security = .open });
    }

    fn join_wpa(self: *LifecycleFixture) !JoinPoller {
        return self.wifi.join("station", "password", .{});
    }

    fn joined_station(self: *LifecycleFixture) !void {
        _ = try self.join_wpa();
        try self.poll_events(&wpa_events);
        try testing.expectEqual(.joined, self.wifi.join_state);
    }

    fn poll_events(self: *LifecycleFixture, events: []const IoctlFake.Event) !void {
        for (events) |event| {
            self.fake.queue_event(event);
            try self.wifi.poll();
        }
    }

    fn expect_idle(self: *const LifecycleFixture) !void {
        try testing.expectEqual(.none, self.wifi.role);
        try testing.expectEqual(.none, self.wifi.join_state);
        try testing.expectEqual(ApUndo{}, self.wifi.ap_undo);
        try testing.expectEqual(EventLog{}, self.wifi.event_log);
        try testing.expectEqual(null, self.wifi.err);
        try self.expect_wait_restored();
    }

    fn expect_wait_restored(self: *const LifecycleFixture) !void {
        try testing.expectEqual(ioctl.response_wait, self.wifi.response_wait);
    }

    // Raw waits after an error must still dispatch events, including station failures.
    fn expect_wait_dispatch(self: *LifecycleFixture) !void {
        try self.expect_wait_restored();
        self.wifi.scan_data.state = .running;
        self.fake.queue_event(scan_done);
        self.fake.queue_event(deauth);
        try self.wifi.set_var("test", &.{0});
        try testing.expectEqual(.success, self.wifi.scan_data.state);
        if (self.wifi.role == .station) try testing.expectEqual(.disjoined, self.wifi.join_state);
    }
};

fn expect_ap_sequence(fake: *const IoctlFake, start: usize, security: ApOptions.Security) !void {
    const cmd: []const IoctlFake.Request = &.{
        ap_auth,
        ap_on,
        .{ .cmd = .set_var, .name = "bsscfg:ssid", .data = "\x00\x00\x00\x00\x02\x00\x00\x00ap" },
        .{ .cmd = .set_channel, .data = &.{ 5, 0, 0, 0 } },
        .{ .cmd = .set_var, .name = "bsscfg:wsec", .data = &.{ 0, 0, 0, 0, if (security == .open) 0 else 4, 0, 0, 0 } },
        .{ .cmd = .set_var, .name = "mfp", .data = &.{if (security == .wpa3_sae) 2 else 0} },
        .{ .cmd = .set_var, .name = "bsscfg:wpa_auth", .data = switch (security) {
            .open => &.{ 0, 0, 0, 0, 0, 0, 0, 0 },
            .wpa_psk => &.{ 0, 0, 0, 0, 4, 0, 0, 0 },
            .wpa2_psk => &.{ 0, 0, 0, 0, 0x80, 0, 0, 0 },
            .wpa3_sae => &.{ 0, 0, 0, 0, 0, 0, 4, 0 },
        } },
    };
    const sae_data = "\x08\x00password".* ++ @as([120]u8, @splat(0));
    const passphrase: []const IoctlFake.Request = switch (security) {
        .open => &.{},
        .wpa_psk, .wpa2_psk => &.{.{ .cmd = .set_wsec_pmk, .data = "\x08\x00\x01\x00password" }},
        .wpa3_sae => &.{.{ .cmd = .set_var, .name = "sae_password", .data = &sae_data }},
    };
    const tail: []const IoctlFake.Request = &.{
        .{ .cmd = .set_var, .name = "2g_mrate", .data = &.{ 22, 0, 0, 0 } },
        bss_on,
    };
    var expected: [10]IoctlFake.Request = undefined;
    var list: std.ArrayList(IoctlFake.Request) = .initBuffer(&expected);
    list.appendSliceAssumeCapacity(cmd);
    list.appendSliceAssumeCapacity(passphrase);
    list.appendSliceAssumeCapacity(tail);
    try fake.expect_requests(start, list.items);

    const timing = fake.state_at_request[start..fake.request_count];
    for (timing[0 .. timing.len - 1], timing[1..], 1..) |before, after, i| {
        // After wpa_auth comes the passphrase settle, or the open sequence's extra 10 ms.
        const interval: u32 = if (i == cmd.len)
            if (security == .open) 20 else 110
        else
            10;
        try testing.expectEqual(interval, after.elapsed_ms - before.elapsed_ms);
    }
    try testing.expectEqual(10, IoctlFake.slept - timing[timing.len - 1].elapsed_ms);
}

test "start_ap sends the AP setup sequence without apsta" {
    for ([_]ApOptions.Security{ .open, .wpa2_psk, .wpa3_sae }) |security| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.wifi.start_ap("ap", "password", .{ .security = security });
        try expect_ap_sequence(&f.fake, 0, security);
        try testing.expectEqual(.access_point, f.wifi.role);
        try testing.expectEqual(ApUndo{ .ap = true, .bss = true }, f.wifi.ap_undo);
        const enabling_ap = f.fake.state_at_request[1];
        try testing.expectEqual(ApUndo{ .ap = true }, enabling_ap.undo);
        const enabling_bss = f.fake.state_at_request[f.fake.request_count - 1];
        try testing.expectEqual(ApUndo{ .ap = true, .bss = true }, enabling_bss.undo);
        try testing.expectEqual(EventLog{ .auth = .success, .psk_sup = .success, .set_ssid = .success }, enabling_bss.event_log);
        try f.expect_wait_restored();
    }
}

test "start_ap rolls back rejected and unknown mode steps" {
    const cases = [_]struct {
        step: IoctlFake.Step,
        err: anyerror,
        count: usize,
        inverses: []const IoctlFake.Request,
    }{
        .{ .step = .{ .request = ap_auth, .reply = rejected }, .err = error.Cyw43InvalidCommandStatus, .count = 1, .inverses = &.{} },
        .{ .step = .{ .request = ap_on, .reply = .timeout }, .err = error.Cyw43NoResponse, .count = 2, .inverses = &.{ap_off} },
        .{ .step = .{ .request = ap_on, .reply = rejected }, .err = error.Cyw43InvalidCommandStatus, .count = 2, .inverses = &.{ap_off} },
        .{ .step = .{ .request = ap_on, .reply = .wrong_cmd }, .err = error.Cyw43UnexpectedCommand, .count = 2, .inverses = &.{ap_off} },
        .{ .step = .{ .request = ap_on, .reply = .{ .status = 0xFFFFFFFB } }, .err = error.Cyw43InvalidCommandStatus, .count = 2, .inverses = &.{ap_off} },
        .{ .step = .{ .request = ap_ssid, .reply = rejected }, .err = error.Cyw43InvalidCommandStatus, .count = 3, .inverses = &.{ap_off} },
        .{ .step = .{ .request = ap_ssid, .reply = .malformed }, .err = error.Cyw43SdpInvalidBusLen, .count = 3, .inverses = &.{ap_off} },
        .{ .step = .{ .request = bss_on, .reply = .timeout, .events = &.{link_up} }, .err = error.Cyw43NoResponse, .count = 9, .inverses = &.{ bss_off, ap_off } },
        .{ .step = .{ .request = bss_on, .reply = .malformed, .events = &.{link_up} }, .err = error.Cyw43SdpInvalidBusLen, .count = 9, .inverses = &.{ bss_off, ap_off } },
        .{ .step = .{ .request = bss_on, .reply = rejected, .events = &.{link_up} }, .err = error.Cyw43InvalidCommandStatus, .count = 9, .inverses = &.{ bss_off, ap_off } },
        .{ .step = .{ .request = bss_on, .reply = .wrong_cmd }, .err = error.Cyw43UnexpectedCommand, .count = 9, .inverses = &.{ bss_off, ap_off } },
    };
    for (cases) |case| {
        var f: LifecycleFixture = undefined;
        f.init(&.{case.step});
        try testing.expectError(case.err, f.start_open_ap());
        try f.fake.expect_requests(case.count, case.inverses);
        if (case.step.request.cmd == .set_ap and case.err == error.Cyw43NoResponse)
            try testing.expectEqual(ioctl.ap_start_response_wait + 20, IoctlFake.slept);
        try f.expect_idle();
        try f.expect_wait_dispatch();

        const start = f.fake.request_count;
        try f.start_open_ap();
        try expect_ap_sequence(&f.fake, start, .open);
    }
}

test "a rejected bss 0 stays pending" {
    var f: LifecycleFixture = undefined;
    f.init(&.{
        .{ .request = bss_on, .reply = .timeout, .events = &.{link_up} },
        .{ .request = bss_off, .reply = rejected },
    });
    try testing.expectError(error.Cyw43ApTeardownPending, f.start_open_ap());
    try f.fake.expect_requests(9, &.{bss_off});
    try testing.expectEqual(.ap_teardown, f.wifi.role);
    try testing.expectEqual(ApUndo{ .ap = true, .bss = true }, f.wifi.ap_undo);
    try testing.expectEqual(.none, f.wifi.join_state);
    try testing.expectEqual(EventLog{}, f.wifi.event_log);
    try f.expect_wait_dispatch();

    const scan_poller = try f.wifi.scan();
    const start = f.fake.request_count;
    try f.wifi.stop_ap();
    try f.fake.expect_requests(start, &.{ bss_off, ap_off });
    try testing.expectEqual(.aborted, f.fake.state_at_request[start].scan_state);
    try testing.expectEqual(.aborted, scan_poller.state());
    try f.expect_idle();
}

test "a failed rollback refuses role changes until stop_ap completes it" {
    var f: LifecycleFixture = undefined;
    f.init(&.{
        .{ .request = ap_ssid, .reply = rejected },
        .{ .request = ap_off, .reply = .timeout },
    });
    try testing.expectError(error.Cyw43ApTeardownPending, f.start_open_ap());
    try f.fake.expect_requests(3, &.{ap_off});
    try testing.expectEqual(ioctl.ap_start_response_wait + 20, IoctlFake.slept);
    try testing.expectEqual(.ap_teardown, f.wifi.role);
    const before = f.wifi;
    try testing.expectError(error.Cyw43ApTeardownPending, f.join_wpa());
    try testing.expectError(error.Cyw43ApTeardownPending, f.start_open_ap());
    try f.fake.expect_requests(4, &.{});
    try testing.expectEqualDeep(before, f.wifi);
    try f.poll_events(&.{link_up});
    try testing.expectEqual(.none, f.wifi.join_state);
    try testing.expectEqual(EventLog{}, f.wifi.event_log);
    try f.expect_wait_dispatch();

    const start = f.fake.request_count;
    try f.wifi.stop_ap();
    try f.fake.expect_requests(start, &.{ap_off});
    try f.expect_idle();
    try f.start_open_ap();
}

test "stop_ap sends bss 0 and set_ap 0 only and drops wait events and data" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    try f.start_open_ap();
    try f.poll_events(&.{link_up});
    f.fake.steps = &.{.{ .request = bss_off, .events = &.{link_up}, .data_frame = true }};
    const start = f.fake.request_count;
    const warnings = IoctlFake.unexpected_data_warnings;
    try f.wifi.stop_ap();
    try testing.expectEqual(warnings, IoctlFake.unexpected_data_warnings);
    try f.fake.expect_requests(start, &.{ bss_off, ap_off });
    const bss0 = f.fake.state_at_request[start].elapsed_ms;
    const ap0 = f.fake.state_at_request[start + 1].elapsed_ms;
    try testing.expectEqual(10, ap0 - bss0);
    try testing.expectEqual(10, IoctlFake.slept - ap0);
    try testing.expectEqual(0, f.fake.steps.len);
    for (f.fake.state_at_request[start..][0..2]) |state| {
        try testing.expectEqual(.ap_teardown, state.role);
        try testing.expectEqual(.none, state.join_state);
        try testing.expectEqual(EventLog{}, state.event_log);
    }
    try f.expect_idle();
}

test "stop_ap resumes at the first inverse without a successful reply" {
    const cases = [_]struct {
        step: IoctlFake.Step,
        err: anyerror,
        sent: []const IoctlFake.Request,
        retry: []const IoctlFake.Request,
    }{
        .{ .step = .{ .request = ap_off, .reply = rejected }, .err = error.Cyw43InvalidCommandStatus, .sent = &.{ bss_off, ap_off }, .retry = &.{ap_off} },
        .{ .step = .{ .request = ap_off, .reply = .timeout }, .err = error.Cyw43NoResponse, .sent = &.{ bss_off, ap_off }, .retry = &.{ap_off} },
        .{ .step = .{ .request = bss_off, .reply = .malformed }, .err = error.Cyw43SdpInvalidBusLen, .sent = &.{bss_off}, .retry = &.{ bss_off, ap_off } },
        .{ .step = .{ .request = bss_off, .reply = .wrong_cmd }, .err = error.Cyw43UnexpectedCommand, .sent = &.{bss_off}, .retry = &.{ bss_off, ap_off } },
        .{ .step = .{ .request = ap_off, .reply = .wrong_cmd }, .err = error.Cyw43UnexpectedCommand, .sent = &.{ bss_off, ap_off }, .retry = &.{ap_off} },
    };
    for (cases) |case| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.start_open_ap();
        f.fake.steps = &.{case.step};
        const start = f.fake.request_count;
        IoctlFake.slept = 0;
        try testing.expectError(case.err, f.wifi.stop_ap());
        try f.fake.expect_requests(start, case.sent);
        try testing.expectEqual(.ap_teardown, f.wifi.role);
        try testing.expectEqual(.none, f.wifi.join_state);
        try testing.expectEqual(ApUndo{ .ap = true, .bss = case.retry.len == 2 }, f.wifi.ap_undo);
        if (case.err == error.Cyw43NoResponse) try testing.expectEqual(ioctl.ap_start_response_wait + 10, IoctlFake.slept);
        try f.expect_wait_dispatch();

        const retry = f.fake.request_count;
        try f.wifi.stop_ap();
        try f.fake.expect_requests(retry, case.retry);
        try f.expect_idle();
        _ = try f.join_wpa();
        try f.start_open_ap();
    }
}

test "a late reply does not complete an inverse" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    try f.start_open_ap();
    const timeouts: []const IoctlFake.Step = &.{
        .{ .request = ap_off, .reply = .timeout },
        .{ .request = ap_off, .reply = .timeout },
    };
    f.fake.steps = timeouts;
    try testing.expectError(error.Cyw43NoResponse, f.wifi.stop_ap());
    const old_id = f.fake.requests[f.fake.request_count - 1].id;
    f.fake.queue_reply(.set_ap, old_id, 0);
    const retry = f.fake.request_count;
    try testing.expectError(error.Cyw43NoResponse, f.wifi.stop_ap());
    try f.fake.expect_requests(retry, &.{ap_off});
    try testing.expectEqual(ApUndo{ .ap = true }, f.wifi.ap_undo);
    try testing.expectEqual(.ap_teardown, f.wifi.role);

    f.fake.queue_reply(.set_ap, old_id, 0);
    try f.wifi.stop_ap();
    try f.fake.expect_requests(retry + 1, &.{ap_off});
    try f.expect_idle();
}

test "stop_ap with no access point sends nothing" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});

    for (0..4) |phase| {
        switch (phase) {
            0 => {},
            1 => _ = try f.join_wpa(),
            2 => try f.poll_events(&wpa_events),
            3 => {
                try f.start_open_ap();
                try f.wifi.stop_ap();
            },
            else => unreachable,
        }
        var scan_poller = try f.wifi.scan();
        f.fake.queue_event(scan_done);
        const before = f.wifi;
        const start = f.fake.request_count;
        try f.wifi.stop_ap();
        try f.fake.expect_requests(start, &.{});
        try testing.expectEqualDeep(before, f.wifi);
        try testing.expectEqual(.running, scan_poller.state());
        try testing.expect(!try scan_poller.poll());
        try testing.expectEqual(.success, scan_poller.state());
    }
}

test "join and start_ap refuse a running access point" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    try f.start_open_ap();
    const start = f.fake.request_count;
    const before = f.wifi;
    try testing.expectError(error.Cyw43ApActive, f.join_wpa());
    try testing.expectError(error.Cyw43ApActive, f.start_open_ap());
    try f.fake.expect_requests(start, &.{});
    try testing.expectEqualDeep(before, f.wifi);
}

test "argument errors come first in every phase" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    for ([_]Role{ .none, .station, .access_point, .ap_teardown }) |role| {
        switch (role) {
            .none => {},
            .station => try f.joined_station(),
            .access_point => try f.start_open_ap(),
            .ap_teardown => {
                f.fake.steps = &.{.{ .request = bss_off, .reply = .timeout }};
                try testing.expectError(error.Cyw43NoResponse, f.wifi.stop_ap());
            },
        }
        const before = f.wifi;
        const start = f.fake.request_count;
        try testing.expectError(error.InvalidSsid, f.wifi.join("", "password", .{}));
        try testing.expectError(error.InvalidPassphrase, f.wifi.start_ap("ap", "short", .{}));
        try testing.expectError(error.InvalidChannel, f.wifi.start_ap("ap", "password", .{ .channel = 0 }));
        try f.fake.expect_requests(start, &.{});
        try testing.expectEqualDeep(before, f.wifi);
    }
}

test "a join poller is superseded by an active or tearing down AP" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    var poller = try f.join_wpa();
    try f.start_open_ap();
    try testing.expectError(error.Cyw43JoinSuperseded, poller.poll());
    try testing.expectError(error.Cyw43JoinSuperseded, poller.wait(0));
    try f.wifi.stop_ap();

    poller = try f.join_wpa();
    f.fake.steps = &.{
        .{ .request = ap_ssid, .reply = rejected },
        .{ .request = ap_off, .reply = .timeout },
    };
    try testing.expectError(error.Cyw43ApTeardownPending, f.start_open_ap());
    try testing.expectError(error.Cyw43JoinSuperseded, poller.poll());
    try testing.expectError(error.Cyw43JoinSuperseded, poller.wait(100));
}

test "recv_zc in AP teardown returns empty only when drained" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    try f.start_open_ap();
    try f.poll_events(&.{link_up});
    var buffer: [1540]u8 align(4) = undefined;
    const empty_data = f.fake.queue(16, 2);
    empty_data[12] = 0x20;
    f.fake.queue_data();
    f.fake.queue_data();
    f.fake.irq_pending = true;
    const warnings = IoctlFake.unexpected_data_warnings;
    try testing.expectEqual(.{ @as(usize, 16), @as(usize, 16), true }, try f.wifi.recv_zc(&buffer));
    try testing.expectEqual(warnings, IoctlFake.unexpected_data_warnings);
    try testing.expectEqual(.{ @as(usize, 16), @as(usize, 16), false }, try f.wifi.recv_zc(&buffer));
    try testing.expectEqual(1, f.fake.irq_rearms);

    f.fake.steps = &.{.{ .request = bss_off, .reply = rejected }};
    try testing.expectError(error.Cyw43InvalidCommandStatus, f.wifi.stop_ap());
    var scan_poller = try f.wifi.scan();
    f.fake.queue_data();
    f.fake.queue_data();
    f.fake.queue_event(scan_done);
    const reads = f.fake.packet_reads;
    f.fake.irq_pending = true;
    try testing.expectEqual(.{ @as(usize, 0), @as(usize, 0), false }, try f.wifi.recv_zc(&buffer));
    try testing.expectEqual(warnings, IoctlFake.unexpected_data_warnings);
    try testing.expectEqual(reads + 3, f.fake.packet_reads);
    try testing.expectEqual(1, f.fake.irq_rearms);
    try testing.expectEqual(0, f.fake.pending);
    try testing.expectEqual(.success, scan_poller.state());
    try testing.expect(!try scan_poller.poll());
}

const f2_recovery_cases = [_]usize{ 2, f2_discard_limit + 1 };

fn expect_f2_exhausted(fake: *const IoctlFake) !void {
    try testing.expectEqual(f2_discard_limit, fake.frame_discards);
    try testing.expectEqual(1, fake.irq_rearms);
    try testing.expect(fake.pending > 0);
    try testing.expectEqual(0, fake.packets[0].len);
    try testing.expectEqual(1, fake.packets[0].repeats);
}

test "recv_zc recovers from consecutive unusable F2 frames and resumes after exhaustion" {
    for (f2_recovery_cases) |count| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.joined_station();
        f.fake.queue_unusable_packets(count);
        f.fake.queue_data();
        var buffer: [1540]u8 align(4) = undefined;
        if (count > f2_discard_limit) {
            try testing.expectError(error.Cyw43F2RecoveryExhausted, f.wifi.recv_zc(&buffer));
            try expect_f2_exhausted(&f.fake);
        }
        try testing.expectEqual(.{ @as(usize, 16), @as(usize, 16), false }, try f.wifi.recv_zc(&buffer));
        try testing.expectEqual(count, f.fake.frame_discards);
        try testing.expectEqual(if (count > f2_discard_limit) @as(usize, 2) else 1, f.fake.irq_rearms);
    }
}

test "recv_zc in teardown recovers from consecutive unusable F2 frames" {
    for (f2_recovery_cases) |count| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.start_open_ap();
        f.fake.steps = &.{.{ .request = bss_off, .reply = rejected }};
        try testing.expectError(error.Cyw43InvalidCommandStatus, f.wifi.stop_ap());
        const scan_poller = try f.wifi.scan();
        f.fake.queue_data();
        f.fake.queue_unusable_packets(count);
        f.fake.queue_event(scan_done);
        f.fake.irq_pending = true;
        var buffer: [1540]u8 align(4) = undefined;
        if (count > f2_discard_limit) {
            try testing.expectError(error.Cyw43F2RecoveryExhausted, f.wifi.recv_zc(&buffer));
            try expect_f2_exhausted(&f.fake);
            try testing.expectEqual(.running, scan_poller.state());
        }
        try testing.expectEqual(.{ @as(usize, 0), @as(usize, 0), false }, try f.wifi.recv_zc(&buffer));
        try testing.expectEqual(count, f.fake.frame_discards);
        try testing.expectEqual(0, f.fake.pending);
        try testing.expectEqual(@intFromBool(count > f2_discard_limit), f.fake.irq_rearms);
        try testing.expectEqual(.success, scan_poller.state());
    }
}

test "poll dispatches the event after consecutive unusable F2 frames" {
    for (f2_recovery_cases) |count| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.joined_station();
        f.fake.queue_unusable_packets(count);
        f.fake.queue_event(deauth);
        if (count > f2_discard_limit) {
            try testing.expectError(error.Cyw43F2RecoveryExhausted, f.wifi.poll());
            try expect_f2_exhausted(&f.fake);
            try testing.expectEqual(.joined, f.wifi.join_state);
        }
        try f.wifi.poll();
        try testing.expectEqual(count, f.fake.frame_discards);
        try testing.expectEqual(.disjoined, f.wifi.join_state);
    }
}

test "an ioctl wait can run again after exhausting F2 recovery" {
    for (f2_recovery_cases) |count| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.joined_station();
        f.fake.irq_pending = true;
        f.fake.queue_unusable_packets(count);
        f.fake.queue_event(deauth);
        const elapsed_ms = IoctlFake.slept;
        if (count > f2_discard_limit) {
            try testing.expectError(error.Cyw43F2RecoveryExhausted, f.wifi.set_var("test", &.{}));
            try expect_f2_exhausted(&f.fake);
            try testing.expectEqual(.joined, f.wifi.join_state);
        }
        // A retry uses a new request ID and skips the previous reply.
        try f.wifi.set_var("test", &.{});
        try testing.expectEqual(elapsed_ms, IoctlFake.slept);
        try testing.expectEqual(count, f.fake.frame_discards);
        try testing.expectEqual(.disjoined, f.wifi.join_state);
        try testing.expectEqual(0, f.fake.pending);
    }
}

test "ScanPoller.poll resumes after exhausting F2 recovery" {
    for (f2_recovery_cases) |count| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        var scan_poller = try f.wifi.scan();
        f.fake.queue_unusable_packets(count);
        f.fake.queue_event(scan_done);
        if (count > f2_discard_limit) {
            try testing.expectError(error.Cyw43F2RecoveryExhausted, scan_poller.poll());
            try expect_f2_exhausted(&f.fake);
            try testing.expectEqual(.running, scan_poller.state());
        }
        try testing.expect(!try scan_poller.poll());
        try testing.expectEqual(.success, scan_poller.state());
        try testing.expectEqual(count, f.fake.frame_discards);
    }
}

test "a malformed F2 packet re-arms IRQ if its read drains the queue" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    try f.joined_station();
    f.fake.irq_pending = true;
    const packet = f.fake.queue(28, 0);
    packet[0] = 0;
    try testing.expectError(error.Cyw43SdpInvalidBusLen, f.wifi.poll());
    try testing.expectEqual(0, f.fake.pending);
    try testing.expectEqual(1, f.fake.irq_rearms);
}

test "role changes abort the running scan before reading any packets" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    var scan_poller = try f.wifi.scan();
    // Invalid arguments leave the scan running.
    try testing.expectError(error.InvalidSsid, f.wifi.join("", "password", .{}));
    try testing.expectEqual(.running, scan_poller.state());
    try f.poll_events(&.{.{ .kind = .escan_result, .status = .partial, .ssid = "queued" }});

    for ([_]enum { join, start, stop }{ .join, .start, .stop }) |change| {
        const first = f.fake.request_count;
        f.fake.queue_event(scan_done);
        switch (change) {
            .join => _ = try f.join_wpa(),
            .start => try f.start_open_ap(),
            .stop => try f.wifi.stop_ap(),
        }
        try testing.expectEqual(.aborted, f.fake.state_at_request[first].scan_state);
        try testing.expectEqual(.aborted, scan_poller.state());
        if (change == .join) {
            try testing.expect(try scan_poller.poll());
            try testing.expectEqualStrings("queued", (scan_poller.result() orelse return error.TestExpectedEqual).ssid);
        }
        try testing.expect(!try scan_poller.poll());
        if (change != .stop) _ = try f.wifi.scan();
    }
}

test "direct wifi init writes fresh storage before checking the watermark" {
    for ([_]bool{ true, false }) |dirty| {
        var fake: IoctlFake = .{};
        var bus = fake.bus();
        var wifi: Self = undefined;
        wifi.bus = &bus;
        // Simulate old bytes in storage without initializing the rest of the driver.
        if (dirty) wifi.scan_data.state = .running;
        try testing.expectError(error.Cyw43Watermark, wifi.init(.{}));
        try testing.expectEqualDeep(Self{ .bus = &bus }, wifi);
    }
}

test "a retained poller follows the next scan after the restart reset" {
    const Power = struct {
        fn cycle(_: *anyopaque) !void {}
        fn read(_: *anyopaque, words: []u32) void {
            @memset(words, 0);
        }
    };
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    var retained = try f.wifi.scan();
    const first_id = f.fake.last_scan_id;

    var mac: [6]u8 = undefined;
    const spi = f.bus_inst.spi;
    f.bus_inst.spi.vtable = &.{ .read = Power.read, .write = IoctlFake.write, .irq_cleared = IoctlFake.irq_cleared };
    try testing.expectError(error.Cyw43RoTestReadFailed, f.wifi.restart(.{}, &mac, &f.fake, Power.cycle));
    // The fake can answer scan requests independently of firmware initialization.
    f.bus_inst.spi = spi;
    try testing.expectEqual(.aborted, retained.state());
    try testing.expect(!try retained.poll());
    _ = try f.wifi.scan();
    try testing.expectEqual(first_id, f.fake.last_scan_id);
    try testing.expectEqual(.running, retained.state());
    f.fake.queue_event(scan_done);
    try testing.expect(!try retained.poll());
    try testing.expectEqual(.success, retained.state());
}

test "unknown set_ssid follows WPA2 and open station events" {
    for ([_]JoinOptions.Security{ .open, .wpa2_psk }) |security| {
        var f: LifecycleFixture = undefined;
        f.init(&.{.{ .request = station_ssid, .reply = .timeout }});
        try testing.expectError(error.Cyw43NoResponse, f.wifi.join("station", "password", .{ .security = security }));
        try testing.expectEqual(.station, f.wifi.role);
        try testing.expectEqual(.joining, f.wifi.join_state);
        try f.expect_wait_restored();
        try f.poll_events(if (security == .open) &open_events else &wpa_events);
        try testing.expectEqual(.joined, f.wifi.join_state);
        try f.expect_wait_dispatch();
    }
}

test "essentials counted in a set_ssid wait with no reply stay counted" {
    for ([_]bool{ false, true }) |from_station| {
        for ([_]bool{ false, true }) |all_events| {
            var f: LifecycleFixture = undefined;
            f.init(&.{});
            if (from_station) try f.joined_station();
            f.fake.steps = &.{.{
                .request = station_ssid,
                .reply = .timeout,
                .events = if (all_events) &wpa_events else wpa_events[0..3],
            }};
            try testing.expectError(error.Cyw43NoResponse, f.join_wpa());
            try testing.expectEqual(.station, f.wifi.role);
            try testing.expectEqual(if (all_events) JoinState.joined else .joining, f.wifi.join_state);
            if (!all_events) try f.poll_events(wpa_events[3..]);
            try testing.expectEqual(.joined, f.wifi.join_state);
            try f.expect_wait_dispatch();
        }
    }
}

test "a failed set_ssid wait keeps a disjoin and its error" {
    var f: LifecycleFixture = undefined;
    f.init(&.{.{ .request = station_ssid, .reply = .timeout, .events = &.{ deauth, scan_done } }});
    f.wifi.scan_data.state = .running;
    try testing.expectError(error.Cyw43NoResponse, f.join_wpa());
    try testing.expectEqual(.station, f.wifi.role);
    try testing.expectEqual(.disjoined, f.wifi.join_state);
    try testing.expect((f.wifi.err orelse return error.TestExpectedEqual) == error.Cyw43Authentication);
    try testing.expectEqual(.aborted, f.wifi.scan_data.state);
    try f.expect_wait_dispatch();
}

test "a malformed answer to set_ssid leaves the join unknown" {
    var f: LifecycleFixture = undefined;
    f.init(&.{.{ .request = station_ssid, .reply = .malformed }});
    try testing.expectError(error.Cyw43SdpInvalidBusLen, f.join_wpa());
    try testing.expectEqual(.station, f.wifi.role);
    try testing.expectEqual(.joining, f.wifi.join_state);
    try f.expect_wait_dispatch();
}

test "a rejected set_ssid or earlier join failure resets a join from idle" {
    const cases: []const IoctlFake.Step = &.{
        .{ .request = station_ssid, .reply = rejected, .events = &wpa_events },
        .{ .request = station_infra, .reply = .timeout },
    };
    for (cases) |step| {
        var f: LifecycleFixture = undefined;
        f.init(&.{step});
        const err = if (step.request.cmd == .set_infra) error.Cyw43NoResponse else error.Cyw43InvalidCommandStatus;
        try testing.expectError(err, f.join_wpa());
        try testing.expectEqual(0, f.fake.steps.len);
        try testing.expectEqual(step.request.cmd, f.fake.requests[f.fake.request_count - 1].cmd);
        try f.poll_events(&.{link_up});
        try f.expect_idle();
        try f.expect_wait_dispatch();
    }
}

test "a wrong command reply to set_ssid leaves the new association unknown" {
    for ([_]bool{ false, true }) |from_station| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        if (from_station) try f.joined_station();
        f.fake.steps = &.{.{ .request = station_ssid, .reply = .wrong_cmd, .events = &wpa_events }};
        try testing.expectError(error.Cyw43UnexpectedCommand, f.join_wpa());
        try testing.expectEqual(0, f.fake.steps.len);
        try testing.expectEqual(.station, f.wifi.role);
        try testing.expectEqual(.joined, f.wifi.join_state);
        try testing.expectEqual(.success, f.wifi.event_log.set_ssid);

        const next = f.fake.request_count;
        try f.start_open_ap();
        try testing.expectEqual(leave_station.cmd, f.fake.requests[next].cmd);
        try expect_ap_sequence(&f.fake, next + 1, .open);
    }
}

test "join from station leaves before configuring an associated chip" {
    for ([_]IoctlFake.Event{ disassociated, link_down }) |event| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.joined_station();
        const start = f.fake.request_count;
        f.fake.associated = true;
        f.fake.steps = &.{.{
            .request = leave_station,
            .events = &.{event},
            .events_after_reply_ms = 30,
        }};
        _ = try f.join_wpa();
        try testing.expectEqual(leave_station.cmd, f.fake.requests[start].cmd);
        try testing.expectEqual(0, f.fake.requests[start].data.len);
        try testing.expectEqualStrings("mcast_list", f.fake.requests[start + 1].name);
        const leave_at = f.fake.state_at_request[start].elapsed_ms;
        const config_at = f.fake.state_at_request[start + 1].elapsed_ms;
        try testing.expectEqual(30, config_at - leave_at);
        try testing.expect(!f.fake.associated);
        try testing.expectEqual(0, f.fake.steps.len);
        try f.poll_events(&wpa_events);
        try testing.expectEqual(.joined, f.wifi.join_state);
        try f.expect_wait_restored();
    }
}

test "a failed join after confirmed disassociation returns to idle" {
    const cases: []const IoctlFake.Step = &.{
        .{ .request = station_infra, .reply = .timeout, .events = &.{deauth} },
        .{ .request = station_ssid, .reply = rejected, .events = &wpa_events },
    };
    for (cases) |step| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.joined_station();
        const start = f.fake.request_count;
        f.fake.steps = &.{step};
        const err = if (step.request.cmd == .set_infra) error.Cyw43NoResponse else error.Cyw43InvalidCommandStatus;
        try testing.expectError(err, f.join_wpa());
        try testing.expectEqual(0, f.fake.steps.len);
        try testing.expectEqual(step.request.cmd, f.fake.requests[f.fake.request_count - 1].cmd);
        try testing.expectEqual(leave_station.cmd, f.fake.requests[start].cmd);
        try f.poll_events(&wpa_events);
        try f.expect_idle();
        try f.expect_wait_dispatch();
    }
}

test "start_ap from station disassociates first" {
    for ([_]JoinState{ .joining, .joined, .disjoined }) |state| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        _ = try f.join_wpa();
        if (state == .joined) try f.poll_events(&wpa_events);
        if (state == .disjoined) try f.poll_events(&.{deauth});
        try testing.expectEqual(state, f.wifi.join_state);
        const start = f.fake.request_count;
        f.fake.steps = &.{.{
            .request = leave_station,
            .events = &.{disassociated},
            .events_after_reply_ms = 30,
        }};
        try f.start_open_ap();
        const first = f.fake.requests[start];
        try testing.expectEqual(@as(u32, 52), @backingInt(first.cmd));
        try testing.expectEqual(0, first.data.len);
        const disassoc_at = f.fake.state_at_request[start].elapsed_ms;
        const set_auth_at = f.fake.state_at_request[start + 1].elapsed_ms;
        try testing.expectEqual(30, set_auth_at - disassoc_at);
        try expect_ap_sequence(&f.fake, start + 1, .open);
        try testing.expectEqual(.access_point, f.wifi.role);
        try f.expect_wait_restored();

        try f.wifi.stop_ap();
        try f.expect_idle();
    }
}

test "station leave drains old disconnect and reconnect before writing" {
    for ([_]bool{ false, true }) |start_ap_instead| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.joined_station();
        const start = f.fake.request_count;
        const reads = f.fake.packet_reads;
        f.fake.queue_event(link_down);
        f.fake.queue_event(link_up);
        f.fake.steps = &.{.{
            .request = leave_station,
            .events = &.{link_down},
            .events_after_reply_ms = 30,
        }};

        if (start_ap_instead) try f.start_open_ap() else _ = try f.join_wpa();
        const leave = f.fake.state_at_request[start];
        const config = f.fake.state_at_request[start + 1];
        try testing.expectEqual(leave_station.cmd, f.fake.requests[start].cmd);
        try testing.expectEqual(reads + 2, leave.packet_reads);
        try testing.expectEqual(.joined, leave.join_state);
        try testing.expectEqual(.success, leave.event_log.link);
        try testing.expectEqual(30, config.elapsed_ms - leave.elapsed_ms);
        try testing.expectEqual(.fail, config.event_log.link);
    }
}

test "station leave uses the full settle if traffic prevents a queue drain" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    try f.joined_station();
    const start = f.fake.request_count;
    f.fake.queue_event(link_down);
    f.fake.packets[0].repeats = ioctl.ap_start_response_wait / ioctl.response_poll_interval + 1;
    f.fake.queue_event(link_up);
    f.fake.steps = &.{.{ .request = leave_station }};

    _ = try f.join_wpa();
    try testing.expectEqual(leave_station.cmd, f.fake.requests[start].cmd);
    const leave = f.fake.state_at_request[start];
    const config = f.fake.state_at_request[start + 1];
    try testing.expectEqual(ioctl.ap_start_response_wait, config.elapsed_ms - leave.elapsed_ms);
    try testing.expectEqual(.success, config.event_log.link);
}

test "station leave checks the final interval and proceeds if no event arrives" {
    const wait_ms = ioctl.ap_start_response_wait;
    const cases = [_]struct { events: []const IoctlFake.Event, delay: ?u32, elapsed_ms: u32, link: EventLog.EventState }{
        .{ .events = &.{link_down}, .delay = wait_ms - 5, .elapsed_ms = wait_ms, .link = .fail },
        .{ .events = &.{}, .delay = null, .elapsed_ms = wait_ms, .link = .success },
        .{ .events = &.{ link_down, link_up }, .delay = null, .elapsed_ms = 0, .link = .success },
    };
    for ([_]bool{ false, true }) |start_ap_instead| {
        for (cases) |case| {
            var f: LifecycleFixture = undefined;
            f.init(&.{});
            try f.joined_station();
            const start = f.fake.request_count;
            f.fake.steps = &.{.{
                .request = leave_station,
                .events = case.events,
                .events_after_reply_ms = case.delay,
            }};

            if (start_ap_instead) try f.start_open_ap() else _ = try f.join_wpa();
            const leave = f.fake.state_at_request[start];
            const config = f.fake.state_at_request[start + 1];
            try testing.expectEqual(leave_station.cmd, f.fake.requests[start].cmd);
            try testing.expectEqual(case.elapsed_ms, config.elapsed_ms - leave.elapsed_ms);
            try testing.expectEqual(case.link, config.event_log.link);
            try f.expect_wait_restored();
        }
    }
}

test "start_ap erases events recorded before bss 1" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    _ = try f.join_wpa();
    try f.poll_events(&.{deauth});
    try testing.expect((f.wifi.err orelse return error.TestExpectedEqual) == error.Cyw43Authentication);
    f.fake.queue_event(link_down);
    f.fake.steps = &.{.{ .request = leave_station, .events = &.{.{ .kind = .disassoc }} }};
    try f.start_open_ap();
    try testing.expectEqual(0, f.fake.steps.len);
    try testing.expectEqual(.access_point, f.wifi.role);
    try testing.expectEqual(.joining, f.wifi.join_state);
    try testing.expectEqual(null, f.wifi.err);
    const after_disassoc = f.fake.state_at_request[f.fake.request_count - 9];
    try testing.expectEqual(.fail, after_disassoc.event_log.link);
    try testing.expectEqual(.joining, after_disassoc.join_state);
    try testing.expectEqual(error.Cyw43Authentication, after_disassoc.err.?);
    const enabling_bss = f.fake.state_at_request[f.fake.request_count - 1];
    try testing.expectEqual(.joining, enabling_bss.join_state);
    try testing.expectEqual(null, enabling_bss.err);
}

test "station leave failures preserve state and send no configuration" {
    const cases = [_]struct { step: IoctlFake.Step, err: anyerror, wait_ms: u32 = 0 }{
        .{ .step = .{ .request = leave_station, .reply = .{ .status = 0xFFFFFFFB } }, .err = error.Cyw43InvalidCommandStatus },
        .{ .step = .{ .request = leave_station, .reply = .timeout }, .err = error.Cyw43NoResponse, .wait_ms = ioctl.ap_start_response_wait },
        .{ .step = .{ .request = leave_station, .reply = .malformed }, .err = error.Cyw43SdpInvalidBusLen },
        .{ .step = .{ .request = leave_station, .reply = .wrong_cmd }, .err = error.Cyw43UnexpectedCommand },
    };
    for ([_]bool{ false, true }) |start_ap_instead| {
        for (cases) |case| {
            var f: LifecycleFixture = undefined;
            f.init(&.{});
            try f.joined_station();
            try f.poll_events(&.{disassociated}); // An earlier event must not satisfy this wait.
            f.wifi.err = error.Cyw43WpaHandshake;
            const before = f.wifi;
            const start = f.fake.request_count;
            f.fake.steps = &.{case.step};
            const leave_at = IoctlFake.slept;
            if (start_ap_instead)
                try testing.expectError(case.err, f.start_open_ap())
            else
                try testing.expectError(case.err, f.join_wpa());
            try f.fake.expect_requests(start, &.{leave_station});
            try testing.expectEqual(case.wait_ms, IoctlFake.slept - leave_at);
            try testing.expectEqual(before.role, f.wifi.role);
            try testing.expectEqual(before.join_state, f.wifi.join_state);
            try testing.expectEqual(before.event_log, f.wifi.event_log);
            try testing.expectEqual(before.err, f.wifi.err);
            try testing.expectEqual(ApUndo{}, f.wifi.ap_undo);
            try testing.expectEqual(null, f.wifi.station_leave_event);
            try f.expect_wait_dispatch();
        }
    }
}

test "an AP start that fails after disassociation tears down to idle" {
    const cases = [_]struct {
        steps: []const IoctlFake.Step,
        err: anyerror,
        count: usize,
        inverses: []const IoctlFake.Request,
    }{
        .{ .steps = &.{.{ .request = ap_auth, .reply = rejected }}, .err = error.Cyw43InvalidCommandStatus, .count = 2, .inverses = &.{} },
        .{ .steps = &.{.{ .request = ap_ssid, .reply = rejected }}, .err = error.Cyw43InvalidCommandStatus, .count = 4, .inverses = &.{ap_off} },
        .{ .steps = &.{
            .{ .request = ap_ssid, .reply = rejected },
            .{ .request = ap_off, .reply = .timeout },
        }, .err = error.Cyw43ApTeardownPending, .count = 4, .inverses = &.{ap_off} },
    };
    for (cases) |case| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.joined_station();
        const start = f.fake.request_count;
        f.fake.steps = case.steps;
        try testing.expectError(case.err, f.start_open_ap());
        try f.fake.expect_requests(start + case.count, case.inverses);
        if (case.err == error.Cyw43ApTeardownPending) {
            try testing.expectEqual(.ap_teardown, f.wifi.role);
            try f.expect_wait_dispatch();
            const retry = f.fake.request_count;
            try f.wifi.stop_ap();
            try f.fake.expect_requests(retry, &.{ap_off});
        }
        try f.expect_idle();
        try f.expect_wait_dispatch();
    }
}

test "AP rollback clears a latched station error before sending the first inverse" {
    var f: LifecycleFixture = undefined;
    f.init(&.{.{ .request = station_ssid, .events = &failure_then_recovery }});
    var join_poller = try f.join_wpa();
    try testing.expectError(error.Cyw43SetSsid, join_poller.poll());

    f.fake.steps = &.{.{ .request = ap_ssid, .reply = rejected }};
    const first = f.fake.request_count;
    try testing.expectError(error.Cyw43InvalidCommandStatus, f.start_open_ap());
    const inverse = first + 4;
    try f.fake.expect_requests(inverse, &.{ap_off});
    try testing.expectEqual(error.Cyw43SetSsid, f.fake.state_at_request[inverse - 1].err.?);
    try testing.expectEqual(null, f.fake.state_at_request[inverse].err);
    try f.expect_idle();
}

test "AP link events count from the bss 1 request" {
    var f: LifecycleFixture = undefined;
    f.init(&.{.{ .request = ap_ssid, .events = &.{link_up} }});
    try f.start_open_ap();
    try testing.expectEqual(.success, f.fake.state_at_request[3].event_log.link);
    try testing.expectEqual(.joining, f.wifi.join_state);
    try f.poll_events(&.{link_up});
    try testing.expectEqual(.joined, f.wifi.join_state);
    try f.wifi.stop_ap();

    f.fake.steps = &.{.{ .request = bss_on, .events = &.{link_up} }};
    try f.start_open_ap();
    try testing.expectEqual(.joined, f.wifi.join_state);
    const boundary = f.fake.state_at_request[f.fake.request_count - 1];
    try testing.expectEqual(.joining, boundary.join_state);
    try testing.expectEqual(null, boundary.err);
    try testing.expectEqual(EventLog{ .auth = .success, .psk_sup = .success, .set_ssid = .success }, boundary.event_log);
    try f.wifi.stop_ap();

    f.fake.steps = &.{.{ .request = bss_on, .events = &.{link_down} }};
    try f.start_open_ap();
    try testing.expectEqual(.access_point, f.wifi.role);
    try testing.expectEqual(.disjoined, f.wifi.join_state);
    try testing.expectEqual(null, f.wifi.err);
    try f.poll_events(&.{link_up});
    try testing.expectEqual(.joined, f.wifi.join_state);
}

test "station events count from the set_ssid request for WPA2 and open" {
    for ([_]JoinOptions.Security{ .open, .wpa2_psk }) |security| {
        var f: LifecycleFixture = undefined;
        f.init(&.{.{
            .request = station_ssid,
            .events = if (security == .open) &open_events else &wpa_events,
        }});
        _ = try f.wifi.join("station", "password", .{ .security = security });
        try testing.expectEqual(.joined, f.wifi.join_state);
        const boundary = f.fake.state_at_request[f.fake.request_count - 1];
        const marks: EventLog = if (security == .open) .{ .psk_sup = .success } else .{};
        try testing.expectEqual(marks, boundary.event_log);
        try testing.expectEqual(.joining, boundary.join_state);
        try testing.expectEqual(null, boundary.err);
    }
}

test "join erases events recorded before set_ssid" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    try f.joined_station();
    f.wifi.err = error.Cyw43WpaHandshake;
    f.fake.queue_event(link_down);
    f.fake.steps = &.{.{ .request = station_infra, .events = &.{deauth} }};
    _ = try f.join_wpa();

    const before_boundary = f.fake.state_at_request[f.fake.request_count - 2];
    try testing.expectEqual(.fail, before_boundary.event_log.link);
    try testing.expectEqual(.fail, before_boundary.event_log.auth);
    try testing.expectEqual(error.Cyw43WpaHandshake, before_boundary.err.?);
    try testing.expectEqual(.disjoined, before_boundary.join_state);
    try testing.expectEqual(.joining, f.wifi.join_state);
    try testing.expectEqual(null, f.wifi.err);
    try testing.expectEqual(EventLog{}, f.wifi.event_log);
}

test "an escan result during a raw wait updates scan state" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    for ([_]ioctl.Cmd{ .set_var, .set_antdiv, .get_var }) |cmd| {
        _ = try f.wifi.scan();
        f.fake.queue_event(scan_done);
        switch (cmd) {
            .set_var => try f.wifi.set_var("test", &.{0}),
            .set_antdiv => try f.wifi.set_cmd(.set_antdiv, &.{0}),
            .get_var => {
                var data: [4]u8 = undefined;
                _ = try f.wifi.get_var("test", &data);
            },
            else => unreachable,
        }
        try testing.expectEqual(.success, f.wifi.scan_data.state);
    }
}

test "data frames in a scan wait while joined are dropped quietly" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    try f.joined_station();
    f.fake.steps = &.{.{ .request = escan, .data_frame = true }};
    const warnings = IoctlFake.unexpected_data_warnings;
    _ = try f.wifi.scan();
    try testing.expectEqual(warnings, IoctlFake.unexpected_data_warnings);
    try testing.expectEqual(0, f.fake.steps.len);
    try testing.expectEqual(.joined, f.wifi.join_state);
    try testing.expectEqual(.running, f.wifi.scan_data.state);
}

test "poll drops data quietly while joining and warns once joined" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    _ = try f.join_wpa();
    const warnings = IoctlFake.unexpected_data_warnings;
    f.fake.queue_data();
    try f.wifi.poll();
    try f.wifi.poll();
    try testing.expectEqual(0, f.fake.pending);
    try testing.expectEqual(warnings, IoctlFake.unexpected_data_warnings);

    try f.poll_events(&wpa_events);
    try testing.expectEqual(.joined, f.wifi.join_state);
    f.fake.queue_data();
    try f.wifi.poll();
    try testing.expectEqual(warnings + 1, IoctlFake.unexpected_data_warnings);
}

test "an accepted set_ssid surfaces a join failure received before its reply" {
    const no_networks: IoctlFake.Event = .{ .kind = .set_ssid, .status = .no_networks };
    const steps: []const IoctlFake.Step = &.{.{ .request = station_ssid, .events = &.{no_networks} }};
    var f: LifecycleFixture = undefined;
    f.init(steps);
    var poller = try f.join_wpa();
    try testing.expectEqual(.disjoined, f.wifi.join_state);

    const reads = f.fake.packet_reads;
    const elapsed_ms = IoctlFake.slept;
    try testing.expectError(error.Cyw43SetSsid, poller.poll());
    try testing.expectError(error.Cyw43SetSsid, poller.wait(100));
    try testing.expectError(error.Cyw43SetSsid, poller.wait(0));
    try testing.expectEqual(reads, f.fake.packet_reads);
    try testing.expectEqual(elapsed_ms, IoctlFake.slept);
}

test "Cyw43439.join_wait surfaces a failure received during set_ssid" {
    const Chip = @import("../cyw43439.zig");
    var f: LifecycleFixture = undefined;
    f.init(&.{.{ .request = station_ssid, .events = &.{deauth} }});
    var chip_driver: Chip = .{ .wifi = f.wifi };
    f.fake.wifi = &chip_driver.wifi;
    try testing.expectError(error.Cyw43Authentication, chip_driver.join_wait("station", "password", .{}));
    try testing.expectEqual(.disjoined, chip_driver.join_state());
}

test "a terminal escan event during the escan wait finishes its poller" {
    for ([_]ioctl.EventStatus{ .success, .fail }) |status| {
        var f: LifecycleFixture = undefined;
        f.init(&.{.{
            .request = escan,
            .events = &.{.{ .kind = .escan_result, .status = status }},
        }});
        var poller = try f.wifi.scan();
        try testing.expectEqual(.running, f.fake.state_at_request[0].scan_state);
        try testing.expectEqual(if (status == .success) ScanState.success else .fail, poller.state());
        try testing.expect(!try poller.poll());
        try testing.expectEqual(2, f.fake.packet_reads);

        // A new scan with no event during the wait starts running even after a terminal scan.
        poller = try f.wifi.scan();
        try testing.expectEqual(.running, poller.state());
    }
}

test "escan classifies every status and correlates every readable header" {
    const statuses = [_]struct { status: ioctl.EventStatus, state: ScanState }{
        .{ .status = .success, .state = .success },
        .{ .status = .fail, .state = .fail },
        .{ .status = .timeout, .state = .fail },
        .{ .status = .no_networks, .state = .fail },
        .{ .status = .abort, .state = .aborted },
        .{ .status = .no_ack, .state = .fail },
        .{ .status = .unsolicited, .state = .fail },
        .{ .status = .attempt, .state = .fail },
        .{ .status = .partial, .state = .running },
        .{ .status = .newscan, .state = .aborted },
        .{ .status = .newassoc, .state = .aborted },
        .{ .status = .hquiet, .state = .fail },
        .{ .status = .suppress, .state = .fail },
        .{ .status = .nochans, .state = .fail },
        .{ .status = .ccxfastrm, .state = .aborted },
        .{ .status = .cs_abort, .state = .aborted },
        .{ .status = @fromBackingInt(0xffff_ffff), .state = .fail },
    };
    const cases = [_]struct { payload: IoctlFake.EscanPayload, stale: bool = false }{
        .{ .payload = .complete },
        .{ .payload = .complete, .stale = true },
        .{ .payload = .missing },
        .{ .payload = .short_declared_header, .stale = true },
        .{ .payload = .short_received_header, .stale = true },
        .{ .payload = .truncated_tail },
        .{ .payload = .truncated_tail, .stale = true },
    };
    for (statuses) |entry| {
        for (cases) |case| {
            errdefer std.debug.print("escan status {d}, payload {t}, stale ID {}\n", .{ @backingInt(entry.status), case.payload, case.stale });
            var f: LifecycleFixture = undefined;
            f.init(&.{});
            var poller = try f.wifi.scan();
            const current_id = f.fake.last_scan_id;
            f.fake.queue_event(.{
                .kind = .escan_result,
                .status = entry.status,
                .scan_id = if (case.stale) current_id -% 1 else current_id,
                .escan_payload = case.payload,
                .ssid = "visible",
            });

            const readable = case.payload == .complete or case.payload == .truncated_tail;
            const expected: ScanState = if (readable and case.stale) .running else entry.state;
            try testing.expectEqual(expected == .running, try poller.poll());
            try testing.expectEqual(expected, poller.state());
            if (entry.status == .partial and case.payload == .complete and !case.stale) {
                const result = poller.result() orelse return error.TestExpectedEqual;
                try testing.expectEqualStrings("visible", result.ssid);
            } else {
                try testing.expectEqual(null, poller.result());
            }
        }
    }
}

test "escan ignores an SSID longer than 32 bytes" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    var poller = try f.wifi.scan();
    // Encode a 33-byte length in a result whose SSID field holds 32 bytes.
    try f.poll_events(&.{.{ .kind = .escan_result, .status = .partial, .ssid = "oversized", .ssid_len = 33 }});
    try testing.expectEqual(@as(u3, 0), f.wifi.scan_data.count);
    try testing.expectEqual(.running, poller.state());

    try f.poll_events(&.{.{ .kind = .escan_result, .status = .partial, .ssid = "0123456789abcdef0123456789abcdef" }});
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef", (poller.result() orelse return error.TestExpectedEqual).ssid);
}

test "an unexpected command response is recoverable" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    f.fake.queue_reply(.set_var, 1, 0);
    try f.wifi.poll();
    try testing.expectEqual(0, f.fake.pending);
    try f.wifi.set_var("test", &.{0});
}

test "a failed escan discards results and ignores events while stopped" {
    const partial: IoctlFake.Event = .{ .kind = .escan_result, .status = .partial, .ssid = "unowned" };
    for ([_]IoctlFake.Reply{ rejected, .timeout, .malformed, .wrong_cmd }) |reply| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        var retained = try f.wifi.scan();
        try f.poll_events(&.{partial});
        f.fake.steps = &.{.{ .request = escan, .reply = reply, .events = &.{partial} }};
        try testing.expectError(switch (reply) {
            .status => error.Cyw43InvalidCommandStatus,
            .timeout => error.Cyw43NoResponse,
            .malformed => error.Cyw43SdpInvalidBusLen,
            .wrong_cmd => error.Cyw43UnexpectedCommand,
        }, f.wifi.scan());
        try testing.expectEqual(.fail, retained.state());
        try testing.expectEqual(null, f.wifi.take_scan_result());
        try f.poll_events(&.{ partial, scan_done });
        try testing.expectEqual(.fail, retained.state());
        try testing.expect(!try retained.poll());
        try testing.expectEqual(null, retained.result());
    }
}

test "raw, GPIO and escan waits all dispatch station events" {
    const raw: IoctlFake.Request = .{ .cmd = .set_var, .name = "test" };
    const gpio: IoctlFake.Request = .{ .cmd = .set_var, .name = "gpioout" };
    for ([_]IoctlFake.Request{ raw, gpio, escan }, 0..) |sent, i| {
        var f: LifecycleFixture = undefined;
        f.init(&.{.{ .request = sent, .events = &.{deauth} }});
        try f.joined_station();
        switch (i) {
            0 => try f.wifi.set_var("test", &.{0}),
            1 => try f.wifi.gpio_out(0, true),
            2 => _ = try f.wifi.scan(),
            else => unreachable,
        }
        try testing.expectEqual(0, f.fake.steps.len);
        try testing.expectEqual(.fail, f.wifi.event_log.auth);
        try testing.expectEqual(.disjoined, f.wifi.join_state);
    }
}

test "AP rollback clears link state and keeps the scan aborted" {
    for ([_]bool{ false, true }) |pending| {
        var f: LifecycleFixture = undefined;
        f.init(&.{
            .{ .request = bss_on, .events = &.{link_up}, .reply = rejected },
            .{ .request = bss_off, .events = &.{ link_up, scan_done } },
            .{ .request = ap_off, .reply = if (pending) .timeout else .{ .status = 0 } },
        });
        const scan_poller = try f.wifi.scan();
        const expected = if (pending) error.Cyw43ApTeardownPending else error.Cyw43InvalidCommandStatus;
        try testing.expectError(expected, f.start_open_ap());
        try testing.expectEqual(.aborted, scan_poller.state());
        try testing.expectEqual(.none, f.wifi.join_state);
        try testing.expectEqual(EventLog{}, f.wifi.event_log);
        if (pending) {
            try testing.expectEqual(.ap_teardown, f.wifi.role);
            try f.wifi.stop_ap();
            try testing.expectEqual(.aborted, scan_poller.state());
        }
        try f.expect_idle();
    }
}

test "the poll-then-result loop delivers a scan result before completion" {
    const partial: IoctlFake.Event = .{ .kind = .escan_result, .status = .partial, .ssid = "visible" };
    for ([_]bool{ false, true }) |completion_before_reply| {
        var f: LifecycleFixture = undefined;
        f.init(&.{.{
            .request = escan,
            .events = if (completion_before_reply) &.{ partial, scan_done } else &.{partial},
        }});
        var scan_poller = try f.wifi.scan();
        if (!completion_before_reply) f.fake.queue_event(scan_done);

        var count: usize = 0;
        for (0..3) |_| {
            if (!try scan_poller.poll()) break;
            if (scan_poller.result()) |res| {
                try testing.expectEqualStrings("visible", res.ssid);
                try testing.expectEqual(6, res.channel);
                count += 1;
            }
        }
        try testing.expectEqual(1, count);
        try testing.expectEqual(.success, scan_poller.state());
    }
}

test "escan rejects readable stale IDs across wrap" {
    var f: LifecycleFixture = undefined;
    f.init(&.{});
    f.wifi.scan_data.id = std.math.maxInt(u16) - 1;
    var retained = try f.wifi.scan();
    const old_id = f.fake.last_scan_id;
    try testing.expectEqual(std.math.maxInt(u16), old_id);
    const partial: IoctlFake.Event = .{ .kind = .escan_result, .status = .partial, .ssid = "visible" };
    const old_partial: IoctlFake.Event = .{ .kind = .escan_result, .status = .partial, .scan_id = old_id, .ssid = "stale" };
    const old_done: IoctlFake.Event = .{ .kind = .escan_result, .scan_id = old_id };
    try f.poll_events(&.{partial});
    try testing.expectEqualStrings("visible", (retained.result() orelse return error.TestExpectedEqual).ssid);

    f.fake.queue_event(old_partial);
    f.fake.queue_event(old_done);
    const current = try f.wifi.scan();
    try testing.expectEqual(0, f.fake.last_scan_id);
    try testing.expectEqual(.running, current.state());
    try testing.expectEqual(null, retained.result());
    try f.poll_events(&.{ old_partial, old_done, partial, scan_done });
    try testing.expectEqual(.success, retained.state());
    try testing.expect(try retained.poll());
    try testing.expectEqualStrings("visible", (retained.result() orelse return error.TestExpectedEqual).ssid);
    try testing.expect(!try retained.poll());
}

const failed_ssid: IoctlFake.Event = .{ .kind = .set_ssid, .status = .no_networks };
const failure_then_recovery = [_]IoctlFake.Event{failed_ssid} ++ wpa_events;

test "a recorded join failure wins over recovery in set_ssid and later waits" {
    for ([_]enum { set_ssid, raw, escan }{ .set_ssid, .raw, .escan }) |where| {
        var f: LifecycleFixture = undefined;
        const step: IoctlFake.Step = .{
            .request = switch (where) {
                .set_ssid => station_ssid,
                .raw => .{ .cmd = .set_var, .name = "test" },
                .escan => escan,
            },
            .events = &failure_then_recovery,
        };
        f.init(&.{step});
        var join_poller = try f.join_wpa();
        switch (where) {
            .set_ssid => {},
            .raw => {
                try f.wifi.set_var("test", &.{0});
                _ = try f.wifi.scan(); // Starting an unrelated scan must not clear the error.
            },
            .escan => _ = try f.wifi.scan(),
        }
        try testing.expectEqual(.joined, f.wifi.join_state);
        try f.wifi.event_log.err();
        try testing.expectError(error.Cyw43SetSsid, join_poller.poll());
        try testing.expectError(error.Cyw43SetSsid, join_poller.wait(100));
        try testing.expectError(error.Cyw43SetSsid, join_poller.wait(0));
    }
}

test "join_wait reports the same failure as receive after recovery in set_ssid" {
    const Chip = @import("../cyw43439.zig");
    var f: LifecycleFixture = undefined;
    f.init(&.{.{ .request = station_ssid, .events = &failure_then_recovery }});
    var chip_driver: Chip = .{ .wifi = f.wifi };
    f.fake.wifi = &chip_driver.wifi;
    try testing.expectError(error.Cyw43SetSsid, chip_driver.join_wait("station", "password", .{ .wait_ms = 0 }));
    try testing.expect(chip_driver.is_joined());
    var buffer: [1540]u8 align(4) = undefined;
    try testing.expectError(error.Cyw43SetSsid, Chip.recv_zc(&chip_driver, &buffer));
}

test "transient auth statuses leave both missing and successful auth alone" {
    const Chip = @import("../cyw43439.zig");
    const auth: IoctlFake.Event = .{ .kind = .auth };
    for ([_]ioctl.EventStatus{ .timeout, .no_ack, .unsolicited }) |status| {
        const transient: IoctlFake.Event = .{ .kind = .auth, .status = status };
        var f: LifecycleFixture = undefined;
        f.init(&.{.{ .request = station_ssid, .events = &.{transient} }});
        var poller = try f.join_wpa();
        try testing.expectEqual(.none, f.wifi.event_log.auth);
        try testing.expectEqual(.joining, f.wifi.join_state);
        try f.poll_events(&.{ auth, transient });
        try testing.expectEqual(.success, f.wifi.event_log.auth);
        try f.poll_events(&.{ link_up, .{ .kind = .psk_sup, .status = .unsolicited }, .{ .kind = .set_ssid } });
        try testing.expect(!try poller.poll());
        var chip_driver: Chip = .{ .wifi = f.wifi };
        var buffer: [1540]u8 align(4) = undefined;
        try testing.expectEqual(.up, (try Chip.recv_zc(&chip_driver, &buffer)).link_state);
    }

    var f: LifecycleFixture = undefined;
    f.init(&.{.{ .request = station_ssid, .events = &.{.{ .kind = .auth, .status = .fail }} }});
    var poller = try f.join_wpa();
    try testing.expectError(error.Cyw43Authentication, poller.poll());
}

test "key exchange timeouts fail the join with a single set_ssid request" {
    const Chip = @import("../cyw43439.zig");
    // Supplicant states WAIT_M1/M3/G1 (4/8/10) use EventStatus names abort/partial/newassoc.
    for ([_]ioctl.EventStatus{ .abort, .partial, .newassoc }) |status| {
        const timeout: IoctlFake.Event = .{ .kind = .psk_sup, .status = status, .reason = 15 };
        for ([_]enum { ioctl_wait, poll, receive }{ .ioctl_wait, .poll, .receive }) |source| {
            var f: LifecycleFixture = undefined;
            f.init(if (source == .ioctl_wait)
                &.{.{ .request = station_ssid, .events = &.{timeout} }}
            else
                &.{});
            var chip_driver: Chip = .{ .wifi = f.wifi };
            f.fake.wifi = &chip_driver.wifi;
            var poller = try chip_driver.join("station", "password", .{});
            if (source != .ioctl_wait) f.fake.queue_event(timeout);
            if (source == .receive) {
                var buffer: [1540]u8 align(4) = undefined;
                try testing.expectError(error.Cyw43WpaHandshake, Chip.recv_zc(&chip_driver, &buffer));
            }
            try testing.expectError(error.Cyw43WpaHandshake, poller.poll());
            try testing.expectError(error.Cyw43WpaHandshake, poller.wait(0));
            var ssid_requests: usize = 0;
            for (f.fake.requests[0..f.fake.request_count]) |sent| {
                if (sent.cmd == .set_ssid) ssid_requests += 1;
            }
            try testing.expectEqual(1, ssid_requests);
        }
    }
}

test "other supplicant failures stay terminal" {
    // Supplicant states WAIT_M1/M3/G1 (4/8/10) use EventStatus names abort/partial/newassoc.
    for ([_]IoctlFake.Event{
        .{ .kind = .psk_sup, .status = .abort, .reason = 14 },
        .{ .kind = .psk_sup, .status = .partial, .reason = 14 },
        .{ .kind = .psk_sup, .status = .newassoc, .reason = 14 },
        .{ .kind = .psk_sup, .status = .fail, .reason = 15 },
    }) |event| {
        var f: LifecycleFixture = undefined;
        f.init(&.{.{ .request = station_ssid, .events = &.{event} }});
        var poller = try f.join_wpa();
        try testing.expectError(error.Cyw43WpaHandshake, poller.poll());
    }
}

const RestartProbe = struct {
    fake: *const IoctlFake,
    writes_at_cycle: ?usize = null,
    reads_at_cycle: usize = 0,
    associated_at_cycle: bool = false,

    fn cycle(ptr: *anyopaque) !void {
        const probe: *RestartProbe = @ptrCast(@alignCast(ptr));
        probe.writes_at_cycle = probe.fake.request_count;
        probe.reads_at_cycle = probe.fake.packet_reads;
        probe.associated_at_cycle = probe.fake.associated;
        return error.TestPowerCycleFailed;
    }
};

test "restart tries a bounded station leave before the power cycle and ignores leave failure" {
    for ([_]enum { success, rejected, dead, traffic }{ .success, .rejected, .dead, .traffic }) |scenario| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        try f.joined_station();
        f.fake.associated = true;
        // Physical link up can outlive a failed join outcome.
        f.wifi.err = error.Cyw43WpaHandshake;
        f.wifi.join_state = .disjoined;
        f.fake.steps = &.{.{
            .request = leave_station,
            .reply = switch (scenario) {
                .success => .{ .status = 0 },
                .rejected => rejected,
                .dead, .traffic => .timeout,
            },
            .events = if (scenario == .success) &.{disassociated} else &.{},
            .events_after_reply_ms = if (scenario == .success) 30 else null,
        }};
        const drain_limit = ioctl.ap_start_response_wait / ioctl.response_poll_interval;
        if (scenario == .traffic) {
            f.fake.queue_event(.{ .kind = .assoc });
            f.fake.packets[0].repeats = drain_limit + station_response_packet_limit + 1;
        }
        var mac: [6]u8 = undefined;
        var probe: RestartProbe = .{ .fake = &f.fake };
        const start = f.fake.request_count;
        const reads = f.fake.packet_reads;
        const since = IoctlFake.slept;
        try testing.expectError(error.TestPowerCycleFailed, f.wifi.restart(.{}, &mac, &probe, RestartProbe.cycle));
        try f.fake.expect_requests(start, &.{leave_station});
        try testing.expectEqual(start + 1, probe.writes_at_cycle.?);
        try testing.expectEqual(scenario != .success, probe.associated_at_cycle);
        switch (scenario) {
            .success => try testing.expectEqual(30, IoctlFake.slept - since),
            .dead => try testing.expectEqual(ioctl.ap_start_response_wait, IoctlFake.slept - since),
            .rejected => try testing.expectEqual(0, IoctlFake.slept - since),
            .traffic => try testing.expectEqual(drain_limit + station_response_packet_limit, probe.reads_at_cycle - reads),
        }
        try f.expect_wait_restored();
    }
}

test "restart skips disassociation in idle and access point roles" {
    var f: LifecycleFixture = undefined;
    for ([_]Role{ .none, .access_point }) |role| {
        f.init(&.{.{ .request = bss_on, .events = &.{link_up} }});
        if (role == .access_point) {
            try f.start_open_ap();
            try testing.expectEqual(.joined, f.wifi.join_state);
        }
        try testing.expectEqual(role, f.wifi.role);
        var mac: [6]u8 = undefined;
        var probe: RestartProbe = .{ .fake = &f.fake };
        const start = f.fake.request_count;
        try testing.expectError(error.TestPowerCycleFailed, f.wifi.restart(.{}, &mac, &probe, RestartProbe.cycle));
        try testing.expectEqual(start, probe.writes_at_cycle.?);
    }
}

test "restart leaves a station with a link change queued at entry" {
    for ([_]bool{ false, true }) |cached_link_up| {
        var f: LifecycleFixture = undefined;
        f.init(&.{});
        _ = try f.join_wpa();
        if (cached_link_up) try f.poll_events(&wpa_events);
        try testing.expectEqual(if (cached_link_up) EventLog.EventState.success else .none, f.wifi.event_log.link);
        f.fake.associated = true;
        f.fake.queue_event(if (cached_link_up) link_down else link_up);
        var mac: [6]u8 = undefined;
        var probe: RestartProbe = .{ .fake = &f.fake };
        const start = f.fake.request_count;
        try testing.expectError(error.TestPowerCycleFailed, f.wifi.restart(.{}, &mac, &probe, RestartProbe.cycle));
        try f.fake.expect_requests(start, &.{leave_station});
        try testing.expectEqual(start + 1, probe.writes_at_cycle.?);
        try testing.expectEqual(if (cached_link_up) EventLog.EventState.fail else .success, f.fake.state_at_request[start].event_log.link);
        try testing.expect(!probe.associated_at_cycle);
    }
}

test "after unanswered escans a new scan rejects readable stale IDs but accepts headerless completion" {
    var f: LifecycleFixture = undefined;
    f.init(&.{
        .{ .request = escan, .reply = .timeout },
        .{ .request = escan, .reply = .timeout },
    });
    try testing.expectError(error.Cyw43NoResponse, f.wifi.scan());
    const first_id = f.fake.last_scan_id;
    try testing.expectError(error.Cyw43NoResponse, f.wifi.scan());
    try testing.expectEqual(first_id +% 1, f.fake.last_scan_id);
    try f.poll_events(&.{
        .{ .kind = .escan_result, .scan_id = first_id, .status = .partial, .ssid = "late first" },
        .{ .kind = .escan_result, .scan_id = first_id },
        scan_done,
    });
    try testing.expectEqual(.fail, f.wifi.scan_data.state);
    try testing.expectEqual(null, f.wifi.take_scan_result());

    var poller = try f.wifi.scan();
    try f.poll_events(&.{.{ .kind = .escan_result, .scan_id = first_id }});
    try testing.expectEqual(.running, poller.state());
    f.fake.queue_event(.{ .kind = .escan_result, .escan_payload = .missing });
    try testing.expect(!try poller.poll());
    try testing.expectEqual(.success, poller.state());
}

test "scan drains queued results in order before reporting overflow" {
    var f: LifecycleFixture = undefined;
    f.init(&.{.{
        .request = escan,
        .events = &.{
            .{ .kind = .escan_result, .status = .partial, .ssid = "one" },
            .{ .kind = .escan_result, .status = .partial, .ssid = "two" },
            .{ .kind = .escan_result, .status = .partial, .ssid = "three" },
            .{ .kind = .escan_result, .status = .partial, .ssid = "four" },
            .{ .kind = .escan_result, .status = .partial, .ssid = "extra" },
            scan_done,
        },
    }});
    var scan_poller = try f.wifi.scan();
    for ([_][]const u8{ "one", "two", "three", "four" }) |ssid| {
        try testing.expect(try scan_poller.poll());
        const res = scan_poller.result() orelse return error.TestExpectedEqual;
        try testing.expectEqualStrings(ssid, res.ssid);
    }
    try testing.expectError(error.Cyw43ScanResultsOverflow, scan_poller.poll());
    try testing.expectEqual(.success, scan_poller.state());
    try testing.expect(!try scan_poller.poll());
}
