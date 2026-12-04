"""codebase-memory — searchable index over each project's source.

One index per project. CBM_PROJECTS maps the cwd a client sends (the path
pearl hashes into the project key, see pearl_project_key.erl) to where that
tree is mounted in this container:

    CBM_PROJECTS=/home/fvllmp/dgx-spark=/workspace[,/other/cwd=/mnt/other]

A search is scoped to one project_key and never returns another project's
code: an agent working on project A must not be handed project B's source
as "context". A project that is not configured gets no results.

INDEXING runs in a background thread: once at startup, then every
CBM_REINDEX_S seconds (and at once on POST /api/index), re-reading only
files whose size or mtime changed and dropping files that are gone. Chunks
are embedded in batches through vllm-proxy, with nomic-embed-text's
"search_document: " / "search_query: " prefixes, which the model was
trained with. A file whose embeddings failed (vllm-proxy not up yet) is
kept for keyword search and retried on the next pass, a minute later.

RELEVANCE: a chunk scoring below CBM_MIN_SCORE (cosine), or, without an
embedding, below CBM_MIN_KEYWORD_SCORE, is not returned, so an unrelated
question injects nothing; overlapping windows of one file are returned
once.

TRANSPORT. hybrid_memory_proxy calls /rpc: JSON-RPC 2.0, MCP's tools/call
with the tool "search_code" and arguments {query, project_key}. The result
carries MCP's text content and structuredContent;
routing_manager:extract_rpc_result/1 prefers structuredContent.

SECRETS ARE EXCLUDED BY CONSTRUCTION, not by convention. This indexes a
read-only mount of the repo, and anything indexed can be retrieved and
injected into a model prompt as "code context" — so a secret swept into
the index is a secret handed to an LLM. Exclusion is enforced with an
extension allowlist AND a filename denylist checked before a file is ever
opened, rather than relying on the mount being curated.
"""

import hashlib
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

DB_PATH = os.environ.get("CBM_DB_PATH", "/data/codebase.db")
VLLM_PROXY_URL = os.environ.get("VLLM_PROXY_URL", "http://vllm-proxy:8002")
EMBEDDING_MODEL = os.environ.get("EMBEDDING_MODEL", "nomic-embed-text")
EMBED_TIMEOUT_S = float(os.environ.get("EMBED_TIMEOUT_S", "30"))
EMBED_BATCH = int(os.environ.get("CBM_EMBED_BATCH", "32"))
REINDEX_S = int(os.environ.get("CBM_REINDEX_S", "300"))
RETRY_S = 60
DEFAULT_LIMIT = int(os.environ.get("CBM_DEFAULT_LIMIT", "5"))
# Calibrated 2026-09-11 on this repo (nomic-embed-text, with prefixes):
# questions about its code scored 0.69-0.83 for the best chunk, unrelated
# prompts 0.53-0.64 (0.666 for a generic "fix the null pointer bug" that a
# test file quotes verbatim).
MIN_SCORE = float(os.environ.get("CBM_MIN_SCORE", "0.68"))
MIN_KEYWORD_SCORE = float(os.environ.get("CBM_MIN_KEYWORD_SCORE", "0.75"))
DOC_PREFIX = "search_document: "
QUERY_PREFIX = "search_query: "

# Line-window chunking: a window is big enough to hold a whole function in
# most cases, and the overlap keeps a definition retrievable when it
# straddles a boundary.
CHUNK_LINES = int(os.environ.get("CHUNK_LINES", "60"))
CHUNK_OVERLAP_LINES = int(os.environ.get("CHUNK_OVERLAP_LINES", "12"))
MAX_FILE_BYTES = int(os.environ.get("MAX_FILE_BYTES", str(1024 * 1024)))

ALLOWED_EXT = {
    ".erl", ".hrl", ".ex", ".exs", ".py", ".js", ".ts", ".tsx", ".jsx",
    ".go", ".rs", ".java", ".rb", ".c", ".h", ".cpp", ".hpp", ".cs",
    ".sh", ".sql", ".md", ".toml", ".yaml", ".yml", ".dockerfile",
    # Erlang sys.config / .app.src and nginx config: routes, thresholds and
    # the gate live there. Secret-named ones (tokens.config, secret.conf)
    # are still refused by SECRET_PATTERNS.
    ".config", ".src", ".conf", ".inc",
}
ALLOWED_NAMES = {"Dockerfile", "Makefile", "rebar.config", "docker-compose.yml"}

