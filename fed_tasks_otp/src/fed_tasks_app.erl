-module(fed_tasks_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) ->
    Dispatch = cowboy_router:compile([{'_', [
        {"/ga4gh/tes/v1/[...]", fed_tasks_http, #{}},
        {"/fed/data/sha256/:hex", fed_tasks_data, #{}},
        {"/fed/usage", fed_tasks_http, #{}},
        %% Messages for this node's applications (docs/MESSAGES-DESIGN.md, M3).
        {"/fed/messages/[...]", fed_tasks_messages, #{}}
    ]}]),
    Ip = application:get_env(fed_tasks, listen_ip, {127, 0, 0, 1}),
    Port = application:get_env(fed_tasks, port, 18100),
    {ok, _} = cowboy:start_clear(fed_tasks_listener, [{ip, Ip}, {port, Port}],
                                 #{env => #{dispatch => Dispatch}}),
    %% The owner's page and controls, behind the gate's owner port.
    Owner = cowboy_router:compile([{'_', [
        {"/owner/", fed_tasks_owner, #{}},
        {"/owner/api/[...]", fed_tasks_owner, #{}}
    ]}]),
    {ok, _} = cowboy:start_clear(fed_tasks_owner_listener,
                                 [{ip, Ip}, {port, application:get_env(fed_tasks, owner_port, 18101)}],
                                 #{env => #{dispatch => Owner}}),
    logger:notice("fed_tasks: listening on ~p:~p, policy ~s", [Ip, Port,
        application:get_env(fed_tasks, policy_file, "")]),
    fed_tasks_sup:start_link().

stop(_State) ->
    cowboy:stop_listener(fed_tasks_owner_listener),
    cowboy:stop_listener(fed_tasks_listener).
