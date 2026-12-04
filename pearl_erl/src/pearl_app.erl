-module(pearl_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    %% Must exist before pearl_classifier/pearl_memory_client can call
    %% pearl_circuit_breaker:check/1 — done here, once, before the HTTP
    %% listener (and therefore any real traffic) starts.
    pearl_circuit_breaker:init_table(),

    %% Client tokens, before the listener: a request must never be checked
    %% against tokens that are not loaded yet (see pearl_auth).
    pearl_auth:load(),

    %% Routing embeddings get their own httpc profile, before any traffic
    %% (see pearl_embed_client and pearl_http_client:get_json/3).
    case inets:start(httpc, [{profile, pearl_embed_client}]) of
        {ok, _}                       -> ok;
        {error, {already_started, _}} -> ok
    end,

    Port = pearl_config:get(http_port, 8500),

    %% Cowboy's own idle_timeout defaults to 60s — shorter than
    %% realistic real-world wait times under load. vllm_proxy's own
    %% scheduler can queue a request for up to its queue_timeout_ms
    %% (30s) BEFORE generation even starts, on top of actual generation
    %% time for a real response. Confirmed in production: this caused
    %% real agent traffic (Hermes, streaming) to see "Connection dropped
    %% mid tool-call; reconnecting" repeatedly — Cowboy was silently
    %% killing the raw TCP connection while pearl_stream_client was
    %% still patiently waiting within its own, much longer
    %% forward_timeout_ms budget. Set generously above
    %% forward_timeout_ms so OUR graceful timeout handling (a clean
    %% stream_body(fin) via pearl_http:handle_streaming_route/5) fires
    %% first if something genuinely times out, rather than Cowboy
    %% abruptly dropping the connection out from under an in-progress
    %% stream with no clean termination at all.
    ForwardTimeoutMs = pearl_config:get(forward_timeout_ms, 300000),
    IdleTimeoutMs = ForwardTimeoutMs + 300000,

    Dispatch = cowboy_router:compile([
        {'_', [
            {"/health",  pearl_http, #{route => health}},
            {"/stats",   pearl_http, #{route => stats}},
            {"/routing/recent", pearl_http, #{route => routing_recent}},
            {"/route",   pearl_http, #{route => route}},
            %% Aliases for agents built against a fixed-path convention
            %% (OpenAI-SDK-style or Anthropic-SDK-style clients that
            %% construct base_url + a hardcoded suffix themselves,
            %% rather than letting the caller set an arbitrary path like
            %% /route). Same classify->augment->forward pipeline as
            %% /route — the only difference is which vllm_proxy endpoint
            %% gets used for the actual forward, so the response shape
            %% always matches the shape the agent called in with. See
            %% pearl_vllm_client:forward/2.
            {"/v1/chat/completions", pearl_http, #{route => route, chat_path => <<"/v1/chat/completions">>}},
            {"/v1/messages",         pearl_http, #{route => route, chat_path => <<"/v1/messages">>}},
            %% Embeddings for agents with their own memory (eagent): the
            %% agent firewall lets them reach models only through pearl.
            {"/v1/embeddings",       pearl_http, #{route => embeddings}},
            {"/admin/reload", pearl_http, #{route => admin_reload}},
            %% Live Trace mode on/off (see pearl_trace).
            {"/admin/trace",  pearl_http, #{route => admin_trace}}
        ]}
    ]),
    {ok, _} = cowboy:start_clear(pearl_http_listener,
                                  [{port, Port}],
                                  #{
                                      env => #{dispatch => Dispatch},
                                      idle_timeout => IdleTimeoutMs,
                                      request_timeout => IdleTimeoutMs
                                  }),
    logger:notice("pearl_erl: HTTP listening on port ~p (idle_timeout=~pms)",
                  [Port, IdleTimeoutMs]),
    pearl_sup:start_link().

stop(_State) ->
    cowboy:stop_listener(pearl_http_listener),
    ok.
