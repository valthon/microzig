/*
 * <b>Copyright synthetic test fixture</b>
 * 3. This notice may not be removed or altered from any source distribution.
 */
#ifndef EFR32MG24B220F1536IM48_H
#define EFR32MG24B220F1536IM48_H

typedef enum IRQn{
#ifdef PROBE_OWNER
  ABSENT_RX_IRQn = 0,
#else
  DEMO_IRQn = 0,
#endif
} IRQn_Type;
#define EXT_IRQ_COUNT 1

#ifdef PROBE_GUARD
#define EFR32MG24_DEMO_H
#endif
#include "efr32mg24_demo.h"

#ifdef PROBE_NESTED
#include "sub/modes.h"
#endif

#ifdef PROBE_PART_FIELD
#define _DEMO_CTRL_VAL_LOST 2UL
#endif

#define PEER_NS_BASE (0x50004000UL)
#ifdef PROBE_PHYSICAL_ALIAS
#define DEMO_NS_BASE (PEER_NS_BASE)
#else
#define DEMO_NS_BASE (0x50000000UL)
#endif
#define DEMO_NS ((DEMO_TypeDef *) DEMO_NS_BASE)
#define PEER_NS ((DEMO_TypeDef *) PEER_NS_BASE)
#define DEMO_BASE (DEMO_NS_BASE)
#define DEMO ((DEMO_TypeDef *) DEMO_BASE)
#endif
