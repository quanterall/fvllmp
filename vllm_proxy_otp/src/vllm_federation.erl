%%% vllm_federation — shares vLLM inference capacity across multiple
%%% DGX systems running this proxy.
%%%
%%% ARCHITECTURE:
%%%
%%%   DGX-A (busy)                         DGX-B (idle)
%%%   Claude Code → vllm_proxy-A
%%%                      ↓ preprocess (local session, compaction, etc.)
%%%                 vllm_scheduler-A  ← at capacity
%%%                      ↓ best_available_peer()
%%%                 vllm_federation ──────────────→ vllm_proxy-B:8002
%%%                      ↑ SSE stream back                 ↓ scheduler-B
%%%   Claude Code ←───────────────────────────     local vLLM-B
%%%
%%% KEY PRINCIPLES:
%%%
%%%   1. Preprocessing ALWAYS happens on the ORIGINATING proxy.
%%%      It owns the project session (task anchor, compaction state, etc.).
%%%      Only the raw inference call is offloaded to the peer.
%%%
%%%   2. Peer requests go proxy-to-proxy (port 8002), never directly
%%%      to vLLM (port 8001). The peer proxy authenticates the request
%%%      via a shared token, skips its own preprocessing, and routes
%%%      through its own scheduler to its local vLLM.
%%%
%%%   3. The PEER's scheduler tracks the federated slot. DGX-B cannot
%%%      be overloaded by blind forwarding — it enforces its own
%%%      max_vllm_concurrent limit.
%%%
%%%   4. Federation only triggers when LOCAL capacity is full AND a peer
%%%      has available slots (based on a cached 5-second capacity poll).
%%%      The cache can be stale — the peer's scheduler handles that
%%%      gracefully by queuing if it turns out to also be full.
%%%
%%%   5. Loop prevention: forwarded requests carry X-Proxy-Auth and
%%%      X-Proxy-Preprocessed headers. The peer proxy detects these,
%%%      validates the token, and skips preprocessing + re-federation.
%%%
%%% CONFIGURATION (sys.config):
%%%
%%%   {federation_enabled,          false},
%%%   {federation_own_token,        <<"CHANGE-ME-STRONG-TOKEN">>},
%%%   {federation_prefer_local,     true},  %% only federate when full
%%%   {federation_poll_interval_ms, 5000},
%%%   {federation_connect_timeout_ms, 10000},
%%%   {federation_peers, [
%%%       #{name  => <<"dgx-b">>,
%%%         url   => <<"http://10.0.0.2:8002">>,   %% or https://
%%%         token => <<"CHANGE-ME-STRONG-TOKEN">>}
%%%   ]}
%%%
%%% SECURITY:
%%%   For internet deployment: put the proxy behind nginx with TLS,
%%%   use https:// peer URLs and a strong random federation_own_token.
%%%   For a private VPN (WireGuard between DGX systems), http:// with
%%%   a private IP is fine and simpler.

-module(vllm_federation).
-behaviour(gen_server).

-export([peer_pin_shas/1]).
-export([family_of/1]).
-export([peer_charter_ok/1]).
-export([reach_views/0, peer_cert/1, peer_link/1, peer_names/0, post_to_peer/3, request_peer/3, poll_now/0, gun_opts/2, pick_named_peer/2]).
-export([prefer_peer/2, start_link/0,
         best_available_peer/0,
         forward/4,
         peer_status/0,
         add_peer/1,
         is_peer_request/1,
         validate_peer_token/1,
         authenticate_peer/1,
         best_available_peer/3,
         capacity/3,
         offers/2,
         availability/1,
         availability/2,
         placement/1,
         model_down/2,
         sticky_peer/2,
         remember/2,
         forget/1]).

-ifdef(TEST).
-export([make_peer/1, poll_peer/1, peer_state/1, with_status/2, with_sched/2, tables/0]).
-endif.
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

%% In-memory peer record maintained by the gen_server
-record(peer, {
    name              :: binary(),
    url               :: binary(),
    token             :: binary(),
    parsed            :: map() | undefined,   %% #{host, port, transport}
    status            = unreachable :: available | busy | unreachable,
    in_flight         = 0          :: non_neg_integer(),
    max_concurrent    = 1          :: pos_integer(),
    queue_depth       = 0          :: non_neg_integer(),
    last_checked_at   = 0          :: integer(),
    %% Polls failed in a row. One lost poll over the VPN must not take the
    %% peer out of service (it did, 2026-10-10: a vision request got a 503
    %% while DGX-B was fine): it is unreachable after ?MAX_MISSED.
    failures          = 0          :: non_neg_integer(),
    %% Its last /scheduler answer: availability/2 reads the per-model
    %% offers in it when deciding.
    sched             = #{}        :: map(),
    %% Round trip of its /scheduler poll, ms, smoothed (the connection set
    %% up is not counted): the latency vllm_federation_reach adds per hop.
    rtt_ms            = 0          :: non_neg_integer()
}).

