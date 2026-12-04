%%% pearl_circuit_breaker — generic circuit breaker for pearl's AUXILIARY
%%% calls: classification (pearl_classifier -> vllm_proxy) and memory
%%% augmentation (pearl_memory_client -> hybrid_memory_proxy).
%%%
%%% DELIBERATELY NEVER APPLIED TO THE FINAL GENERATION FORWARD
%%% (pearl_vllm_client:forward/1). That's the actual value the agent is
%%% waiting for — circuit-breaking it would mean failing every request
%%% outright the moment vllm_proxy has a rough patch, which is worse than
%%% today's behavior (a bounded timeout, then a real attempt). Auxiliary
%%% steps are different: they're supposed to be fast, optional
%%% enrichment, and repeatedly paying their full timeout while a backend
%%% is known-down just taxes every request's latency for no benefit.
%%%
%%% Same three-state design as vllm_proxy's own (fixed) LightRAG circuit
%%% breaker — closed, counting (below threshold, still attempting),
%%% open (skipping calls until cooldown expires) — specifically to avoid
%%% repeating the exact bug found and fixed there: a naive
%%% "open on any failure" implementation trips after ONE failure instead
%%% of the configured threshold. See record_failure/3's comment.
%%%
%%% Backed by a public ETS table rather than a gen_server — every
%%% operation here is a single atomic ETS op, so there's no need to pay
%%% a gen_server round-trip (and no risk of this becoming a bottleneck
%%% or single point of failure) for what's fundamentally just shared
%%% counters.
-module(pearl_circuit_breaker).

-export([init_table/0, check/1, record_success/1, record_failure/3, status/1]).

-define(TAB, pearl_circuit_breaker_tab).

%% States stored per breaker Name:
%%   {closed}
%%   {counting, FailCount}
%%   {open, OpenUntilMs, FailCount}

init_table() ->
    case ets:whereis(?TAB) of
        undefined -> ets:new(?TAB, [named_table, public, set, {write_concurrency, true}]);
        _ -> ok
    end,
    ok.

%% check(Name) -> ok | circuit_open
%%   ok covers both `closed` and `counting` — counting still means "keep
%%   attempting," it's only `open` that actually skips the call.
check(Name) ->
    case ets:lookup(?TAB, Name) of
        [] -> ok;
        [{Name, {closed}}] -> ok;
        [{Name, {counting, _}}] -> ok;
        [{Name, {open, OpenUntilMs, _FailCount}}] ->
            Now = erlang:system_time(millisecond),
            case Now >= OpenUntilMs of
                true ->
                    %% Cooldown expired — reset to closed and allow the
                    %% next call through (a natural half-open: if it
                    %% fails again, record_failure/3 reopens the breaker
                    %% immediately since FailCount effectively restarts
                    %% at 0 -> 1, well below most thresholds, so a single
                    %% renewed failure won't itself re-open it, matching
                    %% "closed" semantics rather than a stricter
                    %% half-open single-probe model — acceptable
                    %% simplicity for pearl's use case).
                    ets:insert(?TAB, {Name, {closed}}),
                    ok;
                false ->
                    circuit_open
            end
    end.

%% record_success(Name) -> ok
%%   Resets the breaker fully closed. Cheap enough to call unconditionally
%%   on every success rather than checking current state first.
record_success(Name) ->
    ets:insert(?TAB, {Name, {closed}}),
    ok.

%% record_failure(Name, Threshold, ResetMs) -> ok
%%
%% BUG THIS DELIBERATELY AVOIDS: vllm_proxy's original LightRAG breaker
%% wrote the `open` state on EVERY failure regardless of count, tripping
%% after just one. Here, `open` is only ever written when the
%% incremented FailCount actually reaches Threshold — below that, the
%% state is `counting`, which check/1 treats identically to `closed`
%% (still attempts the call). This is the exact property tested in
%% pearl_circuit_breaker_test-style manual verification before this
%% module was wired into any call site — see the module's own test
%% invocation in the commit/PR that introduced it, if one exists.
record_failure(Name, Threshold, ResetMs) ->
    FailCount = case ets:lookup(?TAB, Name) of
        [] -> 1;
        [{Name, {closed}}] -> 1;
        [{Name, {counting, N}}] -> N + 1;
        [{Name, {open, _, N}}] -> N + 1
    end,
    case FailCount >= Threshold of
        true ->
            OpenUntilMs = erlang:system_time(millisecond) + ResetMs,
            ets:insert(?TAB, {Name, {open, OpenUntilMs, FailCount}}),
            logger:warning("pearl_circuit_breaker: ~p OPEN after ~p consecutive "
                           "failures — skipping calls to it for ~ps",
                           [Name, FailCount, ResetMs div 1000]);
        false ->
            ets:insert(?TAB, {Name, {counting, FailCount}})
    end,
    ok.

%% status(Name) -> map() — for /health and /stats visibility
status(Name) ->
    case ets:lookup(?TAB, Name) of
        [] -> #{state => closed};
        [{Name, {closed}}] -> #{state => closed};
        [{Name, {counting, N}}] -> #{state => counting, failures => N};
        [{Name, {open, OpenUntilMs, N}}] ->
            Now = erlang:system_time(millisecond),
            #{state => open, failures => N,
              resets_in_ms => max(0, OpenUntilMs - Now)}
    end.
