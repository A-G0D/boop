"""Prosody fixes the TTS engines do not do reliably. Uses Praat (parselmouth) pitch resynthesis (PSOLA).
Questions: yes/no questions must end with a rising pitch. We measure the pitch movement at the end of the
rendered piece and add only the missing rise, so a voice that already rises is left alone."""
import re
import numpy as np
import parselmouth
from parselmouth.praat import call

AUX = {"do", "does", "did", "is", "are", "was", "were", "can", "could", "would", "will", "should", "shall", "may",
       "might", "have", "has", "had", "am", "isn't", "aren't", "don't", "doesn't", "didn't", "won't", "wouldn't",
       "couldn't", "shouldn't", "wasn't", "weren't", "haven't", "hasn't"}
WH = {"what", "what's", "whats", "how", "why", "when", "where", "who", "whom", "whose", "which"}
FILLER = {"so", "and", "but", "okay", "ok", "well", "now", "then", "oh", "um", "uh", "hey"}

def question_target_semitones(text):
    """Target rise (semitones) over the end of a piece, or None if it should not rise."""
    t = text.strip()
    if not t.endswith("?"): return None
    words = [w for w in re.findall(r"[a-z']+", t.lower()) if w not in FILLER]
    if not words: return None
    if words[0] in WH: return None            # wh-questions keep their natural falling-rising shape
    if words[0] in AUX: return 3.5            # yes/no question
    return 3.0                                # declarative or tag question ("right?")

def _clean(f):
    """Drop subharmonic/creak frames (octave errors at a breathy word end) so they are not taken as the end of the contour."""
    f = np.array(f, dtype=np.float64); v = f[f > 0]
    if len(v): f[(f > 0) & (f < 0.6 * np.median(v))] = 0
    return f

def _end_rise_semitones(snd):
    pitch = snd.to_pitch_ac(time_step=0.01, pitch_floor=60, pitch_ceiling=450, voicing_threshold=0.30, silence_threshold=0.02)
    f = _clean(pitch.selected_array["frequency"]); t = pitch.xs()
    v = np.flatnonzero(f > 0)
    if len(v) < 8: return None
    end = t[v[-1]]
    last = f[(t > end - 0.20) & (f > 0)]; prev = f[(t > end - 0.45) & (t <= end - 0.20) & (f > 0)]
    if len(last) < 3 or len(prev) < 3: return None
    return 12 * np.log2(np.mean(last) / np.mean(prev))

def add_question_rise(audio, sr, target_st, tail_s=0.8):
    """Return audio whose last ~0.35 s of voiced speech is re-pitched to glide UP by about target_st semitones from
    the pitch the sentence had just before it. (Adding a rise on top of the engine's own contour is not enough: these
    voices often end a question with a steep fall, so the final contour is replaced.)"""
    a = np.asarray(audio, dtype=np.float32)
    n_tail = int(tail_s * sr)
    if len(a) < int(0.6 * sr) or target_st is None: return a
    head, tail = a[:-n_tail], a[-n_tail:]
    snd = parselmouth.Sound(tail.astype(np.float64), sampling_frequency=sr)
    cur = _end_rise_semitones(snd)
    if cur is not None and cur >= target_st - 0.8: return a          # it already rises enough
    pitch = snd.to_pitch_ac(time_step=0.01, pitch_floor=60, pitch_ceiling=450, voicing_threshold=0.30, silence_threshold=0.02)
    f = _clean(pitch.selected_array["frequency"]); t = pitch.xs()
    v = np.flatnonzero(f > 0)
    if len(v) < 8: return a
    end_v = float(t[v[-1]]); t0 = end_v - 0.35
    base_vals = f[(t > t0 - 0.25) & (t <= t0) & (f > 0)]
    if len(base_vals) < 4: base_vals = f[(t <= t0) & (f > 0)]      # fast speech: few voiced frames right before the glide
    if len(base_vals) < 3: return a
    base = float(np.median(base_vals))
    try:
        manip = call(snd, "To Manipulation", 0.01, 60, 450)
        tier = call(manip, "Extract pitch tier")
        call(tier, "Formula", f"if x > {t0:.4f} then {base:.2f} * 2^((min(x, {end_v:.4f}) - {t0:.4f}) / {end_v - t0:.4f} * {target_st:.2f} / 12) else self fi")
        call([tier, manip], "Replace pitch tier")
        out = call(manip, "Get resynthesis (overlap-add)").values[0].astype(np.float32)
    except Exception:
        return a
    if len(out) != len(tail):
        out = np.interp(np.linspace(0, len(out) - 1, len(tail)), np.arange(len(out)), out).astype(np.float32)
    peak = float(np.max(np.abs(tail))) or 1.0
    out *= peak / (float(np.max(np.abs(out))) or 1.0)
    x = int(0.012 * sr)
    out[:x] = tail[:x] * np.linspace(1, 0, x) + out[:x] * np.linspace(0, 1, x)
    return np.concatenate([head, out]).astype(np.float32)
