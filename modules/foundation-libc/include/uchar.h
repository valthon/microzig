#ifndef _FOUNDATION_LIBC_UCHAR_H_
#define _FOUNDATION_LIBC_UCHAR_H_

#include <stdint.h>
#include <stddef.h>

typedef struct {
    int dummy; // TODO: fill in internal multi-byte conversion state
} mbstate_t;

#ifndef __cplusplus
typedef uint_least16_t char16_t;
typedef uint_least32_t char32_t;
#endif

#ifdef __cplusplus
extern "C" {
#endif
size_t mbrtoc16(char16_t * __restrict pc16, char const * __restrict s, size_t n, mbstate_t * __restrict ps);
size_t c16rtomb(char * __restrict s, char16_t c16, mbstate_t * __restrict ps);
size_t mbrtoc32(char32_t * __restrict pc32, char const * __restrict s, size_t n, mbstate_t * __restrict ps);
size_t c32rtomb(char * __restrict s, char32_t c32, mbstate_t * __restrict ps);
#ifdef __cplusplus
}
#endif

#endif
