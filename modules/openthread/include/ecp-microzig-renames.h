/* Force included in ecp.c alone. Calls to the weak wrappers remain
 * interposable, including calls originating in ecp.c. */
#define mbedtls_ecp_mul_restartable mbedtls_ecp_mul_restartable_sw
#define mbedtls_ecp_muladd_restartable mbedtls_ecp_muladd_restartable_sw
#pragma weak mbedtls_ecp_mul
#pragma weak mbedtls_ecp_muladd
