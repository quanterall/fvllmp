-module(vllm_federation_alerts_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

-define(T, #{peer_down => 300, model_down => 300}).

%% ── Crypto: encrypted for the receiver, signed by the sender ───────────────

crypto_test_() ->
    {setup, fun make_nodes/0, fun cleanup/1, fun(N) -> [
        {"the receiver opens what the sender sealed", fun() ->
             E = seal(N, a, b, <<"hello">>),
             ?assertEqual({ok, <<"hello">>}, vllm_alert_crypto:open(E, <<"dgx-b">>, der(N, a), key(N, b)))
         end},
        {"another DGX cannot read it, even with the envelope", fun() ->
             E = (seal(N, a, b, <<"hello">>))#{<<"to">> => <<"dgx-c">>},
             %% c verifies the signature over to=dgx-b: changed to-field fails first.
             ?assertEqual({error, bad_signature}, vllm_alert_crypto:open(E, <<"dgx-c">>, der(N, a), key(N, c))),
             ?assertEqual({error, not_for_us},
                          vllm_alert_crypto:open(seal(N, a, b, <<"x">>), <<"dgx-c">>, der(N, a), key(N, c)))
         end},
        {"the wrong key cannot decrypt (signature fine, ciphertext for b)", fun() ->
             E = seal(N, a, b, <<"hello">>),
             ?assertEqual({error, cannot_decrypt}, vllm_alert_crypto:open(E, <<"dgx-b">>, der(N, a), key(N, c)))
         end},
        {"a changed ciphertext is refused before decryption", fun() ->
             E = seal(N, a, b, <<"hello">>),
             CT = base64:decode(maps:get(<<"ct">>, E)),
             <<B0, Rest/binary>> = CT,
             E2 = E#{<<"ct">> => base64:encode(<<(B0 bxor 1), Rest/binary>>)},
             ?assertEqual({error, bad_signature}, vllm_alert_crypto:open(E2, <<"dgx-b">>, der(N, a), key(N, b)))
         end},
        {"signed by someone else than the member it came from", fun() ->
             E = seal(N, c, b, <<"hello">>),
             ?assertEqual({error, bad_signature}, vllm_alert_crypto:open(E, <<"dgx-b">>, der(N, a), key(N, b)))
         end},
        {"malformed", ?_assertEqual({error, malformed}, vllm_alert_crypto:open(#{}, <<"dgx-b">>, der(N, a), key(N, b)))}
    ] end}.

%% ── Watching the peers ─────────────────────────────────────────────────────

watch_test() ->
    os:putenv("FEDERATION_NAME", "dgx-a"),
    Down = [#{name => <<"dgx-b">>, status => unreachable, models => #{}}],
    Up = [#{name => <<"dgx-b">>, status => available, models => #{}}],
    %% Silent: nothing before 5 min, then raised once, then resolved once.
    {W1, []} = vllm_federation_alerts:watch(Down, #{}, 1000, ?T),
    {W2, []} = vllm_federation_alerts:watch(Down, W1, 1200, ?T),
    {W3, [{<<"dgx-b">>, A}]} = vllm_federation_alerts:watch(Down, W2, 1300, ?T),
    ?assertMatch(#{<<"type">> := <<"peer_down">>, <<"state">> := <<"open">>, <<"since">> := 1000,
                   <<"about">> := <<"dgx-b">>, <<"observer">> := <<"dgx-a">>, <<"severity">> := <<"critical">>}, A),
    {W4, []} = vllm_federation_alerts:watch(Down, W3, 1400, ?T),
    {W5, [{<<"dgx-b">>, R}]} = vllm_federation_alerts:watch(Up, W4, 1500, ?T),
    ?assertMatch(#{<<"state">> := <<"resolved">>, <<"key">> := <<"dgx-b|peer_down">>}, R),
    ?assertEqual(#{}, W5),
    %% A short silence (back before 5 min) raises nothing.
    {W6, []} = vllm_federation_alerts:watch(Down, #{}, 1000, ?T),
    ?assertEqual({#{}, []}, vllm_federation_alerts:watch(Up, W6, 1100, ?T)),
    os:unsetenv("FEDERATION_NAME").

watch_model_and_charter_test() ->
    P = [#{name => <<"dgx-b">>, status => available, models => #{<<"vision">> => false, <<"coder">> => true},
           charter => #{<<"ok">> => false}}],
    %% The charter mismatch is raised at once; the model after 5 min.
    {W1, [{_, C}]} = vllm_federation_alerts:watch(P, #{}, 0, ?T),
    ?assertEqual(<<"charter_mismatch">>, maps:get(<<"type">>, C)),
    {_, [{_, M}]} = vllm_federation_alerts:watch(P, W1, 300, ?T),
    ?assertEqual(<<"peer_model_down:vision">>, maps:get(<<"type">>, M)),
    %% While a peer is silent, its models are not reported on their own.
    Silent = [#{name => <<"dgx-b">>, status => unreachable, models => #{<<"vision">> => false}}],
    {W2, []} = vllm_federation_alerts:watch(Silent, #{}, 0, ?T),
    ?assertEqual([{<<"dgx-b">>, <<"peer_down">>}], maps:keys(W2)).

%% A silent peer has no verified charter: peer_down only, no charter_mismatch.
watch_silent_peer_no_charter_alert_test() ->
    P = [#{name => <<"dgx-b">>, status => unreachable, models => #{}, charter => #{<<"ok">> => false}}],
    {W, []} = vllm_federation_alerts:watch(P, #{}, 0, ?T),
    ?assertEqual([{<<"dgx-b">>, <<"peer_down">>}], maps:keys(W)).

%% Aliases of one model: one alert for the model, naming them.
watch_aliases_test() ->
    P = [#{name => <<"dgx-a">>, status => available,
           models => #{<<"Qwen3-Coder-Next">> => false, <<"qwen3-32b">> => false, <<"gpt-4o-mini">> => false,
                       <<"nomic-embed-text">> => true},
           model_aliases => #{<<"qwen3-32b">> => <<"Qwen3-Coder-Next">>, <<"gpt-4o-mini">> => <<"Qwen3-Coder-Next">>}}],
    {W1, []} = vllm_federation_alerts:watch(P, #{}, 0, ?T),
    {_, [{_, A}]} = vllm_federation_alerts:watch(P, W1, 300, ?T),
    ?assertEqual(<<"peer_model_down:Qwen3-Coder-Next">>, maps:get(<<"type">>, A)),
    ?assertEqual(<<"Qwen3-Coder-Next (also served as gpt-4o-mini, qwen3-32b) on dgx-a does not answer">>,
                 maps:get(<<"text">>, A)),
    %% An alias whose model is not down is reported on its own.
    P2 = [#{name => <<"dgx-a">>, status => available, models => #{<<"qwen3-32b">> => false},
            model_aliases => #{<<"qwen3-32b">> => <<"Qwen3-Coder-Next">>}}],
    {W2, []} = vllm_federation_alerts:watch(P2, #{}, 0, ?T),
    {_, [{_, B}]} = vllm_federation_alerts:watch(P2, W2, 300, ?T),
    ?assertEqual(<<"peer_model_down:qwen3-32b">>, maps:get(<<"type">>, B)).

%% Two DGXs that saw the same event: one incident, open while either says so.
group_test() ->
    A = vllm_federation_alerts:alert(<<"dgx-a">>, <<"dgx-c">>, <<"peer_down">>, <<"critical">>, <<"t">>, 100),
    B = vllm_federation_alerts:alert(<<"dgx-b">>, <<"dgx-c">>, <<"peer_down">>, <<"critical">>, <<"t">>, 90),
    [I] = vllm_federation_alerts:group([A, B]),
    ?assertMatch(#{<<"state">> := <<"open">>, <<"since">> := 90, <<"observers">> := [<<"dgx-a">>, <<"dgx-b">>]}, I),
    Ra = A#{<<"state">> => <<"resolved">>, <<"created">> => maps:get(<<"created">>, A) + 10, <<"id">> => <<"ra">>},
    [I2] = vllm_federation_alerts:group([A, B, Ra]),
    ?assertEqual(<<"open">>, maps:get(<<"state">>, I2)),
    Rb = B#{<<"state">> => <<"resolved">>, <<"created">> => maps:get(<<"created">>, B) + 10, <<"id">> => <<"rb">>},
    [I3] = vllm_federation_alerts:group([A, B, Ra, Rb]),
    ?assertEqual(<<"resolved">>, maps:get(<<"state">>, I3)).

next_try_test() ->
    ?assertEqual(130, vllm_federation_alerts:next_try(0, 100)),
    ?assertEqual(160, vllm_federation_alerts:next_try(1, 100)),
    ?assertEqual(1900, vllm_federation_alerts:next_try(10, 100)).

%% ── The service: local events, an envelope from a member, the inbox ────────

service_test_() ->
    {setup,
     fun() ->
         N = make_nodes(),
         Dir = maps:get(dir, N),
         Peers = filename:join([Dir, "tls", "peers"]),
         ok = filelib:ensure_dir(filename:join(Peers, "x")),
         {ok, _} = file:copy(maps:get(cert, maps:get(b, maps:get(nodes, N))), filename:join(Peers, "dgx-b.crt")),
         os:putenv("FEDERATION_NAME", "dgx-a"),
         [application:set_env(vllm_proxy, K, V) || {K, V} <-
             [{federation_peers_file, filename:join(Dir, "peers.config")},
              {federation_tls_cert, maps:get(cert, maps:get(a, maps:get(nodes, N)))},
              {federation_tls_key, maps:get(key, maps:get(a, maps:get(nodes, N)))},
              {alerts_state_file, filename:join(Dir, "alerts.term")},
              {federation_enabled, false}]],
         {ok, Pid} = vllm_federation_alerts:start_link(),
         unlink(Pid),   % the test kills it to simulate a restart
         N#{pid => Pid}
     end,
     fun(#{pid := Pid} = N) ->
         exit(Pid, kill),
         catch exit(whereis(vllm_federation_alerts), kill),
         os:unsetenv("FEDERATION_NAME"),
         [application:unset_env(vllm_proxy, K) || K <- [federation_peers_file, federation_tls_cert,
                                                       federation_tls_key, alerts_state_file, federation_enabled]],
         cleanup(N)
     end,
     fun(N) -> [fun() ->
         %% A local event: in the inbox, open, unacknowledged.
         ok = vllm_federation_alerts:raise_local(#{<<"type">> => <<"reboot">>, <<"severity">> => <<"warning">>,
                                                   <<"text">> => <<"dgx-a rebooted">>, <<"key">> => <<"reboot">>}),
         #{<<"incidents">> := [I1], <<"open_unacked">> := 1} = vllm_federation_alerts:incidents(),
         ?assertMatch(#{<<"key">> := <<"dgx-a|reboot">>, <<"about">> := <<"dgx-a">>}, I1),
         ?assertEqual({error, bad_event}, vllm_federation_alerts:raise_local(#{<<"text">> => <<"no type">>})),
         %% From member dgx-b: sealed for dgx-a with b's key.
         Alert = vllm_federation_alerts:alert(<<"dgx-b">>, <<"dgx-c">>, <<"peer_down">>, <<"critical">>,
                                              <<"dgx-c does not answer">>, 500),
         Env = seal(N, b, a, jiffy:encode(Alert)),
         ?assertEqual(ok, vllm_federation_alerts:receive_envelope(<<"dgx-b">>, Env)),
         ?assertEqual(ok, vllm_federation_alerts:receive_envelope(<<"dgx-b">>, Env)),   % twice: stored once
         #{<<"incidents">> := Is, <<"open_unacked">> := 2} = vllm_federation_alerts:incidents(),
         ?assertEqual(2, length(Is)),
         %% The same envelope claimed by a member whose certificate did not sign it.
         ?assertEqual({error, no_certificate_for_member}, vllm_federation_alerts:receive_envelope(<<"dgx-x">>, Env)),
         ?assertEqual({error, bad_signature},
                      vllm_federation_alerts:receive_envelope(<<"dgx-b">>, seal(N, c, a, jiffy:encode(Alert)))),
         %% Acknowledged: no longer counted as unacknowledged.
         ok = vllm_federation_alerts:ack([<<"dgx-a|reboot">>]),
         ?assertMatch(#{<<"open_unacked">> := 1}, vllm_federation_alerts:incidents()),
         ok = vllm_federation_alerts:ack(all),
         ?assertMatch(#{<<"open_unacked">> := 0}, vllm_federation_alerts:incidents()),
         %% Saved: a restart keeps the inbox.
         #{pid := Pid} = N,
         exit(Pid, kill), timer:sleep(50),
         {ok, Pid2} = vllm_federation_alerts:start_link(),
         ?assertMatch(#{<<"incidents">> := [_, _]}, vllm_federation_alerts:incidents()),
         unlink(Pid2), exit(Pid2, kill)
     end] end}.

%% ── helpers ─────────────────────────────────────────────────────────────────

make_nodes() ->
    Dir = "/tmp/vllm_alerts_test_" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    #{dir => Dir, nodes => maps:from_list([{X, make_node(Dir, X)} || X <- [a, b, c]])}.

cleanup(#{dir := Dir}) -> os:cmd("rm -rf " ++ Dir).

make_node(Dir, X) ->
    Base = filename:join(Dir, atom_to_list(X)),
    Cert = Base ++ ".crt", Key = Base ++ ".key",
    _ = os:cmd("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650"
               " -subj /CN=dgx-" ++ atom_to_list(X) ++ " -keyout " ++ Key ++ " -out " ++ Cert ++ " 2>/dev/null"),
    {ok, #{der := Der}} = vllm_federation_tls:load_pin(Cert),
    {ok, Pem} = file:read_file(Key),
    [E | _] = public_key:pem_decode(Pem),
    #{cert => Cert, key => Key, der => Der, priv => public_key:pem_entry_decode(E)}.

der(#{nodes := Ns}, X) -> maps:get(der, maps:get(X, Ns)).
key(#{nodes := Ns}, X) -> maps:get(priv, maps:get(X, Ns)).

seal(N, From, To, Plain) ->
    vllm_alert_crypto:seal(Plain, <<"dgx-", (atom_to_binary(From))/binary>>,
                           <<"dgx-", (atom_to_binary(To))/binary>>, der(N, To), key(N, From)).
