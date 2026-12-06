# Tickoni Tile Architecture

Target tile architecture: small single-purpose tiles with explicit links, a
deterministic event path with no AI in the critical path, a bounded agent
harness and operator control beside it, every boundary event audited, all on
Firedancer infrastructure.

This diagram shows architecture, not delivery status. For what currently runs,
see [`tile-delivery-status.md`](../../execution/tile-delivery-status.md).

## Architecture Diagram

```
┌─────--------------------------------------------------------------─────┐
|  OPERATOR / EXTERNAL SYSTEMS                                           |
|                                                                        |
|  CaseOps UI ──────── tkgate (CaseOps API) ──────── tkexec              |
|     ^                                                        │         |
|     │                                                        v         |
|     │                                               execution          |
|     │                                                ledger            |
|     │                                                        ^         |
|     │                                                        │         |
|     │                              LLM servers               │         |
|     │                              model providers           │         |
|     │                                       ^                │         |
|     │                                       │                │         |
|     │                              financial APIs            │         |
└─────┼────────────────────────────────────────────────────────┼─── ─────┘
      │                                                        │
      │                                                        │
      v                                                        v
┌─────------------------------------------------------------------─────┐
|  LAYER 1: DETERMINISTIC EVENT PATH (no AI in critical path)          |
|                                                                      |
|  [financial events] ──> [tkings] ──> [tknorm] ──> [tkdedu]           |
|       (ingest)      (normal)      (dedup)                            |
|      source offsets  canonicalize   idempotency + hash               |
|                        │                                             |
|                        v                                             |
|  [tkcase] ──> [tkpoly] ──> [tkaudt]                                  |
|   (deterministic   (capability    (hash-chained                      |
|    cases)           policy)        audit)                            |
|                                                                      |
|  Every event also goes to tkaudt — append-only, hash-chained         |
└─────-----------------------------------------------------------──────┘
      │
      │ pipeline events (tkcase output)
      v
┌─────------------------------------------------------------------─────┐
|  LAYER 2: TKDISP ESB (central routing hub)                           |
|                                                                      |
|  tkcase ──> tkdisp ──> PATH A (agent run) / PATH B (data read) /     |
|                              PATH C (pure sink)                      |
|                                                                      |
|  tkdisp tracks request_id, validates one-request-one-result,         |
|  stores results in ring buffer for tk_gate to retrieve               |
└─────-----------------------------------------------------------──────┘
      │
      │ validated results → tk_gate → Terminal
      v
┌─────-----------------------------------------------------------─────┐
|  LAYER 3: TK_GATE (response formatting)                             |
|                                                                     |
|  tk_gate retrieves from tkdisp result ring / case-audit store,      |
|  formats responses for the terminal                                 |
└─────----------------------------------------------------------──────┘
      │
      v
┌─────-----------------------------------------------------------─────┐
|  BOUNDED AGENT HARNESS (proposal-first, no direct shell/network)    |
|                                                                     |
|  tkagnt ──> tkmodl ──> LLM servers / model providers                |
|    (agent worker)   (model gateway,                                 |
|                     budgets, retries)                               |
|                                                                     |
|  tkagnt ──> tktool ──> tkadpt ──> financial APIs                    |
|    (agent worker)   (tool broker,   (signed                         |
|                    permissions)      adapters / stubs)              |
|                                                                     |
|  tktool ──> tkport (portfolio, exposure data)                       |
|                                                                     |
|  External access gated by tkpoly — scope, fees, budgets,            |
|  permissions enforced before forwarding to tkmodl / tkadpt          |
└─────----------------------------------------------------------──────┘
      │
      │ model, tool, adapter calls
      v
┌─────-----------------------------------------------------------─────┐
|  AUDIT, EVIDENCE, REPLAY, OBSERVABILITY                             |
|                                                                     |
|  tkaudt  — append-only, hash-chained audit                          |
|  tkevid  — content-addressed evidence                               |
|  tkrepl  — deterministic replay with external effects disabled      |
|  tkmetr  — metrics                                                  |
|  tkdiag  — diagnostics                                              |
|                                                                     |
|  tkrepl side-channel (UC-11 only): tkcase + tkaudt ──> tkrepl       |
|  ──> tk_gate ──> Terminal (divergence report)                       |
└─────----------------------------------------------------------──────┘
      │
      │ tile queues, workspaces, heartbeat, isolation
      v
┌─────------------------------------------------------------------─────┐
|  FIREDANCER INFRASTRUCTURE SUBSTRATE                                 |
|                                                                      |
|  Tango shared-memory queues | topology & workspaces | heartbeat      |
|  halt | process isolation (same on every OS) | fd_http_server        |
|  crash-only tile processes                                           |
└─────-----------------------------------------------------------──────┘

Key relationships:
  events ──> agents   (via deterministic case scope)
  events ──> control  (via tkpoly capability decisions)
  events ──> record   (events, decisions)
  agents ──> record   (model, tool, adapter calls)
  control ──> record  (approvals, actions)
  record ──> substrate (tile infrastructure)
```

## Design Principles

- Each external system is reachable only through its owning tile: model
  providers through `tkmodl`, financial APIs through `tkadpt`, the execution
  ledger through `tkexec`, and the CaseOps UI through `tkgate`.
- `tkexec` acts only after a `tkpoly` decision and human approval.
- `tkrepl` replays captured capsules with external effects disabled.

## Sources

- [`tile-topology.md`](../tile-topology.md): tile IDs, responsibilities, event
  flow, reuse boundary
- [`tile-orchestration.md`](../tile-orchestration.md): lifecycle, heartbeat,
  crash-only behavior, Firedancer substrate reuse
- [`architecture.md`](../architecture.md): system layers, governed external
  systems, AI outside the deterministic critical path
