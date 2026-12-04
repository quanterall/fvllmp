%%% vllm_fed_forward — federation task traffic from this node's task runner
%%% (fed_tasks_otp) to a peer, with THIS DGX's identity
%%% (docs/TASKS-DESIGN.md: node-to-node trust).
%%%
%%%   GET  /fed-forward                      the peers this DGX knows
%%%   ANY  /fed-forward/<peer>/<path>        to that peer's gate: <path> is
%%%        ga4gh/tes/v1/..., fed/data/sha256/<hex> or fed/usage
%%%
%%% Only the task runner on this host may use it: it must send this node's
%%% task key (x-fed-tasks-key; its SHA-256 in fed_tasks_key_file, written by
%%% fed_tasks_otp/install.sh). Applications never reach a peer themselves:
%%% their own node decides, and answers for, what it sends.
%%%
%%% Streamed both ways over the kept-open HTTP/2 connection to the peer
%%% (vllm_peer_conn): reference data runs to gigabytes, and this process
%%% never holds more than a chunk of it. The peer's gate sees this DGX's
%%% pinned certificate and member token, as for model requests.
-module(vllm_fed_forward).
-behaviour(cowboy_handler).

-export([init/2, allowed_path/1, key_ok/1, open_stream/6]).

-define(CHUNK, 1048576).

