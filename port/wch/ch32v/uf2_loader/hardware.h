#ifndef HARDWARE_H
#define HARDWARE_H

#include <stdbool.h>
#include <stdint.h>

#include "flash.h"
#include "policy.h"

#define REG(address) (*(volatile uint32_t *)(address))
#define REG16(address) (*(volatile uint16_t *)(address))

// flash.c reaches the hardware through these, so that the host tests can stand in for it.
#ifdef HOST_IO
uint32_t io_read32(volatile uint32_t *address);
void io_write32(volatile uint32_t *address, uint32_t value);
uint16_t io_read16(volatile uint16_t *address);
void io_write16(volatile uint16_t *address, uint16_t value);
#else
static inline uint32_t io_read32(volatile uint32_t *address) { return *address; }
static inline void io_write32(volatile uint32_t *address, uint32_t value) { *address = value; }
static inline uint16_t io_read16(volatile uint16_t *address) { return *address; }
static inline void io_write16(volatile uint16_t *address, uint16_t value) { *address = value; }
#endif

// IWDG registers take halfword accesses (CH32FV2x_V3xRM Table 7-1).
#define R16_IWDG_CTLR       REG16(0x40003000)
#define R16_IWDG_PSCR       REG16(0x40003004)
#define R16_IWDG_RLDR       REG16(0x40003008)
#define R16_IWDG_STATR      REG16(0x4000300C)

#define R16_BKP_DATAR9      REG(0x40006C24)
#define R16_BKP_DATAR10     REG(0x40006C28)
#define R32_BKP_TPCTLR      REG(0x40006C30)
#define R32_BKP_TPCSR       REG(0x40006C34)

#define R32_PWR_CTLR        REG(0x40007000)
#define PWR_DBP             (1 << 8)

#define R32_GPIOA_CFGHR     REG(0x40010804)
#define R32_GPIOA_BSHR      REG(0x40010810)

#define R32_RCC_CTLR        REG(0x40021000)
#define R32_RCC_CFGR0       REG(0x40021004)
#define R32_RCC_APB2PCENR   REG(0x40021018)
#define R32_RCC_APB1PCENR   REG(0x4002101C)
#define APB1_BKP_PWR        ((1 << 27) | (1 << 28))
#define R32_RCC_RSTSCKR     REG(0x40021024)
#define LSION               (1 << 0)
#define LSIRDY              (1 << 1)
#define RMVF                (1 << 24)

#define R32_FLASH_KEYR      REG(0x40022004)
#define R32_FLASH_STATR     REG(0x4002200C)
#define R32_FLASH_CTLR      REG(0x40022010)
#define R32_FLASH_ADDR      REG(0x40022014)
#define R32_FLASH_MODEKEYR  REG(0x40022024)

#define R32_EXTEN_CTR       REG(0x40023800)
#define EXTEN_USBDPU        (1 << 1)

#define R32_STK_CTLR        REG(0xE000F000)
#define R32_STK_SR          REG(0xE000F004)
#define R32_STK_CNTL        REG(0xE000F008)
#define R32_STK_CNTH        REG(0xE000F00C)
// Count up from HCLK/8.
#define STK_RUN             1

#define R32_PFIC_CFGR       REG(0xE000E048)

// usb.c runs at 96 MHz, boot.c at 8 MHz.
#define TICKS_PER_MS        12000u
#define BOOT_TICKS_PER_MS   1000u

static inline void watchdog_feed(void) {
    R16_IWDG_CTLR = 0xaaaa;
}

__attribute__((noreturn)) static inline void reset_with_request(uint32_t request) {
    R16_BKP_DATAR10 = request;
    flash_reset();
}

__attribute__((noreturn)) void usb_run(void);

#endif
