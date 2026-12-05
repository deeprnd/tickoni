/// The deployment manifest (doc/knowledge/version-identity.md, section 2).
///
/// Configuration as code: a small JSON file, reviewed and versioned like code,
/// declares the environment and the release a deployment approves. The
/// supervisor loads it once, before any workspace or tile exists, and refuses
/// to start on any doubt. Its id, the SHA-256 of its exact bytes, goes into
/// every audit record (`AuditHeader.manifest_id`), so each record names the
/// approved configuration it ran under. Child processes never read the file:
/// what they need travels in TopologySpec.
const std = @import("std");
const c_abi = @import("c_abi");

pub const Environment = c_abi.environment.Environment;

/// Largest manifest accepted. A manifest is three keys; anything near this
/// size is not one.
pub const max_bytes: usize = 16 * 1024;

/// The only `manifest_schema` this build reads.
pub const schema_version: u32 = 1;

/// Lowercase hex SHA-256: exactly `AuditHeader.manifest_id`'s 64 bytes.
pub const Id = [64]u8;

pub const Manifest = struct {
    environment: Environment,
    /// SHA-256 of the file's exact bytes, lowercase hex.
    id: Id,
    /// The release commit the manifest approves; `release_len == 0` when it
    /// pins none (allowed for development only).
    release_buf: [64]u8 = @splat(0),
    release_len: u8 = 0,

    pub fn release(self: *const Manifest) []const u8 {
        return self.release_buf[0..self.release_len];
    }
};

pub const Error = error{
    ManifestTooLarge,
    ManifestNotJson,
    ManifestUnknownKey,
    ManifestDuplicateKey,
    ManifestMissingKey,
    ManifestWrongType,
    ManifestUnsupportedSchema,
    ManifestUnknownEnvironment,
    ManifestInvalidRelease,
    ManifestReleasePinRequired,
    ManifestReleaseMismatch,
    OutOfMemory,
};

/// The file's shape. The values are read as raw JSON and their token types
/// checked here: std.json would otherwise accept a quoted number ("1") for an
/// integer and an integer for an enum.
const Raw = struct {
    manifest_schema: std.json.Value,
    environment: std.json.Value,
    release: ?std.json.Value = null,
};

fn environmentFromText(s: []const u8) ?Environment {
    inline for (.{ .development, .staging, .production }) |tag| {
        if (std.mem.eql(u8, s, @tagName(tag))) return tag;
    }
    return null;
}

