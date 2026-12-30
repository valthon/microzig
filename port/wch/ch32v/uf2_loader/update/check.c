// The refuse decision: whether this board, its loader and the embedded one allow an update.
// docs/design/ch32v203-uf2-loader-update.md, Refuse table, has the rows and their sources.

#include "update.h"

#include "../info.h"

// CH32FV2x_V3xRM §32.4.6
#define OBR_OBERR       (1u << 0)
#define OBR_RDPRT       (1u << 1)
#define OBR_IWDG_SW     (1u << 2)
// One bit per 4 KiB, 0 protects (RM §32.4.7): the loader's 8 KiB and the updater's first page.
#define WPR_UPDATE      0x7u

static const char board_line[] = "Board-ID: " INFO_BOARD_ID "\n";

uint32_t update_crc32(const uint32_t *data, uint32_t size) {
    const uint8_t *bytes = (const uint8_t *)data;
    uint32_t crc = 0xffffffffu;
    for (uint32_t i = 0; i < size; i++) {
        crc ^= bytes[i];
        for (int bit = 0; bit < 8; bit++)
            crc = (crc >> 1) ^ (0xedb88320u & -(crc & 1));
    }
    return ~crc;
}

static bool same_bytes(const uint8_t *a, const uint8_t *b, uint32_t size) {
    for (uint32_t i = 0; i < size; i++)
        if (a[i] != b[i])
            return false;
    return true;
}

static const struct loader_info *record_of(const uint32_t *loader) {
    return (const struct loader_info *)(loader + (INFO_ADDRESS / 4));
}

static bool has_magic(const uint32_t *loader) {
    return record_of(loader)->magic == INFO_MAGIC;
}

// The board ID and its NUL.
static bool names_this_board(const uint32_t *loader) {
    return same_bytes((const uint8_t *)record_of(loader)->board_id, (const uint8_t *)INFO_BOARD_ID, sizeof(INFO_BOARD_ID));
}

static bool has_board_line(const uint32_t *loader) {
    const uint8_t *bytes = (const uint8_t *)loader;
    uint32_t length = sizeof(board_line) - 1;
    for (uint32_t i = 0; i + length <= LOADER_SIZE; i++)
        if (same_bytes(bytes + i, (const uint8_t *)board_line, length))
            return true;
    return false;
}

enum update_verdict update_check(const struct update_board *board, const struct update_image *image) {
    if (board->flash_kib != 32)
        return UPDATE_REFUSE_FLASH_SIZE;
    // The CH32V203G6U pattern 0x203605x0 of WCH EVT DBGMCU_GetCHIPID; x is not compared.
    if ((board->chip_id & 0xFFFFFF0F) != 0x20360500)
        return UPDATE_REFUSE_CHIP;
    if (board->obr & OBR_OBERR)
        return UPDATE_REFUSE_OPTION_BYTES;
    if (!(board->obr & OBR_IWDG_SW))
        return UPDATE_REFUSE_HARDWARE_WATCHDOG;
    if (board->obr & OBR_RDPRT)
        return UPDATE_REFUSE_READ_PROTECTION;
    if ((board->wpr & WPR_UPDATE) != WPR_UPDATE)
        return UPDATE_REFUSE_WRITE_PROTECTION;

    if (image->payload_size != LOADER_SIZE || update_crc32(image->payload, LOADER_SIZE) != image->payload_crc
            || !has_magic(image->payload) || !names_this_board(image->payload))
        return UPDATE_REFUSE_PAYLOAD;

    const uint32_t *installed = image->installed;
    if (has_magic(installed) ? !names_this_board(installed) : !has_board_line(installed))
        return UPDATE_REFUSE_INSTALLED;

    for (uint32_t i = 0; i < LOADER_WORDS; i++)
        if (installed[i] != image->payload[i])
            return UPDATE_GO;
    return UPDATE_EQUAL;
}
