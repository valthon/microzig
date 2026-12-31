#define MBEDTLS_ALLOW_PRIVATE_ACCESS
#include "ecp_provider.h"
#include <mbedtls/error.h>
#include <mbedtls/platform.h>
#include <mbedtls/platform_util.h>
#include "bignum_core.h"
#include "constant_time_internal.h"
#include <openthread/platform/crypto.h>
#include <stdint.h>

static void commit(mbedtls_ecp_point *out, mbedtls_ecp_point *candidate)
{
    mbedtls_ecp_point old = *out;
    *out = *candidate;
    *candidate = old;
}

static int read_affine(mbedtls_ecp_point *point, const microzig_affine *bytes)
{
    int rc = mbedtls_mpi_read_binary(&point->X, bytes->x, sizeof(bytes->x));
    if (rc == 0) rc = mbedtls_mpi_read_binary(&point->Y, bytes->y, sizeof(bytes->y));
    if (rc == 0) rc = mbedtls_mpi_lset(&point->Z, 1);
    return rc;
}

static int supports_p256(const mbedtls_ecp_group *group)
{
#if defined(MICROZIG_ECP_STEPS) || defined(MICROZIG_ECP_MULTIPLY)
    return group->id == MBEDTLS_ECP_DP_SECP256R1;
#else
    (void) group;
    return 0;
#endif
}

/* A scalar and a coordinate are both 32 bytes, one fixed width of limbs. */
#define P256_LIMBS (sizeof(microzig_scalar) / sizeof(mbedtls_mpi_uint))
_Static_assert(sizeof(((microzig_affine *) 0)->x) == sizeof(microzig_scalar), "one P-256 width");

/* Copies the low P256_LIMBS limbs of `value` into `limbs` and returns the OR
 * of the rest. Every limb is read once and the branch takes the loop index
 * only, so the time depends on the limb count `value->n` and not on a value. */
static mbedtls_mpi_uint split_limbs(const mbedtls_mpi *value, mbedtls_mpi_uint limbs[P256_LIMBS])
{
    mbedtls_mpi_uint high = 0;
    for (size_t i = 0; i < P256_LIMBS; ++i) limbs[i] = 0;
    for (size_t i = 0; i < value->n; ++i) {
        if (i < P256_LIMBS) limbs[i] = value->p[i];
        else high |= value->p[i];
    }
    return high;
}

/* The sign of `value` as a mask: s is 1 or -1, and bit 1 is set only for -1
 * (bignum.c:71). */
static mbedtls_ct_condition_t negative_sign(const mbedtls_mpi *value)
{
    return mbedtls_ct_bool(((mbedtls_ct_uint_t) value->s & 2) >> 1);
}

/* Writes fixed-width limbs as 32 big-endian bytes. */
static void write_limbs(const mbedtls_mpi_uint limbs[P256_LIMBS], unsigned char bytes[32])
{
    for (size_t j = 0; j < 32; ++j) {
        const mbedtls_mpi_uint limb = limbs[j / sizeof(mbedtls_mpi_uint)];
        bytes[32 - 1 - j] = (unsigned char) (limb >> (8 * (j % sizeof(mbedtls_mpi_uint))));
    }
}

/* Validates a P-256 scalar term and writes its magnitude to `bytes`, big
 * endian. The verdicts and the error code are those of upstream's
 * mbedtls_ecp_check_privkey for a short Weierstrass group, 1 <= d <= n - 1
 * (ecp.c:3043-3050); with `allow_shortcuts`, also 0 and -1, the values
 * mbedtls_ecp_mul_shortcuts takes (ecp.c:2746-2752). Upstream's check compares with
 * mbedtls_mpi_cmp_int and mbedtls_mpi_cmp_mpi, which scan for the top
 * nonzero limb (bignum.c:944-948). Here the time depends on the limb count
 * `d->n` alone: the limbs are split at a fixed width, the sign is read as a
 * mask, the order comparison is mbedtls_mpi_core_lt_ct, and only the final
 * verdict is branched on. */
