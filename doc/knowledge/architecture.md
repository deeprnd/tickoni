# Tickoni Architecture

The infrastructure thesis:

> Agentic finance will only be trusted when every action is controlled, every decision is replayable, and every outcome is auditable.

Tickoni is a high-throughput AI harness for agentic finance. The architecture
starts from financial event integrity, then adds controlled agents after the
runtime can prove bounded processing, audit, replay, and isolation.

The implementation rule is:

```text
runtime first
cases second
agents third
privileged actions last
```

AI is not part of the deterministic event critical path. A financial event must
be ingestible, normalized, audited, and replayable before any agent investigates
the resulting case.

## System Layers

Tickoni has a Firedancer infrastructure layer and a Tickoni AI-harness layer.
The TPS claim comes from running financial event processing on Firedancer's
core tile infrastructure: bounded shared-memory queues, explicit topology,
workspaces, sandboxed tile processes, low-overhead metrics, and tile-local
network services. The web application, storage systems, agent daemon, LLM
server, the approved execution ledger, and trading APIs are attached systems around that runtime.
They do not replace the runtime.

```text
┌────────────────────┐      ┌──────────────────────┐      ┌─────────────────────┐
│      Next.js       │<────>│  tk_gate shared-memory│<────>│  Markdown + analytics store  │
│ CaseOps operator UI│      │  channel (all cmds)  │      │ memory + analytics  │
└────────────────────┘      └──────────┬───────────┘      └─────────────────────┘
                                       │
                                       v
┌───────────────────────────────────────────────────────────────────────────────┐
│                         Tickoni AI-harness tiles                              │
│                                                                               │
│  tk_gate                                                                       │
│    Primary command entry point: shared-memory channel for all operator/agent   │
│    commands (ingest, valuation, trade propose, trade execute, case reads)      │
│    CaseOps board reads, evidence reads, approvals, audit timeline              │
│                                                                               │
│  tkings -> tknorm -> tkdedu -> tkcase -> tkpoly -> tkaudt                     │
│    ingestion, normalization, dedupe, deterministic cases, policy, audit       │
│                                                                               │
│  tkdisp -> tkagnt -> tkmodl                                                   │
│    bounded agent runs and governed model access                               │
│                                                                               │
│  tkagnt -> tktool -> tkadpt                                                   │
│    finance-native tool broker and signed/stub adapters                        │
│                                                                               │
│  tkrepl, metric, tkdiag, future tkexec                                        │
│    replay, metrics, diagnostics, approved privileged execution                │
└───────────────────────────────┬───────────────────────────────────────────────┘
                                │
┌───────────────────────────────┴───────────────────────────────────────────────┐
│                    Firedancer infrastructure tiles/substrate                  │
│  tango queues, topology, workspaces, lifecycle, metric/diag, fd_http_server,  │
│  bounded polling, tile-local networking, process isolation, crash-only model  │
└───────────────────────────────────────────────────────────────────────────────┘

Governed external systems:

  tkmodl  <────>  LLM server / model providers
                   local OpenAI-compatible server, OpenAI, Anthropic,
                   Qwen, DeepSeek, future local GPU inference

  daemon  <────>  local agent CLIs on the operator/developer machine
                   Claude Code, Codex, GitHub Copilot CLI, OpenCode, OpenClaw,
                   Hermes, Gemini, Pi, Cursor Agent, Kimi, Kiro CLI

  tkadpt  <────>  financial read/proposal APIs
                   payment processors, crypto venues, broker or stock-exchange
                   gateways, risk systems, compliance systems

  tkexec  <────>  approved mutation backends
                   the approved execution ledger balances, transfers, fills, accounting,
                   approved payment/trading execution
```

The **Firedancer infrastructure layer** is the systems layer Tickoni reuses for
ultra-throughput execution: `src/tango` queues, topology/workspace discipline,
tile lifecycle, sandboxing, low-overhead metric and diagnostic paths,
`fd_http_server` for tile-local HTTP/WebSocket service, bounded polling loops,
and crash-only behavior. Tickoni should reuse or wrap Firedancer infra tiles
and primitives where they are generic.
For the detailed orchestration boundary, see
[`tile-orchestration.md`](tile-orchestration.md).

Tickoni application, runtime, tile, schema, codec, and business logic is Zig.
Firedancer and vendored C code are reachable only through one explicit bridge:
Zig code calls narrow Zig wrappers in `src/tickoni/c_abi/*.zig`; those wrappers
declare private `extern fn tk_*` symbols; the `tk_*` symbols are implemented by
Tickoni-owned C shims under `src/tickoni/c_abi/shim/**`; only those shim files
include Firedancer or vendored C headers. This applies to Tango, Util,
Workspace, Sandbox, Ballet protobuf/hash primitives, and vendored JSON. C code
outside `src/tickoni/c_abi/shim/**` is not part of the canonical Tickoni
architecture and should be treated as boundary debt to remove, not as a pattern
to extend.

