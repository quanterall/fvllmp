-module(stack_dashboard_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{strategy => one_for_one, intensity => 10, period => 60},
    Children = [
        %% Before the HTTP listener, so /api/trace/event always has its table.
        #{
            id => stack_dashboard_traces,
            start => {stack_dashboard_traces, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [stack_dashboard_traces]
        },
        #{
            id => stack_dashboard_http,
            start => {stack_dashboard_http, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [stack_dashboard_http]
        },
        #{
            id => stack_dashboard_tests,
            start => {stack_dashboard_tests, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [stack_dashboard_tests]
        }
    ],
    {ok, {SupFlags, Children}}.
