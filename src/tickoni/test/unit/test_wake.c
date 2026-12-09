/* test_wake.c — tk_wake primitive: the kernel park/wake handshake an
   idle stem tile blocks on (plan doc/execution/plans/stem-idle-park-wake.md,
   Task 2 unit tests).

   Two parties share one wake object: an owner thread that parks and a
   producer that rings.  The caller owns the seq/sleeping handshake exactly
   as fd_stem will: sleeping is set to 1 before the park and cleared after,
   and tk_wake_ring only bumps seq while sleeping is set.

   Cases (plan, "Unit tests"):
     1. a wake-up reaches a parked waiter (owner thread + producer thread);
     2. a seq that has already changed returns at once (TK_WAKE_CHANGED);
     3. the timeout returns (TK_WAKE_TIMEOUT, counters, elapsed >= timeout);
     4. on Windows, a signal sent before the wait is not lost (the
        auto-reset event stays signalled until one wait consumes it).

   The implementation under test is included directly, the convention every
   other C unit test here uses (see test_tkpoly_during_frag.c and
   siblings).  The wake object lives in one shared mapping, as the real
   tiles' workspace does; on POSIX that is a MAP_SHARED anonymous mapping,
   on Windows a VirtualAlloc region (threads of one process share the
   address space; the named event is the Windows wake mechanism).

   Linkage: libc only, no Firedancer libraries (tk_wake.h has no Firedancer
   dependency).  POSIX threads come from pthread (folded into glibc since
   2.34); Windows threads from the kernel32 CreateThread the shim already
   links. */

#if defined( _WIN32 )
# include "tk_wake_windows.c"
#elif defined( __APPLE__ )
# include "tk_wake_macos.c"
#else
# include "tk_wake_linux.c"
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined( _WIN32 )
  /* windows.h already came in through tk_wake_windows.c. */
  #define TK_TEST_SLEEP_MS( ms ) Sleep( (DWORD)(ms) )
#else
  # include <pthread.h>
  # include <sys/mman.h>
  # include <time.h>
  # define TK_TEST_SLEEP_MS( ms ) \
      do { struct timespec const ts = { (ms)/1000, ((ms)%1000)*1000000L }; \
           (void)nanosleep( &ts, NULL ); } while( 0 )
#endif

/* The settle sleep before ringing: long enough that the owner thread is
   certainly blocked in the kernel wait, short enough to keep the test
   quick.  100 ms dwarfs any thread-start latency on a loaded CI box. */
#define TK_WAKE_SETTLE_MS  100

/* The owner's park timeout.  Generous: a healthy wake-up returns in
   microseconds, so this only bounds how long a genuinely lost wake-up
   takes to fail the test (it fails as TK_WAKE_TIMEOUT, never hangs). */
#define TK_WAKE_PARK_TIMEOUT_NS  ( 2L * 1000L * 1000L * 1000L )

/* One short timeout, long enough to measure but quick to sit through. */
#define TK_WAKE_SHORT_TIMEOUT_NS  ( 50L * 1000L * 1000L )

static int failed = 0;

#define TK_WAKE_CHECK( cond, ... )                                    \
    do {                                                              \
        if( !(cond) ) {                                               \
            printf( "FAIL: %s:%d: ", __FILE__, __LINE__ );            \
            printf( __VA_ARGS__ );                                    \
            printf( "\n" );                                           \
            failed = 1;                                               \
        }                                                             \
    } while( 0 )

/* Monotonic milliseconds for the elapsed-time bound. */
static unsigned long long
now_ms( void ) {
#if defined( _WIN32 )
    static LARGE_INTEGER freq;
    LARGE_INTEGER t;
    QueryPerformanceCounter( &t );
    if( freq.QuadPart == 0 ) QueryPerformanceFrequency( &freq );
    if( freq.QuadPart == 0 ) return 0;
    return (unsigned long long)( (t.QuadPart * 1000ULL) / freq.QuadPart );
#else
    struct timespec ts;
    clock_gettime( CLOCK_MONOTONIC, &ts );
    return (unsigned long long)ts.tv_sec * 1000ULL
         + (unsigned long long)( ts.tv_nsec / 1000000L );
#endif
}

/* Allocate the shared wake object.  Both mapping kinds are zero-filled,
   so seq, sleeping and the counters start clean.  Page alignment covers
   TK_WAKE_ALIGN (128) and the 4-byte alignment futex and os_sync require
   of the seq word. */
