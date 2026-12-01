/// Narrow Zig bindings over the process-identity part of
/// src/util/sandbox/fd_sandbox.h: the PID and TID of this process. The
/// uid/gid step a tile takes before it runs is called from shim/topo_run.c.
/// Retail Tickoni enters no sandbox on any platform (doc/knowledge/platform-tiers.md); seccomp,
/// namespaces and the rest of fd_sandbox_enter are postponed to the
/// server-only version.
///
/// Link requirements: -lfd_util (built by GNUmakefile).
// ---------------------------------------------------------------------------
// Extern declarations — require -lfd_util at link time
// ---------------------------------------------------------------------------

extern fn tk_sandbox_getpid() c_int;
extern fn tk_sandbox_gettid() c_int;

pub fn getpid() c_int {
    return tk_sandbox_getpid();
}

pub fn gettid() c_int {
    return tk_sandbox_gettid();
}
