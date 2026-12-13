"""Diple STT worker: Whisper transcription with word timestamps, plus text-to-audio alignment.

Stateless. Point any number of snip services at it; run it wherever the best hardware is.
"""

from __future__ import annotations

import logging
import os
import shutil
import tempfile
import threading

from fastapi import FastAPI, File, Form, HTTPException, UploadFile

from align import align_text

log = logging.getLogger("diple.stt")
logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO"))

MODEL_NAME = os.getenv("STT_MODEL", "small.en")
DEVICE = os.getenv("STT_DEVICE", "auto")  # auto | cpu | cuda
COMPUTE_TYPE = os.getenv("STT_COMPUTE_TYPE", "default")  # int8 suits small GPUs and CPUs
BEAM_SIZE = int(os.getenv("STT_BEAM_SIZE", "5"))
VAD = os.getenv("STT_VAD", "1") not in ("0", "false", "no")
CPU_THREADS = int(os.getenv("STT_CPU_THREADS", "0"))  # 0 lets the library decide

app = FastAPI(title="Diple STT worker", version="0.1.0")

_models: dict = {}  # name -> loaded model; a request may name one other than the default
_load_lock = threading.Lock()
_run_lock = threading.Lock()  # one job at a time keeps a 2 GB card from running out of memory


def get_model(name: str | None = None):
    name = name or MODEL_NAME
    if name not in _models:
        with _load_lock:
            if name not in _models:
                from faster_whisper import WhisperModel

                log.info("loading model %s (device=%s, compute=%s)", name, DEVICE, COMPUTE_TYPE)
                _models[name] = WhisperModel(name, device=DEVICE, compute_type=COMPUTE_TYPE, cpu_threads=CPU_THREADS)
    return _models[name]


def transcribe_file(path: str, language: str | None, prompt: str | None, model_name: str | None = None) -> dict:
    model = get_model(model_name)
    with _run_lock:
        segments, info = model.transcribe(
            path,
            language=language or None,
            initial_prompt=prompt or None,
            beam_size=BEAM_SIZE,
            word_timestamps=True,
            vad_filter=VAD,
            condition_on_previous_text=False,
        )
        words = []
        for seg in segments:  # generator: the work happens here
            for w in seg.words or []:
                text = w.word.strip()
                if text:
                    words.append(
                        {
                            "word": text,
                            "start": round(float(w.start), 3),
                            "end": round(float(w.end), 3),
                            "probability": round(float(w.probability), 3),
                        }
                    )
    return {
        "language": info.language,
        "duration": round(float(info.duration), 3),
        "text": " ".join(w["word"] for w in words),
        "words": words,
    }


def _save(upload: UploadFile) -> str:
    suffix = os.path.splitext(upload.filename or "")[1] or ".wav"
    with tempfile.NamedTemporaryFile(delete=False, suffix=suffix) as tmp:
        shutil.copyfileobj(upload.file, tmp)
        return tmp.name


@app.get("/healthz")
def healthz():
    return {"ok": True, "model": MODEL_NAME, "loaded": sorted(_models)}


@app.post("/transcribe")
def transcribe(
    file: UploadFile = File(...),
    language: str | None = Form(None),
    prompt: str | None = Form(None),
    model: str | None = Form(None),
):
    """Audio in, words with start/end times (seconds from the start of the upload) out.

    `model` picks a Whisper model other than STT_MODEL for this request; it stays loaded afterwards.
    """
    path = _save(file)
    try:
        return transcribe_file(path, language, prompt, model)
    except Exception as e:  # surface decode/model errors to the caller instead of a bare 500
        log.exception("transcribe failed")
        raise HTTPException(status_code=422, detail=f"transcription failed: {e}") from e
    finally:
        os.unlink(path)


@app.post("/align")
def align(
    file: UploadFile = File(...),
    text: str = Form(...),
    language: str | None = Form(None),
):
    """Audio plus its known text in, that text's words with times out.

    `coverage` is the share of words Whisper confirmed; treat low values as "wrong text for this audio".
    """
    if not text.strip():
        raise HTTPException(status_code=400, detail="text is empty")
    path = _save(file)
    try:
        heard = transcribe_file(path, language, None)
    except Exception as e:
        log.exception("align failed")
        raise HTTPException(status_code=422, detail=f"transcription failed: {e}") from e
    finally:
        os.unlink(path)
    out = align_text(text, heard["words"])
    out["language"] = heard["language"]
    out["duration"] = heard["duration"]
    return out
