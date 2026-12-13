"""Fit a known text onto word timestamps heard by Whisper.

Whisper hears roughly the right words at the right times; a supplied transcript (an EPUB passage, a
publisher's VTT) has exactly the right words and no times. Matching the two word sequences carries the
times across. Words Whisper missed are spread evenly between their matched neighbours.

Built for windows of a few minutes. Whole-book alignment needs chunking on top of this.
"""

from __future__ import annotations

import difflib
import re

_STRIP = re.compile(r"[^\w]+", re.UNICODE)


def normalize(token: str) -> str:
    return _STRIP.sub("", token.lower().replace("'", "").replace("’", ""))


def align_text(text: str, heard: list[dict]) -> dict:
    """Return {"words": [{word, start, end, matched}], "coverage": 0..1}.

    `heard` is a list of {"word", "start", "end"} in time order.
    """
    tokens = text.split()
    if not tokens:
        return {"words": [], "coverage": 0.0}

    ref = [normalize(t) for t in tokens]
    hyp = [normalize(h["word"]) for h in heard]

    times: list[tuple[float, float] | None] = [None] * len(tokens)
    matcher = difflib.SequenceMatcher(None, ref, hyp, autojunk=False)
    for block in matcher.get_matching_blocks():
        for k in range(block.size):
            if ref[block.a + k]:  # punctuation-only tokens never anchor
                h = heard[block.b + k]
                times[block.a + k] = (float(h["start"]), float(h["end"]))

    matched = [t is not None for t in times]
    anchors = [i for i, m in enumerate(matched) if m]
    if not anchors:
        return {
            "words": [{"word": t, "start": None, "end": None, "matched": False} for t in tokens],
            "coverage": 0.0,
        }

    # Fill gaps between anchors by even spacing.
    for left, right in zip(anchors, anchors[1:]):
        gap = right - left - 1
        if gap <= 0:
            continue
        t0, t1 = times[left][1], times[right][0]
        t1 = max(t1, t0)
        step = (t1 - t0) / gap
        for k in range(gap):
            times[left + 1 + k] = (t0 + step * k, t0 + step * (k + 1))

    # Text before the first anchor or after the last has no evidence either side: pin it to the edge.
    first, last = anchors[0], anchors[-1]
    for i in range(first):
        times[i] = (times[first][0], times[first][0])
    for i in range(last + 1, len(tokens)):
        times[i] = (times[last][1], times[last][1])

    words = [
        {"word": tok, "start": round(times[i][0], 3), "end": round(times[i][1], 3), "matched": matched[i]}
        for i, tok in enumerate(tokens)
    ]
    scorable = sum(1 for r in ref if r)
    coverage = sum(1 for i, m in enumerate(matched) if m and ref[i]) / scorable if scorable else 0.0
    return {"words": words, "coverage": round(coverage, 3)}
