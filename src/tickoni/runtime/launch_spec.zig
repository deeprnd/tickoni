/// Versioned handoff record from the v2.14 process-mode supervisor to a
/// self-exec'd tile child process. Written once by the supervisor before
/// spawning the child and read exactly once by src/app/tickoni/tile_main.zig.
///
/// This is not a durable or cross-version wire format: writer and reader are
/// always the same build of the same binary (self-exec), so a plain
/// fixed-size struct round-tripped through std.mem.asBytes is sufficient.
/// The magic/version/length checks below exist to fail closed on a stray,
/// truncated, or foreign file rather than to support format evolution.
///
/// v2.14.S8.T2: link fields are bounded per-tile arrays (in_links/out_links),
/// not a single input/output pair — a topology where a tile has more than
/// one inbound or outbound channel is representable here without losing any
/// of them. `tile-orchestration.md` documents the eventual target shape as
/// `in_link_id[]`/`out_link_id[]` — integer ids into a shared topology link
/// table read from shmem at tile boot (the real Firedancer
/// `fd_topo_tile_t` shape). That indirection does not exist yet; these
/// arrays instead carry already-resolved `LinkHandles` (mcache/dcache/fseq
/// gaddrs), same as the single-link fields they replace. Run parameters
/// (the event count, tkcase's seed) and per-tile configuration are
/// intentionally not fields here — this record stays generic bootstrap data
/// (identity, CPU placement, workspace, cnc address, links, heartbeat, the
/// run's tick rate, and the test-build faults); the run parameters travel in TopologySpec and the
/// per-tile configuration in src/app/tickoni/tile_handoff.zig's files.
const std = @import("std");
const tile = @import("tile.zig");
const tile_ids = @import("tile_ids.zig");
const cpu_placement = @import("cpu_placement.zig");
const link = @import("link.zig");
const topology = @import("topology.zig");
const util = @import("util");
const logger = @import("logger");

pub const magic: u32 = 0x544b5350; // "TKSP"
/// v2: carries the resolved `tile_kind_id` and raises the per-tile link
/// capacity to the approved 128 inputs / 32 outputs.
/// v3: carries the stem-tile stuck hook (`stuck_after_heartbeats`).
/// v4: carries the allocation-guard self-test (`alloc_guard_self_test`).
/// v5: carries the run's tick rate (`tick_per_ns`).
/// v6: carries the stem idle park timeout test hook (`park_timeout_ns`).
pub const version: u16 = 6;

/// The tick rate the supervisor measured once for the run
/// (fd_tempo_tick_per_ns): `mu` ticks per ns and its spread `sigma`. Every
/// tile adopts it (fd_tempo_set_tick_per_ns) instead of measuring its own, so
/// all tiles of a run use the identical rate; see tile-orchestration.md, "One
/// tick rate per run".
pub const TickRate = struct {
    mu: f64,
    sigma: f64,

    /// A rate the stem can schedule with: `mu` finite and positive, `sigma`
    /// finite and non-negative. Anything else fails the launch closed.
    pub fn isValid(self: TickRate) bool {
        return std.math.isFinite(self.mu) and self.mu > 0 and
            std.math.isFinite(self.sigma) and self.sigma >= 0;
    }

    pub const AdoptedLine = [96]u8;

    /// The line a tile logs when it adopts this rate. The integration lane
    /// looks for it in every tile's log, so tile and test share this one
    /// format. Scientific notation bounds the length for any f64.
    pub fn adoptedLine(self: TickRate, buf: *AdoptedLine) []const u8 {
        return std.fmt.bufPrint(buf, "tick_per_ns adopted mu={e} sigma={e}", .{ self.mu, self.sigma }) catch unreachable;
    }
};

/// Test-only (SEC-20): the one post-initialization violation a tile child
/// commits right after the allocation guard arms, so a test can prove the
/// guard catches it (src/app/tickoni/alloc_guard.zig). `off` runs normally.
pub const AllocGuardSelfTest = enum(u8) {
    off = 0,
    /// A libc heap allocation (`malloc`).
    libc_malloc = 1,
    /// A new page mapping (`mmap`).
    mmap = 2,
    /// An allocation through the Zig allocator handed to the tile.
    zig_allocator = 3,
};

pub const shmem_path_cap: usize = 128;

