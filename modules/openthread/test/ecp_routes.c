/* Whole-multiplication routes with both modes bound and `generator` false,
 * the binding of the CC310 descriptor (docs/design/nrf-cc310.md, Whole
 * multiplication for OpenThread, Routes). */
#include "ecp_provider.h"
#include <mbedtls/ecdsa.h>
#include <mbedtls/ecjpake.h>
#include <mbedtls/error.h>
#include <mbedtls/platform.h>
#include <openthread/platform/crypto.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

extern size_t microzig_test_whole_mode_calls(int is_public);
extern size_t microzig_test_step_calls(void);
extern void microzig_test_ecc_failure(unsigned which);
extern void microzig_test_whole_failure_next(void);

static int rng(void *state, unsigned char *out, size_t len)
{
    uint32_t *seed = state;
    while (len--) {
        *seed ^= *seed << 13;
        *seed ^= *seed >> 17;
        *seed ^= *seed << 5;
        *out++ = (unsigned char)*seed;
    }
    return 0;
}

static int failing_rng(void *state, unsigned char *out, size_t len)
{
    (void) out;
    (void) len;
    return *(int *) state;
}

/* The image RNG the dispatcher draws secret muladd terms' blinding from: this
 * definition replaces OpenThread's weak one, which needs an initialized
 * instance, with a seeded stream that a test can make fail. */
static uint32_t image_seed = 23;
static int image_rng_fails;
static size_t image_rng_calls;

otError otPlatCryptoRandomGet(uint8_t *aBuffer, uint16_t aSize)
{
    ++image_rng_calls;
    if (image_rng_fails) return OT_ERROR_FAILED;
    (void) rng(&image_seed, aBuffer, aSize);
    return OT_ERROR_NONE;
}

#define CHECK(expr) do { if (!(expr)) { ret = __LINE__; goto cleanup; } } while (0)

enum { NO_STEP, SOME_STEP, ANY_STEP };

/* The call returns `rc` and makes exactly `secret` and `public` whole calls. */
#define ROUTE(expr, rc, secret, public, steps) do {                                    \
    const size_t secret_before = microzig_test_whole_mode_calls(0);                    \
    const size_t public_before = microzig_test_whole_mode_calls(1);                    \
    const size_t steps_before = microzig_test_step_calls();                            \
    CHECK((expr) == (rc));                                                             \
    CHECK(microzig_test_whole_mode_calls(0) == secret_before + (secret));              \
    CHECK(microzig_test_whole_mode_calls(1) == public_before + (public));              \
    if ((steps) == NO_STEP) CHECK(microzig_test_step_calls() == steps_before);         \
    if ((steps) == SOME_STEP) CHECK(microzig_test_step_calls() > steps_before);        \
} while (0)

/* Boundary scalars, named for the failure line. */
enum {
    BOUND_EMPTY, BOUND_ZERO, BOUND_NEGATIVE_ZERO, BOUND_ONE, BOUND_ONE_WIDE, BOUND_MINUS_ONE,
    BOUND_TWO, BOUND_ORDER_LESS_ONE, BOUND_ORDER_LESS_ONE_WIDE, BOUND_MINUS_ORDER_LESS_ONE,
    BOUND_ORDER, BOUND_ORDER_PLUS_ONE, BOUND_ALL_ONES, BOUND_TWO_TO_256, BOUND_COUNT
};

