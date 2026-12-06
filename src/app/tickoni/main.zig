const std = @import("std");
const logger = @import("logger");
const File = std.Io.File;
const rt = @import("runtime");
const c_abi = @import("c_abi");
const util = @import("util");
const supervisor_mod = @import("supervisor.zig");
const Supervisor = supervisor_mod.Supervisor;
const ProcessConfig = supervisor_mod.ProcessConfig;
const tile_main = @import("tile_main.zig");
const topologies = @import("topologies");
const doctor_output = @import("doctor_output");
const version = @import("version");

const usage =
    \\Usage: tickoni-supervisor <command>
    \\
    \\Commands:
    \\  start-process <run-dir> --manifest <path>
    \\                           Run the synthetic-order event spine, one OS process per
    \\                           tile over Tango shared memory, under the
    \\                           deployment manifest at <path> (required)
    \\  status                   Print the event spine's tiles and links
    \\  doctor [--json]          Run environment checks
    \\  --version                Print version information
    \\
;

/// The topology `start-process` runs and `status` prints.
fn eventSpineTopology() rt.topology.Topology {
    return topologies.eventSpineProcess();
}

pub fn main(init: std.process.Init) !void {
    var it = try std.process.Args.iterateAllocator(init.minimal.args, init.gpa);
    defer it.deinit();
    _ = it.next(); // skip program name

    // Collect args and check for --verbose before processing commands.
    var verbose: bool = false;
    var args: [256][]const u8 = undefined;
    var arg_count: usize = 0;
    while (arg_count < args.len) : (arg_count += 1) {
        const arg = it.next() orelse break;
        if (std.mem.eql(u8, arg, "--verbose")) verbose = true;
        args[arg_count] = arg;
    }
    // --verbose lowers this process's log level before logger.init(). Tile
    // children get --verbose on their own command line (supervisor.zig).
    if (verbose) util.os_api.setEnv("TK_LOG_LEVEL", "0");
    logger.init();

    const log = logger.get();
    log.enter("main", "init");
    defer log.exit("main", "init");

    // Ignore SIGPIPE early, before any workspace or tile operations.
    util.os_api.ignoreSigpipe();

    const cmd = if (arg_count > 0) args[0] else {
        try File.writeStreamingAll(File.stderr(), init.io, usage);
        std.process.exit(1);
    };
    const cmd_args = args[1..arg_count];

    if (std.mem.eql(u8, cmd, "--version")) {
        try cmdVersion(init.io);
    } else if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try File.writeStreamingAll(File.stderr(), init.io, usage);
        std.process.exit(0);
    } else if (std.mem.eql(u8, cmd, "__stem-run")) {
        // Internal supervisor-to-child handoff for fd_stem tiles.
        const spec_path = if (cmd_args.len > 0) cmd_args[0] else std.process.exit(1);
        std.process.exit(tile_main.stemRun(init.io, init.gpa, spec_path));
    } else if (std.mem.eql(u8, cmd, "start-process")) {
        const run_dir = if (cmd_args.len > 0) cmd_args[0] else {
            try File.writeStreamingAll(File.stderr(), init.io, "start-process requires <run-dir>\n");
            std.process.exit(1);
        };
        const manifest = try loadManifest(init, cmd_args[1..]);
        try cmdStartProcess(init, eventSpineTopology(), run_dir, manifest, verbose);
    } else if (std.mem.eql(u8, cmd, "status")) {
        try cmdStatus(init.io, eventSpineTopology());
    } else if (std.mem.eql(u8, cmd, "doctor")) {
        try cmdDoctor(init, doctorFormat(cmd_args));
    } else {
        var log_buf: [128]u8 = undefined;
        const msg = try std.fmt.bufPrint(&log_buf, "unknown command: {s}\n", .{cmd});
        log.err("main", "main", msg);
        try File.writeStreamingAll(File.stderr(), init.io, msg);
        try File.writeStreamingAll(File.stderr(), init.io, usage);
        std.process.exit(1);
    }
}

