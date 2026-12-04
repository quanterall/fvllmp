%%% pearl_memory_client — HTTP client to hybrid_memory_proxy.
%%%
%%% Targets the endpoints as fixed in hybrid_memory_proxy_http.erl
%%% (previously non-functional — see that project's own fix notes).
%%% Maps pearl_classifier's `memory_backend` decision onto the right
%%% hybrid_memory_proxy endpoint.
-module(pearl_memory_client).

-export([augment/3, persist_async/4]).

%% augment(Backend, ProjectKey, Query) -> binary()
%%   Backend :: mem0 | graphiti | letta | lightrag | none
%%   Returns a text block to inject as additional system/context content,
%%   or <<>> if there's nothing to add (backend=none, lookup failed, or
%%   the backend returned no relevant memory). Never throws — a memory
%%   lookup failure degrades to "no augmentation", same philosophy as
%%   vllm_proxy's own TrajRAG lookup degrading gracefully.
augment(none, _ProjectKey, _Query) ->
    <<>>;
augment(Backend, ProjectKey, Query) ->
    %% Per-backend, not one shared breaker for all of hybrid_memory_proxy
    %% — confirmed necessary in production: codebase-memory is currently
    %% a stub with no real search implementation and 404s on every call,
    %% permanently. With one shared breaker keyed on hybrid_memory_proxy
    %% alone, those 404s periodically tripped it OPEN, which then also
    %% skipped calls to task_memory (and mem0/graphiti/letta) for the
    %% cooldown window — even though those backends were working fine.
    %% A true network-level failure (hybrid_memory_proxy itself
    %% unreachable) still gets the same protection under this scheme:
    %% every backend's own breaker independently trips within a few
    %% calls, since every call to any backend would fail the same way —
    %% just via several breakers opening instead of one, with the added
    %% benefit that one permanently-broken backend can never take a
    %% working one down with it.
    BreakerName = {hybrid_memory_proxy, Backend},
    Threshold = pearl_config:get(memory_breaker_threshold, 3),
    ResetMs = pearl_config:get(memory_breaker_reset_ms, 30000),
    case pearl_circuit_breaker:check(BreakerName) of
        circuit_open ->
            pearl_stats:increment(memory_circuit_open_skips),
            logger:info("pearl_memory_client: breaker open for backend=~p, skipping "
                       "augment call for ~s — proceeding without memory context",
                       [Backend, ProjectKey]),
            <<>>;
        ok ->
            case do_search(Backend, ProjectKey, Query) of
                {ok, Text} when byte_size(Text) > 0 ->
                    pearl_circuit_breaker:record_success(BreakerName),
                    %% Counted, not just logged. Whether memory actually
                    %% reached the model is THE measure of whether this
                    %% stack is working, and until now it existed only as
                    %% an info-level log line — invisible to /stats, to the
                    %% dashboard, and to anything that cannot read the
                    %% container's stdout.
                    bump(<<"memory_augmented_">>, Backend),
                    pearl_stats:increment(memory_augmented_bytes_total, byte_size(Text)),
                    logger:info("pearl_memory_client: augmented from backend=~p for ~s "
                               "(~p bytes of context)", [Backend, ProjectKey, byte_size(Text)]),
                    Text;
                {ok, _} ->
                    %% Empty result is a legitimate answer (backend
                    %% reached fine, just had nothing relevant) — not a
                    %% failure, don't count it against the breaker.
                    pearl_circuit_breaker:record_success(BreakerName),
                    bump(<<"memory_empty_">>, Backend),
                    logger:info("pearl_memory_client: backend=~p reached fine for ~s but "
                               "returned nothing relevant — no augmentation this turn",
                               [Backend, ProjectKey]),
                    <<>>;
                {error, _Reason} ->
                    pearl_circuit_breaker:record_failure(BreakerName, Threshold, ResetMs),
                    bump(<<"memory_failed_">>, Backend),
                    <<>>
            end
    end.

%% persist_async(Backend, ProjectKey, UserQuery, AssistantResponse) -> ok
%%
%% Fire-and-forget write of this turn to the given backend — spawned so
%% it never adds latency to the response pearl already returned to the
%% agent, mirroring the same async-write philosophy vllm_proxy's own
%% TrajRAG compactor uses (vllm_compactor:persist_to_memory/3 ->
%% vllm_memory:insert_async/3). A failed write is logged and dropped,
%% never surfaced back to the caller — pearl_router calls this after it
%% has already sent (or is about to send) the response onward.
%%
%% Backend :: mem0 | graphiti | letta | none
%%   lightrag and codebase are deliberately NOT accepted here — both are
%%   read-only (see routing_manager's {error, lightrag_not_support_add} /
%%   {error, codebase_memory_read_only}). pearl_classifier already
%%   downgrades those to `none` defensively before this is ever called,
%%   but the do_persist/4 clauses below reject them too as a second,
%%   independent line of defense rather than relying solely on the
%%   classifier having gotten it right.
persist_async(none, _ProjectKey, _UserQuery, _AssistantResponse) ->
    ok;