static tk_wake_t *
wake_alloc( void ) {
#if defined( _WIN32 )
    void * p = VirtualAlloc( NULL, (SIZE_T)tk_wake_size(),
                             MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE );
    if( !p ) { printf( "FAIL: VirtualAlloc\n" ); failed = 1; return NULL; }
#else
    void * p = mmap( NULL, (size_t)tk_wake_size(), PROT_READ | PROT_WRITE,
                     MAP_SHARED | MAP_ANONYMOUS, -1, 0 );
    if( p == MAP_FAILED ) { printf( "FAIL: mmap\n" ); failed = 1; return NULL; }
#endif
    return (tk_wake_t *)p;
}

static void
wake_free( tk_wake_t * w ) {
#if defined( _WIN32 )
    (void)VirtualFree( w, 0, MEM_RELEASE );
#else
    (void)munmap( w, (size_t)tk_wake_size() );
#endif
}

/* ------------------------------------------------------------------ */
/* Case 1: a wake-up reaches a parked waiter.                         */

static tk_wake_t *       g_w1;
static tk_wake_join_t    g_w1_producer;
static volatile int      g_w1_owner_ready = 0;   /* set just before park */
static int               g_w1_owner_result = -99;

#if defined( _WIN32 )
static DWORD WINAPI
owner_thread( LPVOID arg ) {
    (void)arg;
    tk_wake_join_t owner;
    if( tk_wake_join( &owner, g_w1, "tickoni.test_wake.case1" ) != 0 ) {
        g_w1_owner_result = TK_WAKE_ERROR;
        return 1;
    }
    /* The owner's side of the handshake: park flag set, then wait. */
    __atomic_store_n( &g_w1->sleeping, 1U, __ATOMIC_RELEASE );
    __atomic_store_n( &g_w1_owner_ready, 1, __ATOMIC_RELEASE );
    g_w1_owner_result = tk_wake_park( &owner, 0U, TK_WAKE_PARK_TIMEOUT_NS );
    __atomic_store_n( &g_w1->sleeping, 0U, __ATOMIC_RELEASE );
    tk_wake_leave( &owner );
    return 0;
}
#else
static void *
owner_thread( void * arg ) {
    (void)arg;
    tk_wake_join_t owner;
    if( tk_wake_join( &owner, g_w1, NULL ) != 0 ) {
        g_w1_owner_result = TK_WAKE_ERROR;
        return (void *)1;
    }
    __atomic_store_n( &g_w1->sleeping, 1U, __ATOMIC_RELEASE );
    __atomic_store_n( &g_w1_owner_ready, 1, __ATOMIC_RELEASE );
    g_w1_owner_result = tk_wake_park( &owner, 0U, TK_WAKE_PARK_TIMEOUT_NS );
    __atomic_store_n( &g_w1->sleeping, 0U, __ATOMIC_RELEASE );
    tk_wake_leave( &owner );
    return NULL;
}
#endif

static void
test_wakeup_reaches_parked_waiter( void ) {
    g_w1 = wake_alloc();
    if( !g_w1 ) return;

    if( tk_wake_join( &g_w1_producer, g_w1, "tickoni.test_wake.case1" ) != 0 ) {
        printf( "FAIL: case 1 producer join\n" );
        failed = 1;
        wake_free( g_w1 );
        return;
    }

#if defined( _WIN32 )
    HANDLE th = CreateThread( NULL, 0, owner_thread, NULL, 0, NULL );
    if( !th ) { printf( "FAIL: case 1 CreateThread\n" ); failed = 1; }
#else
    pthread_t th;
    int th_started = 0;
    if( pthread_create( &th, NULL, owner_thread, NULL ) == 0 ) th_started = 1;
    else { printf( "FAIL: case 1 pthread_create\n" ); failed = 1; }
#endif

    /* Wait for the owner to announce it is about to park, then let it
       settle into the kernel wait before ringing. */
    unsigned long long const deadline = now_ms() + 2000;
    while( !__atomic_load_n( &g_w1_owner_ready, __ATOMIC_ACQUIRE ) ) {
        if( now_ms() > deadline ) {
            printf( "FAIL: case 1 owner never became ready\n" );
            failed = 1;
            break;
        }
        TK_TEST_SLEEP_MS( 1 );
    }
    TK_TEST_SLEEP_MS( TK_WAKE_SETTLE_MS );

    tk_wake_ring( &g_w1_producer );

    /* Always reap the owner: its park is bounded by the 2 s timeout, so
       the thread exits even if the wake-up was lost, and freeing g_w1
       under a still-running owner would be a use-after-free. */
#if defined( _WIN32 )
    if( th ) { (void)WaitForSingleObject( th, 5000 ); (void)CloseHandle( th ); }
#else
    if( th_started ) (void)pthread_join( th, NULL );
#endif

    TK_WAKE_CHECK( g_w1_owner_result == TK_WAKE_WOKEN,
                   "case 1: parked waiter got %d, expected TK_WAKE_WOKEN (%d)",
                   g_w1_owner_result, TK_WAKE_WOKEN );
    TK_WAKE_CHECK( __atomic_load_n( &g_w1->park_cnt, __ATOMIC_RELAXED ) == 1,
                   "case 1: park_cnt=%llu, expected 1",
                   (unsigned long long)__atomic_load_n( &g_w1->park_cnt, __ATOMIC_RELAXED ) );
    TK_WAKE_CHECK( __atomic_load_n( &g_w1->rung_cnt, __ATOMIC_RELAXED ) == 1,
                   "case 1: rung_cnt=%llu, expected 1",
                   (unsigned long long)__atomic_load_n( &g_w1->rung_cnt, __ATOMIC_RELAXED ) );
    TK_WAKE_CHECK( __atomic_load_n( &g_w1->seq, __ATOMIC_RELAXED ) == 1,
                   "case 1: seq=%u, expected 1 (the ring bumped it)",
                   __atomic_load_n( &g_w1->seq, __ATOMIC_RELAXED ) );

    tk_wake_leave( &g_w1_producer );
    wake_free( g_w1 );
    g_w1 = NULL;
}

