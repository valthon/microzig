//! One SHA-256 compression using the nRF52840 HASH engine and DIN DMA.
const std = @import("std");
const core = @import("core.zig");

pub fn Engine(comptime Driver: type) type {
    return struct {
        const bus = Driver.bus;

        pub fn block(state: *[8]u32, input: *const [64]u8) core.Error!void {
            // Keep DMA's source alive through the fault reset and power-down.
            var staging: [64]u8 align(4) = undefined;
            defer std.crypto.secureZero(u8, &staging);
            return Driver.call(.hash, compress, .{ state, input, &staging });
        }

        fn compress(ctx: Driver.CallContext, state: *[8]u32, input: *const [64]u8, staging: *align(4) [64]u8) core.Error!void {
            // nRF52840 PS, CRYPTOCELL, Direct memory access: DMA reaches SRAM.
            staging.* = input.*;

            bus.write(.crypto_mode, 0, 7); // SVD CRYPTO_CTL.MODE.HashActive.
            bus.write(.hash_mode, 0, 2); // SVD HASH_CONTROL.MODE.SHA256.
            bus.write(.hash_endian, 0, 1);
            bus.write(.hash_pad, 0, 0);
            bus.write(.hash_pad_auto, 0, 0);
            bus.write(.hash_len_lo, 0, 0);
            bus.write(.hash_len_hi, 0, 0);
            bus.write(.hash_init_state, 0, 1);
            // The HASH IV registers must be written from H[7] to H[0]
            // (TF-M cc3xx_hash.c, set_hash_h).
            var i = state.len;
            while (i != 0) {
                i -= 1;
                bus.write(.hash_h, i, state[i]);
            }
            bus.write(.hash_init_state, 0, 0);
            bus.write(.icr, 0, core.dma_done | core.dma_error);
            bus.write(.din_source, 0, bus.dma_source(staging));
            bus.write(.din_size, 0, staging.len);
            try ctx.wait_opcode(dma_done);
            try ctx.wait_opcode(hash_done);
            var result: [8]u32 = undefined;
            for (&result, 0..) |*word, index| {
                word.* = bus.read(.hash_h, index);
            }
            state.* = result;
        }

        fn dma_done() core.Poll {
            const irr = bus.read(.irr, 0);
            if (irr & core.dma_error != 0) return .fault;
            return if (irr & core.dma_done != 0) .ready else .pending;
        }

        fn hash_done() core.Poll {
            const busy = bus.read(.hash_busy, 0) & 1 != 0;
            if (bus.read(.irr, 0) & core.dma_error != 0) return .fault;
            return if (busy) .pending else .ready;
        }
    };
}