fn isCommit(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |ch| if (!(std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f'))) return false;
    return true;
}

/// SHA-256 of `bytes`, as lowercase hex.
pub fn digest(bytes: []const u8) Id {
    var sum: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

/// Parses and checks a manifest's bytes against the binary's own commit
/// (`build_commit`). Every refusal names its reason.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, build_commit: []const u8) Error!Manifest {
    if (bytes.len > max_bytes) return error.ManifestTooLarge;
    const parsed = std.json.parseFromSlice(Raw, gpa, bytes, .{
        .duplicate_field_behavior = .@"error",
        .ignore_unknown_fields = false,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnknownField => error.ManifestUnknownKey,
        error.DuplicateField => error.ManifestDuplicateKey,
        error.MissingField => error.ManifestMissingKey,
        error.SyntaxError, error.UnexpectedEndOfInput => error.ManifestNotJson,
        else => error.ManifestWrongType,
    };
    defer parsed.deinit();
    const raw = parsed.value;

    const schema = switch (raw.manifest_schema) {
        .integer => |i| i,
        else => return error.ManifestWrongType,
    };
    if (schema != schema_version) return error.ManifestUnsupportedSchema;
    const environment_text = switch (raw.environment) {
        .string => |e| e,
        else => return error.ManifestWrongType,
    };
    const environment = environmentFromText(environment_text) orelse return error.ManifestUnknownEnvironment;
    const release: ?[]const u8 = if (raw.release) |r| switch (r) {
        .string => |text| text,
        else => return error.ManifestWrongType,
    } else null;

    var m: Manifest = .{ .environment = environment, .id = digest(bytes) };
    if (release) |r| {
        if (!isCommit(r)) return error.ManifestInvalidRelease;
        if (!std.mem.eql(u8, r, build_commit)) return error.ManifestReleaseMismatch;
        @memcpy(m.release_buf[0..r.len], r);
        m.release_len = @intCast(r.len);
    } else if (environment != .development) {
        return error.ManifestReleasePinRequired;
    }
    return m;
}

/// Reads at most `max_bytes` from `path` and parses it.
pub fn load(io: std.Io, gpa: std.mem.Allocator, path: []const u8, build_commit: []const u8) !Manifest {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes + 1)) catch |err| return switch (err) {
        error.StreamTooLong => error.ManifestTooLarge,
        else => err,
    };
    defer gpa.free(bytes);
    return parse(gpa, bytes, build_commit);
}

/// The manifest tests run under: a development manifest with no release pin,
/// so it is valid for every build. `testing` is its parsed value; a unit test
/// keeps the two equal. Production code never uses either.
pub const testing_json = "{\"manifest_schema\":1,\"environment\":\"development\"}";
pub const testing: Manifest = .{
    .environment = .development,
    .id = "db3321833c0d938d79c449ed418cf45338e714d3135f8af221e8edd12946fa31".*,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const t = std.testing;
const commit = "09775eaf6a1b2c3d4e5f60718293a4b5c6d7e8f9";

test "a staging manifest pinned to this build is accepted, and its id is the SHA-256 of its bytes" {
    const bytes = "{\"manifest_schema\":1,\"environment\":\"staging\",\"release\":\"" ++ commit ++ "\"}";
    const m = try parse(t.allocator, bytes, commit);
    try t.expectEqual(Environment.staging, m.environment);
    try t.expectEqualStrings(commit, m.release());
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    try t.expectEqualSlices(u8, &std.fmt.bytesToHex(sum, .lower), &m.id);
}

test "the id is a known SHA-256 vector" {
    try t.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &digest(""));
}

test "the test manifest constant is the parse of its JSON" {
    const m = try parse(t.allocator, testing_json, commit);
    try t.expectEqual(testing.environment, m.environment);
    try t.expectEqualSlices(u8, &m.id, &testing.id);
    try t.expectEqual(@as(u8, 0), m.release_len);
}

test "every malformed manifest is refused with its own reason" {
    const cases = [_]struct { bytes: []const u8, err: Error }{
        .{ .bytes = "not json", .err = error.ManifestNotJson },
        .{ .bytes = "{\"manifest_schema\":1,", .err = error.ManifestNotJson },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":\"development\",\"extra\":1}", .err = error.ManifestUnknownKey },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":\"development\",\"environment\":\"staging\"}", .err = error.ManifestDuplicateKey },
        .{ .bytes = "{\"environment\":\"development\"}", .err = error.ManifestMissingKey },
        .{ .bytes = "{\"manifest_schema\":1}", .err = error.ManifestMissingKey },
        .{ .bytes = "{\"manifest_schema\":\"1\",\"environment\":\"development\"}", .err = error.ManifestWrongType },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":1}", .err = error.ManifestWrongType },
        .{ .bytes = "{\"manifest_schema\":1.0,\"environment\":\"development\"}", .err = error.ManifestWrongType },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":\"development\",\"release\":42}", .err = error.ManifestWrongType },
        .{ .bytes = "{\"manifest_schema\":2,\"environment\":\"development\"}", .err = error.ManifestUnsupportedSchema },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":\"prod\"}", .err = error.ManifestUnknownEnvironment },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":\"Development\"}", .err = error.ManifestUnknownEnvironment },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":\"development\",\"release\":\"abc\"}", .err = error.ManifestInvalidRelease },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":\"staging\"}", .err = error.ManifestReleasePinRequired },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":\"production\"}", .err = error.ManifestReleasePinRequired },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":\"production\",\"release\":\"ffffffffffffffffffffffffffffffffffffffff\"}", .err = error.ManifestReleaseMismatch },
        .{ .bytes = "{\"manifest_schema\":1,\"environment\":\"development\",\"release\":\"ffffffffffffffffffffffffffffffffffffffff\"}", .err = error.ManifestReleaseMismatch },
    };
    for (cases) |case| {
        t.expectError(case.err, parse(t.allocator, case.bytes, commit)) catch |e| {
            std.debug.print("manifest case: {s}\n", .{case.bytes});
            return e;
        };
    }
}

test "a manifest over the size bound is refused before parsing" {
    const big = try t.allocator.alloc(u8, max_bytes + 1);
    defer t.allocator.free(big);
    @memset(big, ' ');
    try t.expectError(error.ManifestTooLarge, parse(t.allocator, big, commit));
}

test "load reads a file, and refuses one over the size bound" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "ok.json", .data = testing_json });
    const big = try t.allocator.alloc(u8, max_bytes + 1);
    defer t.allocator.free(big);
    @memset(big, ' ');
    try tmp.dir.writeFile(t.io, .{ .sub_path = "big.json", .data = big });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(t.io, &path_buf);
    const ok_path = try std.fmt.allocPrint(t.allocator, "{s}/ok.json", .{path_buf[0..dir_len]});
    defer t.allocator.free(ok_path);
    const big_path = try std.fmt.allocPrint(t.allocator, "{s}/big.json", .{path_buf[0..dir_len]});
    defer t.allocator.free(big_path);

    const m = try load(t.io, t.allocator, ok_path, commit);
    try t.expectEqualSlices(u8, &testing.id, &m.id);
    try t.expectError(error.ManifestTooLarge, load(t.io, t.allocator, big_path, commit));
}
