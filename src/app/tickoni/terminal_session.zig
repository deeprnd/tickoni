//! Fixed single-session handoff for tkterm. The file is decoded as explicit
//! little-endian bytes and installed before the C tile starts.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");

pub const TerminalSession = struct {
    actor_id: u64,
    role: c_abi.attribution.ActorRole,
    workflow: c_abi.attribution.Workflow,
};

pub const file_name = "tkterm.session";
const magic = [_]u8{ 'T', 'K', 'T', 'S' };
const version: u16 = 1;
const record_size = 18;

pub fn validate(session: TerminalSession) !void {
    if (session.actor_id == 0) return error.InvalidTerminalSession;
}

pub fn path(buf: []u8, run_dir: []const u8) std.fmt.BufPrintError![]const u8 {
    if (run_dir.len > 0) return std.fmt.bufPrint(buf, "{s}/" ++ file_name, .{run_dir});
    return std.fmt.bufPrint(buf, file_name, .{});
}

pub fn encode(session: TerminalSession) [record_size]u8 {
    var bytes: [record_size]u8 = @splat(0);
    @memcpy(bytes[0..4], &magic);
    std.mem.writeInt(u16, bytes[4..6], version, .little);
    std.mem.writeInt(u64, bytes[6..14], session.actor_id, .little);
    bytes[14] = session.role.code();
    bytes[15] = session.workflow.code();
    return bytes;
}

pub fn decode(bytes: [record_size]u8) !TerminalSession {
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.SessionBadMagic;
    if (std.mem.readInt(u16, bytes[4..6], .little) != version) return error.SessionBadVersion;
    if (bytes[16] != 0 or bytes[17] != 0) return error.SessionMalformed;
    var role: ?c_abi.attribution.ActorRole = null;
    for (std.enums.values(c_abi.attribution.ActorRole)) |candidate| {
        if (candidate.code() == bytes[14]) role = candidate;
    }
    var workflow: ?c_abi.attribution.Workflow = null;
    for (std.enums.values(c_abi.attribution.Workflow)) |candidate| {
        if (candidate.code() == bytes[15]) workflow = candidate;
    }
    if (role == null or workflow == null) return error.SessionMalformed;
    const session = TerminalSession{ .actor_id = std.mem.readInt(u64, bytes[6..14], .little), .role = role.?, .workflow = workflow.? };
    try validate(session);
    return session;
}

pub fn write(io: std.Io, dir: std.Io.Dir, run_dir: []const u8, session: TerminalSession) !void {
    try validate(session);
    var path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
    var file = try rt.file_io.createOwnerOnlyFile(io, dir, try path(&path_buf, run_dir));
    defer file.close(io);
    const bytes = encode(session);
    try file.writePositionalAll(io, &bytes, 0);
}

pub fn install(io: std.Io, dir: std.Io.Dir, file_path: []const u8) !TerminalSession {
    var file = try rt.file_io.openFile(io, dir, file_path);
    defer file.close(io);
    var bytes: [record_size]u8 = undefined;
    if ((try file.readPositionalAll(io, &bytes, 0)) != record_size) return error.SessionTruncated;
    var extra: [1]u8 = undefined;
    if ((try file.readPositionalAll(io, &extra, record_size)) != 0) return error.SessionTrailingBytes;
    const session = try decode(bytes);
    try c_abi.tkterm.setSession(&.{ .actor_id = session.actor_id, .actor_role = session.role.code(), .workflow = session.workflow.code() });
    return session;
}

test "terminal session round trip and malformed records" {
    const session = TerminalSession{ .actor_id = 42, .role = .trading_ops_reviewer, .workflow = .trading_control };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.FileNotFound, install(std.testing.io, tmp.dir, file_name));
    try write(std.testing.io, tmp.dir, "", session);
    try std.testing.expectEqualDeep(session, try install(std.testing.io, tmp.dir, file_name));
    const good = encode(session);
    var bad = good;
    bad[0] = 0;
    try std.testing.expectError(error.SessionBadMagic, decode(bad));
    bad = good;
    bad[4] = 2;
    try std.testing.expectError(error.SessionBadVersion, decode(bad));
    bad = good;
    bad[16] = 1;
    try std.testing.expectError(error.SessionMalformed, decode(bad));
    bad = good;
    bad[14] = 0xff;
    try std.testing.expectError(error.SessionMalformed, decode(bad));
    bad = good;
    bad[15] = 0xff;
    try std.testing.expectError(error.SessionMalformed, decode(bad));
    bad = good;
    @memset(bad[6..14], 0);
    try std.testing.expectError(error.InvalidTerminalSession, decode(bad));
    var file = try tmp.dir.createFile(std.testing.io, file_name, .{});
    try file.writePositionalAll(std.testing.io, good[0..3], 0);
    file.close(std.testing.io);
    try std.testing.expectError(error.SessionTruncated, install(std.testing.io, tmp.dir, file_name));
    file = try tmp.dir.createFile(std.testing.io, file_name, .{});
    try file.writePositionalAll(std.testing.io, &good, 0);
    try file.writePositionalAll(std.testing.io, "x", record_size);
    file.close(std.testing.io);
    try std.testing.expectError(error.SessionTrailingBytes, install(std.testing.io, tmp.dir, file_name));
}