/* ------------------------------------------------------------------ */
/* Case 2: a seq that has already changed returns at once.            */
/*                                                                     */
/* The return code is per-OS: the Linux futex reports the already-      */
/* changed word as EAGAIN (TK_WAKE_CHANGED), while os_sync on macOS     */
/* returns success for "woken" and "already different" alike (its       */
/* header documents both as a successful return), and the Windows       */
/* event was signalled by the ring before the wait (TK_WAKE_WOKEN).     */
/* The cross-OS invariant this case proves is the one that matters:     */
/* park returns at once, counts the ring (only a ring bumps seq, so     */
/* rung_cnt advances on every OS), and never counts a timeout.          */

static void
test_changed_seq_returns_at_once( void ) {
    tk_wake_t * w = wake_alloc();
    if( !w ) return;

    tk_wake_join_t j;
    if( tk_wake_join( &j, w, "tickoni.test_wake.case2" ) != 0 ) {
        printf( "FAIL: case 2 join\n" ); failed = 1;
        wake_free( w );
        return;
    }

    /* A ring landed before the owner waited: sleeping is set, so the
       ring bumps seq and the owner's wait sees the changed word. */
    __atomic_store_n( &w->sleeping, 1U, __ATOMIC_RELEASE );
    tk_wake_ring( &j );
    TK_WAKE_CHECK( __atomic_load_n( &w->seq, __ATOMIC_RELAXED ) == 1,
                   "case 2: seq=%u after ring, expected 1",
                   __atomic_load_n( &w->seq, __ATOMIC_RELAXED ) );

    unsigned long long const t0 = now_ms();
    int const r = tk_wake_park( &j, 0U, TK_WAKE_SHORT_TIMEOUT_NS );
    unsigned long long const elapsed = now_ms() - t0;

# if defined( __linux__ )
    TK_WAKE_CHECK( r == TK_WAKE_CHANGED,
                   "case 2: park returned %d, expected TK_WAKE_CHANGED (%d)",
                   r, TK_WAKE_CHANGED );
# else
    /* macOS: os_sync returns success for the already-changed word;
       Windows: the ring's SetEvent is consumed by this wait. */
    TK_WAKE_CHECK( r == TK_WAKE_WOKEN,
                   "case 2: park returned %d, expected TK_WAKE_WOKEN (%d)",
                   r, TK_WAKE_WOKEN );
# endif
    TK_WAKE_CHECK( __atomic_load_n( &w->rung_cnt, __ATOMIC_RELAXED ) == 1,
                   "case 2: rung_cnt=%llu, expected 1",
                   (unsigned long long)__atomic_load_n( &w->rung_cnt, __ATOMIC_RELAXED ) );
    TK_WAKE_CHECK( elapsed < 40,
                   "case 2: park took %llu ms, expected to return at once",
                   elapsed );
    TK_WAKE_CHECK( __atomic_load_n( &w->timeout_cnt, __ATOMIC_RELAXED ) == 0,
                   "case 2: timeout_cnt=%llu, expected 0",
                   (unsigned long long)__atomic_load_n( &w->timeout_cnt, __ATOMIC_RELAXED ) );

    tk_wake_leave( &j );
    wake_free( w );
}

