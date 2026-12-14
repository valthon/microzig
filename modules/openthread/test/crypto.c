#include <mbedtls/ecdsa.h>
#include <mbedtls/ecjpake.h>
#include <mbedtls/pk.h>
#include <mbedtls/platform.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

extern size_t microzig_test_ecc_calls(void);
extern void microzig_test_ecc_failure(unsigned which);
extern int mbedtls_pk_ecc_set_pubkey_from_prv(mbedtls_pk_context *,
                                             const unsigned char *, size_t,
                                             mbedtls_f_rng_t *, void *);
extern int mbedtls_ecp_mul_restartable_sw(mbedtls_ecp_group *, mbedtls_ecp_point *,
                                          const mbedtls_mpi *, const mbedtls_ecp_point *,
                                          mbedtls_f_rng_t *, void *, mbedtls_ecp_restart_ctx *);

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

    ROUTE(mbedtls_ecp_gen_key(MBEDTLS_ECP_DP_SECP256R1, &key, rng, &seed), 1);
    ROUTE(mbedtls_ecp_check_pub_priv(&key, &key, rng, &seed), 1);
    ROUTE(mbedtls_ecp_keypair_calc_public(&key, rng, &seed), 1);
    ROUTE(mbedtls_ecdsa_sign(&key.MBEDTLS_PRIVATE(grp), &r, &s, &key.MBEDTLS_PRIVATE(d),
                             hash, sizeof(hash), rng, &seed), 1);
    ROUTE(mbedtls_ecdsa_verify(&key.MBEDTLS_PRIVATE(grp), hash, sizeof(hash),
                               &key.MBEDTLS_PRIVATE(Q), &r, &s), 2);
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

cleanup:
    mbedtls_ecjpake_free(&client);
    mbedtls_ecjpake_free(&server);
    mbedtls_pk_free(&pk);
    mbedtls_ecp_keypair_free(&key);
    mbedtls_mpi_free(&r);
    mbedtls_mpi_free(&s);
    return ret;
}

int microzig_test_ecp_fallbacks(void)
{
    uint32_t seed = 1;
    mbedtls_ecp_group grp;
    mbedtls_ecp_point expected, result;
    mbedtls_mpi scalar;
    int ret = 0;
    mbedtls_ecp_group_init(&grp);
    mbedtls_ecp_point_init(&expected);
    mbedtls_ecp_point_init(&result);
    mbedtls_mpi_init(&scalar);
    CHECK(mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1) == 0);
    CHECK(mbedtls_mpi_lset(&scalar, 2) == 0);
    size_t calls = microzig_test_ecc_calls();
    CHECK(mbedtls_ecp_mul(&grp, &result, &scalar, &grp.G, NULL, NULL) == MBEDTLS_ERR_ECP_BAD_INPUT_DATA);
    CHECK(microzig_test_ecc_calls() == calls);
    CHECK(mbedtls_ecp_mul_restartable_sw(&grp, &expected, &scalar, &grp.G, rng, &seed, NULL) == 0);
    for (unsigned which = 0; which <= 5; ++which) {
        microzig_test_ecc_failure(which);
        ROUTE(mbedtls_ecp_mul(&grp, &result, &scalar, &grp.G, rng, &seed), 1);
        CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
    }
    CHECK(mbedtls_mpi_lset(&scalar, 3) == 0);
    CHECK(mbedtls_ecp_mul_restartable_sw(&grp, &expected, &scalar, &grp.G, rng, &seed, NULL) == 0);
    CHECK(mbedtls_mpi_lset(&scalar, 1) == 0);
    for (unsigned which = 0; which <= 5; ++which) {
        microzig_test_ecc_failure(which);
        CHECK(mbedtls_mpi_lset(&result.MBEDTLS_PRIVATE(Z), 1) == 0);
        CHECK(mbedtls_ecp_point_cmp(&result, &expected) != 0);
        mbedtls_mpi twice;
        mbedtls_mpi_init(&twice);
        int add_result = mbedtls_mpi_lset(&twice, 2);
        const size_t before_add = microzig_test_ecc_calls();
        if (add_result == 0)
            add_result = mbedtls_ecp_muladd(&grp, &result, &scalar, &grp.G, &twice, &grp.G);
        mbedtls_mpi_free(&twice);
        CHECK(add_result == 0);
        CHECK(microzig_test_ecc_calls() > before_add);
        CHECK(mbedtls_ecp_point_cmp(&result, &expected) == 0);
        CHECK(mbedtls_ecp_copy(&result, &grp.G) == 0);
    }
    microzig_test_ecc_failure(0);
    CHECK(mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP192R1) == 0);
    size_t before = microzig_test_ecc_calls();
    CHECK(mbedtls_ecp_mul(&grp, &result, &scalar, &grp.G, rng, &seed) == 0);
    CHECK(mbedtls_ecp_point_cmp(&result, &grp.G) == 0);
    CHECK(microzig_test_ecc_calls() == before);

cleanup:
    microzig_test_ecc_failure(0);
    mbedtls_ecp_group_free(&grp);
    mbedtls_ecp_point_free(&expected);
    mbedtls_ecp_point_free(&result);
    mbedtls_mpi_free(&scalar);
    return ret;
}

int microzig_test_ecp_allocator(void)
{
    return mbedtls_platform_set_calloc_free(calloc, free);
}
