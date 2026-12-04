%%% vllm_relay — relay cards and routes to DGXs this one never paired with
%%% (docs/RELAY-DESIGN.md, R1: shadow only; nothing decides on it yet).
%%%
%%% Why: to relay a request, the sender must know WHICH DGX it reaches and
%%% that DGX's owner, charter and consent, before sending anything; slot
%%% counts per hop (vllm_federation_reach) do not say that. So each DGX
%%% publishes a relay card about itself, and routes become a path vector.
%%%
%%% The card (own_card/0), in /scheduler under "relay":
%%%   node, cert (PEM), cert_sha256, owner (the owner binding, owner.json),
%%%   charter (the accepted records, as in /scheduler "charter"),
%%%   consent (the owner's, federation.sh relay consent; or null),
%%%   issued_at, expires_at (24 h), node_sig.
%%% node_sig signs card_message/1, which names everything else: the binding
%%% (by its owner_sha256), the charter versions, the consent (by its owner
%%% signature). Each of those checks on its own (check_card/2), so a relay
%%% can neither change a card nor put an old consent into a new one. The
%%% card's id is the SHA-256 of that message.
%%%
%%% Cards travel once: /scheduler names them by id, and the poll asks for
%%% the ones it lacks (?relay_cards=id,id; vllm_federation:poll_once).
%%%
%%% Routes (advert/2), only while this DGX's owner consented to relay: per
%%% model, {to, card, path, path_cards, slots, rtt_ms}, path being the DGXs
%%% between the receiver and `to`, nearest first, and path_cards their
%%% cards' ids (each relay's consent is checked by the receiver). A direct partner is listed only with a
%%% card that matches the certificate pinned for it; a learned route only
%%% while the path stays within federation_relay_hops - 1 relays (default 2
%%% hops: one relay). Split horizon: nothing about or through the caller.
%%%
%%% Discovery (design, open question 7; 2026-11-21): an owner may list this
%%% DGX for other owners to find (federation.sh relay list; the Owner page):
%%% a contact and a region, signed with the owner key, in its card
%%% ("listing"). Partners pass listed DGXs on in /scheduler ("directory":
%%% card ids and hops), up to federation_directory_hops (3). Nothing is
%%% trusted or paired by it: pairing stays the two owners' act (join.sh).
%%%
%%% view/0, for /federation and the dashboard: the partners' cards, and each
%%% route the partners offer here, with whether it could be used and why
%%% not (RELAY-DESIGN.md 4.3).
-module(vllm_relay).
-behaviour(gen_server).

-export([start_link/0, own_card/0, advert/2, observe/3, missing/1, view/0, card_of_node/1,
         best_route/1, blocked/0, task_route/1, task_destinations/0, next_hop/3, pick_next/4]).
