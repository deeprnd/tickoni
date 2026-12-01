/// tkdisp's dispatch template file, `tkdisp.template`: the request template
/// tkdisp sends for every payment event it receives (decision O2). The
/// supervisor writes it beside the run's topology.spec when the topology has
/// tkdisp, and only then; the tkdisp child reads it
/// (`src/app/tickoni/tile_handoff.zig`) before its C harness starts.
///
/// The file is an explicit fixed-layout record (`TemplateFile`) of fixed-width
/// integers with no implicit padding, encoded from and decoded into a
/// `ModelRequestSource` field by field, never a memory image of it (SEC-18).
/// Decoding validates every byte before any of it becomes a typed value.
const std = @import("std");
const rt = @import("runtime");
const util = @import("util");
const model_request_source = @import("model_request_source.zig");

/// The file name, beside the run's topology.spec.
pub const file_name = "tkdisp.template";

pub const template_magic: u32 = 0x544b4454; // "TKDT"
pub const template_version: u16 = 1;

const pattern_cap = model_request_source.pattern_cap;

/// The on-disk record. Every byte belongs to a named field (no implicit
/// padding, checked below).
pub const TemplateFile = extern struct {
    magic_field: u32 = template_magic,
    version_field: u16 = template_version,
    pattern_len: u8 = 0,
    fixtures: u8 = 0,
    prompt_bytes: u32 = 0,
    response_bytes: u32 = 0,
    timeout_ms: u32 = 0,
    reserved: u32 = 0,
    pattern: [pattern_cap]u8 = @splat(0),
    tiers: [pattern_cap]u8 = @splat(0),

    comptime {
        var field_bytes: usize = 0;
        for (@typeInfo(TemplateFile).@"struct".field_types) |T| field_bytes += @sizeOf(T);
        if (field_bytes != @sizeOf(TemplateFile)) @compileError("TemplateFile has implicit padding");
    }
};

/// The record for `t`. Fails if `t` is one `decode` would reject, so the
/// supervisor never writes a file tkdisp refuses.
pub fn encode(t: model_request_source.ModelRequestSource) !TemplateFile {
    var f = TemplateFile{
        .pattern_len = t.pattern_len,
        .fixtures = t.shape.fixtures,
        .prompt_bytes = t.shape.prompt_bytes,
        .response_bytes = t.shape.response_bytes,
        .timeout_ms = t.shape.timeout_ms,
        .tiers = t.tiers,
    };
    for (t.pattern, &f.pattern) |kind, *b| b.* = @backingInt(kind);
    _ = try decode(f);
    return f;
}

/// Validates every field of `f` and builds the template it describes. Rejects,
/// with `error.TemplateMalformed`: a nonzero reserved field, a pattern length
/// out of range, a request kind or tier that is not a known enum value in any
/// slot, and a shape with no fixtures.
pub fn decode(f: TemplateFile) !model_request_source.ModelRequestSource {
    if (f.magic_field != template_magic) return error.TemplateBadMagic;
    if (f.version_field != template_version) return error.TemplateUnsupportedVersion;
    if (f.reserved != 0) return error.TemplateMalformed;
    if (f.pattern_len == 0 or f.pattern_len > pattern_cap) return error.TemplateMalformed;
    // `fixtureIndexAt` divides by the fixture count.
    if (f.fixtures == 0) return error.TemplateMalformed;
    var t = model_request_source.ModelRequestSource{
        .pattern_len = f.pattern_len,
        .shape = .{
            .prompt_bytes = f.prompt_bytes,
            .response_bytes = f.response_bytes,
            .fixtures = f.fixtures,
            .timeout_ms = f.timeout_ms,
        },
    };
    for (f.pattern, &t.pattern) |b, *kind|
        kind.* = std.enums.fromInt(model_request_source.RequestKind, b) orelse return error.TemplateMalformed;
    for (f.tiers) |tier|
        if (rt.model_tier.TkAgntModelTier.fromInt(tier) == null) return error.TemplateMalformed;
    t.tiers = f.tiers;
    return t;
}

