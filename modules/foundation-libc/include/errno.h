#ifndef _FOUNDATION_LIBC_ERRNO_H_
#define _FOUNDATION_LIBC_ERRNO_H_

#define EDOM 1
#define EILSEQ 2
#define ERANGE 3

#define errno (*__get_errno())

#ifdef __cplusplus
extern "C" {
#endif
int * __get_errno(void);
#ifdef __cplusplus
}
#endif

#endif
