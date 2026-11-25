#!/usr/bin/env python3
"""Personal-agent slice entry point. Loaded by tandem_tools.py only when TANDEM_PERSONAL_AGENT=1 (default off).

Registers the connectors (contacts + calls, private file index), the audit viewer, then puts the confirm-before-act gate in front of
every other registered tool that is not read-only. See docs/PERSONAL_AGENT.md."""
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))   # agent/: safety.py and connectors/
import safety
from connectors import contacts_calls, file_index


def register(mcp, gate=None):
    g = gate or safety.Gate()

    @mcp.tool()
    def audit_recent(count: int = 8) -> str:
        """The latest things the assistant did or was refused, in plain lines: when, what, whether the user confirmed, the result, and how to undo it."""
        rows = g.audit.summary(max(1, min(count, 30)))
        return "\n".join(rows) or "Nothing has been logged yet."

    names = contacts_calls.register(mcp, gate=g) + file_index.register(mcp, gate=g) + ["audit_recent"]
    changed = safety.apply(mcp, g)       # existing tools: write/external ask first, read tools are audited
    return names, changed
