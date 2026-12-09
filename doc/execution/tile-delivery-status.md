# Tile Delivery Status

Architecture, tile inventory, reuse boundaries, topology design, runtime IDs,
and event flow are in
[`doc/knowledge/tile-topology.md`](../knowledge/tile-topology.md).

## Product Boundary

Status: complete for the current boundary.

Tile-relevant facts:

1. `src/app/tickoni/` and `src/tickoni/` exist.
2. The Zig supervisor starts a Tickoni-only topology in dev/test mode.
3. Narrow C ABI declarations exist for selected queue and sandbox primitives.
4. The supervisor runs each tile as its own OS process over Tango
   shared-memory links.
5. The temporary `firedancer -> tickoni` compatibility behavior remains outside
   the product tile topology until the deprecation window in
   [`roadmap/epics/v1.11.md`](../strategy/roadmap/epics/v1.11.md) is complete.

## Current Topology

Status: the financial event spine and agent workflow are stem-migrated.
`tkterm` is a session-stamping stub in the investment workflow; Qt, tool and
adapter behavior, CaseOps API, execution, and evidence remain future work.

`eventSpineProcess()` is the ten-tile synthetic-order process topology,
fully stem-migrated and tested in process integration. Its links use the
`wkinvest` workspace; the order-intent event kind and trading order policy remain specific
to the fixture. The separate `investmentWorkflow()` has `tkterm` in front of `tkgate`,
case, dispatch, and replay links.

Financial event spine:

```text
tkgate -> tkings -> tknorm -> tkdedu -> tkpoly -> tkaudt
tkpoly -> tkport -> tkpoly (exposure query and reply)
tknorm, tkdedu -> tkaudt (rejections)
tkrepl: no link here (no tkcase, no capsule); stops on HALT
all tile metrics -> metric (tkmetr)
all tile diagnostics -> tkdiag
```

This process graph has ten reliable links and seven lossy diagnostic links.
It does not include `tkcase` or `tkdisp`.

Agent workflow (stem-migrated, fixture/replay mode):

```text
tkdisp -> tkagnt -> tkmodl[k]
tkagnt -> tktool -> tkadpt
tkagnt -> tkaudt
tkmodl -> tkaudt
tkpoly -> tkdisp -> tkagnt (full workflow)
tkcase -> tkaudt (case creation and completion records)
tkcase -> tkrepl -> tkaudt (full workflow; replay side-channel: case capsule in, replay result out)
tkagnt -> tktool -> tkaudt, tkadpt -> tkaudt (full workflow; placeholders)
```

The synthetic order fixture (event config, dispatch template and model-request source) lives in
[`src/tickoni/tiles/event_spine/`](../../src/tickoni/tiles/event_spine/).
Agent workflow implementation lives in
[`src/tickoni/tiles/agent/`](../../src/tickoni/tiles/agent/),
[`src/tickoni/tiles/model/`](../../src/tickoni/tiles/model/),
[`src/tickoni/tiles/disp/`](../../src/tickoni/tiles/disp/),
[`src/tickoni/tiles/case/`](../../src/tickoni/tiles/case/),
[`src/tickoni/tiles/tool/`](../../src/tickoni/tiles/tool/), and
[`src/tickoni/tiles/adapter/`](../../src/tickoni/tiles/adapter/).
Replay lives in [`src/tickoni/tiles/replay/`](../../src/tickoni/tiles/replay/).
Supervisor wiring is in
[`src/app/tickoni/supervisor.zig`](../../src/app/tickoni/supervisor.zig) and the
static topology in
[`src/tickoni/runtime/topology.zig`](../../src/tickoni/runtime/topology.zig).

Tile behaviors proven by the current topology:

1. `tkings` owns canonical `TkEvent` framing (dropping and counting what fails), per-source source offsets and ingress backpressure. Its only source is its input link.
2. `tknorm` owns canonical order-intent normalization and malformed-event rejection.
3. `tkdedu` owns idempotency and content-hash duplicate memory.
4. `tkpoly` owns allow, deny, malformed-drop, and duplicate-drop decisions, and the trading order policy it decides them under: it starts with none (every order is denied) and changes it only through an allowed policy update event ([`plans/v2.NN-sXX-tkpoly-policy-crud.md`](plans/v2.NN-sXX-tkpoly-policy-crud.md)).
5. `tkaudt` owns append-only audit ordering and hash chaining.
6. `tkrepl` owns deterministic replay comparison with external effects disabled.
7. `tkmetr` owns runtime metric snapshots.
8. `tkdiag` owns crash, sandbox, audit, and replay diagnostics.
9. `tkdisp` owns event-to-request scheduling (an agent-request event's own request, a order-intent event's template) and terminal-result receipt.
10. `tkagnt` owns bounded agent request dispatch, model-tier routing, result correlation, and audit watermark enforcement.
11. `tkmodl` owns model fixture resolution, governance, and captured-result replay (fixture/replay only; no provider I/O).

The Firedancer-style topology answers for current links are:

