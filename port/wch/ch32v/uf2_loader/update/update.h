#ifndef UPDATE_H
#define UPDATE_H

// The updater that rewrites the loader in place. docs/design/ch32v203-uf2-loader-update.md has
// the sequence and the refuse table.

#include <stdbool.h>
#include <stdint.h>

#include "../flash.h"

#define LOADER_PAGES        (LOADER_SIZE / PAGE_SIZE)
#define LOADER_WORDS        (LOADER_SIZE / 4)

// Each flash operation ends within FLASH_BUDGET_MS, 16 s, of the IWDG feed before it: SysTick
// at HCLK/8 from HSI 8 MHz counts 1000 per ms.
#define UPDATE_DEADLINE_TICKS   (FLASH_BUDGET_MS * 1000u)
#define UPDATE_RESUME_LIMIT     7u
#define UPDATE_ATTEMPTS         3u

// What update_check reads from the chip.
struct update_board {
    uint32_t flash_kib;     // ESIG_FLACAP
    uint32_t chip_id;       // 0x1FFFF704
    uint32_t obr;           // FLASH_OBR
    uint32_t wpr;           // FLASH_WPR
};

// The updater's own data. `installed` is the loader's 8 KiB as flash holds it.
struct update_image {
    const uint32_t *installed;
    const uint32_t *payload;
    uint32_t payload_size;
    uint32_t payload_crc;
    const uint32_t *stub;
};

// The rows of the refuse table, in order, then the two outcomes that write.
enum update_verdict {
    UPDATE_REFUSE_FLASH_SIZE,
    UPDATE_REFUSE_CHIP,
    UPDATE_REFUSE_OPTION_BYTES,
    UPDATE_REFUSE_HARDWARE_WATCHDOG,
    UPDATE_REFUSE_READ_PROTECTION,
    UPDATE_REFUSE_WRITE_PROTECTION,
    UPDATE_REFUSE_PAYLOAD,
    UPDATE_REFUSE_INSTALLED,
    UPDATE_EQUAL,
    UPDATE_GO,
};

enum update_verdict update_check(const struct update_board *board, const struct update_image *image);

uint32_t update_crc32(const uint32_t *data, uint32_t size);

enum update_entry {
    UPDATE_START,
    UPDATE_RESUME,
};

enum update_end {
    // Finish or refuse: the first page is erased; a software reset follows.
    UPDATE_RESET,
    // A failed attempt or a low supply: wait for the IWDG, or reset at once without it.
    UPDATE_STOP,
    // Seven counted resumes: write nothing and wait, the IWDG off.
    UPDATE_LIMIT,
};

enum update_end update_run(enum update_entry entry, const struct update_board *board, const struct update_image *image);

// Provided by hw.c, and by the host tests.

// The PVD at PLS 100 reads above its level.
bool update_supply_ok(void);
// Feeds the IWDG and returns SysTick, from which the next operation's deadline counts.
uint32_t update_feed(void);
uint32_t update_resumes(void);
void update_set_resumes(uint32_t count);
// Clears and disables the tamper input and clears the reset flags, as boot.c does.
void update_resume_setup(void);
// Whether a stop waits for the IWDG.
void update_guard(bool guarded);

#endif
