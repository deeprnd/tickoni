# SEC-18 — Payment-pipeline config decoded by raw memory copy

## Problem

`readProcessConfig` in `tiles/payment_pipeline/process.zig` reads a
supervisor-written `payment_pipeline.config` file into a non-`extern` Zig
struct via raw `std.mem.asBytes()` memory copy (lines 53-63). The struct
contains `bool`, `?` optionals and nested structs with enum fields — values
whose bit patterns are only well-defined when the struct layout is
explicit. The file is written with default permissions (no `0600`).

Three specific issues:

**1. Struct layout is unspecified.** `ProcessConfigFile` and
`ProcessRuntimeConfig` are plain Zig structs. The compiler may insert padding
between `bool inject_malformed`, `?DuplicateConfig`, and `?ModelRequestSource`
at any offset. A file written by one compiler version may not round-trip
cleanly through another — padding bytes on read may contain non-zero garbage
that gets silently materialized into fields.

**2. No per-field validation on read.** The function checks file length,
magic, and version — but nothing about the config payload itself. If a stray
or corrupted file passes those three checks (same magic, same version, same
byte count), invalid bit patterns in `bool`, `?` optionals, or nested enum
fields become undefined behavior without any detection. Compare with
`LaunchSpec.readFromFile` (v2.10.S8.T1) which validates `shmem_path_len`,
`in_cnt`/`out_cnt` bounds, and `std.enums.fromInt()` on the
`AllocGuardSelfTest` enum backing value.

**3. File written with default permissions.** The supervisor calls
`writeProcessConfig` (via `rt.file_io.createFile()`) which uses default mode.
The file lives in the run directory and contains the dispatch template
source used by tkdisp for every payment event. Any other user on the system
could read or tamper with it. The runtime already has
`createOwnerOnlyFile()` (`file_io.zig:37`) used for replay captures.

## Why this matters

- **Silent data corruption.** A corrupted or stray config file that passes
  magic/version/size checks materializes garbage into `bool`, `null` optionals,
  or nested enums. The C tile receives a dispatch template with invalid tier
  or shape values — no error is raised, the template is silently wrong.
- **Cross-compiler/layout fragility.** Same binary, different Zig compiler
  versions, different padding. The round-trip is fragile.
- **File accessibility.** Any process on the system can read or overwrite the
  dispatch template. In a multi-tenant environment this is an unauthorized
  configuration vector.

## Scope

- **Writer:** `supervisor.zig:747` — writes `payment_pipeline.config` via
  `writeProcessConfig()`.
- **Reader:** `tile_main_config.zig:110` — `loadDispatchTemplate()` calls
  `readProcessConfig()` before the C harness starts.
- **Only tkdisp consumes this config.** tkpoly no longer reads it (SEC-12).
  The config is test-build-only (guarded by `rt.test_build.enabled` at line
  111).

## Recommended fix

Three changes, minimal and following existing patterns.

### Change 1: `process.zig` — make the file struct `extern`

Replace the plain struct at `process.zig:40-44` with an `extern (align(1))`
struct that guarantees fixed, portable layout with no padding:

```zig
pub const ProcessConfigFile = extern (align(1)) struct {
    magic_field: u32 = process_config_magic,
    version_field: u16 = process_config_version,
    cfg: ProcessRuntimeConfig,
};
```

This is the same Firedancer pattern used for all wire formats. The
`align(1)` prevents any trailing padding.

`ProcessRuntimeConfig` (which is `PaymentPipelineConfig` at `runtime.zig:43`)
must also be `extern (align(1))` since it is the nested payload:

```zig
pub const PaymentPipelineConfig = extern (align(1)) struct {
    event_count: u64 = 10_000,
    queue_depth: usize = 64,
    policy_limit_cents: i64 = 100_000,
    duplicate: ?DuplicateConfig = null,
    inject_malformed: bool = false,
    dispatch_template: ?ModelRequestSource = null,
};
```

### Change 2: `process.zig` — add per-field validation on read

Follow the `LaunchSpec.readFromFile` pattern. After the magic/version/size
checks, validate every runtime field:

```zig
pub fn readProcessConfig(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !ProcessRuntimeConfig {
    var file = try rt.file_io.openFile(io, dir, sub_path);
    defer file.close(io);
    var file_struct: ProcessConfigFile = undefined;
    const buf = std.mem.asBytes(&file_struct);
    const n = try file.readPositionalAll(io, buf, 0);
    if (n != @sizeOf(ProcessConfigFile)) return error.ProcessConfigTruncated;
    if (file_struct.magic_field != process_config_magic) return error.ProcessConfigBadMagic;
    if (file_struct.version_field != process_config_version) return error.ProcessConfigUnsupportedVersion;

    // Per-field validation (SEC-18)
    const cfg = file_struct.cfg;
    if (cfg.event_count > 1_000_000) return error.ProcessConfigMalformed;
    if (cfg.queue_depth == 0 or !std.math.isPowerOfTwo(cfg.queue_depth))
        return error.ProcessConfigMalformed;
    if (cfg.policy_limit_cents < 0) return error.ProcessConfigMalformed;
    if (cfg.duplicate) |dup| {
        if (dup.offset == dup.source) return error.ProcessConfigMalformed;
    }
    return cfg;
}
```

