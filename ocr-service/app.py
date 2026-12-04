"""Local OCR service for the GRN gateway.

Reads the text on a carton photo with PaddleOCR, on this machine: photos never leave your network.
The gateway (src/Grn.Gateway) sends each photo here and parses the expiry date from the returned text.

Run:      uvicorn app:app --host 127.0.0.1 --port 5100
Settings (environment variables):
  GRN_OCR_MODEL       medium (default: most accurate) or mobile (about 4x faster, weaker on dot-matrix print)
  GRN_OCR_WORKERS     photos read at the same time; default: one per 4 CPU cores (at least 1).
                      Each worker holds its own copy of the models (a few hundred MB of memory).
  GRN_OCR_DET_SIZE    longest side, in pixels, the text detector works at; default 960.
                      Lower is faster; raise it (e.g. 1280) if very small print is missed.
  GRN_OCR_MAX_BYTES   largest accepted photo, default 10 MB
"""

import os
import queue
import re
import tempfile
import time
from contextlib import asynccontextmanager

# Download the models from Hugging Face (reachable from most networks) unless told otherwise.
os.environ.setdefault("PADDLE_PDX_MODEL_SOURCE", "huggingface")
os.environ.setdefault("PADDLE_PDX_DISABLE_MODEL_SOURCE_CHECK", "True")

from fastapi import FastAPI, File, HTTPException, UploadFile  # noqa: E402
from paddleocr import PaddleOCR  # noqa: E402

