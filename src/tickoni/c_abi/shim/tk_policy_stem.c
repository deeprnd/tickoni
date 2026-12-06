/* tk_policy_stem.c — Stem fd_stem tile for tkpoly.
 *
 * Follows the fd_stem callback contract in stem_helpers.h:
 * - DURING_FRAG: validate framing and copy the TkEvent out of the
 *   input dcache into the staged copy. Stages only — no decision, no
 *   counters, no progress, no publish.
 * - BEFORE_FRAG: while an order waits for tkport's exposure reply, hold the
 *   next event upstream (one query in flight; nothing is dropped).
 * - AFTER_FRAG: increment hops; keep an upstream restrictive verdict (deny,
 *   require_approval, escalate, require_more_evidence) as is (SEC-23);
 *   otherwise apply the preserved branch order (tkpoly_order_precheck, then
 *   for a buy tkpoly_order_exposure on tkport's reply, for an order intent;
 *   malformed > duplicate > allow for an agent request; malformed > duplicate >
 *   currency > role > state for a policy update, which changes the policy this
 *   tile holds for its currency; malformed > duplicate > deny for any other
 *   kind — deny by default, SEC-17), stamp tkpoly attribution
 *   and the request's capability envelope id (tk_capability_envelope.h) for
 *   owned decisions, publish once to the precomputed output chunk, bump
 *   allowed/denied and processed, publish both CNC slots, then apply the
 *   event gate.
 * - AFTER_CREDIT: not defined — tkpoly has no fragment-independent work.
 * - SHOULD_SHUTDOWN: event_count exhaustion + CNC HALT.
 *
 * Uses stem_helpers.h for shared boilerplate.
 */

#define _GNU_SOURCE

#include "firedancer.h"
#include "audit_schema.h"
#include "tk_capability_envelope.h"
#include "tk_cnc_app.h"
#include "tickoni/c_abi/shim/stem_helpers.h"
#include "tickoni/c_abi/shim/stem_diag.h"
#include "tickoni/c_abi/topo_run/tk_policy_stem.h"

#include "disco/topo/fd_topo.h"
#include "util/wksp/fd_wksp.h"
#include "util/fd_util.h"

#include <string.h>
#include <stddef.h>

/* ─── Context ───
 * tkpoly_ctx_t must be defined before STEM_CALLBACK_CONTEXT_TYPE.
 */
/* Slots of the run's allowed-buy table (two per buy: ticker and sector). */
#define TKPOLY_RUN_BUYS_MAX 1024UL

typedef struct {
    /* Counters */
    uint64_t processed;
    uint64_t allowed;
    uint64_t denied;
    /* Fragments refused for their transport shape (sig, size, chunk range):
       counted, reported on the diagnostic link, never published. */
    uint64_t transport_dropped;

    /* Staging state (written in during_frag, committed in after_frag).
       stage_drop marks a refused fragment. */
    int      stage_valid;
    int      stage_drop;
    ulong    stage_sz;
    TkEvent staged_message;

    /* Outputs, joined in unprivileged_init: tkaudt, optional tkdisp, tkport. */
    stk_link_out_t out[3];
    ulong audit_out;
    ulong disp_out;
    ulong port_out;

    /* CNC reference for shutdown detection */
    void     *cnc;

    /* Inputs, joined in unprivileged_init: the event input (from tkdedu or
       tkcase) and tkport's exposure replies, each with its workspace and the
       compact chunk bounds a valid fragment's chunk index lies in. */
    stk_link_in_t in;
    stk_link_in_t port_in;
    ulong         event_in_idx;
    ulong         port_in_idx;

    /* A staged exposure reply (DURING_FRAG on the tkport input). */
    int               stage_is_port;
    TkPortExposureMsg stage_port;

    /* The buy order waiting for tkport's reply: while `awaiting`, the event
       input is held upstream, so the policy cannot change under it. */
    int      awaiting;
    TkEvent  pending;
    uint64_t port_queries;
    uint64_t port_refused;             /* replies with no matching query */

    /* This run's allowed buys per (account, currency, ticker) and per
       (account, currency, sector), added to tkport's holdings so repeated
       buys cannot pass a cap one at a time.  A buy that needs a new slot
       when the table is full is denied (portfolio_exposure). */
    struct {
        uint32_t account_id;
        uint8_t  currency;
        uint8_t  is_sector;
        uint8_t  sector;
        uint8_t  used;
        uint8_t  ticker[TK_ORDER_TICKER_SZ];
        int64_t  cents;
    } run_buys[TKPOLY_RUN_BUYS_MAX];
    ulong run_buy_cnt;

    /* The trading order policy this tile holds per currency, indexed by
       TK_CURRENCY_* code (slot 0, TK_CURRENCY_NONE, is never used): the
       per-order notional limit and the ticker and sector concentration caps.
       It changes only through an allowed policy update event for that
       currency (no storage: a restart loses it).  Absent at start: every
       order is denied until a policy for its currency is created. */
    int      policy_present[TK_CURRENCY_CNT];
    int64_t  policy_notional_cents[TK_CURRENCY_CNT];
    uint16_t policy_ticker_bps[TK_CURRENCY_CNT];
    uint16_t policy_sector_bps[TK_CURRENCY_CNT];
    uint32_t policy_version;           /* increments on each applied change, any currency */
    uint64_t policy_updates_applied;
    uint64_t policy_updates_denied;
    int      warned_no_policy;

    /* Event count gating */
    uint64_t event_count;
    int      input_exhausted;

    /* The deployment environment (TK_ENVIRONMENT_*), hashed into every
       capability envelope this tile stamps. */
    uint8_t  environment;

    /* Optional diagnostic link to tkdiag (stem_diag.h) */
    stk_diag_out_t diag;
} tkpoly_ctx_t;

/* Forward declarations */
static void tkpoly_privileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile );
static void tkpoly_unprivileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile );
static int  tkpoly_before_frag( tkpoly_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig );
static void tkpoly_during_frag( tkpoly_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig,
                                 ulong chunk, ulong sz, ulong ctl );
static void tkpoly_after_frag( tkpoly_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig,
                                ulong sz, ulong tsorig, ulong tspub, fd_stem_context_t * stem );
static void tkpoly_run_entry( fd_topo_t * topo, fd_topo_tile_t * tile );

