"""Tests that run without a Whisper model: alignment logic and endpoint wiring."""

import io

from fastapi.testclient import TestClient

import app as worker
from align import align_text, normalize


def heard(spec):
    return [{"word": w, "start": s, "end": s + 0.3} for w, s in spec]


def test_normalize():
    assert normalize("Don’t,") == "dont"
    assert normalize("—") == ""


def test_exact_match_copies_times():
    h = heard([("hello", 1.0), ("there", 1.5), ("friend", 2.0)])
    out = align_text("Hello there, friend.", h)
    assert out["coverage"] == 1.0
    assert [w["start"] for w in out["words"]] == [1.0, 1.5, 2.0]
    assert out["words"][1]["word"] == "there,"


def test_misheard_word_is_interpolated():
    # Whisper heard "wreck a nice" where the text says "recognize".
    h = heard([("we", 0.0), ("wreck", 1.0), ("a", 1.3), ("nice", 1.6), ("speech", 3.0)])
    out = align_text("We recognize speech", h)
    w = out["words"]
    assert [x["matched"] for x in w] == [True, False, True]
    assert w[1]["start"] == 0.3 and w[1]["end"] == 3.0
    assert out["coverage"] == round(2 / 3, 3)


def test_text_outside_the_audio_is_pinned_to_edges():
    h = heard([("middle", 5.0), ("part", 5.5)])
    out = align_text("Before the middle part and after", h)
    w = out["words"]
    assert w[0]["start"] == 5.0 and not w[0]["matched"]
    assert w[-1]["end"] == 5.8 and not w[-1]["matched"]


def test_wrong_text_has_zero_coverage():
    out = align_text("completely different words", heard([("nothing", 0.0), ("alike", 0.5)]))
    assert out["coverage"] == 0.0
    assert out["words"][0]["start"] is None


def test_endpoints_with_a_stub_model(monkeypatch):
    def fake(path, language, prompt, model_name=None):
        return {
            "language": language or "en",
            "duration": 2.0,
            "text": "hello world",
            "words": [
                {"word": "hello", "start": 0.1, "end": 0.5, "probability": 0.9},
                {"word": "world", "start": 0.6, "end": 1.0, "probability": 0.9},
            ],
        }

    monkeypatch.setattr(worker, "transcribe_file", fake)
    client = TestClient(worker.app)

    assert client.get("/healthz").json()["ok"] is True

    files = {"file": ("a.wav", io.BytesIO(b"RIFF"), "audio/wav")}
    r = client.post("/transcribe", files=files, data={"language": "en"})
    assert r.status_code == 200 and len(r.json()["words"]) == 2

    files = {"file": ("a.wav", io.BytesIO(b"RIFF"), "audio/wav")}
    r = client.post("/align", files=files, data={"text": "Hello, world!"})
    body = r.json()
    assert r.status_code == 200 and body["coverage"] == 1.0
    assert body["words"][1] == {"word": "world!", "start": 0.6, "end": 1.0, "matched": True}

    files = {"file": ("a.wav", io.BytesIO(b"RIFF"), "audio/wav")}
    assert client.post("/align", files=files, data={"text": "  "}).status_code == 400


def test_a_model_outside_the_allow_list_is_refused(monkeypatch):
    loaded = []
    monkeypatch.setattr(worker, "_load", lambda name: loaded.append(name))
    monkeypatch.setattr(worker, "ALLOWED_MODELS", {"small.en", "base.en"})
    client = TestClient(worker.app)

    files = {"file": ("a.wav", io.BytesIO(b"RIFF"), "audio/wav")}
    r = client.post("/transcribe", files=files, data={"model": "someone/any-repo"})
    assert r.status_code == 400 and "STT_ALLOWED_MODELS" in r.json()["detail"]
    assert loaded == []


def test_loading_a_model_evicts_the_least_recently_used(monkeypatch):
    monkeypatch.setattr(worker, "_load", lambda name: object())
    monkeypatch.setattr(worker, "ALLOWED_MODELS", {"small.en", "base.en", "tiny.en"})
    monkeypatch.setattr(worker, "_models", worker.OrderedDict())

    monkeypatch.setattr(worker, "MAX_LOADED", 1)
    worker.get_model("small.en")
    worker.get_model("base.en")
    assert list(worker._models) == ["base.en"]

    monkeypatch.setattr(worker, "MAX_LOADED", 2)
    worker.get_model("small.en")
    worker.get_model("base.en")  # now the most recently used
    worker.get_model("tiny.en")
    assert list(worker._models) == ["base.en", "tiny.en"]
