/// Shared module declarations — extracted from build.zig.
/// Single-instance modules used by both the exe and test binaries.
const std = @import("std");
const release = @import("../lib/release.zig");

pub const Shared = struct {
    c_abi: *std.Build.Module,
    util: *std.Build.Module,
    logger: *std.Build.Module,
    integration_log: *std.Build.Module,
    runtime: *std.Build.Module,
    topologies: *std.Build.Module,
    agent_decision: *std.Build.Module,
    replay_decision: *std.Build.Module,
    portfolio_stub: *std.Build.Module,
    audit_schema: *std.Build.Module,
    audit_consts: *std.Build.Module,
    audit_mod: *std.Build.Module,
    currency: *std.Build.Module,
    audit_codec: *std.Build.Module,
    audit: *std.Build.Module,
    host: *std.Build.Module,
    version: *std.Build.Module,
    version_opts: *std.Build.Step.Options,
    fixture_paths: *std.Build.Module,
    doctor_checks: *std.Build.Module,
    doctor_output: *std.Build.Module,
    classification: *std.Build.Module,
    gics: *std.Build.Module,
    capability: *std.Build.Module,
    thesis: *std.Build.Module,
    catalog_schema: *std.Build.Module,
    catalog: *std.Build.Module,
    basket: *std.Build.Module,
    portfolio: *std.Build.Module,
    tiles: *std.Build.Module,
    tile_registry: *std.Build.Module,
    tkpoly_bounded: *std.Build.Module,
};

