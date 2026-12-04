%%% vllm_session — one gen_statem per project (keyed by project_key).
%%%
%%% Responsibilities:
%%%   - Hold the "task anchor" (original task description) for the project,
%%%     re-injected into the system prompt on every request so the model
%%%     never loses track of what it was asked to do.
%%%   - On first request seen, query the memory backend (TrajRAG by
%%%     default) for prior project trajectory and inject it as additional
%%%     system context.
%%%   - Strip old thinking blocks, truncate large tool results.
%%%   - Trigger proactive compaction when estimated context grows large.
%%%
%%% Lifecycle: started on-demand by vllm_session_sup, registered in
%%% vllm_session_registry under its project_key. Terminates after an idle
%%% timeout; the memory backend (not this process) is the durable memory
%%% store, so losing in-memory state on idle-termination is acceptable — a
%%% fresh session simply re-queries memory and re-extracts the anchor.
-module(vllm_session).
-behaviour(gen_statem).

-export([start_link/1, preprocess/2, get_info/1, stop/1]).
-export([init/1, callback_mode/0, active/3, terminate/3, code_change/4]).

-define(IDLE_TIMEOUT, 1800000). %% 30 minutes

-record(data, {
    project_key      :: binary(),
    task_anchor      = <<>>    :: binary(),
    memory_injected  = false   :: boolean(),
    request_count    = 0       :: non_neg_integer(),
    compaction_count = 0       :: non_neg_integer(),
    last_est_tokens  = 0       :: non_neg_integer(),
    started_at       = 0       :: integer(),
    last_active      = 0       :: integer()
}).

%% ── Public API ────────────────────────────────────────────────────────────────

start_link(ProjectKey) ->
    gen_statem:start_link(?MODULE, [ProjectKey], []).

%% Preprocess a decoded request map: strips thinking, truncates tool
%% results, injects task anchor / memory, proactively compacts if large.
%% Returns {ok, NewRequest}.
%%
%% Timeout must exceed gun_summary_timeout: proactive/reactive compaction
%% makes a SYNCHRONOUS vLLM call from inside this gen_statem (default
%% 120s). A shorter call timeout here would fire while that compaction is
%% still legitimately in progress, making the caller fall back to
%% degraded handling for a request that would have succeeded fine.
preprocess(Pid, Request) ->
    SummaryTimeout = vllm_config:get(gun_summary_timeout, 120000),
    CallTimeout = SummaryTimeout + 30000,
    gen_statem:call(Pid, {preprocess, Request}, CallTimeout).

stop(Pid) ->
    gen_statem:stop(Pid).

%% Debug/observability snapshot — used by GET /sessions.
%% Returns a map; never crashes the caller even if Pid is dead or busy
%% (short timeout, caught).
-spec get_info(pid()) -> map().
get_info(Pid) ->
    try
        gen_statem:call(Pid, get_info, 2000)
    catch
        _:_ -> #{error => unavailable}
    end.

%% ── gen_statem callbacks ─────────────────────────────────────────────────────

callback_mode() -> state_functions.

init([ProjectKey]) ->
    logger:notice("vllm_session ~p: started for project ~s", [self(), ProjectKey]),
    Now = erlang:system_time(second),
    Data = #data{project_key = ProjectKey, started_at = Now, last_active = Now},
    {ok, active, Data, [{state_timeout, ?IDLE_TIMEOUT, idle}]}.

active({call, From}, {preprocess, Request}, Data) ->
    {NewRequest, NewData0} = do_preprocess(Request, Data),
    NewData = NewData0#data{last_active = erlang:system_time(second)},
    {keep_state, NewData, [
        {reply, From, {ok, NewRequest}},
        {state_timeout, ?IDLE_TIMEOUT, idle}
    ]};

active({call, From}, get_info, Data) ->
    Now = erlang:system_time(second),
    Info = #{
        project_key      => Data#data.project_key,
        task_anchor      => Data#data.task_anchor,
        request_count    => Data#data.request_count,
        compaction_count => Data#data.compaction_count,
        last_est_tokens  => Data#data.last_est_tokens,
        idle_seconds     => Now - Data#data.last_active,
        uptime_seconds   => Now - Data#data.started_at
    },
    {keep_state, Data, [{reply, From, Info}]};

