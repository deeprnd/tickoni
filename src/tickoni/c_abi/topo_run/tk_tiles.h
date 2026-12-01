/* The one table of tiles Tickoni can run, as Firedancer's TILES[]
   (src/app/shared/boot/fd_boot.c) is for its validator.

   Every runnable tile has exactly one entry: its fd_topo_run_tile_t, looked
   up by tile name, and how the tile takes the run's configuration.  Launch
   dispatch (tile_run.c), the tile object's footprint and alignment
   (topob.c's "tile" callbacks, as src/app/shared/fd_obj_callbacks.c does)
   and per-tile configuration (topo_build.zig, through tk_tile_configure) all
   read this table, so adding a tile means adding one entry here.

   The definition lives in shim/tk_tiles.c. */
#ifndef __TK_TILES_H__
#define __TK_TILES_H__

#include "../../../disco/topo/fd_topo.h"

/* The run parameters every process derives from the same TopologySpec.
   tk_tile_configure writes the ones a tile takes into the tile itself
   (fd_topo_tile_t.tickoni for Tickoni tiles, .metric for the metric tile),
   before fd_topob_finish sizes the tile's object. */
typedef struct {
  ulong  event_count;
  ulong  case_seed;
  ushort metric_port;
  uchar  environment;          /* TK_ENVIRONMENT_* */
  uchar  release_version[ 64 ];
  uchar  release_commit [ 64 ];
  uchar  manifest_id    [ 64 ];
} tk_tile_config_t;

typedef struct {
  fd_topo_run_tile_t * run;
  void (*configure)( fd_topo_tile_t * tile, tk_tile_config_t const * config );
} tk_tile_t;

/* The entry whose run descriptor is named `name`, or NULL. */
tk_tile_t const *
tk_tile_find( char const * name );

/* Number of entries, and the run-descriptor name of entry i (NULL past the
   end).  For the test that every registry tile has exactly one entry. */
ulong
tk_tile_cnt( void );

char const *
tk_tile_name_at( ulong i );

/* Applies `config` to tile `tile_idx` through its entry.  Returns 0, and
   changes nothing, when the tile has no entry. */
int
tk_tile_configure( void * topo, ulong tile_idx, tk_tile_config_t const * config );

/* Scratch alignment and footprint of `tile`, from its run descriptor, with
   the same fallback fd_topob_finish needs: an object of footprint 1 at
   alignment 1 when the tile has no scratch.  Returns 0 when the tile has no
   entry. */
int
tk_tile_scratch( fd_topo_tile_t const * tile, ulong * align, ulong * footprint );

#endif /* __TK_TILES_H__ */