fn cmdVersion(io: std.Io) !void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try version.formatVersionInfo(version.VersionInfo.init(), &w);
    try File.writeStreamingAll(File.stdout(), io, w.buffered());
}

/// `--json` anywhere after `doctor` selects JSON output.
fn doctorFormat(cmd_args: []const []const u8) doctor_output.Format {
    for (cmd_args) |a| {
        if (std.mem.eql(u8, a, "--json")) return .json;
    }
    return .text;
}

/// Runs every check once, prints the report, and exits 1 when a check failed.
fn cmdDoctor(init: std.process.Init, format: doctor_output.Format) !void {
    var buf: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const fail_count = try doctor_output.runAndFormat(init.io, init.gpa, format, &w);
    try File.writeStreamingAll(File.stdout(), init.io, w.buffered());
    std.process.exit(if (fail_count > 0) 1 else 0);
}

/// How often start-process samples the tiles, and how many samples it takes
/// at most before it stops the run (10 minutes).
const sample_interval_ns: u64 = 1 * std.time.ns_per_s;
const max_samples: u32 = 600;

/// The value of `--manifest <path>` in `args`, or null when it is absent or
/// has no value.
fn manifestPath(args: []const []const u8) ?[]const u8 {
    for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--manifest")) return if (i + 1 < args.len) args[i + 1] else null;
    }
    return null;
}

/// Loads and checks the deployment manifest `start-process` must have, or
/// exits 1 naming why (version-identity.md, section 2). Nothing has started
/// yet, so there is nothing to undo.
fn loadManifest(init: std.process.Init, args: []const []const u8) !rt.manifest.Manifest {
    var buf: [512]u8 = undefined;
    const path = manifestPath(args) orelse {
        try File.writeStreamingAll(File.stderr(), init.io, "start-process requires --manifest <path>\n");
        std.process.exit(1);
    };
    return rt.manifest.load(init.io, init.gpa, path, rt.release.commit) catch |err| {
        const msg = std.fmt.bufPrint(&buf, "start-process: manifest {s} refused: {t}\n", .{ path, err }) catch "start-process: manifest refused\n";
        try File.writeStreamingAll(File.stderr(), init.io, msg);
        std.process.exit(1);
    };
}

fn cmdStartProcess(init: std.process.Init, topo: rt.topology.Topology, run_dir: []const u8, manifest: rt.manifest.Manifest, verbose: bool) !void {
    const stdout = File.stdout();
    var sup = try Supervisor.init(init.gpa, topo);
    defer sup.deinit();

    const process_config = ProcessConfig{ .run_dir = run_dir, .manifest = manifest, .verbose = verbose };
    try sup.startProcess(init.io, process_config);

    var buf: [256]u8 = undefined;
    try File.writeStreamingAll(stdout, init.io, "tickoni-supervisor: process-mode pipeline started\ntiles:\n");
    // The ingress tile's input comes from the terminal tile (the Qt CaseOps
    // app), which does not exist yet, so the pipeline idles until something
    // publishes on it.
    try File.writeStreamingAll(stdout, init.io, "tickoni-supervisor: the ingress link has no producer yet, so the pipeline idles until one publishes\n");
    for (sup.monitor()) |h| {
        const line = try std.fmt.bufPrint(&buf, "  [{d}] {s}  pid={?}  state={s}\n", .{
            h.tile_idx, topo.tiles[h.tile_idx].name.slice(), h.pid, @tagName(h.state),
        });
        try File.writeStreamingAll(stdout, init.io, line);
    }

    try sampleUntilComplete(init, &sup, topo.tiles.len);
    try writeRunTotals(init.io, sup.snapshotProcessMetrics());
    try sup.stopProcess();
    try reportCrashes(init.io, &sup);
}

