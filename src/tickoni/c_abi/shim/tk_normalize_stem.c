/* tk_normalize_stem.c — Stem fd_stem tile for tknorm.

   Follows the fd_stem callback contract in stem_helpers.h:
   - DURING_FRAG: copy the TkEvent out of the input dcache into the staging
     buffer, validate the kind's fields (order intent: a supported
     currency, notional_cents>0, a known side, a well-formed ticker, a known
     sector and an industry of that sector, not malformed; agent request: wire versions, request
     type and prompt reference), compute the canonical event hash, stamp
     decision/decided_by, set stage_valid.  Stages only — no counters, no
     progress, no publish.
   - AFTER_FRAG: bump the normalized/invalid counters from the staged
     decision, publish to the output dcache via fd_stem_publish, publish
     progress, publish the diagnostic fragment to tkdiag when the topology
     wires one (stem_diag.h); on tkings's RUN_END, forward it and stop.
   - AFTER_CREDIT: not defined — tknorm has no fragment-independent work.
   - SHOULD_SHUTDOWN: CNC HALT + RUN_END forwarded

   Uses stem_helpers.h for shared boilerplate:
   STK_GET_CTX, stk_derive_wksp, STK_UNPRIV_INIT,
   stk_validate_frag, stk_chunk_to_gaddr,
   stk_publish_counter
*/

#define _GNU_SOURCE

#include "firedancer.h"
#include "audit_schema.h"
#include "tickoni/c_abi/shim/stem_helpers.h"
#include "tickoni/c_abi/shim/stem_diag.h"

#include "disco/topo/fd_topo.h"
#include "util/wksp/fd_wksp.h"
#include "util/fd_util.h"

#include <string.h>
#include <stddef.h>
#include <stdlib.h>

/* ─── Context ───
   tknorm_ctx_t MUST be defined BEFORE STEM_CALLBACK_CONTEXT_TYPE
   so fd_stem.c sees a complete type when it expands.
*/
typedef struct {
    /* Counters */
    uint64_t normalized;
    uint64_t invalid;

    /* Fragments refused for their transport shape (sig, size, chunk range):
       counted, reported on the diagnostic link, never published. */
    uint64_t transport_dropped;

    /* Staging state (written in during_frag, committed in after_frag).
       stage_drop marks a refused fragment. */
    int      stage_valid;
    int      stage_drop;
    uint64_t stage_sz;

    /* Pre-existing unused field; left in place to keep the scratch layout
       and this struct's shape unchanged. */
    uint64_t output_chunk;

    /* Idle threshold tracking */
    long     idle_ticks;

    /* CNC reference for shutdown detection */
    void     *cnc;

    /* Tile pointer */
    fd_topo_tile_t const *tile;

    /* Workspace pointer for dcache writes */
    stk_link_in_t in;     /* the pipeline input */

    /* Scratch-allocated output TkEvent buffer */
    TkEvent *output_msg;

    /* Event count gating */
    uint64_t event_count;
    int      input_exhausted;

    /* Output dcache allocation state */
    stk_link_out_t out[2]; /* normal path and required rejection audit path */
    ulong normal_out;
    ulong audit_out;

    /* Optional diagnostic link to tkdiag (stem_diag.h) */
    stk_diag_out_t diag;
} tknorm_ctx_t;

#define TKNORM_CTX_ALIGN alignof(tknorm_ctx_t)
#define TKNORM_OUTPUT_CAPACITY 1

/* Forward declarations */
static void tknorm_privileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile );
static void tknorm_unprivileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile );
static void tknorm_during_frag( tknorm_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig,
                                 ulong chunk, ulong sz, ulong ctl );
static void tknorm_after_frag( tknorm_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig,
                                ulong sz, ulong tsorig, ulong tspub, fd_stem_context_t * stem );
static void tknorm_run_entry( fd_topo_t * topo, fd_topo_tile_t * tile );

