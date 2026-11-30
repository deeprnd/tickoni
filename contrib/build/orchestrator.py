#!/usr/bin/env python3
"""Build orchestrator for Firedancer/Tickoni.

Replaces: fd-build-lib.sh, fd-build-windows.sh, fd-write-zig-link-manifests.sh

Usage:
    python3 orchestrator.py build-fd <target> <mode> [compiler] [extras] [ldflags] [--dry-run]
    python3 orchestrator.py build-tk [fd-lib-dir] [--dry-run]

Modes:
    libs  — compile 5 harness libs (core)
    test  — libs + extras (lz4/blst/zstd), build unit-test target
    cov   — coverage build (clang-18, llvm-cov)
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
ROOT_DIR = os.path.abspath(os.path.join(SCRIPT_DIR, "..", ".."))

# Ensure ROOT_DIR is on sys.path so contrib is importable
if ROOT_DIR not in sys.path:
    sys.path.insert(0, ROOT_DIR)

CONFIG_PATH = os.path.join(SCRIPT_DIR, "build-config.json")


def load_config() -> dict:
    with open(CONFIG_PATH) as f:
        return json.load(f)


SANITIZER_EXTRAS = ("asan", "ubsan", "msan", "tsan")


def may_retry_without_extras(mode, extras, run_unit_tests):
    """Whether a failed build may be retried without EXTRAS.

    A sanitizer build or a unit-test run must fail closed: retrying without
    EXTRAS would silently drop the sanitizers (or the tested configuration)
    and report the check as passing.
    """
    if mode == "libs" or run_unit_tests:
        return False
    return not any(x in (extras or "").split() for x in SANITIZER_EXTRAS)


def make_path(path: str) -> str:
    """Use make's portable path separator for generated target names."""
    return path.replace("\\", "/")


def make_assignment(name: str, value: str, platform_name: str) -> str:
    """Quote Windows make variables whose values contain spaces.

    GNU make expands command-line assignments into shell recipes.  On MSYS2,
    an unquoted compiler path such as ``/c/Program Files/...`` is split by
    ``/usr/bin/sh`` before clang is started.
    """
    if platform_name.startswith("windows") and " " in value:
        value = f'"{value}"'
    return f"{name}={value}"


def clear_object_dir(obj_dir: str) -> None:
    """Remove all object outputs, including nested source-directory outputs.

    Firedancer emits objects under paths such as ``obj/third_party/cjson``.
    Clearing only direct children leaves an old Windows x86_64 object available
    to a later ARM64 build sharing the same BUILDDIR.
    """
    shutil.rmtree(obj_dir, ignore_errors=True)
    os.makedirs(obj_dir, exist_ok=True)


def platform_from_args(args) -> str:
    """Resolve the platform string from command args or justfile variables."""
    # Try explicit --platform override first
    if hasattr(args, "platform") and args.platform:
        return args.platform.lower()
    # Try OS+ARCH from environment (set by justfile)
    tk_os = os.environ.get("TK_OS", "")
    tk_arch = os.environ.get("TK_ARCH", "")
    if tk_os and tk_arch:
        return f"{tk_os}-{tk_arch}"
    return "linux-x86"


