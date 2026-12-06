/// V1.3.S3 Thesis drift and rebalance signals
///
/// T1: ThesisDriftCondition — allocation breach, sector breach, concentration
///     breach, instrument no longer eligible, buying-power change.
/// T4: RebalanceSuggestion + generateRebalanceSuggestion() — previewable
///     rebalance ticket, always in proposed state, no autonomous execution.
const std = @import("std");
const basket_mod = @import("basket");
const c_abi = @import("c_abi");
const cards_mod = @import("cards");

pub const drift_schema_version: u16 = 2;

const cat = basket_mod.catalog;
const bp_denom = cards_mod.bp_denom;

// ---------------------------------------------------------------------------
// Capacity constants
// ---------------------------------------------------------------------------

pub const max_thesis_drift_conditions: usize = 8;
pub const max_rebalance_adjustments: usize = basket_mod.max_basket_instruments;
pub const max_reason_len: usize = 128;
pub const max_ticker_len: usize = cat.max_ticker_len;

pub const ThesisDriftError = error{
    EmptyLinkedPositions,
    InvalidTargetExposure,
    InvalidCurrentExposure,
    InvalidSectorExposure,
    InvalidSingleNameExposure,
    InvalidAllocationThreshold,
    InvalidSectorThreshold,
    InvalidSingleNameThreshold,
    NegativeMinBuyingPower,
    RestrictedTickerTooLong,
    NonPositiveLinkedAllocation,
};

// T1: Thesis drift conditions
// ---------------------------------------------------------------------------

/// Conditions that indicate a thesis has drifted from its original state (T1).
pub const ThesisDriftCondition = enum(u8) {
    /// Actual exposure diverges from target beyond the policy threshold.
    allocation_breach,
    /// A sector's share of the invested portfolio exceeds the policy cap.
    sector_exposure_breach,
    /// A single position's weight exceeds the single-name concentration cap.
    concentration_breach,
    /// A linked position's instrument is now restricted or no longer eligible.
    instrument_no_longer_eligible,
    /// Buying power dropped below the minimum needed to execute a rebalance.
    buying_power_change,

    pub fn label(self: ThesisDriftCondition) []const u8 {
        return switch (self) {
            .allocation_breach => "allocation_breach",
            .sector_exposure_breach => "sector_exposure_breach",
            .concentration_breach => "concentration_breach",
            .instrument_no_longer_eligible => "instrument_no_longer_eligible",
            .buying_power_change => "buying_power_change",
        };
    }
};

// ---------------------------------------------------------------------------
// Policy thresholds
// ---------------------------------------------------------------------------

/// Policy thresholds that govern thesis drift assessment.
pub const ThesisDriftPolicy = struct {
    /// Absolute delta in bp between actual and target that constitutes a breach.
    allocation_breach_threshold_bp: u32,
    /// Sector exposure above this fraction (bp of invested portfolio) is a breach.
    max_sector_exposure_bp: u32,
    /// Single-name concentration above this (bp of invested portfolio) is a breach.
    max_single_name_bp: u32,
    /// Buying power below this (cents) means a rebalance cannot be afforded.
    min_buying_power_to_rebalance_cents: i64,
};

/// Policy thresholds that govern thesis drift assessment.
// Thesis drift result (T1)
// ---------------------------------------------------------------------------

pub const ThesisDriftResult = struct {
    active_conditions: [max_thesis_drift_conditions]ThesisDriftCondition,
    condition_count: u8,
    allocation_actual_bp: u32,
    allocation_target_bp: u32,
    /// Absolute delta |actual - target| in basis points.
    allocation_delta_abs_bp: u32,
    max_sector_exposure_bp: u32,
    max_single_name_bp: u32,
    /// First linked-position ticker that is now restricted. Empty if none.
    restricted_ticker: [max_ticker_len]u8,
    restricted_ticker_len: u8,
    buying_power_cents: i64,
    has_drift: bool,

    pub fn restrictedTickerSlice(self: *const ThesisDriftResult) []const u8 {
        return self.restricted_ticker[0..self.restricted_ticker_len];
    }
};

// ---------------------------------------------------------------------------
// T4: Rebalance suggestion
// ---------------------------------------------------------------------------

pub const RebalanceSuggestionStatus = enum(u8) {
    /// Suggestion is previewable and awaits explicit user approval.
    proposed,

    pub fn label(self: RebalanceSuggestionStatus) []const u8 {
        return switch (self) {
            .proposed => "proposed",
        };
    }
};

pub const RebalanceDirection = enum(u8) {
    buy,
    sell,
    hold,

    pub fn label(self: RebalanceDirection) []const u8 {
        return switch (self) {
            .buy => "buy",
            .sell => "sell",
            .hold => "hold",
        };
    }
};