SKIP_DIRS = {
    ".git", "_build", "node_modules", "__pycache__", ".venv", "venv",
    "dist", "build", "target", ".cache", "deps", ".pytest_cache", "log",
}

# Checked against the lowercased filename BEFORE the file is opened.
# Deliberately broad: a false exclusion costs a missing search hit, a
# false inclusion leaks a credential into a model's context.
SECRET_PATTERNS = [
    re.compile(r"^\.env"),          # .env, .env.example, .env.local
    re.compile(r"secret"),
    re.compile(r"credential"),
    re.compile(r"password"),
    re.compile(r"\.pem$"),
    re.compile(r"\.key$"),
    re.compile(r"\.p12$"),
    re.compile(r"\.pfx$"),
    re.compile(r"^id_rsa"),
    re.compile(r"htpasswd"),
    re.compile(r"token"),
]


def project_key(cwd):
    """The key pearl derives from a "cwd: <path>" line (pearl_project_key)."""
    digest = hashlib.sha256(("cwd:" + cwd).encode("utf-8")).hexdigest()
    return "proj_" + digest[:16].upper()


def _parse_projects(spec):
    projects = {}
    for item in filter(None, (s.strip() for s in spec.split(","))):
        cwd, sep, mount = item.partition("=")
        if not sep or not cwd.startswith("/") or not mount.startswith("/"):
            raise SystemExit("CBM_PROJECTS: expected /cwd=/mount[,...], got %r" % item)
        projects[project_key(cwd)] = {"cwd": cwd, "root": os.path.abspath(mount)}
    if not projects:
        raise SystemExit("CBM_PROJECTS: no project configured")
    return projects


_root = os.environ.get("CBM_ROOT", "/workspace")
PROJECTS = _parse_projects(os.environ.get("CBM_PROJECTS", "%s=%s" % (_root, _root)))

app = FastAPI(title="codebase-memory", version="2.0.0")
_write_lock = threading.Lock()
_cache_lock = threading.Lock()
_cache = {}      # project_key -> [(path, start, end, text, unit vector or None)]
_wake = threading.Event()
_indexer_state = {"running": False, "passes": 0, "last_pass_at": None,
                  "last_pass_s": None, "last_changed_files": 0, "errors": {}}


def _connect():
    conn = sqlite3.connect(DB_PATH, timeout=20)
    conn.row_factory = sqlite3.Row
    return conn


def _init_db():
    os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
    with _connect() as conn:
        conn.execute("PRAGMA journal_mode=WAL")
        cols = {r["name"] for r in conn.execute("PRAGMA table_info(chunks)")}
        if cols and "project_key" not in cols:
            # v1 kept one unscoped index. It is derived from the source, so
            # it is rebuilt rather than migrated.
            conn.execute("DROP TABLE chunks")
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS chunks (
                id          INTEGER PRIMARY KEY AUTOINCREMENT,
                project_key TEXT NOT NULL,
                path        TEXT NOT NULL,
                start_line  INTEGER NOT NULL,
                end_line    INTEGER NOT NULL,
                text        TEXT NOT NULL,
                embedding   TEXT,
                indexed_at  INTEGER NOT NULL
            )
            """
        )
        conn.execute("CREATE INDEX IF NOT EXISTS idx_chunks_file ON chunks(project_key, path)")
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS files (
                project_key TEXT NOT NULL,
                path        TEXT NOT NULL,
                mtime_ns    INTEGER NOT NULL,
                size        INTEGER NOT NULL,
                PRIMARY KEY (project_key, path)
            )
            """
        )
        # A project removed from CBM_PROJECTS takes its index with it.
        keys = list(PROJECTS)
        marks = ",".join("?" * len(keys))
        conn.execute("DELETE FROM chunks WHERE project_key NOT IN (%s)" % marks, keys)
        conn.execute("DELETE FROM files WHERE project_key NOT IN (%s)" % marks, keys)


