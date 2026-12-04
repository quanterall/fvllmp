%%% hybrid_memory_proxy_http — Cowboy 2.x HTTP API for the memory router.
%%%
%%% BUG FIX (was completely non-functional): the previous version mixed
%%% Cowboy 1.x (-behaviour(cowboy_http_handler), init/2 + handle/2) with
%%% Cowboy 2.x (cowboy_router:compile/1, cowboy:start_clear/3). In Cowboy
%%% 2.x, returning {ok, Req, State} from init/2 tells the framework the
%%% response is already complete — handle/2 is never called. It also used
%%% cowboy_req:body/1, which doesn't exist in Cowboy 2.x (it's
%%% read_body/1). Net effect: every request got whatever bare {ok, Req,
%%% State} did (effectively an empty 200), and /memory/search,
%%% /hybrid/search were stubs returning "not_implemented" even though
%%% routing_manager already has working search_memory/2 and
%%% hybrid_search/2. This rewrite uses the real Cowboy 2.x request
%%% lifecycle (everything happens inside init/2) and wires every endpoint
%%% to the routing_manager functions that actually exist.
%%%
%%% Endpoints:
%%%   GET  /              — service info
%%%   GET  /health        — liveness
%%%   POST /admin/reload  — re-read backend URLs from application:get_env (zero downtime)
%%%   POST /memory/add           — dual-write mem0 + graphiti (or ?backend=)
%%%   POST /memory/search        — search mem0/graphiti (or ?backend=)
%%%   POST /hybrid/search        — combined mem0 + graphiti search
%%%   POST /memory/letta/add     — letta-specific add
%%%   POST /memory/letta/search  — letta-specific search
%%%   POST /memory/lightrag/query — lightrag-specific query
-module(hybrid_memory_proxy_http).

-export([start/0, stop/0]).
-export([init/2]).

start() ->
    inets:start(),
    ssl:start(),
    Port = application:get_env(hybrid_memory_proxy, http_port, 9000),
    Dispatch = cowboy_router:compile(dispatch_routes()),
    case cowboy:start_clear(hybrid_memory_proxy_http_listener,
                             [{port, Port}],
                             #{env => #{dispatch => Dispatch}}) of
        {ok, _} ->
            io:format("HTTP server started on port ~p~n", [Port]),
            ok;
        {error, Reason} ->
            io:format("Failed to start HTTP server: ~p~n", [Reason]),
            {error, Reason}
    end.

stop() ->
    cowboy:stop_listener(hybrid_memory_proxy_http_listener).

dispatch_routes() ->
    [{'_', [
        {"/",                      ?MODULE, index},
        {"/health",                ?MODULE, health},
        {"/admin/reload",          ?MODULE, admin_reload},
        {"/memory/add",            ?MODULE, memory_add},
        {"/memory/search",         ?MODULE, memory_search},
        {"/hybrid/search",         ?MODULE, hybrid_search},
        {"/memory/letta/add",      ?MODULE, letta_add},
        {"/memory/letta/search",   ?MODULE, letta_search},
        {"/memory/lightrag/query", ?MODULE, lightrag_query},
        {"/memory/task_memory/projects", ?MODULE, task_memory_projects},
        {"/memory/task_memory/list",     ?MODULE, task_memory_list},
        {"/memory/task_memory/delete",   ?MODULE, task_memory_delete}
    ]}].

%% ── Cowboy 2.x entry point ───────────────────────────────────────────────────
%% Everything happens here — Cowboy 2.x never calls a separate handle/2.
init(Req0, Route) ->
    Method = cowboy_req:method(Req0),
    Req = case Route of
        index          -> reply_json(200, #{<<"service">> => <<"hybrid_memory_proxy">>,
                                             <<"status">> => <<"running">>,
                                             <<"version">> => <<"0.1.0">>}, Req0);
        health         -> handle_health(Req0);
        admin_reload   -> handle_admin_reload(Method, Req0);
        memory_add     -> handle_memory_add(Method, Req0);
        memory_search  -> handle_memory_search(Method, Req0);
        hybrid_search  -> handle_hybrid_search(Method, Req0);
        letta_add      -> handle_letta_add(Method, Req0);
        letta_search   -> handle_letta_search(Method, Req0);
        lightrag_query -> handle_lightrag_query(Method, Req0);
        task_memory_projects -> handle_task_memory_projects(Method, Req0);
        task_memory_list -> handle_task_memory_list(Method, Req0);
        task_memory_delete -> handle_task_memory_delete(Method, Req0)
    end,
    {ok, Req, Route}.

