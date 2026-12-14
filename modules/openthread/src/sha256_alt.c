#include <mbedtls/sha256.h>

extern void microzig_ot_sha256_block(uint32_t state[8], const unsigned char data[64]);

int mbedtls_internal_sha256_process(mbedtls_sha256_context *ctx, const unsigned char data[64])
{
    microzig_ot_sha256_block(ctx->MBEDTLS_PRIVATE(state), data);
    return 0;
}
