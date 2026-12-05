/* tk_topo_run_tile: Tickoni's one tile launcher, on every OS.

   It follows Firedancer's fd_topo_run_tile (src/disco/topo/fd_topo_run.c)
   step for step, for the sandbox-disabled case Retail Tickoni always runs
   (doc/knowledge/platform-tiers.md): name the thread and start logging, join
   the tile's workspaces, privileged_init, settle on the process's own
   uid/gid, fill the tile's links, register metrics and events, record PID and
   TID, unprivileged_init, run, and refuse a run loop that returns without
   permission to shut down.  Upstream's sandbox inputs (allowed file
   descriptors, seccomp filter, rlimits) are not gathered, because nothing
   here enters a sandbox.

   The leaf operations that differ by OS (thread naming, the workspace join)
   live in topo_run_platform_{linux,macos,windows}.c behind
   topo_run_platform.h; this file is the same everywhere. */

#if FD_HAS_LINUX || FD_HAS_MACOS || FD_HAS_WINDOWS
#if FD_HAS_LINUX || FD_HAS_MACOS
#define _GNU_SOURCE
#endif

#include "../../../util/fd_util.h"
#include "../../../disco/events/fd_event_report.h"
#include "../../../disco/metrics/fd_metrics.h"
#include "../../../disco/topo/fd_topo.h"
#include "topo_run_platform.h"

extern void tk_sandbox_keep_own_uid_gid( void );

void
tk_topo_run_tile( fd_topo_t *          topo,
                  fd_topo_tile_t *     tile,
                  fd_topo_run_tile_t * tile_run ) {
  ulong pid = 0UL;
  ulong tid = 0UL;
  tk_topo_platform_pre_boot( tile, &pid, &tid );

  /* Preload shared memory before the tile initializes, so it is mapped. */
  tk_topo_platform_join_tile_workspaces( topo, tile, FD_TOPO_CORE_DUMP_LEVEL_REGULAR );

  if( FD_UNLIKELY( tile_run->privileged_init ) )
    tile_run->privileged_init( topo, tile );

  tk_sandbox_keep_own_uid_gid();

  fd_topo_fill_tile( topo, tile );

  FD_TEST( tile->metrics );
  fd_metrics_register( tile->metrics );
  fd_event_register( topo, tile );

  FD_MGAUGE_SET( TILE, PID, pid );
  FD_MGAUGE_SET( TILE, TID, tid );

  if( FD_UNLIKELY( tile_run->unprivileged_init ) )
    tile_run->unprivileged_init( topo, tile );

  tile_run->run( topo, tile );
  if( FD_UNLIKELY( !tile->allow_shutdown ) )
    FD_LOG_ERR(( "tile %s:%lu run loop returned", tile->name, tile->kind_id ));

  FD_MGAUGE_SET( TILE, STATUS, 2UL );
}
#endif