static int read_scalar(const mbedtls_ecp_group *group, const mbedtls_mpi *d, int allow_shortcuts,
                       microzig_scalar bytes)
{
    mbedtls_mpi_uint limbs[P256_LIMBS], order[P256_LIMBS];
    const mbedtls_mpi_uint high = split_limbs(d, limbs);
    (void) split_limbs(&group->N, order);

    mbedtls_mpi_uint rest = high;
    for (size_t i = 1; i < P256_LIMBS; ++i) rest |= limbs[i];
    const mbedtls_ct_condition_t negative = negative_sign(d);
    const mbedtls_ct_condition_t small = mbedtls_ct_bool_not(mbedtls_ct_bool(rest));
    const mbedtls_ct_condition_t zero = mbedtls_ct_bool_and(small, mbedtls_ct_bool_not(mbedtls_ct_bool(limbs[0])));
    const mbedtls_ct_condition_t one = mbedtls_ct_bool_and(small, mbedtls_ct_uint_eq(limbs[0], 1));
    const mbedtls_ct_condition_t in_order = mbedtls_ct_bool_and(
        mbedtls_ct_bool_not(mbedtls_ct_bool(high)), mbedtls_mpi_core_lt_ct(limbs, order, P256_LIMBS));
    mbedtls_ct_condition_t valid = mbedtls_ct_bool_and(
        in_order, mbedtls_ct_bool_not(mbedtls_ct_bool_or(negative, zero)));
    if (allow_shortcuts)
        valid = mbedtls_ct_bool_or(valid, mbedtls_ct_bool_or(zero, mbedtls_ct_bool_and(negative, one)));

    write_limbs(limbs, bytes);
    mbedtls_platform_zeroize(limbs, sizeof(limbs));
    const int rc = mbedtls_ct_error_if_else_0(mbedtls_ct_bool_not(valid), MBEDTLS_ERR_ECP_INVALID_KEY);
    if (rc != 0) mbedtls_platform_zeroize(bytes, sizeof(microzig_scalar));
    return rc;
}

/* Reads one coordinate into fixed-width limbs: whether 0 <= c < p, as upstream's
 * mbedtls_mpi_cmp_int and mbedtls_mpi_cmp_mpi decide it (ecp.c:2702-2705). A
 * negative zero compares equal to 0 there and is in range here too. */
static mbedtls_ct_condition_t read_coordinate(const mbedtls_mpi *value, const mbedtls_mpi_uint prime[P256_LIMBS],
                                              mbedtls_mpi_uint limbs[P256_LIMBS])
{
    const mbedtls_mpi_uint high = split_limbs(value, limbs);
    mbedtls_mpi_uint any = high;
    for (size_t i = 0; i < P256_LIMBS; ++i) any |= limbs[i];
    const mbedtls_ct_condition_t below_zero = mbedtls_ct_bool_and(negative_sign(value), mbedtls_ct_bool(any));
    const mbedtls_ct_condition_t below_prime = mbedtls_ct_bool_and(
        mbedtls_ct_bool_not(mbedtls_ct_bool(high)), mbedtls_mpi_core_lt_ct(limbs, prime, P256_LIMBS));
    return mbedtls_ct_bool_and(below_prime, mbedtls_ct_bool_not(below_zero));
}