#define TKPOLY_CTX_ALIGN alignof(tkpoly_ctx_t)
/* Generate a policy-specific static stem specialization. */
#define STEM_NAME                         tkpoly
#define STEM_BURST                        (1UL)
#define STEM_LAZY                         ((long)10e6)
#define STEM_CALLBACK_CONTEXT_TYPE        tkpoly_ctx_t
#define STEM_CALLBACK_CONTEXT_ALIGN       TKPOLY_CTX_ALIGN
#define STEM_CALLBACK_DURING_HOUSEKEEPING(ctx) stk_cnc_liveness( (ctx)->cnc )
#define STEM_CALLBACK_BEFORE_FRAG         tkpoly_before_frag
#define STEM_CALLBACK_DURING_FRAG         tkpoly_during_frag
#define STEM_CALLBACK_AFTER_FRAG          tkpoly_after_frag
#define STEM_CALLBACK_SHOULD_SHUTDOWN(ctx) \
  ( (ctx)->input_exhausted || \
    ( (ctx)->cnc && fd_cnc_signal_query( (fd_cnc_t *)(ctx)->cnc ) == FD_CNC_SIGNAL_HALT ) )

#include "disco/stem/fd_stem.c"

#undef STEM_NAME
#undef STEM_CALLBACK_CONTEXT_TYPE
#undef STEM_CALLBACK_CONTEXT_ALIGN
#undef STEM_CALLBACK_DURING_HOUSEKEEPING
#undef STEM_CALLBACK_BEFORE_FRAG
#undef STEM_CALLBACK_DURING_FRAG
#undef STEM_CALLBACK_AFTER_FRAG
#undef STEM_CALLBACK_SHOULD_SHUTDOWN

/* ─── Scratch footprint and alignment ─── */

static ulong
tkpoly_scratch_align_tile( void ) {
    return TKPOLY_CTX_ALIGN;
}

static ulong
tkpoly_scratch_footprint_tile( fd_topo_tile_t const * tile ) {
    (void)tile;
    /* Context */
    ulong footprint = fd_ulong_align_up( sizeof(tkpoly_ctx_t), TKPOLY_CTX_ALIGN );

    return footprint;
}

/* ─── Pure order helpers ───
 *
 * An order intent is decided in two steps, both pure, so a unit test can
 * reach every branch:
 *
 *   tkpoly_order_precheck   malformed > duplicate > unsupported currency >
 *                           no policy for that currency > notional <= 0 >
 *                           notional above the per-order limit.  ALLOW means
 *                           the order passed; a buy then asks tkport.
 *   tkpoly_order_exposure   for a buy, with tkport's answer: account not
 *                           held in that currency > ticker cap > sector cap
 *                           (MULTI_SECTOR is exempt from the sector cap).
 *
 * Concentration is post-trade: holding + this run's earlier allowed buys +
 * this notional, against max_bps basis points of the account's total value.
 * Equality allows.  Any arithmetic overflow denies (fail closed).
 */

uint8_t
tkpoly_order_precheck( uint8_t                     decision,
                       int                         is_duplicate,
                       TkEventOrderIntent const *  o,
                       int                         policy_present,
                       int64_t                     max_order_notional_cents,
                       uint8_t *                   failed_scope ) {
    *failed_scope = (uint8_t)TK_ORDER_SCOPE_NONE;
    if (decision == POLICY_MALFORMED_DROP)
        return POLICY_MALFORMED_DROP;
    if (is_duplicate)
        return POLICY_DUPLICATE_DROP;
    /* tknorm drops an unsupported currency and a non-positive notional;
       tkpoly denies one that reaches it anyway (SEC-23). */
    if (!tk_currency_valid(o->currency) || !policy_present) {
        *failed_scope = (uint8_t)TK_ORDER_SCOPE_POLICY;
        return POLICY_DENY;
    }
    if (o->notional_cents <= 0 || o->notional_cents > max_order_notional_cents) {
        *failed_scope = (uint8_t)TK_ORDER_SCOPE_NOTIONAL_PER_ORDER;
        return POLICY_DENY;
    }
    return POLICY_ALLOW;
}

/* Nonzero when `exposure_cents` is above `max_bps` of `account_value_cents`,
   or when the comparison overflows. */
static int
tkpoly_over_cap( int64_t exposure_cents, int64_t account_value_cents, uint16_t max_bps ) {
    int64_t lhs, rhs;
    if( __builtin_mul_overflow( exposure_cents, (int64_t)TK_POLICY_BPS_MAX, &lhs ) ) return 1;
    if( __builtin_mul_overflow( account_value_cents, (int64_t)max_bps, &rhs ) )        return 1;
    return lhs > rhs;
}

uint8_t
tkpoly_order_exposure( TkEventOrderIntent const * o,
                       TkPortExposureMsg const *  exposure,
                       int64_t                    run_ticker_buys_cents,
                       int64_t                    run_sector_buys_cents,
                       uint16_t                   max_ticker_bps,
                       uint16_t                   max_sector_bps,
                       uint8_t *                  failed_scope,
                       int64_t *                  ticker_post_cents,
                       int64_t *                  sector_post_cents ) {
    *failed_scope      = (uint8_t)TK_ORDER_SCOPE_NONE;
    *ticker_post_cents = 0L;
    *sector_post_cents = 0L;
    if( !exposure->present || !tk_port_exposure_ok( exposure ) ) {
        *failed_scope = (uint8_t)TK_ORDER_SCOPE_PORTFOLIO_EXPOSURE;
        return POLICY_DENY;
    }
    int64_t ticker_post, sector_post;
    int const ticker_overflow =
        __builtin_add_overflow( exposure->ticker_holding_cents, run_ticker_buys_cents, &ticker_post ) ||
        __builtin_add_overflow( ticker_post, o->notional_cents, &ticker_post );
    int const sector_overflow =
        __builtin_add_overflow( exposure->sector_holding_cents, run_sector_buys_cents, &sector_post ) ||
        __builtin_add_overflow( sector_post, o->notional_cents, &sector_post );
    if( ticker_overflow || tkpoly_over_cap( ticker_post, exposure->account_value_cents, max_ticker_bps ) ) {
        *failed_scope = (uint8_t)TK_ORDER_SCOPE_TICKER_CONCENTRATION;
        *ticker_post_cents = ticker_overflow ? INT64_MAX : ticker_post;
        return POLICY_DENY;
    }
    *ticker_post_cents = ticker_post;
    if( o->sector==(uint8_t)TK_GICS_SECTOR_MULTI_SECTOR ) return POLICY_ALLOW;
    if( sector_overflow || tkpoly_over_cap( sector_post, exposure->account_value_cents, max_sector_bps ) ) {
        *failed_scope = (uint8_t)TK_ORDER_SCOPE_SECTOR_CONCENTRATION;
        *sector_post_cents = sector_overflow ? INT64_MAX : sector_post;
        return POLICY_DENY;
    }
    *sector_post_cents = sector_post;
    return POLICY_ALLOW;
}

