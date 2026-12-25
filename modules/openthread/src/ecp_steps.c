#define MBEDTLS_ALLOW_PRIVATE_ACCESS
#include "ecp_provider.h"
#include "ecp_internal_alt.h"
#include <mbedtls/platform_util.h>

unsigned char mbedtls_internal_ecp_grp_capable(const mbedtls_ecp_group *group)
{
    return group->id == MBEDTLS_ECP_DP_SECP256R1;
}

int mbedtls_internal_ecp_init(const mbedtls_ecp_group *group)
{
    (void) group;
    return 0;
}

void mbedtls_internal_ecp_free(const mbedtls_ecp_group *group)
{
    (void) group;
}

static int step_status(const mbedtls_ecp_group *group, int rc)
{
    /* The dispatcher owns this foreground call and lends its group to ecp.c. */
    microzig_ecp_call *call = (microzig_ecp_call *) group;
    if (rc == MICROZIG_ECP_UNAVAILABLE && call->accepted) return MICROZIG_ECP_FAULT;
    if (rc == 0) call->accepted = 1;
    return rc;
}

static int encode(microzig_scalar *bytes, const mbedtls_mpi *value)
{
    if (mbedtls_mpi_cmp_int(value, 0) < 0) return MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    return mbedtls_mpi_write_binary(value, *bytes, sizeof(*bytes));
}

static int read_point(microzig_jacobian *out, const mbedtls_ecp_point *in)
{
    int rc = encode(&out->x, &in->X);
    if (rc == 0) rc = encode(&out->y, &in->Y);
    if (rc == 0) rc = encode(&out->z, &in->Z);
    return rc;
}

static int write_point(mbedtls_ecp_point *out, const microzig_jacobian *in)
{
    mbedtls_ecp_point candidate;
    mbedtls_ecp_point_init(&candidate);
    int rc = mbedtls_mpi_read_binary(&candidate.Z, in->z, sizeof(in->z));
    if (rc == 0 && mbedtls_ecp_is_zero(&candidate)) {
        rc = mbedtls_ecp_set_zero(&candidate);
    } else if (rc == 0) {
        rc = mbedtls_mpi_read_binary(&candidate.X, in->x, sizeof(in->x));
        if (rc == 0) rc = mbedtls_mpi_read_binary(&candidate.Y, in->y, sizeof(in->y));
    }
    if (rc == 0) {
        mbedtls_ecp_point old = *out;
        *out = candidate;
        candidate = old;
    }
    mbedtls_ecp_point_free(&candidate);
    return rc;
}

int mbedtls_internal_ecp_double_jac(const mbedtls_ecp_group *group,
                                    mbedtls_ecp_point *out, const mbedtls_ecp_point *p)
{
    microzig_jacobian input, result;
    int rc = read_point(&input, p);
    if (rc == 0) rc = step_status(group, microzig_steps_double(&result, &input));
    if (rc == 0) rc = write_point(out, &result);
    mbedtls_platform_zeroize(&input, sizeof(input));
    mbedtls_platform_zeroize(&result, sizeof(result));
    return rc;
}

int mbedtls_internal_ecp_add_mixed(const mbedtls_ecp_group *group, mbedtls_ecp_point *out,
                                   const mbedtls_ecp_point *p, const mbedtls_ecp_point *q)
{
    if (q->Z.p == NULL) return MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    if (mbedtls_mpi_cmp_int(&q->Z, 0) == 0) {
        if (mbedtls_mpi_cmp_int(&p->Z, 0) == 0) return mbedtls_ecp_set_zero(out);
        return mbedtls_ecp_copy(out, p);
    }
    if (mbedtls_mpi_cmp_int(&q->Z, 1) != 0) return MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    if (mbedtls_mpi_cmp_int(&p->Z, 0) == 0) return mbedtls_ecp_copy(out, q);

    microzig_jacobian input, result;
    microzig_affine affine;
    int rc = read_point(&input, p);
    if (rc == 0) rc = encode(&affine.x, &q->X);
    if (rc == 0) rc = encode(&affine.y, &q->Y);
    if (rc == 0) rc = step_status(group, microzig_steps_add(&result, &input, &affine));
    if (rc == 0) rc = write_point(out, &result);
    mbedtls_platform_zeroize(&input, sizeof(input));
    mbedtls_platform_zeroize(&affine, sizeof(affine));
    mbedtls_platform_zeroize(&result, sizeof(result));
    return rc;
}

int mbedtls_internal_ecp_normalize_jac(const mbedtls_ecp_group *group, mbedtls_ecp_point *point)
{
    if (mbedtls_ecp_is_zero(point)) return MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    microzig_jacobian bytes;
    int rc = read_point(&bytes, point);
    if (rc == 0) rc = step_status(group, microzig_steps_normalize(&bytes));
    if (rc == 0) rc = write_point(point, &bytes);
    mbedtls_platform_zeroize(&bytes, sizeof(bytes));
    return rc;
}

int mbedtls_internal_ecp_normalize_jac_many(const mbedtls_ecp_group *group,
                                           mbedtls_ecp_point *table[], size_t count)
{
    for (size_t i = 0; i < count; ++i)
        if (mbedtls_ecp_is_zero(table[i])) return MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    for (size_t i = 0; i < count; ++i) {
        int rc = mbedtls_internal_ecp_normalize_jac(group, table[i]);
        if (rc != 0) return rc;
    }
    return 0;
}
