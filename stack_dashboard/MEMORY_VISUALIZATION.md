# Stack Dashboard — Memory Backend Visualization

## Overview

The Stack Dashboard now includes **six memory visualization tabs** providing interactive views of your memory backends:

1. **📊 Overview** — Service status & control (original dashboard)
2. **🏗️ Codebase** — Code structure graph from codebase-memory-mcp
3. **🕸️ Graphiti** — Knowledge graph from FalkorDB (Graphiti)
4. **💭 Letta** — Agent conversations from Letta
5. **🌟 LightRAG** — Semantic knowledge graph from LightRAG
6. **🧠 Mem0** — Multi-user semantic memories from Mem0

## Architecture

```
Browser (http://localhost:8080)
    ↓
Stack Dashboard (Tab-based UI)
    ├─ Overview Tab
    │   ├─ vLLM Proxy Status
    │   ├─ Memory Proxy Status
    │   └─ Pearl Router Status
    │
    ├─ Codebase Tab
    │   └─ GET /api/memory/codebase → Fetch from hybrid_memory_proxy → codebase-memory-mcp
    │       └─ Render graph with vis.js (nodes, edges, physics layout)
    │
    ├─ Graphiti Tab
    │   └─ GET /api/memory/graphiti → Fetch from hybrid_memory_proxy → graphiti/FalkorDB
    │       └─ Render knowledge graph (entities, relationships)
    │
    ├─ Letta Tab
    │   └─ GET /api/memory/letta → Fetch from hybrid_memory_proxy → Letta
    │       └─ Render table (conversations, messages, metadata)
    │
    ├─ LightRAG Tab
    │   └─ GET /api/memory/lightrag → Fetch from hybrid_memory_proxy → LightRAG
    │       └─ Render semantic graph (concepts, relationships, importance)
    │
    └─ Mem0 Tab
        └─ GET /api/memory/mem0 → Fetch from hybrid_memory_proxy → Mem0
            └─ Render table (memories, users, sessions, metadata)
```

## Visualization Capabilities

### Graph-Based Backends (Codebase, Graphiti, LightRAG)

**What They Show:**
- **Nodes** — Entities, concepts, code modules, classes, functions
- **Edges** — Relationships, dependencies, semantic connections
- **Layout** — Physics-based (forces push nodes apart, springs pull connected nodes together)
- **Interaction** — Zoom, pan, drag nodes, hover for details

**Controls:**
- **Load Graph** — Fetch data and render visualization
- **Reset View** — Clear the graph and return to info box
- **Export Data** — Download graph nodes & edges as JSON

**Technologies:**
- vis.js library (loaded from CDN)
- Physics simulation for organic layout
- Color-coded nodes and edges
- Interactive tooltips on hover

### Table-Based Backends (Letta, Mem0)

**What They Show:**
- Structured data: messages, conversations, user profiles, session history
- Tabular format (easy to scan and filter mentally)
- Metadata and timestamps
- User/session information

**Controls:**
- **Load Conversations/Memories** — Fetch data and render table
- **Clear View** — Hide the table
- **Export Data** — Download as JSON

## API Endpoints

All memory data flows through the hybrid_memory_proxy, which routes to each backend:

```erlang
GET /api/memory/codebase   → /memory/codebase/graph → codebase-memory-mcp
GET /api/memory/graphiti   → /memory/graphiti/nodes → Graphiti
GET /api/memory/letta      → /memory/letta/conversations → Letta
GET /api/memory/lightrag   → /memory/lightrag/graph → LightRAG
GET /api/memory/mem0       → /memory/mem0/memories → Mem0
```

**Response Format (Graphs):**
```json
{
  "nodes": [
    {"id": "node1", "label": "Name", "color": "#00d4ff", "description": "..."},
    {"id": "node2", "label": "Another", "color": "#00ffff"}
  ],
  "edges": [
    {"from": "node1", "to": "node2", "label": "relates_to", "color": "rgba(...)"},
    {"from": "node2", "to": "node1", "label": "derived_from"}
  ]
}
```

**Response Format (Tables):**
```json
[
  {"id": "conv1", "user": "agent_1", "created": "2026-08-09T10:30:00Z", "messages": 5},
  {"id": "conv2", "user": "agent_2", "created": "2026-08-09T10:35:00Z", "messages": 3}
]
```

## Use Cases