MODELS = {
    "medium": ("PP-OCRv6_medium_det", "PP-OCRv6_medium_rec"),
    "mobile": ("PP-OCRv5_mobile_det", "en_PP-OCRv5_mobile_rec"),
}
MODEL = (os.environ.get("GRN_OCR_MODEL") or "medium").lower()
MAX_BYTES = int(os.environ.get("GRN_OCR_MAX_BYTES") or 10 * 1024 * 1024)
CORES = os.cpu_count() or 1
WORKERS = max(1, int(os.environ.get("GRN_OCR_WORKERS") or max(1, CORES // 4)))
# Split the cores between workers so they do not fight over the same CPUs.
THREADS = max(1, CORES // WORKERS)
DET_SIZE = int(os.environ.get("GRN_OCR_DET_SIZE") or 960)
UPRIGHT_CONFIDENCE = 0.85

# Pool of loaded pipelines. One pipeline is not safe to call from several threads at once, so each
# request borrows one; with several, photos from different workers are read in parallel.
_pool: "queue.Queue[PaddleOCR]" = queue.Queue()
_loaded = 0


def _create():
    det, rec = MODELS[MODEL]
    return PaddleOCR(
        text_detection_model_name=det,
        text_recognition_model_name=rec,
        # Straightening is applied per photo in read(): only when the photo as taken has no date on it.
        use_doc_orientation_classify=True,
        use_doc_unwarping=False,
        use_textline_orientation=False,
        # Detect text on a copy scaled down to DET_SIZE: about 2.5x faster than full size on 1600 px photos.
        text_det_limit_side_len=DET_SIZE,
        text_det_limit_type="max",
        cpu_threads=THREADS,
        # oneDNN fails on some CPUs with PaddlePaddle 3.3 ("ConvertPirAttribute2RuntimeAttribute not support").
        enable_mkldnn=False,
    )


def load():
    global _loaded
    if MODEL not in MODELS:
        raise SystemExit(f"GRN_OCR_MODEL must be one of {', '.join(MODELS)}, not '{MODEL}'.")
    for _ in range(WORKERS):
        _pool.put(_create())
        _loaded += 1


_MONTHS = "JAN|FEB|MAR|APR|MAY|JUN|JUL|AUG|SEP|OCT|NOV|DEC|MAC|MEI|OGO|OKT|DIS"
_NUMERIC = re.compile(r"(?<!\d)(\d{1,2})[./-](\d{1,2})[./-](\d{4}|\d{2})(?!\d)")
_COMPACT = re.compile(r"(?<!\d)(\d{2})(\d{2})(\d{2}|20\d{2})(?!\d)")  # 071127, 04082027
_OTHER = re.compile(rf"(?<!\d)20\d\d[./-]\d{{1,2}}[./-]\d{{1,2}}(?!\d)|(?<!\d)20\d{{6}}(?!\d)|(?:{_MONTHS})[A-Z]*[ ./-]?\d{{2,4}}(?!\d)", re.I)


_RUN_TOGETHER = re.compile(r"(\d{1,2}[./-]\d{1,2}[./-]20\d{2})(?=\d{1,2}[./-]\d{1,2}[./-]\d{2})")


def has_date(text):
    """True when the text holds a plausible date, so a misread like '0/2/026' does not count."""
    text = _RUN_TOGETHER.sub(r"\1 ", text)  # "15/08/202716/08/2026" is two dates
    for pattern in (_NUMERIC, _COMPACT):
        for m in pattern.finditer(text):
            a, b, year = int(m.group(1)), int(m.group(2)), m.group(3)
            if (len(year) == 2 or year.startswith("20")) and 1 <= a <= 31 and 1 <= b <= 31 and min(a, b) <= 12:
                return True
    return bool(_OTHER.search(text))


def read(path):
    ocr = _pool.get()  # waits while every worker is busy
    try:
        # Phone photos are upright almost always (the camera app rotates them). The automatic straightening can
        # misjudge a carton (it turned an upright Snickers carton upside down), so read the photo as taken first.
        # Read it again straightened only when that found no date AND read poorly: upright cartons read at
        # 0.9-1.0 confidence, a sideways one at about 0.7. A second reading doubles the time, so it is avoided
        # when the photo is clearly upright and simply has no readable date.
        result = ocr.predict(path, use_doc_orientation_classify=False)[0].json["res"]
        scores = result["rec_scores"]
        read_well = bool(scores) and sum(scores) / len(scores) >= UPRIGHT_CONFIDENCE
        if not has_date(" ".join(result["rec_texts"])) and not read_well:
            straightened = ocr.predict(path, use_doc_orientation_classify=True)[0].json["res"]
            if has_date(" ".join(straightened["rec_texts"])):
                result = straightened
    finally:
        _pool.put(ocr)
    lines = [
        {"text": text, "confidence": round(float(score), 4)}
        for text, score in zip(result["rec_texts"], result["rec_scores"])
        if text.strip()
    ]
    angle = (result.get("doc_preprocessor_res") or {}).get("angle")
    return lines, angle


@asynccontextmanager
async def lifespan(_app):
    load()  # load (and on first run download) the models before taking requests
    yield


app = FastAPI(title="GRN local OCR", version="1.0", lifespan=lifespan)


@app.get("/health")
def health():
    return {
        "status": "ok" if _loaded == WORKERS else "loading",
        "model": MODEL,
        "workers": WORKERS,
        "idleWorkers": _pool.qsize(),
        "threadsPerWorker": THREADS,
        "detSize": DET_SIZE,
    }


@app.post("/ocr")
def ocr(image: UploadFile = File(...)):
    """Returns every line of text found on the photo, top to bottom, with the recognizer's confidence (0-1)."""
    data = image.file.read(MAX_BYTES + 1)
    if not data:
        raise HTTPException(400, detail={"code": "VALIDATION_ERROR", "message": "image is required."})
    if len(data) > MAX_BYTES:
        raise HTTPException(413, detail={"code": "IMAGE_TOO_LARGE", "message": f"The limit is {MAX_BYTES // 1024} KB."})
    if _loaded < WORKERS:
        raise HTTPException(503, detail={"code": "LOADING", "message": "The OCR models are still loading."})

    suffix = {b"\x89PNG": ".png", b"RIFF": ".webp"}.get(data[:4], ".jpg")
    started = time.perf_counter()
    fd, path = tempfile.mkstemp(suffix=suffix)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        try:
            lines, angle = read(path)
        except Exception as e:  # unreadable or corrupt image
            raise HTTPException(422, detail={"code": "UNREADABLE_IMAGE", "message": str(e)[:300]})
    finally:
        os.remove(path)

    return {
        "text": "\n".join(line["text"] for line in lines),
        "lines": lines,
        "angle": angle,
        "model": MODEL,
        "elapsedMs": round((time.perf_counter() - started) * 1000),
    }


if __name__ == "__main__":
    # `python app.py --download`: fetch the models once (setup), without starting the server.
    import sys

    if "--download" in sys.argv:
        load()
        print(f"Models for '{MODEL}' are ready ({WORKERS} worker(s), {THREADS} CPU thread(s) each).")
