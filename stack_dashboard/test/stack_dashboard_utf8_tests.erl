-module(stack_dashboard_utf8_tests).
-include_lib("eunit/include/eunit.hrl").

%% Cuts never split a character, at any length, for 1- to 4-byte characters.
cut_test_() ->
    Valid = fun(B) -> is_binary(unicode:characters_to_binary(B)) end,
    Texts = [<<"plain ascii">>, binary:copy(<<"ж"/utf8>>, 100), binary:copy(<<"€"/utf8>>, 100),
             binary:copy(<<"😀"/utf8>>, 100), <<"x", (binary:copy(<<"°C ± 2 "/utf8>>, 40))/binary>>],
    [?_assert(Valid(stack_dashboard_utf8:head(T, N))) || T <- Texts, N <- lists:seq(0, 30)] ++
    [?_assert(Valid(stack_dashboard_utf8:tail(T, N))) || T <- Texts, N <- lists:seq(0, 30)] ++
    [?_assert(byte_size(stack_dashboard_utf8:tail(T, N)) =< N) || T <- Texts, N <- [1, 2, 3, 300]] ++
    [?_assertEqual(<<"short">>, stack_dashboard_utf8:tail(<<"short">>, 300)),
     ?_assertEqual(<<"x">>, stack_dashboard_utf8:tail(<<"€x"/utf8>>, 2)),
     ?_assertEqual(<<"ab">>, stack_dashboard_utf8:head(<<"ab€"/utf8>>, 4))].
