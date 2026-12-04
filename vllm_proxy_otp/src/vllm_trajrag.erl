%%% vllm_trajrag — trajectory-aware memory for long-running agent sessions.
%%%
%%% TrajRAG (Trajectory-RAG) is specifically designed for agent workflows:
%%% it maintains step-by-step execution traces, tool calls, and task progress
%%% rather than generic text chunks. This is far better for coding agents
%%% than LightRAG because:
%%%
%%%   - Better continuity: task state and progress are explicitly tracked
%%%   - Lower noise: tool results and actions are kept separate from reasoning
%%%   - Efficient recall: trajectories cluster by task, not by keywords
%%%   - Query quality: you get "what did the agent do on this task" not
%%%     "documents that mention the word 'file'"
%%%
%%% This implementation provides a minimal HTTP client to a local or remote
%%% TrajRAG server (running separately, e.g. from a Python package).
%%% If unavailable, it degrades gracefully like LightRAG.
%%%
-module(vllm_trajrag).

-export([
    query/1,
    insert_async/3,
    insert_sync/3,
    status/0,
    health_check/0
]).

%% ── Public API ─────────────────────────────────────────────────────────────

%% query(ProjectKey) -> {ok, Context} | {error, Reason} | disabled | circuit_open
%%   Retrieves the trajectory summary for the given project key.
%%   Returns recent step traces (last N actions, decisions, outputs).
query(ProjectKey) ->
    case is_enabled() of
        false -> disabled;
        true ->
            case health_check() of
                {ok, _} ->
                    do_query(ProjectKey);
                {error, _} = Err ->
                    logger:warning("vllm_trajrag: health check failed, skipping query: ~p", [Err]),
                    {error, unavailable}
            end
    end.

