%%% vllm_alert_crypto — alert messages between DGXs, encrypted for the
%%% receiving DGX and signed by the sending one (vllm_federation_alerts).
%%%
%%% Why: the owners' alerts must not depend on any outside service (no
%%% Telegram, no push provider). DGXs pass them to each other, and only the
%%% keys the federation already has are used: each DGX's TLS key, and the
%%% certificates its owner pinned for its partners.
%%%
%%%   seal(Plain, From, To, RecipientCertDer, OwnKey) -> Envelope
%%%     a fresh P-256 key pair; ECDH with the recipient's certificate key;
%%%     HKDF-SHA256 -> AES-256-GCM (from|to as associated data); the whole
%%%     envelope signed (ECDSA-SHA256) with the sender's key.
%%%   open(Envelope, To, SenderCertDer, OwnKey) -> {ok, Plain} | {error, Why}
%%%     the signature first (so nothing unauthenticated is decrypted), then
%%%     the decryption. Only the DGX the envelope is for can read it.
-module(vllm_alert_crypto).

-export([seal/5, open/4, own_key/0, cert_point/1]).

-include_lib("public_key/include/public_key.hrl").

-define(TAG, <<"fvllmp-alert-v1">>).
-define(CURVE, secp256r1).

-spec seal(binary(), binary(), binary(), binary(), #'ECPrivateKey'{}) -> map().
seal(Plain, From, To, RecipientCertDer, OwnKey) ->
    {EphPub, EphPriv} = crypto:generate_key(ecdh, ?CURVE),
    Shared = crypto:compute_key(ecdh, cert_point(RecipientCertDer), EphPriv, ?CURVE),
    Key = hkdf(EphPub, Shared, ?TAG, 32),
    IV = crypto:strong_rand_bytes(12),
    {CT, Tag} = crypto:crypto_one_time_aead(aes_256_gcm, Key, IV, Plain, aad(From, To), true),
    Sig = public_key:sign(signed(From, To, EphPub, IV, CT, Tag), sha256, OwnKey),
    #{<<"v">> => 1, <<"from">> => From, <<"to">> => To,
      <<"eph">> => base64:encode(EphPub), <<"iv">> => base64:encode(IV),
      <<"ct">> => base64:encode(CT), <<"tag">> => base64:encode(Tag),
      <<"sig">> => base64:encode(Sig)}.

-spec open(map(), binary(), binary(), #'ECPrivateKey'{}) -> {ok, binary()} | {error, atom()}.
open(#{<<"v">> := 1, <<"from">> := From, <<"to">> := To, <<"eph">> := E, <<"iv">> := I,
       <<"ct">> := C, <<"tag">> := T, <<"sig">> := S}, Me, SenderCertDer, OwnKey)
  when is_binary(From), is_binary(To) ->
    case To =:= Me of
        false -> {error, not_for_us};
        true ->
            try
                [EphPub, IV, CT, Tag, Sig] = [base64:decode(X) || X <- [E, I, C, T, S]],
                case public_key:verify(signed(From, To, EphPub, IV, CT, Tag), sha256, Sig,
                                       cert_public_key(SenderCertDer)) of
                    false -> {error, bad_signature};
                    true ->
                        #'ECPrivateKey'{privateKey = Priv} = OwnKey,
                        Shared = crypto:compute_key(ecdh, EphPub, Priv, ?CURVE),
                        Key = hkdf(EphPub, Shared, ?TAG, 32),
                        case crypto:crypto_one_time_aead(aes_256_gcm, Key, IV, CT, aad(From, To), Tag, false) of
                            error -> {error, cannot_decrypt};
                            Plain -> {ok, Plain}
                        end
                end
            catch
                _:_ -> {error, malformed}
            end
    end;
open(_, _, _, _) ->
    {error, malformed}.

%% This DGX's TLS key (tls/node.key), the one its partners' pins name.
-spec own_key() -> #'ECPrivateKey'{} | undefined.
own_key() ->
    case [F || {keyfile, F} <- vllm_federation_tls:own_cert()] of
        [File] ->
            try
                {ok, Pem} = file:read_file(File),
                [Entry | _] = public_key:pem_decode(Pem),
                case public_key:pem_entry_decode(Entry) of
                    #'ECPrivateKey'{} = K -> K;
                    _ -> undefined
                end
            catch _:_ -> undefined
            end;
        _ -> undefined
    end.

%% The EC point of a certificate's key (uncompressed), for ECDH.
-spec cert_point(binary()) -> binary().
cert_point(CertDer) ->
    {#'ECPoint'{point = P}, _} = cert_public_key(CertDer),
    P.

%% ── Internal ────────────────────────────────────────────────────────────────

cert_public_key(CertDer) ->
    #'OTPCertificate'{tbsCertificate = Tbs} = public_key:pkix_decode_cert(CertDer, otp),
    #'OTPSubjectPublicKeyInfo'{algorithm = #'PublicKeyAlgorithm'{parameters = Params},
                               subjectPublicKey = Point} = Tbs#'OTPTBSCertificate'.subjectPublicKeyInfo,
    {Point, Params}.

aad(From, To) -> <<From/binary, $|, To/binary>>.

signed(From, To, EphPub, IV, CT, Tag) ->
    iolist_to_binary([?TAG, 0, From, 0, To, 0, EphPub, IV, Tag, CT]).

%% HKDF-SHA256 (RFC 5869), extract then expand.
hkdf(Salt, Ikm, Info, Len) ->
    Prk = crypto:mac(hmac, sha256, Salt, Ikm),
    expand(Prk, Info, Len, 1, <<>>, <<>>).

expand(_Prk, _Info, Len, _N, _Prev, Acc) when byte_size(Acc) >= Len ->
    binary:part(Acc, 0, Len);
expand(Prk, Info, Len, N, Prev, Acc) ->
    T = crypto:mac(hmac, sha256, Prk, <<Prev/binary, Info/binary, N>>),
    expand(Prk, Info, Len, N + 1, T, <<Acc/binary, T/binary>>).
