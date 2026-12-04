FROM python:3.11-slim

WORKDIR /app

# The original image installed mem0ai and never imported it — the app was
# a stub returning a fixed string. app.py implements the storage directly
# (sqlite + embeddings via vllm_proxy), so the dependency is dropped
# rather than left as dead weight in the image.
RUN pip install --no-cache-dir fastapi uvicorn

COPY app.py /app/app.py

EXPOSE 9100

ENV MEM0_PORT=9100 \
    MEM0_DB_PATH=/data/mem0.db \
    VLLM_PROXY_URL=http://vllm-proxy:8002 \
    EMBEDDING_MODEL=nomic-embed-text

HEALTHCHECK --interval=15s --timeout=5s --retries=3 \
    CMD python -c "import urllib.request;urllib.request.urlopen('http://127.0.0.1:9100/health',timeout=3)" || exit 1

CMD ["python", "/app/app.py"]
