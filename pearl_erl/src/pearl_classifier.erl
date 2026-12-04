%%% pearl_classifier — the "internal small LLM" that makes pearl's routing
%%% decisions intelligent, rather than rule-based.
%%%
%%% Design choice: the classifier model is NOT a separate LLM-serving
%%% stack that pearl stands up on its own. It's just another entry in
%%% vllm_proxy's model_registry (e.g. a small, fast, quantized model
%%% dedicated to classification) — pearl calls it exactly the same way it
%%% will later call the "real" model for the actual generation request.
%%%
%%% Why this matters: vllm_proxy's scheduler is the single admission-
%%% control chokepoint for GPU usage. If pearl's classifier ran against
%%% some separate, ungoverned model server, classification calls would
%%% become an invisible side-channel consumer of GPU/CPU resources that
%%% vllm_proxy's scheduler, quotas, and federation have no visibility
%%% into — directly undermining the Design B principle that vllm_proxy
%%% owns all resource management. Routing every classifier call through
%%% vllm_proxy like any other request keeps that principle intact.
-module(pearl_classifier).

-export([classify/2, extract_response_text/1]).

%% classify(ProjectKey, RequestMap) ->
%%   #{memory_backend := atom(), model := binary(),
%%     persist := boolean(), write_backend := atom()}
%%
%% RequestMap is the original agent request (already decoded from JSON).
%% Never throws — on any failure (timeout, bad JSON from the classifier
%% model, vllm_proxy unreachable), returns safe defaults so a classifier
%% hiccup degrades to "no memory augmentation, default model, don't
%% persist" rather than failing the whole request.
%%
%% persist/write_backend decide whether pearl_router should write this
%% turn back to memory AFTER the real response comes back from
%% vllm_proxy (see pearl_router:route/2) — read-routing and write-routing
%% are independent decisions made in this SAME classifier call, not two
%% separate LLM round-trips.
classify(ProjectKey, RequestMap) ->
    %% Pictures first, before anything text-based is even set up. A request
    %% carrying an image has exactly one correct destination regardless of
    %% what its text says, and neither text mechanism below can reach it:
    %% the embedding router scores text only, and an image-only message has
    %% no text at all, so task_text/1 returns <<>> — which classify_text/2
    %% reads as "nothing to classify, use the defaults", i.e. the
    %% DEFAULT (text-only) model. See pearl_messages:has_image/1 for why
    %% this looks at the whole conversation and not just the last message.
    case pearl_messages:has_image(RequestMap) of
        true  -> vision_decision(ProjectKey);
        false ->
            case project_route(RequestMap) of
                {ok, Route} -> declared_decision(ProjectKey, Route);
                none        -> classify_text(ProjectKey, RequestMap)
            end
    end.

%% project_route/1 — the route a project always takes, when one is declared.
%%
%% Semantic routing infers intent from the words of a request, which is the
%% right answer when nothing better is known. For an agent team it is a guess
%% about something already certain: every card worked in this repository is
%% coding work, and no rephrasing changes that.
%%
%% Inferring it cost real work. A card brief scored 0.566 against the
%% claude_code route's 0.57 floor — four thousandths — so 747 requests in one
%% hour were answered with no memory at all. Widening the examples fixed that
%% instance; it did not stop the next brief drifting under the line. A
%% declared route cannot drift.
%%
%% The project comes from the working directory, which the claude wrapper
%% puts in every request's system prompt (maintenance/agent-env/claude). An
%% image still wins over this: a picture cannot be served by a text route,
%% whoever declares it.
project_route(RequestMap) ->
    case pearl_config:get(project_routes, #{}) of
        Declared when map_size(Declared) =:= 0 ->
            none;
        Declared ->
            case pearl_project_key:cwd(RequestMap) of
                {ok, Path} ->
                    case maps:find(Path, Declared) of
                        {ok, Route} -> {ok, Route};
                        error       -> none
                    end;
                none -> none
            end
    end.

%% declared_decision/2 — the configured route, with the same guards the
%% semantic path applies to its own. The route is operator config rather than
%% model output, but a name no longer present in semantic_routes is an
%% operator typo, and falling back to inference beats routing nowhere.
declared_decision(ProjectKey, Route) ->
    case [R || R <- pearl_config:get(semantic_routes, []),
               maps:get(name, R, undefined) =:= Route] of
        [Spec | _] ->
            DefaultModel = pearl_config:get(default_model, <<"Qwen3-Coder-Next">>),
            Targets = pearl_targets:get(),
            ModelNames = [maps:get(<<"model">>, T, <<>>) || T <- maps:get(targets, Targets, [])],
            pearl_stats:increment(declared_route_used),
            logger:info("pearl_classifier: ~s takes its declared route ~p "
                        "(no classification needed)", [ProjectKey, Route]),
            Decision = normalize_route_spec(Spec, DefaultModel, ModelNames),
            Decision#{route => Route, score => declared};
        [] ->
            logger:warning("pearl_classifier: project_routes names ~p, which is not in "
                           "semantic_routes — classifying ~s instead", [Route, ProjectKey]),
            pearl_stats:increment(declared_route_unknown),
            #{memory_backend => none, model => pearl_config:get(default_model,
                                                               <<"Qwen3-Coder-Next">>),
              persist => false, write_backend => none, also_read => [],
              route => unknown, score => null}
    end.