### 🏗️ Code Structure Analysis (Codebase Tab)

**Inspect:**
- Module dependencies
- Function call hierarchies
- File organization
- Import relationships

**Why useful:**
- Understand codebase layout without reading code
- Identify highly-connected modules (refactoring candidates)
- Find circular dependencies
- Visualize architecture decisions

### 🕸️ Knowledge Graph Navigation (Graphiti Tab)

**Inspect:**
- Entity relationships
- Knowledge base structure
- Concept clustering
- Semantic connections

**Why useful:**
- Identify important entities (highly connected)
- Discover related concepts
- Find knowledge gaps
- Explore cross-domain relationships

### 💭 Conversation History (Letta Tab)

**Inspect:**
- Agent memory timeline
- Message exchange patterns
- User interactions
- Memory updates over time

**Why useful:**
- Debug agent behavior
- Understand conversation context
- Track user journey
- Verify memory consistency

### 🌟 Semantic Graph (LightRAG Tab)

**Inspect:**
- Important concepts (by connection count)
- Concept relationships
- Knowledge structure
- Semantic hierarchy

**Why useful:**
- Identify key concepts in documents
- Find semantic relationships
- Understand document structure
- Support RAG queries

### 🧠 Multi-User Memory (Mem0 Tab)

**Inspect:**
- User profiles and histories
- Session-specific memories
- Cross-session learning
- Memory persistence

**Why useful:**
- Track multi-user interactions
- Understand memory scope (global vs. session)
- Debug memory recall
- Verify memory persistence

## Customizing Data Retrieval

### Hybrid Memory Proxy Routes

The dashboard fetches memory data via routes defined in `hybrid_memory_proxy`:

```erlang
%% In hybrid_memory_proxy/src/hybrid_memory_proxy_http.erl

handle_memory_route(<<"codebase">>, <<"graph">>, Req) ->
    Result = routing_manager:codebase_search("*"),  % Fetch all codebase nodes
    reply_json(200, Result, Req);

handle_memory_route(<<"graphiti">>, <<"nodes">>, Req) ->
    Result = routing_manager:graphiti_query("MATCH (n) RETURN n LIMIT 100"),
    reply_json(200, Result, Req);

handle_memory_route(<<"letta">>, <<"conversations">>, Req) ->
    Result = routing_manager:letta_search_memory("*", "*"),
    reply_json(200, Result, Req);

%% ... and so on
```

### Adding New Visualization Endpoints

1. **Add route in `stack_dashboard_http.erl`:**
   ```erlang
   dispatch_routes() ->
       [{'_', [
           {"/api/memory/custom", ?MODULE, memory_custom}
       ]}].
   ```

2. **Add handler:**
   ```erlang
   handle_memory_data("custom_url", Req) ->
       Url = get_backend_url(hybrid_memory_proxy) ++ "/memory/custom/data",
       fetch_and_reply(Url, Req).
   ```

3. **Add tab in dashboard HTML:**
   ```html
   <button class="tab-button" onclick="showTab('custom')">Custom</button>
   <div class="tab-content" id="custom">...</div>
   ```

4. **Add load/render logic in JavaScript:**
   ```javascript
   function loadGraph('custom') {
       // Fetch and render
   }
   ```

## Performance Considerations

### Large Graphs

If your graph has >1000 nodes:

1. **Limit result set:**
   ```bash
   # In hybrid_memory_proxy, paginate results
   GET /api/memory/graphiti?limit=500&offset=0
   ```

2. **Disable physics simulation:**
   ```javascript
   options.physics = { enabled: false }
   ```

3. **Export and analyze separately:**
   ```bash
   # Download JSON and process with GraphQL, Cypher, or custom tools
   curl http://localhost:8080/api/memory/lightrag > lightrag-graph.json
   ```

### Network Latency

All requests go through:
```
Browser → Stack Dashboard (8080)
          → Hybrid Memory Proxy (9000)
          → Backend Service (8001, 8003, 8734, 9621, 7777, etc.)
```

Total latency: Network + Proxy + Backend lookup + Data serialization

**Optimize:**
- Local deployment (Docker) — minimal network latency
- Increase HTTP timeouts if backends are slow
- Cache results client-side in browser localStorage

## Troubleshooting

### "Service Unavailable" on Tab Load

