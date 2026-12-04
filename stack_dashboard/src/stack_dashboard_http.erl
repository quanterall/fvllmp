%% stack_dashboard_http.erl
%% Unified monitoring and control dashboard for the FVLLMP stack (runs on a DGX Spark).
%% Now with memory backend visualization tabs for codebase, graphiti, letta, lightrag.
%%
%% Endpoints:
%%   GET  /                      — service dashboard (single-page HTML with tabs)
%%   GET  /health                — dashboard health/readiness
%%   POST /api/proxy             — server-side proxy to avoid CORS
%%   GET  /api/memory/codebase   — codebase graph data
%%   GET  /api/memory/graphiti   — graphiti knowledge graph data
%%   GET  /api/memory/letta      — letta conversation data
%%   GET  /api/memory/lightrag   — lightrag semantic graph data
%%   POST /api/federation/test   — real requests, and where each one ran
-module(stack_dashboard_http).

-export([start_link/0, start/0, stop/0]).
-export([init/2]).
-export([pearl_auth_headers/0]).

start_link() ->
    case start() of
        ok -> {ok, self()};
        Err -> {error, Err}
    end.

start() ->
    inets:start(),
    ssl:start(),
    Port = application:get_env(stack_dashboard, http_port, 8080),
    Dispatch = cowboy_router:compile(dispatch_routes()),
    case cowboy:start_clear(stack_dashboard_http_listener,
                             [{port, Port}],
                             #{env => #{dispatch => Dispatch}}) of
        {ok, _} ->
            io:format("Stack Dashboard HTTP server started on port ~p~n", [Port]),
            ok;
        {error, Reason} ->
            io:format("Failed to start Stack Dashboard HTTP server: ~p~n", [Reason]),
            {error, Reason}
    end.

stop() ->
    cowboy:stop_listener(stack_dashboard_http_listener).

dispatch_routes() ->
    [{'_', [
        {"/",                      ?MODULE, index},
        {"/health",                ?MODULE, health},
        {"/api/proxy",             ?MODULE, api_proxy},
        {"/api/memory/codebase",   ?MODULE, memory_codebase},
        {"/api/memory/graphiti",   ?MODULE, memory_graphiti},
        {"/api/memory/letta",      ?MODULE, memory_letta},
        {"/api/memory/lightrag",   ?MODULE, memory_lightrag},
        {"/api/memory/mem0",       ?MODULE, memory_mem0},
        {"/api/tests/run",         ?MODULE, tests_run},
        {"/api/tests/stop",        ?MODULE, tests_stop},
        {"/api/tests/status",      ?MODULE, tests_status},
        {"/api/tests/results",     ?MODULE, tests_results},
        {"/api/tests/log",         ?MODULE, tests_log},
        {"/api/trace/event",       ?MODULE, trace_event},
        {"/api/trace/list",        ?MODULE, trace_list},
        {"/api/trace/get",         ?MODULE, trace_get},
        {"/api/trace/clear",       ?MODULE, trace_clear},
        {"/api/trace/test",        ?MODULE, trace_test},
        {"/api/federation/test",   ?MODULE, federation_test},
        {"/api/eagent",            ?MODULE, eagent}
    ]}].

%% ── Cowboy 2.x entry point
init(Req0, Route) ->
    Method = cowboy_req:method(Req0),
    Req = case Route of
        index             -> handle_index(Req0);
        health            -> handle_health(Req0);
        api_proxy         -> handle_api_proxy(Method, Req0);
        memory_codebase   -> handle_memory_data("codebase_memory_url", Req0);
        memory_graphiti   -> handle_memory_data("graphiti_url", Req0);
        memory_letta      -> handle_memory_data("letta_url", Req0);
        memory_lightrag   -> handle_memory_data("lightrag_url", Req0);
        memory_mem0       -> handle_memory_data("mem0_url", Req0);
        tests_run         -> handle_tests_run(Method, Req0);
        tests_stop        -> handle_tests_stop(Method, Req0);
        tests_status      -> handle_tests_status(Req0);
        tests_results     -> handle_tests_results(Req0);
        tests_log         -> handle_tests_log(Req0);
        trace_event       -> handle_trace_event(Method, Req0);
        trace_list        -> reply_json(200, #{<<"traces">> => stack_dashboard_traces:list()}, Req0);
        trace_get         -> handle_trace_get(Req0);
        trace_clear       -> handle_trace_clear(Method, Req0);
        trace_test        -> handle_trace_test(Method, Req0);
        federation_test   -> handle_federation_test(Method, Req0);
        eagent            -> reply_json(200, stack_dashboard_eagent:summary(), Req0)
    end,
    {ok, Req, Route}.

%% ── Federation test (Architecture tab: stack_dashboard_federation) ──────────

handle_federation_test(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    N = case safe_decode(Body) of
        {ok, #{<<"coder">> := C}} when is_integer(C), C >= 1, C =< 6 -> C;
        _ -> 3
    end,
    case stack_dashboard_federation:run_test(N) of
        {ok, Result} ->
            reply_json(200, Result, Req1);
        {error, already_running} ->
            reply_json(409, #{<<"error">> => <<"a federation test is already running">>}, Req1)
    end;
handle_federation_test(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% ── Live Trace (collector and test requests: stack_dashboard_traces) ──────────

%% pearl-erl, vllm-proxy and hybrid-memory-proxy post one event per step.
handle_trace_event(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case safe_decode(Body) of
        {ok, Events} when is_list(Events) ->
            lists:foreach(fun stack_dashboard_traces:add/1, Events),
            reply_json(200, #{<<"ok">> => true}, Req1);
        {ok, Event} when is_map(Event) ->
            stack_dashboard_traces:add(Event),
            reply_json(200, #{<<"ok">> => true}, Req1);
        _ ->
            reply_json(400, #{<<"error">> => <<"expected a trace event or a list of them">>}, Req1)
    end;
handle_trace_event(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

handle_trace_get(Req) ->
    #{id := Id} = cowboy_req:match_qs([{id, [], <<>>}], Req),
    case stack_dashboard_traces:get(Id) of
        undefined -> reply_json(404, #{<<"error">> => <<"unknown trace">>}, Req);
        Trace     -> reply_json(200, Trace, Req)
    end.

handle_trace_clear(<<"POST">>, Req) ->
    ok = stack_dashboard_traces:clear(),
    reply_json(200, #{<<"ok">> => true}, Req);
handle_trace_clear(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% Body: {"prompt": "...", "write_memory": false}. Replies at once with the
%% trace id; the request itself runs in the background.
handle_trace_test(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case safe_decode(Body) of
        {ok, #{<<"prompt">> := Prompt} = D} when is_binary(Prompt), byte_size(Prompt) > 0,
                                                 byte_size(Prompt) =< 4000 ->
            Project = maps:get(<<"project">>, D, <<"/fvllmp/trace-test">>),
            case lists:member(Project, test_projects()) of
                true ->
                    Id = stack_dashboard_traces:start_test(Prompt,
                                                           maps:get(<<"write_memory">>, D, false) =:= true,
                                                           get_backend_url(pearl_erl), Project),
                    reply_json(200, #{<<"trace_id">> => Id}, Req1);
                false ->
                    reply_json(400, #{<<"error">> => <<"unknown test project">>}, Req1)
            end;
        _ ->
            reply_json(400, #{<<"error">> =>
                              <<"expected {prompt, write_memory?} with a 1-4000 byte prompt">>}, Req1)
    end;
handle_trace_test(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% The projects a test request may come from. Only these: it is sent with
%% the dashboard's admin token, which pearl accepts for any project, so the
%% page must not let it borrow another tenant's project.
test_projects() ->
    [<<"/fvllmp/trace-test">>, <<"/home/fvllmp/dgx-spark">>].

%% ── GET / ── Dashboard HTML with memory visualization tabs
handle_index(Req) ->
    Html = dashboard_html(),
    reply_html(200, Html, Req).

%% ── GET /health ── Dashboard readiness
handle_health(Req) ->
    Status = case {whereis(stack_dashboard_sup), ping_service(vllm_proxy), ping_service(hybrid_memory_proxy), ping_service(pearl_erl)} of
        {undefined, _, _, _} -> <<"dashboard_down">>;
        {_, VLLMOk, MemOk, PearlOk} ->
            case {VLLMOk, MemOk, PearlOk} of
                {ok, ok, ok} -> <<"healthy">>;
                _ -> <<"degraded">>
            end
    end,
    reply_json(200, #{<<"status">> => Status, <<"service">> => <<"stack_dashboard">>}, Req).

%% ── POST /api/proxy ── Server-side proxy to avoid CORS
handle_api_proxy(<<"POST">>, Req0) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case safe_decode(Body) of
        {ok, #{<<"service">> := Service, <<"path">> := Path} = Decoded} ->
            Method = maps:get(<<"method">>, Decoded, <<"GET">>),
            ProxyBody = maps:get(<<"body">>, Decoded, null),
            Result = proxy_request(Service, Path, Method, ProxyBody),
            reply_result(Result, Req1);
        {ok, _} ->
            reply_json(400, #{<<"error">> => <<"expected {service, path, method?}">>}, Req1);
        {error, _} ->
            reply_json(400, #{<<"error">> => <<"invalid JSON">>}, Req1)
    end;
handle_api_proxy(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

%% ── GET /api/memory/* ── Fetch memory backend data
handle_memory_data(BackendKey, Req) ->
    case BackendKey of
        "codebase_memory_url" ->
            %% Fetch from codebase-memory-mcp server
            Url = get_backend_url(hybrid_memory_proxy) ++ "/memory/codebase/graph",
            fetch_and_reply(Url, Req);
        "graphiti_url" ->
            %% Fetch from graphiti (FalkorDB)
            Url = get_backend_url(hybrid_memory_proxy) ++ "/memory/graphiti/nodes",
            fetch_and_reply(Url, Req);
        "letta_url" ->
            %% Fetch from letta
            Url = get_backend_url(hybrid_memory_proxy) ++ "/memory/letta/conversations",
            fetch_and_reply(Url, Req);
        "lightrag_url" ->
            %% Fetch from lightrag
            Url = get_backend_url(hybrid_memory_proxy) ++ "/memory/lightrag/graph",
            fetch_and_reply(Url, Req);
        "mem0_url" ->
            %% Fetch from mem0
            Url = get_backend_url(hybrid_memory_proxy) ++ "/memory/mem0/memories",
            fetch_and_reply(Url, Req)
    end.

%% ── /api/tests/* ── Run, monitor and stop the agent simulation
handle_tests_run(<<"POST">>, Req) ->
    case stack_dashboard_tests:run() of
        {ok, started} ->
            reply_json(200, #{<<"ok">> => true, <<"status">> => <<"started">>}, Req);
        {error, already_running} ->
            %% 409, not 500: this is a legitimate state, and the UI needs to
            %% tell them apart to show "already running" rather than "broken".
            reply_json(409, #{<<"error">> => <<"already running">>}, Req);
        {error, script_not_found} ->
            reply_json(503, #{<<"error">> => <<"tests/agent_simulation.py not mounted">>}, Req);
        {error, Other} ->
            reply_json(500, #{<<"error">> => format_error(Other)}, Req)
    end;
handle_tests_run(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

handle_tests_stop(<<"POST">>, Req) ->
    case stack_dashboard_tests:stop_run() of
        {ok, stopped}      -> reply_json(200, #{<<"ok">> => true}, Req);
        {error, not_running} -> reply_json(409, #{<<"error">> => <<"not running">>}, Req);
        {error, Other}     -> reply_json(500, #{<<"error">> => format_error(Other)}, Req)
    end;
handle_tests_stop(_, Req) ->
    reply_json(405, #{<<"error">> => <<"use POST">>}, Req).

handle_tests_status(Req) ->
    reply_json(200, stack_dashboard_tests:status(), Req).

handle_tests_results(Req) ->
    case stack_dashboard_tests:results() of
        {ok, Report}     -> reply_json(200, Report, Req);
        {error, enoent}  -> reply_json(404, #{<<"error">> => <<"no report yet">>}, Req);
        {error, Reason}  -> reply_json(500, #{<<"error">> => format_error(Reason)}, Req)
    end.

handle_tests_log(Req) ->
    reply_json(200, #{<<"lines">> => stack_dashboard_tests:log_lines()}, Req).

fetch_and_reply(Url, Req) ->
    case http_get(Url) of
        {ok, Data} ->
            reply_json(200, Data, Req);
        {error, Error} ->
            reply_json(502, #{<<"error">> => format_error(Error)}, Req)
    end.

%% ── Backend service URLs (from config)
get_backend_url(vllm_proxy) ->
    application:get_env(stack_dashboard, vllm_proxy_url, "http://localhost:8002");
get_backend_url(hybrid_memory_proxy) ->
    application:get_env(stack_dashboard, hybrid_memory_proxy_url, "http://localhost:9000");
get_backend_url(pearl_erl) ->
    application:get_env(stack_dashboard, pearl_erl_url, "http://localhost:8015");
%% Reached directly rather than through hybrid_memory_proxy because the
%% proxy only exposes the recall path (search returns pre-formatted
%% context text). Browsing what is actually STORED needs mem0's own
%% /api/memory/list, which returns the structured rows.
get_backend_url(mem0) ->
    application:get_env(stack_dashboard, mem0_url, "http://mem0:9100");
%% Reached directly for the visual views: hybrid_memory_proxy exposes only
%% the recall contract (search returns text to inject), which is the wrong
%% shape for showing what a backend actually holds. Listing documents,
%% dumping a graph or breaking an index down by file needs each service's
%% own inspection endpoints.
get_backend_url(letta) ->
    application:get_env(stack_dashboard, letta_url, "http://letta:9103");
get_backend_url(lightrag) ->
    application:get_env(stack_dashboard, lightrag_url, "http://lightrag:9104");
get_backend_url(graphiti) ->
    application:get_env(stack_dashboard, graphiti_url, "http://graphiti:9105");
get_backend_url(codebase) ->
    application:get_env(stack_dashboard, codebase_url, "http://codebase-memory:9106");
get_backend_url(trajrag) ->
    application:get_env(stack_dashboard, trajrag_url, "http://trajrag:7890");
%% ui-gate (host network): only its unauthenticated /__fvllmp/ping is
%% probed, for the Architecture diagram.
get_backend_url(ui_gate) ->
    application:get_env(stack_dashboard, ui_gate_url, "http://host.docker.internal:9200");
%% codebase-memory-mcp's embedded HTTP UI server. It runs on the HOST
%% rather than in this compose project, so this is host.docker.internal
%% (mapped to host-gateway in docker-compose.yml) — "localhost" here would
%% resolve to the dashboard container itself.
get_backend_url(codebase_mcp) ->
    application:get_env(stack_dashboard, codebase_mcp_url,
                        "http://host.docker.internal:7777").

%% ── Health check by service
ping_service(vllm_proxy) ->
    ping_url(get_backend_url(vllm_proxy) ++ "/health");
ping_service(hybrid_memory_proxy) ->
    ping_url(get_backend_url(hybrid_memory_proxy) ++ "/health");
ping_service(pearl_erl) ->
    ping_url(get_backend_url(pearl_erl) ++ "/health").

ping_url(Url) ->
    case http_get(Url) of
        {ok, _} -> ok;
        _ -> error
    end.

%% ── Proxy outbound requests to backend services
%% codebase_mcp is probed for up/down only. Its UI sits behind ui-gate,
%% which needs a login from a container; the gate's /__fvllmp/up answers
%% without one, with the UI's status and no content (502: not running).
proxy_request(<<"codebase_mcp">>, _PathBin, _MethodBin, _ProxyBody) ->
    Url = get_backend_url(codebase_mcp) ++ "/__fvllmp/up",
    case httpc:request(get, {Url, []}, [{timeout, 5000}], [{body_format, binary}]) of
        {ok, {{_, Code, _}, _, _}} -> {ok, #{<<"up">> => Code < 500, <<"status">> => Code}};
        {error, Reason}            -> {ok, #{<<"up">> => false, <<"reason">> => format_error(Reason)}}
    end;
proxy_request(ServiceBin, PathBin, MethodBin, ProxyBody) ->
    Service = binary_to_atom(ServiceBin),
    Path = binary_to_list(PathBin),
    Method = binary_to_atom(MethodBin),
    BaseUrl = get_backend_url(Service),
    Url = BaseUrl ++ Path,
    Headers = case Service of
        pearl_erl -> pearl_auth_headers();
        _         -> []
    end,
    case Method of
        'GET' ->
            case http_get(Url, Headers) of
                {ok, Response} -> {ok, Response};
                {error, Error} -> {error, Error}
            end;
        'POST' ->
            case ProxyBody of
                null ->
                    case http_post(Url, "{}", Headers) of
                        {ok, Response} -> {ok, Response};
                        {error, Error} -> {error, Error}
                    end;
                _ ->
                    BodyStr = jsx:encode(ProxyBody),
                    case http_post(Url, BodyStr, Headers) of
                        {ok, Response} -> {ok, Response};
                        {error, Error} -> {error, Error}
                    end
            end;
        _ ->
            {error, unsupported_method}
    end.

%% pearl needs a token (pearl_auth): the dashboard sends PEARL_TOKEN,
%% set from .env's PEARL_ADMIN_TOKEN in docker-compose.yml. Also used by
%% stack_dashboard_traces for its test requests.
pearl_auth_headers() ->
    case os:getenv("PEARL_TOKEN") of
        false -> [];
        ""    -> [];
        Token -> [{"authorization", "Bearer " ++ Token}]
    end.

%% ── HTTP helpers
%% {body_format, binary} is load-bearing, not a style choice: httpc
%% returns the body as a charlist by default, jsx:decode/2 only accepts a
%% binary and throws on a list, and the try/catch below then silently
%% swallowed that and returned the raw charlist — which jsx:encode/1
%% re-encoded as a JSON ARRAY OF INTEGERS. Every proxied call therefore
%% reached the browser as [123,34,...] instead of an object, so no tab
%% using this path could ever render its data.
http_get(Url) ->
    http_get(Url, []).

http_get(Url, Headers) ->
    inets:start(),
    ssl:start(),
    case httpc:request(get, {Url, Headers}, [{timeout, 5000}], [{body_format, binary}]) of
        {ok, {{_, _Code, _}, _RespHeaders, BodyText}} ->
            try
                {ok, jsx:decode(BodyText, [return_maps])}
            catch
                _:_ -> {ok, BodyText}
            end;
        {error, Reason} -> {error, Reason}
    end.

http_post(Url, Body, Headers) ->
    inets:start(),
    ssl:start(),
    case httpc:request(post, {Url, Headers, "application/json", Body}, [{timeout, 5000}], [{body_format, binary}]) of
        {ok, {{_, _Code, _}, _RespHeaders, BodyText}} ->
            try
                {ok, jsx:decode(BodyText, [return_maps])}
            catch
                _:_ -> {ok, BodyText}
            end;
        {error, Reason} -> {error, Reason}
    end.

%% ── Dashboard HTML (single-page app with memory visualization tabs)
dashboard_html() ->
    <<"<!DOCTYPE html>
<html lang=\"en\">
<head>
    <meta charset=\"UTF-8\">
    <meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">
    <title>FVLLMP Architecture</title>
    <script src=\"https://cdnjs.cloudflare.com/ajax/libs/vis/4.21.0/vis.min.js\"></script>
    <link href=\"https://cdnjs.cloudflare.com/ajax/libs/vis/4.21.0/vis.min.css\" rel=\"stylesheet\" type=\"text/css\" />
    <style>
        /* Neutral technical palette. The previous scheme was a saturated
           cyan-on-indigo gradient — high contrast but hard to read for long
           stretches, and it made every element look equally important. This
           uses a flat slate ground with one restrained accent, so colour
           carries meaning (ok / warn / error) instead of decoration. */
        :root {
            --bg:        #22262c;
            --panel:     #2b2f36;
            --panel-2:   #333841;
            --border:    #424954;
            --border-lt: #525a66;
            --text:      #e3e6ea;
            --text-dim:  #a8aeb8;
            --text-faint:#828994;
            --accent:    #8fb3d9;
            --accent-dim:#5d82a8;
            --ok:        #8fb87a;
            --warn:      #d4b23f;
            --err:       #d08080;
            --mono: ui-monospace, 'JetBrains Mono', 'IBM Plex Mono', 'SF Mono',
                    Menlo, Consolas, 'DejaVu Sans Mono', monospace;
            --sans: 'IBM Plex Sans', system-ui, -apple-system, 'Segoe UI',
                    Roboto, Helvetica, Arial, sans-serif;
        }
        * { margin: 0; padding: 0; box-sizing: border-box; }
        body {
            font-family: var(--sans);
            font-size: 14px;
            background: var(--bg);
            color: var(--text);
            min-height: 100vh;
            padding: 24px;
            -webkit-font-smoothing: antialiased;
        }
        .container { max-width: 1500px; margin: 0 auto; }
        header {
            text-align: left;
            margin-bottom: 22px;
            border-bottom: 1px solid var(--border);
            padding-bottom: 14px;
        }
        h1 {
            font-size: 1.35em;
            font-weight: 600;
            letter-spacing: 0.01em;
            color: var(--text);
            margin-bottom: 4px;
        }
        h2 { font-size: 1.05em; font-weight: 600; margin-bottom: 14px; color: var(--text); }
        h3 { font-size: 1.0em; font-weight: 600; color: var(--text); }
        header p, .subtitle { color: var(--text-dim); font-size: 0.9em; }

        .tabs {
            display: flex;
            flex-wrap: wrap;
            gap: 2px;
            margin-bottom: 18px;
            border-bottom: 1px solid var(--border);
        }
        .tab-button {
            background: transparent;
            color: var(--text-dim);
            border: 1px solid transparent;
            border-bottom: none;
            padding: 8px 14px;
            cursor: pointer;
            font-family: var(--sans);
            font-size: 0.88em;
            border-radius: 3px 3px 0 0;
            transition: background 0.12s, color 0.12s;
        }
        .tab-button:hover { background: var(--panel); color: var(--text); }
        .tab-button.active {
            background: var(--panel);
            color: var(--text);
            border-color: var(--border);
            border-bottom: 1px solid var(--panel);
            margin-bottom: -1px;
        }
        .tab-button.off { display: none; }
        .tab-groups {
            display: flex;
            flex-wrap: wrap;
            gap: 6px;
            margin-bottom: 12px;
        }
        .group-button {
            background: transparent;
            color: var(--text-dim);
            border: 1px solid var(--border);
            padding: 7px 14px;
            border-radius: 3px;
            cursor: pointer;
            font-family: var(--sans);
            font-size: 0.9em;
            font-weight: 600;
        }
        .group-button:hover { color: var(--text); border-color: var(--accent-dim); }
        .group-button.active {
            background: var(--panel);
            color: var(--text);
            border-color: var(--accent-dim);
        }
        .tab-content { display: none; animation: fade 0.15s ease-in; }
        .tab-content.active { display: block; }
        @keyframes fade { from { opacity: 0; } to { opacity: 1; } }

        .grid {
            display: grid;
            grid-template-columns: repeat(auto-fit, minmax(300px, 1fr));
            gap: 12px;
        }
        .card {
            background: var(--panel);
            border: 1px solid var(--border);
            border-radius: 4px;
            padding: 14px 16px;
        }
        .info-box, .graph-info {
            background: var(--panel);
            border: 1px solid var(--border);
            border-radius: 4px;
            padding: 12px 14px;
            font-size: 0.9em;
        }
        .graph-info { margin-bottom: 12px; }
        .graph-info h3 { margin-bottom: 5px; }
        .graph-info p { color: var(--text-dim); font-size: 0.9em; line-height: 1.5; }

        .graph-controls { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; }
        .alerts-badge { display: inline-block; min-width: 1.4em; margin-left: 6px; padding: 0 5px;
                        border-radius: 9px; background: var(--err); color: var(--bg); font-size: 0.78em;
                        font-weight: 700; line-height: 1.5em; text-align: center; }
        .alerts-badge[hidden] { display: none; }
        button {
            background: var(--panel-2);
            color: var(--text);
            border: 1px solid var(--border-lt);
            padding: 7px 13px;
            border-radius: 3px;
            cursor: pointer;
            font-family: var(--sans);
            font-size: 0.86em;
        }
        button:hover:not(:disabled) { background: #2b3038; border-color: var(--accent-dim); }
        button:disabled { opacity: 0.4; cursor: not-allowed; }
        input[type=text], input[type=number] {
            background: var(--bg);
            border: 1px solid var(--border-lt);
            color: var(--text);
            padding: 7px 10px;
            border-radius: 3px;
            font-family: var(--mono);
            font-size: 0.86em;
        }

        /* Numbers, ids, paths and anything a reader compares column-wise
           are monospace: aligned digits are the point of a technical UI. */
        .metrics, .metric-value, .status-value, code, pre,
        table, .mono { font-family: var(--mono); }

        .metric-row {
            display: flex;
            justify-content: space-between;
            padding: 3px 0;
            font-size: 0.88em;
        }
        .metric-label { color: var(--text-dim); }
        .metric-value { color: var(--text); }

        .status { display: flex; align-items: center; gap: 7px; margin-bottom: 8px; }
        .status-label { color: var(--text-dim); font-size: 0.85em; }
        .status-value { font-size: 0.85em; }
        .status-up { color: var(--ok); }
        .status-down { color: var(--err); }
        .status-unknown { color: var(--text-faint); }

        .loading { color: var(--text-dim); font-size: 0.88em; }
        .error { color: var(--err); font-size: 0.88em; }
        .actions { display: flex; gap: 8px; margin-top: 10px; }

        table { width: 100%; border-collapse: collapse; font-size: 0.86em; }
        th { text-align: left; color: var(--text-dim); font-weight: 500; padding: 5px 8px 5px 0; }
        td { padding: 4px 8px 4px 0; border-top: 1px solid var(--border); }

        a { color: var(--accent); text-decoration: none; }
        a:hover { text-decoration: underline; }

        #graph-container, .graph-canvas {
            height: 520px;
            background: var(--bg);
            border: 1px solid var(--border);
            border-radius: 4px;
            margin-top: 12px;
        }
        pre {
            background: #1b1e23;
            border: 1px solid var(--border);
            border-radius: 4px;
            padding: 12px;
            font-size: 0.82em;
            line-height: 1.5;
            overflow: auto;
        }
        .bar-track {
            background: var(--panel-2);
            border-radius: 2px;
            height: 14px;
            overflow: hidden;
        }
        .bar-fill { background: var(--accent-dim); height: 100%; }
        .pill {
            display: inline-block;
            padding: 1px 7px;
            border-radius: 10px;
            font-size: 0.78em;
            border: 1px solid var(--border-lt);
            color: var(--text-dim);
            font-family: var(--mono);
        }
    </style>
</head>
<body>
    <div class=\"container\">
        <header>
            <h1>FVLLMP Architecture</h1>
            <p>Unified Monitoring, Control & Memory Visualization</p>
        </header>

        <!-- Two-level navigation: pick a group, then a page within it.
             Page buttons carry data-group/data-tab; showTab() hides the
             ones outside the active group. -->
        <nav class=\"tab-groups\">
            <button class=\"group-button active\" data-group=\"overview\" onclick=\"showGroup('overview')\">📊 Overview<span class=\"alerts-badge\" id=\"alerts-badge-group\" hidden></span></button>
            <button class=\"group-button\" data-group=\"architecture\" onclick=\"showGroup('architecture')\">🏛️ Architecture</button>
            <button class=\"group-button\" data-group=\"routing\" onclick=\"showGroup('routing')\">🧭 Routing &amp; Inference</button>
            <button class=\"group-button\" data-group=\"memproxy\" onclick=\"showGroup('memproxy')\">🎯 Memory Proxy</button>
            <button class=\"group-button\" data-group=\"backends\" onclick=\"showGroup('backends')\">🗄️ Memory Backends</button>
            <button class=\"group-button\" data-group=\"vendorui\" onclick=\"showGroup('vendorui')\">🪟 Backend UIs</button>
            <button class=\"group-button\" data-group=\"tests\" onclick=\"showGroup('tests')\">🧪 Tests</button>
        </nav>
        <div class=\"tabs\">
            <button class=\"tab-button active\" data-group=\"overview\" data-tab=\"overview\" onclick=\"showTab('overview')\">Status</button>
            <button class=\"tab-button\" data-group=\"overview\" data-tab=\"projects\" onclick=\"showTab('projects')\">Projects</button>
            <button class=\"tab-button\" data-group=\"overview\" data-tab=\"alerts\" onclick=\"showTab('alerts')\">Alerts<span class=\"alerts-badge\" id=\"alerts-badge-tab\" hidden></span></button>

            <button class=\"tab-button off\" data-group=\"architecture\" data-tab=\"architecture\" onclick=\"showTab('architecture')\">Diagram</button>
            <button class=\"tab-button off\" data-group=\"architecture\" data-tab=\"interfaces\" onclick=\"showTab('interfaces')\">Web Interfaces</button>

            <button class=\"tab-button off\" data-group=\"routing\" data-tab=\"router\" onclick=\"showTab('router')\">Semantic Router</button>
            <button class=\"tab-button off\" data-group=\"routing\" data-tab=\"vllmproxy\" onclick=\"showTab('vllmproxy')\">vLLM Proxy</button>
            <button class=\"tab-button off\" data-group=\"routing\" data-tab=\"ledger\" onclick=\"showTab('ledger')\">Ledger</button>
            <button class=\"tab-button off\" data-group=\"routing\" data-tab=\"reachable\" onclick=\"showTab('reachable')\">Reachable</button>
            <button class=\"tab-button off\" data-group=\"routing\" data-tab=\"fedtasks\" onclick=\"showTab('fedtasks')\">Federation tasks</button>
            <button class=\"tab-button off\" data-group=\"routing\" data-tab=\"owner\" onclick=\"showTab('owner')\">Owner</button>
            <button class=\"tab-button off\" data-group=\"routing\" data-tab=\"fedsim\" onclick=\"showTab('fedsim')\">Federation sim</button>

            <button class=\"tab-button off\" data-group=\"memproxy\" data-tab=\"memproxy\" onclick=\"showTab('memproxy')\">Proxy</button>
            <button class=\"tab-button off\" data-group=\"memproxy\" data-tab=\"taskmemory\" onclick=\"showTab('taskmemory')\">Stores (task_memory &middot; mem0)</button>

            <button class=\"tab-button off\" data-group=\"backends\" data-tab=\"backends\" onclick=\"showTab('backends')\">Health &amp; Capabilities</button>
            <button class=\"tab-button off\" data-group=\"backends\" data-tab=\"graphview\" onclick=\"showTab('graphview')\">Graph (graphiti)</button>
            <button class=\"tab-button off\" data-group=\"backends\" data-tab=\"docsview\" onclick=\"showTab('docsview')\">Documents (lightrag)</button>
            <button class=\"tab-button off\" data-group=\"backends\" data-tab=\"codeview\" onclick=\"showTab('codeview')\">Code Index (codebase)</button>
            <button class=\"tab-button off\" data-group=\"backends\" data-tab=\"trajview\" onclick=\"showTab('trajview')\">Trajectories (trajrag)</button>

            <button class=\"tab-button off\" data-group=\"vendorui\" data-tab=\"lightragui\" onclick=\"showTab('lightragui')\">LightRAG</button>
            <button class=\"tab-button off\" data-group=\"vendorui\" data-tab=\"cbmui\" onclick=\"showTab('cbmui')\">Codebase MCP</button>
            <button class=\"tab-button off\" data-group=\"vendorui\" data-tab=\"lettaui\" onclick=\"showTab('lettaui')\">Letta ADE</button>
            <button class=\"tab-button off\" data-group=\"vendorui\" data-tab=\"mem0ui\" onclick=\"showTab('mem0ui')\">OpenMemory</button>
            <button class=\"tab-button off\" data-group=\"vendorui\" data-tab=\"falkorui\" onclick=\"showTab('falkorui')\">FalkorDB</button>

            <button class=\"tab-button off\" data-group=\"tests\" data-tab=\"livetrace\" onclick=\"showTab('livetrace')\">Live Trace</button>
            <button class=\"tab-button off\" data-group=\"tests\" data-tab=\"tests\" onclick=\"showTab('tests')\">Test Runner</button>
        </div>

        <!-- Overview Tab -->
        <div class=\"tab-content active\" id=\"overview\">
            <div class=\"grid\">
                <!-- vLLM Proxy Card -->
                <div class=\"card\" id=\"vllm-card\">
                    <h3>🚀 vLLM Proxy</h3>
                    <div class=\"status\">
                        <span class=\"status-label\">Status</span>
                        <span class=\"status-value status-unknown\" id=\"vllm-status\">Checking...</span>
                    </div>
                    <div class=\"metrics\" id=\"vllm-metrics\"></div>
                    <div class=\"actions\">
                        <button onclick=\"controlVLLM('restart')\">Restart vLLM</button>
                        <button onclick=\"controlVLLM('health')\">Check Status</button>
                    </div>
                </div>

                <!-- Hybrid Memory Proxy Card -->
                <div class=\"card\" id=\"memory-card\">
                    <h3>🧠 Memory Proxy</h3>
                    <div class=\"status\">
                        <span class=\"status-label\">Status</span>
                        <span class=\"status-value status-unknown\" id=\"memory-status\">Checking...</span>
                    </div>
                    <div class=\"metrics\" id=\"memory-metrics\"></div>
                    <div class=\"actions\">
                        <button onclick=\"controlMemory('reload')\">Reload Config</button>
                        <button onclick=\"controlMemory('health')\">Check Status</button>
                    </div>
                </div>

                <!-- Pearl Router Card -->
                <div class=\"card\" id=\"pearl-card\">
                    <h3>🎯 Pearl Router</h3>
                    <div class=\"status\">
                        <span class=\"status-label\">Status</span>
                        <span class=\"status-value status-unknown\" id=\"pearl-status\">Checking...</span>
                    </div>
                    <div class=\"metrics\" id=\"pearl-metrics\"></div>
                    <div class=\"actions\">
                        <button onclick=\"controlPearl('refresh')\">Refresh Cache</button>
                        <button onclick=\"controlPearl('health')\">Check Status</button>
                    </div>
                </div>

                <!-- eagent Card: adaptive owner agents (its /metrics, summarised) -->
                <div class=\"card\" id=\"eagent-card\">
                    <h3>🧭 eagent</h3>
                    <div class=\"status\">
                        <span class=\"status-label\">Status</span>
                        <span class=\"status-value status-unknown\" id=\"eagent-status\">Checking...</span>
                    </div>
                    <div class=\"metrics\" id=\"eagent-metrics\"></div>
                    <div class=\"actions\">
                        <button onclick=\"updateEagent()\">Check Status</button>
                    </div>
                </div>
            </div>

            <div style=\"text-align: center; color: #666; font-size: 0.9em; margin-top: 40px;\">
                <p>Last updated: <span id=\"last-update\">Never</span></p>
                <button onclick=\"refreshAll()\" style=\"margin-top: 10px;\">Refresh All</button>
            </div>
        </div>

        <!-- Architecture Tab -->
        <div class=\"tab-content\" id=\"architecture\">
            <div class=\"graph-info\">
                <h3>🏛️ System Architecture</h3>
                <p>Request path left to right, memory below, access and the user interfaces under it, then the two DGX and what runs where. Boxes turn green when the service answers its health check, so this doubles as a live map rather than a drawing that rots.</p>
            </div>
            <div style=\"overflow-x:auto;\">
                <svg id=\"arch-svg\" viewBox=\"0 0 1180 980\" style=\"width:100%;min-width:960px;height:auto;font-family:'Segoe UI',sans-serif;\">
                    <defs>
                        <marker id=\"ah\" markerWidth=\"10\" markerHeight=\"8\" refX=\"9\" refY=\"4\" orient=\"auto\"><path d=\"M0,0 L10,4 L0,8 z\" fill=\"#6b7684\"/></marker>
                        <marker id=\"ahg\" markerWidth=\"10\" markerHeight=\"8\" refX=\"9\" refY=\"4\" orient=\"auto\"><path d=\"M0,0 L10,4 L0,8 z\" fill=\"#6d8a78\"/></marker>
                        <marker id=\"ahf\" markerWidth=\"10\" markerHeight=\"8\" refX=\"9\" refY=\"4\" orient=\"auto\"><path d=\"M0,0 L10,4 L0,8 z\" fill=\"#c9a45a\"/></marker>
                    </defs>

                    <text x=\"20\" y=\"28\" fill=\"#a6adb7\" font-size=\"13\" font-weight=\"bold\">AGENTS</text>
                    <g id=\"n-agents\">
                        <rect x=\"20\" y=\"42\" width=\"150\" height=\"46\" rx=\"6\" fill=\"#2f343c\" stroke=\"#6b7684\"/>
                        <text x=\"95\" y=\"62\" text-anchor=\"middle\" fill=\"#e3e6ea\" font-size=\"13\">Hermes Agent</text>
                        <text x=\"95\" y=\"79\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"11\">PM / planning</text>
                        <rect x=\"20\" y=\"98\" width=\"150\" height=\"46\" rx=\"6\" fill=\"#2f343c\" stroke=\"#6b7684\"/>
                        <text x=\"95\" y=\"118\" text-anchor=\"middle\" fill=\"#e3e6ea\" font-size=\"13\">Claude Code ×N</text>
                        <text x=\"95\" y=\"135\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"11\">implementation</text>
                        <rect x=\"20\" y=\"154\" width=\"150\" height=\"46\" rx=\"6\" fill=\"#2f343c\" stroke=\"#6b7684\"/>
                        <text x=\"95\" y=\"174\" text-anchor=\"middle\" fill=\"#e3e6ea\" font-size=\"13\">Applications</text>
                        <text x=\"95\" y=\"191\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"11\">own token · isolated memory</text>
                    </g>

                    <text x=\"250\" y=\"28\" fill=\"#a6adb7\" font-size=\"13\" font-weight=\"bold\">SEMANTIC ROUTER</text>
                    <g id=\"n-pearl\">
                        <rect x=\"250\" y=\"42\" width=\"200\" height=\"122\" rx=\"6\" fill=\"#323841\" stroke=\"#8fb3d9\" stroke-width=\"2\"/>
                        <text x=\"350\" y=\"64\" text-anchor=\"middle\" fill=\"#8fb3d9\" font-size=\"14\" font-weight=\"bold\">pearl-erl :8500</text>
                        <text x=\"350\" y=\"83\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"11\">checks the client token</text>
                        <text x=\"350\" y=\"99\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"11\">closest route example wins</text>
                        <text x=\"350\" y=\"115\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"11\">reads memory and code; injects it</text>
                        <text x=\"350\" y=\"131\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"11\">writes the final answer back</text>
                        <text x=\"350\" y=\"153\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"10\">hermes_pm · claude_code · user_facts</text>
                    </g>

                    <text x=\"530\" y=\"28\" fill=\"#a6adb7\" font-size=\"13\" font-weight=\"bold\">INFERENCE</text>
                    <g id=\"n-vllmproxy\">
                        <rect x=\"530\" y=\"42\" width=\"190\" height=\"122\" rx=\"6\" fill=\"#323841\" stroke=\"#8fb3d9\" stroke-width=\"2\"/>
                        <text x=\"625\" y=\"64\" text-anchor=\"middle\" fill=\"#8fb3d9\" font-size=\"14\" font-weight=\"bold\">vllm-proxy :8002</text>
                        <text x=\"625\" y=\"83\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"11\">scheduler: priority · slots</text>
                        <text x=\"625\" y=\"99\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"11\">sessions · compaction</text>
                        <text x=\"625\" y=\"115\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"11\">model registry · /stateless</text>
                        <text x=\"625\" y=\"131\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"11\">overflow to the other DGX</text>
                        <text x=\"625\" y=\"153\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"10\">every GPU call goes through here</text>
                    </g>
                    <g id=\"n-vllmserver\">
                        <rect x=\"790\" y=\"42\" width=\"170\" height=\"44\" rx=\"6\" fill=\"#2f343c\" stroke=\"#6b7684\"/>
                        <text x=\"875\" y=\"61\" text-anchor=\"middle\" fill=\"#e3e6ea\" font-size=\"12\">vllm-server :8001</text>
                        <text x=\"875\" y=\"77\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"10\">Qwen3-Coder-Next · 140k</text>
                    </g>
                    <g id=\"n-vllmembedder\">
                        <rect x=\"790\" y=\"98\" width=\"170\" height=\"46\" rx=\"6\" fill=\"#2f343c\" stroke=\"#6b7684\"/>
                        <text x=\"875\" y=\"118\" text-anchor=\"middle\" fill=\"#e3e6ea\" font-size=\"12\">vllm-embedder :8004</text>
                        <text x=\"875\" y=\"134\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"10\">nomic-embed-text · 768</text>
                    </g>
                    <g id=\"n-trajrag\">
                        <rect x=\"990\" y=\"42\" width=\"170\" height=\"102\" rx=\"6\" fill=\"#2d332f\" stroke=\"#6d8a78\"/>
                        <text x=\"1075\" y=\"66\" text-anchor=\"middle\" fill=\"#9dbaa9\" font-size=\"12\" font-weight=\"bold\">trajrag :7890</text>
                        <text x=\"1075\" y=\"86\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">vllm-proxy's own memory</text>
                        <text x=\"1075\" y=\"102\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">execution traces</text>
                        <text x=\"1075\" y=\"122\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"10\">written by the compactor</text>
                        <text x=\"1075\" y=\"137\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"10\">read skipped if pre-augmented</text>
                    </g>
                    <g id=\"n-peer\">
                        <rect x=\"990\" y=\"166\" width=\"170\" height=\"72\" rx=\"6\" fill=\"#2f2c26\" stroke=\"#c9a45a\" stroke-dasharray=\"6,4\"/>
                        <text x=\"1075\" y=\"186\" text-anchor=\"middle\" fill=\"#d8b872\" font-size=\"12\" font-weight=\"bold\">a peer node</text>
                        <text x=\"1075\" y=\"203\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">coder + vision · no memory stack</text>
                        <text x=\"1075\" y=\"219\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">lends coder 1 · vision 1</text>
                        <text id=\"arch-peer-state\" x=\"1075\" y=\"233\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"9\">federation planned · off</text>
                    </g>

                    <line x1=\"170\" y1=\"65\" x2=\"245\" y2=\"88\" stroke=\"#6b7684\" stroke-width=\"2\" marker-end=\"url(#ah)\"/>
                    <line x1=\"170\" y1=\"121\" x2=\"245\" y2=\"103\" stroke=\"#6b7684\" stroke-width=\"2\" marker-end=\"url(#ah)\"/>
                    <line x1=\"170\" y1=\"177\" x2=\"245\" y2=\"125\" stroke=\"#6b7684\" stroke-width=\"2\" marker-end=\"url(#ah)\"/>
                    <line x1=\"450\" y1=\"103\" x2=\"525\" y2=\"103\" stroke=\"#6b7684\" stroke-width=\"2\" marker-end=\"url(#ah)\"/>
                    <line x1=\"720\" y1=\"75\" x2=\"785\" y2=\"64\" stroke=\"#6b7684\" stroke-width=\"2\" marker-end=\"url(#ah)\"/>
                    <line x1=\"720\" y1=\"110\" x2=\"785\" y2=\"120\" stroke=\"#6b7684\" stroke-width=\"2\" marker-end=\"url(#ah)\"/>
                    <line x1=\"960\" y1=\"93\" x2=\"985\" y2=\"93\" stroke=\"#6d8a78\" stroke-width=\"2\" marker-end=\"url(#ahg)\"/>
                    <line x1=\"720\" y1=\"140\" x2=\"985\" y2=\"200\" stroke=\"#c9a45a\" stroke-width=\"2\" stroke-dasharray=\"6,4\" marker-end=\"url(#ahf)\"/>
                    <text x=\"935\" y=\"160\" text-anchor=\"middle\" fill=\"#c9a45a\" font-size=\"10\">overflow</text>

                    <text x=\"250\" y=\"210\" fill=\"#a6adb7\" font-size=\"13\" font-weight=\"bold\">MEMORY</text>
                    <g id=\"n-hmp\">
                        <rect x=\"250\" y=\"224\" width=\"200\" height=\"86\" rx=\"6\" fill=\"#323841\" stroke=\"#8fb3d9\" stroke-width=\"2\"/>
                        <text x=\"350\" y=\"248\" text-anchor=\"middle\" fill=\"#8fb3d9\" font-size=\"14\" font-weight=\"bold\">hybrid-memory</text>
                        <text x=\"350\" y=\"266\" text-anchor=\"middle\" fill=\"#8fb3d9\" font-size=\"14\" font-weight=\"bold\">-proxy :9000</text>
                        <text x=\"350\" y=\"286\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"11\">one add/search contract</text>
                        <text x=\"350\" y=\"302\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"10\">relevance floor 0.62</text>
                    </g>
                    <line x1=\"350\" y1=\"164\" x2=\"350\" y2=\"219\" stroke=\"#6b7684\" stroke-width=\"2\" marker-end=\"url(#ah)\"/>

                    <g id=\"n-taskmemory\">
                        <rect x=\"530\" y=\"196\" width=\"186\" height=\"52\" rx=\"6\" fill=\"#2d332f\" stroke=\"#6d8a78\"/>
                        <text x=\"623\" y=\"216\" text-anchor=\"middle\" fill=\"#9dbaa9\" font-size=\"12\" font-weight=\"bold\">task_memory</text>
                        <text x=\"623\" y=\"234\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">how tasks were solved · isolated tenants</text>
                    </g>
                    <g id=\"n-mem0\">
                        <rect x=\"530\" y=\"258\" width=\"186\" height=\"52\" rx=\"6\" fill=\"#2d332f\" stroke=\"#6d8a78\"/>
                        <text x=\"623\" y=\"278\" text-anchor=\"middle\" fill=\"#9dbaa9\" font-size=\"12\" font-weight=\"bold\">mem0 :9100</text>
                        <text x=\"623\" y=\"296\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">facts per project · extracted</text>
                    </g>
                    <g id=\"n-letta\">
                        <rect x=\"530\" y=\"320\" width=\"186\" height=\"52\" rx=\"6\" fill=\"#2d332f\" stroke=\"#6d8a78\"/>
                        <text x=\"623\" y=\"340\" text-anchor=\"middle\" fill=\"#9dbaa9\" font-size=\"12\" font-weight=\"bold\">letta :9103</text>
                        <text x=\"623\" y=\"358\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">conversation history · recency</text>
                    </g>
                    <g id=\"n-lightrag\">
                        <rect x=\"760\" y=\"196\" width=\"186\" height=\"52\" rx=\"6\" fill=\"#2d332f\" stroke=\"#6d8a78\"/>
                        <text x=\"853\" y=\"216\" text-anchor=\"middle\" fill=\"#9dbaa9\" font-size=\"12\" font-weight=\"bold\">lightrag :9104</text>
                        <text x=\"853\" y=\"234\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">documents · chunked passages</text>
                    </g>
                    <g id=\"n-graphiti\">
                        <rect x=\"760\" y=\"258\" width=\"186\" height=\"52\" rx=\"6\" fill=\"#2d332f\" stroke=\"#6d8a78\"/>
                        <text x=\"853\" y=\"278\" text-anchor=\"middle\" fill=\"#9dbaa9\" font-size=\"12\" font-weight=\"bold\">graphiti :9105</text>
                        <text x=\"853\" y=\"296\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">entities · relationships</text>
                    </g>
                    <g id=\"n-codebase\">
                        <rect x=\"760\" y=\"320\" width=\"186\" height=\"52\" rx=\"6\" fill=\"#2d332f\" stroke=\"#6d8a78\"/>
                        <text x=\"853\" y=\"340\" text-anchor=\"middle\" fill=\"#9dbaa9\" font-size=\"12\" font-weight=\"bold\">codebase :9106</text>
                        <text x=\"853\" y=\"358\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">code search per project · ≥ 0.68</text>
                    </g>
                    <g id=\"n-falkordb\">
                        <rect x=\"990\" y=\"258\" width=\"170\" height=\"52\" rx=\"6\" fill=\"#2d332f\" stroke=\"#6d8a78\"/>
                        <text x=\"1075\" y=\"278\" text-anchor=\"middle\" fill=\"#9dbaa9\" font-size=\"12\" font-weight=\"bold\">falkordb :9101</text>
                        <text x=\"1075\" y=\"296\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">graph engine (Cypher)</text>
                    </g>

                    <line x1=\"450\" y1=\"250\" x2=\"525\" y2=\"222\" stroke=\"#6d8a78\" stroke-width=\"2\" marker-end=\"url(#ahg)\"/>
                    <line x1=\"450\" y1=\"266\" x2=\"525\" y2=\"284\" stroke=\"#6d8a78\" stroke-width=\"2\" marker-end=\"url(#ahg)\"/>
                    <line x1=\"450\" y1=\"282\" x2=\"525\" y2=\"346\" stroke=\"#6d8a78\" stroke-width=\"2\" marker-end=\"url(#ahg)\"/>
                    <line x1=\"716\" y1=\"214\" x2=\"755\" y2=\"216\" stroke=\"#6d8a78\" stroke-width=\"2\" marker-end=\"url(#ahg)\"/>
                    <line x1=\"716\" y1=\"284\" x2=\"755\" y2=\"284\" stroke=\"#6d8a78\" stroke-width=\"2\" marker-end=\"url(#ahg)\"/>
                    <line x1=\"716\" y1=\"346\" x2=\"755\" y2=\"346\" stroke=\"#6d8a78\" stroke-width=\"2\" marker-end=\"url(#ahg)\"/>
                    <line x1=\"946\" y1=\"284\" x2=\"985\" y2=\"284\" stroke=\"#6d8a78\" stroke-width=\"2\" marker-end=\"url(#ahg)\"/>

                    <line x1=\"875\" y1=\"144\" x2=\"875\" y2=\"191\" stroke=\"#6b6480\" stroke-width=\"1.5\" stroke-dasharray=\"5,4\"/>
                    <text x=\"866\" y=\"186\" text-anchor=\"end\" fill=\"#9990b0\" font-size=\"10\">embeddings for every backend</text>

                    <text x=\"20\" y=\"410\" fill=\"#a6adb7\" font-size=\"13\" font-weight=\"bold\">ACCESS · USER INTERFACES</text>
                    <g id=\"n-gate\">
                        <rect x=\"20\" y=\"424\" width=\"210\" height=\"56\" rx=\"6\" fill=\"#2f343c\" stroke=\"#6b7684\"/>
                        <text x=\"125\" y=\"444\" text-anchor=\"middle\" fill=\"#e3e6ea\" font-size=\"12\" font-weight=\"bold\">ui-gate (nginx)</text>
                        <text x=\"125\" y=\"460\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">one login for every web port</text>
                        <text x=\"125\" y=\"474\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"9\">9200 · 9000 · 8002 · 9100–9111 · 7777</text>
                    </g>
                    <g id=\"n-dashboard\">
                        <rect x=\"250\" y=\"424\" width=\"200\" height=\"56\" rx=\"6\" fill=\"#2f343c\" stroke=\"#6b7684\"/>
                        <text x=\"350\" y=\"444\" text-anchor=\"middle\" fill=\"#e3e6ea\" font-size=\"12\" font-weight=\"bold\">stack-dashboard :9200</text>
                        <text x=\"350\" y=\"460\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">status · projects · live trace</text>
                        <text x=\"350\" y=\"474\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"9\">you are here</text>
                    </g>
                    <g id=\"n-codegraph\">
                        <rect x=\"530\" y=\"424\" width=\"186\" height=\"56\" rx=\"6\" fill=\"#2d332f\" stroke=\"#6d8a78\"/>
                        <text x=\"623\" y=\"444\" text-anchor=\"middle\" fill=\"#9dbaa9\" font-size=\"12\" font-weight=\"bold\">code graph :7777</text>
                        <text x=\"623\" y=\"460\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">codebase-memory-mcp UI</text>
                        <text x=\"623\" y=\"474\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"9\">a site's projects</text>
                    </g>
                    <g id=\"n-openmemory\">
                        <rect x=\"760\" y=\"424\" width=\"186\" height=\"56\" rx=\"6\" fill=\"#2d332f\" stroke=\"#6d8a78\"/>
                        <text x=\"853\" y=\"444\" text-anchor=\"middle\" fill=\"#9dbaa9\" font-size=\"12\" font-weight=\"bold\">OpenMemory :9111</text>
                        <text x=\"853\" y=\"460\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">mem0's UI · local models</text>
                        <text x=\"853\" y=\"474\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"9\">its own store</text>
                    </g>
                    <g id=\"n-gitea\">
                        <rect x=\"990\" y=\"424\" width=\"170\" height=\"56\" rx=\"6\" fill=\"#2f343c\" stroke=\"#6b7684\"/>
                        <text x=\"1075\" y=\"444\" text-anchor=\"middle\" fill=\"#e3e6ea\" font-size=\"12\" font-weight=\"bold\">Gitea :3000</text>
                        <text x=\"1075\" y=\"460\" text-anchor=\"middle\" fill=\"#bfc8c1\" font-size=\"10\">the code graph</text>
                        <text x=\"1075\" y=\"474\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"9\">code · a site's service</text>
                    </g>

                    <text x=\"20\" y=\"512\" fill=\"#a6adb7\" font-size=\"13\" font-weight=\"bold\">FEDERATION · TWO DGX SPARK</text>
                    <text x=\"1160\" y=\"512\" text-anchor=\"end\" fill=\"#969ca5\" font-size=\"10\" id=\"fed-updated\">live from vllm-proxy /federation and /stats</text>

                    <g id=\"fed-a\">
                        <rect x=\"20\" y=\"526\" width=\"400\" height=\"236\" rx=\"8\" fill=\"#272b31\" stroke=\"#8fb3d9\" stroke-width=\"2\"/>
                        <text x=\"36\" y=\"548\" fill=\"#8fb3d9\" font-size=\"13\" font-weight=\"bold\">this node</text>
                    </g>
                    <rect x=\"35\" y=\"562\" width=\"370\" height=\"44\" rx=\"6\" fill=\"#323841\" stroke=\"#6b7684\"/>
                    <text x=\"50\" y=\"580\" fill=\"#e3e6ea\" font-size=\"12\" font-weight=\"bold\">Qwen3-Coder-Next</text>
                    <text x=\"50\" y=\"597\" fill=\"#969ca5\" font-size=\"10\">2 slots · 1 lent to DGX-B</text>
                    <text x=\"395\" y=\"590\" text-anchor=\"end\" fill=\"#ccd1d8\" font-size=\"11\" id=\"fed-a-coder\">…</text>
                    <rect x=\"35\" y=\"614\" width=\"370\" height=\"44\" rx=\"6\" fill=\"#323841\" stroke=\"#6b7684\"/>
                    <text x=\"50\" y=\"632\" fill=\"#e3e6ea\" font-size=\"12\" font-weight=\"bold\">nomic-embed-text</text>
                    <text x=\"50\" y=\"649\" fill=\"#969ca5\" font-size=\"10\">memory and routing need it here · never lent</text>
                    <rect x=\"35\" y=\"666\" width=\"370\" height=\"44\" rx=\"6\" fill=\"#2f2c26\" stroke=\"#c9a45a\" stroke-dasharray=\"6,4\"/>
                    <text x=\"50\" y=\"684\" fill=\"#d8b872\" font-size=\"12\" font-weight=\"bold\">Qwen2.5-VL-7B-Instruct</text>
                    <text x=\"50\" y=\"701\" fill=\"#969ca5\" font-size=\"10\">not loaded here: no memory left beside the coder</text>
                    <text x=\"36\" y=\"744\" fill=\"#969ca5\" font-size=\"10\" id=\"fed-a-state\">…</text>

                    <g id=\"fed-b\">
                        <rect x=\"760\" y=\"526\" width=\"400\" height=\"236\" rx=\"8\" fill=\"#272b31\" stroke=\"#c9a45a\" stroke-width=\"2\"/>
                        <text x=\"776\" y=\"548\" fill=\"#d8b872\" font-size=\"13\" font-weight=\"bold\">a peer node</text>
                    </g>
                    <rect x=\"775\" y=\"562\" width=\"370\" height=\"44\" rx=\"6\" fill=\"#323841\" stroke=\"#6b7684\"/>
                    <text x=\"790\" y=\"580\" fill=\"#e3e6ea\" font-size=\"12\" font-weight=\"bold\">Qwen3-Coder-Next</text>
                    <text x=\"790\" y=\"597\" fill=\"#969ca5\" font-size=\"10\" id=\"fed-b-coder-lend\">2 slots · 1 lent to DGX-A</text>
                    <text x=\"1135\" y=\"590\" text-anchor=\"end\" fill=\"#ccd1d8\" font-size=\"11\" id=\"fed-b-coder\">…</text>
                    <rect x=\"775\" y=\"614\" width=\"370\" height=\"44\" rx=\"6\" fill=\"#2b2e33\" stroke=\"#4a515b\" stroke-dasharray=\"4,4\"/>
                    <text x=\"790\" y=\"632\" fill=\"#969ca5\" font-size=\"12\">no embedder · no memory stack</text>
                    <text x=\"790\" y=\"649\" fill=\"#7d838c\" font-size=\"10\">only models: room for both beside the coder</text>
                    <rect x=\"775\" y=\"666\" width=\"370\" height=\"44\" rx=\"6\" fill=\"#323841\" stroke=\"#c9a45a\"/>
                    <text x=\"790\" y=\"684\" fill=\"#d8b872\" font-size=\"12\" font-weight=\"bold\">Qwen2.5-VL-7B-Instruct</text>
                    <text x=\"790\" y=\"701\" fill=\"#969ca5\" font-size=\"10\" id=\"fed-b-vision-lend\">runs here · 1 slot lent to DGX-A</text>
                    <text x=\"776\" y=\"744\" fill=\"#969ca5\" font-size=\"10\" id=\"fed-b-state\">…</text>

                    <text x=\"590\" y=\"568\" text-anchor=\"middle\" fill=\"#c9a45a\" font-size=\"10\">coder overflow, when A's 2 slots are busy</text>
                    <line x1=\"420\" y1=\"576\" x2=\"755\" y2=\"576\" stroke=\"#c9a45a\" stroke-width=\"2\" stroke-dasharray=\"6,4\" marker-end=\"url(#ahf)\"/>
                    <text x=\"590\" y=\"592\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"10\" id=\"fed-sent\">…</text>
                    <text x=\"590\" y=\"614\" text-anchor=\"middle\" fill=\"#c9a45a\" font-size=\"10\">coder overflow, when B's 2 slots are busy</text>
                    <line x1=\"760\" y1=\"622\" x2=\"425\" y2=\"622\" stroke=\"#c9a45a\" stroke-width=\"2\" stroke-dasharray=\"6,4\" marker-end=\"url(#ahf)\"/>
                    <text x=\"590\" y=\"638\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"10\" id=\"fed-recv\">…</text>
                    <text x=\"590\" y=\"680\" text-anchor=\"middle\" fill=\"#d8b872\" font-size=\"10\">every vision request (placed on DGX-B)</text>
                    <line x1=\"405\" y1=\"688\" x2=\"770\" y2=\"688\" stroke=\"#c9a45a\" stroke-width=\"2.5\" marker-end=\"url(#ahf)\"/>
                    <text x=\"590\" y=\"704\" text-anchor=\"middle\" fill=\"#ccd1d8\" font-size=\"10\" id=\"fed-placed\">…</text>
                    <text x=\"590\" y=\"736\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"9\">token-authenticated · through each DGX's ui-gate :8002</text>
                    <text x=\"590\" y=\"750\" text-anchor=\"middle\" fill=\"#969ca5\" font-size=\"9\">a peer request runs at priority 1 · local agents first</text>

                    <text x=\"20\" y=\"802\" fill=\"#a6adb7\" font-size=\"12\" font-weight=\"bold\">HOW A REQUEST FLOWS</text>
                    <text x=\"20\" y=\"824\" fill=\"#ccd1d8\" font-size=\"11\">1. An agent POSTs to pearl-erl with its token. The cwd line in the system prompt is the project; the token must be allowed for it.</text>
                    <text x=\"20\" y=\"843\" fill=\"#ccd1d8\" font-size=\"11\">2. pearl embeds the latest message a human wrote and takes the route whose closest example matches it (or none: then no memory).</text>
                    <text x=\"20\" y=\"862\" fill=\"#ccd1d8\" font-size=\"11\">3. It reads that route's store through hybrid-memory-proxy (the coding route also searches the project's own code) and injects only what clears the relevance floor.</text>
                    <text x=\"20\" y=\"881\" fill=\"#ccd1d8\" font-size=\"11\">4. vllm-proxy admits it by priority and slots. If both slots are busy it runs on the other DGX's lent slot; a vision request always runs on DGX-B.</text>
                    <text x=\"20\" y=\"900\" fill=\"#ccd1d8\" font-size=\"11\">5. After the final answer, the turn is written back (a task, or facts to mem0), never a reply that only calls tools.</text>
                    <text x=\"20\" y=\"928\" fill=\"#969ca5\" font-size=\"11\">Solid blue = inference path. Solid green = memory path. Dashed purple = embeddings. Dashed amber = the other DGX.</text>
                    <text x=\"20\" y=\"947\" fill=\"#969ca5\" font-size=\"11\">Every GPU call, embeddings included, is admitted by vllm-proxy's scheduler; the web ports other than pearl's pass the ui-gate login.</text>
                </svg>
            </div>
            <div id=\"arch-legend\" class=\"info-box\" style=\"margin-top:12px;\">Loading live status…</div>
            <div class=\"info-box\" style=\"margin-top:12px;\">
                <b style=\"color:var(--accent);\">Federation test</b>
                <p style=\"margin:6px 0;opacity:0.85;\">Sends real requests to this DGX's vllm-proxy, all at once: Coder requests (this DGX runs 2 at a time, so the rest should run on DGX-B) and one image for the vision model, which runs only on DGX-B. Each request is traced, and <i>ran on</i> is what vllm-proxy recorded for it. Takes 10–40 s.</p>
                <label>Coder requests <select id=\"fed-test-n\"><option>2</option><option selected>3</option><option>4</option><option>5</option><option>6</option></select></label>
                <button id=\"fed-test-btn\" onclick=\"runFederationTest()\" style=\"margin-left:8px;\">Run federation test</button>
                <div id=\"fed-test-out\" style=\"margin-top:10px;\"></div>
            </div>
        </div>

        <!-- vLLM Proxy Tab -->
        <div class=\"tab-content\" id=\"vllmproxy\">
            <div class=\"graph-info\">
                <h3>⚡ vLLM Proxy</h3>
                <p>The single admission point for GPU work: generation, classification and embeddings all queue here. Nothing else in the stack is allowed to reach a model directly.</p>
            </div>
            <div class=\"graph-controls\"><button onclick=\"loadVllmProxy()\">Refresh</button></div>
            <div id=\"vp-body\" style=\"margin-top:15px;\">Loading…</div>
        </div>

        <!-- Alerts Tab — alerts the DGXs pass to each other (vllm_federation_alerts; no outside service) -->
        <div class=\"tab-content\" id=\"alerts\">
            <div class=\"graph-info\">
                <h3>🔔 Alerts</h3>
                <p>Alerts this DGX raised or received from its partner DGXs. Peers watch each other: a DGX silent for 5 minutes, a model down for 5 minutes, a charter mismatch. Each DGX also reports its own events. Messages between DGXs are encrypted for the receiver and signed by the sender; no outside service is involved. One event seen by several DGXs is one incident. Acknowledging only clears the unread count here.</p>
            </div>
            <div class=\"graph-controls\">
                <label><input type=\"checkbox\" id=\"alerts-open-only\" onchange=\"loadAlerts()\"> open only</label>
                <button onclick=\"loadAlerts()\">Refresh</button>
                <button onclick=\"ackAlerts(null)\">Acknowledge all</button>
                <span id=\"alerts-summary\" style=\"opacity:0.75;font-size:0.9em;\"></span>
            </div>
            <div id=\"alerts-body\" style=\"margin-top:15px;\">Loading…</div>
        </div>

        <!-- Reachable Tab — relay cards and routes to DGXs never paired with (docs/RELAY-DESIGN.md; shadow) -->
        <div class=\"tab-content\" id=\"reachable\">
            <div class=\"graph-info\">
                <h3>🛰️ Reachable DGXs</h3>
                <p>DGXs this one could reach through its partners, without pairing with them: each named by its relay card, signed by its own key and its owner, with the charter it accepted and what its owner consented to. Shadow only: nothing is relayed yet (docs/RELAY-DESIGN.md, R1). The owner's consent: <code>maintenance/federation.sh relay consent</code>.</p>
            </div>
            <div class=\"graph-controls\"><button onclick=\"loadReachable()\">Refresh</button></div>
            <div id=\"reachable-body\" style=\"margin-top:15px;\">Loading…</div>
        </div>

        <!-- Ledger Tab — credits given to and received from each DGX (sharing between owners) -->
        <div class=\"tab-content\" id=\"ledger\">
            <div class=\"graph-info\">
                <h3>⚖️ Federation ledger</h3>
                <p>Work each DGX did for the other, in credits: (prompt tokens × weight + generated tokens × weight) × the model's weight, from vLLM's own counts. Both sides count every request; the peer's own count is shown beside this one, and they should agree. Counting only: nothing is decided on it yet (docs/FEDERATION.md, Sharing between owners).</p>
            </div>
            <div class=\"graph-controls\"><button onclick=\"loadLedger()\">Refresh</button></div>
            <div id=\"ledger-body\" style=\"margin-top:15px;\">Loading…</div>
        </div>

        <!-- Federation simulation Tab — a burst of demand across 10…1000 independent DGXs, four designs -->
        <div class=\"tab-content\" id=\"fedtasks\">
            <div class=\"info-box\">
                <h2>Federation tasks</h2>
                <p style=\"color:var(--text-dim);font-size:0.9em;\">Tasks of this node's applications (run here or sent to a peer) and tasks other nodes send here, with the controls: cancel, applications and their tokens, which peers may send tasks, limits, images. Served by this node's task runner (fed_tasks_otp) through the gate's owner port :9230, for the operator's login only. <a id=\"ft-open\" href=\"#\" target=\"_blank\" rel=\"noopener\">Open in its own tab</a></p>
            </div>
            <iframe id=\"ft-frame\" src=\"about:blank\" style=\"width:100%;height:calc(100vh - 230px);min-height:620px;margin-top:12px;border:1px solid var(--border);border-radius:4px;background:#22262c;\"></iframe>
        </div>

        <div class=\"tab-content\" id=\"owner\">
            <div class=\"info-box\">
                <h2>Owner</h2>
                <p style=\"color:var(--text-dim);font-size:0.9em;\">What only this node's owner decides: the owner key, endorsing and serving the release this node passes on, collecting partners' endorsements. Signed in your browser with your owner key; the passphrase never leaves it. Served by the owner agent (owner_agent_otp) through the gate's :9240 over HTTPS, in its own tab: browsers give their crypto only to secure pages, and do not pass this dashboard's login into a secure frame. The first time, the browser warns about the certificate: it is this node's own (its fingerprint is the one you compare when joining); accept it. <a id=\"ow-open\" href=\"#\" target=\"_blank\" rel=\"noopener\">Open it</a></p>
            </div>
            <p style=\"margin-top:14px;\"><a id=\"ow-open2\" href=\"#\" target=\"_blank\" rel=\"noopener\" style=\"display:inline-block;padding:10px 18px;border:1px solid var(--accent);border-radius:4px;color:var(--accent);font-weight:600;text-decoration:none;\">Open the Owner page (HTTPS) &#8599;</a></p>
        </div>

        <div class=\"tab-content\" id=\"fedsim\">
            <div class=\"graph-info\">
                <h3>🕸️ Federation simulation</h3>
                <p>What happens when DGXs suddenly need more slots, in a federation of independent owners where each DGX knows only the DGXs it paired with. A random network (each owner pairs with their nearest owners, some also with one far away; 2–4 slots per DGX, normal lending 1–2) runs the same demand through four designs. <b>Today</b>: direct peers lend what they normally lend. <b>Urgent signal</b>: direct peers also open their emergency reserve. <b>Backfill</b>: the signal travels further; a direct peer's own new work goes to its peers, and the slots that frees go to the requester, so prompts only ever reach DGXs their owner paired with. <b>Relay</b>: DGXs further away serve the requester's requests through the path, so its prompts reach DGXs it never paired with. Simulated in this page only; the real federation is not touched.</p>
            </div>
            <div class=\"graph-controls\">
                <label>DGXs <select id=\"fs-n\" onchange=\"fedSim.run()\"><option>10</option><option selected>100</option><option>1000</option></select></label>
                <label>Pairings per DGX <select id=\"fs-deg\" onchange=\"fedSim.run()\"><option>2</option><option>3</option><option selected>4</option><option>6</option><option>8</option></select></label>
                <label>Long-distance pairings <select id=\"fs-long\" onchange=\"fedSim.run()\"><option value=\"0\">none</option><option value=\"10\">10%</option><option value=\"25\" selected>25%</option><option value=\"50\">50%</option></select></label>
                <label>Load <select id=\"fs-load\" onchange=\"fedSim.run()\"><option value=\"30\">low (30%)</option><option value=\"60\" selected>medium (60%)</option><option value=\"85\">high (85%)</option></select></label>
                <label>Who needs more <select id=\"fs-scenario\" onchange=\"fedSim.run()\"><option value=\"one\" selected>one DGX</option><option value=\"regional\">regional peak (10%, neighbours)</option><option value=\"global\">global peak (10%, anywhere)</option></select></label>
                <label>Extra slots each <select id=\"fs-need\" onchange=\"fedSim.run()\"><option>2</option><option selected>4</option><option>8</option><option>16</option></select></label>
                <label>Emergency reserve per DGX <select id=\"fs-reserve\" onchange=\"fedSim.run()\"><option>0</option><option selected>1</option><option>2</option><option>4</option></select></label>
                <label>Hop limit <select id=\"fs-hops\" onchange=\"fedSim.run()\"><option>1</option><option>2</option><option>3</option><option selected>4</option><option>5</option><option>6</option><option>8</option><option>10</option><option>15</option><option>20</option></select></label>
            </div>
            <div class=\"graph-controls\" style=\"margin-top:8px;\">
                <label>Map shows <select id=\"fs-mode\" onchange=\"fedSim.redraw()\"><option value=\"today\">Today (1 hop)</option><option value=\"signal1\">Urgent signal, direct peers</option><option value=\"backfill\" selected>Signal + backfill</option><option value=\"relay\">Relay</option></select></label>
                <label>Signal <select id=\"fs-anim\"><option value=\"expanding\" selected>expanding search</option><option value=\"guided\">guided by capacity</option></select></label>
                <label>Pace <select id=\"fs-speed\"><option value=\"stage3\" selected>3 s per search stage</option><option value=\"stage6\">6 s per search stage</option><option value=\"x20\">real latency × 20</option><option value=\"x5\">real latency × 5</option></select></label>
                <button onclick=\"fedSim.play()\">▶ Play the signal</button>
                <button onclick=\"fedSim.stop()\">■ Stop</button>
                <button onclick=\"fedSim.newNetwork()\">New random network</button>
                <button onclick=\"fedSim.sweepHops()\">Sweep hop limit</button>
                <button onclick=\"fedSim.compareSizes()\">Compare 10 / 100 / 1000</button>
                <span id=\"fs-hop\" style=\"opacity:0.7;font-size:0.88em;\"></span>
            </div>
            <div class=\"info-box\" id=\"fs-summary\" style=\"margin-top:12px;\"></div>
            <canvas id=\"fs-canvas\" style=\"width:100%;display:block;margin-top:10px;border:1px solid var(--border);border-radius:6px;\"></canvas>
            <div style=\"display:flex;flex-wrap:wrap;gap:14px;margin-top:6px;font-size:0.88em;opacity:0.85;\">
                <span><span style=\"color:var(--err);\">●</span> needs more</span>
                <span><span style=\"color:var(--ok);\">●</span> direct peer lending</span>
                <span><span style=\"color:var(--accent);\">●</span> backfill (takes a peer's own work)</span>
                <span><span style=\"color:var(--warn);\">●</span> relay (serves a DGX it never paired with)</span>
                <span><span style=\"color:var(--text-dim);\">○</span> signal reached, nothing to give</span>
                <span><span style=\"color:#ffffff;\">•</span> signal on its way · <span style=\"color:var(--ok);\">•</span> offer coming back</span>
                <span style=\"opacity:0.7;\">10 DGXs: labels show busy/total slots</span>
            </div>
            <div class=\"info-box\" style=\"margin-top:12px;overflow-x:auto;\"><b style=\"color:var(--accent);\">This network, four designs</b><div id=\"fs-table\" style=\"margin-top:8px;\"></div></div>
            <div class=\"info-box\" style=\"margin-top:12px;overflow-x:auto;\"><b style=\"color:var(--accent);\">By hop limit</b><div id=\"fs-sweep\" style=\"margin-top:8px;opacity:0.8;\">Press “Sweep hop limit”.</div></div>
            <div class=\"info-box\" style=\"margin-top:12px;overflow-x:auto;\"><b style=\"color:var(--accent);\">By size</b><div id=\"fs-sizes\" style=\"margin-top:8px;opacity:0.8;\">Press “Compare 10 / 100 / 1000”.</div></div>
            <div class=\"info-box\" style=\"margin-top:12px;opacity:0.85;font-size:0.9em;line-height:1.5;\">
                <b style=\"color:var(--accent);\">Assumptions</b> — A pairing's latency is 5 ms plus its distance (the map is ~150 ms across): owners in one region are a few ms apart, other clusters are reached over the long pairings. <b>Regional first</b>: lenders are taken nearest (lowest path latency) first, within the hop limit. <b>Expanding search</b>: the signal floods up to a 20 ms radius, and the radius doubles (40, 80, … ms) only while demand is unmet, each stage waiting for its answers; every DGX in the radius passes it once to all its peers but the sender. <b>Guided</b>: each DGX tells its peers, in the 5 s poll it already makes, how many free slots are reachable through it, so a request goes straight to where capacity is (2 messages per hop of each path). Backfill moves work hop by hop, so its chains avoid DGXs that are asking themselves, and it adds ~10 s: a peer's running requests finish before their slots are free. A relayed request pays its extra latency on every request. Requesters lend nothing while they ask. Each DGX decides from what its peers tell it; there is no central view in any design.
            </div>
        </div>

        <!-- Memory Proxy Tab -->
        <div class=\"tab-content\" id=\"memproxy\">
            <div class=\"graph-info\">
                <h3>🎯 Hybrid Memory Proxy</h3>
                <p>One add/search contract fanned out to six backends. Each is probed live below, so a backend that is up but not answering shows here rather than silently degrading a request.</p>
            </div>
            <div class=\"graph-controls\"><button onclick=\"loadMemProxy()\">Re-probe</button></div>
            <div id=\"mp-body\" style=\"margin-top:15px;\">Loading…</div>
        </div>

        <!-- Graph Tab — graphiti rendered as an actual graph -->
        <div class=\"tab-content\" id=\"graphview\">
            <div class=\"graph-info\">
                <h3>Knowledge Graph — graphiti / FalkorDB</h3>
                <p>Entities and the relationships between them, drawn as a graph. This is the one backend whose value is the structure rather than the text, so a list would hide the point. Drag to rearrange; scroll to zoom.</p>
            </div>
            <div class=\"graph-controls\">
                <button onclick=\"loadGraphView()\">Reload</button>
                <button onclick=\"fitGraph()\">Fit view</button>
                <a href=\"#\" id=\"fdb-link\" target=\"_blank\" rel=\"noopener\" style=\"margin-left:8px;\">Open FalkorDB Browser &rarr;</a>
            </div>
            <div id=\"gv-summary\" class=\"info-box\" style=\"margin-top:12px;\">Loading…</div>
            <div id=\"gv-canvas\" class=\"graph-canvas\"></div>
        </div>

        <!-- LightRAG's own WebUI, embedded -->
        <div class=\"tab-content\" id=\"lightragui\">
            <div class=\"graph-info\">
                <h3>LightRAG — upstream WebUI</h3>
                <p>The project's own interface, embedded: knowledge-graph explorer, document manager and retrieval playground. Its LLM and embeddings are pointed at vllm-proxy, so it uses the same scheduler as everything else here.</p>
            </div>
            <div class=\"graph-controls\">
                <a id=\"lr-open\" href=\"#\" target=\"_blank\" rel=\"noopener\">Open in a new tab &rarr;</a>
                <span style=\"color:var(--text-faint);font-size:0.85em;\">graph is empty until documents are ingested</span>
            </div>
            <iframe id=\"lr-frame\" src=\"about:blank\" style=\"width:100%;height:calc(100vh - 260px);min-height:560px;margin-top:12px;border:1px solid var(--border);border-radius:4px;background:#fff;\"></iframe>
        </div>

        <!-- codebase-memory-mcp's embedded HTTP UI -->
        <div class=\"tab-content\" id=\"cbmui\">
            <div class=\"graph-info\">
                <h3>codebase-memory-mcp — embedded UI</h3>
                <p>Its own interface, with the code-structure graph. This one runs on the host rather than in this compose project, so the tab probes for it first and only embeds once it answers.</p>
            </div>
            <div class=\"graph-controls\">
                <button onclick=\"loadCbmUi()\">Probe again</button>
                <a id=\"cbm-open\" href=\"#\" target=\"_blank\" rel=\"noopener\">Open in a new tab &rarr;</a>
            </div>
            <div id=\"cbm-status\" class=\"info-box\" style=\"margin-top:12px;\">Probing…</div>
            <iframe id=\"cbm-frame\" src=\"about:blank\" style=\"width:100%;height:calc(100vh - 300px);min-height:520px;margin-top:12px;border:1px solid var(--border);border-radius:4px;background:#fff;display:none;\"></iframe>
        </div>

        <!-- Letta's own ADE, embedded -->
        <div class=\"tab-content\" id=\"lettaui\">
            <div class=\"graph-info\">
                <h3>Letta — Agent Development Environment</h3>
                <p>The self-hosted Letta server's own interface: agents, their memory blocks, and the message history behind them. Pinned to 0.11.7 — <code>letta:latest</code> is now a CLI for the cloud product, not this server.</p>
            </div>
            <div class=\"graph-controls\">
                <a id=\"le-open\" href=\"#\" target=\"_blank\" rel=\"noopener\">Open in a new tab &rarr;</a>
                <span style=\"color:var(--text-faint);font-size:0.85em;\">LLM and embeddings routed through vllm-proxy</span>
            </div>
            <iframe id=\"le-frame\" src=\"about:blank\" style=\"width:100%;height:calc(100vh - 260px);min-height:560px;margin-top:12px;border:1px solid var(--border);border-radius:4px;background:#fff;\"></iframe>
        </div>

        <!-- mem0 OpenMemory UI, embedded -->
        <div class=\"tab-content\" id=\"mem0ui\">
            <div class=\"graph-info\">
                <h3>mem0 — OpenMemory</h3>
                <p>mem0's own dashboard: stored memories, the apps that created them, and per-memory access history. Backed by its own Qdrant instance, deliberately separate from the other backends' storage.</p>
            </div>
            <div class=\"graph-controls\">
                <a id=\"om-open\" href=\"#\" target=\"_blank\" rel=\"noopener\">Open in a new tab &rarr;</a>
                <a id=\"om-api\" href=\"#\" target=\"_blank\" rel=\"noopener\" style=\"margin-left:12px;\">API docs &rarr;</a>
            </div>
            <iframe id=\"om-frame\" src=\"about:blank\" style=\"width:100%;height:calc(100vh - 260px);min-height:560px;margin-top:12px;border:1px solid var(--border);border-radius:4px;background:#fff;\"></iframe>
        </div>

        <!-- FalkorDB's own browser, embedded -->
        <div class=\"tab-content\" id=\"falkorui\">
            <div class=\"graph-info\">
                <h3>FalkorDB — upstream Browser</h3>
                <p>The vendor's graph explorer: Cypher against the <code>graphiti</code> graph, drawn as a graph.</p>
            </div>
            <div class=\"info-box\" style=\"margin-top:12px;\">
                <b>This one cannot be embedded here.</b>
                <div style=\"color:var(--text-dim);margin-top:6px;line-height:1.6;\">
                    FalkorDB Browser sends <code>X-Frame-Options: DENY</code> and
                    <code>frame-ancestors 'none'</code> — it refuses to run inside a frame,
                    deliberately. An iframe would just sit blank and look broken, so it opens
                    in its own tab instead. Everything else here is embedded in place.
                </div>
                <div style=\"margin-top:14px;\">
                    <a id=\"fb-open\" href=\"#\" target=\"_blank\" rel=\"noopener\"
                       style=\"display:inline-block;padding:9px 16px;border:1px solid var(--accent-dim);border-radius:3px;\">
                       Open FalkorDB Browser &rarr;</a>
                </div>
                <div style=\"color:var(--text-faint);font-size:0.85em;margin-top:12px;\">
                    Connect it to <code>falkordb:6379</code> and query the <code>graphiti</code> graph.
                    The Graph tab renders the same data inline if you just want to look at it.
                </div>
            </div>
        </div>

        <!-- Documents Tab — lightrag corpus -->
        <div class=\"tab-content\" id=\"docsview\">
            <div class=\"graph-info\">
                <h3>Document Corpus — lightrag</h3>
                <p>Ingested documents and how they were chunked. Bars show chunks per document, since chunk count is what determines retrieval granularity. Search returns the passage that would actually be injected.</p>
            </div>
            <div class=\"graph-controls\">
                <input id=\"dv-query\" type=\"text\" placeholder=\"Search the corpus…\" style=\"width:340px;\">
                <button onclick=\"searchDocs()\">Search</button>
                <button onclick=\"loadDocsView()\">Reload</button>
            </div>
            <div id=\"dv-summary\" class=\"info-box\" style=\"margin-top:12px;\">Loading…</div>
            <div id=\"dv-list\"></div>
            <div id=\"dv-results\"></div>
        </div>

        <!-- Code Index Tab — codebase-memory -->
        <div class=\"tab-content\" id=\"codeview\">
            <div class=\"graph-info\">
                <h3>Code Index — codebase-memory</h3>
                <p>What of the repository is actually indexed, by file. Secret-bearing files are excluded by the indexer, so their absence here is the exclusion working, not a gap. Search returns file:line anchored snippets.</p>
            </div>
            <div class=\"graph-controls\">
                <input id=\"cv-query\" type=\"text\" placeholder=\"Search code…\" style=\"width:340px;\">
                <button onclick=\"searchCode()\">Search</button>
                <button onclick=\"loadCodeView()\">Reload</button>
                <button onclick=\"reindexCode()\">Re-index</button>
            </div>
            <div id=\"cv-summary\" class=\"info-box\" style=\"margin-top:12px;\">Loading…</div>
            <div id=\"cv-files\"></div>
            <div id=\"cv-results\"></div>
        </div>

        <!-- Trajectories Tab — trajrag -->
        <div class=\"tab-content\" id=\"trajview\">
            <div class=\"graph-info\">
                <h3>Execution Trajectories — trajrag</h3>
                <p>vLLM-proxy's own memory: what an agent actually did, step by step. Failed steps are marked — a trajectory is most useful when it shows what did not work.</p>
            </div>
            <div class=\"graph-controls\"><button onclick=\"loadTrajView()\">Reload</button></div>
            <div id=\"tv-summary\" class=\"info-box\" style=\"margin-top:12px;\">Loading…</div>
            <div id=\"tv-list\"></div>
        </div>

        <!-- Tests Tab -->
        <!-- Live Trace Tab — one request, step by step, across every component.
             Events come from pearl-erl, vllm-proxy and hybrid-memory-proxy via
             /api/trace/event (stack_dashboard_traces). -->
        <div class=\"tab-content\" id=\"livetrace\">
            <style>
                .lt-layout { display: grid; grid-template-columns: 290px 1fr; gap: 14px; margin-top: 14px; }
                @media (max-width: 900px) { .lt-layout { grid-template-columns: 1fr; } }
                .lt-item { padding: 6px 8px; border: 1px solid var(--border); border-radius: 3px;
                           margin-bottom: 6px; cursor: pointer; font-size: 0.82em; }
                .lt-item:hover { border-color: var(--border-lt); }
                .lt-item.sel { border-color: var(--accent-dim); background: var(--panel); }
                .lt-dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%;
                          margin-right: 6px; background: var(--text-faint); }
                /* State colours for this page only: saturated so running /
                   done / failed read at a glance, unlike the muted theme. */
                #livetrace { --lt-ok: #3fb950; --lt-ok-bg: rgba(63, 185, 80, 0.22); --lt-ok-text: #56d364;
                             --lt-err: #f85149; --lt-err-bg: rgba(248, 81, 73, 0.24); --lt-err-text: #ff7b72;
                             --lt-run: #58a6ff; --lt-run-bg: rgba(88, 166, 255, 0.22); --lt-run-text: #79c0ff;
                             --lt-warn: #e3b341; }
                .lt-running { background: var(--lt-run); }
                .lt-done { background: var(--lt-ok); }
                .lt-error { background: var(--lt-err); }
                .lt-stalled { background: var(--lt-warn); }
                .lt-skip { background: transparent; border: 1px dashed var(--text-dim); }
                .lt-fsm { display: inline-block; padding: 2px 8px; border-radius: 10px; margin: 2px 0;
                          border: 1px solid var(--border); font-size: 0.76em; color: var(--text-faint);
                          font-family: var(--mono); }
                .lt-fsm-running { border-color: var(--lt-run); color: var(--lt-run-text);
                                  background: var(--lt-run-bg); font-weight: 600; }
                .lt-fsm-ok { border-color: var(--lt-ok); color: var(--lt-ok-text); background: var(--lt-ok-bg); }
                .lt-fsm-error { border-color: var(--lt-err); color: var(--lt-err-text);
                                background: var(--lt-err-bg); font-weight: 600; }
                .lt-fsm-skip { border-style: dashed; color: var(--text-dim); }
                .lte line { stroke: var(--border-lt); stroke-width: 1.5; }
                .lte line.done { stroke: var(--lt-ok); stroke-width: 3; }
                .lte line.error { stroke: var(--lt-err); stroke-width: 3; }
                .lte line.active { stroke: var(--lt-run); stroke-width: 3; stroke-dasharray: 7 5;
                                   animation: ltflow 0.7s linear infinite; }
                .lte line.skip { stroke-dasharray: 4 4; }
                .lte text { fill: var(--text-faint); font-size: 10px; font-family: var(--sans); }
                .ltn rect { fill: var(--panel); stroke: var(--border-lt); stroke-width: 1.5; }
                .ltn text { fill: var(--text); font-size: 13px; font-family: var(--sans); }
                .ltn text.sub { fill: var(--text-dim); font-size: 11px; }
                .ltn.active rect { fill: var(--lt-run-bg); stroke: var(--lt-run); stroke-width: 4;
                                   animation: ltpulse 1s ease-in-out infinite; }
                .ltn.done rect { fill: var(--lt-ok-bg); stroke: var(--lt-ok); stroke-width: 3; }
                .ltn.error rect { fill: var(--lt-err-bg); stroke: var(--lt-err); stroke-width: 4; }
                .ltn.skip rect { stroke: var(--text-dim); stroke-dasharray: 6 4; }
                .ltn.active text.sub { fill: var(--lt-run-text); }
                .ltn.done text.sub { fill: var(--lt-ok-text); }
                .ltn.error text.sub { fill: var(--lt-err-text); }
                @keyframes ltpulse { 0%, 100% { stroke-opacity: 1; } 50% { stroke-opacity: 0.35; } }
                @keyframes ltflow { to { stroke-dashoffset: -24; } }
            </style>
            <div class=\"graph-info\">
                <h3>🔬 Live Trace</h3>
                <p>Follow one request through the system step by step. While trace mode is on, pearl traces every request, yours or an agent's; a test request sent from here is always traced. The graph highlights the node the request is at, the state bar shows where it is in the flow, and the table lists every step with its status and time.</p>
            </div>
            <div class=\"graph-controls\">
                <span id=\"lt-mode\" class=\"pill\">trace mode: ...</span>
                <button onclick=\"setTraceMode(30)\">Trace all requests for 30 min</button>
                <button onclick=\"setTraceMode(0)\">Turn off</button>
                <button onclick=\"clearTraces()\">Clear traces</button>
            </div>
            <div class=\"graph-controls\" style=\"margin-top:10px;\">
                <select id=\"lt-example\" onchange=\"pickTestExample()\" title=\"Fill in an example request\">
                    <option value=\"\">Example…</option>
                    <option value=\"general\">General question (test project)</option>
                    <option value=\"code\">Code question (FVLLMP: code search)</option>
                    <option value=\"plan\">Planning question (FVLLMP)</option>
                </select>
                <select id=\"lt-project\" title=\"The project the test request comes from (its cwd line)\">
                    <option value=\"/fvllmp/trace-test\">Test project (no code index)</option>
                    <option value=\"/home/fvllmp/dgx-spark\">FVLLMP (code search)</option>
                </select>
                <input type=\"text\" id=\"lt-prompt\" value=\"In one sentence: what does a semantic router do?\" style=\"flex:1;min-width:280px;\">
                <label style=\"color:var(--text-dim);font-size:0.86em;\"><input type=\"checkbox\" id=\"lt-write\"> allow memory write</label>
                <button onclick=\"sendTestRequest()\">Send test request</button>
            </div>
            <div class=\"lt-layout\">
                <div>
                    <div class=\"metric-row\">
                        <span class=\"metric-label\">Recent traces</span>
                        <label style=\"font-size:0.82em;color:var(--text-dim);\"><input type=\"checkbox\" id=\"lt-follow\" checked> follow latest</label>
                    </div>
                    <div id=\"lt-list\" style=\"margin-top:6px;\"></div>
                </div>
                <div>
                    <div id=\"lt-state\" class=\"info-box\">No trace selected.</div>
                    <svg id=\"lt-svg\" viewBox=\"0 0 860 300\" style=\"width:100%;height:auto;margin:12px 0;\">
                        <g class=\"lte\">
                            <!-- Each line is named after the node it leads to and takes that node's state colour. -->
                            <line id=\"lt-e-pearl\" x1=\"160\" y1=\"150\" x2=\"200\" y2=\"150\"/>
                            <line id=\"lt-e-embedder\" x1=\"360\" y1=\"138\" x2=\"420\" y2=\"52\"/>
                            <line id=\"lt-e-hmp\" x1=\"360\" y1=\"150\" x2=\"420\" y2=\"150\"/>
                            <line id=\"lt-e-backend\" x1=\"590\" y1=\"150\" x2=\"660\" y2=\"150\"/>
                            <line id=\"lt-e-vproxy\" x1=\"360\" y1=\"162\" x2=\"420\" y2=\"248\"/>
                            <line id=\"lt-e-vllm\" x1=\"590\" y1=\"255\" x2=\"660\" y2=\"255\"/>
                            <text x=\"368\" y=\"92\">classify</text>
                            <text x=\"368\" y=\"143\">memory</text>
                            <text x=\"368\" y=\"215\">forward</text>
                        </g>
                        <g class=\"ltn\" id=\"lt-n-agent\"><rect x=\"20\" y=\"125\" width=\"140\" height=\"50\" rx=\"6\"/>
                            <text x=\"90\" y=\"146\" text-anchor=\"middle\">Client / agent</text>
                            <text class=\"sub\" x=\"90\" y=\"163\" text-anchor=\"middle\">sends, gets the reply</text></g>
                        <g class=\"ltn\" id=\"lt-n-pearl\"><rect x=\"200\" y=\"125\" width=\"160\" height=\"50\" rx=\"6\"/>
                            <text x=\"280\" y=\"146\" text-anchor=\"middle\">pearl-erl :8500</text>
                            <text class=\"sub\" x=\"280\" y=\"163\" text-anchor=\"middle\">semantic router</text></g>
                        <g class=\"ltn\" id=\"lt-n-embedder\"><rect x=\"420\" y=\"22\" width=\"170\" height=\"50\" rx=\"6\"/>
                            <text x=\"505\" y=\"43\" text-anchor=\"middle\">vllm-embedder</text>
                            <text class=\"sub\" x=\"505\" y=\"60\" text-anchor=\"middle\">route embedding</text></g>
                        <g class=\"ltn\" id=\"lt-n-hmp\"><rect x=\"420\" y=\"125\" width=\"170\" height=\"50\" rx=\"6\"/>
                            <text x=\"505\" y=\"146\" text-anchor=\"middle\">hybrid-memory-proxy</text>
                            <text class=\"sub\" x=\"505\" y=\"163\" text-anchor=\"middle\">:9000</text></g>
                        <g class=\"ltn\" id=\"lt-n-backend\"><rect x=\"660\" y=\"125\" width=\"180\" height=\"50\" rx=\"6\"/>
                            <text x=\"750\" y=\"146\" text-anchor=\"middle\">memory backend</text>
                            <text class=\"sub\" id=\"lt-backend-name\" x=\"750\" y=\"163\" text-anchor=\"middle\">not used yet</text></g>
                        <g class=\"ltn\" id=\"lt-n-vproxy\"><rect x=\"420\" y=\"230\" width=\"170\" height=\"50\" rx=\"6\"/>
                            <text x=\"505\" y=\"251\" text-anchor=\"middle\">vllm-proxy :8002</text>
                            <text class=\"sub\" x=\"505\" y=\"268\" text-anchor=\"middle\">slot scheduler</text></g>
                        <g class=\"ltn\" id=\"lt-n-vllm\"><rect x=\"660\" y=\"230\" width=\"180\" height=\"50\" rx=\"6\"/>
                            <text x=\"750\" y=\"251\" text-anchor=\"middle\">vllm-server</text>
                            <text class=\"sub\" x=\"750\" y=\"268\" text-anchor=\"middle\">generation (GPU)</text></g>
                    </svg>
                    <div id=\"lt-steps\" style=\"overflow-x:auto;\"></div>
                    <div id=\"lt-answer\"></div>
                </div>
            </div>
            <script>
                // Step catalog: the graph node each reported step lights up,
                // and the state name shown in the state bar.
                const LT_STEPS = {
                    'pearl/received':             {node: 'pearl',    label: 'RECEIVED'},
                    'pearl/classify':             {node: 'embedder', label: 'CLASSIFYING'},
                    'pearl/memory_read':          {node: 'hmp',      label: 'READING MEMORY'},
                    'hybrid-memory-proxy/search': {node: 'backend',  label: 'SEARCHING BACKEND'},
                    'pearl/forward':              {node: 'vproxy',   label: 'FORWARDING'},
                    'vllm-proxy/admission':       {node: 'vproxy',   label: 'WAITING FOR SLOT'},
                    'vllm-proxy/generate':        {node: 'vllm',     label: 'GENERATING'},
                    'pearl/respond':              {node: 'agent',    label: 'RESPONDED'},
                    'pearl/persist':              {node: 'hmp',      label: 'WRITING MEMORY'},
                    'hybrid-memory-proxy/write':  {node: 'backend',  label: 'WRITING TO BACKEND'},
                    'client/request':             {node: 'agent',    label: 'TEST REQUEST'}
                };
                const LT_FSM = ['pearl/received', 'pearl/classify', 'pearl/memory_read',
                                'hybrid-memory-proxy/search', 'pearl/forward', 'vllm-proxy/admission',
                                'vllm-proxy/generate', 'pearl/respond', 'pearl/persist',
                                'hybrid-memory-proxy/write'];
                const LT_NODES = ['agent', 'pearl', 'embedder', 'hmp', 'backend', 'vproxy', 'vllm'];
                const LT_CLASS = {running: 'active', ok: 'done', error: 'error', skip: 'skip'};
                let ltSelected = null, ltTimer = null, ltBusy = false, ltTicks = 0;

                function escAttr(s) { return esc(s).replace(/\"/g, '&quot;'); }

                function stopTracePolling() {
                    if (ltTimer) { clearInterval(ltTimer); ltTimer = null; }
                }

                function loadLiveTrace() {
                    stopTracePolling();
                    refreshTraceMode();
                    ltTick();
                    ltTimer = setInterval(ltTick, 1000);
                }

                function refreshTraceMode() {
                    proxyRequest('pearl_erl', '/admin/trace', 'GET').then(renderTraceMode);
                }

                function renderTraceMode(m) {
                    const el = document.getElementById('lt-mode');
                    if (!m || m.error || m.enabled === undefined) { el.textContent = 'trace mode: unknown'; return; }
                    el.textContent = m.enabled
                        ? 'trace mode ON, ' + Math.ceil(m.seconds_left / 60) + ' min left'
                        : 'trace mode off: only test requests are traced';
                    el.style.color = m.enabled ? 'var(--ok)' : '';
                }

                function setTraceMode(minutes) {
                    proxyRequest('pearl_erl', '/admin/trace', 'POST', {minutes: minutes}).then(renderTraceMode);
                }

                function clearTraces() {
                    fetch('/api/trace/clear', {method: 'POST'}).then(() => { ltSelected = null; ltTick(); });
                }

                function selectTrace(id) {
                    ltSelected = id;
                    document.getElementById('lt-follow').checked = false;
                    ltTick();
                }

                // Demo presets: the code question shows code search (the FVLLMP
                // project is indexed), the planning one the hermes_pm route.
                const LT_EXAMPLES = {
                    general: {project: '/fvllmp/trace-test',
                              prompt: 'In one sentence: what does a semantic router do?'},
                    code:    {project: '/home/fvllmp/dgx-spark',
                              prompt: 'Fix the bug in how pearl checks client tokens: which module and function should I change?'},
                    plan:    {project: '/home/fvllmp/dgx-spark',
                              prompt: 'What should the team focus on this week to finish the DGX federation?'}
                };

                function pickTestExample() {
                    const ex = LT_EXAMPLES[document.getElementById('lt-example').value];
                    if (!ex) return;
                    document.getElementById('lt-project').value = ex.project;
                    document.getElementById('lt-prompt').value = ex.prompt;
                }

                function sendTestRequest() {
                    const prompt = document.getElementById('lt-prompt').value.trim();
                    if (!prompt) return;
                    fetch('/api/trace/test', {
                        method: 'POST',
                        headers: {'Content-Type': 'application/json'},
                        body: JSON.stringify({prompt: prompt,
                                              project: document.getElementById('lt-project').value,
                                              write_memory: document.getElementById('lt-write').checked})
                    }).then(r => r.json()).then(r => {
                        if (r.trace_id) { ltSelected = r.trace_id; ltTick(); }
                        else alert(r.error || 'Could not send the test request.');
                    });
                }

                function ltTick() {
                    if (ltBusy) return;
                    ltBusy = true;
                    if (++ltTicks % 10 === 0) refreshTraceMode();
                    fetch('/api/trace/list').then(r => r.json()).then(d => {
                        const list = d.traces || [];
                        if (document.getElementById('lt-follow').checked && list.length) ltSelected = list[0].id;
                        if (!ltSelected && list.length) ltSelected = list[0].id;
                        renderTraceList(list);
                        if (!ltSelected) { renderTrace(null); return; }
                        return fetch('/api/trace/get?id=' + encodeURIComponent(ltSelected))
                            .then(r => r.ok ? r.json() : null).then(renderTrace);
                    }).catch(() => {}).finally(() => { ltBusy = false; });
                }

                function renderTraceList(list) {
                    const el = document.getElementById('lt-list');
                    if (!list.length) {
                        el.innerHTML = '<div class=\"loading\">No traces yet. Send a test request, or turn trace mode on and use an agent.</div>';
                        return;
                    }
                    el.innerHTML = list.map(t =>
                        '<div class=\"lt-item' + (t.id === ltSelected ? ' sel' : '') + '\" data-id=\"' + escAttr(t.id) +
                            '\" onclick=\"selectTrace(this.dataset.id)\">' +
                        '<span class=\"lt-dot lt-' + esc(t.status) + '\"></span><b>' + esc(t.status) + '</b> &middot; ' +
                            new Date(t.first).toLocaleTimeString() + ' &middot; ' + t.events + ' events' +
                        '<div style=\"opacity:0.7;\">' + esc(t.route || '') + (t.project ? ' &middot; ' + esc(t.project) : '') + '</div>' +
                        (t.query ? '<div style=\"opacity:0.55;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;\">' +
                            esc(t.query) + '</div>' : '') +
                        '</div>').join('');
                }

                // Pairs each start with the next ending of the same step;
                // endings without a start (e.g. a skip) are instant steps.
                function ltBuildSteps(events) {
                    const steps = [], open = {};
                    events.forEach(e => {
                        const key = e.component + '/' + e.step;
                        if (e.status === 'start') {
                            const s = {key: key, component: e.component, step: e.step, status: 'running',
                                       t0: e.ts, t1: null, detail: Object.assign({}, e.detail)};
                            steps.push(s);
                            (open[key] = open[key] || []).push(s);
                        } else {
                            const s = (open[key] || []).shift();
                            if (s) { s.status = e.status; s.t1 = e.ts; Object.assign(s.detail, e.detail || {}); }
                            else steps.push({key: key, component: e.component, step: e.step, status: e.status,
                                             t0: e.ts, t1: e.ts, detail: e.detail || {}});
                        }
                    });
                    return steps;
                }

                function ltDetail(d) {
                    return Object.entries(d || {})
                        .filter(([k, v]) => v !== null && v !== '' && k !== 'answer' && k !== 'prompt' && k !== 'context')
                        .map(([k, v]) => '<span style=\"opacity:0.55;\">' + esc(k) + '</span> ' +
                             esc(typeof v === 'number' && !Number.isInteger(v) ? v.toFixed(3) : v))
                        .join(' &middot; ');
                }

                function renderTrace(t) {
                    const stateEl = document.getElementById('lt-state');
                    LT_NODES.forEach(n => {
                        document.getElementById('lt-n-' + n).setAttribute('class', 'ltn');
                        const edge = document.getElementById('lt-e-' + n);
                        if (edge) edge.setAttribute('class', '');
                    });
                    if (!t || !t.events) {
                        stateEl.innerHTML = 'No trace selected.';
                        document.getElementById('lt-steps').innerHTML = '';
                        document.getElementById('lt-answer').innerHTML = '';
                        return;
                    }
                    const steps = ltBuildSteps(t.events);
                    const now = Date.now();
                    // A node shows the most important state among its steps:
                    // running, then failed, then done, then skipped, so a
                    // skipped memory write never hides a successful read, and
                    // an error is never hidden by a later success.
                    const LT_RANK = {skip: 1, ok: 2, error: 3, running: 4};
                    const nodeState = {};
                    let backend = null;
                    steps.forEach(s => {
                        const node = (LT_STEPS[s.key] || {}).node;
                        if (node && (LT_RANK[s.status] || 0) > (LT_RANK[nodeState[node]] || 0)) nodeState[node] = s.status;
                        if (s.detail.backend) backend = s.detail.backend;
                        if (s.detail.memory_backend && s.detail.memory_backend !== 'none' && !backend) backend = s.detail.memory_backend;
                    });
                    // A node and the line leading to it share its state colour.
                    Object.entries(nodeState).forEach(([n, st]) => {
                        document.getElementById('lt-n-' + n).setAttribute('class', 'ltn ' + (LT_CLASS[st] || ''));
                        const edge = document.getElementById('lt-e-' + n);
                        if (edge) edge.setAttribute('class', LT_CLASS[st] || '');
                    });
                    document.getElementById('lt-backend-name').textContent = backend || 'not used';

                    const running = steps.filter(s => s.status === 'running' && s.key !== 'client/request');
                    const current = running.length ? running[running.length - 1] : null;
                    const sum = t.summary || {};
                    const stateName = current ? (LT_STEPS[current.key] || {}).label || current.step
                                              : ({done: 'DONE', error: 'FAILED', stalled: 'STALLED'}[sum.status] || 'RUNNING');
                    const lastByKey = {};
                    steps.forEach(s => { lastByKey[s.key] = s.status; });
                    const t0 = t.events.length ? t.events[0].ts : now;
                    const tEnd = sum.status === 'running' ? now : t.events[t.events.length - 1].ts;
                    stateEl.innerHTML =
                        '<div class=\"metric-row\"><span class=\"metric-label\">State</span><span class=\"metric-value\"><b>' + esc(stateName) + '</b>' +
                            (current ? ' &middot; ' + esc(current.component) + ' / ' + esc(current.step) + ' &middot; ' + fmtMs(now - current.t0) : '') + '</span></div>' +
                        '<div class=\"metric-row\"><span class=\"metric-label\">Trace</span><span class=\"metric-value\">' + esc(t.id) +
                            ' &middot; ' + fmtMs(tEnd - t0) + ' total' + (sum.project ? ' &middot; ' + esc(sum.project) : '') + '</span></div>' +
                        '<div style=\"margin-top:8px;line-height:2;\">' + LT_FSM.map(k =>
                            '<span class=\"lt-fsm lt-fsm-' + (lastByKey[k] || 'pending') + '\">' + esc(LT_STEPS[k].label) + '</span>').join(' &rarr; ') +
                        '</div>';

                    document.getElementById('lt-steps').innerHTML = '<table><tr><th>#</th><th>Component</th><th>Step</th><th>Status</th><th>Time</th><th>Details</th></tr>' +
                        steps.map((s, i) => '<tr><td>' + (i + 1) + '</td><td>' + esc(s.component) + '</td><td>' + esc(s.step) + '</td>' +
                            '<td><span class=\"lt-dot lt-' + (s.status === 'running' ? 'running' : s.status === 'ok' ? 'done' : s.status === 'error' ? 'error' : 'skip') + '\"></span>' + esc(s.status) + '</td>' +
                            '<td>' + (s.t1 !== null ? fmtMs(s.t1 - s.t0) : fmtMs(now - s.t0) + ' ...') + '</td>' +
                            '<td>' + ltDetail(s.detail) + '</td></tr>').join('') + '</table>';

                    // What memory the model was actually given, then the answer.
                    const read = steps.find(s => s.key === 'pearl/memory_read' && s.status === 'ok');
                    const req = steps.find(s => s.key === 'client/request');
                    const box = (title, body) => '<div class=\"info-box\" style=\"margin-top:12px;\"><div class=\"metric-label\">' + title + '</div>' +
                        '<div style=\"white-space:pre-wrap;margin-top:6px;max-height:320px;overflow:auto;font-family:var(--mono);font-size:0.82em;\">' +
                        body + '</div></div>';
                    document.getElementById('lt-answer').innerHTML =
                        (read ? box('Memory injected into the prompt (' + esc(read.detail.backend) + ', ' + (read.detail.bytes || 0) + ' bytes' +
                                    (read.detail.sources ? '; ' + esc(Object.keys(read.detail.sources).map(k => k + ' ' + read.detail.sources[k] + ' B').join(' · ')) : '') + ')',
                                    read.detail.bytes ? esc(read.detail.context || '')
                                                      : '<span style=\"opacity:0.6;\">nothing: the backend returned no text</span>') : '') +
                        (req && req.detail.answer ? box('Answer to the test request', esc(req.detail.answer)) : '');
                }
            </script>
        </div>

        <div class=\"tab-content\" id=\"tests\">
            <div class=\"graph-info\">
                <h3>🧪 Agent Simulation</h3>
                <p>Runs <code>tests/agent_simulation.py</code> — 1 Hermes + 5 Claude Code agents, two rounds, then a direct pass over the backends no route targets. This launches the same script you would run from a shell, not a reimplementation of it.</p>
            </div>
            <div class=\"graph-controls\">
                <button id=\"t-run\" onclick=\"testsRun()\">▶ Run</button>
                <button id=\"t-stop\" onclick=\"testsStop()\">■ Stop</button>
                <button onclick=\"testsRefresh()\">⟳ Refresh</button>
            </div>
            <div id=\"t-status\" class=\"info-box\" style=\"margin-top:15px;\">Loading…</div>
            <div id=\"t-summary\"></div>
            <div class=\"graph-info\" style=\"margin-top:20px;\"><h3>Live output</h3></div>
            <pre id=\"t-log\" style=\"background:var(--bg);border:1px solid #2a3d5c;border-radius:6px;padding:12px;max-height:340px;overflow:auto;font-size:0.82em;white-space:pre-wrap;\">(no run yet)</pre>
        </div>

        <!-- Task Memory Tab — the only backend holding real records -->
        <div class=\"tab-content\" id=\"taskmemory\">
            <div class=\"graph-info\">
                <h3>🧠 Task Memory</h3>
                <p>The durable cross-project store inside hybrid-memory-proxy — task/approach pairs written back after each turn. This is the only backend that actually holds retrievable data. Search is cross-project by design.</p>
            </div>
            <div class=\"graph-controls\">
                <input id=\"tm-query\" type=\"text\" placeholder=\"Search stored tasks...\" style=\"padding:10px;width:340px;border-radius:4px;border:1px solid var(--border-lt);background:var(--bg);color:#eee;\">
                <button onclick=\"loadTaskMemory()\">Search</button>
                <button onclick=\"document.getElementById('tm-query').value='';loadTaskMemory();\">Show All</button>
            </div>
            <div id=\"tm-summary\" class=\"info-box\" style=\"margin-top:15px;\">Loading…</div>
            <div id=\"tm-results\"></div>

            <div class=\"graph-info\" style=\"margin-top:30px;\">
                <h3>🗂️ mem0 — per-user facts</h3>
                <p>The other real store: durable facts scoped to a single user_id, embedded for semantic recall. Separate from task memory above, which is deliberately cross-project.</p>
            </div>
            <div id=\"mem0-summary\" class=\"info-box\">Loading…</div>
            <div id=\"mem0-results\"></div>
        </div>

        <!-- Semantic Router Tab -->
        <div class=\"tab-content\" id=\"router\">
            <div class=\"graph-info\">
                <h3>🧭 Semantic Router</h3>
                <p>How pearl-erl is classifying traffic: which route matched each request, at what cosine-similarity confidence, and which memory backend that selected. Newest first.</p>
            </div>
            <div class=\"graph-controls\">
                <button onclick=\"loadRouter()\">Refresh</button>
            </div>
            <div id=\"router-counters\" class=\"info-box\" style=\"margin-top:15px;\">Loading…</div>
            <div id=\"router-decisions\"></div>
        </div>

        <!-- Projects Tab — per-project usage, and the limits vllm-proxy enforces -->
        <div class=\"tab-content\" id=\"projects\">
            <div class=\"graph-info\">
                <h3>📦 Projects</h3>
                <p>Every project the stack has seen, joined across vllm-proxy (limits, slots, usage), the memory stores and pearl's routing. vllm-proxy names a project after the last segment of the cwd in its system prompt (e.g. <code>shop</code>); a project without its own limits uses <code>default</code>. Usage counters reset when vllm-proxy restarts.</p>
            </div>
            <div class=\"graph-controls\">
                <button onclick=\"loadProjects()\">Refresh</button>
            </div>
            <div id=\"proj-global\" class=\"info-box\" style=\"margin-top:15px;\">Loading…</div>
            <div id=\"proj-table\" style=\"margin-top:15px;overflow-x:auto;\"></div>

            <div class=\"graph-info\" style=\"margin-top:28px;\">
                <h3>Limits</h3>
                <p>Priority: who is served first when projects wait for a slot (higher first). Slots: how many generations the project may run at once, out of the global limit. Output cap: lowers the per-request output token limit (empty = global cap). Saving applies to new requests immediately and survives restarts.</p>
            </div>
            <div id=\"proj-limits\" style=\"overflow-x:auto;\"></div>
            <div id=\"proj-msg\" style=\"margin-top:8px;\"></div>
        </div>

        <!-- Backends Tab -->
        <div class=\"tab-content\" id=\"backends\">
            <div class=\"graph-info\">
                <h3>🗄️ Memory Backends</h3>
                <p>What each backend can actually do, probed against its live API — not what the architecture diagram claims. A backend that stores nothing cannot be visualized, and saying so here is more useful than an empty graph.</p>
            </div>
            <div class=\"graph-controls\">
                <button onclick=\"loadBackends()\">Re-check Health</button>
            </div>
            <div id=\"backends-list\" style=\"margin-top:15px;\">Loading…</div>
        </div>

        <!-- Web Interfaces Tab -->
        <div class=\"tab-content\" id=\"interfaces\">
            <div class=\"graph-info\">
                <h3>🔗 Web Interfaces</h3>
                <p>Every service in the stack that serves a browsable UI. Links are built from the hostname you are viewing this page on, so they work over the network, not just on the box itself.</p>
            </div>
            <div id=\"interface-links\"></div>
        </div>
    </div>

    <script>
        const API_PROXY = '/api/proxy';
        let currentNetwork = null;

        // Two-level navigation. Buttons are found by data-tab rather than
        // event.target, so showTab also works when called from code: a
        // group switch, or the #page in the URL on load.
        const lastTabInGroup = {};

        function tabButtons() {
            return Array.from(document.querySelectorAll('.tab-button'));
        }

        // Opens the page last viewed in that group, or its first page.
        function showGroup(group) {
            const first = tabButtons().find(b => b.dataset.group === group);
            showTab(lastTabInGroup[group] || (first && first.dataset.tab));
        }

        function showTab(tabName) {
            const btn = tabButtons().find(b => b.dataset.tab === tabName);
            if (!btn || !document.getElementById(tabName)) return;
            const group = btn.dataset.group;
            lastTabInGroup[group] = tabName;
            document.querySelectorAll('.group-button').forEach(g =>
                g.classList.toggle('active', g.dataset.group === group));
            tabButtons().forEach(b => {
                b.classList.toggle('off', b.dataset.group !== group);
                b.classList.toggle('active', b === btn);
            });
            document.querySelectorAll('.tab-content').forEach(tab =>
                tab.classList.toggle('active', tab.id === tabName));
            history.replaceState(null, '', '#' + tabName);
            // Live Trace is the one page that polls; stop it on any other page.
            if (tabName !== 'livetrace') stopTracePolling();

            // Each tab pulls its own live data on open rather than on a
            // timer — these are inspection views, not monitors, and stale
            // content is worse than a brief load.
            if (tabName === 'overview') {
                refreshAll();
            } else if (tabName === 'taskmemory') {
                loadTaskMemory();
                loadMem0();
            } else if (tabName === 'router') {
                loadRouter();
            } else if (tabName === 'projects') {
                loadProjects();
            } else if (tabName === 'livetrace') {
                loadLiveTrace();
            } else if (tabName === 'backends') {
                loadBackends();
            } else if (tabName === 'architecture') {
                loadArchitecture();
            } else if (tabName === 'vllmproxy') {
                loadVllmProxy();
            } else if (tabName === 'ledger') {
                loadLedger();
            } else if (tabName === 'reachable') {
                loadReachable();
            } else if (tabName === 'alerts') {
                loadAlerts();
            } else if (tabName === 'fedtasks') {
                openEmbedded('ft-frame', 'ft-open', 9230, '/owner/');
            } else if (tabName === 'owner') {
                openEmbedded(null, 'ow-open', 9240, '/');
                openEmbedded(null, 'ow-open2', 9240, '/');
            } else if (tabName === 'fedsim') {
                fedSim.open();
            } else if (tabName === 'memproxy') {
                loadMemProxy();
            } else if (tabName === 'graphview') {
                loadGraphView();
            } else if (tabName === 'lightragui') {
                openEmbedded('lr-frame', 'lr-open', 9108, '/webui/');
            } else if (tabName === 'cbmui') {
                loadCbmUi();
            } else if (tabName === 'lettaui') {
                openEmbedded('le-frame', 'le-open', 9109, '/');
            } else if (tabName === 'mem0ui') {
                openEmbedded('om-frame', 'om-open', 9111, '/');
                openEmbedded(null, 'om-api', 9110, '/docs');
            } else if (tabName === 'falkorui') {
                // Link only — this UI sets frame-ancestors 'none'.
                openEmbedded(null, 'fb-open', 9107, '/');
            } else if (tabName === 'docsview') {
                loadDocsView();
            } else if (tabName === 'codeview') {
                loadCodeView();
            } else if (tabName === 'trajview') {
                loadTrajView();
            } else if (tabName === 'tests') {
                testsRefresh();
            } else {
                // Leaving the tests tab: stop polling rather than keep
                // hitting the endpoint from a tab nobody is looking at.
                stopTestsPolling();
            }
        }

        function proxyRequest(service, path, method = 'GET', body = null) {
            const payload = {
                service: service,
                path: path,
                method: method
            };
            if (body) payload.body = body;

            return fetch(API_PROXY, {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify(payload)
            })
            .then(r => r.json())
            .catch(e => ({ error: e.message }));
        }

        // Quotes too: escaped text also lands in attributes (title=...), where
        // a partner's alert or message text must not close the attribute.
        function esc(s) {
            return String(s == null ? '' : s)
                .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
                .replace(/\"/g, '&quot;').replace(/'/g, '&#39;');
        }

        function fmtTime(ts) {
            if (!ts) return '';
            return new Date(ts * 1000).toLocaleString();
        }

        function loadTaskMemory() {
            const q = document.getElementById('tm-query').value || '';
            const sum = document.getElementById('tm-summary');
            const out = document.getElementById('tm-results');
            sum.innerHTML = '<div class=\"loading\">Searching...</div>';
            out.innerHTML = '';
            // An empty search matches nothing (searches have a minimum
            // score), so 'Show All' lists the newest records instead.
            (q.trim()
                ? proxyRequest('hybrid_memory_proxy', '/memory/search', 'POST',
                               {user_id: 'dashboard', query: q, backend: 'task_memory'})
                : proxyRequest('hybrid_memory_proxy', '/memory/task_memory/list?limit=50', 'GET'))
            .then(data => {
                const rs = (data && data.results) || [];
                if (!rs.length) {
                    sum.innerHTML = 'No records returned. Task memory fills as the agent completes turns and writes them back.';
                    return;
                }
                const projects = {};
                rs.forEach(r => { projects[r.project_key] = (projects[r.project_key] || 0) + 1; });
                sum.innerHTML = '<b>' + rs.length + '</b> record(s) across <b>' +
                    Object.keys(projects).length + '</b> project key(s): ' +
                    Object.keys(projects).map(k => esc(k) + ' (' + projects[k] + ')').join(', ');
                out.innerHTML = rs.map(r =>
                    '<div class=\"info-box\" style=\"margin-top:10px;\">' +
                    '<div style=\"color:var(--accent);font-weight:bold;\">' + esc(r.task_text) + '</div>' +
                    '<div style=\"opacity:0.85;margin-top:6px;white-space:pre-wrap;\">' +
                        esc(String(r.approach_text || '').slice(0, 600)) + '</div>' +
                    '<div style=\"opacity:0.5;font-size:0.85em;margin-top:6px;\">' +
                        esc(r.project_key) + ' &middot; score ' +
                        (r.score != null ? Number(r.score).toFixed(3) : 'n/a') +
                        ' &middot; ' + fmtTime(r.created_at) + '</div>' +
                    '</div>').join('');
            });
        }

        // ── Projects ──────────────────────────────────────────────────
        // Joins four sources on project_key: vllm-proxy (name, limits,
        // slots, usage since its restart), task_memory and mem0 record
        // counts, and pearl's last 200 routing decisions. Limits are keyed
        // by project NAME in vllm-proxy, everything else by project_key.
        let projProfiles = {};
        let projGlobal = {};
        let projNames = [];

        function fmtMs(ms) {
            ms = ms || 0;
            if (ms >= 60000) return (ms / 60000).toFixed(1) + ' min';
            if (ms >= 1000) return (ms / 1000).toFixed(1) + ' s';
            return ms + ' ms';
        }

        function loadProjects() {
            const g = document.getElementById('proj-global');
            g.innerHTML = '<div class=\"loading\">Loading...</div>';
            Promise.all([
                proxyRequest('vllm_proxy', '/projects', 'GET'),
                proxyRequest('hybrid_memory_proxy', '/memory/task_memory/projects', 'GET'),
                proxyRequest('mem0', '/api/memory/stats', 'GET'),
                proxyRequest('pearl_erl', '/routing/recent?limit=200', 'GET')
            ]).then(([vp, tm, m0, pr]) => {
                if (!vp || vp.error || !vp.global) {
                    g.innerHTML = '<span class=\"error\">vllm-proxy /projects unavailable: ' +
                        esc((vp && vp.error) || 'no data') + '</span>';
                    return;
                }
                projGlobal = vp.global;
                projProfiles = vp.profiles || {};
                renderProjGlobal(vp);
                renderProjTable(vp, tm, m0, pr);
                renderProjLimits();
            });
        }

        function renderProjGlobal(vp) {
            const G = vp.global;
            const m = (label, value) => '<div class=\"metric-row\"><span class=\"metric-label\">' +
                label + '</span><span class=\"metric-value\">' + value + '</span></div>';
            document.getElementById('proj-global').innerHTML =
                m('Generation slots, all projects', (G.in_flight_total || 0) + ' busy of ' + G.max_concurrent +
                  ' &nbsp; <input type=\"number\" id=\"pg-slots\" min=\"1\" max=\"8\" value=\"' + G.max_concurrent +
                  '\" style=\"width:64px;\"> <button onclick=\"saveGlobalSlots()\">Set</button>') +
                m('Queued now', G.queue_depth || 0) +
                m('Queue timeout, then HTTP 503', Math.round((G.queue_timeout_ms || 0) / 1000) + ' s') +
                m('Global output cap', G.max_tokens_cap + ' tokens') +
                m('Usage counted since', fmtTime(G.since)) +
                m('Limits source', vp.profiles_saved ? 'saved from this page' : 'sys.config');
        }

        // The total number of generations vLLM runs at once, for all
        // projects together. Each slot is another concurrent long-context
        // request in vLLM's KV cache, so raising it can run the GPU out of
        // memory; the proxy accepts 1-8.
        function saveGlobalSlots() {
            const v = Number(document.getElementById('pg-slots').value);
            if (!confirm('Set the global number of generation slots to ' + v + '?\\n\\n' +
                         'Every slot is another long-context request on the GPU at the same time. ' +
                         'Too many can run it out of memory.')) return;
            proxyRequest('vllm_proxy', '/admin/max-concurrent', 'POST', {value: v}).then(r => {
                if (r && r.ok) {
                    projMsg('Global slots set to ' + r.max_concurrent + '. Saved; applies immediately.', false);
                    loadProjects();
                } else {
                    projMsg((r && r.error) || 'Could not set the global slots.', true);
                }
            });
        }

        function renderProjTable(vp, tm, m0, pr) {
            const rows = {};
            const row = k => rows[k] || (rows[k] = {key: k});
            (vp.projects || []).forEach(p => { row(p.project_key).vp = p; });
            ((tm && tm.projects) || []).forEach(p => { row(p.project_key).tm = p; });
            ((m0 && m0.users) || []).forEach(u => { row(u.user_id).mem0 = u.n; });
            ((pr && pr.decisions) || []).forEach(d => {
                const r = row(d.project_key);
                r.routes = r.routes || {};
                r.routes[d.route] = (r.routes[d.route] || 0) + 1;
                r.lastRoute = Math.max(r.lastRoute || 0, d.ts || 0);
            });
            const G = projGlobal.max_concurrent || 1;
            const totalSlot = (vp.projects || []).reduce((a, p) => a + (p.slot_ms || 0), 0);
            const list = Object.values(rows).sort((a, b) =>
                ((b.vp && b.vp.slot_ms) || 0) - ((a.vp && a.vp.slot_ms) || 0) ||
                String(a.key).localeCompare(String(b.key)));
            if (!list.length) {
                document.getElementById('proj-table').innerHTML =
                    '<div class=\"info-box\">No project activity recorded yet.</div>';
                return;
            }
            const head = '<tr><th>Project</th><th>Limits in effect</th><th>Max share</th><th>Now</th>' +
                '<th>Requests</th><th>Waited</th><th>503s</th><th>Slot time</th>' +
                '<th>Task memory</th><th>mem0</th><th>Routes (last 200)</th><th>Last seen</th></tr>';
            const body = list.map(r => {
                const p = r.vp || {};
                const name = p.project_name || '';
                const own = name !== '' && name !== 'default' && !!projProfiles[name];
                const prof = projProfiles[name] || projProfiles['default'] || {};
                const slots = Math.min(prof.max_concurrent || 1, G);
                const limits = name === ''
                    ? '<span style=\"opacity:0.5;\">no requests since vllm-proxy started</span>'
                    : 'prio ' + prof.priority + ' &middot; ' + slots + ' slot' + (slots > 1 ? 's' : '') +
                      (prof.max_tokens_cap ? ' &middot; cap ' + prof.max_tokens_cap : '') +
                      (own ? '' : ' <span class=\"pill\">default</span>');
                const routes = r.routes
                    ? Object.entries(r.routes).map(([k, v]) => esc(k) + ' ' + v).join(', ') : '';
                const last = Math.max(p.last_seen || 0, r.lastRoute || 0, (r.tm && r.tm.last_at) || 0);
                return '<tr>' +
                    '<td><b>' + (name ? esc(name) : '&mdash;') + '</b><br><span style=\"opacity:0.55;font-size:0.9em;\">' +
                        esc(r.key) + '</span></td>' +
                    '<td>' + limits + '</td>' +
                    '<td>' + (name ? slots + ' of ' + G + ' (' + Math.round(100 * slots / G) + '%)' : '') + '</td>' +
                    '<td>' + (p.in_flight || 0) + ' running' + (p.waiting ? ', ' + p.waiting + ' waiting' : '') + '</td>' +
                    '<td>' + (p.requests || 0) + '</td>' +
                    '<td>' + (p.queued || 0) + (p.queued ? ' (avg ' + fmtMs(Math.round(p.wait_ms / p.queued)) + ')' : '') + '</td>' +
                    '<td>' + (p.queue_timeouts ? '<span class=\"error\">' + p.queue_timeouts + '</span>' : '0') + '</td>' +
                    '<td>' + fmtMs(p.slot_ms) +
                        (totalSlot ? ' (' + Math.round(100 * (p.slot_ms || 0) / totalSlot) + '%)' : '') + '</td>' +
                    '<td>' + ((r.tm && r.tm.records) || 0) +
                        (r.tm && r.tm.isolated ? ' <span class=\"pill\">isolated</span>' : '') + '</td>' +
                    '<td>' + (r.mem0 || 0) + '</td>' +
                    '<td>' + routes + '</td>' +
                    '<td>' + (last ? fmtTime(last) : '') + '</td>' +
                    '</tr>';
            }).join('');
            document.getElementById('proj-table').innerHTML = '<table>' + head + body + '</table>';
        }

        function renderProjLimits() {
            projNames = Object.keys(projProfiles).sort((a, b) =>
                a === 'default' ? -1 : b === 'default' ? 1 : a.localeCompare(b));
            const G = projGlobal.max_concurrent || 1;
            const T = projGlobal.max_tokens_cap || 4096;
            const num = (id, v, max, ph) => '<input type=\"number\" id=\"' + id + '\" min=\"1\" max=\"' + max +
                '\" value=\"' + (v == null ? '' : v) + '\"' + (ph ? ' placeholder=\"' + ph + '\"' : '') +
                ' style=\"width:90px;\">';
            const head = '<tr><th>Project</th><th>Priority (1-100)</th><th>Slots (1-' + G + ')</th>' +
                '<th>Output cap (1-' + T + ')</th><th>Max share</th><th></th></tr>';
            const body = projNames.map((n, i) => {
                const p = projProfiles[n] || {};
                const slots = Math.min(p.max_concurrent || 1, G);
                return '<tr><td><b>' + esc(n) + '</b>' + (n === 'default'
                        ? '<br><span style=\"opacity:0.55;font-size:0.9em;\">every project without its own entry</span>' : '') +
                    '</td><td>' + num('pl-pri-' + i, p.priority, 100) +
                    '</td><td>' + num('pl-max-' + i, p.max_concurrent, G) +
                    '</td><td>' + num('pl-cap-' + i, p.max_tokens_cap, T, 'global') +
                    '</td><td>' + slots + ' of ' + G + ' (' + Math.round(100 * slots / G) + '%)' +
                    '</td><td><button onclick=\"saveProfile(' + i + ')\">Save</button>' +
                    (n === 'default' ? '' : ' <button onclick=\"deleteProfile(' + i + ')\">Remove</button>') +
                    '</td></tr>';
            }).join('');
            const add = '<tr><td><input type=\"text\" id=\"pl-name-new\" placeholder=\"project name, e.g. shop\" style=\"width:230px;\">' +
                '</td><td>' + num('pl-pri-new', 5, 100) +
                '</td><td>' + num('pl-max-new', 1, G) +
                '</td><td>' + num('pl-cap-new', null, T, 'global') +
                '</td><td></td><td><button onclick=\"saveProfile(-1)\">Add</button></td></tr>';
            document.getElementById('proj-limits').innerHTML = '<table>' + head + body + add + '</table>';
        }

        function saveProfile(i) {
            const sfx = i < 0 ? 'new' : String(i);
            const name = i < 0 ? document.getElementById('pl-name-new').value.trim() : projNames[i];
            const val = id => {
                const v = document.getElementById(id).value.trim();
                return v === '' ? null : Number(v);
            };
            if (!name) { projMsg('Enter a project name.', true); return; }
            const body = {project: name, priority: val('pl-pri-' + sfx),
                          max_concurrent: val('pl-max-' + sfx), max_tokens_cap: val('pl-cap-' + sfx)};
            proxyRequest('vllm_proxy', '/admin/profiles', 'POST', body).then(r => {
                if (r && r.ok) {
                    projMsg('Saved limits for ' + name + '. New requests use them immediately.', false);
                    loadProjects();
                } else {
                    projMsg((r && r.error) || 'Save failed.', true);
                }
            });
        }

        function deleteProfile(i) {
            const name = projNames[i];
            if (!confirm('Remove the limits for ' + name + '? It will use default instead.')) return;
            proxyRequest('vllm_proxy', '/admin/profiles', 'POST', {project: name, delete: true}).then(r => {
                if (r && r.ok) {
                    projMsg('Removed ' + name + '; it now uses default.', false);
                    loadProjects();
                } else {
                    projMsg((r && r.error) || 'Remove failed.', true);
                }
            });
        }

        function projMsg(text, isErr) {
            document.getElementById('proj-msg').innerHTML =
                '<span class=\"' + (isErr ? 'error' : 'status-up') + '\">' + esc(text) + '</span>';
        }

        // ── Architecture ──────────────────────────────────────────────
        // Health-colours the diagram so it stays evidence rather than a
        // picture that quietly goes out of date.
        const ARCH_NODES = [
            {id: 'n-pearl',     svc: 'pearl_erl',           path: '/health'},
            {id: 'n-vllmproxy', svc: 'vllm_proxy',          path: '/health'},
            {id: 'n-hmp',       svc: 'hybrid_memory_proxy', path: '/health'},
            {id: 'n-mem0',      svc: 'mem0',                path: '/health'},
            {id: 'n-codebase',  svc: 'codebase',            path: '/health'},
            {id: 'n-codegraph', svc: 'codebase_mcp',        path: '/__fvllmp/up'},
            {id: 'n-gate',      svc: 'ui_gate',             path: '/__fvllmp/ping'}
        ];

        function archOk(r) {
            if (typeof r === 'string') return r.trim() === 'ok';
            return !!r && !r.error && (r.up === true || r.status === 'ok' || r.status === 'healthy');
        }

        function archOutline(id, colour) {
            const g = document.getElementById(id);
            const rect = g && g.querySelector('rect');
            if (rect) rect.setAttribute('stroke', colour);
        }

        function loadArchitecture() {
            loadFederationArch();
            const legend = document.getElementById('arch-legend');
            let done = 0, up = 0;
            ARCH_NODES.forEach(n => {
                proxyRequest(n.svc, n.path, 'GET').then(r => {
                    const ok = archOk(r);
                    archOutline(n.id, ok ? '#8fb87a' : '#d08080');
                    if (ok) up++;
                    if (++done === ARCH_NODES.length) {
                        legend.innerHTML = '<b>' + up + '/' + ARCH_NODES.length +
                            '</b> directly-probed services healthy. ' +
                            'Green outline = answering its health check, red = not, amber = planned. ' +
                            'Backends reached only through the proxy are on Memory Backends → Health.';
                    }
                });
            });
            // The second DGX: amber until federation is on and it answers.
            proxyRequest('vllm_proxy', '/federation', 'GET').then(f => {
                const peers = (f && f.peers) || [];
                const live = !!(f && f.enabled) && peers.some(p => p.status === 'available' || p.status === 'busy');
                archOutline('n-peer', live ? '#8fb87a' : '#c9a45a');
                const st = document.getElementById('arch-peer-state');
                if (st) st.textContent = live
                    ? 'federation on · ' + peers.map(p => p.name + ' ' + p.status).join(', ')
                    : (f && f.enabled ? 'federation on · peer not answering' : 'federation planned · off');
            });
        }

        // ── Federation (Architecture tab) ─────────────────────────────
        // Fills the federation band from this DGX's vllm-proxy: the peer's
        // state and offers from /federation, the counters from /stats.
        function fedSetText(id, text) {
            const el = document.getElementById(id);
            if (el) el.textContent = text;
        }

        function loadFederationArch() {
            Promise.all([
                proxyRequest('vllm_proxy', '/federation', 'GET'),
                proxyRequest('vllm_proxy', '/stats', 'GET'),
                proxyRequest('vllm_proxy', '/scheduler', 'GET')
            ]).then(([f, st, sc]) => {
                const peers = (f && f.peers) || [];
                const b = peers.find(p => p.name === 'dgx-b') || peers[0];
                const on = !!(f && f.enabled);
                const live = on && b && (b.status === 'available' || b.status === 'busy');
                fedSetText('fed-a-state', on
                    ? 'federation on · ' + (peers.length ? peers.map(p => p.name + ' ' + p.status).join(', ') : 'no peer configured')
                    : 'federation off on this DGX');
                const sched = (sc && (sc.scheduler || sc)) || {};
                if (sched.in_flight_total !== undefined)
                    fedSetText('fed-a-coder', 'in flight ' + sched.in_flight_total + ' · waiting ' + (sched.queue_depth || 0));
                const bRect = document.querySelector('#fed-b rect');
                if (bRect) bRect.setAttribute('stroke', live ? '#8fb87a' : (on && b ? '#d08080' : '#c9a45a'));
                if (b) {
                    const offers = b.offers || {};
                    fedSetText('fed-b-coder', 'in flight ' + (b.in_flight || 0) + '/' + (b.max_concurrent || '?') + ' · waiting ' + (b.queue_depth || 0));
                    fedSetText('fed-b-coder-lend', (b.max_concurrent || 2) + ' slots · lends ' + (offers['Qwen3-Coder-Next'] || 0) + ' now');
                    fedSetText('fed-b-vision-lend', 'runs here · lends ' + (offers['Qwen2.5-VL-7B-Instruct'] || 0) + ' now');
                    const ago = b.last_checked_s ? Math.max(0, Math.round(Date.now() / 1000 - b.last_checked_s)) : null;
                    fedSetText('fed-b-state', b.status + (ago !== null ? ' · checked ' + ago + ' s ago' : '') + ' · ' + b.url);
                } else {
                    fedSetText('fed-b-coder', '');
                    fedSetText('fed-b-state', 'not configured on this DGX');
                }
                const n = k => (st && typeof st[k] === 'number') ? st[k] : 0;
                fedSetText('fed-sent', 'A sent ' + n('federated_requests') + (n('federation_fallback_to_local') ? ' · ' + n('federation_fallback_to_local') + ' fell back to A' : ''));
                fedSetText('fed-recv', 'A received ' + n('federated_requests_received'));
                fedSetText('fed-placed', 'placed ' + n('placed_requests') + (n('placed_unavailable') ? ' · ' + n('placed_unavailable') + ' unavailable (503)' : ''));
                fedSetText('fed-updated', 'live · counts since vllm-proxy started · ' + new Date().toLocaleTimeString());
            });
        }

        // Refresh the band while the Architecture tab is open.
        setInterval(() => {
            const tab = document.getElementById('architecture');
            if (tab && tab.classList.contains('active')) loadFederationArch();
        }, 5000);

        function runFederationTest() {
            const btn = document.getElementById('fed-test-btn');
            const out = document.getElementById('fed-test-out');
            const n = parseInt(document.getElementById('fed-test-n').value, 10) || 3;
            btn.disabled = true;
            out.innerHTML = '<div class=\"loading\">Sending ' + n + ' Coder requests and 1 vision request at once…</div>';
            fetch('/api/federation/test', {method: 'POST', headers: {'Content-Type': 'application/json'},
                                           body: JSON.stringify({coder: n})})
            .then(r => r.json())
            .then(res => {
                btn.disabled = false;
                if (res.error) { out.innerHTML = '<span class=\"error\">' + esc(res.error) + '</span>'; return; }
                const reqs = res.requests || [];
                const where = r => r.ran_on === 'local' ? 'DGX-A (here)' : (r.ran_on === 'dgx-b' ? 'DGX-B' : r.ran_on);
                let html = '<table style=\"width:100%;border-collapse:collapse;\"><tr style=\"text-align:left;opacity:0.7;\">' +
                    '<th>#</th><th>model</th><th>ran on</th><th>HTTP</th><th>time</th><th>tokens</th><th>answer</th></tr>';
                reqs.forEach((r, i) => {
                    const peer = r.ran_on !== 'local';
                    html += '<tr style=\"border-top:1px solid var(--border);\"><td>' + (i + 1) + '</td><td>' + esc(r.model) + '</td>' +
                        '<td style=\"color:' + (peer ? '#d8b872' : '#8fb3d9') + ';font-weight:bold;\">' + esc(where(r)) + '</td>' +
                        '<td class=\"' + (r.status === 200 ? 'status-up' : 'error') + '\">' + r.status + '</td>' +
                        '<td>' + (r.ms / 1000).toFixed(1) + ' s</td><td>' + (r.tokens === null || r.tokens === undefined ? '' : r.tokens) + '</td>' +
                        '<td style=\"opacity:0.8;\">' + esc(r.answer || r.error || '') + '</td></tr>';
                });
                html += '</table>';
                const coder = reqs.filter(r => r.kind === 'coder');
                const coderPeer = coder.filter(r => r.ran_on !== 'local').length;
                const vision = reqs.find(r => r.kind === 'vision');
                const ok = reqs.every(r => r.status === 200);
                const c = res.counters || {};
                html += '<div style=\"margin-top:8px;\">' +
                    '<b class=\"' + (ok ? 'status-up' : 'error') + '\">' + (ok ? 'All answered' : 'Some failed') + '</b> in ' + (res.total_ms / 1000).toFixed(1) + ' s. ' +
                    'Coder: ' + (coder.length - coderPeer) + ' on DGX-A, ' + coderPeer + ' on DGX-B. ' +
                    'Vision: ' + (vision ? where(vision) : '–') + '. ' +
                    '<span style=\"opacity:0.7;\">Counters during the test: sent ' + (c.federated_requests || 0) +
                    ', placed ' + (c.placed_requests || 0) + ', fell back ' + (c.federation_fallback_to_local || 0) +
                    ' (other traffic at the same time moves them too).</span></div>';
                out.innerHTML = html;
                loadFederationArch();
            })
            .catch(e => { btn.disabled = false; out.innerHTML = '<span class=\"error\">' + esc(e.message) + '</span>'; });
        }

        // ── vLLM Proxy ────────────────────────────────────────────────
        function loadVllmProxy() {
            const el = document.getElementById('vp-body');
            el.innerHTML = '<div class=\"loading\">Loading...</div>';
            Promise.all([
                proxyRequest('vllm_proxy', '/health', 'GET'),
                proxyRequest('vllm_proxy', '/routing/targets', 'GET')
            ]).then(([h, t]) => {
                let html = '<div class=\"info-box\"><b style=\"color:var(--accent);\">Health</b><div style=\"margin-top:6px;\">' +
                    kvTable(h) + '</div></div>';
                const targets = (t && (t.targets || t.models)) || [];
                html += '<div class=\"info-box\" style=\"margin-top:12px;\">' +
                    '<b style=\"color:var(--accent);\">Model registry</b> ' +
                    '<span style=\"opacity:0.7;\">— what pearl is allowed to ask for; a route naming a model absent from here falls back to the default</span>';
                if (!targets.length) {
                    html += '<div style=\"margin-top:6px;opacity:0.7;\">No targets reported.</div>';
                } else {
                    html += '<table style=\"width:100%;margin-top:8px;border-collapse:collapse;\">';
                    targets.forEach(m => {
                        const name = m.model || m.name || m.served_model_name || JSON.stringify(m);
                        const ep = m.endpoint || m.url || '';
                        html += '<tr style=\"border-top:1px solid var(--border);\"><td style=\"color:var(--accent);padding:4px 0;\">' +
                                esc(name) + '</td><td style=\"opacity:0.7;\">' + esc(ep) + '</td></tr>';
                    });
                    html += '</table>';
                }
                html += '</div>';
                html += '<div class=\"info-box\" style=\"margin-top:12px;opacity:0.85;\">' +
                    '<b>TrajRAG</b> is vllm-proxy\\'s own memory, not one of the router\\'s backends. ' +
                    'It is written from the compaction path for all traffic, but its READ is skipped for requests ' +
                    'pearl marks <code>_memory_preaugmented</code> — which is most traffic — so pearl\\'s memory is not ' +
                    'doubled up on. See the Architecture tab.</div>';
                el.innerHTML = html;
            });
        }

        function kvTable(obj) {
            if (!obj || typeof obj !== 'object') return '<i>unavailable</i>';
            return Object.keys(obj).sort().map(k =>
                '<div><span style=\"opacity:0.7;\">' + esc(k) + ':</span> ' +
                esc(typeof obj[k] === 'object' ? JSON.stringify(obj[k]) : obj[k]) + '</div>'
            ).join('');
        }

        // ── Memory Proxy ──────────────────────────────────────────────
        // Probes are real add/search round-trips through the proxy, so a
        // backend that is up but not actually answering is visible.
        const MP_PROBES = [
            {name: 'task_memory', body: {user_id: 'dashboard_probe', query: 'probe', backend: 'task_memory'}},
            {name: 'mem0',        body: {user_id: 'dashboard_probe', query: 'probe', backend: 'mem0'}},
            {name: 'graphiti',    body: {user_id: 'dashboard_probe', query: 'probe', backend: 'graphiti'}},
            {name: 'codebase',    body: {user_id: 'dashboard_probe', query: 'circuit breaker', backend: 'codebase'}}
        ];

        // Federation simulation tab: how a burst of demand would be met by a
        // set of independent DGXs under four designs (docs/FEDERATION.md,
        // Sharing between owners). Runs in the browser only, on a random
        // network; nothing here touches the real federation.
        //
        // Regional first: lenders are taken in order of path latency, so a
        // DGX's own region is used before any far cluster. The signal looks
        // in a small radius first (20 ms) and doubles it only while demand is
        // still unmet (expanding search). Guided: each DGX also tells its
        // peers how many free slots are reachable through it (in the 5 s poll
        // it already makes), so a request goes straight to where capacity is.
        const fedSim = (function () {
            const MODES = [
                {id: 'today',    name: 'Today: direct peers, normal lending', short: 'Today (1 hop)'},
                {id: 'signal1',  name: 'Urgent signal to direct peers (+ reserve)', short: 'Signal, direct'},
                {id: 'backfill', name: 'Signal + backfill (data stays in direct pairings)', short: 'Signal + backfill'},
                {id: 'relay',    name: 'Relay (data reaches non-paired DGXs)', short: 'Relay'}
            ];
            const HOPS = [1, 2, 3, 4, 5, 6, 8, 10, 15, 20];
            const LAT_BASE = 0.005, LAT_SPAN = 0.15, RADIUS0 = 0.02, DRAIN = 10;
            let net = null, req = [], seed = 1, lastRun = null, anim = null;

            function rng(s) {
                return function () {
                    s |= 0; s = s + 0x6D2B79F5 | 0;
                    let t = Math.imul(s ^ s >>> 15, 1 | s);
                    t = t + Math.imul(t ^ t >>> 7, 61 | t) ^ t;
                    return ((t ^ t >>> 14) >>> 0) / 4294967296;
                };
            }
            function params() {
                const v = id => document.getElementById(id).value;
                return {
                    n: +v('fs-n'), deg: +v('fs-deg'), long: +v('fs-long') / 100,
                    util: +v('fs-load') / 100, scenario: v('fs-scenario'),
                    need: +v('fs-need'), reserve: +v('fs-reserve'), hops: +v('fs-hops'),
                    mode: v('fs-mode')
                };
            }

            // Owners spread over a map; as many pairings as asked (n × per DGX
            // ÷ 2): the nearest pairs first, no DGX far above the average, then
            // the long-distance share between random DGXs; nobody is left
            // without a pairing. A pairing's latency grows with its distance.
            function build(P, s) {
                const r = rng(s), n = P.n;
                const x = [], y = [], cap = [], busy = [], share = [];
                for (let i = 0; i < n; i++) {
                    x.push(r()); y.push(r());
                    const c = 2 + Math.floor(r() * 3);
                    let b = 0;
                    for (let k = 0; k < c; k++) if (r() < P.util) b++;
                    cap.push(c); busy.push(b); share.push(1 + Math.floor(r() * 2));
                }
                const adj = Array.from({length: n}, () => new Set());
                const link = (a, b) => { if (a !== b) { adj[a].add(b); adj[b].add(a); } };
                const total = Math.round(n * P.deg / 2), longN = Math.round(total * P.long);
                const cand = [];
                for (let i = 0; i < n; i++) {
                    const d = [];
                    for (let j = 0; j < n; j++) if (j !== i) d.push([(x[i] - x[j]) ** 2 + (y[i] - y[j]) ** 2, j]);
                    d.sort((a, b) => a[0] - b[0]);
                    d.slice(0, 2 * P.deg + 2).forEach(([dd, j]) => { if (i < j) cand.push([dd, i, j]); });
                }
                cand.sort((a, b) => a[0] - b[0]);
                const capDeg = Math.ceil(P.deg * 1.5);
                let edgesN = 0;
                for (const [, i, j] of cand) {
                    if (edgesN >= total - longN) break;
                    if (adj[i].size < capDeg && adj[j].size < capDeg && !adj[i].has(j)) { link(i, j); edgesN++; }
                }
                for (let guard = 0; edgesN < total && guard < total * 20; guard++) {
                    const i = Math.floor(r() * n), j = Math.floor(r() * n);
                    if (i !== j && !adj[i].has(j)) { link(i, j); edgesN++; }
                }
                for (let i = 0; i < n; i++) if (!adj[i].size) {
                    let best = -1, bd = Infinity;
                    for (let j = 0; j < n; j++) { const dd = (x[i] - x[j]) ** 2 + (y[i] - y[j]) ** 2; if (j !== i && dd < bd) { bd = dd; best = j; } }
                    if (best >= 0) link(i, best);
                }
                const A = adj.map(a => Array.from(a));
                const lat = A.map((a, i) => a.map(j => LAT_BASE + Math.hypot(x[i] - x[j], y[i] - y[j]) * LAT_SPAN));
                return {n, x, y, cap, busy, share, adj: A, lat, seed: s};
            }

            function requesters(N, P, s) {
                const r = rng(s * 7919 + 13), n = N.n;
                const count = P.scenario === 'one' ? 1 : Math.max(1, Math.round(n * 0.1));
                if (P.scenario === 'regional') {
                    const c = Math.floor(r() * n);
                    return Array.from({length: n}, (_, i) => i)
                        .sort((a, b) => ((N.x[a] - N.x[c]) ** 2 + (N.y[a] - N.y[c]) ** 2) - ((N.x[b] - N.x[c]) ** 2 + (N.y[b] - N.y[c]) ** 2))
                        .slice(0, count);
                }
                const all = Array.from({length: n}, (_, i) => i);
                for (let i = n - 1; i > 0; i--) { const j = Math.floor(r() * (i + 1)); [all[i], all[j]] = [all[j], all[i]]; }
                return all.slice(0, count);
            }

            // Lowest-latency paths from src within H hops: what a DGX learns from
            // its peers' answers, hop by hop. order: by latency, nearest first.
            // blocked: DGXs a path may end at but not pass through.
            function paths(N, src, H, blocked) {
                const n = N.n, lat = new Float64Array(n).fill(Infinity);
                const hops = new Int32Array(n).fill(-1), parent = new Int32Array(n).fill(-1), done = new Uint8Array(n);
                const heap = [];
                const push = (d, v) => {
                    heap.push([d, v]);
                    for (let i = heap.length - 1; i > 0;) {
                        const p = (i - 1) >> 1;
                        if (heap[p][0] <= heap[i][0]) break;
                        [heap[p], heap[i]] = [heap[i], heap[p]]; i = p;
                    }
                };
                const pop = () => {
                    const top = heap[0], last = heap.pop();
                    if (heap.length) {
                        heap[0] = last;
                        for (let i = 0; ;) {
                            const l = 2 * i + 1, r = l + 1;
                            let m = i;
                            if (l < heap.length && heap[l][0] < heap[m][0]) m = l;
                            if (r < heap.length && heap[r][0] < heap[m][0]) m = r;
                            if (m === i) break;
                            [heap[m], heap[i]] = [heap[i], heap[m]]; i = m;
                        }
                    }
                    return top;
                };
                lat[src] = 0; hops[src] = 0; push(0, src);
                const order = [];
                while (heap.length) {
                    const [d, v] = pop();
                    if (done[v]) continue;
                    done[v] = 1;
                    if (v !== src) order.push(v);
                    if (hops[v] >= H || (blocked && v !== src && blocked[v])) continue;
                    const a = N.adj[v], l = N.lat[v];
                    for (let k = 0; k < a.length; k++) {
                        const w = a[k], nd = d + l[k];
                        if (!done[w] && nd < lat[w]) { lat[w] = nd; hops[w] = hops[v] + 1; parent[w] = v; push(nd, w); }
                    }
                }
                return {lat, hops, parent, order};
            }

            // One design on one network: every requester asks for P.need extra
            // slots, in turn, on shared capacity.
            function simulate(N, R, P, mode, trace) {
                const n = N.n, isReq = new Array(n).fill(false);
                R.forEach(i => isReq[i] = true);
                const urgent = mode !== 'today';
                const H = mode === 'today' || mode === 'signal1' ? 1 : P.hops;
                const rem = [], offl = [];
                for (let i = 0; i < n; i++) {
                    const free = N.cap[i] - N.busy[i];
                    rem.push(isReq[i] ? 0 : Math.min(free, N.share[i] + (urgent ? P.reserve : 0)));
                    offl.push(isReq[i] ? 0 : N.busy[i]);
                }
                const role = new Array(n).fill(''), lendHop = new Array(n).fill(-1), edges = [], contacted = new Map();
                const out = {asked: 0, got: 0, full: 0, msgsFlood: 0, msgsGuided: 0, timeFlood: 0, timeGuided: 0, timeMax: 0,
                             direct: 0, backfill: 0, relay: 0, exposed: new Set(), hopSum: 0, hopMax: 0, latSum: 0,
                             extraDelaySum: 0, relaySlots: 0, byHop: {}};
                const mark = (i, kind, hop) => {
                    if (!role[i] || kind === 'direct') role[i] = kind;
                    if (lendHop[i] < 0 || hop < lendHop[i]) lendHop[i] = hop;
                };

                R.forEach(src => {
                    // Backfill moves work hop by hop, so its chains avoid DGXs
                    // that are asking themselves (they have no work to move).
                    const need = P.need, p = paths(N, src, H, mode === 'backfill' ? isReq : null);
                    let got = 0, farLat = 0, lastLat = 0, usedDrain = false;
                    const lenders = [];
                    for (const v of p.order) {
                        if (got >= need) break;
                        if (isReq[v]) continue;
                        const k = p.hops[v], chain = [];
                        for (let w = p.parent[v]; w !== src; w = p.parent[w]) chain.push(w);
                        // Backfill: every DGX on the way takes the next one's work
                        // into a slot of its own and moves its own work on; it
                        // can only free as many slots as it has work to move.
                        let capV = rem[v];
                        if (mode === 'backfill') for (const w of chain) capV = Math.min(capV, offl[w]);
                        if (mode === 'today' || mode === 'signal1') { if (k > 1) continue; }
                        const t = Math.min(capV, need - got);
                        if (t <= 0) continue;
                        rem[v] -= t;
                        if (mode === 'backfill') chain.forEach(w => offl[w] -= t);
                        got += t;
                        const kind = k === 1 ? 'direct' : mode;
                        out[kind] += t;
                        mark(v, kind, k);
                        if (mode === 'backfill') chain.forEach(w => mark(w, p.hops[w] === 1 ? 'direct' : 'backfill', p.hops[w]));
                        for (let w = v; w !== src; w = p.parent[w]) edges.push([p.parent[w], w, kind]);
                        if (mode === 'relay' && k >= 2) {
                            out.exposed.add(v);
                            chain.forEach(w => { if (p.hops[w] >= 2) out.exposed.add(w); });
                            const first = chain.length ? chain[chain.length - 1] : v;
                            out.extraDelaySum += (p.lat[v] - p.lat[first]) * t; out.relaySlots += t;
                        }
                        if (mode === 'backfill' && k >= 2) usedDrain = true;
                        out.hopSum += k * t; out.hopMax = Math.max(out.hopMax, k); out.latSum += p.lat[v] * t;
                        out.byHop[k] = (out.byHop[k] || 0) + t;
                        farLat = Math.max(farLat, p.lat[v]); lastLat = p.lat[v];
                        out.msgsGuided += 2 * k;
                        lenders.push({v, kind, t, lat: p.lat[v]});
                    }
                    let radii = [];
                    if (mode !== 'today') {
                        // Expanding search: the radius doubles until it covers the
                        // last lender used, or everything within the hop limit.
                        const reach = got >= need ? lastLat : (p.order.length ? p.lat[p.order[p.order.length - 1]] : 0);
                        radii = [RADIUS0];
                        while (radii[radii.length - 1] < reach) radii.push(radii[radii.length - 1] * 2);
                        const fwd = [[0, N.adj[src].length]].concat(p.order.filter(v => p.hops[v] < H).map(v => [p.lat[v], N.adj[v].length - 1]));
                        radii.forEach(rr => {
                            fwd.forEach(([l, d]) => { if (l <= rr) out.msgsFlood += d; });
                            out.timeFlood += 2 * rr;
                        });
                        const last = radii[radii.length - 1];
                        p.order.forEach(v => { if (p.lat[v] <= last) { const h = contacted.get(v); if (h === undefined || p.hops[v] < h) contacted.set(v, p.hops[v]); } });
                        const tg = 2 * farLat + (usedDrain ? DRAIN : 0);
                        out.timeFlood += usedDrain ? DRAIN : 0;
                        out.timeGuided += tg; out.timeMax = Math.max(out.timeMax, tg);
                    }
                    out.asked += need; out.got += got; if (got >= need) out.full++;
                    if (trace) {
                        const last = radii.length ? radii[radii.length - 1] : 0;
                        trace.push({src, lat: p.lat, parent: p.parent, hops: p.hops, radii, lenders, need, usedDrain,
                                    reached: p.order.filter(v => p.lat[v] <= last)});
                    }
                });
                R.forEach(i => role[i] = 'req');
                Object.assign(out, {role, lendHop, edges, contacted, H, requesters: R.length});
                return out;
            }

            const pct = (a, b) => b ? Math.round(100 * a / b) + '%' : '–';
            const num = v => Math.round(v).toLocaleString('en-US');
            const secs = v => v < 1 ? Math.round(v * 1000) + ' ms' : v.toFixed(1) + ' s';
            const td = s => '<td style=\"text-align:right;padding:4px 8px;\">' + s + '</td>';
            const hopsUsed = o => o.got ? (o.hopSum / o.got).toFixed(1) + ' / ' + o.hopMax : '–';

            function newNetwork() { seed = Math.floor(Math.random() * 1e9); run(); }

            function run() {
                const P = params();
                net = build(P, seed);
                req = requesters(net, P, seed);
                const results = MODES.map(m => [m, simulate(net, req, P, m.id)]);
                lastRun = {P, results};
                renderSummary(P);
                renderTable(P, results);
                document.getElementById('fs-sweep').innerHTML = 'Press “Sweep hop limit”.';
                stopAnim();
                draw(P, results.find(([m]) => m.id === P.mode)[1], Infinity);
            }

            function renderSummary(P) {
                const degs = net.adj.map(a => a.length);
                const isolated = degs.filter(d => d === 0).length;
                const cap = net.cap.reduce((a, b) => a + b, 0), busy = net.busy.reduce((a, b) => a + b, 0);
                const lats = [].concat(...net.lat).sort((a, b) => a - b);
                document.getElementById('fs-summary').innerHTML =
                    '<b style=\"color:var(--accent);\">' + num(net.n) + ' DGXs</b> · ' + num(degs.reduce((a, b) => a + b, 0) / 2) + ' pairings (' +
                    (degs.reduce((a, b) => a + b, 0) / net.n).toFixed(1) + ' per DGX' + (isolated ? ', ' + isolated + ' without any' : '') +
                    '; latency median ' + secs(lats[Math.floor(lats.length / 2)]) + ', longest ' + secs(lats[lats.length - 1]) + ') · ' +
                    num(cap) + ' slots, ' + pct(busy, cap) + ' busy · ' + req.length + ' DGX' + (req.length > 1 ? 's' : '') +
                    ' asking ' + P.need + ' extra slots each · hop limit ' + P.hops + ' · network #' + seed;
            }

            function renderTable(P, results) {
                let h = '<table style=\"width:100%;border-collapse:collapse;font-size:0.92em;\">' +
                    '<tr style=\"opacity:0.7;\"><td style=\"padding:4px 0;\">design</td>' + td('demand met') + td('DGXs fully served') +
                    td('slots: direct · backfill · relay') + td('hops used (avg / max)') + td('latency to lender (avg)') +
                    td('messages: expanding · guided') + td('time to capacity: expanding · guided') +
                    td('extra delay per relayed request') + td('non-paired DGXs that saw prompts') + '</tr>';
                results.forEach(([m, o]) => {
                    const sel = m.id === P.mode ? 'background:rgba(143,179,217,0.10);' : '';
                    const r = o.requesters;
                    h += '<tr style=\"border-top:1px solid var(--border);' + sel + '\"><td style=\"padding:5px 0;\">' + m.name + '</td>' +
                        td('<b>' + pct(o.got, o.asked) + '</b>') + td(o.full + ' / ' + r) +
                        td(o.direct + ' · ' + o.backfill + ' · ' + o.relay) + td(hopsUsed(o)) +
                        td(o.got ? secs(o.latSum / o.got) : '–') +
                        td(m.id === 'today' ? '0 (polling)' : num(o.msgsFlood / r) + ' · ' + num(o.msgsGuided / r)) +
                        td(m.id === 'today' ? 'known already' : secs(o.timeFlood / r) + ' · ' + secs(o.timeGuided / r)) +
                        td(o.relaySlots ? '+' + secs(o.extraDelaySum / o.relaySlots) : '–') +
                        td(o.exposed.size ? '<span style=\"color:var(--warn);\">' + o.exposed.size + '</span>' : '0') + '</tr>';
                });
                const sel = results.find(([m]) => m.id === P.mode)[1];
                const dist = Object.keys(sel.byHop).sort((a, b) => a - b).map(k => 'hop ' + k + ': ' + sel.byHop[k]).join(' · ');
                document.getElementById('fs-table').innerHTML = h + '</table>' +
                    '<div style=\"margin-top:6px;opacity:0.75;font-size:0.88em;\">Messages and time are per DGX asking. ' +
                    'Slots by hop for the design on the map: ' + (dist || 'none') + '</div>';
            }

            // Every hop limit on this network: where more hops stop helping.
            function sweepHops() {
                if (!lastRun) run();
                const P = params(), el = document.getElementById('fs-sweep');
                el.innerHTML = '<div class=\"loading\">Running ' + HOPS.length + ' hop limits…</div>';
                setTimeout(() => {
                    let h = '<table style=\"width:100%;border-collapse:collapse;font-size:0.92em;\"><tr style=\"opacity:0.7;\"><td></td>' +
                        '<td colspan=\"5\" style=\"text-align:center;padding:4px 8px;border-left:1px solid var(--border);\">Signal + backfill (prompts stay in pairings)</td>' +
                        '<td colspan=\"3\" style=\"text-align:center;padding:4px 8px;border-left:1px solid var(--border);\">Relay</td></tr>' +
                        '<tr style=\"opacity:0.7;\"><td style=\"padding:4px 0;\">hop limit</td>' + td('demand met') + td('hops used (avg / max)') +
                        td('messages: expanding · guided') + td('time: expanding · guided') + td('latency to lender') +
                        td('demand met') + td('hops used (avg / max)') + td('non-paired saw prompts') + '</tr>';
                    HOPS.forEach(H => {
                        const Q = Object.assign({}, P, {hops: H});
                        const b = simulate(net, req, Q, 'backfill'), r = simulate(net, req, Q, 'relay'), k = b.requesters;
                        h += '<tr style=\"border-top:1px solid var(--border);' + (H === P.hops ? 'background:rgba(143,179,217,0.10);' : '') + '\"><td style=\"padding:4px 0;\">' + H + '</td>' +
                            td('<b>' + pct(b.got, b.asked) + '</b>') + td(hopsUsed(b)) +
                            td(num(b.msgsFlood / k) + ' · ' + num(b.msgsGuided / k)) + td(secs(b.timeFlood / k) + ' · ' + secs(b.timeGuided / k)) +
                            td(b.got ? secs(b.latSum / b.got) : '–') +
                            td('<b>' + pct(r.got, r.asked) + '</b>') + td(hopsUsed(r)) +
                            td(r.exposed.size ? '<span style=\"color:var(--warn);\">' + r.exposed.size + '</span>' : '0') + '</tr>';
                    });
                    el.innerHTML = h + '</table><div style=\"margin-top:6px;opacity:0.7;font-size:0.88em;\">This network and these requesters; only the hop limit changes. Messages and time are per DGX asking.</div>';
                }, 30);
            }

            function compareSizes() {
                const P = params(), el = document.getElementById('fs-sizes');
                el.innerHTML = '<div class=\"loading\">Running 3 sizes × 5 networks…</div>';
                setTimeout(() => {
                    const sizes = [10, 100, 1000], seeds = [11, 22, 33, 44, 55];
                    const agg = {};
                    sizes.forEach(n => {
                        const Q = Object.assign({}, P, {n});
                        seeds.forEach(s => {
                            const N = build(Q, s), R = requesters(N, Q, s);
                            MODES.forEach(m => {
                                const o = simulate(N, R, Q, m.id), k = n + m.id;
                                const a = agg[k] || (agg[k] = {got: 0, asked: 0, msgsF: 0, msgsG: 0, req: 0, exposed: 0, hopSum: 0});
                                a.got += o.got; a.asked += o.asked; a.msgsF += o.msgsFlood; a.msgsG += o.msgsGuided;
                                a.req += o.requesters; a.exposed += o.exposed.size; a.hopSum += o.hopSum;
                            });
                        });
                    });
                    let h = '<table style=\"width:100%;border-collapse:collapse;font-size:0.92em;\"><tr style=\"opacity:0.7;\"><td></td>' +
                        sizes.map(n => '<td colspan=\"4\" style=\"text-align:center;padding:4px 8px;border-left:1px solid var(--border);\">' + n.toLocaleString('en-US') + ' DGXs</td>').join('') + '</tr>' +
                        '<tr style=\"opacity:0.7;\"><td style=\"padding:4px 0;\">design</td>' + sizes.map(() => td('demand met') + td('avg hops') + td('messages: expanding · guided') + td('non-paired saw prompts')).join('') + '</tr>';
                    MODES.forEach(m => {
                        h += '<tr style=\"border-top:1px solid var(--border);\"><td style=\"padding:5px 0;\">' + m.short + '</td>';
                        sizes.forEach(n => {
                            const a = agg[n + m.id];
                            h += td('<b>' + pct(a.got, a.asked) + '</b>') + td(a.got ? (a.hopSum / a.got).toFixed(1) : '–') +
                                 td(m.id === 'today' ? '0' : num(a.msgsF / a.req) + ' · ' + num(a.msgsG / a.req)) +
                                 td(a.exposed ? '<span style=\"color:var(--warn);\">' + num(a.exposed / seeds.length) + '</span>' : '0');
                        });
                        h += '</tr>';
                    });
                    el.innerHTML = h + '</table><div style=\"margin-top:6px;opacity:0.7;font-size:0.88em;\">Same settings as above (hop limit ' + P.hops + '), averaged over 5 random networks per size; scenarios with 10% of DGXs asking scale with the network.</div>';
                }, 30);
            }

            // ── Drawing ──────────────────────────────────────────────────────
            function colors() {
                const cs = getComputedStyle(document.documentElement);
                const c = (v, d) => (cs.getPropertyValue(v) || '').trim() || d;
                return {edge: c('--text-faint', '#828994'), node: c('--border-lt', '#525a66'), req: c('--err', '#d08080'),
                        direct: c('--ok', '#8fb87a'), backfill: c('--accent', '#8fb3d9'), relay: c('--warn', '#d4b23f'),
                        reached: c('--text-dim', '#a8aeb8'), bg: c('--panel', '#2b2f36')};
            }

            function draw(P, o, upTo) {
                const cv = document.getElementById('fs-canvas');
                if (!cv || !net) return;
                const w = cv.clientWidth || 800, hgt = Math.min(560, Math.max(320, Math.round(w * 0.55)));
                const dpr = window.devicePixelRatio || 1;
                cv.width = w * dpr; cv.height = hgt * dpr; cv.style.height = hgt + 'px';
                const g = cv.getContext('2d'); g.setTransform(dpr, 0, 0, dpr, 0, 0);
                const C = colors(), n = net.n, pad = 14;
                const X = i => pad + net.x[i] * (w - 2 * pad), Y = i => pad + net.y[i] * (hgt - 2 * pad);
                g.fillStyle = C.bg; g.fillRect(0, 0, w, hgt);
                g.strokeStyle = C.edge; g.globalAlpha = n <= 10 ? 0.5 : n <= 100 ? 0.25 : 0.07; g.lineWidth = 1;
                g.beginPath();
                net.adj.forEach((a, i) => a.forEach(j => { if (j > i) { g.moveTo(X(i), Y(i)); g.lineTo(X(j), Y(j)); } }));
                g.stroke(); g.globalAlpha = 1;
                const hopOf = v => o.contacted.get(v) || (o.lendHop[v] > 0 ? o.lendHop[v] : 0);
                g.lineWidth = n <= 100 ? 2.2 : 1.4;
                o.edges.forEach(([a, b, k]) => {
                    if (Math.max(hopOf(a), hopOf(b)) > upTo) return;
                    g.strokeStyle = C[k]; g.beginPath(); g.moveTo(X(a), Y(a)); g.lineTo(X(b), Y(b)); g.stroke();
                });
                const rad = n <= 10 ? 11 : n <= 100 ? 5.5 : 2.6;
                for (let i = 0; i < n; i++) {
                    const r = o.role[i], d = o.contacted.get(i);
                    let fill = C.node;
                    if (r === 'req') fill = C.req;
                    else if (r && o.lendHop[i] <= upTo) fill = C[r];
                    g.fillStyle = fill; g.beginPath(); g.arc(X(i), Y(i), r ? rad * 1.25 : rad, 0, 2 * Math.PI); g.fill();
                    if (d !== undefined && d > 0 && d <= upTo && !r) {
                        g.strokeStyle = C.reached; g.lineWidth = 1; g.beginPath(); g.arc(X(i), Y(i), rad + 2, 0, 2 * Math.PI); g.stroke();
                    }
                    if (n <= 10) {
                        g.fillStyle = C.reached; g.font = '11px ui-monospace, monospace';
                        g.fillText('dgx-' + (i + 1) + ' ' + net.busy[i] + '/' + net.cap[i], X(i) + rad + 4, Y(i) + 4);
                    }
                }
                const lbl = document.getElementById('fs-hop');
                if (lbl) lbl.textContent = upTo === Infinity ? 'Showing the end state.' : 'Hop ' + upTo + ' of ' + o.H;
            }

            function stopAnim() {
                if (anim) { cancelAnimationFrame(anim); anim = null; }
            }

            // ▶ Play: the signal in simulated time. One ms of latency takes
            // fs-speed ms on screen. Expanding search: each stage floods the
            // network again up to its radius (dots on the pairings), offers
            // travel back, a lender lights up when its offer reaches the DGX
            // asking. Guided: requests go straight along the chosen paths.
            // skip: start that many seconds into the animation (tests, screenshots).
            function play(skip) {
                if (!lastRun) run();
                stopAnim();
                const P = params(), mode = P.mode;
                const view = document.getElementById('fs-anim').value;
                const speed = document.getElementById('fs-speed').value;
                const trace = [];
                simulate(net, req, P, mode, trace);
                const shown = trace.slice(0, 25);
                const lbl = document.getElementById('fs-hop');
                if (mode === 'today') {
                    draw(P, lastRun.results.find(([m]) => m.id === mode)[1], Infinity);
                    lbl.textContent = 'Today: no signal; each DGX already knows its peers\\' free slots from the 5 s poll.';
                    return;
                }
                // Stage start times (expanding: every stage waits for its radius
                // there and back); the end of the animation.
                shown.forEach(tr => {
                    tr.starts = []; let t0 = 0;
                    tr.radii.forEach(r => { tr.starts.push(t0); t0 += 2 * r; });
                    tr.end = view === 'guided' ? 2 * Math.max(0, ...tr.lenders.map(l => l.lat)) : t0;
                    tr.found = l => view === 'guided' ? 2 * l.lat
                                 : tr.starts[tr.radii.findIndex(r => r >= l.lat)] + 2 * l.lat;
                });
                const end = Math.max(0.001, ...shown.map(tr => tr.end));
                // Stages are the same for every DGX asking (20, 40, 80 … ms),
                // only how many it needs differs. \"stage N\": each stage gets N
                // seconds on screen, however small its radius; \"xN\": 1 ms of
                // latency takes N ms.
                const radii = [RADIUS0], starts = [0];
                while (starts[starts.length - 1] + 2 * radii[radii.length - 1] < end) {
                    starts.push(starts[starts.length - 1] + 2 * radii[radii.length - 1]); radii.push(radii[radii.length - 1] * 2);
                }
                const simAt = real => {
                    if (speed.startsWith('x')) return real / +speed.slice(1);
                    const D = +speed.slice(5);
                    if (view === 'guided') return real / (2 * D) * end;
                    const i = Math.floor(real / D);
                    return i >= radii.length ? end : starts[i] + (real - i * D) / D * 2 * radii[i];
                };
                const C = colors(), t0real = performance.now() - 1000 * (+skip || 0);
                const frame = now => {
                    const t = Math.min(end, simAt(Math.max(0, now - t0real) / 1000)) || 0;
                    drawFrame(P, shown, t, view, C);
                    const stage = view === 'guided' ? ' · guided: straight to the capacity its peers reported' : (() => {
                        let s = 0; starts.forEach((st, i) => { if (t >= st) s = i; });
                        return ' · search radius ' + secs(radii[s]) + ' (stage ' + (s + 1) + ' of ' + radii.length + ')';
                    })();
                    const foundN = shown.reduce((a, x) => a + x.lenders.filter(l => x.found(l) <= t).reduce((b, l) => b + l.t, 0), 0);
                    const needN = shown.reduce((a, x) => a + x.need, 0);
                    lbl.textContent = 't = ' + secs(t) + stage + ' · ' + foundN + ' of ' + needN + ' slots found' +
                        (trace.length > shown.length ? ' · animating the first ' + shown.length + ' of ' + trace.length + ' DGXs asking' : '') +
                        (t >= end && shown.some(x => x.usedDrain) ? ' · backfill then waits ~' + DRAIN + ' s for running requests to finish (not animated)' : '');
                    if (t < end) anim = requestAnimationFrame(frame); else anim = null;
                };
                anim = requestAnimationFrame(frame);
            }

            function drawFrame(P, shown, t, view, C) {
                const cv = document.getElementById('fs-canvas');
                if (!cv || !net) return;
                const w = cv.clientWidth || 800, hgt = Math.min(560, Math.max(320, Math.round(w * 0.55)));
                const dpr = window.devicePixelRatio || 1;
                if (cv.width !== w * dpr) { cv.width = w * dpr; cv.height = hgt * dpr; cv.style.height = hgt + 'px'; }
                const g = cv.getContext('2d'); g.setTransform(dpr, 0, 0, dpr, 0, 0);
                const n = net.n, pad = 14;
                const X = i => pad + net.x[i] * (w - 2 * pad), Y = i => pad + net.y[i] * (hgt - 2 * pad);
                const rad = n <= 10 ? 11 : n <= 100 ? 5.5 : 2.6, dot = n <= 100 ? 3.2 : 2.6;
                g.fillStyle = C.bg; g.fillRect(0, 0, w, hgt);
                g.strokeStyle = C.edge; g.globalAlpha = n <= 10 ? 0.5 : n <= 100 ? 0.25 : 0.07; g.lineWidth = 1;
                g.beginPath();
                net.adj.forEach((a, i) => a.forEach(j => { if (j > i) { g.moveTo(X(i), Y(i)); g.lineTo(X(j), Y(j)); } }));
                g.stroke(); g.globalAlpha = 1;
                const reached = new Set(), lit = new Map(), dots = [], back = [];
                shown.forEach(tr => {
                    const along = (u, v, f) => dots.push([X(u) + (X(v) - X(u)) * f, Y(u) + (Y(v) - Y(u)) * f]);
                    const pathTo = v => { const p = []; for (let x = v; x !== tr.src; x = tr.parent[x]) p.push(x); p.push(tr.src); return p.reverse(); };
                    // Offers on their way back, and lenders whose offer arrived.
                    tr.lenders.forEach(l => {
                        const tf = tr.found(l), ts = tf - 2 * l.lat;
                        if (t >= tf) { lit.set(l.v, l.kind); pathTo(l.v).forEach((x, i, arr) => { if (i) back.push([arr[i - 1], x, l.kind]); }); return; }
                        if (t < ts + l.lat) return;
                        const tau = t - ts - l.lat, p = pathTo(l.v).reverse();
                        for (let i = 1; i < p.length; i++) {
                            const a = tr.lat[p[i - 1]] - tr.lat[p[i]];
                            const sofar = l.lat - tr.lat[p[i - 1]];
                            if (tau >= sofar && tau < sofar + a) { const f = (tau - sofar) / a; dots.push([X(p[i - 1]) + (X(p[i]) - X(p[i - 1])) * f, Y(p[i - 1]) + (Y(p[i]) - Y(p[i - 1])) * f, 'offer']); }
                        }
                    });
                    if (view === 'guided') {
                        tr.lenders.forEach(l => {
                            if (t > l.lat) return;
                            pathTo(l.v).forEach((x, i, arr) => {
                                if (!i) return;
                                const u = arr[i - 1];
                                if (t >= tr.lat[x]) { reached.add(x); return; }
                                if (t >= tr.lat[u]) along(u, x, (t - tr.lat[u]) / (tr.lat[x] - tr.lat[u]));
                            });
                        });
                        tr.lenders.forEach(l => { if (t >= l.lat) pathTo(l.v).forEach(x => reached.add(x)); });
                    } else {
                        let s = 0; tr.starts.forEach((st, i) => { if (t >= st) s = i; });
                        const tau = t - tr.starts[s], r = tr.radii[s];
                        for (let k = 0; k < s; k++) tr.reached.forEach(v => { if (tr.lat[v] <= tr.radii[k]) reached.add(v); });
                        tr.reached.forEach(v => {
                            if (tr.lat[v] > r) return;
                            const u = tr.parent[v];
                            if (tau >= tr.lat[v]) reached.add(v);
                            else if (tau >= tr.lat[u]) along(u, v, (tau - tr.lat[u]) / (tr.lat[v] - tr.lat[u]));
                        });
                    }
                });
                g.lineWidth = n <= 100 ? 2.2 : 1.4;
                back.forEach(([a, b, k]) => { g.strokeStyle = C[k]; g.beginPath(); g.moveTo(X(a), Y(a)); g.lineTo(X(b), Y(b)); g.stroke(); });
                const asking = new Set(req);
                for (let i = 0; i < n; i++) {
                    let fill = C.node, big = false;
                    if (asking.has(i)) { fill = C.req; big = true; }
                    else if (lit.has(i)) { fill = C[lit.get(i)]; big = true; }
                    g.fillStyle = fill; g.beginPath(); g.arc(X(i), Y(i), big ? rad * 1.25 : rad, 0, 2 * Math.PI); g.fill();
                    if (reached.has(i) && !big) {
                        // Reached: filled light, so the wave reads even at 1000 DGXs.
                        g.fillStyle = C.reached; g.globalAlpha = 0.85; g.beginPath(); g.arc(X(i), Y(i), rad + 0.6, 0, 2 * Math.PI); g.fill(); g.globalAlpha = 1;
                        if (n <= 100) { g.strokeStyle = C.reached; g.lineWidth = 1; g.beginPath(); g.arc(X(i), Y(i), rad + 2, 0, 2 * Math.PI); g.stroke(); }
                    }
                    if (n <= 10) { g.fillStyle = C.reached; g.font = '11px ui-monospace, monospace'; g.fillText('dgx-' + (i + 1) + ' ' + net.busy[i] + '/' + net.cap[i], X(i) + rad + 4, Y(i) + 4); }
                }
                dots.forEach(([x, y, k]) => {
                    g.fillStyle = k === 'offer' ? C.direct : '#ffffff';
                    g.beginPath(); g.arc(x, y, dot, 0, 2 * Math.PI); g.fill();
                });
            }

            function redraw() {
                if (!lastRun) return run();
                const P = params();
                stopAnim();
                renderTable(P, lastRun.results);
                draw(P, lastRun.results.find(([m]) => m.id === P.mode)[1], Infinity);
            }

            return {run, newNetwork, compareSizes, sweepHops, play, stop: () => { stopAnim(); redraw(); }, redraw, open: () => { if (!lastRun) run(); else redraw(); }};
        })();
        window.addEventListener('resize', () => {
            const t = document.getElementById('fedsim');
            if (t && t.classList.contains('active')) fedSim.redraw();
        });

        // Alerts tab: GET /federation/alerts (incidents) on vllm-proxy;
        // POST /alerts/ack. The unread count shows on the tab and on the
        // Overview button, refreshed every 30 s on every page.
        function alertsTime(sec) {
            if (!sec) return '';
            const d = new Date(sec * 1000);
            return d.toLocaleDateString() + ' ' + d.toLocaleTimeString([], {hour: '2-digit', minute: '2-digit'});
        }
        function alertsAgo(sec) {
            const s = Math.max(0, Math.floor(Date.now() / 1000) - sec);
            if (s < 90) return s + ' s';
            if (s < 5400) return Math.round(s / 60) + ' min';
            if (s < 172800) return Math.round(s / 3600) + ' h';
            return Math.round(s / 86400) + ' d';
        }
        function setAlertsBadge(n) {
            ['alerts-badge-group', 'alerts-badge-tab'].forEach(id => {
                const b = document.getElementById(id);
                if (!b) return;
                b.hidden = !(n > 0);
                b.textContent = n > 0 ? String(n) : '';
            });
        }
        function refreshAlertsBadge() {
            proxyRequest('vllm_proxy', '/federation/alerts', 'GET').then(d => {
                if (d && typeof d.open_unacked === 'number') setAlertsBadge(d.open_unacked);
            });
        }
        function ackAlerts(keys) {
            const body = keys ? {keys: keys} : {all: true};
            proxyRequest('vllm_proxy', '/alerts/ack', 'POST', body).then(() => loadAlerts());
        }
        function loadAlerts() {
            const el = document.getElementById('alerts-body');
            const openOnly = document.getElementById('alerts-open-only').checked;
            proxyRequest('vllm_proxy', '/federation/alerts', 'GET').then(d => {
                if (!d || !Array.isArray(d.incidents)) {
                    el.innerHTML = '<div class=\"info-box\" style=\"color:var(--warn);\">Could not read the alerts: ' + esc(JSON.stringify(d && d.error || d)) + '</div>';
                    return;
                }
                setAlertsBadge(d.open_unacked || 0);
                const all = d.incidents;
                const shown = openOnly ? all.filter(i => i.state === 'open') : all;
                const open = all.filter(i => i.state === 'open').length;
                document.getElementById('alerts-summary').textContent =
                    open + ' open, ' + (d.open_unacked || 0) + ' unacknowledged, ' + all.length + ' in all' +
                    (d.outbox ? ' · ' + d.outbox + ' waiting to be delivered to a partner' : '');
                if (!shown.length) {
                    el.innerHTML = '<div class=\"info-box\">' + (openOnly ? 'No open alerts.' : 'No alerts yet.') + '</div>';
                    return;
                }
                const sevColor = {critical: 'var(--err)', warning: 'var(--warn)', info: 'var(--accent)'};
                let h = '<table style=\"width:100%;border-collapse:collapse;font-size:0.92em;\">' +
                    '<tr style=\"opacity:0.7;\"><td style=\"padding:4px 6px;\">state</td><td>severity</td><td>about</td><td>what</td>' +
                    '<td>since</td><td>seen by</td><td>last update</td><td></td></tr>';
                shown.forEach(i => {
                    const isOpen = i.state === 'open';
                    const unread = isOpen && !i.acked;
                    const stateCell = isOpen
                        ? '<span style=\"color:' + (sevColor[i.severity] || 'var(--warn)') + ';font-weight:600;\">● open</span>'
                        : '<span style=\"color:var(--ok);\">✓ resolved</span>';
                    h += '<tr style=\"border-top:1px solid var(--border);' + (isOpen ? '' : 'opacity:0.65;') + (unread ? 'background:rgba(212,178,63,0.08);' : '') + '\">' +
                        '<td style=\"padding:6px;white-space:nowrap;\">' + stateCell + '</td>' +
                        '<td style=\"color:' + (sevColor[i.severity] || 'inherit') + ';\">' + esc(i.severity) + '</td>' +
                        '<td><b>' + esc(i.about) + '</b></td>' +
                        '<td>' + esc(i.text) + '<div style=\"opacity:0.6;font-size:0.88em;\">' + esc(i.type) + '</div></td>' +
                        '<td style=\"white-space:nowrap;\" title=\"' + esc(alertsTime(i.since)) + '\">' + esc(alertsAgo(i.since)) + ' ago</td>' +
                        '<td>' + (i.observers || []).map(esc).join(', ') + '</td>' +
                        '<td style=\"white-space:nowrap;\">' + esc(alertsTime(i.updated)) + '</td>' +
                        '<td>' + (unread ? '<button onclick=\"ackAlerts([' + esc(JSON.stringify(i.key)).replace(/\"/g, '&quot;') + '])\">Acknowledge</button>' : '') + '</td></tr>';
                });
                el.innerHTML = h + '</table>';
            });
        }
        refreshAlertsBadge();
        setInterval(refreshAlertsBadge, 30000);

        // Reachable tab: the relay block of /federation (vllm_relay).
        function loadReachable() {
            const el = document.getElementById('reachable-body');
            el.innerHTML = '<div class=\"loading\">Loading...</div>';
            const consent = c => !c ? 'none' :
                'send ' + (c.send.length ? c.send.map(esc).join(', ') : 'nothing') +
                ' · relay ' + (c.relay ? 'yes' : 'no') +
                ' · serve ' + (c.serve.length ? c.serve.map(esc).join(', ') : 'nothing');
            const ok = '<span style=\"color:var(--ok, #4ade80);\">', warn = '<span style=\"color:var(--warn, #fbbf24);\">';
            proxyRequest('vllm_proxy', '/federation', 'GET').then(f => {
                const r = (f && f.relay) || null;
                if (!r) { el.innerHTML = '<div class=\"info-box\">Federation off, or this vllm-proxy has no relay cards yet.</div>'; return; }
                const o = r.own;
                let html = '<div class=\"info-box\" style=\"margin-bottom:12px;\"><b style=\"color:var(--accent);\">This DGX</b> — ' +
                    (o ? esc(o.node) + ', owner ' + (o.owner ? esc(o.owner) : warn + 'no owner key yet</span>') +
                         '<div style=\"margin-top:6px;\">Consent: ' + consent(o.owner ? o.consent : null) + '</div>' +
                         '<div style=\"margin-top:4px;opacity:0.7;\">card ' + esc(o.id.slice(0, 16)) + '… · charter ' + o.charter.map(h => esc(h.slice(0, 12))).join(', ') +
                         ' · until ' + esc(o.expires_at) + ' · at most ' + r.hops + ' hops</div>'
                       : warn + 'no card: no certificate yet</span>') + '</div>';
                html += '<div class=\"info-box\" style=\"margin-bottom:12px;\"><b style=\"color:var(--accent);\">Partners&#39; cards</b>';
                (r.partners || []).forEach(p => {
                    const c = p.card;
                    html += '<div style=\"margin-top:6px;\">' + esc(p.name) + ' — ' +
                        (!c ? warn + 'no card yet</span>'
                            : (c.matches_pin ? ok + 'the certificate pinned here</span>' : warn + 'NOT the certificate pinned here</span>') +
                              ', owner ' + (c.owner ? esc(c.owner) : 'none') + ' · ' + consent(c.owner ? c.consent : null)) + '</div>';
                });
                if (!(r.partners || []).length) html += '<div style=\"margin-top:6px;opacity:0.7;\">no partner answers</div>';
                html += '</div>';
                const routes = r.routes || [];
                html += '<div class=\"info-box\"><b style=\"color:var(--accent);\">Routes the partners offer</b>';
                if (!routes.length) {
                    html += '<div style=\"margin-top:6px;opacity:0.7;\">none: a partner offers routes only when its owner consented to relay, and only to DGXs that consented to serve</div>';
                } else {
                    html += '<table style=\"width:100%;margin-top:8px;border-collapse:collapse;font-size:0.92em;\">' +
                            '<tr style=\"opacity:0.7;\"><td>model</td><td>DGX</td><td>owner</td><td>through</td><td style=\"text-align:right;\">slots</td><td style=\"text-align:right;\">ms</td><td>could be used</td></tr>';
                    routes.forEach(x => {
                        html += '<tr style=\"border-top:1px solid var(--border);\"><td style=\"padding:3px 0;\">' + esc(x.model) + '</td><td>' + esc(x.to) +
                                '</td><td>' + esc(x.owner || '') + '</td><td>' + x.path.map(esc).join(' → ') + '</td><td style=\"text-align:right;\">' + x.slots +
                                '</td><td style=\"text-align:right;\">' + x.rtt_ms + '</td><td>' +
                                (x.usable ? ok + 'yes</span>' : warn + 'no: ' + x.why_not.map(esc).join('; ') + '</span>') + '</td></tr>';
                    });
                    html += '</table>';
                }
                html += '<div style=\"margin-top:6px;opacity:0.7;\">' + (r.cards_known || 0) + ' card(s) held from partners</div></div>';
                el.innerHTML = html;
            }).catch(e => {
                el.innerHTML = '<div class=\"info-box\" style=\"color:var(--warn, #fbbf24);\">Could not read the relay view: ' + esc(String(e)) + '</div>';
            });
        }

        // Ledger tab: /federation/ledger (this DGX's count and each peer's own
        // count of the same work) and /federation (members, shared token).
        function loadLedger() {
            const el = document.getElementById('ledger-body');
            el.innerHTML = '<div class=\"loading\">Loading...</div>';
            const n = v => (typeof v === 'number' ? v : 0).toLocaleString('en-US');
            const signed = v => (v > 0 ? '+' : '') + n(v);
            Promise.all([
                proxyRequest('vllm_proxy', '/federation/ledger', 'GET'),
                proxyRequest('vllm_proxy', '/federation', 'GET')
            ]).then(([l, f]) => {
                const self = (l && l.self) || 'this DGX';
                const peers = (l && l.peers) || [];
                let html = '';
                if (!peers.length) {
                    el.innerHTML = '<div class=\"info-box\">No peer in the ledger yet.</div>';
                    return;
                }
                peers.forEach(p => {
                    const g = p.given || {}, r = p.received || {};
                    const bal = p.balance || 0;
                    const owes = bal > 0 ? esc(p.peer) + ' owes ' + esc(self) + ' ' + n(bal) + ' credits'
                               : bal < 0 ? esc(self) + ' owes ' + esc(p.peer) + ' ' + n(-bal) + ' credits'
                               : 'even';
                    const balColor = bal > 0 ? 'var(--ok, #4ade80)' : bal < 0 ? 'var(--warn, #fbbf24)' : 'var(--text)';
                    const theirs = p.peer_counts;
                    const diff = p.difference;
                    const agree = diff && !diff.given && !diff.received;
                    const check = !theirs ? '<span style=\"opacity:0.7;\">the peer has not reported yet</span>'
                                : agree ? '<span style=\"color:var(--ok, #4ade80);\">both sides agree</span>'
                                : '<span style=\"color:var(--warn, #fbbf24);\">differs: given ' + signed(diff.given) + ', received ' + signed(diff.received) + ' (a request in flight, or a real disagreement if it stays)</span>';
                    html += '<div class=\"info-box\" style=\"margin-bottom:12px;\">';
                    html += '<div style=\"display:flex;justify-content:space-between;align-items:baseline;flex-wrap:wrap;gap:8px;\">' +
                            '<b style=\"color:var(--accent);font-size:1.1em;\">' + esc(self) + ' ↔ ' + esc(p.peer) + '</b>' +
                            '<span style=\"color:' + balColor + ';font-weight:600;\">balance ' + signed(bal) + ' — ' + owes + '</span></div>';
                    // The balance of each machine: this DGX's, and the peer's (its mirror).
                    html += '<table style=\"width:100%;margin-top:10px;border-collapse:collapse;\">' +
                            '<tr style=\"opacity:0.7;\"><td></td><td style=\"text-align:right;\">given</td><td style=\"text-align:right;\">received</td><td style=\"text-align:right;\">balance</td></tr>' +
                            '<tr style=\"border-top:1px solid var(--border);\"><td style=\"padding:4px 0;\">' + esc(self) + ' <span style=\"opacity:0.6;\">(its count)</span></td>' +
                            '<td style=\"text-align:right;\">' + n(g.credits) + '</td><td style=\"text-align:right;\">' + n(r.credits) + '</td><td style=\"text-align:right;font-weight:600;\">' + signed(bal) + '</td></tr>';
                    if (theirs) {
                        html += '<tr style=\"border-top:1px solid var(--border);\"><td style=\"padding:4px 0;\">' + esc(p.peer) + ' <span style=\"opacity:0.6;\">(its own count)</span></td>' +
                                '<td style=\"text-align:right;\">' + n(theirs.given) + '</td><td style=\"text-align:right;\">' + n(theirs.received) + '</td><td style=\"text-align:right;font-weight:600;\">' + signed((theirs.given || 0) - (theirs.received || 0)) + '</td></tr>';
                    }
                    html += '</table><div style=\"margin-top:6px;\">' + check + '</div>';
                    // Per model and in tokens.
                    const models = Array.from(new Set(Object.keys(g.models || {}).concat(Object.keys(r.models || {})))).sort();
                    html += '<table style=\"width:100%;margin-top:10px;border-collapse:collapse;font-size:0.92em;\">' +
                            '<tr style=\"opacity:0.7;\"><td>model</td><td style=\"text-align:right;\">credits given</td><td style=\"text-align:right;\">credits received</td></tr>';
                    models.forEach(m => {
                        html += '<tr style=\"border-top:1px solid var(--border);\"><td style=\"padding:3px 0;\">' + esc(m) + '</td>' +
                                '<td style=\"text-align:right;\">' + n((g.models || {})[m]) + '</td><td style=\"text-align:right;\">' + n((r.models || {})[m]) + '</td></tr>';
                    });
                    html += '<tr style=\"border-top:1px solid var(--border);opacity:0.8;\"><td style=\"padding:3px 0;\">requests · prompt tokens · generated tokens</td>' +
                            '<td style=\"text-align:right;\">' + n(g.requests) + ' · ' + n(g.prompt_tokens) + ' · ' + n(g.generated_tokens) + '</td>' +
                            '<td style=\"text-align:right;\">' + n(r.requests) + ' · ' + n(r.prompt_tokens) + ' · ' + n(r.generated_tokens) + '</td></tr></table>';
                    html += '</div>';
                });
                const w = (l && l.weights) || {};
                const mw = Object.entries(w.models || {}).map(([k, v]) => esc(k) + ' ' + v).join(', ') || 'none (all 1)';
                html += '<div class=\"info-box\" style=\"opacity:0.85;\"><b style=\"color:var(--accent);\">Weights</b> — prompt ' + esc(String(w.prompt)) +
                        ', generated ' + esc(String(w.generated)) + '; model weights: ' + mw +
                        ' <span style=\"opacity:0.7;\">(the same on every DGX; maintenance/credit_calibrate.sh)</span>';
                const members = (f && f.members) || [];
                html += '<div style=\"margin-top:6px;\"><b style=\"color:var(--accent);\">Members</b> — ' +
                        (members.length ? members.map(esc).join(', ') : 'none') +
                        '; shared token ' + (f && f.shared_token_accepted ? 'still accepted' : 'off') + '</div></div>';
                el.innerHTML = html;
            }).catch(e => {
                el.innerHTML = '<div class=\"info-box\" style=\"color:var(--warn, #fbbf24);\">Could not read the ledger: ' + esc(String(e)) + '</div>';
            });
        }

        function loadMemProxy() {
            const el = document.getElementById('mp-body');
            el.innerHTML = '<div class=\"loading\">Probing backends...</div>';
            proxyRequest('hybrid_memory_proxy', '/health', 'GET').then(h => {
                let html = '<div class=\"info-box\"><b style=\"color:var(--accent);\">Proxy health</b><div style=\"margin-top:6px;\">' +
                           kvTable(h) + '</div></div>';
                html += '<div class=\"info-box\" style=\"margin-top:12px;\"><b style=\"color:var(--accent);\">Endpoints</b>' +
                    '<div style=\"opacity:0.8;margin-top:6px;font-size:0.92em;\">' +
                    'POST /memory/add &middot; POST /memory/search &middot; POST /hybrid/search<br>' +
                    'POST /memory/letta/add &middot; POST /memory/letta/search &middot; POST /memory/lightrag/query<br>' +
                    'GET /health' +
                    '</div></div>';
                html += '<div id=\"mp-probes\"></div>';
                el.innerHTML = html;

                const box = document.getElementById('mp-probes');
                box.innerHTML = '<div class=\"info-box\" style=\"margin-top:12px;\"><b style=\"color:var(--accent);\">Live backend probes</b>' +
                                '<div id=\"mp-rows\" style=\"margin-top:8px;\"></div></div>';
                const rows = document.getElementById('mp-rows');
                MP_PROBES.forEach(p => {
                    const id = 'mp-' + p.name;
                    rows.innerHTML += '<div id=\"' + id + '\" style=\"padding:4px 0;border-top:1px solid var(--border);\">' +
                                      esc(p.name) + ' <span style=\"opacity:0.6;\">probing…</span></div>';
                });
                MP_PROBES.forEach(p => {
                    proxyRequest('hybrid_memory_proxy', '/memory/search', 'POST', p.body).then(r => {
                        const cell = document.getElementById('mp-' + p.name);
                        if (!cell) return;
                        const failed = !r || r.error;
                        // An empty result is a healthy backend with nothing
                        // to say — distinct from one that failed to answer.
                        const hits = r && (r.count != null ? r.count
                                     : (r.results ? r.results.length : (r.context ? 1 : 0)));
                        cell.innerHTML = '<b style=\"color:var(--accent);\">' + esc(p.name) + '</b> ' +
                            (failed ? '<span style=\"color:var(--err);\">FAILED</span> <span style=\"opacity:0.6;\">' +
                                       esc(r && r.error ? r.error : 'no response') + '</span>'
                                    : '<span style=\"color:var(--ok);\">answered</span> <span style=\"opacity:0.6;\">' +
                                       (hits ? hits + ' result(s)' : 'reachable, no matches') + '</span>');
                    });
                });
            });
        }

        // ── Embedded upstream UIs ─────────────────────────────────────
        // Loaded lazily on tab open, not at page load: these are full
        // applications, and booting two of them behind every dashboard
        // visit would be wasteful. The src is built from the viewing
        // hostname because the iframe is fetched by the BROWSER, not by
        // the dashboard — a container-internal name would not resolve.
        function openEmbedded(frameId, linkId, port, path) {
            const host = window.location.hostname || '127.0.0.1';
            // The owner's page (:9240) is HTTPS: it signs with the browser's crypto.
            const url = (port === 9240 ? 'https://' : 'http://') + host + ':' + port + path;
            const f = frameId ? document.getElementById(frameId) : null;
            const a = document.getElementById(linkId);
            if (a) a.href = url;
            if (f && f.getAttribute('src') !== url) f.setAttribute('src', url);
        }

        // ── codebase-memory-mcp UI ────────────────────────────────────
        // Probed via the dashboard (which reaches the host through
        // host.docker.internal) before the frame is pointed at it. The
        // iframe itself is loaded by the BROWSER, so its URL uses the
        // viewing hostname — the two paths to the same service are
        // genuinely different, and conflating them is what makes this
        // kind of integration mysteriously fail.
        function loadCbmUi() {
            const st = document.getElementById('cbm-status');
            const frame = document.getElementById('cbm-frame');
            const host = window.location.hostname || '127.0.0.1';
            const url = 'http://' + host + ':7777/';
            const open = document.getElementById('cbm-open');
            if (open) open.href = url;
            st.innerHTML = '<span class=\"loading\">Probing ' + esc(url) + '…</span>';
            frame.style.display = 'none';

            // Up/down only: ui-gate answers /__fvllmp/up for the UI without a login.
            proxyRequest('codebase_mcp', '/__fvllmp/up', 'GET').then(r => {
                const reachable = !!(r && r.up);
                if (reachable) {
                    st.innerHTML = '<span style=\"color:var(--ok);\">Reachable</span> — ' +
                        'embedding its interface below.';
                    frame.style.display = 'block';
                    if (frame.getAttribute('src') !== url) frame.setAttribute('src', url);
                } else {
                    st.innerHTML = '<b>Not running.</b>' +
                        '<div style=\"color:var(--text-dim);margin-top:6px;line-height:1.6;\">' +
                        'The code-graph service (codebase-memory-mcp, published on port 7777 ' +
                        'by ui-gate) is not answering. Check it with ' +
                        '<code>docker compose ps code-graph</code>, then press Probe again.' +
                        '</div>';
                }
            });
        }

        // ── Graph view (graphiti) ─────────────────────────────────────
        let gvNetwork = null;

        function loadGraphView() {
            const sum = document.getElementById('gv-summary');
            const link = document.getElementById('fdb-link');
            // Built from the viewing host, same reason as the interfaces tab.
            if (link) link.href = 'http://' + (window.location.hostname || '127.0.0.1') + ':9107/';
            sum.innerHTML = '<span class=\"loading\">Loading graph…</span>';
            proxyRequest('graphiti', '/api/graph?limit=200', 'GET').then(d => {
                const edges = (d && d.edges) || [];
                const nodes = (d && d.nodes) || [];
                if (!edges.length) {
                    sum.innerHTML = 'Graph is empty. Entities are extracted when a turn is ' +
                        'written to graphiti — no route currently targets it, so it fills only ' +
                        'from direct writes or the test suite.';
                    if (gvNetwork) { gvNetwork.destroy(); gvNetwork = null; }
                    document.getElementById('gv-canvas').innerHTML = '';
                    return;
                }
                sum.innerHTML = '<b>' + nodes.length + '</b> entities, <b>' + edges.length +
                                '</b> relationships';
                renderNetwork(nodes, edges);
            });
        }

        function renderNetwork(nodes, edges) {
            const el = document.getElementById('gv-canvas');
            if (typeof vis === 'undefined') {
                // vis is loaded from a CDN; say so plainly rather than
                // leaving an empty rectangle that looks like no data.
                el.innerHTML = '<div style=\"padding:14px;\" class=\"error\">Graph library ' +
                    '(vis-network) did not load from the CDN — the data is present but cannot ' +
                    'be drawn. Use the FalkorDB Browser link above.</div>';
                return;
            }
            const nodeData = nodes.map(n => ({
                id: n, label: n, shape: 'box',
                color: {background: '#262b34', border: '#5a6675',
                        highlight: {background: '#2f3540', border: '#7aa2c8'}},
                font: {color: '#d6d9de', size: 13, face: 'ui-monospace, monospace'},
                margin: 8
            }));
            const edgeData = edges.map((e, i) => ({
                id: i, from: e.source, to: e.target, label: e.relation,
                arrows: 'to', color: {color: '#5d7a68', highlight: '#7aa2c8'},
                font: {color: '#949aa4', size: 11, strokeWidth: 0,
                       face: 'ui-monospace, monospace'},
                smooth: {type: 'continuous'}
            }));
            if (gvNetwork) gvNetwork.destroy();
            gvNetwork = new vis.Network(el,
                {nodes: new vis.DataSet(nodeData), edges: new vis.DataSet(edgeData)},
                {
                    physics: {stabilization: {iterations: 150},
                              barnesHut: {springLength: 160, gravitationalConstant: -6000}},
                    interaction: {hover: true, tooltipDelay: 150},
                    layout: {improvedLayout: true}
                });
        }

        function fitGraph() { if (gvNetwork) gvNetwork.fit({animation: true}); }

        // ── Documents view (lightrag) ─────────────────────────────────
        function loadDocsView() {
            const sum = document.getElementById('dv-summary');
            const list = document.getElementById('dv-list');
            document.getElementById('dv-results').innerHTML = '';
            sum.innerHTML = '<span class=\"loading\">Loading…</span>';
            Promise.all([
                proxyRequest('lightrag', '/api/documents/stats', 'GET'),
                proxyRequest('lightrag', '/api/documents/list?limit=50', 'GET')
            ]).then(([st, dl]) => {
                const docs = (dl && dl.documents) || [];
                if (!docs.length) {
                    sum.innerHTML = 'No documents ingested. lightrag is read-only from the ' +
                        'router by design — content is ingested out-of-band via ' +
                        '<code>POST /api/documents/add</code>.';
                    list.innerHTML = '';
                    return;
                }
                sum.innerHTML = '<b>' + (st.documents || docs.length) + '</b> document(s), <b>' +
                    (st.chunks || 0) + '</b> chunks (' + (st.embedded || 0) + ' embedded, ' +
                    (st.keyword_only || 0) + ' keyword-only)';
                const max = Math.max.apply(null, docs.map(d => d.chunks || 0)) || 1;
                list.innerHTML = docs.map(d =>
                    '<div class=\"info-box\" style=\"margin-top:8px;\">' +
                    '<div style=\"display:flex;justify-content:space-between;\">' +
                    '<span style=\"color:var(--accent);\" class=\"mono\">' + esc(d.title || d.doc_id) + '</span>' +
                    '<span class=\"pill\">' + (d.chunks || 0) + ' chunks</span></div>' +
                    '<div class=\"bar-track\" style=\"margin-top:6px;\"><div class=\"bar-fill\" style=\"width:' +
                        Math.round(100 * (d.chunks || 0) / max) + '%;\"></div></div>' +
                    '<div style=\"color:var(--text-faint);font-size:0.82em;margin-top:5px;\" class=\"mono\">' +
                        esc(d.source || d.doc_id) + '</div></div>').join('');
            });
        }

        function searchDocs() {
            const q = document.getElementById('dv-query').value || '';
            const out = document.getElementById('dv-results');
            out.innerHTML = '<span class=\"loading\">Searching…</span>';
            proxyRequest('hybrid_memory_proxy', '/memory/lightrag/query', 'POST', {query: q})
            .then(r => {
                const text = (r && (r.response || r.context)) || '';
                const refs = (r && r.references) || [];
                if (!text) { out.innerHTML = '<div class=\"info-box\" style=\"margin-top:10px;\">No matching passage.</div>'; return; }
                out.innerHTML = '<div class=\"info-box\" style=\"margin-top:12px;\">' +
                    '<b>Retrieved passage</b> <span style=\"color:var(--text-dim);\">— exactly what would be injected</span>' +
                    '<pre style=\"margin-top:8px;\">' + esc(text) + '</pre>' +
                    (refs.length ? '<div style=\"margin-top:6px;\" class=\"mono\">' +
                        refs.map(x => esc(x.title || x.doc_id) + ' &middot; chunk ' + x.chunk +
                                      ' &middot; ' + x.score).join('<br>') + '</div>' : '') +
                    '</div>';
            });
        }

        // ── Code index view (codebase-memory) ─────────────────────────
        function loadCodeView() {
            const sum = document.getElementById('cv-summary');
            const files = document.getElementById('cv-files');
            document.getElementById('cv-results').innerHTML = '';
            sum.innerHTML = '<span class=\"loading\">Loading…</span>';
            Promise.all([
                proxyRequest('codebase', '/api/stats', 'GET'),
                proxyRequest('codebase', '/api/files?limit=400', 'GET')
            ]).then(([st, fl]) => {
                const list = (fl && fl.files) || [];
                sum.innerHTML = '<b>' + (st.files || 0) + '</b> files, <b>' + (st.chunks || 0) +
                    '</b> chunks (' + (st.embedded || 0) + ' embedded)' +
                    (st.indexed_at ? ' &middot; indexed ' + fmtTime(st.indexed_at) : '');
                if (!list.length) { files.innerHTML = ''; return; }
                // Group by top-level directory: the useful question is which
                // component is indexed, not which of 98 files.
                const byDir = {};
                list.forEach(f => {
                    const d = (f.path || '').split('/')[0] || '.';
                    byDir[d] = (byDir[d] || 0) + (f.chunks || 0);
                });
                const dirs = Object.keys(byDir).sort((a, b) => byDir[b] - byDir[a]);
                const max = Math.max.apply(null, dirs.map(d => byDir[d])) || 1;
                files.innerHTML = '<div class=\"info-box\" style=\"margin-top:12px;\">' +
                    '<b>Indexed chunks by component</b>' +
                    dirs.map(d =>
                        '<div style=\"margin-top:7px;\">' +
                        '<div style=\"display:flex;justify-content:space-between;font-size:0.86em;\" class=\"mono\">' +
                        '<span>' + esc(d) + '</span><span style=\"color:var(--text-dim);\">' + byDir[d] + '</span></div>' +
                        '<div class=\"bar-track\" style=\"margin-top:3px;\"><div class=\"bar-fill\" style=\"width:' +
                        Math.round(100 * byDir[d] / max) + '%;\"></div></div></div>').join('') +
                    '</div>';
            });
        }

        function searchCode() {
            const q = document.getElementById('cv-query').value || '';
            const out = document.getElementById('cv-results');
            out.innerHTML = '<span class=\"loading\">Searching…</span>';
            proxyRequest('codebase', '/api/search', 'POST', {query: q, limit: 8}).then(r => {
                const rs = (r && r.results) || [];
                if (!rs.length) { out.innerHTML = '<div class=\"info-box\" style=\"margin-top:10px;\">No matches.</div>'; return; }
                out.innerHTML = rs.map(x =>
                    '<div class=\"info-box\" style=\"margin-top:10px;\">' +
                    '<div class=\"mono\" style=\"color:var(--accent);\">' + esc(x.path) + ':' +
                        x.start_line + '-' + x.end_line +
                        ' <span class=\"pill\">' + x.score + '</span></div>' +
                    '<pre style=\"margin-top:6px;max-height:220px;\">' + esc(x.snippet) + '</pre></div>').join('');
            });
        }

        function reindexCode() {
            const sum = document.getElementById('cv-summary');
            sum.innerHTML = '<span class=\"loading\">Re-indexing (embeds every chunk — this takes a while)…</span>';
            proxyRequest('codebase', '/api/index', 'POST', {}).then(() => loadCodeView());
        }

        // ── Trajectories view (trajrag) ───────────────────────────────
        function loadTrajView() {
            const sum = document.getElementById('tv-summary');
            const list = document.getElementById('tv-list');
            sum.innerHTML = '<span class=\"loading\">Loading…</span>';
            Promise.all([
                proxyRequest('trajrag', '/api/stats', 'GET'),
                proxyRequest('trajrag', '/api/trajectories?limit=25', 'GET')
            ]).then(([st, tl]) => {
                const ts = (tl && tl.trajectories) || [];
                if (!ts.length) {
                    sum.innerHTML = 'No trajectories recorded. These are written by ' +
                        'vllm-proxy\\'s compactor, so they appear once a session is long ' +
                        'enough to compact.';
                    list.innerHTML = '';
                    return;
                }
                sum.innerHTML = '<b>' + (st.trajectories || ts.length) + '</b> trajectories, <b>' +
                    (st.steps || 0) + '</b> steps' +
                    (st.failed_steps ? ', <span style=\"color:var(--warn);\">' + st.failed_steps +
                                       ' failed step(s)</span>' : '');
                list.innerHTML = ts.map(t =>
                    '<div class=\"info-box\" style=\"margin-top:8px;\">' +
                    '<div style=\"display:flex;justify-content:space-between;\">' +
                    '<span class=\"mono\" style=\"color:var(--accent);\">' + esc(t.project_key) + '</span>' +
                    '<span class=\"pill\">' + (t.steps || 0) + ' steps</span></div>' +
                    '<div style=\"margin-top:5px;\">' + esc(t.task || '(no task description)') + '</div>' +
                    '<div style=\"color:var(--text-faint);font-size:0.82em;margin-top:4px;\">' +
                        fmtTime(t.created_at) + '</div></div>').join('');
            });
        }

        // ── Tests ─────────────────────────────────────────────────────
        let testsTimer = null;

        function testsRun() {
            fetch('/api/tests/run', {method: 'POST'})
                .then(r => r.json().then(j => ({status: r.status, body: j})))
                .then(({status, body}) => {
                    if (status === 409) alert('A run is already in progress.');
                    else if (status !== 200) alert('Could not start: ' + (body.error || status));
                    testsRefresh();
                    startTestsPolling();
                });
        }

        function testsStop() {
            fetch('/api/tests/stop', {method: 'POST'})
                .then(r => r.json()).then(() => testsRefresh());
        }

        function startTestsPolling() {
            if (testsTimer) return;
            testsTimer = setInterval(() => {
                testsRefresh(true);
            }, 3000);
        }

        function stopTestsPolling() {
            if (testsTimer) { clearInterval(testsTimer); testsTimer = null; }
        }

        function testsRefresh(fromPoll) {
            fetch('/api/tests/status').then(r => r.json()).then(st => {
                const el = document.getElementById('t-status');
                const running = !!st.running;
                document.getElementById('t-run').disabled = running;
                document.getElementById('t-stop').disabled = !running;

                let label;
                if (running) label = '<span style=\"color:var(--warn);\">RUNNING</span>';
                else if (st.stopped_by_user) label = '<span style=\"color:var(--err);\">STOPPED by user</span>';
                else if (st.exit_status === 0) label = '<span style=\"color:var(--ok);\">PASSED</span>';
                else if (st.exit_status != null) label = '<span style=\"color:var(--err);\">FAILED (exit ' + st.exit_status + ')</span>';
                else label = '<span style=\"opacity:0.7;\">idle</span>';

                el.innerHTML = label + ' &middot; elapsed ' + (st.elapsed_s || 0) + 's' +
                    ' &middot; ' + (st.lines || 0) + ' output line(s)' +
                    (st.has_report ? '' : ' &middot; <span style=\"opacity:0.6;\">no report yet</span>');

                if (!running) stopTestsPolling();
                loadTestsLog();
                if (st.has_report) loadTestsResults();
            });
        }

        function loadTestsLog() {
            fetch('/api/tests/log').then(r => r.json()).then(d => {
                const pre = document.getElementById('t-log');
                const lines = d.lines || [];
                if (!lines.length) return;
                pre.textContent = lines.join('\\n');
                pre.scrollTop = pre.scrollHeight;
            });
        }

        function loadTestsResults() {
            fetch('/api/tests/results').then(r => r.ok ? r.json() : null).then(rep => {
                if (!rep) return;
                const el = document.getElementById('t-summary');
                const rq = rep.requests || {};
                const rt = rep.routing || {};
                const aug = rep.augmentation || {};
                const comp = rep.components || {};

                let html = '<div class=\"info-box\" style=\"margin-top:12px;\">' +
                    '<b style=\"color:var(--accent);\">Requests</b> — total ' + (rq.total || 0) +
                    ', ok ' + (rq.ok || 0) + ', failed ' +
                    '<span style=\"color:' + (rq.failed ? 'var(--err)' : 'var(--ok)') + ';\">' + (rq.failed || 0) + '</span></div>';

                html += '<div class=\"info-box\" style=\"margin-top:10px;\"><b style=\"color:var(--accent);\">Routing</b>' +
                    '<div style=\"margin-top:6px;\">distinct project keys: <b>' + (rt.distinct_project_keys || 0) + '</b>' +
                    ' <span style=\"opacity:0.6;\">(1 would mean project_key derivation collapsed)</span></div>' +
                    '<div>avg score: ' + (rt.score_avg || 0) + ' &middot; min: ' + (rt.score_min || 0) + '</div>' +
                    '<div>by route: ' + esc(JSON.stringify(rt.by_route || {})) + '</div>' +
                    '<div>by backend: ' + esc(JSON.stringify(rt.by_memory_backend || {})) + '</div></div>';

                html += '<div class=\"info-box\" style=\"margin-top:10px;\"><b style=\"color:var(--accent);\">Memory augmentation</b>' +
                    '<div style=\"opacity:0.7;font-size:0.9em;\">round 2 should exceed round 1 — it asks what round 1 taught</div>';
                Object.keys(aug).sort().forEach(k => {
                    const a = aug[k];
                    html += '<div style=\"margin-top:4px;\">' + esc(k) + ': <b>' +
                        Math.round((a.augmentation_rate || 0) * 100) + '%</b> ' +
                        '<span style=\"opacity:0.7;\">(' + a.augmented + ' augmented, ' + a.empty +
                        ' empty, ' + a.bytes_total + ' bytes)</span></div>';
                });
                html += '</div>';

                html += '<div class=\"info-box\" style=\"margin-top:10px;\"><b style=\"color:var(--accent);\">Component deltas</b>' +
                    '<table style=\"width:100%;margin-top:8px;border-collapse:collapse;\">';
                Object.keys(comp).sort().forEach(k => {
                    const c = comp[k];
                    html += '<tr style=\"border-top:1px solid var(--border);\"><td style=\"padding:3px 0;\">' + esc(k) +
                        '</td><td style=\"opacity:0.6;\">' + c.before + ' &rarr; ' + c.after + '</td>' +
                        '<td style=\"color:' + (c.delta > 0 ? 'var(--ok)' : 'var(--text-faint)') + ';\">' +
                        (c.delta > 0 ? '+' : '') + c.delta + '</td></tr>';
                });
                html += '</table></div>';

                const un = rep.unrouted_backends || {};
                if (Object.keys(un).length) {
                    html += '<div class=\"info-box\" style=\"margin-top:10px;\"><b style=\"color:var(--accent);\">Backends no route targets</b>' +
                        '<div style=\"opacity:0.7;font-size:0.9em;\">exercised directly — agent traffic alone leaves these at zero</div>';
                    Object.keys(un).sort().forEach(k => {
                        const v = un[k];
                        html += '<div style=\"margin-top:4px;\">' + esc(k) + ': ' +
                            (v.ok ? '<span style=\"color:var(--ok);\">ok</span>'
                                  : '<span style=\"color:var(--err);\">NO RECALL</span>') + '</div>';
                    });
                    html += '</div>';
                }
                el.innerHTML = html;
            });
        }

        function loadMem0() {
            const sum = document.getElementById('mem0-summary');
            const out = document.getElementById('mem0-results');
            if (!sum) return;
            sum.innerHTML = '<div class=\"loading\">Loading...</div>';
            out.innerHTML = '';
            proxyRequest('mem0', '/api/memory/stats', 'GET').then(st => {
                const total = (st && st.total) || 0;
                if (!total) {
                    sum.innerHTML = 'No facts stored yet. mem0 fills when a turn is classified to it and written back.';
                    return;
                }
                const users = (st.users || []).map(u => esc(u.user_id) + ' (' + u.n + ')').join(', ');
                sum.innerHTML = '<b>' + total + '</b> fact(s) across <b>' + (st.users || []).length +
                    '</b> user(s) &middot; <b>' + st.embedded + '</b> embedded, <b>' + st.keyword_only +
                    '</b> keyword-only<div style=\"opacity:0.6;margin-top:4px;\">' + users + '</div>';
                return proxyRequest('mem0', '/api/memory/list?limit=25', 'GET').then(d => {
                    const ms = (d && d.memories) || [];
                    out.innerHTML = ms.map(m =>
                        '<div class=\"info-box\" style=\"margin-top:10px;\">' +
                        '<div style=\"opacity:0.9;\"><b style=\"color:var(--accent);\">' + esc(m.role) + '</b> &mdash; ' +
                            esc(String(m.content || '').slice(0, 400)) + '</div>' +
                        '<div style=\"opacity:0.5;font-size:0.85em;margin-top:4px;\">' + esc(m.user_id) +
                            ' &middot; ' + (m.embedded ? 'embedded' : 'keyword-only') +
                            ' &middot; ' + fmtTime(m.created_at) + '</div>' +
                        '</div>').join('');
                });
            });
        }

        function loadRouter() {
            const c = document.getElementById('router-counters');
            const d = document.getElementById('router-decisions');
            c.innerHTML = '<div class=\"loading\">Loading...</div>';
            d.innerHTML = '';
            proxyRequest('pearl_erl', '/stats', 'GET').then(stats => {
                const keys = Object.keys(stats || {}).sort();
                c.innerHTML = keys.length
                    ? keys.map(k => '<span style=\"display:inline-block;margin:4px 16px 4px 0;\"><b>' +
                        esc(k) + '</b>: ' + esc(stats[k]) + '</span>').join('')
                    : 'No requests recorded yet.';
            });
            proxyRequest('pearl_erl', '/routing/recent?limit=50', 'GET').then(data => {
                const ds = (data && data.decisions) || [];
                if (!ds.length) {
                    d.innerHTML = '<div class=\"info-box\" style=\"margin-top:15px;\">No routing decisions recorded yet. They appear here as soon as an agent sends a request.</div>';
                    return;
                }
                let html = '<table style=\"width:100%;margin-top:15px;border-collapse:collapse;font-size:0.92em;\">' +
                    '<tr style=\"text-align:left;opacity:0.7;\">' +
                    '<th>Time</th><th>Route</th><th>Score</th><th>Read backend</th>' +
                    '<th>Write backend</th><th>Project</th><th>Query</th></tr>';
                ds.forEach(x => {
                    const sc = (x.score == null) ? '&mdash;' : Number(x.score).toFixed(3);
                    const good = (x.score != null && Number(x.score) >= 0.5);
                    html += '<tr style=\"border-top:1px solid var(--border);\">' +
                        '<td style=\"white-space:nowrap;\">' + fmtTime(x.ts) + '</td>' +
                        '<td style=\"color:var(--accent);\">' + esc(x.route) + '</td>' +
                        '<td style=\"color:' + (good ? 'var(--ok)' : 'var(--warn)') + ';\">' + sc + '</td>' +
                        '<td>' + esc(x.memory_backend) + '</td>' +
                        '<td>' + esc(x.write_backend) + '</td>' +
                        '<td style=\"opacity:0.6;\">' + esc(x.project_key) + '</td>' +
                        '<td style=\"opacity:0.8;\">' + esc(x.query) + '</td>' +
                        '</tr>';
                });
                d.innerHTML = html + '</table>';
            });
        }

        // Capabilities as probed against each service's live OpenAPI, not as
        // the architecture describes them. Every backend except task_memory
        // exposes exactly /health plus one write-ish endpoint returning a
        // fixed string, with no read path at all — so there is genuinely
        // nothing for a graph view to render, and saying so beats an empty
        // canvas that looks broken.
        const BACKENDS = [
            {name: 'task_memory', real: true,  store: 'dets, in hybrid-memory-proxy', read: 'search (cross-project)',
             note: 'How past tasks were solved. Shared across projects by design.'},
            {name: 'mem0',        real: true,  store: 'sqlite, /data/mem0.db', read: 'semantic search (per user_id)',
             note: 'Durable per-user facts. Embeddings via vllm-proxy, keyword fallback per record. Recall is scoped to one user_id and never crosses users.'},
            {name: 'graphiti',    real: true,  store: 'FalkorDB graph (Cypher)', read: 'entity traversal (global)',
             note: 'Entity/relationship graph. Answers \"what is connected to X, and how\" — structure rather than similarity, which none of the other backends can do. Triples extracted by the LLM via vllm-proxy, regex fallback.'},
            {name: 'letta',       real: true,  store: 'sqlite, /data/letta.db', read: 'semantic + recency (per user_id)',
             note: 'Episodic conversation history. Ranked by similarity weighted toward recent turns, returned in chronological order so an excerpt reads as a real exchange.'},
            {name: 'lightrag',    real: true,  store: 'sqlite, /data/lightrag.db', read: 'semantic search over chunks (global)',
             note: 'Ingested knowledge base, chunked so retrieval returns the relevant passage with citations. Global, not per-user; read-only from the proxy (content is ingested out-of-band).'},
            {name: 'codebase',    real: true,  store: 'sqlite, /data/codebase.db', read: 'semantic code search (JSON-RPC /rpc)',
             note: 'Indexes the repo from a read-only mount and returns snippets with file:line. Secret files (.env and friends) are excluded in the indexer itself, since anything indexed can reach a model prompt.'},
            {name: 'falkordb',    real: true,  store: 'FalkorDB, /data (redis protocol)', read: 'via graphiti',
             note: 'The real graph database now, not a FastAPI stub. Not called directly by the proxy — it is graphiti\\'s storage engine.'}
        ];

        function loadBackends() {
            const el = document.getElementById('backends-list');
            el.innerHTML = '<div class=\"loading\">Probing...</div>';
            proxyRequest('hybrid_memory_proxy', '/health', 'GET').then(h => {
                const live = (h && h.backends) || [];
                const count = (h && h.task_memory_records);
                el.innerHTML = BACKENDS.map(b => {
                    const badge = b.real
                        ? '<span style=\"color:var(--ok);font-weight:bold;\">REAL</span>'
                        : '<span style=\"color:var(--err);font-weight:bold;\">STUB &mdash; stores nothing</span>';
                    const reg = (live.indexOf(b.name) >= 0) ? 'registered' : 'not registered';
                    const extra = (b.name === 'task_memory' && count != null)
                        ? ' &middot; <b>' + count + '</b> records' : '';
                    return '<div class=\"info-box\" style=\"margin-bottom:10px;\">' +
                        '<div><b style=\"color:var(--accent);\">' + esc(b.name) + '</b> &nbsp; ' + badge + extra + '</div>' +
                        '<div style=\"opacity:0.85;margin-top:4px;\">' + esc(b.note) + '</div>' +
                        '<div style=\"opacity:0.5;font-size:0.85em;margin-top:4px;\">storage: ' + esc(b.store) +
                        ' &middot; read path: ' + esc(b.read) + ' &middot; in proxy: ' + reg + '</div>' +
                        '</div>';
                }).join('');
            });
        }

        function updateStatus(cardId, statusId, metricsId, service) {
            proxyRequest(service, '/health').then(data => {
                const statusEl = document.getElementById(statusId);
                const metricsEl = document.getElementById(metricsId);

                if (data.error) {
                    statusEl.textContent = 'DOWN';
                    statusEl.className = 'status-value status-down';
                    metricsEl.innerHTML = '<div class=\"error\">Service unavailable</div>';
                } else if (data.status) {
                    const isHealthy = data.status === 'healthy';
                    statusEl.textContent = isHealthy ? 'UP' : 'DEGRADED';
                    statusEl.className = isHealthy ? 'status-value status-up' : 'status-value status-unknown';

                    let metricsHtml = '';
                    if (service === 'vllm_proxy' && data.compaction_queue !== undefined) {
                        metricsHtml += '<div class=\"metric-row\"><span class=\"metric-label\">Context Usage</span><span class=\"metric-value\">' + data.current_context_tokens + ' / ' + data.max_context_tokens + '</span></div>';
                        metricsHtml += '<div class=\"metric-row\"><span class=\"metric-label\">Queue Depth</span><span class=\"metric-value\">' + data.compaction_queue + '</span></div>';
                    } else if (service === 'hybrid_memory_proxy' && data.backends) {
                        metricsHtml += '<div class=\"metric-row\"><span class=\"metric-label\">Backends</span><span class=\"metric-value\">' + data.backends.length + '</span></div>';
                        metricsHtml += '<div class=\"metric-row\"><span class=\"metric-label\">Task Memory</span><span class=\"metric-value\">' + data.task_memory_records + '</span></div>';
                    } else if (service === 'pearl_erl' && data.agents !== undefined) {
                        metricsHtml += '<div class=\"metric-row\"><span class=\"metric-label\">Active Agents</span><span class=\"metric-value\">' + data.agents + '</span></div>';
                        metricsHtml += '<div class=\"metric-row\"><span class=\"metric-label\">Uptime</span><span class=\"metric-value\">' + (data.uptime_seconds ? Math.floor(data.uptime_seconds / 60) + ' min' : 'N/A') + '</span></div>';
                    }
                    metricsEl.innerHTML = metricsHtml || '<div class=\"info-box\">Service operational</div>';
                } else {
                    statusEl.textContent = 'UNKNOWN';
                    statusEl.className = 'status-value status-unknown';
                    metricsEl.innerHTML = '<div class=\"info-box\">Response: ' + JSON.stringify(data) + '</div>';
                }
            });
        }

        function controlVLLM(action) {
            if (action === 'restart') {
                if (confirm('Restart vLLM server? This will interrupt any in-flight requests.')) {
                    proxyRequest('vllm_proxy', '/admin/restart', 'POST').then(data => {
                        alert(data.error ? 'Error: ' + data.error : 'vLLM restart initiated');
                        setTimeout(refreshAll, 2000);
                    });
                }
            } else if (action === 'health') {
                updateStatus('vllm-card', 'vllm-status', 'vllm-metrics', 'vllm_proxy');
            }
        }

        function controlMemory(action) {
            if (action === 'reload') {
                proxyRequest('hybrid_memory_proxy', '/admin/reload', 'POST').then(data => {
                    alert(data.error ? 'Error: ' + data.error : 'Config reloaded successfully');
                    setTimeout(updateStatus('memory-card', 'memory-status', 'memory-metrics', 'hybrid_memory_proxy'), 1000);
                });
            } else if (action === 'health') {
                updateStatus('memory-card', 'memory-status', 'memory-metrics', 'hybrid_memory_proxy');
            }
        }

        function controlPearl(action) {
            if (action === 'refresh') {
                proxyRequest('pearl_erl', '/admin/refresh-cache', 'POST').then(data => {
                    alert(data.error ? 'Error: ' + data.error : 'Cache refreshed successfully');
                    setTimeout(updateStatus('pearl-card', 'pearl-status', 'pearl-metrics', 'pearl_erl'), 1000);
                });
            } else if (action === 'health') {
                updateStatus('pearl-card', 'pearl-status', 'pearl-metrics', 'pearl_erl');
            }
        }

        function refreshAll() {
            document.getElementById('last-update').textContent = new Date().toLocaleTimeString();
            updateStatus('vllm-card', 'vllm-status', 'vllm-metrics', 'vllm_proxy');
            updateStatus('memory-card', 'memory-status', 'memory-metrics', 'hybrid_memory_proxy');
            updateStatus('pearl-card', 'pearl-status', 'pearl-metrics', 'pearl_erl');
            updateEagent();
        }

        // eagent: figures from its /metrics (since its last start)
        function updateEagent() {
            fetch('/api/eagent').then(r => r.json()).catch(e => ({up: false, error: String(e)})).then(d => {
                const statusEl = document.getElementById('eagent-status');
                const metricsEl = document.getElementById('eagent-metrics');
                if (!d.up) {
                    statusEl.textContent = 'DOWN';
                    statusEl.className = 'status-value status-down';
                    metricsEl.innerHTML = '<div class=\"error\">' + (d.error || 'unavailable') + '</div>';
                    return;
                }
                const attention = d.alerts_open > 0 || d.approvals_pending > 0;
                statusEl.textContent = attention ? 'UP · needs attention' : 'UP';
                statusEl.className = attention ? 'status-value status-unknown' : 'status-value status-up';
                const row = (k, v) => '<div class=\"metric-row\"><span class=\"metric-label\">' + k +
                                      '</span><span class=\"metric-value\">' + v + '</span></div>';
                metricsEl.innerHTML =
                    row('Instances', d.instances) +
                    row('Open alerts', d.alerts_open) +
                    row('Waiting for owners', d.approvals_pending) +
                    row('Runs (local)', d.runs + (d.local_share === null ? '' : ' (' + d.local_share + '%)')) +
                    row('Model calls (errors)', d.model_calls + ' (' + d.model_errors + ')') +
                    row('Model call avg', d.model_avg_s === null ? 'n/a' : d.model_avg_s + ' s') +
                    row('Learned procedures', d.procedures_committed) +
                    row('Memory · uptime', d.memory_mb + ' MB · ' + Math.floor(d.uptime_s / 3600) + ' h');
            });
        }

        // Ports are the HOST-side mappings from docker-compose, and the
        // hostname is taken from the current page rather than hardcoded to
        // localhost — otherwise every link breaks the moment the dashboard
        // is opened from anywhere but the box itself. Only services that
        // actually answer on HTTP are listed: mqtt (9102) speaks the MQTT
        // protocol, not HTTP, so it has no browsable UI.
        const WEB_INTERFACES = [
            {name: 'Mem0',                icon: '🧠', port: 9100, path: '/docs',   desc: 'Semantic memory API (Swagger)'},
            {name: 'FalkorDB Browser',    icon: '🔗', port: 9107, path: '/',       desc: 'Real graph explorer with Cypher — falkordb itself speaks redis, not HTTP, so :9101 was never openable in a browser'},
            {name: 'Letta ADE',           icon: '💭', port: 9109, path: '/',       desc: 'Upstream Letta server — agents, memory blocks, message history'},
            {name: 'OpenMemory UI',       icon: '🧩', port: 9111, path: '/',       desc: 'mem0 upstream dashboard — memories, apps, access history'},
            {name: 'OpenMemory API',      icon: '🧩', port: 9110, path: '/docs',   desc: 'mem0 OpenMemory API (Swagger)'},
            {name: 'Letta (memory)',      icon: '💬', port: 9103, path: '/docs',   desc: 'The lean service serving the memory contract (Swagger)'},
            {name: 'LightRAG WebUI',      icon: '📊', port: 9108, path: '/webui/', desc: 'Upstream LightRAG — graph explorer, document manager, retrieval playground'},
            {name: 'LightRAG (memory)',   icon: '🌟', port: 9104, path: '/docs',   desc: 'The lean service serving the memory contract (Swagger)'},
            {name: 'Graphiti',            icon: '🕸️', port: 9105, path: '/docs',   desc: 'Knowledge graph API (Swagger)'},
            {name: 'Codebase MCP UI',     icon: '🧬', port: 7777, path: '/',       desc: 'codebase-memory-mcp graph UI: the code graph of the projects a site indexes (code-graph service)'},
            {name: 'Codebase (memory)',   icon: '🏗️', port: 9106, path: '/docs',   desc: 'The lean service serving the memory contract (Swagger)'},
            {name: 'Hybrid Memory Proxy', icon: '🎯', port: 9000, path: '/health', desc: 'Memory fan-out router'},
            {name: 'Pearl-erl',           icon: '🔮', port: 8500, path: '/stats',  desc: 'Semantic router counters'},
            {name: 'TrajRAG',             icon: '🧭', port: 7890, path: '/health', desc: 'vLLM-proxy trajectory memory (its own, not a router backend)'},
            {name: 'vLLM Proxy',          icon: '⚡', port: 8002, path: '/docs',   desc: 'Scheduler + admission control'},
            {name: 'vLLM Server',         icon: '🖥️', port: 8001, path: '/docs',   desc: 'Main model endpoint'},
            {name: 'vLLM Embedder',       icon: '📐', port: 8004, path: '/docs',   desc: 'Embedding model endpoint'}
        ];

        function renderInterfaces() {
            const el = document.getElementById('interface-links');
            if (!el) return;
            const host = window.location.hostname || '127.0.0.1';
            el.innerHTML = WEB_INTERFACES.map(function(s) {
                const url = 'http://' + host + ':' + s.port + s.path;
                return '<div class=\"info-box\" style=\"margin-bottom:10px;\">' +
                       '<a href=\"' + url + '\" target=\"_blank\" rel=\"noopener\" ' +
                       'style=\"color:var(--accent);font-size:1.1em;text-decoration:none;font-weight:bold;\">' +
                       s.icon + ' ' + s.name + '</a>' +
                       '<span style=\"opacity:0.75;\"> — ' + s.desc + '</span>' +
                       '<div style=\"opacity:0.5;font-size:0.85em;margin-top:4px;\">' + url + '</div>' +
                       '</div>';
            }).join('');
        }

        // Initial load and auto-refresh every 10 seconds
        renderInterfaces();
        refreshAll();
        setInterval(refreshAll, 10000);

        // Reopen the page named in the URL (e.g. #projects), so a reload
        // or a bookmark lands where you were.
        if (location.hash.length > 1) showTab(location.hash.slice(1));
    </script>
</body>
</html>"/utf8>>.

%% ── Response helpers
reply_html(Status, Html, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"text/html; charset=utf-8">>}, Html, Req).

reply_json(Status, Payload, Req) ->
    Body = jsx:encode(Payload),
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, Body, Req).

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