%% ── POST /memory/task_memory/delete ──────────────────────────────────────────
%% Body: {"project_key": "..."}. Deletes every record of that project; how
%% the agent simulation removes its own test data.
handle_task_memory_delete(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case safe_decode(Body) of
        {ok, #{<<"project_key">> := Key}} when is_binary(Key), byte_size(Key) > 0 ->
            {ok, N} = task_memory_store:delete_project(Key),
            reply_json(200, #{<<"deleted">> => N, <<"project_key">> => Key}, Req1);
        _ ->
            reply_json(400, #{<<"error">> => <<"expected {project_key}">>}, Req1)
    end;
handle_task_memory_delete(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% ── GET /memory/task_memory/list?limit=N ─────────────────────────────────────
%% Newest records first (at most 500), for the dashboard's "Show All".
%% Projects on task_memory_isolated_projects are left out: their records
%% are not shown to anyone else, here either.
handle_task_memory_list(<<"GET">>, Req) ->
    #{limit := L} = cowboy_req:match_qs([{limit, [], <<"50">>}], Req),
    Limit = try min(max(binary_to_integer(L), 1), 500) catch _:_ -> 50 end,
    Isolated = [iolist_to_binary(P) || P <- application:get_env(hybrid_memory_proxy,
                                                                task_memory_isolated_projects, [])],
    reply_json(200, #{<<"results">> => task_memory_store:list(Limit, Isolated)}, Req);
handle_task_memory_list(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use GET">>}, Req).

%% ── GET /memory/task_memory/projects ─────────────────────────────────────────
%% Record counts per project_key for the stack dashboard's Projects page,
%% and which keys are on task_memory_isolated_projects.
handle_task_memory_projects(<<"GET">>, Req) ->
    Isolated = [iolist_to_binary(P) || P <- application:get_env(hybrid_memory_proxy,
                                                                task_memory_isolated_projects, [])],
    Projects = [#{<<"project_key">> => Key, <<"records">> => N, <<"last_at">> => Last,
                  <<"isolated">> => lists:member(Key, Isolated)}
                || {Key, N, Last} <- task_memory_store:project_counts()],
    reply_json(200, #{<<"projects">> => Projects, <<"isolated">> => Isolated}, Req);
handle_task_memory_projects(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use GET">>}, Req).

%% ── /health ──────────────────────────────────────────────────────────────────
%% Reports which routing_manager process is alive — a real liveness check,
%% not just "the HTTP listener is up" (which tells you nothing about
%% whether memory backends are reachable through it).
handle_health(Req) ->
    Status = case whereis(routing_manager) of
        undefined -> <<"routing_manager_down">>;
        _Pid      -> <<"healthy">>
    end,
    TaskMemoryCount = try task_memory_store:all_count() catch _:_ -> -1 end,
    reply_json(200, #{<<"status">> => Status,
                       <<"backends">> => [<<"mem0">>, <<"graphiti">>, <<"letta">>, <<"lightrag">>,
                                          <<"codebase">>, <<"task_memory">>],
                       <<"task_memory_records">> => TaskMemoryCount},
               Req).

%% ── POST /admin/reload ────────────────────────────────────────────────────────
%% Re-read backend URLs and config from application:get_env with zero downtime.
%% No request body needed — just triggers a reload of all env-based configuration.
handle_admin_reload(<<"POST">>, Req) ->
    Result = routing_manager:reload_config(),
    reply_result(Result, Req);
handle_admin_reload(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% ── POST /memory/add ─────────────────────────────────────────────────────────
%% Body: {"user_id": "...", "content": "..." | [{"role":"...","content":"..."}, ...], "backend": "default"|"letta"|"mem0"|"graphiti"}
%% "backend" is optional; routing_manager:add_memory/3 defaults to `default`
%% (dual-write mem0 + graphiti). "lightrag" and "codebase" are read-only —
%% routing_manager returns {error, lightrag_not_support_add} /
%% {error, codebase_memory_read_only} for those, surfaced as a 502 by
%% reply_result/2 below rather than crashing.
%%
%% BUG FIX: this used to always wrap Content as #{"content" => Content}
%% before handing it to routing_manager, regardless of what Content
%% actually was. routing_manager:mem0_add_memory/3 and letta_add_memory/3
%% send that value verbatim under a top-level "messages" key to mem0's
%% and letta's real APIs — both of which expect "messages" to be an ARRAY
%% of {"role": ..., "content": ...} objects, not a single wrapped object.
%% Every write through this endpoint was silently sending the wrong shape.
%% normalize_messages/1 now accepts either a plain string (wrapped into a
%% single user-role message) or an already-correct messages list (passed
%% through as-is) — either way, routing_manager gets what mem0/letta
%% actually expect.
handle_memory_add(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case safe_decode(Body) of
        {ok, #{<<"user_id">> := UserId, <<"content">> := Content} = Decoded} ->
            Backend = backend_atom(maps:get(<<"backend">>, Decoded, <<"default">>)),
            Messages = normalize_messages(Content),
            Trace = hmp_trace:id(Req1),
            hmp_trace:emit(Trace, <<"write">>, <<"start">>,
                           #{backend => Backend, user_id => UserId}),
            Result = routing_manager:add_memory(UserId, Messages, Backend),
            hmp_trace:result(Trace, <<"write">>, Result),
            reply_result(Result, Req1);
        {ok, _} ->
            reply_json(400, #{<<"error">> => <<"expected {user_id, content}">>}, Req1);
        {error, _} ->
            reply_json(400, #{<<"error">> => <<"invalid JSON">>}, Req1)
    end;
handle_memory_add(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% ── POST /memory/search ──────────────────────────────────────────────────────
%% Body: {"user_id": "...", "query": "...", "backend": "default"|"letta"|"mem0"|"graphiti"|"lightrag"|"codebase"}
%% BUG FIX: this only special-cased "default" and "letta" — mem0,
%% graphiti, lightrag, and the new "codebase" backend were unreachable
%% through this endpoint even though routing_manager already supports
%% them via search_memory/3. Now dispatches generically through the
%% 3-arity call for every backend.
handle_memory_search(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case safe_decode(Body) of
        {ok, #{<<"user_id">> := UserId, <<"query">> := Query} = Decoded} ->
            Backend = backend_atom(maps:get(<<"backend">>, Decoded, <<"default">>)),
            Trace = hmp_trace:id(Req1),
            hmp_trace:emit(Trace, <<"search">>, <<"start">>,
                           #{backend => Backend, user_id => UserId}),
            Result = routing_manager:search_memory(UserId, Query, Backend),
            hmp_trace:result(Trace, <<"search">>, Result),
            reply_result(Result, Req1);
        {ok, _} ->
            reply_json(400, #{<<"error">> => <<"expected {user_id, query}">>}, Req1);
        {error, _} ->
            reply_json(400, #{<<"error">> => <<"invalid JSON">>}, Req1)
    end;
handle_memory_search(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% ── POST /hybrid/search ───────────────────────────────────────────────────────
%% Body: {"user_id": "...", "query": "..."}
%% BUG FIX: this was a hardcoded "not_implemented" stub even though
%% routing_manager:hybrid_search/2 already exists and works. Now wired up.
handle_hybrid_search(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case safe_decode(Body) of
        {ok, #{<<"user_id">> := UserId, <<"query">> := Query}} ->
            Result = routing_manager:hybrid_search(UserId, Query),
            reply_result(Result, Req1);
        {ok, _} ->
            reply_json(400, #{<<"error">> => <<"expected {user_id, query}">>}, Req1);
        {error, _} ->
            reply_json(400, #{<<"error">> => <<"invalid JSON">>}, Req1)
    end;
handle_hybrid_search(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% ── POST /memory/letta/add ────────────────────────────────────────────────────
%% Same normalize_messages/1 fix as handle_memory_add — see its comment.
handle_letta_add(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case safe_decode(Body) of
        {ok, #{<<"user_id">> := UserId, <<"content">> := Content}} ->
            Messages = normalize_messages(Content),
            Result = routing_manager:letta_add_memory(UserId, Messages),
            reply_result(Result, Req1);
        {ok, _} ->
            reply_json(400, #{<<"error">> => <<"expected {user_id, content}">>}, Req1);
        {error, _} ->
            reply_json(400, #{<<"error">> => <<"invalid JSON">>}, Req1)
    end;
handle_letta_add(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% ── POST /memory/letta/search ─────────────────────────────────────────────────
handle_letta_search(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case safe_decode(Body) of
        {ok, #{<<"user_id">> := UserId, <<"query">> := Query}} ->
            Result = routing_manager:letta_search_memory(UserId, Query),
            reply_result(Result, Req1);
        {ok, _} ->
            reply_json(400, #{<<"error">> => <<"expected {user_id, query}">>}, Req1);
        {error, _} ->
            reply_json(400, #{<<"error">> => <<"invalid JSON">>}, Req1)
    end;
handle_letta_search(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% ── POST /memory/lightrag/query ───────────────────────────────────────────────
%% BUG FIX: routing_manager:lightrag_query/1 existed but was never reachable
%% over HTTP at all — no route called it anywhere.
handle_lightrag_query(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case safe_decode(Body) of
        {ok, #{<<"query">> := Query}} ->
            Result = routing_manager:lightrag_query(Query),
            reply_result(Result, Req1);
        {ok, _} ->
            reply_json(400, #{<<"error">> => <<"expected {query}">>}, Req1);
        {error, _} ->
            reply_json(400, #{<<"error">> => <<"invalid JSON">>}, Req1)
    end;
handle_lightrag_query(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% ── Shared helpers ────────────────────────────────────────────────────────────

backend_atom(<<"letta">>)       -> letta;
backend_atom(<<"mem0">>)        -> mem0;
backend_atom(<<"graphiti">>)    -> graphiti;
backend_atom(<<"lightrag">>)    -> lightrag;
backend_atom(<<"codebase">>)    -> codebase;
backend_atom(<<"task_memory">>) -> task_memory;
backend_atom(_)                 -> default.

%% normalize_messages(Content) -> [map()]
%%   Accepts either a plain string/binary (wrapped into a single user-role
%%   message) or an already-correct messages list (passed through as-is,
%%   only lightly validated). This is what actually goes out under
%%   "messages" to mem0's/letta's real APIs — see the BUG FIX note on
%%   handle_memory_add/2 above for why this exists.
normalize_messages(Content) when is_binary(Content) ->
    [#{<<"role">> => <<"user">>, <<"content">> => Content}];
normalize_messages(Content) when is_list(Content) ->
    %% Assume caller already sent a proper [{"role":..,"content":..}, ...]
    %% list. Not deeply validated here — mem0/letta will reject a
    %% malformed entry themselves, surfaced as a normal {error, ...}
    %% through reply_result/2 rather than this proxy guessing at repairs.
    Content;
normalize_messages(Content) ->
    %% Anything else (a bare map, a number, etc.) — wrap defensively so
    %% callers get a clear single-message shape rather than a silently
    %% wrong request reaching mem0/letta.
    [#{<<"role">> => <<"user">>, <<"content">> => Content}].

%% routing_manager's internal add/search functions return {ok, Map} on
%% success. On failure they can return all sorts of shapes depending on
%% which backend failed (bare atoms, {error, Reason} tuples, etc.) — the
%% previous code's `atom_to_list(Error)` would crash outright on any
%% non-atom error shape. format_error/1 handles all of them safely.
reply_result({ok, Result}, Req) ->
    reply_json(200, Result, Req);
reply_result(Error, Req) ->
    reply_json(502, #{<<"error">> => format_error(Error)}, Req).

format_error(Term) ->
    iolist_to_binary(io_lib:format("~p", [Term])).

safe_decode(Body) ->
    try
        {ok, jsx:decode(Body, [return_maps])}
    catch
        _:_ -> {error, invalid_json}
    end.

reply_json(Status, Payload, Req) ->
    Body = jsx:encode(Payload),
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, Body, Req).
