FROM python:3.11-slim

WORKDIR /app

RUN pip install --no-cache-dir fastapi uvicorn redis

COPY app.py /app/app.py

EXPOSE 9105

ENV GRAPHITI_PORT=9105 \
    FALKORDB_HOST=falkordb \
    FALKORDB_PORT=6379 \
    GRAPH_NAME=graphiti \
    VLLM_PROXY_URL=http://vllm-proxy:8002 \
    EXTRACT_MODEL=Qwen3-Coder-Next

HEALTHCHECK --interval=15s --timeout=5s --retries=3 \
    CMD python -c "import urllib.request;urllib.request.urlopen('http://127.0.0.1:9105/health',timeout=3)" || exit 1

CMD ["python", "/app/app.py"]
