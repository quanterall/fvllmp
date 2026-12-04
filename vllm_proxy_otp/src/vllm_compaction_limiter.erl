%%% vllm_compaction_limiter — counting semaphore for concurrent
%%% compaction (summarisation) calls to vLLM.
%%%
%%% WHY THIS EXISTS: each agent's reactive/proactive compaction makes the
%%% PROXY'S OWN extra HTTP call to vLLM — invisible to the user, but
%%% competing for the exact same single-GPU capacity as every agent's
%%% real generation requests. With several Claude Code agents running
%%% concurrently (the explicit multi-agent use case this proxy is built
%%% for), it's entirely possible for multiple agents to hit their
%%% compaction threshold at close to the same moment — e.g. several
%%% long-running sessions that all happen to cross proactive_threshold
%%% within the same few seconds. Without a limiter, ALL of them would
%%% fire their summarisation call to vLLM simultaneously, on top of
%%% whatever real generation requests are already running. On a single
%%% DGX Spark GPU, that thundering herd increases the risk that the
%%% compaction calls THEMSELVES start timing out (gun_summary_timeout) —
%%% which is exactly the kind of context-overflow-causing failure this
%%% whole proxy exists to prevent.
%%%
%%% This caps concurrent compaction calls to max_concurrent_compactions
%%% (default 2) REGARDLESS of how many agents/sessions are active. Real
%%% generation requests are NOT limited by this — only the proxy's own
%%% internal summarisation calls are, so an agent's actual work is never
%%% throttled by this module; at worst, ITS OWN compaction has to wait
%%% briefly for a slot, which is a much better failure mode than vLLM
%%% itself being overwhelmed.
-module(vllm_compaction_limiter).
-behaviour(gen_server).

-export([start_link/0, acquire/1, release/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-record(state, {
    max     :: pos_integer(),
    holders = #{}        :: #{pid() => reference()},
    waiting = queue:new() :: queue:queue({gen_server:from(), pid()})
}).

%% ── Public API ────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Blocks the calling process until a slot is available, up to Timeout ms.
%% Returns ok | {error, timeout}. If the limiter process isn't running for
%% any reason, fails OPEN (returns ok immediately) rather than blocking
%% compaction entirely on an infrastructure issue unrelated to GPU load.
-spec acquire(timeout()) -> ok | {error, timeout}.
acquire(Timeout) ->
    try
        gen_server:call(?MODULE, {acquire, self()}, Timeout)
    catch
        exit:{timeout, _}  -> {error, timeout};
        exit:{noproc, _}   -> ok;
        exit:{normal, _}   -> ok
    end.

%% Releases the slot held by the calling process. Safe to call even if no
%% slot is currently held (no-op).
-spec release() -> ok.
release() ->
    gen_server:cast(?MODULE, {release, self()}),
    ok.

%% ── gen_server ────────────────────────────────────────────────────────────────

init([]) ->
    Max = vllm_config:get(max_concurrent_compactions, 2),
    logger:notice("vllm_compaction_limiter: max_concurrent_compactions=~p", [Max]),
    {ok, #state{max = Max}}.

handle_call({acquire, Pid}, _From, #state{max = Max, holders = Holders} = State)
  when map_size(Holders) < Max ->
    Ref = erlang:monitor(process, Pid),
    {reply, ok, State#state{holders = Holders#{Pid => Ref}}};

handle_call({acquire, Pid}, From, #state{waiting = Waiting} = State) ->
    %% No free slot — queue the caller (FIFO) and reply later in
    %% do_release/2 once a slot frees up. Do NOT reply now.
    {noreply, State#state{waiting = queue:in({From, Pid}, Waiting)}};

handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast({release, Pid}, State) ->
    {noreply, do_release(Pid, State)};
handle_cast(_Msg, State) ->
    {noreply, State}.

%% A holder crashing (or simply finishing without an explicit release —
%% shouldn't normally happen given the try/after pattern callers use, but
%% this is the safety net) must free its slot, or that slot would be
%% leaked for the lifetime of the limiter process.
handle_info({'DOWN', _Ref, process, Pid, _Reason}, State) ->
    {noreply, do_release(Pid, State)};
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% ── Internal ─────────────────────────────────────────────────────────────────

do_release(Pid, #state{holders = Holders, waiting = Waiting} = State) ->
    case maps:take(Pid, Holders) of
        {Ref, Holders2} ->
            erlang:demonitor(Ref, [flush]),
            hand_off_or_free(Holders2, Waiting, State);
        error ->
            %% Releasing a slot we don't think this pid holds (e.g.
            %% duplicate release, or a 'DOWN' for a pid never granted a
            %% slot because it was still queued in `waiting`). Also need
            %% to drop it from the waiting queue if present, so a process
            %% that died while queued doesn't get handed a slot later.
            Waiting2 = queue:filter(fun({_From, P}) -> P =/= Pid end, Waiting),
            State#state{waiting = Waiting2}
    end.

hand_off_or_free(Holders, Waiting, State) ->
    case queue:out(Waiting) of
        {{value, {From, NextPid}}, Waiting2} ->
            NextRef = erlang:monitor(process, NextPid),
            gen_server:reply(From, ok),
            State#state{holders = Holders#{NextPid => NextRef}, waiting = Waiting2};
        {empty, _} ->
            State#state{holders = Holders}
    end.
