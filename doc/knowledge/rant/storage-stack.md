---
adr: "05"
title: "Storage stack — RocksDB for all data, Yamori for analytics"
status: "proposed"
date: "2026-12-02"
authors:
  - "deeprnd"
tags:
  - "platform"
  - "performance"
  - "portability"
supersedes: []
superseded_by: []
related:
  - "ADR-01: Firedancer orchestration reuse"
---

# ADR-05: Storage stack — RocksDB for all data, Yamori for analytics

> Use one embedded key-value store (RocksDB, already in Firedancer) for all
> persistent data — cache, time-series, tabular, audit — and one analytical
> library (Yamori) for computation on top of it. Reject separate databases
> (DuckDB, TigerBeetle, PostgreSQL, SQLite, BadgerDB) and big-data frameworks.

## Decision Summary

In the context of Tickoni's persistent storage needs (ticker cache, ticker
archive, quarterly reports, portfolio state, order history, audit records),
facing the choice between multiple specialized databases versus a unified
approach, we decided to use **RocksDB for all persistent data** with **Yamori
for analytics**, and not **DuckDB + TigerBeetle + PostgreSQL + BadgerDB**,
to achieve **zero new external dependencies, in-process operation, Firedancer
build parity, and consistent cross-platform support**, accepting the tradeoff
that **analytical queries require application-level iteration instead of SQL**,
because **Firedancer already provides RocksDB with LZ4/zstd/snappy support
cross-platform, Tickoni is a terminal app with bounded data (not a big-data
platform), and the HFT model requires in-process low-latency access that any
client-server or external-process database violates.**

## Context and Problem Statement

Tickoni needs persistent storage for several data types:

- **Key-value cache** — portfolio state, order state, config. Needs fast
  per-key access from the hot path (in-process).
- **Time-series archive** — ticker prices (OHLCV, ticks). Needs efficient
  range queries and high write throughput.
- **Tabular data** — quarterly reports, earnings call transcripts, order
  history. Needs document storage and potentially ad-hoc queries.
- **Audit records** — append-only tkaudt entries. Needs sequential iteration
  and content-addressed access.

The architecture docs currently specify **DuckDB for the analytics store**
(market data, backtests, research) and **TigerBeetle for the approved
execution ledger** (balances, transfers, fills). Neither is in the Firedancer
build. Both would be new dependencies.

**Decision question:** What persistent storage stack should Tickoni use — a
unified RocksDB + Yamori approach, or multiple specialized databases?

This decision matters now because every new storage dependency adds build
complexity, platform support burden, and operational overhead. The choice
becomes permanent once tiles are implemented against specific backends.

## Scope

### In scope

- Persistent storage for all Tickoni data types (cache, time-series, tabular,
  audit)
- Analytical computation layer on top of persistent storage
- Cross-platform support (Linux, macOS, Windows, x86_64, ARM64)
- Firedancer build integration (existing RocksDB wiring)
- Embedded/in-process storage model (no external servers)

### Out of scope

- Big-data platforms (Hadoop, Spark, Flink)
- Real-time stream processing
- Distributed databases
- Cloud storage backends
- Database migration tools

## Decision Drivers

1. **Embedded/in-process only.** No server processes, no network hops.
   Firedancer tiles are isolated OS processes — storage must be a library
   linked into each tile, not a separate daemon.

2. **Firedancer build parity.** Storage dependencies must already be wired
   into Firedancer's build system. New dependencies that require adding build
   targets, dependency trees, or cross-platform toolchain configuration are
   rejected.

3. **Cross-platform support.** Linux, macOS, Windows on x86_64 and ARM64.
   The storage library must support all five platform combinations.

4. **HFT latency model.** The hot path (ticker reads, portfolio lookups,
   order state) must be in-process function calls, not network round-trips.
   Sub-microsecond access on the critical path.

5. **Single dependency minimization.** Each additional database adds a
   dependency tree, a build target, a language binding, a maintenance burden,
   and a failure domain. Fewer dependencies = fewer failure modes.