persist_async(Backend, ProjectKey, UserQuery, AssistantResponse) ->
    %% The write runs after the response, in its own process: carry the
    %% request's trace over so its end is reported, and so the call to
    %% hybrid_memory_proxy is traced too.
    {Trace, NoPersist} = pearl_trace:current(),
    spawn(fun() ->
        pearl_trace:adopt(Trace, NoPersist),
        case do_persist(Backend, ProjectKey, UserQuery, AssistantResponse) of
            ok ->
                pearl_stats:increment(memory_writes_ok),
                pearl_trace:emit(<<"persist">>, <<"ok">>, #{backend => Backend});
            {error, Reason} ->
                pearl_stats:increment(memory_writes_error),
                pearl_trace:emit(<<"persist">>, <<"error">>,
                                 #{backend => Backend,
                                   reason  => iolist_to_binary(io_lib:format("~p", [Reason]))}),
                logger:warning("pearl_memory_client: persist to ~p failed for ~s (~p)",
                               [Backend, ProjectKey, Reason])
        end
    end),
    ok.

%% ── Internal ──────────────────────────────────────────────────────────────────

%% binary_to_atom on a constructed name is safe here for the same reason
%% pearl_router's list_to_atom is: Backend only ever comes from
%% pearl_classifier's normalisation onto a small fixed set, so the number
%% of distinct atoms this can create is bounded by that set, not by input.
bump(Prefix, Backend) ->
    Name = <<Prefix/binary, (atom_to_binary(Backend, utf8))/binary>>,
    pearl_stats:increment(binary_to_atom(Name, utf8)).

do_search(graphiti, ProjectKey, Query) ->
    %% Now a genuine graphiti-only lookup. This used to fall through to
    %% mem0, because graphiti was a stub with no real search behind it and
    %% routing_manager exposed no graphiti-only path — borrowing mem0's
    %% answer beat returning nothing. Graphiti is now an entity/
    %% relationship graph over FalkorDB and answers a question mem0
    %% structurally cannot ("what is connected to X, and how"), so sending
    %% these queries to mem0 would now return the wrong KIND of answer,
    %% not merely a substitute one.
    call_and_extract("/memory/search", #{
        <<"user_id">> => ProjectKey,
        <<"query">>   => Query,
        <<"backend">> => <<"graphiti">>
    });
do_search(mem0, ProjectKey, Query) ->
    %% Naming mem0 explicitly matters now that it is a real store. Without
    %% a "backend" field hybrid_memory_proxy falls to its `default` clause,
    %% which fans out to mem0 AND graphiti and returns them NESTED as
    %% {"mem0": {...}, "graphiti": {...}} — a shape with no top-level
    %% context/text/content key, so extract_text/1 below would find nothing
    %% and silently drop every mem0 hit. Asking for the one backend we
    %% actually classified for also skips a pointless graphiti round-trip.
    call_and_extract("/memory/search", #{
        <<"user_id">> => ProjectKey,
        <<"query">>   => Query,
        <<"backend">> => <<"mem0">>
    });
do_search(letta, ProjectKey, Query) ->
    call_and_extract("/memory/letta/search", #{
        <<"user_id">> => ProjectKey,
        <<"query">>   => Query
    });
do_search(lightrag, _ProjectKey, Query) ->
    call_and_extract("/memory/lightrag/query", #{
        <<"query">> => Query
    });
do_search(codebase, ProjectKey, Query) ->
    %% Read-only — hybrid_memory_proxy proxies this to
    %% codebase-memory-mcp's search_code tool over its embedded HTTP
    %% /rpc endpoint (NOT the project's primary stdio MCP transport).
    %% user_id is passed for consistency with the other backends' /memory/
    %% search contract but isn't actually used by codebase-memory-mcp,
    %% which has no per-user concept — it's scoped by project/repo instead.
    call_and_extract("/memory/search", #{
        <<"user_id">>  => ProjectKey,
        <<"query">>    => Query,
        <<"backend">>  => <<"codebase">>
    });