/// Per-tile link capacity, matching Firedancer's own per-tile limits (128
/// inputs, 32 outputs). The widest approved tile is tkagnt at the 11-model
/// maximum, which needs 12+ inputs and 13+ outputs; capacity stays a bounded
/// array because this struct is round-tripped through raw bytes.
pub const max_in_links: usize = 128;
pub const max_out_links: usize = 32;

pub const LaunchSpec = struct {
    magic_field: u32 = magic,
    version_field: u16 = version,
    tile_idx: u32,
    tile_id: tile.TileId,
    /// Instance ordinal of this process among tiles sharing `tile_id`. The
    /// child resolves `(tile_id, tile_kind_id)` in its rebuilt topology and
    /// fails closed if that tile is not the one it was launched as.
    tile_kind_id: u8 = 0,
    cpu_placement: cpu_placement.CpuPlacement,
    workspace_name: link.WorkspaceName,
    /// Global address of this tile's pre-formatted cnc object inside
    /// workspace_name, as returned by fd_wksp_gaddr in the supervisor.
    cnc_gaddr: usize,
    /// Zero (in_cnt/out_cnt == 0) when this tile has no upstream/downstream
    /// correctness link, e.g. tkings has no input and tkaudt has no output
    /// in the current 5-stage core chain.
    in_cnt: u8 = 0,
    in_links: [max_in_links]link.LinkHandles = std.mem.zeroes([max_in_links]link.LinkHandles),
    out_cnt: u8 = 0,
    out_links: [max_out_links]link.LinkHandles = std.mem.zeroes([max_out_links]link.LinkHandles),
    shmem_path_buf: [shmem_path_cap]u8 = std.mem.zeroes([shmem_path_cap]u8),
    shmem_path_len: u16,
    heartbeat_interval_ns: u64,
    /// The run's tick rate, adopted by the tile before it boots.
    tick_per_ns: TickRate,
    /// Test-only hook (v2.14.S1.T12 crash isolation): if > 0, the tile
    /// self-exits(1) after this many heartbeats instead of waiting for
    /// SIGTERM. 0 means run normally until signaled.
    crash_after_heartbeats: u32,
    /// Test-only hook (v2.14.S8.T6 stale-heartbeat proof), stem tiles: after
    /// this many heartbeats the tile blocks forever, emitting no heartbeat and
    /// never observing HALT. Null means run normally.
    stuck_after_heartbeats: ?u32 = null,
    /// Test-only hook (SEC-20 allocation guard proof): an `AllocGuardSelfTest`
    /// value, stored as its integer so a stray byte is rejected on read
    /// instead of becoming an invalid enum. Read it with `allocGuardSelfTest`.
    alloc_guard_self_test: u8 = @backingInt(AllocGuardSelfTest.off),
    /// Test-only hook (plan stem-idle-park-wake.md, lost wake-up stress test),
    /// stem tiles: if > 0, the idle park timeout in nanoseconds instead of the
    /// default 10 ms, so a lost wake-up shows as a delay of about this long.
    /// 0 means the default.
    park_timeout_ns: u64 = 0,

    pub fn init(fields: struct {
        tile_idx: u32,
        tile_id: tile.TileId,
        tile_kind_id: u8 = 0,
        cpu_placement: cpu_placement.CpuPlacement,
        workspace_name: link.WorkspaceName,
        cnc_gaddr: usize,
        shmem_path: []const u8,
        heartbeat_interval_ns: u64,
        tick_per_ns: TickRate,
        crash_after_heartbeats: u32 = 0,
        stuck_after_heartbeats: ?u32 = null,
        alloc_guard_self_test: AllocGuardSelfTest = .off,
        park_timeout_ns: u64 = 0,
        /// Topology channels and their resolved shared-memory handles
        /// (parallel arrays, same index in both). Bucketed here into
        /// in_links/out_links by matching tile_idx against each channel's
        /// dst_idx/src_idx — every matching channel is kept, not just the
        /// last one.
        channels: []const link.Channel = &.{},
        link_handles: []const link.LinkHandles = &.{},
    }) error{ ShmemPathTooLong, InvalidTickRate, TooManyInLinks, TooManyOutLinks }!LaunchSpec {
        const log = logger.get();
        log.enter("launch_spec", "LaunchSpec.init");
        defer log.exit("launch_spec", "LaunchSpec.init");
        if (fields.shmem_path.len > shmem_path_cap) return error.ShmemPathTooLong;
        if (!fields.tick_per_ns.isValid()) return error.InvalidTickRate;
        var spec = LaunchSpec{
            .tile_idx = fields.tile_idx,
            .tile_id = fields.tile_id,
            .tile_kind_id = fields.tile_kind_id,
            .cpu_placement = fields.cpu_placement,
            .workspace_name = fields.workspace_name,
            .cnc_gaddr = fields.cnc_gaddr,
            .shmem_path_len = @intCast(fields.shmem_path.len),
            .heartbeat_interval_ns = fields.heartbeat_interval_ns,
            .tick_per_ns = fields.tick_per_ns,
            .crash_after_heartbeats = fields.crash_after_heartbeats,
            .stuck_after_heartbeats = fields.stuck_after_heartbeats,
            .alloc_guard_self_test = @backingInt(fields.alloc_guard_self_test),
            .park_timeout_ns = fields.park_timeout_ns,
        };
        @memcpy(spec.shmem_path_buf[0..fields.shmem_path.len], fields.shmem_path);
        for (fields.channels, fields.link_handles) |ch, lh| {
            if (ch.dst_idx == fields.tile_idx) {
                if (spec.in_cnt >= max_in_links) return error.TooManyInLinks;
                spec.in_links[spec.in_cnt] = lh;
                spec.in_cnt += 1;
            }
            if (ch.src_idx == fields.tile_idx) {
                if (spec.out_cnt >= max_out_links) return error.TooManyOutLinks;
                spec.out_links[spec.out_cnt] = lh;
                spec.out_cnt += 1;
            }
        }
        return spec;
    }

    /// The `(tile_id, tile_kind_id)` this process was launched as.
    pub fn identity(self: *const LaunchSpec) tile.TileIdentity {
        return .{ .name = self.tile_id, .kind_id = self.tile_kind_id };
    }

    /// Verifies that the topology this child rebuilt describes the process it
    /// was launched as: `tile_idx` is a descriptor and that descriptor's
    /// `(name, kind_id)` is this spec's identity. A mismatch means the
    /// supervisor's launch record and topology handoff describe different
    /// runs; the child must exit rather than run as another instance.
    pub fn checkAgainst(self: *const LaunchSpec, topo: topology.Topology) error{ LaunchTileIdxOutOfRange, LaunchIdentityMismatch }!void {
        if (self.tile_idx >= topo.tiles.len) return error.LaunchTileIdxOutOfRange;
        if (!topo.tiles[self.tile_idx].identity().eql(self.identity())) return error.LaunchIdentityMismatch;
    }

    pub fn inLinks(self: *const LaunchSpec) []const link.LinkHandles {
        return self.in_links[0..self.in_cnt];
    }

    pub fn outLinks(self: *const LaunchSpec) []const link.LinkHandles {
        return self.out_links[0..self.out_cnt];
    }

    pub fn shmemPath(self: *const LaunchSpec) []const u8 {
        return self.shmem_path_buf[0..self.shmem_path_len];
    }

    /// The allocation-guard self-test. `readFromFile` has already rejected
    /// any value that is not an `AllocGuardSelfTest`.
    pub fn allocGuardSelfTest(self: *const LaunchSpec) AllocGuardSelfTest {
        return @fromBackingInt(@intCast(self.alloc_guard_self_test));
    }

    const fio = @import("file_io.zig");

    pub fn writeToFile(self: *const LaunchSpec, io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !void {
        var file = try fio.createFile(io, dir, sub_path);
        defer file.close(io);
        try file.writePositionalAll(io, std.mem.asBytes(self), 0);
    }

    pub fn readFromFile(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !LaunchSpec {
        var file = try fio.openFile(io, dir, sub_path);
        defer file.close(io);
        var spec: LaunchSpec = undefined;
        const buf = std.mem.asBytes(&spec);
        const n = try file.readPositionalAll(io, buf, 0);
        if (n != @sizeOf(LaunchSpec)) return error.LaunchSpecTruncated;
        if (spec.magic_field != magic) return error.LaunchSpecBadMagic;
        if (spec.version_field != version) return error.LaunchSpecUnsupportedVersion;
        if (spec.shmem_path_len > shmem_path_cap) return error.LaunchSpecMalformed;
        if (!spec.tick_per_ns.isValid()) return error.LaunchSpecInvalidTickRate;
        if (spec.in_cnt > max_in_links or spec.out_cnt > max_out_links) return error.LaunchSpecMalformed;
        if (std.enums.fromInt(AllocGuardSelfTest, spec.alloc_guard_self_test) == null) return error.LaunchSpecMalformed;
        return spec;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// A rate as fd_tempo measures it on an x86 TSC host.
const test_tick_rate: TickRate = .{ .mu = 2.9, .sigma = 1e-7 };

test "LaunchSpec round-trips through a file" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    const spec = try LaunchSpec.init(.{
        .tile_idx = 3,
        .tile_id = tile_ids.tkpoly,
        .cpu_placement = .{ .exclusive = 2 },
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 4096,
        .shmem_path = "/tmp/tickoni-run",
        .heartbeat_interval_ns = 50_000_000,
        .tick_per_ns = test_tick_rate,
        .crash_after_heartbeats = 7,
        .stuck_after_heartbeats = 0,
        .alloc_guard_self_test = .mmap,
    });
    try spec.writeToFile(std.testing.io, tmp.dir, "tile.spec");

    const read_back = try LaunchSpec.readFromFile(std.testing.io, tmp.dir, "tile.spec");
    try std.testing.expectEqual(@as(u32, 3), read_back.tile_idx);
    try std.testing.expectEqualStrings(tile_ids.tkpoly.slice(), read_back.tile_id.slice());
    try std.testing.expectEqual(cpu_placement.CpuPlacement{ .exclusive = 2 }, read_back.cpu_placement);
    try std.testing.expectEqualStrings("wkinvest", read_back.workspace_name.slice());
    try std.testing.expectEqual(@as(usize, 4096), read_back.cnc_gaddr);
    try std.testing.expectEqualStrings("/tmp/tickoni-run", read_back.shmemPath());
    try std.testing.expectEqual(@as(u64, 50_000_000), read_back.heartbeat_interval_ns);
    try std.testing.expectEqual(test_tick_rate, read_back.tick_per_ns);
    try std.testing.expectEqual(@as(u32, 7), read_back.crash_after_heartbeats);
    try std.testing.expectEqual(@as(?u32, 0), read_back.stuck_after_heartbeats);
    try std.testing.expectEqual(AllocGuardSelfTest.mmap, read_back.allocGuardSelfTest());
    try std.testing.expectEqual(@as(u8, 0), read_back.in_cnt);
    try std.testing.expectEqual(@as(u8, 0), read_back.out_cnt);
}

test "LaunchSpec readFromFile rejects a truncated file" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(std.testing.io, "short.spec", .{});
    try file.writePositionalAll(std.testing.io, &[_]u8{ 1, 2, 3, 4 }, 0);
    file.close(std.testing.io);

    try std.testing.expectError(error.LaunchSpecTruncated, LaunchSpec.readFromFile(std.testing.io, tmp.dir, "short.spec"));
}

test "LaunchSpec readFromFile rejects a bad magic" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var spec = try LaunchSpec.init(.{
        .tile_idx = 0,
        .tile_id = tile_ids.tkings,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
    });
    spec.magic_field = 0xdeadbeef;
    try spec.writeToFile(std.testing.io, tmp.dir, "bad_magic.spec");

    try std.testing.expectError(error.LaunchSpecBadMagic, LaunchSpec.readFromFile(std.testing.io, tmp.dir, "bad_magic.spec"));
}

test "LaunchSpec init rejects an over-long shmem path" {
    var too_long: [shmem_path_cap + 1]u8 = undefined;
    for (&too_long) |*c| c.* = 'a';
    try std.testing.expectError(error.ShmemPathTooLong, LaunchSpec.init(.{
        .tile_idx = 0,
        .tile_id = tile_ids.tkings,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = &too_long,
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
    }));
}

test "LaunchSpec init keeps every matching inbound channel, not just the last (fan-in)" {
    const channels = [_]link.Channel{
        .{ .src_idx = 0, .dst_idx = 2, .depth = 64, .mtu = 128 },
        .{ .src_idx = 1, .dst_idx = 2, .depth = 64, .mtu = 128 },
    };
    const handles = [_]link.LinkHandles{
        .{ .mcache_gaddr = 111, .dcache_gaddr = 0, .fseq_gaddr = 0, .depth = 64, .mtu = 128 },
        .{ .mcache_gaddr = 222, .dcache_gaddr = 0, .fseq_gaddr = 0, .depth = 64, .mtu = 128 },
    };

    const spec = try LaunchSpec.init(.{
        .tile_idx = 2,
        .tile_id = tile_ids.tkaudt,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
        .channels = &channels,
        .link_handles = &handles,
    });

    try std.testing.expectEqual(@as(u8, 2), spec.in_cnt);
    try std.testing.expectEqual(@as(usize, 111), spec.inLinks()[0].mcache_gaddr);
    try std.testing.expectEqual(@as(usize, 222), spec.inLinks()[1].mcache_gaddr);
    try std.testing.expectEqual(@as(u8, 0), spec.out_cnt);
}

test "LaunchSpec init keeps every matching outbound channel (fan-out)" {
    const channels = [_]link.Channel{
        .{ .src_idx = 0, .dst_idx = 1, .depth = 64, .mtu = 128 },
        .{ .src_idx = 0, .dst_idx = 2, .depth = 64, .mtu = 128 },
    };
    const handles = [_]link.LinkHandles{
        .{ .mcache_gaddr = 333, .dcache_gaddr = 0, .fseq_gaddr = 0, .depth = 64, .mtu = 128 },
        .{ .mcache_gaddr = 444, .dcache_gaddr = 0, .fseq_gaddr = 0, .depth = 64, .mtu = 128 },
    };

    const spec = try LaunchSpec.init(.{
        .tile_idx = 0,
        .tile_id = tile_ids.tkings,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
        .channels = &channels,
        .link_handles = &handles,
    });

    try std.testing.expectEqual(@as(u8, 2), spec.out_cnt);
    try std.testing.expectEqual(@as(usize, 333), spec.outLinks()[0].mcache_gaddr);
    try std.testing.expectEqual(@as(usize, 444), spec.outLinks()[1].mcache_gaddr);
    try std.testing.expectEqual(@as(u8, 0), spec.in_cnt);
}

test "LaunchSpec holds the approved 128 inputs and 32 outputs per tile" {
    try std.testing.expectEqual(@as(usize, 128), max_in_links);
    try std.testing.expectEqual(@as(usize, 32), max_out_links);
}

test "LaunchSpec init keeps all 12 result inputs and 13 outputs of the widest tkagnt" {
    // tkagnt at the 11-model maximum: 1 agent request + 11 model results in,
    // 11 model requests + agent audit + terminal result out.
    var channels: [25]link.Channel = undefined;
    var handles: [25]link.LinkHandles = undefined;
    for (0..12) |i| {
        channels[i] = .{ .src_idx = @intCast(10 + i), .dst_idx = 1, .depth = 32, .mtu = 8192 };
        handles[i] = .{ .mcache_gaddr = 1000 + i, .depth = 32, .mtu = 8192 };
    }
    for (0..13) |i| {
        channels[12 + i] = .{ .src_idx = 1, .dst_idx = @intCast(30 + i), .depth = 32, .mtu = 8192 };
        handles[12 + i] = .{ .mcache_gaddr = 2000 + i, .depth = 32, .mtu = 8192 };
    }
    const spec = try LaunchSpec.init(.{
        .tile_idx = 1,
        .tile_id = tile_ids.tkagnt,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
        .channels = &channels,
        .link_handles = &handles,
    });
    try std.testing.expectEqual(@as(u8, 12), spec.in_cnt);
    try std.testing.expectEqual(@as(u8, 13), spec.out_cnt);
    try std.testing.expectEqual(@as(usize, 1011), spec.inLinks()[11].mcache_gaddr);
    try std.testing.expectEqual(@as(usize, 2012), spec.outLinks()[12].mcache_gaddr);
}

test "LaunchSpec carries the resolved tile kind_id through a file" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    const spec = try LaunchSpec.init(.{
        .tile_idx = 9,
        .tile_id = tile_ids.tkmodl,
        .tile_kind_id = 6,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
    });
    try spec.writeToFile(std.testing.io, tmp.dir, "model6.spec");
    const read_back = try LaunchSpec.readFromFile(std.testing.io, tmp.dir, "model6.spec");
    try std.testing.expectEqual(@as(u8, 6), read_back.tile_kind_id);
    try std.testing.expectEqualStrings(tile_ids.tkmodl.slice(), read_back.tile_id.slice());
}

