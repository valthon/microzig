// Integer and byte-string formatting for freestanding clients.
#include <limits.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

struct output {
    char *buffer;
    size_t capacity;
    size_t length;
};

static size_t available(const struct output *out, size_t length)
{
    if (out->length >= out->capacity)
        return 0;
    size_t remaining = out->capacity - out->length;
    return length < remaining ? length : remaining;
}

static void advance(struct output *out, size_t length)
{
    // The return value is an int. Keep counting up to the first overflow.
    size_t remaining = (size_t)INT_MAX + 1 - out->length;
    out->length += length < remaining ? length : remaining;
}

static void write_bytes(struct output *out, const char *bytes, size_t length)
{
    size_t count = available(out, length);
    if (count != 0)
        memcpy(out->buffer + out->length, bytes, count);
    advance(out, length);
}

static void pad(struct output *out, char byte, size_t length)
{
    size_t count = available(out, length);
    if (count != 0)
        memset(out->buffer + out->length, byte, count);
    advance(out, length);
}

static int decimal(const char **format)
{
    int result = 0;
    while (**format >= '0' && **format <= '9') {
        int digit = *(*format)++ - '0';
        if (result > (INT_MAX - digit) / 10)
            return -1;
        result = result * 10 + digit;
    }
    return result;
}

enum modifier { DEFAULT, CHAR, SHORT, LONG, LLONG, SIZE, MAX, DIFF };

static enum modifier read_modifier(const char **format)
{
    switch (**format) {
    case 'h':
        if (*++*format != 'h') return SHORT;
        ++*format;
        return CHAR;
    case 'l':
        if (*++*format != 'l') return LONG;
        ++*format;
        return LLONG;
    case 'z': ++*format; return SIZE;
    case 'j': ++*format; return MAX;
    case 't': ++*format; return DIFF;
    default: return DEFAULT;
    }
}

// Zig's supported targets use the same signed type for ptrdiff_t and signed size_t.
static intmax_t read_signed(va_list *args, enum modifier mod)
{
    switch (mod) {
    case CHAR: return (signed char)va_arg(*args, int);
    case SHORT: return (short)va_arg(*args, int);
    case LONG: return va_arg(*args, long);
    case LLONG: return va_arg(*args, long long);
    case SIZE:
    case DIFF: return va_arg(*args, ptrdiff_t);
    case MAX: return va_arg(*args, intmax_t);
    default: return va_arg(*args, int);
    }
}

static uintmax_t read_unsigned(va_list *args, enum modifier mod)
{
    switch (mod) {
    case CHAR: return (unsigned char)va_arg(*args, int);
#if USHRT_MAX > INT_MAX
    case SHORT: return (unsigned short)va_arg(*args, unsigned int);
#else
    case SHORT: return (unsigned short)va_arg(*args, int);
#endif
    case LONG: return va_arg(*args, unsigned long);
    case LLONG: return va_arg(*args, unsigned long long);
    case SIZE:
    case DIFF: return va_arg(*args, size_t);
    case MAX: return va_arg(*args, uintmax_t);
    default: return va_arg(*args, unsigned int);
    }
}

struct field {
    size_t width;
    int precision;
    unsigned left : 1;
    unsigned zero : 1;
    unsigned plus : 1;
    unsigned space : 1;
    unsigned alternate : 1;
};

static void emit(struct output *out, struct field field, const char *prefix,
                 size_t prefix_len, const char *text, size_t length, size_t zeroes)
{
    size_t total = prefix_len + length + zeroes;
    size_t spaces = field.width > total ? field.width - total : 0;
    if (!field.left && !field.zero)
        pad(out, ' ', spaces);
    write_bytes(out, prefix, prefix_len);
    if (!field.left && field.zero)
        pad(out, '0', spaces);
    pad(out, '0', zeroes);
    write_bytes(out, text, length);
    if (field.left)
        pad(out, ' ', spaces);
}

