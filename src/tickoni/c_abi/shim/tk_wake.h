/* tk_wake.h — kernel park/wake for an idle stem tile.

   An idle tile blocks in the kernel on a word in shared memory until a
   producer wakes it, instead of waking on a timer to check (plan
   doc/execution/plans/stem-idle-park-wake.md).  A producer that publishes
   to a parked tile bumps the wake object's seq and rings it; the wake-up
   carries no data, it only means "go and look".  Fragments still travel
   only through the tango mcache/dcache, and after every wake-up the tile
   polls its inputs exactly as it does today.

   One tk_wake_t object lives in the app workspace per tile, created by
   topo_build next to the tile's cnc (Task 4).  This header has no
   Firedancer dependency, so the three per-OS implementations and the unit
   test can be built and checked on their own:

     tk_wake_linux.c    a shared futex on &w->seq (no FUTEX_PRIVATE_FLAG, so
                        the kernel identifies the wait by the shared page,
                        not the process's virtual address).
     tk_wake_macos.c    os_sync_wait_on_address_with_timeout /
                        os_sync_wake_by_address_any with the SHARED flag,
                        weak-linked so macOS older than 14.4 falls back to
                        the caller's bounded backoff (decision D2).
     tk_wake_windows.c  a named auto-reset event per wake object
                        (WaitOnAddress only works between threads of one
                        process); seq is still bumped so the protocol and
                        the tests are the same on every OS.

   Correctness never depends on the wake-up.  A missed signal, a spurious
   wake-up, an interrupted wait or a producer that dies mid-signal costs at
   most one park timeout, and never a fragment.  The caller (fd_stem) owns
   the seq/sleeping handshake and the timeout; this helper only provides
   the cross-process kernel wait and wake. */
#ifndef __TK_WAKE_H__
#define __TK_WAKE_H__

#include <stdint.h>

/* One wake object per tile, 128-byte aligned.

   seq and sleeping share the first cache line: under load the owner never
   writes sleeping and producers only read it, so the line stays clean in
   every cache.  The counters sit on their own cache line so the owner's
   increments never disturb the producers; tests and diagnostics read them
   as health evidence.

   seq is the 32-bit word the kernel waits on (futex and os_sync both use
   a 4-byte word here).  sleeping is 1 while the owner is parked. */
typedef struct tk_wake {
    uint32_t seq;             /* bumped by whoever wakes the tile */
    uint32_t sleeping;        /* 1 while the owner is parked */
    uint8_t  _pad[ 120 ];     /* pad the first cache line to 128 bytes */
    uint64_t park_cnt;        /* times the owner parked (owner only) */
    uint64_t rung_cnt;        /* wake-ups caused by a producer or HALT */
    uint64_t timeout_cnt;     /* wake-ups caused by the timeout */
} tk_wake_t;

/* The first cache line is 128 bytes; the whole object is padded to a
   multiple of it so fd_wksp can place it on a 128-byte boundary. */
#define TK_WAKE_ALIGN (128UL)

/* Per-process join state for one wake object.

   On Linux and macOS the join is just the pointer to the shared object;
   the kernel wait identifies it by the shared page.  On Windows the join
   also owns the named auto-reset event handle, which belongs to this
   process and so lives here, not in shared memory. */
typedef struct tk_wake_join {
    tk_wake_t * wake;         /* the shared wake object (local address) */
    void *      event;        /* Windows: named auto-reset event HANDLE; NULL elsewhere */
} tk_wake_join_t;

/* Binds this process's join state to a shared wake object.

   wake is the local address of the tk_wake_t in the shared workspace.
   event_name is the named auto-reset event to create or open on Windows
   (e.g. "<wksp>.wake.<tile_id>"); it is ignored on Linux and macOS and
   may be NULL there.  Start-up order does not matter: CreateEventA
   creates the event or opens the existing one.

   Returns 0 on success, -1 on failure (Windows: the event could not be
   created or opened). */
int tk_wake_join( tk_wake_join_t * j, tk_wake_t * wake, char const * event_name );

/* Releases the join state.  Idempotent.  On Windows this closes the
   event handle if this process owns it; the handle is otherwise closed
   when the process exits. */
void tk_wake_leave( tk_wake_join_t * j );

/* Consumer: block until w->seq differs from seen_seq, a ring arrives, or
   timeout_ns elapses.  Returns the reason:

     TK_WAKE_WOKEN    a producer (or HALT) rang the object
     TK_WAKE_TIMEOUT  the timeout elapsed
     TK_WAKE_CHANGED  w->seq already differed from seen_seq on entry
     TK_WAKE_ERROR    the wait could not be performed (treat as a
                      wake-up: poll the inputs)

   timeout_ns <= 0 means wait indefinitely (not used by the stem loop,
   which always passes the 10 ms park timeout).  On macOS older than 14.4
   (decision D2) this returns TK_WAKE_ERROR so the caller falls back to
   its bounded backoff. */
enum {
    TK_WAKE_WOKEN   =  0,
    TK_WAKE_TIMEOUT =  1,
    TK_WAKE_CHANGED =  2,
    TK_WAKE_ERROR   = -1
};

int tk_wake_park( tk_wake_join_t * self, uint32_t seen_seq, long timeout_ns );

/* Producer and supervisor: wake the owner if it is parked.  Bumps
   w->seq and rings the object.  Safe to call when nobody is parked (the
   ring is a no-op); the seq bump is what the consumer's next wait
   compares against. */
void tk_wake_ring( tk_wake_join_t * other );

/* Full memory fence, for producers that cannot express one themselves (the
   Zig supervisor and link producer): the producer side of the handshake is
   publish (or HALT), this fence, then tk_wake_ring for each consumer, so a
   consumer that marked itself parked before the fence is rung and one that
   marks itself after it sees the fragment (or HALT) in its re-check.  C
   callers use __atomic_thread_fence( __ATOMIC_SEQ_CST ) directly. */
void tk_wake_fence( void );

/* sizeof(tk_wake_t) and the offset of seq, for tests that restate the
   layout (mirrors tk_os_stats_size). */
uint64_t tk_wake_size( void );
uint64_t tk_wake_seq_offset( void );

#endif /* __TK_WAKE_H__ */