/* Validates a P-256 point term and writes its affine coordinates to `bytes`,
 * big endian. The verdicts and the error code are those of upstream's
 * mbedtls_ecp_check_pubkey for a short Weierstrass group: Z = 1
 * (ecp.c:3001-3004), 0 <= X, Y < p (ecp.c:2701-2707) and Y^2 = X^3 - 3X + b
 * (ecp.c:2709-2720). Upstream compares with mbedtls_mpi_cmp_int and
 * mbedtls_mpi_cmp_mpi, which scan for the top nonzero limb (bignum.c:944-948),
 * and reduces with the MPI arithmetic. Here each coordinate is read at a fixed
 * width as in read_scalar, a coordinate out of range is replaced by zero so the
 * field sees canonical bytes, the curve equation is p256-ct's constant-time
 * arithmetic in the bridge (ecp_bridge.zig, through ecp_checks.zig's
 * valid_affine), and only the final verdict is branched on. The time depends on the limb counts of X, Y and Z alone.
 * Upstream's one other outcome, an allocation failure in its arithmetic, has
 * no counterpart: nothing here allocates. */
static int read_point(const mbedtls_ecp_group *group, const mbedtls_ecp_point *point, microzig_affine *bytes)
{
    mbedtls_mpi_uint x[P256_LIMBS], y[P256_LIMBS], z[P256_LIMBS], prime[P256_LIMBS];
    (void) split_limbs(&group->P, prime);
    const mbedtls_ct_condition_t in_range = mbedtls_ct_bool_and(read_coordinate(&point->X, prime, x),
                                                                read_coordinate(&point->Y, prime, y));

    mbedtls_mpi_uint z_rest = split_limbs(&point->Z, z);
    for (size_t i = 1; i < P256_LIMBS; ++i) z_rest |= z[i];
    const mbedtls_ct_condition_t z_one = mbedtls_ct_bool_and(
        mbedtls_ct_bool_not(negative_sign(&point->Z)),
        mbedtls_ct_bool_and(mbedtls_ct_bool_not(mbedtls_ct_bool(z_rest)), mbedtls_ct_uint_eq(z[0], 1)));

    for (size_t i = 0; i < P256_LIMBS; ++i) {
        x[i] = mbedtls_ct_mpi_uint_if_else_0(in_range, x[i]);
        y[i] = mbedtls_ct_mpi_uint_if_else_0(in_range, y[i]);
    }
    write_limbs(x, bytes->x);
    write_limbs(y, bytes->y);
    mbedtls_platform_zeroize(x, sizeof(x));
    mbedtls_platform_zeroize(y, sizeof(y));
    const mbedtls_ct_condition_t on_curve = mbedtls_ct_bool((mbedtls_ct_uint_t) microzig_ecp_on_curve(bytes));
    const mbedtls_ct_condition_t valid = mbedtls_ct_bool_and(z_one, mbedtls_ct_bool_and(in_range, on_curve));
    const int rc = mbedtls_ct_error_if_else_0(mbedtls_ct_bool_not(valid), MBEDTLS_ERR_ECP_INVALID_KEY);
    if (rc != 0) mbedtls_platform_zeroize(bytes, sizeof(*bytes));
    return rc;
}

/* A term's point and scalar, each checked and converted in constant time, the
 * point first as before. Both modes share this path; on a rejected term
 * neither output holds a value. */
static int check_term(const mbedtls_ecp_group *group, const mbedtls_mpi *scalar,
                      const mbedtls_ecp_point *point, int allow_shortcuts, microzig_scalar bytes,
                      microzig_affine *affine)
{
    int rc = read_point(group, point, affine);
    if (rc == 0) rc = read_scalar(group, scalar, allow_shortcuts, bytes);
    if (rc != 0) mbedtls_platform_zeroize(affine, sizeof(*affine));
    return rc;
}

/* The scalar and the point arrive as check_term's bytes. The bridge checks the
 * result's curve equation in constant time (ecp_bridge.zig) and reports a
 * point off the curve as MICROZIG_ECP_FAULT, so the result is read back
 * unchecked. */
static int whole(mbedtls_ecp_point *out, const microzig_scalar *k, const microzig_affine *input,
                 int is_public, mbedtls_f_rng_t *rng, void *rng_ctx, int *rng_error)
{
    microzig_affine output;
    int rc = microzig_ecp_multiply(&output, k, input, is_public, rng, rng_ctx, rng_error);
    if (rc == 0) rc = read_affine(out, &output);
    mbedtls_platform_zeroize(&output, sizeof(output));
    return rc;
}

