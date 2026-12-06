/// V1.3.S2 Thesis Cards
///
/// This module defines bounded card schemas, fail-closed builders, a small
/// deterministic store used by the current fixture/runtime path, and a JSON
/// export contract that a UI can render directly.
const std = @import("std");
const basket_mod = @import("basket");
pub const cards_schema_version: u16 = 2;

// ---------------------------------------------------------------------------
// Capacity constants
// ---------------------------------------------------------------------------

/// Maximum linked positions in one ThesisCard (bounded by basket max).
pub const max_linked_positions: usize = basket_mod.max_basket_instruments;
/// Maximum bytes in user_text stored in a ThesisCard.
pub const max_user_text_len: usize = 512;
pub const bp_denom: u32 = 10_000;

pub const BuildThesisCardError = error{
    ZeroThesisId,
    ZeroBasketId,
    BasketThesisIdMismatch,
    EmptyUserText,
    UserTextTooLong,
    EmptyLinkedPositions,
    TooManyLinkedPositions,
    InvalidTargetExposure,
    InvalidCurrentExposure,
    MissingEvidenceHash,
    InvalidTimestamp,
    InvalidUserText,
};

pub const DecisionCardsStoreError = error{
    MissingThesisCard,
};

// ---------------------------------------------------------------------------
// ThesisCard (T1)
// ---------------------------------------------------------------------------

/// Health status of a thesis card.
pub const ThesisCardStatus = enum(u8) {
    /// Thesis is active and within bounds at last check.
    active,
    /// At least one drift condition was detected at last check.
    drifted,
    /// Thesis was manually closed or superseded.
    closed,

    pub fn label(self: ThesisCardStatus) []const u8 {
        return switch (self) {
            .active => "active",
            .drifted => "drifted",
            .closed => "closed",
        };
    }
};

/// One position linked to a thesis card, carrying rationale and evidence (T5).
pub const LinkedPosition = struct {
    ticker: [basket_mod.catalog.max_ticker_len]u8,
    ticker_len: u8,
    /// Rationale text copied from the basket instrument at card creation (T5).
    rationale: [basket_mod.max_rationale_len]u8,
    rationale_len: u8,
    /// Content-addressed hash of the evidence packet backing the rationale.
    evidence_hash: u64,
    allocation_cents: i64,

    pub fn tickerSlice(self: *const LinkedPosition) []const u8 {
        return self.ticker[0..self.ticker_len];
    }

    pub fn rationaleSlice(self: *const LinkedPosition) []const u8 {
        return self.rationale[0..self.rationale_len];
    }
};

/// Persisted record for an investment thesis after paper execution (T1).
pub const ThesisCard = struct {
    /// Content hash of the source ThesisInput (computeThesisInputHash()).
    thesis_id: u64,
    user_text: [max_user_text_len]u8,
    user_text_len: u16,
    /// Content hash of the basket produced from the thesis.
    basket_id: u64,
    /// Positions included in the basket, with rationale and evidence (T5).
    linked_positions: [max_linked_positions]LinkedPosition,
    linked_position_count: u8,
    /// Intended exposure in basis points from the proposed basket.
    target_exposure_bp: u32,
    /// Realized/current exposure in basis points at card creation.
    current_exposure_bp: u32,
    status: ThesisCardStatus,
    /// Nanosecond epoch timestamp of card creation.
    created_at_ns: u64,
    /// Nanosecond epoch timestamp of last drift check.
    last_checked_at_ns: u64,

    pub fn userTextSlice(self: *const ThesisCard) []const u8 {
        return self.user_text[0..self.user_text_len];
    }
};

// ---------------------------------------------------------------------------
// Store and JSON contract
// ---------------------------------------------------------------------------

pub const DecisionCardsContract = struct {
    schema_version: u16 = cards_schema_version,
    thesis_card: ThesisCard,
};

pub const DecisionCardsStore = struct {
    thesis_card: ?ThesisCard = null,

    pub fn saveThesisCard(self: *DecisionCardsStore, card: ThesisCard) void {
        self.thesis_card = card;
    }

    pub fn snapshot(self: *const DecisionCardsStore) DecisionCardsStoreError!DecisionCardsContract {
        return .{ .thesis_card = self.thesis_card orelse return error.MissingThesisCard };
    }
};

