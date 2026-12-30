#ifndef FLASH_H
#define FLASH_H

#include <stdbool.h>
#include <stdint.h>

#include "upload.h"

// Fast page erase and program (CH32FV2x_V3xRM §32.5.6, §32.5.7) of a page-aligned address.
// Both wait for the controller to finish what it is doing before they start, and give up
// once `ticks` SysTick counts have passed since `start`, which bounds the whole operation;
// `ticks` 0 waits without a bound. Both report whether the page reads back as intended.
bool flash_erase(uint32_t address, uint32_t start, uint32_t ticks);
bool flash_program(uint32_t address, const uint32_t data[PAGE_WORDS], uint32_t start, uint32_t ticks);
bool flash_matches(uint32_t address, const uint32_t data[PAGE_WORDS]);

// Starts the IWDG at its longest timeout. False if the LSI or the IWDG does not answer;
// the IWDG is then not started.
bool watchdog_start(void);

// The longest flash budget in the code that runs these sequences: the updater's bound on one
// operation (update.h). The loader's operations have no bound of their own.
#define FLASH_BUDGET_MS 16000u

// The reset wait's bound, in units of 1024 polls of FLASH_STATR. Each poll takes at least 3
// cycles, a load, a test and a branch, so the bound lasts at least ten flash budgets at the
// image's fastest clock: the loader's 96 MHz, the updater's 8 MHz. tests.zig checks both.
#define FLASH_RESET_KILOPOLLS_LOADER    5000000u
#define FLASH_RESET_KILOPOLLS_UPDATER   416667u

// The bound for this image, one of the two above. A word in flash, defined by each image, so
// that update_trap can read it and the emulator can shorten it.
extern const uint32_t flash_reset_kilopolls;

// A command launched here (STRT or PGSTRT) and not yet seen to end. BSY may not show yet right
// after the launch (RM §32.5.6), so the busy flags alone would let a reset through then. Each
// image clears it at entry, as nothing zeroes its RAM.
extern volatile bool flash_launched;

// Polls until the controller is idle: BSY and WRBSY clear (RM §32.4.3), and a command launched
// here has set its terminal flag, EOP or WRPRTERR. False once `kilopolls` times 1024 polls have
// found it busy; 0 polls not at all.
bool flash_wait_idle(uint32_t kilopolls);

// A software reset (PFIC_CFGR SYSRESET, RM §9.5.2.10) with interrupts off, after
// flash_wait_idle(flash_reset_kilopolls): on a CH32V203 a reset during a program or erase has
// left the chip off the bus until power was removed. A controller still busy at the bound is
// outside every time the datasheet gives, and the reset follows anyway.
__attribute__((noreturn)) void flash_reset(void);

#endif
