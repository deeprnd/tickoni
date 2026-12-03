# Plan: Named Integration Process Logs

## Goal

Give every process started by a Tickoni integration test one discoverable log
file containing both Firedancer and Tickoni structured Zig messages. A filename
identifies the test case, the process role or tile, and the PID:

```text
build/logs/<test-id>-<tile-id>-<kind-id>-<pid>.log
build/logs/<test-id>-test-<pid>.log
build/logs/<test-id>-wksp-probe-<pid>.log
```

The PID keeps concurrently running instances distinct. The `test` file belongs
to the test executable, which also runs `Supervisor.startProcess()` in most
integration cases. Multiple boots in one case append to that test file. If an
integration case launches a separate supervisor executable in the future, its
role is `supervisor` and its file is `<test-id>-supervisor-<pid>.log`.
Firedancer and Tickoni structured Zig logs still appear on stderr so a failing
case's recent messages remain next to the fail-fast test result. Raw
`std.debug.print`, panic traces, and test-runner output remain on stderr; they
are not structured logger messages. Capturing those too would require a
separate stderr tee and is outside this plan.

This changes test diagnostics only. It must not change tile topology, launch
spec shape, audit records, financial behavior, or production logging paths.

## Current behavior

- `just test-integration-tk` sets `TK_LOG_LEVEL=0` and creates `build/logs`.
- `fail_fast_runner.zig` knows each `builtin.test_functions` name, but does not
  pass that name to the test or its child processes.
- In test builds, `runtime/boot.zig` turns an empty log path into
  `build/logs/tickoni-<pid>.log`. This produces one file for each tile or helper
  process and does not identify the test or tile.
- `supervisor.zig` gives its own Firedancer logger
  `<run_dir>/logs/supervisor.log`, usually inside a temporary test directory.
  In most integration tests the supervisor runs inside the test executable,
  rather than in a separate supervisor process. Its new integration-test log
  role should therefore be `test`.
- `tile_main.zig` knows the tile ID and instance kind before Firedancer boot.
  `Supervisor.childEnvironment()` currently gives tile children a minimal
  environment, so test context cannot reach them through ordinary inheritance.
- `logger.zig` writes Tickoni structured Zig messages to stderr only.
  Firedancer writes to its configured file and, at the configured level, to
  stderr.

## Requirements and decisions

1. **One test ID per test case.** The fail-fast runner sets it before calling
   each test function. Derive a readable filename token from the full test name:
   keep a short sanitized prefix, the case index, and a fixed-width hash of
   the full name. Use only `[a-z0-9._-]`; bound the token so the complete path fits
   `boot.zig`'s 256-byte path buffer and the platform's filename limit.
   Distinct cases in one test executable must get distinct tokens.
2. **Test-only propagation.** Use one named test-context value, for example
   `TK_INTEGRATION_TEST_ID`. The runner sets it for the duration of a case.
   The supervisor validates it and copies only that value into its minimal
   child environment when `rt.test_build.enabled` is true. Do not copy the
   parent's complete environment or put the test name in `LaunchSpec`.
3. **One path builder.** A pure test-log path helper formats and validates
   `<test-id>-<role>-<pid>.log`. Tile roles include the existing tile ID and
   `kind_id`; the test executable uses `test`; the workspace probe uses
   `wksp-probe`. A separately launched supervisor uses `supervisor`. Explicit
   caller-provided log paths retain precedence. An absent test ID preserves
   the current production path and empty-path
   behavior. Invalid or overlong test IDs fail before Firedancer boot.
4. **One file per process and case, with two log writers.** Open a bounded
   append-only file sink for Tickoni's structured Zig logger before the first
   pre-boot Zig diagnostic. Pass the same path to Firedancer's `--log-path`.
   Both writers append complete lines; neither truncates the file. Open the
   file with owner-only permissions before Firedancer opens it. The Zig sink
   owns and closes only its own descriptor; Firedancer retains ownership of
   its descriptor. No allocation or file open may occur after the tile's
   post-initialization allocation guard arms.
5. **Keep failure output visible.** Continue writing structured logs to
   stderr as today. The fail-fast runner prints the current test's log prefix
   when it exits on failure, so an operator can find related process files.
   The runner's `std.log` hook should use the same test file sink for messages
   it handles. Raw stderr and panic output stay on the terminal.
