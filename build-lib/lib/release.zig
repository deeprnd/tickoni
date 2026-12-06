//! Release identity, computed once at build configure time
//! (doc/knowledge/version-identity.md, section 1).
//!
//! `resolve` is pure: it takes what git reported, the `-Dversion`/`-Dcommit`
//! overrides and the `-Drelease` flag, and returns the identity or the reason
//! the build must stop. `fromGit` runs git for it. Every failure stops the
//! build: nothing defaults.
const std = @import("std");

pub const Kind = enum { dev, release };

/// What git reports about the source tree.
pub const Git = struct {
    /// `git describe --tags --match "v[0-9]*" --long` output, or null when the
    /// repository has no release tag.
    describe: ?[]const u8,
    /// `git rev-parse HEAD`.
    commit: []const u8,
    /// Tracked files differ from HEAD.
    dirty: bool,
};

pub const Inputs = struct {
    /// Null when the source has no git repository (a source archive).
    git: ?Git,
    version_override: ?[]const u8 = null,
    commit_override: ?[]const u8 = null,
    release: bool = false,
};

pub const Identity = struct {
    version: []const u8,
    commit: []const u8,
    dirty: bool,
    kind: Kind,
};

pub const Error = error{
    PartialOverride,
    NoGitNoOverride,
    OverrideMismatch,
    ReleaseWithoutTag,
    ReleaseNotAtTag,
    ReleaseDirty,
    InvalidVersion,
    VersionTooLong,
    InvalidCommit,
    InvalidDescribe,
    OutOfMemory,
};

/// Longest version string: it must fit, NUL-terminated, in the 64-byte
/// `AuditHeader.version`.
pub const max_version_len: usize = 63;

/// Characters of the commit a dev version names in its build metadata.
const short_commit_len: usize = 9;

// ---------------------------------------------------------------------------
// SemVer 2.0.0
// ---------------------------------------------------------------------------

pub const Semver = struct {
    major: u64,
    minor: u64,
    patch: u64,
    /// Empty when there is none.
    pre: []const u8,
    /// Empty when there is none.
    build: []const u8,
};

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-';
}

