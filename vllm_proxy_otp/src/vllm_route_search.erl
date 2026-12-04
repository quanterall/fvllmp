%%% vllm_route_search — finding a route to a node or an owner that no route
%%% this node knows of reaches (docs/MESSAGES-DESIGN.md, M2b; the owner's
%%% decisions of 2026-11-21: only owners who consented to receive messages
%%% can be found, by node name or owner key fingerprint, at most 6 hops, for
%%% messages first).
%%%
%%% Nodes already advertise the routes they know, within the relay hop limit
%%% (vllm_relay). Beyond it, a node asks: search(Target)
%%%   1. locally: a partner, or a route or card held here;
%%%   2. else in rings of 2, 4 and 6 hops: the request goes to every partner,
%%%      signed with this node's key and carrying its relay card; each node
%%%      that gets it, once per id, answers if it is the target (and its owner
%%%      consented to receive messages through relays) or knows a route to
%%%      it, and otherwise passes it on to its own partners if its owner
%%%      consented to relay, one hop less;
%%%   3. the answer travels back along the path the request came: each node
%%%      on it learns "the target is reached through this neighbour" for
%%%      10 minutes (next/2), and adds its own card;
%%%   4. the asking node checks every card on the route (signatures, each
%%%      relay's consent to relay, the target's consent to receive messages,
%%%      a charter version all of them accepted) before it uses it.
%%% A message then goes hop by hop as any relayed message: sealed end to end,
%%% every relay checking it as usual. The request carries only the target's
%%% node name or owner key fingerprint, never a message. 60 requests an
%%% hour per asking node are passed on here.
%%%
%%% Partner to partner: POST /federation/route-search (the request),
%%% POST /federation/route-found (the answer, backwards), with the member
%%% token over the pinned link.
-module(vllm_route_search).
-behaviour(gen_server).

