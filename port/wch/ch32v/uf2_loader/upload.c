#include "flash.h"
#include "upload.h"

// Word positions in a UF2 block (https://github.com/microsoft/uf2).
enum {
    UF2_MAGIC0,
    UF2_MAGIC1,
    UF2_FLAGS,
    UF2_ADDRESS,
    UF2_PAYLOAD,
    UF2_NUMBER,
    UF2_TOTAL,
    UF2_FAMILY_ID,
    UF2_DATA,
    UF2_MAGIC_END = SECTOR_WORDS - 1,
};

#define FLAG_NOT_MAIN_FLASH (1u << 0)
#define FLAG_FILE_CONTAINER (1u << 12)
#define FLAG_FAMILY_ID      (1u << 13)

static bool page_equal(const uint32_t *a, const uint32_t *b) {
    for (uint32_t i = 0; i < PAGE_WORDS; i++)
        if (a[i] != b[i])
            return false;
    return true;
}

void upload_init(struct upload *u) {
    u->total = 0;
    u->complete = false;
}

// The flash operations here take no deadline: a controller that stays busy ends in the
// watchdog reset.

// The image area counts as empty from here until the first page is programmed.
static bool begin(struct upload *u, uint32_t total) {
    u->total = 0;
    if (!flash_erase(IMAGE_BASE, 0, 0))
        return false;
    u->received = 0;
    u->has_first_page = false;
    for (uint32_t i = 0; i < sizeof(u->seen) / sizeof(u->seen[0]); i++)
        u->seen[i] = 0;
    u->total = total;
    return true;
}

static bool finish(struct upload *u) {
    u->total = 0;
    if (!u->has_first_page)
        return false;
    if (!flash_program(IMAGE_BASE, u->first_page, 0, 0)) {
        flash_erase(IMAGE_BASE, 0, 0);
        return false;
    }
    u->complete = true;
    return true;
}

enum upload_result upload_sector(struct upload *u, const uint32_t *sector, uint32_t now_ms) {
    // The reset that starts the image is due. A repeated block must not
    // begin a new session.
    if (u->complete)
        return UPLOAD_OK;

    uint32_t flags = sector[UF2_FLAGS];
    if (sector[UF2_MAGIC0] != 0x0a324655 || sector[UF2_MAGIC1] != 0x9e5d5157 || sector[UF2_MAGIC_END] != 0x0ab16f30)
        return UPLOAD_OK;
    if ((flags & (FLAG_NOT_MAIN_FLASH | FLAG_FILE_CONTAINER)) || !(flags & FLAG_FAMILY_ID) || sector[UF2_FAMILY_ID] != UF2_FAMILY)
        return UPLOAD_OK;

    uint32_t number = sector[UF2_NUMBER];
    uint32_t total = sector[UF2_TOTAL];
    uint32_t address = sector[UF2_ADDRESS];
    // Images link in the alias of flash at address 0.
    if (address < FLASH_SIZE)
        address += FLASH_BASE;
    if (sector[UF2_PAYLOAD] != PAGE_SIZE || total == 0 || total > MAX_BLOCKS || number >= total)
        return UPLOAD_FAILED;
    // Addresses ascend with the block numbers, so block n lies n pages or more into the
    // image area. A later block of an image linked at 0 does not, and must not begin a
    // session, which erases the installed image.
    if (address % PAGE_SIZE != 0 || address < IMAGE_BASE + number * PAGE_SIZE || address > FLASH_BASE + FLASH_SIZE - PAGE_SIZE)
        return UPLOAD_FAILED;

    const uint32_t *data = &sector[UF2_DATA];
    if (u->total != 0 && now_ms - u->last_ms > SESSION_TIMEOUT_MS)
        u->total = 0;
    if (u->total == total && (u->seen[number / 32] & (1u << (number % 32)))) {
        if (number == 0) {
            // A new copy of the file begins.
            u->total = 0;
        } else if (address == IMAGE_BASE ? page_equal(data, u->first_page) : flash_matches(address, data)) {
            u->last_ms = now_ms;
            return UPLOAD_OK;
        } else {
            u->total = 0;
            return UPLOAD_FAILED;
        }
    }
    if (u->total != total && !begin(u, total))
        return UPLOAD_FAILED;

    if (address == IMAGE_BASE) {
        for (uint32_t i = 0; i < PAGE_WORDS; i++)
            u->first_page[i] = data[i];
        u->has_first_page = true;
    } else if (!flash_erase(address, 0, 0) || !flash_program(address, data, 0, 0)) {
        return UPLOAD_FAILED;
    }
    u->last_ms = now_ms;
    u->seen[number / 32] |= 1u << (number % 32);
    if (++u->received == total && !finish(u))
        return UPLOAD_FAILED;
    return UPLOAD_OK;
}
