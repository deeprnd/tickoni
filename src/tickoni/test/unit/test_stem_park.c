/* test_stem_park.c — fd_stem.c compiled with the idle park/wake path opted
   in and none of the optional stem callbacks defined (plan
   doc/execution/plans/stem-idle-park-wake.md, Task 5).

   Every tk_*_stem.c opts in to the park through stem_helpers.h, and every one
   defines DURING_HOUSEKEEPING and SHOULD_SHUTDOWN, so the park macro's
   fallbacks for an undefined METRICS_WRITE, DURING_HOUSEKEEPING or
   SHOULD_SHUTDOWN (fd_stem.c, STEM_PRIVATE_PARK_*) are compiled by no tile.
   This translation unit defines only the three required includer macros and
   stub park macros (fd_stem.c only ever passes the park state as void*), then
   includes fd_stem.c, so a clean compile is the check that those fallbacks
   are well formed.  main() returns 0: the value of this test is the compile,
   not a run.  Runtime park behaviour (a tile sleeping and being woken) is the
   stem_heartbeat integration tests. */

#include "firedancer.h"
#include "disco/stem/fd_stem.h"

/* ─── Required includer contract (fd_stem.c #errors without these) ─── */
#define STEM_BURST                        (1UL)
typedef struct { int unused; } tk_stem_park_ctx_t;
#define STEM_CALLBACK_CONTEXT_TYPE        tk_stem_park_ctx_t
#define STEM_CALLBACK_CONTEXT_ALIGN       (128UL)

/* ─── Park opt-in (decision D4: 10 ms timeout) ───
   Stubs only: this TU proves the park path compiles, not that it wakes.
   fd_stem.c treats STEM_IDLE_PARK_STATE as opaque and passes it as void*. */
#define STEM_IDLE_PARK_NS                 (10000000L)
typedef struct { int unused; } tk_stem_park_state_t;
#define STEM_IDLE_PARK_STATE              tk_stem_park_state_t
#define STEM_IDLE_PARK_JOIN( state, topo, tile, ctx )   ( 0 )
#define STEM_IDLE_PARK_RING( state, out_seq, out_cnt )  (void)0
#define STEM_IDLE_PARK_PREPARE( state )                 (void)0
#define STEM_IDLE_PARK_WAIT( state )                    ( 0 )
#define STEM_IDLE_PARK_CANCEL( state )                  (void)0

#include "disco/stem/fd_stem.c"

int main( void ) { return 0; }