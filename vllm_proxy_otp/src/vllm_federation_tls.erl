%%% vllm_federation_tls — TLS between DGX owners, trusted pairwise.
%%%
%%% Why: a member on the internet must not send tokens and prompts in the
%%% clear, and the federation must have no central point: no certificate
%%% authority, no shared VPN, no registry (docs/FEDERATION.md, "Sharing
%%% between owners"). Every DGX makes its own self-signed certificate
%%% (maintenance/federation.sh tls init); two owners who agree to federate
%%% hand each other their certificates directly and compare fingerprints,
%%% like SSH host keys. A DGX then trusts exactly the certificates it was
%%% given, nothing signed by anyone.
%%%
%%% This side is the caller: a peer whose url is https:// and that has
%%% `cert => <<"tls/peers/NAME.crt">>` in peers.config is accepted only if
%%% it presents that very certificate (SHA-256 of its DER). A chain, or any
%%% other certificate, is refused. Hostnames are not checked: the pin is
%%% the identity, and an owner's address may change. This DGX presents its
%%% own certificate (tls/node.crt) so the other side's gate can check it
%%% the same way (ui_gate/servers/federation-tls.conf.off).
-module(vllm_federation_tls).

-export([load_pin/1, client_opts/1, fingerprint/1, own_cert/0]).
-export([verify_pin/3]).

%% load_pin(File) -> {ok, #{der, sha256[, next]}}: the certificate a peer must
%% show. While a key change of that peer is accepted here (join.sh
%% rotate-accept: <name>.next.crt beside <name>.crt), its new certificate is
%% accepted too, as next, until join.sh rotate-done makes it the only one.
-spec load_pin(file:filename_all()) -> {ok, map()} | {error, term()}.
load_pin(File) ->
    case load_one(File) of
        {ok, Pin} ->
            Next = re:replace(File, "\\.crt$", ".next.crt", [{return, list}]),
            case Next =/= unicode:characters_to_list(File) andalso filelib:is_regular(Next) andalso load_one(Next) of
                {ok, N} -> {ok, Pin#{next => N}};
                _ -> {ok, Pin}
            end;
        E -> E
    end.

load_one(File) ->
    case file:read_file(File) of
        {ok, Pem} ->
            case [Der || {'Certificate', Der, not_encrypted} <- public_key:pem_decode(Pem)] of
                [Der] -> {ok, #{der => Der, sha256 => fingerprint(Der)}};
                []    -> {error, {no_certificate, File}};
                _     -> {error, {more_than_one_certificate, File}}
            end;
        {error, Reason} ->
            {error, {Reason, File}}
    end.

-spec fingerprint(binary()) -> binary().
fingerprint(Der) ->
    binary:encode_hex(crypto:hash(sha256, Der), lowercase).

%% The tls_opts for a pinned peer.
-spec client_opts(map()) -> list().
client_opts(#{der := Der, sha256 := Sha} = Pin) ->
    {Ders, Shas} = case Pin of
                       #{next := #{der := ND, sha256 := NS}} -> {[Der, ND], [Sha, NS]};
                       _ -> {[Der], [Sha]}
                   end,
    [{verify, verify_peer},
     %% The pinned certificate is the only trust anchor (with a key change
     %% under way, the peer's next one too); verify_pin/3 then insists that
     %% the peer's own certificate is exactly one of them.
     {cacerts, Ders},
     {verify_fun, {fun ?MODULE:verify_pin/3, Shas}},
     {server_name_indication, disable},
     {versions, ['tlsv1.3']}]
    ++ own_cert().

%% This DGX's certificate and key, when it has them.
-spec own_cert() -> list().
own_cert() ->
    Dir  = filename:dirname(vllm_config:get(federation_peers_file, "/app/federation/peers.config")),
    Cert = vllm_config:get(federation_tls_cert, filename:join([Dir, "tls", "node.crt"])),
    Key  = vllm_config:get(federation_tls_key,  filename:join([Dir, "tls", "node.key"])),
    case filelib:is_regular(Cert) andalso filelib:is_regular(Key) of
        true  -> [{certfile, Cert}, {keyfile, Key}];
        false -> []
    end.

%% ssl's verify_fun. The peer's certificate is self-signed, so path
%% validation reports it as selfsigned_peer or unknown_ca; that is expected,
%% and only the pin decides. Anything that is not the peer certificate
%% itself (an intermediate, i.e. a chain) is refused.
verify_pin(Cert, valid_peer, Sha) ->
    pinned(Cert, Sha);
verify_pin(Cert, {bad_cert, Reason}, Sha)
  when Reason =:= selfsigned_peer; Reason =:= unknown_ca;
       Reason =:= hostname_check_failed ->
    pinned(Cert, Sha);
verify_pin(_Cert, {bad_cert, Reason}, _Sha) ->
    {fail, Reason};
verify_pin(_Cert, {extension, _}, Sha) ->
    {unknown, Sha};
verify_pin(_Cert, valid, _Sha) ->
    {fail, certificate_chain_not_pinned}.

pinned(Cert, Sha) when is_binary(Sha) ->
    pinned(Cert, [Sha]);
pinned(Cert, Shas) ->
    Got = fingerprint(public_key:pkix_encode('OTPCertificate', Cert, otp)),
    case lists:member(Got, Shas) of
        true -> {valid, Shas};
        false -> {fail, certificate_not_pinned}
    end.
