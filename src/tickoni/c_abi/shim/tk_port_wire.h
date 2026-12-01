/* tk_port_wire.h — the tkpoly <-> tkport exposure query.

   tkport holds the portfolio.  For a buy order intent tkpoly asks it for the
   account's exposure in the order currency, then waits for the reply before
   deciding the order (one query in flight; tkpoly polls no new event until
   the reply arrives):

     tkpoly -> tkport   TkPortQueryMsg     (sig TK_LINK_SIG_PORT_QUERY)
     tkport -> tkpoly   TkPortExposureMsg  (sig TK_LINK_SIG_PORT_EXPOSURE)

   `request_id` is the order event's global ordinal: tkport copies it into the
   reply, and tkpoly refuses a reply for any other request.  Amounts are
   integer cents of `currency`.  `present` is 0 when tkport holds no such
   account or holds it in another currency; tkpoly then denies the buy
   (portfolio_exposure).  A sector holding counts only holdings classified in
   that sector: a broad fund (MULTI_SECTOR) counts toward none.

   Which accounts exist and what they hold is Zig-owned and reaches the C
   stem through one hook (TkPortHooks.exposure), under tk_agent_hooks.h's
   rules: fixed-size data in and out, no allocator, no I/O, pure.  The stem
   stamps request_id and validates the answer (present is 0 or 1; values are
   not negative; holdings do not exceed the account value) and fails closed on
   anything else.

   One C definition, shared with Zig through audit_schema.h's translate-c step
   (audit_mod.TkPort*); nothing mirrors it by hand. */
#ifndef __TK_PORT_WIRE_H__
#define __TK_PORT_WIRE_H__

#include <stdint.h>

#include "tk_event_wire.h"

#define TK_LINK_SIG_PORT_QUERY    0x5051UL   /* "PQ": tkpoly -> tkport */
#define TK_LINK_SIG_PORT_EXPOSURE 0x5045UL   /* "PE": tkport -> tkpoly */

/* Both links: reliable, this depth, this MTU. */
#define TK_PORT_LINK_DEPTH 32UL
#define TK_PORT_LINK_MTU   64UL

typedef struct {
    uint64_t  request_id;              /* 0  - the order's global_ordinal */
    uint32_t  account_id;              /* 8  */
    uint8_t   currency;                /* 12 - TK_CURRENCY_* */
    uint8_t   sector;                  /* 13 - TK_GICS_SECTOR_* */
    uint8_t   _pad[2];                 /* 14 - zero */
    uint8_t   ticker[TK_ORDER_TICKER_SZ]; /* 16 */
} TkPortQueryMsg;                      /* 24 */

typedef struct {
    uint64_t  request_id;              /* 0  - copied from the query */
    uint8_t   present;                 /* 8  - 1: account held in this currency */
    uint8_t   _pad[7];                 /* 9  - zero */
    int64_t   account_value_cents;     /* 16 - total, cash included */
    int64_t   ticker_holding_cents;    /* 24 - market value held in the ticker */
    int64_t   sector_holding_cents;    /* 32 - market value held in the sector */
} TkPortExposureMsg;                   /* 40 */

typedef TkPortExposureMsg (*TkPortExposureFn)( TkPortQueryMsg const * );

typedef struct {
    TkPortExposureFn  exposure;
} TkPortHooks;

/* A reply the stem may send: present is 0 or 1, and when present the values
   are not negative and neither holding exceeds the account value. */
static inline int
tk_port_exposure_ok( TkPortExposureMsg const * e ) {
    if( e->present>1U ) return 0;
    if( !e->present )
        return e->account_value_cents==0L && e->ticker_holding_cents==0L && e->sector_holding_cents==0L;
    return e->account_value_cents>=0L &&
           e->ticker_holding_cents>=0L && e->ticker_holding_cents<=e->account_value_cents &&
           e->sector_holding_cents>=0L && e->sector_holding_cents<=e->account_value_cents;
}

_Static_assert( sizeof(TkPortQueryMsg)==24UL,    "TkPortQueryMsg wire size drift" );
_Static_assert( sizeof(TkPortExposureMsg)==40UL, "TkPortExposureMsg wire size drift" );
_Static_assert( sizeof(TkPortQueryMsg)<=TK_PORT_LINK_MTU && sizeof(TkPortExposureMsg)<=TK_PORT_LINK_MTU,
                "the exposure query and reply fit their links" );

#endif /* __TK_PORT_WIRE_H__ */
