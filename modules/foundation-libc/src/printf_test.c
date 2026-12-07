#include <limits.h>
#include <stddef.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int foundation_snprintf(char *, size_t, const char *, ...);
int foundation_vsnprintf(char *, size_t, const char *, va_list);

static void compare(const char *format, ...)
{
    char expected[128], actual[128];
    va_list args;
    va_start(args, format);
    int length = vsnprintf(NULL, 0, format, args);
    va_end(args);
    if (length < 0 || (size_t)length + 2 > sizeof(actual))
        abort();

    for (size_t size = 0; size <= (size_t)length + 2; ++size) {
        memset(expected, 0x5a, sizeof(expected));
        memset(actual, 0x5a, sizeof(actual));
        va_start(args, format);
        int want = vsnprintf(size ? expected : NULL, size, format, args);
        va_end(args);
        va_start(args, format);
        int got = foundation_vsnprintf(size ? actual : NULL, size, format, args);
        va_end(args);
        if (got != want || memcmp(expected, actual, sizeof(actual)) != 0) {
            fprintf(stderr, "format %s size %zu returned %d, expected %d\n", format, size, got, want);
            abort();
        }
    }
}

int main(void)
{
    static const int signed_values[] = { INT_MIN, -103, -1, 0, 1, 103, INT_MAX };
    static const unsigned unsigned_values[] = { 0, 1, 7, 8, 15, 16, 255, UINT_MAX };
    static const char *signed_flags[] = { "", "0", "-", "+", " ", "+0", " 0", "-+", "-0", "+ " };
    static const char *unsigned_flags[] = { "", "0", "-", "#", "#0", "#-", "-0" };
    static const char *strings[] = { "", "A", "Thread settings", "percent %", "UTF-8 \xc3\xa9" };
    char format[32];

    compare("");
    compare("plain text and %%");
    compare("%02X:%02x %03u %04x %08lx %11d %15s %.*s", 0x19u, 0xabu,
            7u, 42u, 0xdeadbeefUL, INT_MIN, "name", 4, "Thread");
    compare("%hhd %hd %ld %lld %jd %zd %td", SCHAR_MIN, SHRT_MIN, LONG_MIN,
            LLONG_MIN, INTMAX_MIN, (ptrdiff_t)-17, PTRDIFF_MIN);
    compare("%hhu %hu %lu %llu %ju %zu %tu", UCHAR_MAX, USHRT_MAX, ULONG_MAX,
            ULLONG_MAX, UINTMAX_MAX, SIZE_MAX, (size_t)0);
    compare("%016llX %032ju %+020jd", ULLONG_MAX, UINTMAX_MAX, INTMAX_MIN);
    compare("%p %24p %024p %p", (void *)format, (void *)format, (void *)format, (void *)0);

    for (int width = -8; width <= 8; ++width) {
        for (int precision = -2; precision <= 9; ++precision) {
            for (size_t flag = 0; flag < sizeof(signed_flags) / sizeof(*signed_flags); ++flag) {
                snprintf(format, sizeof(format), "%%%s*.*d", signed_flags[flag]);
                for (size_t i = 0; i < sizeof(signed_values) / sizeof(*signed_values); ++i)
                    compare(format, width, precision, signed_values[i]);
            }
            const char *conversions = "oxXu";
            for (size_t flag = 0; flag < sizeof(unsigned_flags) / sizeof(*unsigned_flags); ++flag) {
                for (const char *conversion = conversions; *conversion; ++conversion) {
                    if (*conversion == 'u' && strchr(unsigned_flags[flag], '#'))
                        continue;
                    snprintf(format, sizeof(format), "%%%s*.*%c", unsigned_flags[flag], *conversion);
                    for (size_t i = 0; i < sizeof(unsigned_values) / sizeof(*unsigned_values); ++i)
                        compare(format, width, precision, unsigned_values[i]);
                }
            }
            for (size_t i = 0; i < sizeof(strings) / sizeof(*strings); ++i)
                compare("%*.*s", width, precision, strings[i]);
        }
        for (int byte = 0; byte < 256; ++byte)
            compare("%*c", width, byte);
    }

    char output[4];
    if (foundation_snprintf(output, sizeof(output), "%d%%", 100) != 4 ||
        memcmp(output, "100", sizeof(output)) != 0)
        abort();
    if (foundation_snprintf(NULL, 0, "%*d", INT_MIN, 1) != -1 ||
        foundation_snprintf(NULL, 0, "%*d!", INT_MAX, 1) != -1 ||
        foundation_snprintf(NULL, 0, "%2147483648d", 1) != -1)
        abort();
    return 0;
}
