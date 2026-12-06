//! The tkport stub: Zig-owned portfolio answers for the C fd_stem tkport tile
//! (tk_port_stem.c), through the one hook in `hooks` (tk_port_wire.h, under
//! tk_agent_hooks.h's rules: fixed-size data in and out, no allocator, no
//! I/O, pure).
//!
//! The portfolio is the compiled-in fixture accounts of schema/portfolio
//! (`portfolio.fixtures`). An account's total value is its cash plus the
//! market value of its holdings. A holding counts toward a sector when its
//! catalog entry lists that sector; an ETF carries no sector in the catalog,
//! so it counts toward none, and a ticker the catalog does not know counts
//! toward none. A query for an account the stub does not hold, or in another
//! currency than the account's, is answered `present = 0`.
//!
//! This is a stub (D7 of plans/payment-rehall-plan.md): a real portfolio
//! source replaces it without changing the tile or the wire.
const std = @import("std");
const audit_mod = @import("audit_mod");
const portfolio = @import("portfolio");
const catalog = @import("catalog");
const gics = @import("gics");

pub const Query = audit_mod.TkPortQueryMsg;
pub const Exposure = audit_mod.TkPortExposureMsg;

/// The accounts the stub serves.
pub const accounts = [_]*const portfolio.BrokerageAccount{
    &portfolio.fixtures.cash_rich,
    &portfolio.fixtures.low_cash,
    &portfolio.fixtures.technology_heavy,
    &portfolio.fixtures.diversified,
    &portfolio.fixtures.restricted_account,
};

pub const hooks: audit_mod.TkPortHooks = .{ .exposure = exposureHook };

fn exposureHook(q: [*c]const Query) callconv(.c) Exposure {
    // No query: nothing to answer for, so nothing is held.
    if (q == null) return std.mem.zeroes(Exposure);
    const query_copy = q.*;
    return exposure(&query_copy);
}

fn findAccount(account_id: u32) ?*const portfolio.BrokerageAccount {
    for (accounts) |a| if (a.account_id == account_id) return a;
    return null;
}

fn tickerSlice(t: *const [audit_mod.TK_ORDER_TICKER_SZ]u8) []const u8 {
    return t[0 .. std.mem.indexOfScalar(u8, t, 0) orelse t.len];
}

fn inSector(ticker: []const u8, sector: gics.Sector) bool {
    const entry = catalog.lookupByTicker(ticker) orelse return false;
    for (entry.sectors.values[0..entry.sectors.count]) |ref| {
        if (std.mem.eql(u8, ref.code.slice(), sector.id())) return true;
    }
    return false;
}

/// The exposure of `q`'s account in `q`'s currency.
pub fn exposure(q: *const Query) Exposure {
    var e = std.mem.zeroes(Exposure);
    const account = findAccount(q.account_id) orelse return e;
    if (account.currency.wire() != q.currency) return e;
    const sector = gics.Sector.fromWire(q.sector);
    const ticker = tickerSlice(&q.ticker);
    e.present = 1;
    e.account_value_cents = account.cash_cents;
    for (account.holdings[0..account.holding_count]) |*h| {
        e.account_value_cents += h.market_value_cents;
        if (std.mem.eql(u8, h.tickerSlice(), ticker)) e.ticker_holding_cents += h.market_value_cents;
        if (sector) |s| {
            if (s != .multi_sector and inSector(h.tickerSlice(), s)) e.sector_holding_cents += h.market_value_cents;
        }
    }
    return e;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn query(account_id: u32, ticker: []const u8, sector: gics.Sector) Query {
    var q = std.mem.zeroes(Query);
    q.account_id = account_id;
    q.currency = audit_mod.TK_CURRENCY_USD;
    q.sector = sector.wire();
    @memcpy(q.ticker[0..ticker.len], ticker);
    return q;
}

test "the synthetic order stream's account is served: USD 50,000, nothing held" {
    const e = exposure(&query(2001, "NVDA", .information_technology));
    try std.testing.expectEqual(@as(u8, 1), e.present);
    try std.testing.expectEqual(@as(i64, 5_000_000), e.account_value_cents);
    try std.testing.expectEqual(@as(i64, 0), e.ticker_holding_cents);
    try std.testing.expectEqual(@as(i64, 0), e.sector_holding_cents);
}

test "a held ticker and its sector count toward the exposure; an ETF counts toward no sector" {
    // technology_heavy: USD 10,000 cash plus NVDA 1_495_000, AMD 792_000,
    // AVGO 360_000, MSFT 1_176_000, SOXX 989_000 (ETF), AMZN 351_000,
    // BOTZ 499_200 (ETF).
    const e = exposure(&query(2003, "NVDA", .information_technology));
    try std.testing.expectEqual(@as(u8, 1), e.present);
    try std.testing.expectEqual(@as(i64, 1_000_000 + 1_495_000 + 792_000 + 360_000 + 1_176_000 + 989_000 + 351_000 + 499_200), e.account_value_cents);
    try std.testing.expectEqual(@as(i64, 1_495_000), e.ticker_holding_cents);
    // NVDA, AMD, AVGO, MSFT and AMZN (which the catalog also lists under
    // information technology); not the ETFs SOXX and BOTZ.
    try std.testing.expectEqual(@as(i64, 1_495_000 + 792_000 + 360_000 + 1_176_000 + 351_000), e.sector_holding_cents);
}

test "multi_sector has no sector exposure" {
    const e = exposure(&query(2004, "SPY", .multi_sector));
    try std.testing.expectEqual(@as(u8, 1), e.present);
    try std.testing.expectEqual(@as(i64, 456_000), e.ticker_holding_cents);
    try std.testing.expectEqual(@as(i64, 0), e.sector_holding_cents);
}

test "an account the stub does not hold, or another currency, is not present" {
    const unknown = exposure(&query(42, "NVDA", .information_technology));
    try std.testing.expectEqual(@as(u8, 0), unknown.present);
    var eur = query(2001, "NVDA", .information_technology);
    eur.currency = audit_mod.TK_CURRENCY_EUR;
    const other = exposure(&eur);
    try std.testing.expectEqual(@as(u8, 0), other.present);
    try std.testing.expectEqual(@as(i64, 0), other.account_value_cents);
}

test "every answer the stub gives is one the tile accepts" {
    for (accounts) |a| {
        for (gics.all_sectors) |s| {
            const e = exposure(&query(a.account_id, "NVDA", s));
            try std.testing.expect(audit_mod.tk_port_exposure_ok(&e) != 0);
        }
    }
}
