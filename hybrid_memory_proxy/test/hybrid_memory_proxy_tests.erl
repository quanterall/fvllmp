-module(hybrid_memory_proxy_tests).
-behaviour(gen_server).

-export([start_link/0, stop/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-export([test_add_memory/0, test_search_memory/0, test_hybrid_search/0]).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

stop() ->
    gen_server:stop(?MODULE).

test_add_memory() ->
    io:format("Testing add_memory...~n"),
    Messages = [
        #{<<"role">> => <<"user">>, <<"content">> => <<"Test message 1">>},
        #{<<"role">> => <<"assistant">>, <<"content">> => <<"Response 1">>}
    ],
    UserId = <<"test_user_001">>,
    %% BUG FIX: this called hybrid_memory_proxy_http:add_memory/2, which
    %% never existed — the HTTP module only exports cowboy callbacks.
    %% add_memory/2 lives on routing_manager, which is what's actually
    %% under test here. Calling the nonexistent function crashed with
    %% {noproc, ...} and took the whole node down (see the erl_crash.dump
    %% that shipped alongside this test file).
    case routing_manager:add_memory(UserId, Messages) of
        {ok, _Response} ->
            io:format("✓ add_memory test passed~n"),
            true;
        {error, Error} ->
            io:format("✗ add_memory test failed: ~p~n", [Error]),
            false
    end.

test_search_memory() ->
    io:format("Testing search_memory...~n"),
    UserId = <<"test_user_001">>,
    Query = <<"test">>,
    case routing_manager:search_memory(UserId, Query) of
        {ok, _Response} ->
            io:format("✓ search_memory test passed~n"),
            true;
        {error, Error} ->
            io:format("✗ search_memory test failed: ~p~n", [Error]),
            false
    end.

test_hybrid_search() ->
    io:format("Testing hybrid_search...~n"),
    UserId = <<"test_user_001">>,
    Query = <<"test">>,
    case routing_manager:hybrid_search(UserId, Query) of
        {ok, Response} ->
            io:format("✓ hybrid_search test passed~n"),
            io:format("Response: ~p~n", [Response]),
            true;
        {error, Error} ->
            io:format("✗ hybrid_search test failed: ~p~n", [Error]),
            false
    end.

init([]) ->
    {ok, #{}}.

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.
