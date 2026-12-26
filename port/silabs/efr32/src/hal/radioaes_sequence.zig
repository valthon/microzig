//! Descriptors, phases and limits of one AES-128 block on RADIOAES. See
//! docs/design/efr32mg24-crypto.md.

pub const Error = error{ Unavailable, WrongContext, Timeout, EngineFault };
pub const InitError = error{ WrongContext, Unavailable };
pub const Block = [16]u8;

/// One step of the engine's DMA. `next` is an address, or `last`. Layout and
/// tags are those of sli_aes_crypt_ecb_radio in the SDK's
/// sli_protocol_crypto_radioaes.c.
pub const Descriptor = extern struct { address: u32, next: u32, length: u32, tag: u32 };
const last = 1;

const tag = struct {
    const engine = 1;
    const config = 1 << 4;
    const final = 1 << 5;
    /// Places in the configuration.
    const key_offset = 8 << 8;
    const mask_offset = 104 << 8;
};
const realign = 1 << 29;
/// ECB, encrypt, 128-bit key.
const ecb_encrypt = 1 << 8;

/// `IO` binds the registers. `IO.looks` is the most looks at STATUS that one
/// call takes, which bounds it while the cycle counter stands still.
pub fn Engine(comptime IO: type) type {
    return struct {
        const Self = @This();
        const Phase = enum { off, idle, block, late };

        io: IO,
        phase: Phase = .off,
        fetch: [4]Descriptor = undefined,
        push: Descriptor = undefined,
        mask: u32 = 0,
        mode: u32 = ecb_encrypt,
        key: [4]u32 = @splat(0),
        input: [4]u32 = @splat(0),
        output: [4]u32 = @splat(0),

        const Limit = struct {
            start: u32,
            looks: usize = 0,

            inline fn passed(self: *const Limit, io: IO, now: u32) bool {
                return self.looks >= IO.looks or io.expired(now -% self.start);
            }
        };

        pub fn init(self: *Self, seed: u32) InitError!void {
            const section = self.io.enter();
            defer self.io.leave(section);
            switch (self.phase) {
                .block => return error.WrongContext,
                .late => if (!self.finish_late()) return error.Unavailable,
                .off, .idle => {},
            }
            const io = self.io;
            self.fetch = .{
                .{ .address = io.address(&self.mask), .next = io.address(&self.fetch[1]), .length = realign | 4, .tag = tag.engine | tag.config | tag.mask_offset },
                .{ .address = io.address(&self.key), .next = io.address(&self.fetch[2]), .length = 16, .tag = tag.engine | tag.config | tag.key_offset },
                .{ .address = io.address(&self.mode), .next = io.address(&self.fetch[3]), .length = 4, .tag = tag.engine | tag.config },
                .{ .address = io.address(&self.input), .next = last, .length = 16, .tag = tag.engine | tag.final },
            };
            self.push = .{ .address = io.address(&self.output), .next = last, .length = 16, .tag = tag.engine | tag.final };
            self.mode = ecb_encrypt;
            self.mask = seed;
            self.phase = .idle;
        }

        pub fn encrypt(self: *Self, key: *const Block, input: *const Block, output: *Block) Error!void {
            const section = self.io.enter();
            defer self.io.leave(section);
            var limit: Limit = .{ .start = self.io.cycles() };
            switch (self.phase) {
                .off => return error.Unavailable,
                .block => return error.WrongContext,
                .late => {
                    limit.looks = 1;
                    if (!self.finish_late()) return error.Unavailable;
                },
                .idle => self.open_clock(),
            }
            // A handler above the masked section gets `WrongContext` from here.
            @as(*volatile Phase, &self.phase).* = .block;
            defer if (self.phase == .block) {
                self.phase = .idle;
            };
            if (!self.wait_idle(&limit)) return error.Timeout;

            self.mask = (self.mask +% 1) | 0x8000_0000;
            load(&self.key, key);
            load(&self.input, input);
            defer self.wipe();
            self.io.clear_faults();
            self.io.enable_scatter_gather();
            self.io.set_addresses(self.io.address(&self.fetch), self.io.address(&self.push));
            self.io.barrier();
            if (limit.passed(self.io, self.io.cycles())) return error.Timeout;
            self.io.start();
            if (!self.wait_idle(&limit)) {
                self.phase = .late;
                return error.Timeout;
            }
            // Before the wipe too, which the engine's writes must not follow.
            self.io.barrier();
            if (self.io.faulted()) return error.EngineFault;
            // The last wipe is still there, so the engine wrote nothing.
            if (self.output[0] | self.output[1] | self.output[2] | self.output[3] == 0) return error.EngineFault;
            store(output, &self.output);
        }

        /// No block is running, also not a late one.
        pub fn quiet(self: *Self) bool {
            const section = self.io.enter();
            defer self.io.leave(section);
            return switch (self.phase) {
                .off, .idle => true,
                .block => false,
                .late => self.finish_late(),
            };
        }

        fn open_clock(self: *Self) void {
            self.io.open_clock();
            self.io.clock_barrier();
        }

        /// One look at a block that missed its limit.
        fn finish_late(self: *Self) bool {
            self.open_clock();
            if (self.io.busy()) return false;
            self.io.barrier();
            self.wipe();
            self.phase = .idle;
            return true;
        }

        /// The limit is sampled before the look, so an engine that is idle at
        /// the last look counts. Inline, since the calls would make a look
        /// longer than the bound on its cost.
        inline fn wait_idle(self: *Self, limit: *Limit) bool {
            while (true) {
                limit.looks += 1;
                const now = self.io.cycles();
                if (!self.io.busy()) return true;
                if (limit.passed(self.io, now)) return false;
            }
        }

        fn wipe(self: *Self) void {
            for ([_]*volatile [4]u32{ &self.key, &self.input, &self.output }) |words| {
                for (words) |*word| word.* = 0;
            }
        }
    };
}

// Whole words, since a byte loop would be a large part of the block's time.
// ReleaseSmall makes one out of `@bitCast` between a word and its bytes.
fn load(words: *[4]u32, bytes: *const Block) void {
    inline for (words, 0..) |*word, i| word.* = @as(*align(1) const u32, @ptrCast(bytes[4 * i ..][0..4])).*;
}

fn store(bytes: *Block, words: *const [4]u32) void {
    inline for (words, 0..) |word, i| @as(*align(1) u32, @ptrCast(bytes[4 * i ..][0..4])).* = word;
}
