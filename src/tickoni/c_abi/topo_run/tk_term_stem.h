#ifndef __TK_TERM_STEM_H__
#define __TK_TERM_STEM_H__

#include <stdint.h>
#include "../../../disco/topo/fd_topo.h"
#include "../shim/audit_schema.h"

typedef struct {
    uint64_t actor_id;
    uint8_t actor_role;
    uint8_t workflow;
} TkTermSession;

extern fd_topo_run_tile_t TK_TERM_RUN;
extern fd_topo_run_tile_t const * tk_get_term_run_tile( void );
extern char const * tk_get_term_run_name( void );
extern void * tk_get_term_run_run( void );
extern void * tk_get_term_run_scratch_align( void );
extern void * tk_get_term_run_scratch_footprint( void );
extern void * tk_get_term_run_privileged_init( void );
extern void * tk_get_term_run_unprivileged_init( void );
extern ulong tkterm_tile_scratch_align( void );
extern ulong tkterm_tile_scratch_footprint( ulong event_count );

/* The child installs one validated session before the tile starts. */
extern int tkterm_set_session( TkTermSession const * session );
/* Returns 1 when an event's actor fields were stamped, 0 otherwise. */
extern int tkterm_stamp( TkEvent * event, TkTermSession const * session );

#endif