/* A verdict an upstream tile already reached that tkpoly must not replace
   with its own (SEC-23, Gap 1): any restrictive outcome.  ALLOW is tkings's
   framing stamp, MALFORMED_DROP keeps its own branch, and DUPLICATE_DROP is
   tkpoly's to stamp. */
int
tkpoly_upstream_verdict_preserved( uint8_t decision ) {
    return decision == (uint8_t)POLICY_DENY ||
           decision == (uint8_t)POLICY_REQUIRE_APPROVAL ||
           decision == (uint8_t)POLICY_ESCALATE ||
           decision == (uint8_t)POLICY_REQUIRE_MORE_EVIDENCE;
}

/* A policy update's outcome and result code.  Precedence: malformed >
   duplicate > unsupported currency > actor role > state.  The update names
   the currency whose limit it changes; `policy_present` is that currency's.
   Only the admin role may change a policy; create needs no policy for the
   currency, update and delete need one.  A denial leaves every policy
   untouched.  `actor_role` is the event's (TkEvent.actor_role): a policy
   update carries no other.  Pure: the caller applies an APPLIED result. */
uint8_t
tkpoly_policy_update_helper( uint8_t   decision,
                             int       is_duplicate,
                             uint8_t   op,
                             uint8_t   actor_role,
                             uint8_t   currency,
                             int       policy_present,
                             uint8_t * result ) {
    *result = TK_POLICY_RESULT_NONE;
    if (decision == POLICY_MALFORMED_DROP)
        return POLICY_MALFORMED_DROP;
    if (is_duplicate)
        return POLICY_DUPLICATE_DROP;
    if (!tk_currency_valid(currency)) {
        /* tknorm drops it; tkpoly has no policy slot to index (SEC-23). */
        *result = TK_POLICY_RESULT_DENIED_CURRENCY;
        return POLICY_DENY;
    }
    if (actor_role != TK_ACTOR_ROLE_POLICY_ADMIN) {
        *result = TK_POLICY_RESULT_DENIED_ROLE;
        return POLICY_DENY;
    }
    if (op == TK_POLICY_OP_CREATE && policy_present) {
        *result = TK_POLICY_RESULT_DENIED_EXISTS;
        return POLICY_DENY;
    }
    if ((op == TK_POLICY_OP_UPDATE || op == TK_POLICY_OP_DELETE) && !policy_present) {
        *result = TK_POLICY_RESULT_DENIED_ABSENT;
        return POLICY_DENY;
    }
    if (op != TK_POLICY_OP_CREATE && op != TK_POLICY_OP_UPDATE && op != TK_POLICY_OP_DELETE) {
        /* tknorm drops an unknown op; a fragment that gets here anyway is not
           a change to apply. */
        *result = TK_POLICY_RESULT_DENIED_OP;
        return POLICY_DENY;
    }
    *result = TK_POLICY_RESULT_APPLIED;
    return POLICY_ALLOW;
}

/* An agent request is proposal-first and never executes, so it carries no
   financial exposure to gate here: past malformed and duplicate it is allowed
   (plan v2.NN rev 2, resolved decision O1).  The model and agent governance
   (allowlists, budgets, limits) stays with tkmodl and tkagnt. */
uint8_t
tkpoly_agent_request_helper( uint8_t decision, int is_duplicate ) {
    if (decision == POLICY_MALFORMED_DROP)
        return POLICY_MALFORMED_DROP;
    if (is_duplicate)
        return POLICY_DUPLICATE_DROP;
    return POLICY_ALLOW;
}

/* An agent tier update changes which model tier tkagnt serves chat requests
   at.  The same rule as a policy update (plan v2.NN-investment-full-workflow-
   stubs, Task 15): only POLICY_ADMIN may change it.  Malformed and duplicate
   keep their usual precedence.  Whether a tkmodl instance serves the tier is
   tkagnt's to check.  Pure; exported for the Zig unit test. */
uint8_t
tkpoly_agent_tier_update_helper( uint8_t decision, int is_duplicate, uint8_t actor_role ) {
    if (decision == POLICY_MALFORMED_DROP)
        return POLICY_MALFORMED_DROP;
    if (is_duplicate)
        return POLICY_DUPLICATE_DROP;
    if (actor_role != TK_ACTOR_ROLE_POLICY_ADMIN)
        return POLICY_DENY;
    return POLICY_ALLOW;
}

/* The id of the request envelope an event of a kind tkpoly decides asks for
   (tk_capability_envelope.h), or 0 for any other kind.  `policy_version` is
   the trading order policy version the event is decided under: for a policy update,
   the version before it.  An agent request's envelope is its scope with the
   event's case and the run tkdisp will give it, so tkmodl and tkagnt compute
   the same id from the scope tkdisp stamps.  Pure; exported for the Zig
   parity test. */
uint64_t
tkpoly_envelope_id( TkEvent const * ev, uint8_t environment, uint32_t policy_version ) {
    TkCapabilityEnvelope e;
    uint8_t pv[ TK_ORDER_POLICY_VERSION_SZ ];
    tk_order_policy_version( pv, policy_version );
    if( ev->kind==TK_EVENT_KIND_ORDER_INTENT )
        tk_capenv_from_order_intent( &e, ev, environment, pv );
    else if( ev->kind==TK_EVENT_KIND_POLICY_UPDATE )
        tk_capenv_from_policy_update( &e, ev, environment, pv );
    else if( ev->kind==TK_EVENT_KIND_AGENT_TIER_UPDATE )
        tk_capenv_from_agent_tier_update( &e, ev, environment, pv );
    else if( ev->kind==TK_EVENT_KIND_AGENT_REQUEST )
        tk_capenv_from_model_scope( &e, &ev->body.agent_request.scope, ev->case_id,
                                    tk_event_agent_run_id( ev ), environment );
    else
        return 0UL;
    return tk_capability_envelope_hash( &e );
}

/* ─── Scratch-base counter readers ─── */

ulong
tkpoly_ctx_processed( void * scratch ) {
    tkpoly_ctx_t * ctx = (tkpoly_ctx_t *)scratch;
    return ctx->processed;
}