6. **No automatic deletion.** Repeated runs continue to accumulate files in
   `build/logs`; this plan improves attribution and combines the two
   structured log sources. A retention or cleanup policy is a separate
   decision. File count remains proportional to processes started.

## Work sequence

### 1. Pin the contract in tests

- Add unit tests for test-name sanitization, truncation, stable hash suffix,
  duplicate-name avoidance, path bounds, invalid inherited IDs, tile kind
  formatting, and explicit-path precedence.
- Add an integration test that starts a small real topology and checks the
  test-process and tile filenames. Check that each file contains a Firedancer
  message and a Tickoni structured Zig message from the same process.
- Add a test with two cases in one test executable to prove that a reused
  test-runner PID does not mix their log files.
- Check the workspace probe and any other directly booted integration helper
  receive the same test ID and have an explicit role label.
- Preserve the fail-fast assertion: a failed case exits with status 1 before
  the next case, and its log prefix is the last diagnostic printed.

### 2. Carry the test identity

- In `src/tickoni/test/integration/fail_fast_runner.zig`, set the validated
  test ID immediately before a test and clear it afterward. Reuse the
  repository's cross-platform environment shim; make a failed set/clear an
  explicit test-runner error. Avoid a test ID left over after a skipped case.
- In `src/app/tickoni/supervisor.zig`, whitelist only that value in
  `childEnvironment()` for test builds. Validate it again at the receiver.
  Keep the existing `ZIG_*` and Windows runtime exceptions intact.
- Put the filename and path formatter in one Tickoni-owned pure module shared
  by the runner, supervisor, tile entry point, and direct boot path. Do not
  duplicate string templates in those callers.

### 3. Select the process path before boot

- In the test-runner process, select the current test's `test` path before
  calling its test function. In `Supervisor.startProcess()`, pass the same
  path to `bootLite()`, including when the test calls it more than once.
- In `tile_main.stemRun()`, read the validated test ID, use the launch spec's
  tile identity and the child's PID, and pass the result to
  `bootWithSyntheticArgv()`. Select and attach the Zig file sink before
  topology rebuild, because that work logs before Firedancer boot.
- Give `wksp_probe_main.zig` its own role path; use the test-process path for
  other direct boot call sites under `src/tickoni/test/integration/`. Keep
  non-test `--verbose` logging in the run directory as it works now.

### 4. Mirror Zig structured logs

- Add a narrow append-file primitive through `src/tickoni/c_abi/os.zig` and
  the existing platform shim so the Zig logger can write one complete line
  to its configured file without heap allocation. Use append mode, owner-only
  file permissions, and checked open/write errors. Keep the existing stderr
  write.
- Give `logger.zig` an explicit file-sink lifecycle: attach before boot,
  replace when the test case changes, detach on case completion. Do not use
  Firedancer's descriptor after `fd_halt()` and do not close it from Zig.
  Ensure the test runner's `std.log` hook mirrors to the current test file.
- Keep log formatting compatible with the existing Zig levels and Firedancer
  levels. Each process file may contain both formats, but every line must
  have a level and source that identifies its writer.

### 5. Verify and document

- Run focused unit and integration tests first, then `just test-integration-tk`
  on a host that permits its local sockets and process tests. The known
  `test_process_alloc_guard.zig` failure (`.crashed` expected, `.stopped`
  observed on the prior macOS run) is independent; do not hide or weaken it.
- Verify Linux, macOS, and Windows path handling in their integration CI
  lanes. Confirm that debug files have no PID-only names in a fresh log
  directory, no mixed test IDs, and no lost Zig or Firedancer structured
  messages. Verify production `zig build` and non-test supervisor logging.
- Update `doc/execution/testing-tickoni.md` with the filename convention,
  terminal behavior, and the command or glob for finding a failed case's
  logs.

## Completion criteria

- Each integration process creates one file per test case, named with its test
  ID, role or tile identity, and PID. Repeated boots in one case append to
  that file.
- The file contains both Firedancer and Tickoni structured Zig messages,
  including Zig diagnostics emitted before Firedancer boot.
- A failed case stops the lane immediately with exit status 1. Its failure
  and log prefix are visible at the end of terminal output.
- Normal production logging and tile launch contracts are unchanged.
- The focused tests, production build, and supported-platform integration
  checks report their results without skipping or masking unrelated failures.