init(Req0, State) ->
    Req = case key_ok(cowboy_req:header(<<"x-fed-tasks-key">>, Req0)) of
              false -> reply(403, #{<<"error">> => <<"this node's task runner only">>}, Req0);
              true -> route(cowboy_req:path_info(Req0), Req0)
          end,
    {ok, Req, State}.

route([], Req) ->
    Direct = vllm_federation:peer_names(),
    %% A partner whose owner has not signed a charter version this owner
    %% signed takes no tasks from here (vllm_charter_accept).
    Peers = [#{<<"name">> => N, <<"status">> => atom_to_binary(S)} || {N, S} <- Direct,
                                                                     vllm_federation:peer_charter_ok(N)]
        %% DGXs reachable through a partner for tasks (vllm_relay; small
        %% tasks only, docs/RELAY-DESIGN.md §12): the runner places on them
        %% as on partners, and their owners' policies decide.
        ++ [#{<<"name">> => N, <<"status">> => <<"relayed">>} || N <- vllm_relay:task_destinations(),
                                                                not lists:keymember(N, 1, Direct)],
    reply(200, #{<<"peers">> => Peers}, Req);
%% The runner asks before it serves a member: has its owner signed a charter
%% version this owner signed? (A peer name never starts with "_".)
route([<<"_charter">>, Member], Req) ->
    reply(200, #{<<"member">> => Member, <<"charter_ok">> => vllm_federation:peer_charter_ok(Member)}, Req);
route([Peer | Rest], Req) ->
    Path = iolist_to_binary([[$/, P] || P <- Rest]),
    Direct = lists:keymember(Peer, 1, vllm_federation:peer_names()),
    case allowed_path(Path) of
        false -> reply(404, #{<<"error">> => <<"not a task path">>}, Req);
        %% Relayed destinations: the relay route already needs a charter
        %% version accepted by all (vllm_relay).
        true when Direct ->
            case vllm_federation:peer_charter_ok(Peer) of
                true -> forward(Peer, Path, Req);
                false -> reply(403, #{<<"error">> => <<"this partner's owner has not signed a charter version this owner signed">>}, Req)
            end;
        true -> forward(Peer, Path, Req)
    end.

%% Only the task routes travel this way.
allowed_path(<<"/ga4gh/tes/v1/", _/binary>>) -> true;
allowed_path(<<"/fed/data/sha256/", Hex/binary>>) -> byte_size(Hex) =:= 64;
allowed_path(<<"/fed/usage">>) -> true;
allowed_path(_) -> false.

key_ok(undefined) -> false;
key_ok(Key) ->
    File = vllm_config:get(fed_tasks_key_file, "/app/federation/fed-tasks.key"),
    case file:read_file(File) of
        {ok, Stored} ->
            Want = string:trim(Stored),
            Got = binary:encode_hex(crypto:hash(sha256, Key), lowercase),
            byte_size(Want) =:= 64 andalso crypto:hash_equals(Want, Got);
        _ -> false
    end.

forward(Peer, Path, Req0) ->
    case lists:keymember(Peer, 1, vllm_federation:peer_names()) orelse vllm_relay:task_route(Peer) of
        Via when is_binary(Via) -> relayed(Peer, Via, Path, Req0);
        _ -> direct(Peer, Path, Req0)
    end.

%% To a DGX this one never paired with, through the partner Via: the whole
%% exchange sealed for it (vllm_relay_forward:send_task/5), at most
%% federation_relay_task_max_mb (256) each way.
relayed(To, Via, Path, Req0) ->
    Qs = case cowboy_req:qs(Req0) of <<>> -> <<>>; Q -> <<"?", Q/binary>> end,
    Max = vllm_config:get(federation_relay_task_max_mb, 256) * 1048576,
    case read_upto(Req0, Max, <<>>) of
        {too_large, Req} ->
            reply(413, #{<<"error">> => <<"over the relayed-task limit (small tasks only through relays)">>}, Req);
        {Body, Req} ->
            Headers = maps:from_list([{H, V} || H <- [<<"content-type">>, <<"range">>, <<"x-fed-app">>],
                                                V <- [cowboy_req:header(H, Req)], V =/= undefined]),
            case vllm_relay_forward:send_task(To, Via, cowboy_req:method(Req), <<Path/binary, Qs/binary>>, {Headers, Body}) of
                {ok, Status, RH, RB} -> cowboy_req:reply(Status, RH, RB, Req);
                {error, too_large} ->
                    reply(413, #{<<"error">> => <<"over the relayed-task limit (small tasks only through relays)">>}, Req);
                {error, Why} ->
                    reply(502, #{<<"error">> => iolist_to_binary(io_lib:format("relayed to ~s via ~s: ~p", [To, Via, Why]))}, Req)
            end
    end.

read_upto(Req0, Max, Acc) ->
    case cowboy_req:has_body(Req0) of
        false -> {Acc, Req0};
        true ->
            {More, Data, Req} = cowboy_req:read_body(Req0, #{length => ?CHUNK, period => 15000}),
            A = <<Acc/binary, Data/binary>>,
            case {byte_size(A) > Max, More} of
                {true, _} -> {too_large, Req};
                {false, more} -> read_upto(Req, Max, A);
                {false, ok} -> {A, Req}
            end
    end.

direct(Peer, Path, Req0) ->
    case vllm_federation:peer_link(Peer) of
        {error, Why} ->
            reply(502, #{<<"error">> => iolist_to_binary(io_lib:format("peer ~s: ~p", [Peer, Why]))}, Req0);
        {ok, Conn, Token} ->
            Method = cowboy_req:method(Req0),
            Qs = case cowboy_req:qs(Req0) of <<>> -> <<>>; Q -> <<"?", Q/binary>> end,
            Headers = [{<<"x-proxy-auth">>, Token}]
                ++ [{<<"x-proxy-from">>, N} || N <- [vllm_federation_ledger:self_name()], N =/= <<>>]
                ++ [{H, V} || H <- [<<"content-type">>, <<"range">>, <<"x-fed-app">>],
                              V <- [cowboy_req:header(H, Req0)], V =/= undefined],
            HasBody = cowboy_req:has_body(Req0),
            Len = case HasBody of true -> cowboy_req:body_length(Req0); false -> undefined end,
            Stream = open_stream(Conn, Method, <<Path/binary, Qs/binary>>, Headers, HasBody, Len),
            try
                Req1 = case HasBody of
                           true -> send_body(Conn, Stream, Req0);
                           false -> Req0
                       end,
                relay(Conn, Stream, Req1)
            after
                vllm_peer_conn:release(Conn, Stream)
            end
    end.

%% open_stream(...) -> StreamRef. With a body, gun:headers/5: the body
%% follows with gun:data/4 (send_body). Without, gun:request/6 with an empty
%% body. (gun:request/5's fifth argument is the body: an options map there
%% crashes the shared connection to the peer, models and all.)
open_stream(Conn, Method, PathQs, Headers, true, Len) ->
    gun:headers(Conn, Method, PathQs,
                Headers ++ [{<<"content-length">>, integer_to_binary(Len)} || is_integer(Len)],
                #{reply_to => self()});
open_stream(Conn, Method, PathQs, Headers, false, _Len) ->
    gun:request(Conn, Method, PathQs, Headers, <<>>, #{reply_to => self()}).

send_body(Conn, Stream, Req0) ->
    {More, Data, Req} = cowboy_req:read_body(Req0, #{length => ?CHUNK, period => 15000}),
    case More of
        more -> gun:data(Conn, Stream, nofin, Data), send_body(Conn, Stream, Req);
        ok -> gun:data(Conn, Stream, fin, Data), Req
    end.

relay(Conn, Stream, Req) ->
    Timeout = vllm_config:get(gun_request_timeout, 300000),
    case gun:await(Conn, Stream, Timeout) of
        {response, fin, Status, RH} ->
            cowboy_req:reply(Status, pass_headers(RH), Req);
        {response, nofin, Status, RH} ->
            Req1 = cowboy_req:stream_reply(Status, pass_headers(RH), Req),
            pump(Conn, Stream, Req1, Timeout);
        {error, Why} ->
            reply(502, #{<<"error">> => iolist_to_binary(io_lib:format("~p", [Why]))}, Req)
    end.

pump(Conn, Stream, Req, Timeout) ->
    case gun:await(Conn, Stream, Timeout) of
        {data, nofin, D} -> cowboy_req:stream_body(D, nofin, Req), pump(Conn, Stream, Req, Timeout);
        {data, fin, D} -> cowboy_req:stream_body(D, fin, Req), Req;
        {error, _} -> cowboy_req:stream_body(<<>>, fin, Req), Req
    end.

pass_headers(RH) ->
    maps:from_list([{K, V} || {K, V} <- RH,
                              lists:member(K, [<<"content-type">>, <<"content-range">>, <<"accept-ranges">>])]).

reply(Code, Body, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>}, jiffy:encode(Body), Req).
