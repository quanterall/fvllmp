-module(vllm_federation_members_tests).
-include_lib("eunit/include/eunit.hrl").

hex(Token) -> binary:encode_hex(crypto:hash(sha256, Token), lowercase).

parse_test() ->
    Terms = [{member, #{name => <<"dgx-b">>, token_sha256 => hex(<<"tb">>)}},
             {member, #{name => <<"bad">>, token_sha256 => <<"short">>}},
             {member, #{name => <<>>, token_sha256 => hex(<<"x">>)}},
             {something, other}],
    ?assertEqual([<<"dgx-b">>], [N || {N, _} <- vllm_federation_members:parse(Terms)]).

members_test_() ->
    {setup,
     fun() ->
         File = "/tmp/vllm_members_test_" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".config",
         ok = file:write_file(File, io_lib:format("~p.~n~p.~n",
                [{member, #{name => <<"dgx-b">>, token_sha256 => hex(<<"token-for-b">>)}},
                 {member, #{name => <<"dgx-c">>, token_sha256 => hex(<<"token-for-c">>)}}])),
         application:set_env(vllm_proxy, federation_members_file, File),
         application:set_env(vllm_proxy, federation_enabled, true),
         os:putenv("FEDERATION_TOKEN", "the-shared-token"),
         File
     end,
     fun(File) ->
         file:delete(File),
         application:unset_env(vllm_proxy, federation_members_file),
         application:unset_env(vllm_proxy, federation_enabled),
         application:unset_env(vllm_proxy, federation_accept_shared_token),
         os:unsetenv("FEDERATION_TOKEN"),
         persistent_term:erase({vllm_federation_members, members})
     end,
     fun(File) -> [
         ?_assertEqual({ok, 2}, vllm_federation_members:reload()),
         %% A member's token names it; a wrong one is refused.
         ?_assertEqual({ok, <<"dgx-b">>}, vllm_federation:authenticate_peer(<<"token-for-b">>)),
         ?_assertEqual({ok, <<"dgx-c">>}, vllm_federation:authenticate_peer(<<"token-for-c">>)),
         ?_assertEqual({error, invalid_token}, vllm_federation:authenticate_peer(<<"guess">>)),
         ?_assertEqual({error, invalid_token}, vllm_federation:authenticate_peer(<<>>)),
         %% The shared token: accepted during the switch-over, then not.
         ?_assertEqual({ok, shared}, vllm_federation:authenticate_peer(<<"the-shared-token">>)),
         ?_test(begin
             application:set_env(vllm_proxy, federation_accept_shared_token, false),
             ?assertEqual({error, invalid_token}, vllm_federation:authenticate_peer(<<"the-shared-token">>)),
             ?assertEqual({ok, <<"dgx-b">>}, vllm_federation:authenticate_peer(<<"token-for-b">>)),
             application:unset_env(vllm_proxy, federation_accept_shared_token)
         end),
         %% A member removed and reloaded is refused at once.
         ?_test(begin
             ok = file:write_file(File, io_lib:format("~p.~n",
                    [{member, #{name => <<"dgx-b">>, token_sha256 => hex(<<"token-for-b">>)}}])),
             ?assertEqual({ok, 1}, vllm_federation_members:reload()),
             ?assertEqual({error, invalid_token}, vllm_federation:authenticate_peer(<<"token-for-c">>)),
             ?assertEqual([<<"dgx-b">>], vllm_federation_members:names())
         end)
     ] end}.
