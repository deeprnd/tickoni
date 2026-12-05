"""Hugging Face model download strategy — ensure the ``hf`` CLI, then download."""
import os
import subprocess
import sys
from ..base import InstallStrategy
from .. import register
from .hf_cli import ensure_hf_cli
from config import resolve_tool_path


@register('hf_model')
class HfModelStrategy(InstallStrategy):
    """Download a GGUF model from Hugging Face."""

    def execute(self, tool: dict, config: dict, platform_str: str, dry_run: bool) -> None:
        repo_id = tool['parameters'].get(
            'repo_id', 'unsloth/gemma-4-E2B-it-qat-GGUF'
        )
        model_file = os.environ.get('TK_HF_MODEL_FILE', tool['parameters']['model_file'])
        model_dir = resolve_tool_path(os.environ.get('TK_HF_MODEL_DIR', tool['parameters']['model_dir']))
        model_path = os.path.join(model_dir, model_file)

        # Check if already downloaded
        if os.path.isfile(model_path) and os.path.getsize(model_path) > 0:
            print(f"model already present: {model_path}")
            return

        if dry_run:
            print(f"  [DRY-RUN] Would download {repo_id}/{model_file} -> {model_path}")
            return

        # Ensure hf CLI
        hf = ensure_hf_cli()

        # Create model dir
        os.makedirs(model_dir, exist_ok=True)

        # Download
        print(f"downloading {repo_id}/{model_file} with hf...")
        result = subprocess.run(
            [hf, 'download', repo_id, model_file, '--local-dir', model_dir],
            capture_output=True, text=True
        )
        if result.returncode != 0:
            print(f"ERROR: hf download failed: {result.stderr}", file=sys.stderr)
            sys.exit(1)

        # Verify
        if not os.path.isfile(model_path):
            print(f"download finished but model file is missing: {model_path}", file=sys.stderr)
            sys.exit(1)

        print(f"model present: {model_path}")
