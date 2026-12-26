#include <mbedtls/ecp.h>
#include <mbedtls/platform_util.h>

extern int microzig_ot_p256_multiply(const unsigned char scalar[32],
                                     const unsigned char x[32], const unsigned char y[32],
                                     unsigned char out_x[32], unsigned char out_y[32]);

int mbedtls_ecp_mul_restartable_sw(mbedtls_ecp_group *, mbedtls_ecp_point *,
                                  const mbedtls_mpi *, const mbedtls_ecp_point *,
                                  mbedtls_f_rng_t *, void *, mbedtls_ecp_restart_ctx *);
int mbedtls_ecp_muladd_restartable_sw(mbedtls_ecp_group *, mbedtls_ecp_point *,
                                     const mbedtls_mpi *, const mbedtls_ecp_point *,
                                     const mbedtls_mpi *, const mbedtls_ecp_point *,
                                     mbedtls_ecp_restart_ctx *);

static int multiply(mbedtls_ecp_point *result, const mbedtls_mpi *scalar,
                    const mbedtls_ecp_point *point)
{
    unsigned char k[32], x[32], y[32], out_x[32], out_y[32];
    if (mbedtls_mpi_cmp_int(scalar, 0) <= 0 ||
        mbedtls_mpi_cmp_int(&point->MBEDTLS_PRIVATE(Z), 1) != 0 ||
        mbedtls_mpi_cmp_int(&point->MBEDTLS_PRIVATE(X), 0) < 0 ||
        mbedtls_mpi_cmp_int(&point->MBEDTLS_PRIVATE(Y), 0) < 0 ||
        mbedtls_mpi_write_binary(&point->MBEDTLS_PRIVATE(X), x, sizeof(x)) != 0 ||
        mbedtls_mpi_write_binary(&point->MBEDTLS_PRIVATE(Y), y, sizeof(y)) != 0 ||
        mbedtls_mpi_write_binary(scalar, k, sizeof(k)) != 0)
        return MBEDTLS_ERR_ECP_BAD_INPUT_DATA;

    int ret = microzig_ot_p256_multiply(k, x, y, out_x, out_y);
    mbedtls_platform_zeroize(k, sizeof(k));
    if (ret != 0) return ret;
    if ((ret = mbedtls_mpi_read_binary(&result->MBEDTLS_PRIVATE(X), out_x, sizeof(out_x))) != 0 ||
        (ret = mbedtls_mpi_read_binary(&result->MBEDTLS_PRIVATE(Y), out_y, sizeof(out_y))) != 0)
        return ret;
    return mbedtls_mpi_lset(&result->MBEDTLS_PRIVATE(Z), 1);
}

// Replaces a term of a linear combination with its product times one. ecp.c copies or negates a
// point it is to multiply by 0, 1 or -1, so such a term stays as it is and needs no multiplication.
static int multiply_term(mbedtls_ecp_point *product, const mbedtls_mpi *one,
                         const mbedtls_mpi **scalar, const mbedtls_ecp_point **point)
{
    if (mbedtls_mpi_cmp_int(*scalar, -1) >= 0 && mbedtls_mpi_cmp_int(*scalar, 1) <= 0) return 0;
    const int ret = multiply(product, *scalar, *point);
    if (ret != 0) return ret;
    *scalar = one;
    *point = product;
    return 0;
}

int mbedtls_ecp_mul_restartable(mbedtls_ecp_group *grp, mbedtls_ecp_point *r,
                               const mbedtls_mpi *m, const mbedtls_ecp_point *p,
                               mbedtls_f_rng_t *rng, void *rng_ctx, mbedtls_ecp_restart_ctx *rs)
{
    if (grp->id == MBEDTLS_ECP_DP_SECP256R1 && rng != NULL && rs == NULL) {
        mbedtls_ecp_point temp;
        mbedtls_ecp_point_init(&temp);
        int ret = multiply(&temp, m, p);
        if (ret == 0) {
            mbedtls_ecp_point old = *r;
            *r = temp;
            temp = old;
        }
        mbedtls_ecp_point_free(&temp);
        if (ret == 0) return 0;
    }
    return mbedtls_ecp_mul_restartable_sw(grp, r, m, p, rng, rng_ctx, rs);
}

int mbedtls_ecp_muladd_restartable(mbedtls_ecp_group *grp, mbedtls_ecp_point *r,
                                  const mbedtls_mpi *m, const mbedtls_ecp_point *p,
                                  const mbedtls_mpi *n, const mbedtls_ecp_point *q,
                                  mbedtls_ecp_restart_ctx *rs)
{
    if (grp->id == MBEDTLS_ECP_DP_SECP256R1 && rs == NULL) {
        mbedtls_ecp_point mp, nq, sum;
        mbedtls_mpi one;
        mbedtls_ecp_point_init(&mp);
        mbedtls_ecp_point_init(&nq);
        mbedtls_ecp_point_init(&sum);
        mbedtls_mpi_init(&one);
        const mbedtls_mpi *mk = m, *nk = n;
        const mbedtls_ecp_point *mpoint = p, *npoint = q;
        int ret = mbedtls_mpi_lset(&one, 1);
        if (ret == 0) ret = multiply_term(&mp, &one, &mk, &mpoint);
        if (ret == 0) ret = multiply_term(&nq, &one, &nk, &npoint);
        if (ret == 0)
            ret = mbedtls_ecp_muladd_restartable_sw(grp, &sum, mk, mpoint, nk, npoint, NULL);
        if (ret == 0) {
            mbedtls_ecp_point old = *r;
            *r = sum;
            sum = old;
        }
        mbedtls_mpi_free(&one);
        mbedtls_ecp_point_free(&sum);
        mbedtls_ecp_point_free(&nq);
        mbedtls_ecp_point_free(&mp);
        if (ret == 0) return 0;
    }
    return mbedtls_ecp_muladd_restartable_sw(grp, r, m, p, n, q, rs);
}

int mbedtls_ecp_mul(mbedtls_ecp_group *grp, mbedtls_ecp_point *r,
                   const mbedtls_mpi *m, const mbedtls_ecp_point *p,
                   mbedtls_f_rng_t *rng, void *rng_ctx)
{
    return mbedtls_ecp_mul_restartable(grp, r, m, p, rng, rng_ctx, NULL);
}

int mbedtls_ecp_muladd(mbedtls_ecp_group *grp, mbedtls_ecp_point *r,
                      const mbedtls_mpi *m, const mbedtls_ecp_point *p,
                      const mbedtls_mpi *n, const mbedtls_ecp_point *q)
{
    return mbedtls_ecp_muladd_restartable(grp, r, m, p, n, q, NULL);
}
