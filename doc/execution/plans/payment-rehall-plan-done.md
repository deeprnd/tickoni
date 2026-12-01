# Plan: Event Spine, Order Intent, GICS Taxonomy, And Portfolio Tile

**Status (2026-12-01): committed and verified on Linux x86_64; plan open
pending cross-platform CI.** The plan began as a narrow rename of the runnable payment-named
topology. User decisions widened it: the synthetic event is an investment
order intent; orders carry a GICS classification; `tkpoly` enforces
concentration limits through `tkport`; and workspaces are renamed. A later
correction removed the unused payment drift
schemas and APIs and all payment records from the investment fixtures. Local
unit, tile, process, domain, system, and performance lanes pass; the e2e target
is currently a no-op. Cross-platform CI remains outstanding. See
[Progress](#progress) and [Handoff: Outstanding Work](#handoff-outstanding-work).

The work is committed on `story/process-fn-removal` in twelve commits,
`e94bc0b2b` through `be02d5f35`, and is not yet pushed. Original Part 1 plan text (narrow rename,
stage-label inventory, risk register) is in this file's git history; the
stage-label review it referenced is closed in
[runtime-stage-cleanup-done.md](runtime-stage-cleanup-done.md).

## Why The Scope Grew

The narrow rename needed a classification of every `payment` name. That work
showed the "payment" event is not a payment:

- `TK_EVENT_KIND_PAYMENT = 1` carries only `amount_cents`, `account_id`,
  `currency`, and `malformed`: no beneficiary, rail, or direction. `tkpoly`
  compares the amount with a per-currency limit. It is a synthetic stimulus
  for ingest, normalize, dedupe, policy, and audit.
- It is not an investment order either: it has no side or instrument. The
  investment workflow's integration runs send `agent_request` events; `tkdisp`
  converts a payment event into an agent request only through its template.
- The buy/sell order exists only off the wire, in
  [trade_ticket.zig](../../../src/tickoni/schema/consumer_money/trade_ticket.zig)
  (`Side {buy, sell}`, notional and buying-power limits). The investment audit
  fixtures label the USD 2,000 ETF scenario's approval and proposal
  `payment_retry.propose`, the wrong capability.
- Its envelope claims the payments domain (`PAYMENT_EXCEPTION_INVESTIGATOR`,
  `TK_WORKFLOW_PAYMENT_EXCEPTION`, `payment_retry.propose`,
  `TK_CAPENV_SCOPE_PAYMENT`, policy version `"payment.vN"`), while the trading
  vocabulary already exists on the wire and in
  [capabilities.md](../../strategy/capabilities.md).
- `tkpay0`, `tkinv0`, `metric`, and `metric_in` are Firedancer `fd_wksp` names
  that read like tile ids.
- [classification.zig](../../../src/tickoni/schema/classification/classification.zig)
  named itself the single source of sector and industry codes but held a
  partial sector list and non-GICS industries (`robotics_and_ai`, `gold`,
  `sovereign_debt`, and others), and fixtures built classification references
  from hand-typed taxonomy strings.

## Decision Log

The decisions below were resolved on 2026-12-01. The adopted defaults are
recorded under Resolved Questions.

**Later correction (2026-12-01):** Payment stories have not been
implemented. The unused payment drift schemas and APIs, payment-only impact
fields, and payment records in the investment fixtures are removed. The
investment fixtures now describe only trading, thesis, and rebalance flows.
Wire role and workflow numbers formerly assigned to payment stay reserved so
old bytes cannot be silently reinterpreted.

| # | Decision |
| --- | --- |
| D1 | Rename the formerly nine-tile runnable topology to `eventSpineProcess()`; adding `tkport` (D7) makes the current topology ten tiles. No external Zig callers are known. |
| D2 | The payment event is replaced by an investment order intent, `TK_EVENT_KIND_ORDER_INTENT` (`TkEventOrderIntent`, `body.order_intent`), with side, an 8-byte ticker, and GICS sector and industry codes in its body. The wire version is bumped; hashes change; fixtures are regenerated. |
| D3 | Its envelope uses the trading vocabulary: role `trading_ops_reviewer`, workflow `trading_control`, capability `trading_order.propose`. Payment role and workflow codes stay reserved on the wire (append-only) for the planned payments domain (V11.28). Payment drift schemas and APIs are removed; future payment product vocabulary in strategy docs remains future-facing. |
| D4 | Concentration rule: a buy may not take one ticker above 5% or one sector above 20% of the account's total value. Buys only, post-trade; sells always pass. |
| D5 | The 5% and 20% values are policy parameters set by an allowed policy update (`policy_admin`), audited and versioned, not constants. |
| D6 | Orders carry a sector and an industry from the user's GICS list (11 sectors, 71 industries). A `multi_sector` code (sector and industry) covers broad funds: exempt from the sector cap, still subject to the ticker cap. See Q1 for the later ETF statement. |
| D7 | A new fd_stem tile, `tkport`, holds the portfolio. For now it is a stub serving compiled-in fixture accounts built from `portfolio.zig`. |
| D8 | `tkpoly` queries `tkport` over a request link and waits for the reply on a response link (side query, not inline stamping). |
| D9 | Every topology with `tkpoly` also has `tkport`; `tkpoly` refuses to start without it. |
| D10 | Workspaces take a `wk` prefix: `tkpay0` and `tkinv0` both become `wkinvest`; `metric` and `metric_in` become `wkmetric` and `wkmetric_in`. |
| D11 | The GICS taxonomy has one source of truth, a C header read by Zig, and replaces the non-GICS catalog industries. The user's remap: `robotics_and_ai` -> semiconductors, `gold` -> metals and mining. |
| D12 | No code or fixture hard-codes a sector or industry string. Classification references are built from the taxonomy enums (`industry == .semiconductors`, not a string compare). |
| D13 | ETFs have no sector or industry; ETF classification tests are removed rather than rewritten. See Q1 for scope. |
| D14 | The new kind takes value 5; value 1 is retired and never reused, so a v3 artifact cannot be read as an order. `TK_EVENT_WIRE_VERSION` 3 -> 4; `tkings` rejects v3. |
| D15 | The policy-decision audit payload records the inputs to the concentration decision (account value, post-trade ticker and sector exposure) so it is reconstructable from audit alone. This is an audit schema change (approved, Q3). |
| D16 | Remove unimplemented payment drift schemas and APIs, payment-only impact fields, and payment records from the investment fixtures. Keep retired wire numbers reserved. |

## Scope

In scope:

- Topology and workspace naming (D1, D10).
- Order intent wire contract, validation, hash, envelope, and policy (D2 to
  D5, D14, D15).
- GICS taxonomy, its Zig mirror, and the classification, catalog, thesis, and
  basket schemas that consume it (D6, D11 to D13).
- `tkport` tile, its links in every `tkpoly` topology, and the `tkpoly`
  concentration check (D7 to D9).
- Test harness, synthetic stream, audit fixtures, current docs, and removal of unused payment drift schemas and APIs (D16).

Out of scope:

- Future payment capabilities in strategy docs and the M6/M8/M11 roadmap
  conflict, which stays routed to the product owner. These are future stories,
  not implemented payment behavior.
- A real portfolio source for `tkport`: the stub is the deliverable.
- Themes (`ai_infrastructure`, `semiconductors`, `gold`, and others): a
  product taxonomy separate from GICS, unchanged unless decided otherwise
  (Q6).
- Side, venue, or restricted-instrument policy rules beyond D4 and D5.

## Design

### Taxonomy

- [tk_gics.h](../../../src/tickoni/c_abi/shim/tk_gics.h) holds
  `TK_GICS_SECTOR_LIST` (12 entries: 11 GICS sectors plus `multi_sector`) and
  `TK_GICS_INDUSTRY_LIST` (72 entries: 71 industries plus `multi_sector`).
  Each industry names its one parent sector and a canonical id. Codes are
  one-byte, dense from 1, append-only; 0 fails closed. Inline helpers:
  `tk_gics_sector_valid`, `tk_gics_industry_valid`,
  `tk_gics_industry_sector`, `tk_gics_sector_id`, `tk_gics_industry_id`.
- Canonical ids are the snake-case GICS names. Thirteen names over 31 bytes
  are shortened (Q7): `diversified_telecom_services`, `internet_direct_retail`,
  `textiles_apparel_luxury_goods`, `consumer_staples_distribution`,
  `health_care_equipment_supplies`, `health_care_providers_services`,
  `trading_companies_distributors`, `commercial_services_supplies`,
  `technology_hardware`, `electronic_equipment`, `semiconductors`,
  `real_estate_management`, `independent_power_renewables`.
- [gics.zig](../../../src/tickoni/schema/gics/gics.zig) mirrors both lists as
  `Sector` and `Industry` enums (tag = canonical id, value = C constant), with
  a comptime completeness check and C parity tests, as `currency.zig` does for
  `tk_currency.h`.
- `classification.zig` generates `known_sector_codes` and
  `known_industry_codes` from `gics` (less `multi_sector`) and provides
  `sectorRef(.x)` and `industryRef(.x)`. Taxonomy ids and versions come from
  `gics`. Only negative tests that feed malformed or unknown input keep raw
  strings.

### Catalog, Thesis, And Basket

- Catalog entries take enum lists: `sectors(&.{.information_technology})`,
  `industries(&.{.semiconductors})`.
- Industry remap: semiconductors and `robotics_and_ai` -> `semiconductors`;
  `systems_software`, `cloud_software`, `cybersecurity` -> `software`;
  `internet_retail` -> `internet_direct_retail`; `cloud_platforms` ->
  `it_services`; `chemicals` -> `chemicals`; `gold` -> `metals_and_mining`;
  `sovereign_debt` -> none.
- ETFs carry no sector and no industry (D13). Tests asserting an ETF's
  classification are removed. A sector or industry filter therefore rejects
  every ETF (Q2).
- Industry-filter tests use MSFT (`software`, in the `ai_infrastructure`
  theme) as the instrument outside `semiconductors`.

### Order Intent Wire

| Field | Type | Owner and rule |
| --- | --- | --- |
| `notional_cents` | i64 | Producer; > 0. |
| `account_id` | u32 | Producer. |
| `currency` | u8 | Producer; `tk_currency_valid`. |
| `side` | u8 | Producer; `TK_ORDER_SIDE_BUY = 1`, `SELL = 2`. |
| `sector` | u8 | Producer; `tk_gics_sector_valid`. |
| `industry` | u8 | Producer; valid, and its parent is `sector`. |
| `ticker` | [8]u8 | Producer; 1 to 8 bytes of `A-Z0-9.-`, NUL-padded, nothing after the first NUL. |
| `malformed` | u8 | Producer's framing verdict, honored by `tknorm`. |
| `policy_version` | u32 | `tkpoly`; zeroed by `tkings`, excluded from the hash. |
| `failed_scope`, `account_value_cents`, `ticker_exposure_cents`, `sector_exposure_cents` | policy stamp | `tkpoly`; zeroed by `tkings`, excluded from the source hash and recorded by `tkaudt`. |

- `TkEvent` keeps its size; the order body is 64 bytes within the existing union.
- `tknorm`: any field failure is a malformed drop on its rejection link. Hash
  order: kind, `idempotency_key`, `account_id`, `notional_cents`, `currency`, `side`,
  `sector`, `industry`, the 8 ticker bytes. `stableEventHash` and its parity
  test follow.
- `tkdedu` is unchanged.
- Envelope: capability `trading_order.propose`, scope kind
  `TK_CAPENV_SCOPE_ORDER = 4` encoding `account_id, currency, side, sector,
  industry, ticker, notional_cents`. Scope kind 1 is retired. Scope kinds are
  append-only; the envelope encoding version is 2 because the scope changed.
- `tkdisp`'s dispatch template applies to an order intent.

### Policy

- Policy per currency: `max_order_notional_cents` (the former limit),
  `max_ticker_bps`, `max_sector_bps` (1 to 10000). Policy updates keep create,
  update, delete, and the `policy_admin` rule; the update body grows the two
  bps fields within its existing 24 bytes. Policy version string `"trading_order.vN"`.
- Per order: the notional check first; then, for a buy, the `tkport` query.
  Deny when `(ticker holding + this run's earlier allowed buys of the ticker
  + notional) * 10000 > account value * max_ticker_bps`; the same for the
  sector unless it is `multi_sector`; or when `tkport` answers `present = 0`.
  Sells skip the query.
- Failed scope dimensions: `notional_per_order`, `ticker_concentration`,
  `sector_concentration`, `portfolio_exposure`.
- Audit (D15): the policy-decision payload adds `account_value_cents`,
  `ticker_exposure_cents`, `sector_exposure_cents`, and records the sector id
  in `classification_code` under `gics_sector` 2025.

### tkport

- fd_stem tile: one request input from `tkpoly`, one response output to
  `tkpoly`, a lossy diagnostic link to `tkdiag`, CNC heartbeat in
  housekeeping, and CNC counters (queries answered, unknown accounts).
- Request `(account, currency, ticker, sector)`; response: `present`, account
  total value including cash, current ticker holding, current sector holding,
  all in the request currency. An unknown account or another currency
  answers `present = 0`.
- `tkpoly` holds one order in flight: its input stops (`BEFORE_FRAG` returns
  -1) until the reply arrives, so nothing is dropped. A reply that does not
  match the in-flight request is refused and counted.
- Stub data: deterministic accounts from the `portfolio.zig` fixtures. A
  holding's sector comes from its catalog entry; an ETF holding counts toward
  no sector (Q1). The stub is a Zig hook table the C tile calls (Q4).
- Links: `tkpoly -> tkport` and `tkport -> tkpoly`, reliable, depth 32, in
  every `tkpoly` topology (`eventSpineProcess()`, `investmentWorkflow()`,
  `agentProcess(n)`, `minimalWithPolyProcess()`), plus its diagnostic link
  where the topology has `tkdiag`. Registry cardinality, `tile_ids`, tile
  registry, CNC slots, diagnostic producer type, and `tile-topology.md` gain
  the new tile.

### Naming

- `src/tickoni/tiles/payment_pipeline/` -> `src/tickoni/tiles/event_spine/`;
  `synthetic_payments.zig` -> `synthetic_orders.zig`; `PaymentPipelineConfig`
  -> `OrderStreamConfig`; `RawPayment` -> `RawOrderIntent`; harness
  `paymentEvent`/`startPaymentRun` -> order-intent names; coverage entry
  `test-payment-pipeline` -> `test-event-spine`.
- The synthetic stream keeps its offsets: offset 7 exceeds the notional limit;
  duplicate and malformed injection are unchanged. Side, ticker, sector, and
  industry are deterministic functions of the offset.

## Progress

Phases 4 and 5 landed together: without `tkport`, every buy would be denied,
so the integration lanes could not pass on phase 4 alone.

| Phase | Work | Verify | Status (2026-12-01, Linux x86_64 local) |
| --- | --- | --- | --- |
| 1 | Topology rename (D1); stale link table in tile-delivery-status rewritten for the process topology, including the `tknorm`/`tkdedu -> tkaudt` rejection links. | Unit, infra, domain lanes; format and lint; audit/replay fixtures unchanged. | Done. |
| 2 | Workspace rename (D10) in source. | Unit and infra lanes. | Done; unit and infra passed (one known `process_topology` flake, rerun passed). Workspace docs were updated in phase 7. |
| 3 | Taxonomy (D6, D11 to D13): header, `gics` module and `test-gics`, generated classification lists, typed refs, catalog remap, thesis/basket/policy fixtures, ETF reclassification. | `test-gics` parity; thesis, catalog, basket, policy unit tests. | Done. Unit and domain lanes passed before phase 4 began. |
| 4 | Order intent wire, `tknorm` validation and hash, trading envelope, policy-update fields, naming changes, harness. | Validation, hash parity, v3 and kind-1 rejection; unit and infra lanes. | Done; unit, tile, and process lanes pass. |
| 5 | `tkport` tile and links; `tkpoly` query, concentration rule, audit fields. | Formula boundaries; process integration through `eventSpineProcess()` and `investmentWorkflow()`. | Done; unit, tile, process, domain, system, and perf lanes pass. |
| 6 | Remove payment drift code and investment payment records; regenerate audit fixtures with `just gen-audit-fixtures` and review the diff. | Domain and replay lanes. | Done; audit schema 4, 12 records, no payment records; domain and replay checks pass. |
| 7 | Docs and grep gates. | Format, lint, spell, all local lanes; cross-platform CI. | Local work done: format, lint, proto, YAML, spell, CLI, all active local lanes, and stale-reference grep pass. The spell gate first failed on `wkinvest` and `wkmetric`; both were added to `.cspell.json`. Cross-platform CI outstanding. |

### What Landed

Committed in `e94bc0b2b..be02d5f35`. New files:

- `src/tickoni/c_abi/shim/tk_gics.h`: GICS sector and industry lists (one
  source of truth), validators, parent lookup, canonical ids.
- `src/tickoni/schema/gics/gics.zig`: `Sector` and `Industry` enums mirroring
  the header, with completeness and parity tests (`test-gics`).
- `src/tickoni/c_abi/shim/tk_port_wire.h`: `TkPortQueryMsg`,
  `TkPortExposureMsg`, `TkPortHooks`, `tk_port_exposure_ok`.
- `src/tickoni/c_abi/shim/tk_port_stem.c` and
  `src/tickoni/c_abi/topo_run/tk_port_stem.h`: the `tkport` fd_stem tile.
- `src/tickoni/c_abi/tkport.zig`: Zig wrapper and unit tests
  (`test-tkport-identity`).
- `src/tickoni/tiles/portfolio/stub.zig`: the stub's exposure hook over the
  `portfolio.zig` fixture accounts (`test-portfolio-stub`).
- `src/tickoni/tiles/event_spine/` (moved with `git mv` from
  `tiles/payment_pipeline/`); `synthetic_payments.zig` is now
  `synthetic_orders.zig`.

Main edits: `tk_event_wire.h`, `tk_event_framing.h`, `tk_normalize_stem.c`,
`tk_policy_stem.c`, `tk_ingest_stem.c`, `tk_audit_stem.c`,
`tk_capability_envelope.h`, `audit_schema.h`, `audit_consts.h`,
`tk_cnc_app.h`, `tk_diag_fragment.h`, `tk_tiles.c`, `stem_helpers.h`,
`topologies.zig`, `tile_registry.zig`, `supervisor.zig`, `tile_handoff.zig`,
`tile_ids.zig`, `classification.zig`, `catalog.zig`, `basket.zig`,
`envelope.zig`, the `c_abi` wrappers, `build-lib/**`, the harness and tests.

### Implementation Notes And Deviations From The Design

These details are in the code and the design sections above.

- **Envelope encoding version is 2**: the header requires a new
  encoding version for any encoding change, and the policy scope gained two
  fields. The known-answer vectors in `envelope.zig` were recomputed with an
  independent SipHash-1-3 encoder that first reproduced all three old vectors
  under the old parameters.
- **Audit schema version is 4.** It lives in three places that must change
  together: `AUDIT_SCHEMA_VERSION` (`audit_schema.h`, with a static assert
  naming the other two), `AUDIT_HASH_K1` (`audit_consts.h`, which re-keys
  every record and envelope hash) and `audit_schema_version_value`
  (`build-lib/mod/modules.zig`, read by `--version`).
- **The order hash starts with the kind byte**, like the agent-request and
  policy-update hashes, then the fields in the order listed above.
- **The order body is 64 bytes.** After the producer's fields, tkpoly stamps
  `failed_scope` (`TK_ORDER_SCOPE_*`), `account_value_cents`,
  `ticker_exposure_cents` and `sector_exposure_cents`. `tkings` zeroes them
  and `tknorm` leaves them out of the hash. `tkaudt` turns them into the
  record's `failed_scope_dim` name, the sector id under `gics_sector` 2025 in
  `classification_code`, and the three new payload fields.
- **The policy-update body was re-laid out** (still 24 bytes):
  `max_order_notional_cents`, `applied_version`, `op`, `currency`, `result`,
  `max_ticker_bps`, `max_sector_bps`. The retired role byte is gone.
  `tknorm` requires both caps in 1..10000 on create and update and 0 on
  delete.
- **Failed scope names:** `policy` (no policy for the currency, or an
  unsupported currency), `notional_per_order`, `portfolio_exposure`,
  `ticker_concentration`, `sector_concentration`.
- **Sells skip `tkport`** and record no exposure (all three fields 0).
- **tkpoly's run-buy table** holds 1024 slots (ticker and sector per account
  and currency). A buy that needs a new slot when it is full is denied
  `portfolio_exposure`.
