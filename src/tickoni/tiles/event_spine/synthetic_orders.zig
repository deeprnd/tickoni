/// The synthetic order-intent stream test harnesses publish on a topology's
/// ingress link, and the hash tknorm computes for each order.
///
/// Nothing here runs inside a tile: the spine is the stem tiles in
/// `src/tickoni/c_abi/shim/tk_*_stem.c`. `stableEventHash` mirrors tknorm's
/// event hash (`tk_normalize_stem.c`) so tests can compute the hash an order
/// must carry through the audit chain; `c_abi/tknorm.zig`'s parity test keeps
/// the two in step.
///
/// Every order is for `account_id`, the tkport stub's `cash_rich` account
/// (USD 50,000, no holdings; tiles/portfolio/stub.zig checks it is served).
/// The stream cycles `instruments`; every fourth order (canonical offset % 4
/// == 3) is a sell. Over the largest runs the lanes drive (about 1,000
/// events) no ticker reaches 5% and no sector 20% of that account, so only
/// the over-limit offset 7 is denied.
const std = @import("std");
const test_build = @import("runtime").test_build.enabled;
const audit_consts = @import("audit_consts");
const c_abi = @import("c_abi");
const Currency = c_abi.currency.Currency;
const Sector = c_abi.gics.Sector;
const Industry = c_abi.gics.Industry;

/// The tkport stub's cash_rich account (schema/portfolio fixtures).
pub const account_id: u32 = 2001;

pub const ticker_len = 8;

pub const Side = enum(u8) {
    buy = c_abi.tkpoly.side_buy,
    sell = c_abi.tkpoly.side_sell,
};

pub const Instrument = struct {
    ticker: []const u8,
    sector: Sector,
    industry: Industry,
};

/// What the stream trades, in order.
pub const instruments = [_]Instrument{
    .{ .ticker = "NVDA", .sector = .information_technology, .industry = .semiconductors },
    .{ .ticker = "MSFT", .sector = .information_technology, .industry = .software },
    .{ .ticker = "JPM", .sector = .financials, .industry = .banks },
    .{ .ticker = "GS", .sector = .financials, .industry = .capital_markets },
    .{ .ticker = "XOM", .sector = .energy, .industry = .oil_gas_and_consumable_fuels },
    .{ .ticker = "CVX", .sector = .energy, .industry = .oil_gas_and_consumable_fuels },
    .{ .ticker = "SPY", .sector = .multi_sector, .industry = .multi_sector },
    .{ .ticker = "JNJ", .sector = .health_care, .industry = .pharmaceuticals },
};

pub const DuplicateConfig = struct {
    /// Inject a duplicate of the event at `source` at this stream `offset`.
    /// The duplicate reuses every field of the source event, so `tkdedu`
    /// drops it.
    offset: u64,
    /// The event `offset` whose order to repeat.
    source: u64,
};

/// Shape of the synthetic stream a harness generates.
pub const OrderStreamConfig = struct {
    event_count: u64 = 10_000,
    /// The stream's over-limit basis: offset 7 carries this plus one.
    /// Not tkpoly's policy: the stem tile holds none until a policy update
    /// event creates one.
    policy_limit_cents: i64 = 100_000,
    /// Optional test-only duplicate injection. When set, the event at
    /// `duplicate.offset` repeats the order at `duplicate.source`, so
    /// `tkdedu` drops it as a duplicate. Set to `null` (default) for none.
    duplicate: ?DuplicateConfig = null,
    inject_malformed: bool = false,
};

pub const RawOrderIntent = struct {
    source_offset: u64,
    idempotency_key: u64,
    account_id: u32,
    notional_cents: i64,
    currency: Currency,
    side: Side,
    sector: Sector,
    industry: Industry,
    /// NUL-padded to `ticker_len`.
    ticker: [ticker_len]u8,
    malformed: bool = false,
};

