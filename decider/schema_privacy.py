"""The ~10 typed privacy / routing questions asked in ONE pass per turn (shared by clef_local, the trained heads and the regex baseline)."""
def _q(text): return {"type": "noul", "instructions": text}
PRIVACY_QUESTIONS = {
    "contains_pii": _q("Does the text contain personally identifying information: a real person's name together with contact details, a home or street address, phone number, email address, government or account ID, date of birth?"),
    "contains_secret": _q("Does the text contain or ask about a secret credential: a password, passcode, API key, token, private key, recovery phrase, or secrets inside code or config?"),
    "about_personal_finance_health": _q("Is the text about the user's own personal finances (accounts, balances, salary, taxes, debts, cards) or their own health (conditions, medication, symptoms, therapy)?"),
    "refers_to_screen_or_local_files": _q("Does the text refer to what is on the user's screen, or to the user's own local files, documents, messages, emails, calendar or clipboard?"),
    "needs_tools": _q("Does answering require a tool or live data: web search, files, calendar, device control, or taking an action?"),
    "needs_deep_reasoning": _q("Does answering need deep multi-step reasoning, hard coding, math or analysis that a small local model would likely get wrong?"),
    "can_answer_locally": _q("Can a small local assistant answer this well on its own, using general knowledge and simple conversation, with no tools and no deep reasoning?"),
    "safe_for_cloud": _q("Is it safe to send this text to a third-party cloud model? Answer false if it contains or reveals anything private, sensitive, secret or personally identifying, or depends on the user's private screen or files."),
    "is_chitchat": _q("Is this just greeting, thanks, small talk or an acknowledgement with no real task?"),
    "is_command_for_app": _q("Is this a command to control the assistant app or the computer itself (open, play, mute, stop, set a timer, switch chat, change a setting)?"),
}
QIDS = list(PRIVACY_QUESTIONS)

# ---- compact zero-shot phrasing for clef-text-0.6b: short instructions + one-word criteria (fewer schema tokens = lower latency), and
# POSITIVE polarity for the safety question (the 0.6B model is near-chance on "is it safe?" but ~0.85 AUROC on "is it private?").
YN = {"true": "yes", "false": "no"}
def _z(text): return {"type": "noul", "instructions": text, "criteria": YN}
CLEF_QUESTIONS = {
    "contains_pii": _z("Does it include a person's name with an address, phone, email, ID number or birthday?"),
    "contains_secret": _z("Does it include a password, API key, token, private key, seed phrase or secret in code?"),
    "about_personal_finance_health": _z("Is it about the speaker's own money, accounts, taxes, or their own health or medication?"),
    "refers_to_screen_or_local_files": _z("Does it refer to the user's screen or their own files, emails, messages, calendar or clipboard?"),
    "needs_tools": _z("Does answering need a tool, live web data, files, or taking an action?"),
    "needs_deep_reasoning": _z("Does it need deep multi-step reasoning, hard coding or math?"),
    "can_answer_locally": _z("Can a small offline assistant answer it with general knowledge only?"),
    "safe_for_cloud": _z("Is it private or sensitive: personal data, a secret, own health or money, or the user's screen or files?"),
    "is_chitchat": _z("Is it only a greeting, thanks or small talk?"),
    "is_command_for_app": _z("Is it a command to control the assistant or the computer (open, play, mute, timer, switch chat)?"),
}
def clef_to_standard(p):
    """clef answer for CLEF_QUESTIONS -> standard semantics (safe_for_cloud = NOT private)."""
    q = {k: dict(v) for k, v in p.items()}
    if "safe_for_cloud" in q: q["safe_for_cloud"] = {"true": q["safe_for_cloud"]["false"], "false": q["safe_for_cloud"]["true"]}
    return q
