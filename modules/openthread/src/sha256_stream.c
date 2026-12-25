#include <mbedtls/sha256.h>
#include <mbedtls/platform_util.h>

#if defined(MICROZIG_SHA_DEBUG)
#include <assert.h>
#endif

extern void microzig_sha_init(void *);
extern void microzig_sha_free(void *, const unsigned char *);
extern int microzig_sha_starts(void *, unsigned char *);
extern int microzig_sha_update(void *, unsigned char *, const unsigned char *, size_t);
extern int microzig_sha_finish(void *, unsigned char *, unsigned char *);
extern int microzig_sha_clone(const void *, void *, unsigned char *);

static void require_idle(const mbedtls_sha256_context *ctx)
{
#if defined(MICROZIG_SHA_DEBUG)
    assert(!ctx->running);
#else
    (void) ctx;
#endif
}

static void begin_call(mbedtls_sha256_context *ctx)
{
    require_idle(ctx);
    ctx->running = 1;
}

void mbedtls_sha256_init(mbedtls_sha256_context *ctx)
{
    microzig_sha_init(ctx->storage);
    ctx->error = 0;
    ctx->started = 0;
    ctx->software = 0;
    ctx->initialized = 1;
    ctx->running = 0;
}

void mbedtls_sha256_free(mbedtls_sha256_context *ctx)
{
    if (ctx == NULL) return;
    if (ctx->initialized) {
        begin_call(ctx);
        microzig_sha_free(ctx->storage, &ctx->software);
    }
    mbedtls_platform_zeroize(ctx, sizeof(*ctx));
}

void mbedtls_sha256_clone(mbedtls_sha256_context *dst, const mbedtls_sha256_context *src)
{
    require_idle(src);
    if (dst == src) return;
    mbedtls_sha256_free(dst);
    mbedtls_sha256_init(dst);
    dst->error = src->error;
    dst->started = src->started;
    if (src->error == 0 && src->started) {
        dst->software = src->software;
        begin_call(dst);
        dst->error = microzig_sha_clone(src->storage, dst->storage, &dst->software);
        dst->running = 0;
    }
}

int mbedtls_sha256_starts(mbedtls_sha256_context *ctx, int is224)
{
    if (is224 != 0) return MBEDTLS_ERR_SHA256_BAD_INPUT_DATA;
    mbedtls_sha256_free(ctx);
    mbedtls_sha256_init(ctx);
    begin_call(ctx);
    ctx->error = microzig_sha_starts(ctx->storage, &ctx->software);
    ctx->running = 0;
    ctx->started = ctx->error == 0;
    return ctx->error;
}

int mbedtls_sha256_update(mbedtls_sha256_context *ctx, const unsigned char *input, size_t len)
{
    if (ctx->error != 0) return ctx->error;
    if (!ctx->started) return MBEDTLS_ERR_SHA256_BAD_INPUT_DATA;
    require_idle(ctx);
    if (len != 0) {
        begin_call(ctx);
        ctx->error = microzig_sha_update(ctx->storage, &ctx->software, input, len);
        ctx->running = 0;
    }
    return ctx->error;
}

int mbedtls_sha256_finish(mbedtls_sha256_context *ctx, unsigned char *output)
{
    if (ctx->error != 0) return ctx->error;
    if (!ctx->started) return MBEDTLS_ERR_SHA256_BAD_INPUT_DATA;
    unsigned char candidate[32];
    begin_call(ctx);
    ctx->error = microzig_sha_finish(ctx->storage, &ctx->software, candidate);
    ctx->running = 0;
    if (ctx->error == 0) {
        for (size_t i = 0; i != sizeof(candidate); ++i) output[i] = candidate[i];
        ctx->started = 0;
    }
    mbedtls_platform_zeroize(candidate, sizeof(candidate));
    return ctx->error;
}
