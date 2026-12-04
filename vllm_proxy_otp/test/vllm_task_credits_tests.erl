-module(vllm_task_credits_tests).
-include_lib("eunit/include/eunit.hrl").

%% Federation tasks in the ledger (decision D5).

credits_test_() ->
    [{"weighed by the default table", ?_assertEqual(2 * 1000 + 10 * 50 + 3 * 20000,
        vllm_federation_ledger:task_credits(#{<<"cpu_seconds">> => 2, <<"ram_gb_seconds">> => 10, <<"gpu_seconds">> => 3}))},
     {"the federation's own table", fun() ->
         application:set_env(vllm_proxy, federation_credit_weights,
                             #{tasks => #{cpu_second => 10, ram_gb_second => 1, gpu_second => 100}}),
         try ?assertEqual(25, vllm_federation_ledger:task_credits(#{<<"cpu_seconds">> => 2, <<"ram_gb_seconds">> => 5}))
         after application:unset_env(vllm_proxy, federation_credit_weights)
         end
     end},
     {"nonsense counts as nothing", ?_assertEqual(0,
        vllm_federation_ledger:task_credits(#{<<"cpu_seconds">> => -5, <<"gpu_seconds">> => <<"x">>}))}].

record_test_() ->
    {setup,
     fun() -> application:set_env(vllm_proxy, federation_ledger_file, "/tmp/vllm_task_ledger_test.config"),
              file:delete("/tmp/vllm_task_ledger_test.config"),
              {ok, P} = vllm_federation_ledger:start_link(), unlink(P), P end,
     fun(P) -> exit(P, kill), file:delete("/tmp/vllm_task_ledger_test.config") end,
     fun(_) -> fun() ->
         U = #{<<"cpu_seconds">> => 1},
         ?assertEqual(ok, vllm_federation_ledger:record_task(given, <<"dgx-b">>, <<"t1">>, U)),
         ?assertEqual(duplicate, vllm_federation_ledger:record_task(given, <<"dgx-b">>, <<"t1">>, U)),
         ?assertEqual(ok, vllm_federation_ledger:record_task(received, <<"dgx-b">>, <<"t1">>, U)),
         #{<<"dgx-b">> := #{given := G, received := R}} = vllm_federation_ledger:totals(),
         ?assertEqual({1000, 1, 1000}, {maps:get(credits, G), maps:get(requests, G), maps:get(credits, R)}),
         ?assertEqual(1000, maps:get(<<"fed-tasks">>, maps:get(models, G)))
     end end}.