pub const RebalanceAdjustment = struct {
    ticker: [max_ticker_len]u8,
    ticker_len: u8,
    direction: RebalanceDirection,
    current_weight_bp: u32,
    target_weight_bp: u32,
    /// Suggested notional in cents. 0 for holds or when buying power is insufficient.
    suggested_notional_cents: i64,

    pub fn tickerSlice(self: *const RebalanceAdjustment) []const u8 {
        return self.ticker[0..self.ticker_len];
    }
};

/// Previewable rebalance ticket produced from thesis drift assessment (T4).
/// Status is always .proposed. No trade executes without explicit user action.
pub const RebalanceSuggestion = struct {
    schema_version: u16,
    thesis_id: u64,
    basket_id: u64,
    status: RebalanceSuggestionStatus,
    reason: [max_reason_len]u8,
    reason_len: u8,
    target_exposure_bp: u32,
    current_exposure_bp: u32,
    adjustments: [max_rebalance_adjustments]RebalanceAdjustment,
    adjustment_count: u8,
    requires_user_action: bool,

    pub fn reasonSlice(self: *const RebalanceSuggestion) []const u8 {
        return self.reason[0..self.reason_len];
    }
};

// ---------------------------------------------------------------------------
// Combined drift contract for UI consumption
// ---------------------------------------------------------------------------

pub const DriftContract = struct {
    schema_version: u16 = drift_schema_version,
    thesis_drift: ThesisDriftResult,
    rebalance_suggestion: RebalanceSuggestion,
};

// ---------------------------------------------------------------------------
// T3: Deterministic drift fixtures
// ---------------------------------------------------------------------------

/// Deterministic test-only values that trigger specific drift conditions (T3).
const fixtures = struct {
    // ---- Thesis drift policy ----
    pub const thesis_policy = ThesisDriftPolicy{
        .allocation_breach_threshold_bp = 800,
        .max_sector_exposure_bp = 5_000,
        .max_single_name_bp = 3_000,
        .min_buying_power_to_rebalance_cents = 200_000,
    };

    // Thesis target: 31%. Breach when actual drops to 18% (delta 1300 bp > 800).
    pub const thesis_target_bp: u32 = 3_100;
    pub const allocation_breach_actual_bp: u32 = 1_800;
    pub const allocation_ok_actual_bp: u32 = 2_800;

    // Sector breach: 60% > 50% cap.
    pub const sector_breach_max_sector_bp: u32 = 6_000;
    pub const sector_ok_max_sector_bp: u32 = 4_000;

    // Concentration breach: 35% > 30% cap.
    pub const concentration_breach_max_single_name_bp: u32 = 3_500;
    pub const concentration_ok_max_single_name_bp: u32 = 2_500;

    // Buying power: USD 1,000 < USD 2,000 minimum.
    pub const low_buying_power_cents: i64 = 100_000;
    pub const adequate_buying_power_cents: i64 = 500_000;
};

// ---------------------------------------------------------------------------
// T1: Thesis drift assessment
// ---------------------------------------------------------------------------

/// Assess thesis drift from scalar current-state inputs (T1).
///
/// current_exposure_bp         — actual current thesis exposure (caller computes)
/// current_max_sector_bp       — highest sector concentration in current portfolio (bp)
/// current_max_single_name_bp  — highest single-name concentration (bp)
/// current_buying_power_cents  — current account buying power in cents
/// restricted_linked_ticker    — first linked-position ticker now restricted; null if none
pub fn assessThesisDrift(
    thesis_card: *const cards_mod.ThesisCard,
    current_exposure_bp: u32,
    current_max_sector_bp: u32,
    current_max_single_name_bp: u32,
    current_buying_power_cents: i64,
    restricted_linked_ticker: ?[]const u8,
    policy: ThesisDriftPolicy,
) ThesisDriftError!ThesisDriftResult {
    try validateThesisDriftInputs(
        thesis_card,
        current_exposure_bp,
        current_max_sector_bp,
        current_max_single_name_bp,
        current_buying_power_cents,
        restricted_linked_ticker,
        policy,
    );

    var result = std.mem.zeroes(ThesisDriftResult);
    result.allocation_actual_bp = current_exposure_bp;
    result.allocation_target_bp = thesis_card.target_exposure_bp;
    result.max_sector_exposure_bp = current_max_sector_bp;
    result.max_single_name_bp = current_max_single_name_bp;
    result.buying_power_cents = current_buying_power_cents;

    const delta_abs: u32 = if (current_exposure_bp >= thesis_card.target_exposure_bp)
        current_exposure_bp - thesis_card.target_exposure_bp
    else
        thesis_card.target_exposure_bp - current_exposure_bp;
    result.allocation_delta_abs_bp = delta_abs;

    if (delta_abs >= policy.allocation_breach_threshold_bp)
        addThesisCond(&result, .allocation_breach);

    if (current_max_sector_bp >= policy.max_sector_exposure_bp)
        addThesisCond(&result, .sector_exposure_breach);

    if (current_max_single_name_bp >= policy.max_single_name_bp)
        addThesisCond(&result, .concentration_breach);

    if (restricted_linked_ticker) |ticker| {
        addThesisCond(&result, .instrument_no_longer_eligible);
        @memcpy(result.restricted_ticker[0..ticker.len], ticker[0..ticker.len]);
        result.restricted_ticker_len = @intCast(ticker.len);
    }

    if (current_buying_power_cents < policy.min_buying_power_to_rebalance_cents)
        addThesisCond(&result, .buying_power_change);

    result.has_drift = result.condition_count > 0;
    return result;
}

