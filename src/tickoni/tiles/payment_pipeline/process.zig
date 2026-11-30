/// v2.14.S1 process-mode payment-pipeline run configuration: the single
/// file the supervisor writes once per run (writeProcessConfig below) and
/// every stem tile reads before its C harness starts (readProcessConfig,
/// via src/app/tickoni/tile_main_config.zig). The decision logic itself —
/// hashing, framing validation, dedup comparison, policy decision, audit
/// record building — lives in runtime.zig/audit_sink.zig and the stem
/// shims; this file owns only the config handoff.
///
/// v2.14.S8.T2: the config carries a PaymentPipelineConfig by value instead
/// of reading event_count/policy_limit_cents/duplicate/inject_malformed off
/// a LaunchSpec — this file has no dependency on LaunchSpec's shape at all.
///
const std = @import("std");
const rt = @import("runtime");
const util = @import("util");
const payment_runtime = @import("runtime.zig");
const model_request_source = @import("model_request_source.zig");

// ---------------------------------------------------------------------------
// Payment-pipeline process-mode config: round-tripped through a single file
// shared by every tile in the run (identical for all of them), separate
// from each tile's own LaunchSpec. Same magic/version/fail-closed idiom as
// runtime/launch_spec.zig's LaunchSpec.
// ---------------------------------------------------------------------------

pub const process_config_magic: u32 = 0x544b5043; // "TKPC"
/// v4: ModelRequestSource carries per-slot tiers, the prompt/response shape and a
/// test-only stream fault.
/// v5: the pipeline config carries the full workflow's dispatch template.
/// v6: the pipeline config no longer carries the thread-mode ingest sandbox-failure hook.
/// v7: no tkings model-request source (the test harness publishes requests on
/// tkings's input link) and no stuck-tile hook (it moved to the LaunchSpec).
/// v8: the dispatch template's source carries no stream fault (agent requests
/// are one fixed fragment that names its prompt by reference).
/// v9 (SEC-18): the file is an explicit fixed-layout record (`ProcessConfigFile`)
/// of fixed-width integers with no implicit padding, encoded from and decoded
/// into `ProcessRuntimeConfig` field by field, never a memory image of it.
pub const process_config_version: u16 = 9;

/// Upper bound on a run's synthetic event count (SEC-18).
pub const max_event_count: u64 = 1_000_000;

pub const ProcessRuntimeConfig = struct {
    pipeline: payment_runtime.PaymentPipelineConfig = .{},
};

const pattern_cap = model_request_source.pattern_cap;

/// SEC-18: the on-disk record. `ProcessRuntimeConfig` holds `bool`s, non-pointer
/// optionals and enums, none of which has a guaranteed in-memory representation,
/// so the file carries each of them as a plain integer: a flag byte for every
/// `bool` and optional, the enum's backing integer for every enum. Every byte of
/// the record belongs to a named field (no implicit padding, checked below), so
/// `decode` validates the whole file before any of it becomes a typed value.
pub const ProcessConfigFile = extern struct {
    magic_field: u32 = process_config_magic,
    version_field: u16 = process_config_version,
    has_duplicate: u8 = 0,
    inject_malformed: u8 = 0,
    event_count: u64 = 0,
    queue_depth: u64 = 0,
    policy_limit_cents: i64 = 0,
    duplicate_offset: u64 = 0,
    duplicate_source: u64 = 0,
    has_dispatch_template: u8 = 0,
    template_pattern_len: u8 = 0,
    template_fixtures: u8 = 0,
    reserved: u8 = 0,
    template_prompt_bytes: u32 = 0,
    template_response_bytes: u32 = 0,
    template_timeout_ms: u32 = 0,
    template_pattern: [pattern_cap]u8 = @splat(0),
    template_tiers: [pattern_cap]u8 = @splat(0),

    comptime {
        var field_bytes: usize = 0;
        for (@typeInfo(ProcessConfigFile).@"struct".field_types) |T| field_bytes += @sizeOf(T);
        if (field_bytes != @sizeOf(ProcessConfigFile)) @compileError("ProcessConfigFile has implicit padding");
    }
};

fn flag(b: bool) u8 {
    return @intFromBool(b);
}

