#include "policy.h"

// CH32FV2x_V3xRM §3.4.10
#define PINRSTF     (1u << 26)
#define PORRSTF     (1u << 27)
#define SFTRSTF     (1u << 28)
#define IWDGRSTF    (1u << 29)
#define WWDGRSTF    (1u << 30)
#define LPWRRSTF    (1u << 31)

enum boot_action boot_decide(uint32_t first_image_word, uint32_t request, uint32_t starts, uint32_t reset_flags) {
    if (first_image_word == ERASED_WORD || request == REQUEST_LOADER)
        return BOOT_LOADER;
    if (request == REQUEST_NEW_IMAGE)
        return BOOT_IMAGE;
    if (starts >= MAX_STARTS)
        return BOOT_LOADER;
    if (request == REQUEST_IMAGE)
        return BOOT_IMAGE_KEEP_FLAGS;
    if (reset_flags & IWDGRSTF)
        return BOOT_LOADER;
    if ((reset_flags & PINRSTF) && !(reset_flags & (PORRSTF | SFTRSTF | WWDGRSTF | LPWRRSTF)))
        return BOOT_TAP_WAIT;
    return BOOT_IMAGE;
}
