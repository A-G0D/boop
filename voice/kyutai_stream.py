"""True text-streaming TTS on Kyutai's Delayed Streams Modeling model (kyutai/tts-1.6b-en_fr) via moshi_mlx.

Unlike a sentence-batch engine, the model asks for its next word itself (a 'new word' token every few 80 ms steps).
We keep a queue of words: LLM deltas are appended as they arrive; when the queue is empty the model simply idles
on padding (silence) until more words come, and the stream ends only when end() is called.
Runs in .venv-kyutai (moshi_mlx needs mlx < 0.27).  Frame = 80 ms of 24 kHz audio.

Timing facts (config tts_config.audio_delay = 1.28 s): audio for the text step s comes out as decoded frame s
(the decoder emits nothing for the first 16 + 2 steps). So the first sound always needs ~19 model steps after the first
word. Those first 16 steps (delay_steps + the semantic codebook's delay 0; NOT 18) only ever produce audio that is forced to zero, so the depth transformer (32 codebook
sub-steps, ~55% of a step) is skipped for them: the first word costs ~16 cheap steps + 3 full ones instead of 19 full.

  s = KyutaiStream(voice="unmute-prod-website/developer-1.mp3", quantize=8)
  s.begin(); s.feed("Hello there, "); pcm = s.step() ...; s.end()
  s.words  -> [(word, decoded_frame_index_where_it_starts)]
"""
import json, os, re, time
import numpy as np
import mlx.core as mx
import mlx.nn as nn
import sentencepiece
from moshi_mlx import models
from moshi_mlx.models.tts import TTSModel, StateMachine, script_to_entries, DEFAULT_DSM_TTS_REPO, DEFAULT_DSM_TTS_VOICE_REPO
from moshi_mlx.models import LmGen
from moshi_mlx.utils.loaders import hf_get
from moshi_mlx.utils.sampling import Sampler
from moshi_mlx.modules.conditioner import ConditionTensor

# short names used by Tandem (TANDEM_VOICE=kyutai:<name>); anything else is taken as a path in kyutai/tts-voices
VOICES = {
    "developer-1": "unmute-prod-website/developer-1.mp3",
    "default": "unmute-prod-website/default_voice.wav",
    "narrator": "unmute-prod-website/ex04_narration_longform_00001.wav",
    "p329": "unmute-prod-website/p329_022.wav",
    "alba": "alba-mackenna/casual.wav", "alba-casual": "alba-mackenna/casual.wav",
    "alba-announcer": "alba-mackenna/announcer.wav",
}
def resolve_voice(v):
    v = (v or "").strip()
    if v.startswith("kyutai:"): v = v[7:]
    return VOICES.get(v or "developer-1", v)


class StreamMachine(StateMachine):
    """The stock machine ends the stream as soon as its word queue is empty. Here an empty queue means 'wait for text'."""
    closed = False
    def process(self, step, state, token):
        if not state.entries and not self.closed and not state.queued:
            token = self.token_ids.pad
            state.remaining_padding = max(state.remaining_padding, 2)
        return super().process(step, state, token)


class _PadBias:
    """Wraps the text sampler: adds `bonus` to the pad logit (negative = fewer pauses between words = brisker pace)."""
    def __init__(self, inner, pad_id, bonus): self.inner = inner; self.pad = pad_id; self.bonus = bonus
    def __call__(self, logits):
        if self.bonus:
            logits = logits + mx.zeros(logits.shape[-1]).at[self.pad].add(self.bonus)
        return self.inner(logits)


class FastLmGen(LmGen):
    """LmGen without its per-codebook `.any()` sanity checks: each of those forces a GPU sync, 33+ per 80 ms step.
    Same tokens, same order of operations otherwise."""
    def _step(self, other_audio_tokens, ct=None, cross_attention_src=None):
        k = self.step_idx
        if k == 0:
            text_tokens = mx.full(shape=(self.batch_size, 1), vals=self.model.cfg.text_out_vocab_size, dtype=mx.int32)
        else:
            text_tokens = self.gen_sequence[:, 0, k - 1:k]
        if other_audio_tokens.shape[-1]:
            self.gen_sequence[:, 1 + self.main_codebooks:, k] = other_audio_tokens
        pad = self._pad if hasattr(self, "_pad") else None
        if pad is None: pad = self._pad = mx.array([[self.audio_padding_token]])
        audio_tokens = [self.gen_sequence[:, cb + 1, k - 1 - d][None] if k - 1 - d >= 0 else pad
                        for cb, d in enumerate(self.audio_delays)]
        text_tokens, audio_tokens, transformer_out = self.model._sample(
            text_tokens, audio_tokens, self.text_sampler, self.audio_sampler, ct=ct, cross_attention_src=cross_attention_src,
            cfg_coef=self.cfg_coef, on_text_hook=self.on_text_hook, on_audio_hook=self.on_audio_hook)
        self.gen_sequence[:, 0, k] = text_tokens.squeeze(-1)
        for cb, d in enumerate(self.audio_delays[: self.main_codebooks]):
            if k - d >= 0: self.gen_sequence[:, cb + 1, k - d] = audio_tokens[:, cb, 0]
        self.step_idx += 1
        return text_tokens, transformer_out

    def last_audio_tokens(self):
        g = self.step_idx - 1 - self.max_delay
        if g < 0: return None
        return self.gen_sequence[:, 1: 1 + self.main_codebooks, g]


