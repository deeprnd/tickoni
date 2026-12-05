"""Config loading and version resolution."""
import json
import os
import subprocess


def load_config():
    """Load tool-versions.json from the script's directory."""
    script_dir = os.path.dirname(os.path.abspath(__file__))
    json_path = os.path.join(script_dir, 'tool-versions.json')
    with open(json_path) as f:
        return json.load(f)


def resolve_tool_path(path):
    """Resolve configured tool paths relative to the repository root."""
    expanded = os.path.expandvars(os.path.expanduser(path))
    if os.path.isabs(expanded):
        return os.path.normpath(expanded)
    repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    return os.path.normpath(os.path.join(repo_root, expanded))


def env_flag(name):
    """Interpret an environment variable as a boolean flag.

    Accepts the common truthy spellings (``1``, ``true``, ``yes``, ``on``,
    case-insensitive) so callers such as ``TK_SKIP_IDEMPOTENCY=1`` and
    ``TK_SKIP_IDEMPOTENCY=true`` behave identically.
    """
    return os.environ.get(name, '').strip().lower() in ('1', 'true', 'yes', 'on')


def resolve_version(config, version_ref):
    """Resolve a version reference from config.versions."""
    if not version_ref:
        return None
    versions = config.get('versions', {})
    val = versions.get(version_ref)
    if val is None:
        return None
    if isinstance(val, dict):
        return str(val.get('version', ''))
    return str(val)


def _apt_update():
    """Run apt-get update once (cached)."""
    if not hasattr(_apt_update, '_updated'):  # type: ignore[attr-defined]
        try:
            subprocess.run(
                ['sudo', '-n', 'apt-get', 'update', '-qq'],
                capture_output=True, timeout=120
            )
        except Exception:
            pass
        _apt_update._updated = True  # type: ignore[attr-defined]
