-module(fed_tasks_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 5, period => 60},
          [#{id => fed_tasks_sched, start => {fed_tasks_sched, start_link, []},
             restart => permanent, shutdown => 5000, type => worker}]}}.
