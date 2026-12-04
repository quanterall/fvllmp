%%% pearl_router — orchestrates the full request flow.
%%%
%%%   agent request
%%%     -> pearl_classifier:classify/2      (memory type + model + whether
%%%                                           to persist this turn, all in
%%%                                           ONE call to vllm_proxy's own
%%%                                           classifier model)
%%%     -> pearl_memory_client:augment/3    (fetch context from
%%%                                           hybrid_memory_proxy)
%%%     -> inject context, set "model" +
%%%        "_memory_preaugmented": true
%%%     -> pearl_vllm_client:forward/1      (vllm_proxy resolves the
%%%                                           model name -> endpoint,
%%%                                           handles scheduling/
%%%                                           federation/quotas)
%%%     -> pearl_memory_client:persist_async/4  (fire-and-forget write of
%%%                                               this turn back to
%%%                                               memory, IF the
%%%                                               classifier decided
%%%                                               persist=true — never
%%%                                               blocks the response)
%%%
%%% pearl never touches topology, admission control, or federation — see
%%% docs/EXTERNAL_ROUTING_DESIGN_B.md on the vllm_proxy side for the full
%%% contract this module implements the pearl side of.
-module(pearl_router).

-export([route/2, route/3, route_streaming/4]).
%% Exported for the tests: the rule for what reaches long-term memory is
%% worth pinning down independently of the routing that surrounds it.
-export([worth_remembering/1]).

%% route(ProjectKey, RequestMap) -> {ok, ResponseMap} | {error, Reason}
%% Backward-compatible wrapper — forwards via pearl_vllm_client's
%% configured default path (see pearl_vllm_client:forward/2).
route(ProjectKey, RequestMap) ->
    route(ProjectKey, RequestMap, undefined).

