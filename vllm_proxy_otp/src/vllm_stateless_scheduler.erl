%%% vllm_stateless_scheduler — separate concurrency pool for stateless
%%% requests (i.e. requests that set "_stateless": true, bypassing
%%% vllm_session entirely — see vllm_handler:handle_stateless_request/4).
%%%
%%% WHY THIS IS A SEPARATE GEN_SERVER FROM vllm_scheduler:
%%%
%%% The obvious first instinct is "just call vllm_scheduler:acquire/2 for
%%% stateless requests too — it already does priority/queueing." That
%%% would be wrong: it puts classification traffic (small, frequent,
%%% latency-sensitive) in the SAME admission queue as real generation
%%% traffic (large, slow, throughput-sensitive). Under load, a burst of
%%% classify calls could sit behind long-running generation requests
%%% waiting for the same slots (or vice versa — a burst of classify calls
%%% could delay a real generation request from acquiring a slot). Neither
%%% direction of head-of-line blocking is acceptable for what's supposed
%%% to be a fast pre-routing step.
%%%
%%% This scheduler is deliberately much simpler than vllm_scheduler: no
%%% per-project slots, no priority weighting — just a small FIFO counting
%%% semaphore with its own concurrency budget and its own (shorter) queue
%%% timeout, configured independently via stateless_max_concurrent /
%%% stateless_queue_timeout_ms. A misbehaving flood of classification
%%% calls can only ever exhaust ITS OWN small budget, never cannibalize
%%% the slots real generation requests depend on, and vice versa.
-module(vllm_stateless_scheduler).
-behaviour(gen_server).

-export([start_link/0, acquire/0, release/1, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-record(waiter, {
    arrived_at :: integer(),
    from       :: gen_server:from(),
    pid        :: pid(),
    ref        :: reference(),
    timer_ref  :: reference() | undefined
}).

-record(state, {
    max_concurrent   :: pos_integer(),
    queue_timeout_ms :: non_neg_integer(),
    in_flight = #{}  :: #{pid() => reference()},
    waiting = []     :: [#waiter{}]
}).

%% ── Public API ────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Block the calling process until a stateless slot is available.
%% Fails open (returns ok) if this scheduler isn't running, same
%% philosophy as vllm_scheduler:acquire/2 — infrastructure hiccups here
%% should never be the reason a classify call can't proceed at all.
-spec acquire() -> ok | {error, queue_timeout}.
acquire() ->
    try
        gen_server:call(?MODULE, {acquire, self()}, infinity)
    catch
        exit:{noproc, _} -> ok;
        exit:{normal, _} -> ok
    end.

-spec release(pid()) -> ok.
release(Pid) ->
    gen_server:cast(?MODULE, {release, Pid}),
    ok.

-spec status() -> map().
status() ->
    try gen_server:call(?MODULE, status, 3000)
    catch _:_ -> #{error => unavailable}
    end.

%% ── gen_server ────────────────────────────────────────────────────────────────

init([]) ->
    MaxConcurrent  = vllm_config:get(stateless_max_concurrent, 2),
    QueueTimeoutMs = vllm_config:get(stateless_queue_timeout_ms, 5000),
    logger:notice("vllm_stateless_scheduler: started "
                  "(max_concurrent=~p, queue_timeout_ms=~p)",
                  [MaxConcurrent, QueueTimeoutMs]),
    {ok, #state{max_concurrent = MaxConcurrent, queue_timeout_ms = QueueTimeoutMs}}.

handle_call({acquire, Pid}, From, State) ->
    case map_size(State#state.in_flight) < State#state.max_concurrent of
        true ->
            {reply, ok, grant(Pid, State)};
        false ->
            Ref = erlang:monitor(process, Pid),
            TimerRef = case State#state.queue_timeout_ms of
                0   -> undefined;
                TMs -> erlang:send_after(TMs, self(), {queue_timeout, Ref})
            end,
            Waiter = #waiter{
                arrived_at = erlang:monotonic_time(microsecond),
                from = From, pid = Pid, ref = Ref, timer_ref = TimerRef
            },
            {noreply, State#state{waiting = State#state.waiting ++ [Waiter]}}
    end;

handle_call(status, _From, State) ->
    Reply = #{
        in_flight        => map_size(State#state.in_flight),
        max_concurrent   => State#state.max_concurrent,
        queue_depth      => length(State#state.waiting),
        queue_timeout_ms => State#state.queue_timeout_ms
    },
    {reply, Reply, State};

handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast({release, Pid}, State) ->
    {noreply, do_release(Pid, State)};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'DOWN', _Ref, process, Pid, _Reason}, State) ->
    case maps:is_key(Pid, State#state.in_flight) of
        true  -> {noreply, do_release(Pid, State)};
        false ->
            [cancel_timer(W#waiter.timer_ref) || W <- State#state.waiting, W#waiter.pid =:= Pid],
            NewWaiting = [W || W <- State#state.waiting, W#waiter.pid =/= Pid],
            {noreply, State#state{waiting = NewWaiting}}
    end;

handle_info({queue_timeout, WaiterRef}, State) ->
    case lists:keyfind(WaiterRef, #waiter.ref, State#state.waiting) of
        false ->
            {noreply, State};
        W ->
            erlang:demonitor(W#waiter.ref, [flush]),
            gen_server:reply(W#waiter.from, {error, queue_timeout}),
            NewWaiting = lists:delete(W, State#state.waiting),
            {noreply, State#state{waiting = NewWaiting}}
    end;

handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% ── Internal ──────────────────────────────────────────────────────────────────

grant(Pid, State) ->
    Ref = erlang:monitor(process, Pid),
    State#state{in_flight = maps:put(Pid, Ref, State#state.in_flight)}.

do_release(Pid, State) ->
    case maps:take(Pid, State#state.in_flight) of
        {Ref, NewInFlight} ->
            erlang:demonitor(Ref, [flush]),
            dispatch_next(State#state{in_flight = NewInFlight});
        error ->
            State
    end.

dispatch_next(#state{waiting = []} = State) ->
    State;
dispatch_next(#state{waiting = [W | Rest]} = State) ->
    erlang:demonitor(W#waiter.ref, [flush]),
    cancel_timer(W#waiter.timer_ref),
    gen_server:reply(W#waiter.from, ok),
    grant(W#waiter.pid, State#state{waiting = Rest}).

cancel_timer(undefined) -> ok;
cancel_timer(TRef)      -> erlang:cancel_timer(TRef, [{async, true}, {info, false}]).
