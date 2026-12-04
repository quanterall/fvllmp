-module(vllm_federation_reach_tests).
-include_lib("eunit/include/eunit.hrl").

-define(M, <<"coder">>).

own(N) -> #{?M => #{<<"available">> => N}}.
sched(Reachable) -> #{<<"federation">> => #{<<"reachable">> => Reachable}}.
e(H, S, R) -> #{<<"hops">> => H, <<"slots">> => S, <<"rtt_ms">> => R}.

with_hops(H, F) ->
    application:set_env(vllm_proxy, federation_advert_hops, H),
    try F() after application:unset_env(vllm_proxy, federation_advert_hops) end.

%% A chain C - B - A: what A advertises, from B's answer (B learned C).
chain_test() ->
    with_hops(3, fun() ->
        B = sched(#{?M => [e(0, 2, 0), e(1, 3, 10)]}),
        ?assertEqual(#{?M => [e(0, 1, 0), e(1, 2, 20), e(2, 3, 30)]},
                     vllm_federation_reach:advertised(own(1), [{<<"b">>, B, 20}], undefined))
    end).

%% The hop limit cuts what is passed on.
hop_limit_test() ->
    with_hops(2, fun() ->
        B = sched(#{?M => [e(0, 2, 0), e(1, 3, 10)]}),
        ?assertEqual(#{?M => [e(0, 1, 0), e(1, 2, 20)]},
                     vllm_federation_reach:advertised(own(1), [{<<"b">>, B, 20}], undefined))
    end).

%% Split horizon: B is not told what A learned from B.
split_horizon_test() ->
    B = sched(#{?M => [e(0, 2, 0)]}),
    C = sched(#{?M => [e(0, 4, 0)]}),
    Views = [{<<"b">>, B, 20}, {<<"c">>, C, 50}],
    ?assertEqual(#{?M => [e(0, 1, 0), e(1, 4, 50)]},
                 vllm_federation_reach:advertised(own(1), Views, <<"b">>)),
    ?assertEqual(#{?M => [e(0, 1, 0), e(1, 6, 20)]},
                 vllm_federation_reach:advertised(own(1), Views, undefined)).

%% Same distance from two peers: slots summed, the lowest round trip kept.
merge_test() ->
    Views = [{<<"b">>, sched(#{?M => [e(0, 2, 0)]}), 30},
             {<<"c">>, sched(#{?M => [e(0, 1, 0)]}), 12}],
    ?assertEqual(#{?M => [e(1, 3, 12)]}, vllm_federation_reach:view(Views)).

%% A peer from before reach reports only its own free slots.
old_peer_test() ->
    Old = #{<<"federation">> => #{<<"models">> => #{?M => #{<<"available">> => 2}}}},
    ?assertEqual(#{?M => [e(1, 2, 7)]}, vllm_federation_reach:view([{<<"b">>, Old, 7}])).

%% Nothing free here and nothing learned: nothing advertised; zero slots
%% and malformed figures from a peer are ignored.
empty_and_bad_test() ->
    ?assertEqual(#{}, vllm_federation_reach:advertised(own(0), [], undefined)),
    Bad = sched(#{?M => [e(0, 0, 0), e(-1, 2, 0), #{<<"hops">> => <<"x">>}, e(0, 99999, 0), not_a_map],
                  <<"other">> => not_a_list}),
    ?assertEqual(#{}, vllm_federation_reach:view([{<<"b">>, Bad, 5}])),
    ?assertEqual(#{}, vllm_federation_reach:view([{<<"b">>, not_a_map, 5}])).

%% Several models stay apart.
models_apart_test() ->
    B = sched(#{?M => [e(0, 1, 0)], <<"vision">> => [e(0, 2, 0)]}),
    ?assertEqual(#{?M => [e(1, 1, 9)], <<"vision">> => [e(1, 2, 9)]},
                 vllm_federation_reach:view([{<<"b">>, B, 9}])).
