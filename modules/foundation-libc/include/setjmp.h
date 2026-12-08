#ifndef _FOUNDATION_LIBC_SETJMP_H_
#define _FOUNDATION_LIBC_SETJMP_H_

typedef unsigned int jmp_buf[1];

#define setjmp(env)

#include "foundation/builtins.h"

#ifdef __cplusplus
extern "C" {
#endif
FOUNDATION_LIBC_NORETURN void longjmp(jmp_buf env, int val);
#ifdef __cplusplus
}
#endif

#endif