/// Samples every tile once a second until the run completes (every
/// event-gated tile has stopped), a tile crashes, or `max_samples` pass. Each
/// sample prints the tiles whose state changed, then each live tile's counters
/// that moved since the previous sample.
fn sampleUntilComplete(init: std.process.Init, sup: *Supervisor, tile_cnt: usize) !void {
    const stdout = File.stdout();
    const prev = try init.gpa.alloc(?Supervisor.TileCounters, tile_cnt);
    defer init.gpa.free(prev);
    const last_state = try init.gpa.alloc(rt.tile.TileState, tile_cnt);
    defer init.gpa.free(last_state);
    for (sup.monitor(), last_state) |h, *s| s.* = h.state;
    for (prev, 0..) |*p, i| p.* = try readTileCounters(sup, i);

    var report_buf: [4096]u8 = undefined;
    var sample_count: u32 = 0;
    while (sample_count < max_samples) : (sample_count += 1) {
        if (sup.runComplete()) break;
        util.process.sleepNanos(sample_interval_ns);

        // Reap and classify first, so a tile that died is reported, by name
        // and cause, before anything else.
        const crashed = sup.hasCrashed();
        var report: std.Io.Writer = .fixed(&report_buf);
        try sup.writeTileStateChanges(last_state, &report);
        for (prev, 0..) |*p, i| {
            const curr = try readTileCounters(sup, i);
            if (p.*) |before| {
                if (curr) |after| try writeCounterDeltas(&report, sup.topo.tiles[i].name.slice(), &before, &after);
            }
            p.* = curr;
        }
        try report.writeAll("\n");
        try File.writeStreamingAll(stdout, init.io, report.buffered());
        if (crashed) break;
    }
}

/// One tile's counters, or null when the tile has stopped or died and its CNC
/// is no longer readable. Any other failure is a supervisor fault and fails
/// the command.
fn readTileCounters(sup: *Supervisor, tile_idx: usize) !?Supervisor.TileCounters {
    return sup.tileCounters(tile_idx) catch |err| switch (err) {
        error.CncUnreadable => null,
        else => err,
    };
}

/// `  tile=<name>  <field>+=<delta> …` for the counters that changed; nothing
/// when none did. Gauges (a policy limit, the boot timestamp) print their new
/// value instead of a delta.
fn writeCounterDeltas(w: *std.Io.Writer, tile_name: []const u8, before: *const Supervisor.TileCounters, after: *const Supervisor.TileCounters) !void {
    var wrote_any = false;
    for (after.entry.counters, 0..) |c, i| {
        const old = before.value(i);
        const new = after.value(i);
        if (old == new) continue;
        if (!wrote_any) try w.print("  tile={s} ", .{tile_name});
        wrote_any = true;
        switch (c.field) {
            .policy_limit_cents => try w.print(" {s}.{s}={d}", .{ @tagName(c.field), c_abi.currency.all[c.lane].isoCode(), new }),
            .policy_version, .metric_boot_timestamp => try w.print(" {s}={d}", .{ @tagName(c.field), new }),
            else => try w.print(" {s}+={d}", .{ @tagName(c.field), new -% old }),
        }
    }
    if (wrote_any) try w.writeAll("\n");
}

/// The run's spine totals and the trading policy tkpoly holds (set only by
/// policy update events from the terminal; none until one is created): one
/// limit per currency, 0 where that currency has none.
fn writeRunTotals(io: std.Io, metrics: Supervisor.ProcessMetricSnapshot) !void {
    const stdout = File.stdout();
    var buf: [256]u8 = undefined;
    try File.writeStreamingAll(stdout, io, try std.fmt.bufPrint(
        &buf,
        "metrics: produced={d} normalized={d} invalid={d} duplicates={d} allowed={d} denied={d} audited={d}\n",
        .{ metrics.produced, metrics.normalized, metrics.invalid, metrics.duplicates, metrics.allowed, metrics.denied, metrics.audited },
    ));
    try File.writeStreamingAll(stdout, io, try std.fmt.bufPrint(
        &buf,
        "policy: version={d} updates_applied={d} updates_denied={d}\n",
        .{ metrics.policy_version, metrics.policy_updates_applied, metrics.policy_updates_denied },
    ));
    for (c_abi.currency.all) |cur| {
        try File.writeStreamingAll(stdout, io, try std.fmt.bufPrint(
            &buf,
            "policy: currency={s} present={d} limit_cents={d}\n",
            .{ cur.isoCode(), @intFromBool(metrics.policyPresent(cur)), metrics.policyLimitCents(cur) },
        ));
    }
}

