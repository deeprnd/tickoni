/* Thin wrappers around Firedancer's fd_topob topology builder
   (fd_topob_new/wksp/obj/link/tile/tile_in/tile_out/finish) plus the two
   parent-side workspace-materialization steps
   (fd_topo_create_workspace/fd_topo_wksp_new).

   This file also owns Tickoni's own fd_topo_obj_callbacks_t array
   (mcache/dcache/fseq/metrics/tile/cnc) passed to fd_topob_finish and
   fd_topo_wksp_new. It intentionally does NOT reuse
   src/app/shared/fd_obj_callbacks.c: that file's "tile" callback calls
   fdctl_tile_run(), the real Solana validator's TILES[] dispatcher —
   exactly the fdctl coupling Tickoni must not depend on (V1.14.S8.T12
   finding 1). mcache/dcache/fseq/metrics below are reimplemented
   identically to that file's versions (they only touch generic
   tango/metrics primitives); "tile" and "cnc" are Tickoni-owned:
   - "tile" has no .new, and takes its footprint and alignment from the
     "tickoni.scratch_align"/"tickoni.scratch_footprint" properties that
     topo_build.zig publishes from each tile's own fd_topo_run_tile_t.
     Extend this (not fdctl_tile_run) when a tile needs scratch space.
   - "cnc" is a new object type: fd_topob has no built-in concept of cnc,
     so this makes Tickoni's cnc-per-tile a real, offset-accounted
     fd_topob object instead of an ad hoc post-hoc wksp_alloc.

   This file and topo_run.c are the only places Firedancer topology types
   (fd_topo_t, fd_topo_tile_t, fd_topo_obj_t, fd_topo_obj_callbacks_t)
   exist in Tickoni. */

#if FD_HAS_LINUX || FD_HAS_MACOS || FD_HAS_WINDOWS
#define _GNU_SOURCE
#endif

#include "../../../util/fd_util.h"
#include "../../../util/pod/fd_pod_format.h"
#include "../../../util/net/fd_ip4.h"
#include "../../../disco/topo/fd_topob.h"
#include "../../../disco/metrics/fd_metrics.h"
#include "../../../tango/cnc/fd_cnc.h"
#include "../../../tango/mcache/fd_mcache.h"
#include "../../../tango/dcache/fd_dcache.h"
#include "../../../tango/fseq/fd_fseq.h"
#include "tk_cnc_app.h"

/* ---------------------------------------------------------------------
   tk_topob_auto_layout — Tickoni CPU placement.
   ---------------------------------------------------------------------

   Called after all tiles are added. Iterates topo->tiles[] and sets each
   tile->cpu_idx from the cpu_idx[] array passed by the harness.

   This mirrors the Firedancer harness pattern:
     fd_topob_auto_layout(topo, 0);   // Firedancer assigns CPUs from priority arrays
   vs.
     tk_topob_auto_layout(topo, cpu_idx_arr); // Tickoni assigns CPUs from harness array
   Both are called after tile/link wiring and before topob_finish. */

void
tk_topob_auto_layout( void * topo, ulong const * cpu_idx_arr ) {
  fd_topo_t * t = (fd_topo_t *)topo;
  for( ulong i = 0UL; i < t->tile_cnt; i++ ) {
    t->tiles[ i ].cpu_idx = cpu_idx_arr[ i ];
  }
}

/* ---------------------------------------------------------------------
   Tickoni-owned object callbacks.
   --------------------------------------------------------------------- */

#define VAL(name) (__extension__({                                                             \
  ulong __x = fd_pod_queryf_ulong( topo->props, ULONG_MAX, "obj.%lu.%s", obj->id, name );      \
  if( FD_UNLIKELY( __x==ULONG_MAX ) ) FD_LOG_ERR(( "obj.%lu.%s was not set", obj->id, name )); \
  __x; }))

static ulong
mcache_footprint( fd_topo_t const * topo, fd_topo_obj_t const * obj ) {
  return fd_mcache_footprint( VAL("depth"), 0UL );
}

static ulong
mcache_align( fd_topo_t const * topo FD_FN_UNUSED, fd_topo_obj_t const * obj FD_FN_UNUSED ) {
  return fd_mcache_align();
}

static void
mcache_new( fd_topo_t const * topo, fd_topo_obj_t const * obj ) {
  FD_TEST( fd_mcache_new( fd_topo_obj_laddr( topo, obj->id ), VAL("depth"), 0UL, 0UL ) );
}

static fd_topo_obj_callbacks_t tk_obj_cb_mcache = {
  .name      = "mcache",
  .footprint = mcache_footprint,
  .align     = mcache_align,
  .new       = mcache_new,
};

static ulong
dcache_footprint( fd_topo_t const * topo, fd_topo_obj_t const * obj ) {
  ulong app_sz  = fd_pod_queryf_ulong( topo->props, 0UL,       "obj.%lu.app_sz",  obj->id );
  ulong data_sz = fd_pod_queryf_ulong( topo->props, ULONG_MAX, "obj.%lu.data_sz", obj->id );
  if( data_sz==ULONG_MAX ) data_sz = fd_dcache_req_data_sz( VAL("mtu"), VAL("depth"), VAL("burst"), 1 );
  return fd_dcache_footprint( data_sz, app_sz );
}

static ulong
dcache_align( fd_topo_t const * topo FD_FN_UNUSED, fd_topo_obj_t const * obj FD_FN_UNUSED ) {
  return fd_dcache_align();
}