- **tkpoly forwards the run-end to `tkport`** as an empty query under
  `TK_LINK_SIG_RUN_END`; `tkport` is event-gated and stops on it.
- **`tkport`'s registry entry is last** (after `tkgate`), so the registry tests'
  positional helpers keep their indices; `tile_ids.all` has 18 entries;
  `TK_DIAG_TYPE_PORTFOLIO = 11`; CNC slots 0 to 2 are answered, unknown and
  rejected.
- **The synthetic stream** trades only account 2001 (`cash_rich`, USD 50,000)
  across 8 instruments in 4 sectors plus a `multi_sector` fund; every
  fourth order is a sell. A unit test proves no cap is reached in 1,000
  events. The harness's default policy is 100,000 cents per order, 500 bps
  per ticker, 2,000 bps per sector.
- **`sectorAllowed` fails closed** for an entry with no sector (every ETF),
  per Q2. `classification.sectorRef`/`industryRef` force comptime evaluation:
  `canonicalId`'s `@compileError` branches otherwise fire in runtime test
  bodies.
- **The unit lane's run-series cap** (`build-lib/lib/shims.zig`) is 96 (was
  80).
- **`c_abi` re-exports `gics`**, and `capability.investment_capability` now
  aliases `order_capability` from the C define, so there is no second copy of
  the string.
