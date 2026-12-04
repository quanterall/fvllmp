%%% hmp_trace — reports a traced request's memory reads and writes to the
%%% stack dashboard's Live Trace collector.
%%%
%%% A request is traced only when it carries an x-fvllmp-trace header,
%%% which pearl-erl adds for traced requests (see pearl_trace there).
%%% Reporting is fire-and-forget from a spawned process on its own httpc
%%% profile, so it can never delay or fail a memory call.
-module(hmp_trace).

-export([id/1, emit/4, result/3]).

%% id(CowboyReq) -> TraceId | undefined
id(Req) ->
    cowboy_req:header(<<"x-fvllmp-trace">>, Req).

emit(undefined, _Step, _Status, _Detail) ->
    ok;
emit(Id, Step, Status, Detail) ->
    Event = #{trace_id  => Id,
              component => <<"hybrid-memory-proxy">>,
              step      => Step,
              status    => Status,
              detail    => Detail,
              ts        => erlang:system_time(millisecond),
              seq       => erlang:unique_integer([monotonic, positive])},
    Url = application:get_env(hybrid_memory_proxy, trace_url,
                              "http://stack-dashboard:8080/api/trace/event"),
    spawn(fun() -> send(Url, Event) end),
    ok.

%% result(TraceId, Step, RoutingManagerResult) — reports the end of Step.
result(Trace, Step, Result) ->
    case Result of
        {ok, R} ->
            emit(Trace, Step, <<"ok">>, count(R));
        Error ->
            emit(Trace, Step, <<"error">>,
                 #{reason => iolist_to_binary(io_lib:format("~p", [Error]))})
    end.

%% task_memory returns scored records; mem0 returns an already-formatted
%% {context, count}. The scores show how related the results really are.
count(#{<<"results">> := L}) when is_list(L) ->
    case [S || #{<<"score">> := S} <- L, is_number(S)] of
        []     -> #{results => length(L)};
        Scores -> #{results => length(L), top_score => lists:max(Scores),
                    low_score => lists:min(Scores)}
    end;
count(#{<<"count">> := N} = R) when is_integer(N) ->
    maps:merge(maps:merge(#{results => N}, context_bytes(R)), score_range(R));
count(L) when is_list(L) ->
    #{results => length(L)};
count(R) when is_map(R) ->
    context_bytes(R);
count(_) ->
    #{}.

context_bytes(#{<<"context">> := C}) when is_binary(C) -> #{context_bytes => byte_size(C)};
context_bytes(_)                                        -> #{}.

%% mem0 and letta return the scores of the rows they kept.
score_range(#{<<"scores">> := [_ | _] = S}) -> #{top_score => lists:max(S), low_score => lists:min(S)};
score_range(_)                               -> #{}.

send(Url, Event) ->
    try
        _ = inets:start(httpc, [{profile, ?MODULE}]),
        httpc:request(post, {Url, [], "application/json", jsx:encode(Event)},
                      [{timeout, 2000}, {connect_timeout, 1000}], [], ?MODULE)
    catch
        _:_ -> ok
    end.
