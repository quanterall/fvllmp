-module(vllm_federation_burst_tests).
-include_lib("eunit/include/eunit.hrl").

-define(M, <<"Qwen3-Coder-Next">>).

burst_test_() ->
    {setup,
     fun() ->
         application:set_env(vllm_proxy, federation_burst_share, #{?M => 2}),
         application:set_env(vllm_proxy, federation_share, #{?M => 1}),
         application:set_env(vllm_proxy, max_vllm_concurrent, 4),
         {ok, Pid} = vllm_federation_burst:start_link(), unlink(Pid), Pid
     end,
     fun(Pid) ->
         exit(Pid, kill),
         [application:unset_env(vllm_proxy, K) || K <- [federation_burst_share, federation_share,
                                                       max_vllm_concurrent, federation_burst_max_s]]
     end,
     fun(_) -> [fun() ->
         ok = vllm_federation_burst:reset(),
         Base = maps:get(max_concurrent, vllm_scheduler:profile(<<"federation:", ?M/binary>>)),
         ?assertEqual(0, vllm_federation_burst:extra(?M)),
         %% The reserve is 2: a first ask of 1 gets 1, a second of 5 the 1 left, a third nothing.
         ?assertMatch({1, _}, vllm_federation_burst:grant(<<"dgx-b">>, ?M, 1, 600)),
         ?assertMatch({1, _}, vllm_federation_burst:grant(<<"dgx-c">>, ?M, 5, 600)),
         ?assertMatch({0, _}, vllm_federation_burst:grant(<<"dgx-b">>, ?M, 1, 600)),
         ?assertEqual(2, vllm_federation_burst:extra(?M)),
         %% The scheduler lends share + granted, keeping one slot local (4 - 1 = 3).
         ?assertEqual(min(Base + 2, 3),
                      maps:get(max_concurrent, vllm_scheduler:profile(<<"federation:", ?M/binary>>))),
         %% A model without a reserve: nothing.
         ?assertMatch({0, _}, vllm_federation_burst:grant(<<"dgx-b">>, <<"other">>, 3, 600)),
         %% Status names the grants.
         #{<<"granted">> := G} = vllm_federation_burst:status(),
         ?assertEqual(2, length(G))
     end,
     fun() ->
         ok = vllm_federation_burst:reset(),
         %% A grant ends: here after 1 s (federation_burst_max_s caps the ask).
         application:set_env(vllm_proxy, federation_burst_max_s, 1),
         ?assertMatch({2, _}, vllm_federation_burst:grant(<<"dgx-b">>, ?M, 2, 600)),
         ?assertEqual(2, vllm_federation_burst:extra(?M)),
         timer:sleep(1100),
         ?assertEqual(0, vllm_federation_burst:extra(?M))
     end] end}.
