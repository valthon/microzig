#ifndef MICROZIG_ECP_PROVIDER_H
#define MICROZIG_ECP_PROVIDER_H

#include <mbedtls/ecp.h>

typedef unsigned char microzig_scalar[32];
typedef struct { microzig_scalar x, y; } microzig_affine;
typedef struct { microzig_scalar x, y, z; } microzig_jacobian;

/* Reserved between the module's C and Zig glue. Never returned to TLS. */
enum { MICROZIG_ECP_UNAVAILABLE = 1, MICROZIG_ECP_FAULT = 2, MICROZIG_ECP_RNG = 3 };

/* The upstream point hooks see this group for the duration of a scalar call. */
typedef struct {
    mbedtls_ecp_group group;
    unsigned char accepted;
} microzig_ecp_call;

/* Bits of microzig_ecp_has_multiply: the mode is bound, and the provider also
 * takes terms by the group's generator object. */
enum { MICROZIG_ECP_BOUND = 1, MICROZIG_ECP_GENERATOR = 2 };

int microzig_ecp_has_multiply(int is_public);
int microzig_ecp_handle_fault(void);
/* 1 when the affine point, both coordinates below p, satisfies P-256's
 * equation; constant time in the coordinates. */
int microzig_ecp_on_curve(const microzig_affine *);
int microzig_ecp_multiply(microzig_affine *, const microzig_scalar *,
                          const microzig_affine *, int, mbedtls_f_rng_t *, void *, int *);

int microzig_steps_double(microzig_jacobian *, const microzig_jacobian *);
int microzig_steps_add(microzig_jacobian *, const microzig_jacobian *, const microzig_affine *);
int microzig_steps_normalize(microzig_jacobian *);

#define MICROZIG_MUL_ARGS mbedtls_ecp_group *group, mbedtls_ecp_point *out, \
    const mbedtls_mpi *scalar, const mbedtls_ecp_point *point, mbedtls_f_rng_t *rng, \
    void *rng_ctx, mbedtls_ecp_restart_ctx *restart
#define MICROZIG_MULADD_ARGS mbedtls_ecp_group *group, mbedtls_ecp_point *out, \
    const mbedtls_mpi *m, const mbedtls_ecp_point *p, const mbedtls_mpi *n, \
    const mbedtls_ecp_point *q, mbedtls_ecp_restart_ctx *restart

int microzig_step_mul(MICROZIG_MUL_ARGS);
int microzig_step_muladd(MICROZIG_MULADD_ARGS);
int microzig_sw_ecp_mul_restartable(MICROZIG_MUL_ARGS);
int microzig_sw_ecp_muladd_restartable(MICROZIG_MULADD_ARGS);
int microzig_ecp_verify_muladd(MICROZIG_MULADD_ARGS);

#endif
