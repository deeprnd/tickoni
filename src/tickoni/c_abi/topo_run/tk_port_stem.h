/* Shared C/FFI declarations for the tkport stem tile (tk_port_stem.c).  The
   wire (TkPortQueryMsg, TkPortExposureMsg, TkPortHooks) is in tk_port_wire.h;
   the tile object and context stay private to the tile. */
#ifndef __TK_PORT_STEM_H__
#define __TK_PORT_STEM_H__

#include <stdint.h>

#include "../../../disco/topo/fd_topo.h"
#include "../shim/audit_schema.h"

extern fd_topo_run_tile_t TK_PORT_RUN;

extern ulong tkport_tile_scratch_align( void );
extern ulong tkport_tile_scratch_footprint( ulong event_count );

/* tkport_set_hooks( TkPortHooks const * ) registers the Zig-owned exposure
   hook before the tile runs.  Returns 0, or nonzero (and registers nothing)
   when the hook is missing. */
extern int tkport_set_hooks( TkPortHooks const * hooks );

/* The reply to one query under `hooks` (pure): a malformed query or an
   inconsistent hook answer is present = 0 and sets *rejected. */
extern TkPortExposureMsg tkport_answer( TkPortHooks const * hooks, TkPortQueryMsg const * q, int * rejected );

/* Committed counters, from the tile's scratch base. */
extern ulong tkport_answered( void * scratch );
extern ulong tkport_unknown( void * scratch );
extern ulong tkport_rejected( void * scratch );

#endif /* __TK_PORT_STEM_H__ */
