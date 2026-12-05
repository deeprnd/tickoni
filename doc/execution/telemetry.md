# Telemetry

Tickoni's operational runtime runs one process per tile. This document
covers its shared-memory CNC counters, the `metric` tile's Prometheus scrape
endpoint, and `tkdiag` diagnostics. Telemetry must expose failures without
changing the event/audit correctness path or leaking sensitive evidence.
SF AV C++, NASA JPL, and MISRA C++ are safety-review guidance here, not
C++ compliance claims for this Zig/C runtime.

## Current Interfaces

| Interface | Scope |
| --- | --- |
| Tile CNC application counters | Each tile owns its counters; `Supervisor.snapshotProcessMetrics()` aggregates them and `snapshotProcessMetricsForTile()` reads one tile before shutdown |
| `metric` tile | HTTP `/metrics` on the configured port (default `7999`); Firedancer-format tile, link, and observer metrics |
| `tkdiag` tile | Collects diagnostic fragments and process status; publishes counters in its CNC region and aggregate metrics through the metric tile |

The metric tile reuses Firedancer's substrate under `src/disco/metrics/`.
The `/metrics` endpoint exists only while the process-mode topology is
running; it does not itself send metrics outbound. The metric tile binds to
`127.0.0.1` (loopback only, `topob.c`), so other hosts cannot reach it. A
remote scraper needs an explicit local forwarder under your own access
control. The supervisor CLI prints only a
subset of CNC counters, not every series available at `/metrics`.
For commands and limitations, see [Observability](observability.md).

## Implementation Locations

Tickoni telemetry lives in:

