"""Regression tests for portable llama-server runtime paths."""

import sys
from pathlib import Path


sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from contrib.test import orchestrator

# The CLI adds contrib/test to sys.path and imports this as `infra.llama_server`.
# Use that same module identity so the stop-path regression test patches the
# actual dependency used by Orchestrator.
from infra import llama_server


def test_runtime_paths_use_platform_temp_directory(monkeypatch, tmp_path):
    monkeypatch.setattr(llama_server.tempfile, "gettempdir", lambda: str(tmp_path))

    assert llama_server.pid_file_path() == str(tmp_path / "llama_server.pid")
    assert llama_server.log_file_path(12345) == str(tmp_path / "llama_server_12345.log")


def test_orchestrator_stop_uses_same_pid_path(monkeypatch, tmp_path):
    monkeypatch.setattr(llama_server.tempfile, "gettempdir", lambda: str(tmp_path))
    observed = {}

    def fake_stop_server(pid_file):
        observed["pid_file"] = pid_file
        return 0

    monkeypatch.setattr(llama_server, "stop_server", fake_stop_server)
    orchestrator.Orchestrator().llm_server_stop()

    assert Path(observed["pid_file"]) == tmp_path / "llama_server.pid"


def test_system_asset_paths_match_setup_manifest_from_any_directory(monkeypatch, tmp_path):
    monkeypatch.delenv("TK_LLAMA_CPP_DIR", raising=False)
    monkeypatch.delenv("TK_HF_MODEL_DIR", raising=False)
    monkeypatch.delenv("TK_HF_MODEL_FILE", raising=False)
    monkeypatch.chdir(tmp_path)

    repo_root = Path(__file__).resolve().parents[3]
    run = orchestrator.Orchestrator()

    assert Path(run.LLAMA_DIR) == repo_root / "build" / "llama.cpp"
    assert Path(run.MODEL_DIR) == repo_root / "build" / "models"
    assert run.MODEL_FILE == "gemma-4-E2B-it-qat-UD-Q4_K_XL.gguf"


def test_system_asset_path_overrides_apply_to_test_runner(monkeypatch, tmp_path):
    monkeypatch.setenv("TK_LLAMA_CPP_DIR", str(tmp_path / "server"))
    monkeypatch.setenv("TK_HF_MODEL_DIR", str(tmp_path / "models"))
    monkeypatch.setenv("TK_HF_MODEL_FILE", "custom.gguf")

    run = orchestrator.Orchestrator()

    assert Path(run.LLAMA_DIR) == tmp_path / "server"
    assert Path(run.MODEL_DIR) == tmp_path / "models"
    assert run.MODEL_FILE == "custom.gguf"