- **Investment consumer schemas are version 2.** `cards.zig` and `drift.zig`
  contain only thesis/rebalance data, and `impact.zig` contains only trade
  impact. The replay capsule is version 2 with no payment update. The audit
  fixture has 12 records after the three payment-only records were removed.

## Handoff: Outstanding Work

The local unit, tile, process, domain, system, and performance lanes pass. The
`just test-e2e-tk` target succeeds but is a placeholder. The audit fixture was
regenerated with `just gen-audit-fixtures`; its 15 records became 12 after
removing the payment-only policy, approval, and proposal records. Audit schema
and hash changes follow version 4, and the policy payload adds account value,
ticker exposure, and sector exposure. The investment replay capsules use schema
2 and contain no payment update. The Zig stub still uses fixture portfolios.

1. Run cross-platform CI for Windows and macOS, especially the new C overflow
   builtins. Do not infer cross-platform success from Linux x86_64 tests.

Open follow-ups, not blockers, recorded in the `tkport` row of
[tile-delivery-status.md](../tile-delivery-status.md):

- The `tkport` stub ignores open orders (for example `technology_heavy`'s
  pending NVDA buy); a real portfolio source decides whether committed
  notional counts toward exposure.
- The sector of an order is the producer's claim. The stub classifies
  holdings from the catalog, but nothing checks that an order's sector
  matches its ticker; a real portfolio source should own ticker
  classification (Risk Register).

