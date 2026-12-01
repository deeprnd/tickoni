/// V1.3.S1 Portfolio and Cash Impact Model
///
/// Defines before/after impact fields for cash, buying power, asset class
/// exposure, sector exposure, ticker concentration, thesis exposure, and
/// estimated trade cost.
///
/// Two computation paths:
///   computePreTradeImpact — before paper execution
///   computeRealizedTradeImpact — after paper fills execute
///
/// generateExplanations — populates display-ready explanation strings for
/// material changes into the PortfolioImpact.explanations array (T4).
const std = @import("std");
const basket_mod = @import("basket");
const portfolio = @import("portfolio");

const cat = basket_mod.catalog;

pub const impact_schema_version: u16 = 2;

// ---------------------------------------------------------------------------
// Capacity constants
// ---------------------------------------------------------------------------

/// One entry per AssetClass enum value (6 values currently).
pub const max_asset_class_exposure_entries: usize = 8;
/// One entry per InstrumentType enum value (7 values currently).
pub const max_instrument_type_exposure_entries: usize = 8;
/// One entry per distinct GICS sector code seen across holdings + basket.
pub const max_sector_exposure_entries: usize = 16;
/// Bounded by max_holdings + max_basket_instruments.
pub const max_ticker_concentration_entries: usize = 32;
/// Maximum display-ready explanations per impact result.
pub const max_explanations: usize = 16;
pub const max_explanation_len: usize = 128;
pub const max_sector_code_len: usize = 32;

/// A sector exposure change >= 500 bp (5 percentage points) is material.
pub const material_exposure_change_bp: u32 = 500;

// ---------------------------------------------------------------------------
// Types (T1)
// ---------------------------------------------------------------------------

/// Asset class exposure before and after an action.
pub const AssetClassExposure = struct {
    asset_class: cat.AssetClass,
    /// Fraction of invested portfolio in basis points (10000 = 100%).
    before_bp: u32,
    after_bp: u32,
};

/// Instrument type exposure before and after an action.
pub const InstrumentTypeExposure = struct {
    instrument_type: cat.InstrumentType,
    before_bp: u32,
    after_bp: u32,
};

/// GICS sector exposure before and after an action.
pub const SectorExposure = struct {
    code: [max_sector_code_len]u8,
    code_len: u8,
    before_bp: u32,
    after_bp: u32,

    pub fn codeSlice(self: *const SectorExposure) []const u8 {
        return self.code[0..self.code_len];
    }
};

/// Per-ticker concentration before and after an action.
/// Tracks only tickers that appear in the proposed action.
pub const TickerConcentration = struct {
    ticker: [cat.max_ticker_len]u8,
    ticker_len: u8,
    before_bp: u32,
    after_bp: u32,

    pub fn tickerSlice(self: *const TickerConcentration) []const u8 {
        return self.ticker[0..self.ticker_len];
    }
};

/// Display-ready explanation string for one material change (T4).
pub const ImpactExplanation = struct {
    text: [max_explanation_len]u8,
    text_len: u8,

    pub fn textSlice(self: *const ImpactExplanation) []const u8 {
        return self.text[0..self.text_len];
    }
};

/// Full portfolio and cash impact before and after one or more proposed actions (T1).
pub const PortfolioImpact = struct {
    // Cash and buying power (raw account balance, not invested portfolio).
    cash_before_cents: i64,
    cash_after_cents: i64,
    buying_power_before_cents: i64,
    buying_power_after_cents: i64,
    estimated_trade_cost_cents: i64,

    // Asset class exposures (fraction of invested portfolio).
    asset_class_exposures: [max_asset_class_exposure_entries]AssetClassExposure,
    asset_class_exposure_count: u8,

    // Instrument type exposures (fraction of invested portfolio).
    instrument_type_exposures: [max_instrument_type_exposure_entries]InstrumentTypeExposure,
    instrument_type_exposure_count: u8,

    // Sector exposures (fraction of invested portfolio, by GICS sector code).
    sector_exposures: [max_sector_exposure_entries]SectorExposure,
    sector_exposure_count: u8,

    // Per-ticker concentrations for tickers in the proposed action.
    ticker_concentrations: [max_ticker_concentration_entries]TickerConcentration,
    ticker_concentration_count: u8,

    // Thesis exposure: basket as fraction of invested portfolio before/after.
    thesis_before_bp: u32,
    thesis_after_bp: u32,

    // Number of distinct positions the thesis basket contributes.
    thesis_position_count: u8,

    // Display-ready explanations for material changes.
    explanations: [max_explanations]ImpactExplanation,
    explanation_count: u8,

    // Cash buffer breach: true when cash_after < cash_buffer_threshold_cents.
    cash_buffer_threshold_cents: i64,
    cash_buffer_breached_after: bool,
};

// ---------------------------------------------------------------------------
// Computation (T2, T3)
// ---------------------------------------------------------------------------

