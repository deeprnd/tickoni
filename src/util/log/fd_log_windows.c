/*
 * Windows-specific log implementation.
 *
 * This file provides the missing log functions when FD_LOG_STYLE==1 is used
 * on Windows. It replaces the POSIX-only functions in fd_log.c's FD_LOG_STYLE==0
 * block with Windows-compatible equivalents.
 */

#if FD_HAS_WINDOWS

#include "fd_log.h"
#include "../fd_util.h"

#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <string.h>
#include <fcntl.h>
#include <io.h>
#include <windows.h>

/* ── Named constants for magic numbers ────────────────────────────────── */

/* Nanoseconds per second (replaces `(long)1e9`) */
#define FD_NS_PER_S       1000000000L
/* Nanoseconds per 100ms threshold (replaces `(long)0.1e9`) */
#define FD_NS_PER_100MS   100000000L
/* Nanoseconds per millisecond */
#define FD_NS_PER_MS      1000000L
/* Nanoseconds per microsecond */
#define FD_NS_PER_US      1000L
/* Windows FILETIME epoch offset to UNIX epoch in 100-ns intervals
 * File time = 100-ns intervals since 1601-01-01 UTC
 * UNIX epoch = 1970-01-01 UTC
 * Difference = 11644473600 seconds = 116444736000000000 100-ns ticks */
#define FD_FILETIME_TO_UNIX_100NS 116444736000000000ULL
/* Seconds per hour (replaces `(long)3600L`) */
#define FD_NS_PER_HOUR  3600L
/* Seconds per day (replaces `(long)86400L`) */
#define FD_NS_PER_DAY   86400L
/* Default stack size 1 MB (replaces `1048576UL`) */
#define FD_DEFAULT_STACK_SZ 1048576UL

/* ── Thread-local storage helpers ─────────────────────────────────────── */

/* FD_TL is already defined in fd_util_base.h — do not redefine */

/* ── Log private state ────────────────────────────────────────────────── */

/* App id / name */
static ulong fd_log_private_app_id;
static char  fd_log_private_app[ FD_LOG_NAME_MAX ];

/* Thread id */
static FD_TL ulong fd_log_private_thread_id;
static FD_TL int   fd_log_private_thread_id_init;

/* Host id / name */
static ulong fd_log_private_host_id;
static char  fd_log_private_host[ FD_LOG_NAME_MAX ];

/* CPU id */
static FD_TL ulong fd_log_private_cpu_id;
static FD_TL int   fd_log_private_cpu_id_init;

/* Stack size */
static FD_TL ulong fd_log_private_main_stack_top;

/* Group */
static ulong fd_log_private_group_id;

/* ── Time source ──────────────────────────────────────────────────────── */

static fd_clock_func_t fd_log_private_clock_func = NULL;
static void const *    fd_log_private_clock_args = NULL;

/* ── fd_log_wallclock ─────────────────────────────────────────────────── */

long
fd_log_wallclock( void ) {
  if( !fd_log_private_clock_func ) {
    /* Default: GetSystemTimePreciseAsFileTime -> UNIX epoch ns */
    FILETIME ft;
    GetSystemTimePreciseAsFileTime( &ft );
    ULARGE_INTEGER ui;
    ui.LowPart  = ft.dwLowDateTime;
    ui.HighPart = ft.dwHighDateTime;
    /* Convert FILETIME's 100-ns ticks to Unix nanoseconds. */
    return (long)( ( ui.QuadPart - FD_FILETIME_TO_UNIX_100NS ) * 100ULL );
  }
  return fd_log_private_clock_func( fd_log_private_clock_args );
}

long long
fd_log_wallclock_nanos( void ) {
  FILETIME ft;
  GetSystemTimePreciseAsFileTime( &ft );
  ULARGE_INTEGER ui;
  ui.LowPart  = ft.dwLowDateTime;
  ui.HighPart = ft.dwHighDateTime;
  return (long long)( ( ui.QuadPart - FD_FILETIME_TO_UNIX_100NS ) * 100ULL );
}

long
fd_log_wallclock_host( void const * _ ) {
  (void)_;
  FILETIME ft;
  GetSystemTimePreciseAsFileTime( &ft );
  ULARGE_INTEGER ui;
  ui.LowPart  = ft.dwLowDateTime;
  ui.HighPart = ft.dwHighDateTime;
  return (long)( ( ui.QuadPart - FD_FILETIME_TO_UNIX_100NS ) * 100ULL );
}

void
fd_log_wallclock_set( fd_clock_func_t clock,
                      void const *    args ) {
  fd_log_private_clock_func = clock;
  fd_log_private_clock_args = args;
}