## Resolved Questions (2026-12-01)

| # | Question | Resolution |
| --- | --- | --- |
| Q1 | ETFs vs `multi_sector` | User: catalog ETFs carry no sector or industry; an ETF order on the wire uses `multi_sector` for both (ticker cap only); `tkport` counts an ETF holding toward no sector. Only tests asserting an ETF's sector or industry are removed. |
| Q2 | Basket filters and ETFs | User: a sector or industry filter rejects every unclassified ETF; tests expecting otherwise are updated. |
| Q3 | Audit payload (D15) | User: approved. |
| Q4 | `tkport` stub mechanism | User: a Zig hook table the C tile calls, like `TkReplHooks`. |
| Q5 | Run-local accumulation | Proposed default adopted when the user asked to continue: `tkpoly` adds this run's earlier allowed buys. |
| Q6 | Themes | Proposed default adopted: unchanged. |
| Q7 | Shortened industry ids | Proposed default adopted: as listed under Taxonomy. |
| Q8 | User list wording | Used as given. |
| Q9 | Kind value and policy-version string (D14) | Proposed default adopted: value 5, 1 retired, `"trading_order.vN"`. |

## Acceptance Criteria

- The runnable topology and every workspace are named for what they are;
  no `tk`-prefixed name denotes anything but a tile.