/// Compute portfolio and cash impact before paper execution (T2).
pub fn computePreTradeImpact(
    account: *const portfolio.BrokerageAccount,
    proposed_basket: *const basket_mod.Basket,
    cash_buffer_threshold_cents: i64,
) PortfolioImpact {
    var impact = std.mem.zeroes(PortfolioImpact);
    impact.cash_buffer_threshold_cents = cash_buffer_threshold_cents;

    // Cash and buying power.
    impact.cash_before_cents = account.cash_cents;
    impact.buying_power_before_cents = account.buying_power_cents;
    impact.estimated_trade_cost_cents = proposed_basket.total_allocated_cents;

    const cash_after = account.cash_cents - proposed_basket.total_allocated_cents;
    impact.cash_after_cents = cash_after;
    impact.buying_power_after_cents = account.buying_power_cents - proposed_basket.total_allocated_cents;

    // Invested portfolio totals: holdings only (not raw cash).
    const total_before = holdingsTotalCents(account);
    const total_after = total_before + proposed_basket.total_allocated_cents;

    // Asset class exposures.
    fillAssetClassExposures(&impact, account, total_before, proposed_basket, total_after, null);

    // Instrument type exposures.
    fillInstrumentTypeExposures(&impact, account, total_before, proposed_basket, total_after, null);

    // Sector exposures.
    fillSectorExposures(&impact, account, total_before, proposed_basket, total_after, null);

    // Ticker concentrations for basket instruments.
    fillTickerConcentrations(&impact, account, total_before, proposed_basket, total_after, null);

    // Thesis exposure: basket fraction of total invested portfolio.
    impact.thesis_before_bp = toBp(proposed_basket.total_allocated_cents, total_before);
    impact.thesis_after_bp = toBp(proposed_basket.total_allocated_cents, total_after);
    impact.thesis_position_count = proposed_basket.instrument_count;

    // Cash buffer.
    impact.cash_buffer_breached_after = cash_buffer_threshold_cents > 0 and
        cash_after < cash_buffer_threshold_cents;

    return impact;
}

/// Compute realized paper-trade impact after paper fills execute (T3).
/// Uses filled_notional_cents (actual fills) rather than basket target
/// so partial fills produce accurate cash and exposure changes.
pub fn computeRealizedTradeImpact(
    account_before: *const portfolio.BrokerageAccount,
    proposed_basket: *const basket_mod.Basket,
    filled_notional_cents: i64,
    cash_buffer_threshold_cents: i64,
) PortfolioImpact {
    var impact = std.mem.zeroes(PortfolioImpact);
    impact.cash_buffer_threshold_cents = cash_buffer_threshold_cents;

    // Cash reflects actual fills.
    impact.cash_before_cents = account_before.cash_cents;
    impact.buying_power_before_cents = account_before.buying_power_cents;
    impact.estimated_trade_cost_cents = filled_notional_cents;

    const cash_after = account_before.cash_cents - filled_notional_cents;
    impact.cash_after_cents = cash_after;
    impact.buying_power_after_cents = account_before.buying_power_cents - filled_notional_cents;

    const total_before = holdingsTotalCents(account_before);
    const total_after = total_before + filled_notional_cents;

    // Use basket instruments as the realized additions (proportionally scaled
    // if filled_notional differs from basket.total_allocated_cents).
    fillAssetClassExposures(&impact, account_before, total_before, proposed_basket, total_after, filled_notional_cents);
    fillInstrumentTypeExposures(&impact, account_before, total_before, proposed_basket, total_after, filled_notional_cents);
    fillSectorExposures(&impact, account_before, total_before, proposed_basket, total_after, filled_notional_cents);
    fillTickerConcentrations(&impact, account_before, total_before, proposed_basket, total_after, filled_notional_cents);

    impact.thesis_before_bp = toBp(filled_notional_cents, total_before);
    impact.thesis_after_bp = toBp(filled_notional_cents, total_after);
    impact.thesis_position_count = proposed_basket.instrument_count;

    impact.cash_buffer_breached_after = cash_buffer_threshold_cents > 0 and
        cash_after < cash_buffer_threshold_cents;

    return impact;
}

/// Populate display-ready explanation strings for material changes (T4).
/// Writes into impact.explanations[].  Callers invoke this after computing
/// the impact to obtain the narrative layer.
///
/// Produces explanations for:
///   - sector exposure changes >= material_exposure_change_bp
///   - instrument type exposure changes >= material_exposure_change_bp
///   - cash change after a trade
///   - ticker concentration vs policy_max_single_name_bp
///   - thesis position count
///   - cash buffer breach
pub fn generateExplanations(
    impact: *PortfolioImpact,
    policy_max_single_name_bp: u32,
) void {
    impact.explanation_count = 0;
    var buf: [max_explanation_len]u8 = undefined;

    // Sector exposure changes.
    for (impact.sector_exposures[0..impact.sector_exposure_count]) |*se| {
        const change = absDiff(se.after_bp, se.before_bp);
        if (change < material_exposure_change_bp) continue;
        const dir: []const u8 = if (se.after_bp > se.before_bp) "increases" else "decreases";
        const text = std.fmt.bufPrint(
            &buf,
            "{s} exposure {s} from {d}.{d:0>2}% to {d}.{d:0>2}%.",
            .{
                se.codeSlice(),
                dir,
                se.before_bp / 100,
                se.before_bp % 100,
                se.after_bp / 100,
                se.after_bp % 100,
            },
        ) catch continue;
        addExplanation(impact, text);
    }

    // Instrument type exposure changes.
    for (impact.instrument_type_exposures[0..impact.instrument_type_exposure_count]) |*ite| {
        const change = absDiff(ite.after_bp, ite.before_bp);
        if (change < material_exposure_change_bp) continue;
        const dir: []const u8 = if (ite.after_bp > ite.before_bp) "increases" else "decreases";
        const text = std.fmt.bufPrint(
            &buf,
            "{s} exposure {s} from {d}.{d:0>2}% to {d}.{d:0>2}%.",
            .{
                ite.instrument_type.label(),
                dir,
                ite.before_bp / 100,
                ite.before_bp % 100,
                ite.after_bp / 100,
                ite.after_bp % 100,
            },
        ) catch continue;
        addExplanation(impact, text);
    }

    // Max single-name concentration vs policy cap.
    if (policy_max_single_name_bp > 0 and impact.ticker_concentration_count > 0) {
        var max_after_bp: u32 = 0;
        for (impact.ticker_concentrations[0..impact.ticker_concentration_count]) |*tc| {
            if (tc.after_bp > max_after_bp) max_after_bp = tc.after_bp;
        }
        if (max_after_bp <= policy_max_single_name_bp) {
            const text = std.fmt.bufPrint(
                &buf,
                "Single-name concentration remains below {d}.{d:0>2}%.",
                .{ policy_max_single_name_bp / 100, policy_max_single_name_bp % 100 },
            ) catch "Single-name concentration within policy.";
            addExplanation(impact, text);
        } else {
            const text = std.fmt.bufPrint(
                &buf,
                "Single-name concentration {d}.{d:0>2}% exceeds policy cap {d}.{d:0>2}%.",
                .{
                    max_after_bp / 100,
                    max_after_bp % 100,
                    policy_max_single_name_bp / 100,
                    policy_max_single_name_bp % 100,
                },
            ) catch "Single-name concentration exceeds policy cap.";
            addExplanation(impact, text);
        }
    }

    // Cash change.
    if (impact.cash_before_cents != impact.cash_after_cents) {
        const before_d = @divTrunc(impact.cash_before_cents, 100);
        const before_c: u64 = @intCast(@abs(@rem(impact.cash_before_cents, 100)));
        const after_d = @divTrunc(impact.cash_after_cents, 100);
        const after_c: u64 = @intCast(@abs(@rem(impact.cash_after_cents, 100)));
        const text = std.fmt.bufPrint(
            &buf,
            "Cash drops from USD {d}.{d:0>2} to USD {d}.{d:0>2}.",
            .{ before_d, before_c, after_d, after_c },
        ) catch "Cash decreases after action.";
        addExplanation(impact, text);
    }

    // Thesis position count.
    if (impact.thesis_position_count > 0) {
        const text = std.fmt.bufPrint(
            &buf,
            "Thesis is represented by {d} position(s) in the basket.",
            .{impact.thesis_position_count},
        ) catch "Thesis positions in basket.";
        addExplanation(impact, text);
    }

    // Cash buffer breach.
    if (impact.cash_buffer_breached_after) {
        addExplanation(impact, "Post-action cash falls below the required cash buffer.");
    }
}

