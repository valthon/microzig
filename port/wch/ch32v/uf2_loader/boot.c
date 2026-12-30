// Decides after each reset between the loader and the image, and starts the image
// under the independent watchdog. docs/design/ch32v203-uf2-loader.md has the rules.

#include "flash.h"
#include "hardware.h"

#define TAP_WAIT_MS 500

// The image runs from the alias of flash at address 0, like one without a loader.
#define IMAGE_START LOADER_SIZE

static void clear_reset_flags(void) {
    R32_RCC_RSTSCKR |= RMVF;
    R32_RCC_RSTSCKR &= ~RMVF;
}

__attribute__((noreturn)) static void start_image(void) {
    R32_STK_CTLR = 0;
    R32_STK_SR = 0;
    R32_STK_CNTL = 0;
    R32_STK_CNTH = 0;
    R32_PWR_CTLR &= ~PWR_DBP;
    R32_RCC_APB1PCENR &= ~APB1_BKP_PWR;
    __asm__ volatile("jr %0" : : "r"(IMAGE_START));
    __builtin_unreachable();
}

__attribute__((noreturn)) void boot(void) {
    R32_RCC_APB1PCENR |= APB1_BKP_PWR;
    R32_PWR_CTLR |= PWR_DBP;
    R32_STK_CTLR = STK_RUN;

    // A tamper event erases the backup registers and locks them. Disable the input
    // alone first: clearing TPE and TPAL together raises an event (RM §4.3).
    R32_BKP_TPCTLR &= ~1u;
    R32_BKP_TPCSR = 3;

    uint32_t request = R16_BKP_DATAR10 & 0xffff;
    uint32_t starts = R16_BKP_DATAR9 & 0xffff;
    enum boot_action action = boot_decide(*(volatile uint32_t *)IMAGE_BASE, request, starts, R32_RCC_RSTSCKR);

    R16_BKP_DATAR10 = 0;
    if (action != BOOT_IMAGE_KEEP_FLAGS)
        clear_reset_flags();
    if (action == BOOT_TAP_WAIT) {
        R16_BKP_DATAR10 = REQUEST_LOADER;
        uint32_t start = R32_STK_CNTL;
        while (R32_STK_CNTL - start < TAP_WAIT_MS * BOOT_TICKS_PER_MS) {}
        R16_BKP_DATAR10 = 0;
    }

    bool guarded = watchdog_start();
    if (action != BOOT_LOADER && guarded) {
        R16_BKP_DATAR9 = request == REQUEST_NEW_IMAGE ? 1 : starts + 1;
        start_image();
    }
    R16_BKP_DATAR9 = 0;
    usb_run();
}