```bash
# 1. Check if hybrid_memory_proxy is healthy
curl http://localhost:9000/health

# 2. Check if backend service is reachable
curl http://localhost:8734/health  # Letta example

# 3. View hybrid_memory_proxy logs
docker logs hybrid-memory-proxy

# 4. Verify endpoints exist
curl http://localhost:9000/memory/letta/conversations
```

### Graph Won't Render

```bash
# 1. Check browser console (F12 Developer Tools)
# Look for JavaScript errors

# 2. Verify data format
# Graph data must have "nodes" and "edges" arrays

# 3. Test vis.js library load
# Open Console tab: typeof vis === 'object' should be true
```

### Data Looks Stale

```bash
# 1. Click "Load Graph" again to refresh
# 2. Check backend service's own TTL/cache
#    (some backends cache results for performance)
# 3. Clear browser cache
```

## Configuration

### Dashboard Environment

Set via docker-compose or environment variables:

```bash
# URLs for backend services (defaults shown)
VLLM_PROXY_URL=http://vllm-proxy:8002
HYBRID_MEMORY_PROXY_URL=http://hybrid-memory-proxy:9000
PEARL_ERL_URL=http://pearl-erl:8500
```

### Memory Backend URLs

Configured in `hybrid_memory_proxy/config/sys.config`:

```erlang
{hybrid_memory_proxy, [
    {mem0_url, "http://mem0:8888"},
    {letta_url, "http://letta:8734"},
    {lightrag_url, "http://lightrag:9621"},
    {graphiti_url, "http://graphiti:8003"},
    {codebase_memory_url, "http://codebase-memory:7777"}
]}
```

Change these to point to your actual services, then reload config:

```bash
curl -X POST http://localhost:9000/admin/reload
```

## Browser Compatibility

**Tested and Supported:**
- Chrome 90+
- Firefox 88+
- Safari 14+
- Edge 90+

**Required:**
- JavaScript enabled
- Modern ES6+ support
- Fetch API support
- localStorage support (for client-side caching)

## Features Summary

| Feature | Codebase | Graphiti | Letta | LightRAG | Mem0 |
|---------|----------|----------|-------|----------|------|
| Graph Visualization | ✅ | ✅ | ❌ | ✅ | ❌ |
| Table View | ❌ | ❌ | ✅ | ❌ | ✅ |
| Interactive Layout | ✅ | ✅ | ✅ | ✅ | ✅ |
| Export JSON | ✅ | ✅ | ✅ | ✅ | ✅ |
| Zoom/Pan | ✅ | ✅ | ✅ | ✅ | ✅ |
| Physics Simulation | ✅ | ✅ | N/A | ✅ | N/A |
| Search | ❌ | ❌ | ✅ | ❌ | ✅ |
| Filtering | ❌ | ❌ | ✅ | ❌ | ✅ |

## Advanced: Custom Visualizations

Want to add a different visualization (e.g., timeline, heatmap, 3D)?

1. **Fetch data via `/api/memory/*`**
2. **Use any visualization library:**
   - D3.js (powerful, complex)
   - Chart.js (simple charts)
   - Plotly (interactive plots)
   - Cytoscape (specialized for graphs)
3. **Add to dashboard tab:**
   ```html
   <div class="tab-content" id="custom">
       <div id="custom-viz" style="height: 600px;"></div>
   </div>
   ```
4. **Render with JavaScript:**
   ```javascript
   function renderCustom(data) {
       // Initialize library and render
   }
   ```

## Future Enhancements

- **Real-time updates** — WebSocket push instead of polling
- **Search & filter** — Full-text search across memory backends
- **Drill-down** — Click nodes to expand details
- **Comparison view** — Side-by-side graph comparison
- **Time-based animation** — Show graph evolution over time
- **Statistics panel** — Centrality, clustering, importance scores
- **Export formats** — Cypher (Neo4j), GraphML, GeoJSON
- **Collaborative annotations** — Add notes and tags to nodes
- **Multi-user sync** — Real-time collaboration on graph exploration

---

## Quick Start

1. **Open dashboard:** http://localhost:8080
2. **Click "Overview" tab** — Check service status
3. **Click memory backend tab** (e.g., "Graphiti")
4. **Click "Load Graph"** — Fetch and visualize
5. **Zoom/pan** — Explore the graph
6. **Export** — Download as JSON for analysis

Enjoy exploring your memory backends! 🎉