// ---------------------------------------------------------------------------
// JSON export
// ---------------------------------------------------------------------------

pub fn allocPortfolioImpactJson(
    allocator: std.mem.Allocator,
    result: *const PortfolioImpact,
) ![]u8 {
    const AssetClassView = struct { asset_class: []const u8, before_bp: u32, after_bp: u32 };
    const InstrumentTypeView = struct { instrument_type: []const u8, before_bp: u32, after_bp: u32 };
    const SectorView = struct { code: []const u8, before_bp: u32, after_bp: u32 };
    const TickerView = struct { ticker: []const u8, before_bp: u32, after_bp: u32 };
    var asset_class_views: [max_asset_class_exposure_entries]AssetClassView = undefined;
    for (result.asset_class_exposures[0..result.asset_class_exposure_count], 0..) |*e, i| {
        asset_class_views[i] = .{ .asset_class = e.asset_class.label(), .before_bp = e.before_bp, .after_bp = e.after_bp };
    }

    var instrument_type_views: [max_instrument_type_exposure_entries]InstrumentTypeView = undefined;
    for (result.instrument_type_exposures[0..result.instrument_type_exposure_count], 0..) |*e, i| {
        instrument_type_views[i] = .{ .instrument_type = e.instrument_type.label(), .before_bp = e.before_bp, .after_bp = e.after_bp };
    }

    var sector_views: [max_sector_exposure_entries]SectorView = undefined;
    for (result.sector_exposures[0..result.sector_exposure_count], 0..) |*e, i| {
        sector_views[i] = .{ .code = e.codeSlice(), .before_bp = e.before_bp, .after_bp = e.after_bp };
    }

    var ticker_views: [max_ticker_concentration_entries]TickerView = undefined;
    for (result.ticker_concentrations[0..result.ticker_concentration_count], 0..) |*e, i| {
        ticker_views[i] = .{ .ticker = e.tickerSlice(), .before_bp = e.before_bp, .after_bp = e.after_bp };
    }

    var explanation_views: [max_explanations][]const u8 = undefined;
    for (result.explanations[0..result.explanation_count], 0..) |*e, i| {
        explanation_views[i] = e.textSlice();
    }

    return std.json.Stringify.valueAlloc(allocator, .{
        .schema_version = impact_schema_version,
        .cash_before_cents = result.cash_before_cents,
        .cash_after_cents = result.cash_after_cents,
        .buying_power_before_cents = result.buying_power_before_cents,
        .buying_power_after_cents = result.buying_power_after_cents,
        .estimated_trade_cost_cents = result.estimated_trade_cost_cents,
        .asset_class_exposures = asset_class_views[0..result.asset_class_exposure_count],
        .instrument_type_exposures = instrument_type_views[0..result.instrument_type_exposure_count],
        .sector_exposures = sector_views[0..result.sector_exposure_count],
        .ticker_concentrations = ticker_views[0..result.ticker_concentration_count],
        .thesis_before_bp = result.thesis_before_bp,
        .thesis_after_bp = result.thesis_after_bp,
        .thesis_position_count = result.thesis_position_count,
        .explanations = explanation_views[0..result.explanation_count],
        .cash_buffer_threshold_cents = result.cash_buffer_threshold_cents,
        .cash_buffer_breached_after = result.cash_buffer_breached_after,
    }, .{});
}

// ---------------------------------------------------------------------------
// Private helpers
// ---------------------------------------------------------------------------

fn holdingsTotalCents(account: *const portfolio.BrokerageAccount) i64 {
    var total: i64 = 0;
    for (account.holdings[0..account.holding_count]) |*h| {
        total += @max(@as(i64, 0), h.market_value_cents);
    }
    return total;
}

/// Safe basis-point conversion: (value * 10000) / total; returns 0 when total <= 0.
fn toBp(value: i64, total: i64) u32 {
    if (total <= 0 or value <= 0) return 0;
    const numerator = value *% @as(i64, 10_000);
    return @intCast(@min(@as(i64, 10_000), @divTrunc(numerator, total)));
}

