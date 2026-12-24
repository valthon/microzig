#ifndef EFR32MG24_DEMO_H
#define EFR32MG24_DEMO_H

typedef struct demo_typedef{
  __IOM uint32_t CTRL;
} DEMO_TypeDef;

#ifdef PROBE_COMMENT
// The next physical line is part of this comment. \
#define _DEMO_CTRL_RESETVALUE 010UL
#else
#define _DEMO_CTRL_RESETVALUE 010UL
#endif
#define _DEMO_CTRL_MASK 0xFUL
#define _DEMO_CTRL_VAL_SHIFT 0
#define _DEMO_CTRL_VAL_MASK 0xFUL
#endif
