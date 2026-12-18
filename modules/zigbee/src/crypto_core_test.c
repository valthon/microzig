#include <string.h>
#include "mbedtls/ecp.h"
#include "psa/crypto.h"
#include "zigbee.h"

extern int microzig_zigbee_check_vectors(void);

static int check_aes(void)
{
    const uint8_t key_bytes[16] = {
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
        0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
    };
    const uint8_t plaintext[16] = {
        0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
        0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff,
    };
    const uint8_t expected[16] = {
        0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30,
        0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a,
    };
    uint32_t storage[2] = { 0 };
    uint8_t cipher[16];
    const ezb_crypto_key_t key = { key_bytes, sizeof(key_bytes) };
    ezb_crypto_context_t context = { storage, sizeof(storage) };
    if (ezb_plat_crypto_aes_init(&context) != EZB_ERR_NONE) return __LINE__;
    int failure = 0;
    if (ezb_plat_crypto_aes_setkey_enc(&context, &key) != EZB_ERR_NONE ||
        ezb_plat_crypto_aes_encrypt(&context, plaintext, cipher) != EZB_ERR_NONE ||
        memcmp(cipher, expected, sizeof(cipher)) != 0) failure = __LINE__;
    if (ezb_plat_crypto_aes_free(&context) != EZB_ERR_NONE && !failure) failure = __LINE__;
    return failure;
}

static int check_sha256(void)
{
    const uint8_t expected[32] = {
        0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea,
        0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
        0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c,
        0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
    };
    const uint8_t input[] = "abc";
    uint8_t hash[32];
    /* The core's weak SHA hook validates and clears its entire ABI buffer. */
    _Alignas(psa_hash_operation_t) uint8_t storage[232];
    ezb_crypto_context_t context = { storage, sizeof(storage) };
    if (ezb_plat_crypto_sha256_init(&context) != EZB_ERR_NONE) return __LINE__;
    int failure = 0;
    if (ezb_plat_crypto_sha256_start(&context) != EZB_ERR_NONE ||
        ezb_plat_crypto_sha256_update(&context, input, sizeof(input) - 1) != EZB_ERR_NONE ||
        ezb_plat_crypto_sha256_finish(&context, hash, sizeof(hash)) != EZB_ERR_NONE ||
        memcmp(hash, expected, sizeof(hash)) != 0) failure = __LINE__;
    if (ezb_plat_crypto_sha256_free(&context) != EZB_ERR_NONE && !failure) failure = __LINE__;
    return failure;
}

static int check_ecdh(ezb_crypto_ecc_curve_id_t curve, uint16_t public_size)
{
    mbedtls_ecp_keypair left;
    mbedtls_ecp_keypair right;
    ezb_crypto_context_t a = { &left, sizeof(left) };
    ezb_crypto_context_t b = { &right, sizeof(right) };
    uint8_t key_a[65], key_b[65], shared_a[32], shared_b[32];
    if (ezb_plat_crypto_ecdh_init(&a, curve) != EZB_ERR_NONE) return __LINE__;
    if (ezb_plat_crypto_ecdh_init(&b, curve) != EZB_ERR_NONE) {
        ezb_plat_crypto_ecdh_deinit(&a);
        return __LINE__;
    }

    int failure = 0;
#define CHECK(condition) do { if (!(condition)) { failure = __LINE__; goto cleanup; } } while (0)
    CHECK(ezb_plat_crypto_ecdh_generate_public(&a) == EZB_ERR_NONE);
    CHECK(ezb_plat_crypto_ecdh_generate_public(&b) == EZB_ERR_NONE);
    CHECK(ezb_plat_crypto_ecdh_export_public(&a, key_a, public_size) == EZB_ERR_NONE);
    CHECK(ezb_plat_crypto_ecdh_export_public(&b, key_b, public_size) == EZB_ERR_NONE);
    CHECK(ezb_plat_crypto_ecdh_compute_shared(&a, key_b, public_size, shared_a, sizeof(shared_a)) == EZB_ERR_NONE);
    CHECK(ezb_plat_crypto_ecdh_compute_shared(&b, key_a, public_size, shared_b, sizeof(shared_b)) == EZB_ERR_NONE);
    CHECK(memcmp(shared_a, shared_b, sizeof(shared_a)) == 0);
cleanup:
    if (ezb_plat_crypto_ecdh_deinit(&a) != EZB_ERR_NONE && !failure) failure = __LINE__;
    if (ezb_plat_crypto_ecdh_deinit(&b) != EZB_ERR_NONE && !failure) failure = __LINE__;
    return failure;
#undef CHECK
}

int microzig_zigbee_check_core_crypto(void)
{
    ezb_plat_crypto_init();
    int status = microzig_zigbee_check_vectors();
    if (status) return status;
    status = check_aes();
    if (status) return status;
    status = check_sha256();
    if (status) return status;
    status = check_ecdh(EZB_CRYPTO_ECC_SECP256R1, 65);
    if (status) return status;
    return check_ecdh(EZB_CRYPTO_ECC_CURVE25519, 32);
}