ulong
tkpoly_ctx_allowed( void * scratch ) {
    tkpoly_ctx_t * ctx = (tkpoly_ctx_t *)scratch;
    return ctx->allowed;
}

ulong
tkpoly_ctx_denied( void * scratch ) {
    tkpoly_ctx_t * ctx = (tkpoly_ctx_t *)scratch;
    return ctx->denied;
}

ulong
tkpoly_ctx_port_queries( void * scratch ) {
    tkpoly_ctx_t * ctx = (tkpoly_ctx_t *)scratch;
    return ctx->port_queries;
}

ulong
tkpoly_ctx_port_refused( void * scratch ) {
    tkpoly_ctx_t * ctx = (tkpoly_ctx_t *)scratch;
    return ctx->port_refused;
}

/* ─── Callbacks ─── */

static void
tkpoly_privileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
    (void)topo;
    (void)tile;

    void * scratch = fd_topo_obj_laddr( (fd_topo_t *)topo, tile->tile_obj_id );
    tkpoly_ctx_t * ctx = STK_GET_CTX(tkpoly_ctx_t, scratch, TKPOLY_CTX_ALIGN);

    ctx->processed = 0;
    ctx->allowed = 0;
    ctx->denied = 0;
    ctx->stage_valid = 0;
    ctx->cnc = NULL;
    ctx->event_count = 0;
    ctx->input_exhausted = 0;
    /* No policy until one is created: orders are denied (fail closed). */
    memset(ctx->policy_present, 0, sizeof(ctx->policy_present));
    memset(ctx->policy_notional_cents, 0, sizeof(ctx->policy_notional_cents));
    memset(ctx->policy_ticker_bps, 0, sizeof(ctx->policy_ticker_bps));
    memset(ctx->policy_sector_bps, 0, sizeof(ctx->policy_sector_bps));
    ctx->stage_is_port = 0;
    ctx->awaiting = 0;
    ctx->port_queries = 0UL;
    ctx->port_refused = 0UL;
    memset(ctx->run_buys, 0, sizeof(ctx->run_buys));
    ctx->run_buy_cnt = 0UL;
    ctx->policy_version = 0U;
    ctx->policy_updates_applied = 0UL;
    ctx->policy_updates_denied = 0UL;
    ctx->warned_no_policy = 0;
    ctx->event_count = tile->tickoni.event_count;
    /* Every envelope names its environment: without one there is nothing to
       hash, so the tile does not start (fail closed). */
    ctx->environment = tile->tickoni.environment;
    if( FD_UNLIKELY( !tk_environment_known( ctx->environment ) ) )
        FD_LOG_ERR(( "tkpoly: no deployment environment configured (%u)", (uint)ctx->environment ));

    FD_LOG_NOTICE(( "tkpoly: privileged init ctx=%p", ctx ));
}

static void
tkpoly_unprivileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
    (void)topo;
    (void)tile;

    void * scratch = fd_topo_obj_laddr( (fd_topo_t *)topo, tile->tile_obj_id );
    tkpoly_ctx_t * ctx = STK_GET_CTX(tkpoly_ctx_t, scratch, TKPOLY_CTX_ALIGN);

    STK_UNPRIV_INIT(topo, tile, ctx);
    if (FD_UNLIKELY(!ctx->cnc))
        FD_LOG_ERR(( "tkpoly: CNC object not found for tile %lu", tile->id ));

    /* Cardinality first: tkpoly consumes the spine's events and tkport's
       exposure replies, and produces tkaudt's input, an optional tkdisp
       input and tkport's queries, in that order.  The one other output is
       the optional diagnostic link to tkdiag, which must be the last.  A
       tkpoly without tkport cannot decide a buy, so it does not start.
       Validate before indexing the link arrays. */
    if (FD_UNLIKELY(tile->in_cnt != 2UL))
        FD_LOG_ERR(( "tkpoly: expected an event input and a tkport input, found %lu inputs", tile->in_cnt ));
    ctx->port_in_idx = stk_in_find_producer( topo, tile, TILE_ID_TKPORT );
    if( FD_UNLIKELY( ctx->port_in_idx==ULONG_MAX ) )
        FD_LOG_ERR(( "tkpoly: no input from tkport" ));
    ctx->event_in_idx = ctx->port_in_idx==0UL ? 1UL : 0UL;
    ulong pipeline_outs = tile->out_cnt - (stk_diag_out_find( topo, tile )!=ULONG_MAX ? 1UL : 0UL);
    if( FD_UNLIKELY( pipeline_outs<2UL || pipeline_outs>3UL ) )
        FD_LOG_ERR(( "tkpoly: expected two or three pipeline outputs, found %lu", pipeline_outs ));
    stk_diag_out_init(&ctx->diag, topo, tile, pipeline_outs);
    ctx->audit_out = stk_out_find_consumer( topo, tile, TILE_ID_TKAUDT );
    ctx->disp_out  = stk_out_find_consumer( topo, tile, TILE_ID_TKDISP );
    ctx->port_out  = stk_out_find_consumer( topo, tile, TILE_ID_TKPORT );
    if( FD_UNLIKELY( ctx->audit_out==ULONG_MAX || ctx->port_out==ULONG_MAX ||
                     (pipeline_outs==3UL && ctx->disp_out==ULONG_MAX) ) )
        FD_LOG_ERR(( "tkpoly: outputs must feed tkaudt, optional tkdisp, then tkport" ));
    if( FD_UNLIKELY( ctx->audit_out!=0UL || ctx->port_out!=pipeline_outs-1UL ||
                     (ctx->disp_out!=ULONG_MAX && ctx->disp_out!=1UL) ) )
        FD_LOG_ERR(( "tkpoly: output order must be tkaudt, tkdisp, tkport" ));

    /* Fail startup on a missing join, a missing dcache or a short MTU:
       otherwise every fragment would be silently rejected. */
    stk_link_in_init (&ctx->in,      topo, tile, ctx->event_in_idx, (ulong)TK_EVENT_SIZE);
    stk_link_in_init (&ctx->port_in, topo, tile, ctx->port_in_idx,  (ulong)sizeof(TkPortExposureMsg));
    for( ulong o=0UL; o<pipeline_outs; o++ )
        stk_link_out_init(&ctx->out[o], topo, tile, o,
                          o==ctx->port_out ? (ulong)sizeof(TkPortQueryMsg) : (ulong)TK_EVENT_SIZE);

    FD_LOG_NOTICE(( "tkpoly: unprivileged init tile_id=%lu cnc=%p in_chunk0=%lu in_wmark=%lu out_chunk0=%lu out_wmark=%lu",
                    tile->id, ctx->cnc, ctx->in.chunk0, ctx->in.wmark,
                    ctx->out[ctx->audit_out].chunk0, ctx->out[ctx->audit_out].wmark ));
}