static void
dcache_new( fd_topo_t const * topo, fd_topo_obj_t const * obj ) {
  ulong app_sz  = fd_pod_queryf_ulong( topo->props, 0UL,       "obj.%lu.app_sz",  obj->id );
  ulong data_sz = fd_pod_queryf_ulong( topo->props, ULONG_MAX, "obj.%lu.data_sz", obj->id );
  if( data_sz==ULONG_MAX ) data_sz = fd_dcache_req_data_sz( VAL("mtu"), VAL("depth"), VAL("burst"), 1 );
  FD_TEST( fd_dcache_new( fd_topo_obj_laddr( topo, obj->id ), data_sz, app_sz ) );
}

static fd_topo_obj_callbacks_t tk_obj_cb_dcache = {
  .name      = "dcache",
  .footprint = dcache_footprint,
  .align     = dcache_align,
  .new       = dcache_new,
};

static ulong
fseq_footprint( fd_topo_t const * topo FD_FN_UNUSED, fd_topo_obj_t const * obj FD_FN_UNUSED ) {
  return fd_fseq_footprint();
}

static ulong
fseq_align( fd_topo_t const * topo FD_FN_UNUSED, fd_topo_obj_t const * obj FD_FN_UNUSED ) {
  return fd_fseq_align();
}

static void
fseq_new( fd_topo_t const * topo, fd_topo_obj_t const * obj ) {
  FD_TEST( fd_fseq_new( fd_topo_obj_laddr( topo, obj->id ), ULONG_MAX ) );
}

static fd_topo_obj_callbacks_t tk_obj_cb_fseq = {
  .name      = "fseq",
  .footprint = fseq_footprint,
  .align     = fseq_align,
  .new       = fseq_new,
};

static ulong
metrics_footprint( fd_topo_t const * topo, fd_topo_obj_t const * obj ) {
  return FD_METRICS_FOOTPRINT( VAL("in_cnt") );
}

static ulong
metrics_align( fd_topo_t const * topo FD_FN_UNUSED, fd_topo_obj_t const * obj FD_FN_UNUSED ) {
  return FD_METRICS_ALIGN;
}

static void
metrics_new( fd_topo_t const * topo, fd_topo_obj_t const * obj ) {
  FD_TEST( fd_metrics_new( fd_topo_obj_laddr( topo, obj->id ), VAL("in_cnt") ) );
}

static fd_topo_obj_callbacks_t tk_obj_cb_metrics = {
  .name      = "metrics",
  .footprint = metrics_footprint,
  .align     = metrics_align,
  .new       = metrics_new,
};

/* Tickoni-owned "tile" object footprint.

   Every tile that owns tile-local scratch — tknorm, tkdedu and tkaudt for
   their context plus staging/dedupe/audit blocks, metric for fd_scratch smem
   behind its fd_http_server — has its footprint published as the
   "tickoni.scratch_footprint" property by topo_build.zig, from the tile's own
   fd_topo_run_tile_t, and queried here.

   A tile with no scratch gets 1UL, not zero: fd_topob_finish's
   NUMA-assignment step requires every object to have a non-zero footprint. */
static ulong
tile_footprint( fd_topo_t const * topo, fd_topo_obj_t const * obj ) {
  /* Find the tile that owns this "tile" object. */
  for ( ulong i = 0UL; i < topo->tile_cnt; i++ ) {
    if ( topo->tiles[ i ].tile_obj_id == obj->id ) {
      /* Query the custom scratch footprint property set by topo_build.zig.
         Returns 0UL (def) if not set — falls through to 1UL below. */
      ulong scratch = fd_pod_queryf_ulong(
        topo->props, 0UL, "obj.%lu.%s", obj->id, "tickoni.scratch_footprint" );
      if ( scratch != 0UL ) return scratch;
      break;
    }
  }
  return 1UL;
}

/* Tickoni-owned "tile" object alignment.

   Mirrors tile_footprint(): topo_build.zig publishes the owning tile's
   scratch alignment as the "tickoni.scratch_align" property, and
   fd_topob_finish needs it here to place the object's workspace offset on
   that boundary.  Returning a flat 1UL left every tile's context, scratch
   arrays and fd_scratch smem (which hard-requires 128) aligned only by
   accident of whatever objects happened to precede them.

   Tiles that own no scratch carry no property and keep align 1. */
static ulong
tile_align( fd_topo_t const * topo, fd_topo_obj_t const * obj ) {
  ulong align = fd_pod_queryf_ulong(
    topo->props, 0UL, "obj.%lu.%s", obj->id, "tickoni.scratch_align" );
  return align ? align : 1UL;
}

static fd_topo_obj_callbacks_t tk_obj_cb_tile = {
  .name      = "tile",
  .footprint = tile_footprint,
  .align     = tile_align,
  .new       = NULL,
};

/* Tickoni-owned "cnc" object: fd_topob has no built-in cnc concept.
   Finds the owning tile by scanning uses_obj_id[] (same pattern
   Firedancer's own tile_footprint() uses to find a tile from an obj id,
   just over uses_obj_id[] instead of tile_obj_id) and uses that tile's
   id as fd_cnc_new's cnc_type, matching what supervisor.zig passes
   today. app_sz is TK_CNC_APP_SZ (tk_cnc_app.h), the same region
   cnc_counters.zig bounds its slot indices by. */
