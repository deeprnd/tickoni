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

/* Every other tile's slots.  The tile's stem file publishes through these
   names (stk_publish_counter), tile_registry.zig maps them to metric fields
   through translate-c, and a reader of another tile's CNC (tkdiag reading
   tkrepl's) uses the same names, so a slot moved here moves everywhere. */
enum {
    TK_CNC_TKINGS_PRODUCED = 0,
    TK_CNC_TKINGS_INVALID  = 1
};
enum {
    TK_CNC_TKGATE_PUBLISHED    = 0,
    TK_CNC_TKGATE_WIRE_INVALID = 1
};
enum {
    TK_CNC_TKTERM_FORWARDED = 0,
    TK_CNC_TKTERM_STAMPED = 1,
    TK_CNC_TKTERM_TRANSPORT_DROPPED = 2
};
enum {
    TK_CNC_TKNORM_NORMALIZED = 0,
    TK_CNC_TKNORM_INVALID    = 1
};
enum { TK_CNC_TKDEDU_DUPLICATES = 0 };
enum { TK_CNC_TKAUDT_AUDITED = 0 };
enum { TK_CNC_TKCASE_FORWARDED = 0 };
enum { TK_CNC_TKDISP_SCHEDULED = 0 };
enum {
    TK_CNC_TKPORT_ANSWERED = 0,
    TK_CNC_TKPORT_UNKNOWN  = 1,
    TK_CNC_TKPORT_REJECTED = 2
};
/* tktool and tkadpt share one implementation (tk_pass_stem.c). */
enum { TK_CNC_TKPASS_CONSUMED = 0 };
enum {
    TK_CNC_TKMODL_ALLOWED = 0,
    TK_CNC_TKMODL_DENIED  = 1
};
enum {
    TK_CNC_TKAGNT_DISPATCHED = 0,
    TK_CNC_TKAGNT_RESULTS    = 1,
    TK_CNC_TKAGNT_DENIED     = 2,
    TK_CNC_TKAGNT_TOKENS     = 3,
    TK_CNC_TKAGNT_EMBEDDINGS = 4
};
enum {
    TK_CNC_TKREPL_REPLAY_CHECKED = 0,
    TK_CNC_TKREPL_REPLAY_MATCH   = 1
};
enum {
    TK_CNC_TKDIAG_CRASHED_TILE     = 0,
    TK_CNC_TKDIAG_SANDBOX_FAILURES = 1,
    TK_CNC_TKDIAG_TILES_REPORTING  = 2,
    TK_CNC_TKDIAG_FRAGS_ACCEPTED   = 3,
    TK_CNC_TKDIAG_FRAGS_REJECTED   = 4
};
/* The metric tile: Firedancer's fd_metric_tile.c counts snapshots in slot 0
   (it cannot include this header); tk_metric_tile.c writes the boot
   timestamp to slot 2. */
enum {
    TK_CNC_METRIC_SNAPSHOTS = 0,
    TK_CNC_METRIC_BOOT_TS   = 2
};

#endif /* __TK_CNC_APP_H__ */
