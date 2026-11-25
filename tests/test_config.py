#!/usr/bin/env python3
"""core/boop_config.py: support-dir and key lookup order, and no machine-specific paths. Needs no network or keys."""
import os, sys, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "core"))
tmp = tempfile.mkdtemp()
os.environ.update(BOOP_CONFIG_DIR=tmp, TANDEM_SUPPORT_DIR=tmp + "/support")
os.environ.pop("DEEPSEEK_API_KEY", None)
import boop_config as c
n = bad = 0
def check(name, cond):
    global n, bad
    n += 1; bad += not cond; print(("ok   " if cond else "FAIL ") + name)
check("root is the repo", c.ROOT == ROOT)
check("support dir honours TANDEM_SUPPORT_DIR", str(c.support_dir()) == tmp + "/support")
check("projects falls back to the shipped example", c.projects_file() == ROOT / "config" / "projects.example.json")
if not c.IS_MAC:
    check("no key without env or config", c.deepseek_key() is None)
(Path(tmp) / "config.env").write_text("# c\nexport DEEPSEEK_API_KEY='test-value'\nBOOP_USAGE_CMD=echo hi\n")
c._keychain = lambda account: None            # a developer machine may have a real Keychain entry
check("key read from config.env", c.deepseek_key() == "test-value")
check("setting read from config.env", c.setting("BOOP_USAGE_CMD") == "echo hi")
os.environ["DEEPSEEK_API_KEY"] = "from-env"
check("env wins over config.env", c.deepseek_key() == "from-env")
check("venv python path", str(c.venv_python()).endswith(("bin/python", "Scripts/python.exe")))
import json
check("example projects parse", isinstance(json.loads((ROOT / "config" / "projects.example.json").read_text()), dict))
print(f"{n - bad}/{n} passed"); sys.exit(1 if bad else 0)
