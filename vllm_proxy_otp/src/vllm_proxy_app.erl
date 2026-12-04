-module(vllm_proxy_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    {ok, SupPid} = vllm_proxy_sup:start_link(),

    Port     = vllm_config:get(port, 8002),
    Dispatch = cowboy_router:compile([
        {'_', [
            {"/health",              vllm_handler, #{route => health}},
            {"/stats",               vllm_handler, #{route => stats}},
            {"/sessions",            vllm_handler, #{route => sessions}},
            {"/dashboard",           vllm_handler, #{route => dashboard}},
            {"/metrics",             vllm_handler, #{route => metrics}},
            {"/metrics/prometheus",  vllm_handler, #{route => metrics_prometheus}},
            {"/api/resource-stats",         vllm_handler, #{route => api_resource_stats}},
            {"/federation",                 vllm_handler, #{route => federation}},
            {"/federation/ledger",          vllm_handler, #{route => federation_ledger}},
            {"/federation/ledger/task",     vllm_handler, #{route => ledger_task}},
            %% Alerts: POST from a member (encrypted, signed); GET the inbox.
            {"/federation/alerts",          vllm_handler, #{route => federation_alerts}},
            {"/federation/messages",        vllm_handler, #{route => federation_messages}},
            {"/federation/route-search",    vllm_handler, #{route => route_search}},
            {"/federation/route-found",     vllm_handler, #{route => route_found}},
            {"/messages/[...]",             vllm_handler, #{route => messages}},
            %% This DGX's own events (fedwatch, netwatch), and acknowledging.
            {"/alerts/local",               vllm_handler, #{route => alerts_local}},
            %% The charter's shadow-mode findings, for the operator.
            {"/charter/review",             vllm_handler, #{route => charter_review}},
            {"/charter/override",           vllm_handler, #{route => charter_override}},
            %% Federation tasks' stated purposes, from this node's task runner.
            {"/charter/observe",            vllm_handler, #{route => charter_observe}},
            {"/charter/task",               vllm_handler, #{route => charter_task}},
            %% Federation tasks from this node's task runner to a peer,
            %% with this DGX's identity, streamed (vllm_fed_forward).
            {"/fed-forward/[...]",          vllm_fed_forward, #{}},
            %% A member's urgent signal for emergency reserve slots.
            {"/federation/burst",           vllm_handler, #{route => federation_burst}},
            %% Relay (vllm_relay_forward): from partners through the gate;
            %% /relay/send from this DGX only (the gate's :8402 never passes it).
            {"/federation/relay",           vllm_relay_forward, #{}},
            %% A DGX behind NAT's channel (vllm_callback).
            {"/federation/callback/[:id]",  vllm_callback, #{}},
            {"/relay/send",                 vllm_relay_forward, #{route => send}},
            {"/alerts/ack",                 vllm_handler, #{route => alerts_ack}},
            {"/routing/targets",            vllm_handler, #{route => routing_targets}},
            {"/admin/project-quota",        vllm_handler, #{route => admin_project_quota}},
            {"/admin/federation-reserve",   vllm_handler, #{route => admin_federation_reserve}},
            {"/admin/federation-peer",      vllm_handler, #{route => admin_federation_peer}},
            {"/vllm/status",         vllm_handler, #{route => vllm_status}},
            {"/vllm/start",          vllm_handler, #{route => vllm_start}},
            {"/vllm/stop",           vllm_handler, #{route => vllm_stop}},
            {"/vllm/restart",        vllm_handler, #{route => vllm_restart}},
            {"/vllm/log",            vllm_handler, #{route => vllm_log}},
            {"/admin/reload",         vllm_handler, #{route => admin_reload}},
            {"/scheduler",            vllm_handler, #{route => scheduler}},
            {"/projects",             vllm_handler, #{route => projects}},
            {"/admin/profiles",       vllm_handler, #{route => admin_profiles}},
            {"/admin/max-concurrent", vllm_handler, #{route => admin_max_concurrent}},
            {'_',                    vllm_handler, #{route => proxy}}
        ]}
    ]),

    %% A single client-facing request can internally involve MULTIPLE gun
    %% round-trips: up to max_attempts forwarding attempts (each capped at
    %% gun_request_timeout), one reactive-compaction summary call (capped
    %% at gun_summary_timeout), and the final successful SSE stream (capped
    %% at gun_stream_timeout). Cowboy's idle_timeout/request_timeout must
    %% exceed the worst-case TOTAL of all of that, or cowboy will kill the
    %% client connection mid-process — worse than a clean error response,
    %% since the client gets a broken/incomplete connection instead.
    %% Previously this was set equal to gun_stream_timeout alone (300s),
    %% which doesn't leave room for slow attempts + compaction on top of
    %% the final stream. Use a dedicated, independently-tunable value.
    ClientTimeout = vllm_config:get(client_timeout, 900000),
    ProtoOpts = #{
        env             => #{dispatch => Dispatch},
        stream_handlers => [cowboy_stream_h],
        idle_timeout    => ClientTimeout,
        request_timeout => ClientTimeout
    },

    {ok, _} = cowboy:start_clear(
        vllm_http_listener,
        %% Ranch 2.x new map syntax: socket options (port) separated from
        %% transport options (num_acceptors) to avoid the deprecation
        %% warning "Setting Ranch options together with socket options is
        %% deprecated. Please use the new map syntax..."
        #{socket_opts   => [{port, Port}],
          num_acceptors => 100},
        ProtoOpts
    ),
    logger:notice("vllm_proxy listening on port ~p (client idle/request timeout ~pms)",
                  [Port, ClientTimeout]),
    {ok, SupPid}.

stop(_State) ->
    cowboy:stop_listener(vllm_http_listener),
    ok.