def cmd_build_fd(args, config: dict) -> None:
    """Build Firedancer libs (replaces fd-build-lib.sh + fd-build-windows.sh)."""
    target_name = args.target
    mode = args.mode  # libs, test, cov
    compiler = args.compiler or "gcc"
    # OpenSSL is required for AES-GCM (always compiled into libfd_ballet.a).
    # "lz4 blst zstd" are only needed for test/cov modes.
    if args.extras:
        extras = args.extras
    elif mode in ("test", "cov"):
        extras = "openssl lz4 blst zstd"
    else:
        extras = "openssl zstd"
    ldflags_exe = args.ldflags or ""
    build_target = args.build_target or ""
    builddir = args.builddir or "fd-tickoni-fd"

    # If target_name is not in config, treat it as a BUILDDIR override
    # (backward-compatible with fd-build-lib.sh callers that pass
    # a custom BUILDDIR name like 'clang-asan-ubsan' as the first arg)
    if target_name not in config["targets"]:
        builddir = target_name
        # Use build/ convention for lib/obj dirs when overriding BUILDDIR
        lib_dir = f"build/{builddir}/lib"
        obj_dir = f"build/{builddir}/obj"
    else:
        target = config["targets"][target_name]
        lib_dir = target["lib_dir"]
        obj_dir = target["obj_dir"]

    # Resolve relative paths against ROOT_DIR so they work regardless
    # of the recipe's current working directory (just runs imported
    # recipes from the imported file's directory).
    if not os.path.isabs(lib_dir):
        lib_dir = os.path.join(ROOT_DIR, lib_dir)
    if not os.path.isabs(obj_dir):
        obj_dir = os.path.join(ROOT_DIR, obj_dir)

    # Compute make targets as relative paths (Firedancer makefile
    # computes OBJDIR=build/fd-tickoni-fd and can't match absolute targets).
    lib_dir_rel = os.path.relpath(lib_dir, ROOT_DIR)

    platform_name = platform_from_args(args)
    strategies = __import__("contrib.build.strategies", fromlist=["load"])
    strat = strategies.load(platform_name)

    # Resolve tools
    make = strat.resolve_make()
    ar_tool = strat.resolve_ar(compiler) if platform_name.startswith("windows") else None
    if args.jobs is not None:
        nproc_val = args.jobs
    else:
        # Passed by justfile from platform.sh jobs (single source)
        nproc_val = int(os.environ["FD_BUILD_CORES"])

    # Determine CC
    cc = compiler
    if platform_name.startswith("windows") and "clang" in cc.lower():
        import importlib
        win = importlib.import_module(".strategies.windows", "contrib.build")
        cc = win.find_clang(cc, args.arch or "x86_64")
        fixed_cc, env_extra = win.handle_space_in_path(cc)
        if fixed_cc != cc:
            cc = fixed_cc
            print(f"[+] clang path has spaces, using LLVM tree alias: {cc}")
        # llvm-ar lives beside clang.  Use its executable name rather than a
        # native Windows path so Make's MSYS shell resolves it through the
        # same no-space LLVM tree alias as clang.
        ar_tool = "llvm-ar"
    else:
        env_extra = {}
        cc = strat.resolve_cc(platform_name, cc)

    # Source sets
    src_sets = config["source_sets"]
    srcs = src_sets.get(mode, src_sets["libs"])

    # Compute LOCAL_MKS without shelling out to `find`/`grep`.  This command is
    # run by native Python on Windows, where `find` resolves to the unrelated
    # Windows text-search utility rather than MSYS find and returns no paths.
    excludes = config["excludes"]
    exclude_re = re.compile(excludes) if excludes else None
    local_mks_paths: list[str] = []
    for src in srcs:
        src_root = os.path.join(ROOT_DIR, src)
        for root, _dirs, files in os.walk(src_root):
            if "Local.mk" not in files:
                continue
            path = os.path.relpath(os.path.join(root, "Local.mk"), ROOT_DIR)
            path = make_path(path)
            if exclude_re is None or not exclude_re.search(path):
                local_mks_paths.append(path)
    local_mks = " ".join(sorted(local_mks_paths))

    # Determine targets — use relative path so Firedancer makefile
    # (OBJDIR=build/fd-tickoni-fd) can match them.
    libs = config["libs"]["core"]
    extra_libs = config["libs"]["test"]
    targets = [make_path(os.path.join(lib_dir_rel, lib)) for lib in libs]
    if mode in ("test", "cov"):
        targets.extend([make_path(os.path.join(lib_dir_rel, lib)) for lib in extra_libs])

    # Clean stale objects and archives for rebuild
    os.makedirs(obj_dir, exist_ok=True)
    os.makedirs(lib_dir, exist_ok=True)

    if mode == "test":
        # Remove stale objects from prior build without EXTRAS
        clear_object_dir(obj_dir)
        # Delete empty extra-libs from prior MODE=libs build
        for lib in extra_libs:
            fp = os.path.join(lib_dir, lib)
            if os.path.isfile(fp):
                os.remove(fp)
        # Also delete core libs so make recompiles with new flags
        for lib in libs:
            fp = os.path.join(lib_dir, lib)
            if os.path.isfile(fp):
                os.remove(fp)
    elif mode == "cov":
        clear_object_dir(obj_dir)
        for lib in config["libs"]["test"] + libs:
            fp = os.path.join(lib_dir, lib)
            if os.path.isfile(fp):
                os.remove(fp)
    else:
        # libs mode: clean stale objects from different target/ABI
        clear_object_dir(obj_dir)
        for lib in config["libs"]["test"] + libs:
            fp = os.path.join(lib_dir, lib)
            if os.path.isfile(fp):
                os.remove(fp)

    # Build make command
    ar_opts = []
    if platform_name.startswith("macos"):
        try:
            llvm_ar = strat.resolve_llvm_ar()
            ar_opts = [f"AR={llvm_ar}", "ARFLAGS=rcs"]
        except RuntimeError:
            pass

    env = dict(os.environ)
    env.update(env_extra)

    # Unset GCC-specific env vars when using clang
    if "clang" in cc.lower():
        env["EXTRA_CFLAGS"] = ""
        env["EXTRA_CXXFLAGS"] = ""

    cmd = [make, "-f", os.path.join(ROOT_DIR, "contrib/build/GNUmakefile"),
           f"-j{nproc_val}", f"MACHINE=tickoni_fd",
           f"BUILDDIR={builddir}"] + ar_opts

    if args.arch:
        cmd.append(f"FD_WINDOWS_ARCH={args.arch}")
    if ldflags_exe:
        cmd.append(f"LDFLAGS_EXE={ldflags_exe}")
    cmd.extend([make_assignment("CC", cc, platform_name),
                make_assignment("LD", cc, platform_name),
                f"LOCAL_MKS={local_mks}"])
    if ar_tool:
        cmd.append(make_assignment("AR", ar_tool, platform_name))
    if extras:
        cmd.append(f"EXTRAS={extras}")

    # Wire OPT so with-openssl.mk activates (check for $(OPT)/lib/libssl.a).
    # Pass via environment variable — MSYS2 path translation mangles
    # POSIX-style '/' into ',' on command-line make assignments, so
    # 'OPT=build/opt' becomes 'OPT=build,opt' which fails wildcard.
    env["OPT"] = "build/opt"

    # The same make invocation without targets, for running unit tests below.
    base_cmd = list(cmd)

    cmd.extend(targets)
    if build_target:
        cmd.append(build_target)
    if args.run_unit_tests:
        cmd.append("unit-test")


    # Dry run
    if args.dry_run:
        print(f"[dry-run] {' '.join(cmd)}")
        return

    print(f"[+] building {target_name} mode={mode} cc={cc} arch={args.arch or 'host'}")

    # Run make
    try:
        subprocess.run(cmd, cwd=ROOT_DIR, env=env, check=True)
    except subprocess.CalledProcessError:
        # On failure (non-test mode), retry without EXTRAS
        if may_retry_without_extras(mode, extras, args.run_unit_tests):
            print("[+] retrying without EXTRAS", file=sys.stderr)
            cmd_no_extras = [c for c in cmd if not c.startswith("EXTRAS=")]
            # Strip extra-lib targets (blst/zstd/lz4) that require EXTRAS
            # to define their custom build rules.  Without EXTRAS those
            # with-*.mk fragments are not included and make falls back to
            # the generic %.a rule with zero prerequisites, causing
            # "ar: no archive members specified".
            extra_set = set(config["libs"]["test"])
            cmd_no_extras = [
                c for c in cmd_no_extras
                if not any(c.endswith(f"/{lib}") for lib in extra_set)
            ]
            # Remove stale libs again for retry
            for lib in config["libs"]["test"] + libs:
                fp = os.path.join(lib_dir, lib)
                if os.path.isfile(fp):
                    os.remove(fp)
            clear_object_dir(obj_dir)
            # targets already in cmd_no_extras from line 199, no need to append again
            if build_target:
                cmd_no_extras.append(build_target)
            subprocess.run(cmd_no_extras, cwd=ROOT_DIR, env=env, check=True)
        else:
            raise

    # Post-build: --run-unit-tests runs the unit tests this build produced,
    # with the same flags (e.g. under the sanitizers in EXTRAS).
    if args.run_unit_tests:
        test_jobs = max(nproc_val // 2, 1)
        run_cmd = base_cmd + ["run-unit-test",
                              f"TEST_OPTS=--page-sz normal --job-mem 268435456 -j {test_jobs}"]
        print(f"[+] running unit tests for {target_name}")
        subprocess.run(run_cmd, cwd=ROOT_DIR, env=env, check=True)

    # Post-build: cov mode runs unit-test with coverage
    if mode == "cov":
        # Clean again for cov test
        clear_object_dir(obj_dir)
        for lib in config["libs"]["test"] + libs:
            fp = os.path.join(lib_dir, lib)
            if os.path.isfile(fp):
                os.remove(fp)

        cov_cmd = [make, "-f", os.path.join(ROOT_DIR, "contrib/build/GNUmakefile"),
                   f"-j{nproc_val}", f"MACHINE=tickoni_fd",
                   f"BUILDDIR={builddir}"] + ar_opts
        if args.arch:
            cov_cmd.append(f"FD_WINDOWS_ARCH={args.arch}")
        cov_cmd.extend([f"CC={cc}", f"LD={cc}", f"LOCAL_MKS={local_mks}",
                        "EXTRAS=lz4 llvm-cov", "unit-test"])

        subprocess.run(cov_cmd, cwd=ROOT_DIR, env=env, check=True)

        # Run unit-test with halved parallelism
        cov_jobs = max(nproc_val // 2, 1)
        run_cmd = [make, "-f", os.path.join(ROOT_DIR, "contrib/build/GNUmakefile"),
                   f"-j{nproc_val}", f"MACHINE=tickoni_fd",
                   f"BUILDDIR={builddir}", f"CC={cc}",
                   "run-unit-test",
                   f"TEST_OPTS=--page-sz normal --job-mem 268435456 -j {cov_jobs}"]
        subprocess.run(run_cmd, cwd=ROOT_DIR, env=env, check=True)

    # Post-build: Windows-specific steps
    if platform_name.startswith("windows"):
        import importlib
        win = importlib.import_module(".strategies.windows", "contrib.build")

        # Write Zig link manifests
        _write_manifests(config, builddir, lib_dir, obj_dir)

        # Compile libuuid_stub for all lib dirs
        for d in [lib_dir]:
            win.compile_libuuid_stub(d, cc,
                                     args.arch or "x86_64", mode)

    print(f"[+] built {target_name} ({mode})")


def _write_manifests(config: dict, builddir: str, lib_dir: str, obj_dir: str) -> None:
    """Write Windows Zig link-contract manifests (replaces fd-write-zig-link-manifests.sh)."""
    obj_base = f"build/{builddir}/obj"
    log_obj = f"{obj_base}/util/log/fd_log_windows.o"
    if not os.path.isfile(log_obj):
        log_obj = f"{obj_base}/util/log/fd_log.o"

    supervisor_manifest = os.path.join(lib_dir, "fd_windows_zig_supervisor_link.txt")
    codec_manifest = os.path.join(lib_dir, "fd_windows_zig_codec_link.txt")

    supervisor_objs = [
        f"{obj_base}/tango/mcache/fd_mcache.o",
        f"{obj_base}/tango/dcache/fd_dcache.o",
        f"{obj_base}/tango/fseq/fd_fseq.o",
        f"{obj_base}/tango/fctl/fd_fctl.o",
        f"{obj_base}/tango/tempo/fd_tempo.o",
        f"{obj_base}/tango/cnc/fd_cnc.o",
        f"{obj_base}/util/wksp/fd_wksp_helper.o",
        f"{obj_base}/util/wksp/fd_wksp_user.o",
        f"{obj_base}/util/shmem/fd_shmem_windows.o",
        f"{obj_base}/disco/topo/fd_topob.o",
        f"{obj_base}/disco/topo/fd_topo.o",
        log_obj,
        f"{obj_base}/util/pod/fd_pod.o",
        f"{obj_base}/util/fd_util.o",
        f"{obj_base}/ballet/siphash13/fd_siphash13.o",
        f"{obj_base}/ballet/pb/fd_pb_tokenize.o",
        f"{obj_base}/third_party/cjson/cJSON.o",
        f"{obj_base}/disco/events/fd_event_report.o",
        f"{obj_base}/disco/metrics/fd_metrics.o",
        f"{obj_base}/util/cstr/fd_cstr.o",
        f"{obj_base}/util/tile/fd_tile_threads.o",
    ]

    codec_objs = [
        f"{obj_base}/ballet/siphash13/fd_siphash13.o",
        f"{obj_base}/ballet/pb/fd_pb_tokenize.o",
        f"{obj_base}/third_party/cjson/cJSON.o",
        log_obj,
        f"{obj_base}/util/env/fd_env.o",
        f"{obj_base}/util/cstr/fd_cstr.o",
        f"{obj_base}/util/alloc/fd_alloc.o",
        f"{obj_base}/util/wksp/fd_wksp_admin.o",
    ]

    def write_manifest(path: str, objects: list[str]) -> None:
        with open(path, "w") as f:
            for obj in objects:
                f.write(obj + "\n")
        print(f"[+] wrote {path}")

    os.makedirs(lib_dir, exist_ok=True)
    write_manifest(supervisor_manifest, supervisor_objs)
    write_manifest(codec_manifest, codec_objs)


def cmd_build_tk(args, config: dict) -> None:
    """Build Tickoni Zig exe (replaces ci-run-build-tk.sh)."""
    fd_lib_dir = args.fd_lib_dir or config["targets"]["fd-tickoni-fd"]["lib_dir"]

    dry_run = getattr(args, "dry_run", False)
    cmd = ["zig", "build", f"-Dfd-lib-dir={fd_lib_dir}"]

    if dry_run:
        print(f"[dry-run] {' '.join(cmd)}")
        return

    print(f"[+] building tickoni with fd-lib-dir={fd_lib_dir}")
    subprocess.run(cmd, cwd=ROOT_DIR, check=True)
    print("[+] built tickoni")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Build orchestrator for Firedancer/Tickoni")
    parser.add_argument("--platform", default=None, help="Platform override")
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Show command without running",
    )
    parser.add_argument("--ldflags", default="",
                        help="Extra LDFLAGS_EXE (e.g. '--ldflags -Wl,-z,shstk')")
    parser.add_argument("--jobs", type=int, default=None,
                        help="Override parallel job count (default: nproc)")
    sub = parser.add_subparsers(dest="command")

    # build-fd
    p_fd = sub.add_parser("build-fd", help="Build Firedancer libs")
    p_fd.add_argument("target", help="Target name (e.g. fd-tickoni-fd)")
    p_fd.add_argument("mode", choices=["libs", "test", "cov"],
                      help="Build mode")
    p_fd.add_argument("compiler", nargs="?", default=None,
                      help="Compiler (default: platform-specific)")
    p_fd.add_argument("extras", nargs="?", default="",
                      help="Extra libs (e.g. 'lz4 blst zstd')")
    p_fd.add_argument("--builddir", default=None,
                      help="BUILDDIR name (default: fd-tickoni-fd)")
    p_fd.add_argument("--build-target", default="",
                      help="Additional make target (e.g. unit-test)")
    p_fd.add_argument("--arch", default=None, help="Windows arch (x86_64/arm64)")
    p_fd.add_argument("--run-unit-tests", action="store_true",
                      help="Also build the unit-test target and run it (run-unit-test)")

    # build-tk
    p_tk = sub.add_parser("build-tk", help="Build Tickoni Zig exe")
    p_tk.add_argument("fd_lib_dir", nargs="?", default=None,
                      help="FD lib dir (default: from config)")

    # nproc — return CPU count (replaces contrib/build/make-j for parallelism)
    sub.add_parser("nproc", help="Print CPU count")

    # make — wrap make with CPU count and GNUmakefile path (replaces make-j)
    p_make = sub.add_parser("make", help="Run make with platform-appropriate CPU count")
    p_make.add_argument("target", nargs="+", help="Make target(s)")

    args = parser.parse_args()

    if not args.command:
        parser.print_help()
        sys.exit(1)

    config = load_config()

    if args.command == "build-fd":
        cmd_build_fd(args, config)
    elif args.command == "build-tk":
        cmd_build_tk(args, config)
    elif args.command == "nproc":
        platform_name = platform_from_args(args)
        strategies = __import__("contrib.build.strategies", fromlist=["load"])
        strat = strategies.load(platform_name)
        if args.jobs is not None:
            print(args.jobs)
        else:
            print(strat.nproc())
    elif args.command == "make":
        platform_name = platform_from_args(args)
        strategies = __import__("contrib.build.strategies", fromlist=["load"])
        strat = strategies.load(platform_name)
        make = strat.resolve_make()
        if args.jobs is not None:
            jc = args.jobs
        else:
            # Passed by justfile from platform.sh jobs (single source)
            jc = int(os.environ["FD_BUILD_CORES"])
        cmd = [make, "-f", os.path.join(ROOT_DIR, "contrib/build/GNUmakefile"),
               f"-j{jc}", "-Otarget"] + args.target
        subprocess.run(cmd, cwd=ROOT_DIR, check=True)


if __name__ == "__main__":
    main()
