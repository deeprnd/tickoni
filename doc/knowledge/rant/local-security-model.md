---
adr: "06"
title: "Local-only security model — no server-side auth, per-user RocksDB, Firedancer crypto"
status: "proposed"
date: "2026-12-02"
authors:
  - "deeprnd"
tags:
  - "security"
  - "platform"
  - "correctness"
supersedes: []
superseded_by: []
related:
  - "ADR-05: Storage stack — RocksDB for all data, Yamori for analytics"
---

# ADR-06: Local-only security model — no server-side auth, per-user RocksDB, Firedancer crypto

> Tickoni runs entirely locally: no server-side authentication, no central
> authority, no database-level authorization. Each user gets a per-user RocksDB
> directory encrypted with AES-256-GCM, keyed by a user-provided password.
> All API keys and tokens are stored encrypted in RocksDB. Authentication
> and authorization are enforced at the application layer (tkterm → tkpoly →
> tiles), not at the storage layer. Firedancer's existing crypto library
> (AES, SHA-256/512, HMAC, Ed25519, OpenSSL for PBKDF2) provides all
> cryptographic primitives.

## Decision Summary

In the context of Tickoni's security model for a single-user terminal app
on a personal machine, facing the choice between a server-side auth model
and a local-only model, we decided to use **no server-side authentication
or authorization**, per-user encrypted RocksDB directories, and
**Firedancer's existing crypto library** for all cryptography, to achieve
**zero new server dependencies, zero network hops for auth, consistent
with Firedancer's process-oriented model, and simplicity of a single
machine trust boundary**, accepting the tradeoff that **we cannot protect
data from the user's own compromised process** and that **multi-tenancy
requires separate processes/instances**, because **Tickoni is a consumer
terminal app, not a multi-tenant service, and the threat model (protecting
data from casual observers and other users on the same machine) is fully
served by local encryption + application-layer authorization.**

## Context and Problem Statement

Tickoni is a terminal application for individual investors. Each user runs
it on their own machine. The security concerns are:

1. **Privacy from casual observers** — Other users on the same machine
   should not be able to read portfolio data, positions, or PnL.
2. **API key protection** — LLM API keys and broker credentials stored
   on disk should not be readable without the user's password.
3. **Authorization** — Even with an unlocked app, actions (model calls,
   broker trades, portfolio mutations) should be governed by capability
   envelopes checked by `tkpoly`.
4. **Broker connection safety** — Broker credentials and actions require
   signed envelopes, human approval, audit, and read-back.

**Decision question:** What is Tickoni's authentication and authorization
model — server-side auth with a central authority, or local-only auth
with per-user encrypted storage?

This decision matters now because it determines the entire trust model:
where credentials live, where auth happens, what infrastructure is needed,
and what the threat model actually covers.

## Scope

### In scope

- Per-user RocksDB directory with AES-256-GCM encryption at rest
- Password-based key derivation (PBKDF2 via OpenSSL)
- All API keys and tokens stored encrypted in RocksDB
- Application-layer authentication (tkterm) and authorization (tkpoly)
- Firedancer crypto library integration (AES, SHA, HMAC, Ed25519, OpenSSL)
- Single-machine trust model (protects against other users on the same
  machine, not against process-level compromise)

### Out of scope

- Multi-user server authentication (LDAP, OAuth, SSO for server-side auth)
- Multi-tenancy (one machine, multiple users) — handled by separate
  processes/instances
- Hardware security modules (HSM), TPM, or secure enclave integration
- Network-based authentication (the app does not contact any server for
  auth purposes)
- Zero-knowledge proofs or advanced cryptographic protocols

## Decision Drivers

1. **No server-side auth.** Tickoni is a local terminal app. No auth
   server, no central authority, no network hop for authentication.
   The app authenticates the user locally.

2. **Per-user isolation.** Each user gets their own RocksDB directory,
   encrypted with their own password. Data from one user is never mixed
   with another user's data.

