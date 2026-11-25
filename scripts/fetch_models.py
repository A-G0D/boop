#!/usr/bin/env python3
"""Downloads the models listed in config/models.toml (needs huggingface_hub from the main venv).
  fetch_models.py [--tier lite|full] [--extra] [--list]
dest = swift -> <cache>/qwen3-speech/models/<repo> (the speech-swift loader's folder, honours QWEN3_CACHE_DIR)
dest = hf    -> the Hugging Face cache (honours HF_HOME). Models are never stored in this repository."""
import argparse, os, sys, tomllib
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
ap = argparse.ArgumentParser(); ap.add_argument("--tier", default="lite"); ap.add_argument("--extra", action="store_true"); ap.add_argument("--list", action="store_true")
a = ap.parse_args()
models = tomllib.loads((ROOT / "config" / "models.toml").read_text())["model"]
want = [m for m in models if m["tier"] == "lite" or (m["tier"] == "full" and a.tier == "full") or (m["tier"] == "extra" and a.extra)]
swift_root = Path(os.environ.get("QWEN3_CACHE_DIR") or Path.home() / "Library" / "Caches" / "qwen3-speech") / "models"
for m in want:
    print(f'{m["id"]:16} {m["repo"]:55} {m["size_mb"]:>8} MB  {m["license"]}')
if a.list:
    sys.exit(0)
from huggingface_hub import snapshot_download
for m in want:
    kw = dict(repo_id=m["repo"], revision=m["revision"] if m["dest"] == "swift" else None)
    if m["dest"] == "swift":
        kw["local_dir"] = str(swift_root / m["repo"])
    if m.get("include"):
        kw["allow_patterns"] = m["include"].split()
    print("fetching", m["id"], flush=True)
    snapshot_download(**kw)
