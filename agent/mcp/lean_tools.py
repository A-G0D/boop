"""Lean tool layout for the Tandem MCP server (TANDEM_LEAN_PROMPT=1; default off, the full toolset stays untouched).
Why: every tool schema is part of the cached prompt prefix on every turn and every cold start. 75 schemas were ~9k tokens.
What: a small EAGER set (prompts/lean/tools.json) keeps its schema, with a short description and without pydantic's per-property
"title" noise; every other tool becomes DEFERRED and is reached through two stable meta tools:
  tool_search(query)           -> signatures + one-liners of matching deferred tools (query "" or a group name lists the group)
  tool_call(name, args)        -> runs a deferred tool; wrong args come back with the signature so the model self-corrects
The tool list never changes during a process life, so the prefix stays byte-stable (no per-turn tool swapping: it would miss the cache).
Serialization is deterministic: eager order is the file order, groups render in file order, nothing depends on dict hashing."""
import json, os, re
import sys
from pathlib import Path as _P
sys.path.insert(0, str(_P(__file__).resolve().parents[2] / "core"))
import boop_config
from pathlib import Path

CFG_PATH = Path(os.environ.get("TANDEM_LEAN_TOOLS", boop_config.ROOT / "config" / "prompts" / "lean_tools.json"))


def _strip_titles(o):
    if isinstance(o, dict):
        return {k: _strip_titles(v) for k, v in o.items() if k != "title" or not isinstance(v, str)}
    if isinstance(o, list): return [_strip_titles(x) for x in o]
    return o


def _sig(tool):
    props = tool.parameters.get("properties", {}); req = set(tool.parameters.get("required", []))
    parts = []
    for k, v in props.items():
        t = v.get("type", "any"); d = v.get("default", None)
        parts.append(f"{k}: {t}" + ("" if k in req else f" = {json.dumps(d)}"))
    return f"{tool.name}({', '.join(parts)})"


def _brief(tool):
    """name(a, b?) - b? is optional. Enough for the model to call a deferred tool without a tool_search round trip."""
    props = tool.parameters.get("properties", {}); req = set(tool.parameters.get("required", []))
    return f"{tool.name}({','.join(k + ('' if k in req else '?') for k in props)})"


def _oneliner(desc, cap=150):
    s = re.sub(r"\s+", " ", (desc or "").strip())
    m = re.match(r"(.+?(?<!e\.g)(?<!i\.e)[.!?])(\s|$)", s)
    s = m.group(1) if m else s
    return s if len(s) <= cap else s[:cap - 1].rstrip() + "…"


def apply(mcp):
    cfg = json.loads(CFG_PATH.read_text())
    tm = mcp._tool_manager; all_tools = dict(tm._tools)
    eager = [n for n in cfg["eager"] if n in all_tools]
    groups = {g: [n for n in ns if n in all_tools and n not in eager] for g, ns in cfg["groups"].items()}
    grouped = {n for ns in groups.values() for n in ns}
    groups["other"] = sorted(n for n in all_tools if n not in eager and n not in grouped)   # new tools land here, never lost
    groups = {g: ns for g, ns in groups.items() if ns}
    deferred = {n: all_tools[n] for ns in groups.values() for n in ns}
    for n in list(all_tools):
        if n not in eager: tm.remove_tool(n)
    for n in eager:
        t = tm._tools[n]
        if n in cfg.get("descriptions", {}): t.description = cfg["descriptions"][n]
        t.parameters = _strip_titles(t.parameters)
    index = "; ".join(f"{g}: {' '.join(_brief(deferred[n]) for n in ns)}" for g, ns in groups.items())

    @mcp.tool()
    def tool_search(query: str = "") -> str:
        """Signatures of tools not listed here. query: a group name, a tool name, or words; empty lists the groups."""
        q = (query or "").strip().lower()
        if not q: return "\n".join(f"{g}: {' '.join(_brief(deferred[n]) for n in ns)}" for g, ns in groups.items())
        names = groups.get(q) or [n for n in deferred if q == n or q in n]
        if not names:
            words = [w for w in re.findall(r"[a-z0-9_]+", q) if len(w) > 2]
            scored = sorted(((sum(w in (n + " " + (deferred[n].description or "")).lower() for w in words), n) for n in deferred), key=lambda x: (-x[0], x[1]))
            names = [n for s, n in scored if s > 0][:6]
        if not names: return "No match. Groups: " + index
        return "\n".join(f"{_sig(deferred[n])}: {_oneliner(deferred[n].description, 400)}" for n in names[:12])

    @mcp.tool()
    async def tool_call(name: str, args: dict = {}) -> str:
        """placeholder"""
        name = (name or "").replace("mcp__tandem-tools__", "").strip()
        if name == "tool_search": return tool_search(str((args or {}).get("query", "")))
        t = deferred.get(name)
        if t is None:
            return f"No tool '{name}'. " + ("Did you mean: " + ", ".join(n for n in deferred if name in n or n in name) + "?" if any(name in n or n in name for n in deferred) else "Call tool_search().")
        try:
            r = await t.run(args or {}, convert_result=False)
        except Exception as e:
            return f"{name} failed ({' '.join(str(e).split(chr(10))[:3])[:160]}). Signature: {_sig(t)}"
        return r if isinstance(r, str) else json.dumps(r, default=str)
    tm._tools["tool_call"].description = "Run a tool that is not listed here: name plus args object. name(arg,opt?) per tool; tool_search(name) gives details. " + index
    for n in ("tool_search", "tool_call"): tm._tools[n].parameters = _strip_titles(tm._tools[n].parameters)
    return {"eager": eager, "deferred": list(deferred)}
