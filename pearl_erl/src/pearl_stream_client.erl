%%% pearl_stream_client — SSE streaming forward to vllm_proxy, via gun.
%%%
%%% Unlike pearl_http_client (synchronous httpc, buffers the entire
%%% response before returning — see that module's own doc admitting it
%%% can't handle Server-Sent-Events at all), this client relays each
%%% chunk of the upstream response to the caller AS IT ARRIVES, via
%%% RelayFun, while also reconstructing the full assistant text from the
%%% SSE delta events for memory persistence.
%%%
%%% Used only when the incoming request has "stream": true. Confirmed
%%% necessary in production: a real agent (Hermes) errored with "empty
%%% stream with no finish_reason" when pearl instead forced
%%% "stream": false and returned one buffered JSON blob — the agent's
%%% own response parser is locked into SSE-parsing mode based on what
%%% IT sent, independent of what actually comes back, so returning a
%%% non-streamed body breaks it outright rather than degrading
%%% gracefully. vllm_proxy's streaming support itself is already proven
%%% correct — Hermes used it successfully hitting vllm_proxy directly,
%%% before pearl existed — so this module only needs to relay what
%%% vllm_proxy already sends, not reimplement streaming semantics of
%%% its own.
-module(pearl_stream_client).

-export([stream_forward/3]).

-define(CONNECT_TIMEOUT_MS, 10000).

%% stream_forward(RequestMap, ChatPathOverride, RelayFun) ->
%%   {ok, FullText :: binary(), RequestedTools :: boolean()} | {error, Reason}
%%
%% RelayFun(Bytes :: binary(), IsFin :: boolean()) -> ok
%%   Called once per chunk of RAW bytes exactly as received from
%%   vllm_proxy, in order, with IsFin=true on the final call (Bytes may
%%   be <<>> on that final call if the stream ended with no trailing
%%   data). The caller (pearl_http) is responsible for actually
%%   delivering these bytes onward via cowboy_req:stream_body/3 — this
%%   module never touches cowboy, so it stays testable independent of
%%   the HTTP server.
%%
%% ChatPathOverride: undefined uses the configured default
%% (vllm_proxy_chat_path); otherwise forces a specific path — same
%% override contract as pearl_vllm_client:forward/2, so callers that
%% came in via one of pearl_http's format-specific alias routes
%% (/v1/chat/completions or /v1/messages) get their reply relayed in
%% that same format.
%%
%% FullText is this module's best-effort reconstruction of the complete
%% assistant message from the SSE delta events, for pearl_router's
%% write-back persistence. Format-aware (OpenAI chat-completions delta
%% shape vs Anthropic content_block_delta shape), selected from the
%% resolved ChatPath. If an event doesn't match either recognized delta
%% shape it's silently skipped for accumulation ONLY — the raw bytes are
%% still relayed unmodified regardless, so a gap here degrades to
%% "persisted text is incomplete", never "the agent's response breaks".
%%
%% RequestedTools is true when the stream shows the model calling tools
%% (OpenAI delta.tool_calls / finish_reason "tool_calls"; Anthropic
%% tool_use content block / stop_reason "tool_use") — the agent loop is
%% mid-task, and pearl_router skips the memory write for that turn.
stream_forward(RequestMap, ChatPathOverride, RelayFun) ->
    VllmProxyUrl = pearl_config:get(vllm_proxy_url, "http://127.0.0.1:8002"),
    ChatPath = case ChatPathOverride of
        undefined -> pearl_config:get(vllm_proxy_chat_path, "/v1/messages");
        _ -> ChatPathOverride
    end,
    PathBin = to_binary(ChatPath),
    TimeoutMs = pearl_config:get(forward_timeout_ms, 300000),

    pearl_trace:emit(<<"forward">>, <<"start">>,
                     #{model  => maps:get(<<"model">>, RequestMap, null),
                       path   => PathBin,
                       stream => true}),
    Result = case pearl_upstream:for(RequestMap) of
        #{host := UHost, port := UPort, path := UPath, headers := UHeaders} = Up ->
            %% A project answered by an external model (pearl_upstream).
            pearl_trace:emit(<<"forward">>, <<"upstream">>, #{host => list_to_binary(UHost),
                                                              model => maps:get(model, Up)}),
            do_stream(UHost, UPort, UPath, pearl_upstream:conn_opts(Up),
                      UHeaders ++ pearl_trace:gun_headers(), pearl_upstream:request_body(RequestMap, Up),
                      RelayFun, TimeoutMs);
        {error, UpErr} ->
            {error, UpErr};
        default ->
            case parse_host_port(VllmProxyUrl) of
                {ok, Host, Port} ->
                    do_stream(Host, Port, PathBin,
                              #{connect_timeout => ?CONNECT_TIMEOUT_MS, retry => 0},
                              [{<<"content-type">>, <<"application/json">>} | pearl_trace:gun_headers()],
                              jiffy:encode(RequestMap, [force_utf8]), RelayFun, TimeoutMs);
                {error, Reason} ->
                    {error, {bad_vllm_proxy_url, Reason}}
            end
    end,
    case Result of
        {ok, _FullText, RequestedTools} ->
            pearl_trace:emit(<<"forward">>, <<"ok">>, #{requested_tools => RequestedTools});
        {error, ErrReason} ->
            pearl_trace:emit(<<"forward">>, <<"error">>,
                             #{reason => iolist_to_binary(io_lib:format("~p", [ErrReason]))})
    end,
    Result.

%% ── Internal ──────────────────────────────────────────────────────────────────

do_stream(Host, Port, PathBin, ConnOpts, Headers, Body, RelayFun, TimeoutMs) ->
    case gun:open(Host, Port, ConnOpts) of
        {ok, ConnPid} ->
            try
                case gun:await_up(ConnPid, ?CONNECT_TIMEOUT_MS) of
                    {ok, _Protocol} ->
                        StreamRef = gun:post(ConnPid, PathBin, Headers, Body),
                        Format = format_for_path(PathBin),
                        await_response(ConnPid, StreamRef, RelayFun, Format, TimeoutMs);
                    {error, Reason} ->
                        {error, {connect_failed, Reason}}
                end
            after
                %% gun is designed for long-lived connections (it
                %% auto-reconnects on its own) — deliberately not reusing
                %% that model here and opening fresh per request instead,
                %% trading a little connection-setup overhead for much
                %% simpler lifecycle handling (no separate pool/supervisor
                %% needed). Revisit if forward latency ever matters enough
                %% to justify a real gun_pool.
                gun:close(ConnPid)
            end;
        {error, Reason} ->
            {error, {open_failed, Reason}}
    end.

await_response(ConnPid, StreamRef, RelayFun, Format, TimeoutMs) ->
    receive
        {gun_response, ConnPid, StreamRef, fin, Status, _Headers} ->
            %% Headers only, no body at all — treat any non-2xx as an
            %% error; a bare 2xx with no body is unusual but not our
            %% problem to second-guess, relay nothing further.
            case Status >= 200 andalso Status < 300 of
                true -> {ok, <<>>, false};
                false -> {error, {http_status, Status, <<>>}}
            end;
        {gun_response, ConnPid, StreamRef, nofin, Status, _Headers} when Status >= 400 ->
            %% vllm_proxy returns error responses as a single ordinary
            %% JSON body even for a request that asked for streaming —
            %% drain it as one block rather than trying to SSE-parse it.
            case gun:await_body(ConnPid, StreamRef, TimeoutMs) of
                {ok, ErrBody} -> {error, {http_status, Status, ErrBody}};
                {error, Reason} -> {error, {http_status, Status, Reason}}
            end;
        {gun_response, ConnPid, StreamRef, nofin, _Status, _Headers} ->
            loop(ConnPid, StreamRef, RelayFun, Format, <<>>, {[], false}, TimeoutMs);
        {gun_error, ConnPid, StreamRef, Reason} ->
            {error, {gun_error, Reason}};
        {gun_down, ConnPid, _Protocol, Reason, _KilledStreams} ->
            {error, {connection_down, Reason}}
    after TimeoutMs ->
        {error, timeout}
    end.

loop(ConnPid, StreamRef, RelayFun, Format, PartialLine, Acc, TimeoutMs) ->
    receive
        {gun_data, ConnPid, StreamRef, IsFin, Bytes} ->
            RelayFun(Bytes, IsFin =:= fin),
            {NewPartial, NewAcc} = accumulate(<<PartialLine/binary, Bytes/binary>>, Format, Acc),
            case IsFin of
                fin ->
                    {Texts, RequestedTools} = NewAcc,
                    {ok, iolist_to_binary(lists:reverse(Texts)), RequestedTools};
                nofin ->
                    loop(ConnPid, StreamRef, RelayFun, Format, NewPartial, NewAcc, TimeoutMs)
            end;
        {gun_error, ConnPid, StreamRef, Reason} ->
            {error, {gun_error, Reason}};
        {gun_down, ConnPid, _Protocol, Reason, _KilledStreams} ->
            {error, {connection_down, Reason}}
    after TimeoutMs ->
        {error, timeout}
    end.

%% Splits buffered bytes on the SSE event delimiter ("\n\n"), parses each
%% complete event's "data: ..." line, and extracts delta text per
%% Format. Returns {RemainingPartialBytes, {Texts, RequestedTools}} —
%% Texts is built in REVERSE order (cheap prepend); the caller reverses it
%% once, at the very end of the whole stream, not per-chunk.
accumulate(Buffer, Format, Acc) ->
    case binary:split(Buffer, <<"\n\n">>) of
        [Event, Rest] ->
            NewAcc = case extract_data_line(Event) of
                done -> Acc;
                {ok, Json} -> accumulate_delta(Json, Format, Acc);
                none -> Acc
            end,
            accumulate(Rest, Format, NewAcc);
        [Incomplete] ->
            {Incomplete, Acc}
    end.

extract_data_line(Event) ->
    Lines = binary:split(Event, <<"\n">>, [global]),
    find_data_line(Lines).

find_data_line([]) ->
    none;
find_data_line([<<"data: [DONE]">> | _]) ->
    done;
find_data_line([<<"data: ", Rest/binary>> | _]) ->
    try jiffy:decode(Rest, [return_maps]) of
        Decoded -> {ok, Decoded}
    catch
        _:_ -> none
    end;
find_data_line([_ | Rest]) ->
    find_data_line(Rest).

%% Acc is {Texts (reversed), RequestedTools}. Text and tool signals are
%% read independently — one OpenAI chunk can carry both content and
%% tool_calls.
accumulate_delta(Json, Format, {Texts, RequestedTools}) ->
    NewTexts = case delta_text(Json, Format) of
        <<>> -> Texts;
        Text -> [Text | Texts]
    end,
    {NewTexts, RequestedTools orelse signals_tool_use(Json, Format)}.

delta_text(#{<<"choices">> := [#{<<"delta">> := #{<<"content">> := Content}} | _]}, openai)
  when is_binary(Content) ->
    Content;
delta_text(#{<<"type">> := <<"content_block_delta">>,
             <<"delta">> := #{<<"type">> := <<"text_delta">>, <<"text">> := Text}}, anthropic)
  when is_binary(Text) ->
    Text;
delta_text(_Json, _Format) ->
    <<>>.

signals_tool_use(#{<<"choices">> := [#{<<"delta">> := #{<<"tool_calls">> := [_ | _]}} | _]}, openai) ->
    true;
signals_tool_use(#{<<"choices">> := [#{<<"finish_reason">> := <<"tool_calls">>} | _]}, openai) ->
    true;
signals_tool_use(#{<<"type">> := <<"content_block_start">>,
                   <<"content_block">> := #{<<"type">> := <<"tool_use">>}}, anthropic) ->
    true;
signals_tool_use(#{<<"type">> := <<"message_delta">>,
                   <<"delta">> := #{<<"stop_reason">> := <<"tool_use">>}}, anthropic) ->
    true;
signals_tool_use(_Json, _Format) ->
    false.

format_for_path(<<"/v1/chat/completions">>) -> openai;
format_for_path(_) -> anthropic.

%% VllmProxyUrl is always "http://host:port" with no path, per the same
%% convention pearl_embed_client already relies on elsewhere in this
%% codebase.
parse_host_port(Url) ->
    Stripped = strip_scheme(Url),
    case string:split(Stripped, ":") of
        [HostPart, PortPart] ->
            case string:to_integer(PortPart) of
                {Port, ""} when is_integer(Port) -> {ok, HostPart, Port};
                _ -> {error, {bad_port, PortPart}}
            end;
        _ ->
            {error, {no_port_in_url, Url}}
    end.

strip_scheme("http://" ++ Rest) -> Rest;
strip_scheme("https://" ++ Rest) -> Rest;
strip_scheme(Rest) -> Rest.

to_binary(B) when is_binary(B) -> B;
to_binary(L) when is_list(L) -> list_to_binary(L).
