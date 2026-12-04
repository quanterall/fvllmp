-module(vllm_scheduler_rank_tests).
-include_lib("eunit/include/eunit.hrl").

%% Other DGXs' requests waiting for the lent slots: the one this DGX owes
%% most goes first (design 7.3); same rank, first come.

rank_order_test_() ->
    {setup,
     fun() ->
             application:set_env(vllm_proxy, max_vllm_concurrent, 1),
             application:set_env(vllm_proxy, queue_timeout_ms, 0),
             application:set_env(vllm_proxy, resource_profiles_file, "/tmp/vllm_rank_test_profiles.config"),
             application:set_env(vllm_proxy, resource_profiles,
                                 #{<<"peers">> => #{priority => 1, max_concurrent => 1},
                                   <<"default">> => #{priority => 5, max_concurrent => 1}}),
             {ok, Pid} = vllm_scheduler:start_link(),
             unlink(Pid), Pid
     end,
     fun(Pid) -> exit(Pid, kill), [application:unset_env(vllm_proxy, K) || K <- [max_vllm_concurrent, queue_timeout_ms, resource_profiles, resource_profiles_file]] end,
     fun(_) -> {timeout, 30, fun order/0} end}.

order() ->
    Me = self(),
    ok = vllm_scheduler:acquire(<<"_local">>, <<"default">>),   % the one slot, held
    Wait = fun(Name, Rank) ->
                   P = spawn(fun() ->
                                 ok = vllm_scheduler:acquire(<<"_peers">>, <<"peers">>, Rank),
                                 Me ! {granted, Name},
                                 receive release -> vllm_scheduler:release(self(), <<"_peers">>) end
                         end),
                   timer:sleep(50),
                   P
           end,
    Pids = [{N, Wait(N, R)} || {N, R} <- [{owes_us, -500}, {first_even, 0}, {we_owe_most, 900}, {second_even, 0}]],
    vllm_scheduler:release(self(), <<"_local">>),
    Order = [receive {granted, N} -> proplists:get_value(N, Pids) ! release, N after 5000 -> timeout end || _ <- Pids],
    ?assertEqual([we_owe_most, first_even, second_even, owes_us], Order).
