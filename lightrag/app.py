"""lightrag — retrieval over an ingested knowledge base.

Replaces the original stub, whose POST /api/query(q) returned a fixed
{"result": "knowledge extracted"} and stored nothing.

SCOPE, versus the other real backends:
  - mem0        — durable facts about ONE user.
  - letta       — episodic conversation history for ONE user.
  - task_memory — how a class of task was solved, cross-project.
  - lightrag (here) — a GLOBAL knowledge base of ingested documents. Not
                  scoped to a user at all, and deliberately read-only from
                  the proxy's side: routing_manager returns
                  {error, lightrag_not_support_add} for writes, because
                  content here is curated and ingested out-of-band rather
                  than accumulated from agent turns. Documents are
                  chunked, so retrieval returns the relevant PASSAGE
                  rather than a whole file.

RESPONSE SHAPE IS NOT ARBITRARY. This returns {"response", "references"},
because routing_manager:lightrag_query/2 already has an explicit clause
matching exactly those two keys, and "response" is the first key
pearl_memory_client:extract_text/1 looks for. Returning "context" (as
mem0 and letta do) would still work, but this shape carries the
per-passage attribution in "references" as well, which is the point of a
citation-bearing RAG store.

The query parameter is `q`, not `query` — that differs from graphiti's
/api/query and is what routing_manager already sends, so keeping it means
the proxy needs no change at all.

Embeddings go through vllm_proxy's stateless path, keyword overlap is the
per-chunk fallback.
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

DB_PATH = os.environ.get("LIGHTRAG_DB_PATH", "/data/lightrag.db")
VLLM_PROXY_URL = os.environ.get("VLLM_PROXY_URL", "http://vllm-proxy:8002")
EMBEDDING_MODEL = os.environ.get("EMBEDDING_MODEL", "nomic-embed-text")
EMBED_TIMEOUT_S = float(os.environ.get("EMBED_TIMEOUT_S", "15"))
DEFAULT_LIMIT = 5

# Chunk sizing: large enough that a passage stands alone as context,
# small enough that retrieval points at the relevant part of a long
# document rather than the whole thing.
CHUNK_CHARS = int(os.environ.get("CHUNK_CHARS", "900"))
CHUNK_OVERLAP = int(os.environ.get("CHUNK_OVERLAP", "120"))

app = FastAPI(title="lightrag", version="1.0.0")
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
            CREATE TABLE IF NOT EXISTS documents (
                doc_id     TEXT PRIMARY KEY,
                title      TEXT,
                source     TEXT,
                owner      TEXT,
                created_at INTEGER NOT NULL
            )
            """
        )
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS chunks (
                id         INTEGER PRIMARY KEY AUTOINCREMENT,
                doc_id     TEXT NOT NULL,
                seq        INTEGER NOT NULL,
                text       TEXT NOT NULL,
                embedding  TEXT,
                FOREIGN KEY (doc_id) REFERENCES documents(doc_id) ON DELETE CASCADE
            )
            """
        )
        conn.execute("CREATE INDEX IF NOT EXISTS idx_chunk_doc ON chunks(doc_id)")
        # Added after the fact, so a store that predates the column keeps
        # working: its rows have no owner, and a document with no owner stays
        # visible to every caller — which is what it was before.
        cols = {r[1] for r in conn.execute("PRAGMA table_info(documents)")}
        if "owner" not in cols:
            conn.execute("ALTER TABLE documents ADD COLUMN owner TEXT")
        conn.execute("CREATE INDEX IF NOT EXISTS idx_doc_owner ON documents(owner)")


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


def _chunk(text):
    """Split on blank lines first, then pack paragraphs up to CHUNK_CHARS.

    Splitting on paragraphs before length means a chunk boundary rarely
    lands mid-sentence, which matters because each chunk is embedded and
    retrieved independently — a chunk cut mid-thought embeds poorly and
    reads badly when injected as context.
    """
    paras = [p.strip() for p in re.split(r"\n\s*\n", text) if p.strip()]
    if not paras:
        return []
    chunks, cur = [], ""
    for p in paras:
        if cur and len(cur) + len(p) + 2 > CHUNK_CHARS:
            chunks.append(cur)
            # Carry a tail of the previous chunk so a fact spanning a
            # boundary is still retrievable from the following chunk.
            cur = (_tail_overlap(cur) + "\n\n" + p) if CHUNK_OVERLAP else p
        else:
            cur = (cur + "\n\n" + p) if cur else p
    if cur:
        chunks.append(cur)

    # A single paragraph longer than the budget still has to be split.
    out = []
    for c in chunks:
        while len(c) > CHUNK_CHARS * 2:
            out.append(c[:CHUNK_CHARS])
            c = _from_word_boundary(c[CHUNK_CHARS - CHUNK_OVERLAP:])
        out.append(c)
    return out


def _from_word_boundary(s):
    """Drop a leading partial word.

    A raw character slice lands inside a token more often than not, so an
    overlap tail would begin with something like "ntry carries a..." —
    which reads as garbage at the head of a passage injected into a
    prompt, and adds a meaningless fragment to what gets embedded.
    """
    sp = s.find(" ")
    return s[sp + 1:] if sp != -1 else s


def _tail_overlap(chunk):
    return _from_word_boundary(chunk[-CHUNK_OVERLAP:])


@app.get("/health")
def health():
    try:
        with _connect() as conn:
            docs = conn.execute("SELECT COUNT(*) AS n FROM documents").fetchone()["n"]
            chunks = conn.execute("SELECT COUNT(*) AS n FROM chunks").fetchone()["n"]
        return {"status": "healthy", "documents": docs, "chunks": chunks}
    except sqlite3.Error as e:
        return {"status": "degraded", "error": str(e)}


@app.post("/api/documents/add")
def add_document(data: dict):
    """Body: {text, doc_id?, title?, source?}

    Re-ingesting the same doc_id replaces its chunks rather than
    duplicating them, so a watcher can re-index a changed file safely.
    """
    text = data.get("text") or ""
    if not isinstance(text, str) or not text.strip():
        return {"error": "text is required"}
    doc_id = str(data.get("doc_id") or ("doc_%d" % int(time.time() * 1000)))
    title = str(data.get("title") or doc_id)
    source = str(data.get("source") or "")
    # Whose document this is. Without it every caller saw every document:
    # one project's specification was answering another project's questions,
    # because the field was accepted on insert and thrown away.
    owner = str(data.get("owner") or "")

    pieces = _chunk(text)
    rows = []
    embedded = 0
    for seq, piece in enumerate(pieces):
        vec = _embed(piece)
        if vec is not None:
            embedded += 1
        rows.append((doc_id, seq, piece, json.dumps(vec) if vec else None))

    with _write_lock, _connect() as conn:
        conn.execute("DELETE FROM chunks WHERE doc_id = ?", (doc_id,))
        conn.execute(
            "INSERT OR REPLACE INTO documents (doc_id, title, source, owner, created_at) "
            "VALUES (?, ?, ?, ?, ?)",
            (doc_id, title, source, owner, int(time.time())),
        )
        conn.executemany(
            "INSERT INTO chunks (doc_id, seq, text, embedding) VALUES (?, ?, ?, ?)", rows
        )

    return {"result": "document indexed", "doc_id": doc_id, "chunks": len(rows),
            "embedded": embedded}


def _do_query(query, limit, owner=""):
    """Chunks visible to this caller.

    A caller that names an owner sees that owner's documents and the ones
    with no owner; it never sees another owner's. Documents predating the
    column have no owner and stay visible, which is what they were before.
    A caller that names none sees everything, so maintenance and the older
    callers keep working.
    """
    with _connect() as conn:
        if owner:
            rows = conn.execute(
                "SELECT c.id, c.doc_id, c.seq, c.text, c.embedding, d.title, d.source "
                "FROM chunks c LEFT JOIN documents d ON d.doc_id = c.doc_id "
                "WHERE d.owner = ? OR d.owner IS NULL OR d.owner = ''",
                (owner,),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT c.id, c.doc_id, c.seq, c.text, c.embedding, d.title, d.source "
                "FROM chunks c LEFT JOIN documents d ON d.doc_id = c.doc_id"
            ).fetchall()

    if not rows:
        return {"response": "", "references": [], "count": 0}

    qvec = _embed(query) if query.strip() else None
    scored = []
    for r in rows:
        score = None
        if qvec is not None and r["embedding"]:
            try:
                score = _cosine(qvec, json.loads(r["embedding"]))
            except ValueError:
                score = None
        if score is None:
            score = _keyword_score(query, r["text"]) if query.strip() else 0.0
        scored.append((score, r))

    scored.sort(key=lambda t: t[0], reverse=True)
    top = [(s, r) for s, r in scored[:limit] if s > 0]
    if not top:
        return {"response": "", "references": [], "count": 0}

    response = "\n\n".join(
        "[%s] %s" % (r["title"] or r["doc_id"], r["text"]) for _s, r in top
    )
    references = [
        {"doc_id": r["doc_id"], "title": r["title"], "source": r["source"],
         "chunk": r["seq"], "score": round(float(s), 4)}
        for s, r in top
    ]
    return {"response": response, "references": references, "count": len(top)}


@app.post("/api/query")
def query(q: str = "", data: dict = None):
    """The parameter is `q` (query string), matching what
    routing_manager:lightrag_query/2 already sends. A JSON body with
    {"query"|"q"} is accepted too, so either calling style works."""
    text = q
    limit = DEFAULT_LIMIT
    if isinstance(data, dict):
        text = text or str(data.get("query") or data.get("q") or "")
        limit = int(data.get("limit") or DEFAULT_LIMIT)
        owner = str(data.get("owner") or "")
    else:
        owner = ""
    return _do_query(text, limit, owner)


@app.post("/api/documents/delete")
def delete_document(data: dict):
    """Body: {doc_id}. Deletes the document and its chunks: how the agent
    simulation removes its test document, and for maintenance."""
    doc_id = str(data.get("doc_id") or "")
    source = str(data.get("source") or "")
    owner = str(data.get("owner") or "")
    # By source: what a re-seed needs. Adding a changed document over the top
    # of the old one leaves the superseded text in the store, competing with
    # the correction and sometimes winning.
    if not doc_id and source:
        with _write_lock, _connect() as conn:
            ids = [r["doc_id"] for r in conn.execute(
                "SELECT doc_id FROM documents WHERE source = ? AND (owner = ? OR ? = '')",
                (source, owner, owner))]
            for one in ids:
                conn.execute("DELETE FROM chunks WHERE doc_id = ?", (one,))
                conn.execute("DELETE FROM documents WHERE doc_id = ?", (one,))
        return {"deleted": len(ids), "source": source, "owner": owner}
    if not doc_id:
        return {"error": "doc_id or source is required", "deleted": 0}
    with _connect() as conn:
        chunks = conn.execute("DELETE FROM chunks WHERE doc_id = ?", (doc_id,)).rowcount
        docs = conn.execute("DELETE FROM documents WHERE doc_id = ?", (doc_id,)).rowcount
    return {"deleted": docs, "chunks": chunks, "doc_id": doc_id}


@app.get("/api/documents/list")
def list_documents(limit: int = 50):
    with _connect() as conn:
        rows = conn.execute(
            "SELECT d.doc_id, d.title, d.source, d.created_at, "
            "(SELECT COUNT(*) FROM chunks c WHERE c.doc_id = d.doc_id) AS chunks "
            "FROM documents d ORDER BY d.created_at DESC LIMIT ?",
            (limit,),
        ).fetchall()
    return {"documents": [dict(r) for r in rows], "count": len(rows)}


@app.get("/api/documents/stats")
def stats():
    with _connect() as conn:
        docs = conn.execute("SELECT COUNT(*) AS n FROM documents").fetchone()["n"]
        chunks = conn.execute("SELECT COUNT(*) AS n FROM chunks").fetchone()["n"]
        embedded = conn.execute(
            "SELECT COUNT(*) AS n FROM chunks WHERE embedding IS NOT NULL"
        ).fetchone()["n"]
    return {"documents": docs, "chunks": chunks, "embedded": embedded,
            "keyword_only": chunks - embedded}


_init_db()

if __name__ == "__main__":
    run(app, host="0.0.0.0", port=int(os.environ.get("LIGHTRAG_PORT", 9104)))