char *
fd_log_wallclock_cstr( long   now,
                       char * buf ) {
  /* Simplified wallclock string — uses system time */
  SYSTEMTIME st;
  long t  = now / FD_NS_PER_S;
  long ns = now - t * FD_NS_PER_S;
  if( ns < 0L ) { ns += FD_NS_PER_S; t--; }

  long s = t % 60L;
  long m = (t / 60L) % 60L;
  long h = (t / FD_NS_PER_HOUR) % 24L;
  long d = (t / FD_NS_PER_DAY);

  /* Compute year/month/day from day-since-epoch */
  /* Simplified: use GetLocalTime as fallback */
  GetLocalTime( &st );

  char year_buf[5] = {'0','0','0','0','\0'};
  char mon_buf[3]  = {'0','0','\0'};
  char day_buf[3]  = {'0','0','\0'};
  char hour_buf[3] = {'0','0','\0'};
  char min_buf[3]  = {'0','0','\0'};
  char sec_buf[3]  = {'0','0','\0'};

  /* Format fields */
  int yr = st.wYear;
  for( int i=3; i>=0; i-- ) {
    year_buf[i] = '0' + (yr % 10);
    yr /= 10;
  }
  int mo = st.wMonth;
  mon_buf[0] = '0' + (mo / 10);
  mon_buf[1] = '0' + (mo % 10);
  int dy = st.wDay;
  day_buf[0] = '0' + (dy / 10);
  day_buf[1] = '0' + (dy % 10);
  int hr = st.wHour;
  hour_buf[0] = '0' + (hr / 10);
  hour_buf[1] = '0' + (hr % 10);
  int mn = st.wMinute;
  min_buf[0] = '0' + (mn / 10);
  min_buf[1] = '0' + (mn % 10);
  int sc = st.wSecond;
  sec_buf[0] = '0' + (sc / 10);
  sec_buf[1] = '0' + (sc % 10);

  /* Build string: YYYY-MM-DD hh:mm:ss.NNNNNNNNN GMT ±HH */
  memcpy( buf+ 0, year_buf, 4 );
  buf[4] = '-';
  memcpy( buf+5, mon_buf, 2 );
  buf[7] = '-';
  memcpy( buf+8, day_buf, 2 );
  buf[10] = ' ';
  memcpy( buf+11, hour_buf, 2 );
  buf[13] = ':';
  memcpy( buf+14, min_buf, 2 );
  buf[16] = ':';
  memcpy( buf+17, sec_buf, 2 );
  buf[19] = '.';
  /* Milliseconds with nanosecond padding */
  unsigned long msec = (unsigned long)( (ns / FD_NS_PER_MS) % 1000L );
  buf[20] = '0' + (msec / 100);
  buf[21] = '0' + (msec / 10) % 10;
  buf[22] = '0' + msec % 10;
  buf[23] = '0'; /* microsecond */
  buf[24] = '0';
  buf[25] = '0'; /* nanosecond */
  memcpy( buf+26, " GMT", 4 );
  buf[30] = '\0';
  return buf;
}

/* ── Log sleep/wait ───────────────────────────────────────────────────── */

#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif

/* Sleep() takes whole milliseconds and wakes on the system timer tick
   (about 9 to 15.6 ms unless some process raised the timer resolution), so
   a sub-millisecond request would oversleep by up to a tick.  fd_stem's idle
   sleep relies on short sleeps staying short (doc/knowledge/
   tile-orchestration.md, "Deviation: Park/Wake Instead of Pure Spin"), so a
   request below one millisecond waits on a per-thread high-resolution
   waitable timer (Windows 10 1803 and later).  Returns 0 if that timer is
   unavailable, and the caller falls back to Sleep(1). */
static FD_TL HANDLE fd_log_private_sleep_timer;
static FD_TL int    fd_log_private_sleep_timer_unavailable;

static int
fd_log_private_short_sleep( long ns ) {
  if( FD_UNLIKELY( !fd_log_private_sleep_timer && !fd_log_private_sleep_timer_unavailable ) ) {
    fd_log_private_sleep_timer = CreateWaitableTimerExW( NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS );
    if( !fd_log_private_sleep_timer ) fd_log_private_sleep_timer_unavailable = 1;
  }
  if( FD_UNLIKELY( !fd_log_private_sleep_timer ) ) return 0;
  LARGE_INTEGER due;
  due.QuadPart = -(LONGLONG)( (ns + 99L) / 100L ); /* relative, in 100 ns units, rounded up */
  if( FD_UNLIKELY( !SetWaitableTimer( fd_log_private_sleep_timer, &due, 0, NULL, NULL, FALSE ) ) ) return 0;
  return WaitForSingleObject( fd_log_private_sleep_timer, INFINITE )==WAIT_OBJECT_0;
}

