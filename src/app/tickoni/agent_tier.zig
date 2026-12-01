/// tkagnt's starting tier handoff (plan v2.NN-investment-full-workflow-stubs,
/// Task 15).
///
/// tkagnt, not the request, picks the model tier: it serves every chat request
/// at its current tier. The run configuration supplies the tier it starts with
/// (`RunInputs.agent_tier`); an allowed agent tier update event changes it
/// while the run is live. The supervisor writes the starting tier once, to
/// `tkagnt.tier` beside topology.spec, before any child exists, and only the
/// tkagnt child reads it back and installs it in the C tile
/// (`tkagnt_set_tier`), which refuses to start without one.
///
/// The file is one fixed record (`Record`): magic, version, the tier ordinal
/// and a reserved byte that must be zero. Decoding checks every byte before
/// the tier reaches the tile.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const model_instances = @import("model_instances.zig");

const Tier = rt.model_tier.TkAgntModelTier;

pub const file_name = "tkagnt.tier";
pub const record_magic: u32 = 0x544b4154; // "TKAT"
pub const record_version: u16 = 1;

pub const Record = extern struct {
    magic: u32 = record_magic,
    version: u16 = record_version,
    tier: u8,
    reserved: u8 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Record) == 8);
}

pub const ValidateError = error{ AgentTierNotChat, AgentTierUnserved };

pub const ReadError = error{
    TierTruncated,
    TierTrailingBytes,
    TierBadMagic,
    TierBadVersion,
    TierMalformed,
};

/// The starting tier against the run's model instances, before anything is
/// written: a chat tier (the embedding tier serves embedding requests alone)
/// that one of `configs` serves.
pub fn validate(tier: Tier, configs: []const model_instances.InstanceConfig) ValidateError!void {
    if (tier == .embedding) return error.AgentTierNotChat;
    for (configs) |c| {
        if (c.tier == tier) return;
    }
    return error.AgentTierUnserved;
}

/// Path of the file: beside topology.spec in `run_dir`, or relative to the
/// directory handle when `run_dir` is empty (tests).
pub fn path(buf: []u8, run_dir: []const u8) std.fmt.BufPrintError![]const u8 {
    if (run_dir.len > 0) return std.fmt.bufPrint(buf, "{s}/" ++ file_name, .{run_dir});
    return std.fmt.bufPrint(buf, file_name, .{});
}

/// Writes the file. The caller validates first (`validate`).
pub fn write(io: std.Io, dir: std.Io.Dir, run_dir: []const u8, tier: Tier) !void {
    var path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
    const file_path = try path(&path_buf, run_dir);
    var file = try rt.file_io.createOwnerOnlyFile(io, dir, file_path);
    defer file.close(io);
    const record = Record{ .tier = @backingInt(tier) };
    try file.writePositionalAll(io, std.mem.asBytes(&record), 0);
}

/// Validates every byte of `r` and returns the tier it names.
pub fn decode(r: Record) ReadError!Tier {
    if (r.magic != record_magic) return error.TierBadMagic;
    if (r.version != record_version) return error.TierBadVersion;
    if (r.reserved != 0) return error.TierMalformed;
    return Tier.fromInt(r.tier) orelse error.TierMalformed;
}

/// Reads the file and installs the tier in this process's tkagnt tile.
/// Fail closed: a missing, short, long, mis-magic'd or mis-versioned file, an
/// unknown tier, or a tier the tile refuses (not a chat tier) stops the child
/// before the tile runs. Returns the tier installed.
pub fn install(io: std.Io, dir: std.Io.Dir, file_path: []const u8) !Tier {
    var file = try rt.file_io.openFile(io, dir, file_path);
    defer file.close(io);
    var record: Record = undefined;
    if ((try file.readPositionalAll(io, std.mem.asBytes(&record), 0)) != @sizeOf(Record)) return error.TierTruncated;
    var extra: [1]u8 = undefined;
    if ((try file.readPositionalAll(io, &extra, @sizeOf(Record))) != 0) return error.TierTrailingBytes;
    const tier = try decode(record);
    try c_abi.tkagnt.setTier(@backingInt(tier));
    return tier;
}

fn testConfig(tier: Tier) model_instances.InstanceConfig {
    return .{ .kind_id = 0, .tier = tier, .config = std.mem.zeroes(c_abi.tkmodl.TkModlRuntimeConfig) };
}

test "validate: a chat tier one instance serves" {
    const configs = [_]model_instances.InstanceConfig{ testConfig(.low), testConfig(.embedding) };
    try validate(.low, &configs);
    try std.testing.expectError(error.AgentTierNotChat, validate(.embedding, &configs));
    try std.testing.expectError(error.AgentTierUnserved, validate(.high, &configs));
    try std.testing.expectError(error.AgentTierUnserved, validate(.low, &.{}));
}

test "a tier round-trips through the file into the tile" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(std.testing.io, tmp.dir, "", .medium);
    try std.testing.expectEqual(Tier.medium, try install(std.testing.io, tmp.dir, file_name));
}

test "install refuses a missing, truncated, trailing or malformed file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try std.testing.expectError(error.FileNotFound, install(io, tmp.dir, file_name));

    var file = try tmp.dir.createFile(io, file_name, .{});
    try file.writePositionalAll(io, &[_]u8{ 1, 2, 3 }, 0);
    file.close(io);
    try std.testing.expectError(error.TierTruncated, install(io, tmp.dir, file_name));

    const good = Record{ .tier = @backingInt(Tier.low) };
    file = try tmp.dir.createFile(io, file_name, .{});
    try file.writePositionalAll(io, std.mem.asBytes(&good), 0);
    try file.writePositionalAll(io, "x", @sizeOf(Record));
    file.close(io);
    try std.testing.expectError(error.TierTrailingBytes, install(io, tmp.dir, file_name));

    var bad = good;
    bad.magic = 0xdeadbeef;
    try std.testing.expectError(error.TierBadMagic, decode(bad));
    bad = good;
    bad.version = record_version + 1;
    try std.testing.expectError(error.TierBadVersion, decode(bad));
    bad = good;
    bad.reserved = 1;
    try std.testing.expectError(error.TierMalformed, decode(bad));
    bad = good;
    bad.tier = @intCast(Tier.count);
    try std.testing.expectError(error.TierMalformed, decode(bad));

    // A known tier the tile refuses: the embedding tier.
    const embedding = Record{ .tier = @backingInt(Tier.embedding) };
    file = try tmp.dir.createFile(io, file_name, .{});
    try file.writePositionalAll(io, std.mem.asBytes(&embedding), 0);
    file.close(io);
    try std.testing.expectError(error.NotAChatTier, install(io, tmp.dir, file_name));
}
