%%% vllm_callback — a DGX behind NAT serving its partner's requests, over a
%%% channel it opens itself (design, open question 8; 2026-11-21).
%%%
%%% Why: a DGX behind NAT (no public address, no port forwarded) can call its
%%% partners but cannot be called: it could borrow, never lend. Here it keeps
%%% a long poll open to a partner its owner chose (federation.sh callback-to
%%% <partner>), over the same pinned TLS and member token as all its calls;
%%% the partner hands it, on that poll, the requests it would have forwarded
%%% to it, and it streams the answers back.
%%%
%%% At the reachable partner P (the peer is configured with the url
%%% callback://<name>, its certificate pinned as usual):
%%%   POST /federation/callback       (from the member N, through :8402)
%%%     the body: N's /scheduler answer, which P reads instead of polling N;
%%%     answered with the next request for N (JSON: id, path, headers, body
%%%     in base64) or, after ?WAIT_MS, 204.
%%%   POST /federation/callback/<id>  (from N) the answer: a first line of
%%%     JSON {status, headers}, then the body, streamed. P passes it to the
%%%     request process waiting for it as gun messages, so vllm_handler
%%%     treats it as any partner's stream.
%%%   forward/4 (vllm_federation:forward/4 for such a peer).
%%%
%%% At N (federation_callback_to: [P]): one client loop per partner; each
%%% request runs on N's own vllm-proxy (loopback) as that partner's request
%%% (its charter check, the lent slots, the ledger), authenticated there by a
%%% secret of this proxy's own (internal_token/1, authenticate/1).
%%%
%%% Only model requests travel this way; alerts, burst signals and tasks to a
%%% DGX behind NAT do not (it sends its own to its partners as usual).
-module(vllm_callback).
-behaviour(gen_server).

-export([start_link/0, forward/4, snapshot/1, internal_token/1, authenticate/1]).
-export([init/2]).                                   %% cowboy: /federation/callback[/<id>]
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(SNAP, vllm_callback_snapshots).   %% {Name, SchedulerMap, AtMs}
-define(WAIT_MS, 25000).
-define(MAX_QUEUE, 16).
-define(PT, {?MODULE, secret}).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% ── At the partner (P) ──────────────────────────────────────────────────────

%% forward(Name, Body, PathQs, ReqHeaders) -> {stream, AnswerPid, Ref, Status, Headers} | {error, Why}
forward(Name, Body, PathQs, _ReqHeaders) ->
    Id = binary:encode_hex(crypto:strong_rand_bytes(12), lowercase),
    Ref = make_ref(),
    Headers = maps:from_list([{<<"content-type">>, <<"application/json">>},
                              {<<"x-proxy-from">>, vllm_federation_ledger:self_name()}
                              | vllm_charter_accept:outbound_headers()]),
    Job = #{<<"id">> => Id, <<"path">> => to_bin(PathQs), <<"headers">> => Headers,
            <<"body">> => base64:encode(iolist_to_binary(Body))},
    case gen_server:call(?MODULE, {enqueue, Name, Id, Job, self(), Ref}) of
        ok ->
            Timeout = vllm_config:get(gun_request_timeout, 300000),
            receive
                {callback_response, Ref, AnswerPid, Status, RH} -> {stream, AnswerPid, Ref, Status, RH}
            after Timeout ->
                gen_server:cast(?MODULE, {drop, Id}),
                {error, callback_timeout}
            end;
        {error, _} = E -> E
    end.

