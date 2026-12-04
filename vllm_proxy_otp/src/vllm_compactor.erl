%%% vllm_compactor — summarise old conversation history via vLLM, persist
%%% the summary to the memory backend (TrajRAG by default) for cross-session
%%% recall, and return a compacted message list: [task-anchored summary]
%%% ++ recent messages.
-module(vllm_compactor).

-export([compact/4, compact/5]).
-export([no_retention/0]).
-ifdef(TEST).
-export([persist_to_memory/3]).
-endif.

%% no_retention(): this process runs work for another DGX; its compactions
%% may shorten the request, but nothing of it is stored here.
no_retention() ->
    put(vllm_no_retention, true),
    ok.

%% compact(Messages, Model, ProjectKey, TaskAnchor) -> {ok, NewMessages} | error
%% Uses the configured keep_recent. For an escalated re-compaction pass
%% with a smaller window (see vllm_request's handling of requests that
%% still overflow after a first compaction), use compact/5 directly.
compact(Messages, Model, ProjectKey, TaskAnchor) when is_list(Messages) ->
    KeepRecent = vllm_config:get(keep_recent, 8),
    compact(Messages, Model, ProjectKey, TaskAnchor, KeepRecent).

%% compact/5 — explicit KeepRecent override.
compact(Messages, Model, ProjectKey, TaskAnchor, KeepRecent) when is_list(Messages) ->
    SummaryMaxTok  = vllm_config:get(summary_max_tokens, 2048),
    MsgContentCap  = vllm_config:get(msg_content_cap, 1000),

    Len = length(Messages),
    logger:notice("vllm_compactor: compact/5 called — ~p messages, "
                  "keep_recent=~p, project=~s", [Len, KeepRecent, ProjectKey]),

    case Len =< KeepRecent of
        true ->
            logger:warning("vllm_compactor: SKIPPED — only ~p messages "
                           "(<= keep_recent=~p), nothing to summarise",
                           [Len, KeepRecent]),
            error;
        false ->
            SplitAt = Len - KeepRecent,
            {ToSummarise, Recent0} = lists:split(SplitAt, Messages),
            Recent = drop_leading_non_user(Recent0),
            case Recent of
                [] ->
                    logger:warning(
                        "vllm_compactor: SKIPPED — after dropping leading "
                        "non-user messages, 0 of the last ~p messages "
                        "remain (roles were: ~p). Nothing kept; "
                        "compaction would discard everything.",
                        [KeepRecent, [maps:get(<<"role">>, M, undefined) || M <- Recent0]]),
                    error;
                _  ->
                    SummaryPrompt = build_summary_prompt(ToSummarise, TaskAnchor, MsgContentCap),
                    logger:notice("vllm_compactor: summarising ~p msgs -> "
                                  "prompt is ~p chars (~p est. tokens), "
                                  "summary_max_tokens=~p, keeping ~p recent",
                                  [length(ToSummarise), byte_size(SummaryPrompt),
                                   round(byte_size(SummaryPrompt) / 3.5),
                                   SummaryMaxTok, length(Recent)]),
                    case request_summary_limited(SummaryPrompt, Model, SummaryMaxTok) of
                        {ok, SummaryText} ->
                            persist_to_memory(SummaryText, ProjectKey, TaskAnchor),
                            Compacted = [
                                #{<<"role">> => <<"user">>,
                                  <<"content">> => <<"[Conversation auto-compacted by proxy — summary below]">>},
                                #{<<"role">> => <<"assistant">>,
                                  <<"content">> => SummaryText}
                            ] ++ Recent,
                            logger:notice("vllm_compactor: ~p msgs -> ~p msgs "
                                          "(~p byte summary, ~p recent kept)",
                                          [Len, length(Compacted), byte_size(SummaryText), length(Recent)]),
                            {ok, Compacted};
                        error ->
                            logger:warning(
                                "vllm_compactor: SKIPPED — request_summary "
                                "returned error (see preceding log line for "
                                "the specific reason)"),
                            error
                    end
            end
    end.

%% Acquire a slot from vllm_compaction_limiter before making the actual
%% network call to vLLM, and ALWAYS release it afterward (try/after) even
%% if the call crashes. This is the multi-agent safety net: with several
%% Claude Code agents running concurrently, multiple sessions could hit
%% their compaction threshold around the same moment — without this
%% limiter, all of them would fire their summarisation call to vLLM
%% simultaneously, on top of whatever real generation requests are
%% already running, risking the compaction calls THEMSELVES timing out
%% under GPU contention. If the acquire itself times out (acquire_timeout,
%% default 60s — meaning the limiter has been fully saturated for an
%% unusually long time), give up cleanly and let the caller fall back to
%% trim-retry rather than blocking indefinitely.
request_summary_limited(Prompt, Model, MaxTokens) ->
    AcquireTimeout = vllm_config:get(compaction_acquire_timeout, 60000),
    case vllm_compaction_limiter:acquire(AcquireTimeout) of
        ok ->
            try
                request_summary(Prompt, Model, MaxTokens)
            after
                vllm_compaction_limiter:release()
            end;
        {error, timeout} ->
            logger:warning(
                "vllm_compactor: compaction limiter saturated for ~pms "
                "(too many concurrent agents compacting at once) — "
                "giving up on this compaction, falling back to trim-retry",
                [AcquireTimeout]),
            error
    end.

