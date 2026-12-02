/* Post-initialization allocation guard for tile children (SEC-20), glibc
   Linux. The shared arm/check core is tk_alloc_guard.c.

   The executable defines the glibc heap entry points and the page-mapping
   calls. Because an executable's definitions win over libc.so's for every
   caller, including calls libc makes internally (glibc "Replacing malloc"),
   this sees allocation from Tickoni C, Firedancer C, C++ operator new/delete
   (Zig's libc++ forwards to malloc/free), libc itself, and Zig: with libc
   linked, std.posix.mmap/munmap/mremap call these symbols, so page_allocator
   and every allocator backed by it lands here. Heap calls forward to glibc's
   exported __libc_* functions, mapping calls to syscall(2). */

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

extern void tk_alloc_guard_check( char const * what );

void
tk_alloc_guard_abort_now( void ) {
  signal( SIGABRT, SIG_DFL );
  abort();
}

/* Nothing to install: the definitions below replace glibc's at link time. */
void
tk_alloc_guard_install( void ) {}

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
