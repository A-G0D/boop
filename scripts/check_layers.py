#!/usr/bin/env python3
"""Layer check for the Swift app (one SwiftPM module, so the compiler cannot enforce layering; this does).

Layers, lowest first. A file may reference types declared in its own layer or a lower one, never a higher one:
  Core      Foundation only. Pure logic (turn-taking, scrubber, tags, markdown). Portable candidates: no AppKit, no audio, no UI.
  Platform  OS services: paths, mic capture, screen grab/OCR, login item.
  Wake, Voice   speech engines (wake word, speaker gate, TTS client). Use Core and Platform only. Never each other's internals.
  Agent     the lead harness client, prompts, prefire, control bus, usage. May use Core, Platform, Wake, Voice.
  Setup     first-run setup: hardware detection, model catalog and installer, permissions, step model. Uses Core and Platform.
  State     observable app state and chat storage (AppState, ChatStore, ChatRouter): the model the UI draws.
  UI        SwiftUI views, mascot, enrollment window. Reads State; never starts engines.
  App       controller and entry point: the only place that wires engines to the UI. main.swift may name Checks/Dev flags.
  Checks, Dev   self-tests and demo flags: may use anything.
Rules checked: (1) Core imports only Foundation; (2) no upward references (known debt listed in LAYER_DEBT, which must only shrink).
Usage: scripts/check_layers.py [--graph]"""
import re, sys
from pathlib import Path
SRC = Path(__file__).resolve().parents[1] / "platform/macos/Sources/Tandem"
RANK = {"Core": 0, "Platform": 1, "Wake": 2, "Voice": 2, "Agent": 3, "Setup": 3, "State": 4, "UI": 5, "App": 6, "Checks": 9, "Dev": 9}
CORE_IMPORTS = {"Foundation"}
# (file, referenced type) pairs that go upward today. Do not add to this list: fix the dependency or move the type.
LAYER_DEBT = {
    ("Wake/WakeStore.swift", "SelfTest"),      # uses SelfTest.load16k: move the wav loader to Platform/WavFile
    ("Agent/MemoryHook.swift", "Chat"),        # takeRoll(_ chat: Chat): take (id, messages) instead
}

files = {p: p.read_text() for p in SRC.glob("*/*.swift")} | {p: p.read_text() for p in SRC.glob("*.swift")}
layer = lambda p: p.parent.name if p.parent != SRC else "App"
decl = {}
for p, t in files.items():
    for n in re.findall(r"^(?:@\w+\s+)*(?:(?:public|private|fileprivate|final|indirect)\s+)*(?:class|struct|enum|actor|protocol)\s+(\w+)", t, re.M):
        decl.setdefault(n, p)
bad, graph, up = [], {}, set()
for p, t in files.items():
    L = layer(p)
    code = re.sub(r"//[^\n]*", "", t)
    if L == "Core":
        for imp in re.findall(r"^import\s+(\w+)", t, re.M):
            if imp not in CORE_IMPORTS:
                bad.append(f"{p.relative_to(SRC)}: Core imports {imp}")
    for n, dp in decl.items():
        if dp == p or not re.search(r"\b" + n + r"\b", code):
            continue
        D = layer(dp)
        graph.setdefault((L, D), set()).add(n)
        if RANK[D] > RANK[L] and L not in ("Checks", "Dev") and p.name != "main.swift":
            up.add((str(p.relative_to(SRC)), n, L, D))
new = [u for u in sorted(up) if (u[0], u[1]) not in LAYER_DEBT]
if "--graph" in sys.argv:
    for (a, b), names in sorted(graph.items()):
        if a != b: print(f"{a:9} -> {b:9} {len(names):3} types")
    for u in sorted(up): print("UPWARD", *u)
for b in bad: print("FAIL", b)
for u in new: print("FAIL upward reference: %s uses %s (%s -> %s)" % u)
print("layers ok" if not bad and not new else f"{len(bad)+len(new)} violation(s)")
sys.exit(1 if bad or new else 0)