fn absDiff(a: u32, b: u32) u32 {
    return if (a >= b) a - b else b - a;
}

fn addExplanation(impact: *PortfolioImpact, text: []const u8) void {
    if (impact.explanation_count >= max_explanations) return;
    const e = &impact.explanations[impact.explanation_count];
    e.* = std.mem.zeroes(ImpactExplanation);
    const len = @min(text.len, max_explanation_len);
    @memcpy(e.text[0..len], text[0..len]);
    e.text_len = @intCast(len);
    impact.explanation_count += 1;
}

fn scaledBasketInstrumentAllocationCents(
    proposed_basket: *const basket_mod.Basket,
    instrument_index: usize,
    effective_total_cents: i64,
) i64 {
    const effective_total = @max(@as(i64, 0), effective_total_cents);
    const basket_total = @max(@as(i64, 0), proposed_basket.total_allocated_cents);
    if (effective_total == 0 or basket_total == 0 or instrument_index >= proposed_basket.instrument_count) return 0;

    var assigned_so_far: i64 = 0;
    for (proposed_basket.instruments[0..proposed_basket.instrument_count], 0..) |*instr, idx| {
        const scaled_alloc = if (idx + 1 == proposed_basket.instrument_count)
            effective_total - assigned_so_far
        else blk: {
            const raw_alloc = @max(@as(i64, 0), instr.allocation_cents);
            const numerator: i128 = @as(i128, raw_alloc) * @as(i128, effective_total);
            break :blk @as(i64, @intCast(@divTrunc(numerator, @as(i128, basket_total))));
        };
        const clamped_alloc = @max(@as(i64, 0), scaled_alloc);
        if (idx == instrument_index) return clamped_alloc;
        assigned_so_far += clamped_alloc;
    }
    return 0;
}

fn effectiveBasketInstrumentAllocationCents(
    proposed_basket: *const basket_mod.Basket,
    instrument_index: usize,
    effective_total_cents: ?i64,
) i64 {
    if (effective_total_cents) |effective_total| {
        return scaledBasketInstrumentAllocationCents(proposed_basket, instrument_index, effective_total);
    }
    return @max(@as(i64, 0), proposed_basket.instruments[instrument_index].allocation_cents);
}

fn assetClassValueInHoldings(
    account: *const portfolio.BrokerageAccount,
    asset_class: cat.AssetClass,
) i64 {
    var total: i64 = 0;
    for (account.holdings[0..account.holding_count]) |*h| {
        const entry = cat.lookupByTicker(h.tickerSlice()) orelse continue;
        if (entry.asset_class == asset_class) {
            total += @max(@as(i64, 0), h.market_value_cents);
        }
    }
    return total;
}

fn assetClassValueInBasket(
    proposed_basket: *const basket_mod.Basket,
    asset_class: cat.AssetClass,
    effective_total_cents: ?i64,
) i64 {
    var total: i64 = 0;
    for (proposed_basket.instruments[0..proposed_basket.instrument_count], 0..) |*instr, idx| {
        if (instr.asset_class == asset_class) {
            total += effectiveBasketInstrumentAllocationCents(proposed_basket, idx, effective_total_cents);
        }
    }
    return total;
}

fn instrumentTypeValueInHoldings(
    account: *const portfolio.BrokerageAccount,
    instrument_type: cat.InstrumentType,
) i64 {
    var total: i64 = 0;
    for (account.holdings[0..account.holding_count]) |*h| {
        const entry = cat.lookupByTicker(h.tickerSlice()) orelse continue;
        if (entry.instrument_type == instrument_type) {
            total += @max(@as(i64, 0), h.market_value_cents);
        }
    }
    return total;
}

fn instrumentTypeValueInBasket(
    proposed_basket: *const basket_mod.Basket,
    instrument_type: cat.InstrumentType,
    effective_total_cents: ?i64,
) i64 {
    var total: i64 = 0;
    for (proposed_basket.instruments[0..proposed_basket.instrument_count], 0..) |*instr, idx| {
        if (instr.instrument_type == instrument_type) {
            total += effectiveBasketInstrumentAllocationCents(proposed_basket, idx, effective_total_cents);
        }
    }
    return total;
}

fn fillAssetClassExposures(
    impact: *PortfolioImpact,
    account: *const portfolio.BrokerageAccount,
    total_before: i64,
    proposed_basket: *const basket_mod.Basket,
    total_after: i64,
    effective_total_cents: ?i64,
) void {
    const classes = [_]cat.AssetClass{ .equity, .fixed_income, .commodity, .fx, .crypto, .cash };
    for (classes) |ac| {
        const before_val = assetClassValueInHoldings(account, ac);
        const basket_val = assetClassValueInBasket(proposed_basket, ac, effective_total_cents);
        const after_val = before_val + basket_val;
        // Skip if neither before nor after has any exposure.
        if (before_val == 0 and after_val == 0) continue;
        if (impact.asset_class_exposure_count >= max_asset_class_exposure_entries) break;
        impact.asset_class_exposures[impact.asset_class_exposure_count] = .{
            .asset_class = ac,
            .before_bp = toBp(before_val, total_before),
            .after_bp = toBp(after_val, total_after),
        };
        impact.asset_class_exposure_count += 1;
    }
}

fn fillInstrumentTypeExposures(
    impact: *PortfolioImpact,
    account: *const portfolio.BrokerageAccount,
    total_before: i64,
    proposed_basket: *const basket_mod.Basket,
    total_after: i64,
    effective_total_cents: ?i64,
) void {
    const types = [_]cat.InstrumentType{ .stock, .etf, .bond, .option, .future, .fund, .token };
    for (types) |it| {
        const before_val = instrumentTypeValueInHoldings(account, it);
        const basket_val = instrumentTypeValueInBasket(proposed_basket, it, effective_total_cents);
        const after_val = before_val + basket_val;
        if (before_val == 0 and after_val == 0) continue;
        if (impact.instrument_type_exposure_count >= max_instrument_type_exposure_entries) break;
        impact.instrument_type_exposures[impact.instrument_type_exposure_count] = .{
            .instrument_type = it,
            .before_bp = toBp(before_val, total_before),
            .after_bp = toBp(after_val, total_after),
        };
        impact.instrument_type_exposure_count += 1;
    }
}

