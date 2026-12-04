%%% vllm_federation_burst — an urgent signal for more capacity, and the
%%% emergency reserve that answers it (docs/FEDERATION-DESIGN.md, 8.2).
%%%
%%% Why: a DGX that suddenly needs more than its peers normally lend has no
%%% way to say so; it queues. Each owner can set an emergency reserve: slots
%%% per model (federation_burst_share) lent only in answer to an urgent
%%% signal, and only for a while (federation_burst_max_s, 15 min).
%%%
%%% Asking (this DGX is short): need(Model) is called when a request would
%%% wait here and no peer offers a free slot. At most once per
%%% federation_burst_signal_every_s (60 s) per model, it asks its peers, the
%%% nearest (poll round trip) first, for federation_burst_ask slots (2) for
%%% federation_burst_duration_s (600 s): POST /federation/burst, over the
%%% same pinned link and member token as everything else. Whatever is
%%% granted shows up in the lender's next offers: a poll is made at once, and
%%% the usual overflow sends the following requests there.
%%%
%%% Lending: grant(Member, Model, Ask, Seconds) gives up to what is left of
%%% the reserve, and nothing while this DGX's own requests wait (local work
%%% first). While a grant runs, the scheduler lends share + granted slots
%%% for that model (vllm_scheduler:profile/1), still keeping one slot local.
%%% The extra slots are offered like the normal share, to every member.
%%%
%%% Backfill (8.3): a peer asked for more than its reserve covers passes the
%%% signal on to its own other peers (hops_left, federation_burst_hops = 2;
%%% never back along the path). Whatever they lend it, it lends on to the
%%% DGX that asked, as extra slots, while its own new work goes to the peers
%%% that lent them (backfill_peers/1, read by the admission). So C short:
%%% B, without a reserve, gets 2 from A and lends 2 more to C; B's own work
%%% runs on A meanwhile. Every prompt still crosses one pairing only: C's
%%% run on B, B's on A.
%%%
%%% Prompts never go further than a direct pairing.
-module(vllm_federation_burst).
-behaviour(gen_server).

