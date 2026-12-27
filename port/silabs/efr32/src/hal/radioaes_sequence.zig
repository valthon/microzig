//! Descriptors, phases and limits of the operations on RADIOAES: one AES-128
//! block, and the CCM of one Bluetooth LE packet. See
//! docs/design/efr32mg24-crypto.md.
const std = @import("std");

pub const Error = error{ Unavailable, WrongContext, Timeout, EngineFault };
pub const InitError = error{ WrongContext, Unavailable };
pub const PacketError = Error || error{ InvalidLength, AuthenticationFailed };
pub const Block = [16]u8;

/// One step of the engine's DMA. `next` is an address, or `last`. Layout and
/// tags are those of the SDK's sli_protocol_crypto_radioaes.c: a block follows
/// sli_aes_crypt_ecb_radio, a packet aes_ccm_ble and aes_ccm_radio.
pub const Descriptor = extern struct { address: u32, next: u32, length: u32, tag: u32 };
const last = 1;

const tag = struct {
    const engine = 1;
    const config = 1 << 4;
    const final = 1 << 5;
    /// Data that is authenticated and not encrypted.
    const header = 1 << 6;
    /// Places in the configuration.
    const key_offset = 8 << 8;
    const mask_offset = 104 << 8;

    /// Bytes that the engine adds to fill the last block of data.
    fn padding(len: u32) u32 {
        return pad(len) << 8;
    }
};
const realign = 1 << 29;
const discard = 1 << 30;
/// ECB, encrypt, 128-bit key.
const ecb_encrypt = 1 << 8;
/// CCM with a 128-bit key. The lowest bit selects decryption.
const ccm_encrypt = 1 << 13;

fn pad(len: u32) u32 {
    return -%len % 16;
}

/// What bounds one call: CPU cycles, and looks at STATUS while the cycle
/// counter stands still.
pub const Budget = struct { cycles: u32, looks: usize };

/// The MIC of a packet: written by encryption, compared by decryption.
pub const Mic = union(enum) { write: *[4]u8, check: *const [4]u8 };

/// AES operations in the CCM of a packet: two for the blocks before the
/// payload, one for the MIC, and two for each block of the payload.
pub fn packet_blocks(len: usize) u32 {
    return @intCast(3 + 2 * ((len + 15) / 16));
}

/// Static memory for one packet. It is apart from `Engine`, so that an image
/// without packets does not hold it.
pub const Packet = struct {
    /// Core Vol 6 Part B 2.4.
    pub const max_len = 251;
    /// B0 of CCM, the length of the additional data and that one byte.
    const first_len = 16 + 2 + 1;

    fetch: [6]Descriptor = undefined,
    push: [5]Descriptor = undefined,
    mode: u32 = undefined,
    data: Data = .{},

    /// The payload is last, so that a wipe covers no more than a packet uses.
    pub const Data = extern struct {
        key: [4]u32 = @splat(0),
        first: [(first_len + 3) / 4]u32 = @splat(0),
        received_mic: u32 = 0,
        /// The MIC, or for decryption zero if the received one is right.
        result: u32 = 0,
        payload: [(max_len + 3) / 4]u32 = @splat(0),

        fn used(self: *Data, len: usize) []u32 {
            const words: *[@sizeOf(Data) / 4]u32 = @ptrCast(self);
            return words[0 .. @offsetOf(Data, "payload") / 4 + (len + 3) / 4];
        }
    };
};

