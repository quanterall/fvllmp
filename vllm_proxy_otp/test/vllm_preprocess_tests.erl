%%% Size estimation for requests carrying pictures.
%%%
%%% The bug these guard against: raw_block_size/1 had no clause for an
%%% "image" block, so it fell through to the catch-all 0 and a
%%% conversation full of screenshots estimated as near-empty — proactive
%%% compaction never fired. Costing the base64 payload as text is the
%%% opposite error and is asserted against here too.
-module(vllm_preprocess_tests).

-include_lib("eunit/include/eunit.hrl").

-define(CPT, 2.7).

user(C)   -> #{<<"role">> => <<"user">>, <<"content">> => C}.
text(T)   -> #{<<"type">> => <<"text">>, <<"text">> => T}.

%% ~1MB screenshot: the base64 payload real clients actually send.
big_img() ->
    #{<<"type">> => <<"image">>,
      <<"source">> => #{<<"type">> => <<"base64">>,
                        <<"media_type">> => <<"image/png">>,
                        <<"data">> => binary:copy(<<"A">>, 1370000)}}.

img_url() ->
    #{<<"type">> => <<"image_url">>,
      <<"image_url">> => #{<<"url">> => <<"data:image/png;base64,iVBOR">>}}.

text_only_is_chars_over_ratio_test() ->
    Msgs = [user([text(binary:copy(<<"x">>, 2700))])],
    ?assertEqual(1000, vllm_preprocess:estimate_tokens(Msgs, ?CPT, 1600)).

image_costs_its_token_estimate_not_its_bytes_test() ->
    Msgs = [user([text(<<"what is this?">>), big_img()])],
    Est = vllm_preprocess:estimate_tokens(Msgs, ?CPT, 1600),
    %% 13 chars of text plus one image. If the base64 were counted as
    %% text this would be ~507k.
    ?assert(Est > 1600),
    ?assert(Est < 1700).

%% The regression itself: before estimate_tokens/3 this returned ~0.
many_images_are_not_free_test() ->
    Msgs = [user([big_img()]) || _ <- lists:seq(1, 20)],
    ?assertEqual(32000, vllm_preprocess:estimate_tokens(Msgs, ?CPT, 1600)).

openai_image_url_is_counted_too_test() ->
    ?assertEqual(1600, vllm_preprocess:estimate_tokens([user([img_url()])], ?CPT, 1600)).

%% estimate_tokens/2 must keep behaving exactly as before for text.
arity_2_matches_arity_3_on_text_test() ->
    Msgs = [user([text(binary:copy(<<"x">>, 2700))])],
    ?assertEqual(vllm_preprocess:estimate_tokens(Msgs, ?CPT),
                 vllm_preprocess:estimate_tokens(Msgs, ?CPT, 1600)).

tool_blocks_still_counted_at_full_size_test() ->
    Blob = binary:copy(<<"y">>, 27000),
    Msgs = [user([#{<<"type">> => <<"tool_result">>, <<"tool_use_id">> => <<"t1">>,
                    <<"content">> => Blob}])],
    ?assertEqual(10000, vllm_preprocess:estimate_tokens(Msgs, ?CPT, 1600)).

malformed_content_does_not_crash_test() ->
    ?assertEqual(0, vllm_preprocess:estimate_tokens([user([not_a_map, #{}])], ?CPT, 1600)),
    ?assertEqual(0, vllm_preprocess:estimate_tokens([#{<<"role">> => <<"user">>}], ?CPT, 1600)).

%% ── UTF-8-safe cuts ─────────────────────────────────────────────────────────
%% A byte cut inside a Cyrillic character made the request body invalid
%% UTF-8; jiffy:encode then failed with invalid_string (7 crashes on DGX-A,
%% 2026-10-15..18, all agent sessions reading Bulgarian text).

valid_utf8(B) -> is_binary(unicode:characters_to_binary(B)).

utf8_prefix_never_splits_a_character_test() ->
    Text = <<"Проверка на заплатата"/utf8>>,
    [?assert(valid_utf8(vllm_preprocess:utf8_prefix(Text, N)))
     || N <- lists:seq(0, byte_size(Text) + 2)].

utf8_prefix_keeps_ascii_and_short_text_whole_test() ->
    ?assertEqual(<<"abc">>, vllm_preprocess:utf8_prefix(<<"abcdef">>, 3)),
    ?assertEqual(<<"ж"/utf8>>, vllm_preprocess:utf8_prefix(<<"ж"/utf8>>, 5)),
    %% 2 bytes "ж" then a cut at 3 inside the second "ж": back to 2.
    ?assertEqual(<<"ж"/utf8>>, vllm_preprocess:utf8_prefix(<<"жж"/utf8>>, 3)),
    %% 4-byte character, any cut inside it gives nothing.
    [?assertEqual(<<>>, vllm_preprocess:utf8_prefix(<<"😀"/utf8>>, N)) || N <- [1, 2, 3]].

truncated_tool_result_stays_encodable_test() ->
    Big = binary:copy(<<"1\t// Проверка на заплатата\n"/utf8>>, 2000),
    Msgs = [user([#{<<"type">> => <<"tool_result">>, <<"tool_use_id">> => <<"t1">>,
                    <<"content">> => [text(Big)]}])],
    %% Odd caps land inside two-byte characters.
    [begin
         {Out, _} = vllm_preprocess:truncate_tool_results(Msgs, Cap),
         ?assert(is_binary(iolist_to_binary(jiffy:encode(Out))))
     end || Cap <- [1001, 1003, 4097, 8191]].

task_anchor_stays_encodable_test() ->
    Msgs = [user(binary:copy(<<"щ"/utf8>>, 1000))],
    ?assert(valid_utf8(vllm_preprocess:extract_task_anchor(Msgs))).
