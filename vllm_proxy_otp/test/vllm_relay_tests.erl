-module(vllm_relay_tests).
-include_lib("eunit/include/eunit.hrl").

%% Relay cards and routes (docs/RELAY-DESIGN.md, R1). Keys, bindings,
%% charter records and consents are signed with openssl, as the scripts do
%% (maintenance/owner.sh, federation.sh charter accept / relay consent).

-define(H1, <<"1111111111111111111111111111111111111111111111111111111111111111">>).
-define(H2, <<"2222222222222222222222222222222222222222222222222222222222222222">>).
-define(NOW, 1795000000).
-define(M, <<"model-x">>).

relay_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Ctx) -> [
        {"a card checks: owner, charter, consent", fun() -> valid_case(Ctx) end},
        {"the consent message is federation.sh's", fun() -> message_case() end},
        {"a changed or mixed card does not check", fun() -> tamper_case(Ctx) end},
        {"routes out: partners' cards, pinned, split horizon, hops", fun() -> out_case(Ctx) end},
        {"routes in: usable, and why not", fun() -> in_case(Ctx) end},
        {"three hops: learned routes passed on, never back", fun() -> chain_case(Ctx) end},
        {"a listing for discovery: the owner's, checked", fun() -> listing_case(Ctx) end}
    ] end}.

%% ── Cases ───────────────────────────────────────────────────────────────────