fn findOrAddSector(impact: *PortfolioImpact, code: []const u8) ?*SectorExposure {
    for (impact.sector_exposures[0..impact.sector_exposure_count]) |*se| {
        if (std.mem.eql(u8, se.codeSlice(), code)) return se;
    }
    if (impact.sector_exposure_count >= max_sector_exposure_entries) return null;
    const se = &impact.sector_exposures[impact.sector_exposure_count];
    se.* = std.mem.zeroes(SectorExposure);
    const len = @min(code.len, max_sector_code_len);
    @memcpy(se.code[0..len], code[0..len]);
    se.code_len = @intCast(len);
    impact.sector_exposure_count += 1;
    return se;
}

fn fillSectorExposures(
    impact: *PortfolioImpact,
    account: *const portfolio.BrokerageAccount,
    total_before: i64,
    proposed_basket: *const basket_mod.Basket,
    total_after: i64,
    effective_total_cents: ?i64,
) void {
    // Collect per-sector values from existing holdings.
    for (account.holdings[0..account.holding_count]) |*h| {
        const entry = cat.lookupByTicker(h.tickerSlice()) orelse continue;
        const mv = @max(@as(i64, 0), h.market_value_cents);
        if (mv == 0) continue;
        for (entry.sectors.values[0..entry.sectors.count]) |*ref| {
            const code = ref.code.slice();
            const se = findOrAddSector(impact, code) orelse break;
            se.before_bp = @intCast(@min(10_000, @as(i64, se.before_bp) + toBp(mv, total_before)));
        }
    }

    // Collect per-sector values from basket instruments.
    for (proposed_basket.instruments[0..proposed_basket.instrument_count], 0..) |*instr, idx| {
        const entry = cat.lookupByTicker(instr.tickerSlice()) orelse continue;
        const alloc = effectiveBasketInstrumentAllocationCents(proposed_basket, idx, effective_total_cents);
        if (alloc == 0) continue;
        for (entry.sectors.values[0..entry.sectors.count]) |*ref| {
            const code = ref.code.slice();
            const se = findOrAddSector(impact, code) orelse break;
            se.after_bp = @intCast(@min(10_000, @as(i64, se.after_bp) + toBp(alloc, total_after)));
        }
    }

    // Finalize: after_bp = before contributions + basket contributions.
    // Holdings' "before" contribution to "after" is their proportionally scaled value.
    for (impact.sector_exposures[0..impact.sector_exposure_count]) |*se| {
        // Holdings contribute to after at scaled-down weight since total_after > total_before.
        var holding_after_cents: i64 = 0;
        for (account.holdings[0..account.holding_count]) |*h| {
            const entry = cat.lookupByTicker(h.tickerSlice()) orelse continue;
            const mv = @max(@as(i64, 0), h.market_value_cents);
            for (entry.sectors.values[0..entry.sectors.count]) |*ref| {
                if (std.mem.eql(u8, ref.code.slice(), se.codeSlice())) {
                    holding_after_cents += mv;
                    break;
                }
            }
        }
        var basket_after_cents: i64 = 0;
        for (proposed_basket.instruments[0..proposed_basket.instrument_count], 0..) |*instr, idx| {
            const entry = cat.lookupByTicker(instr.tickerSlice()) orelse continue;
            const alloc = effectiveBasketInstrumentAllocationCents(proposed_basket, idx, effective_total_cents);
            for (entry.sectors.values[0..entry.sectors.count]) |*ref| {
                if (std.mem.eql(u8, ref.code.slice(), se.codeSlice())) {
                    basket_after_cents += alloc;
                    break;
                }
            }
        }
        se.after_bp = toBp(holding_after_cents + basket_after_cents, total_after);
    }
}

fn findOrAddTicker(impact: *PortfolioImpact, ticker: []const u8) ?*TickerConcentration {
    for (impact.ticker_concentrations[0..impact.ticker_concentration_count]) |*tc| {
        if (std.mem.eql(u8, tc.tickerSlice(), ticker)) return tc;
    }
    if (impact.ticker_concentration_count >= max_ticker_concentration_entries) return null;
    const tc = &impact.ticker_concentrations[impact.ticker_concentration_count];
    tc.* = std.mem.zeroes(TickerConcentration);
    const len = @min(ticker.len, cat.max_ticker_len);
    @memcpy(tc.ticker[0..len], ticker[0..len]);
    tc.ticker_len = @intCast(len);
    impact.ticker_concentration_count += 1;
    return tc;
}

fn fillTickerConcentrations(
    impact: *PortfolioImpact,
    account: *const portfolio.BrokerageAccount,
    total_before: i64,
    proposed_basket: *const basket_mod.Basket,
    total_after: i64,
    effective_total_cents: ?i64,
) void {
    for (proposed_basket.instruments[0..proposed_basket.instrument_count], 0..) |*instr, idx| {
        const ticker = instr.tickerSlice();
        const tc = findOrAddTicker(impact, ticker) orelse continue;

        // Before: value from existing holdings (0 if new position).
        var existing_mv: i64 = 0;
        if (portfolio.findHolding(account, ticker)) |h| {
            existing_mv = @max(@as(i64, 0), h.market_value_cents);
        }
        tc.before_bp = toBp(existing_mv, total_before);

        // After: existing holding + basket allocation.
        tc.after_bp = toBp(
            existing_mv + effectiveBasketInstrumentAllocationCents(proposed_basket, idx, effective_total_cents),
            total_after,
        );
    }
}

