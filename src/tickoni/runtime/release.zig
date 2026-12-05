/// This binary's release identity (doc/knowledge/version-identity.md,
/// section 1), from the runtime module's build options. The same values the
/// `version` module prints: build-lib computes them once.
///
/// The supervisor writes them into TopologySpec; a child refuses a spec whose
/// identity differs from its own, because it would be a binary from another
/// build (run_identity.zig).
const build_options = @import("build_options");

pub const version: []const u8 = build_options.RELEASE_VERSION;
pub const commit: []const u8 = build_options.RELEASE_COMMIT;