do_search(task_memory, ProjectKey, Query) ->
    %% Deliberately cross-project — task_memory_store on the
    %% hybrid_memory_proxy side searches across ALL projects by default,
    %% not just this one. ProjectKey is still sent (useful for the
    %% backend to tag/trace where a match came from), it just isn't used
    %% as a search filter.
    call_and_extract("/memory/search", #{
        <<"user_id">>  => ProjectKey,
        <<"query">>    => Query,
        <<"backend">>  => <<"task_memory">>
    }).

%% do_persist(Backend, ProjectKey, UserQuery, AssistantResponse) -> ok | {error, Reason}
%%
%% Builds a proper messages-list turn ([{"role":"user",...},
%% {"role":"assistant",...}]) — see hybrid_memory_proxy_http.erl's
%% normalize_messages/1 fix for why this must be a list, not a single
%% wrapped object, for mem0/letta's real APIs to accept it correctly.
do_persist(mem0, ProjectKey, UserQuery, AssistantResponse) ->
    call_add("/memory/add", ProjectKey, UserQuery, AssistantResponse, <<"mem0">>);
do_persist(graphiti, ProjectKey, UserQuery, AssistantResponse) ->
    %% Graphiti-only now, for the same reason as do_search/3 above. This
    %% previously wrote via "default" (a dual-write to mem0 AND graphiti)
    %% purely because no graphiti-only write path existed; keeping that
    %% would now put every graphiti-classified turn into mem0's per-user
    %% fact store as a side effect, which is a different backend with
    %% different semantics.
    call_add("/memory/add", ProjectKey, UserQuery, AssistantResponse, <<"graphiti">>);
do_persist(letta, ProjectKey, UserQuery, AssistantResponse) ->
    call_add("/memory/letta/add", ProjectKey, UserQuery, AssistantResponse, undefined);
do_persist(lightrag, _ProjectKey, _UserQuery, _AssistantResponse) ->
    {error, lightrag_read_only};
do_persist(codebase, _ProjectKey, _UserQuery, _AssistantResponse) ->
    {error, codebase_read_only};
do_persist(task_memory, ProjectKey, UserQuery, AssistantResponse) ->
    %% The whole point of this backend: UserQuery is the task
    %% description, AssistantResponse is how it was actually approached
    %% and what happened — exactly the pair task_memory_store indexes on,
    %% via the SAME /memory/add contract every other writable backend
    %% uses (normalize_messages/1 on the hybrid_memory_proxy side splits
    %% this back into task/approach text by role).
    call_add("/memory/add", ProjectKey, UserQuery, AssistantResponse, <<"task_memory">>).

call_add(Path, ProjectKey, UserQuery, AssistantResponse, BackendBin) ->
    BaseUrl = pearl_config:get(hybrid_memory_proxy_url, "http://127.0.0.1:9000"),
    TimeoutMs = pearl_config:get(memory_write_timeout_ms, 8000),
    Url = BaseUrl ++ Path,
    Messages = [
        #{<<"role">> => <<"user">>,      <<"content">> => UserQuery},
        #{<<"role">> => <<"assistant">>, <<"content">> => AssistantResponse}
    ],
    Payload = case BackendBin of
        undefined -> #{<<"user_id">> => ProjectKey, <<"content">> => Messages};
        _         -> #{<<"user_id">> => ProjectKey, <<"content">> => Messages,
                        <<"backend">> => BackendBin}
    end,
    case pearl_http_client:post_json(Url, Payload, TimeoutMs) of
        {ok, _Response} -> ok;
        {error, Reason} -> {error, Reason}
    end.

call_and_extract(Path, Payload) ->
    BaseUrl = pearl_config:get(hybrid_memory_proxy_url, "http://127.0.0.1:9000"),
    TimeoutMs = pearl_config:get(memory_lookup_timeout_ms, 5000),
    Url = BaseUrl ++ Path,
    case pearl_http_client:post_json(Url, Payload, TimeoutMs) of
        {ok, Response} ->
            {ok, extract_text(Response)};
        {error, Reason} ->
            logger:warning("pearl_memory_client: ~s failed (~p)", [Path, Reason]),
            {error, Reason}
    end.

