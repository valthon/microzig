#include "ecp_provider.h"
#include "ecp_internal_alt.h"

int microzig_test_sw_add_mixed(const mbedtls_ecp_group *, mbedtls_ecp_point *,
                              const mbedtls_ecp_point *, const mbedtls_ecp_point *);
int microzig_test_sw_normalize_many(const mbedtls_ecp_group *, mbedtls_ecp_point *[], size_t);

int microzig_test_add_mixed(const mbedtls_ecp_group *group, mbedtls_ecp_point *out,
                           const mbedtls_ecp_point *p, const mbedtls_ecp_point *q, int hardware)
{
    if (!hardware) return microzig_test_sw_add_mixed(group, out, p, q);
    microzig_ecp_call call = { .group = *group };
    return mbedtls_internal_ecp_add_mixed(&call.group, out, p, q);
}

int microzig_test_normalize_many(const mbedtls_ecp_group *group,
                                mbedtls_ecp_point *table[], size_t count, int hardware)
{
    if (!hardware) return microzig_test_sw_normalize_many(group, table, count);
    microzig_ecp_call call = { .group = *group };
    return mbedtls_internal_ecp_normalize_jac_many(&call.group, table, count);
}