classify_text(ProjectKey, RequestMap) ->
    DefaultModel = pearl_config:get(default_model, <<"Qwen3-Coder-Next">>),
    Defaults = #{memory_backend => none, model => DefaultModel,
                 persist => false, write_backend => none},

    %% Computed once here (rather than inside call_classifier/4 as
    %% before) so the SAME list used to build the prompt's "choose only
    %% from this list" instruction is also available to validate the
    %% model the classifier actually returned — see normalize_decision/3
    %% (LLM path) and normalize_route_spec/3 (embedding path) — both
    %% apply this same hallucination/typo guard regardless of which
    %% mechanism produced the decision.
    Targets = pearl_targets:get(),
    ModelNames = [maps:get(<<"model">>, T, <<>>) || T <- maps:get(targets, Targets, [])],

    UserContent = pearl_messages:task_text(RequestMap),
    case UserContent of
        <<>> ->
            Defaults;
        _ ->
            %% "embedding" (default) uses pearl_semantic_router — a small
            %% embedding model (e.g. nomic-embed-text) compared by cosine
            %% similarity against per-route reference examples, no LLM
            %% round-trip. "llm" is the original mechanism, kept fully
            %% intact below for anyone who wants to revert. See
            %% pearl_semantic_router.erl module doc for why this is a
            %% meaningfully different (cheaper, more predictable) approach
            %% than an LLM classification call.
            Mode = pearl_config:get(classifier_mode, embedding),
            classify_by_mode(Mode, ProjectKey, UserContent, Defaults, DefaultModel, ModelNames)
    end.

classify_by_mode(embedding, ProjectKey, UserContent, Defaults, DefaultModel, ModelNames) ->
    case pearl_semantic_router:classify(UserContent) of
        {ok, Score, RouteSpec} ->
            pearl_stats:increment(semantic_route_matched),
            logger:info("pearl_classifier: semantic route ~p matched (score=~p) for ~s",
                       [maps:get(name, RouteSpec, unknown), Score, ProjectKey]),
            %% Carry which route won and how confidently through with the
            %% decision — otherwise this is knowable only by grepping
            %% logs, and callers (pearl_router's decision recorder, and
            %% the dashboard behind it) have no way to show WHY a request
            %% was routed where it was. Extra keys; consumers read the
            %% four decision fields by name and ignore the rest.
            Decision = normalize_route_spec(RouteSpec, DefaultModel, ModelNames),
            Decision#{route => maps:get(name, RouteSpec, unknown), score => Score};
        no_decision ->
            pearl_stats:increment(semantic_route_no_match),
            %% Optional secondary attempt via the LLM classifier for a
            %% request the embedding router wasn't confident about —
            %% off by default (an extra network round-trip on every
            %% low-confidence request adds real latency), on by setting
            %% classifier_fallback_to_llm=true.
            case pearl_config:get(classifier_fallback_to_llm, false) of
                true ->
                    logger:info("pearl_classifier: no confident semantic route for ~s — "
                               "falling back to LLM classifier", [ProjectKey]),
                    classify_by_mode(llm, ProjectKey, UserContent, Defaults, DefaultModel, ModelNames);
                false ->
                    Defaults
            end
    end;
