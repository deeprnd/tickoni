/// The identity of a run: which release runs it, in which environment, under
/// which deployment manifest (doc/knowledge/version-identity.md, section 3).
///
/// The supervisor builds it once from its own release identity and the loaded
/// manifest, writes it into TopologySpec, and every child rebuilds its tiles'
/// configuration from it. tkaudt copies the three identity fields into every
/// audit record's header (`version`, `release_digest`, `manifest_id`), all
/// covered by the record hash.
///
/// Fixed-size fields, as the audit header stores them, so the value is
/// serialized as-is in TopologySpec and copied as-is into the tile
/// configuration. `environment` is the raw code: a value read back from a file
/// is checked before it is trusted as an enum.
const std = @import("std");
const c_abi = @import("c_abi");
const manifest_mod = @import("manifest.zig");

pub const Environment = c_abi.environment.Environment;

/// Width of each identity field: the audit header's.
pub const field_len: usize = 64;
pub const Field = [field_len]u8;

pub const RunIdentity = struct {
    /// `Environment` code (tk_environment.h); never 0 in a valid identity.
    environment: u8,
    /// SemVer release version, NUL-padded; at most 63 bytes.
    release_version: Field,
    /// Full source commit, lowercase hex, NUL-padded (40) or full (64).
    release_commit: Field,
    /// The manifest's SHA-256, lowercase hex.
    manifest_id: Field,

    /// The identity of a run of release (`version`, `commit`) under `m`.
    pub fn init(version: []const u8, commit: []const u8, m: manifest_mod.Manifest) error{ReleaseIdentityTooLong}!RunIdentity {
        if (version.len >= field_len or commit.len > field_len) return error.ReleaseIdentityTooLong;
        var id: RunIdentity = .{
            .environment = m.environment.code(),
            .release_version = @splat(0),
            .release_commit = @splat(0),
            .manifest_id = m.id,
        };
        @memcpy(id.release_version[0..version.len], version);
        @memcpy(id.release_commit[0..commit.len], commit);
        return id;
    }

    pub fn versionSlice(self: *const RunIdentity) []const u8 {
        return std.mem.sliceTo(&self.release_version, 0);
    }

    pub fn commitSlice(self: *const RunIdentity) []const u8 {
        return std.mem.sliceTo(&self.release_commit, 0);
    }

    /// The environment, or null when the code is not one (a corrupt spec).
    pub fn environmentOf(self: *const RunIdentity) ?Environment {
        return std.enums.fromInt(Environment, self.environment);
    }

    /// A child process runs only the release the supervisor runs: a spec from
    /// another build means a mixed deployment, and its audit records would
    /// name a release that did not produce them.
    pub fn checkRelease(self: *const RunIdentity, version: []const u8, commit: []const u8) error{ReleaseMismatch}!void {
        if (!std.mem.eql(u8, self.versionSlice(), version) or !std.mem.eql(u8, self.commitSlice(), commit))
            return error.ReleaseMismatch;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const t = std.testing;
const commit_hex = "09775eaf6a1b2c3d4e5f60718293a4b5c6d7e8f9";

test "init carries the release, the environment and the manifest id" {
    const id = try RunIdentity.init("0.1.4-dev.2801+g09775eaf6", commit_hex, manifest_mod.testing);
    try t.expectEqualStrings("0.1.4-dev.2801+g09775eaf6", id.versionSlice());
    try t.expectEqualStrings(commit_hex, id.commitSlice());
    try t.expectEqual(Environment.development, id.environmentOf().?);
    try t.expectEqualSlices(u8, &manifest_mod.testing.id, &id.manifest_id);
}

test "a 64-hex commit fills its field exactly" {
    const c64 = commit_hex ++ "0123456789abcdef01234567";
    const id = try RunIdentity.init("1.0.0", c64, manifest_mod.testing);
    try t.expectEqualStrings(c64, id.commitSlice());
}

test "init refuses an identity that does not fit the audit header" {
    try t.expectError(error.ReleaseIdentityTooLong, RunIdentity.init("1.2.3-" ++ ("a" ++ ("b" ++ "c")) ++ "-" ++ "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcd", commit_hex, manifest_mod.testing));
}

test "checkRelease refuses a spec from another build" {
    const id = try RunIdentity.init("0.1.3", commit_hex, manifest_mod.testing);
    try id.checkRelease("0.1.3", commit_hex);
    try t.expectError(error.ReleaseMismatch, id.checkRelease("0.1.4", commit_hex));
    try t.expectError(error.ReleaseMismatch, id.checkRelease("0.1.3", "f" ++ commit_hex[1..]));
}

test "a zero environment code is no environment" {
    var id = try RunIdentity.init("0.1.3", commit_hex, manifest_mod.testing);
    id.environment = 0;
    try t.expect(id.environmentOf() == null);
    id.environment = 99;
    try t.expect(id.environmentOf() == null);
}
