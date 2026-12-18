#include <stddef.h>
#include "mbedtls/ecp.h"
#include "psa/crypto.h"
#include "zigbee.h"

_Static_assert(sizeof(psa_key_attributes_t) == 24, "PSA attributes size");
_Static_assert(offsetof(psa_key_attributes_t, MBEDTLS_PRIVATE(type)) == 0, "PSA key type");
_Static_assert(offsetof(psa_key_attributes_t, MBEDTLS_PRIVATE(bits)) == 2, "PSA key bits");
_Static_assert(offsetof(psa_key_attributes_t, MBEDTLS_PRIVATE(lifetime)) == 4, "PSA key lifetime");
_Static_assert(offsetof(psa_key_attributes_t, MBEDTLS_PRIVATE(policy)) == 8, "PSA key policy");
_Static_assert(offsetof(psa_key_attributes_t, MBEDTLS_PRIVATE(id)) == 20, "PSA key id");
_Static_assert(sizeof(psa_cipher_operation_t) <= 84, "PSA cipher allocation");
_Static_assert(sizeof(psa_aead_operation_t) <= 432, "PSA AEAD allocation");
_Static_assert(sizeof(psa_hash_operation_t) <= 232, "PSA hash allocation");
_Static_assert(sizeof(mbedtls_ecp_keypair) == 128, "ECP allocation");
_Static_assert(offsetof(mbedtls_ecp_keypair, MBEDTLS_PRIVATE(grp).G) == 0x1c, "ECP generator");
_Static_assert(offsetof(mbedtls_ecp_keypair, MBEDTLS_PRIVATE(d)) == 0x60, "ECP private scalar");
_Static_assert(offsetof(mbedtls_ecp_keypair, MBEDTLS_PRIVATE(Q)) == 0x68, "ECP public point");
_Static_assert(offsetof(ezb_radio_frame_t, psdu) == 0, "radio PSDU");
_Static_assert(offsetof(ezb_radio_frame_t, length) == 4, "radio length");
_Static_assert(offsetof(ezb_radio_frame_t, channel) == 5, "radio channel");
_Static_assert(offsetof(ezb_radio_frame_t, info) == 8, "radio info");
_Static_assert(offsetof(ezb_radio_frame_t, info.tx.max_frame_retries) == 16, "TX retries");
_Static_assert(sizeof(psa_key_id_t) <= 8, "AES ECB inline context");
_Static_assert(sizeof(ezb_radio_frame_t) == 24, "radio frame size");
_Static_assert(_Alignof(ezb_radio_frame_t) == 8, "radio frame alignment");
