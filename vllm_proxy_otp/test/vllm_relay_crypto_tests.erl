-module(vllm_relay_crypto_tests).
-include_lib("eunit/include/eunit.hrl").

%% Sealed requests and answers between DGXs that never paired
%% (docs/RELAY-DESIGN.md §5): A sends, B relays, C runs. B holds a node
%% key of its own and every byte that passes; it must not be able to read,
%% change, reorder, cut or move anything.

crypto_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Ctx) -> [
        {"round trip: request and answer, several frames each, any chunking", fun() -> round_trip(Ctx) end},
        {"a large body is split into frames and joined again", fun() -> large(Ctx) end},
        {"the relay cannot read it, nor another DGX open it", fun() -> relay_blind(Ctx) end},
        {"the header is signed: nothing in it can change", fun() -> header(Ctx) end},
        {"frames: changed, reordered, dropped, repeated, flag flipped", fun() -> frames(Ctx) end},
        {"frames: cut short, or more after the last", fun() -> ends(Ctx) end},
        {"frames cannot move between requests or directions", fun() -> moves(Ctx) end},
        {"the answer: a changed nonce opens nothing", fun() -> answer(Ctx) end},
        {"the receipt: signed by C, checked by anyone with C's certificate", fun() -> receipt(Ctx) end},
        {"a frame length out of bounds is refused", fun() -> lengths(Ctx) end}
    ] end}.

-define(META, #{id => <<"0123456789abcdef0123456789abcdef">>, from => <<"dgx-a">>, to => <<"dgx-c">>,
                deadline => <<"2026-11-21T12:00:00Z">>, card => <<"cardid-a">>}).

%% ── Cases ───────────────────────────────────────────────────────────────────

round_trip(Ctx) ->
    {H, S} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, a)),
    Parts = [<<"{\"model\": \"m\", ">>, <<"\"messages\": [{\"role\": \"user\", \"content\": \"héllo\"}]}">>],
    {Wire, _} = seal_all(S, Parts),
    {ok, C} = vllm_relay_crypto:accept(H, <<"dgx-c">>, der(Ctx, a), key(Ctx, c)),
    %% Arrives in pieces of 7 bytes: the same frames come out.
    {Got, C1} = open_chunked(C, Wire, 7),
    ?assertEqual(Parts, Got),
    ?assertEqual(ok, vllm_relay_crypto:finish(C1)),
    %% The answer, streamed as server-sent events.
    {RH, RS} = vllm_relay_crypto:respond(C1),
    Events = [<<"data: {\"t\": \"a\"}\n\n">>, <<"data: {\"t\": \"b\"}\n\n">>, <<"data: [DONE]\n\n">>],
    {RWire, _} = seal_all(RS, Events),
    {ok, RO} = vllm_relay_crypto:response(S, RH),
    {RGot, RO1} = open_chunked(RO, RWire, 13),
    ?assertEqual(Events, RGot),
    ?assertEqual(ok, vllm_relay_crypto:finish(RO1)).

large(Ctx) ->
    {H, S} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, a)),
    Big = crypto:strong_rand_bytes(200000),
    {Wire, _} = vllm_relay_crypto:seal(S, Big, true),
    {ok, C} = vllm_relay_crypto:accept(H, <<"dgx-c">>, der(Ctx, a), key(Ctx, c)),
    {ok, Ps, C1} = vllm_relay_crypto:open(C, Wire),
    ?assertEqual(4, length(Ps)),
    ?assertEqual(Big, iolist_to_binary(Ps)),
    ?assertEqual(ok, vllm_relay_crypto:finish(C1)).

