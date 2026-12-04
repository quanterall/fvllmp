%%% vllm_federation_alerts — alerts that DGXs pass to each other, with no
%%% outside service (docs/FEDERATION-DESIGN.md; the owner's decisions of
%%% 2026-11-01: dashboard, email and ntfy for people; every owner paired with
%%% the DGX concerned is told).
%%%
%%% Why: twice a DGX was down for days and nobody knew (2026-10-12..18 and
%%% 10-18..30): its alerts went only to its own journal, and a DGX that is
%%% down cannot report itself. Its peers poll it every 5 s, so they do.
%%%
%%% Two kinds of event:
%%%   - about a peer, seen here: silent (peer_down), a model of it down
%%%     (peer_model_down), no charter version in common while required
%%%     (charter_mismatch). Raised after a grace period (5 min), resolved
%%%     when it is over. Goes to this DGX's own inbox, and is queued for the
%%%     peer concerned, so its owner learns what was seen once it is back.
%%%   - about this DGX itself (POST /alerts/local, from fedwatch and netwatch:
%%%     a reboot, a service down, the uplink): to the own inbox and to every
%%%     peer, so every partner's owner sees it.
%%%
%%% Between DGXs an alert is encrypted for the receiving DGX and signed by
%%% the sender (vllm_alert_crypto), sent over the pinned-TLS link to POST
%%% /federation/alerts with the member token. Not delivered: kept and
%%% retried with back-off for 72 h (outbox, saved with the inbox in
%%% /app/state). The inbox groups one event seen by several DGXs into one
%%% incident (GET /federation/alerts; the dashboard's Alerts tab).
%%%
%%% Only status is ever sent: no prompt, no project content.
-module(vllm_federation_alerts).
-behaviour(gen_server).

-export([start_link/0, raise_local/1, receive_envelope/2, incidents/0, ack/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-export([watch/4, alert/6, group/1, next_try/2]).

-define(SAVE_FILE, "/app/state/federation_alerts.term").
-define(MAX_INBOX, 1000).

%% ── API ─────────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% An event about this DGX itself: #{type, severity, text[, key, state]}.
-spec raise_local(map()) -> ok | {error, term()}.
raise_local(Event) ->
    gen_server:call(?MODULE, {local, Event}, 10000).

%% An envelope from member Member (named by its token).
-spec receive_envelope(binary(), map()) -> ok | {error, atom()}.
receive_envelope(Member, Envelope) ->
    gen_server:call(?MODULE, {receive_envelope, Member, Envelope}, 10000).

-spec incidents() -> map().
incidents() ->
    gen_server:call(?MODULE, incidents, 10000).

%% Acknowledge incidents (their keys), or all.
-spec ack(all | [binary()]) -> ok.
ack(Keys) ->
    gen_server:call(?MODULE, {ack, Keys}, 10000).

%% ── gen_server ──────────────────────────────────────────────────────────────

init([]) ->
    S0 = #{inbox => #{}, outbox => [], watch => #{}, acked => #{}},
    S = case file:read_file(save_file()) of
            {ok, Bin} ->
                try binary_to_term(Bin, [safe]) of
                    #{inbox := _} = Saved -> maps:merge(S0, Saved);
                    _ -> S0
                catch _:_ -> S0
                end;
            _ -> S0
        end,
    self() ! tick,
    {ok, S#{flushing => false}}.

handle_call({local, Event}, _From, S) ->
    case local_alert(Event) of
        {ok, Alert} ->
            Peers = [N || #{name := N} <- peers()],
            {reply, ok, save(deliver(Alert, Peers, S))};
        {error, _} = E ->
            {reply, E, S}
    end;
handle_call({receive_envelope, Member, Env}, _From, S) ->
    case open_envelope(Member, Env) of
        {ok, Alert} ->
            {reply, ok, save(store(Alert#{<<"via">> => Member}, S))};
        {error, Why} = E ->
            logger:warning("vllm_federation_alerts: alert from ~s refused (~p)", [Member, Why]),
            {reply, E, S}
    end;
handle_call(incidents, _From, #{inbox := In, acked := Acked} = S) ->
    Groups = [G#{<<"acked">> => maps:is_key(maps:get(<<"key">>, G), Acked)} || G <- group(maps:values(In))],
    Unacked = length([G || #{<<"state">> := <<"open">>, <<"acked">> := false} = G <- Groups]),
    {reply, #{<<"incidents">> => Groups, <<"open_unacked">> => Unacked,
              <<"outbox">> => length(maps:get(outbox, S))}, S};
handle_call({ack, all}, _From, #{inbox := In} = S) ->
    Acked = maps:from_list([{maps:get(<<"key">>, A), true} || A <- maps:values(In)]),
    {reply, ok, save(S#{acked := Acked})};
handle_call({ack, Keys}, _From, #{acked := Acked} = S) when is_list(Keys) ->
    {reply, ok, save(S#{acked := maps:merge(Acked, maps:from_list([{K, true} || K <- Keys, is_binary(K)]))})};
handle_call(_Msg, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(tick, S) ->
    erlang:send_after(vllm_config:get(alerts_check_interval_ms, 30000), self(), tick),
    %% Certificates near their expiry (hourly; vllm_cert_watch).
    _ = spawn(fun() -> catch vllm_cert_watch:check() end),
    S1 = case vllm_config:get(federation_enabled, false) of
             true ->
                 {Watch, Events} = watch(peers(), maps:get(watch, S), now_s(), thresholds()),
                 lists:foldl(fun({Peer, Alert}, Acc) -> deliver(Alert, [Peer], Acc) end,
                             S#{watch := Watch}, Events);
             false -> S
         end,
    {noreply, flush(prune(save(S1)))};
handle_info({flushed, Done}, #{outbox := Out} = S) ->
    Now = now_s(),
    Out1 = lists:filtermap(
             fun(#{id := Id} = E) ->
                     case maps:get(Id, Done, undefined) of
                         ok -> false;
                         undefined -> {true, E};
                         {error, _} -> {true, E#{attempts => maps:get(attempts, E) + 1,
                                                 next_at => next_try(maps:get(attempts, E), Now)}}
                     end
             end, Out),
    {noreply, save(S#{outbox := Out1, flushing := false})};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, S) -> _ = save(S), ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% ── Watching the peers (pure) ───────────────────────────────────────────────

%% watch(Peers, Watch, Now, Thresholds) -> {Watch1, [{PeerName, Alert}]}
%% Peers: vllm_federation:peer_status/0 maps. A condition is raised once it
%% has lasted its threshold, and resolved (once) when it is over.
watch(Peers, Watch, Now, #{peer_down := TDown, model_down := TModel}) ->
    Self = self_name(),
    Conds = lists:flatmap(
              fun(#{name := N} = P) ->
                      Down = [{{N, <<"peer_down">>}, TDown,
                               <<"critical">>, [N, " does not answer its polls"]}
                              || maps:get(status, P, available) =:= unreachable],
                      Models = case maps:get(status, P, available) of
                                   unreachable -> [];
                                   _ -> model_down_conditions(N, P, TModel)
                               end,
                      %% Only for a peer that answers: an unreachable one has no
                      %% verified charter by definition (peer_down covers it;
                      %% a false charter_mismatch for a silent dgx-b, 2026-11-12).
                      Charter = case P of
                                    #{status := unreachable} -> [];
                                    #{charter := #{<<"ok">> := false}} ->
                                        [{{N, <<"charter_mismatch">>}, 0, <<"warning">>,
                                          [N, " and this DGX have no charter version in common; no work between them"]}];
                                    _ -> []
                                end,
                      Down ++ Models ++ Charter
              end, Peers),
    Active = maps:from_list([{K, C} || {K, _, _, _} = C <- Conds]),
    %% Conditions that are on: start, or raise once their threshold passed.
    {W1, Raised} = maps:fold(
                     fun(K = {Peer, Type}, {K, T, Sev, Text}, {W, Ev}) ->
                             case maps:get(K, W, undefined) of
                                 undefined when T =< 0 ->
                                     A = alert(Self, Peer, Type, Sev, iolist_to_binary(Text), Now),
                                     {W#{K => #{since => Now, raised => A}}, [{Peer, A} | Ev]};
                                 undefined ->
                                     {W#{K => #{since => Now, raised => false}}, Ev};
                                 #{since := Since, raised := false} when Now - Since >= T ->
                                     A = alert(Self, Peer, Type, Sev, iolist_to_binary(Text), Since),
                                     {W#{K => #{since => Since, raised => A}}, [{Peer, A} | Ev]};
                                 _ ->
                                     {W, Ev}
                             end
                     end, {Watch, []}, Active),
    %% Conditions that ended: resolve those that were raised; forget the rest.
    {W2, Resolved} = maps:fold(
                       fun(K = {Peer, _}, V, {W, Ev}) ->
                               case maps:is_key(K, Active) of
                                   true -> {W, Ev};
                                   false ->
                                       W0 = maps:remove(K, W),
                                       case V of
                                           #{raised := #{} = A} ->
                                               R = A#{<<"state">> => <<"resolved">>, <<"resolved_at">> => Now,
                                                      <<"created">> => Now,
                                                      <<"id">> => id([maps:get(<<"id">>, A), "resolved"])},
                                               {W0, [{Peer, R} | Ev]};
                                           _ -> {W0, Ev}
                                       end
                               end
                       end, {W1, []}, W1),
    {W2, lists:reverse(Raised) ++ lists:reverse(Resolved)}.

%% One condition per model actually served that is down; its aliases (other
%% names for the same model, "alias_of" in the peer's model_health) are
%% named in the text, not alerted on their own. A peer from before aliases
%% were reported: one per name, as before.
model_down_conditions(N, P, TModel) ->
    Down = lists:sort([M || {M, false} <- maps:to_list(maps:get(models, P, #{})), is_binary(M)]),
    Aliases = maps:get(model_aliases, P, #{}),
    Primary = fun(M) -> case maps:get(M, Aliases, undefined) of
                            A when is_binary(A) -> case lists:member(A, Down) of true -> A; false -> M end;
                            _ -> M
                        end end,
    Groups = lists:foldl(fun(M, Acc) -> maps:update_with(Primary(M), fun(L) -> [M | L] end, [M], Acc) end,
                         #{}, Down),
    [{{N, <<"peer_model_down:", Pm/binary>>}, TModel, <<"warning">>,
      [Pm, case lists:sort(Names) -- [Pm] of
               [] -> "";
               Also -> [" (also served as ", lists:join(", ", Also), ")"]
           end, " on ", N, " does not answer"]}
     || {Pm, Names} <- maps:to_list(Groups)].

%% alert(Observer, About, Type, Severity, Text, Since) -> alert map
alert(Observer, About, Type, Severity, Text, Since) ->
    #{<<"id">>       => id([Observer, About, Type, integer_to_binary(Since)]),
      <<"key">>      => iolist_to_binary([About, $|, Type]),
      <<"type">>     => Type, <<"severity">> => Severity,
      <<"about">>    => About, <<"observer">> => Observer,
      <<"since">>    => Since, <<"created">> => now_s(),
      <<"text">>     => Text, <<"state">> => <<"open">>}.

%% group(Alerts) -> incidents: one per key (about|type) and episode; the
%% observers that saw it, open while any of them says open.
group(Alerts) ->
    ByKey = lists:foldl(fun(#{<<"key">> := K} = A, Acc) ->
                                maps:update_with(K, fun(L) -> [A | L] end, [A], Acc)
                        end, #{}, Alerts),
    Incidents = maps:fold(
                  fun(K, L, Acc) ->
                          %% Latest word per observer.
                          Latest = maps:values(lists:foldl(
                                     fun(#{<<"observer">> := O, <<"created">> := C} = A, M) ->
                                             case maps:get(O, M, undefined) of
                                                 #{<<"created">> := C0} when C0 > C -> M;
                                                 _ -> M#{O => A}
                                             end
                                     end, #{}, L)),
                          Open = [A || #{<<"state">> := <<"open">>} = A <- Latest],
                          [First | _] = lists:sort(fun(A, B) -> maps:get(<<"since">>, A) =< maps:get(<<"since">>, B) end, Latest),
                          [#{<<"key">> => K,
                             <<"about">> => maps:get(<<"about">>, First),
                             <<"type">> => maps:get(<<"type">>, First),
                             <<"severity">> => maps:get(<<"severity">>, First),
                             <<"text">> => maps:get(<<"text">>, First),
                             <<"since">> => maps:get(<<"since">>, First),
                             <<"state">> => case Open of [] -> <<"resolved">>; _ -> <<"open">> end,
                             <<"observers">> => lists:usort([maps:get(<<"observer">>, A) || A <- Latest]),
                             <<"updated">> => lists:max([maps:get(<<"created">>, A) || A <- Latest])} | Acc]
                  end, [], ByKey),
    lists:sort(fun(A, B) -> maps:get(<<"updated">>, A) >= maps:get(<<"updated">>, B) end, Incidents).

%% Retry delay: 30 s doubling, at most 30 min.
next_try(Attempts, Now) ->
    Now + min(1800, 30 bsl min(Attempts, 6)).

%% ── Internal ────────────────────────────────────────────────────────────────

thresholds() ->
    #{peer_down  => vllm_config:get(alerts_peer_down_after_s, 300),
      model_down => vllm_config:get(alerts_model_down_after_s, 300)}.

peers() ->
    try vllm_federation:peer_status() catch _:_ -> [] end.

local_alert(#{<<"type">> := Type, <<"text">> := Text} = E) when is_binary(Type), is_binary(Text),
                                                               byte_size(Type) =< 64, byte_size(Text) =< 2000 ->
    Self = self_name(),
    Sev = case maps:get(<<"severity">>, E, <<"warning">>) of
              S when S =:= <<"info">>; S =:= <<"warning">>; S =:= <<"critical">> -> S;
              _ -> <<"warning">>
          end,
    Since = case maps:get(<<"since">>, E, undefined) of
                N when is_integer(N) -> N;
                _ -> now_s()
            end,
    A0 = alert(Self, Self, Type, Sev, Text, Since),
    A1 = case maps:get(<<"key">>, E, undefined) of
             K when is_binary(K), byte_size(K) =< 128 -> A0#{<<"key">> => iolist_to_binary([Self, $|, K])};
             _ -> A0
         end,
    case maps:get(<<"state">>, E, <<"open">>) of
        <<"resolved">> -> {ok, A1#{<<"state">> => <<"resolved">>,
                                   <<"id">> => id([maps:get(<<"id">>, A1), "resolved", integer_to_binary(now_s())])}};
        _ -> {ok, A1}
    end;
local_alert(_) ->
    {error, bad_event}.

%% Into the own inbox (and to the owner's sinks), and queued for each peer.
deliver(Alert, Peers, #{outbox := Out} = S) ->
    S1 = store(Alert, S),
    Self = self_name(),
    New = [#{id => iolist_to_binary([maps:get(<<"id">>, Alert), $>, P]), to => P, alert => Alert,
             attempts => 0, next_at => 0, created => now_s()}
           || P <- Peers, P =/= Self, P =/= <<>>],
    S1#{outbox := Out ++ New}.

store(#{<<"id">> := Id} = Alert, #{inbox := In} = S) ->
    case maps:is_key(Id, In) of
        true -> S;
        false ->
            notify(Alert),
            S#{inbox := In#{Id => Alert#{<<"received">> => now_s()}}}
    end.

%% People: the dashboard reads the inbox; email and ntfy follow (A3).
notify(#{<<"severity">> := Sev, <<"text">> := Text, <<"state">> := State, <<"observer">> := O}) ->
    logger:notice("vllm_federation_alerts: [~s] ~s (~s, seen by ~s)", [Sev, Text, State, O]).

open_envelope(Member, Env) when is_binary(Member), is_map(Env) ->
    case {member_cert(Member), vllm_alert_crypto:own_key()} of
        {undefined, _} -> {error, no_certificate_for_member};
        {_, undefined} -> {error, no_own_key};
        {Cert, Key} ->
            case vllm_alert_crypto:open(Env, self_name(), Cert, Key) of
                {ok, Plain} ->
                    try jiffy:decode(Plain, [return_maps]) of
                        #{<<"id">> := Id, <<"key">> := K, <<"type">> := _, <<"text">> := _,
                          <<"state">> := _, <<"observer">> := _, <<"since">> := _, <<"created">> := _} = A
                          when is_binary(Id), is_binary(K) -> {ok, A};
                        _ -> {error, bad_alert}
                    catch _:_ -> {error, bad_alert}
                    end;
                E -> E
            end
    end;
open_envelope(_, _) ->
    {error, malformed}.

%% Sends what is due, in a separate process (a slow peer must not hold the
%% inbox up); the results come back as {flushed, #{Id => ok | {error, _}}}.
flush(#{flushing := Since} = S) when is_integer(Since) ->
    case now_s() - Since > 300 of
        true -> flush(S#{flushing := false});
        false -> S
    end;
flush(#{outbox := []} = S) -> S;
flush(#{outbox := Out} = S) ->
    Now = now_s(),
    Due = [E || #{next_at := T} = E <- Out, T =< Now],
    case Due of
        [] -> S;
        _ ->
            Me = self(),
            Self = self_name(),
            Key = vllm_alert_crypto:own_key(),
            %% Each send is guarded, so a reply always comes back; and if it
            %% does not (killed), the next tick after 5 min tries again.
            spawn(fun() ->
                          Done = maps:from_list(
                                   [{Id, try send(Self, To, A, Key) catch C:R -> {error, {C, R}} end}
                                    || #{id := Id, to := To, alert := A} <- Due]),
                          Me ! {flushed, Done}
                  end),
            S#{flushing := Now}
    end.

send(_Self, _To, _A, undefined) ->
    {error, no_own_key};
send(Self, To, Alert, Key) ->
    case vllm_federation:peer_cert(To) of
        undefined -> {error, no_pinned_certificate};
        Cert ->
            Env = vllm_alert_crypto:seal(jiffy:encode(Alert), Self, To, Cert, Key),
            vllm_federation:post_to_peer(To, <<"/federation/alerts">>, jiffy:encode(Env))
    end.

%% Outbox entries older than 72 h, and inbox entries beyond the newest
%% ?MAX_INBOX or resolved for 30 days, go.
prune(#{outbox := Out, inbox := In} = S) ->
    Now = now_s(),
    Ttl = 3600 * vllm_config:get(alerts_ttl_h, 72),
    Out1 = [E || #{created := C} = E <- Out, Now - C =< Ttl],
    Keep = lists:sublist(lists:sort(fun({_, A}, {_, B}) -> maps:get(<<"received">>, A, 0) >= maps:get(<<"received">>, B, 0) end,
                                    [{Id, A} || {Id, A} <- maps:to_list(In),
                                                not (maps:get(<<"state">>, A) =:= <<"resolved">>
                                                     andalso Now - maps:get(<<"received">>, A, Now) > 30 * 86400)]),
                         ?MAX_INBOX),
    S#{outbox := Out1, inbox := maps:from_list(Keep)}.

save(S) ->
    Keep = maps:with([inbox, outbox, watch, acked], S),
    _ = file:write_file(save_file(), term_to_binary(Keep)),
    S.

save_file() -> vllm_config:get(alerts_state_file, ?SAVE_FILE).

member_cert(Member) ->
    Dir = filename:dirname(vllm_config:get(federation_peers_file, "/app/federation/peers.config")),
    case vllm_federation_tls:load_pin(filename:join([Dir, "tls", "peers", <<Member/binary, ".crt">>])) of
        {ok, #{der := Der}} -> Der;
        _ -> undefined
    end.

self_name() ->
    case vllm_federation_ledger:self_name() of
        <<>> -> <<"this-dgx">>;
        N -> N
    end.

id(Parts) ->
    binary:part(binary:encode_hex(crypto:hash(sha256, iolist_to_binary(lists:join($|, Parts))), lowercase), 0, 24).

now_s() -> erlang:system_time(second).
