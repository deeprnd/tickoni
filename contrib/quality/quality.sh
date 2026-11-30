#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT_DIR"

log() {
  printf '\n[%s] %s\n' "$1" "$2"
}

run_step() {
  local name="$1"
  shift
  log "run" "$name"
  "$@"
}

usage() {
  cat <<'EOF'
Usage: bash contrib/quality/quality.sh <command>

Commands:
  format-check-fd   Check C source formatting (trailing whitespace)
  format-fix-fd     Fix C source formatting (trailing whitespace)
  format-check-tk   Check Zig source formatting (zig fmt)
  format-fix-tk     Fix Zig source formatting (zig fmt)
  lint-check-fd        Lint C source (style, include guards)
  lint-shellcheck-fd   Shellcheck shell scripts in changed files
  lint-check-tk        Lint Zig source (compilation check)

  # Qt checks
  format-check-qt      Check Qt C++ source formatting (clang-format)
  format-fix-qt        Fix Qt C++ source formatting (clang-format)
  lint-check-qt        Lint Qt C++ source (style, include guards)
EOF
}


run_include_guard_check() {
  local out
  out="$(mktemp)"
  python3 contrib/quality/lint/check_include_guards.py "$@" >"$out"
  if [ -s "$out" ]; then
    cat "$out"
    rm -f "$out"
    return 1
  fi
  rm -f "$out"
}

run_shellcheck() {
  local scripts=()
  local f
  for f in "$@"; do
    [[ -f "$f" ]] && grep -qE '^#!.*\b(sh|bash)\b' "$f" && scripts+=("$f")
  done
  [ "${#scripts[@]}" -gt 0 ] || return 0
  shellcheck "${scripts[@]}"
}

