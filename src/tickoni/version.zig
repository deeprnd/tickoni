/// The release identity of this binary (doc/knowledge/version-identity.md).
///
/// Every value comes from build_options, which build-lib/lib/release.zig fills
/// once at configure time from git (or from validated -Dversion/-Dcommit for a
/// source archive). Nothing here defaults: a build that cannot establish its
/// identity does not exist.
///
/// Import as @import("version") in files that use the build module system.
const std = @import("std");
const build_opts = @import("build_options");

/// SemVer 2.0.0. A dev build carries a `-dev.<n>` pre-release and the commit as
/// build metadata.
pub const release_version: []const u8 = build_opts.BUILD_VERSION;
/// The full source commit id.
pub const commit: []const u8 = build_opts.BUILD_COMMIT;
/// Tracked files differed from the commit when this binary was built.
pub const dirty: bool = build_opts.BUILD_DIRTY;
/// Built with -Drelease=true: a clean tree exactly at a release tag.
pub const is_release: bool = build_opts.BUILD_RELEASE;
/// Target, optimize mode and short commit; the same for two builds of one
/// commit for one target.
pub const build_id: []const u8 = build_opts.BUILD_ID;
pub const zig_version: []const u8 = build_opts.BUILD_ZIG_VERSION;
pub const audit_schema_version: u16 = build_opts.AUDIT_SCHEMA_VERSION;

/// `release`, `dev`, or `dev (dirty)`.
pub fn buildKind(release: bool, is_dirty: bool) []const u8 {
    if (release) return "release";
    return if (is_dirty) "dev (dirty)" else "dev";
}

/// Everything `--version` prints. Host fields are detected at run time; the
/// rest is the binary's release identity.
pub const VersionInfo = struct {
    version: []const u8,
    build_kind: []const u8,
    build_id: []const u8,
    commit: []const u8,
    os: []const u8,
    arch: []const u8,
    policy_schema_version: u16,
    replay_schema_version: u16,
    zig_compiler: []const u8,
    c_compiler: []const u8,

    pub fn init() VersionInfo {
        const host = @import("host");
        return .{
            .version = release_version,
            .build_kind = buildKind(is_release, dirty),
            .build_id = build_id,
            .commit = commit,
            .os = host.detectOsString(),
            .arch = host.detectArchString(),
            .policy_schema_version = audit_schema_version,
            .replay_schema_version = audit_schema_version,
            .zig_compiler = zig_version,
            .c_compiler = host.detectCompilerVersion(),
        };
    }
};

/// `--version` output: a `Tickoni <version>` header, then `Key: Value` lines.
pub fn formatVersionInfo(info: VersionInfo, writer: anytype) !void {
    try writer.print("Tickoni {s}\n", .{info.version});
    try writer.print("Build: {s}\n", .{info.build_kind});
    try writer.print("Build ID: {s}\n", .{info.build_id});
    try writer.print("Commit: {s}\n", .{info.commit});
    try writer.print("OS: {s} {s}\n", .{ info.os, info.arch });
    try writer.print("Policy Schema: {d}\n", .{info.policy_schema_version});
    try writer.print("Replay Schema: {d}\n", .{info.replay_schema_version});
    try writer.print("Zig Compiler: {s}\n", .{info.zig_compiler});
    try writer.print("C Compiler: {s}\n", .{info.c_compiler});
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "the compiled identity is a valid SemVer version and a full commit" {
    try std.testing.expect(release_version.len > 0 and release_version.len <= 63);
    try std.testing.expect(std.ascii.isDigit(release_version[0]));
    try std.testing.expect(commit.len == 40 or commit.len == 64);
    for (commit) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
    try std.testing.expect(std.mem.endsWith(u8, build_id, commit[0..12]));
    // A dev build that is not exactly a tag names its commit in the version.
    if (!is_release and std.mem.indexOfScalar(u8, release_version, '+') != null)
        try std.testing.expect(std.mem.indexOf(u8, release_version, commit[0..9]) != null);
}

test "the printed schema version is the C header's AUDIT_SCHEMA_VERSION" {
    // audit_schema.audit_schema_version is AUDIT_SCHEMA_VERSION from
    // audit_schema.h, through translate-c.
    const audit_schema = @import("audit_schema");
    try std.testing.expectEqual(audit_schema.audit_schema_version, audit_schema_version);
}

test "buildKind names release, dev and a dirty dev build" {
    try std.testing.expectEqualStrings("release", buildKind(true, false));
    try std.testing.expectEqualStrings("dev", buildKind(false, false));
    try std.testing.expectEqualStrings("dev (dirty)", buildKind(false, true));
}

test "formatVersionInfo prints every field, the full commit, and no tier or manifest" {
    const info = VersionInfo{
        .version = "0.1.4-dev.2801+g09775eaf6",
        .build_kind = "dev",
        .build_id = "x86_64-linux-gnu-Debug-09775eaf6a1b",
        .commit = "09775eaf6a1b2c3d4e5f60718293a4b5c6d7e8f9",
        .os = "Linux",
        .arch = "x86_64",
        .policy_schema_version = 3,
        .replay_schema_version = 3,
        .zig_compiler = "zig 0.18.0",
        .c_compiler = "clang 15.0",
    };
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try formatVersionInfo(info, &w);
    const output = w.buffered();

    try std.testing.expect(std.mem.startsWith(u8, output, "Tickoni 0.1.4-dev.2801+g09775eaf6\n"));
    for ([_][]const u8{
        "Build: dev\n",
        "Build ID: x86_64-linux-gnu-Debug-09775eaf6a1b\n",
        "Commit: 09775eaf6a1b2c3d4e5f60718293a4b5c6d7e8f9\n",
        "OS: Linux x86_64\n",
        "Policy Schema: 3\n",
        "Replay Schema: 3\n",
        "Zig Compiler: zig 0.18.0\n",
        "C Compiler: clang 15.0\n",
    }) |line| try std.testing.expect(std.mem.indexOf(u8, output, line) != null);
    // No capability tier (platform parity), and no manifest: the manifest is
    // a runtime input of start-process, not a property of the binary.
    try std.testing.expect(std.mem.indexOf(u8, output, "Tier") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Manifest") == null);
    try std.testing.expect(std.mem.endsWith(u8, output, "\n"));
}
