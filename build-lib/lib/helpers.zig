/// Build helpers for supervisor executable, CLI executable, check step,
/// and fixture path verification. Extracted from build.zig.
const std = @import("std");
const shims = @import("shims.zig");
const link_libs = @import("link_libs.zig");
const firedancer = @import("firedancer.zig");
const topo_run = @import("topo_run.zig");
const tile_run = @import("tile_run.zig");

// Re-export the canonical Shared from modules.zig so helpers can use it.
pub const Shared = @import("../mod/modules.zig").Shared;

/// Link the common Firedancer + Tickoni shim libraries for a supervisor
/// executable. Both x86_64 and aarch64 use the same 5 linkage calls;
/// aarch64 additionally links libc's `atomic` library.
fn linkSupervisorTarget(b: *std.Build, exe: *std.Build.Step.Compile, target: std.Build.ResolvedTarget, fd_lib_dir: []const u8) void {
    link_libs.linkTickoniCodec(b, exe, fd_lib_dir);
    firedancer.linkTickoniFiredancer(b, exe, fd_lib_dir);
    topo_run.linkTickoniTopoRun(b, exe, fd_lib_dir);
    tile_run.linkTickoniTileRun(b, exe, fd_lib_dir);
    link_libs.addTickoniSystemLibraries(b, exe, fd_lib_dir, &.{ "fd_disco", "fd_waltz", "fd_tango", "fd_ballet", "fd_util" });
    if (target.result.cpu.arch == .aarch64) {
        exe.root_module.linkSystemLibrary("atomic", .{});
    }
}

/// Create the supervisor executable.
pub fn createSupervisorExe(
    b: *std.Build,
    shared: Shared,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    fd_lib_dir: []const u8,
    build_tests: bool,
) *std.Build.Step.Compile {
    const main_mod = b.createModule(.{
        .root_source_file = b.path("src/app/tickoni/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "version", .module = shared.version },
            .{ .name = "runtime", .module = shared.runtime },
            .{ .name = "tiles", .module = shared.tiles },
            .{ .name = "c_abi", .module = shared.c_abi },
            .{ .name = "util", .module = shared.util },
            .{ .name = "topologies", .module = shared.topologies },
            .{ .name = "doctor_checks", .module = shared.doctor_checks },
            .{ .name = "doctor_output", .module = shared.doctor_output },
            .{ .name = "logger", .module = shared.logger },
        },
    });
    const exe = b.addExecutable(.{
        .name = "tickoni-supervisor",
        .root_module = main_mod,
    });
    linkRuntimeExe(b, exe, target, optimize, fd_lib_dir, .with_tile_entry);
    // SEC-20 post-initialization allocation guard: test builds on every OS
    // (see src/app/tickoni/alloc_guard.zig). It routes the libc heap and
    // page-mapping entry points through the guard, so it must never reach a
    // production binary.
    if (build_tests) {
        const os_file: ?[]const u8 = switch (target.result.os.tag) {
            .linux => if (target.result.isGnuLibC()) "src/tickoni/test/alloc_guard/tk_alloc_guard_linux.c" else null,
            .macos => "src/tickoni/test/alloc_guard/tk_alloc_guard_macos.c",
            .windows => "src/tickoni/test/alloc_guard/tk_alloc_guard_windows.c",
            else => null,
        };
        if (os_file) |file| exe.root_module.addCSourceFiles(.{
            .files = &.{ "src/tickoni/test/alloc_guard/tk_alloc_guard.c", file },
            .flags = &.{"-std=c17"},
        });
    }
    return exe;
}

/// Whether an executable links tile_run.c, the tile entry shim, which only an
/// executable that runs tiles needs.
const TileEntry = enum { with_tile_entry, without_tile_entry };