run_style_grep() {
  local fail=0

  # Control flow keywords must not have a space before the paren (CONTRIBUTING.md §3.2)
  if grep -n 'if (' "$@"; then fail=1; fi
  if grep -n 'for (' "$@"; then fail=1; fi
  if grep -n 'while (' "$@"; then fail=1; fi
  if grep -n 'switch (' "$@"; then fail=1; fi

  # #pragma once is forbidden; use #ifndef include guards (CONTRIBUTING.md §1.4)
  if grep -n '#pragma once' "$@"; then fail=1; fi

  # Use fd_util_base.h integer types; stdint.h types are forbidden (CONTRIBUTING.md §4.1)
  # Exclude ballet/ (fiat-crypto ABI boundary), disco/bundle/proto/ (protobuf), and
  # waltz/h2/ (nghttp2) which require stdint types for external compatibility.
  # Also allow inttypes.h + PRIu64 + uint64_t — Firedancer's ulong is unsigned long long
  # on Windows (FD_HAS_WINDOWS) so %llu is required there, and PRIu64 provides the
  # correct cross-platform format without duplicating platform-specific printf flags.
  local stdint_files=()
  local inttypes_files=()
  for f in "$@"; do
    case "$f" in
      src/ballet/*|src/disco/bundle/proto/*|src/waltz/h2/*) ;;
      *)
        case "$f" in
          *inttypes.h|*inttypes\.h|*.c|*.h)
            if grep -q '#include <inttypes.h>' "$f" 2>/dev/null; then
              inttypes_files+=("$f")
            else
              stdint_files+=("$f")
            fi
            ;;
          *) stdint_files+=("$f") ;;
        esac
        ;;
    esac
  done
  if [ ${#stdint_files[@]} -gt 0 ]; then
    if grep -nwE 'u?int(8|16|32|64)_t|size_t|ptrdiff_t' "${stdint_files[@]}"; then fail=1; fi
    if grep -n '#include <stdint.h>' "${stdint_files[@]}"; then fail=1; fi
  fi

  # Use int instead of bool; stdbool.h is forbidden (CONTRIBUTING.md §4.2)
  # Exclude macro invocations like CFG_POP( bool, ...) where bool is a token
  # argument used for function-name concatenation, not the C bool type.
  # Also exclude protobuf callback signatures (files with pb_ostream_t / pb_field_t).
  local bool_fail=0
  local pb_files
  pb_files=$(grep -rl 'pb_ostream_t\|pb_field_t' "$@" 2>/dev/null || true)
  local filtered_files=()
  for f in "$@"; do
    if [ -z "$pb_files" ] || ! echo "$pb_files" | grep -qF "$f"; then
      filtered_files+=("$f")
    fi
  done
  if [ ${#filtered_files[@]} -gt 0 ]; then
    if grep -nw 'bool' "${filtered_files[@]}" | grep -Ev '[[:upper:]_]+[[:space:]]*\([[:space:]]*bool'; then bool_fail=1; fi
  fi
  if [ "$bool_fail" = "1" ]; then fail=1; fi

  if grep -n '#include <stdbool.h>' "$@"; then fail=1; fi

  return "$fail"
}

our_changed_files() {
  { git diff origin/main --diff-filter=AM --name-only
    git diff --diff-filter=AM --name-only
    git diff --cached --diff-filter=AM --name-only
    git ls-files --others --exclude-standard; } | sort -u
}

# Return only the 5 FD tree dirs that the tickoni_fd scope covers.
fd_scope_files() {
  our_changed_files | grep -E '^src/(tango|util|ballet|disco|waltz)/'
}

cmd_format_check_fd() {
  mapfile -t files < <(fd_scope_files)
  [ "${#files[@]}" -gt 0 ] || return 0
  run_step "trailing whitespace" pre-commit run trailing-whitespace --files "${files[@]}"
}

cmd_format_fix_fd() {
  mapfile -t files < <(fd_scope_files)
  [ "${#files[@]}" -gt 0 ] || return 0
  run_step "trailing whitespace fix" pre-commit run trailing-whitespace --files "${files[@]}"
}

cmd_format_check_tk() {
  local cache_dir
  cache_dir="$(git rev-parse --show-toplevel)/build/.zig-cache"
  run_step "zig fmt check" env ZIG_LOCAL_CACHE_DIR="$cache_dir" zig fmt --check src/app/tickoni src/tickoni
}

cmd_format_fix_tk() {
  local cache_dir
  cache_dir="$(git rev-parse --show-toplevel)/build/.zig-cache"
  run_step "zig fmt" env ZIG_LOCAL_CACHE_DIR="$cache_dir" zig fmt src/app/tickoni src/tickoni
}

cmd_lint_check_fd() {
  local files
  mapfile -t files < <(fd_scope_files)
  [ "${#files[@]}" -gt 0 ] || return 0

  local ch_files=()
  mapfile -t ch_files < <(printf '%s\n' "${files[@]}" | grep -E '\.(c|h)$')
  if [ "${#ch_files[@]}" -gt 0 ]; then
    run_step "style grep" run_style_grep "${ch_files[@]}"
    run_step "include guards" run_include_guard_check "${ch_files[@]}"
  fi

}

cmd_lint_shellcheck_fd() {
  local files
  mapfile -t files < <(fd_scope_files)
  [ "${#files[@]}" -gt 0 ] || return 0
  run_step "shellcheck" run_shellcheck "${files[@]}"
}

# The supervisor, its CLI and the tile bring-up path log through the leveled
# loggers (src/tickoni/logger.zig in Zig, FD_LOG_* in C), so --verbose /
# TK_LOG_LEVEL gate their diagnostics and stderr stays readable as operator
# output. An unconditional std.debug.print or fprintf(stderr) bypasses that gate.
run_supervisor_logger_check() {
  local fail=0
  if grep -n 'std\.debug\.print' \
      src/app/tickoni/supervisor.zig src/app/tickoni/main.zig \
      src/app/tickoni/tile_main.zig src/app/tickoni/tile_main_config.zig \
      src/tickoni/runtime/cnc_counters.zig src/tickoni/runtime/topo_build.zig \
      src/tickoni/runtime/topology_spec.zig; then
    echo "use logger.get() (log.kvFmt/log.err), not std.debug.print, in the supervisor, CLI and tile bring-up" >&2
    fail=1
  fi
  if grep -n 'fprintf( *stderr' src/tickoni/c_abi/shim/topob.c; then
    echo "use FD_LOG_DEBUG/FD_LOG_WARNING, not fprintf(stderr), in topob.c" >&2
    fail=1
  fi
  return $fail
}

cmd_lint_check_tk() {
  local cache_dir
  cache_dir="$(git rev-parse --show-toplevel)/build/.zig-cache"
  export ZIG_VERSION=$(zig version)
  run_step "supervisor logs through the logger" run_supervisor_logger_check
  run_step "zig build check" env ZIG_LOCAL_CACHE_DIR="$cache_dir" zig build lint-check-tk -Dzig-version="$ZIG_VERSION"
}

# ── Qt Quality Checks ─────────────────────────────────────────────────────────

cmd_format_check_qt() {
  if ! command -v clang-format >/dev/null 2>&1; then
    echo "format-check-qt requires clang-format on PATH" >&2
    return 1
  fi
  local qt_files
  mapfile -t qt_files < <(find src/tickoni/terminal -name '*.cpp' -o -name '*.h' -o -name '*.hpp' | sort)
  [ "${#qt_files[@]}" -gt 0 ] || { echo "no Qt C++ files found"; return 0; }
  run_step "clang-format check" clang-format --dry-run --Werror --style=file "${qt_files[@]}"
}

cmd_format_fix_qt() {
  if ! command -v clang-format >/dev/null 2>&1; then
    echo "format-fix-qt requires clang-format on PATH" >&2
    return 1
  fi
  local qt_files
  mapfile -t qt_files < <(find src/tickoni/terminal -name '*.cpp' -o -name '*.h' -o -name '*.hpp' | sort)
  [ "${#qt_files[@]}" -gt 0 ] || { echo "no Qt C++ files found"; return 0; }
  run_step "clang-format fix" clang-format -i "${qt_files[@]}"
}

cmd_lint_check_qt() {
  local qt_files
  mapfile -t qt_files < <(find src/tickoni/terminal -name '*.cpp' -o -name '*.h' -o -name '*.hpp' | sort)
  [ "${#qt_files[@]}" -gt 0 ] || { echo "no Qt C++ files found"; return 0; }

  # Qt is C++ — skip C-specific style checks (CONTRIBUTING.md §3.2, §4.1, §4.2).
  # Only check include guards for Qt.
  run_step "include guards" run_include_guard_check "${qt_files[@]}"
}

case "${1:-}" in
  format-check-fd) cmd_format_check_fd ;;
  format-fix-fd)   cmd_format_fix_fd ;;
  format-check-qt) cmd_format_check_qt ;;
  format-fix-qt)   cmd_format_fix_qt ;;
  format-check-tk) cmd_format_check_tk ;;
  format-fix-tk)   cmd_format_fix_tk ;;
  lint-check-fd)      cmd_lint_check_fd ;;
  lint-shellcheck-fd) cmd_lint_shellcheck_fd ;;
  lint-check-tk)      cmd_lint_check_tk ;;
  lint-check-qt)      cmd_lint_check_qt ;;
  ""|-h|--help|help)
    usage
    ;;
  *)
    usage
    exit 1
    ;;
esac
