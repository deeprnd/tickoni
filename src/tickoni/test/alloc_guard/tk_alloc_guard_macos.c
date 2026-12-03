/* Post-initialization allocation guard for tile children (SEC-20), macOS.
   The shared arm/check core is tk_alloc_guard.c.

   macOS binds symbols per image (two-level namespace), so defining malloc in
   the executable does not reach libSystem's own callers. The executable's
   direct malloc calls use the definition below. tk_alloc_guard_install also
   replaces entry points of registered malloc zones to catch calls dispatched
   through those zones.

   Page mappings: the executable defines mmap and munmap, which the static
   linker binds every call in the executable to (Tickoni C, Firedancer C, and
   Zig's std.c.mmap, behind page_allocator). They forward to libSystem's. libSystem's
   internal mappings are not seen, which the zone hooks make up for on the
   heap side. */

#define _DARWIN_C_SOURCE

#include <dlfcn.h>
#include <malloc/malloc.h>
#include <mach/mach.h>
#include <signal.h>
#include <stddef.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

extern void tk_alloc_guard_check( char const * what );

void
tk_alloc_guard_abort_now( void ) {
  signal( SIGABRT, SIG_DFL );
  abort();
}

/* ── Heap: zone hooks ─────────────────────────────────────────────────── */

#define TK_GUARD_ZONE_MAX 32U

typedef struct {
  malloc_zone_t * zone;
  malloc_zone_t   orig; /* the zone's entry points before install */
} tk_guard_zone_t;

static tk_guard_zone_t tk_guard_zones[ TK_GUARD_ZONE_MAX ];
static unsigned        tk_guard_zone_cnt;

static malloc_zone_t const *
tk_guard_orig( malloc_zone_t * zone ) {
  for( unsigned i=0U; i<tk_guard_zone_cnt; i++ )
    if( tk_guard_zones[ i ].zone==zone ) return &tk_guard_zones[ i ].orig;
  abort(); /* only zones install() hooked reach here */
}

/* Calls linked into this executable can bypass the mutable zone callbacks
   through libSystem's default-zone fast path. Interpose that symbol too;
   malloc_zone_malloc dispatches through the zone without calling malloc. */
void *
malloc( size_t sz ) {
  tk_alloc_guard_check( "malloc" );
  return malloc_zone_malloc( malloc_default_zone(), sz );
}

static void *
tk_guard_malloc( malloc_zone_t * zone, size_t sz ) {
  tk_alloc_guard_check( "malloc" );
  return tk_guard_orig( zone )->malloc( zone, sz );
}

static void *
tk_guard_calloc( malloc_zone_t * zone, size_t cnt, size_t sz ) {
  tk_alloc_guard_check( "calloc" );
  return tk_guard_orig( zone )->calloc( zone, cnt, sz );
}

static void *
tk_guard_valloc( malloc_zone_t * zone, size_t sz ) {
  tk_alloc_guard_check( "valloc" );
  return tk_guard_orig( zone )->valloc( zone, sz );
}

static void
tk_guard_free( malloc_zone_t * zone, void * p ) {
  if( p ) tk_alloc_guard_check( "free" );
  tk_guard_orig( zone )->free( zone, p );
}

static void *
tk_guard_realloc( malloc_zone_t * zone, void * p, size_t sz ) {
  tk_alloc_guard_check( "realloc" );
  return tk_guard_orig( zone )->realloc( zone, p, sz );
}

static void *
tk_guard_memalign( malloc_zone_t * zone, size_t align, size_t sz ) {
  tk_alloc_guard_check( "memalign" );
  return tk_guard_orig( zone )->memalign( zone, align, sz );
}

static void
tk_guard_free_definite_size( malloc_zone_t * zone, void * p, size_t sz ) {
  if( p ) tk_alloc_guard_check( "free" );
  tk_guard_orig( zone )->free_definite_size( zone, p, sz );
}

/* Zone structs live in read-only memory once registered; open the page(s)
   holding `zone` for writing, or close them again. */
static int
tk_guard_zone_protect( malloc_zone_t * zone, vm_prot_t prot ) {
  vm_size_t      page  = vm_page_size;
  vm_address_t   start = (vm_address_t)zone & ~(page-1UL);
  vm_address_t   end   = ((vm_address_t)zone + sizeof(*zone) + page-1UL) & ~(page-1UL);
  return vm_protect( mach_task_self(), start, end-start, 0, prot )==KERN_SUCCESS;
}

static void
tk_guard_hook_zone( malloc_zone_t * zone ) {
  if( tk_guard_zone_cnt==TK_GUARD_ZONE_MAX ) abort(); /* refuse to leave a zone unguarded */
  tk_guard_zone_t * slot = &tk_guard_zones[ tk_guard_zone_cnt++ ];
  slot->zone = zone;
  slot->orig = *zone;
  if( !tk_guard_zone_protect( zone, VM_PROT_READ | VM_PROT_WRITE ) ) abort();
  zone->malloc  = tk_guard_malloc;
  zone->calloc  = tk_guard_calloc;
  zone->valloc  = tk_guard_valloc;
  zone->free    = tk_guard_free;
  zone->realloc = tk_guard_realloc;
  if( zone->version>=5U && zone->memalign )           zone->memalign           = tk_guard_memalign;
  if( zone->version>=6U && zone->free_definite_size ) zone->free_definite_size = tk_guard_free_definite_size;
  if( !tk_guard_zone_protect( zone, VM_PROT_READ ) ) abort();
}

/* ── Page mappings ────────────────────────────────────────────────────── */

static void * (*tk_guard_real_mmap)( void *, size_t, int, int, int, off_t );
static int    (*tk_guard_real_munmap)( void *, size_t );

/* Resolved on first use: the executable maps pages (Zig's page_allocator)
   before the tile reaches install(). The guard is disarmed then, so dlsym may
   allocate. Idempotent, so a race between threads only resolves twice. */
static void
tk_guard_resolve_mappings( void ) {
  if( tk_guard_real_mmap && tk_guard_real_munmap ) return;
  tk_guard_real_mmap   = (void * (*)( void *, size_t, int, int, int, off_t ))dlsym( RTLD_NEXT, "mmap" );
  tk_guard_real_munmap = (int (*)( void *, size_t ))dlsym( RTLD_NEXT, "munmap" );
  if( !tk_guard_real_mmap || !tk_guard_real_munmap ) abort();
}

void *
mmap( void * addr, size_t len, int prot, int flags, int fd, off_t off ) {
  tk_alloc_guard_check( "mmap" );
  tk_guard_resolve_mappings();
  return tk_guard_real_mmap( addr, len, prot, flags, fd, off );
}

int
munmap( void * addr, size_t len ) {
  tk_alloc_guard_check( "munmap" );
  tk_guard_resolve_mappings();
  return tk_guard_real_munmap( addr, len );
}

/* ── Install ──────────────────────────────────────────────────────────── */

void
tk_alloc_guard_install( void ) {
  tk_guard_resolve_mappings();

  vm_address_t * zones = NULL;
  unsigned       cnt   = 0U;
  if( malloc_get_all_zones( mach_task_self(), NULL, &zones, &cnt )!=KERN_SUCCESS ) abort();
  for( unsigned i=0U; i<cnt; i++ ) tk_guard_hook_zone( (malloc_zone_t *)zones[ i ] );
}
