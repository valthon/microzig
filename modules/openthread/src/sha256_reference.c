/* The same streaming wrapper over the software context, a crypto_reference build. */
#define microzig_sha_init microzig_ref_sha_init
#define microzig_sha_free microzig_ref_sha_free
#define microzig_sha_starts microzig_ref_sha_starts
#define microzig_sha_update microzig_ref_sha_update
#define microzig_sha_finish microzig_ref_sha_finish
#define microzig_sha_clone microzig_ref_sha_clone
#include "sha256_stream.c"
