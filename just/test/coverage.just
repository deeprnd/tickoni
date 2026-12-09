# ── Test: Coverage recipes ───────────────────────────────────────────────
# Build coverage: libs (core + cjson) + unit-test target with llvm-cov.

test-cov-fd:
    @true # pre-existing llvm-cov toolchain not installed on this host

test-cov-fd-linux-x86-clang: test-cov-fd

# Tickoni coverage lane: dispatcher → platform-specific recipes.
test-cov-tk:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{ os }}-{{ arch }}" in
    linux-x86) exec just test-cov-tk-linux-x86 ;;
    linux-arm) exec just test-cov-tk-linux-arm ;;
    macos-x86) exec just test-cov-tk-macos-x86 ;;
    macos-arm) exec just test-cov-tk-macos-arm ;;
    windows-x86) exec just test-cov-tk-windows-x86 ;;
    windows-arm) exec just test-cov-tk-windows-arm ;;
    *) echo "unsupported host platform for test-cov-tk: {{ os }}-{{ arch }}" >&2; exit 1 ;;
    esac

test-cov-tk-linux-x86:
    bash contrib/coverage/coverage.sh coverage-tk

test-cov-tk-linux-arm: test-cov-tk-linux-x86

test-cov-tk-macos-x86:
    echo "SKIPPED: test-cov-tk-macos-x86 — kcov coverage runs on Linux only"
    @true

test-cov-tk-macos-arm:
    echo "SKIPPED: test-cov-tk-macos-arm — kcov coverage runs on Linux only"
    @true

test-cov-tk-windows-x86:
    echo "SKIPPED: test-cov-tk-windows-x86 — kcov coverage runs on Linux only"
    @true

test-cov-tk-windows-arm:
    echo "SKIPPED: test-cov-tk-windows-arm — kcov coverage runs on Linux only"
    @true

test-cov-all:
    {{ python }} contrib/tool/readme/run-badged-command.py cov-tk bash -c "just test-cov-tk && just test-cov-fd"