static ulong
cnc_footprint( fd_topo_t const * topo FD_FN_UNUSED, fd_topo_obj_t const * obj FD_FN_UNUSED ) {
  return fd_cnc_footprint( (ulong)TK_CNC_APP_SZ );
}

static ulong
cnc_align( fd_topo_t const * topo FD_FN_UNUSED, fd_topo_obj_t const * obj FD_FN_UNUSED ) {
  return fd_cnc_align();
}

static void
cnc_new( fd_topo_t const * topo, fd_topo_obj_t const * obj ) {
  ulong cnc_type = ULONG_MAX;
  for( ulong i=0UL; i<topo->tile_cnt; i++ ) {
    fd_topo_tile_t const * tile = &topo->tiles[ i ];
    for( ulong j=0UL; j<tile->uses_obj_cnt; j++ ) {
      if( FD_UNLIKELY( tile->uses_obj_id[ j ]==obj->id ) ) { cnc_type = tile->id; break; }
    }
    if( FD_UNLIKELY( cnc_type!=ULONG_MAX ) ) break;
  }
  FD_TEST( cnc_type!=ULONG_MAX );
  FD_TEST( fd_cnc_new( fd_topo_obj_laddr( topo, obj->id ), (ulong)TK_CNC_APP_SZ, cnc_type, fd_log_wallclock() ) );
}

static fd_topo_obj_callbacks_t tk_obj_cb_cnc = {
  .name      = "cnc",
  .footprint = cnc_footprint,
  .align     = cnc_align,
  .new       = cnc_new,
};

/* Parent-side callbacks (supervisor): includes cnc so the supervisor
   initializes all CNC objects during startPaymentPipelineProcess. */
static fd_topo_obj_callbacks_t * TK_CALLBACKS[] = {
  &tk_obj_cb_mcache,
  &tk_obj_cb_dcache,
  &tk_obj_cb_fseq,
  &tk_obj_cb_metrics,
  &tk_obj_cb_tile,
  &tk_obj_cb_cnc,
  NULL,
};

/* Child-side callbacks (tile processes): excludes cnc to avoid zeroing
   CNC app regions that the supervisor already initialized.  The
   supervisor calls topoWkspNew with TK_CALLBACKS before spawning any
   children, so all CNC objects are already initialized.  Child tiles
   still need mcache/dcache/fseq/metrics/tile callbacks for their own
   link-local objects, but must NOT call cnc_new on shared CNC objects
   (which would zero every tile's counters).  Each tile still calls
   cncNew in its privileged init to set signal/heartbeat for its own
   CNC, which is separate from topoWkspNew. */
static fd_topo_obj_callbacks_t * TK_CALLBACKS_CHILD[] = {
  &tk_obj_cb_mcache,
  &tk_obj_cb_dcache,
  &tk_obj_cb_fseq,
  &tk_obj_cb_metrics,
  &tk_obj_cb_tile,
  NULL,
};

#undef VAL

/* ---------------------------------------------------------------------
   tk_* wrappers.
   --------------------------------------------------------------------- */

ulong
tk_topo_sizeof( void ) { return sizeof( fd_topo_t ); }

ulong
tk_topo_alignof( void ) { return alignof( fd_topo_t ); }

void *
tk_topob_new( void * mem, char const * app_name ) {
  return fd_topob_new( mem, app_name );
}

ulong
tk_topob_wksp( void * topo, char const * name ) {
  fd_topo_wksp_t * wksp = fd_topob_wksp( (fd_topo_t *)topo, name );
  return wksp->id;
}

ulong
tk_topob_obj( void * topo, char const * obj_type, char const * wksp_name ) {
  fd_topo_obj_t * obj = fd_topob_obj( (fd_topo_t *)topo, obj_type, wksp_name );
  return obj->id;
}

void
tk_topob_tile_uses( void * topo, ulong tile_id, ulong obj_id, int mode ) {
  fd_topo_t * t = (fd_topo_t *)topo;
  fd_topob_tile_uses( t, &t->tiles[ tile_id ], &t->objs[ obj_id ], mode );
}

ulong
tk_topob_link( void * topo, char const * link_name, char const * wksp_name, ulong depth, ulong mtu, ulong burst ) {
  fd_topo_link_t * link = fd_topob_link( (fd_topo_t *)topo, link_name, wksp_name, depth, mtu, burst );
  return link->id;
}

/* Mirrors fd_topo_link_t.permit_no_producers: the link is fed from outside
   the tile graph, so fd_topob_finish's "exactly one producer" check accepts
   it without a tile_out. */
void
tk_topob_link_permit_no_producers( void * topo, ulong link_id ) {
  ((fd_topo_t *)topo)->links[ link_id ].permit_no_producers = 1;
}

ulong
tk_topob_tile( void * topo, char const * tile_name, char const * tile_wksp, char const * metrics_wksp, ulong cpu_idx ) {
  fd_topo_tile_t * tile = fd_topob_tile( (fd_topo_t *)topo, tile_name, tile_wksp, metrics_wksp, cpu_idx,
                                        /* is_agave */ 0, /* uses_id_keyswitch */ 0, /* uses_av_keyswitch */ 0 );
  return tile->id;
}

/* Returns the fseq object id fd_topob_tile_in creates for this in-link
   (the last entry of the tile's in_link_fseq_obj_id[] array right after
   its in_cnt is incremented) — needed by the parent to resolve/gaddr the
   fseq it must not create twice, and by anything that wants to read the
   fseq's laddr directly (V1.14.S8.T12). */