active(state_timeout, idle, Data) ->
    logger:notice("vllm_session ~p: idle timeout for project ~s, stopping",
                  [self(), Data#data.project_key]),
    {stop, normal, Data};

active(_EventType, _Event, Data) ->
    {keep_state, Data}.

terminate(_Reason, _State, #data{project_key = Key}) ->
    vllm_session_registry:unregister(Key),
    ok.

code_change(_OldVsn, State, Data, _Extra) -> {ok, State, Data}.

%% ── Internal ─────────────────────────────────────────────────────────────────

do_preprocess(Request0, Data) ->
    KeepRecent     = vllm_config:get(keep_recent, 8),
    ToolResultMax  = vllm_config:get(tool_result_max, 8000),
    ToolUseInputMax = vllm_config:get(tool_use_input_max, 4000),
    OldTextMax     = vllm_config:get(old_text_max, 4000),
    CharsPerToken  = vllm_config:get(chars_per_token, 3.5),
    ProactiveThresh = vllm_config:get(proactive_threshold, 100000),

    %% Design B: an external semantic router (erlang-pearl) may have
    %% already retrieved and injected memory context for this request
    %% (from mem0/graphiti/letta/lightrag, via hybrid_memory_proxy) before
    %% forwarding it here. When it has, it marks the request with
    %% external_preaugmented_field so this proxy's own first-message
    %% TrajRAG lookup (maybe_init_memory/3 below) doesn't run a second
    %% time and double up on injected context. The flag is always
    %% stripped here so it never reaches vLLM, whether or not it was
    %% actually true — this is a proxy-internal signal, not part of the
    %% wire protocol vLLM expects.
    PreAugField = vllm_config:get(external_preaugmented_field, <<"_memory_preaugmented">>),
    {PreAugmented, Request} = case maps:take(PreAugField, Request0) of
        {true, Stripped}  -> {true, Stripped};
        {_Other, Stripped} -> {false, Stripped};
        error              -> {false, Request0}
    end,

    Messages0 = maps:get(<<"messages">>, Request, []),

    %% 1. Strip old thinking blocks (keep last KeepRecent verbatim)
    {Messages1, ThinkingSaved} = vllm_preprocess:strip_thinking(Messages0, KeepRecent),
    bump_stat_if(ThinkingSaved > 0, thinking_strips),

    %% 2. Truncate oversized tool results (file reads, command output —
    %%    content returned TO the model)
    {Messages2a, CharsTrunc} = vllm_preprocess:truncate_tool_results(Messages1, ToolResultMax),
    bump_stat_if(CharsTrunc > 0, tool_truncations),

    %% 2b. Truncate oversized tool_use inputs (file writes, edits — content
    %%     SENT BY the model). Previously unbounded: a single Write call
    %%     with a full source file as `content` permanently grew the
    %%     prompt by its full size and survived every compaction's
    %%     keep_recent window untouched. This was the dominant contributor
    %%     to the repeated context-overflow incidents in file-writing
    %%     sessions.
    {Messages2b, ToolUseCharsTrunc} = vllm_preprocess:truncate_tool_use_inputs(Messages2a, ToolUseInputMax),
    bump_stat_if(ToolUseCharsTrunc > 0, tool_use_truncations),

    %% 2c. Truncate oversized plain-text content OUTSIDE the keep_recent
    %%     window (long prose explanations, pasted logs/stack-traces).
    %%     Neither thinking-strip (only <think>/thinking blocks) nor the
    %%     tool truncation steps above (only tool_use/tool_result blocks)
    %%     bounded this — a single very long non-tool message could alone
    %%     push a conversation over budget with nothing else catching it.
    {Messages2, OldTextCharsTrunc} = vllm_preprocess:truncate_old_text(Messages2b, KeepRecent, OldTextMax),
    bump_stat_if(OldTextCharsTrunc > 0, old_text_truncations),

    %% 3. First request for this session: extract task anchor + query
    %%    memory — unless an external router already pre-augmented this
    %%    request, in which case we still extract the anchor (cheap, and
    %%    needed for re-injection on every later turn) but skip the
    %%    TrajRAG query itself.
    {Data1, ExtraSystemBlocks} = maybe_init_memory(Messages2, Data, PreAugmented),

    %% 4. Always re-inject the task anchor (cheap, keeps it durable across
    %%    compactions and context drift even if the client's own system
    %%    prompt doesn't carry it forward).
    AnchorBlock = anchor_block(Data1#data.task_anchor),


    Request1 = vllm_preprocess:inject_system_blocks(
        Request#{<<"messages">> => Messages2},
        ExtraSystemBlocks ++ [AnchorBlock]),

    %% 5. Proactive compaction if estimated tokens are large
    Model = maps:get(<<"model">>, Request1, <<"Qwen3-Coder-Next">>),
    ImageTokens = vllm_config:get(image_token_estimate, 1600),
    Est = vllm_preprocess:estimate_tokens(maps:get(<<"messages">>, Request1),
                                          CharsPerToken, ImageTokens),
    vllm_stats:set(last_estimated_tokens, Est),
    %% Always logged (not just on trigger) so estimate accuracy can be
    %% checked against vLLM's REAL reported input_tokens (visible in the
    %% subsequent "forwarding ..." log line / the eventual response) —
    %% this is what let us catch and calibrate the chars_per_token
    %% undershoot (see sys.config comment) without needing a one-off
    %% reproduction. If you see estimate consistently far below the real
    %% value reported in vLLM's usage.input_tokens, chars_per_token needs
    %% further tuning.
    logger:notice("vllm_session ~p: estimated ~p tokens (proactive_threshold=~p, msgs=~p)",
                  [self(), Est, ProactiveThresh, length(maps:get(<<"messages">>, Request1))]),
    Request2 = case Est > ProactiveThresh of
        true ->
            logger:notice("vllm_session ~p: proactive compact (est=~p > ~p)",
                          [self(), Est, ProactiveThresh]),
            case vllm_compactor:compact(maps:get(<<"messages">>, Request1), Model,
                                        Data1#data.project_key, Data1#data.task_anchor) of
                {ok, NewMsgs} ->
                    vllm_stats:increment(proactive_compactions),
                    vllm_stats:increment(compactions),
                    Request1#{<<"messages">> => NewMsgs};
                error ->
                    Request1
            end;
        false ->
            Request1
    end,

    Compacted = case Request2 of
        Request1 -> 0;   %% no compaction
        _        -> 1
    end,
    Data2 = Data1#data{
        request_count    = Data1#data.request_count + 1,
        compaction_count = Data1#data.compaction_count + Compacted,
        last_est_tokens  = Est
    },
    {Request2, Data2}.

%% On first request, extract the task anchor and (best-effort) load prior
%% project trajectory from the memory backend (TrajRAG by default) —
%% unless PreAugmented is true, meaning an external router (erlang-pearl)
%% already retrieved and injected memory context for this request from
%% whichever backend it decided was relevant. In that case we still pull
%% the task anchor (cheap, needed for every later turn regardless of who
%% augmented memory) but skip the TrajRAG query so context isn't injected
%% twice. Returns {NewData, ExtraSystemBlocks}.
maybe_init_memory(_Messages, #data{memory_injected = true} = Data, _PreAugmented) ->
    {Data, []};
maybe_init_memory(Messages, #data{project_key = ProjectKey} = Data, PreAugmented) ->
    Anchor = anchor_from_messages(Messages),
    MemoryBlocks = case {Anchor, PreAugmented} of
        {<<>>, _}    -> [];
        {_, true} ->
            logger:info("vllm_session: skipping TrajRAG lookup for ~s — "
                        "request pre-augmented by external router", [ProjectKey]),
            [];
        {_, false} ->
            case vllm_memory:query(ProjectKey) of
                {ok, <<>>}        -> [];
                {ok, Context}     -> [memory_block(Context)];
                {error, _Reason}  -> [];
                disabled          -> []
            end
    end,
    NewData = Data#data{task_anchor = Anchor, memory_injected = true},
    {NewData, MemoryBlocks}.

%% Extract the task anchor from a fresh message list.
%%
%% BUG FIX: if this session process was restarted (idle timeout / crash)
%% mid-task, the conversation Claude Code sends back may already start with
%% the proxy's own compaction marker — messages[0] is then
%% "[Conversation auto-compacted by proxy — summary below]", NOT the real
%% task. In that case pull "ORIGINAL TASK: ..." back out of the summary
%% (messages[1], produced by vllm_compactor's structured prompt) instead.
anchor_from_messages([
        #{<<"role">> := <<"user">>,
          <<"content">> := <<"[Conversation auto-compacted by proxy", _/binary>>},
        #{<<"role">> := <<"assistant">>, <<"content">> := Summary}
        | _]) when is_binary(Summary) ->
    case re:run(Summary, "ORIGINAL TASK:\\s*(.*)", [{capture, all_but_first, binary}]) of
        {match, [Anchor]} ->
            [First | _] = binary:split(Anchor, <<"\n">>),
            First;
        nomatch ->
            <<>>
    end;
anchor_from_messages(Messages) ->
    vllm_preprocess:extract_task_anchor(Messages).

anchor_block(<<>>) ->
    #{<<"type">> => <<"text">>, <<"text">> => <<>>};
anchor_block(Anchor) ->
    Text = <<
        "\n\n## TASK CONTINUITY ANCHOR\n"
        "Original task for this session: ", Anchor/binary, "\n"
        "If you become unsure what to do next, refer back to this task and "
        "continue working autonomously — do not stop to ask the user unless "
        "you are genuinely blocked (missing credentials, ambiguous "
        "requirements, destructive action needing confirmation).\n"
    >>,
    #{<<"type">> => <<"text">>, <<"text">> => Text}.

memory_block(Context) ->
    Text = <<
        "\n\n## PROJECT MEMORY (recalled from previous sessions)\n",
        Context/binary, "\n"
    >>,
    #{<<"type">> => <<"text">>, <<"text">> => Text}.

bump_stat_if(true, Key)  -> vllm_stats:increment(Key);
bump_stat_if(false, _Key) -> ok.
