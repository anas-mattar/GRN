"""Local OCR service for the GRN gateway.

Reads the text on a carton photo with PaddleOCR, on this machine: photos never leave your network.
The gateway (src/Grn.Gateway) sends each photo here and parses the expiry date from the returned text.

Run:      uvicorn app:app --host 127.0.0.1 --port 5100
Settings (environment variables):
  GRN_OCR_MODEL       medium (default: most accurate, about 1-5 s per photo on a CPU)
                      or mobile (about 4x faster, weaker on dot-matrix print)
  GRN_OCR_MAX_BYTES   largest accepted photo, default 10 MB
"""

import os
import tempfile
import threading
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
MODEL = os.environ.get("GRN_OCR_MODEL", "medium").lower()
MAX_BYTES = int(os.environ.get("GRN_OCR_MAX_BYTES", str(10 * 1024 * 1024)))

_ocr = None
# The PaddleOCR pipeline is not safe to call from several threads at once.
_lock = threading.Lock()


def load():
    global _ocr
    if MODEL not in MODELS:
        raise SystemExit(f"GRN_OCR_MODEL must be one of {', '.join(MODELS)}, not '{MODEL}'.")
    det, rec = MODELS[MODEL]
    _ocr = PaddleOCR(
        text_detection_model_name=det,
        text_recognition_model_name=rec,
        # Phone photos are often taken sideways or upside down: detect 0/90/180/270 and straighten.
        use_doc_orientation_classify=True,
        use_doc_unwarping=False,
        use_textline_orientation=False,
        # oneDNN fails on some CPUs with PaddlePaddle 3.3 ("ConvertPirAttribute2RuntimeAttribute not support").
        enable_mkldnn=False,
    )


def read(path):
    with _lock:
        result = _ocr.predict(path)[0].json["res"]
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
    return {"status": "ok" if _ocr is not None else "loading", "model": MODEL}


@app.post("/ocr")
def ocr(image: UploadFile = File(...)):
    """Returns every line of text found on the photo, top to bottom, with the recognizer's confidence (0-1)."""
    data = image.file.read(MAX_BYTES + 1)
    if not data:
        raise HTTPException(400, detail={"code": "VALIDATION_ERROR", "message": "image is required."})
    if len(data) > MAX_BYTES:
        raise HTTPException(413, detail={"code": "IMAGE_TOO_LARGE", "message": f"The limit is {MAX_BYTES // 1024} KB."})
    if _ocr is None:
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
        print(f"Models for '{MODEL}' are ready.")
