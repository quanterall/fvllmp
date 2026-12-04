-module(stack_dashboard_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    io:format("Stack Dashboard application starting~n"),
    case stack_dashboard_sup:start_link() of
        {ok, Pid} ->
            io:format("Stack Dashboard supervisor started~n"),
            {ok, Pid};
        Error ->
            io:format("Failed to start Stack Dashboard supervisor: ~p~n", [Error]),
            Error
    end.

stop(_State) ->
    io:format("Stack Dashboard application stopping~n"),
    ok.