-export([service_route/2, destinations/1]).
-export([verify/3, cert_key/1, learn_card/1, card_json_of_node/1, nodes_of_owner/1]).
-export([listing_message/1]).
-export([build_card/1, check_card/2, card_message/1, consent_message/1,
         routes_out/5, routes_in/5]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-include_lib("public_key/include/public_key.hrl").

-define(CARDS, vllm_relay_cards).        %% {Id, Card, Info}
-define(DIR, vllm_relay_directory).      %% {Id, Hops, Via}: listed DGXs heard of
-define(PT, {?MODULE, own}).             %% {Key, Card, Info, BuiltS}
-define(CARD_S, 86400).
-define(REBUILD_S, 3600).
-define(MAX_CARDS, 2000).
-define(MAX_ASK, 32).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    ets:new(?CARDS, [named_table, public, set, {read_concurrency, true}]),
    ets:new(?DIR, [named_table, public, set]),
    vllm_relay_forward:new_tables(),
    {ok, #{}}.

handle_call(_Msg, _From, S) -> {reply, ok, S}.
handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% ── This DGX's card ─────────────────────────────────────────────────────────

%% own_card() -> {Card, Info} | undefined (no certificate and key yet).
%% Rebuilt when its inputs change, and hourly (it expires after a day).
own_card() ->
    Key = inputs_key(),
    Now = erlang:system_time(second),
    case persistent_term:get(?PT, undefined) of
        {Key, Card, Info, Built} when Now - Built < ?REBUILD_S -> {Card, Info};
        _ ->
            case own_inputs() of
                undefined -> undefined;
                In ->
                    Card = build_card(In#{now => Now}),
                    case check_card(Card, Now) of
                        {ok, Info} ->
                            persistent_term:put(?PT, {Key, Card, Info, Now}),
                            {Card, Info};
                        {error, Why} ->
                            logger:warning("vllm_relay: this DGX's own card does not check: ~p", [Why]),
                            undefined
                    end
            end
    end.

own_inputs() ->
    case [F || {_, F} <- vllm_federation_tls:own_cert()] of
        [CertFile, _KeyFile] ->
            {ok, Pem} = file:read_file(CertFile),
            #{node => vllm_federation_ledger:self_name(),
              cert_pem => Pem,
              key => vllm_alert_crypto:own_key(),
              owner => read_json(file(federation_owner_file, "owner/owner.json")),
              consent => read_json(file(federation_relay_consent_file, "relay/consent.json")),
              listing => read_json(file(federation_relay_listing_file, "relay/listing.json")),
              charter => vllm_charter_accept:own_records()};
        _ ->
            undefined
    end.

%% What the card depends on: rebuilt at once when any of it changes.
inputs_key() ->
    Files = [file(federation_owner_file, "owner/owner.json"),
             file(federation_relay_consent_file, "relay/consent.json"),
             file(federation_relay_listing_file, "relay/listing.json")
             | [F || {_, F} <- vllm_federation_tls:own_cert()]],
    {[filelib:last_modified(F) || F <- Files], vllm_charter_accept:own_hashes(),
     vllm_federation_ledger:self_name()}.

file(Key, Rel) ->
    Dir = filename:dirname(vllm_config:get(federation_peers_file, "/app/federation/peers.config")),
    vllm_config:get(Key, filename:join(Dir, Rel)).

read_json(F) ->
    case file:read_file(F) of
        {ok, B} -> try jiffy:decode(B, [return_maps]) catch _:_ -> null end;
        _ -> null
    end.

%% build_card(#{node, cert_pem, key, owner, consent, charter, now}) -> Card.
build_card(#{node := Node, cert_pem := Pem, key := Key, owner := Owner, consent := Consent,
             charter := Charter, now := Now} = In) ->
    [Der] = [D || {'Certificate', D, not_encrypted} <- public_key:pem_decode(Pem)],
    Card = #{<<"fvllmp_relay_card">> => 1,
             <<"node">> => Node,
             <<"cert">> => Pem,
             <<"cert_sha256">> => vllm_federation_tls:fingerprint(Der),
             <<"owner">> => Owner,
             <<"charter">> => Charter,
             <<"consent">> => Consent,
             <<"issued_at">> => rfc3339(Now),
             <<"expires_at">> => rfc3339(Now + ?CARD_S)},
    Card1 = case maps:get(listing, In, null) of
                L when is_map(L) -> Card#{<<"listing">> => L};
                _ -> Card
            end,
    Card1#{<<"node_sig">> => base64:encode(public_key:sign(card_message(Card1), sha256, Key))}.

%% What node_sig signs.
card_message(C) ->
    OwnerSha = case maps:get(<<"owner">>, C, null) of
                   #{<<"owner_sha256">> := O} when is_binary(O) -> O;
                   _ -> <<"-">>
               end,
    ConsentSig = case maps:get(<<"consent">>, C, null) of
                     #{<<"owner_sig">> := S} when is_binary(S) -> S;
                     _ -> <<"-">>
                 end,
    Hashes = lists:usort([H || #{<<"charter_hash">> := H} <- lst(maps:get(<<"charter">>, C, [])), is_binary(H)]),
    %% The listing, when there is one (cards without one sign as before).
    Listing = case maps:get(<<"listing">>, C, null) of
                  #{<<"owner_sig">> := LS} when is_binary(LS) -> [<<"L:", LS/binary>>];
                  _ -> []
              end,
    iolist_to_binary(lists:join($|, [<<"fvllmp-relay-card">>, maps:get(<<"node">>, C), maps:get(<<"cert_sha256">>, C),
                                     OwnerSha, lists:join($,, Hashes), ConsentSig,
                                     maps:get(<<"issued_at">>, C), maps:get(<<"expires_at">>, C)] ++ Listing)).

%% What the owner signs to list this DGX (federation.sh relay list).
listing_message(#{<<"node">> := N, <<"cert_sha256">> := C, <<"contact">> := Ct, <<"region">> := Rg, <<"at">> := At}) ->
    iolist_to_binary(lists:join($|, [<<"fvllmp-listing">>, N, C, Ct, Rg, At])).

%% What the owner signs (maintenance/federation.sh relay consent).
consent_message(#{<<"node">> := N, <<"cert_sha256">> := C, <<"send">> := Send, <<"relay">> := Relay,
                  <<"serve">> := Serve, <<"at">> := At}) ->
    iolist_to_binary(lists:join($|, [<<"fvllmp-relay-consent">>, N, C,
                                     lists:join($,, lists:usort(Send)), yes_no(Relay),
                                     lists:join($,, lists:usort(Serve)), At])).

yes_no(true) -> <<"yes">>;
yes_no(_) -> <<"no">>.

%% ── Checking a card ─────────────────────────────────────────────────────────

%% check_card(Card, NowS) -> {ok, Info} | {error, Why}. Info: id, node,
%% cert_sha256, der, owner, owner_sha256, charter (hashes), send, relay,
%% serve, expires.
check_card(#{<<"fvllmp_relay_card">> := 1, <<"node">> := Node, <<"cert">> := Pem,
             <<"cert_sha256">> := Sha, <<"node_sig">> := Sig, <<"issued_at">> := Is,
             <<"expires_at">> := Ex} = C, Now)
  when is_binary(Node), is_binary(Pem), is_binary(Sha), is_binary(Sig), is_binary(Is), is_binary(Ex) ->
    try
        Der = case [D || {'Certificate', D, not_encrypted} <- public_key:pem_decode(Pem)] of
                  [D1] -> D1;
                  _ -> throw(no_certificate)
              end,
        vllm_federation_tls:fingerprint(Der) =:= Sha orelse throw(other_certificate),
        Msg = card_message(C),
        verify(Msg, Sig, cert_key(Der)) orelse throw(bad_node_signature),
        Exp = secs(Ex),
        Exp > Now orelse throw(expired),
        secs(Is) =< Now + 300 orelse throw(issued_in_the_future),
        {OwnerName, OwnerSha, OwnerKey} = owner(maps:get(<<"owner">>, C, null), Node, Der),
        Records = lst(maps:get(<<"charter">>, C, [])),
        Hashes = [case vllm_charter_accept:verify_record(R, Der) of
                      {ok, H} -> H;
                      {error, _} -> throw(bad_charter_record)
                  end || R <- Records],
        {Send, Relay, Serve} = consent(maps:get(<<"consent">>, C, null), Node, Sha, OwnerKey),
        Listing = listing(maps:get(<<"listing">>, C, null), Node, Sha, OwnerKey),
        {ok, #{id => id(Msg), node => Node, cert_sha256 => Sha, der => Der,
               owner => OwnerName, owner_sha256 => OwnerSha, charter => lists:usort(Hashes),
               send => Send, relay => Relay, serve => Serve, expires => Exp, listing => Listing}}
    catch
        throw:Why -> {error, Why};
        _:_ -> {error, malformed}
    end;
check_card(_, _) ->
    {error, malformed}.

listing(null, _Node, _Sha, _OKey) ->
    undefined;
listing(_, _Node, _Sha, undefined) ->
    throw(listing_without_owner);
listing(#{<<"node">> := Node, <<"cert_sha256">> := Sha, <<"contact">> := Ct, <<"region">> := Rg,
          <<"at">> := At, <<"owner_sig">> := Sig} = L, Node, Sha, OKey)
  when is_binary(Ct), is_binary(Rg), is_binary(At), is_binary(Sig), byte_size(Ct) =< 200, byte_size(Rg) =< 40 ->
    verify(listing_message(L), Sig, OKey) orelse throw(bad_listing_signature),
    #{contact => Ct, region => Rg, at => At};