/// The record for `cfg`. Fails if `cfg` is one `decode` would reject, so the
/// supervisor never writes a file its children refuse.
pub fn encode(cfg: ProcessRuntimeConfig) !ProcessConfigFile {
    const p = cfg.pipeline;
    var f = ProcessConfigFile{
        .has_duplicate = flag(p.duplicate != null),
        .inject_malformed = flag(p.inject_malformed),
        .event_count = p.event_count,
        .queue_depth = std.math.cast(u64, p.queue_depth) orelse return error.ProcessConfigMalformed,
        .policy_limit_cents = p.policy_limit_cents,
        .has_dispatch_template = flag(p.dispatch_template != null),
    };
    if (p.duplicate) |dup| {
        f.duplicate_offset = dup.offset;
        f.duplicate_source = dup.source;
    }
    if (p.dispatch_template) |t| {
        f.template_pattern_len = t.pattern_len;
        f.template_fixtures = t.shape.fixtures;
        f.template_prompt_bytes = t.shape.prompt_bytes;
        f.template_response_bytes = t.shape.response_bytes;
        f.template_timeout_ms = t.shape.timeout_ms;
        for (t.pattern, &f.template_pattern) |kind, *b| b.* = @backingInt(kind);
        f.template_tiers = t.tiers;
    }
    _ = try decode(f);
    return f;
}

/// Validates every field of `f` and builds the config it describes. Rejects,
/// with `error.ProcessConfigMalformed`: a flag byte other than 0 or 1, a nonzero
/// reserved byte, bytes for an absent optional, an event count above
/// `max_event_count`, a queue depth that is not a nonzero power of two, a
/// negative policy limit, a duplicate that names itself as its source, and a
/// dispatch template whose pattern length is out of range, whose request kind or
/// tier is not a known enum value in any slot, or whose shape has no fixtures.
pub fn decode(f: ProcessConfigFile) !ProcessRuntimeConfig {
    if (f.magic_field != process_config_magic) return error.ProcessConfigBadMagic;
    if (f.version_field != process_config_version) return error.ProcessConfigUnsupportedVersion;
    if (f.reserved != 0) return error.ProcessConfigMalformed;

    const has_duplicate = try decodeFlag(f.has_duplicate);
    const inject_malformed = try decodeFlag(f.inject_malformed);
    const has_dispatch_template = try decodeFlag(f.has_dispatch_template);

    if (f.event_count > max_event_count) return error.ProcessConfigMalformed;
    if (f.queue_depth == 0 or !std.math.isPowerOfTwo(f.queue_depth)) return error.ProcessConfigMalformed;
    const queue_depth = std.math.cast(usize, f.queue_depth) orelse return error.ProcessConfigMalformed;
    if (f.policy_limit_cents < 0) return error.ProcessConfigMalformed;

    var duplicate: ?payment_runtime.DuplicateConfig = null;
    if (has_duplicate) {
        if (f.duplicate_offset == f.duplicate_source) return error.ProcessConfigMalformed;
        duplicate = .{ .offset = f.duplicate_offset, .source = f.duplicate_source };
    } else if (f.duplicate_offset != 0 or f.duplicate_source != 0) return error.ProcessConfigMalformed;

    return .{ .pipeline = .{
        .event_count = f.event_count,
        .queue_depth = queue_depth,
        .policy_limit_cents = f.policy_limit_cents,
        .duplicate = duplicate,
        .inject_malformed = inject_malformed,
        .dispatch_template = if (has_dispatch_template) try decodeTemplate(f) else blk: {
            if (!templateBytesZero(f)) return error.ProcessConfigMalformed;
            break :blk null;
        },
    } };
}

fn decodeFlag(b: u8) !bool {
    return switch (b) {
        0 => false,
        1 => true,
        else => error.ProcessConfigMalformed,
    };
}

fn templateBytesZero(f: ProcessConfigFile) bool {
    const zero: [pattern_cap]u8 = @splat(0);
    return f.template_pattern_len == 0 and f.template_fixtures == 0 and
        f.template_prompt_bytes == 0 and f.template_response_bytes == 0 and f.template_timeout_ms == 0 and
        std.mem.eql(u8, &f.template_pattern, &zero) and std.mem.eql(u8, &f.template_tiers, &zero);
}

fn decodeTemplate(f: ProcessConfigFile) !model_request_source.ModelRequestSource {
    if (f.template_pattern_len == 0 or f.template_pattern_len > pattern_cap) return error.ProcessConfigMalformed;
    // `fixtureIndexAt` divides by the fixture count.
    if (f.template_fixtures == 0) return error.ProcessConfigMalformed;
    var t = model_request_source.ModelRequestSource{
        .pattern_len = f.template_pattern_len,
        .shape = .{
            .prompt_bytes = f.template_prompt_bytes,
            .response_bytes = f.template_response_bytes,
            .fixtures = f.template_fixtures,
            .timeout_ms = f.template_timeout_ms,
        },
    };
    for (f.template_pattern, &t.pattern) |b, *kind|
        kind.* = std.enums.fromInt(model_request_source.RequestKind, b) orelse return error.ProcessConfigMalformed;
    for (f.template_tiers) |tier|
        if (rt.model_tier.TkAgntModelTier.fromInt(tier) == null) return error.ProcessConfigMalformed;
    t.tiers = f.template_tiers;
    return t;
}

