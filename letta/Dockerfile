FROM python:3.11-slim

WORKDIR /app

# The original image installed the `letta` package and never imported it —
# the app was a stub returning a fixed string. app.py implements the
# episodic store directly (sqlite + embeddings via vllm_proxy), so the
# dependency is dropped rather than left as dead weight.
RUN pip install --no-cache-dir fastapi uvicorn

COPY app.py /app/app.py

EXPOSE 9103

ENV LETTA_PORT=9103 \
    LETTA_DB_PATH=/data/letta.db \
    VLLM_PROXY_URL=http://vllm-proxy:8002 \
    EMBEDDING_MODEL=nomic-embed-text

HEALTHCHECK --interval=15s --timeout=5s --retries=3 \
    CMD python -c "import urllib.request;urllib.request.urlopen('http://127.0.0.1:9103/health',timeout=3)" || exit 1

CMD ["python", "/app/app.py"]