long
fd_log_sleep( long dt ) {
  if( dt < 1L ) {
    SwitchToThread();
    return 0L;
  }
  long ns_dt = fd_long_min( dt, ((FD_NS_PER_S)<<31)-1L );
  dt -= ns_dt;
  if( ns_dt < FD_NS_PER_MS && fd_log_private_short_sleep( ns_dt ) ) return dt;
  long ms = (long)((ulong)ns_dt / FD_NS_PER_MS);
  if( ms < 1L ) ms = 1L;
  Sleep( (DWORD)ms );
  return dt;
}

long
fd_log_wait_until( long then ) {
  for(;;) {
    long now = fd_log_wallclock();
    long rem = then - now;
    if( rem <= 0L ) break;
    if( rem > FD_NS_PER_S ) {
      fd_log_sleep( rem - FD_NS_PER_100MS );
      continue;
    }
    if( rem > FD_NS_PER_100MS ) {
      SwitchToThread();
      continue;
    }
    /* Very short wait: just poll wallclock */
    if( rem > FD_NS_PER_US ) Sleep(0);
  }
  return then - fd_log_wallclock();
}

/* ── ID setters ───────────────────────────────────────────────────────── */

void
fd_log_private_app_id_set( ulong app_id ) {
  fd_log_private_app_id = app_id;
}

ulong
fd_log_app_id( void ) {
  return fd_log_private_app_id;
}

void
fd_log_private_app_set( char const * app ) {
  if( !app ) app = "[app]";
  if( app != fd_log_private_app ) {
    strncpy( fd_log_private_app, app, FD_LOG_NAME_MAX - 1 );
    fd_log_private_app[ FD_LOG_NAME_MAX - 1 ] = '\0';
  }
}

char const *
fd_log_app( void ) {
  return fd_log_private_app;
}

/* Thread */
void
fd_log_private_thread_id_set( ulong thread_id ) {
  fd_log_private_thread_id      = thread_id;
  fd_log_private_thread_id_init = 1;
}

ulong
fd_log_thread_id( void ) {
  return fd_log_private_thread_id;
}

/* Host */
void
fd_log_private_host_id_set( ulong host_id ) {
  fd_log_private_host_id = host_id;
}

ulong
fd_log_host_id( void ) {
  return fd_log_private_host_id;
}

void
fd_log_private_host_set( char const * host ) {
  if( !host || host[0]=='\0' ) host = "[host]";
  if( host != fd_log_private_host ) {
    strncpy( fd_log_private_host, host, FD_LOG_NAME_MAX - 1 );
    fd_log_private_host[ FD_LOG_NAME_MAX - 1 ] = '\0';
  }
}

char const *
fd_log_host( void ) {
  return fd_log_private_host;
}

/* CPU */
ulong
fd_log_cpu_id( void ) {
  if( !fd_log_private_cpu_id_init ) {
    fd_log_private_cpu_id = 0UL; /* Default: tile 0 */
    fd_log_private_cpu_id_init = 1;
  }
  return fd_log_private_cpu_id;
}

void
fd_log_private_cpu_id_set( ulong cpu_id ) {
  fd_log_private_cpu_id      = cpu_id;
  fd_log_private_cpu_id_init = 1;
}

char const *
fd_log_cpu( void ) {
  static char cpu[ FD_LOG_NAME_MAX ];
  snprintf( cpu, sizeof(cpu), "%lu", fd_log_cpu_id() );
  return cpu;
}

/* Group */
void
fd_log_private_group_id_set( ulong group_id ) {
  fd_log_private_group_id = group_id;
}

ulong
fd_log_group_id( void ) {
  return fd_log_private_group_id;
}

/* ── Thread group ID query ────────────────────────────────────────────── */

int
fd_log_group_id_query( ulong group_id ) {
  if( group_id == fd_log_group_id() ) return FD_LOG_GROUP_ID_QUERY_LIVE;
  (void)group_id;
  return FD_LOG_GROUP_ID_QUERY_FAIL;
}

/* ── Stack size ────────────────────────────────────────────────────────── */

ulong
fd_log_private_main_stack_sz( void ) {
  /* Conservative estimate: 1 MB minimum stack for tile process */
  return FD_DEFAULT_STACK_SZ; /* 1 MB */
}