/* Generate a norm-specific static stem specialization. */
#define STEM_NAME                         tknorm
#define STEM_BURST                        (1UL)
#define STEM_LAZY                         ((long)10e6)
#define STEM_CALLBACK_CONTEXT_TYPE        tknorm_ctx_t
#define STEM_CALLBACK_CONTEXT_ALIGN       TKNORM_CTX_ALIGN
#define STEM_CALLBACK_DURING_HOUSEKEEPING(ctx) stk_cnc_liveness( (ctx)->cnc )
#define STEM_CALLBACK_DURING_FRAG         tknorm_during_frag
#define STEM_CALLBACK_AFTER_FRAG          tknorm_after_frag
#define STEM_CALLBACK_SHOULD_SHUTDOWN(ctx) \
    ( (ctx)->input_exhausted || \
    ( (ctx)->cnc && fd_cnc_signal_query( (fd_cnc_t *)(ctx)->cnc ) == FD_CNC_SIGNAL_HALT ) )

#include "disco/metrics/fd_metrics.h"
#include "disco/stem/fd_stem.c"

#undef STEM_NAME
#undef STEM_CALLBACK_CONTEXT_TYPE
#undef STEM_CALLBACK_CONTEXT_ALIGN
#undef STEM_CALLBACK_DURING_HOUSEKEEPING
#undef STEM_CALLBACK_DURING_FRAG
#undef STEM_CALLBACK_AFTER_FRAG
#undef STEM_CALLBACK_SHOULD_SHUTDOWN

/* ─── Canonical event hash: FNV-1a 64-bit, seed AUDIT_INITIAL_HASH (0) ───

   Order intent: matches synthetic_orders.zig:stableEventHash exactly.  Field
   order: the kind byte, idempotency_key(u64), account_id(u32),
   notional_cents(i64->u64 bitcast), currency(u8), side(u8), sector(u8),
   industry(u8), then the 8 ticker bytes; integers little-endian byte by byte.
   policy_version (tkpoly's), malformed (the producer's verdict) and padding
   are not hashed.

   Policy update: the kind byte, idempotency_key, max_order_notional_cents,
   op, currency, max_ticker_bps(u16), max_sector_bps(u16).

   Agent request: the kind byte, idempotency_key(u64), then the bytes of the
   request with every field that is not request content zeroed -- the
   per-request identities other tiles stamp (scope.run_id, scope.trace_id,
   scope.request_id, scope.prompt_hash, scope.case_id) and all padding.  Two
   requests for the same work hash the same whatever trace or case they belong
   to, so tkdedu's (idempotency_key, event_hash) rule holds for both kinds.

   No kind hashes the event-level actor_id, actor_role or workflow: a retried
   request from the same source still deduplicates (capability envelope
   story, D2).  tkpoly stamps capability_envelope_id after this hash. */
static inline void
tknorm_fnv_u64( uint64_t * h, uint64_t x, int n ) {
    for( int i=0; i<n; i++ ) { *h ^= (x & 0xff); *h *= 0x100000001b3ULL; x >>= 8; }
}

static inline void
tknorm_fnv_bytes( uint64_t * h, uint8_t const * p, ulong n ) {
    for( ulong i=0UL; i<n; i++ ) { *h ^= p[i]; *h *= 0x100000001b3ULL; }
}

