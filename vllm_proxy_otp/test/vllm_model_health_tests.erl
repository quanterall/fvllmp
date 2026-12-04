-module(vllm_model_health_tests).
-include_lib("eunit/include/eunit.hrl").

%% Which models a DGX checks: those it serves itself.
targets_test() ->
    Registry = #{<<"Qwen3-Coder-Next">> => #{endpoint => <<"http://vllm-server:8001">>},
                 <<"qwen3-32b">> => #{endpoint => <<"http://vllm-server:8001">>, model => <<"Qwen3-Coder-Next">>},
                 <<"Qwen2.5-VL-7B-Instruct">> => #{peer => <<"dgx-b">>},
                 <<"broken">> => #{endpoint => <<"not a url">>}},
    T = lists:sort(vllm_model_health:targets(Registry)),
    ?assertEqual([{<<"Qwen3-Coder-Next">>, {"vllm-server", 8001}},
                  {<<"qwen3-32b">>, {"vllm-server", 8001}}], T).

%% The served model is checked even when the registry does not name it.
targets_add_the_served_model_test() ->
    T = vllm_model_health:targets(#{<<"nomic-embed-text">> => #{endpoint => <<"http://vllm-embedder:8004">>}}),
    ?assert(lists:keymember(<<"Qwen3-Coder-Next">>, 1, T)),
    ?assert(lists:keymember(<<"nomic-embed-text">>, 1, T)).

%% Down only after three failed checks in a row; up at the first success.
missed_checks_test() ->
    ets:new(vllm_model_health, [named_table, public, set]),
    try
        M = <<"vision">>, Ep = {"vllm-server-vision", 8005},
        ?assert(vllm_model_health:record_result(M, Ep, false)),
        ?assert(vllm_model_health:record_result(M, Ep, false)),
        ?assertNot(vllm_model_health:record_result(M, Ep, false)),
        ?assertNot(vllm_model_health:healthy(M)),
        ?assert(vllm_model_health:record_result(M, Ep, true)),
        ?assert(vllm_model_health:healthy(M)),
        %% Never checked: no claim, counted healthy.
        ?assert(vllm_model_health:healthy(<<"unknown">>))
    after
        ets:delete(vllm_model_health)
    end.

http_status_test() ->
    ?assert(vllm_model_health:is_http_2xx(<<"HTTP/1.1 200 OK\r\n">>)),
    ?assertNot(vllm_model_health:is_http_2xx(<<"HTTP/1.1 503 Service Unavailable\r\n">>)),
    ?assertNot(vllm_model_health:is_http_2xx(<<>>)).