// Tests (T5)
// ---------------------------------------------------------------------------

test "impact_schema_version is 2" {
    try std.testing.expectEqual(@as(u16, 2), impact_schema_version);
}

const testing = std.testing;

fn makeMinimalAccount(cash_cents: i64) portfolio.BrokerageAccount {
    var a = std.mem.zeroInit(portfolio.BrokerageAccount, .{ .currency = .usd });
    a.account_id = 9001;
    a.cash_cents = cash_cents;
    a.buying_power_cents = cash_cents;
    return a;
}

fn makeBasketWith(
    account_id: u32,
    alloc_cents: i64,
    comptime ticker1: []const u8,
    asset_class1: cat.AssetClass,
    instrument_type1: cat.InstrumentType,
    comptime ticker2: []const u8,
    asset_class2: cat.AssetClass,
    instrument_type2: cat.InstrumentType,
) basket_mod.Basket {
    var b = std.mem.zeroes(basket_mod.Basket);
    b.account_id = account_id;
    b.total_allocated_cents = alloc_cents;
    b.instrument_count = 2;
    // Instrument 0
    const len1 = ticker1.len;
    @memcpy(b.instruments[0].ticker[0..len1], ticker1);
    b.instruments[0].ticker_len = len1;
    b.instruments[0].allocation_cents = @divTrunc(alloc_cents, 2);
    b.instruments[0].asset_class = asset_class1;
    b.instruments[0].instrument_type = instrument_type1;
    b.instruments[0].weight_bp = 5000;
    // Instrument 1
    const len2 = ticker2.len;
    @memcpy(b.instruments[1].ticker[0..len2], ticker2);
    b.instruments[1].ticker_len = len2;
    b.instruments[1].allocation_cents = alloc_cents - @divTrunc(alloc_cents, 2);
    b.instruments[1].asset_class = asset_class2;
    b.instruments[1].instrument_type = instrument_type2;
    b.instruments[1].weight_bp = 5000;
    return b;
}

// T5: Increased technology exposure — buying IT-sector instruments raises sector exposure.
test "computePreTradeImpact: technology exposure increases when basket includes a technology stock" {
    const account = makeMinimalAccount(5_000_000); // USD 50,000 cash, 0 holdings
    // NVDA is in Information Technology; the SOXX ETF has no sector.
    const basket = makeBasketWith(
        account.account_id,
        200_000, // USD 2,000
        "NVDA",
        .equity,
        .stock,
        "SOXX",
        .equity,
        .etf,
    );
    const impact = computePreTradeImpact(&account, &basket, 0);

    // Before: no holdings, technology exposure = 0.
    var tech_before: u32 = 0;
    var tech_after: u32 = 0;
    const technology = cat.sectorRef(.information_technology);
    for (impact.sector_exposures[0..impact.sector_exposure_count]) |*se| {
        if (std.mem.eql(u8, se.codeSlice(), technology.code.slice())) {
            tech_before = se.before_bp;
            tech_after = se.after_bp;
        }
    }
    try testing.expectEqual(@as(u32, 0), tech_before);
    try testing.expect(tech_after > 0); // exposure increases after buying IT instruments
}

// T5: Cash decrease — cash after trade is lower by the basket cost.
test "computePreTradeImpact: cash decreases by basket.total_allocated_cents" {
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(
        account.account_id,
        200_000,
        "NVDA",
        .equity,
        .stock,
        "SOXX",
        .equity,
        .etf,
    );
    const impact = computePreTradeImpact(&account, &basket, 0);

    try testing.expectEqual(@as(i64, 5_000_000), impact.cash_before_cents);
    try testing.expectEqual(@as(i64, 4_800_000), impact.cash_after_cents);
    try testing.expect(impact.cash_after_cents < impact.cash_before_cents);
}

test "computePreTradeImpact: cash_buffer_breached_after when trade leaves too little cash" {
    const account = makeMinimalAccount(2_000_000); // USD 20,000
    const basket = makeBasketWith(
        account.account_id,
        1_600_000, // USD 16,000 trade cost
        "NVDA",
        .equity,
        .stock,
        "SOXX",
        .equity,
        .etf,
    );
    // Require at least USD 10,000 cash buffer (1,000,000 cents).
    const cash_buffer: i64 = 1_000_000;
    const impact = computePreTradeImpact(&account, &basket, cash_buffer);

    // cash_after = 2,000,000 - 1,600,000 = 400,000 < 1,000,000 threshold.
    try testing.expectEqual(@as(i64, 400_000), impact.cash_after_cents);
    try testing.expect(impact.cash_buffer_breached_after);
}

// T5: No buffer breach when cash remains above threshold.
test "computePreTradeImpact: cash_buffer_breached_after false when cash stays above threshold" {
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(
        account.account_id,
        200_000, // USD 2,000
        "NVDA",
        .equity,
        .stock,
        "SOXX",
        .equity,
        .etf,
    );
    const cash_buffer: i64 = 1_000_000; // USD 10,000 buffer
    const impact = computePreTradeImpact(&account, &basket, cash_buffer);

    // cash_after = 5,000,000 - 200,000 = 4,800,000 > 1,000,000 threshold.
    try testing.expectEqual(@as(i64, 4_800_000), impact.cash_after_cents);
    try testing.expect(!impact.cash_buffer_breached_after);
}

// T5 supplement: instrument type exposure — ETF exposure increases when buying ETFs.
test "computePreTradeImpact: ETF exposure increases when basket includes ETFs" {
    const account = makeMinimalAccount(5_000_000); // no holdings
    const basket = makeBasketWith(
        account.account_id,
        200_000,
        "NVDA", // stock
        .equity,
        .stock,
        "SOXX", // ETF
        .equity,
        .etf,
    );
    const impact = computePreTradeImpact(&account, &basket, 0);

    var etf_before: u32 = 0;
    var etf_after: u32 = 0;
    for (impact.instrument_type_exposures[0..impact.instrument_type_exposure_count]) |*ite| {
        if (ite.instrument_type == .etf) {
            etf_before = ite.before_bp;
            etf_after = ite.after_bp;
        }
    }
    try testing.expectEqual(@as(u32, 0), etf_before); // no ETFs before
    try testing.expect(etf_after > 0); // ETF exposure after buying SOXX
}