static uint64_t
tknorm_event_hash( TkEvent const * ev ) {
    uint64_t h = 0ULL;  /* AUDIT_INITIAL_HASH == 0 in audit_consts.h */
    if( ev->kind==TK_EVENT_KIND_AGENT_REQUEST ) {
        /* Byte copy, then zero every padding byte and every identity field:
           a producer or router controls them, so hashing them would give
           equivalent requests different hashes and let a duplicate past
           tkdedu.  Identity fields: scope.run_id, scope.trace_id,
           scope.request_id, scope.prompt_hash, scope.case_id.  Padding:
           _pad, _pad1, prompt_ref._pad, scope._pad0, and the implicit tail
           of ModelRequestMsg after case_id (static asserts in audit_schema.h). */
        TkAgentRequestMsg canon;
        memcpy( &canon, &ev->body.agent_request, sizeof(canon) );
        canon._pad             = 0U;
        memset( canon._pad1, 0, sizeof(canon._pad1) );
        canon.prompt_ref._pad  = 0U;
        canon.scope._pad0      = 0U;
        {
            ulong tail = offsetof(ModelRequestMsg, case_id) + sizeof(canon.scope.case_id);
            memset( (uint8_t *)&canon.scope + tail, 0, sizeof(canon.scope) - tail );
        }
        canon.scope.run_id     = 0UL;
        memset( canon.scope.trace_id, 0, sizeof(canon.scope.trace_id) );
        canon.scope.request_id = 0UL;
        canon.scope.prompt_hash = 0UL;
        canon.scope.case_id    = 0UL;   /* SEC-22: routing metadata, not content */
        uint8_t kind = ev->kind;
        tknorm_fnv_bytes( &h, &kind, 1UL );
        tknorm_fnv_u64( &h, ev->idempotency_key, 8 );
        tknorm_fnv_bytes( &h, (uint8_t const *)&canon, sizeof(canon) );
        return h;
    }
    if( ev->kind==TK_EVENT_KIND_POLICY_UPDATE ) {
        /* The request's own fields only: result and applied_version are
           tkpoly's, and the padding (with the former body actor_role byte)
           is the producer's, so none of them is hashed. */
        TkEventPolicyUpdate const * u = &ev->body.policy_update;
        uint8_t kind = ev->kind;
        tknorm_fnv_bytes( &h, &kind, 1UL );
        tknorm_fnv_u64( &h, ev->idempotency_key, 8 );
        tknorm_fnv_u64( &h, (uint64_t)u->max_order_notional_cents, 8 );
        tknorm_fnv_u64( &h, (uint64_t)u->op, 1 );
        tknorm_fnv_u64( &h, (uint64_t)u->currency, 1 );
        tknorm_fnv_u64( &h, (uint64_t)u->max_ticker_bps, 2 );
        tknorm_fnv_u64( &h, (uint64_t)u->max_sector_bps, 2 );
        return h;
    }
    if( ev->kind==TK_EVENT_KIND_AGENT_TIER_UPDATE ) {
        /* The request's one field; the padding is the producer's and must be
           zero (tknorm_event_valid). */
        uint8_t kind = ev->kind;
        tknorm_fnv_bytes( &h, &kind, 1UL );
        tknorm_fnv_u64( &h, ev->idempotency_key, 8 );
        tknorm_fnv_u64( &h, (uint64_t)ev->body.agent_tier_update.tier, 1 );
        return h;
    }
    TkEventOrderIntent const * o = &ev->body.order_intent;
    uint8_t kind = ev->kind;
    tknorm_fnv_bytes( &h, &kind, 1UL );
    tknorm_fnv_u64( &h, ev->idempotency_key, 8 );
    tknorm_fnv_u64( &h, (uint64_t)o->account_id, 4 );
    tknorm_fnv_u64( &h, (uint64_t)o->notional_cents, 8 );
    tknorm_fnv_u64( &h, (uint64_t)o->currency, 1 );
    tknorm_fnv_u64( &h, (uint64_t)o->side, 1 );
    tknorm_fnv_u64( &h, (uint64_t)o->sector, 1 );
    tknorm_fnv_u64( &h, (uint64_t)o->industry, 1 );
    tknorm_fnv_bytes( &h, o->ticker, TK_ORDER_TICKER_SZ );
    return h;
}

