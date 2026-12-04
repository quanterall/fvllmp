%%% pearl_config — application-env wrapper with hot-reload, mirroring
%%% vllm_proxy's vllm_config.erl for consistency across the two codebases.
-module(pearl_config).
-behaviour(gen_server).

-export([start_link/0, get/1, get/2, set/2, reload/0, all/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

get(Key) ->
    application:get_env(pearl_erl, Key).

%% semantic_routes: sys.config's, then the site's own (site_semantic_routes,
%% from the site.config sys.config includes; none on a lab node).
get(semantic_routes, Default) ->
    application:get_env(pearl_erl, semantic_routes, Default)
        ++ application:get_env(pearl_erl, site_semantic_routes, []);
get(Key, Default) ->
    application:get_env(pearl_erl, Key, Default).

set(Key, Value) ->
    gen_server:call(?MODULE, {set, Key, Value}).

reload() ->
    gen_server:call(?MODULE, reload).

all() ->
    application:get_all_env(pearl_erl).

init([]) ->
    {ok, #{}}.

handle_call({set, Key, Value}, _From, State) ->
    application:set_env(pearl_erl, Key, Value),
    {reply, ok, State};
handle_call(reload, _From, State) ->
    %% Placeholder for re-reading sys.config from disk if you adopt a
    %% config-file-watcher approach later; for now, config changes are
    %% expected to arrive via set/2 (e.g. from an admin endpoint) rather
    %% than editing sys.config live, since relx releases don't re-read
    %% sys.config on their own without a restart.
    {reply, ok, State};
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.
