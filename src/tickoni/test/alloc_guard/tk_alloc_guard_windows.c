/* Post-initialization allocation guard for tile children (SEC-20), Windows.
   The shared arm/check core is tk_alloc_guard.c.

   Windows reaches the C runtime heap and the page allocator through DLL
   imports, so a definition in the executable would not replace them: every
   call goes through the executable's import address table (IAT).
   tk_alloc_guard_install therefore rewrites the executable's own IAT entries
   for the CRT heap (malloc, calloc, realloc, free, _aligned_malloc,
   _aligned_free) and the page allocator (VirtualAlloc, VirtualFree) to
   guards that check and then call the original. Tickoni C, Firedancer C and
   Zig are linked into the executable, so all of their calls are seen;
   allocations made inside system DLLs are not. The Zig allocator wrapper
   (src/app/tickoni/alloc_guard.zig) covers Zig allocations that never reach
   an import. Matching is by imported name, so the CRT DLL the executable
   links (ucrtbase, an api-ms-win-crt forwarder, or msvcrt) does not matter. */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdlib.h>
#include <string.h>

extern void tk_alloc_guard_check( char const * what );

void
tk_alloc_guard_abort_now( void ) {
  /* UCRT abort can wait in Windows error reporting until the supervisor
     force-kills the tile. Exit immediately with UCRT's abort status. */
  TerminateProcess( GetCurrentProcess(), 0xC0000409U );
  abort();
}

static void * (__cdecl * tk_guard_real_malloc        )( size_t );
static void * (__cdecl * tk_guard_real_calloc        )( size_t, size_t );
static void * (__cdecl * tk_guard_real_realloc       )( void *, size_t );
static void   (__cdecl * tk_guard_real_free          )( void * );
static void * (__cdecl * tk_guard_real_aligned_malloc)( size_t, size_t );
static void   (__cdecl * tk_guard_real_aligned_free  )( void * );
static LPVOID (WINAPI  * tk_guard_real_VirtualAlloc  )( LPVOID, SIZE_T, DWORD, DWORD );
static BOOL   (WINAPI  * tk_guard_real_VirtualFree   )( LPVOID, SIZE_T, DWORD );

static void * __cdecl
tk_guard_malloc( size_t sz ) {
  tk_alloc_guard_check( "malloc" );
  return tk_guard_real_malloc( sz );
}

static void * __cdecl
tk_guard_calloc( size_t cnt, size_t sz ) {
  tk_alloc_guard_check( "calloc" );
  return tk_guard_real_calloc( cnt, sz );
}

static void * __cdecl
tk_guard_realloc( void * p, size_t sz ) {
  tk_alloc_guard_check( "realloc" );
  return tk_guard_real_realloc( p, sz );
}

static void __cdecl
tk_guard_free( void * p ) {
  if( p ) tk_alloc_guard_check( "free" );
  tk_guard_real_free( p );
}

static void * __cdecl
tk_guard_aligned_malloc( size_t sz, size_t align ) {
  tk_alloc_guard_check( "_aligned_malloc" );
  return tk_guard_real_aligned_malloc( sz, align );
}

static void __cdecl
tk_guard_aligned_free( void * p ) {
  if( p ) tk_alloc_guard_check( "_aligned_free" );
  tk_guard_real_aligned_free( p );
}

static LPVOID WINAPI
tk_guard_VirtualAlloc( LPVOID addr, SIZE_T sz, DWORD type, DWORD protect ) {
  tk_alloc_guard_check( "VirtualAlloc" );
  return tk_guard_real_VirtualAlloc( addr, sz, type, protect );
}

static BOOL WINAPI
tk_guard_VirtualFree( LPVOID addr, SIZE_T sz, DWORD type ) {
  tk_alloc_guard_check( "VirtualFree" );
  return tk_guard_real_VirtualFree( addr, sz, type );
}

typedef struct {
  char const * name;
  void **      real; /* where the original entry is kept */
  void *       hook;
} tk_guard_hook_t;

static tk_guard_hook_t const tk_guard_hooks[] = {
  { "malloc",         (void **)&tk_guard_real_malloc,         (void *)tk_guard_malloc         },
  { "calloc",         (void **)&tk_guard_real_calloc,         (void *)tk_guard_calloc         },
  { "realloc",        (void **)&tk_guard_real_realloc,        (void *)tk_guard_realloc        },
  { "free",           (void **)&tk_guard_real_free,           (void *)tk_guard_free           },
  { "_aligned_malloc",(void **)&tk_guard_real_aligned_malloc, (void *)tk_guard_aligned_malloc },
  { "_aligned_free",  (void **)&tk_guard_real_aligned_free,   (void *)tk_guard_aligned_free   },
  { "VirtualAlloc",   (void **)&tk_guard_real_VirtualAlloc,   (void *)tk_guard_VirtualAlloc   },
  { "VirtualFree",    (void **)&tk_guard_real_VirtualFree,    (void *)tk_guard_VirtualFree    },
};

/* Points one IAT slot at `hook`, keeping the original the first time. */
static void
tk_guard_patch_slot( ULONG_PTR * slot, tk_guard_hook_t const * h ) {
  if( *slot==(ULONG_PTR)h->hook ) return;
  if( !*h->real ) *h->real = (void *)*slot;
  DWORD old;
  if( !VirtualProtect( slot, sizeof(*slot), PAGE_READWRITE, &old ) ) abort();
  *slot = (ULONG_PTR)h->hook;
  if( !VirtualProtect( slot, sizeof(*slot), old, &old ) ) abort();
}

void
tk_alloc_guard_install( void ) {
  BYTE *                   base = (BYTE *)GetModuleHandleW( NULL );
  IMAGE_DOS_HEADER const * dos  = (IMAGE_DOS_HEADER const *)base;
  IMAGE_NT_HEADERS const * nt   = (IMAGE_NT_HEADERS const *)( base + dos->e_lfanew );
  IMAGE_DATA_DIRECTORY     dir  = nt->OptionalHeader.DataDirectory[ IMAGE_DIRECTORY_ENTRY_IMPORT ];
  if( !dir.VirtualAddress ) abort(); /* an executable with no imports cannot be guarded */

  for( IMAGE_IMPORT_DESCRIPTOR const * imp = (IMAGE_IMPORT_DESCRIPTOR const *)( base + dir.VirtualAddress ); imp->Name; imp++ ) {
    /* The name table (OriginalFirstThunk) stays intact; the address table
       (FirstThunk) holds the bound entry points. */
    IMAGE_THUNK_DATA const * names = (IMAGE_THUNK_DATA const *)( base + ( imp->OriginalFirstThunk ? imp->OriginalFirstThunk : imp->FirstThunk ) );
    IMAGE_THUNK_DATA *       addrs = (IMAGE_THUNK_DATA *)( base + imp->FirstThunk );
    for( ; names->u1.AddressOfData; names++, addrs++ ) {
      if( IMAGE_SNAP_BY_ORDINAL( names->u1.Ordinal ) ) continue;
      IMAGE_IMPORT_BY_NAME const * by_name = (IMAGE_IMPORT_BY_NAME const *)( base + names->u1.AddressOfData );
      for( size_t i=0UL; i<sizeof(tk_guard_hooks)/sizeof(tk_guard_hooks[0]); i++ )
        if( !strcmp( (char const *)by_name->Name, tk_guard_hooks[ i ].name ) )
          tk_guard_patch_slot( (ULONG_PTR *)&addrs->u1.Function, &tk_guard_hooks[ i ] );
    }
  }
}
