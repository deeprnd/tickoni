const std = @import("std");
const rt = @import("runtime");
const adapter = @import("adapter");
const audit = @import("audit");
const investment_fixture = @import("investment_fixture");
const investment_audit = @import("investment_audit");
const model = @import("model");
const replay = @import("replay");
const thesis = @import("thesis");
const support = @import("investment_support");
const tkagnt = @import("tkagnt");
const tkcase = @import("tkcase");
const tkdisp = @import("tkdisp");
const tkpoly = @import("tkpoly");

/// Resolve a repo-relative path (starting with "src/") against the
/// executable's location by walking up the tree to find the repo root
/// (a directory whose child is "src/").  Caller must free the returned
/// slice.
fn resolveFixturePath(allocator: std.mem.Allocator, path: []const u8, io: std.Io) ![]u8 {
    if (std.mem.startsWith(u8, path, "src/")) {
        const exe_dir = try std.process.executableDirPathAlloc(io, allocator);
        defer allocator.free(exe_dir);
        var current: []const u8 = std.fs.path.dirname(exe_dir) orelse return error.InvalidPath;

        var repo_root_path: ?[]u8 = null;
        errdefer {
            if (repo_root_path) |rp| allocator.free(rp);
        }

        var depth: usize = 0;
        while (depth < 20) : (depth += 1) {
            var p: [1024]u8 = undefined;
            const path_str = try std.fmt.bufPrint(&p, "{s}/src", .{current});
            const exists = blk: {
                std.Io.Dir.access(std.Io.Dir.cwd(), io, path_str, .{}) catch break :blk false;
                break :blk true;
            };
            if (exists) {
                repo_root_path = try allocator.dupe(u8, current);
                break;
            }
            const next = std.fs.path.dirname(current);
            if (next == null) break;
            current = next.?;
        }

        const root = repo_root_path orelse return error.InvalidPath;
        const resolved = try allocator.alloc(u8, root.len + 1 + path.len);
        @memcpy(resolved[0..root.len], root);
        resolved[root.len] = '/';
        @memcpy(resolved[root.len + 1 ..], path);
        allocator.free(root);
        return resolved;
    }
    return allocator.dupe(u8, path);
}

test "investment_replay_integration: succeeds with fixture substitutions and no live effects" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const input = support.operationsThesisInput();
    const thesis_id = thesis.computeThesisInputHash(input);
    const intent = try thesis.normalize(input);
    const basket = try tkpoly.buildBasket(intent, thesis_id);
    try std.testing.expect(support.basketRejects(&basket, "SOXL"));
    try std.testing.expect(support.basketRejects(&basket, "BULZ"));

    const run_id = tkcase.deriveSyntheticRunId(thesis_id);
    const work_item = tkdisp.dispatchInvestmentRun(run_id, input.account_id, input.target_notional_cents);

    var model_backend_impl = model.FixtureBackend{};
    var model_backend = model_backend_impl.asBackend();
    var adapter_backend_impl = adapter.FixtureBackend{};
    var adapter_backend = adapter_backend_impl.asBackend();
    const agent_result = try tkagnt.runInvestmentAgent(
        allocator,
        work_item,
        &basket,
        &model_backend,
        &adapter_backend,
        support.policy_max_notional_per_order_cents,
        support.expected_ticket_id,
    );
    defer agent_result.deinit(allocator);

    const execution = agent_result.paper_result orelse return error.TestUnexpectedResult;

    const allowed_result = try investment_fixture.runAllowedTradeScenario(allocator, std.testing.io, input);
    const replay_result = allowed_result.replay_result;
    try std.testing.expect(replay_result.external_effects_disabled);
    try std.testing.expect(replay_result.replay_match);
    try std.testing.expectEqual(@as(u64, 0), replay_result.divergence_count);
    try std.testing.expectEqualStrings("", replay_result.first_divergent_field);
    try std.testing.expectEqual(@as(u64, 0), replay_result.first_divergent_seq);

    const audit_chain = investment_audit.buildAllowedTradeChain(
        run_id,
        "ops_reviewer",
        "trading_control",
        &input,
        &basket,
        &agent_result.quote_snapshot,
        agent_result.affordability,
        &agent_result.model_response,
        &agent_result.ticket,
        &execution,
        &allowed_result.drift_contract,
        &replay_result,
    );
    try std.testing.expectEqual(investment_audit.allowed_trade_event_count, audit_chain.slice().len);
    try std.testing.expectEqual(audit.RecordType.source_event, std.meta.activeTag(audit_chain.events[0].payload));
    try std.testing.expectEqual(audit.RecordType.deduplication, std.meta.activeTag(audit_chain.events[2].payload));
    try std.testing.expectEqual(audit.RecordType.case_creation, std.meta.activeTag(audit_chain.events[3].payload));
    try std.testing.expectEqual(audit.RecordType.proposal, std.meta.activeTag(audit_chain.events[11].payload));
    try std.testing.expectEqual(audit.RecordType.approval_required, std.meta.activeTag(audit_chain.events[12].payload));
    try std.testing.expectEqual(audit.RecordType.replay_result, std.meta.activeTag(audit_chain.events[14].payload));
    const model_envelope_id = audit_chain.events[5].header.capability_envelope_id;
    try std.testing.expect(model_envelope_id != 0);
    try std.testing.expectEqual(model_envelope_id, audit_chain.events[8].header.capability_envelope_id);
    for (audit_chain.events, 0..) |event, i| {
        if (i == 5 or i == 8) continue;
        try std.testing.expectEqual(@as(u64, 0), event.header.capability_envelope_id);
    }
    try std.testing.expectEqual(run_id, audit_chain.events[0].header.run_id);
    try std.testing.expectEqual(@as(u64, 0), audit_chain.events[0].header.prev_hash);
    for (audit_chain.events[1..], 1..) |event, i| {
        try std.testing.expectEqual(audit_chain.events[i - 1].header.record_hash, event.header.prev_hash);
    }
    try std.testing.expectEqual(@as(u64, 0), audit_chain.events[14].payload.replay_result.divergences);
    try std.testing.expectEqual(@as(u64, 0), audit_chain.events[14].payload.replay_result.first_divergent_seq);
}

