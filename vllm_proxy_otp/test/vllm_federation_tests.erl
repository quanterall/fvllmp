-module(vllm_federation_tests).
-include_lib("eunit/include/eunit.hrl").

-define(QWEN, <<"Qwen3-Coder-Next">>).
-define(QKEY, <<"_federation:Qwen3-Coder-Next">>).

sched(IF, Max, Queue) ->
    #{<<"in_flight_total">> => IF, <<"max_concurrent">> => Max, <<"queue_depth">> => Queue}.

status(Max, IF, Slots, Queue) ->
    #{max_concurrent => Max, in_flight_total => IF, project_slots => Slots, queue_depth => Queue}.

%% ── How many slots of a model a DGX lends ───────────────────────────────────

share_slots_test() ->
    ?assertEqual(1, vllm_resource_manager:share_slots(1, 2)),
    ?assertEqual(1, vllm_resource_manager:share_slots(5, 2)),   % one slot always stays local
    ?assertEqual(0, vllm_resource_manager:share_slots(0, 2)),   % 0: never lent
    ?assertEqual(0, vllm_resource_manager:share_slots(1, 1)),   % a single slot is never lent
    ?assertEqual(2, vllm_resource_manager:share_slots(2, 3)),
    ?assertEqual(0, vllm_resource_manager:share_slots(undefined, 2)).

%% ── What a DGX reports as free for the other, per model ─────────────────────

