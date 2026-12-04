%%% stack_dashboard_tests — runs tests/agent_simulation.py on demand and
%%% keeps enough state for the UI to monitor and stop it.
%%%
%%% It executes the SAME script a human would run from a shell rather than
%%% reimplementing the suite in Erlang. That is the point: a test runner
%%% that reimplements its tests can drift from them, and then the button in
%%% the UI stops being evidence about the thing you actually ship.
%%%
%%% STOPPING REALLY STOPS IT. Closing an Erlang port does not kill the OS
%%% process it spawned — the child just loses its stdin and keeps running,
%%% which for this suite means it keeps issuing GPU work long after the UI
%%% says "stopped". So stop/0 signals the real OS pid, and only then closes
%%% the port.
-module(stack_dashboard_tests).
-behaviour(gen_server).

-export([start_link/0, run/0, stop_run/0, status/0, log_lines/0, results/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(SCRIPT, "/tests/agent_simulation.py").
-define(PYTHON, "/usr/bin/python3").
-define(OUT_DIR, "/var/lib/stack_dashboard/tests").
-define(JSON_OUT, ?OUT_DIR ++ "/agent_simulation_report.json").
-define(TEXT_OUT, ?OUT_DIR ++ "/agent_simulation_report.txt").
%% The suite is chatty; keep the tail bounded so a long run cannot grow
%% this process without limit.
-define(MAX_LINES, 400).

-record(state, {
    port        = undefined :: port() | undefined,
    os_pid      = undefined :: integer() | undefined,
    started_at  = undefined :: integer() | undefined,
    finished_at = undefined :: integer() | undefined,
    exit_status = undefined :: integer() | undefined,
    stopped_by_user = false :: boolean(),
    lines       = []        :: [binary()]
}).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

run() -> gen_server:call(?MODULE, run, 15000).
stop_run() -> gen_server:call(?MODULE, stop_run, 15000).
status() -> gen_server:call(?MODULE, status, 5000).
log_lines() -> gen_server:call(?MODULE, log_lines, 5000).

%% Read from disk rather than held in memory: the report outlives the run,
%% and survives this process restarting.
results() ->
    case file:read_file(?JSON_OUT) of
        {ok, Bin} ->
            try {ok, jsx:decode(Bin, [return_maps])}
            catch _:_ -> {error, unparseable_report} end;
        {error, Reason} -> {error, Reason}
    end.

init([]) ->
    filelib:ensure_dir(?OUT_DIR ++ "/"),
    {ok, #state{}}.

handle_call(run, _From, #state{port = P} = State) when P =/= undefined ->
    {reply, {error, already_running}, State};
handle_call(run, _From, State) ->
    case filelib:is_regular(?SCRIPT) of
        false ->
            {reply, {error, script_not_found}, State};
        true ->
            Args = [?SCRIPT, "--out", ?JSON_OUT, "--text-out", ?TEXT_OUT],
            try
                Port = open_port({spawn_executable, ?PYTHON},
                                 [{args, Args}, binary, exit_status,
                                  stderr_to_stdout, {line, 4096}]),
                OsPid = case erlang:port_info(Port, os_pid) of
                    {os_pid, Pid} -> Pid;
                    _ -> undefined
                end,
                {reply, {ok, started},
                 State#state{port = Port, os_pid = OsPid,
                             started_at = erlang:system_time(second),
                             finished_at = undefined, exit_status = undefined,
                             stopped_by_user = false, lines = []}}
            catch
                _:Err -> {reply, {error, {spawn_failed, Err}}, State}
            end
    end;

handle_call(stop_run, _From, #state{port = undefined} = State) ->
    {reply, {error, not_running}, State};
handle_call(stop_run, _From, #state{port = Port, os_pid = OsPid} = State) ->
    %% Signal the child first — see the module doc. TERM, not KILL: the
    %% suite has no cleanup to do, but a KILL would also orphan any request
    %% already in flight to vllm_proxy rather than letting it unwind.
    case OsPid of
        undefined -> ok;
        _ -> os:cmd("kill -TERM " ++ integer_to_list(OsPid))
    end,
    catch port_close(Port),
    {reply, {ok, stopped},
     State#state{port = undefined, os_pid = undefined,
                 finished_at = erlang:system_time(second),
                 stopped_by_user = true}};

handle_call(status, _From, State) ->
    Running = State#state.port =/= undefined,
    Reply = #{
        <<"running">>     => Running,
        <<"started_at">>  => null_if_undef(State#state.started_at),
        <<"finished_at">> => null_if_undef(State#state.finished_at),
        <<"exit_status">> => null_if_undef(State#state.exit_status),
        <<"stopped_by_user">> => State#state.stopped_by_user,
        <<"elapsed_s">>   => elapsed(State),
        <<"lines">>       => length(State#state.lines),
        <<"has_report">>  => filelib:is_regular(?JSON_OUT)
    },
    {reply, Reply, State};

handle_call(log_lines, _From, State) ->
    {reply, lists:reverse(State#state.lines), State};

handle_call(_Msg, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

%% {line, _} delivers whole lines; eol vs noeol only says whether the line
%% was truncated, and either way it is worth keeping.
handle_info({Port, {data, {_Flag, Line}}}, #state{port = Port} = State) ->
    {noreply, State#state{lines = cap([Line | State#state.lines])}};
handle_info({Port, {exit_status, Status}}, #state{port = Port} = State) ->
    {noreply, State#state{port = undefined, os_pid = undefined,
                          finished_at = erlang:system_time(second),
                          exit_status = Status}};
handle_info({'EXIT', Port, _Reason}, #state{port = Port} = State) ->
    {noreply, State#state{port = undefined, os_pid = undefined,
                          finished_at = erlang:system_time(second)}};
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, #state{os_pid = OsPid}) when is_integer(OsPid) ->
    %% Don't leave a GPU-consuming child behind if this process dies.
    os:cmd("kill -TERM " ++ integer_to_list(OsPid)),
    ok;
terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

cap(Lines) when length(Lines) > ?MAX_LINES ->
    lists:sublist(Lines, ?MAX_LINES);
cap(Lines) ->
    Lines.

null_if_undef(undefined) -> null;
null_if_undef(V) -> V.

elapsed(#state{started_at = undefined}) -> 0;
elapsed(#state{started_at = S, finished_at = undefined}) ->
    erlang:system_time(second) - S;
elapsed(#state{started_at = S, finished_at = F}) -> F - S.
