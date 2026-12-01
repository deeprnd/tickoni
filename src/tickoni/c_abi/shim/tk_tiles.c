/* The table of tiles Tickoni can run.  See topo_run/tk_tiles.h. */

#include "../../../util/fd_util.h"
#include "../../../util/net/fd_ip4.h"
#include "../topo_run/tk_tiles.h"
#include <string.h>
#include "../topo_run/tk_metric_tile.h"
#include "../topo_run/tk_audit_stem.h"
#include "../topo_run/tk_norm_stem.h"
#include "../topo_run/tk_dedu_stem.h"
#include "../topo_run/tk_policy_stem.h"
#include "../topo_run/tk_model_stem.h"
#include "../topo_run/tk_agent_stem.h"
#include "../topo_run/tk_disp_stem.h"
#include "../topo_run/tk_case_stem.h"
#include "../topo_run/tk_repl_stem.h"
#include "../topo_run/tk_pass_stem.h"
#include "../topo_run/tk_port_stem.h"
#include "../topo_run/tk_diag_stem.h"
#include "../topo_run/tk_ingest_stem.h"
#include "../topo_run/tk_gate_stem.h"
#include "../topo_run/tk_term_stem.h"

/* A Tickoni tile takes the run's event count and case seed. */
static void
tk_tile_configure_tickoni( fd_topo_tile_t * tile, tk_tile_config_t const * config ) {
  tile->tickoni.event_count = config->event_count;
  tile->tickoni.case_seed   = config->case_seed;
  tile->tickoni.environment = config->environment;
  memcpy( tile->tickoni.release_version, config->release_version, sizeof(tile->tickoni.release_version) );
  memcpy( tile->tickoni.release_commit,  config->release_commit,  sizeof(tile->tickoni.release_commit)  );
  memcpy( tile->tickoni.manifest_id,     config->manifest_id,     sizeof(tile->tickoni.manifest_id)     );
}

/* The metric tile is Firedancer's (fd_metric_tile.c) and takes its own
   configuration member: where the Prometheus endpoint listens.  Loopback
   only: the endpoint is unauthenticated, and 0.0.0.0 would expose it on
   every interface.  FD_IP4_ADDR yields the network-byte-order uint the
   socket layer expects. */
static void
tk_tile_configure_metric( fd_topo_tile_t * tile, tk_tile_config_t const * config ) {
  tile->metric.prometheus_listen_addr = FD_IP4_ADDR( 127, 0, 0, 1 );
  tile->metric.prometheus_listen_port = config->metric_port;
}

static tk_tile_t const TK_TILES[] = {
  { &TK_TERM_RUN,   tk_tile_configure_tickoni },
  { &TK_GATE_RUN,   tk_tile_configure_tickoni },
  { &TK_INGEST_RUN, tk_tile_configure_tickoni },
  { &TK_NORM_RUN,   tk_tile_configure_tickoni },
  { &TK_DEDU_RUN,   tk_tile_configure_tickoni },
  { &TK_POLICY_RUN, tk_tile_configure_tickoni },
  { &TK_PORT_RUN,   tk_tile_configure_tickoni },
  { &TK_AUDIT_RUN,  tk_tile_configure_tickoni },
  { &TK_CASE_RUN,   tk_tile_configure_tickoni },
  { &TK_DISP_RUN,   tk_tile_configure_tickoni },
  { &TK_AGENT_RUN,  tk_tile_configure_tickoni },
  { &TK_MODEL_RUN,  tk_tile_configure_tickoni },
  { &TK_TOOL_RUN,   tk_tile_configure_tickoni },
  { &TK_ADPT_RUN,   tk_tile_configure_tickoni },
  { &TK_REPL_RUN,   tk_tile_configure_tickoni },
  { &TK_DIAG_RUN,   tk_tile_configure_tickoni },
  { &TK_METRIC_RUN, tk_tile_configure_metric  },
};

#define TK_TILE_CNT (sizeof(TK_TILES)/sizeof(TK_TILES[0]))

tk_tile_t const *
tk_tile_find( char const * name ) {
  if( FD_UNLIKELY( !name ) ) return NULL;
  for( ulong i=0UL; i<TK_TILE_CNT; i++ )
    if( !strcmp( TK_TILES[ i ].run->name, name ) ) return &TK_TILES[ i ];
  return NULL;
}

ulong
tk_tile_cnt( void ) {
  return TK_TILE_CNT;
}

char const *
tk_tile_name_at( ulong i ) {
  return i<TK_TILE_CNT ? TK_TILES[ i ].run->name : NULL;
}

int
tk_tile_configure( void * topo_, ulong tile_idx, tk_tile_config_t const * config ) {
  fd_topo_t * topo = (fd_topo_t *)topo_;
  if( FD_UNLIKELY( tile_idx>=topo->tile_cnt ) ) return 0;
  fd_topo_tile_t * tile = &topo->tiles[ tile_idx ];
  tk_tile_t const * entry = tk_tile_find( tile->name );
  if( FD_UNLIKELY( !entry ) ) return 0;
  entry->configure( tile, config );
  return 1;
}

int
tk_tile_scratch( fd_topo_tile_t const * tile, ulong * align, ulong * footprint ) {
  tk_tile_t const * entry = tk_tile_find( tile->name );
  if( FD_UNLIKELY( !entry ) ) return 0;
  fd_topo_run_tile_t const * run = entry->run;
  *align     = run->scratch_align     ? run->scratch_align()           : 1UL;
  *footprint = run->scratch_footprint ? run->scratch_footprint( tile ) : 1UL;
  /* fd_topob_finish's NUMA-assignment step needs a non-zero footprint. */
  if( !*footprint ) *footprint = 1UL;
  if( !*align     ) *align     = 1UL;
  return 1;
}
