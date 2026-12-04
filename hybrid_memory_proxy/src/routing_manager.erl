%% routing_manager.erl
%% Single point for memory access routing to Letta, LightRAG, Mem0, and Graphiti
-module(routing_manager).
-behaviour(gen_server).

-export([start_link/0, stop/0]).
-export([add_memory/2, add_memory/3, search_memory/2, search_memory/3,
         hybrid_search/2, letta_add_memory/2, letta_search_memory/2]).
%% BUG FIX: add_memory/3 and search_memory/3 were called by
%% routing_manager_tests.erl (e.g. add_memory(UserId, Messages, letta))
%% but were never exported — those calls would have failed with `undef`
%% the moment the test suite's semicolon bug (fixed separately) let them
%% actually run.
-export([lightrag_query/1, codebase_search/1, reload_config/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-record(state, {
    mem0_url = "http://localhost:8001" :: string(),
    falkordb_host = "localhost" :: string(),
    falkordb_port = 6380 :: integer(),
    mqtt_host = "localhost" :: string(),
    mqtt_port = 1884 :: integer(),
    lightrag_url = "http://localhost:9621" :: string(),
    letta_url = "http://localhost:8734" :: string(),
    graphiti_url = "http://localhost:8003" :: string(),
    %% codebase-memory-mcp's embedded HTTP UI server — NOT the stdio MCP
    %% transport. That server proxies POST /rpc to a dedicated READ-ONLY
    %% cbm_mcp_server_t instance (separate SQLite connection from the
    %% main indexing process), so this integration is search/query only —
    %% there is no equivalent "add_memory" for codebase memory the way
    %% mem0/letta/graphiti have one. Indexing happens out-of-band via
    %% codebase-memory-mcp's own watcher, not via anything this proxy
    %% writes to it.
    codebase_memory_url = "http://localhost:7777" :: string()
}).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

stop() ->
    gen_server:stop(?MODULE).

%% External API
add_memory(UserId, Messages) ->
    add_memory(UserId, Messages, default).

add_memory(UserId, Messages, Backend) ->
    gen_server:call(?MODULE, {add_memory, UserId, Messages, Backend}).

search_memory(UserId, Query) ->
    search_memory(UserId, Query, default).

search_memory(UserId, Query, Backend) ->
    gen_server:call(?MODULE, {search_memory, UserId, Query, Backend}).

hybrid_search(UserId, Query) ->
    gen_server:call(?MODULE, {hybrid_search, UserId, Query}).

letta_add_memory(UserId, Messages) ->
    gen_server:call(?MODULE, {letta_add_memory, UserId, Messages}).

letta_search_memory(UserId, Query) ->
    gen_server:call(?MODULE, {letta_search_memory, UserId, Query}).

%% reload_config/0 — Re-read backend URLs from application:get_env with zero downtime
reload_config() ->
    gen_server:call(?MODULE, reload_config).

%% split_task_messages(Messages) -> {TaskText, ApproachText}
%%   Messages is the normalized [{"role":..,"content":..}, ...] list.
%%   Joins all user-role content as the task description, all
%%   assistant-role content as the approach/outcome. Falls back to
%%   treating the whole thing as task text with an empty approach if no
%%   role information is present (defensive — shouldn't happen given
%%   normalize_messages/1 on the HTTP side, but this function shouldn't
%%   crash on a caller that bypasses that normalization).
split_task_messages(Messages) when is_list(Messages) ->
    UserTexts = [maps:get(<<"content">>, M, <<>>) || M <- Messages,
                 is_map(M), maps:get(<<"role">>, M, <<>>) =:= <<"user">>],
    AssistantTexts = [maps:get(<<"content">>, M, <<>>) || M <- Messages,
                       is_map(M), maps:get(<<"role">>, M, <<>>) =:= <<"assistant">>],
    TaskText = iolist_to_binary(lists:join(<<"\n">>, UserTexts)),
    ApproachText = iolist_to_binary(lists:join(<<"\n">>, AssistantTexts)),
    {TaskText, ApproachText};
split_task_messages(Other) ->
    {iolist_to_binary(io_lib:format("~p", [Other])), <<>>}.

lightrag_query(Query) ->
    gen_server:call(?MODULE, {lightrag_query, Query}).

%% codebase_search(Query) -> {ok, map()} | {error, Reason}
%%   Calls codebase-memory-mcp's search_code tool via its embedded HTTP
%%   /rpc endpoint (JSON-RPC 2.0, tools/call). Read-only — see the
%%   codebase_memory_url field comment on #state{} for why there's no
%%   corresponding add/write function.
codebase_search(Query) ->
    gen_server:call(?MODULE, {codebase_search, Query}).

%% Internal operations
add_memory_internal(UserId, Messages, default, State) ->
    {ok, _} = mem0_add_memory(UserId, Messages, State),
    {ok, _} = graphiti_add_memory(UserId, Messages, State),
    {ok, #{<<"status">> => <<"dual_write_success">>}};

add_memory_internal(UserId, Messages, letta, State) ->
    letta_add_memory(UserId, Messages, State);

add_memory_internal(_UserId, _Messages, lightrag, _State) ->
    {error, lightrag_not_support_add};

%% codebase-memory-mcp is reachable here only via its read-only HTTP /rpc
%% endpoint (see #state.codebase_memory_url comment) — indexing happens
%% via its own watcher, not via writes from this proxy.
add_memory_internal(_UserId, _Messages, codebase, _State) ->
    {error, codebase_memory_read_only};

%% task_memory is the cross-session/cross-project "how was this solved
%% before" store (see task_memory_store.erl). Messages here is the
%% normalized [{"role":"user"|"assistant","content":...}, ...] list (per
%% normalize_messages/1 on the HTTP side) — extract the task description
%% from the user-role message(s) and the approach/outcome from the
%% assistant-role message(s).
add_memory_internal(UserId, Messages, task_memory, _State) ->
    {TaskText, ApproachText} = split_task_messages(Messages),
    task_memory_store:add(UserId, TaskText, ApproachText);

add_memory_internal(UserId, Messages, mem0, State) ->
    mem0_add_memory(UserId, Messages, State);

add_memory_internal(UserId, Messages, graphiti, State) ->
    graphiti_add_memory(UserId, Messages, State).

search_memory_internal(UserId, Query, default, State) ->
    Mem0 = mem0_search(UserId, Query, State),
    Graphiti = graphiti_search(UserId, Query, State),
    %% Unwrap before these reach the response map: jsx:encode/1 cannot
    %% encode a raw Erlang tuple, so passing {ok, R} / {error, _} through
    %% as-is crashed the encoder and made every default-backend search a
    %% 500 with an empty body — which is the path pearl_memory_client
    %% takes for both mem0 and graphiti (it sends no "backend" field).
    %% Same unwrapping hybrid_search already does.
    {ok, #{
        <<"mem0">> => case Mem0 of {ok, R0} -> R0; _ -> [] end,
        <<"graphiti">> => case Graphiti of {ok, R1} -> R1; _ -> [] end
    }};

search_memory_internal(UserId, Query, letta, State) ->
    letta_search_memory(UserId, Query, State);

%% Scoped to the caller, like codebase above. It was not: the UserId was
%% discarded here and the store recorded no owner, so one project's
%% documents answered every other project's questions: one project's
%% specification was reachable from another's requests and from FVLLMP's
%% own. Both halves are fixed — lightrag-backend keeps an owner and filters
%% on it, and the caller is passed through here.
search_memory_internal(UserId, Query, lightrag, State) ->
    lightrag_search(UserId, Query, State);

search_memory_internal(UserId, Query, codebase, State) ->
    %% Scoped to the caller's project: codebase-memory returns only the
    %% code of the project with this key, and nothing for projects it does
    %% not index.
    codebase_search(UserId, Query, State);

%% Deliberately NOT scoped to UserId by default — see
%% task_memory_store:search/2's doc comment on why cross-project recall
%% is the whole point of this backend, not an accident. The exception is
%% task_memory_isolated_projects: tenants from outside this stack whose
%% records must never reach anyone else's context, and who must not see
%% ours. They search only their own records; every other search skips
%% theirs.
search_memory_internal(UserId, Query, task_memory, _State) ->
    Isolated = [iolist_to_binary(P) || P <- application:get_env(hybrid_memory_proxy,
                                                                task_memory_isolated_projects, [])],
    Opts = case lists:member(UserId, Isolated) of
        true  -> #{project_key => UserId};
        false -> #{exclude_projects => Isolated}
    end,
    Results = task_memory_store:search(Query, Opts),
    {ok, #{<<"results">> => Results}};

search_memory_internal(UserId, Query, mem0, State) ->
    mem0_search(UserId, Query, State);

search_memory_internal(UserId, Query, graphiti, State) ->
    graphiti_search(UserId, Query, State).

%% init/1
init([]) ->
    %% BUG FIX: this previously ignored sys.config entirely and always used
    %% the hardcoded #state{} defaults above, which also didn't match the
    %% values sys.config actually specified (e.g. mem0_port=8888 in config
    %% vs a hardcoded mem0_url of localhost:8001 here) — two disconnected
    %% sources of truth. Now genuinely reads application:get_env/2 for
    %% each backend, falling back to the same defaults as before if unset.
    State = build_state_from_env(),
    io:format("Routing Manager started (mem0=~s, lightrag=~s, letta=~s, graphiti=~s, codebase=~s)~n",
              [State#state.mem0_url, State#state.lightrag_url, State#state.letta_url,
               State#state.graphiti_url, State#state.codebase_memory_url]),
    {ok, State}.

%% build_state_from_env/0 — Extract backend URLs and config from application:get_env/2
%% Called from both init/1 (startup) and reload_config/0 (runtime reload).
build_state_from_env() ->
    #state{
        mem0_url      = get_url_env(mem0_host, mem0_port, "http://localhost:8001"),
        falkordb_host = application:get_env(hybrid_memory_proxy, falkordb_host, "localhost"),
        falkordb_port = application:get_env(hybrid_memory_proxy, falkordb_port, 6380),
        mqtt_host     = application:get_env(hybrid_memory_proxy, mqtt_host, "localhost"),
        mqtt_port     = application:get_env(hybrid_memory_proxy, mqtt_port, 1884),
        lightrag_url  = application:get_env(hybrid_memory_proxy, lightrag_url, "http://localhost:9621"),
        letta_url     = application:get_env(hybrid_memory_proxy, letta_url, "http://localhost:8734"),
        graphiti_url  = application:get_env(hybrid_memory_proxy, graphiti_url, "http://localhost:8003"),
        codebase_memory_url = application:get_env(hybrid_memory_proxy, codebase_memory_url,
                                                   "http://localhost:7777")
    }.

%% application:get_env/3 already handles the {ok, V} | undefined -> Default
%% cases; this wraps it since get_env/3 returns the raw value, not {ok, V}.
get_url_env(HostKey, PortKey, Fallback) ->
    case {application:get_env(hybrid_memory_proxy, HostKey), application:get_env(hybrid_memory_proxy, PortKey)} of
        {{ok, Host}, {ok, Port}} -> "http://" ++ to_list(Host) ++ ":" ++ integer_to_list(Port);
        _ -> Fallback
    end.

to_list(V) when is_list(V) -> V;
to_list(V) when is_binary(V) -> binary_to_list(V);
to_list(V) when is_atom(V) -> atom_to_list(V).

%% handle_call/3
handle_call({add_memory, UserId, Messages, Backend}, _From, State) ->
    Result = add_memory_internal(UserId, Messages, Backend, State),
    {reply, Result, State};

handle_call({search_memory, UserId, Query, Backend}, _From, State) ->
    Result = search_memory_internal(UserId, Query, Backend, State),
    {reply, Result, State};

handle_call({hybrid_search, UserId, Query}, _From, State) ->
    Mem0Result = mem0_search(UserId, Query, State),
    GraphitiResult = graphiti_search(UserId, Query, State),
    LettaResult = letta_search_memory(UserId, Query, State),
    LightRAGResult = lightrag_search(UserId, Query, State),
    
    Combined = #{
        <<"mem0">> => case Mem0Result of {ok, R} -> R; _ -> [] end,
        <<"graphiti">> => case GraphitiResult of {ok, R} -> R; _ -> [] end,
        <<"letta">> => case LettaResult of {ok, R} -> R; _ -> [] end,
        <<"lightrag">> => case LightRAGResult of {ok, R} -> R; _ -> [] end
    },
    {reply, {ok, Combined}, State};

handle_call({letta_add_memory, UserId, Messages}, _From, State) ->
    Result = letta_add_memory(UserId, Messages, State),
    {reply, Result, State};

handle_call({letta_search_memory, UserId, Query}, _From, State) ->
    Result = letta_search_memory(UserId, Query, State),
    {reply, Result, State};

handle_call({lightrag_query, Query}, _From, State) ->
    Result = lightrag_query(Query, State),
    {reply, Result, State};

handle_call({codebase_search, Query}, _From, State) ->
    Result = codebase_search(undefined, Query, State),
    {reply, Result, State};

handle_call(reload_config, _From, _OldState) ->
    NewState = build_state_from_env(),
    io:format("Routing Manager reloaded config (mem0=~s, lightrag=~s, letta=~s, graphiti=~s, codebase=~s)~n",
              [NewState#state.mem0_url, NewState#state.lightrag_url, NewState#state.letta_url,
               NewState#state.graphiti_url, NewState#state.codebase_memory_url]),
    {reply, {ok, <<"config_reloaded">>}, NewState};

handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

%% handle_cast/2
handle_cast(_Msg, State) ->
    {noreply, State}.

%% handle_info/2
handle_info(_Info, State) ->
    {noreply, State}.

%% terminate/2
terminate(_Reason, _State) ->
    io:format("Routing Manager stopped~n"),
    ok.

%% code_change/3
code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% Internal functions
%% mem0 is now a real per-user semantic store (sqlite + embeddings via
%% vllm_proxy) rather than the original stub, which had exactly one route
%% that accepted anything and returned a fixed {"result":"memory stored"}
%% while storing nothing. Add and search are genuinely separate operations
%% now and get their own endpoints; the old single /api/memory route is
%% still served on the mem0 side, dispatching on payload shape, so an
%% out-of-date caller degrades rather than 404s.
%%
%% Search deliberately returns its matches under "context", not "results":
%% pearl_memory_client:extract_text/1 treats a "results" list as
%% task_memory's own {task_text, approach_text} record shape and silently
%% drops anything else, so recall under that key would never reach the
%% model. "context" is a first-class key in that same function.
mem0_add_memory(UserId, Messages, State) ->
    Endpoint = State#state.mem0_url ++ "/api/memory/add",
    Body = jsx:encode(#{<<"messages">> => Messages, <<"user_id">> => UserId}),
    case http_request(post, Endpoint, Body) of
        {ok, Response} -> {ok, Response};
        {error, Error} -> {error, Error}
    end.

mem0_search(UserId, Query, State) ->
    Endpoint = State#state.mem0_url ++ "/api/memory/search",
    Body = jsx:encode(#{<<"query">> => Query, <<"user_id">> => UserId}),
    case http_request(post, Endpoint, Body) of
        {ok, Response} -> {ok, Response};
        {error, Error} -> {error, Error}
    end.

%% graphiti-backend's stub exposes POST /api/query(query: str) — a bare
%% (non-Pydantic) str parameter, which FastAPI sources from the URL
%% query string, not the JSON body. Confirmed necessary via automated
%% test: the previous /memory/add JSON-body approach 404'd (wrong path)
%% AND would have still failed on request shape even with the right
%% path, since this stub never reads a body at all. The stub ignores
%% the actual query content regardless (always returns a fixed
%% {"result": "query executed"}) — this fix only makes the round-trip
%% itself reachable, not real storage.
%% graphiti is now a real entity/relationship graph over FalkorDB rather
%% than the stub whose one route returned {"result":"query executed"}.
%% Writes go to a proper JSON endpoint that extracts triples; the old
%% approach URL-encoded the whole message array into ?query= and, like
%% letta's, had nowhere to carry UserId. Search still uses ?query= — that
%% side of graphiti's contract is unchanged, so it needs no edit here.
graphiti_add_memory(UserId, Messages, State) ->
    Endpoint = State#state.graphiti_url ++ "/api/memory/add",
    Body = jsx:encode(#{<<"messages">> => Messages, <<"user_id">> => UserId}),
    case http_request(post, Endpoint, Body) of
        {ok, Response} -> {ok, Response};
        {error, Error} -> {error, Error}
    end.

%% _UserId is genuinely unused here, unlike the letta/graphiti write paths
%% where the same warning meant memory was silently going unscoped: the
%% graph is shared knowledge about how entities relate, not per-user
%% recall, so a lookup is not scoped to a caller. Named with the underscore
%% so this reads as deliberate rather than as a third instance of that bug.
graphiti_search(_UserId, Query, State) ->
    Endpoint = State#state.graphiti_url ++ "/api/query?query=" ++ url_quote(Query),
    case http_request(post, Endpoint, <<>>) of
        {ok, Response} -> {ok, Response};
        {error, Error} -> {error, Error}
    end.

%% letta-backend's stub exposes POST /api/chat(message: str) — same
%% bare-str-means-query-parameter rule as graphiti above. Confirmed via
%% automated test: /v1/messages 404'd (wrong path entirely — that path
%% doesn't exist on this stub at all).
%% letta is now a real episodic store (sqlite + embeddings via vllm_proxy)
%% rather than the original stub, whose single POST /api/chat?message=<str>
%% route stored nothing. That route took its payload as a QUERY PARAMETER,
%% so this function used to URL-encode an entire JSON message array into
%% the URL — and had nowhere to put UserId, which is why it was accepted
%% and then silently discarded (the compiler's "UserId is unused" warning
%% here was pointing straight at unscoped memory: every user's history
%% landed in one undifferentiated pile). Add and search are now separate
%% JSON endpoints that actually carry the user.
letta_add_memory(UserId, Messages, State) ->
    Endpoint = State#state.letta_url ++ "/api/memory/add",
    Body = jsx:encode(#{<<"messages">> => Messages, <<"user_id">> => UserId}),
    case http_request(post, Endpoint, Body) of
        {ok, Response} -> {ok, Response};
        {error, Error} -> {error, Error}
    end.

letta_search_memory(UserId, Query, State) ->
    Endpoint = State#state.letta_url ++ "/api/memory/search",
    Body = jsx:encode(#{<<"query">> => Query, <<"user_id">> => UserId}),
    case http_request(post, Endpoint, Body) of
        {ok, Response} -> {ok, Response};
        {error, Error} -> {error, Error}
    end.

lightrag_query(Query, State) ->
    lightrag_query(<<>>, Query, State).

lightrag_query(Owner, Query, State) ->
    %% lightrag-backend's stub exposes POST /api/query(q: str) — note
    %% the parameter name is "q", not "query" (differs from graphiti's
    %% own /api/query, which uses "query") — confirmed from the actual
    %% stub source, not assumed by naming convention.
    %% The owner travels in the body: the query string carries q for the
    %% older callers, and a body field is what lightrag-backend reads to
    %% decide what this caller may see. An empty owner means "everything",
    %% which is what maintenance and the older callers still expect.
    Endpoint = State#state.lightrag_url ++ "/api/query?q=" ++ url_quote(Query),
    Body = jsx:encode(#{<<"query">> => to_bin(Query), <<"owner">> => to_bin(Owner)}),
    case http_request(post, Endpoint, Body) of
        {ok, #{<<"response">> := Response, <<"references">> := References}} ->
            {ok, #{<<"response">> => Response, <<"references">> => References}};
        {ok, Response} -> {ok, Response};
        {error, Error} -> {error, Error}
    end.

lightrag_search(UserId, Query, State) ->
    lightrag_query(UserId, Query, State).

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L)   -> iolist_to_binary(L);
to_bin(Other)               -> iolist_to_binary(io_lib:format("~p", [Other])).

%% url_quote/1 — normalizes uri_string:quote/1's output (iodata: could
%% be a binary or a list depending on OTP version/input type) to a
%% plain list, since Erlang's `++` requires a list on both sides and
%% Endpoint above is built as a string. Accepts either a binary or a
%% list as input for the same reason.
url_quote(Data) ->
    binary_to_list(iolist_to_binary(uri_string:quote(Data))).

%% codebase_search(ProjectKey, Query, State) -> {ok, map()} | {error, Reason}
%%
%% codebase_memory_url points at this stack's own codebase-memory service
%% (compose), which speaks the same /rpc tool interface described below and
%% indexes per project; ProjectKey (pearl's key, sent as user_id) scopes the
%% search to that project. undefined searches every indexed project.
%%
%% codebase-memory-mcp's PRIMARY interface is stdio JSON-RPC (what Claude
%% Code/Desktop use directly) — this proxy does NOT speak that. Instead
%% it targets a second, easier-to-reach transport the same project
%% exposes: an embedded HTTP server (built for its own graph-visualization
%% UI) that has a `POST /rpc` route reusing the IDENTICAL tool-calling
%% logic as the stdio path, just over plain HTTP with a JSON-RPC 2.0
%% envelope instead of a stdio pipe. That route is backed by a dedicated
%% READ-ONLY SQLite connection (see cbm's http_server.h), which is exactly
%% why there's no codebase "add_memory" — only search.
%%
%% Uses the "search_code" tool, which is the closest match to a generic
%% text-query memory search (as opposed to "search_graph"/"query_graph",
%% which expect a Cypher-like query language — see src/cypher/ in
%% codebase-memory-mcp — or "get_code_snippet"/"get_architecture", which
%% expect a specific symbol/file rather than a free-text query). If pearl
%% ever needs the graph-query tools specifically, add a sibling function
%% here rather than overloading this one — the argument shapes differ.
codebase_search(ProjectKey, Query, State) ->
    Args = case ProjectKey of
        Key when is_binary(Key), Key =/= <<>> ->
            #{<<"query">> => Query, <<"project_key">> => Key};
        _ ->
            #{<<"query">> => Query}
    end,
    Endpoint = State#state.codebase_memory_url ++ "/rpc",
    RpcBody = jsx:encode(#{
        <<"jsonrpc">> => <<"2.0">>,
        <<"id">>      => 1,
        <<"method">>  => <<"tools/call">>,
        <<"params">>  => #{
            <<"name">>      => <<"search_code">>,
            <<"arguments">> => Args
        }
    }),
    case http_request(post, Endpoint, RpcBody) of
        {ok, Decoded} when is_map(Decoded) ->
            extract_rpc_result(Decoded);
        {ok, Other} ->
            {error, {unexpected_response, Other}};
        {error, Error} ->
            {error, Error}
    end.

%% JSON-RPC 2.0 envelope is {"jsonrpc":"2.0","id":...,"result":{...}} on
%% success or {"jsonrpc":"2.0","id":...,"error":{"code":...,"message":...}}
%% on failure. The tool result itself (on success) is MCP's standard
%% {"content":[{"type":"text","text":"..."}], "structuredContent": {...}}
%% shape — surface structuredContent when present (easier for a caller to
%% consume than re-parsing the text block), falling back to the raw text.
extract_rpc_result(#{<<"error">> := Err}) ->
    {error, {codebase_memory_rpc_error, Err}};
extract_rpc_result(#{<<"result">> := #{<<"structuredContent">> := Structured}}) ->
    {ok, Structured};
extract_rpc_result(#{<<"result">> := #{<<"content">> := Content}}) when is_list(Content) ->
    Texts = [T || #{<<"type">> := <<"text">>, <<"text">> := T} <- Content],
    {ok, #{<<"text">> => iolist_to_binary(lists:join(<<"\n">>, Texts))}};
extract_rpc_result(#{<<"result">> := Result}) ->
    {ok, Result};
extract_rpc_result(Other) ->
    {error, {unrecognized_rpc_response, Other}}.

http_request(Method, Url, Body) when Method =:= post; Method =:= get ->
    inets:start(),
    ssl:start(),
    %% {body_format, binary} is required here — without it httpc returns
    %% the response body as a plain Erlang string (list of integers),
    %% and jsx:decode/1 requires a binary. Feeding it a list crashes
    %% inside jsx_decoder's internals with a bare badarg, which (being
    %% uncaught, see below) took down this entire shared gen_server —
    %% every memory backend routed through here, not just whichever one
    %% triggered it — on EVERY call to this function, regardless of
    %% response content or status code. Confirmed in production: this
    %% crashed on every single codebase_search/2 call once real traffic
    %% started exercising that path for the first time.
    case httpc:request(Method, {Url, [], "application/json", Body}, [],
                        [{body_format, binary}]) of
        {ok, {{_, Code, _}, _RespHeaders, BodyText}} when Code >= 200, Code < 300 ->
            safe_decode(BodyText);
        {ok, {{_, Code, _}, _RespHeaders, BodyText}} ->
            {error, {http_status, Code, BodyText}};
        {error, Reason} ->
            {error, Reason}
    end.

%% safe_decode/1 — jsx:decode/1 can still raise on genuinely malformed
%% JSON (truncated body, wrong content-type serving HTML, etc.) even
%% with the body_format fix above; that's a real possibility whenever
%% the response comes from an external backend this code doesn't
%% control, not something to let crash the shared gen_server either.
safe_decode(BodyText) ->
    try jsx:decode(BodyText) of
        Decoded when is_map(Decoded) -> {ok, Decoded};
        _ -> {ok, BodyText}
    catch
        _:_ -> {error, {invalid_json, BodyText}}
    end.
