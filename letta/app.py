"""letta — episodic conversation memory for agent sessions.

Replaces the original stub, whose only route was
POST /api/chat?message=<str> returning a fixed
{"response": "conversation recorded"} and storing nothing. That route also
took the message as a QUERY parameter, so hybrid_memory_proxy was
URL-encoding an entire JSON message array into the URL — and dropped
user_id entirely, meaning nothing was ever scoped to a user.

SCOPE, versus the other real backends:
  - mem0        — discrete durable FACTS about a user ("I prefer Erlang").
  - task_memory — how a class of task was solved, shared cross-project.
  - letta (here)— EPISODIC history: what was actually discussed, turn by
                  turn, scoped per user. The question it answers is "what
                  did we talk about recently", not "what is true about
                  this user" and not "how did we solve this before".

That difference drives the ranking. mem0 ranks purely by semantic
similarity, because a fact stated a year ago is as true as one stated
today. Episodic recall is not like that: recent conversation is usually
more relevant than an old one that happens to share vocabulary. So
scoring here blends similarity with a recency weight, and results come
back in CHRONOLOGICAL order so an injected excerpt reads as a coherent
exchange rather than a set of disconnected lines.

Embeddings go through vllm_proxy's stateless path, same as mem0 and
task_memory — GPU serving stays behind one scheduler. Keyword overlap is
the per-record fallback whenever an embedding is missing.
"""

import json
import math
import os
import re
import sqlite3
import threading
import time
import urllib.error
import urllib.request

from fastapi import FastAPI
from uvicorn import run

DB_PATH = os.environ.get("LETTA_DB_PATH", "/data/letta.db")
VLLM_PROXY_URL = os.environ.get("VLLM_PROXY_URL", "http://vllm-proxy:8002")
EMBEDDING_MODEL = os.environ.get("EMBEDDING_MODEL", "nomic-embed-text")
EMBED_TIMEOUT_S = float(os.environ.get("EMBED_TIMEOUT_S", "15"))
DEFAULT_LIMIT = 6
# Minimum similarity for a turn to count as related to the query, same
# calibration as mem0 (nomic-embed-text, 2026-09-11). The keyword fallback
# is the share of query words found in the turn; short words like "the"
# count, so it is strict.
MIN_SCORE = float(os.environ.get("LETTA_MIN_SCORE", "0.62"))
MIN_KEYWORD_SCORE = float(os.environ.get("LETTA_MIN_KEYWORD_SCORE", "0.75"))

# Half-life for the recency weight. A turn this old scores half what an
# identical turn would score today; similarity still dominates, recency
# only breaks ties between comparably relevant turns.
RECENCY_HALFLIFE_S = float(os.environ.get("RECENCY_HALFLIFE_S", str(7 * 24 * 3600)))

app = FastAPI(title="letta", version="1.0.0")
_write_lock = threading.Lock()


def _connect():
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.row_factory = sqlite3.Row
    return conn


