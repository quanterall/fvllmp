%%% pearl_stats — simple in-memory counters, exposed via GET /stats.
-module(pearl_stats).
-behaviour(gen_server).

-export([start_link/0, increment/1, increment/2, get_all/0]).
-export([record_decision/1, recent_decisions/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(TAB, pearl_stats_tab).
-define(DECISIONS_TAB, pearl_decisions_tab).
%% Counters alone say how often each backend was chosen but never why or
%% for which request. This keeps the last N whole decisions so the
%% routing itself is inspectable — which route matched, at what
%% confidence, and what that meant for memory. Bounded: this is
%% live-debugging visibility, not an audit log.
-define(MAX_DECISIONS, 200).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% increment/1 is deliberately fail-safe: stats are best-effort
%% telemetry, never something a real request's success should depend
%% on. Confirmed necessary in production — this table momentarily not
%% existing (a boot-order race, or pearl_stats itself having crashed and
%% not yet been restarted by its supervisor) took down an otherwise-
%% successful streaming response's whole handling process, because the
%% ets:update_counter/4 badarg propagated up through
%% pearl_router:route_streaming/4 uncaught. A missed counter increment
%% is invisible to the user; a crashed response is not.
increment(Key) ->
    try
        ets:update_counter(?TAB, Key, {2, 1}, {Key, 0})
    catch
        error:badarg ->
            logger:warning("pearl_stats: increment(~p) failed — stats table "
                           "unavailable (boot race, or pearl_stats crashed and "
                           "hasn't restarted yet) — counter not incremented, "
                           "caller's request continues normally", [Key]),
            0
    end.

%% Same fail-safe contract as increment/1, for counters that accumulate a
%% quantity (bytes) rather than a count of events.
increment(Key, Amount) when is_integer(Amount) ->
    try
        ets:update_counter(?TAB, Key, {2, Amount}, {Key, 0})
    catch
        error:badarg ->
            logger:warning("pearl_stats: increment(~p, ~p) failed — stats table "
                           "unavailable; counter not incremented, caller's "
                           "request continues normally", [Key, Amount]),
            0
    end.

get_all() ->
    try
        maps:from_list(ets:tab2list(?TAB))
    catch
        _:_ -> #{}
    end.

%% Same fail-safe contract as increment/1: recording a decision must
%% never be able to fail a request that otherwise succeeded.
record_decision(Decision) when is_map(Decision) ->
    try
        Seq = erlang:unique_integer([monotonic, positive]),
        ets:insert(?DECISIONS_TAB, {Seq, Decision}),
        trim_decisions(),
        ok
    catch
        _:_ -> ok
    end.

%% Newest first, capped at N.
recent_decisions(N) ->
    try
        lists:sublist([D || {_Seq, D} <- lists:reverse(ets:tab2list(?DECISIONS_TAB))], N)
    catch
        _:_ -> []
    end.

trim_decisions() ->
    case ets:info(?DECISIONS_TAB, size) of
        Size when is_integer(Size), Size > ?MAX_DECISIONS ->
            %% ordered_set, so first/1 is the oldest sequence number.
            lists:foreach(fun(_) ->
                case ets:first(?DECISIONS_TAB) of
                    '$end_of_table' -> ok;
                    Oldest -> ets:delete(?DECISIONS_TAB, Oldest)
                end
            end, lists:seq(1, Size - ?MAX_DECISIONS));
        _ ->
            ok
    end.

init([]) ->
    ets:new(?TAB, [named_table, public, set, {write_concurrency, true}]),
    ets:new(?DECISIONS_TAB, [named_table, public, ordered_set]),
    {ok, #{}}.

handle_call(_Msg, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.
