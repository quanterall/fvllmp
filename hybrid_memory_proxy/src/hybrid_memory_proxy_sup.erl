-module(hybrid_memory_proxy_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy => one_for_one,
        intensity => 5,
        period => 10
    },
    
    TaskMemoryChild = #{
        id => task_memory_store,
        start => {task_memory_store, start_link, []},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [task_memory_store]
    },

    MqttChild = #{
        id => hybrid_memory_proxy_mqtt,
        start => {hybrid_memory_proxy_mqtt, start_link, []},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [hybrid_memory_proxy_mqtt]
    },
    
    RoutingChild = #{
        id => routing_manager,
        start => {routing_manager, start_link, []},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [routing_manager]
    },

    McpChild = #{
        id => mcp_server,
        start => {mcp_server, start_link, []},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [mcp_server]
    },

    ChildSpecs = [TaskMemoryChild, MqttChild, RoutingChild, McpChild],
    {ok, {SupFlags, ChildSpecs}}.