-record(state, {
    enabled    :: boolean(),
    own_token  :: binary(),
    peers      = [] :: [#peer{}],
    poll_timer :: reference() | undefined
}).

%% ETS table name — lets forward/4 read peer state lock-free without
%% a gen_server call from the cowboy handler process.
-define(PEERS_TAB, vllm_federation_peers).
%% {{PeerName, Model}, N}: requests sent to a peer for a model since its
%% status was last polled. A peer's "available" is only as fresh as the
%% last poll; without counting what was sent since, every request arriving
%% in that window would go to a peer lending one slot.
-define(CLAIMS_TAB, vllm_federation_claims).
-define(POLL_INTERVAL, 5000).
%% {ConversationKey, PeerName, LastUsedMs}: the peer a conversation moved
%% to. Its next turns go there while that peer lends a free slot for the
%% model and the model answers, so the prefix it has cached is used again;
%% an offloaded turn otherwise starts without it (docs/FEDERATION.md).
-define(STICKY_TAB, vllm_federation_sticky).

%% ── Public API ────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Return the best available peer, or `none` if federation is disabled /
%% no peer has capacity. Lock-free ETS read — safe to call from any process.
-spec best_available_peer() -> none | map().
best_available_peer() ->
    best_available_peer(undefined, undefined, served_model()).

%% best_available_peer(ProjectKey, ProjectName, Model) -> none | PeerMap
%% Overflow only (federation_prefer_local): a request goes to a peer when
%% it would wait here (every slot busy, or its project at its own slot
%% limit) and a peer lends a free slot for its model.
-spec best_available_peer(binary() | undefined, binary() | undefined, binary()) -> none | map().
best_available_peer(ProjectKey, ProjectName, Model) ->
    case vllm_config:get(federation_enabled, false) of
        false -> none;
        true  ->
            case vllm_config:get(federation_prefer_local, true)
                 andalso not would_wait(ProjectKey, ProjectName) of
                true  -> none;
                false -> pick_best_peer(Model)
            end
    end.

%% prefer_peer(WorkingDirectory, Model) -> none | PeerMap
%% Requests whose working directory starts with one of federation_prefer_peer's
%% path prefixes run on a peer whenever one lends a free slot for the model,
%% and here only when none does: e.g. a whole team sent to a peer so this
%% node stays free for the others. A prefix, because each card runs in its
%% own worktree.
-spec prefer_peer(binary() | none, binary()) -> none | map().
prefer_peer(Cwd, Model) when is_binary(Cwd) ->
    Prefixes = vllm_config:get(federation_prefer_peer, []),
    case vllm_config:get(federation_enabled, false)
         andalso lists:any(fun(P) -> is_binary(P) andalso P =/= <<>>
                                     andalso binary:longest_common_prefix([Cwd, P]) =:= byte_size(P) end,
                           Prefixes) of
        true  -> pick_best_peer(Model);
        false -> none
    end;
prefer_peer(_, _Model) ->
    none.

would_wait(undefined, _ProjectName) ->
    Sched = vllm_scheduler:status(),
    maps:get(in_flight_total, Sched, 0) >= maps:get(max_concurrent, Sched, 2);
would_wait(ProjectKey, ProjectName) ->
    vllm_scheduler:would_queue(ProjectKey, ProjectName).

%% pick_named_peer(Names, Model) -> none | PeerMap: like the overflow choice,
%% among these peers only (vllm_federation_burst's backfill: this DGX's own
%% work goes to the peers that lent it slots for it).
pick_named_peer([], _Model) ->
    none;
pick_named_peer(Names, Model) ->
    pick_best_peer(Model, fun(P) -> lists:member(P#peer.name, Names) end).

pick_best_peer(Model) ->
    case pick_best_peer(Model, fun(_) -> true end) of
        none -> substitute_peer(Model);
        Peer -> Peer
    end.

%% Model families (design, open question 9; 2026-11-21):
%%   federation_model_families => #{<<"coder">> =>
%%       #{models => [<<"Qwen3-Coder-Next">>, <<"Qwen3-Coder-30B">>],
%%         credit_weight => 1.0, substitute => false}}
%% Credits: a model without a weight of its own takes its family's
%% (vllm_federation_ledger:credits/3). Offers: with substitute => true, a
%% request no partner lends its own model for may go to a partner that lends
%% another model of the same family, in the family's order (the request's
%% model is rewritten: vllm_handler). Off by default: a different model gives
%% different answers.
family_of(Model) ->
    Fams = vllm_config:get(federation_model_families, #{}),
    case [{F, Def} || {F, #{models := Ms} = Def} <- maps:to_list(Fams), lists:member(Model, [to_bin(M) || M <- Ms])] of
        [FD | _] -> FD;
        [] -> none
    end.

substitute_peer(Model) ->
    case family_of(Model) of
        {_F, #{models := Ms, substitute := true}} ->
            lists:foldl(fun(_, P) when is_map(P) -> P;
                           (M2, none) ->
                                case pick_best_peer(M2, fun(_) -> true end) of
                                    none -> none;
                                    P -> P#{substitute_model => M2}
                                end
                        end, none, [to_bin(M) || M <- Ms, to_bin(M) =/= Model]);
        _ -> none
    end.

pick_best_peer(Model, Keep) ->
    try
        Peers = [P || P <- ets:tab2list(?PEERS_TAB), Keep(P)],
        Available = [P || P <- Peers,
                          element(#peer.status, P) =/= unreachable,
                          %% Same charter version, once required (vllm_charter_accept).
                          vllm_charter_accept:peer_ok(element(#peer.sched, P), element(#peer.parsed, P)),
                          not model_down(element(#peer.sched, P), Model),
                          availability(element(#peer.sched, P), Model) =:= available],
        Sorted = lists:sort(fun(P1, P2) -> score(P1) =< score(P2) end, Available),
        case [P || P <- Sorted, claim(P, Model)] of
            [] -> none;
            [Best | _] ->
                %% Return a plain map — no cross-module record leakage
                #{name   => Best#peer.name,
                  url    => Best#peer.url,
                  token  => Best#peer.token,
                  parsed => Best#peer.parsed}
        end
    catch
        _:_ -> none
    end.

%% sticky_peer(ConversationKey, Model) -> none | PeerMap
%% The peer this conversation moved to, if it was used within
%% federation_sticky_ttl_ms (10 min), still answers, its model is up, and it
%% lends a free slot for the model now (the slot is claimed). Otherwise the
%% conversation is forgotten and admission decides as usual.
sticky_peer(undefined, _Model) ->
    none;
sticky_peer(Key, Model) ->
    case vllm_config:get(federation_enabled, false) of
        false -> none;
        true ->
            Ttl = vllm_config:get(federation_sticky_ttl_ms, 600000),
            Now = erlang:monotonic_time(millisecond),
            try ets:lookup(?STICKY_TAB, Key) of
                [{_, Name, Last}] when Now - Last =< Ttl ->
                    case ets:lookup(?PEERS_TAB, Name) of
                        [P] when P#peer.status =/= unreachable ->
                            case vllm_charter_accept:peer_ok(P#peer.sched, P#peer.parsed)
                                 andalso not model_down(P#peer.sched, Model)
                                 andalso availability(P#peer.sched, Model) =:= available
                                 andalso claim(P, Model) of
                                true -> #{name => P#peer.name, url => P#peer.url,
                                          token => P#peer.token, parsed => P#peer.parsed};
                                false -> forget(Key), none
                            end;
                        _ -> forget(Key), none
                    end;
                [_] -> forget(Key), none;
                [] -> none
            catch error:badarg -> none
            end
    end.

%% remember(ConversationKey, PeerMap): a turn of this conversation ran there.
remember(undefined, _Peer) -> ok;
remember(Key, #{name := Name}) ->
    try ets:insert(?STICKY_TAB, {Key, Name, erlang:monotonic_time(millisecond)}), ok
    catch error:badarg -> ok
    end;
remember(_Key, _Peer) -> ok.

%% forget(ConversationKey): it runs here again (the peer failed it).
forget(undefined) -> ok;
forget(Key) ->
    try ets:delete(?STICKY_TAB, Key), ok
    catch error:badarg -> ok
    end.

%% placement(Model) -> local | {peer, PeerMap} | {unavailable, PeerName, Why}
%% Where a model runs. A model_registry entry that names a peer instead of
%% an endpoint — #{peer => <<"dgx-b">>} — lives on that DGX only (its GPU
%% has the room this one lacks): every request for it goes there, not just
%% the overflow. Unavailable when federation is off, the peer is not
%% configured, or its last poll could not reach it; the caller answers
%% with an error then, never with another model.
%%
%% An entry that names a peer AND a local endpoint
%% (#{peer => <<"dgx-b">>, endpoint => <<"http://...">>},
%% `federation.sh place <model> <peer> --or-local`) prefers the peer and
%% runs here whenever the peer is unavailable: the same model name, served
%% by this DGX's own copy (2026-11-16: vision on DGX-B's 32B while it is up,
%% DGX-A's 7B otherwise).
placement(Model) ->
    case maps:find(Model, vllm_config:get(model_registry, #{})) of
        {ok, #{peer := _, endpoint := _} = Entry} ->
            case peer_placement(Model, Entry) of
                {unavailable, Name, Why} ->
                    logger:info("vllm_federation: ~s prefers ~s, which is unavailable (~p): serving it here",
                                [Model, Name, Why]),
                    local;
                Placed ->
                    Placed
            end;
        {ok, #{peer := _} = Entry} ->
            peer_placement(Model, Entry);
        _ ->
            local
    end.

peer_placement(Model, #{peer := Name0}) ->
    Name = to_bin(Name0),
    case vllm_config:get(federation_enabled, false) of
        false ->
            {unavailable, Name, federation_disabled};
        true ->
            case ets:lookup(?PEERS_TAB, Name) of
                [] -> {unavailable, Name, unknown_peer};
                [#peer{status = unreachable}] -> {unavailable, Name, unreachable};
                [P] ->
                    %% The peer answers, but says the model itself
                    %% is down: a clear 503 here, rather than a
                    %% request that fails on the other DGX.
                    case {vllm_charter_accept:peer_ok(P#peer.sched, P#peer.parsed),
                          model_down(P#peer.sched, Model)} of
                        {false, _} -> {unavailable, Name, charter_mismatch};
                        {_, true}  -> {unavailable, Name, model_down};
                        _ -> {peer, #{name => P#peer.name, url => P#peer.url,
                                      token => P#peer.token, parsed => P#peer.parsed}}
                    end
            end
    end.

%% claim(Peer, Model) -> boolean(): takes one of the free slots the peer
%% reported for Model at its last poll, unless requests sent since have
%% taken them all. Lazy: the first peer that has one is claimed, the rest
%% are not touched.
claim(#peer{name = Name, sched = Sched}, Model) ->
    Free = free_slots(Sched, Model),
    Key = {Name, Model},
    case ets:update_counter(?CLAIMS_TAB, Key, {2, 1}, {Key, 0}) of
        N when N =< Free -> true;
        _ -> ets:update_counter(?CLAIMS_TAB, Key, {2, -1}), false
    end.

%% How many slots a peer said it had free for Model; a peer from before
%% per-model figures, 1 while it reports itself available.
free_slots(#{<<"federation">> := #{<<"models">> := Models}}, Model) when is_map(Models) ->
    case maps:get(Model, Models, undefined) of
        #{<<"available">> := A} when is_integer(A) -> A;
        _ -> 0
    end;
free_slots(#{<<"federation">> := #{<<"available">> := A}}, _Model) when is_integer(A) -> A;
free_slots(Sched, Model) ->
    case availability(Sched, Model) of available -> 1; busy -> 0 end.

score(#peer{in_flight = IF, max_concurrent = Max}) ->
    if Max > 0 -> IF / Max; true -> 1.0 end.

%% Forward a preprocessed request to a peer proxy.
%% Peer is the map returned by best_available_peer/0.
%% MUST be called directly from the cowboy handler process (not via
%% gen_server:call) — gun sends {gun_data,...} to the CALLING process,
%% so the cowboy handler needs to be the one that opens the connection.
-spec forward(map(), binary(), binary(), list()) ->
    {stream, pid(), reference(), integer(), list()} |
    {ok, integer(), list(), binary()} |
    {error, term()}.
forward(#{parsed := undefined, url := Url}, _Body, _PathQs, _ReqHeaders) ->
    {error, {peer_url_not_parsed, Url}};
forward(#{parsed := #{transport := callback}, name := Name}, Body, PathQs, ReqHeaders) ->
    vllm_callback:forward(Name, Body, PathQs, ReqHeaders);
forward(#{parsed := Parsed, token := Token}, Body, PathQs, ReqHeaders) ->
    ConnectTimeout = vllm_config:get(federation_connect_timeout_ms, 10000),
    RequestTimeout = vllm_config:get(gun_request_timeout, 300000),
    case conn(Parsed, ConnectTimeout) of
        {ok, ConnPid} ->
            FwdHeaders = peer_headers(Token, ReqHeaders),
            StreamRef  = gun:post(ConnPid, PathQs, FwdHeaders, Body, #{reply_to => self()}),
            case gun:await(ConnPid, StreamRef, RequestTimeout) of
                {response, nofin, Status, RH} ->
                    %% The handler pumps the stream and releases it
                    %% (vllm_peer_conn:release/2), never closing a shared
                    %% connection.
                    {stream, ConnPid, StreamRef, Status, RH};
                {response, fin, Status, RH} ->
                    vllm_peer_conn:release(ConnPid, StreamRef),
                    {ok, Status, RH, <<>>};
                {error, Reason} ->
                    vllm_peer_conn:release(ConnPid, StreamRef),
                    {error, {await_error, Reason}}
            end;
        {error, _} = E ->
            E
    end.

%% conn(Parsed, Timeout) -> {ok, ConnPid} | {error, Why}: the kept-open
%% HTTP/2 connection to this peer (vllm_peer_conn), or else one of the
%% caller's own, as before. Either way, vllm_peer_conn:release/2 ends the use
%% of it: a shared connection stays open, an own one is closed.
conn(#{transport := callback}, _Timeout) ->
    {error, callback_peer};
conn(#{host := Host, port := Port} = Parsed, Timeout) ->
    case vllm_peer_conn:checkout(Parsed) of
        {ok, Pid} ->
            {ok, Pid};
        {error, _} ->
            case gun:open(Host, Port, gun_opts(Parsed, Timeout)) of
                {ok, Pid} ->
                    case gun:await_up(Pid, Timeout) of
                        {ok, _} -> {ok, Pid};
                        {error, R} -> gun:close(Pid), {error, {connect_failed, R}}
                    end;
                {error, R} ->
                    {error, {open_failed, R}}
            end
    end.

%% Check whether an incoming HTTP request is from a federation peer.
-spec is_peer_request(map()) -> boolean().
is_peer_request(Headers) ->
    maps:is_key(<<"x-proxy-auth">>, Headers) andalso
    maps:is_key(<<"x-proxy-preprocessed">>, Headers).

%% Validate the peer token in an incoming request.
-spec validate_peer_token(binary()) -> ok | {error, invalid_token}.
validate_peer_token(Token) ->
    case authenticate_peer(Token) of
        {ok, _Who} -> ok;
        Error -> Error
    end.

%% authenticate_peer(Token) -> {ok, MemberName} | {ok, shared} | {error, invalid_token}
%% A member's own token (vllm_federation_members) names the caller. This
%% DGX's single FEDERATION_TOKEN, which every peer used before members,
%% still works while federation_accept_shared_token is true (the default,
%% for the switch-over); the caller is then only what it claims to be.
authenticate_peer(<<"callback:", _/binary>> = Token) ->
    %% This proxy's own loopback call, running a partner's request that came
    %% over the callback channel (vllm_callback).
    case vllm_callback:authenticate(Token) of
        {ok, Partner} -> {ok, Partner};
        error -> {error, invalid_token}
    end;
authenticate_peer(Token) when is_binary(Token) ->
    case vllm_federation_members:authenticate(Token) of
        {ok, Name} -> {ok, Name};
        error ->
            OwnToken = own_token(),
            Shared = vllm_config:get(federation_accept_shared_token, true),
            case Shared andalso OwnToken =/= <<>> andalso crypto:hash_equals(
                     crypto:hash(sha256, Token), crypto:hash(sha256, OwnToken)) of
                true  -> {ok, shared};
                false -> {error, invalid_token}
            end
    end;
authenticate_peer(_) ->
    {error, invalid_token}.

%% Return current status of all known peers (for /scheduler endpoint and dashboard).
-spec peer_status() -> [map()].
peer_status() ->
    try
        [peer_to_map(P) || P <- ets:tab2list(?PEERS_TAB)]
    catch
        _:_ -> []
    end.

%% The peers that answer their polls, for vllm_federation_reach:
%% [{Name, LastSchedulerAnswer, RttMs}].
reach_views() ->
    try [{P#peer.name, P#peer.sched, P#peer.rtt_ms}
         || P <- ets:tab2list(?PEERS_TAB), P#peer.status =/= unreachable, map_size(P#peer.sched) > 0]
    catch
        _:_ -> []
    end.

%% peer_link(Name) -> {ok, ConnPid, Token} | {error, Why}: the open
%% connection to a named peer and this DGX's member token for it, for
%% federation tasks (vllm_fed_forward). Release the connection with
%% vllm_peer_conn:release/2 after each use.
peer_link(Name) ->
    try ets:lookup(?PEERS_TAB, Name) of
        [#peer{status = unreachable}] -> {error, unreachable};
        [#peer{parsed = undefined}] -> {error, not_configured};
        [#peer{parsed = Parsed, token = Token}] ->
            case conn(Parsed, vllm_config:get(federation_connect_timeout_ms, 10000)) of
                {ok, Pid} -> {ok, Pid, Token};
                E -> E
            end;
        [] -> {error, unknown_peer}
    catch _:_ -> {error, unknown_peer}
    end.

%% peer_charter_ok(Name) -> boolean(): has this peer's owner signed a charter
%% version this DGX's owner signed too (vllm_charter_accept:peer_ok/2)? An
%% unknown peer has not.
peer_charter_ok(Name) ->
    try ets:lookup(?PEERS_TAB, Name) of
        [P] -> vllm_charter_accept:peer_ok(P#peer.sched, P#peer.parsed);
        [] -> false
    catch _:_ -> false
    end.

%% peer_names() -> [{Name, Status}]: the peers this DGX knows.
peer_names() ->
    try [{N, S} || #peer{name = N, status = S} <- ets:tab2list(?PEERS_TAB)]
    catch _:_ -> []
    end.

%% The certificate pinned for a peer (DER), or undefined (no pin: no
%% encrypted alerts to it).
peer_cert(Name) ->
    try ets:lookup(?PEERS_TAB, Name) of
        [#peer{parsed = #{pin := #{der := Der}}}] -> Der;
        _ -> undefined
    catch _:_ -> undefined
    end.

%% The certificates pinned for a peer (SHA-256), its next one too while a
%% key change is under way: a relay card must name one of them.
peer_pin_shas(Name) ->
    try ets:lookup(?PEERS_TAB, Name) of
        [#peer{parsed = #{pin := #{sha256 := Sha} = Pin}}] ->
            [Sha | [N || #{sha256 := N} <- [maps:get(next, Pin, #{})]]];
        _ -> []
    catch _:_ -> []
    end.

%% post_to_peer(Name, Path, JsonBody) -> ok | {error, Why}: one POST to a
%% peer over its link (pinned TLS, its token), a 2xx answer meaning done.
%% Used for alerts (vllm_federation_alerts); runs in the caller's process.
post_to_peer(Name, Path, Body) ->
    case request_peer(Name, Path, Body) of
        {ok, _} -> ok;
        E -> E
    end.

%% request_peer(Name, Path, JsonBody) -> {ok, ResponseBody} | {error, Why}:
%% one POST to a peer over its link (kept-open connection, pinned TLS, its
%% token); a 2xx answer with its body (vllm_federation_burst).
request_peer(Name, Path, Body) ->
    case catch ets:lookup(?PEERS_TAB, Name) of
        [#peer{parsed = #{host := _} = Parsed, token = Token}] ->
            case conn(Parsed, 10000) of
                {ok, ConnPid} ->
                    Ref = gun:post(ConnPid, Path, [{<<"x-proxy-auth">>, Token},
                                                   {<<"content-type">>, <<"application/json">>}],
                                   Body, #{reply_to => self()}),
                    try gun:await(ConnPid, Ref, 10000) of
                        {response, fin, S, _} when S >= 200, S < 300 -> {ok, <<>>};
                        {response, nofin, S, _} when S >= 200, S < 300 ->
                            case gun:await_body(ConnPid, Ref, 10000) of
                                {ok, RB} -> {ok, RB};
                                E -> E
                            end;
                        {response, _, S, _} -> {error, {http, S}};
                        Other -> {error, Other}
                    catch C:R -> {error, {C, R}}
                    after vllm_peer_conn:release(ConnPid, Ref)
                    end;
                {error, _} = E -> E
            end;
        _ -> {error, unknown_peer}
    end.

%% A poll of every peer now, not at the next tick (their offers changed).
poll_now() ->
    ?MODULE ! poll_now,
    ok.

%% Register a new federation peer at runtime — used by the dashboard's
%% "Add Federation Peer" form and POST /admin/federation-peer. Takes
%% effect immediately: the peer is polled on the next poll_peers tick
%% (within federation_poll_interval_ms) same as any peer loaded from
%% config at startup. Not persisted to sys.config — restarting the proxy
%% forgets peers added this way unless you also add them to config.
-spec add_peer(map()) -> ok | {error, term()}.
add_peer(Raw) ->
    gen_server:call(?MODULE, {add_peer, Raw}).

%% ── gen_server ────────────────────────────────────────────────────────────────

init([]) ->
    Enabled  = vllm_config:get(federation_enabled, false),
    OwnToken = own_token(),
    ets:new(?PEERS_TAB, [named_table, public, set,
                          {keypos, #peer.name},
                          {read_concurrency, true}]),
    ets:new(?CLAIMS_TAB, [named_table, public, set, {write_concurrency, true}]),
    ets:new(?STICKY_TAB, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}]),
    _ = vllm_federation_members:reload(),
    _ = vllm_charter_accept:load(),
    case Enabled of
        false ->
            logger:notice("vllm_federation: disabled (set federation_enabled=true "
                          "and configure federation_peers to enable)"),
            {ok, #state{enabled = false, own_token = OwnToken}};
        true ->
            Peers = load_peers(),
            [ets:insert(?PEERS_TAB, P) || P <- Peers],
            logger:notice("vllm_federation: enabled with ~p peer(s): ~p",
                          [length(Peers), [P#peer.name || P <- Peers]]),
            Ref = erlang:send_after(1000, self(), poll_peers),
            {ok, #state{enabled   = true,
                        own_token = OwnToken,
                        peers     = Peers,
                        poll_timer = Ref}}
    end.

handle_call(peer_status, _From, State) ->
    {reply, peer_status(), State};
handle_call({add_peer, Raw}, _From, #state{peers = Peers} = State) ->
    Peer = make_peer(Raw),
    case Peer#peer.parsed of
        undefined ->
            {reply, {error, invalid_peer_url}, State};
        _ ->
            %% Replace any existing peer with the same name rather than
            %% accumulating duplicates if the same peer is re-added.
            OtherPeers = [P || P <- Peers, P#peer.name =/= Peer#peer.name],
            NewPeers = [Peer | OtherPeers],
            ets:insert(?PEERS_TAB, Peer),
            logger:notice("vllm_federation: peer ~s added at runtime (~s)",
                          [Peer#peer.name, Peer#peer.url]),
            {reply, ok, State#state{peers = NewPeers}}
    end;
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(poll_now, #state{enabled = true, poll_timer = T} = State) ->
    is_reference(T) andalso erlang:cancel_timer(T),
    handle_info(poll_peers, State);
handle_info(poll_peers, #state{enabled = false} = State) ->
    {noreply, State};
handle_info(poll_peers, #state{peers = Peers} = State) ->
    NewPeers = [poll_peer(P) || P <- Peers],
    [ets:insert(?PEERS_TAB, P) || P <- NewPeers],
    %% Each peer's charter versions: an alert when they change (transparency).
    [vllm_charter_accept:observe_peer(P#peer.name, P#peer.sched, P#peer.parsed)
     || P <- NewPeers, P#peer.failures =:= 0],
    %% A fresh status already counts what was sent before it: start over.
    %% Not after a missed poll: the status is the old one, and so are the
    %% claims against it.
    [ets:match_delete(?CLAIMS_TAB, {{P#peer.name, '_'}, '_'})
     || P <- NewPeers, P#peer.failures =:= 0],
    Interval = vllm_config:get(federation_poll_interval_ms, ?POLL_INTERVAL),
    Ref = erlang:send_after(Interval, self(), poll_peers),
    {noreply, State#state{peers = NewPeers, poll_timer = Ref}};

handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% ── Peer loading ──────────────────────────────────────────────────────────────

load_peers() ->
    RawList = vllm_config:get(federation_peers, []) ++ file_peers(),
    [make_peer(R) || R <- RawList].

%% Peers from federation_peers_file (default /app/federation/peers.config:
%% vllm_proxy_otp/federation/, gitignored, mounted read-only), one
%% {peer, #{name, url, token}}. per line, written by
%% maintenance/federation.sh. `token` is the OTHER DGX's own token, a
%% secret, which is why it is not in sys.config (committed).
file_peers() ->
    File = vllm_config:get(federation_peers_file, "/app/federation/peers.config"),
    case file:consult(File) of
        {ok, Terms}     -> [P || {peer, P} <- Terms, is_map(P)];
        {error, enoent} -> [];
        {error, Reason} ->
            logger:error("vllm_federation: cannot read ~s (~p); no peers from it",
                         [File, Reason]),
            []
    end.

%% This DGX's token: FEDERATION_TOKEN from .env (docker-compose.yml passes
%% it), else federation_own_token in sys.config. The committed placeholder
%% counts as unset, so no peer can ever authenticate with it.
own_token() ->
    Token = case os:getenv("FEDERATION_TOKEN") of
        false -> to_bin(vllm_config:get(federation_own_token, <<>>));
        ""    -> to_bin(vllm_config:get(federation_own_token, <<>>));
        Env   -> list_to_binary(Env)
    end,
    case Token of
        <<"CHANGE-ME", _/binary>> -> <<>>;
        _                         -> Token
    end.

%% capacity(SchedulerStatus, ShareSlots, FederationKey) -> what the other
%% DGX may use here right now for one model: the shared slots minus those
%% its requests for that model hold, and only while a slot is free and no
%% local request is waiting (local agents go first).
capacity(#{max_concurrent := Max, in_flight_total := InFlight,
           project_slots := Slots, queue_depth := Queue}, Share, Key) ->
    Used = maps:get(Key, Slots, 0),
    Available = case Queue of
        0 -> max(0, min(Share - Used, Max - InFlight));
        _ -> 0
    end,
    #{<<"share_slots">> => Share, <<"in_use">> => Used, <<"available">> => Available};
capacity(_Status, Share, _Key) ->
    #{<<"share_slots">> => Share, <<"in_use">> => 0, <<"available">> => 0}.

%% offers(SchedulerStatus, Caps) -> the "federation" block of /scheduler.
%% Caps: #{Model => shared slots}. Per model under "models"; the served
%% model's figures also at the top level, for peers that read only those.
offers(Status, Caps) ->
    Models = maps:map(fun(Model, Cap) ->
                              C = capacity(Status, Cap, <<"_federation:", Model/binary>>),
                              %% A model that does not answer lends nothing:
                              %% free slots in front of a stopped vLLM only
                              %% attract requests that fail (vllm_model_health).
                              case vllm_model_health:healthy(Model) of
                                  true  -> C#{<<"healthy">> => true};
                                  false -> C#{<<"available">> => 0, <<"healthy">> => false}
                              end
                      end, Caps),
    Top = maps:get(served_model(), Models, capacity(Status, 0, <<>>)),
    Top#{<<"models">> => Models}.

%% model_down(SchedulerResponse, Model) -> boolean(): the peer said, at its
%% last poll, that it serves Model and it does not answer (its
%% "model_health", from vllm_model_health). A peer that says nothing about
%% the model — not served there, or a peer from before model_health — is
%% not counted as down: the request is tried, as before.
model_down(#{<<"model_health">> := Health}, Model) when is_map(Health) ->
    case maps:get(Model, Health, undefined) of
        #{<<"healthy">> := false} -> true;
        _ -> false
    end;
model_down(_Sched, _Model) ->
    false.

%% availability(SchedulerResponse[, Model]) -> available | busy
%% A current peer reports free shared slots per model ("models"); one from
%% before that, a single figure for its served model; an older one none,
%% so any free slot and an empty queue count.
availability(Map) ->
    availability(Map, served_model()).

availability(#{<<"federation">> := #{<<"models">> := Models}}, Model) when is_map(Models) ->
    case maps:get(Model, Models, undefined) of
        #{<<"available">> := A} when is_integer(A), A > 0 -> available;
        _ -> busy
    end;
availability(#{<<"federation">> := #{<<"available">> := A}}, _Model) when is_integer(A) ->
    case A > 0 of
        true  -> available;
        false -> busy
    end;
availability(Map, _Model) ->
    Sched = maps:get(<<"scheduler">>, Map, Map),
    IF    = maps:get(<<"in_flight_total">>, Sched, 0),
    Max   = maps:get(<<"max_concurrent">>,  Sched, 1),
    Queue = maps:get(<<"queue_depth">>,     Sched, 0),
    case IF < Max andalso Queue =:= 0 of
        true  -> available;
        false -> busy
    end.

make_peer(Raw) ->
    Name  = to_bin(maps:get(name,  Raw, <<"unnamed">>)),
    Url   = to_bin(maps:get(url,   Raw, <<>>)),
    Token = to_bin(maps:get(token, Raw, <<>>)),
    Parsed = case parse_peer_url(Url) of
        {ok, P} -> with_pin(P, maps:get(cert, Raw, undefined), Name);
        {error, _} ->
            logger:warning("vllm_federation: invalid peer URL ~p for ~p",
                           [Url, Name]),
            undefined
    end,
    #peer{name = Name, url = Url, token = Token, parsed = Parsed}.

%% A peer reached over TLS with `cert` (vllm_federation_tls) must show that
%% certificate. One whose cert cannot be read is not used at all, rather
%% than reached without its pin. A cert on an http:// url is a mistake.
with_pin(Parsed, undefined, _Name) ->
    Parsed;
with_pin(#{transport := T} = Parsed, Cert, Name) when T =:= tls; T =:= callback ->
    Dir  = filename:dirname(vllm_config:get(federation_peers_file, "/app/federation/peers.config")),
    File = filename:absname(maybe_list(Cert), Dir),
    case vllm_federation_tls:load_pin(File) of
        {ok, Pin} -> Parsed#{pin => Pin};
        {error, Reason} ->
            logger:error("vllm_federation: peer ~s: certificate ~s unusable (~p); peer not used",
                         [Name, File, Reason]),
            undefined
    end;
with_pin(_Parsed, _Cert, Name) ->
    logger:error("vllm_federation: peer ~s has a cert but an http:// url; peer not used", [Name]),
    undefined.

parse_peer_url(Url) when is_binary(Url) ->
    parse_peer_url(binary_to_list(Url));
parse_peer_url("callback://" ++ Name) ->
    %% A DGX behind NAT, reached over the channel it opens (vllm_callback).
    {ok, #{transport => callback, name => list_to_binary(Name)}};
parse_peer_url(Url) when is_list(Url) ->
    case uri_string:parse(Url) of
        #{host := Host} = URI ->
            Scheme    = maps:get(scheme, URI, "http"),
            Transport = case Scheme of "https" -> tls; _ -> tcp end,
            DefPort   = case Transport of tls -> 443; tcp -> 8002 end,
            Port      = maps:get(port, URI, DefPort),
            {ok, #{host => maybe_list(Host), port => Port, transport => Transport}};
        {error, Reason, _} ->
            {error, {url_parse_error, Reason}}
    end.

%% ── Peer polling ─────────────────────────────────────────────────────────────

-ifdef(TEST).
peer_state(#peer{status = S, failures = F}) -> {S, F}.
with_status(Peer, S) -> Peer#peer{status = S}.
with_sched(Peer, Sched) -> Peer#peer{sched = Sched}.
%% The tables init/1 makes, for tests that do not start the server.
tables() ->
    ets:new(?PEERS_TAB, [named_table, public, set, {keypos, #peer.name}]),
    ets:new(?CLAIMS_TAB, [named_table, public, set]),
    ets:new(?STICKY_TAB, [named_table, public, set]),
    ok.
-endif.

-define(MAX_MISSED, 3).

%% poll_peer(Peer) -> Peer, its status from this poll. A failed poll keeps
%% the last known status until ?MAX_MISSED polls in a row have failed: a
%% request sent meanwhile to a peer that is really gone still falls back to
%% this DGX (overflow) or gets a 503 (a placed model), so the cost of
%% waiting is small, and the cost of not waiting was a 503 for one lost
%% packet. last_checked_at stays at the last answer, so /federation shows
%% how stale the status is.
poll_peer(#peer{parsed = undefined} = Peer) ->
    Peer#peer{status = unreachable};
poll_peer(#peer{name = Name, failures = Failures, status = Status} = Peer) ->
    case poll_once(Peer) of
        {ok, Polled} ->
            Failures >= ?MAX_MISSED andalso
                logger:notice("vllm_federation: peer ~s answers again (~s)",
                              [Name, Polled#peer.status]),
            Polled#peer{failures = 0};
        {error, Reason} ->
            Missed = Failures + 1,
            (Missed =:= 1 orelse Missed =:= ?MAX_MISSED) andalso
                logger:warning("vllm_federation: peer ~s did not answer its poll (~p), "
                               "~b in a row~s",
                               [Name, Reason, Missed,
                                case Missed >= ?MAX_MISSED of
                                    true  -> "; unreachable until it answers";
                                    false -> ""
                                end]),
            case Missed >= ?MAX_MISSED orelse Status =:= unreachable of
                true  -> Peer#peer{status = unreachable, failures = Missed};
                false -> Peer#peer{failures = Missed}
            end
    end.

poll_once(#peer{parsed = #{transport := callback}, name = Name} = Peer) ->
    %% Not polled: its status comes with its own poll on the callback channel.
    case vllm_callback:snapshot(Name) of
        {ok, Map} -> parse_scheduler_response(Peer, jiffy:encode(Map), erlang:system_time(second));
        none -> {error, no_callback_channel}
    end;
poll_once(#peer{parsed = Parsed, token = Token} = Peer) ->
    Now = erlang:system_time(second),
    try conn(Parsed, 2000) of
        {ok, ConnPid} ->
            T0 = erlang:monotonic_time(millisecond),
            %% With the ids of relay cards it named last time that this DGX
            %% lacks (vllm_relay): each card travels once.
            Ref = gun:get(ConnPid, "/scheduler" ++ vllm_relay:missing(Peer#peer.sched),
                          [{<<"x-proxy-auth">>, Token}], #{reply_to => self()}),
            try
                case gun:await(ConnPid, Ref, 5000) of
                    {response, nofin, 200, _} ->
                        Rtt = erlang:monotonic_time(millisecond) - T0,
                        {ok, Body} = gun:await_body(ConnPid, Ref, 5000),
                        parse_scheduler_response(Peer#peer{rtt_ms = smooth(Peer#peer.rtt_ms, Rtt)}, Body, Now);
                    {response, _, Code, _} ->
                        {error, {http, Code}};
                    Other ->
                        {error, Other}
                end
            after
                vllm_peer_conn:release(ConnPid, Ref)
            end;
        {error, Reason} ->
            {error, Reason}
    catch
        Class:Reason ->
            {error, {Class, Reason}}
    end.

smooth(0, New) -> New;
smooth(Old, New) -> round(0.7 * Old + 0.3 * New).

parse_scheduler_response(Peer, Body, Now) ->
    try
        Map = jiffy:decode(Body, [return_maps]),
        Sched = maps:get(<<"scheduler">>, Map, Map),
        IF    = maps:get(<<"in_flight_total">>, Sched, 0),
        Max   = maps:get(<<"max_concurrent">>,  Sched, 1),
        Queue = maps:get(<<"queue_depth">>,     Sched, 0),
        Status = availability(Map),
        vllm_relay:observe(Peer#peer.name, Map, Now),
        vllm_charter:watch_peer(Peer#peer.name, Map),
        {ok, Peer#peer{status          = Status,
                       sched           = Map,
                       in_flight       = IF,
                       max_concurrent  = Max,
                       queue_depth     = Queue,
                       last_checked_at = Now}}
    catch
        _:_ ->
            {error, bad_scheduler_response}
    end.

%% ── HTTP helpers ─────────────────────────────────────────────────────────────

gun_opts(#{transport := tls, pin := Pin}, Timeout) ->
    #{transport => tls,
      tls_opts  => vllm_federation_tls:client_opts(Pin),
      retry     => 0,
      connect_timeout => Timeout};
gun_opts(#{transport := Transport}, Timeout) ->
    gun_opts(Transport, Timeout);
gun_opts(tls, Timeout) ->
    #{transport => tls,
      tls_opts  => [{verify, verify_peer},
                    {cacerts, public_key:cacerts_get()}],
      retry     => 0,
      connect_timeout => Timeout};
gun_opts(tcp, Timeout) ->
    #{transport => tcp, retry => 0, connect_timeout => Timeout}.

peer_headers(Token, ReqHeaders) ->
    %% Forward original headers (content-type, authorization, etc.)
    %% but add our peer auth markers so the receiving proxy knows to
    %% skip preprocessing and re-federation.
    Base = [{K, V} || {K, V} <- ReqHeaders,
                      K =/= <<"x-proxy-auth">>,
                      K =/= <<"x-proxy-preprocessed">>],
    From = case vllm_federation_ledger:self_name() of
               <<>> -> [];
               Name -> [{<<"x-proxy-from">>, Name}]   % the peer credits what it gives to us
           end,
    %% The charter versions this DGX accepted, signed (vllm_charter_accept):
    %% the receiving DGX checks them before running the request.
    Charter = vllm_charter_accept:outbound_headers(),
    [{<<"x-proxy-auth">>,        Token},
     {<<"x-proxy-preprocessed">>, <<"1">>}
     | From ++ Charter ++ [{K, V} || {K, V} <- Base, K =/= <<"x-proxy-from">>,
                                     K =/= <<"x-fed-charter">>, K =/= <<"x-fed-charter-acceptance">>]].

peer_to_map(P) ->
    #{name           => P#peer.name,
      url            => P#peer.url,
      rtt_ms         => P#peer.rtt_ms,
      %% The charter versions it accepted, verified with its pinned
      %% certificate, and those this DGX shares with it.
      charter        => vllm_charter_accept:peer_status(P#peer.sched, P#peer.parsed),
      %% What it advertises as reachable through it (vllm_federation_reach).
      reachable      => maps:get(<<"reachable">>, maps:get(<<"federation">>, P#peer.sched, #{}), #{}),
      %% The certificate it must show (SHA-256), when pinned.
      tls_pin        => case P#peer.parsed of
                            #{pin := #{sha256 := Sha}} -> Sha;
                            _ -> null
                        end,
      status         => P#peer.status,
      in_flight      => P#peer.in_flight,
      max_concurrent => P#peer.max_concurrent,
      queue_depth    => P#peer.queue_depth,
      last_checked_s => P#peer.last_checked_at,
      %% Free shared slots per model, from its last /scheduler answer.
      offers         => maps:map(fun(_Model, C) -> maps:get(<<"available">>, C, 0) end,
                                 maps:get(<<"models">>,
                                          maps:get(<<"federation">>, P#peer.sched, #{}), #{})),
      %% Each model the peer serves: does it answer (its model_health)?
      models         => maps:map(fun(_Model, H) -> maps:get(<<"healthy">>, H, true) end,
                                 maps:get(<<"model_health">>, P#peer.sched, #{})),
      %% Names that are only aliases of another model there: alias => model.
      model_aliases  => maps:from_list([{M, A} || {M, #{<<"alias_of">> := A}}
                                                    <- maps:to_list(maps:get(<<"model_health">>, P#peer.sched, #{})),
                                                is_binary(A)]),
      %% What the peer counts for us (its "ledger" entry under our name):
      %% given = it ran for us, received = we ran for it.
      ledger         => maps:get(vllm_federation_ledger:self_name(),
                                 maps:get(<<"ledger">>, P#peer.sched, #{}), null)}.

served_model() ->
    to_bin(vllm_config:get(vllm_served_model_name, "Qwen3-Coder-Next")).

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L)   -> list_to_binary(L);
to_bin(A) when is_atom(A)   -> atom_to_binary(A, utf8).

maybe_list(B) when is_binary(B) -> binary_to_list(B);
maybe_list(L) -> L.
