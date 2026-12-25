#ifndef POLICY_H
#define POLICY_H

#include <stdint.h>

// Requests in BKP_DATAR10. src/boards/uf2_loader.zig writes the first two.
#define REQUEST_LOADER      0x624c
#define REQUEST_IMAGE       0x4170
#define REQUEST_NEW_IMAGE   0x7055

// Starts in a row, counted in BKP_DATAR9, without a word from the host.
#define MAX_STARTS          4

#define ERASED_WORD         0xe339e339u

enum boot_action {
    BOOT_LOADER,
    // Start the image. The reset flags are cleared first.
    BOOT_IMAGE,
    BOOT_IMAGE_KEEP_FLAGS,
    // A second press of the reset button within the wait asks for the loader.
    BOOT_TAP_WAIT,
};

// `reset_flags` is RCC_RSTSCKR.
enum boot_action boot_decide(uint32_t first_image_word, uint32_t request, uint32_t starts, uint32_t reset_flags);

#endif