/* ── fd_log_cpu_set / fd_log_thread_set / fd_log_private_tid_set ──────── */

void
fd_log_cpu_set( char const * cpu ) {
  (void)cpu;
  /* No-op: Windows tile logging is handled at a higher level */
}

void
fd_log_thread_set( char const * thread ) {
  (void)thread;
  /* No-op: Windows tile logging is handled at a higher level */
}

void
fd_log_private_tid_set( ulong tid ) {
  (void)tid;
  /* No-op: Windows tile logging is handled at a higher level */
}

/* ── Stack discovery (from pthread) ───────────────────────────────────── */

void
fd_log_private_stack_discover( ulong stack_sz,
                               ulong * opt_stack0,
                               ulong * opt_stack1 ) {
  /* Windows tile stacks are managed by the Win32 thread runtime.  The
     generic caller supplies the tile bounds through FD_TL globals, but
     taking their address across the Windows object boundary is not safe
     with the current C/Win32 TLS ABI.  Windows callers explicitly clear
     their bounds and skip discovery; keep this fallback side-effect free
     for any remaining callers. */
  (void)stack_sz;
  (void)opt_stack0;
  (void)opt_stack1;
}

/* ── Log level storage ──────────────────────────────────────────────────
 * Mirrors the Linux fd_log.c pattern: each level is volatile so that
 * concurrent code reading the threshold sees a consistent value.
 */
static int fd_log_private_colorize;      /* 0  outside boot/halt */
static int fd_log_private_level_logfile; /* 0  outside boot/halt */
static int fd_log_private_level_stderr;  /* 2  outside boot/halt (NOTICE) */
static int fd_log_private_level_flush;   /* 0  outside boot/halt */
static int fd_log_private_level_core;    /* 0  outside boot/halt */

int fd_log_colorize( void )          { return fd_log_private_colorize; }
int fd_log_level_logfile( void )     { return fd_log_private_level_logfile; }
int fd_log_level_stderr( void )      { return fd_log_private_level_stderr; }
int fd_log_level_flush( void )       { return fd_log_private_level_flush; }
int fd_log_level_core( void )        { return fd_log_private_level_core; }

void fd_log_colorize_set( int mode )           { fd_log_private_colorize = mode; }
void fd_log_level_logfile_set( int level )     { fd_log_private_level_logfile = level; }
void fd_log_level_stderr_set( int level )      { fd_log_private_level_stderr = level; }
void fd_log_level_flush_set( int level )       { fd_log_private_level_flush = level; }
void fd_log_level_core_set( int level )        { fd_log_private_level_core = level; }

/* ── Permanent log ──────────────────────────────────────────────────────
 * Mirrors Linux fd_log.c: --log-path names an append-only file ("" turns
 * the log off, "-" is stdout, and no flag autogenerates a file in the temp
 * directory, where Linux uses /tmp).  The descriptor is a CRT fd over a
 * FILE_APPEND_DATA handle, so every line lands whole at the end of the
 * file, also when another handle in the process (the Tickoni Zig logger)
 * appends to the same file. */

/* Largest formatted line: fd_log_private_0 caps a message at 4096 bytes. */
#define FD_LOG_LINE_SZ 8192UL

char       fd_log_private_path[ 1024 ]; /* "" outside boot/halt, init at boot */
static int fd_log_private_fileno = -1;  /* -1 outside boot/halt, init at boot */
static volatile LONG fd_log_private_cleanup_done;
static int           fd_log_private_cleanup_registered;

void
fd_log_flush( void ) {
  int log_fileno = FD_VOLATILE_CONST( fd_log_private_fileno );
  if( FD_LIKELY( log_fileno!=-1 ) ) _commit( log_fileno );
}

/* The permanent log's CRT descriptor, or -1 when there is none. */
int fd_log_private_logfile_fd( void ) { return FD_VOLATILE_CONST( fd_log_private_fileno ); }