Tickoni reuses generic Firedancer tiles and infrastructure primitives, but Solana validator tiles and Solana schemas are not Tickoni framework concepts. That generic Firedancer reuse is what lets Tickoni position itself as an ultra-TPS financial event harness instead of a normal web backend with agents attached.

The **`tk_gate` entry point** is the single shared-memory channel that receives all operator and agent commands. Financial events
enter `tk_gate`, which routes them to `tkings` for ingestion, then through `tknorm`, `tkdedu`, `tkcase`, `tkpoly`, and `tkaudt` in the deterministic pipeline. Agent, model, tool, adapter,
replay, metrics, diagnostics, and future execution paths are additional tiles
on top of the same engine substrate.

The **`tk_gate` entry point** is the single shared-memory channel that receives
all operator and agent commands (ingest, valuation, trade propose, trade
execute, case reads). It authenticates, validates transport shape, routes to
the owning tiles, and fans out state; it must not own normalization,
deduplication, policy decisions, model access, adapter access, or financial
execution. Those stay with the owning Tickoni tiles.

The **Markdown memory/policy store** holds human-authored operating context:
memory, theses, policies, company notes, runbooks, and case narratives. These
files are useful context for agents and operators, but they are not
deterministic runtime truth by themselves.

The **analytics store** holds market data, analytics, backtests,
research tables, local projections, and investigation datasets. It is optimized
for analytical reads and reproducible research, not authoritative balances or
money movement.

The **approved execution ledger** holds balances, transfers, fills,
accounting entries, and approved ledger-style financial state. Agents, the UI,
and non-executor tiles do not connect to the approved execution ledger directly. `tkexec` owns
approved execution after policy, audit, replay, and human approval are already
proven.

The **LLM server and model providers** are external inference backends. Agents
do not call them directly. `tkmodl` owns configured endpoints, model allowlists,
timeouts, context limits, retry limits, token accounting, budget enforcement,
request/response audit, and replay substitution.

The **Agent Daemon** runs on the operator or developer machine and launches
approved local agent CLIs or SDKs. It is useful for integrating Claude Code,
Codex, GitHub Copilot CLI, OpenCode, OpenClaw, Hermes, Gemini, Pi, Cursor
Agent, Kimi, Kiro CLI, or similar tools, but it is not a trust boundary. The
daemon receives scoped work and returns auditable outputs; it does not receive
database credentials, model credentials, ledger credentials, trading keys, or
raw authority over the runtime.

The **trading, crypto, payment, risk, and compliance APIs** sit behind
`tkadpt` for reads and proposals, and behind future `tkexec` for approved
mutations. A trading agent may recommend or propose within market, venue,
instrument, sector, amount, frequency, and approval limits. It must not place
orders directly.

## Product Shape

```text
Financial event streams
  payments / accounting ledger / fraud / compliance / disputes
        |
        v
Tickoni event runtime
  Zig AI-harness tiles on Firedancer infrastructure
  ultra-TPS bounded queues, deterministic processing, explicit ownership
        |
        v
Policy and audit boundary
  capability checks, denials, append-only records, replay capsules
        |
        v
Controlled agent harness
  role agents, model gateway, tool broker, signed adapters
        |
        v
CaseOps board
  case lifecycle, evidence, approvals, audit timeline
        |
        v
Privileged action executor
  disabled by default, approved mutations only
```

## Synthetic Order Event Spine

The Zig supervisor runs `eventSpineProcess()` with synthetic order intents.
Its ten tiles connect `tkgate -> tkings -> tknorm -> tkdedu -> tkpoly ->
`tkaudt`. `tkpoly` queries `tkport` for account exposure before deciding a buy.
`tknorm` and `tkdedu` also send rejected events directly to
`tkaudt`. `metric` and `tkdiag` observe the run; `tkrepl` is present but
unlinked. The topology has ten reliable links and seven lossy diagnostic
links, all in the `wkinvest` workspace. It does not contain `tkcase` or
`tkdisp`. The separately wired `investmentWorkflow()` contains `tkcase`,
`tkdisp`, and the `tkcase -> tkrepl -> tkaudt` replay side channel. In that
workflow, the harness feeds `tkterm`, which stamps event-level attribution from
one configured session and forwards to `tkgate`. The agent topology and event
spine still feed `tkgate` directly.

```text
synthetic order intent
  -> tkgate
  -> tkings
  -> tknorm
  -> tkdedu
  -> tkpoly
  <-> tkport (exposure query and reply)
  -> tkaudt