fn isNumeric(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// A numeric identifier: digits, no leading zero unless it is "0".
fn parseNumeric(s: []const u8) error{InvalidVersion}!u64 {
    if (!isNumeric(s)) return error.InvalidVersion;
    if (s.len > 1 and s[0] == '0') return error.InvalidVersion;
    return std.fmt.parseInt(u64, s, 10) catch error.InvalidVersion;
}

/// Dot-separated identifiers, each non-empty and `[0-9A-Za-z-]`. In a
/// pre-release, a numeric identifier has no leading zero.
fn checkIdentifiers(s: []const u8, pre_release: bool) error{InvalidVersion}!void {
    if (s.len == 0) return error.InvalidVersion;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |id| {
        if (id.len == 0) return error.InvalidVersion;
        for (id) |c| if (!isIdentChar(c)) return error.InvalidVersion;
        if (pre_release and isNumeric(id) and id.len > 1 and id[0] == '0') return error.InvalidVersion;
    }
}

/// Strict SemVer 2.0.0 (https://semver.org): MAJOR.MINOR.PATCH, then an
/// optional `-pre-release` and an optional `+build`.
pub fn parseSemver(s: []const u8) error{InvalidVersion}!Semver {
    const plus = std.mem.indexOfScalar(u8, s, '+');
    const before_build = if (plus) |i| s[0..i] else s;
    const build = if (plus) |i| s[i + 1 ..] else "";
    if (plus != null) try checkIdentifiers(build, false);

    const dash = std.mem.indexOfScalar(u8, before_build, '-');
    const core = if (dash) |i| before_build[0..i] else before_build;
    const pre = if (dash) |i| before_build[i + 1 ..] else "";
    if (dash != null) try checkIdentifiers(pre, true);

    var parts = std.mem.splitScalar(u8, core, '.');
    const major = try parseNumeric(parts.next() orelse return error.InvalidVersion);
    const minor = try parseNumeric(parts.next() orelse return error.InvalidVersion);
    const patch = try parseNumeric(parts.next() orelse return error.InvalidVersion);
    if (parts.next() != null) return error.InvalidVersion;
    return .{ .major = major, .minor = minor, .patch = patch, .pre = pre, .build = build };
}

/// A full commit id: 40 (SHA-1) or 64 (SHA-256) lowercase hex characters.
pub fn checkCommit(s: []const u8) error{InvalidCommit}!void {
    if (s.len != 40 and s.len != 64) return error.InvalidCommit;
    for (s) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return error.InvalidCommit;
}

// ---------------------------------------------------------------------------
// git describe
// ---------------------------------------------------------------------------

pub const Describe = struct {
    /// The tag's version, without the leading `v`.
    tag: Semver,
    tag_text: []const u8,
    /// Commits since the tag.
    distance: u64,
};

/// Parses `v<semver>-<distance>-g<hex>`, as `git describe --long` prints it.
/// The tag may itself contain dashes (a pre-release), so the last two fields
/// are taken from the right.
pub fn parseDescribe(s: []const u8) error{ InvalidDescribe, InvalidVersion }!Describe {
    const g = std.mem.lastIndexOfScalar(u8, s, '-') orelse return error.InvalidDescribe;
    const hash = s[g + 1 ..];
    if (hash.len < 2 or hash[0] != 'g') return error.InvalidDescribe;
    for (hash[1..]) |c| if (!std.ascii.isHex(c)) return error.InvalidDescribe;
    const rest = s[0..g];
    const d = std.mem.lastIndexOfScalar(u8, rest, '-') orelse return error.InvalidDescribe;
    const distance = std.fmt.parseInt(u64, rest[d + 1 ..], 10) catch return error.InvalidDescribe;
    const tag = rest[0..d];
    if (tag.len < 2 or tag[0] != 'v') return error.InvalidDescribe;
    const sv = try parseSemver(tag[1..]);
    // A release tag names a release, not a build: no build metadata.
    if (sv.build.len != 0) return error.InvalidVersion;
    return .{ .tag = sv, .tag_text = tag[1..], .distance = distance };
}

/// The version of a dev build (version-identity.md, section 1).
pub fn devVersion(arena: std.mem.Allocator, describe: ?Describe, commit: []const u8, dirty: bool) error{OutOfMemory}![]const u8 {
    const short = commit[0..@min(commit.len, short_commit_len)];
    const dirty_tag = if (dirty) ".dirty" else "";
    const d = describe orelse return std.fmt.allocPrint(arena, "0.0.0-dev+g{s}{s}", .{ short, dirty_tag });
    if (d.distance == 0 and !dirty) return arena.dupe(u8, d.tag_text);
    if (d.tag.pre.len != 0)
        return std.fmt.allocPrint(arena, "{s}.dev.{d}+g{s}{s}", .{ d.tag_text, d.distance, short, dirty_tag });
    return std.fmt.allocPrint(arena, "{d}.{d}.{d}-dev.{d}+g{s}{s}", .{
        d.tag.major, d.tag.minor, d.tag.patch + 1, d.distance, short, dirty_tag,
    });
}

fn checkVersion(v: []const u8) Error!void {
    if (v.len > max_version_len) return error.VersionTooLong;
    _ = try parseSemver(v);
}

/// The build's release identity, or why the build must stop.
pub fn resolve(arena: std.mem.Allocator, in: Inputs) Error!Identity {
    const kind: Kind = if (in.release) .release else .dev;
    if ((in.version_override == null) != (in.commit_override == null)) return error.PartialOverride;

    const git = in.git orelse {
        const v = in.version_override orelse return error.NoGitNoOverride;
        const c = in.commit_override.?;
        try checkVersion(v);
        try checkCommit(c);
        return .{ .version = v, .commit = c, .dirty = false, .kind = kind };
    };

    try checkCommit(git.commit);
    const describe: ?Describe = if (git.describe) |s| try parseDescribe(s) else null;
    if (in.release) {
        const d = describe orelse return error.ReleaseWithoutTag;
        if (d.distance != 0) return error.ReleaseNotAtTag;
        if (git.dirty) return error.ReleaseDirty;
    }
    const version = try devVersion(arena, describe, git.commit, git.dirty);
    try checkVersion(version);
    if (in.version_override) |v| if (!std.mem.eql(u8, v, version)) return error.OverrideMismatch;
    if (in.commit_override) |c| if (!std.mem.eql(u8, c, git.commit)) return error.OverrideMismatch;
    return .{ .version = version, .commit = git.commit, .dirty = git.dirty, .kind = kind };
}

/// A build id that two builds of one commit for one target share: no
/// timestamp, no host name.
pub fn buildId(arena: std.mem.Allocator, triple: []const u8, optimize: []const u8, commit: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}-{s}-{s}", .{ triple, optimize, commit[0..@min(commit.len, 12)] });
}

// ---------------------------------------------------------------------------
// Running git (configure time)
// ---------------------------------------------------------------------------

