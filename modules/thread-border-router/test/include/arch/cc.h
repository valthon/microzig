#ifndef THREAD_BORDER_ROUTER_TEST_CC_H
#define THREAD_BORDER_ROUTER_TEST_CC_H
#include <stdint.h>
extern uint32_t lwip_rand(void);
extern void thread_fixture_assert(const char *message);
#define sys_now lwip_sys_now
#define LWIP_RAND() lwip_rand()
#define LWIP_PLATFORM_ASSERT(message) thread_fixture_assert(message)
#define LWIP_PLATFORM_DIAG(args) do { } while (0)
#endif