%% insert_async(ProjectKey, TrajectorySteps, TaskDescription)
%%   Asynchronously insert a trajectory trace (fire-and-forget).
%%   TrajectorySteps should be a list of:
%%     [#{step => int, action => binary, tool => binary, result => binary},
%%      #{step => int, action => binary, output => binary, success => bool}, ...]
insert_async(ProjectKey, Steps, TaskDesc) ->
    case is_enabled() of
        false -> ok;
        true ->
            spawn(fun() ->
                case insert_sync(ProjectKey, Steps, TaskDesc) of
                    ok -> ok;
                    {error, Reason} ->
                        logger:warning(
                            "vllm_trajrag: async insert failed for ~s (~p)",
                            [ProjectKey, Reason])
                end
            end)
    end.

%% insert_sync(ProjectKey, TrajectorySteps, TaskDescription) -> ok | {error, Reason}
%%   Synchronously insert a trajectory trace (blocks until complete).
insert_sync(ProjectKey, Steps, TaskDesc) ->
    case is_enabled() of
        false -> ok;
        true ->
            do_insert(ProjectKey, Steps, TaskDesc)
    end.

%% status() -> #{enabled => bool, server => string(), version => string()} | disabled
status() ->
    case is_enabled() of
        false -> #{enabled => false};
        true ->
            case health_check() of
                {ok, Info} ->
                    Info#{enabled => true};
                {error, Reason} ->
                    #{enabled => true, server => host_port(), error => Reason}
            end
    end.

%% health_check() -> {ok, #{server := binary(), version := binary()}} | {error, Reason}
health_check() ->
    Host = vllm_config:get(trajrag_host, "127.0.0.1"),
    Port = vllm_config:get(trajrag_port, 7890),
    Timeout = vllm_config:get(trajrag_health_timeout, 3000),
    HostBin = case Host of
        H when is_binary(H) -> H;
        H -> iolist_to_binary(H)
    end,
    URL = iolist_to_binary([<<"http://">>, HostBin, <<":">>, integer_to_binary(Port), <<"/health">>]),
    case http_get(URL, Timeout) of
        {ok, Body} ->
            try
                Info = jiffy:decode(Body, [return_maps]),
                {ok, Info}
            catch
                _:_ -> {error, {parse_failed, Body}}
            end;
        {error, _} = Err -> Err
    end.

%% ── Internal API ───────────────────────────────────────────────────────────

is_enabled() ->
    vllm_config:get(trajrag_enabled, false).

host_port() ->
    Host = vllm_config:get(trajrag_host, "127.0.0.1"),
    Port = vllm_config:get(trajrag_port, 7890),
    lists:flatten(io_lib:format("~s:~p", [Host, Port])).

do_query(ProjectKey) ->
    Host = vllm_config:get(trajrag_host, "127.0.0.1"),
    Port = vllm_config:get(trajrag_port, 7890),
    Timeout = vllm_config:get(trajrag_query_timeout, 8000),
    
    QueryBody = jiffy:encode(#{
        <<"project_key">> => ProjectKey,
        <<"max_steps">>   => vllm_config:get(trajrag_max_steps, 20),
        <<"include_outputs">> => true
    }),
    
    HostBin = case Host of
        H when is_binary(H) -> H;
        H -> iolist_to_binary(H)
    end,
    URL = iolist_to_binary([
        <<"http://">>, HostBin, <<":">>, integer_to_binary(Port),
        <<"/query">>
    ]),
    
    case http_post(URL, QueryBody, Timeout) of
        {ok, Body} ->
            try
                Response = jiffy:decode(Body, [return_maps]),
                case maps:get(<<"success">>, Response, false) of
                    true ->
                        Context = maps:get(<<"summary">>, Response, <<>>),
                        {ok, Context};
                    false ->
                        {error, {query_failed, maps:get(<<"error">>, Response, <<"unknown">>)}}
                end
            catch
                _:Err -> {error, {parse_failed, Err}}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

do_insert(ProjectKey, Steps, TaskDesc) ->
    Host = vllm_config:get(trajrag_host, "127.0.0.1"),
    Port = vllm_config:get(trajrag_port, 7890),
    Timeout = vllm_config:get(trajrag_insert_timeout, 15000),
    
    %% Normalize Steps format (may come from compactor's trajectory tracking)
    NormalizedSteps = [normalize_step(S) || S <- Steps],
    
    Body = jiffy:encode(#{
        <<"project_key">> => ProjectKey,
        <<"task_description">> => TaskDesc,
        <<"steps">> => NormalizedSteps,
        <<"timestamp">> => erlang:system_time(second)
    }),
    
    HostBin = case Host of
        H when is_binary(H) -> H;
        H -> iolist_to_binary(H)
    end,
    URL = iolist_to_binary([
        <<"http://">>, HostBin, <<":">>, integer_to_binary(Port),
        <<"/insert">>
    ]),
    
    case http_post(URL, Body, Timeout) of
        {ok, ResponseBody} ->
            try
                Response = jiffy:decode(ResponseBody, [return_maps]),
                case maps:get(<<"success">>, Response, false) of
                    true ->
                        logger:info("vllm_trajrag: inserted ~p steps for ~s",
                                   [length(NormalizedSteps), ProjectKey]),
                        ok;
                    false ->
                        {error, maps:get(<<"error">>, Response, <<"unknown">>)}
                end
            catch
                _:Err -> {error, {parse_failed, Err}}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

normalize_step(Step) when is_map(Step) ->
    %% Accept various input formats and normalize to standard form
    #{
        <<"step_number">> => maps:get(<<"step">>, Step, maps:get(<<"step_number">>, Step, 0)),
        <<"action">> => maps:get(<<"action">>, Step, <<"unknown">>),
        <<"tool">> => maps:get(<<"tool">>, Step, maps:get(<<"tool_name">>, Step, <<>>)),
        <<"input">> => maps:get(<<"input">>, Step, maps:get(<<"tool_input">>, Step, <<>>)),
        <<"output">> => maps:get(<<"output">>, Step, maps:get(<<"result">>, Step, <<>>)),
        <<"success">> => maps:get(<<"success">>, Step, true),
        <<"reasoning">> => maps:get(<<"reasoning">>, Step, <<>>)
    }.

%% ── HTTP Helpers ──────────────────────────────────────────────────────────

http_get(URL, Timeout) ->
    http_request(get, URL, [], <<>>, Timeout).

http_post(URL, Body, Timeout) ->
    http_request(post, URL, [{<<"content-type">>, <<"application/json">>}], Body, Timeout).

http_request(Method, URL, Headers, Body, Timeout) ->
    %% Ensure inets (httpc) is started
    _ = application:ensure_all_started(inets),

    UrlStr = binary_to_list(URL),
    HeadersList = http_req_headers(Headers),
    HttpOptions = [{timeout, Timeout}],
    Options = [],

    Request = case Method of
        get ->
            {UrlStr, HeadersList};
        post ->
            ContentType = case lists:keyfind("content-type", 1, HeadersList) of
                {_, CT} -> CT;
                false -> "application/octet-stream"
            end,
            BodyStr = case Body of
                <<>> -> [];
                B when is_binary(B) -> binary_to_list(B);
                B -> B
            end,
            {UrlStr, HeadersList, ContentType, BodyStr}
    end,

    case httpc:request(Method, Request, HttpOptions, Options) of
        {ok, {{_HttpVsn, Status, _Msg}, _RespHeaders, RespBody}} when Status >= 200, Status < 300 ->
            {ok, iolist_to_binary(RespBody)};
        {ok, {{_HttpVsn, Status, _Msg}, _RespHeaders, _RespBody}} ->
            {error, {http_status, Status}};
        {error, Reason} ->
            {error, {http_error, Reason}}
    end.

http_req_headers(Headers) ->
    [{binary_to_list(K), binary_to_list(V)} || {K, V} <- Headers].