classify_by_mode(llm, ProjectKey, UserContent, Defaults, DefaultModel, ModelNames) ->
    ClassifierModel = pearl_config:get(classifier_model, <<"pearl-classifier">>),

    %% Circuit breaker on the CLASSIFIER call only — never on the
    %% real generation forward (pearl_vllm_client), which should
    %% always be attempted regardless of this breaker's state.
    %% See pearl_circuit_breaker's module doc for the full
    %% rationale. Threshold/reset are the same shape as
    %% vllm_proxy's own (fixed) LightRAG breaker: open only after
    %% several consecutive failures, not the first one.
    BreakerName = vllm_proxy_classifier,
    Threshold = pearl_config:get(classifier_breaker_threshold, 3),
    ResetMs = pearl_config:get(classifier_breaker_reset_ms, 30000),
    case pearl_circuit_breaker:check(BreakerName) of
        circuit_open ->
            pearl_stats:increment(classifier_circuit_open_skips),
            logger:info("pearl_classifier: breaker open, skipping classifier "
                       "call for ~s — using no-memory/default-model", [ProjectKey]),
            Defaults;
        ok ->
            case call_classifier(ClassifierModel, ModelNames, UserContent) of
                {ok, Decision} ->
                    pearl_circuit_breaker:record_success(BreakerName),
                    normalize_decision(Decision, DefaultModel, ModelNames);
                {error, Reason} ->
                    pearl_circuit_breaker:record_failure(BreakerName, Threshold, ResetMs),
                    logger:warning("pearl_classifier: classification failed (~p) — "
                                  "falling back to no-memory/default-model", [Reason]),
                    Defaults
            end
    end.

%% ── Internal ──────────────────────────────────────────────────────────────────

%% vision_decision/1 — the routing decision for a request containing a
%% picture. Deliberately NOT run through normalize_route_spec/3's
%% "is this model advertised?" guard that every text route gets.
%%
%% That guard exists to stop a typo or a stale route from silently
%% misrouting text, and its remedy — fall back to default_model — is a
%% safe answer for text and the single most dangerous one here. The
%% vision service runs permanently but can still be restarting, or out
%% of memory (it lives on a thin margin — see docker-compose.yml's
%% vllm-server-vision); if "not reachable right now" collapsed to "send
%% it to Qwen3-Coder-Next", the caller would get a fluent, confident
%% answer about an image no model in the path ever looked at — an
%% invoice's totals, or what is bolted to a machine. A 502 from
%% vllm_proxy is the better outcome by a wide margin: it is visibly
%% wrong, and it says what to fix.
%%
%% The name is registered in vllm_proxy's model_registry permanently,
%% whether or not the container is up, precisely so an unreachable
%% vision service fails as a connection error instead of falling through
%% model_registry's "unknown names resolve to the default upstream"
%% rule — which would land right back on the coding model.
%%
%% memory_backend/persist are `none`/`false` because no memory backend
%% in this stack stores pictures. Augmenting from the text around an
%% image feeds the model context about a DIFFERENT conversation, and
%% writing the turn back would store a caption stripped of the only
%% thing that made it meaningful — the same reasoning that already
%% keeps mid-loop tool turns out of memory (pearl_router:skip_tool_turn/1).
vision_decision(ProjectKey) ->
    Model = pearl_config:get(vision_model, <<"Qwen2.5-VL-7B-Instruct">>),
    pearl_stats:increment(vision_route_matched),
    logger:info("pearl_classifier: request for ~s contains an image — routing to "
                "vision model ~s (memory skipped: no backend stores images)",
                [ProjectKey, Model]),
    #{memory_backend => none, model => Model, persist => false,
      write_backend => none, also_read => [], route => vision, score => null}.

