/* tk_wake_macos.c — kernel park/wake for an idle stem tile via Darwin's
   os_sync_wait_on_address family.  See tk_wake.h.

   The wait is os_sync_wait_on_address_with_timeout on &w->seq with the
   SHARED flag, so the kernel identifies the wait by the shared page and
   tiles that map the workspace at different addresses wait on the same
   word.  The wake is os_sync_wake_by_address_any with the matching
   SHARED flag (plan, "macOS: os_sync_wait_on_address").

   Decision D2: these APIs are public only since macOS 14.4.  They are
   declared here as weak imports (the system header cannot be included:
   its __API_AVAILABLE(macos(14.4)) attributes would fail the build on an
   older deployment target and block weak linkage).  On a system where
   the symbols are missing the weak pointers are NULL and tk_wake_park
   returns TK_WAKE_ERROR, so the caller (fd_stem) falls back to today's
   bounded backoff.  CI (macOS 15 and 26) runs the park path. */

#include "tk_wake.h"

#include <errno.h>
#include <stddef.h>

/* os_sync_wait_on_address family, declared weak so macOS older than 14.4
   links and runs (the pointers are NULL there).  Signatures and the
   flag/clock values mirror <os/os_sync_wait_on_address.h> and
   <os/clock.h> from the macOS SDK; they are restated here because the
   system header's availability attributes cannot be used under D2. */
#define TK_OS_SYNC_WAIT_SHARED   ((uint32_t)0x00000001U)
#define TK_OS_SYNC_WAKE_SHARED   ((uint32_t)0x00000001U)
#define TK_OS_CLOCK_MACH_ABSOLUTE_TIME ((uint32_t)32U)

__attribute__((weak_import)) extern int
os_sync_wait_on_address_with_timeout( void * addr, uint64_t value, size_t size,
                                      uint32_t flags, uint32_t clockid,
                                      uint64_t timeout_ns );
__attribute__((weak_import)) extern int
os_sync_wake_by_address_any( void * addr, size_t size, uint32_t flags );

uint64_t tk_wake_size( void )      { return (uint64_t)sizeof(tk_wake_t); }
uint64_t tk_wake_seq_offset( void ){ return (uint64_t)offsetof(tk_wake_t, seq); }
void     tk_wake_fence( void )     { __atomic_thread_fence( __ATOMIC_SEQ_CST ); }

int
tk_wake_join( tk_wake_join_t * j, tk_wake_t * wake, char const * event_name ) {
    (void)event_name;                 /* macOS: os_sync needs no name */
    j->wake  = wake;
    j->event = NULL;
    return 0;
}

void
tk_wake_leave( tk_wake_join_t * j ) {
    j->wake  = NULL;
    j->event = NULL;
}

int
tk_wake_park( tk_wake_join_t * self, uint32_t seen_seq, long timeout_ns ) {
    tk_wake_t * w = self->wake;

    __atomic_fetch_add( &w->park_cnt, 1UL, __ATOMIC_RELAXED );

    /* macOS older than 14.4 (decision D2): the API is absent, so the
       caller falls back to its bounded backoff. */
    if( os_sync_wait_on_address_with_timeout == NULL ) return TK_WAKE_ERROR;

    if( timeout_ns <= 0 ) {
        /* The stem loop always passes the 10 ms park timeout; an
           unbounded wait is not used and os_sync rejects timeout 0. */
        return TK_WAKE_ERROR;
    }

    /* The kernel compares *addr to seen_seq and blocks as one step; if
       the value already differs it returns without blocking. */
    int r = os_sync_wait_on_address_with_timeout( &w->seq, (uint64_t)seen_seq, 4U,
                                                  TK_OS_SYNC_WAIT_SHARED,
                                                  TK_OS_CLOCK_MACH_ABSOLUTE_TIME,
                                                  (uint64_t)timeout_ns );
    if( r >= 0 ) {
        /* Woken by a producer (or HALT), or the value already changed. */
        __atomic_fetch_add( &w->rung_cnt, 1UL, __ATOMIC_RELAXED );
        return TK_WAKE_WOKEN;
    }

    int const err = errno;
    if( err==ETIMEDOUT ) {
        __atomic_fetch_add( &w->timeout_cnt, 1UL, __ATOMIC_RELAXED );
        return TK_WAKE_TIMEOUT;
    }
    if( err==EINTR || err==EFAULT ) {
        /* A signal or a transient copyin failure.  Treat as a wake-up:
           the caller polls its inputs, so correctness never depends on
           this. */
        return TK_WAKE_WOKEN;
    }

    /* EINVAL (bad flags/size/clock, or inconsistent kernel state),
       ENOMEM, ... : the wait could not be performed.  The caller falls
       back to its bounded backoff. */
    return TK_WAKE_ERROR;
}

void
tk_wake_ring( tk_wake_join_t * other ) {
    tk_wake_t * w = other->wake;

    /* Only touch the seq word when the owner is actually parked, so a
       busy owner's cache line stays clean (plan, "Why seq and sleeping
       share a line").  The producer's own fence (decision D3) plus the
       owner's post-fence input re-check make a skipped bump safe. */
    if( __atomic_load_n( &w->sleeping, __ATOMIC_ACQUIRE ) ) {
        /* Bump seq so a consumer that is about to wait sees the new value
           and returns at once, then wake anyone already parked. */
        __atomic_fetch_add( &w->seq, 1U, __ATOMIC_SEQ_CST );
        __atomic_thread_fence( __ATOMIC_SEQ_CST );
        if( os_sync_wake_by_address_any != NULL )
            (void)os_sync_wake_by_address_any( &w->seq, 4U, TK_OS_SYNC_WAKE_SHARED );
    }
}