test "investment_replay_integration: allowed trade audit chain hashes are real and deterministic" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const input = support.operationsThesisInput();
    const thesis_id = thesis.computeThesisInputHash(input);
    const intent = try thesis.normalize(input);
    const basket = try tkpoly.buildBasket(intent, thesis_id);

    const run_id = tkcase.deriveSyntheticRunId(thesis_id);
    const work_item = tkdisp.dispatchInvestmentRun(run_id, input.account_id, input.target_notional_cents);

    var model_backend_impl = model.FixtureBackend{};
    var model_backend = model_backend_impl.asBackend();
    var adapter_backend_impl = adapter.FixtureBackend{};
    var adapter_backend = adapter_backend_impl.asBackend();
    const agent_result = try tkagnt.runInvestmentAgent(
        allocator,
        work_item,
        &basket,
        &model_backend,
        &adapter_backend,
        support.policy_max_notional_per_order_cents,
        support.expected_ticket_id,
    );
    defer agent_result.deinit(allocator);
    const execution = agent_result.paper_result orelse return error.TestUnexpectedResult;

    const allowed_result = try investment_fixture.runAllowedTradeScenario(allocator, std.testing.io, input);
    const no_divergence = allowed_result.replay_result;
    const chain = investment_audit.buildAllowedTradeChain(
        run_id,
        "ops_reviewer",
        "trading_control",
        &input,
        &basket,
        &agent_result.quote_snapshot,
        agent_result.affordability,
        &agent_result.model_response,
        &agent_result.ticket,
        &execution,
        &allowed_result.drift_contract,
        &no_divergence,
    );

    // Every record_hash must be a real computed value, not an unset zero.
    for (chain.events) |event| {
        try std.testing.expect(event.header.record_hash != 0);
        try std.testing.expectEqual(run_id, event.header.run_id);
    }

    // Tile ID at each sequence position must match the owning tile.
    const expected_tile_ids = [_][]const u8{
        rt.tile_ids.tkings.slice(), rt.tile_ids.tknorm.slice(), rt.tile_ids.tkdedu.slice(), rt.tile_ids.tkcase.slice(), rt.tile_ids.tkpoly.slice(),
        rt.tile_ids.tkmodl.slice(), rt.tile_ids.tkadpt.slice(), rt.tile_ids.tkadpt.slice(), rt.tile_ids.tkagnt.slice(), rt.tile_ids.tkadpt.slice(),
        rt.tile_ids.tkpoly.slice(), rt.tile_ids.tkagnt.slice(), rt.tile_ids.tkpoly.slice(), rt.tile_ids.tkagnt.slice(), rt.tile_ids.tkrepl.slice(),
    };
    for (chain.events, expected_tile_ids) |event, expected| {
        try std.testing.expectEqualStrings(expected, std.mem.sliceTo(&event.header.tile_id, 0));
    }

    // Key payload hash fields must carry real content (non-zero).
    try std.testing.expect(chain.events[0].payload.source_event.raw_hash != 0);
    try std.testing.expect(chain.events[1].payload.normalization.normalized_hash != 0);
    try std.testing.expect(chain.events[2].payload.deduplication.idempotency_key != 0);
    try std.testing.expect(chain.events[3].payload.case_creation.basket_id != 0);
    try std.testing.expect(chain.events[5].payload.model_call.response_hash != 0);
    try std.testing.expect(chain.events[6].payload.financial_adapter_call.response_hash != 0);
    try std.testing.expect(chain.events[7].payload.financial_adapter_call.response_hash != 0);
    try std.testing.expect(chain.events[8].payload.proposal.proposal_hash != 0);
    try std.testing.expect(chain.events[9].payload.financial_adapter_call.response_hash != 0);
    try std.testing.expect(chain.events[10].payload.policy_decision.source_event_hash != 0);
    try std.testing.expect(chain.events[11].payload.proposal.proposal_hash != 0);
    try std.testing.expect(chain.events[12].payload.approval_required.proposal_hash != 0);
    try std.testing.expect(chain.events[13].payload.proposal.proposal_hash != 0);
    try std.testing.expect(chain.events[14].payload.replay_result.capsule_id != 0);

    // The chain is deterministic: identical inputs must produce identical record_hash values.
    const chain2 = investment_audit.buildAllowedTradeChain(
        run_id,
        "ops_reviewer",
        "trading_control",
        &input,
        &basket,
        &agent_result.quote_snapshot,
        agent_result.affordability,
        &agent_result.model_response,
        &agent_result.ticket,
        &execution,
        &allowed_result.drift_contract,
        &no_divergence,
    );
    for (chain.events, chain2.events) |e1, e2| {
        try std.testing.expectEqual(e1.header.record_hash, e2.header.record_hash);
    }
}

