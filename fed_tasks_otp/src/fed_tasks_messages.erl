%%% fed_tasks_messages — messages for this node's applications, and a task's
%%% thread (docs/MESSAGES-DESIGN.md, M3).
%%%
%%% The messages live in this node's vllm-proxy (vllm_messages). The runner
%%% proves itself to it with the node's task key and names the application
%%% (x-fed-app), so an application sees only the messages to or from it.
%%%
%%% For an application, with its local token (Authorization: Bearer):
%%%   GET  /fed/messages[?box=in|out][&task=<its task id>]
%%%   POST /fed/messages {to_node?, to?, subject, body, task?, reply_to?}
%%%        task: the id of one of its tasks. The message is then about that
%%%        task, and goes by default to the owner of the node that runs it.
%%%   POST /fed/messages/read {ids}
%%% A message about a task names it as its sender knows it, {origin_node,
%%% origin_id}: this node and the task id for a task an application here
%%% sent; the sending node and its id for a task a partner sent here. Both
%%% nodes so show the same thread with the task (thread/1).
-module(fed_tasks_messages).

-export([init/2, thread/1, thread_key/1]).

init(Req0, State) ->
    Req = try route(cowboy_req:method(Req0), cowboy_req:path_info(Req0), fed_tasks_auth:source(Req0), Req0)
          catch C:R:St ->
                  logger:error("fed_tasks_messages: ~p:~p ~p", [C, R, St]),
                  fed_tasks_http:reply(500, #{<<"error">> => <<"internal error">>}, Req0)
          end,
    {ok, Req, State}.

route(_, _, Src, Req) when not is_tuple(Src); element(1, Src) =/= local ->
    fed_tasks_http:reply(401, #{<<"error">> => <<"an application's local token">>}, Req);
route(<<"GET">>, P, {local, App}, Req) when P =:= []; P =:= undefined ->
    Qs = maps:from_list(cowboy_req:parse_qs(Req)),
    Box = case maps:get(<<"box">>, Qs, <<"all">>) of B when B =:= <<"in">>; B =:= <<"out">> -> B; _ -> <<"all">> end,
    case maps:get(<<"task">>, Qs, undefined) of
        undefined -> relay_answer(proxy(get, "?box=" ++ binary_to_list(Box), App, undefined), Req);
        Id ->
            case own_task(App, Id) of
                {ok, T} ->
                    {N, I} = thread_key(T),
                    relay_answer(proxy(get, "?task_node=" ++ uri(N) ++ "&task_id=" ++ uri(I), App, undefined), Req);
                error -> fed_tasks_http:reply(404, #{<<"error">> => <<"no such task">>}, Req)
            end
    end;
route(<<"POST">>, P, {local, App}, Req0) when P =:= []; P =:= undefined ->
    {ok, Body, Req} = cowboy_req:read_body(Req0, #{length => 131072}),
    case catch jiffy:decode(Body, [return_maps]) of
        M when is_map(M) ->
            case about_task(App, M) of
                {ok, M1} -> relay_answer(proxy(post, "", App, M1), Req);
                {error, Why} -> fed_tasks_http:reply(400, #{<<"error">> => Why}, Req)
            end;
        _ -> fed_tasks_http:reply(400, #{<<"error">> => <<"JSON, please">>}, Req)
    end;
route(<<"POST">>, [<<"read">>], {local, App}, Req0) ->
    {ok, Body, Req} = cowboy_req:read_body(Req0, #{length => 65536}),
    case catch jiffy:decode(Body, [return_maps]) of
        #{<<"ids">> := Ids} when is_list(Ids) -> relay_answer(proxy(post, "/read", App, #{<<"ids">> => Ids}), Req);
        _ -> fed_tasks_http:reply(400, #{<<"error">> => <<"{\"ids\": [...]}, please">>}, Req)
    end;
route(_, _, _, Req) ->
    fed_tasks_http:reply(404, #{<<"error">> => <<"not found">>}, Req).

%% A message about one of the application's tasks: the task named as its
%% sender knows it, and by default to the owner of the node that runs it.
about_task(App, #{<<"task">> := Id} = M) when is_binary(Id) ->
    case own_task(App, Id) of
        error -> {error, <<"no such task of this application">>};
        {ok, T} ->
            {N, I} = thread_key(T),
            Runs = case T of
                       #{<<"_placement">> := #{<<"peer">> := P}} -> P;
                       #{<<"usage">> := #{<<"ran_on">> := P}} -> P;
                       _ -> undefined
                   end,
            ToNode = maps:get(<<"to_node">>, M, Runs),
            case ToNode of
                undefined -> {error, <<"the task runs here: name to_node">>};
                _ -> {ok, M#{<<"task">> => #{<<"origin_node">> => N, <<"origin_id">> => I},
                             <<"to_node">> => ToNode, <<"to">> => maps:get(<<"to">>, M, <<"owner">>)}}
            end
    end;
about_task(_App, #{<<"task">> := _}) ->
    {error, <<"task: one of this application's task ids">>};
about_task(_App, M) ->
    case maps:is_key(<<"to_node">>, M) of
        true -> {ok, M#{<<"to">> => maps:get(<<"to">>, M, <<"owner">>)}};
        false -> {error, <<"to_node, or a task">>}
    end.

own_task(App, Id) ->
    case fed_tasks_store:valid_id(Id) andalso fed_tasks_store:load(Id) of
        #{<<"_source">> := #{<<"kind">> := <<"local">>, <<"app">> := App}} = T -> {ok, T};
        _ -> error
    end.

%% thread_key(Task) -> {OriginNode, OriginId}: the task as its sender knows it.
thread_key(#{<<"id">> := Id, <<"_source">> := #{<<"kind">> := <<"local">>}}) ->
    {fed_tasks_http:node_name(), Id};
thread_key(#{<<"id">> := Id, <<"_source">> := #{<<"kind">> := <<"peer">>, <<"member">> := M}} = T) ->
    {M, maps:get(<<"fvllmp_origin">>, maps:get(<<"tags">>, T, #{}), Id)}.

%% thread(Task) -> [Message]: the task's messages, both directions (for the
%% owner's page; the runner reads them without naming an application).
thread(T) ->
    {N, I} = thread_key(T),
    case proxy(get, "?task_node=" ++ uri(N) ++ "&task_id=" ++ uri(I), undefined, undefined) of
        {200, #{<<"messages">> := L}} -> L;
        _ -> []
    end.

%% ── this node's vllm-proxy ──────────────────────────────────────────────────

proxy(Method, Suffix, App, Body) ->
    Url = re:replace(application:get_env(fed_tasks, forward_url, "http://127.0.0.1:18002/fed-forward"),
                     "/fed-forward/?$", "/messages", [{return, list}]) ++ Suffix,
    H = [{"x-fed-tasks-key", binary_to_list(fed_tasks_auth:key())}]
        ++ [{"x-fed-app", binary_to_list(App)} || is_binary(App)],
    R = case Method of
            get -> httpc:request(get, {Url, H}, [{timeout, 70000}], [{body_format, binary}]);
            post -> httpc:request(post, {Url, H, "application/json", jiffy:encode(Body, [force_utf8])},
                                  [{timeout, 70000}], [{body_format, binary}])
        end,
    case R of
        {ok, {{_, Code, _}, _, B}} -> {Code, try jiffy:decode(B, [return_maps]) catch _:_ -> #{} end};
        _ -> {502, #{<<"error">> => <<"this node's vllm-proxy did not answer">>}}
    end.

relay_answer({Code, Map}, Req) -> fed_tasks_http:reply(Code, Map, Req).

uri(B) -> uri_string:quote(binary_to_list(B)).
