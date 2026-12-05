"""The live-model setup and test runner must use the same local assets."""

import importlib.util
import sys
from pathlib import Path


setup_dir = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(setup_dir))
platform_spec = importlib.util.spec_from_file_location("platform", setup_dir / "platform.py")
platform_module = importlib.util.module_from_spec(platform_spec)
sys.modules["platform"] = platform_module
platform_spec.loader.exec_module(platform_module)

from config import load_config  # noqa: E402
from install.strategies.hf_model import HfModelStrategy  # noqa: E402
from install.strategies.llama_cpp_download import LlamaCppDownloadStrategy  # noqa: E402


def test_setup_dry_run_uses_repo_build_paths_from_any_directory(monkeypatch, tmp_path, capsys):
    monkeypatch.delenv("TK_LLAMA_CPP_DIR", raising=False)
    monkeypatch.delenv("TK_HF_MODEL_DIR", raising=False)
    monkeypatch.delenv("TK_HF_MODEL_FILE", raising=False)
    monkeypatch.chdir(tmp_path)
    config = load_config()
    repo_root = setup_dir.parent.parent

    LlamaCppDownloadStrategy().execute(config["tools"]["llama-cpp"], config, "macos-arm", True)
    HfModelStrategy().execute(config["tools"]["hf-model"], config, "macos-arm", True)

    output = capsys.readouterr().out
    assert str(repo_root / "build" / "llama.cpp") in output
    assert str(repo_root / "build" / "models" / "gemma-4-E2B-it-qat-UD-Q4_K_XL.gguf") in output


def test_setup_dry_run_honors_asset_overrides(monkeypatch, tmp_path, capsys):
    monkeypatch.setenv("TK_LLAMA_CPP_DIR", str(tmp_path / "server"))
    monkeypatch.setenv("TK_HF_MODEL_DIR", str(tmp_path / "models"))
    monkeypatch.setenv("TK_HF_MODEL_FILE", "custom.gguf")
    config = load_config()

    LlamaCppDownloadStrategy().execute(config["tools"]["llama-cpp"], config, "macos-arm", True)
    HfModelStrategy().execute(config["tools"]["hf-model"], config, "macos-arm", True)

    output = capsys.readouterr().out
    assert str(tmp_path / "server") in output
    assert str(tmp_path / "models" / "custom.gguf") in output
