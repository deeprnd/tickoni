/* tk_port_stem.c — Stem fd_stem tile for tkport, the portfolio tile.
 *
 * tkport holds the portfolio and answers tkpoly's exposure queries
 * (tk_port_wire.h): for a buy order intent, the account's total value and its
 * current ticker and sector holdings in the order currency.  Which accounts
 * exist and what they hold is Zig-owned (TkPortHooks.exposure); today that is
 * a stub serving compiled-in fixture accounts (tiles/portfolio/stub.zig).
 *
 * Input: tkpoly's query link.  Output: the reply link to tkpoly, then the
 * optional diagnostic link to tkdiag.  One reply per query, in query order.
 *
 * Fail closed: a query that is not well formed (unknown currency or sector, a
 * bad ticker) and a hook answer that is not consistent (tk_port_exposure_ok)
 * are both answered `present = 0`, which tkpoly denies as portfolio_exposure.
 * Both are counted (CNC slot 2, rejected).
 *
 * Follows the fd_stem callback contract in stem_helpers.h: DURING_FRAG stages
 * a copy, AFTER_FRAG answers and publishes.  SHOULD_SHUTDOWN is tkpoly's
 * run-end (TK_LINK_SIG_RUN_END on the query link) or CNC HALT.
 */

#define _GNU_SOURCE

#include "firedancer.h"
#include "audit_schema.h"
#include "tk_cnc_app.h"
#include "tickoni/c_abi/shim/stem_helpers.h"
#include "tickoni/c_abi/shim/stem_diag.h"
#include "tickoni/c_abi/topo_run/tk_port_stem.h"

#include "disco/topo/fd_topo.h"
#include "util/wksp/fd_wksp.h"
#include "util/fd_util.h"

#include <string.h>
#include <stddef.h>

typedef struct {
    uint64_t answered;            /* replies published */
    uint64_t unknown;             /* replies with present = 0 */
    uint64_t rejected;            /* malformed queries and inconsistent hook answers */
    uint64_t transport_dropped;   /* fragments refused for their transport shape */

    int             stage_valid;
    int             stage_drop;
    int             stage_end;
    TkPortQueryMsg  stage;

    int      input_exhausted;
    void *   cnc;
    TkPortHooks hooks;

    stk_link_in_t  in;
    stk_link_out_t out;
    stk_diag_out_t diag;
} tkport_ctx_t;

#define TKPORT_CTX_ALIGN alignof(tkport_ctx_t)

static void tkport_privileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile );
static void tkport_unprivileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile );
static void tkport_during_frag( tkport_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig,
                                ulong chunk, ulong sz, ulong ctl );
static void tkport_after_frag( tkport_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig,
                               ulong sz, ulong tsorig, ulong tspub, fd_stem_context_t * stem );
static void tkport_run_entry( fd_topo_t * topo, fd_topo_tile_t * tile );

#define STEM_NAME                         tkport
#define STEM_BURST                        (1UL)
#define STEM_LAZY                         ((long)10e6)
#define STEM_CALLBACK_CONTEXT_TYPE        tkport_ctx_t
#define STEM_CALLBACK_CONTEXT_ALIGN       TKPORT_CTX_ALIGN
#define STEM_CALLBACK_DURING_HOUSEKEEPING(ctx) stk_cnc_liveness( (ctx)->cnc )
#define STEM_CALLBACK_DURING_FRAG         tkport_during_frag
#define STEM_CALLBACK_AFTER_FRAG          tkport_after_frag
#define STEM_CALLBACK_SHOULD_SHUTDOWN(ctx) \
  ( (ctx)->input_exhausted || \
    ( (ctx)->cnc && fd_cnc_signal_query( (fd_cnc_t *)(ctx)->cnc ) == FD_CNC_SIGNAL_HALT ) )

#include "disco/stem/fd_stem.c"

#undef STEM_NAME
#undef STEM_CALLBACK_CONTEXT_TYPE
#undef STEM_CALLBACK_CONTEXT_ALIGN
#undef STEM_CALLBACK_DURING_HOUSEKEEPING
#undef STEM_CALLBACK_DURING_FRAG
#undef STEM_CALLBACK_AFTER_FRAG
#undef STEM_CALLBACK_SHOULD_SHUTDOWN

/* ─── The exposure hook: an explicit run parameter ─── */

static TkPortHooks tkport_hooks_param;
static int         tkport_hooks_set;

int
tkport_set_hooks( TkPortHooks const * hooks ) {
    if( !hooks || !hooks->exposure ) return 1;
    tkport_hooks_param = *hooks;
    tkport_hooks_set   = 1;
    return 0;
}

/* ─── Pure answer ───
 *
 * The reply to one query: a malformed query or an inconsistent hook answer is
 * `present = 0` and sets *rejected.  Exported for the unit test. */
