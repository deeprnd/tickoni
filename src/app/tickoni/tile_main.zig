/// Internal `__stem-run <spec-file>` child entry point. Rebuilds the topology
/// and dispatches to the tile's fd_stem-based run loop.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const tile_handoff = @import("tile_handoff.zig");
const logger = @import("logger");
const alloc_guard = @import("alloc_guard.zig");

/// Test builds on supported platforms run every tile under the post-initialization
/// allocation guard (SEC-20).
const use_alloc_guard = rt.test_build.enabled and alloc_guard.supported;

/// Reports a setup failure at ERR, which the logger always prints, before
/// stemRun returns 1.
fn logFailure(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "setup failed (message too long)";
    logger.get().err("tile_main", "stemRun", msg);
}

/// The topology this child rebuilds: the TopologySpec the supervisor wrote and
/// the descriptor view of it, whose slices point into this struct's buffers,
/// so it is filled in place and never moved.
const Rebuilt = struct {
    topo_spec: rt.topology_spec.TopologySpec,
    tiles_buf: [rt.topology_spec.max_tiles]rt.tile.TileDescriptor,
    channels_buf: [rt.topology_spec.max_channels]rt.link.Channel,
    topo_desc: rt.topology.Topology,
};

/// Reads the run's TopologySpec beside the shared memory and checks that the
/// launch spec names a tile it holds. Returns false, having logged why, on
/// any failure.
fn readTopology(io: std.Io, spec: *const rt.launch_spec.LaunchSpec, out: *Rebuilt) bool {
    var path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/topology.spec", .{spec.shmemPath()}) catch {
        logFailure("shmem path too long for tile {d}", .{spec.tile_idx});
        return false;
    };
    out.topo_spec = rt.topology_spec.TopologySpec.readFromFile(io, std.Io.Dir.cwd(), path) catch |err| {
        logFailure("failed to read topology spec for tile {d}: {t}", .{ spec.tile_idx, err });
        return false;
    };
    out.topo_desc = out.topo_spec.toTopology(&out.tiles_buf, &out.channels_buf);
    spec.checkAgainst(out.topo_desc) catch |err| {
        logFailure("launch identity check failed for tile {d} ({s}#{d}): {t}", .{ spec.tile_idx, spec.tile_id.slice(), spec.tile_kind_id, err });
        return false;
    };
    return true;
}

/// Everything between the rebuilt topology and the run loop: this tile's
/// test-build faults, the allocation guard, its configuration handoff and
/// shutdown permission. Returns the tile's index, or null having logged why.
fn prepareTile(io: std.Io, allocator: std.mem.Allocator, spec: *const rt.launch_spec.LaunchSpec, topo_desc: rt.topology.Topology, built: *const rt.topo_build.BuiltTopo) ?usize {
    var tile_id_buf: [7]u8 = undefined;
    const id_slice = spec.tile_id.slice();
    @memcpy(tile_id_buf[0..id_slice.len], id_slice);
    tile_id_buf[id_slice.len] = 0;
    const tile_idx = c_abi.topob.topoFindTile(built.topo, @ptrCast(&tile_id_buf), spec.tile_kind_id);
    if (tile_idx == c_abi.topob.not_found) {
        logFailure("tile {s}#{d} not found in rebuilt topology", .{ id_slice, spec.tile_kind_id });
        return null;
    }
    // Test-build liveness faults apply to whichever stem tile the supervisor
    // selected, through the shared stem liveness path (stk_cnc_liveness).
    if (rt.test_build.enabled) c_abi.cnc.setLivenessFaults(spec.crash_after_heartbeats, spec.stuck_after_heartbeats);
    // Test-build stem idle park timeout (the lost wake-up stress test).
    if (rt.test_build.enabled) c_abi.wake.setParkTimeout(spec.park_timeout_ns);
    if (use_alloc_guard) alloc_guard.install(spec.allocGuardSelfTest());
    // This tile's configuration handoff, if it takes one (tile_handoff.zig),
    // installed before the C harness runs; a tile that refuses its handoff
    // never starts.
    tile_handoff.install(io, spec, topo_desc, allocator) catch |err| {
        logFailure("configuration handoff failed for tile {d} ({s}#{d}): {t}", .{ spec.tile_idx, id_slice, spec.tile_kind_id, err });
        return null;
    };
    c_abi.topob.topoTileSetAllowShutdown(built.topo, tile_idx, true);
    return tile_idx;
}