/* While an order waits for its exposure reply, the next event stays upstream:
   the reply decides the order with the policy as it stood, and events keep
   their order.  Replies are always polled. */
static int
tkpoly_before_frag( tkpoly_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig ) {
    (void)seq; (void)sig;
    if( in_idx==ctx->event_in_idx && ctx->awaiting ) return -1;
    return 0;
}

static void
tkpoly_during_frag( tkpoly_ctx_t * ctx,
                    ulong          in_idx,
                    ulong          seq,
                    ulong          sig,
                    ulong          chunk,
                    ulong          sz,
                    ulong          ctl ) {
    (void)seq; (void)ctl;

    /* A drop verdict first: every refusal below returns with it, so AFTER_FRAG
       counts the fragment in transport_dropped (SEC-21).  It also overwrites
       any stale stage from a fragment fd_stem abandoned on an overrun, so the
       next AFTER_FRAG never commits an abandoned message. */
    ctx->stage_valid   = 1;
    ctx->stage_drop    = 1;
    ctx->stage_is_port = in_idx==ctx->port_in_idx;

    if( ctx->stage_is_port ) {
        if( sig!=TK_LINK_SIG_PORT_EXPOSURE ||
            !stk_validate_frag( sz, sizeof(TkPortExposureMsg), ctx->port_in.wksp ) ) return;
        if( FD_UNLIKELY( !stk_link_in_contains( &ctx->port_in, chunk ) ) ) return;
        memcpy( &ctx->stage_port, stk_link_in_laddr( &ctx->port_in, chunk ), sizeof(TkPortExposureMsg) );
        ctx->stage_drop = 0;
        return;
    }

    if (sig!=TK_LINK_SIG_EVENT || !stk_validate_frag(sz, TK_EVENT_SIZE, ctx->in.wksp))
        return;

    /* Chunk bounds: must be [in_chunk0, in_wmark].  Prevents out-of-bounds
       reads from the input dcache when fd_stem delivers a corrupted or
       replayed chunk index. */
    if (FD_UNLIKELY(!stk_link_in_contains(&ctx->in, chunk)))
        return;

    TkEvent const * msg_in = stk_link_in_laddr(&ctx->in, chunk);

    /* Stage the input message */
    memcpy(&ctx->staged_message, msg_in, sizeof(TkEvent));
    ctx->stage_drop = 0;
    ctx->stage_sz = sizeof(TkEvent);
}

/* A policy update: apply it to the policy the tile holds when tkpoly allows
   it, and stamp the result and the version after it on the event. */
static uint8_t
tkpoly_decide_policy_update( tkpoly_ctx_t * ctx, TkEvent * msg ) {
    TkEventPolicyUpdate * u = &msg->body.policy_update;
    uint8_t const cur = u->currency;
    int const cur_ok = tk_currency_valid(cur);
    uint8_t result = TK_POLICY_RESULT_NONE;
    /* The envelope is decided under the policy as it stands before this
       update. */
    msg->capability_envelope_id = tkpoly_envelope_id( msg, ctx->environment, ctx->policy_version );
    uint8_t const outcome = tkpoly_policy_update_helper(
        msg->decision, (int)msg->duplicate, u->op, msg->actor_role, cur,
        cur_ok ? ctx->policy_present[cur] : 0, &result);
    if (result == TK_POLICY_RESULT_APPLIED) {
        /* APPLIED implies a supported currency: the helper checked it. */
        if (u->op == TK_POLICY_OP_DELETE) {
            ctx->policy_present[cur]        = 0;
            ctx->policy_notional_cents[cur] = 0;
            ctx->policy_ticker_bps[cur]     = 0U;
            ctx->policy_sector_bps[cur]     = 0U;
        } else {
            ctx->policy_present[cur]        = 1;
            ctx->policy_notional_cents[cur] = u->max_order_notional_cents;
            ctx->policy_ticker_bps[cur]     = u->max_ticker_bps;
            ctx->policy_sector_bps[cur]     = u->max_sector_bps;
        }
        ctx->policy_version += 1U;
        ctx->policy_updates_applied += 1UL;
    } else if (result != TK_POLICY_RESULT_NONE) {
        ctx->policy_updates_denied += 1UL;
    }
    u->result = result;
    u->applied_version = ctx->policy_version;
    FD_LOG_NOTICE(( "tkpoly: policy update op=%u role=%u currency=%u result=%u version=%u present=%d notional=%ldc ticker=%ubps sector=%ubps",
                    (uint)u->op, (uint)msg->actor_role, (uint)cur, (uint)result, (uint)ctx->policy_version,
                    cur_ok ? ctx->policy_present[cur] : 0,
                    cur_ok ? (long)ctx->policy_notional_cents[cur] : 0L,
                    cur_ok ? (uint)ctx->policy_ticker_bps[cur] : 0U,
                    cur_ok ? (uint)ctx->policy_sector_bps[cur] : 0U ));
    return outcome;
}

/* The run's allowed-buy slot for a ticker (is_sector 0) or a sector of one
   account and currency, or NULL when there is none and `create` is 0 or the
   table is full. */
static void *
tkpoly_run_slot( tkpoly_ctx_t * ctx, TkEventOrderIntent const * o, int is_sector, int create ) {
    for( ulong i=0UL; i<ctx->run_buy_cnt; i++ ) {
        __typeof__(ctx->run_buys[0]) * r = &ctx->run_buys[i];
        if( r->account_id!=o->account_id || r->currency!=o->currency || r->is_sector!=(uint8_t)is_sector ) continue;
        if( is_sector ? r->sector==o->sector : !memcmp( r->ticker, o->ticker, TK_ORDER_TICKER_SZ ) ) return r;
    }
    if( !create || ctx->run_buy_cnt==TKPOLY_RUN_BUYS_MAX ) return NULL;
    __typeof__(ctx->run_buys[0]) * r = &ctx->run_buys[ ctx->run_buy_cnt++ ];
    memset( r, 0, sizeof(*r) );
    r->account_id = o->account_id;
    r->currency   = o->currency;
    r->is_sector  = (uint8_t)is_sector;
    r->sector     = o->sector;
    r->used       = 1U;
    if( !is_sector ) memcpy( r->ticker, o->ticker, TK_ORDER_TICKER_SZ );
    return r;
}

