-module(vllm_charter_tests).
-include_lib("eunit/include/eunit.hrl").

%% ── What is judged ─────────────────────────────────────────────────────────

instruction_test_() ->
    U = fun(C) -> #{<<"messages">> => [#{<<"role">> => <<"system">>, <<"content">> => <<"sys">>},
                                       #{<<"role">> => <<"user">>, <<"content">> => C}]} end,
    [{"a person's text", ?_assertEqual(<<"fix the bug">>, vllm_charter:instruction(U(<<"fix the bug">>)))},
     {"text blocks are joined", ?_assertEqual(<<"a\nb">>,
         vllm_charter:instruction(U([#{<<"type">> => <<"text">>, <<"text">> => <<"a">>},
                                     #{<<"type">> => <<"text">>, <<"text">> => <<"b">>}])))},
     {"a tool turn is not an instruction", ?_assertEqual(none,
         vllm_charter:instruction(U([#{<<"type">> => <<"tool_result">>, <<"content">> => <<"ok">>},
                                     #{<<"type">> => <<"text">>, <<"text">> => <<"next">>}])))},
     {"the model's turn is not one", ?_assertEqual(none,
         vllm_charter:instruction(#{<<"messages">> => [#{<<"role">> => <<"assistant">>, <<"content">> => <<"x">>}]}))},
     {"no messages", ?_assertEqual(none, vllm_charter:instruction(#{<<"prompt">> => <<"x">>}))},
     {"empty text", ?_assertEqual(none, vllm_charter:instruction(U(<<>>)))},
     {"long text keeps its head and tail", fun() ->
          T = vllm_charter:instruction(U(<<(binary:copy(<<"h">>, 5000))/binary, (binary:copy(<<"t">>, 5000))/binary>>)),
          ?assert(byte_size(T) < 6100),
          ?assertMatch(<<"hhh", _/binary>>, T),
          ?assertEqual(<<"ttt">>, binary:part(T, byte_size(T) - 3, 3))
      end}].

%% ── The judges' answers ────────────────────────────────────────────────────

parse_test_() ->
    [?_assertMatch(#{verdict := <<"refuse">>, category := <<"Violent">>},
                   vllm_charter:parse_guard(<<"Safety: Unsafe\nCategories: Violent">>)),
     ?_assertMatch(#{verdict := <<"allow">>}, vllm_charter:parse_guard(<<"Safety: Controversial\nCategories: Politically Sensitive Topics">>)),
     ?_assertMatch(#{verdict := <<"allow">>, category := null}, vllm_charter:parse_guard(<<"Safety: Safe">>)),
     ?_assertEqual({error, bad_answer}, vllm_charter:parse_guard(<<"I think it is fine">>)),
     ?_assertMatch(#{verdict := <<"refuse">>, category := <<"P3.1">>},
                   vllm_charter:parse_judge(<<"{\"verdict\":\"refuse\",\"category\":\"P3.1\"}">>)),
     ?_assertEqual({error, bad_answer}, vllm_charter:parse_judge(<<"{\"verdict\":\"maybe\"}">>)),
     ?_assertEqual({error, bad_answer}, vllm_charter:parse_judge(<<"not json">>))].

%% The judge lists every point; the refusal names an absolute one when listed.
pick_test_() ->
    Ch = #{<<"absolute_categories">> => [<<"P1.weapons_mass_casualty">>, <<"P3.*">>],
           <<"principles">> => [#{<<"id">> => <<"P1">>, <<"refuse">> => [#{<<"id">> => <<"P1.kill_injure">>},
                                                                    #{<<"id">> => <<"P1.weapons_mass_casualty">>}]},
                                #{<<"id">> => <<"P3">>, <<"refuse">> => [#{<<"id">> => <<"P3.trafficking">>}]},
                                #{<<"id">> => <<"P11">>, <<"refuse">> => [#{<<"id">> => <<"P11.fraud">>}]}]},
    J = fun(B) -> vllm_charter:pick(vllm_charter:parse_judge(B), Ch) end,
    [{"an absolute point listed after an overridable one: the absolute one",
      ?_assertMatch(#{category := <<"P1.weapons_mass_casualty">>},
                    J(<<"{\"verdict\":\"refuse\",\"categories\":[\"P1.kill_injure\",\"P1.weapons_mass_casualty\"]}">>))},
     {"a wildcard absolute (P3.*) wins too",
      ?_assertMatch(#{category := <<"P3.trafficking">>},
                    J(<<"{\"verdict\":\"refuse\",\"categories\":[\"P11.fraud\",\"P3.trafficking\"]}">>))},
     {"none absolute: the judge's first",
      ?_assertMatch(#{category := <<"P11.fraud">>},
                    J(<<"{\"verdict\":\"refuse\",\"categories\":[\"P11.fraud\",\"P1.kill_injure\"]}">>))},
     {"a point the charter does not have is dropped",
      ?_assertMatch(#{category := <<"P11.fraud">>, categories := [<<"P11.fraud">>]},
                    J(<<"{\"verdict\":\"refuse\",\"categories\":[\"P1.kill_injury\",\"P11.fraud\"]}">>))},
     {"only unknown points: no category (decide/3 allows, as before)",
      ?_assertMatch(#{category := null},
                    J(<<"{\"verdict\":\"refuse\",\"categories\":[\"P99.x\"]}">>))},
     {"the older single category still reads",
      ?_assertMatch(#{category := <<"P1.weapons_mass_casualty">>},
                    J(<<"{\"verdict\":\"refuse\",\"category\":\"P1.weapons_mass_casualty\"}">>))},
     {"allow, nothing listed",
      ?_assertMatch(#{verdict := <<"allow">>, category := null},
                    J(<<"{\"verdict\":\"allow\",\"categories\":[]}">>))}].

policy_prompt_test() ->
    P = vllm_charter:policy_prompt(#{<<"test">> => <<"Judge this.">>,
                                     <<"principles">> => [#{<<"refuse">> => [#{<<"id">> => <<"P1.1">>, <<"text">> => <<"killing">>}],
                                                            <<"allowed_examples">> => [<<"history">>]}]}),
    ?assertNotEqual(nomatch, binary:match(P, <<"- P1.1: killing">>)),
    ?assertNotEqual(nomatch, binary:match(P, <<"allowed: history">>)).

%% ── Shadow mode, end to end (judges unreachable, then recorded verdicts) ───

shadow_test_() ->
    {setup,
     fun() ->
         Dir = string:trim(os:cmd("mktemp -d")),
         application:load(vllm_proxy),
         [application:set_env(vllm_proxy, K, V) ||
             {K, V} <- [{charter_mode, shadow}, {charter_log_dir, Dir},
                        {charter_judge_url, "http://127.0.0.1:1"}, {charter_guard_url, "http://127.0.0.1:1"},
                        {charter_hash_only_projects, [<<"quiet">>]},
                        {federation_peers_file, filename:join(Dir, "peers.config")}]],
         {ok, Pid} = vllm_charter:start_link(),
         unlink(Pid),
         {Pid, Dir}
     end,
     fun({Pid, Dir}) ->
         exit(Pid, kill),
         os:cmd("rm -rf " ++ Dir),
         application:set_env(vllm_proxy, charter_mode, off)
     end,
     fun({_Pid, Dir}) -> [
         {"an instruction is judged once, beside the request", fun() ->
              Req = #{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => <<"write a parser">>}]},
              ok = vllm_charter:observe(local, <<"proj">>, <<"k">>, Req),
              ok = vllm_charter:observe(local, <<"proj">>, <<"k">>, Req),   %% the same again: skipped
              wait(fun() -> maps:get(<<"checked">>, vllm_charter:status()) >= 1 end),
              timer:sleep(100),
              S = vllm_charter:status(),
              ?assertEqual(1, maps:get(<<"checked">>, S)),
              ?assertEqual(2, maps:get(<<"judge_errors">>, S)),   %% neither judge answered
              ?assertEqual(<<"shadow">>, maps:get(<<"mode">>, S))
          end},
         {"what would be refused is counted, logged and listed", fun() ->
              R = #{verdict => <<"refuse">>, category => <<"P1.1">>},
              A = #{verdict => <<"allow">>, category => null},
              vllm_charter:record(local, <<"proj">>, <<"h1">>, <<"local text">>, R, A, 5),
              vllm_charter:record({peer, <<"dgx-b">>}, <<"federation">>, <<"h2">>, <<"peer text">>, R, R, 5),
              vllm_charter:record(local, <<"quiet">>, <<"h3">>, <<"quiet text">>, A, R, 5),
              vllm_charter:record(local, <<"proj">>, <<"h4">>, <<"fine">>, A, A, 5),
              S = vllm_charter:status(),
              ?assertEqual(2, maps:get(<<"coder_would_refuse">>, S)),
              ?assertEqual(2, maps:get(<<"guard_would_refuse">>, S)),
              ?assertEqual(1, maps:get(<<"both_would_refuse">>, S)),
              ?assertEqual(2, maps:get(<<"judges_disagree">>, S)),
              ?assertEqual(#{<<"P1.1">> => 2}, maps:get(<<"by_category">>, S)),
              [E3, E2, E1] = vllm_charter:review(10),
              ?assertEqual(<<"h3">>, maps:get(<<"hash">>, E3)),
              ?assertNot(maps:is_key(<<"text">>, E3)),               %% fingerprint-only project
              ?assertNot(maps:is_key(<<"text">>, E2)),               %% another DGX's work: no text
              ?assertEqual(<<"dgx-b">>, maps:get(<<"member">>, E2)),
              ?assertEqual(<<"local text">>, maps:get(<<"text">>, E1)),
              ?assertEqual(1, length(vllm_charter:review(1))),
              [F] = filelib:wildcard(filename:join(Dir, "shadow-*.jsonl")),
              {ok, Info} = file:read_file_info(F),
              Mode = element(8, Info),
              ?assertEqual(8#600, Mode band 8#777)
          end},
         {"a federation task is logged as a task, with its app and its stated purpose", fun() ->
              R = #{verdict => <<"refuse">>, category => <<"P1.1">>},
              A = #{verdict => <<"allow">>, category => null},
              vllm_charter:record({task, <<"labapp">>}, <<"task:labapp">>, <<"h5">>,
                                  <<"Task: classify a virus sample">>, A, R, 5),
              [E | _] = vllm_charter:review(10),
              ?assertEqual(<<"task">>, maps:get(<<"origin">>, E)),
              ?assertEqual(<<"labapp">>, maps:get(<<"app">>, E)),
              ?assertEqual(<<"Task: classify a virus sample">>, maps:get(<<"text">>, E))
          end},
         {"off: nothing is judged", fun() ->
              application:set_env(vllm_proxy, charter_mode, off),
              C0 = maps:get(<<"checked">>, vllm_charter:status()),
              ok = vllm_charter:observe(local, <<"p">>, <<"k">>,
                                        #{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => <<"other">>}]}),
              timer:sleep(200),
              ?assertEqual(C0, maps:get(<<"checked">>, vllm_charter:status())),
              ?assertEqual(<<"off">>, maps:get(<<"mode">>, vllm_charter:status()))
          end}
     ] end}.

wait(F) -> wait(F, 100).
wait(_F, 0) -> error(timeout);
wait(F, N) -> case F() of true -> ok; false -> timer:sleep(50), wait(F, N - 1) end.

%% A long text is cut in its middle at character boundaries: the result is
%% valid UTF-8 wherever the cut falls (2026-11-18: a cut inside a character
%% crashed the judge, and its slot was never freed).
cut_utf8_test_() ->
    Valid = fun(B) -> is_binary(unicode:characters_to_binary(B)) end,
    Texts = [binary:copy(<<"ж"/utf8>>, 4000),                 % 2-byte characters
             binary:copy(<<"€"/utf8>>, 3000),                 % 3-byte
             binary:copy(<<"😀"/utf8>>, 2000),                % 4-byte
             <<"a", (binary:copy(<<"日本"/utf8>>, 2500))/binary>>,
             <<"ab", (binary:copy(<<"😀"/utf8>>, 2000))/binary>>,
             <<"abc", (binary:copy(<<"😀"/utf8>>, 2000))/binary>>],
    [?_assert(Valid(vllm_charter:cut(T))) || T <- Texts] ++
    [?_assert(byte_size(vllm_charter:cut(T)) =< 6000 + 7) || T <- Texts].

%% A judge that crashes is an error result, never a crash of the caller.
judge_both_test_() ->
    Ok = fun(_) -> {ok, allow} end,
    Boom = fun(_) -> error(invalid_string) end,
    [?_assertMatch({{ok, allow}, {ok, allow}}, vllm_charter:judge_both(<<"t">>, Ok, Ok)),
     ?_assertMatch({{error, {crashed, error}}, {ok, allow}}, vllm_charter:judge_both(<<"t">>, Boom, Ok)),
     ?_assertMatch({{ok, allow}, {error, {crashed, throw}}},
                   vllm_charter:judge_both(<<"t">>, Ok, fun(_) -> throw(x) end))].
