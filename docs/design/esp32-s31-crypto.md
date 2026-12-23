# ESP32-S31 crypto accelerators

Expose CPU-fed AES, SHA and affine ECC on S31 through the existing C6/H2 HAL
drivers. Add the S31 HAL exports and bind the generated registers through the
S31 port patch. TRM sections refer to the [ESP32-S31 TRM Pre-release v0.2][trm].
IDF references use [ESP-IDF v6.1.1][idf] and its ESP32-S31 headers.

## Driver contracts

Use the existing entry points as the contract for argument validation, ownership,
interrupt masking, errors, and when output becomes visible.

- [AES][aes] keeps `crypt` and its software chaining for ECB, CBC, OFB, CTR, CFB8
  and CFB128. The existing critical section also covers the CPU block polls.
- [SHA][sha] keeps `hash` for SHA-1/224/256 and `sha256_block` for compression.
  Keep the existing critical section and state and digest publication rules.
- [ECC][ecc] keeps `verify`, `multiply` and `multiply_constant_latency` for P-192
  and P-256. Reuse `calculate`'s short claim, `Busy` on contention, and polling
  with interrupts enabled.

As in the existing drivers, callers must invoke these entries from a foreground
context. S31 uses the HAL's `primary_guard.require_primary` for core-0 ownership.

Keep the existing reset cleanup on return, including when a poll returns
`Timeout`. The S31 cleanup touches only the engine's leaf reset and leaves its
clocks open. AES still clears the key registers. ECC operand cleanup is below.

## Clocks and resets

Each driver has one private S31 enable step on every call that reaches hardware,
as in the existing drivers. Under the [shared-register guard](esp-shared-registers.md),
open the common SYS and SEC gates (bits 0 and 2 of `HP_SYS_CLKRST.CRYPTO_CTRL0`),
open the leaf gate, and select XTAL with `CRYPTO_CLK_SRC_SEL[21:20] = 0`. Release
the dependency resets and pulse the engine's leaf reset before accelerator MMIO.
For ECC, power the operand SRAM before pulsing reset. Keep the gates open once
enabled. The three drivers are the only HAL users of these fields.

All reset bits listed below are in `CRYPTO_CTRL0`. Clear the dependency bits
including when inherited asserted, and pulse the leaf by setting then clearing
its bit. Guard both setup and exit reset writes. Sources are TRM §§13.3,
14.4.4–14.4.5, 15.6.3 and 17.3, and IDF `hp_sys_clkrst_reg.h`,
`sec_ll_crypto_clk_src_sel` and the three `*_ll_reset_register` functions.

| Engine | Leaf gate | Leaf reset | Dependency resets to clear |
| --- | --- | --- | --- |
| AES | 4 | 5 | Crypto (1), DS (11) |
| SHA | 6 | 7 | Crypto (1), DS (11), HMAC (15), ECDSA (17) |
| ECC | 12 | 13 | Crypto (1), ECDSA (17) |

## CPU register bindings

Use the AES CPU trigger, little-endian key and block words, and `STATE == 0`.
Select the raw-key CPU path. Use the SHA CPU START/CONTINUE registers and poll
`BUSY == 0`. Bind the SHA-1/224/256 H and M windows to `SHA_2_SM_3_{H,M}_MEM`.
Keep little-endian message and digest words and the byte swap at the numerical
`sha256_block` boundary. Sources are TRM §§13.4–13.5 and 17.3–17.4,
IDF `aes_ll.h`, `sha_ll.h` and the digest copy in
`psa_crypto_driver_esp_sha256.c`. Set each engine's `FREE` bit to zero after
setup reset, so another peripheral cannot take the engine while one operation
runs (TRM §§13.4, 14.4.4 and 17.3).

The bit does not hold the engine between the operations of one call. As on the
C6 and H2, the application must not run a peripheral that shares the engine
during a driver call: RSA_DS for AES, RSA_DS, HMAC and ECDSA_DS for SHA, and
ECDSA_DS for ECC. The HAL has no driver for these peripherals on S31.

### ECC SRAM and operands

With the gates open, first clear `LP_EN` (bit 2) in `HP_SYS.ECC_MEM_LP_CTRL`,
then set the force-control bit (3). Leave SRAM powered after each call.
Sources are IDF `hp_system_reg.h`
and `ecc_ll_power_up` in `ecc_ll.h`.

Mode 2 writes PX and PY and reports verification in `VERIFICATION_RESULT`.
Mode 3 writes K, PX and PY. On successful verification, hardware replaces PX
and PY with the affine result and fills QX, QY and QZ with the Jacobian result.
Use six words on P-192 and eight on P-256, least significant word first. Bind
`multiply_constant_latency` to the S31 `SECURITY_MODE` field for mode 3.
Sources are TRM §§14.3.3–14.4.3 and IDF `ecc_ll.h`.

Keep ECC completion interrupt delivery disabled and poll `CALC_DONE_INT_RAW`.
Clear the done latch by W1C before launch and after consuming the result. Zero the used
words in PX and PY for mode 2, and K, PX, PY, QX, QY and QZ for mode 3 while
SRAM is powered. On timeout, pulse the leaf reset before scrubbing. Keep the
existing ECC exit reset assertion. TRM §§14.4.5 and 14.5 describe reset and the
done latch. Operand SRAM is scrubbed by writes.

## Poll limits

Use the existing driver limits on S31: 100,000 polls per AES transform or SHA
compression and 10,000,000 per ECC operation. At the slowest and fastest setups
the [S31 clock HAL][clocks] offers, the self-tests report the maximum polls used
for each of verify, multiply and secured multiply on both curves, one AES transform
and one SHA compression. Raise any limit below ten times the largest observed
count it covers.

Self-tests print divider and fuse settings, maxima and limits. Other settings are
unqualified. AES and SHA poll with interrupts masked as in the existing drivers.
Self-tests report the cycles of whole calls with interrupts masked, including one
timeout, with transform or compression counts. They count from just after the mask
to just before the restore. Intervals grow with input length.

## Board checks

Add and run `waveshare_esp32_s31_zero_selftest_aes`,
`waveshare_esp32_s31_zero_selftest_sha` and `waveshare_esp32_s31_zero_selftest_ecc`.
Use SP 800-38A Appendix F for all six AES modes, including the existing direction
and aliasing cases. Use `std.crypto` for direct references where available
(AES block and CTR, SHA digests and P-256). Keep the existing SHA padding and
interleaving, P-192 known answers, and ECC scalar and coordinate rejection cases.
Run the P-192 known answer through `multiply_constant_latency` on S31 as well.
Force a poll timeout and rerun a known answer under the driver's output contract.

[aes]: ../../port/espressif/esp/src/hal/aes.zig
[sha]: ../../port/espressif/esp/src/hal/sha.zig
[ecc]: ../../port/espressif/esp/src/hal/ecc.zig
[clocks]: ../../port/espressif/esp/src/hal/clocks/esp32_s31.zig
[trm]: https://documentation.espressif.com/esp32-s31_technical_reference_manual_en.pdf
[idf]: https://github.com/espressif/esp-idf/tree/v6.1.1
