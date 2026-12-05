/* test_tkpoly_during_frag.c — P5.2 DURING_FRAG staging and SEC-21 drop
   verdicts for tkpoly.

   Compiles the real tile source into the test and drives the real static
   tkpoly_during_frag / tkpoly_after_frag over the shared spine fixture.

   Proves:
   1. Chunk bounds are [in_chunk0, in_wmark], both inclusive, and a
      realistic workspace-relative chunk far above the link depth is
      accepted: chunk indices are wksp-relative, not 0..depth ring slots.
   2. An accepted fragment is staged verbatim, and staging changes no
      counter, policy state or output.
   3. A wrong sig, a wrong or empty size and a chunk outside the input's range
      (including one inside the 0..depth range but below in_chunk0) are each
      staged as a drop with no state change in DURING_FRAG; AFTER_FRAG counts
      each exactly once in transport_dropped, publishes nothing, and changes
      no other counter or policy state.
   4. The abandoned-fragment case: an invalid fragment after a valid,
      never-committed one replaces it with a drop, so the valid one is never
      decided or published.
   5. AFTER_FRAG with nothing staged counts and publishes nothing.
   6. After drops, an intact order is still decided (denied: no policy) and
      published on the audit path.
   7. SEC-17: an event kind with no tkpoly branch is denied by default,
      attributed to tkpoly, counted as denied, published on the audit path
      and never dispatched; malformed > duplicate precedence still holds, so
      tknorm's malformed attribution survives.
   8. An agent request is still allowed and dispatched (decision O1).
   9. SEC-23 Gap 1: an upstream deny, require_approval, escalate or
      require_more_evidence is preserved on an order, an agent request, a
      policy update and an unknown kind: same decision and attribution, no
      tkpoly counter or policy change, never dispatched, still published on
      the audit path and counted in processed.  An upstream allow is still
      decided by tkpoly.
  10. SEC-23 Gap 2: an order with a non-positive notional or an unsupported
      currency is denied even where a policy would allow it.
  11. Per-currency policy: each currency is held to its own limit, created,
      updated and deleted independently; an update in an unsupported
      currency is denied with DENIED_CURRENCY and changes nothing; the CNC
      carries one limit gauge per currency.
  12. Capability envelope: a decided order, agent request and policy update
      each carry the id of their request envelope (a policy update's under
      the version before it); a preserved upstream verdict, a duplicate and
      an unknown kind carry 0, whatever the producer wrote; a policy update
      is authorized on the event-level role, never on the retired body byte.
  13. A buy waits for tkport: its query goes out, the event input is held,
      a reply for another request (or with none waiting) is refused, and its
      own reply decides it with the inputs recorded; this run's allowed buys
      count toward the cap; an account tkport does not hold is denied; the
      run-end reaches tkport.
*/

#define _GNU_SOURCE

#include "../../c_abi/shim/tk_policy_stem.c"
#include "test_spine_drop_fixture.h"
#include "tango/cnc/fd_cnc.h"

/* A dcache placed well into its workspace: chunk0 is far above any
   plausible link depth, which is exactly why the link depth is not a bound
   on a fragment's chunk index. */
#define FAR_CHUNK0 ((ulong)65536)
#define FAR_WMARK  ((ulong)65598)
#define LINK_DEPTH ((ulong)64)

/* Room for a whole event at the watermark chunk: a fragment starts at its
   chunk and runs on for its size, as a real dcache's wmark allows. */
static uint8_t g_far[ FAR_WMARK*64UL + TK_EVENT_SIZE ] __attribute__((aligned(64)));

/* Output 1 is the audit path, output 0 tkport's query link (and tkdisp where
   a test sets disp_out to it: such tests decide sells, which ask tkport
   nothing).  The reply input shares the event input's buffer. */
static void
ctx_init( tkpoly_ctx_t * ctx ) {
    memset( ctx, 0, sizeof(*ctx) );
    spine_links_init( &ctx->in, ctx->out );
    ctx->port_in      = ctx->in;
    ctx->event_in_idx = 0UL;
    ctx->port_in_idx  = 1UL;
    ctx->audit_out    = 1UL;
    ctx->disp_out     = ULONG_MAX;
    ctx->port_out     = 0UL;
}

/* An order tkpoly decides at once: a sell asks tkport nothing. */
static TkEvent
poly_order_event( uint64_t offset ) {
    TkEvent ev = spine_order_event( offset );
    ev.body.order_intent.side = TK_ORDER_SIDE_SELL;
    return ev;
}

static void
far_ctx_init( tkpoly_ctx_t * ctx ) {
    ctx_init( ctx );
    ctx->in.wksp   = g_far;
    ctx->in.chunk0 = FAR_CHUNK0;
    ctx->in.wmark  = FAR_WMARK;
}

typedef struct {
    uint64_t processed, allowed, denied, applied, update_denied;
    int      policy_present[TK_CURRENCY_CNT];
    int      input_exhausted;
    ulong    seq0, seq1;
} snapshot_t;

static snapshot_t
snap( tkpoly_ctx_t const * c, fake_stem_t const * f ) {
    snapshot_t s = { c->processed, c->allowed, c->denied, c->policy_updates_applied, c->policy_updates_denied,
                     {0}, c->input_exhausted, f->seqs[0], f->seqs[1] };
    memcpy( s.policy_present, c->policy_present, sizeof(s.policy_present) );
    return s;
}

