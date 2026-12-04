%%% fed_tasks_remote — this node sending a local application's task to a peer.
%%%
%%% Everything goes through this host's proxy (vllm_fed_forward,
%%% <forward_url>/<peer>/<path>), which carries it to the peer's gate with
%%% THIS node's identity. The runner holds no certificate and no member token;
%%% it proves itself to the proxy with the node's task key.
%%%
%%% place(Task) chooses a peer that accepts this node's tasks, has a free slot
%%% and allows the image; uploads the inputs it does not hold yet; submits.
%%% poll(Placement) mirrors the remote task; outputs are fetched into this
%%% node's own data store, so the application downloads them from its node.
-module(fed_tasks_remote).

-export([peers/0, info/1, place/1, poll/1, cancel/1, fetch_outputs/2, peer_label/1, ledger/4]).


base() -> application:get_env(fed_tasks, forward_url, "http://127.0.0.1:18002/fed-forward").

headers(Label) ->
    [{"x-fed-tasks-key", binary_to_list(fed_tasks_auth:key())}]
        ++ [{"x-fed-app", binary_to_list(Label)} || is_binary(Label), Label =/= <<>>].

url(Peer, Path) -> base() ++ "/" ++ binary_to_list(Peer) ++ Path.

%% ledger(given | received, Peer, TaskId, Usage): task credits (decision D5)
%% on this node's two-sided ledger with Peer, in vllm-proxy (which weighs the
%% usage with the federation's credit table, as for model work). Best effort,
%% retried a few times; never in the way of the task.
ledger(Dir, Peer, TaskId, Usage) ->
    Url = re:replace(base(), "/fed-forward/?$", "/federation/ledger/task", [{return, list}]),
    Body = jiffy:encode(#{<<"direction">> => atom_to_binary(Dir), <<"peer">> => Peer, <<"task">> => TaskId,
                          <<"usage">> => maps:with([<<"cpu_seconds">>, <<"ram_gb_seconds">>, <<"gpu_seconds">>], Usage)}),
    _ = spawn(fun() -> ledger_post(Url, Body, 3) end),
    ok.

ledger_post(_Url, _Body, 0) -> ok;
ledger_post(Url, Body, N) ->
    case httpc:request(post, {Url, headers(<<>>), "application/json", Body}, [{timeout, 10000}], []) of
        {ok, {{_, C, _}, _, _}} when C >= 200, C < 300 -> ok;
        _ -> timer:sleep(5000), ledger_post(Url, Body, N - 1)
    end.

json(Method, Peer, Path, Body, Label) ->
    Req = case Body of
              none -> {url(Peer, Path), headers(Label)};
              _ -> {url(Peer, Path), headers(Label), "application/json", jiffy:encode(Body, [force_utf8])}
          end,
    case httpc:request(Method, Req, [{timeout, 60000}, {connect_timeout, 5000}], [{body_format, binary}]) of
        {ok, {{_, Code, _}, _, RB}} ->
            {Code, try jiffy:decode(RB, [return_maps]) catch _:_ -> RB end};
        {error, R} -> {error, R}
    end.

