%%% pearl_semantic_router — embedding-similarity routing, an alternative
%%% to pearl_classifier's LLM-based classification.
%%%
%%% Design: `semantic_routes` (config) is a static list of route specs,
%%% each carrying a handful of example utterances representative of that
%%% route's intent (e.g. "plan the sprint" for a PM/planning route,
%%% "fix this bug" for a coding route) plus the decision to return when
%%% that route is selected (model, memory_backend, persist, write_backend
%%% — same shape pearl_classifier already returns, so pearl_router and
%%% pearl_vllm_client need no changes regardless of which classification
%%% mechanism produced the decision).
%%%
%%% At startup (and on force_recompute/0, and on the automatic retry that
%%% a failed pass arms — see schedule_retry/2), each route's examples are
%%% embedded via pearl_embed_client and kept per example; a request
%%% scores against a route as its CLOSEST example. (Until 2026-09-11 the
%%% examples were averaged into one centroid, which blurred as examples got
%%% more varied: "Remember we use Postgres 15" missed user_facts while "what
%%% does a semantic router do?" matched it.) This is the ONLY place
%%% embedding calls are cached; per-request classification always embeds
%%% the live incoming text fresh, since that's the actual text being routed.
%%%
%%% IMPORTANT: unlike pearl_targets (whose get/0 only ever reads cached
%%% state), classify/1 below does real network I/O (embedding the
%%% incoming request) OUTSIDE the gen_server call — only the cached route
%%% embeddings are read via a cheap gen_server:call. If classify/1 embedded
%%% the request INSIDE a gen_server call, every concurrent agent request
%%% would serialize through this one process's mailbox waiting on HTTP —
%%% exactly the kind of accidental single-point bottleneck
%%% docs/EXTERNAL_ROUTING_DESIGN_B.md documents as a real bug elsewhere
%%% in this stack (see its "Stateless mode" section). Keeping the I/O in
%%% the caller's own process keeps concurrent classify calls genuinely
%%% parallel.
-module(pearl_semantic_router).
-behaviour(gen_server).

-export([start_link/0, classify/1, force_recompute/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-record(state, {
    %% {RouteSpec, one embedding per example}
    routes = []   :: [{map(), [[float()]]}],
    ready  = false :: boolean(),
    %% A pending retry (see schedule_retry/2) and the delay it was armed
    %% with, which doubles while the embedder stays unreachable.
    retry   = undefined :: undefined | reference(),
    backoff = 0         :: non_neg_integer()
}).

%% Retry bounds for the startup race described at compute_routes below.
-define(RETRY_MIN_MS, 15000).
-define(RETRY_MAX_MS, 120000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% classify(UserContent) ->
%%   {ok, Score :: float(), RouteSpec :: map()} | no_decision
%%
%% RouteSpec (when returned) has the same fields pearl_classifier's LLM
%% path produces: #{model, memory_backend, persist, write_backend}.
%% Never throws — any failure (embedder unreachable, no routes computed
%% yet, mismatched vector shapes) yields `no_decision`, letting
%% pearl_classifier fall back to its own safe defaults exactly as it does
%% for an LLM classification failure.
classify(UserContent) when is_binary(UserContent) ->
    try
        {Routes, Ready} = get_routes(),
        do_classify(UserContent, Routes, Ready)
    catch
        Class:Reason ->
            logger:warning("pearl_semantic_router: classify/1 crashed (~p:~p) — "
                           "falling back to no_decision", [Class, Reason]),
            no_decision
    end.

%% force_recompute() -> ok
%% Triggers immediate re-embedding of all route examples — useful after
%% changing semantic_routes or right after vllm-embedder becomes reachable
%% following a startup race.
force_recompute() ->
    ?MODULE ! compute_routes,
    ok.

init([]) ->
    self() ! compute_routes,
    {ok, #state{}}.

handle_call(get_routes, _From, State) ->
    {reply, {State#state.routes, State#state.ready}, State};
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(compute_routes, State) ->
    {noreply, do_compute_routes(State)};
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% ── Internal ──────────────────────────────────────────────────────────────────

get_routes() ->
    gen_server:call(?MODULE, get_routes).

do_compute_routes(State) ->
    RouteSpecs = pearl_config:get(semantic_routes, []),
    Results  = [compute_one_route(RouteSpec) || RouteSpec <- RouteSpecs],
    Computed = [Entry || {ok, Entry} <- Results],
    %% `failed` means the route HAS examples and none of them embedded —
    %% the embedder was unreachable. `skip` means the route declares no
    %% examples and is reached only through project_routes, which is
    %% deliberate (see a site's project routes, site_semantic_routes in
    %% sys.config), so it must never look like something to retry.
    Failed   = [R || R <- Results, R =:= failed],
    Ready = Computed =/= [],
    case Ready of
        true ->
            logger:notice("pearl_semantic_router: embedded examples for ~p route(s) (~p examples)",
                          [length(Computed), lists:sum([length(V) || {_, V} <- Computed])]);
        false ->
            logger:warning("pearl_semantic_router: no routes could be computed (empty "
                           "semantic_routes config, or embedder unreachable for every "
                           "example) — semantic routing disabled, pearl_classifier will "
                           "fall back to defaults until this resolves")
    end,
    schedule_retry(Failed =/= [], State#state{routes = Computed, ready = Ready}).

%% schedule_retry(AnyRouteFailed, State) -> State
%%
%% Route examples used to be embedded exactly once, at startup, and
%% recovery needed an operator to call force_recompute/0. vllm-embedder
%% comes up after pearl does, so EVERY boot of the whole stack — every
%% host reboot — left pearl running with semantic routing disabled and no
%% memory injected into any agent's request, logging one warning at boot
%% and nothing afterwards. That is precisely the failure that is invisible
%% until someone reads a trace and finds the team worked a whole board
%% with no memory. So a failed pass now re-arms itself, and says so.
schedule_retry(false, State) ->
    State#state{retry = cancel_retry(State#state.retry), backoff = 0};
schedule_retry(true, State) ->
    _ = cancel_retry(State#state.retry),
    Delay = case State#state.backoff of
                0 -> ?RETRY_MIN_MS;
                B -> min(?RETRY_MAX_MS, B * 2)
            end,
    logger:notice("pearl_semantic_router: at least one route's examples could not be "
                  "embedded — retrying in ~ps (the embedder usually starts after pearl "
                  "does; force_recompute/0 retries at once)", [Delay div 1000]),
    State#state{retry = erlang:send_after(Delay, self(), compute_routes),
                backoff = Delay}.

cancel_retry(undefined) ->
    undefined;
cancel_retry(Ref) ->
    _ = erlang:cancel_timer(Ref),
    undefined.

compute_one_route(RouteSpec) ->
    Name = maps:get(name, RouteSpec, unknown),
    Examples = maps:get(examples, RouteSpec, []),
    Embeddings = lists:filtermap(fun(Ex) -> embed_example(Name, Ex) end, Examples),
    case {Embeddings, Examples} of
        {[], []} ->
            %% No examples to embed. Nothing failed, and nothing is wrong.
            skip;
        {[], _} ->
            logger:warning("pearl_semantic_router: route ~p has zero usable example "
                           "embeddings — excluding it until this is fixed", [Name]),
            failed;
        _ ->
            {ok, {RouteSpec, Embeddings}}
    end.

embed_example(RouteName, Example) ->
    case pearl_embed_client:embed(Example) of
        {ok, Vec} ->
            {true, Vec};
        {error, Reason} ->
            logger:warning("pearl_semantic_router: failed to embed example for route ~p (~p)",
                           [RouteName, Reason]),
            false
    end.

do_classify(_UserContent, _Routes, false) ->
    no_decision;
do_classify(UserContent, Routes, true) ->
    %% Real Claude-Code tool output (file contents, command results,
    %% JSON blobs) can be many KB — comfortably over nomic-embed-text's
    %% 8192-token limit (--max-model-len=8192 in docker-compose.yml).
    %% Confirmed in production: a 143-message session hit "prompt
    %% contains at least 8193 input tokens", failing embedding outright
    %% and silently falling back to no_decision for that turn. Routing
    %% only needs enough signal to classify intent (PM/planning vs
    %% coding), not the full content, so truncating is the right fix
    %% here, not raising the embedder's context window — that would
    %% just delay the same failure to a longer input, and cost more
    %% GPU memory for no routing-quality benefit.
    Truncated = truncate_for_embedding(UserContent),
    case pearl_embed_client:embed(Truncated) of
        {ok, QueryVec} ->
            Threshold = pearl_config:get(semantic_similarity_threshold, 0.5),
            Scored = [{closest_example(QueryVec, Vecs), RouteSpec}
                      || {RouteSpec, Vecs} <- Routes],
            pick_best(lists:reverse(lists:keysort(1, Scored)), Threshold);
        {error, Reason} ->
            logger:warning("pearl_semantic_router: failed to embed incoming request (~p) "
                           "— falling back to no_decision", [Reason]),
            no_decision
    end.

%% A route's score: its closest example's similarity to the request.
closest_example(QueryVec, Vecs) ->
    lists:max([safe_cosine_similarity(QueryVec, V) || V <- Vecs]).

%% truncate_for_embedding/1 — conservative character-based cap, not a
%% real tokenizer estimate. Code and JSON tool output (exactly the
%% content that triggers this) tokenize LESS efficiently than natural
%% language — more, shorter tokens per character due to punctuation and
%% short identifiers — so a naive chars-per-token estimate (this
%% codebase uses ~2.7 elsewhere, in vllm_proxy_otp's config, for
%% natural-language context budgeting) would undercount tokens badly
%% for this specific content, right when precision matters most. Using
%% a much smaller default (embedding_max_chars, 6000) leaves real
%% margin rather than cutting it close.
truncate_for_embedding(UserContent) ->
    MaxChars = pearl_config:get(embedding_max_chars, 6000),
    case byte_size(UserContent) > MaxChars of
        true -> pearl_utf8:prefix(UserContent, MaxChars);
        false -> UserContent
    end.

%% A route may set its own min_score, else semantic_similarity_threshold
%% applies. Worth it because a false match costs differently per route: on
%% user_facts it is harmless (mem0 stores only extracted facts, and recall
%% needs a related fact), on a task route it writes a junk task_memory
%% record.
pick_best([], _Threshold) ->
    no_decision;
pick_best([{Score, RouteSpec} | _Rest], Threshold) ->
    Min = maps:get(min_score, RouteSpec, Threshold),
    case Score >= Min of
        true ->
            {ok, Score, RouteSpec};
        false ->
            logger:info("pearl_semantic_router: best match ~p score ~p below its "
                        "threshold ~p — no route selected",
                        [maps:get(name, RouteSpec, unknown), Score, Min]),
            no_decision
    end.

%% Guards against mismatched vector lengths (e.g. embedding_model changed
%% between when an example was embedded and now) — lists:zipwith/3
%% requires equal-length lists and throws otherwise, which would
%% otherwise crash the calling request's process rather than degrading
%% gracefully.
safe_cosine_similarity(A, B) when length(A) =:= length(B) ->
    Dot = lists:sum(lists:zipwith(fun(X, Y) -> X * Y end, A, B)),
    NormA = math:sqrt(lists:sum([X * X || X <- A])),
    NormB = math:sqrt(lists:sum([Y * Y || Y <- B])),
    case NormA * NormB of
        Denom when Denom > 0.0 -> Dot / Denom;
        _ -> 0.0
    end;
safe_cosine_similarity(_A, _B) ->
    0.0.
