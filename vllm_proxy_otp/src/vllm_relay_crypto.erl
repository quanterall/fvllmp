%%% vllm_relay_crypto — a request sealed for the DGX that runs it, and its
%%% answer sealed for the DGX that sent it (docs/RELAY-DESIGN.md §5, R2).
%%%
%%% Why: a relayed request crosses DGXs that never agreed to see it. The
%%% DGXs in the middle must pass bytes they cannot read, change, reorder,
%%% cut or move to another request; and only the DGX the sender chose (by
%%% its relay card) may read it. As HPKE (RFC 9180) and Oblivious HTTP
%%% (RFC 9458), with the keys the federation already has: each DGX's node
%%% key (EC P-256) and the certificates in the relay cards.
%%%
%%% The request (A, the sender, to C, the server):
%%%   request(Meta, CCertDer, AKey) -> {Header, Ctx}
%%%     a fresh P-256 key pair; ECDH with C's certificate key; HKDF-SHA256
%%%     gives the request's key and IV, and a secret for the answer. The
%%%     header (v, id, from, to, deadline, card, eph) is signed by A's node
%%%     key: a relay cannot put its own key pair in, nor change where it
%%%     goes or until when.
%%%   accept(Header, Me, ACertDer, CKey) -> {ok, Ctx} | {error, Why}   (at C)
%%%     addressed to Me, the signature first (nothing unauthenticated is
%%%     decrypted), then the same keys from C's private key. The deadline
%%%     and the id's freshness are the relay's checks (R3), on the signed
%%%     header.
%%%
%%% Frames: seal(Ctx, Plain, Last) -> {WireBytes, Ctx}; the receiver feeds
%%% whatever bytes arrive to open(Ctx, Bytes) -> {ok, [Plain], Ctx} and
%%% calls finish(Ctx) at the end of the stream. AES-256-GCM, at most
%%% ?MAX_FRAME bytes of plain text per frame; the nonce is the IV XOR the
%%% frame's counter; the associated data names the direction, the request
%%% and the counter and says whether it is the last frame. So a frame
%%% cannot be changed, reordered, dropped, repeated, moved to another
%%% request or from the answer to the request; and a stream cut before its
%%% last frame is an error (finish/1), as is anything after it.
%%%
%%% The answer (C to A):
%%%   respond(Ctx) -> {RespHeader, RespCtx}  (at C: a fresh nonce; the key
%%%     from the request's secret and that nonce, as OHTTP does)
%%%   response(Ctx, RespHeader) -> {ok, RespCtx}  (at A)
%%%   Only A and C hold the secret: an answer that opens comes from C.
%%%
%%% The receipt: receipt(Fields, CKey) / check_receipt(Receipt, CCertDer).
%%%   Not encrypted (the relays count it on their own ledgers, RELAY-DESIGN
%%%   §8) but signed by C: id, from, to, model, tokens, credits, at.
-module(vllm_relay_crypto).

-export([request/3, accept/4, respond/1, response/2,
         seal/3, open/2, finish/1,
         receipt/2, check_receipt/2, header_message/1]).

-include_lib("public_key/include/public_key.hrl").

-define(V, <<"fvllmp-relay-v1">>).
-define(CURVE, secp256r1).
-define(MAX_FRAME, 65536).
-define(TAG_LEN, 16).

%% Ctx: #{dir => req | resp, role => seal | open, key, iv, n (next counter),
%%        done (last frame seen/sent), buf (bytes not yet a whole frame),
%%        aad => prefix, secret (request side only), id, from, to}

%% ── The request ─────────────────────────────────────────────────────────────

