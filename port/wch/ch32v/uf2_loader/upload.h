#ifndef UPLOAD_H
#define UPLOAD_H

#include <stdbool.h>
#include <stdint.h>

#define FLASH_BASE      0x08000000u
#define LOADER_SIZE     (8u * 1024)
// Zero-wait and non-zero-wait area together (CH32V203DS0 Table 2-1).
#define FLASH_SIZE      (224u * 1024)
#define IMAGE_BASE      (FLASH_BASE + LOADER_SIZE)
#define IMAGE_SIZE      (FLASH_SIZE - LOADER_SIZE)

#define PAGE_SIZE       256u
#define PAGE_WORDS      (PAGE_SIZE / 4)
#define SECTOR_WORDS    (512u / 4)
#define MAX_BLOCKS      (IMAGE_SIZE / PAGE_SIZE)

#define UF2_FAMILY      0x699b62ecu
#define SESSION_TIMEOUT_MS  60000u

enum upload_result {
    UPLOAD_OK,
    // The host's write fails.
    UPLOAD_FAILED,
};

struct upload {
    // 0 while there is no session.
    uint32_t total;
    uint32_t received;
    uint32_t last_ms;
    bool complete;
    bool has_first_page;
    uint32_t first_page[PAGE_WORDS];
    uint32_t seen[(MAX_BLOCKS + 31) / 32];
};

void upload_init(struct upload *u);

// Takes one 512-byte sector the host wrote. `u->complete` is set once the
// whole image is in flash.
enum upload_result upload_sector(struct upload *u, const uint32_t sector[SECTOR_WORDS], uint32_t now_ms);

// Provided by the caller. Addresses are page-aligned and inside the image area.
// Both report whether the page reads back as intended.
bool flash_erase(uint32_t address);
bool flash_program(uint32_t address, const uint32_t data[PAGE_WORDS]);
bool flash_matches(uint32_t address, const uint32_t data[PAGE_WORDS]);

#endif
