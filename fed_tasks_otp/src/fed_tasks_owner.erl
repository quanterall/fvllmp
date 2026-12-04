%%% fed_tasks_owner — the node owner's view and controls (the dashboard's
%%% "Tasks" page). Its own listener (owner_port, 127.0.0.1:18101), reached
%%% only through the gate's owner port with the operator's login: the gate
%%% adds the node's task key and x-fed-owner (fed_tasks_auth: owner).
%%%
%%%   GET    /owner/                         the page (priv/owner.html)
%%%   GET    /owner/api/state                tasks (local, sent to peers, from
%%%                                          peers), local apps, peers, policy,
%%%                                          usage, images, room
%%%   GET    /owner/api/tasks/<id>           one task in full
%%%   POST   /owner/api/tasks/<id>/cancel
%%%   POST   /owner/api/local/<app>          a new local application: its token, once
%%%   POST   /owner/api/local/<app>/rotate   a new token; the old one stops working
%%%   DELETE /owner/api/local/<app>
%%%   PUT    /owner/api/policy               the whole policy (JSON)
%%%   POST   /owner/api/images/pull          {"image": "name@sha256:..."}
%%%
%%% Changes need x-requested-with: fvllmp (a page script sends it; a form
%%% posted from another site cannot), as well as the gate's checks.
-module(fed_tasks_owner).
-behaviour(cowboy_handler).

-export([init/2, images/0]).

