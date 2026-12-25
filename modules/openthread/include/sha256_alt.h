#ifndef MICROZIG_SHA256_ALT_H
#define MICROZIG_SHA256_ALT_H

#include <stdint.h>

#ifdef __cplusplus
#define MICROZIG_ALIGNAS alignas
#define MICROZIG_ALIGNOF alignof
#define MICROZIG_STATIC_ASSERT static_assert
#else
#define MICROZIG_ALIGNAS _Alignas
#define MICROZIG_ALIGNOF _Alignof
#define MICROZIG_STATIC_ASSERT _Static_assert
#endif

/* On initial unavailability or a transactional retry, the inline storage
 * holds the module's software stream instead of the associated context. */
#define MICROZIG_SHA_STORAGE_SIZE (MICROZIG_SHA_SIZE < 104 ? 104 : MICROZIG_SHA_SIZE)
#define MICROZIG_SHA_STORAGE_ALIGN MICROZIG_ALIGNOF(uint32_t)

typedef struct {
    MICROZIG_ALIGNAS(MICROZIG_SHA_STORAGE_ALIGN) unsigned char storage[MICROZIG_SHA_STORAGE_SIZE];
    int error;
    unsigned char started;
    unsigned char software;
    unsigned char initialized;
    unsigned char running;
} mbedtls_sha256_context;

MICROZIG_STATIC_ASSERT(MICROZIG_ALIGNOF(mbedtls_sha256_context) == MICROZIG_SHA_STORAGE_ALIGN,
                      "OpenThread SHA storage alignment mismatch");
MICROZIG_STATIC_ASSERT(MICROZIG_SHA_ALIGN <= MICROZIG_SHA_STORAGE_ALIGN,
                      "OpenThread heap cannot align this SHA provider");
MICROZIG_STATIC_ASSERT(MICROZIG_SHA_SIZE % MICROZIG_SHA_ALIGN == 0,
                      "OpenThread SHA storage size mismatch");

#undef MICROZIG_SHA_STORAGE_SIZE
#undef MICROZIG_SHA_STORAGE_ALIGN
#undef MICROZIG_ALIGNAS
#undef MICROZIG_ALIGNOF
#undef MICROZIG_STATIC_ASSERT
#endif