relay_blind(Ctx) ->
    Secret = <<"a prompt only C may read">>,
    {H, S} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, a)),
    {Wire, _} = vllm_relay_crypto:seal(S, Secret, true),
    ?assertEqual(nomatch, binary:match(Wire, <<"only C">>)),
    ?assertEqual(nomatch, binary:match(jiffy:encode(H), <<"only C">>)),
    %% B tries to open it as if it were C: addressed elsewhere.
    ?assertEqual({error, not_for_us}, vllm_relay_crypto:accept(H, <<"dgx-b">>, der(Ctx, a), key(Ctx, b))),
    %% B claims to be C (the header's "to") with its own key: keys differ.
    {ok, BCtx} = vllm_relay_crypto:accept(H, <<"dgx-c">>, der(Ctx, a), key(Ctx, b)),
    ?assertEqual({error, cannot_open}, vllm_relay_crypto:open(BCtx, Wire)).

header(Ctx) ->
    {H, _} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, a)),
    Acc = fun(X) -> vllm_relay_crypto:accept(X, maps:get(<<"to">>, X), der(Ctx, a), key(Ctx, c)) end,
    ?assertMatch({ok, _}, Acc(H)),
    [?assertEqual({error, bad_signature}, Acc(H#{K => V})) || {K, V} <-
        [{<<"id">>, <<"ffff">>}, {<<"from">>, <<"dgx-x">>}, {<<"deadline">>, <<"2099-01-01T00:00:00Z">>},
         {<<"card">>, <<"another">>},
         %% the relay's own key pair in place of A's
         {<<"eph">>, base64:encode(element(1, crypto:generate_key(ecdh, secp256r1)))}]],
    %% "to" changed: signed too (checked with the changed name as Me).
    ?assertEqual({error, bad_signature}, Acc(H#{<<"to">> => <<"dgx-b">>})),
    %% Signed by B, claiming to be from A.
    {HB, _} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, b)),
    ?assertEqual({error, bad_signature}, Acc(HB)),
    ?assertEqual({error, malformed}, Acc(#{<<"to">> => <<"dgx-c">>})).

frames(Ctx) ->
    {H, S} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, a)),
    {F1, S1} = vllm_relay_crypto:seal(S, <<"one">>, false),
    {F2, S2} = vllm_relay_crypto:seal(S1, <<"two">>, false),
    {F3, _} = vllm_relay_crypto:seal(S2, <<"three">>, true),
    {ok, C} = vllm_relay_crypto:accept(H, <<"dgx-c">>, der(Ctx, a), key(Ctx, c)),
    Open = fun(W) -> vllm_relay_crypto:open(C, W) end,
    ?assertMatch({ok, [<<"one">>, <<"two">>, <<"three">>], _}, Open(<<F1/binary, F2/binary, F3/binary>>)),
    %% A bit changed in the cipher text.
    <<L:32, Fl:8, B0, Rest/binary>> = F2,
    ?assertEqual({error, cannot_open}, Open(<<F1/binary, L:32, Fl:8, (B0 bxor 1), Rest/binary>>)),
    ?assertEqual({error, cannot_open}, Open(<<F2/binary, F1/binary, F3/binary>>)),      % reordered
    ?assertEqual({error, cannot_open}, Open(<<F1/binary, F3/binary>>)),                 % dropped
    ?assertEqual({error, cannot_open}, Open(<<F1/binary, F1/binary>>)),                 % repeated
    %% The "last" flag flipped: frame two claims to end the stream.
    <<L2:32, _:8, R2/binary>> = F2,
    ?assertEqual({error, cannot_open}, Open(<<F1/binary, L2:32, 1:8, R2/binary>>)),
    ?assertEqual({error, cannot_open}, Open(<<F1/binary, L2:32, 7:8, R2/binary>>)).

ends(Ctx) ->
    {H, S} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, a)),
    {F1, S1} = vllm_relay_crypto:seal(S, <<"one">>, false),
    {F2, _} = vllm_relay_crypto:seal(S1, <<"two">>, true),
    {ok, C} = vllm_relay_crypto:accept(H, <<"dgx-c">>, der(Ctx, a), key(Ctx, c)),
    %% Cut after the first frame: finish says so.
    {ok, [<<"one">>], C1} = vllm_relay_crypto:open(C, F1),
    ?assertEqual({error, truncated}, vllm_relay_crypto:finish(C1)),
    %% Cut inside the last frame.
    {ok, [<<"one">>], C2} = vllm_relay_crypto:open(C, <<F1/binary, (binary:part(F2, 0, 10))/binary>>),
    ?assertEqual({error, truncated}, vllm_relay_crypto:finish(C2)),
    %% Anything after the last frame.
    {ok, _, C3} = vllm_relay_crypto:open(C, <<F1/binary, F2/binary>>),
    ?assertEqual({error, frame_after_last}, vllm_relay_crypto:open(C3, F1)),
    %% The sender cannot seal after the last frame either.
    {_, SDone} = vllm_relay_crypto:seal(S, <<"x">>, true),
    ?assertError(function_clause, vllm_relay_crypto:seal(SDone, <<"y">>, false)).

