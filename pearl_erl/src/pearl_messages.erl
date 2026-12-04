%%% pearl_messages — picks, out of an agent's whole conversation, the text
%%% pearl classifies, searches memory with, and writes back; and tells a
%%% finished answer apart from a mid-loop request to run tools.
%%%
%%% In an agent loop the LAST message is almost never the user's. It is a
%%% tool result — role "tool" (OpenAI) or a role "user" message made of
%%% tool_result blocks (Anthropic) — or harness scaffolding sent as role
%%% "user" (Hermes: background-process notices, continuation nudges,
%%% compaction handoffs; Claude Code: <system-reminder> blocks). Taking the
%%% last message as "the task" stored tool output as task_memory's task
%%% text (110 of 141 records on 2026-09-10), searched memory with it, and
%%% let routing change mid-task on whatever a tool happened to print.
-module(pearl_messages).

-export([task_text/1, has_image/1, requests_tools/1, flatten_text_blocks/1]).

%% Role-"user" text no human wrote. Mirrors Hermes' own list of synthetic
%% user turns (agent/context_compressor.py): every "[System: ...]" nudge
%% shares that prefix, the rest are listed as-is. Override with the
%% synthetic_user_prefixes config key for other harnesses.
-define(DEFAULT_SYNTHETIC_PREFIXES, [
    <<"[IMPORTANT: Background process ">>,
    <<"[Your active task list was preserved across context compression]">>,
    <<"[System: ">>,
    <<"[CONTEXT COMPACTION">>,
    <<"Continue from the compressed conversation context above.">>,
    <<"You've reached the maximum number of tool-calling iterations allowed.">>,
    <<"Your previous turn indicated a tool call but none was included.">>,
    <<"You just executed tool calls but returned an empty response.">>,
    <<"<system-reminder>">>
]).

%% task_text(RequestMap) -> binary()
%% The latest text a human actually wrote, or <<>> if there is none (e.g.
%% a Hermes compaction continuation) — callers treat <<>> as "nothing to
%% classify", which already means default model, no memory, no write.
task_text(RequestMap) ->
    Prefixes = [iolist_to_binary(P) || P <- pearl_config:get(synthetic_user_prefixes,
                                                              ?DEFAULT_SYNTHETIC_PREFIXES)],
    latest_user_text(lists:reverse(maps:get(<<"messages">>, RequestMap, [])), Prefixes).

%% has_image(RequestMap) -> boolean()
%% True when ANY message in the conversation carries a picture: an
%% Anthropic "image" block or an OpenAI "image_url" block.
%%
%% Whole conversation, not just the newest message, and deliberately so.
%% An image sent five turns ago is still in the payload every turn after
%% it, and a text-only model has no way to handle that block — it either
%% errors or, worse, answers about the surrounding text as though it had
%% looked. Once a conversation contains a picture it belongs to the
%% vision model for the rest of its life.
%%
%% This is also why callers must check this BEFORE task_text/1 rather
%% than after: a message whose content is only an image has no text at
%% all, so task_text/1 correctly returns <<>> — which every caller reads
%% as "nothing to classify, use the defaults". For an image that default
%% is the one genuinely wrong answer available.
has_image(#{<<"messages">> := Messages}) when is_list(Messages) ->
    lists:any(fun(#{<<"content">> := Blocks}) when is_list(Blocks) ->
                      lists:any(fun is_image_block/1, Blocks);
                 (_) ->
                      false
              end, Messages);
has_image(_) ->
    false.

%% "image" is Anthropic's Messages API, "image_url" is OpenAI's chat
%% completions — pearl serves agents speaking both (see pearl_http's
%% format-specific alias routes), so both shapes have to be recognized.
is_image_block(B) when is_map(B) ->
    case maps:get(<<"type">>, B, <<>>) of
        <<"image">>     -> true;
        <<"image_url">> -> true;
        _               -> false
    end;
is_image_block(_) ->
    false.

%% requests_tools(ResponseMap) -> boolean()
%% True when the model's reply asks to run tools instead of answering:
%% the agent is mid-task, so there is no outcome to remember yet.
requests_tools(#{<<"stop_reason">> := <<"tool_use">>}) ->
    true;
requests_tools(#{<<"choices">> := [#{<<"finish_reason">> := <<"tool_calls">>} | _]}) ->
    true;
requests_tools(#{<<"choices">> := [#{<<"message">> := #{<<"tool_calls">> := [_ | _]}} | _]}) ->
    true;
requests_tools(#{<<"content">> := Blocks}) when is_list(Blocks) ->
    lists:any(fun(B) -> block_type(B) =:= <<"tool_use">> end, Blocks);
requests_tools(_) ->
    false.

flatten_text_blocks(Blocks) ->
    join(text_blocks(Blocks)).

%% ── Internal ──────────────────────────────────────────────────────────────────

latest_user_text([], _Prefixes) ->
    <<>>;
latest_user_text([#{<<"role">> := <<"user">>, <<"content">> := Content} | Rest], Prefixes) ->
    case user_text(Content, Prefixes) of
        <<>> -> latest_user_text(Rest, Prefixes);
        Text -> Text
    end;
latest_user_text([_ | Rest], Prefixes) ->
    latest_user_text(Rest, Prefixes).

%% A user message carrying tool_result blocks is the harness handing back
%% tool output, whatever text blocks ride along with it.
user_text(Content, Prefixes) when is_binary(Content) ->
    human_text(Content, Prefixes);
user_text(Blocks, Prefixes) when is_list(Blocks) ->
    case lists:any(fun(B) -> block_type(B) =:= <<"tool_result">> end, Blocks) of
        true  -> <<>>;
        false -> join([T || T <- text_blocks(Blocks), human_text(T, Prefixes) =/= <<>>])
    end;
user_text(_, _Prefixes) ->
    <<>>.

human_text(Text, Prefixes) ->
    Stripped = strip_leading_ws(Text),
    case Stripped =:= <<>> orelse lists:any(fun(P) -> has_prefix(P, Stripped) end, Prefixes) of
        true  -> <<>>;
        false -> Text
    end.

%% Byte-wise rather than string:trim/1, which raises on invalid UTF-8 —
%% and tool output pasted into a message is not guaranteed to be valid.
strip_leading_ws(<<C, Rest/binary>>) when C =:= $\s; C =:= $\t; C =:= $\n; C =:= $\r ->
    strip_leading_ws(Rest);
strip_leading_ws(Bin) ->
    Bin.

has_prefix(Prefix, Bin) ->
    binary:longest_common_prefix([Prefix, Bin]) =:= byte_size(Prefix).

text_blocks(Blocks) ->
    [T || B <- Blocks, block_type(B) =:= <<"text">>,
          T <- [maps:get(<<"text">>, B, <<>>)], is_binary(T)].

block_type(B) when is_map(B) -> maps:get(<<"type">>, B, <<>>);
block_type(_) -> <<>>.

join(Texts) ->
    iolist_to_binary(lists:join(<<"\n">>, Texts)).