%% peers() -> [Name]: the peers this node's proxy reaches now.
peers() ->
    case httpc:request(get, {base(), headers(<<>>)}, [{timeout, 10000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, B}} ->
            [N || #{<<"name">> := N, <<"status">> := S} <- maps:get(<<"peers">>, jiffy:decode(B, [return_maps]), []),
                  S =/= <<"unreachable">>];
        _ -> []
    end.

%% peer_label(Peer) -> the label its owner set (its service-info), or its id.
%% Cached 5 minutes: the owner's page asks for every peer on each refresh.
peer_label(Peer) ->
    Now = erlang:system_time(second),
    catch ets:new(fed_tasks_labels, [named_table, public, set]),
    case catch ets:lookup(fed_tasks_labels, Peer) of
        [{_, L, At}] when Now - At < 300 -> L;
        _ ->
            L = case info(Peer) of
                    #{<<"node_label">> := X} when is_binary(X) ->
                        case fed_tasks_policy:label_ok(X) of true -> X; false -> Peer end;
                    _ -> Peer
                end,
            catch ets:insert(fed_tasks_labels, {Peer, L, Now}),
            L
    end.

info(Peer) ->
    case json(get, Peer, "/ga4gh/tes/v1/service-info", none, <<>>) of
        {200, #{<<"fvllmp">> := F}} -> F;
        _ -> undefined
    end.

%% place(Task) -> {ok, Peer, RemoteId} | {error, Why}
place(#{<<"executors">> := [#{<<"image">> := Image} | _]} = Task) ->
    App = maps:get(<<"app">>, maps:get(<<"_source">>, Task, #{}), <<>>),
    Fit = [P || P <- peers(),
                F <- [info(P)], is_map(F),
                maps:get(<<"accepting">>, F, false) =:= true,
                maps:get(<<"free_slots">>, F, 0) > 0,
                lists:member(Image, maps:get(<<"images">>, F, []))],
    try_peers(Fit, Task, App).

try_peers([], _Task, _App) -> {error, no_peer_accepts};
try_peers([P | Rest], Task, App) ->
    case push_inputs(P, maps:get(<<"inputs">>, Task, []), App) of
        ok ->
            Body0 = maps:with([<<"name">>, <<"description">>, <<"inputs">>, <<"outputs">>,
                               <<"resources">>, <<"executors">>, <<"tags">>], Task),
            %% This node's id for the task: if the answer is lost and the
            %% placement is retried, the peer returns the task it already has.
            Tags = case maps:get(<<"tags">>, Body0, #{}) of M when is_map(M) -> M; _ -> #{} end,
            Body = Body0#{<<"tags">> => Tags#{<<"fvllmp_origin">> => maps:get(<<"id">>, Task)}},
            case json(post, P, "/ga4gh/tes/v1/tasks", Body, App) of
                {200, #{<<"id">> := Rid}} -> {ok, P, Rid};
                Other ->
                    logger:notice("fed_tasks_remote: ~s refused task ~s: ~0p", [P, maps:get(<<"id">>, Task), Other]),
                    try_peers(Rest, Task, App)
            end;
        {error, Why} ->
            logger:notice("fed_tasks_remote: inputs to ~s failed: ~0p", [P, Why]),
            try_peers(Rest, Task, App)
    end.

push_inputs(_P, [], _App) -> ok;
push_inputs(P, [#{<<"url">> := <<"sha256:", Hex/binary>>} | Rest], App) ->
    Path = "/fed/data/sha256/" ++ binary_to_list(Hex),
    case httpc:request(head, {url(P, Path), headers(App)}, [{timeout, 30000}], []) of
        {ok, {{_, 200, _}, _, _}} -> push_inputs(P, Rest, App);
        {ok, {{_, 404, _}, _, _}} ->
            %% Not raw: httpc reads the chunks in its own process.
            {ok, Fd} = file:open(fed_tasks_store:blob_path(Hex), [read, binary]),
            Chunk = fun(F) -> case file:read(F, 1048576) of {ok, D} -> {ok, D, F}; eof -> eof end end,
            R = httpc:request(put, {url(P, Path), headers(App), "application/octet-stream", {chunkify, Chunk, Fd}},
                              [{timeout, 3600000}], [{body_format, binary}]),
            file:close(Fd),
            case R of
                {ok, {{_, C, _}, _, _}} when C =:= 200; C =:= 201 -> push_inputs(P, Rest, App);
                Other -> {error, {upload, Hex, Other}}
            end;
        Other -> {error, {head, Hex, Other}}
    end;
push_inputs(P, [_Inline | Rest], App) ->
    push_inputs(P, Rest, App).

%% poll(#{peer, remote_id}) -> {ok, RemoteTask} | {error, Why}
poll(#{<<"peer">> := P, <<"remote_id">> := Rid}) ->
    case json(get, P, "/ga4gh/tes/v1/tasks/" ++ binary_to_list(Rid) ++ "?view=FULL", none, <<>>) of
        {200, T} when is_map(T) -> {ok, T};
        Other -> {error, Other}
    end.

cancel(#{<<"peer">> := P, <<"remote_id">> := Rid}) ->
    json(post, P, "/ga4gh/tes/v1/tasks/" ++ binary_to_list(Rid) ++ ":cancel", #{}, <<>>).

%% fetch_outputs(Peer, RemoteTask) -> ok | {error, Why}: every output into
%% this node's store, each verified against its hash on arrival.
fetch_outputs(P, Remote) ->
    Urls = [U || #{<<"outputs">> := Os} <- maps:get(<<"logs">>, Remote, []),
                 #{<<"url">> := <<"sha256:", U/binary>>} <- Os],
    try
        [fetch(P, Hex) || Hex <- Urls],
        ok
    catch throw:Why -> {error, Why}
    end.

fetch(P, Hex) ->
    Final = fed_tasks_store:blob_path(Hex),
    case filelib:is_regular(Final) of
        true -> ok;
        false ->
            Tmp = binary_to_list(Final) ++ ".fetch",
            case httpc:request(get, {url(P, "/fed/data/sha256/" ++ binary_to_list(Hex)), headers(<<>>)},
                               [{timeout, 3600000}], [{stream, Tmp}]) of
                {ok, saved_to_file} ->
                    case hash_file(Tmp) of
                        Hex -> ok = file:rename(Tmp, Final);
                        _ -> file:delete(Tmp), throw({hash_mismatch, Hex})
                    end;
                Other -> file:delete(Tmp), throw({download, Hex, Other})
            end
    end.

hash_file(Path) ->
    {ok, Fd} = file:open(Path, [read, raw, binary]),
    try hash_loop(Fd, crypto:hash_init(sha256)) after file:close(Fd) end.

hash_loop(Fd, Ctx) ->
    case file:read(Fd, 1048576) of
        {ok, D} -> hash_loop(Fd, crypto:hash_update(Ctx, D));
        eof -> binary:encode_hex(crypto:hash_final(Ctx), lowercase)
    end.
