// Decides after each reset between the loader and the image, and starts the image
// under the independent watchdog. docs/design/ch32v203-uf2-loader.md has the rules.

#include "hardware.h"
#include "upload.h"

#define TAP_WAIT_MS 500

// The image runs from the alias of flash at address 0, like one without a loader.
#define IMAGE_START LOADER_SIZE

static void clear_reset_flags(void) {
    R32_RCC_RSTSCKR |= RMVF;
    R32_RCC_RSTSCKR &= ~RMVF;
}

static bool watchdog_wait(uint32_t mask, bool lsi) {
    uint32_t start = R32_STK_CNTL;
    while (R32_STK_CNTL - start < 10 * BOOT_TICKS_PER_MS) {
        if ((R16_IWDG_STATR & mask) == 0 && (!lsi || (R32_RCC_RSTSCKR & LSIRDY)))
            return true;
    }
    return false;
}

// Longest timeout: 4096 counts of LSI/256. The order is that of src/hals/watchdog.zig.
static bool watchdog_start(void) {
    for (int attempt = 0; attempt < 10; attempt++) {
        R32_RCC_RSTSCKR |= LSION;
        if (!watchdog_wait(3, true))
            continue;
        R16_IWDG_CTLR = 0x5555;
        R16_IWDG_PSCR = 6;
        R16_IWDG_RLDR = 0xfff;
        if (!watchdog_wait(3, false))
            continue;
        if ((R16_IWDG_PSCR & 7) != 6 || (R16_IWDG_RLDR & 0xfff) != 0xfff)
            continue;
        watchdog_feed();
        R16_IWDG_CTLR = 0xcccc;
        return true;
    }
    return false;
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

static void flash_unlock(void) {
    R32_FLASH_KEYR = 0x45670123;
    R32_FLASH_KEYR = 0xcdef89ab;
    R32_FLASH_MODEKEYR = 0x45670123;
    R32_FLASH_MODEKEYR = 0xcdef89ab;
    // Stale end and write protection flags, write 1 to clear.
    R32_FLASH_STATR = (1 << 5) | (1 << 4);
}

static void flash_lock(void) {
    R32_FLASH_CTLR = (1 << 15) | (1 << 7);
}

// A flash controller that stays busy ends in the watchdog reset.
bool flash_erase(uint32_t address) {
    flash_unlock();
    R32_FLASH_CTLR = 1 << 17;
    R32_FLASH_ADDR = address;
    R32_FLASH_CTLR = (1 << 17) | (1 << 6);
    while (R32_FLASH_STATR & 1) {}
    flash_lock();
    for (uint32_t i = 0; i < PAGE_WORDS; i++)
        if (((volatile uint32_t *)address)[i] != ERASED_WORD)
            return false;
    return true;
}

bool flash_program(uint32_t address, const uint32_t *data) {
    flash_unlock();
    R32_FLASH_CTLR = 1 << 16;
    // The loader lies in the zero-wait area and keeps running.
    for (uint32_t i = 0; i < PAGE_WORDS; i++) {
        ((volatile uint32_t *)address)[i] = data[i];
        while (R32_FLASH_STATR & 2) {}
    }
    R32_FLASH_CTLR = (1 << 16) | (1 << 21);
    while (R32_FLASH_STATR & 1) {}
    flash_lock();
    return flash_matches(address, data);
}

bool flash_matches(uint32_t address, const uint32_t *data) {
    for (uint32_t i = 0; i < PAGE_WORDS; i++)
        if (((volatile uint32_t *)address)[i] != data[i])
            return false;
    return true;
}