test "LaunchSpec init fails closed when inbound links exceed max_in_links" {
    var channels: [max_in_links + 1]link.Channel = undefined;
    var handles: [max_in_links + 1]link.LinkHandles = undefined;
    for (&channels, &handles, 0..) |*ch, *lh, i| {
        ch.* = .{ .src_idx = @intCast(i + 10), .dst_idx = 5, .depth = 64, .mtu = 128 };
        lh.* = .{ .mcache_gaddr = i + 1, .dcache_gaddr = 0, .fseq_gaddr = 0, .depth = 64, .mtu = 128 };
    }

    try std.testing.expectError(error.TooManyInLinks, LaunchSpec.init(.{
        .tile_idx = 5,
        .tile_id = tile_ids.tkaudt,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
        .channels = &channels,
        .link_handles = &handles,
    }));
}

test "LaunchSpec init fails closed when outbound links exceed max_out_links" {
    var channels: [max_out_links + 1]link.Channel = undefined;
    var handles: [max_out_links + 1]link.LinkHandles = undefined;
    for (&channels, &handles, 0..) |*ch, *lh, i| {
        ch.* = .{ .src_idx = 5, .dst_idx = @intCast(i + 10), .depth = 64, .mtu = 128 };
        lh.* = .{ .mcache_gaddr = i + 1, .dcache_gaddr = 0, .fseq_gaddr = 0, .depth = 64, .mtu = 128 };
    }

    try std.testing.expectError(error.TooManyOutLinks, LaunchSpec.init(.{
        .tile_idx = 5,
        .tile_id = tile_ids.tkagnt,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
        .channels = &channels,
        .link_handles = &handles,
    }));
}

