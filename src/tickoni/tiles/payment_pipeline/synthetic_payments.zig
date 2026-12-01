/// The synthetic payment stream test harnesses publish on a topology's ingress
/// link, and the hash tknorm computes for each payment.
///
/// Nothing here runs inside a tile: the spine is the stem tiles in
/// `src/tickoni/c_abi/shim/tk_*_stem.c`. `stableEventHash` mirrors tknorm's
/// event hash (`tk_normalize_stem.c`) so tests can compute the hash a payment
/// must carry through the audit chain; `c_abi/tknorm.zig`'s parity test keeps
/// the two in step.
const std = @import("std");
const test_build = @import("runtime").test_build.enabled;
const audit_consts = @import("audit_consts");
const Currency = @import("c_abi").currency.Currency;

pub const DuplicateConfig = struct {
    /// Inject a duplicate of the event at `source` at this stream `offset`.
    /// The duplicate reuses the source event's `idempotency_key` and
    /// `account_id` so `tkdedu` drops it.
    offset: u64,
    /// The event `offset` whose key/account to reuse for the duplicate.
    source: u64,
};

/// Shape of the synthetic stream a harness generates.
pub const PaymentPipelineConfig = struct {
    event_count: u64 = 10_000,
    /// The synthetic stream's over-limit basis: offset 7 carries this plus one.
    /// Not tkpoly's policy: the stem tile holds none until a policy update
    /// event creates one.
    policy_limit_cents: i64 = 100_000,
    /// Optional test-only duplicate injection. When set, the event at
    /// `duplicate.offset` reuses the idempotency_key and account_id of the
    /// event at `duplicate.source`, so `tkdedu` drops it as a duplicate.
    /// Set to `null` (default) for no duplicate injection.
    duplicate: ?DuplicateConfig = null,
    inject_malformed: bool = false,
};

pub const RawPayment = struct {
    source_offset: u64,
    idempotency_key: u64,
    account_id: u32,
    amount_cents: i64,
    currency: Currency,
    malformed: bool = false,
};

pub fn syntheticPayment(config: PaymentPipelineConfig, offset: u64) RawPayment {
    // Test-only: when `duplicate` is set, events at `duplicate.offset` reuse
    // the idempotency_key and account_id of `duplicate.source`. The
    // `test_build` gate ensures this branch is dead code in production builds.
    var canonical_offset: u64 = offset;
    if (test_build) {
        if (config.duplicate) |dup| {
            if (offset == dup.offset) canonical_offset = dup.source;
        }
    }
    const amount: i64 = if (offset == 7) config.policy_limit_cents + 1 else @as(i64, @intCast(1_000 + canonical_offset));
    const malformed_offset: u64 = if (config.event_count == 0)
        0
    else if (config.event_count <= 5)
        config.event_count - 1
    else
        5;
    return .{
        .source_offset = offset,
        .idempotency_key = 10_000 + canonical_offset,
        .account_id = @intCast(42 + canonical_offset % 17),
        .amount_cents = amount,
        .currency = .usd,
        .malformed = config.inject_malformed and offset == malformed_offset,
    };
}

/// tknorm's FNV-1a event hash of a payment, seeded with the audit chain's
/// initial hash.
pub fn stableEventHash(raw: RawPayment) u64 {
    var h: u64 = audit_consts.AUDIT_INITIAL_HASH;
    hashU64(&h, raw.idempotency_key);
    hashU32(&h, raw.account_id);
    hashI64(&h, raw.amount_cents);
    // The one-byte wire code, as tknorm hashes it.
    hashByte(&h, raw.currency.wire());
    return h;
}

fn hashU64(h: *u64, value: u64) void {
    var x = value;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        hashByte(h, @intCast(x & 0xff));
        x >>= 8;
    }
}

fn hashU32(h: *u64, value: u32) void {
    var x = value;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        hashByte(h, @intCast(x & 0xff));
        x >>= 8;
    }
}

fn hashI64(h: *u64, value: i64) void {
    hashU64(h, @bitCast(value));
}

fn hashByte(h: *u64, byte: u8) void {
    h.* = (h.* ^ byte) *% 0x100000001b3;
}

test "stableEventHash is deterministic and ignores source offset" {
    const cfg = PaymentPipelineConfig{
        .duplicate = .{ .offset = 3, .source = 1 },
    };
    // When duplicate is configured, offset 3 reuses source 1's key/account,
    // so both events have identical idempotency_key and account_id, producing
    // the same stableEventHash regardless of their source_offset.
    const a = syntheticPayment(cfg, 1);
    const b = syntheticPayment(cfg, 3);
    try std.testing.expectEqual(a.idempotency_key, b.idempotency_key);
    try std.testing.expectEqual(stableEventHash(a), stableEventHash(b));
}
