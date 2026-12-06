/* Dispatches a tile to its run descriptor (tk_tiles.c) and runs it through
   tk_topo_run_tile (topo_run.c), the one launcher on every OS. */

#include "../../../util/fd_util.h"
#include "../../../disco/topo/fd_topo.h"
#include "../topo_run/tk_tiles.h"

extern void tk_topo_run_tile( fd_topo_t * topo, fd_topo_tile_t * tile, fd_topo_run_tile_t * tile_run );

/* Post-initialization allocation guard hooks (SEC-20). Test builds only:
   tile_main.zig registers them (src/app/tickoni/alloc_guard.zig) before
   the tile starts; nothing registers them in production, and then the
   tile's run descriptor is used unchanged. When registered, `arm` runs
   after tk_topo_run_tile has finished every init step (privileged_init,
   fill, unprivileged_init) and right before the tile's run loop, and
   `disarm` runs when the run loop returns (quiesced shutdown, where
   cleanup is allowed). Process-global state: one tile runs per process. */
typedef void (*tk_alloc_hook_fn)( void );

static tk_alloc_hook_fn tk_alloc_arm_hook;
static tk_alloc_hook_fn tk_alloc_disarm_hook;
static void (*tk_alloc_guarded_run)( fd_topo_t * topo, fd_topo_tile_t * tile );

void
tk_tile_run_set_alloc_hooks( tk_alloc_hook_fn arm, tk_alloc_hook_fn disarm ) {
  tk_alloc_arm_hook    = arm;
  tk_alloc_disarm_hook = disarm;
}

static void
tk_alloc_guarded_run_trampoline( fd_topo_t * topo, fd_topo_tile_t * tile ) {
  tk_alloc_arm_hook();
  tk_alloc_guarded_run( topo, tile );
  tk_alloc_disarm_hook();
}

/* Runs one tile in this process. A tile with no entry in TK_TILES is
   refused before anything starts. */
void
tk_topo_run_tile_simple( void * topo, void * tile ) {
  fd_topo_tile_t *  tile_c = (fd_topo_tile_t *)tile;
  tk_tile_t const * entry  = tk_tile_find( tile_c->name );
  if( FD_UNLIKELY( !entry ) ) FD_LOG_ERR(( "tile_run: unregistered tile %s", tile_c->name ));

  fd_topo_run_tile_t * run_tile = entry->run;
  fd_topo_run_tile_t   guarded_run_tile;
  if( FD_UNLIKELY( tk_alloc_arm_hook && tk_alloc_disarm_hook ) ) {
    guarded_run_tile     = *run_tile;
    tk_alloc_guarded_run = guarded_run_tile.run;
    guarded_run_tile.run = tk_alloc_guarded_run_trampoline;
    run_tile             = &guarded_run_tile;
  }

  tk_topo_run_tile( (fd_topo_t *)topo, tile_c, run_tile );
  FD_LOG_DEBUG(( "tile_run: tile %s:%lu returned", tile_c->name, tile_c->kind_id ));
}
