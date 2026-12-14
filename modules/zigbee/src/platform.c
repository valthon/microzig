#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <ezbee/platform/log.h>

extern void microzig_zigbee_log(ezb_log_level_t level, const char *message);
extern _Noreturn void microzig_zigbee_fatal(bool assertion, const char *file, int line);

void ezb_plat_log(ezb_log_level_t level, const char *format, ...)
{
    char message[160];
    va_list args;
    va_start(args, format);
    int result = vsnprintf(message, sizeof(message), format, args);
    va_end(args);
    if (result >= 0) {
        microzig_zigbee_log(level, message);
    }
}

_Noreturn void abort(void)
{
    microzig_zigbee_fatal(false, NULL, 0);
}

_Noreturn void __assert_func(const char *file, int line, const char *function,
                             const char *expression)
{
    (void)function;
    (void)expression;
    microzig_zigbee_fatal(true, file, line);
}