%% route(ProjectKey, RequestMap, ChatPathOverride) -> {ok, ResponseMap} | {error, Reason}
%% ChatPathOverride, when not `undefined`, forces which vllm_proxy
%% endpoint this turn forwards to (e.g. <<"/v1/chat/completions">> or
%% <<"/v1/messages">>) — set by pearl_http when the agent called in via
%% one of the format-specific alias routes, so the response shape
%% always matches what that agent's client expects. See
%% pearl_http.erl's module doc for the full rationale.
%%
%% For requests with "stream": true, pearl_http calls route_streaming/4
%% instead — this clause always forces streaming OFF on the outgoing
%% request (see build_augmented_request/4's force_off mode), because
%% pearl_vllm_client's synchronous httpc client cannot handle an SSE
%% response at all.
route(ProjectKey, RequestMap, ChatPathOverride) ->
    pearl_stats:increment(requests),
    {Backends, Model, Persist, WriteBackend, Query} = route_only(classify_and_log(ProjectKey, RequestMap)),
    MemoryContext = traced_augment(Backends, ProjectKey, Query),
    AugmentedRequest = build_augmented_request(RequestMap, Model, MemoryContext, force_off),

    case pearl_vllm_client:forward(AugmentedRequest, ChatPathOverride) of
        {ok, Response} ->
            pearl_stats:increment(responses_ok),
            maybe_persist(Persist, WriteBackend, ProjectKey, Query, Response),
            {ok, Response};
        {error, Reason} ->
            pearl_stats:increment(responses_error),
            %% Deliberately do NOT persist on a failed forward — there's
            %% no real assistant response to remember, and writing the
            %% user's question alone (with no answer) would just pollute
            %% memory with half a turn.
            {error, Reason}
    end.

%% route_streaming(ProjectKey, RequestMap, ChatPathOverride, RelayFun) ->
%%   ok | {error, Reason}
%%
%% Same classify->augment->forward pipeline as route/3, for requests
%% that came in with "stream": true. Uses pearl_stream_client instead of
%% pearl_vllm_client — see that module's doc for why a genuinely
%% different forwarding mechanism is needed here rather than routing
%% these through route/3 too (some real agents' response parsers are
%% locked into SSE-parsing mode based on what THEY sent, and error out
%% completely on a normal buffered JSON reply rather than degrading
%% gracefully).
%%
%% RelayFun is passed straight through to
%% pearl_stream_client:stream_forward/3 — see that function's doc for
%% its exact contract. Returns `ok` (not `{ok, _}`) on success because,
%% unlike route/3, there's no single ResponseMap to hand back — the
%% response bytes were already relayed to RelayFun as they arrived;
%% pearl_http's caller only needs to know whether to finalize its
%% streaming reply normally or report an error.
route_streaming(ProjectKey, RequestMap, ChatPathOverride, RelayFun) ->
    pearl_stats:increment(requests),
    pearl_stats:increment(requests_streaming),
    {Backends, Model, Persist, WriteBackend, Query} = route_only(classify_and_log(ProjectKey, RequestMap)),
    MemoryContext = traced_augment(Backends, ProjectKey, Query),
    AugmentedRequest = build_augmented_request(RequestMap, Model, MemoryContext, preserve),

    case pearl_stream_client:stream_forward(AugmentedRequest, ChatPathOverride, RelayFun) of
        {ok, FullText, RequestedTools} ->
            pearl_stats:increment(responses_ok),
            case RequestedTools of
                true  -> skip_tool_turn(Persist);
                false -> maybe_persist_text(Persist, WriteBackend, ProjectKey, Query, FullText)
            end,
            ok;
        {error, Reason} ->
            pearl_stats:increment(responses_error),
            {error, Reason}
    end.

%% ── Internal ──────────────────────────────────────────────────────────────────

%% classify_and_log/2 — shared by route/3 and route_streaming/4, which
%% otherwise differ only in how they forward (buffered httpc vs
%% streaming gun) and how they receive the result (a whole ResponseMap
%% vs relayed bytes + a reconstructed FullText).
classify_and_log(ProjectKey, RequestMap) ->
    pearl_trace:emit(<<"classify">>, <<"start">>, #{}),
    Decision = pearl_classifier:classify(ProjectKey, RequestMap),
    Backend      = maps:get(memory_backend, Decision),
    Model        = maps:get(model, Decision),
    Persist      = maps:get(persist, Decision),
    WriteBackend = maps:get(write_backend, Decision),
    %% Stores read alongside memory_backend (claude_code: codebase).
    AlsoRead     = maps:get(also_read, Decision, []),

    %% list_to_atom/1 here is safe (not atom-table-exhaustion risk)
    %% because Backend only ever comes from
    %% pearl_classifier:normalize_decision/2, which maps onto a small
    %% fixed set: mem0 | graphiti | letta | lightrag | codebase | none.
    pearl_stats:increment(list_to_atom("memory_backend_" ++ atom_to_list(Backend))),
    logger:notice("pearl_router: project=~s classified backend=~p model=~s "
                  "persist=~p write_backend=~p",
                  [ProjectKey, Backend, Model, Persist, WriteBackend]),

    Query = pearl_messages:task_text(RequestMap),
    pearl_stats:record_decision(#{
        <<"ts">>             => erlang:system_time(second),
        <<"project_key">>    => ProjectKey,
        %% Which token sent it (pearl_auth), or anonymous/unknown-token.
        <<"client">>         => pearl_auth:client(),
        <<"route">>          => atom_to_binary(maps:get(route, Decision, unknown), utf8),
        <<"score">>          => maps:get(score, Decision, null),
        <<"memory_backend">> => atom_to_binary(Backend, utf8),
        <<"model">>          => Model,
        <<"persist">>        => Persist,
        <<"write_backend">>  => atom_to_binary(WriteBackend, utf8),
        <<"also_read">>      => [atom_to_binary(B, utf8) || B <- AlsoRead],
        <<"query">>          => summarize(Query)
    }),
    pearl_trace:emit(<<"classify">>, <<"ok">>, #{
        route          => maps:get(route, Decision, unknown),
        score          => maps:get(score, Decision, null),
        model          => Model,
        memory_backend => Backend,
        persist        => Persist,
        write_backend  => WriteBackend,
        also_read      => AlsoRead,
        query          => summarize(Query)}),
    {[B || B <- [Backend | AlsoRead], B =/= none], Model, Persist, WriteBackend, Query}.

