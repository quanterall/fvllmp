%%% stack_dashboard_traces — collector behind the Live Trace page.
%%%
%%% pearl-erl, vllm-proxy and hybrid-memory-proxy POST one event per step of
%%% a traced request to /api/trace/event (see pearl_trace, vllm_trace and
%%% hmp_trace in those services). Events are kept in memory per trace id
%%% for the last ?MAX_TRACES traces; the page polls /api/trace/list and
%%% /api/trace/get and rebuilds the state machine and graph from them.
%%%
%%% start_test/3 sends a test request through pearl the way an agent
%%% would, with the trace id preset so the page can follow it from its
%%% first step. It uses its own httpc profile: a generation can take
%%% minutes and must not hold up the dashboard's own 5 s proxy calls.
-module(stack_dashboard_traces).
-behaviour(gen_server).

-export([start_link/0, add/1, list/0, get/1, clear/0, start_test/3, start_test/4]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(TAB, stack_dashboard_traces_ets).
-define(MAX_TRACES, 100).
-define(MAX_EVENTS, 300).
-define(STALLED_MS, 300000).


%% ── Public API ────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

add(#{<<"trace_id">> := Id} = Event) when is_binary(Id), byte_size(Id) > 0,
                                          byte_size(Id) =< 64 ->
    gen_server:cast(?MODULE, {add, Event});
add(_) ->
    ok.

%% Newest first.
list() ->
    Now = erlang:system_time(millisecond),
    Traces = [T || {_Id, T} <- ets:tab2list(?TAB)],
    [summary(T, Now) || T <- lists:sort(fun(A, B) ->
                                            maps:get(first, A) >= maps:get(first, B)
                                        end, Traces)].

get(Id) ->
    case ets:lookup(?TAB, Id) of
        [{_, T}] ->
            #{id      => Id,
              summary => summary(T, erlang:system_time(millisecond)),
              events  => sort_events(maps:get(events, T))};
        [] ->
            undefined
    end.

clear() ->
    gen_server:call(?MODULE, clear).

%% start_test(Prompt, WriteMemory, PearlBaseUrl[, Cwd]) -> TraceId
%% Cwd: the project the request comes from (its cwd line); the Live Trace
%% page offers the test project and FVLLMP itself (code search).
start_test(Prompt, WriteMemory, PearlUrl) ->
    start_test(Prompt, WriteMemory, PearlUrl, <<"/fvllmp/trace-test">>).

start_test(Prompt, WriteMemory, PearlUrl, Cwd) ->
    Id = <<"tr_", (integer_to_binary(rand:uniform(1 bsl 48), 16))/binary>>,
    event(Id, <<"request">>, <<"start">>,
          #{<<"prompt">> => Prompt, <<"write_memory">> => WriteMemory, <<"project">> => Cwd}),
    spawn(fun() -> run_test(Id, Prompt, WriteMemory, PearlUrl, Cwd) end),
    Id.

test_system(Cwd) ->
    <<"cwd: ", Cwd/binary, "\n"
      "This is a test request from the FVLLMP dashboard's Live Trace page. "
      "Answer briefly.">>.

%% ── gen_server ────────────────────────────────────────────────────────────────

init([]) ->
    ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]),
    {ok, #{}}.

handle_call(clear, _From, State) ->
    ets:delete_all_objects(?TAB),
    {reply, ok, State};
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast({add, #{<<"trace_id">> := Id} = Event}, State) ->
    Now = erlang:system_time(millisecond),
    Trace = case ets:lookup(?TAB, Id) of
        [{_, T}] -> T;
        []       -> prune(), #{id => Id, first => Now, events => []}
    end,
    Events = lists:sublist([Event | maps:get(events, Trace)], ?MAX_EVENTS),
    ets:insert(?TAB, {Id, Trace#{last => Now, events => Events}}),
    {noreply, State};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Msg, State) -> {noreply, State}.
terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% ── Internal ──────────────────────────────────────────────────────────────────

prune() ->
    case ets:info(?TAB, size) >= ?MAX_TRACES of
        true ->
            {Oldest, _} = ets:foldl(fun({Id, #{first := F}}, {_, Min} = Acc) ->
                                        case F < Min of
                                            true  -> {Id, F};
                                            false -> Acc
                                        end
                                    end, {undefined, infinity}, ?TAB),
            ets:delete(?TAB, Oldest);
        false ->
            ok
    end.

%% A step is open while it has more "start" events than endings. The trace
%% is done once pearl (or the test client) has responded and nothing is
%% still open, e.g. the memory write that runs after the response.
summary(#{id := Id, first := First, events := Events} = T, Now) ->
    Last = maps:get(last, T, First),
    Sorted = sort_events(Events),
    Balance = lists:foldl(fun(E, Acc) ->
        Key = {field(E, <<"component">>), field(E, <<"step">>)},
        Delta = case field(E, <<"status">>) of <<"start">> -> 1; _ -> -1 end,
        maps:update_with(Key, fun(N) -> N + Delta end, Delta, Acc)
    end, #{}, Sorted),
    Open = [K || {K, N} <- maps:to_list(Balance), N > 0],
    Failed = lists:any(fun(E) -> field(E, <<"status">>) =:= <<"error">> end, Sorted),
    Responded = lists:any(fun(E) -> field(E, <<"step">>) =:= <<"respond">> end, Sorted),
    Status = if
        Failed                     -> <<"error">>;
        Responded, Open =:= []     -> <<"done">>;
        Now - Last > ?STALLED_MS   -> <<"stalled">>;
        true                       -> <<"running">>
    end,
    #{id      => Id,
      first   => First,
      last    => Last,
      events  => length(Events),
      status  => Status,
      project => detail_of(Sorted, <<"received">>, <<"project_key">>),
      route   => detail_of(Sorted, <<"classify">>, <<"route">>),
      query   => detail_of(Sorted, <<"classify">>, <<"query">>)}.

detail_of([], _Step, _Key) ->
    null;
detail_of([E | Rest], Step, Key) ->
    case {field(E, <<"step">>), maps:get(<<"detail">>, E, #{})} of
        {Step, #{Key := V}} -> V;
        _                   -> detail_of(Rest, Step, Key)
    end.

field(E, Key) ->
    maps:get(Key, E, <<>>).

num(E, Key) ->
    case maps:get(Key, E, 0) of
        N when is_number(N) -> N;
        _                   -> 0
    end.

sort_events(Events) ->
    lists:sort(fun(A, B) ->
        {num(A, <<"ts">>), num(A, <<"seq">>)} =< {num(B, <<"ts">>), num(B, <<"seq">>)}
    end, Events).

event(Id, Step, Status, Detail) ->
    add(#{<<"trace_id">>  => Id,
          <<"component">> => <<"client">>,
          <<"step">>      => Step,
          <<"status">>    => Status,
          <<"detail">>    => Detail,
          <<"ts">>        => erlang:system_time(millisecond),
          <<"seq">>       => erlang:unique_integer([monotonic, positive])}).

run_test(Id, Prompt, WriteMemory, PearlUrl, Cwd) ->
    _ = inets:start(httpc, [{profile, ?MODULE}]),
    Headers = [{"x-fvllmp-trace", binary_to_list(Id)} |
               case WriteMemory of
                   true  -> [];
                   false -> [{"x-fvllmp-trace-no-persist", "1"}]
               end] ++ stack_dashboard_http:pearl_auth_headers(),
    Body = jsx:encode(#{<<"max_tokens">> => 300,
                        <<"stream">>     => false,
                        <<"messages">>   => [#{<<"role">> => <<"system">>, <<"content">> => test_system(Cwd)},
                                             #{<<"role">> => <<"user">>,   <<"content">> => Prompt}]}),
    T0 = erlang:monotonic_time(millisecond),
    Result = httpc:request(post, {PearlUrl ++ "/v1/chat/completions", Headers,
                                  "application/json", Body},
                           [{timeout, 300000}, {connect_timeout, 5000}],
                           [{body_format, binary}], ?MODULE),
    Ms = erlang:monotonic_time(millisecond) - T0,
    case Result of
        {ok, {{_, Status, _}, _, RespBody}} when Status >= 200, Status < 300 ->
            event(Id, <<"request">>, <<"ok">>,
                  #{<<"status">> => Status, <<"ms">> => Ms, <<"answer">> => answer(RespBody)});
        {ok, {{_, Status, _}, _, RespBody}} ->
            event(Id, <<"request">>, <<"error">>,
                  #{<<"status">> => Status, <<"ms">> => Ms, <<"body">> => clip(RespBody, 400)});
        {error, Reason} ->
            event(Id, <<"request">>, <<"error">>,
                  #{<<"ms">> => Ms,
                    <<"reason">> => iolist_to_binary(io_lib:format("~p", [Reason]))})
    end.

answer(Body) ->
    try jsx:decode(Body, [return_maps]) of
        #{<<"choices">> := [#{<<"message">> := #{<<"content">> := C}} | _]} when is_binary(C) ->
            clip(C, 800);
        _ ->
            clip(Body, 400)
    catch
        _:_ -> clip(Body, 400)
    end.

clip(Bin, Max) when byte_size(Bin) > Max -> <<(stack_dashboard_utf8:head(Bin, Max))/binary, "...">>;
clip(Bin, _Max) -> Bin.
