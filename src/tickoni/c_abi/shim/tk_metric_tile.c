/* tk_metric_tile.c — Tickoni's metric tile implementation.
 *
 * Reuses Firedancer's fd_metric_tile implementation and fd_http_server
 * for the Prometheus /metrics endpoint.
 *
 * Linux-only: depends on symbols from fd_metric_tile.c (scratch_align,
 * scratch_footprint, privileged_init, unprivileged_init, fd_tile_metric,
 * populate_allowed_seccomp, populate_allowed_fds).
 *
 * Design notes:
 *   • We #include disco/metrics/fd_metric_tile.h (header-only declarations)
 *     rather than the .c source file.
 *   • tk_metric_privileged_init / tk_metric_unprivileged_init invoke the
 *     exported Firedancer initialization callbacks.
 *   • tk_metric_run delegates through fd_tile_metric.run so the metric tile
 *     always uses the stem specialization generated with fd_metric_ctx_t and
 *     the metric callbacks.
 *   • The metric tile is an observer: it polls every channel it is not the
 *     destination of as an unreliable input, through the observer-input
 *     workspace (topo_build.zig, wireLinkObserver), so its link metrics count
 *     every fragment.  It has no fseq of its own and never produces output to
 *     the pipeline.
 *   • Idle park/wake: before entering the run loop, we set the park hooks in
 *     ctx (fd_metric_tile.h) to the stem_helpers.h park helpers, so the idle
 *     metric tile parks on its wake object and every producer wakes it, like
 *     every tk_*_stem.c (doc/execution/plans/stem-idle-park-wake.md, "The
 *     metric tile").
 *   • Shutdown: before entering the run loop, we find the CNC object and set
 *     ctx->cnc. fd_metric_tile.c's STEM_CALLBACK_SHOULD_SHUTDOWN checks it
 *     for HALT on each stem iteration.
 *   • CNC lookup uses tk_topo_find_tile_obj() (v2.23-m task 3) instead of
 *     a raw strcmp scan. Its scratch footprint and alignment are read from
 *     TK_METRIC_RUN through the tile table (tk_tiles.c), like every tile's.
 */

#if FD_HAS_LINUX || FD_HAS_MACOS || FD_HAS_WINDOWS

#define _GNU_SOURCE

#include "disco/metrics/fd_metric_tile.h"
#include "../topo_run/tk_metric_tile.h"
#include "../../../tango/cnc/fd_cnc.h"
#include "audit_schema.h"
#include "stem_helpers.h"

/* This macro mirrors the value defined in fd_metric_tile.c so that
   tk_metric_tile.c can reference it without including the .c source. */
#ifndef FD_HTTP_SERVER_METRICS_MAX_CONNS
#define FD_HTTP_SERVER_METRICS_MAX_CONNS 128
#endif

/* Internal footprint helper used by the struct initializer.  Takes
   a fd_topo_tile_t pointer as required by the callback signature. */
static ulong
tk_metric_scratch_footprint_tile( fd_topo_tile_t const * tile ) {
  return scratch_footprint( tile );
}

/* Liveness hook installed in fd_metric_ctx_t.liveness: heartbeat the CNC and
   move it BOOT -> RUN on the first housekeeping event, exactly as every
   tk_*_stem.c does (stem_helpers.h, "CNC liveness").  fd_metric_tile.c is
   shared with the native Firedancer binaries and cannot call this directly. */
static void
tk_metric_liveness( void * cnc ) {
  stk_cnc_liveness( cnc );
}

/* Park hooks installed in fd_metric_ctx_t.park_hooks: the stem_helpers.h
   park helpers every tk_*_stem.c uses, behind the function pointers
   fd_metric_tile.c calls (it is shared with the native Firedancer binaries
   and cannot call them directly).  The state is this process's one metric
   tile's: it lives for the whole run, so it is static rather than on the
   stem's stack. */
static stk_park_t tk_metric_park;

static int
tk_metric_park_join( void * state, fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
  return stk_park_join( (stk_park_t *)state, topo, tile );
}

static void
tk_metric_park_ring( void * state, ulong const * out_seq, ulong out_cnt ) {
  stk_park_ring( (stk_park_t *)state, out_seq, out_cnt );
}

static void
tk_metric_park_prepare( void * state ) {
  stk_park_prepare( (stk_park_t *)state );
}

static int
tk_metric_park_wait( void * state, long timeout_ns ) {
  return stk_park_wait( (stk_park_t *)state, timeout_ns );
}

static void
tk_metric_park_cancel( void * state ) {
  stk_park_cancel( (stk_park_t *)state );
}

static fd_metric_park_hooks_t const tk_metric_park_hooks = {
  .join    = tk_metric_park_join,
  .ring    = tk_metric_park_ring,
  .prepare = tk_metric_park_prepare,
  .wait    = tk_metric_park_wait,
  .cancel  = tk_metric_park_cancel,
};

static ulong
tk_metric_scratch_align( void ) {
  return scratch_align();
}

/* ---------------------------------------------------------------------
   tk_metric_privileged_init — allocates scratch + HTTP server.
   Mirrors fd_metric_tile.c's privileged_init.
   --------------------------------------------------------------------- */

static void
tk_metric_privileged_init( fd_topo_t const *      topo,
                           fd_topo_tile_t const * tile ) {
  privileged_init( topo, tile );
}

/* ---------------------------------------------------------------------
   tk_metric_unprivileged_init — sets ctx fields and logs startup.
   Mirrors fd_metric_tile.c's unprivileged_init.
   --------------------------------------------------------------------- */