static int
unchanged( tkpoly_ctx_t const * c, fake_stem_t const * f, snapshot_t const * s ) {
    return c->processed==s->processed && c->allowed==s->allowed && c->denied==s->denied &&
           c->policy_updates_applied==s->applied && c->policy_updates_denied==s->update_denied &&
           !memcmp( c->policy_present, s->policy_present, sizeof(s->policy_present) ) &&
           c->input_exhausted==s->input_exhausted &&
           f->seqs[0]==s->seq0 && f->seqs[1]==s->seq1;
}

static void
far_place( ulong chunk, uint64_t offset ) {
    TkEvent ev = poly_order_event( offset );
    memcpy( g_far + chunk*SPINE_CHUNK_BYTES, &ev, sizeof(ev) );
}

static void
test_bounds_are_inclusive_and_wksp_relative( void ) {
    tkpoly_ctx_t ctx; far_ctx_init( &ctx );
    ulong const accepted[] = { FAR_CHUNK0, FAR_WMARK, FAR_CHUNK0+2UL };
    for( ulong i=0UL; i<sizeof(accepted)/sizeof(accepted[0]); i++ ) {
        far_place( accepted[i], 7UL+i );
        tkpoly_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, accepted[i], TK_EVENT_SIZE, 0UL );
        CHECK( ctx.stage_valid==1 && ctx.stage_drop==0 && ctx.stage_sz==sizeof(TkEvent),
               "an in-range chunk is staged" );
        CHECK( ctx.staged_message.source_offset==7UL+i, "the staged copy is the fragment's bytes" );
    }
}

static void
test_staging_changes_nothing( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent ev = poly_order_event( 3 );
    spine_place( &ev );
    snapshot_t s = snap( &ctx, &f );
    tkpoly_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    CHECK( ctx.stage_valid==1 && ctx.stage_drop==0, "a well-formed event is staged" );
    CHECK( unchanged( &ctx, &f, &s ), "staging changes no counter, policy state or output" );
}

static void
test_refused_fragments_are_counted_once( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent ev = poly_order_event( 0 );
    spine_place( &ev );
    snapshot_t s = snap( &ctx, &f );

    for( ulong i=0UL; i<SPINE_BAD_CNT; i++ ) {
        tkpoly_during_frag( &ctx, 0UL, 0UL, SPINE_BAD[i].sig, SPINE_BAD[i].chunk, SPINE_BAD[i].sz, 0UL );
        if( ctx.stage_drop!=1 ) fprintf( stderr, "not staged as a drop: %s\n", SPINE_BAD[i].name );
        CHECK( ctx.stage_valid==1 && ctx.stage_drop==1, "a refused fragment is staged as a drop" );
        CHECK( ctx.transport_dropped==i && unchanged( &ctx, &f, &s ), "DURING_FRAG changes nothing" );

        tkpoly_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
        if( ctx.transport_dropped!=i+1UL ) fprintf( stderr, "not counted: %s\n", SPINE_BAD[i].name );
        CHECK( ctx.transport_dropped==i+1UL, "AFTER_FRAG counts the refused fragment once" );
        CHECK( unchanged( &ctx, &f, &s ), "and decides, counts and publishes nothing else" );
    }

    /* The depth-bound regression: a chunk inside 0..depth is still below a
       real dcache's chunk0. */
    tkpoly_ctx_t far; far_ctx_init( &far );
    tkpoly_during_frag( &far, 0UL, 0UL, TK_LINK_SIG_EVENT, LINK_DEPTH-1UL, TK_EVENT_SIZE, 0UL );
    CHECK( far.stage_drop==1, "a depth-range chunk below in_chunk0 is refused" );
    tkpoly_during_frag( &far, 0UL, 0UL, TK_LINK_SIG_EVENT, FAR_CHUNK0-1UL, TK_EVENT_SIZE, 0UL );
    CHECK( far.stage_drop==1, "a chunk just below in_chunk0 is refused" );
    tkpoly_during_frag( &far, 0UL, 0UL, TK_LINK_SIG_EVENT, FAR_WMARK+1UL, TK_EVENT_SIZE, 0UL );
    CHECK( far.stage_drop==1, "a chunk just above in_wmark is refused" );
}

static void
test_abandoned_fragment_is_replaced_by_the_drop( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent ev = poly_order_event( 0 );
    spine_place( &ev );
    snapshot_t s = snap( &ctx, &f );

    tkpoly_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    CHECK( ctx.stage_valid==1 && ctx.stage_drop==0, "precondition: staged, never committed" );

    tkpoly_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE+100UL, 0UL );
    CHECK( ctx.stage_drop==1, "an invalid fragment replaces the stale stage with a drop" );
    tkpoly_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
    CHECK( ctx.transport_dropped==1UL && unchanged( &ctx, &f, &s ),
           "the abandoned event is never decided or published; the drop is counted" );

    tkpoly_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
    CHECK( ctx.transport_dropped==1UL && unchanged( &ctx, &f, &s ),
           "AFTER_FRAG with nothing staged counts and publishes nothing" );
}

