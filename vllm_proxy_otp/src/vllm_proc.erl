%%% vllm_proc — manages vLLM itself as a child OS process.
%%%
%%% When vllm_managed=true (sys.config), this gen_server spawns `vllm
%%% serve` directly with every parameter the proxy already knows about
%%% (model path, dtype, quantization, max-model-len, port, tool-call
%%% parser, thinking budget, etc) — so there's exactly ONE place
%%% (sys.config) that defines vLLM's configuration, and it can never
%%% drift out of sync with what the proxy itself expects to talk to
%%% (the spawned process's --port always matches vllm_port).
%%%
%%% Responsibilities:
%%%   - Build vLLM's full argv from config and spawn it directly via
%%%     erlang:open_port/2 (spawn_executable). Erlang's own port-spawning
%%%     machinery already starts the child in a fresh session/process
%%%     group (confirmed empirically — the reported os_pid is its own
%%%     pgid and sid), so a single signal to -OsPid reaches the whole
%%%     subtree cleanly, including any worker processes vLLM itself
%%%     spawns, with no extra wrapper binary needed.
%%%   - Capture combined stdout+stderr, write to a rotating log file,
%%%     and keep a small in-memory ring buffer for quick inspection via
%%%     GET /vllm/status without needing to tail a file.
%%%   - Poll vLLM's own /health endpoint after spawn (model loading can
%%%     legitimately take minutes) and transition status starting ->
%%%     running once it responds.
%%%   - Auto-restart on unexpected exit, with exponential backoff and a
%%%     circuit breaker (gives up auto-restarting after too many crashes
%%%     in too short a window — repeatedly relaunching a model load that
%%%     keeps OOM-crashing would just waste GPU time/wear).
%%%   - Graceful stop: SIGTERM to the whole process group, wait, SIGKILL
%%%     if it doesn't exit in time. Used both for the public stop_vllm/0
%%%     API and automatically in terminate/2 when the proxy itself shuts
%%%     down, so `systemctl stop vllm-proxy-otp` cleanly takes vLLM down
%%%     too instead of leaving an orphaned GPU process behind.
%%%
%%% When vllm_managed=false, this process still starts (so the /vllm/*
%%% HTTP API always exists) but does nothing — vLLM is assumed to be
%%% managed externally (your own systemd unit, manual launch, etc) and
%%% the proxy only ever connects to vllm_host:vllm_port as a client.
-module(vllm_proc).
-behaviour(gen_server).

-include_lib("kernel/include/file.hrl").

-export([start_link/0, start_vllm/0, stop_vllm/0, restart_vllm/0,
         status/0, recent_log/1]).
%% Exported for testing/diagnostics.
-export([build_args/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(LOG_RING_MAX, 300).       %% lines kept in memory for /vllm/status
-define(HEALTH_POLL_INTERVAL, 5000).

-record(state, {
    managed             = false        :: boolean(),
    status              = disabled     :: disabled | stopped | starting | running | stopping | crashed,
    port                = undefined    :: undefined | port(),
    os_pid              = undefined    :: undefined | non_neg_integer(),
    intentional_stop    = false        :: boolean(),
    log_fd              = undefined,
    log_path            = undefined    :: undefined | string(),
    log_bytes_written   = 0            :: non_neg_integer(),
    log_ring            = queue:new()  :: queue:queue(binary()),
    log_ring_size       = 0            :: non_neg_integer(),
    partial_line        = <<>>         :: binary(),
    restart_count       = 0            :: non_neg_integer(),
    restart_window_start = 0           :: integer(),
    last_exit_status    = undefined    :: undefined | integer(),
    last_exit_at        = undefined    :: undefined | integer(),
    started_at          = undefined    :: undefined | integer(),
    health_timer        = undefined
}).

%% ── Public API ────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Starts vLLM if not already running. Idempotent. Returns immediately
%% (status transitions asynchronously — poll status/0 or watch the log).
-spec start_vllm() -> ok | {error, term()}.
start_vllm() ->
    gen_server:call(?MODULE, start_vllm, 15000).

%% Sends SIGTERM to the whole process group and waits (briefly,
%% synchronously, from the CALLER's side — not blocking the gen_server
%% itself) for the exit to be observed, escalating to SIGKILL if it
%% doesn't exit in time. Safe to call when already stopped (no-op).
-spec stop_vllm() -> {ok, stopped} | {error, term()}.
stop_vllm() ->
    case gen_server:call(?MODULE, initiate_stop, 15000) of
        not_running ->
            {ok, stopped};
        ok ->
            wait_for_status(stopped, vllm_config:get(vllm_stop_grace_ms, 15000))
    end.

-spec restart_vllm() -> {ok, restarting} | {error, term()}.
restart_vllm() ->
    case stop_vllm() of
        {ok, stopped} -> start_vllm(), {ok, restarting};
        {error, Reason} -> {error, Reason}
    end.

-spec status() -> map().
status() ->
    gen_server:call(?MODULE, status, 5000).

-spec recent_log(pos_integer()) -> [binary()].
recent_log(N) ->
    gen_server:call(?MODULE, {recent_log, N}, 5000).

%% ── gen_server ────────────────────────────────────────────────────────────────

init([]) ->
    process_flag(trap_exit, true),
    Managed = vllm_config:get(vllm_managed, false),
    case Managed of
        true ->
            logger:notice("vllm_proc: vllm_managed=true — will spawn vLLM "
                          "as a supervised child process"),
            self() ! auto_start,
            {ok, #state{managed = true, status = stopped}};
        false ->
            logger:notice("vllm_proc: vllm_managed=false — vLLM assumed to be "
                          "managed externally; /vllm/* endpoints will report "
                          "'disabled'"),
            {ok, #state{managed = false, status = disabled}}
    end.

%% ── start ────────────────────────────────────────────────────────────────────

handle_call(start_vllm, _From, #state{managed = false} = State) ->
    {reply, {error, not_managed}, State};

handle_call(start_vllm, _From, #state{status = running} = State) ->
    {reply, ok, State};
handle_call(start_vllm, _From, #state{status = starting} = State) ->
    {reply, ok, State};

handle_call(start_vllm, _From, State) ->
    case do_start(State) of
        {ok, NewState} -> {reply, ok, NewState};
        {error, Reason} -> {reply, {error, Reason}, State}
    end;

%% ── stop ─────────────────────────────────────────────────────────────────────

handle_call(initiate_stop, _From, #state{managed = false} = State) ->
    {reply, not_running, State};

handle_call(initiate_stop, _From, #state{port = undefined} = State) ->
    {reply, not_running, State};

handle_call(initiate_stop, _From, #state{os_pid = OsPid} = State) ->
    logger:notice("vllm_proc: sending SIGTERM to process group -~p", [OsPid]),
    kill_group(OsPid, "TERM"),
    schedule_sigkill_check(OsPid),
    {reply, ok, State#state{status = stopping, intentional_stop = true}};

%% ── status / log ─────────────────────────────────────────────────────────────

handle_call(status, _From, State) ->
    {reply, status_map(State), State};

handle_call({recent_log, N}, _From, #state{log_ring = Ring} = State) ->
    AllLines = queue:to_list(Ring),
    Last = case length(AllLines) > N of
        true  -> lists:nthtail(length(AllLines) - N, AllLines);
        false -> AllLines
    end,
    {reply, Last, State};

handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

%% ── async start kickoff ──────────────────────────────────────────────────────

handle_info(auto_start, State) ->
    case do_start(State) of
        {ok, NewState}  -> {noreply, NewState};
        {error, Reason} ->
            logger:error("vllm_proc: auto-start failed: ~p", [Reason]),
            {noreply, State#state{status = crashed}}
    end;

%% ── port data (vLLM's stdout+stderr) ────────────────────────────────────────

handle_info({Port, {data, Data}}, #state{port = Port} = State) ->
    {noreply, append_log(State, Data)};

%% ── port exit ────────────────────────────────────────────────────────────────

handle_info({Port, {exit_status, ExitStatus}}, #state{port = Port} = State) ->
    Now = erlang:system_time(second),
    logger:notice("vllm_proc: vLLM process exited with status ~p (intentional=~p)",
                  [ExitStatus, State#state.intentional_stop]),
    close_log(State),
    State1 = State#state{
        port = undefined, os_pid = undefined, log_fd = undefined,
        last_exit_status = ExitStatus, last_exit_at = Now
    },
    cancel_health_timer(State1),
    case State1#state.intentional_stop of
        true ->
            {noreply, State1#state{status = stopped, intentional_stop = false}};
        false ->
            handle_unexpected_exit(State1)
    end;

%% ── health polling ───────────────────────────────────────────────────────────

handle_info(poll_health, #state{status = starting} = State) ->
    case check_health() of
        true ->
            logger:notice("vllm_proc: vLLM is now healthy (status=running)"),
            {noreply, State#state{status = running, health_timer = undefined}};
        false ->
            Ref = erlang:send_after(?HEALTH_POLL_INTERVAL, self(), poll_health),
            {noreply, State#state{health_timer = Ref}}
    end;
handle_info(poll_health, State) ->
    %% Status moved on (e.g. crashed/stopping) while a poll was already
    %% scheduled — drop it.
    {noreply, State};

%% ── delayed restart ──────────────────────────────────────────────────────────

handle_info(do_restart, State) ->
    case do_start(State) of
        {ok, NewState}  -> {noreply, NewState};
        {error, Reason} ->
            logger:error("vllm_proc: scheduled restart failed: ~p", [Reason]),
            {noreply, State#state{status = crashed}}
    end;

%% ── sigkill escalation check ─────────────────────────────────────────────────

handle_info({sigkill_check, OsPid}, #state{os_pid = OsPid} = State) ->
    %% Still tracking this same OS pid after the grace period — SIGTERM
    %% didn't finish the job in time, escalate.
    case proc_alive(OsPid) of
        true ->
            logger:warning("vllm_proc: ~p still alive after SIGTERM grace period, "
                           "sending SIGKILL", [OsPid]),
            kill_group(OsPid, "KILL");
        false ->
            ok
    end,
    {noreply, State};
handle_info({sigkill_check, _StaleOsPid}, State) ->
    %% Already exited and pid was reassigned to nothing we still track.
    {noreply, State};

handle_info({'EXIT', _Pid, _Reason}, State) ->
    {noreply, State};

handle_info(Msg, State) ->
    logger:warning("vllm_proc: unexpected info: ~p", [Msg]),
    {noreply, State}.

%% On the WHOLE PROXY shutting down (systemctl stop, node stop, etc),
%% take vLLM down with it instead of leaving an orphaned GPU process.
terminate(_Reason, #state{managed = true, os_pid = OsPid} = State) when OsPid =/= undefined ->
    logger:notice("vllm_proc: proxy shutting down — stopping vLLM (pid ~p) first", [OsPid]),
    kill_group(OsPid, "TERM"),
    GraceMs = vllm_config:get(vllm_stop_grace_ms, 15000),
    wait_for_exit_blocking(OsPid, GraceMs),
    case proc_alive(OsPid) of
        true  -> kill_group(OsPid, "KILL"), timer:sleep(500);
        false -> ok
    end,
    close_log(State),
    ok;
terminate(_Reason, State) ->
    close_log(State),
    ok.

code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% ── Internal: start ──────────────────────────────────────────────────────────

do_start(#state{managed = false}) ->
    {error, not_managed};
do_start(State) ->
    try
        VllmBin = resolve_executable(vllm_config:get(vllm_bin, "vllm")),
        Args = build_args(),
        LogPath = log_path(),
        ok = filelib:ensure_dir(LogPath),
        {ok, Fd} = open_log_for_append(LogPath),
        LogBytes = current_log_size(LogPath),

        logger:notice("vllm_proc: starting: ~s serve ~s", [VllmBin, string:join(Args, " ")]),

        %% NOTE: no external `setsid` wrapper. Erlang's own port-spawning
        %% machinery already starts spawn_executable children in a fresh
        %% session/process group (confirmed empirically: the reported
        %% os_pid IS its own pgid AND sid). Wrapping in `setsid` on top of
        %% that is not just redundant — `setsid` calling setsid() on a
        %% process that's already a session/group leader fails (EPERM),
        %% and util-linux's setsid(1) falls back to forking and exiting
        %% the original process in that case. That meant port_info's
        %% reported os_pid was the WRONG, already-exited process, while
        %% the real worker ended up one pid later with its own separate
        %% pgid — kill_group/2 was silently targeting a dead process,
        %% leaving the real vLLM process running forever (a stop_vllm/0
        %% call would time out waiting for an exit that could never
        %% happen). Spawning directly avoids this entirely.
        Port = erlang:open_port(
            {spawn_executable, VllmBin},
            [{args, ["serve" | Args]},
             binary, stream, exit_status, stderr_to_stdout, use_stdio]
        ),
        OsPid = case erlang:port_info(Port, os_pid) of
            {os_pid, P} -> P;
            undefined -> undefined
        end,
        logger:notice("vllm_proc: spawned (pid/pgid=~p)", [OsPid]),

        Ref = erlang:send_after(?HEALTH_POLL_INTERVAL, self(), poll_health),
        {ok, State#state{
            status = starting, port = Port, os_pid = OsPid,
            intentional_stop = false,
            log_fd = Fd, log_path = LogPath, log_bytes_written = LogBytes,
            started_at = erlang:system_time(second),
            health_timer = Ref
        }}
    catch
        Class:Reason ->
            logger:error("vllm_proc: failed to start vLLM (~p:~p)", [Class, Reason]),
            {error, {Class, Reason}}
    end.

resolve_executable(Path) ->
    case filename:pathtype(Path) of
        absolute ->
            case filelib:is_regular(Path) of
                true  -> Path;
                false -> error({executable_not_found, Path})
            end;
        _ ->
            case os:find_executable(Path) of
                false -> error({executable_not_found_on_path, Path});
                Found -> Found
            end
    end.

build_args() ->
    ModelPath       = vllm_config:get(vllm_model_path, "/home/fvllmp/models/qwen3-coder-next"),
    Dtype           = vllm_config:get(vllm_dtype, "bfloat16"),
    Quantization    = vllm_config:get(vllm_quantization, "fp8"),
    MaxModelLen     = vllm_config:get(vllm_max_model_len, 140000),
    GpuMemUtil      = vllm_config:get(vllm_gpu_mem_util, 0.75),
    ServedName      = vllm_config:get(vllm_served_model_name, "Qwen3-Coder-Next"),
    ToolParser      = vllm_config:get(vllm_tool_call_parser, "qwen3_coder"),
    AutoToolChoice  = vllm_config:get(vllm_enable_auto_tool_choice, true),
    PrefixCaching   = vllm_config:get(vllm_enable_prefix_caching, true),
    ChunkedPrefill  = vllm_config:get(vllm_enable_chunked_prefill, true),
    MaxBatchedTok   = vllm_config:get(vllm_max_num_batched_tokens, 4096),
    ThinkingBudget  = vllm_config:get(vllm_thinking_budget, 2048),
    Port            = vllm_config:get(vllm_port, 8001),
    TrustRemoteCode = vllm_config:get(vllm_trust_remote_code, true),
    ExtraArgs       = vllm_config:get(vllm_extra_args, []),

    GenConfigJson = binary_to_list(iolist_to_binary(
        jiffy:encode(#{<<"thinking_budget">> => ThinkingBudget}))),

    Base = [ModelPath,
            "--dtype", Dtype,
            "--quantization", Quantization,
            "--max-model-len", integer_to_list(MaxModelLen),
            "--gpu-memory-utilization", float_to_list(float(GpuMemUtil), [{decimals, 4}, compact]),
            "--served-model-name", ServedName,
            "--tool-call-parser", ToolParser,
            "--override-generation-config", GenConfigJson,
            "--port", integer_to_list(Port)],

    WithTrust  = flag_if(TrustRemoteCode, "--trust-remote-code", Base),
    WithTool   = flag_if(AutoToolChoice, "--enable-auto-tool-choice", WithTrust),
    WithPrefix = flag_if(PrefixCaching, "--enable-prefix-caching", WithTool),
    WithChunk  = case ChunkedPrefill of
        true  -> WithPrefix ++ ["--enable-chunked-prefill",
                                 "--max-num-batched-tokens", integer_to_list(MaxBatchedTok)];
        false -> WithPrefix
    end,
    WithChunk ++ [to_str(A) || A <- ExtraArgs].

flag_if(true, Flag, Args)  -> Args ++ [Flag];
flag_if(false, _Flag, Args) -> Args.

to_str(B) when is_binary(B) -> binary_to_list(B);
to_str(S) when is_list(S)   -> S;
to_str(I) when is_integer(I) -> integer_to_list(I).

%% ── Internal: stop / kill ────────────────────────────────────────────────────

%% Negative pid signals the whole process group. vLLM was launched via
%% `setsid`, which makes its pid the new session/process-group leader, so
%% this reaches the main process and every worker it has spawned.
kill_group(OsPid, Signal) ->
    Cmd = io_lib:format("kill -~s -~p 2>/dev/null", [Signal, OsPid]),
    os:cmd(Cmd),
    ok.

proc_alive(OsPid) ->
    filelib:is_dir("/proc/" ++ integer_to_list(OsPid)).

schedule_sigkill_check(OsPid) ->
    GraceMs = vllm_config:get(vllm_stop_grace_ms, 15000),
    erlang:send_after(GraceMs, self(), {sigkill_check, OsPid}).

%% Used only from terminate/2, where blocking briefly is fine and
%% expected (the supervisor's shutdown timeout for this child should be
%% set comfortably above vllm_stop_grace_ms — see vllm_proxy_sup).
wait_for_exit_blocking(OsPid, GraceMs) ->
    Deadline = erlang:monotonic_time(millisecond) + GraceMs,
    wait_for_exit_loop(OsPid, Deadline).

wait_for_exit_loop(OsPid, Deadline) ->
    case proc_alive(OsPid) of
        false -> ok;
        true ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true  -> ok;
                false -> timer:sleep(200), wait_for_exit_loop(OsPid, Deadline)
            end
    end.

%% Used by the public stop_vllm/0 — polls THIS gen_server's status (not
%% the OS process directly) from the calling process, so it doesn't tie
%% up the gen_server loop itself.
wait_for_status(WantStatus, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_for_status_loop(WantStatus, Deadline).

wait_for_status_loop(WantStatus, Deadline) ->
    case maps:get(status, status()) of
        WantStatus -> {ok, WantStatus};
        _ ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true  -> {error, timeout};
                false -> timer:sleep(300), wait_for_status_loop(WantStatus, Deadline)
            end
    end.

%% ── Internal: unexpected exit / restart circuit breaker ─────────────────────

handle_unexpected_exit(State) ->
    Now = erlang:system_time(millisecond),
    WindowMs = vllm_config:get(vllm_restart_window, 600000),
    MaxInWindow = vllm_config:get(vllm_restart_max_in_window, 5),

    {Count, WindowStart} = case Now - State#state.restart_window_start > WindowMs of
        true  -> {1, Now};                                   %% window expired, reset
        false -> {State#state.restart_count + 1, State#state.restart_window_start}
    end,

    case Count > MaxInWindow of
        true ->
            logger:error(
                "vllm_proc: vLLM has crashed ~p times within ~pms — giving up "
                "auto-restart (circuit breaker). Use POST /vllm/start to retry "
                "manually once the underlying issue is fixed.",
                [Count, WindowMs]),
            {noreply, State#state{status = crashed, restart_count = Count,
                                  restart_window_start = WindowStart}};
        false ->
            BackoffBase = vllm_config:get(vllm_restart_backoff_base, 5000),
            BackoffMax  = vllm_config:get(vllm_restart_backoff_max, 120000),
            Backoff = min(BackoffMax, BackoffBase * trunc(math:pow(2, Count - 1))),
            logger:warning(
                "vllm_proc: vLLM exited unexpectedly (crash #~p in current window) — "
                "restarting in ~pms", [Count, Backoff]),
            erlang:send_after(Backoff, self(), do_restart),
            {noreply, State#state{status = crashed, restart_count = Count,
                                  restart_window_start = WindowStart}}
    end.

cancel_health_timer(#state{health_timer = undefined}) -> ok;
cancel_health_timer(#state{health_timer = Ref}) -> erlang:cancel_timer(Ref), ok.

%% ── Internal: health check ──────────────────────────────────────────────────
%% Deliberately a minimal raw gen_tcp HTTP GET rather than httpc/inets —
%% this only needs a binary healthy/unhealthy signal during startup
%% polling, so pulling in the full inets application (and requiring it be
%% present in the release's application list) for that would be more
%% dependency than the job needs. gen_tcp is part of `kernel`, always
%% available.
check_health() ->
    Host = vllm_config:get(vllm_host, "127.0.0.1"),
    Port = vllm_config:get(vllm_port, 8001),
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {packet, 0}], 2000) of
        {ok, Sock} ->
            Request = <<"GET /health HTTP/1.1\r\nHost: ", (list_to_binary(Host))/binary,
                        "\r\nConnection: close\r\n\r\n">>,
            Result = case gen_tcp:send(Sock, Request) of
                ok ->
                    case gen_tcp:recv(Sock, 0, 3000) of
                        {ok, Data} -> is_http_2xx(Data);
                        {error, _} -> false
                    end;
                {error, _} -> false
            end,
            catch gen_tcp:close(Sock),
            Result;
        {error, _} ->
            false
    end.

is_http_2xx(<<"HTTP/1.1 2", _/binary>>) -> true;
is_http_2xx(<<"HTTP/1.0 2", _/binary>>) -> true;
is_http_2xx(_) -> false.

%% ── Internal: logging ────────────────────────────────────────────────────────

log_path() ->
    LogDir = vllm_config:get(log_dir, "log"),
    filename:join(LogDir, "vllm.log").

open_log_for_append(Path) ->
    file:open(Path, [append, raw, binary]).

current_log_size(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{size = Size}} -> Size;
        {error, _} -> 0
    end.

close_log(#state{log_fd = undefined}) -> ok;
close_log(#state{log_fd = Fd}) -> catch file:close(Fd), ok.

append_log(#state{log_fd = undefined} = State, _Data) ->
    %% Shouldn't normally happen (log opened at start), but never crash
    %% the whole process manager over a logging hiccup.
    State;
append_log(State, Data) ->
    State1 = write_with_rotation(State, Data),
    update_ring(State1, Data).

write_with_rotation(#state{log_fd = Fd, log_path = Path,
                            log_bytes_written = Bytes} = State, Data) ->
    MaxBytes = vllm_config:get(vllm_log_max_bytes, 52428800),
    NewBytes = Bytes + byte_size(Data),
    %% Only rotate if the CURRENT file actually has content worth
    %% preserving (Bytes > 0). Without this guard, a rotation triggered
    %% right after a previous rotation (before anything new had been
    %% written yet) would shift a 0-byte file through the rotation chain
    %% for no reason — harmless in practice (50MB default threshold makes
    %% this essentially unreachable), but pointless, so guard it cleanly.
    case NewBytes > MaxBytes andalso Bytes > 0 of
        true ->
            catch file:close(Fd),
            MaxFiles = vllm_config:get(vllm_log_max_files, 5),
            rotate_log_files(Path, MaxFiles),
            {ok, NewFd} = open_log_for_append(Path),
            file:write(NewFd, Data),
            State#state{log_fd = NewFd, log_bytes_written = byte_size(Data)};
        false ->
            file:write(Fd, Data),
            State#state{log_bytes_written = NewBytes}
    end.

rotate_log_files(Path, MaxFiles) ->
    lists:foreach(
        fun(N) ->
            Src = Path ++ "." ++ integer_to_list(N),
            Dst = Path ++ "." ++ integer_to_list(N + 1),
            case filelib:is_file(Src) of
                true  -> file:rename(Src, Dst);
                false -> ok
            end
        end,
        lists:seq(MaxFiles - 1, 1, -1)),
    case filelib:is_file(Path) of
        true  -> file:rename(Path, Path ++ ".1");
        false -> ok
    end.

%% Keep the last ?LOG_RING_MAX lines in memory for quick inspection via
%% GET /vllm/status without needing to shell out to tail the file. Lines
%% may not be perfectly chunk-aligned across port {data,_} messages —
%% acceptable for a "recent activity" display, not used for parsing.
update_ring(#state{log_ring = Ring, log_ring_size = Size, partial_line = Partial} = State, Data) ->
    Combined = <<Partial/binary, Data/binary>>,
    Lines0 = binary:split(Combined, <<"\n">>, [global]),
    {CompleteLines, NewPartial} = case lists:reverse(Lines0) of
        [Last | RevRest] -> {lists:reverse(RevRest), Last};
        [] -> {[], <<>>}
    end,
    {NewRing, NewSize} = lists:foldl(
        fun(Line, {R, S}) ->
            case S >= ?LOG_RING_MAX of
                true  -> {queue:in(Line, queue:drop(R)), S};
                false -> {queue:in(Line, R), S + 1}
            end
        end,
        {Ring, Size},
        CompleteLines),
    State#state{log_ring = NewRing, log_ring_size = NewSize, partial_line = NewPartial}.

%% ── Internal: status reporting ──────────────────────────────────────────────

status_map(State) ->
    #{
        managed          => State#state.managed,
        status           => State#state.status,
        os_pid           => or_null(State#state.os_pid),
        uptime_seconds   => uptime(State),
        last_exit_status => or_null(State#state.last_exit_status),
        last_exit_at     => or_null(State#state.last_exit_at),
        restart_count_in_window => State#state.restart_count,
        log_path         => case State#state.log_path of
            undefined -> null;
            P -> list_to_binary(P)
        end
    }.

%% jiffy encodes the bare atom `undefined` as the JSON STRING "undefined",
%% not JSON null — inconsistent with log_path's explicit null handling
%% above, and surprising for anything consuming /vllm/status as JSON
%% (jq, curl | python -m json.tool, etc all expect a real null for
%% "no value", not the four-character string).
or_null(undefined) -> null;
or_null(V) -> V.

uptime(#state{started_at = undefined}) -> 0;
uptime(#state{status = running, started_at = Started}) ->
    erlang:system_time(second) - Started;
uptime(#state{status = starting, started_at = Started}) ->
    erlang:system_time(second) - Started;
uptime(_) -> 0.
