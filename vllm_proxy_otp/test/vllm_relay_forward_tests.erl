-module(vllm_relay_forward_tests).
-include_lib("eunit/include/eunit.hrl").

%% The relay body's records (docs/RELAY-DESIGN.md §6): what a relay passes
%% on and the server and sender read back.

records_test_() ->
    [{"records: written and read back, a partial one kept for later", fun() ->
         B = iolist_to_binary([vllm_relay_forward:record($h, <<"{}">>),
                               vllm_relay_forward:record($c, [<<"{\"a\":">>, <<"1}">>])]),
         ?assertEqual({[{$h, <<"{}">>}, {$c, <<"{\"a\":1}">>}], <<>>}, vllm_relay_forward:records(B)),
         Part = binary:part(B, 0, byte_size(B) - 2),
         ?assertMatch({[{$h, <<"{}">>}], <<$c, _/binary>>}, vllm_relay_forward:records(Part))
     end},
     {"sealed frames travel one per record and open again", fun() ->
         {_, Ctx} = crypto_pair(),
         {Wire, _} = vllm_relay_crypto:seal(Ctx, binary:copy(<<"x">>, 150000), true),
         Recs = element(1, vllm_relay_forward:records(vllm_relay_forward:frames_records(Wire))),
         ?assertEqual(3, length(Recs)),
         ?assertEqual(Wire, iolist_to_binary([P || {$f, P} <- Recs]))
     end}].

crypto_pair() ->
    Dir = "/tmp/vllm_relay_fwd_test_" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    Cert = Dir ++ "/c.crt", Key = Dir ++ "/c.key",
    _ = os:cmd("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj /CN=c"
               " -keyout " ++ Key ++ " -out " ++ Cert ++ " 2>/dev/null"),
    {ok, #{der := Der}} = vllm_federation_tls:load_pin(Cert),
    {ok, KPem} = file:read_file(Key),
    [E] = public_key:pem_decode(KPem),
    os:cmd("rm -rf " ++ Dir),
    vllm_relay_crypto:request(#{id => <<"00">>, from => <<"a">>, to => <<"c">>, deadline => 1, card => <<"x">>},
                              Der, public_key:pem_entry_decode(E)).