6. **Terminal app data scale.** Tickoni serves individual users with bounded
   portfolios (typically 10-500 tickers, a few years of history, a few dozen
   reports). Data fits in RAM on a laptop. No Hadoop-scale processing needed.

Quality attributes affected:

- Correctness: Deterministic, append-only audit; idempotent writes
- Maintainability: One storage library, one analytical layer
- Portability: Already built by Firedancer for all platforms
- Performance: In-process, zero network hop, LSM-tree sequential writes
- Operability: No server lifecycle, no monitoring, no health checks
- Security: Per-tile isolated storage, file-level confinement

## Constraints and Assumptions

- RocksDB is already built by Firedancer with LZ4/zstd/snappy support
  (`config/extra/with-rocksdb.mk`, `FD_HAS_ROCKSDB`). This is a hard
  constraint — only dependencies already in Firedancer's build are viable.
- Tickoni is a terminal application, not a big-data analytical server. Data
  scale is bounded by individual portfolio sizes.
- Yamori is the planned analytical computation library (pandas/numpy
  equivalent in Zig). It operates on RocksDB data in application space.
- Agents and UI do not connect directly to storage. All data access goes
  through tiles (`tkgate` → tile → storage).
- The HFT model requires in-process, low-latency access. Any storage that
  introduces a server process or network hop is incompatible.

## Considered Options

1. **RocksDB for all data + Yamori for analytics.** One embedded key-value
   store covers cache, time-series, tabular, and audit. Yamori provides
   analytical computation on top.

2. **DuckDB for analytics + TigerBeetle for ledger.** The current architecture
   docs specify two specialized databases: DuckDB (columnar OLAP) for
   analytics and TigerBeetle (double-entry ledger) for financial state.

3. **PostgreSQL as single database.** One embedded SQL database for all
   data types. Full SQL, joins, transactions, ecosystem.

4. **BadgerDB as key-value store.** Go-native LSM-tree key-value store as
   RocksDB alternative, with memory-only or file-backed modes.

## Option Analysis

### Option 1: RocksDB for all data + Yamori for analytics

RocksDB is a C++ embedded key-value store with LSM-tree persistence, column
families, and iterators. Yamori provides analytical computation (aggregations,
resampling, vectorized operations) on top of RocksDB data.

**How it would be implemented:**
- RocksDB instance per tile or shared across tiles, configured via column
  families: `ticks`, `portfolio`, `orders`, `reports`, `transcripts`, `audit`,
  `dcf`.
- Keys encode domain structure (e.g., `ts:NVDA:2024:01:15:10:30:00:1` for
  time-series, `port:1` for portfolio, `audit:42` for audit).
- Values are binary-encoded structs, JSON blobs, or raw bytes depending on
  the domain.
- Yamori reads from RocksDB column families, builds columnar projections,
  runs aggregations and statistical analysis for backtesting and research.
- No SQL engine. Queries are application-level iterators + Yamori
  computations.

**Good, because:**

- Already built by Firedancer cross-platform (Linux/macOS/Windows, x86_64/ARM64)
  with LZ4/zstd/snappy compression. Zero new build wiring.
- In-process. Every RocksDB call is a function call — nanosecond-level access
  on the hot path. Compatible with HFT latency model.
- One dependency. No new build targets, no new language bindings, no new
  server lifecycle to manage.
- LSM-tree makes sequential writes (tick ingestion, audit append, order
  batching) very fast. Column families isolate domains.
- Fits the terminal app data model. Bounded portfolio data fits in RAM.
  RocksDB handles persistence; Yamori handles in-memory computation.
- Per-tile storage isolation. Each tile can open its own RocksDB instance
  or share via column families. No shared-server failure domain.

**Bad, because:**

- No SQL. All queries are application-level key iteration + Yamori computation.
  Ad-hoc queries require writing iteration code.
- No joins. Related data in different column families requires multiple
  lookups.
- No schema validation. RocksDB stores raw bytes. Application code must
  validate value shapes.