/// Writes `cfg` to `sub_path`, readable and writable by its owner only (SEC-18).
pub fn writeProcessConfig(cfg: ProcessRuntimeConfig, io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !void {
    const file_struct = try encode(cfg);
    var file = try rt.file_io.createOwnerOnlyFile(io, dir, sub_path);
    defer file.close(io);
    try file.writePositionalAll(io, std.mem.asBytes(&file_struct), 0);
}

pub fn readProcessConfig(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !ProcessRuntimeConfig {
    var file = try rt.file_io.openFile(io, dir, sub_path);
    defer file.close(io);
    var file_struct: ProcessConfigFile = undefined;
    const n = try file.readPositionalAll(io, std.mem.asBytes(&file_struct), 0);
    if (n != @sizeOf(ProcessConfigFile)) return error.ProcessConfigTruncated;
    var extra: [1]u8 = undefined;
    if ((try file.readPositionalAll(io, &extra, @sizeOf(ProcessConfigFile))) != 0) return error.ProcessConfigTrailingBytes;
    return decode(file_struct);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// A config that sets every field, including both optionals.
fn fullConfig() ProcessRuntimeConfig {
    var template = model_request_source.ModelRequestSource{
        .pattern_len = 3,
        .shape = .{ .prompt_bytes = 100_000, .response_bytes = 2_000, .fixtures = 2, .timeout_ms = 5_000 },
    };
    template.pattern[1] = .missing_budget;
    template.pattern[2] = .bad_embedding_dimension;
    template.tiers[0] = @backingInt(rt.model_tier.TkAgntModelTier.classifier_fast);
    template.tiers[1] = @backingInt(rt.model_tier.TkAgntModelTier.embedding);
    template.tiers[2] = @backingInt(rt.model_tier.TkAgntModelTier.max);
    return .{ .pipeline = .{
        .event_count = 123,
        .queue_depth = 128,
        .policy_limit_cents = 45_600,
        .duplicate = .{ .offset = 3, .source = 1 },
        .inject_malformed = true,
        .dispatch_template = template,
    } };
}

fn writeRaw(dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    var file = try dir.createFile(std.testing.io, name, .{});
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, bytes, 0);
}

test "ProcessConfig round-trips through a file" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    const cfg = fullConfig();
    try writeProcessConfig(cfg, std.testing.io, tmp.dir, "payment_pipeline.config");

    const read_back = try readProcessConfig(std.testing.io, tmp.dir, "payment_pipeline.config");
    try std.testing.expectEqualDeep(cfg, read_back);
    try std.testing.expectEqual(@as(u64, 123), read_back.pipeline.event_count);
    try std.testing.expectEqual(@as(i64, 45_600), read_back.pipeline.policy_limit_cents);
    try std.testing.expect(read_back.pipeline.inject_malformed);
}

test "ProcessConfig round-trips the defaults, with both optionals absent" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    try writeProcessConfig(.{}, std.testing.io, tmp.dir, "payment_pipeline.config");
    const read_back = try readProcessConfig(std.testing.io, tmp.dir, "payment_pipeline.config");
    try std.testing.expectEqualDeep(ProcessRuntimeConfig{}, read_back);
    try std.testing.expect(read_back.pipeline.duplicate == null);
    try std.testing.expect(read_back.pipeline.dispatch_template == null);
    try std.testing.expect(!read_back.pipeline.inject_malformed);
}

test "ProcessConfig accepts the boundary values" {
    var cfg = fullConfig();
    cfg.pipeline.event_count = max_event_count;
    cfg.pipeline.queue_depth = 1;
    cfg.pipeline.policy_limit_cents = 0;
    cfg.pipeline.dispatch_template.?.pattern_len = pattern_cap;
    cfg.pipeline.dispatch_template.?.shape.fixtures = 1;
    for (&cfg.pipeline.dispatch_template.?.tiers) |*t| t.* = rt.model_tier.TkAgntModelTier.count - 1;
    try std.testing.expectEqualDeep(cfg, try decode(try encode(cfg)));
}

