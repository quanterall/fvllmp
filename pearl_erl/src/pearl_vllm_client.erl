%%% pearl_vllm_client — forwards the final request to vllm_proxy.
%%%
%%% This is the ONLY place pearl talks to vllm_proxy for actual inference
%%% (as opposed to pearl_classifier, which also calls vllm_proxy but for
%%% the lightweight classification call, and pearl_targets, which only
%%% ever calls the discovery endpoint). Per Design B, pearl sets "model"
%%% to a name and lets vllm_proxy resolve topology — it never picks a
%%% host:port itself.
-module(pearl_vllm_client).

-export([forward/1, forward/2]).

%% forward(RequestMap) -> {ok, ResponseMap} | {error, Reason}
%% Backward-compatible wrapper — uses the configured default chat path.
forward(RequestMap) ->
    forward(RequestMap, undefined).

%% forward(RequestMap, ChatPathOverride) -> {ok, ResponseMap} | {error, Reason}
%%
%% RequestMap must already have "model" and "_memory_preaugmented" set —
%% see pearl_router:handle_route/2, which builds it via this contract:
%% https://.../docs/EXTERNAL_ROUTING_DESIGN_B.md (vllm_proxy side).
%%
%% ChatPathOverride, when not `undefined`, forces which vllm_proxy path
%% this request hits (e.g. <<"/v1/chat/completions">> vs
%% <<"/v1/messages">>) instead of the configured default — set when the
%% agent called pearl via a format-specific alias route (see
%% pearl_http.erl), so the response shape matches what that agent's
%% client library expects to parse.
forward(RequestMap, ChatPathOverride) ->
    VllmProxyUrl = pearl_config:get(vllm_proxy_url, "http://127.0.0.1:8002"),
    ChatPath = case ChatPathOverride of
        undefined -> pearl_config:get(vllm_proxy_chat_path, "/v1/messages");
        _ -> ChatPathOverride
    end,
    TimeoutMs = pearl_config:get(forward_timeout_ms, 300000),
    Url = VllmProxyUrl ++ binary_to_list_if_binary(ChatPath),
    pearl_trace:emit(<<"forward">>, <<"start">>,
                     #{model  => maps:get(<<"model">>, RequestMap, null),
                       path   => iolist_to_binary(ChatPath),
                       stream => false}),
    Posted = case pearl_upstream:for(RequestMap) of
        default        -> pearl_http_client:post_json(Url, RequestMap, TimeoutMs);
        {error, UpErr} -> {error, UpErr};
        Up             -> pearl_upstream:post(Up, RequestMap, TimeoutMs)
    end,
    case Posted of
        {ok, Response} ->
            pearl_trace:emit(<<"forward">>, <<"ok">>, #{}),
            {ok, Response};
        {error, Reason} = Err ->
            pearl_trace:emit(<<"forward">>, <<"error">>,
                             #{reason => iolist_to_binary(io_lib:format("~p", [Reason]))}),
            logger:error("pearl_vllm_client: forward failed (~p) for model=~p",
                        [Reason, maps:get(<<"model">>, RequestMap, <<"?">>)]),
            Err
    end.

%% ChatPath from config is already a list (string); ChatPath from a
%% cowboy dispatch binding (pearl_app.erl's alias routes) is a binary —
%% normalize either shape before ++.
binary_to_list_if_binary(Path) when is_binary(Path) -> binary_to_list(Path);
binary_to_list_if_binary(Path) when is_list(Path) -> Path.