3. **Firedancer crypto.** All cryptography uses Firedancer's existing
   `src/ballet/` library and OpenSSL (already wired via `with-openssl.mk`).
   No new crypto dependencies.

4. **Encrypted API keys/tokens.** LLM API keys, broker credentials, and
   all sensitive tokens are stored encrypted in RocksDB. The encryption
   key is derived from the user's password and held in memory.

5. **Application-layer auth.** Authentication (who the user is) happens
   at tkterm. Authorization (what actions are allowed) happens at tkpoly.
   Neither happens at the storage layer.

6. **Single-machine threat model.** Protects against casual observers and
   other users on the same machine. Does not claim to protect against
   process-level compromise (no software does).

Quality attributes affected:

- Correctness: Deterministic key derivation; no randomness in encryption
- Maintainability: No server processes, no auth infrastructure
- Portability: Firedancer crypto already cross-platform
- Performance: AES-NI makes encryption negligible on hot path
- Operability: No server lifecycle, no auth infrastructure to deploy
- Security: Data at rest encrypted; authorization enforced at tile layer

## Constraints and Assumptions

- Firedancer's `src/ballet/` crypto library and OpenSSL (via `with-openssl.mk`)
  are available cross-platform (Linux/macOS/Windows, x86_64/ARM64). This is
  a hard constraint — all crypto must use existing libraries.
- Tickoni is a single-user terminal app. Each instance serves one user.
  Multi-tenancy (multiple users on one machine) is not a requirement.
- The app runs on the user's personal machine. The user has full control
  over the hardware and OS.
- Process-level compromise (malware running as the same user) cannot be
  prevented by any software. This is acknowledged and accepted.
- API keys and broker credentials are sensitive data that must be
  protected at rest, even from the machine owner (e.g., family member).

## Considered Options

1. **Local-only auth, per-user encrypted RocksDB.** No server. Per-user
   RocksDB directory encrypted with AES-256-GCM. Password derived from
   user input via PBKDF2. Firedancer crypto for all cryptography.

2. **Server-side auth with local DB.** Auth server handles authentication.
   Local RocksDB stores data. API keys/tokens managed by server.

3. **Local DB without encryption.** Password protects the app UI only.
   RocksDB files are not encrypted. API keys/tokens stored in plain text
   (or OS keychain).

## Option Analysis

### Option 1: Local-only auth, per-user encrypted RocksDB

Per-user RocksDB directory with AES-256-GCM encryption at rest. User
provides a password at login. PBKDF2 derives the encryption key. Firedancer
crypto library handles AES-GCM, SHA-256/512, HMAC, Ed25519.

**How it would be implemented:**

- **Per-user directory:** `~/.tickoni/<username>/` with 0700 permissions.
  RocksDB instance opened with encryption filter.
- **Key derivation:** PBKDF2-SHA256 via OpenSSL (`EVP_BytesToKey` or
  `PKCS5_PBKDF2_HMAC`) with salt stored in memory only (not on disk).
  Iterations: 100,000 (reasonable for desktop, not interactive).
- **Encryption filter:** RocksDB `rocksdb_encryption` library with
  AES-256-GCM. Transparent encrypt/decrypt on all reads/writes.
- **Crypto library:** Firedancer `src/ballet/` for AES-GCM, SHA, HMAC,
  Ed25519. OpenSSL for PBKDF2.
- **API key storage:** LLM API keys, broker credentials stored as
  encrypted blobs in RocksDB. Encrypted by the same AES-256-GCM key.
  `tkmodl` reads LLM keys; `tkadpt`/`tkexec` reads broker credentials.
  Keys are never exposed to agents, never logged, never passed to `tkgate`.

**Good, because:**

- No server processes. No auth infrastructure. Zero new dependencies.
- Per-user isolation. Each user's data is encrypted with their own key.
- API keys/tokens protected at rest. Even if someone copies the RocksDB
  files, they cannot read the keys without the password.
