/* Test-only linker fixture: tkmodl_run_entry references tk_topo_find_tile_obj,
   and the stem housekeeping callback (stk_cnc_liveness, stem_helpers.h)
   references tk_monotonic_nanos and tk_cnc_heartbeat, but the DURING_FRAG test
   never runs the tile. An unexpected call must fail. */
#include <stdint.h>
#include <stdlib.h>

#include "../../../disco/topo/fd_topo.h"

ulong
tk_topo_find_tile_obj( fd_topo_t const * topo, ulong tile_id, char const * obj_type ) {
    (void)topo; (void)tile_id; (void)obj_type;
    abort();
}

/* tkaudt's unprivileged_init looks up the audit watermark object; the
   DURING_FRAG tests never run init. An unexpected call must fail. */
ulong
tk_topo_audit_watermark_obj( fd_topo_t const * topo ) {
    (void)topo;
    abort();
}

int64_t
tk_monotonic_nanos( void ) {
    abort();
}

void
tk_cnc_heartbeat( void * cnc, int64_t now_ns ) {
    (void)cnc; (void)now_ns;
    abort();
}

/* stk_cnc_liveness's test-build fault hook (tango.c); never reached either. */
void
tk_cnc_liveness_fault_check( void ) {
    abort();
}

/* The stem's idle park/wake (stem_helpers.h, "Park/wake opt-in"): STEM_(run)
   joins wake objects through topob.c and parks/rings through tk_wake_*.c,
   neither of which this test links. Never reached either. */
#include "../../c_abi/shim/tk_wake.h"

int
tk_topo_wake_join( tk_wake_join_t * j, fd_topo_t const * topo, ulong tile_id ) {
    (void)j; (void)topo; (void)tile_id;
    abort();
}

int
tk_wake_park( tk_wake_join_t * self, uint32_t seen_seq, long timeout_ns ) {
    (void)self; (void)seen_seq; (void)timeout_ns;
    abort();
}

void
tk_wake_ring( tk_wake_join_t * other ) {
    (void)other;
    abort();
}

long
tk_stem_park_timeout_ns( long default_ns ) {
    (void)default_ns;
    abort();
}
