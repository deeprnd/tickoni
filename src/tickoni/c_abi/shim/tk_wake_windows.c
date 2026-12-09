/* tk_wake_windows.c — kernel park/wake for an idle stem tile via a named
   auto-reset event per wake object.  See tk_wake.h.

   WaitOnAddress only works between threads of one process, so Windows
   cannot wait on the shared seq word the way Linux (futex) and macOS
   (os_sync SHARED) do.  Instead each wake object gets a named auto-reset
   event, e.g. "<wksp>.wake.<tile_id>", in the same session namespace
   fd_shmem_windows.c uses for the workspace's named file mapping
   (CreateFileMappingA with a raw name).  The workspace is created
   exclusively, so the event name is unique per run (plan, "Windows: a
   named auto-reset event per tile").

   seq is still bumped by the producer, so the protocol, the counters and
   the tests are the same on every OS; the event only replaces the
   kernel's compare-and-sleep step.  An auto-reset event stays signalled
   until one wait consumes it, so a SetEvent that lands just before the
   wait is remembered and the wait returns at once; a leftover signal
   causes one harmless extra wake-up.

   Compile-checked for Windows targets; it has not been run on Windows. */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <stddef.h>

#include "tk_wake.h"

uint64_t tk_wake_size( void )      { return (uint64_t)sizeof(tk_wake_t); }
uint64_t tk_wake_seq_offset( void ){ return (uint64_t)offsetof(tk_wake_t, seq); }
void     tk_wake_fence( void )     { __atomic_thread_fence( __ATOMIC_SEQ_CST ); }

int
tk_wake_join( tk_wake_join_t * j, tk_wake_t * wake, char const * event_name ) {
    j->wake = wake;
    if( !event_name ) { j->event = NULL; return -1; }
    /* CreateEventA creates the event or opens the existing one, so
       start-up order does not matter.  Auto-reset (FALSE), initially
       non-signalled (FALSE), named in the session namespace. */
    HANDLE h = CreateEventA( NULL, FALSE, FALSE, event_name );
    if( !h ) { j->event = NULL; return -1; }
    j->event = (void *)(uintptr_t)h;
    return 0;
}

void
tk_wake_leave( tk_wake_join_t * j ) {
    if( j->event ) CloseHandle( (HANDLE)(uintptr_t)j->event );
    j->wake  = NULL;
    j->event = NULL;
}

int
tk_wake_park( tk_wake_join_t * self, uint32_t seen_seq, long timeout_ns ) {
    tk_wake_t * w = self->wake;
    (void)seen_seq;   /* the event, not the seq word, is the wake mechanism */

    __atomic_fetch_add( &w->park_cnt, 1UL, __ATOMIC_RELAXED );

    HANDLE h = (HANDLE)(uintptr_t)self->event;
    if( !h ) return TK_WAKE_ERROR;

    /* WaitForSingleObject takes milliseconds; the timeout rounds up to the
       system timer tick (about 16 ms), still inside the 100 ms stale
       threshold.  A non-positive timeout waits indefinitely (the stem loop
       always passes the 10 ms park timeout). */
    DWORD const timeout_ms = ( timeout_ns > 0 )
        ? (DWORD)( (uint64_t)timeout_ns / 1000000UL )
        : INFINITE;

    DWORD const rc = WaitForSingleObject( h, timeout_ms );
    if( rc==WAIT_OBJECT_0 ) {
        /* Signalled by a producer (or HALT), or a signal left from before
           the wait.  The auto-reset event is consumed here. */
        __atomic_fetch_add( &w->rung_cnt, 1UL, __ATOMIC_RELAXED );
        return TK_WAKE_WOKEN;
    }
    if( rc==WAIT_TIMEOUT ) {
        __atomic_fetch_add( &w->timeout_cnt, 1UL, __ATOMIC_RELAXED );
        return TK_WAKE_TIMEOUT;
    }
    /* WAIT_FAILED / WAIT_ABANDONED: the wait could not be performed.  The
       caller falls back to its bounded backoff. */
    return TK_WAKE_ERROR;
}

void
tk_wake_ring( tk_wake_join_t * other ) {
    tk_wake_t * w = other->wake;

    /* Only touch the seq word and the event when the owner is actually
       parked, so a busy owner's cache line stays clean (plan, "Why seq and
       sleeping share a line").  The producer's own fence (decision D3) plus
       the owner's post-fence input re-check make a skipped bump safe. */
    if( __atomic_load_n( &w->sleeping, __ATOMIC_ACQUIRE ) ) {
        /* Bump seq so the protocol and the counters match the other OSes,
           then signal the event.  An auto-reset event stays signalled until
           one wait consumes it, so a signal that lands just before the wait
           is remembered. */
        __atomic_fetch_add( &w->seq, 1U, __ATOMIC_SEQ_CST );
        __atomic_thread_fence( __ATOMIC_SEQ_CST );
        HANDLE h = (HANDLE)(uintptr_t)other->event;
        if( h ) (void)SetEvent( h );
    }
}