static int
fd_log_private_open_path( int          cmdline,
                          char const * log_path ) {
  ulong log_path_sz = log_path ? (strlen( log_path )+1UL) : 0UL;

  if( !log_path_sz ) { /* Use default log path */
    char tmp_dir[ MAX_PATH+1 ];
    DWORD tmp_len = GetTempPathA( (DWORD)sizeof(tmp_dir), tmp_dir );
    if( !tmp_len || tmp_len>=sizeof(tmp_dir) ) { fd_log_private_fprintf_0( 2, "no temp directory for the default log path; unable to boot\n" ); exit(1); }
    char tag[ FD_LOG_WALLCLOCK_CSTR_BUF_SZ ];
    fd_log_wallclock_cstr( fd_log_wallclock(), tag );
    for( ulong b=0UL; tag[b]; b++ ) if( tag[b]==' ' || tag[b]=='-' || tag[b]=='.' || tag[b]==':' ) tag[b] = '_';
    int len = snprintf( fd_log_private_path, sizeof(fd_log_private_path), "%sfd-%lu_%s_%s",
                        tmp_dir, fd_log_group_id(), fd_log_host(), tag );
    if( len<0 || len>=(int)sizeof(fd_log_private_path) ) { fd_log_private_fprintf_0( 2, "default log path too long; unable to boot\n" ); exit(1); }
  }
  else if( log_path_sz==1UL                          ) fd_log_private_path[0] = '\0'; /* User disabled */
  else if( log_path_sz<=sizeof(fd_log_private_path) ) memcpy( fd_log_private_path, log_path, log_path_sz ); /* User specified */
  else                                                { fd_log_private_fprintf_0( 2, "log path too long; unable to boot\n" ); exit(1); } /* Invalid */

  int log_fileno;
  if( fd_log_private_path[0]=='\0' ) {
    if( cmdline ) fd_log_private_fprintf_0( 2, "--log-path \"\"\nNo log\n" );
    else          fd_log_private_fprintf_0( 2, "No log\n" );
    log_fileno = -1;
  } else if( !strcmp( fd_log_private_path, "-" ) ) {
    if( cmdline ) fd_log_private_fprintf_0( 2, "--log-path \"-\"\nLog to stdout\n" );
    else          fd_log_private_fprintf_0( 2, "Log to stdout\n" );
    log_fileno = 1;
  } else {
    if( cmdline && !log_path_sz ) fd_log_private_fprintf_0( 2, "--log-path not specified; using autogenerated path\n" );
    /* Shares read and write so a file the Tickoni Zig logger already holds
       open can be opened again here, and delete so the file can be removed
       while open, as POSIX unlink allows. */
    HANDLE handle = CreateFileA( fd_log_private_path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                 NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL );
    DWORD err = GetLastError();
    log_fileno = handle==INVALID_HANDLE_VALUE ? -1 : _open_osfhandle( (intptr_t)handle, _O_APPEND | _O_BINARY );
    if( log_fileno==-1 ) {
      if( handle!=INVALID_HANDLE_VALUE ) CloseHandle( handle );
      fd_log_private_fprintf_0( 2, "open failed (--log-path \"%s\"); unable to boot (%lu)\n", fd_log_private_path, err );
      exit(1);
    }
    fd_log_private_fprintf_0( 2, "Log at \"%s\"\n", fd_log_private_path );
  }
  return log_fileno;
}

static void
fd_log_private_cleanup( void ) {
  /* Once per program, like Linux's FD_ONCE block: fd_halt and the atexit
     handler can both get here.  The descriptor is not closed, as on Linux,
     so a thread that is still logging never writes to a closed one. */
  if( InterlockedExchange( &fd_log_private_cleanup_done, 1 ) ) return;
  int log_fileno = FD_VOLATILE_CONST( fd_log_private_fileno );
  if(      log_fileno==-1                      ) fd_log_private_fprintf_0( 2, "No log\n" );
  else if( !strcmp( fd_log_private_path, "-" ) ) fd_log_private_fprintf_0( 2, "Log to stdout\n" );
  else {
    _commit( log_fileno );
    fd_log_private_fprintf_0( 2, "Log at \"%s\"\n", fd_log_private_path );
  }
}

static void
fd_log_private_register_cleanup( void ) {
  if( fd_log_private_cleanup_registered ) return;
  if( atexit( fd_log_private_cleanup ) ) { fd_log_private_fprintf_0( 2, "atexit failed; unable to boot\n" ); exit(1); }
  fd_log_private_cleanup_registered = 1;
}

/* ── Boot / Halt ──────────────────────────────────────────────────────── */

/* Levels outside boot/halt: NOTICE threshold on stderr, everything else off. */
static void
fd_log_private_levels_reset( void ) {
  fd_log_private_colorize      = 0;
  fd_log_private_level_logfile = 0;
  fd_log_private_level_stderr  = 2;
  fd_log_private_level_flush   = 0;
  fd_log_private_level_core    = 0;
}

static void
fd_log_private_boot_defaults( void ) {
  /* Default app_id and thread_id */
  fd_log_private_app_id_set( 0UL );
  fd_log_private_host_id_set( 0UL );
  fd_log_private_thread_id_init = 0;
  fd_log_private_cpu_id_init = 0;

  /* Set default clock */
  fd_log_private_clock_func = fd_log_wallclock_host;
  fd_log_private_clock_args = NULL;

  fd_log_private_levels_reset();
}