fn validateThesisDriftInputs(
    thesis_card: *const cards_mod.ThesisCard,
    current_exposure_bp: u32,
    current_max_sector_bp: u32,
    current_max_single_name_bp: u32,
    current_buying_power_cents: i64,
    restricted_linked_ticker: ?[]const u8,
    policy: ThesisDriftPolicy,
) ThesisDriftError!void {
    if (thesis_card.linked_position_count == 0) return error.EmptyLinkedPositions;
    if (thesis_card.target_exposure_bp > bp_denom) return error.InvalidTargetExposure;
    if (current_exposure_bp > bp_denom) return error.InvalidCurrentExposure;
    if (current_max_sector_bp > bp_denom) return error.InvalidSectorExposure;
    if (current_max_single_name_bp > bp_denom) return error.InvalidSingleNameExposure;
    if (policy.allocation_breach_threshold_bp > bp_denom) return error.InvalidAllocationThreshold;
    if (policy.max_sector_exposure_bp > bp_denom) return error.InvalidSectorThreshold;
    if (policy.max_single_name_bp > bp_denom) return error.InvalidSingleNameThreshold;
    if (policy.min_buying_power_to_rebalance_cents < 0 or current_buying_power_cents < 0) {
        return error.NegativeMinBuyingPower;
    }
    if (restricted_linked_ticker) |ticker| {
        if (ticker.len == 0 or ticker.len > max_ticker_len) return error.RestrictedTickerTooLong;
    }
    for (thesis_card.linked_positions[0..thesis_card.linked_position_count]) |position| {
        if (position.allocation_cents <= 0) return error.NonPositiveLinkedAllocation;
    }
}

fn addThesisCond(result: *ThesisDriftResult, condition: ThesisDriftCondition) void {
    if (result.condition_count >= max_thesis_drift_conditions) return;
    result.active_conditions[result.condition_count] = condition;
    result.condition_count += 1;
}

// ---------------------------------------------------------------------------
// T4: Generate rebalance suggestion
// ---------------------------------------------------------------------------

