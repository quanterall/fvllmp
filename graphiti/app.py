"""graphiti — entity/relationship knowledge graph over FalkorDB.

Replaces the original stub, whose POST /api/query(query) returned a fixed
{"result": "query executed"} and stored nothing.

SCOPE, versus the other real backends:
  - mem0        — durable facts about one user, retrieved by similarity.
  - letta       — episodic conversation history for one user.
  - lightrag    — passages from ingested documents.
  - task_memory — how a class of task was solved.
  - graphiti (here) — the STRUCTURE between things: which entities exist
                  and how they relate. The question it answers is "what is
                  connected to X, and how", which none of the others can:
                  they all return text ranked by similarity, with no notion
                  of a relationship you can traverse.

This is why it is backed by a real graph database rather than another
sqlite similarity table — the value is the traversal, not the text.
FalkorDB stores the triples and Cypher walks them.

EXTRACTION. Turning prose into (subject, relation, object) needs
judgement, so it goes to the LLM through vllm_proxy's stateless path —
the same mechanism pearl_classifier and the embedders use, keeping GPU
work behind one scheduler. When that call fails or returns nothing
usable, a conservative regex fallback catches the most common explicit
patterns rather than dropping the write entirely. Extraction quality
degrades; storage never breaks.
"""

import json
import os
import re
import time
import urllib.error
import urllib.request

import redis
from fastapi import FastAPI
from uvicorn import run

FALKORDB_HOST = os.environ.get("FALKORDB_HOST", "falkordb")
FALKORDB_PORT = int(os.environ.get("FALKORDB_PORT", "6379"))
GRAPH_NAME = os.environ.get("GRAPH_NAME", "graphiti")
VLLM_PROXY_URL = os.environ.get("VLLM_PROXY_URL", "http://vllm-proxy:8002")
EXTRACT_MODEL = os.environ.get("EXTRACT_MODEL", "Qwen3-Coder-Next")
EXTRACT_TIMEOUT_S = float(os.environ.get("EXTRACT_TIMEOUT_S", "30"))
DEFAULT_LIMIT = 15

app = FastAPI(title="graphiti", version="1.0.0")
_r = redis.Redis(host=FALKORDB_HOST, port=FALKORDB_PORT, decode_responses=True)


def _q(value):
    """Escape a value for inline use in a Cypher string literal.

    FalkorDB's GRAPH.QUERY takes the query as one string, so every value
    is interpolated. Backslash must be escaped before the quote, or the
    escape character introduced for the quote gets re-escaped itself.
    """
    return str(value).replace("\\", "\\\\").replace("'", "\\'")


def _graph_query(cypher):
    return _r.execute_command("GRAPH.QUERY", GRAPH_NAME, cypher)


def _llm_extract(text):
    """Ask the model for triples. Returns [] on any failure."""
    prompt = (
        "Extract factual relationships from the text as JSON. Reply with ONLY a "
        "JSON array, no prose. Each element: "
        '{"subject": "...", "relation": "...", "object": "..."}. '
        "Use SCREAMING_SNAKE_CASE for relation. Extract only relationships stated "
        "in the text; if there are none, reply [].\n\nTEXT:\n" + text[:4000]
    )
    payload = json.dumps({
        "model": EXTRACT_MODEL,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": 600,
        "_stateless": True,
    }).encode("utf-8")
    req = urllib.request.Request(
        VLLM_PROXY_URL + "/v1/chat/completions",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=EXTRACT_TIMEOUT_S) as resp:
            body = json.loads(resp.read().decode("utf-8"))
        content = body["choices"][0]["message"]["content"]
    except (urllib.error.URLError, KeyError, IndexError, ValueError, OSError):
        return []

    # The model often wraps JSON in prose or fences despite instructions —
    # take the outermost array rather than assuming a clean payload.
    start, end = content.find("["), content.rfind("]")
    if start == -1 or end == -1 or end <= start:
        return []
    try:
        parsed = json.loads(content[start:end + 1])
    except ValueError:
        return []

    triples = []
    for t in parsed if isinstance(parsed, list) else []:
        if not isinstance(t, dict):
            continue
        s, rel, o = t.get("subject"), t.get("relation"), t.get("object")
        if all(isinstance(x, str) and x.strip() for x in (s, rel, o)):
            triples.append((s.strip()[:200],
                            re.sub(r"[^A-Za-z0-9_]", "_", rel.strip())[:60].upper(),
                            o.strip()[:200]))
    return triples


_FALLBACK_RE = re.compile(
    r"\b([A-Z][\w.-]{2,40})\s+(depends on|uses|owns|calls|requires|replaces|"
    r"belongs to|runs on|connects to)\s+([A-Za-z][\w.-]{2,40})",
    re.I,
)


def _fallback_extract(text):
    out = []
    for m in _FALLBACK_RE.finditer(text):
        s, rel, o = m.group(1), m.group(2), m.group(3)
        out.append((s[:200], re.sub(r"\s+", "_", rel).upper()[:60], o[:200]))
    return out


@app.get("/health")
def health():
    try:
        _r.ping()
        try:
            res = _graph_query("MATCH (n) RETURN count(n)")
            nodes = int(res[1][0][0]) if len(res) > 1 and res[1] else 0
        except redis.ResponseError:
            nodes = 0  # graph not created until the first write
        return {"status": "healthy", "graph": GRAPH_NAME, "nodes": nodes}
    except redis.RedisError as e:
        return {"status": "degraded", "error": str(e)}


