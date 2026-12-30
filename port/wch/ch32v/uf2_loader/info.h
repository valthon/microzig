#ifndef INFO_H
#define INFO_H

#include <stdint.h>

// The loader's info record, in the last 32 bytes of its 8 KiB, where loader.ld places it.
// docs/design/ch32v203-uf2-loader-update.md has the layout.

#define LOADER_VERSION_MAJOR    1
#define LOADER_VERSION_MINOR    1
#define LOADER_VERSION_PATCH    0

#define INFO_ADDRESS        0x1fe0u
#define INFO_MAGIC          0x4c324655u     // "UF2L"
#define INFO_LAYOUT         1u
#define INFO_VERSION        (LOADER_VERSION_MAJOR << 16 | LOADER_VERSION_MINOR << 8 | LOADER_VERSION_PATCH)
#define INFO_BOARD_ID       "CH32V203G6-QTPy"
#define INFO_RESERVED       0xe339e339u

struct loader_info {
    uint32_t magic;
    uint32_t layout;
    uint32_t version;
    char board_id[16];
    uint32_t reserved;
};

_Static_assert(sizeof(struct loader_info) == 32, "the record fills the last 32 bytes");
_Static_assert(sizeof(INFO_BOARD_ID) <= 16, "the board ID and its NUL fit the field");

#define INFO_STRING(x)      #x
#define INFO_DECIMAL(x)     INFO_STRING(x)
#define INFO_VERSION_TEXT   "v" INFO_DECIMAL(LOADER_VERSION_MAJOR) "." INFO_DECIMAL(LOADER_VERSION_MINOR) "." INFO_DECIMAL(LOADER_VERSION_PATCH)

#endif
