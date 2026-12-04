%%% pearl_http_client — small shared httpc wrapper for JSON-in/JSON-out
%%% calls to vllm_proxy and hybrid_memory_proxy.
%%%
%%% v0.1 note: this is synchronous, non-streaming httpc. vllm_proxy's real
%%% chat-completion responses can be Server-Sent-Events for streaming
%%% clients — this client does NOT handle that yet. For the initial
%%% classifier call (a short, non-streaming structured-output request)
%%% that's fine. For the final forward-to-agent response, if your agents
%%% expect SSE streaming passthrough, this needs to grow gun-based
%%% streaming support (mirroring vllm_proxy's own vllm_upstream.erl)
%%% before going to production — tracked as a known v0.2 item, not done
%%% here to keep this first skeleton small and easy to reason about.
-module(pearl_http_client).

-export([get_json/2, get_json/3, post_json/3, post_json/4]).

get_json(Url, TimeoutMs) ->
    get_json(Url, TimeoutMs, default).

%% Profile: an httpc profile the caller has started. Calls in the default
%% profile share keep-alive connections per host, and httpc will queue a
%% request behind one still in flight on such a connection — so a quick
%% control-plane GET to vllm_proxy can wait out a multi-second chat
%% completion and time out. Latency-sensitive pollers use their own.
get_json(Url, TimeoutMs, Profile) ->
    request(get, Url, [], <<>>, TimeoutMs, Profile).

post_json(Url, Payload, TimeoutMs) ->
    post_json(Url, Payload, TimeoutMs, default).

post_json(Url, Payload, TimeoutMs, Profile) ->
    Body = jiffy:encode(Payload, [force_utf8]),
    request(post, Url, [{"content-type", "application/json"}], Body, TimeoutMs, Profile).

request(Method, Url, Headers, Body, TimeoutMs, Profile) ->
    HttpMethod = Method,
    %% A traced request's id travels to vllm_proxy and hybrid_memory_proxy
    %% with every call made on its behalf (see pearl_trace).
    ReqHeaders = [{K, V} || {K, V} <- Headers] ++ pearl_trace:headers(),
    Request = case Method of
        get  -> {Url, ReqHeaders};
        post -> {Url, ReqHeaders, "application/json", Body}
    end,
    case httpc:request(HttpMethod, Request, [{timeout, TimeoutMs}], [{body_format, binary}], Profile) of
        {ok, {{_HttpVsn, Status, _Reason}, _RespHeaders, RespBody}} when Status >= 200, Status < 300 ->
            case safe_decode(RespBody) of
                {ok, Decoded} -> {ok, Decoded};
                {error, _} = Err -> Err
            end;
        {ok, {{_HttpVsn, Status, _Reason}, _RespHeaders, RespBody}} ->
            {error, {http_status, Status, RespBody}};
        {error, Reason} ->
            {error, {http_error, Reason}}
    end.

safe_decode(<<>>) ->
    {ok, #{}};
safe_decode(Body) ->
    try
        {ok, jiffy:decode(Body, [return_maps])}
    catch
        _:_ -> {error, invalid_json}
    end.
