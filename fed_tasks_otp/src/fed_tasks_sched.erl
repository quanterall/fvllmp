%%% fed_tasks_sched — admits, places, starts, mirrors, cancels and records tasks.
%%%
%%% Every change to a task's state goes through this process (update/2), so a
%%% cancel and a task finishing cannot overwrite each other.
%%%
%%% Where a task runs (docs/TASKS-DESIGN.md, node-to-node trust):
%%%   - from a PEER: here, or not at all (that node already chose this one);
%%%   - from a LOCAL application: here, when its image is on this node's list
%%%     and there is room; otherwise, if the application may federate, on a
%%%     peer that accepts this node's tasks (fed_tasks_remote:place/1); else it
%%%     waits. A task placed on a peer is mirrored here until it ends, and its
%%%     outputs are fetched into this node's store.
%%%
%%% Admission here: oldest first, within the node's and the source's
%%% concurrency limits, and while keep_free_gb plus the task's ram_gb stay free
%%% for the models.
-module(fed_tasks_sched).
-behaviour(gen_server).

-export([expire_now/0, expire_data_now/0, start_link/0, create/2, cancel/2, update/2, running/0, mem_available_gb/0, terminal/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TERMINAL, [<<"COMPLETE">>, <<"EXECUTOR_ERROR">>, <<"SYSTEM_ERROR">>, <<"CANCELED">>]).
-define(TICK, 1000).
-define(RETRY_PLACE_S, 30).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% create(Source, Task) -> {ok, Id} | {refused, Why}
create(Source, Task) ->
    gen_server:call(?MODULE, {create, Source, Task}, 30000).

%% cancel(Who, Id) -> ok | not_found. Who: a source (its own tasks) or owner.
cancel(Who, Id) ->
    gen_server:call(?MODULE, {cancel, Who, Id}).

update(Id, Fun) ->
    gen_server:call(?MODULE, {update, Id, Fun}, 30000).

running() ->
    gen_server:call(?MODULE, running).

terminal(State) -> lists:member(State, ?TERMINAL).

%% ── gen_server ──────────────────────────────────────────────────────────────

init([]) ->
    process_flag(trap_exit, true),
    ets:new(fed_tasks_pulls, [named_table, public, set]),   %% fed_tasks_owner: image pulls
    recover(),
    fed_tasks_store:index(),
    catch ets:new(fed_tasks_labels, [named_table, public, set]),
    _ = fed_tasks_blobs:backfill(),
    erlang:send_after(?TICK, self(), tick),
    self() ! expire,
    %% running: Id => {Pid, Ref, SourceKey}  (containers here)
    %% busy:    Id => Pid                     (placing or polling a forward)
    %% next_try: Id => unix seconds           (a placement that found no peer)
    {ok, #{running => #{}, busy => #{}, next_try => #{}}}.

handle_call({create, Source, Task}, _From, S) ->
    case {fed_tasks_policy:check(Source, Task), already(Source, Task)} of
        {{ok, _}, {ok, Existing}} ->
            %% The sending node retried a submission that had arrived (its
            %% answer was lost): the same task, not a copy.
            {reply, {ok, Existing}, S};
        {{ok, Limits}, none} ->
            Id = uuid(),
            T = #{<<"id">> => Id, <<"state">> => <<"QUEUED">>, <<"creation_time">> => fed_tasks_store:now(),
                  <<"name">> => maps:get(<<"name">>, Task), <<"description">> => maps:get(<<"description">>, Task),
                  <<"inputs">> => maps:get(<<"inputs">>, Task, []), <<"outputs">> => maps:get(<<"outputs">>, Task, []),
                  <<"resources">> => maps:get(<<"resources">>, Task, #{}),
                  <<"executors">> => maps:get(<<"executors">>, Task),
                  <<"tags">> => maps:get(<<"tags">>, Task, #{}),
                  <<"_source">> => fed_tasks_auth:source_map(Source), <<"_limits">> => Limits},
            fed_tasks_store:save(T),
            [fed_tasks_blobs:touch(H) || #{<<"url">> := <<"sha256:", H/binary>>} <- maps:get(<<"inputs">>, T)],
            self() ! kick,
            {reply, {ok, Id}, S};
        {Refused, _} ->
            {reply, Refused, S}
    end;
handle_call({cancel, Who, Id}, _From, #{running := R} = S) ->
    case fed_tasks_store:load(Id) of
        #{<<"state">> := State, <<"_source">> := Src} = T ->
            case Who =:= owner orelse owns(Who, Src) of
                false -> {reply, not_found, S};
                true ->
                    case terminal(State) of
                        true -> ok;
                        false ->
                            fed_tasks_store:save(T#{<<"state">> => <<"CANCELED">>}),
                            maps:is_key(Id, R) andalso fed_tasks_run:kill(Id),
                            case T of
                                #{<<"_placement">> := Pl} -> spawn(fun() -> fed_tasks_remote:cancel(Pl) end);
                                _ -> ok
                            end
                    end,
                    {reply, ok, S}
            end;
        _ ->
            {reply, not_found, S}
    end;
handle_call({update, Id, Fun}, _From, S) ->
    Reply = case fed_tasks_store:load(Id) of
                undefined -> undefined;
                T -> fed_tasks_store:save(Fun(T))
            end,
    {reply, Reply, S};
handle_call(running, _From, #{running := R} = S) ->
    {reply, maps:keys(R), S};
handle_call(_Msg, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(tick, S) ->
    erlang:send_after(?TICK, self(), tick),
    {noreply, mirror(start_queued(S))};
%% A new task: look at the queue now, without starting another timer (a
%% second `tick` here would schedule its own next tick, one chain more per
%% task, until the scheduler did nothing else).
handle_info(kick, S) ->
    {noreply, mirror(start_queued(S))};
handle_info(expire, S) ->
    erlang:send_after(3600 * 1000, self(), expire),
    expire_now(),
    expire_data_now(),
    {noreply, S};
handle_info({placed, Id, Result}, #{busy := B, next_try := NT} = S) ->
    S1 = S#{busy := maps:remove(Id, B)},
    case Result of
        {ok, Peer, Rid} ->
            update_now(Id, fun(#{<<"state">> := <<"CANCELED">>} = T) ->
                                   spawn(fun() -> fed_tasks_remote:cancel(#{<<"peer">> => Peer, <<"remote_id">> => Rid}) end),
                                   T;
                              (T) ->
                                   (maps:remove(<<"placement_note">>, T))#{<<"state">> => <<"INITIALIZING">>,
                                      <<"_placement">> => #{<<"peer">> => Peer, <<"remote_id">> => Rid}}
                           end),
            {noreply, S1};
        {error, Why} ->
            update_now(Id, fun(T) -> T#{<<"placement_note">> => iolist_to_binary(io_lib:format("~0p", [Why]))} end),
            {noreply, S1#{next_try := NT#{Id => erlang:system_time(second) + ?RETRY_PLACE_S}}}
    end;
handle_info({polled, Id}, #{busy := B} = S) ->
    {noreply, S#{busy := maps:remove(Id, B)}};
handle_info({'DOWN', _Ref, process, Pid, Reason}, #{running := R, busy := B} = S) ->
    case [Id || {Id, {P, _, _}} <- maps:to_list(R), P =:= Pid] of
        [Id] ->
            case fed_tasks_store:load(Id) of
                #{<<"state">> := St} = T ->
                    terminal(St) orelse
                        fed_tasks_store:save(T#{<<"state">> => <<"SYSTEM_ERROR">>,
                                                <<"logs">> => [#{<<"system_logs">> =>
                                                    [iolist_to_binary(io_lib:format("runner ended: ~0p", [Reason]))]}]});
                _ -> ok
            end,
            {noreply, S#{running := maps:remove(Id, R)}};
        _ ->
            {noreply, S#{busy := maps:filter(fun(_, P) -> P =/= Pid end, B)}}
    end;
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

update_now(Id, Fun) ->
    case fed_tasks_store:load(Id) of
        undefined -> ok;
        T -> fed_tasks_store:save(Fun(T))
    end.

owns({local, App}, #{<<"kind">> := <<"local">>, <<"app">> := App}) -> true;
owns({peer, M, _}, #{<<"kind">> := <<"peer">>, <<"member">> := M}) -> true;
owns(_, _) -> false.

src_key(#{<<"kind">> := <<"local">>, <<"app">> := A}) -> {local, A};
src_key(#{<<"kind">> := <<"peer">>, <<"member">> := M}) -> {peer, M, <<>>}.

%% ── placement and admission ─────────────────────────────────────────────────

start_queued(S) ->
    Queued = lists:sort(fun(A, B) -> maps:get(<<"creation_time">>, A) =< maps:get(<<"creation_time">>, B) end,
                        [T || #{<<"state">> := <<"QUEUED">>} = T <- fed_tasks_store:open()]),
    lists:foldl(fun maybe_start/2, S, Queued).

maybe_start(#{<<"id">> := Id, <<"_source">> := Src, <<"_limits">> := L} = T,
            #{running := R, busy := B, next_try := NT} = S) ->
    Here = maps:get(<<"here">>, L, false) andalso room(src_key(Src), L, R),
    Fed = maps:get(<<"federate">>, L, false) andalso not maps:is_key(Id, B)
          andalso maps:get(Id, NT, 0) =< erlang:system_time(second),
    if
        Here ->
            T1 = fed_tasks_store:save(T#{<<"state">> => <<"INITIALIZING">>}),
            {Pid, Ref} = spawn_monitor(fed_tasks_run, run, [T1]),
            S#{running := R#{Id => {Pid, Ref, src_key(Src)}}};
        Fed ->
            Me = self(),
            Pid = spawn(fun() -> Me ! {placed, Id, fed_tasks_remote:place(T)} end),
            S#{busy := B#{Id => Pid}};
        true ->
            S
    end;
maybe_start(_, S) ->
    S.

room(Key, L, R) ->
    Pol = fed_tasks_policy:read(),
    Rules = case fed_tasks_policy:rules(Key) of M when is_map(M) -> M; _ -> #{} end,
    Mine = length([x || {_, {_, _, K}} <- maps:to_list(R), same_source(K, Key)]),
    maps:size(R) < fed_tasks_policy:num(<<"max_concurrent">>, Pol)
        andalso Mine < max(fed_tasks_policy:num(<<"max_concurrent">>, Rules), 1)
        andalso mem_available_gb() - maps:get(<<"ram_gb">>, L) >= keep_free(Pol)
        andalso gpu_room(L, R, Pol).

%% A GPU task (decision D4) waits while gpu_max_tasks GPU tasks run here.
gpu_room(#{<<"gpu">> := true}, R, Pol) ->
    Running = length([Id || Id <- maps:keys(R),
                            #{<<"_limits">> := #{<<"gpu">> := true}} <- [fed_tasks_store:load(Id)]]),
    Running < fed_tasks_policy:num(<<"gpu_max_tasks">>, Pol);
gpu_room(_, _, _) ->
    true.

same_source({local, A}, {local, A}) -> true;
same_source({peer, M, _}, {peer, M, _}) -> true;
same_source(_, _) -> false.

%% ── mirroring tasks placed on peers ─────────────────────────────────────────

mirror(#{busy := B} = S) ->
    Forwarded = [T || #{<<"_placement">> := _, <<"state">> := St, <<"id">> := Id} = T <- fed_tasks_store:open(),
                      not terminal(St), not maps:is_key(Id, B)],
    lists:foldl(fun(#{<<"id">> := Id} = T, Acc = #{busy := Busy}) ->
                        Me = self(),
                        Pid = spawn(fun() -> poll_one(T), Me ! {polled, Id} end),
                        Acc#{busy := Busy#{Id => Pid}}
                end, S, Forwarded).

poll_one(#{<<"id">> := Id, <<"_placement">> := #{<<"peer">> := Peer} = Pl} = Local) ->
    case fed_tasks_remote:poll(Pl) of
        {ok, #{<<"state">> := RS} = Remote} ->
            Done = terminal(RS),
            Fetched = case Done andalso RS =:= <<"COMPLETE">> of
                          true -> fed_tasks_remote:fetch_outputs(Peer, Remote);
                          false -> ok
                      end,
            %% The outputs fetched here are the local application's.
            case Fetched =:= ok andalso Done of
                true -> [fed_tasks_blobs:own(H, maps:get(<<"_source">>, Local, #{}))
                         || #{<<"outputs">> := Os} <- maps:get(<<"logs">>, Remote, []),
                            #{<<"url">> := <<"sha256:", H/binary>>} <- Os];
                false -> ok
            end,
            update(Id, fun(#{<<"state">> := <<"CANCELED">>} = T) -> T;
                          (T) when not Done -> T#{<<"state">> => RS};
                          (T) ->
                              State = case Fetched of ok -> RS; _ -> <<"SYSTEM_ERROR">> end,
                              Logs = maps:get(<<"logs">>, Remote, []) ++
                                  [#{<<"system_logs">> => [iolist_to_binary(io_lib:format(
                                        "outputs could not be fetched from ~s: ~0p", [Peer, Fetched]))]}
                                   || Fetched =/= ok],
                              T#{<<"state">> => State, <<"logs">> => Logs,
                                 <<"usage">> => (maps:get(<<"usage">>, Remote, #{}))#{
                                                    <<"ran_on">> => Peer,
                                                    <<"ran_on_label">> => fed_tasks_remote:peer_label(Peer)}}
                      end),
            %% Task credits (D5): received from the node it ran on, once,
            %% when it ended there (an ended task is not polled again).
            case {Done, maps:get(<<"usage">>, Remote, undefined)} of
                {true, #{<<"charged">> := true} = U} -> fed_tasks_remote:ledger(received, Peer, Id, U);
                _ -> ok
            end;
        {error, Why} ->
            logger:info("fed_tasks_sched: ~s on ~s not polled: ~0p", [Id, Peer, Why])
    end.

keep_free(Pol) ->
    case maps:get(<<"keep_free_gb">>, Pol, 16) of N when is_number(N) -> N; _ -> 16 end.

mem_available_gb() ->
    case file:read_file("/proc/meminfo") of
        {ok, B} ->
            case re:run(B, <<"MemAvailable:\\s+(\\d+) kB">>, [{capture, all_but_first, binary}]) of
                {match, [K]} -> binary_to_integer(K) / 1048576;
                _ -> 0.0
            end;
        _ -> 0.0
    end.

%% After a restart: a container that was mid-run is lost (say so); a task on
%% a peer is still there, and mirroring resumes.
recover() ->
    [fed_tasks_store:save(T#{<<"state">> => <<"SYSTEM_ERROR">>,
                             <<"logs">> => [#{<<"system_logs">> =>
                                 [<<"the node's task service restarted during the run">>]}]})
     || #{<<"state">> := St} = T <- fed_tasks_store:all(),
        St =:= <<"INITIALIZING">> orelse St =:= <<"RUNNING">>,
        not maps:is_key(<<"_placement">>, T)],
    ok.

%% expire_now() -> {Removed, Archived}: finished tasks whose record was last
%% written more than keep_tasks_days ago (policy, default 30) are removed.
%% Their usage goes into the usage archive first (fed_tasks_usage), so what
%% each application and peer used here is never lost. Safe to repeat and to
%% interrupt: the archive keeps the ids it counted until their records are
%% removed, and never counts one twice.
expire_now() ->
    Days = case maps:get(<<"keep_tasks_days">>, fed_tasks_policy:read(), 30) of
               N when is_number(N), N > 0 -> N;
               _ -> 30
           end,
    Cutoff = erlang:system_time(second) - round(Days * 86400),
    Old = [T || #{<<"id">> := Id, <<"state">> := St} = T <- fed_tasks_store:all(),
                fed_tasks_store:terminal(St), M <- [fed_tasks_store:modified(Id)], M > 0, M =< Cutoff],
    Archived = fed_tasks_usage:archive(Old),
    [fed_tasks_store:remove(Id) || #{<<"id">> := Id} <- Old],
    fed_tasks_usage:archived_removed(),
    Old =/= [] andalso logger:notice("fed_tasks_sched: ~p finished task(s) older than ~p days removed, ~p newly archived",
                                     [length(Old), Days, Archived]),
    {length(Old), Archived}.

%% expire_data_now() -> {Removed, Bytes}: data that no stored task names and
%% that nobody used for keep_data_days (policy, default 30) is removed
%% (fed_tasks_blobs:expire/1). After expire_now/0, so the tasks that just went
%% no longer keep their data.
expire_data_now() ->
    Days = case maps:get(<<"keep_data_days">>, fed_tasks_policy:read(), 30) of
               N when is_number(N), N > 0 -> N;
               _ -> 30
           end,
    {Removed, Bytes} = R = fed_tasks_blobs:expire(Days),
    Removed > 0 andalso logger:notice("fed_tasks_sched: ~p data object(s), ~p bytes, unused for ~p days removed",
                                      [Removed, Bytes, Days]),
    R.

%% already(Source, Task) -> {ok, Id} | none: a peer's task carries the sending
%% node's own id in tags.fvllmp_origin (fed_tasks_remote); a second submission
%% of it from the same member is the same task.
already({peer, M, _}, #{<<"tags">> := #{<<"fvllmp_origin">> := O}}) when is_binary(O), O =/= <<>> ->
    case [Id || #{<<"id">> := Id, <<"_source">> := #{<<"kind">> := <<"peer">>, <<"member">> := M2},
                  <<"tags">> := #{<<"fvllmp_origin">> := O2}} <- fed_tasks_store:all(), M2 =:= M, O2 =:= O] of
        [Id | _] -> {ok, Id};
        [] -> none
    end;
already(_, _) -> none.

uuid() ->
    <<A:32, B:16, C:16, D:16, E:48>> = crypto:strong_rand_bytes(16),
    list_to_binary(io_lib:format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b",
                                 [A, B, (C band 16#0fff) bor 16#4000, (D band 16#3fff) bor 16#8000, E])).
