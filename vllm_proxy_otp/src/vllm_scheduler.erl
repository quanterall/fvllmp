%%% vllm_scheduler — priority-weighted resource scheduler for vLLM access.
%%%
%%% PROBLEM: With N Claude Code agents sharing one GPU, all requests compete
%%% for vLLM's limited KV-cache concurrency. Without scheduling, a burst
%%% from a low-priority background task can starve an important interactive
%%% session. Once vLLM's queue fills up, all agents get equal latency
%%% regardless of importance.
%%%
%%% SOLUTION: This gen_server acts as a gatekeeper between the proxy and
%%% vLLM. It enforces:
%%%
%%%   1. Global concurrency limit (max_vllm_concurrent in sys.config):
%%%      at most N requests are in-flight to vLLM at any time, across all
%%%      agents/projects. When full, new requests queue here instead of
%%%      queuing inside vLLM (which has no priority awareness).
%%%
%%%   2. Per-project concurrency limit (max_concurrent in profile):
%%%      an individual project/agent holds at most M slots simultaneously,
%%%      even if global capacity is available. Prevents one busy agent from
%%%      monopolising all slots.
%%%
%%%   3. Priority ordering (priority in profile):
%%%      when multiple requests are waiting for a slot, higher-priority
%%%      projects are dequeued first. Within the same priority: FIFO.
%%%
%%% RESOURCE PROFILES (sys.config resource_profiles map):
%%%
%%%   {resource_profiles, #{
%%%       <<"default">>     => #{priority => 5,  max_concurrent => 1},
%%%       <<"my-project">> => #{priority => 10, max_concurrent => 2},
%%%       <<"agents-gee">>  => #{priority => 3,  max_concurrent => 1}
%%%   }}
%%%
%%% Profile keys are the PROJECT NAME (last path segment of the working
%%% directory, e.g., "my-project" from "/home/someone/my-project").
%%% Unknown projects fall back to the "default" profile.
%%%
%%% Profiles can also override per-project:
%%%   max_tokens_cap     — output token ceiling for this project
%%%   proactive_threshold — compact sooner (smaller footprint) or later
%%%
%%% SAVED SETTINGS: set_profile/2, delete_profile/1 and set_max_concurrent/1
%%% (the stack dashboard's Projects page, via POST /admin/profiles and
%%% /admin/max-concurrent) save to files on the proxy_state volume
%%% (resource_profiles_file, max_concurrent_file). When a file exists it is
%%% loaded at startup, and again after a config reload, IN PLACE OF the
%%% sys.config value, so dashboard edits survive restarts and reloads;
%%% deleting the file reverts to sys.config.
%%%
%%% PER-PROJECT USAGE: every request passes through here whichever path it
%%% came in on, so this is where vllm_stats' per-project counters are
%%% recorded — requests, time queued, queue timeouts, and slot time (how
%%% long the project held a slot: its real share of generation capacity).
%%%
%%% INTEGRATION:
%%% vllm_handler:handle_proxy/2 calls:
%%%   1. vllm_scheduler:acquire(ProjectKey, ProjectName) — blocks until
%%%      a slot is available for this project (blocks the cowboy handler
%%%      process, not the scheduler itself — Erlang processes are cheap).
%%%   2. ... forward to vLLM, pump stream ...
%%%   3. vllm_scheduler:release(ProjectKey) — explicit release on success.
%%%      A process monitor also auto-releases if the handler crashes or
%%%      the client disconnects mid-stream.
%%%
%%% STATUS:
%%%   vllm_scheduler:status() — returns queue depth, in-flight counts,
%%%   and per-project slot usage. Exposed via GET /scheduler and the
%%%   /dashboard UI.

-module(vllm_scheduler).
-behaviour(gen_server).

-export([start_link/0, acquire/2, release/2, status/0, profile/1,
         update_profiles/1, update_max_concurrent/1,
         set_profile/2, delete_profile/1, profiles_saved/0,
         set_max_concurrent/1, max_concurrent_saved/0, config_reloaded/0,
         would_queue/2, try_acquire/2]).
