/* test_tkdedu_during_frag.c — DURING_FRAG drop verdicts for tkdedu (SEC-21).

   Compiles the real tile source into the test and drives the real static
   tkdedu_during_frag / tkdedu_after_frag over the shared spine fixture.

   Proves:
   1. A wrong sig, a wrong or empty size and a chunk outside the input's range
      are each staged as a drop with no counter, table or publish in
      DURING_FRAG; AFTER_FRAG counts each exactly once in transport_dropped,
      publishes nothing, leaves the dedupe table untouched and does not
      advance `processed` or `duplicates`.
   2. The abandoned-fragment case: an invalid fragment after a valid,
      never-committed one replaces it with a drop, so the valid one is
      neither remembered nor published.
   3. AFTER_FRAG with nothing staged counts and publishes nothing.
   4. After drops, an intact event is still remembered and published on the
      normal path, and its repeat is still a duplicate on the audit path.
*/

#define _GNU_SOURCE

#include "../../c_abi/shim/tk_dedu_stem.c"
#include "test_spine_drop_fixture.h"

#define SEEN_CAP 8UL

static TkEvent  g_out_msg __attribute__((aligned(16)));
static uint64_t g_seen_keys  [ SEEN_CAP ];
static uint64_t g_seen_hashes[ SEEN_CAP ];

static void
ctx_init( tkdedu_ctx_t * ctx ) {
    memset( ctx, 0, sizeof(*ctx) );
    memset( &g_out_msg, 0, sizeof(g_out_msg) );
    spine_links_init( &ctx->in, ctx->out );
    ctx->output_msg  = &g_out_msg;
    ctx->normal_out  = 0UL;
    ctx->audit_out   = 1UL;
    ctx->seen_cap    = SEEN_CAP;
    ctx->seen_keys   = g_seen_keys;
    ctx->seen_hashes = g_seen_hashes;
}

static void
test_refused_fragments_are_counted_once( void ) {
    tkdedu_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent ev = spine_payment_event( 0 );
    spine_place( &ev );

    for( ulong i=0UL; i<SPINE_BAD_CNT; i++ ) {
        tkdedu_during_frag( &ctx, 0UL, 0UL, SPINE_BAD[i].sig, SPINE_BAD[i].chunk, SPINE_BAD[i].sz, 0UL );
        if( ctx.stage_drop!=1 ) fprintf( stderr, "not staged as a drop: %s\n", SPINE_BAD[i].name );
        CHECK( ctx.stage_valid==1 && ctx.stage_drop==1, "a refused fragment is staged as a drop" );
        CHECK( ctx.transport_dropped==i, "DURING_FRAG counts nothing" );

        tkdedu_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
        if( ctx.transport_dropped!=i+1UL ) fprintf( stderr, "not counted: %s\n", SPINE_BAD[i].name );
        CHECK( ctx.transport_dropped==i+1UL, "AFTER_FRAG counts the refused fragment once" );
        CHECK( ctx.stage_valid==0, "the drop is consumed" );
    }
    CHECK( ctx.processed==0UL && ctx.duplicates==0UL, "a refused fragment is neither processed nor a duplicate" );
    CHECK( ctx.seen_count==0UL, "a refused fragment is not remembered" );
    CHECK( f.seqs[0]==0UL && f.seqs[1]==0UL, "a refused fragment is published nowhere" );
    CHECK( ctx.input_exhausted==0, "a refused fragment is not a run-end" );
}

static void
test_abandoned_fragment_is_replaced_by_the_drop( void ) {
    tkdedu_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );
    TkEvent ev = spine_payment_event( 0 );
    spine_place( &ev );

    tkdedu_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    CHECK( ctx.stage_valid==1 && ctx.stage_drop==0, "precondition: staged, never committed" );

    tkdedu_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0-1UL, TK_EVENT_SIZE, 0UL );
    CHECK( ctx.stage_drop==1, "an invalid fragment replaces the stale stage with a drop" );
    tkdedu_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
    CHECK( ctx.transport_dropped==1UL && ctx.processed==0UL && ctx.seen_count==0UL &&
           f.seqs[0]==0UL && f.seqs[1]==0UL,
           "the abandoned event is neither remembered nor published; the drop is counted" );

    tkdedu_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );
    CHECK( ctx.transport_dropped==1UL && f.seqs[0]==0UL && f.seqs[1]==0UL,
           "AFTER_FRAG with nothing staged counts and publishes nothing" );
}

static void
feed_event( tkdedu_ctx_t * ctx, fake_stem_t * f, TkEvent const * ev ) {
    spine_place( ev );
    tkdedu_during_frag( ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, TK_EVENT_SIZE, 0UL );
    tkdedu_after_frag( ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f->stem );
}

static void
test_dedupe_is_unchanged_by_drops( void ) {
    tkdedu_ctx_t ctx; fake_stem_t f; fake_stem_init( &f ); ctx_init( &ctx );

    tkdedu_during_frag( &ctx, 0UL, 0UL, TK_LINK_SIG_EVENT, SPINE_IN_CHUNK0, 0UL, 0UL );
    tkdedu_after_frag( &ctx, 0UL, 0UL, 0UL, 0UL, 0UL, 0UL, &f.stem );

    TkEvent ev = spine_payment_event( 0 );
    ev.event_hash = 0xabcdUL;
    feed_event( &ctx, &f, &ev );
    CHECK( ctx.processed==1UL && ctx.seen_count==1UL && ctx.duplicates==0UL && f.seqs[0]==1UL,
           "an intact event is remembered and published on the normal path" );

    feed_event( &ctx, &f, &ev );
    CHECK( ctx.duplicates==1UL && f.seqs[1]==1UL, "its repeat is a duplicate on the audit path" );
    CHECK( ctx.transport_dropped==1UL, "only the refused fragment is a transport drop" );
}

int
main( void ) {
    test_refused_fragments_are_counted_once();
    test_abandoned_fragment_is_replaced_by_the_drop();
    test_dedupe_is_unchanged_by_drops();
    if( g_failed ) { fprintf( stderr, "tkdedu DURING_FRAG tests FAILED\n" ); return 1; }
    printf( "all tkdedu DURING_FRAG tests passed\n" );
    return 0;
}
