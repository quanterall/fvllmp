%%% vllm_handler — cowboy_handler for all routes.
%%%
%%%   GET  /health  — proxy + vLLM + memory backend liveness
%%%   GET  /stats   — counters from vllm_stats + active session count
%%%   *    /...     — proxied to vLLM, with preprocessing for /v1/messages
-module(vllm_handler).

-export([init/2]).
%% Exported for testing/diagnostics — pure helper functions used to build
%% compact, loggable summaries of request maps on crash fallback, and to
%% record real token usage from vLLM responses.
-export([request_summary/1, term_shape/1, record_usage_from_body/1,
         record_usage_from_body/2, merge_seen/2, scan_sse_chunk/2,
         result_to_json/1, reload_result_to_json/1]).

-define(HOP_BY_HOP, [
    <<"connection">>, <<"keep-alive">>, <<"proxy-authenticate">>,
    <<"proxy-authorization">>, <<"te">>, <<"trailers">>,
    <<"transfer-encoding">>, <<"upgrade">>, <<"content-encoding">>,
    <<"host">>, <<"content-length">>
]).

%% ── Entry point ───────────────────────────────────────────────────────────────
%% Final safety net: ANY uncaught crash in any route returns a JSON 500
%% instead of cowboy's default empty-body 500. This is what Claude Code
%% saw as "API error: 500 (no body)" — now it gets a body with the error
%% class/reason, and the full stacktrace goes to the logs.
init(Req0, State) ->
    try
        dispatch(Req0, State)
    catch
        Class:Reason:Stacktrace ->
            logger:error("vllm_handler: unhandled crash in route ~p (~p:~p)~n"
                         "stacktrace: ~p",
                         [maps:get(route, State, unknown), Class, Reason, Stacktrace]),
            vllm_stats:increment(request_crashes),
            ErrBody = jiffy:encode(#{
                <<"type">>  => <<"error">>,
                <<"error">> => #{
                    <<"type">>    => <<"internal_error">>,
                    <<"message">> => iolist_to_binary(
                        io_lib:format("proxy crash: ~p:~p", [Class, Reason]))
                }
            }),
            Req = cowboy_req:reply(500, #{<<"content-type">> => <<"application/json">>},
                                   ErrBody, Req0),
            {ok, Req, State}
    end.