- Yamori is a compute library, not a query engine. Complex SQL-like queries
  (multiple joins, window functions, CTEs) would need to be expressed as
  application-level iteration + Yamori operations.

**Neutral or conditional:**

- Time-series data (ticker prices) uses the same key-value model as general
  cache. Keys are lexicographically sorted by timestamp, so range queries
  are efficient (seek to date, iterate forward). No separate time-series
  engine needed.
- Audit records are append-only sequential data. RocksDB sequential iterators
  are the natural access pattern. No special engine needed.
- Quarterly reports and transcripts are documents. Raw file blobs with
  identifier keys. Simple.

**Validation needed:**

- Compile check: RocksDB builds on all five platform combinations via
  Firedancer's existing `with-rocksdb.mk`
- Benchmark: RocksDB read/write latency on the hot path (tick reads,
  portfolio lookups)
- Spike: Yamori integration with RocksDB — can it efficiently scan column
  families and build columnar projections?

### Option 2: DuckDB for analytics + TigerBeetle for ledger

DuckDB is a columnar OLAP database embedded in-process. TigerBeetle is a
double-entry accounting database running as a server process.

**How it would be implemented:**
- DuckDB handles analytics store: market data, backtests, research, portfolio
  state reads, quarterly reports. SQL queries on columnar data.
- TigerBeetle handles ledger: balances, transfers, fills, accounting entries.
  Separate server process with network protocol.
- Each tile connects to DuckDB (embedded) or TigerBeetle (network) as needed.

**Good, because:**

- DuckDB provides full SQL, joins, aggregations, columnar execution.
  Best-in-class analytical performance.
- TigerBeetle provides double-entry accounting semantics, idempotent
  transfers, audit trail. Battle-tested for financial systems.

**Bad, because:**

- Neither is in Firedancer's build. Both require adding new build targets,
  dependency trees, and cross-platform configuration. DuckDB has C++
  dependencies; TigerBeetle has a server process with its own toolchain
  requirements.
- TigerBeetle is a **server process** with a network protocol. Every write
  goes through TCP/Unix socket — milliseconds of latency. Incompatible with
  HFT latency model. Firedancer tiles are in-process; TigerBeetle is
  out-of-process.
- TigerBeetle introduces a new failure domain. If TigerBeetle crashes, all
  tiles lose ledger access. Firedancer's crash-only model per tile is broken.
- Three dependencies (RocksDB for Firedancer + DuckDB + TigerBeetle) instead
  of one. More build complexity, more platform support burden, more
  maintenance.
- TigerBeetle's double-entry model is designed for banks (balance sheets,
  cross-account integrity, overnight reconciliation). Tickoni is not a bank;
  HFT's append-only event model doesn't need double-entry semantics.
- DuckDB is a columnar database with its own file format. It doesn't share
  storage with RocksDB, so data must be duplicated or synchronized between
  the two engines.

**Neutral or conditional:**

- DuckDB is embedded (no server process), so it's compatible with Tickoni's
  process model better than TigerBeetle. But it's still a new dependency with
  no existing Firedancer build wiring.
- TigerBeetle's semantics are correct for financial ledgers, but the
  architecture (server process, network protocol) is wrong for an
  in-process, shared-memory runtime like Firedancer/Tickoni.

**Validation needed:**

- Spike: Can TigerBeetle run on all five platform combinations? Its server
  process model may have platform-specific issues.
- Benchmark: TigerBeetle network latency (TCP/Unix socket round-trip) vs.
  RocksDB in-process calls.
- Build check: Can Firedancer's build system integrate DuckDB and TigerBeetle
  without conflicting with existing dependencies?

### Option 3: PostgreSQL as single database

PostgreSQL is a client-server SQL database with full ACID transactions, joins,
and a rich ecosystem.

**How it would be implemented:**
- PostgreSQL server runs as a separate process.
- All tiles connect via TCP or Unix socket.
- SQL queries handle all data types: cache lookups, time-series range queries,
  tabular reports, transaction history.

