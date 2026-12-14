"""Offline MLX worker. One JSON header followed by mono Float32 PCM per request."""
import json
from pathlib import Path
import re
import sys

import mlx.core as mx
import numpy as np
from mlx_audio.stt import load


def respond(**fields):
    print(json.dumps(fields, ensure_ascii=False), flush=True)


RATE = 16000
SHORTEST_SPLIT = 4 * RATE


def recognize(model, audio, language, timed, offset=0.0):
    """Segments for one window. Laughter and music can trap the greedy decoder in
    a loop ("ha ha ha...") until its token limit, and the word aligner raises when
    the text has more labels than 80 ms audio frames. Either way the window is
    split at its quietest middle point, so only the bad stretch is affected."""
    seconds = len(audio) / RATE
    if seconds < 0.1:  # shorter than the model's convolution accepts
        return []
    # The aligner fits 12.5 labels per second. The slack covers punctuation.
    limit = int(seconds * 12.5) + 32
    options = dict(sample_rate=RATE, language=language, max_tokens=limit,
                   transcript_mode="clean" if timed else "verbatim")
    try:
        result = model.generate(audio, word_timestamps=timed, **options)
    except ValueError:
        result = None
    if result is not None and result.generation_tokens < limit:
        return [{"text": s["text"], "start": offset + s["start"], "end": offset + s["end"],
                 "words": [{**w, "start": offset + w["start"], "end": offset + w["end"]}
                           for w in s.get("words", [])]}
                for s in result.segments if s["text"]]
    if len(audio) >= SHORTEST_SPLIT:
        step = RATE // 10
        cut = min(range(len(audio) // 4, len(audio) * 3 // 4, step),
                  key=lambda i: float(np.square(audio[i:i + step]).sum()))
        return (recognize(model, audio[:cut], language, timed, offset)
                + recognize(model, audio[cut:], language, timed, offset + cut / RATE))
    # Too short to split: keep the text without word times, loop collapsed.
    text = (result or model.generate(audio, **options)).text
    text = re.sub(r"(.{1,40}?)\1{3,}", r"\1", text).strip()
    return [{"text": text, "start": offset, "end": offset + seconds, "words": []}] if text else []


def selftest():
    from types import SimpleNamespace

    class Fake:
        """Loops whenever the window contains the marked sample."""
        def generate(self, audio, max_tokens, word_timestamps=False, **_):
            looping = bool((audio == 9).any())
            if looping and word_timestamps:
                raise ValueError("Not enough audio frames for the transcript's CTC labels")
            text = "ha " * max_tokens if looping else "ok"
            segment = {"text": text, "start": 0.0, "end": len(audio) / RATE}
            if word_timestamps:
                segment["words"] = [{"text": text, "start": 0.0, "end": 0.1}]
            return SimpleNamespace(text=text, segments=[segment],
                                   generation_tokens=max_tokens if looping else 1)

    audio = np.ones(30 * RATE, dtype=np.float32)
    audio[20 * RATE] = 9
    for timed in (True, False):
        found = recognize(Fake(), audio, "en", timed)
        assert [s["text"] for s in found].count("ha") == 1, found
        assert sum(s["text"] == "ok" for s in found) == len(found) - 1 > 1, found
        assert found[0]["start"] == 0 and found[-1]["end"] == 30, found
        assert all(a["end"] == b["start"] for a, b in zip(found, found[1:])), found
    assert found[-1]["words"] == [] and recognize(Fake(), audio[:10], "en", True) == []
    print("ok")


def main():
    mx.set_cache_limit(256 * 1024 * 1024)
    model = load(str(Path(__file__).with_name("weights")))
    # Compile the first MLX kernels during preparation, before live capture.
    model.generate(np.zeros(9600, dtype=np.float32), sample_rate=16000,
                   language="en", max_tokens=2)
    respond(ready=True)
    stream = sys.stdin.buffer
    while header := stream.readline():
        req = json.loads(header)
        audio = stream.read(req["bytes"])
        if len(audio) != req["bytes"]:
            return
        timed = req["timed"]
        segments = recognize(model, np.frombuffer(audio, dtype="<f4"), req["language"], timed)
        separator = "" if req["language"] in ("ja", "zh") else " "
        respond(text=separator.join(s["text"] for s in segments), segments=segments if timed else [])


if __name__ == "__main__":
    if sys.argv[1:] == ["--selftest"]:
        selftest()
        sys.exit()
    try:
        main()
    except Exception as error:
        respond(error=str(error)[:500])
        sys.exit(1)
