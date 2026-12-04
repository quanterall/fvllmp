-module(vllm_fed_forward_tests).
-export([init/2]).
-include_lib("eunit/include/eunit.hrl").

%% vllm_fed_forward: only this node's task runner (its task key) may send
%% task traffic to peers, and only on the task paths.

key_test_() ->
    {setup,
     fun() ->
         File = string:trim(os:cmd("mktemp")),
         Key = <<"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef">>,
         ok = file:write_file(File, [binary:encode_hex(crypto:hash(sha256, Key), lowercase), "\n"]),
         application:load(vllm_proxy),
         application:set_env(vllm_proxy, fed_tasks_key_file, File),
         {File, Key}
     end,
     fun({File, _}) -> file:delete(File), application:unset_env(vllm_proxy, fed_tasks_key_file) end,
     fun({File, Key}) -> [
         ?_assert(vllm_fed_forward:key_ok(Key)),
         ?_assertNot(vllm_fed_forward:key_ok(<<"wrong">>)),
         ?_assertNot(vllm_fed_forward:key_ok(undefined)),
         {"no key file: nobody", fun() ->
              application:set_env(vllm_proxy, fed_tasks_key_file, File ++ ".none"),
              ?assertNot(vllm_fed_forward:key_ok(Key)),
              application:set_env(vllm_proxy, fed_tasks_key_file, File)
          end}
     ] end}.

paths_test_() ->
    Hex = binary:copy(<<"a">>, 64),
    [?_assert(vllm_fed_forward:allowed_path(<<"/ga4gh/tes/v1/tasks">>)),
     ?_assert(vllm_fed_forward:allowed_path(<<"/ga4gh/tes/v1/service-info">>)),
     ?_assert(vllm_fed_forward:allowed_path(<<"/fed/data/sha256/", Hex/binary>>)),
     ?_assert(vllm_fed_forward:allowed_path(<<"/fed/usage">>)),
     ?_assertNot(vllm_fed_forward:allowed_path(<<"/fed/data/sha256/short">>)),
     ?_assertNot(vllm_fed_forward:allowed_path(<<"/v1/chat/completions">>)),
     ?_assertNot(vllm_fed_forward:allowed_path(<<"/scheduler">>)),
     ?_assertNot(vllm_fed_forward:allowed_path(<<"/federation/burst">>))].

%% open_stream/6 against a real gun HTTP/2 connection to a local cowboy echo:
%% a GET without a body, and a PUT whose body follows with gun:data.
init(Req0, St) ->
    {ok, Body, Req} = cowboy_req:read_body(Req0),
    {ok, cowboy_req:reply(200, #{}, [cowboy_req:method(Req), " ", cowboy_req:path(Req), " ", Body], Req), St}.

stream_test_() ->
    {setup,
     fun() ->
         {ok, _} = application:ensure_all_started([cowboy, gun]),
         Disp = cowboy_router:compile([{'_', [{'_', ?MODULE, []}]}]),
         {ok, _} = cowboy:start_clear(fwd_echo, [{port, 0}], #{env => #{dispatch => Disp}}),
         {ok, Conn} = gun:open("127.0.0.1", ranch:get_port(fwd_echo), #{protocols => [http2]}),
         {ok, http2} = gun:await_up(Conn, 5000),
         Conn
     end,
     fun(Conn) -> gun:close(Conn), cowboy:stop_listener(fwd_echo) end,
     fun(Conn) -> [
         {"GET without a body", fun() ->
              S = vllm_fed_forward:open_stream(Conn, <<"GET">>, <<"/ga4gh/tes/v1/service-info">>, [], false, undefined),
              ?assertMatch({response, nofin, 200, _}, gun:await(Conn, S, 5000)),
              ?assertEqual({ok, <<"GET /ga4gh/tes/v1/service-info ">>}, gun:await_body(Conn, S, 5000))
          end},
         {"PUT with a streamed body", fun() ->
              S = vllm_fed_forward:open_stream(Conn, <<"PUT">>, <<"/fed/data/sha256/x">>, [], true, 6),
              ok = gun:data(Conn, S, nofin, <<"abc">>),
              ok = gun:data(Conn, S, fin, <<"def">>),
              ?assertMatch({response, nofin, 200, _}, gun:await(Conn, S, 5000)),
              ?assertEqual({ok, <<"PUT /fed/data/sha256/x abcdef">>}, gun:await_body(Conn, S, 5000))
          end},
         {"the connection survives both", ?_assert(is_process_alive(Conn))}
     ] end}.
