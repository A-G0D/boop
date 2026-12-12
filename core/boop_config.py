"""Shared configuration for every Python helper (stdlib only, safe to import from any venv, macOS or Windows).

Locations
  root        BOOP_ROOT, else the parent of this core/ folder
  state       BOOP_STATE, else <root>/.boop        (generated: agent-home/mcp.json, tasks, logs)
  support     TANDEM_SUPPORT_DIR, else the OS app-data folder (macOS ~/Library/Application Support/Tandem,
              Windows %APPDATA%/Tandem, Linux ~/.local/share/Tandem). Voiceprints, chats, caches: never in the repo.
  config dir  BOOP_CONFIG_DIR, else ~/.config/boop        (config.env: KEY=VALUE lines, parsed, never executed)

Secrets are looked up in this order and never printed:
  DeepSeek:  env DEEPSEEK_API_KEY -> OS keychain (service "boop", account "deepseek") -> config.env
  Anthropic: env ANTHROPIC_API_KEY -> OS keychain (service "boop", account "anthropic") -> config.env   (optional)
"""
import os, re, subprocess, sys
from pathlib import Path

IS_WIN = os.name == "nt"
IS_MAC = sys.platform == "darwin"
HOME = Path.home()
ROOT = Path(os.environ.get("BOOP_ROOT") or Path(__file__).resolve().parent.parent)
STATE = Path(os.environ.get("BOOP_STATE") or ROOT / ".boop")
CONFIG_DIR = Path(os.environ.get("BOOP_CONFIG_DIR") or HOME / ".config" / "boop")
CONFIG_FILE = CONFIG_DIR / "config.env"
KEYCHAIN_SERVICE = os.environ.get("BOOP_KEYCHAIN_SERVICE", "boop")


def support_dir():
    env = os.environ.get("TANDEM_SUPPORT_DIR")
    if env:
        return Path(os.path.expanduser(env))
    if IS_MAC:
        return HOME / "Library" / "Application Support" / "Tandem"
    if IS_WIN:
        return Path(os.environ.get("APPDATA") or HOME / "AppData" / "Roaming") / "Tandem"
    return Path(os.environ.get("XDG_DATA_HOME") or HOME / ".local" / "share") / "Tandem"


def _read_env_file(path):
    out = {}
    try:
        for line in open(path, encoding="utf-8"):
            m = re.match(r"\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$", line)
            if m and not line.lstrip().startswith("#"):
                out[m.group(1)] = m.group(2).strip().strip("\"'")
    except OSError:
        pass
    return out


def setting(name, default=None):
    """A non-secret setting: environment first, then config.env."""
    v = os.environ.get(name)
    if v not in (None, ""):
        return v
    return _read_env_file(CONFIG_FILE).get(name, default)


def _keychain(account):
    """macOS Keychain via `security`. Windows Credential Manager is a TODO (see docs/PORTING.md); returns None there."""
    if not IS_MAC:
        return None
    try:
        r = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", account, "-w"],
                           capture_output=True, text=True, timeout=3)
        return r.stdout.strip() if r.returncode == 0 and r.stdout.strip() else None
    except Exception:
        return None


def local_mode():
    """True when the app asked for the local engine (TANDEM_LEAD=local): no cloud model may be called."""
    return os.environ.get("TANDEM_LEAD") == "local"


def deepseek_key():
    if local_mode():
        return None
    return os.environ.get("DEEPSEEK_API_KEY") or _keychain("deepseek") or _read_env_file(CONFIG_FILE).get("DEEPSEEK_API_KEY") or None


def anthropic_key():
    if local_mode():
        return None
    return os.environ.get("ANTHROPIC_API_KEY") or _keychain("anthropic") or _read_env_file(CONFIG_FILE).get("ANTHROPIC_API_KEY") or None


def projects_file():
    """The user's project registry: BOOP_PROJECTS, else <config dir>/projects.json, else the shipped generic example."""
    for p in (setting("BOOP_PROJECTS"), CONFIG_DIR / "projects.json"):
        if p and Path(os.path.expanduser(str(p))).is_file():
            return Path(os.path.expanduser(str(p)))
    return ROOT / "config" / "projects.example.json"


def lg_command():
    """The optional local knowledge-graph CLI (BOOP_LG_BIN). None when not configured or missing."""
    b = setting("BOOP_LG_BIN")
    return os.path.expanduser(b) if b and Path(os.path.expanduser(b)).is_file() else None


def memory_dir():
    """Optional folder of the user's own notes the agent may search (BOOP_NOTES_DIR). None when unset."""
    d = setting("BOOP_NOTES_DIR")
    return Path(os.path.expanduser(d)) if d and Path(os.path.expanduser(d)).is_dir() else None


def venv_python(name=".venv"):
    """Interpreter of a venv under the repo root: .venv (main), .venv-kyutai, .venv-decider."""
    rel = Path("Scripts") / "python.exe" if IS_WIN else Path("bin") / "python"
    return ROOT / name / rel


def agent_home():
    """The lead agent's working folder with the generated mcp.json."""
    return STATE / "agent-home"


def load_secrets_into_env():
    """Export DEEPSEEK_API_KEY / ANTHROPIC_API_KEY (and optional model/base-url overrides) from the lookup chain."""
    if local_mode():
        return
    k = deepseek_key()
    if k:
        os.environ["DEEPSEEK_API_KEY"] = k
    k = anthropic_key()
    if k:
        os.environ["ANTHROPIC_API_KEY"] = k
    cfg = _read_env_file(CONFIG_FILE)
    for v in ("DEEPSEEK_MODEL", "DEEPSEEK_BASE_URL"):
        if not os.environ.get(v) and cfg.get(v):
            os.environ[v] = cfg[v]