class KyutaiStream:
    def __init__(self, voice="developer-1", quantize=8, temp=0.6, cfg=2.0, repo=DEFAULT_DSM_TTS_REPO,
                 padding_between=1, max_padding=8, initial_padding=2, final_padding=4, n_q=32, pad_bonus=0.0):
        raw = json.load(open(hf_get("config.json", repo)))
        lm_config = models.LmConfig.from_config_dict(raw)
        lm = models.Lm(lm_config); lm.set_dtype(mx.bfloat16)
        lm.load_pytorch_weights(str(hf_get(raw.get("moshi_name", "model.safetensors"), repo)), lm_config, strict=True)
        if quantize:
            nn.quantize(lm.depformer, bits=quantize)
            for layer in lm.transformer.layers:
                nn.quantize(layer.self_attn, bits=quantize); nn.quantize(layer.gating, bits=quantize)
        tok = sentencepiece.SentencePieceProcessor(str(hf_get(raw["tokenizer_name"], repo)))
        mimi = models.mimi.Mimi(models.mimi_202407(lm_config.generated_codebooks))
        mimi.load_pytorch_weights(str(hf_get(raw["mimi_name"], repo)), strict=True)
        self.tts = TTSModel(lm, mimi, tok, voice_repo=DEFAULT_DSM_TTS_VOICE_REPO, n_q=n_q, temp=temp, cfg_coef=cfg,
                            final_padding=final_padding, initial_padding=initial_padding, max_padding=max_padding, raw_config=raw)
        self.cfg_cond = self.tts.cfg_coef if self.tts.valid_cfg_conditionings else None
        if self.cfg_cond is not None: self.tts.cfg_coef = 1.0
        self.machine = StreamMachine(token_ids=self.tts.machine.token_ids, second_stream_ahead=self.tts.machine.second_stream_ahead,
                                     max_padding=max_padding, initial_padding=initial_padding)
        self.tts.machine = self.machine
        self.padding_between = padding_between
        self.pad_bonus = pad_bonus
        self.sample_rate = int(mimi.sample_rate); self.frame_rate = mimi.frame_rate
        self.frame = int(self.sample_rate / self.frame_rate)
        # a word is audible this much before the decoded frame of the step that consumed it (Whisper word times vs
        # transcript steps, median over 125 words: 120 ms)
        self.word_shift = int(float(os.environ.get("TANDEM_KY_WORD_SHIFT_MS", "120")) / 1000 * self.sample_rate)
        # skip the depth transformer while every audio codebook is still forced to zero (see module doc)
        # lm.delays is the AUDIO codebook delays only ([0, 2, 2, ...]: the semantic codebook has delay 0), so the window
        # ends at delay_steps + 0 = 16. (It used to be lm.delays[1:] -> 18, which faked the semantic token of the first two
        # decoded frames as code 0: a 160 ms nasal hum, heard as 'mm'/'mn' glued to the first word of every utterance.)
        self.skip_until = self.tts.delay_steps + min(lm.delays)
        self._dep_sample = lm.depformer.sample
        self._skip_now = False
        n_dep = len(lm.depformer.slices)
        def dep_sample(*a, **k):
            if self._skip_now: return mx.zeros((1, n_dep, 1), dtype=mx.int32)
            return self._dep_sample(*a, **k)
        lm.depformer.sample = dep_sample
        self.state = None
        self.set_voice(voice)

    def set_voice(self, voice):
        self.voice = resolve_voice(voice)
        self.attrs = self.tts.make_condition_attributes([self.tts.get_voice_path(self.voice)], self.cfg_cond)
        t = self.tts; ct = None; src = None
        for k, v in self.attrs.text.items():
            x = t.lm.condition_provider.condition_tensor(k, v).tensor.squeeze(0)
            ct = x if ct is None else ct + x
        for k, v in self.attrs.tensor.items():
            src = t.lm.condition_provider.conditioners[k].condition(v)
        self.ct = ConditionTensor(mx.stack([ct], axis=0)); self.src = mx.concatenate([src], axis=0)
        mx.eval(self.ct.tensor, self.src)

    # ---- one utterance (a whole assistant turn) ----
    def begin(self):
        t = self.tts
        for c in t.lm.transformer_cache: c.reset()
        for c in t.lm.depformer_cache: c.reset()
        t.mimi.reset_all()
        self.machine.closed = False
        self.state = self.machine.new_state([])
        self.offset = 0; self.pending = ""; self.script = ""; self.words_in = 0; self.decoded = 0
        self.zero = self.machine.token_ids.zero
        self._audio_pad = t.lm.cfg.audio_padding_token
        self.words = []                 # (word, decoded frame index where its audio starts)
        self.last_word_step = None

        def on_audio(a):
            for q in range(a.shape[1]):
                if self.offset < t.lm.delays[q] + t.delay_steps: a[:, q] = self.zero
        def on_text(tt):
            tok = tt.tolist()[0][0]
            n0 = len(self.state.transcript)
            out, _ = self.machine.process(self.offset, self.state, tok)
            for w, st in self.state.transcript[n0:]:
                self.words.append((w, st)); self.last_word_step = st
            tt[:] = mx.array([[out]], dtype=mx.int64)
        sampler = _PadBias(Sampler(temp=t.temp), self.machine.token_ids.pad, self.pad_bonus)
        self.gen = (LmGen if os.environ.get("TANDEM_KY_SLOWGEN") else FastLmGen)(t.lm, max_steps=t.max_gen_length, text_sampler=sampler, audio_sampler=Sampler(temp=t.temp),
                         batch_size=1, cfg_coef=t.cfg_coef, on_text_hook=on_text, on_audio_hook=on_audio)
        self.done = False

    def feed(self, delta):
        """Append LLM text. Only complete words (followed by whitespace) are queued; the tail waits for the next delta."""
        self.pending += delta
        m = list(re.finditer(r"\S+\s", self.pending))
        if not m: return 0
        cut = m[-1].end(); done, self.pending = self.pending[:cut], self.pending[cut:]
        return self._queue(done)

    def end(self):
        n = self._queue(self.pending); self.pending = ""
        self.machine.closed = True
        return n

    def _queue(self, text):
        if not text.strip(): return 0
        self.script += text
        entries = script_to_entries(self.tts.tokenizer, self.machine.token_ids, self.frame_rate, [self.script.strip()],
                                    multi_speaker=self.tts.multi_speaker, padding_between=self.padding_between)
        new = entries[self.words_in:]
        self.words_in = len(entries)
        self.state.entries.extend(new)
        return len(new)

    @property
    def waiting(self):
        """No words left to say and the last word's audio is out: the model is only padding (silence) now."""
        s = self.state
        if s is None or s.entries or s.queued or self.machine.closed: return False
        last = self.last_word_step if self.last_word_step is not None else -1
        return self.offset > last + self.tts.delay_steps + 4

    @property
    def cheap(self):
        """The next step skips the depth transformer (audio still forced to zero)."""
        return self.offset < self.skip_until

    def step(self):
        """Advance one 80 ms step. Returns float32 PCM (1920 samples) or None while the codec delay warms up; sets self.done at the end."""
        t = self.tts
        s = self.state
        if s.end_step is not None and self.offset >= s.end_step + t.delay_steps + t.final_padding:
            self.done = True; return None
        missing = t.lm.n_q - t.lm.dep_q
        self._skip_now = self.offset < self.skip_until
        self.gen.step(mx.ones((1, missing), dtype=mx.int64) * self.zero, ct=self.ct, cross_attention_src=self.src)
        self._skip_now = False
        frame = self.gen.last_audio_tokens()
        self.offset += 1
        if frame is not None and bool(((frame != self.zero) & (frame != self._audio_pad)).all()):
            pcm = t.mimi.decode_step(mx.array(frame)[:, :, None])
            self.decoded += 1
            return np.asarray(mx.clip(pcm, -1, 1)[0, 0], dtype=np.float32)
        return None

    def render(self, text, abort=None):
        """Whole utterance at once (phrase cache, prefire). Returns (pcm, [(word, sample_offset)]) trimmed of leading and
        trailing silence, with 4 ms fades, or (None, []) if abort() said stop."""
        self.begin(); self.feed(text.strip() + " "); self.end()
        frames = []
        while not self.done:
            if abort is not None and abort(): return None, []
            p = self.step()
            if p is not None: frames.append(p)
        if not frames: return None, []
        a = np.concatenate(frames)
        env = np.abs(a).reshape(-1, 240).max(axis=1)          # 10 ms
        hot = np.flatnonzero(env > 0.01)
        if not len(hot): return None, []
        start = max(0, hot[0] * 240 - 240); stop = min(len(a), (hot[-1] + 1) * 240 + 480)
        a = a[start:stop].copy()
        n = min(len(a), 96); a[:n] *= np.linspace(0, 1, n, dtype=np.float32); a[-n:] *= np.linspace(1, 0, n, dtype=np.float32)
        words = [(w, max(0, i * self.frame - start - self.word_shift)) for w, i in self.words]
        return a, words
