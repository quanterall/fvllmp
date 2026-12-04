%%% vllm_charter_accept — which charter version each owner accepted, signed
%%% (docs/CHARTER-PLAN.md, sections 3 and 4; the charter: docs/charter/).
%%%
%%% Why: every owner must accept the federation's charter before their DGX
%%% takes part, and two DGXs exchange work only under the same version. No
%%% authority keeps track of that: the charter's identity is its hash, and
%%% each owner signs the hash with their DGX's own TLS key, the one behind
%%% the certificate its partners pinned. So any partner can check who
%%% accepted what, with nothing but what it already trusts.
%%%
%%% An acceptance record (maintenance/federation.sh charter accept writes
%%% it to federation/charter/accepted/<hash>.json):
%%%
%%%   {"charter_hash", "charter_version", "node", "cert_sha256",
%%%    "accepted_at", "accepted_by", "signature"}
%%%
%%% signature: ECDSA-SHA256 (DER, base64) by the node's key over
%%%   "fvllmp-charter-accept|<hash>|<node>|<accepted_at>|<cert_sha256>|<accepted_by>"
%%%
%%% This DGX publishes its records in /scheduler ("charter"), and sends them
%%% with every request it forwards (x-fed-charter-acceptance), so a member
%%% that only borrows, and is never polled, can be checked too.
%%%
%%% owner_signature (since the owner key, 2026-11-20): the owner's own key
%%% over "fvllmp-charter-owner|<hash>|<node>|<accepted_at>|<accepted_by>"
%%% (owner_message/1; not the certificate: the owner binding ties owner and
%%% node, and a key change keeps it valid). A partner's record counts only if
%%% an owner signature it carries checks against the owner key pinned for it
%%% (tls/peers/<name>.owner.json); with charter_owner_required (federation.sh
%%% charter require-owner on), only records signed by the owner count.
%%%
%%% Required, always (the owners' decision, 2026-11-21: no owner takes part in
%%% the federation without signing the charter). No work to a peer, and none
%%% from a member, without a version both owners accepted and signed with
%%% their owner keys, verified against the certificate and the owner key
%%% pinned for that node; a DGX whose owner signed none takes part in
%%% nothing. Until then the switches charter_required and
%%% charter_owner_required could turn this off; they are ignored now.
-module(vllm_charter_accept).

-export([observe_peer/3, peer_events/5,
         load/0, own_records/0, own_hashes/0, required/0,
         verify_record/2, peer_hashes/2, peer_ok/2, common/1, owner_message/1, owner_required/0,
         counted/3, peer_records/2,
         outbound_headers/0, inbound_check/2, status/0, peer_status/2]).

-include_lib("public_key/include/public_key.hrl").

-define(PT, {?MODULE, own}).
-define(PT_INBOUND, {?MODULE, inbound}).

%% ── This DGX's own acceptances ──────────────────────────────────────────────

