/* Process identity for tile processes: the PID and TID a tile reports, and
   the uid/gid step tk_topo_run_tile takes before the tile runs.

   Retail Tickoni enters no sandbox on any platform
   (doc/knowledge/platform-tiers.md): seccomp, namespaces, capability dropping
   and the rest of fd_sandbox_enter are postponed to the server-only version,
   so nothing here wraps them.  Each OS implements the same three calls. */

#include "../../../util/fd_util.h"

#if FD_HAS_LINUX

#include "../../../util/sandbox/fd_sandbox.h"

#include <unistd.h>

/* A tile settles on the uid/gid it was spawned as, as Firedancer's
   fd_topo_run_tile does without a sandbox. */
void tk_sandbox_keep_own_uid_gid( void ) { fd_sandbox_switch_uid_gid( (uint)getuid(), (uint)getgid() ); }
int tk_sandbox_getpid( void ) { return fd_sandbox_getpid(); }
int tk_sandbox_gettid( void ) { return fd_sandbox_gettid(); }

#elif FD_HAS_WINDOWS

#include <windows.h>

/* Windows has no uid/gid: a tile process already runs as the supervisor's
   user, which is what the step establishes on Linux. */
void tk_sandbox_keep_own_uid_gid( void ) {}
int tk_sandbox_getpid( void ) { return (int)GetCurrentProcessId(); }
int tk_sandbox_gettid( void ) { return (int)GetCurrentThreadId(); }

#else

#include <unistd.h>

/* The supervisor spawns every tile as its own user, which is what the step
   establishes on Linux; Firedancer's switch is Linux-only, and there is
   nothing to change. */
void tk_sandbox_keep_own_uid_gid( void ) {}
int tk_sandbox_getpid( void ) { return getpid(); }
int tk_sandbox_gettid( void ) { return getpid(); } /* gettid() is Linux-only; a tile is one thread */

#endif /* FD_HAS_LINUX */