// Realized trade impact uses filled_notional_cents for cash reduction.
test "computeRealizedTradeImpact: cash decreases by filled_notional_cents" {
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(
        account.account_id,
        200_000,
        "NVDA",
        .equity,
        .stock,
        "SOXX",
        .equity,
        .etf,
    );
    const filled: i64 = 199_800; // slight rounding from actual fills
    const impact = computeRealizedTradeImpact(&account, &basket, filled, 0);
    try testing.expectEqual(account.cash_cents - filled, impact.cash_after_cents);
}

// generateExplanations produces material sector explanation.
test "generateExplanations: sector explanation produced for technology exposure change" {
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(
        account.account_id,
        200_000,
        "NVDA",
        .equity,
        .stock,
        "SOXX",
        .equity,
        .etf,
    );
    var impact = computePreTradeImpact(&account, &basket, 0);
    generateExplanations(&impact, 0);

    // At least one explanation should mention technology since exposure goes from 0 to >0.
    try testing.expect(impact.explanation_count > 0);
    var found = false;
    const technology = cat.sectorRef(.information_technology);
    for (impact.explanations[0..impact.explanation_count]) |*e| {
        if (std.mem.indexOf(u8, e.textSlice(), technology.code.slice()) != null) {
            found = true;
        }
    }
    try testing.expect(found);
}

// generateExplanations: cash buffer breach explanation.
test "generateExplanations: cash buffer breach explanation produced" {
    const account = makeMinimalAccount(1_000_000);
    const basket = makeBasketWith(
        account.account_id,
        900_000,
        "NVDA",
        .equity,
        .stock,
        "SOXX",
        .equity,
        .etf,
    );
    var impact = computePreTradeImpact(&account, &basket, 500_000);
    generateExplanations(&impact, 0);

    var found = false;
    for (impact.explanations[0..impact.explanation_count]) |*e| {
        if (std.mem.indexOf(u8, e.textSlice(), "cash buffer") != null) found = true;
    }
    try testing.expect(found);
}