listing(_, _, _, _) ->
    throw(bad_listing).

%% The owner binding: owner key and node key both sign
%% "fvllmp-owner|node|owner|owner_sha256" (maintenance/owner.sh).
owner(null, _Node, _Der) ->
    {null, null, undefined};
owner(#{<<"node">> := Node, <<"owner">> := Name, <<"owner_pub">> := Pub, <<"owner_sha256">> := OSha,
        <<"owner_signature">> := OSig, <<"node_signature">> := NSig}, Node, Der) ->
    [{'SubjectPublicKeyInfo', SpkiDer, _} = Entry] = public_key:pem_decode(Pub),
    binary:encode_hex(crypto:hash(sha256, SpkiDer), lowercase) =:= OSha orelse throw(owner_key_mismatch),
    OKey = public_key:pem_entry_decode(Entry),
    Msg = iolist_to_binary([<<"fvllmp-owner|">>, Node, $|, Name, $|, OSha]),
    verify(Msg, OSig, OKey) orelse throw(bad_owner_binding),
    verify(Msg, NSig, cert_key(Der)) orelse throw(bad_owner_binding),
    {Name, OSha, OKey};
owner(_, _, _) ->
    throw(bad_owner_binding).

consent(null, _Node, _Sha, _OKey) ->
    {[], false, []};