static void
test_decisions_are_unchanged_by_drops( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );

    tkpoly_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_CASE_AUDIT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    tkpoly_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );

    TkEvent ev = poly_order_event( 0 );
    ev.decision = (uint8_t)POLICY_ALLOW;
    spine_place( &ev );
    tkpoly_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    tkpoly_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
    CHECK( ctx.processed==1UL && ctx.denied==1UL && f.seqs[1]==1UL,
           "an intact order is decided (denied: no policy) and published on the audit path" );
    TkEvent const * out = (TkEvent const *)( g_buf + f.mcaches[1][0].chunk*SPINE_CHUNK_BYTES );
    CHECK( out->decision==(uint8_t)POLICY_DENY, "with the deny decision" );
    CHECK( ctx.transport_dropped==1UL, "only the refused fragment is a transport drop" );
}

/* Stages and commits one event; returns the copy published on the audit path,
   or NULL when nothing was published there. */
static TkEvent const *
decide( tkpoly_ctx_t * ctx, fake_stem_t * f, TkEvent const * ev ) {
    ulong seq = f->seqs[1];
    spine_place( ev );
    tkpoly_during_frag( ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    tkpoly_after_frag( ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f->stem );
    if( f->seqs[1]!=seq+1UL ) return NULL;
    return (TkEvent const *)( g_buf + f->mcaches[1][ seq ].chunk*SPINE_CHUNK_BYTES );
}

static void
test_unknown_kind_is_denied_by_default( void ) {
    /* Output 0 stands in for tkdisp, so a dispatch would be observable. */
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    ctx.disp_out = 0UL;

    uint8_t const unknown[] = { 0U, (uint8_t)(TK_EVENT_KIND_RUN_END+1), 0xffU };
    for( ulong i=0UL; i<sizeof(unknown); i++ ) {
        TkEvent ev = poly_order_event( i );
        ev.kind     = unknown[i];
        ev.decision = (uint8_t)POLICY_ALLOW;
        uint64_t denied = ctx.denied, allowed = ctx.allowed;
        TkEvent const * out = decide( &ctx, &f, &ev );
        CHECK( out!=NULL, "an unknown kind is still published on the audit path" );
        CHECK( out && out->decision==(uint8_t)POLICY_DENY, "an unknown kind is denied" );
        CHECK( out && !memcmp( out->decided_by, TILE_ID_TKPOLY, sizeof(out->decided_by) ),
               "the deny is attributed to tkpoly" );
        CHECK( out && !(out->flags & TK_EVENT_FLAG_DISPATCHED), "a denied unknown kind is not flagged for dispatch" );
        CHECK( ctx.denied==denied+1UL && ctx.allowed==allowed, "an unknown kind counts as denied" );
    }
    CHECK( f.seqs[0]==0UL, "no unknown kind reaches tkdisp" );

    /* Precedence holds: tknorm's malformed verdict and attribution survive. */
    TkEvent ev = poly_order_event( 10 );
    ev.kind     = 0xffU;
    ev.decision = (uint8_t)POLICY_MALFORMED_DROP;
    memcpy( ev.decided_by, TILE_ID_TKNORM, sizeof(ev.decided_by) );
    uint64_t denied = ctx.denied;
    TkEvent const * out = decide( &ctx, &f, &ev );
    CHECK( out && out->decision==(uint8_t)POLICY_MALFORMED_DROP, "a malformed unknown kind stays malformed" );
    CHECK( out && !memcmp( out->decided_by, TILE_ID_TKNORM, sizeof(out->decided_by) ),
           "with tknorm's attribution" );
    CHECK( ctx.denied==denied, "and is not counted as denied" );

    ev = poly_order_event( 11 );
    ev.kind      = 0xffU;
    ev.duplicate = 1U;
    out = decide( &ctx, &f, &ev );
    CHECK( out && out->decision==(uint8_t)POLICY_DUPLICATE_DROP, "a duplicate unknown kind is a duplicate drop" );
    CHECK( ctx.denied==denied, "and is not counted as denied" );
    CHECK( f.seqs[0]==0UL, "still nothing reaches tkdisp" );
}

static void
test_agent_request_is_still_allowed_and_dispatched( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    ctx.disp_out = 0UL;

    TkEvent ev = poly_order_event( 0 );
    memset( &ev.body, 0, sizeof(ev.body) );
    ev.kind     = TK_EVENT_KIND_AGENT_REQUEST;
    ev.decision = (uint8_t)POLICY_ALLOW;
    TkEvent const * out = decide( &ctx, &f, &ev );
    CHECK( out && out->decision==(uint8_t)POLICY_ALLOW, "an agent request is allowed (decision O1)" );
    CHECK( out && (out->flags & TK_EVENT_FLAG_DISPATCHED), "and flagged for dispatch" );
    CHECK( ctx.allowed==1UL && ctx.denied==0UL, "and counted as allowed" );
    CHECK( f.seqs[0]==1UL, "and published to tkdisp" );
}

/* ─── SEC-23 ─── */

/* An admin policy update for `currency`, as tkings frames it. */
static TkEvent
policy_update_event( uint64_t n, uint8_t op, uint8_t currency, int64_t limit_cents ) {
    TkEvent ev = poly_order_event( 100UL+n );
    memset( &ev.body, 0, sizeof(ev.body) );
    ev.kind     = TK_EVENT_KIND_POLICY_UPDATE;
    ev.decision = (uint8_t)POLICY_ALLOW;
    ev.actor_role = TK_ACTOR_ROLE_POLICY_ADMIN;
    ev.workflow   = TK_WORKFLOW_POLICY_ADMINISTRATION;
    ev.body.policy_update.op                       = op;
    ev.body.policy_update.currency                 = currency;
    ev.body.policy_update.max_order_notional_cents = limit_cents;
    if( op!=TK_POLICY_OP_DELETE ) {
        ev.body.policy_update.max_ticker_bps = 500U;
        ev.body.policy_update.max_sector_bps = 2000U;
    }
    return ev;
}

static TkEvent
sell_in( uint64_t offset, uint8_t currency, int64_t notional_cents ) {
    TkEvent ev = poly_order_event( offset );
    ev.decision = (uint8_t)POLICY_ALLOW;
    ev.body.order_intent.currency       = currency;
    ev.body.order_intent.notional_cents = notional_cents;
    return ev;
}

/* Gives every supported currency a generous policy, so only the check under
   test can deny. */
static void
create_every_policy( tkpoly_ctx_t * ctx, fake_stem_t * f ) {
    for( uint8_t c=1; c<(uint8_t)TK_CURRENCY_CNT; c++ ) {
        TkEvent ev = policy_update_event( c, TK_POLICY_OP_CREATE, c, INT64_MAX );
        TkEvent const * out = decide( ctx, f, &ev );
        CHECK( out && out->body.policy_update.result==TK_POLICY_RESULT_APPLIED, "a policy is created for every currency" );
    }
}

static uint8_t const PRESERVED[] = {
    (uint8_t)POLICY_DENY, (uint8_t)POLICY_REQUIRE_APPROVAL,
    (uint8_t)POLICY_ESCALATE, (uint8_t)POLICY_REQUIRE_MORE_EVIDENCE
};

static void
test_upstream_restrictive_verdict_is_preserved( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    ctx.disp_out = 0UL;   /* a dispatch would be observable */
    create_every_policy( &ctx, &f );

    for( ulong v=0UL; v<sizeof(PRESERVED); v++ ) {
        /* An in-limit order, an agent request and an unknown kind: each
           would be allowed (or denied by tkpoly) without the upstream verdict. */
        TkEvent evs[4];
        evs[0] = sell_in( 10UL*v, TK_CURRENCY_USD, 1 );
        evs[1] = poly_order_event( 10UL*v+1UL );
        memset( &evs[1].body, 0, sizeof(evs[1].body) );
        evs[1].kind = TK_EVENT_KIND_AGENT_REQUEST;
        evs[2] = poly_order_event( 10UL*v+2UL );
        evs[2].kind = 0xffU;
        /* A duplicate keeps the upstream verdict too. */
        evs[3] = sell_in( 10UL*v+3UL, TK_CURRENCY_USD, 1 );
        evs[3].duplicate = 1U;
        for( ulong k=0UL; k<4UL; k++ ) {
            evs[k].decision = PRESERVED[v];
            memcpy( evs[k].decided_by, TILE_ID_TKNORM, sizeof(evs[k].decided_by) );
            uint64_t allowed = ctx.allowed, denied = ctx.denied, processed = ctx.processed;
            ulong disp = f.seqs[0];
            TkEvent const * out = decide( &ctx, &f, &evs[k] );
            CHECK( out!=NULL, "a preserved verdict is published on the audit path" );
            CHECK( out && out->decision==PRESERVED[v], "the upstream verdict is preserved" );
            CHECK( out && !memcmp( out->decided_by, TILE_ID_TKNORM, sizeof(out->decided_by) ),
                   "with the upstream attribution" );
            CHECK( out && !(out->flags & TK_EVENT_FLAG_DISPATCHED), "and not flagged for dispatch" );
            CHECK( f.seqs[0]==disp, "and never published to tkdisp" );
            CHECK( ctx.allowed==allowed && ctx.denied==denied, "and counted neither allowed nor denied" );
            CHECK( ctx.processed==processed+1UL, "but counted toward the event gate" );
        }
    }
}

static void
test_preserved_policy_update_changes_nothing( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    for( ulong v=0UL; v<sizeof(PRESERVED); v++ ) {
        TkEvent ev = policy_update_event( v, TK_POLICY_OP_CREATE, TK_CURRENCY_USD, 1000 );
        ev.decision = PRESERVED[v];
        memcpy( ev.decided_by, TILE_ID_TKNORM, sizeof(ev.decided_by) );
        TkEvent const * out = decide( &ctx, &f, &ev );
        CHECK( out && out->decision==PRESERVED[v], "a preserved policy update keeps the upstream verdict" );
        CHECK( out && out->body.policy_update.result==TK_POLICY_RESULT_NONE, "and carries no tkpoly result" );
        CHECK( out && out->body.policy_update.applied_version==0U, "nor an applied version" );
    }
    CHECK( !ctx.policy_present[TK_CURRENCY_USD] && ctx.policy_notional_cents[TK_CURRENCY_USD]==0,
           "no preserved update creates a policy" );
    CHECK( ctx.policy_version==0U && ctx.policy_updates_applied==0UL && ctx.policy_updates_denied==0UL,
           "nor moves the version or the update counters" );
    CHECK( ctx.processed==(ulong)sizeof(PRESERVED), "every one counts toward the event gate" );
}

static void
test_upstream_allow_is_still_decided( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent ev = policy_update_event( 0, TK_POLICY_OP_CREATE, TK_CURRENCY_USD, 1000 );
    decide( &ctx, &f, &ev );
    TkEvent over = sell_in( 1, TK_CURRENCY_USD, 1001 );
    memcpy( over.decided_by, TILE_ID_TKNORM, sizeof(over.decided_by) );
    TkEvent const * out = decide( &ctx, &f, &over );
    CHECK( out && out->decision==(uint8_t)POLICY_DENY, "an upstream allow does not stop tkpoly denying" );
    CHECK( out && !memcmp( out->decided_by, TILE_ID_TKPOLY, sizeof(out->decided_by) ), "and tkpoly owns the deny" );
}

static void
test_non_positive_amount_is_denied( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    ctx.disp_out = 0UL;
    create_every_policy( &ctx, &f );
    int64_t const amounts[] = { 0, -1, -100000, INT64_MIN };
    for( ulong i=0UL; i<sizeof(amounts)/sizeof(amounts[0]); i++ ) {
        for( uint8_t c=1; c<(uint8_t)TK_CURRENCY_CNT; c++ ) {
            TkEvent ev = sell_in( 10UL*i+c, c, amounts[i] );
            uint64_t denied = ctx.denied;
            TkEvent const * out = decide( &ctx, &f, &ev );
            CHECK( out && out->decision==(uint8_t)POLICY_DENY, "a non-positive amount is denied under any limit" );
            CHECK( out && !memcmp( out->decided_by, TILE_ID_TKPOLY, sizeof(out->decided_by) ), "by tkpoly" );
            CHECK( ctx.denied==denied+1UL, "and counted as denied" );
        }
    }
    CHECK( ctx.allowed==0UL && f.seqs[0]==0UL, "nothing is allowed or dispatched" );
}

static void
test_unsupported_currency_is_denied( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    ctx.disp_out = 0UL;
    create_every_policy( &ctx, &f );
    uint8_t const bad[] = { (uint8_t)TK_CURRENCY_NONE, (uint8_t)TK_CURRENCY_CNT, (uint8_t)(TK_CURRENCY_CNT+1), 0xffU };
    for( ulong i=0UL; i<sizeof(bad); i++ ) {
        TkEvent ev = sell_in( i, bad[i], 1 );
        TkEvent const * out = decide( &ctx, &f, &ev );
        CHECK( out && out->decision==(uint8_t)POLICY_DENY, "an unsupported currency is denied" );
    }
    CHECK( ctx.denied==(ulong)sizeof(bad) && ctx.allowed==0UL && f.seqs[0]==0UL,
           "each counted as denied, none dispatched" );
}

static uint8_t g_cnc_mem[ FD_CNC_FOOTPRINT( TK_CNC_APP_SZ ) ] __attribute__((aligned(FD_CNC_ALIGN)));

static void
test_policy_is_per_currency( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    ctx.cnc = fd_cnc_join( fd_cnc_new( g_cnc_mem, (ulong)TK_CNC_APP_SZ, 0UL, 0L ) );
    CHECK( ctx.cnc!=NULL, "a CNC with the tile app size" );

    TkEvent ev = policy_update_event( 0, TK_POLICY_OP_CREATE, TK_CURRENCY_USD, 1000 );
    decide( &ctx, &f, &ev );
    ev = policy_update_event( 1, TK_POLICY_OP_CREATE, TK_CURRENCY_EUR, 5000 );
    decide( &ctx, &f, &ev );

    ev = sell_in( 0, TK_CURRENCY_EUR, 3000 );
    TkEvent const * out = decide( &ctx, &f, &ev );
    CHECK( out && out->decision==(uint8_t)POLICY_ALLOW, "EUR is held to the EUR limit" );
    ev = sell_in( 1, TK_CURRENCY_USD, 3000 );
    out = decide( &ctx, &f, &ev );
    CHECK( out && out->decision==(uint8_t)POLICY_DENY, "USD is held to the USD limit" );
    for( uint8_t c=1; c<(uint8_t)TK_CURRENCY_CNT; c++ ) {
        if( c==TK_CURRENCY_USD || c==TK_CURRENCY_EUR ) continue;
        ev = sell_in( 10UL+c, c, 1 );
        out = decide( &ctx, &f, &ev );
        CHECK( out && out->decision==(uint8_t)POLICY_DENY, "a currency with no policy is denied" );
    }

    /* A second create for USD is denied: USD has one. */
    ev = policy_update_event( 2, TK_POLICY_OP_CREATE, TK_CURRENCY_USD, 2000 );
    out = decide( &ctx, &f, &ev );
    CHECK( out && out->body.policy_update.result==TK_POLICY_RESULT_DENIED_EXISTS, "USD already has a policy" );

    /* Deleting USD leaves EUR. */
    ev = policy_update_event( 3, TK_POLICY_OP_DELETE, TK_CURRENCY_USD, 0 );
    out = decide( &ctx, &f, &ev );
    CHECK( out && out->body.policy_update.result==TK_POLICY_RESULT_APPLIED, "USD is deleted" );
    CHECK( !ctx.policy_present[TK_CURRENCY_USD] && ctx.policy_present[TK_CURRENCY_EUR] &&
           ctx.policy_notional_cents[TK_CURRENCY_EUR]==5000, "and EUR keeps its policy" );

    /* An update in an unsupported currency is denied and changes nothing. */
    uint32_t version = ctx.policy_version;
    uint8_t const bad[] = { (uint8_t)TK_CURRENCY_NONE, (uint8_t)TK_CURRENCY_CNT, 0xffU };
    for( ulong i=0UL; i<sizeof(bad); i++ ) {
        uint64_t update_denied = ctx.policy_updates_denied;
        ev = policy_update_event( 10UL+i, TK_POLICY_OP_CREATE, bad[i], 7000 );
        out = decide( &ctx, &f, &ev );
        CHECK( out && out->decision==(uint8_t)POLICY_DENY, "an unsupported-currency update is denied" );
        CHECK( out && out->body.policy_update.result==TK_POLICY_RESULT_DENIED_CURRENCY, "with DENIED_CURRENCY" );
        CHECK( ctx.policy_updates_denied==update_denied+1UL, "and counted as a denied update" );
    }
    CHECK( ctx.policy_version==version, "no unsupported-currency update moves the version" );
    for( uint8_t c=1; c<(uint8_t)TK_CURRENCY_CNT; c++ )
        CHECK( ctx.policy_present[c]==(c==TK_CURRENCY_EUR), "only EUR still holds a policy" );

    /* CNC: the version, then one limit gauge per currency. */
    ulong const * app = (ulong const *)fd_cnc_app_laddr( (fd_cnc_t *)ctx.cnc );
    CHECK( app[ TK_CNC_TKPOLY_POLICY_VERSION ]==(ulong)ctx.policy_version, "the version gauge" );
    CHECK( app[ TK_CNC_TKPOLY_UPDATES_APPLIED ]==3UL, "three updates applied" );
    CHECK( app[ TK_CNC_TKPOLY_UPDATES_DENIED ]==ctx.policy_updates_denied, "the denied-update counter" );
    for( uint8_t c=1; c<(uint8_t)TK_CURRENCY_CNT; c++ ) {
        ulong want = c==TK_CURRENCY_EUR ? 5000UL : 0UL;
        CHECK( app[ TK_CNC_TKPOLY_LIMIT0 + c - 1 ]==want, "each currency's limit gauge" );
    }
    CHECK( app[ TK_CNC_TKPOLY_ALLOWED ]==ctx.allowed && app[ TK_CNC_TKPOLY_DENIED ]==ctx.denied,
           "the decision counters" );
    fd_cnc_delete( fd_cnc_leave( ctx.cnc ) );
}

/* ─── Capability envelope ─── */

static void
test_decisions_carry_their_envelope_id( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    ctx.environment = (uint8_t)TK_ENVIRONMENT_DEVELOPMENT;

    /* A policy update, under the version before it (0), whatever the
       producer wrote in the field. */
    TkEvent create = policy_update_event( 0, TK_POLICY_OP_CREATE, TK_CURRENCY_USD, 5000 );
    create.capability_envelope_id = 0xbadUL;
    uint64_t want = tkpoly_envelope_id( &create, (uint8_t)TK_ENVIRONMENT_DEVELOPMENT, 0U );
    TkEvent const * out = decide( &ctx, &f, &create );
    CHECK( want!=0UL, "a policy update has an envelope" );
    CHECK( out && out->capability_envelope_id==want, "a policy update carries its envelope id" );
    CHECK( ctx.policy_version==1U, "and is applied" );

    /* An order, under the version it is decided under (1). */
    TkEvent pay = sell_in( 1, TK_CURRENCY_USD, 100 );
    pay.actor_id   = 9UL;
    pay.actor_role = TK_ACTOR_ROLE_TRADING_OPS_REVIEWER;
    pay.workflow   = TK_WORKFLOW_TRADING_CONTROL;
    want = tkpoly_envelope_id( &pay, (uint8_t)TK_ENVIRONMENT_DEVELOPMENT, 1U );
    out = decide( &ctx, &f, &pay );
    CHECK( out && out->decision==(uint8_t)POLICY_ALLOW, "an order is decided" );
    CHECK( out && out->capability_envelope_id==want, "and carries its envelope id" );
    CHECK( want!=tkpoly_envelope_id( &pay, (uint8_t)TK_ENVIRONMENT_DEVELOPMENT, 0U ),
           "the policy version is part of the envelope" );
    CHECK( want!=tkpoly_envelope_id( &pay, (uint8_t)TK_ENVIRONMENT_PRODUCTION, 1U ),
           "and so is the environment" );

    /* A denied order still reached a capability decision. */
    TkEvent over = sell_in( 2, TK_CURRENCY_USD, 5001 );
    out = decide( &ctx, &f, &over );
    CHECK( out && out->decision==(uint8_t)POLICY_DENY &&
           out->capability_envelope_id==tkpoly_envelope_id( &over, (uint8_t)TK_ENVIRONMENT_DEVELOPMENT, 1U ),
           "a denial carries the envelope it denied" );

    /* An agent request: its scope, the event's case and tkdisp's run. */
    TkEvent agent = poly_order_event( 3 );
    memset( &agent.body, 0, sizeof(agent.body) );
    agent.kind    = TK_EVENT_KIND_AGENT_REQUEST;
    agent.case_id = 44UL;
    memcpy( agent.body.agent_request.scope.capability, "trading_order.propose", sizeof("trading_order.propose") );
    want = tkpoly_envelope_id( &agent, (uint8_t)TK_ENVIRONMENT_DEVELOPMENT, 1U );
    out = decide( &ctx, &f, &agent );
    CHECK( out && out->capability_envelope_id==want, "an agent request carries its envelope id" );
    CHECK( want==tk_model_scope_envelope_id( &agent.body.agent_request.scope, 44UL, 4UL,
                                             (uint8_t)TK_ENVIRONMENT_DEVELOPMENT ),
           "the id tkmodl and tkagnt compute from the scope tkdisp stamps" );

    /* A duplicate reached no decision. */
    TkEvent dup = sell_in( 4, TK_CURRENCY_USD, 100 );
    dup.duplicate = 1U;
    dup.capability_envelope_id = 0xbadUL;
    out = decide( &ctx, &f, &dup );
    CHECK( out && out->decision==(uint8_t)POLICY_DUPLICATE_DROP && out->capability_envelope_id==0UL,
           "a duplicate carries no envelope id" );

    /* Nor did an unknown kind. */
    TkEvent unknown = poly_order_event( 5 );
    unknown.kind = 0xffU;
    out = decide( &ctx, &f, &unknown );
    CHECK( out && out->capability_envelope_id==0UL, "an unknown kind carries no envelope id" );
}

static void
test_preserved_verdict_carries_no_envelope( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    create_every_policy( &ctx, &f );
    for( ulong v=0UL; v<sizeof(PRESERVED); v++ ) {
        TkEvent ev = sell_in( 20UL+v, TK_CURRENCY_USD, 1 );
        ev.decision = PRESERVED[v];
        memcpy( ev.decided_by, TILE_ID_TKNORM, sizeof(ev.decided_by) );
        TkEvent const * out = decide( &ctx, &f, &ev );
        CHECK( out && out->capability_envelope_id==0UL, "a preserved upstream verdict carries no envelope id" );
    }
}

static void
test_policy_update_is_authorized_on_the_event_role( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    /* A non-admin event whose retired body byte still says admin: denied. */
    TkEvent forged = policy_update_event( 0, TK_POLICY_OP_CREATE, TK_CURRENCY_USD, 1000 );
    forged.actor_role = TK_ACTOR_ROLE_TRADING_OPS_REVIEWER;
    forged.body.policy_update._pad0 = (uint8_t)TK_ACTOR_ROLE_POLICY_ADMIN;
    TkEvent const * out = decide( &ctx, &f, &forged );
    CHECK( out && out->decision==(uint8_t)POLICY_DENY &&
           out->body.policy_update.result==TK_POLICY_RESULT_DENIED_ROLE,
           "the body byte does not authorize a policy update" );
    /* An admin event whose body byte says something else: applied. */
    TkEvent admin = policy_update_event( 1, TK_POLICY_OP_CREATE, TK_CURRENCY_USD, 1000 );
    admin.body.policy_update._pad0 = (uint8_t)TK_ACTOR_ROLE_TRADING_OPS_REVIEWER;
    out = decide( &ctx, &f, &admin );
    CHECK( out && out->body.policy_update.result==TK_POLICY_RESULT_APPLIED,
           "the event-level role alone decides" );
}

/* ─── Buys: the tkport exposure query and its reply ─── */

/* Stages tkport's reply `r` on the reply input and commits it. */
static void
reply( tkpoly_ctx_t * ctx, fake_stem_t * f, TkPortExposureMsg const * r ) {
    memcpy( g_buf + SPINE_IN_CHUNK0*SPINE_CHUNK_BYTES, r, sizeof(*r) );
    tkpoly_during_frag( ctx, 1UL, 0UL, TK_LINK_SIG_PORT_EXPOSURE, SPINE_IN_CHUNK0, sizeof(*r), 0UL );
    tkpoly_after_frag( ctx, 1UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f->stem );
}

static TkPortExposureMsg
held( uint64_t request_id, int64_t value, int64_t ticker, int64_t sector ) {
    TkPortExposureMsg r;
    memset( &r, 0, sizeof(r) );
    r.request_id           = request_id;
    r.present              = 1U;
    r.account_value_cents  = value;
    r.ticker_holding_cents = ticker;
    r.sector_holding_cents = sector;
    return r;
}

/* A buy in USD at `offset` (its global ordinal) of `notional`. */
static TkEvent
buy_in( uint64_t offset, int64_t notional ) {
    TkEvent ev = spine_order_event( offset );
    ev.decision = (uint8_t)POLICY_ALLOW;
    ev.body.order_intent.notional_cents = notional;
    return ev;
}

static void
test_a_buy_waits_for_its_exposure( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent create = policy_update_event( 0, TK_POLICY_OP_CREATE, TK_CURRENCY_USD, 1000000 );
    decide( &ctx, &f, &create );

    /* The buy is queried, not decided: nothing on the audit path yet. */
    ulong audit_seq = f.seqs[1];
    TkEvent ev = buy_in( 7, 250000 );
    CHECK( decide( &ctx, &f, &ev )==NULL, "a buy is not decided before its exposure arrives" );
    CHECK( ctx.awaiting && f.seqs[0]==1UL && ctx.port_queries==1UL, "its query goes to tkport" );
    TkPortQueryMsg const * q = (TkPortQueryMsg const *)( g_buf + f.mcaches[0][0].chunk*SPINE_CHUNK_BYTES );
    CHECK( f.mcaches[0][0].sig==TK_LINK_SIG_PORT_QUERY, "under the query signature" );
    CHECK( q->request_id==7UL && q->account_id==77U && q->currency==TK_CURRENCY_USD &&
           q->sector==TK_GICS_SECTOR_INFORMATION_TECHNOLOGY && !memcmp( q->ticker, "NVDA", 4UL ),
           "naming the order's account, currency, sector and ticker" );

    /* The next event stays upstream while the buy waits. */
    CHECK( tkpoly_before_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT )==-1, "the event input is held" );
    CHECK( tkpoly_before_frag( &ctx, 1UL, 0UL, TK_LINK_SIG_PORT_EXPOSURE )==0, "the reply input is not" );

    /* A reply for another request is refused; the buy keeps waiting. */
    TkPortExposureMsg other = held( 8, 5000000, 0, 0 );
    reply( &ctx, &f, &other );
    CHECK( ctx.awaiting && ctx.port_refused==1UL && f.seqs[1]==audit_seq, "a reply for another request is refused" );

    /* Its own reply decides it: exactly at 5% of 5_000_000. */
    TkPortExposureMsg mine = held( 7, 5000000, 0, 0 );
    reply( &ctx, &f, &mine );
    CHECK( !ctx.awaiting && f.seqs[1]==audit_seq+1UL, "its reply decides and publishes it" );
    TkEvent const * out = (TkEvent const *)( g_buf + f.mcaches[1][ audit_seq ].chunk*SPINE_CHUNK_BYTES );
    CHECK( out->decision==(uint8_t)POLICY_ALLOW && out->body.order_intent.failed_scope==TK_ORDER_SCOPE_NONE,
           "a buy at exactly its cap is allowed" );
    CHECK( out->body.order_intent.account_value_cents==5000000L &&
           out->body.order_intent.ticker_exposure_cents==250000L &&
           out->body.order_intent.sector_exposure_cents==250000L, "with the inputs it was decided on" );
    CHECK( tkpoly_before_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT )==0, "and the event input is free again" );

    /* A second buy of the same ticker adds to this run's earlier buy. */
    TkEvent again = buy_in( 9, 1 );
    decide( &ctx, &f, &again );
    TkPortExposureMsg r2 = held( 9, 5000000, 0, 0 );
    reply( &ctx, &f, &r2 );
    out = (TkEvent const *)( g_buf + f.mcaches[1][ audit_seq+1UL ].chunk*SPINE_CHUNK_BYTES );
    CHECK( out->decision==(uint8_t)POLICY_DENY &&
           out->body.order_intent.failed_scope==TK_ORDER_SCOPE_TICKER_CONCENTRATION &&
           out->body.order_intent.ticker_exposure_cents==250001L,
           "this run's allowed buys count toward the cap" );

    /* A reply with nothing waiting is refused. */
    reply( &ctx, &f, &r2 );
    CHECK( ctx.port_refused==2UL, "a reply with no waiting buy is refused" );
}