- The spine carries an order intent whose every field is validated by
  `tknorm`, hashed deterministically, and enveloped under
  `trading_order.propose`; a v3 event or kind 1 is rejected.
- `tkpoly` allows or denies buys by notional, ticker, and sector limits taken
  from its versioned policy and from `tkport`, and every input to that
  decision is in the audit record.
- `tkport` is an fd_stem tile present in every `tkpoly` topology, with its
  link answers documented in tile-delivery-status.
- One GICS taxonomy source; no hand-typed sector or industry string outside
  negative tests.
- Audit fixtures change only as the review in phase 6 explains; replay
  verdicts still match.
- Payment role and workflow codes remain reserved; unimplemented payment drift
  schemas and APIs are gone. Future payment stories remain future-facing.

## Risk Register

| Risk | Control |
| --- | --- |
| Wire change leaves hand-built hashes or `ev.version` checks stale | Grep `expectedSourceHash`, tknorm hash tests, runtime hash, and `ev.version` before the integration lanes. |
| Audit fixtures drift unreviewed | Regenerate only with `just gen-audit-fixtures` and review the diff line by line. |
| `tkpoly` stalls waiting for `tkport` | One order in flight with backpressure; a mismatched reply is refused and counted; crash-only if `tkport` dies, observed by the supervisor and `tkdiag`. |
| Producer mislabels a ticker's sector to evade the sector cap | Out of scope for the stub; record as a follow-up: the portfolio source, not the order, should own ticker classification. |
| Taxonomy drift between C and Zig | Comptime completeness checks plus parity tests in `test-gics`. |
| Catalog remap changes basket results | Thesis, basket, and policy unit tests updated with explicit expectations; Q1 and Q2 answered first. |
