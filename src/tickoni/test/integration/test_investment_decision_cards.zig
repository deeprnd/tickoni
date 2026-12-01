const investment_fixture = @import("investment_fixture");
const support = @import("investment_support");
const std = @import("std");

test "investment_decision_cards_integration: allowed fixture exposes decision cards and drift contract" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const result = try investment_fixture.runAllowedTradeScenario(std.testing.allocator, std.testing.io, support.operationsThesisInput());

    try std.testing.expectEqual(result.basket.basket_id, result.decision_cards.thesis_card.basket_id);
    try std.testing.expect(result.decision_cards.thesis_card.linked_position_count > 0);
    try std.testing.expect(result.decision_cards.thesis_card.linked_positions[0].evidence_hash != 0);
    try std.testing.expect(result.drift_contract.thesis_drift.has_drift);
    try std.testing.expect(result.drift_contract.rebalance_suggestion.requires_user_action);

    const json = try investment_fixture.allocAllowedTradeInterfaceJson(std.testing.allocator, &result);
    defer std.testing.allocator.free(json);

    const ContractWire = struct {
        schema_version: u16,
        decision_cards: struct {
            thesis_card: struct {
                linked_positions: []const struct {
                    ticker: []const u8,
                    rationale: []const u8,
                    evidence_hash: u64,
                    allocation_cents: i64,
                },
                current_exposure_bp: u32,
            },
        },
        drift_contract: struct {
            rebalance_suggestion: struct {
                status: []const u8,
                requires_user_action: bool,
                adjustments: []const struct {
                    ticker: []const u8,
                    direction: []const u8,
                    current_weight_bp: u32,
                    target_weight_bp: u32,
                },
            },
        },
        replay_summary: struct {
            replay_match: bool,
            external_effects_disabled: bool,
        },
    };

    const parsed = try std.json.parseFromSlice(ContractWire, std.testing.allocator, json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqual(@as(u16, 2), parsed.value.schema_version);
    try std.testing.expectEqual(@as(usize, result.decision_cards.thesis_card.linked_position_count), parsed.value.decision_cards.thesis_card.linked_positions.len);
    try std.testing.expectEqualStrings("proposed", parsed.value.drift_contract.rebalance_suggestion.status);
    try std.testing.expect(parsed.value.drift_contract.rebalance_suggestion.adjustments.len > 0);
    try std.testing.expect(parsed.value.replay_summary.replay_match);
    try std.testing.expect(parsed.value.replay_summary.external_effects_disabled);
}