/* The kind's own fields.  tkings has already checked the envelope. */
static int
tknorm_event_valid( TkEvent const * ev ) {
    if( ev->kind==TK_EVENT_KIND_ORDER_INTENT ) {
        TkEventOrderIntent const * o = &ev->body.order_intent;
        if( o->malformed )                                                         return 0;
        if( !tk_currency_valid( o->currency ) )                                     return 0;
        if( o->notional_cents<=0 )                                                 return 0;
        if( o->side!=TK_ORDER_SIDE_BUY && o->side!=TK_ORDER_SIDE_SELL )            return 0;
        if( !tk_order_ticker_ok( o->ticker ) )                                     return 0;
        if( !tk_gics_sector_valid( o->sector ) )                                   return 0;
        if( !tk_gics_industry_valid( o->industry ) )                               return 0;
        if( tk_gics_industry_sector( o->industry )!=o->sector )                    return 0;
        return 1;
    }
    if( ev->kind==TK_EVENT_KIND_AGENT_REQUEST ) {
        TkAgentRequestMsg const * r = &ev->body.agent_request;
        if( r->version!=TK_AGENT_WIRE_VERSION )                                 return 0;
        if( r->scope.version!=TKMODL_WIRE_VERSION )                            return 0;
        if( r->request_type!=TK_AGENT_REQ_CHAT && r->request_type!=TK_AGENT_REQ_EMBEDDING ) return 0;
        if( r->prompt_ref.prompt_len==0U ||
            r->prompt_ref.prompt_len>(uint32_t)TKAGNT_PROMPT_MAX_BYTES )       return 0;
        return 1;
    }
    if( ev->kind==TK_EVENT_KIND_POLICY_UPDATE ) {
        /* Shape only.  Whether the actor may do this, and whether the policy is
           in the state the operation needs, is tkpoly's decision.  The limits
           have one canonical encoding per operation, so equivalent requests
           hash alike. */
        TkEventPolicyUpdate const * u = &ev->body.policy_update;
        if( !tk_currency_valid( u->currency ) )                          return 0;
        if( u->op==TK_POLICY_OP_CREATE || u->op==TK_POLICY_OP_UPDATE )
            return u->max_order_notional_cents>0 &&
                   u->max_ticker_bps>=1U && u->max_ticker_bps<=TK_POLICY_BPS_MAX &&
                   u->max_sector_bps>=1U && u->max_sector_bps<=TK_POLICY_BPS_MAX;
        if( u->op==TK_POLICY_OP_DELETE )
            return u->max_order_notional_cents==0 && u->max_ticker_bps==0U && u->max_sector_bps==0U;
        return 0;
    }
    if( ev->kind==TK_EVENT_KIND_AGENT_TIER_UPDATE ) {
        /* Shape only: a chat tier and zero padding, so equivalent requests hash
           alike.  Whether the actor may change it is tkpoly's decision, and
           whether an instance serves it is tkagnt's. */
        TkEventAgentTierUpdate const * t = &ev->body.agent_tier_update;
        if( !tk_agent_tier_is_chat( t->tier ) )                          return 0;
        for( ulong i=0UL; i<sizeof(t->_pad); i++ ) if( t->_pad[i] )      return 0;
        return 1;
    }
    return 0;
}

/* ─── Exported wrappers for FFI unit tests ─── */
uint64_t
tknorm_event_hash_compute( TkEvent const * ev ) {
    return tknorm_event_hash( ev );
}

int
tknorm_event_valid_compute( TkEvent const * ev ) {
    return tknorm_event_valid( ev );
}

/* ─── Scratch footprint and alignment ───

   STEM_CALLBACK generates STEM_(scratch_footprint)( ulong in_cnt, ... ) and
   STEM_(scratch_align)( void ), but both describe fd_stem's own stack scratch
   (the in[]/cr_avail[]/event-map block, aligned to FD_STEM_SCRATCH_ALIGN) —
   not this tile's scratch object.  TK_NORM_RUN must describe the tile object,
   so the tile-specific variants below are what it points at. */

/* Alignment of the whole tile scratch object: the context and the output
   TkEvent both live in this one block, which
   tknorm_scratch_footprint_tile() lays out from offset 0, so the object's
   base must satisfy the strictest of them.  Derived from the context struct
   rather than restated as a literal — this is the single definition of
   tknorm's scratch alignment, and topob.c reads it back through
   tknorm_tile_scratch_align(). */
