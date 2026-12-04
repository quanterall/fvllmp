-module(pearl_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy  => one_for_one,
        intensity => 5,
        period    => 10
    },

    ConfigChild = #{
        id       => pearl_config,
        start    => {pearl_config, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [pearl_config]
    },

    StatsChild = #{
        id       => pearl_stats,
        start    => {pearl_stats, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [pearl_stats]
    },

    %% Polls vllm_proxy's GET /routing/targets on an interval and caches
    %% the result — see docs in pearl_targets.erl for why this is polled
    %% rather than queried per-request.
    TargetsChild = #{
        id       => pearl_targets,
        start    => {pearl_targets, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [pearl_targets]
    },

    %% Computes and caches per-route reference embeddings (centroids) for
    %% embedding-similarity routing — see pearl_semantic_router.erl for
    %% why the actual per-request embedding call happens in the CALLING
    %% process rather than here, unlike pearl_targets' pattern.
    SemanticRouterChild = #{
        id       => pearl_semantic_router,
        start    => {pearl_semantic_router, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [pearl_semantic_router]
    },

    ChildSpecs = [ConfigChild, StatsChild, TargetsChild, SemanticRouterChild],
    {ok, {SupFlags, ChildSpecs}}.
