#!/usr/bin/env escript
%%! -noshell
%%% A federation task client: what an application on an FVLLMP node does, in
%%% one file, OTP only (inets, crypto, and the json module of OTP 27+). The
%%% shape an application's federation executor needs (docs/TASKS-INTERFACE.md).
%%%
%%%   tes_client.escript <token-file> <image@sha256:...> [node, default http://127.0.0.1:18100]
%%%
%%% The application talks ONLY to its own node, with the token the node's
%%% owner gave it. Whether a task runs on this node or on a peer is the
%%% node's decision (its owner's policy); the application sees the same task
%%% either way, and downloads the results from its own node.
%%%
%%%   1. service-info: what this node lets the application do, and room now;
%%%   2. uploads a small reference file (PUT /fed/data/sha256/<hex>);
%%%   3. submits a task that reads it and writes a result;
%%%   4. waits for a terminal state;
%%%   5. downloads the result by its hash (and verifies it), and reads the usage.
-mode(compile).

main([TokenFile, Image]) -> main([TokenFile, Image, "http://127.0.0.1:18100"]);
main([TokenFile, Image, Node]) ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, Tok} = file:read_file(TokenFile),
    Conn = #{node => Node, token => string:trim(Tok)},

    {200, #{<<"fvllmp">> := F}} = json_call(Conn, get, "/ga4gh/tes/v1/service-info", none),
    io:format("node ~s: accepting ~p, may use peers ~p, free slots ~p, room ~p GB~n",
              [maps:get(<<"node">>, F), maps:get(<<"accepting">>, F), maps:get(<<"federate">>, F),
               maps:get(<<"free_slots">>, F), maps:get(<<"room_gb">>, F)]),

    Ref = <<"ACGTACGTTTGACC\nGGCATTACGATCGA\nTTGACCAGTACGTA\n">>,
    Hex = hex(crypto:hash(sha256, Ref)),
    {Up, _} = call(Conn, put, "/fed/data/sha256/" ++ Hex, {"application/octet-stream", Ref}),
    true = lists:member(Up, [200, 201]),
    io:format("uploaded the reference: sha256:~s~n", [Hex]),

    Task = #{<<"name">> => <<"motif count">>,
             <<"description">> => <<"count the TTGACC motifs in a small reference file (a client test)">>,
             <<"inputs">> => [#{<<"path">> => <<"/work/in/ref.txt">>, <<"url">> => list_to_binary("sha256:" ++ Hex)}],
             <<"outputs">> => [#{<<"path">> => <<"/work/out/count.txt">>}],
             <<"resources">> => #{<<"cpu_cores">> => 1, <<"ram_gb">> => 1, <<"disk_gb">> => 1},
             <<"executors">> => [#{<<"image">> => list_to_binary(Image),
                                   <<"command">> => [<<"sh">>, <<"-c">>,
                                       <<"grep -o TTGACC /work/in/ref.txt | wc -l > /work/out/count.txt">>]}]},
    {200, #{<<"id">> := Id}} = json_call(Conn, post, "/ga4gh/tes/v1/tasks", Task),
    io:format("task ~s submitted~n", [Id]),

    Final = wait(Conn, Id, 1200),
    State = maps:get(<<"state">>, Final),
    Where = case maps:get(<<"usage">>, Final, #{}) of #{<<"ran_on">> := P} -> ["on the peer ", P]; _ -> "here" end,
    io:format("task ~s: ~s, ran ~s~n", [Id, State, Where]),

    case {State, maps:get(<<"logs">>, Final, [])} of
        {<<"COMPLETE">>, [#{<<"outputs">> := [#{<<"url">> := <<"sha256:", OutHex/binary>>} | _]} | _]} ->
            {200, Out} = call(Conn, get, "/fed/data/sha256/" ++ binary_to_list(OutHex), none),
            OutHex = list_to_binary(hex(crypto:hash(sha256, Out))),   %% verify what arrived
            io:format("result: ~s", [Out]),
            {200, Usage} = json_call(Conn, get, "/fed/usage", none),
            io:format("usage: ~p charged tasks, ~p cpu-seconds, ran on peers ~p~n",
                      [maps:get(<<"charged_tasks">>, Usage), maps:get(<<"cpu_seconds">>, maps:get(<<"charged">>, Usage)),
                       maps:get(<<"ran_on_peers">>, Usage)]),
            halt(0);
        _ ->
            io:format("task logs: ~p~n", [maps:get(<<"logs">>, Final, [])]),
            halt(1)
    end;
main(_) ->
    io:format("usage: tes_client.escript <token-file> <image@sha256:...> [node url]~n"),
    halt(2).

wait(_Conn, Id, 0) -> io:format("task ~s did not finish in time~n", [Id]), halt(1);
wait(Conn, Id, N) ->
    {200, T} = json_call(Conn, get, "/ga4gh/tes/v1/tasks/" ++ binary_to_list(Id) ++ "?view=FULL", none),
    case lists:member(maps:get(<<"state">>, T), [<<"COMPLETE">>, <<"EXECUTOR_ERROR">>, <<"SYSTEM_ERROR">>, <<"CANCELED">>]) of
        true -> T;
        false -> timer:sleep(500), wait(Conn, Id, N - 1)
    end.

json_call(Conn, Method, Path, none) ->
    {Code, Body} = call(Conn, Method, Path, none),
    {Code, json:decode(Body)};
json_call(Conn, Method, Path, Map) ->
    {Code, Body} = call(Conn, Method, Path, {"application/json", iolist_to_binary(json:encode(Map))}),
    {Code, json:decode(Body)}.

call(#{node := Node, token := Tok}, Method, Path, Body) ->
    Hdrs = [{"authorization", "Bearer " ++ binary_to_list(Tok)}],
    Req = case Body of
              none -> {Node ++ Path, Hdrs};
              {Type, Bin} -> {Node ++ Path, Hdrs, Type, Bin}
          end,
    {ok, {{_, Code, _}, _, Resp}} = httpc:request(Method, Req, [{timeout, 60000}], [{body_format, binary}]),
    {Code, Resp}.

hex(Bin) -> string:lowercase(binary_to_list(binary:encode_hex(Bin))).
