#include <stdbool.h>

__attribute__((weak)) bool zigbee_board_setup(void *options)
{
    (void)options;
    return false;
}