static int bound_scalar(mbedtls_mpi *d, const mbedtls_mpi *order, int which)
{
    int rc = 0;
    switch (which) {
    case BOUND_EMPTY: return 0;
    case BOUND_ZERO: return mbedtls_mpi_lset(d, 0);
    case BOUND_NEGATIVE_ZERO:
        rc = mbedtls_mpi_lset(d, 0);
        d->MBEDTLS_PRIVATE(s) = -1;
        return rc;
    case BOUND_ONE: return mbedtls_mpi_lset(d, 1);
    case BOUND_ONE_WIDE:
        rc = mbedtls_mpi_lset(d, 1);
        return rc != 0 ? rc : mbedtls_mpi_grow(d, 3 * order->MBEDTLS_PRIVATE(n));
    case BOUND_MINUS_ONE: return mbedtls_mpi_lset(d, -1);
    case BOUND_TWO: return mbedtls_mpi_lset(d, 2);
    case BOUND_ORDER_LESS_ONE: return mbedtls_mpi_sub_int(d, order, 1);
    case BOUND_ORDER_LESS_ONE_WIDE:
        rc = mbedtls_mpi_sub_int(d, order, 1);
        return rc != 0 ? rc : mbedtls_mpi_grow(d, 3 * order->MBEDTLS_PRIVATE(n));
    case BOUND_MINUS_ORDER_LESS_ONE:
        rc = mbedtls_mpi_sub_int(d, order, 1);
        d->MBEDTLS_PRIVATE(s) = -1;
        return rc;
    case BOUND_ORDER: return mbedtls_mpi_copy(d, order);
    case BOUND_ORDER_PLUS_ONE: return mbedtls_mpi_add_int(d, order, 1);
    case BOUND_ALL_ONES:
        rc = mbedtls_mpi_lset(d, 1);
        if (rc == 0) rc = mbedtls_mpi_shift_l(d, 256);
        return rc != 0 ? rc : mbedtls_mpi_sub_int(d, d, 1);
    case BOUND_TWO_TO_256:
        rc = mbedtls_mpi_lset(d, 1);
        return rc != 0 ? rc : mbedtls_mpi_shift_l(d, 256);
    }
    return -1;
}

/* The output's starting value, 7G: no point these tests pass in (G, 3G and
 * the boundary points built from them) and no result they expect, so a
 * rejected call that copied an input into the output fails the comparison. */
static int sentinel_point(const mbedtls_ecp_group *group, mbedtls_ecp_point *out)
{
    uint32_t seed = 17;
    mbedtls_mpi seven;
    mbedtls_mpi_init(&seven);
    int rc = mbedtls_mpi_lset(&seven, 7);
    if (rc == 0) rc = microzig_sw_ecp_mul_restartable((mbedtls_ecp_group *) group, out, &seven, &group->G, rng, &seed, NULL);
    mbedtls_mpi_free(&seven);
    return rc;
}

/* Every boundary scalar gets upstream's verdict and error code: from
 * mbedtls_ecp_check_privkey for a multiplication, and from the software copy's
 * multiply-add, whose shortcuts also take 0 and -1, for both multiply-add
 * entries. An accepted secret scalar is one whole call with the software
 * result; a rejected one makes no call and leaves the output alone. */
