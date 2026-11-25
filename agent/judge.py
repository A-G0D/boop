#!/usr/bin/env python3
"""Is this speech addressed to the voice assistant? Reads {"text","last_reply","age"} on stdin, prints YES or NO.
The DeepSeek key is read here (environment, keychain or ~/.config/boop/config.env; see core/boop_config.py), never by the app."""
import os, json, urllib.request
import sys
from pathlib import Path as _P
sys.path.insert(0, str(_P(__file__).resolve().parents[1] / "core"))
import boop_config

api_key = boop_config.deepseek_key

req = json.load(sys.stdin)
text, last, age = req.get("text", ""), req.get("last_reply", ""), req.get("age")
context = (f'The assistant spoke {int(age)} seconds ago and said: "{last[:300]}"' if last and age is not None and age < 150
           else "The assistant has not said anything recently, so this is not a follow-up.")
prompt = f"""You are a filter for a voice assistant named Tandem that listens on the user's Mac.
Decide whether the latest speech is ADDRESSED TO the assistant (a question, command, request, or follow-up meant for it) or NOT (the user talking to another person, talking to themselves, narrating or thinking aloud, apologising, background TV or video, or a stray fragment).
Users ramble with "um", "like", "so": a rambling question aimed at the assistant is still YES. Narration about what the user is doing, or comments about the assistant to someone else, are NO.
{context}
Latest speech: "{text}"
Answer with exactly one word: YES or NO."""
k = api_key()
if not k:
    print("UNKNOWN"); sys.exit(0)
body = {"model": os.environ.get("DEEPSEEK_MODEL", "deepseek-flash"), "max_tokens": 8, "temperature": 0, "thinking": {"type": "disabled"},
        "messages": [{"role": "user", "content": prompt}]}
r = urllib.request.Request("https://api.deepseek.com/anthropic/v1/messages", data=json.dumps(body).encode(),
                           headers={"content-type": "application/json", "anthropic-version": "2023-06-01",
                                    "x-api-key": k, "authorization": "Bearer " + k})
try:
    resp = json.load(urllib.request.urlopen(r, timeout=4))
    out = " ".join(b.get("text", "") for b in resp.get("content", []) if b.get("type") == "text").upper()
    print("YES" if "YES" in out and "NO" not in out.replace("KNOW", "") else ("NO" if "NO" in out else "UNKNOWN"))
except Exception as e:
    print("UNKNOWN")
