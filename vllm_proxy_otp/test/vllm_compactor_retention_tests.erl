-module(vllm_compactor_retention_tests).
-include_lib("eunit/include/eunit.hrl").

%% Work done for another DGX (a partner's request, a relayed one) leaves
%% nothing in this DGX's memory, not even a compaction summary (the
%% charter's first operating rule; vllm_compactor:no_retention/0).

no_retention_test() ->
    Self = self(),
    spawn(fun() ->
                  ok = vllm_compactor:no_retention(),
                  Self ! {result, vllm_compactor:persist_to_memory(<<"a summary">>, <<"_relay:dgx-a">>, <<>>)}
          end),
    receive {result, R} -> ?assertEqual(skipped, R) after 5000 -> ?assert(false) end.