test "investment_replay_integration: tamper detection reports first divergent hash and sequence" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const input = support.operationsThesisInput();
    const thesis_id = thesis.computeThesisInputHash(input);
    const intent = try thesis.normalize(input);
    const basket = try tkpoly.buildBasket(intent, thesis_id);

    const run_id = tkcase.deriveSyntheticRunId(thesis_id);
    const work_item = tkdisp.dispatchInvestmentRun(run_id, input.account_id, input.target_notional_cents);

    var model_backend_impl = model.FixtureBackend{};
    var model_backend = model_backend_impl.asBackend();
    var adapter_backend_impl = adapter.FixtureBackend{};
    var adapter_backend = adapter_backend_impl.asBackend();
    const agent_result = try tkagnt.runInvestmentAgent(
        allocator,
        work_item,
        &basket,
        &model_backend,
        &adapter_backend,
        support.policy_max_notional_per_order_cents,
        support.expected_ticket_id,
    );
    defer agent_result.deinit(allocator);

    const execution = agent_result.paper_result orelse return error.TestUnexpectedResult;

    const allowed_result = try investment_fixture.runAllowedTradeScenario(allocator, std.testing.io, input);
    const replay_result = try replay.verifyAllowedTradeWithCapsulePath(
        allocator,
        std.testing.io,
        support.tampered_replay_capsule_path,
        &model_backend,
        &adapter_backend,
        &basket,
        &agent_result.ticket,
        &allowed_result.drift_contract,
    );
    try std.testing.expect(replay_result.external_effects_disabled);
    try std.testing.expect(!replay_result.replay_match);
    try std.testing.expectEqual(@as(u64, 1), replay_result.divergence_count);
    try std.testing.expectEqualStrings("adapter_response_hash", replay_result.first_divergent_field);
    try std.testing.expectEqual(@as(u64, 7), replay_result.first_divergent_seq);

    const audit_chain = investment_audit.buildAllowedTradeChain(
        run_id,
        "ops_reviewer",
        "trading_control",
        &input,
        &basket,
        &agent_result.quote_snapshot,
        agent_result.affordability,
        &agent_result.model_response,
        &agent_result.ticket,
        &execution,
        &allowed_result.drift_contract,
        &replay_result,
    );
    try std.testing.expectEqual(@as(u64, 1), audit_chain.events[14].payload.replay_result.divergences);
    try std.testing.expectEqual(@as(u64, 7), audit_chain.events[14].payload.replay_result.first_divergent_seq);
}

