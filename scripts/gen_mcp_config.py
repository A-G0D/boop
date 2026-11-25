#!/usr/bin/env python3
"""Writes <state>/agent-home/mcp.json for the lead agent: the toolkit server, plus the optional knowledge-graph server.
The file is generated per machine and git-ignored: it holds absolute paths and, if you use a graph, its grant token
(taken from env or ~/.config/boop/config.env: BOOP_LG_BIN, LG_MCP_GRANT, LG_DATA_DIR). Nothing here is ever committed."""
import json, os, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "core"))
import boop_config as cfg

servers = {"tandem-tools": {"command": str(cfg.venv_python()), "args": [str(cfg.ROOT / "agent" / "mcp" / "tandem_tools.py")]}}
lg = cfg.lg_command()
if lg:
    env = {k: cfg.setting(k) for k in ("LG_MCP_GRANT", "LG_DATA_DIR") if cfg.setting(k)}
    servers["local-graph"] = {"command": lg, "args": ["mcp"], **({"env": env} if env else {})}
out = cfg.agent_home() / "mcp.json"
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(json.dumps({"mcpServers": servers}, indent=1))
os.chmod(out, 0o600)
print("wrote", out, "servers:", ", ".join(servers))