ulong
tk_topob_tile_in( void * topo, char const * tile_name, ulong tile_kind_id, char const * fseq_wksp,
                  char const * link_name, ulong link_kind_id, int reliable, int polled ) {
  fd_topo_t * t = (fd_topo_t *)topo;
  ulong tile_id = fd_topo_find_tile( t, tile_name, tile_kind_id );
  fd_topob_tile_in( t, tile_name, tile_kind_id, fseq_wksp, link_name, link_kind_id, reliable, polled );
  fd_topo_tile_t * tile = &t->tiles[ tile_id ];
  return tile->in_link_fseq_obj_id[ tile->in_cnt - 1UL ];
}

ulong
tk_topo_link_mcache_obj_id( void * topo, ulong link_id ) {
  return ((fd_topo_t *)topo)->links[ link_id ].mcache_obj_id;
}

ulong
tk_topo_link_dcache_obj_id( void * topo, ulong link_id ) {
  return ((fd_topo_t *)topo)->links[ link_id ].dcache_obj_id;
}

void
tk_topob_tile_out( void * topo, char const * tile_name, ulong tile_kind_id, char const * link_name, ulong link_kind_id ) {
  fd_topob_tile_out( (fd_topo_t *)topo, tile_name, tile_kind_id, link_name, link_kind_id );
}

/* Force normal-page workspace for Tickoni.

   Firedancer's fd_topob_finish() selects page size from the total
   workspace footprint: gigantic if > 8 MiB, huge otherwise.  Both
   huge and gigantic need hugetlbfs which isn't available on retail
   hardware, macOS, or Windows.  Set max_page_size to NORMAL *before*
   the upstream finish so it picks normal 4 KiB pages.  This matches
   the supervisor which creates files under `.normal/` with
   shmem_normal_page_sz (4096). */
void
tk_topob_finish( void * topo ) {
  ((fd_topo_t *)topo)->max_page_size = FD_SHMEM_NORMAL_PAGE_SZ;
  fd_topob_finish( (fd_topo_t *)topo, TK_CALLBACKS );
}

/* Set a ulong property on the props POD for a given object.

   Used by topo_build.zig to inject the metric tile's custom scratch
   footprint before fd_topob_finish computes the layout. */
void
tk_topob_set_obj_property_ulong( void * topo, ulong obj_id, char const * key, ulong val ) {
  fd_pod_insertf_ulong( ((fd_topo_t *)topo)->props, val,
                        "obj.%lu.%s", obj_id, key );
}

/* Convenience: look up a tile by name/kind_id, then set a ulong property on
   its "tile" object.  Used by topo_build.zig to inject the metric tile's
   custom scratch footprint before fd_topob_finish. */
void
tk_topob_set_tile_obj_property_ulong( void * topo, char const * tile_name,
                                       ulong tile_kind_id,
                                       char const * key, ulong val ) {
  fd_topo_t * t = (fd_topo_t *)topo;
  ulong tile_id = fd_topo_find_tile( t, tile_name, tile_kind_id );
  if( tile_id == ULONG_MAX ) return;
  fd_pod_insertf_ulong( t->props, val,
                        "obj.%lu.%s", t->tiles[ tile_id ].tile_obj_id, key );
}

/* The committed-audit watermark: one fseq object, written only by tkaudt and
   read by the tiles that must not publish before an audit record is committed
   (tkagnt).  It is a topology-level object, not one of a tile's link fseqs, so
   it cannot be found by "first fseq the tile uses"; its object id is recorded
   in the topology props under a fixed key, which parent and child rebuild
   identically.  ULONG_MAX when the topology has none. */
#define TK_AUDIT_WATERMARK_KEY "tickoni.audit_watermark"

void
tk_topob_set_audit_watermark( void * topo, ulong obj_id ) {
  fd_pod_insert_ulong( ((fd_topo_t *)topo)->props, TK_AUDIT_WATERMARK_KEY, obj_id );
}

ulong
tk_topo_audit_watermark_obj( fd_topo_t const * topo ) {
  return fd_pod_query_ulong( topo->props, TK_AUDIT_WATERMARK_KEY, ULONG_MAX );
}

/* Topology helper: find the object ID of the first object of type
   `obj_type` that belongs to the given tile (i.e. is listed in the
   tile's uses_obj_id[]).  Returns ULONG_MAX if not found.

   Used by tk_metric_run to find the CNC object for shutdown checking
   without resorting to a raw strcmp scan.  See v2.23-m task 3. */
ulong
tk_topo_find_tile_obj( fd_topo_t const * topo, ulong tile_id, char const * obj_type ) {
  fd_topo_tile_t const * tile = &topo->tiles[ tile_id ];
  for( ulong i = 0UL; i < tile->uses_obj_cnt; i++ ) {
    ulong obj_id = tile->uses_obj_id[ i ];
    if( !strcmp( topo->objs[ obj_id ].name, obj_type ) ) return obj_id;
  }
  return ULONG_MAX;
}

/* Include the metric tile header for TK_METRIC_RUN and footprint helper.
   The header provides a wrapper (tk_metric_scratch_footprint()) so that
   topob.c never needs the full fd_topo_run_tile_t definition — it only
   sees the extern declaration and the thin accessor.  See v2.23-m task 4.
   Linux or macOS: tk_metric_tile.c references symbols from fd_metric_tile.c. */
