%%% Run without rebar3 (the host's fails with eacces on start_clean.boot):
%%%   erlc -o /tmp/pm src/pearl_config.erl src/pearl_messages.erl test/pearl_messages_tests.erl
%%%   erl -noshell -pa /tmp/pm -eval 'eunit:test(pearl_messages_tests, [verbose]), halt().'
-module(pearl_messages_tests).

-include_lib("eunit/include/eunit.hrl").

user(C)      -> #{<<"role">> => <<"user">>, <<"content">> => C}.
assistant(C) -> #{<<"role">> => <<"assistant">>, <<"content">> => C}.
req(Msgs)    -> #{<<"messages">> => Msgs}.
text(T)      -> #{<<"type">> => <<"text">>, <<"text">> => T}.

%% ── task_text/1 ──────────────────────────────────────────────────────────────

plain_last_user_test() ->
    ?assertEqual(<<"b">>, pearl_messages:task_text(req([user(<<"a">>), assistant(<<"x">>), user(<<"b">>)]))).

openai_tool_loop_skips_tool_messages_test() ->
    Msgs = [#{<<"role">> => <<"system">>, <<"content">> => <<"sys">>},
            user(<<"Fix the login bug">>),
            #{<<"role">> => <<"assistant">>, <<"content">> => null,
              <<"tool_calls">> => [#{<<"id">> => <<"c1">>}]},
            #{<<"role">> => <<"tool">>, <<"tool_call_id">> => <<"c1">>,
              <<"content">> => <<"{\"output\": \"-rw-r--r-- 1 agent\"}">>}],
    ?assertEqual(<<"Fix the login bug">>, pearl_messages:task_text(req(Msgs))).

anthropic_tool_result_message_is_skipped_test() ->
    Msgs = [user([text(<<"Add caching">>)]),
            assistant([#{<<"type">> => <<"tool_use">>, <<"id">> => <<"t1">>}]),
            user([#{<<"type">> => <<"tool_result">>, <<"tool_use_id">> => <<"t1">>,
                    <<"content">> => <<"ok">>},
                  text(<<"a text block riding along">>)])],
    ?assertEqual(<<"Add caching">>, pearl_messages:task_text(req(Msgs))).

hermes_scaffolding_is_skipped_test() ->
    Msgs = [user(<<"Deploy the billing service">>),
            assistant(<<"Started.">>),
            user(<<"[IMPORTANT: Background process 12 exited (exit code 0).]">>),
            assistant(<<"Done?">>),
            user(<<"\n  [System: Continue now. Execute the required tool calls]">>),
            user(<<"You just executed tool calls but returned an empty response. Please...">>)],
    ?assertEqual(<<"Deploy the billing service">>, pearl_messages:task_text(req(Msgs))).

claude_code_reminder_blocks_are_dropped_test() ->
    Msgs = [user([text(<<"<system-reminder>context</system-reminder>">>),
                  text(<<"Refactor auth">>)])],
    ?assertEqual(<<"Refactor auth">>, pearl_messages:task_text(req(Msgs))).

only_scaffolding_gives_empty_test() ->
    Msgs = [user(<<"[CONTEXT COMPACTION — REFERENCE ONLY] summary">>),
            user(<<"Continue from the compressed conversation context above. ...">>),
            user(<<"   ">>)],
    ?assertEqual(<<>>, pearl_messages:task_text(req(Msgs))).

no_messages_gives_empty_test() ->
    ?assertEqual(<<>>, pearl_messages:task_text(#{})).

invalid_utf8_does_not_crash_test() ->
    Bad = <<16#ff, 16#fe, "task">>,
    ?assertEqual(Bad, pearl_messages:task_text(req([user(Bad)]))).

%% ── requests_tools/1 ─────────────────────────────────────────────────────────

anthropic_stop_reason_tool_use_test() ->
    ?assert(pearl_messages:requests_tools(#{<<"stop_reason">> => <<"tool_use">>,
                                            <<"content">> => []})).

anthropic_tool_use_block_test() ->
    ?assert(pearl_messages:requests_tools(#{<<"stop_reason">> => <<"end_turn">>,
        <<"content">> => [text(<<"Let me check.">>), #{<<"type">> => <<"tool_use">>}]})).

anthropic_final_answer_test() ->
    ?assertNot(pearl_messages:requests_tools(#{<<"stop_reason">> => <<"end_turn">>,
                                               <<"content">> => [text(<<"Done.">>)]})).

openai_finish_reason_tool_calls_test() ->
    ?assert(pearl_messages:requests_tools(#{<<"choices">> =>
        [#{<<"finish_reason">> => <<"tool_calls">>, <<"message">> => #{}}]})).

openai_message_tool_calls_test() ->
    ?assert(pearl_messages:requests_tools(#{<<"choices">> =>
        [#{<<"finish_reason">> => <<"stop">>,
           <<"message">> => #{<<"tool_calls">> => [#{<<"id">> => <<"c1">>}]}}]})).

openai_final_answer_test() ->
    ?assertNot(pearl_messages:requests_tools(#{<<"choices">> =>
        [#{<<"finish_reason">> => <<"stop">>,
           <<"message">> => #{<<"content">> => <<"Done.">>, <<"tool_calls">> => []}}]})).

%% ── has_image/1 ──────────────────────────────────────────────────────────────

img()     -> #{<<"type">> => <<"image">>,
               <<"source">> => #{<<"type">> => <<"base64">>,
                                 <<"media_type">> => <<"image/png">>,
                                 <<"data">> => <<"iVBORw0KGgo=">>}}.
img_url() -> #{<<"type">> => <<"image_url">>,
               <<"image_url">> => #{<<"url">> => <<"data:image/png;base64,iVBOR">>}}.

anthropic_image_block_test() ->
    ?assert(pearl_messages:has_image(req([user([text(<<"What is this?">>), img()])]))).

openai_image_url_block_test() ->
    ?assert(pearl_messages:has_image(req([user([text(<<"What is this?">>), img_url()])]))).

no_image_test() ->
    ?assertNot(pearl_messages:has_image(req([user(<<"Fix the login bug">>),
                                             assistant([text(<<"done">>)])]))).

%% An image-only message has no text at all, so task_text/1 returns <<>> —
%% which pearl_classifier reads as "use the defaults", i.e. the text-only
%% coding model. has_image/1 is what stops that, so the pairing is the
%% thing actually worth asserting.
image_only_message_has_no_text_but_is_detected_test() ->
    Req = req([user([img()])]),
    ?assertEqual(<<>>, pearl_messages:task_text(Req)),
    ?assert(pearl_messages:has_image(Req)).

%% An image five turns back is still in the payload and still unreadable to
%% a text model, so the whole conversation stays with the vision model.
image_earlier_in_conversation_test() ->
    Msgs = [user([text(<<"Look at this">>), img()]),
            assistant([text(<<"It is a chart.">>)]),
            user(<<"And what is the trend?">>)],
    ?assert(pearl_messages:has_image(req(Msgs))).

%% Only a real block counts — the word "image" inside prose must not.
image_in_string_content_is_not_an_image_test() ->
    ?assertNot(pearl_messages:has_image(req([user(<<"the word image appears here">>)]))).

malformed_blocks_do_not_crash_test() ->
    ?assertNot(pearl_messages:has_image(req([user([not_a_map, #{}, #{<<"type">> => 7}])]))),
    ?assertNot(pearl_messages:has_image(#{})),
    ?assertNot(pearl_messages:has_image(#{<<"messages">> => not_a_list})).

%% ── flatten_text_blocks/1 ────────────────────────────────────────────────────

flatten_text_blocks_test() ->
    ?assertEqual(<<"a\nb">>, pearl_messages:flatten_text_blocks(
        [text(<<"a">>), #{<<"type">> => <<"tool_use">>}, text(<<"b">>), not_a_map])).

%% ── what is worth remembering ────────────────────────────────────────────
%%
%% task_memory answers "how was something like this solved before". These
%% guard the case that made the check necessary: a record whose approach was
%% `{"title": "Drop unrouted significance handler"}` — a task's name, as
%% JSON, stored where the account of the work belongs.

json_payload_is_not_an_account_test() ->
    Json = <<"{\"title\": \"Drop unrouted significance handler\", \"branch\": "
             "\"wt/drop-significance-handler\", \"status\": \"complete\", \"pr\": 23}">>,
    ?assertMatch({no, _}, pearl_router:worth_remembering(Json)).

a_json_array_is_refused_too_test() ->
    Arr = <<"[{\"file\": \"a.erl\"}, {\"file\": \"b.erl\"}, {\"file\": \"c.erl\"}, "
            "{\"file\": \"d.erl\"}, {\"file\": \"e.erl\"}, {\"file\": \"f.erl\"}]">>,
    ?assertMatch({no, _}, pearl_router:worth_remembering(Arr)).

a_status_line_has_no_method_in_it_test() ->
    ?assertMatch({no, _}, pearl_router:worth_remembering(<<"Done. Fixed the failing test.">>)),
    ?assertMatch({no, _}, pearl_router:worth_remembering(<<>>)).

a_real_account_is_kept_test() ->
    Account = <<"The handler was unreachable because no route pointed at it, and the "
                "router said why: significance is an in-memory stub and the phase 5 "
                "cross-check lives in ep_driver. Deleting it was right; routing it "
                "would have exposed the stub.">>,
    ?assertEqual(yes, pearl_router:worth_remembering(Account)).

prose_that_merely_mentions_json_is_kept_test() ->
    %% The check looks at the shape of the whole reply, not at whether the
    %% word appears: an explanation about JSON is still an explanation.
    Text = <<"I changed the error body to a JSON problem document because every "
             "handler must return type, title and status per RFC 9457, and the "
             "previous charlist encoding broke the contract for clients.">>,
    ?assertEqual(yes, pearl_router:worth_remembering(Text)).
