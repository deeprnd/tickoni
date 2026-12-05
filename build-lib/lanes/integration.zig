/// Integration module creation and test lane strategy.
///
/// Module creation is delegated to the ModuleFactory in factory.zig.
/// This file owns only the integration test registration (strategy).
const std = @import("std");
const factory = @import("../factory.zig");
const link_libs = @import("../lib/link_libs.zig");
const firedancer = @import("../lib/firedancer.zig");
const topo_run = @import("../lib/topo_run.zig");
const shims = @import("../lib/shims.zig");

// Re-export the canonical types so callers can pass them directly.
pub const Shared = @import("../mod/modules.zig").Shared;
pub const Tm = @import("../mod/test_modules.zig").TestModules;

/// Integration modules — the cross-referencing graph passed to strategy().
pub const IntegrationModules = factory.IntegrationModules;

/// Create the cross-referencing module graph for integration tests
/// using the shared ModuleFactory.
pub fn createIntModules(
    b: *std.Build,
    shared: Shared,
    tm: Tm,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    exe: *std.Build.Step.Compile,
) IntegrationModules {
    var m = factory.ModuleFactory.init(b, shared, tm, target, optimize);
    return m.createIntModules(exe);
}

/// Which subset of integration tests to register.
///
/// infra_tile = infrastructure layer, one file per tile (`test_tile_*.zig`).
/// infra_process = infrastructure layer, everything else: supervisor,
///         topology, Tango links, CPU placement, stem heartbeat, mock server
///         infrastructure, model tile HTTP.
/// domain = financial domain: investment policy, allowed/blocked trades,
///          replay, decision cards.
/// all = infra_tile, then infra_process, then domain, in one sequential chain.
pub const LaneKind = enum {
    all,
    infra_tile,
    infra_process,
    domain,
};

fn addIntegrationTest(b: *std.Build, logger_mod: *std.Build.Module, log_names_mod: *std.Build.Module, options: std.Build.TestOptions) *std.Build.Step.Compile {
    var configured = options;
    configured.root_module.addImport("logger", logger_mod);
    configured.root_module.addImport("integration_log", log_names_mod);
    configured.test_runner = .{
        .path = b.path("src/tickoni/test/integration/fail_fast_runner.zig"),
        .mode = .simple,
    };
    return b.addTest(configured);
}

/// Domain-only binaries do not link the process shim through topo_run.
fn linkRunnerOsShim(step: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    step.root_module.addCSourceFiles(.{
        .files = &.{"src/tickoni/c_abi/shim/os.c"},
        .flags = shims.shimCFlagsFor(target.result),
    });
    if (target.result.os.tag == .windows) step.root_module.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
}

/// Maximum number of test binaries in the combined integration lane.
const max_run_count: usize = 37;

