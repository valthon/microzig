#ifndef _FOUNDATION_LIBC_NEWLIB_H_
#define _FOUNDATION_LIBC_NEWLIB_H_

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

extern const unsigned char _ctype_[257];
void qsort(void *base, size_t count, size_t size, int (*compare)(const void *, const void *));

#ifdef __cplusplus
}
#endif

#endif