fn trimmed(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// What git reports for the build root, or null when the source has no git
/// repository. A repository git cannot read is a build failure: the identity
/// cannot be verified.
///
/// It poisons zig's configure cache. That cache keys only on the build
/// scripts and arguments, so git state (HEAD, tags, a dirty tree) is invisible
/// to it: without this, a build after a commit reuses the identity of its last
/// configure. Each argument set (`-Dtest=true` or not) then carries a different
/// stale commit, and a test binary refuses the supervisor it spawns
/// (`ReleaseMismatch`).
pub fn fromGit(b: *std.Build) ?Git {
    b.graph.poisonCache();
    const root = b.root.toString(b.allocator) catch @panic("OOM");
    const dot_git = b.root.joinString(b.allocator, ".git") catch @panic("OOM");
    var threaded = std.Io.Threaded.init_single_threaded;
    std.Io.Dir.cwd().access(threaded.io(), dot_git, .{}) catch return null;

    var code: u8 = 0;
    const commit = b.runAllowFail(&.{ "git", "-C", root, "rev-parse", "HEAD" }, &code, .ignore) catch
        std.process.fatal("release identity: {s} exists but `git rev-parse HEAD` failed", .{dot_git});
    const status = b.runAllowFail(&.{ "git", "-C", root, "status", "--porcelain", "--untracked-files=no" }, &code, .ignore) catch
        std.process.fatal("release identity: `git status` failed in {s}", .{root});
    const describe: ?[]const u8 = if (b.runAllowFail(&.{
        "git", "-C", root, "describe", "--tags", "--match", "v[0-9]*", "--long", "--abbrev=12",
    }, &code, .ignore)) |out| trimmed(out) else |_| null;
    return .{ .describe = describe, .commit = trimmed(commit), .dirty = trimmed(status).len != 0 };
}

// ---------------------------------------------------------------------------
// Tests (unit lane: test-build-release)
// ---------------------------------------------------------------------------

const t = std.testing;
const sha1 = "09775eaf6a1b2c3d4e5f60718293a4b5c6d7e8f9";

test "parseSemver accepts SemVer 2.0.0 and refuses everything else" {
    const ok = [_][]const u8{ "0.0.0", "1.2.3", "10.20.30", "1.0.0-rc.1", "1.0.0-alpha-1.0.x", "1.0.0+build.007", "0.1.4-dev.2801+g09775eaf6.dirty" };
    for (ok) |v| _ = try parseSemver(v);
    const bad = [_][]const u8{ "", "1", "1.2", "1.2.3.4", "01.2.3", "1.02.3", "1.2.03", "1.2.3-", "1.2.3+", "1.2.3-01", "1.2.3-a..b", "1.2.3-a_b", "v1.2.3", "1.2.x", "99999999999999999999.0.0", " 1.2.3" };
    for (bad) |v| try t.expectError(error.InvalidVersion, parseSemver(v));
}

test "checkCommit accepts a full lowercase SHA-1 or SHA-256 only" {
    try checkCommit(sha1);
    try checkCommit(sha1 ++ "0123456789abcdef01234567");
    try t.expectError(error.InvalidCommit, checkCommit(sha1[0..12]));
    try t.expectError(error.InvalidCommit, checkCommit("09775EAF6A1B2C3D4E5F60718293A4B5C6D7E8F9"));
    try t.expectError(error.InvalidCommit, checkCommit("unknown"));
}

test "parseDescribe reads tag, distance and hash from the right" {
    const d = try parseDescribe("v0.1.3-2801-g09775eaf6a1b");
    try t.expectEqualStrings("0.1.3", d.tag_text);
    try t.expectEqual(@as(u64, 2801), d.distance);
    const rc = try parseDescribe("v1.0.0-rc.1-0-g09775eaf6a1b");
    try t.expectEqualStrings("rc.1", rc.tag.pre);
    try t.expectError(error.InvalidDescribe, parseDescribe("v0.1.3"));
    try t.expectError(error.InvalidDescribe, parseDescribe("0.1.3-1-gabc"));
    try t.expectError(error.InvalidDescribe, parseDescribe("v0.1.3-x-gabc"));
    try t.expectError(error.InvalidVersion, parseDescribe("v0.1-1-gabc"));
    try t.expectError(error.InvalidVersion, parseDescribe("v0.1.3+meta-1-gabc"));
}

test "devVersion: tag when clean at the tag, next patch dev pre-release otherwise" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const at_tag = try parseDescribe("v0.1.3-0-g09775eaf6a1b");
    const after = try parseDescribe("v0.1.3-2801-g09775eaf6a1b");
    const rc = try parseDescribe("v1.0.0-rc.1-5-g09775eaf6a1b");
    try t.expectEqualStrings("0.1.3", try devVersion(a, at_tag, sha1, false));
    try t.expectEqualStrings("0.1.4-dev.0+g09775eaf6.dirty", try devVersion(a, at_tag, sha1, true));
    try t.expectEqualStrings("0.1.4-dev.2801+g09775eaf6", try devVersion(a, after, sha1, false));
    try t.expectEqualStrings("1.0.0-rc.1.dev.5+g09775eaf6", try devVersion(a, rc, sha1, false));
    try t.expectEqualStrings("0.0.0-dev+g09775eaf6", try devVersion(a, null, sha1, false));
    // Every derived version is itself valid SemVer.
    for ([_][]const u8{
        try devVersion(a, after, sha1, true),
        try devVersion(a, rc, sha1, true),
        try devVersion(a, null, sha1, true),
    }) |v| _ = try parseSemver(v);
}