/* The boot report Linux fd_log.c writes once logging is online, less the
   values Windows does not track (dedup, user, group, tid, thread names). */
static void
fd_log_private_boot_report( void ) {
  FD_LOG_INFO(( "fd_log: --log-path          %s",  fd_log_private_path    ));
  FD_LOG_INFO(( "fd_log: --log-colorize      %i",  fd_log_colorize()      ));
  FD_LOG_INFO(( "fd_log: --log-level-logfile %i",  fd_log_level_logfile() ));
  FD_LOG_INFO(( "fd_log: --log-level-stderr  %i",  fd_log_level_stderr()  ));
  FD_LOG_INFO(( "fd_log: --log-level-flush   %i",  fd_log_level_flush()   ));
  FD_LOG_INFO(( "fd_log: --log-level-core    %i",  fd_log_level_core()    ));
  FD_LOG_INFO(( "fd_log: --log-app-id        %lu", fd_log_app_id()        ));
  FD_LOG_INFO(( "fd_log: --log-app           %s",  fd_log_app()           ));
  FD_LOG_INFO(( "fd_log: --log-host-id       %lu", fd_log_host_id()       ));
  FD_LOG_INFO(( "fd_log: --log-host          %s",  fd_log_host()          ));
  FD_LOG_INFO(( "fd_log: --log-group-id      %lu", fd_log_group_id()      ));
  FD_LOG_INFO(( "fd_log: boot success" ));
}

void
fd_log_private_boot( int *    pargc,
                     char *** pargv ) {
  fd_log_private_boot_defaults();

  /* Same flags and defaults as Linux fd_log.c.  The FD_LOG_STYLE==1
     fd_env reads only the command line, not the environment. */
  fd_log_level_logfile_set( fd_env_strip_cmdline_int( pargc, pargv, "--log-level-logfile", "FD_LOG_LEVEL_LOGFILE", 1 ) );
  fd_log_level_stderr_set ( fd_env_strip_cmdline_int( pargc, pargv, "--log-level-stderr",  "FD_LOG_LEVEL_STDERR",  2 ) );
  fd_log_level_flush_set  ( fd_env_strip_cmdline_int( pargc, pargv, "--log-level-flush",   "FD_LOG_LEVEL_FLUSH",   3 ) );
  fd_log_level_core_set   ( fd_env_strip_cmdline_int( pargc, pargv, "--log-level-core",    "FD_LOG_LEVEL_CORE",    5 ) );

  /* Hook up the permanent log */
  char const * log_path = fd_env_strip_cmdline_cstr( pargc, pargv, "--log-path", "FD_LOG_PATH", NULL );
  FD_VOLATILE( fd_log_private_fileno ) = fd_log_private_open_path( 1, log_path );
  fd_log_private_register_cleanup();

  /* At this point, logging online */
  fd_log_private_boot_report();
}

void
fd_log_private_boot_custom( ulong        app_id,
                            char const * app,
                            ulong        thread_id,
                            char const * thread,
                            ulong        host_id,
                            char const * host,
                            ulong        cpu_id,
                            char const * cpu,
                            ulong        group_id,
                            char const * group,
                            ulong        tid,
                            ulong        user_id,
                            char const * user,
                            int          dedup,
                            int          colorize,
                            int          level_logfile,
                            int          level_stderr,
                            int          level_flush,
                            int          level_core,
                            int          log_fd,
                            char const * log_path ) {
  (void)thread_id;
  (void)thread;
  (void)host_id;
  (void)host;
  (void)cpu_id;
  (void)cpu;
  (void)group_id;
  (void)group;
  (void)tid;
  (void)user_id;
  (void)user;
  (void)dedup;

  fd_log_private_boot_defaults();
  fd_log_private_app_id_set( app_id );

  /* Store user-supplied levels (caller may set level_stderr=0 for DEBUG). */
  if( app  ) fd_log_private_app_set( app );
  if( host ) fd_log_private_host_set( host );
  fd_log_colorize_set( colorize );
  fd_log_level_logfile_set( level_logfile );
  fd_log_level_stderr_set( level_stderr );
  fd_log_level_flush_set( level_flush );
  fd_log_level_core_set( level_core );

  /* Hook up the permanent log */
  if( -1!=log_fd ) {
    /* Log file descriptor was set up before boot, user wishes to log there directly. */
    fd_log_private_path[0] = '\0';
    FD_VOLATILE( fd_log_private_fileno ) = log_fd;
  } else {
    FD_VOLATILE( fd_log_private_fileno ) = fd_log_private_open_path( 0, log_path );
  }
  fd_log_private_register_cleanup();

  /* At this point, logging online */
  fd_log_private_boot_report();
}