init(Req0, State) ->
    Method = cowboy_req:method(Req0),
    Info = case cowboy_req:path_info(Req0) of undefined -> []; PI -> PI end,
    Req = case fed_tasks_auth:source(Req0) of
              owner when Method =:= <<"GET">> -> route(Method, Info, Req0);
              owner ->
                  case cowboy_req:header(<<"x-requested-with">>, Req0) of
                      <<"fvllmp">> -> route(Method, Info, Req0);
                      _ -> fed_tasks_http:reply(403, #{<<"error">> => <<"x-requested-with: fvllmp">>}, Req0)
                  end;
              _ -> fed_tasks_http:reply(403, #{<<"error">> => <<"the node owner only, through the gate">>}, Req0)
          end,
    {ok, Req, State}.

route(<<"GET">>, [], Req) ->
    page(Req);
route(<<"GET">>, [<<"state">>], Req) ->
    ok(state(), Req);
route(<<"GET">>, [<<"tasks">>, Id], Req) ->
    case fed_tasks_store:load(Id) of
        T when is_map(T) -> ok(public(T, full), Req);
        _ -> fed_tasks_http:reply(404, #{<<"error">> => <<"no such task">>}, Req)
    end;
route(<<"GET">>, [<<"tasks">>, Id, <<"messages">>], Req) ->
    %% The task's messages, both directions (fed_tasks_messages; M3).
    case fed_tasks_store:valid_id(Id) andalso fed_tasks_store:load(Id) of
        T when is_map(T) -> ok(#{<<"messages">> => fed_tasks_messages:thread(T)}, Req);
        _ -> fed_tasks_http:reply(404, #{<<"error">> => <<"no such task">>}, Req)
    end;
route(<<"POST">>, [<<"tasks">>, Id, <<"cancel">>], Req) ->
    case fed_tasks_store:valid_id(Id) andalso fed_tasks_sched:cancel(owner, Id) of
        ok -> ok(#{}, Req);
        _ -> fed_tasks_http:reply(404, #{<<"error">> => <<"no such task">>}, Req)
    end;
route(<<"POST">>, [<<"local">>, App], Req) ->
    case fed_tasks_local:create(App) of
        {ok, Token} -> ok(#{<<"app">> => App, <<"token">> => Token}, Req);
        {error, Why} -> fed_tasks_http:reply(409, #{<<"error">> => atom_to_binary(Why)}, Req)
    end;
route(<<"POST">>, [<<"local">>, App, <<"rotate">>], Req) ->
    {ok, Token} = fed_tasks_local:rotate(App),
    ok(#{<<"app">> => App, <<"token">> => Token}, Req);
route(<<"DELETE">>, [<<"local">>, App], Req) ->
    ok = fed_tasks_local:remove(App),
    ok(#{}, Req);
route(<<"PUT">>, [<<"policy">>], Req0) ->
    {ok, Body, Req} = cowboy_req:read_body(Req0, #{length => 262144}),
    case catch jiffy:decode(Body, [return_maps]) of
        #{<<"node_label">> := L} = P when L =/= null ->
            case fed_tasks_policy:label_ok(L) of
                true -> ok = fed_tasks_policy:write(P), ok(#{}, Req);
                false -> fed_tasks_http:reply(400, #{<<"error">> => <<"node label: 1-40 characters, no control characters">>}, Req)
            end;
        P when is_map(P) -> ok = fed_tasks_policy:write(maps:remove(<<"node_label">>, P)), ok(#{}, Req);
        _ -> fed_tasks_http:reply(400, #{<<"error">> => <<"not a JSON object">>}, Req)
    end;
route(<<"POST">>, [<<"images">>, <<"pull">>], Req0) ->
    {ok, Body, Req} = cowboy_req:read_body(Req0, #{length => 4096}),
    case catch jiffy:decode(Body, [return_maps]) of
        #{<<"image">> := I} when is_binary(I) ->
            case binary:match(I, <<"@sha256:">>) of
                nomatch -> fed_tasks_http:reply(400, #{<<"error">> => <<"name@sha256:... only">>}, Req);
                _ -> pull(I), ok(#{<<"pulling">> => I}, Req)
            end;
        _ -> fed_tasks_http:reply(400, #{<<"error">> => <<"{\"image\": ...}">>}, Req)
    end;
route(_, _, Req) ->
    fed_tasks_http:reply(404, #{<<"error">> => <<"not found">>}, Req).

ok(Body, Req) -> fed_tasks_http:reply(200, Body, Req).

page(Req) ->
    File = filename:join(code:priv_dir(fed_tasks), "owner.html"),
    {ok, Html} = file:read_file(File),
    cowboy_req:reply(200, #{<<"content-type">> => <<"text/html; charset=utf-8">>,
                            <<"cache-control">> => <<"no-store">>}, Html, Req).

%% ── the state the page shows ────────────────────────────────────────────────

state() ->
    Tasks = lists:reverse(fed_tasks_store:all()),
    Policy = fed_tasks_policy:read(),
    Known = fed_tasks_remote:peers(),
    PeerNames = lists:usort(Known ++ maps:keys(maps:get(<<"peers">>, Policy, #{}))),
    #{<<"node">> => maps:get(<<"fvllmp">>, fed_tasks_http:service_info(owner)),
      <<"policy">> => Policy,
      <<"local_apps">> => fed_tasks_local:list(),
      <<"peers">> => [#{<<"name">> => N, <<"reachable">> => lists:member(N, Known),
                        <<"label">> => case lists:member(N, Known) of true -> fed_tasks_remote:peer_label(N); false -> N end,
                        <<"rules">> => maps:get(N, maps:get(<<"peers">>, Policy, #{}), null)} || N <- PeerNames],
      <<"tasks">> => [public(T, brief) || T <- lists:sublist(Tasks, 300)],
      <<"usage">> => fed_tasks_usage:all(),
      <<"data">> => (fun({N, B}) -> #{<<"objects">> => N, <<"bytes">> => B} end)(fed_tasks_blobs:held()),
      <<"images">> => images(),
      <<"pulls">> => pulls()}.

public(T, Level) ->
    Src = maps:get(<<"_source">>, T, #{}),
    Where = case {Src, maps:get(<<"_placement">>, T, undefined)} of
                {#{<<"kind">> := <<"peer">>, <<"member">> := M}, _} -> <<"here, for ", M/binary>>;
                {_, #{<<"peer">> := P}} -> <<"on ", P/binary>>;
                _ -> <<"here">>
            end,
    Base = #{<<"id">> => maps:get(<<"id">>, T), <<"state">> => maps:get(<<"state">>, T),
             <<"name">> => maps:get(<<"name">>, T, <<>>), <<"created">> => maps:get(<<"creation_time">>, T, null),
             <<"source">> => Src, <<"where">> => Where, <<"usage">> => maps:get(<<"usage">>, T, null),
             <<"note">> => maps:get(<<"placement_note">>, T, null),
             <<"image">> => case maps:get(<<"executors">>, T, []) of [#{<<"image">> := I} | _] -> I; _ -> null end},
    case Level of
        brief -> Base;
        full -> Base#{<<"description">> => maps:get(<<"description">>, T, <<>>),
                      <<"logs">> => maps:get(<<"logs">>, T, []), <<"resources">> => maps:get(<<"resources">>, T, #{}),
                      <<"placement">> => maps:get(<<"_placement">>, T, null)}
    end.

%% ── images in this runner's Docker ──────────────────────────────────────────

images() ->
    %% A pulled image is named by its registry digest; a loaded one (docker
    %% load, no registry) by its image ID, with its local name as a label.
    case docker(["images", "--digests", "--no-trunc", "--format", "{{.ID}} {{.Repository}}:{{.Tag}} {{.Digest}} {{.Size}}"]) of
        {0, Out} ->
            lists:usort(
              [case Dig of
                   <<"sha256:", _/binary>> ->
                       [Repo | _] = binary:split(Name, <<":">>),
                       #{<<"image">> => <<Repo/binary, "@", Dig/binary>>, <<"size">> => Sz};
                   _ -> #{<<"image">> => Id, <<"name">> => Name, <<"size">> => Sz}
               end
               || L <- binary:split(Out, <<"\n">>, [global, trim_all]),
                  [Id, Name, Dig, Sz] <- [binary:split(L, <<" ">>, [global, trim_all])]]);
        _ -> []
    end.

pull(Image) ->
    ensure_pulls(),
    ets:insert(fed_tasks_pulls, {Image, <<"pulling">>}),
    spawn(fun() ->
        {Code, Out} = docker(["pull", binary_to_list(Image)]),
        ets:insert(fed_tasks_pulls, {Image, case Code of 0 -> <<"done">>;
                                                    _ -> <<"failed: ", (tail(Out))/binary>> end})
    end).

pulls() ->
    ensure_pulls(),
    [#{<<"image">> => I, <<"status">> => S} || {I, S} <- ets:tab2list(fed_tasks_pulls)].

%% The table belongs to fed_tasks_sched (created in its init), not to a
%% request's process.
ensure_pulls() -> ok.

docker(Args) ->
    [Exe | Pre] = application:get_env(fed_tasks, docker, ["docker"]),
    Port = open_port({spawn_executable, os:find_executable(Exe)},
                     [binary, exit_status, stderr_to_stdout, hide, {args, Pre ++ Args}]),
    collect(Port, []).

collect(Port, Acc) ->
    receive
        {Port, {data, D}} -> collect(Port, [Acc, D]);
        {Port, {exit_status, C}} -> {C, iolist_to_binary(Acc)}
    after 600000 -> catch port_close(Port), {124, iolist_to_binary(Acc)}
    end.

tail(B) when byte_size(B) > 300 -> fed_tasks_utf8:tail(B, 300);
tail(B) -> B.
