/// tkterm through the real supervisor: a configured session stamps requests
/// before tkgate and the deterministic spine receives them.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const ingest = @import("ingest_harness");
const topologies = @import("topologies");
const util = @import("util");

const Supervisor = supervisor_mod.Supervisor;
const TkEvent = ingest.TkEvent;
const Run = struct {
    tmp: util.TmpDir,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    workspace_buf: [16]u8 = undefined,
    sup: Supervisor,
    feed: ingest.Harness = .{},

    fn start(self: *Run, event_count: u64) !void {
        self.feed = .{};
        self.tmp = util.tmpDir();
        errdefer self.tmp.cleanup();
        const run_dir = self.path_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.path_buf)];
        self.sup = try Supervisor.initForTest(std.testing.allocator, topologies.minimalWithTermProcess());
        errdefer self.sup.deinit();
        try self.sup.startProcess(std.testing.io, .{
            .run_dir = run_dir,
            .manifest = rt.manifest.testing,
            .event_count = event_count,
            .terminal_session = .{ .actor_id = 42, .role = .trading_ops_reviewer, .workflow = .trading_control },
            .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
            .workspace_name = util.nextWorkspaceName(&self.workspace_buf),
            .metric_port = util.nextMetricPort(),
        });
    }

    fn settle(self: *Run, fragments: u64) !supervisor_mod.Supervisor.ProcessMetricSnapshot {
        var poll: u32 = 0;
        while (poll < 2000) : (poll += 1) {
            const m = self.sup.snapshotProcessMetrics();
            if (m.term_forwarded + m.transport_dropped >= fragments and
                m.api_published >= m.term_forwarded and m.produced >= m.api_published) return m;
            util.process.sleepNanos(5 * std.time.ns_per_ms);
        }
        return error.TerminalDidNotSettle;
    }

    fn stop(self: *Run) void {
        self.feed.finish();
        self.sup.stopProcess() catch |err| std.log.err("tkterm stop: {any}", .{err});
    }

    fn deinit(self: *Run) void {
        self.sup.deinit();
        self.tmp.cleanup();
    }
};

fn orderEvents(comptime n: usize) [n]TkEvent {
    const cfg = @import("tiles").OrderStreamConfig{ .event_count = n };
    var events: [n]TkEvent = undefined;
    for (&events, 0..) |*event, i| {
        event.* = ingest.orderEvent(cfg, i);
        event.actor_id = 0;
        event.actor_role = 0;
        event.workflow = 0;
    }
    return events;
}

test "tkterm stamps unattributed orders and forwards an agent request unchanged" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var events = orderEvents(3);
    events[2].kind = ingest.kind_agent_request;
    events[2].actor_id = 0;
    events[2].actor_role = 0;
    events[2].workflow = 0;
    events[2].body = std.mem.zeroes(@TypeOf(events[2].body));
    try std.testing.expect(!c_abi.tkgate.wireOk(&events[0]));
    try std.testing.expect(c_abi.tkgate.wireOk(&events[2]));

    var run: Run = undefined;
    try run.start(events.len);
    defer run.deinit();
    defer run.stop();
    try run.feed.start(std.testing.allocator, &run.sup, .{ .events = &events }, 0);
    const m = try run.settle(events.len);
    try std.testing.expectEqual(@as(u64, 3), m.term_forwarded);
    try std.testing.expectEqual(@as(u64, 2), m.term_stamped);
    try std.testing.expectEqual(@as(u64, 0), m.transport_dropped);
    try std.testing.expectEqual(@as(u64, 3), m.api_published);
    try std.testing.expectEqual(@as(u64, 0), m.api_wire_invalid);
    try std.testing.expectEqual(@as(u64, 3), m.produced);
}

test "tkterm drops a short fragment and continues to forward the next event" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var run: Run = undefined;
    try run.start(2);
    defer run.deinit();
    defer run.stop();
    const wksp = run.sup.mainWorkspace() orelse return error.NoWorkspace;
    const handles = run.sup.linkHandles(try ingest.ingestInputChannel(run.sup.topo)) orelse return error.NoLink;
    var producer = try rt.link.Producer.join(wksp, handles);
    var waits: std.atomic.Value(u64) = .init(0);
    var stop: std.atomic.Value(bool) = .init(false);
    try producer.publishFragment("short", 0, c_abi.multipart.ctlBits(true, true), &waits, &stop, null);
    const events = orderEvents(1);
    try producer.publishFragment(std.mem.asBytes(&events[0]), 0, c_abi.multipart.ctlBits(true, true), &waits, &stop, null);
    producer.leave();
    const m = try run.settle(2);
    try std.testing.expectEqual(@as(u64, 1), m.transport_dropped);
    try std.testing.expectEqual(@as(u64, 1), m.term_forwarded);
    try std.testing.expectEqual(@as(u64, 1), m.term_stamped);
    try std.testing.expectEqual(@as(u64, 1), m.api_published);
}

test "tkterm reaches its event gate and an idle tile halts cleanly" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var run: Run = undefined;
    try run.start(1);
    defer run.deinit();
    errdefer run.stop();
    const events = orderEvents(1);
    try run.feed.start(std.testing.allocator, &run.sup, .{ .events = &events }, 0);
    _ = try run.settle(1);
    var poll: u32 = 0;
    while (poll < 2000 and !run.sup.runComplete()) : (poll += 1) util.process.sleepNanos(5 * std.time.ns_per_ms);
    try std.testing.expect(run.sup.runComplete());
    run.stop();

    var idle: Run = undefined;
    try idle.start(0);
    defer idle.deinit();
    try std.testing.expectEqual(@as(u64, 0), idle.sup.snapshotProcessMetrics().term_forwarded);
    idle.stop();
    for (idle.sup.monitor()) |tile| try std.testing.expect(tile.state != .crashed);
}