test "LaunchSpec readFromFile rejects a link count above the capacity" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var spec = try LaunchSpec.init(.{
        .tile_idx = 0,
        .tile_id = tile_ids.tkings,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
    });
    spec.in_cnt = 255;
    try spec.writeToFile(std.testing.io, tmp.dir, "in.spec");
    try std.testing.expectError(error.LaunchSpecMalformed, LaunchSpec.readFromFile(std.testing.io, tmp.dir, "in.spec"));

    spec.in_cnt = 0;
    spec.out_cnt = max_out_links + 1;
    try spec.writeToFile(std.testing.io, tmp.dir, "out.spec");
    try std.testing.expectError(error.LaunchSpecMalformed, LaunchSpec.readFromFile(std.testing.io, tmp.dir, "out.spec"));
}

test "LaunchSpec readFromFile rejects an unknown allocation-guard self-test" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var spec = try LaunchSpec.init(.{
        .tile_idx = 0,
        .tile_id = tile_ids.tkings,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
    });
    spec.alloc_guard_self_test = 0xff;
    try spec.writeToFile(std.testing.io, tmp.dir, "guard.spec");
    try std.testing.expectError(error.LaunchSpecMalformed, LaunchSpec.readFromFile(std.testing.io, tmp.dir, "guard.spec"));
}