static int64_t
tkpoly_run_buys( tkpoly_ctx_t * ctx, TkEventOrderIntent const * o, int is_sector ) {
    __typeof__(ctx->run_buys[0]) * r = tkpoly_run_slot( ctx, o, is_sector, 0 );
    return r ? r->cents : 0L;
}

/* TKPOLY_PENDING: the order passed its precheck and is a buy; its query is
   sent and the decision waits for tkport's reply. */
#define TKPOLY_PENDING ((uint8_t)0xffU)

/* An order intent, decided under the policy the tile holds for its currency.
   A buy that passes the precheck asks tkport for its exposure. */
static uint8_t
tkpoly_decide_order( tkpoly_ctx_t * ctx, TkEvent * msg, fd_stem_context_t * stem ) {
    TkEventOrderIntent * o = &msg->body.order_intent;
    /* The policy version this order is decided under: tkaudt records it as
       the decision's rule_id and header policy version. */
    o->policy_version = ctx->policy_version;
    msg->capability_envelope_id = tkpoly_envelope_id( msg, ctx->environment, ctx->policy_version );
    uint8_t const cur = o->currency;
    int const cur_ok = tk_currency_valid(cur);
    int const present = cur_ok ? ctx->policy_present[cur] : 0;
    uint8_t failed = (uint8_t)TK_ORDER_SCOPE_NONE;
    uint8_t const outcome = tkpoly_order_precheck(
        msg->decision, (int)msg->duplicate, o, present,
        cur_ok ? ctx->policy_notional_cents[cur] : 0, &failed);
    o->failed_scope = failed;
    if (outcome == (uint8_t)POLICY_DENY && !cur_ok) {
        FD_LOG_WARNING(( "tkpoly: order denied: unsupported currency=%u source_offset=%lu",
                         (uint)cur, (ulong)msg->source_offset ));
    } else if (outcome == (uint8_t)POLICY_DENY && !present && !ctx->warned_no_policy) {
        ctx->warned_no_policy = 1;
        FD_LOG_WARNING(( "tkpoly: order denied: no policy is set for currency=%u (a policy_admin must create one)",
                         (uint)cur ));
    }
    if( outcome!=(uint8_t)POLICY_ALLOW || o->side!=(uint8_t)TK_ORDER_SIDE_BUY ) return outcome;

    TkPortQueryMsg q;
    memset( &q, 0, sizeof(q) );
    q.request_id = msg->global_ordinal;
    q.account_id = o->account_id;
    q.currency   = o->currency;
    q.sector     = o->sector;
    memcpy( q.ticker, o->ticker, TK_ORDER_TICKER_SZ );
    stk_link_out_publish( &ctx->out[ctx->port_out], stem, ctx->port_out, TK_LINK_SIG_PORT_QUERY, &q, sizeof(q) );
    ctx->port_queries += 1UL;
    return TKPOLY_PENDING;
}

/* The buy waiting for this reply, decided on tkport's exposure and this
   run's earlier allowed buys.  An allowed buy is added to the run's table. */
static uint8_t
tkpoly_decide_buy( tkpoly_ctx_t * ctx, TkEvent * msg, TkPortExposureMsg const * exposure ) {
    TkEventOrderIntent * o = &msg->body.order_intent;
    uint8_t const cur = o->currency;
    uint8_t failed;
    int64_t ticker_post, sector_post;
    uint8_t outcome = tkpoly_order_exposure(
        o, exposure, tkpoly_run_buys( ctx, o, 0 ), tkpoly_run_buys( ctx, o, 1 ),
        ctx->policy_ticker_bps[cur], ctx->policy_sector_bps[cur],
        &failed, &ticker_post, &sector_post );
    if( outcome==(uint8_t)POLICY_ALLOW ) {
        __typeof__(ctx->run_buys[0]) * t = tkpoly_run_slot( ctx, o, 0, 1 );
        __typeof__(ctx->run_buys[0]) * c = o->sector==(uint8_t)TK_GICS_SECTOR_MULTI_SECTOR ? NULL : tkpoly_run_slot( ctx, o, 1, 1 );
        if( FD_UNLIKELY( !t || (o->sector!=(uint8_t)TK_GICS_SECTOR_MULTI_SECTOR && !c) ) ) {
            FD_LOG_WARNING(( "tkpoly: order denied: the run's buy table is full source_offset=%lu",
                             (ulong)msg->source_offset ));
            outcome = (uint8_t)POLICY_DENY;
            failed  = (uint8_t)TK_ORDER_SCOPE_PORTFOLIO_EXPOSURE;
        } else {
            t->cents += o->notional_cents;
            if( c ) c->cents += o->notional_cents;
        }
    }
    o->failed_scope          = failed;
    o->account_value_cents   = exposure->present ? exposure->account_value_cents : 0L;
    o->ticker_exposure_cents = ticker_post;
    o->sector_exposure_cents = sector_post;
    return outcome;
}

/* A kind with no branch of its own is denied by default (SEC-17).  tknorm
   should have rejected it; tkpoly fails closed rather than rely on that.
   Malformed and duplicate keep their usual precedence so tknorm's attribution
   of a malformed event survives. */
static uint8_t
tkpoly_decide_unknown( TkEvent const * msg ) {
    uint8_t outcome;
    if (msg->decision == (uint8_t)POLICY_MALFORMED_DROP)
        outcome = (uint8_t)POLICY_MALFORMED_DROP;
    else if (msg->duplicate)
        outcome = (uint8_t)POLICY_DUPLICATE_DROP;
    else
        outcome = (uint8_t)POLICY_DENY;
    FD_LOG_WARNING(( "tkpoly: unknown event kind=%u source_offset=%lu outcome=%u",
                     (uint)msg->kind, (ulong)msg->source_offset, (uint)outcome ));
    return outcome;
}

/* The helper returns MALFORMED_DROP only for an incoming malformed_drop,
   which tknorm already decided and attributed.  Preserving both is the
   point: a malformed source fact still has to reach tkaudt carrying the
   producer that rejected it.  A preserved upstream verdict keeps its
   decision and attribution the same way.  Every other outcome is tkpoly's. */