/// `IO` binds the registers and gives the budgets of a block and of a packet.
pub fn Engine(comptime IO: type) type {
    return struct {
        const Self = @This();
        const Phase = enum { off, idle, running, late };

        io: IO,
        phase: Phase = .off,
        /// What a late operation still uses.
        late: []u32 = &.{},
        fetch: [4]Descriptor = undefined,
        push: Descriptor = undefined,
        mask: u32 = 0,
        mode: u32 = ecb_encrypt,
        data: extern struct {
            key: [4]u32 = @splat(0),
            input: [4]u32 = @splat(0),
            output: [4]u32 = @splat(0),
        } = .{},

        const Limit = struct {
            start: u32,
            looks: usize = 0,

            /// `budget` is a parameter, so that a constant one costs no load.
            inline fn passed(self: *const Limit, io: IO, budget: Budget, now: u32) bool {
                return self.looks >= budget.looks or io.expired(now -% self.start, budget.cycles);
            }
        };

        const Chains = struct { fetch: *const Descriptor, push: *const Descriptor };

        pub fn init(self: *Self, seed: u32) InitError!void {
            const section = self.io.enter();
            defer self.io.leave(section);
            switch (self.phase) {
                .running => return error.WrongContext,
                .late => if (!self.finish_late()) return error.Unavailable,
                .off, .idle => {},
            }
            const io = self.io;
            self.fetch = .{
                self.mask_step(&self.fetch[1]),
                .{ .address = io.address(&self.data.key), .next = io.address(&self.fetch[2]), .length = 16, .tag = tag.engine | tag.config | tag.key_offset },
                .{ .address = io.address(&self.mode), .next = io.address(&self.fetch[3]), .length = 4, .tag = tag.engine | tag.config },
                .{ .address = io.address(&self.data.input), .next = last, .length = 16, .tag = tag.engine | tag.final },
            };
            self.push = .{ .address = io.address(&self.data.output), .next = last, .length = 16, .tag = tag.engine | tag.final };
            self.mode = ecb_encrypt;
            self.mask = seed;
            self.phase = .idle;
        }

        pub fn encrypt(self: *Self, key: *const Block, input: *const Block, output: *Block) Error!void {
            return self.run(IO.block_budget, BlockJob{ .engine = self, .key = key, .input = input, .output = output });
        }

        /// CCM of one Bluetooth LE packet in place, with one byte of
        /// additional data. An error wipes `payload` and a MIC to write.
        pub fn ccm_ble(self: *Self, packet: *Packet, key: *const Block, nonce: *const [13]u8, header: u8, payload: []u8, mic: Mic) PacketError!void {
            errdefer {
                std.crypto.secureZero(u8, payload);
                if (mic == .write) mic.write.* = @splat(0);
            }
            if (payload.len > Packet.max_len) return error.InvalidLength;
            return self.run(IO.packet_budget(payload.len), PacketJob{
                .engine = self,
                .packet = packet,
                .key = key,
                .nonce = nonce,
                .header = header,
                .payload = payload,
                .mic = mic,
            });
        }

        /// One operation in one masked section. A job stages its data while
        /// the engine is idle, names the words that it uses, and takes the
        /// result.
        inline fn run(self: *Self, budget: Budget, job: anytype) !void {
            const section = self.io.enter();
            defer self.io.leave(section);
            var limit: Limit = .{ .start = self.io.cycles() };
            switch (self.phase) {
                .off => return error.Unavailable,
                .running => return error.WrongContext,
                .late => {
                    limit.looks = 1;
                    if (!self.finish_late()) return error.Unavailable;
                },
                .idle => self.open_clock(),
            }
            // A handler above the masked section gets `WrongContext` from here.
            @as(*volatile Phase, &self.phase).* = .running;
            defer if (self.phase == .running) {
                self.phase = .idle;
            };
            if (!self.wait_idle(&limit, budget)) return error.Timeout;

            self.mask = (self.mask +% 1) | 0x8000_0000;
            defer wipe(job.words());
            const chains = job.stage();
            self.io.clear_faults();
            self.io.enable_scatter_gather();
            self.io.set_addresses(self.io.address(chains.fetch), self.io.address(chains.push));
            self.io.barrier();
            if (limit.passed(self.io, budget, self.io.cycles())) return error.Timeout;
            self.io.start();
            if (!self.wait_idle(&limit, budget)) {
                self.late = job.words();
                self.phase = .late;
                return error.Timeout;
            }
            // Before the wipe too, which the engine's writes must not follow.
            self.io.barrier();
            if (self.io.faulted()) return error.EngineFault;
            return job.finish();
        }

        const BlockJob = struct {
            engine: *Self,
            key: *const Block,
            input: *const Block,
            output: *Block,

            inline fn words(job: BlockJob) []u32 {
                return @as(*[12]u32, @ptrCast(&job.engine.data));
            }

            inline fn stage(job: BlockJob) Chains {
                load(&job.engine.data.key, job.key);
                load(&job.engine.data.input, job.input);
                return .{ .fetch = &job.engine.fetch[0], .push = &job.engine.push };
            }

            inline fn finish(job: BlockJob) Error!void {
                const output = &job.engine.data.output;
                // The last wipe is still there, so the engine wrote nothing.
                if (output[0] | output[1] | output[2] | output[3] == 0) return error.EngineFault;
                store(job.output, output);
            }
        };

        const PacketJob = struct {
            engine: *Self,
            packet: *Packet,
            key: *const Block,
            nonce: *const [13]u8,
            header: u8,
            payload: []u8,
            mic: Mic,

            /// In place of the result until the engine writes it. For a
            /// decryption it is a wrong MIC.
            const unwritten = 0xffff_ffff;

            inline fn words(job: PacketJob) []u32 {
                return job.packet.data.used(job.payload.len);
            }

            inline fn stage(job: PacketJob) Chains {
                const packet = job.packet;
                const data = &packet.data;
                const len: u32 = @intCast(job.payload.len);
                packet.mode = ccm_encrypt | @as(u32, @intFromBool(job.mic == .check));
                load(&data.key, job.key);
                // B0: flags for additional data, a MIC of 4 bytes and a length
                // of 2 bytes, then the nonce and the length. Both lengths are
                // big-endian and below 256.
                data.first = .{
                    0x49 | word(job.nonce[0..4]) << 8,
                    word(job.nonce[3..7]),
                    word(job.nonce[7..11]),
                    word(job.nonce[9..13]) >> 16 | len << 24,
                    1 << 8 | @as(u32, job.header) << 16,
                };
                if (job.mic == .check) data.received_mic = word(job.mic.check);
                data.result = unwritten;
                copy_in(&data.payload, job.payload);
                job.link_fetch(len);
                job.link_push(len);
                return .{ .fetch = &packet.fetch[0], .push = &packet.push[0] };
            }

            /// The mask, the mode, the key, the first blocks, then the payload
            /// if there is any and the received MIC for decryption.
            fn link_fetch(job: PacketJob, len: u32) void {
                const io = job.engine.io;
                const packet = job.packet;
                const steps = &packet.fetch;
                const after_payload = if (job.mic == .check) io.address(&steps[5]) else last;
                const after_first = if (len != 0) io.address(&steps[4]) else after_payload;
                steps.* = .{
                    job.engine.mask_step(&steps[1]),
                    .{ .address = io.address(&packet.mode), .next = io.address(&steps[2]), .length = realign | 4, .tag = tag.engine | tag.config },
                    .{ .address = io.address(&packet.data.key), .next = io.address(&steps[3]), .length = realign | 16, .tag = tag.engine | tag.config | tag.key_offset },
                    packet_input(io.address(&packet.data.first), after_first, Packet.first_len, tag.header),
                    packet_input(io.address(&packet.data.payload), after_payload, len, 0),
                    packet_input(io.address(&packet.data.received_mic), last, 4, 0),
                };
            }

            /// The engine gives back whole blocks: the first ones as they
            /// were, the payload, and the MIC.
            fn link_push(job: PacketJob, len: u32) void {
                const io = job.engine.io;
                const packet = job.packet;
                const steps = &packet.push;
                const mic = io.address(&steps[3]);
                const after_payload = if (pad(len) != 0) io.address(&steps[2]) else mic;
                const after_first = if (len != 0) io.address(&steps[1]) else mic;
                steps.* = .{
                    .{ .address = 0, .next = after_first, .length = discard | 32, .tag = 0 },
                    .{ .address = io.address(&packet.data.payload), .next = after_payload, .length = len, .tag = 0 },
                    .{ .address = 0, .next = mic, .length = discard | pad(len), .tag = 0 },
                    .{ .address = io.address(&packet.data.result), .next = io.address(&steps[4]), .length = 4, .tag = 0 },
                    .{ .address = 0, .next = last, .length = discard | 12, .tag = 0 },
                };
            }

            inline fn finish(job: PacketJob) PacketError!void {
                const result = job.packet.data.result;
                switch (job.mic) {
                    .check => if (result != 0) return error.AuthenticationFailed,
                    .write => |mic| {
                        // A MIC can have this value, but then the payload has changed.
                        if (result == unwritten and std.mem.eql(u8, job.payload, std.mem.sliceAsBytes(&job.packet.data.payload)[0..job.payload.len]))
                            return error.EngineFault;
                        @as(*align(1) u32, @ptrCast(mic)).* = result;
                    },
                }
                copy_out(job.payload, &job.packet.data.payload);
            }
        };

        /// No operation is running, also not a late one.
        pub fn quiet(self: *Self) bool {
            const section = self.io.enter();
            defer self.io.leave(section);
            return switch (self.phase) {
                .off, .idle => true,
                .running => false,
                .late => self.finish_late(),
            };
        }

        fn mask_step(self: *Self, next: *const Descriptor) Descriptor {
            return .{ .address = self.io.address(&self.mask), .next = self.io.address(next), .length = realign | 4, .tag = tag.engine | tag.config | tag.mask_offset };
        }

        fn open_clock(self: *Self) void {
            self.io.open_clock();
            self.io.clock_barrier();
        }

        /// One look at an operation that missed its limit.
        fn finish_late(self: *Self) bool {
            self.open_clock();
            if (self.io.busy()) return false;
            self.io.barrier();
            wipe(self.late);
            self.phase = .idle;
            return true;
        }

        /// The limit is sampled before the look, so an engine that is idle at
        /// the last look counts. Inline, since the calls would make a look
        /// longer than the bound on its cost.
        inline fn wait_idle(self: *Self, limit: *Limit, budget: Budget) bool {
            while (true) {
                limit.looks += 1;
                const now = self.io.cycles();
                if (!self.io.busy()) return true;
                if (limit.passed(self.io, budget, now)) return false;
            }
        }
    };
}

