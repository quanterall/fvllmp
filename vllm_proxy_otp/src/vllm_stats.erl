%%% vllm_stats — atomic counters + last-value metrics via ETS.
%%% Writes go through the gen_server (serialised).
%%% Reads hit ETS directly (lock-free, concurrent-safe).
%%%
%%% Per-project usage lives in a second table, written by vllm_scheduler:
%%% it is the one place every generation passes through, whichever path it
%%% came in on (local, peer, federation fallback). Rows are keyed by
%%% project_key with the project name stored alongside, because
%%% resource_profiles are keyed by name while pearl and the memory stores
%%% key by project_key. That table is saved to project_stats_file (on the
%%% proxy_state volume) every ?PERSIST_MS and at shutdown, and loaded at
%%% startup, so usage accumulates across restarts; projects_since/0 says
%%% since when.
-module(vllm_stats).
-behaviour(gen_server).

-export([start_link/0,
         increment/1,
         set/2,
         get/1,
         all/0]).
-export([project_hit/2,
         project_add/3,
         projects/0,
         projects_since/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(TAB, vllm_stats_ets).
-define(PROJECT_TAB, vllm_project_stats_ets).
-define(PERSIST_MS, 60000).

-define(COUNTERS, [
    requests,
    vllm_attempts,
    compactions,
    thinking_strips,
    tool_truncations,
    tool_use_truncations,
    old_text_truncations,
    overflow_retries,
    proactive_compactions,
    reactive_compactions,
    max_tokens_stops,
    request_crashes,
    federated_requests,
    federated_requests_received,
    federation_fallback_to_local
]).

%% requests       — generation requests that asked the scheduler for a slot
%% queued         — of those, how many had to wait
%% queue_timeouts — waited past queue_timeout_ms and got a 503
%% wait_ms        — total time spent waiting for a slot
%% slot_ms        — total time holding a slot: the project's real share
%%                  of generation capacity
%% tokens_in      — prompt tokens vLLM reported for this project's requests
%% tokens_out     — generated tokens, likewise
%%
%% The token counters are vLLM's OWN usage figures, not this proxy's
%% estimate: chars_per_token is calibrated for compaction thresholds, which
%% is a different job from saying what the work cost. They accumulate the
%% authoritative number reported per request.
%%
%% Streaming needs care and gets it in vllm_handler: output_tokens is
%% re-reported, larger each time, across message_delta events, so adding
%% every value seen would count one response many times over. The handler
%% keeps the latest and commits once, when the stream ends.
-define(PROJECT_COUNTERS, [requests, queued, queue_timeouts, wait_ms, slot_ms,
                           tokens_in, tokens_out]).

%% ── Public API ────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Atomically increment a counter by 1.
increment(Key) ->
    ets:update_counter(?TAB, Key, {2, 1}, {Key, 0}).

%% Set an arbitrary value (last-seen token counts, pct, etc.)
set(Key, Value) ->
    ets:insert(?TAB, {Key, Value}).

%% Read one metric.
get(Key) ->
    case ets:lookup(?TAB, Key) of
        [{Key, Val}] -> Val;
        []           -> 0
    end.

%% Return all metrics as a map.
all() ->
    maps:from_list([{K, V} || {K, V} <- ets:tab2list(?TAB)]).

%% project_hit(ProjectKey, ProjectName) — a generation request arrived.
%% Like every per-project call, never raises: the scheduler must not go
%% down over a statistic.
project_hit(ProjectKey, ProjectName) ->
    try
        ets:insert(?PROJECT_TAB, [{{ProjectKey, project_name}, ProjectName},
                                  {{ProjectKey, last_seen}, erlang:system_time(second)}]),
        project_add(ProjectKey, requests, 1)
    catch
        _:_ -> ok
    end.

%% project_add(ProjectKey, Counter, N) — Counter is one of ?PROJECT_COUNTERS.
project_add(ProjectKey, Counter, N) ->
    try
        ets:update_counter(?PROJECT_TAB, {ProjectKey, Counter}, {2, N},
                           {{ProjectKey, Counter}, 0}),
        ok
    catch
        _:_ -> ok
    end.

%% projects() -> [#{project_key, project_name, last_seen, requests, ...}]
projects() ->
    try
        ByKey = lists:foldl(fun({{Key, Field}, Val}, Acc) ->
            maps:update_with(Key, fun(M) -> M#{Field => Val} end, #{Field => Val}, Acc)
        end, #{}, ets:tab2list(?PROJECT_TAB)),
        Zeros = maps:from_list([{C, 0} || C <- ?PROJECT_COUNTERS]),
        [maps:merge(Zeros, M#{project_key => Key}) || {Key, M} <- maps:to_list(ByKey)]
    catch
        _:_ -> []
    end.

%% Unix time since which the per-project counters have been accumulating.
projects_since() ->
    case ets:lookup(?TAB, projects_since) of
        [{_, Since}] -> Since;
        []           -> 0
    end.

%% ── gen_server ────────────────────────────────────────────────────────────────

init([]) ->
    %% So terminate/2 runs, and saves, when the supervisor shuts us down.
    process_flag(trap_exit, true),
    ?TAB = ets:new(?TAB, [
        named_table, public,
        {read_concurrency,  true},
        {write_concurrency, true}
    ]),
    ?PROJECT_TAB = ets:new(?PROJECT_TAB, [
        named_table, public,
        {read_concurrency,  true},
        {write_concurrency, true}
    ]),
    %% Initialise all counters to 0
    [ets:insert(?TAB, {C, 0}) || C <- ?COUNTERS],
    Now = erlang:system_time(second),
    ets:insert(?TAB, {start_time,        Now}),
    ets:insert(?TAB, {projects_since,    Now}),
    ets:insert(?TAB, {last_input_tokens, 0}),
    ets:insert(?TAB, {last_model_max,    140000}),
    ets:insert(?TAB, {last_estimated_tokens, 0}),
    ets:insert(?TAB, {last_real_output_tokens, 0}),
    load_projects(),
    erlang:send_after(?PERSIST_MS, self(), persist),
    {ok, #{}}.

%% The gen_server holds the ETS tables alive and saves the per-project
%% table. All other reads/writes go directly to ETS for speed.
handle_call(_Msg, _From, State) -> {reply, ok, State}.
handle_cast(_Msg, State)        -> {noreply, State}.

handle_info(persist, State) ->
    save_projects(),
    erlang:send_after(?PERSIST_MS, self(), persist),
    {noreply, State};
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    save_projects(),
    ok.

code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% ── Internal ──────────────────────────────────────────────────────────────────

projects_file() ->
    vllm_config:get(project_stats_file, "/app/state/project_stats.config").

%% Temp file + rename, so a crash mid-write never leaves a file the next
%% startup would reject. Never raises: losing a minute of statistics is
%% better than taking the proxy down.
save_projects() ->
    try
        Path = projects_file(),
        Tmp = Path ++ ".tmp",
        Term = #{since => projects_since(), rows => ets:tab2list(?PROJECT_TAB)},
        ok = file:write_file(Tmp, io_lib:format("~p.~n", [Term])),
        ok = file:rename(Tmp, Path)
    catch
        Class:Reason ->
            logger:warning("vllm_stats: could not save per-project usage (~p:~p)",
                           [Class, Reason])
    end.

load_projects() ->
    Path = projects_file(),
    case file:consult(Path) of
        {ok, [#{since := Since, rows := Rows}]} when is_integer(Since), is_list(Rows) ->
            ets:insert(?PROJECT_TAB, Rows),
            ets:insert(?TAB, {projects_since, Since}),
            logger:notice("vllm_stats: per-project usage loaded from ~s (~p rows)",
                          [Path, length(Rows)]);
        {error, enoent} ->
            ok;
        Other ->
            logger:warning("vllm_stats: ignoring unreadable ~s (~p)", [Path, Other])
    end.