%% request(#{id, from, to, deadline, card}, ServerCertDer, OwnKey)
request(#{id := Id, from := From, to := To, deadline := Deadline, card := Card}, CertDer, OwnKey) ->
    {EphPub, EphPriv} = crypto:generate_key(ecdh, ?CURVE),
    Shared = crypto:compute_key(ecdh, cert_point(CertDer), EphPriv, ?CURVE),
    H0 = #{<<"v">> => 1, <<"id">> => Id, <<"from">> => From, <<"to">> => To,
           <<"deadline">> => Deadline, <<"card">> => Card, <<"eph">> => base64:encode(EphPub)},
    Header = H0#{<<"sig">> => base64:encode(public_key:sign(header_message(H0), sha256, OwnKey))},
    {Header, keys(Shared, EphPub, Id, From, To, seal)}.

%% accept(Header, Me, SenderCertDer, OwnKey) -> {ok, Ctx} | {error, Why}
accept(#{<<"to">> := To}, Me, _, _) when To =/= Me ->
    {error, not_for_us};
accept(#{<<"v">> := 1, <<"id">> := Id, <<"from">> := From, <<"to">> := To, <<"eph">> := Eph,
         <<"sig">> := Sig} = H, _Me, SenderCertDer, #'ECPrivateKey'{privateKey = Priv})
  when is_binary(Id), is_binary(From), is_binary(To), is_binary(Eph), is_binary(Sig) ->
    try
        Ok = public_key:verify(header_message(H), sha256, base64:decode(Sig), cert_key(SenderCertDer)),
        case Ok of
            false -> {error, bad_signature};
            true ->
                EphPub = base64:decode(Eph),
                Shared = crypto:compute_key(ecdh, EphPub, Priv, ?CURVE),
                {ok, keys(Shared, EphPub, Id, From, To, open)}
        end
    catch
        _:_ -> {error, malformed}
    end;
accept(_, _, _, _) ->
    {error, malformed}.

%% What the sender's node key signs.
header_message(#{<<"id">> := Id, <<"from">> := From, <<"to">> := To, <<"deadline">> := D,
                 <<"card">> := Card, <<"eph">> := Eph}) ->
    iolist_to_binary(lists:join($|, [<<?V/binary, "-request">>, Id, From, To, to_bin(D), Card, Eph])).

keys(Shared, EphPub, Id, From, To, Role) ->
    Prk = crypto:mac(hmac, sha256, EphPub, Shared),
    Info = fun(L) -> iolist_to_binary([?V, $|, L, $|, Id, $|, From, $|, To]) end,
    #{dir => req, role => Role, n => 0, done => false, buf => <<>>,
      key => expand(Prk, Info(<<"request key">>), 32),
      iv => expand(Prk, Info(<<"request iv">>), 12),
      secret => expand(Prk, Info(<<"response secret">>), 32),
      id => Id, from => From, to => To}.

%% ── The answer ──────────────────────────────────────────────────────────────