%% load() -> {ok, Count}: reads the accepted records and keeps those whose
%% signature this DGX's own certificate verifies (a record signed by
%% another key, or edited, is ignored and logged).
-spec load() -> {ok, non_neg_integer()}.
load() ->
    Dir = accepted_dir(),
    Files = filelib:wildcard(filename:join(Dir, "*.json")),
    Cert = own_cert_der(),
    Valid = lists:filtermap(
              fun(F) ->
                      case read_record(F) of
                          {ok, R} when Cert =/= undefined ->
                              case verify_record(R, Cert) of
                                  {ok, _} -> {true, R};
                                  {error, Why} ->
                                      logger:error("vllm_charter_accept: ~s not accepted (~p)", [F, Why]),
                                      false
                              end;
                          {ok, _} ->
                              logger:error("vllm_charter_accept: no node certificate to verify ~s", [F]),
                              false;
                          {error, Why} ->
                              logger:error("vllm_charter_accept: cannot read ~s (~p)", [F, Why]),
                              false
                      end
              end, Files),
    persistent_term:put(?PT, Valid),
    persistent_term:put(?PT_INBOUND, #{}),
    logger:notice("vllm_charter_accept: ~b accepted charter version(s); required: ~p",
                  [length(Valid), required()]),
    {ok, length(Valid)}.

-spec own_records() -> [map()].
own_records() -> persistent_term:get(?PT, []).

-spec own_hashes() -> [binary()].
own_hashes() -> [H || #{<<"charter_hash">> := H} <- own_records()].

-spec required() -> boolean().
-ifdef(TEST).
%% Tests of other parts may run without a charter; on by default here too.
required() -> vllm_config:get(charter_required, true) =:= true.
-else.
required() -> true.
-endif.

-spec owner_required() -> boolean().
-ifdef(TEST).
owner_required() -> vllm_config:get(charter_owner_required, true) =:= true.
-else.
owner_required() -> true.
-endif.

%% What the owner's key signs when accepting a version.
owner_message(#{<<"charter_hash">> := H, <<"node">> := N, <<"accepted_at">> := At, <<"accepted_by">> := By}) ->
    iolist_to_binary([<<"fvllmp-charter-owner|">>, H, $|, N, $|, At, $|, By]).

%% counted(Record, CertDer, OwnerKey | undefined) -> {Hash, OwnerSigned} | none
%% The node's signature must check; an owner signature, when the record has
%% one and the owner key is pinned, must check too; with owner_required, it
%% must be there.
counted(R, CertDer, OwnerKey) ->
    case verify_record(R, CertDer) of
        {ok, H} ->
            Signed = case {maps:get(<<"owner_signature">>, R, undefined), OwnerKey} of
                         {OS, K} when is_binary(OS), K =/= undefined ->
                             try public_key:verify(owner_message(R), sha256, base64:decode(OS), K) of
                                 true -> true;
                                 false -> bad
                             catch _:_ -> bad
                             end;
                         _ -> false
                     end,
            case Signed of
                bad -> none;
                false -> case owner_required() of true -> none; false -> {H, false} end;
                true -> {H, true}
            end;
        _ -> none
    end.

%% ── Verification ────────────────────────────────────────────────────────────

%% verify_record(Record, CertDer) -> {ok, Hash} | {error, Why}: the record
%% was signed by the key of this certificate, and names it.
-spec verify_record(map(), binary()) -> {ok, binary()} | {error, term()}.
verify_record(#{<<"charter_hash">> := H, <<"node">> := N, <<"accepted_at">> := At,
                <<"cert_sha256">> := C, <<"accepted_by">> := By, <<"signature">> := Sig64} = _R, CertDer)
  when is_binary(H), is_binary(N), is_binary(At), is_binary(C), is_binary(By), is_binary(Sig64) ->
    case vllm_federation_tls:fingerprint(CertDer) of
        C ->
            Msg = iolist_to_binary([<<"fvllmp-charter-accept|">>, H, $|, N, $|, At, $|, C, $|, By]),
            try public_key:verify(Msg, sha256, base64:decode(Sig64), public_key_of(CertDer)) of
                true  -> {ok, H};
                false -> {error, bad_signature}
            catch
                _:_ -> {error, bad_signature}
            end;
        _ ->
            {error, other_certificate}
    end;
verify_record(_R, _CertDer) ->
    {error, malformed}.

%% peer_hashes(SchedulerAnswer, PinDer) -> the versions a peer accepted,
%% as far as its pinned certificate verifies them.
-spec peer_hashes(map(), binary() | undefined) -> [binary()].
peer_hashes(_Sched, undefined) ->
    [];
peer_hashes(Sched, [_ | _] = PinDers) when is_map(Sched) ->
    %% A key change under way: a record signed with either certificate.
    lists:usort(lists:append([peer_hashes(Sched, D) || D <- PinDers]));
peer_hashes(Sched, PinDer) when is_map(Sched), is_binary(PinDer) ->
    lists:usort([H || {H, _} <- peer_records(Sched, PinDer)]);
peer_hashes(_, _) ->
    [].

%% peer_records(SchedulerAnswer, PinDer | [PinDer]) -> [{Hash, OwnerSigned}]:
%% the records that count (counted/3), the owner key found by the pin.
peer_records(_Sched, undefined) ->
    [];
peer_records(Sched, [_ | _] = PinDers) ->
    lists:usort(lists:append([peer_records(Sched, D) || D <- PinDers]));
peer_records(Sched, PinDer) when is_map(Sched), is_binary(PinDer) ->
    Records = case Sched of
                  #{<<"charter">> := #{<<"accepted">> := L}} when is_list(L) -> L;
                  _ -> []
              end,
    OKey = owner_key_for(PinDer),
    lists:usort([C || R <- Records, is_map(R), C <- [counted(R, PinDer, OKey)], C =/= none]);
peer_records(_, _) ->
    [].

-spec common([binary()]) -> [binary()].
common(PeerHashes) ->
    [H || H <- own_hashes(), lists:member(H, PeerHashes)].

%% peer_ok(SchedulerAnswer, Parsed) -> may work go to this peer?
-spec peer_ok(map(), map() | undefined) -> boolean().
peer_ok(Sched, Parsed) ->
    case required() of
        false -> true;
        true  -> common(peer_hashes(Sched, pin_ders(Parsed))) =/= []
    end.

%% ── Requests between DGXs ───────────────────────────────────────────────────

%% The headers every forwarded request carries: this DGX's accepted
%% versions and their signed records.
-spec outbound_headers() -> [{binary(), binary()}].
outbound_headers() ->
    case own_records() of
        [] -> [];
        Records ->
            [{<<"x-fed-charter">>, iolist_to_binary(lists:join(<<",">>, own_hashes()))},
             {<<"x-fed-charter-acceptance">>, base64:encode(jiffy:encode(Records))}]
    end.

%% inbound_check(Member, Headers) -> ok | {error, Why}: may this member's
%% request run here? Verified against tls/peers/<Member>.crt, the
%% certificate this owner trusted for it; a verified record is cached.
-spec inbound_check(binary() | atom(), map()) -> ok | {error, atom()}.
inbound_check(Member, Headers) ->
    case required() of
        false -> ok;
        true when not is_binary(Member) -> {error, charter_unverifiable};
        true ->
            case own_hashes() of
                [] -> {error, charter_not_accepted_here};
                _ ->
                    Records = case maps:get(<<"x-fed-charter-acceptance">>, Headers, undefined) of
                                  undefined -> [];
                                  B64 -> try jiffy:decode(base64:decode(B64), [return_maps]) of
                                             L when is_list(L) -> L;
                                             _ -> []
                                         catch _:_ -> []
                                         end
                              end,
                    case [H || R <- Records, is_map(R), H <- [inbound_verified(Member, R)], H =/= none] of
                        [] -> {error, charter_mismatch};
                        Hs -> case common(Hs) of
                                  [] -> {error, charter_mismatch};
                                  _ -> ok
                              end
                    end
            end
    end.

inbound_verified(Member, #{<<"signature">> := Sig} = R) when is_binary(Sig) ->
    Cache = persistent_term:get(?PT_INBOUND, #{}),
    Key = {Member, Sig, maps:get(<<"owner_signature">>, R, none), owner_required()},
    case maps:find(Key, Cache) of
        {ok, H} -> H;
        error ->
            case member_cert(Member) of
                undefined -> none;
                Der ->
                    case counted(R, Der, owner_key(Member)) of
                        {H, _} ->
                            persistent_term:put(?PT_INBOUND, Cache#{Key => H}),
                            H;
                        none -> none
                    end
            end
    end;
inbound_verified(_, _) ->
    none.

%% ── Status, for /scheduler and /federation ──────────────────────────────────

-spec status() -> map().
status() ->
    #{<<"accepted">> => own_records(),
      <<"required">> => required()}.

%% peer_status(SchedulerAnswer, Parsed) -> what a peer accepted, verified,
%% and what both have in common.
-spec peer_status(map(), map() | undefined) -> map().
peer_status(Sched, Parsed) ->
    Verified = peer_hashes(Sched, pin_ders(Parsed)),
    Common = common(Verified),
    #{<<"verified">> => Verified,
      %% Of those, the ones its owner signed with the owner key pinned here.
      <<"owner_signed">> => lists:usort([H || {H, true} <- peer_records(Sched, pin_ders(Parsed))]),
      <<"common">>   => Common,
      <<"ok">>       => (not required()) orelse Common =/= []}.

%% ── Watching peers' charters (transparency) ──────────────────────────────────
%% observe_peer(Name, SchedulerAnswer, Parsed): after each poll of a peer
%% (vllm_federation). When the versions it accepted (verified with its pinned
%% certificate) change, this DGX raises an alert naming what changed. Alerts
%% of this DGX reach its partners too, so the change is seen beyond it. (No
%% version in common at all is vllm_federation_alerts' charter_mismatch.)
-spec observe_peer(binary(), map() | undefined, map() | undefined) -> ok.
observe_peer(Name, Sched, Parsed) when is_map(Sched) ->
    catch ets:new(vllm_charter_peers, [named_table, public, set]),
    Verified = peer_hashes(Sched, pin_ders(Parsed)),
    Common = common(Verified),
    Prev = case catch ets:lookup(vllm_charter_peers, Name) of
               [{_, V, C}] -> {V, C};
               _ -> none
           end,
    catch ets:insert(vllm_charter_peers, {Name, Verified, Common}),
    case peer_events(Name, Prev, Verified, Common, required()) of
        [] -> ok;
        Events -> _ = spawn(fun() -> [catch vllm_federation_alerts:raise_local(E) || E <- Events] end), ok
    end;
observe_peer(_, _, _) ->
    ok.

%% peer_events(Name, Previous | none, Verified, Common, Required) -> [Event]
-spec peer_events(binary(), none | {[binary()], [binary()]}, [binary()], [binary()], boolean()) -> [map()].
peer_events(_Name, none, _V, _C, _Req) ->
    [];                                   % first sight since this DGX started
peer_events(Name, {PrevV, _PrevC}, V, _C, _Req) ->
    Short = fun(Hs) -> iolist_to_binary(lists:join(<<", ">>, [binary:part(H, 0, min(12, byte_size(H))) || H <- Hs])) end,
    Changed = case {V -- PrevV, PrevV -- V} of
                  {[], []} -> [];
                  {Added, Dropped} ->
                      Txt = iolist_to_binary([Name, <<"'s accepted charter versions changed:">>,
                                              [[<<" accepted ">>, Short(Added)] || Added =/= []],
                                              [[<<" no longer ">>, Short(Dropped)] || Dropped =/= []]]),
                      [#{<<"type">> => <<"charter">>, <<"severity">> => <<"warning">>, <<"text">> => Txt,
                         <<"key">> => <<"charter-change:", Name/binary, ":", (Short(lists:sort(V)))/binary>>,
                         <<"state">> => <<"open">>}]
              end,
    %% No version in common at all is vllm_federation_alerts' charter_mismatch.
    Changed.

%% ── Internal ────────────────────────────────────────────────────────────────

federation_dir() ->
    filename:dirname(vllm_config:get(federation_peers_file, "/app/federation/peers.config")).

accepted_dir() ->
    vllm_config:get(charter_accepted_dir, filename:join([federation_dir(), "charter", "accepted"])).

read_record(File) ->
    case file:read_file(File) of
        {ok, Bin} ->
            try jiffy:decode(Bin, [return_maps]) of
                M when is_map(M) -> {ok, M};
                _ -> {error, not_an_object}
            catch _:_ -> {error, bad_json}
            end;
        Err -> Err
    end.

own_cert_der() ->
    case [F || {certfile, F} <- vllm_federation_tls:own_cert()] of
        [File] -> cert_der(File);
        _ -> undefined
    end.

member_cert(Member) ->
    cert_der(filename:join([federation_dir(), "tls", "peers", <<Member/binary, ".crt">>])).

cert_der(File) ->
    case vllm_federation_tls:load_pin(File) of
        {ok, #{der := Der}} -> Der;
        _ -> undefined
    end.

%% The owner key pinned for a DGX (join.sh, owner.sh pin): its binding's
%% owner_pub, in tls/peers/<name>.owner.json.
owner_key(Member) when is_binary(Member) ->
    case read_record(filename:join([federation_dir(), "tls", "peers", <<Member/binary, ".owner.json">>])) of
        {ok, #{<<"owner_pub">> := Pem}} ->
            try [E] = public_key:pem_decode(Pem), public_key:pem_entry_decode(E)
            catch _:_ -> undefined
            end;
        _ -> undefined
    end;
owner_key(_) -> undefined.

%% The owner key of the DGX whose pinned certificate (or next one) is Der.
owner_key_for(Der) ->
    Dir = filename:join([federation_dir(), "tls", "peers"]),
    Names = [filename:basename(F, ".owner.json") || F <- filelib:wildcard(filename:join(Dir, "*.owner.json"))],
    case [N || N <- Names, D <- [cert_der(filename:join(Dir, N ++ ".crt")), cert_der(filename:join(Dir, N ++ ".next.crt"))],
               D =:= Der] of
        [N | _] -> owner_key(list_to_binary(N));
        [] -> undefined
    end.

pin_ders(#{pin := #{der := Der, next := #{der := Next}}}) -> [Der, Next];
pin_ders(#{pin := #{der := Der}}) -> [Der];
pin_ders(_) -> undefined.

public_key_of(CertDer) ->
    #'OTPCertificate'{tbsCertificate = Tbs} = public_key:pkix_decode_cert(CertDer, otp),
    #'OTPSubjectPublicKeyInfo'{algorithm = #'PublicKeyAlgorithm'{parameters = Params},
                               subjectPublicKey = Point} = Tbs#'OTPTBSCertificate'.subjectPublicKeyInfo,
    {Point, Params}.