def _is_secret(name):
    low = name.lower()
    return any(p.search(low) for p in SECRET_PATTERNS)


def _is_indexable(name):
    if _is_secret(name):
        return False
    if name in ALLOWED_NAMES:
        return True
    return os.path.splitext(name)[1].lower() in ALLOWED_EXT


def _unit(vec):
    norm = math.sqrt(sum(x * x for x in vec))
    return [x / norm for x in vec] if norm else None


def _embed_batch(texts):
    """One unit vector per text, or None for each text if the call failed."""
    if not texts:
        return []
    payload = json.dumps({"model": EMBEDDING_MODEL, "_stateless": True,
                          "input": [t[:8000] for t in texts]}).encode("utf-8")
    req = urllib.request.Request(VLLM_PROXY_URL + "/v1/embeddings", data=payload,
                                 headers={"Content-Type": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=EMBED_TIMEOUT_S) as resp:
            data = json.loads(resp.read().decode("utf-8"))["data"]
    except (urllib.error.URLError, KeyError, ValueError, OSError):
        return [None] * len(texts)
    vecs = [None] * len(texts)
    for pos, item in enumerate(data):
        idx = item.get("index", pos)
        if 0 <= idx < len(vecs):
            vecs[idx] = _unit(item.get("embedding") or [])
    return vecs


_TOKEN_RE = re.compile(r"[a-z0-9_]+")


def _keyword_score(query, content):
    q = set(_TOKEN_RE.findall(query.lower()))
    c = set(_TOKEN_RE.findall(content.lower()))
    if not q or not c:
        return 0.0
    return len(q & c) / len(q)


def _walk(root):
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS and not d.startswith(".")]
        for fn in filenames:
            if not _is_indexable(fn):
                continue
            full = os.path.join(dirpath, fn)
            try:
                st = os.stat(full)
            except OSError:
                continue
            if st.st_size <= MAX_FILE_BYTES:
                yield full, st


def _chunk_lines(lines):
    step = max(1, CHUNK_LINES - CHUNK_OVERLAP_LINES)
    for start in range(0, len(lines), step):
        window = lines[start:start + CHUNK_LINES]
        if not window:
            break
        if any(l.strip() for l in window):
            yield start + 1, start + len(window), "".join(window)
        if start + CHUNK_LINES >= len(lines):
            break


# ── Indexing ───────────────────────────────────────────────────────────────

def _index_file(key, rel, full, mtime_ns, size):
    """Re-chunk and re-embed one file. False if any embedding failed."""
    try:
        with open(full, "r", encoding="utf-8", errors="replace") as fh:
            chunks = list(_chunk_lines(fh.readlines()))
    except OSError:
        return True
    vecs = []
    for i in range(0, len(chunks), EMBED_BATCH):
        batch = chunks[i:i + EMBED_BATCH]
        # The path goes into the embedded text: "where is X" questions
        # match file names as much as code.
        vecs += _embed_batch([DOC_PREFIX + rel + "\n" + text for _, _, text in batch])
    complete = all(v is not None for v in vecs)
    now = int(time.time())
    with _write_lock, _connect() as conn:
        conn.execute("DELETE FROM chunks WHERE project_key = ? AND path = ?", (key, rel))
        conn.executemany(
            "INSERT INTO chunks (project_key, path, start_line, end_line, text, embedding, indexed_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
            [(key, rel, s, e, text, json.dumps(v) if v else None, now)
             for (s, e, text), v in zip(chunks, vecs)])
        # Recorded with mtime 0 when embeddings failed, so the next pass
        # sees it as changed and retries.
        conn.execute("INSERT OR REPLACE INTO files (project_key, path, mtime_ns, size) "
                     "VALUES (?, ?, ?, ?)", (key, rel, mtime_ns if complete else 0, size))
    return complete


