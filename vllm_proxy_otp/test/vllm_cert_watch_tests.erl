-module(vllm_cert_watch_tests).
-include_lib("eunit/include/eunit.hrl").

%% Days left on a certificate, as openssl makes them (federation.sh tls init).

days_test_() ->
    Dir = "/tmp/vllm_cert_watch_" ++ integer_to_list(erlang:unique_integer([positive])),
    Make = fun(Days) ->
                   F = Dir ++ "/c" ++ integer_to_list(Days) ++ ".crt",
                   _ = os:cmd("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days " ++
                              integer_to_list(Days) ++ " -subj /CN=t -keyout " ++ Dir ++ "/k -out " ++ F ++ " 2>/dev/null"),
                   {ok, #{der := D}} = vllm_federation_tls:load_pin(F),
                   D
           end,
    {setup, fun() -> ok = filelib:ensure_dir(Dir ++ "/x") end, fun(_) -> os:cmd("rm -rf " ++ Dir) end,
     [{"a 10-day certificate: 9 or 10 days left", fun() ->
           ?assert(lists:member(vllm_cert_watch:days_left(Make(10), erlang:system_time(second)), [9, 10])) end},
      {"a 10-year one: about 3650", fun() ->
           D = vllm_cert_watch:days_left(Make(3650), erlang:system_time(second)),
           ?assert(D >= 3649 andalso D =< 3650) end},
      {"expired by then: negative", fun() ->
           ?assert(vllm_cert_watch:days_left(Make(10), erlang:system_time(second) + 20 * 86400) < 0) end}]}.