%% Anthropic API requires the message list to start with a user turn.
drop_leading_non_user([#{<<"role">> := <<"user">>} | _] = Msgs) -> Msgs;
drop_leading_non_user([_ | Rest]) -> drop_leading_non_user(Rest);
drop_leading_non_user([]) -> [].

build_summary_prompt(Messages, TaskAnchor, MsgContentCap) ->
    Lines = [format_msg(M, MsgContentCap) || M <- Messages],
    Convo = iolist_to_binary(lists:join(<<"\n\n---\n\n">>, Lines)),
    AnchorLine = case TaskAnchor of
        <<>> -> <<>>;
        _    -> <<"ORIGINAL TASK: ", TaskAnchor/binary, "\n\n">>
    end,
    <<
        AnchorLine/binary,
        "Summarise this coding session concisely (under 1500 tokens). "
        "Respond using EXACTLY this structure:\n\n"
        "ORIGINAL TASK: <restate the task in one sentence>\n"
        "COMPLETED:\n<bullet list of what has been done — files created/modified, "
        "commands run, decisions made>\n"
        "REMAINING TODO:\n<bullet list of what is left to do>\n"
        "CURRENT STATE:\n<test status, blockers, important context to continue>\n\n"
        "CONVERSATION:\n\n", Convo/binary
    >>.

format_msg(Msg, Cap) ->
    Role = maps:get(<<"role">>, Msg, <<"?">>),
    RoleUp = string:uppercase(binary_to_list(Role)),
    Content = vllm_preprocess:flatten_content(maps:get(<<"content">>, Msg, <<>>)),
    Capped = vllm_preprocess:utf8_prefix(Content, Cap),
    iolist_to_binary([RoleUp, ":\n", Capped]).

%% Non-streaming call to vLLM for the summary itself.
request_summary(Prompt, Model, MaxTokens) ->
    Body = jiffy:encode(#{
        <<"model">>      => Model,
        <<"max_tokens">> => MaxTokens,
        <<"stream">>     => false,
        <<"messages">>   => [#{<<"role">> => <<"user">>, <<"content">> => Prompt}]
    }),
    case vllm_upstream:complete_sync(Body, vllm_config:get(gun_summary_timeout, 120000)) of
        {ok, RespBody} ->
            try
                Decoded = jiffy:decode(RespBody, [return_maps]),
                Content = maps:get(<<"content">>, Decoded, []),
                Text = extract_text(Content),
                case Text of
                    <<>> ->
                        BlockTypes = case Content of
                            L when is_list(L) -> [maps:get(<<"type">>, B, undefined) || B <- L];
                            Other -> {non_list_content, Other}
                        end,
                        StopReason = maps:get(<<"stop_reason">>, Decoded, undefined),
                        logger:warning(
                            "vllm_compactor: summary response had no text block "
                            "(stop_reason=~p, content block types=~p) — "
                            "raw response (first 500 bytes): ~s",
                            [StopReason, BlockTypes,
                             binary:part(RespBody, 0, min(500, byte_size(RespBody)))]),
                        error;
                    _ ->
                        {ok, Text}
                end
            catch
                _:Err ->
                    logger:warning("vllm_compactor: failed to parse summary response "
                                   "(~p) — raw response (first 500 bytes): ~s",
                                   [Err, binary:part(RespBody, 0, min(500, byte_size(RespBody)))]),
                    error
            end;
        {error, Reason} ->
            logger:warning("vllm_compactor: summary request failed: ~p", [Reason]),
            error
    end.

extract_text(Content) when is_list(Content) ->
    Texts = [T || #{<<"type">> := <<"text">>, <<"text">> := T} <- Content],
    iolist_to_binary(Texts);
extract_text(_) -> <<>>.

%% Persist the summary to the memory backend, tagged with the project key
%% and task anchor, so future sessions for the same project can recall it
%% via vllm_memory:query/1.
%%
%% Not for work done for another DGX (a partner's request, or a relayed
%% one): the charter's first operating rule keeps nothing of it beyond
%% delivery. The request process says so with no_retention/0.
persist_to_memory(SummaryText, ProjectKey, TaskAnchor) ->
    case get(vllm_no_retention) of
        true -> skipped;
        _ -> persist_to_memory_(SummaryText, ProjectKey, TaskAnchor)
    end.

persist_to_memory_(SummaryText, ProjectKey, TaskAnchor) ->
    Description = case TaskAnchor of
        <<>> -> <<"Session summary for ", ProjectKey/binary>>;
        _    -> <<"Session summary for ", ProjectKey/binary, " — task: ", TaskAnchor/binary>>
    end,
    vllm_memory:insert_async(ProjectKey, SummaryText, Description).
