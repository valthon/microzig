#include <stdint.h>
#include <string.h>
#include "psa/crypto.h"

int microzig_zigbee_check_vectors(void)
{
    const uint8_t key[16] = {
        0xc0, 0xc1, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7,
        0xc8, 0xc9, 0xca, 0xcb, 0xcc, 0xcd, 0xce, 0xcf,
    };
    const uint8_t nonce[13] = {
        0, 0, 0, 3, 2, 1, 0, 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5,
    };
    const uint8_t aad[8] = { 0, 1, 2, 3, 4, 5, 6, 7 };
    const uint8_t message[23] = {
        8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19,
        20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30,
    };
    /* RFC 3610 section 8, packet vector 1. */
    const uint8_t expected[31] = {
        0x58, 0x8c, 0x97, 0x9a, 0x61, 0xc6, 0x63, 0xd2,
        0xf0, 0x66, 0xd0, 0xc2, 0xc0, 0xf9, 0x89, 0x80,
        0x6d, 0x5f, 0x6b, 0x61, 0xda, 0xc3, 0x84, 0x17,
        0xe8, 0xd1, 0x2c, 0xfd, 0xf9, 0x26, 0xe0,
    };
    const psa_algorithm_t ccm = PSA_ALG_AEAD_WITH_SHORTENED_TAG(PSA_ALG_CCM, 8);
    const psa_algorithm_t star = PSA_ALG_CCM_STAR_NO_TAG;
    psa_key_attributes_t attrs = PSA_KEY_ATTRIBUTES_INIT;
    mbedtls_svc_key_id_t ccm_key = 0;
    mbedtls_svc_key_id_t star_key = 0;
    psa_cipher_operation_t cipher = PSA_CIPHER_OPERATION_INIT;
    psa_aead_operation_t aead = PSA_AEAD_OPERATION_INIT;
    uint8_t out[sizeof(expected) + 16];
    uint8_t plain[sizeof(out)];
    size_t len = 0;
    size_t tail = 0;
    int line = 0;

#define CHECK(condition) do { if (!(condition)) { line = __LINE__; goto cleanup; } } while (0)
    CHECK(psa_crypto_init() == PSA_SUCCESS);
    psa_set_key_type(&attrs, PSA_KEY_TYPE_AES);
    psa_set_key_bits(&attrs, 128);
    psa_set_key_usage_flags(&attrs, PSA_KEY_USAGE_ENCRYPT | PSA_KEY_USAGE_DECRYPT);
    psa_set_key_algorithm(&attrs, ccm);
    CHECK(psa_import_key(&attrs, key, sizeof(key), &ccm_key) == PSA_SUCCESS);

    CHECK(psa_aead_encrypt_setup(&aead, ccm_key, ccm) == PSA_SUCCESS);
    CHECK(psa_aead_set_lengths(&aead, sizeof(aad), sizeof(message)) == PSA_SUCCESS);
    CHECK(psa_aead_set_nonce(&aead, nonce, sizeof(nonce)) == PSA_SUCCESS);
    CHECK(psa_aead_update_ad(&aead, aad, sizeof(aad)) == PSA_SUCCESS);
    CHECK(psa_aead_update(&aead, message, sizeof(message), out, sizeof(out), &len) == PSA_SUCCESS);
    size_t tag_len = 0;
    uint8_t tag[8];
    CHECK(psa_aead_finish(&aead, out + len, sizeof(out) - len, &tail, tag, sizeof(tag), &tag_len) == PSA_SUCCESS);
    CHECK(len + tail == sizeof(message) && tag_len == sizeof(tag));
    CHECK(memcmp(out, expected, sizeof(message)) == 0);
    CHECK(memcmp(tag, expected + sizeof(message), sizeof(tag)) == 0);

    CHECK(psa_aead_decrypt_setup(&aead, ccm_key, ccm) == PSA_SUCCESS);
    CHECK(psa_aead_set_lengths(&aead, sizeof(aad), sizeof(message)) == PSA_SUCCESS);
    CHECK(psa_aead_set_nonce(&aead, nonce, sizeof(nonce)) == PSA_SUCCESS);
    CHECK(psa_aead_update_ad(&aead, aad, sizeof(aad)) == PSA_SUCCESS);
    CHECK(psa_aead_update(&aead, out, sizeof(message), plain, sizeof(plain), &len) == PSA_SUCCESS);
    CHECK(psa_aead_verify(&aead, plain + len, sizeof(plain) - len, &tail, tag, sizeof(tag)) == PSA_SUCCESS);
    CHECK(len + tail == sizeof(message) && memcmp(plain, message, sizeof(message)) == 0);

    psa_set_key_algorithm(&attrs, star);
    CHECK(psa_import_key(&attrs, key, sizeof(key), &star_key) == PSA_SUCCESS);
    CHECK(psa_cipher_encrypt_setup(&cipher, star_key, star) == PSA_SUCCESS);
    CHECK(psa_cipher_set_iv(&cipher, nonce, sizeof(nonce)) == PSA_SUCCESS);
    CHECK(psa_cipher_update(&cipher, message, sizeof(message), out, sizeof(out), &len) == PSA_SUCCESS);
    CHECK(psa_cipher_finish(&cipher, out + len, sizeof(out) - len, &tail) == PSA_SUCCESS);
    CHECK(len + tail == sizeof(message) && memcmp(out, expected, sizeof(message)) == 0);

    CHECK(psa_cipher_decrypt_setup(&cipher, star_key, star) == PSA_SUCCESS);
    CHECK(psa_cipher_set_iv(&cipher, nonce, sizeof(nonce)) == PSA_SUCCESS);
    CHECK(psa_cipher_update(&cipher, out, sizeof(message), plain, sizeof(plain), &len) == PSA_SUCCESS);
    CHECK(psa_cipher_finish(&cipher, plain + len, sizeof(plain) - len, &tail) == PSA_SUCCESS);
    CHECK(len + tail == sizeof(message) && memcmp(plain, message, sizeof(message)) == 0);
cleanup:
    if (psa_cipher_abort(&cipher) != PSA_SUCCESS && !line) line = __LINE__;
    if (psa_aead_abort(&aead) != PSA_SUCCESS && !line) line = __LINE__;
    if (psa_destroy_key(ccm_key) != PSA_SUCCESS && !line) line = __LINE__;
    if (psa_destroy_key(star_key) != PSA_SUCCESS && !line) line = __LINE__;
    return line;
#undef CHECK
}

int microzig_zigbee_check_rng(uint8_t *output, size_t length)
{
    return psa_generate_random(output, length);
}