static int microzig_test_ecp_scalar_bounds(mbedtls_ecp_group *group, const mbedtls_ecp_point *peer)
{
    uint32_t seed = 11;
    mbedtls_mpi d, other;
    mbedtls_ecp_point result, expected, untouched;
    int ret = 0, which = 0;
    mbedtls_mpi_init(&d);
    mbedtls_mpi_init(&other);
    mbedtls_ecp_point_init(&result);
    mbedtls_ecp_point_init(&expected);
    mbedtls_ecp_point_init(&untouched);
    CHECK(mbedtls_mpi_lset(&other, 5) == 0);
    CHECK(sentinel_point(group, &untouched) == 0);
    CHECK(mbedtls_ecp_point_cmp(&untouched, peer) != 0 && mbedtls_ecp_point_cmp(&untouched, &group->G) != 0);
    for (; which < BOUND_COUNT; ++which) {
        mbedtls_mpi_free(&d);
        mbedtls_mpi_init(&d);
        CHECK(bound_scalar(&d, &group->N, which) == 0);
        const int privkey = mbedtls_ecp_check_privkey(group, &d);
        const int valid = privkey == 0;
        CHECK(which == BOUND_ONE || which == BOUND_ONE_WIDE || which == BOUND_TWO ||
              which == BOUND_ORDER_LESS_ONE || which == BOUND_ORDER_LESS_ONE_WIDE ? valid
                                                                                 : privkey == MBEDTLS_ERR_ECP_INVALID_KEY);

        CHECK(mbedtls_ecp_copy(&result, &untouched) == 0);
        ROUTE(mbedtls_ecp_mul(group, &result, &d, peer, rng, &seed), privkey, valid, 0, NO_STEP);
        if (valid) {
            CHECK(microzig_sw_ecp_mul_restartable(group, &expected, &d, peer, rng, &seed, NULL) == 0);
            CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
        } else {
            CHECK(mbedtls_ecp_point_cmp(&result, &untouched) == 0);
        }

        const int reference = microzig_sw_ecp_muladd_restartable(group, &expected, &d, peer, &other, &group->G, NULL);
        CHECK(reference == 0 || reference == MBEDTLS_ERR_ECP_INVALID_KEY);
        CHECK(mbedtls_ecp_copy(&result, &untouched) == 0);
        CHECK(mbedtls_ecp_muladd(group, &result, &d, peer, &other, &group->G) == reference);
        CHECK(mbedtls_ecp_point_cmp(&result, reference == 0 ? &expected : &untouched) == 0);
        CHECK(mbedtls_ecp_copy(&result, &untouched) == 0);
        CHECK(microzig_ecp_verify_muladd(group, &result, &d, peer, &other, &group->G, NULL) == reference);
        CHECK(mbedtls_ecp_point_cmp(&result, reference == 0 ? &expected : &untouched) == 0);
        CHECK(mbedtls_ecp_copy(&result, &untouched) == 0);
        CHECK(microzig_ecp_verify_muladd(group, &result, &other, &group->G, &d, peer, NULL) == reference);
        CHECK(mbedtls_ecp_point_cmp(&result, reference == 0 ? &expected : &untouched) == 0);
    }

cleanup:
    /* The failing line and the scalar's enumerator. */
    if (ret != 0) ret = ret * 100 + which;
    mbedtls_mpi_free(&d);
    mbedtls_mpi_free(&other);
    mbedtls_ecp_point_free(&result);
    mbedtls_ecp_point_free(&expected);
    mbedtls_ecp_point_free(&untouched);
    return ret;
}

/* Boundary points, named for the failure line. */
enum {
    POINT_GENERATOR, POINT_PEER, POINT_WIDE, POINT_ZERO_X, POINT_NEGATIVE_ZERO_X, POINT_EMPTY_X,
    POINT_X_PRIME, POINT_Y_PRIME, POINT_X_PRIME_PLUS_X, POINT_X_TWO_TO_256, POINT_Y_TWO_TO_256,
    POINT_OFF_CURVE, POINT_INFINITY, POINT_Z_TWO, POINT_Z_MINUS_ONE, POINT_Z_WIDE_HIGH,
    POINT_NEGATIVE_X, POINT_NEGATIVE_Y, POINT_COUNT
};

/* (0, sqrt(b)) is on P-256: b is a square mod p. */
static const unsigned char zero_x_y[32] = {
    0x66, 0x48, 0x5c, 0x78, 0x0e, 0x2f, 0x83, 0xd7, 0x24, 0x33, 0xbd, 0x5d, 0x84, 0xa0, 0x6b, 0xb6,
    0x54, 0x1c, 0x2a, 0xf3, 0x1d, 0xae, 0x87, 0x17, 0x28, 0xbf, 0x85, 0x6a, 0x17, 0x4f, 0x93, 0xf4,
};

