-module(pearl_auth_tests).
-include_lib("eunit/include/eunit.hrl").

-define(HASH, <<"9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08">>).
-define(SHOP,    {token, #{name => <<"shop">>, sha256 => ?HASH,
                         projects => [<<"/home/alice/shop">>]}}).
-define(ADMIN, {token, #{name => <<"fvllmp-admin">>, sha256 => ?HASH,
                         projects => any, admin => true}}).

parse_defaults_to_enforce_test() ->
    ?assertEqual({ok, enforce, #{}}, pearl_auth:parse([], enforce, #{})).

parse_mode_and_tokens_test() ->
    {token, Spec} = ?SHOP,
    ?assertMatch({ok, warn, #{?HASH := Spec}},
                 pearl_auth:parse([{mode, warn}, {token, Spec}], enforce, #{})).

parse_rejects_bad_entries_test() ->
    ?assertMatch({error, {bad_entry, _}}, pearl_auth:parse([{mode, open}], enforce, #{})),
    ?assertMatch({error, {bad_entry, _}},
                 pearl_auth:parse([{token, #{name => <<"x">>, sha256 => <<"short">>,
                                             projects => any}}], enforce, #{})).

off_allows_everything_test() ->
    ?assertEqual({ok, <<"anonymous">>}, pearl_auth:decide(off, anonymous, admin, none)).

warn_serves_without_token_test() ->
    ?assertEqual({ok, <<"anonymous">>}, pearl_auth:decide(warn, anonymous, chat, none)),
    ?assertEqual({ok, <<"unknown-token">>}, pearl_auth:decide(warn, unknown, admin, none)).

enforce_needs_a_known_token_test() ->
    ?assertMatch({deny, 401, _}, pearl_auth:decide(enforce, anonymous, chat, none)),
    ?assertMatch({deny, 401, _}, pearl_auth:decide(enforce, unknown, chat, none)).

token_limited_to_its_own_cwd_test() ->
    Own = {ok, <<"/home/alice/shop">>},
    [?assertEqual({ok, <<"shop">>}, pearl_auth:decide(M, ?SHOP, chat, Own))
     || M <- [warn, enforce]],
    [?assertMatch({deny, 403, _}, pearl_auth:decide(M, ?SHOP, chat, Cwd))
     || M <- [warn, enforce],
        Cwd <- [{ok, <<"/home/fvllmp/dgx-spark">>},
                {ok, <<"/home/alice/shop/sub">>},
                {ok, <<"/home/alice/shop/../../fvllmp/dgx-spark">>},
                none]].

children_of_admits_direct_children_only_test() ->
    Svc = {token, #{name => <<"eagent">>, sha256 => ?HASH,
                    projects => [{children_of, <<"/home/fvllmp/eagent/instances">>}]}},
    ?assertMatch({ok, enforce, #{?HASH := _}}, pearl_auth:parse([Svc], enforce, #{})),
    [?assertEqual({ok, <<"eagent">>}, pearl_auth:decide(enforce, Svc, chat, {ok, P}))
     || P <- [<<"/home/fvllmp/eagent/instances/pump-7">>,
              <<"/home/fvllmp/eagent/instances/co_owner.v2">>]],
    [?assertMatch({deny, 403, _}, pearl_auth:decide(enforce, Svc, chat, Cwd))
     || Cwd <- [{ok, <<"/home/fvllmp/eagent/instances">>},
                {ok, <<"/home/fvllmp/eagent/instances/">>},
                {ok, <<"/home/fvllmp/eagent/instances/a/b">>},
                {ok, <<"/home/fvllmp/eagent/instances/..">>},
                {ok, <<"/home/fvllmp/eagent/instances/.hidden">>},
                {ok, <<"/home/fvllmp/eagent/instances/a b">>},
                {ok, <<"/home/fvllmp/eagent/instances-x/a">>},
                {ok, <<"/home/fvllmp/dgx-spark">>},
                none]],
    ?assertEqual(none, pearl_auth:own_project(Svc)).

route_only_follows_the_token_test() ->
    Req = #{headers => #{}, peer => {{127, 0, 0, 1}, 1}, method => <<"POST">>, path => <<"/v1/messages">>},
    Cwd = {ok, <<"/home/alice/shop">>},
    persistent_term:put(pearl_auth, #{mode => enforce, tokens => #{}}),
    {token, TuSpec} = ?SHOP,
    try
        {ok, _} = pearl_auth:authorize(Req, ?SHOP, chat, Cwd),
        ?assertNot(pearl_auth:route_only()),
        {ok, _} = pearl_auth:authorize(Req, {token, TuSpec#{memory => false}}, chat, Cwd),
        ?assert(pearl_auth:route_only()),
        {ok, _} = pearl_auth:authorize(Req, ?SHOP, chat, Cwd),
        ?assertNot(pearl_auth:route_only())
    after
        persistent_term:erase(pearl_auth)
    end.

admin_endpoints_test() ->
    ?assertMatch({deny, 403, _}, pearl_auth:decide(enforce, ?SHOP, admin, none)),
    ?assertEqual({ok, <<"shop">>}, pearl_auth:decide(warn, ?SHOP, admin, none)),
    ?assertEqual({ok, <<"fvllmp-admin">>}, pearl_auth:decide(enforce, ?ADMIN, admin, none)),
    ?assertEqual({ok, <<"fvllmp-admin">>},
                 pearl_auth:decide(enforce, ?ADMIN, chat, {ok, <<"/anything">>})).

own_project_only_for_a_single_project_token_test() ->
    ?assertEqual({ok, <<"/p/one">>}, pearl_auth:own_project({token, #{projects => [<<"/p/one">>]}})),
    ?assertEqual(none, pearl_auth:own_project({token, #{projects => [<<"/p/one">>, <<"/p/two">>]}})),
    ?assertEqual(none, pearl_auth:own_project({token, #{projects => any}})),
    ?assertEqual(none, pearl_auth:own_project(anonymous)),
    ?assertEqual(none, pearl_auth:own_project(unknown)).

observer_reads_statistics_only_test() ->
    Obs = {token, #{name => <<"l2-observer">>, projects => [], admin => false, observe => true}},
    Plain = {token, #{name => <<"agent">>, projects => any, admin => false}},
    ?assertMatch({ok, _}, pearl_auth:decide(enforce, Obs, observe, none)),
    ?assertMatch({deny, 403, _}, pearl_auth:decide(enforce, Obs, admin, none)),
    ?assertMatch({deny, 403, _}, pearl_auth:decide(enforce, Obs, chat, {ok, <<"/home/bob/projects/payroll">>})),
    ?assertMatch({deny, 403, _}, pearl_auth:decide(enforce, Plain, observe, none)),
    ?assertMatch({ok, _}, pearl_auth:decide(enforce, {token, #{name => <<"a">>, projects => any, admin => true}}, observe, none)).

%% Embeddings (POST /v1/embeddings): any token that may chat somewhere,
%% not an observer or a token with no project (2026-11-21, eagent).
embed_test() ->
    Tok = fun(Projects, Extra) -> {token, maps:merge(#{name => <<"t">>, projects => Projects, admin => false}, Extra)} end,
    ?assertEqual({ok, <<"t">>}, pearl_auth:decide(enforce, Tok([{children_of, <<"/home/u/i">>}], #{}), embed, none)),
    ?assertEqual({ok, <<"t">>}, pearl_auth:decide(enforce, Tok(any, #{}), embed, none)),
    ?assertMatch({deny, 403, _}, pearl_auth:decide(enforce, Tok([], #{observe => true}), embed, none)),
    ?assertMatch({deny, 401, _}, pearl_auth:decide(enforce, anonymous, embed, none)),
    ?assertMatch({deny, 401, _}, pearl_auth:decide(enforce, unknown, embed, none)).
