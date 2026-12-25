#include "ecp_provider.h"
#include <mbedtls/error.h>
#include <mbedtls/ecdsa.h>
#include <mbedtls/ecjpake.h>
#include <mbedtls/pk.h>
#include <mbedtls/platform.h>
#include <mbedtls/sha256.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined(MICROZIG_ECP_FIXTURE)
extern size_t microzig_test_ecc_calls(void);
extern size_t microzig_test_ecc_unit_calls(void);
extern void microzig_test_ecc_failure(unsigned which);
extern int mbedtls_pk_ecc_set_pubkey_from_prv(mbedtls_pk_context *,
                                             const unsigned char *, size_t,
                                             mbedtls_f_rng_t *, void *);
extern size_t microzig_test_whole_calls(void);
extern size_t microzig_test_step_calls(void);
#endif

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

#define CHECK(expr) do { if (!(expr)) { ret = __LINE__; goto cleanup; } } while (0)
#if defined(MICROZIG_ECP_FIXTURE)
#define ROUTE(expr, n) do {                        \
    size_t before = microzig_test_ecc_calls();     \
    CHECK((expr) == 0);                            \
    CHECK(microzig_test_ecc_calls() >= before + (n)); \
} while (0)

int microzig_test_ecp_routes(void)
{
    uint32_t seed = 1;
    unsigned char hash[32] = { 42 };
    unsigned char wire[330], client_secret[32], server_secret[32];
    size_t length, client_length, server_length;
    mbedtls_ecp_keypair key;
    mbedtls_mpi r, s;
    mbedtls_pk_context pk;
    mbedtls_ecjpake_context client, server;
    int ret = 0;
    mbedtls_ecp_keypair_init(&key);
    mbedtls_mpi_init(&r);
    mbedtls_mpi_init(&s);
    mbedtls_pk_init(&pk);
    mbedtls_ecjpake_init(&client);
    mbedtls_ecjpake_init(&server);

    const size_t starting_whole = microzig_test_whole_calls();
    ROUTE(mbedtls_ecp_gen_key(MBEDTLS_ECP_DP_SECP256R1, &key, rng, &seed), 1);
    ROUTE(mbedtls_ecp_check_pub_priv(&key, &key, rng, &seed), 1);
    ROUTE(mbedtls_ecp_keypair_calc_public(&key, rng, &seed), 1);
    ROUTE(mbedtls_ecdsa_sign(&key.MBEDTLS_PRIVATE(grp), &r, &s, &key.MBEDTLS_PRIVATE(d),
                             hash, sizeof(hash), rng, &seed), 1);
    CHECK(microzig_test_whole_calls() == starting_whole);
    const size_t verify_steps = microzig_test_step_calls();
    ROUTE(mbedtls_ecdsa_verify(&key.MBEDTLS_PRIVATE(grp), hash, sizeof(hash),
                               &key.MBEDTLS_PRIVATE(Q), &r, &s), 2);
    CHECK(microzig_test_whole_calls() == starting_whole + 2);
    CHECK(microzig_test_step_calls() == verify_steps);
    CHECK(mbedtls_pk_setup(&pk, mbedtls_pk_info_from_type(MBEDTLS_PK_ECKEY)) == 0);
    mbedtls_ecp_keypair *pk_key = mbedtls_pk_ec(pk);
    CHECK(mbedtls_ecp_group_load(&pk_key->MBEDTLS_PRIVATE(grp), MBEDTLS_ECP_DP_SECP256R1) == 0);
    CHECK(mbedtls_mpi_copy(&pk_key->MBEDTLS_PRIVATE(d), &key.MBEDTLS_PRIVATE(d)) == 0);
    ROUTE(mbedtls_pk_ecc_set_pubkey_from_prv(&pk, NULL, 0, rng, &seed), 1);
    CHECK(mbedtls_ecp_point_cmp(&pk_key->MBEDTLS_PRIVATE(Q), &key.MBEDTLS_PRIVATE(Q)) == 0);

    CHECK(mbedtls_ecjpake_setup(&client, MBEDTLS_ECJPAKE_CLIENT, MBEDTLS_MD_SHA256,
                                MBEDTLS_ECP_DP_SECP256R1, hash, sizeof(hash)) == 0);
    CHECK(mbedtls_ecjpake_setup(&server, MBEDTLS_ECJPAKE_SERVER, MBEDTLS_MD_SHA256,
                                MBEDTLS_ECP_DP_SECP256R1, hash, sizeof(hash)) == 0);
    ROUTE(mbedtls_ecjpake_write_round_one(&client, wire, sizeof(wire), &length, rng, &seed), 4);
    ROUTE(mbedtls_ecjpake_read_round_one(&server, wire, length), 4);
    ROUTE(mbedtls_ecjpake_write_round_one(&server, wire, sizeof(wire), &length, rng, &seed), 4);
    ROUTE(mbedtls_ecjpake_read_round_one(&client, wire, length), 4);
    ROUTE(mbedtls_ecjpake_write_round_two(&server, wire, sizeof(wire), &length, rng, &seed), 2);
    ROUTE(mbedtls_ecjpake_read_round_two(&client, wire, length), 2);
    ROUTE(mbedtls_ecjpake_write_round_two(&client, wire, sizeof(wire), &length, rng, &seed), 2);
    ROUTE(mbedtls_ecjpake_read_round_two(&server, wire, length), 2);
    ROUTE(mbedtls_ecjpake_derive_secret(&client, client_secret, sizeof(client_secret),
                                        &client_length, rng, &seed), 1);
    ROUTE(mbedtls_ecjpake_derive_secret(&server, server_secret, sizeof(server_secret),
                                        &server_length, rng, &seed), 1);
    CHECK(client_length == sizeof(client_secret) && client_length == server_length);
    CHECK(memcmp(client_secret, server_secret, client_length) == 0);
    CHECK(microzig_test_ecc_unit_calls() == 0);
    CHECK(microzig_test_whole_calls() == starting_whole + 2);
    CHECK(mbedtls_ecjpake_self_test(0) == 0);
    CHECK(microzig_test_whole_calls() == starting_whole + 2);

cleanup:
    mbedtls_ecjpake_free(&client);
    mbedtls_ecjpake_free(&server);
    mbedtls_pk_free(&pk);
    mbedtls_ecp_keypair_free(&key);
    mbedtls_mpi_free(&r);
    mbedtls_mpi_free(&s);
    return ret;
}