TkPortExposureMsg
tkport_answer( TkPortHooks const * hooks, TkPortQueryMsg const * q, int * rejected ) {
    TkPortExposureMsg r;
    memset( &r, 0, sizeof(r) );
    *rejected = 0;
    if( !tk_currency_valid( q->currency ) || !tk_gics_sector_valid( q->sector ) ||
        !tk_order_ticker_ok( q->ticker ) ) {
        *rejected = 1;
    } else {
        TkPortExposureMsg a = hooks->exposure( q );
        if( tk_port_exposure_ok( &a ) ) {
            r = a;
            memset( r._pad, 0, sizeof(r._pad) );
        } else {
            *rejected = 1;
        }
    }
    if( *rejected ) memset( &r, 0, sizeof(r) );
    r.request_id = q->request_id;
    return r;
}

/* ─── Scratch footprint and alignment ─── */

static ulong
tkport_scratch_align_tile( void ) {
    return TKPORT_CTX_ALIGN;
}

static ulong
tkport_scratch_footprint_tile( fd_topo_tile_t const * tile ) {
    (void)tile;
    return fd_ulong_align_up( sizeof(tkport_ctx_t), TKPORT_CTX_ALIGN );
}

/* ─── Callbacks ─── */

static void
tkport_privileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
    void * scratch = fd_topo_obj_laddr( (fd_topo_t *)topo, tile->tile_obj_id );
    tkport_ctx_t * ctx = STK_GET_CTX(tkport_ctx_t, scratch, TKPORT_CTX_ALIGN);
    memset( ctx, 0, sizeof(*ctx) );
    /* No portfolio source, nothing to answer with: the tile does not start. */
    if( FD_UNLIKELY( !tkport_hooks_set ) )
        FD_LOG_ERR(( "tkport: the exposure hook was not set" ));
    ctx->hooks = tkport_hooks_param;
}

static void
tkport_unprivileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
    void * scratch = fd_topo_obj_laddr( (fd_topo_t *)topo, tile->tile_obj_id );
    tkport_ctx_t * ctx = STK_GET_CTX(tkport_ctx_t, scratch, TKPORT_CTX_ALIGN);

    STK_UNPRIV_INIT(topo, tile, ctx);
    if( FD_UNLIKELY( !ctx->cnc ) )
        FD_LOG_ERR(( "tkport: CNC object not found for tile %lu", tile->id ));
    /* One query input and one reply output, both tkpoly's; the optional
       diagnostic link is the last output. */
    if( FD_UNLIKELY( tile->in_cnt!=1UL ) )
        FD_LOG_ERR(( "tkport: expected exactly one input link, found %lu", tile->in_cnt ));
    if( FD_UNLIKELY( stk_in_find_producer( topo, tile, TILE_ID_TKPOLY )!=0UL ) )
        FD_LOG_ERR(( "tkport: the input must come from tkpoly" ));
    ulong pipeline_outs = tile->out_cnt - ( stk_diag_out_find( topo, tile )!=ULONG_MAX ? 1UL : 0UL );
    if( FD_UNLIKELY( pipeline_outs!=1UL ) )
        FD_LOG_ERR(( "tkport: expected exactly one pipeline output, found %lu", pipeline_outs ));
    if( FD_UNLIKELY( stk_out_find_consumer( topo, tile, TILE_ID_TKPOLY )!=0UL ) )
        FD_LOG_ERR(( "tkport: the output must feed tkpoly" ));
    stk_diag_out_init( &ctx->diag, topo, tile, pipeline_outs );
    stk_link_in_init ( &ctx->in,  topo, tile, 0UL, (ulong)sizeof(TkPortQueryMsg) );
    stk_link_out_init( &ctx->out, topo, tile, 0UL, (ulong)sizeof(TkPortExposureMsg) );
}

static void
tkport_during_frag( tkport_ctx_t * ctx,
                    ulong          in_idx,
                    ulong          seq,
                    ulong          sig,
                    ulong          chunk,
                    ulong          sz,
                    ulong          ctl ) {
    (void)in_idx; (void)seq; (void)ctl;

    ctx->stage_valid = 1;
    ctx->stage_drop  = 1;
    ctx->stage_end   = 0;
    if( ( sig!=TK_LINK_SIG_PORT_QUERY && sig!=TK_LINK_SIG_RUN_END ) ||
        !stk_validate_frag( sz, sizeof(TkPortQueryMsg), ctx->in.wksp ) ) return;
    if( FD_UNLIKELY( !stk_link_in_contains( &ctx->in, chunk ) ) ) return;
    memcpy( &ctx->stage, stk_link_in_laddr( &ctx->in, chunk ), sizeof(TkPortQueryMsg) );
    ctx->stage_end  = sig==TK_LINK_SIG_RUN_END;
    ctx->stage_drop = 0;
}

