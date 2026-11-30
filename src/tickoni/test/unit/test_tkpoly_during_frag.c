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
   6. After drops, an intact payment is still decided (denied: no policy) and
      published on the audit path.
   7. SEC-17: an event kind with no tkpoly branch is denied by default,
      attributed to tkpoly, counted as denied, published on the audit path
      and never dispatched; malformed > duplicate precedence still holds, so
      tknorm's malformed attribution survives.
   8. An agent request is still allowed and dispatched (decision O1).
*/

#define _GNU_SOURCE

#include "../../c_abi/shim/tk_policy_stem.c"
#include "test_spine_drop_fixture.h"

/* A dcache placed well into its workspace: chunk0 is far above any
   plausible link depth, which is exactly why the link depth is not a bound
   on a fragment's chunk index. */
#define FAR_CHUNK0 ((ulong)65536)
#define FAR_WMARK  ((ulong)65598)
#define LINK_DEPTH ((ulong)64)

/* Room for a whole event at the watermark chunk: a fragment starts at its
   chunk and runs on for its size, as a real dcache's wmark allows. */
static uint8_t g_far[ FAR_WMARK*64UL + TK_EVENT_SIZE ] __attribute__((aligned(64)));

static void
ctx_init( tkpoly_ctx_t * ctx ) {
    memset( ctx, 0, sizeof(*ctx) );
    spine_links_init( &ctx->in, ctx->out );
    ctx->audit_out = 1UL;
    ctx->disp_out  = ULONG_MAX;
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
    int      policy_present, input_exhausted;
    ulong    seq0, seq1;
} snapshot_t;

static snapshot_t
snap( tkpoly_ctx_t const * c, fake_stem_t const * f ) {
    snapshot_t s = { c->processed, c->allowed, c->denied, c->policy_updates_applied, c->policy_updates_denied,
                     c->policy_present, c->input_exhausted, f->seqs[0], f->seqs[1] };
    return s;
}

static int
unchanged( tkpoly_ctx_t const * c, fake_stem_t const * f, snapshot_t const * s ) {
    return c->processed==s->processed && c->allowed==s->allowed && c->denied==s->denied &&
           c->policy_updates_applied==s->applied && c->policy_updates_denied==s->update_denied &&
           c->policy_present==s->policy_present && c->input_exhausted==s->input_exhausted &&
           f->seqs[0]==s->seq0 && f->seqs[1]==s->seq1;
}

static void
far_place( ulong chunk, uint64_t offset ) {
    TkEvent ev = spine_payment_event( offset );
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
    TkEvent ev = spine_payment_event( 3 );
    spine_place( &ev );
    snapshot_t s = snap( &ctx, &f );
    tkpoly_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    CHECK( ctx.stage_valid==1 && ctx.stage_drop==0, "a well-formed event is staged" );
    CHECK( unchanged( &ctx, &f, &s ), "staging changes no counter, policy state or output" );
}

static void
test_refused_fragments_are_counted_once( void ) {
    tkpoly_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent ev = spine_payment_event( 0 );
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
    TkEvent ev = spine_payment_event( 0 );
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

    TkEvent ev = spine_payment_event( 0 );
    ev.decision = (uint8_t)POLICY_ALLOW;
    spine_place( &ev );
    tkpoly_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    tkpoly_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
    CHECK( ctx.processed==1UL && ctx.denied==1UL && f.seqs[1]==1UL,
           "an intact payment is decided (denied: no policy) and published on the audit path" );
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
        TkEvent ev = spine_payment_event( i );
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
    TkEvent ev = spine_payment_event( 10 );
    ev.kind     = 0xffU;
    ev.decision = (uint8_t)POLICY_MALFORMED_DROP;
    memcpy( ev.decided_by, TILE_ID_TKNORM, sizeof(ev.decided_by) );
    uint64_t denied = ctx.denied;
    TkEvent const * out = decide( &ctx, &f, &ev );
    CHECK( out && out->decision==(uint8_t)POLICY_MALFORMED_DROP, "a malformed unknown kind stays malformed" );
    CHECK( out && !memcmp( out->decided_by, TILE_ID_TKNORM, sizeof(out->decided_by) ),
           "with tknorm's attribution" );
    CHECK( ctx.denied==denied, "and is not counted as denied" );

    ev = spine_payment_event( 11 );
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

    TkEvent ev = spine_payment_event( 0 );
    memset( &ev.body, 0, sizeof(ev.body) );
    ev.kind     = TK_EVENT_KIND_AGENT_REQUEST;
    ev.decision = (uint8_t)POLICY_ALLOW;
    TkEvent const * out = decide( &ctx, &f, &ev );
    CHECK( out && out->decision==(uint8_t)POLICY_ALLOW, "an agent request is allowed (decision O1)" );
    CHECK( out && (out->flags & TK_EVENT_FLAG_DISPATCHED), "and flagged for dispatch" );
    CHECK( ctx.allowed==1UL && ctx.denied==0UL, "and counted as allowed" );
    CHECK( f.seqs[0]==1UL, "and published to tkdisp" );
}

int
main( void ) {
    test_bounds_are_inclusive_and_wksp_relative();
    test_staging_changes_nothing();
    test_refused_fragments_are_counted_once();
    test_abandoned_fragment_is_replaced_by_the_drop();
    test_decisions_are_unchanged_by_drops();
    test_unknown_kind_is_denied_by_default();
    test_agent_request_is_still_allowed_and_dispatched();
    if( g_failed ) { fprintf( stderr, "tkpoly DURING_FRAG tests FAILED\n" ); return 1; }
    printf( "all tkpoly DURING_FRAG tests passed\n" );
    return 0;
}