#if FD_HAS_LINUX || FD_HAS_MACOS || FD_HAS_WINDOWS
#include "../topo_run/tk_metric_tile.h"
#include "../topo_run/tk_audit_stem.h"
#include "../topo_run/tk_norm_stem.h"
#include "../topo_run/tk_ingest_stem.h"
#include "../topo_run/tk_gate_stem.h"
#include "../topo_run/tk_dedu_stem.h"
#include "../topo_run/tk_policy_stem.h"
#include "../topo_run/tk_model_stem.h"
#include "../topo_run/tk_agent_stem.h"
#include "../topo_run/tk_disp_stem.h"
#include "../topo_run/tk_case_stem.h"
#include "../topo_run/tk_repl_stem.h"
#include "../topo_run/tk_pass_stem.h"
#include "../topo_run/tk_diag_stem.h"
#include "audit_schema.h"
#endif

void
tk_topob_tickoni_tile_scratch_requirements( char const * tile_name,
                                            ulong * alignment_out,
                                            ulong * footprint_out ) {
#if FD_HAS_LINUX || FD_HAS_MACOS || FD_HAS_WINDOWS
  if( strcmp( tile_name, TILE_ID_TKGATE ) == 0 ) {
    *alignment_out = tkgate_tile_scratch_align();
    *footprint_out = tkgate_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKINGS ) == 0 ) {
    *alignment_out = tkings_tile_scratch_align();
    *footprint_out = tkings_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_METRIC ) == 0 ) {
    ulong footprint = tk_metric_scratch_footprint();
    *alignment_out  = fd_scratch_smem_align();
    *footprint_out  = fd_scratch_smem_footprint( footprint );
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKAUDT ) == 0 ) {
    *alignment_out  = tk_audit_scratch_align();
    *footprint_out  = tk_audit_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKNORM ) == 0 ) {
    *alignment_out  = tknorm_tile_scratch_align();
    *footprint_out  = tknorm_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKDEDU ) == 0 ) {
    *alignment_out  = tkdedu_tile_scratch_align();
    *footprint_out  = tkdedu_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKPOLY ) == 0 ) {
    *alignment_out  = tkpoly_tile_scratch_align();
    *footprint_out  = tkpoly_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKMODL ) == 0 ) {
    *alignment_out  = tkmodl_tile_scratch_align();
    *footprint_out  = tkmodl_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKAGNT ) == 0 ) {
    *alignment_out  = tkagnt_tile_scratch_align();
    *footprint_out  = tkagnt_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKDISP ) == 0 ) {
    *alignment_out  = tkdisp_tile_scratch_align();
    *footprint_out  = tkdisp_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKCASE ) == 0 ) {
    *alignment_out  = tkcase_tile_scratch_align();
    *footprint_out  = tkcase_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKREPL ) == 0 ) {
    *alignment_out  = tkrepl_tile_scratch_align();
    *footprint_out  = tkrepl_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKTOOL ) == 0 ||
      strcmp( tile_name, TILE_ID_TKADPT ) == 0 ) {
    *alignment_out  = tkpass_tile_scratch_align();
    *footprint_out  = tkpass_tile_scratch_footprint();
    return;
  }
  if( strcmp( tile_name, TILE_ID_TKDIAG ) == 0 ) {
    *alignment_out  = tkdiag_tile_scratch_align();
    *footprint_out  = tkdiag_tile_scratch_footprint();
    return;
  }
#endif
  *alignment_out = 1UL;
  *footprint_out = 1UL;
}

/* Footprint-only view of tk_topob_tickoni_tile_scratch_requirements(), for
   callers that do not need the alignment.  It delegates rather than
   re-deriving the value, so what a caller reads here is byte-identical to
   what topo_build.zig publishes as the tickoni.scratch_footprint property.
   Computing it separately gave two different answers for the metric tile,
   whose reservation is wrapped in fd_scratch_smem_footprint(). */
ulong
tk_topob_tickoni_tile_scratch_footprint( char const * tile_name ) {
  ulong alignment;
  ulong footprint;
  tk_topob_tickoni_tile_scratch_requirements( tile_name, &alignment, &footprint );
  return footprint;
}

int
tk_topo_create_workspace( void * topo, ulong wksp_idx, int update_existing ) {
  fd_topo_t * t = (fd_topo_t *)topo;
  return fd_topo_create_workspace( t, &t->workspaces[ wksp_idx ], update_existing );
}

void
tk_topo_wksp_new( void * topo, ulong wksp_idx ) {
  fd_topo_t * t = (fd_topo_t *)topo;
  fd_topo_wksp_new( t, &t->workspaces[ wksp_idx ], TK_CALLBACKS );
}

void
tk_topo_wksp_new_child( void * topo, ulong wksp_idx ) {
  fd_topo_t * t = (fd_topo_t *)topo;
  fd_topo_wksp_new( t, &t->workspaces[ wksp_idx ], TK_CALLBACKS_CHILD );
}

/* Maps every workspace in the topology into this process's address space
   (parent-side: needed before fd_topo_obj_laddr-based object content can
   be written by tk_topo_wksp_new, or read/written directly afterward).
   Distinct from tk_topo_join_tile_workspaces in topo_run.c, which only
   joins the subset of workspaces one tile needs. */
void
tk_topo_join_workspaces( void * topo, int mode, int core_dump_level ) {
  fd_topo_join_workspaces( (fd_topo_t *)topo, mode, core_dump_level );
}

void
tk_topo_leave_workspaces( void * topo ) {
  fd_topo_leave_workspaces( (fd_topo_t *)topo );
}