**Good, because:**

- Full SQL with joins, aggregations, transactions. One query language for
  all data.
- Rich ecosystem (pgAdmin, ORMs, replication, backup, monitoring tools).
- Mature multi-user concurrent access.
- ACID transactions across multiple tables.

**Bad, because:**

- **Server process.** Every tile access goes through TCP/Unix socket.
  Milliseconds of latency. Incompatible with HFT latency model.
- **Not in Firedancer's build.** PostgreSQL has ~100 build dependencies
  (SSL, zlib, readline, ICU, libxml2, OpenSSL, contrib modules). Adding it
  means pulling in its entire dependency tree and maintaining it cross-platform.
- **Shared failure domain.** PostgreSQL crash kills all tiles. Firedancer's
  per-tile crash-only model is broken.
- **Sandboxing difficulty.** A single server process is harder to confine
  per-tile than per-tile file storage. A compromised tile has access to all
  data through the shared server.
- **Over-engineering for bounded data.** PostgreSQL is designed for
  multi-tenant, multi-user, multi-table applications. Tickoni has bounded
  data (one user's portfolio) and simple access patterns (key lookups, range
  scans). SQL is unnecessary overhead.

**Neutral or conditional:**

- PostgreSQL can run embedded via extensions (e.g., PostGIS), but the core
  is still a server process. The embedded model doesn't eliminate the network
  hop problem.

**Validation needed:**

- Spike: PostgreSQL build on Windows ARM64 (known pain point — MSYS2,
  Cygwin, Windows-specific toolchain issues).

### Option 4: BadgerDB as key-value store

BadgerDB is a Go-native LSM-tree key-value store with memory-only and
file-backed modes.

**How it would be implemented:**
- BadgerDB replaces RocksDB as the key-value store.
- Zig code calls BadgerDB through a C wrapper (Go can produce C shared
  libraries).
- Column families are Badger key prefixes.

**Good, because:**

- LSM-tree model similar to RocksDB. Good for time-series and sequential
  writes.
- Memory-only mode for in-memory caching.
- File-backed mode for persistence.

**Bad, because:**

- **Go language.** BadgerDB is written in Go, not C/C++. Tickoni is Zig with
  C interop via shims. BadgerDB requires a C shared library wrapper, adding
  a Go compilation step to the build. RocksDB is C++ with a C API — directly
  usable via Firedancer's existing shim infrastructure.
- **Not in Firedancer's build.** BadgerDB is not a Firedancer dependency.
  Adding it means building Go toolchain support into Firedancer's build,
  which is a significant change.
- **Less mature than RocksDB.** RocksDB is battle-tested at scale (Facebook,
  TikTok, Firedancer). BadgerDB is smaller, less proven, fewer contributors.
- **Same analytical gap as RocksDB.** BadgerDB is key-value only. Needs
  Yamori for analytics. Same outcome as RocksDB, but with more build
  complexity.

**Neutral or conditional:**

- BadgerDB's memory-only mode is useful for cache, but RocksDB's in-memory
  mode (memtable) already covers this for RocksDB's hot path.

**Validation needed:**

- Spike: Go C shared library production on all five platform combinations.
  Go toolchain cross-compilation is non-trivial.

## Comparison

