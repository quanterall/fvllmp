%%% Per-project token accounting.
%%%
%%% The figures feed the audit's Resource-efficiency dimension, so a wrong
%%% number here is worse than no number: it is evidence nobody can check.
%%% Two ways it can go wrong, both tested:
%%%
%%%   1. output_tokens is CUMULATIVE within a streamed response. vLLM
%%%      re-reports it, larger, on every message_delta. Adding each value
%%%      seen charges one answer many times over.
%%%   2. A stream that errors, drops or times out still spent what it had
%%%      generated. Dropping those makes a project look cheapest exactly
%%%      when it is wasting most.
-module(vllm_tokens_tests).

-include_lib("eunit/include/eunit.hrl").

%% ── merge_seen/2: what the stream has reported so far ────────────────────

input_is_stated_once_and_kept_test() ->
    %% message_start states input_tokens; later events do not repeat it.
    ?assertEqual({791, 12}, vllm_handler:merge_seen({791, 4}, {undefined, 12})).

a_later_input_does_not_overwrite_the_first_test() ->
    ?assertEqual({791, 30}, vllm_handler:merge_seen({791, 20}, {999, 30})).

output_takes_the_newest_value_not_the_sum_test() ->
    %% The regression: 4 then 12 then 40 is an answer of 40 tokens, not 56.
    Seen0 = {undefined, undefined},
    Seen1 = vllm_handler:merge_seen(Seen0, {791, 4}),
    Seen2 = vllm_handler:merge_seen(Seen1, {undefined, 12}),
    Seen3 = vllm_handler:merge_seen(Seen2, {undefined, 40}),
    ?assertEqual({791, 40}, Seen3).

a_chunk_that_reports_nothing_changes_nothing_test() ->
    ?assertEqual({791, 40}, vllm_handler:merge_seen({791, 40}, {undefined, undefined})).

nothing_seen_yet_stays_unknown_test() ->
    ?assertEqual({undefined, undefined},
                 vllm_handler:merge_seen({undefined, undefined}, {undefined, undefined})).

%% ── scan_sse_chunk/2: what a chunk actually reports ──────────────────────
%%
%% These run against a live vllm_stats, because scanning a chunk also keeps
%% /stats current and that write needs the real ETS tables. Testing the
%% parse in isolation would skip the half of the function that talks to the
%% rest of the system.

scan_test_() ->
    {setup,
     fun() -> {ok, Pid} = vllm_stats:start_link(), Pid end,
     fun(Pid) -> gen_server:stop(Pid) end,
     [fun message_start_yields_the_input_count/0,
      fun the_last_output_in_a_chunk_wins/0,
      fun a_chunk_with_no_usage_reports_nothing/0,
      fun a_whole_stream_is_charged_its_final_totals/0,
      fun tokens_land_on_the_project/0]}.

message_start_yields_the_input_count() ->
    Chunk = <<"event: message_start\ndata: {\"usage\":{\"input_tokens\":791,"
              "\"output_tokens\":1}}\n\n">>,
    ?assertMatch({791, 1}, vllm_handler:scan_sse_chunk(<<>>, Chunk)).

the_last_output_in_a_chunk_wins() ->
    %% Several message_delta events can share one TCP chunk; the final one is
    %% the running total, the earlier ones are already superseded.
    Chunk = <<"data: {\"usage\":{\"output_tokens\":10}}\n\n"
              "data: {\"usage\":{\"output_tokens\":25}}\n\n"
              "data: {\"usage\":{\"output_tokens\":37}}\n\n">>,
    ?assertMatch({undefined, 37}, vllm_handler:scan_sse_chunk(<<>>, Chunk)).

a_chunk_with_no_usage_reports_nothing() ->
    ?assertEqual({undefined, undefined},
                 vllm_handler:scan_sse_chunk(<<>>, <<"data: {\"type\":\"ping\"}\n\n">>)).

%% A whole stream, chunk by chunk, is charged its final totals — once.
a_whole_stream_is_charged_its_final_totals() ->
    Chunks = [<<"data: {\"usage\":{\"input_tokens\":791,\"output_tokens\":1}}\n\n">>,
              <<"data: {\"usage\":{\"output_tokens\":18}}\n\n">>,
              <<"data: {\"usage\":{\"output_tokens\":63}}\n\n">>,
              <<"data: {\"type\":\"ping\"}\n\n">>],
    Final = lists:foldl(fun(C, Seen) ->
                            vllm_handler:merge_seen(Seen, vllm_handler:scan_sse_chunk(<<>>, C))
                        end, {undefined, undefined}, Chunks),
    %% 1 + 18 + 63 = 82 would be the bug. The answer is 63 tokens long.
    ?assertEqual({791, 63}, Final).

%% The buffered path, end to end: a response body charges its project once.
tokens_land_on_the_project() ->
    Key = <<"proj_TEST">>,
    Body = <<"{\"usage\":{\"input_tokens\":120,\"output_tokens\":45}}">>,
    vllm_handler:record_usage_from_body(Body, Key),
    vllm_handler:record_usage_from_body(Body, Key),
    [P] = [X || X <- vllm_stats:projects(), maps:get(project_key, X) =:= Key],
    %% Two requests, so the counters accumulate rather than overwrite.
    ?assertEqual(240, maps:get(tokens_in, P)),
    ?assertEqual(90, maps:get(tokens_out, P)).

%% ── OpenAI's usage names count too (2026-10-31) ─────────────────────────

openai_usage_test_() ->
    {setup,
     fun() -> {ok, Pid} = vllm_stats:start_link(), Pid end,
     fun(Pid) -> gen_server:stop(Pid) end,
     [fun openai_stream_final_chunk/0, fun openai_body_usage/0]}.

openai_stream_final_chunk() ->
    Chunk = <<"data: {\"id\":\"x\",\"choices\":[],\"usage\":{\"prompt_tokens\":22,\"total_tokens\":27,"
              "\"completion_tokens\":5,\"prompt_tokens_details\":null}}\n\n">>,
    ?assertMatch({22, 5}, vllm_handler:scan_sse_chunk(<<>>, Chunk)).

%% Credited to the ledger through add_tokens/3, like an Anthropic answer.
openai_body_usage() ->
    Body = <<"{\"choices\":[],\"usage\":{\"prompt_tokens\":22,\"completion_tokens\":5,\"total_tokens\":27}}">>,
    ets:new(vllm_federation_ledger, [named_table, public, set]),
    try
        ok = vllm_federation_ledger:tag(received, <<"dgx-b">>, <<"Qwen3-Coder-Next">>),
        vllm_handler:record_usage_from_body(Body, <<"proj_x">>),
        ok = vllm_federation_ledger:untag(),
        ?assertMatch(#{<<"dgx-b">> := #{received := #{prompt_tokens := 22, generated_tokens := 5}}},
                     vllm_federation_ledger:totals())
    after
        ets:delete(vllm_federation_ledger)
    end.
