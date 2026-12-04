%% test/run_tests.erl
-module(run_tests).
-export([main/0]).

main() ->
    io:format("Starting hybrid_memory_proxy tests...~n~n"),
    
    %% Start the application
    io:format("=== Starting hybrid_memory_proxy application ===~n"),
    {ok, _} = application:ensure_all_started(hybrid_memory_proxy),
    io:format("Application started successfully~n~n"),
    
    timer:sleep(2000),
    
    %% Run tests
    io:format("=== Running Tests ===~n~n"),
    
    TestResults = [
        {"Health Check", health_check()},
        {"Mem0 Add Memory", mem0_add_memory_test()},
        {"Mem0 Search Memory", mem0_search_test()},
        {"Hybrid Search", hybrid_search_test()},
        {"Letta Integration", letta_test()},
        {"LightRAG Integration", lightrag_test()}
    ],
    
    %% Print results
    io:format("=== Test Results ===~n"),
    lists:foreach(fun({Name, {passed, Result}}) ->
        io:format("✓ ~s: PASSED~n  Result: ~p~n~n", [Name, Result]);
       ({Name, {failed, Error}}) ->
        io:format("✗ ~s: FAILED~n  Error: ~p~n~n", [Name, Error])
    end, TestResults),
    
    %% Summary
    Passed = length([1 || {_, {passed, _}} <- TestResults]),
    Failed = length([1 || {_, {failed, _}} <- TestResults]),
    Total = length(TestResults),
    
    io:format("=== Summary ===~n"),
    io:format("Total: ~p, Passed: ~p, Failed: ~p~n", [Total, Passed, Failed]),
    
    %% Stop application
    application:stop(hybrid_memory_proxy),
    
    case Failed of
        0 -> 
            io:format("~nAll tests passed!~n"),
            halt(0);
        _ ->
            io:format("~nSome tests failed!~n"),
            halt(1)
    end.

%% Test functions

health_check() ->
    case routing_manager:hybrid_search("test_user", "health check") of
        {ok, _} -> {passed, "Routing manager initialized"};
        Error -> {failed, Error}
    end.

mem0_add_memory_test() ->
    UserId = "test_user_" ++ integer_to_list(erlang:system_time(second)),
    Messages = [#{
        <<"role">> => <<"user">>,
        <<"content">> => <<"Test memory content">>
    }],
    
    case hybrid_memory_proxy_http:add_memory(UserId, Messages) of
        {ok, Result} -> {passed, Result};
        Error -> {failed, Error}
    end.

mem0_search_test() ->
    UserId = "test_user",
    Query = "test",
    
    case hybrid_memory_proxy_http:search_memory(UserId, Query) of
        {ok, Result} -> {passed, Result};
        Error -> {failed, Error}
    end.

hybrid_search_test() ->
    UserId = "test_user",
    Query = "hybrid search test",
    
    case hybrid_memory_proxy_http:hybrid_search(UserId, Query) of
        {ok, Result} -> {passed, #{<<"backends">> => maps:keys(Result)}};
        Error -> {failed, Error}
    end.

letta_test() ->
    UserId = "test_user",
    Messages = [#{
        <<"role">> => <<"user">>,
        <<"content">> => <<"Letta test message">>
    }],
    
    case routing_manager:letta_add_memory(UserId, Messages) of
        {ok, Result} -> {passed, Result};
        Error -> {failed, Error}
    end.

lightrag_test() ->
    Query = "test query",
    
    case routing_manager:lightrag_query(Query) of
        {ok, Result} -> {passed, Result};
        Error -> {failed, Error}
    end.
