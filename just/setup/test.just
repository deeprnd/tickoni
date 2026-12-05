# ── Setup: Test tools ─────────────────────────────────────────────────────
# Test-only: pytest and other test dependencies via orchestrator.py
#
# Bare dispatcher auto-detects platform and routes to the correct recipe.

setup-test:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{ os }}-{{ arch }}" in
      linux-x86) exec just setup-test-linux-x86 ;;
      linux-arm) exec just setup-test-linux-arm ;;
      macos-x86) exec just setup-test-macos-x86 ;;
      macos-arm) exec just setup-test-macos-arm ;;
      windows-x86) exec just setup-test-windows-x86 ;;
      windows-arm) exec just setup-test-windows-arm ;;
      *) echo "unsupported host platform for setup-test: {{ os }}-{{ arch }}" >&2; exit 1 ;;
    esac

setup-test-linux-x86:
    {{ python }} contrib/setup/orchestrator.py test-tools --platform linux-x86

setup-test-linux-arm:
    {{ python }} contrib/setup/orchestrator.py test-tools --platform linux-arm

setup-test-macos-x86:
    {{ python }} contrib/setup/orchestrator.py test-tools --platform macos-x86

setup-test-macos-arm:
    {{ python }} contrib/setup/orchestrator.py test-tools --platform macos-arm

setup-test-windows-x86:
    {{ python }} contrib/setup/orchestrator.py test-tools --platform windows-x86

setup-test-windows-arm:
    {{ python }} contrib/setup/orchestrator.py test-tools --platform windows-arm

# ── Test: Run Python infrastructure unit tests (pytest) ───────────────────
# Aggregate of test-unit-infra-build, test-unit-infra-setup, test-unit-infra-tooling.

test-unit-infra-all:
    just test-unit-infra-build
    just test-unit-infra-setup
    just test-unit-infra-tooling

# ── Setup: Audit fixture generation ──────────────────────────────────────
# Regenerates the committed audit fixtures under src/tickoni/test/fixtures/
# by running the integration lane with -Dtk-gen-fixtures=true. Without that
# flag the fixture tests only compare, so a lane run never changes the tree.
#
# Review the fixture diff, then run `just test-integration-tk` to verify.
gen-audit-fixtures:
    ZIG_LOCAL_CACHE_DIR={{ ZIG_CACHE }} ZIG_GLOBAL_CACHE_DIR={{ ZIG_GLOBAL_CACHE }} zig build --cache-dir {{ ZIG_CACHE }} --prefix {{ ZIG_PREFIX }} -Dtest=true -Dtk-gen-fixtures=true -Dfd-lib-dir={{ fd_tickoni_lib }} -Dzig-version="$(zig version)" test-integration-tk
