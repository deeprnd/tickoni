"""The Windows FD build's libuuid.a is an empty archive, never a fake symbol."""

import shutil
import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))

from contrib.build.strategies.windows import create_empty_libuuid


def test_empty_libuuid_is_a_member_less_ar_archive(tmp_path):
    create_empty_libuuid(str(tmp_path))
    assert (tmp_path / "libuuid.a").read_bytes() == b"!<arch>\n"


def test_empty_libuuid_defines_no_symbol(tmp_path):
    nm = shutil.which("llvm-nm") or shutil.which("nm")
    if nm is None:
        pytest.skip("no nm on this host to list archive symbols")
    create_empty_libuuid(str(tmp_path))
    out = subprocess.run([nm, str(tmp_path / "libuuid.a")], capture_output=True, text=True)
    assert "uuid_generate" not in out.stdout


def test_empty_libuuid_fails_for_a_missing_lib_dir(tmp_path):
    with pytest.raises(RuntimeError):
        create_empty_libuuid(str(tmp_path / "missing"))
