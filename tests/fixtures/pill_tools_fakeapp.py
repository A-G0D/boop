"""Stand-in for the Tandem app control bus (tests only). Usage: TANDEM_SUPPORT_DIR=<dir> python pill_tools_fakeapp.py [seconds]"""
import os, sys, json, time
from pathlib import Path
base = Path(os.environ["TANDEM_SUPPORT_DIR"]) / "control"; base.mkdir(parents=True, exist_ok=True)
end = time.time() + float(sys.argv[1] if len(sys.argv) > 1 else 20)
while time.time() < end:
    for f in sorted(base.glob("*.json")):
        if f.name.endswith(".result.json"): continue
        try: c = json.loads(f.read_text())
        except Exception: continue
        f.unlink()
        (base / (f.name[:-5] + ".result.json")).write_text(json.dumps({"ok": True, "message": f"fake ok {c['cmd']} {json.dumps(c['args'])}"}))
    time.sleep(0.1)
