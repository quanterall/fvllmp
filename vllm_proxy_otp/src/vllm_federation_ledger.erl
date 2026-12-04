%%% vllm_federation_ledger — what each DGX gave to and received from each
%%% peer, in credits that do not depend on the hardware.
%%%
%%% Why: the federation is meant to open to other DGX owners without money:
%%% a DGX lends what it does not need and gets the same amount back when it
%%% needs it (docs/FEDERATION.md, "Sharing between owners"). That needs a
%%% count both sides agree on. This module only counts; nothing decides on
%%% it yet.
%%%
%%% The unit is the work done for the requester, not GPU time (a slower DGX
%%% spends more of its own time for the same work):
%%%
%%%   credits = (prompt_tokens * prompt_weight + generated_tokens * generated_weight)
%%%             * model_weight
%%%
%%% with the token counts vLLM itself reports in each answer ("usage"),
%%% and weights from federation_credit_weights (one table, the same on every
%%% DGX, calibrated on a reference DGX: generating a token costs more than
%%% reading one). Calibrated 2026-10-31 (maintenance/credit_calibrate.sh, in
%%% sys.config): prompt 1, generated 130; with no table, the same defaults.
%%%
%%% Both sides count each request: the DGX that sent it as "received" from
%%% the peer, the DGX that ran it as "given" to the peer (named by the
%%% sender's x-proxy-from header, its FEDERATION_NAME). Each DGX publishes
%%% its counts in /scheduler ("ledger"), so each side sees the other's view
%%% at the next poll and a difference shows (vllm_handler /federation/ledger).
%%%
%%% The counts survive restarts (federation_ledger_file, saved every minute).
%%%
%%% Tagging: the request process marks itself (tag/3) when it forwards to a
%%% peer or runs a peer's request; vllm_handler:add_tokens/3, called once
%%% per request with vLLM's final counts, plain or streamed, then credits
%%% the ledger (tagged_usage/2).
-module(vllm_federation_ledger).
-behaviour(gen_server).

-export([start_link/0, tag/3, untag/0, tagged_usage/2, record/5, credits/3,
         totals/0, published/0, self_name/0, owed/1, rank/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, vllm_federation_ledger).
-define(TAG, vllm_federation_ledger_tag).
-define(SAVE_MS, 60000).

%% Federation tasks' credits (decision D5).
-export([task_credits/1, record_task/4]).

%% ── Tagging the request process ─────────────────────────────────────────────

%% tag(received | given, PeerName, Model): this request's usage is credited
%% to PeerName in that direction.
tag(Direction, Peer, Model) when (Direction =:= received orelse Direction =:= given),
                                 is_binary(Peer), Peer =/= <<>> ->
    put(?TAG, {Direction, Peer, to_bin(Model)}),
    ok;
tag(_Direction, _Peer, _Model) ->
    untag().

untag() ->
    erase(?TAG),
    ok.

tagged_usage(In, Out) ->
    case get(?TAG) of
        {Direction, Peer, Model} -> record(Direction, Peer, Model, In, Out);
        _ -> ok
    end.

%% ── Counting ────────────────────────────────────────────────────────────────

-spec record(received | given, binary(), binary(), term(), term()) -> ok.
record(Direction, Peer, Model, In0, Out0) ->
    In = nonneg(In0), Out = nonneg(Out0),
    case In + Out of
        0 -> ok;
        _ ->
            C = credits(Model, In, Out),
            Key = {Peer, Direction, Model},
            try
                ets:update_counter(?TAB, Key, [{2, 1}, {3, In}, {4, Out}, {5, C}], {Key, 0, 0, 0, 0}),
                ok
            catch error:badarg -> ok   % not started: count nothing rather than crash a request
            end
    end.

%% Integer credits for one request's usage (rounded), per the weights.
credits(Model, In, Out) ->
    W = vllm_config:get(federation_credit_weights, #{}),
    Wp = num(maps:get(prompt, W, 1)),
    Wg = num(maps:get(generated, W, 130)),
    %% The model's own weight; else its family's (federation_model_families'
    %% credit_weight; vllm_federation:family_of/1); else 1.
    Wm = case maps:find(to_bin(Model), maps:get(models, W, #{})) of
             {ok, X} -> num(X);
             error -> case vllm_federation:family_of(to_bin(Model)) of
                          {_, #{credit_weight := FW}} -> num(FW);
                          _ -> 1
                      end
         end,
    round((nonneg(In) * Wp + nonneg(Out) * Wg) * Wm).

%% totals() -> #{Peer => #{given => Side, received => Side, balance => Given - Received}}
%% Side: #{requests, prompt_tokens, generated_tokens, credits, models => #{Model => credits}}.
totals() ->
    Rows = try ets:tab2list(?TAB) catch error:badarg -> [] end,
    Empty = #{requests => 0, prompt_tokens => 0, generated_tokens => 0, credits => 0, models => #{}},
    ByPeer = lists:foldl(
        fun({{Peer, Dir, Model}, N, In, Out, C}, Acc) ->
                P = maps:get(Peer, Acc, #{given => Empty, received => Empty}),
                S = maps:get(Dir, P),
                S1 = S#{requests := maps:get(requests, S) + N,
                        prompt_tokens := maps:get(prompt_tokens, S) + In,
                        generated_tokens := maps:get(generated_tokens, S) + Out,
                        credits := maps:get(credits, S) + C,
                        models := maps:update_with(Model, fun(X) -> X + C end, C, maps:get(models, S))},
                Acc#{Peer => P#{Dir => S1}};
           (_, Acc) -> Acc
        end, #{}, Rows),
    maps:map(fun(_P, #{given := G, received := R} = M) ->
                     M#{balance => maps:get(credits, G) - maps:get(credits, R)}
             end, ByPeer).

%% What this DGX publishes in /scheduler for its peers to compare:
%% #{Peer => #{<<"given">> => Credits, <<"received">> => Credits}}.
published() ->
    maps:map(fun(_P, #{given := G, received := R}) ->
                     #{<<"given">> => maps:get(credits, G), <<"received">> => maps:get(credits, R)}
             end, totals()).

%% owed(Peer) -> credits this DGX owes that peer: what it received from it
%% less what it gave it (negative: the peer owes this DGX).
owed(Peer) when is_binary(Peer) ->
    try lists:foldl(fun({{P, received, _}, _, _, _, C}, A) when P =:= Peer -> A + C;
                       ({{P, given, _}, _, _, _, C}, A) when P =:= Peer -> A - C;
                       (_, A) -> A
                    end, 0, ets:tab2list(?TAB))
    catch error:badarg -> 0
    end;
owed(_) -> 0.

%% rank(Peer): the scheduler's order among other DGXs' waiting requests
%% (design 7.3): the one this DGX owes most goes first. Only an order: no
%% DGX is ever refused or limited for its balance. federation_balance_priority
%% (true) switches it off.
rank(Peer) ->
    case vllm_config:get(federation_balance_priority, true) of
        true -> owed(Peer);
        _ -> 0
    end.

%% This DGX's name in the federation (FEDERATION_NAME, as its peers name it).
self_name() ->
    case os:getenv("FEDERATION_NAME") of
        V when is_list(V), V =/= "" -> list_to_binary(V);
        _ -> to_bin(vllm_config:get(federation_name, <<>>))
    end.

%% ── Tasks (decision D5, 2026-11-21) ─────────────────────────────────────────
%% Federation tasks count in the same ledger, as the model "fed-tasks", their
%% credits from the task's usage weighed by the same table on every DGX:
%%   federation_credit_weights => #{tasks => #{cpu_second => 1000,
%%                                             ram_gb_second => 50,
%%                                             gpu_second => 20000}}
%% (provisional: one core-second priced like a coder slot's work at about a
%% twentieth of the machine; to be calibrated once tasks run for real).
task_credits(Usage) ->
    W = maps:get(tasks, vllm_config:get(federation_credit_weights, #{}), #{}),
    N = fun(K) -> case maps:get(K, Usage, 0) of V when is_number(V), V > 0 -> V; _ -> 0 end end,
    round(N(<<"cpu_seconds">>) * num(maps:get(cpu_second, W, 1000))
          + N(<<"ram_gb_seconds">>) * num(maps:get(ram_gb_second, W, 50))
          + N(<<"gpu_seconds">>) * num(maps:get(gpu_second, W, 20000))).

%% record_task(given | received, Peer, TaskId, Usage) -> ok | duplicate:
%% once per task and side (the runners retry; the marker is saved with the
%% counts, so a restart does not count it twice).
record_task(Dir, Peer, TaskId, Usage) when (Dir =:= given orelse Dir =:= received), is_binary(Peer), is_binary(TaskId) ->
    Seen = {task_seen, Dir, Peer, TaskId},
    try ets:insert_new(?TAB, {Seen}) of
        false -> duplicate;
        true ->
            C = task_credits(Usage),
            Key = {Peer, Dir, <<"fed-tasks">>},
            ets:update_counter(?TAB, Key, [{2, 1}, {5, C}], {Key, 0, 0, 0, 0}),
            ok
    catch error:badarg -> ok
    end.

%% ── gen_server: the table and its file ──────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    process_flag(trap_exit, true),
    ets:new(?TAB, [named_table, public, set, {write_concurrency, true}]),
    load(),
    erlang:send_after(?SAVE_MS, self(), save),
    {ok, #{}}.

handle_call(_Msg, _From, State) -> {reply, ok, State}.
handle_cast(_Msg, State) -> {noreply, State}.

handle_info(save, State) ->
    save(),
    erlang:send_after(?SAVE_MS, self(), save),
    {noreply, State};
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    save(),
    ok.

code_change(_Old, State, _Extra) -> {ok, State}.

file() ->
    vllm_config:get(federation_ledger_file, "/app/state/federation_ledger.config").

%% Temp file + rename, never raising: like vllm_stats:save_projects/0.
save() ->
    try
        Path = file(),
        Tmp = Path ++ ".tmp",
        ok = file:write_file(Tmp, io_lib:format("~p.~n", [#{rows => ets:tab2list(?TAB)}])),
        ok = file:rename(Tmp, Path)
    catch
        Class:Reason -> logger:warning("vllm_federation_ledger: could not save (~p:~p)", [Class, Reason])
    end.

load() ->
    Path = file(),
    case file:consult(Path) of
        {ok, [#{rows := Rows}]} when is_list(Rows) ->
            ets:insert(?TAB, [R || {{_, D, _}, _, _, _, _} = R <- Rows, D =:= given orelse D =:= received]),
            logger:notice("vllm_federation_ledger: loaded ~s (~p rows)", [Path, length(Rows)]);
        {error, enoent} -> ok;
        Other -> logger:warning("vllm_federation_ledger: ignoring unreadable ~s (~p)", [Path, Other])
    end.

%% ── Helpers ─────────────────────────────────────────────────────────────────

nonneg(N) when is_integer(N), N > 0 -> N;
nonneg(_) -> 0.

num(N) when is_number(N) -> N;
num(_) -> 1.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> list_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(_) -> <<>>.