moves(Ctx) ->
    {H1, S1} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, a)),
    {H2, S2} = vllm_relay_crypto:request(maps:put(id, <<"ffffffffffffffffffffffffffffffff">>, ?META), der(Ctx, c), key(Ctx, a)),
    {F2, _} = vllm_relay_crypto:seal(S2, <<"from request 2">>, true),
    {ok, C1} = vllm_relay_crypto:accept(H1, <<"dgx-c">>, der(Ctx, a), key(Ctx, c)),
    ?assertEqual({error, cannot_open}, vllm_relay_crypto:open(C1, F2)),
    %% The same id again (a replay with a fresh key pair) opens its own frames only.
    {H3, _} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, a)),
    {ok, C3} = vllm_relay_crypto:accept(H3, <<"dgx-c">>, der(Ctx, a), key(Ctx, c)),
    {F1, _} = vllm_relay_crypto:seal(S1, <<"from request 1">>, true),
    ?assertEqual({error, cannot_open}, vllm_relay_crypto:open(C3, F1)),
    %% An answer frame given back as a request frame, and the other way.
    {_RH, RS} = vllm_relay_crypto:respond(C1),
    {RF, _} = vllm_relay_crypto:seal(RS, <<"answer">>, true),
    ?assertEqual({error, cannot_open}, vllm_relay_crypto:open(C1, RF)),
    {ok, RO} = vllm_relay_crypto:response(S1, _RH),
    ?assertEqual({error, cannot_open}, vllm_relay_crypto:open(RO, F1)),
    _ = H2.

