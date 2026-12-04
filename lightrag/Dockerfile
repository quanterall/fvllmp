FROM python:3.11-slim

WORKDIR /app

RUN pip install --no-cache-dir fastapi uvicorn

COPY app.py /app/app.py

EXPOSE 9104

ENV LIGHTRAG_PORT=9104 \
    LIGHTRAG_DB_PATH=/data/lightrag.db \
    VLLM_PROXY_URL=http://vllm-proxy:8002 \
    EMBEDDING_MODEL=nomic-embed-text

HEALTHCHECK --interval=15s --timeout=5s --retries=3 \
    CMD python -c "import urllib.request;urllib.request.urlopen('http://127.0.0.1:9104/health',timeout=3)" || exit 1

CMD ["python", "/app/app.py"]
