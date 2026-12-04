-module(pearl_utf8_tests).
-include_lib("eunit/include/eunit.hrl").

%% A cut never splits a character, at any offset, for 1- to 4-byte
%% characters; and a text short enough is kept whole.
prefix_test_() ->
    Valid = fun(B) -> is_binary(unicode:characters_to_binary(B)) end,
    Texts = [<<"plain ascii text">>,
             binary:copy(<<"ж"/utf8>>, 200), binary:copy(<<"€"/utf8>>, 200),
             binary:copy(<<"😀"/utf8>>, 200),
             <<"Autoclave AC-", (binary:copy(<<"°C ± 2 "/utf8>>, 80))/binary>>],
    [?_assert(Valid(pearl_utf8:prefix(T, N))) || T <- Texts, N <- lists:seq(0, 40) ++ [159, 160, 161]] ++
    [?_assert(byte_size(pearl_utf8:prefix(T, N)) =< N) || T <- Texts, N <- [1, 2, 3, 160]] ++
    [?_assertEqual(<<"short">>, pearl_utf8:prefix(<<"short">>, 160)),
     ?_assertEqual(<<"ab">>, pearl_utf8:prefix(<<"ab", "€"/utf8>>, 4)),       % € is 3 bytes: dropped
     ?_assertEqual(<<"ab", "€"/utf8>>, pearl_utf8:prefix(<<"ab", "€"/utf8, "x">>, 5))].