/// `<shmem_path>/tkdisp.template`, or the bare file name for an empty path.
pub fn path(buf: []u8, shmem_path: []const u8) ![]const u8 {
    if (shmem_path.len == 0) return std.fmt.bufPrint(buf, "{s}", .{file_name});
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ shmem_path, file_name });
}

/// Writes `t` to `sub_path`, readable and writable by its owner only (SEC-18).
pub fn write(t: model_request_source.ModelRequestSource, io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !void {
    const file_struct = try encode(t);
    var file = try rt.file_io.createOwnerOnlyFile(io, dir, sub_path);
    defer file.close(io);
    try file.writePositionalAll(io, std.mem.asBytes(&file_struct), 0);
}

pub fn read(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !model_request_source.ModelRequestSource {
    var file = try rt.file_io.openFile(io, dir, sub_path);
    defer file.close(io);
    var file_struct: TemplateFile = undefined;
    const n = try file.readPositionalAll(io, std.mem.asBytes(&file_struct), 0);
    if (n != @sizeOf(TemplateFile)) return error.TemplateTruncated;
    var extra: [1]u8 = undefined;
    if ((try file.readPositionalAll(io, &extra, @sizeOf(TemplateFile))) != 0) return error.TemplateTrailingBytes;
    return decode(file_struct);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn fullTemplate() model_request_source.ModelRequestSource {
    var template = model_request_source.ModelRequestSource{
        .pattern_len = 3,
        .shape = .{ .prompt_bytes = 100_000, .response_bytes = 2_000, .fixtures = 2, .timeout_ms = 5_000 },
    };
    template.pattern[1] = .missing_budget;
    template.pattern[2] = .bad_embedding_dimension;
    template.tiers[0] = @backingInt(rt.model_tier.TkAgntModelTier.classifier_fast);
    template.tiers[1] = @backingInt(rt.model_tier.TkAgntModelTier.embedding);
    template.tiers[2] = @backingInt(rt.model_tier.TkAgntModelTier.max);
    return template;
}

fn writeRaw(dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    var file = try dir.createFile(std.testing.io, name, .{});
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, bytes, 0);
}

test "the dispatch template round-trips through a file" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    const t = fullTemplate();
    try write(t, std.testing.io, tmp.dir, file_name);
    try std.testing.expectEqualDeep(t, try read(std.testing.io, tmp.dir, file_name));
}

test "the dispatch template accepts the boundary values" {
    var t = fullTemplate();
    t.pattern_len = pattern_cap;
    t.shape.fixtures = 1;
    for (&t.tiers) |*tier| tier.* = rt.model_tier.TkAgntModelTier.count - 1;
    try std.testing.expectEqualDeep(t, try decode(try encode(t)));
}

test "TemplateFile has a fixed layout with no implicit padding" {
    try std.testing.expectEqual(@as(usize, 24 + 2 * pattern_cap), @sizeOf(TemplateFile));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(TemplateFile, "magic_field"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(TemplateFile, "prompt_bytes"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(TemplateFile, "pattern"));
}

test "the dispatch template is written readable and writable by its owner only" {
    if (!@hasDecl(std.Io.File.Permissions, "toMode")) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    // A stale file with wide access is narrowed, not reused as is.
    var stale = try tmp.dir.createFile(std.testing.io, file_name, .{ .permissions = std.Io.File.Permissions.fromMode(0o666) });
    try stale.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o666));
    stale.close(std.testing.io);

    try write(fullTemplate(), std.testing.io, tmp.dir, file_name);
    var file = try tmp.dir.openFile(std.testing.io, file_name, .{});
    defer file.close(std.testing.io);
    const stat = try file.stat(std.testing.io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "the dispatch template reader rejects a truncated file and trailing bytes" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    try writeRaw(tmp.dir, "short", &[_]u8{ 1, 2, 3, 4 });
    try std.testing.expectError(error.TemplateTruncated, read(std.testing.io, tmp.dir, "short"));

    const f = try encode(fullTemplate());
    try writeRaw(tmp.dir, "short_by_one", std.mem.asBytes(&f)[0 .. @sizeOf(TemplateFile) - 1]);
    try std.testing.expectError(error.TemplateTruncated, read(std.testing.io, tmp.dir, "short_by_one"));

    var bytes: [@sizeOf(TemplateFile) + 1]u8 = undefined;
    @memcpy(bytes[0..@sizeOf(TemplateFile)], std.mem.asBytes(&f));
    bytes[@sizeOf(TemplateFile)] = 0;
    try writeRaw(tmp.dir, "long", &bytes);
    try std.testing.expectError(error.TemplateTrailingBytes, read(std.testing.io, tmp.dir, "long"));
}

test "the dispatch template reader rejects a bad magic and an unsupported version" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var f = try encode(fullTemplate());
    f.magic_field = 0xdeadbeef;
    try writeRaw(tmp.dir, "bad_magic", std.mem.asBytes(&f));
    try std.testing.expectError(error.TemplateBadMagic, read(std.testing.io, tmp.dir, "bad_magic"));

    f = try encode(fullTemplate());
    f.version_field = template_version + 1;
    try writeRaw(tmp.dir, "new_version", std.mem.asBytes(&f));
    try std.testing.expectError(error.TemplateUnsupportedVersion, read(std.testing.io, tmp.dir, "new_version"));
}

