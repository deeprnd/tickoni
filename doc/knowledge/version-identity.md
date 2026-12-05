# Version Identity, Deployment Manifest, and Doctor

**Status:** Decision record. Current as of 2026-12-01
(`doc/execution/plans/release-identity-and-manifest-story.md`).
**History:** first written for V2.21.S3. That version's tiers, demo manifest
and git-at-runtime source check are superseded. Tiers were retired by platform
parity (`platform-tiers.md`; V2.10.S14 audit, MNT-08). The demo manifest was
never built, and is replaced by the deployment manifest below.

Tickoni follows two industry rules:

- **Build once, promote the same artifact.** A binary holds no environment. The
  same release moves from development through staging to production, and each
  deployment is tied to one approved release.
- **Configuration as code.** The environment, and the release a deployment
  approves, come from a versioned deployment manifest. The running system
  records which manifest it ran under.

## 1. Release Identity

Computed once, at build configure time, by `build-lib/lib/release.zig`. It
feeds the Zig `version` module through build options, and from there every
consumer, including the C tiles (section 3). Nothing restates it.

| Field | Source | Example |
|---|---|---|
| `version` | the release tag, as SemVer 2.0.0 | `0.1.3` |
| `version` (dev build) | the next patch after the last `v*` tag, a `dev.<commits since the tag>` pre-release, and the commit as build metadata | `0.1.4-dev.2801+g09775eaf6` |
| `commit` | `git rev-parse HEAD`, in full (40 hex; 64 in a SHA-256 repository) | `09775eaf6…` |
| `dirty` | tracked files changed at build time; dev builds only | `0.1.4-dev.2801+g09775eaf6.dirty` |
| `build kind` | `release` with `-Drelease=true`; otherwise `dev` | `release` |
| `build id` | target triple, optimize mode, first 12 hex of the commit | `x86_64-linux-gnu-debug-09775eaf6a1b` |

A dev build at a tag with a clean tree carries the tag's version. A tag with a
pre-release (`v1.0.0-rc.1`) gives dev builds `1.0.0-rc.1.dev.<n>+g<commit>`,
which sorts after the tag. A repository with no `v*` tag gives
`0.0.0-dev+g<commit>`.

Rules, each a build failure (fail closed):

- **Release builds** (`-Drelease=true`) need HEAD exactly at a `v*` tag, and a
  clean tree.
- **Overrides** `-Dversion` and `-Dcommit` are for builds without git (a source
  archive). They come together, and each is validated: strict SemVer 2.0.0, and
  40 or 64 lowercase hex characters. With git present, an override that
  disagrees with git is refused.
- **Malformed input is refused.** Nothing defaults to `0`. A version longer
  than 63 bytes is refused, because it must fit the audit header.
- **The audit schema version** printed as Policy Schema and Replay Schema comes
  from the build options. A unit test (`test-version`) checks that it equals
  `AUDIT_SCHEMA_VERSION` in `audit_schema.h`.

The build id is not in the audit header: it differs by platform, and the chain
must not.

### `--version`

`tickoni --version` and `tickoni-supervisor --version` print:

```
Tickoni 0.1.4-dev.2801+g09775eaf6
Build: dev
Build ID: x86_64-linux-gnu-debug-09775eaf6a1b
Commit: 09775eaf6a1b2c3d4e5f60718293a4b5c6d7e8f9
OS: Linux x86_64
Policy Schema: 3
Replay Schema: 3
Zig Compiler: 0.18.0-dev.624+b7f2c6d8f
C Compiler: Clang 23.1.2
```

`Build:` is `release` or `dev`, and `dev (dirty)` for a dirty tree. There is
no `Manifest:` line: the manifest is a runtime input of `start-process`, not a
property of the binary.

## 2. Deployment Manifest

A JSON file (strict `std.json`; no new dependency) given to
`tickoni-supervisor start-process <run-dir> --manifest <path>`. There is no
default path and no environment-variable fallback: without `--manifest`, the
process does not start.

```json
{
  "manifest_schema": 1,
  "environment": "staging",
  "release": "09775eaf6a1b2c3d4e5f60718293a4b5c6d7e8f9"
}
```

| Field | Rule |
|---|---|
| `manifest_schema` | integer; only `1` is accepted |
| `environment` | `"development"`, `"staging"` or `"production"` |
| `release` | the full commit this deployment approves. Required for staging and production; optional for development. When present, it must equal the binary's commit. |

The supervisor loads the manifest once, before any workspace or tile exists.
It refuses, naming the reason:

- a file over 16 KiB, or invalid JSON;
- an unknown or duplicate key;
- a wrong type, or an unknown environment;
- a missing required key;
- a missing or mismatched release pin.

The manifest's id is the SHA-256 of its exact bytes, as 64 lowercase hex
characters. Child processes never read the file: the environment and the
manifest id travel to them in `TopologySpec` and the tile configuration
(section 3).

## 3. Audit and Replay

Every audit record tkaudt writes carries, in its header:

| Field | Value | In the record hash |
|---|---|---|
| `version` | the release `version` | yes |
| `release_digest` | the source `commit` | yes |
| `manifest_id` | the manifest's SHA-256 (64 hex) | yes |
| `platform_tier` | host platform, `<os>-<arch>` | no |
| `isolation_tier` | empty | no |

So the same inputs give the same chain on every platform for one release and
one manifest, and a different chain under another release or manifest (owner
decision, 2026-12-01). `release_digest` holds the source commit, not a binary
digest, because binaries differ by platform. The release's provenance maps the
commit to each artifact's SHA-256.

The supervisor writes the release identity, the environment and the manifest
id into `TopologySpec`. A child process refuses a spec whose release identity
differs from its own: it would be a binary from another build. Each tile reads
the values from its own `fd_topo_tile_t` configuration (`tile->tickoni`).

Test oracles do not track the build. The Zig investment fixture chain models
records with fixed identity values, so committed fixtures do not change with
each commit.

## 4. `tickoni doctor`

`tickoni doctor` (text) and `tickoni doctor --json` report the host OS and
architecture, the tool checks, the storage, model and live-execution checks,
and the build:

- `source_build`: `pass` for a release build; `warn` for a dev build, and for a
  dirty tree. This reads the binary's own identity. It no longer runs
  `git describe` in the working directory, which described that directory, not
  the binary.

`doctor` output must not leak secrets: paths may be shown, credentials never.

## 5. Security Considerations

- Release identity comes from the build system and git, not from user input.
  Overrides are validated, and refused when they contradict git.
- The manifest is untrusted input: the read is bounded and the parse strict,
  and every failure stops the process before it has any side effect.
- No identity or configuration value falls back to a default in production
  code.