pub fn allocDecisionCardsJson(
    allocator: std.mem.Allocator,
    contract: *const DecisionCardsContract,
) ![]u8 {
    const LinkedPositionView = struct {
        ticker: []const u8,
        rationale: []const u8,
        evidence_hash: u64,
        allocation_cents: i64,
    };
    const ThesisCardView = struct {
        thesis_id: u64,
        user_text: []const u8,
        basket_id: u64,
        linked_positions: []const LinkedPositionView,
        target_exposure_bp: u32,
        current_exposure_bp: u32,
        status: []const u8,
        created_at_ns: u64,
        last_checked_at_ns: u64,
    };
    var linked_position_views: [max_linked_positions]LinkedPositionView = undefined;
    for (contract.thesis_card.linked_positions[0..contract.thesis_card.linked_position_count], 0..) |*position, i| {
        linked_position_views[i] = .{
            .ticker = position.tickerSlice(),
            .rationale = position.rationaleSlice(),
            .evidence_hash = position.evidence_hash,
            .allocation_cents = position.allocation_cents,
        };
    }

    return std.json.Stringify.valueAlloc(allocator, .{
        .schema_version = contract.schema_version,
        .thesis_card = ThesisCardView{
            .thesis_id = contract.thesis_card.thesis_id,
            .user_text = contract.thesis_card.userTextSlice(),
            .basket_id = contract.thesis_card.basket_id,
            .linked_positions = linked_position_views[0..contract.thesis_card.linked_position_count],
            .target_exposure_bp = contract.thesis_card.target_exposure_bp,
            .current_exposure_bp = contract.thesis_card.current_exposure_bp,
            .status = contract.thesis_card.status.label(),
            .created_at_ns = contract.thesis_card.created_at_ns,
            .last_checked_at_ns = contract.thesis_card.last_checked_at_ns,
        },
    }, .{});
}

pub fn writeDecisionCardsJson(
    allocator: std.mem.Allocator,
    writer: anytype,
    contract: *const DecisionCardsContract,
) !void {
    const json = try allocDecisionCardsJson(allocator, contract);
    defer allocator.free(json);
    try writer.writeAll(json);
    try writer.writeAll("\n");
}

// ---------------------------------------------------------------------------
// Build functions (T3, T4)
// ---------------------------------------------------------------------------

/// Construct a ThesisCard after paper execution (T3).
pub fn buildThesisCard(
    thesis_id: u64,
    user_text: []const u8,
    basket: *const basket_mod.Basket,
    target_exposure_bp: u32,
    current_exposure_bp: u32,
    linked_position_evidence_hash: u64,
    now_ns: u64,
) BuildThesisCardError!ThesisCard {
    try validateThesisCardInputs(
        thesis_id,
        user_text,
        basket,
        target_exposure_bp,
        current_exposure_bp,
        linked_position_evidence_hash,
        now_ns,
    );

    var card = std.mem.zeroes(ThesisCard);
    card.thesis_id = thesis_id;
    card.basket_id = basket.basket_id;
    card.target_exposure_bp = target_exposure_bp;
    card.current_exposure_bp = current_exposure_bp;
    card.status = .active;
    card.created_at_ns = now_ns;
    card.last_checked_at_ns = now_ns;

    @memcpy(card.user_text[0..user_text.len], user_text);
    card.user_text_len = @intCast(user_text.len);

    for (basket.instruments[0..basket.instrument_count], 0..) |*instr, i| {
        var pos = std.mem.zeroes(LinkedPosition);

        const ticker_len = @as(usize, instr.ticker_len);
        @memcpy(pos.ticker[0..ticker_len], instr.ticker[0..ticker_len]);
        pos.ticker_len = instr.ticker_len;

        const rationale_len = @as(usize, instr.rationale_len);
        @memcpy(pos.rationale[0..rationale_len], instr.rationale[0..rationale_len]);
        pos.rationale_len = instr.rationale_len;

        pos.evidence_hash = linked_position_evidence_hash;
        pos.allocation_cents = instr.allocation_cents;
        card.linked_positions[i] = pos;
    }
    card.linked_position_count = basket.instrument_count;

    return card;
}

// ---------------------------------------------------------------------------
// Validation helpers
// ---------------------------------------------------------------------------

fn validateThesisCardInputs(
    thesis_id: u64,
    user_text: []const u8,
    basket: *const basket_mod.Basket,
    target_exposure_bp: u32,
    current_exposure_bp: u32,
    linked_position_evidence_hash: u64,
    now_ns: u64,
) BuildThesisCardError!void {
    if (thesis_id == 0) return error.ZeroThesisId;
    if (basket.basket_id == 0) return error.ZeroBasketId;
    if (basket.thesis_id == 0 or basket.thesis_id != thesis_id) return error.BasketThesisIdMismatch;
    if (user_text.len == 0) return error.EmptyUserText;
    if (user_text.len > max_user_text_len) return error.UserTextTooLong;
    if (!isSafeText(user_text)) return error.InvalidUserText;
    if (basket.instrument_count == 0) return error.EmptyLinkedPositions;
    if (basket.instrument_count > max_linked_positions) return error.TooManyLinkedPositions;
    if (target_exposure_bp > bp_denom) return error.InvalidTargetExposure;
    if (current_exposure_bp > bp_denom) return error.InvalidCurrentExposure;
    if (linked_position_evidence_hash == 0) return error.MissingEvidenceHash;
    if (now_ns == 0) return error.InvalidTimestamp;
}

