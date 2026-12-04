-module(vllm_model_family_tests).
-include_lib("eunit/include/eunit.hrl").

%% Model families (design, open question 9): credits by family, and offers
%% by family when the family allows it.

-define(A, <<"coder-a">>).
-define(B, <<"coder-b">>).

offering(Model, Avail) ->
    #{<<"federation">> => #{<<"models">> => #{Model => #{<<"available">> => Avail}}},
      <<"model_health">> => #{Model => #{<<"healthy">> => true}}}.

families(Sub) ->
    application:set_env(vllm_proxy, federation_model_families,
                        #{<<"coder">> => #{models => [?A, ?B], credit_weight => 2.5, substitute => Sub}}).

family_test_() ->
    {setup,
     fun() -> application:set_env(vllm_proxy, federation_enabled, true),
              application:set_env(vllm_proxy, charter_required, false),   % not about the charter
              application:set_env(vllm_proxy, federation_prefer_local, false),   % straight to the partners
              vllm_federation:tables() end,
     fun(_) -> [application:unset_env(vllm_proxy, K) || K <- [federation_enabled, federation_prefer_local, federation_model_families,
                                                             federation_credit_weights]],
               [ets:delete(T) || T <- [vllm_federation_peers, vllm_federation_claims, vllm_federation_sticky]] end,
     fun() ->
         Peer = fun(Sched) -> vllm_federation:with_sched(vllm_federation:with_status(
                    vllm_federation:make_peer(#{name => <<"dgx-b">>, url => <<"http://10.0.0.2:8002">>, token => <<"t">>}),
                    available), Sched) end,
         ets:insert(vllm_federation_peers, Peer(offering(?B, 2))),
         families(false),
         ?assertEqual(none, vllm_federation:best_available_peer()),   % served_model is not in it
         ?assertMatch({<<"coder">>, _}, vllm_federation:family_of(?A)),
         ?assertEqual(none, vllm_federation:family_of(<<"other">>)),
         %% Substitution off: no partner lends coder-a.
         ?assertEqual(none, vllm_federation:best_available_peer(undefined, undefined, ?A)),
         %% On: the partner lending coder-b, named so the request is rewritten.
         families(true),
         ?assertMatch(#{name := <<"dgx-b">>, substitute_model := ?B},
                      vllm_federation:best_available_peer(undefined, undefined, ?A)),
         %% The exact model, when a partner lends it, is preferred: no substitute.
         ets:delete_all_objects(vllm_federation_claims),
         ets:insert(vllm_federation_peers, Peer(offering(?A, 1))),
         P = vllm_federation:best_available_peer(undefined, undefined, ?A),
         ?assert(is_map(P) andalso not maps:is_key(substitute_model, P)),
         %% Credits: the family's weight, unless the model has its own.
         ?assertEqual(round((10 + 2 * 130) * 2.5), vllm_federation_ledger:credits(?A, 10, 2)),
         application:set_env(vllm_proxy, federation_credit_weights, #{models => #{?A => 4}}),
         ?assertEqual((10 + 2 * 130) * 4, vllm_federation_ledger:credits(?A, 10, 2)),
         ?assertEqual(10 + 2 * 130, vllm_federation_ledger:credits(<<"other">>, 10, 2))
     end}.
