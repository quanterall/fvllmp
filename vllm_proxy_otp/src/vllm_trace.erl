%%% vllm_trace — reports a traced request's steps inside vllm-proxy (slot
%%% admission, generation) to the stack dashboard's Live Trace collector.
%%%
%%% A request is traced only when it carries an x-fvllmp-trace header,
%%% which pearl-erl adds for traced requests (see pearl_trace there).
%%% Reporting is fire-and-forget from a spawned process on its own httpc
%%% profile, so it can never delay or fail a request; an untraced request
%%% pays one map lookup.
-module(vllm_trace).

-export([id/1, emit/4, result/2]).

%% id(CowboyHeaders) -> TraceId | undefined
id(Headers) when is_map(Headers) ->
    maps:get(<<"x-fvllmp-trace">>, Headers, undefined);
id(_) ->
    undefined.

emit(undefined, _Step, _Status, _Detail) ->
    ok;
emit(Id, Step, Status, Detail) ->
    Event = #{trace_id  => Id,
              component => <<"vllm-proxy">>,
              step      => Step,
              status    => Status,
              detail    => Detail,
              ts        => erlang:system_time(millisecond),
              seq       => erlang:unique_integer([monotonic, positive])},
    Url = vllm_config:get(trace_url, "http://stack-dashboard:8080/api/trace/event"),
    spawn(fun() -> send(Url, Event) end),
    ok.

%% result(TraceId, ExecuteResult) -> ExecuteResult
%% Reports the outcome of vllm_request:execute/4 as the end of the
%% "generate" step. For a streamed reply this is when vLLM's response
%% headers arrived; pearl reports when the stream actually finished.
result(Trace, Result) ->
    case Result of
        {stream, _ConnPid, _StreamRef, Status, _Headers} ->
            emit(Trace, <<"generate">>, <<"ok">>, #{status => Status, streaming => true});
        {ok, Status, _Headers, _Body} when Status >= 200, Status < 300 ->
            emit(Trace, <<"generate">>, <<"ok">>, #{status => Status});
        {ok, Status, _Headers, _Body} ->
            emit(Trace, <<"generate">>, <<"error">>, #{status => Status});
        {error, Reason} ->
            emit(Trace, <<"generate">>, <<"error">>,
                 #{reason => iolist_to_binary(io_lib:format("~p", [Reason]))});
        _ ->
            ok
    end,
    Result.

send(Url, Event) ->
    try
        _ = inets:start(httpc, [{profile, ?MODULE}]),
        httpc:request(post, {Url, [], "application/json", jiffy:encode(Event, [force_utf8])},
                      [{timeout, 2000}, {connect_timeout, 1000}], [], ?MODULE)
    catch
        _:_ -> ok
    end.
