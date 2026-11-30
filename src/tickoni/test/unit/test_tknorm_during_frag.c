/* test_tknorm_during_frag.c — DURING_FRAG drop verdicts for tknorm (SEC-21).

   Compiles the real tile source into the test and drives the real static
   tknorm_during_frag / tknorm_after_frag over the shared spine fixture.

   Proves:
   1. A wrong sig, a wrong or empty size and a chunk outside the input's range
      are each staged as a drop with no counter, progress or publish in
      DURING_FRAG; AFTER_FRAG counts each exactly once in transport_dropped
      and publishes nothing.  None of them is counted as `invalid` or
      `normalized`: there is no event to normalize or audit.
   2. The abandoned-fragment case: an invalid fragment after a valid,
      never-committed one replaces it with a drop, so the valid one is never
      published.
   3. AFTER_FRAG with nothing staged counts and publishes nothing.
   4. After drops, an intact event is still normalized and published on the
      normal path, and a malformed event still goes to the audit path counted
      as `invalid`: transport drops do not disturb the content verdicts.
*/

#define _GNU_SOURCE

#include "../../c_abi/shim/tk_normalize_stem.c"
#include "test_spine_drop_fixture.h"

static TkEvent g_out_msg __attribute__((aligned(16)));

static void
ctx_init( tknorm_ctx_t * ctx ) {
    memset( ctx, 0, sizeof(*ctx) );
    memset( &g_out_msg, 0, sizeof(g_out_msg) );
    spine_links_init( &ctx->in, ctx->out );
    ctx->output_msg = &g_out_msg;
    ctx->normal_out = 0UL;
    ctx->audit_out  = 1UL;
}

static void
test_refused_fragments_are_counted_once( void ) {
    tknorm_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent ev = spine_payment_event( 0 );
    spine_place( &ev );

    for( ulong i=0UL; i<SPINE_BAD_CNT; i++ ) {
        tknorm_during_frag( &ctx, 0UL, 0UL, SPINE_BAD[i].sig, SPINE_BAD[i].chunk, SPINE_BAD[i].sz, 0UL );
        if( ctx.stage_drop!=1 ) fprintf( stderr, "not staged as a drop: %s\n", SPINE_BAD[i].name );
        CHECK( ctx.stage_valid==1 && ctx.stage_drop==1, "a refused fragment is staged as a drop" );
        CHECK( ctx.transport_dropped==i, "DURING_FRAG counts nothing" );

        tknorm_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
        if( ctx.transport_dropped!=i+1UL ) fprintf( stderr, "not counted: %s\n", SPINE_BAD[i].name );
        CHECK( ctx.transport_dropped==i+1UL, "AFTER_FRAG counts the refused fragment once" );
        CHECK( ctx.stage_valid==0, "the drop is consumed" );
    }
    CHECK( ctx.normalized==0UL && ctx.invalid==0UL, "a refused fragment is neither normalized nor invalid" );
    CHECK( f.seqs[0]==0UL && f.seqs[1]==0UL, "a refused fragment is published nowhere" );
    CHECK( ctx.input_exhausted==0, "a refused fragment is not a run-end" );
}

static void
test_abandoned_fragment_is_replaced_by_the_drop( void ) {
    tknorm_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent ev = spine_payment_event( 0 );
    spine_place( &ev );

    tknorm_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    CHECK( ctx.stage_valid==1 && ctx.stage_drop==0, "precondition: staged, never committed" );

    tknorm_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_WMARK+1UL, TK_EVENT_SIZE, 0UL );
    CHECK( ctx.stage_drop==1, "an invalid fragment replaces the stale stage with a drop" );
    tknorm_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
    CHECK( ctx.transport_dropped==1UL && ctx.normalized==0UL && f.seqs[0]==0UL && f.seqs[1]==0UL,
           "the abandoned event is never published; the drop is counted" );

    tknorm_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
    CHECK( ctx.transport_dropped==1UL && f.seqs[0]==0UL && f.seqs[1]==0UL,
           "AFTER_FRAG with nothing staged counts and publishes nothing" );
}

static void
test_content_verdicts_are_unchanged_by_drops( void ) {
    tknorm_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );

    tknorm_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_CASE_AUDIT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    tknorm_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );

    TkEvent ev = spine_payment_event( 0 );
    spine_place( &ev );
    tknorm_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    tknorm_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
    CHECK( ctx.normalized==1UL && ctx.invalid==0UL && f.seqs[0]==1UL && f.seqs[1]==0UL,
           "an intact event is normalized and published on the normal path" );

    TkEvent bad = spine_payment_event( 1 );
    bad.body.payment.amount_cents = 0;
    spine_place( &bad );
    tknorm_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    tknorm_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
    CHECK( ctx.invalid==1UL && f.seqs[1]==1UL, "a malformed event is still routed to the audit path as invalid" );
    TkEvent const * audited = (TkEvent const *)( g_buf + f.mcaches[1][0].chunk*SPINE_CHUNK_BYTES );
    CHECK( audited->decision==(uint8_t)POLICY_MALFORMED_DROP, "with the malformed-drop decision" );
    CHECK( ctx.transport_dropped==1UL, "only the refused fragment is a transport drop" );
}

int
main( void ) {
    test_refused_fragments_are_counted_once();
    test_abandoned_fragment_is_replaced_by_the_drop();
    test_content_verdicts_are_unchanged_by_drops();
    if( g_failed ) { fprintf( stderr, "tknorm DURING_FRAG tests FAILED\n" ); return 1; }
    printf( "all tknorm DURING_FRAG tests passed\n" );
    return 0;
}
