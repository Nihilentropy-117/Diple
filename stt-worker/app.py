"""Diple STT worker: Whisper transcription with word timestamps, plus text-to-audio alignment.

Stateless. Point any number of snip services at it; run it wherever the best hardware is.
"""

from __future__ import annotations

import gc
import logging
import os
import shutil
import tempfile
import threading
from collections import OrderedDict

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
# Models a request may name besides STT_MODEL. Anything else is refused: a name is also a
# Hugging Face repo id or a path, and this service has no authentication.
ALLOWED_MODELS = {MODEL_NAME} | {m.strip() for m in os.getenv("STT_ALLOWED_MODELS", "").split(",") if m.strip()}
# How many models stay loaded. 1 suits a 2 GB card; the least recently used one is dropped first.
MAX_LOADED = max(1, int(os.getenv("STT_MAX_LOADED", "1")))

app = FastAPI(title="Diple STT worker", version="0.1.0")

_models: OrderedDict = OrderedDict()  # name -> loaded model, least recently used first
# One job at a time, loading included, keeps a 2 GB card from running out of memory.
_run_lock = threading.Lock()


def resolve_model(name: str | None) -> str:
    """The model a request gets, or 400 when it names one this worker was not told to serve."""
    name = (name or "").strip() or MODEL_NAME
    if name not in ALLOWED_MODELS:
        raise HTTPException(
            status_code=400,
            detail=f"model {name!r} is not allowed here; add it to STT_ALLOWED_MODELS on the STT worker "
            f"(allowed: {', '.join(sorted(ALLOWED_MODELS))})",
        )
    return name


def _load(name: str):
    from faster_whisper import WhisperModel

    log.info("loading model %s (device=%s, compute=%s)", name, DEVICE, COMPUTE_TYPE)
    return WhisperModel(name, device=DEVICE, compute_type=COMPUTE_TYPE, cpu_threads=CPU_THREADS)


def get_model(name: str | None = None):
    """Call with _run_lock held: a load must never overlap a running job or another load."""
    name = resolve_model(name)
    if name in _models:
        _models.move_to_end(name)
        return _models[name]
    while len(_models) >= MAX_LOADED:
        old, model = _models.popitem(last=False)
        log.info("unloading model %s to make room for %s", old, name)
        del model
        gc.collect()  # frees the memory now, before the next model asks for it
    _models[name] = _load(name)
    return _models[name]


def transcribe_file(path: str, language: str | None, prompt: str | None, model_name: str | None = None) -> dict:
    with _run_lock:
        model = get_model(model_name)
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
    return {"ok": True, "model": MODEL_NAME, "allowed": sorted(ALLOWED_MODELS), "loaded": list(_models)}


@app.post("/transcribe")
def transcribe(
    file: UploadFile = File(...),
    language: str | None = Form(None),
    prompt: str | None = Form(None),
    model: str | None = Form(None),
):
    """Audio in, words with start/end times (seconds from the start of the upload) out.

    `model` picks a model other than STT_MODEL for this request. It must be listed in
    STT_ALLOWED_MODELS, and it replaces the least recently used loaded model.
    """
    model = resolve_model(model)
    path = _save(file)
    try:
        return transcribe_file(path, language, prompt, model)
    except HTTPException:
        raise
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
