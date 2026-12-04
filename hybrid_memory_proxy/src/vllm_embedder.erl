%%% vllm_embedder — calls vllm_proxy for text embeddings.
%%%
%%% WHY THIS GOES THROUGH vllm_proxy AND NOT A SEPARATE EMBEDDING SERVICE:
%%%
%%% Same principle as pearl_classifier's design on the pearl side: GPU
%%% serving stays unified under vllm_proxy's own scheduler and admission
%%% control, rather than introducing a second, ungoverned GPU consumer
%%% outside its visibility. An embedding model is just another entry in
%%% vllm_proxy's model_registry (e.g. a small bge-m3-class model
%%% dedicated to embeddings) — this module calls it exactly the way
%%% pearl_classifier calls "pearl-classifier", using the SAME
%%% "_stateless": true mechanism (see vllm_proxy's
%%% docs/EXTERNAL_ROUTING_DESIGN_B.md "Stateless mode" section): no
%%% project_key derivation, no TrajRAG, no task-anchor injection, admitted
%%% through vllm_stateless_scheduler's small dedicated pool rather than
%%% competing with real generation traffic.
%%%
%%% This required NO changes to vllm_proxy itself. vllm_request:execute/4
%%% already tolerates a request with no "messages"/"max_tokens" fields
%%% (vllm_preprocess:cap_max_tokens/2 falls through harmlessly when
%%% max_tokens is absent), and vllm_upstream forwards whatever PathQs the
%%% caller used — so a POST to /v1/embeddings with "_stateless": true
%%% flows through the exact same stateless path already built for
%%% classification calls, just hitting a different upstream route.
%%%
%%% Wire format is vLLM's own OpenAI-compatible embeddings API:
%%%   Request:  {"model": "...", "input": "text", "_stateless": true}
%%%   Response: {"data": [{"embedding": [0.1, 0.2, ...], "index": 0}], ...}
%%%
%%% QUERY VS DOCUMENT ASYMMETRY:
%%%
%%% Instruction-tuned embedding models (Qwen3-Embedding is the motivating
%%% case) retrieve noticeably better when the QUERY is prefixed with a
%%% one-sentence task instruction ("Instruct: ...\nQuery: ...") but the
%%% STORED text is embedded plain, with no prefix. Symmetric models like
%%% bge-m3 have no such requirement — embedding both sides the same way
%%% is correct for them. Rather than hardcoding either behavior, the
%%% instruction template is config-driven
%%% (embedding_query_instruction, unset by default): unset means
%%% embed/1 and embed_query/1 behave identically (safe default for
%%% symmetric models); set it when using an instruction-tuned model.
%%% task_memory_store calls embed/1 for stored records (add/3) and
%%% embed_query/1 for searches (search/2) — always, regardless of which
%%% model is configured, so switching models later only ever means
%%% changing config here, not call sites elsewhere.
-module(vllm_embedder).

-export([embed/1, embed_query/1]).

%% embed(Text) -> {ok, [float()]} | {error, Reason}
%%   For STORED text (task_memory_store:add/3). No instruction prefix —
%%   correct for both symmetric models (bge-m3) and instruction-tuned
%%   models (Qwen3-Embedding), which expect plain text on the document
%%   side.
%%
%%   Never throws. Callers (task_memory_store) should treat {error, _}
%%   as "no embedding available for this text" and fall back to
%%   keyword-overlap scoring rather than failing the whole operation —
%%   an embedding-service hiccup should degrade search quality, not take
%%   task_memory down.
embed(Text) when is_binary(Text) ->
    case enabled() of
        false ->
            {error, embeddings_disabled};
        true ->
            do_embed(Text)
    end.

%% embed_query(Text) -> {ok, [float()]} | {error, Reason}
%%   For SEARCH queries (task_memory_store:search/2). Prepends
%%   embedding_query_instruction if configured (Qwen3-style
%%   "Instruct: ...\nQuery: {Text}") — otherwise identical to embed/1.
embed_query(Text) when is_binary(Text) ->
    case enabled() of
        false ->
            {error, embeddings_disabled};
        true ->
            do_embed(apply_query_instruction(Text))
    end.

%% ── Internal ──────────────────────────────────────────────────────────────────

enabled() ->
    application:get_env(hybrid_memory_proxy, embeddings_enabled, false) =:= true.

apply_query_instruction(Text) ->
    case application:get_env(hybrid_memory_proxy, embedding_query_instruction, undefined) of
        undefined ->
            Text;
        Instruction when is_binary(Instruction) ->
            <<Instruction/binary, Text/binary>>
    end.

do_embed(Text) ->
    BaseUrl = application:get_env(hybrid_memory_proxy, vllm_proxy_url,
                                   "http://127.0.0.1:8002"),
    EmbeddingModel = application:get_env(hybrid_memory_proxy, embedding_model,
                                          <<"task-memory-embedder">>),
    TimeoutMs = application:get_env(hybrid_memory_proxy, embedding_timeout_ms, 5000),
    MaxTokens = application:get_env(hybrid_memory_proxy, embedding_max_tokens, 8192),
    Url = BaseUrl ++ "/v1/embeddings",

    Payload = jsx:encode(#{
        <<"model">> => EmbeddingModel,
        <<"input">> => Text,
        %% See module doc — this is what routes the call through
        %% vllm_proxy's stateless pool + model_registry resolution
        %% instead of the normal session/TrajRAG pipeline.
        <<"_stateless">> => true,
        %% vLLM truncates server-side, by real tokens, keeping the start
        %% of the text (so a query instruction prefix survives). Without
        %% it a task+approach over the embedder's max_model_len came back
        %% 400 and the record was stored with no embedding at all. Must
        %% not exceed the embedding model's max_model_len.
        <<"truncate_prompt_tokens">> => MaxTokens
    }),

    inets:start(),
    ssl:start(),
    case httpc:request(post, {Url, [], "application/json", Payload},
                        [{timeout, TimeoutMs}], [{body_format, binary}]) of
        {ok, {{_HttpVsn, Status, _Reason}, _Headers, RespBody}} when Status >= 200, Status < 300 ->
            extract_embedding(RespBody);
        {ok, {{_HttpVsn, Status, _Reason}, _Headers, RespBody}} ->
            {error, {http_status, Status, RespBody}};
        {error, Reason} ->
            {error, {http_error, Reason}}
    end.

extract_embedding(RespBody) ->
    try
        case jsx:decode(RespBody, [return_maps]) of
            #{<<"data">> := [#{<<"embedding">> := Embedding} | _]} when is_list(Embedding) ->
                {ok, Embedding};
            Other ->
                {error, {unexpected_response, Other}}
        end
    catch
        _:_ -> {error, invalid_json}
    end.