/// A crashed tile is never reported as a successful run: names every one,
/// with its cause, and exits non-zero (observability.md, Failure Visibility).
fn reportCrashes(io: std.Io, sup: *const Supervisor) !void {
    var report_buf: [4096]u8 = undefined;
    var crash_report: std.Io.Writer = .fixed(&report_buf);
    const crashed_cnt = try sup.writeCrashedTiles(&crash_report);
    if (crashed_cnt == 0) {
        try File.writeStreamingAll(File.stdout(), io, "tickoni-supervisor: process-mode pipeline stopped\n");
        return;
    }
    try File.writeStreamingAll(File.stdout(), io, crash_report.buffered());
    var buf: [128]u8 = undefined;
    const msg = try std.fmt.bufPrint(&buf, "tickoni-supervisor: process-mode pipeline stopped with {d} crashed tile(s)\n", .{crashed_cnt});
    logger.get().err("main", "cmdStartProcess", msg);
    try File.writeStreamingAll(File.stderr(), io, msg);
    std.process.exit(1);
}

fn cmdStatus(io: std.Io, topo: rt.topology.Topology) !void {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try File.writeStreamingAll(File.stdout(), io, try std.fmt.bufPrint(&buf, "topology: {d} tiles, {d} channels\n", .{ topo.tiles.len, topo.channels.len }));
    for (topo.tiles, 0..) |t, i| {
        w = std.Io.Writer.fixed(&buf);
        try writeStatusLine(&w, i, t);
        try File.writeStreamingAll(File.stdout(), io, w.buffered());
    }
}

/// `  [<position>] name=<tile id>#<kind_id>`.
fn writeStatusLine(w: *std.Io.Writer, position: usize, t: rt.tile.TileDescriptor) !void {
    try w.print("  [{d}] name={s}#{d}\n", .{ position, t.name.slice(), t.kind_id });
}

test "doctor reads --json from the arguments after the command" {
    try std.testing.expectEqual(doctor_output.Format.text, doctorFormat(&.{}));
    try std.testing.expectEqual(doctor_output.Format.json, doctorFormat(&.{"--json"}));
    try std.testing.expectEqual(doctor_output.Format.json, doctorFormat(&.{ "--verbose", "--json" }));
}

test "status prints the topology start-process runs, each tile by name and instance" {
    const topo = eventSpineTopology();
    try std.testing.expectEqual(topologies.eventSpineProcess().channels.len, topo.channels.len);
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeStatusLine(&w, 3, topo.tiles[3]);
    var expected_buf: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "  [3] name={s}#0\n", .{topo.tiles[3].name.slice()});
    try std.testing.expectEqualStrings(expected, w.buffered());
}

test "a counter delta line names only the counters that moved" {
    const entry = supervisor_mod.tile_registry.findById(rt.tile_ids.tkings).?;
    var before = Supervisor.TileCounters{ .entry = entry };
    var after = Supervisor.TileCounters{ .entry = entry };
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeCounterDeltas(&w, "tkings", &before, &after);
    try std.testing.expectEqualStrings("", w.buffered());

    before.values[0] = 5;
    after.values[0] = 8;
    try writeCounterDeltas(&w, "tkings", &before, &after);
    try std.testing.expectEqualStrings("  tile=tkings  produced+=3\n", w.buffered());
}

test "start-process finds --manifest and its value, and nothing when the value is missing" {
    try std.testing.expectEqualStrings("m.json", manifestPath(&.{ "run", "--manifest", "m.json" }).?);
    try std.testing.expectEqualStrings("m.json", manifestPath(&.{ "--manifest", "m.json", "run" }).?);
    try std.testing.expect(manifestPath(&.{"run"}) == null);
    try std.testing.expect(manifestPath(&.{ "run", "--manifest" }) == null);
}