/// Produce a previewable rebalance ticket from thesis drift (T4).
/// Status is always .proposed. No trade executes without explicit user action.
pub fn generateRebalanceSuggestion(
    thesis_card: *const cards_mod.ThesisCard,
    drift_result: ThesisDriftResult,
    buying_power_cents: i64,
) ThesisDriftError!RebalanceSuggestion {
    if (thesis_card.linked_position_count == 0) return error.EmptyLinkedPositions;

    var s = std.mem.zeroes(RebalanceSuggestion);
    s.schema_version = drift_schema_version;
    s.thesis_id = thesis_card.thesis_id;
    s.basket_id = thesis_card.basket_id;
    s.status = .proposed;
    s.target_exposure_bp = thesis_card.target_exposure_bp;
    s.current_exposure_bp = drift_result.allocation_actual_bp;
    s.requires_user_action = true;

    var reason_buf: [max_reason_len]u8 = undefined;
    const reason = buildRebalanceReason(&reason_buf, drift_result.active_conditions[0..drift_result.condition_count]);
    const rlen = @min(reason.len, max_reason_len);
    @memcpy(s.reason[0..rlen], reason[0..rlen]);
    s.reason_len = @intCast(rlen);

    if (!drift_result.has_drift) return s;

    const allocation_short = allocationShort(
        drift_result.active_conditions[0..drift_result.condition_count],
        drift_result.allocation_actual_bp,
        thesis_card.target_exposure_bp,
    );
    const allocation_long = hasAllocationLong(
        drift_result.active_conditions[0..drift_result.condition_count],
        drift_result.allocation_actual_bp,
        thesis_card.target_exposure_bp,
    );
    const sell_pressure = hasSellPressure(drift_result.active_conditions[0..drift_result.condition_count]);

    const pos_count: usize = thesis_card.linked_position_count;
    const per_position_cents: i64 = if (pos_count > 0 and allocation_short)
        @divTrunc(buying_power_cents, @as(i64, @intCast(pos_count)))
    else
        0;
    const total_linked_cents = linkedPositionTotalCents(thesis_card);
    if (total_linked_cents <= 0) return error.NonPositiveLinkedAllocation;

    for (thesis_card.linked_positions[0..pos_count]) |*pos| {
        if (s.adjustment_count >= max_rebalance_adjustments) break;
        var adj = std.mem.zeroes(RebalanceAdjustment);
        const tlen: usize = pos.ticker_len;
        @memcpy(adj.ticker[0..tlen], pos.ticker[0..tlen]);
        adj.ticker_len = pos.ticker_len;
        adj.current_weight_bp = allocationToBp(pos.allocation_cents, total_linked_cents);
        adj.target_weight_bp = targetWeightForPosition(pos, drift_result, pos_count);
        adj.direction = rebalanceDirectionForPosition(
            pos,
            drift_result,
            allocation_short,
            allocation_long,
            sell_pressure,
            adj.current_weight_bp,
            adj.target_weight_bp,
        );
        adj.suggested_notional_cents = switch (adj.direction) {
            .buy => per_position_cents,
            .sell => suggestedSellNotional(pos.allocation_cents, total_linked_cents, adj.current_weight_bp, adj.target_weight_bp),
            .hold => 0,
        };
        if (adj.direction == .hold and !isOnlyBuyingPowerDrift(drift_result.active_conditions[0..drift_result.condition_count])) continue;
        s.adjustments[s.adjustment_count] = adj;
        s.adjustment_count += 1;
    }

    return s;
}

fn allocationShort(
    conditions: []const ThesisDriftCondition,
    actual_bp: u32,
    target_bp: u32,
) bool {
    for (conditions) |c| {
        if (c == .allocation_breach and actual_bp < target_bp) return true;
    }
    return false;
}

fn hasAllocationLong(
    conditions: []const ThesisDriftCondition,
    actual_bp: u32,
    target_bp: u32,
) bool {
    for (conditions) |c| {
        if (c == .allocation_breach and actual_bp > target_bp) return true;
    }
    return false;
}

fn hasSellPressure(conditions: []const ThesisDriftCondition) bool {
    for (conditions) |c| {
        switch (c) {
            .sector_exposure_breach, .concentration_breach, .instrument_no_longer_eligible => return true,
            else => {},
        }
    }
    return false;
}

fn isOnlyBuyingPowerDrift(conditions: []const ThesisDriftCondition) bool {
    return conditions.len == 1 and conditions[0] == .buying_power_change;
}

fn linkedPositionTotalCents(thesis_card: *const cards_mod.ThesisCard) i64 {
    var total: i64 = 0;
    for (thesis_card.linked_positions[0..thesis_card.linked_position_count]) |position| {
        total += position.allocation_cents;
    }
    return total;
}

fn allocationToBp(allocation_cents: i64, total_cents: i64) u32 {
    if (allocation_cents <= 0 or total_cents <= 0) return 0;
    return @intCast(@divTrunc(@as(i128, allocation_cents) * bp_denom, total_cents));
}

fn targetWeightForPosition(
    position: *const cards_mod.LinkedPosition,
    drift_result: ThesisDriftResult,
    pos_count: usize,
) u32 {
    if (drift_result.condition_count > 0 and drift_result.restricted_ticker_len > 0 and
        std.mem.eql(u8, position.tickerSlice(), drift_result.restrictedTickerSlice()))
        return 0;
    if (pos_count == 0) return 0;
    return @intCast(@divTrunc(@as(u64, bp_denom), pos_count));
}

fn rebalanceDirectionForPosition(
    position: *const cards_mod.LinkedPosition,
    drift_result: ThesisDriftResult,
    allocation_short: bool,
    allocation_long: bool,
    sell_pressure: bool,
    current_weight_bp: u32,
    target_weight_bp: u32,
) RebalanceDirection {
    if (drift_result.restricted_ticker_len > 0 and
        std.mem.eql(u8, position.tickerSlice(), drift_result.restrictedTickerSlice()))
        return .sell;
    if (allocation_short) return .buy;
    if (allocation_long or sell_pressure) {
        if (current_weight_bp > target_weight_bp or target_weight_bp == 0) return .sell;
    }
    return .hold;
}