call_classifier(ClassifierModel, ModelNames, UserContent) ->
    VllmProxyUrl = pearl_config:get(vllm_proxy_url, "http://127.0.0.1:8002"),
    ChatPath = pearl_config:get(vllm_proxy_chat_path, "/v1/messages"),
    TimeoutMs = pearl_config:get(classifier_timeout_ms, 8000),

    SystemPrompt = build_classifier_prompt(ModelNames),
    Payload = #{
        <<"model">>    => ClassifierModel,
        <<"max_tokens">> => 200,
        <<"messages">> => [
            #{<<"role">> => <<"system">>, <<"content">> => SystemPrompt},
            #{<<"role">> => <<"user">>,   <<"content">> => UserContent}
        ],
        %% BUG FIX (found during design review): this used to only set
        %% "_memory_preaugmented" and rely on vllm_proxy's normal request
        %% pipeline behaving correctly for a synthetic classification
        %% prompt. It didn't: vllm_proxy's project_key derivation looks
        %% for a working-directory label or a /home/<user>/<project> path
        %% in the system+first-user text, neither of which this
        %% classifier prompt contains. Nearly every classify call
        %% therefore collapsed onto the SAME fallback project_key,
        %% funneling every concurrent agent's classification traffic
        %% through one shared vllm_session gen_statem mailbox (serializing
        %% what should be parallel classify calls) and latching a stale
        %% task-anchor from the first-ever classify call into every
        %% subsequent one forever.
        %%
        %% "_stateless": true tells vllm_proxy to skip vllm_session
        %% entirely for this request — no project_key derivation, no
        %% TrajRAG lookup, no task-anchor injection — while still
        %% resolving "model" via model_registry and admitting through its
        %% own small dedicated scheduler pool (vllm_stateless_scheduler),
        %% so GPU usage stays governed. See vllm_proxy's
        %% docs/EXTERNAL_ROUTING_DESIGN_B.md for the full rationale.
        %% "_memory_preaugmented" is harmless to also set here (it would
        %% be a no-op under "_stateless" anyway, since vllm_session never
        %% runs) but kept for clarity/documentation of intent.
        <<"_stateless">> => true,
        <<"_memory_preaugmented">> => true
    },

    Url = VllmProxyUrl ++ ChatPath,
    case pearl_http_client:post_json(Url, Payload, TimeoutMs) of
        {ok, Response} ->
            Text = extract_response_text(Response),
            parse_classifier_json(Text);
        {error, _} = Err ->
            Err
    end.

build_classifier_prompt(ModelNames) ->
    ModelList = iolist_to_binary(lists:join(<<", ">>, ModelNames)),
    <<"You are a routing classifier. Given the user's message, decide FOUR things:\n"
      "1. Which memory backend is most relevant to READ from for context: "
      "mem0, graphiti, letta, lightrag, codebase, task_memory, or none.\n"
      "   - Use \"codebase\" for questions about this project's own code, "
      "architecture, call graphs, or symbols (read-only source-code "
      "memory, not conversation history).\n"
      "   - Use \"task_memory\" when the user is asking to DO something "
      "(implement, fix, refactor, debug) that may have been solved before "
      "in ANY project, not just this one — task_memory is a shared, "
      "cross-project record of how past tasks were actually approached "
      "and what happened. Prefer this over other backends whenever the "
      "request looks like a task/procedure rather than a fact lookup.\n"
      "2. Which model should handle this request, chosen ONLY from this "
      "list: [", ModelList/binary, "].\n"
      "3. Whether this turn is worth remembering for later (\"persist\"): "
      "true for facts, decisions, preferences, or completed "
      "tasks/procedures worth recalling next time; false for one-off or "
      "purely transactional questions.\n"
      "4. If persist is true, which backend to WRITE the outcome to "
      "(\"write_backend\"): mem0, graphiti, letta, task_memory, or none. "
      "NEVER choose lightrag or codebase here — both are read-only. "
      "Prefer \"task_memory\" whenever this turn involved solving,  "
      "implementing, or debugging something — write_backend does not "
      "have to match the read backend from step 1.\n"
      "Respond with ONLY a JSON object, no other text: "
      "{\"memory_backend\": \"...\", \"model\": \"...\", \"persist\": true|false, "
      "\"write_backend\": \"...\"}">>.

