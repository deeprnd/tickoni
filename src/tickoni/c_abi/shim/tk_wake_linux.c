/* tk_wake_linux.c — kernel park/wake for an idle stem tile via a shared
   futex.  See tk_wake.h.

   The wait is a raw futex on &w->seq with no FUTEX_PRIVATE_FLAG, so the
   kernel identifies the wait by the shared page itself, not by this
   process's virtual address.  Tiles that map the workspace at different
   addresses therefore wait on the same word.  The wake is FUTEX_WAKE on
   the same word.  This mirrors the raw-syscall convention of
   tk_os_stats_linux.c (syscall( SYS_... ) with <sys/syscall.h>).

   A future per-tile seccomp policy (postponed; see
   doc/knowledge/platform-tiers.md) must allow futex on every tile. */

#define _GNU_SOURCE

#include "tk_wake.h"

#include <errno.h>
#include <linux/futex.h>
#include <stddef.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

uint64_t tk_wake_size( void )      { return (uint64_t)sizeof(tk_wake_t); }
uint64_t tk_wake_seq_offset( void ){ return (uint64_t)offsetof(tk_wake_t, seq); }
void     tk_wake_fence( void )     { __atomic_thread_fence( __ATOMIC_SEQ_CST ); }

/* Cross-process futex: no FUTEX_PRIVATE_FLAG.  Returns the raw syscall
   result (0 on success, -1 with errno set on failure). */
static long
futex( uint32_t * addr, int op, uint32_t val, struct timespec const * ts ) {
    return syscall( SYS_futex, addr, op, val, ts, NULL, 0 );
}

int
tk_wake_join( tk_wake_join_t * j, tk_wake_t * wake, char const * event_name ) {
    (void)event_name;                 /* Linux: the futex needs no name */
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

    struct timespec ts;
    struct timespec const * pts = NULL;
    if( timeout_ns > 0 ) {
        ts.tv_sec  =  (time_t)( timeout_ns / 1000000000L );
        ts.tv_nsec =  (long)( timeout_ns % 1000000000L );
        pts = &ts;
    }

    /* The kernel compares *addr to seen_seq and sleeps as one step; if the
       value already differs it returns EAGAIN without sleeping. */
    long r = futex( &w->seq, FUTEX_WAIT, seen_seq, pts );

    if( r==0 ) {
        /* Woken by a producer (or HALT) rang the object. */
        __atomic_fetch_add( &w->rung_cnt, 1UL, __ATOMIC_RELAXED );
        return TK_WAKE_WOKEN;
    }

    int const err = errno;
    if( err==ETIMEDOUT ) {
        __atomic_fetch_add( &w->timeout_cnt, 1UL, __ATOMIC_RELAXED );
        return TK_WAKE_TIMEOUT;
    }
    if( err==EAGAIN ) {
        /* *seq already differed from seen_seq: a ring landed between the
           caller's load and this wait.  Not a lost wake-up, and only a ring
           bumps seq, so it counts as one (as on macOS). */
        __atomic_fetch_add( &w->rung_cnt, 1UL, __ATOMIC_RELAXED );
        return TK_WAKE_CHANGED;
    }
    if( err==EINTR ) {
        /* A signal interrupted the wait.  Treat as a wake-up: the caller
           polls its inputs, so correctness never depends on this. */
        return TK_WAKE_WOKEN;
    }

    /* ENOSYS, EINVAL, EFAULT, ... : the wait could not be performed.  The
       caller falls back to its bounded backoff. */
    return TK_WAKE_ERROR;
}

void
tk_wake_ring( tk_wake_join_t * other ) {
    tk_wake_t * w = other->wake;

    /* Only touch the seq word when the owner is actually parked.  Under
       load the owner is busy (sleeping==0) and never parks, so skipping
       the bump keeps the seq/sleeping cache line clean in every producer's
       cache (plan, "Why seq and sleeping share a line").  The producer's
       own fence (one per publishing iteration, decision D3) plus the
       owner's post-fence input re-check are what make a skipped bump
       safe: the owner still sees the fragment it is about to poll. */
    if( __atomic_load_n( &w->sleeping, __ATOMIC_ACQUIRE ) ) {
        /* Bump seq so a consumer that is about to wait sees the new value
           and returns at once, then wake anyone already parked. */
        __atomic_fetch_add( &w->seq, 1U, __ATOMIC_SEQ_CST );
        __atomic_thread_fence( __ATOMIC_SEQ_CST );
        (void)futex( &w->seq, FUTEX_WAKE, 1U, NULL );
    }
}