| Link | Owner tile | Backing allocation | Mapping mode | Depth / MTU | Reliability | Overrun, restart, shutdown | Metrics and diagnostics |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `tkings -> tknorm` | `tkings` owns framing validation and source offsets and writes the link; `tknorm` owns order-intent normalization and malformed-event rejection. | Tango shared-memory workspace `wkinvest` in `eventSpineProcess()` (per-run name). | Single producer, single consumer; one whole `TkEvent` per fragment (`TK_LINK_SIG_EVENT`). | 64 entries / 512 MTU. | Reliable: `tkings` waits on `tknorm`'s fseq credits, never drops. | Overrun cannot occur; the producer backpressures. Crash-only: no restart inside a run; the supervisor reports a crashed tile. Shutdown follows the run-end control event or CNC HALT. | `tkings` CNC slots 0 (`produced`) and 1 (`ingest_invalid`); diagnostic fragment to `tkdiag`. |
| `tknorm -> tkdedu` | `tknorm` owns the canonical event hash; `tkdedu` owns idempotency and content-hash memory. | Same workspace. | Single producer, single consumer. Only normalized events and the run-end control; a malformed event goes to the rejection link below instead. | 64 entries / 512 MTU. | Reliable. | Backpressure, no drop. Crash-only: no restart inside a run; the supervisor reports a crashed tile. Shutdown follows the run-end control or CNC HALT. | `tknorm` CNC slots 0 (`normalized`) and 1 (`invalid`); diagnostic fragment to `tkdiag`. |
| `tkdedu -> tkpoly` | `tkdedu` owns duplicate decisions; `tkpoly` owns the policy decision. | Same workspace; `tkdedu`'s seen-key memory is tile-local scratch. | Single producer, single consumer. Only first-seen events and the run-end control; a duplicate goes to the rejection link below instead. | 64 entries / 512 MTU. | Reliable. | Backpressure, no drop. Crash-only: no restart inside a run; the supervisor reports a crashed tile. Shutdown follows the run-end control or CNC HALT. | `tkdedu` CNC slot 0 (`duplicates`); diagnostic fragment to `tkdiag`. |
| `tkpoly -> tkaudt` | `tkpoly` owns the policy decision; `tkaudt` owns ordering, chaining and hashing. | Same workspace. | Single producer, single consumer; one policy-decided `TkEvent` per fragment. Audit schema 4 records account value, post-trade ticker exposure, and post-trade sector exposure for concentration decisions. | 64 entries / 512 MTU. | Reliable. | Backpressure, no drop. `tkaudt` holds a future event ordinal upstream until the earlier ordinals arrive on its other event inputs. Crash-only: no restart inside a run; the supervisor reports a crashed tile. | `tkpoly` CNC slots 0 to 4 (allowed, denied, policy updates applied and denied, policy version) and per-currency limit gauges; diagnostic fragment to `tkdiag`. |
| `tkpoly -> tkport`, `tkport -> tkpoly` | `tkpoly` owns the exposure query and concentration decision; `tkport` owns the portfolio answer from fixture accounts. | Same `wkinvest` workspace. | One `TkPortQueryMsg` request and one `TkPortExposureMsg` reply per buy; sells do not query. `tkpoly` waits for the matching reply. | 32 entries / 64 MTU each. | Reliable both ways; backpressure applies. | A missing or mismatched reply fails closed; crash-only restart and CNC HALT shutdown. | `tkport` CNC slots 0 to 2 count answered, unknown and rejected queries; `tkport` also sends a diagnostic fragment to `tkdiag`. |
| `tknorm -> tkaudt`, `tkdedu -> tkaudt` (rejections) | `tknorm` owns malformed-drop decisions and `tkdedu` owns duplicate-drop decisions; `tkaudt` owns ordering, chaining and hashing. Both links are required: each tile fails closed at init without its `tkaudt` link. | Same workspace. | Single producer, single consumer each. A rejected event goes directly to `tkaudt` and skips the later spine tiles. Each producer also sends its run-end control on this link. `tkaudt` merges all event inputs in `tkings` ingress-ordinal order. | 64 entries / 512 MTU. | Reliable. | Backpressure, no drop. `tkaudt` stops the run if an ordinal repeats, the inputs disagree on run-end counts, or the run ends with an ordinal or source-offset gap. Crash-only: no restart inside a run; the supervisor reports a crashed tile. | `tknorm` `invalid`, `tkdedu` `duplicates`, `tkaudt` `audited`. |
| external UI stand-in `-> tkterm` (`investmentWorkflow()`, `minimalWithTermProcess()`) | `tkterm` consumes the harness-published input and owns session stamping; the external producer owns the request envelope. | Per-run Tango shared-memory workspace, joined read-write through the supervisor. | One whole `TkEvent` fragment with `TK_LINK_SIG_EVENT`. | 64 entries / 512 MTU; reliable producer credits. | Backpressure, no overrun. Crash-only, no restart; `tkterm` stops at `event_count` fragments or CNC HALT. | `term_forwarded`, `term_stamped`, `transport_dropped`. |
| `tkterm -> tkgate` (`investmentWorkflow()`, `minimalWithTermProcess()`) | `tkterm` stamps event-level actor fields for user requests; `tkgate` owns wire validation. | Same workspace. | One whole `TkEvent` per fragment. | 64 entries / 512 MTU, reliable. | `tkterm` waits for `tkgate` credits. Crash-only; no return loop. | `tkgate` `api_published`, `api_wire_invalid`. |
| `tkterm -> tkdiag` (`investmentWorkflow()`) | `tkterm` owns its cumulative diagnostic fragment; `tkdiag` aggregates it. | Same workspace. | One diagnostic fragment per processed input. | 64 entries / 128 MTU; lossy. | Latest fragment wins; diagnostic lag never backpressures tkterm. Crash-only, stopped by CNC HALT. | `tkdiag` tiles reporting and fragment counters. |
| external `-> tkgate` (topologies without `tkterm`) | The harness feeds `tkgate` directly. | Same workspace. | Whole `TkEvent` fragments, validated by `tkgate`. | 64 entries / 512 MTU, reliable. | Backpressure, no overrun; `tkgate` stops at its event gate or CNC HALT. | `tkgate` `api_published`, `api_wire_invalid`. |
| `tkgate -> tkings` (product topologies) | `tkgate` writes; `tkings` owns framing validation and `source_offset`, and resets every field a later tile owns. | Same workspace. | Single producer (`tkgate`) writes whole `TkEvent`s unchanged except a filled-in `trace_id`; single consumer reads. | 64 entries / 512 MTU. | Reliable: `tkgate` waits on `tkings`'s credits (fd_stem stops it polling its input), never drops. | Crash-only; `tkings` stops on its event gate or CNC HALT. | `tkings` CNC slots 0 (`produced`) and 1 (`ingest_invalid`). |
| external `-> tkings` (isolation fixtures without `tkgate`) | No producer tile: the link is `rt.link.external_src`, and it is `tkings`'s only source; the integration test harness publishes on it directly (later also `tkrepl` replay). `tkings` owns framing validation and `source_offset`, and resets every field a later tile owns. | Tango shared-memory workspace (per-run name), joined as above. | One whole `TkEvent` per fragment. A fragment of the wrong size, not SOM+EOM, or with an unknown version, kind, source or flag, a replay bit from a non-tkrepl source, or a zero `trace_id` is dropped and counted. | 64 entries / 512 MTU. | Reliable: the producer waits on `tkings`'s fseq credits, never drops. | Crash-only; `tkings` stops on its event gate or CNC HALT. | `tkings` CNC slots 0 (`produced`) and 1 (`ingest_invalid`). |
| `tkmodl -> tkaudt` | `tkmodl` owns the model-call or denial record content; `tkaudt` owns ordering, chaining and hashing. | Same workspace. | `tkmodl` writes `ModelAuditMsg` with `sig` = record type (model_call or denial); `tkaudt` copies it into its next uncommitted slot. | 32 entries / 256 MTU (record is under 256 bytes, asserted in `c_abi/tkmodl.zig`). | Reliable. | As above; `tkmodl` publishes the audit record and the result from one `AFTER_FRAG` commit (`STEM_BURST` 2). | `tkaudt` committed record count and hash chain. |
| `tkagnt -> tkmodl[k]` | `tkagnt` owns dispatch; `tkmodl[k]` owns reassembly, governance and the prompt hash (computed from the bytes it receives). | Same workspace. | Multipart `ModelRequestMsg` + prompt, one stream per request, one request in flight per instance. | 32 fragments / 8192 MTU. | Reliable. | A stream that fails reassembly is dropped whole and counted; no governance, audit or result is produced for it, and the agent's model deadline ends the run in an audited terminal failure. | `tkmodl` `dropped`, `tkagnt` `dispatched`. |
| `tkmodl[k] -> tkagnt` | `tkmodl[k]` owns the result; `tkagnt` owns correlation and interpretation. | Same workspace. | Multipart `ModelResultMsg` + captured response bytes. The audit record is published first, then the result fragments over successive stem iterations; input polling pauses while a result is being sent. | 32 fragments / 8192 MTU. | Reliable. | An unknown, duplicate, stale, wrong-instance or wrong-model result completes nothing and is counted (`mismatched`); a corrupt or incomplete stream ends the run it answered in a transport failure. | `tkagnt` `results`, `mismatched`. |
| `tkagnt -> tkaudt` | `tkagnt` owns the terminal agent record (proposal or denial) and publishes in admission order; `tkaudt` owns ordering and the chain. | Same workspace. | One-fragment `TkAgentAuditMsg`, hashes and attribution only. `tkaudt` holds model records until the agent record for the same ordinal arrives and commits model-then-agent per ordinal. | 32 entries / 512 MTU. | Reliable. | A late, duplicate or out-of-order record is refused and counted, never reordered; held records are bounded at 64. | `tkaudt` `rejected`, `held_*`. |
| `tkaudt` committed-order watermark | `tkaudt` writes (single writer); `tkagnt` reads. | One `fseq` object in the app workspace, created by `topo_build` when both tiles exist. | The last agent ordinal committed, published only after the record is appended and chained (`TK_AUDIT_WATERMARK_NONE`, the 64-bit all-ones value, before the first; not C `ULONG_MAX`, which is only 32-bit on Windows). `tkaudt` stays a sink. | n/a | n/a | `tkagnt` publishes a run's terminal result only once the watermark has reached its ordinal. | Watermark value (shared memory). |
| `tkagnt -> tkdisp` | `tkagnt` owns the terminal result; `tkdisp` (bounded sink) owns receipt. | Same workspace. | One-fragment `TkAgentResultMsg`: outcome, hashes, attribution; no content. | 32 entries / 256 MTU. | Reliable. | Published in admission order after the audit commit; on HALT every accepted request still gets one (completed or failed as shutdown). | `tkdisp` committed result count (scratch accessor). |
|| `tkcase -> tkpoly` (full workflow and `agentProcess(n)`) | `tkcase` owns case scope, `case_id` stamping and forwarding; `tkpoly` owns receipt. | Same workspace as every link of the run. | Each event is stamped with the run's `case_id`, `pipeline_hops` + 1, and otherwise forwarded unchanged to the single consumer (output 0, bound by index and checked against it at init). Malformed and duplicate events are attached and forwarded too: `tkpoly` decides them. | 64 entries / 512 MTU. | Reliable. | A new event stays upstream while the consumer cannot take it; shutdown follows the event count (the event that closes the case), then HALT. A full capsule (more events than the run's event count reserves) is a fatal fault: `tkcase` reports it to `tkdiag` and aborts, never drops. | `tkcase` CNC slot 0 (`forwarded`); scratch accessors for the case scope, capsule and lifecycle count. |
| `tkcase -> tkaudt` (full workflow and `agentProcess(n)`) | `tkcase` owns the case lifecycle record content; `tkaudt` owns ordering, chaining and hashing. | Same workspace. | One-fragment `TkCaseAuditMsg` (`sig` `TK_LINK_SIG_CASE_AUDIT`): `RECORD_CASE_CREATION` when the first event opens the case, `RECORD_CASE_COMPLETION` when the event that exhausts the event count closes it. Both carry the `WireCaseCreationPayload` shape with `basket_id` = `case_id` and zero counts, plus the triggering event's offset and trace and the attached event count. One case per run. | 32 entries / 128 MTU (`TK_CASE_AUDIT_LINK_MTU`; the record is 80 bytes). `tkcase`'s third output, before its diagnostic link. | Reliable: an audit record is never dropped. | `tkaudt` commits the creation record first and holds every other input upstream until it does; it holds the completion record until every event it closes over has its policy and agent records committed, and its event gate waits for the completion. A second creation, a completion before the creation or for another case, and a second completion are refused and counted. | `tkaudt` committed records, `rejected`, case closed (scratch accessors). |
| `tkdisp -> tkagnt` | `tkdisp` owns the request and stamps its run id (event offset + 1), trace id and case id (the event's; tkmodl and tkagnt carry the case id into their audit records); `tkagnt` owns framing rejection, prompt resolution, admission ordinals and routing. | Same workspace. | One fixed `TkAgentRequestMsg` fragment: scope plus `prompt_ref` (hash, length), no prompt bytes. An agent-request event's own request, a order-intent event's dispatch template, or, for an allowed agent tier update event, a `TK_AGENT_REQ_TIER_UPDATE` request naming the new tier (no scope, no prompt). `tkagnt` serves every chat request at its own current tier and ignores the tier a request names; it applies a tier update at admission, with no model call, as one audited run (`agent_tier_change`, or a denial for a tier no instance serves). `tkagnt` resolves the prompt from its content-addressed table (`tkagnt.prompts`); an unknown reference is an audited `DENY_INVALID_REQUEST` (failed scope `prompt_ref`). A fragment of the wrong size or not SOM+EOM admits nothing and is counted. | 32 entries / 512 MTU. | Reliable; a new request is held back (`BEFORE_FRAG` returns -1) while there is no free request slot or run entry, so nothing is dropped. | One request per stem iteration; a full event queue backs events up to `tkcase`; shutdown drains accepted work first. | `tkdisp` requests scheduled; `tkagnt` admitted and `transport_dropped`. |
| `tkagnt -> tktool -> tkadpt`, `tktool -> tkaudt`, `tkadpt -> tkaudt` (full workflow) | `tktool` and `tkadpt` (placeholders) own receipt; no tile publishes on them. | Same workspace. | Declared and bound only: no tool or adapter call and no tool or adapter audit record exists, and `tkaudt` does not audit a fragment that arrives on such an input. | 32 entries / 512 MTU (to `tkaudt`: 256). | Reliable. | Idle. | `tktool` and `tkadpt` consumed counts (scratch accessors; zero in a correct run). |
| `tkaudt` event-ordered chain (full workflow) | `tkaudt` owns the single hash chain; `tkpoly`, `tkmodl` and `tkagnt` own their records' content. | Same workspace. | One chain in event order: for event n, its policy decision record, then its model record (if any), then its agent record (owner decision, 2026-11-19). Every record carries the event's `trace_id` in its header. Policy records arrive in event order and agent runs are admitted in event order, so the n-th of each belong together. A policy record is left queued upstream (`BEFORE_FRAG` -1, nothing dropped) until the agent record of event n-1 is committed; an agent record is committed only after its event's policy record. Where there is no spine chain or no agent runs, records commit on arrival or by ordinal as before. | Event link 64 / 512; agent audit link 32 / 512. | Reliable. | An event whose policy record never reaches `tkaudt` leaves its agent record held (fail closed; crash-only). Shutdown follows the event count: both the agent ordinals and the policy records. | `tkaudt` committed counts, held counts, refusals (scratch accessors). |
| `tkaudt` audit log | `tkaudt` owns append-only sequence and hash chain. | Fixed audit record array in `tkaudt`'s tile-local scratch, capacity `TKAUDT_AUDIT_CAPACITY` (16384). | Only `tkaudt` writes; test and supervisor readers use its scratch accessors after the run. | 16384 records per run. | Reliable; a full chain is a crash condition, never a dropped record. | A full chain stops `tkaudt` with an error, which the supervisor reports as a crash. Crash-only: no restart inside a run; the supervisor reports a crashed tile. Shutdown follows the event gate. | `tkaudt` CNC slot 0 (`audited`), committed count and chain hash. |
| `tkcase -> tkrepl` (full workflow; the replay side-channel) | `tkcase` owns the capsule and its summary; `tkrepl` owns the replay. | Same workspace. | Every event `tkcase` appends to its capsule, as forwarded (`sig` `TK_LINK_SIG_EVENT`), then, after the event that closes the case, one `TkCaseCapsuleMsg` (`sig` `TK_LINK_SIG_CASE_CAPSULE`, `shim/tkrepl_frag.h`): case id, event count, first and last source offset, the closing event's trace, and the capsule hash (`shim/tk_capsule_hash.h`, a SipHash1-3 chain over each event's envelope fields). `tkcase`'s fourth output, before its diagnostic link; only in a topology that has `tkrepl` (`agentProcess(n)` has none). | 64 entries / 512 MTU (`TK_REPL_CAPSULE_LINK_MTU`). | Reliable: `tkcase` waits for `tkrepl`, never drops. | `tkrepl` folds each event into its own observation (count, the first event's case id and every later one checked against it, offsets, capsule hash) and, on the summary, asks the Zig verdict (`tiles/replay/decision.zig`, the `TkReplHooks` function pointer). It refuses a fragment of the wrong sig, size or framing, and anything after its verdict. It has no model, adapter or execution path: external effects are disabled by construction. It stops after its verdict or on CNC HALT. | `tkrepl` observed count, observed hash, rejected, verdict (scratch accessors). |
| `tkrepl -> tkaudt` (full workflow) | `tkrepl` owns the verdict; `tkaudt` owns ordering, chaining and hashing. | Same workspace. | One `TkReplAuditMsg` per run (`sig` `TK_LINK_SIG_REPLAY_AUDIT`): `RECORD_REPLAY_RESULT` with `WireReplayResultPayload` (`capsule_id` = the capsule hash, `divergences`, `first_divergent_seq`: 1-based capsule position, the summary being the last), the case id and the capsule's last offset and trace. The verdict also goes to `tkrepl`'s CNC slots 1 (`replay_match`) and then 0 (`replay_checked`). | 32 entries / 128 MTU (`TK_REPL_AUDIT_LINK_MTU`; the record is 80 bytes). | Reliable. | `tkaudt` holds the input upstream until the case's completion record is committed, so the replay result is the chain's last record, and its event gate waits for it. A result for another case, a second result and a malformed one are refused and counted. | `tkaudt` replay committed (scratch accessor); `tkrepl` CNC slots 0 and 1, which `tkdiag` reads. |
| `tkrepl` (event spine process topology) | `tkrepl` owns replay. | Tile-local scratch only. | No link: `eventSpineProcess()` has no `tkcase`, so there is no capsule to replay. | n/a | n/a | It observes nothing and stops on CNC HALT. This topology produces no replay verdict; replay is wired only in `investmentWorkflow()`. | `tkrepl` CNC slots 0 (`replay_checked`) and 1 (`replay_match`) stay 0. |
| `metric` (`tkmetr`) telemetry | The metric tile owns the Prometheus export (Firedancer's `fd_metric_tile.c`). | Reads every tile's metrics region in the shared workspace. | No link: tiles write their own metrics region and CNC slots; the metric tile reads them. | n/a | Observational. | Stops on CNC HALT. | `/metrics` over HTTP; metric CNC slots 0 (snapshots) and 2 (boot timestamp). |
| `tkdiag` diagnostics | `tkdiag` owns diagnostic aggregation: the latest fragment per pipeline tile, the observation of every tile's process, and the replay result it reads. | The diagnostic links into it (seven in `eventSpineProcess()`, listed below); every tile's metrics region (status, pid, and where it writes OS-level metrics); tkrepl's CNC app slots 0 and 1. | Tiles publish diagnostics; `tkdiag` receives and aggregates them and watches the processes. | One fragment per processed event per producer; `tkdiag` keeps one per input. | Observational; best effort. A tile found dead is counted (and logged) by `tkdiag`; the supervisor still owns crash handling. | `tkdiag` stops on CNC HALT, or once tkrepl publishes `replay_checked` and no fragment waits on any of its inputs, so the run's last fragments are aggregated before it stops. A crashed producer publishes nothing, so its death is seen from its process and its `TILE_STATUS`, not from a fragment. | CNC slots 0 to 4 (tiles that died or reported a fault, tiles that died before they ran, tiles reporting, fragments accepted and rejected) and the `tkdiag` metrics kind at `/metrics`. |
| `tkings`, `tknorm`, `tkdedu`, `tkpoly`, `tkaudt`, `tkgate`, `tkport` `-> tkdiag` (event spine process topology) | Each producer owns its own diagnostic fragment (`shim/tk_diag_fragment.h`: cumulative counters of that tile only); `tkdiag` owns aggregation. | Tango shared-memory workspace `wkinvest`, links appended after the pipeline links so each is its producer's last output. | One fragment per processed event, single producer, single consumer (`tkdiag`). All seven stem tiles use `fd_stem_publish` in `AFTER_FRAG`. | 64 entries / 128-byte fragment. | **Unreliable** (`LinkReliability.lossy`): the consumer is wired unreliable, so a producer never waits on `tkdiag`. | The producer overwrites the oldest fragment; `tkdiag`'s fd_stem counts the overrun and resyncs. Latest-wins is the intended semantics. Crash-only: no restart inside a run. Shutdown is independent of `tkdiag`, which stops on CNC HALT only. | `tkdiag` CNC slots 2 to 4 (tiles reporting, fragments accepted, fragments rejected) and fd_stem link metrics. See [`plans/v2.10-s14-tkdiag-fan-in.md`](plans/v2.10-s14-tkdiag-fan-in.md). |

### Stem Migration Status

The Tickoni tile statuses below cover implemented stems and planned roles (see [`tile-topology.md`](../knowledge/tile-topology.md), "Runtime IDs"). The C shim `.c`/`.h` files live in [`src/tickoni/c_abi/shim/`](../../src/tickoni/c_abi/shim/); the Zig FFI wrappers in [`src/tickoni/c_abi/`](../../src/tickoni/c_abi/); the tile implementations in [`src/tickoni/tiles/`](../../src/tickoni/tiles/).

| Tile | Runtime ID | Stem file | Status | Implementation status |
|---|---|---|---|---|
| `tkings` | ingest_tile | `tk_ingest_stem.c` | Migrated | Validates framing and assigns per-source offsets for events from its one input link (`tkgate` in product topologies, the test harness in isolation fixtures). Processed. |
| `tknorm` | normalize_tile | `tk_normalize_stem.c` | Migrated | Canonical order-intent normalization. Processed. |
| `tkdedu` | dedupe_tile | `tk_dedu_stem.c` | Migrated | Idempotency key + content-hash dedupe. Processed. |
| `tkpoly` | policy_tile | `tk_policy_stem.c` | Migrated | Allow/deny/malformed-drop/duplicate-drop decisions. Holds the trading order policy (one notional limit per supported currency, ticker and sector concentration caps, and one version, in memory only): none at start, so every order is denied until a `policy_admin` `policy_update` event creates one for its currency; update and delete change that currency's limit, and a denied or duplicate update changes nothing. An upstream deny, require_approval, escalate or require_more_evidence is preserved, and an order with a non-positive amount or unsupported currency is denied (SEC-23). It has no configuration and no setter. CNC slots (`tk_cnc_app.h`, 16-slot app region) 0/1 `allowed`/`denied` (orders and agent requests), 2/3 `policy_updates_applied`/`policy_updates_denied`, 4 `policy_version`, 5+ one `policy_limit_cents` per currency (0 while none). Processed. |
| `tkport` | portfolio_tile | `tk_port_stem.c` | Migrated | Fixture-backed account exposure service. Answers `tkpoly` requests over reliable links and reports diagnostics; the real portfolio source is future work. Known gaps for that source: the stub ignores open orders, and an order's sector is the producer's claim, unchecked against its ticker. |
| `tkaudt` | audit_tile | `tk_audit_stem.c` | Migrated | Append-only hash-chain audit. Sink tile. Processed. |
| `tkrepl` | replay_tile | `tk_repl_stem.c` | Migrated (Phase 1) | The replay side-channel: replays the run's case capsule `tkcase` streams it, with external effects disabled, and reports the Zig verdict (`tiles/replay/decision.zig`) to `tkaudt` as the chain's last record (`RECORD_REPLAY_RESULT`) and on CNC slots 0/1. 1-in/1-out where the topology has `tkcase`, otherwise unlinked (stops on HALT). Phase 2 (narrative reconstruction for UC-11: `tkgate` `case_replay`, policy-version swap, counterfactual replay) is not started. The capsule-file verifiers (`verifyAllowedTrade`, etc.) remain test infrastructure. See [`plans/v2.NN-sXX-tkrepl-fd-stem-migration.md`](plans/v2.NN-sXX-tkrepl-fd-stem-migration.md). |
| `metric` | metric_tile | *(delegates to `fd_metric_tile.c`)* | Migrated | Prometheus metrics export. Processed. |
| `tkdisp` | agent_dispatch_tile | `tk_disp_stem.c` | Migrated | Terminal-result sink and event-to-request scheduler. Processed. |
| `tkagnt` | agent_worker_tile | `tk_agent_stem.c` | Migrated | Bounded agent dispatch at its current tier (starting tier from `tkagnt.tier`, changed by allowed agent tier update events), result correlation. Processed. |
| `tkmodl` | model_gateway_tile | `tk_model_stem.c` | Migrated | Fixture/replay only; no provider I/O. Processed. |
| `tkdiag` | diag_tile | `tk_diag_stem.c` | Migrated | Fan-in diagnostics with lossy links. Processed. |
|| `tkcase` | case_router_tile | `tk_case_stem.c` | Migrated | One case per run: the first event opens it under a generated `case_id` (seedable through `TopologySpec.case_rng_seed`), every event is stamped, kept in the case capsule and forwarded to `tkpoly`, and the case's creation and completion are audited to `tkaudt`. See [`plans/v2.NN-s03-tkcase-fd-stem-migration-done.md`](plans/v2.NN-s03-tkcase-fd-stem-migration-done.md). |
| `tktool` | tool_broker_tile | placeholder in `tk_pass_stem.c` | **Needs real stem** | Placeholder: idle bounded consumer. No tool-broker logic. |
| `tkadpt` | adapter_tile | placeholder in `tk_pass_stem.c` | **Needs real stem** | Placeholder: idle bounded consumer. No adapter logic. |
| `tkevid` | evidence_tile | *(none — no stem needed)* | **Not implemented** | Content-addressed evidence blob store. |
| `tkterm` | terminal_tile | `tk_term_stem.c` | Stub | One configured session stamps user requests and forwards to `tkgate`; Qt and result return are future work. |
| `tkgate` | caseops_api_tile | `tk_gate_stem.c` | Migrated (pipeline tile) | Wire-shape validation and trace-id fill-in between the terminal tile and `tkings`; no sockets. CaseOps board queries, evidence reads, approvals and the audit timeline are later stories. |
| `tkexec` | action_executor_tile | *(none — no stem needed)* | **Not implemented** | Approved execution: accounting ledger, payment, trading. Disabled-by-default. |

Two tiles share a placeholder stem (`tk_pass_stem.c`): `tktool`, `tkadpt`. Each needs its own `.c`/`.h` stem with the `tk_get_<tile>_run_*` accessor pattern, a `c_abi/<tile>.zig` FFI module, and a unit-test registration in `build-lib/lanes/unit.zig`.

Two tiles have no stem at all (`tkevid`, `tkexec`) and need full implementation from scratch.

### Cross-Platform Shmem and Workspace Shim (V2.10.S15)

Story V2.10.S15 extended the workspace shim layer to macOS and Windows:

| Platform | Shim file | Shmem backend | Tile launcher | Notes |
| --- | --- | --- | --- | --- |
| Linux | `wksp.c` (POSIX block) | POSIX `shm_open`/`mmap` | `topo_run_platform_linux.c` | Native shmem; `fd_wksp_*` passthrough |
| macOS | `wksp.c` (POSIX block) | POSIX `shm_open`/`mmap` | `topo_run_platform_macos.c` | Darwin `_NSGetExecutablePath`, `pthread_setname_np` |
| Windows | `wksp.c` (Windows block) | Firedancer `CreateFileMapping` | `topo_run_platform_windows.c` | Replaces previous ENOTSUP stubs; `WaitForSingleObject` process poll |
| Fallback | `wksp.c` (no block) | N/A | N/A | Stub returns for test contexts |

The shared header `topo_run_platform_common.h` provides `tk_initialize_logging()` used by all three platform launcher files, eliminating ~33 lines of duplicated logging setup.

Fail-closed: on stub failure the workspace shim returns -1/-2/0/null; the supervisor logs errors and tile boot fails gracefully. This is the expected blocked flow — the shim layer is in place but Firedancer's native shmem backend may still return -ENOTSUP.

Every link keeps these answers current:

1. owner tile
2. workspace or backing allocation
3. producer and consumer mapping mode
4. queue depth and MTU
5. reliable or unreliable behavior
6. overrun, restart, and shutdown behavior
7. queue, drop, latency, and crash metrics

## Execution Readiness Prerequisites

These prerequisites state which runtime guarantees must exist before later tile
classes are meaningful. They are not a product delivery schedule.

Step 1: deterministic financial event spine. **Status: done.**

```text
configured event source
  -> tkings     [migrated]
  -> tknorm     [migrated]
  -> tkdedu     [migrated]
  -> tkpoly     [migrated]
  -> tkaudt     [migrated]

tkcase capsule -> tkrepl     [migrated, Phase 1: capsule replay, verdict to tkaudt] (re-injection into the pipeline with tkexec disabled: not started)
all tile metrics -> metric   [migrated]
all tile diagnostics -> tkdiag [migrated]
```

Note: `tkrepl` runs as an fd_stem tile process. Where the topology has `tkcase` (the full workflow), `tkcase` closing the case is its trigger: `tkcase` streams it the case capsule, `tkrepl` replays it against `tkcase`'s summary through the Zig verdict, and `tkaudt` commits the replay result as the chain's last record. Re-injecting a capsule's events into `tkings` (`tkrepl_tkings` in `architecture.md`) and the UC-11 narrative path through `tkgate` are not wired. The capsule-file verifiers (`verifyAllowedTrade`, etc.) remain test infrastructure.

Step 2: deterministic case and evidence scope. **Status: not started.**

```text
tkcase     [migrated]           → case scope, case_id, capsule, lifecycle audit (one case per run)
tkevid     [not implemented]   → content-addressed evidence store
all boundary events -> tkaudt  [migrated — audit chain already exists]
```

Step 3: bounded agent, model, tool, and adapter integration. **Status: agent+model done; tool+adapter placeholder.**

```text
tkdisp -> tkagnt -> tkmodl     [all migrated]
tkagnt -> tktool -> tkadpt     [placeholders: need real stems]
```

Step 4: operator API and approved execution boundary. **Status: not started.**

```text
tkgate      [pipeline stem]     → terminal tile -> tkgate -> tkings; CaseOps board, evidence, approvals, audit timeline not started
tkexec     [not implemented]   → approved privileged execution (disabled-by-default)
```

## Stem Callback Contract Conformance

The fd_stem callback contract is stated in
[`contribution/tickoni.md`](contribution/tickoni.md) ("fd_stem Callback
Contract") and restated at the top of `src/tickoni/c_abi/shim/stem_helpers.h`:
`DURING_FRAG` stages, `AFTER_FRAG` commits and publishes, `AFTER_CREDIT` is
only for fragment-independent work, and `STEM_BURST` equals the maximum
publishes per stem iteration.

| Tile | Shape | State | Note |
|---|---|---|---|
| `tkings` | 0-in or 1-in, 1-out (+ optional diagnostic link) | Conforms (producer-only exception without an input) | The topology shape decides what it ingests. With no input (synthetic source) it is the only producer-only stem tile: `BEFORE_CREDIT` only stages the next order (`syntheticOrderIntent`, installed by the Zig child), because `fd_stem` runs it before the reliable output's credit check; `AFTER_CREDIT` publishes one fragment (`STEM_BURST` 1), then the counter and the lossy diagnostic fragment, and sets exhaustion only after the final publish. With one input (only an externally produced one, `rt.link.external_src`; the registry's `.ingest` cardinality) it is a forwarder: `DURING_FRAG` stages, `AFTER_FRAG` publishes the fragment unchanged and counts a message at EOM; no diagnostic fragment. A zero event count leaves the tile idle until CNC HALT. It carries no test code: the test-build crash and stuck faults are the shared stem liveness path (`stk_cnc_liveness`, installed from the LaunchSpec for any stem tile). See [`plans/v2.10-s15-tkings-fd-stem-migration.md`](plans/v2.10-s15-tkings-fd-stem-migration.md) and [`plans/v2.NN-tkings-test-build-cleanup.md`](plans/v2.NN-tkings-test-build-cleanup.md). |
| `tkterm` | 1-in, 1-out (plus optional lossy diagnostic link) | Conforms | Stages a whole `TkEvent` in `DURING_FRAG`; in `AFTER_FRAG` stamps the configured session on user request kinds, forwards to `tkgate`, and counts shape drops. Stops at `event_count` fragments or CNC HALT. |
| `tkgate` | 1-in, 1-out (plus an optional lossy diagnostic link to `tkdiag`, always its last output) | Conforms | `DURING_FRAG` copies and judges the copy (`tkgate_wire_ok`); `AFTER_FRAG` fills in an absent trace id (the RNG draw is a state change, so it is not in `DURING_FRAG`), publishes to `tkings` (`STEM_BURST` 1) and writes its two counters. |
| `tknorm` | 1-in, 1-out (+ optional diagnostic link) | Conforms | Publishes in `AFTER_FRAG` only, the diagnostic fragment after the pipeline publish (`STEM_BURST` stays 1: the unreliable diagnostic link draws no credit). |
| `tkdedu` | 1-in, 1-out (+ optional diagnostic link) | Conforms | Publishes in `AFTER_FRAG` only, the diagnostic fragment after the pipeline publish (`STEM_BURST` stays 1). |
| `tkaudt` | 1-in, 0-out (+ optional diagnostic link) | Conforms | `DURING_FRAG` builds the record into the next, still-uncommitted ring slot; `AFTER_FRAG` stamps `seq`/`prev_hash`, hashes, and advances the chain and `audit_count`. Sink: no pipeline publish; its only publish is the optional diagnostic fragment, last in `AFTER_FRAG`. See [`plans/v2.NN-sXX-tkaudt-stem-contract.md`](plans/v2.NN-sXX-tkaudt-stem-contract.md). With an agent input it also orders the chain (see the event-ordered chain row); in a topology with an order spine and agent runs its `BEFORE_FRAG` holds the next order record back until the previous agent record is committed. |
| `tkmodl` | 1-in, 2-out (plus an optional lossy diagnostic link to `tkdiag`, always its last output) | Conforms (fixture/replay only) | `DURING_FRAG` stages a multipart fragment; `AFTER_FRAG` feeds the reassembler and, on a complete verified request, governs it (chat and embedding allowlists, vector width), resolves the fixture and its captured content, publishes the audit record and the first result fragments (`STEM_BURST` 5); `AFTER_CREDIT` sends the rest and stops polling input while a result is in flight. Per-instance config binds `(kind_id, tier)`. No provider I/O is reachable. Up to 11 instances; runs in `agentProcess(n)` and in the 14-tile investment workflow. |
| `tkagnt` (active agent worker) | 1+N in, N+2 out (plus an optional lossy diagnostic link to `tkdiag`, always its last output) | Conforms | Admits requests (`BEFORE_FRAG` backpressure), asks the Zig-owned hooks (`decision.zig`) for routing and result interpretation, dispatches to the tkmodl instance serving the named tier, correlates results by ordinal, instance and model, and publishes only in `AFTER_CREDIT`: terminal results (after the audit watermark), audit records (admission order) and request fragments (`STEM_BURST` 4). One request, one dispatch, one result; no cascade. Drains on HALT. |
|| `tkdisp` (terminal-result sink or scheduler) | sink: 1-in, 0-out; scheduler: 2-in, 1-out (plus an optional lossy diagnostic link to `tkdiag`, always its last output) | Conforms | Sink (agent topology): bounded consumer of `tkagnt`'s terminal-result link; stages and validates in `DURING_FRAG`, appends to a fixed ring in `AFTER_FRAG`; no decisions, no publish. Scheduler (full workflow, when `tkpoly` feeds it): `BEFORE_FRAG` leaves an event upstream while its 64-entry queue is full; `AFTER_FRAG` queues the event's source offset or appends a result; `AFTER_CREDIT` sends the next request's fragments (`STEM_BURST` 4) from the run's dispatch template, with only the run id taken from the event. No dispatch policy. |
|| `tkcase` (case router) | 1-in, 2-out (`tkpoly`, `tkaudt`, plus optional `tkrepl` and an optional lossy diagnostic link to `tkdiag`, always its last output) | Conforms | `shim/tk_case_stem.c`. `DURING_FRAG` validates (sig, size, chunk range) and stages a copy of the event; `AFTER_FRAG` opens the case on the first event (the `case_id` draw advances the RNG, so it is not in `DURING_FRAG`), stamps the event, appends it to the capsule, publishes the creation record, the event to `tkpoly`, and, when the topology has `tkrepl`, also publishes to `tkrepl`. On the last event, publishes the completion record (`STEM_BURST` 2: a one-event run publishes both lifecycle records in one iteration), then the counter and the diagnostic fragment, and applies the event gate. |
| `tktool`, `tkadpt` (placeholders) | 1-in 2-out, 1-in 1-out | Conforms | One stem implementation (`shim/tk_pass_stem.c`): `DURING_FRAG` validates and stages, `AFTER_FRAG` counts. Idle bounded consumers that stop on HALT; they never publish. No tool or adapter logic. |
| `tkdiag` (diagnostics and fan-in collector) | N-in (one unreliable diagnostic link per diagnostic producer: the spine tiles `tkings`, `tknorm`, `tkdedu`, `tkpoly`, `tkaudt` and the runtime tiles `tkgate`, `tkcase`, `tkdisp`, `tkagnt`, `tkmodl`, `tkport`, `tkterm`; at most `TKDIAG_MAX_INPUTS` = 16), 0-out | Conforms | One stem implementation (`shim/tk_diag_stem.c`), modelled on Firedancer's diag tile. `BEFORE_CREDIT` (every 100 ms, never sleeping) reads each tile's OS process statistics through the portable `shim/tk_os_stats.h` (one implementation per OS) into that tile's metrics region, applies the liveness rule (process gone while `TILE_STATUS` is not "shutdown": a crash, logged once) and reads tkrepl's CNC for the replay result. `DURING_FRAG` bounds-checks the chunk and size and stages a copy of the fragment; `AFTER_FRAG` offers it to the aggregation (`tkdiag_agg_accept` in `shim/tk_diag_fragment.h`: shape, sender identity bound from the topology, strictly increasing `seq`). `METRICS_WRITE` publishes the `tkdiag` metrics kind; CNC slots 0 to 4 for the supervisor. No publish (`STEM_BURST` 1, `out_cnt` 0), no `AFTER_CREDIT`, no socket: the metric tile serves its metrics. Plus the shared `DURING_HOUSEKEEPING` heartbeat. Fails closed on an output link, a reliable input, an input whose producer is not a diagnostic producer, or two inputs of one producer type (so a topology wired to tkdiag carries at most one instance of each producer, e.g. one tkmodl); producer type codes are `TK_DIAG_TYPE_*` 1 to 12, append-only; with no input links it still observes the tiles. `SHOULD_SHUTDOWN` is CNC HALT, or tkrepl's `replay_checked` once its inputs are drained: no input's mcache holds a fragment at the next sequence number tkdiag expects (`tkdiag_input_pending` in `shim/tk_diag_fragment.h`). `/proc` descriptors are opened in `privileged_init` and listed in `populate_allowed_fds`; no seccomp policy yet. See [`plans/v2.10-s14-tkdiag-fan-in.md`](plans/v2.10-s14-tkdiag-fan-in.md). |
| `tkmetr` | 0-in, 0-out | Conforms (liveness only) | Delegates to `fd_metric_tile.c`; Tickoni authors no fragment callbacks for it. The file is also linked into the native Firedancer binaries, so liveness is a NULL-by-default hook, `fd_metric_ctx_t.liveness`, that `shim/tk_metric_tile.c` sets to `stk_cnc_liveness`; native Firedancer leaves it NULL and is unchanged. It runs its stem loop under `__stem-run` and participates in the supervisor's staleness checks. |

Every stem tile above (all twelve `tk_*_stem.c` files) and the metric tile advance the CNC heartbeat,
and moves the CNC `BOOT -> RUN` on its first loop iteration, from
`STEM_CALLBACK_DURING_HOUSEKEEPING` (`stk_cnc_liveness` in
`shim/stem_helpers.h`), so the supervisor classifies a wedged or stopped stem
tile `.stale` when its heartbeat stops. See [`knowledge/tile-orchestration.md`](../knowledge/tile-orchestration.md),
"Health And Lifecycle", for the clock, units and the staleness budget.

Under the approved park/wake design
([`plans/stem-idle-park-wake.md`](plans/stem-idle-park-wake.md), 2026-12-07),
every link's consumer is woken by its producer: a producer that publishes into
a link bumps the wake word of every parked consumer of that link — the
destination tile, and `metric` when the topology has one, because it observes
every channel — so an idle topology delivers the first event after a quiet
spell in microseconds instead of waiting for a timer. Each tile's wake object
carries park, rung and timeout counters, and those counters are part of each
tile's health evidence next to the CNC heartbeat: an idle tile that stops
parking, or that parks without ever waking, is visible from its counters the
way a stopped heartbeat is. The supervisor's `signalHalt` wakes every tile
after setting HALT, so a fully parked topology shuts down at once. The design,
the per-OS wake mechanics and the owner decisions D1–D5 are in the plan; the
idle behaviour itself is documented in
[`knowledge/tile-orchestration.md`](../knowledge/tile-orchestration.md),
"Deviation: Park/Wake Instead of Pure Spin".

The Tickoni-authored stem tiles follow the same test/FFI pattern (see
[`contribution/tickoni.md`](contribution/tickoni.md), "Stem Tile Test And FFI
Pattern"): the identical `tk_get_<tile>_run_*` accessor set in the tile's
`.c`/`.h`, a `c_abi/<tile>.zig` FFI module (`c_abi/audit.zig` for tkaudt),
and a unit-test registration in `build-lib/lanes/unit.zig`. No Zig struct
mirrors a C struct.

Forward-looking plans written before the contract still prescribe publishing
in `AFTER_CREDIT` and must not be followed verbatim for the publish point:
`plans/v2.10-s14-fd-stem-migration.md`, `plans/v2.22-s5-fd-stem-migration.md`,
`plans/v2.10-s14-tkrepl-capsule-io.md`, and the story
`doc/strategy/roadmap/stories/v2.10-s14.md`. The contract wins; those
documents need a product-owned pass before `tkpoly` or `tkrepl`
are migrated. `plans/v2.10-s14-tkdiag-fan-in.md` had the same defect and was
given that pass before it was implemented: its "Resolved Design" section
supersedes its code sketches (publish in `AFTER_FRAG`, an unreliable link, a
128-byte fragment). `tkings` uses `fd_stem` for its synthetic order source under the S15
producer-only exception (it stages in `BEFORE_CREDIT` and publishes in
`AFTER_CREDIT`), and forwards an externally produced input in `AFTER_FRAG`. No tile
has a generic process callback any more; the registry has no launch mode or
test-source override.

## Tile Synchronization Debt

Once the new product topology is canonical:

1. Remove validator tile registrations from the Tickoni product binary.
2. Remove Tickoni-only changes from upstream-owned Firedancer files where the
   new app makes them unnecessary.
3. Delete Agave and Frankendancer code: `src/app/fdctl/`, `src/app/fddev/`, and
   `src/discoh/`.
4. Delete full Firedancer validator applications after the compatibility window:
   `src/app/firedancer/` and `src/app/firedancer-dev/`.
5. Delete Solana-only tile implementations from `src/disco/` and `src/discof/`,
   including consensus, TPU, shred, repair, replay, PoH, snapshot, validator
   RPC, validator GUI, bundle, and validator telemetry code.
6. Delete Solana runtime roots such as `src/choreo/`, `src/flamenco/`,
   `src/funk/`, `src/groove/`, `src/vinyl/`, and `src/wiredancer/` once no
   retained Tickoni substrate depends on them.
7. Keep only the dependency-proven substrate used by Tickoni, primarily
   `src/tango/`, selected `src/util/` code, and narrow wrappers around any
   retained topology, sandbox, metrics, or networking primitives.

Do not keep merging the complete Firedancer tree into the pruned product
branch. A whole-tree merge would turn upstream edits to intentionally deleted
files into modify/delete conflicts. Keep an unmodified Firedancer mirror branch
or external reference and selectively import reviewed substrate changes into
the retained Tickoni boundary.

## Completion Gate

The topology has the right shape when:

1. The canonical `tickoni` binary starts no Solana validator tiles.
2. Every Tickoni tile has a `tk*` runtime ID and a Tickoni-owned source path.
3. Agent workers have no direct shell or unrestricted network access.
4. Model access is isolated behind `tkmodl`.
5. Tool use is isolated behind `tktool` and converted into finance-native
   adapter or proposal requests before reaching signed `tkadpt` instances.
6. Financial capabilities enforce destination allowlists, amount/exposure
   limits, frequency limits, and approval state according to
   [`capabilities.md`](../strategy/capabilities.md).
7. Privileged accounting ledger posting, money movement, crypto transfer, and
   trading order placement are isolated behind disabled-by-default `tkexec`.
8. Every material event, denial, model call, adapter call, proposal, approval,
   destination/limit/frequency check, and external result is appended through
   `tkaudt`.
9. Replay can execute with external mutation disabled and report divergence.
10. Queue depth and backpressure are visible through `tkmetr`.
11. The validator mirror can be synchronized without editing Tickoni product
    tiles.
