-module(pearl_project_key_tests).
-include_lib("eunit/include/eunit.hrl").

-define(ROOT, <<"/home/bob/projects/payroll">>).

request(WorkingDirectory) ->
    #{<<"messages">> => [
        #{<<"role">> => <<"system">>,
          <<"content">> => <<"You are the backend agent.\nworking directory: ",
                             WorkingDirectory/binary, "\n">>},
        #{<<"role">> => <<"user">>, <<"content">> => <<"Fix the token validator">>}]}.

with_roots(Roots, Fun) ->
    application:set_env(pearl_erl, project_roots, Roots),
    try Fun() after application:unset_env(pearl_erl, project_roots) end.

%% ── project_roots ───────────────────────────────────────────────────────────

worktree_is_its_project_test() ->
    with_roots([binary_to_list(?ROOT)], fun() ->
        ?assertEqual({ok, ?ROOT}, pearl_project_key:cwd(request(<<?ROOT/binary, "/.worktrees/backend">>))),
        ?assertEqual(pearl_project_key:derive(request(?ROOT)),
                     pearl_project_key:derive(request(<<?ROOT/binary, "/.worktrees/backend">>)))
    end).

subdirectory_is_its_project_test() ->
    with_roots([?ROOT], fun() ->
        ?assertEqual({ok, ?ROOT}, pearl_project_key:cwd(request(<<?ROOT/binary, "/apps/ep_api">>)))
    end).

sibling_with_same_prefix_is_not_test() ->
    with_roots([?ROOT], fun() ->
        Old = <<?ROOT/binary, "-old">>,
        ?assertEqual({ok, Old}, pearl_project_key:cwd(request(Old)))
    end).

unrelated_path_unchanged_test() ->
    with_roots([?ROOT], fun() ->
        ?assertEqual({ok, <<"/home/alice/shop">>},
                     pearl_project_key:cwd(request(<<"/home/alice/shop">>)))
    end).

no_roots_configured_test() ->
    Path = <<?ROOT/binary, "/.worktrees/backend">>,
    ?assertEqual({ok, Path}, pearl_project_key:cwd(request(Path))).

%% The key is still the hash of "cwd:<root>", as before this setting, so a
%% project's existing memory keeps its key.
key_of_root_unchanged_test() ->
    Expected = <<"proj_", (binary:encode_hex(binary:part(crypto:hash(sha256, <<"cwd:", ?ROOT/binary>>), 0, 8)))/binary>>,
    with_roots([?ROOT], fun() ->
        ?assertEqual(Expected, pearl_project_key:derive(request(<<?ROOT/binary, "/.worktrees/frontend">>)))
    end).

%% ── with_cwd: a request given its token's one project ──────────────────────

-define(EP, <<"/home/bob/projects/payroll">>).

with_cwd_adds_a_system_message_test() ->
    R = pearl_project_key:with_cwd(#{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => <<"Summarize this">>}]}, ?EP),
    ?assertMatch([#{<<"role">> := <<"system">>}, #{<<"role">> := <<"user">>}], maps:get(<<"messages">>, R)),
    ?assertEqual({ok, ?EP}, pearl_project_key:cwd(R)).

with_cwd_extends_the_last_system_message_test() ->
    Msgs = [#{<<"role">> => <<"system">>, <<"content">> => <<"You compress conversations.">>},
            #{<<"role">> => <<"user">>, <<"content">> => <<"hi">>}],
    R = pearl_project_key:with_cwd(#{<<"messages">> => Msgs}, ?EP),
    [S, _] = maps:get(<<"messages">>, R),
    ?assertEqual(<<"Working directory: /home/bob/projects/payroll\nYou compress conversations.">>,
                 maps:get(<<"content">>, S)),
    ?assertEqual({ok, ?EP}, pearl_project_key:cwd(R)).

with_cwd_anthropic_system_string_and_blocks_test() ->
    R1 = pearl_project_key:with_cwd(#{<<"system">> => <<"Title this.">>, <<"messages">> => []}, ?EP),
    ?assertEqual({ok, ?EP}, pearl_project_key:cwd(R1)),
    R2 = pearl_project_key:with_cwd(#{<<"system">> => [#{<<"type">> => <<"text">>, <<"text">> => <<"Approve?">>}],
                                      <<"messages">> => []}, ?EP),
    ?assertMatch([#{<<"text">> := <<"Working directory: ", _/binary>>}, _], maps:get(<<"system">>, R2)),
    ?assertEqual({ok, ?EP}, pearl_project_key:cwd(R2)).

with_cwd_keys_like_the_project_itself_test() ->
    Named = #{<<"messages">> => [#{<<"role">> => <<"system">>, <<"content">> => <<"Working directory: ", ?EP/binary>>},
                                 #{<<"role">> => <<"user">>, <<"content">> => <<"x">>}]},
    Given = pearl_project_key:with_cwd(#{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => <<"x">>}]}, ?EP),
    ?assertEqual(pearl_project_key:derive(Named), pearl_project_key:derive(Given)).

%% ── assign: what a single-project token does to a request ──────────────────

assign_overrides_a_guessed_project_test() ->
    %% Hermes' context compression: no cwd line, the conversation in the
    %% user turn, ~/.hermes the first /home path in it.
    R = #{<<"messages">> => [#{<<"role">> => <<"system">>, <<"content">> => <<"Summarize the conversation.">>},
                             #{<<"role">> => <<"user">>, <<"content">> => <<"read /home/bob/.hermes/profiles/x then docs/PLAN.md">>}]},
    ?assertEqual({ok, <<"/home/bob/.hermes">>}, pearl_project_key:cwd(R)),
    ?assertEqual({ok, ?EP}, pearl_project_key:cwd(pearl_project_key:assign(R, {ok, ?EP}))).

assign_keeps_an_explicit_working_directory_test() ->
    R = #{<<"messages">> => [#{<<"role">> => <<"system">>, <<"content">> => <<"Working directory: /home/bob/inventory">>},
                             #{<<"role">> => <<"user">>, <<"content">> => <<"x">>}]},
    ?assertEqual(R, pearl_project_key:assign(R, {ok, ?EP})).

assign_without_a_single_project_token_changes_nothing_test() ->
    R = #{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => <<"x">>}]},
    ?assertEqual(R, pearl_project_key:assign(R, none)).
