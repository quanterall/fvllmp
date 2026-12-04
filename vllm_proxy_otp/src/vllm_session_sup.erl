%%% vllm_session_sup — simple_one_for_one supervisor for vllm_session
%%% processes, one per project_key. Sessions are started on-demand and
%%% terminate themselves after an idle timeout.
-module(vllm_session_sup).
-behaviour(supervisor).

-export([start_link/0, init/1, get_or_start/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy  => simple_one_for_one,
        intensity => 20,
        period    => 60
    },
    ChildSpec = #{
        id       => vllm_session,
        start    => {vllm_session, start_link, []},
        restart  => transient,   %% normal idle-timeout stop should not restart
        shutdown => 5000,
        type     => worker,
        modules  => [vllm_session]
    },
    {ok, {SupFlags, [ChildSpec]}}.

%% Look up an existing session for ProjectKey, or start + register a new one.
%% Handles the race where two requests for a brand-new project arrive
%% concurrently: only one wins registration, the loser uses the winner's pid.
-spec get_or_start(binary()) -> {ok, pid()}.
get_or_start(ProjectKey) ->
    case vllm_session_registry:lookup(ProjectKey) of
        {ok, Pid} ->
            {ok, Pid};
        error ->
            case supervisor:start_child(?MODULE, [ProjectKey]) of
                {ok, Pid} ->
                    case vllm_session_registry:register(ProjectKey, Pid) of
                        ok ->
                            {ok, Pid};
                        {exists, ExistingPid} ->
                            %% Lost the race — stop the redundant child, use the winner.
                            vllm_session:stop(Pid),
                            {ok, ExistingPid}
                    end;
                {error, Reason} ->
                    error({session_start_failed, Reason})
            end
    end.
