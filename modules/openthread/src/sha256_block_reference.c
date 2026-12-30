/* Mbed TLS's own small compression routine under other names, a crypto_reference build. */
#undef MBEDTLS_SHA256_ALT
#undef MICROZIG_CRYPTO_SELF_TEST
#define MBEDTLS_ALLOW_PRIVATE_ACCESS
#define mbedtls_sha256_init microzig_small_sha256_init
#define mbedtls_sha256_free microzig_small_sha256_free
#define mbedtls_sha256_clone microzig_small_sha256_clone
#define mbedtls_sha256_starts microzig_small_sha256_starts
#define mbedtls_sha256_update microzig_small_sha256_update
#define mbedtls_sha256_finish microzig_small_sha256_finish
#define mbedtls_sha256 microzig_small_sha256
#define mbedtls_internal_sha256_process microzig_small_sha256_process
#include "sha256.c"

int microzig_ref_sha256_block(uint32_t state[8], const unsigned char input[64])
{
    mbedtls_sha256_context ctx;
    memcpy(ctx.state, state, sizeof(ctx.state));
    int rc = mbedtls_internal_sha256_process(&ctx, input);
    if (rc == 0) memcpy(state, ctx.state, sizeof(ctx.state));
    mbedtls_sha256_free(&ctx);
    return rc;
}