pub fn modules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, zig_version: []const u8, build_tests: bool) Shared {
    // Release identity (doc/knowledge/version-identity.md, section 1): from
    // git, or from -Dversion/-Dcommit for a source archive. Any failure stops
    // the build; nothing defaults.
    const ident = release.resolve(b.allocator, .{
        .git = release.fromGit(b),
        .version_override = b.option([]const u8, "version", "Release version (SemVer 2.0.0); only for builds without git, together with -Dcommit"),
        .commit_override = b.option([]const u8, "commit", "Full source commit id; only for builds without git, together with -Dversion"),
        .release = b.option(bool, "release", "Release build: requires a clean tree exactly at a v* tag") orelse false,
    }) catch |err| std.process.fatal("release identity: {t}", .{err});
    const triple = std.zig.target.linuxTriple(b.allocator, target.result.cpu.arch, target.result.os.tag, target.result.abi) catch @panic("OOM");
    const build_id = release.buildId(b.allocator, triple, @tagName(optimize), ident.commit) catch @panic("OOM");

    // The runtime module's build options: the test-build gate
    // (runtime/test_build.zig) and this binary's release identity
    // (runtime/release.zig), which the supervisor writes into TopologySpec and
    // every child checks against its own.
    const tk_gen_fixtures = b.option(bool, "tk-gen-fixtures", "Generate audit fixtures during test run") orelse false;
    const runtime_opts = b.addOptions();
    // TK_TEST_BUILD marks a test build for code that runs in the supervisor
    // EXECUTABLE rather than in a test binary. `-Dtest=true` is what the test
    // lanes build with (build.zig only registers them under that flag), so it
    // is false for a plain production `just build`.
    runtime_opts.addOption(bool, "TK_TEST_BUILD", build_tests);
    // TK_GEN_FIXTURES (-Dtk-gen-fixtures=true, `just gen-audit-fixtures`)
    // lets the fixture-writing tests rewrite their committed fixtures; without
    // it they only compare (rt.test_build.gen_fixtures).
    runtime_opts.addOption(bool, "TK_GEN_FIXTURES", tk_gen_fixtures);
    runtime_opts.addOption([]const u8, "RELEASE_VERSION", ident.version);
    runtime_opts.addOption([]const u8, "RELEASE_COMMIT", ident.commit);
    const runtime_opts_mod = runtime_opts.createModule();

    // audit_mod must be created before c_abi_mod because c_abi imports it.
    const audit_c_step = b.addTranslateC(.{
        .root_source_file = b.path("src/tickoni/c_abi/shim/audit_schema.h"),
        .target = target,
        .optimize = optimize,
    });
    const audit_mod = audit_c_step.createModule();

    // The shared currency enum (values from tk_currency.h via audit_mod).
    // c_abi re-exports it so tiles and the app reach it as c_abi.currency.
    const currency_mod = b.addModule("currency", .{
        .root_source_file = b.path("src/tickoni/schema/currency/currency.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit_mod", .module = audit_mod },
        },
    });

    // The shared GICS sector enum (values from tk_gics.h via audit_mod).
    // classification derives its known sector list from it.
    const gics_mod = b.addModule("gics", .{
        .root_source_file = b.path("src/tickoni/schema/gics/gics.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit_mod", .module = audit_mod },
        },
    });

    const c_abi_mod = b.addModule("c_abi", .{
        .root_source_file = b.path("src/tickoni/c_abi/c_abi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit_mod", .module = audit_mod },
            .{ .name = "currency", .module = currency_mod },
            .{ .name = "gics", .module = gics_mod },
        },
    });
    if (target.result.os.tag == .windows) c_abi_mod.linkSystemLibrary("advapi32", .{ .use_pkg_config = .no });
    const util_mod = b.addModule("util", .{
        .root_source_file = b.path("src/tickoni/util/util.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "c_abi", .module = c_abi_mod },
        },
    });
    const logger_mod = b.addModule("logger", .{
        .root_source_file = b.path("src/tickoni/logger.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "util", .module = util_mod },
        },
    });
    const integration_log_mod = b.addModule("integration_log", .{
        .root_source_file = b.path("src/tickoni/runtime/integration_log.zig"),
        .target = target,
        .optimize = optimize,
    });
    const runtime_mod = b.addModule("runtime", .{
        .root_source_file = b.path("src/tickoni/runtime/mod.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "c_abi", .module = c_abi_mod },
            .{ .name = "util", .module = util_mod },
            .{ .name = "logger", .module = logger_mod },
            .{ .name = "integration_log", .module = integration_log_mod },
            // runtime/test_build.zig owns the project-wide test-build gate.
            .{ .name = "build_options", .module = runtime_opts_mod },
        },
    });
    const topologies_named_mod = b.addModule("topologies", .{
        .root_source_file = b.path("src/app/tickoni/topologies.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "runtime", .module = runtime_mod },
            // Link sizes for the agent graph come from the C wire headers.
            .{ .name = "audit_mod", .module = audit_mod },
        },
    });
    const audit_consts_mod = b.addModule("audit_consts", .{
        .root_source_file = b.path("src/tickoni/codec/audit/audit_consts.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit_mod", .module = audit_mod },
        },
    });
    const audit_schema_mod = b.addModule("audit_schema", .{
        .root_source_file = b.path("src/tickoni/schema/audit/audit.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit_mod", .module = audit_mod },
        },
    });
    const audit_codec_mod = b.addModule("audit_codec", .{
        .root_source_file = b.path("src/tickoni/codec/audit.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "c_abi", .module = c_abi_mod },
            .{ .name = "audit_schema", .module = audit_schema_mod },
            .{ .name = "audit_mod", .module = audit_mod },
            .{ .name = "audit_consts", .module = audit_consts_mod },
            .{ .name = "runtime", .module = runtime_mod },
        },
    });
    // Standalone build-module for C interop with tk_audit_stem.c.
    // Not a submodule of c_abi (that would create module-root conflicts)
    // but importable as @import("c_abi_audit") by any module that needs
    // stem tile interop alongside domain types.
    const c_abi_audit_mod = b.addModule("c_abi_audit", .{
        .root_source_file = b.path("src/tickoni/c_abi/audit.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit_schema", .module = audit_schema_mod },
            .{ .name = "audit_mod", .module = audit_mod },
        },
    });
    // Wire c_abi_audit as an import of c_abi so c_abi.zig can do
    // `pub const tkaudit = @import("c_abi_audit");` and tkpoly.zig
    // can do `const audit_mod = @import("audit_mod");`.
    c_abi_mod.addImport("c_abi_audit", c_abi_audit_mod);
    const audit_mod_s = b.createModule(.{
        .root_source_file = b.path("src/tickoni/schema/audit/mod.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit_mod", .module = audit_mod },
            .{ .name = "audit_codec", .module = audit_codec_mod },
            .{ .name = "audit_schema", .module = audit_schema_mod },
            .{ .name = "audit_consts", .module = audit_consts_mod },
            .{ .name = "c_abi_audit", .module = c_abi_audit_mod },
        },
    });
    const host_mod = b.addModule("host", .{
        .root_source_file = b.path("src/tickoni/util/host.zig"),
        .target = target,
        .optimize = optimize,
    });
    host_mod.addCSourceFiles(.{ .files = &.{"src/tickoni/util/compiler_version.c"} });
    host_mod.link_libc = true;

    const version_opts = b.addOptions();
    version_opts.addOption([]const u8, "BUILD_VERSION", ident.version);
    version_opts.addOption([]const u8, "BUILD_COMMIT", ident.commit);
    version_opts.addOption(bool, "BUILD_DIRTY", ident.dirty);
    version_opts.addOption(bool, "BUILD_RELEASE", ident.kind == .release);
    version_opts.addOption([]const u8, "BUILD_ID", build_id);
    version_opts.addOption([]const u8, "BUILD_ZIG_VERSION", zig_version);

    // The audit schema version --version prints. version.zig reads it through
    // build_options, not the audit_schema module, so the CLI does not depend on
    // the audit infrastructure; test-version checks that it equals
    // AUDIT_SCHEMA_VERSION in audit_schema.h.
    const audit_schema_version_value: u16 = 4;
    version_opts.addOption(u16, "AUDIT_SCHEMA_VERSION", audit_schema_version_value);

    const version_mod = b.addModule("version", .{
        .root_source_file = b.path("src/tickoni/version.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "host", .module = host_mod },
            .{ .name = "build_options", .module = version_opts.createModule() },
        },
    });

    const fixture_paths = b.addOptions();
    fixture_paths.addOption([]const u8, "FIXTURE_INVESTMENT_SCENARIOS", "src/tickoni/test/fixtures/investment/scenarios");
    fixture_paths.addOption([]const u8, "FIXTURE_PORTFOLIO", "src/tickoni/test/fixtures/portfolio");
    fixture_paths.addOption([]const u8, "FIXTURE_CLASSIFICATION_PROTO", "src/tickoni/schema/proto/classification/classification.proto");
    fixture_paths.addOption([]const u8, "FIXTURE_THESIS_PROTO", "src/tickoni/schema/proto/consumer_money/thesis.proto");
    fixture_paths.addOption([]const u8, "FIXTURE_BASKET_PROTO", "src/tickoni/schema/proto/consumer_money/basket.proto");
    const fixture_paths_mod = b.addModule("fixture_paths", .{
        .root_source_file = b.path("src/tickoni/test/fixtures/fixture_paths.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = fixture_paths.createModule() },
        },
    });
    const doctor_checks_mod = b.addModule("doctor_checks", .{
        .root_source_file = b.path("src/tickoni/doctor/checks.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "version", .module = version_mod }},
    });
    const doctor_output_mod = b.addModule("doctor_output", .{
        .root_source_file = b.path("src/tickoni/doctor/output.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "doctor_checks", .module = doctor_checks_mod },
            .{ .name = "host", .module = host_mod },
        },
    });

    const classification_mod = b.addModule("classification", .{
        .root_source_file = b.path("src/tickoni/schema/classification/classification.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "fixture_paths", .module = fixture_paths_mod },
            .{ .name = "gics", .module = gics_mod },
        },
    });
    const capability_mod = b.addModule("capability", .{
        .root_source_file = b.path("src/tickoni/schema/capability/capability.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit_mod", .module = audit_mod },
            .{ .name = "c_abi", .module = c_abi_mod },
        },
    });
    const thesis_mod = b.addModule("thesis", .{
        .root_source_file = b.path("src/tickoni/schema/consumer_money/thesis.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "classification", .module = classification_mod },
            .{ .name = "c_abi", .module = c_abi_mod },
            .{ .name = "fixture_paths", .module = fixture_paths_mod },
        },
    });
    const catalog_schema_mod = b.addModule("catalog_schema", .{
        .root_source_file = b.path("src/tickoni/schema/consumer_money/catalog_schema.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "thesis", .module = thesis_mod },
        },
    });
    const catalog_mod = b.addModule("catalog", .{
        .root_source_file = b.path("src/tickoni/schema/consumer_money/catalog.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "thesis", .module = thesis_mod },
            .{ .name = "classification", .module = classification_mod },
            .{ .name = "catalog_schema", .module = catalog_schema_mod },
        },
    });
    const basket_mod = b.addModule("basket", .{
        .root_source_file = b.path("src/tickoni/schema/consumer_money/basket.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "thesis", .module = thesis_mod },
            .{ .name = "catalog", .module = catalog_mod },
            .{ .name = "c_abi", .module = c_abi_mod },
            .{ .name = "fixture_paths", .module = fixture_paths_mod },
        },
    });
    const portfolio_mod = b.addModule("portfolio", .{
        .root_source_file = b.path("src/tickoni/schema/portfolio/portfolio.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "basket", .module = basket_mod },
            .{ .name = "currency", .module = currency_mod },
        },
    });
    // Zig-owned agent routing and result interpretation (and the C hook table
    // that applies it); the app reaches it through the tiles module.
    const agent_decision_mod = b.addModule("agent_decision", .{
        .root_source_file = b.path("src/tickoni/tiles/agent/decision.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "runtime", .module = runtime_mod },
            .{ .name = "audit_mod", .module = audit_mod },
        },
    });
    // Zig-owned replay verdict (and the C hook table tkrepl applies it
    // through); the app reaches it through the tiles module, and the capsule
    // verifiers share its DivergenceTracker.
    const replay_decision_mod = b.addModule("replay_decision", .{
        .root_source_file = b.path("src/tickoni/tiles/replay/decision.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit_mod", .module = audit_mod },
        },
    });
    // The tkport stub's portfolio answers (and the C hook table tkport applies
    // them through); the app reaches it through the tiles module.
    const portfolio_stub_mod = b.addModule("portfolio_stub", .{
        .root_source_file = b.path("src/tickoni/tiles/portfolio/stub.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit_mod", .module = audit_mod },
            .{ .name = "portfolio", .module = portfolio_mod },
            .{ .name = "catalog", .module = catalog_mod },
            .{ .name = "gics", .module = gics_mod },
        },
    });
    const tiles_mod = b.addModule("tiles", .{
        .root_source_file = b.path("src/tickoni/tiles/event_spine/mod.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "audit", .module = audit_mod_s },
            .{ .name = "audit_codec", .module = audit_codec_mod },
            .{ .name = "audit_schema", .module = audit_schema_mod },
            .{ .name = "audit_mod", .module = audit_mod },
            .{ .name = "audit_consts", .module = audit_consts_mod },
            .{ .name = "runtime", .module = runtime_mod },
            .{ .name = "c_abi", .module = c_abi_mod },
            .{ .name = "util", .module = util_mod },
            .{ .name = "logger", .module = logger_mod },
            .{ .name = "agent_decision", .module = agent_decision_mod },
            .{ .name = "replay_decision", .module = replay_decision_mod },
            .{ .name = "portfolio_stub", .module = portfolio_stub_mod },
        },
    });
    const tile_registry_mod = b.addModule("tile_registry", .{
        .root_source_file = b.path("src/app/tickoni/tile_registry.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "runtime", .module = runtime_mod },
            .{ .name = "tiles", .module = tiles_mod },
        },
    });

    // Bounded tile context for tkpoly — P5.1 stem tile migration.
    const tkpoly_bounded_mod = b.addModule("tkpoly_bounded", .{
        .root_source_file = b.path("src/tickoni/tiles/policy/tkpoly_bounded.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "c_abi", .module = c_abi_mod },
        },
    });

    return Shared{
        .c_abi = c_abi_mod,
        .util = util_mod,
        .logger = logger_mod,
        .runtime = runtime_mod,
        .integration_log = integration_log_mod,
        .topologies = topologies_named_mod,
        .agent_decision = agent_decision_mod,
        .replay_decision = replay_decision_mod,
        .portfolio_stub = portfolio_stub_mod,
        .tile_registry = tile_registry_mod,
        .tkpoly_bounded = tkpoly_bounded_mod,
        .audit_schema = audit_schema_mod,
        .audit_consts = audit_consts_mod,
        .audit_mod = audit_mod,
        .currency = currency_mod,
        .gics = gics_mod,
        .audit_codec = audit_codec_mod,
        .audit = audit_mod_s,
        .host = host_mod,
        .version = version_mod,
        .version_opts = version_opts,
        .fixture_paths = fixture_paths_mod,
        .doctor_checks = doctor_checks_mod,
        .doctor_output = doctor_output_mod,
        .classification = classification_mod,
        .capability = capability_mod,
        .thesis = thesis_mod,
        .catalog_schema = catalog_schema_mod,
        .catalog = catalog_mod,
        .basket = basket_mod,
        .portfolio = portfolio_mod,
        .tiles = tiles_mod,
    };
}
