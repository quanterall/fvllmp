#!/usr/bin/env python3
"""
Example usage of hybrid_memory_proxy via HTTP and MQTT
"""

# HTTP API Usage
# ==============

import requests
import json

def add_memory_http(user_id, messages):
    """Add memory via HTTP POST to /memory/add"""
    response = requests.post(
        "http://localhost:9000/memory/add",
        json={"user_id": user_id, "messages": messages}
    )
    return response.json()

def search_memory_http(user_id, query, top_k=5):
    """Search memory via HTTP POST to /memory/search"""
    response = requests.post(
        "http://localhost:9000/memory/search",
        json={"user_id": user_id, "query": query, "top_k": top_k}
    )
    return response.json()

def hybrid_search_http(user_id, query, top_k=5):
    """Hybrid search via HTTP POST to /hybrid/search"""
    response = requests.post(
        "http://localhost:9000/hybrid/search",
        json={"user_id": user_id, "query": query, "top_k": top_k}
    )
    return response.json()

# MQTT API Usage (requires paho-mqtt)
# =====================================

try:
    import paho.mqtt.client as mqtt
    
    def on_connect(client, userdata, flags, reason_code, properties=None):
        print(f"Connected with result code {reason_code}")
        client.subscribe("memory/response/#")
    
    def on_message(client, userdata, msg):
        print(f"Received message on {msg.topic}: {msg.payload.decode()}")
    
    def mqtt_add_memory(user_id, messages):
        """Add memory via MQTT"""
        client = mqtt.Client(mqtt.CallbackVersion.V2, "hermes_agent")
        client.on_connect = on_connect
        client.on_message = on_message
        client.connect("localhost", 1884, 60)
        
        payload = json.dumps({
            "user_id": user_id,
            "messages": messages
        })
        
        client.publish("memory/add", payload)
        client.loop_start()
        return {"status": "queued"}
    
except ImportError:
    print("paho-mqtt not installed. Install with: pip install paho-mqtt")

# Usage Examples
# ==============

if __name__ == "__main__":
    user_id = "agent_user_123"
    
    # Test HTTP API
    print("=== HTTP API Test ===")
    
    # Add memory
    messages = [
        {"role": "user", "content": "I need help with OTP architecture"},
        {"role": "assistant", "content": "OTP is a pattern for concurrent systems"}
    ]
    result = add_memory_http(user_id, messages)
    print(f"Add memory result: {result}")
    
    # Search
    search_result = search_memory_http(user_id, "What is OTP?", top_k=3)
    print(f"Search result: {search_result}")
    
    # Hybrid search
    hybrid_result = hybrid_search_http(user_id, "How has project evolved?", top_k=3)
    print(f"Hybrid search result: {hybrid_result}")
