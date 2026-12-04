-module(vllm_federation_ledger_tests).
-include_lib("eunit/include/eunit.hrl").

-define(QWEN, <<"Qwen3-Coder-Next">>).
-define(VL, <<"Qwen2.5-VL-7B-Instruct">>).

with_table(Fun) ->
    ets:new(vllm_federation_ledger, [named_table, public, set]),
    try Fun() after ets:delete(vllm_federation_ledger) end.

%% Credits with no table: prompt 1, generated 130 (the calibration), model 1.
credits_default_weights_test() ->
    ?assertEqual(30000 + 130 * 1000, vllm_federation_ledger:credits(?QWEN, 30000, 1000)).

credits_with_weights_test() ->
    application:set_env(vllm_proxy, federation_credit_weights,
                        #{prompt => 1, generated => 10, models => #{?VL => 0.25}}),
    try
        ?assertEqual(2000 + 10 * 100, vllm_federation_ledger:credits(?QWEN, 2000, 100)),
        ?assertEqual(round((2000 + 10 * 100) * 0.25), vllm_federation_ledger:credits(?VL, 2000, 100))
    after
        application:unset_env(vllm_proxy, federation_credit_weights)
    end.

totals_and_balance_test() ->
    with_table(fun() ->
        ok = vllm_federation_ledger:record(given, <<"dgx-b">>, ?QWEN, 1000, 10),
        ok = vllm_federation_ledger:record(given, <<"dgx-b">>, ?QWEN, 500, 0),
        ok = vllm_federation_ledger:record(received, <<"dgx-b">>, ?VL, 200, 5),
        ok = vllm_federation_ledger:record(received, <<"dgx-b">>, ?QWEN, 0, 0),   % nothing: not counted
        #{<<"dgx-b">> := #{given := G, received := R, balance := B}} = vllm_federation_ledger:totals(),
        ?assertMatch(#{requests := 2, prompt_tokens := 1500, generated_tokens := 10, credits := 2800}, G),
        ?assertMatch(#{requests := 1, credits := 850}, R),
        ?assertEqual(1950, B),
        ?assertEqual(#{<<"dgx-b">> => #{<<"given">> => 2800, <<"received">> => 850}},
                     vllm_federation_ledger:published())
    end).

%% A request is credited only when its process was tagged, and only once untagged no more.
tagging_test() ->
    with_table(fun() ->
        ok = vllm_federation_ledger:tagged_usage(100, 1),           % untagged: nothing
        ok = vllm_federation_ledger:tag(received, <<"dgx-b">>, ?QWEN),
        ok = vllm_federation_ledger:tagged_usage(100, 1),
        ok = vllm_federation_ledger:untag(),
        ok = vllm_federation_ledger:tagged_usage(100, 1),
        ?assertMatch(#{<<"dgx-b">> := #{received := #{requests := 1, credits := 230}}},
                     vllm_federation_ledger:totals()),
        %% A peer with no name is not tagged at all.
        ok = vllm_federation_ledger:tag(given, <<>>, ?QWEN),
        ok = vllm_federation_ledger:tagged_usage(100, 1),
        ?assertEqual([<<"dgx-b">>], maps:keys(vllm_federation_ledger:totals()))
    end).

%% Not started (no table): a request is never broken by the ledger.
not_started_test() ->
    ?assertEqual(ok, vllm_federation_ledger:record(given, <<"dgx-b">>, ?QWEN, 10, 1)),
    ?assertEqual(#{}, vllm_federation_ledger:totals()).
