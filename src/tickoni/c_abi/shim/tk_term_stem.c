/* tkterm: stub terminal tile. One session stamps user requests and forwards
   whole TkEvent fragments to tkgate. The UI stand-in publishes on its input. */
#define _GNU_SOURCE

#include "firedancer.h"
#include "audit_schema.h"
#include "tickoni/c_abi/shim/stem_helpers.h"
#include "tickoni/c_abi/shim/stem_diag.h"
#include "tickoni/c_abi/topo_run/tk_term_stem.h"

#include <string.h>

static TkTermSession tkterm_session;
static int tkterm_session_installed;

int
tkterm_set_session( TkTermSession const * session ) {
    if( !session || !session->actor_id || !tk_actor_role_known( session->actor_role ) ||
        !tk_workflow_known( session->workflow ) ) return 0;
    tkterm_session = *session;
    tkterm_session_installed = 1;
    return 1;
}

int
tkterm_stamp( TkEvent * event, TkTermSession const * session ) {
    if( !event || !session ) return 0;
    if( event->kind!=TK_EVENT_KIND_ORDER_INTENT &&
        event->kind!=TK_EVENT_KIND_POLICY_UPDATE &&
        event->kind!=TK_EVENT_KIND_AGENT_TIER_UPDATE ) return 0;
    event->actor_id = session->actor_id;
    event->actor_role = session->actor_role;
    event->workflow = session->workflow;
    return 1;
}

typedef struct {
    uint64_t forwarded;
    uint64_t stamped;
    uint64_t transport_dropped;
    uint64_t event_count;
    int input_exhausted;
    int stage_valid;
    int stage_ok;
    void * cnc;
    stk_link_in_t in;
    stk_link_out_t out;
    stk_diag_out_t diag;
    TkEvent stage;
} tkterm_ctx_t;

#define TKTERM_CTX_ALIGN alignof(tkterm_ctx_t)

static void
tkterm_during_frag( tkterm_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig, ulong chunk, ulong sz, ulong ctl ) {
    (void)in_idx; (void)seq;
    ctx->stage_valid = 1;
    ctx->stage_ok = 0;
    if( FD_UNLIKELY( !stk_link_in_contains( &ctx->in, chunk ) ) ) return;
    if( FD_UNLIKELY( sig!=TK_LINK_SIG_EVENT || sz!=TK_EVENT_SIZE ) ) return;
    if( FD_UNLIKELY( !fd_frag_meta_ctl_som( ctl ) || !fd_frag_meta_ctl_eom( ctl ) ) ) return;
    memcpy( &ctx->stage, stk_link_in_laddr( &ctx->in, chunk ), TK_EVENT_SIZE );
    ctx->stage_ok = 1;
}

static void
tkterm_after_frag( tkterm_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig, ulong sz, ulong tsorig, ulong tspub, fd_stem_context_t * stem ) {
    (void)sig; (void)sz; (void)tsorig; (void)tspub;
    if( !ctx->stage_valid ) return;
    ctx->stage_valid = 0;
    if( !ctx->stage_ok ) ctx->transport_dropped++;
    else {
        ctx->stamped += (uint64_t)tkterm_stamp( &ctx->stage, &tkterm_session );
        stk_link_out_publish( &ctx->out, stem, 0UL, TK_LINK_SIG_EVENT, &ctx->stage, TK_EVENT_SIZE );
        ctx->forwarded++;
    }
    stk_publish_counter( ctx->cnc, TK_CNC_TKTERM_FORWARDED, ctx->forwarded );
    stk_publish_counter( ctx->cnc, TK_CNC_TKTERM_STAMPED, ctx->stamped );
    stk_publish_counter( ctx->cnc, TK_CNC_TKTERM_TRANSPORT_DROPPED, ctx->transport_dropped );
    stk_diag_publish( &ctx->diag, stem, in_idx, seq, ctx->forwarded + ctx->transport_dropped, ctx->transport_dropped, 0UL );
    STK_EVENT_EXHAUSTED( ctx, ctx->event_count, ctx->forwarded + ctx->transport_dropped );
}