static int bound_point(mbedtls_ecp_point *pt, const mbedtls_ecp_group *group, const mbedtls_ecp_point *peer,
                       int which)
{
    const size_t wide = 3 * group->P.MBEDTLS_PRIVATE(n);
    int rc = mbedtls_ecp_copy(pt, which == POINT_GENERATOR ? &group->G : peer);
    if (rc != 0) return rc;
    switch (which) {
    case POINT_GENERATOR:
    case POINT_PEER: return 0;
    case POINT_WIDE:
        rc = mbedtls_mpi_grow(&pt->MBEDTLS_PRIVATE(X), wide);
        if (rc == 0) rc = mbedtls_mpi_grow(&pt->MBEDTLS_PRIVATE(Y), wide);
        return rc != 0 ? rc : mbedtls_mpi_grow(&pt->MBEDTLS_PRIVATE(Z), wide);
    case POINT_ZERO_X:
    case POINT_NEGATIVE_ZERO_X:
    case POINT_EMPTY_X:
        rc = mbedtls_mpi_read_binary(&pt->MBEDTLS_PRIVATE(Y), zero_x_y, sizeof(zero_x_y));
        if (rc != 0) return rc;
        if (which == POINT_EMPTY_X) {
            mbedtls_mpi_free(&pt->MBEDTLS_PRIVATE(X));
            return 0;
        }
        rc = mbedtls_mpi_lset(&pt->MBEDTLS_PRIVATE(X), 0);
        if (which == POINT_NEGATIVE_ZERO_X) pt->MBEDTLS_PRIVATE(X).MBEDTLS_PRIVATE(s) = -1;
        return rc;
    case POINT_X_PRIME: return mbedtls_mpi_copy(&pt->MBEDTLS_PRIVATE(X), &group->P);
    case POINT_Y_PRIME: return mbedtls_mpi_copy(&pt->MBEDTLS_PRIVATE(Y), &group->P);
    case POINT_X_PRIME_PLUS_X: return mbedtls_mpi_add_mpi(&pt->MBEDTLS_PRIVATE(X), &pt->MBEDTLS_PRIVATE(X), &group->P);
    case POINT_X_TWO_TO_256:
    case POINT_Y_TWO_TO_256: {
        /* The coordinate plus 2^256: the low 32 bytes are the valid one. */
        mbedtls_mpi *c = which == POINT_X_TWO_TO_256 ? &pt->MBEDTLS_PRIVATE(X) : &pt->MBEDTLS_PRIVATE(Y);
        mbedtls_mpi high;
        mbedtls_mpi_init(&high);
        rc = mbedtls_mpi_lset(&high, 1);
        if (rc == 0) rc = mbedtls_mpi_shift_l(&high, 256);
        if (rc == 0) rc = mbedtls_mpi_add_mpi(c, c, &high);
        mbedtls_mpi_free(&high);
        return rc;
    }
    case POINT_OFF_CURVE: return mbedtls_mpi_sub_int(&pt->MBEDTLS_PRIVATE(Y), &pt->MBEDTLS_PRIVATE(Y), 1);
    case POINT_INFINITY: return mbedtls_mpi_lset(&pt->MBEDTLS_PRIVATE(Z), 0);
    case POINT_Z_TWO: return mbedtls_mpi_lset(&pt->MBEDTLS_PRIVATE(Z), 2);
    case POINT_Z_MINUS_ONE: return mbedtls_mpi_lset(&pt->MBEDTLS_PRIVATE(Z), -1);
    case POINT_Z_WIDE_HIGH:
        /* 1 + 2^(64 * (wide - 1)): the low limb is 1 and a limb past the width is set. */
        rc = mbedtls_mpi_grow(&pt->MBEDTLS_PRIVATE(Z), wide);
        if (rc == 0) pt->MBEDTLS_PRIVATE(Z).MBEDTLS_PRIVATE(p)[wide - 1] = 1;
        return rc;
    case POINT_NEGATIVE_X: pt->MBEDTLS_PRIVATE(X).MBEDTLS_PRIVATE(s) = -1; return 0;
    case POINT_NEGATIVE_Y: pt->MBEDTLS_PRIVATE(Y).MBEDTLS_PRIVATE(s) = -1; return 0;
    }
    return -1;
}

/* Every boundary point gets upstream mbedtls_ecp_check_pubkey's verdict and
 * error code, in a secret multiplication and in a public multiply-add term.
 * An accepted point is one whole call of that mode with the software result;
 * a rejected one makes no call and leaves the output alone. */
