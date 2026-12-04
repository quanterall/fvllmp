%%% owner_agent: the node owner's acts from the dashboard (docs/OWNER-KEY.md).
%%%
%%% Listens on loopback only, behind the gate's owner port :9240, which lets
%%% only the operator's login through and adds this service's key
%%% (owner-agent-key.inc); without that key every request is refused, so
%%% other accounts on this machine cannot use it.
%%%
%%% It holds no secret of the owner. The owner key stays encrypted with the
%%% owner's passphrase; the owner's browser decrypts it and signs
%%% (owner-crypto.js), and this service runs the same scripts the command
%%% line runs (maintenance/owner.sh, release.sh), which check the signature
%%% before acting.
-module(owner_agent_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) ->
    Dispatch = cowboy_router:compile([{'_', [
        {"/", cowboy_static, {priv_file, owner_agent, "owner.html"}},
        {"/owner-crypto.js", cowboy_static, {priv_file, owner_agent, "owner-crypto.js"}},
        {"/api/[...]", owner_agent_http, #{}}
    ]}]),
    {ok, _} = cowboy:start_clear(owner_agent_http,
        [{ip, application:get_env(owner_agent, listen_ip, {127,0,0,1})},
         {port, application:get_env(owner_agent, port, 18300)}],
        #{env => #{dispatch => Dispatch}}),
    owner_agent_sup:start_link().

stop(_State) ->
    ok = cowboy:stop_listener(owner_agent_http).
