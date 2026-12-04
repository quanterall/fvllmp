%%% vllm_session_registry — maps ProjectKey (binary) -> session Pid.
%%% Reads are lock-free via ETS. Registration/cleanup is serialised through
%%% this gen_server so monitor bookkeeping stays consistent.
-module(vllm_session_registry).
-behaviour(gen_server).

-export([start_link/0, lookup/1, register/2, unregister/1, all/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(TAB, vllm_session_registry_ets).

%% ── Public API ────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Lock-free lookup. Returns {ok, Pid} | error.
lookup(ProjectKey) ->
    case ets:lookup(?TAB, ProjectKey) of
        [{ProjectKey, Pid}] -> {ok, Pid};
        []                  -> error
    end.

%% Register a (ProjectKey, Pid) pair. The registry monitors Pid and
%% removes the entry automatically on death.
register(ProjectKey, Pid) ->
    gen_server:call(?MODULE, {register, ProjectKey, Pid}).

unregister(ProjectKey) ->
    gen_server:call(?MODULE, {unregister, ProjectKey}).

all() ->
    ets:tab2list(?TAB).

%% ── gen_server ────────────────────────────────────────────────────────────────

init([]) ->
    ?TAB = ets:new(?TAB, [
        named_table, public,
        {read_concurrency, true}
    ]),
    {ok, #{monitors => #{}}}. %% MonitorRef -> ProjectKey

handle_call({register, ProjectKey, Pid}, _From, #{monitors := Mons} = State) ->
    %% If something is already registered (race), keep the existing one —
    %% caller should retry lookup and use that instead.
    case ets:lookup(?TAB, ProjectKey) of
        [{ProjectKey, Existing}] when Existing =/= Pid ->
            {reply, {exists, Existing}, State};
        _ ->
            ets:insert(?TAB, {ProjectKey, Pid}),
            Ref = erlang:monitor(process, Pid),
            {reply, ok, State#{monitors => Mons#{Ref => ProjectKey}}}
    end;

handle_call({unregister, ProjectKey}, _From, State) ->
    ets:delete(?TAB, ProjectKey),
    {reply, ok, State};

handle_call(Msg, _From, State) ->
    logger:warning("vllm_session_registry: unexpected call: ~p", [Msg]),
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) -> {noreply, State}.

handle_info({'DOWN', Ref, process, _Pid, _Reason}, #{monitors := Mons} = State) ->
    case maps:take(Ref, Mons) of
        {ProjectKey, Mons2} ->
            ets:delete(?TAB, ProjectKey),
            {noreply, State#{monitors => Mons2}};
        error ->
            {noreply, State}
    end;
handle_info(_Msg, State) -> {noreply, State}.

terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.