tknorm, tkdedu -> tkaudt (rejections)
metric, tkdiag -> observation
tkrepl -> unlinked in this topology
```

The synthetic order run exercises:

- bounded channel depths
- stable event hashes
- append-only audit records
- replay comparison in a separately wired case workflow
- visible backpressure and queue health
- audited malformed-event rejection
- crash-only supervisor behavior
- no Solana validator tiles in the Tickoni topology

The process topology uses Firedancer Tango shared-memory links. An older
in-process test harness still uses heap-backed queues; it is not the process
runtime. Process mode is the same on Windows, macOS and Linux,
x86_64 and ARM64 (see [`platform-tiers.md`](platform-tiers.md)). In process
mode:

- each configured tile runs as a supervisor-managed OS process with its own
  address space; there is no thread-mode compatibility lane.
- correctness-bearing links use Firedancer Tango `mcache`/`dcache` shared
  memory, with `fseq` or `fctl` progress/flow-control state so reliable links
  backpressure instead of dropping;
- tile lifecycle exposes boot, heartbeat, halt, and fail state through
  `src/tango/cnc` or a narrow Tickoni wrapper around the same control model;
- workspaces, objects, join modes, and process-start behavior follow
  Firedancer `src/disco/topo` patterns through Tickoni-owned wrappers;
- process isolation and file-descriptor discipline use portable mechanisms
  available on every supported platform. Firedancer's Linux-only
  `src/util/sandbox` (seccomp, Landlock, namespaces) is postponed to the
  server-only version.

CPU placement is Tickoni-owned policy. Tickoni may support `exclusive`,
`shared`, and `floating` placement modes; it must not inherit a hard Firedancer
validator assumption that every tile owns an exclusive CPU core. Shared-core
placement means multiple tile processes intentionally reuse a CPU, not that
tiles share a process or address space. Undeclared CPU oversubscription,
malformed CPU ids, and unavailable CPU ids fail closed.

Do not add Tickoni product fields or financial semantics to upstream-hot
Firedancer topology structs. Keep Tickoni tile IDs, placement policy, financial
contracts, and product schema in `src/tickoni/**`, with narrow C ABI wrappers
under `src/tickoni/c_abi/` for reused Firedancer substrate.

### How Firedancer Reuse Actually Works

`src/tickoni/c_abi/` is composition over Firedancer, not a parallel
reimplementation. Each Zig wrapper file (`queue.zig`, `dcache.zig`,
`fseq.zig`, `cnc.zig`, `wksp.zig`, `process.zig`, ...) exposes lower-camel Zig
functions to the rest of Tickoni and keeps its `extern fn tk_*` declarations
private. Those `tk_*` symbols resolve to Tickoni-owned C shims in
`src/tickoni/c_abi/shim/**`. The shims call real Firedancer C implementation
for object lifecycle, footprint/alignment math, workspace setup, sandboxing,
command-and-control state, protobuf/tokenizer helpers, hashing, and vendored
JSON. The build links upstream `libfd_tango.a`, `libfd_util.a`,
`libfd_ballet.a`, or related libraries only so the shim object files can
resolve their upstream calls; Tickoni source must not call or bind `fd_*`
symbols directly.

A small number of hot-path functions have no exported symbol to bind at all.
Firedancer declares these as `static inline` in their headers (`fd_mcache.h`,
`fd_fseq.h`), and C's `static inline` has no exported symbol in the compiled
`.a` — there is nothing for an `extern fn` to bind to. Confirmed empirically
with `nm` against the built `libfd_tango.a` and `libfd_disco.a`: zero matches
for `mcache_publish`, `fseq_query`, `line_idx`, or Firedancer's own
higher-level `fd_stem_publish`/`fd_stem_advance`.

The standing approach is a thin, non-inline Tickoni-owned shim under
`src/tickoni/c_abi/shim/**` that calls the real Firedancer function and does
nothing else. The current split is `tango.c`, `util.c`, `wksp.c`,
`sandbox.c`, and `ballet.c`; `firedancer.h` exposes only Tickoni-owned `tk_*`
types and declarations to Tickoni-owned C shim consumers. Zig code still goes
through `src/tickoni/c_abi/*.zig`, not through this header. `queue.zig`'s
`mcacheLineIdx`, `mcachePublish`, and `fragMetaSeqQuery`, and
`shm_link.zig`'s `fseq` query/update helpers, bind to `tk_*` symbols via
private `extern fn` declarations rather than reimplementing the logic natively
in Zig. No Firedancer file is edited; the shim files are compiled and linked
alongside upstream libraries via `linkTickoniFiredancer` in `build.zig`.

`src/disco/stem` (Firedancer's tile polling/backpressure framework) is
included directly by Tickoni shim files via `#include "fd_stem.c"`, not
linked as a prebuilt library. This is the correct reuse pattern: `fd_stem`
generates `stem_run()` once per compilation unit via `STEM_CALLBACK_*` macro
guards, and Tickoni defines those macros in the shim that includes it
(e.g., `tk_metric_tile.c`). The credit/burst accounting from `fd_stem` is
useful infrastructure reuse — it gives Tickoni battle-tested bounded polling,
multi-input fan-in, and credit-based backpressure without reimplementing it.
What Tickoni does NOT reuse is Firedancer's `fd_topo_t`-coupled validator
housekeeping model, and it adds no Tickoni fields to `fd_topo.h` with one
exception: the `tickoni` member of `fd_topo_tile_t`'s per-kind configuration
union, the extension point every Firedancer tile kind uses, which carries the
run's event count and case seed to a Tickoni tile's `scratch_footprint` and
init callbacks (set through the tile table, `shim/tk_tiles.c`). It adds a
union member only: the struct's size and every field offset stay the same. The `fd_stem` code is a Firedancer infrastructure
primitive that Tickoni includes directly in its shim layer, not a design
reference.

The current consumer of `fd_stem` is `tk_metric_tile.c`, which uses the
`BEFORE_CREDIT` callback for HTTP server polling and `SHOULD_SHUTDOWN` for
halt detection. The metric tile is a zero-input, zero-output observer that
runs `stem_run()` in its `.run` callback, with `in_cnt==0` meaning stem
skips input/output polling and only fires `before_credit` — a clean pattern.
Future pipeline tiles may also include `fd_stem.c` directly when their callback
needs align with stem's lifecycle.

The working rule: default to a real Firedancer primitive behind a `tk_*` shim
even at FFI cost. Whether the upstream function is exported, `static inline`,
or macro-like does not change the Tickoni boundary: Tickoni Zig calls a Zig
wrapper, the Zig wrapper calls `tk_*`, and the C shim calls Firedancer.

```text
┌─────────────────────────────────────────────────────────────────────┐
│ Tickoni Zig logic                                                    │
│ app, runtime, tiles, schema, codec, policy, audit, replay            │
└──────────────────────────────┬──────────────────────────────────────┘
                               │ lower-camel Zig calls
                               v
┌─────────────────────────────────────────────────────────────────────┐
│ src/tickoni/c_abi/*.zig                                              │
│ narrow Zig wrappers with private extern fn tk_* declarations         │
└──────────────────────────────┬──────────────────────────────────────┘
                               │ tk_* symbols only
                               v
┌─────────────────────────────────────────────────────────────────────┐
│ src/tickoni/c_abi/shim/**                                            │
│ Tickoni-owned C shim; only layer that includes Firedancer/vendored C │
└──────────────────────────────┬──────────────────────────────────────┘
                               │ fd_* / cJSON_* calls contained here
                               v
┌─────────────────────────────────────────────────────────────────────┐
│ Firedancer and vendored C substrate                                  │
│ Tango, Util, Workspace, Sandbox, Ballet, protobuf, hash, JSON        │
└─────────────────────────────────────────────────────────────────────┘
```

See [rant/static-inline-and-ffi.md](rant/static-inline-and-ffi.md) for why
this is the standing default over the alternatives.

### Integration Direction And Porting Rules

The integration boundary between Tickoni and Firedancer is strictly one
directional: Tickoni Zig calls down into Firedancer C through the shim layer.
Tickoni code never embeds, includes, or depends on Firedancer source files
directly. The call graph is:

```
Tickoni Zig  -->  Zig wrappers (c_abi/*.zig)  -->  C shims (c_abi/shim/**)  -->  Firedancer C
```

This directionality is an invariant. If a requirement forces Tickoni to depend
on something that breaks this direction, the requirement changes, not the
direction.

#### When to port embedded Firedancer code to Zig

Firedancer contains embedded implementation blocks inside its own source trees
(`src/ballet/**`, `src/util/**`, `src/tango/**`, etc.) that serve Tickoni
needs — cryptographic primitives, encoding helpers, memory layout utilities,
hash functions, and similar low-level routines. The default path is to call
them through the existing `tk_*` shim layer.

However, when such embedded code carries platform or resource assumptions that
conflict with Tickoni's operational requirements, it must be ported to Zig
instead of routed through C. The trigger conditions are:

- **Linux-only constraints** — the code assumes `mmap` with `MAP_HUGE`,
  seccomp filters, `prctl` syscalls, `/proc` filesystem access, NUMA node
  enumeration, CPU affinity via `sched_setaffinity`, or any other Linux API
  that is not portable to every supported platform. Tickoni runs on par on
  Windows, macOS and Linux, x86_64 and ARM64 (see
  [`platform-tiers.md`](platform-tiers.md)), so the Linux-specific path must
  become a portable Zig implementation and the shim routes to the Zig version.

- **High RAM footprint** — the embedded code allocates fixed-size buffers,
  alignment padding, or workspace objects that scale poorly on constrained
  memory. Examples: `wksp_alloc` calls multiplied by link depth,
  `fd_shmem_gaddr` lookups that require pre-reserved shared-memory regions,
  large static tables in the binary, or SIMD-accelerated paths that duplicate
  input buffers. If the allocation pattern causes OOM on less-than-16 GB
  systems or prevents Tickoni from fitting in normal-page workspaces,
  port the allocation strategy to Zig with bounded, explicit sizing.

- **Validator-specific state** — the code reads or writes Solana validator
  topology structs, keyswitch objects, tower state, or consensus-adjacent
  fields. These must never leak into Tickoni; port only the generic
  computation (hashing, encoding, math) to Zig and drop the validator state
  references.

When a block is ported to Zig:

1. The Zig implementation owns the logic end-to-end. No `extern fn` in the
   shim calls back into the original Firedancer source.
2. The smaller helper functions that the ported block depended on (hash
   routines, byte-swappers, bit-packing helpers, alignment math) still route
   through Firedancer via the existing `tk_*` shim. The shim becomes a
   fan-out: the top-level ported function lives in Zig; the leaf primitives
   it calls are still `tk_*` symbols that resolve through `c_abi/shim/**` to
   the real Firedancer implementation.
3. The Zig port carries a comment referencing the original Firedancer source
   file, line range, and function name it replaced, so future reviewers can
   diff behavior across upstream bumps.

#### Decision flow

```
Does the Firedancer code carry Tickoni-relevant logic?
  |
  +-- Yes --> Does it have Linux-only or high-RAM or validator-state deps?
  |             |
  |             +-- Yes --> Port the top-level logic to Zig.
  |             |             Keep leaf primitives (hash, bits, math) as
  |             |             tk_* shims into Firedancer.
  |             |
  |             +-- No  --> Call through the existing tk_* shim.
  |
  +-- No  --> Do not reuse. Tickoni owns its own implementation.
```

#### What this prevents

- **Cross-platform build breakage** from Linux-only syscalls buried inside
  a "just a utility" header pulled in by a shim.
- **Memory OOM on user machines or CI lanes** where large-page workspaces are
  not available but the C shim still demands them.
- **Validator semantics bleeding into Tickoni** through shared structs or
  zeroed union fields that look harmless until a future bump changes the
  memset order or the harness starts reading a field that was previously
  unused.

The rule is not anti-Firedancer. It is pro-boundary: every Tickoni
requirement that conflicts with Firedancer's assumptions gets a Zig
implementation; every compatible leaf primitive stays in Firedancer and
routes through the shim.

### How the Firedancer Harness Works

The Firedancer harness at `src/disco/topo/fd_topo_run.c` is a single function
(`fd_topo_run_tile`) that manages 6 layers:

1. **Launch** — `fd_topo_run_tile_t` struct with `privileged_init`,
   `unprivileged_init`, `run`, seccomp, and resource limits
2. **Lifecycle** — join workspaces → privileged_init → sandbox → fill tile
   → unprivileged_init → run
3. **Topology** — `fd_topo_t` / `fd_topo_tile_t` (Solana-shaped at the union
   level, but the harness reads only `name`, `kind_id`, `cpu_idx`,
   `allow_shutdown`, `metrics` — none are Solana union fields)
4. **Shared memory** — `mcache`, `dcache`, `fseq`, `cnc`, `fctl` (already
   wrapped by Tickoni's `c_abi` bridge)
5. **Execution** — stem loop (`fd_stem.c`) — multi-input multiplexer with
   callbacks used by Tickoni tiles (see tile-orchestration.md)
6. **Supervisor** — `run.c` fork+exec + PID namespace + `wait4` (not reused;
   Tickoni keeps its own self-exec supervisor)

The harness takes a `fd_topo_run_tile_t` descriptor, calls its callbacks in
order, and enforces lifecycle ordering. Tickoni's supervisor starts one child
per tile; `tile_main.zig` rebuilds the topology and runs the tile through
`c_abi.topo_run.runTileSimple`: `shim/tile_run.c` finds its run descriptor in
the tile table (`shim/tk_tiles.c`) and runs it through `tk_topo_run_tile`
(`shim/topo_run.c`), one launcher on every OS that follows `fd_topo_run_tile`
step for step without the sandbox branch.

See [tile-orchestration.md](tile-orchestration.md) for the full reuse boundary
and what Tickoni reuses versus rebuilds.

## Runtime Model

Tickoni follows Firedancer's topology discipline: tiles, links, workspaces,
mapping modes, and queue depths are explicit. A design is not ready until each
link can answer:

1. Which tile owns the state?
2. Which workspace holds it?
3. Which process maps it, and in what mode?
4. Which fields are written concurrently, and by whom?
5. What happens on overrun, restart, and shutdown?
6. Which metrics or logs expose unhealthy behavior?

For the synthetic order topology, the ownership model is one producer per link
and one owning tile for every mutable state object. Consumers read from bounded
links and publish their own progress counters.

Process-mode validation should include negative runtime-boundary tests:
malformed or stale workspace identifiers, wrong workspace join modes, missing
queue/control objects, dcache bounds errors, link depth/MTU/burst mismatches,
non-advancing reliable consumers, accidental heap-backed correctness queues in
process mode, and forced tile crashes that leave shared-memory state readable
for diagnostics or deterministic shutdown. Arbitrary kernel-memory attack
resistance, full Firedancer workspace fuzzing, cross-platform queue
substitutes, and production throughput saturation are separate security,
platform, fuzzing, or performance stories.

### Event-Spine Tiles

| Runtime ID | Logical name | Responsibility |
| --- | --- | --- |
| `tk_gate` | `api_entry` | Primary command entry point: shared-memory channel for all operator/agent commands |
| `tkings` | `ingest_tile` | Receive order intents, validate framing, assign source offsets, and apply ingress backpressure |
| `tknorm` | `normalize_tile` | Convert source events into the canonical financial event schema |
| `tkdedu` | `dedupe_tile` | Deduplicate events by idempotency key and content hash |
| `tkcase` | `case_tile` | Create deterministic case records when enabled |
| `tkpoly` | `policy_tile` | Evaluate versioned capability policy for runtime-visible decisions |
| `tkport` | `portfolio_tile` | Serve account exposure from fixture portfolios for the order concentration check |
| `tkaudt` | `audit_tile` | Own append-only hash-chain ordering and JSONL export |
| `tkrepl` | `replay_tile` | Re-inject replay capsules with external effects disabled and report divergence |
| `metric` | `metric_tile` | Export queue, tile, and runtime metrics |
| `tkdiag` | `diag_tile` | Export process, queue, crash, and supervisor diagnostics |

### Link Shape

The table below describes event-spine link roles. The runnable topology's
actual links and their delivery status are recorded in
[`tile-delivery-status.md`](../execution/tile-delivery-status.md); the replay
link shown here is not connected in the synthetic order topology.

| Link | Producer | Consumer | Reliability | Payload |
| --- | --- | --- | --- | --- |
| `tkings_tknorm` | `tkings` | `tknorm` | reliable until ingress backpressure trips | order intent or policy update |
| `tknorm_tkdedu` | `tknorm` | `tkdedu` | reliable | normalized financial event |
| `tkdedu_tkpoly` | `tkdedu` | `tkpoly` | reliable | deduplicated event decision input |
| `tkpoly_tkaudt` | `tkpoly` | `tkaudt` | reliable | policy decision and event envelope |
| `tkpoly_tkport`, `tkport_tkpoly` | `tkpoly`, `tkport` | `tkport`, `tkpoly` | reliable | exposure query and reply |
| `tkrepl_tkings` | `tkrepl` | `tkings` or replay entrypoint | reliable in replay mode | replay capsule event |
| `*_metric` | tile-local producers | `metric` | unreliable where safe | metrics samples |
| `*_tkdiag` | tile-local producers | `tkdiag` | unreliable where safe | diagnostics samples |

Correctness-bearing event and audit links should prefer bounded reliable flow
control. Telemetry links may be unreliable if loss is counted and visible.

## Financial Event Schema

The first schema should be intentionally small. It only needs enough structure
to prove hashing, normalization, deduplication, policy decisions, and audit.

Required fields:

```text
source_system
source_offset
source_event_id
event_type
occurred_at_ns
received_at_ns
subject_id
amount
currency
idempotency_key
payload_hash
schema_version
```

The normalized event hash should be stable across process restarts and replay.
Fields that depend on local runtime receipt, such as `received_at_ns`, must be
handled explicitly so replay can distinguish source facts from runtime facts.

## Policy Boundary

Policy is a runtime control layer, not prompt guidance. Every meaningful action
is checked against:

- actor or service identity
- event or case scope
- environment
- data classification
- requested capability
- policy version
- action risk level
- required approvals

The policy outcome schema includes `allow`, `deny`, `require_approval`,
`escalate`, and `require_more_evidence`. The synthetic order limit path
currently decides only its applicable outcomes; the existence of the enum
does not prove every finance-native capability is enforced. Required
capability behavior is defined in
[`capabilities.md`](../strategy/capabilities.md).

Illustrative decision record (the reason is the matched versioned rule, not
a hardcoded exemption):

```yaml
requested_action: create_case_candidate
event_type: trading_order.propose
environment: development
decision: allow
reason: <matched policy rule>
policy_version: policy_2026_06_01
```

## Audit Journal

Tickoni's audit layer is a first-class system, not log text. `tkaudt` owns
append-only ordering for material runtime events.

Core event audit records should include:

```text
audit_event_id
previous_hash
record_hash
timestamp_ns
source_system
source_offset
source_event_id
normalized_event_hash
policy_version
decision
reason
tile_id
schema_version
```

Other record types add case IDs, agent IDs, model IDs, prompt hashes, tool
calls, approval IDs, downstream action IDs, signatures, and evidence references
as their owning workflows are implemented.

Large payloads should be content-addressed instead of duplicated into every
audit record.

### Capability Envelope

Two objects are called a capability envelope, and the audit record names
each one by a different field:

| Object | What it is | Identified by |
|---|---|---|
| Request envelope | The concrete action asked for and checked against policy: capability name, actor, role, workflow, case or run id, environment, policy version, budget, and the domain scope (account, amount, currency, ...). | `capability_envelope_id`: a content hash of the envelope |
| Permitted envelope | The grant: the scope, limits, frequency and approval rules a capability allows ([capabilities.md](../strategy/capabilities.md), Capability Shape). | The policy version: `header.policy_version` and the decision's `rule_id` |

`capability_envelope_id` answers "what exactly was asked, by whom, under which
capability"; the policy version answers "which rules judged it". The envelope
id never folds in limits or any other part of the grant.

Fields, in hash order:

| Field | Order intent event | Agent request event | Policy update event | Agent tier update event |
|---|---|---|---|---|
| `capability` | `trading_order.propose` | `scope.capability` | `policy.modify` | `agent_tier.update` |
| `actor_id` | the event's (`TkEvent.actor_id`) | `scope.actor_id` | the event's | the event's |
| `actor_role` | the event's role code, by name | `scope.actor_role` | the event's role code, by name | the event's role code, by name |
| `workflow` | the event's workflow code, by name | `scope.workflow` | the event's workflow code, by name | the event's workflow code, by name |
| `case_id` | `TkEvent.case_id` | `TkEvent.case_id` (tkdisp copies it into `scope.case_id`) | `TkEvent.case_id` | `TkEvent.case_id` |
| `run_id` | 0 | the run tkdisp gives the request (`source_offset + 1`, `scope.run_id`) | 0 | 0 |
| `environment` | the deployment manifest's (`tk_environment.h`) | the same | the same | the same |
| `policy_version` | `trading_order.v<N>`, the trading policy it is decided under | `scope.policy_version` | `trading_order.v<N>`, the policy before the update | `trading_order.v<N>`, the trading policy it is decided under |
| `budget_id` | empty | `scope.budget_id` | empty | empty |
| domain scope | order: `account_id`, `currency`, `side`, `sector`, `industry`, `ticker`, `notional_cents` | model: `account_id`, `model_id` | policy: `op`, `currency`, `max_order_notional_cents`, `max_ticker_bps`, `max_sector_bps` | agent tier: `tier` |

Not in the envelope: the idempotency key, trace id, source offset, event hash,
prompt hash, request id, token limits and timeouts. They identify the event or
its content, not the scope that was checked, and the record already carries
them.

In `investmentWorkflow()`, the `tkterm` stub overwrites the actor id, role
and workflow of an order intent, policy update or agent tier update from its
configured session. In topologies without `tkterm`, the external producer
supplies those fields. `tkgate` and `tkings` refuse an unknown role or workflow (`TK_ACTOR_ROLE_*`, `TK_WORKFLOW_*` in `tk_event_wire.h`). An
agent request names its actor only in its scope, and its event-level actor
fields must be zero. The stub forwards agent requests unchanged; real session
authentication belongs to the later Qt UI.

<!-- cspell:ignore capenv -->
**Encoding.** `capability_envelope_id = SipHash1-3(AUDIT_HASH_K0,
AUDIT_HASH_K1, encoding)`. The encoding is the tag `tk.capenv` and an encoding
version byte (2), then every field in the order above: integers as fixed-width
little-endian (`u64` ids, `u8` environment), strings as a `u8` length and the
bytes up to the first NUL, then the scope kind (`u8`: model 2, policy 3,
order 4, agent tier 5) and that kind's fields (`account_id` `u32` for an order and `u64`
for a model scope; `currency`, `op`, `side`, `sector`, and `industry` as `u8`;
concentration caps as `u16`; amounts as `i64`; `tier` as `u8`). Adding a
scope kind leaves every existing encoding unchanged and cannot collide with
one, so it keeps the encoding version. A change to the
encoding is a new encoding version, never a silent collision. There is one C
implementation, `tk_capability_envelope_hash()` (`tk_capability_envelope.h`),
and one Zig mirror (`src/tickoni/schema/capability/envelope.zig`) for the
fixtures, kept equal by a parity test.

**Per-record rule.** The header's `capability_envelope_id` is the id of the
request envelope whose capability decision the record records, or 0 when the
record records no capability decision:

| Record | `capability_envelope_id` |
|---|---|
| Payment, agent-request, policy-update and agent-tier-update decisions (tkpoly) | the event's envelope id, stamped on `TkEvent.capability_envelope_id` by tkpoly and copied by tkaudt |
| An upstream verdict tkpoly preserves | 0: tkpoly reached no decision of its own |
| tknorm and tkdedu drops (malformed, duplicate) | 0: the event never reached a capability decision |
| Model call and model denial (tkmodl) | the envelope id of the agent request it serves |
| Agent proposal and denial (tkagnt) | the same id; 0 for a request whose scope is malformed |
| Agent tier change (tkagnt, applying an allowed tier update) | 0: it applies tkpoly's decision and records none of its own; the policy decision record of the same event carries the id |
| Case creation and completion, replay result | 0 |

tkpoly's decision on an agent request, its model record and its agent record
hash the same fields, so all three carry the same id. That links them in the
chain without another field.

### Why Binary And JSONL Both Exist

Tickoni needs two audit encodings because one format is optimized for runtime
correctness and replay discipline, while the other is optimized for operator
inspection and durable export.

Binary audit encoding is the canonical machine format inside the runtime and
replay path. It gives `tkaudt` and `tkrepl` a fixed field order, explicit
record length, early schema-version check, and skip-forward behavior for
unknown future records. That keeps hashing, append ordering, and replay
comparison independent of parser quirks, map key ordering, whitespace, or
string formatting. Binary is for deterministic transport and storage of the
typed audit record itself.

JSONL is the durable text export and operator-facing interchange format. It is
for append-only files, inspection, debugging, offline analysis, and simple
tooling such as `jq`, `rg`, and spreadsheet or notebook import. The JSONL line
keeps the same schema-versioned fields as the binary record, but in a form a
human or generic log-processing tool can read without Tickoni-specific binary
decoders.

These formats do not serve different truths. They are two encodings of the same
typed audit record. The binary form is the runtime canonical form. The JSONL
form is the readable export form. Hashing rules, especially the exclusion of
`timestamp_ns` from `record_hash`, must remain consistent across both so replay
and export inspection describe the same event chain.

## Replay

Replay is a deterministic comparison path. It is not allowed to invoke
privileged external mutations.

Replay comparison must answer:

- Did normalized event hashes match?
- Did deduplication decisions match?
- Did policy decisions match?
- Did audit chain hashes match?
- What was the first divergent event?

Replay command concept:

```bash
tickoni replay capsule synthetic-order-001
```

Expected result shape:

```text
Replay: synthetic-order-001
Event hashes: matched
Dedup decisions: matched
Policy decisions: matched
Audit chain: matched

Result: REPLAY MATCH
```

## Agent Harness

Agents are Phase 2. They operate as controlled workers, not unrestricted actors.

Agents may:

- read permitted evidence
- classify events
- summarize cases
- call approved tools
- draft responses
- propose actions
- request human review

Agents may not directly:

- move money
- post accounting ledger adjustments
- release payouts
- freeze accounts
- change compliance status
- override policy
- access secrets
- delete audit records

Agent workers should be networkless. Model-provider network access belongs
behind `tkmodl`. Tool access belongs behind `tktool` and signed `tkadpt`
instances.

## Tool Broker And Adapters

The tool broker is Phase 2. It normalizes model-native function calls and
MCP-compatible tool requests into the same capability envelope. MCP is an
integration protocol, not a trust boundary.

The broker enforces:

- capability scopes
- environment boundaries
- input validation
- output validation
- rate limits
- data access controls
- audit logging
- policy checks

Signed adapters expand integration reach without expanding agent authority.

## CaseOps Board

The CaseOps Board is Phase 3. It is Tickoni's operational control plane, not a
generic Kanban board.

Each card represents a financial case backed by event data, evidence, agent
actions, policy decisions, approvals, and audit records.

Default V1 columns:

```text
New Event
-> Enriched
-> Agent Reviewed
-> Policy Decision
-> Human Review
-> Action Proposed
-> Resolved
-> Audited
```

## Privileged Actions

Privileged execution is last. Agents never receive direct authority to mutate
money-adjacent systems.

`tkexec` may be added only after policy, audit, replay, approval, and adapter
boundaries are already proven. For accounting ledger integrations such as
the approved execution ledger, only `tkexec` receives ledger network credentials. Replay uses
deterministic mock connector results and never invokes production mutation.

## Sandboxing

Tickoni avoids using Docker as the primary security model for the runtime.
Docker may be useful for development and packaging, but the runtime security
model should be lower-level and explicit.

**Platform parity:** retail Tickoni has the same isolation model on Windows,
macOS and Linux, x86_64 and ARM64. `fd_sandbox_enter` (Firedancer's Linux
sandbox) relies on Linux-only syscalls (namespaces, capabilities, seccomp,
Landlock, keyring, pivot_root), so it is not part of retail Tickoni on any
platform. Linux-only hardening is postponed to a future server-only version.
See [`platform-tiers.md`](platform-tiers.md).

Runtime isolation (all platforms):

- small tile processes, each with its own address space
- explicit network permissions
- shared-memory channels
- bounded resources
- crash-only process design

**CPU placement note:** CPU affinity (`sched_setaffinity` / `cpuset`) is a
Firedancer-thread-model optimization with zero benefit in Tickoni's
process-model. The supervisor does not call any affinity API; tile processes run
with whatever the OS scheduler assigns. Shared-core placement (`shared`) is
Tickoni-owned config policy, visible in metrics/diagnostics, but does not invoke
kernel-level pinning. See [`platform-tiers.md`](platform-tiers.md) for the full
reasoning.

Agent and adapter isolation:

- no production secrets by default
- no direct database mutation from agents
- no direct financial action from agents
- read-only access unless explicitly granted
- writable temporary workspace only
- capability-scoped envelopes
- full tool-call logging
- network access controlled per tile or adapter

## Related Docs

- [Development](../execution/development.md)
- [Build System](../build-system.md)
- [Testing](../execution/testing-tickoni.md)
- [Observability](../execution/observability.md)
- [Telemetry](../execution/telemetry.md)
- [Security](../execution/security.md)
- [Contribution Guide](../execution/contribution/tickoni.md)
