%%% vllm_upstream — raw gun client to the local vLLM server.
%%%
%%% Two modes:
%%%   - request/4   : generic proxy request. Returns either
%%%                     {ok, Status, Headers, Body}            (non-streaming)
%%%                     {stream, ConnPid, StreamRef, Status, Headers} (SSE)
%%%                     {error, Reason}
%%%                   For {stream, ...}, the CALLER owns ConnPid and must
%%%                   close it when done (vllm_request handles this).
%%%   - complete_sync/2 : convenience for non-streaming summarisation calls
%%%                   used by vllm_compactor. Always closes the connection.
-module(vllm_upstream).

-export([request/4, request/5, complete_sync/2, fetch_metrics/0, metrics_prometheus/0]).

vllm_host() ->
    case vllm_config:get(vllm_router_enabled, false) of
        true  -> vllm_config:get(vllm_router_host, "127.0.0.1");
        false -> vllm_config:get(vllm_host, "127.0.0.1")
    end.

vllm_port() ->
    case vllm_config:get(vllm_router_enabled, false) of
        true  -> vllm_config:get(vllm_router_port, 3000);
        false -> vllm_config:get(vllm_port, 8001)
    end.

%% ── Generic proxy request ─────────────────────────────────────────────────────
%%
%% Method   :: get | post | put | delete | options
%% PathQs   :: binary() — full path including query string, e.g. <<"/v1/messages?beta=true">>
%% Headers  :: [{binary(), binary()}] — already filtered of hop-by-hop headers
%% Body     :: binary()
request(Method, PathQs, Headers, Body) ->
    request(Method, PathQs, Headers, Body, undefined).

%% request/5 — same as request/4, but accepts an explicit endpoint override
%% of {Host, Port}. This is how a request annotated by an EXTERNAL routing
%% service (see vllm_request:extract_routing_override/1) reaches a
%% specific model/endpoint instead of the default vllm_host/vllm_port (or
%% vLLM Router, if enabled). Pass `undefined` for the normal default path.
request(Method, PathQs, Headers, Body, undefined) ->
    do_request(Method, PathQs, Headers, Body, vllm_host(), vllm_port());
request(Method, PathQs, Headers, Body, {Host, Port}) ->
    do_request(Method, PathQs, Headers, Body, Host, Port).

do_request(Method, PathQs, Headers, Body, Host, Port) ->
    ConnectTimeout = vllm_config:get(gun_connect_timeout, 5000),
    RequestTimeout = vllm_config:get(gun_request_timeout, 30000),

    case gun:open(Host, Port, #{retry => 0, connect_timeout => ConnectTimeout}) of
        {ok, ConnPid} ->
            case gun:await_up(ConnPid, ConnectTimeout) of
                {ok, _Protocol} ->
                    StreamRef = send(ConnPid, Method, PathQs, Headers, Body),
                    await_initial(ConnPid, StreamRef, RequestTimeout);
                {error, Reason} ->
                    gun:close(ConnPid),
                    {error, {connect_failed, Reason}}
            end;
        {error, Reason} ->
            {error, {open_failed, Reason}}
    end.

send(ConnPid, get,     PathQs, Headers, _Body) -> gun:get(ConnPid, PathQs, Headers);
send(ConnPid, delete,  PathQs, Headers, _Body) -> gun:delete(ConnPid, PathQs, Headers);
send(ConnPid, post,    PathQs, Headers, Body)  -> gun:post(ConnPid, PathQs, Headers, Body);
send(ConnPid, put,     PathQs, Headers, Body)  -> gun:put(ConnPid, PathQs, Headers, Body);
send(ConnPid, options, PathQs, Headers, Body)  -> gun:options(ConnPid, PathQs, Headers, Body).

%% Await the response headers/status. If the body has already arrived
%% (fin) or content-type isn't SSE, read the full body now (non-streaming
%% path: error responses, JSON completions). Otherwise hand back the live
%% stream for the caller to pump.
await_initial(ConnPid, StreamRef, Timeout) ->
    case gun:await(ConnPid, StreamRef, Timeout) of
        {response, fin, Status, RespHeaders} ->
            gun:close(ConnPid),
            {ok, Status, RespHeaders, <<>>};

        {response, nofin, Status, RespHeaders} ->
            case is_event_stream(RespHeaders) of
                true ->
                    %% Caller takes ownership of ConnPid/StreamRef.
                    {stream, ConnPid, StreamRef, Status, RespHeaders};
                false ->
                    case gun:await_body(ConnPid, StreamRef, Timeout) of
                        {ok, RespBody} ->
                            gun:close(ConnPid),
                            {ok, Status, RespHeaders, RespBody};
                        {error, Reason} ->
                            gun:close(ConnPid),
                            {error, {body_error, Reason}}
                    end
            end;

        {error, Reason} ->
            gun:close(ConnPid),
            {error, {await_error, Reason}}
    end.

