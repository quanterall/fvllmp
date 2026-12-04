-module(vllm_messages_tests).
-include_lib("eunit/include/eunit.hrl").

%% What a message may be (vllm_messages:validate/1), and who may call the local API.

-define(M(Extra), maps:merge(#{<<"from">> => <<"owner">>, <<"to_node">> => <<"dgx-b">>, <<"to">> => <<"owner">>,
                              <<"subject">> => <<"hi">>, <<"body">> => <<"text">>}, Extra)).

validate_test_() ->
    V = fun vllm_messages:validate/1,
    [?_assertEqual(ok, V(?M(#{}))),
     ?_assertEqual(ok, V(?M(#{<<"from">> => <<"app:labapp">>, <<"to">> => <<"app:labapp">>}))),
     ?_assertEqual(ok, V(?M(#{<<"task">> => #{<<"origin_node">> => <<"dgx-a">>, <<"origin_id">> => <<"t1">>}}))),
     ?_assertEqual({error, bad_from}, V(?M(#{<<"from">> => <<"root">>}))),
     ?_assertEqual({error, bad_to}, V(?M(#{<<"to">> => <<"everyone">>}))),
     ?_assertEqual({error, subject_too_long}, V(?M(#{<<"subject">> => binary:copy(<<"x">>, 201)}))),
     ?_assertEqual({error, body_too_long}, V(?M(#{<<"body">> => binary:copy(<<"x">>, 65537)}))),
     ?_assertEqual(ok, V(?M(#{<<"body">> => binary:copy(<<"x">>, 65536)}))),
     ?_assertEqual({error, empty}, V(?M(#{<<"subject">> => <<>>, <<"body">> => <<>>}))),
     ?_assertEqual({error, bad_task}, V(?M(#{<<"task">> => <<"t1">>}))),
     ?_assertEqual({error, missing_fields}, V(#{<<"from">> => <<"owner">>}))].

identity_test_() ->
    Dir = "/tmp/vllm_messages_" ++ integer_to_list(erlang:unique_integer([positive])),
    {setup,
     fun() ->
             ok = filelib:ensure_dir(Dir ++ "/x"),
             H = fun(K) -> binary:encode_hex(crypto:hash(sha256, K), lowercase) end,
             ok = file:write_file(Dir ++ "/owner-api.key", H(<<"owner-secret">>)),
             ok = file:write_file(Dir ++ "/fed-tasks.key", H(<<"runner-secret">>)),
             application:set_env(vllm_proxy, owner_api_key_file, Dir ++ "/owner-api.key"),
             application:set_env(vllm_proxy, fed_tasks_key_file, Dir ++ "/fed-tasks.key")
     end,
     fun(_) -> [application:unset_env(vllm_proxy, K) || K <- [owner_api_key_file, fed_tasks_key_file]],
               os:cmd("rm -rf " ++ Dir) end,
     [?_assertEqual(owner, vllm_messages:local_identity(#{<<"x-fvllmp-owner-key">> => <<"owner-secret">>})),
      ?_assertEqual(runner, vllm_messages:local_identity(#{<<"x-fed-tasks-key">> => <<"runner-secret">>})),
      ?_assertEqual(none, vllm_messages:local_identity(#{<<"x-fvllmp-owner-key">> => <<"runner-secret">>})),
      ?_assertEqual(none, vllm_messages:local_identity(#{<<"x-fed-tasks-key">> => <<"owner-secret">>})),
      ?_assertEqual(none, vllm_messages:local_identity(#{}))]}.
