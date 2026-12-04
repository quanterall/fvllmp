-module(vllm_federation_tls_tests).
-include_lib("eunit/include/eunit.hrl").

%% Real TLS handshakes over loopback: a "peer" server with its own
%% self-signed certificate, and a caller using vllm_federation_tls's options.

tls_test_() ->
    {setup,
     fun setup/0,
     fun cleanup/1,
     fun(Ctx) -> [
         {"a key change under way: the pinned and the next certificate are both accepted, nothing else",
          fun() ->
              Dir = maps:get(dir, Ctx),
              {ok, _} = file:copy(maps:get(cert_file, cert(Ctx, b)), filename:join(Dir, "rot.crt")),
              {ok, _} = file:copy(maps:get(cert_file, cert(Ctx, c)), filename:join(Dir, "rot.next.crt")),
              {ok, Pin} = vllm_federation_tls:load_pin(filename:join(Dir, "rot.crt")),
              ?assertMatch(#{next := #{sha256 := _}}, Pin),
              ?assertMatch({ok, _}, call(Ctx, b, Pin)),
              ?assertMatch({ok, _}, call(Ctx, c, Pin)),
              {ok, OnlyB} = vllm_federation_tls:load_pin(maps:get(cert_file, cert(Ctx, b))),
              ?assertNot(maps:is_key(next, OnlyB)),
              ?assertMatch({error, _}, call(Ctx, c, OnlyB))
          end},
         {"the pinned certificate is accepted",
          ?_assertMatch({ok, _}, call(Ctx, b, pin(Ctx, b)))},
         {"any other certificate is refused, even a valid self-signed one",
          ?_assertMatch({error, {tls_alert, {handshake_failure, _}}}, call(Ctx, b, pin(Ctx, c)))},
         {"the gate side: a caller without its certificate is refused",
          ?_assertMatch({error, {tls_alert, {certificate_required, _}}}, call_without_own_cert(Ctx, b))},
         {"load_pin reads one certificate and its SHA-256",
          ?_assertEqual(vllm_federation_tls:fingerprint(maps:get(der, cert(Ctx, b))),
                        maps:get(sha256, pin(Ctx, b)))},
         {"a file without a certificate is an error",
          ?_assertMatch({error, {no_certificate, _}},
                        vllm_federation_tls:load_pin(maps:get(key_file, cert(Ctx, b))))},
         {"a missing file is an error",
          ?_assertMatch({error, {enoent, _}}, vllm_federation_tls:load_pin("/nonexistent/x.crt"))}
     ] end}.

%% make_peer: a cert pins the peer; an unreadable one, or a cert on an
%% http:// url, keeps the peer out of use.
make_peer_test_() ->
    {setup,
     fun setup/0,
     fun cleanup/1,
     fun(Ctx) ->
         Dir = maps:get(dir, Ctx),
         application:set_env(vllm_proxy, federation_peers_file, filename:join(Dir, "peers.config")),
         Parsed = fun(Raw) -> element(5, vllm_federation:make_peer(Raw)) end,
         Sha = maps:get(sha256, pin(Ctx, b)),
         [?_assertMatch(#{transport := tls, pin := #{sha256 := Sha}},
                        Parsed(#{name => <<"b">>, url => <<"https://10.0.0.2:8402">>,
                                 cert => <<"b.crt">>})),
          ?_assertEqual(undefined,
                        Parsed(#{name => <<"b">>, url => <<"https://10.0.0.2:8402">>,
                                 cert => <<"missing.crt">>})),
          ?_assertEqual(undefined,
                        Parsed(#{name => <<"b">>, url => <<"http://10.0.0.2:8002">>,
                                 cert => <<"b.crt">>})),
          ?_assertNot(maps:is_key(pin, Parsed(#{name => <<"b">>, url => <<"http://10.0.0.2:8002">>})))]
     end}.

%% ── helpers ─────────────────────────────────────────────────────────────────

setup() ->
    {ok, _} = application:ensure_all_started(ssl),
    Dir = "/tmp/vllm_fedtls_test_" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    Certs = maps:from_list([{N, make_cert(Dir, N)} || N <- [a, b, c]]),
    %% This DGX is "a": its certificate is what the caller presents.
    application:set_env(vllm_proxy, federation_tls_cert, maps:get(cert_file, maps:get(a, Certs))),
    application:set_env(vllm_proxy, federation_tls_key,  maps:get(key_file,  maps:get(a, Certs))),
    #{dir => Dir, certs => Certs}.

cleanup(#{dir := Dir}) ->
    application:unset_env(vllm_proxy, federation_tls_cert),
    application:unset_env(vllm_proxy, federation_tls_key),
    application:unset_env(vllm_proxy, federation_peers_file),
    os:cmd("rm -rf " ++ Dir).

%% The same command maintenance/federation.sh tls init runs.
make_cert(Dir, Name) ->
    Base = filename:join(Dir, atom_to_list(Name)),
    CertFile = Base ++ ".crt",
    KeyFile  = Base ++ ".key",
    _ = os:cmd("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes"
               " -days 3650 -subj /CN=dgx-" ++ atom_to_list(Name) ++
               " -keyout " ++ KeyFile ++ " -out " ++ CertFile ++ " 2>/dev/null"),
    {ok, Pem} = file:read_file(CertFile),
    [{'Certificate', Der, not_encrypted}] = public_key:pem_decode(Pem),
    #{der => Der, cert_file => CertFile, key_file => KeyFile}.

cert(#{certs := Certs}, Name) -> maps:get(Name, Certs).

pin(Ctx, Name) ->
    {ok, Pin} = vllm_federation_tls:load_pin(maps:get(cert_file, cert(Ctx, Name))),
    Pin.

%% The peer: serves with its own certificate and, like the gate, accepts
%% only a caller showing the certificate it pinned for "a".
server(Ctx, Name) ->
    #{cert_file := C, key_file := K} = cert(Ctx, Name),
    APin = pin(Ctx, a),
    {ok, L} = ssl:listen(0, [binary, {active, false}, {reuseaddr, true},
                             {certfile, C}, {keyfile, K}, {versions, ['tlsv1.3']},
                             {fail_if_no_peer_cert, true}
                             | lists:keydelete(server_name_indication, 1,
                                               vllm_federation_tls:client_opts(APin)) -- own_opts()]),
    {ok, {_, Port}} = ssl:sockname(L),
    Parent = self(),
    spawn_link(fun() ->
                       R = case ssl:transport_accept(L, 5000) of
                               {ok, S} -> ssl:handshake(S, 5000);
                               Err -> Err
                           end,
                       Parent ! {server_handshake, R},
                       timer:sleep(1000),
                       ssl:close(L)
               end),
    Port.

%% Both ends must have completed the handshake.
both(Client) ->
    Server = receive {server_handshake, R} -> R after 6000 -> {error, no_server_result} end,
    case {Client, Server} of
        {{ok, S}, {ok, _}} -> ssl:close(S), {ok, connected};
        {{ok, S}, Err} -> ssl:close(S), Err;
        {Err, _} -> Err
    end.

own_opts() -> vllm_federation_tls:own_cert().

call(Ctx, Name, Pin) ->
    Port = server(Ctx, Name),
    both(ssl:connect("127.0.0.1", Port, [binary, {active, false} | vllm_federation_tls:client_opts(Pin)], 5000)).

call_without_own_cert(Ctx, Name) ->
    Port = server(Ctx, Name),
    Opts = vllm_federation_tls:client_opts(pin(Ctx, Name)) -- own_opts(),
    both(ssl:connect("127.0.0.1", Port, [binary, {active, false} | Opts], 5000)).
