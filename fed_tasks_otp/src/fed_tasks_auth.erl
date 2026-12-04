%%% fed_tasks_auth — who is asking (docs/TASKS-DESIGN.md: node-to-node trust).
%%%
%%%   {local, App}            an application on THIS node, by its local token
%%%                           (Authorization: Bearer <token>; fed_tasks_local)
%%%   {peer, Member, Label}   another federation node, as its gate on this
%%%                           host authenticated it (pinned certificate +
%%%                           member token): the gate adds this node's task
%%%                           key and x-fed-member. Label: the application
%%%                           name the peer gave (x-fed-app), for accounting
%%%   owner                   this node's owner, through the gate's owner port
%%%                           (operator login; the gate adds the key and
%%%                           x-fed-owner)
%%%
%%% The task key proves the gate: anything else on this host can reach the
%%% runner's loopback port, but not claim to be a peer or the owner.
-module(fed_tasks_auth).

-export([source/1, key_ok/1, key/0, source_map/1]).

source(Req) ->
    Key = cowboy_req:header(<<"x-fed-tasks-key">>, Req),
    case {key_ok(Key), cowboy_req:header(<<"x-fed-owner">>, Req),
          cowboy_req:header(<<"x-fed-member">>, Req), bearer(Req)} of
        {true, <<"1">>, _, _} -> owner;
        {true, _, M, _} when is_binary(M) ->
            case name_ok(M) andalso charter_ok(M) of
                true -> {peer, M, label(cowboy_req:header(<<"x-fed-app">>, Req, <<>>))};
                false -> case name_ok(M) of
                             true -> {refused, M, charter};
                             false -> undefined
                         end
            end;
        {_, _, _, Token} when is_binary(Token) ->
            case fed_tasks_local:verify(Token) of
                {ok, App} -> {local, App};
                error -> undefined
            end;
        _ -> undefined
    end.

%% charter_ok(Member): has the member's owner signed a charter version this
%% node's owner signed? Asked of this node's vllm-proxy, which checks it on
%% every model request too (vllm_charter_accept); no answer: no.
-ifdef(TEST).
%% Tests: no vllm-proxy to ask; test_charter_refused lists who is refused.
charter_ok(M) -> not lists:member(M, application:get_env(fed_tasks, test_charter_refused, [])).
-else.
charter_ok(M) ->
    Url = re:replace(application:get_env(fed_tasks, forward_url, "http://127.0.0.1:18002/fed-forward"),
                     "/fed-forward/?$", "/fed-forward/_charter/", [{return, list}]) ++ binary_to_list(M),
    case catch httpc:request(get, {Url, [{"x-fed-tasks-key", binary_to_list(key())}]},
                             [{timeout, 3000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} ->
            case catch jiffy:decode(Body, [return_maps]) of
                #{<<"charter_ok">> := true} -> true;
                _ -> false
            end;
        _ -> false
    end.
-endif.

%% For task records and views.
source_map({local, App}) -> #{<<"kind">> => <<"local">>, <<"app">> => App};
source_map({peer, M, Label}) -> #{<<"kind">> => <<"peer">>, <<"member">> => M, <<"app">> => Label}.

bearer(Req) ->
    case cowboy_req:header(<<"authorization">>, Req) of
        <<"Bearer ", T/binary>> -> string:trim(T);
        _ -> undefined
    end.

label(L) ->
    case name_ok(L) of true -> L; false -> <<>> end.

name_ok(N) when is_binary(N) -> re:run(N, <<"^[a-z0-9][a-z0-9._-]{0,63}$">>) =/= nomatch;
name_ok(_) -> false.

%% key() -> the node's task key (raw), or undefined.
key() ->
    case file:read_file(application:get_env(fed_tasks, key_file, "/srv/fed-tasks/node-key")) of
        {ok, K} -> case string:trim(K) of <<>> -> undefined; T -> T end;
        _ -> undefined
    end.

key_ok(undefined) -> false;
key_ok(Given) ->
    case key() of
        undefined -> false;
        K -> byte_size(K) =:= byte_size(Given) andalso crypto:hash_equals(K, Given)
    end.
