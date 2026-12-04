-module(vllm_federation_placement_tests).
-include_lib("eunit/include/eunit.hrl").

%% placement/1 with an entry that prefers a peer and keeps a local endpoint
%% (federation.sh place <model> <peer> --or-local).

-define(TAB, vllm_federation_peers).

setup() ->
    application:load(vllm_proxy),
    Old = [{K, application:get_env(vllm_proxy, K)} || K <- [model_registry, federation_enabled]],
    application:set_env(vllm_proxy, model_registry,
        #{<<"vision">> => #{peer => <<"dgx-b">>, endpoint => <<"http://vllm-server-vision:8005">>},
          <<"only-b">> => #{peer => <<"dgx-b">>},
          <<"here">>   => #{endpoint => <<"http://vllm-server:8001">>}}),
    Made = case ets:info(?TAB) of
               undefined -> ets:new(?TAB, [named_table, public, {keypos, 2}]), true;
               _ -> false
           end,
    {Old, Made}.

cleanup({Old, Made}) ->
    [case V of undefined -> application:unset_env(vllm_proxy, K); {ok, X} -> application:set_env(vllm_proxy, K, X) end
     || {K, V} <- Old],
    Made andalso ets:delete(?TAB).

placement_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        {"federation off: the preferring entry runs here, the peer-only one is unavailable", fun() ->
             application:set_env(vllm_proxy, federation_enabled, false),
             ?assertEqual(local, vllm_federation:placement(<<"vision">>)),
             ?assertMatch({unavailable, <<"dgx-b">>, federation_disabled}, vllm_federation:placement(<<"only-b">>))
         end},
        {"peer not known: the same", fun() ->
             application:set_env(vllm_proxy, federation_enabled, true),
             ?assertEqual(local, vllm_federation:placement(<<"vision">>)),
             ?assertMatch({unavailable, <<"dgx-b">>, unknown_peer}, vllm_federation:placement(<<"only-b">>))
         end},
        {"a model with an endpoint only, or not registered, is local", fun() ->
             ?assertEqual(local, vllm_federation:placement(<<"here">>)),
             ?assertEqual(local, vllm_federation:placement(<<"unregistered">>))
         end}
    ] end}.