%% respond(RequestCtx) at the server -> {RespHeader, RespCtx}
respond(#{secret := Secret} = Ctx) ->
    Nonce = crypto:strong_rand_bytes(32),
    {#{<<"v">> => 1, <<"nonce">> => base64:encode(Nonce)}, resp_keys(Ctx, Secret, Nonce, seal)}.

%% response(RequestCtx, RespHeader) at the sender -> {ok, RespCtx} | {error, malformed}
response(#{secret := Secret} = Ctx, #{<<"v">> := 1, <<"nonce">> := N}) when is_binary(N) ->
    try {ok, resp_keys(Ctx, Secret, base64:decode(N), open)}
    catch _:_ -> {error, malformed}
    end;
response(_, _) ->
    {error, malformed}.

resp_keys(#{id := Id, from := From, to := To}, Secret, Nonce, Role) ->
    Prk = crypto:mac(hmac, sha256, Nonce, Secret),
    Info = fun(L) -> iolist_to_binary([?V, $|, L, $|, Id, $|, From, $|, To]) end,
    #{dir => resp, role => Role, n => 0, done => false, buf => <<>>,
      key => expand(Prk, Info(<<"response key">>), 32),
      iv => expand(Prk, Info(<<"response iv">>), 12),
      id => Id, from => From, to => To}.

%% ── Frames ──────────────────────────────────────────────────────────────────

%% seal(Ctx, Plain, Last) -> {Wire, Ctx}. Wire: <<Len:32, Flag:8, CT, Tag:16>>,
%% Len counting Flag, CT and Tag. A Plain longer than ?MAX_FRAME is split.
seal(#{role := seal, done := false} = Ctx, Plain, Last) when byte_size(Plain) > ?MAX_FRAME ->
    <<Head:?MAX_FRAME/binary, Rest/binary>> = Plain,
    {W1, Ctx1} = seal(Ctx, Head, false),
    {W2, Ctx2} = seal(Ctx1, Rest, Last),
    {<<W1/binary, W2/binary>>, Ctx2};
seal(#{role := seal, done := false, key := K, n := N} = Ctx, Plain, Last) ->
    Flag = flag(Last),
    {CT, Tag} = crypto:crypto_one_time_aead(aes_256_gcm, K, nonce(Ctx), Plain, aad(Ctx, Flag), true),
    Body = <<Flag:8, CT/binary, Tag/binary>>,
    {<<(byte_size(Body)):32, Body/binary>>, Ctx#{n := N + 1, done := Last}}.

%% open(Ctx, Bytes) -> {ok, [Plain], Ctx} | {error, Why}: the whole frames
%% in what has arrived so far; the rest is kept for the next call.
open(#{role := open, buf := Buf} = Ctx, Bytes) ->
    frames(Ctx#{buf := <<>>}, <<Buf/binary, Bytes/binary>>, []).

frames(Ctx, <<Len:32, _/binary>>, _) when Len > ?MAX_FRAME + 1 + ?TAG_LEN; Len < 1 + ?TAG_LEN ->
    error_ctx(Ctx, bad_frame_length);
frames(#{done := true} = Ctx, <<_:32, _/binary>>, _) ->
    error_ctx(Ctx, frame_after_last);
frames(#{key := K, n := N} = Ctx, <<Len:32, Body:Len/binary, Rest/binary>>, Acc) ->
    CTLen = Len - 1 - ?TAG_LEN,
    <<Flag:8, CT:CTLen/binary, Tag:?TAG_LEN/binary>> = Body,
    case (Flag =:= 0 orelse Flag =:= 1) andalso
         crypto:crypto_one_time_aead(aes_256_gcm, K, nonce(Ctx), CT, aad(Ctx, Flag), Tag, false) of
        P when is_binary(P) -> frames(Ctx#{n := N + 1, done := Flag =:= 1}, Rest, [P | Acc]);
        _ -> error_ctx(Ctx, cannot_open)
    end;
frames(Ctx, Partial, Acc) ->
    {ok, lists:reverse(Acc), Ctx#{buf := Partial}}.

error_ctx(_Ctx, Why) -> {error, Why}.

%% finish(Ctx) -> ok | {error, truncated}: the stream ended; was its last
%% frame there, and nothing left over?
finish(#{done := true, buf := <<>>}) -> ok;
finish(_) -> {error, truncated}.

flag(true) -> 1;
flag(false) -> 0.

nonce(#{iv := <<Hi:4/binary, Lo:64>>, n := N}) -> <<Hi/binary, (Lo bxor N):64>>.

aad(#{dir := Dir, id := Id, from := From, to := To, n := N}, Flag) ->
    iolist_to_binary([?V, $|, atom_to_binary(Dir), $|, Id, $|, From, $|, To, $|,
                      integer_to_binary(N), $|, integer_to_binary(Flag)]).

%% ── The receipt ─────────────────────────────────────────────────────────────

-define(RECEIPT_KEYS, [<<"id">>, <<"from">>, <<"to">>, <<"model">>, <<"prompt_tokens">>,
                       <<"generated_tokens">>, <<"credits">>, <<"at">>]).

%% receipt(#{<<"id">>, ..., <<"at">>}, OwnKey) -> the same, with "sig".
receipt(Fields, OwnKey) ->
    R = maps:with(?RECEIPT_KEYS, Fields),
    R#{<<"sig">> => base64:encode(public_key:sign(receipt_message(R), sha256, OwnKey))}.

%% check_receipt(Receipt, ServerCertDer) -> ok | {error, Why}
check_receipt(#{<<"sig">> := Sig} = R, CertDer) when is_binary(Sig) ->
    try
        lists:all(fun(K) -> maps:is_key(K, R) end, ?RECEIPT_KEYS) orelse throw(malformed),
        case public_key:verify(receipt_message(R), sha256, base64:decode(Sig), cert_key(CertDer)) of
            true -> ok;
            false -> {error, bad_signature}
        end
    catch
        throw:W -> {error, W};
        _:_ -> {error, malformed}
    end;
check_receipt(_, _) ->
    {error, malformed}.

receipt_message(R) ->
    iolist_to_binary(lists:join($|, [<<?V/binary, "-receipt">> | [to_bin(maps:get(K, R)) || K <- ?RECEIPT_KEYS]])).

%% ── Internal ────────────────────────────────────────────────────────────────

to_bin(B) when is_binary(B) -> B;
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(F) when is_float(F) -> float_to_binary(F, [short]);
to_bin(_) -> throw(malformed).

cert_key(Der) ->
    #'OTPCertificate'{tbsCertificate = Tbs} = public_key:pkix_decode_cert(Der, otp),
    #'OTPSubjectPublicKeyInfo'{algorithm = #'PublicKeyAlgorithm'{parameters = Params},
                               subjectPublicKey = Point} = Tbs#'OTPTBSCertificate'.subjectPublicKeyInfo,
    {Point, Params}.

cert_point(Der) ->
    {#'ECPoint'{point = P}, _} = cert_key(Der),
    P.

%% HKDF-SHA256 expand (RFC 5869); the extract is the HMAC in keys/6.
expand(Prk, Info, Len) -> expand(Prk, Info, Len, 1, <<>>, <<>>).

expand(_Prk, _Info, Len, _N, _Prev, Acc) when byte_size(Acc) >= Len ->
    binary:part(Acc, 0, Len);
expand(Prk, Info, Len, N, Prev, Acc) ->
    T = crypto:mac(hmac, sha256, Prk, <<Prev/binary, Info/binary, N>>),
    expand(Prk, Info, Len, N + 1, T, <<Acc/binary, T/binary>>).