static void
test_a_buy_tkport_does_not_hold_is_denied( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent create = policy_update_event( 0, TK_POLICY_OP_CREATE, TK_CURRENCY_USD, 1000000 );
    decide( &ctx, &f, &create );
    ulong audit_seq = f.seqs[1];
    TkEvent ev = buy_in( 3, 1 );
    decide( &ctx, &f, &ev );
    TkPortExposureMsg none;
    memset( &none, 0, sizeof(none) );
    none.request_id = 3UL;
    reply( &ctx, &f, &none );
    TkEvent const * out = (TkEvent const *)( g_buf + f.mcaches[1][ audit_seq ].chunk*SPINE_CHUNK_BYTES );
    CHECK( out->decision==(uint8_t)POLICY_DENY &&
           out->body.order_intent.failed_scope==TK_ORDER_SCOPE_PORTFOLIO_EXPOSURE,
           "a buy for an account tkport does not hold is denied" );
}

static void
test_run_end_reaches_tkport( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent end;
    memset( &end, 0, sizeof(end) );
    end.version = TK_EVENT_WIRE_VERSION;
    end.kind    = TK_EVENT_KIND_RUN_END;
    decide( &ctx, &f, &end );
    CHECK( ctx.input_exhausted, "the run-end stops tkpoly" );
    CHECK( f.seqs[0]==1UL && f.mcaches[0][0].sig==TK_LINK_SIG_RUN_END, "and is forwarded to tkport" );
}

int
main( void ) {
    test_a_buy_waits_for_its_exposure();
    test_a_buy_tkport_does_not_hold_is_denied();
    test_run_end_reaches_tkport();
    test_bounds_are_inclusive_and_wksp_relative();
    test_staging_changes_nothing();
    test_refused_fragments_are_counted_once();
    test_abandoned_fragment_is_replaced_by_the_drop();
    test_decisions_are_unchanged_by_drops();
    test_unknown_kind_is_denied_by_default();
    test_agent_request_is_still_allowed_and_dispatched();
    test_upstream_restrictive_verdict_is_preserved();
    test_preserved_policy_update_changes_nothing();
    test_upstream_allow_is_still_decided();
    test_non_positive_amount_is_denied();
    test_unsupported_currency_is_denied();
    test_policy_is_per_currency();
    test_decisions_carry_their_envelope_id();
    test_preserved_verdict_carries_no_envelope();
    test_policy_update_is_authorized_on_the_event_role();
    if( g_failed ) { fprintf( stderr, "tkpoly DURING_FRAG tests FAILED\n" ); return 1; }
    printf( "all tkpoly DURING_FRAG tests passed\n" );
    return 0;
}