/* Keep raw RNG errors distinct from the step bridge's internal statuses. */
typedef struct {
    mbedtls_f_rng_t *rng;
    void *context;
    int error;
} rng_state;

static int track_rng(void *ptr, unsigned char *out, size_t size)
{
    rng_state *state = ptr;
    state->error = state->rng(state->context, out, size);
    return state->error;
}

static int recoverable(int status)
{
    return status == MICROZIG_ECP_UNAVAILABLE ||
        (status == MICROZIG_ECP_FAULT && microzig_ecp_handle_fault());
}

/* The image RNG: OpenThread's crypto generator in the f_rng shape, for the
 * secret muladd terms, which Mbed TLS's muladd API gives no RNG. Any
 * OpenThread error becomes MBEDTLS_ERR_ECP_RANDOM_FAILED and fails the
 * request closed (the dispatcher maps MICROZIG_ECP_RNG to it, never to
 * software). The generator's seed is guarded by its entropy source:
 * every otPlatEntropyGet an image links fills the buffer or does not return. */
static int microzig_image_rng(void *ctx, unsigned char *out, size_t size)
{
    (void) ctx;
    while (size > 0) {
        const uint16_t chunk = size > UINT16_MAX ? UINT16_MAX : (uint16_t) size;
        if (otPlatCryptoRandomGet(out, chunk) != OT_ERROR_NONE) return MBEDTLS_ERR_ECP_RANDOM_FAILED;
        out += chunk;
        size -= chunk;
    }
    return 0;
}

/* Whether a checked term's magnitude is above one, read from check_term's
 * bytes as one mask over all 32 of them: the time does not depend on the
 * value, and the caller branches only on the verdict, the one upstream's
 * mbedtls_ecp_mul_shortcuts also branches on (ecp.c:2746-2752). A checked term
 * is negative only at -1 (read_scalar), so a magnitude above one is a scalar
 * above one. */
static int above_one(const microzig_scalar bytes)
{
    mbedtls_ct_uint_t rest = bytes[sizeof(microzig_scalar) - 1] & 0xFE;
    for (size_t i = 0; i + 1 < sizeof(microzig_scalar); ++i) rest |= bytes[i];
    return (int) mbedtls_ct_uint_if_else_0(mbedtls_ct_bool(rest), 1);
}

/* Only the accelerated scalar path can have populated the group's comb cache. */
static void clear_cache(mbedtls_ecp_group *group)
{
    mbedtls_ecp_point *table = group->T;
    size_t count = group->T_size;
    /* A zero size denotes Mbed TLS's immutable, built-in comb table. */
    if (table == NULL || count == 0) return;
    group->T = NULL;
    group->T_size = 0;
    for (size_t i = 0; i < count; ++i) mbedtls_ecp_point_free(&table[i]);
    mbedtls_free(table);
}

/* Whether the provider takes a term, from the mode query's answer. A generator
 * term is one whose point argument is the group's generator object: the
 * decision compares one address and reads no coordinate. */
static int takes(int answer, const mbedtls_ecp_group *group, const mbedtls_ecp_point *point)
{
    if (!(answer & MICROZIG_ECP_BOUND)) return 0;
    return point != &group->G || (answer & MICROZIG_ECP_GENERATOR);
}

