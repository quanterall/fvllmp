%%% vllm_relay_forward — relayed requests between DGXs that never paired
%%% (docs/RELAY-DESIGN.md §6, R3).
%%%
%%%   POST /federation/relay  (from a partner, through the gate's :8402)
%%%     At a relay (B): checks it, and passes the bytes on to the next DGX
%%%     over the kept-open connection, the answer back the same way. B
%%%     cannot read either (vllm_relay_crypto).
%%%     At the server (C, x-relay-to is this DGX): checks the sender's card,
%%%     opens the request, runs it under the relay share, and answers sealed,
%%%     with a usage receipt signed by C.
%%%   POST /relay/send?to=<dgx>&via=<partner>  (this DGX only; never through
%%%     the gate's :8402) — sends one request, an OpenAI chat body, relayed.
%%%     For tests and the owner; R4's scheduler calls send/4 itself.
%%%
%%% Headers, set by the sender and checked at every DGX on the path:
%%%   x-relay-id (32 hex), x-relay-from, x-relay-to, x-relay-path (the DGXs
%%%   it passed through, sender first; the last is the partner that sent it
%%%   here), x-relay-hops-left (relays still allowed), x-relay-deadline
%%%   (unix seconds; the sealed header signs the same).
%%%
%%% The body, both ways, is a sequence of records <<Kind:8, Len:32, Payload>>:
%%%   request:  $h the sealed header (JSON), $c the sender's relay card
%%%             (JSON), $f sealed frames (vllm_relay_crypto:seal/3)
%%%   answer:   $h the answer header (JSON), $f sealed frames, $r the receipt
%%% The first sealed frame of the answer is {"status", "content_type"}, so
%%% even the answer's HTTP status stays between sender and server.
%%%
%%% Checks at every DGX, before any byte goes on (RELAY-DESIGN.md §6.3):
%%% a member's token; the path ends at that member and does not hold this
%%% DGX; an id not seen before its deadline; the deadline not passed (and
%%% at most ?MAX_DEADLINE_S ahead). At a relay also: its owner consented to
%%% relay, hops are left, the destination is a partner it pinned, and the
%%% sending partner is within its budget (concurrent streams, MB a minute).
%%% At the server: its owner consented to serve the model, the sender's
%%% card checks (signatures, its owner's consent to send it, a charter
%%% version in common), the sealed header names the same id, sender,
%%% destination and deadline, and a relay share for the model is set.
-module(vllm_relay_forward).
-behaviour(cowboy_handler).

-export([init/2, send/4, to_client/4, send_task/5, send_message/3, records/1, record/2, frames_records/1, recent/0]).

-define(SEEN, vllm_relay_seen).          %% {Id, DeadlineS}
-define(LOAD, vllm_relay_load).          %% {{streams, Member}, N} | {{bytes, Member, Minute}, Bytes}
-define(RECENT, vllm_relay_recent).      %% {Seq, Map}
-define(MAX_BODY, 300 * 1048576).       %% a sealed task, 256 MB of data and its frames
-define(MAX_CHAT, 16777216).
-define(TASK_MAGIC, "FVLLMP-TASK\n").
-define(MSG_MAGIC, "FVLLMP-MESSAGE\n").   %% a sealed message (vllm_messages): magic, its JSON      %% a sealed task: magic, <<DescLen:32>>, descriptor JSON, body
-define(MAX_DEADLINE_S, 900).
-define(FRAME, 65536).

%% ── Tables: made by vllm_relay's process, which outlives every request ─────

-export([new_tables/0]).
new_tables() ->
    [ets:new(T, [named_table, public, set, {write_concurrency, true}]) || T <- [?SEEN, ?LOAD, ?RECENT]],
    ok.

%% ── HTTP ────────────────────────────────────────────────────────────────────

init(Req0, #{route := send} = State) ->
    {ok, local_send(Req0), State};
init(Req0, State) ->
    Req = case cowboy_req:method(Req0) of
              <<"POST">> -> inbound(Req0);
              _ -> reply(405, <<"POST only">>, Req0)
          end,
    {ok, Req, State}.

inbound(Req0) ->
    H = fun(N) -> cowboy_req:header(N, Req0, <<>>) end,
    Self = vllm_federation_ledger:self_name(),
    Now = erlang:system_time(second),
    try
        Member = case vllm_federation:authenticate_peer(H(<<"x-proxy-auth">>)) of
                     {ok, M} when is_binary(M) -> M;
                     _ -> throw({403, <<"a member's token, please">>})
                 end,
        Id = H(<<"x-relay-id">>), From = H(<<"x-relay-from">>), To = H(<<"x-relay-to">>),
        re:run(Id, <<"^[0-9a-f]{32}$">>) =/= nomatch orelse throw({400, <<"bad x-relay-id">>}),
        Path = binary:split(H(<<"x-relay-path">>), <<",">>, [global, trim_all]),
        Hops = int(H(<<"x-relay-hops-left">>)),
        Deadline = int(H(<<"x-relay-deadline">>)),
        (Path =/= [] andalso hd(Path) =:= From andalso lists:last(Path) =:= Member)
            orelse throw({400, <<"the path must start at the sender and end at the partner that sent it">>}),
        lists:member(Self, Path) andalso throw({508, <<"loops back here">>}),
        (Deadline > Now andalso Deadline =< Now + ?MAX_DEADLINE_S) orelse throw({408, <<"past its deadline">>}),
        is_integer(Hops) andalso Hops >= 0 orelse throw({400, <<"bad x-relay-hops-left">>}),
        Blocked = vllm_relay:blocked(),
        [N || N <- [From, To, Member], lists:member(N, Blocked)] =:= []
            orelse throw({403, <<"blocked here">>}),
        seen(Id, Deadline, Now) andalso throw({409, <<"seen before">>}),
        Meta = #{id => Id, from => From, to => To, path => Path, hops => Hops, deadline => Deadline,
                 member => Member, self => Self},
        case To of
            Self -> serve(Meta, Req0);
            _ -> pass_on(Meta, Req0)
        end
    catch
        throw:{Code, Why} ->
            note(#{role => error, code => Code, why => Why}),
            reply(Code, Why, Req0)
    end.

int(B) -> try binary_to_integer(B) catch _:_ -> undefined end.

%% seen(Id, Deadline, Now) -> true when this id came before (until its
%% deadline); otherwise it is remembered now.
seen(Id, Deadline, Now) ->
    case ets:info(?SEEN, size) > 100000 of
        true -> ets:select_delete(?SEEN, [{{'_', '$1'}, [{'<', '$1', Now}], [true]}]);
        false -> ok
    end,
    case ets:lookup(?SEEN, Id) of
        [{_, D}] when D >= Now -> true;
        _ -> ets:insert(?SEEN, {Id, Deadline}), false
    end.

%% ── At a relay ──────────────────────────────────────────────────────────────

pass_on(#{to := To, hops := Hops, member := Member, self := Self, path := Path} = Meta, Req0) ->
    Own = own(),
    maps:get(relay, Own, false) orelse throw({403, <<"this DGX's owner did not consent to relay">>}),
    Hops >= 1 orelse throw({508, <<"no hops left">>}),
    %% The next DGX: the destination, when it is a partner pinned here; or
    %% the partner at the head of a route to it this DGX knows, when hops
    %% are left for the relays on that route (federation_relay_hops above 2).
    Next = case lists:keymember(To, 1, vllm_federation:peer_names()) of
               true -> To;
               false ->
                   case vllm_relay:next_hop(To, Hops - 1, [Member | Path]) of
                       none ->
                           %% A route a search found (vllm_route_search):
                           %% the neighbour its answer came from.
                           case vllm_route_search:next(To, [Member | Path]) of
                               none -> throw({502, <<"no route to the destination from this relay">>});
                               N -> N
                           end;
                       N -> N
                   end
           end,
    budget_ok(Member) orelse throw({429, <<"over this relay's budget for that partner">>}),
    case vllm_federation:peer_link(Next) of
        {error, Why} -> throw({502, iolist_to_binary(io_lib:format("~s: ~p", [To, Why]))});
        {ok, Conn, Token} ->
            ets:update_counter(?LOAD, {streams, Member}, 1, {{streams, Member}, 0}),
            Headers = [{<<"x-proxy-auth">>, Token}, {<<"x-proxy-from">>, Self},
                       {<<"content-type">>, <<"application/octet-stream">>}
                       | relay_headers(Meta#{path => Path ++ [Self], hops => Hops - 1})],
            Len = cowboy_req:body_length(Req0),
            Stream = vllm_fed_forward:open_stream(Conn, <<"POST">>, <<"/federation/relay">>, Headers, true, Len),
            try
                Req1 = pipe_body(Conn, Stream, Req0, Member, 0),
                Req2 = pipe_answer(Conn, Stream, Req1, Member, Meta#{next => Next}),
                Req2
            after
                vllm_peer_conn:release(Conn, Stream),
                ets:update_counter(?LOAD, {streams, Member}, -1)
            end
    end.

relay_headers(#{id := Id, from := From, to := To, path := Path, hops := Hops, deadline := D}) ->
    [{<<"x-relay-id">>, Id}, {<<"x-relay-from">>, From}, {<<"x-relay-to">>, To},
     {<<"x-relay-path">>, iolist_to_binary(lists:join($,, Path))},
     {<<"x-relay-hops-left">>, integer_to_binary(Hops)}, {<<"x-relay-deadline">>, integer_to_binary(D)}].

pipe_body(Conn, Stream, Req0, Member, Total) ->
    {More, Data, Req} = cowboy_req:read_body(Req0, #{length => 1048576, period => 15000}),
    T = Total + byte_size(Data),
    T =< ?MAX_BODY orelse throw({413, <<"too large">>}),
    count_bytes(Member, byte_size(Data)),
    case More of
        more -> gun:data(Conn, Stream, nofin, Data), pipe_body(Conn, Stream, Req, Member, T);
        ok -> gun:data(Conn, Stream, fin, Data), Req
    end.

pipe_answer(Conn, Stream, Req, Member, Meta) ->
    Timeout = vllm_config:get(gun_request_timeout, 300000),
    case gun:await(Conn, Stream, Timeout) of
        {response, fin, Status, RH} ->
            cowboy_req:reply(Status, pass_headers(RH), Req);
        {response, nofin, 200, RH} ->
            Req1 = cowboy_req:stream_reply(200, pass_headers(RH), Req),
            pump(Conn, Stream, Req1, Member, Timeout, Meta, <<>>);
        {response, nofin, Status, RH} ->
            Req1 = cowboy_req:stream_reply(Status, pass_headers(RH), Req),
            pump(Conn, Stream, Req1, Member, Timeout, Meta, none);
        {error, Why} ->
            reply(502, iolist_to_binary(io_lib:format("~p", [Why])), Req)
    end.

%% Buf: the answer's records not yet whole (none: an error answer, not
%% parsed). A relay reads only the receipt; the frames pass as they are.
pump(Conn, Stream, Req, Member, Timeout, Meta, Buf) ->
    case gun:await(Conn, Stream, Timeout) of
        {data, IsFin, D} ->
            count_bytes(Member, byte_size(D)),
            cowboy_req:stream_body(D, IsFin, Req),
            Buf1 = receipts(Buf, D, Meta),
            case IsFin of
                nofin -> pump(Conn, Stream, Req, Member, Timeout, Meta, Buf1);
                fin -> Req
            end;
        {error, _} ->
            cowboy_req:stream_body(<<>>, fin, Req), Req
    end.

receipts(none, _D, _Meta) -> none;
receipts(Buf, D, Meta) ->
    {Recs, Rest} = records(<<Buf/binary, D/binary>>),
    [relay_receipt(R, Meta) || {$r, R} <- Recs],
    Rest.

%% The ledger at a relay, pairwise: received from the server, given to the
%% partner it passed the answer to; counted only from a receipt that checks
%% against the server's pinned certificate, for this very request.
relay_receipt(R0, #{id := Id, from := From, to := To, member := Member} = Meta) ->
    R = json_or_null(R0),
    %% The server's certificate: pinned here, or from its relay card when
    %% it is further away. The ledger, pairwise: received from the next DGX
    %% on the path, given to the one before.
    Next = maps:get(next, Meta, To),
    Der = case vllm_federation:peer_cert(To) of
              undefined -> case vllm_relay:card_of_node(To) of #{der := D} -> D; _ -> undefined end;
              PD -> PD
          end,
    case is_map(R) andalso Der =/= undefined andalso vllm_relay_crypto:check_receipt(R, Der) =:= ok
         andalso maps:get(<<"id">>, R, x) =:= Id andalso maps:get(<<"from">>, R, x) =:= From of
        true ->
            {In, Out} = receipt_usage(R),
            Model = maps:get(<<"model">>, R),
            vllm_federation_ledger:record(received, Next, Model, In, Out),
            vllm_federation_ledger:record(given, Member, Model, In, Out),
            note(#{role => relay, id => Id, from => From, to => To, receipt_ok => true,
                   prompt_tokens => In, generated_tokens => Out});
        false ->
            note(#{role => relay, id => Id, from => From, to => To, receipt_ok => false})
    end.

pass_headers(RH) ->
    maps:from_list([{K, V} || {K, V} <- RH, K =:= <<"content-type">>]).

%% budget_ok(Member): fewer than federation_relay_streams (4) of its
%% requests passing now, and under federation_relay_mb_per_min (64) this
%% minute, both ways together.
budget_ok(Member) ->
    Streams = case ets:lookup(?LOAD, {streams, Member}) of [{_, N}] -> N; [] -> 0 end,
    Minute = erlang:system_time(second) div 60,
    Bytes = case ets:lookup(?LOAD, {bytes, Member, Minute}) of [{_, B}] -> B; [] -> 0 end,
    Streams < vllm_config:get(federation_relay_streams, 4)
        andalso Bytes < vllm_config:get(federation_relay_mb_per_min, 64) * 1048576.

count_bytes(Member, N) ->
    Minute = erlang:system_time(second) div 60,
    ets:update_counter(?LOAD, {bytes, Member, Minute}, N, {{bytes, Member, Minute}, 0}),
    ets:select_delete(?LOAD, [{{{bytes, '_', '$1'}, '_'}, [{'<', '$1', Minute - 1}], [true]}]).

%% ── At the server ───────────────────────────────────────────────────────────

serve(#{id := Id, from := From, self := Self} = Meta, Req0) ->
    Own = own(),
    maps:get(serve, Own, []) =/= [] orelse throw({403, <<"this DGX's owner did not consent to serve relayed requests">>}),
    {Body, Req1} = read_all(Req0, <<>>),
    Recs = case records(Body) of
               {Rs, <<>>} -> Rs;
               _ -> throw({400, <<"malformed relay body">>})
           end,
    Header = json(only($h, Recs)),
    Card = json(only($c, Recs)),
    {ok, Sender} = case vllm_relay:check_card(Card, erlang:system_time(second)) of
                       {ok, I} -> {ok, I};
                       {error, W} -> throw({403, iolist_to_binary(["the sender's card: ", atom_to_binary(W)])})
                   end,
    #{node := SNode, send := Send, charter := SCh, der := SDer, id := SCardId} = Sender,
    SNode =:= From orelse throw({403, <<"the card is not the sender's">>}),
    Send =/= [] orelse throw({403, <<"the sender's owner did not consent to send through relays">>}),
    [H || H <- maps:get(charter, Own, []), lists:member(H, SCh)] =/= []
        orelse throw({403, <<"no charter version in common with the sender">>}),
    (maps:get(<<"id">>, Header, x) =:= Id andalso maps:get(<<"from">>, Header, x) =:= From
     andalso maps:get(<<"deadline">>, Header, x) =:= maps:get(deadline, Meta)
     andalso maps:get(<<"card">>, Header, x) =:= SCardId)
        orelse throw({400, <<"the sealed header does not match the request">>}),
    Key = vllm_alert_crypto:own_key(),
    Ctx0 = case vllm_relay_crypto:accept(Header, Self, SDer, Key) of
               {ok, C} -> C;
               {error, W2} -> throw({403, iolist_to_binary(["cannot open it: ", atom_to_binary(W2)])})
           end,
    Frames = iolist_to_binary([P || {$f, P} <- Recs]),
    {Plain, Ctx1} = case vllm_relay_crypto:open(Ctx0, Frames) of
                        {ok, Ps, C1} -> {iolist_to_binary(Ps), C1};
                        {error, W3} -> throw({400, iolist_to_binary(["cannot open it: ", atom_to_binary(W3)])})
                    end,
    ok =:= vllm_relay_crypto:finish(Ctx1) orelse throw({400, <<"cut short">>}),
    case Plain of
        <<?TASK_MAGIC, DL:32, Desc:DL/binary, TaskBody/binary>> ->
            serve_task(Meta, json(Desc), TaskBody, Own, Send, Ctx1, Key, Req1);
        <<?MSG_MAGIC, MsgJson/binary>> ->
            serve_message(Meta, MsgJson, Own, Send, Ctx1, Key, Req1);
        _ ->
            serve_chat(Meta, Plain, Own, Send, Ctx1, Key, Req1)
    end.

serve_chat(#{id := Id, from := From, self := Self, member := Member}, Plain, Own, Send, Ctx1, Key, Req1) ->
    byte_size(Plain) =< ?MAX_CHAT orelse throw({413, <<"too large">>}),
    Request = try jiffy:decode(Plain, [return_maps]) catch _:_ -> throw({400, <<"not JSON">>}) end,
    Model = case maps:get(<<"model">>, Request, null) of
                M when is_binary(M) -> M;
                _ -> throw({400, <<"no model">>})
            end,
    lists:member(Model, Send) orelse throw({403, <<"the sender's owner did not consent to send this model">>}),
    lists:member(Model, maps:get(serve, Own)) orelse throw({403, <<"this DGX's owner did not consent to serve this model">>}),
    share(Model) > 0 orelse throw({503, <<"no relay share for this model here (federation_relay_share)">>}),
    %% The charter's checks (shadow), as for a partner's request.
    %% The charter, as for a partner's request: refused here before it
    %% takes a slot (enforce mode), or only observed (shadow).
    case vllm_charter:check({peer, From}, <<"relay">>, From, Request) of
        allow -> ok;
        {refuse, RCat, RId, _} -> throw({403, <<(vllm_charter:refusal(RCat))/binary, " Check ", RId/binary, ".">>});
        {unavailable, _} -> throw({503, <<"the federation charter's check is not available here">>})
    end,
    vllm_compactor:no_retention(),
    SlotKey = <<"_relay:", Model/binary>>,
    case vllm_scheduler:acquire(SlotKey, <<"relay:", Model/binary>>, vllm_federation_ledger:rank(Member)) of
        ok -> ok;
        {error, _} -> throw({503, <<"busy">>})
    end,
    try
        {RespH, RCtx} = vllm_relay_crypto:respond(Ctx1),
        Req2 = cowboy_req:stream_reply(200, #{<<"content-type">> => <<"application/octet-stream">>}, Req1),
        cowboy_req:stream_body(record($h, jiffy:encode(RespH)), nofin, Req2),
        Result = vllm_request:execute(Request, <<"/v1/chat/completions">>,
                                      [{<<"content-type">>, <<"application/json">>}], <<"_relay:", From/binary>>),
        Usage = answer(Result, RCtx, Req2),
        {In, Out} = Usage,
        Receipt = vllm_relay_crypto:receipt(
                    #{<<"id">> => Id, <<"from">> => From, <<"to">> => Self, <<"model">> => Model,
                      <<"prompt_tokens">> => In, <<"generated_tokens">> => Out,
                      <<"credits">> => vllm_federation_ledger:credits(Model, In, Out),
                      <<"at">> => list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]))},
                    Key),
        cowboy_req:stream_body(record($r, jiffy:encode(Receipt)), fin, Req2),
        %% The ledger, pairwise: given to the partner that brought it.
        vllm_federation_ledger:record(given, Member, Model, In, Out),
        note(#{role => server, id => Id, from => From, via => Member, model => Model,
               prompt_tokens => In, generated_tokens => Out}),
        Req2
    after
        vllm_scheduler:release(self(), SlotKey)
    end.

%% A relayed task (docs/RELAY-DESIGN.md §12): to this node's task runner,
%% through the gate's relay-tasks location (federation.sh tls init), as the
%% DGX that sealed it; the runner's owner policy decides as for a partner.
serve_task(#{id := Id, from := From, self := Self, member := Member}, Desc, Body, Own, Send, Ctx1, Key, Req1) ->
    Tasks = <<"fed-tasks">>,
    lists:member(Tasks, Send) orelse throw({403, <<"the sender's owner did not consent to send tasks through relays">>}),
    lists:member(Tasks, maps:get(serve, Own)) orelse throw({403, <<"this DGX's owner did not consent to serve relayed tasks">>}),
    byte_size(Body) =< task_max() orelse throw({413, <<"over the relayed-task limit (small tasks only)">>}),
    #{<<"method">> := Method, <<"path">> := Path} = Desc,
    lists:member(Method, [<<"GET">>, <<"HEAD">>, <<"PUT">>, <<"POST">>]) orelse throw({400, <<"bad method">>}),
    PathOnly = hd(binary:split(Path, <<"?">>)),
    vllm_fed_forward:allowed_path(PathOnly) orelse throw({404, <<"not a task path">>}),
    Url = vllm_config:get(federation_relay_tasks_url, undefined),
    Url =/= undefined orelse throw({503, <<"no task runner for relayed tasks here (federation.sh tls init)">>}),
    TaskKey = case file:read_file(vllm_config:get(federation_relay_tasks_key_file, "/app/federation/relay-tasks.key")) of
                  {ok, K} -> string:trim(K);
                  _ -> throw({503, <<"no relay-tasks key here (federation.sh tls init)">>})
              end,
    In = maps:get(<<"headers">>, Desc, #{}),
    Headers = [{<<"x-relay-tasks-key">>, TaskKey}, {<<"x-relay-from">>, From}, {<<"x-relay-via">>, Member}]
              ++ [{H, V} || H <- [<<"content-type">>, <<"range">>, <<"x-fed-app">>], V <- [maps:get(H, In, undefined)],
                            is_binary(V)],
    {Status, RH, RB} = case http_call(Url, Method, Path, Headers, Body) of
                           {ok, S0, H0, B0} -> {S0, H0, B0};
                           {error, Why} -> throw({502, iolist_to_binary(io_lib:format("task runner: ~p", [Why]))})
                       end,
    {RespH, RCtx} = vllm_relay_crypto:respond(Ctx1),
    Req2 = cowboy_req:stream_reply(200, #{<<"content-type">> => <<"application/octet-stream">>}, Req1),
    cowboy_req:stream_body(record($h, jiffy:encode(RespH)), nofin, Req2),
    {W1, C1} = vllm_relay_crypto:seal(RCtx, status_json(Status, RH), false),
    {W2, _} = vllm_relay_crypto:seal(C1, RB, true),
    cowboy_req:stream_body(iolist_to_binary([frames_records(W1), frames_records(W2)]), nofin, Req2),
    Receipt = vllm_relay_crypto:receipt(
                #{<<"id">> => Id, <<"from">> => From, <<"to">> => Self, <<"model">> => Tasks,
                  <<"prompt_tokens">> => 0, <<"generated_tokens">> => 0, <<"credits">> => 0,
                  <<"at">> => list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]))},
                Key),
    cowboy_req:stream_body(record($r, jiffy:encode(Receipt)), fin, Req2),
    note(#{role => server, id => Id, from => From, via => Member, model => Tasks, path => PathOnly, status => Status,
           bytes_in => byte_size(Body), bytes_out => byte_size(RB)}),
    Req2.

task_max() -> vllm_config:get(federation_relay_task_max_mb, 256) * 1048576.

%% A relayed message (docs/MESSAGES-DESIGN.md, M2): to this node's message
%% service, from the DGX whose card was checked (its owner's consent to send
%% "fed-messages", a charter version in common), if this owner consented to
%% receive them.
serve_message(#{id := Id, from := From, self := Self, member := Member}, MsgJson, Own, Send, Ctx1, Key, Req1) ->
    Msgs = <<"fed-messages">>,
    lists:member(Msgs, Send) orelse throw({403, <<"the sender's owner did not consent to send messages through relays">>}),
    lists:member(Msgs, maps:get(serve, Own)) orelse throw({403, <<"this DGX's owner did not consent to receive relayed messages">>}),
    byte_size(MsgJson) =< 262144 orelse throw({413, <<"too large">>}),
    Msg = try jiffy:decode(MsgJson, [return_maps]) catch _:_ -> throw({400, <<"not JSON">>}) end,
    {Status, Answer} = case vllm_messages:incoming_relayed(From, Member, Msg) of
                           ok -> {200, <<"{\"ok\":true}">>};
                           {error, Why} -> {400, jiffy:encode(#{<<"error">> => atom_to_binary(Why)})}
                       end,
    {RespH, RCtx} = vllm_relay_crypto:respond(Ctx1),
    Req2 = cowboy_req:stream_reply(200, #{<<"content-type">> => <<"application/octet-stream">>}, Req1),
    cowboy_req:stream_body(record($h, jiffy:encode(RespH)), nofin, Req2),
    {W1, C1} = vllm_relay_crypto:seal(RCtx, status_json(Status, [{<<"content-type">>, <<"application/json">>}]), false),
    {W2, _} = vllm_relay_crypto:seal(C1, Answer, true),
    cowboy_req:stream_body(iolist_to_binary([frames_records(W1), frames_records(W2)]), nofin, Req2),
    Receipt = vllm_relay_crypto:receipt(
                #{<<"id">> => Id, <<"from">> => From, <<"to">> => Self, <<"model">> => Msgs,
                  <<"prompt_tokens">> => 0, <<"generated_tokens">> => 0, <<"credits">> => 0,
                  <<"at">> => list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]))},
                Key),
    cowboy_req:stream_body(record($r, jiffy:encode(Receipt)), fin, Req2),
    note(#{role => server, id => Id, from => From, via => Member, model => Msgs, status => Status,
           bytes_in => byte_size(MsgJson)}),
    Req2.

%% http_call(BaseUrl, Method, PathQs, Headers, Body) -> {ok, Status, Headers, Body} | {error, Why}
http_call(Base, Method, PathQs, Headers, Body) ->
    #{host := Host, port := Port} = uri_string:parse(Base),
    case gun:open(binary_to_list(iolist_to_binary(Host)), Port, #{protocols => [http], retry => 0}) of
        {ok, Conn} ->
            try
                case gun:await_up(Conn, 5000) of
                    {ok, _} ->
                        Ref = gun:request(Conn, Method, PathQs,
                                          Headers ++ [{<<"content-length">>, integer_to_binary(byte_size(Body))}],
                                          Body, #{}),
                        case gun:await(Conn, Ref, 600000) of
                            {response, fin, S, RH} -> {ok, S, RH, <<>>};
                            {response, nofin, S, RH} ->
                                case gun:await_body(Conn, Ref, 600000) of
                                    {ok, B} when byte_size(B) =< ?MAX_BODY -> {ok, S, RH, B};
                                    {ok, _} -> {error, answer_too_large};
                                    E -> E
                                end;
                            E -> E
                        end;
                    E -> E
                end
            after gun:close(Conn)
            end;
        E -> E
    end.

%% answer(Result, RespCtx, Req) -> {InTokens, OutTokens}: the status first,
%% then the body, sealed; the last frame flagged.
answer({ok, Status, RH, RB}, RCtx, Req) ->
    {W1, C1} = vllm_relay_crypto:seal(RCtx, status_json(Status, RH), false),
    {W2, _} = vllm_relay_crypto:seal(C1, RB, true),
    cowboy_req:stream_body(iolist_to_binary([frames_records(W1), frames_records(W2)]), nofin, Req),
    body_usage(RB);
answer({stream, Conn, Ref, Status, RH}, RCtx, Req) ->
    {W1, C1} = vllm_relay_crypto:seal(RCtx, status_json(Status, RH), false),
    cowboy_req:stream_body(frames_records(W1), nofin, Req),
    Timeout = vllm_config:get(gun_stream_timeout, 300000),
    try stream_answer(Conn, Ref, C1, Req, Timeout, {0, 0})
    after vllm_peer_conn:release(Conn, Ref)
    end;
answer({error, Why}, RCtx, Req) ->
    E = jiffy:encode(#{<<"error">> => iolist_to_binary(io_lib:format("~p", [Why]))}),
    answer({ok, 502, [{<<"content-type">>, <<"application/json">>}], E}, RCtx, Req);
answer(Other, RCtx, Req) ->
    answer({error, Other}, RCtx, Req).

stream_answer(Conn, Ref, Ctx, Req, Timeout, Usage) ->
    case gun:await(Conn, Ref, Timeout) of
        {data, nofin, D} ->
            {W, Ctx1} = vllm_relay_crypto:seal(Ctx, D, false),
            cowboy_req:stream_body(frames_records(W), nofin, Req),
            stream_answer(Conn, Ref, Ctx1, Req, Timeout, sse_usage(D, Usage));
        {data, fin, D} ->
            {W, _} = vllm_relay_crypto:seal(Ctx, D, true),
            cowboy_req:stream_body(frames_records(W), nofin, Req),
            sse_usage(D, Usage);
        {error, _} ->
            {W, _} = vllm_relay_crypto:seal(Ctx, <<>>, true),
            cowboy_req:stream_body(frames_records(W), nofin, Req),
            Usage
    end.

status_json(Status, RH) ->
    jiffy:encode(#{<<"status">> => Status,
                   <<"content_type">> => proplists:get_value(<<"content-type">>, RH, <<"application/json">>),
                   <<"headers">> => maps:from_list([{K, V} || {K, V} <- RH,
                                                    lists:member(K, [<<"content-range">>, <<"accept-ranges">>, <<"location">>])])}).

body_usage(RB) ->
    try jiffy:decode(RB, [return_maps]) of
        #{<<"usage">> := U} -> usage(U);
        _ -> {0, 0}
    catch _:_ -> {0, 0}
    end.

%% A stream's usage: OpenAI's last chunk (stream_options.include_usage).
sse_usage(D, Acc) ->
    case re:run(D, <<"\"usage\":\\s*(\\{[^}]*\\})">>, [global, {capture, all_but_first, binary}]) of
        {match, Ms} ->
            try usage(jiffy:decode(lists:last(lists:last(Ms)), [return_maps])) of
                {0, 0} -> Acc;
                U -> U
            catch _:_ -> Acc
            end;
        nomatch -> Acc
    end.

usage(U) when is_map(U) ->
    In = maps:get(<<"prompt_tokens">>, U, maps:get(<<"input_tokens">>, U, 0)),
    Out = maps:get(<<"completion_tokens">>, U, maps:get(<<"output_tokens">>, U, 0)),
    {num(In), num(Out)};
usage(_) -> {0, 0}.

num(N) when is_integer(N) -> N;
num(_) -> 0.

share(Model) ->
    maps:get(Model, vllm_config:get(federation_relay_share, #{}), 0).

read_all(Req0, Acc) ->
    {More, Data, Req} = cowboy_req:read_body(Req0, #{length => 1048576, period => 15000}),
    A = <<Acc/binary, Data/binary>>,
    byte_size(A) =< ?MAX_BODY orelse throw({413, <<"too large">>}),
    case More of
        more -> read_all(Req, A);
        ok -> {A, Req}
    end.

only(K, Recs) ->
    case [P || {K2, P} <- Recs, K2 =:= K] of
        [P] -> P;
        _ -> throw({400, <<"malformed relay body">>})
    end.

json(B) -> try jiffy:decode(B, [return_maps]) catch _:_ -> throw({400, <<"malformed relay body">>}) end.

%% ── At the sender ───────────────────────────────────────────────────────────

%% prepare(To, Via, RequestJson, DeadlineS) -> {ok, P} | {error, Why}: the
%% sealed request for To's card, from a route Via offers here
%% (vllm_relay:view/0), with this DGX's owner's consent to send its model.
prepare(To, Via, RequestJson, DeadlineS) ->
    try jiffy:decode(RequestJson, [return_maps]) of
        #{<<"model">> := Model} when is_binary(Model) -> prepare(To, Via, RequestJson, Model, DeadlineS);
        _ -> {error, bad_request}
    catch _:_ -> {error, bad_request}
    end.

%% prepare(To, Via, Plain, Model, DeadlineS): Plain sealed as it is; Model
%% names the consent and route ("fed-tasks" for a task).
prepare(To, Via, RequestJson, Model, DeadlineS) ->
    try
        Own = own(),
        #{id := OwnId} = Own,
        lists:member(Model, maps:get(send, Own, [])) orelse throw({error, not_consented_to_send_this_model}),
        Route = [R || #{<<"to">> := T, <<"path">> := [V | _], <<"model">> := M, <<"usable">> := true} = R
                          <- maps:get(<<"routes">>, vllm_relay:view(), []), T =:= To, V =:= Via, M =:= Model],
        %% Or a route a search found and checked (vllm_route_search): its
        %% relays, each one consenting, may be more than the hop limit.
        Learned = case vllm_route_search:learned(To) of
                      {ok, Via, LR} when Route =:= [] -> LR;
                      _ -> undefined
                  end,
        (Route =/= [] orelse Learned =/= undefined) orelse throw({error, no_usable_route}),
        ToDer = case vllm_relay:card_of_node(To) of
                    #{der := D} -> D;
                    undefined -> throw({error, no_card})
                end,
        {OwnCard, _} = vllm_relay:own_card(),
        Self = vllm_federation_ledger:self_name(),
        Id = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
        {H, Ctx} = vllm_relay_crypto:request(#{id => Id, from => Self, to => To, deadline => DeadlineS, card => OwnId},
                                             ToDer, vllm_alert_crypto:own_key()),
        {Wire, _} = vllm_relay_crypto:seal(Ctx, RequestJson, true),
        Body = iolist_to_binary([record($h, jiffy:encode(H)), record($c, jiffy:encode(OwnCard)), frames_records(Wire)]),
        Hops = case Learned of
                   undefined -> vllm_config:get(federation_relay_hops, 2) - 1;
                   LRoute -> length(LRoute) - 2                       % its relays
               end,
        Headers = relay_headers(#{id => Id, from => Self, to => To, path => [Self], hops => Hops, deadline => DeadlineS}),
        {ok, #{ctx => Ctx, body => Body, headers => Headers, to_der => ToDer, id => Id, model => Model,
               to => To, via => Via, self => Self}}
    catch
        throw:{error, _} = Err -> Err;
        error:{badkey, _} -> {error, bad_request};
        C:Why:St ->
            logger:warning("vllm_relay_forward: preparing for ~s via ~s failed: ~p:~p ~p", [To, Via, C, Why, St]),
            {error, Why}
    end.

%% post(P) -> {ok, Conn, Stream} | {error, Why}: sent to Via, its answer's
%% status read: 200 or nothing was relayed.
post(#{via := Via, self := Self, body := Body, headers := Headers, id := Id, to := To}) ->
    case vllm_federation:peer_link(Via) of
        {error, W} -> {error, {via, W}};
        {ok, Conn, Token} ->
            Stream = vllm_fed_forward:open_stream(Conn, <<"POST">>, <<"/federation/relay">>,
                                                  [{<<"x-proxy-auth">>, Token}, {<<"x-proxy-from">>, Self},
                                                   {<<"content-type">>, <<"application/octet-stream">>} | Headers],
                                                  true, byte_size(Body)),
            gun:data(Conn, Stream, fin, Body),
            Timeout = vllm_config:get(gun_request_timeout, 300000),
            case gun:await(Conn, Stream, Timeout) of
                {response, nofin, 200, _} -> {ok, Conn, Stream};
                {response, nofin, Code, _} ->
                    E = case gun:await_body(Conn, Stream, 10000) of {ok, B} -> B; _ -> <<>> end,
                    vllm_peer_conn:release(Conn, Stream),
                    note(#{role => sender, id => Id, to => To, via => Via, refused => Code, why => E}),
                    {error, {refused, Code, E}};
                {response, fin, Code, _} ->
                    vllm_peer_conn:release(Conn, Stream),
                    {error, {refused, Code, <<>>}};
                {error, W} ->
                    vllm_peer_conn:release(Conn, Stream),
                    {error, W}
            end
    end.

%% send(To, Via, RequestJson, DeadlineS) -> {ok, Status, ContentType, Body, Info} | {error, Why}
%% One relayed request, its answer gathered whole.
send(To, Via, RequestJson, DeadlineS) ->
    case prepare(To, Via, RequestJson, DeadlineS) of
        {error, _} = E -> E;
        {ok, P} ->
            case post(P) of
                {error, _} = E -> E;
                {ok, Conn, Stream} ->
                    try
                        Out = receive_answer(Conn, Stream, P,
                                             fun(Event, Acc) -> collect(Event, Acc) end, #{parts => []}),
                        case Out of
                            #{status := Status, ct := CT, parts := Parts, info := Info} ->
                                {ok, Status, CT, iolist_to_binary(lists:reverse(Parts)), Info};
                            #{error := Why} -> {error, Why};
                            _ -> {error, incomplete}
                        end
                    after
                        vllm_peer_conn:release(Conn, Stream)
                    end
            end
    end.

%% send_task(To, Via, Method, PathQs, {Headers, Body}) -> {ok, Status, Hdrs, Body} | {error, Why}
%% A task-runner exchange (vllm_fed_forward), sealed for To, through Via.
send_task(To, Via, Method, PathQs, {Headers, Body}) ->
    case byte_size(Body) =< task_max() of
        false -> {error, too_large};
        true ->
            Desc = iolist_to_binary(jiffy:encode(#{<<"method">> => Method, <<"path">> => PathQs, <<"headers">> => Headers})),
            Plain = <<?TASK_MAGIC, (byte_size(Desc)):32, Desc/binary, Body/binary>>,
            Deadline = erlang:system_time(second) + vllm_config:get(federation_relay_task_deadline_s, 900),
            case prepare(To, Via, Plain, <<"fed-tasks">>, Deadline) of
                {error, _} = E -> E;
                {ok, P} ->
                    case post(P) of
                        {error, _} = E -> E;
                        {ok, Conn, Stream} ->
                            try receive_answer(Conn, Stream, P, fun(Ev, Acc) -> collect(Ev, Acc) end, #{parts => []}) of
                                #{status := S, hdrs := H, ct := CT, parts := Ps, info := #{complete := true}} ->
                                    {ok, S, H#{<<"content-type">> => CT}, iolist_to_binary(lists:reverse(Ps))};
                                #{error := Why} -> {error, Why};
                                _ -> {error, incomplete}
                            after
                                vllm_peer_conn:release(Conn, Stream)
                            end
                    end
            end
    end.

%% send_message(To, Via, MsgJson) -> ok | {error, Why}: a message
%% (vllm_messages), sealed for To, through Via, as the service "fed-messages".
send_message(To, Via, MsgJson) ->
    Plain = <<?MSG_MAGIC, MsgJson/binary>>,
    Deadline = erlang:system_time(second) + vllm_config:get(federation_relay_deadline_s, 300),
    case prepare(To, Via, Plain, <<"fed-messages">>, Deadline) of
        {error, _} = E -> E;
        {ok, P} ->
            case post(P) of
                {error, _} = E -> E;
                {ok, Conn, Stream} ->
                    try receive_answer(Conn, Stream, P, fun(Ev, Acc) -> collect(Ev, Acc) end, #{parts => []}) of
                        #{status := 200, info := #{complete := true}} -> ok;
                        #{status := S, parts := Ps} -> {error, {S, iolist_to_binary(lists:reverse(Ps))}};
                        #{error := Why} -> {error, Why};
                        _ -> {error, incomplete}
                    after
                        vllm_peer_conn:release(Conn, Stream)
                    end
            end
    end.

collect({status, S, CT, H}, Acc) -> Acc#{status => S, ct => CT, hdrs => H};
collect({data, D}, #{parts := Ps} = Acc) -> Acc#{parts => [D | Ps]};
collect({done, Info}, Acc) -> Acc#{info => Info};
collect({error, Why}, Acc) -> Acc#{error => Why}.

%% to_client(To, Via, RequestJson, Req0) -> {ok, Req, {In, Out}} | {error, Why}
%% The sender's last resort (vllm_handler): the answer streams to the client
%% as it arrives. {error, _} means nothing reached the client: it may still
%% run here.
to_client(To, Via, RequestJson, Req0) ->
    Deadline = erlang:system_time(second) + vllm_config:get(federation_relay_deadline_s, 300),
    case prepare(To, Via, RequestJson, Deadline) of
        {error, _} = E -> E;
        {ok, P} ->
            case post(P) of
                {error, _} = E -> E;
                {ok, Conn, Stream} ->
                    try
                        Out = receive_answer(Conn, Stream, P, fun(Ev, Acc) -> to_client_event(Ev, Acc) end,
                                             #{req => Req0}),
                        case Out of
                            #{started := true, req := Req, info := #{receipt := R}} ->
                                {ok, Req, receipt_usage(R)};
                            #{started := true, req := Req} ->
                                {ok, Req, {0, 0}};
                            #{error := Why} ->
                                {error, Why};
                            _ ->
                                {error, no_answer}
                        end
                    after
                        vllm_peer_conn:release(Conn, Stream)
                    end
            end
    end.

to_client_event({status, S, CT, _H}, #{req := Req0} = Acc) ->
    Req = cowboy_req:stream_reply(S, #{<<"content-type">> => CT, <<"x-fvllmp-relayed">> => <<"1">>}, Req0),
    Acc#{req => Req, started => true};
to_client_event({data, D}, #{req := Req, started := true} = Acc) ->
    cowboy_req:stream_body(D, nofin, Req), Acc;
to_client_event({done, Info}, #{req := Req, started := true} = Acc) ->
    cowboy_req:stream_body(<<>>, fin, Req), Acc#{info => Info};
to_client_event({error, Why}, #{started := true, req := Req} = Acc) ->
    cowboy_req:stream_body(<<>>, fin, Req), Acc#{error_after_start => Why};
to_client_event({error, Why}, Acc) ->
    Acc#{error => Why};
to_client_event(_, Acc) ->
    Acc.

%% receive_answer: reads the records as they arrive, opens the frames and
%% calls Fun({status, S, CT, Hdrs} | {data, D} | {done, Info} | {error, Why}, Acc).
%% Info: complete, receipt_ok, receipt, id. A receipt that checks is
%% counted in the ledger: received from Via.
receive_answer(Conn, Stream, P, Fun, Acc0) ->
    Timeout = vllm_config:get(gun_request_timeout, 300000),
    answer_loop(Conn, Stream, P, Fun, Acc0, #{buf => <<>>, rctx => undefined, first => true, receipt => null}, Timeout).

answer_loop(Conn, Stream, P, Fun, Acc, St, Timeout) ->
    case gun:await(Conn, Stream, Timeout) of
        {data, IsFin, D} ->
            case feed(<<(maps:get(buf, St))/binary, D/binary>>, P, Fun, Acc, St) of
                {error, Why, Acc1} -> Fun({error, Why}, Acc1);
                {Acc1, St1} when IsFin =:= fin -> finish_answer(P, Fun, Acc1, St1);
                {Acc1, St1} -> answer_loop(Conn, Stream, P, Fun, Acc1, St1, Timeout)
            end;
        {error, Why} ->
            Fun({error, Why}, Acc)
    end.

feed(Bytes, #{ctx := Ctx} = P, Fun, Acc, St) ->
    {Recs, Rest} = records(Bytes),
    lists:foldl(
      fun(_, {error, _, _} = E) -> E;
         ({$h, H}, {A, S}) ->
              case vllm_relay_crypto:response(Ctx, json_or_null(H)) of
                  {ok, RCtx} -> {A, S#{rctx => RCtx}};
                  _ -> {error, bad_answer_header, A}
              end;
         ({$f, F}, {A, #{rctx := RCtx} = S}) when RCtx =/= undefined ->
              case vllm_relay_crypto:open(RCtx, F) of
                  {ok, Ps, RCtx1} -> plains(Ps, P, Fun, A, S#{rctx => RCtx1});
                  {error, W} -> {error, {cannot_open_answer, W}, A}
              end;
         ({$r, R}, {A, S}) -> {A, S#{receipt => json_or_null(R)}};
         (_, {A, _}) -> {error, malformed_answer, A}
      end, {Acc, St#{buf => Rest}}, Recs).

plains([], _P, _Fun, A, S) -> {A, S};
plains([Pl | Rest], P, Fun, A, #{first := true} = S) ->
    case json_or_null(Pl) of
        #{<<"status">> := Status, <<"content_type">> := CT} = J ->
            plains(Rest, P, Fun, Fun({status, Status, CT, maps:get(<<"headers">>, J, #{})}, A), S#{first => false});
        _ -> {error, malformed_answer, A}
    end;
plains([Pl | Rest], P, Fun, A, S) ->
    A1 = case Pl of <<>> -> A; _ -> Fun({data, Pl}, A) end,
    plains(Rest, P, Fun, A1, S).

finish_answer(#{to_der := ToDer, id := Id, to := To, via := Via, model := Model}, Fun, Acc,
              #{rctx := RCtx, receipt := Receipt, first := First}) ->
    Complete = RCtx =/= undefined andalso vllm_relay_crypto:finish(RCtx) =:= ok,
    ReceiptOk = is_map(Receipt) andalso vllm_relay_crypto:check_receipt(Receipt, ToDer) =:= ok
                andalso maps:get(<<"id">>, Receipt, x) =:= Id,
    ReceiptOk andalso begin
        {In, Out} = receipt_usage(Receipt),
        vllm_federation_ledger:record(received, Via, Model, In, Out)
    end,
    note(#{role => sender, id => Id, to => To, via => Via, complete => Complete,
           receipt_ok => ReceiptOk, receipt => Receipt}),
    Info = #{complete => Complete, receipt_ok => ReceiptOk, receipt => Receipt, id => Id},
    case First of
        true -> Fun({error, empty_answer}, Acc);
        false -> Fun({done, Info}, Acc)
    end.

receipt_usage(R) when is_map(R) ->
    {num(maps:get(<<"prompt_tokens">>, R, 0)), num(maps:get(<<"generated_tokens">>, R, 0))};
receipt_usage(_) -> {0, 0}.

json_or_null(B) -> try jiffy:decode(B, [return_maps]) catch _:_ -> null end.

%% POST /relay/send?to=&via= — this DGX only (the gate's :8402 passes only
%% /federation/relay). Answers as the server answered, with the receipt's
%% check in x-relay-receipt.
local_send(Req0) ->
    Qs = cowboy_req:parse_qs(Req0),
    To = proplists:get_value(<<"to">>, Qs), Via = proplists:get_value(<<"via">>, Qs),
    case {cowboy_req:method(Req0), cowboy_req:header(<<"x-proxy-auth">>, Req0), is_binary(To) andalso is_binary(Via)} of
        {<<"POST">>, undefined, true} ->
            {Body, Req1} = try read_all(Req0, <<>>) catch throw:_ -> {<<>>, Req0} end,
            case send(To, Via, Body, erlang:system_time(second) + 300) of
                {ok, Status, CT, RB, #{receipt_ok := ROk, complete := Done, id := Id}} when is_integer(Status) ->
                    cowboy_req:reply(Status, #{<<"content-type">> => CT, <<"x-relay-id">> => Id,
                                               <<"x-relay-receipt">> => atom_to_binary(ROk),
                                               <<"x-relay-complete">> => atom_to_binary(Done)}, RB, Req1);
                {error, Why} ->
                    reply(502, iolist_to_binary(io_lib:format("~p", [Why])), Req1)
            end;
        {_, Auth, _} when Auth =/= undefined ->
            reply(403, <<"this DGX only">>, Req0);
        _ ->
            reply(400, <<"POST /relay/send?to=<dgx>&via=<partner> with a chat body">>, Req0)
    end.

%% ── Shared ──────────────────────────────────────────────────────────────────

own() ->
    case vllm_relay:own_card() of
        {_, Info} -> Info;
        undefined -> #{}
    end.

%% record(Kind, Payload) and records(Bytes) -> {[{Kind, Payload}], Rest}
record(K, P0) ->
    P = iolist_to_binary(P0),
    <<K:8, (byte_size(P)):32, P/binary>>.

records(B) -> records(B, []).
records(<<K:8, L:32, P:L/binary, Rest/binary>>, Acc) -> records(Rest, [{K, P} | Acc]);
records(Rest, Acc) -> {lists:reverse(Acc), Rest}.

%% Sealed wire bytes (one or more frames) as $f records, one per frame.
frames_records(<<>>) -> <<>>;
frames_records(<<L:32, F:L/binary, Rest/binary>>) ->
    <<(record($f, <<L:32, F/binary>>))/binary, (frames_records(Rest))/binary>>.

%% The last relayed requests this DGX saw, any role, for /federation.
note(M) ->
    catch begin
        N = ets:update_counter(?RECENT, seq, 1, {seq, 0}),
        ets:insert(?RECENT, {N, M#{at => erlang:system_time(second)}}),
        ets:delete(?RECENT, N - 50)
    end,
    ok.

recent() ->
    try lists:reverse([M || {N, M} <- lists:keysort(1, ets:tab2list(?RECENT)), is_integer(N)])
    catch _:_ -> []
    end.

reply(Code, Msg, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>}, jiffy:encode(#{<<"error">> => Msg}), Req).
