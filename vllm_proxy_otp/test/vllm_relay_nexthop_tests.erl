-module(vllm_relay_nexthop_tests).
-include_lib("eunit/include/eunit.hrl").

%% At a relay: the partner to pass a request on to, for a DGX further away.

route(To, Path, Rtt, Why) ->
    #{<<"to">> => To, <<"path">> => Path, <<"rtt_ms">> => Rtt, <<"why_not">> => Why, <<"model">> => <<"m">>}.

pick_test_() ->
    Send = <<"this DGX's owner did not consent to send this model">>,
    Rs = [route(<<"dgx-d">>, [<<"dgx-c">>], 30, [Send]),
          route(<<"dgx-d">>, [<<"dgx-e">>], 10, [<<"the partner did not consent to relay">>]),
          route(<<"dgx-d">>, [<<"dgx-f">>, <<"dgx-g">>], 5, []),
          route(<<"dgx-x">>, [<<"dgx-c">>], 1, [])],
    [{"the nearest route whose relays consented (this DGX's own send consent not asked)",
      ?_assertEqual(<<"dgx-c">>, vllm_relay:pick_next(Rs, <<"dgx-d">>, 1, []))},
     {"with hops for two relays, the nearer two-relay route", ?_assertEqual(<<"dgx-f">>, vllm_relay:pick_next(Rs, <<"dgx-d">>, 2, []))},
     {"never back through the DGXs it came through", ?_assertEqual(<<"dgx-c">>,
        vllm_relay:pick_next(Rs, <<"dgx-d">>, 2, [<<"dgx-g">>]))},
     {"a relay that did not consent: never", ?_assertEqual(none,
        vllm_relay:pick_next([lists:nth(2, Rs)], <<"dgx-d">>, 3, []))},
     {"no route to it", ?_assertEqual(none, vllm_relay:pick_next(Rs, <<"dgx-z">>, 3, []))},
     {"no relays left", ?_assertEqual(none, vllm_relay:pick_next(Rs, <<"dgx-d">>, 0, []))}].