consent(_, _Node, _Sha, undefined) ->
    throw(consent_without_owner);
consent(#{<<"node">> := Node, <<"cert_sha256">> := Sha, <<"send">> := Send, <<"relay">> := Relay,
          <<"serve">> := Serve, <<"at">> := At, <<"owner_sig">> := Sig} = C, Node, Sha, OKey)
  when is_list(Send), is_boolean(Relay), is_list(Serve), is_binary(At), is_binary(Sig) ->
    lists:all(fun model_ok/1, Send ++ Serve) orelse throw(bad_model_name),
    verify(consent_message(C), Sig, OKey) orelse throw(bad_consent_signature),
    {lists:usort(Send), Relay, lists:usort(Serve)};
consent(_, _, _, _) ->
    throw(bad_consent).

model_ok(M) when is_binary(M) -> re:run(M, <<"^[A-Za-z0-9][A-Za-z0-9._:/-]*$">>) =/= nomatch;
model_ok(_) -> false.

verify(Msg, Sig64, Key) ->
    try public_key:verify(Msg, sha256, base64:decode(Sig64), Key) catch _:_ -> false end.

cert_key(Der) ->
    #'OTPCertificate'{tbsCertificate = Tbs} = public_key:pkix_decode_cert(Der, otp),
    #'OTPSubjectPublicKeyInfo'{algorithm = #'PublicKeyAlgorithm'{parameters = Params},
                               subjectPublicKey = Point} = Tbs#'OTPTBSCertificate'.subjectPublicKeyInfo,
    {Point, Params}.

id(Msg) -> binary:encode_hex(crypto:hash(sha256, Msg), lowercase).

%% ── Cards from the partners ─────────────────────────────────────────────────

