/* Shared C/FFI declarations for the placeholder stem tiles of the investment
   workflow: tktool and tkadpt share one implementation (tk_pass_stem.c) and one
   scratch layout.  The tile object and context stay private to it. */
#ifndef __TK_PASS_STEM_H__
#define __TK_PASS_STEM_H__

#include <stdint.h>

#include "../../../disco/topo/fd_topo.h"

extern fd_topo_run_tile_t TK_TOOL_RUN;
extern fd_topo_run_tile_t TK_ADPT_RUN;

extern ulong tkpass_tile_scratch_align( void );
extern ulong tkpass_tile_scratch_footprint( ulong event_count );

/* Fragments consumed, from the tile's scratch base. */
extern ulong tkpass_consumed( void * scratch );

/* Each identity's descriptor and scratch layout, for the identity tests: both
   must resolve to the shared layout above. */
extern fd_topo_run_tile_t const * tk_get_tool_run_tile( void );
extern ulong tktool_tile_scratch_align( void );
extern ulong tktool_tile_scratch_footprint( ulong event_count );
extern char const * tk_get_tool_run_name( void );
extern void * tk_get_tool_run_run( void );
extern void * tk_get_tool_run_scratch_align( void );
extern void * tk_get_tool_run_scratch_footprint( void );
extern void * tk_get_tool_run_privileged_init( void );
extern void * tk_get_tool_run_unprivileged_init( void );

extern fd_topo_run_tile_t const * tk_get_adpt_run_tile( void );
extern ulong tkadpt_tile_scratch_align( void );
extern ulong tkadpt_tile_scratch_footprint( ulong event_count );
extern char const * tk_get_adpt_run_name( void );
extern void * tk_get_adpt_run_run( void );
extern void * tk_get_adpt_run_scratch_align( void );
extern void * tk_get_adpt_run_scratch_footprint( void );
extern void * tk_get_adpt_run_privileged_init( void );
extern void * tk_get_adpt_run_unprivileged_init( void );

#endif /* __TK_PASS_STEM_H__ */
