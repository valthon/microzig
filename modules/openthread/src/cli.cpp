#include "openthread-core-config.h"

#include <openthread/cli.h>
#include <stdio.h>

extern "C" void microzig_ot_cli_write(const char *text, size_t length);

static int output(void *, const char *format, va_list args)
{
    // One foreground context runs every command and callback that prints.
    // The longest output is a UDP payload, which cli_udp.cpp limits to 1499 bytes.
    static char buffer[1500];
    int         length = vsnprintf(buffer, sizeof(buffer), format, args);

    if (length > 0)
    {
        size_t written = static_cast<size_t>(length);
        microzig_ot_cli_write(buffer, written < sizeof(buffer) ? written : sizeof(buffer) - 1);
    }
    return length;
}

extern "C" void microzig_ot_cli_init(otInstance *instance) { otCliInit(instance, output, nullptr); }

extern "C" void microzig_ot_cli_input(char *line) { otCliInputLine(line); }
