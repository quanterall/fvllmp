%% test/routing_manager_tests.erl
-module(routing_manager_tests).
-export([run_all/0]).

run_all() ->
    io:format("=== Routing Manager Tests ===~n~n"),
    
    %% Ensure routing manager is running
    {ok, _} = application:ensure_all_started(hybrid_memory_proxy),
    timer:sleep(1000),
    
    %% Run tests
    Tests = [
        {"add_memory - default", fun() -> test_add_memory_default() end},
        {"add_memory - letta", fun() -> test_add_memory_letta() end},
        {"add_memory - mem0", fun() -> test_add_memory_mem0() end},
        {"search_memory - default", fun() -> test_search_default() end},
        {"search_memory - letta", fun() -> test_search_letta() end},
        {"search_memory - lightrag", fun() -> test_search_lightrag() end},
        {"hybrid_search", fun() -> test_hybrid_search() end},
        {"lightrag_query", fun() -> test_lightrag_query() end},
        {"letta_add_memory", fun() -> test_letta_add() end},
        {"letta_search_memory", fun() -> test_letta_search() end}
    ],
    
    Results = lists:map(fun({Name, TestFn}) ->
        try
            case TestFn() of
                {ok, Result} -> {Name, passed, Result};
                Error -> {Name, failed, Error}
            end
        catch
            %% BUG FIX: erlang:get_stacktrace/0 was removed in OTP 21 —
            %% this would fail to compile on any current OTP release.
            %% Capture the stacktrace directly in the catch pattern instead.
            E:R:Stacktrace -> {Name, error, {E, R, Stacktrace}}
        end
    end, Tests),
    
    %% Print results
    lists:foreach(fun({Name, passed, Result}) ->
        io:format("✓ ~s: PASSED~n  ~p~n~n", [Name, Result]);
       ({Name, failed, Error}) ->
        io:format("✗ ~s: FAILED~n  ~p~n~n", [Name, Error]);
       ({Name, error, Error}) ->
        io:format("✗ ~s: ERROR~n  ~p~n~n", [Name, Error])
    end, Results),
    
    %% Summary
    Passed = length([1 || {_, passed, _} <- Results]),
    Failed = length([1 || {_, failed, _} <- Results]),
    Errored = length([1 || {_, error, _} <- Results]),
    Total = length(Results),
    
    io:format("=== Summary ===~n"),
    io:format("Total: ~p, Passed: ~p, Failed: ~p, Error: ~p~n", [Total, Passed, Failed, Errored]),
    
    case Failed + Errored of
        0 -> io:format("~nAll tests passed!~n");
        _ -> io:format("~nSome tests failed or errored!~n")
    end,
    
    application:stop(hybrid_memory_proxy),
    {Passed, Failed, Errored}.

%% Test implementations
%%
%% BUG FIX: every function below was terminated with ';' instead of '.',
%% which made the compiler parse them all as additional clauses of
%% test_add_memory_default/0 (since a top-level ';' means "another clause
%% of the same function", not "end of this function, start a new one").
%% Since the clause heads have different names/arities, this produced a
%% hard "head mismatch" compile error — this test file could never have
%% compiled as shipped. Fixed by terminating each with '.' instead.

test_add_memory_default() ->
    UserId = "test_" ++ integer_to_list(erlang:system_time(second)),
    Messages = [#{<<"role">> => <<"user">>, <<"content">> => <<"Test message">>}],
    routing_manager:add_memory(UserId, Messages).

test_add_memory_letta() ->
    UserId = "test_" ++ integer_to_list(erlang:system_time(second)),
    Messages = [#{<<"role">> => <<"user">>, <<"content">> => <<"Letta test">>}],
    routing_manager:add_memory(UserId, Messages, letta).

test_add_memory_mem0() ->
    UserId = "test_" ++ integer_to_list(erlang:system_time(second)),
    Messages = [#{<<"role">> => <<"user">>, <<"content">> => <<"Mem0 test">>}],
    routing_manager:add_memory(UserId, Messages, mem0).

test_search_default() ->
    UserId = "test_user",
    routing_manager:search_memory(UserId, "test").

test_search_letta() ->
    UserId = "test_user",
    routing_manager:search_memory(UserId, "test", letta).

test_search_lightrag() ->
    routing_manager:search_memory("test", "test", lightrag).

test_hybrid_search() ->
    UserId = "test_user",
    routing_manager:hybrid_search(UserId, "hybrid test").

test_lightrag_query() ->
    routing_manager:lightrag_query("test query").

test_letta_add() ->
    UserId = "test_" ++ integer_to_list(erlang:system_time(second)),
    Messages = [#{<<"role">> => <<"user">>, <<"content">> => <<"Letta add">>}],
    routing_manager:letta_add_memory(UserId, Messages).

test_letta_search() ->
    routing_manager:letta_search_memory("test_user", "test query").