valid_case(Ctx) ->
    C = card(Ctx, c, #{serve => [?M]}),
    {ok, I} = vllm_relay:check_card(C, ?NOW),
    ?assertMatch(#{node := <<"dgx-c">>, owner := <<"Owner c">>, charter := [?H1],
                   send := [], relay := false, serve := [?M]}, I),
    ?assertEqual(binary:encode_hex(crypto:hash(sha256, vllm_relay:card_message(C)), lowercase), maps:get(id, I)),
    %% No owner key yet: a card all the same, with no consent.
    {ok, I2} = vllm_relay:check_card(card(Ctx, c, #{owner => none}), ?NOW),
    ?assertMatch(#{owner := null, serve := [], relay := false}, I2).

message_case() ->
    ?assertEqual(<<"fvllmp-relay-consent|dgx-a|abc|m1,m2|yes||2026-11-21T10:00:00Z">>,
                 vllm_relay:consent_message(#{<<"node">> => <<"dgx-a">>, <<"cert_sha256">> => <<"abc">>,
                                              <<"send">> => [<<"m2">>, <<"m1">>], <<"relay">> => true,
                                              <<"serve">> => [], <<"at">> => <<"2026-11-21T10:00:00Z">>})).

tamper_case(Ctx) ->
    C = card(Ctx, c, #{serve => [?M]}),
    E = fun(X) -> element(2, vllm_relay:check_card(X, ?NOW)) end,
    ?assertEqual(bad_node_signature, E(C#{<<"node">> => <<"dgx-x">>})),
    ?assertEqual(bad_node_signature, E(C#{<<"expires_at">> => <<"2099-01-01T00:00:00Z">>})),
    %% Another consent of the same owner (a relay putting an old one in):
    %% the node signature names the consent it was made with.
    Other = maps:get(<<"consent">>, card(Ctx, c, #{serve => [?M, <<"model-y">>]})),
    ?assertEqual(bad_node_signature, E(C#{<<"consent">> => Other})),
    %% The consent's content changed, its signature kept.
    Con = maps:get(<<"consent">>, C),
    ?assertEqual(bad_consent_signature,
                 E(resign(Ctx, c, C#{<<"consent">> => Con#{<<"serve">> => [<<"model-y">>]}}))),
    %% A consent signed by another owner's key.
    ?assertEqual(bad_consent_signature, E(card(Ctx, c, #{serve => [?M], consent_by => a}))),
    %% Another node's certificate with this node's signature.
    ?assertMatch(T when T =:= bad_node_signature orelse T =:= bad_owner_binding,
                 E(C#{<<"cert">> => pem(Ctx, b), <<"cert_sha256">> => fp(Ctx, b)})),
    ?assertEqual(other_certificate, E(C#{<<"cert_sha256">> => fp(Ctx, b)})),
    ?assertEqual(expired, element(2, vllm_relay:check_card(C, ?NOW + 2 * 86400))),
    %% The owner binding of another node.
    ?assertEqual(bad_owner_binding, E(resign(Ctx, c, C#{<<"owner">> => binding(Ctx, b)}))),
    %% A charter record signed by another node.
    ?assertEqual(bad_charter_record, E(resign(Ctx, c, C#{<<"charter">> => [rec(Ctx, b, ?H1)]}))),
    %% A consent with no owner key to check it.
    ?assertEqual(consent_without_owner, E(resign(Ctx, c, C#{<<"owner">> => null}))),
    ?assertEqual(malformed, E(#{})).

%% b, the relay, paired with a and c; tells a what it reaches.
out_case(Ctx) ->
    {Cards, Lookup} = cards(Ctx, #{a => #{send => [?M]}, b => #{relay => true}, c => #{serve => [?M]}}),
    Views = [{<<"dgx-a">>, sched(Cards, a, #{}), 10}, {<<"dgx-c">>, sched(Cards, c, #{}, 2), 20}],
    Opts = opts(Ctx, Cards, b, 2),
    Out = vllm_relay:routes_out(<<"dgx-b">>, <<"dgx-a">>, Views, Lookup, Opts),
    ?assertMatch(#{?M := [#{<<"to">> := <<"dgx-c">>, <<"path">> := [<<"dgx-b">>], <<"slots">> := 2,
                            <<"rtt_ms">> := 20}]}, Out),
    [#{<<"card">> := CId, <<"path_cards">> := [BId]}] = maps:get(?M, Out),
    ?assertEqual(id(Cards, c), CId), ?assertEqual(id(Cards, b), BId),
    %% Split horizon: c is not told about itself.
    ?assertEqual(#{}, vllm_relay:routes_out(<<"dgx-b">>, <<"dgx-c">>, Views, Lookup, Opts)),
    %% A card that is not the certificate pinned for c: not listed.
    ?assertEqual(#{}, vllm_relay:routes_out(<<"dgx-b">>, <<"dgx-a">>, Views, Lookup,
                                            Opts#{pins => fun(_) -> [fp(Ctx, a)] end})),
    %% Hop limit 1: no relay at all.
    ?assertEqual(#{}, vllm_relay:routes_out(<<"dgx-b">>, <<"dgx-a">>, Views, Lookup, opts(Ctx, Cards, b, 1))).

%% a, the sender: what b offers it.
in_case(Ctx) ->
    Run = fun(Consents, Mine) ->
              {Cards, Lookup} = cards(Ctx, Consents),
              BViews = [{<<"dgx-a">>, sched(Cards, a, #{}), 10}, {<<"dgx-c">>, sched(Cards, c, #{}, 2), 20}],
              Routes = vllm_relay:routes_out(<<"dgx-b">>, <<"dgx-a">>, BViews, Lookup, opts(Ctx, Cards, b, 2)),
              {ok, Own} = vllm_relay:check_card(maps:get(a, Cards), ?NOW),
              vllm_relay:routes_in(<<"dgx-a">>, maps:merge(Own, Mine),
                                   [{<<"dgx-b">>, sched(Cards, b, Routes), 10}], Lookup, opts(Ctx, Cards, a, 2))
          end,
    All = #{a => #{send => [?M]}, b => #{relay => true}, c => #{serve => [?M]}},
    ?assertMatch([#{<<"to">> := <<"dgx-c">>, <<"path">> := [<<"dgx-b">>], <<"usable">> := true,
                    <<"owner">> := <<"Owner c">>, <<"rtt_ms">> := 30}], Run(All, #{})),
    [#{<<"why_not">> := W1}] = Run(All#{a => #{}}, #{}),
    ?assertEqual([<<"this DGX's owner did not consent to send this model">>], W1),
    [#{<<"why_not">> := W2}] = Run(All, #{charter => [?H2]}),
    ?assertEqual([<<"no charter version accepted by all">>], W2),
    %% b does not relay: it lists nothing at all (advert/2 sends no routes),
    %% and a route claimed through it anyway is not usable.
    {Cards, Lookup} = cards(Ctx, All#{b => #{}}),
    Forged = #{?M => [#{<<"to">> => <<"dgx-c">>, <<"card">> => id(Cards, c), <<"path">> => [<<"dgx-b">>],
                        <<"path_cards">> => [id(Cards, b)], <<"slots">> => 1, <<"rtt_ms">> => 5}]},
    {ok, OwnA} = vllm_relay:check_card(maps:get(a, Cards), ?NOW),
    [#{<<"usable">> := false, <<"why_not">> := W3}] =
        vllm_relay:routes_in(<<"dgx-a">>, OwnA, [{<<"dgx-b">>, sched(Cards, b, Forged), 10}], Lookup, opts(Ctx, Cards, a, 2)),
    ?assert(lists:member(<<"the partner did not consent to relay">>, W3)),
    %% A route back to this DGX, or one c does not serve.
    Loop = #{?M => [#{<<"to">> => <<"dgx-a">>, <<"card">> => id(Cards, a), <<"path">> => [<<"dgx-b">>],
                      <<"path_cards">> => [id(Cards, b)], <<"slots">> => 1, <<"rtt_ms">> => 5}]},
    [#{<<"why_not">> := W4}] =
        vllm_relay:routes_in(<<"dgx-a">>, OwnA, [{<<"dgx-b">>, sched(Cards, b, Loop), 10}], Lookup, opts(Ctx, Cards, a, 2)),
    ?assert(lists:member(<<"loops back here">>, W4)).

%% hops 3, chain a - b - c - d (d is c's partner; "d" is played by a's
%% certificate under another name, so only names matter here): b learns
%% c's route to d and passes it on to a with path [b, c], never to c.
chain_case(Ctx) ->
    {Cards, Lookup} = cards(Ctx, #{a => #{send => [?M]}, b => #{relay => true}, c => #{relay => true, serve => [?M]}}),
    DRoute = #{<<"to">> => <<"dgx-d">>, <<"card">> => id(Cards, c), <<"path">> => [<<"dgx-c">>],
               <<"path_cards">> => [id(Cards, c)], <<"slots">> => 1, <<"rtt_ms">> => 7},
    Views = [{<<"dgx-a">>, sched(Cards, a, #{}), 10}, {<<"dgx-c">>, sched(Cards, c, #{?M => [DRoute]}), 20}],
    Out = vllm_relay:routes_out(<<"dgx-b">>, <<"dgx-a">>, Views, Lookup, opts(Ctx, Cards, b, 3)),
    Paths = [{maps:get(<<"to">>, R), maps:get(<<"path">>, R), maps:get(<<"rtt_ms">>, R)} || R <- maps:get(?M, Out)],
    ?assertEqual([{<<"dgx-c">>, [<<"dgx-b">>], 20}, {<<"dgx-d">>, [<<"dgx-b">>, <<"dgx-c">>], 27}], Paths),
    %% At hops 2, the learned route is not passed on.
    ?assertEqual([<<"dgx-c">>], [maps:get(<<"to">>, R) || R <- maps:get(?M, vllm_relay:routes_out(
                                    <<"dgx-b">>, <<"dgx-a">>, Views, Lookup, opts(Ctx, Cards, b, 2)))]),
    %% Never back to c, whose route it was.
    ?assertEqual(#{}, vllm_relay:routes_out(<<"dgx-b">>, <<"dgx-c">>, Views, Lookup, opts(Ctx, Cards, b, 3))).

listing_case(Ctx) ->
    Plain = card(Ctx, c, #{serve => [?M]}),
    {ok, I0} = vllm_relay:check_card(Plain, ?NOW),
    ?assertEqual(undefined, maps:get(listing, I0)),
    ?assertEqual(nomatch, binary:match(vllm_relay:card_message(Plain), <<"|L:">>)),   % as before
    L = listing(Ctx, c, c, <<"owner@lab-c.example, +359 2 000">>),
    Listed = resign(Ctx, c, Plain#{<<"listing">> => L}),
    {ok, I1} = vllm_relay:check_card(Listed, ?NOW),
    ?assertMatch(#{contact := <<"owner@lab-c.example, +359 2 000">>, region := <<"Sofia">>}, maps:get(listing, I1)),
    ?assertEqual(bad_listing_signature,
                 element(2, vllm_relay:check_card(resign(Ctx, c, Plain#{<<"listing">> => L#{<<"contact">> => <<"x@y">>}}), ?NOW))),
    ?assertEqual(bad_listing_signature,
                 element(2, vllm_relay:check_card(resign(Ctx, c, Plain#{<<"listing">> => listing(Ctx, c, a, <<"x">>)}), ?NOW))),
    ?assertEqual(listing_without_owner,
                 element(2, vllm_relay:check_card(resign(Ctx, c, (card(Ctx, c, #{owner => none}))#{<<"listing">> => L}), ?NOW))),
    %% The node signature covers it: a listing put into a card afterwards fails.
    ?assertEqual(bad_node_signature, element(2, vllm_relay:check_card(Plain#{<<"listing">> => L}, ?NOW))).

listing(Ctx, N, By, Contact) ->
    L = #{<<"node">> => nname(N), <<"cert_sha256">> => fp(Ctx, N), <<"contact">> => Contact,
          <<"region">> => <<"Sofia">>, <<"at">> => <<"2026-11-21T10:00:00Z">>},
    L#{<<"owner_sig">> => sign(Ctx, maps:get(owner_key, nd(Ctx, By)), vllm_relay:listing_message(L))}.

%% ── Fixtures ────────────────────────────────────────────────────────────────

setup() ->
    Dir = "/tmp/vllm_relay_test_" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    #{dir => Dir, nodes => maps:from_list([{N, make_node(Dir, N)} || N <- [a, b, c]])}.

cleanup(#{dir := Dir}) -> os:cmd("rm -rf " ++ Dir).

make_node(Dir, N) ->
    Base = filename:join(Dir, atom_to_list(N)),
    Cert = Base ++ ".crt", Key = Base ++ ".key", OKey = Base ++ ".owner.key", OPub = Base ++ ".owner.pub",
    _ = os:cmd("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650"
               " -subj /CN=dgx-" ++ atom_to_list(N) ++ " -keyout " ++ Key ++ " -out " ++ Cert ++ " 2>/dev/null"),
    _ = os:cmd("openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out " ++ OKey ++ " 2>/dev/null"),
    _ = os:cmd("openssl pkey -in " ++ OKey ++ " -pubout -out " ++ OPub ++ " 2>/dev/null"),
    {ok, Pem} = file:read_file(Cert),
    {ok, #{der := Der}} = vllm_federation_tls:load_pin(Cert),
    {ok, KPem} = file:read_file(Key),
    [Entry] = public_key:pem_decode(KPem),
    #{cert => Cert, key => Key, pem => Pem, der => Der, node_key => public_key:pem_entry_decode(Entry),
      owner_key => OKey, owner_pub => OPub}.

nname(N) -> <<"dgx-", (atom_to_binary(N))/binary>>.
nd(#{nodes := Ns}, N) -> maps:get(N, Ns).
pem(Ctx, N) -> maps:get(pem, nd(Ctx, N)).
fp(Ctx, N) -> vllm_federation_tls:fingerprint(maps:get(der, nd(Ctx, N))).

sign(#{dir := Dir}, KeyFile, Msg) ->
    F = filename:join(Dir, "msg-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:write_file(F, Msg),
    list_to_binary(os:cmd("openssl dgst -sha256 -sign " ++ KeyFile ++ " " ++ F ++ " | base64 -w0")).

binding(Ctx, N) ->
    #{owner_pub := OPub, owner_key := OKey, key := Key} = nd(Ctx, N),
    {ok, Pub} = file:read_file(OPub),
    [{_, SpkiDer, _}] = public_key:pem_decode(Pub),
    OSha = binary:encode_hex(crypto:hash(sha256, SpkiDer), lowercase),
    Name = <<"Owner ", (atom_to_binary(N))/binary>>,
    Msg = iolist_to_binary([<<"fvllmp-owner|">>, nname(N), $|, Name, $|, OSha]),
    #{<<"fvllmp_owner">> => 1, <<"node">> => nname(N), <<"owner">> => Name, <<"owner_pub">> => Pub,
      <<"owner_sha256">> => OSha, <<"owner_signature">> => sign(Ctx, OKey, Msg),
      <<"node_signature">> => sign(Ctx, Key, Msg)}.

rec(Ctx, N, H) ->
    At = <<"2026-11-01T12:00:00Z">>, C = fp(Ctx, N),
    Msg = iolist_to_binary([<<"fvllmp-charter-accept|">>, H, $|, nname(N), $|, At, $|, C, $|, <<"test owner">>]),
    #{<<"charter_hash">> => H, <<"charter_version">> => 1, <<"node">> => nname(N), <<"cert_sha256">> => C,
      <<"accepted_at">> => At, <<"accepted_by">> => <<"test owner">>,
      <<"signature">> => sign(Ctx, maps:get(key, nd(Ctx, N)), Msg)}.

consent(Ctx, N, O) ->
    C = #{<<"node">> => nname(N), <<"cert_sha256">> => fp(Ctx, N), <<"send">> => maps:get(send, O, []),
          <<"relay">> => maps:get(relay, O, false), <<"serve">> => maps:get(serve, O, []),
          <<"at">> => <<"2026-11-21T10:00:00Z">>},
    By = maps:get(consent_by, O, N),
    C#{<<"owner_sig">> => sign(Ctx, maps:get(owner_key, nd(Ctx, By)), vllm_relay:consent_message(C))}.

%% card(Ctx, N, Opts): node N's card, made as own_card/0 makes it.
card(Ctx, N, O) ->
    {Owner, Consent} = case maps:get(owner, O, yes) of
                           none -> {null, null};
                           yes -> {binding(Ctx, N), consent(Ctx, N, O)}
                       end,
    vllm_relay:build_card(#{node => nname(N), cert_pem => pem(Ctx, N), key => maps:get(node_key, nd(Ctx, N)),
                            owner => Owner, consent => Consent, charter => [rec(Ctx, N, ?H1)], now => ?NOW - 60}).

%% The node signature again, after a test changed a card.
resign(Ctx, N, C) ->
    C#{<<"node_sig">> => base64:encode(public_key:sign(vllm_relay:card_message(C), sha256,
                                                       maps:get(node_key, nd(Ctx, N))))}.

cards(Ctx, Consents) ->
    Cards = maps:from_list([{N, card(Ctx, N, maps:get(N, Consents, #{}))} || N <- [a, b, c]]),
    Infos = maps:from_list([begin {ok, I} = vllm_relay:check_card(C, ?NOW), {maps:get(id, I), I} end
                            || C <- maps:values(Cards)]),
    {Cards, fun(Id) -> maps:get(Id, Infos, undefined) end}.

id(Cards, N) -> {ok, #{id := I}} = vllm_relay:check_card(maps:get(N, Cards), ?NOW), I.

sched(Cards, N, Routes) -> sched(Cards, N, Routes, 0).
sched(Cards, N, Routes, Free) ->
    #{<<"relay">> => #{<<"card">> => id(Cards, N), <<"routes">> => Routes},
      <<"federation">> => #{<<"models">> => #{?M => #{<<"available">> => Free}}}}.

opts(Ctx, Cards, Self, Hops) ->
    #{hops => Hops, per_model => 8, own_id => id(Cards, Self),
      pins => fun(P) -> [fp(Ctx, N) || N <- [a, b, c], nname(N) =:= P] end}.