- Firedancer crypto is battle-tested (used in Solana validator infrastructure).
- AES-NI makes encryption negligible on the hot path.
- Application-layer auth is clean: tkterm authenticates, tkpoly authorizes.
  No split trust between DB server and app.

**Bad, because:**

- Process-level compromise is not preventable. If malware is running as
  the same user, it can read memory (the encryption key is there).
- No multi-tenancy. One user per process/instance. If multiple users need
  the same machine, they need separate instances.
- Password recovery is not built in. If the user forgets their password,
  the data is gone (no server to reset it).

**Neutral or conditional:**

- Firedancer's AES implementation has both reference and AES-NI variants.
  On ARM64, the reference path is used. Performance is still good (AES-GCM
  is fast even in software).
- PBKDF2 iterations (100,000) add ~100ms to login. This is acceptable
  for a local app login, not for per-request auth.

**Validation needed:**

- Compile check: Firedancer AES-GCM and OpenSSL PBKDF2 build on all five
  platform combinations.
- Benchmark: PBKDF2 login latency (<500ms). AES-GCM hot-path latency
  (<10us per read/write with AES-NI).
- Spike: RocksDB encryption filter integration with Firedancer's build.

### Option 2: Server-side auth with local DB

Auth server handles authentication. Local RocksDB stores data. API
keys/tokens managed by server.

**How it would be implemented:**

- Separate auth server (HTTP endpoint).
- App authenticates by contacting the server.
- Server manages API keys, rate limits, budgets.
- Local RocksDB stores data, possibly encrypted with a server-provided key.

**Good, because:**

- Centralized auth management (single source of truth for credentials).
- Server can enforce rate limits, budgets, and policy across multiple
  client instances.
- Password reset is possible (server holds the credentials).

**Bad, because:**

- **Server process.** Adds an entire new service lifecycle. Firedancer
  tiles are in-process; auth server would be out-of-process.
- **Network hop.** Every auth check requires a network call. Adds latency
  and a new failure domain.
- **New dependency.** Auth server is not in Firedancer's build. Would
  require a new language, framework, and build target.
- **Over-engineering for single-user.** A consumer terminal app running
  on one machine doesn't need server-side auth. The local model covers
  the threat model.
- **Split trust.** Auth happens in two places: app (local) and server
  (remote). This is the complexity we're trying to avoid.

**Neutral or conditional:**

- Server-side auth is appropriate for multi-tenant services. Not for
  single-user terminal apps.

**Validation needed:**

- Spike: Auth server design and implementation (out of scope for this ADR).

### Option 3: Local DB without encryption

Password protects the app UI only. RocksDB files are not encrypted.
API keys/tokens stored in plain text (or OS keychain).

**How it would be implemented:**

- No encryption at rest.
- Password shown on login screen, but only gates the UI, not the DB.
- API keys stored in plain text or OS keychain (Keychain Access on macOS,
  Windows Credential Manager, libsecret on Linux).

**Good, because:**

- Simplest implementation. No crypto, no key management.
- No login latency. No key derivation.

**Bad, because:**

- **No data at rest protection.** Anyone with access to the machine can
  read the RocksDB files directly. Portfolio data, positions, PnL are
  all visible.
- **No API key protection.** LLM API keys in plain text can be copied
  and used by anyone. Broker credentials in plain text can be stolen
  and used to place unauthorized trades.
- **OS keychain is not a security boundary.** Keychain access requires
  user approval on macOS. Credential Manager requires admin access on
  Windows. libsecret requires a running desktop session on Linux. None
  of these protect against a determined attacker on the same machine.
- **Violates the privacy requirement.** The user specifically asked for
  app-level locking and data protection.

**Neutral or conditional:**

- OS keychain provides some protection against casual observation. But
  it does not meet the user's explicit requirement for app-level locking
  and encrypted API key storage.

**Validation needed:**

