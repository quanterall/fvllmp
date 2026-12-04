%%% fed_tasks_http — the GA4GH TES subset (docs/TASKS-INTERFACE.md).
%%%
%%%   GET  /ga4gh/tes/v1/service-info
%%%   POST /ga4gh/tes/v1/tasks                  -> {"id": ...}
%%%   GET  /ga4gh/tes/v1/tasks[?view=...]        the caller's tasks
%%%   GET  /ga4gh/tes/v1/tasks/{id}[?view=MINIMAL|BASIC|FULL]
%%%   POST /ga4gh/tes/v1/tasks/{id}:cancel
%%%   GET  /fed/usage                            the caller's usage here
%%%
%%% Callers (fed_tasks_auth): a local application with its token, or a peer
%%% node through its gate. Each sees only its own tasks.
-module(fed_tasks_http).
-behaviour(cowboy_handler).

-export([init/2, reply/3, service_info/1, view/2, node_name/0]).

init(Req0, State) ->
    Path = cowboy_req:path(Req0),
    Method = cowboy_req:method(Req0),
    Req = try
              route(Method, Path, fed_tasks_auth:source(Req0), Req0)
          catch C:R:St ->
              logger:error("fed_tasks_http ~s ~s: ~p:~p ~p", [Method, Path, C, R, St]),
              reply(500, #{<<"error">> => <<"internal error">>}, Req0)
          end,
    {ok, Req, State}.

route(_, _, {refused, M, charter}, Req) ->
    reply(403, #{<<"error">> => <<"charter">>, <<"message">> =>
                 <<M/binary, "'s owner has not signed a charter version this node's owner signed: no tasks">>}, Req);
route(<<"GET">>, <<"/ga4gh/tes/v1/service-info">>, Src, Req) when Src =/= undefined ->
    reply(200, service_info(Src), Req);