%% snapshot(Name) -> {ok, SchedulerMap} | none: N's latest status, from its
%% poll (for vllm_federation's own poll of a callback peer).
snapshot(Name) ->
    try ets:lookup(?SNAP, Name) of
        [{_, Map, At}] -> case erlang:system_time(millisecond) - At < 2 * ?WAIT_MS of
                              true -> {ok, Map};
                              false -> none
                          end;
        [] -> none
    catch _:_ -> none
    end.

%% cowboy handler
init(Req0, State) ->
    Member = case vllm_federation:authenticate_peer(cowboy_req:header(<<"x-proxy-auth">>, Req0, <<>>)) of
                 {ok, M} when is_binary(M) -> M;
                 _ -> undefined
             end,
    Req = case {cowboy_req:method(Req0), Member, cowboy_req:binding(id, Req0)} of
              {_, undefined, _} -> reply(403, <<"a member's token, please">>, Req0);
              {<<"POST">>, M2, undefined} -> poll(M2, Req0);
              {<<"POST">>, M2, Id} -> answer(M2, Id, Req0);
              _ -> reply(405, <<"POST">>, Req0)
          end,
    {ok, Req, State}.

poll(Member, Req0) ->
    {ok, Body, Req} = cowboy_req:read_body(Req0, #{length => 4194304}),
    case catch jiffy:decode(Body, [return_maps]) of
        Snap when is_map(Snap) -> ets:insert(?SNAP, {Member, Snap, erlang:system_time(millisecond)});
        _ -> ok
    end,
    case gen_server:call(?MODULE, {poll, Member, self()}) of
        {job, Job} -> cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, jiffy:encode(Job), Req);
        wait ->
            receive
                {job, Job} -> cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, jiffy:encode(Job), Req)
            after ?WAIT_MS ->
                case gen_server:call(?MODULE, {unwait, Member, self()}) of
                    ok -> cowboy_req:reply(204, #{}, <<>>, Req);
                    %% a job was handed to this poll as it timed out: ours
                    sent -> receive {job, Job2} -> cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>},
                                                                    jiffy:encode(Job2), Req)
                            after 5000 -> cowboy_req:reply(204, #{}, <<>>, Req)
                            end
                end
            end
    end.

answer(Member, Id, Req0) ->
    case gen_server:call(?MODULE, {take, Member, Id}) of
        {ok, Requester, Ref} ->
            {Head, Rest, Req1} = read_head(Req0, <<>>),
            #{<<"status">> := Status} = H = jiffy:decode(Head, [return_maps]),
            RH = [{K, V} || {K, V} <- maps:to_list(maps:get(<<"headers">>, H, #{})), is_binary(V)],
            Requester ! {callback_response, Ref, self(), Status, RH},
            Rest =/= <<>> andalso (Requester ! {gun_data, self(), Ref, nofin, Rest}),
            Req2 = stream_on(Requester, Ref, Req1),
            reply(200, <<"delivered">>, Req2);
        {error, Why} ->
            reply(404, atom_to_binary(Why), Req0)
    end.

read_head(Req0, Acc) ->
    {More, Data, Req} = cowboy_req:read_body(Req0, #{length => 65536, period => 15000}),
    A = <<Acc/binary, Data/binary>>,
    case binary:split(A, <<"\n">>) of
        [Head, Rest] -> {Head, Rest, Req};
        [_] when More =:= more, byte_size(A) < 65536 -> read_head(Req, A);
        [_] -> {A, <<>>, Req}
    end.

stream_on(Requester, Ref, Req0) ->
    case cowboy_req:has_body(Req0) of
        false -> Requester ! {gun_data, self(), Ref, fin, <<>>}, Req0;
        true ->
            {More, Data, Req} = cowboy_req:read_body(Req0, #{length => 65536, period => 300000}),
            case More of
                more -> Requester ! {gun_data, self(), Ref, nofin, Data}, stream_on(Requester, Ref, Req);
                ok -> Requester ! {gun_data, self(), Ref, fin, Data}, Req
            end
    end.

reply(Code, Msg, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>}, jiffy:encode(#{<<"message">> => Msg}), Req).

%% ── At the DGX behind NAT (N) ───────────────────────────────────────────────

%% internal_token(Partner) -> what this proxy's own loopback call carries to
%% run a request of Partner's; authenticate/1 recognises it.
internal_token(Partner) ->
    <<"callback:", (secret())/binary, ":", Partner/binary>>.

authenticate(<<"callback:", Rest/binary>>) ->
    case binary:split(Rest, <<":">>) of
        [S, Partner] ->
            Ok = byte_size(S) =:= byte_size(secret()) andalso crypto:hash_equals(S, secret())
                 andalso lists:member(Partner, [to_bin(P) || P <- vllm_config:get(federation_callback_to, [])]),
            case Ok of true -> {ok, Partner}; false -> error end;
        _ -> error
    end;
authenticate(_) ->
    error.

secret() ->
    case persistent_term:get(?PT, undefined) of
        undefined -> S = binary:encode_hex(crypto:strong_rand_bytes(32), lowercase), persistent_term:put(?PT, S), S;
        S -> S
    end.

client(Partner) ->
    try client_once(Partner)
    catch C:R -> logger:notice("vllm_callback: channel to ~s: ~p:~p", [Partner, C, R]), timer:sleep(5000)
    end,
    client(Partner).

client_once(Partner) ->
    Snap = local_scheduler(),
    case vllm_federation:peer_link(Partner) of
        {error, Why} -> logger:info("vllm_callback: ~s not reachable (~p)", [Partner, Why]), timer:sleep(5000);
        {ok, Conn, Token} ->
            Ref = gun:post(Conn, <<"/federation/callback">>,
                           [{<<"x-proxy-auth">>, Token}, {<<"content-type">>, <<"application/json">>}], Snap,
                           #{reply_to => self()}),
            try gun:await(Conn, Ref, ?WAIT_MS + 15000) of
                {response, nofin, 200, _} ->
                    {ok, B} = gun:await_body(Conn, Ref, 60000),
                    Job = jiffy:decode(B, [return_maps]),
                    spawn(fun() -> run_job(Partner, Job) end);
                {response, _, 204, _} -> ok;
                {response, _, Code, _} -> logger:info("vllm_callback: ~s answered ~p", [Partner, Code]), timer:sleep(5000);
                {error, Why} -> logger:info("vllm_callback: ~s: ~p", [Partner, Why]), timer:sleep(2000)
            after
                vllm_peer_conn:release(Conn, Ref)
            end
    end.

local_scheduler() ->
    case httpc:request(get, {local_url("/scheduler"), []}, [{timeout, 5000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, B}} -> B;
        _ -> <<"{}">>
    end.

local_url(Path) -> vllm_config:get(federation_callback_local, "http://127.0.0.1:8002") ++ Path.

%% Runs Partner's request here (this proxy, loopback, as Partner's) and
%% streams the answer back to Partner.
run_job(Partner, #{<<"id">> := Id, <<"path">> := Path, <<"headers">> := H, <<"body">> := B64}) ->
    #{host := Host, port := Port} = uri_string:parse(local_url("")),
    {ok, L} = gun:open(binary_to_list(iolist_to_binary(Host)), Port, #{protocols => [http], retry => 0}),
    {ok, _} = gun:await_up(L, 5000),
    Headers = [{K, V} || {K, V} <- maps:to_list(H), is_binary(V)] ++ [{<<"x-proxy-auth">>, internal_token(Partner)}],
    LRef = gun:post(L, Path, Headers, base64:decode(B64)),
    Timeout = vllm_config:get(gun_request_timeout, 300000),
    {Status, RH, Fin} = case gun:await(L, LRef, Timeout) of
                            {response, F, S, Hs} -> {S, Hs, F};
                            {error, Why} -> {502, [], {error, Why}}
                        end,
    {ok, Conn, Token} = vllm_federation:peer_link(Partner),
    Head = jiffy:encode(#{<<"status">> => Status,
                          <<"headers">> => maps:from_list([{K, V} || {K, V} <- RH, K =:= <<"content-type">>])}),
    Out = gun:post(Conn, <<"/federation/callback/", Id/binary>>,
                   [{<<"x-proxy-auth">>, Token}, {<<"content-type">>, <<"application/octet-stream">>}],
                   #{reply_to => self()}),
    gun:data(Conn, Out, nofin, <<Head/binary, "\n">>),
    case Fin of
        nofin -> pipe_local(L, LRef, Conn, Out, Timeout);
        _ -> gun:data(Conn, Out, fin, <<>>)
    end,
    _ = gun:await(Conn, Out, 30000),
    vllm_peer_conn:release(Conn, Out),
    gun:close(L).

pipe_local(L, LRef, Conn, Out, Timeout) ->
    case gun:await(L, LRef, Timeout) of
        {data, nofin, D} -> gun:data(Conn, Out, nofin, D), pipe_local(L, LRef, Conn, Out, Timeout);
        {data, fin, D} -> gun:data(Conn, Out, fin, D);
        {error, _} -> gun:data(Conn, Out, fin, <<>>)
    end.

%% ── gen_server: the queues at P, the client loops at N ──────────────────────

init([]) ->
    ets:new(?SNAP, [named_table, public, set]),
    [spawn_link(fun() -> client(to_bin(P)) end) || P <- vllm_config:get(federation_callback_to, [])],
    {ok, #{queues => #{}, waiting => #{}, pending => #{}}}.

handle_call({enqueue, Name, Id, Job, Pid, Ref}, _From, #{queues := Q, waiting := W, pending := P} = S) ->
    P1 = P#{Id => {Name, Pid, Ref}},
    case maps:get(Name, W, []) of
        [Poller | More] ->
            Poller ! {job, Job},
            {reply, ok, S#{waiting := W#{Name => More}, pending := P1}};
        [] ->
            Queue = maps:get(Name, Q, []),
            case length(Queue) >= ?MAX_QUEUE of
                true -> {reply, {error, callback_queue_full}, S};
                false -> {reply, ok, S#{queues := Q#{Name => Queue ++ [Job]}, pending := P1}}
            end
    end;
handle_call({poll, Name, Pid}, _From, #{queues := Q, waiting := W} = S) ->
    case maps:get(Name, Q, []) of
        [Job | More] -> {reply, {job, Job}, S#{queues := Q#{Name => More}}};
        [] -> {reply, wait, S#{waiting := W#{Name => maps:get(Name, W, []) ++ [Pid]}}}
    end;
handle_call({unwait, Name, Pid}, _From, #{waiting := W} = S) ->
    case lists:member(Pid, maps:get(Name, W, [])) of
        true -> {reply, ok, S#{waiting := W#{Name => lists:delete(Pid, maps:get(Name, W, []))}}};
        false -> {reply, sent, S}
    end;
handle_call({take, Member, Id}, _From, #{pending := P} = S) ->
    case maps:get(Id, P, undefined) of
        {Member, Pid, Ref} -> {reply, {ok, Pid, Ref}, S#{pending := maps:remove(Id, P)}};
        {_, _, _} -> {reply, {error, not_yours}, S};
        undefined -> {reply, {error, no_such_request}, S}
    end;
handle_call(_Msg, _From, S) ->
    {reply, {error, unknown}, S}.

handle_cast({drop, Id}, #{queues := Q, pending := P} = S) ->
    {noreply, S#{queues := maps:map(fun(_, Js) -> [J || #{<<"id">> := I} = J <- Js, I =/= Id] end, Q),
                 pending := maps:remove(Id, P)}};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> list_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A).