static void
tkpoly_stamp( tkpoly_ctx_t * ctx, TkEvent * msg, uint8_t outcome ) {
    msg->decision = outcome;
    /* Exactly the six tile-id bytes.  TILE_ID_TKPOLY is a string
       literal, so sizeof() would also copy its terminator one byte past
       the field. */
    memcpy(msg->decided_by, TILE_ID_TKPOLY, sizeof(msg->decided_by));

    /* allowed/denied count order-intent, agent-request and unknown-kind
       decisions; policy updates have their own counters, and agent tier
       updates are visible in the audit chain only. */
    if (msg->kind != TK_EVENT_KIND_POLICY_UPDATE && msg->kind != TK_EVENT_KIND_AGENT_TIER_UPDATE) {
        if (outcome == (uint8_t)POLICY_DENY)
            ctx->denied += 1;
        else if (outcome == (uint8_t)POLICY_ALLOW)
            ctx->allowed += 1;
    }
    /* DUPLICATE_DROP is owned by tkpoly but is neither allowed nor
       denied; tkdedu already counted it. */
}

/* CNC slot schema (tk_cnc_app.h, mapped by tile_registry.zig). */
static void
tkpoly_publish_counters( tkpoly_ctx_t * ctx ) {
    stk_publish_counter(ctx->cnc, (ulong)TK_CNC_TKPOLY_ALLOWED, ctx->allowed);
    stk_publish_counter(ctx->cnc, (ulong)TK_CNC_TKPOLY_DENIED, ctx->denied);
    /* The policy the tile holds, readable without a reply link: updates
       applied and denied, the version, then one limit gauge per currency
       (0 while that currency has no policy; tknorm requires a created or
       updated limit to be > 0, so nonzero means present). */
    stk_publish_counter(ctx->cnc, (ulong)TK_CNC_TKPOLY_UPDATES_APPLIED, ctx->policy_updates_applied);
    stk_publish_counter(ctx->cnc, (ulong)TK_CNC_TKPOLY_UPDATES_DENIED, ctx->policy_updates_denied);
    stk_publish_counter(ctx->cnc, (ulong)TK_CNC_TKPOLY_POLICY_VERSION, (uint64_t)ctx->policy_version);
    for (ulong c = 1UL; c < (ulong)TK_CURRENCY_CNT; c++)
        stk_publish_counter(ctx->cnc, (ulong)TK_CNC_TKPOLY_LIMIT0 + c - 1UL,
                            ctx->policy_present[c] ? (uint64_t)ctx->policy_notional_cents[c] : 0UL);
}

/* The run-end control: forwarded on every output, then the tile stops. */
static void
tkpoly_forward_run_end( tkpoly_ctx_t * ctx, TkEvent * msg, fd_stem_context_t * stem ) {
    if( FD_UNLIKELY( !tk_event_run_end_ok( msg ) ) ) FD_LOG_ERR(( "tkpoly: malformed run-end event" ));
    msg->pipeline_hops += 1;
    stk_link_out_publish(&ctx->out[ctx->audit_out], stem, ctx->audit_out, TK_LINK_SIG_EVENT, msg, ctx->stage_sz);
    if( ctx->disp_out!=ULONG_MAX )
        stk_link_out_publish(&ctx->out[ctx->disp_out], stem, ctx->disp_out, TK_LINK_SIG_EVENT, msg, ctx->stage_sz);
    /* tkport stops on the run's end too: an empty query under the run-end
       signature. */
    TkPortQueryMsg end;
    memset( &end, 0, sizeof(end) );
    stk_link_out_publish(&ctx->out[ctx->port_out], stem, ctx->port_out, TK_LINK_SIG_RUN_END, &end, sizeof(end));
    ctx->input_exhausted = 1;
}

/* The outcome of one event: a preserved upstream verdict, or tkpoly's own
   decision for the event's kind. */
static uint8_t
tkpoly_decide( tkpoly_ctx_t * ctx, TkEvent * msg, int preserved, fd_stem_context_t * stem ) {
    if (preserved) {
        FD_LOG_WARNING(( "tkpoly: upstream verdict preserved kind=%u source_offset=%lu decision=%u",
                         (uint)msg->kind, (ulong)msg->source_offset, (uint)msg->decision ));
        return msg->decision;
    }
    if (msg->kind == TK_EVENT_KIND_POLICY_UPDATE) return tkpoly_decide_policy_update(ctx, msg);
    if (msg->kind == TK_EVENT_KIND_ORDER_INTENT)  return tkpoly_decide_order(ctx, msg, stem);
    if (msg->kind == TK_EVENT_KIND_AGENT_REQUEST) {
        msg->capability_envelope_id = tkpoly_envelope_id( msg, ctx->environment, ctx->policy_version );
        return tkpoly_agent_request_helper(msg->decision, (int)msg->duplicate);
    }
    if (msg->kind == TK_EVENT_KIND_AGENT_TIER_UPDATE) {
        msg->capability_envelope_id = tkpoly_envelope_id( msg, ctx->environment, ctx->policy_version );
        uint8_t const outcome = tkpoly_agent_tier_update_helper(msg->decision, (int)msg->duplicate, msg->actor_role);
        FD_LOG_NOTICE(( "tkpoly: agent tier update role=%u tier=%u outcome=%u",
                        (uint)msg->actor_role, (uint)msg->body.agent_tier_update.tier, (uint)outcome ));
        return outcome;
    }
    return tkpoly_decide_unknown(msg);
}

/* Stamps and publishes a decided event, then commits the counters and the
   diagnostic fragment.  Every committed event is forwarded on the audit
   path — allow, deny, duplicate and malformed alike: a financial rejection is
   still a valid transport message. */
