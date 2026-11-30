/// Test-lane coordinator: wires unit, integration, system, and cov lanes
/// into build.zig so the coordinator stays under 60 lines.
///
/// This is a thin bridge — all logic lives in build-lib/lanes/* and
/// build-lib/factory.zig.
const std = @import("std");
const lane = @import("lane.zig");
const build_lane = @import("lanes/unit.zig");
const integration_lane = @import("lanes/integration.zig");
const system_lane = @import("lanes/system.zig");
const perf_lane = @import("lanes/perf.zig");
const cov_lane = @import("lanes/cov.zig");
const cli_lane = @import("lanes/cli.zig");
const c_asan_lane = @import("lanes/c_asan.zig");

const modules = @import("mod/modules.zig");
const test_modules = @import("mod/test_modules.zig");

/// Register unit and integration lanes (behind -Dtest).
pub fn registerTestLanes(
    b: *std.Build,
    shared: modules.Shared,
    tm: test_modules.TestModules,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    fd_lib_dir: []const u8,
    exe: *std.Build.Step.Compile,
    exe_install: *std.Build.Step.InstallArtifact,
    cli_exe_install: *std.Build.Step.InstallArtifact,
) void {
    // Unit tests (no top-level "test" step — run test-unit-tk instead)
    build_lane.strategy(b, shared, tm, target, optimize, fd_lib_dir, exe_install);

    // The same C unit tests built with clang ASan+UBSan (security lane).
    c_asan_lane.register(b, target);

    // CLI lane — unit tests + integration tests.
    cli_lane.strategy(b, target, optimize, fd_lib_dir, shared, cli_exe_install);

    // Integration modules
    const int_mods = integration_lane.createIntModules(b, shared, tm, target, optimize, exe);

    // Supervisor binary must exist at prefix before process-mode tests
    // spawn it (tile_exe_path = "build/zig-out/bin/tickoni-supervisor").

    // Infra tile lane — one test file per tile.
    const integration_infra_tile_step = b.step(
        "test-integration-tk-infra-tile",
        "Run Tickoni per-tile infrastructure integration tests",
    );
    integration_infra_tile_step.dependOn(&exe_install.step);
    integration_lane.strategy(b, int_mods, .infra_tile, target, optimize, fd_lib_dir, integration_infra_tile_step, exe_install);

    // Infra process lane — supervisor, topology, Tango links, mock servers.
    const integration_infra_process_step = b.step(
        "test-integration-tk-infra-process",
        "Run Tickoni process-level infrastructure integration tests",
    );
    integration_infra_process_step.dependOn(&exe_install.step);
    integration_lane.strategy(b, int_mods, .infra_process, target, optimize, fd_lib_dir, integration_infra_process_step, exe_install);

    // Domain lane — investment policy, allowed/blocked trades, replay.
    const integration_domain_step = b.step(
        "test-integration-tk-domain",
        "Run Tickoni domain integration tests",
    );
    integration_lane.strategy(b, int_mods, .domain, target, optimize, fd_lib_dir, integration_domain_step, exe_install);

    // Combined lane — infra tile, infra process, then domain, in one
    // sequential chain. The tile and process lanes both spawn tile processes
    // that share ports and workspaces, so they must never run concurrently.
    const integration_step = b.step(
        "test-integration-tk",
        "Run all Tickoni integration tests (infra tile, infra process, domain)",
    );
    integration_step.dependOn(&exe_install.step);
    integration_lane.strategy(b, int_mods, .all, target, optimize, fd_lib_dir, integration_step, exe_install);

    const system_step = b.step("test-system", "Run all src/tickoni/test/system proofs");
    system_lane.strategy(b, .{
        .investment_fixture_mod = int_mods.investment_fixture_mod,
        .investment_support_int_mod = int_mods.investment_support_int_mod,
        .fd_lib_dir = fd_lib_dir,
    }, target, optimize, system_step);
}

/// Register the coverage lane (always available).
pub fn registerCovLane(
    b: *std.Build,
    cov_step: *std.Build.Step,
    shared: modules.Shared,
    tm: test_modules.TestModules,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    fd_lib_dir: []const u8,
) void {
    cov_lane.strategy(b, cov_step, shared, tm, target, optimize, fd_lib_dir);
}