ulong
tk_topo_find_wksp( void * topo, char const * name ) {
  return fd_topo_find_wksp( (fd_topo_t *)topo, name );
}

ulong
tk_topo_find_tile( void * topo, char const * name, ulong kind_id ) {
  return fd_topo_find_tile( (fd_topo_t *)topo, name, kind_id );
}

ulong
tk_topo_find_link( void * topo, char const * name, ulong kind_id ) {
  return fd_topo_find_link( (fd_topo_t *)topo, name, kind_id );
}

void *
tk_topo_obj_laddr( void * topo, ulong obj_id ) {
  return fd_topo_obj_laddr( (fd_topo_t *)topo, obj_id );
}

/* Returns the fd_wksp_t* backing a joined workspace, so callers can reuse
   Tickoni's existing c_abi/wksp.zig gaddr/laddr helpers (wkspGaddr in
   particular, to convert a fd_topo_obj_laddr result back into the gaddr
   form LaunchSpec/LinkHandles already carry) instead of duplicating them
   here. NULL if the workspace hasn't been joined yet. */
void *
tk_topo_wksp_ptr( void * topo, ulong wksp_idx ) {
  return ((fd_topo_t *)topo)->workspaces[ wksp_idx ].wksp;
}

/* V1.14.S8.T12 finding 3: fd_topo_create_workspace/fd_topo_join_workspace
   hard-require huge/gigantic pages (fd_topob_finish computes page_sz from
   topo->max_page_size and asserts it's FD_SHMEM_HUGE_PAGE_SZ or
   FD_SHMEM_GIGANTIC_PAGE_SZ) — exactly the hugetlbfs/root requirement
   Tickoni's V1.14.S1 deliberately avoided (see c_abi/wksp.zig's module
   doc). fd_topob_finish's *offset/footprint* computation is otherwise
   page-size-independent generic layout math, so Tickoni reuses that part
   and backs the memory with its own normal-page wksp (wkspNewNamed) by
   injecting the already-attached fd_wksp_t* here instead of calling
   fd_topo_create_workspace/fd_topo_join_workspace at all.
   tk_topo_wksp_footprint/part_max below let the caller size that
   wkspNewNamed call off fd_topob_finish's real computed values instead
   of a hand-picked constant. */
void
tk_topo_wksp_set_ptr( void * topo, ulong wksp_idx, void * wksp_ptr ) {
  ((fd_topo_t *)topo)->workspaces[ wksp_idx ].wksp = (fd_wksp_t *)wksp_ptr;
}

void
tk_topo_wksp_set_page_cnt( void * topo, ulong wksp_idx, ulong page_cnt ) {
  ((fd_topo_t *)topo)->workspaces[ wksp_idx ].page_cnt = page_cnt;
}

void
tk_topo_wksp_set_known_footprint( void * topo, ulong wksp_idx, ulong known_footprint ) {
  ((fd_topo_t *)topo)->workspaces[ wksp_idx ].known_footprint = known_footprint;
}

void
tk_topo_wksp_set_numa_idx( void * topo, ulong wksp_idx, ulong numa_idx ) {
  ((fd_topo_t *)topo)->workspaces[ wksp_idx ].numa_idx = numa_idx;
}

ulong
tk_topo_wksp_footprint( void * topo, ulong wksp_idx ) {
  return ((fd_topo_t *)topo)->workspaces[ wksp_idx ].total_footprint;
}

ulong
tk_topo_wksp_part_max( void * topo, ulong wksp_idx ) {
  return ((fd_topo_t *)topo)->workspaces[ wksp_idx ].part_max;
}

/* Return the total number of workspaces in the topology.
   Used by automated verification to iterate all workspaces. */
ulong
tk_topo_wksp_cnt( void * topo ) {
  return ((fd_topo_t *)topo)->wksp_cnt;
}

/* V1.14.S8.T4: fd_topob_tile() never sets allow_shutdown (defaults to 0
   via fd_topob_new's zero-init). fd_topo_run_tile treats a clean run()
   return as a fatal error unless it's 1 — Tickoni tiles do exit
   gracefully after their bounded work, unlike a Solana validator tile
   that runs forever, so the caller must set this explicitly. */
void
tk_topo_tile_set_allow_shutdown( void * topo, ulong tile_id, int allow ) {
  ((fd_topo_t *)topo)->tiles[ tile_id ].allow_shutdown = allow;
}

void *
tk_topo_tile_ptr( void * topo, ulong tile_id ) {
  return &((fd_topo_t *)topo)->tiles[ tile_id ];
}

/* Return the offset of a tile's scratch object.
   Takes a tile index (as returned by topoFindTile), looks up the
   tile's tile_obj_id, then returns that object's offset. */
ulong
tk_topo_obj_offset( void const * topo_, ulong tile_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  if( tile_id >= topo->tile_cnt ) return 0UL;
  fd_topo_tile_t const * tile = &topo->tiles[ tile_id ];
  ulong obj_id = tile->tile_obj_id;
  return obj_id<topo->obj_cnt ? topo->objs[ obj_id ].offset : 0UL;
}

static int
tk_topo_obj_has_offset( fd_topo_t const * topo, ulong obj_id ) {
  return obj_id<topo->obj_cnt && topo->objs[ obj_id ].offset;
}