%% Keep the stored copy of the user's text short — this feeds a debug
%% view, and whole prompts would balloon the ring buffer's memory for no
%% added diagnostic value.
summarize(Text) when is_binary(Text) ->
    case byte_size(Text) > 160 of
        true  -> <<(pearl_utf8:prefix(Text, 160))/binary, "...">>;
        false -> Text
    end;
summarize(_) ->
    <<>>.

%% maybe_persist/5 — the actual write-back trigger. Runs AFTER the
%% response has already been produced (persist_async/4 spawns internally,
%% so this call site itself doesn't add latency to what pearl_http
%% returns to the agent).
maybe_persist(Persist, WriteBackend, ProjectKey, Query, Response) ->
    case pearl_messages:requests_tools(Response) of
        true ->
            skip_tool_turn(Persist);
        false ->
            ResponseText = pearl_classifier:extract_response_text(Response),
            maybe_persist_text(Persist, WriteBackend, ProjectKey, Query, ResponseText)
    end.

%% skip_tool_turn/1 — a reply that only asks to run tools is a mid-loop
%% step, not an outcome. Writing those stored one record per tool
%% round-trip instead of one per task; the loop's final answer is the turn
%% that gets remembered, paired with the task the user actually wrote.
skip_tool_turn(true) ->
    pearl_trace:emit(<<"persist">>, <<"skip">>,
                     #{reason => <<"reply only calls tools (mid-task)">>}),
    pearl_stats:increment(memory_writes_skipped_tool_turn);
skip_tool_turn(false) ->
    pearl_trace:emit(<<"persist">>, <<"skip">>, #{reason => <<"persist=false">>}),
    ok.

%% route_only/1 — a route-only token (pearl_auth, memory => false) keeps
%% the classifier's model choice and drops memory: nothing read, nothing
%% persisted. Its client brings its own context.
route_only({Backends, Model, Persist, WriteBackend, Query} = Decision) ->
    case pearl_auth:route_only() of
        false ->
            Decision;
        true ->
            pearl_stats:increment(requests_route_only),
            pearl_trace:emit(<<"memory">>, <<"skip">>,
                             #{reason => <<"route-only token: no memory read or write">>,
                               would_read => [atom_to_binary(B, utf8) || B <- Backends],
                               would_persist => Persist}),
            {[], Model, false, WriteBackend, Query}
    end.

%% traced_augment/3 — pearl_memory_client:augment/3 for every store the
%% route reads, reported as one "memory_read" step of a traced request
%% (sources: bytes found per store). With more than one store answering
%% (claude_code: task_memory and codebase), each answer is labelled, so
%% the model can tell a past task from a piece of this project's code.
traced_augment([], _ProjectKey, _Query) ->
    pearl_trace:emit(<<"memory_read">>, <<"skip">>,
                     #{reason => <<"route uses no memory backend">>}),
    <<>>;
traced_augment(Backends, ProjectKey, Query) ->
    Name = iolist_to_binary(lists:join(<<"+">>, [atom_to_binary(B, utf8) || B <- Backends])),
    pearl_trace:emit(<<"memory_read">>, <<"start">>, #{backend => Name}),
    Found = [{B, pearl_memory_client:augment(B, ProjectKey, Query)} || B <- Backends],
    Context = combine_contexts([F || {_B, Text} = F <- Found, Text =/= <<>>]),
    %% The injected text itself (clipped), so a trace shows exactly what
    %% memory the model is given, not just how much.
    pearl_trace:emit(<<"memory_read">>, <<"ok">>,
                     #{backend => Name, bytes => byte_size(Context),
                       sources => maps:from_list([{B, byte_size(T)} || {B, T} <- Found]),
                       context => clip(Context, 2000)}),
    Context.

combine_contexts([]) -> <<>>;
combine_contexts([{_Backend, Text}]) -> Text;
combine_contexts(Found) ->
    iolist_to_binary(lists:join(<<"\n\n">>,
        [[<<"### ">>, source_label(B), <<"\n">>, T] || {B, T} <- Found])).

source_label(task_memory) -> <<"Related past tasks">>;
source_label(codebase)    -> <<"Related code in this project (path:lines)">>;
source_label(mem0)        -> <<"Stored facts">>;
source_label(Other)       -> atom_to_binary(Other, utf8).

clip(Bin, Max) when byte_size(Bin) > Max -> <<(pearl_utf8:prefix(Bin, Max))/binary, "...">>;
clip(Bin, _Max) -> Bin.

%% maybe_persist_text/5 — same decision logic as maybe_persist/5, for
%% callers (route_streaming/4) that already have the final text directly
%% (reconstructed from SSE deltas by pearl_stream_client) rather than a
%% ResponseMap to extract it from.
maybe_persist_text(false, _WriteBackend, _ProjectKey, _Query, _ResponseText) ->
    pearl_trace:emit(<<"persist">>, <<"skip">>, #{reason => <<"persist=false">>}),
    ok;
maybe_persist_text(true, none, _ProjectKey, _Query, _ResponseText) ->
    %% persist=true but write_backend=none can happen if the classifier
    %% said "worth remembering" but didn't pick a valid write target (or
    %% picked lightrag/codebase and got downgraded by
    %% pearl_classifier:normalize_write_backend/1) — nothing to do.
    pearl_trace:emit(<<"persist">>, <<"skip">>, #{reason => <<"no write backend">>}),
    ok;
maybe_persist_text(true, WriteBackend, ProjectKey, Query, ResponseText) ->
    case {ResponseText, pearl_trace:no_persist()} of
        {<<>>, _} ->
            pearl_trace:emit(<<"persist">>, <<"skip">>, #{reason => <<"empty reply">>}),
            ok;
        {_, true} ->
            %% A dashboard test request that did not allow memory writes.
            pearl_trace:emit(<<"persist">>, <<"skip">>,
                             #{reason  => <<"test request: memory writes off">>,
                               backend => WriteBackend}),
            ok;
        _ ->
            case worth_remembering(ResponseText) of
                {no, Why} ->
                    pearl_stats:increment(memory_writes_skipped_thin),
                    pearl_trace:emit(<<"persist">>, <<"skip">>,
                                     #{reason => Why, backend => WriteBackend}),
                    ok;
                yes ->
                    pearl_trace:emit(<<"persist">>, <<"start">>, #{backend => WriteBackend}),
                    pearl_memory_client:persist_async(WriteBackend, ProjectKey,
                                                      Query, ResponseText)
            end
    end.

%% worth_remembering(ResponseText) -> yes | {no, Reason}
%%
%% task_memory answers "how was something like this solved before". A record
%% whose approach cannot answer that is worse than no record: it matches a
%% query, occupies the context budget, and tells the reader nothing.
%%
%% A real one found in the store:
%%
%%     approach_text: {"title": "Drop unrouted significance handler"}
%%
%% That is the name of a task, serialised as JSON, stored where the account
%% of the work should be. Recall returned it for a related query and the
%% model learned nothing it did not already have in the card.
%%
%% Two shapes are refused. A reply that is a bare JSON document is a machine
%% payload — a tool argument, a structured result — not an account of
%% anything; skip_tool_turn/1 already catches the declared tool calls, and
%% this catches the ones that arrive as plain text. And a reply too short to
%% carry a method is a status line ("Done.", "Fixed the test"), which is an
%% outcome without the how.
%%
%% Deliberately generous: 120 characters is short enough that any genuine
%% explanation passes. The failure to avoid is discarding real knowledge, not
%% admitting the occasional thin record.
worth_remembering(Text) ->
    Trimmed = string:trim(Text),
    case byte_size(Trimmed) of
        N when N < 120 ->
            {no, <<"reply too short to describe an approach">>};
        _ ->
            case is_bare_json(Trimmed) of
                true  -> {no, <<"reply is a JSON payload, not an account of the work">>};
                false -> yes
            end
    end.

is_bare_json(<<"{", _/binary>> = Text) -> ends_with(Text, <<"}">>);
is_bare_json(<<"[", _/binary>> = Text) -> ends_with(Text, <<"]">>);
is_bare_json(_) -> false.

ends_with(Text, Char) ->
    byte_size(Text) > 0 andalso binary:part(Text, byte_size(Text) - 1, 1) =:= Char.

build_augmented_request(RequestMap, Model, <<>>, StreamMode) ->
    %% No memory context to inject (backend=none, or lookup failed) —
    %% still set model + the pre-augmented flag so vllm_proxy's own
    %% TrajRAG lookup is skipped exactly as it would be if we HAD
    %% injected something. Pearl already made the memory-routing
    %% decision for this turn; letting vllm_proxy's TrajRAG query run
    %% "because pearl found nothing" would reintroduce a second,
    %% uncoordinated memory source.
    apply_stream_mode(with_max_tokens(RequestMap#{
        <<"model">> => Model,
        <<"_memory_preaugmented">> => true
    }), StreamMode);
build_augmented_request(RequestMap, Model, MemoryContext, StreamMode) ->
    Messages = maps:get(<<"messages">>, RequestMap, []),
    MemoryBlock = #{
        <<"role">> => <<"system">>,
        <<"content">> => <<"## MEMORY CONTEXT (retrieved by erlang-pearl)\n", MemoryContext/binary>>
    },
    apply_stream_mode(with_max_tokens(RequestMap#{
        <<"messages">> => [MemoryBlock | Messages],
        <<"model">> => Model,
        <<"_memory_preaugmented">> => true
    }), StreamMode).

%% apply_stream_mode/2 — force_off (used by route/3, forwarding via
%% pearl_vllm_client's synchronous httpc client) strips streaming
%% entirely via force_non_streaming/1, below. preserve (used by
%% route_streaming/4, forwarding via pearl_stream_client) leaves
%% "stream"/"stream_options" exactly as the agent sent them, since that
%% path CAN handle a real streaming response — see pearl_stream_client's
%% module doc for why forcing it off there would be actively wrong, not
%% just unnecessary (some real agents' response parsers error out
%% completely on a non-streamed reply rather than degrading gracefully).
apply_stream_mode(RequestMap, force_off) -> force_non_streaming(RequestMap);
apply_stream_mode(RequestMap, preserve) -> RequestMap.

%% force_non_streaming/1 — unlike max_tokens (where the caller's own
%% value is respected), "stream" is unconditionally overridden to false
%% regardless of what the agent sent. This is ONLY used for the force_off
%% mode (route/3's path via pearl_vllm_client, a synchronous httpc
%% client that cannot parse a Server-Sent-Events response at all — see
%% its module doc). Requests that need real streaming go through
%% route_streaming/4 -> pearl_stream_client instead (gun-based, genuine
%% SSE relay), which uses `preserve` mode and never calls this function.
%%
%% "stream_options" must be stripped together with it — vLLM's own
%% request validation rejects "stream_options" being present at all
%% unless "stream": true, so leaving it in place after forcing
%% stream=false turns a working request into a 400 (confirmed: this
%% exact case, from a real agent that sends both together, standard
%% OpenAI-SDK behavior when requesting streaming).
force_non_streaming(RequestMap) ->
    maps:remove(<<"stream_options">>, RequestMap#{<<"stream">> => false}).

%% with_max_tokens/1 — vLLM's OpenAI-compatible API requires "max_tokens"
%% on every chat completion request; unlike "model" (which pearl always
%% owns — the whole point of this proxy) an agent may reasonably already
%% send its own max_tokens for a specific call, so this only fills in
%% pearl_config's default when the field is genuinely absent, never
%% overwrites a value the caller set.
with_max_tokens(RequestMap) ->
    case maps:is_key(<<"max_tokens">>, RequestMap) of
        true ->
            RequestMap;
        false ->
            Default = pearl_config:get(default_max_tokens, 4096),
            RequestMap#{<<"max_tokens">> => Default}
    end.