dispatch(Req0, #{route := health} = State) ->
    handle_health(Req0, State);
dispatch(Req0, #{route := stats} = State) ->
    handle_stats(Req0, State);
%% Registered in vllm_proxy_app but never dispatched until 2026-10-31: every
%% scrape crashed here with function_clause (a 500).
dispatch(Req0, #{route := metrics_prometheus} = State) ->
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"text/plain; version=0.0.4">>},
                           vllm_upstream:metrics_prometheus(), Req0),
    {ok, Req, State};
dispatch(Req0, #{route := sessions} = State) ->
    handle_sessions(Req0, State);
dispatch(Req0, #{route := vllm_status} = State) ->
    handle_vllm_status(Req0, State);
dispatch(Req0, #{route := vllm_start} = State) ->
    handle_vllm_ctl(Req0, State, fun vllm_proc:start_vllm/0);
dispatch(Req0, #{route := vllm_stop} = State) ->
    handle_vllm_ctl(Req0, State, fun vllm_proc:stop_vllm/0);
dispatch(Req0, #{route := vllm_restart} = State) ->
    handle_vllm_ctl(Req0, State, fun vllm_proc:restart_vllm/0);
dispatch(Req0, #{route := vllm_log} = State) ->
    handle_vllm_log(Req0, State);
dispatch(Req0, #{route := admin_reload} = State) ->
    handle_admin_reload(Req0, State);
dispatch(Req0, #{route := scheduler} = State) ->
    handle_scheduler(Req0, State);
dispatch(Req0, #{route := api_resource_stats} = State) ->
    handle_api_resource_stats(Req0, State);
dispatch(Req0, #{route := federation_alerts} = State) ->
    handle_federation_alerts(Req0, State);
dispatch(Req0, #{route := federation_burst} = State) ->
    handle_federation_burst(Req0, State);
dispatch(Req0, #{route := federation_messages} = State) ->
    handle_federation_messages(Req0, State);
dispatch(Req0, #{route := route_search} = State) ->
    handle_route_search(Req0, State, incoming_search);
dispatch(Req0, #{route := route_found} = State) ->
    handle_route_search(Req0, State, incoming_found);
dispatch(Req0, #{route := messages} = State) ->
    handle_messages(Req0, State);
dispatch(Req0, #{route := charter_observe} = State) ->
    handle_charter_observe(Req0, State);
dispatch(Req0, #{route := charter_task} = State) ->
    handle_charter_task(Req0, State);
dispatch(Req0, #{route := ledger_task} = State) ->
    handle_ledger_task(Req0, State);
dispatch(Req0, #{route := charter_override} = State) ->
    handle_charter_override(Req0, State);
dispatch(Req0, #{route := charter_review} = State) ->
    handle_charter_review(Req0, State);
dispatch(Req0, #{route := alerts_local} = State) ->
    handle_alerts_local(Req0, State);
dispatch(Req0, #{route := alerts_ack} = State) ->
    handle_alerts_ack(Req0, State);
dispatch(Req0, #{route := federation_ledger} = State) ->
    handle_federation_ledger(Req0, State);
dispatch(Req0, #{route := federation} = State) ->
    handle_federation(Req0, State);
dispatch(Req0, #{route := routing_targets} = State) ->
    handle_routing_targets(Req0, State);
dispatch(Req0, #{route := admin_project_quota} = State) ->
    handle_admin_project_quota(Req0, State);
dispatch(Req0, #{route := projects} = State) ->
    handle_projects(Req0, State);
dispatch(Req0, #{route := admin_profiles} = State) ->
    handle_admin_profiles(Req0, State);
dispatch(Req0, #{route := admin_max_concurrent} = State) ->
    handle_admin_max_concurrent(Req0, State);
dispatch(Req0, #{route := admin_federation_reserve} = State) ->
    handle_admin_federation_reserve(Req0, State);
dispatch(Req0, #{route := admin_federation_peer} = State) ->
    handle_admin_federation_peer(Req0, State);
dispatch(Req0, #{route := dashboard} = State) ->
    handle_dashboard(Req0, State);
dispatch(Req0, #{route := proxy} = State) ->
    handle_proxy(Req0, State).

%% ── /health ───────────────────────────────────────────────────────────────────

handle_health(Req0, State) ->
    VllmStatus = case vllm_upstream:request(get, <<"/health">>, [], <<>>) of
        {ok, S, _H, _B} -> S;
        {stream, ConnPid, _SR, S, _H} -> gun:close(ConnPid), S;
        {error, Reason} -> {error, Reason}
    end,
    MemoryStatus = vllm_memory:status(),
    Body = jiffy:encode(#{
        <<"proxy">>  => <<"ok">>,
        <<"vllm">>   => term_to_json(VllmStatus),
        <<"memory">> => term_to_json(MemoryStatus)
    }),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

%% ── /stats ────────────────────────────────────────────────────────────────────

handle_stats(Req0, State) ->
    Stats = vllm_stats:all(),
    Sessions = length(vllm_session_registry:all()),
    LastInput = maps:get(last_input_tokens, Stats, 0),
    LastMax   = maps:get(last_model_max, Stats, 140000),
    Pct = case LastMax of
        0 -> <<"0.0%">>;
        _ -> iolist_to_binary(io_lib:format("~.1f%", [LastInput / LastMax * 100]))
    end,
    Body = jiffy:encode(maps:merge(Stats, #{
        <<"active_sessions">> => Sessions,
        <<"last_input_pct">>  => Pct,
        <<"headroom_tokens">> => LastMax - LastInput,
        <<"uptime_seconds">>  => erlang:system_time(second) - maps:get(start_time, Stats, 0)
    })),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

%% ── /sessions ─────────────────────────────────────────────────────────────────
%% Debug view of active per-project sessions: which projects have live
%% gen_statem processes, their task anchor, request count, and idle time.
%% Useful when running multiple concurrent Claude Code agents to confirm
%% they're getting isolated sessions and that anchors look sane.

handle_sessions(Req0, State) ->
    Sessions = [session_info(Pid) || {_Key, Pid} <- vllm_session_registry:all()],
    Body = jiffy:encode(#{
        <<"count">>    => length(Sessions),
        <<"sessions">> => Sessions
    }),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

session_info(Pid) ->
    case vllm_session:get_info(Pid) of
        #{error := unavailable} ->
            #{<<"pid">> => pid_to_binary(Pid), <<"status">> => <<"unavailable">>};
        Info ->
            #{
                <<"pid">>             => pid_to_binary(Pid),
                <<"project_key">>     => maps:get(project_key, Info, <<>>),
                <<"task_anchor">>     => truncate_display(maps:get(task_anchor, Info, <<>>)),
                <<"request_count">>   => maps:get(request_count, Info, 0),
                <<"compaction_count">>=> maps:get(compaction_count, Info, 0),
                <<"last_est_tokens">> => maps:get(last_est_tokens, Info, 0),
                <<"idle_seconds">>    => maps:get(idle_seconds, Info, 0),
                <<"uptime_seconds">>  => maps:get(uptime_seconds, Info, 0)
            }
    end.

truncate_display(B) when is_binary(B), byte_size(B) > 120 ->
    <<(vllm_preprocess:utf8_prefix(B, 120))/binary, "...">>;
truncate_display(B) -> B.

pid_to_binary(Pid) -> list_to_binary(pid_to_list(Pid)).

%% ── /vllm/status, /vllm/start, /vllm/stop, /vllm/restart, /vllm/log ───────────
%% Lets you control vLLM's own lifecycle through the proxy when
%% vllm_managed=true (sys.config) — see vllm_proc for the implementation.
%% When vllm_managed=false these still respond (so scripts/tooling don't
%% need to special-case it), just reporting {"managed":false}.

handle_vllm_status(Req0, State) ->
    Status = vllm_proc:status(),
    Body = jiffy:encode(Status),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

%% Shared implementation for start/stop/restart — all three are POST-only,
%% return the resulting status snapshot either way, and never crash the
%% handler even if vllm_proc itself errors (e.g. not managed, executable
%% not found) — that comes back as a normal JSON error body, not a 500.
handle_vllm_ctl(Req0, State, Fun) ->
    case cowboy_req:method(Req0) of
        <<"POST">> ->
            Result = try Fun() catch Class:Reason -> {error, {Class, Reason}} end,
            StatusAfter = vllm_proc:status(),
            Body = jiffy:encode(#{
                <<"result">> => result_to_json(Result),
                <<"status">> => StatusAfter
            }),
            Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
            {ok, Req, State};
        _ ->
            Body = jiffy:encode(#{<<"error">> => <<"method not allowed, use POST">>}),
            Req = cowboy_req:reply(405, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
            {ok, Req, State}
    end.

result_to_json(ok) -> <<"ok">>;
result_to_json({ok, Atom}) when is_atom(Atom) -> atom_to_binary(Atom, utf8);
result_to_json({error, Reason}) ->
    #{<<"error">> => iolist_to_binary(io_lib:format("~p", [Reason]))}.

%% Tail of vLLM's own stdout/stderr (kept in vllm_proc's in-memory ring
%% buffer — see its module doc). ?n=N query param controls how many
%% lines (default 100, capped at 1000).
handle_vllm_log(Req0, State) ->
    Qs = cowboy_req:parse_qs(Req0),
    N = case proplists:get_value(<<"n">>, Qs) of
        undefined -> 100;
        Bin ->
            case catch binary_to_integer(Bin) of
                I when is_integer(I), I > 0 -> min(I, 1000);
                _ -> 100
            end
    end,
    Lines = vllm_proc:recent_log(N),
    Body = jiffy:encode(#{<<"lines">> => Lines}),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

%% ── /admin/reload ────────────────────────────────────────────────────────────
%% Re-reads sys.config from disk and applies proxy-side config values live
%% (thresholds, timeouts, truncation limits, etc) WITHOUT restarting the
%% node — live sessions, stats, and any running vLLM process are
%% untouched. Note: vLLM-launch-time settings (vllm_model_path, vllm_bin,
%% etc) only take effect on vLLM's NEXT start/restart, since vLLM itself
%% isn't restarted by this endpoint — call POST /vllm/restart separately
%% if you need those applied immediately.
handle_admin_reload(Req0, State) ->
    case cowboy_req:method(Req0) of
        <<"POST">> ->
            Result = vllm_config:reload(),
            %% Federation members too (maintenance/federation.sh member add|remove).
            _ = vllm_federation_members:reload(),
            %% And the charter acceptances (maintenance/federation.sh charter).
            _ = vllm_charter_accept:load(),
            %% Reload wrote sys.config's resource_profiles and
            %% max_vllm_concurrent over the live values: re-apply what was
            %% saved from the dashboard, and have the scheduler adopt the
            %% resulting slot count (reload alone only updates the config).
            case Result of
                {ok, _} -> vllm_scheduler:config_reloaded();
                _       -> ok
            end,
            Body = jiffy:encode(#{<<"result">> => reload_result_to_json(Result)}),
            Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
            {ok, Req, State};
        _ ->
            Body = jiffy:encode(#{<<"error">> => <<"method not allowed, use POST">>}),
            Req = cowboy_req:reply(405, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
            {ok, Req, State}
    end.

reload_result_to_json({ok, #{reloaded := N, changed := Changed}}) ->
    #{<<"ok">> => true, <<"reloaded_keys">> => N, <<"changed">> => Changed};
reload_result_to_json({error, Reason}) ->
    #{<<"ok">> => false, <<"error">> => iolist_to_binary(io_lib:format("~p", [Reason]))}.

%% ── /scheduler ───────────────────────────────────────────────────────────────
%% Also doubles as the capacity-check endpoint federation peers poll (see
%% vllm_federation:poll_peer/1) — no separate endpoint needed since the
%% scheduler status IS the capacity signal peers need. Peer requests
%% include X-Proxy-Auth but this endpoint doesn't require it (capacity
%% numbers alone aren't sensitive); the token is checked when the peer
%% actually forwards an INFERENCE request, not on capacity polls.
handle_scheduler(Req0, State) ->
    St = vllm_scheduler:status(),
    Profiles = vllm_config:get(resource_profiles, #{}),
    FederationEnabled = vllm_config:get(federation_enabled, false),
    Peers = case FederationEnabled of
        true  -> vllm_federation:peer_status();
        false -> []
    end,
    %% What the other DGX may use here now, per model
    %% (vllm_federation:offers/2); its vllm_federation:availability/2 reads
    %% this when polling. The caps come from the "federation:<model>"
    %% profiles, so Projects-page edits count.
    Caps = case FederationEnabled of
        true  -> maps:from_list(
                     [{M, maps:get(max_concurrent,
                                   vllm_scheduler:profile(<<"federation:", M/binary>>), 0)}
                      || M <- maps:keys(vllm_config:get(federation_share, #{})), is_binary(M)]);
        false -> #{}
    end,
    %% What is reachable through this DGX (vllm_federation_reach), told to
    %% the member asking without what was learned from that member.
    Offers = vllm_federation:offers(St, Caps),
    {Federation, Relay} = case FederationEnabled of
        true ->
            Caller = case vllm_federation:authenticate_peer(cowboy_req:header(<<"x-proxy-auth">>, Req0, <<>>)) of
                         {ok, M} when is_binary(M) -> M;
                         _ -> undefined
                     end,
            %% Relay cards and routes (vllm_relay; shadow: nothing decides
            %% on them yet), with the cards the caller asked for.
            Asked = case cowboy_req:parse_qs(Req0) of
                        Qs when is_list(Qs) ->
                            case proplists:get_value(<<"relay_cards">>, Qs) of
                                V when is_binary(V) -> binary:split(V, <<",">>, [global, trim_all]);
                                _ -> []
                            end
                    end,
            {Offers#{<<"reachable">> => vllm_federation_reach:advertised(
                                            maps:get(<<"models">>, Offers, #{}),
                                            vllm_federation:reach_views(), Caller)},
             try vllm_relay:advert(Caller, Asked) catch _:_ -> null end};
        false -> {Offers, null}
    end,
    Body = jiffy:encode(#{
        <<"scheduler">>           => St,
        <<"profiles">>            => Profiles,
        <<"federation_enabled">>  => FederationEnabled,
        <<"federation">>          => Federation,
        <<"relay">>               => Relay,
        %% Each model served here, does it answer now (vllm_model_health):
        %% the other DGX reads it for overflow, placement and its status.
        <<"model_health">>        => model_health_json(),
        <<"peers">>               => Peers,
        %% What this DGX counts per peer (vllm_federation_ledger), for each
        %% peer to compare with its own count; and its name, as they know it.
        <<"ledger">>              => vllm_federation_ledger:published(),
        %% The charter versions this DGX's owner accepted, signed with its
        %% TLS key: peers verify them with the certificate they pinned.
        <<"charter">>             => (vllm_charter_accept:status())#{<<"checks">> => vllm_charter:status()},
        <<"federation_name">>     => vllm_federation_ledger:self_name()
    }),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

%% ── /api/resource-stats ──────────────────────────────────────────────────────
%% Per-project/team quota usage — feeds the dashboard's Projects/Teams tabs.
handle_api_resource_stats(Req0, State) ->
    Quotas = vllm_resource_manager:get_all_quotas(),
    Body = jiffy:encode(#{
        <<"quotas">>             => quota_list_to_json(Quotas),
        <<"federation_reserve">> => federation_reserve_to_json(
                                       vllm_resource_manager:federation_reserve_capacity())
    }),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

quota_list_to_json(Quotas) ->
    [#{<<"key">> => to_json_key(K), <<"limits">> => to_json_limits(V)} || {K, V} <- Quotas].

to_json_key(K) when is_binary(K) -> K;
to_json_key(K) when is_atom(K)   -> atom_to_binary(K, utf8);
to_json_key(K) when is_list(K)   -> iolist_to_binary(K).

to_json_limits(V) when is_map(V) -> V;
to_json_limits(_) -> #{}.

federation_reserve_to_json({reserved_slots, Reserved, Available}) ->
    #{<<"reserved_slots">> => Reserved, <<"available_slots">> => Available}.

%% The "model_health" of /scheduler: each model served here, whether it
%% answers (vllm_model_health), and, for a name that is only an alias of
%% another (a model_registry entry with `model`), which one: a peer then
%% raises one alert per model actually served, not one per name
%% (vllm_federation_alerts; three alerts for the coder on 2026-11-01).
model_health_json() ->
    Registry = vllm_config:get(model_registry, #{}),
    maps:map(fun(M, H) ->
                     Base = #{<<"healthy">> => maps:get(healthy, H), <<"since">> => maps:get(since, H)},
                     case maps:get(M, Registry, #{}) of
                         #{model := Served} when Served =/= M -> Base#{<<"alias_of">> => to_bin_alias(Served)};
                         _ -> Base
                     end
             end, vllm_model_health:status()).

to_bin_alias(B) when is_binary(B) -> B;
to_bin_alias(L) when is_list(L) -> list_to_binary(L);
to_bin_alias(A) when is_atom(A) -> atom_to_binary(A).

%% ── /federation ───────────────────────────────────────────────────────────────
%% Peer status + reserve info — same data the dashboard's Federation tab uses,
%% also useful standalone for monitoring scripts.
handle_federation(Req0, State) ->
    FederationEnabled = vllm_config:get(federation_enabled, false),
    Peers = case FederationEnabled of
        true  -> vllm_federation:peer_status();
        false -> []
    end,
    Body = jiffy:encode(#{
        <<"enabled">>  => FederationEnabled,
        <<"peers">>    => Peers,
        %% Who may send work here with a token of its own (no tokens shown).
        <<"members">>  => vllm_federation_members:names(),
        %% Free capacity reachable through the peers, counted from here
        %% (vllm_federation_reach; advisory, nothing decides on it yet).
        <<"reach">>    => case FederationEnabled of
                              true  -> vllm_federation_reach:view(vllm_federation:reach_views());
                              false -> #{}
                          end,
        <<"advert_hops">> => vllm_federation_reach:max_hops(),
        %% This DGX's certificate and each partner's pinned one: days left.
        <<"certificates">> => try vllm_cert_watch:status() catch _:_ -> [] end,
        %% Relay cards and the routes the partners offer (vllm_relay;
        %% shadow: whether each could be used, and why not).
        <<"relay">>    => case FederationEnabled of
                              true  -> try vllm_relay:view() catch _:_ -> null end;
                              false -> null
                          end,
        %% Peers with a kept-open HTTP/2 connection (vllm_peer_conn).
        <<"kept_connections">> => vllm_peer_conn:connections(),
        %% Emergency reserve, grants given, urgent signals sent.
        <<"burst">>    => vllm_federation_burst:status(),
        <<"charter">>  => vllm_charter_accept:status(),
        <<"shared_token_accepted">> => vllm_config:get(federation_accept_shared_token, true),
        <<"reserve">>  => federation_reserve_to_json(
                             vllm_resource_manager:federation_reserve_capacity())
    }),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

%% ── /federation/alerts, /alerts/local, /alerts/ack ───────────────────────────
%% vllm_federation_alerts. POST /federation/alerts: an envelope from a member,
%% named by its token (the gate lets only this POST through on :8402). GET:
%% the incidents, for the dashboard. /alerts/local and /alerts/ack are not
%% reachable from other DGXs (the gate passes neither); a member token is
%% refused on them all the same.
handle_federation_alerts(Req0, State) ->
    case cowboy_req:method(Req0) of
        <<"POST">> ->
            case vllm_federation:authenticate_peer(cowboy_req:header(<<"x-proxy-auth">>, Req0, <<>>)) of
                {ok, Member} when is_binary(Member) ->
                    {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 65536}),
                    Result = try jiffy:decode(Body, [return_maps]) of
                                 Env when is_map(Env) -> vllm_federation_alerts:receive_envelope(Member, Env);
                                 _ -> {error, malformed}
                             catch _:_ -> {error, malformed}
                             end,
                    case Result of
                        ok -> json_reply(200, #{<<"ok">> => true}, Req1, State);
                        {error, Why} -> json_reply(400, #{<<"error">> => atom_to_binary(Why)}, Req1, State)
                    end;
                _ ->
                    json_reply(403, #{<<"error">> => <<"member token required">>}, Req0, State)
            end;
        <<"GET">> ->
            json_reply(200, vllm_federation_alerts:incidents(), Req0, State);
        _ ->
            json_reply(405, #{<<"error">> => <<"GET or POST">>}, Req0, State)
    end.

%% POST /federation/messages: a message from a member, sealed for this node
%% and signed by it (vllm_messages).
handle_federation_messages(Req0, State) ->
    case {cowboy_req:method(Req0),
          vllm_federation:authenticate_peer(cowboy_req:header(<<"x-proxy-auth">>, Req0, <<>>))} of
        {<<"POST">>, {ok, Member}} when is_binary(Member) ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 262144}),
            Result = try jiffy:decode(Body, [return_maps]) of
                         Env when is_map(Env) -> vllm_messages:receive_envelope(Member, Env);
                         _ -> {error, malformed}
                     catch _:_ -> {error, malformed}
                     end,
            case Result of
                ok -> json_reply(200, #{<<"ok">> => true}, Req1, State);
                {error, Why} -> json_reply(400, #{<<"error">> => atom_to_binary(Why)}, Req1, State)
            end;
        {<<"POST">>, _} -> json_reply(403, #{<<"error">> => <<"member token required">>}, Req0, State);
        _ -> json_reply(405, #{<<"error">> => <<"POST">>}, Req0, State)
    end.

j(A) when is_atom(A), A =/= null -> atom_to_binary(A);
j(V) -> V.

%% POST /federation/route-search and /federation/route-found: a route
%% search from a partner, and its answer travelling back (vllm_route_search).
handle_route_search(Req0, State, Fun) ->
    case {cowboy_req:method(Req0),
          vllm_federation:authenticate_peer(cowboy_req:header(<<"x-proxy-auth">>, Req0, <<>>))} of
        {<<"POST">>, {ok, Member}} when is_binary(Member) ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 131072}),
            Result = try jiffy:decode(Body, [return_maps]) of
                         R when is_map(R) -> vllm_route_search:Fun(Member, R);
                         _ -> {error, malformed}
                     catch _:_ -> {error, malformed}
                     end,
            case Result of
                ok -> json_reply(202, #{<<"ok">> => true}, Req1, State);
                {error, Why} -> json_reply(400, #{<<"error">> => iolist_to_binary(io_lib:format("~p", [Why]))}, Req1, State)
            end;
        {<<"POST">>, _} -> json_reply(403, #{<<"error">> => <<"member token required">>}, Req0, State);
        _ -> json_reply(405, #{<<"error">> => <<"POST">>}, Req0, State)
    end.

%% The local message API (vllm_messages), for this node's owner (the owner's
%% API key) and its task runner (the node's task key, for one application,
%% x-fed-app). Never for a member: an x-proxy-auth caller is refused.
%%   GET  /messages[?box=in|out&task_node=N&task_id=I]   the caller's messages
%%   POST /messages {to_node, to, subject, body, task?, reply_to?}   -> {id}
%%   POST /messages/read {ids}
handle_messages(Req0, State) ->
    Who = case {cowboy_req:header(<<"x-proxy-auth">>, Req0), vllm_messages:local_identity(cowboy_req:headers(Req0))} of
              {undefined, owner} -> owner;
              {undefined, runner} ->
                  case cowboy_req:header(<<"x-fed-app">>, Req0, <<>>) of
                      A when byte_size(A) > 0, byte_size(A) =< 64 -> {app, A};
                      %% The runner itself, for the owner's page: a task's
                      %% thread only, read only (below).
                      _ -> runner_thread
                  end;
              _ -> none
          end,
    From = case Who of owner -> <<"owner">>; {app, A1} -> <<"app:", A1/binary>>; _ -> none end,
    TaskQuery = lists:keymember(<<"task_node">>, 1, cowboy_req:parse_qs(Req0)),
    case {Who, cowboy_req:method(Req0), cowboy_req:path_info(Req0)} of
        {runner_thread, <<"GET">>, P0} when (P0 =:= [] orelse P0 =:= undefined), TaskQuery ->
            Qs0 = maps:from_list(cowboy_req:parse_qs(Req0)),
            T0 = {maps:get(<<"task_node">>, Qs0, <<>>), maps:get(<<"task_id">>, Qs0, <<>>)},
            json_reply(200, #{<<"messages">> => vllm_messages:list(#{box => all, who => owner, task => T0})}, Req0, State);
        {runner_thread, _, _} ->
            json_reply(403, #{<<"error">> => <<"the task runner reads a task's thread only; send as an application (x-fed-app)">>}, Req0, State);
        {none, _, _} ->
            json_reply(403, #{<<"error">> => <<"the owner's API key, or the task runner's key with x-fed-app">>}, Req0, State);
        {_, <<"GET">>, P} when P =:= []; P =:= undefined ->
            Qs = maps:from_list(cowboy_req:parse_qs(Req0)),
            Box = case maps:get(<<"box">>, Qs, <<"all">>) of <<"in">> -> in; <<"out">> -> out; _ -> all end,
            Task = case {maps:get(<<"task_node">>, Qs, undefined), maps:get(<<"task_id">>, Qs, undefined)} of
                       {N, I} when is_binary(N), is_binary(I) -> {N, I};
                       _ -> any
                   end,
            L = vllm_messages:list(#{box => Box, who => Who, task => Task}),
            json_reply(200, #{<<"messages">> => L,
                              <<"unread">> => length([1 || #{<<"box">> := <<"in">>, <<"read">> := false} <- L])}, Req0, State);
        {_, <<"POST">>, P} when P =:= []; P =:= undefined ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 131072}),
            case catch jiffy:decode(Body, [return_maps]) of
                M when is_map(M) ->
                    case vllm_messages:send(M#{<<"from">> => From}) of
                        {ok, Id} -> json_reply(200, #{<<"id">> => Id, <<"status">> => <<"queued">>}, Req1, State);
                        {error, Why} -> json_reply(400, #{<<"error">> => atom_to_binary(Why)}, Req1, State)
                    end;
                _ -> json_reply(400, #{<<"error">> => <<"JSON, please">>}, Req1, State)
            end;
        {_, <<"GET">>, [<<"find">>]} ->
            %% A route to a node or an owner (vllm_route_search).
            Qs = maps:from_list(cowboy_req:parse_qs(Req0)),
            T = case {maps:get(<<"node">>, Qs, undefined), maps:get(<<"owner">>, Qs, undefined)} of
                    {N, _} when is_binary(N) -> #{node => N};
                    {_, O} when is_binary(O) -> #{owner_sha256 => O};
                    _ -> #{}
                end,
            case vllm_route_search:search(T) of
                {ok, Found} -> json_reply(200, #{<<"found">> => [maps:fold(fun(K, V, A) -> A#{atom_to_binary(K) => j(V)} end, #{}, F) || F <- Found]}, Req0, State);
                {error, Why} -> json_reply(400, #{<<"error">> => atom_to_binary(Why)}, Req0, State)
            end;
        {_, <<"POST">>, [<<"read">>]} ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 65536}),
            case catch jiffy:decode(Body, [return_maps]) of
                #{<<"ids">> := Ids} when is_list(Ids) ->
                    ok = vllm_messages:mark_read([I || I <- Ids, is_binary(I)], Who),
                    json_reply(200, #{<<"ok">> => true}, Req1, State);
                _ -> json_reply(400, #{<<"error">> => <<"{\"ids\": [...]}, please">>}, Req1, State)
            end;
        _ ->
            json_reply(405, #{<<"error">> => <<"GET /messages, POST /messages, POST /messages/read">>}, Req0, State)
    end.

%% POST /federation/burst: a member's urgent signal (vllm_federation_burst).
%% {"model", "ask", "duration_s"} -> {"granted", "for_s"}.
handle_federation_burst(Req0, State) ->
    case {cowboy_req:method(Req0),
          vllm_federation:authenticate_peer(cowboy_req:header(<<"x-proxy-auth">>, Req0, <<>>))} of
        {<<"POST">>, {ok, Member}} when is_binary(Member) ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 4096}),
            case catch jiffy:decode(Body, [return_maps]) of
                #{<<"model">> := Model, <<"ask">> := Ask} = B when is_binary(Model), is_integer(Ask) ->
                    Secs = case maps:get(<<"duration_s">>, B, 600) of N when is_integer(N) -> N; _ -> 600 end,
                    Path = [P || P <- maps:get(<<"path">>, B, []), is_binary(P)],
                    Hops = case maps:get(<<"hops_left">>, B, 1) of H when is_integer(H) -> H; _ -> 1 end,
                    {Granted, _Until} = vllm_federation_burst:grant(Member, Model, Ask, Secs, [Member | Path], Hops),
                    json_reply(200, #{<<"granted">> => Granted,
                                      <<"for_s">> => min(Secs, vllm_config:get(federation_burst_max_s, 900))},
                               Req1, State);
                _ ->
                    json_reply(400, #{<<"error">> => <<"expected {model, ask, duration_s}">>}, Req1, State)
            end;
        {<<"POST">>, _} ->
            json_reply(403, #{<<"error">> => <<"member token required">>}, Req0, State);
        _ ->
            json_reply(405, #{<<"error">> => <<"POST">>}, Req0, State)
    end.

%% GET /charter/review?limit=N: the latest checks either judge would have
%% refused (vllm_charter, shadow mode), for the operator. Not passed by the
%% gate to other DGXs; a member token is refused.
handle_charter_review(Req0, State) ->
    case {cowboy_req:method(Req0), cowboy_req:header(<<"x-proxy-auth">>, Req0)} of
        {<<"GET">>, undefined} ->
            Qs = cowboy_req:parse_qs(Req0),
            Limit = try binary_to_integer(proplists:get_value(<<"limit">>, Qs, <<"50">>)) catch _:_ -> 50 end,
            json_reply(200, #{<<"status">> => vllm_charter:status(),
                              <<"flagged">> => vllm_charter:review(max(1, min(Limit, 500)))}, Req0, State);
        _ ->
            json_reply(405, #{<<"error">> => <<"GET, from this DGX only">>}, Req0, State)
    end.

%% POST /federation/ledger/task {"direction", "peer", "task", "usage"}: this
%% node's task runner counts a federation task's credits (decision D5) on
%% the two-sided ledger with a partner: "given" for a partner's task run
%% here, "received" for one of its own run there. Only the task runner (its
%% task key, as for /fed-forward), only direct partners (a relayed task's
%% credits are not counted pairwise yet), once per task and side.
handle_ledger_task(Req0, State) ->
    case {cowboy_req:method(Req0), vllm_fed_forward:key_ok(cowboy_req:header(<<"x-fed-tasks-key">>, Req0))} of
        {<<"POST">>, true} ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 16384}),
            case catch jiffy:decode(Body, [return_maps]) of
                #{<<"direction">> := D, <<"peer">> := P, <<"task">> := T, <<"usage">> := U}
                  when (D =:= <<"given">> orelse D =:= <<"received">>), is_binary(P), is_binary(T), is_map(U) ->
                    case lists:keymember(P, 1, vllm_federation:peer_names()) of
                        false -> json_reply(202, #{<<"counted">> => false, <<"why">> => <<"not a partner">>}, Req1, State);
                        true ->
                            R = vllm_federation_ledger:record_task(binary_to_existing_atom(D), P, T, U),
                            json_reply(200, #{<<"counted">> => R =:= ok,
                                              <<"credits">> => vllm_federation_ledger:task_credits(U)}, Req1, State)
                    end;
                _ -> json_reply(400, #{<<"error">> => <<"direction, peer, task and usage, please">>}, Req1, State)
            end;
        {_, false} -> json_reply(403, #{<<"error">> => <<"this node's task runner only">>}, Req0, State);
        _ -> json_reply(405, #{<<"error">> => <<"POST">>}, Req0, State)
    end.

%% POST /charter/override {"id", "at", "owner_signature"}: the owner marks a
%% refusal as wrong on this DGX (vllm_charter:override/1; never for an
%% absolute category). This DGX only, as /charter/review.
handle_charter_override(Req0, State) ->
    case {cowboy_req:method(Req0), cowboy_req:header(<<"x-proxy-auth">>, Req0)} of
        {<<"POST">>, undefined} ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 16384}),
            case catch jiffy:decode(Body, [return_maps]) of
                B when is_map(B) ->
                    case vllm_charter:override(B) of
                        ok -> json_reply(200, #{<<"ok">> => true}, Req1, State);
                        {error, Why} -> json_reply(422, #{<<"error">> => atom_to_binary(Why)}, Req1, State)
                    end;
                _ -> json_reply(400, #{<<"error">> => <<"JSON, please">>}, Req1, State)
            end;
        _ ->
            json_reply(405, #{<<"error">> => <<"POST, from this DGX only">>}, Req0, State)
    end.

%% POST /charter/observe {"app": ..., "text": ...}: a federation task's
%% stated purpose, from this node's task runner (fed_tasks_otp), judged like
%% an instruction (vllm_charter; shadow mode logs and counts, nothing is
%% blocked). This DGX only: no member token, and the gate refuses /charter/
%% to everyone but the operator and loopback.
handle_charter_observe(Req0, State) ->
    case {cowboy_req:method(Req0), cowboy_req:header(<<"x-proxy-auth">>, Req0)} of
        {<<"POST">>, undefined} ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 16384}),
            case catch jiffy:decode(Body, [return_maps]) of
                #{<<"app">> := App, <<"text">> := Text} when is_binary(App), is_binary(Text), Text =/= <<>> ->
                    vllm_charter:observe({task, App}, <<"task:", App/binary>>, App,
                                         #{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => Text}]}),
                    json_reply(202, #{<<"mode">> => atom_to_binary(vllm_charter:mode())}, Req1, State);
                _ ->
                    json_reply(400, #{<<"error">> => <<"app and text are required">>}, Req1, State)
            end;
        _ ->
            json_reply(405, #{<<"error">> => <<"POST, from this DGX only">>}, Req0, State)
    end.

%% POST /charter/task {"app", "text", "peer"?}: a federation task, judged
%% BEFORE this node's task runner accepts it (vllm_charter:check/4, as a
%% model request's instruction: by its purpose or its likely direct effect;
%% the same verdict cache, refusals and overrides). In shadow mode it is
%% observed and allowed. A partner's task fails closed when the judge does
%% not answer; this node's own applications' tasks as local work does
%% (charter_unavailable_local). This DGX only, as /charter/observe.
handle_charter_task(Req0, State) ->
    case {cowboy_req:method(Req0), cowboy_req:header(<<"x-proxy-auth">>, Req0)} of
        {<<"POST">>, undefined} ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 65536}),
            case catch jiffy:decode(Body, [return_maps]) of
                #{<<"app">> := App, <<"text">> := Text} = B when is_binary(App), is_binary(Text), Text =/= <<>> ->
                    Origin = case maps:get(<<"peer">>, B, null) of
                                 P when is_binary(P), P =/= <<>> -> {peer, P};
                                 _ -> local
                             end,
                    R = #{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => Text}]},
                    Out = case vllm_charter:check(Origin, <<"task:", App/binary>>, App, R) of
                              allow -> #{<<"verdict">> => <<"allow">>};
                              {refuse, Cat, Id, Abs} ->
                                  #{<<"verdict">> => <<"refuse">>, <<"category">> => Cat, <<"check_id">> => Id,
                                    <<"absolute">> => Abs,
                                    <<"message">> => <<(vllm_charter:refusal(Cat))/binary, " Check ", Id/binary, ".">>};
                              {unavailable, Why} ->
                                  #{<<"verdict">> => <<"unavailable">>,
                                    <<"message">> => iolist_to_binary(io_lib:format("the charter's judge did not answer (~p): the task is refused", [Why]))}
                          end,
                    json_reply(200, Out#{<<"mode">> => atom_to_binary(vllm_charter:mode())}, Req1, State);
                _ ->
                    json_reply(400, #{<<"error">> => <<"app and text are required">>}, Req1, State)
            end;
        _ ->
            json_reply(405, #{<<"error">> => <<"POST, from this DGX only">>}, Req0, State)
    end.

handle_alerts_local(Req0, State) ->
    case {cowboy_req:method(Req0), cowboy_req:header(<<"x-proxy-auth">>, Req0)} of
        {<<"POST">>, undefined} ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 16384}),
            Result = try jiffy:decode(Body, [return_maps]) of
                         E when is_map(E) -> vllm_federation_alerts:raise_local(E);
                         _ -> {error, bad_event}
                     catch _:_ -> {error, bad_event}
                     end,
            case Result of
                ok -> json_reply(200, #{<<"ok">> => true}, Req1, State);
                {error, Why} -> json_reply(400, #{<<"error">> => iolist_to_binary(io_lib:format("~p", [Why]))}, Req1, State)
            end;
        _ ->
            json_reply(405, #{<<"error">> => <<"POST, from this DGX only">>}, Req0, State)
    end.

handle_alerts_ack(Req0, State) ->
    case {cowboy_req:method(Req0), cowboy_req:header(<<"x-proxy-auth">>, Req0)} of
        {<<"POST">>, undefined} ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 65536}),
            Keys = try jiffy:decode(Body, [return_maps]) of
                       #{<<"all">> := true} -> all;
                       #{<<"keys">> := L} when is_list(L) -> L;
                       _ -> []
                   catch _:_ -> []
                   end,
            ok = vllm_federation_alerts:ack(Keys),
            json_reply(200, #{<<"ok">> => true}, Req1, State);
        _ ->
            json_reply(405, #{<<"error">> => <<"POST, from this DGX only">>}, Req0, State)
    end.

json_reply(Status, Map, Req0, State) ->
    Req = cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jiffy:encode(Map), Req0),
    {ok, Req, State}.

%% ── /federation/ledger ────────────────────────────────────────────────────────
%% Credits per peer (vllm_federation_ledger): this DGX's count beside the
%% peer's own count of the same work, at its last poll. given here should
%% equal received there, and the other way round; "difference" shows where
%% they disagree.
handle_federation_ledger(Req0, State) ->
    Ours = vllm_federation_ledger:totals(),
    Theirs = maps:from_list([{maps:get(name, P), maps:get(ledger, P, null)}
                             || P <- vllm_federation:peer_status()]),
    Peers = lists:usort(maps:keys(Ours) ++ maps:keys(Theirs)),
    Rows = [ledger_row(P, maps:get(P, Ours, undefined), maps:get(P, Theirs, null)) || P <- Peers],
    Body = jiffy:encode(#{
        <<"self">>    => vllm_federation_ledger:self_name(),
        <<"weights">> => weights_json(vllm_config:get(federation_credit_weights, #{})),
        <<"peers">>   => Rows
    }),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

ledger_row(Peer, Ours, Theirs) ->
    Side = fun(undefined, _) -> #{<<"credits">> => 0};
              (M, Dir) -> maps:fold(fun(K, V, A) -> A#{atom_to_binary(K, utf8) => V} end, #{}, maps:get(Dir, M))
           end,
    G = Side(Ours, given), R = Side(Ours, received),
    GC = maps:get(<<"credits">>, G, 0), RC = maps:get(<<"credits">>, R, 0),
    Row = #{<<"peer">> => Peer, <<"given">> => G, <<"received">> => R, <<"balance">> => GC - RC},
    case Theirs of
        #{<<"given">> := TG, <<"received">> := TR} ->
            %% Their given is our received; their received is our given.
            Row#{<<"peer_counts">> => Theirs,
                 <<"difference">> => #{<<"given">> => GC - TR, <<"received">> => RC - TG}};
        _ ->
            Row#{<<"peer_counts">> => null}
    end.

weights_json(W) ->
    #{<<"prompt">> => maps:get(prompt, W, 1), <<"generated">> => maps:get(generated, W, 130),
      <<"models">> => maps:get(models, W, #{})}.

%% ── /routing/targets ──────────────────────────────────────────────────────────
%% Discovery endpoint for an external semantic router (erlang-pearl, Design
%% B): advertises which model NAMES this proxy can resolve via
%% model_registry, plus enough live load info for pearl to prefer an idle
%% target when several names happen to point at related capacity. This
%% proxy still owns admission control, federation, and topology — pearl
%% only ever picks a name from this list, never a concrete host:port.
handle_routing_targets(Req0, State) ->
    Registry = vllm_config:get(model_registry, #{}),
    SchedulerStatus = vllm_scheduler:status(),
    FederationEnabled = vllm_config:get(federation_enabled, false),
    Targets = maps:fold(fun(Name, Cfg, Acc) ->
        Endpoint = case Cfg of
            #{endpoint := E} -> E;
            #{peer := P}     -> iolist_to_binary(["peer:", P]);
            _                -> <<>>
        end,
        [#{
            <<"model">>    => Name,
            <<"endpoint">> => Endpoint
        } | Acc]
    end, [], Registry),
    Body = jiffy:encode(#{
        <<"targets">>              => Targets,
        <<"external_routing_enabled">> => vllm_config:get(external_routing_enabled, false),
        %% Proxy-wide load signal (not per-target — this proxy has one
        %% shared GPU concurrency gate across all models today). Lets
        %% pearl deprioritize sending more work here at all if the whole
        %% node is already saturated, without needing per-model queue
        %% depth this proxy doesn't track separately.
        <<"scheduler">>            => SchedulerStatus,
        <<"federation_enabled">>   => FederationEnabled
    }),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

%% ── /admin/project-quota (retired) ────────────────────────────────────────────
%% Used to store per-project token budgets in vllm_resource_manager, but
%% nothing ever checked them (check_quota/2 has no caller), so a quota set
%% here silently did nothing. The limits the scheduler actually enforces
%% are resource_profiles, set via /admin/profiles.
handle_admin_project_quota(Req0, State) ->
    Req = cowboy_req:reply(410, #{<<"content-type">> => <<"application/json">>},
                           jiffy:encode(#{<<"error">> =>
                               <<"retired: these quotas were never enforced. Set the limits the "
                                 "scheduler enforces with POST /admin/profiles "
                                 "{project, priority, max_concurrent, max_tokens_cap}">>}), Req0),
    {ok, Req, State}.

%% ── /admin/max-concurrent (POST) ──────────────────────────────────────────────
%% Global number of generation slots, from the dashboard's Projects page:
%% {"value": N}, 1-8. Applies immediately and is saved (vllm_scheduler).
%% Each slot is another concurrent long-context request in vLLM's KV cache,
%% so the ceiling is kept low.
handle_admin_max_concurrent(Req0, State) ->
    case cowboy_req:method(Req0) of
        <<"POST">> ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0),
            {Status, Reply} = case safe_decode(Body) of
                {ok, #{<<"value">> := N}} when is_integer(N), N >= 1, N =< 8 ->
                    case vllm_scheduler:set_max_concurrent(N) of
                        {ok, N} -> {200, #{<<"ok">> => true, <<"max_concurrent">> => N}};
                        {error, Reason} ->
                            {500, #{<<"error">> => iolist_to_binary(io_lib:format("~p", [Reason]))}}
                    end;
                _ ->
                    {400, #{<<"error">> => <<"expected {\"value\": N} with N from 1 to 8">>}}
            end,
            Req = cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>},
                                   jiffy:encode(Reply), Req1),
            {ok, Req, State};
        _ ->
            Req = cowboy_req:reply(405, #{<<"content-type">> => <<"application/json">>},
                                   jiffy:encode(#{<<"error">> => <<"use POST">>}), Req0),
            {ok, Req, State}
    end.

%% ── /projects (GET) ───────────────────────────────────────────────────────────
%% Per-project view for the stack dashboard's Projects page: the limits
%% that are actually enforced (resource_profiles, keyed by project name),
%% live slots and queue, and usage since this proxy started (recorded by
%% vllm_scheduler into vllm_stats, keyed by project_key).
handle_projects(Req0, State) ->
    St = vllm_scheduler:status(),
    Slots = maps:get(project_slots, St, #{}),
    Queue = maps:get(queue, St, []),
    Projects = [P#{in_flight => maps:get(maps:get(project_key, P), Slots, 0),
                   waiting   => length([x || #{project_key := K} <- Queue,
                                             K =:= maps:get(project_key, P)])}
                || P <- vllm_stats:projects()],
    Body = jiffy:encode(#{
        <<"global">> => #{
            <<"max_concurrent">>   => maps:get(max_concurrent, St, null),
            <<"in_flight_total">>  => maps:get(in_flight_total, St, 0),
            <<"queue_depth">>      => maps:get(queue_depth, St, 0),
            <<"queue_timeout_ms">> => vllm_config:get(queue_timeout_ms, 30000),
            <<"max_tokens_cap">>   => vllm_config:get(max_tokens_cap, 4096),
            %% Per-project usage is saved and survives restarts, so this is
            %% when counting began, not when this proxy last started.
            <<"since">>            => vllm_stats:projects_since()
        },
        <<"profiles">>       => vllm_config:get(resource_profiles, #{}),
        <<"profiles_saved">> => vllm_scheduler:profiles_saved(),
        <<"projects">>       => Projects,
        <<"queue">>          => Queue
    }),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.

%% ── /admin/profiles (POST) ────────────────────────────────────────────────────
%% Sets or deletes one project's resource_profiles entry, from the stack
%% dashboard. Applies immediately and is saved by vllm_scheduler so it
%% survives restarts.
%%   {"project": "shop", "priority": 3, "max_concurrent": 1,
%%    "max_tokens_cap": 2048 | null}
%%   {"project": "shop", "delete": true}
handle_admin_profiles(Req0, State) ->
    case cowboy_req:method(Req0) of
        <<"POST">> ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0),
            {Status, Reply} = case safe_decode(Body) of
                {ok, #{<<"project">> := Name, <<"delete">> := true}}
                  when is_binary(Name), byte_size(Name) > 0 ->
                    profile_result(vllm_scheduler:delete_profile(Name));
                {ok, #{<<"project">> := Name} = Decoded}
                  when is_binary(Name), byte_size(Name) > 0, byte_size(Name) =< 100 ->
                    case validate_profile(Decoded) of
                        {ok, Profile} -> profile_result(vllm_scheduler:set_profile(Name, Profile));
                        {error, Msg}  -> {400, #{<<"error">> => Msg}}
                    end;
                _ ->
                    {400, #{<<"error">> => <<"expected {project, priority, max_concurrent, "
                                               "max_tokens_cap?} or {project, delete: true}">>}}
            end,
            Req = cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>},
                                   jiffy:encode(Reply), Req1),
            {ok, Req, State};
        _ ->
            Req = cowboy_req:reply(405, #{<<"content-type">> => <<"application/json">>},
                                   jiffy:encode(#{<<"error">> => <<"use POST">>}), Req0),
            {ok, Req, State}
    end.

profile_result({ok, Profiles}) ->
    {200, #{<<"ok">> => true, <<"profiles">> => Profiles}};
profile_result({error, Reason}) ->
    {400, #{<<"error">> => iolist_to_binary(io_lib:format("~p", [Reason]))}}.

%% A project can never hold more slots than exist globally, and an output
%% cap above the global max_tokens_cap would be lowered again by
%% vllm_request:execute/4 anyway, so both are rejected here instead.
validate_profile(D) ->
    Global = vllm_config:get(max_vllm_concurrent, 2),
    TokCap = vllm_config:get(max_tokens_cap, 4096),
    Pri = maps:get(<<"priority">>, D, undefined),
    Max = maps:get(<<"max_concurrent">>, D, undefined),
    Cap = maps:get(<<"max_tokens_cap">>, D, null),
    if
        not (is_integer(Pri) andalso Pri >= 1 andalso Pri =< 100) ->
            {error, <<"priority must be an integer from 1 to 100">>};
        not (is_integer(Max) andalso Max >= 1 andalso Max =< Global) ->
            {error, iolist_to_binary(io_lib:format(
                "max_concurrent must be an integer from 1 to ~p (the global slot limit)",
                [Global]))};
        Cap =:= null ->
            {ok, #{priority => Pri, max_concurrent => Max}};
        is_integer(Cap), Cap >= 1, Cap =< TokCap ->
            {ok, #{priority => Pri, max_concurrent => Max, max_tokens_cap => Cap}};
        true ->
            {error, iolist_to_binary(io_lib:format(
                "max_tokens_cap must be empty or an integer from 1 to ~p "
                "(the global max_tokens_cap)", [TokCap]))}
    end.

%% ── /admin/federation-reserve (POST) ──────────────────────────────────────────
%% Dashboard's Federation tab reserve slider posts here.
handle_admin_federation_reserve(Req0, State) ->
    case cowboy_req:method(Req0) of
        <<"POST">> ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0),
            case safe_decode(Body) of
                {ok, #{<<"percent">> := Percent}} when is_integer(Percent) ->
                    case vllm_resource_manager:set_federation_reserve(Percent) of
                        ok ->
                            Reply = jiffy:encode(#{<<"ok">> => true, <<"percent">> => Percent}),
                            Req = cowboy_req:reply(200,
                                #{<<"content-type">> => <<"application/json">>}, Reply, Req1),
                            {ok, Req, State};
                        {error, Reason} ->
                            Reply = jiffy:encode(#{<<"error">> =>
                                iolist_to_binary(io_lib:format("~p", [Reason]))}),
                            Req = cowboy_req:reply(400,
                                #{<<"content-type">> => <<"application/json">>}, Reply, Req1),
                            {ok, Req, State}
                    end;
                _ ->
                    Reply = jiffy:encode(#{<<"error">> => <<"expected {percent: 0..100}">>}),
                    Req = cowboy_req:reply(400, #{<<"content-type">> => <<"application/json">>},
                                           Reply, Req1),
                    {ok, Req, State}
            end;
        _ ->
            Req = cowboy_req:reply(405, #{<<"content-type">> => <<"application/json">>},
                                   jiffy:encode(#{<<"error">> => <<"use POST">>}), Req0),
            {ok, Req, State}
    end.

%% ── /admin/federation-peer (POST) ─────────────────────────────────────────────
%% Dashboard's "Add Federation Peer" form posts here — registers a new peer
%% at runtime without a restart.
handle_admin_federation_peer(Req0, State) ->
    case cowboy_req:method(Req0) of
        <<"POST">> ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0),
            case safe_decode(Body) of
                {ok, #{<<"name">> := Name, <<"url">> := Url} = Decoded} ->
                    Token = maps:get(<<"token">>, Decoded, <<>>),
                    case vllm_federation:add_peer(#{name => Name, url => Url, token => Token}) of
                        ok ->
                            Reply = jiffy:encode(#{<<"ok">> => true, <<"name">> => Name}),
                            Req = cowboy_req:reply(200,
                                #{<<"content-type">> => <<"application/json">>}, Reply, Req1),
                            {ok, Req, State};
                        {error, Reason} ->
                            Reply = jiffy:encode(#{<<"error">> =>
                                iolist_to_binary(io_lib:format("~p", [Reason]))}),
                            Req = cowboy_req:reply(400,
                                #{<<"content-type">> => <<"application/json">>}, Reply, Req1),
                            {ok, Req, State}
                    end;
                _ ->
                    Reply = jiffy:encode(#{<<"error">> => <<"expected {name, url, token?}">>}),
                    Req = cowboy_req:reply(400, #{<<"content-type">> => <<"application/json">>},
                                           Reply, Req1),
                    {ok, Req, State}
            end;
        _ ->
            Req = cowboy_req:reply(405, #{<<"content-type">> => <<"application/json">>},
                                   jiffy:encode(#{<<"error">> => <<"use POST">>}), Req0),
            {ok, Req, State}
    end.

%% ── /dashboard ────────────────────────────────────────────────────────────────
%% Self-contained HTML dashboard served directly by the proxy. Opens in any
%% browser on the DGX: http://localhost:8002/dashboard
%% Polls /stats, /sessions, /vllm/status every 5s. No external JS deps.
handle_dashboard(Req0, State) ->
    Html = dashboard_html(),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"text/html; charset=utf-8">>}, Html, Req0),
    {ok, Req, State}.

dashboard_html() ->
    <<
"<!DOCTYPE html><html><head><meta charset=utf-8>"
"<title>vLLM Proxy Dashboard</title>"
"<style>"
"*{box-sizing:border-box;margin:0;padding:0}"
"body{font-family:monospace;background:#0d1117;color:#e6edf3;padding:16px}"
"h1{color:#58a6ff;margin-bottom:16px;font-size:18px}"
"h2{color:#8b949e;font-size:13px;text-transform:uppercase;letter-spacing:.08em;margin:16px 0 8px}"
".grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(180px,1fr));gap:8px;margin-bottom:16px}"
".card{background:#161b22;border:1px solid #30363d;border-radius:6px;padding:12px}"
".card .label{font-size:11px;color:#8b949e;margin-bottom:4px}"
".card .val{font-size:22px;color:#58a6ff;font-weight:bold}"
".card .val.ok{color:#3fb950}"
".card .val.warn{color:#d29922}"
".card .val.err{color:#f85149}"
"td.ok{color:#3fb950}td.warn{color:#d29922}td.err{color:#f85149}"
"table{width:100%;border-collapse:collapse;font-size:12px;margin-bottom:16px}"
"th{text-align:left;padding:6px 8px;color:#8b949e;border-bottom:1px solid #21262d;font-weight:normal}"
"td{padding:5px 8px;border-bottom:1px solid #161b22;color:#e6edf3}"
"tr:hover td{background:#161b22}"
".anchor{color:#8b949e;max-width:320px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}"
".btn{background:#21262d;border:1px solid #30363d;color:#e6edf3;padding:5px 12px;"
"border-radius:5px;cursor:pointer;font-family:monospace;font-size:12px;margin-right:6px}"
".btn:hover{background:#30363d}"
".btn.danger{border-color:#f85149;color:#f85149}"
".status-dot{display:inline-block;width:8px;height:8px;border-radius:50%;margin-right:6px}"
".dot-green{background:#3fb950}.dot-yellow{background:#d29922}.dot-red{background:#f85149}.dot-grey{background:#8b949e}"
"#log{background:#0d1117;border:1px solid #30363d;border-radius:6px;padding:10px;"
"font-size:11px;max-height:300px;overflow-y:auto;color:#8b949e;white-space:pre-wrap;word-break:break-all}"
".ts{color:#3fb950;font-size:10px;float:right}"
"</style></head><body>"
"<h1>&#9889; vLLM Proxy</h1>"
"<span class=ts id=ts></span>"

"<h2>vLLM Process</h2>"
"<div class=grid>"
"<div class=card><div class=label>Status</div><div class=val id=vl-status>—</div></div>"
"<div class=card><div class=label>Uptime</div><div class=val id=vl-uptime>—</div></div>"
"<div class=card><div class=label>PID</div><div class=val id=vl-pid>—</div></div>"
"<div class=card><div class=label>Restarts</div><div class=val id=vl-restarts>—</div></div>"
"</div>"

"<h2>Proxy Stats</h2>"
"<div class=grid>"
"<div class=card><div class=label>Client Requests</div><div class=val id=st-req>—</div></div>"
"<div class=card><div class=label>vLLM Attempts</div><div class=val id=st-att>—</div></div>"
"<div class=card><div class=label>Compactions</div><div class=val id=st-cmp>—</div></div>"
"<div class=card><div class=label>Overflow Retries</div><div class=val id=st-ovf>—</div></div>"
"<div class=card><div class=label>Last Input Tokens</div><div class=val id=st-tok>—</div></div>"
"<div class=card><div class=label>Last Est Tokens</div><div class=val id=st-est>—</div></div>"
"<div class=card><div class=label>Active Sessions</div><div class=val id=st-ses>—</div></div>"
"<div class=card><div class=label>Request Crashes</div><div class=val id=st-crs>—</div></div>"
"</div>"

"<h2>Active Sessions</h2>"
"<table><thead><tr>"
"<th>Project Key</th><th>Task Anchor</th><th>Reqs</th><th>Compactions</th>"
"<th>Est Tokens</th><th>Idle</th><th>Uptime</th>"
"</tr></thead><tbody id=sessions-body></tbody></table>"

"<h2>Scheduler</h2>"
"<div class=grid>"
"<div class=card><div class=label>In-Flight</div><div class=val id=sc-if>—</div></div>"
"<div class=card><div class=label>Queue Depth</div><div class=val id=sc-q>—</div></div>"
"<div class=card><div class=label>Max Concurrent</div><div class=val id=sc-max>—</div></div>"
"</div>"
"<table id=sc-queue-table style='display:none'>"
"<thead><tr><th>Project</th><th>Priority</th><th>Waiting</th></tr></thead>"
"<tbody id=sc-queue-body></tbody></table>"

"<h2 id=fed-heading style='display:none'>Federation Peers</h2>"
"<table id=fed-table style='display:none'>"
"<thead><tr><th>Peer</th><th>Status</th><th>In-Flight</th><th>Queue</th><th>Checked</th></tr></thead>"
"<tbody id=fed-body></tbody></table>"

"<h2>Controls</h2>"
"<button class=btn onclick=doReload()>&#8635; Reload Config</button>"
"<button class=btn onclick=doVllm('start')>&#9654; Start vLLM</button>"
"<button class=btn onclick=doVllm('stop')>&#9632; Stop vLLM</button>"
"<button class=btn onclick=doVllm('restart')>&#8635; Restart vLLM</button>"

"<h2 style='margin-top:16px'>Recent vLLM Log</h2>"
"<div id=log>loading...</div>"

"<script>"
"const $ = id => document.getElementById(id);"
"const fmt_uptime = s => s < 60 ? s+'s' : s < 3600 ? Math.floor(s/60)+'m '+s%60+'s' : Math.floor(s/3600)+'h '+Math.floor((s%3600)/60)+'m';"
"const status_color = s => ({running:'ok', starting:'warn', stopped:'err', crashed:'err', disabled:''})[s]||'';"
"const dot_color = s => ({running:'dot-green',starting:'dot-yellow',stopped:'dot-grey',crashed:'dot-red',disabled:'dot-grey'})[s]||'dot-grey';"

"async function refresh() {"
"  $('ts').textContent = new Date().toLocaleTimeString();"
"  try {"
"    const [vl, st, sess, log, sched] = await Promise.all(["
"      fetch('/vllm/status').then(r=>r.json()),"
"      fetch('/stats').then(r=>r.json()),"
"      fetch('/sessions').then(r=>r.json()),"
"      fetch('/vllm/log?n=50').then(r=>r.json()),"
"      fetch('/scheduler').then(r=>r.json())"
"    ]);"

"    const vc = status_color(vl.status);"
"    $('vl-status').innerHTML = `<span class='status-dot ${dot_color(vl.status)}'></span>${vl.status}`;"
"    $('vl-status').className = 'val '+vc;"
"    $('vl-uptime').textContent = vl.uptime_seconds ? fmt_uptime(vl.uptime_seconds) : '—';"
"    $('vl-pid').textContent = vl.os_pid || '—';"
"    $('vl-restarts').textContent = vl.restart_count_in_window || 0;"
"    $('vl-restarts').className = 'val ' + (vl.restart_count_in_window > 0 ? 'warn' : 'ok');"

"    $('st-req').textContent = st.requests || 0;"
"    $('st-att').textContent = st.vllm_attempts || 0;"
"    $('st-cmp').textContent = st.compactions || 0;"
"    $('st-ovf').textContent = st.overflow_retries || 0;"
"    $('st-ovf').className = 'val ' + (st.overflow_retries > 0 ? 'warn' : '');"
"    $('st-tok').textContent = (st.last_input_tokens||0).toLocaleString();"
"    $('st-est').textContent = (st.last_estimated_tokens||0).toLocaleString();"
"    $('st-ses').textContent = st.active_sessions || 0;"
"    $('st-crs').textContent = st.request_crashes || 0;"
"    $('st-crs').className = 'val ' + (st.request_crashes > 0 ? 'err' : '');"

"    const rows = (sess.sessions||[]).map(s =>"
"      `<tr><td><code>${s.project_key||''}</code></td>`+"
"      `<td class=anchor title='${s.task_anchor||''}'>${s.task_anchor||'—'}</td>`+"
"      `<td>${s.request_count||0}</td>`+"
"      `<td>${s.compaction_count||0}</td>`+"
"      `<td>${(s.last_est_tokens||0).toLocaleString()}</td>`+"
"      `<td>${fmt_uptime(s.idle_seconds||0)}</td>`+"
"      `<td>${fmt_uptime(s.uptime_seconds||0)}</td></tr>`"
"    ).join('');"
"    $('sessions-body').innerHTML = rows || '<tr><td colspan=7 style=\"color:#8b949e\">No active sessions</td></tr>';"

"    const sc = sched.scheduler||{};"
"    $('sc-if').textContent  = `${sc.in_flight_total||0} / ${sc.max_concurrent||2}`;"
"    $('sc-if').className    = 'val ' + (sc.in_flight_total > 0 ? 'ok' : '');"
"    $('sc-q').textContent   = sc.queue_depth||0;"
"    $('sc-q').className     = 'val ' + (sc.queue_depth > 0 ? 'warn' : '');"
"    $('sc-max').textContent = sc.max_concurrent||2;"
"    const qrows = (sc.queue||[]).map(w =>"
"      `<tr><td>${w.project_name}</td><td>${w.priority}</td><td>${w.waiting_ms}ms</td></tr>`"
"    ).join('');"
"    if (qrows) {"
"      $('sc-queue-table').style.display='';"
"      $('sc-queue-body').innerHTML = qrows;"
"    } else {"
"      $('sc-queue-table').style.display='none';"
"    }"

"    if (sched.federation_enabled) {"
"      $('fed-heading').style.display='';"
"      $('fed-table').style.display='';"
"      const fed_status_class = s => ({available:'ok', busy:'warn', unreachable:'err'})[s]||'';"
"      const frows = (sched.peers||[]).map(p =>"
"        `<tr><td>${p.name}</td>`+"
"        `<td class='${fed_status_class(p.status)}'>${p.status}</td>`+"
"        `<td>${p.in_flight}/${p.max_concurrent}</td>`+"
"        `<td>${p.queue_depth}</td>`+"
"        `<td>${p.last_checked_s ? new Date(p.last_checked_s*1000).toLocaleTimeString() : '—'}</td></tr>`"
"      ).join('');"
"      $('fed-body').innerHTML = frows || '<tr><td colspan=5 style=\"color:#8b949e\">No peers configured</td></tr>';"
"    } else {"
"      $('fed-heading').style.display='none';"
"      $('fed-table').style.display='none';"
"    }"

"    $('log').textContent = (log.lines||[]).join('\\n');"
"    $('log').scrollTop = $('log').scrollHeight;"
"  } catch(e) { console.error(e); }"
"}"

"async function doReload() {"
"  const r = await fetch('/admin/reload', {method:'POST'}).then(x=>x.json());"
"  alert(JSON.stringify(r, null, 2));"
"}"
"async function doVllm(action) {"
"  if (action==='stop'||action==='restart') { if (!confirm('Stop vLLM (active agents will fail)?')) return; }"
"  const r = await fetch('/vllm/'+action, {method:'POST'}).then(x=>x.json());"
"  alert(JSON.stringify(r.result)); refresh();"
"}"
"refresh(); setInterval(refresh, 5000);"
"</script></body></html>"
    >>.


handle_proxy(Req0, State) ->
    Method      = cowboy_req:method(Req0),
    {ok, Body, Req1} = read_full_body(Req0),
    AllHeaders  = cowboy_req:headers(Req1),
    ReqHeaders  = filter_headers(maps:to_list(AllHeaders)),
    %% /stateless/...: for clients that cannot add "_stateless" to the body
    %% (see is_stateless_request/4); the prefix is stripped here.
    {PathQs, StatelessPath} = stateless_prefix(path_with_qs(Req1)),

    %% Classified once, so the project can be named outside the case below.
    %% Erlang will not let a variable bound in one branch be read after the
    %% case, and the token accounting in handle_result/4 needs the key that
    %% every branch knows but none can hand forward.
    Detected = case is_stateless_request(Method, PathQs, Body, StatelessPath) of
        {true, StatelessDecoded} -> {stateless_request, StatelessDecoded};
        false                    -> detect_request_type(Method, Body, AllHeaders)
    end,
    %% Peer work is SCHEDULED as "federation:<model>" but its tokens are
    %% charged to the originating project, the same way its compaction
    %% writes are tagged: the scheduling key answers "whose slot was this",
    %% the project key answers "whose work was this".
    %% The ledger (vllm_federation_ledger): a peer's request is credited as
    %% given to the peer that sent it (its x-proxy-from); a request this DGX
    %% forwards is tagged where it is forwarded. Nothing else is counted.
    vllm_federation_ledger:untag(),
    case Detected of
        {peer_request, PeerDecoded, _, _} ->
            %% A member's own token names the caller; with the shared
            %% token, only its x-proxy-from says who it is.
            From = case vllm_federation:authenticate_peer(maps:get(<<"x-proxy-auth">>, AllHeaders, <<>>)) of
                       {ok, Member} when Member =/= shared -> Member;
                       _ -> maps:get(<<"x-proxy-from">>, AllHeaders, <<"unnamed-peer">>)
                   end,
            vllm_federation_ledger:tag(given, From, request_model(PeerDecoded)),
            ok;
        _ -> ok
    end,
    %% The charter (vllm_charter): in shadow mode each new human instruction
    %% is judged beside the request; in enforce mode in front of it, and a
    %% refusal takes no slot and is not counted in the ledger.
    CharterDecision = case Detected of
        {peer_request, CPDecoded, _, _} ->
            CFrom = case vllm_federation:authenticate_peer(maps:get(<<"x-proxy-auth">>, AllHeaders, <<>>)) of
                        {ok, CM} when CM =/= shared -> CM;
                        _ -> maps:get(<<"x-proxy-from">>, AllHeaders, <<"unnamed-peer">>)
                    end,
            {peer, vllm_charter:check({peer, CFrom}, <<"federation">>,
                                      maps:get(<<"x-proxy-from">>, AllHeaders, CFrom), CPDecoded)};
        {local_request, ObsDecoded, ObsKey, ObsName} ->
            {local, vllm_charter:check(local, ObsName, ObsKey, ObsDecoded)};
        _ -> {local, allow}
    end,
    AccountKey = case Detected of
        {peer_request,  _, PeerKey,  _} -> PeerKey;
        {local_request, _, LocalKey, _} -> LocalKey;
        _                               -> <<"_stateless">>
    end,

    Result = case CharterDecision of
        {_, allow} ->
    case placed(Detected) of
        {placed, Placement, PlacedRequest} ->
            %% The model lives on another DGX (model_registry #{peer => ...}):
            %% it goes there whatever the load here. A request that arrived
            %% from a peer is never placed again (placed/1), so two DGX that
            %% each name the other cannot pass a request back and forth.
            forward_placed(Placement, PlacedRequest, PathQs, ReqHeaders, AllHeaders);
        local ->
    case Detected of
        {stateless_request, Decoded} ->
            handle_stateless_request(Decoded, PathQs, ReqHeaders, Method, Body);
        _ ->
            case Detected of
        {peer_request, Decoded, ProjectKey, ProjectName} ->
            %% Request came from a federation peer — preprocessing was already
            %% done on the originating proxy (thinking stripped, tools truncated,
            %% possibly compacted). Skip local session work; just schedule and
            %% forward to our own vLLM. Strip the peer headers before sending.
            %% Scheduled as the project "federation:<model>", not as the origin
            %% project: below every local project and capped at the shared
            %% slots (vllm_scheduler:profile/1), so this DGX's own agents
            %% keep the rest. ProjectKey still tags compaction writes.
            PeerModel = request_model(Decoded),
            PeerFedKey = <<"_federation:", PeerModel/binary>>,
            %% The member must have accepted a charter version this DGX
            %% accepted, once required (vllm_charter_accept); refused before
            %% it takes a slot or counts in the ledger.
            Sender = case vllm_federation:authenticate_peer(maps:get(<<"x-proxy-auth">>, AllHeaders, <<>>)) of
                         {ok, M} -> M;
                         _ -> undefined
                     end,
            case vllm_charter_accept:inbound_check(Sender, AllHeaders) of
                {error, CharterWhy} ->
                    vllm_stats:increment(charter_refused_inbound),
                    logger:warning("vllm_charter_accept: request from ~p refused (~p)", [Sender, CharterWhy]),
                    charter_refusal(CharterWhy);
                ok ->
            %% Among other DGXs' requests waiting for the lent slots, the
            %% one this DGX owes most credits goes first (design 7.3).
            case vllm_scheduler:acquire(PeerFedKey, <<"federation:", PeerModel/binary>>,
                                        vllm_federation_ledger:rank(Sender)) of
                ok ->
                    %% Another owner's work: nothing of it is kept here
                    %% (the charter's first operating rule), not even a
                    %% compaction summary.
                    vllm_compactor:no_retention(),
                    PeerCleanHeaders = strip_peer_headers(ReqHeaders),
                    admitted(PeerFedKey, fun() ->
                        try
                            vllm_request:execute(Decoded, PathQs, PeerCleanHeaders, ProjectKey)
                        catch
                            Class:Reason:Stacktrace ->
                                vllm_stats:increment(request_crashes),
                                logger:error(
                                    "vllm_request:execute crashed on peer request (~p:~p)~n"
                                    "  stacktrace: ~p~n  falling back to raw passthrough",
                                    [Class, Reason, Stacktrace]),
                                raw_fallback(Method, PathQs, PeerCleanHeaders, Body)
                        end
                    end);
                {error, queue_timeout} ->
                    vllm_stats:increment(queue_timeouts),
                    logger:warning("vllm_scheduler: peer request for ~s rejected "
                                   "(queue_timeout)", [ProjectName]),
                    {queue_busy, ProjectName}
            end
            end;

        {local_request, RawRequest, ProjectKey, ProjectName} ->
            %% Normal client request — preprocessing already done by
            %% detect_request_type. Apply per-project overrides BEFORE
            %% deciding local-vs-federated, so they take effect either way
            %% (e.g. a project's max_tokens_cap override should apply
            %% whether its request ends up on our GPU or a peer's).
            Request = apply_profile_overrides(RawRequest, ProjectName),
            ConvKey = vllm_preprocess:conversation_key(ProjectKey, Request),
            {Choice, SlotHeld} = admission_choice(ProjectKey, ProjectName,
                                                  request_model(Request),
                                                  vllm_preprocess:working_directory(Request),
                                                  ConvKey),
            %% The local path: this DGX's own slot (Held: taken already).
            LocalRun = fun(Held) ->
                    %% Standard local path. Live Trace (vllm_trace) reports
                    %% the slot wait and the generation when the request
                    %% carries x-fvllmp-trace; otherwise these are no-ops.
                    Trace = vllm_trace:id(AllHeaders),
                    vllm_trace:emit(Trace, <<"admission">>, <<"start">>,
                                    #{project  => ProjectName,
                                      priority => maps:get(priority,
                                                           vllm_scheduler:profile(ProjectName), 5)}),
                    AdmitT0 = erlang:monotonic_time(millisecond),
                    Admitted = case Held of
                        true  -> ok;
                        false -> vllm_scheduler:acquire(ProjectKey, ProjectName)
                    end,
                    case Admitted of
                        ok ->
                            vllm_trace:emit(Trace, <<"admission">>, <<"ok">>,
                                            #{wait_ms => erlang:monotonic_time(millisecond) - AdmitT0}),
                            vllm_trace:emit(Trace, <<"generate">>, <<"start">>, #{}),
                            admitted(ProjectKey, fun() ->
                                try
                                    vllm_trace:result(Trace,
                                        vllm_request:execute(Request, PathQs, ReqHeaders, ProjectKey))
                                catch
                                    Class:Reason:Stacktrace ->
                                        vllm_stats:increment(request_crashes),
                                        vllm_trace:emit(Trace, <<"generate">>, <<"error">>,
                                                        #{reason => <<"execute crashed, raw passthrough">>}),
                                        logger:error(
                                            "vllm_request:execute crashed (~p:~p)~n"
                                            "  request summary: ~p~n  stacktrace: ~p~n"
                                            "  falling back to raw passthrough",
                                            [Class, Reason, request_summary(Request), Stacktrace]),
                                        raw_fallback(Method, PathQs, ReqHeaders, Body)
                                end
                            end);
                        {error, queue_timeout} ->
                            vllm_stats:increment(queue_timeouts),
                            vllm_trace:emit(Trace, <<"admission">>, <<"error">>,
                                            #{reason  => <<"queue_timeout">>,
                                              wait_ms => erlang:monotonic_time(millisecond) - AdmitT0}),
                            logger:warning("vllm_scheduler: local request for ~s rejected "
                                           "(queue_timeout)", [ProjectName]),
                            {queue_busy, ProjectName}
                    end
            end,
            case Choice of
                none ->
                    %% Relay, the last resort (docs/RELAY-DESIGN.md §7): it
                    %% would wait here, no partner lends a slot, the urgent
                    %% signal was answered without one, and this DGX's owner
                    %% consented to send the model to a DGX reachable
                    %% through a partner. If nothing reaches the client
                    %% there, it runs here after all.
                    case not SlotHeld andalso relay_choice(Request, AllHeaders) of
                        {RelayTo, RelayVia} ->
                            {relayed, RelayTo, RelayVia, iolist_to_binary(jiffy:encode(Request)),
                             fun() -> LocalRun(false) end};
                        _ ->
                            LocalRun(SlotHeld)
                    end;

                Peer0 ->
                    %% A model of the same family, the family allowing it
                    %% (vllm_federation:family_of/1): the request names it.
                    {Peer, FwdRequest} = case maps:take(substitute_model, Peer0) of
                                             {SubModel, P1} ->
                                                 logger:notice("vllm_federation: ~s's ~s runs as ~s on ~s (same family)",
                                                               [ProjectName, request_model(Request), SubModel, maps:get(name, P1)]),
                                                 {P1, Request#{<<"model">> => SubModel}};
                                             error -> {Peer0, Request}
                                         end,
                    %% Local vLLM is at capacity AND a peer has available
                    %% slots. Forward the PREPROCESSED (and profile-
                    %% overridden) request so the peer skips preprocessing
                    %% entirely. The peer's own scheduler tracks the slot —
                    %% we do NOT acquire a local slot for a request that
                    %% will run on the peer's GPU, not ours.
                    PreprocessedBody = iolist_to_binary(jiffy:encode(FwdRequest)),
                    logger:notice("vllm_federation: routing ~s to peer ~s "
                                  "(~p bytes preprocessed)",
                                  [ProjectName,
                                   maps:get(name, Peer, <<"unknown">>),
                                   byte_size(PreprocessedBody)]),
                    vllm_stats:increment(federated_requests),
                    vllm_trace:emit(vllm_trace:id(AllHeaders), <<"admission">>, <<"ok">>,
                                    #{project      => ProjectName,
                                      offloaded_to => maps:get(name, Peer, <<"peer">>)}),
                    vllm_federation_ledger:tag(received, maps:get(name, Peer, <<>>), request_model(FwdRequest)),
                    case remember_on_success(ConvKey, Peer,
                                             vllm_federation:forward(Peer, PreprocessedBody, PathQs, ReqHeaders)) of
                        {error, Reason} ->
                            %% Peer turned out to be unreachable/stale cache —
                            %% fall back to running it LOCALLY rather than
                            %% failing the request outright. This costs the
                            %% local queue wait we were trying to avoid, but
                            %% a slow success beats a hard failure.
                            federation_fallback(Peer, Reason, Method, PathQs, ReqHeaders, Body,
                                                Request, ProjectKey, ProjectName);
                        {ok, 503, _RH, _RB} ->
                            %% The peer's own queue for its shared slot timed
                            %% out: it is busy after all (its status was a poll
                            %% old). Its "busy" is not an answer for the agent;
                            %% run the request here instead.
                            federation_fallback(Peer, peer_busy, Method, PathQs, ReqHeaders, Body,
                                                Request, ProjectKey, ProjectName);
                        {ok, Status, _RH, _RB} when Status >= 500 ->
                            %% Any other server error from the peer (its
                            %% model crashed or restarted, a gateway error):
                            %% nothing has reached the agent yet, so the
                            %% request runs here, once. A 4xx is the
                            %% request's own fault and would fail here too.
                            federation_fallback(Peer, {peer_status, Status}, Method, PathQs, ReqHeaders,
                                                Body, Request, ProjectKey, ProjectName);
                        {stream, ConnPid, Ref, Status, _RH} when Status >= 500 ->
                            %% The same, for an error that arrived as a
                            %% stream: only its headers are in, nothing was
                            %% sent on. (A stream that breaks after it began
                            %% can not be retried: part of it reached the agent.)
                            vllm_peer_conn:release(ConnPid, Ref),
                            federation_fallback(Peer, {peer_status, Status}, Method, PathQs, ReqHeaders,
                                                Body, Request, ProjectKey, ProjectName);
                        FedResult ->
                            FedResult
                    end
            end;

        passthrough ->
            HeadersWithLen = set_content_length(ReqHeaders, Body),
            vllm_upstream:request(method_atom(Method), PathQs, HeadersWithLen, Body)
    end
    end
    end;
        {Who, Refused} ->
            vllm_federation_ledger:untag(),
            {charter_refused, Who, Refused}
    end,

    handle_result(Result, Req1, State, AccountKey).

refusal_reply(Status, Anthropic, AType, OCode, Msg, Hdrs, Req0, State) ->
    Body = case Anthropic of
               true -> #{<<"type">> => <<"error">>, <<"error">> => #{<<"type">> => AType, <<"message">> => Msg}};
               false -> #{<<"error">> => #{<<"message">> => Msg, <<"type">> => AType, <<"code">> => OCode}}
           end,
    Req = cowboy_req:reply(Status, Hdrs#{<<"content-type">> => <<"application/json">>}, jiffy:encode(Body), Req0),
    {ok, Req, State}.

%% relay_choice(Request, Headers) -> {To, Via} | none: whether this request
%% may go to a DGX reachable through a partner (docs/RELAY-DESIGN.md §7).
relay_choice(Request, Headers) ->
    Model = request_model(Request),
    case vllm_config:get(federation_enabled, false)
         andalso maps:get(<<"x-fvllmp-no-relay">>, Headers, <<>>) =/= <<"1">>
         andalso is_binary(Model)
         andalso vllm_federation_burst:tried(Model) of
        true -> vllm_relay:best_route(Model);
        false -> none
    end.

%% placed(Detected) -> local | {placed, Placement, Request}
%% Only this DGX's own callers' requests (local or stateless) are placed;
%% a peer's request runs where it arrived.
placed({stateless_request, Decoded}) ->
    placed_model(maps:remove(<<"_stateless">>, Decoded));
placed({local_request, Request, _ProjectKey, ProjectName}) ->
    placed_model(apply_profile_overrides(Request, ProjectName));
placed(_) ->
    local.

placed_model(Request) ->
    case vllm_federation:placement(request_model(Request)) of
        local -> local;
        Placement -> {placed, Placement, Request}
    end.

%% admission_choice(ProjectKey, ProjectName, Model, Cwd) -> {none | Peer, SlotHeld}
%% Where a local client's request runs. With overflow (federation on,
%% federation_prefer_local), a free local slot is taken at once
%% (vllm_scheduler:try_acquire/2), so the decision and the slot are one
%% step; only a request that would wait asks for a peer, and queues here
%% if no peer has room. Without overflow, as before.
admission_choice(ProjectKey, ProjectName, Model, Cwd, ConvKey) ->
    %% A conversation that moved to a peer stays there while the peer can
    %% take it (vllm_federation:sticky_peer/2): its prefix is cached there.
    case vllm_federation:sticky_peer(ConvKey, Model) of
        none -> admission_choice(ProjectKey, ProjectName, Model, Cwd);
        Sticky -> {Sticky, false}
    end.

admission_choice(ProjectKey, ProjectName, Model, Cwd) ->
    %% A team that prefers the peer (federation_prefer_peer, by working
    %% directory) goes there first, without taking a local slot; only when no
    %% peer lends one does it fall through to the usual local-first admission.
    case vllm_federation:prefer_peer(Cwd, Model) of
        none -> admission_local_first(ProjectKey, ProjectName, Model);
        Peer -> {Peer, false}
    end.

admission_local_first(ProjectKey, ProjectName, Model) ->
    %% Backfill (vllm_federation_burst): this DGX lent its own slots on, and
    %% a peer lent it as many for its own work: that work goes there first.
    case vllm_federation:pick_named_peer(vllm_federation_burst:backfill_peers(Model), Model) of
        none -> admission_local_first_(ProjectKey, ProjectName, Model);
        BackfillPeer -> {BackfillPeer, false}
    end.

admission_local_first_(ProjectKey, ProjectName, Model) ->
    Overflow = vllm_config:get(federation_enabled, false)
               andalso vllm_config:get(federation_prefer_local, true),
    case Overflow andalso vllm_scheduler:try_acquire(ProjectKey, ProjectName) of
        ok -> {none, true};
        _  ->
            case vllm_federation:best_available_peer(ProjectKey, ProjectName, Model) of
                none ->
                    %% It waits here and no peer lends a free slot: an urgent
                    %% signal to the peers' emergency reserves (at most once a
                    %% minute; vllm_federation_burst).
                    Overflow andalso vllm_federation_burst:need(Model),
                    {none, false};
                Peer ->
                    {Peer, false}
            end
    end.

forward_placed({peer, Peer}, Request, PathQs, ReqHeaders, AllHeaders) ->
    Name = maps:get(name, Peer, <<"peer">>),
    vllm_federation_ledger:tag(received, Name, request_model(Request)),
    vllm_stats:increment(placed_requests),
    vllm_trace:emit(vllm_trace:id(AllHeaders), <<"admission">>, <<"ok">>,
                    #{model => request_model(Request), placed_on => Name}),
    case vllm_federation:forward(Peer, iolist_to_binary(jiffy:encode(Request)), PathQs, ReqHeaders) of
        {error, Reason} ->
            vllm_federation_ledger:untag(),
            logger:warning("vllm_federation: ~s runs on ~s, which could not take it (~p)",
                           [request_model(Request), Name, Reason]),
            placed_unavailable(request_model(Request), Name, unreachable);
        Result ->
            %% Including the peer's own 503 when its queue timed out: its
            %% answer, passed on; there is no local copy of the model to try.
            Result
    end;
forward_placed({unavailable, Name, Why}, Request, _PathQs, _ReqHeaders, _AllHeaders) ->
    logger:warning("vllm_federation: ~s runs on ~s, which is unavailable (~p)",
                   [request_model(Request), Name, Why]),
    placed_unavailable(request_model(Request), Name, Why).

%% A clear failure: a model that runs elsewhere and cannot be reached is
%% never answered by a model that runs here (an image request answered by
%% a text-only model is confidently wrong, not recoverable).
placed_unavailable(Model, PeerName, Why) ->
    vllm_stats:increment(placed_unavailable),
    Reason = case Why of
                 model_down -> [", where the model is down right now (its server answers; the model does not)"];
                 charter_mismatch -> [", which has not accepted the same federation charter version as this DGX "
                                      "(maintenance/federation.sh charter list)"];
                 _          -> [", which cannot be reached right now"]
             end,
    Message = iolist_to_binary([Model, " runs on ", PeerName, Reason, "; try again shortly."]),
    {ok, 503, [{<<"content-type">>, <<"application/json">>}],
     jiffy:encode(#{<<"error">> => #{<<"message">> => Message, <<"type">> => <<"model_unavailable">>,
                                     <<"code">> => 503}})}.

%% A member's request refused under the charter rule (vllm_charter_accept):
%% no version accepted by both owners.
charter_refusal(Why) ->
    Message = iolist_to_binary(
                ["Refused: this DGX and yours have not both accepted the same federation charter version (",
                 atom_to_binary(Why), "). See docs/charter/ and maintenance/federation.sh charter list."]),
    {ok, 403, [{<<"content-type">>, <<"application/json">>}],
     jiffy:encode(#{<<"type">> => <<"error">>,
                    <<"error">> => #{<<"type">> => <<"permission_error">>, <<"code">> => atom_to_binary(Why),
                                     <<"message">> => Message}})}.

%% A conversation whose turn the peer answered is kept there (sticky); one
%% the peer failed runs here again, and is forgotten.
remember_on_success(ConvKey, Peer, Result) ->
    case Result of
        {ok, S, _, _} when S < 500 -> vllm_federation:remember(ConvKey, Peer);
        {stream, _, _, S, _} when S < 500 -> vllm_federation:remember(ConvKey, Peer);
        _ -> vllm_federation:forget(ConvKey)
    end,
    Result.

%% A request routed to a peer that could not take it runs here after all,
%% in a local slot held through a streamed answer like any local request.
federation_fallback(Peer, Reason, Method, PathQs, ReqHeaders, Body, Request, ProjectKey, ProjectName) ->
    vllm_federation_ledger:untag(),   % it runs here: nothing received from the peer
    logger:warning("vllm_federation: forward to ~s failed (~p), falling back to local vLLM",
                   [maps:get(name, Peer, <<"unknown">>), Reason]),
    vllm_stats:increment(federation_fallback_to_local),
    case vllm_scheduler:acquire(ProjectKey, ProjectName) of
        ok ->
            admitted(ProjectKey, fun() ->
                try
                    vllm_request:execute(Request, PathQs, ReqHeaders, ProjectKey)
                catch
                    Class:R2:ST2 ->
                        vllm_stats:increment(request_crashes),
                        logger:error("vllm_request:execute crashed during federation "
                                     "fallback (~p:~p)~n  stacktrace: ~p", [Class, R2, ST2]),
                        raw_fallback(Method, PathQs, ReqHeaders, Body)
                end
            end);
        {error, queue_timeout} ->
            vllm_stats:increment(queue_timeouts),
            logger:warning("vllm_scheduler: federation fallback for ~s rejected "
                           "(queue_timeout — both peer and local queue full)", [ProjectName]),
            {queue_busy, ProjectName}
    end.

%% admitted(SlotKey, Fun) runs Fun in a scheduler slot already acquired
%% under SlotKey and releases it when the answer is complete. A streamed
%% answer is not complete when Fun returns — vllm_request:execute hands back
%% the stream once the headers arrive, and handle_result/4 pumps it later —
%% so a stream keeps its slot: {held_stream, SlotKey, Stream}, released after
%% the last chunk. Releasing at the headers let a DGX run more requests than
%% it has slots and report itself idle while busy, so federation could not
%% see when to offload. (If the handler dies mid-stream the scheduler's
%% monitor releases the slot.)
admitted(SlotKey, Fun) ->
    try Fun() of
        {stream, _ConnPid, _StreamRef, _Status, _Headers} = Stream ->
            {held_stream, SlotKey, Stream};
        Result ->
            vllm_scheduler:release(self(), SlotKey),
            Result
    catch
        Class:Reason:Stacktrace ->
            vllm_scheduler:release(self(), SlotKey),
            erlang:raise(Class, Reason, Stacktrace)
    end.

%% Apply per-project resource profile overrides to the request before
%% forwarding. Lets individual projects get a different max_tokens_cap or
%% thinking budget without changing the global default for everyone.
apply_profile_overrides(Request, ProjectName) ->
    Profile = vllm_scheduler:profile(ProjectName),
    R0 = case maps:find(max_tokens_cap, Profile) of
        {ok, Cap} -> vllm_preprocess:cap_max_tokens(Request, Cap);
        error     -> Request
    end,
    R0.

%% Last-resort fallback when our preprocessing/retry pipeline crashes on an
%% unexpected request shape: re-decode the ORIGINAL body, apply only the
%% max_tokens cap (no thinking-strip/truncation/anchor/compaction), and send
%% it directly — single attempt, no retry loop. The agent still gets a
%% response for this turn (without proxy enhancements) instead of a hard 500.
raw_fallback(Method, PathQs, Headers, Body) ->
    NewBody = try
        Decoded = jiffy:decode(Body, [return_maps]),
        MaxTokensCap = vllm_config:get(max_tokens_cap, 4096),
        %% jiffy:encode/1 can return iodata() (sometimes a list of
        %% binaries), not always a flat binary(). Normalise here so every
        %% downstream consumer (set_content_length's iolist_size handles
        %% either, but flat binary is the safer/expected shape elsewhere).
        iolist_to_binary(jiffy:encode(vllm_preprocess:cap_max_tokens(Decoded, MaxTokensCap)))
    catch
        _:_ -> Body
    end,
    HeadersWithLen = set_content_length(Headers, NewBody),
    vllm_upstream:request(method_atom(Method), PathQs, HeadersWithLen, NewBody).

%% Compact, loggable summary of a request map — avoids dumping full
%% conversation content (which can be huge) while still showing the shapes
%% that matter for debugging (message count, system field type, etc).
request_summary(Request) when is_map(Request) ->
    Messages = maps:get(<<"messages">>, Request, []),
    #{
        model       => maps:get(<<"model">>, Request, undefined),
        max_tokens  => maps:get(<<"max_tokens">>, Request, undefined),
        stream      => maps:get(<<"stream">>, Request, undefined),
        msg_count   => safe_length(Messages),
        system_type => term_shape(maps:get(<<"system">>, Request, undefined)),
        last_msg    => last_msg_shape(Messages)
    };
request_summary(Other) ->
    {non_map_request, term_shape(Other)}.

safe_length(L) when is_list(L) -> length(L);
safe_length(Other) -> {not_a_list, term_shape(Other)}.

last_msg_shape([]) -> none;
last_msg_shape(L) when is_list(L) ->
    case lists:last(L) of
        #{<<"role">> := Role, <<"content">> := Content} ->
            #{role => Role, content_type => term_shape(Content)};
        Other ->
            term_shape(Other)
    end;
last_msg_shape(Other) -> term_shape(Other).

term_shape(B) when is_binary(B)  -> {binary, byte_size(B)};
term_shape(L) when is_list(L)    -> {list, length(L)};
term_shape(M) when is_map(M)     -> {map, maps:keys(M)};
term_shape(undefined)            -> undefined;
term_shape(Other)                -> {other, Other}.

%% Decode + preprocess JSON bodies that look like /v1/messages requests.
%%
%% Three outcomes:
%%   passthrough              — not JSON / not a messages request (GET
%%                               /v1/models, empty body, malformed JSON).
%%                               Nothing we can safely transform; sent as-is.
%%   {processed, Req, PKey}   — full session preprocessing succeeded:
%%                               thinking-strip, truncation, anchor/memory,
%%                               proactive compaction all applied.
%%   {processed, Decoded, PKey} — JSON decoded fine and looks like a
%%                               /v1/messages request, but vllm_session:preprocess
%%                               failed or timed out (e.g. its gen_statem was
%%                               mid-compaction). DEGRADED: session-specific
%%                               enrichment (anchor, memory, thinking-strip,
%%                               truncation) is skipped, but this STILL goes
%%                               through vllm_request:execute — so max_tokens
%%                               is capped and the overflow retry/reactive
%%                               compaction safety net still applies. This is
%%                               what prevents the raw, uncapped max_tokens
%%                               from ever reaching vLLM (the bug that caused
%%                               "76001 input + 64000 output > 140000").
%% ── Stateless requests (e.g. pearl's classifier calls) ──────────────────────
%%
%% A request that sets "_stateless": true bypasses vllm_session entirely —
%% no project_key derivation, no TrajRAG lookup, no task-anchor injection,
%% no proactive compaction. It still goes through model_registry
%% resolution (vllm_request:execute/4 does that internally) and its own
%% dedicated admission-control pool (vllm_stateless_scheduler), so GPU
%% usage is still governed — just not through the machinery built for
%% multi-turn agent conversations, which doesn't apply to a single-shot
%% classification call and actively causes problems if forced through it
%% (see docs/EXTERNAL_ROUTING_DESIGN_B.md's "stateless mode" section for
%% the full rationale: without this, classification calls derived a
%% degenerate, often-identical project_key and collapsed onto ONE shared
%% vllm_session process, serializing unrelated agents' classify calls
%% through a single mailbox and injecting a stale task-anchor forever
%% after the first call).
%%
%% Deliberately does NOT participate in federation — a classify call is
%% small and fast enough that forwarding it to a peer DGX would likely
%% cost more in round-trip latency than it saves in local GPU time. If
%% that assumption stops holding for your workload, federation support
%% could be added the same way peer_request handling works for normal
%% requests.
%%
%% Clients that cannot add "_stateless" to the body are stateless too:
%%   - paths under /stateless/ (stripped before forwarding): an OpenAI-SDK
%%     client such as OpenMemory's mem0 uses the base URL
%%     http://vllm-proxy:8002/stateless/v1. Its calls share one system
%%     prompt, so through vllm_session they would collapse onto one session
%%     and get a stale task anchor, the problem described above;
%%   - /v1/embeddings, which never belongs to a conversation. Without the
%%     flag, an embedding request went down the session path and came back
%%     404 from the chat model.
is_stateless_request(<<"POST">>, PathQs, Body, StatelessPath) when Body =/= <<>> ->
    case safe_decode(Body) of
        {ok, Decoded} when is_map(Decoded) ->
            case StatelessPath
                 orelse is_embeddings(PathQs)
                 orelse maps:get(<<"_stateless">>, Decoded, false) =:= true of
                true  -> {true, Decoded};
                false -> false
            end;
        _ ->
            false
    end;
is_stateless_request(_Method, _PathQs, _Body, _StatelessPath) ->
    false.

stateless_prefix(<<"/stateless/", Rest/binary>>) -> {<<"/", Rest/binary>>, true};
stateless_prefix(PathQs)                          -> {PathQs, false}.

is_embeddings(<<"/v1/embeddings", _/binary>>) -> true;
is_embeddings(_PathQs)                        -> false.

handle_stateless_request(Decoded, PathQs, ReqHeaders, Method, RawBody) ->
    CleanRequest = without_unsupported(PathQs, maps:remove(<<"_stateless">>, Decoded)),
    %% Synthetic project key — never used for real TrajRAG writes since
    %% vllm_session is never invoked for this path at all. Only surfaces
    %% in logs and vllm_stats project-tagged counters, if any.
    ProjectKey = <<"_stateless">>,
    case vllm_stateless_scheduler:acquire() of
        ok ->
            try
                vllm_request:execute(CleanRequest, PathQs, ReqHeaders, ProjectKey)
            catch
                Class:Reason:Stacktrace ->
                    vllm_stats:increment(request_crashes),
                    logger:error(
                        "vllm_request:execute crashed on stateless request (~p:~p)~n"
                        "  stacktrace: ~p~n  falling back to raw passthrough",
                        [Class, Reason, Stacktrace]),
                    raw_fallback(Method, PathQs, ReqHeaders, RawBody)
            after
                vllm_stateless_scheduler:release(self())
            end;
        {error, queue_timeout} ->
            vllm_stats:increment(stateless_queue_timeouts),
            logger:warning("vllm_stateless_scheduler: request rejected (queue_timeout)"),
            {queue_busy, ProjectKey}
    end.

%% The embedding models served here have one fixed size (nomic-embed-text:
%% 768, not Matryoshka), and vLLM rejects any "dimensions" for them, even
%% the model's own. OpenAI clients (mem0's) send one unconditionally, so it
%% is dropped; the vectors keep the model's size.
without_unsupported(PathQs, Request) ->
    case is_embeddings(PathQs) of
        true  -> maps:remove(<<"dimensions">>, Request);
        false -> Request
    end.

%% The model a request asks for, else the one vllm-server serves.
request_model(Request) ->
    case maps:get(<<"model">>, Request, undefined) of
        Model when is_binary(Model), Model =/= <<>> -> Model;
        _ -> iolist_to_binary(vllm_config:get(vllm_served_model_name, "Qwen3-Coder-Next"))
    end.

%% ── Federation: incoming request classification ─────────────────────────────
%% Three possible outcomes for an incoming POST:
%%   {peer_request, Decoded, ProjectKey, ProjectName}
%%       Came from a federation peer (X-Proxy-Auth + X-Proxy-Preprocessed
%%       headers present and the token validates). The body was ALREADY
%%       preprocessed by the originating proxy — do NOT run it through
%%       vllm_session again (that would double-strip thinking, double-
%%       truncate tools, etc). Just decode, derive routing keys, and
%%       hand straight to vllm_request:execute.
%%   {local_request, Request, ProjectKey, ProjectName}
%%       Normal client request — full local preprocessing pipeline ran
%%       (same as the old try_preprocess/2 always did).
%%   passthrough
%%       Not a /v1/messages-shaped request — forward unmodified.
detect_request_type(<<"POST">>, Body, Headers) when Body =/= <<>> ->
    case is_authenticated_peer_request(Headers) of
        true ->
            case safe_decode(Body) of
                {ok, Decoded} when is_map(Decoded) ->
                    case maps:is_key(<<"messages">>, Decoded) of
                        true ->
                            ProjectKey  = vllm_preprocess:project_key(Decoded),
                            ProjectName = vllm_preprocess:project_name(Decoded),
                            vllm_stats:increment(federated_requests_received),
                            {peer_request, Decoded, ProjectKey, ProjectName};
                        false ->
                            passthrough
                    end;
                _ ->
                    passthrough
            end;
        false ->
            case try_preprocess(<<"POST">>, Body) of
                {processed, Req, PK, PN} -> {local_request, Req, PK, PN};
                Other                    -> Other
            end
    end;
detect_request_type(_Method, _Body, _Headers) ->
    passthrough.

%% Checks for the X-Proxy-Auth header AND validates the token. Also
%% requires federation_enabled=true — a request bearing the marker
%% headers is only ever treated as a trusted peer request when federation
%% is explicitly turned on, even if its token happens to match. This
%% closes the corner case where the (publicly-documented) placeholder
%% token in sys.config's comments was never actually changed: with
%% federation disabled, NOTHING can claim peer status regardless of what
%% token it presents.
is_authenticated_peer_request(Headers) ->
    case vllm_config:get(federation_enabled, false) of
        false -> false;
        true ->
            case maps:find(<<"x-proxy-auth">>, Headers) of
                {ok, Token} ->
                    vllm_federation:validate_peer_token(Token) =:= ok;
                error ->
                    false
            end
    end.

%% Strip federation marker headers before forwarding to our OWN local
%% vLLM (they're meaningless past this point and shouldn't leak through).
strip_peer_headers(Headers) ->
    [{K, V} || {K, V} <- Headers,
              K =/= <<"x-proxy-auth">>,
              K =/= <<"x-proxy-preprocessed">>,
              K =/= <<"x-fed-charter">>,
              K =/= <<"x-fed-charter-acceptance">>].


try_preprocess(<<"POST">>, Body) ->
    case safe_decode(Body) of
        {ok, Decoded} when is_map(Decoded) ->
            case maps:is_key(<<"messages">>, Decoded) of
                true ->
                    ProjectKey  = vllm_preprocess:project_key(Decoded),
                    ProjectName = vllm_preprocess:project_name(Decoded),
                    case safe_session_preprocess(ProjectKey, Decoded) of
                        {ok, Request} -> {processed, Request, ProjectKey, ProjectName};
                        error         -> {processed, Decoded,  ProjectKey, ProjectName}
                    end;
                false ->
                    passthrough
            end;
        _ ->
            passthrough
    end;
try_preprocess(_Method, _Body) ->
    passthrough.

safe_decode(Body) ->
    try
        {ok, jiffy:decode(Body, [return_maps])}
    catch
        _:_ -> error
    end.

safe_session_preprocess(ProjectKey, Decoded) ->
    try
        {ok, SessionPid} = vllm_session_sup:get_or_start(ProjectKey),
        vllm_session:preprocess(SessionPid, Decoded)
    catch
        Class:Reason ->
            logger:warning(
                "vllm_handler: session preprocess failed for ~s (~p:~p), "
                "degrading to cap+retry for this request "
                "(request: ~p)",
                [ProjectKey, Class, summarize_reason(Reason), request_summary(Decoded)]),
            error
    end.

%% gen_statem:call timeouts embed the full call argument — which for
%% {preprocess, Request} includes the ENTIRE request map (every message,
%% every tool definition). Strip that out before logging; keep just the
%% timeout duration.
summarize_reason({timeout, {gen_statem, call, [_Pid, {preprocess, _Req}, Timeout]}}) ->
    {preprocess_timeout, Timeout};
summarize_reason({timeout, {gen_statem, call, [_Pid, _Req, Timeout]}}) ->
    {call_timeout, Timeout};
summarize_reason(Other) ->
    Other.

%% ── Result handling ──────────────────────────────────────────────────────────

%% A refusal under the charter (vllm_charter, enforce mode): 403 in the
%% client's own format, with the category and the check's id (the owner may
%% override a refusal outside the charter's core); the judge down: 503 for
%% another DGX's work, and for local work unless charter_unavailable_local
%% is allow (vllm_charter:check/4 then lets it run).
handle_result({charter_refused, Who, Refused}, Req0, State, ProjectKey) ->
    Anthropic = binary:match(cowboy_req:path(Req0), <<"/v1/messages">>) =/= nomatch,
    case Refused of
        {refuse, Cat, Id, Abs} ->
            Msg = <<(vllm_charter:refusal(Cat))/binary, " Check ", Id/binary,
                    (case Abs of true -> <<" (absolute: no override).">>; false -> <<".">> end)/binary>>,
            refusal_reply(403, Anthropic, <<"permission_error">>, <<"charter_refused">>, Msg,
                          #{<<"x-charter-violation">> => Cat, <<"x-charter-check">> => Id}, Req0, State);
        {unavailable, Why} ->
            _ = Who, _ = ProjectKey,
            Msg = iolist_to_binary(io_lib:format("The federation charter's check is not available (~p): "
                                                 "nothing runs unchecked here. Try again shortly.", [Why])),
            refusal_reply(503, Anthropic, <<"overloaded_error">>, <<"charter_unavailable">>, Msg,
                          #{<<"x-charter-violation">> => <<"unavailable">>}, Req0, State)
    end;
handle_result({relayed, To, Via, Json, Fallback}, Req0, State, ProjectKey) ->
    vllm_stats:increment(relayed_requests),
    case vllm_relay_forward:to_client(To, Via, Json, Req0) of
        {ok, Req1, {In, Out}} ->
            add_tokens(ProjectKey, In, Out),
            {ok, Req1, State};
        {error, Why} ->
            vllm_stats:increment(relay_fallback_to_local),
            logger:notice("vllm_relay: ~s via ~s did not answer (~p); running it here", [To, Via, Why]),
            handle_result(Fallback(), Req0, State, ProjectKey)
    end;
handle_result({held_stream, SlotKey, Stream}, Req0, State, ProjectKey) ->
    try
        handle_result(Stream, Req0, State, ProjectKey)
    after
        vllm_scheduler:release(self(), SlotKey)
    end;
handle_result({stream, ConnPid, StreamRef, Status, RH}, Req0, State, ProjectKey) ->
    CowHeaders = headers_to_map(filter_headers(RH)),
    Req1 = cowboy_req:stream_reply(Status, CowHeaders, Req0),
    pump_stream(ConnPid, StreamRef, Req1, ProjectKey),
    {ok, Req1, State};

handle_result({ok, Status, _RH, RB} = Result, Req0, State, ProjectKey) when Status >= 200, Status < 300 ->
    record_usage_from_body(RB, ProjectKey),
    handle_result_pass(Result, Req0, State);

handle_result({ok, _Status, _RH, _RB} = Result, Req0, State, _ProjectKey) ->
    handle_result_pass(Result, Req0, State);

handle_result({queue_busy, ProjectName}, Req0, State, _ProjectKey) ->
    %% Scheduler queue_timeout_ms expired before a slot opened — return 503
    %% so the client can back off and retry rather than blocking forever
    %% or getting a misleading 502.
    Body = jiffy:encode(#{
        <<"type">>  => <<"error">>,
        <<"error">> => #{
            <<"type">>    => <<"proxy_error">>,
            <<"message">> => <<"vLLM scheduler queue full — retry after a moment">>,
            <<"project">> => ProjectName
        }
    }),
    Req1 = cowboy_req:reply(503, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req1, State};

handle_result({error, Reason}, Req0, State, _ProjectKey) ->
    Body = jiffy:encode(#{
        <<"type">>  => <<"error">>,
        <<"error">> => #{
            <<"type">>    => <<"proxy_error">>,
            <<"message">> => iolist_to_binary(io_lib:format("~p", [Reason]))
        }
    }),
    Req1 = cowboy_req:reply(502, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req1, State}.

handle_result_pass({ok, Status, RH, RB}, Req0, State) ->
    CowHeaders = headers_to_map(filter_headers(RH)),
    Req1 = cowboy_req:reply(Status, CowHeaders, RB, Req0),
    {ok, Req1, State}.

%% Parse {"usage":{"input_tokens":N,"output_tokens":M}} from a successful
%% NON-STREAMING response body and record it. This is REAL, ground-truth
%% token usage from vLLM — not our own estimate — so it's the most
%% authoritative signal available for ongoing calibration. Previously
%% last_input_tokens in /stats was ONLY updated on overflow ERRORS, making
%% it stale/misleading outside of failure scenarios; this keeps it current
%% on every successful request too.
record_usage_from_body(RB) ->
    record_usage_from_body(RB, undefined).

%% A buffered response states its usage once and finally, so unlike the
%% streaming path there is nothing to accumulate: what is here is the whole
%% cost of the request.
record_usage_from_body(RB, ProjectKey) ->
    try
        Decoded = jiffy:decode(RB, [return_maps]),
        case normalise_usage(maps:get(<<"usage">>, Decoded, undefined)) of
            #{<<"input_tokens">> := In} = Usage ->
                vllm_stats:set(last_input_tokens, In),
                Out = case maps:get(<<"output_tokens">>, Usage, undefined) of
                    O when is_integer(O) -> vllm_stats:set(last_real_output_tokens, O), O;
                    _ -> undefined
                end,
                case ProjectKey of
                    undefined -> ok;
                    _         -> add_tokens(ProjectKey, In, Out)
                end;
            _ -> ok
        end
    catch
        _:_ -> ok  %% not JSON, or no usage field — fine, just skip
    end.

%% OpenAI's usage names, as Anthropic's: {"prompt_tokens", "completion_tokens"}
%% -> {"input_tokens", "output_tokens"}. Anything else as it is.
normalise_usage(#{<<"input_tokens">> := _} = U) -> U;
normalise_usage(#{<<"prompt_tokens">> := In} = U) ->
    #{<<"input_tokens">> => In, <<"output_tokens">> => maps:get(<<"completion_tokens">>, U, undefined)};
normalise_usage(U) -> U.

%% Pump gun SSE chunks into the cowboy stream. Closes the gun connection
%% on completion, client disconnect, error, or timeout. Also sniffs each
%% chunk (best-effort, may rarely miss matches split across chunks) for:
%%   - "stop_reason":"max_tokens" — tracks responses cut off by the
%%     proxy's max_tokens cap (see /stats: max_tokens_stops)
%%   - "input_tokens":N / "output_tokens":M — REAL usage numbers from
%%     vLLM (Anthropic's streaming protocol reports these in the
%%     message_start / message_delta events). This is ground truth, not
%%     our own estimate, so it's the most authoritative signal available
%%     for ongoing chars_per_token calibration. Most real Claude Code
%%     traffic is streaming, so this — not the non-streaming JSON parse
%%     in record_usage_from_body/1 — is what keeps /stats current for
%%     the bulk of real traffic.
-define(STOP_REASON_MAX_TOKENS, <<"\"stop_reason\":\"max_tokens\"">>).
%% Anthropic's names (input/output_tokens) and OpenAI's (prompt/completion_tokens):
%% an OpenAI-format answer was never counted (found 2026-10-31, federation ledger).
-define(INPUT_TOKENS_RE, "\"(?:input_tokens|prompt_tokens)\":\\s*(\\d+)").
-define(OUTPUT_TOKENS_RE, "\"(?:output_tokens|completion_tokens)\":\\s*(\\d+)").
-define(SSE_OVERLAP_SIZE, 64).

pump_stream(ConnPid, StreamRef, Req, ProjectKey) ->
    pump_stream(ConnPid, StreamRef, Req, ProjectKey, <<>>, {undefined, undefined}).

%% Seen carries the newest {InputTokens, OutputTokens} this stream has
%% reported, and is committed to the project's counters EXACTLY ONCE, on
%% whichever way the stream ends.
%%
%% Once, because output_tokens is cumulative within a response: vLLM
%% re-reports it, larger, on every message_delta, so adding each value seen
%% would charge a 500-token answer some tens of thousands of tokens.
%%
%% On every ending, not just the clean one, because a stream that errored,
%% dropped or timed out still spent everything it had generated up to that
%% point. Dropping those would make a project look cheaper precisely when it
%% was wasting the most.
pump_stream(ConnPid, StreamRef, Req, ProjectKey, Overlap, Seen) ->
    %% A shared peer connection (vllm_peer_conn) tells its owner, not this
    %% process, when it goes down: watch it, so a lost connection ends the
    %% stream now rather than after gun_stream_timeout.
    MRef = erlang:monitor(process, ConnPid),
    try pump_stream(ConnPid, StreamRef, Req, ProjectKey, Overlap, Seen, MRef)
    after erlang:demonitor(MRef, [flush])
    end.

pump_stream(ConnPid, StreamRef, Req, ProjectKey, Overlap, Seen, MRef) ->
    Timeout = vllm_config:get(gun_stream_timeout, 300000),
    receive
        {gun_data, ConnPid, StreamRef, fin, Data} ->
            commit_stream_tokens(ProjectKey, merge_seen(Seen, scan_sse_chunk(Overlap, Data))),
            safe_stream_body(Data, fin, Req),
            vllm_peer_conn:release(ConnPid, StreamRef);

        {gun_data, ConnPid, StreamRef, nofin, Data} ->
            Seen1 = merge_seen(Seen, scan_sse_chunk(Overlap, Data)),
            case safe_stream_body(Data, nofin, Req) of
                ok ->
                    pump_stream(ConnPid, StreamRef, Req, ProjectKey,
                                sse_overlap(Overlap, Data), Seen1, MRef);
                error ->
                    %% The client went away mid-stream. vLLM keeps generating
                    %% (it is not cancelled), but what it has already produced
                    %% was still spent on this project.
                    commit_stream_tokens(ProjectKey, Seen1),
                    vllm_peer_conn:release(ConnPid, StreamRef)
            end;

        {gun_error, ConnPid, StreamRef, Reason} ->
            logger:notice("vllm_handler: stream error ~p", [Reason]),
            commit_stream_tokens(ProjectKey, Seen),
            safe_stream_body(<<>>, fin, Req),
            vllm_peer_conn:release(ConnPid, StreamRef);

        {'DOWN', MRef, process, ConnPid, Reason} ->
            logger:notice("vllm_handler: upstream connection ended: ~p", [Reason]),
            commit_stream_tokens(ProjectKey, Seen),
            safe_stream_body(<<>>, fin, Req);

        {gun_down, ConnPid, _Protocol, Reason, _KilledStreams} ->
            logger:notice("vllm_handler: upstream connection down: ~p", [Reason]),
            commit_stream_tokens(ProjectKey, Seen),
            safe_stream_body(<<>>, fin, Req),
            vllm_peer_conn:release(ConnPid, StreamRef)

    after Timeout ->
        logger:warning("vllm_handler: stream timeout after ~pms", [Timeout]),
        commit_stream_tokens(ProjectKey, Seen),
        safe_stream_body(<<>>, fin, Req),
        vllm_peer_conn:release(ConnPid, StreamRef)
    end.

%% input_tokens is stated once, in message_start, and never changes; keep the
%% first one seen. output_tokens grows; keep the newest.
merge_seen({In0, Out0}, {In1, Out1}) ->
    {case In0 of undefined -> In1; _ -> In0 end,
     case Out1 of undefined -> Out0; _ -> Out1 end}.

commit_stream_tokens(undefined, _) ->
    ok;
commit_stream_tokens(_ProjectKey, {undefined, undefined}) ->
    ok;
commit_stream_tokens(ProjectKey, {In, Out}) ->
    add_tokens(ProjectKey, In, Out).

add_tokens(ProjectKey, In, Out) ->
    vllm_federation_ledger:tagged_usage(In, Out),
    case In of
        N when is_integer(N), N > 0 -> vllm_stats:project_add(ProjectKey, tokens_in, N);
        _ -> ok
    end,
    case Out of
        M when is_integer(M), M > 0 -> vllm_stats:project_add(ProjectKey, tokens_out, M);
        _ -> ok
    end,
    ok.

%% Keep the trailing bytes of the combined buffer as overlap for the next
%% chunk, so a pattern split across a chunk boundary is still detected.
sse_overlap(Overlap, Data) ->
    Combined = <<Overlap/binary, Data/binary>>,
    Size = byte_size(Combined),
    case Size > ?SSE_OVERLAP_SIZE of
        true  -> binary:part(Combined, Size - ?SSE_OVERLAP_SIZE, ?SSE_OVERLAP_SIZE);
        false -> Combined
    end.

%% Returns {InputTokens | undefined, OutputTokens | undefined} as well as
%% keeping /stats current, so the caller can accumulate per project without
%% parsing the same bytes twice.
scan_sse_chunk(Overlap, Data) ->
    Combined = <<Overlap/binary, Data/binary>>,
    check_max_tokens_stop(Combined),
    record_usage_from_sse(Combined).

check_max_tokens_stop(Combined) ->
    case binary:match(Combined, ?STOP_REASON_MAX_TOKENS) of
        {_, _} ->
            vllm_stats:increment(max_tokens_stops),
            logger:notice("vllm_handler: response stopped with stop_reason=max_tokens "
                          "(see /stats max_tokens_stops — consider raising max_tokens_cap "
                          "or lowering thinking_budget)");
        nomatch ->
            ok
    end.

%% input_tokens is fixed once (in message_start) — take the first/only
%% match. output_tokens updates incrementally across message_delta events
%% as generation proceeds — take the LAST match seen in this chunk, which
%% combined with overwriting on each subsequent chunk converges to the
%% final value once the stream completes.
record_usage_from_sse(Combined) ->
    In = case re:run(Combined, ?INPUT_TOKENS_RE, [{capture, all_but_first, binary}]) of
        {match, [InBin]} ->
            N = binary_to_integer(InBin),
            vllm_stats:set(last_input_tokens, N),
            N;
        nomatch ->
            undefined
    end,
    Out = case re:run(Combined, ?OUTPUT_TOKENS_RE, [global, {capture, all_but_first, binary}]) of
        {match, Matches} when Matches =/= [] ->
            [LastBin] = lists:last(Matches),
            M = binary_to_integer(LastBin),
            vllm_stats:set(last_real_output_tokens, M),
            M;
        _ ->
            undefined
    end,
    {In, Out}.

%% cowboy_req:stream_body/3 can throw if the client has disconnected.
%% Treat that as "stop pumping, clean up upstream".
safe_stream_body(Data, IsFin, Req) ->
    try
        cowboy_req:stream_body(Data, IsFin, Req),
        ok
    catch
        Class:Reason ->
            logger:notice("vllm_handler: client disconnected mid-stream (~p:~p)",
                          [Class, Reason]),
            error
    end.

%% ── Helpers ───────────────────────────────────────────────────────────────────

read_full_body(Req) -> read_full_body(Req, <<>>).
read_full_body(Req0, Acc) ->
    case cowboy_req:read_body(Req0, #{length => 8000000}) of
        {ok, Data, Req1}   -> {ok, <<Acc/binary, Data/binary>>, Req1};
        {more, Data, Req1} -> read_full_body(Req1, <<Acc/binary, Data/binary>>)
    end.

path_with_qs(Req) ->
    Path = cowboy_req:path(Req),
    case cowboy_req:qs(Req) of
        <<>> -> Path;
        Qs   -> <<Path/binary, "?", Qs/binary>>
    end.

filter_headers(Headers) ->
    [{K, V} || {K, V} <- Headers, not is_hop_by_hop(K)].

is_hop_by_hop(K) ->
    Lower = list_to_binary(string:lowercase(to_list(K))),
    lists:member(Lower, ?HOP_BY_HOP).

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L)   -> L.

headers_to_map(Headers) ->
    maps:from_list(Headers).

set_content_length(Headers, Body) ->
    Filtered = [{K, V} || {K, V} <- Headers,
                          string:lowercase(to_list(K)) =/= "content-length"],
    %% iolist_size/1 accepts both flat binaries AND iolists (e.g. lists of
    %% binaries) — jiffy:encode/1 can return either depending on input
    %% shape, and byte_size/1 badargs on the latter. This was the cause of
    %% the "500 (no body)" / "proxy crash" errors.
    Filtered ++ [{<<"content-length">>, integer_to_binary(iolist_size(Body))}].

method_atom(<<"GET">>)     -> get;
method_atom(<<"POST">>)    -> post;
method_atom(<<"PUT">>)     -> put;
method_atom(<<"DELETE">>)  -> delete;
method_atom(<<"OPTIONS">>) -> options;
method_atom(_)             -> get.

term_to_json({error, Reason}) -> iolist_to_binary(io_lib:format("~p", [Reason]));
term_to_json(ok) -> <<"ok">>;
term_to_json(disabled) -> <<"disabled">>;
term_to_json(Atom) when is_atom(Atom) -> atom_to_binary(Atom, utf8);
term_to_json(N) when is_integer(N) -> N;
term_to_json(Other) -> iolist_to_binary(io_lib:format("~p", [Other])).