int mbedtls_ecp_mul_restartable(MICROZIG_MUL_ARGS)
{
    if (restart != NULL) return MBEDTLS_ERR_ECP_FEATURE_UNAVAILABLE;
    if (rng == NULL) return MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    if (!supports_p256(group))
        return microzig_step_mul(group, out, scalar, point, rng, rng_ctx, NULL);

    microzig_scalar k;
    microzig_affine input;
    int rc = check_term(group, scalar, point, 0, k, &input);
    if (rc != 0) return rc;
    mbedtls_ecp_point candidate;
    mbedtls_ecp_point_init(&candidate);
    int rng_error = 0;
    rc = MICROZIG_ECP_UNAVAILABLE;
    if (takes(microzig_ecp_has_multiply(0), group, point))
        rc = whole(&candidate, &k, &input, 0, rng, rng_ctx, &rng_error);
    mbedtls_platform_zeroize(k, sizeof(k));
    mbedtls_platform_zeroize(&input, sizeof(input));
    if (rc == MICROZIG_ECP_UNAVAILABLE) {
        rng_state tracked = { rng, rng_ctx, 0 };
        microzig_ecp_call call = { .group = *group };
        rc = microzig_step_mul(&call.group, &candidate, scalar, point, track_rng, &tracked, NULL);
        *group = call.group;
        if (tracked.error != 0) {
            rng_error = tracked.error;
            rc = MICROZIG_ECP_RNG;
        }
        if (rc != 0) clear_cache(group);
    }
    if (recoverable(rc)) {
        mbedtls_ecp_group fresh;
        mbedtls_ecp_group_init(&fresh);
        rc = mbedtls_ecp_group_load(&fresh, group->id);
        if (rc == 0)
            rc = microzig_sw_ecp_mul_restartable(&fresh, &candidate, scalar, point, rng, rng_ctx, NULL);
        mbedtls_ecp_group_free(&fresh);
    } else if (rc == MICROZIG_ECP_FAULT) {
        rc = MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED;
    } else if (rc == MICROZIG_ECP_RNG) {
        rc = rng_error;
    }
    if (rc == 0) commit(out, &candidate);
    mbedtls_ecp_point_free(&candidate);
    return rc;
}

