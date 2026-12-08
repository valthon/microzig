#ifndef _FOUNDATION_LIBC_STDIO_H_
#define _FOUNDATION_LIBC_STDIO_H_

#include <stdarg.h>
#include <stddef.h>

#define EOF (-1)

#ifdef __cplusplus
extern "C" {
#endif
int snprintf(char *buffer, size_t size, const char *format, ...);
int vsnprintf(char *buffer, size_t size, const char *format, va_list args);
#ifdef __cplusplus
}
#endif

#endif
