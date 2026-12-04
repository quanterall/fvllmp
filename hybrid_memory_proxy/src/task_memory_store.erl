%%% task_memory_store — cross-session, cross-project memory of HOW past
%%% tasks were actually solved.
%%%
%%% WHY THIS IS A DISTINCT BACKEND, NOT SOMETHING SMUGGLED INTO AN
%%% EXISTING ONE:
%%%
%%%   - mem0 is user facts/preferences, not task/outcome records.
%%%   - graphiti is entity relationships over time, not a task ledger.
%%%   - letta is per-agent-persona memory, not project/task memory.
%%%   - lightrag is general document RAG; task memory needs structured
%%%     fields (project, outcome, timestamp) a plain document store
%%%     doesn't model as first-class, filterable data.
%%%   - codebase_memory_mcp is read-only structural code knowledge, not
%%%     "what did we try and did it work."
%%%   - vllm_proxy's own TrajRAG is per-session trajectory — it forgets
%%%     the moment a session ends. This store is explicitly the opposite:
%%%     durable across every session, every project, forever (until
%%%     explicitly pruned).
%%%
%%% DESIGN:
%%%
%%% Storage is dets (durable, on disk) mirrored into an ets table (fast
%%% in-memory scoring) — dets alone would mean disk I/O on every search;
%%% ets alone would lose everything on restart. Loaded from dets into ets
%%% once at startup, kept in sync on every write.
%%%
%%% Retrieval prefers SEMANTIC similarity via vllm_embedder (which calls
%%% vllm_proxy's own model_registry-resolved embedding model — see
%%% vllm_embedder.erl's module doc for why that's the right place for
%%% this rather than a separate embedding service). Each record's
%%% embedding is computed once at write time and stored alongside it;
%%% queries are embedded once at search time and compared via cosine
%%% similarity. If embeddings are disabled (embeddings_enabled=false) or
%%% the embedding call fails for a given text, this transparently falls
%%% back to token-overlap (Jaccard-style) scoring for that record/query
%%% instead of failing outright — a degraded-but-functional search beats
%%% no search. Records written before embeddings were enabled simply have
%%% no stored embedding and always score via the keyword fallback until
%%% re-added.
%%%
%%% SCALE NOTE: search does an ets:foldl over every record, computing a
%%% cosine similarity (or keyword score) per record. Fine for hundreds to
%%% low thousands of procedures. If this store grows much larger than
%%% that, it needs a real vector index — not a concern worth solving
%%% before it's real.
-module(task_memory_store).
-behaviour(gen_server).