int vsnprintf(char *buffer, size_t size, const char *format, va_list args)
{
    struct output out = {buffer, size == 0 ? 0 : size - 1, 0};
    va_list copy;
    va_copy(copy, args);
    int invalid = 0;

    while (*format && out.length <= INT_MAX) {
        if (*format != '%') {
            const char *start = format++;
            while (*format && *format != '%')
                ++format;
            write_bytes(&out, start, (size_t)(format - start));
            continue;
        }
        if (*++format == '%') {
            write_bytes(&out, format++, 1);
            continue;
        }

        struct field field = {.precision = -1};
        for (;; ++format) {
            switch (*format) {
            case '-': field.left = 1; continue;
            case '0': field.zero = 1; continue;
            case '+': field.plus = 1; continue;
            case ' ': field.space = 1; continue;
            case '#': field.alternate = 1; continue;
            }
            break;
        }
        if (*format == '*') {
            ++format;
            int width = va_arg(copy, int);
            field.width = width < 0 ? 0u - (unsigned)width : (unsigned)width;
            field.left |= width < 0;
        } else {
            int width = decimal(&format);
            if (width < 0) {
                invalid = 1;
                break;
            }
            field.width = (size_t)width;
        }
        if (*format == '.') {
            if (*++format == '*') {
                ++format;
                field.precision = va_arg(copy, int);
            } else {
                field.precision = decimal(&format);
                if (field.precision < 0) {
                    invalid = 1;
                    break;
                }
            }
        }

        enum modifier mod = read_modifier(&format);
        char conversion = *format++;
        if (conversion == 'c' || conversion == 's') {
            if (mod != DEFAULT) {
                invalid = 1;
                break;
            }
            char character;
            const char *str;
            size_t length;
            if (conversion == 'c') {
                character = (char)va_arg(copy, int);
                str = &character;
                length = 1;
            } else {
                str = va_arg(copy, const char *);
                length = 0;
                while ((field.precision < 0 || length < (size_t)field.precision) && str[length])
                    ++length;
            }
            field.zero = 0;
            emit(&out, field, NULL, 0, str, length, 0);
            continue;
        }

        unsigned base = 10;
        uintmax_t value;
        const char *prefix = "";
        size_t prefix_len = 0;
        switch (conversion) {
        case 'd':
        case 'i': {
            intmax_t number = read_signed(&copy, mod);
            value = number < 0 ? 0 - (uintmax_t)number : (uintmax_t)number;
            prefix = number < 0 ? "-" : field.plus ? "+" : field.space ? " " : "";
            prefix_len = *prefix != 0;
            break;
        }
        case 'p':
            value = (uintptr_t)va_arg(copy, void *);
            if (value == 0) {
                field.zero = 0;
                emit(&out, field, NULL, 0, "(nil)", 5, 0);
                continue;
            }
            base = 16;
            prefix = "0x";
            prefix_len = 2;
            break;
        case 'o': base = 8; value = read_unsigned(&copy, mod); break;
        case 'x':
        case 'X':
            base = 16;
            value = read_unsigned(&copy, mod);
            if (field.alternate && value != 0) {
                prefix = conversion == 'X' ? "0X" : "0x";
                prefix_len = 2;
            }
            break;
        case 'u': value = read_unsigned(&copy, mod); break;
        default: invalid = 1; value = 0; break;
        }
        if (invalid)
            break;

        char digits[sizeof(uintmax_t) * CHAR_BIT];
        char *start = digits + sizeof(digits);
        const char *alphabet = conversion == 'X' ? "0123456789ABCDEF" : "0123456789abcdef";
        if (value != 0 || field.precision != 0) {
            do {
                *--start = alphabet[value % base];
                value /= base;
            } while (value != 0);
        }
        size_t length = (size_t)(digits + sizeof(digits) - start);
        size_t precision = field.precision < 0 ? 0 : (size_t)field.precision;
        if (base == 8 && field.alternate && (length == 0 || *start != '0') && precision <= length)
            precision = length + 1;
        if (field.precision >= 0)
            field.zero = 0;
        emit(&out, field, prefix, prefix_len, start, length,
             precision > length ? precision - length : 0);
    }

    if (size != 0)
        buffer[out.length < out.capacity ? out.length : out.capacity] = '\0';
    va_end(copy);
    return invalid || out.length > INT_MAX ? -1 : (int)out.length;
}

int snprintf(char *buffer, size_t size, const char *format, ...)
{
    va_list args;
    va_start(args, format);
    int result = vsnprintf(buffer, size, format, args);
    va_end(args);
    return result;
}