static int microzig_test_ecp_point_bounds(mbedtls_ecp_group *group, const mbedtls_ecp_point *peer)
{
    uint32_t seed = 13;
    mbedtls_mpi five, three;
    mbedtls_ecp_point pt, result, expected, untouched;
    int ret = 0, which = 0;
    mbedtls_mpi_init(&five);
    mbedtls_mpi_init(&three);
    mbedtls_ecp_point_init(&pt);
    mbedtls_ecp_point_init(&result);
    mbedtls_ecp_point_init(&expected);
    mbedtls_ecp_point_init(&untouched);
    CHECK(mbedtls_mpi_lset(&five, 5) == 0);
    CHECK(mbedtls_mpi_lset(&three, 3) == 0);
    CHECK(sentinel_point(group, &untouched) == 0);
    CHECK(mbedtls_ecp_point_cmp(&untouched, peer) != 0 && mbedtls_ecp_point_cmp(&untouched, &group->G) != 0);
    for (; which < POINT_COUNT; ++which) {
        mbedtls_ecp_point_free(&pt);
        mbedtls_ecp_point_init(&pt);
        CHECK(bound_point(&pt, group, peer, which) == 0);
        CHECK(mbedtls_ecp_point_cmp(&untouched, &pt) != 0);
        const int pubkey = mbedtls_ecp_check_pubkey(group, &pt);
        const int valid = pubkey == 0;
        CHECK(which <= POINT_EMPTY_X ? valid : pubkey == MBEDTLS_ERR_ECP_INVALID_KEY);

        CHECK(mbedtls_ecp_copy(&result, &untouched) == 0);
        ROUTE(mbedtls_ecp_mul(group, &result, &five, &pt, rng, &seed), pubkey, valid, 0, NO_STEP);
        if (valid) {
            CHECK(microzig_sw_ecp_mul_restartable(group, &expected, &five, &pt, rng, &seed, NULL) == 0);
            CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
        } else {
            CHECK(mbedtls_ecp_point_cmp(&result, &untouched) == 0);
        }

        CHECK(mbedtls_ecp_copy(&result, &untouched) == 0);
        ROUTE(microzig_ecp_verify_muladd(group, &result, &three, &group->G, &five, &pt, NULL),
              pubkey, 0, valid, NO_STEP);
        if (valid) {
            CHECK(microzig_sw_ecp_muladd_restartable(group, &expected, &three, &group->G, &five, &pt, NULL) == 0);
            CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
        } else {
            CHECK(mbedtls_ecp_point_cmp(&result, &untouched) == 0);
        }
    }

cleanup:
    /* The failing line and the point's enumerator. */
    if (ret != 0) ret = ret * 100 + which;
    mbedtls_mpi_free(&five);
    mbedtls_mpi_free(&three);
    mbedtls_ecp_point_free(&pt);
    mbedtls_ecp_point_free(&result);
    mbedtls_ecp_point_free(&expected);
    mbedtls_ecp_point_free(&untouched);
    return ret;
}

