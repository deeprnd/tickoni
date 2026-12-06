/* Post-initialization allocation guard for tile children (SEC-20): the part
   every OS shares.

   Test builds only: build-lib/lib/helpers.zig links this file and the one for
   the target OS (tk_alloc_guard_{linux,macos,windows}.c) into
   tickoni-supervisor when -Dtest=true. They must never be linked into a
   production build.

   Each OS file routes the heap and page-mapping entry points through
   tk_alloc_guard_check, by the means that OS offers (see each file), and
   defines tk_alloc_guard_install, which src/app/tickoni/alloc_guard.zig calls
   once, before the tile initializes. While disarmed every call forwards
   unchanged. While armed (between the end of tile initialization and the end
   of the run loop, see tk_tile_run_set_alloc_hooks in tile_run.c), the first
   call reports itself on stderr and terminates the process, so the supervisor
   records the tile's crash.

   Process-global state: one tile runs per process. */

#include <stdlib.h>
#include <string.h>

/* Implemented by the platform OS shim. */
extern int  tk_write( int fd, void const * buf, size_t count );
extern void tk_alloc_guard_abort_now( void );

static int tk_alloc_guard_armed_flag;

void
tk_alloc_guard_arm( void ) {
  __atomic_store_n( &tk_alloc_guard_armed_flag, 1, __ATOMIC_SEQ_CST );
}

void
tk_alloc_guard_disarm( void ) {
  __atomic_store_n( &tk_alloc_guard_armed_flag, 0, __ATOMIC_SEQ_CST );
}

static void
tk_alloc_guard_write( char const * s ) {
  size_t len = strlen( s );
  while( len ) {
    int n = tk_write( 2, s, len );
    if( n<=0 ) return;
    s   += n;
    len -= (size_t)n;
  }
}

/* Terminates if armed. Disarms first so that anything running on the way out
   may allocate. The OS shim owns how the process terminates. Also called by
   the Zig allocator wrapper (src/app/tickoni/alloc_guard.zig). */
void
tk_alloc_guard_check( char const * what ) {
  if( __builtin_expect( !__atomic_load_n( &tk_alloc_guard_armed_flag, __ATOMIC_ACQUIRE ), 1 ) ) return;
  tk_alloc_guard_disarm();
  tk_alloc_guard_write( "tk_alloc_guard: post-init " );
  tk_alloc_guard_write( what );
  tk_alloc_guard_write( " in tile process\n" );
  tk_alloc_guard_abort_now();
}