static ulong
tknorm_scratch_align_tile( void ) {
    return fd_ulong_max( TKNORM_CTX_ALIGN, alignof(TkEvent) );
}

static ulong
tknorm_scratch_footprint_tile( fd_topo_tile_t const * tile ) {
    (void)tile;
    ulong footprint = fd_ulong_align_up( sizeof(tknorm_ctx_t), TKNORM_CTX_ALIGN );
    /* output_msg follows aligned context */
    footprint = fd_ulong_align_up( footprint, alignof(TkEvent) );
    footprint += sizeof(TkEvent) * TKNORM_OUTPUT_CAPACITY;
    return footprint;
}

/* ─── Callbacks ─── */

static void
tknorm_privileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
    (void)topo;
    (void)tile;

    void * scratch = fd_topo_obj_laddr( (fd_topo_t *)topo, tile->tile_obj_id );
    tknorm_ctx_t * ctx = STK_GET_CTX(tknorm_ctx_t, scratch, TKNORM_CTX_ALIGN);

    ctx->normalized = 0;
    ctx->invalid = 0;
    ctx->stage_valid = 0;
    ctx->idle_ticks = 0;
    ctx->cnc = NULL;
    ctx->event_count = 0;
    ctx->input_exhausted = 0;

    /* Point output_msg at scratch block after context */
    ulong ctx_end = fd_ulong_align_up( (ulong)ctx + sizeof(tknorm_ctx_t), alignof(TkEvent) );
    ctx->output_msg = (TkEvent *)ctx_end;

    /* Event count for shutdown gating, from the tile's own configuration
       (tk_tile_configure, from TopologySpec), never the environment, which
       can differ between the supervisor and a child. */
    ctx->event_count = tile->tickoni.event_count;

    FD_LOG_NOTICE(( "tknorm: privileged init ctx=%p output=%p",
                    ctx, ctx->output_msg ));
}

static void
tknorm_unprivileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
    (void)topo;
    (void)tile;

    void * scratch = fd_topo_obj_laddr( (fd_topo_t *)topo, tile->tile_obj_id );
    tknorm_ctx_t * ctx = STK_GET_CTX(tknorm_ctx_t, scratch, TKNORM_CTX_ALIGN);

    /* Shared boilerplate: find CNC and set ctx->cnc */
    STK_UNPRIV_INIT(topo, tile, ctx);

    /* Cardinality before indexing the link arrays: one input, as tkpoly. */
    if (FD_UNLIKELY(tile->in_cnt != 1UL))
        FD_LOG_ERR(( "tknorm: expected exactly one input link, found %lu", tile->in_cnt ));

    ulong pipeline_outs = tile->out_cnt - (stk_diag_out_find( topo, tile )!=ULONG_MAX ? 1UL : 0UL);
    if( FD_UNLIKELY( pipeline_outs<1UL || pipeline_outs>2UL ) )
        FD_LOG_ERR(( "tknorm: expected one or two pipeline outputs, found %lu", pipeline_outs ));
    stk_diag_out_init(&ctx->diag, topo, tile, pipeline_outs);
    ctx->audit_out = stk_out_find_consumer( topo, tile, TILE_ID_TKAUDT );
    ctx->normal_out = stk_out_find_consumer( topo, tile, TILE_ID_TKDEDU );
    if( FD_UNLIKELY( ctx->audit_out==ULONG_MAX ) )
        FD_LOG_ERR(( "tknorm: a direct tkaudt rejection link is required" ));
    if( ctx->normal_out==ULONG_MAX ) ctx->normal_out = ctx->audit_out;
    stk_link_in_init (&ctx->in,  topo, tile, 0UL, (ulong)TK_EVENT_SIZE);
    for( ulong o=0UL; o<pipeline_outs; o++ ) stk_link_out_init(&ctx->out[o], topo, tile, o, (ulong)TK_EVENT_SIZE);

    FD_LOG_NOTICE(( "tknorm: unprivileged init tile_id=%lu cnc=%p out_chunk0=%lu out_wmark=%lu",
                    tile->id, ctx->cnc, ctx->out[ctx->normal_out].chunk0, ctx->out[ctx->normal_out].wmark ));
}