route(_, _, undefined, Req) ->
    reply(401, #{<<"error">> => <<"no identity: a local token, or a peer through its gate">>}, Req);
route(_, _, owner, Req) ->
    reply(404, #{<<"error">> => <<"the owner uses the owner port">>}, Req);
route(<<"GET">>, <<"/fed/usage">>, Src, Req) ->
    reply(200, fed_tasks_usage:of_source(fed_tasks_auth:source_map(Src)), Req);
route(<<"POST">>, <<"/ga4gh/tes/v1/tasks">>, Src, Req0) ->
    Limit = application:get_env(fed_tasks, body_limit, 4194304),
    case read_body(Req0, Limit) of
        {too_large, Req} -> reply(413, #{<<"error">> => <<"request body too large">>}, Req);
        {ok, Body, Req} ->
            case catch jiffy:decode(Body, [return_maps]) of
                Task when is_map(Task) ->
                    %% The owner's policy first (cheap), then the charter,
                    %% here in the request's process: the judge may take
                    %% seconds, and the scheduler must never wait for it.
                    Charter = case fed_tasks_policy:check(Src, Task) of
                                  {ok, _} -> fed_tasks_charter:check(Src, Task);
                                  _ -> allow   % refused by the policy below, unjudged
                              end,
                    case Charter of
                        {refuse, Msg, CheckId} ->
                            reply(403, #{<<"error">> => <<"charter">>, <<"message">> => Msg,
                                         <<"check_id">> => CheckId}, Req);
                        {unavailable, Msg} ->
                            reply(503, #{<<"error">> => <<"charter_unavailable">>, <<"message">> => Msg}, Req);
                        allow ->
                            case fed_tasks_sched:create(Src, Task) of
                                {ok, Id} -> reply(200, #{<<"id">> => Id}, Req);
                                {refused, Why} -> reply(403, #{<<"error">> => Why}, Req)
                            end
                    end;
                _ -> reply(400, #{<<"error">> => <<"body is not a JSON object">>}, Req)
            end
    end;
route(<<"GET">>, <<"/ga4gh/tes/v1/tasks">>, Src, Req) ->
    V = level(Req),
    reply(200, #{<<"tasks">> => [view(T, V) || T <- fed_tasks_store:all(), mine(Src, T)]}, Req);
route(Method, <<"/ga4gh/tes/v1/tasks/", Rest/binary>>, Src, Req) ->
    case {Method, binary:split(Rest, <<":">>)} of
        {<<"GET">>, [Id]} ->
            case fed_tasks_store:load(Id) of
                T when is_map(T) -> case mine(Src, T) of
                                        true -> reply(200, view(T, level(Req)), Req);
                                        false -> reply(404, #{<<"error">> => <<"no such task">>}, Req)
                                    end;
                _ -> reply(404, #{<<"error">> => <<"no such task">>}, Req)
            end;
        {<<"POST">>, [Id, <<"cancel">>]} ->
            case fed_tasks_store:valid_id(Id) andalso fed_tasks_sched:cancel(Src, Id) of
                ok -> reply(200, #{}, Req);
                _ -> reply(404, #{<<"error">> => <<"no such task">>}, Req)
            end;
        _ -> reply(404, #{<<"error">> => <<"not found">>}, Req)
    end;
route(_, _, _, Req) ->
    reply(404, #{<<"error">> => <<"not found">>}, Req).

mine(Src, #{<<"_source">> := S}) ->
    case {Src, S} of
        {{local, A}, #{<<"kind">> := <<"local">>, <<"app">> := A}} -> true;
        {{peer, M, _}, #{<<"kind">> := <<"peer">>, <<"member">> := M}} -> true;
        _ -> false
    end;
mine(_, _) -> false.

level(Req) ->
    case lists:keyfind(<<"view">>, 1, cowboy_req:parse_qs(Req)) of
        {_, V} when V =:= <<"BASIC">>; V =:= <<"FULL">> -> V;
        _ -> <<"MINIMAL">>
    end.

view(#{<<"id">> := Id, <<"state">> := S}, <<"MINIMAL">>) ->
    #{<<"id">> => Id, <<"state">> => S};
view(T, Level) ->
    Pub = maps:filter(fun(<<"_", _/binary>>, _) -> false; (_, _) -> true end, T),
    case Level of
        <<"FULL">> -> Pub;
        <<"BASIC">> ->
            Logs = [L#{<<"logs">> => [maps:without([<<"stdout">>, <<"stderr">>], E) || E <- maps:get(<<"logs">>, L, [])]}
                    || L <- maps:get(<<"logs">>, Pub, [])],
            (maps:remove(<<"inputs">>, Pub))#{<<"logs">> => Logs}
    end.

%% What this node offers the caller (discovery): whether it takes the
%% caller's tasks, the images it allows the caller, and room now.
service_info(Src) ->
    Pol = fed_tasks_policy:read(),
    Rules = case Src of
                owner -> #{};
                _ -> case fed_tasks_policy:rules(Src) of M when is_map(M) -> M; _ -> #{} end
            end,
    Node = node_name(),
    Max = fed_tasks_policy:num(<<"max_concurrent">>, Pol),
    Running = length(fed_tasks_sched:running()),
    KeepFree = case maps:get(<<"keep_free_gb">>, Pol, 16) of K when is_number(K) -> K; _ -> 16 end,
    #{<<"id">> => <<"fvllmp.", Node/binary, ".tes">>,
      <<"name">> => <<"FVLLMP federation tasks on ", Node/binary>>,
      <<"type">> => #{<<"group">> => <<"org.ga4gh">>, <<"artifact">> => <<"tes">>, <<"version">> => <<"1.1.0">>},
      <<"organization">> => #{<<"name">> => <<"FVLLMP federation">>, <<"url">> => <<"https://fvllmp.invalid">>},
      <<"version">> => <<"0.2.0">>, <<"storage">> => [<<"sha256:">>],
      <<"fvllmp">> => #{<<"accepting">> => Rules =/= #{}, <<"node">> => Node,
                        <<"node_label">> => fed_tasks_policy:node_label(Node),
                        <<"arch">> => list_to_binary(erlang:system_info(system_architecture)),
                        <<"images">> => maps:get(<<"images">>, Rules, []),
                        <<"federate">> => maps:get(<<"federate">>, Rules, false),
                        <<"max_concurrent">> => Max, <<"running">> => Running,
                        <<"free_slots">> => max(0, Max - Running),
                        <<"room_gb">> => max(0, round(fed_tasks_sched:mem_available_gb() - KeepFree)),
                        <<"gpu">> => false, <<"network_default">> => false}}.

node_name() ->
    case application:get_env(fed_tasks, node_name, undefined) of
        undefined -> {ok, H} = inet:gethostname(), list_to_binary(H);
        N -> iolist_to_binary(N)
    end.

read_body(Req, Limit) -> read_body(Req, Limit, []).
read_body(Req0, Limit, Acc) ->
    {More, Data, Req} = cowboy_req:read_body(Req0, #{length => 1048576}),
    Acc1 = [Acc, Data],
    case iolist_size(Acc1) > Limit of
        true -> {too_large, Req};
        false when More =:= more -> read_body(Req, Limit, Acc1);
        false -> {ok, iolist_to_binary(Acc1), Req}
    end.

reply(Code, Body, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>}, jiffy:encode(Body, [force_utf8]), Req).
