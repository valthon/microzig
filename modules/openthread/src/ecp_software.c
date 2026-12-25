/* Compiled with the private namespace and without ECP_INTERNAL_ALT. */
#include "ecp.c"

#ifdef MICROZIG_ECP_FIXTURE
int microzig_test_sw_add_mixed(const mbedtls_ecp_group *group, mbedtls_ecp_point *out,
                              const mbedtls_ecp_point *p, const mbedtls_ecp_point *q)
{
    mbedtls_mpi tmp[4];
    mpi_init_many(tmp, 4);
    int ret = ecp_add_mixed(group, out, p, q, tmp);
    mpi_free_many(tmp, 4);
    return ret;
}

int microzig_test_sw_normalize_many(const mbedtls_ecp_group *group,
                                   mbedtls_ecp_point *table[], size_t count)
{
    return ecp_normalize_jac_many(group, table, count);
}
#endif