test "investment_replay_integration: the allowed-trade audit chain matches its committed JSONL fixture" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const input = support.operationsThesisInput();
    const thesis_id = thesis.computeThesisInputHash(input);
    const intent = try thesis.normalize(input);
    const basket = try tkpoly.buildBasket(intent, thesis_id);
    const run_id = tkcase.deriveSyntheticRunId(thesis_id);
    const work_item = tkdisp.dispatchInvestmentRun(run_id, input.account_id, input.target_notional_cents);
    var model_backend_impl = model.FixtureBackend{};
    var model_backend = model_backend_impl.asBackend();
    var adapter_backend_impl = adapter.FixtureBackend{};
    var adapter_backend = adapter_backend_impl.asBackend();
    const agent_result = try tkagnt.runInvestmentAgent(
        allocator,
        work_item,
        &basket,
        &model_backend,
        &adapter_backend,
        support.policy_max_notional_per_order_cents,
        support.expected_ticket_id,
    );
    defer agent_result.deinit(allocator);
    const execution = agent_result.paper_result orelse return error.TestUnexpectedResult;
    const allowed_result = try investment_fixture.runAllowedTradeScenario(allocator, std.testing.io, input);
    const no_divergence = allowed_result.replay_result;
    const chain = investment_audit.buildAllowedTradeChain(
        run_id,
        "ops_reviewer",
        "trading_control",
        &input,
        &basket,
        &agent_result.quote_snapshot,
        agent_result.affordability,
        &agent_result.model_response,
        &agent_result.ticket,
        &execution,
        &allowed_result.drift_contract,
        &no_divergence,
    );

    var generated: std.Io.Writer.Allocating = .init(allocator);
    defer generated.deinit();
    for (chain.events) |event| try audit.formatJsonLine(event, &generated.writer);

    // The committed fixture is compared, never silently rewritten: with the
    // release identity in the record hash, a rewrite on every run would hide
    // drift (release-identity-and-manifest-story.md, M5).
    const path = "src/tickoni/test/fixtures/investment/scenarios/fixture_audit_allowed_2000.jsonl";
    if (rt.test_build.gen_fixtures) {
        const file = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{ .truncate = true });
        defer std.Io.File.close(file, std.testing.io);
        try file.writePositionalAll(std.testing.io, generated.written(), 0);
        return;
    }
    const committed = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(64 * 1024));
    defer allocator.free(committed);
    std.testing.expectEqualStrings(committed, generated.written()) catch |err| {
        std.debug.print("{s} differs from the generated chain; review the change and run `just gen-audit-fixtures`\n", .{path});
        return err;
    };
}

test "investment_replay_integration: audit jsonl hash chain is consistent" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const input = support.operationsThesisInput();
    const thesis_id = thesis.computeThesisInputHash(input);
    const run_id = tkcase.deriveSyntheticRunId(thesis_id);

    const path = "src/tickoni/test/fixtures/investment/scenarios/fixture_audit_allowed_2000.jsonl";
    const resolved = resolveFixturePath(allocator, path, std.testing.io) catch |err| return switch (err) {
        error.InvalidPath => return error.SkipZigTest,
        else => return err,
    };
    defer allocator.free(resolved);

    const raw = std.Io.Dir.cwd().readFileAlloc(std.testing.io, resolved, allocator, .limited(16 * 1024)) catch |err| return switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer allocator.free(raw);

    const AuditLine = struct { run_id: u64, tile_id: []const u8, prev_hash: u64, record_hash: u64 };

    const expected_tile_ids = [_][]const u8{
        rt.tile_ids.tkings.slice(), rt.tile_ids.tknorm.slice(), rt.tile_ids.tkdedu.slice(), rt.tile_ids.tkcase.slice(), rt.tile_ids.tkpoly.slice(),
        rt.tile_ids.tkmodl.slice(), rt.tile_ids.tkadpt.slice(), rt.tile_ids.tkadpt.slice(), rt.tile_ids.tkagnt.slice(), rt.tile_ids.tkadpt.slice(),
        rt.tile_ids.tkpoly.slice(), rt.tile_ids.tkagnt.slice(), rt.tile_ids.tkpoly.slice(), rt.tile_ids.tkagnt.slice(), rt.tile_ids.tkrepl.slice(),
    };

    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    var idx: usize = 0;
    var prev_record_hash: u64 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(AuditLine, allocator, line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqual(run_id, parsed.value.run_id);
        try std.testing.expectEqual(prev_record_hash, parsed.value.prev_hash);
        try std.testing.expectEqualStrings(expected_tile_ids[idx], parsed.value.tile_id);
        prev_record_hash = parsed.value.record_hash;
        idx += 1;
    }
    try std.testing.expectEqual(investment_audit.allowed_trade_event_count, idx);
}
