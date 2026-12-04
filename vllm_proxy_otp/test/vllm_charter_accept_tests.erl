-module(vllm_charter_accept_tests).
-include_lib("eunit/include/eunit.hrl").

%% Records signed the way maintenance/federation.sh charter accept signs
%% them (openssl dgst -sha256 -sign, base64), verified by the module.

-define(H1, <<"1111111111111111111111111111111111111111111111111111111111111111">>).
-define(H2, <<"2222222222222222222222222222222222222222222222222222222222222222">>).

charter_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Ctx) -> [
        {"a record signed with the node key verifies with its certificate",
         ?_assertEqual({ok, ?H1}, vllm_charter_accept:verify_record(rec(Ctx, a, ?H1), der(Ctx, a)))},
        {"another node's certificate does not verify it",
         ?_assertEqual({error, other_certificate}, vllm_charter_accept:verify_record(rec(Ctx, a, ?H1), der(Ctx, b)))},
        {"an edited record does not verify",
         ?_assertEqual({error, bad_signature},
                       vllm_charter_accept:verify_record((rec(Ctx, a, ?H1))#{<<"charter_hash">> => ?H2}, der(Ctx, a)))},
        {"a record naming a certificate it was not signed by does not verify",
         ?_assertEqual({error, bad_signature},
                       vllm_charter_accept:verify_record((rec(Ctx, b, ?H1))#{<<"cert_sha256">> => fp(Ctx, a)}, der(Ctx, a)))},
        {"the owner's name is signed too",
         ?_assertEqual({error, bad_signature},
                       vllm_charter_accept:verify_record((rec(Ctx, a, ?H1))#{<<"accepted_by">> => <<"someone else">>}, der(Ctx, a)))},
        {"a malformed record", ?_assertEqual({error, malformed}, vllm_charter_accept:verify_record(#{}, der(Ctx, a)))},
        {"load keeps only this node's valid records", fun() -> load_case(Ctx) end},
        {"peer versions: verified with the pin, common with ours", fun() -> peer_case(Ctx) end},
        {"not required: nothing refused", fun() -> not_required_case(Ctx) end},
        {"required: same version or no work, both ways", fun() -> required_case(Ctx) end},
        {"by default: required, with the owner's signature", fun() -> default_required_case(Ctx) end}
    ] end}.

load_case(_Ctx) ->
    {ok, 1} = vllm_charter_accept:load(),
    ?assertEqual([?H1], vllm_charter_accept:own_hashes()).

peer_case(Ctx) ->
    {ok, _} = vllm_charter_accept:load(),
    Sched = #{<<"charter">> => #{<<"accepted">> => [rec(Ctx, b, ?H1), rec(Ctx, b, ?H2), rec(Ctx, c, ?H1)]}},
    Parsed = #{pin => #{der => der(Ctx, b)}},
    %% c's record is not signed by b's pinned key: ignored.
    ?assertEqual([?H1, ?H2], vllm_charter_accept:peer_hashes(Sched, der(Ctx, b))),
    ?assertMatch(#{<<"verified">> := [?H1, ?H2], <<"common">> := [?H1]},
                 vllm_charter_accept:peer_status(Sched, Parsed)),
    ?assertEqual([], vllm_charter_accept:peer_hashes(Sched, undefined)).

not_required_case(_Ctx) ->
    application:set_env(vllm_proxy, charter_required, false),
    {ok, _} = vllm_charter_accept:load(),
    ?assert(vllm_charter_accept:peer_ok(#{}, undefined)),
    ?assertEqual(ok, vllm_charter_accept:inbound_check(<<"dgx-b">>, #{})).

required_case(Ctx) ->
    application:set_env(vllm_proxy, charter_required, true),
    try
        {ok, _} = vllm_charter_accept:load(),
        Pb = #{pin => #{der => der(Ctx, b)}},
        Same = #{<<"charter">> => #{<<"accepted">> => [rec(Ctx, b, ?H1)]}},
        Other = #{<<"charter">> => #{<<"accepted">> => [rec(Ctx, b, ?H2)]}},
        %% Outbound: only a peer that accepted a version we accepted.
        ?assert(vllm_charter_accept:peer_ok(Same, Pb)),
        ?assertNot(vllm_charter_accept:peer_ok(Other, Pb)),
        ?assertNot(vllm_charter_accept:peer_ok(#{}, Pb)),
        ?assertNot(vllm_charter_accept:peer_ok(Same, undefined)),   % no pin: cannot verify
        %% Inbound: the member's records in the header, verified with
        %% tls/peers/<member>.crt.
        Hdr = fun(Recs) -> #{<<"x-fed-charter-acceptance">> => base64:encode(jiffy:encode(Recs))} end,
        ?assertEqual(ok, vllm_charter_accept:inbound_check(<<"dgx-b">>, Hdr([rec(Ctx, b, ?H1)]))),
        ?assertEqual({error, charter_mismatch}, vllm_charter_accept:inbound_check(<<"dgx-b">>, Hdr([rec(Ctx, b, ?H2)]))),
        ?assertEqual({error, charter_mismatch}, vllm_charter_accept:inbound_check(<<"dgx-b">>, Hdr([rec(Ctx, c, ?H1)]))),
        ?assertEqual({error, charter_mismatch}, vllm_charter_accept:inbound_check(<<"dgx-b">>, #{})),
        ?assertEqual({error, charter_mismatch},
                     vllm_charter_accept:inbound_check(<<"dgx-b">>, #{<<"x-fed-charter-acceptance">> => <<"%%%">>})),
        ?assertEqual({error, charter_unverifiable}, vllm_charter_accept:inbound_check(shared, Hdr([rec(Ctx, b, ?H1)]))),
        %% Our own outbound headers carry our record, which a partner
        %% holding our certificate accepts.
        [{<<"x-fed-charter">>, ?H1}, {<<"x-fed-charter-acceptance">>, B64}] = vllm_charter_accept:outbound_headers(),
        [Own] = jiffy:decode(base64:decode(B64), [return_maps]),
        ?assertEqual({ok, ?H1}, vllm_charter_accept:verify_record(Own, der(Ctx, a))),
        %% Nothing accepted here: nothing comes in.
        ok = file:delete(filename:join([maps:get(dir, Ctx), "charter", "accepted", "h1.json"])),
        {ok, 0} = vllm_charter_accept:load(),
        ?assertEqual({error, charter_not_accepted_here},
                     vllm_charter_accept:inbound_check(<<"dgx-b">>, Hdr([rec(Ctx, b, ?H1)]))),
        ?assertNot(vllm_charter_accept:peer_ok(Same, Pb)),
        write_own(Ctx)
    after
        application:unset_env(vllm_proxy, charter_required)
    end.

%% Without a test's switch, the charter is required (2026-11-21: always, outside tests).
default_required_case(_Ctx) ->
    application:unset_env(vllm_proxy, charter_required),
    application:unset_env(vllm_proxy, charter_owner_required),
    try
        ?assert(vllm_charter_accept:required()),
        ?assert(vllm_charter_accept:owner_required()),
        ?assertNot(vllm_charter_accept:peer_ok(#{}, undefined))
    after
        application:set_env(vllm_proxy, charter_owner_required, false)
    end.

%% ── fixture ─────────────────────────────────────────────────────────────────

setup() ->
    Dir = "/tmp/vllm_charter_test_" ++ integer_to_list(erlang:unique_integer([positive])),
    Peers = filename:join([Dir, "tls", "peers"]),
    Acc = filename:join([Dir, "charter", "accepted"]),
    ok = filelib:ensure_dir(filename:join(Peers, "x")),
    ok = filelib:ensure_dir(filename:join(Acc, "x")),
    Nodes = maps:from_list([{N, make_node(Dir, N)} || N <- [a, b, c]]),
    %% This DGX is "a"; b is a trusted member (its certificate in tls/peers).
    {ok, _} = file:copy(maps:get(cert, maps:get(b, Nodes)), filename:join(Peers, "dgx-b.crt")),
    application:set_env(vllm_proxy, federation_peers_file, filename:join(Dir, "peers.config")),
    application:set_env(vllm_proxy, federation_tls_cert, maps:get(cert, maps:get(a, Nodes))),
    application:set_env(vllm_proxy, federation_tls_key, maps:get(key, maps:get(a, Nodes))),
    Ctx = #{dir => Dir, nodes => Nodes},
    %% The node signatures are tested here; the owners' in vllm_charter_owner_tests.
    application:set_env(vllm_proxy, charter_owner_required, false),
    %% Two records in this DGX's accepted/: its own, and one signed by b
    %% (which load/0 must ignore).
    write_own(Ctx),
    ok = file:write_file(filename:join(Acc, "foreign.json"), jiffy:encode(rec(Ctx, b, ?H2))),
    Ctx.

write_own(Ctx) ->
    ok = file:write_file(filename:join([maps:get(dir, Ctx), "charter", "accepted", "h1.json"]),
                         jiffy:encode(rec(Ctx, a, ?H1))).

cleanup(#{dir := Dir}) ->
    [application:unset_env(vllm_proxy, K) || K <- [federation_peers_file, federation_tls_cert,
                                                  federation_tls_key, charter_required, charter_owner_required]],
    os:cmd("rm -rf " ++ Dir).

make_node(Dir, N) ->
    Base = filename:join(Dir, atom_to_list(N)),
    Cert = Base ++ ".crt", Key = Base ++ ".key",
    _ = os:cmd("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650"
               " -subj /CN=dgx-" ++ atom_to_list(N) ++ " -keyout " ++ Key ++ " -out " ++ Cert ++ " 2>/dev/null"),
    {ok, #{der := Der}} = vllm_federation_tls:load_pin(Cert),
    #{cert => Cert, key => Key, der => Der}.

der(#{nodes := Ns}, N) -> maps:get(der, maps:get(N, Ns)).
fp(Ctx, N) -> vllm_federation_tls:fingerprint(der(Ctx, N)).

%% A record for hash H, signed by node N's key with openssl, as the script does.
rec(#{nodes := Ns, dir := Dir} = Ctx, N, H) ->
    Node = <<"dgx-", (atom_to_binary(N))/binary>>,
    At = <<"2026-11-01T12:00:00Z">>,
    C = fp(Ctx, N),
    Msg = iolist_to_binary([<<"fvllmp-charter-accept|">>, H, $|, Node, $|, At, $|, C, $|, <<"test owner">>]),
    MsgFile = filename:join(Dir, "msg-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:write_file(MsgFile, Msg),
    Sig = os:cmd("openssl dgst -sha256 -sign " ++ maps:get(key, maps:get(N, Ns)) ++ " " ++ MsgFile ++ " | base64 -w0"),
    #{<<"charter_hash">> => H, <<"charter_version">> => 1, <<"node">> => Node,
      <<"cert_sha256">> => C, <<"accepted_at">> => At, <<"accepted_by">> => <<"test owner">>,
      <<"signature">> => list_to_binary(Sig)}.

%% Transparency: what a change in a peer's accepted charter versions raises.
peer_events_test_() ->
    V1 = binary:copy(<<"a">>, 64), V2 = binary:copy(<<"b">>, 64), Mine = [V1],
    Ev = fun(Prev, V, Req) -> vllm_charter_accept:peer_events(<<"dgx-b">>, Prev, V, [H || H <- V, lists:member(H, Mine)], Req) end,
    Types = fun(Es) -> [{maps:get(<<"severity">>, E), maps:get(<<"state">>, E)} || E <- Es] end,
    [{"first sight: nothing", ?_assertEqual([], Ev(none, [V1], true))},
     {"no change: nothing", ?_assertEqual([], Ev({[V1], [V1]}, [V1], true))},
     {"a new version accepted beside: a warning",
      ?_assertEqual([{<<"warning">>, <<"open">>}], Types(Ev({[V1], [V1]}, [V1, V2], true)))},
     {"the common version dropped: a warning (no common version is charter_mismatch's)",
      ?_assertEqual([{<<"warning">>, <<"open">>}], Types(Ev({[V1], [V1]}, [V2], true)))},
     {"a version retired: a warning",
      ?_assertEqual([{<<"warning">>, <<"open">>}], Types(Ev({[V1, V2], [V1]}, [V1], false)))},
     {"the text names the peer and the versions",
      ?_assertMatch([#{<<"text">> := <<"dgx-b's accepted charter versions changed: accepted bbbbbbbbbbbb no longer aaaaaaaaaaaa">>} | _],
                    Ev({[V1], [V1]}, [V2], true))}].