#define STEM_NAME tkterm
#define STEM_BURST (1UL)
#define STEM_LAZY ((long)10e6)
#define STEM_CALLBACK_CONTEXT_TYPE tkterm_ctx_t
#define STEM_CALLBACK_CONTEXT_ALIGN TKTERM_CTX_ALIGN
#define STEM_CALLBACK_DURING_HOUSEKEEPING(ctx) stk_cnc_liveness( (ctx)->cnc )
#define STEM_CALLBACK_DURING_FRAG tkterm_during_frag
#define STEM_CALLBACK_AFTER_FRAG tkterm_after_frag
#define STEM_CALLBACK_SHOULD_SHUTDOWN(ctx) \
    ( (ctx)->input_exhausted || \
      ( (ctx)->cnc && fd_cnc_signal_query( (fd_cnc_t *)(ctx)->cnc )==FD_CNC_SIGNAL_HALT ) )
#include "disco/stem/fd_stem.c"
#undef STEM_NAME
#undef STEM_CALLBACK_CONTEXT_TYPE
#undef STEM_CALLBACK_CONTEXT_ALIGN
#undef STEM_CALLBACK_DURING_HOUSEKEEPING
#undef STEM_CALLBACK_DURING_FRAG
#undef STEM_CALLBACK_AFTER_FRAG
#undef STEM_CALLBACK_SHOULD_SHUTDOWN

static ulong tkterm_scratch_align_tile( void ) { return TKTERM_CTX_ALIGN; }
static ulong tkterm_scratch_footprint_tile( fd_topo_tile_t const * tile ) {
    (void)tile;
    return fd_ulong_align_up( sizeof(tkterm_ctx_t), TKTERM_CTX_ALIGN );
}

static void
tkterm_privileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
    if( FD_UNLIKELY( !tkterm_session_installed ) ) FD_LOG_ERR(( "tkterm: no session installed" ));
    if( FD_UNLIKELY( tile->in_cnt!=1UL ) ) FD_LOG_ERR(( "tkterm: expected one input" ));
    void * scratch = fd_topo_obj_laddr( (fd_topo_t *)topo, tile->tile_obj_id );
    tkterm_ctx_t * ctx = STK_GET_CTX( tkterm_ctx_t, scratch, TKTERM_CTX_ALIGN );
    memset( ctx, 0, sizeof(*ctx) );
    ctx->event_count = tile->tickoni.event_count;
}

static void
tkterm_unprivileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
    void * scratch = fd_topo_obj_laddr( (fd_topo_t *)topo, tile->tile_obj_id );
    tkterm_ctx_t * ctx = STK_GET_CTX( tkterm_ctx_t, scratch, TKTERM_CTX_ALIGN );
    STK_UNPRIV_INIT( topo, tile, ctx );
    if( FD_UNLIKELY( !ctx->cnc ) ) FD_LOG_ERR(( "tkterm: CNC object missing" ));
    stk_diag_out_init( &ctx->diag, topo, tile, 1UL );
    stk_link_in_init( &ctx->in, topo, tile, 0UL, (ulong)TK_EVENT_SIZE );
    stk_link_out_init( &ctx->out, topo, tile, 0UL, (ulong)TK_EVENT_SIZE );
}

static void
tkterm_run_entry( fd_topo_t * topo, fd_topo_tile_t * tile ) {
    tkterm_run( topo, tile );
    tile->allow_shutdown = 1;
}

fd_topo_run_tile_t TK_TERM_RUN = {
    .name = TILE_ID_TKTERM,
    .keep_host_networking = 0,
    .allow_connect = 0,
    .allow_renameat = 0,
    .rlimit_file_cnt = 0,
    .rlimit_address_space = 0,
    .rlimit_data = 0,
    .rlimit_nproc = 0,
    .for_tpool = 0,
    .max_event_sz = NULL,
    .populate_allowed_seccomp = NULL,
    .populate_allowed_fds = NULL,
    .scratch_align = tkterm_scratch_align_tile,
    .scratch_footprint = tkterm_scratch_footprint_tile,
    .loose_footprint = NULL,
    .privileged_init = tkterm_privileged_init,
    .unprivileged_init = tkterm_unprivileged_init,
    .run = tkterm_run_entry,
    .rlimit_file_cnt_fn = NULL,
};

STK_DEFINE_RUN_TILE_ACCESSORS(
    tk_get_term,
    TK_TERM_RUN,
    tkterm_tile_scratch_align,
    tkterm_tile_scratch_footprint
)