/* ------------------------------------------------------------------ */
/* Case 3: the timeout returns.                                       */

static void
test_timeout_returns( void ) {
    tk_wake_t * w = wake_alloc();
    if( !w ) return;

    tk_wake_join_t j;
    if( tk_wake_join( &j, w, "tickoni.test_wake.case3" ) != 0 ) {
        printf( "FAIL: case 3 join\n" ); failed = 1;
        wake_free( w );
        return;
    }

    __atomic_store_n( &w->sleeping, 1U, __ATOMIC_RELEASE );

    unsigned long long const t0 = now_ms();
    int const r = tk_wake_park( &j, 0U, TK_WAKE_SHORT_TIMEOUT_NS );
    unsigned long long const elapsed = now_ms() - t0;

    TK_WAKE_CHECK( r == TK_WAKE_TIMEOUT,
                   "case 3: park returned %d, expected TK_WAKE_TIMEOUT (%d)",
                   r, TK_WAKE_TIMEOUT );
    TK_WAKE_CHECK( elapsed + 5 >= 50,
                   "case 3: park returned after %llu ms, expected >= ~50 ms",
                   elapsed );
    TK_WAKE_CHECK( __atomic_load_n( &w->park_cnt, __ATOMIC_RELAXED ) == 1,
                   "case 3: park_cnt=%llu, expected 1",
                   (unsigned long long)__atomic_load_n( &w->park_cnt, __ATOMIC_RELAXED ) );
    TK_WAKE_CHECK( __atomic_load_n( &w->timeout_cnt, __ATOMIC_RELAXED ) == 1,
                   "case 3: timeout_cnt=%llu, expected 1",
                   (unsigned long long)__atomic_load_n( &w->timeout_cnt, __ATOMIC_RELAXED ) );
    TK_WAKE_CHECK( __atomic_load_n( &w->rung_cnt, __ATOMIC_RELAXED ) == 0,
                   "case 3: rung_cnt=%llu, expected 0",
                   (unsigned long long)__atomic_load_n( &w->rung_cnt, __ATOMIC_RELAXED ) );

    tk_wake_leave( &j );
    wake_free( w );
}

/* ------------------------------------------------------------------ */
/* Case 4: on Windows, a signal sent before the wait is not lost.     */
/*                                                                     */
/* The auto-reset event stays signalled until one wait consumes it,    */
/* so a ring that lands just before the park is remembered.  On POSIX  */
/* the same "ring before wait" ordering is case 2 (the seq word        */
/* carries the memory), so this case is Windows-only per the plan.     */

#if defined( _WIN32 )
static void
test_signal_before_wait_not_lost( void ) {
    tk_wake_t * w = wake_alloc();
    if( !w ) return;

    tk_wake_join_t j;
    if( tk_wake_join( &j, w, "tickoni.test_wake.case4" ) != 0 ) {
        printf( "FAIL: case 4 join\n" ); failed = 1;
        wake_free( w );
        return;
    }

    __atomic_store_n( &w->sleeping, 1U, __ATOMIC_RELEASE );
    tk_wake_ring( &j );           /* SetEvent lands before the wait */

    int const r = tk_wake_park( &j, 0U, TK_WAKE_SHORT_TIMEOUT_NS );
    TK_WAKE_CHECK( r == TK_WAKE_WOKEN,
                   "case 4: park returned %d, expected TK_WAKE_WOKEN (signal remembered)",
                   r );

    /* The wait consumed the signal: a second park must time out, not
       return at once from a leftover signal. */
    int const r2 = tk_wake_park( &j, 0U, TK_WAKE_SHORT_TIMEOUT_NS );
    TK_WAKE_CHECK( r2 == TK_WAKE_TIMEOUT,
                   "case 4: second park returned %d, expected TK_WAKE_TIMEOUT (auto-reset consumed)",
                   r2 );

    tk_wake_leave( &j );
    wake_free( w );
}
#endif

int
main( void ) {
    test_wakeup_reaches_parked_waiter();
    test_changed_seq_returns_at_once();
    test_timeout_returns();
#if defined( _WIN32 )
    test_signal_before_wait_not_lost();
#endif

    if( failed ) {
        printf( "tk_wake test: FAILED\n" );
        return 1;
    }
    printf( "tk_wake test: PASSED\n" );
    return 0;
}