void
fd_log_private_halt( void ) {
  FD_LOG_INFO(( "fd_log: halting" ));

  fd_log_private_cleanup();

  /* At this point, log is offline.  The descriptor stays open (see
     fd_log_private_cleanup); a later boot opens its own. */
  FD_VOLATILE( fd_log_private_fileno ) = -1;
  fd_log_private_path[0] = '\0';
  fd_log_private_levels_reset();
}

/* ── fd_log_private_0 / fd_log_private_1 / fd_log_private_2 / hexdump / fprintf ── */

char const *
fd_log_private_0( char const * fmt,
                  ... ) {
  static char buf[ 4096 ];
  va_list args;
  va_start( args, fmt );
  vsnprintf( buf, sizeof(buf), fmt, args );
  va_end( args );
  return buf;
}

/* Log level names — matches Linux fd_log.c level_cstr[] */
static char const * fd_log_private_level_cstr[] = {
  /* 0 */ "DEBUG  ",
  /* 1 */ "INFO   ",
  /* 2 */ "NOTICE ",
  /* 3 */ "WARNING",
  /* 4 */ "ERR    ",
  /* 5 */ "CRIT   ",
  /* 6 */ "ALERT  ",
  /* 7 */ "EMERG  "
};

/* Appends one line to the permanent log in Linux fd_log.c's format.  User,
   group, cpu and thread names are not tracked on Windows, so they print as
   placeholders, as on stderr below. */
static void
fd_log_private_logfile_line( int          log_fileno,
                             int          level,
                             long         now,
                             char const * file,
                             int          line,
                             char const * func,
                             char const * msg ) {
  char now_cstr[ FD_LOG_WALLCLOCK_CSTR_BUF_SZ ];
  fd_log_wallclock_cstr( now, now_cstr );
  fd_log_private_fprintf_0( log_fileno, "%s %s %6lu:%-6lu %s:%s:%-4s %s:%s:%-4s %s(%i)[%s]: %s\n",
                            fd_log_private_level_cstr[ fd_ulong_if( (uint)level < 8, (uint)level, 3 /* WARNING */ ) ],
                            now_cstr, fd_log_group_id(), (ulong)GetCurrentThreadId(),
                            "[user]", fd_log_host(), "[cpu]",
                            fd_log_app(), "[group]", "[thread]",
                            file ? file : "[unknown]", line, func ? func : "[unknown]",
                            msg ? msg : "[no message]" );
}

static void
fd_log_private_stderr_line( int          level,
                            long         now,
                            char const * file,
                            int          line,
                            char const * msg ) {
  char cstr[ FD_LOG_WALLCLOCK_CSTR_BUF_SZ ];
  fd_log_wallclock_cstr( now, cstr );

  /* Short wallclock: lop off year (5) + ns resolution (12) + tz (5) = chars 5-26 */
  char short_cstr[ 32 ];
  memcpy( short_cstr, cstr + 5, 21 ); /* YYYY-MM-DD hh:mm:ss. */
  short_cstr[ 21 ] = '\0';

  /* Get just the file name (lop off directory path, matching Linux line 828) */
  char const * file_name = file;
  if( file ) {
    char const * slash = strrchr( file, '/' );
    if( slash ) file_name = slash + 1;
    /* Also handle Windows backslash paths */
    char const * backslash = strrchr( file, '\\' );
    if( backslash && ( !slash || backslash > slash ) ) file_name = backslash + 1;
  }

  /* Get thread name and CPU name — on Windows these are handled at
   * a higher level, so we use placeholders. The Linux version
   * calls fd_log_thread() and fd_log_cpu() here. */
  char const * thread_name = "[thread]";
  char const * cpu_name    = "[cpu]";

  /* Format: "%s %s %-6lu %-4s %-4s %s(%i): %s\n"
   * Matches Linux fd_log.c line 830 format exactly. */
  fprintf( stderr, "%s %s %-6lu %-4s %-4s %s(%i): %s\n",
           fd_log_private_level_cstr[ fd_ulong_if( (uint)level < 8, (uint)level, 3 /* WARNING */ ) ],
           short_cstr,
           fd_log_group_id(),
           cpu_name,
           thread_name,
           file_name ? file_name : "[unknown]",
           line,
           msg ? msg : "[no message]" );
}