- None. This option is rejected outright.

## Comparison

| Criterion | Weight | Option 1: Local encrypted | Option 2: Server auth | Option 3: No encryption |
|---|---:|---|---|---|
| No server dependency | High | ✅ None | ❌ New server | ✅ None |
| Per-user data isolation | High | ✅ Per-user dir + encryption | ✅ Server-enforced | ❌ No encryption |
| API key protection at rest | High | ✅ Encrypted in RocksDB | ✅ Managed by server | ❌ Plain text |
| Firedancer build parity | High | ✅ Existing crypto libs | ❌ New server | ✅ None |
| Single-machine threat model | High | ✅ Covers it | ✅ Covers it | ⚠️ Partial (UI only) |
| Process-level compromise | Med | ⚠️ Not preventable | ⚠️ Not preventable | ⚠️ Not preventable |
| Multi-tenancy | Med | ❌ Separate instances | ✅ Built in | ❌ Not relevant |
| Implementation complexity | Med | Low (use existing libs) | High (new server) | Lowest |
| Login latency | Low | ~100ms (PBKDF2) | Network hop | Zero |

## Decision

**We will use local-only authentication with per-user encrypted RocksDB,
all cryptographic primitives provided by Firedancer's existing library
and OpenSSL.**

This is the standing choice for all Tickoni security needs. It is not
merely preferred as a tie-breaker; it should be used unless one of the
deviation criteria below applies.

The decisive factor is **threat model alignment**. Tickoni is a single-user
terminal app. The threat model is protecting data from casual observers and
other users on the same machine. No server-side auth is needed to cover this
threat. Per-user encrypted RocksDB covers it completely. Adding a server
only adds complexity without expanding the threat model protection (process-
level compromise is unpreventable with or without a server).

**Rejected alternatives:**

- **Server-side auth:** rejected because it adds a server process, network
  hop, new dependency, and split trust for a threat model that is fully
  served by local encryption + application-layer authorization.
- **Local DB without encryption:** rejected because it provides no data-at-rest
  protection for portfolio data or API keys. Violates the explicit requirement
  for app-level locking and encrypted credential storage.

## Consequences

### Positive consequences

- No server-side infrastructure. Zero new dependencies beyond Firedancer.
- Per-user data isolation. Each user's data encrypted with their own key.
- API keys and broker credentials protected at rest. Encrypted in RocksDB.
- Firedancer crypto is battle-tested. AES-GCM, SHA-256, HMAC, Ed25519
  already used in Solana validator infrastructure.
- Application-layer auth is clean. tkterm authenticates, tkpoly authorizes.
  No split trust between storage and application.
- AES-NI makes encryption negligible on the hot path.

### Negative consequences

- No password recovery. If the user forgets their password, data is lost.
- No multi-tenancy. One user per process/instance.
- Process-level compromise is unpreventable. The encryption key is in
  memory while the app is unlocked.
- Password recovery is not built in. If the user forgets their password,
  the data is lost.

### Neutral consequences

- PBKDF2 iterations (100,000) add ~100ms to login. Acceptable for local
  app login.
- On ARM64, AES-GCM uses the reference path (no AES-NI). Performance is
  still good but not as fast as x86_64 with AES-NI.

### Risks and mitigations

| Risk | Likelihood | Impact | Mitigation | Owner |
|---|---|---|---|---|
| PBKDF2 login latency exceeds acceptable threshold | Low | Low | Tune iterations based on benchmark results. 100k is a starting point. | Tickoni team |
| User forgets password, loses data | Med | High | Document clearly that password is the only recovery method. Consider optional backup key derivation (e.g., export a recovery key during setup). | Product |
| ARM64 AES-GCM performance is slow | Low | Low | Reference path is still fast enough for Tickoni's data volume. Benchmarks will confirm. | Tile owners |
| Firedancer crypto doesn't build on one platform | Low | Med | Fire danger. Firedancer already builds AES, SHA, HMAC, Ed25519 cross-platform. OpenSSL is available everywhere. | Build team |

