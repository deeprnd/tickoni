/* test_spine_drop_fixture.h — shared fixture for the spine tiles' SEC-21
   drop tests (test_tknorm_during_frag.c, test_tkdedu_during_frag.c,
   test_tkpoly_during_frag.c).

   Include AFTER the tile source.  A plain buffer stands in for the workspace
   holding the input and output dcaches, and a fd_stem_context_t over two real
   mcaches stands in for fd_stem, so every publish is observable as an mcache
   sequence advance plus the bytes at its chunk.  The tile's diagnostic link is
   left zeroed (absent), so stk_diag_publish is a no-op. */
#ifndef TEST_SPINE_DROP_FIXTURE_H
#define TEST_SPINE_DROP_FIXTURE_H

#include "tango/mcache/fd_mcache.h"

#include <stdio.h>

#define SPINE_CHUNK_BYTES ((ulong)FD_CHUNK_ALIGN)
#define SPINE_IN_CHUNK0   ((ulong)2)
#define SPINE_IN_WMARK    ((ulong)18)
#define SPINE_OUT_CNT     2UL
#define SPINE_OUT_DEPTH   64UL
#define SPINE_BUF_CHUNKS  ((ulong)400)

static uint8_t g_buf[ SPINE_BUF_CHUNKS * 64UL ] __attribute__((aligned(64)));
static uint8_t g_mcache_mem[ SPINE_OUT_CNT ][ FD_MCACHE_FOOTPRINT( SPINE_OUT_DEPTH, 0UL ) ] __attribute__((aligned(FD_MCACHE_ALIGN)));

/* Each output's dcache range, disjoint from the input's and from each other. */
static ulong const SPINE_OUT_CHUNK0[ SPINE_OUT_CNT ] = {  40UL, 200UL };
static ulong const SPINE_OUT_WMARK [ SPINE_OUT_CNT ] = { 180UL, 340UL };

typedef struct {
    fd_frag_meta_t *  mcaches[ SPINE_OUT_CNT ];
    ulong             seqs   [ SPINE_OUT_CNT ];
    ulong             depths [ SPINE_OUT_CNT ];
    ulong             cr_avail[ SPINE_OUT_CNT ];
    ulong             min_cr_avail;
    int               out_reliable[ SPINE_OUT_CNT ];
    fd_stem_context_t stem;
} fake_stem_t;

static int g_failed = 0;
#define CHECK(cond, msg) do { if( !(cond) ) { fprintf( stderr, "FAIL: %s (%s:%d)\n", msg, __FILE__, __LINE__ ); g_failed = 1; } } while(0)

static void
fake_stem_init( fake_stem_t * f ) {
    memset( f, 0, sizeof(*f) );
    for( ulong o=0UL; o<SPINE_OUT_CNT; o++ ) {
        f->mcaches[o]      = fd_mcache_join( fd_mcache_new( g_mcache_mem[o], SPINE_OUT_DEPTH, 0UL, 0UL ) );
        f->depths[o]       = SPINE_OUT_DEPTH;
        f->cr_avail[o]     = SPINE_OUT_DEPTH;
        f->out_reliable[o] = 1;
    }
    f->min_cr_avail             = SPINE_OUT_DEPTH;
    f->stem.mcaches             = f->mcaches;
    f->stem.seqs                = f->seqs;
    f->stem.depths              = f->depths;
    f->stem.cr_avail            = f->cr_avail;
    f->stem.min_cr_avail        = &f->min_cr_avail;
    f->stem.cr_decrement_amount = 1UL;
    f->stem.out_reliable        = f->out_reliable;
}

/* The input and both outputs over the test buffer, as unprivileged_init
   leaves them.  Output 0 is the normal path, output 1 the audit path. */
static void
spine_links_init( stk_link_in_t * in, stk_link_out_t * out ) {
    memset( g_buf, 0, sizeof(g_buf) );
    in->wksp   = g_buf;
    in->chunk0 = SPINE_IN_CHUNK0;
    in->wmark  = SPINE_IN_WMARK;
    for( ulong o=0UL; o<SPINE_OUT_CNT; o++ ) {
        out[o].wksp   = g_buf;
        out[o].chunk0 = SPINE_OUT_CHUNK0[o];
        out[o].wmark  = SPINE_OUT_WMARK[o];
        out[o].chunk  = SPINE_OUT_CHUNK0[o];
    }
}

/* A well-formed USD order intent (a buy of NVDA), as tkings would frame it. */
static TkEvent
spine_order_event( uint64_t offset ) {
    TkEvent ev;
    memset( &ev, 0, sizeof(ev) );
    ev.version         = TK_EVENT_WIRE_VERSION;
    ev.kind            = TK_EVENT_KIND_ORDER_INTENT;
    ev.source          = TK_EVENT_SOURCE_TKGATE;
    ev.idempotency_key = 1000UL + offset;
    ev.source_offset   = offset;
    ev.global_ordinal  = offset;
    TkEventOrderIntent * o = &ev.body.order_intent;
    o->account_id     = 77U;
    o->notional_cents = 2000;
    o->currency       = TK_CURRENCY_USD;
    o->side           = TK_ORDER_SIDE_BUY;
    o->sector         = TK_GICS_SECTOR_INFORMATION_TECHNOLOGY;
    o->industry       = TK_GICS_INDUSTRY_SEMICONDUCTORS_AND_SEMICONDUCTOR_EQUIPMENT;
    memcpy( o->ticker, "NVDA", 4UL );
    return ev;
}

static void
spine_place( TkEvent const * ev ) {
    memcpy( g_buf + SPINE_IN_CHUNK0*SPINE_CHUNK_BYTES, ev, sizeof(*ev) );
}

/* The transport refusals every TkEvent consumer applies: a wrong sig, a wrong
   size, an empty fragment and a chunk outside the input's dcache. */
typedef struct { char const * name; ulong sig; ulong chunk; ulong sz; } spine_bad_frag_t;

static spine_bad_frag_t const SPINE_BAD[] = {
    { "wrong sig",                   TK_LINK_SIG_CASE_AUDIT, SPINE_IN_CHUNK0,     TK_EVENT_SIZE },
    { "short event",                 TK_LINK_SIG_EVENT,      SPINE_IN_CHUNK0,     TK_EVENT_SIZE-1UL },
    { "oversized event",             TK_LINK_SIG_EVENT,      SPINE_IN_CHUNK0,     TK_EVENT_SIZE+1UL },
    { "empty fragment",              TK_LINK_SIG_EVENT,      SPINE_IN_CHUNK0,     0UL },
    { "chunk below the input range", TK_LINK_SIG_EVENT,      SPINE_IN_CHUNK0-1UL, TK_EVENT_SIZE },
    { "chunk above the input range", TK_LINK_SIG_EVENT,      SPINE_IN_WMARK+1UL,  TK_EVENT_SIZE },
};
#define SPINE_BAD_CNT (sizeof(SPINE_BAD)/sizeof(SPINE_BAD[0]))

#endif /* TEST_SPINE_DROP_FIXTURE_H */