pub fn syntheticOrderIntent(config: OrderStreamConfig, offset: u64) RawOrderIntent {
    // Test-only: when `duplicate` is set, the event at `duplicate.offset`
    // repeats the order at `duplicate.source`. The `test_build` gate ensures
    // this branch is dead code in production builds.
    var canonical_offset: u64 = offset;
    if (test_build) {
        if (config.duplicate) |dup| {
            if (offset == dup.offset) canonical_offset = dup.source;
        }
    }
    const notional: i64 = if (offset == 7) config.policy_limit_cents + 1 else @as(i64, @intCast(1_000 + canonical_offset));
    const malformed_offset: u64 = if (config.event_count == 0)
        0
    else if (config.event_count <= 5)
        config.event_count - 1
    else
        5;
    const inst = instruments[canonical_offset % instruments.len];
    var ticker = std.mem.zeroes([ticker_len]u8);
    @memcpy(ticker[0..inst.ticker.len], inst.ticker);
    return .{
        .source_offset = offset,
        .idempotency_key = 10_000 + canonical_offset,
        .account_id = account_id,
        .notional_cents = notional,
        .currency = .usd,
        .side = if (canonical_offset % 4 == 3) .sell else .buy,
        .sector = inst.sector,
        .industry = inst.industry,
        .ticker = ticker,
        .malformed = config.inject_malformed and offset == malformed_offset,
    };
}

/// tknorm's FNV-1a event hash of an order intent, seeded with the audit
/// chain's initial hash: the kind byte, idempotency_key, account_id,
/// notional_cents, currency, side, sector, industry, then the ticker bytes.
pub fn stableEventHash(raw: RawOrderIntent) u64 {
    var h: u64 = audit_consts.AUDIT_INITIAL_HASH;
    hashByte(&h, c_abi.tkpoly.kind_order_intent);
    hashU64(&h, raw.idempotency_key);
    hashU32(&h, raw.account_id);
    hashU64(&h, @bitCast(raw.notional_cents));
    // One-byte wire codes, as tknorm hashes them.
    hashByte(&h, raw.currency.wire());
    hashByte(&h, @backingInt(raw.side));
    hashByte(&h, raw.sector.wire());
    hashByte(&h, raw.industry.wire());
    for (raw.ticker) |b| hashByte(&h, b);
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

fn hashByte(h: *u64, byte: u8) void {
    h.* = (h.* ^ byte) *% 0x100000001b3;
}

test "stableEventHash is deterministic and ignores source offset" {
    const cfg = OrderStreamConfig{
        .duplicate = .{ .offset = 3, .source = 1 },
    };
    // Offset 3 repeats offset 1's order, so both events have the same
    // request fields and the same stableEventHash whatever their offset.
    const a = syntheticOrderIntent(cfg, 1);
    const b = syntheticOrderIntent(cfg, 3);
    try std.testing.expectEqual(a.idempotency_key, b.idempotency_key);
    try std.testing.expectEqual(a.side, b.side);
    try std.testing.expectEqualSlices(u8, &a.ticker, &b.ticker);
    try std.testing.expectEqual(stableEventHash(a), stableEventHash(b));
}

test "every instrument's industry belongs to its sector" {
    for (instruments) |inst| try std.testing.expectEqual(inst.sector, inst.industry.sector());
}

test "every fourth order is a sell and the rest are buys" {
    const cfg = OrderStreamConfig{ .event_count = 16 };
    for (0..16) |i| {
        const o = syntheticOrderIntent(cfg, i);
        try std.testing.expectEqual(if (i % 4 == 3) Side.sell else Side.buy, o.side);
    }
}

test "over 1,000 events no ticker reaches 5% and no sector 20% of the account" {
    // cash_rich is USD 50,000: 5% is 250_000 cents, 20% is 1_000_000 cents.
    const cfg = OrderStreamConfig{ .event_count = 1_000, .policy_limit_cents = 100_000 };
    var per_ticker = std.mem.zeroes([instruments.len]i64);
    var per_sector = std.mem.zeroes([c_abi.gics.sector_count + 1]i64);
    for (0..1_000) |i| {
        const o = syntheticOrderIntent(cfg, i);
        if (o.side != .buy) continue;
        per_ticker[i % instruments.len] += o.notional_cents;
        if (o.sector != .multi_sector) per_sector[o.sector.wire()] += o.notional_cents;
    }
    for (per_ticker) |cents| try std.testing.expect(cents <= 250_000);
    for (per_sector) |cents| try std.testing.expect(cents <= 1_000_000);
}
