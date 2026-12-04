%%% vllm_config — thin wrapper around application env.
%%% Reads from sys.config at startup; supports runtime update + hot-reload.
-module(vllm_config).
-behaviour(gen_server).

-export([start_link/0, get/1, get/2, set/2, reload/0, all/0]).
-export([merge_local/2, apply_local/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(APP, vllm_proxy).

%% ── Public API ────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Get a config value (crash if missing — use get/2 for optional keys).
get(Key) ->
    case application:get_env(?APP, Key) of
        {ok, Val} -> Val;
        undefined -> error({missing_config, Key})
    end.

%% Get a config value with a default.
get(Key, Default) ->
    application:get_env(?APP, Key, Default).

%% Update a config value at runtime (non-persistent across restarts).
set(Key, Value) ->
    gen_server:call(?MODULE, {set, Key, Value}).

%% Re-read all values from sys.config on disk and apply them live —
%% lets you tune thresholds/timeouts/etc without restarting the node
%% (and therefore without dropping live sessions/stats). Returns
%% {ok, #{reloaded => N, changed => [Key]}} | {error, Reason}.
%%
%% File location: VLLM_PROXY_CONFIG_FILE env var if set (start.sh exports
%% this as an absolute path so reload works regardless of CWD at
%% runtime), falling back to the relative default "config/sys.config".
reload() ->
    gen_server:call(?MODULE, reload, 10000).

%% Dump all config for debugging.
all() ->
    application:get_all_env(?APP).

config_file_path() ->
    case os:getenv("VLLM_PROXY_CONFIG_FILE") of
        false -> "config/sys.config";
        Path  -> Path
    end.

%% ── gen_server ────────────────────────────────────────────────────────────────

init([]) ->
    apply_local(),
    logger:notice("vllm_config started with: ~p", [application:get_all_env(?APP)]),
    {ok, #{}}.

handle_call({set, Key, Value}, _From, State) ->
    ok = application:set_env(?APP, Key, Value),
    {reply, ok, State};

handle_call(reload, _From, State) ->
    Path = config_file_path(),
    case file:consult(Path) of
        {ok, [ConfigList]} ->
            case lists:keyfind(?APP, 1, ConfigList) of
                {?APP, KVs} ->
                    OldEnv = application:get_all_env(?APP),
                    Changed = [K || {K, V} <- KVs,
                                    proplists:get_value(K, OldEnv, '$__missing__') =/= V],
                    [application:set_env(?APP, K, V) || {K, V} <- KVs],
                    apply_local(),
                    logger:notice("vllm_config: reloaded ~p keys from ~s (changed: ~p)",
                                  [length(KVs), Path, Changed]),
                    {reply, {ok, #{reloaded => length(KVs), changed => Changed}}, State};
                false ->
                    logger:warning("vllm_config: reload — ~p section not found in ~s",
                                   [?APP, Path]),
                    {reply, {error, app_section_not_found}, State}
            end;
        {error, Reason} ->
            logger:warning("vllm_config: reload failed to read ~s: ~p", [Path, Reason]),
            {reply, {error, Reason}, State}
    end;

handle_call(Msg, _From, State) ->
    logger:warning("vllm_config: unexpected call: ~p", [Msg]),
    {reply, {error, unknown}, State}.

handle_cast(Msg, State) ->
    logger:warning("vllm_config: unexpected cast: ~p", [Msg]),
    {noreply, State}.

handle_info(Msg, State) ->
    logger:warning("vllm_config: unexpected info: ~p", [Msg]),
    {noreply, State}.

%% ── This DGX's own settings ─────────────────────────────────────────────────

%% sys.config is the same on every node (it is committed). Two files are
%% applied over it, in this order, at start and on reload, one {Key, Value}.
%% per line:
%%   site_config_file   (default /app/site.config): a site's own settings,
%%                      versioned with the site (e.g. its projects' profiles);
%%                      vllm_proxy_otp/config/site.config, empty, unless the
%%                      site's compose override mounts its own;
%%   local_config_file  (default /app/federation/local.config:
%%                      vllm_proxy_otp/federation/, gitignored, mounted
%%                      read-only): this machine's own, e.g. on one node
%%   {model_registry, #{<<"Qwen2.5-VL-7B-Instruct">> => #{peer => <<"dgx-b">>}}}.
%% model_registry and federation_share are merged per model, so a file names
%% only the models that differ; any other key replaces the value before it
%% (docs/FEDERATION.md).
apply_local() ->
    apply_file(application:get_env(?APP, site_config_file, "/app/site.config")),
    apply_file(application:get_env(?APP, local_config_file, "/app/federation/local.config")).

apply_file(File) ->
    case file:consult(File) of
        {ok, []} ->
            ok;
        {ok, Terms} ->
            KVs = merge_local(Terms, application:get_all_env(?APP)),
            [application:set_env(?APP, K, V) || {K, V} <- KVs],
            logger:notice("vllm_config: ~s sets ~p", [File, [K || {K, _} <- KVs]]);
        {error, enoent} ->
            ok;
        {error, Reason} ->
            logger:error("vllm_config: cannot read ~s (~p); this node runs without it",
                         [File, Reason])
    end.

%% merge_local(Terms, Env) -> the {Key, Value} pairs to set: Terms over Env
%% in file order, the per-model maps merged (so one line per model works),
%% anything that is not {atom, Value} ignored.
merge_local(Terms, Env) ->
    lists:foldl(
        fun({K, V}, Acc) when is_atom(K) ->
                Old = case lists:keyfind(K, 1, Acc) of
                    {K, Cur} -> Cur;
                    false    -> proplists:get_value(K, Env)
                end,
                lists:keystore(K, 1, Acc, {K, merge_value(K, V, Old)});
           (_Junk, Acc) ->
                Acc
        end, [], Terms).

merge_value(K, V, Old) when (K =:= model_registry orelse K =:= federation_share),
                            is_map(V), is_map(Old) ->
    maps:merge(Old, V);
merge_value(_K, V, _Old) ->
    V.

terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.