%% observe(PeerName, SchedulerAnswer, NowS): keep the cards a partner sent,
%% each checked, and only those it names (its own, or in its routes).
observe(_Peer, Sched, Now) ->
    try
        R = relay_block(Sched),
        Named = named_ids(R),
        MaxH = vllm_config:get(federation_directory_hops, 3),
        [case ets:lookup(?DIR, Id) of
             [{_, H0, _}] when H0 =< H + 1 -> ok;
             _ -> ets:insert(?DIR, {Id, H + 1, _Peer})
         end || #{<<"id">> := Id, <<"hops">> := H} <- lst(maps:get(<<"directory">>, R, [])),
                is_binary(Id), is_integer(H), H >= 0, H + 1 =< MaxH],
        Cards = maps:get(<<"cards">>, R, #{}),
        is_map(Cards) andalso
            [store(Id, Card, Now) || {Id, Card} <- maps:to_list(Cards), lists:member(Id, Named)],
        Expired = [Id || {Id, _, #{expires := E}} <- ets:tab2list(?CARDS), E =< Now],
        [ets:delete(?CARDS, Id) || Id <- Expired],
        [ets:delete(?DIR, Id) || Id <- Expired],
        ok
    catch
        _:_ -> ok
    end.

store(Id, Card, Now) ->
    case ets:info(?CARDS, size) < ?MAX_CARDS andalso check_card(Card, Now) of
        {ok, #{id := Id} = Info} -> ets:insert(?CARDS, {Id, Card, Info});
        _ -> false
    end.

%% missing(SchedulerAnswer) -> "" | "?relay_cards=id,id": the cards a
%% partner named in its last answer that this DGX lacks.
missing(Sched) ->
    try
        case [Id || Id <- named_ids(relay_block(Sched)), not ets:member(?CARDS, Id)] of
            [] -> "";
            Ids -> "?relay_cards=" ++ lists:join(",", [binary_to_list(I) || I <- lists:sublist(lists:usort(Ids), ?MAX_ASK)])
        end
    catch
        _:_ -> ""
    end.

named_ids(R) ->
    Own = case maps:get(<<"card">>, R, null) of I when is_binary(I) -> [I]; _ -> [] end,
    Routes = maps:get(<<"routes">>, R, #{}),
    Own ++ [Id || Rs <- maps:values(Routes), is_list(Rs), Rt <- Rs, is_map(Rt),
                  Id <- [maps:get(<<"card">>, Rt, null) | lst(maps:get(<<"path_cards">>, Rt, []))], is_binary(Id)]
        ++ [Id || #{<<"id">> := Id} <- lst(maps:get(<<"directory">>, R, [])), is_binary(Id)].

relay_block(#{<<"relay">> := R}) when is_map(R) -> R;
relay_block(_) -> #{}.

lookup(Id) when is_binary(Id) ->
    case ets:lookup(?CARDS, Id) of
        [{_, _, Info}] -> Info;
        [] -> undefined
    end;
lookup(_) ->
    undefined.

%% best_route(Model) -> {To, Via} | none: the usable route with free slots
%% and the lowest round trip, for the sender's last resort (R4); none when
%% this DGX's owner did not consent to send the model.
best_route(Model) ->
    try
        Usable = [{maps:get(<<"rtt_ms">>, R), To, Via}
                  || #{<<"model">> := M, <<"to">> := To, <<"path">> := [Via | _], <<"usable">> := true,
                       <<"slots">> := S} = R <- maps:get(<<"routes">>, view(), []),
                     M =:= Model, is_integer(S), S > 0],
        case lists:sort(Usable) of
            [{_, To, Via} | _] -> {To, Via};
            [] -> none
        end
    catch _:_ -> none
    end.

%% Tasks (docs/RELAY-DESIGN.md §12) travel as the service "fed-tasks" in
%% the consents and routes: task_route(To) -> Via | none, a partner offering
%% a usable route to To; task_destinations() -> the DGXs reachable so.
-define(TASKS, <<"fed-tasks">>).
task_route(To) -> service_route(?TASKS, To).

task_destinations() -> destinations(?TASKS).

%% The same for any service in the consents ("fed-tasks"; "fed-messages",
%% docs/MESSAGES-DESIGN.md M2): service_route(Service, To) -> Via | none.
service_route(Service, To) ->
    case [{maps:get(<<"rtt_ms">>, R), Via} || #{<<"model">> := M, <<"to">> := T, <<"path">> := [Via | _],
                                               <<"usable">> := true} = R <- routes_or_none(), M =:= Service, T =:= To] of
        [] -> none;
        Vs -> element(2, lists:min(Vs))
    end.

destinations(Service) ->
    lists:usort([T || #{<<"model">> := M, <<"to">> := T, <<"usable">> := true} <- routes_or_none(), M =:= Service]).

routes_or_none() ->
    try maps:get(<<"routes">>, view(), []) catch _:_ -> [] end.

%% next_hop(To, RelaysLeft, Avoid) -> Partner | none: at a relay, the
%% partner to pass a request for To on to, when To is further away: the head
%% of a route its partners offer here (any model: the request is sealed), with
%% at most RelaysLeft relays on it, that every relay on it consented to, not
%% back through Avoid (the DGXs it came through), blocked nowhere.
next_hop(To, RelaysLeft, Avoid) ->
    pick_next(routes_or_none(), To, RelaysLeft, Avoid).

pick_next(Routes, To, RelaysLeft, Avoid) ->
    %% This DGX's own consent to send is not asked here: it relays.
    Ok = fun(Why) -> Why -- [<<"this DGX's owner did not consent to send this model">>,
                             <<"it does not serve this model to relays">>] =:= [] end,
    case lists:sort([{maps:get(<<"rtt_ms">>, R, 0), Q}
                     || #{<<"to">> := T, <<"path">> := [Q | _] = P, <<"why_not">> := W} = R <- Routes,
                        T =:= To, length(P) =< RelaysLeft, Ok(W),
                        [X || X <- P, lists:member(X, Avoid)] =:= []]) of
        [{_, Q} | _] -> Q;
        [] -> none
    end.

%% blocked() -> the DGXs this DGX's owner blocked for relay
%% (federation.sh relay block): never sent to, through, or served for.
blocked() ->
    case file:read_file(file(federation_relay_blocked_file, "relay/blocked")) of
        {ok, B} -> [N || N <- binary:split(B, [<<"\n">>, <<"\r">>, <<" ">>], [global, trim_all])];
        _ -> []
    end.

%% learn_card(Card) -> ok | {error, Why}: a card a route search brought
%% (vllm_route_search), held as one an advert brought.
learn_card(Card) ->
    Now = erlang:system_time(second),
    case ets:info(?CARDS, size) < ?MAX_CARDS andalso check_card(Card, Now) of
        {ok, #{id := Id} = Info} -> ets:insert(?CARDS, {Id, Card, Info}), ok;
        false -> {error, full};
        E -> E
    end.

%% card_json_of_node(Node) -> Card | undefined: the card itself (JSON map).
card_json_of_node(Node) ->
    case lists:reverse(lists:sort([{E, C} || {_, C, #{node := N, expires := E}} <- ets:tab2list(?CARDS), N =:= Node])) of
        [{_, C} | _] -> C;
        [] -> undefined
    end.

%% nodes_of_owner(OwnerSha256) -> [Node]: the DGXs whose cards name that owner key.
nodes_of_owner(Sha) ->
    lists:usort([N || {_, _, #{node := N} = I} <- ets:tab2list(?CARDS), maps:get(owner_sha256, I, undefined) =:= Sha]).

%% card_of_node(Node) -> Info | undefined: the valid card held for that DGX
%% (the latest, if more than one).
card_of_node(Node) ->
    case lists:reverse(lists:sort([{E, I} || {_, _, #{node := N, expires := E} = I} <- ets:tab2list(?CARDS), N =:= Node])) of
        [{_, I} | _] -> I;
        [] -> undefined
    end.

lst(L) when is_list(L) -> L;
lst(_) -> [].

%% ── The advert in /scheduler ────────────────────────────────────────────────

%% advert(Caller, Asked) -> the "relay" block of /scheduler for Caller (a
%% member name, or undefined); Asked: the card ids it asked for.
advert(Caller, Asked) ->
    case own_card() of
        undefined -> #{<<"card">> => null, <<"routes">> => #{}, <<"cards">> => #{}};
        {Card, #{id := OwnId} = Own} ->
            Routes = case maps:get(relay, Own) of
                         true -> routes_out(vllm_federation_ledger:self_name(), Caller,
                                            vllm_federation:reach_views(), fun lookup/1, (opts())#{own_id => OwnId});
                         false -> #{}
                     end,
            Cards = maps:from_list([{Id, C} || Id <- lists:sublist(Asked, ?MAX_ASK),
                                               {ok, C} <- [card_of(Id, OwnId, Card)]]),
            #{<<"card">> => OwnId, <<"routes">> => Routes, <<"cards">> => Cards,
              <<"directory">> => directory_out(OwnId, Own, Caller)}
    end.

%% The listed DGXs this one passes on: itself if listed, and those heard of
%% within the hop limit, but never the caller to itself.
directory_out(OwnId, Own, Caller) ->
    MaxH = vllm_config:get(federation_directory_hops, 3),
    Self = [#{<<"id">> => OwnId, <<"hops">> => 0} || maps:get(listing, Own, undefined) =/= undefined],
    Heard = [#{<<"id">> => Id, <<"hops">> => H}
             || {Id, H, _} <- ets:tab2list(?DIR), H < MaxH,
                #{node := N, listing := L} <- [lookup(Id)], L =/= undefined, N =/= Caller],
    lists:sublist(Self ++ lists:sort(fun(A, B) -> maps:get(<<"hops">>, A) =< maps:get(<<"hops">>, B) end, Heard), 200).

card_of(Id, Id, Card) -> {ok, Card};
card_of(Id, _, _) ->
    case ets:lookup(?CARDS, Id) of
        [{_, C, _}] -> {ok, C};
        [] -> error
    end.

opts() ->
    #{hops => vllm_config:get(federation_relay_hops, 2),
      per_model => vllm_config:get(federation_relay_routes, 8),
      pins => fun vllm_federation:peer_pin_shas/1}.

%% routes_out(Self, Caller, Views, Lookup, Opts) -> #{Model => [Route]}:
%% what is reachable through Self, for Caller. Views: [{Peer, Sched, Rtt}].
routes_out(Self, Caller, Views, Lookup, #{hops := Hops, per_model := N, pins := Pins, own_id := OwnId}) ->
    MaxPath = Hops - 1,
    Direct = [{M, #{<<"to">> => P, <<"card">> => Id, <<"path">> => [Self], <<"path_cards">> => [OwnId],
                    <<"slots">> => free(Sched, M), <<"rtt_ms">> => Rtt}}
              || MaxPath >= 1, {P, Sched, Rtt} <- Views, P =/= Caller,
                 Id <- [maps:get(<<"card">>, relay_block(Sched), null)],
                 #{node := CardNode, serve := Serve, cert_sha256 := Sha} <- [Lookup(Id)],
                 CardNode =:= P, lists:member(Sha, Pins(P)),
                 M <- Serve],
    Learned = [{M, R#{<<"path">> => [Self | Path], <<"path_cards">> => [OwnId | PC], <<"rtt_ms">> => Rtt + RR}}
               || {Q, Sched, Rtt} <- Views, Q =/= Caller,
                  {M, Rs} <- maps:to_list(maps:get(<<"routes">>, relay_block(Sched), #{})), is_list(Rs),
                  #{<<"to">> := To, <<"card">> := Id, <<"path">> := Path, <<"path_cards">> := PC,
                    <<"rtt_ms">> := RR} = R <- Rs,
                  is_list(Path), is_list(PC), length(PC) =:= length(Path),
                  is_integer(RR), length(Path) + 1 =< MaxPath,
                  not lists:member(Self, Path), not lists:member(Caller, Path),
                  To =/= Self, To =/= Caller,
                  Lookup(Id) =/= undefined, lists:all(fun(C) -> Lookup(C) =/= undefined end, PC)],
    group(Direct ++ Learned, N).

group(Pairs, N) ->
    Models = lists:usort([M || {M, _} <- Pairs]),
    maps:from_list([{M, lists:sublist([R || {_, R} <- lists:ukeysort(1, [{{maps:get(<<"rtt_ms">>, R), maps:get(<<"to">>, R),
                                                                            maps:get(<<"path">>, R)}, R}
                                                                          || {M2, R} <- Pairs, M2 =:= M])], N)}
                    || M <- Models]).

free(Sched, M) ->
    case Sched of
        #{<<"federation">> := #{<<"models">> := #{M := #{<<"available">> := A}}}} when is_integer(A) -> A;
        _ -> 0
    end.

%% ── What this DGX could use (for /federation and the dashboard) ─────────────

%% routes_in(Self, Own, Views, Lookup, Opts) -> [Route]: each route the
%% partners offer here, with usable and why (RELAY-DESIGN.md 4.3).
routes_in(Self, Own, Views, Lookup, #{hops := Hops, pins := Pins}) ->
    MyHashes = maps:get(charter, Own, []),
    Send = maps:get(send, Own, []),
    Direct = [P || {P, _, _} <- Views],
    Blocked = maps:get(blocked, Own, []),
    [begin
         Card = Lookup(Id),
         PC = lst(maps:get(<<"path_cards">>, R, [])),
         RelayCards = [Lookup(C) || C <- PC],
         Why = [W || {false, W} <-
                  [{length(Path) =< Hops - 1, <<"too many hops">>},
                   {Path =/= [] andalso hd(Path) =:= Q, <<"path does not start at the partner">>},
                   {To =/= Self andalso not lists:member(Self, Path), <<"loops back here">>},
                   {Card =/= undefined, <<"no valid card for it">>},
                   {Card =:= undefined orelse maps:get(node, Card) =:= To, <<"card names another DGX">>},
                   {Card =:= undefined orelse lists:member(M, maps:get(serve, Card)), <<"it does not serve this model to relays">>},
                   {relay_ok(Q, Views, Lookup, Pins), <<"the partner did not consent to relay">>},
                   {relays_ok(Path, RelayCards), <<"a relay on the path has no valid card or did not consent">>},
                   {Card =:= undefined orelse common([MyHashes, maps:get(charter, Card) | [maps:get(charter, C) || C <- RelayCards, C =/= undefined]]) =/= [],
                    <<"no charter version accepted by all">>},
                   {lists:member(M, Send), <<"this DGX's owner did not consent to send this model">>},
                   {not lists:member(To, Direct), <<"a direct partner">>},
                   {[N || N <- [To | Path], lists:member(N, Blocked)] =:= [], <<"blocked here">>}]],
         #{<<"model">> => M, <<"to">> => To, <<"path">> => Path, <<"slots">> => maps:get(<<"slots">>, R, 0),
           <<"rtt_ms">> => maps:get(<<"rtt_ms">>, R, 0) + Rtt,
           <<"owner">> => case Card of #{owner := O} -> O; _ -> null end,
           <<"usable">> => Why =:= [], <<"why_not">> => Why}
     end
     || {Q, Sched, Rtt} <- Views,
        {M, Rs} <- maps:to_list(maps:get(<<"routes">>, relay_block(Sched), #{})), is_list(Rs),
        #{<<"to">> := To, <<"card">> := Id, <<"path">> := Path} = R <- Rs, is_list(Path)].

relay_ok(Q, Views, Lookup, Pins) ->
    case [S || {P, S, _} <- Views, P =:= Q] of
        [S] -> case Lookup(maps:get(<<"card">>, relay_block(S), null)) of
                   #{node := Q, relay := true, cert_sha256 := Sha} -> lists:member(Sha, Pins(Q));
                   _ -> false
               end;
        _ -> false
    end.

relays_ok(Path, Cards) ->
    length(Path) =:= length(Cards)
        andalso lists:all(fun({N, #{node := N, relay := true}}) -> true; (_) -> false end, lists:zip(Path, Cards)).

common([]) -> [];
common([H | T]) -> lists:foldl(fun(L, Acc) -> [X || X <- Acc, lists:member(X, L)] end, H, T).

%% view() -> the "relay" block of /federation.
view() ->
    Views = vllm_federation:reach_views(),
    O = opts(),
    {OwnJson, Own} = case own_card() of
                         undefined -> {null, #{}};
                         {_, I} -> {summary(I), I}
                     end,
    #{<<"own">> => OwnJson,
      <<"hops">> => maps:get(hops, O),
      <<"partners">> => [#{<<"name">> => P,
                           <<"card">> => case lookup(maps:get(<<"card">>, relay_block(S), null)) of
                                             undefined -> null;
                                             #{cert_sha256 := Sha} = CI ->
                                                 (summary(CI))#{<<"matches_pin">> => lists:member(Sha, (maps:get(pins, O))(P))}
                                         end}
                         || {P, S, _} <- Views],
      <<"routes">> => routes_in(vllm_federation_ledger:self_name(), Own#{blocked => blocked()}, Views, fun lookup/1, O),
      <<"blocked">> => blocked(),
      %% The last relayed requests seen here, as sender, relay or server.
      <<"recent">> => vllm_relay_forward:recent(),
      <<"cards_known">> => ets:info(?CARDS, size),
      %% Listed DGXs heard of through the partners: owners may contact them
      %% to pair (nothing is trusted or paired by this).
      <<"directory">> => directory_view([P || {P, _, _} <- Views])}.

directory_view(Partners) ->
    Self = vllm_federation_ledger:self_name(),
    lists:sort(fun(A, B) -> maps:get(<<"hops">>, A) =< maps:get(<<"hops">>, B) end,
               [#{<<"node">> => N, <<"owner">> => Ow, <<"contact">> => maps:get(contact, L),
                  <<"region">> => maps:get(region, L), <<"charter">> => Ch, <<"cert_sha256">> => Sha,
                  <<"hops">> => H, <<"via">> => Via, <<"partner">> => lists:member(N, Partners)}
                || {Id, H, Via} <- ets:tab2list(?DIR),
                   #{node := N, owner := Ow, charter := Ch, cert_sha256 := Sha, listing := L} <- [lookup(Id)],
                   L =/= undefined, N =/= Self]).

summary(#{id := Id, node := N, owner := Ow, charter := Ch, send := Se, relay := Re, serve := Sv, expires := E} = I) ->
    #{<<"id">> => Id, <<"node">> => N, <<"owner">> => Ow, <<"charter">> => Ch,
      <<"listing">> => case maps:get(listing, I, undefined) of
                           undefined -> null;
                           L -> #{<<"contact">> => maps:get(contact, L), <<"region">> => maps:get(region, L)}
                       end,
      <<"consent">> => #{<<"send">> => Se, <<"relay">> => Re, <<"serve">> => Sv},
      <<"expires_at">> => rfc3339(E)}.

%% ── Time ────────────────────────────────────────────────────────────────────

rfc3339(S) -> list_to_binary(calendar:system_time_to_rfc3339(S, [{offset, "Z"}])).
secs(B) -> calendar:rfc3339_to_system_time(binary_to_list(B)).