static void
tknorm_during_frag( tknorm_ctx_t * ctx,
                    ulong          in_idx,
                    ulong          seq,
                    ulong          sig,
                    ulong          chunk,
                    ulong          sz,
                    ulong          ctl ) {
    (void)in_idx; (void)seq; (void)ctl;

    /* A drop verdict first: every refusal below returns with it, so AFTER_FRAG
       counts the fragment in transport_dropped (SEC-21).  It also overwrites
       any stale stage from a fragment fd_stem abandoned on an overrun, so the
       next AFTER_FRAG never publishes an abandoned message. */
    ctx->stage_valid = 1;
    ctx->stage_drop  = 1;

    /* Shared boilerplate: empty check, size check, wksp check, chunk→gaddr */
    if (sig!=TK_LINK_SIG_EVENT || !stk_validate_frag(sz, TK_EVENT_SIZE, ctx->in.wksp))
        return;
    if (FD_UNLIKELY(!stk_link_in_contains(&ctx->in, chunk)))
        return;
    TkEvent const * msg_in = stk_link_in_laddr(&ctx->in, chunk);

    /* Stage the input.  Everything below this point is a pure function of
       the staged copy; counters, progress and the publish are committed in
       AFTER_FRAG, after fd_stem has confirmed the fragment was intact. */
    memcpy(ctx->output_msg, msg_in, sizeof(TkEvent));
    ctx->stage_drop = 0;

    if( ctx->output_msg->kind==TK_EVENT_KIND_RUN_END ) {
        if( FD_UNLIKELY( !tk_event_run_end_ok( ctx->output_msg ) ) )
            FD_LOG_ERR(( "tknorm: malformed run-end event" ));
        ctx->output_msg->pipeline_hops += 1;
        ctx->stage_sz = TK_EVENT_SIZE;
        return;
    }

    int valid = tknorm_event_valid(ctx->output_msg);
    ctx->output_msg->event_hash = tknorm_event_hash(ctx->output_msg);

    /* Stamp pipeline_hops */
    ctx->output_msg->pipeline_hops += 1;

    /* Stamp the verdict.  AFTER_FRAG reads it back off the staged message to
       pick the counter, so no separate ctx flag is needed. */
    ctx->output_msg->decision = valid ? (uint8_t)POLICY_ALLOW
                                     : (uint8_t)POLICY_MALFORMED_DROP;
    memcpy(ctx->output_msg->decided_by, TILE_ID_TKNORM, sizeof(ctx->output_msg->decided_by));

    ctx->stage_sz = TK_EVENT_SIZE;
}

/* AFTER_FRAG is the commit point: the first callback fd_stem reaches after
   its post-DURING_FRAG overrun re-check, so the only place the staged message
   is known to be intact.  It is also the only publish path — publishing in
   AFTER_CREDIT would drop the final event, because SHOULD_SHUTDOWN is
   evaluated at the top of the stem loop and the event gate below fires on the
   same iteration that stages that event. */
