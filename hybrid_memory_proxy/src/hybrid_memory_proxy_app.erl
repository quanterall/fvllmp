-module(hybrid_memory_proxy_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    io:format("Starting supervisor...~n"),
    case hybrid_memory_proxy_sup:start_link() of
        {ok, SupPid} ->
            io:format("Supervisor started with pid: ~p~n", [SupPid]),
            case hybrid_memory_proxy_http:start() of
                ok ->
                    io:format("HTTP server started~n"),
                    {ok, SupPid};
                Error ->
                    io:format("Failed to start HTTP server: ~p~n", [Error]),
                    exit(SupPid, shutdown),
                    {error, Error}
            end;
        Error ->
            io:format("Failed to start supervisor: ~p~n", [Error]),
            {error, Error}
    end.

stop(_State) ->
    io:format("Stopping HTTP server...~n"),
    hybrid_memory_proxy_http:stop(),
    io:format("Application stopping...~n"),
    ok.