test "the dispatch template reader rejects every malformed field" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    const Mutation = *const fn (*TemplateFile) void;
    const M = struct {
        fn reserved(f: *TemplateFile) void {
            f.reserved = 1;
        }
        fn patternLenZero(f: *TemplateFile) void {
            f.pattern_len = 0;
        }
        fn patternLenOverCap(f: *TemplateFile) void {
            f.pattern_len = pattern_cap + 1;
        }
        fn unknownKindInUsedSlot(f: *TemplateFile) void {
            f.pattern[0] = 200;
        }
        fn unknownKindInUnusedSlot(f: *TemplateFile) void {
            f.pattern[pattern_cap - 1] = @typeInfo(model_request_source.RequestKind).@"enum".field_names.len;
        }
        fn unknownTierInUsedSlot(f: *TemplateFile) void {
            f.tiers[0] = rt.model_tier.TkAgntModelTier.count;
        }
        fn unknownTierInUnusedSlot(f: *TemplateFile) void {
            f.tiers[pattern_cap - 1] = 0xff;
        }
        fn noFixtures(f: *TemplateFile) void {
            f.fixtures = 0;
        }
    };
    const cases = [_]struct { name: []const u8, mutate: Mutation }{
        .{ .name = "reserved", .mutate = M.reserved },
        .{ .name = "pattern_len_zero", .mutate = M.patternLenZero },
        .{ .name = "pattern_len_over_cap", .mutate = M.patternLenOverCap },
        .{ .name = "unknown_kind_used", .mutate = M.unknownKindInUsedSlot },
        .{ .name = "unknown_kind_unused", .mutate = M.unknownKindInUnusedSlot },
        .{ .name = "unknown_tier_used", .mutate = M.unknownTierInUsedSlot },
        .{ .name = "unknown_tier_unused", .mutate = M.unknownTierInUnusedSlot },
        .{ .name = "no_fixtures", .mutate = M.noFixtures },
    };
    for (cases) |c| {
        var f = try encode(fullTemplate());
        c.mutate(&f);
        try writeRaw(tmp.dir, c.name, std.mem.asBytes(&f));
        _ = read(std.testing.io, tmp.dir, c.name) catch |err| {
            std.testing.expectEqual(error.TemplateMalformed, err) catch |e| {
                std.debug.print("case {s}: {s}\n", .{ c.name, @errorName(err) });
                return e;
            };
            continue;
        };
        std.debug.print("case {s}: accepted\n", .{c.name});
        return error.TestExpectedError;
    }
}

test "the dispatch template writer refuses a template tkdisp would reject and writes nothing" {
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var no_fixtures = fullTemplate();
    no_fixtures.shape.fixtures = 0;
    try std.testing.expectError(error.TemplateMalformed, write(no_fixtures, std.testing.io, tmp.dir, "refused"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, "refused", .{}));
}