/// A descriptor for data of a packet, padded to whole blocks by the engine.
fn packet_input(address: u32, next: u32, len: u32, kind: u32) Descriptor {
    return .{
        .address = address,
        .next = next,
        .length = realign | len,
        .tag = tag.engine | kind | tag.padding(len) | @as(u32, if (next == last) tag.final else 0),
    };
}

fn wipe(words: []u32) void {
    for (words) |*out| @as(*volatile u32, out).* = 0;
}

// Whole words, since a byte loop would be a large part of the block's time.
// ReleaseSmall makes one out of `@bitCast` between a word and its bytes.
fn word(bytes: *const [4]u8) u32 {
    return @as(*align(1) const u32, @ptrCast(bytes)).*;
}

fn load(words: *[4]u32, bytes: *const Block) void {
    inline for (words, 0..) |*out, i| out.* = word(bytes[4 * i ..][0..4]);
}

fn store(bytes: *Block, words: *const [4]u32) void {
    inline for (words, 0..) |value, i| @as(*align(1) u32, @ptrCast(bytes[4 * i ..][0..4])).* = value;
}

// Volatile, since the compiler makes a call of memcpy out of a plain loop, and
// that one copies single bytes in ReleaseSmall.
fn copy_in(words: []volatile u32, bytes: []const u8) void {
    const whole = bytes.len / 4;
    for (words[0..whole], 0..) |*out, i| out.* = word(bytes[4 * i ..][0..4]);
    if (bytes.len % 4 == 0) return;
    var rest: u32 = 0;
    for (bytes[4 * whole ..], 0..) |byte, i| rest |= @as(u32, byte) << @intCast(8 * i);
    words[whole] = rest;
}

fn copy_out(bytes: []u8, words: []const volatile u32) void {
    const whole = bytes.len / 4;
    for (words[0..whole], 0..) |*value, i| @as(*align(1) u32, @ptrCast(bytes[4 * i ..][0..4])).* = value.*;
    if (bytes.len % 4 == 0) return;
    const rest = words[whole];
    for (bytes[4 * whole ..], 0..) |*byte, i| byte.* = @truncate(rest >> @intCast(8 * i));
}
