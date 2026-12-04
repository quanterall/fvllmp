-module(vllm_config_tests).
-include_lib("eunit/include/eunit.hrl").

-define(VISION, <<"Qwen2.5-VL-7B-Instruct">>).
-define(CODER,  <<"Qwen3-Coder-Next">>).

env() ->
    [{model_registry, #{?CODER  => #{endpoint => <<"http://vllm-server:8001">>},
                        ?VISION => #{endpoint => <<"http://vllm-server-vision:8005">>}}},
     {federation_share, #{?CODER => 1}},
     {federation_enabled, false}].

placement_replaces_only_that_model_test() ->
    [{model_registry, R}] =
        vllm_config:merge_local([{model_registry, #{?VISION => #{peer => <<"dgx-b">>}}}], env()),
    ?assertEqual(#{peer => <<"dgx-b">>}, maps:get(?VISION, R)),
    ?assertEqual(#{endpoint => <<"http://vllm-server:8001">>}, maps:get(?CODER, R)).

share_is_merged_per_model_test() ->
    ?assertEqual([{federation_share, #{?CODER => 1, ?VISION => 1}}],
                 vllm_config:merge_local([{federation_share, #{?VISION => 1}}], env())).

other_keys_replace_test() ->
    ?assertEqual([{federation_enabled, true}, {new_key, 3}],
                 vllm_config:merge_local([{federation_enabled, true}, {new_key, 3}], env())).

junk_is_ignored_test() ->
    ?assertEqual([], vllm_config:merge_local([{"string", 1}, {a, b, c}, 42], env())).

one_line_per_model_accumulates_test() ->
    [{model_registry, R}, {federation_share, S}] =
        vllm_config:merge_local([{model_registry, #{?VISION => #{peer => <<"dgx-b">>}}},
                                 {federation_share, #{?VISION => 1}},
                                 {model_registry, #{<<"other">> => #{peer => <<"dgx-c">>}}},
                                 {federation_share, #{?CODER => 2}}], env()),
    ?assertEqual(3, maps:size(R)),
    ?assertEqual(#{peer => <<"dgx-b">>}, maps:get(?VISION, R)),
    ?assertEqual(#{?CODER => 2, ?VISION => 1}, S).

%% The site's file, then the machine's own: each over what is before it.
site_then_local_test() ->
    Dir = filename:join(["/tmp", "vllm_config_test_" ++ integer_to_list(erlang:unique_integer([positive]))]),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    Site = filename:join(Dir, "site.config"), Local = filename:join(Dir, "local.config"),
    ok = file:write_file(Site, "{resource_profiles, #{<<\"default\">> => #{priority => 5}, <<\"p\">> => #{priority => 3}}}.\n"
                               "{charter_hash_only_projects, [\"p\"]}.\n"),
    ok = file:write_file(Local, "{charter_hash_only_projects, [\"q\"]}.\n"),
    Keys = [site_config_file, local_config_file, resource_profiles, charter_hash_only_projects],
    Saved = [{K, application:get_env(vllm_proxy, K)} || K <- Keys],
    try
        application:set_env(vllm_proxy, site_config_file, Site),
        application:set_env(vllm_proxy, local_config_file, Local),
        application:set_env(vllm_proxy, charter_hash_only_projects, []),
        vllm_config:apply_local(),
        ?assertEqual({ok, #{<<"default">> => #{priority => 5}, <<"p">> => #{priority => 3}}},
                     application:get_env(vllm_proxy, resource_profiles)),
        ?assertEqual({ok, ["q"]}, application:get_env(vllm_proxy, charter_hash_only_projects)),
        %% an empty site file and no local file change nothing
        ok = file:write_file(Site, "%% nothing here\n"),
        ok = file:delete(Local),
        application:set_env(vllm_proxy, charter_hash_only_projects, []),
        vllm_config:apply_local(),
        ?assertEqual({ok, []}, application:get_env(vllm_proxy, charter_hash_only_projects))
    after
        [case V of undefined -> application:unset_env(vllm_proxy, K); {ok, X} -> application:set_env(vllm_proxy, K, X) end
         || {K, V} <- Saved],
        file:del_dir_r(Dir)
    end.