/// Tick rates no stem can schedule with: not finite, not positive, or with a
/// spread that is not finite and non-negative.
const invalid_tick_rates = [_]TickRate{
    .{ .mu = 0, .sigma = 0 },
    .{ .mu = -1, .sigma = 0 },
    .{ .mu = std.math.nan(f64), .sigma = 0 },
    .{ .mu = std.math.inf(f64), .sigma = 0 },
    .{ .mu = 1, .sigma = -1 },
    .{ .mu = 1, .sigma = std.math.nan(f64) },
    .{ .mu = 1, .sigma = std.math.inf(f64) },
};

test "TickRate adoptedLine fits every f64, however small or large" {
    var buf: TickRate.AdoptedLine = undefined;
    const extremes = [_]f64{ std.math.floatMin(f64), std.math.floatTrueMin(f64), std.math.floatMax(f64), -std.math.floatMax(f64), std.math.nan(f64), std.math.inf(f64) };
    for (extremes) |mu| for (extremes) |sigma| {
        _ = (TickRate{ .mu = mu, .sigma = sigma }).adoptedLine(&buf);
    };
    try std.testing.expectEqualStrings("tick_per_ns adopted mu=2.9e0 sigma=1e-7", test_tick_rate.adoptedLine(&buf));
}

test "LaunchSpec init refuses a tick rate no stem can schedule with" {
    for (invalid_tick_rates) |rate| {
        try std.testing.expectError(error.InvalidTickRate, LaunchSpec.init(.{
            .tile_idx = 0,
            .tile_id = tile_ids.tkings,
            .cpu_placement = .floating,
            .workspace_name = try link.WorkspaceName.parse("wkinvest"),
            .cnc_gaddr = 0,
            .shmem_path = "/tmp",
            .heartbeat_interval_ns = 1,
            .tick_per_ns = rate,
        }));
    }
}