/* A multiply-add term by 0, 1 or -1 is a copy or a negation in ecp.c, so it
 * takes no whole multiplication, and neither does the other term: the provider
 * multiplies whole only where both scalars are above one, and only through the
 * public verification entry. */
int microzig_test_ecp_combinations(void)
{
    static const int scalars[] = { 0, 1, -1, 2, 0x12345678 };
    static const size_t count = sizeof(scalars) / sizeof(scalars[0]);
    uint32_t seed = 1;
    mbedtls_ecp_group grp;
    mbedtls_ecp_point other, expected, result;
    mbedtls_mpi m, n;
    int ret = 0;
    mbedtls_ecp_group_init(&grp);
    mbedtls_ecp_point_init(&other);
    mbedtls_ecp_point_init(&expected);
    mbedtls_ecp_point_init(&result);
    mbedtls_mpi_init(&m);
    mbedtls_mpi_init(&n);
    CHECK(mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1) == 0);
    CHECK(mbedtls_mpi_lset(&m, 7) == 0);
    CHECK(microzig_sw_ecp_mul_restartable(&grp, &other, &m, &grp.G, rng, &seed, NULL) == 0);
    const size_t unit_calls = microzig_test_ecc_unit_calls();
    for (size_t i = 0; i < count; ++i) {
        for (size_t j = 0; j < count; ++j) {
            CHECK(mbedtls_mpi_lset(&m, scalars[i]) == 0);
            CHECK(mbedtls_mpi_lset(&n, scalars[j]) == 0);
            const int status = microzig_sw_ecp_muladd_restartable(&grp, &expected, &m, &grp.G, &n, &other, NULL);
            size_t before = microzig_test_whole_calls();
            CHECK(mbedtls_ecp_muladd(&grp, &result, &m, &grp.G, &n, &other) == status);
            CHECK(microzig_test_whole_calls() == before);
            if (status == 0) CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
            before = microzig_test_whole_calls();
            CHECK(microzig_ecp_verify_muladd(&grp, &result, &m, &grp.G, &n, &other, NULL) == status);
            CHECK(microzig_test_whole_calls() - before == (size_t)(scalars[i] > 1 && scalars[j] > 1 ? 2 : 0));
            if (status == 0) CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
        }
    }
    /* The result may take the place of an operand. */
    CHECK(mbedtls_mpi_lset(&m, 1) == 0);
    CHECK(mbedtls_mpi_lset(&n, 2) == 0);
    CHECK(microzig_sw_ecp_muladd_restartable(&grp, &expected, &m, &grp.G, &n, &other, NULL) == 0);
    CHECK(mbedtls_ecp_muladd(&grp, &other, &m, &grp.G, &n, &other) == 0);
    CHECK(mbedtls_ecp_point_cmp(&other, &expected) == 0);
    CHECK(microzig_test_ecc_unit_calls() == unit_calls);