capacity_free_shared_slot_test() ->
    ?assertMatch(#{<<"available">> := 1, <<"share_slots">> := 1, <<"in_use">> := 0},
                 vllm_federation:capacity(status(2, 1, #{<<"proj_a">> => 1}, 0), 1, ?QKEY)).

capacity_all_slots_busy_test() ->
    ?assertMatch(#{<<"available">> := 0},
                 vllm_federation:capacity(status(2, 2, #{<<"proj_a">> => 2}, 0), 1, ?QKEY)).

capacity_share_used_up_test() ->
    ?assertMatch(#{<<"available">> := 0, <<"in_use">> := 1},
                 vllm_federation:capacity(status(3, 1, #{?QKEY => 1}, 0), 1, ?QKEY)).

capacity_local_waiting_goes_first_test() ->
    ?assertMatch(#{<<"available">> := 0},
                 vllm_federation:capacity(status(4, 1, #{}, 1), 2, ?QKEY)).

capacity_unknown_status_test() ->
    ?assertMatch(#{<<"available">> := 0}, vllm_federation:capacity(#{error => unavailable}, 1, ?QKEY)).

offers_per_model_test() ->
    Offers = vllm_federation:offers(status(2, 0, #{}, 0), #{?QWEN => 1}),
    ?assertMatch(#{<<"models">> := #{?QWEN := #{<<"available">> := 1}}}, Offers),
    %% nomic-embed-text is not listed, so nothing of it is offered.
    ?assertNot(maps:is_key(<<"nomic-embed-text">>, maps:get(<<"models">>, Offers))).

%% ── How the other DGX reads that ────────────────────────────────────────────

peer_offering_the_model_test() ->
    Resp = #{<<"scheduler">> => sched(1, 2, 0),
             <<"federation">> => #{<<"models">> => #{?QWEN => #{<<"available">> => 1}}}},
    ?assertEqual(available, vllm_federation:availability(Resp, ?QWEN)),
    %% A model the peer does not lend is never sent there.
    ?assertEqual(busy, vllm_federation:availability(Resp, <<"nomic-embed-text">>)).

peer_with_no_free_shared_slot_test() ->
    Resp = #{<<"scheduler">> => sched(0, 2, 0),
             <<"federation">> => #{<<"models">> => #{?QWEN => #{<<"available">> => 0}}}},
    %% A free slot is not enough when it is not a shared one.
    ?assertEqual(busy, vllm_federation:availability(Resp, ?QWEN)).

peer_with_single_figure_test() ->
    Resp = #{<<"scheduler">> => sched(1, 2, 0), <<"federation">> => #{<<"available">> => 1}},
    ?assertEqual(available, vllm_federation:availability(Resp, ?QWEN)).

older_peer_without_block_test() ->
    ?assertEqual(available, vllm_federation:availability(#{<<"scheduler">> => sched(1, 2, 0)}, ?QWEN)),
    ?assertEqual(busy, vllm_federation:availability(#{<<"scheduler">> => sched(2, 2, 0)}, ?QWEN)),
    ?assertEqual(busy, vllm_federation:availability(#{<<"scheduler">> => sched(1, 2, 1)}, ?QWEN)).

%% ── A lost poll does not take the peer out of service ──────────────────────

missed_polls_test_() ->
    {setup,
     fun() -> {ok, Apps} = application:ensure_all_started(gun), Apps end,
     fun(Apps) -> [application:stop(A) || A <- lists:reverse(Apps)] end,
     fun() ->
         %% Nothing listens on port 1: every poll fails at once.
         Peer0 = vllm_federation:with_status(
                     vllm_federation:make_peer(#{name => <<"dgx-b">>,
                                                 url => <<"http://127.0.0.1:1">>,
                                                 token => <<"t">>}), available),
         P1 = vllm_federation:poll_peer(Peer0),
         ?assertEqual({available, 1}, vllm_federation:peer_state(P1)),
         P2 = vllm_federation:poll_peer(P1),
         ?assertEqual({available, 2}, vllm_federation:peer_state(P2)),
         P3 = vllm_federation:poll_peer(P2),
         ?assertEqual({unreachable, 3}, vllm_federation:peer_state(P3)),
         %% A peer never reached is not made available by a miss.
         Fresh = vllm_federation:make_peer(#{name => <<"dgx-c">>,
                                             url => <<"http://127.0.0.1:1">>,
                                             token => <<"t">>}),
         ?assertEqual({unreachable, 1},
                      vllm_federation:peer_state(vllm_federation:poll_peer(Fresh)))
     end}.

%% ── Health per model (vllm_model_health) ────────────────────────────────────

%% With the health table holding Health ({Model, Healthy}), run Fun.
with_health(Health, Fun) ->
    T = case ets:info(vllm_model_health) of
            undefined -> ets:new(vllm_model_health, [named_table, public, set]);
            _ -> vllm_model_health
        end,
    [ets:insert(T, {M, #{healthy => H, missed => 0, since => 0, endpoint => <<"x:1">>}}) || {M, H} <- Health],
    try Fun() after ets:delete(T) end.

offers_lend_nothing_of_a_model_that_is_down_test() ->
    with_health([{?QWEN, false}], fun() ->
        Offers = vllm_federation:offers(status(2, 0, #{}, 0), #{?QWEN => 1}),
        ?assertMatch(#{<<"models">> := #{?QWEN := #{<<"available">> := 0, <<"healthy">> := false}}}, Offers)
    end).

offers_lend_a_healthy_model_test() ->
    with_health([{?QWEN, true}], fun() ->
        Offers = vllm_federation:offers(status(2, 0, #{}, 0), #{?QWEN => 1}),
        ?assertMatch(#{<<"models">> := #{?QWEN := #{<<"available">> := 1, <<"healthy">> := true}}}, Offers)
    end).

%% Not started (no table): no claim either way, the slots are lent as before.
offers_without_health_checks_test() ->
    ?assertEqual(undefined, ets:info(vllm_model_health)),
    ?assertMatch(#{<<"models">> := #{?QWEN := #{<<"available">> := 1}}},
                 vllm_federation:offers(status(2, 0, #{}, 0), #{?QWEN => 1})).

peer_says_the_model_is_down_test() ->
    Resp = #{<<"model_health">> => #{<<"Qwen2.5-VL-7B-Instruct">> => #{<<"healthy">> => false},
                                     ?QWEN => #{<<"healthy">> => true}}},
    ?assert(vllm_federation:model_down(Resp, <<"Qwen2.5-VL-7B-Instruct">>)),
    ?assertNot(vllm_federation:model_down(Resp, ?QWEN)),
    %% A model the peer says nothing about, and a peer from before
    %% model_health, are not counted as down: the request is tried.
    ?assertNot(vllm_federation:model_down(Resp, <<"nomic-embed-text">>)),
    ?assertNot(vllm_federation:model_down(#{<<"scheduler">> => sched(0, 2, 0)}, ?QWEN)).

%% ── A conversation stays on the DGX it moved to ─────────────────────────────

conv(First, Rest) ->
    #{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => First} | Rest]}.

conversation_key_test() ->
    K1 = vllm_preprocess:conversation_key(<<"proj_a">>, conv(<<"Fix the bug">>, [])),
    %% The history grows; the conversation is the same.
    K2 = vllm_preprocess:conversation_key(<<"proj_a">>,
                                          conv(<<"Fix the bug">>, [#{<<"role">> => <<"assistant">>, <<"content">> => <<"Done">>},
                                                                   #{<<"role">> => <<"user">>, <<"content">> => <<"Now the tests">>}])),
    ?assertEqual(K1, K2),
    ?assertNotEqual(K1, vllm_preprocess:conversation_key(<<"proj_a">>, conv(<<"Another task">>, []))),
    ?assertNotEqual(K1, vllm_preprocess:conversation_key(<<"proj_b">>, conv(<<"Fix the bug">>, []))),
    ?assertEqual(undefined, vllm_preprocess:conversation_key(<<"proj_a">>, #{<<"messages">> => []})).

offering(Avail) ->
    #{<<"federation">> => #{<<"models">> => #{?QWEN => #{<<"available">> => Avail}}},
      <<"model_health">> => #{?QWEN => #{<<"healthy">> => true}}}.

sticky_test_() ->
    {setup,
     fun() -> application:set_env(vllm_proxy, federation_enabled, true),
              application:set_env(vllm_proxy, charter_required, false),   % not about the charter
              application:set_env(vllm_proxy, federation_sticky_ttl_ms, 600000),
              vllm_federation:tables() end,
     fun(_) -> application:unset_env(vllm_proxy, federation_enabled),
               application:unset_env(vllm_proxy, federation_sticky_ttl_ms),
               [ets:delete(T) || T <- [vllm_federation_peers, vllm_federation_claims, vllm_federation_sticky]] end,
     fun() ->
         Peer = fun(Sched) -> vllm_federation:with_sched(
                                  vllm_federation:with_status(
                                      vllm_federation:make_peer(#{name => <<"dgx-b">>, url => <<"http://10.0.0.2:8002">>,
                                                                  token => <<"t">>}), available), Sched) end,
         ets:insert(vllm_federation_peers, Peer(offering(2))),
         %% Never moved: no peer.
         ?assertEqual(none, vllm_federation:sticky_peer(<<"conv_1">>, ?QWEN)),
         ?assertEqual(none, vllm_federation:sticky_peer(undefined, ?QWEN)),
         %% Moved to dgx-b: the next turn goes there while it lends a slot.
         ok = vllm_federation:remember(<<"conv_1">>, #{name => <<"dgx-b">>}),
         ?assertMatch(#{name := <<"dgx-b">>}, vllm_federation:sticky_peer(<<"conv_1">>, ?QWEN)),
         %% Its model goes down: the conversation runs here, and is forgotten.
         ets:insert(vllm_federation_peers,
                    Peer((offering(2))#{<<"model_health">> => #{?QWEN => #{<<"healthy">> => false}}})),
         ?assertEqual(none, vllm_federation:sticky_peer(<<"conv_1">>, ?QWEN)),
         ?assertEqual([], ets:lookup(vllm_federation_sticky, <<"conv_1">>)),
         %% Not used for longer than the TTL: forgotten.
         ets:insert(vllm_federation_peers, Peer(offering(2))),
         application:set_env(vllm_proxy, federation_sticky_ttl_ms, 0),
         ets:insert(vllm_federation_sticky, {<<"conv_2">>, <<"dgx-b">>, erlang:monotonic_time(millisecond) - 10}),
         ?assertEqual(none, vllm_federation:sticky_peer(<<"conv_2">>, ?QWEN)),
         %% No free slot there: runs here (the slot is not stolen).
         application:set_env(vllm_proxy, federation_sticky_ttl_ms, 600000),
         ets:insert(vllm_federation_peers, Peer(offering(0))),
         ok = vllm_federation:remember(<<"conv_3">>, #{name => <<"dgx-b">>}),
         ?assertEqual(none, vllm_federation:sticky_peer(<<"conv_3">>, ?QWEN))
     end}.