fn suggestedSellNotional(
    allocation_cents: i64,
    total_linked_cents: i64,
    current_weight_bp: u32,
    target_weight_bp: u32,
) i64 {
    if (target_weight_bp == 0) return allocation_cents;
    if (current_weight_bp <= target_weight_bp) return 0;
    const target_allocation_cents = @divTrunc(@as(i128, total_linked_cents) * target_weight_bp, bp_denom);
    const delta = allocation_cents - @as(i64, @intCast(target_allocation_cents));
    return if (delta > 0) delta else 0;
}

fn buildRebalanceReason(buf: []u8, conditions: []const ThesisDriftCondition) []const u8 {
    if (conditions.len == 0) return "No drift detected.";
    return switch (conditions[0]) {
        .allocation_breach => std.fmt.bufPrint(buf, "Allocation drifted from target; rebalance suggested.", .{}) catch "Allocation drift.",
        .sector_exposure_breach => std.fmt.bufPrint(buf, "Sector exposure exceeds cap; diversification suggested.", .{}) catch "Sector drift.",
        .concentration_breach => std.fmt.bufPrint(buf, "Single-name concentration exceeds cap; trim suggested.", .{}) catch "Concentration drift.",
        .instrument_no_longer_eligible => std.fmt.bufPrint(buf, "Linked instrument is no longer eligible; replacement suggested.", .{}) catch "Eligibility drift.",
        .buying_power_change => std.fmt.bufPrint(buf, "Buying power below minimum to rebalance; defer until funded.", .{}) catch "Buying power drift.",
    };
}

// ---------------------------------------------------------------------------
/// Firedancer-backed SipHash13 domain for rebalance and drift
/// proposal hashes. One shared runtime hash boundary per CLAUDE.md's
/// hash-boundary contract, instead of a separate ad hoc std.hash.Wyhash mix
/// per call site.
const drift_hash_k0: u64 = 0x0000_5446_5244_4b54; // "TKDRFT\0\0" LE
const drift_hash_k1: u64 = 1; // drift hash boundary version

fn updateValue(sip: *c_abi.ballet.Siphash13, value: anytype) void {
    var copy = value;
    c_abi.ballet.siphashAppend(sip, std.mem.asBytes(&copy));
}

fn initDriftSip() c_abi.ballet.Siphash13 {
    var sip: c_abi.ballet.Siphash13 = .{};
    c_abi.ballet.siphashInit(&sip, drift_hash_k0, drift_hash_k1);
    return sip;
}

pub fn hashRebalanceSuggestion(suggestion: *const RebalanceSuggestion) u64 {
    var sip = initDriftSip();
    updateValue(&sip, suggestion.schema_version);
    updateValue(&sip, suggestion.thesis_id);
    updateValue(&sip, suggestion.basket_id);
    updateValue(&sip, suggestion.status);
    c_abi.ballet.siphashAppend(&sip, suggestion.reasonSlice());
    updateValue(&sip, suggestion.target_exposure_bp);
    updateValue(&sip, suggestion.current_exposure_bp);
    updateValue(&sip, suggestion.adjustment_count);
    for (suggestion.adjustments[0..suggestion.adjustment_count]) |adjustment| {
        c_abi.ballet.siphashAppend(&sip, adjustment.tickerSlice());
        updateValue(&sip, adjustment.direction);
        updateValue(&sip, adjustment.current_weight_bp);
        updateValue(&sip, adjustment.target_weight_bp);
        updateValue(&sip, adjustment.suggested_notional_cents);
    }
    updateValue(&sip, suggestion.requires_user_action);
    return c_abi.ballet.siphashFini(&sip);
}

pub fn hashDriftContract(contract: *const DriftContract) u64 {
    var sip = initDriftSip();
    updateValue(&sip, contract.schema_version);
    updateValue(&sip, contract.thesis_drift.condition_count);
    for (contract.thesis_drift.active_conditions[0..contract.thesis_drift.condition_count]) |condition| {
        updateValue(&sip, condition);
    }
    updateValue(&sip, contract.thesis_drift.allocation_actual_bp);
    updateValue(&sip, contract.thesis_drift.allocation_target_bp);
    updateValue(&sip, contract.thesis_drift.allocation_delta_abs_bp);
    updateValue(&sip, contract.thesis_drift.max_sector_exposure_bp);
    updateValue(&sip, contract.thesis_drift.max_single_name_bp);
    c_abi.ballet.siphashAppend(&sip, contract.thesis_drift.restrictedTickerSlice());
    updateValue(&sip, contract.thesis_drift.buying_power_cents);
    updateValue(&sip, contract.thesis_drift.has_drift);
    updateValue(&sip, hashRebalanceSuggestion(&contract.rebalance_suggestion));
    return c_abi.ballet.siphashFini(&sip);
}

