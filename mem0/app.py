"""mem0 — per-user semantic fact memory.

Replaces the original stub, which accepted anything and returned a fixed
{"result": "memory stored"} while storing nothing at all.

SCOPE, versus the other backends in this stack:
  - task_memory  — "how was this class of task solved before", cross-project.
  - vllm_proxy's TrajRAG — within one session, forgotten when it ends.
  - mem0 (here)  — durable facts scoped to ONE user_id, carried across
                   sessions. Recall is per-user by design: a fact learned
                   about user A must never surface for user B, which is
                   exactly the opposite of task_memory's deliberate
                   cross-project sharing.

EMBEDDINGS GO THROUGH vllm_proxy, NOT THE EMBEDDER DIRECTLY. Same
principle the rest of the stack follows (see hybrid_memory_proxy's
vllm_embedder.erl and pearl_classifier): GPU serving stays behind
vllm_proxy's scheduler and admission control rather than adding a second
ungoverned consumer. The "_stateless": true flag routes this through the
dedicated stateless pool instead of competing with real generation.

Scoring falls back to keyword overlap per-record whenever an embedding is
missing or the embedding call fails, so a degraded embedder makes recall
worse but never breaks storage or search.
"""

import json
import logging
import math
import os
import queue
import re
import sqlite3
import threading
import time
import urllib.error
import urllib.request

from fastapi import FastAPI
from uvicorn import run

DB_PATH = os.environ.get("MEM0_DB_PATH", "/data/mem0.db")
VLLM_PROXY_URL = os.environ.get("VLLM_PROXY_URL", "http://vllm-proxy:8002")
EMBEDDING_MODEL = os.environ.get("EMBEDDING_MODEL", "nomic-embed-text")
EMBED_TIMEOUT_S = float(os.environ.get("EMBED_TIMEOUT_S", "15"))
DEFAULT_LIMIT = 5
# Minimum score for a row to count as related to the query. Calibrated
# 2026-09-11 with nomic-embed-text: unrelated queries scored at most 0.56,
# correct matches at least 0.79. The keyword fallback is the share of query
# words found in the row; short words like "the" count, so it is strict.
MIN_SCORE = float(os.environ.get("MEM0_MIN_SCORE", "0.62"))
MIN_KEYWORD_SCORE = float(os.environ.get("MEM0_MIN_KEYWORD_SCORE", "0.75"))

app = FastAPI(title="mem0", version="1.0.0")

# SQLite tolerates concurrent readers but serialises writes; FastAPI runs
# these sync handlers in a threadpool, so writes need guarding.
_write_lock = threading.Lock()


def _connect():
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.row_factory = sqlite3.Row
    return conn


