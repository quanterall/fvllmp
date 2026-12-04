%%% vllm_federation_reach — free capacity reachable through each DGX, per
%%% model and distance (docs/FEDERATION-DESIGN.md, 8.1).
%%%
%%% Why: a DGX knows only the DGXs it paired with. For a burst it needs to
%%% know where, beyond them, capacity is free, without a registry or a
%%% coordinator. Like a distance-vector routing protocol, each DGX adds to
%%% its /scheduler answer what can be reached THROUGH it:
%%%
%%%   "reachable": {Model: [{"hops": 0, "slots": S0, "rtt_ms": 0},
%%%                         {"hops": 1, "slots": S1, "rtt_ms": R1}, ...]}
%%%
%%% hops 0 is its own free lendable slots (the offers of /scheduler); hops N
%%% is what its peers advertised at N-1, with their poll round trip added.
%%% Same model and distance from several peers: slots summed, the lowest
%%% round trip kept. Nothing extra is sent: it rides on the 5 s poll.
%%%
%%%   - split horizon: the member asking is not told back what was learned
%%%     from it (named by its token; a peer and member of the same DGX
%%%     carry the same name);
%%%   - federation_advert_hops (default 3) distances are advertised:
%%%     hops 0 .. H-1;
%%%   - only peers that answer their polls count (an unreachable one's
%%%     figures are dropped with it);
%%%   - advisory: a figure can count capacity reachable over two paths, and
%%%     ages one poll per hop. It steers a search; the DGX that lends
%%%     still decides at request time. Nothing decides on it yet (step 1).
-module(vllm_federation_reach).

-export([advertised/3, view/1, entries/1, max_hops/0]).

-define(MAX_SLOTS, 10000).   %% a figure above this from a peer is ignored

-spec max_hops() -> pos_integer().
max_hops() ->
    case vllm_config:get(federation_advert_hops, 3) of
        H when is_integer(H), H >= 1 -> min(H, 20);
        _ -> 3
    end.

%% advertised(OwnModels, Views, Caller): what this DGX tells Caller.
%% OwnModels: the "models" map of vllm_federation:offers/2.
%% Views: [{PeerName, LastSchedulerAnswer, RttMs}] of the peers that answer.
%% Caller: the member asking, or undefined (not a member: nothing left out).
-spec advertised(map(), list(), binary() | undefined) -> map().
advertised(OwnModels, Views, Caller) ->
    H = max_hops(),
    Own = [{M, 0, A, 0} || {M, #{<<"available">> := A}} <- maps:to_list(OwnModels),
                           is_binary(M), is_integer(A), A > 0],
    to_json(merge(Own ++ learned([V || {Name, _, _} = V <- Views, Name =/= Caller], H))).

%% view(Views): what this DGX can reach through its peers, counted from
%% here (a direct peer's own slots are hops 1), up to max_hops().
-spec view(list()) -> map().
view(Views) ->
    to_json(merge(learned(Views, max_hops() + 1))).

%% A peer's entries, from hops 0 at the peer. A peer from before this
%% module reports only its own free slots ("models"): hops 0.
-spec entries(map()) -> [{binary(), non_neg_integer(), pos_integer(), number()}].
entries(#{<<"federation">> := #{<<"reachable">> := R}}) when is_map(R) ->
    [{M, Hops, Slots, num(maps:get(<<"rtt_ms">>, E, 0))}
     || {M, L} <- maps:to_list(R), is_binary(M), is_list(L),
        #{<<"hops">> := Hops, <<"slots">> := Slots} = E <- L,
        is_integer(Hops), Hops >= 0, is_integer(Slots), Slots > 0, Slots =< ?MAX_SLOTS];
entries(#{<<"federation">> := #{<<"models">> := Ms}}) when is_map(Ms) ->
    [{M, 0, A, 0} || {M, #{<<"available">> := A}} <- maps:to_list(Ms),
                     is_binary(M), is_integer(A), A > 0, A =< ?MAX_SLOTS];
entries(_) ->
    [].

%% ── Internal ────────────────────────────────────────────────────────────────

learned(Views, Limit) ->
    [{M, Hops + 1, Slots, Rtt + PeerRtt}
     || {_Name, Sched, PeerRtt} <- Views, is_map(Sched),
        {M, Hops, Slots, Rtt} <- entries(Sched), Hops + 1 < Limit].

merge(Entries) ->
    lists:foldl(fun({M, Hops, Slots, Rtt}, Acc) ->
                        maps:update_with({M, Hops},
                                         fun({S, R}) -> {S + Slots, min(R, Rtt)} end,
                                         {Slots, Rtt}, Acc)
                end, #{}, Entries).

to_json(Merged) ->
    ByModel = maps:fold(fun({M, Hops}, {S, R}, Acc) ->
                                E = #{<<"hops">> => Hops, <<"slots">> => S, <<"rtt_ms">> => round(R)},
                                maps:update_with(M, fun(L) -> [E | L] end, [E], Acc)
                        end, #{}, Merged),
    maps:map(fun(_M, L) -> lists:sort(fun(A, B) -> maps:get(<<"hops">>, A) =< maps:get(<<"hops">>, B) end, L) end,
             ByModel).

num(N) when is_number(N), N >= 0 -> N;
num(_) -> 0.
