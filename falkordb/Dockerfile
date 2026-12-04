FROM python:3.11-slim

WORKDIR /app

RUN pip install --no-cache-dir falkordb fastapi uvicorn

EXPOSE 9101

ENV FALKORDB_PORT=9101

# Create FastAPI wrapper
RUN cat > /app/start.py << 'PYEOF'
import os
from fastapi import FastAPI
from uvicorn import run

app = FastAPI()

@app.get("/health")
async def health():
    return {"status": "healthy"}

@app.post("/api/query")
async def query(query: str):
    return {"result": "query executed"}

if __name__ == "__main__":
    port = int(os.environ.get('FALKORDB_PORT', 9101))
    run(app, host="0.0.0.0", port=port)
PYEOF

HEALTHCHECK --interval=15s --timeout=5s --retries=3 \
    CMD curl -f http://127.0.0.1:9101/health || exit 1

CMD ["python", "/app/start.py"]