cleanup:
    mbedtls_ecp_group_free(&grp);
    mbedtls_ecp_point_free(&other);
    mbedtls_ecp_point_free(&expected);
    mbedtls_ecp_point_free(&result);
    mbedtls_mpi_free(&m);
    mbedtls_mpi_free(&n);
    return ret;
}

static int failing_rng(void *state, unsigned char *out, size_t len)
{
    (void) state;
    (void) out;
    (void) len;
    return -123;
}

int microzig_test_ecp_fallbacks(void)
{
    uint32_t seed = 1;
    mbedtls_ecp_group grp;
    mbedtls_ecp_point expected, result, invalid;
    mbedtls_mpi scalar, other;
    int ret = 0;
    mbedtls_ecp_group_init(&grp);
    mbedtls_ecp_point_init(&expected);
    mbedtls_ecp_point_init(&result);
    mbedtls_ecp_point_init(&invalid);
    mbedtls_mpi_init(&scalar);
    mbedtls_mpi_init(&other);
    CHECK(mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1) == 0);
    CHECK(mbedtls_mpi_lset(&scalar, 2) == 0);
    size_t calls = microzig_test_ecc_calls();
    CHECK(mbedtls_ecp_mul(&grp, &result, &scalar, &grp.G, NULL, NULL) == MBEDTLS_ERR_ECP_BAD_INPUT_DATA);
    CHECK(mbedtls_ecp_mul_restartable(&grp, &result, &scalar, &grp.G, rng, &seed,
                                      (mbedtls_ecp_restart_ctx *) &seed) == MBEDTLS_ERR_ECP_FEATURE_UNAVAILABLE);
    CHECK(mbedtls_ecp_mul(&grp, &result, &scalar, &invalid, rng, &seed) == MBEDTLS_ERR_ECP_INVALID_KEY);
    CHECK(mbedtls_ecp_copy(&invalid, &grp.G) == 0);
    CHECK(mbedtls_mpi_copy(&invalid.MBEDTLS_PRIVATE(X), &grp.P) == 0);
    CHECK(mbedtls_ecp_mul(&grp, &result, &scalar, &invalid, rng, &seed) == MBEDTLS_ERR_ECP_INVALID_KEY);
    CHECK(mbedtls_mpi_copy(&other, &grp.N) == 0);
    CHECK(mbedtls_ecp_mul(&grp, &result, &other, &grp.G, rng, &seed) == MBEDTLS_ERR_ECP_INVALID_KEY);
    CHECK(mbedtls_ecp_mul(&grp, &result, &scalar, &grp.G, failing_rng, NULL) == -123);
    CHECK(microzig_test_ecc_calls() == calls);

    CHECK(microzig_sw_ecp_mul_restartable(&grp, &expected, &scalar, &grp.G, rng, &seed, NULL) == 0);
    CHECK(microzig_test_ecc_calls() == calls);
    for (unsigned which = 0; which <= 2; ++which) {
        microzig_test_ecc_failure(which);
        size_t before = microzig_test_step_calls();
        CHECK(mbedtls_ecp_mul(&grp, &result, &scalar, &grp.G, rng, &seed) == 0);
        CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
        CHECK(which == 0 ? microzig_test_step_calls() > before : microzig_test_step_calls() == before + 1);
    }

    /* A hardware error and an impossible output both replay the original
     * muladd entirely in software. Neither invokes the available steps. */
    CHECK(microzig_sw_ecp_muladd_restartable(&grp, &expected, &scalar, &grp.G, &scalar, &grp.G, NULL) == 0);
    for (unsigned which = 3; which <= 6; ++which) {
        microzig_test_ecc_failure(which);
        const size_t before_steps = microzig_test_step_calls();
        const size_t before_whole = microzig_test_whole_calls();
        const int rc = microzig_ecp_verify_muladd(&grp, &result, &scalar, &grp.G, &scalar, &grp.G, NULL);
        if (which <= 4) {
            CHECK(rc == 0);
            CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
        } else {
            CHECK(rc == (which == 5 ? -123 : MBEDTLS_ERR_ECP_BAD_INPUT_DATA));
        }
        CHECK(microzig_test_step_calls() == before_steps);
        CHECK(microzig_test_whole_calls() == before_whole + 1);
    }

    microzig_test_ecc_failure(0);
    CHECK(mbedtls_mpi_lset(&scalar, 1) == 0);
    CHECK(mbedtls_mpi_lset(&other, -1) == 0);
    CHECK(mbedtls_ecp_copy(&result, &grp.G) == 0);
    CHECK(mbedtls_ecp_muladd(&grp, &result, &scalar, &result, &other, &grp.G) == 0);
    CHECK(mbedtls_ecp_is_zero(&result));
    CHECK(mbedtls_mpi_lset(&other, 0) == 0);
    CHECK(mbedtls_ecp_muladd_restartable(&grp, &result, &scalar, &grp.G, &other, &grp.G, NULL) == 0);
    CHECK(mbedtls_ecp_point_cmp(&result, &grp.G) == 0);

    mbedtls_ecp_group_free(&grp);
    CHECK(mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP192R1) == 0);
    calls = microzig_test_ecc_calls();
    CHECK(mbedtls_ecp_mul(&grp, &result, &scalar, &grp.G, rng, &seed) == 0);
    CHECK(mbedtls_ecp_point_cmp(&result, &grp.G) == 0);
    CHECK(microzig_test_ecc_calls() == calls);

