#!/usr/bin/env python3
"""Windows platform strategy for Firedancer build.

Handles: clang discovery (x86intrin.h check), space-in-path LLVM symlink,
the empty libuuid.a, and arch normalization.
"""

import os
import subprocess
import sys
import shutil


def resolve_make() -> str:
    """Resolve GNU make on Windows (MSYS2)."""
    if (make := os.environ.get("JUST_GMAKE")) and os.path.isfile(make):
        return make
    if (gmake := shutil.which("gmake")):
        return gmake
    if (make := shutil.which("make")):
        return make
    raise RuntimeError("cannot find GNU make on Windows")


def resolve_ar(compiler: str) -> str:
    """Resolve archive tool on Windows."""
    if (ar := os.environ.get("AR")):
        return ar
    candidates: list[str] = []
    if "clang" in compiler.lower():
        candidates = ["llvm-ar", "gcc-ar", "ar"]
    else:
        candidates = ["gcc-ar", "ar", "llvm-ar"]
    for candidate in candidates:
        if (path := shutil.which(candidate)):
            return path
    raise RuntimeError(
        "No archive tool found for Windows FD build; "
        "set AR or install gcc-ar, llvm-ar, or ar"
    )


def find_clang(requested: str, arch: str) -> str:
    """Find a working clang on Windows with x86intrin.h.

    Tries PATH first, then LLVM WinGet packages, then /c/Program Files/LLVM.
    Returns the full path to the clang binary.
    """

    def header_check(path: str) -> bool:
        """Check if clang can find x86intrin.h for the given arch."""
        target_map = {
            "x86_64": "x86_64-pc-windows-msvc",
            "arm64": "aarch64-pc-windows-msvc",
        }
        target = target_map.get(arch, "x86_64-pc-windows-msvc")
        try:
            out = subprocess.check_output(
                [path, "-target", target,
                 "-print-file-name=include/x86intrin.h"],
                stderr=subprocess.DEVNULL, text=True).strip()
            if out and os.path.isfile(out):
                return True
        except Exception:
            pass
        return False

    # An explicit compiler is useful on native-Windows Python, whose PATH can
    # differ from the Git-Bash PATH used by Make.
    requested = os.environ.get("TK_WINDOWS_CC", requested)

    # Try PATH first
    current = shutil.which(requested)
    if current and header_check(current):
        return current

    # Try LLVM WinGet packages
    local_appdata = os.environ.get("LOCALAPPDATA", "")
    llvm_paths: list[str] = [
        r"C:\Program Files\LLVM\bin",
        r"/c/Program Files/LLVM/bin",
    ]
    if local_appdata:
        import glob
        for root in glob.glob(
            os.path.join(local_appdata, "Microsoft", "WinGet",
                         "Packages", "LLVM.LLVM_*")
        ):
            if os.path.isdir(root):
                llvm_paths.append(root)
                llvm_paths.append(os.path.join(root, "bin"))

    for llvm_path in llvm_paths:
        if not os.path.isdir(llvm_path):
            continue
        candidates = [os.path.join(llvm_path, requested)]
        if not requested.lower().endswith(".exe"):
            candidates.append(os.path.join(llvm_path, f"{requested}.exe"))
        for candidate in candidates:
            if os.access(candidate, os.X_OK) and header_check(candidate):
                return candidate

    # Fallback: PATH clang even without header check
    if current:
        return current

    raise RuntimeError(
        f"Windows compiler '{requested}' not found on PATH; "
        "install LLVM or set TK_WINDOWS_CC"
    )


def handle_space_in_path(cc: str) -> tuple[str, dict[str, str]]:
    """Handle LLVM paths with spaces by creating a /tmp/.tickoni-llvm symlink.

    Firedancer's Makefile passes CC through /usr/bin/sh on MSYS2, which splits
    paths with spaces. Returns (fixed_cc, env_overrides).
    """
    if " " not in cc:
        return cc, {}

    # Use cygpath if available to convert to Unix path.
    # cygpath preserves spaces; make's shell still splits on spaces
    # in recipes (e.g. "-D" becomes a shell option), so only use it
    # when spaces are eliminated (uncommon edge case).  Otherwise
    # fall through to the symlink approach which avoids spaces.
    cygpath = shutil.which("cygpath")
    if cygpath:
        try:
            cc_unix = subprocess.check_output(
                [cygpath, "-u", cc], text=True,
                stderr=subprocess.DEVNULL).strip()
            if " " not in cc_unix:
                return cc_unix, {}
        except Exception:
            pass

    # Fallback: create symlink tree under /tmp/.tickoni-llvm
    symlink_root = "/tmp/.tickoni-llvm"
    llvm_bin_dir = os.path.dirname(os.path.abspath(cc))
    try:
        if not os.path.exists(symlink_root):
            # Find the LLVM root (parent of bin/)
            llvm_root = os.path.dirname(llvm_bin_dir)
            os.symlink(llvm_root, symlink_root)
    except (FileExistsError, OSError):
        pass

    # Prepend the aliased LLVM bin directory to PATH and use just "clang".
    # Adding its parent would leave the compiler undiscoverable and can select
    # an unrelated clang earlier in the inherited PATH.
    env = {"PATH": os.path.join(symlink_root, "bin") + os.pathsep + os.environ.get("PATH", "")}
    return "clang", env


def create_empty_libuuid(libdir: str) -> None:
    """Write an empty libuuid.a (an ar archive with no members) into libdir.

    The prebuilt Windows FD archives carry a `libuuid.a` default-library
    reference from RocksDB metadata, and lld fails on a default library it
    cannot find. Nothing in the tree calls a libuuid symbol, so the reference
    needs an archive to exist, not code: an empty one satisfies the lookup and
    defines no symbol. If a real `uuid_generate` reference ever appears, the
    link then fails on it instead of linking a fake implementation (the
    contribution guide forbids faking Firedancer symbols to satisfy linkage);
    the fix is to drop the object that carries it from the Windows archive
    list.

    Fails, rather than skipping, when libdir does not exist: a missing
    archive would surface later as a link error far from its cause.
    """
    if not os.path.isdir(libdir):
        raise RuntimeError(f"Windows FD lib dir not found for libuuid.a: {libdir}")
    ar_archive = os.path.join(libdir, "libuuid.a")
    with open(ar_archive, "wb") as f:
        f.write(b"!<arch>\n")
    print(f"[+] wrote empty {ar_archive}")


def arch_normalize(raw_arch: str) -> str:
    """Normalize Windows arch string to x86_64 or arm64."""
    mapping = {
        "x86": "x86_64", "amd64": "x86_64", "x86_64": "x86_64",
        "arm": "arm64", "aarch64": "arm64", "arm64": "arm64",
    }
    return mapping.get(raw_arch.lower(), raw_arch)


def nproc() -> int:
    """Return CPU count on Windows."""
    try:
        return int(os.cpu_count() or 1)
    except Exception:
        return 1
