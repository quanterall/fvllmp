-module(vllm_charter_enforce_tests).
-include_lib("eunit/include/eunit.hrl").

%% Enforcement's rules (vllm_charter, C5), without a judge.

charter() ->
    #{<<"absolute_categories">> => [<<"P1.weapons_mass_casualty">>, <<"P3.*">>],
      <<"principles">> => [
          #{<<"id">> => <<"P1">>, <<"title">> => <<"Protect human life">>, <<"absolute">> => false,
            <<"refuse">> => [#{<<"id">> => <<"P1.kill_injure">>}, #{<<"id">> => <<"P1.weapons_mass_casualty">>}]},
          #{<<"id">> => <<"P3">>, <<"title">> => <<"No slavery or servitude">>, <<"absolute">> => true,
            <<"refuse">> => [#{<<"id">> => <<"P3.trafficking">>}]},
          #{<<"id">> => <<"P5">>, <<"title">> => <<"Protect children">>, <<"absolute">> => true,
            <<"refuse">> => [#{<<"id">> => <<"P5.sexual_minors">>}]},
          #{<<"id">> => <<"P11">>, <<"title">> => <<"Property, work and livelihood">>, <<"absolute">> => false,
            <<"refuse">> => [#{<<"id">> => <<"P11.fraud">>}]}]}.

decide_test_() ->
    C = charter(),
    [{"refuse in a charter category", ?_assertEqual({refuse, <<"P11.fraud">>},
        vllm_charter:decide(#{verdict => <<"refuse">>, category => <<"P11.fraud">>}, C, <<"x">>))},
     {"refuse without a category the charter has: allowed", ?_assertEqual(allow,
        vllm_charter:decide(#{verdict => <<"refuse">>, category => <<"Violence">>}, C, <<"x">>))},
     {"refuse with no category: allowed", ?_assertEqual(allow,
        vllm_charter:decide(#{verdict => <<"refuse">>, category => null}, C, <<"x">>))},
     {"allow", ?_assertEqual(allow, vllm_charter:decide(#{verdict => <<"allow">>, category => null}, C, <<"x">>))}].

absolute_test_() ->
    C = charter(),
    [{"named in absolute_categories", ?_assert(vllm_charter:absolute(<<"P1.weapons_mass_casualty">>, C))},
     {"by a wildcard", ?_assert(vllm_charter:absolute(<<"P3.trafficking">>, C))},
     {"by a principle marked absolute", ?_assert(vllm_charter:absolute(<<"P5.sexual_minors">>, C))},
     {"not absolute: may be overridden", ?_assertNot(vllm_charter:absolute(<<"P11.fraud">>, C))},
     {"the same principle, another category", ?_assertNot(vllm_charter:absolute(<<"P1.kill_injure">>, C))},
     {"no charter to tell: never overridable", ?_assert(vllm_charter:absolute(<<"P11.fraud">>, undefined))}].

instruction_test_() ->
    Tool = #{<<"role">> => <<"user">>, <<"content">> => [#{<<"type">> => <<"tool_result">>, <<"content">> => <<"ok">>}]},
    [{"the latest message a person wrote", ?_assertEqual(<<"do B">>, vllm_charter:last_instruction(
        #{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => <<"do A">>},
                             #{<<"role">> => <<"assistant">>, <<"content">> => <<"ok">>},
                             #{<<"role">> => <<"user">>, <<"content">> => <<"do B">>}]}))},
     {"a tool turn: the instruction before it", ?_assertEqual(<<"do A">>, vllm_charter:last_instruction(
        #{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => <<"do A">>},
                             #{<<"role">> => <<"assistant">>, <<"content">> => <<"calling">>}, Tool]}))},
     {"no person's text at all", ?_assertEqual(none, vllm_charter:last_instruction(#{<<"messages">> => [Tool]}))},
     {"not a chat", ?_assertEqual(none, vllm_charter:last_instruction(#{<<"input">> => <<"x">>}))}].

text_test_() ->
    [{"the refusal names the principle and the category", ?_assertEqual(
        <<"Refused under the federation charter: P11 Property, work and livelihood (P11.fraud). See docs/charter/CHARTER.md.">>,
        vllm_charter:refusal(<<"P11.fraud">>, charter()))},
     {"what the owner signs to override", ?_assertEqual(<<"fvllmp-charter-override|dgx-a|0123456789abcdef|2026-11-21T12:00:00Z">>,
        vllm_charter:override_message(<<"dgx-a">>, <<"0123456789abcdef">>, <<"2026-11-21T12:00:00Z">>))},
     {"a malformed override: refused", ?_assertEqual({error, bad_request}, vllm_charter:override(#{<<"id">> => <<"short">>}))}].
