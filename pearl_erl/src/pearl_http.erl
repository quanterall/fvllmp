%%% pearl_http — public HTTP API.
%%%
%%%   POST /route                — agents send their request here instead
%%%                                 of hitting vllm_proxy directly. pearl
%%%                                 classifies, augments, and forwards via
%%%                                 the configured default vllm_proxy path.
%%%   POST /v1/chat/completions  — same pipeline as /route, but forwards
%%%                                 to vllm_proxy's OpenAI-shape endpoint —
%%%                                 for agents whose client library
%%%                                 constructs base_url + this fixed
%%%                                 suffix itself (e.g. Hermes Agent's
%%%                                 chat_completions transport) and can't
%%%                                 be pointed at an arbitrary path.
%%%   POST /v1/messages          — same, but forwards to vllm_proxy's
%%%                                 Anthropic-Messages-shape endpoint, for
%%%                                 agents built on that convention.
%%%   GET  /health                — liveness (own process + vllm_proxy +
%%%                                 hybrid_memory_proxy reachability)
%%%   GET  /stats                 — request counters
%%%   POST /admin/reload          — re-read the token file (pearl_auth)
%%%
%%% Every route but /health goes through pearl_auth: chat routes need a
%%% token allowed for the request's cwd, the others an admin token (when
%%% pearl_auth's mode is enforce).
-module(pearl_http).

-export([init/2]).

%% Body reading — see read_full_body/1 for why these exist.
-define(DEFAULT_MAX_BODY,      67108864).   %% 64 MB
-define(BODY_CHUNK_BYTES,      1048576).    %% read up to 1 MB per pass
-define(BODY_CHUNK_PERIOD_MS,  30000).      %% ...waiting up to 30 s for it

