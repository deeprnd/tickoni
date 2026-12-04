const std = @import("std");

/// The ballet.c shim source path used across link_libs.zig and shims.zig.
pub const ballet_c = "src/tickoni/c_abi/shim/ballet.c";

/// C shim source files for the Tickoni shim library.
pub const shim_c_files = &.{
    "tango.c",
    "util.c",
    "wksp.c",
    "sandbox.c",
    "os.c",
    "topo_run.c",
    "topob.c",
    "tk_tiles.c",
    "tile_run.c",
    "tk_audit_stem.c",
    "tk_gate_stem.c",
    "tk_term_stem.c",
    "tk_ingest_stem.c",
    "tk_normalize_stem.c",
    "tk_dedu_stem.c",
    "tk_policy_stem.c",
    "tk_model_stem.c",
    "tk_agent_stem.c",
    "tk_disp_stem.c",
    "tk_case_stem.c",
    "tk_repl_stem.c",
    "tk_pass_stem.c",
    "tk_port_stem.c",
    "tk_diag_stem.c",
    "ballet.c",
};

/// Build the Zig target triple string for the given build target.
pub fn buildTriple(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    const arch_name = switch (target.result.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        .x86 => "x86",
        .arm => "arm",
        else => b.fmt("{s}", .{@tagName(target.result.cpu.arch)}),
    };
    const os_name = switch (target.result.os.tag) {
        .linux => "linux",
        .windows => "windows",
        .macos => "macos",
        else => b.fmt("{s}", .{@tagName(target.result.os.tag)}),
    };
    const abi_name = switch (target.result.abi) {
        .gnu => "gnu",
        .musl => "musl",
        .msvc => "msvc",
        else => "",
    };
    return if (abi_name.len > 0)
        b.fmt("{s}-{s}-{s}", .{ arch_name, os_name, abi_name })
    else
        b.fmt("{s}-{s}", .{ arch_name, os_name });
}

/// C compiler flags for shim compilation, varying by target OS/arch.
/// FD_UNALIGNED_ACCESS_STYLE=0 forces FD_STORE/FD_LOAD to use memcpy
/// instead of direct pointer casts.  This is required because Firedancer's
/// pod/wksp/topo code writes to uchar* buffers with FD_POD_ALIGN(1),
/// producing addresses that may not be aligned to uint/ulong boundaries.
/// x86 hardware handles it fine, but Zig's debug runtime flags the
/// misaligned stores as crashes.
pub fn shimCFlagsFor(target: std.Target) []const []const u8 {
    const unaligned_style = "-DFD_UNALIGNED_ACCESS_STYLE=0";
    return switch (target.os.tag) {
        .linux => switch (target.cpu.arch) {
            .x86_64 => &.{
                "-std=c17",          "-U__BMI2__",         "-U__LZCNT__",       "-DFD_HAS_HOSTED=1",
                "-DFD_HAS_LINUX=1",  "-DFD_HAS_THREADS=1", "-DFD_HAS_ATOMIC=1", "-DFD_HAS_OPENSSL=1",
                "-DFD_HAS_INT128=1", "-DFD_HAS_DOUBLE=1",  "-DFD_HAS_ALLOCA=1", "-DFD_HAS_X86=1",
                "-DFD_HAS_SSE=1",    "-DFD_HAS_AVX=1",     unaligned_style,
            },
            else => &.{
                "-std=c17",          "-U__BMI2__",         "-U__LZCNT__",
                "-DFD_HAS_HOSTED=1", "-DFD_HAS_LINUX=1",   "-DFD_HAS_THREADS=1",
                "-DFD_HAS_ATOMIC=1", "-DFD_HAS_OPENSSL=1", unaligned_style,
            },
        },
        .macos => switch (target.cpu.arch) {
            // The x86 flags of the Linux x86_64 shim (same haswell target),
            // as macos_clang.mk sets for the Firedancer library: without
            // FD_HAS_X86 the shims count wallclock ns while the library
            // measures the TSC rate (tile-orchestration.md, "The shims must
            // count with the library's counter").
            .x86_64 => &.{
                "-std=c17",          "-U__BMI2__",         "-U__LZCNT__",       "-DFD_HAS_HOSTED=1",
                "-DFD_HAS_MACOS=1",  "-DFD_HAS_THREADS=1", "-DFD_HAS_ATOMIC=1", "-DFD_HAS_OPENSSL=1",
                "-DFD_HAS_INT128=1", "-DFD_HAS_DOUBLE=1",  "-DFD_HAS_ALLOCA=1", "-DFD_HAS_X86=1",
                "-DFD_HAS_SSE=1",    "-DFD_HAS_AVX=1",     unaligned_style,
            },
            else => &.{
                "-std=c17",          "-U__BMI2__",         "-U__LZCNT__",
                "-DFD_HAS_HOSTED=1", "-DFD_HAS_MACOS=1",   "-DFD_HAS_THREADS=1",
                "-DFD_HAS_ATOMIC=1", "-DFD_HAS_OPENSSL=1", unaligned_style,
            },
        },
        .windows => switch (target.cpu.arch) {
            .aarch64 => &.{
                "-std=c17",                  "-U__BMI2__",        "-U__LZCNT__",       "-DFD_HAS_HOSTED=1",  "-DFD_HAS_WINDOWS=1",
                "-D_CRT_SECURE_NO_WARNINGS", "-DFD_IO_STYLE=1",   "-DFD_LOG_STYLE=1",  "-DFD_HAS_THREADS=1", "-DFD_HAS_ATOMIC=1",
                "-DFD_HAS_ARM64=1",          "-DFD_HAS_INT128=0", "-DFD_HAS_DOUBLE=1", "-DFD_HAS_ALLOCA=1",  "-Wno-format",
                "-Wno-format-extra-args",    unaligned_style,
            },
            .x86_64 => &.{
                "-std=c17",                  "-U__BMI2__",        "-U__LZCNT__",       "-DFD_HAS_HOSTED=1",  "-DFD_HAS_WINDOWS=1",
                "-D_CRT_SECURE_NO_WARNINGS", "-DFD_IO_STYLE=1",   "-DFD_LOG_STYLE=1",  "-DFD_HAS_THREADS=1", "-DFD_HAS_ATOMIC=1",
                "-DFD_HAS_X86=1",            "-DFD_HAS_SSE=1",    "-DFD_HAS_AVX=1",    "-DFD_HAS_AVX2=1",    "-DFD_HAS_AESNI=1",
                "-DFD_IS_X86_64=1",          "-DFD_HAS_INT128=0", "-DFD_HAS_DOUBLE=1", "-DFD_HAS_ALLOCA=1",  "-Wno-format",
                "-Wno-format-extra-args",    unaligned_style,
            },
            else => &.{
                "-std=c17",                  "-U__BMI2__",             "-U__LZCNT__",      "-DFD_HAS_HOSTED=1",  "-DFD_HAS_WINDOWS=1",
                "-D_CRT_SECURE_NO_WARNINGS", "-DFD_IO_STYLE=1",        "-DFD_LOG_STYLE=1", "-DFD_HAS_THREADS=1", "-DFD_HAS_ATOMIC=1",
                "-Wno-format",               "-Wno-format-extra-args", unaligned_style,
            },
        },
        else => &.{ "-std=c17", "-U__BMI2__", "-U__LZCNT__", "-DFD_HAS_HOSTED=1", unaligned_style },
    };
}

