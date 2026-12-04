# Local OCR service (PaddleOCR). The models are downloaded while building, so the container needs no
# internet access when it runs. The image is large (a few GB) because of PaddlePaddle.
FROM python:3.12-slim

# libgomp1: PaddlePaddle's OpenMP runtime. libgl1, libglib2.0-0: needed by OpenCV.
RUN apt-get update \
 && apt-get install -y --no-install-recommends libgomp1 libgl1 libglib2.0-0 \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 10001 ocr
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .

USER ocr
RUN python app.py --download

EXPOSE 5100
HEALTHCHECK --interval=30s --timeout=5s --start-period=180s --retries=3 \
  CMD python -c "import sys,urllib.request; sys.exit(0 if b'\"ok\"' in urllib.request.urlopen('http://127.0.0.1:5100/health', timeout=4).read() else 1)"
# 0.0.0.0 inside the container: reachable from the gateway on the compose network only (no port is published).
CMD ["python", "-m", "uvicorn", "app:app", "--host", "0.0.0.0", "--port", "5100"]
