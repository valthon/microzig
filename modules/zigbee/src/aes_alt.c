#include "mbedtls/aes.h"
#include "mbedtls/platform_util.h"

extern void microzig_zigbee_aes_encrypt(const unsigned char key[16],
                                       const unsigned char input[16],
                                       unsigned char output[16]);

int mbedtls_internal_aes_encrypt(mbedtls_aes_context *ctx,
                                 const unsigned char input[16],
                                 unsigned char output[16])
{
    const uint32_t *words = ctx->MBEDTLS_PRIVATE(buf) + ctx->MBEDTLS_PRIVATE(rk_offset);
    unsigned char key[16];
    for (unsigned int i = 0; i < sizeof(key); i++) {
        key[i] = (unsigned char)(words[i / 4] >> (8 * (i % 4)));
    }
    microzig_zigbee_aes_encrypt(key, input, output);
    mbedtls_platform_zeroize(key, sizeof(key));
    return 0;
}
