// The updater's write sequence, for both entries. docs/design/ch32v203-uf2-loader-update.md,
// Sequence, has the steps and why they come in this order.

#include "update.h"

#include "../flash.h"

static uint32_t page_address(uint32_t page) {
    return FLASH_BASE + page * PAGE_SIZE;
}

static bool erase(uint32_t address) {
    uint32_t start = update_feed();
    return flash_erase(address, start, UPDATE_DEADLINE_TICKS);
}

static bool program(uint32_t address, const uint32_t *data) {
    uint32_t start = update_feed();
    return flash_program(address, data, start, UPDATE_DEADLINE_TICKS);
}

// One of the two windows on page 0: up to three attempts of an erase and a program. The supply
// is read only before the first erase; a stop inside would leave page 0 without a loader or stub.
static bool page0_window(const uint32_t *data) {
    if (!update_supply_ok())
        return false;
    for (uint32_t attempt = 0; attempt < UPDATE_ATTEMPTS; attempt++)
        if (erase(page_address(0)) && program(page_address(0), data))
            return true;
    return false;
}

// Pages 1 to 31, one attempt each. A resume rewrites every page, and counts itself just before
// its first erase.
static bool rewrite(const uint32_t *payload, bool resume) {
    bool counted = !resume;
    for (uint32_t page = 1; page < LOADER_PAGES; page++) {
        const uint32_t *data = payload + page * PAGE_WORDS;
        if (!resume && flash_matches(page_address(page), data))
            continue;
        if (!update_supply_ok())
            return false;
        if (!counted) {
            update_set_resumes(update_resumes() + 1);
            counted = true;
        }
        if (!erase(page_address(page)))
            return false;
        if (!update_supply_ok() || !program(page_address(page), data))
            return false;
    }
    return true;
}

// Finish and refuse: the first page erased, the image area empty for the loader in page 0.
// A failed erase is ignored, since the reset follows either way.
static enum update_end finish(void) {
    update_set_resumes(0);
    if (!update_supply_ok())
        return UPDATE_STOP;
    erase(IMAGE_BASE);
    return UPDATE_RESET;
}

enum update_end update_run(enum update_entry entry, const struct update_board *board, const struct update_image *image) {
    bool resume = entry == UPDATE_RESUME;
    if (resume) {
        // Only the stub jumps here, but a torn first page may too.
        if (!flash_matches(page_address(0), image->stub))
            return finish();
        update_resume_setup();
        if (update_resumes() >= UPDATE_RESUME_LIMIT)
            return UPDATE_LIMIT;
        update_guard(watchdog_start());
    } else {
        update_set_resumes(0);
        // The loader starts no image without the IWDG.
        update_guard(true);
        enum update_verdict verdict = update_check(board, image);
        if (verdict != UPDATE_GO)
            return finish();
        if (!page0_window(image->stub))
            return UPDATE_STOP;
    }
    if (!rewrite(image->payload, resume) || !page0_window(image->payload))
        return UPDATE_STOP;
    return finish();
}
