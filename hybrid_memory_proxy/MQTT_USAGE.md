# Hybrid Memory Proxy - MQTT Integration

## Architecture

```
┌─────────────────┐       MQTT (port 1884)        ┌─────────────────┐
│  Hermes Agent   │  ──────────────────────────►  │  hybrid_memory  │
│  (Mem0 client)  │       subscribe: memory/#     │     Proxy       │
└─────────────────┘                               │  (Erlang)       │
                                                  │ - Connects to   │
┌─────────────────┐       publish: memory/add     │   Mem0 API      │
│  Claude Agent   │  ◄─────────────────────────   │   Graphiti      │
│  (Mem0 client)  │       responses               │   via MQTT      │
└─────────────────┘                               └─────────────────┘
```

## MQTT Topics

| Topic | Direction | Description |
|-------|-----------|-------------|
| `memory/add` | publish | Add memory to both Mem0 and Graphiti |
| `memory/search` | publish | Search Mem0 for memories |
| `memory/hybrid_search` | publish | Hybrid search (Mem0 + Graphiti) |
| `memory/response/#` | subscribe | Response messages |
| `memory/error/#` | subscribe | Error messages |

## Request Format

### Add Memory
```json
{
  "user_id": "agent_user_123",
  "messages": [
    {"role": "user", "content": "Need OTP help"},
    {"role": "assistant", "content": "I can help"}
  ]
}
```

### Search Memory
```json
{
  "user_id": "agent_user_123",
  "query": "What is OTP?",
  "top_k": 5
}
```

### Hybrid Search
```json
{
  "user_id": "agent_user_123",
  "query": "How has project evolved?",
  "top_k": 5
}
```

## Response Format

```json
{
  "request_id": "abc-123",
  "status": "success",
  "results": {...}
}
```

## Hermes Agent Usage

```python
import paho.mqtt.client as mqtt
import json

def add_memory_to_proxy(messages, user_id):
    client = mqtt.Client("hermes_agent")
    client.connect("localhost", 1884)
    
    payload = json.dumps({
        "user_id": user_id,
        "messages": messages
    })
    
    client.publish("memory/add", payload)
    client.disconnect()

def search_memory(query, user_id):
    client = mqtt.Client("hermes_agent")
    client.connect("localhost", 1884)
    
    payload = json.dumps({
        "user_id": user_id,
        "query": query
    })
    
    client.publish("memory/search", payload)
    # Subscribe to response topic to get results
    client.disconnect()
```

## Claude Agent Usage

```python
import paho.mqtt.client as mqtt
import json

def hybrid_search(query, user_id):
    client = mqtt.Client("claude_agent")
    client.connect("localhost", 1884)
    
    payload = json.dumps({
        "user_id": user_id,
        "query": query
    })
    
    client.publish("memory/hybrid_search", payload)
    client.disconnect()
```

## Benefits of MQTT

1. **Decoupled Architecture** - Agents don't need to know proxy location
2. **Scalable** - Multiple agents can subscribe to same topics
3. **Reliable** - QoS levels ensure message delivery
4. **Lightweight** - Perfect for agent-to-agent communication
5. **Async** - Non-blocking message delivery

## Running

```bash
cd hybrid_memory_proxy
rebar3 release
_build/default/rel/hybrid_memory_proxy/bin/hybrid_memory_proxy start
```

The proxy will:
1. Start HTTP server on port 9000
2. Connect to MQTT broker on port 1884
3. Subscribe to `memory/#` topics
4. Handle requests by dual-writing to Mem0 + Graphiti
