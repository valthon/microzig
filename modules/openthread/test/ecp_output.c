/* Rules of every build with a P-256 capability: an RNG error keeps its own
 * status, and a failed call leaves the caller's output unchanged
 * (docs/design/nrf-cc310.md, Test plan). */
#include "ecp_provider.h"
#include <mbedtls/error.h>
#include <mbedtls/platform.h>
#include <stdint.h>
#include <stdlib.h>

extern void microzig_test_ecc_failure(unsigned which);
extern void microzig_test_invalid_after(size_t calls);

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

#define CHECK(expr) do { if (!(expr)) { ret = __LINE__; goto cleanup; } } while (0)

int microzig_test_ecp_output_rules(void)
{
    mbedtls_ecp_group grp;
    mbedtls_ecp_point peer, untouched;
    mbedtls_mpi scalar, other;
    uint32_t seed = 3;
    int ret = 0;
    mbedtls_ecp_group_init(&grp);
    mbedtls_ecp_point_init(&peer);
    mbedtls_ecp_point_init(&untouched);
    mbedtls_mpi_init(&scalar);
    mbedtls_mpi_init(&other);
    CHECK(mbedtls_platform_set_calloc_free(calloc, free) == 0);
    microzig_test_ecc_failure(0);
    CHECK(mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_SECP256R1) == 0);
    CHECK(mbedtls_mpi_lset(&scalar, 3) == 0);
    CHECK(mbedtls_mpi_lset(&other, 5) == 0);
    CHECK(microzig_sw_ecp_mul_restartable(&grp, &peer, &scalar, &grp.G, rng, &seed, NULL) == 0);

    /* Mbed TLS maps MPI_NOT_ACCEPTABLE to ECP_RANDOM_FAILED inside its own
     * randomization; the dispatcher returns the callback's status. */
    static const int statuses[] = { -123, MBEDTLS_ERR_MPI_NOT_ACCEPTABLE };
    for (size_t i = 0; i < sizeof(statuses) / sizeof(statuses[0]); ++i) {
        int status = statuses[i];
        CHECK(mbedtls_ecp_copy(&untouched, &peer) == 0);
        CHECK(mbedtls_ecp_mul(&grp, &peer, &other, &peer, failing_rng, &status) == status);
        CHECK(mbedtls_ecp_point_cmp(&peer, &untouched) == 0);
    }

    /* A multiply-add that fails after its first step or whole call, with
     * the output aliasing an input, through both entries. */
    for (int entry = 0; entry < 2; ++entry) {
        CHECK(mbedtls_ecp_copy(&untouched, &peer) == 0);
        microzig_test_invalid_after(2);
        const int rc = entry == 0
            ? mbedtls_ecp_muladd(&grp, &peer, &other, &grp.G, &scalar, &peer)
            : microzig_ecp_verify_muladd(&grp, &peer, &other, &grp.G, &scalar, &peer, NULL);
        microzig_test_ecc_failure(0);
        CHECK(rc == MBEDTLS_ERR_ECP_BAD_INPUT_DATA);
        CHECK(mbedtls_ecp_point_cmp(&peer, &untouched) == 0);
    }

cleanup:
    microzig_test_ecc_failure(0);
    mbedtls_ecp_group_free(&grp);
    mbedtls_ecp_point_free(&peer);
    mbedtls_ecp_point_free(&untouched);
    mbedtls_mpi_free(&scalar);
    mbedtls_mpi_free(&other);
    return ret;
}