/// Run a single compiled test binary directly, without Zig's test server
/// protocol mode.
pub fn addPlainTestRun(
    b: *std.Build,
    test_compile: *std.Build.Step.Compile,
) *std.Build.Step.Run {
    return b.addRunFile(test_compile.getEmittedBin());
}

/// Run multiple compiled test binaries sequentially without Zig's
/// 0.17 --listen=- protocol mode. `addRunArtifact` enables that mode for
/// test artifacts, while `addRunFile` executes the emitted binaries directly.
/// Output is inherited (not captured) to avoid pipe buffer overflow when
/// 48+ test binaries chain their stdout/stderr — the buffer fills and
/// blocks the writer before the reader can drain it.
/// Most test binaries one chained series (and so one lane) can hold.
pub const max_test_run_series: usize = 96;

pub fn addPlainTestRunSeries(
    b: *std.Build,
    test_compiles: []const *std.Build.Step.Compile,
) *std.Build.Step.Run {
    if (test_compiles.len == 0) unreachable;

    var runs: [max_test_run_series]*std.Build.Step.Run = undefined;
    var i: usize = 0;
    while (i < test_compiles.len) : (i += 1) {
        runs[i] = b.addRunFile(test_compiles[i].getEmittedBin());
        // Inherit stdout/stderr to parent so pipe buffers never fill up
        // across the 48-test chain.
        runs[i].stdio = .inherit;
        if (i > 0) {
            runs[i].step.dependOn(&runs[i - 1].step);
        }
    }
    return runs[test_compiles.len - 1];
}

/// Install a test binary under `zig-out/cov/` for kcov coverage.
pub fn addCovInstall(
    b: *std.Build,
    test_compile: *std.Build.Step.Compile,
) *std.Build.Step.InstallDir {
    const cov_install = b.addInstallDirectory(.{
        .source_dir = test_compile.getEmittedBin(),
        .install_dir = .prefix,
        .install_subdir = "cov",
    });
    return cov_install;
}
