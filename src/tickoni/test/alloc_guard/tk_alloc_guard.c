/* Post-initialization allocation guard for tile children (SEC-20).

   Test builds on Linux (glibc) only: build-lib/lib/helpers.zig links this
   file into tickoni-supervisor when -Dtest=true. It must never be linked into
   a production build.

   The executable defines the glibc heap entry points and the page-mapping
   calls. Because an executable's definitions win over libc.so's for every
   caller, including calls libc makes internally (glibc "Replacing malloc"),
   this sees allocation from Tickoni C, Firedancer C, C++ operator new/delete
   (Zig's libc++ forwards to malloc/free), libc itself, and Zig: with libc
   linked, std.posix.mmap/munmap/mremap call these symbols, so page_allocator
   and every allocator backed by it lands here.

   While disarmed every call forwards unchanged: heap calls to glibc's
   exported __libc_* functions, mapping calls to syscall(2). While armed
   (between the end of tile initialization and the end of the run loop, see
   tk_tile_run_set_alloc_hooks in tile_run.c), the first call reports itself
   on stderr and aborts the process, so the supervisor records the tile as
   killed by a signal.

   Process-global state: one tile runs per process. */

#define _GNU_SOURCE

#include <errno.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

extern void * __libc_malloc  ( size_t sz );
extern void * __libc_calloc  ( size_t cnt, size_t sz );
extern void * __libc_realloc ( void * p, size_t sz );
extern void   __libc_free    ( void * p );
extern void * __libc_memalign( size_t align, size_t sz );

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
    ssize_t n = write( STDERR_FILENO, s, len );
    if( n<=0 ) return;
    s   += n;
    len -= (size_t)n;
  }
}

/* Aborts if armed. Disarms first so that anything running on the way out
   (the abort path, a signal handler) may allocate, and restores the default
   SIGABRT action so the process dies by the signal rather than through a
   handler that might exit with a status instead. Also called by the Zig
   allocator wrapper (src/app/tickoni/alloc_guard.zig). */
void
tk_alloc_guard_check( char const * what ) {
  if( __builtin_expect( !__atomic_load_n( &tk_alloc_guard_armed_flag, __ATOMIC_ACQUIRE ), 1 ) ) return;
  tk_alloc_guard_disarm();
  tk_alloc_guard_write( "tk_alloc_guard: post-init " );
  tk_alloc_guard_write( what );
  tk_alloc_guard_write( " in tile process\n" );
  signal( SIGABRT, SIG_DFL );
  abort();
}

/* ── Heap ─────────────────────────────────────────────────────────────── */

void *
malloc( size_t sz ) {
  tk_alloc_guard_check( "malloc" );
  return __libc_malloc( sz );
}

void *
calloc( size_t cnt, size_t sz ) {
  tk_alloc_guard_check( "calloc" );
  return __libc_calloc( cnt, sz );
}

void *
realloc( void * p, size_t sz ) {
  tk_alloc_guard_check( "realloc" );
  return __libc_realloc( p, sz );
}

void
free( void * p ) {
  if( !p ) return;
  tk_alloc_guard_check( "free" );
  __libc_free( p );
}

void *
memalign( size_t align, size_t sz ) {
  tk_alloc_guard_check( "memalign" );
  return __libc_memalign( align, sz );
}

void *
aligned_alloc( size_t align, size_t sz ) {
  tk_alloc_guard_check( "aligned_alloc" );
  return __libc_memalign( align, sz );
}

int
posix_memalign( void ** out, size_t align, size_t sz ) {
  tk_alloc_guard_check( "posix_memalign" );
  if( align<sizeof(void *) || ( align & (align-1UL) ) ) return EINVAL;
  void * p = __libc_memalign( align, sz );
  if( !p ) return ENOMEM;
  *out = p;
  return 0;
}

/* ── Page mappings ────────────────────────────────────────────────────── */

void *
mmap( void * addr, size_t len, int prot, int flags, int fd, off_t off ) {
  tk_alloc_guard_check( "mmap" );
  return (void *)syscall( SYS_mmap, addr, len, prot, flags, fd, off );
}

void *
mmap64( void * addr, size_t len, int prot, int flags, int fd, off64_t off ) {
  tk_alloc_guard_check( "mmap64" );
  return (void *)syscall( SYS_mmap, addr, len, prot, flags, fd, off );
}

int
munmap( void * addr, size_t len ) {
  tk_alloc_guard_check( "munmap" );
  return (int)syscall( SYS_munmap, addr, len );
}

void *
mremap( void * old_addr, size_t old_len, size_t new_len, int flags, ... ) {
  tk_alloc_guard_check( "mremap" );
  void * new_addr = NULL;
  if( flags & MREMAP_FIXED ) {
    va_list ap;
    va_start( ap, flags );
    new_addr = va_arg( ap, void * );
    va_end( ap );
  }
  return (void *)syscall( SYS_mremap, old_addr, old_len, new_len, flags, new_addr );
}