## Implementation Plan

- Add `rocksdb_encryption` library to Firedancer's build (if not already
  present; it is a RocksDB subdirectory, so it should build alongside
  RocksDB).
- Integrate Firedancer's `src/ballet/aes/` (AES-256-GCM) and OpenSSL
  (`with-openssl.mk`) into Tickoni's Zig code via C ABI shim.
- Implement per-user RocksDB directory creation (`~/.tickoni/<username>/`)
  with 0700 permissions.
- Implement PBKDF2 key derivation: salt stored in memory only, 100k
  iterations, SHA-256. Derive 32-byte AES key.
- Configure RocksDB encryption filter with derived key. Transparent
  encrypt/decrypt on all reads/writes.
- Implement API key storage: encrypted blobs in RocksDB. `tkmodl` reads
  LLM keys; `tkadpt`/`tkexec` reads broker credentials.
- Implement app lock/unlock: lock wipes key from memory and closes
  RocksDB handles. Unlock requires password entry.

Migration/backward compatibility:

- No existing persistent data. This is a greenfield decision.
- New users get encrypted directories. Existing data (if any) needs
  migration (out of scope for initial implementation).

Operational impact:

- No server lifecycle. No auth infrastructure.
- Per-user data directories are isolated. No shared state between users.
- Password recovery is user responsibility (documented clearly).

## Confirmation

- Tests: Unit tests for PBKDF2 key derivation (deterministic output for
  same input). AES-GCM encrypt/decrypt round-trip tests. RocksDB
  encryption filter read/write tests.
- Review gates: Code review for any code that handles encryption keys.
- Build/CI checks: Verify Firedancer AES, SHA, HMAC, Ed25519, and
  OpenSSL PBKDF2 build on all five platform combinations.
- Observability: Login latency metrics exported via the metric tile.

## Deviation Criteria

A future implementation may deviate from this decision only when at least
one of these conditions applies:

- **Multi-tenancy becomes a requirement** (one machine, multiple users
  with separate auth). This would require a separate ADR evaluating
  per-process isolation vs. server-side auth.
- **Hardware security integration** (TPM, secure enclave, HSM) becomes
  a requirement for compliance reasons. This would require a separate ADR.
- **Process-level compromise protection** becomes a requirement (e.g.,
  Tickoni runs on untrusted infrastructure where the machine owner is
  the threat). This would require a separate ADR evaluating remote
  attestation or split-key encryption.

Each deviation must record:
- why the default does not apply;
- which alternative is being used;
- who approved the deviation;
- how correctness and compatibility are verified;
- whether the deviation is temporary or permanent.

## Related Decisions and References

- ADR-05: Storage stack — RocksDB for all data, Yamori for analytics
- [security.md](../../execution/security.md) — Tickoni security model
- [architecture.md](../../knowledge/architecture.md) — Storage roles
- AGENTS.md — No direct database access for agents
- Firedancer AES: `src/ballet/aes/` (AES-GCM, AES-NI)
- Firedancer SHA: `src/ballet/sha256/`, `src/ballet/sha512/`
- Firedancer HMAC: `src/ballet/hmac/`
- Firedancer Ed25519: `src/ballet/ed25519/`
- Firedancer Hash: `src/ballet/hash/`
- OpenSSL: `config/extra/with-openssl.mk` (PBKDF2 via EVP)

## Authoring Checklist

- [x] The decision question is explicit
- [x] All seriously considered options are named (local encrypted, server auth, no encryption)
- [x] The chosen option is stated as an actionable rule
- [x] Rejected options are rejected for specific reasons
- [x] Consequences include real costs, not just benefits
- [x] Deviations are explicit when the default is not universal
- [x] Validation/confirmation is concrete enough to test
- [x] Links to related decisions and references are included
- [x] Instructional placeholder text has been removed