answer(Ctx) ->
    {H, S} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, a)),
    {ok, C} = vllm_relay_crypto:accept(H, <<"dgx-c">>, der(Ctx, a), key(Ctx, c)),
    {RH, RS} = vllm_relay_crypto:respond(C),
    {RF, _} = vllm_relay_crypto:seal(RS, <<"answer">>, true),
    {ok, Bad} = vllm_relay_crypto:response(S, RH#{<<"nonce">> => base64:encode(crypto:strong_rand_bytes(32))}),
    ?assertEqual({error, cannot_open}, vllm_relay_crypto:open(Bad, RF)),
    ?assertEqual({error, malformed}, vllm_relay_crypto:response(S, #{})),
    %% A relay answering in C's place: it never had the request's secret.
    {ok, BCtx} = vllm_relay_crypto:accept(H, <<"dgx-c">>, der(Ctx, a), key(Ctx, b)),
    {BH, BS} = vllm_relay_crypto:respond(BCtx),
    {BF, _} = vllm_relay_crypto:seal(BS, <<"forged answer">>, true),
    {ok, BO} = vllm_relay_crypto:response(S, BH),
    ?assertEqual({error, cannot_open}, vllm_relay_crypto:open(BO, BF)).

receipt(Ctx) ->
    R = vllm_relay_crypto:receipt(#{<<"id">> => <<"0123">>, <<"from">> => <<"dgx-a">>, <<"to">> => <<"dgx-c">>,
                                    <<"model">> => <<"m">>, <<"prompt_tokens">> => 120, <<"generated_tokens">> => 40,
                                    <<"credits">> => 5320, <<"at">> => <<"2026-11-21T10:00:00Z">>,
                                    <<"extra">> => <<"dropped">>}, key(Ctx, c)),
    ?assertNot(maps:is_key(<<"extra">>, R)),
    ?assertEqual(ok, vllm_relay_crypto:check_receipt(R, der(Ctx, c))),
    %% Through JSON, as it travels.
    ?assertEqual(ok, vllm_relay_crypto:check_receipt(jiffy:decode(jiffy:encode(R), [return_maps]), der(Ctx, c))),
    ?assertEqual({error, bad_signature}, vllm_relay_crypto:check_receipt(R#{<<"credits">> => 99999}, der(Ctx, c))),
    ?assertEqual({error, bad_signature}, vllm_relay_crypto:check_receipt(R#{<<"from">> => <<"dgx-b">>}, der(Ctx, c))),
    ?assertEqual({error, bad_signature}, vllm_relay_crypto:check_receipt(R, der(Ctx, b))),
    ?assertEqual({error, malformed}, vllm_relay_crypto:check_receipt(maps:remove(<<"model">>, R), der(Ctx, c))).

lengths(Ctx) ->
    {H, _} = vllm_relay_crypto:request(?META, der(Ctx, c), key(Ctx, a)),
    {ok, C} = vllm_relay_crypto:accept(H, <<"dgx-c">>, der(Ctx, a), key(Ctx, c)),
    ?assertEqual({error, bad_frame_length}, vllm_relay_crypto:open(C, <<(65536 + 18):32, 0:8>>)),
    ?assertEqual({error, bad_frame_length}, vllm_relay_crypto:open(C, <<3:32, 0:8>>)),
    %% A valid length whose bytes have not all arrived: kept, not refused.
    ?assertMatch({ok, [], _}, vllm_relay_crypto:open(C, <<100:32, 0:8, 1, 2, 3>>)).

%% ── Fixtures ────────────────────────────────────────────────────────────────

setup() ->
    Dir = "/tmp/vllm_relay_crypto_test_" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    #{dir => Dir, nodes => maps:from_list([{N, make_node(Dir, N)} || N <- [a, b, c]])}.

cleanup(#{dir := Dir}) -> os:cmd("rm -rf " ++ Dir).

make_node(Dir, N) ->
    Base = filename:join(Dir, atom_to_list(N)),
    Cert = Base ++ ".crt", Key = Base ++ ".key",
    _ = os:cmd("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650"
               " -subj /CN=dgx-" ++ atom_to_list(N) ++ " -keyout " ++ Key ++ " -out " ++ Cert ++ " 2>/dev/null"),
    {ok, #{der := Der}} = vllm_federation_tls:load_pin(Cert),
    {ok, KPem} = file:read_file(Key),
    [Entry] = public_key:pem_decode(KPem),
    #{der => Der, key => public_key:pem_entry_decode(Entry)}.

der(#{nodes := Ns}, N) -> maps:get(der, maps:get(N, Ns)).
key(#{nodes := Ns}, N) -> maps:get(key, maps:get(N, Ns)).

seal_all(S, Parts) ->
    {Ws, S1} = lists:foldl(fun({P, Last}, {Acc, Sx}) ->
                                   {W, Sy} = vllm_relay_crypto:seal(Sx, P, Last),
                                   {[W | Acc], Sy}
                           end, {[], S}, lists:zip(Parts, [false || _ <- tl(Parts)] ++ [true])),
    {iolist_to_binary(lists:reverse(Ws)), S1}.

open_chunked(C, Wire, Size) ->
    Chunks = [binary:part(Wire, I, min(Size, byte_size(Wire) - I)) || I <- lists:seq(0, byte_size(Wire) - 1, Size)],
    lists:foldl(fun(Ch, {Acc, Cx}) ->
                        {ok, Ps, Cy} = vllm_relay_crypto:open(Cx, Ch),
                        {Acc ++ Ps, Cy}
                end, {[], C}, Chunks).