| Criterion | Weight | Option 1: RocksDB + Yamori | Option 2: DuckDB + TigerBeetle | Option 3: PostgreSQL | Option 4: BadgerDB |
|---|---:|---|---|---|---|
| Embedded/in-process | High | ✅ Direct function calls | DuckDB ✅ / TigerBeetle ❌ | ❌ Server process | ✅ C wrapper |
| Firedancer build parity | High | ✅ Already built | ❌ Neither in build | ❌ Not in build | ❌ Not in build |
| Cross-platform (5 combos) | High | ✅ Already supported | ❌ Unverified | ❌ Painful on Windows ARM64 | ❌ Go toolchain pain |
| HFT latency (hot path) | High | ✅ Nanosecond calls | ❌ TigerBeetle = ms network | ❌ ms network | ✅ C wrapper |
| New dependency count | Med | 0 (uses existing) | +2 (DuckDB + TigerBeetle) | +1 (PostgreSQL) | +1 (BadgerDB) |
| SQL/analytics | Med | ⚠️ Yamori (compute, not SQL) | ✅ DuckDB (full SQL) | ✅ PostgreSQL (full SQL) | ⚠️ Yamori (same as 1) |
| Failure isolation | Med | ✅ Per-tile storage | ⚠️ Shared TigerBeetle | ❌ Shared server | ✅ Per-instance |
| Sandbox isolation | Low | ✅ File-level per-tile | ⚠️ Mixed | ❌ Shared server | ✅ File-level |
| Data scale fit | Low | ✅ Terminal app (bounded) | ✅ But overkill | ✅ But overkill | ✅ But overkill |
| Double-entry semantics | Low | ⚠️ App-level via tkledg | ✅ TigerBeetle native | ⚠️ App-level via SQL | ⚠️ App-level |

## Decision

**We will use RocksDB for all persistent data and Yamori for analytics.**

This is the standing choice for all Tickoni data storage needs. It is not
merely preferred as a tie-breaker; it should be used unless one of the
deviation criteria below applies.

The decisive factor is **Firedancer parity + embedded model**. RocksDB is
already built cross-platform in Firedancer's build, already in-process,
already zero-latency for the hot path. Every alternative either requires new
build wiring, introduces a server process, or adds dependencies outside the
Firedancer ecosystem.

**Rejected alternatives:**