@app.post("/api/memory/add")
def add_memory(data: dict):
    """Body: {user_id?, messages|content: [{role, content}] | text}"""
    messages = data.get("messages") or data.get("content") or data.get("text") or []
    if isinstance(messages, str):
        text = messages
    elif isinstance(messages, dict):
        text = str(messages.get("content") or "")
    else:
        text = "\n".join(
            str(m.get("content") or "") for m in messages if isinstance(m, dict)
        )
    if not text.strip():
        return {"result": "query executed", "triples": 0}

    triples = _llm_extract(text)
    used_fallback = False
    if not triples:
        triples = _fallback_extract(text)
        used_fallback = bool(triples)

    # Entities are shared by name; the relationship records who asserted it,
    # so one writer's data can be deleted without touching anyone else's.
    user_id = str(data.get("user_id") or "default")
    now = int(time.time())
    written = 0
    for s, rel, o in triples:
        try:
            _graph_query(
                "MERGE (a:Entity {name:'%s'}) "
                "MERGE (b:Entity {name:'%s'}) "
                "MERGE (a)-[r:%s]->(b) "
                "SET r.updated_at = %d, r.user_id = '%s'"
                % (_q(s), _q(o), rel, now, _q(user_id))
            )
            written += 1
        except redis.ResponseError:
            # One malformed relation type must not lose the whole batch.
            continue

    return {"result": "query executed", "triples": written,
            "extractor": "fallback" if used_fallback else "llm"}


@app.post("/api/memory/delete")
def delete_memories(data: dict):
    """Body: {user_id}. Deletes the relationships that user_id wrote, then
    every entity left without any relationship. A relationship asserted by
    several writers belongs to whoever wrote it last."""
    user_id = str(data.get("user_id") or "")
    if not user_id:
        return {"error": "user_id is required", "deleted": 0}
    try:
        n = _graph_query("MATCH ()-[r]->() WHERE r.user_id = '%s' RETURN count(r)"
                         % _q(user_id))
        deleted = int(n[1][0][0]) if len(n) > 1 and n[1] else 0
        _graph_query("MATCH ()-[r]->() WHERE r.user_id = '%s' DELETE r" % _q(user_id))
        _graph_query("MATCH (n:Entity) OPTIONAL MATCH (n)-[r]-() "
                     "WITH n, count(r) AS c WHERE c = 0 DELETE n")
    except redis.ResponseError as e:
        return {"error": str(e), "deleted": 0}
    return {"deleted": deleted, "user_id": user_id}


@app.post("/api/query")
def query(query: str = "", data: dict = None):
    """Entity-centric lookup. The parameter is `query` (query string),
    which is what routing_manager:graphiti_search/3 already sends.

    Matches entities by substring, then returns their immediate
    neighbourhood — the relationships are the answer, so they come back
    both as structured triples and as readable lines under "context".
    """
    text = query
    if isinstance(data, dict):
        text = text or str(data.get("query") or "")
    limit = DEFAULT_LIMIT

    terms = [t for t in re.findall(r"[A-Za-z0-9_.-]{3,}", text or "")][:8]
    if not terms:
        return {"context": "", "triples": [], "count": 0}

    conds = " OR ".join(
        "toLower(a.name) CONTAINS '%s' OR toLower(b.name) CONTAINS '%s'"
        % (_q(t.lower()), _q(t.lower())) for t in terms
    )
    try:
        res = _graph_query(
            "MATCH (a:Entity)-[r]->(b:Entity) WHERE %s "
            "RETURN a.name, type(r), b.name LIMIT %d" % (conds, limit)
        )
    except redis.ResponseError:
        return {"context": "", "triples": [], "count": 0}

    rows = res[1] if len(res) > 1 else []
    triples = [{"subject": r[0], "relation": r[1], "object": r[2]}
               for r in rows if isinstance(r, list) and len(r) >= 3]
    if not triples:
        return {"context": "", "triples": [], "count": 0}

    context = "\n".join(
        "%s -[%s]-> %s" % (t["subject"], t["relation"], t["object"]) for t in triples
    )
    return {"context": context, "triples": triples, "count": len(triples)}


@app.get("/api/graph")
def graph(limit: int = 100):
    """Whole-graph dump for the dashboard."""
    try:
        res = _graph_query(
            "MATCH (a:Entity)-[r]->(b:Entity) RETURN a.name, type(r), b.name LIMIT %d"
            % limit
        )
    except redis.ResponseError:
        return {"nodes": [], "edges": [], "count": 0}
    rows = res[1] if len(res) > 1 else []
    edges, nodes = [], set()
    for r in rows:
        if isinstance(r, list) and len(r) >= 3:
            edges.append({"source": r[0], "relation": r[1], "target": r[2]})
            nodes.add(r[0])
            nodes.add(r[2])
    return {"nodes": sorted(nodes), "edges": edges, "count": len(edges)}


@app.get("/api/stats")
def stats():
    try:
        n = _graph_query("MATCH (n:Entity) RETURN count(n)")
        e = _graph_query("MATCH ()-[r]->() RETURN count(r)")
        return {"entities": int(n[1][0][0]) if len(n) > 1 and n[1] else 0,
                "relationships": int(e[1][0][0]) if len(e) > 1 and e[1] else 0}
    except redis.ResponseError:
        return {"entities": 0, "relationships": 0}


if __name__ == "__main__":
    run(app, host="0.0.0.0", port=int(os.environ.get("GRAPHITI_PORT", 9105)))