-export([start_link/0, add/3, search/1, search/2, all_count/0, project_counts/0, list/2,
         delete_project/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(ETS_TAB, task_memory_ets).
-define(DETS_TAB, task_memory_dets).

-record(record, {
    id            :: integer(),
    project_key   :: binary(),
    task_text     :: binary(),
    approach_text :: binary(),
    created_at    :: integer(),
    %% undefined if embeddings were disabled or the embedding call failed
    %% at write time — such records fall back to keyword scoring forever
    %% (until re-added), rather than blocking the write on a retry loop.
    embedding     :: [float()] | undefined
}).

%% ── Public API ────────────────────────────────────────────────────────────────

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% add(ProjectKey, TaskText, ApproachText) -> ok
%%   TaskText     — what was being solved (the user's original ask)
%%   ApproachText — what was actually done and how it turned out (the
%%                  assistant's response, or a distilled summary of it)
add(ProjectKey, TaskText, ApproachText) ->
    gen_server:call(?MODULE, {add, ProjectKey, TaskText, ApproachText}).

%% search(Query) -> [#{...}] — top 5 across ALL projects (see search/2)
search(Query) ->
    search(Query, #{}).

%% search(Query, Opts) -> [#{project_key, task_text, approach_text,
%%                            created_at, score}]
%%   Opts:
%%     limit        (default 5)
%%     project_key  — if set, restrict to this project only. Default
%%                    (unset) searches ACROSS ALL PROJECTS deliberately:
%%                    the whole point of this store is that a procedure
%%                    solved in project A should be found again from
%%                    project B, not just re-found within the same
%%                    project. Pass project_key explicitly only if you
%%                    specifically want project-scoped recall instead.
%%     exclude_projects — project_keys whose records are skipped; used for
%%                    tenants on task_memory_isolated_projects (see
%%                    routing_manager's task_memory search clause).
search(Query, Opts) ->
    gen_server:call(?MODULE, {search, Query, Opts}).

%% all_count() -> non_neg_integer() — for /health and dashboards
all_count() ->
    gen_server:call(?MODULE, all_count).

%% project_counts() -> [{ProjectKey, Records, LastCreatedAt}] — for the
%% dashboard's Projects page. Reads ets directly: the table is protected,
%% so any process may read it.
project_counts() ->
    Counts = ets:foldl(fun(Rec, Acc) ->
        Key = Rec#record.project_key,
        {N, Last} = maps:get(Key, Acc, {0, 0}),
        Acc#{Key => {N + 1, max(Last, Rec#record.created_at)}}
    end, #{}, ?ETS_TAB),
    [{Key, N, Last} || {Key, {N, Last}} <- maps:to_list(Counts)].

%% list(Limit, ExcludedProjects) -> the newest records first, in search/2's
%% shape with score null: the dashboard's "Show All", which an empty search
%% cannot serve now that searches have a minimum score. Reads ets directly.
list(Limit, Excluded) ->
    Recs = [R || R <- ets:tab2list(?ETS_TAB),
                 not lists:member(R#record.project_key, Excluded)],
    Sorted = lists:sort(fun(A, B) -> A#record.created_at >= B#record.created_at end, Recs),
    [record_to_map(R, null) || R <- lists:sublist(Sorted, Limit)].

%% delete_project(ProjectKey) -> {ok, Deleted}: every record of that
%% project, from ets and dets. Through the gen_server because the ets
%% table is protected. The agent simulation removes its test data this way.
delete_project(ProjectKey) when is_binary(ProjectKey) ->
    gen_server:call(?MODULE, {delete_project, ProjectKey}).

%% ── gen_server ────────────────────────────────────────────────────────────────

init([]) ->
    Path = application:get_env(hybrid_memory_proxy, task_memory_dets_path,
                                "task_memory.dets"),
    ets:new(?ETS_TAB, [named_table, protected, set, {keypos, #record.id}]),
    case dets:open_file(?DETS_TAB, [{file, Path}, {type, set},
                                     {keypos, #record.id}]) of
        {ok, ?DETS_TAB} ->
            load_from_dets(),
            Count = ets:info(?ETS_TAB, size),
            logger:notice("task_memory_store: started (~p records loaded from ~s)",
                          [Count, Path]),
            {ok, #{}};
        {error, Reason} ->
            logger:error("task_memory_store: failed to open dets file ~s (~p) — "
                        "falling back to in-memory-only (records will NOT survive "
                        "a restart)", [Path, Reason]),
            {ok, #{}}
    end.

handle_call({add, ProjectKey, TaskText, ApproachText}, _From, State) ->
    Id = erlang:unique_integer([positive, monotonic]),
    %% Embed task+approach together — the combined text is what a future
    %% query is compared against, so both need to be in the same vector.
    CombinedText = <<TaskText/binary, "\n", ApproachText/binary>>,
    Embedding = case vllm_embedder:embed(CombinedText) of
        {ok, Vec} -> Vec;
        {error, Reason} ->
            logger:warning("task_memory_store: embedding failed for new record "
                           "(~p) — falling back to keyword scoring for this record",
                           [Reason]),
            undefined
    end,
    Record = #record{
        id = Id,
        project_key = ProjectKey,
        task_text = TaskText,
        approach_text = ApproachText,
        created_at = erlang:system_time(second),
        embedding = Embedding
    },
    ets:insert(?ETS_TAB, Record),
    %% Best-effort dets write — if dets isn't open (failed at init), this
    %% silently does nothing rather than crashing the write path; the
    %% record still lives in ets for this run.
    catch dets:insert(?DETS_TAB, Record),
    catch dets:sync(?DETS_TAB),
    %% {ok, _}, not bare `ok` — hybrid_memory_proxy_http:reply_result/2
    %% only matches the {ok, Result} 2-tuple as success; every other
    %% backend (mem0/graphiti/letta) already returns that shape. A bare
    %% `ok` fell through to reply_result's ERROR clause, so every
    %% genuinely successful task_memory write was replied to as a 502
    %% with body {"error":"ok"} — confirmed in production, this tripped
    %% pearl's circuit breaker repeatedly even though nothing was
    %% actually failing.
    {reply, {ok, #{<<"id">> => Id}}, State};

handle_call({search, Query, Opts}, _From, State) ->
    Limit = maps:get(limit, Opts, 5),
    ProjectFilter = maps:get(project_key, Opts, undefined),
    Excluded = maps:get(exclude_projects, Opts, []),
    %% Minimum score for a record to count as related at all, per scoring
    %% kind (embedding cosine, keyword overlap). See score_record/4.
    MinScores = {application:get_env(hybrid_memory_proxy, task_memory_min_score, 0.62),
                 application:get_env(hybrid_memory_proxy, task_memory_min_keyword_score, 0.5)},
    QueryTokens = tokenize(Query),
    QueryEmbedding = case vllm_embedder:embed_query(Query) of
        {ok, Vec} -> Vec;
        {error, Reason} ->
            logger:warning("task_memory_store: query embedding failed (~p) — "
                           "falling back to keyword scoring for this search",
                           [Reason]),
            undefined
    end,
    Results = ets:foldl(fun(Rec, Acc) ->
        case (ProjectFilter =:= undefined orelse Rec#record.project_key =:= ProjectFilter)
             andalso not lists:member(Rec#record.project_key, Excluded) of
            true ->
                Score = score_record(QueryTokens, QueryEmbedding, Rec, MinScores),
                case Score > 0 of
                    true  -> [{Score, Rec} | Acc];
                    false -> Acc
                end;
            false ->
                Acc
        end
    end, [], ?ETS_TAB),
    Sorted = lists:sort(fun({S1, _}, {S2, _}) -> S1 >= S2 end, Results),
    Top = lists:sublist(Sorted, Limit),
    Reply = [record_to_map(Rec, Score) || {Score, Rec} <- Top],
    {reply, Reply, State};

handle_call({delete_project, ProjectKey}, _From, State) ->
    Ids = [R#record.id || R <- ets:tab2list(?ETS_TAB), R#record.project_key =:= ProjectKey],
    [begin ets:delete(?ETS_TAB, Id), catch dets:delete(?DETS_TAB, Id) end || Id <- Ids],
    catch dets:sync(?DETS_TAB),
    {reply, {ok, length(Ids)}, State};

handle_call(all_count, _From, State) ->
    {reply, ets:info(?ETS_TAB, size), State};

handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    catch dets:close(?DETS_TAB),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% ── Internal ──────────────────────────────────────────────────────────────────

load_from_dets() ->
    dets:foldl(fun(Rec, Acc) ->
        ets:insert(?ETS_TAB, Rec),
        Acc
    end, ok, ?DETS_TAB).

%% score_record/4 — prefers semantic (cosine similarity) scoring when
%% both the query and this specific record have an embedding; falls back
%% to token-overlap otherwise. This per-record fallback (rather than an
%% all-or-nothing switch) matters because a store built up over time will
%% have a mix: records added before embeddings were enabled, or added
%% while vllm_proxy's embedding model happened to be briefly unreachable,
%% sit right alongside records that do have one — every record should
%% still be searchable, just with degraded (keyword) precision until it's
%% re-added.
%%
%% A score below the minimum for its kind comes back as 0.0, which the
%% search drops: an unrelated record must not be returned (and injected
%% into a prompt by pearl) just for being the nearest one available.
score_record(QueryTokens, QueryEmbedding, Rec, {MinCosine, MinKeyword}) ->
    case {QueryEmbedding, Rec#record.embedding} of
        {QVec, RVec} when QVec =/= undefined, RVec =/= undefined ->
            at_least(cosine_similarity(QVec, RVec), MinCosine);
        _ ->
            at_least(score_record_keyword(QueryTokens, Rec), MinKeyword)
    end.

at_least(Score, Min) when Score >= Min -> Score;
at_least(_Score, _Min) -> 0.0.

cosine_similarity(A, B) when length(A) =:= length(B) ->
    Dot = lists:sum(lists:zipwith(fun(X, Y) -> X * Y end, A, B)),
    NormA = math:sqrt(lists:sum([X * X || X <- A])),
    NormB = math:sqrt(lists:sum([Y * Y || Y <- B])),
    case NormA * NormB of
        0.0 -> 0.0;
        0 -> 0.0;
        Denom -> Dot / Denom
    end;
cosine_similarity(_A, _B) ->
    %% Dimension mismatch — e.g. the embedding model was changed to a
    %% different dimensionality after some records were already stored.
    %% Treat as "no semantic score" rather than crashing the whole search.
    0.0.

%% Keyword/tag scoring fallback — token-overlap (Jaccard-style) between
%% the query and this record's task+approach text.
score_record_keyword(QueryTokens, #record{task_text = TaskText, approach_text = ApproachText}) ->
    RecordTokens = sets:union(tokenize(TaskText), tokenize(ApproachText)),
    case sets:size(QueryTokens) of
        0 -> 0.0;
        N ->
            Overlap = sets:size(sets:intersection(QueryTokens, RecordTokens)),
            Overlap / N
    end.

tokenize(Text) when is_binary(Text) ->
    Lower = string:lowercase(binary_to_list(Text)),
    Words = string:lexemes(Lower, " \t\n\r.,;:!?()[]{}\"'`"),
    sets:from_list([list_to_binary(W) || W <- Words, length(W) > 2]);
tokenize(_) ->
    sets:new().

record_to_map(#record{project_key = P, task_text = T, approach_text = A,
                       created_at = C}, Score) ->
    #{
        <<"project_key">>   => P,
        <<"task_text">>     => T,
        <<"approach_text">> => A,
        <<"created_at">>    => C,
        <<"score">>         => Score
    }.
