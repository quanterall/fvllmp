%%% vllm_model_health — is each model this DGX serves able to answer now?
%%%
%%% Why: the federation knew only whether the other DGX's proxy answered.
%%% Its per-model offers counted configured slots, never whether the model
%%% behind them was up. When DGX-B's vision or coder container stopped while
%%% its proxy ran, DGX-A still saw free slots for that model and kept
%%% sending it requests, which failed upstream, and its status said
%%% "available" (2026-10-30, after DGX-B's models had been down 12 days).
%%%
%%% Every model_health_interval_ms (5 s) this checks GET /health on each
%%% model this DGX serves itself: every model_registry entry with an
%%% endpoint (a peer-placed entry is the peer's to report), and the
%%% served model at vllm_host:vllm_port. The result is kept in ETS:
%%%
%%%   healthy(Model)  -> boolean()   lock-free; a model never checked, or
%%%                                  not served here, counts as healthy
%%%                                  (this DGX makes no claim about it)
%%%   status()        -> #{Model => #{healthy, since, endpoint}}
%%%
%%% A model is down only after ?MAX_MISSED failed checks in a row, the same
%%% rule the federation uses for a peer: one lost answer from a busy vLLM
%%% must not take it out of service. It is up again at the first success.
%%%
%%% vllm_federation:offers/2 lends no slot of a model that is down and
%%% reports the map in /scheduler ("model_health"), so the other DGX's
%%% overflow and placement can see it.
-module(vllm_model_health).
-behaviour(gen_server).

-export([start_link/0, healthy/1, status/0, check_now/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-ifdef(TEST).
-export([targets/1, record_result/3, is_http_2xx/1]).
-endif.

-define(TAB, vllm_model_health).
-define(MAX_MISSED, 3).
-define(CONNECT_TIMEOUT, 2000).
-define(RECV_TIMEOUT, 3000).

%% ── API ─────────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec healthy(binary()) -> boolean().
healthy(Model) when is_binary(Model) ->
    try ets:lookup(?TAB, Model) of
        [{_, #{healthy := H}}] -> H;
        [] -> true
    catch
        error:badarg -> true   % not started (tests, or health disabled): no claim
    end.

-spec status() -> #{binary() => map()}.
status() ->
    try maps:from_list([{M, maps:remove(missed, S)} || {M, S} <- ets:tab2list(?TAB)])
    catch error:badarg -> #{}
    end.

%% One round now, synchronously (tests and the admin view).
check_now() ->
    gen_server:call(?MODULE, check_now, 30000).

%% ── gen_server ──────────────────────────────────────────────────────────────

init([]) ->
    ets:new(?TAB, [named_table, public, set, {read_concurrency, true}]),
    self() ! check,
    {ok, #{}}.

handle_call(check_now, _From, State) ->
    check_all(),
    {reply, ok, State};
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(check, State) ->
    check_all(),
    erlang:send_after(vllm_config:get(model_health_interval_ms, 5000), self(), check),
    {noreply, State};
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) -> ok.
code_change(_Old, State, _Extra) -> {ok, State}.

%% ── Internal ────────────────────────────────────────────────────────────────

check_all() ->
    Targets = targets(vllm_config:get(model_registry, #{})),
    %% Each check in its own process: a vLLM that hangs must not delay the
    %% others; all are awaited before the next round is scheduled.
    Self = self(),
    Refs = [begin
                Ref = make_ref(),
                spawn(fun() -> Self ! {Ref, Model, Endpoint, get_health(Endpoint)} end),
                Ref
            end || {Model, Endpoint} <- Targets],
    Deadline = ?CONNECT_TIMEOUT + ?RECV_TIMEOUT + 1000,
    lists:foreach(fun(Ref) ->
                          receive {Ref, Model, Endpoint, Ok} -> record_result(Model, Endpoint, Ok)
                          after Deadline -> ok
                          end
                  end, Refs),
    %% A model no longer in the registry is forgotten, not reported down.
    Known = [M || {M, _} <- Targets],
    [ets:delete(?TAB, M) || {M, _} <- ets:tab2list(?TAB), not lists:member(M, Known)],
    ok.

%% targets(Registry) -> [{Model, {Host, Port}}]: the models this DGX
%% serves itself. Aliases (an entry naming the model it serves) are the
%% same backend and get the same answer; a peer-placed entry has no
%% endpoint here. The served model is added from vllm_host/vllm_port if
%% the registry does not name it.
targets(Registry) ->
    FromRegistry = lists:filtermap(
        fun({Model, #{endpoint := Ep}}) when is_binary(Model) ->
                case parse(Ep) of
                    {ok, HostPort} -> {true, {Model, HostPort}};
                    error -> false
                end;
           (_) -> false
        end, maps:to_list(Registry)),
    Served = to_bin(vllm_config:get(vllm_served_model_name, "Qwen3-Coder-Next")),
    case lists:keymember(Served, 1, FromRegistry) of
        true -> FromRegistry;
        false ->
            Default = {to_list(vllm_config:get(vllm_host, "127.0.0.1")), vllm_config:get(vllm_port, 8001)},
            [{Served, Default} | FromRegistry]
    end.

record_result(Model, {Host, Port}, Ok) ->
    Now = erlang:system_time(second),
    Endpoint = iolist_to_binary([Host, ":", integer_to_list(Port)]),
    Prev = case ets:lookup(?TAB, Model) of
               [{_, P}] -> P;
               [] -> #{healthy => true, missed => 0, since => Now}
           end,
    Missed = case Ok of true -> 0; false -> maps:get(missed, Prev, 0) + 1 end,
    Healthy = Ok orelse Missed < ?MAX_MISSED,
    Since = case Healthy =:= maps:get(healthy, Prev, true) of
                true -> maps:get(since, Prev, Now);
                false ->
                    logger:warning("vllm_model_health: ~s at ~s is ~s",
                                   [Model, Endpoint, case Healthy of true -> "up again"; false -> "DOWN" end]),
                    Now
            end,
    ets:insert(?TAB, {Model, #{healthy => Healthy, missed => Missed, since => Since, endpoint => Endpoint}}),
    Healthy.

%% A minimal GET /health over gen_tcp (kernel only), like vllm_proc's
%% startup poll: a binary answer is all that is needed.
get_health({Host, Port}) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {packet, 0}], ?CONNECT_TIMEOUT) of
        {ok, Sock} ->
            Req = iolist_to_binary(["GET /health HTTP/1.1\r\nHost: ", Host, "\r\nConnection: close\r\n\r\n"]),
            R = case gen_tcp:send(Sock, Req) of
                    ok -> case gen_tcp:recv(Sock, 0, ?RECV_TIMEOUT) of
                              {ok, Data} -> is_http_2xx(Data);
                              {error, _} -> false
                          end;
                    {error, _} -> false
                end,
            catch gen_tcp:close(Sock),
            R;
        {error, _} ->
            false
    end.

is_http_2xx(<<"HTTP/1.1 2", _/binary>>) -> true;
is_http_2xx(<<"HTTP/1.0 2", _/binary>>) -> true;
is_http_2xx(_) -> false.

parse(Ep) when is_binary(Ep) ->
    case uri_string:parse(Ep) of
        #{host := H, port := P} when is_integer(P) -> {ok, {to_list(H), P}};
        #{host := H, scheme := <<"https">>} -> {ok, {to_list(H), 443}};
        #{host := H} -> {ok, {to_list(H), 80}};
        _ -> error
    end;
parse(_) -> error.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> list_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.
