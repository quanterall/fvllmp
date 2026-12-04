%%% pearl_targets — caches vllm_proxy's model catalog.
%%%
%%% Polls GET {vllm_proxy}/routing/targets on an interval (default 10s,
%%% same order of magnitude as vllm_federation's own peer-poll interval)
%%% rather than calling it once per incoming request. Reasons:
%%%
%%%   1. The catalog changes rarely (only when model_registry is edited
%%%      in vllm_proxy's sys.config and the proxy reloaded) — polling
%%%      per-request would add a wasted round-trip to vllm_proxy on
%%%      every single agent request for data that's almost always
%%%      identical to what was cached 2 seconds ago.
%%%   2. If vllm_proxy is briefly unreachable, a stale-but-recent cache
%%%      lets pearl keep routing on last-known-good data instead of
%%%      failing every request until the next poll succeeds.
%%%
%%% pearl_router reads the cache via get/0 — always a cheap gen_server
%%% call against in-memory state, never a network call in the request
%%% path.
-module(pearl_targets).
-behaviour(gen_server).

-export([start_link/0, get/0, force_refresh/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-record(state, {
    targets = []           :: [map()],
    external_routing_enabled = false :: boolean(),
    scheduler = #{}        :: map(),
    federation_enabled = false :: boolean(),
    last_poll_ok = false   :: boolean(),
    last_poll_at = 0       :: integer()
}).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% get() -> #{targets => [...], scheduler => #{...}, stale => bool()}
%% Always answered from cache — never blocks on a network call.
get() ->
    gen_server:call(?MODULE, get_cached).

%% force_refresh() -> ok
%% Triggers an immediate poll instead of waiting for the next tick — useful
%% right after changing vllm_proxy's model_registry and reloading it.
force_refresh() ->
    ?MODULE ! poll_now,
    ok.

init([]) ->
    %% Own httpc profile so the poll never queues behind a chat completion
    %% on a shared keep-alive connection to vllm_proxy (see
    %% pearl_http_client:get_json/3) — that is what made the 26ms GET
    %% intermittently hit its 5s timeout under agent load.
    case inets:start(httpc, [{profile, ?MODULE}]) of
        {ok, _} -> ok;
        {error, {already_started, _}} -> ok
    end,
    self() ! poll_now,
    {ok, #state{}}.

handle_call(get_cached, _From, State) ->
    Reply = #{
        targets                  => State#state.targets,
        external_routing_enabled => State#state.external_routing_enabled,
        scheduler                => State#state.scheduler,
        federation_enabled       => State#state.federation_enabled,
        stale                    => not State#state.last_poll_ok
    },
    {reply, Reply, State};
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(poll_now, State) ->
    NewState = do_poll(State),
    IntervalMs = pearl_config:get(targets_poll_interval_ms, 10000),
    erlang:send_after(IntervalMs, self(), poll_now),
    {noreply, NewState};
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% ── Internal ──────────────────────────────────────────────────────────────────

do_poll(State) ->
    VllmProxyUrl = pearl_config:get(vllm_proxy_url, "http://127.0.0.1:8002"),
    TimeoutMs = pearl_config:get(targets_poll_timeout_ms, 5000),
    Url = VllmProxyUrl ++ "/routing/targets",
    case pearl_http_client:get_json(Url, TimeoutMs, ?MODULE) of
        {ok, Decoded} ->
            Targets = maps:get(<<"targets">>, Decoded, []),
            State#state{
                targets                  = Targets,
                external_routing_enabled = maps:get(<<"external_routing_enabled">>, Decoded, false),
                scheduler                = maps:get(<<"scheduler">>, Decoded, #{}),
                federation_enabled       = maps:get(<<"federation_enabled">>, Decoded, false),
                last_poll_ok             = true,
                last_poll_at             = erlang:system_time(second)
            };
        {error, Reason} ->
            logger:warning("pearl_targets: poll failed (~p) — keeping last-known catalog "
                           "(~p entries, last good at ~p)",
                           [Reason, length(State#state.targets), State#state.last_poll_at]),
            State#state{last_poll_ok = false}
    end.
