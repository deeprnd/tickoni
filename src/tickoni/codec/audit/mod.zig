const std = @import("std");
const schema = @import("audit_schema");
const binary = @import("binary.zig");
const hash = @import("hash.zig");
const jsonl_mod = @import("jsonl.zig");

pub const max_binary_len: usize = 256;

pub const ParsedBinary = struct {
    event: schema.AuditEvent,
    consumed_len: usize,
};

pub fn buildEvent(header_without_hash: schema.Header, payload: schema.AuditEvent.Payload) schema.AuditEvent {
    var event = schema.AuditEvent{ .header = header_without_hash, .payload = payload };
    const computed_hash = computeRecordHash(event);
    event.header.record_hash = computed_hash;
    return event;
}

pub fn computeRecordHash(event: schema.AuditEvent) u64 {
    return hash.computeRecordHash(event);
}

pub fn auditEventsEql(a: schema.AuditEvent, b: schema.AuditEvent) bool {
    return hash.auditEventsEql(a, b);
}

pub fn checkSchemaVersion(version: u16) error{UnknownSchemaVersion}!void {
    if (version > schema.audit_schema_version) return error.UnknownSchemaVersion;
}

pub fn parseRecordType(tag: u8) error{UnknownRecordType}!schema.RecordType {
    const e = @typeInfo(schema.RecordType).@"enum";
    inline for (e.field_names, e.field_values) |name, value| {
        if (value == tag) return @field(schema.RecordType, name);
    }
    return error.UnknownRecordType;
}

pub fn peekBinaryLen(input: []const u8) error{UnexpectedEof}!usize {
    return binary.peekBinaryLen(input);
}

pub fn formatBinary(buf: []u8, event: schema.AuditEvent) ![]u8 {
    return binary.formatBinary(buf, event);
}

pub fn parseBinary(input: []const u8) !ParsedBinary {
    return binary.parseBinary(input);
}

pub fn formatJsonLine(event: schema.AuditEvent, writer: anytype) !void {
    return jsonl_mod.formatJsonLine(event, writer);
}

pub const jsonl = jsonl_mod;

test {
    _ = @import("jsonl.zig");
}

test "an agent tier change record hashes both tiers, compares by them, and JSONL names it" {
    var header = std.mem.zeroes(schema.Header);
    header.schema_version = schema.audit_schema_version;
    header.source_offset = 3;
    header.case_id = 0xca5e;
    const event = buildEvent(header, .{ .agent_tier_change = .{ .previous_tier = 6, .tier = 7 } });
    try std.testing.expect(event.header.record_hash != 0);
    try std.testing.expect(auditEventsEql(event, event));

    const other = buildEvent(header, .{ .agent_tier_change = .{ .previous_tier = 6, .tier = 8 } });
    try std.testing.expect(other.header.record_hash != event.header.record_hash);
    const other_previous = buildEvent(header, .{ .agent_tier_change = .{ .previous_tier = 5, .tier = 7 } });
    try std.testing.expect(other_previous.header.record_hash != event.header.record_hash);
    try std.testing.expect(!auditEventsEql(event, other));

    var line: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&line);
    try formatJsonLine(event, &w);
    const json = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, json, "\"record_type\":\"agent_tier_change\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"payload\":{\"previous_tier\":6,\"tier\":7}") != null);
}
