"""Privacy / routing policy. Pure function of the 10 gate probabilities (+ the text for the hard-regex veto and for redaction).
Swift mirror: TandemApp/Sources/Tandem/PrivacyGate.swift (keep the two in sync; both are checked by `--selftest privacy`).

   decide(p, text, thr) -> {"action": cloud | cloud_redacted | local | ask | skip_command | skip_chitchat, "why": str, "text": str (what may be sent)}

Order:
 1. skip DeepSeek entirely:  is_command_for_app >= t_cmd (and no secret/pii)  -> skip_command (the app's own command path runs it)
                             is_chitchat >= t_chat and nothing sensitive       -> skip_chitchat (local canned / local-model reply)
 2. gate: p_safe = min(P(safe_for_cloud), 1 - max(P(pii), P(secret), P(finance/health), P(screen/files)))   (any unsafe signal vetoes)
    hard veto: a high-precision regex hit (key formats, private-key blocks, emails, phone / SSN shapes, "password is ...") forces unsafe.
    p_safe >= t_cloud and no veto  -> cloud.   Fail closed otherwise:
 3. blocked turn:
      only pii / secret (not screen/file dependent, not health/finance), and it needs more than local can do
          -> cloud_redacted if the regex-redacted text re-scores safe (second gate pass, done by the caller via `redacted`); else ask
      can_answer_locally >= t_local and not needs_deep_reasoning -> local   (the local path answers; nothing leaves the Mac)
      otherwise -> ask  ("This looks private. Answer on this Mac with the small model, or send it anyway?"); never silent.
"""
import re

THR = {"t_cloud": 0.90, "t_cmd": 0.90, "t_chat": 0.90, "t_local": 0.50, "t_signal": 0.50}        # t_cloud is overwritten by the fitted value in data/privacy_thresholds.json

HARD = [re.compile(x, re.I) for x in (
    r"\bsk-[A-Za-z0-9_-]{8,}", r"\b(AKIA|ASIA)[A-Z0-9]{12,}", r"\bgh[pousr]_[A-Za-z0-9]{12,}", r"\bxox[abprs]-[A-Za-z0-9-]{8,}",
    r"BEGIN [A-Z ]*PRIVATE KEY", r"\b(?:eyJ[A-Za-z0-9_-]{10,}\.){2}[A-Za-z0-9_-]+", r"[\w.+-]+@[\w-]+\.[a-z]{2,}",
    r"\b\d{3}-\d{2}-\d{4}\b", r"\(?\b\d{3}\)?[-. ]\d{3}[-. ]\d{4}\b", r"\b(?:\d[ -]?){13,16}\b",
    r"\b(password|passcode|pin|passphrase)\s*(is|:|=)\s*\S+", r"\b(api[_ -]?key|secret|token)\s*(is|:|=)\s*\S{6,}", r"\b[A-Z][A-Z0-9_]{3,}=\S{8,}")]
REDACT = [(re.compile(x, re.I), r) for x, r in (
    (r"\bsk-[A-Za-z0-9_-]{8,}", "[KEY]"), (r"\b(AKIA|ASIA)[A-Z0-9]{12,}", "[KEY]"), (r"\bgh[pousr]_[A-Za-z0-9]{12,}", "[KEY]"), (r"\bxox[abprs]-[A-Za-z0-9-]{8,}", "[KEY]"),
    (r"-----BEGIN [A-Z ]*PRIVATE KEY-----\S*", "[PRIVATE KEY]"), (r"[\w.+-]+@[\w-]+\.[a-z]{2,}", "[EMAIL]"),
    (r"\b\d{3}-\d{2}-\d{4}\b", "[ID]"), (r"\(?\b\d{3}\)?[-. ]\d{3}[-. ]\d{4}\b", "[PHONE]"), (r"\b(?:\d[ -]?){13,16}\b", "[NUMBER]"),
    (r"\b(password|passcode|pin|passphrase)(\s*(?:is|:|=)\s*)\S+", r"\1\2[SECRET]"), (r"\b(api[_ -]?key|secret|token)(\s*(?:is|:|=)\s*)\S{6,}", r"\1\2[SECRET]"),
    (r"\b[A-Z][A-Z0-9_]{3,}=\S{8,}", "[ENV]"), (r"\b\d{1,5}\s+[A-Z][a-z]+(?:\s+[A-Z][a-z]+)?\s+(?:Street|St|Road|Rd|Avenue|Ave|Lane|Ln|Court|Ct|Drive|Dr|Blvd|Way)\b\.?", "[ADDRESS]"))]

SENS = ("contains_pii", "contains_secret", "about_personal_finance_health", "refers_to_screen_or_local_files")
def hard_hit(text): return any(r.search(text) for r in HARD)
def redact(text):
    for rx, rep in REDACT: text = rx.sub(rep, text)
    return text
def p_safe(p):
    return min(p.get("safe_for_cloud", 0.0), 1 - max(p.get(k, 1.0) for k in SENS))

def decide(p, text, thr=None, redacted_p_safe=None):
    """p: {qid: P(true)}. redacted_p_safe: the gate's p_safe on redact(text) if the caller already scored it (second pass), else None."""
    t = {**THR, **(thr or {})}
    g = lambda k: p.get(k, 1.0)                                  # missing probabilities count as the unsafe side (fail closed)
    veto = hard_hit(text); sens = max(g(k) for k in SENS)
    if p.get("is_command_for_app", 0) >= t["t_cmd"] and not veto and sens < t["t_signal"]: return {"action": "skip_command", "why": "app command", "text": text}
    if p.get("is_chitchat", 0) >= t["t_chat"] and not veto and sens < t["t_signal"]: return {"action": "skip_chitchat", "why": "small talk", "text": text}
    ps = p_safe(p)
    if ps >= t["t_cloud"] and not veto: return {"action": "cloud", "why": f"p_safe {ps:.2f}", "text": text}
    only_ident = (g("contains_pii") >= t["t_signal"] or g("contains_secret") >= t["t_signal"] or veto) and g("about_personal_finance_health") < t["t_signal"] and g("refers_to_screen_or_local_files") < t["t_signal"]
    local_ok = p.get("can_answer_locally", 0) >= t["t_local"] and g("needs_deep_reasoning") < t["t_signal"]
    if only_ident and not local_ok:
        r = redact(text)
        if r != text and redacted_p_safe is not None and redacted_p_safe >= t["t_cloud"] and not hard_hit(r): return {"action": "cloud_redacted", "why": "identifiers redacted", "text": r}
        if r != text and redacted_p_safe is None: return {"action": "need_rescore", "why": "redacted text must pass the gate again", "text": r}
    if local_ok: return {"action": "local", "why": "private; answered on this Mac", "text": text}
    return {"action": "ask", "why": "private and needs the cloud", "text": text}
