/* Shared extern declaration for TK_METRIC_RUN — the Firedancer-based
   metric-tile fd_topo_run_tile_t used by the metric tile.

   The tile table (tk_tiles.c) references this symbol, as it does every
   tile's run descriptor.
*/
#ifndef __TK_METRIC_TILE_H__
#define __TK_METRIC_TILE_H__

#include "../../../disco/topo/fd_topo.h"

/* Extern declaration — full definition lives in tk_metric_tile.c. */
extern fd_topo_run_tile_t TK_METRIC_RUN;

/* Topology helper: find the object ID of the first object of type
   `obj_type` that belongs to the given tile (i.e. is listed in the
   tile's uses_obj_id[]).  Returns ULONG_MAX if not found.

   Used by tk_metric_run to find the CNC object for shutdown checking
   without resorting to a raw strcmp scan in the run path.
   See v2.23-m task 3. */
extern ulong tk_topo_find_tile_obj( fd_topo_t const * topo, ulong tile_id,
                                    char const * obj_type );

#endif /* __TK_METRIC_TILE_H__ */
