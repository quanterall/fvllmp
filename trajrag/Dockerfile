FROM python:3.11-slim

WORKDIR /app

RUN pip install --no-cache-dir fastapi uvicorn

COPY app.py /app/app.py

EXPOSE 7890

ENV TRAJRAG_PORT=7890 \
    TRAJRAG_DB_PATH=/data/trajrag.db

HEALTHCHECK --interval=15s --timeout=5s --retries=3 \
    CMD python -c "import urllib.request;urllib.request.urlopen('http://127.0.0.1:7890/health',timeout=3)" || exit 1

CMD ["python", "/app/app.py"]