static void
tk_metric_unprivileged_init( fd_topo_t const *      topo,
                             fd_topo_tile_t const * tile ) {
  unprivileged_init( topo, tile );

  /* Write boot_ts to CNC app-region immediately so the supervisor can
     read it without timing issues. Index 2 = metric_boot_timestamp
     (index 0 is metric_snapshots; index 1 is unused). */
  void * scratch = (void *)fd_topo_obj_laddr( topo, tile->tile_obj_id );
  fd_metric_ctx_t * ctx = (fd_metric_ctx_t *)scratch;
  ulong cnc_obj_id = tk_topo_find_tile_obj( (fd_topo_t *)topo, tile->id, "cnc" );
  if( cnc_obj_id != ULONG_MAX ) {
    void * cnc_laddr = fd_topo_obj_laddr( (fd_topo_t *)topo, cnc_obj_id );
    ctx->cnc = cnc_laddr;
    ((ulong *)fd_cnc_app_laddr((fd_cnc_t *)cnc_laddr))[TK_CNC_METRIC_BOOT_TS] = (ulong)ctx->boot_ts;
  }
}

/* ---------------------------------------------------------------------
   tk_metric_run — calls the metric tile's own stem specialization.

   The metric tile is an observer — it has zero mcache/dcache links
   and zero fseq objects, so its .in_cnt is 0 and it never produces
   output to the pipeline.

   We set ctx->cnc before entering the run loop so its
   STEM_CALLBACK_SHOULD_SHUTDOWN can detect HALT from the supervisor.
   --------------------------------------------------------------------- */

static void
tk_metric_run( fd_topo_t *      topo,
               fd_topo_tile_t * tile ) {
  FD_LOG_DEBUG(( "metric: run entry tile=%s:%lu", tile->name, tile->id ));

  /* ctx is the first object allocated from scratch. We set ctx->cnc before
     entering the metric stem so its shutdown callback can detect HALT. */
  void * scratch = fd_topo_obj_laddr( topo, tile->tile_obj_id );
  fd_metric_ctx_t * ctx = (fd_metric_ctx_t *)scratch;

  /* Find the CNC object for this tile and set ctx->cnc so
     STEM_CALLBACK_SHOULD_SHUTDOWN can detect HALT. */
  ulong cnc_obj_id = tk_topo_find_tile_obj( topo, tile->id, "cnc" );
  if( cnc_obj_id != ULONG_MAX ) {
    void * cnc_laddr = fd_topo_obj_laddr( topo, cnc_obj_id );
    ctx->cnc = cnc_laddr;
    ctx->liveness = tk_metric_liveness;
    ctx->park_hooks = &tk_metric_park_hooks;
    ctx->park_state = &tk_metric_park;

    /* Write boot_ts to the CNC app-region so the supervisor can read it
       across the process boundary without needing to inspect scratch.
       Index 2 is reserved for metric_boot_timestamp (indices 0,1 are
       metric_snapshots and unused, per tile_registry).
       This is the diagnostic hook for "boot_timestamp is a valid large
       positive value" — if the supervisor reads 0, unprivileged_init
       never ran (tile crashed in privileged_init), and HTTP never
       started. If the supervisor reads a valid timestamp but HTTP fails,
       the problem is isolated to the HTTP subsystem. */
    ((ulong *)fd_cnc_app_laddr((fd_cnc_t *)cnc_laddr))[TK_CNC_METRIC_BOOT_TS] = (ulong)ctx->boot_ts;
  } else {
    /* Fail closed, as every other stem tile: without its CNC the tile can
       neither see HALT nor report liveness, so it could only be killed. */
    FD_LOG_ERR(( "tk_metric_run: CNC object not found for tile %lu", tile->id ));
  }

  /* Use the metric tile's own stem specialization.  Its run callback is
     generated in fd_metric_tile.c with metric context and callbacks; calling
     another tile's stem specialization would reinterpret scratch and exit
     under the wrong lifecycle rules. */
  fd_tile_metric.run( topo, tile );

  /* Signal to Firedancer dispatch (fd_topo_run_tile / tk_topo_run_tile)
     that the tile exited cleanly. The dispatch resets allow_shutdown=0
     before calling run(), then checks it after — crash if still 0. */
  tile->allow_shutdown = 1;

  FD_LOG_DEBUG(( "metric: run exit tile=%s:%lu", tile->name, tile->id ));
}

/* ---------------------------------------------------------------------
   TK_METRIC_RUN — the fd_topo_run_tile_t that Tickoni dispatches.
   --------------------------------------------------------------------- */

fd_topo_run_tile_t TK_METRIC_RUN = {
  .name                     = TILE_ID_METRIC,
  .keep_host_networking     = 0,
  .allow_connect            = 0,
  .allow_renameat           = 0,
  .rlimit_file_cnt          = FD_HTTP_SERVER_METRICS_MAX_CONNS+5UL,
  .rlimit_address_space     = 0,
  .rlimit_data              = 0,
  .rlimit_nproc             = 0,
  .for_tpool                = 0,
  .max_event_sz             = NULL,
  .populate_allowed_seccomp = populate_allowed_seccomp,
  .populate_allowed_fds     = populate_allowed_fds,
  .scratch_align            = tk_metric_scratch_align,
  .scratch_footprint        = tk_metric_scratch_footprint_tile,
  .loose_footprint          = NULL,
  .privileged_init          = (void (*)( fd_topo_t const *, fd_topo_tile_t const * ))tk_metric_privileged_init,
  .unprivileged_init        = (void (*)( fd_topo_t const *, fd_topo_tile_t const * ))tk_metric_unprivileged_init,
  .run                      = tk_metric_run,
  .rlimit_file_cnt_fn       = NULL,
};

#endif /* FD_HAS_LINUX */
