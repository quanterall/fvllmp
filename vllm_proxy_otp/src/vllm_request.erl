%%% vllm_request — orchestrates a single proxied request:
%%%   1. Cap max_tokens to the configured ceiling.
%%%   2. Send to vLLM via vllm_upstream.
%%%   3. On context-overflow (4xx/5xx with "maximum context length" message):
%%%        - if input tokens exceed compact_threshold and fewer than
%%%          max_compactions_per_request compactions have happened yet
%%%          this request, reactively compact (escalating to a smaller
%%%          keep_recent on the 2nd+ pass) and retry;
%%%        - otherwise shrink max_tokens to fit (with an escalating,
%%%          floor-protected safety buffer) and retry.
%%%   4. Up to max_attempts total, each using vLLM's freshly-reported
%%%      token count (handles vLLM's "at least X" under-reporting).
%%%
%%% Returns the same shape as vllm_upstream:request/4:
%%%   {ok, Status, Headers, Body} | {stream, ConnPid, StreamRef, Status, Headers}
%%%   | {error, Reason}
-module(vllm_request).

-export([execute/4]).

%% Request    :: decoded jiffy map (already preprocessed by vllm_session)
%% PathQs     :: binary(), e.g. <<"/v1/messages?beta=true">>
%% Headers    :: [{binary(), binary()}]
%% ProjectKey :: binary() — used for tagging reactive-compaction memory writes
execute(Request, PathQs, Headers, ProjectKey) ->
    MaxTokensCap = vllm_config:get(max_tokens_cap, 4096),
    Request0 = vllm_preprocess:cap_max_tokens(Request, MaxTokensCap),
    case maps:get(<<"max_tokens">>, Request, undefined) of
        Orig when is_integer(Orig), Orig > MaxTokensCap ->
            logger:notice("vllm_request: cap max_tokens ~p -> ~p (model=~p, msgs=~p)",
                          [Orig, MaxTokensCap, maps:get(<<"model">>, Request, <<"?">>),
                           length(maps:get(<<"messages">>, Request, []))]);
        _ -> ok
    end,
    %% Design B: model/endpoint TOPOLOGY stays this proxy's job. An
    %% external semantic router (erlang-pearl) only picks a model NAME
    %% (e.g. "glm-reasoning") — it never decides host:port, load
    %% balancing, or federation. We resolve that name against
    %% model_registry here. We just read that decision, strip any routing
    %% fields so they never reach vLLM, and forward accordingly.
    {Request1, EndpointOverride} = extract_routing_override(Request0),
    %% Count CLIENT requests here (once per execute/4 call), not inside
    %% loop/7 (which would count every retry attempt as a separate request,
    %% inflating the counter by N-1 for any request that needs retries).
    vllm_stats:increment(requests),
    MaxAttempts = vllm_config:get(max_attempts, 6),
    loop(Request1, PathQs, Headers, ProjectKey, 0, MaxAttempts, 0, EndpointOverride).

%% extract_routing_override(Request) -> {CleanRequest, undefined | {Host, Port}}
%%
%% Two ways a caller can steer which endpoint a request lands on, checked
%% in this order:
%%
%%   1. NAME-BASED (primary path, Design B): the request's "model" field
%%      is looked up in model_registry. This is how erlang-pearl is
%%      expected to operate — it classifies intent with its own small LLM
%%      and picks a model NAME from what GET /routing/targets advertised,
%%      never a concrete address. The name itself is left in the request
%%      (vLLM wants it anyway); only the resolved endpoint is threaded
%%      through as an override.
%%
%%   2. EXPLICIT ENDPOINT (manual escape hatch, rarely needed): if the
%%      request carries external_routing_field (default
%%      "_route_endpoint") with a raw URL, that's used verbatim and takes
%%      priority over registry lookup — useful for one-off debugging or a
%%      caller that truly needs to pin an exact address. This field is
%%      always stripped before forwarding, regardless of whether it
%%      resolved to anything.
%%
%% Both paths are no-ops (return {Request, undefined}) unless
%% external_routing_enabled is true, so a proxy with no external router
%% wired in yet behaves exactly as before.
extract_routing_override(Request) ->
    case vllm_config:get(external_routing_enabled, false) of
        false ->
            {Request, undefined};
        true ->
            case take_explicit_endpoint(Request) of
                {CleanRequest, {ok, HostPort}} ->
                    {CleanRequest, HostPort};
                {CleanRequest, none} ->
                    resolve_by_model_name(CleanRequest)
            end
    end.

%% take_explicit_endpoint(Request) -> {CleanRequest, {ok, {Host,Port}} | none}
%% Always strips the field if present, whether or not it parsed.
take_explicit_endpoint(Request) ->
    Field = vllm_config:get(external_routing_field, <<"_route_endpoint">>),
    case maps:take(Field, Request) of
        {EndpointBin, CleanRequest} when is_binary(EndpointBin) ->
            case parse_host_port(EndpointBin) of
                {ok, HostPort} ->
                    logger:notice("vllm_request: explicit ~s override -> ~s",
                                  [Field, EndpointBin]),
                    {CleanRequest, {ok, HostPort}};
                {error, Reason} ->
                    logger:warning(
                        "vllm_request: invalid ~s value ~p (~p) — "
                        "falling back to model-name resolution",
                        [Field, EndpointBin, Reason]),
                    {CleanRequest, none}
            end;
        error ->
            {Request, none}
    end.

%% resolve_by_model_name(Request) -> {Request, undefined | {Host, Port}}
%% Looks up the request's "model" field in model_registry. The "model"
%% field itself is left untouched in the request — only used here to pick
%% an endpoint, not stripped, since vLLM needs it too — unless the entry
%% names the model its endpoint actually serves (see served_as/2).
resolve_by_model_name(Request) ->
    case maps:get(<<"model">>, Request, undefined) of
        undefined ->
            {Request, undefined};
        ModelName when is_binary(ModelName) ->
            Registry = vllm_config:get(model_registry, #{}),
            case maps:find(ModelName, Registry) of
                {ok, #{endpoint := EndpointBin} = Entry} ->
                    case parse_host_port(EndpointBin) of
                        {ok, HostPort} ->
                            logger:notice(
                                "vllm_request: resolved model=~s -> ~s via model_registry",
                                [ModelName, EndpointBin]),
                            {served_as(Entry, Request), HostPort};
                        {error, Reason} ->
                            logger:warning(
                                "vllm_request: model_registry entry for ~s has "
                                "invalid endpoint ~p (~p) — using default upstream",
                                [ModelName, EndpointBin, Reason]),
                            {Request, undefined}
                    end;
                {ok, #{peer := Peer}} ->
                    %% A model placed on another DGX is forwarded by the
                    %% handler before it gets here. Reaching this means it
                    %% was not (a peer's request naming a model this DGX
                    %% also places elsewhere: a misconfiguration). Fail it
                    %% rather than let the default upstream — another
                    %% model — answer it.
                    logger:error("vllm_request: ~s is placed on ~p and was not forwarded; "
                                 "check model_registry on both DGX", [ModelName, Peer]),
                    {Request, {"model-placed-on-peer.invalid", 1}};
                error ->
                    %% Unknown model name — not necessarily an error: could
                    %% be a direct client call naming a model that's only
                    %% reachable via the default vllm_host/vllm_port (or
                    %% vLLM Router), which was true before Design B existed
                    %% and still needs to keep working.
                    {Request, undefined}
            end;
        _NonBinaryModel ->
            {Request, undefined}
    end.

%% An entry may name the model its endpoint actually serves
%% (model => <<"...">>): an alias for a client that hard-codes another name,
%% such as OpenMemory's categorizer asking for "gpt-4o-mini". The request is
%% rewritten to that name, because vLLM rejects names it does not serve.
served_as(#{model := Served}, Request) when is_binary(Served) ->
    Request#{<<"model">> => Served};
served_as(_Entry, Request) ->
    Request.

%% parse_host_port(<<"http://host:port">>) -> {ok, {Host, Port}} | {error, Reason}
parse_host_port(Url) ->
    try
        case uri_string:parse(binary_to_list(Url)) of
            #{host := Host} = Parsed ->
                Port = maps:get(port, Parsed, 80),
                {ok, {Host, Port}};
            {error, Reason, _} ->
                {error, Reason}
        end
    catch
        _:CatchReason -> {error, CatchReason}
    end.

%% ── Retry loop ────────────────────────────────────────────────────────────────
%% CompactionsThisReq :: non_neg_integer() — was a boolean (CompactedAlready);
%% now a count so a SECOND, more aggressive compaction pass can be
%% attempted if the first one wasn't enough (see handle_compact_retry).

loop(Request, PathQs, Headers, ProjectKey, Attempt, MaxAttempts, CompactionsThisReq, EndpointOverride) ->
    %% Count every call to vLLM upstream (including retries after overflow).
    %% The client-facing `requests` counter is incremented once in execute/4.
    vllm_stats:increment(vllm_attempts),
    %% jiffy:encode/1 can return iodata() (sometimes a list of binaries),
    %% not always a flat binary(). Normalise to a flat binary so
    %% set_content_length and gun both get a predictable shape.
    Body = iolist_to_binary(jiffy:encode(Request)),
    Headers1 = set_content_length(Headers, Body),

    logger:notice("vllm_request: forwarding attempt=~p max_tokens=~p "
                  "msgs=~p body_bytes=~p~s",
                  [Attempt, maps:get(<<"max_tokens">>, Request, undefined),
                   length(maps:get(<<"messages">>, Request, [])), byte_size(Body),
                   case EndpointOverride of
                       undefined -> <<>>;
                       {H, P} -> iolist_to_binary(io_lib:format(" target=~s:~p", [H, P]))
                   end]),

    case vllm_upstream:request(post, PathQs, Headers1, Body, EndpointOverride) of
        %% Success path — either streaming SSE or a 2xx JSON body.
        {stream, _, _, _, _} = Stream ->
            Stream;

        {ok, Status, RH, RB} when Status >= 200, Status < 300 ->
            {ok, Status, RH, RB};

        %% Error response — try to recover if attempts remain.
        {ok, Status, RH, RB} when Attempt < MaxAttempts - 1 ->
            case vllm_preprocess:parse_ctx_error(RB) of
                {ok, InputTokens, ModelMax} ->
                    vllm_stats:set(last_input_tokens, InputTokens),
                    vllm_stats:set(last_model_max, ModelMax),
                    vllm_stats:increment(overflow_retries),

                    CompactThreshold = vllm_config:get(compact_threshold, 110000),
                    MaxCompactions   = vllm_config:get(max_compactions_per_request, 2),

                    case CompactionsThisReq < MaxCompactions andalso InputTokens > CompactThreshold of
                        true ->
                            handle_compact_retry(Request, PathQs, Headers, ProjectKey,
                                                 Attempt, MaxAttempts, CompactionsThisReq,
                                                 InputTokens, ModelMax, EndpointOverride);
                        false ->
                            handle_trim_retry(Request, PathQs, Headers, ProjectKey,
                                              Attempt, MaxAttempts, CompactionsThisReq,
                                              InputTokens, ModelMax, EndpointOverride)
                    end;

                none ->
                    logger:warning("vllm_request: upstream ~p (non-context error): ~p",
                                   [Status, binary:part(RB, 0, min(300, byte_size(RB)))]),
                    {ok, Status, RH, RB}
            end;

        %% Final attempt or non-recoverable — pass through whatever we got.
        {ok, Status, RH, RB} ->
            {ok, Status, RH, RB};

        {error, Reason} ->
            {error, Reason}
    end.

%% Reactive compaction: summarise old messages, retry with compacted history
%% and max_tokens reset to the configured cap.
%%
%% ESCALATION: on the first pass (CompactionsThisReq=0), uses the
%% configured keep_recent. If a LATER attempt still overflows and is
%% eligible for another compaction (CompactionsThisReq < max_compactions_
%% per_request), this pass is a SECOND compaction of an already-compacted
%% conversation — re-running with the SAME keep_recent would produce an
%% identical, equally-oversized result, so the window is halved (min 2)
%% to guarantee actual progress. This handles the case where even the
%% post-compaction "recent" window is too large on its own (e.g. headroom
%% was only ~250 tokens before any buffer — no amount of trim-buffer
%% tuning can fix that; the input itself has to shrink further).
%%
%% Wrapped in try/catch: vllm_compactor:compact crashing (rather than
%% returning `error`) is NOT caught anywhere else in this loop, and would
%% propagate out of execute/4 to vllm_handler's outer catch -> raw_fallback,
%% which has no retry/compaction capability and would just hand the same
%% context-overflow error back to the client unchanged. A crash here should
%% degrade exactly like a normal compaction `error` does: fall to trimming.
handle_compact_retry(Request, PathQs, Headers, ProjectKey, Attempt, MaxAttempts,
                     CompactionsThisReq, InputTokens, ModelMax, EndpointOverride) ->
    Messages = maps:get(<<"messages">>, Request, []),
    Model    = maps:get(<<"model">>, Request, <<"Qwen3-Coder-Next">>),
    TaskAnchor = system_anchor_text(Request),

    ConfiguredKeepRecent = vllm_config:get(keep_recent, 8),
    KeepRecentForPass = case CompactionsThisReq of
        0 -> ConfiguredKeepRecent;
        _ -> max(2, ConfiguredKeepRecent div 2)
    end,

    CompactResult = try
        vllm_compactor:compact(Messages, Model, ProjectKey, TaskAnchor, KeepRecentForPass)
    catch
        Class:Reason:Stacktrace ->
            logger:error("vllm_request: vllm_compactor:compact crashed (~p:~p), "
                         "degrading to trim-retry~nstacktrace: ~p",
                         [Class, Reason, Stacktrace]),
            error
    end,

    case CompactResult of
        {ok, NewMessages} ->
            vllm_stats:increment(reactive_compactions),
            vllm_stats:increment(compactions),
            MaxTokensCap = vllm_config:get(max_tokens_cap, 4096),
            Request1 = Request#{
                <<"messages">>   => NewMessages,
                <<"max_tokens">> => MaxTokensCap
            },
            logger:notice("vllm_request: reactive compact #~p done "
                          "(input=~p model_max=~p, keep_recent=~p), retrying",
                          [CompactionsThisReq + 1, InputTokens, ModelMax, KeepRecentForPass]),
            loop(Request1, PathQs, Headers, ProjectKey, Attempt + 1, MaxAttempts,
                CompactionsThisReq + 1, EndpointOverride);
        error ->
            %% Compaction failed (or crashed) — fall back to trimming max_tokens.
            handle_trim_retry(Request, PathQs, Headers, ProjectKey,
                              Attempt, MaxAttempts, CompactionsThisReq, InputTokens, ModelMax,
                              EndpointOverride)
    end.

%% Fallback: shrink max_tokens to fit within (model_max - input_tokens - buffer).
%%
%% BUG FIX: a flat safety_buffer eventually gets outpaced. Observed in
%% production: a request with output already trimmed down to 251 tokens
%% (clearly several retries deep, long past the initial 4096 cap) STILL
%% overflowed by exactly 1 token (139750 + 251 = 140001) — the same
%% "off by a sliver" pattern seen repeatedly throughout this debugging
%% history. That means vLLM's "at least X" under-reporting isn't a single
%% fixed gap absorbed by one buffer application; it compounds slightly
%% across retries. A flat buffer that worked on attempt 1 isn't
%% guaranteed to still be enough by attempt 4.
%%
%% Fix: the buffer now escalates with each retry (BaseBuffer * attempt
%% number), and the LAST attempt allowed gets a hard floor — failing on
%% the final attempt means the raw overflow error reaches the client
%% unchanged, exactly the outcome this whole retry loop exists to
%% prevent, so it's worth spending extra max_tokens headroom there to
%% all but guarantee success.
handle_trim_retry(Request, PathQs, Headers, ProjectKey, Attempt, MaxAttempts,
                  CompactionsThisReq, InputTokens, ModelMax, EndpointOverride) ->
    BaseBuffer = vllm_config:get(safety_buffer, 768),
    Multiplier = Attempt + 1,
    EscalatedBuffer = BaseBuffer * Multiplier,

    %% The retry about to be sent will be attempt number (Attempt + 1).
    %% If that's the last one the loop will try (i.e. loop/8's
    %% `Attempt < MaxAttempts - 1` guard will be false next time), use a
    %% generous hard floor regardless of how small the escalated buffer
    %% still is.
    IsFinalAttempt = (Attempt + 1) >= (MaxAttempts - 1),
    FinalFloor = vllm_config:get(final_attempt_safety_buffer, 4000),
    EffectiveBuffer = case IsFinalAttempt of
        true  -> max(EscalatedBuffer, FinalFloor);
        false -> EscalatedBuffer
    end,

    SafeMax = max(1, ModelMax - InputTokens - EffectiveBuffer),
    logger:notice("vllm_request: ctx trim attempt=~p input=~p model_max=~p "
                  "buffer=~p (base=~p x~p~s) -> max_tokens=~p",
                  [Attempt, InputTokens, ModelMax, EffectiveBuffer, BaseBuffer, Multiplier,
                   case IsFinalAttempt of
                       true  -> ", FINAL ATTEMPT — floor applied";
                       false -> ""
                   end,
                   SafeMax]),
    Request1 = Request#{<<"max_tokens">> => SafeMax},
    loop(Request1, PathQs, Headers, ProjectKey, Attempt + 1, MaxAttempts,
        CompactionsThisReq, EndpointOverride).

%% ── Helpers ───────────────────────────────────────────────────────────────────

%% Best-effort extraction of the task anchor previously injected into the
%% system prompt, for tagging reactive-compaction memory writes.
system_anchor_text(Request) ->
    SystemText = case maps:get(<<"system">>, Request, <<>>) of
        B when is_binary(B) -> B;
        L when is_list(L)   -> vllm_preprocess:flatten_content(L);
        _ -> <<>>
    end,
    case re:run(SystemText, "Original task for this session: (.*)",
                [{capture, all_but_first, binary}]) of
        {match, [Anchor]} ->
            %% Stop at the next newline / section marker
            [First | _] = binary:split(Anchor, <<"\n">>),
            First;
        nomatch -> <<>>
    end.

set_content_length(Headers, Body) ->
    Headers1 = lists:filter(
        fun({K, _}) -> string:lowercase(binary_to_list(K)) =/= "content-length" end,
        Headers),
    %% iolist_size/1 accepts both flat binaries and iolists — byte_size/1
    %% badargs on the latter. Body is normalised to a flat binary by the
    %% caller (loop/7), but iolist_size is used here too for robustness.
    Headers1 ++ [{<<"content-length">>, integer_to_binary(iolist_size(Body))}].