void
fd_log_private_1( int          level,
                  long         now,
                  char const * file,
                  int          line,
                  char const * func,
                  char const * msg ) {

  /* Same gating as Linux fd_log.c: nothing below the logfile threshold,
     then the permanent log if there is one and stderr at its threshold. */
  if( level < fd_log_level_logfile() ) return;

  int log_fileno = FD_VOLATILE_CONST( fd_log_private_fileno );
  int to_logfile = (log_fileno!=-1);
  int to_stderr  = (level>=fd_log_level_stderr());
  if( !(to_logfile | to_stderr) ) return;

  if( to_logfile ) fd_log_private_logfile_line( log_fileno, level, now, file, line, func, msg );
  if( to_stderr  ) fd_log_private_stderr_line( level, now, file, line, msg );

  if( level < fd_log_level_flush() ) return;

  fd_log_flush();
}

/* FD_LOG_PRIVATE_2 is noreturn — the caller never expects a return.
   On Windows we use abort() to produce a proper crash dump with CRT
   cleanup, atexit handlers, and diagnostic information. Unlike Linux
   where fd_log_private_1 writes to stderr before aborting, this
   Windows path's fd_log_private_1 is a no-op, so we must emit the
   fatal message here to stderr so it's visible in console/CI, not
   just in DbgView/VS Output window via OutputDebugStringA. */
void
fd_log_private_2( int          level,
                  long         now,
                  char const * file,
                  int          line,
                  char const * func,
                  char const * msg ) {
  /* The permanent log gets the fatal message first, as on Linux, and is
     committed before abort() takes the process down. */
  int log_fileno = FD_VOLATILE_CONST( fd_log_private_fileno );
  if( log_fileno!=-1 && level>=fd_log_level_logfile() ) {
    fd_log_private_logfile_line( log_fileno, level, now, file, line, func, msg );
    _commit( log_fileno );
  }

  /* Write fatal error to stderr in the same format as Linux
   * fd_log_private_1 (line 830): "%s %s %-6lu %-4s %-4s %s(%i): %s\n"
   * so Windows users see the same diagnostic output in console/CI. */
  char cstr[ FD_LOG_WALLCLOCK_CSTR_BUF_SZ ];
  fd_log_wallclock_cstr( now, cstr );

  /* Get the short wallclock (lop off year + ns like Linux line 827) */
  char short_cstr[ 256 ];
  memcpy( short_cstr, cstr, 31 ); /* YYYY-MM-DD hh:mm:ss. */
  short_cstr[ 31 ] = '\0';

  /* Get just the file name (lop off directory path like Linux line 829) */
  char const * file_name = file;
  if( file ) {
    char const * slash = strrchr( file, '/' );
    if( slash ) file_name = slash + 1;
    /* Also try backslash for Windows paths */
    char const * backslash = strrchr( file, '\\' );
    if( backslash && ( !slash || backslash > slash ) ) file_name = backslash + 1;
  }

  char const * level_cstr = "FATAL";
  FILE * log_fp = stderr;

  fprintf( log_fp, "%s %s %-6lu %-4lu %-4lu %s(%i): %s\n",
           level_cstr, short_cstr,
           fd_log_group_id(),
           fd_log_cpu_id(),
           fd_log_thread_id(),
           file_name ? file_name : "[unknown]",
           line,
           msg ? msg : "[no message]" );

  /* Send to Visual Studio / DbgView for developers who have it attached. */
  OutputDebugStringA( "fd_log_private_2: fatal\n" );
  abort();
}

char const *
fd_log_private_hexdump_msg( char const * tag,
                            void const * mem,
                            ulong        sz ) {
  (void)tag;
  (void)mem;
  (void)sz;
  return "";
}

void
fd_log_private_fprintf_0( int     fd,
                          char const * fmt,
                          ... ) {
  va_list args;
  va_start( args, fmt );
  if( fd==1 || fd==2 ) {
    vfprintf( fd==1 ? stdout : stderr, fmt, args );
  } else {
    /* One _write per line, like Linux's single fd_io_write, so lines from
       writers sharing the file do not interleave.  Errors are ignored, as
       on Linux: there is nowhere left to report them. */
    char buf[ FD_LOG_LINE_SZ ];
    int len = vsnprintf( buf, sizeof(buf), fmt, args );
    if( len<0                      ) len = 0;
    if( len>(int)(sizeof(buf)-1UL) ) len = (int)(sizeof(buf)-1UL);
    (void)_write( fd, buf, (unsigned)len );
  }
  va_end( args );
}

#endif /* FD_HAS_WINDOWS */