// ---------------------------------------------------------------------------
// JSON export
// ---------------------------------------------------------------------------

pub fn allocDriftContractJson(
    allocator: std.mem.Allocator,
    contract: *const DriftContract,
) ![]u8 {
    const AdjView = struct {
        ticker: []const u8,
        direction: []const u8,
        current_weight_bp: u32,
        target_weight_bp: u32,
        suggested_notional_cents: i64,
    };

    var thesis_cond_labels: [max_thesis_drift_conditions][]const u8 = undefined;
    for (contract.thesis_drift.active_conditions[0..contract.thesis_drift.condition_count], 0..) |c, i| {
        thesis_cond_labels[i] = c.label();
    }

    var adj_views: [max_rebalance_adjustments]AdjView = undefined;
    for (contract.rebalance_suggestion.adjustments[0..contract.rebalance_suggestion.adjustment_count], 0..) |*adj, i| {
        adj_views[i] = .{
            .ticker = adj.tickerSlice(),
            .direction = adj.direction.label(),
            .current_weight_bp = adj.current_weight_bp,
            .target_weight_bp = adj.target_weight_bp,
            .suggested_notional_cents = adj.suggested_notional_cents,
        };
    }

    return std.json.Stringify.valueAlloc(allocator, .{
        .schema_version = contract.schema_version,
        .thesis_drift = .{
            .active_conditions = thesis_cond_labels[0..contract.thesis_drift.condition_count],
            .allocation_actual_bp = contract.thesis_drift.allocation_actual_bp,
            .allocation_target_bp = contract.thesis_drift.allocation_target_bp,
            .allocation_delta_abs_bp = contract.thesis_drift.allocation_delta_abs_bp,
            .max_sector_exposure_bp = contract.thesis_drift.max_sector_exposure_bp,
            .max_single_name_bp = contract.thesis_drift.max_single_name_bp,
            .restricted_ticker = contract.thesis_drift.restrictedTickerSlice(),
            .buying_power_cents = contract.thesis_drift.buying_power_cents,
            .has_drift = contract.thesis_drift.has_drift,
        },
        .rebalance_suggestion = .{
            .thesis_id = contract.rebalance_suggestion.thesis_id,
            .basket_id = contract.rebalance_suggestion.basket_id,
            .status = contract.rebalance_suggestion.status.label(),
            .reason = contract.rebalance_suggestion.reasonSlice(),
            .target_exposure_bp = contract.rebalance_suggestion.target_exposure_bp,
            .current_exposure_bp = contract.rebalance_suggestion.current_exposure_bp,
            .adjustments = adj_views[0..contract.rebalance_suggestion.adjustment_count],
            .requires_user_action = contract.rebalance_suggestion.requires_user_action,
        },
    }, .{});
}

// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn makeThesisCard(thesis_id: u64, basket_id: u64, target_bp: u32) cards_mod.ThesisCard {
    var card = std.mem.zeroes(cards_mod.ThesisCard);
    card.thesis_id = thesis_id;
    card.basket_id = basket_id;
    card.target_exposure_bp = target_bp;
    card.current_exposure_bp = target_bp;
    card.status = .active;
    card.created_at_ns = 1_000_000;
    card.last_checked_at_ns = 1_000_000;
    const text = "AI infrastructure thesis";
    @memcpy(card.user_text[0..text.len], text);
    card.user_text_len = @intCast(text.len);
    return card;
}

fn addPosition(card: *cards_mod.ThesisCard, comptime ticker: []const u8) void {
    const i = card.linked_position_count;
    @memcpy(card.linked_positions[i].ticker[0..ticker.len], ticker);
    card.linked_positions[i].ticker_len = @intCast(ticker.len);
    card.linked_positions[i].evidence_hash = 0xDEAD_BEEF;
    card.linked_positions[i].allocation_cents = 100_000;
    card.linked_position_count += 1;
}

test "drift_schema_version is 2" {
    try testing.expectEqual(@as(u16, 2), drift_schema_version);
}

// T1: allocation_breach