-export([start_link/0, need/1, grant/4, grant/6, extra/1, backfill_peers/1, status/0, tried/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-ifdef(TEST).
-export([reset/0]).
-endif.

-define(TAB, vllm_federation_burst_grants).    %% {Id, Member, Model, Slots, UntilMs}
-define(SIGNALS, vllm_federation_burst_signals). %% {Model, LastMs, Result}
-define(BACKFILL, vllm_federation_burst_backfill). %% {Id, Peer, Model, Slots, UntilMs}

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% ── Asking ──────────────────────────────────────────────────────────────────

%% need(Model): this DGX is short of slots for Model. Non-blocking.
-spec need(binary()) -> ok.
need(Model) when is_binary(Model) ->
    gen_server:cast(?MODULE, {need, Model});
need(_) ->
    ok.

%% ── Lending ─────────────────────────────────────────────────────────────────

%% grant(Member, Model, Ask, Seconds) -> {Granted, UntilMs}
-spec grant(binary(), binary(), integer(), integer()) -> {non_neg_integer(), integer()}.
grant(Member, Model, Ask, Seconds) ->
    gen_server:call(?MODULE, {grant, Member, Model, Ask, Seconds}).

%% grant(Member, Model, Ask, Seconds, Path, HopsLeft): as grant/4 from the
%% reserve, then, for what it did not cover and while hops are left,
%% backfill from this DGX's other peers (not on Path). Runs in the caller's
%% process (the asks are HTTP calls to the peers).
-spec grant(binary(), binary(), integer(), integer(), [binary()], integer()) ->
          {non_neg_integer(), integer()}.
grant(Member, Model, Ask, Seconds, Path, HopsLeft) ->
    {Own, Until} = grant(Member, Model, Ask, Seconds),
    case Own < Ask andalso HopsLeft > 1 of
        false ->
            {Own, Until};
        true ->
            Self = vllm_federation_ledger:self_name(),
            Others = [P || #{name := N, status := St} = P <- vllm_federation:peer_status(),
                           St =/= unreachable, not lists:member(N, [Self | Path])],
            Lent = ask_peers(Model, Ask - Own, Seconds, [Self | Path], HopsLeft - 1, Others),
            Got = lists:sum([G || {_, G} <- Lent]),
            case Got > 0 of
                true ->
                    gen_server:call(?MODULE, {backfill, Member, Model, Lent, Seconds}),
                    vllm_federation:poll_now(),
                    {Own + Got, Until};
                false ->
                    {Own, Until}
            end
    end.

%% backfill_peers(Model) -> the peers this DGX's own work goes to while a
%% backfill runs (they lent it slots for it).
-spec backfill_peers(binary()) -> [binary()].
backfill_peers(Model) ->
    Now = now_ms(),
    try lists:usort([P || {_Id, P, Mo, _S, Until} <- ets:tab2list(?BACKFILL), Mo =:= Model, Until > Now])
    catch error:badarg -> []
    end.

%% extra(Model) -> reserve slots granted now for Model (lock-free).
-spec extra(binary()) -> non_neg_integer().
extra(Model) ->
    Now = now_ms(),
    try lists:sum([S || {_Id, _M, Mo, S, Until} <- ets:tab2list(?TAB), Mo =:= Model, Until > Now])
    catch error:badarg -> 0
    end.

-spec status() -> map().
status() ->
    Now = now_ms(),
    Grants = try [#{member => M, model => Mo, slots => S, left_s => (U - Now) div 1000}
                  || {_Id, M, Mo, S, U} <- ets:tab2list(?TAB), U > Now]
             catch error:badarg -> []
             end,
    Signals = try [#{model => Mo, ago_s => (Now - At) div 1000, result => R}
                   || {Mo, At, R} <- ets:tab2list(?SIGNALS)]
              catch error:badarg -> []
              end,
    Backfill = try [#{peer => P, model => Mo, slots => S, left_s => (U - Now) div 1000}
                    || {_Id, P, Mo, S, U} <- ets:tab2list(?BACKFILL), U > Now]
               catch error:badarg -> []
               end,
    #{<<"reserve">> => vllm_config:get(federation_burst_share, #{}),
      <<"granted">> => Grants, <<"signals">> => Signals, <<"backfill_from">> => Backfill}.

%% ── gen_server ──────────────────────────────────────────────────────────────

init([]) ->
    ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]),
    ets:new(?SIGNALS, [named_table, protected, set, {read_concurrency, true}]),
    ets:new(?BACKFILL, [named_table, protected, set, {read_concurrency, true}]),
    erlang:send_after(30000, self(), expire),
    {ok, #{}}.

handle_call({grant, Member, Model, Ask, Seconds}, _From, S) ->
    Now = now_ms(),
    Reserve = case maps:get(Model, vllm_config:get(federation_burst_share, #{}), 0) of
                  R when is_integer(R), R > 0 -> R;
                  _ -> 0
              end,
    LocalWaiting = try maps:get(queue_depth, vllm_scheduler:status(), 0) > 0
                   catch _:_ -> false
                   end,
    Granted = case LocalWaiting of
                  true -> 0;
                  false -> max(0, min(max(0, Ask), Reserve - extra(Model)))
              end,
    MaxS = vllm_config:get(federation_burst_max_s, 900),
    Until = Now + 1000 * max(1, min(Seconds, MaxS)),
    case Granted > 0 of
        true ->
            ets:insert(?TAB, {make_ref(), Member, Model, Granted, Until}),
            logger:notice("vllm_federation_burst: ~b emergency slot(s) of ~s granted to ~s for ~b s",
                          [Granted, Model, Member, (Until - Now) div 1000]);
        false ->
            logger:notice("vllm_federation_burst: ~s asked ~b slot(s) of ~s; none granted "
                          "(reserve ~b, in use ~b, local waiting ~p)",
                          [Member, Ask, Model, Reserve, extra(Model), LocalWaiting])
    end,
    {reply, {Granted, Until}, S};
%% Backfill granted: lend Member as many extra slots as the peers lent this
%% DGX (a grant like any other), and send own work to those peers.
handle_call({backfill, Member, Model, Lent, Seconds}, _From, S) ->
    Now = now_ms(),
    Until = Now + 1000 * max(1, min(Seconds, vllm_config:get(federation_burst_max_s, 900))),
    Got = lists:sum([G || {_, G} <- Lent]),
    ets:insert(?TAB, {make_ref(), Member, Model, Got, Until}),
    [ets:insert(?BACKFILL, {make_ref(), Peer, Model, G, Until}) || {Peer, G} <- Lent, G > 0],
    logger:notice("vllm_federation_burst: backfill for ~s: ~p lent ~b slot(s) of ~s; lent on to ~s",
                  [Member, Lent, Got, Model, Member]),
    {reply, ok, S};
handle_call(reset, _From, S) ->
    ets:delete_all_objects(?TAB), ets:delete_all_objects(?SIGNALS), ets:delete_all_objects(?BACKFILL),
    {reply, ok, S};
handle_call(_Msg, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast({need, Model}, S) ->
    Now = now_ms(),
    Every = 1000 * vllm_config:get(federation_burst_signal_every_s, 60),
    case ets:lookup(?SIGNALS, Model) of
        [{_, Last, _}] when Now - Last < Every ->
            {noreply, S};
        _ ->
            ets:insert(?SIGNALS, {Model, Now, <<"asking">>}),
            Me = self(),
            spawn(fun() -> Me ! {asked, Model, Now, ask(Model)} end),
            {noreply, S}
    end;
handle_cast(_Msg, S) ->
    {noreply, S}.

%% tried(Model): an urgent signal for Model was sent and answered (relay,
%% the sender's last resort, comes only after it; vllm_handler).
tried(Model) ->
    try ets:lookup(?SIGNALS, Model) of
        [{_, _, R}] -> R =/= <<"asking">>;
        [] -> false
    catch _:_ -> false
    end.

handle_info({asked, Model, At, Result}, S) ->
    ets:insert(?SIGNALS, {Model, At, Result}),
    {noreply, S};
handle_info(expire, S) ->
    Now = now_ms(),
    ets:select_delete(?TAB, [{{'_', '_', '_', '_', '$1'}, [{'=<', '$1', Now}], [true]}]),
    ets:select_delete(?BACKFILL, [{{'_', '_', '_', '_', '$1'}, [{'=<', '$1', Now}], [true]}]),
    erlang:send_after(30000, self(), expire),
    {noreply, S};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

-ifdef(TEST).
reset() -> gen_server:call(?MODULE, reset).
-endif.

%% ── Internal ────────────────────────────────────────────────────────────────

%% Asks the peers that answer, nearest first, until the ask is covered.
ask(Model) ->
    Want = vllm_config:get(federation_burst_ask, 2),
    Secs = vllm_config:get(federation_burst_duration_s, 600),
    Hops = vllm_config:get(federation_burst_hops, 2),
    Self = vllm_federation_ledger:self_name(),
    Peers = [P || #{status := St} = P <- vllm_federation:peer_status(), St =/= unreachable],
    From = ask_peers(Model, Want, Secs, [Self], Hops, Peers),
    Got = lists:sum([G || {_, G} <- From]),
    case Got > 0 of
        true -> vllm_federation:poll_now();   %% offers change: see them at once
        false -> ok
    end,
    logger:notice("vllm_federation_burst: short of ~s; asked ~p peer(s) for ~b slot(s), granted ~p",
                  [Model, length(Peers), Want, From]),
    iolist_to_binary(io_lib:format("~b of ~b granted", [Got, Want])).

%% ask_peers(Model, Want, Secs, Path, HopsLeft, Peers) -> [{Peer, Granted}]:
%% nearest (poll round trip) first, until Want is covered.
ask_peers(Model, Want, Secs, Path, HopsLeft, Peers) ->
    Sorted = lists:sort(fun(A, B) -> maps:get(rtt_ms, A, 0) =< maps:get(rtt_ms, B, 0) end, Peers),
    {_, Got} = lists:foldl(
                 fun(_P, {Left, _} = Acc) when Left =< 0 -> Acc;
                    (#{name := Name}, {Left, Acc}) ->
                         Body = jiffy:encode(#{<<"model">> => Model, <<"ask">> => Left, <<"duration_s">> => Secs,
                                               <<"path">> => Path, <<"hops_left">> => HopsLeft}),
                         case vllm_federation:request_peer(Name, <<"/federation/burst">>, Body) of
                             {ok, RespBody} ->
                                 N = try maps:get(<<"granted">>, jiffy:decode(RespBody, [return_maps]), 0)
                                     catch _:_ -> 0
                                     end,
                                 case is_integer(N) andalso N > 0 of
                                     true -> {Left - N, [{Name, N} | Acc]};
                                     false -> {Left, Acc}
                                 end;
                             {error, _} ->
                                 {Left, Acc}
                         end
                 end, {Want, []}, Sorted),
    lists:reverse(Got).

now_ms() -> erlang:monotonic_time(millisecond).