/// Register integration tests for the requested lane kind.
pub fn strategy(
    b: *std.Build,
    int_mods: IntegrationModules,
    kind: LaneKind,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    fd_lib_dir: []const u8,
    integration_step: *std.Build.Step,
    exe_install: *std.Build.Step.InstallArtifact,
) void {
    var test_runs: [max_run_count]*std.Build.Step.Run = undefined;
    var test_run_count: usize = 0;

    // stem_liveness — CNC-liveness assertions shared by the infra roots that
    // start stem-tile topologies (test_stem_heartbeat, test_tile_tkagnt).
    const stem_liveness_mod = b.createModule(.{
        .root_source_file = b.path("src/tickoni/test/integration/stem_liveness.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "runtime", .module = int_mods.shared_runtime },
            .{ .name = "c_abi", .module = int_mods.shared_c_abi },
            .{ .name = "util", .module = int_mods.shared_util },
            .{ .name = "supervisor", .module = int_mods.supervisor_named_mod },
        },
    });

    // ingest_harness — the external producer on tkings's input link, its only
    // source in every topology: payment events for the event spine and minimal topologies and
    // agent-request events for the agent topologies.
    const ingest_harness_mod = b.createModule(.{
        .root_source_file = b.path("src/tickoni/test/integration/ingest_harness.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "runtime", .module = int_mods.shared_runtime },
            .{ .name = "c_abi", .module = int_mods.shared_c_abi },
            .{ .name = "capability", .module = int_mods.shared_capability },
            .{ .name = "tiles", .module = int_mods.shared_tiles },
            .{ .name = "supervisor", .module = int_mods.supervisor_named_mod },
        },
    });

    // metrics_scrape — /metrics HTTP GET and series lookup, shared by the infra
    // roots that start a topology with a metric tile (test_tile_metric,
    // test_tile_tkagnt).
    const metrics_scrape_mod = b.createModule(.{
        .root_source_file = b.path("src/tickoni/test/integration/metrics_scrape.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "util", .module = int_mods.shared_util },
        },
    });

    // infra_imports — shared by infra test files that use supervisor/topology.
    const infra_imports = [_]std.Build.Module.Import{
        .{ .name = "runtime", .module = int_mods.shared_runtime },
        .{ .name = "c_abi", .module = int_mods.shared_c_abi },
        .{ .name = "capability", .module = int_mods.shared_capability },
        .{ .name = "tiles", .module = int_mods.shared_tiles },
        .{ .name = "audit", .module = int_mods.shared_audit },
        .{ .name = "util", .module = int_mods.shared_util },
        .{ .name = "supervisor", .module = int_mods.supervisor_named_mod },
        .{ .name = "topologies", .module = int_mods.shared_topologies },
        .{ .name = "audit_consts", .module = int_mods.shared_audit_consts },
        .{ .name = "stem_liveness", .module = stem_liveness_mod },
        .{ .name = "ingest_harness", .module = ingest_harness_mod },
        .{ .name = "metrics_scrape", .module = metrics_scrape_mod },
    };

    // ------------------------------------------------------------------
    // Infra tests
    // ------------------------------------------------------------------
    const register_infra_tile: bool = switch (kind) {
        .all => true,
        .infra_tile => true,
        .infra_process => false,
        .domain => false,
    };
    const register_infra_process: bool = switch (kind) {
        .all => true,
        .infra_tile => false,
        .infra_process => true,
        .domain => false,
    };

    // Process-mode files share infra_imports. Tile files exercise one tile each;
    // process files exercise the supervisor, topology and links.
    const infra_tile_files: []const []const u8 = &.{
        "src/tickoni/test/integration/test_tile_metric.zig",
        "src/tickoni/test/integration/test_tile_tkgate.zig",
        "src/tickoni/test/integration/test_tile_tkterm.zig",
        "src/tickoni/test/integration/test_tile_tkings.zig",
        "src/tickoni/test/integration/test_tile_tkaudt.zig",
        "src/tickoni/test/integration/test_tile_tknorm.zig",
        "src/tickoni/test/integration/test_tile_tkdedu.zig",
        "src/tickoni/test/integration/test_tile_tkpoly.zig",
        "src/tickoni/test/integration/test_tile_tkdiag.zig",
        "src/tickoni/test/integration/test_tile_tkmodl.zig",
        "src/tickoni/test/integration/test_tile_tkagnt.zig",
        "src/tickoni/test/integration/test_tile_tkcase.zig",
        "src/tickoni/test/integration/test_tile_tkrepl.zig",
        "src/tickoni/test/integration/test_tile_tkdisp.zig",
        "src/tickoni/test/integration/test_tile_tkport.zig",
        "src/tickoni/test/integration/test_tile_tktool.zig",
        "src/tickoni/test/integration/test_tile_tkadpt.zig",
    };
    const infra_process_files: []const []const u8 = &.{
        "src/tickoni/test/integration/test_process_logs.zig",
        "src/tickoni/test/integration/test_process_wksp_exclusive_create.zig",
        "src/tickoni/test/integration/test_process_topology.zig",
        "src/tickoni/test/integration/test_process_pipeline.zig",
        "src/tickoni/test/integration/test_process_shutdown_reap.zig",
        "src/tickoni/test/integration/test_process_cpu_placement.zig",
        "src/tickoni/test/integration/test_process_fixture_parity.zig",
        "src/tickoni/test/integration/test_link_bounds.zig",
        "src/tickoni/test/integration/test_minimal_setup.zig",
        "src/tickoni/test/integration/test_stem_heartbeat.zig",
        "src/tickoni/test/integration/test_process_alloc_guard.zig",
    };

    const infra_file_groups = [_]struct { enabled: bool, files: []const []const u8 }{
        .{ .enabled = register_infra_tile, .files = infra_tile_files },
        .{ .enabled = register_infra_process, .files = infra_process_files },
    };

    for (infra_file_groups) |group| {
        if (!group.enabled) continue;
        for (group.files) |path| {
            const test_bin = addIntegrationTest(b, int_mods.shared_logger, int_mods.shared_integration_log, .{
                .root_module = b.createModule(.{
                    .root_source_file = b.path(path),
                    .target = target,
                    .optimize = optimize,
                    .imports = &infra_imports,
                }),
            });
            link_libs.linkTickoniCodec(b, test_bin, fd_lib_dir);
            firedancer.linkTickoniFiredancer(b, test_bin, fd_lib_dir);
            topo_run.linkTickoniTopoRun(b, test_bin, fd_lib_dir);
            // libfd_waltz.a contains fd_http_server.o, which references ZSTD.
            test_bin.root_module.addObjectFile(.{
                .cwd_relative = b.fmt("{s}/libfd_zstd.a", .{fd_lib_dir}),
            });
            test_runs[test_run_count] = shims.addPlainTestRun(b, test_bin);
            test_runs[test_run_count].step.dependOn(&exe_install.step);
            test_run_count += 1;
        }
    }

    if (register_infra_process) {
        // Mock servers + model tile HTTP (series — two binaries, one step).
        const mock_servers_test = addIntegrationTest(b, int_mods.shared_logger, int_mods.shared_integration_log, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tickoni/test/mocks/test_mock_servers.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "mock_http_support", .module = int_mods.mock_http_support_mod },
                    .{ .name = "mock_broker_market_server", .module = int_mods.mock_broker_market_server_mod },
                    .{ .name = "mock_openai_server", .module = int_mods.mock_openai_server_mod },
                },
            }),
        });
        firedancer.linkTickoniFiredancer(b, mock_servers_test, fd_lib_dir);

        const model_http_backend_test = addIntegrationTest(b, int_mods.shared_logger, int_mods.shared_integration_log, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(
                    "src/tickoni/test/integration/test_model_http_backend.zig",
                ),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "model", .module = int_mods.model_int_mod },
                    .{ .name = "mock_http_support", .module = int_mods.mock_http_support_mod },
                    .{ .name = "mock_openai_server", .module = int_mods.mock_openai_server_mod },
                },
            }),
        });
        link_libs.linkTickoniCodec(b, model_http_backend_test, fd_lib_dir);
        firedancer.linkTickoniFiredancer(b, model_http_backend_test, fd_lib_dir);

        test_runs[test_run_count] = shims.addPlainTestRunSeries(
            b,
            &.{ mock_servers_test, model_http_backend_test },
        );
        test_run_count += 1;
    }

    // ------------------------------------------------------------------
    // Domain tests (7)
    // ------------------------------------------------------------------
    const register_domain: bool = switch (kind) {
        .all => true,
        .infra_tile => false,
        .infra_process => false,
        .domain => true,
    };

    if (register_domain) {
        // 1. Investment replay — full domain stack.
        const replay_integration_test = addIntegrationTest(b, int_mods.shared_logger, int_mods.shared_integration_log, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(
                    "src/tickoni/test/integration/test_investment_replay.zig",
                ),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "adapter", .module = int_mods.adapter_int_mod },
                    .{ .name = "runtime", .module = int_mods.shared_runtime },
                    .{ .name = "audit", .module = int_mods.shared_audit },
                    .{ .name = "basket", .module = int_mods.shared_basket },
                    .{ .name = "investment_audit", .module = int_mods.investment_audit_int_mod },
                    .{ .name = "investment_fixture", .module = int_mods.investment_fixture_mod },
                    .{ .name = "investment_support", .module = int_mods.investment_support_int_mod },
                    .{ .name = "model", .module = int_mods.model_int_mod },
                    .{ .name = "portfolio", .module = int_mods.shared_portfolio },
                    .{ .name = "replay", .module = int_mods.replay_int_mod },
                    .{ .name = "thesis", .module = int_mods.shared_thesis },
                    .{ .name = "tkpoly", .module = int_mods.tkpoly_int_mod },
                    .{ .name = "tool", .module = int_mods.tool_int_mod },
                    .{ .name = "trade_ticket", .module = int_mods.shared_trade_ticket },
                    .{ .name = "tkcase", .module = int_mods.case_int_mod },
                    .{ .name = "tkdisp", .module = int_mods.disp_int_mod },
                    .{ .name = "tkagnt", .module = int_mods.agent_int_mod },
                },
            }),
        });
        link_libs.linkTickoniCodec(b, replay_integration_test, fd_lib_dir);
        linkRunnerOsShim(replay_integration_test, target);
        test_runs[test_run_count] = shims.addPlainTestRun(b, replay_integration_test);
        test_run_count += 1;

        // 2. Investment decision cards.
        const decision_cards_integration_test = addIntegrationTest(b, int_mods.shared_logger, int_mods.shared_integration_log, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(
                    "src/tickoni/test/integration/test_investment_decision_cards.zig",
                ),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "investment_fixture", .module = int_mods.investment_fixture_mod },
                    .{ .name = "investment_support", .module = int_mods.investment_support_int_mod },
                },
            }),
        });
        link_libs.linkTickoniCodec(b, decision_cards_integration_test, fd_lib_dir);
        linkRunnerOsShim(decision_cards_integration_test, target);
        test_runs[test_run_count] = shims.addPlainTestRun(b, decision_cards_integration_test);
        test_run_count += 1;

        // 3. Investment allowed trade.
        const allowed_trade_test = addIntegrationTest(b, int_mods.shared_logger, int_mods.shared_integration_log, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(
                    "src/tickoni/test/integration/test_investment_allowed_trade.zig",
                ),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "adapter", .module = int_mods.adapter_int_mod },
                    .{ .name = "model", .module = int_mods.model_int_mod },
                    .{ .name = "portfolio", .module = int_mods.shared_portfolio },
                    .{ .name = "thesis", .module = int_mods.shared_thesis },
                    .{ .name = "trade_ticket", .module = int_mods.shared_trade_ticket },
                    .{ .name = "investment_support", .module = int_mods.investment_support_int_mod },
                    .{ .name = "tkagnt", .module = int_mods.agent_int_mod },
                    .{ .name = "tkcase", .module = int_mods.case_int_mod },
                    .{ .name = "tkdisp", .module = int_mods.disp_int_mod },
                    .{ .name = "tkpoly", .module = int_mods.tkpoly_int_mod },
                },
            }),
        });
        link_libs.linkTickoniCodec(b, allowed_trade_test, fd_lib_dir);
        linkRunnerOsShim(allowed_trade_test, target);
        test_runs[test_run_count] = shims.addPlainTestRun(b, allowed_trade_test);
        test_run_count += 1;

        // 4. Investment blocked limits.
        const blocked_limits_test = addIntegrationTest(b, int_mods.shared_logger, int_mods.shared_integration_log, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(
                    "src/tickoni/test/integration/test_investment_blocked_limits.zig",
                ),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "adapter", .module = int_mods.adapter_int_mod },
                    .{ .name = "audit", .module = int_mods.shared_audit },
                    .{ .name = "investment_audit", .module = int_mods.investment_audit_int_mod },
                    .{ .name = "model", .module = int_mods.model_int_mod },
                    .{ .name = "portfolio", .module = int_mods.shared_portfolio },
                    .{ .name = "replay", .module = int_mods.replay_int_mod },
                    .{ .name = "thesis", .module = int_mods.shared_thesis },
                    .{ .name = "trade_ticket", .module = int_mods.shared_trade_ticket },
                    .{ .name = "investment_support", .module = int_mods.investment_support_int_mod },
                    .{ .name = "tkagnt", .module = int_mods.agent_int_mod },
                    .{ .name = "tkcase", .module = int_mods.case_int_mod },
                    .{ .name = "tkdisp", .module = int_mods.disp_int_mod },
                    .{ .name = "tkpoly", .module = int_mods.tkpoly_int_mod },
                },
            }),
        });
        link_libs.linkTickoniCodec(b, blocked_limits_test, fd_lib_dir);
        linkRunnerOsShim(blocked_limits_test, target);
        test_runs[test_run_count] = shims.addPlainTestRun(b, blocked_limits_test);
        test_run_count += 1;

        // 5. Investment input policy denials.
        const input_denials_test = addIntegrationTest(b, int_mods.shared_logger, int_mods.shared_integration_log, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(
                    "src/tickoni/test/integration/test_investment_input_policy_denials.zig",
                ),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "adapter", .module = int_mods.adapter_int_mod },
                    .{ .name = "portfolio", .module = int_mods.shared_portfolio },
                    .{ .name = "thesis", .module = int_mods.shared_thesis },
                    .{ .name = "tkpoly", .module = int_mods.tkpoly_int_mod },
                    .{ .name = "tool", .module = int_mods.tool_int_mod },
                    .{ .name = "trade_ticket", .module = int_mods.shared_trade_ticket },
                    .{ .name = "investment_support", .module = int_mods.investment_support_int_mod },
                },
            }),
        });
        link_libs.linkTickoniCodec(b, input_denials_test, fd_lib_dir);
        linkRunnerOsShim(input_denials_test, target);
        test_runs[test_run_count] = shims.addPlainTestRun(b, input_denials_test);
        test_run_count += 1;

        // 6. Investment restricted instrument.
        const restricted_instrument_test = addIntegrationTest(b, int_mods.shared_logger, int_mods.shared_integration_log, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(
                    "src/tickoni/test/integration/test_investment_restricted_instrument.zig",
                ),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "audit", .module = int_mods.shared_audit },
                    .{ .name = "basket", .module = int_mods.shared_basket },
                    .{ .name = "investment_audit", .module = int_mods.investment_audit_int_mod },
                    .{ .name = "replay", .module = int_mods.replay_int_mod },
                    .{ .name = "thesis", .module = int_mods.shared_thesis },
                    .{ .name = "investment_support", .module = int_mods.investment_support_int_mod },
                    .{ .name = "tkagnt", .module = int_mods.agent_int_mod },
                    .{ .name = "tkcase", .module = int_mods.case_int_mod },
                    .{ .name = "tkdisp", .module = int_mods.disp_int_mod },
                    .{ .name = "tkpoly", .module = int_mods.tkpoly_int_mod },
                },
            }),
        });
        link_libs.linkTickoniCodec(b, restricted_instrument_test, fd_lib_dir);
        linkRunnerOsShim(restricted_instrument_test, target);
        test_runs[test_run_count] = shims.addPlainTestRun(b, restricted_instrument_test);
        test_run_count += 1;

        // 7. Investment fixture system suite (allowed, oversized-blocked, restricted).
        // Absorbed from test/fixtures/investment/mod.zig::runSystemSuite().
        const system_suite_test = addIntegrationTest(b, int_mods.shared_logger, int_mods.shared_integration_log, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(
                    "src/tickoni/test/integration/test_investment_fixture_system_suite.zig",
                ),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "investment_fixture", .module = int_mods.investment_fixture_mod },
                    .{ .name = "investment_support", .module = int_mods.investment_support_int_mod },
                    .{ .name = "util", .module = int_mods.shared_util },
                },
            }),
        });
        system_suite_test.root_module.addCSourceFiles(.{
            .files = &.{"src/tickoni/c_abi/shim/os.c"},
            .flags = shims.shimCFlagsFor(target.result),
        });
        // os.c uses FD_HAS_LINUX / FD_HAS_MACOS / FD_HAS_WINDOWS to select
        // the platform block; add the platform define via addCMacro so it
        // stays in sync with shimCFlagsFor if the function changes.
        switch (target.result.os.tag) {
            .linux => system_suite_test.root_module.addCMacro("FD_HAS_LINUX", "1"),
            .macos => system_suite_test.root_module.addCMacro("FD_HAS_MACOS", "1"),
            .windows => system_suite_test.root_module.addCMacro("FD_HAS_WINDOWS", "1"),
            else => {},
        }
        if (target.result.os.tag == .windows) {
            system_suite_test.root_module.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
        }
        link_libs.linkTickoniCodec(b, system_suite_test, fd_lib_dir);
        test_runs[test_run_count] = shims.addPlainTestRun(b, system_suite_test);
        test_run_count += 1;
    }

    // Chain sequential execution only for the populated entries.
    for (test_runs[0..test_run_count], 0..) |run, idx| {
        // Inherit stdout/stderr to parent so pipe buffers never fill up
        // across the 15-test integration chain.
        run.stdio = .inherit;
        if (idx > 0) run.step.dependOn(&test_runs[idx - 1].step);
        integration_step.dependOn(&run.step);
    }
}