test "ProcessConfigFile has a fixed layout with no implicit padding" {
    try std.testing.expectEqual(@as(usize, 96), @sizeOf(ProcessConfigFile));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ProcessConfigFile, "magic_field"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ProcessConfigFile, "event_count"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(ProcessConfigFile, "has_dispatch_template"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(ProcessConfigFile, "template_pattern"));
}

test "ProcessConfig writes the file readable and writable by its owner only" {
    if (!@hasDecl(std.Io.File.Permissions, "toMode")) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    // A stale file with wide access is narrowed, not reused as is.
    var stale = try tmp.dir.createFile(std.testing.io, "payment_pipeline.config", .{ .permissions = std.Io.File.Permissions.fromMode(0o666) });
    try stale.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o666));
    stale.close(std.testing.io);

    try writeProcessConfig(fullConfig(), std.testing.io, tmp.dir, "payment_pipeline.config");
    var file = try tmp.dir.openFile(std.testing.io, "payment_pipeline.config", .{});
    defer file.close(std.testing.io);
    const stat = try file.stat(std.testing.io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "ProcessConfig readProcessConfig rejects a truncated file" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    try writeRaw(tmp.dir, "short.config", &[_]u8{ 1, 2, 3, 4 });
    try std.testing.expectError(error.ProcessConfigTruncated, readProcessConfig(std.testing.io, tmp.dir, "short.config"));

    // One byte short of a valid record.
    const f = try encode(fullConfig());
    try writeRaw(tmp.dir, "short_by_one.config", std.mem.asBytes(&f)[0 .. @sizeOf(ProcessConfigFile) - 1]);
    try std.testing.expectError(error.ProcessConfigTruncated, readProcessConfig(std.testing.io, tmp.dir, "short_by_one.config"));
}

test "ProcessConfig readProcessConfig rejects trailing bytes after a valid record" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    const f = try encode(fullConfig());
    var bytes: [@sizeOf(ProcessConfigFile) + 1]u8 = undefined;
    @memcpy(bytes[0..@sizeOf(ProcessConfigFile)], std.mem.asBytes(&f));
    bytes[@sizeOf(ProcessConfigFile)] = 0;
    try writeRaw(tmp.dir, "long.config", &bytes);
    try std.testing.expectError(error.ProcessConfigTrailingBytes, readProcessConfig(std.testing.io, tmp.dir, "long.config"));
}

test "ProcessConfig readProcessConfig rejects a bad magic and an unsupported version" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var f = try encode(fullConfig());
    f.magic_field = 0xdeadbeef;
    try writeRaw(tmp.dir, "bad_magic.config", std.mem.asBytes(&f));
    try std.testing.expectError(error.ProcessConfigBadMagic, readProcessConfig(std.testing.io, tmp.dir, "bad_magic.config"));

    f = try encode(fullConfig());
    f.version_field = process_config_version - 1;
    try writeRaw(tmp.dir, "old_version.config", std.mem.asBytes(&f));
    try std.testing.expectError(error.ProcessConfigUnsupportedVersion, readProcessConfig(std.testing.io, tmp.dir, "old_version.config"));
}