- `src/app/tickoni/tile_registry.zig` (CNC counter mapping)
- `src/app/tickoni/supervisor.zig` (process supervision and snapshots)
- `src/app/tickoni/main.zig` (CLI reporting)
- `src/tickoni/c_abi/shim/tk_metric_tile.c` (metric tile)
- `src/tickoni/c_abi/shim/tk_diag_stem.c` (diagnostic tile)
- `src/tickoni/c_abi/shim/tk_diag_fragment.h` (diagnostic fragment layout,
  producer contract and tkdiag's aggregation rules)
- `src/tickoni/c_abi/shim/stem_diag.h` (producer side: how a stem tile
  publishes its fragment)
- `src/disco/metrics/metrics.xml` (`<tile name="tkdiag">`: the `tkdiag_*`
  series the metric tile serves)

Firedancer metrics infrastructure lives in:

- `src/disco/metrics/`

Architecture and expected tile ownership are documented in:

- `doc/knowledge/architecture.md`
- `doc/knowledge/tile-topology.md`
- `doc/execution/tile-delivery-status.md`

## Process-Per-Tile Counters

`Supervisor.ProcessMetricSnapshot` reads the tile CNC regions while the
process topology is running. `tile_registry.zig` defines the owner and
slot for each counter. The supervisor's final CLI line prints only the
seven event-flow fields shown below; other fields require a snapshot
caller or the metric tile's `/metrics` output.

| Owner | CNC fields | Interpretation |
| --- | --- | --- |
| `tkgate` | `api_published`, `api_wire_invalid` | Events forwarded to `tkings`; rejected wire fragments |
| `tkings` | `produced`, `ingest_invalid` | Accepted ingress events; framing rejects before normalization |
| `tknorm` | `normalized`, `invalid` | Accepted normalized events; rejects at normalization |
| `tkdedu` | `duplicates` | Duplicate events detected |
| `tkpoly` | `allowed`, `denied`, `policy_updates_applied`, `policy_updates_denied`, `policy_version`, `policy_limit_cents` (one per currency) | Payment and agent-request decisions; policy update outcomes; the payment policy tkpoly holds: one limit gauge per supported currency (`tk_currency.h`), 0 while that currency has no policy, so nonzero means present; the version increments on each applied change to any currency |
| `tkaudt` | `audited` | Audit records committed |
| `tkcase` | `forwarded` | Event fragments forwarded, summed over its `tkpoly` and `tkdisp` outputs (two per event) |
| `tkmodl` | `allowed`, `denied` | Model requests served from a captured result, and denied. The snapshot adds them to `tkpoly`'s `allowed` and `denied` |
| `tkagnt` | `agent_dispatched`, `agent_results`, `agent_denied`, `agent_tokens`, `agent_embeddings` | Agent runs dispatched to a model, results received, runs ended in a denial, total tokens, embedding results |
| `tkrepl` | `replay_checked`, `replay_match` | Replay verdict; only evaluate match after checked is set |
| `metric` | `metric_snapshots`, `metric_boot_timestamp` | Observer activity and initialization; the tile has no output link, so it has no back-pressure counter |
| `tkdisp` | `dispatch_scheduled` | Agent requests sent to `tkagnt` |
| `tktool`, `tkadpt` | `tool_consumed`, `adapter_consumed` | Input fragments consumed by the tool and adapter placeholders; 0 until a tool call exists |
| `tkdiag` | `diag_crash_count`, `diag_sandbox_count`, `diag_tiles_reporting`, `diag_fragments_accepted`, `diag_fragments_rejected` | Faults and diagnostic fan-in; see interpretation below |

The CLI prints `produced`, `normalized`, `invalid`, `duplicates`,
`allowed`, `denied`, and `audited`, then a `policy:` line with the tkpoly
policy version and update counters, and one `policy: currency=<ISO>` line
per supported currency with its presence and limit. Its per-tile deltas reflect CNC
samples, not wall-clock latency. `diag_crash_count` counts tiles that died
abnormally or reported a fatal fault; despite its name,
`diag_sandbox_count` counts tiles that died before they ran. These names
are historical: do not equate the latter with a count of OS sandbox
denials. Diagnostic fragments are lossy/latest-wins, so their absence
does not prove the source tile is healthy. Cross-check process liveness,
audit completion, and replay status. In a topology without a case capsule,
`tkrepl` does not perform a replay; a zero `replay_checked` is not a pass.

## Alerting Policy

No Tickoni alert rules are committed yet. The severities and sources below
are design guidance, not configured paging behavior. A future rule must
state its data source, threshold, evaluation window, missing-data behavior,
and operator action; validate it with a failure-injection test before paging.

Future alerting should use a bounded severity taxonomy:

| Severity | Meaning |
| --- | --- |
| `critical` | Active outage, audit failure, replay divergence, or data-path failure needing immediate action |
| `warning` | Degradation, sustained backpressure, repeated denials, or elevated failures needing operator action soon |
| `info` | Non-paging operational signal for awareness, correlation, or audit trails |

Signals that could become alert sources once rules and operational
thresholds are defined (the metrics endpoint already exists):

- tile crash or sandbox failure
- replay mismatch
- audit append failure
- sustained backpressure waits (compare counter deltas over a time window)
- sustained invalid-event rate
- unexpected policy deny rate (use a documented baseline)
- queue depth saturation (compare with the configured link capacity)

Missing or stale metrics must not be interpreted as zero failures: check
tile liveness and scrape freshness independently. Never use telemetry
availability as a substitute for audit or replay verification.

## Retail Runtime Privacy Defaults (V2.21 / V2.22)

Retail runtime support on Windows, macOS, and Linux shares these defaults:

- **Telemetry is disabled by default** on every platform
- `tickoni --version`, `tickoni doctor`, and the deterministic demo flows do not
  require outbound telemetry
- Evidence generation is local/offline by default
- Opt-in diagnostics or managed export are future work; no remote collection
  is required for the retail support path
- Installers do not request broker, payment, crypto, approved execution ledger,
  or live model-provider credentials
- Local evidence inspection does not require hosted analytics or a remote
  exporter. The process-mode `/metrics` HTTP listener is a separate inbound
  interface; it binds to loopback (`127.0.0.1`) only

## Label Policy

Telemetry in this repo must stay low-cardinality and alert-friendly.

Allowed future label shapes:

- `tile`
- `link`
- `decision`
- `failure_kind`
- `stage`
- `capability`
- `environment`

Keep label values from bounded enumerations. Do not put high-cardinality or
sensitive identifiers into metric names, labels, or error-derived label
values. Put necessary identifiers in access-controlled audit or evidence
records; redact them from logs and traces unless explicitly authorized.

Forbidden examples:

- source event IDs
- payment IDs
- account IDs
- case IDs
- wallet or processor addresses
- prompt text
- raw model output
- raw error messages
- stack traces

## Generated Metrics

If Firedancer metrics definitions under `src/disco/metrics/metrics.xml` change,
regenerate metrics with:

```bash
make -C src/disco/metrics metrics
```

This regenerates the files under `src/disco/metrics/generated/`, which are
checked into the repository. Firedancer's generator also writes a metrics page
to `book/api/metrics-generated.md`, but Tickoni has no `book/`, so it skips
that page and says so.

## Related Docs

- [Observability](observability.md)
- [Architecture](../knowledge/architecture.md)
- [Build System](../build-system.md)
