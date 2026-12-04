%%% vllm_messages — messages between nodes: owner to owner, application to
%%% application, standalone or about a task (docs/MESSAGES-DESIGN.md, M1).
%%%
%%% Why: nodes run each other's tasks, but their owners and applications
%%% could say nothing to each other through the federation ("your input is
%%% missing", "our node is down tonight"). Alerts are written by watchdogs,
%%% go only to direct partners and have no replies.
%%%
%%% A message is sealed for the receiving node and signed by the sending one
%%% (vllm_alert_crypto, as alerts), and goes over the pinned-TLS link with the
%%% member token to POST /federation/messages. Not delivered: kept in the
%%% outbox and retried with back-off for 72 h, then marked undelivered. The
%%% sender's copy shows queued, delivered or undelivered. Only partners whose
%%% owners signed the charter take part (vllm_federation:peer_charter_ok/1).
%%% The charter does not judge messages: they are conversation, not work (the
%%% owner's decision, 2026-11-21). Kept 80 days (messages_keep_days).
%%%
%%% Who may claim what, on the sending node (local API, POST/GET /messages):
%%%   - the owner's local API key (federation.sh message key; the proxy holds
%%%     its SHA-256 in federation/owner-api.key): from "owner";
%%%   - the node's task key (the task runner, as for /fed-forward): from
%%%     "app:<name>" only, the application the runner vouches for (M3).
-module(vllm_messages).
-behaviour(gen_server).

-export([start_link/0, send/1, receive_envelope/2, incoming_relayed/3, list/1, mark_read/2, local_identity/1, validate/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(SAVE_FILE, "/app/state/messages.term").
-define(MAX_BODY, 65536).
-define(MAX_SUBJECT, 200).
-define(PER_HOUR, 60).
-define(RETRY_TTL_S, 72 * 3600).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% send(#{from, to_node, to, subject, body, task?, reply_to?}) -> {ok, Id} | {error, Why}
send(M) ->
    %% A node no route reaches yet: search for one first (vllm_route_search,
    %% rings of 2, 4 and 6 hops; at most about 25 s).
    case maps:get(<<"to_node">>, M, undefined) of
        To when is_binary(To) ->
            case reachable(To) of
                true -> ok;
                false -> catch vllm_route_search:search(#{node => To})
            end;
        _ -> ok
    end,
    gen_server:call(?MODULE, {send, M}, 10000).

reachable(To) ->
    lists:keymember(To, 1, vllm_federation:peer_names())
        orelse vllm_relay:service_route(<<"fed-messages">>, To) =/= none
        orelse vllm_route_search:learned(To) =/= none.

%% A sealed message from the member Member (POST /federation/messages).
receive_envelope(Member, Env) -> gen_server:call(?MODULE, {incoming, Member, Env}, 10000).

%% A message relayed to this node (vllm_relay_forward:serve_message/7): the
%% relay's crypto already authenticated From (its card) and kept it sealed.
incoming_relayed(From, Via, Msg) -> gen_server:call(?MODULE, {relayed, From, Via, Msg}, 10000).

%% list(#{box => in | out | all, who => owner | {app, Name}, task => {Node, Id} | any}) -> [Message]
list(Filter) -> gen_server:call(?MODULE, {list, Filter}, 10000).

mark_read(Ids, Who) -> gen_server:call(?MODULE, {read, Ids, Who}, 10000).

%% local_identity(Headers) -> owner | runner | none: who calls the local API.
local_identity(H) ->
    case {maps:get(<<"x-fvllmp-owner-key">>, H, undefined), maps:get(<<"x-fed-tasks-key">>, H, undefined)} of
        {K, _} when is_binary(K) ->
            case hash_ok(K, vllm_config:get(owner_api_key_file, "/app/federation/owner-api.key")) of
                true -> owner;
                false -> none
            end;
        {_, K} when is_binary(K) ->
            case hash_ok(K, vllm_config:get(fed_tasks_key_file, "/app/federation/fed-tasks.key")) of
                true -> runner;
                false -> none
            end;
        _ -> none
    end.

hash_ok(Key, File) ->
    case file:read_file(File) of
        {ok, Stored} ->
            Want = string:trim(Stored),
            Got = binary:encode_hex(crypto:hash(sha256, Key), lowercase),
            byte_size(Want) =:= 64 andalso crypto:hash_equals(Want, Got);
        _ -> false
    end.

%% validate(Map) -> ok | {error, Why}: the fields of a message as sent.
validate(#{<<"from">> := F, <<"to_node">> := TN, <<"to">> := T, <<"subject">> := S, <<"body">> := B} = M)
  when is_binary(F), is_binary(TN), is_binary(T), is_binary(S), is_binary(B) ->
    Task = maps:get(<<"task">>, M, null),
    Re = maps:get(<<"reply_to">>, M, null),
    if
        not (F =:= <<"owner">> orelse binary_part(<<F/binary, "    ">>, 0, 4) =:= <<"app:">>) -> {error, bad_from};
        not (T =:= <<"owner">> orelse binary_part(<<T/binary, "    ">>, 0, 4) =:= <<"app:">>) -> {error, bad_to};
        byte_size(S) > ?MAX_SUBJECT -> {error, subject_too_long};
        byte_size(B) > ?MAX_BODY -> {error, body_too_long};
        S =:= <<>>, B =:= <<>> -> {error, empty};
        true ->
            case {Task, Re} of
                {null, _} -> ok;
                {#{<<"origin_node">> := ON, <<"origin_id">> := OI}, _} when is_binary(ON), is_binary(OI) -> ok;
                _ -> {error, bad_task}
            end
    end;
validate(_) ->
    {error, missing_fields}.

%% ── gen_server ──────────────────────────────────────────────────────────────

init([]) ->
    S0 = #{msgs => #{}, outbox => []},
    S = case file:read_file(save_file()) of
            {ok, Bin} -> try binary_to_term(Bin, [safe]) of
                             #{msgs := _} = Saved -> maps:merge(S0, Saved);
                             _ -> S0
                         catch _:_ -> S0
                         end;
            _ -> S0
        end,
    erlang:send_after(5000, self(), tick),
    {ok, S#{flushing => false}}.

handle_call({send, M0}, _From, #{msgs := Ms, outbox := Out} = S) ->
    case validate(M0) of
        {error, _} = E -> {reply, E, S};
        ok ->
            From = maps:get(<<"from">>, M0),
            To = maps:get(<<"to_node">>, M0),
            Now = now_s(),
            Recent = length([1 || #{<<"box">> := <<"out">>, <<"from">> := F, <<"at">> := At} <- maps:values(Ms),
                                  F =:= From, Now - At < 3600]),
            Known = reachable(To),
            if
                Recent >= ?PER_HOUR -> {reply, {error, rate_limited}, S};
                not Known -> {reply, {error, unknown_node}, S};
                true ->
                    Id = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
                    M = maps:with([<<"from">>, <<"to_node">>, <<"to">>, <<"subject">>, <<"body">>, <<"task">>, <<"reply_to">>], M0),
                    Msg = M#{<<"id">> => Id, <<"from_node">> => self_name(), <<"at">> => Now},
                    Local = Msg#{<<"box">> => <<"out">>, <<"status">> => <<"queued">>},
                    S1 = S#{msgs := Ms#{Id => Local},
                            outbox := Out ++ [#{id => Id, to => To, msg => Msg, created => Now, tries => 0, next_at => Now}]},
                    {reply, {ok, Id}, flush(save(S1))}
            end
    end;
handle_call({incoming, Member, Env}, _From, #{msgs := Ms} = S) ->
    case open_envelope(Member, Env) of
        {ok, #{<<"id">> := Id} = M} ->
            case maps:is_key(Id, Ms) of
                true -> {reply, ok, S};            % a retry of one already here
                false ->
                    In = M#{<<"box">> => <<"in">>, <<"received">> => now_s(), <<"read">> => false},
                    logger:notice("vllm_messages: from ~s/~s to ~s: ~s",
                                  [Member, maps:get(<<"from">>, M), maps:get(<<"to">>, M), maps:get(<<"subject">>, M)]),
                    {reply, ok, save(S#{msgs := Ms#{Id => In}})}
            end;
        {error, Why} = E ->
            logger:warning("vllm_messages: a message from ~s refused (~p)", [Member, Why]),
            {reply, E, S}
    end;
handle_call({relayed, From, Via, M0}, _From, #{msgs := Ms} = S) ->
    case check_plain(From, M0) of
        {ok, #{<<"id">> := Id} = M} ->
            case maps:is_key(Id, Ms) of
                true -> {reply, ok, S};
                false ->
                    In = M#{<<"box">> => <<"in">>, <<"received">> => now_s(), <<"read">> => false, <<"via">> => Via},
                    logger:notice("vllm_messages: from ~s/~s (relayed by ~s) to ~s: ~s",
                                  [From, maps:get(<<"from">>, M), Via, maps:get(<<"to">>, M), maps:get(<<"subject">>, M)]),
                    {reply, ok, save(S#{msgs := Ms#{Id => In}})}
            end;
        {error, Why} = E ->
            logger:warning("vllm_messages: a relayed message from ~s refused (~p)", [From, Why]),
            {reply, E, S}
    end;
handle_call({list, F}, _From, #{msgs := Ms} = S) ->
    Box = maps:get(box, F, all),
    Who = maps:get(who, F, owner),
    Task = maps:get(task, F, any),
    L = [M || M <- maps:values(Ms),
              Box =:= all orelse maps:get(<<"box">>, M) =:= atom_to_binary(Box),
              visible(Who, M),
              Task =:= any orelse about(Task, M)],
    {reply, lists:sort(fun(A, B) -> maps:get(<<"at">>, A) >= maps:get(<<"at">>, B) end, L), S};
handle_call({read, Ids, Who}, _From, #{msgs := Ms} = S) ->
    Ms1 = maps:map(fun(Id, #{<<"box">> := <<"in">>} = M) ->
                           case lists:member(Id, Ids) andalso visible(Who, M) of
                               true -> M#{<<"read">> => true};
                               false -> M
                           end;
                      (_, M) -> M
                   end, Ms),
    {reply, ok, save(S#{msgs := Ms1})};
handle_call(_Msg, _From, S) ->
    {reply, {error, unknown}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(tick, S) ->
    erlang:send_after(vllm_config:get(messages_tick_ms, 30000), self(), tick),
    {noreply, flush(prune(save(S)))};
handle_info({flushed, Done}, #{outbox := Out, msgs := Ms} = S) ->
    Now = now_s(),
    {Out1, Ms1} = lists:foldl(
        fun(#{id := Id} = E, {OAcc, MAcc}) ->
                case maps:get(Id, Done, undefined) of
                    ok -> {OAcc, set_status(Id, <<"delivered">>, Now, MAcc)};
                    undefined -> {OAcc ++ [E], MAcc};
                    Err ->
                        T = maps:get(tries, E) + 1,
                        case Now - maps:get(created, E) > ?RETRY_TTL_S of
                            true ->
                                logger:warning("vllm_messages: ~s to ~s undelivered after 72 h (~0p)", [Id, maps:get(to, E), Err]),
                                {OAcc, set_status(Id, <<"undelivered">>, Now, MAcc)};
                            false ->
                                Back = min(3600, 15 * (1 bsl min(T, 8))),
                                {OAcc ++ [E#{tries := T, next_at := Now + Back}], MAcc}
                        end
                end
        end, {[], Ms}, Out),
    {noreply, save(S#{outbox := Out1, msgs := Ms1, flushing := false})};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, S) -> _ = save(S), ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% ── delivery ────────────────────────────────────────────────────────────────

flush(#{flushing := Since} = S) when is_integer(Since) ->
    case now_s() - Since > 300 of true -> flush(S#{flushing := false}); false -> S end;
flush(#{outbox := []} = S) -> S;
flush(#{outbox := Out} = S) ->
    Now = now_s(),
    case [E || #{next_at := T} = E <- Out, T =< Now] of
        [] -> S;
        Due ->
            Me = self(),
            Self = self_name(),
            Key = vllm_alert_crypto:own_key(),
            spawn(fun() ->
                          Done = maps:from_list([{Id, try deliver(Self, To, M, Key) catch C:R -> {error, {C, R}} end}
                                                 || #{id := Id, to := To, msg := M} <- Due]),
                          Me ! {flushed, Done}
                  end),
            S#{flushing := Now}
    end.

deliver(_Self, _To, _M, undefined) -> {error, no_own_key};
deliver(Self, To, M, Key) ->
    case lists:keymember(To, 1, vllm_federation:peer_names()) of
        true -> deliver_direct(Self, To, M, Key);
        %% Not a partner: through a relay that carries messages (M2), sealed
        %% end to end; the destination checks the charter in common.
        false ->
            Via = case vllm_relay:service_route(<<"fed-messages">>, To) of
                      none -> case vllm_route_search:learned(To) of
                                  {ok, V, _} -> V;
                                  none -> none
                              end;
                      V -> V
                  end,
            case Via of
                none ->
                    %% The route a search found has expired: search again.
                    vllm_route_search:search_async(To),
                    {error, no_route};
                _ -> vllm_relay_forward:send_message(To, Via, iolist_to_binary(jiffy:encode(M, [force_utf8])))
            end
    end.

deliver_direct(Self, To, M, Key) ->
    case {vllm_federation:peer_charter_ok(To), vllm_federation:peer_cert(To)} of
        {false, _} -> {error, charter};
        {_, undefined} -> {error, no_pinned_certificate};
        {true, Cert} ->
            Env = vllm_alert_crypto:seal(jiffy:encode(M, [force_utf8]), Self, To, Cert, Key),
            case vllm_federation:post_to_peer(To, <<"/federation/messages">>, jiffy:encode(Env)) of
                ok -> ok;
                {ok, _} -> ok;
                Other -> Other
            end
    end.

open_envelope(Member, Env) when is_binary(Member), is_map(Env) ->
    case {vllm_federation:peer_charter_ok(Member), vllm_federation:peer_cert(Member), vllm_alert_crypto:own_key()} of
        {false, _, _} -> {error, charter};
        {_, undefined, _} -> {error, no_certificate_for_member};
        {_, _, undefined} -> {error, no_own_key};
        {true, Cert, Key} ->
            case vllm_alert_crypto:open(Env, self_name(), Cert, Key) of
                {ok, Plain} ->
                    try jiffy:decode(Plain, [return_maps]) of
                        M -> check_plain(Member, M)
                    catch _:_ -> {error, bad_message}
                    end;
                E -> E
            end
    end;
open_envelope(_, _) ->
    {error, malformed}.

%% check_plain(Sender, Message) -> {ok, Message} | {error, Why}: from the node
%% that sent it, for this node, a valid message.
check_plain(Sender, #{<<"id">> := Id, <<"from_node">> := FN, <<"to_node">> := TN, <<"at">> := At} = M)
  when is_binary(Id), byte_size(Id) =:= 32, is_integer(At) ->
    case {FN =:= Sender, TN =:= self_name(), validate(M)} of
        {true, true, ok} -> {ok, maps:with([<<"id">>, <<"from_node">>, <<"from">>, <<"to_node">>, <<"to">>,
                                            <<"subject">>, <<"body">>, <<"task">>, <<"reply_to">>, <<"at">>], M)};
        {false, _, _} -> {error, not_from_this_member};
        {_, false, _} -> {error, not_for_this_node};
        {_, _, E} -> E
    end;
check_plain(_, _) ->
    {error, bad_message}.

%% ── helpers ─────────────────────────────────────────────────────────────────

%% The owner sees every message; an application only those to or from it.
visible(owner, _M) -> true;
visible({app, Name}, M) ->
    A = <<"app:", Name/binary>>,
    case maps:get(<<"box">>, M) of
        <<"in">> -> maps:get(<<"to">>, M) =:= A;
        <<"out">> -> maps:get(<<"from">>, M) =:= A
    end.

about({Node, Id}, #{<<"task">> := #{<<"origin_node">> := N, <<"origin_id">> := I}}) -> N =:= Node andalso I =:= Id;
about(_, _) -> false.

set_status(Id, St, Now, Ms) ->
    case maps:get(Id, Ms, undefined) of
        undefined -> Ms;
        M -> Ms#{Id => M#{<<"status">> => St, <<"status_at">> => Now}}
    end.

prune(#{msgs := Ms} = S) ->
    Keep = 86400 * vllm_config:get(messages_keep_days, 80),
    Now = now_s(),
    S#{msgs := maps:filter(fun(_, M) -> Now - maps:get(<<"at">>, M, Now) =< Keep end, Ms)}.

save(S) ->
    _ = file:write_file(save_file(), term_to_binary(maps:with([msgs, outbox], S))),
    S.

save_file() -> vllm_config:get(messages_state_file, ?SAVE_FILE).

self_name() ->
    case vllm_federation_ledger:self_name() of
        <<>> -> <<"this-dgx">>;
        N -> N
    end.

now_s() -> erlang:system_time(second).
