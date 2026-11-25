# Footprint proof (CPU-only)
python3.12 venv: `uv pip install onnxruntime kokoro-onnx sherpa-onnx psutil soundfile numpy`
Models (fetch into ./models): silero_vad.onnx, sherpa-onnx-moonshine-tiny-en-int8, sherpa-onnx-whisper-tiny.en, vits-piper-en_US-amy-low (sherpa-onnx releases), kokoro-v1.0.int8.onnx + voices-v1.0.bin (kokoro-onnx releases).
kokoro-onnx macOS wheel needs `ESPEAK_DATA_PATH=models/vits-piper-en_US-amy-low/espeak-ng-data`.
Run: `python bench.py <vad|moonshine|whisper|kokoro|piper> <threads>`; `CAP_MB=1536 python combo.py 4 0 kokoro`.
macOS ignores RLIMIT_AS, so the cap is an RSS watchdog (hard-kill). Numbers are M5 Pro, NOT i5; scale ~3-4x (unverified).