static void
tknorm_after_frag( tknorm_ctx_t *      ctx,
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

    /* A fragment DURING_FRAG refused: there is no event to normalize or
       audit, so it is counted and reported, never published. */
    if( ctx->stage_drop ) {
        ctx->transport_dropped += 1;
        stk_diag_publish(&ctx->diag, stem, in_idx, seq, ctx->normalized + ctx->invalid,
                         ctx->invalid + ctx->transport_dropped, 0UL);
        return;
    }

    if( ctx->output_msg->kind==TK_EVENT_KIND_RUN_END ) {
        stk_link_out_publish(&ctx->out[ctx->normal_out], stem, ctx->normal_out, TK_LINK_SIG_EVENT, ctx->output_msg, ctx->stage_sz);
        if( ctx->audit_out!=ctx->normal_out )
            stk_link_out_publish(&ctx->out[ctx->audit_out], stem, ctx->audit_out, TK_LINK_SIG_EVENT, ctx->output_msg, ctx->stage_sz);
        ctx->input_exhausted = 1;
        return;
    }

    if (ctx->output_msg->decision == (uint8_t)POLICY_MALFORMED_DROP) ctx->invalid += 1;
    else                                                             ctx->normalized += 1;

    /* Publish the staged message. */
    ulong out_idx = ctx->output_msg->decision==(uint8_t)POLICY_MALFORMED_DROP ? ctx->audit_out : ctx->normal_out;
    stk_link_out_publish(&ctx->out[out_idx], stem, out_idx, TK_LINK_SIG_EVENT, ctx->output_msg, ctx->stage_sz);

    /* Publish the two registry-owned counters (tile_registry.zig maps
       tk_cnc_app.h names tknorm's slots). */
    stk_publish_counter(ctx->cnc, TK_CNC_TKNORM_NORMALIZED, ctx->normalized);
    stk_publish_counter(ctx->cnc, TK_CNC_TKNORM_INVALID, ctx->invalid);

    /* Diagnostic fragment: the cumulative counters just committed.  It goes to
       an unreliable link, so it draws no credit and STEM_BURST stays 1. */
    stk_diag_publish(&ctx->diag, stem, in_idx, seq, ctx->normalized + ctx->invalid,
                     ctx->invalid + ctx->transport_dropped, 0UL);

    /* No event-count gate here: tknorm stops on tkings's RUN_END (above),
       which it must forward first. Stopping at a count would exit on the last
       data event and drop RUN_END, so downstream tiles never stop and the
       run-end audit record is lost. */
}

/* ─── Run entry point ─── */

static void
tknorm_run_entry( fd_topo_t *      topo,
                  fd_topo_tile_t * tile ) {
    void * scratch = fd_topo_obj_laddr( topo, tile->tile_obj_id );
    tknorm_ctx_t * ctx = (tknorm_ctx_t *)fd_ulong_align_up( (ulong)scratch, TKNORM_CTX_ALIGN );

    FD_LOG_DEBUG(( "tknorm: run entry ctx=%p tile=%s:%lu", (void*)ctx, tile->name, tile->id ));

    ulong cnc_obj_id = tk_topo_find_tile_obj( topo, tile->id, "cnc" );
    if (FD_UNLIKELY(cnc_obj_id == ULONG_MAX))
        FD_LOG_ERR(( "tknorm: CNC object not found for tile %lu", tile->id ));
    ctx->cnc = fd_topo_obj_laddr( topo, cnc_obj_id );

    tknorm_run( topo, tile );  /* stem_run loop */
    tile->allow_shutdown = 1;

    FD_LOG_DEBUG(( "tknorm: run exit ctx=%p normalized=%lu invalid=%lu transport_dropped=%lu",
                   (void*)ctx, ctx->normalized, ctx->invalid, ctx->transport_dropped ));
}

/* ─── fd_topo_run_tile_t ─── */

fd_topo_run_tile_t TK_NORM_RUN = {
    .name                     = TILE_ID_TKNORM,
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
    .scratch_align            = tknorm_scratch_align_tile,
    .scratch_footprint        = tknorm_scratch_footprint_tile,
    .loose_footprint          = NULL,
    .privileged_init          = (void (*)(fd_topo_t const *, fd_topo_tile_t const *))tknorm_privileged_init,
    .unprivileged_init        = (void (*)(fd_topo_t const *, fd_topo_tile_t const *))tknorm_unprivileged_init,
    .run                      = (void (*)(fd_topo_t *, fd_topo_tile_t *))tknorm_run_entry,
    .rlimit_file_cnt_fn       = NULL,
};

STK_DEFINE_RUN_TILE_ACCESSORS(
    tk_get_norm,
    TK_NORM_RUN,
    tknorm_tile_scratch_align,
    tknorm_tile_scratch_footprint
)