int
tk_topo_validate_tile_object_offsets( void const * topo_ ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  for( ulong i=0UL; i<topo->tile_cnt; i++ ) {
    fd_topo_tile_t const * tile = &topo->tiles[ i ];
    if( FD_UNLIKELY( !tk_topo_obj_has_offset( topo, tile->tile_obj_id    ) ||
                     !tk_topo_obj_has_offset( topo, tile->metrics_obj_id ) ) ) return 0;

    if( FD_UNLIKELY( tile->id_keyswitch_obj_id!=ULONG_MAX &&
                     !tk_topo_obj_has_offset( topo, tile->id_keyswitch_obj_id ) ) ) return 0;
    if( FD_UNLIKELY( tile->av_keyswitch_obj_id!=ULONG_MAX &&
                     !tk_topo_obj_has_offset( topo, tile->av_keyswitch_obj_id ) ) ) return 0;

    for( ulong j=0UL; j<tile->in_cnt; j++ )
      if( FD_UNLIKELY( !tk_topo_obj_has_offset( topo, tile->in_link_fseq_obj_id[ j ] ) ) ) return 0;
    for( ulong j=0UL; j<tile->uses_obj_cnt; j++ )
      if( FD_UNLIKELY( !tk_topo_obj_has_offset( topo, tile->uses_obj_id[ j ] ) ) ) return 0;
  }
  return 1;
}

/* Return the scratch alignment for a tile's scratch object.
   Takes a tile index (as returned by topoFindTile), looks up the
   tile's tile_obj_id, then queries the property set by
   topobSetTileObjPropertyUlong. */
ulong
tk_topo_obj_scratch_align( void const * topo_, ulong tile_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  if( tile_id >= topo->tile_cnt ) return 0UL;
  fd_topo_tile_t const * tile = &topo->tiles[ tile_id ];
  ulong obj_id = tile->tile_obj_id;
  if( obj_id >= topo->obj_cnt ) return 0UL;
  return fd_pod_queryf_ulong( topo->props, 0UL, "obj.%lu.%s", obj_id, "tickoni.scratch_align" );
}

/* Return the scratch footprint for a tile's scratch object.
   Takes a tile index (as returned by topoFindTile), looks up the
   tile's tile_obj_id, then queries the property set by
   topobSetTileObjPropertyUlong. */
ulong
tk_topo_obj_footprint( void const * topo_, ulong tile_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  if( tile_id >= topo->tile_cnt ) return 0UL;
  fd_topo_tile_t const * tile = &topo->tiles[ tile_id ];
  ulong obj_id = tile->tile_obj_id;
  if( obj_id >= topo->obj_cnt ) return 0UL;
  return fd_pod_queryf_ulong( topo->props, 0UL, "obj.%lu.%s", obj_id, "tickoni.scratch_footprint" );
}

/* Validate the finalized scratch layout of every tile that owns tile-local
   scratch — tknorm, tkdedu, tkaudt and metric today, not the metric tile
   alone.  For each tile whose tickoni.scratch_footprint property is set above
   the 1UL default, checks that (1) tickoni.scratch_align is also set above
   1UL and (2) fd_topob_finish placed the object on that alignment.

   Returns 0 if any such tile fails, and also if no tile owns scratch at all,
   which would mean the properties never reached the finalized topology. */
int
tk_topo_validate_tile_scratch( void const * topo_ ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  int found = 0;
  for( ulong i = 0UL; i < topo->tile_cnt; i++ ) {
    fd_topo_tile_t const * tile = &topo->tiles[ i ];
    ulong footprint = fd_pod_queryf_ulong(
      topo->props, 0UL, "obj.%lu.%s", tile->tile_obj_id, "tickoni.scratch_footprint" );
    /* Skip tiles without a custom footprint (generic tiles). */
    if( footprint <= 1UL ) continue;
    ulong align = fd_pod_queryf_ulong(
      topo->props, 0UL, "obj.%lu.%s", tile->tile_obj_id, "tickoni.scratch_align" );
    if( align <= 1UL ) return 0;
    ulong offset = topo->objs[ tile->tile_obj_id ].offset;
    if( offset % align != 0UL ) return 0;
    found = 1;
  }
  return found;
}

ulong
tk_topo_tile_obj_id( void const * topo, ulong tile_id ) {
  return ((fd_topo_t const *)topo)->tiles[ tile_id ].tile_obj_id;
}

/* Set prometheus_listen_port for the metric tile.  Used by topo_build.zig
   so the metric tile's HTTP server binds to the expected port. */
void
tk_topo_tile_set_metric_port( void * topo, ulong tile_id, ushort port ) {
  ((fd_topo_t *)topo)->tiles[ tile_id ].metric.prometheus_listen_port = port;
/* Loopback-only by default. The prometheus endpoint is unauthenticated;
   binding to 0.0.0.0 exposes it on all network interfaces. FD_IP4_ADDR
   yields the network-byte-order uint the socket layer expects. */
  ((fd_topo_t *)topo)->tiles[ tile_id ].metric.prometheus_listen_addr = FD_IP4_ADDR( 127, 0, 0, 1 );
}

/* Logs the workspace-to-object mapping, to diagnose "no object found for
   workspace" errors; an empty workspace, which topob_finish will refuse, is a
   WARNING.  topo_build.zig calls this only when its logger is at debug level:
   a tile child builds its topology before fd_boot, when fd_log would print
   even FD_LOG_DEBUG, so the gate is the caller's and the lines are NOTICE. */