init(Req0, #{route := route} = State) ->
    handle_route(Req0, State);
init(Req0, #{route := health} = State) ->
    handle_health(Req0, State);
init(Req0, #{route := embeddings} = State) ->
    handle_embeddings(Req0, State);
init(Req0, #{route := Route} = State) ->
    %% /stats and /routing/recent only read: an observer token may (the
    %% development team's monitor, L2, holds one instead of the admin key).
    %% /admin/* changes things: admin only.
    Kind = case Route of
        stats          -> observe;
        routing_recent -> observe;
        _              -> admin
    end,
    case pearl_auth:authorize(Req0, pearl_auth:identify(Req0), Kind, none) of
        {ok, _Client}           -> admin_route(Route, Req0, State);
        {deny, Status, Message} -> reply_denied(Status, Message, Req0, State)
    end.

admin_route(stats, Req, State)          -> handle_stats(Req, State);
admin_route(routing_recent, Req, State) -> handle_routing_recent(Req, State);
admin_route(admin_reload, Req, State)   -> handle_admin_reload(Req, State);
admin_route(admin_trace, Req, State)    -> handle_admin_trace(Req, State).

%% ── POST /v1/embeddings ──────────────────────────────────────────────────────
%% For agents with their own memory (eagent's knowledge and learned
%% procedures), which the agent firewall lets reach models only through
%% pearl (2026-11-21). Passed to vllm-proxy's stateless embeddings, which
%% pearl's own routing uses: no project, no memory, no session. A token that
%% may chat somewhere may embed (pearl_auth, kind embed); observers and
%% tokens with no project may not.
handle_embeddings(Req0, State) ->
    case {cowboy_req:method(Req0), pearl_auth:authorize(Req0, pearl_auth:identify(Req0), embed, none)} of
        {_, {deny, Status, Message}} ->
            reply_denied(Status, Message, Req0, State);
        {<<"POST">>, {ok, Client}} ->
            case read_full_body(Req0) of
                {too_large, ReqTL} ->
                    reply_json(413, #{<<"error">> => <<"request body too large">>}, ReqTL, State);
                {ok, Body, Req1} ->
                    case safe_decode(Body) of
                        {ok, #{<<"input">> := Input} = M} when is_binary(Input); is_list(Input) ->
                            Payload = #{<<"model">> => maps:get(<<"model">>, M,
                                                                pearl_config:get(embedding_model, <<"nomic-embed-text">>)),
                                        <<"input">> => Input, <<"_stateless">> => true},
                            Url = pearl_config:get(vllm_proxy_url, "http://127.0.0.1:8002") ++ "/v1/embeddings",
                            pearl_stats:increment(<<"embeddings:", Client/binary>>),
                            case pearl_http_client:post_json(Url, Payload,
                                                             pearl_config:get(embeddings_forward_timeout_ms, 60000),
                                                             pearl_embed_client) of
                                {ok, Resp} -> reply_json(200, Resp, Req1, State);
                                {error, Why} ->
                                    logger:warning("pearl_http: embeddings for ~s failed: ~p", [Client, Why]),
                                    reply_json(502, #{<<"error">> => <<"the embedding model did not answer">>}, Req1, State)
                            end;
                        _ ->
                            reply_json(400, #{<<"error">> => <<"JSON with input (a string or a list), please">>}, Req1, State)
                    end
            end;
        {_, {ok, _}} ->
            reply_json(405, #{<<"error">> => <<"use POST">>}, Req0, State)
    end.

%% ── GET|POST /admin/trace ────────────────────────────────────────────────────
%% Live Trace mode (see pearl_trace). GET reports it; POST {"minutes": N}
%% traces every request for the next N minutes (at most 240); 0 turns it off.
handle_admin_trace(Req0, State) ->
    case cowboy_req:method(Req0) of
        <<"GET">> ->
            reply_json(200, pearl_trace:mode(), Req0, State);
        <<"POST">> ->
            case read_full_body(Req0) of
                {too_large, Req1} ->
                    reply_json(413, #{<<"error">> => <<"request body too large">>}, Req1, State);
                {ok, Body, Req1} ->
                    case safe_decode(Body) of
                        {ok, #{<<"minutes">> := Minutes}} when is_integer(Minutes), Minutes >= 0 ->
                            reply_json(200, pearl_trace:set_minutes(Minutes), Req1, State);
                        _ ->
                            reply_json(400, #{<<"error">> => <<"expected {\"minutes\": N}; 0 turns it off">>},
                                       Req1, State)
                    end
            end;
        _ ->
            reply_json(405, #{<<"error">> => <<"use GET or POST">>}, Req0, State)
    end.

%% ── POST /route ──────────────────────────────────────────────────────────────
%% Body: same shape agents would otherwise send straight to vllm_proxy
%% (a "messages" array, no "model" required — pearl decides it). Project
%% identity is derived via pearl_project_key:derive/1, a byte-for-byte
%% port of vllm_proxy's own project_key/1 — see that module's doc for
%% why this must stay in sync, and why it was wrong before.
%%
%% "stream": true in the body switches this into a genuine SSE relay via
%% pearl_router:route_streaming/4 + pearl_stream_client (see that
%% module's doc) instead of the normal buffered pearl_router:route/3 —
%% Cowboy requires committing to a streaming vs single reply BEFORE
%% calling into the routing pipeline at all, so that decision has to
%% happen here, not deeper in the call stack.
%%
%% The token is checked twice: before the body is read (no valid token
%% under enforce: refused unread), and against the request's cwd once it
%% is decoded.
handle_route(Req0, State) ->
    ChatPath = maps:get(chat_path, State, undefined),
    Identity = pearl_auth:identify(Req0),
    case {cowboy_req:method(Req0), pearl_auth:precheck(Req0, Identity)} of
        {_, {deny, Status, Message}} ->
            reply_denied(Status, Message, Req0, State);
        {<<"POST">>, ok} ->
            case read_full_body(Req0) of
                {too_large, ReqTL} ->
                    reply_json(413, #{<<"error">> =>
                        <<"request body too large">>}, ReqTL, State);
                {ok, Body, Req1} ->
                    handle_decoded_body(Body, Identity, ChatPath, Req1, State)
            end;
        {_, ok} ->
            reply_json(405, #{<<"error">> => <<"use POST">>}, Req0, State)
    end.

handle_decoded_body(Body, Identity, ChatPath, Req1, State) ->
    case safe_decode(Body) of
        {ok, RequestMap0} when is_map(RequestMap0) ->
            RequestMap = own_project(RequestMap0, Identity),
            Cwd = pearl_project_key:cwd(RequestMap),
            case pearl_auth:authorize(Req1, Identity, chat, Cwd) of
                {ok, Client} ->
                    serve_route(Client, RequestMap, ChatPath, Req1, State);
                {deny, Status, Message} ->
                    reply_denied(Status, Message, Req1, State)
            end;
        _ ->
            reply_json(400, #{<<"error">> => <<"invalid JSON">>}, Req1, State)
    end.

%% A request that names no project (or one only guessed from a path in
%% its text), sent with a token scoped to exactly one, is that project's: it gets the project's cwd line before anything
%% reads it, so authorization, routing, memory and vllm-proxy's per-project
%% slots all see the same project (pearl_auth:own_project/1).
own_project(RequestMap, Identity) ->
    pearl_project_key:assign(RequestMap, pearl_auth:own_project(Identity)).

%% read_full_body/1 — read until the body is actually complete.
%%
%% BUG THIS FIXES (found 2026-09-16, the first hour a genuinely remote
%% client sent real photographs): both call sites matched
%% `{ok, Body, Req} = cowboy_req:read_body(Req0)` directly.
%% cowboy_req:read_body/1 returns `{more, Data, Req}` whenever the body
%% has not fully arrived inside its default window (8 MB or 15 s,
%% whichever comes first), so that match failed with no_match and killed
%% the request process. The client got a 500 with no explanation, and the
%% only trace was a cowboy_stream_h crash report.
%%
%% Text requests never hit this — they are a few KB and arrive in one TCP
%% burst. Images do. A 5 MB scan is ~6.8 MB of base64, and the invoice-OCR
%% client sits on the far end of a VPN link measured at 158 ms RTT, so its
%% body legitimately takes longer than cowboy's default period to arrive.
%% That is why this survived every local test and broke immediately on a
%% real remote one: the trigger is link latency, not request content.
%%
%% The size cap is the other half. Looping without one lets a slow or
%% hostile client stream unbounded data into the heap of a process that
%% has not been authorized past precheck yet. 64 MB is comfortably above
%% the real worst case (vllm-server-vision accepts 4 images per request;
%% four 5 MB scans are ~27 MB of base64) and far below anything that
%% threatens this box, which shares one memory pool with the models.
read_full_body(Req) ->
    Max = pearl_config:get(max_request_body_bytes, ?DEFAULT_MAX_BODY),
    read_full_body(Req, <<>>, Max).

read_full_body(Req0, Acc, Max) ->
    case cowboy_req:read_body(Req0, #{length => ?BODY_CHUNK_BYTES,
                                      period => ?BODY_CHUNK_PERIOD_MS}) of
        {ok, Data, Req} ->
            cap(<<Acc/binary, Data/binary>>, Max, Req, done);
        {more, Data, Req} ->
            cap(<<Acc/binary, Data/binary>>, Max, Req, more)
    end.

cap(Body, Max, Req, _) when byte_size(Body) > Max ->
    logger:warning("pearl_http: request body exceeded ~p bytes — refusing with 413", [Max]),
    {too_large, Req};
cap(Body, _Max, Req, done) ->
    {ok, Body, Req};
cap(Body, Max, Req, more) ->
    read_full_body(Req, Body, Max).

serve_route(Client, RequestMap, ChatPath, Req1, State) ->
    ProjectKey = pearl_project_key:derive(RequestMap),
    Stream = maps:get(<<"stream">>, RequestMap, false) =:= true,
    %% Live Trace: a no-op unless trace mode is on or the
    %% client sent x-fvllmp-trace (see pearl_trace).
    pearl_trace:begin_request(Req1),
    pearl_upstream:capture(Req1),
    pearl_trace:emit(<<"received">>, <<"ok">>, #{
        project_key => ProjectKey,
        client      => Client,
        path        => cowboy_req:path(Req1),
        stream      => Stream,
        messages    => message_count(RequestMap)}),
    case Stream of
        true ->
            handle_streaming_route(ProjectKey, RequestMap, ChatPath, Req1, State);
        false ->
            handle_buffered_route(ProjectKey, RequestMap, ChatPath, Req1, State)
    end.

handle_buffered_route(ProjectKey, RequestMap, ChatPath, Req1, State) ->
    case pearl_router:route(ProjectKey, RequestMap, ChatPath) of
        {ok, Response} ->
            pearl_trace:emit(<<"respond">>, <<"ok">>, #{status => 200}),
            reply_json(200, Response, Req1, State);
        {error, Reason} ->
            pearl_trace:emit(<<"respond">>, <<"error">>,
                             #{status => 502, reason => format_error(Reason)}),
            reply_json(502, #{<<"error">> => format_error(Reason)}, Req1, State)
    end.

message_count(RequestMap) ->
    case maps:get(<<"messages">>, RequestMap, []) of
        Messages when is_list(Messages) -> length(Messages);
        _                               -> 0
    end.

%% handle_streaming_route/5 — switches Req into Cowboy's streaming reply
%% mode before calling pearl_router at all, since Cowboy requires
%% committing to streaming vs a single reply upfront with no way to
%% "switch" after bytes have already gone out normally.
handle_streaming_route(ProjectKey, RequestMap, ChatPath, Req1, State) ->
    Req2 = cowboy_req:stream_reply(200, #{<<"content-type">> => <<"text/event-stream">>}, Req1),
    RelayFun = fun(Bytes, IsFin) ->
        ok = cowboy_req:stream_body(Bytes, fin_atom(IsFin), Req2)
    end,
    case pearl_router:route_streaming(ProjectKey, RequestMap, ChatPath, RelayFun) of
        ok ->
            pearl_trace:emit(<<"respond">>, <<"ok">>, #{status => 200, streaming => true}),
            {ok, Req2, State};
        {error, Reason} ->
            pearl_trace:emit(<<"respond">>, <<"error">>,
                             #{streaming => true, reason => format_error(Reason)}),
            %% Headers are already committed to the client at this
            %% point — there's no way to send a normal error status
            %% here. Best available option: close the stream cleanly
            %% with no further body, so the agent's client sees a clean
            %% (if empty/incomplete) stream end rather than a hung
            %% connection. Safe to send this fin=true chunk
            %% unconditionally — pearl_stream_client never returns
            %% {error, _} after having already relayed a fin=true
            %% chunk of its own, so this is always the first and only
            %% one in this branch.
            logger:warning("pearl_http: streaming route failed (~p) — closing "
                           "the stream with no further body", [Reason]),
            ok = cowboy_req:stream_body(<<>>, fin, Req2),
            {ok, Req2, State}
    end.

fin_atom(true) -> fin;
fin_atom(false) -> nofin.

%% ── GET /health ──────────────────────────────────────────────────────────────
handle_health(Req0, State) ->
    Targets = pearl_targets:get(),
    Body = #{
        <<"status">> => case maps:get(stale, Targets, true) of
            true  -> <<"degraded">>;
            false -> <<"ok">>
        end,
        <<"vllm_proxy_targets_stale">> => maps:get(stale, Targets, true),
        <<"known_models">> => length(maps:get(targets, Targets, []))
    },
    reply_json(200, Body, Req0, State).

%% ── GET /stats ───────────────────────────────────────────────────────────────
handle_stats(Req0, State) ->
    reply_json(200, pearl_stats:get_all(), Req0, State).

%% ── GET /routing/recent ──────────────────────────────────────────────────────
%% The last N routing decisions, newest first. /stats says how often each
%% backend was picked; this says which route won a given request, at what
%% confidence, and what that meant — the part you actually need when the
%% router is sending traffic somewhere surprising.
handle_routing_recent(Req0, State) ->
    Limit = case cowboy_req:match_qs([{limit, [], <<"50">>}], Req0) of
        #{limit := L} ->
            try binary_to_integer(L) of
                N when N > 0, N =< 200 -> N;
                _ -> 50
            catch _:_ -> 50
            end
    end,
    reply_json(200, #{<<"decisions">> => pearl_stats:recent_decisions(Limit)}, Req0, State).

%% ── POST /admin/reload ───────────────────────────────────────────────────────
%% Re-reads the token file (maintenance/pearl_token.sh calls this after
%% every change) and refreshes vllm_proxy's targets. A bad token file keeps
%% the tokens loaded before; the reply says so.
handle_admin_reload(Req0, State) ->
    pearl_config:reload(),
    pearl_targets:force_refresh(),
    Auth = case pearl_auth:load() of
        ok              -> <<"ok">>;
        {error, Reason} -> format_error(Reason)
    end,
    reply_json(200, #{<<"ok">> => true, <<"auth">> => Auth,
                      <<"auth_mode">> => pearl_auth:mode()}, Req0, State).

%% ── Helpers ──────────────────────────────────────────────────────────────────

safe_decode(Body) ->
    try
        {ok, jiffy:decode(Body, [return_maps])}
    catch
        _:_ -> {error, invalid_json}
    end.

format_error(Term) ->
    iolist_to_binary(io_lib:format("~p", [Term])).

%% Shaped like both APIs' own errors, so an OpenAI or Anthropic SDK
%% surfaces the message instead of a bare status.
reply_denied(Status, Message, Req0, State) ->
    Type = case Status of
        401 -> <<"authentication_error">>;
        _   -> <<"permission_error">>
    end,
    reply_json(Status, #{<<"type">> => <<"error">>,
                         <<"error">> => #{<<"type">> => Type, <<"message">> => Message}},
               Req0, State).

reply_json(Status, Payload, Req0, State) ->
    Body = jiffy:encode(Payload, [force_utf8]),
    Req = cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, Body, Req0),
    {ok, Req, State}.