def _init_db():
    os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
    with _connect() as conn:
        # WAL so a long search never blocks a concurrent write-back.
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS memories (
                id         INTEGER PRIMARY KEY AUTOINCREMENT,
                user_id    TEXT NOT NULL,
                role       TEXT NOT NULL,
                content    TEXT NOT NULL,
                embedding  TEXT,
                created_at INTEGER NOT NULL
            )
            """
        )
        # Every read path filters by user_id first; without this index
        # recall degrades linearly as other users' rows accumulate.
        conn.execute("CREATE INDEX IF NOT EXISTS idx_user ON memories(user_id)")


def _embed(text):
    """Returns a vector, or None if embedding is unavailable.

    None is a normal outcome, not an error: callers fall back to keyword
    scoring for that record rather than failing the request.
    """
    if not text or not text.strip():
        return None
    payload = json.dumps(
        {"model": EMBEDDING_MODEL, "input": text[:8000], "_stateless": True}
    ).encode("utf-8")
    req = urllib.request.Request(
        VLLM_PROXY_URL + "/v1/embeddings",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=EMBED_TIMEOUT_S) as resp:
            body = json.loads(resp.read().decode("utf-8"))
        return body["data"][0]["embedding"]
    except (urllib.error.URLError, KeyError, IndexError, ValueError, OSError):
        return None


def _cosine(a, b):
    if not a or not b or len(a) != len(b):
        return None
    dot = sum(x * y for x, y in zip(a, b))
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(y * y for y in b))
    if na == 0 or nb == 0:
        return None
    return dot / (na * nb)


_TOKEN_RE = re.compile(r"[a-z0-9]+")


def _keyword_score(query, content):
    """Jaccard-ish overlap, used when either side has no embedding."""
    q = set(_TOKEN_RE.findall(query.lower()))
    c = set(_TOKEN_RE.findall(content.lower()))
    if not q or not c:
        return 0.0
    return len(q & c) / len(q)


@app.get("/health")
def health():
    try:
        with _connect() as conn:
            total = conn.execute("SELECT COUNT(*) AS n FROM memories").fetchone()["n"]
            users = conn.execute(
                "SELECT COUNT(DISTINCT user_id) AS n FROM memories"
            ).fetchone()["n"]
        return {"status": "healthy", "memories": total, "users": users}
    except sqlite3.Error as e:
        return {"status": "degraded", "error": str(e)}


@app.post("/api/memory/add")
def add_memory(data: dict):
    """Body: {user_id, messages: [{role, content}, ...]}

    Also accepts "content" as an alias for "messages" — hybrid_memory_proxy
    normalises turns under that key on some paths.
    """
    user_id = str(data.get("user_id") or "default")
    messages = data.get("messages") or data.get("content") or []
    if isinstance(messages, dict):
        messages = [messages]
    if isinstance(messages, str):
        messages = [{"role": "user", "content": messages}]

    messages = [{"role": str(m.get("role") or "user"), "content": m["content"]}
                for m in messages
                if isinstance(m, dict) and isinstance(m.get("content"), str)
                and m["content"].strip()]
    if not messages:
        return {"result": "nothing to store", "stored": 0, "user_id": user_id}

    # Facts, not transcripts: the exchange is reduced to the durable facts
    # it states (see _store_facts). Queued, because pearl writes memory
    # after answering and gives the write only a few seconds; "sync": true
    # waits and returns the facts stored, for tests and maintenance.
    if data.get("sync"):
        facts = _store_facts(user_id, messages)
        return {"result": "facts stored", "stored": len(facts), "facts": facts,
                "user_id": user_id}
    try:
        _extract_queue.put_nowait((user_id, messages))
    except queue.Full:
        return {"error": "extraction queue full", "stored": 0, "user_id": user_id}
    _extract_stats["queued"] += 1
    return {"result": "queued for fact extraction", "stored": 0, "user_id": user_id}


# ── Fact extraction ────────────────────────────────────────────────────────
# mem0 keeps facts, not transcripts. Storing each exchange raw is what
# filled it with questions, assistant replies and tool output; now the
# model is asked which durable facts an exchange establishes ("the release
# cutoff is the last Thursday of the month") and only those are stored.

EXTRACT_MODEL = os.environ.get("MEM0_EXTRACT_MODEL", "Qwen3-Coder-Next")
EXTRACT_TIMEOUT_S = float(os.environ.get("MEM0_EXTRACT_TIMEOUT_S", "90"))
# A new fact this similar to one the user already has is not stored again.
DUPLICATE_SCORE = float(os.environ.get("MEM0_DUPLICATE_SCORE", "0.95"))
MAX_FACTS = 10

_extract_queue = queue.Queue(maxsize=500)
_extract_stats = {"queued": 0, "done": 0, "failed": 0, "facts_stored": 0}


def _extract_facts(messages):
    """The durable facts one exchange states, as short statements.
    [] if it states none, None if the model call failed."""
    exchange = "\n".join("%s: %s" % (m["role"], m["content"][:3000]) for m in messages)
    prompt = (
        "Below is one exchange between a user and an assistant. List the durable "
        "facts it establishes about the user, their project or their preferences "
        "that would still be useful in a later conversation: things the user states, "
        "decides or asks to remember. Do not include questions, requests, the "
        "assistant's suggestions, tool output or anything temporary. Reply with ONLY "
        "a JSON array of short standalone statements, for example "
        '["The release cutoff is the last Thursday of the month"], or [] if there '
        "are none.\n\nEXCHANGE:\n" + exchange
    )
    payload = json.dumps({
        "model": EXTRACT_MODEL,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": 400,
        "_stateless": True,
    }).encode("utf-8")
    req = urllib.request.Request(VLLM_PROXY_URL + "/v1/chat/completions", data=payload,
                                 headers={"Content-Type": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=EXTRACT_TIMEOUT_S) as resp:
            content = json.loads(resp.read().decode("utf-8"))["choices"][0]["message"]["content"]
    except (urllib.error.URLError, KeyError, IndexError, TypeError, ValueError, OSError):
        return None
    # The model may wrap the array in prose or fences: take the outermost one.
    start, end = content.find("["), content.rfind("]")
    if start == -1 or end <= start:
        return None
    try:
        parsed = json.loads(content[start:end + 1])
    except ValueError:
        return None
    if not isinstance(parsed, list):
        return None
    facts = [f.strip() for f in parsed if isinstance(f, str) and 3 <= len(f.strip()) <= 300]
    return facts[:MAX_FACTS]


def _store_facts(user_id, messages):
    """Extracts and stores; returns the facts actually stored."""
    facts = _extract_facts(messages)
    if facts is None:
        _extract_stats["failed"] += 1
        logging.warning("mem0: fact extraction failed for %s; nothing stored", user_id)
        return []
    with _connect() as conn:
        known = [json.loads(r["embedding"]) for r in conn.execute(
            "SELECT embedding FROM memories WHERE user_id = ? AND embedding IS NOT NULL",
            (user_id,))]
    now = int(time.time())
    rows, stored = [], []
    for fact in facts:
        vec = _embed(fact)
        if vec is not None and any((_cosine(vec, k) or 0) >= DUPLICATE_SCORE for k in known):
            continue
        rows.append((user_id, "fact", fact, json.dumps(vec) if vec else None, now))
        stored.append(fact)
        if vec is not None:
            known.append(vec)
    if rows:
        with _write_lock, _connect() as conn:
            conn.executemany(
                "INSERT INTO memories (user_id, role, content, embedding, created_at) "
                "VALUES (?, ?, ?, ?, ?)", rows)
    _extract_stats["done"] += 1
    _extract_stats["facts_stored"] += len(stored)
    return stored


def _extract_worker():
    while True:
        user_id, messages = _extract_queue.get()
        # Taken off the queue but not stored yet: stats report it, so a
        # caller that deletes a user's rows can first wait for mem0 to be
        # idle (tests/agent_simulation.py cleanup()).
        _extract_stats["in_progress"] = 1
        try:
            _store_facts(user_id, messages)
        except Exception:  # one bad exchange must not stop the worker
            _extract_stats["failed"] += 1
            logging.exception("mem0: fact extraction crashed for %s", user_id)
        finally:
            _extract_stats["in_progress"] = 0
            _extract_queue.task_done()


threading.Thread(target=_extract_worker, daemon=True, name="mem0-extract").start()


@app.post("/api/memory/search")
def search_memory(data: dict):
    """Body: {user_id, query, limit?}

    Returns the matches pre-formatted under "context" rather than under
    "results". That is deliberate: hybrid_memory_proxy hands this response
    to pearl_memory_client:extract_text/1, which treats a "results" list as
    task_memory's own {task_text, approach_text} record shape and silently
    drops anything that doesn't match it. "context" is a first-class key in
    that same function, so mem0 recall actually reaches the model. The
    structured rows are still available via /api/memory/list.
    """
    user_id = str(data.get("user_id") or "default")
    query = str(data.get("query") or "")
    limit = int(data.get("limit") or DEFAULT_LIMIT)

    with _connect() as conn:
        rows = conn.execute(
            "SELECT id, role, content, embedding, created_at FROM memories "
            "WHERE user_id = ?",
            (user_id,),
        ).fetchall()

    if not rows:
        return {"context": "", "count": 0, "user_id": user_id}

    qvec = _embed(query) if query.strip() else None
    scored = []
    for r in rows:
        score = None
        minimum = MIN_SCORE
        if qvec is not None and r["embedding"]:
            try:
                score = _cosine(qvec, json.loads(r["embedding"]))
            except ValueError:
                score = None
        if score is None:
            score = _keyword_score(query, r["content"]) if query.strip() else 0.0
            minimum = MIN_KEYWORD_SCORE
        # Only rows actually related to the query: without a floor every
        # search returned its nearest rows however unrelated, and pearl
        # injected them into the prompt.
        if score > 0 and score >= minimum:
            scored.append((score, r))

    scored.sort(key=lambda t: t[0], reverse=True)
    top = scored[:limit]

    if not top:
        return {"context": "", "count": 0, "user_id": user_id, "scores": []}

    context = "\n".join("- %s: %s" % (r["role"], r["content"]) for _s, r in top)
    return {"context": context, "count": len(top), "user_id": user_id,
            "scores": [round(s, 3) for s, _r in top]}


@app.get("/api/memory/list")
def list_memories(user_id: str = "", limit: int = 50):
    """Structured rows for inspection/dashboards — not the recall path."""
    with _connect() as conn:
        if user_id:
            rows = conn.execute(
                "SELECT id, user_id, role, content, embedding IS NOT NULL AS embedded, "
                "created_at FROM memories WHERE user_id = ? "
                "ORDER BY created_at DESC, id DESC LIMIT ?",
                (user_id, limit),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT id, user_id, role, content, embedding IS NOT NULL AS embedded, "
                "created_at FROM memories ORDER BY created_at DESC, id DESC LIMIT ?",
                (limit,),
            ).fetchall()
    return {"memories": [dict(r) for r in rows], "count": len(rows)}


@app.get("/api/memory/stats")
def stats():
    with _connect() as conn:
        total = conn.execute("SELECT COUNT(*) AS n FROM memories").fetchone()["n"]
        embedded = conn.execute(
            "SELECT COUNT(*) AS n FROM memories WHERE embedding IS NOT NULL"
        ).fetchone()["n"]
        per_user = conn.execute(
            "SELECT user_id, COUNT(*) AS n FROM memories "
            "GROUP BY user_id ORDER BY n DESC LIMIT 20"
        ).fetchall()
    return {
        "total": total,
        "embedded": embedded,
        "keyword_only": total - embedded,
        "users": [dict(r) for r in per_user],
        "extraction": dict(_extract_stats, pending=_extract_queue.qsize()),
    }


@app.post("/api/memory/delete")
def delete_memories(data: dict):
    """Body: {user_id}. Deletes every row of that user_id: how the agent
    simulation removes its own test data, and for maintenance."""
    user_id = str(data.get("user_id") or "")
    if not user_id:
        return {"error": "user_id is required", "deleted": 0}
    with _write_lock, _connect() as conn:
        cur = conn.execute("DELETE FROM memories WHERE user_id = ?", (user_id,))
    return {"deleted": cur.rowcount, "user_id": user_id}


# Kept because hybrid_memory_proxy's routing_manager targeted this single
# route back when it was the stub's only endpoint. Dispatches on payload
# shape so an older caller keeps working instead of silently 404ing.
@app.post("/api/memory")
def legacy_memory(data: dict):
    if "query" in data:
        return search_memory(data)
    return add_memory(data)


_init_db()

if __name__ == "__main__":
    run(app, host="0.0.0.0", port=int(os.environ.get("MEM0_PORT", 9100)))