-export([acquire/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

%% A queued waiter: {Priority, ArrivalTime, From, Pid, ProjectKey, ProjectName}
%% Sorted descending by Priority, then descending by Rank (another DGX's
%% request: the credits this DGX owes it, design 7.3), then ascending by
%% ArrivalTime (FIFO tiebreak).
-record(waiter, {
    priority    :: integer(),
    rank = 0    :: integer(),
    arrived_at  :: integer(),
    from        :: gen_server:from(),
    pid         :: pid(),
    ref         :: reference(),
    timer_ref   :: reference() | undefined,  %% queue-timeout timer, undefined if disabled
    project_key :: binary(),
    project_name :: binary()
}).

-record(state, {
    max_concurrent    :: pos_integer(),
    queue_timeout_ms  :: pos_integer(),
    %% Map pid() -> {ProjectKey, MonitorRef} for all in-flight requests
    in_flight = #{}   :: #{pid() => {binary(), reference()}},
    %% Map ProjectKey -> count of in-flight slots held by that project
    project_slots = #{} :: #{binary() => non_neg_integer()},
    %% Map pid() -> monotonic ms when its slot was granted (for slot_ms)
    slot_started = #{} :: #{pid() => integer()},
    %% Priority queue (sorted list of #waiter{})
    waiting = []      :: [#waiter{}]
}).

%% ── Public API ────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Block the calling process until a slot is available for ProjectKey.
%% Returns ok when granted, {error, Reason} if the scheduler isn't running
%% (fails open — never blocks requests on infrastructure issues).
-spec acquire(binary(), binary()) -> ok | {error, term()}.
acquire(ProjectKey, ProjectName) ->
    acquire(ProjectKey, ProjectName, 0).

%% acquire(ProjectKey, ProjectName, Rank): Rank orders waiters of the same
%% priority before their arrival (another DGX's request: the credits this
%% DGX owes that DGX; vllm_handler). It never refuses, nor changes a limit.
-spec acquire(binary(), binary(), integer()) -> ok | {error, term()}.
acquire(ProjectKey, ProjectName, Rank) ->
    try
        gen_server:call(?MODULE, {acquire, self(), ProjectKey, ProjectName, Rank}, infinity)
    catch
        exit:{noproc, _} -> ok;   %% scheduler not running → fail open
        exit:{normal, _} -> ok
    end.

%% Release a previously acquired slot.
-spec release(pid(), binary()) -> ok.
release(Pid, ProjectKey) ->
    gen_server:cast(?MODULE, {release, Pid, ProjectKey}),
    ok.

%% Snapshot for /scheduler endpoint and /dashboard.
-spec status() -> map().
status() ->
    try gen_server:call(?MODULE, status, 3000)
    catch _:_ -> #{error => unavailable}
    end.

%% would_queue(ProjectKey, ProjectName) -> boolean()
%% Whether acquire/2 would have to wait now: every slot busy, or this
%% project at its own slot limit. vllm_federation offloads such a request
%% to a peer that lends a slot (overflow).
would_queue(ProjectKey, ProjectName) ->
    try gen_server:call(?MODULE, {would_queue, ProjectKey, ProjectName}, 3000)
    catch _:_ -> false
    end.

%% try_acquire(ProjectKey, ProjectName) -> ok | busy
%% Takes a slot now if one is free for this project (released with
%% release/2 like any other), else busy without queuing. Overflow decides
%% with this rather than would_queue/2 followed by acquire/2: requests
%% arriving together all saw the same free slot between those two calls,
%% so one queued here while the other DGX had a slot free (2026-10-10).
-spec try_acquire(binary(), binary()) -> ok | busy.
try_acquire(ProjectKey, ProjectName) ->
    try gen_server:call(?MODULE, {try_acquire, self(), ProjectKey, ProjectName}, 3000)
    catch _:_ -> busy
    end.

%% Look up the resource profile for a project name.
-spec profile(binary()) -> map().
%% "federation:<model>": requests from the other DGX for that model
%% (vllm_handler, peer_request). Priority federation_peer_priority (1) and
%% the model's shared slots unless the Projects page saved other values,
%% capped so that one slot always stays for local agents.
profile(<<"federation:", Model/binary>> = Name) ->
    Saved  = maps:get(Name, vllm_config:get(resource_profiles, #{}), #{}),
    Global = vllm_config:get(max_vllm_concurrent, 2),
    P = maps:merge(#{priority       => vllm_config:get(federation_peer_priority, 1),
                     max_concurrent => vllm_resource_manager:share_slots(Model)}, Saved),
    %% Emergency reserve slots granted on an urgent signal
    %% (vllm_federation_burst), on top; one slot still always stays local.
    Lent = maps:get(max_concurrent, P) + vllm_federation_burst:extra(Model),
    P#{max_concurrent => min(Lent, max(0, Global - 1))};
%% "relay:<model>": relayed requests from DGXs this one never paired with
%% (vllm_relay_forward): only the slots its owner set for them
%% (federation_relay_share, none by default), one always kept local.
profile(<<"relay:", Model/binary>>) ->
    Global = vllm_config:get(max_vllm_concurrent, 2),
    #{priority => vllm_config:get(federation_peer_priority, 1),
      max_concurrent => min(maps:get(Model, vllm_config:get(federation_relay_share, #{}), 0), max(0, Global - 1))};
profile(ProjectName) ->
    Profiles = vllm_config:get(resource_profiles, #{}),
    case maps:find(ProjectName, Profiles) of
        {ok, P} -> P;
        error   ->
            case maps:find(<<"default">>, Profiles) of
                {ok, P} -> P;
                error   -> default_profile()
            end
    end.

%% Runtime profile update — applies immediately without restart.
%% Profiles map: #{<<"project-name">> => #{priority => N, max_concurrent => M}}
-spec update_profiles(map()) -> ok.
update_profiles(Profiles) ->
    vllm_config:set(resource_profiles, Profiles),
    gen_server:cast(?MODULE, profiles_updated),
    ok.

%% Set or delete one project's profile, save the whole map, then apply it.
%% Serialised through this gen_server so two dashboard saves can't race on
%% the read-modify-write. Nothing is applied if saving fails.
-spec set_profile(binary(), map()) -> {ok, map()} | {error, term()}.
set_profile(ProjectName, Profile) ->
    gen_server:call(?MODULE, {set_profile, ProjectName, Profile}).

-spec delete_profile(binary()) -> {ok, map()} | {error, term()}.
delete_profile(ProjectName) ->
    gen_server:call(?MODULE, {delete_profile, ProjectName}).

%% true once the dashboard has saved profiles, i.e. they no longer come
%% from sys.config.
-spec profiles_saved() -> boolean().
profiles_saved() ->
    filelib:is_regular(profiles_file()).

%% Change the global vLLM concurrency limit at runtime, without saving it.
-spec update_max_concurrent(pos_integer()) -> ok.
update_max_concurrent(N) when is_integer(N), N > 0 ->
    vllm_config:set(max_vllm_concurrent, N),
    gen_server:cast(?MODULE, {max_concurrent_updated, N}),
    ok.

%% Change the global limit and save it, like set_profile/2.
-spec set_max_concurrent(pos_integer()) -> {ok, pos_integer()} | {error, term()}.
set_max_concurrent(N) when is_integer(N), N > 0 ->
    gen_server:call(?MODULE, {set_max_concurrent, N}).

-spec max_concurrent_saved() -> boolean().
max_concurrent_saved() ->
    filelib:is_regular(max_concurrent_file()).

%% After vllm_config:reload/0 wrote sys.config's values over the live ones:
%% re-apply what was saved from the dashboard, and adopt the resulting
%% global limit (which reload alone only put into the config).
-spec config_reloaded() -> ok.
config_reloaded() ->
    gen_server:cast(?MODULE, config_reloaded).

%% ── gen_server ────────────────────────────────────────────────────────────────

init([]) ->
    load_saved_profiles(),
    load_saved_max_concurrent(),
    MaxConcurrent  = vllm_config:get(max_vllm_concurrent, 2),
    QueueTimeoutMs = vllm_config:get(queue_timeout_ms, 30000),
    logger:notice("vllm_scheduler: started (max_vllm_concurrent=~p, queue_timeout_ms=~p)",
                  [MaxConcurrent, QueueTimeoutMs]),
    {ok, #state{max_concurrent = MaxConcurrent, queue_timeout_ms = QueueTimeoutMs}}.

handle_call({acquire, Pid, ProjectKey, ProjectName}, From, State) ->
    handle_call({acquire, Pid, ProjectKey, ProjectName, 0}, From, State);
handle_call({acquire, Pid, ProjectKey, ProjectName, Rank}, From, State) ->
    vllm_stats:project_hit(ProjectKey, ProjectName),
    P = profile(ProjectName),
    case can_run(State, ProjectKey, P) of
        true ->
            NewState = grant_slot(State, Pid, ProjectKey),
            {reply, ok, NewState};
        false ->
            vllm_stats:project_add(ProjectKey, queued, 1),
            Priority = maps:get(priority, P, 5),
            Ref = erlang:monitor(process, Pid),
            %% Arm a queue-timeout timer so a stalled waiter gets a graceful
            %% {error, queue_timeout} rather than blocking forever.
            %% queue_timeout_ms=0 disables the feature (legacy behaviour).
            TimerRef = case State#state.queue_timeout_ms of
                0   -> undefined;
                TMs -> erlang:send_after(TMs, self(), {queue_timeout, Ref})
            end,
            Waiter = #waiter{
                priority     = Priority,
                rank         = Rank,
                arrived_at   = erlang:monotonic_time(microsecond),
                from         = From,
                pid          = Pid,
                ref          = Ref,
                timer_ref    = TimerRef,
                project_key  = ProjectKey,
                project_name = ProjectName
            },
            NewWaiting = enqueue(Waiter, State#state.waiting),
            logger:notice("vllm_scheduler: ~s (priority=~p) queued "
                          "(queue_depth=~p, in_flight=~p/~p)",
                          [ProjectName, Priority, length(NewWaiting),
                           map_size(State#state.in_flight), State#state.max_concurrent]),
            %% Do NOT reply — will reply in dispatch_next when slot frees
            {noreply, State#state{waiting = NewWaiting}}
    end;

handle_call({try_acquire, Pid, ProjectKey, ProjectName}, _From, State) ->
    case can_run(State, ProjectKey, profile(ProjectName)) of
        true ->
            vllm_stats:project_hit(ProjectKey, ProjectName),
            {reply, ok, grant_slot(State, Pid, ProjectKey)};
        false ->
            {reply, busy, State}
    end;

handle_call({would_queue, ProjectKey, ProjectName}, _From, State) ->
    {reply, not can_run(State, ProjectKey, profile(ProjectName)), State};

handle_call(status, _From, State) ->
    InFlight = State#state.in_flight,
    {reply, #{
        max_concurrent   => State#state.max_concurrent,
        in_flight_total  => map_size(InFlight),
        project_slots    => State#state.project_slots,
        queue_depth      => length(State#state.waiting),
        queue            => [#{
            project_name => W#waiter.project_name,
            project_key  => W#waiter.project_key,
            priority     => W#waiter.priority,
            rank         => W#waiter.rank,
            waiting_ms   => (erlang:monotonic_time(microsecond) - W#waiter.arrived_at) div 1000
        } || W <- State#state.waiting]
    }, State};

handle_call({set_profile, ProjectName, Profile}, _From, State) ->
    Profiles = vllm_config:get(resource_profiles, #{}),
    {reply, save_profiles(Profiles#{ProjectName => Profile}), State};

handle_call({delete_profile, <<"default">>}, _From, State) ->
    {reply, {error, cannot_delete_default}, State};
handle_call({delete_profile, ProjectName}, _From, State) ->
    Profiles = vllm_config:get(resource_profiles, #{}),
    {reply, save_profiles(maps:remove(ProjectName, Profiles)), State};

handle_call({set_max_concurrent, N}, _From, State) ->
    case write_term(max_concurrent_file(), N) of
        ok ->
            vllm_config:set(max_vllm_concurrent, N),
            logger:notice("vllm_scheduler: max_vllm_concurrent set to ~p and saved", [N]),
            {reply, {ok, N}, dispatch_next(State#state{max_concurrent = N})};
        {error, _} = Err ->
            {reply, Err, State}
    end;

handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast({release, Pid, ProjectKey}, State) ->
    {noreply, do_release(Pid, ProjectKey, State)};

%% A limit changed (priority, or a project's max_concurrent went up):
%% queued waiters may be able to run now, so re-check the queue.
handle_cast(profiles_updated, State) ->
    {noreply, dispatch_next(State)};

%% The global limit changed: until this clause existed the cast was
%% silently dropped and the scheduler kept its startup value.
handle_cast({max_concurrent_updated, N}, State) ->
    {noreply, dispatch_next(State#state{max_concurrent = N})};

handle_cast(config_reloaded, State) ->
    load_saved_profiles(),
    load_saved_max_concurrent(),
    N = vllm_config:get(max_vllm_concurrent, State#state.max_concurrent),
    {noreply, dispatch_next(State#state{max_concurrent = N})};

handle_cast(_Msg, State) ->
    {noreply, State}.

%% Auto-release when a holder crashes or disconnects
handle_info({'DOWN', _Ref, process, Pid, _Reason}, State) ->
    %% Could be a holder OR a queued waiter that died before getting a slot
    case maps:find(Pid, State#state.in_flight) of
        {ok, {ProjectKey, _MonRef}} ->
            {noreply, do_release(Pid, ProjectKey, State)};
        error ->
            %% Died while waiting — cancel its timeout timer and remove
            [cancel_timer(W#waiter.timer_ref)
             || W <- State#state.waiting, W#waiter.pid =:= Pid],
            NewWaiting = [W || W <- State#state.waiting, W#waiter.pid =/= Pid],
            {noreply, State#state{waiting = NewWaiting}}
    end;

%% A queued waiter has been waiting too long — reject it gracefully.
handle_info({queue_timeout, WaiterRef}, State) ->
    case lists:keyfind(WaiterRef, #waiter.ref, State#state.waiting) of
        false ->
            %% Already granted or removed — stale timer fire, ignore
            {noreply, State};
        W ->
            erlang:demonitor(W#waiter.ref, [flush]),
            WaitMs = (erlang:monotonic_time(microsecond) - W#waiter.arrived_at) div 1000,
            logger:warning(
                "vllm_scheduler: ~s (priority=~p) rejected after ~pms in queue "
                "(queue_timeout_ms=~p) — returning {error, queue_timeout} to caller",
                [W#waiter.project_name, W#waiter.priority, WaitMs,
                 State#state.queue_timeout_ms]),
            vllm_stats:project_add(W#waiter.project_key, queue_timeouts, 1),
            vllm_stats:project_add(W#waiter.project_key, wait_ms, WaitMs),
            gen_server:reply(W#waiter.from, {error, queue_timeout}),
            NewWaiting = lists:delete(W, State#state.waiting),
            {noreply, State#state{waiting = NewWaiting}}
    end;

handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% ── Internal ─────────────────────────────────────────────────────────────────

can_run(#state{in_flight = InFlight, project_slots = PSlots, max_concurrent = Max},
        ProjectKey, Profile) ->
    GlobalOk  = map_size(InFlight) < Max,
    MaxProj   = maps:get(max_concurrent, Profile, 1),
    ProjectOk = maps:get(ProjectKey, PSlots, 0) < MaxProj,
    GlobalOk andalso ProjectOk.

grant_slot(#state{in_flight = InFlight, project_slots = PSlots,
                  slot_started = Started} = State, Pid, ProjectKey) ->
    Ref = erlang:monitor(process, Pid),
    NewInFlight = InFlight#{Pid => {ProjectKey, Ref}},
    NewSlots    = PSlots#{ProjectKey => maps:get(ProjectKey, PSlots, 0) + 1},
    State#state{in_flight = NewInFlight, project_slots = NewSlots,
                slot_started = Started#{Pid => erlang:monotonic_time(millisecond)}}.

do_release(Pid, ProjectKey, #state{in_flight = InFlight, project_slots = PSlots,
                                   slot_started = Started} = State) ->
    %% Demonitor to avoid stale DOWN messages
    case maps:find(Pid, InFlight) of
        {ok, {_Key, Ref}} -> erlang:demonitor(Ref, [flush]);
        error             -> ok
    end,
    case maps:find(Pid, Started) of
        {ok, T0} ->
            vllm_stats:project_add(ProjectKey, slot_ms,
                                   erlang:monotonic_time(millisecond) - T0);
        error ->
            ok
    end,
    NewInFlight = maps:remove(Pid, InFlight),
    OldCount = maps:get(ProjectKey, PSlots, 0),
    NewSlots = case OldCount =< 1 of
        true  -> maps:remove(ProjectKey, PSlots);
        false -> PSlots#{ProjectKey => OldCount - 1}
    end,
    State1 = State#state{in_flight = NewInFlight, project_slots = NewSlots,
                         slot_started = maps:remove(Pid, Started)},
    dispatch_next(State1).

%% After freeing a slot, try to grant it to the highest-priority waiter
%% that CAN now run (checking both global AND per-project limits).
dispatch_next(#state{waiting = []} = State) ->
    State;
dispatch_next(State) ->
    dispatch_next_loop(State, State#state.waiting, []).

dispatch_next_loop(State, [], Skipped) ->
    State#state{waiting = lists:reverse(Skipped)};
dispatch_next_loop(State, [W | Rest], Skipped) ->
    P = profile(W#waiter.project_name),
    case can_run(State, W#waiter.project_key, P) of
        true ->
            %% Grant slot to this waiter — cancel its queue-timeout timer first
            erlang:demonitor(W#waiter.ref, [flush]),
            cancel_timer(W#waiter.timer_ref),
            NewState = grant_slot(State, W#waiter.pid, W#waiter.project_key),
            gen_server:reply(W#waiter.from, ok),
            WaitMs = (erlang:monotonic_time(microsecond) - W#waiter.arrived_at) div 1000,
            vllm_stats:project_add(W#waiter.project_key, wait_ms, WaitMs),
            logger:notice("vllm_scheduler: ~s (priority=~p) granted slot "
                          "after ~pms wait",
                          [W#waiter.project_name, W#waiter.priority, WaitMs]),
            %% Restore the remaining queue (skipped higher-priority ones
            %% that couldn't run yet go back at the front)
            NewState#state{waiting = lists:reverse(Skipped) ++ Rest};
        false ->
            %% Can't run yet (e.g., project already at its max_concurrent)
            %% — keep looking through the queue for a runnable waiter
            dispatch_next_loop(State, Rest, [W | Skipped])
    end.

cancel_timer(undefined) -> ok;
cancel_timer(TRef)      -> erlang:cancel_timer(TRef, [{async, true}, {info, false}]).

%% Hardcoded last-resort defaults when sys.config has no resource_profiles
%% at all and no "default" key within it. In practice sys.config always
%% ships a "default" profile, but this avoids an undefined function crash.
default_profile() ->
    #{priority => 5, max_concurrent => 1}.

%% Insert into the priority queue (sorted descending by priority, then by
%% rank, then ascending by arrival time so the rest is FIFO).
enqueue(Waiter, Waiting) ->
    lists:sort(fun(A, B) ->
        case {A#waiter.priority =:= B#waiter.priority, A#waiter.rank =:= B#waiter.rank} of
            {true, true}  -> A#waiter.arrived_at =< B#waiter.arrived_at; %% FIFO
            {true, false} -> A#waiter.rank > B#waiter.rank;              %% owed more first
            {false, _}    -> A#waiter.priority > B#waiter.priority        %% higher prio first
        end
    end, [Waiter | Waiting]).

profiles_file() ->
    vllm_config:get(resource_profiles_file, "/app/state/resource_profiles.config").

max_concurrent_file() ->
    vllm_config:get(max_concurrent_file, "/app/state/max_vllm_concurrent.config").

%% Written to a temp file and renamed, so a crash mid-write can never leave
%% a half-written file that the next startup would then reject.
write_term(Path, Term) ->
    Tmp = Path ++ ".tmp",
    case file:write_file(Tmp, io_lib:format("~p.~n", [Term])) of
        ok ->
            case file:rename(Tmp, Path) of
                ok              -> ok;
                {error, Reason} -> {error, {rename_failed, Path, Reason}}
            end;
        {error, Reason} ->
            {error, {write_failed, Tmp, Reason}}
    end.

save_profiles(Profiles) ->
    Path = profiles_file(),
    case write_term(Path, Profiles) of
        ok ->
            update_profiles(Profiles),
            logger:notice("vllm_scheduler: resource_profiles saved to ~s: ~p",
                          [Path, Profiles]),
            {ok, Profiles};
        {error, _} = Err ->
            Err
    end.

load_saved_profiles() ->
    Path = profiles_file(),
    case file:consult(Path) of
        {ok, [Profiles]} when is_map(Profiles) ->
            vllm_config:set(resource_profiles, Profiles),
            logger:notice("vllm_scheduler: resource_profiles loaded from ~s "
                          "(replacing sys.config's): ~p", [Path, Profiles]);
        {error, enoent} ->
            ok;
        Other ->
            logger:warning("vllm_scheduler: ignoring unreadable ~s (~p) — "
                           "using sys.config resource_profiles", [Path, Other])
    end.

load_saved_max_concurrent() ->
    Path = max_concurrent_file(),
    case file:consult(Path) of
        {ok, [N]} when is_integer(N), N > 0 ->
            vllm_config:set(max_vllm_concurrent, N),
            logger:notice("vllm_scheduler: max_vllm_concurrent=~p loaded from ~s "
                          "(replacing sys.config's)", [N, Path]);
        {error, enoent} ->
            ok;
        Other ->
            logger:warning("vllm_scheduler: ignoring unreadable ~s (~p) — "
                           "using sys.config max_vllm_concurrent", [Path, Other])
    end.
