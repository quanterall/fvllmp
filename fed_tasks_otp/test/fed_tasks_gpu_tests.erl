-module(fed_tasks_gpu_tests).
-include_lib("eunit/include/eunit.hrl").

%% GPU for tasks (decision D4): off unless the owner's rules and the node allow it.

args_test_() ->
    Ex = #{<<"image">> => <<"img@sha256:00">>, <<"command">> => [<<"true">>]},
    L = #{<<"network">> => false, <<"cpu">> => 1, <<"ram_gb">> => 1},
    Has = fun(Lim) -> lists:member("--gpus", fed_tasks_run:docker_args(<<"task-0123456789abcdef">>, Ex, #{limits => Lim, work => "/w"})) end,
    [{"no GPU unless asked and allowed", ?_assertNot(Has(L))},
     {"a GPU task: --gpus all", ?_assert(Has(L#{<<"gpu">> => true}))},
     {"the rest unchanged", ?_assertEqual(fed_tasks_run:docker_args(<<"task-0123456789abcdef">>, Ex, #{limits => L, work => "/w"}) -- [],
                                          fed_tasks_run:docker_args(<<"task-0123456789abcdef">>, Ex, #{limits => L#{<<"gpu">> => false}, work => "/w"}))}].

policy_test_() ->
    F = "/tmp/fed_tasks_gpu_policy_" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".json",
    Img = <<"img@sha256:", (binary:copy(<<"a">>, 64))/binary>>,
    Rules = #{<<"images">> => [Img], <<"max_cpus">> => 2, <<"max_ram_gb">> => 2, <<"max_disk_gb">> => 2},
    Task = #{<<"name">> => <<"t">>, <<"description">> => <<"d">>,
             <<"executors">> => [#{<<"image">> => Img, <<"command">> => [<<"true">>]}],
             <<"resources">> => #{<<"gpu">> => true}},
    Write = fun(P) -> ok = file:write_file(F, jiffy:encode(P)), application:set_env(fed_tasks, policy_file, F) end,
    Check = fun() -> fed_tasks_policy:check({peer, <<"dgx-b">>, <<"app">>}, Task) end,
    {setup, fun() -> ok end, fun(_) -> file:delete(F), application:unset_env(fed_tasks, policy_file) end,
     [{"asked, but the rules do not allow it: refused", fun() ->
           Write(#{<<"gpu_max_tasks">> => 1, <<"peers">> => #{<<"dgx-b">> => Rules#{<<"accept">> => true}}}),
           ?assertMatch({refused, _}, Check()) end},
      {"allowed for it, but the node allows no GPU task: refused", fun() ->
           Write(#{<<"peers">> => #{<<"dgx-b">> => Rules#{<<"accept">> => true, <<"gpu">> => true}}}),
           ?assertMatch({refused, _}, Check()) end},
      {"both allow it: the limits say gpu", fun() ->
           Write(#{<<"gpu_max_tasks">> => 1, <<"peers">> => #{<<"dgx-b">> => Rules#{<<"accept">> => true, <<"gpu">> => true}}}),
           ?assertMatch({ok, #{<<"gpu">> := true}}, Check()) end},
      {"not asked: no gpu", fun() ->
           ?assertMatch({ok, #{<<"gpu">> := false}}, fed_tasks_policy:check({peer, <<"dgx-b">>, <<"app">>},
                                                                            maps:remove(<<"resources">>, Task))) end}]}.