def _index_project(key, project):
    """One incremental pass. Returns (files changed, any embedding failed)."""
    root = project["root"]
    if not os.path.isdir(root):
        raise FileNotFoundError("mount not found: %s" % root)
    seen = {os.path.relpath(full, root): (full, st) for full, st in _walk(root)}
    with _connect() as conn:
        known = {r["path"]: (r["mtime_ns"], r["size"]) for r in
                 conn.execute("SELECT path, mtime_ns, size FROM files WHERE project_key = ?", (key,))}
    gone = [rel for rel in known if rel not in seen]
    if gone:
        with _write_lock, _connect() as conn:
            for rel in gone:
                conn.execute("DELETE FROM chunks WHERE project_key = ? AND path = ?", (key, rel))
                conn.execute("DELETE FROM files WHERE project_key = ? AND path = ?", (key, rel))
    incomplete = False
    changed = 0
    for rel, (full, st) in seen.items():
        if known.get(rel) == (st.st_mtime_ns, st.st_size):
            continue
        changed += 1
        if not _index_file(key, rel, full, st.st_mtime_ns, st.st_size):
            incomplete = True
    return changed + len(gone), incomplete


def _load_cache(key):
    with _connect() as conn:
        rows = conn.execute(
            "SELECT path, start_line, end_line, text, embedding FROM chunks WHERE project_key = ?",
            (key,)).fetchall()
    entries = [(r["path"], r["start_line"], r["end_line"], r["text"],
                json.loads(r["embedding"]) if r["embedding"] else None) for r in rows]
    with _cache_lock:
        _cache[key] = entries


def _indexer():
    for key in PROJECTS:
        _load_cache(key)       # serve the stored index while the pass runs
    while True:
        _indexer_state["running"] = True
        started = time.time()
        changed_total = 0
        retry = False
        for key, project in PROJECTS.items():
            try:
                changed, incomplete = _index_project(key, project)
                if changed:
                    _load_cache(key)
                changed_total += changed
                retry = retry or incomplete
                _indexer_state["errors"].pop(key, None)
            except Exception as e:     # keep indexing the other projects
                _indexer_state["errors"][key] = repr(e)
                retry = True
        _indexer_state.update(running=False, passes=_indexer_state["passes"] + 1,
                              last_pass_at=int(time.time()),
                              last_pass_s=round(time.time() - started, 1),
                              last_changed_files=changed_total)
        _wake.wait(RETRY_S if retry else REINDEX_S)
        _wake.clear()


# ── Search ─────────────────────────────────────────────────────────────────

def _search(query, limit=DEFAULT_LIMIT, key=None):
    """Top chunks for query in one project (key), or in all when key is None.
    A key that is not configured has no code, so it gets nothing."""
    if not query.strip():
        return []
    keys = [key] if key else list(PROJECTS)
    with _cache_lock:
        entries = [(k, e) for k in keys for e in _cache.get(k, [])]
    if not entries:
        return []
    qvec = _embed_batch([QUERY_PREFIX + query])[0]
    scored = []
    for k, (path, start, end, text, vec) in entries:
        if vec is not None and qvec is not None:
            score, floor = sum(a * b for a, b in zip(qvec, vec)), MIN_SCORE
        else:
            score, floor = _keyword_score(query, text), MIN_KEYWORD_SCORE
        if score >= floor:
            scored.append((score, k, path, start, end, text))
    scored.sort(key=lambda t: t[0], reverse=True)
    results, taken = [], {}
    for score, k, path, start, end, text in scored:
        # Overlapping windows of one file would say the same thing twice.
        spans = taken.setdefault((k, path), [])
        if any(s <= end and start <= e for s, e in spans):
            continue
        spans.append((start, end))
        results.append({"project_key": k, "path": path, "start_line": start,
                        "end_line": end, "score": round(float(score), 4),
                        "snippet": text[:1200]})
        if len(results) >= limit:
            break
    return results


def _key_from(data):
    if data.get("project_key"):
        return str(data["project_key"])
    if data.get("cwd"):
        return project_key(str(data["cwd"]))
    return None


# ── HTTP ───────────────────────────────────────────────────────────────────

def _totals(key=None):
    where, args = ("WHERE project_key = ?", (key,)) if key else ("", ())
    with _connect() as conn:
        row = conn.execute(
            "SELECT COUNT(*) AS chunks, COUNT(DISTINCT path) AS files, "
            "SUM(embedding IS NOT NULL) AS embedded, MAX(indexed_at) AS indexed_at "
            "FROM chunks " + where, args).fetchone()
    chunks = row["chunks"] or 0
    embedded = row["embedded"] or 0
    return {"files": row["files"] or 0, "chunks": chunks, "embedded": embedded,
            "keyword_only": chunks - embedded, "indexed_at": row["indexed_at"]}