/// Link an executable against the Tickoni runtime: the Firedancer libraries
/// and every shim, the same way on each OS. The supervisor and the test-only
/// probe share this one recipe; only the supervisor runs tiles.
fn linkRuntimeExe(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    fd_lib_dir: []const u8,
    tile_entry: TileEntry,
) void {
    if (target.result.os.tag == .windows) {
        exe.root_module.linkLibrary(link_libs.addTickoniSupervisorShimLibrary(b, target, optimize));
        link_libs.addWindowsFdManifestFixups(b, exe, b.fmt("{s}/fd_windows_zig_supervisor_link.txt", .{fd_lib_dir}));
        link_libs.addTickoniSystemLibraries(b, exe, fd_lib_dir, &.{ "fd_disco", "fd_waltz", "fd_tango", "fd_ballet", "fd_util" });
        exe.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/libfd_zstd.a", .{fd_lib_dir}) });
    } else if (target.result.cpu.arch == .aarch64) {
        link_libs.linkTickoniCodec(b, exe, fd_lib_dir);
        firedancer.linkTickoniFiredancer(b, exe, fd_lib_dir);
        topo_run.linkTickoniTopoRun(b, exe, fd_lib_dir);
        if (tile_entry == .with_tile_entry) tile_run.linkTickoniTileRun(b, exe, fd_lib_dir);
        link_libs.addTickoniSystemLibraries(b, exe, fd_lib_dir, &.{ "fd_disco", "fd_waltz", "fd_tango", "fd_ballet", "fd_util" });
        exe.root_module.linkSystemLibrary("atomic", .{});
        exe.root_module.linkSystemLibrary("zstd", .{});
    } else {
        link_libs.linkTickoniCodec(b, exe, fd_lib_dir);
        firedancer.linkTickoniFiredancer(b, exe, fd_lib_dir);
        topo_run.linkTickoniTopoRun(b, exe, fd_lib_dir);
        if (tile_entry == .with_tile_entry) tile_run.linkTickoniTileRun(b, exe, fd_lib_dir);
        link_libs.addTickoniSystemLibraries(b, exe, fd_lib_dir, &.{ "fd_disco", "fd_waltz", "fd_tango", "fd_ballet", "fd_util" });
        exe.root_module.linkSystemLibrary("zstd", .{});
    }

    // Linux-only: memfd_create() for topology handoff (v2.25 orchestrator migration).
    if (target.result.os.tag == .linux) {
        exe.root_module.link_libc = true;
        exe.root_module.addIncludePath(b.path("src/tickoni/c_abi/include"));
    }
}

/// Create the test-only workspace probe executable (tk-wksp-probe): a second
/// OS process that tries to create a named workspace. See wksp_probe_main.zig.
pub fn createWkspProbeExe(
    b: *std.Build,
    shared: Shared,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    fd_lib_dir: []const u8,
) *std.Build.Step.Compile {
    const probe_mod = b.createModule(.{
        .root_source_file = b.path("src/tickoni/test/integration/wksp_probe_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "runtime", .module = shared.runtime },
            .{ .name = "c_abi", .module = shared.c_abi },
            .{ .name = "logger", .module = shared.logger },
        },
    });
    const exe = b.addExecutable(.{
        .name = "tk-wksp-probe",
        .root_module = probe_mod,
    });
    linkRuntimeExe(b, exe, target, optimize, fd_lib_dir, .without_tile_entry);
    return exe;
}

/// Create the CLI executable.
pub fn createCliExe(
    b: *std.Build,
    shared: Shared,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    fd_lib_dir: []const u8,
) *std.Build.Step.Compile {
    const cli_main_mod = b.createModule(.{
        .root_source_file = b.path("src/app/tickoni_cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "host", .module = shared.host },
            .{ .name = "doctor_output", .module = shared.doctor_output },
            .{ .name = "version", .module = shared.version },
        },
    });
    const cli_exe = b.addExecutable(.{
        .name = "tickoni",
        .root_module = cli_main_mod,
    });
    if (target.result.os.tag == .windows) {
        cli_exe.root_module.linkLibrary(link_libs.addTickoniCodecShimLibrary(b, target, optimize, "tickoni-codec-shims"));
        link_libs.addWindowsFdManifestFixups(b, cli_exe, b.fmt("{s}/fd_windows_zig_codec_link.txt", .{fd_lib_dir}));
        link_libs.addTickoniSystemLibraries(b, cli_exe, fd_lib_dir, &.{ "fd_ballet", "fd_util" });
        cli_exe.root_module.linkSystemLibrary("crypt32", .{ .use_pkg_config = .no });
    } else {
        link_libs.linkTickoniCodec(b, cli_exe, fd_lib_dir);
    }
    return cli_exe;
}