- **DuckDB + TigerBeetle:** rejected because neither is in Firedancer's build,
  TigerBeetle is a server process (incompatible with HFT latency and
  Firedancer's in-process model), and double-entry semantics are unnecessary
  for Tickoni's append-only event model.
- **PostgreSQL:** rejected because it is a server process (millisecond network
  latency, shared failure domain, sandboxing difficulty) and has no Firedancer
  build integration (~100 dependencies).
- **BadgerDB:** rejected because it is a Go library (requires C wrapper, Go
  toolchain in build) and is not in Firedancer's build, while offering no
  advantage over RocksDB for Tickoni's use cases.

## Consequences

### Positive consequences

- Zero new storage dependencies. Uses existing Firedancer RocksDB build.
- In-process storage for all tiles. No server processes, no network hops.
- Consistent cross-platform support (Linux/macOS/Windows, x86_64/ARM64)
  inherited from Firedancer.
- Per-tile storage isolation. Each tile controls its own RocksDB instance or
  column families.
- HFT-compatible latency. Hot path is function calls, not network round-trips.
- Unified data model. All data types (cache, time-series, tabular, audit)
  use the same storage engine. No duplication or synchronization between
  engines.

### Negative consequences

- No SQL engine. All queries are application-level key iteration + Yamori
  computation. Ad-hoc queries require writing iteration code.
- No joins. Related data in different column families requires multiple
  lookups.
- No schema validation. RocksDB stores raw bytes. Application code must
  validate value shapes.
- Yamori must be implemented as a Zig library for analytical computation.
  This is new work (Yamori doesn't exist yet).
- Complex SQL-like queries (multiple joins, window functions, CTEs) would
  need to be expressed as application-level iteration + Yamori operations,
  which is more verbose than SQL.

### Neutral consequences

- Time-series data uses the same key-value model as cache. Keys are
  lexicographically sorted by timestamp, making range queries efficient.
- Audit records use sequential iteration, which is RocksDB's natural access
  pattern.
- Quarterly reports and transcripts are stored as raw document blobs with
  identifier keys. Simple, no special engine needed.

### Security model

Security has two orthogonal concerns: **data at rest** (privacy from
observers) and **authorization** (preventing unauthorized actions). The
database layer addresses the first; the application layer addresses the
second.

#### Data at rest: RocksDB encryption

RocksDB supports encryption at rest via the `rocksdb_encryption` library
using AES-256-GCM. The user provides a password at login; the app derives
an encryption key; RocksDB transparently encrypts all writes and decrypts
all reads.

- **Locked/closed:** data is encrypted on disk. No one can read it without
  the password.
- **Unlocked:** key is in memory, RocksDB transparently decrypts. AES-NI
  on modern CPUs makes the hot-path latency negligible.
- **Compromised process:** the key is in memory, so malware can read it.
  This is the same limit for any software — you cannot protect data from
  the user's own compromised process.

This is the appropriate threat model for a consumer terminal app: protects
against casual observers and other users on the same machine. Does not
claim to protect against process-level compromise (no software does).

#### Authorization: application layer, not storage layer

Encrypting the database does NOT prevent someone with an unlocked app from:
- Making unauthorized LLM API calls (using the stored API key)
- Placing trades through a broker connection
- Reading sensitive information (portfolio, positions, PnL)

**These are authorization problems, not storage problems.** The solution is
the application-layer capability model:

1. **Session identity stamped at tkterm.** When a user logs in through
   `tkterm`, authentication happens at the UI layer. `tkterm` stamps every
   event with session identity (`actor_id`, `role`, `workflow`). This
   identity flows through the event pipeline to `tkpoly` for capability
   envelope evaluation.

2. **Capability envelopes enforced by tkpoly.** Every action — model call,
   broker request, portfolio mutation — passes through `tkpoly` which
   checks capability scope, limits, rate, environment, and required
   approval. `tkpoly` returns `allow`, `deny`, `require_approval`,
   `require_more_evidence`, or `escalate`. The database stores data keyed
   by domain (ticker, portfolio, order), not by user identity — the access
   control decision is made *before* a tile reads or writes.

3. **Tile-level access control.** Each tile opens its own RocksDB instance
   (or shares column families via the supervisor). A tile cannot bypass
   `tkpoly` to read or write data. The tile's RocksDB instance is a
   capability-scoped storage resource.

4. **LLM API key protection.** API keys are stored encrypted at rest
   (same RocksDB encryption as all user data). Access to the LLM server
   goes through `tkmodl` which enforces model allowlist, context limit,
   retry limit, token budget, attribution, audit, and replay substitution.
   Even with an unlocked app, the user cannot make unlimited model calls
   — `tkmodl` enforces budgets and audit.

5. **Broker connection protection.** Broker credentials are stored encrypted
   at rest. Broker actions go through `tkadpt` → `tkexec` with signed action
   envelopes, human approval gates, deterministic action IDs, before/after
   audit records, and read-back reconciliation. The broker adapter only
   accepts pre-approved requests.

6. **Agents never access storage directly.** Agents operate through
   `tktool` → `tkadpt` → tile. They cannot open a RocksDB instance
   directly. All data access goes through tiles that enforce capability
   envelopes. This is a hard boundary.

This model is cleaner than server-process databases where auth is split
between the DB server (connection-level auth) and the application
(row-level permissions). Here, auth is in one place: the application layer.
The storage encrypts data at rest; the tiles enforce authorization.

### Risks and mitigations

| Risk | Likelihood | Impact | Mitigation | Owner |
|---|---|---|---|---|
| Yamori doesn't provide needed analytical capabilities | Med | Med | Start with simple aggregations; add features as needed. If Yamori is insufficient, evaluate DuckDB as a Yamori *complement* (not replacement) for specific queries. | Tickoni team |
| Complex ad-hoc queries are too verbose without SQL | Med | Low | CaseOps and agent tooling have bounded query patterns. Document common query patterns and encapsulate them in tile methods. | CaseOps team |
| RocksDB compaction latency spikes affect read performance | Low | Low | Tune compaction settings per column family. Time-series data can use smaller compaction windows. | Tile owners |
| Yamori + RocksDB integration is complex | Med | Low | Start with simple column family scans. Add columnar projections incrementally. | Yamori team |
| RocksDB files accessible to other OS users | Low | Low | Create data directory in user-specific location (`~/.tickoni/`) with restrictive file permissions (0700). | Deployment |

## Implementation Plan

- Register RocksDB column families for each data domain: `ticks`, `portfolio`,
  `orders`, `reports`, `transcripts`, `audit`, `dcf`.
- Implement per-tile RocksDB open/close lifecycle (tile init opens, tile
  halt closes).
- Define key encoding conventions per domain (time-series: `ts:KEY:TIMESTAMP`;
  tabular: `DOMAIN:IDENTIFIER`; audit: `audit:SEQUENCE`).
- Implement Yamori integration with RocksDB: column family scanners,
  columnar projection builder, aggregation primitives.
- Update architecture docs to reflect RocksDB as the sole storage engine.
- Remove DuckDB and TigerBeetle references from architecture docs.
- Implement `tkledg` tile on RocksDB for the ledger (double-entry model
  implemented in application code, not via TigerBeetle).

Migration/backward compatibility:

- No existing persistent data. This is a greenfield decision.
- Architecture docs will be updated to reflect the decision.
- Tiles that currently reference DuckDB or TigerBeetle will be updated to
  use RocksDB.

Operational impact:

- No server lifecycle to manage. RocksDB is a library, not a daemon.
- Per-tile RocksDB instances are isolated. Tile crash does not affect other
  tiles' storage.
- No monitoring or health checks needed for storage.

## Confirmation

- Tests: Unit tests for RocksDB column family operations. Property tests for
  key encoding/decoding. Yamori integration tests for columnar projections.
- Review gates: Code review for any tile that accesses RocksDB directly.
- Build/CI checks: Verify RocksDB builds on all five platform combinations
  via Firedancer's existing `with-rocksdb.mk`. Verify Yamori compiles on all
  platforms.
- Observability: Per-column-family read/write metrics exported via the metric
  tile. RocksDB statistics (compaction, cache hit rate) visible in tile
  diagnostics.

## Deviation Criteria

A future implementation may deviate from this decision only when at least one
of these conditions applies:

- **Yamori cannot provide a needed analytical capability** that is not
  achievable through application-level iteration + RocksDB iterators. If
  Yamori is insufficient for a specific query pattern, DuckDB may be added
  as a *complement* for that specific use case (not a replacement for
  RocksDB). Each deviation must be a targeted addition, not a wholesale
  replacement.
- **The data scale fundamentally changes** from bounded portfolio data to
  market-wide analytics (e.g., Tickoni becomes a data platform serving
  thousands of users with full-market datasets). This would require a
  separate ADR.
- **A proven, Firedancer-integrated storage library** becomes available that
  offers a clear advantage over RocksDB for a specific data domain. The
  library must be in Firedancer's build, not an external addition.

Each deviation must record:
- why the default does not apply;
- which alternative is being used;
- who approved the deviation;
- how correctness and compatibility are verified;
- whether the deviation is temporary or permanent.

## Related Decisions and References

- ADR-01: Firedancer orchestration reuse
- [tile-topology.md](../knowledge/tile-topology.md) — tile storage ownership
- [tile-delivery-status.md](../execution/tile-delivery-status.md) — link/ownership
- AGENTS.md — storage roles (Markdown, DuckDB, TigerBeetle → update to reflect RocksDB)
- Firedancer RocksDB build: `config/extra/with-rocksdb.mk`
- `src/app/ledger/main.c` — existing RocksDB usage pattern in Firedancer

## Authoring Checklist

- [x] The decision question is explicit
- [x] All seriously considered options are named (RocksDB+Yamori, DuckDB+TigerBeetle, PostgreSQL, BadgerDB)
- [x] The chosen option is stated as an actionable rule
- [x] Rejected options are rejected for specific reasons
- [x] Consequences include real costs, not just benefits
- [x] Deviations are explicit when the default is not universal
- [x] Validation/confirmation is concrete enough to test
- [x] Links to related decisions and references are included
- [x] Instructional placeholder text has been removed
