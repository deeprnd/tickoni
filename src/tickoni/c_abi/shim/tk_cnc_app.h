/* tk_cnc_app.h — the size of every Tickoni tile CNC's app region.

   The app region holds a tile's u64 counter and gauge slots
   (stk_publish_counter, runtime/cnc_counters.zig).  topob.c creates each tile
   CNC with TK_CNC_APP_SZ bytes; Zig reads TK_CNC_APP_SLOT_CNT through
   translate-c, so both sides bound slot indices by the same number. */
#ifndef __TK_CNC_APP_H__
#define __TK_CNC_APP_H__

#define TK_CNC_APP_SLOT_CNT 16
#define TK_CNC_APP_SZ       (TK_CNC_APP_SLOT_CNT*8)

#include "tk_currency.h"

/* tkpoly's slots (tile_registry.zig maps them to metric fields): its
   decision counters, the policy version, then one limit gauge per currency
   at TK_CNC_TKPOLY_LIMIT0 + (TK_CURRENCY_* code - 1).  A limit gauge is 0
   while that currency has no policy. */
enum {
    TK_CNC_TKPOLY_ALLOWED         = 0,
    TK_CNC_TKPOLY_DENIED          = 1,
    TK_CNC_TKPOLY_UPDATES_APPLIED = 2,
    TK_CNC_TKPOLY_UPDATES_DENIED  = 3,
    TK_CNC_TKPOLY_POLICY_VERSION  = 4,
    TK_CNC_TKPOLY_LIMIT0          = 5
};
_Static_assert( TK_CNC_TKPOLY_LIMIT0 + (TK_CURRENCY_CNT-1) <= TK_CNC_APP_SLOT_CNT,
                "tkpoly's per-currency limit gauges overflow the CNC app region" );

#endif /* __TK_CNC_APP_H__ */
