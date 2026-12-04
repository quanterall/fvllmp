%%% vllm_peer_conn — one kept-open HTTP/2 connection per federation peer.
%%%
%%% Why: every poll (each second to five), every forwarded request and every
%%% alert opened its own TLS connection to the peer's gate and closed it:
%%% a full TLS 1.3 handshake each time. The poll's round trip measured ~90 ms
%%% against a ~17-44 ms network round trip (2026-11-01), and each forwarded
%%% request paid the same before its first token.
%%%
%%% checkout(Parsed) -> {ok, ConnPid} | {error, Why}: the open connection to
%%% that peer (host, port and pinned certificate), opened on first use. Only
%%% a TLS connection that negotiated HTTP/2 (ALPN; the gate has `http2 on`)
%%% is shared: many requests run on it at once as separate streams, each
%%% answered to the process that sent it (gun's reply_to). Anything else
%%% (a plain-http peer, a gate without HTTP/2) gets {error, _} and the
%%% caller opens its own connection, as before.
%%%
%%% release(ConnPid, StreamRef): a caller done with a stream. On a shared
%%% connection the stream is cancelled if still open and its messages
%%% flushed; the connection stays. On a connection of its own, it is closed.
%%%
%%% A peer whose connection could not be opened is not tried again for 15 s:
%%% the callers get {error, recently_failed} at once and use their own
%%% connection, rather than every poll waiting here up to 5 s for a silent
%%% peer (and holding up the other peers' checkouts meanwhile).
%%%
%%% The connection's owner is this process; it is dropped when gun's process
%%% ends (retry => 0: a lost connection ends it), and opened again on the next
%%% checkout.
-module(vllm_peer_conn).
-behaviour(gen_server).

-export([start_link/0, checkout/1, release/2, pooled/1, connections/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, vllm_peer_conn_pids).   %% ConnPid -> Key, for pooled/1 (lock-free)
-define(OPEN_TIMEOUT, 5000).
-define(RETRY_AFTER_MS, 15000).   %% after a failed open: no new attempt for this long

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec checkout(map()) -> {ok, pid()} | {error, term()}.
checkout(#{transport := tls, host := Host, port := Port, pin := #{sha256 := Sha}} = Parsed) ->
    case vllm_config:get(federation_keep_connections, true) of
        true ->
            try gen_server:call(?MODULE, {checkout, {Host, Port, Sha}, Parsed}, ?OPEN_TIMEOUT + 2000)
            catch exit:_ -> {error, pool_unavailable}
            end;
        _ -> {error, disabled}
    end;
checkout(_) ->
    {error, not_pooled}.

-spec release(pid(), reference()) -> ok.
release(ConnPid, StreamRef) ->
    case pooled(ConnPid) of
        true ->
            catch gun:cancel(ConnPid, StreamRef),
            catch gun:flush(StreamRef),
            ok;
        false ->
            catch gun:close(ConnPid),
            ok
    end.

-spec pooled(pid()) -> boolean().
pooled(ConnPid) ->
    try ets:member(?TAB, ConnPid) catch error:badarg -> false end.

%% For /federation: the peers with a kept-open connection.
-spec connections() -> [map()].
connections() ->
    try [#{host => list_to_binary(H), port => P} || {_Pid, {H, P, _}} <- ets:tab2list(?TAB)]
    catch _:_ -> []
    end.

%% ── gen_server ──────────────────────────────────────────────────────────────

init([]) ->
    ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]),
    {ok, #{}}.   %% Key -> {ConnPid, MRef} | {failed, MonotonicMs}

handle_call({checkout, Key, Parsed}, _From, Conns) ->
    Now = erlang:monotonic_time(millisecond),
    case maps:find(Key, Conns) of
        {ok, {failed, At}} when Now - At < ?RETRY_AFTER_MS ->
            {reply, {error, recently_failed}, Conns};
        {ok, {Pid, _}} when is_pid(Pid) ->
            {reply, {ok, Pid}, Conns};
        _ ->
            case safe_open(Parsed) of
                {ok, Pid} ->
                    MRef = erlang:monitor(process, Pid),
                    ets:insert(?TAB, {Pid, Key}),
                    {reply, {ok, Pid}, Conns#{Key => {Pid, MRef}}};
                {error, _} = E ->
                    {reply, E, Conns#{Key => {failed, Now}}}
            end
    end;
handle_call(_Msg, _From, Conns) ->
    {reply, {error, unknown_call}, Conns}.

handle_cast(_Msg, Conns) ->
    {noreply, Conns}.

handle_info({'DOWN', _MRef, process, Pid, _Reason}, Conns) ->
    ets:delete(?TAB, Pid),
    {noreply, maps:filter(fun(_K, {P, _}) when is_pid(P) -> P =/= Pid;
                             (_K, _Failed) -> true
                          end, Conns)};
handle_info(_Msg, Conns) ->
    %% gun_up / gun_down / stray stream messages addressed to the owner.
    {noreply, Conns}.

terminate(_Reason, Conns) ->
    maps:foreach(fun(_K, {Pid, _}) when is_pid(Pid) -> catch gun:close(Pid);
                    (_K, _) -> ok end, Conns),
    ok.

code_change(_Old, Conns, _Extra) -> {ok, Conns}.

%% Whatever goes wrong opening it must not take the pool (and every peer's
%% connection with it) down.
safe_open(Parsed) ->
    try open(Parsed)
    catch C:R -> {error, {open_crashed, C, R}}
    end.

%% A TLS connection with HTTP/2, or an error (the caller then falls back).
open(#{host := Host, port := Port} = Parsed) ->
    Opts0 = vllm_federation:gun_opts(Parsed, ?OPEN_TIMEOUT),
    Opts = Opts0#{protocols => [http2, http],
                  http2_opts => #{keepalive => 30000}},
    case gun:open(Host, Port, Opts) of
        {ok, Pid} ->
            case gun:await_up(Pid, ?OPEN_TIMEOUT) of
                {ok, http2} ->
                    {ok, Pid};
                {ok, Other} ->
                    gun:close(Pid),
                    {error, {no_http2, Other}};
                {error, R} ->
                    gun:close(Pid),
                    {error, R}
            end;
        {error, R} ->
            {error, R}
    end.
