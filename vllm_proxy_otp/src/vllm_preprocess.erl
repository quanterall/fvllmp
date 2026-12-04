%%% vllm_preprocess — pure functions for message preprocessing.
%%% No I/O, no process state. All inputs/outputs are jiffy maps (binary keys).
-module(vllm_preprocess).

%% Flat token cost assumed per image — see estimate_tokens/3.
-define(DEFAULT_IMAGE_TOKENS, 1600).

-export([
    strip_thinking/2,
    truncate_tool_results/2,
    truncate_tool_use_inputs/2,
    truncate_old_text/3,
    estimate_tokens/2,
    estimate_tokens/3,
    flatten_content/1,
    raw_size/1,
    project_key/1,
    conversation_key/2,
    project_name/1,
    working_directory/1,
    extract_task_anchor/1,
    inject_system_blocks/2,
    parse_ctx_error/1,
    cap_max_tokens/2,
    utf8_prefix/2
]).

%% ── Thinking strip ──────────────────────────────────────────────────────────
%% Strip <think>...</think> (Qwen3 native string content) and
%% {"type":"thinking", ...} blocks from assistant messages, except the
%% last KeepRecent messages (which are preserved verbatim — they hold the
%% model's active plan / working memory).
%%
%% Returns {NewMessages, ApproxTokensSaved}.
strip_thinking(Messages, KeepRecent) when is_list(Messages) ->
    Len = length(Messages),
    SplitAt = max(0, Len - KeepRecent),
    {ToStrip, Recent} = lists:split(SplitAt, Messages),
    {Stripped, Saved} = lists:foldl(
        fun(Msg, {Acc, SavedAcc}) ->
            {NewMsg, S} = strip_msg(Msg),
            {[NewMsg | Acc], SavedAcc + S}
        end,
        {[], 0},
        ToStrip),
    {lists:reverse(Stripped) ++ Recent, Saved}.

strip_msg(#{<<"role">> := <<"assistant">>} = Msg) ->
    case maps:get(<<"content">>, Msg, <<>>) of
        Content when is_binary(Content) ->
            Re = "<think>.*?</think>",
            case re:run(Content, Re, [global, {capture, all, binary}, dotall]) of
                {match, Matches} ->
                    Removed = lists:sum([byte_size(M) || [M] <- Matches]),
                    Stripped = re:replace(Content, Re, <<>>,
                                          [global, dotall, {return, binary}]),
                    Trimmed = trim_ws(Stripped),
                    {Msg#{<<"content">> => Trimmed}, tokens(Removed)};
                nomatch ->
                    {Msg, 0}
            end;
        Content when is_list(Content) ->
            {Kept, Removed} = lists:foldl(
                fun(Block, {KAcc, RAcc}) ->
                    case Block of
                        #{<<"type">> := <<"thinking">>} = TB ->
                            Txt = maps:get(<<"thinking">>, TB, <<>>),
                            {KAcc, RAcc + byte_size(to_bin(Txt))};
                        _ ->
                            {[Block | KAcc], RAcc}
                    end
                end,
                {[], 0},
                Content),
            {Msg#{<<"content">> => lists:reverse(Kept)}, tokens(Removed)};
        _ ->
            {Msg, 0}
    end;
strip_msg(Msg) ->
    {Msg, 0}.

trim_ws(Bin) ->
    re:replace(Bin, "^\\s+|\\s+$", <<>>, [global, {return, binary}]).

%% ── Old plain-text truncation ─────────────────────────────────────────────────
%% Caps plain `text`-type content blocks (and raw string message content)
%% to MaxChars, for any message OUTSIDE the last KeepRecent — mirrors
%% strip_thinking's recency-aware approach.
%%
%% GAP THIS CLOSES: tool_use/tool_result truncation bounds file writes and
%% reads, but a long prose response (a chatty multi-paragraph explanation
%% from the model) or a user pasting a large log/stack-trace directly as
%% plain text content was previously completely UNBOUNDED — neither
%% strip_thinking (only touches `<think>`/thinking blocks) nor the tool
%% truncation functions (only touch tool_use/tool_result blocks) cover
%% this. A single very long assistant explanation or a pasted error log
%% could alone push a conversation over budget with nothing else in this
%% pipeline catching it.
%%
%% Recent text is preserved verbatim (unlike tool content): the LITERAL
%% content of a just-written explanation may still matter for the model's
%% immediate coherence on its next turn, whereas a tool result's content
%% is just confirmation once the action is known to have happened. Applies
%% to both roles uniformly for a simple, predictable rule.
%%
%% Returns {NewMessages, CharsRemoved}.
truncate_old_text(Messages, KeepRecent, MaxChars) when is_list(Messages) ->
    Len = length(Messages),
    SplitAt = max(0, Len - KeepRecent),
    {ToTruncate, Recent} = lists:split(SplitAt, Messages),
    {Truncated, Removed} = lists:foldl(
        fun(Msg, {Acc, RAcc}) ->
            {NewMsg, R} = truncate_old_text_msg(Msg, MaxChars),
            {[NewMsg | Acc], RAcc + R}
        end,
        {[], 0},
        ToTruncate),
    {lists:reverse(Truncated) ++ Recent, Removed}.

truncate_old_text_msg(#{<<"content">> := Content} = Msg, MaxChars) when is_binary(Content) ->
    {New, R} = cap_text(Content, MaxChars),
    {Msg#{<<"content">> => New}, R};
truncate_old_text_msg(#{<<"content">> := Content} = Msg, MaxChars) when is_list(Content) ->
    {NewContent, Removed} = lists:foldl(
        fun(Block, {BAcc, RAcc}) ->
            case Block of
                #{<<"type">> := <<"text">>, <<"text">> := T} ->
                    {NewT, R} = cap_text(T, MaxChars),
                    {[Block#{<<"text">> => NewT} | BAcc], RAcc + R};
                _ ->
                    {[Block | BAcc], RAcc}
            end
        end,
        {[], 0},
        Content),
    {Msg#{<<"content">> => lists:reverse(NewContent)}, Removed};
truncate_old_text_msg(Msg, _MaxChars) ->
    {Msg, 0}.

%% ── Tool result truncation ──────────────────────────────────────────────────
%% Cap each tool_result content block to MaxChars. Returns {Messages, CharsRemoved}.
%% Tool results whose tool_use matches one of these names are never
%% truncated — they carry the agent's own task-tracking state (todo
%% lists), which is exactly what's needed for task continuity.
-define(TRUNCATION_EXEMPT_TOOLS, [<<"TodoWrite">>, <<"TodoRead">>]).

truncate_tool_results(Messages, MaxChars) when is_list(Messages) ->
    ExemptIds = exempt_tool_use_ids(Messages),
    {Acc, Removed} = lists:foldl(
        fun(Msg, {MAcc, RemovedAcc}) ->
            {NewMsg, R} = truncate_msg(Msg, MaxChars, ExemptIds),
            {[NewMsg | MAcc], RemovedAcc + R}
        end,
        {[], 0},
        Messages),
    {lists:reverse(Acc), Removed}.

%% Scan all assistant messages for tool_use blocks whose name is in
%% ?TRUNCATION_EXEMPT_TOOLS, returning the set of their tool_use ids.
%% The corresponding tool_result (in a later user message, matched by
%% tool_use_id) is then exempted from truncation.
exempt_tool_use_ids(Messages) ->
    lists:foldl(
        fun(Msg, Acc) ->
            case Msg of
                #{<<"role">> := <<"assistant">>, <<"content">> := Content} when is_list(Content) ->
                    lists:foldl(fun collect_exempt_id/2, Acc, Content);
                _ ->
                    Acc
            end
        end,
        sets:new(),
        Messages).

collect_exempt_id(#{<<"type">> := <<"tool_use">>, <<"id">> := Id, <<"name">> := Name}, Acc) ->
    case lists:member(Name, ?TRUNCATION_EXEMPT_TOOLS) of
        true  -> sets:add_element(Id, Acc);
        false -> Acc
    end;
collect_exempt_id(_Block, Acc) ->
    Acc.

truncate_msg(#{<<"role">> := <<"user">>, <<"content">> := Content} = Msg, MaxChars, ExemptIds)
  when is_list(Content) ->
    {NewContent, Removed} = lists:foldl(
        fun(Block, {BAcc, RAcc}) ->
            case Block of
                #{<<"type">> := <<"tool_result">>, <<"tool_use_id">> := Id} ->
                    case sets:is_element(Id, ExemptIds) of
                        true ->
                            {[Block | BAcc], RAcc};
                        false ->
                            {NewBlock, R} = truncate_tool_block(Block, MaxChars),
                            {[NewBlock | BAcc], RAcc + R}
                    end;
                #{<<"type">> := <<"tool_result">>} ->
                    {NewBlock, R} = truncate_tool_block(Block, MaxChars),
                    {[NewBlock | BAcc], RAcc + R};
                _ ->
                    {[Block | BAcc], RAcc}
            end
        end,
        {[], 0},
        Content),
    {Msg#{<<"content">> => lists:reverse(NewContent)}, Removed};
truncate_msg(Msg, _MaxChars, _ExemptIds) ->
    {Msg, 0}.

truncate_tool_block(#{<<"content">> := Inner} = Block, MaxChars) when is_binary(Inner) ->
    {NewInner, R} = cap_text(Inner, MaxChars),
    {Block#{<<"content">> => NewInner}, R};
truncate_tool_block(#{<<"content">> := Inner} = Block, MaxChars) when is_list(Inner) ->
    {NewInner, Removed} = lists:foldl(
        fun(IB, {IAcc, IRAcc}) ->
            case IB of
                #{<<"type">> := <<"text">>, <<"text">> := T} ->
                    {NewT, R} = cap_text(T, MaxChars),
                    {[IB#{<<"text">> => NewT} | IAcc], IRAcc + R};
                _ ->
                    {[IB | IAcc], IRAcc}
            end
        end,
        {[], 0},
        Inner),
    {Block#{<<"content">> => lists:reverse(NewInner)}, Removed};
truncate_tool_block(Block, _MaxChars) ->
    {Block, 0}.

cap_text(Text, MaxChars) when byte_size(Text) > MaxChars ->
    Head = utf8_prefix(Text, MaxChars),
    {<<Head/binary, "\n...[truncated by proxy]">>, byte_size(Text) - byte_size(Head)};
cap_text(Text, _MaxChars) ->
    {Text, 0}.

%% The first at most MaxBytes bytes of Text, never ending inside a UTF-8
%% character. A plain binary:part cut can split a multi-byte character
%% (Cyrillic is 2 bytes each); the request then fails in jiffy:encode with
%% invalid_string and crashes. A cut point on a continuation byte
%% (2#10xxxxxx) is moved back to the character's first byte.
utf8_prefix(Text, MaxBytes) when byte_size(Text) =< MaxBytes ->
    Text;
utf8_prefix(Text, MaxBytes) ->
    binary:part(Text, 0, utf8_boundary(Text, MaxBytes)).

utf8_boundary(_Text, 0) ->
    0;
utf8_boundary(Text, N) ->
    case binary:at(Text, N) of
        B when B band 16#C0 =:= 16#80 -> utf8_boundary(Text, N - 1);
        _ -> N
    end.

%% ── Tool_use input truncation ─────────────────────────────────────────────────
%% truncate_tool_results (above) only handles tool_result blocks — file
%% reads, command outputs, things returned TO the model. It never touches
%% tool_use INPUTS — arguments the model SENT, e.g. the `content` field of
%% a Write call (an entire file being written) or `new_string`/`old_string`
%% of an Edit call. These can be tens of KB each and were previously
%% completely unbounded: every Write call in a session permanently grew
%% the prompt by its full file size, surviving even compaction's
%% keep_recent window untouched. This is the dominant contributor to
%% context overflow in file-writing sessions.
%%
%% Safe to truncate even in "recent" messages (unlike thinking-strip, which
%% preserves recency for the model's active plan): the model already wrote
%% the file: the corresponding tool_result confirms success, and the
%% literal bytes of file content aren't needed for it to continue working.
%% TodoWrite/TodoRead are exempt (same list as truncate_tool_results) since
%% their input IS the task-tracking state.
truncate_tool_use_inputs(Messages, MaxChars) when is_list(Messages) ->
    {Acc, Removed} = lists:foldl(
        fun(Msg, {MAcc, RAcc}) ->
            {NewMsg, R} = truncate_tool_use_msg(Msg, MaxChars),
            {[NewMsg | MAcc], RAcc + R}
        end,
        {[], 0},
        Messages),
    {lists:reverse(Acc), Removed}.

truncate_tool_use_msg(#{<<"role">> := <<"assistant">>, <<"content">> := Content} = Msg, MaxChars)
  when is_list(Content) ->
    {NewContent, Removed} = lists:foldl(
        fun(Block, {BAcc, RAcc}) ->
            case Block of
                #{<<"type">> := <<"tool_use">>, <<"name">> := Name, <<"input">> := Input}
                  when is_map(Input) ->
                    case lists:member(Name, ?TRUNCATION_EXEMPT_TOOLS) of
                        true ->
                            {[Block | BAcc], RAcc};
                        false ->
                            {NewInput, R} = truncate_input_map(Input, MaxChars),
                            {[Block#{<<"input">> => NewInput} | BAcc], RAcc + R}
                    end;
                _ ->
                    {[Block | BAcc], RAcc}
            end
        end,
        {[], 0},
        Content),
    {Msg#{<<"content">> => lists:reverse(NewContent)}, Removed};
truncate_tool_use_msg(Msg, _MaxChars) ->
    {Msg, 0}.

%% Truncate every binary-valued field in a tool_use input map. Most tool
%% schemas only have one or two large string fields (content, new_string,
%% old_string, file_text) alongside tiny ones (file_path) — cap_text is a
%% no-op for anything already under MaxChars, so small fields pass through
%% unchanged.
truncate_input_map(Input, MaxChars) when is_map(Input) ->
    maps:fold(
        fun(K, V, {AccMap, AccRemoved}) ->
            case V of
                B when is_binary(B) ->
                    {NewB, R} = cap_text(B, MaxChars),
                    {AccMap#{K => NewB}, AccRemoved + R};
                _ ->
                    {AccMap#{K => V}, AccRemoved}
            end
        end,
        {#{}, 0},
        Input).

%% ── Token estimation ─────────────────────────────────────────────────────────
%% Rough estimate: total chars across all message content / CharsPerToken.
%%
%% BUG FIX (critical): this previously used flatten_content, which caps
%% tool_use/tool_result block representations to 200 bytes — a deliberate
%% choice for building small, human-readable compaction SUMMARY prompts,
%% but completely wrong for SIZE ESTIMATION. In an agentic coding session
%% where most messages are Write/Edit/Read tool calls, this meant
%% estimate_tokens only ever "saw" ~200 bytes per tool block regardless of
%% the real (10-30KB+) content — so proactive_threshold (default 100000)
%% essentially never fired no matter how large the real conversation got.
%% Confirmed in production: vLLM rejected a request with 137444 real input
%% tokens that our own estimate had never flagged as needing compaction.
%% Now uses raw_size/1, which computes the TRUE total byte size as it will
%% actually be serialized to vLLM (no caps).
estimate_tokens(Messages, CharsPerToken) ->
    estimate_tokens(Messages, CharsPerToken, ?DEFAULT_IMAGE_TOKENS).

%% estimate_tokens/3 — as above, plus pictures.
%%
%% Images cannot be costed through the chars-per-token path the rest of
%% this function uses, in EITHER direction. Before this clause existed
%% raw_block_size/1 fell through to its catch-all 0 for an "image" /
%% "image_url" block, so a conversation of twenty screenshots estimated
%% as near-empty and proactive compaction never fired — the same class of
%% bug as the 200-byte tool_use cap documented above, and for the same
%% reason: a block type the estimator does not recognize.
%%
%% Counting the base64 payload as text is not the fix, it is the opposite
%% error. A 1MB screenshot is ~1.37M characters of base64, which at
%% chars_per_token 2.7 estimates as ~507k tokens — the model actually
%% charges about 2.5k for it. That would compact every visual
%% conversation on its first image, permanently.
%%
%% So images are counted in TOKENS directly, as a flat per-image
%% estimate, and added after the character-based total is converted.
%% Qwen2.5-VL merges 2x2 patches of 14px, so a 1920x1080 screenshot is
%% ~2.5k tokens and a small diagram a few hundred; the default below sits
%% between them. It is a coarse constant on purpose — the real cost
%% depends on pixel dimensions this proxy never decodes, and the estimate
%% only has to be close enough to trip a threshold, not to be exact.
estimate_tokens(Messages, CharsPerToken, ImageTokens) when is_list(Messages) ->
    {Total, Images} = lists:foldl(
        fun(Msg, {Acc, ImgAcc}) ->
            Content = maps:get(<<"content">>, Msg, <<>>),
            {Acc + raw_size(Content), ImgAcc + count_images(Content)}
        end,
        {0, 0},
        Messages),
    round(Total / CharsPerToken) + (Images * ImageTokens).

count_images(Content) when is_list(Content) ->
    length([B || B <- Content, is_image_block(B)]);
count_images(_) ->
    0.

%% "image" is Anthropic's Messages API shape, "image_url" is OpenAI's —
%% this proxy serves clients speaking both.
is_image_block(B) when is_map(B) ->
    case maps:get(<<"type">>, B, <<>>) of
        <<"image">>     -> true;
        <<"image_url">> -> true;
        _               -> false
    end;
is_image_block(_) ->
    false.

%% ── Raw content size (accurate, uncapped — for estimate_tokens only) ─────────
raw_size(Content) when is_binary(Content) ->
    byte_size(Content);
raw_size(Content) when is_list(Content) ->
    lists:sum([raw_block_size(B) || B <- Content]);
raw_size(_) ->
    0.

raw_block_size(#{<<"type">> := <<"text">>, <<"text">> := T}) ->
    byte_size(to_bin(T));
raw_block_size(#{<<"type">> := <<"thinking">>, <<"thinking">> := T}) ->
    byte_size(to_bin(T));
raw_block_size(#{<<"type">> := <<"tool_use">>, <<"name">> := Name, <<"input">> := Input}) ->
    InputBin = try iolist_to_binary(jiffy:encode(Input)) catch _:_ -> <<"">> end,
    byte_size(to_bin(Name)) + byte_size(InputBin);
raw_block_size(#{<<"type">> := <<"tool_result">>, <<"content">> := C}) ->
    raw_size(C);
%% Images are worth 0 CHARACTERS on purpose: their base64 payload bears no
%% useful relation to what the model charges for them, so they are costed
%% in tokens instead, by estimate_tokens/3. Explicit rather than left to
%% the catch-all below, so this reads as a decision and not an oversight.
raw_block_size(#{<<"type">> := <<"image">>}) ->
    0;
raw_block_size(#{<<"type">> := <<"image_url">>}) ->
    0;
raw_block_size(_) ->
    0.

%% ── Flatten content to plain text (for compaction SUMMARY prompts only) ──────
%% Caps tool_use/tool_result representations to 200 bytes — appropriate
%% here because we're building a small prompt for the summarizer model,
%% which doesn't need literal file contents, just a marker that a tool was
%% used. Do NOT use this for size estimation (see estimate_tokens above).
flatten_content(Content) when is_binary(Content) ->
    Content;
flatten_content(Content) when is_list(Content) ->
    Parts = lists:filtermap(fun flatten_block/1, Content),
    iolist_to_binary(lists:join(<<"\n">>, Parts));
flatten_content(Content) ->
    to_bin(io_lib_format(Content)).

flatten_block(#{<<"type">> := <<"text">>, <<"text">> := T}) ->
    {true, T};
flatten_block(#{<<"type">> := <<"thinking">>}) ->
    false;
flatten_block(#{<<"type">> := <<"tool_use">>, <<"name">> := Name, <<"input">> := Input}) ->
    %% jiffy:encode/1 can return iodata() (a list of binaries) once the
    %% encoded size crosses jiffy's internal buffer threshold — exactly
    %% the same issue fixed in vllm_request/vllm_handler for request
    %% bodies. A large tool input (e.g. Write with a sizeable file
    %% `content`) triggers this. byte_size/binary:part both require a
    %% flat binary, so without iolist_to_binary this crashes — and since
    %% flatten_content is called from estimate_tokens (every request) and
    %% vllm_compactor:format_msg (every compaction), an uncaught crash
    %% here propagates out of vllm_request:loop's reactive-compaction
    %% path (not try/catch'd there), gets caught by handle_proxy's outer
    %% catch, and falls to raw_fallback — which has no retry/compaction
    %% capability, so vLLM rejects the same oversized request again and
    %% the original context-overflow error reaches the client unchanged.
    InputBin = try iolist_to_binary(jiffy:encode(Input)) catch _:_ -> <<"">> end,
    Capped = utf8_prefix(InputBin, 200),
    {true, <<"[Tool: ", Name/binary, " ", Capped/binary, "]">>};
flatten_block(#{<<"type">> := <<"tool_result">>, <<"content">> := C}) ->
    Inner = flatten_content(C),
    Capped = utf8_prefix(Inner, 200),
    {true, <<"[Result: ", Capped/binary, "]">>};
flatten_block(_) ->
    false.

io_lib_format(Term) ->
    iolist_to_binary(io_lib:format("~p", [Term])).

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L)   -> iolist_to_binary(L);
to_bin(Other)               -> iolist_to_binary(io_lib:format("~p", [Other])).

%% ── Project key ────────────────────────────────────────────────────────────
%% Derive a stable per-project key, independent of per-turn volatility
%% (git status, timestamps, etc).
%%
%% HISTORY: v1 hashed the first 4000 bytes of the system prompt — broken
%% by git-status drift in Claude Code's <env> block (project_key changed
%% almost every turn). v2 tried to extract a "Working directory: ..."
%% label from the system prompt — but in production this NEVER matched
%% (3 different sessions in a row all hit the "could not find" fallback),
%% meaning either the env block isn't in the `system` field at all for
%% this setup, or its exact wording differs from what was assumed. Rather
%% than guess at wording again, v3 adds a wording-independent strategy.
%%
%% Strategy, in order:
%%   1. Label-based: look for "Working directory:" / "cwd:" / etc (kept —
%%      cheap, exact, works if/when the env block does appear this way).
%%   2. Path-heuristic: search the ENTIRE system prompt AND the first user
%%      message for the first absolute path of the form
%%      /home/<user>/<project>/... and use just the first two segments
%%      (/home/<user>/<project>) as the key. This works regardless of
%%      label wording — CLAUDE.md content, tool descriptions, or the
%%      task itself will almost always mention the project's path
%%      somewhere. e.g. a user's projects all live under /home/<user>/<name>.
%%   3. Byte-prefix hash of the system prompt (last resort — known to
%%      drift on Claude Code clients due to git status, but better than
%%      crashing for unknown/non-Claude-Code clients).
project_key(Request) when is_map(Request) ->
    SystemText = request_system_text(Request),
    FirstUserText = first_user_text(maps:get(<<"messages">>, Request, [])),
    SearchText = <<SystemText/binary, " ", FirstUserText/binary>>,

    case extract_working_directory(SystemText) of
        {ok, Cwd} ->
            logger:notice("vllm_preprocess: project_key via label match: ~s", [Cwd]),
            hash_key(<<"cwd:", Cwd/binary>>);
        none ->
            case extract_project_root(SearchText) of
                {ok, Root} ->
                    logger:notice("vllm_preprocess: project_key via path heuristic: ~s", [Root]),
                    hash_key(<<"cwd:", Root/binary>>);
                none ->
                    logger:warning(
                        "vllm_preprocess: project_key found neither a "
                        "'Working directory' label nor a /home/<user>/<project> "
                        "path anywhere in system+first-user-message — falling "
                        "back to byte-prefix hash, which may drift between "
                        "turns for Claude Code clients (git status)."),
                    Sample = binary:part(SystemText, 0, min(4000, byte_size(SystemText))),
                    hash_key(Sample)
            end
    end.

%% Extract the human-readable project name from a request — the last
%% segment of the working directory path (e.g., "my-project" from
%% "/home/someone/my-project"). Used by vllm_scheduler to look up
%% resource profiles, which are keyed by this short name in sys.config.
%% Returns <<"default">> when no path can be found (same fallback as
%% project_key, but a useful sentinel for profile matching).
%% working_directory(Request) -> binary() | none
%% The working directory the request is labelled with (the same source as
%% project_key/1 and project_name/1), as a path: federation_prefer_peer
%% matches it by prefix, so every worktree of a team counts as that team.
working_directory(Request) when is_map(Request) ->
    SystemText = request_system_text(Request),
    case extract_working_directory(SystemText) of
        {ok, Cwd} -> Cwd;
        none ->
            FirstUserText = first_user_text(maps:get(<<"messages">>, Request, [])),
            case extract_project_root(<<SystemText/binary, " ", FirstUserText/binary>>) of
                {ok, Root} -> Root;
                none -> none
            end
    end;
working_directory(_) ->
    none.

project_name(Request) when is_map(Request) ->
    SystemText = request_system_text(Request),
    FirstUserText = first_user_text(maps:get(<<"messages">>, Request, [])),
    SearchText = <<SystemText/binary, " ", FirstUserText/binary>>,
    case extract_working_directory(SystemText) of
        {ok, Cwd} ->
            last_path_segment(Cwd);
        none ->
            case extract_project_root(SearchText) of
                {ok, Root} -> last_path_segment(Root);
                none       -> <<"default">>
            end
    end.

last_path_segment(Path) ->
    Segments = binary:split(Path, <<"/">>, [global]),
    NonEmpty = [S || S <- Segments, S =/= <<>>],
    case lists:reverse(NonEmpty) of
        [Last | _] -> Last;
        []         -> <<"default">>
    end.


%% Case-insensitive and tolerant of a few common variants/markdown bolding.
extract_working_directory(SystemText) ->
    Patterns = [
        "(?i)working directory:?\\*{0,2}[ \\t]*([^\\r\\n]+)",
        "(?i)current working directory:?\\*{0,2}[ \\t]*([^\\r\\n]+)",
        "(?i)cwd:?\\*{0,2}[ \\t]*([^\\r\\n]+)"
    ],
    find_first_match(Patterns, SystemText).

%% Wording-independent fallback: find the first /home/<user>/<project>
%% style path anywhere in Text and return just its first two segments.
%% E.g. "/home/someone/my-project/lib/foo.erl" -> "/home/someone/my-project".
%%
%% BUG FIX: the character class includes "." (legitimate in some project
%% names), which also greedily swallows a trailing sentence-ending period
%% — e.g. "...located at /home/someone/my-project. It uses..." captured
%% "my-project." (with the period). That's stable for IDENTICAL phrasing,
%% but the same project mentioned with different trailing punctuation in
%% different turns/messages ("my-project." vs "my-project," vs
%% "my-project)") would then produce DIFFERENT keys — reintroducing the
%% exact per-turn instability this whole function exists to prevent.
%% Fixed by stripping trailing punctuation from each captured segment.
extract_project_root(Text) ->
    case re:run(Text, "/home/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)",
                [{capture, [1, 2], binary}]) of
        {match, [User0, Project0]} ->
            User = trim_trailing_punct(User0),
            Project = trim_trailing_punct(Project0),
            {ok, <<"/home/", User/binary, "/", Project/binary>>};
        nomatch ->
            none
    end.

%% Strip trailing punctuation that's almost certainly sentence/clause
%% delimiting rather than part of a real directory name.
trim_trailing_punct(Bin) ->
    re:replace(Bin, "[.,;:!?)\\]}>]+$", <<>>, [{return, binary}]).

find_first_match([], _Text) ->
    none;
find_first_match([Pattern | Rest], Text) ->
    case re:run(Text, Pattern, [{capture, all_but_first, binary}]) of
        {match, [Cwd]} -> {ok, trim_ws(Cwd)};
        nomatch -> find_first_match(Rest, Text)
    end.

%% conversation_key(ProjectKey, Request) -> binary() | undefined
%% One conversation: its project and its first user message, which stays
%% the same while the history grows (vllm_federation keeps a conversation
%% on the DGX it moved to, where its prefix is cached). undefined without a
%% user message: such requests are not kept anywhere.
conversation_key(ProjectKey, Request) when is_binary(ProjectKey), is_map(Request) ->
    case first_user_text(maps:get(<<"messages">>, Request, [])) of
        <<>>  -> undefined;
        First -> <<"conv_", (binary:encode_hex(binary:part(crypto:hash(sha256, [ProjectKey, 0, First]), 0, 8)))/binary>>
    end;
conversation_key(_ProjectKey, _Request) ->
    undefined.

hash_key(Sample) ->
    Hash = crypto:hash(sha256, Sample),
    <<"proj_", (binary:encode_hex(binary:part(Hash, 0, 8)))/binary>>.

system_text(Text) when is_binary(Text) -> Text;
system_text(Blocks) when is_list(Blocks) ->
    flatten_content(Blocks);
system_text(_) -> <<>>.

%% Anthropic's Messages API carries the system prompt in a top-level
%% "system" field; OpenAI's chat-completions convention carries it as a
%% role="system" entry inside "messages" instead. Clients of the second
%% kind have no top-level "system" at all, so reading only that field
%% yielded <<>> for every such request — every project and session
%% collapsing onto the one key derived from an empty string.
%%
%% The LAST system-role message is the right one, not the first:
%% erlang-pearl PREPENDS a retrieved-memory block as an extra
%% role="system" message before forwarding here, so the agent's own
%% system prompt is the last such entry both in pearl's own derivation
%% (taken pre-augmentation) and in this one. Picking the first would
%% make the two disagree on every turn that injected memory context.
%%
%% KEEP IN SYNC with pearl_erl/src/pearl_project_key.erl, which is a
%% byte-for-byte port of this function and its helpers.
request_system_text(Request) ->
    case system_text(maps:get(<<"system">>, Request, <<>>)) of
        <<>> -> last_system_message_text(maps:get(<<"messages">>, Request, []));
        Text -> Text
    end.

last_system_message_text(Messages) when is_list(Messages) ->
    case [M || M <- Messages, is_map(M),
               maps:get(<<"role">>, M, undefined) =:= <<"system">>] of
        []      -> <<>>;
        Systems -> flatten_content(maps:get(<<"content">>, lists:last(Systems), <<>>))
    end;
last_system_message_text(_) -> <<>>.

%% First user message's text, capped — used only as extra search surface
%% for extract_project_root (the task itself often mentions a file path).
%% Capped to avoid scanning a huge first message in full.
first_user_text(Messages) when is_list(Messages) ->
    case [M || M <- Messages, maps:get(<<"role">>, M, undefined) =:= <<"user">>] of
        [First | _] ->
            Text = flatten_content(maps:get(<<"content">>, First, <<>>)),
            utf8_prefix(Text, 2000);
        [] ->
            <<>>
    end;
first_user_text(_) -> <<>>.

%% ── Task anchor extraction ────────────────────────────────────────────────────
%% Pull the first user message's text as the "original task" anchor.
%% Capped to keep system-prompt growth bounded.
extract_task_anchor(Messages) when is_list(Messages) ->
    case lists:keyfind(<<"user">>, 1, [{maps:get(<<"role">>, M, undefined), M} || M <- Messages]) of
        {_, Msg} ->
            Text = flatten_content(maps:get(<<"content">>, Msg, <<>>)),
            Capped = utf8_prefix(Text, 800),
            case byte_size(Text) > 800 of
                true  -> <<Capped/binary, "...">>;
                false -> Capped
            end;
        false ->
            <<>>
    end.

%% ── System block injection ────────────────────────────────────────────────────
%% Append extra content blocks (maps with "type"/"text" keys, as produced by
%% vllm_session's anchor_block/1 and memory_block/1) to the request's
%% "system" field, normalising string-form system prompts into block-list
%% form first. Blocks with empty "text" are dropped.
inject_system_blocks(Request, ExtraBlocks) when is_map(Request), is_list(ExtraBlocks) ->
    ExtraBlocks2 = [B || B <- ExtraBlocks,
                         is_map(B),
                         maps:get(<<"text">>, B, <<>>) =/= <<>>],
    case ExtraBlocks2 of
        [] -> Request;
        _ ->
            Existing = maps:get(<<"system">>, Request, <<>>),
            Blocks = case Existing of
                B when is_binary(B), B =/= <<>> ->
                    [#{<<"type">> => <<"text">>, <<"text">> => B}];
                B when is_binary(B) ->
                    [];
                L when is_list(L) ->
                    L;
                _ ->
                    []
            end,
            Request#{<<"system">> => Blocks ++ ExtraBlocks2}
    end.

%% silence unused-fun warning for tokens/1 helper
tokens(Chars) -> round(Chars / 3.5).

%% ── Context-overflow error parsing ────────────────────────────────────────────
%% vLLM returns errors like:
%%   {"type":"error","error":{"type":"internal_error","message":
%%     "This model's maximum context length is 140000 tokens. However, you
%%      requested 4096 output tokens and your prompt contains at least
%%      135905 input tokens, ... (parameter=input_tokens, value=135905)"}}
%% Returns {ok, InputTokens, ModelMax} | none.
parse_ctx_error(Body) when is_binary(Body) ->
    try
        Decoded = jiffy:decode(Body, [return_maps]),
        Candidates = [
            maps:get(<<"message">>, Decoded, undefined),
            maps:get(<<"message">>, maps:get(<<"error">>, Decoded, #{}), undefined),
            maps:get(<<"detail">>, Decoded, undefined)
        ],
        find_ctx_numbers(Candidates)
    catch
        _:_ -> none
    end;
parse_ctx_error(_) -> none.

find_ctx_numbers([]) -> none;
find_ctx_numbers([undefined | Rest]) -> find_ctx_numbers(Rest);
find_ctx_numbers([Msg | Rest]) ->
    MaxRe   = "maximum context length is (\\d+)",
    ValueRe = "value=(\\d+)",
    case {re:run(Msg, MaxRe, [{capture, all_but_first, binary}]),
          re:run(Msg, ValueRe, [{capture, all_but_first, binary}])} of
        {{match, [MaxB]}, {match, [ValB]}} ->
            {ok, binary_to_integer(ValB), binary_to_integer(MaxB)};
        _ ->
            find_ctx_numbers(Rest)
    end.

%% ── max_tokens capping ─────────────────────────────────────────────────────────
cap_max_tokens(Request, Cap) ->
    case maps:get(<<"max_tokens">>, Request, undefined) of
        N when is_integer(N), N > Cap -> Request#{<<"max_tokens">> => Cap};
        _ -> Request
    end.