cleanup:
    microzig_test_ecc_failure(0);
    mbedtls_ecp_group_free(&grp);
    mbedtls_ecp_point_free(&expected);
    mbedtls_ecp_point_free(&result);
    mbedtls_ecp_point_free(&invalid);
    mbedtls_mpi_free(&scalar);
    mbedtls_mpi_free(&other);
    return ret;
}

#endif

int microzig_test_ecp_allocator(void)
{
    return mbedtls_platform_set_calloc_free(calloc, free);
}

int microzig_test_ecdsa_deterministic(void)
{
    /* RFC 6979 A.2.5, P-256 with SHA-256 and the message "sample". */
    uint32_t seed = 1;
    unsigned char digest[32];
    mbedtls_ecp_keypair key;
    mbedtls_mpi r, s, expected;
    int ret = 0;
    mbedtls_ecp_keypair_init(&key);
    mbedtls_mpi_init(&r);
    mbedtls_mpi_init(&s);
    mbedtls_mpi_init(&expected);

    mbedtls_ecp_group *group = &key.MBEDTLS_PRIVATE(grp);
    mbedtls_mpi *d = &key.MBEDTLS_PRIVATE(d);
    CHECK(mbedtls_ecp_group_load(group, MBEDTLS_ECP_DP_SECP256R1) == 0);
    CHECK(mbedtls_mpi_read_string(d, 16, "c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721") == 0);
    CHECK(mbedtls_sha256((const unsigned char *) "sample", 6, digest, 0) == 0);
    CHECK(mbedtls_ecdsa_sign_det_ext(group, &r, &s, d, digest, sizeof(digest), MBEDTLS_MD_SHA256, rng, &seed) == 0);
    CHECK(mbedtls_mpi_read_string(&expected, 16, "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716") == 0);
    CHECK(mbedtls_mpi_cmp_mpi(&r, &expected) == 0);
    CHECK(mbedtls_mpi_read_string(&expected, 16, "f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8") == 0);
    CHECK(mbedtls_mpi_cmp_mpi(&s, &expected) == 0);
    CHECK(mbedtls_ecp_keypair_calc_public(&key, rng, &seed) == 0);
    CHECK(mbedtls_ecdsa_verify(group, digest, sizeof(digest), &key.MBEDTLS_PRIVATE(Q), &r, &s) == 0);
cleanup:
    mbedtls_mpi_free(&expected);
    mbedtls_mpi_free(&s);
    mbedtls_mpi_free(&r);
    mbedtls_ecp_keypair_free(&key);
    return ret;
}
