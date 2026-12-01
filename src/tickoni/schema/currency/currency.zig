/// The currencies Tickoni carries: one enum for the spine wire, the synthetic
/// order stream, the portfolio schema and the consumer-money cards.
///
/// The list lives in C (c_abi/shim/tk_currency.h, TK_CURRENCY_LIST): it sets
/// the one-byte wire codes the spine tiles validate and index by. This enum
/// takes every tag value from those constants, and the comptime block below
/// fails the build unless it lists exactly the codes C defines. Zig 0.18 has
/// no declaration reflection, so the tags are written out: adding a currency
/// is one X(...) entry in tk_currency.h plus its tag here. Everything sized
/// per currency (tkpoly's limits and CNC gauges, the supervisor snapshot)
/// uses `count`.
///
/// ISO 4217 text exists only at boundaries (JSON contracts, display): it is
/// derived from the tag name by `isoCode` and parsed by `fromIsoCode`.
const std = @import("std");
const c = @import("audit_mod");

pub const Currency = enum(u8) {
    usd = c.TK_CURRENCY_USD,
    eur = c.TK_CURRENCY_EUR,
    hkd = c.TK_CURRENCY_HKD,
    cad = c.TK_CURRENCY_CAD,
    gbp = c.TK_CURRENCY_GBP,

    /// The ISO 4217 alphabetic code, e.g. "USD".
    pub fn isoCode(self: Currency) *const [3]u8 {
        return &iso_codes[self.index()];
    }

    /// Dense position 0..count-1, for per-currency tables.
    pub fn index(self: Currency) usize {
        return @backingInt(self) - 1;
    }

    /// The one-byte wire code (TkEventOrderIntent.currency, TkEventPolicyUpdate.currency).
    pub fn wire(self: Currency) u8 {
        return @backingInt(self);
    }

    /// A wire code, or null when it is not a supported currency (including
    /// TK_CURRENCY_NONE).
    pub fn fromWire(code: u8) ?Currency {
        if (code == c.TK_CURRENCY_NONE or code >= c.TK_CURRENCY_CNT) return null;
        return @fromBackingInt(@intCast(code));
    }

    /// An ISO 4217 code (exact, upper case), or null when it is not supported.
    pub fn fromIsoCode(text: []const u8) ?Currency {
        if (text.len != 3) return null;
        for (all) |cur| {
            if (std.mem.eql(u8, cur.isoCode(), text)) return cur;
        }
        return null;
    }
};

/// Number of supported currencies.
pub const count: usize = c.TK_CURRENCY_CNT - 1;

/// Every supported currency, in wire-code order.
pub const all: [count]Currency = blk: {
    var out: [count]Currency = undefined;
    for (0..count) |i| out[i] = @fromBackingInt(@intCast(i + 1));
    break :blk out;
};

const iso_codes: [count][3]u8 = blk: {
    var out: [count][3]u8 = undefined;
    const info = @typeInfo(Currency).@"enum";
    for (info.field_names, info.field_values) |name, value| {
        if (name.len != 3) @compileError("currency tag must be a 3-letter ISO 4217 code: " ++ name);
        for (name, 0..) |ch, i| out[value - 1][i] = std.ascii.toUpper(ch);
    }
    break :blk out;
};

comptime {
    const info = @typeInfo(Currency).@"enum";
    if (info.field_names.len != count)
        @compileError("currency.zig must list every TK_CURRENCY_LIST entry in tk_currency.h");
    // Codes are dense from 1 (TK_CURRENCY_NONE is 0), so index() is a
    // bijection onto 0..count-1.
    var seen: [count]bool = @splat(false);
    for (info.field_names, info.field_values) |name, value| {
        if (value < 1 or value > count) @compileError("currency code out of range: " ++ name);
        if (seen[value - 1]) @compileError("duplicate currency code: " ++ name);
        seen[value - 1] = true;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "currency: the supported set is USD, EUR, HKD, CAD, GBP" {
    try std.testing.expectEqual(@as(usize, 5), count);
    const want = [_][]const u8{ "USD", "EUR", "HKD", "CAD", "GBP" };
    for (want, all) |iso, cur| try std.testing.expectEqualStrings(iso, cur.isoCode());
}

test "currency: wire codes match tk_currency.h" {
    try std.testing.expectEqual(@as(u8, c.TK_CURRENCY_USD), Currency.usd.wire());
    try std.testing.expectEqual(@as(u8, c.TK_CURRENCY_EUR), Currency.eur.wire());
    try std.testing.expectEqual(@as(u8, c.TK_CURRENCY_HKD), Currency.hkd.wire());
    try std.testing.expectEqual(@as(u8, c.TK_CURRENCY_CAD), Currency.cad.wire());
    try std.testing.expectEqual(@as(u8, c.TK_CURRENCY_GBP), Currency.gbp.wire());
}

test "currency: every code round-trips through wire, index and ISO text" {
    for (all, 0..) |cur, i| {
        try std.testing.expectEqual(i, cur.index());
        try std.testing.expectEqual(cur, Currency.fromWire(cur.wire()).?);
        try std.testing.expectEqual(cur, Currency.fromIsoCode(cur.isoCode()).?);
        try std.testing.expect(c.tk_currency_valid(cur.wire()) != 0);
    }
}

test "currency: an unsupported wire code is rejected, as C rejects it" {
    for ([_]u8{ c.TK_CURRENCY_NONE, c.TK_CURRENCY_CNT, c.TK_CURRENCY_CNT + 1, 0xff }) |code| {
        try std.testing.expectEqual(@as(?Currency, null), Currency.fromWire(code));
        try std.testing.expectEqual(@as(c_int, 0), c.tk_currency_valid(code));
    }
}

test "currency: an unsupported or malformed ISO code is rejected" {
    for ([_][]const u8{ "JPY", "CNY", "usd", "US", "USDX", "", "\x00\x00\x00" }) |text| {
        try std.testing.expectEqual(@as(?Currency, null), Currency.fromIsoCode(text));
    }
}