/// Create the top-level "check" build step.
///
/// Compiles all C shim files without full link dependencies. This is what
/// CI's lint-check-tk runs to validate syntax before the full build.
pub fn createCheckStep(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
) *std.Build.Step {
    const check_step = b.step(
        "lint-check-tk",
        "Check Zig + C compilation without full link dependencies",
    );
    const cache_o_dir = "build/.zig-cache/o";
    const ensure_dir = b.addSystemCommand(&.{ "mkdir", "-p", cache_o_dir });
    check_step.dependOn(&ensure_dir.step);

    // The OS statistics probe has no Firedancer dependency, so all three
    // implementations are compiled for their own targets on every host: the
    // macOS and Windows ones cannot be run here, but they cannot rot unseen.
    // The per-OS allocation guard files (test builds only) are checked the
    // same way.
    const os_checks = [_]struct { target: []const u8, dir: []const u8, file: []const u8 }{
        .{ .target = "x86_64-linux-gnu", .dir = "src/tickoni/c_abi/shim", .file = "tk_os_stats_linux.c" },
        .{ .target = "aarch64-macos", .dir = "src/tickoni/c_abi/shim", .file = "tk_os_stats_macos.c" },
        .{ .target = "x86_64-windows-gnu", .dir = "src/tickoni/c_abi/shim", .file = "tk_os_stats_windows.c" },
        .{ .target = "x86_64-linux-gnu", .dir = "src/tickoni/c_abi/shim", .file = "tk_wake_linux.c" },
        .{ .target = "aarch64-macos", .dir = "src/tickoni/c_abi/shim", .file = "tk_wake_macos.c" },
        .{ .target = "x86_64-windows-gnu", .dir = "src/tickoni/c_abi/shim", .file = "tk_wake_windows.c" },
        .{ .target = "x86_64-linux-gnu", .dir = "src/tickoni/test/alloc_guard", .file = "tk_alloc_guard_linux.c" },
        .{ .target = "aarch64-macos", .dir = "src/tickoni/test/alloc_guard", .file = "tk_alloc_guard_macos.c" },
        .{ .target = "x86_64-windows-gnu", .dir = "src/tickoni/test/alloc_guard", .file = "tk_alloc_guard_windows.c" },
        .{ .target = "aarch64-macos", .dir = "src/tickoni/test/alloc_guard", .file = "tk_alloc_guard.c" },
        .{ .target = "x86_64-windows-gnu", .dir = "src/tickoni/test/alloc_guard", .file = "tk_alloc_guard.c" },
    };
    for (os_checks) |os_check| {
        const c_check = b.addSystemCommand(&.{
            "sh", "-c",
            b.fmt(
                "zig cc -target {s} -std=c17 -Wall -Wextra -Werror -c {s}/{s} -o {s}/{s}.{s}.o 2>&1",
                .{ os_check.target, os_check.dir, os_check.file, cache_o_dir, os_check.file, os_check.target },
            ),
        });
        c_check.step.dependOn(&ensure_dir.step);
        check_step.dependOn(&c_check.step);
    }

    const shim_c_flags = std.mem.join(b.allocator, " ", shims.shimCFlagsFor(target.result)) catch @panic("OOM");
    inline for (shims.shim_c_files) |shim_file| {
        const c_check = b.addSystemCommand(&.{
            "sh", "-c",
            b.fmt(
                "zig cc -target {s} -c -I src -I src/util/shmem -I src/util/wksp -std=c17 -UBMI2 -ULZCNT -DFD_HAS_HOSTED=1 {s} -o {s}/{s}.o {s} 2>&1",
                .{
                    shims.buildTriple(b, target),
                    shim_c_flags,
                    cache_o_dir,
                    shim_file,
                    b.fmt("src/tickoni/c_abi/shim/{s}", .{shim_file}),
                },
            ),
        });
        c_check.step.dependOn(&ensure_dir.step);
        check_step.dependOn(&c_check.step);
    }
    {
        const getrandom_check = b.addSystemCommand(&.{
            "sh", "-c",
            b.fmt(
                "zig cc -target {s} -c -I src -I src/util -I src/disco -I src/ballet -std=c17 -DFD_HAS_HOSTED=1 {s} -o {s}/test_fd_shmem_getrandom.o {s} 2>&1",
                .{
                    shims.buildTriple(b, target),
                    shim_c_flags,
                    cache_o_dir,
                    "src/util/shmem/test_fd_shmem_getrandom.c",
                },
            ),
        });
        getrandom_check.step.dependOn(&ensure_dir.step);
        check_step.dependOn(&getrandom_check.step);
    }
    return check_step;
}

/// Fixture directories and proto files to verify.
const fixture_dirs = [_][]const u8{
    "src/tickoni/test/fixtures/investment/scenarios",
    "src/tickoni/test/fixtures/portfolio",
    "src/tickoni/schema/proto/classification/classification.proto",
    "src/tickoni/schema/proto/consumer_money/thesis.proto",
    "src/tickoni/schema/proto/consumer_money/basket.proto",
};

/// Create the fixture path verification step.
pub fn createVerifyFixtureStep(
    b: *std.Build,
    check_step: *std.Build.Step,
) void {
    const verify_fixture_step = b.step(
        "verify-fixture-paths",
        "Verify all fixture paths exist",
    );
    verify_fixture_step.dependOn(check_step);
    inline for (fixture_dirs) |path| {
        const exists = b.addSystemCommand(&.{ "test", "-e", path });
        exists.step.dependOn(check_step);
    }
}