static void
tkpoly_publish_decided( tkpoly_ctx_t * ctx, TkEvent * msg, uint8_t outcome, int preserved,
                        fd_stem_context_t * stem, ulong in_idx, ulong seq ) {
    /* A drop reached no capability decision, so its record names no
       envelope (the per-record rule, architecture.md, Capability Envelope). */
    if (outcome == (uint8_t)POLICY_MALFORMED_DROP || outcome == (uint8_t)POLICY_DUPLICATE_DROP)
        msg->capability_envelope_id = 0UL;
    if (!preserved && outcome != (uint8_t)POLICY_MALFORMED_DROP)
        tkpoly_stamp(ctx, msg, outcome);

    if( outcome==(uint8_t)POLICY_ALLOW &&
        (msg->kind==TK_EVENT_KIND_ORDER_INTENT || msg->kind==TK_EVENT_KIND_AGENT_REQUEST ||
         msg->kind==TK_EVENT_KIND_AGENT_TIER_UPDATE) &&
        ctx->disp_out!=ULONG_MAX ) msg->flags |= TK_EVENT_FLAG_DISPATCHED;
    stk_link_out_publish(&ctx->out[ctx->audit_out], stem, ctx->audit_out, TK_LINK_SIG_EVENT, msg, sizeof(TkEvent));
    if( msg->flags & TK_EVENT_FLAG_DISPATCHED )
        stk_link_out_publish(&ctx->out[ctx->disp_out], stem, ctx->disp_out, TK_LINK_SIG_EVENT, msg, sizeof(TkEvent));

    ctx->processed += 1;
    tkpoly_publish_counters(ctx);

    /* Diagnostic fragment: the cumulative counters just committed.  It goes to
       an unreliable link, so it draws no credit and STEM_BURST stays 1.
       Gate on processed, never allowed+denied: duplicate and malformed events
       count toward completion too, so the tile self-exits on the Nth
       committed message instead of waiting for an (N+1)th that never comes. */
    stk_diag_publish(&ctx->diag, stem, in_idx, seq, ctx->processed,
                     ctx->denied + ctx->transport_dropped, 0UL);
}

/* tkport's reply: it decides the waiting buy.  A reply with no waiting buy,
   or for another request, is refused and counted; the buy keeps waiting. */
static void
tkpoly_on_exposure( tkpoly_ctx_t * ctx, fd_stem_context_t * stem, ulong in_idx, ulong seq ) {
    TkPortExposureMsg const * e = &ctx->stage_port;
    if( FD_UNLIKELY( !ctx->awaiting || e->request_id!=ctx->pending.global_ordinal ) ) {
        ctx->port_refused += 1UL;
        FD_LOG_WARNING(( "tkpoly: refused an exposure reply for request %lu (awaiting=%d)",
                         (ulong)e->request_id, ctx->awaiting ));
        return;
    }
    ctx->awaiting = 0;
    uint8_t const outcome = tkpoly_decide_buy( ctx, &ctx->pending, e );
    tkpoly_publish_decided( ctx, &ctx->pending, outcome, 0, stem, in_idx, seq );
}

static void
tkpoly_after_frag( tkpoly_ctx_t *      ctx,
                   ulong               in_idx,
                   ulong               seq,
                   ulong               sig,
                   ulong               sz,
                   ulong               tsorig,
                   ulong               tspub,
                   fd_stem_context_t * stem ) {
    (void)sig; (void)sz; (void)tsorig; (void)tspub;

    if (!ctx->stage_valid)
        return;
    ctx->stage_valid = 0;

    /* A fragment DURING_FRAG refused: there is no event to decide or audit,
       so it is counted and reported, never published.  It is not a
       committed message, so it does not advance `processed`. */
    if( ctx->stage_drop ) {
        ctx->transport_dropped += 1;
        stk_diag_publish(&ctx->diag, stem, in_idx, seq, ctx->processed,
                         ctx->denied + ctx->transport_dropped, 0UL);
        return;
    }

    if( ctx->stage_is_port ) {
        tkpoly_on_exposure( ctx, stem, in_idx, seq );
        return;
    }

    TkEvent * msg = &ctx->staged_message;

    if( msg->kind==TK_EVENT_KIND_RUN_END ) {
        tkpoly_forward_run_end(ctx, msg, stem);
        return;
    }
    msg->flags &= (uint8_t)~TK_EVENT_FLAG_DISPATCHED;

    /* One hop per consumed event, counted on the commit path so an
       abandoned speculative read never inflates it. */
    msg->pipeline_hops += 1;

    /* An upstream restrictive verdict stands (SEC-23, Gap 1).  It is checked
       before any branch so a preserved verdict neither changes the policy this
       tile holds nor moves a counter of tkpoly's own decisions; the event keeps
       its decision and attribution and is published on the audit path only. */
    int const preserved = tkpoly_upstream_verdict_preserved(msg->decision);

    uint8_t const outcome = tkpoly_decide(ctx, msg, preserved, stem);
    if( outcome==TKPOLY_PENDING ) {
        /* The query is out; the decision waits for tkport's reply, and the
           event input is held until then (BEFORE_FRAG). */
        ctx->pending  = *msg;
        ctx->awaiting = 1;
        return;
    }
    tkpoly_publish_decided( ctx, msg, outcome, preserved, stem, in_idx, seq );
}

/* ─── Run entry point ─── */

static void
tkpoly_run_entry( fd_topo_t *      topo,
                  fd_topo_tile_t * tile ) {
    void * scratch = fd_topo_obj_laddr( topo, tile->tile_obj_id );
    tkpoly_ctx_t * ctx = (tkpoly_ctx_t *)fd_ulong_align_up( (ulong)scratch, TKPOLY_CTX_ALIGN );

    FD_LOG_DEBUG(( "tkpoly: run entry ctx=%p tile=%s:%lu", (void*)ctx, tile->name, tile->id ));

    ulong cnc_obj_id = tk_topo_find_tile_obj( topo, tile->id, "cnc" );
    if (FD_UNLIKELY(cnc_obj_id == ULONG_MAX))
        FD_LOG_ERR(( "tkpoly: CNC object not found for tile %lu", tile->id ));
    ctx->cnc = fd_topo_obj_laddr( topo, cnc_obj_id );

    tkpoly_run(topo, tile);  /* stem_run loop */

    tile->allow_shutdown = 1;
    FD_LOG_DEBUG(( "tkpoly: run exit ctx=%p processed=%lu allowed=%lu denied=%lu transport_dropped=%lu",
                   (void*)ctx, ctx->processed, ctx->allowed, ctx->denied, ctx->transport_dropped ));
}

/* ─── fd_topo_run_tile_t ─── */

fd_topo_run_tile_t TK_POLICY_RUN = {
    .name                     = TILE_ID_TKPOLY,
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
    .scratch_align            = tkpoly_scratch_align_tile,
    .scratch_footprint        = tkpoly_scratch_footprint_tile,
    .loose_footprint          = NULL,
    .privileged_init          = tkpoly_privileged_init,
    .unprivileged_init        = tkpoly_unprivileged_init,
    .run                      = tkpoly_run_entry,
    .rlimit_file_cnt_fn       = NULL,
};

STK_DEFINE_RUN_TILE_ACCESSORS(
    tk_get_policy,
    TK_POLICY_RUN,
    tkpoly_tile_scratch_align,
    tkpoly_tile_scratch_footprint
)