test "computePreTradeImpact: thesis_position_count matches basket instrument count" {
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(
        account.account_id,
        200_000,
        "NVDA",
        .equity,
        .stock,
        "SOXX",
        .equity,
        .etf,
    );
    const impact = computePreTradeImpact(&account, &basket, 0);
    try testing.expectEqual(@as(u8, 2), impact.thesis_position_count);
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

test "computePreTradeImpact: buying_power_after decremented by basket cost" {
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(account.account_id, 200_000, "NVDA", .equity, .stock, "SOXX", .equity, .etf);
    const impact = computePreTradeImpact(&account, &basket, 0);
    try testing.expectEqual(@as(i64, 5_000_000), impact.buying_power_before_cents);
    try testing.expectEqual(@as(i64, 4_800_000), impact.buying_power_after_cents);
}

test "computePreTradeImpact: empty basket produces no ticker concentrations and zero thesis_position_count" {
    const account = makeMinimalAccount(5_000_000);
    var empty_basket = std.mem.zeroes(basket_mod.Basket);
    empty_basket.account_id = account.account_id;
    const impact = computePreTradeImpact(&account, &empty_basket, 0);
    try testing.expectEqual(@as(u8, 0), impact.ticker_concentration_count);
    try testing.expectEqual(@as(u8, 0), impact.thesis_position_count);
}

// ---------------------------------------------------------------------------
// computePreTradeImpact: account with existing holdings (technology_heavy fixture)
// ---------------------------------------------------------------------------

test "computePreTradeImpact: ticker concentration before_bp nonzero for existing holding" {
    // technology_heavy holds NVDA at 1,495,000 cents; buying more raises concentration.
    const account = portfolio.fixtures.technology_heavy;
    const basket = makeBasketWith(account.account_id, 200_000, "NVDA", .equity, .stock, "SOXX", .equity, .etf);
    const impact = computePreTradeImpact(&account, &basket, 0);

    var nvda_before_bp: u32 = 0;
    var nvda_after_bp: u32 = 0;
    for (impact.ticker_concentrations[0..impact.ticker_concentration_count]) |*tc| {
        if (std.mem.eql(u8, tc.tickerSlice(), "NVDA")) {
            nvda_before_bp = tc.before_bp;
            nvda_after_bp = tc.after_bp;
        }
    }
    try testing.expect(nvda_before_bp > 0); // NVDA already held
    try testing.expect(nvda_after_bp > nvda_before_bp); // concentration grows after basket adds more
}

test "computePreTradeImpact: technology_heavy has nonzero equity exposure before trade" {
    const account = portfolio.fixtures.technology_heavy;
    const basket = makeBasketWith(account.account_id, 200_000, "NVDA", .equity, .stock, "SOXX", .equity, .etf);
    const impact = computePreTradeImpact(&account, &basket, 0);

    var equity_before: u32 = 0;
    for (impact.asset_class_exposures[0..impact.asset_class_exposure_count]) |*ace| {
        if (ace.asset_class == .equity) equity_before = ace.before_bp;
    }
    try testing.expect(equity_before > 0); // existing equity holdings
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

test "computeRealizedTradeImpact: thesis_after_bp is 10000 when filled notional equals all holdings" {
    // No existing holdings; filled notional becomes 100% of the portfolio.
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(account.account_id, 200_000, "NVDA", .equity, .stock, "SOXX", .equity, .etf);
    const filled: i64 = 200_000;
    const impact = computeRealizedTradeImpact(&account, &basket, filled, 0);
    try testing.expectEqual(@as(u32, 0), impact.thesis_before_bp); // no holdings before
    try testing.expectEqual(@as(u32, 10_000), impact.thesis_after_bp); // 100% of portfolio
}

test "computeRealizedTradeImpact: partial fill reduces cash by filled notional not basket target" {
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(account.account_id, 200_000, "NVDA", .equity, .stock, "SOXX", .equity, .etf);
    const filled: i64 = 150_000; // partial fill
    const impact = computeRealizedTradeImpact(&account, &basket, filled, 0);
    try testing.expectEqual(@as(i64, 5_000_000 - 150_000), impact.cash_after_cents);
    try testing.expectEqual(@as(i64, 150_000), impact.estimated_trade_cost_cents);
}

test "computeRealizedTradeImpact: partial fill scales instrument exposure to filled notional" {
    const account = makeMinimalAccount(5_000_000);
    var basket = std.mem.zeroes(basket_mod.Basket);
    basket.account_id = account.account_id;
    basket.total_allocated_cents = 200_000;
    basket.instrument_count = 2;
    @memcpy(basket.instruments[0].ticker[0..4], "NVDA");
    basket.instruments[0].ticker_len = 4;
    basket.instruments[0].allocation_cents = 150_000;
    basket.instruments[0].asset_class = .equity;
    basket.instruments[0].instrument_type = .stock;
    basket.instruments[0].weight_bp = 7_500;
    @memcpy(basket.instruments[1].ticker[0..4], "SOXX");
    basket.instruments[1].ticker_len = 4;
    basket.instruments[1].allocation_cents = 50_000;
    basket.instruments[1].asset_class = .equity;
    basket.instruments[1].instrument_type = .etf;
    basket.instruments[1].weight_bp = 2_500;

    const filled: i64 = 100_000;
    const impact = computeRealizedTradeImpact(&account, &basket, filled, 0);

    var stock_after_bp: u32 = 0;
    var etf_after_bp: u32 = 0;
    for (impact.instrument_type_exposures[0..impact.instrument_type_exposure_count]) |*ite| {
        if (ite.instrument_type == .stock) stock_after_bp = ite.after_bp;
        if (ite.instrument_type == .etf) etf_after_bp = ite.after_bp;
    }

    try testing.expectEqual(@as(u32, 7_500), stock_after_bp);
    try testing.expectEqual(@as(u32, 2_500), etf_after_bp);
}

// ---------------------------------------------------------------------------
// generateExplanations: all narrative paths
// ---------------------------------------------------------------------------

test "generateExplanations: thesis position count explanation produced" {
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(account.account_id, 200_000, "NVDA", .equity, .stock, "SOXX", .equity, .etf);
    var impact = computePreTradeImpact(&account, &basket, 0);
    generateExplanations(&impact, 0);

    var found = false;
    for (impact.explanations[0..impact.explanation_count]) |*e| {
        if (std.mem.indexOf(u8, e.textSlice(), "position(s)") != null) found = true;
    }
    try testing.expect(found);
}

test "generateExplanations: single-name concentration exceeds cap produces warning" {
    // Basket: 100_000 NVDA + 100_000 SOXX, total_after = 200_000.
    // NVDA concentration = 50% = 5000 bp; policy cap = 3000 bp → exceeded.
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(account.account_id, 200_000, "NVDA", .equity, .stock, "SOXX", .equity, .etf);
    var impact = computePreTradeImpact(&account, &basket, 0);
    generateExplanations(&impact, 3_000);

    var found = false;
    for (impact.explanations[0..impact.explanation_count]) |*e| {
        if (std.mem.indexOf(u8, e.textSlice(), "exceeds policy cap") != null) found = true;
    }
    try testing.expect(found);
}

test "generateExplanations: single-name within cap produces reassurance" {
    // NVDA concentration = 50% = 5000 bp; policy cap = 9000 bp (90%) → within.
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(account.account_id, 200_000, "NVDA", .equity, .stock, "SOXX", .equity, .etf);
    var impact = computePreTradeImpact(&account, &basket, 0);
    generateExplanations(&impact, 9_000);

    var found = false;
    for (impact.explanations[0..impact.explanation_count]) |*e| {
        if (std.mem.indexOf(u8, e.textSlice(), "remains below") != null) found = true;
    }
    try testing.expect(found);
}

test "generateExplanations: zero impact produces no explanations" {
    var impact = std.mem.zeroes(PortfolioImpact);
    generateExplanations(&impact, 0);
    try testing.expectEqual(@as(u8, 0), impact.explanation_count);
}

test "generateExplanations: ETF instrument type explanation produced for material change" {
    // Basket is all ETFs from zero ETF holdings → ETF exposure change is material (>500 bp).
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(account.account_id, 200_000, "SOXX", .equity, .etf, "BOTZ", .equity, .etf);
    var impact = computePreTradeImpact(&account, &basket, 0);
    generateExplanations(&impact, 0);

    var found = false;
    for (impact.explanations[0..impact.explanation_count]) |*e| {
        if (std.mem.indexOf(u8, e.textSlice(), "ETF") != null) found = true;
    }
    try testing.expect(found);
}

test "allocPortfolioImpactJson exposes trade cash and exposure" {
    const account = makeMinimalAccount(5_000_000);
    const basket = makeBasketWith(account.account_id, 200_000, "NVDA", .equity, .stock, "SOXX", .equity, .etf);
    var result = computeRealizedTradeImpact(&account, &basket, 200_000, 500_000);
    generateExplanations(&result, 2_500);
    const json = try allocPortfolioImpactJson(testing.allocator, &result);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"cash_before_cents\":5000000") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"cash_after_cents\":4800000") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"explanations\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"estimated_payment_cost_cents\"") == null);
}