test "assessThesisDrift: allocation_breach when delta exceeds threshold" {
    var card = makeThesisCard(1, 2, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");

    const result = try assessThesisDrift(
        &card,
        fixtures.allocation_breach_actual_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );

    try testing.expect(result.has_drift);
    var found = false;
    for (result.active_conditions[0..result.condition_count]) |c| {
        if (c == .allocation_breach) found = true;
    }
    try testing.expect(found);
    try testing.expectEqual(fixtures.thesis_target_bp, result.allocation_target_bp);
    try testing.expectEqual(fixtures.allocation_breach_actual_bp, result.allocation_actual_bp);
    try testing.expectEqual(@as(u32, 1_300), result.allocation_delta_abs_bp);
}

test "assessThesisDrift: no allocation_breach when delta is within threshold" {
    var card = makeThesisCard(1, 2, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");

    const result = try assessThesisDrift(
        &card,
        fixtures.allocation_ok_actual_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );

    for (result.active_conditions[0..result.condition_count]) |c| {
        try testing.expect(c != .allocation_breach);
    }
}

// T1: sector_exposure_breach

test "assessThesisDrift: sector_exposure_breach when sector exceeds cap" {
    var card = makeThesisCard(3, 4, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");

    const result = try assessThesisDrift(
        &card,
        fixtures.thesis_target_bp,
        fixtures.sector_breach_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );

    try testing.expect(result.has_drift);
    var found = false;
    for (result.active_conditions[0..result.condition_count]) |c| {
        if (c == .sector_exposure_breach) found = true;
    }
    try testing.expect(found);
}

test "assessThesisDrift: no sector_exposure_breach when sector is under cap" {
    var card = makeThesisCard(3, 4, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");

    const result = try assessThesisDrift(
        &card,
        fixtures.thesis_target_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );

    for (result.active_conditions[0..result.condition_count]) |c| {
        try testing.expect(c != .sector_exposure_breach);
    }
}

// T1: concentration_breach

test "assessThesisDrift: concentration_breach when single-name exceeds cap" {
    var card = makeThesisCard(5, 6, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");

    const result = try assessThesisDrift(
        &card,
        fixtures.thesis_target_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_breach_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );

    try testing.expect(result.has_drift);
    var found = false;
    for (result.active_conditions[0..result.condition_count]) |c| {
        if (c == .concentration_breach) found = true;
    }
    try testing.expect(found);
}

// T1: instrument_no_longer_eligible

test "assessThesisDrift: instrument_no_longer_eligible when restricted ticker supplied" {
    var card = makeThesisCard(7, 8, fixtures.thesis_target_bp);
    addPosition(&card, "SOXL");

    const result = try assessThesisDrift(
        &card,
        fixtures.thesis_target_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        "SOXL",
        fixtures.thesis_policy,
    );

    try testing.expect(result.has_drift);
    var found = false;
    for (result.active_conditions[0..result.condition_count]) |c| {
        if (c == .instrument_no_longer_eligible) found = true;
    }
    try testing.expect(found);
    try testing.expectEqualStrings("SOXL", result.restrictedTickerSlice());
}

test "assessThesisDrift: no instrument_no_longer_eligible when restricted_linked_ticker is null" {
    var card = makeThesisCard(7, 8, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");

    const result = try assessThesisDrift(
        &card,
        fixtures.thesis_target_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );

    for (result.active_conditions[0..result.condition_count]) |c| {
        try testing.expect(c != .instrument_no_longer_eligible);
    }
    try testing.expectEqual(@as(u8, 0), result.restricted_ticker_len);
}

// T1: buying_power_change

test "assessThesisDrift: buying_power_change when buying power below minimum" {
    var card = makeThesisCard(9, 10, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");

    const result = try assessThesisDrift(
        &card,
        fixtures.thesis_target_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.low_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );

    try testing.expect(result.has_drift);
    var found = false;
    for (result.active_conditions[0..result.condition_count]) |c| {
        if (c == .buying_power_change) found = true;
    }
    try testing.expect(found);
}

test "assessThesisDrift: no drift when all values are within policy bounds" {
    var card = makeThesisCard(11, 12, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");

    const result = try assessThesisDrift(
        &card,
        fixtures.allocation_ok_actual_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );

    try testing.expect(!result.has_drift);
    try testing.expectEqual(@as(u8, 0), result.condition_count);
}

// T4: generateRebalanceSuggestion

test "generateRebalanceSuggestion: proposed rebalance for allocation_breach with two positions" {
    var card = makeThesisCard(0xAA, 0xBB, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");
    addPosition(&card, "SOXX");

    const drift = try assessThesisDrift(
        &card,
        fixtures.allocation_breach_actual_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );
    try testing.expect(drift.has_drift);

    const s = try generateRebalanceSuggestion(&card, drift, fixtures.adequate_buying_power_cents);
    try testing.expectEqual(RebalanceSuggestionStatus.proposed, s.status);
    try testing.expect(s.requires_user_action);
    try testing.expectEqual(@as(u8, 2), s.adjustment_count);
    try testing.expectEqual(@as(u64, 0xAA), s.thesis_id);
    try testing.expectEqual(@as(u64, 0xBB), s.basket_id);
    try testing.expectEqual(fixtures.thesis_target_bp, s.target_exposure_bp);
    try testing.expectEqual(fixtures.allocation_breach_actual_bp, s.current_exposure_bp);
    for (s.adjustments[0..s.adjustment_count]) |adj| {
        try testing.expectEqual(RebalanceDirection.buy, adj.direction);
        try testing.expect(adj.current_weight_bp > 0);
        // Each position gets half of buying power.
        try testing.expectEqual(@as(i64, fixtures.adequate_buying_power_cents / 2), adj.suggested_notional_cents);
    }
}

test "generateRebalanceSuggestion: hold direction when no allocation breach" {
    var card = makeThesisCard(0xCC, 0xDD, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");

    const drift = try assessThesisDrift(
        &card,
        fixtures.allocation_ok_actual_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );
    const s = try generateRebalanceSuggestion(&card, drift, fixtures.adequate_buying_power_cents);
    try testing.expectEqual(RebalanceSuggestionStatus.proposed, s.status);
    try testing.expect(s.requires_user_action);
    try testing.expectEqual(@as(u8, 0), s.adjustment_count);
}

test "generateRebalanceSuggestion: reason text is non-empty for any drift" {
    var card = makeThesisCard(0xEE, 0xFF, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");

    const drift = try assessThesisDrift(
        &card,
        fixtures.allocation_breach_actual_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );
    const s = try generateRebalanceSuggestion(&card, drift, fixtures.adequate_buying_power_cents);
    try testing.expect(s.reason_len > 0);
    try testing.expect(std.mem.indexOf(u8, s.reasonSlice(), "Allocation") != null);
}

test "generateRebalanceSuggestion: concentration drift emits sell adjustment" {
    var card = makeThesisCard(0xAB, 0xCD, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");
    addPosition(&card, "MSFT");
    card.linked_positions[0].allocation_cents = 700_000;
    card.linked_positions[1].allocation_cents = 300_000;

    const drift = try assessThesisDrift(
        &card,
        fixtures.thesis_target_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_breach_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );
    const suggestion = try generateRebalanceSuggestion(&card, drift, fixtures.adequate_buying_power_cents);
    try testing.expectEqual(@as(u8, 1), suggestion.adjustment_count);
    try testing.expectEqual(RebalanceDirection.sell, suggestion.adjustments[0].direction);
    try testing.expect(suggestion.adjustments[0].suggested_notional_cents > 0);
}

// DriftContract and JSON export

test "assessThesisDrift: overlong restricted ticker fails closed" {
    var card = makeThesisCard(0x01, 0x02, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");
    const ticker = "TOO_LONGER";
    try testing.expectError(
        error.RestrictedTickerTooLong,
        assessThesisDrift(
            &card,
            fixtures.thesis_target_bp,
            fixtures.sector_ok_max_sector_bp,
            fixtures.concentration_ok_max_single_name_bp,
            fixtures.adequate_buying_power_cents,
            ticker,
            fixtures.thesis_policy,
        ),
    );
}

test "assessThesisDrift: invalid exposure over 10000 bp fails closed" {
    var card = makeThesisCard(0x03, 0x04, fixtures.thesis_target_bp);
    addPosition(&card, "NVDA");
    try testing.expectError(
        error.InvalidCurrentExposure,
        assessThesisDrift(
            &card,
            10_001,
            fixtures.sector_ok_max_sector_bp,
            fixtures.concentration_ok_max_single_name_bp,
            fixtures.adequate_buying_power_cents,
            null,
            fixtures.thesis_policy,
        ),
    );
}

test "hashDriftContract is deterministic" {
    var thesis_card = makeThesisCard(0x05, 0x06, fixtures.thesis_target_bp);
    addPosition(&thesis_card, "NVDA");
    const thesis_drift = try assessThesisDrift(
        &thesis_card,
        fixtures.allocation_breach_actual_bp,
        fixtures.sector_ok_max_sector_bp,
        fixtures.concentration_ok_max_single_name_bp,
        fixtures.adequate_buying_power_cents,
        null,
        fixtures.thesis_policy,
    );
    const rebalance = try generateRebalanceSuggestion(&thesis_card, thesis_drift, fixtures.adequate_buying_power_cents);
    const contract = DriftContract{ .thesis_drift = thesis_drift, .rebalance_suggestion = rebalance };
    try testing.expectEqual(hashDriftContract(&contract), hashDriftContract(&contract));
}