int microzig_test_ecp_whole_routes(void)
{
    uint32_t seed = 7;
    unsigned char hash[32] = { 42 };
    unsigned char wire[330], client_secret[32], server_secret[32];
    size_t length, client_length, server_length;
    mbedtls_ecp_keypair key, generator_key;
    mbedtls_ecp_point peer, copy, result, expected, untouched;
    mbedtls_mpi scalar, other, one, minus_one, r, s;
    mbedtls_ecjpake_context client, server;
    int ret = 0;
    mbedtls_ecp_keypair_init(&key);
    mbedtls_ecp_keypair_init(&generator_key);
    mbedtls_ecp_point_init(&peer);
    mbedtls_ecp_point_init(&copy);
    mbedtls_ecp_point_init(&result);
    mbedtls_ecp_point_init(&expected);
    mbedtls_ecp_point_init(&untouched);
    mbedtls_mpi_init(&scalar);
    mbedtls_mpi_init(&other);
    mbedtls_mpi_init(&one);
    mbedtls_mpi_init(&minus_one);
    mbedtls_mpi_init(&r);
    mbedtls_mpi_init(&s);
    mbedtls_ecjpake_init(&client);
    mbedtls_ecjpake_init(&server);
    CHECK(mbedtls_platform_set_calloc_free(calloc, free) == 0);
    microzig_test_ecc_failure(0);

    CHECK(mbedtls_ecp_gen_key(MBEDTLS_ECP_DP_SECP256R1, &key, rng, &seed) == 0);
    mbedtls_ecp_group *group = &key.MBEDTLS_PRIVATE(grp);
    CHECK(mbedtls_mpi_lset(&scalar, 3) == 0);
    CHECK(mbedtls_mpi_lset(&other, 5) == 0);
    CHECK(mbedtls_mpi_lset(&one, 1) == 0);
    CHECK(mbedtls_mpi_lset(&minus_one, -1) == 0);
    CHECK(microzig_sw_ecp_mul_restartable(group, &peer, &scalar, &group->G, rng, &seed, NULL) == 0);
    CHECK(mbedtls_ecp_copy(&copy, &group->G) == 0);

    /* The generator object: steps, no whole call. */
    ROUTE(mbedtls_ecp_mul(group, &result, &other, &group->G, rng, &seed), 0, 0, 0, SOME_STEP);
    CHECK(microzig_sw_ecp_mul_restartable(group, &expected, &other, &group->G, rng, &seed, NULL) == 0);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);

    /* A peer point: one secret whole call, no step. */
    ROUTE(mbedtls_ecp_mul(group, &result, &other, &peer, rng, &seed), 0, 1, 0, NO_STEP);
    CHECK(microzig_sw_ecp_mul_restartable(group, &expected, &other, &peer, rng, &seed, NULL) == 0);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);

    /* The generator's value at another address is not a generator term. */
    ROUTE(mbedtls_ecp_mul(group, &result, &other, &copy, rng, &seed), 0, 1, 0, NO_STEP);
    CHECK(microzig_sw_ecp_mul_restartable(group, &expected, &other, &group->G, rng, &seed, NULL) == 0);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);

    /* ECDSA: signing is a generator term; verification makes one public
     * whole call and no step, and its muladd equals the software reference. */
    ROUTE(mbedtls_ecdsa_sign(group, &r, &s, &key.MBEDTLS_PRIVATE(d), hash, sizeof(hash), rng, &seed),
          0, 0, 0, SOME_STEP);
    ROUTE(mbedtls_ecdsa_verify(group, hash, sizeof(hash), &key.MBEDTLS_PRIVATE(Q), &r, &s), 0, 0, 1, NO_STEP);
    ROUTE(microzig_ecp_verify_muladd(group, &result, &other, &group->G, &scalar, &peer, NULL), 0, 0, 1, NO_STEP);
    CHECK(microzig_sw_ecp_muladd_restartable(group, &expected, &other, &group->G, &scalar, &peer, NULL) == 0);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
    /* The generator term may come second; the taken term is still the other one. */
    ROUTE(microzig_ecp_verify_muladd(group, &result, &scalar, &peer, &other, &group->G, NULL), 0, 0, 1, NO_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);

    /* A key equal to the generator by value is the caller's point. */
    CHECK(mbedtls_ecp_group_load(&generator_key.MBEDTLS_PRIVATE(grp), MBEDTLS_ECP_DP_SECP256R1) == 0);
    CHECK(mbedtls_mpi_lset(&generator_key.MBEDTLS_PRIVATE(d), 1) == 0);
    CHECK(mbedtls_ecp_copy(&generator_key.MBEDTLS_PRIVATE(Q), &copy) == 0);
    CHECK(mbedtls_ecdsa_sign(&generator_key.MBEDTLS_PRIVATE(grp), &r, &s, &generator_key.MBEDTLS_PRIVATE(d),
                             hash, sizeof(hash), rng, &seed) == 0);
    ROUTE(mbedtls_ecdsa_verify(&generator_key.MBEDTLS_PRIVATE(grp), hash, sizeof(hash),
                               &generator_key.MBEDTLS_PRIVATE(Q), &r, &s), 0, 0, 1, NO_STEP);

    /* The default multiply-add entry is secret: each term the provider takes
     * whose scalar is above one is one secret whole call, blinded with one
     * image RNG draw, and the other term and the sum run in the software copy
     * with no step. Here the generator object's term is not taken. */
    size_t draws = image_rng_calls;
    ROUTE(mbedtls_ecp_muladd(group, &result, &other, &group->G, &scalar, &peer), 0, 1, 0, NO_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
    CHECK(image_rng_calls == draws + 1);
    /* Both terms above one and taken: two secret whole calls. */
    draws = image_rng_calls;
    ROUTE(mbedtls_ecp_muladd(group, &result, &other, &copy, &scalar, &peer), 0, 2, 0, NO_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
    CHECK(image_rng_calls == draws + 2);
    /* A secret term is taken on its own scalar: the other term's one, minus one
     * or a generator object does not stop it. */
    CHECK(microzig_sw_ecp_muladd_restartable(group, &expected, &one, &copy, &scalar, &peer, NULL) == 0);
    ROUTE(mbedtls_ecp_muladd(group, &result, &one, &copy, &scalar, &peer), 0, 1, 0, NO_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
    CHECK(microzig_sw_ecp_muladd_restartable(group, &expected, &scalar, &peer, &minus_one, &copy, NULL) == 0);
    ROUTE(mbedtls_ecp_muladd(group, &result, &scalar, &peer, &minus_one, &copy), 0, 1, 0, NO_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
    /* No term above one, or none the provider takes: no whole call, no draw,
     * the steps. A public request still needs both scalars above one. */
    draws = image_rng_calls;
    CHECK(microzig_sw_ecp_muladd_restartable(group, &expected, &one, &peer, &minus_one, &copy, NULL) == 0);
    ROUTE(mbedtls_ecp_muladd(group, &result, &one, &peer, &minus_one, &copy), 0, 0, 0, SOME_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
    CHECK(microzig_sw_ecp_muladd_restartable(group, &expected, &other, &group->G, &one, &peer, NULL) == 0);
    ROUTE(mbedtls_ecp_muladd(group, &result, &other, &group->G, &one, &peer), 0, 0, 0, SOME_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
    CHECK(microzig_sw_ecp_muladd_restartable(group, &expected, &one, &peer, &other, &copy, NULL) == 0);
    ROUTE(microzig_ecp_verify_muladd(group, &result, &one, &peer, &other, &copy, NULL), 0, 0, 0, SOME_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
    CHECK(image_rng_calls == draws);

    /* The image RNG's failure fails the request closed with
     * MBEDTLS_ERR_ECP_RANDOM_FAILED: no step, no software, the output stays. */
    CHECK(sentinel_point(group, &untouched) == 0);
    image_rng_fails = 1;
    CHECK(mbedtls_ecp_copy(&result, &untouched) == 0);
    ROUTE(mbedtls_ecp_muladd(group, &result, &other, &group->G, &scalar, &peer),
          MBEDTLS_ERR_ECP_RANDOM_FAILED, 1, 0, NO_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &untouched) == 0);
    ROUTE(mbedtls_ecp_muladd(group, &result, &other, &copy, &scalar, &peer),
          MBEDTLS_ERR_ECP_RANDOM_FAILED, 1, 0, NO_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &untouched) == 0);
    image_rng_fails = 0;
    CHECK(microzig_sw_ecp_muladd_restartable(group, &expected, &other, &group->G, &scalar, &peer, NULL) == 0);

    /* EC-JPAKE: every multiplication by a point other than the generator
     * object is one secret whole call, and so is every multiply-add term above
     * one by such a point: one in each round-one proof check (h·X; r·G is the
     * generator object's), two in each round-two check (its base is not the
     * group's generator object), and the key derivation's m_xm2_s·Xp2 before
     * its last multiplication. */
    CHECK(mbedtls_ecjpake_setup(&client, MBEDTLS_ECJPAKE_CLIENT, MBEDTLS_MD_SHA256,
                                MBEDTLS_ECP_DP_SECP256R1, hash, sizeof(hash)) == 0);
    CHECK(mbedtls_ecjpake_setup(&server, MBEDTLS_ECJPAKE_SERVER, MBEDTLS_MD_SHA256,
                                MBEDTLS_ECP_DP_SECP256R1, hash, sizeof(hash)) == 0);
    ROUTE(mbedtls_ecjpake_write_round_one(&client, wire, sizeof(wire), &length, rng, &seed), 0, 0, 0, SOME_STEP);
    ROUTE(mbedtls_ecjpake_read_round_one(&server, wire, length), 0, 2, 0, ANY_STEP);
    ROUTE(mbedtls_ecjpake_write_round_one(&server, wire, sizeof(wire), &length, rng, &seed), 0, 0, 0, SOME_STEP);
    ROUTE(mbedtls_ecjpake_read_round_one(&client, wire, length), 0, 2, 0, ANY_STEP);
    ROUTE(mbedtls_ecjpake_write_round_two(&server, wire, sizeof(wire), &length, rng, &seed), 0, 2, 0, ANY_STEP);
    ROUTE(mbedtls_ecjpake_read_round_two(&client, wire, length), 0, 2, 0, ANY_STEP);
    ROUTE(mbedtls_ecjpake_write_round_two(&client, wire, sizeof(wire), &length, rng, &seed), 0, 2, 0, ANY_STEP);
    ROUTE(mbedtls_ecjpake_read_round_two(&server, wire, length), 0, 2, 0, ANY_STEP);
    ROUTE(mbedtls_ecjpake_derive_secret(&client, client_secret, sizeof(client_secret),
                                        &client_length, rng, &seed), 0, 2, 0, ANY_STEP);
    ROUTE(mbedtls_ecjpake_derive_secret(&server, server_secret, sizeof(server_secret),
                                        &server_length, rng, &seed), 0, 2, 0, ANY_STEP);
    CHECK(client_length == sizeof(client_secret) && client_length == server_length);
    CHECK(memcmp(client_secret, server_secret, client_length) == 0);

    /* Unavailable from the verification's one whole call takes the step path. */
    microzig_test_ecc_failure(7);
    microzig_test_whole_failure_next();
    ROUTE(mbedtls_ecdsa_verify(group, hash, sizeof(hash), &generator_key.MBEDTLS_PRIVATE(Q), &r, &s),
          0, 0, 1, SOME_STEP);

    /* An accepted fault fails the call with no step, and the output stays. */
    CHECK(sentinel_point(group, &untouched) == 0);
    CHECK(mbedtls_ecp_copy(&result, &untouched) == 0);
    microzig_test_ecc_failure(3);
    ROUTE(microzig_ecp_verify_muladd(group, &result, &other, &group->G, &scalar, &peer, NULL),
          MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED, 0, 1, NO_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &untouched) == 0);
    ROUTE(mbedtls_ecp_mul(group, &result, &other, &peer, rng, &seed),
          MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED, 1, 0, NO_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &untouched) == 0);
    /* An impossible result is the same fault. */
    microzig_test_ecc_failure(4);
    ROUTE(mbedtls_ecp_mul(group, &result, &other, &peer, rng, &seed),
          MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED, 1, 0, NO_STEP);
    CHECK(mbedtls_ecp_point_cmp(&result, &untouched) == 0);
    microzig_test_ecc_failure(0);

    /* A secret call's RNG error keeps its status and starts no other route. */
    static const int statuses[] = { -123, MBEDTLS_ERR_MPI_NOT_ACCEPTABLE };
    for (size_t i = 0; i < sizeof(statuses) / sizeof(statuses[0]); ++i) {
        int status = statuses[i];
        CHECK(mbedtls_ecp_copy(&untouched, &peer) == 0);
        ROUTE(mbedtls_ecp_mul(group, &peer, &other, &peer, failing_rng, &status), status, 1, 0, NO_STEP);
        CHECK(mbedtls_ecp_point_cmp(&peer, &untouched) == 0);
    }

    ret = microzig_test_ecp_scalar_bounds(group, &peer);
    if (ret == 0) ret = microzig_test_ecp_point_bounds(group, &peer);

cleanup:
    microzig_test_ecc_failure(0);
    mbedtls_ecjpake_free(&client);
    mbedtls_ecjpake_free(&server);
    mbedtls_ecp_keypair_free(&key);
    mbedtls_ecp_keypair_free(&generator_key);
    mbedtls_ecp_point_free(&peer);
    mbedtls_ecp_point_free(&copy);
    mbedtls_ecp_point_free(&result);
    mbedtls_ecp_point_free(&expected);
    mbedtls_ecp_point_free(&untouched);
    mbedtls_mpi_free(&scalar);
    mbedtls_mpi_free(&other);
    mbedtls_mpi_free(&one);
    mbedtls_mpi_free(&minus_one);
    mbedtls_mpi_free(&r);
    mbedtls_mpi_free(&s);
    return ret;
}