-export([start_link/0, search/1, search_async/1, next/2, learned/1,
         incoming_search/2, incoming_found/2, search_message/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(SEEN, vllm_route_search_seen).        %% {Id, Expires}
-define(LEARNED, vllm_route_search_learned).  %% {To, Via, Route, Expires}
-define(RESULTS, vllm_route_search_results).  %% {Id, [Result]}
-define(RATE, vllm_route_search_rate).        %% {{Origin, Hour}, Count}
-define(MSGS, <<"fed-messages">>).
-define(LEARN_S, 600).
-define(DEADLINE_S, 60).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    [ets:new(T, [named_table, public, set]) || T <- [?SEEN, ?LEARNED, ?RESULTS, ?RATE]],
    erlang:send_after(60000, self(), prune),
    {ok, #{searching => #{}}}.

handle_call(_M, _F, S) -> {reply, {error, unknown}, S}.
handle_cast(_M, S) -> {noreply, S}.
handle_info(prune, S) ->
    erlang:send_after(60000, self(), prune),
    Now = now_s(),
    ets:select_delete(?SEEN, [{{'_', '$1'}, [{'<', '$1', Now}], [true]}]),
    ets:select_delete(?LEARNED, [{{'_', '_', '_', '$1'}, [{'<', '$1', Now}], [true]}]),
    ets:select_delete(?RATE, [{{{'_', '$1'}, '_'}, [{'<', '$1', Now div 3600}], [true]}]),
    case ets:info(?RESULTS, size) > 1000 of true -> ets:delete_all_objects(?RESULTS); false -> ok end,
    {noreply, S};
handle_info(_M, S) -> {noreply, S}.
terminate(_R, _S) -> ok.
code_change(_O, S, _E) -> {ok, S}.

%% ── At the asking node ──────────────────────────────────────────────────────

%% search(Target) -> {ok, [Result]} | {error, Why}. Target: #{node => N} or
%% #{owner_sha256 => Hex}. A Result: #{node, owner, owner_sha256, route
%% (from this node to the target, both ends included), hops, how}.
search(Target0) ->
    case target(Target0) of
        {error, _} = E -> E;
        Target ->
            case local(Target) of
                [_ | _] = Found -> {ok, Found};
                [] -> rings(Target, rings())
            end
    end.

%% search_async(To): a search for the node To, at most once in 5 minutes
%% (vllm_messages, for a message no route reaches yet).
search_async(To) ->
    Key = {searched, To},
    Now = now_s(),
    case ets:lookup(?SEEN, Key) of
        [{_, E}] when E > Now -> ok;
        _ ->
            ets:insert(?SEEN, {Key, Now + 300}),
            spawn(fun() -> catch search(#{node => To}) end),
            ok
    end.

rings() ->
    Max = vllm_config:get(route_search_max_hops, 6),
    [R || R <- [2, 4, 6], R =< Max].

rings(_Target, []) -> {ok, []};
rings(Target, [Ring | More]) ->
    Id = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
    case request(Id, Target, Ring) of
        {error, _} = E -> E;
        {ok, Req} ->
            ets:insert(?SEEN, {Id, now_s() + ?DEADLINE_S}),
            ets:insert(?RESULTS, {Id, []}),
            Self = self_name(),
            [send(P, <<"/federation/route-search">>, Req) || {P, _} <- vllm_federation:peer_names(), P =/= Self,
                                                             vllm_federation:peer_charter_ok(P)],
            case wait_results(Id, now_ms() + 2000 * Ring) of
                [] -> rings(Target, More);
                Found -> {ok, Found}
            end
    end.

wait_results(Id, Until) ->
    case ets:lookup(?RESULTS, Id) of
        [{_, [_ | _]}] ->
            timer:sleep(300),    % a moment for other answers
            [{_, R2}] = ets:lookup(?RESULTS, Id),
            lists:sort(fun(A, B) -> maps:get(hops, A) =< maps:get(hops, B) end, R2);
        _ ->
            case now_ms() >= Until of
                true -> [];
                false -> timer:sleep(200), wait_results(Id, Until)
            end
    end.

request(Id, Target, Ring) ->
    case {vllm_relay:own_card(), vllm_alert_crypto:own_key()} of
        {undefined, _} -> {error, no_own_card};
        {_, undefined} -> {error, no_own_key};
        {{Card, _}, Key} ->
            Self = self_name(),
            Deadline = now_s() + ?DEADLINE_S,
            R = #{<<"id">> => Id, <<"origin">> => Self, <<"target">> => tj(Target), <<"deadline">> => Deadline},
            Sig = base64:encode(public_key:sign(search_message(R), sha256, Key)),
            {ok, R#{<<"sig">> => Sig, <<"card">> => Card, <<"ttl">> => Ring - 1, <<"path">> => [Self]}}
    end.

%% What the asking node signs.
search_message(#{<<"id">> := Id, <<"origin">> := O, <<"target">> := T, <<"deadline">> := D}) ->
    {K, V} = case T of
                 #{<<"node">> := N} -> {<<"node">>, N};
                 #{<<"owner_sha256">> := S} -> {<<"owner">>, S}
             end,
    iolist_to_binary([<<"fvllmp-route-search|">>, Id, $|, O, $|, K, $|, V, $|, integer_to_binary(D)]).

%% A route this node knows already: a partner, a relay route, a card here.
local(#{node := N}) ->
    case lists:keymember(N, 1, vllm_federation:peer_names()) of
        true -> [#{node => N, owner => owner_of(N), owner_sha256 => sha_of(N), route => [self_name(), N], hops => 1, how => partner}];
        false -> known_route(N)
    end;
local(#{owner_sha256 := S}) ->
    lists:append([local(#{node => N}) || N <- nodes_of_owner(S)]).

known_route(N) ->
    case vllm_relay:service_route(?MSGS, N) of
        none ->
            case learned(N) of
                {ok, _Via, Route} -> [#{node => N, owner => owner_of(N), owner_sha256 => sha_of(N), route => Route,
                                        hops => length(Route) - 1, how => learned}];
                none -> []
            end;
        Via -> [#{node => N, owner => owner_of(N), owner_sha256 => sha_of(N), route => [self_name(), Via, N],
                  hops => 2, how => advertised}]
    end.

%% ── At every node: a request from a partner ─────────────────────────────────

incoming_search(Member, R) ->
    try
        check_request(Member, R),
        spawn(fun() -> catch handle_search(Member, R) end),
        ok
    catch throw:Why -> {error, Why}
    end.

check_request(Member, #{<<"id">> := Id, <<"origin">> := O, <<"target">> := T, <<"deadline">> := D,
                        <<"sig">> := Sig, <<"card">> := Card, <<"ttl">> := Ttl, <<"path">> := Path} = R)
  when is_binary(Id), is_binary(O), is_map(T), is_integer(D), is_binary(Sig), is_map(Card), is_integer(Ttl), is_list(Path) ->
    Now = now_s(),
    Self = self_name(),
    re:run(Id, <<"^[0-9a-f]{32}$">>) =/= nomatch orelse throw(bad_id),
    (D > Now andalso D =< Now + ?DEADLINE_S + 5) orelse throw(past_deadline),
    (Ttl >= 0 andalso Ttl =< 6) orelse throw(bad_ttl),
    (Path =/= [] andalso hd(Path) =:= O andalso lists:last(Path) =:= Member andalso length(Path) =< 7) orelse throw(bad_path),
    lists:member(Self, Path) andalso throw(loops),
    _ = target(target_in(T)),
    Info = case vllm_relay:check_card(Card, Now) of
               {ok, #{node := O} = I} -> I;
               {ok, _} -> throw(card_not_the_origin);
               {error, W} -> throw(W)
           end,
    vllm_relay:verify(search_message(R), Sig, vllm_relay:cert_key(maps:get(der, Info))) orelse throw(bad_signature),
    common_charter([Info]) orelse throw(no_charter_in_common),
    lists:member(O, vllm_relay:blocked()) andalso throw(blocked),
    case ets:insert_new(?SEEN, {Id, D}) of
        true -> ok;
        false -> throw(seen)
    end,
    Hour = Now div 3600,
    ets:update_counter(?RATE, {O, Hour}, 1, {{O, Hour}, 0}) =< 60 orelse throw(rate_limited),
    ok;
check_request(_, _) ->
    throw(malformed).

handle_search(Member, #{<<"id">> := Id, <<"origin">> := O, <<"target">> := T, <<"ttl">> := Ttl, <<"path">> := Path} = R) ->
    Self = self_name(),
    {Own, OwnCard} = own(),
    Target = target_in(T),
    Me = case Target of
             #{node := N} -> N =:= Self;
             #{owner_sha256 := S} -> S =:= maps:get(owner_sha256, Own, undefined)
         end,
    Findable = lists:member(?MSGS, maps:get(serve, Own, [])),
    Relay = maps:get(relay, Own, false),
    if
        Me andalso Findable ->
            %% The target: the route is the request's path, then this node.
            found_back(Member, #{<<"id">> => Id, <<"origin">> => O, <<"route">> => Path ++ [Self],
                                 <<"cards">> => [OwnCard]});
        Relay ->
            case known_here(Target) of
                {ok, Rest, Cards} ->
                    %% Known from here: through this node, which relays.
                    found_back(Member, #{<<"id">> => Id, <<"origin">> => O, <<"route">> => Path ++ [Self | Rest],
                                         <<"cards">> => [OwnCard | Cards]}),
                    learn(lists:last(Rest), hd(Rest), [Self | Rest]);
                none when Ttl > 0 ->
                    Next = R#{<<"ttl">> => Ttl - 1, <<"path">> => Path ++ [Self]},
                    [send(P, <<"/federation/route-search">>, Next)
                     || {P, _} <- vllm_federation:peer_names(), not lists:member(P, Path), P =/= Member,
                        vllm_federation:peer_charter_ok(P)];
                none -> ok
            end;
        true -> ok
    end.

%% known_here(Target) -> {ok, RouteFromHereWithoutSelf, Cards} | none
known_here(Target) ->
    Ns = case Target of
             #{node := N} -> [N];
             #{owner_sha256 := S} -> nodes_of_owner(S)
         end,
    case [{R, C} || N <- Ns, {R, C} <- [route_here(N)], R =/= none] of
        [{R, C} | _] -> {ok, R, C};
        [] -> none
    end.

route_here(N) ->
    Findable = fun(Info) -> lists:member(?MSGS, maps:get(serve, Info, [])) end,
    case vllm_relay:card_of_node(N) of
        undefined -> {none, []};
        #{} = Info ->
            case Findable(Info) of
                false -> {none, []};
                true ->
                    Card = card_json(N),
                    case lists:keymember(N, 1, vllm_federation:peer_names()) of
                        true -> {[N], [Card]};
                        false ->
                            case vllm_relay:service_route(?MSGS, N) of
                                none -> {none, []};
                                Via -> {[Via, N], [card_json(Via), Card]}
                            end
                    end
            end
    end.

%% ── The answer, backwards ───────────────────────────────────────────────────

found_back(To, F) -> send(To, <<"/federation/route-found">>, F).

incoming_found(Member, #{<<"id">> := Id, <<"origin">> := O, <<"route">> := Route, <<"cards">> := Cards} = F)
  when is_binary(Id), is_binary(O), is_list(Route), is_list(Cards), length(Route) =< 8, length(Cards) =< 8 ->
    Self = self_name(),
    case {index(Self, Route), index(Member, Route)} of
        {I, J} when is_integer(I), is_integer(J), J =:= I + 1 ->
            Target = lists:last(Route),
            case I of
                1 when O =:= Self -> accept(Id, Route, Cards);    % learns once checked
                1 -> {error, not_the_origin};
                _ ->
                    learn(Target, Member, lists:nthtail(I - 1, Route)),
                    {_, OwnCard} = own(),
                    found_back(lists:nth(I - 1, Route), F#{<<"cards">> => [OwnCard | Cards]}),
                    ok
            end;
        _ -> {error, not_on_the_route}
    end;
incoming_found(_, _) ->
    {error, malformed}.

%% At the asking node: every card checks, every relay consented to relay,
%% the target to receive messages, a charter version all accepted.
accept(Id, Route, Cards) ->
    Now = now_s(),
    Infos = [I || C <- Cards, is_map(C), {ok, I} <- [vllm_relay:check_card(C, Now)]],
    ByNode = maps:from_list([{maps:get(node, I), I} || I <- Infos]),
    [_Self | Rest] = Route,
    Target = lists:last(Route),
    Relays = lists:droplast(Rest),
    Ok = lists:all(fun(N) -> maps:is_key(N, ByNode) end, Rest)
         andalso lists:all(fun(N) -> maps:get(relay, maps:get(N, ByNode), false) end, Relays)
         andalso lists:member(?MSGS, maps:get(serve, maps:get(Target, ByNode, #{}), []))
         andalso common_charter([maps:get(N, ByNode) || N <- Rest]),
    case Ok of
        false -> {error, route_not_acceptable};
        true ->
            [vllm_relay:learn_card(C) || C <- Cards],
            learn(Target, hd(Rest), Route),
            TI = maps:get(Target, ByNode),
            Res = #{node => Target, owner => maps:get(owner, TI, null), owner_sha256 => maps:get(owner_sha256, TI, null),
                    route => Route, hops => length(Route) - 1, how => searched},
            case ets:lookup(?RESULTS, Id) of
                [{_, L}] -> ets:insert(?RESULTS, {Id, [Res | L]});
                [] -> ok
            end,
            ok
    end.

%% ── Learned routes ──────────────────────────────────────────────────────────

learn(To, Via, Route) ->
    ets:insert(?LEARNED, {To, Via, Route, now_s() + ?LEARN_S}).

%% learned(To) -> {ok, Via, Route} | none
learned(To) ->
    Now = now_s(),
    case ets:lookup(?LEARNED, To) of
        [{_, Via, Route, E}] when E > Now -> {ok, Via, Route};
        _ -> none
    end.

%% next(To, Avoid) -> Partner | none: at a relay, the neighbour a search
%% answer came from for To (vllm_relay_forward:pass_on/2).
next(To, Avoid) ->
    case learned(To) of
        {ok, Via, _} -> case lists:member(Via, Avoid) of true -> none; false -> Via end;
        none -> none
    end.

%% ── helpers ─────────────────────────────────────────────────────────────────

target(#{node := N} = T) when is_binary(N) ->
    case re:run(N, <<"^[a-z0-9][a-z0-9._-]{0,62}$">>) of nomatch -> {error, bad_target}; _ -> T end;
target(#{owner_sha256 := S} = T) when is_binary(S) ->
    case re:run(S, <<"^[0-9a-f]{64}$">>) of nomatch -> {error, bad_target}; _ -> T end;
target(_) -> {error, bad_target}.

target_in(#{<<"node">> := N}) -> #{node => N};
target_in(#{<<"owner_sha256">> := S}) -> #{owner_sha256 => S};
target_in(_) -> throw(bad_target).

tj(#{node := N}) -> #{<<"node">> => N};
tj(#{owner_sha256 := S}) -> #{<<"owner_sha256">> => S}.

own() ->
    case vllm_relay:own_card() of
        {Card, Info} -> {Info, Card};
        undefined -> {#{}, null}
    end.

card_json(N) ->
    case vllm_relay:card_json_of_node(N) of
        undefined -> null;
        C -> C
    end.

nodes_of_owner(S) -> vllm_relay:nodes_of_owner(S).

owner_of(N) -> case vllm_relay:card_of_node(N) of #{owner := O} -> O; _ -> null end.
sha_of(N) -> case vllm_relay:card_of_node(N) of #{owner_sha256 := S} -> S; _ -> null end.

common_charter(Infos) ->
    {Own, _} = own(),
    Sets = [maps:get(charter, Own, []) | [maps:get(charter, I, []) || I <- Infos]],
    lists:foldl(fun(L, Acc) -> [X || X <- Acc, lists:member(X, L)] end, hd(Sets), tl(Sets)) =/= [].

index(X, L) -> index(X, L, 1).
index(_, [], _) -> undefined;
index(X, [X | _], I) -> I;
index(X, [_ | T], I) -> index(X, T, I + 1).

send(Peer, Path, Body) ->
    spawn(fun() -> catch vllm_federation:post_to_peer(Peer, Path, jiffy:encode(Body, [force_utf8])) end).

self_name() ->
    case vllm_federation_ledger:self_name() of <<>> -> <<"this-dgx">>; N -> N end.

now_s() -> erlang:system_time(second).
now_ms() -> erlang:system_time(millisecond).