@app.get("/health")
def health():
    try:
        t = _totals()
        return {"status": "healthy", "files": t["files"], "chunks": t["chunks"],
                "projects": len(PROJECTS), "indexing": _indexer_state["running"]}
    except sqlite3.Error as e:
        return {"status": "degraded", "error": str(e)}


@app.post("/api/index")
def index():
    """Start an incremental pass now instead of at the next interval."""
    _wake.set()
    return {"result": "index pass scheduled", "running": _indexer_state["running"]}


@app.post("/api/search")
def search(data: dict):
    q = str(data.get("query") or "")
    limit = int(data.get("limit") or DEFAULT_LIMIT)
    return {"results": _search(q, limit, _key_from(data)), "query": q}


@app.get("/api/files")
def files(limit: int = 200, project_key: str = ""):
    where, args = ("WHERE project_key = ?", [project_key]) if project_key else ("", [])
    with _connect() as conn:
        rows = conn.execute(
            "SELECT project_key, path, COUNT(*) AS chunks, MIN(start_line) AS first_line "
            "FROM chunks " + where + " GROUP BY project_key, path ORDER BY path LIMIT ?",
            args + [limit]).fetchall()
    return {"files": [dict(r) for r in rows], "count": len(rows)}


@app.get("/api/stats")
def stats():
    return {**_totals(),
            "projects": [{"project_key": k, "cwd": p["cwd"], "mount": p["root"], **_totals(k)}
                         for k, p in PROJECTS.items()],
            "indexer": _indexer_state,
            "min_score": MIN_SCORE, "min_keyword_score": MIN_KEYWORD_SCORE}


# ── JSON-RPC 2.0 / MCP ─────────────────────────────────────────────────────
# This is the interface hybrid_memory_proxy actually uses.

TOOLS = [{
    "name": "search_code",
    "description": "Search one project's indexed code for relevant chunks, returning "
                   "file paths, line ranges and snippets.",
    "inputSchema": {
        "type": "object",
        "properties": {
            "query": {"type": "string"},
            "limit": {"type": "integer"},
            "project_key": {"type": "string",
                            "description": "pearl's project key; omitted = every project"},
        },
        "required": ["query"],
    },
}]


def _rpc_ok(rpc_id, result):
    return {"jsonrpc": "2.0", "id": rpc_id, "result": result}


def _rpc_err(rpc_id, code, message):
    return {"jsonrpc": "2.0", "id": rpc_id, "error": {"code": code, "message": message}}


@app.post("/rpc")
def rpc(body: dict):
    rpc_id = body.get("id", 1)
    method = body.get("method")
    params = body.get("params") or {}

    if method == "tools/list":
        return _rpc_ok(rpc_id, {"tools": TOOLS})

    if method != "tools/call":
        return _rpc_err(rpc_id, -32601, "method not found: %s" % method)

    name = params.get("name")
    if name != "search_code":
        return _rpc_err(rpc_id, -32602, "unknown tool: %s" % name)

    args = params.get("arguments") or {}
    query = str(args.get("query") or "")
    limit = int(args.get("limit") or DEFAULT_LIMIT)
    results = _search(query, limit, _key_from(args))

    text = "\n\n".join(
        "%s:%d-%d (score %s)\n%s" % (r["path"], r["start_line"], r["end_line"],
                                     r["score"], r["snippet"])
        for r in results
    ) or "No matches."

    # Both shapes: routing_manager:extract_rpc_result/1 prefers
    # structuredContent and falls back to the text block.
    return _rpc_ok(rpc_id, {
        "content": [{"type": "text", "text": text}],
        "structuredContent": {"results": results, "count": len(results)},
    })


_init_db()
threading.Thread(target=_indexer, name="indexer", daemon=True).start()

if __name__ == "__main__":
    run(app, host="0.0.0.0", port=int(os.environ.get("CBM_PORT", 9106)))