is_event_stream(Headers) ->
    case lists:keyfind(<<"content-type">>, 1, Headers) of
        {_, CT} -> binary:match(CT, <<"text/event-stream">>) =/= nomatch;
        false   -> false
    end.

%% ── Synchronous non-streaming completion (used by vllm_compactor) ────────────
%% Always opens its own connection and closes it before returning.
complete_sync(Body, Timeout) ->
    Headers = [{<<"content-type">>, <<"application/json">>}],
    case request_with_timeout(post, <<"/v1/messages?beta=true">>, Headers, Body, Timeout) of
        {ok, Status, _Headers, RespBody} when Status >= 200, Status < 300 ->
            {ok, RespBody};
        {ok, Status, _Headers, RespBody} ->
            {error, {http_status, Status, binary:part(RespBody, 0, min(300, byte_size(RespBody)))}};
        {stream, ConnPid, _StreamRef, Status, _Headers} ->
            %% Shouldn't happen with stream:false, but don't leak the connection.
            gun:close(ConnPid),
            {error, {unexpected_stream, Status}};
        {error, Reason} ->
            {error, Reason}
    end.

%% Same as request/4 but with an explicit per-call timeout (complete_sync
%% may need a much longer read timeout than the default proxy passthrough).
request_with_timeout(Method, PathQs, Headers, Body, Timeout) ->
    Host = vllm_host(),
    Port = vllm_port(),
    ConnectTimeout = vllm_config:get(gun_connect_timeout, 5000),

    case gun:open(Host, Port, #{retry => 0, connect_timeout => ConnectTimeout}) of
        {ok, ConnPid} ->
            case gun:await_up(ConnPid, ConnectTimeout) of
                {ok, _Protocol} ->
                    StreamRef = send(ConnPid, Method, PathQs, Headers, Body),
                    await_initial(ConnPid, StreamRef, Timeout);
                {error, Reason} ->
                    gun:close(ConnPid),
                    {error, {connect_failed, Reason}}
            end;
        {error, Reason} ->
            {error, {open_failed, Reason}}
    end.

%% ── vLLM Prometheus metrics ──────────────────────────────────────────────────
%% Parses the three most operationally useful fields from vLLM's /metrics
%% endpoint (available when vLLM is started with --enable-metrics, which
%% is now added to vllm_extra_args recommendation in sys.config).
%%
%% Returns a map on success, {error, Reason} if the endpoint is unreachable
%% (e.g. vLLM not running, or --enable-metrics not set — the caller treats
%% this as "metrics unavailable" and shows placeholder dashes in the UI).
%%
%% Parsed fields:
%%   kv_cache_pct   — GPU KV-cache utilisation 0.0-100.0 (most critical
%%                    indicator of how much "room" is left for more agents)
%%   running_reqs   — requests vLLM is actively processing right now
%%   waiting_reqs   — requests in vLLM's own internal queue
%%   prompt_tps     — prompt throughput tokens/s (10s rolling avg)
%%   gen_tps        — generation throughput tokens/s (10s rolling avg)
%%
%% Relevant Prometheus metric names:
%%   vllm:gpu_cache_usage_perc
%%   vllm:num_requests_running
%%   vllm:num_requests_waiting
%%   vllm:prompt_tokens_per_second (may be absent on older vLLM versions)
%%   vllm:generation_tokens_per_second
-spec fetch_metrics() -> #{atom() => float() | integer()} | {error, term()}.
fetch_metrics() ->
    case request(get, <<"/metrics">>, [], <<>>) of
        {ok, 200, _Headers, Body} ->
            parse_metrics(Body);
        {ok, Status, _, _} ->
            {error, {http_status, Status}};
        {error, Reason} ->
            {error, Reason}
    end.

parse_metrics(Body) ->
    Lines = binary:split(Body, <<"\n">>, [global]),
    Fields = [
        {kv_cache_pct,  <<"vllm:gpu_cache_usage_perc">>},
        {running_reqs,  <<"vllm:num_requests_running">>},
        {waiting_reqs,  <<"vllm:num_requests_waiting">>},
        {prompt_tps,    <<"vllm:prompt_tokens_per_second">>},
        {gen_tps,       <<"vllm:generation_tokens_per_second">>}
    ],
    lists:foldl(fun({Key, MetricName}, Acc) ->
        case find_metric(Lines, MetricName) of
            {ok, Val} -> Acc#{Key => Val};
            not_found -> Acc
        end
    end, #{}, Fields).

find_metric([], _Name) -> not_found;
find_metric([Line | Rest], Name) ->
    case binary:match(Line, Name) of
        nomatch ->
            find_metric(Rest, Name);
        _ ->
            %% Skip comment/HELP/TYPE lines
            case binary:match(Line, <<"#">>) of
                {0, _} ->
                    find_metric(Rest, Name);
                _ ->
                    %% Format: metric_name{labels} value
                    %% or:     metric_name value
                    case re:run(Line, <<"\\s+([-0-9.eE+]+)\\s*$">>,
                                [{capture, all_but_first, binary}]) of
                        {match, [ValBin]} ->
                            try {ok, binary_to_float(ValBin)}
                            catch _:_ ->
                                try {ok, float(binary_to_integer(ValBin))}
                                catch _:_ -> not_found
                                end
                            end;
                        nomatch ->
                            not_found
                    end
            end
    end.

%% ── Prometheus metrics export ────────────────────────────────────────────────
%% Returns proxy stats in OpenMetrics / Prometheus text format.
%% Scrape-friendly for Prometheus / Grafana.
-spec metrics_prometheus() -> binary().
metrics_prometheus() ->
    Stats = vllm_stats:all(),
    Scheduler = vllm_scheduler:status(),
    %% all/0 since the registry's rename; all_sessions/0 no longer existed
    %% and every scrape answered 500 (found 2026-10-31).
    Sessions = vllm_session_registry:all(),
    
    StartTime = maps:get(start_time, Stats, erlang:system_time(second)),
    Uptime = erlang:system_time(second) - StartTime,
    
    Lines = [
        <<"# HELP vllm_proxy_uptime_seconds Proxy uptime in seconds">>,
        <<"# TYPE vllm_proxy_uptime_seconds gauge">>,
        io_lib:format("vllm_proxy_uptime_seconds ~p", [Uptime]),
        
        <<"# HELP vllm_proxy_requests_total Total client requests">>,
        <<"# TYPE vllm_proxy_requests_total counter">>,
        io_lib:format("vllm_proxy_requests_total ~p", [maps:get(requests, Stats, 0)]),
        
        <<"# HELP vllm_proxy_compactions_total Total compactions performed">>,
        <<"# TYPE vllm_proxy_compactions_total counter">>,
        io_lib:format("vllm_proxy_compactions_total ~p", [maps:get(compactions, Stats, 0)]),
        
        <<"# HELP vllm_proxy_overflow_retries_total Total overflow retries">>,
        <<"# TYPE vllm_proxy_overflow_retries_total counter">>,
        io_lib:format("vllm_proxy_overflow_retries_total ~p", [maps:get(overflow_retries, Stats, 0)]),
        
        <<"# HELP vllm_proxy_request_crashes_total Total request crashes">>,
        <<"# TYPE vllm_proxy_request_crashes_total counter">>,
        io_lib:format("vllm_proxy_request_crashes_total ~p", [maps:get(request_crashes, Stats, 0)]),
        
        <<"# HELP vllm_proxy_federated_requests_total Total federated requests">>,
        <<"# TYPE vllm_proxy_federated_requests_total counter">>,
        io_lib:format("vllm_proxy_federated_requests_total ~p", [maps:get(federated_requests, Stats, 0)]),
        
        <<"# HELP vllm_proxy_active_sessions Current active sessions">>,
        <<"# TYPE vllm_proxy_active_sessions gauge">>,
        io_lib:format("vllm_proxy_active_sessions ~p", [length(Sessions)]),
        
        <<"# HELP vllm_proxy_scheduler_in_flight Current in-flight requests">>,
        <<"# TYPE vllm_proxy_scheduler_in_flight gauge">>,
        io_lib:format("vllm_proxy_scheduler_in_flight ~p", [maps:get(in_flight_total, Scheduler, 0)]),
        
        <<"# HELP vllm_proxy_scheduler_queue_depth Queue depth">>,
        <<"# TYPE vllm_proxy_scheduler_queue_depth gauge">>,
        io_lib:format("vllm_proxy_scheduler_queue_depth ~p", [maps:get(queue_depth, Scheduler, 0)]),
        
        <<"# HELP vllm_proxy_last_estimated_tokens Last request estimated tokens">>,
        <<"# TYPE vllm_proxy_last_estimated_tokens gauge">>,
        io_lib:format("vllm_proxy_last_estimated_tokens ~p", [maps:get(last_estimated_tokens, Stats, 0)]),
        
        <<"# HELP vllm_proxy_federated_requests_received_total Requests the other DGX sent here">>,
        <<"# TYPE vllm_proxy_federated_requests_received_total counter">>,
        io_lib:format("vllm_proxy_federated_requests_received_total ~p", [maps:get(federated_requests_received, Stats, 0)]),

        <<"# HELP vllm_proxy_federation_fallback_to_local_total Overflow a peer could not take, run here">>,
        <<"# TYPE vllm_proxy_federation_fallback_to_local_total counter">>,
        io_lib:format("vllm_proxy_federation_fallback_to_local_total ~p", [maps:get(federation_fallback_to_local, Stats, 0)]),

        <<"# HELP vllm_proxy_placed_unavailable_total Requests for a model placed on an unavailable peer">>,
        <<"# TYPE vllm_proxy_placed_unavailable_total counter">>,
        io_lib:format("vllm_proxy_placed_unavailable_total ~p", [maps:get(placed_unavailable, Stats, 0)])
    ] ++ federation_metrics() ++ [
        <<"# EOF">>
    ],
    
    iolist_to_binary(lists:join(<<"\n">>, Lines)).

%% Each peer (1 available, 0.5 busy, 0 unreachable) and each model's health,
%% this DGX's own and what each peer reports (1 answers, 0 down).
federation_metrics() ->
    Peers = vllm_federation:peer_status(),
    Own = vllm_model_health:status(),
    PeerLines = [io_lib:format("vllm_proxy_peer_up{peer=\"~s\"} ~p",
                               [maps:get(name, P), case maps:get(status, P) of
                                                       available -> 1; busy -> 0.5; _ -> 0 end])
                 || P <- Peers],
    OwnLines = [io_lib:format("vllm_proxy_model_healthy{host=\"local\",model=\"~s\"} ~p",
                              [M, bool01(maps:get(healthy, H, true))])
                || {M, H} <- lists:sort(maps:to_list(Own))],
    PeerModelLines = [io_lib:format("vllm_proxy_model_healthy{host=\"~s\",model=\"~s\"} ~p",
                                    [maps:get(name, P), M, bool01(Hl)])
                      || P <- Peers, {M, Hl} <- lists:sort(maps:to_list(maps:get(models, P, #{})))],
    Ledger = vllm_federation_ledger:totals(),
    CreditLines = [io_lib:format("vllm_proxy_federation_credits_total{peer=\"~s\",direction=\"~s\"} ~p",
                                 [P, D, maps:get(credits, maps:get(D, M))])
                   || {P, M} <- lists:sort(maps:to_list(Ledger)), D <- [given, received]],
    [<<"# HELP vllm_proxy_federation_credits_total Credits given to / received from each peer (vllm_federation_ledger)">>,
     <<"# TYPE vllm_proxy_federation_credits_total counter">> | CreditLines] ++
    [<<"# HELP vllm_proxy_peer_up Federation peer: 1 available, 0.5 busy, 0 unreachable">>,
     <<"# TYPE vllm_proxy_peer_up gauge">> | PeerLines] ++
    [<<"# HELP vllm_proxy_model_healthy A model answers its /health (1) or not (0)">>,
     <<"# TYPE vllm_proxy_model_healthy gauge">> | OwnLines ++ PeerModelLines].

bool01(true) -> 1;
bool01(_) -> 0.