void
tk_topob_debug_wksp_objs_internal( void * topo ) {
  fd_topo_t * t = (fd_topo_t *)topo;
  FD_LOG_NOTICE(( "topo: wksp_cnt=%lu obj_cnt=%lu tile_cnt=%lu link_cnt=%lu",
                 t->wksp_cnt, t->obj_cnt, t->tile_cnt, t->link_cnt ));
  for( ulong w=0UL; w<t->wksp_cnt; w++ ) {
    ulong obj_cnt = 0UL;
    for( ulong o=0UL; o<t->obj_cnt; o++ )
      if( t->objs[ o ].wksp_id==w ) obj_cnt++;
    if( FD_UNLIKELY( obj_cnt==0UL ) )
      FD_LOG_WARNING(( "topo: wksp[%lu] '%s' has no objects", w, t->workspaces[ w ].name ));
    FD_LOG_NOTICE(( "topo: wksp[%lu] '%s' => %lu objects", w, t->workspaces[ w ].name, obj_cnt ));
    for( ulong o=0UL; o<t->obj_cnt; o++ ) {
      if( t->objs[ o ].wksp_id==w )
        FD_LOG_NOTICE(( "topo:   obj[%lu] '%s' (wksp_id=%lu)", o, t->objs[ o ].name, t->objs[ o ].wksp_id ));
    }
  }
}

/* Return the number of output links for a tile.
   Used by topo_build.zig to verify channel wiring (src tile has out_cnt>=1). */
ulong
tk_topo_tile_out_cnt( void const * topo_, ulong tile_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  return tile_id<topo->tile_cnt ? topo->tiles[ tile_id ].out_cnt : 0UL;
}

/* Return the number of input links for a tile.
   Used by topo_build.zig to verify channel wiring (dst tile has in_cnt>=1). */
ulong
tk_topo_tile_in_cnt( void const * topo_, ulong tile_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  return tile_id<topo->tile_cnt ? topo->tiles[ tile_id ].in_cnt : 0UL;
}

/* Object id of a tile's metrics region (ULONG_MAX for an out-of-range tile).
   tkdiag declares use of every other tile's metrics region, as Firedancer's
   diag tile does, so it can read each tile's status and write its OS-level
   metrics. */
ulong
tk_topo_tile_metrics_obj_id( void const * topo_, ulong tile_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  return tile_id<topo->tile_cnt ? topo->tiles[ tile_id ].metrics_obj_id : ULONG_MAX;
}

/* Whether a tile declared use of an object.  Used by tests to verify what a
   tile can reach. */
int
tk_topo_tile_uses_obj( void const * topo_, ulong tile_id, ulong obj_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  if( tile_id>=topo->tile_cnt ) return 0;
  fd_topo_tile_t const * tile = &topo->tiles[ tile_id ];
  for( ulong i=0UL; i<tile->uses_obj_cnt; i++ )
    if( tile->uses_obj_id[ i ]==obj_id ) return 1;
  return 0;
}

/* Whether a tile's in_idx'th input is a reliable consumer (flow-controlled by
   its producer).  0 for an unreliable one and for an out-of-range tile or
   index.  Used by tests to verify that lossy channels are wired unreliable. */
int
tk_topo_tile_in_reliable( void const * topo_, ulong tile_id, ulong in_idx ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  if( tile_id>=topo->tile_cnt || in_idx>=topo->tiles[ tile_id ].in_cnt ) return 0;
  return topo->tiles[ tile_id ].in_link_reliable[ in_idx ] ? 1 : 0;
}

/* Return the CPU index for a tile.
   Used by topo_build.zig to verify CPU placement. */
ulong
tk_topo_tile_cpu_idx( void const * topo_, ulong tile_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  return tile_id<topo->tile_cnt ? topo->tiles[ tile_id ].cpu_idx : 0UL;
}

/* Return the name (tile id string) for a tile index.
   Used by topo_build.zig to populate BuiltTopo.tile_infos after build(). */
char const *
tk_topo_tile_name( void const * topo_, ulong tile_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  return tile_id<topo->tile_cnt ? topo->tiles[ tile_id ].name : NULL;
}

/* Return the Firedancer-assigned kind_id of a tile (its instance ordinal among
   tiles sharing the same name).  Used by topo_build.zig to verify that a
   Tickoni descriptor's declared kind_id is the one Firedancer assigned, so a
   (name, kind_id) pair always names the process it was launched as.  Returns
   ULONG_MAX for an out-of-range tile id. */
ulong
tk_topo_tile_kind_id( void const * topo_, ulong tile_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  return tile_id<topo->tile_cnt ? topo->tiles[ tile_id ].kind_id : ULONG_MAX;
}

/* Return the workspace id for an object.
   Used by tests to verify object-to-workspace placement. */
ulong
tk_topo_obj_wksp_id( void const * topo_, ulong obj_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  return obj_id < topo->obj_cnt ? topo->objs[ obj_id ].wksp_id : ULONG_MAX;
}

/* Given a link_id, count the number of tiles that consume this link
   as an input. Used by tests and validation to verify wiring. */
ulong
tk_topo_link_consumer_cnt( void const * topo_, ulong link_id ) {
  fd_topo_t const * topo = (fd_topo_t const *)topo_;
  ulong cnt = 0UL;
  for( ulong i=0UL; i<topo->tile_cnt; i++ ) {
    fd_topo_tile_t const * tile = &topo->tiles[ i ];
    for( ulong j=0UL; j<tile->in_cnt; j++ ) {
      if( FD_UNLIKELY( tile->in_link_id[ j ] == link_id ) ) cnt++;
    }
  }
  return cnt;
}
