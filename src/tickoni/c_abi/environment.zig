/// The deployment environment (doc/knowledge/version-identity.md, section 2).
///
/// The codes live in C (c_abi/shim/tk_environment.h): the tiles read them from
/// their configuration and the capability envelope hashes them. This enum
/// takes every value from those constants; the manifest names them in text.
const std = @import("std");
const c = @import("audit_mod");

pub const Environment = enum(u8) {
    development = c.TK_ENVIRONMENT_DEVELOPMENT,
    staging = c.TK_ENVIRONMENT_STAGING,
    production = c.TK_ENVIRONMENT_PRODUCTION,

    /// The one-byte code the tiles carry.
    pub fn code(self: Environment) u8 {
        return @backingInt(self);
    }
};

test "every environment code is nonzero, so a zeroed field is never one" {
    try std.testing.expectEqual(@as(u8, 0), @as(u8, c.TK_ENVIRONMENT_NONE));
    for (std.enums.values(Environment)) |e| try std.testing.expect(e.code() != 0);
}
