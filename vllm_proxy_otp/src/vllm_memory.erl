%%% vllm_memory — unified memory backend abstraction.
%%%
%%% TrajRAG is the default (and currently only) memory backend: it tracks
%%% agent trajectories (steps, tool calls, results) rather than generic
%%% text chunks, which fits multi-turn coding agents far better than a
%%% generic-RAG store.
%%%
%%% Set {memory_backend, disabled} in sys.config to turn memory off
%%% entirely (e.g. for a stateless/ephemeral deployment) without touching
%%% session or compactor code.
%%%
-module(vllm_memory).

-export([
    query/1,
    insert_async/3,
    insert_trajectory/4,
    status/0,
    backend/0
]).

%% ── Public API ─────────────────────────────────────────────────────────────

%% query(ProjectKey) -> {ok, Context} | {error, Reason} | disabled | circuit_open
query(ProjectKey) ->
    case backend() of
        disabled -> disabled;
        trajrag  -> vllm_trajrag:query(ProjectKey)
    end.

%% insert_async(ProjectKey, Content, Description)
%%   Generic insert for compactor summaries.
insert_async(ProjectKey, Content, Description) ->
    case backend() of
        disabled -> ok;
        trajrag  ->
            %% Wrap the summary text in a single-step trajectory entry.
            Steps = [#{
                step => 1,
                action => <<"summary">>,
                output => Content,
                success => true
            }],
            vllm_trajrag:insert_async(ProjectKey, Steps, Description)
    end.

%% insert_trajectory(ProjectKey, TrajectorySteps, TaskDescription, IsSync)
%%   Store a full trajectory (agent actions + tool results).
%%   Set IsSync=true to block until complete, false for fire-and-forget.
insert_trajectory(ProjectKey, Steps, TaskDesc, IsSync) ->
    case backend() of
        disabled -> ok;
        trajrag ->
            case IsSync of
                true  -> vllm_trajrag:insert_sync(ProjectKey, Steps, TaskDesc);
                false -> vllm_trajrag:insert_async(ProjectKey, Steps, TaskDesc)
            end
    end.

%% status() -> #{backend => atom(), ...backend-specific info...}
status() ->
    case backend() of
        disabled -> #{backend => disabled};
        trajrag  -> #{backend => trajrag, status => vllm_trajrag:status()}
    end.

%% backend() -> trajrag | disabled
backend() ->
    vllm_config:get(memory_backend, trajrag).