test "resolve: a dev build from git" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const id = try resolve(arena_state.allocator(), .{ .git = .{ .describe = "v0.1.3-2801-g09775eaf6a1b", .commit = sha1, .dirty = true } });
    try t.expectEqualStrings("0.1.4-dev.2801+g09775eaf6.dirty", id.version);
    try t.expectEqualStrings(sha1, id.commit);
    try t.expectEqual(Kind.dev, id.kind);
    try t.expect(id.dirty);
}

test "resolve: a release build needs a clean tree exactly at a tag" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const id = try resolve(a, .{ .release = true, .git = .{ .describe = "v0.1.3-0-g09775eaf6a1b", .commit = sha1, .dirty = false } });
    try t.expectEqualStrings("0.1.3", id.version);
    try t.expectEqual(Kind.release, id.kind);
    try t.expectError(error.ReleaseNotAtTag, resolve(a, .{ .release = true, .git = .{ .describe = "v0.1.3-1-g09775eaf6a1b", .commit = sha1, .dirty = false } }));
    try t.expectError(error.ReleaseDirty, resolve(a, .{ .release = true, .git = .{ .describe = "v0.1.3-0-g09775eaf6a1b", .commit = sha1, .dirty = true } }));
    try t.expectError(error.ReleaseWithoutTag, resolve(a, .{ .release = true, .git = .{ .describe = null, .commit = sha1, .dirty = false } }));
}

test "resolve: overrides come together, are validated, and never contradict git" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const archive = try resolve(a, .{ .git = null, .version_override = "1.2.3", .commit_override = sha1 });
    try t.expectEqualStrings("1.2.3", archive.version);
    try t.expectError(error.NoGitNoOverride, resolve(a, .{ .git = null }));
    try t.expectError(error.PartialOverride, resolve(a, .{ .git = null, .version_override = "1.2.3" }));
    try t.expectError(error.PartialOverride, resolve(a, .{ .git = null, .commit_override = sha1 }));
    try t.expectError(error.InvalidVersion, resolve(a, .{ .git = null, .version_override = "1.2", .commit_override = sha1 }));
    try t.expectError(error.InvalidCommit, resolve(a, .{ .git = null, .version_override = "1.2.3", .commit_override = "unknown" }));
    const long = "1.2.3-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try t.expectError(error.VersionTooLong, resolve(a, .{ .git = null, .version_override = long, .commit_override = sha1 }));
    const git: Git = .{ .describe = "v0.1.3-0-g09775eaf6a1b", .commit = sha1, .dirty = false };
    _ = try resolve(a, .{ .git = git, .version_override = "0.1.3", .commit_override = sha1 });
    try t.expectError(error.OverrideMismatch, resolve(a, .{ .git = git, .version_override = "0.1.4", .commit_override = sha1 }));
    try t.expectError(error.OverrideMismatch, resolve(a, .{ .git = git, .version_override = "0.1.3", .commit_override = "ffffffffffffffffffffffffffffffffffffffff" }));
    try t.expectError(error.InvalidCommit, resolve(a, .{ .git = .{ .describe = null, .commit = "unknown", .dirty = false } }));
}

test "buildId names target, mode and commit, and nothing time- or host-dependent" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    try t.expectEqualStrings(
        "x86_64-linux-gnu-ReleaseSafe-09775eaf6a1b",
        try buildId(arena_state.allocator(), "x86_64-linux-gnu", "ReleaseSafe", sha1),
    );
}
