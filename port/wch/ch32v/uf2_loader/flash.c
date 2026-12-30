// Flash programming and the watchdog start, shared by the loader and its updater.
// docs/design/ch32v203-uf2-loader-update.md has the rules for the deadline.

#include "flash.h"
#include "hardware.h"

// CH32FV2x_V3xRM §32.4.3, §32.4.4
#define STATR_BSY       (1u << 0)
#define STATR_WRBSY     (1u << 1)
#define STATR_WRPRTERR  (1u << 4)
#define STATR_EOP       (1u << 5)
#define CTLR_STRT       (1u << 6)
#define CTLR_LOCK       (1u << 7)
#define CTLR_FLOCK      (1u << 15)
#define CTLR_FTPG       (1u << 16)
#define CTLR_FTER       (1u << 17)
#define CTLR_PGSTRT     (1u << 21)
#define KEY1            0x45670123u
#define KEY2            0xcdef89abu

static bool watchdog_wait(uint32_t mask, bool lsi) {
    uint32_t start = io_read32(&R32_STK_CNTL);
    while (io_read32(&R32_STK_CNTL) - start < 10 * BOOT_TICKS_PER_MS) {
        if ((io_read16(&R16_IWDG_STATR) & mask) == 0 && (!lsi || (io_read32(&R32_RCC_RSTSCKR) & LSIRDY)))
            return true;
    }
    return false;
}

// Longest timeout: 4096 counts of LSI/256. The order is that of src/hals/watchdog.zig.
bool watchdog_start(void) {
    for (int attempt = 0; attempt < 10; attempt++) {
        io_write32(&R32_RCC_RSTSCKR, io_read32(&R32_RCC_RSTSCKR) | LSION);
        if (!watchdog_wait(3, true))
            continue;
        io_write16(&R16_IWDG_CTLR, 0x5555);
        io_write16(&R16_IWDG_PSCR, 6);
        io_write16(&R16_IWDG_RLDR, 0xfff);
        if (!watchdog_wait(3, false))
            continue;
        if ((io_read16(&R16_IWDG_PSCR) & 7) != 6 || (io_read16(&R16_IWDG_RLDR) & 0xfff) != 0xfff)
            continue;
        io_write16(&R16_IWDG_CTLR, 0xaaaa);
        io_write16(&R16_IWDG_CTLR, 0xcccc);
        return true;
    }
    return false;
}

volatile bool flash_launched;

static bool flash_idle(void) {
    uint32_t status = io_read32(&R32_FLASH_STATR);
    return (status & (STATR_BSY | STATR_WRBSY)) == 0 && (!flash_launched || (status & (STATR_EOP | STATR_WRPRTERR)));
}

// False once the deadline has passed with `mask` still set in FLASH_STATR.
static bool flash_wait(uint32_t mask, uint32_t start, uint32_t ticks) {
    while (io_read32(&R32_FLASH_STATR) & mask) {
        if (ticks != 0 && io_read32(&R32_STK_CNTL) - start >= ticks)
            return false;
    }
    return true;
}

// Waits for the controller to be idle, as flash_wait_idle, under the operation's deadline. A
// command launched here has then ended.
static bool flash_settle(uint32_t start, uint32_t ticks) {
    while (!flash_idle()) {
        if (ticks != 0 && io_read32(&R32_STK_CNTL) - start >= ticks)
            return false;
    }
    flash_launched = false;
    return true;
}

static void flash_launch(uint32_t control) {
    // Set first, so that update_trap sees it from the launch on.
    flash_launched = true;
    io_write32(&R32_FLASH_CTLR, control);
}

// The steps before an erase or a program (RM §32.5.6 and §32.5.7, steps 1 to 3), with the wait
// for an idle controller first: it takes no register write while BSY is set (RM §32.5.3 note),
// and an earlier operation that reached its deadline may still be running.
static bool flash_begin(uint32_t start, uint32_t ticks) {
    if (!flash_settle(start, ticks))
        return false;
    if (io_read32(&R32_FLASH_CTLR) & CTLR_LOCK) {
        io_write32(&R32_FLASH_KEYR, KEY1);
        io_write32(&R32_FLASH_KEYR, KEY2);
    }
    if (io_read32(&R32_FLASH_CTLR) & CTLR_FLOCK) {
        io_write32(&R32_FLASH_MODEKEYR, KEY1);
        io_write32(&R32_FLASH_MODEKEYR, KEY2);
    }
    // Stale end and write protection flags, write 1 to clear.
    io_write32(&R32_FLASH_STATR, STATR_EOP | STATR_WRPRTERR);
    return true;
}

// An operation that reached its deadline returns before this, and leaves the controller
// unlocked for the next attempt's BSY wait.
static void flash_lock(void) {
    io_write32(&R32_FLASH_CTLR, CTLR_FLOCK | CTLR_LOCK);
}

bool flash_erase(uint32_t address, uint32_t start, uint32_t ticks) {
    if (!flash_begin(start, ticks))
        return false;
    io_write32(&R32_FLASH_CTLR, CTLR_FTER);
    io_write32(&R32_FLASH_ADDR, address);
    flash_launch(CTLR_FTER | CTLR_STRT);
    // BSY alone could end this wait before it shows; the terminal flag cannot.
    if (!flash_settle(start, ticks))
        return false;
    flash_lock();
    for (uint32_t i = 0; i < PAGE_WORDS; i++)
        if (io_read32(&((volatile uint32_t *)(uintptr_t)address)[i]) != ERASED_WORD)
            return false;
    return true;
}

bool flash_program(uint32_t address, const uint32_t *data, uint32_t start, uint32_t ticks) {
    if (!flash_begin(start, ticks))
        return false;
    io_write32(&R32_FLASH_CTLR, CTLR_FTPG);
    // Both callers lie in the zero-wait area and keep running.
    for (uint32_t i = 0; i < PAGE_WORDS; i++) {
        io_write32(&((volatile uint32_t *)(uintptr_t)address)[i], data[i]);
        if (!flash_wait(STATR_WRBSY, start, ticks))
            return false;
    }
    flash_launch(CTLR_FTPG | CTLR_PGSTRT);
    if (!flash_settle(start, ticks))
        return false;
    flash_lock();
    return flash_matches(address, data);
}

bool flash_wait_idle(uint32_t kilopolls) {
    for (uint32_t k = 0; k < kilopolls; k++)
        for (uint32_t i = 0; i < 1024; i++)
            if (flash_idle())
                return true;
    return false;
}

#ifndef HOST_IO
void flash_reset(void) {
    __asm__ volatile("csrci mstatus, 8" ::: "memory");
    flash_wait_idle(flash_reset_kilopolls);
    R32_PFIC_CFGR = 0xbeef0080;
    while (1) {}
}
#endif

bool flash_matches(uint32_t address, const uint32_t *data) {
    for (uint32_t i = 0; i < PAGE_WORDS; i++)
        if (io_read32(&((volatile uint32_t *)(uintptr_t)address)[i]) != data[i])
            return false;
    return true;
}
