-module(vllm_peer_conn_tests).
-include_lib("eunit/include/eunit.hrl").

%% A peer that cannot be reached: the first checkout fails, the next ones
%% within 15 s fail at once (no new attempt), so callers fall back without
%% waiting; a peer that is not TLS-pinned is never pooled.
backoff_test_() ->
    {setup,
     fun() -> {ok, _} = application:ensure_all_started(gun),
             {ok, Pid} = vllm_peer_conn:start_link(), unlink(Pid), Pid end,
     fun(Pid) -> exit(Pid, kill) end,
     fun(_) -> [fun() ->
         Parsed = #{transport => tls, host => "127.0.0.1", port => 1,
                    pin => #{der => <<>>, sha256 => <<"x">>}},
         ?assertMatch({error, _}, vllm_peer_conn:checkout(Parsed)),
         {T, R} = timer:tc(fun() -> vllm_peer_conn:checkout(Parsed) end),
         ?assertEqual({error, recently_failed}, R),
         ?assert(T < 100000),
         ?assertEqual({error, not_pooled}, vllm_peer_conn:checkout(#{transport => tcp, host => "h", port => 1})),
         ?assertNot(vllm_peer_conn:pooled(self())),
         ?assertEqual([], vllm_peer_conn:connections()),
         %% The pool survived the failure.
         ?assert(is_process_alive(whereis(vllm_peer_conn)))
     end] end}.