test "LaunchSpec readFromFile rejects a tick rate no stem can schedule with" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var spec = try LaunchSpec.init(.{
        .tile_idx = 0,
        .tile_id = tile_ids.tkings,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
    });
    for (invalid_tick_rates) |rate| {
        spec.tick_per_ns = rate;
        try spec.writeToFile(std.testing.io, tmp.dir, "tick.spec");
        try std.testing.expectError(error.LaunchSpecInvalidTickRate, LaunchSpec.readFromFile(std.testing.io, tmp.dir, "tick.spec"));
    }
}

test "LaunchSpec readFromFile rejects a previous version" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var spec = try LaunchSpec.init(.{
        .tile_idx = 0,
        .tile_id = tile_ids.tkings,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
    });
    spec.version_field = version - 1;
    try spec.writeToFile(std.testing.io, tmp.dir, "old.spec");
    try std.testing.expectError(error.LaunchSpecUnsupportedVersion, LaunchSpec.readFromFile(std.testing.io, tmp.dir, "old.spec"));
}

test "LaunchSpec checkAgainst accepts the descriptor this process was launched as" {
    const tiles = [_]tile.TileDescriptor{
        .{ .id = 0, .name = tile_ids.tkagnt },
        .{ .id = 1, .name = tile_ids.tkmodl, .kind_id = 0 },
        .{ .id = 2, .name = tile_ids.tkmodl, .kind_id = 1 },
    };
    const topo = topology.Topology{ .tiles = &tiles, .channels = &.{} };
    const spec = try LaunchSpec.init(.{
        .tile_idx = 2,
        .tile_id = tile_ids.tkmodl,
        .tile_kind_id = 1,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
    });
    try spec.checkAgainst(topo);
}

