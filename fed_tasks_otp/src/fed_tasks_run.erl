%%% fed_tasks_run — one task, start to end, in its own container.
%%%
%%% The container (rootless Docker of this service's user):
%%%   --network none (unless the owner's policy allows it), --read-only with a
%%%   small /tmp, --cap-drop ALL, no-new-privileges, --pids-limit, --cpus,
%%%   --memory, and only the task's work directory: /work/in (read-only) and
%%%   /work/out. After max_seconds it is killed (SYSTEM_ERROR).
%%%
%%% Docker runs through a port. stdout comes back on the port; stderr goes to
%%% a file in the work directory (sh -c 'exec "$@" 2>"$0"': the arguments
%%% are passed as positional parameters, never parsed by the shell).
-module(fed_tasks_run).

-export([run/1, kill/1, container/1, docker_args/3]).

container(Id) -> <<"fedtask-", (binary:part(Id, 0, 13))/binary>>.

docker() ->
    [Exe | Rest] = application:get_env(fed_tasks, docker, ["docker"]),
    {os:find_executable(Exe), Rest}.

kill(Id) ->
    {Exe, Pre} = docker(),
    quick(Exe, Pre ++ ["kill", binary_to_list(container(Id))]).

run(#{<<"id">> := Id, <<"_limits">> := L} = Task) ->
    Work = filename:join(fed_tasks_store:dir("work"), Id),
    Start = fed_tasks_store:now(),
    try
        BytesIn = materialize(Work, maps:get(<<"inputs">>, Task, [])),
        Go = fed_tasks_sched:update(Id, fun(#{<<"state">> := <<"CANCELED">>} = T) -> T;
                                           (T) -> T#{<<"state">> => <<"RUNNING">>} end),
        case Go of
            #{<<"state">> := <<"RUNNING">>} -> execute(Task, L, Work, Start, BytesIn);
            _ -> ok
        end
    catch C:R:St ->
        logger:error("fed_tasks_run ~s: ~p:~p ~p", [Id, C, R, St]),
        fed_tasks_sched:update(Id, fun(T) -> finish(T, <<"SYSTEM_ERROR">>, #{<<"start_time">> => Start,
            <<"system_logs">> => [iolist_to_binary(io_lib:format("~p: ~0p", [C, R]))]}) end)
    after
        file:del_dir_r(Work)
    end.

execute(#{<<"id">> := Id} = Task, L, Work, Start, BytesIn) ->
    [Ex] = maps:get(<<"executors">>, Task),
    {Exe, Pre} = docker(),
    ErrFile = filename:join(Work, "stderr"),
    Args = Pre ++ docker_args(Id, Ex, #{limits => L, work => Work}),
    T0 = erlang:monotonic_time(millisecond),
    Port = open_port({spawn_executable, "/bin/sh"},
                     [binary, exit_status, use_stdio, hide,
                      {args, ["-c", "exec \"$@\" 2>\"$0\"", ErrFile, Exe | Args]}]),
    Max = round(maps:get(<<"max_seconds">>, L) * 1000),
    {Code, Out, TimedOut} = collect(Port, Id, erlang:monotonic_time(millisecond) + Max, [], false),
    Secs = (erlang:monotonic_time(millisecond) - T0) / 1000,
    Err = case file:read_file(ErrFile) of {ok, E} -> E; _ -> <<>> end,
    Outputs = [O || Spec <- maps:get(<<"outputs">>, Task, []), O <- [output(Work, Spec)], O =/= none],
    [fed_tasks_blobs:own(H, maps:get(<<"_source">>, Task, #{})) || #{<<"url">> := <<"sha256:", H/binary>>} <- Outputs],
    Cut = application:get_env(fed_tasks, log_cut, 16000),
    Log = #{<<"start_time">> => Start, <<"end_time">> => fed_tasks_store:now(),
            <<"logs">> => [#{<<"start_time">> => Start, <<"end_time">> => fed_tasks_store:now(),
                             <<"exit_code">> => Code, <<"stdout">> => tail(Out, Cut), <<"stderr">> => tail(Err, Cut)}],
            <<"outputs">> => Outputs,
            <<"system_logs">> => [iolist_to_binary(io_lib:format("killed after the node's limit of ~p s",
                                                                 [maps:get(<<"max_seconds">>, L)])) || TimedOut]},
    Usage = #{<<"seconds">> => round1(Secs), <<"cpu_seconds">> => round1(Secs * maps:get(<<"cpu">>, L)),
              <<"ram_gb_seconds">> => round1(Secs * maps:get(<<"ram_gb">>, L)),
              <<"gpu_seconds">> => case maps:get(<<"gpu">>, L, false) of true -> round1(Secs); _ -> 0 end,
              <<"bytes_in">> => BytesIn,
              <<"bytes_out">> => lists:sum([binary_to_integer(maps:get(<<"size_bytes">>, O)) || O <- Outputs])},
    %% Charged (docs/TASKS-DESIGN.md section 6): what the task's own code
    %% used, also when it fails or runs past the node's limit, or when its
    %% application cancels it. Not what this node loses: a SYSTEM_ERROR of
    %% its own (a restart, a runner crash) never gets here with usage.
    %% Task credits (decision D5): the node that ran another node's task
    %% counts them as given to it, on its two-sided ledger in vllm-proxy.
    case maps:get(<<"_source">>, Task, #{}) of
        #{<<"kind">> := <<"peer">>, <<"member">> := M} -> fed_tasks_remote:ledger(given, M, Id, Usage);
        _ -> ok
    end,
    fed_tasks_sched:update(Id, fun(#{<<"state">> := <<"CANCELED">>} = T) ->
                                       T#{<<"logs">> => [Log], <<"usage">> => Usage#{<<"charged">> => true}};
                                  (T) ->
                                       State = if TimedOut -> <<"SYSTEM_ERROR">>;
                                                  Code =:= 0 -> <<"COMPLETE">>;
                                                  true -> <<"EXECUTOR_ERROR">> end,
                                       (finish(T, State, Log))#{<<"usage">> => Usage#{<<"charged">> => true}}
                               end).

docker_args(Id, Ex, #{limits := L, work := Work}) ->
    Env = [["-e", binary_to_list(<<K/binary, "=", V/binary>>)]
           || {K, V} <- maps:to_list(maps:get(<<"env">>, Ex, #{})), is_binary(V),
              re:run(K, <<"^[A-Za-z_][A-Za-z0-9_]*$">>) =/= nomatch],
    ["run", "--rm", "--name", binary_to_list(container(Id)),
     "--network", case maps:get(<<"network">>, L) of true -> "bridge"; false -> "none" end,
     "--read-only", "--tmpfs", "/tmp:rw,size=256m",
     "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--pids-limit", "256",
     "--cpus", num(maps:get(<<"cpu">>, L))]
    ++ ["--gpus" || maps:get(<<"gpu">>, L, false) =:= true]
    ++ ["all" || maps:get(<<"gpu">>, L, false) =:= true]
    ++ [
     "--memory", integer_to_list(round(maps:get(<<"ram_gb">>, L) * 1024)) ++ "m",
     "-v", str(Work) ++ "/in:/work/in:ro", "-v", str(Work) ++ "/out:/work/out:rw",
     "-w", binary_to_list(maps:get(<<"workdir">>, Ex, <<"/work">>))]
    ++ lists:append(Env)
    ++ [binary_to_list(maps:get(<<"image">>, Ex)) | [binary_to_list(C) || C <- maps:get(<<"command">>, Ex)]].

collect(Port, Id, Deadline, Acc, TimedOut) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, D}} -> collect(Port, Id, Deadline, [Acc, D], TimedOut);
        {Port, {exit_status, Code}} -> {Code, iolist_to_binary(Acc), TimedOut}
    after (if TimedOut -> 30000; true -> Left end) ->
        case TimedOut of
            false -> kill(Id), collect(Port, Id, Deadline, Acc, true);
            true -> catch port_close(Port), {124, iolist_to_binary(Acc), true}
        end
    end.

%% materialize(Work, Inputs) -> bytes placed in /work/in
materialize(Work, Inputs) ->
    ok = filelib:ensure_path(filename:join(Work, "in")),
    ok = filelib:ensure_path(filename:join(Work, "out")),
    %% Writable by the container's user whoever it maps to: with --cap-drop
    %% ALL even the container's root cannot write a directory it does not own
    %% (under a rootful Docker). It lies inside this service's own state
    %% directory, which no one else can enter.
    ok = file:change_mode(filename:join(Work, "out"), 8#777),
    lists:sum([begin
         <<"/work/", Rel/binary>> = maps:get(<<"path">>, I),
         Dest = filename:join(Work, Rel),
         ok = filelib:ensure_dir(Dest),
         case I of
             #{<<"content">> := C} -> ok = file:write_file(Dest, C), byte_size(C);
             #{<<"url">> := <<"sha256:", Hex/binary>>} ->
                 {ok, N} = file:copy(fed_tasks_store:blob_path(Hex), Dest),
                 N
         end
     end || I <- Inputs]).

output(Work, #{<<"path">> := <<"/work/", Rel/binary>> = Path}) ->
    case file:read_file(filename:join(Work, Rel)) of
        {ok, Data} -> #{<<"path">> => Path, <<"url">> => <<"sha256:", (fed_tasks_store:put_blob(Data))/binary>>,
                        <<"size_bytes">> => integer_to_binary(byte_size(Data))};
        _ -> none
    end;
output(_, _) ->
    none.

finish(T, State, Log) ->
    T#{<<"state">> => State, <<"logs">> => [Log]}.

quick(Exe, Args) ->
    Port = open_port({spawn_executable, Exe}, [exit_status, stderr_to_stdout, hide, {args, Args}]),
    quick_wait(Port).

quick_wait(Port) ->
    receive
        {Port, {data, _}} -> quick_wait(Port);
        {Port, {exit_status, C}} -> C
    after 30000 -> catch port_close(Port), timeout
    end.

tail(Bin, N) when byte_size(Bin) =< N -> Bin;
tail(Bin, N) -> fed_tasks_utf8:tail(Bin, N).

num(N) when is_integer(N) -> integer_to_list(N);
num(N) -> float_to_list(float(N), [{decimals, 2}, compact]).

round1(F) -> round(F * 10) / 10.

str(B) when is_binary(B) -> binary_to_list(B);
str(L) -> L.