Also update the existing "rejects a bad magic" test to verify the new
`ProcessConfigMalformed` error path.

### Change 3: `supervisor.zig` — use `createOwnerOnlyFile`

Replace the `createFile` call in `writeProcessConfig` with
`createOwnerOnlyFile`:

```zig
// In process.zig:
pub fn writeProcessConfig(cfg: ProcessRuntimeConfig, io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !void {
    const file_struct = ProcessConfigFile{ .cfg = cfg };
    var file = try rt.file_io.createOwnerOnlyFile(io, dir, sub_path);
    defer file.close(io);
    try file.writePositionalAll(io, std.mem.asBytes(&file_struct), 0);
}
```

This is a one-line change that reuses the existing
`rt.file_io.createOwnerOnlyFile()` helper (already used for replay captures).

## Verification

1. **Unit tests pass:** `just test-unit-tk` — verify the existing
   round-trip test still passes (layout is identical, just now guaranteed
   explicit), the truncated-file test still passes, and the bad-magic test
   still passes.
2. **Integration lane:** `just test-integration-tk` — verify tkdisp still
   receives the dispatch template correctly and the investment workflow
   integration tests pass. The validation adds constraints that are already
   satisfied by the test fixtures.
3. **File permissions:** Verify `payment_pipeline.config` is created with
   `0600` mode: `ls -la <run-dir>/payment_pipeline.config`.

## Risk assessment

- **Very low risk.** The struct layout does not change — the compiler produces
  the same binary layout for identical source. The `extern (align(1))`
  declaration only *documents* the layout the compiler already used; it does
  not *change* it. All existing tests round-trip unchanged.
- **Validation is conservative, not disruptive.** `event_count ≤ 1_000_000`,
  `queue_depth` power-of-two, `policy_limit_cents ≥ 0`, and
  `duplicate.offset ≠ duplicate.source` are all invariants the test fixtures
  already satisfy. No valid run is affected.
- **File permissions tighten, not change behavior.** `createOwnerOnlyFile`
  uses the same create-path logic as `createFile`, just with `0o600` mode.
  The supervisor already runs as the only user in the run directory.
- **No schema change.** `ProcessRuntimeConfig` is `PaymentPipelineConfig`
  (stack-allocated, no heap pointers). No field is added or removed.

## Implementation notes (deviations from the recommended fix)

- **Change 1 could not be applied as written.** `extern (align(1)) struct` is
  not Zig syntax, and an `extern struct` cannot hold a non-pointer optional
  (`?DuplicateConfig`, `?ModelRequestSource`: "non-pointer optionals have no
  guaranteed in-memory representation"). Making `PaymentPipelineConfig` extern
  would have meant replacing its optionals throughout the thread-mode runtime.
  Instead `process.zig` defines its own on-disk record, `ProcessConfigFile`: an
  `extern struct` of fixed-width integers (a flag byte per `bool`/optional, the
  backing integer per enum, one reserved byte) whose field sizes sum to its
  size, checked at comptime, so there is no implicit padding. `encode`/`decode`
  convert field by field; `PaymentPipelineConfig` and `ModelRequestSource` are
  unchanged.
- **The layout does change**, contrary to "Risk assessment": Zig may reorder an
  auto-layout struct, so the explicit record is a new format. The version is
  bumped to 9.
- **Validation goes beyond the four checks listed in Change 2**, because those
  four leave the bit-pattern problem in "Problem" open: flag bytes must be 0 or
  1; the reserved byte and the bytes of an absent optional must be zero; every
  dispatch-template slot must hold a known `RequestKind` and `TkAgntModelTier`;
  `pattern_len` must be 1–16; the shape must have at least one fixture
  (`fixtureIndexAt` divides by it). A file with trailing bytes is rejected
  (`ProcessConfigTrailingBytes`), as the tkmodl config loader already does.
- **The writer validates too.** `writeProcessConfig` encodes through the same
  checks before creating the file, so the supervisor fails at startup rather
  than spawning children that refuse the file.
- **The bad-magic test still expects `ProcessConfigBadMagic`.** Malformed-field
  cases have a table-driven test of their own (one mutation per rule), plus
  tests for an unsupported version, trailing bytes, the 0600 mode (including
  narrowing a stale 0666 file), boundary values, the fixed layout, and the
  writer refusing a config. `tile_main_config.zig` checks that tkdisp's
  `loadDispatchTemplate` fails closed on a malformed file.