test "ProcessConfig readProcessConfig rejects every malformed field" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    const Mutation = *const fn (*ProcessConfigFile) void;
    const M = struct {
        fn reserved(f: *ProcessConfigFile) void {
            f.reserved = 1;
        }
        fn eventCountOverMax(f: *ProcessConfigFile) void {
            f.event_count = max_event_count + 1;
        }
        fn queueDepthZero(f: *ProcessConfigFile) void {
            f.queue_depth = 0;
        }
        fn queueDepthNotPowerOfTwo(f: *ProcessConfigFile) void {
            f.queue_depth = 63;
        }
        fn negativePolicyLimit(f: *ProcessConfigFile) void {
            f.policy_limit_cents = -1;
        }
        fn duplicateFlagNotBool(f: *ProcessConfigFile) void {
            f.has_duplicate = 2;
        }
        fn duplicateIsItsOwnSource(f: *ProcessConfigFile) void {
            f.duplicate_source = f.duplicate_offset;
        }
        fn absentDuplicateWithBytes(f: *ProcessConfigFile) void {
            f.has_duplicate = 0;
        }
        fn injectMalformedNotBool(f: *ProcessConfigFile) void {
            f.inject_malformed = 0xff;
        }
        fn templateFlagNotBool(f: *ProcessConfigFile) void {
            f.has_dispatch_template = 2;
        }
        fn absentTemplateWithBytes(f: *ProcessConfigFile) void {
            f.has_dispatch_template = 0;
        }
        fn patternLenZero(f: *ProcessConfigFile) void {
            f.template_pattern_len = 0;
        }
        fn patternLenOverCap(f: *ProcessConfigFile) void {
            f.template_pattern_len = pattern_cap + 1;
        }
        fn unknownKindInUsedSlot(f: *ProcessConfigFile) void {
            f.template_pattern[0] = 200;
        }
        fn unknownKindInUnusedSlot(f: *ProcessConfigFile) void {
            f.template_pattern[pattern_cap - 1] = @typeInfo(model_request_source.RequestKind).@"enum".field_names.len;
        }
        fn unknownTierInUsedSlot(f: *ProcessConfigFile) void {
            f.template_tiers[0] = rt.model_tier.TkAgntModelTier.count;
        }
        fn unknownTierInUnusedSlot(f: *ProcessConfigFile) void {
            f.template_tiers[pattern_cap - 1] = 0xff;
        }
        fn noFixtures(f: *ProcessConfigFile) void {
            f.template_fixtures = 0;
        }
    };
    const cases = [_]struct { name: []const u8, mutate: Mutation }{
        .{ .name = "reserved", .mutate = M.reserved },
        .{ .name = "event_count_over_max", .mutate = M.eventCountOverMax },
        .{ .name = "queue_depth_zero", .mutate = M.queueDepthZero },
        .{ .name = "queue_depth_not_pow2", .mutate = M.queueDepthNotPowerOfTwo },
        .{ .name = "negative_policy_limit", .mutate = M.negativePolicyLimit },
        .{ .name = "duplicate_flag_not_bool", .mutate = M.duplicateFlagNotBool },
        .{ .name = "duplicate_own_source", .mutate = M.duplicateIsItsOwnSource },
        .{ .name = "absent_duplicate_bytes", .mutate = M.absentDuplicateWithBytes },
        .{ .name = "inject_malformed_not_bool", .mutate = M.injectMalformedNotBool },
        .{ .name = "template_flag_not_bool", .mutate = M.templateFlagNotBool },
        .{ .name = "absent_template_bytes", .mutate = M.absentTemplateWithBytes },
        .{ .name = "pattern_len_zero", .mutate = M.patternLenZero },
        .{ .name = "pattern_len_over_cap", .mutate = M.patternLenOverCap },
        .{ .name = "unknown_kind_used", .mutate = M.unknownKindInUsedSlot },
        .{ .name = "unknown_kind_unused", .mutate = M.unknownKindInUnusedSlot },
        .{ .name = "unknown_tier_used", .mutate = M.unknownTierInUsedSlot },
        .{ .name = "unknown_tier_unused", .mutate = M.unknownTierInUnusedSlot },
        .{ .name = "no_fixtures", .mutate = M.noFixtures },
    };
    for (cases) |c| {
        var f = try encode(fullConfig());
        c.mutate(&f);
        try writeRaw(tmp.dir, c.name, std.mem.asBytes(&f));
        _ = readProcessConfig(std.testing.io, tmp.dir, c.name) catch |err| {
            std.testing.expectEqual(error.ProcessConfigMalformed, err) catch |e| {
                std.debug.print("case {s}: {s}\n", .{ c.name, @errorName(err) });
                return e;
            };
            continue;
        };
        std.debug.print("case {s}: accepted\n", .{c.name});
        return error.TestExpectedError;
    }
}

test "ProcessConfig writeProcessConfig refuses a config its readers would reject and writes nothing" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var bad_depth = fullConfig();
    bad_depth.pipeline.queue_depth = 0;
    var self_duplicate = fullConfig();
    self_duplicate.pipeline.duplicate = .{ .offset = 4, .source = 4 };
    var no_fixtures = fullConfig();
    no_fixtures.pipeline.dispatch_template.?.shape.fixtures = 0;
    var over_max = fullConfig();
    over_max.pipeline.event_count = max_event_count + 1;
    var negative_limit = fullConfig();
    negative_limit.pipeline.policy_limit_cents = -1;

    for ([_]ProcessRuntimeConfig{ bad_depth, self_duplicate, no_fixtures, over_max, negative_limit }) |cfg| {
        try std.testing.expectError(error.ProcessConfigMalformed, writeProcessConfig(cfg, std.testing.io, tmp.dir, "refused.config"));
        try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, "refused.config", .{}));
    }
}
