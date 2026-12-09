const std = @import("std");
const shims = @import("shims.zig");
const link_libs = @import("link_libs.zig");

/// Link Firedancer disco/ballet/waltz/tango/util libraries and add the topo_run shim C sources.
pub fn linkTickoniTopoRun(b: *std.Build, step: *std.Build.Step.Compile, fd_lib_dir: []const u8) void {
    addTickoniTopoRunShims(b, step);
    link_libs.addTickoniSystemLibraries(b, step, fd_lib_dir, &.{ "fd_disco", "fd_ballet", "fd_waltz", "fd_tango", "fd_util" });
    // libfd_waltz.a contains HTTP objects that reference ZSTD.  The FD build
    // provides the implementation as libfd_zstd.a; link that concrete archive
    // instead of asking Windows Zig to probe for a system zstd/pkg-config.
    step.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/libfd_zstd.a", .{fd_lib_dir}) });
}

/// Add the topo_run shim C sources: the launcher (topo_run.c and its
/// platform file), the topology builder (topob.c), the tile table
/// (tk_tiles.c) and every tile's run descriptor (tk_metric_tile.c and the
/// tk_*_stem.c files).
fn addTickoniTopoRunShims(b: *std.Build, step: *std.Build.Step.Compile) void {
    step.root_module.link_libc = true;
    step.root_module.addIncludePath(b.path("src"));
    const target_info = step.root_module.resolved_target.?.result;

    const topo_run_platform_file = switch (target_info.os.tag) {
        .macos => "src/tickoni/c_abi/shim/topo_run_platform_macos.c",
        .windows => "src/tickoni/c_abi/shim/topo_run_platform_windows.c",
        else => "src/tickoni/c_abi/shim/topo_run_platform_linux.c",
    };
    // The per-process OS statistics probe tkdiag publishes per-tile metrics from.
    const os_stats_file = switch (target_info.os.tag) {
        .macos => "src/tickoni/c_abi/shim/tk_os_stats_macos.c",
        .windows => "src/tickoni/c_abi/shim/tk_os_stats_windows.c",
        else => "src/tickoni/c_abi/shim/tk_os_stats_linux.c",
    };
    // The kernel park/wake primitive an idle stem tile blocks on (plan
    // doc/execution/plans/stem-idle-park-wake.md).  Per-OS like tk_os_stats:
    // futex on Linux, os_sync on macOS, a named event on Windows.
    const wake_file = switch (target_info.os.tag) {
        .macos => "src/tickoni/c_abi/shim/tk_wake_macos.c",
        .windows => "src/tickoni/c_abi/shim/tk_wake_windows.c",
        else => "src/tickoni/c_abi/shim/tk_wake_linux.c",
    };

    step.root_module.addCSourceFiles(.{
        .files = &.{
            "src/tickoni/c_abi/shim/topo_run.c",
            topo_run_platform_file,
            os_stats_file,
            wake_file,
            "src/tickoni/c_abi/shim/topob.c",
            "src/tickoni/c_abi/shim/tk_tiles.c",
            "src/tickoni/c_abi/shim/tk_metric_tile.c",
            "src/tickoni/c_abi/shim/tk_audit_stem.c",
            "src/tickoni/c_abi/shim/tk_gate_stem.c",
            "src/tickoni/c_abi/shim/tk_term_stem.c",
            "src/tickoni/c_abi/shim/tk_ingest_stem.c",
            "src/tickoni/c_abi/shim/tk_normalize_stem.c",
            "src/tickoni/c_abi/shim/tk_dedu_stem.c",
            "src/tickoni/c_abi/shim/tk_policy_stem.c",
            "src/tickoni/c_abi/shim/tk_model_stem.c",
            "src/tickoni/c_abi/shim/tk_agent_stem.c",
            "src/tickoni/c_abi/shim/tk_disp_stem.c",
            "src/tickoni/c_abi/shim/tk_case_stem.c",
            "src/tickoni/c_abi/shim/tk_repl_stem.c",
            "src/tickoni/c_abi/shim/tk_pass_stem.c",
            "src/tickoni/c_abi/shim/tk_port_stem.c",
            "src/tickoni/c_abi/shim/tk_diag_stem.c",
        },
        .flags = shims.shimCFlagsFor(target_info),
    });
}
