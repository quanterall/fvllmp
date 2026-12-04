%%% pearl_embed_client — calls vllm_proxy for text embeddings, used by
%%% pearl_semantic_router to make routing decisions by similarity instead
%%% of an LLM classification call.
%%%
%%% Same principle as pearl_classifier's design doc, and identical wire
%%% pattern to hybrid_memory_proxy's vllm_embedder.erl on the other side
%%% of this stack: the embedding model is just another entry in
%%% vllm_proxy's model_registry (e.g. nomic-embed-text), called with
%%% "_stateless": true so it's admitted through vllm_stateless_scheduler's
%%% small dedicated pool rather than competing with real generation
%%% traffic or bypassing vllm_proxy's admission control entirely. See
%%% vllm_proxy's docs/EXTERNAL_ROUTING_DESIGN_B.md "Stateless mode"
%%% section for the full rationale — nothing here talks to an embedding
%%% service directly.
%%%
%%% Wire format is vLLM's own OpenAI-compatible embeddings API:
%%%   Request:  {"model": "...", "input": "text", "_stateless": true}
%%%   Response: {"data": [{"embedding": [0.1, 0.2, ...], "index": 0}], ...}
-module(pearl_embed_client).

-export([embed/1]).

%% embed(Text) -> {ok, [float()]} | {error, Reason}
%%
%% Never throws. Callers (pearl_semantic_router) should treat {error, _}
%% as "no embedding available" and degrade to the classifier's safe
%% defaults (no memory augmentation, default model) rather than failing
%% the whole request — an embedding-service hiccup should never take
%% routing down.
embed(Text) when is_binary(Text) ->
    VllmProxyUrl = pearl_config:get(vllm_proxy_url, "http://127.0.0.1:8002"),
    EmbeddingModel = pearl_config:get(embedding_model, <<"nomic-embed-text">>),
    TimeoutMs = pearl_config:get(embedding_timeout_ms, 5000),
    Url = VllmProxyUrl ++ "/v1/embeddings",

    Payload = #{
        <<"model">> => EmbeddingModel,
        <<"input">> => Text,
        %% Routes through vllm_proxy's stateless pool + model_registry
        %% resolution instead of the normal session/TrajRAG pipeline —
        %% see module doc.
        <<"_stateless">> => true
    },

    %% Own httpc profile (started in pearl_app): in the default one, a
    %% routing embedding queued behind multi-second chat completions on the
    %% shared keep-alive connections to vllm_proxy.
    case pearl_http_client:post_json(Url, Payload, TimeoutMs, ?MODULE) of
        {ok, Response} ->
            extract_embedding(Response);
        {error, _} = Err ->
            Err
    end.

%% ── Internal ──────────────────────────────────────────────────────────────────

extract_embedding(#{<<"data">> := [#{<<"embedding">> := Embedding} | _]}) when is_list(Embedding) ->
    {ok, Embedding};
extract_embedding(Other) ->
    {error, {unexpected_response, Other}}.