static void
tkport_after_frag( tkport_ctx_t *      ctx,
                   ulong               in_idx,
                   ulong               seq,
                   ulong               sig,
                   ulong               sz,
                   ulong               tsorig,
                   ulong               tspub,
                   fd_stem_context_t * stem ) {
    (void)sig; (void)sz; (void)tsorig; (void)tspub;

    if( !ctx->stage_valid ) return;
    ctx->stage_valid = 0;

    if( ctx->stage_drop ) {
        ctx->transport_dropped += 1UL;
        stk_diag_publish( &ctx->diag, stem, in_idx, seq, ctx->answered,
                          ctx->rejected + ctx->transport_dropped, 0UL );
        return;
    }
    if( ctx->stage_end ) {
        ctx->input_exhausted = 1;
        return;
    }

    int rejected;
    TkPortExposureMsg r = tkport_answer( &ctx->hooks, &ctx->stage, &rejected );
    if( rejected ) {
        ctx->rejected += 1UL;
        FD_LOG_WARNING(( "tkport: answered request %lu as not held: malformed query or inconsistent portfolio answer",
                         (ulong)ctx->stage.request_id ));
    }
    if( !r.present ) ctx->unknown += 1UL;
    stk_link_out_publish( &ctx->out, stem, 0UL, TK_LINK_SIG_PORT_EXPOSURE, &r, sizeof(r) );
    ctx->answered += 1UL;

    stk_publish_counter( ctx->cnc, TK_CNC_TKPORT_ANSWERED, ctx->answered );
    stk_publish_counter( ctx->cnc, TK_CNC_TKPORT_UNKNOWN,  ctx->unknown );
    stk_publish_counter( ctx->cnc, TK_CNC_TKPORT_REJECTED, ctx->rejected );
    /* Unreliable diagnostic link: draws no credit, so STEM_BURST is unchanged. */
    stk_diag_publish( &ctx->diag, stem, in_idx, seq, ctx->answered,
                      ctx->rejected + ctx->transport_dropped, 0UL );
}

static void
tkport_run_entry( fd_topo_t *      topo,
                  fd_topo_tile_t * tile ) {
    void * scratch = fd_topo_obj_laddr( topo, tile->tile_obj_id );
    tkport_ctx_t * ctx = STK_GET_CTX(tkport_ctx_t, scratch, TKPORT_CTX_ALIGN);

    ulong cnc_obj_id = tk_topo_find_tile_obj( topo, tile->id, "cnc" );
    if( FD_UNLIKELY( cnc_obj_id == ULONG_MAX ) )
        FD_LOG_ERR(( "tkport: CNC object not found for tile %lu", tile->id ));
    ctx->cnc = fd_topo_obj_laddr( topo, cnc_obj_id );

    tkport_run( topo, tile );

    tile->allow_shutdown = 1;
    FD_LOG_DEBUG(( "tkport: run exit answered=%lu unknown=%lu rejected=%lu",
                   ctx->answered, ctx->unknown, ctx->rejected ));
}

fd_topo_run_tile_t TK_PORT_RUN = {
    .name                     = TILE_ID_TKPORT,
    .keep_host_networking     = 0,
    .allow_connect            = 0,
    .allow_renameat           = 0,
    .rlimit_file_cnt          = 0,
    .rlimit_address_space     = 0,
    .rlimit_data              = 0,
    .rlimit_nproc             = 0,
    .for_tpool                = 0,
    .max_event_sz             = NULL,
    .populate_allowed_seccomp = NULL,
    .populate_allowed_fds     = NULL,
    .scratch_align            = tkport_scratch_align_tile,
    .scratch_footprint        = tkport_scratch_footprint_tile,
    .loose_footprint          = NULL,
    .privileged_init          = tkport_privileged_init,
    .unprivileged_init        = tkport_unprivileged_init,
    .run                      = tkport_run_entry,
    .rlimit_file_cnt_fn       = NULL,
};

ulong tkport_tile_scratch_align( void )     { return tkport_scratch_align_tile(); }
ulong tkport_tile_scratch_footprint( ulong event_count ) { (void)event_count; return tkport_scratch_footprint_tile( NULL ); }

/* Committed counters, read from the owning tile object's scratch base. */
ulong tkport_answered( void * scratch ) { return STK_GET_CTX(tkport_ctx_t, scratch, TKPORT_CTX_ALIGN)->answered; }
ulong tkport_unknown ( void * scratch ) { return STK_GET_CTX(tkport_ctx_t, scratch, TKPORT_CTX_ALIGN)->unknown;  }
ulong tkport_rejected( void * scratch ) { return STK_GET_CTX(tkport_ctx_t, scratch, TKPORT_CTX_ALIGN)->rejected; }