fn isSafeText(value: []const u8) bool {
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn makeMinimalBasket(basket_id: u64, thesis_id: u64) basket_mod.Basket {
    var b = std.mem.zeroes(basket_mod.Basket);
    b.basket_id = basket_id;
    b.thesis_id = thesis_id;
    b.account_id = 1001;
    b.target_notional_cents = 200_000;
    b.total_allocated_cents = 200_000;
    return b;
}

fn addInstrument(
    b: *basket_mod.Basket,
    comptime ticker: []const u8,
    comptime rationale: []const u8,
    allocation_cents: i64,
) void {
    const i = b.instrument_count;
    @memcpy(b.instruments[i].ticker[0..ticker.len], ticker);
    b.instruments[i].ticker_len = @intCast(ticker.len);
    @memcpy(b.instruments[i].rationale[0..rationale.len], rationale);
    b.instruments[i].rationale_len = @intCast(rationale.len);
    b.instruments[i].allocation_cents = allocation_cents;
    b.instruments[i].asset_class = .equity;
    b.instruments[i].instrument_type = .etf;
    b.instruments[i].weight_bp = 5000;
    b.instrument_count += 1;
}

fn hashBytes(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

test "buildThesisCard preserves ids and exposure fields" {
    var basket = makeMinimalBasket(0xABC, 0xDEF);
    addInstrument(&basket, "SOXX", "AI semiconductor ETF", 100_000);
    addInstrument(&basket, "NVDA", "GPU leader for AI workloads", 100_000);

    const evidence_hash = hashBytes("evidence.ai.thesis");
    const card = try buildThesisCard(
        0xDEF,
        "Buy AI infra",
        &basket,
        3_100,
        2_200,
        evidence_hash,
        1_000_000,
    );

    try testing.expectEqual(@as(u64, 0xDEF), card.thesis_id);
    try testing.expectEqual(@as(u64, 0xABC), card.basket_id);
    try testing.expectEqual(@as(u32, 3_100), card.target_exposure_bp);
    try testing.expectEqual(@as(u32, 2_200), card.current_exposure_bp);
}

test "buildThesisCard links ticker rationale and evidence" {
    var basket = makeMinimalBasket(10, 20);
    addInstrument(&basket, "SOXX", "AI semiconductor ETF for broad exposure", 100_000);
    addInstrument(&basket, "NVDA", "GPU leader enabling AI model training", 100_000);

    const evidence_hash = hashBytes("evidence.ai.positions");
    const card = try buildThesisCard(
        20,
        "AI infra thesis",
        &basket,
        2_200,
        2_100,
        evidence_hash,
        9_999_888_777,
    );

    try testing.expectEqual(@as(u8, 2), card.linked_position_count);
    try testing.expectEqualStrings("SOXX", card.linked_positions[0].tickerSlice());
    try testing.expectEqualStrings("AI semiconductor ETF for broad exposure", card.linked_positions[0].rationaleSlice());
    try testing.expectEqual(evidence_hash, card.linked_positions[0].evidence_hash);
    try testing.expectEqualStrings("NVDA", card.linked_positions[1].tickerSlice());
    try testing.expectEqual(evidence_hash, card.linked_positions[1].evidence_hash);
}

test "buildThesisCard rejects invalid inputs instead of truncating" {
    var basket = makeMinimalBasket(1, 2);
    addInstrument(&basket, "SOXX", "reason", 100_000);

    try testing.expectError(
        error.EmptyUserText,
        buildThesisCard(2, "", &basket, 1_000, 1_000, hashBytes("evidence"), 1),
    );

    var long_text: [max_user_text_len + 1]u8 = undefined;
    @memset(&long_text, 'x');
    try testing.expectError(
        error.UserTextTooLong,
        buildThesisCard(2, &long_text, &basket, 1_000, 1_000, hashBytes("evidence"), 1),
    );

    try testing.expectError(
        error.BasketThesisIdMismatch,
        buildThesisCard(3, "test", &basket, 1_000, 1_000, hashBytes("evidence"), 1),
    );
    try testing.expectError(
        error.MissingEvidenceHash,
        buildThesisCard(2, "test", &basket, 1_000, 1_000, 0, 1),
    );
    try testing.expectError(
        error.InvalidTimestamp,
        buildThesisCard(2, "test", &basket, 1_000, 1_000, hashBytes("evidence"), 0),
    );
}

test "decision cards store requires a thesis card" {
    var store = DecisionCardsStore{};
    try testing.expectError(error.MissingThesisCard, store.snapshot());

    var basket = makeMinimalBasket(1, 2);
    addInstrument(&basket, "SOXX", "reason", 100_000);
    store.saveThesisCard(try buildThesisCard(2, "test", &basket, 1_000, 900, hashBytes("evidence.ai"), 1));
    const snapshot = try store.snapshot();
    try testing.expectEqual(cards_schema_version, snapshot.schema_version);
}

test "allocDecisionCardsJson exposes the thesis card" {
    var store = DecisionCardsStore{};
    var basket = makeMinimalBasket(0xAA, 0xBB);
    addInstrument(&basket, "SOXX", "ETF rationale", 200_000);
    store.saveThesisCard(try buildThesisCard(0xBB, "Buy AI infra", &basket, 1_500, 1_250, hashBytes("evidence.positions"), 10));

    const snapshot = try store.snapshot();
    const json = try allocDecisionCardsJson(testing.allocator, &snapshot);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"thesis_card\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"ticker\":\"SOXX\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"money_proposal_card\"") == null);
}
