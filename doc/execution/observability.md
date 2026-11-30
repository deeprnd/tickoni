# Tickoni Observability

Tickoni runs one OS process per tile. This document describes operator
visibility through process status, per-tile CNC counters, the `metric` tile's
`/metrics` endpoint, and `tkdiag` diagnostic fan-in. The repo does not ship
a local Prometheus/Grafana/Loki/Tempo Compose stack. SF AV C++, NASA JPL,
and MISRA C++ safety guidance motivates explicit state, bounded failure
handling, and verifiable evidence here; this is not a claim of C++ standards
compliance for a Zig/C runtime.

## Principle

No black boxes.

Each implemented tile should expose bounded state that lets an operator
identify its owner, progress, and failure mode. Future agent, tool, and
policy surfaces are requirements, not evidence that those features ship.
Observability is part of tile ownership, not an after-the-fact log message.

Retail runtime support remains local-first: CLI host reports, deterministic
demo output, local audit and replay artifacts, and conformance evidence.
CaseOps UI observability and hosted stacks are deferred. Windows, macOS,
and Linux share the same privacy defaults: no outbound telemetry is
required and retail outbound telemetry is disabled by default. The
process-mode HTTP scrape listener is not outbound collection, and it binds to
loopback (`127.0.0.1`) only.

## Current Runtime Commands

Build the supervisor with `just build-tk`. The CLI entry point in
`src/app/tickoni/main.zig` supports `status` and `start-process <run-dir>`;
it does **not** support the former `start` command. For example:

```bash
build/zig-out/bin/tickoni-supervisor status
build/zig-out/bin/tickoni-supervisor start-process /tmp/tickoni-run
```

Use an existing, writable, per-run directory for `<run-dir>`. `status`
prints tile names and IDs. `start-process` prints tile PID/state, periodic
per-tile counter deltas, and a final `metrics:` line with `produced`,
`normalized`, `invalid`, `duplicates`, `allowed`, `denied`, and `audited`,
and a `policy:` line with the payment policy tkpoly holds.
It samples every tile of the topology. When a tile changes state while it
runs (for example `tile=tkgate idx=8 state=running->crashed
crashed_because=signal signal=9`), it prints that line, and a crash ends the
sampling at once. After it stops the topology it lists each crashed tile
(`crashed: tile=... crashed_because=...`, with the exit code or signal) and
exits with status 1; it exits 0 only when no tile crashed.
It does not print a final `diag:` line or a replay verdict. The metric
tile listens on `127.0.0.1:7999` by default, loopback only. In this
product topology `tkgate` has no terminal producer yet, so `start-process`
idles without external input; do not treat zero counters as a completed
pipeline. The supervisor's polling loop is bounded to 600 one-second
samples, after which it prints totals and stops the process topology.

## What Is Exposed

| Signal | Current source | Meaning |
| --- | --- | --- |
| Tile lifecycle | Supervisor process monitor | PID and running, stopped, or crashed state per tile |
| Ingress events and rejects | `tkgate` / `tkings` CNC counters | Accepted events and wire/framing rejects before normalization |
| Normalized and invalid events | `tknorm` CNC counters | Events accepted or rejected at normalization |
| Duplicates | `tkdedu` CNC counter | Duplicate events detected |
| Policy allows and denies | `tkpoly` CNC counters | Policy decisions |
| Payment policy | `tkpoly` CNC gauges and the audit chain | Current limit, version and presence; each update's outcome is one `policy_decision` audit record |
| Audit records | `tkaudt` CNC counter | Committed audit records |
| Replay checked and match | `tkrepl` CNC counters | Verdict; match matters only after a replay check |
| Diagnostic faults and coverage | `tkdiag` CNC counters and metric tile `/metrics` | Fault counts, reporting tiles, accepted and rejected diagnostic fragments |
| Tile and link metrics | Metric tile `/metrics` | Firedancer-format process and link observations, not a substitute for audit evidence |

The CLI displays process status, event counters, and per-tile deltas, but
not the full diagnostic or scrape output. Diagnostic links are
lossy/latest-wins; an absent fragment is not proof of health. For the
exact CNC owners and field meanings, see [Telemetry](telemetry.md).

## Per-Tile Visibility

Observability follows the tile boundary.

Payment process topology tiles:

| Tile | Signal focus |
| --- | --- |
| `tkgate` / `caseops_api_tile` | ingress handoff to `tkings`; no terminal producer in the CLI topology yet |
| `tkings` / `ingest_tile` | accepted events and invalid ingress framing |
| `tknorm` / `normalize_tile` | valid framing, invalid drops, stable event hashes |
| `tkdedu` / `dedupe_tile` | duplicate detection by idempotency key and event hash |
| `tkpoly` / `policy_tile` | allow, deny, and duplicate-drop decisions |
| `tkaudt` / `audit_tile` | append-only audit ordering and hash-chain records |
| `tkrepl` / `replay_tile` | replay verdict when a case capsule is provided; idle otherwise |
| `metric` / `metric_tile` | Firedancer-format tile and link metrics at `/metrics` |
| `tkdiag` / `diag_tile` | crash, sandbox, audit, and replay diagnostics |

Full workflow (`investmentWorkflow()`) tiles, in addition to the ones above:

| Tile | Signal focus |
| --- | --- |
| `tkcase` / `case_router_tile` | events forwarded with the run's case id; case creation and completion audit records; the replay capsule to `tkrepl` |
| `tkdisp` / `agent_dispatch_tile` | agent requests sent, terminal results received, rejected fragments |
| `tkagnt` / `agent_worker_tile` | runs dispatched, results, denials, tokens and embeddings; mismatched or dropped results |
| `tkmodl` / `model_gateway_tile` | model requests served from a captured result, denied, and dropped; one instance per configured tier |
| `tktool` / `tool_broker_tile`, `tkadpt` / `adapter_tile` | fragments consumed; idle placeholders until a tool call exists |

The CNC fields behind these signals are listed in [Telemetry](telemetry.md).
Every agent and tool tile, as it grows, should expose the same bounded
categories:

- events or calls received
- events or calls completed
- failures by bounded kind
- policy allows, denies, and approval requirements
- queue depth and backpressure
- latency distributions
- crash or shutdown state

## Smoke Checks

Use the narrowest command that checks the surface you changed:

- `just test-unit-tk` for Zig runtime, topology, supervisor, queue, sandbox,
  and payment pipeline behavior
- `build/zig-out/bin/tickoni-supervisor status` for a topology check
- `start-process <run-dir>` only with an external producer or an explicit
  idle-path check; inspect `/metrics` while the metric tile is running
- `just test-unit-fd` for Firedancer-derived C unit tests
- `just test-all` for the repo test aggregate
- `just tests-all` for build, quality, security, and tests

## Failure Visibility

Failures are not silent.

The process-per-tile model is crash-only: unexpected tile exit must be
visible and must not be misreported as a successful run. The supervisor
owns process liveness and shutdown; `tkdiag` aggregates diagnostic
fragments and process faults. Neither an absent diagnostic fragment nor a
zero counter proves that an idle or crashed tile is healthy. Check tile
liveness and audit/replay evidence separately; fail closed if required
evidence is missing.

Failure categories to preserve as the architecture hardens:

- tile exit or sandbox failure
- audited malformed event rejection
- policy evaluation failure
- audit append failure
- replay divergence
- queue saturation and backpressure
- future tool and model gateway failures

## Related Docs

- [Telemetry](./telemetry.md)
- [Architecture](../knowledge/architecture.md)
- [Tickoni Testing](testing-tickoni.md)
