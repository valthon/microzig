// The updater on the chip: step 0 of the Sequence, the hardware behind update.h, and how a
// run ends. docs/design/ch32v203-uf2-loader-update.md has the rules.

#include "update.h"

#include "../flash.h"
#include "../hardware.h"
#include "update_payload.h"

#define R16_BKP_DATAR8      REG(0x40006C20)

// CH32FV2x_V3xRM §2.4.1, §2.4.2
#define R32_PWR_CSR         REG(0x40007004)
#define PWR_PVDE            (1u << 4)
#define PWR_PLS_MASK        (7u << 5)
#define PWR_PLS_100         (4u << 5)
#define PWR_PVDO            (1u << 2)

#define R16_ESIG_FLACAP     REG16(0x1FFFF7E0)
#define R32_CHIP_ID         REG(0x1FFFF704)
#define R32_FLASH_OBR       REG(0x4002201C)
#define R32_FLASH_WPR       REG(0x40022020)

// The first reading waits this long after PVDE, and its two reads lie this far apart.
#define PVD_SETTLE_MS       10u
#define PVD_READ_GAP_MS     1u

extern const uint32_t update_payload[];
extern const uint32_t update_payload_end[];
extern const uint32_t update_stub[];

// The updater runs at HSI 8 MHz. update_trap reads it too.
const uint32_t flash_reset_kilopolls = FLASH_RESET_KILOPOLLS_UPDATER;

// Read by update_trap and update_main: a stop under it waits for the IWDG. Each entry sets it before any C code runs;
// nothing in the updater's RAM is zeroed or copied.
volatile uint32_t update_guarded;

static uint32_t pvde_at;
static bool pvd_settled;

static void wait_ticks(uint32_t start, uint32_t ticks) {
    while (R32_STK_CNTL - start < ticks) {}
}

bool update_supply_ok(void) {
    if (!pvd_settled) {
        wait_ticks(pvde_at, PVD_SETTLE_MS * BOOT_TICKS_PER_MS);
        pvd_settled = true;
    }
    bool low = R32_PWR_CSR & PWR_PVDO;
    wait_ticks(R32_STK_CNTL, PVD_READ_GAP_MS * BOOT_TICKS_PER_MS);
    if (R32_PWR_CSR & PWR_PVDO)
        low = true;
    return !low;
}

uint32_t update_feed(void) {
    watchdog_feed();
    return R32_STK_CNTL;
}

uint32_t update_resumes(void) {
    return R16_BKP_DATAR8 & 0xffff;
}

void update_set_resumes(uint32_t count) {
    R16_BKP_DATAR8 = count;
}

void update_resume_setup(void) {
    // As boot.c: disable the tamper input alone first, then clear its flags (RM §4.3).
    R32_BKP_TPCTLR &= ~1u;
    R32_BKP_TPCSR = 3;
    R32_RCC_RSTSCKR |= RMVF;
    R32_RCC_RSTSCKR &= ~RMVF;
}

void update_guard(bool guarded) {
    update_guarded = guarded;
}

__attribute__((noreturn)) void update_main(enum update_entry entry) {
    // boot.c:start_image stops SysTick and the PWR and BKP clocks before it jumps.
    R32_STK_CTLR = STK_RUN;
    R32_RCC_APB1PCENR |= APB1_BKP_PWR;
    R32_PWR_CTLR |= PWR_DBP;
    R32_PWR_CTLR = (R32_PWR_CTLR & ~PWR_PLS_MASK) | PWR_PLS_100 | PWR_PVDE;
    pvde_at = R32_STK_CNTL;
    pvd_settled = false;

    const struct update_board board = {
        .flash_kib = R16_ESIG_FLACAP,
        .chip_id = R32_CHIP_ID,
        .obr = R32_FLASH_OBR,
        .wpr = R32_FLASH_WPR,
    };
    const struct update_image image = {
        .installed = (const uint32_t *)FLASH_BASE,
        .payload = update_payload,
        .payload_size = (uint32_t)(update_payload_end - update_payload) * 4,
        .payload_crc = UPDATE_PAYLOAD_CRC,
        .stub = update_stub,
    };
    enum update_end end = update_run(entry, &board, &image);
    if (end == UPDATE_RESET || (end == UPDATE_STOP && !update_guarded))
        flash_reset();
    // A stop under the IWDG, or the limit with the IWDG off.
    while (1) {}
}
