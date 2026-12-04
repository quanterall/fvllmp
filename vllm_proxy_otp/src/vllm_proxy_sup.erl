-module(vllm_proxy_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy  => one_for_one,
        intensity => 10,   %% max 10 restarts…
        period    => 60    %% …per 60 seconds
    },
    Children = [
        #{id       => vllm_config,
          start    => {vllm_config, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_config]},

        %% Must start AFTER vllm_config (it reads vllm_managed/vllm_bin/etc
        %% in its own init/1, which runs during this start_link call —
        %% vllm_config is already running by then since supervisor starts
        %% children in list order, each start_link returning before the
        %% next begins).
        #{id       => vllm_proc,
          start    => {vllm_proc, start_link, []},
          restart  => permanent,
          shutdown => 20000,  %% must exceed vllm_stop_grace_ms (default
                               %% 15000) — terminate/2 blocks briefly to
                               %% give vLLM a clean shutdown before the
                               %% supervisor would otherwise force-kill
                               %% this process
          type     => worker,
          modules  => [vllm_proc]},

        #{id       => vllm_stats,
          start    => {vllm_stats, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_stats]},

        #{id       => vllm_session_registry,
          start    => {vllm_session_registry, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_session_registry]},

        #{id       => vllm_compaction_limiter,
          start    => {vllm_compaction_limiter, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_compaction_limiter]},

        #{id       => vllm_scheduler,
          start    => {vllm_scheduler, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_scheduler]},

        #{id       => vllm_stateless_scheduler,
          start    => {vllm_stateless_scheduler, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_stateless_scheduler]},

        %% Credits given to and received from each peer (counting only).
        #{id       => vllm_federation_ledger,
          start    => {vllm_federation_ledger, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_federation_ledger]},

        %% Before federation: its offers read each local model's health.
        #{id       => vllm_model_health,
          start    => {vllm_model_health, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_model_health]},

        %% Kept-open HTTP/2 connections to the peers (before federation:
        %% its polls use them).
        #{id       => vllm_peer_conn,
          start    => {vllm_peer_conn, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_peer_conn]},

        %% Urgent signals and the emergency reserve (before federation:
        %% the scheduler's lending reads its grants).
        %% The charter's checks (shadow mode; off by default).
        #{id       => vllm_charter,
          start    => {vllm_charter, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_charter]},

        %% Relay cards: its table must exist before the first poll.
        #{id       => vllm_relay,
          start    => {vllm_relay, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_relay]},

        #{id       => vllm_federation_burst,
          start    => {vllm_federation_burst, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_federation_burst]},

        #{id       => vllm_federation,
          start    => {vllm_federation, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_federation]},

        %% Messages between nodes (after vllm_federation: they go to its peers).
        #{id       => vllm_messages,
          start    => {vllm_messages, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_messages]},

        %% Route searches for messages (after vllm_relay and vllm_messages).
        #{id       => vllm_route_search,
          start    => {vllm_route_search, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_route_search]},

        %% A DGX behind NAT's channel (after vllm_federation: its client
        %% loops use the partners' links).
        #{id       => vllm_callback,
          start    => {vllm_callback, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_callback]},

        %% Alerts DGXs pass to each other (after federation: it watches its peers).
        #{id       => vllm_federation_alerts,
          start    => {vllm_federation_alerts, start_link, []},
          restart  => permanent,
          shutdown => 5000,
          type     => worker,
          modules  => [vllm_federation_alerts]},

        #{id       => vllm_session_sup,
          start    => {vllm_session_sup, start_link, []},
          restart  => permanent,
          shutdown => 10000,
          type     => supervisor,
          modules  => [vllm_session_sup]}
    ],
    {ok, {SupFlags, Children}}.