%% hybrid_memory_proxy's response shapes vary by backend (mem0/graphiti/
%% letta/lightrag each return their own upstream's JSON verbatim inside
%% the {"ok", Result} wrapper). Rather than assume one fixed schema, look
%% for the most common text-bearing keys and fall back to the whole
%% payload serialized, so pearl always gets *something* usable to inject
%% even from a backend shape it doesn't specifically know about yet.
%% BUG FIX: the fallback used to serialize the ENTIRE raw response map
%% with io_lib:format("~p", ...) and hand that to the caller as "memory
%% content" whenever none of the expected keys were present — meaning a
%% response shape this function didn't recognize would inject
%% Erlang-term-syntax garbage (field names, nested tuples, everything)
%% directly into the model's context as if it were real memory content.
%% Better to add nothing than to inject noise the model has to parse
%% around — same "degrade to no augmentation" philosophy used everywhere
%% else a memory lookup can fail.
extract_text(Response) when is_map(Response) ->
    %% task_memory's search response shape (#{<<"results">> => [Record,
    %% ...]}) is structurally different from every other backend — a
    %% LIST of structured records, not one pre-formatted text field —
    %% so it was ALWAYS falling through to the generic first_present/2
    %% path below, which correctly refuses to guess at an unrecognized
    %% non-text shape. Confirmed in production: this silently discarded
    %% every task_memory search result, on every single search, the
    %% whole time — the actual reason memory never appeared to persist
    %% across sessions from the client's side, even once writes were
    %% confirmed succeeding. Handle it explicitly instead of guessing.
    case maps:get(<<"results">>, Response, undefined) of
        Results when is_list(Results), Results =/= [] ->
            format_task_memory_results(Results);
        _ ->
            case first_present(Response, [<<"response">>, <<"context">>, <<"text">>, <<"content">>, <<"result">>]) of
                {ok, Text} when is_binary(Text) ->
                    Text;
                {ok, Other} ->
                    logger:warning("pearl_memory_client: found a memory-content key but its "
                                   "value wasn't a binary (~p) — skipping augmentation for this "
                                   "result rather than injecting a non-text value into context",
                                   [classify_shape(Other)]),
                    <<>>;
                error ->
                    logger:warning("pearl_memory_client: backend response matched none of the "
                                   "expected keys (response/context/text/content/result) — "
                                   "skipping augmentation rather than injecting the raw response. "
                                   "Response keys were: ~p", [maps:keys(Response)]),
                    <<>>
            end
    end;
extract_text(_) ->
    <<>>.

%% format_task_memory_results/1 — one "Task: .../Approach: ..." block
%% per record, blank-line separated. Records missing either field (only
%% possible from data that predates this store's current shape, or
%% genuinely malformed) are dropped rather than injected partially —
%% same "add nothing rather than inject noise" philosophy as the rest
%% of this module.
format_task_memory_results(Results) ->
    Blocks = [B || R <- Results, B <- [format_one_result(R)], B =/= <<>>],
    iolist_to_binary(lists:join(<<"\n\n">>, Blocks)).

format_one_result(#{<<"task_text">> := Task, <<"approach_text">> := Approach})
  when is_binary(Task), is_binary(Approach) ->
    <<"Task: ", Task/binary, "\nApproach: ", Approach/binary>>;
%% codebase-memory returns a different record shape under the same
%% "results" key: a code chunk plus where it lives. Without this clause
%% every codebase hit fell through to the catch-all and was dropped, so a
%% search that genuinely matched still produced zero augmentation — the
%% same silent-discard this function's task_memory clause was added to
%% fix, just for the other structured backend. The location line matters
%% as much as the code: it is what makes the snippet actionable.
format_one_result(#{<<"path">> := Path, <<"snippet">> := Snippet} = R)
  when is_binary(Path), is_binary(Snippet) ->
    Start = maps:get(<<"start_line">>, R, 0),
    End   = maps:get(<<"end_line">>, R, 0),
    Loc = iolist_to_binary(io_lib:format("~s:~p-~p", [Path, Start, End])),
    <<Loc/binary, "\n", Snippet/binary>>;
format_one_result(_Other) ->
    <<>>.

%% For the warning log above — enough to diagnose an unrecognized shape
%% without dumping potentially large/sensitive content into logs.
classify_shape(V) when is_list(V) -> {list, length(V)};
classify_shape(V) when is_map(V) -> {map, maps:keys(V)};
classify_shape(V) when is_integer(V) -> {integer, V};
classify_shape(V) when is_float(V) -> {float, V};
classify_shape(V) when is_atom(V) -> {atom, V};
classify_shape(_V) -> unknown.

first_present(_Map, []) ->
    error;
first_present(Map, [Key | Rest]) ->
    case maps:find(Key, Map) of
        {ok, V} -> {ok, V};
        error -> first_present(Map, Rest)
    end.