test "LaunchSpec checkAgainst rejects a swapped kind_id" {
    // Launched as tkmodl#0 but descriptor 2 is tkmodl#1: running would attach
    // this process to the other instance's links and config.
    const tiles = [_]tile.TileDescriptor{
        .{ .id = 0, .name = tile_ids.tkagnt },
        .{ .id = 1, .name = tile_ids.tkmodl, .kind_id = 0 },
        .{ .id = 2, .name = tile_ids.tkmodl, .kind_id = 1 },
    };
    const topo = topology.Topology{ .tiles = &tiles, .channels = &.{} };
    const spec = try LaunchSpec.init(.{
        .tile_idx = 2,
        .tile_id = tile_ids.tkmodl,
        .tile_kind_id = 0,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
    });
    try std.testing.expectError(error.LaunchIdentityMismatch, spec.checkAgainst(topo));
}

test "LaunchSpec checkAgainst rejects a wrong tile name and an out-of-range index" {
    const tiles = [_]tile.TileDescriptor{
        .{ .id = 0, .name = tile_ids.tkagnt },
        .{ .id = 1, .name = tile_ids.tkmodl },
    };
    const topo = topology.Topology{ .tiles = &tiles, .channels = &.{} };
    var spec = try LaunchSpec.init(.{
        .tile_idx = 1,
        .tile_id = tile_ids.tkaudt,
        .cpu_placement = .floating,
        .workspace_name = try link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "/tmp",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = test_tick_rate,
    });
    try std.testing.expectError(error.LaunchIdentityMismatch, spec.checkAgainst(topo));

    spec.tile_idx = 2;
    try std.testing.expectError(error.LaunchTileIdxOutOfRange, spec.checkAgainst(topo));
}