/// The tile's own fd_stem loop handles its lifecycle.
///
/// Returns 1 if setup fails before the harness call; 0 if the tile runs to
/// completion and the harness returns cleanly.
pub fn stemRun(io: std.Io, child_allocator: std.mem.Allocator, spec_path: []const u8) u8 {
    const log = logger.get();
    log.enter("tile_main", "stemRun");
    defer log.exit("tile_main", "stemRun");

    const allocator = if (use_alloc_guard) alloc_guard.wrap(child_allocator) else child_allocator;

    const spec = rt.launch_spec.LaunchSpec.readFromFile(io, std.Io.Dir.cwd(), spec_path) catch |err| {
        logFailure("failed to read launch spec {s}: {t}", .{ spec_path, err });
        return 1;
    };

    var test_log_path_buf: [rt.integration_log.path_cap]u8 = undefined;
    var test_id_buf: [rt.integration_log.max_id_len]u8 = undefined;
    const test_id = if (rt.test_build.enabled) rt.integration_log.inheritedId(&test_id_buf) catch |err| {
        logFailure("invalid integration test ID: {t}", .{err});
        return 1;
    } else null;
    const test_log_path = if (test_id) |id| rt.integration_log.path(&test_log_path_buf, id, .{ .tile = .{ .id = spec.tile_id.slice(), .kind_id = spec.tile_kind_id } }, @intCast(c_abi.sandbox.getpid())) catch |err| {
        logFailure("invalid tile log path: {t}", .{err});
        return 1;
    } else null;
    if (test_log_path) |path| {
        log.attachFile(path) catch |err| {
            logFailure("cannot open tile log: {t}", .{err});
            return 1;
        };
        log.info("tile_main", "stemRun", "launch spec loaded before Firedancer boot");
    }

    // Adopt the supervisor's tick rate before anything reads it, so this tile
    // never measures its own (readFromFile has rejected an invalid one).
    c_abi.tempo.setTickPerNs(spec.tick_per_ns.mu, spec.tick_per_ns.sigma);
    var tick_msg_buf: rt.launch_spec.TickRate.AdoptedLine = undefined;
    log.info("tile_main", "stemRun", spec.tick_per_ns.adoptedLine(&tick_msg_buf));

    // Build topology BEFORE boot. Firedancer's fd_boot() can interfere with
    // Zig's page_allocator; topology build only touches in-memory structures.
    var rebuilt: Rebuilt = undefined;
    if (!readTopology(io, &spec, &rebuilt)) return 1;
    // A child runs only the release its supervisor runs: a spec from another
    // build would make its audit records name a release that did not write
    // them (version-identity.md, section 3).
    rebuilt.topo_spec.identity.checkRelease(rt.release.version, rt.release.commit) catch |err| {
        const spec_commit = rebuilt.topo_spec.identity.commitSlice();
        logFailure("tile {d}: spec release {s} ({s}) is not this binary's {s} ({s}): {t}", .{
            spec.tile_idx,      rebuilt.topo_spec.identity.versionSlice(), spec_commit[0..@min(spec_commit.len, 12)],
            rt.release.version, rt.release.commit[0..12],                  err,
        });
        return 1;
    };
    const built = rt.topo_build.build(allocator, rebuilt.topo_desc, spec.workspace_name.slice(), .{
        .metric_port = rebuilt.topo_spec.metric_port,
        .event_count = rebuilt.topo_spec.event_count,
        .case_seed = rebuilt.topo_spec.case_rng_seed,
        .identity = rebuilt.topo_spec.identity,
    }) catch |err| {
        logFailure("failed to rebuild topology for tile {d}: {t}", .{ spec.tile_idx, err });
        return 1;
    };
    // Teardown owner: process exit, on every OS. Every path below returns
    // and main.zig passes the result straight to std.process.exit, which
    // reclaims the topology buffer, the Firedancer boot state and the
    // workspace joins (crash-only: a tile process never calls fd_halt). There
    // is no errdefer here: this function returns u8, not an error union, so
    // an errdefer would never run.

    // Boot Firedancer AFTER topology build (avoids allocator interference).
    // The launcher joins the tile's workspaces itself, before privileged_init;
    // joining them here too would double-join and corrupt workspace state.
    var log_path_buf: [rt.launch_spec.shmem_path_cap + 64]u8 = undefined;
    const log_path = if (test_log_path) |path| path else if (!rt.test_build.enabled or logger.isVerbose())
        std.fmt.bufPrint(&log_path_buf, "{s}/logs/{s}-{d}.log", .{ spec.shmemPath(), spec.tile_id.slice(), spec.tile_kind_id }) catch unreachable
    else
        "";
    rt.boot.bootWithSyntheticArgv(spec.shmemPath(), log_path) catch |err| {
        logFailure("bootWithSyntheticArgv failed for tile {d}: {t}", .{ spec.tile_idx, err });
        return 1;
    };

    const tile_idx = prepareTile(io, allocator, &spec, rebuilt.topo_desc, &built) orelse return 1;
    c_abi.topo_run.runTileSimple(built.topo, c_abi.topob.topoTilePtr(built.topo, tile_idx));
    // Reached only if the tile's run loop returns cleanly; a crash inside the
    // launcher reports from the C side.
    log.kvFmt("tile_main", "stemRun", "tile run returned", .{});
    return 0;
}

test {
    // Pull the config-handoff tests into the test-tile-main lane.
    _ = tile_handoff;
}