static int dispatch_muladd(MICROZIG_MULADD_ARGS, int is_public)
{
    if (restart != NULL) return MBEDTLS_ERR_ECP_FEATURE_UNAVAILABLE;
    if (!supports_p256(group))
        return microzig_step_muladd(group, out, m, p, n, q, NULL);

    /* km and kn hold magnitudes: they reach `whole` only for terms above 1.
     * A public request is taken whole only when both scalars are above one; a
     * secret request takes each term above one on its own, blinded with the
     * image RNG. */
    microzig_scalar km, kn;
    microzig_affine ap, aq;
    int rc = check_term(group, m, p, 1, km, &ap);
    if (rc == 0) rc = check_term(group, n, q, 1, kn, &aq);
    if (rc != 0) {
        mbedtls_platform_zeroize(km, sizeof(km));
        mbedtls_platform_zeroize(&ap, sizeof(ap));
        return rc;
    }

    mbedtls_ecp_point candidate;
    mbedtls_ecp_point_init(&candidate);
    rc = MICROZIG_ECP_UNAVAILABLE;
    int rng_error = 0;
    const int answer = microzig_ecp_has_multiply(is_public);
    int take_p = takes(answer, group, p), take_q = takes(answer, group, q);
    if (take_p || take_q) {
        const int big_m = above_one(km), big_n = above_one(kn);
        if (is_public) {
            take_p = take_p && big_m && big_n;
            take_q = take_q && big_m && big_n;
        } else {
            take_p = take_p && big_m;
            take_q = take_q && big_n;
        }
    }
    mbedtls_f_rng_t *const term_rng = is_public ? NULL : microzig_image_rng;
    if (take_p || take_q) {
        mbedtls_ecp_point mp, nq;
        mbedtls_mpi one;
        mbedtls_ecp_point_init(&mp);
        mbedtls_ecp_point_init(&nq);
        mbedtls_mpi_init(&one);
        rc = mbedtls_mpi_lset(&one, 1);
        if (take_p && take_q) {
            if (rc == 0) rc = whole(&mp, &km, &ap, is_public, term_rng, NULL, &rng_error);
            if (rc == 0) {
                rc = whole(&nq, &kn, &aq, is_public, term_rng, NULL, &rng_error);
                if (rc == MICROZIG_ECP_UNAVAILABLE) rc = MICROZIG_ECP_FAULT;
            }
            if (rc == 0)
                rc = microzig_sw_ecp_muladd_restartable(group, &candidate, &one, &mp, &one, &nq, NULL);
        } else {
            /* One term taken: the other term and the sum run in the
             * hardware-free copy, on a fresh group so the step-enabled
             * group's cache is not touched. A fresh group has the
             * generator's comb table from flash. */
            const mbedtls_mpi *other_scalar = take_p ? n : m;
            const mbedtls_ecp_point *other_point = take_p ? q : p;
            if (rc == 0)
                rc = whole(&mp, take_p ? &km : &kn, take_p ? &ap : &aq, is_public, term_rng, NULL, &rng_error);
            if (rc == 0) {
                mbedtls_ecp_group fresh;
                mbedtls_ecp_group_init(&fresh);
                rc = mbedtls_ecp_group_load(&fresh, group->id);
                if (rc == 0)
                    rc = microzig_sw_ecp_muladd_restartable(&fresh, &candidate, other_scalar, other_point,
                                                            &one, &mp, NULL);
                mbedtls_ecp_group_free(&fresh);
            }
        }
        mbedtls_mpi_free(&one);
        mbedtls_ecp_point_free(&nq);
        mbedtls_ecp_point_free(&mp);
    }
    mbedtls_platform_zeroize(km, sizeof(km));
    mbedtls_platform_zeroize(kn, sizeof(kn));
    mbedtls_platform_zeroize(&ap, sizeof(ap));
    mbedtls_platform_zeroize(&aq, sizeof(aq));
    if (rc == MICROZIG_ECP_UNAVAILABLE) {
        microzig_ecp_call call = { .group = *group };
        rc = microzig_step_muladd(&call.group, &candidate, m, p, n, q, NULL);
        *group = call.group;
        if (rc != 0) clear_cache(group);
    }
    if (recoverable(rc)) {
        mbedtls_ecp_group fresh;
        mbedtls_ecp_group_init(&fresh);
        rc = mbedtls_ecp_group_load(&fresh, group->id);
        if (rc == 0)
            rc = microzig_sw_ecp_muladd_restartable(&fresh, &candidate, m, p, n, q, NULL);
        mbedtls_ecp_group_free(&fresh);
    } else if (rc == MICROZIG_ECP_FAULT) {
        rc = MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED;
    } else if (rc == MICROZIG_ECP_RNG) {
        rc = rng_error;
    }
    if (rc == 0) commit(out, &candidate);
    mbedtls_ecp_point_free(&candidate);
    return rc;
}

int mbedtls_ecp_muladd_restartable(MICROZIG_MULADD_ARGS)
{
    return dispatch_muladd(group, out, m, p, n, q, restart, 0);
}

int microzig_ecp_verify_muladd(MICROZIG_MULADD_ARGS)
{
    return dispatch_muladd(group, out, m, p, n, q, restart, 1);
}

int mbedtls_ecp_mul(mbedtls_ecp_group *group, mbedtls_ecp_point *out,
                   const mbedtls_mpi *scalar, const mbedtls_ecp_point *point,
                   mbedtls_f_rng_t *rng, void *rng_ctx)
{
    return mbedtls_ecp_mul_restartable(group, out, scalar, point, rng, rng_ctx, NULL);
}

int mbedtls_ecp_muladd(mbedtls_ecp_group *group, mbedtls_ecp_point *out,
                      const mbedtls_mpi *m, const mbedtls_ecp_point *p,
                      const mbedtls_mpi *n, const mbedtls_ecp_point *q)
{
    return mbedtls_ecp_muladd_restartable(group, out, m, p, n, q, NULL);
}