%% Anthropic-style Messages API response: content is a list of blocks,
%% typically [{"type": "text", "text": "..."}]. Falls back to treating
%% content as a plain string if a different upstream ever returns that.
extract_response_text(#{<<"content">> := Content}) when is_list(Content) ->
    pearl_messages:flatten_text_blocks(Content);
extract_response_text(#{<<"content">> := Content}) when is_binary(Content) ->
    Content;
%% OpenAI chat-completions shape puts the text at
%% choices[0].message.content with no top-level "content" key at all.
%% Without this clause every BUFFERED (non-streaming) request arriving on
%% /v1/chat/completions extracted <<>>, and maybe_persist_text/5 then
%% silently dropped the write — the turn was never remembered. The
%% streaming path never hit this because it reconstructs its own
%% FullText from the relayed bytes instead of parsing a response map.
extract_response_text(#{<<"choices">> := [#{<<"message">> := Msg} | _]}) when is_map(Msg) ->
    extract_response_text(Msg);
extract_response_text(_) ->
    <<>>.

parse_classifier_json(Text) ->
    %% The classifier model might wrap its JSON in prose or code fences
    %% despite instructions — extract the outermost {...} span rather
    %% than assuming Text is pure JSON.
    case extract_json_object(Text) of
        {ok, JsonBin} ->
            try
                {ok, jiffy:decode(JsonBin, [return_maps])}
            catch
                _:_ -> {error, {unparseable_classifier_output, Text}}
            end;
        error ->
            {error, {no_json_found, Text}}
    end.

extract_json_object(Text) ->
    case binary:match(Text, <<"{">>) of
        {Start, _} ->
            case binary:matches(Text, <<"}">>) of
                [] -> error;
                Matches ->
                    {End, _} = lists:last(Matches),
                    if End >= Start -> {ok, binary:part(Text, Start, End - Start + 1)};
                       true -> error
                    end
            end;
        nomatch ->
            error
    end.

%% normalize_decision/3 — the extra ModelNames argument (vs. the
%% previous /2 arity) is the hallucination check this was missing: the
%% classifier prompt says "choose ONLY from this list," but nothing
%% verified the returned model actually WAS in that list. A
%% hallucinating classifier degraded silently before this — vllm_proxy
%% would just fall back to its own default for an unrecognized name, but
%% pearl had no visibility into how often that was happening. Now it's
%% checked, logged, and counted.
normalize_decision(Decision, DefaultModel, ModelNames) ->
    BackendBin = maps:get(<<"memory_backend">>, Decision, <<"none">>),
    Backend = case BackendBin of
        <<"mem0">>        -> mem0;
        <<"graphiti">>    -> graphiti;
        <<"letta">>       -> letta;
        <<"lightrag">>    -> lightrag;
        <<"codebase">>    -> codebase;
        <<"task_memory">> -> task_memory;
        _                 -> none
    end,
    RawModel = maps:get(<<"model">>, Decision, DefaultModel),
    %% Valid if it's genuinely in the advertised list, OR it's the
    %% configured default (trusted by definition — it's an operator
    %% setting, not something the classifier could hallucinate), OR the
    %% list is empty (pearl_targets hasn't successfully polled yet —
    %% nothing meaningful to validate against, so don't flag every
    %% classification as hallucinated just because of a startup race).
    Model = case RawModel =:= DefaultModel
             orelse ModelNames =:= []
             orelse lists:member(RawModel, ModelNames) of
        true ->
            RawModel;
        false ->
            pearl_stats:increment(classifier_hallucinated_model),
            logger:warning("pearl_classifier: classifier returned model=~p, which is "
                           "not in the advertised target list ~p — using default_model "
                           "(~s) instead. If this happens often, the classifier prompt "
                           "or model may need tuning.",
                           [RawModel, ModelNames, DefaultModel]),
            DefaultModel
    end,
    Persist = maps:get(<<"persist">>, Decision, false) =:= true,
    WriteBackend = normalize_write_backend(maps:get(<<"write_backend">>, Decision, <<"none">>)),
    #{memory_backend => Backend, model => Model,
      persist => Persist, write_backend => WriteBackend}.

%% normalize_route_spec/3 — the embedding path's counterpart to
%% normalize_decision/3 above. semantic_routes entries come from
%% sys.config (an operator, not a model that can hallucinate), but the
%% SAME defensive checks still apply: model must be advertised (or the
%% configured default, or targets list not yet populated), and
%% write_backend must actually be writable — protects against an
%% operator typo or a route left pointing at a model_registry name that
%% was since removed, degrading to a safe default instead of silently
%% misrouting every request matching that route.
normalize_route_spec(RouteSpec, DefaultModel, ModelNames) ->
    RawModel = maps:get(model, RouteSpec, DefaultModel),
    Model = case RawModel =:= DefaultModel
             orelse ModelNames =:= []
             orelse lists:member(RawModel, ModelNames) of
        true ->
            RawModel;
        false ->
            pearl_stats:increment(classifier_hallucinated_model),
            logger:warning("pearl_classifier: semantic route ~p configured model=~p, which "
                           "is not in the advertised target list ~p — using default_model "
                           "(~s) instead. Check semantic_routes against vllm_proxy's "
                           "model_registry.",
                           [maps:get(name, RouteSpec, unknown), RawModel, ModelNames, DefaultModel]),
            DefaultModel
    end,
    Backend = valid_memory_backend(maps:get(memory_backend, RouteSpec, none)),
    Persist = maps:get(persist, RouteSpec, false) =:= true,
    WriteBackend = valid_write_backend(maps:get(write_backend, RouteSpec, none)),
    %% Stores read alongside memory_backend, e.g. claude_code's codebase.
    AlsoRead = [B || B0 <- maps:get(also_read, RouteSpec, []),
                     B <- [valid_memory_backend(B0)], B =/= none, B =/= Backend],
    #{memory_backend => Backend, model => Model,
      persist => Persist, write_backend => WriteBackend, also_read => AlsoRead}.

valid_memory_backend(B) when B =:= mem0; B =:= graphiti; B =:= letta;
                              B =:= lightrag; B =:= codebase; B =:= task_memory;
                              B =:= none ->
    B;
valid_memory_backend(Other) ->
    logger:warning("pearl_classifier: semantic route configured memory_backend=~p, which is "
                   "not a recognized backend — downgrading to none", [Other]),
    none.

valid_write_backend(B) when B =:= mem0; B =:= graphiti; B =:= letta;
                             B =:= task_memory; B =:= none ->
    B;
valid_write_backend(lightrag) ->
    logger:warning("pearl_classifier: semantic route configured write_backend=lightrag "
                   "(read-only) — downgrading to none"),
    none;
valid_write_backend(codebase) ->
    logger:warning("pearl_classifier: semantic route configured write_backend=codebase "
                   "(read-only) — downgrading to none"),
    none;
valid_write_backend(Other) ->
    logger:warning("pearl_classifier: semantic route configured write_backend=~p, which is "
                   "not a recognized backend — downgrading to none", [Other]),
    none.

%% Only mem0/graphiti/letta can actually be written to — lightrag and
%% codebase are read-only (see routing_manager's
%% {error, lightrag_not_support_add} / {error, codebase_memory_read_only}
%% on the hybrid_memory_proxy side). Downgrade anything else to `none`
%% defensively rather than trusting the classifier model got this right
%% — a misbehaving or fine-tuned-differently classifier could still emit
%% "lightrag" here despite the prompt saying not to.
normalize_write_backend(<<"mem0">>)        -> mem0;
normalize_write_backend(<<"graphiti">>)    -> graphiti;
normalize_write_backend(<<"letta">>)       -> letta;
normalize_write_backend(<<"task_memory">>) -> task_memory;
normalize_write_backend(<<"lightrag">>) ->
    logger:warning("pearl_classifier: classifier chose write_backend=lightrag "
                   "(read-only) — downgrading to none"),
    none;
normalize_write_backend(<<"codebase">>) ->
    logger:warning("pearl_classifier: classifier chose write_backend=codebase "
                   "(read-only) — downgrading to none"),
    none;
normalize_write_backend(_) -> none.