def _init_db():
    os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
    with _connect() as conn:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS turns (
                id         INTEGER PRIMARY KEY AUTOINCREMENT,
                user_id    TEXT NOT NULL,
                role       TEXT NOT NULL,
                content    TEXT NOT NULL,
                embedding  TEXT,
                created_at INTEGER NOT NULL
            )
            """
        )
        conn.execute("CREATE INDEX IF NOT EXISTS idx_user_time ON turns(user_id, created_at)")


def _embed(text):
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
            return json.loads(resp.read().decode("utf-8"))["data"][0]["embedding"]
    except (urllib.error.URLError, KeyError, IndexError, ValueError, OSError):
        return None


def _cosine(a, b):
    if not a or not b or len(a) != len(b):
        return None
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(y * y for y in b))
    if na == 0 or nb == 0:
        return None
    return sum(x * y for x, y in zip(a, b)) / (na * nb)


_TOKEN_RE = re.compile(r"[a-z0-9]+")


def _keyword_score(query, content):
    q = set(_TOKEN_RE.findall(query.lower()))
    c = set(_TOKEN_RE.findall(content.lower()))
    if not q or not c:
        return 0.0
    return len(q & c) / len(q)


def _recency_weight(created_at, now):
    age = max(0, now - created_at)
    return 0.5 ** (age / RECENCY_HALFLIFE_S)


def _store(user_id, messages):
    if isinstance(messages, dict):
        messages = [messages]
    if isinstance(messages, str):
        messages = [{"role": "user", "content": messages}]

    now = int(time.time())
    rows = []
    embedded = 0
    for m in messages or []:
        if not isinstance(m, dict):
            continue
        content = m.get("content")
        if not isinstance(content, str) or not content.strip():
            continue
        vec = _embed(content)
        if vec is not None:
            embedded += 1
        rows.append((user_id, str(m.get("role") or "user"), content,
                     json.dumps(vec) if vec else None, now))

    if rows:
        with _write_lock, _connect() as conn:
            conn.executemany(
                "INSERT INTO turns (user_id, role, content, embedding, created_at) "
                "VALUES (?, ?, ?, ?, ?)",
                rows,
            )
    return len(rows), embedded


@app.get("/health")
def health():
    try:
        with _connect() as conn:
            total = conn.execute("SELECT COUNT(*) AS n FROM turns").fetchone()["n"]
            users = conn.execute("SELECT COUNT(DISTINCT user_id) AS n FROM turns").fetchone()["n"]
        return {"status": "healthy", "turns": total, "users": users}
    except sqlite3.Error as e:
        return {"status": "degraded", "error": str(e)}


@app.post("/api/memory/add")
def add_memory(data: dict):
    """Body: {user_id, messages|content: [{role, content}, ...]}"""
    user_id = str(data.get("user_id") or "default")
    messages = data.get("messages") or data.get("content") or []
    stored, embedded = _store(user_id, messages)
    return {"response": "conversation recorded", "stored": stored,
            "embedded": embedded, "user_id": user_id}


@app.post("/api/memory/search")
def search_memory(data: dict):
    """Body: {user_id, query, limit?}

    Returns matches under "context" rather than "results" for the same
    reason mem0 does: pearl_memory_client:extract_text/1 treats a
    "results" list as task_memory's {task_text, approach_text} shape and
    silently drops anything else, so recall under that key would never
    reach the model.
    """
    user_id = str(data.get("user_id") or "default")
    query = str(data.get("query") or "")
    limit = int(data.get("limit") or DEFAULT_LIMIT)

    with _connect() as conn:
        rows = conn.execute(
            "SELECT id, role, content, embedding, created_at FROM turns WHERE user_id = ?",
            (user_id,),
        ).fetchall()

    if not rows:
        return {"context": "", "count": 0, "user_id": user_id}

    now = int(time.time())
    qvec = _embed(query) if query.strip() else None

    scored = []
    for r in rows:
        sim = None
        minimum = MIN_SCORE
        if qvec is not None and r["embedding"]:
            try:
                sim = _cosine(qvec, json.loads(r["embedding"]))
            except ValueError:
                sim = None
        if sim is None:
            sim = _keyword_score(query, r["content"]) if query.strip() else 0.0
            minimum = MIN_KEYWORD_SCORE
        # Only turns actually related to the query (similarity, before the
        # recency weight): without a floor every search returned its
        # nearest turns however unrelated.
        if sim > 0 and sim >= minimum:
            # Recency scales relevance rather than replacing it, so a
            # strongly on-topic older turn still outranks a recent
            # unrelated one.
            scored.append((sim * _recency_weight(r["created_at"], now), sim, r))

    scored.sort(key=lambda t: t[0], reverse=True)
    top = scored[:limit]
    if not top:
        return {"context": "", "count": 0, "user_id": user_id, "scores": []}
    scores = [round(t[1], 3) for t in top]

    # Chronological, so the excerpt reads as a conversation. Ties on
    # created_at are the norm, not the exception: a whole exchange is
    # stored in one call and shares a single second-resolution timestamp.
    # id (autoincrement) is the real insertion order, and without it the
    # stable sort just preserves the preceding score order — which
    # reorders turns within an exchange and makes the excerpt read as a
    # jumbled conversation.
    top.sort(key=lambda t: (t[2]["created_at"], t[2]["id"]))
    context = "\n".join("%s: %s" % (r["role"], r["content"]) for _w, _s, r in top)
    return {"context": context, "count": len(top), "user_id": user_id, "scores": scores}


@app.get("/api/memory/list")
def list_turns(user_id: str = "", limit: int = 50):
    with _connect() as conn:
        if user_id:
            rows = conn.execute(
                "SELECT id, user_id, role, content, embedding IS NOT NULL AS embedded, "
                "created_at FROM turns WHERE user_id = ? ORDER BY created_at DESC, id DESC LIMIT ?",
                (user_id, limit),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT id, user_id, role, content, embedding IS NOT NULL AS embedded, "
                "created_at FROM turns ORDER BY created_at DESC, id DESC LIMIT ?",
                (limit,),
            ).fetchall()
    return {"turns": [dict(r) for r in rows], "count": len(rows)}


@app.get("/api/memory/stats")
def stats():
    with _connect() as conn:
        total = conn.execute("SELECT COUNT(*) AS n FROM turns").fetchone()["n"]
        embedded = conn.execute(
            "SELECT COUNT(*) AS n FROM turns WHERE embedding IS NOT NULL"
        ).fetchone()["n"]
        per_user = conn.execute(
            "SELECT user_id, COUNT(*) AS n FROM turns GROUP BY user_id ORDER BY n DESC LIMIT 20"
        ).fetchall()
    return {"total": total, "embedded": embedded, "keyword_only": total - embedded,
            "users": [dict(r) for r in per_user]}


# The stub's only route, kept so an out-of-date caller degrades instead of
# 404ing. It carried the payload as a query parameter and had nowhere to
# put a user_id, so anything arriving here is filed under "default" —
# callers should use /api/memory/add.
@app.post("/api/memory/delete")
def delete_turns(data: dict):
    """Body: {user_id}. Deletes every turn of that user_id: how the agent
    simulation removes its own test data, and for maintenance."""
    user_id = str(data.get("user_id") or "")
    if not user_id:
        return {"error": "user_id is required", "deleted": 0}
    with _write_lock, _connect() as conn:
        cur = conn.execute("DELETE FROM turns WHERE user_id = ?", (user_id,))
    return {"deleted": cur.rowcount, "user_id": user_id}


@app.post("/api/chat")
def legacy_chat(message: str = ""):
    stored, _ = _store("default", [{"role": "user", "content": message}])
    return {"response": "conversation recorded", "stored": stored,
            "warning": "legacy route: no user_id, filed under 'default'"}


_init_db()

if __name__ == "__main__":
    run(app, host="0.0.0.0", port=int(os.environ.get("LETTA_PORT", 9103)))
