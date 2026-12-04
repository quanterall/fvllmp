%%% vllm_resource_manager — enforces per-project resource quotas.
%%%
%%% Tracks and enforces per-project token budgets and federation reserves.
%%%

-module(vllm_resource_manager).

-export([
    init/0,
    check_quota/2,
    set_quota/2,
    get_all_quotas/0,
    federation_reserve_capacity/0,
    set_federation_reserve/1,
    share_slots/0,
    share_slots/1,
    share_slots/2
]).

%% Initialize ETS tables
init() ->
    ok.

%% check_quota(ProjectKey, TokenCount) -> {ok, quota_ok} | {error, Reason}
check_quota(ProjectKey, TokenCount) when is_binary(ProjectKey), is_integer(TokenCount) ->
    %% Get quota from config
    Config = vllm_config:get(resource_limits, #{}),
    Default = maps:get(default, Config, #{max_tokens_per_request => 4096}),
    Quota = maps:get(ProjectKey, Config, Default),
    MaxTokens = maps:get(max_tokens_per_request, Quota, 4096),
    
    if TokenCount > MaxTokens ->
        {error, {exceeds_max_tokens_per_request, MaxTokens, TokenCount}};
    true ->
        {ok, quota_ok}
    end.

%% set_quota(ProjectKey, Limits) — dynamically update a project's quota.
%% Merges Limits into the project's existing entry (so a partial update
%% like #{max_tokens_per_request => 2048} doesn't wipe out the project's
%% other limits) and persists via vllm_config:set/2, so check_quota/2 and
%% get_all_quotas/0 immediately see the change — same mechanism
%% set_federation_reserve/1 already uses. Non-persistent across restarts,
%% same as any other vllm_config:set/2 call; add it to sys.config too if
%% you want it to survive a restart.
set_quota(ProjectKey, Limits) when is_map(Limits) ->
    Config = vllm_config:get(resource_limits, #{}),
    Existing = maps:get(ProjectKey, Config, maps:get(default, Config, #{})),
    Merged = maps:merge(Existing, Limits),
    NewConfig = maps:put(ProjectKey, Merged, Config),
    vllm_config:set(resource_limits, NewConfig),
    logger:info("vllm_resource_manager: quota updated for ~s -> ~p", [ProjectKey, Merged]),
    ok.

%% get_all_quotas() -> list of quota entries
get_all_quotas() ->
    Config = vllm_config:get(resource_limits, #{}),
    maps:to_list(Config).

%% federation_reserve_capacity() -> {reserved_slots, Shared, LocalOnly}
%% Reported by /federation, /scheduler and /api/resource-stats: the slots
%% lent to the other DGX (share_slots/0) and those only local agents use.
federation_reserve_capacity() ->
    GlobalMax = vllm_config:get(max_vllm_concurrent, 2),
    Shared = share_slots(),
    {reserved_slots, Shared, max(0, GlobalMax - Shared)}.

%% share_slots() -> the served model's slots (vllm_served_model_name) lent
%% to the other DGX; share_slots(Model) for any model. Configured per model,
%% in slots (federation_share); a model not listed is never lent
%% (docs/FEDERATION.md). Enforced as the "federation:<model>" project's
%% max_concurrent (vllm_scheduler:profile/1).
share_slots() ->
    share_slots(served_model()).

share_slots(Model) when is_binary(Model) ->
    share_slots(maps:get(Model, vllm_config:get(federation_share, #{}), 0),
                vllm_config:get(max_vllm_concurrent, 2)).

%% The slots asked for, but never every slot: one always stays local.
share_slots(Wanted, GlobalMax) when not is_integer(Wanted); Wanted =< 0; GlobalMax =< 1 ->
    0;
share_slots(Wanted, GlobalMax) ->
    min(Wanted, GlobalMax - 1).

served_model() ->
    iolist_to_binary(vllm_config:get(vllm_served_model_name, "Qwen3-Coder-Next")).

%% set_federation_reserve(Percent): the served model's share in percent of
%% the slots (the vllm-proxy dashboard's slider), stored as slots in
%% federation_share. Not persistent across restarts.
set_federation_reserve(Percent) when is_integer(Percent), Percent >= 0, Percent =< 100 ->
    GlobalMax = vllm_config:get(max_vllm_concurrent, 2),
    Slots = case Percent of
        0 -> 0;
        _ -> max(1, (GlobalMax * Percent) div 100)
    end,
    Share = vllm_config:get(federation_share, #{}),
    vllm_config:set(federation_share, Share#{served_model() => Slots}),
    logger:info("vllm_resource_manager: federation share of ~s set to ~p slot(s)",
                [served_model(), Slots]),
    ok;
set_federation_reserve(_Invalid) ->
    {error, invalid_reserve}.
