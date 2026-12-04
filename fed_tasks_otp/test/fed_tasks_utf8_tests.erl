-module(fed_tasks_utf8_tests).
-include_lib("eunit/include/eunit.hrl").

%% Cuts never split a character, at any length, for 1- to 4-byte characters.
cut_test_() ->
    Valid = fun(B) -> is_binary(unicode:characters_to_binary(B)) end,
    Texts = [<<"plain ascii">>, binary:copy(<<"ж"/utf8>>, 100), binary:copy(<<"€"/utf8>>, 100),
             binary:copy(<<"😀"/utf8>>, 100), <<"x", (binary:copy(<<"°C ± 2 "/utf8>>, 40))/binary>>],
    [?_assert(Valid(fed_tasks_utf8:head(T, N))) || T <- Texts, N <- lists:seq(0, 30)] ++
    [?_assert(Valid(fed_tasks_utf8:tail(T, N))) || T <- Texts, N <- lists:seq(0, 30)] ++
    [?_assert(byte_size(fed_tasks_utf8:tail(T, N)) =< N) || T <- Texts, N <- [1, 2, 3, 300]] ++
    [?_assertEqual(<<"short">>, fed_tasks_utf8:tail(<<"short">>, 300)),
     ?_assertEqual(<<"x">>, fed_tasks_utf8:tail(<<"€x"/utf8>>, 2)),
     ?_assertEqual(<<"ab">>, fed_tasks_utf8:head(<<"ab€"/utf8>>, 4))].

%% A container may print bytes that are not UTF-8 at all: stored and answered
%% with force_utf8 they are replaced, not a crash (fed_tasks_store, _http).
invalid_output_test() ->
    Log = <<"ok ", 255, 254, " done">>,
    ?assertError(_, jiffy:encode(#{<<"stdout">> => Log})),
    ?assert(is_binary(iolist_to_binary(jiffy:encode(#{<<"stdout">> => Log}, [force_utf8])))).
