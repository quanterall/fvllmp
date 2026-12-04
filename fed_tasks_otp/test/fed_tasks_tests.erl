-module(fed_tasks_tests).
-include_lib("eunit/include/eunit.hrl").
-export([init/2]).   %% stand-ins: the proxy's /charter/task and /fed-forward

%% Node-to-node trust (docs/TASKS-DESIGN.md): local applications by token,
%% peers only through the gate (the node's task key), the owner on the owner
%% port. Running in a fake Docker (a shell script); a task forwarded to a stub
%% peer through a stub of the proxy's /fed-forward; with
%% FED_TASKS_TEST_IMAGE=alpine@sha256:..., one task in a real container.

-define(PORT, 18191).
-define(OWNER, 18192).
-define(STUB, 18197).
-define(KEY, <<"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef">>).
-define(IMAGE, <<"registry.example/tool@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa">>).
-define(LOADED, <<"labapp-task@sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd">>).
-define(REMOTE_RESULT, <<"computed on the peer\n">>).

-define(FAKE_DOCKER, <<"#!/bin/sh
state=\"$FAKE_DOCKER_DIR\"
if [ \"$1\" = kill ]; then : > \"$state/$2.killed\"; exit 0; fi
if [ \"$1\" = images ]; then echo 'sha256:1111 registry.example/tool:<none> sha256:aaaa 10MB'; echo 'sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd labapp-task:latest sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd 98MB'; echo 'sha256:eeee <none>:<none> <none> 5MB'; exit 0; fi
if [ \"$1\" = pull ]; then exit 0; fi
[ \"$1\" = run ] || exit 2
printf '%s\\n' \"$@\" > \"$state/last-args\"
name=\"\"; out=\"\"; prev=\"\"
for a in \"$@\"; do
  [ \"$prev\" = \"--name\" ] && name=\"$a\"
  case \"$a\" in *:/work/out:rw) out=\"${a%%:/work/out:rw}\";; esac
  prev=\"$a\"
done
while [ $# -gt 0 ]; do case \"$1\" in *@sha256:*) shift; break;; esac; shift; done
cmd=\"$1\"; shift
case \"$cmd\" in
  echo) printf '%s\\n' \"$*\" > \"$out/result.txt\"; printf '%s\\n' \"$*\"; exit 0;;
  fail) echo 'it broke' >&2; exit 3;;
  sleep) end=$(( $(date +%s) + ${1%.*} ))
         while [ \"$(date +%s)\" -lt \"$end\" ]; do [ -f \"$state/$name.killed\" ] && exit 137; sleep 0.1; done
         exit 0;;
esac
exit 127
">>).

setup() ->
    Dir = string:trim(os:cmd("mktemp -d")),
    Fake = filename:join(Dir, "docker"),
    ok = file:write_file(Fake, ?FAKE_DOCKER),
    ok = file:change_mode(Fake, 8#755),
    ok = filelib:ensure_path(filename:join(Dir, "fake")),
    os:putenv("FAKE_DOCKER_DIR", filename:join(Dir, "fake")),
    ok = file:write_file(filename:join(Dir, "node-key"), ?KEY),
    application:load(fed_tasks),
    [application:set_env(fed_tasks, K, V) ||
        {K, V} <- [{state_dir, filename:join(Dir, "state")}, {policy_file, filename:join(Dir, "policy.json")},
                   {docker, [Fake]}, {port, ?PORT}, {owner_port, ?OWNER}, {node_name, "test-node"},
                   {key_file, filename:join(Dir, "node-key")},
                   {charter_url, "http://127.0.0.1:18197/charter/observe"},
                   {forward_url, "http://127.0.0.1:18197/fed-forward"}]],
    Limits = #{<<"max_concurrent">> => 2, <<"max_cpus">> => 2, <<"max_ram_gb">> => 2, <<"max_disk_gb">> => 2,
               <<"max_seconds">> => 3, <<"max_upload_gb">> => 0.001},
    write_policy(Dir, #{<<"max_concurrent">> => 2, <<"keep_free_gb">> => 0,
                        <<"local">> => #{<<"labapp">> => Limits#{<<"images">> => [?IMAGE, ?LOADED]},
                                         <<"sender">> => Limits#{<<"images">> => [], <<"federate">> => true}},
                        <<"peers">> => #{<<"dgx-a">> => Limits#{<<"accept">> => true, <<"images">> => [?IMAGE]},
                                         <<"dgx-c">> => Limits#{<<"accept">> => false, <<"images">> => [?IMAGE]}}}),
    {ok, _} = application:ensure_all_started(inets),
    ets:new(stub_seen, [named_table, public, bag]),
    {ok, _} = application:ensure_all_started(fed_tasks),
    {ok, Tok} = fed_tasks_local:create(<<"labapp">>),
    {ok, Tok2} = fed_tasks_local:create(<<"sender">>),
    persistent_term:put(fed_tasks_test_tokens, #{<<"labapp">> => Tok, <<"sender">> => Tok2}),
    {ok, _} = cowboy:start_clear(stub, [{ip, {127, 0, 0, 1}}, {port, ?STUB}],
        #{env => #{dispatch => cowboy_router:compile([{'_', [{"/charter/task", ?MODULE, charter},
                                                             {"/fed-forward/[...]", ?MODULE, forward},
                                                             {"/messages/[...]", ?MODULE, messages}]}])}}),
    Dir.

cleanup(Dir) ->
    cowboy:stop_listener(stub),
    application:stop(fed_tasks),
    os:cmd("rm -rf " ++ Dir).

write_policy(Dir, P) ->
    ok = file:write_file(filename:join(Dir, "policy.json"), jiffy:encode(P)).

%% ── stand-ins for the proxy ────────────────────────────────────────────────

%% The judge's stand-in: refuses a text with REFUSE-ME, has no answer for one
%% with JUDGE-DOWN, allows the rest.
init(Req0, charter) ->
    {ok, Body, Req} = cowboy_req:read_body(Req0),
    B = jiffy:decode(Body, [return_maps]),
    ets:insert(stub_seen, {charter, B}),
    Text = maps:get(<<"text">>, B),
    V = case {binary:match(Text, <<"REFUSE-ME">>), binary:match(Text, <<"JUDGE-DOWN">>)} of
            {nomatch, nomatch} -> #{<<"verdict">> => <<"allow">>};
            {nomatch, _} -> #{<<"verdict">> => <<"unavailable">>, <<"message">> => <<"no judge">>};
            _ -> #{<<"verdict">> => <<"refuse">>, <<"category">> => <<"P11.fraud">>, <<"check_id">> => <<"abc123">>,
                   <<"message">> => <<"Refused under the federation charter: P11 (P11.fraud). Check abc123.">>}
        end,
    {ok, cowboy_req:reply(200, #{}, jiffy:encode(V#{<<"mode">> => <<"enforce">>}), Req), charter};
%% The proxy's message service (vllm_messages), as the runner calls it.
init(Req0, messages) ->
    {ok, Body, Req} = cowboy_req:read_body(Req0),
    ets:insert(stub_seen, {messages, cowboy_req:method(Req0), cowboy_req:path(Req0), cowboy_req:qs(Req0),
                           cowboy_req:header(<<"x-fed-app">>, Req0), cowboy_req:header(<<"x-fed-tasks-key">>, Req0),
                           case Body of <<>> -> #{}; _ -> jiffy:decode(Body, [return_maps]) end}),
    Answer = case cowboy_req:method(Req0) of
                 <<"POST">> -> #{<<"id">> => <<"m1">>, <<"status">> => <<"queued">>};
                 _ -> #{<<"messages">> => [#{<<"id">> => <<"m0">>, <<"subject">> => <<"about your task">>}], <<"unread">> => 1}
             end,
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, jiffy:encode(Answer), Req), messages};
init(Req0, forward) ->
    %% The runner must prove itself to the proxy with the node's task key.
    Key = cowboy_req:header(<<"x-fed-tasks-key">>, Req0),
    ets:insert(stub_seen, {forward, cowboy_req:method(Req0), cowboy_req:path(Req0), Key}),
    Hex = binary:encode_hex(crypto:hash(sha256, ?REMOTE_RESULT), lowercase),
    J = fun(Code, M, R) -> cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>}, jiffy:encode(M), R) end,
    Peers = #{<<"peers">> => [#{<<"name">> => <<"dgx-b">>, <<"status">> => <<"available">>}]},
    Req = case {Key =:= ?KEY, cowboy_req:method(Req0), cowboy_req:path_info(Req0)} of
        {false, _, _} -> J(403, #{}, Req0);
        {_, <<"GET">>, undefined} -> J(200, Peers, Req0);
        {_, <<"GET">>, []} -> J(200, Peers, Req0);
        {_, <<"GET">>, [<<"dgx-b">>, <<"ga4gh">>, <<"tes">>, <<"v1">>, <<"service-info">>]} ->
            J(200, #{<<"fvllmp">> => #{<<"accepting">> => true, <<"free_slots">> => 1, <<"images">> => [?IMAGE],
                                       <<"node">> => <<"dgx-b">>, <<"node_label">> => <<"DGX-2">>}}, Req0);
        {_, <<"HEAD">>, [<<"dgx-b">>, <<"fed">>, <<"data">>, <<"sha256">>, _]} -> cowboy_req:reply(404, Req0);
        {_, <<"PUT">>, [<<"dgx-b">>, <<"fed">>, <<"data">>, <<"sha256">>, H]} ->
            {ok, B, R} = read_all(Req0, []),
            ets:insert(stub_seen, {uploaded, H, B}),
            J(201, #{}, R);
        {_, <<"POST">>, [<<"dgx-b">>, <<"ga4gh">>, <<"tes">>, <<"v1">>, <<"tasks">>]} ->
            {ok, B, R} = cowboy_req:read_body(Req0),
            ets:insert(stub_seen, {submitted, jiffy:decode(B, [return_maps])}),
            J(200, #{<<"id">> => <<"11111111-2222-4333-8444-555555555555">>}, R);
        {_, <<"GET">>, [<<"dgx-b">>, <<"ga4gh">>, <<"tes">>, <<"v1">>, <<"tasks">>, _]} ->
            J(200, #{<<"id">> => <<"11111111-2222-4333-8444-555555555555">>, <<"state">> => <<"COMPLETE">>,
                     <<"logs">> => [#{<<"logs">> => [#{<<"exit_code">> => 0, <<"stdout">> => <<"ok\n">>}],
                                      <<"outputs">> => [#{<<"path">> => <<"/work/out/result.txt">>,
                                                          <<"url">> => <<"sha256:", Hex/binary>>, <<"size_bytes">> => <<"21">>}]}],
                     <<"usage">> => #{<<"cpu_seconds">> => 1.5, <<"charged">> => true}}, Req0);
        {_, <<"GET">>, [<<"dgx-b">>, <<"fed">>, <<"data">>, <<"sha256">>, Hex]} ->
            cowboy_req:reply(200, #{<<"content-type">> => <<"application/octet-stream">>}, ?REMOTE_RESULT, Req0);
        _ -> J(404, #{}, Req0)
    end,
    {ok, Req, forward}.

read_all(Req0, Acc) ->
    case cowboy_req:read_body(Req0) of
        {more, D, R} -> read_all(R, [Acc, D]);
        {ok, D, R} -> {ok, iolist_to_binary([Acc, D]), R}
    end.

all_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Dir) -> [
        {"who may call: a local app by token, a peer only with the gate's key", fun identities/0},
        {"refusals: digest, the node's list, purpose, limits, paths, held data", fun refusals/0},
        {"service-info tells each caller its own terms", fun service_info/0},
        {"a local task runs here; its output comes back by hash", fun() -> runs_here(Dir) end},
        {"a loaded image runs by its manifest digest", fun loaded_image/0},
        {"a failing task is an executor error, with its stderr", fun failing/0},
        {"the node's time limit stops a long task", {timeout, 30, fun time_limit/0}},
        {"cancel", {timeout, 30, fun cancel/0}},
        {"a peer's task runs here; only that peer sees it", fun peer_task/0},
        {"a paused peer is refused", fun paused_peer/0},
        {"a retried peer submission is the same task", {timeout, 30, fun peer_retry/0}},
        {"no timer leak: one tick a second, however many tasks", {timeout, 60, fun no_tick_leak/0}},
        {"inputs: inline and by hash", fun inputs/0},
        {"uploads: must match the name, within quota; ranges resume", fun uploads/0},
        {"the charter hears each task's purpose and who sent it", fun charter/0},
        {"the charter judges before a task is accepted: refused, judge down, inline scripts", fun charter_refuses/0},
        {"a local app's task goes to a peer through the proxy and comes back", {timeout, 60, fun forwarded/0}},
        {"usage: each source its own", fun usage/0},
        {"the owner: state, tokens, policy, cancel, the page", {timeout, 30, fun owner/0}},
        {"messages: an application's, about its own task; the task's thread for the owner", {timeout, 30, fun messages/0}},
        {"the owner port refuses anything but the gate's owner", fun owner_refusals/0},
        {"the scheduler's index holds the open tasks only", fun open_index/0},
        {"the node's label: set by its owner, in service-info, checked", fun node_label/0},
        {"data: only a source with a claim reads it or names it as an input", {timeout, 30, fun data_claims/0}},
        {"data: delete gives up a claim; shared data stays for the other", {timeout, 30, fun data_delete/0}},
        {"data: expiry removes old data no task names, and stale temp files", fun data_expiry/0},
        {"data: the one-time backfill gives stored tasks' sources their claims", fun data_backfill/0},
        {"expiry: old finished tasks go, their usage stays", fun expiry/0},
        {"a real container, if an image is given", {timeout, 120, fun() -> real_docker(Dir) end}}
    ] end}.

%% ── helpers ─────────────────────────────────────────────────────────────────

tok(App) -> binary_to_list(maps:get(list_to_binary(App), persistent_term:get(fed_tasks_test_tokens))).

as({local, App}) -> [{"authorization", "Bearer " ++ tok(App)}];
as({peer, M, Label}) -> [{"x-fed-tasks-key", binary_to_list(?KEY)}, {"x-fed-member", M}, {"x-fed-app", Label}];
as(owner) -> [{"x-fed-tasks-key", binary_to_list(?KEY)}, {"x-fed-owner", "1"}, {"x-requested-with", "fvllmp"}];
as(none) -> [];
as(Hdrs) when is_list(Hdrs) -> Hdrs.

call(Method, Path, Body, Who) -> call(?PORT, Method, Path, Body, Who, []).
call(Port, Method, Path, Body, Who, Extra) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ binary_to_list(Path),
    Hdrs = as(Who) ++ Extra,
    Req = case Body of
              undefined -> {Url, Hdrs};
              {raw, B} -> {Url, Hdrs, "application/octet-stream", B};
              _ -> {Url, Hdrs, "application/json", jiffy:encode(Body)}
          end,
    {ok, {{_, Code, _}, RH, RB}} = httpc:request(Method, Req, [{timeout, 10000}], [{body_format, binary}]),
    case proplists:get_value("content-type", RH) of
        "application/json" -> {Code, jiffy:decode(RB, [return_maps])};
        _ -> {Code, RB}
    end.

local() -> {local, "labapp"}.

messages() ->
    Seen = fun() -> [X || {messages, _, _, _, _, _, _} = X <- ets:tab2list(stub_seen)] end,
    ets:match_delete(stub_seen, {messages, '_', '_', '_', '_', '_', '_'}),
    {401, _} = call(get, <<"/fed/messages">>, undefined, none),
    {401, _} = call(get, <<"/fed/messages">>, undefined, {peer, "dgx-a", "labapp"}),
    %% A message of its own: the proxy is told which application it is.
    {200, #{<<"id">> := <<"m1">>}} = call(post, <<"/fed/messages">>,
                                          #{<<"to_node">> => <<"dgx-b">>, <<"subject">> => <<"hello">>, <<"body">> => <<"x">>}, local()),
    [{messages, <<"POST">>, <<"/messages">>, _, <<"labapp">>, Key, M1}] = Seen(),
    ?assertEqual(?KEY, Key),
    ?assertMatch(#{<<"to_node">> := <<"dgx-b">>, <<"to">> := <<"owner">>}, M1),
    %% About one of its tasks (it ran here: to_node must be named).
    Id = submit(task([<<"echo">>, <<"m">>])), wait(Id),
    {400, _} = call(post, <<"/fed/messages">>, #{<<"task">> => Id, <<"subject">> => <<"s">>, <<"body">> => <<"b">>}, local()),
    ets:match_delete(stub_seen, {messages, '_', '_', '_', '_', '_', '_'}),
    {200, _} = call(post, <<"/fed/messages">>, #{<<"task">> => Id, <<"to_node">> => <<"dgx-b">>, <<"subject">> => <<"s">>,
                                                 <<"body">> => <<"b">>}, local()),
    [{messages, _, _, _, _, _, M2}] = Seen(),
    ?assertEqual(#{<<"origin_node">> => <<"test-node">>, <<"origin_id">> => Id}, maps:get(<<"task">>, M2)),
    %% Another application's task: refused, nothing sent.
    ets:match_delete(stub_seen, {messages, '_', '_', '_', '_', '_', '_'}),
    {400, _} = call(post, <<"/fed/messages">>, #{<<"task">> => Id, <<"to_node">> => <<"dgx-b">>, <<"subject">> => <<"s">>,
                                                 <<"body">> => <<"b">>}, {local, "sender"}),
    ?assertEqual([], Seen()),
    %% Reading a task's thread: the task as its sender knows it.
    {200, #{<<"messages">> := [_]}} = call(get, <<"/fed/messages?task=", Id/binary>>, undefined, local()),
    [{messages, <<"GET">>, _, Qs, <<"labapp">>, _, _}] = Seen(),
    ?assertEqual(<<"task_node=test-node&task_id=", Id/binary>>, Qs),
    %% The owner's page: the thread, read by the runner itself (no application).
    ets:match_delete(stub_seen, {messages, '_', '_', '_', '_', '_', '_'}),
    {200, #{<<"messages">> := [_]}} = call(?OWNER, get, <<"/owner/api/tasks/", Id/binary, "/messages">>, undefined, owner, []),
    [{messages, <<"GET">>, _, _, undefined, _, _}] = Seen().

task(Cmd) -> task(Cmd, #{}).
task(Cmd, Extra) ->
    maps:merge(#{<<"name">> => <<"t">>, <<"description">> => <<"a test task: echo some text">>,
                 <<"executors">> => [#{<<"image">> => ?IMAGE, <<"command">> => Cmd}],
                 <<"resources">> => #{<<"cpu_cores">> => 1, <<"ram_gb">> => 1, <<"disk_gb">> => 1},
                 <<"outputs">> => [#{<<"path">> => <<"/work/out/result.txt">>}]}, Extra).

submit(T) -> submit(T, local()).
submit(T, Who) ->
    {200, #{<<"id">> := Id}} = call(post, <<"/ga4gh/tes/v1/tasks">>, T, Who),
    Id.

refused(T) -> refused(T, local()).
refused(T, Who) ->
    {403, #{<<"error">> := Why}} = call(post, <<"/ga4gh/tes/v1/tasks">>, T, Who),
    Why.

has(Needle, Hay) -> ?assertNotEqual(nomatch, binary:match(Hay, Needle)).

wait(Id) -> wait(Id, local()).
wait(Id, Who) -> wait(Id, Who, [<<"COMPLETE">>, <<"EXECUTOR_ERROR">>, <<"SYSTEM_ERROR">>, <<"CANCELED">>], 400).
wait(Id, _Who, States, 0) -> error({stuck, Id, States});
wait(Id, Who, States, N) ->
    {200, T} = call(get, <<"/ga4gh/tes/v1/tasks/", Id/binary, "?view=FULL">>, undefined, Who),
    case lists:member(maps:get(<<"state">>, T), States) of
        true -> T;
        false -> timer:sleep(50), wait(Id, Who, States, N - 1)
    end.

exec_log(T) ->
    [#{<<"logs">> := [E | _]} | _] = maps:get(<<"logs">>, T),
    E.

%% ── identities and policy ───────────────────────────────────────────────────

identities() ->
    T = task([<<"echo">>, <<"x">>]),
    ?assertMatch({401, _}, call(post, <<"/ga4gh/tes/v1/tasks">>, T, none)),
    ?assertMatch({401, _}, call(post, <<"/ga4gh/tes/v1/tasks">>, T, [{"authorization", "Bearer nonsense"}])),
    %% a peer header without the gate's key is nobody
    ?assertMatch({401, _}, call(post, <<"/ga4gh/tes/v1/tasks">>, T, [{"x-fed-member", "dgx-a"}])),
    ?assertMatch({401, _}, call(post, <<"/ga4gh/tes/v1/tasks">>, T,
                                [{"x-fed-tasks-key", "wrong"}, {"x-fed-member", "dgx-a"}])),
    has(<<"may not submit">>, refused(T, {peer, "dgx-z", ""})),
    %% the owner does not submit on the task port
    ?assertMatch({404, _}, call(post, <<"/ga4gh/tes/v1/tasks">>, T, owner)).

refusals() ->
    [Ex] = maps:get(<<"executors">>, task([<<"echo">>])),
    [has(<<"by digest">>, refused(task([<<"echo">>], #{<<"executors">> => [Ex#{<<"image">> => Bad}]})))
     || Bad <- [<<"tool:latest">>, <<"sha256:abc">>, <<"tool@sha256:abc">>, <<"@sha256:", (binary:copy(<<"a">>, 64))/binary>>,
                <<"sha256:", (binary:copy(<<"A">>, 64))/binary>>]],
    Other = <<"registry.example/other@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb">>,
    has(<<"not on this node's list">>, refused(task([<<"echo">>], #{<<"executors">> => [Ex#{<<"image">> => Other}]}))),
    has(<<"description is required">>, refused(task([<<"echo">>], #{<<"description">> => <<" ">>}))),
    has(<<"ram_gb">>, refused(task([<<"echo">>], #{<<"resources">> => #{<<"ram_gb">> => 64}}))),
    has(<<"/work/in/">>, refused(task([<<"echo">>], #{<<"inputs">> => [#{<<"path">> => <<"/etc/passwd">>, <<"content">> => <<"x">>}]}))),
    has(<<"/work/out/">>, refused(task([<<"echo">>], #{<<"outputs">> => [#{<<"path">> => <<"/work/out/../../x">>}]}))),
    Missing = <<"sha256:", (binary:copy(<<"c">>, 64))/binary>>,
    has(<<"held here">>, refused(task([<<"echo">>], #{<<"inputs">> => [#{<<"path">> => <<"/work/in/a">>, <<"url">> => Missing}]}))).

service_info() ->
    {200, #{<<"fvllmp">> := L}} = call(get, <<"/ga4gh/tes/v1/service-info">>, undefined, local()),
    ?assertMatch(#{<<"accepting">> := true, <<"images">> := [?IMAGE, ?LOADED], <<"gpu">> := false, <<"node">> := <<"test-node">>}, L),
    {200, #{<<"fvllmp">> := P}} = call(get, <<"/ga4gh/tes/v1/service-info">>, undefined, {peer, "dgx-a", ""}),
    ?assertMatch(#{<<"accepting">> := true, <<"free_slots">> := 2}, P),
    {200, #{<<"fvllmp">> := C}} = call(get, <<"/ga4gh/tes/v1/service-info">>, undefined, {peer, "dgx-c", ""}),
    ?assertEqual(false, maps:get(<<"accepting">>, C)).

%% ── running ─────────────────────────────────────────────────────────────────

runs_here(Dir) ->
    T = wait(submit(task([<<"echo">>, <<"hello">>, <<"federation">>]))),
    ?assertEqual(<<"COMPLETE">>, maps:get(<<"state">>, T)),
    [#{<<"outputs">> := [#{<<"url">> := <<"sha256:", Hex/binary>>}]}] = maps:get(<<"logs">>, T),
    ?assertEqual({200, <<"hello federation\n">>}, call(get, <<"/fed/data/sha256/", Hex/binary>>, undefined, local())),
    {ok, A} = file:read_file(filename:join([Dir, "fake", "last-args"])),
    Args = binary:split(A, <<"\n">>, [global]),
    [?assert(lists:member(F, Args)) || F <- [<<"--read-only">>, <<"--cap-drop">>, <<"no-new-privileges">>, <<"--pids-limit">>]],
    ?assertEqual(<<"none">>, after_flag(<<"--network">>, Args)),
    ?assertEqual([], filelib:wildcard(filename:join([Dir, "state", "work", "*"]))).

loaded_image() ->
    [Ex] = maps:get(<<"executors">>, task([<<"echo">>])),
    T = wait(submit(task([<<"echo">>, <<"loaded">>], #{<<"executors">> => [Ex#{<<"image">> => ?LOADED, <<"command">> => [<<"echo">>, <<"loaded">>]}]}))),
    ?assertEqual(<<"COMPLETE">>, maps:get(<<"state">>, T)),
    ?assertEqual(?LOADED, maps:get(<<"image">>, hd(maps:get(<<"executors">>, T)))).

after_flag(F, [F, V | _]) -> V;
after_flag(F, [_ | R]) -> after_flag(F, R).

failing() ->
    T = wait(submit(task([<<"fail">>]))),
    ?assertEqual(<<"EXECUTOR_ERROR">>, maps:get(<<"state">>, T)),
    ?assertEqual(<<"it broke\n">>, maps:get(<<"stderr">>, exec_log(T))).

time_limit() ->
    T = wait(submit(task([<<"sleep">>, <<"30">>]))),
    ?assertEqual(<<"SYSTEM_ERROR">>, maps:get(<<"state">>, T)),
    ?assertMatch(#{<<"charged">> := true}, maps:get(<<"usage">>, T)).

cancel() ->
    Id = submit(task([<<"sleep">>, <<"2.5">>])),
    wait(Id, local(), [<<"RUNNING">>], 200),
    ?assertMatch({200, _}, call(post, <<"/ga4gh/tes/v1/tasks/", Id/binary, ":cancel">>, #{}, local())),
    ?assertEqual(<<"CANCELED">>, maps:get(<<"state">>, wait(Id))).

peer_task() ->
    Peer = {peer, "dgx-a", "labapp"},
    Id = submit(task([<<"echo">>, <<"for a peer">>]), Peer),
    ?assertEqual(<<"COMPLETE">>, maps:get(<<"state">>, wait(Id, Peer))),
    ?assertMatch({404, _}, call(get, <<"/ga4gh/tes/v1/tasks/", Id/binary>>, undefined, local())),
    ?assertMatch({404, _}, call(get, <<"/ga4gh/tes/v1/tasks/", Id/binary>>, undefined, {peer, "dgx-c", ""})),
    {200, #{<<"tasks">> := Mine}} = call(get, <<"/ga4gh/tes/v1/tasks">>, undefined, Peer),
    ?assert(lists:member(Id, [maps:get(<<"id">>, X) || X <- Mine])).

%% A retried submission (its answer was lost) is the same task, not a copy.
peer_retry() ->
    Peer = {peer, "dgx-a", "labapp"},
    T = task([<<"echo">>, <<"once">>], #{<<"tags">> => #{<<"fvllmp_origin">> => <<"origin-1">>}}),
    Id = submit(T, Peer),
    ?assertEqual(Id, submit(T, Peer)),
    ?assertEqual(<<"COMPLETE">>, maps:get(<<"state">>, wait(Id, Peer))),
    ?assertEqual(1, length([X || #{<<"tags">> := #{<<"fvllmp_origin">> := <<"origin-1">>},
                                 <<"_source">> := #{<<"member">> := <<"dgx-a">>}} = X <- fed_tasks_store:all()])).

%% Creating tasks must not add timers: the scheduler ticks once a second,
%% however many tasks arrived (it once gained a tick chain per task).
no_tick_leak() ->
    Peer = {peer, "dgx-a", "labapp"},
    Ids = [submit(task([<<"echo">>, integer_to_binary(N)]), Peer) || N <- lists:seq(1, 20)],
    [wait(Id, Peer) || Id <- Ids],
    Sched = whereis(fed_tasks_sched),
    erlang:trace(Sched, true, ['receive']),
    timer:sleep(3000),
    erlang:trace(Sched, false, ['receive']),
    Ticks = count_ticks(0),
    ?assert(Ticks =< 4).

count_ticks(N) ->
    receive {trace, _, 'receive', tick} -> count_ticks(N + 1);
            {trace, _, 'receive', _} -> count_ticks(N)
    after 100 -> N
    end.

put_data(Bin, Who) ->
    Hex = binary:encode_hex(crypto:hash(sha256, Bin), lowercase),
    {201, _} = call(put, <<"/fed/data/sha256/", Hex/binary>>, {raw, Bin}, Who),
    Hex.

%% A hash seen elsewhere (a forwarded task, a log) opens nothing: reading data,
%% or naming it as an input, needs a claim; uploading the bytes gives one.
data_claims() ->
    Bin = <<"a lab's private sample">>,
    Hex = binary:encode_hex(crypto:hash(sha256, Bin), lowercase),
    Path = <<"/fed/data/sha256/", Hex/binary>>,
    Other = {local, "sender"}, Peer = {peer, "dgx-a", "app"},
    {201, _} = call(put, Path, {raw, Bin}, local()),
    ?assertEqual({200, Bin}, call(get, Path, undefined, local())),
    Head = fun(Who) ->   % a HEAD answer has no body to decode
                   {ok, {{_, C, _}, _, _}} = httpc:request(head, {"http://127.0.0.1:" ++ integer_to_list(?PORT)
                                                                  ++ binary_to_list(Path), as(Who)}, [{timeout, 10000}], []),
                   C
           end,
    ?assertEqual(200, Head(local())),
    [?assertMatch({404, _}, call(get, Path, undefined, Who)) || Who <- [Other, Peer]],
    [?assertEqual(404, Head(Who)) || Who <- [Other, Peer]],
    Input = #{<<"inputs">> => [#{<<"path">> => <<"/work/in/s">>, <<"url">> => <<"sha256:", Hex/binary>>}]},
    has(<<"held here">>, refused(task([<<"echo">>], Input), Other)),
    has(<<"held here">>, refused(task([<<"echo">>], Input), Peer)),
    %% uploading the same bytes proves having them: then it is theirs too
    {201, _} = call(put, Path, {raw, Bin}, Other),
    ?assertEqual({200, Bin}, call(get, Path, undefined, Other)),
    T = wait(submit(task([<<"echo">>, <<"x">>], Input), Other), Other),
    ?assertEqual(<<"COMPLETE">>, maps:get(<<"state">>, T)),
    ?assertMatch({404, _}, call(get, Path, undefined, Peer)).

data_delete() ->
    G = local(), Snd = {local, "sender"},
    Path = fun(H) -> <<"/fed/data/sha256/", H/binary>> end,
    %% the same bytes, uploaded by two applications
    X = put_data(<<"shared reference data">>, G),
    X = put_data(<<"shared reference data">>, Snd),
    ?assertEqual(["local:labapp", "local:sender"], [binary_to_list(O) || O <- fed_tasks_blobs:owners(X)]),
    ?assertMatch({204, _}, call(delete, Path(X), undefined, G)),
    ?assertMatch({200, _}, call(get, Path(X), undefined, Snd)),            % still the sender's
    ?assertMatch({404, _}, call(delete, Path(X), undefined, G)),            % not labapp's any more
    ?assertMatch({204, _}, call(delete, Path(X), undefined, Snd)),
    ?assertMatch({404, _}, call(get, Path(X), undefined, Snd)),            % gone
    %% another application's data: not yours, and nothing tells it exists
    Y = put_data(<<"only the sender's">>, Snd),
    ?assertMatch({404, _}, call(delete, Path(Y), undefined, G)),
    ?assertMatch({200, _}, call(get, Path(Y), undefined, Snd)),
    %% needed by an open task of the caller: 409 until it ends
    Z = put_data(<<"input of a running task">>, G),
    Id = submit(task([<<"sleep">>, <<"2">>], #{<<"inputs">> => [#{<<"path">> => <<"/work/in/z">>,
                                                                  <<"url">> => <<"sha256:", Z/binary>>}]})),
    {409, #{<<"error">> := E}} = call(delete, Path(Z), undefined, G),
    ?assertNotEqual(nomatch, binary:match(E, Id)),
    wait(Id),
    ?assertMatch({204, _}, call(delete, Path(Z), undefined, G)),
    ?assertMatch({404, _}, call(get, Path(Z), undefined, G)).

data_expiry() ->
    G = local(),
    Old = calendar:system_time_to_local_time(erlang:system_time(second) - 40 * 86400, second),
    Dir = fed_tasks_store:dir("blobs/sha256"),
    Age = fun(F) -> ok = file:change_time(filename:join(Dir, F), Old) end,
    Unused = put_data(<<"old data nobody names">>, G),
    Named = put_data(<<"old data a stored task names">>, G),
    Recent = put_data(<<"recent data">>, G),
    Id = submit(task([<<"echo">>, <<"x">>], #{<<"inputs">> => [#{<<"path">> => <<"/work/in/n">>,
                                                                <<"url">> => <<"sha256:", Named/binary>>}]})),
    wait(Id),
    Age(Unused), Age(Named),
    ok = file:write_file(filename:join(Dir, <<Unused/binary, ".123.part">>), <<"half an upload">>),
    Age(<<Unused/binary, ".123.part">>),
    {Removed, Bytes} = fed_tasks_blobs:expire(30),
    ?assert(Removed >= 1), ?assert(Bytes >= 21),
    ?assertNot(filelib:is_regular(fed_tasks_store:blob_path(Unused))),
    ?assertNot(filelib:is_regular(<<(fed_tasks_store:blob_path(Unused))/binary, ".owners">>)),
    ?assertNot(filelib:is_regular(filename:join(Dir, <<Unused/binary, ".123.part">>))),
    ?assert(filelib:is_regular(fed_tasks_store:blob_path(Named))),     % a stored task names it
    ?assert(filelib:is_regular(fed_tasks_store:blob_path(Recent))),
    %% a download is a use: the file time moves to now
    Age(Recent),
    {200, _} = call(get, <<"/fed/data/sha256/", Recent/binary>>, undefined, G),
    {ok, I} = file:read_file_info(fed_tasks_store:blob_path(Recent), [{time, posix}]),
    ?assert(element(6, I) > erlang:system_time(second) - 60).

%% Data from before claimants existed: the backfill gives each stored task's
%% source a claim on its inputs and outputs, leaves the data's time alone,
%% and runs once.
data_backfill() ->
    Done = [T || #{<<"state">> := <<"COMPLETE">>, <<"logs">> := [_ | _]} = T <- fed_tasks_store:all(),
                 [_ | _] <- [[H || #{<<"outputs">> := Os} <- maps:get(<<"logs">>, T),
                                   #{<<"url">> := <<"sha256:", H/binary>>} <- Os]]],
    [#{<<"logs">> := Logs, <<"_source">> := Src} | _] = Done,
    [Out | _] = [H || #{<<"outputs">> := Os} <- Logs, #{<<"url">> := <<"sha256:", H/binary>>} <- Os],
    Path = fed_tasks_store:blob_path(Out),
    file:delete(<<Path/binary, ".owners">>),                       % as before claimants existed
    {ok, I0} = file:read_file_info(Path, [{time, posix}]),
    Marker = filename:join(fed_tasks_store:dir("blobs"), "claims-backfilled"),
    file:delete(Marker),
    {Claims, Objects} = fed_tasks_blobs:backfill(),
    ?assert(Claims >= 1), ?assert(Objects >= 1),
    ?assert(lists:member(fed_tasks_blobs:key(Src), fed_tasks_blobs:owners(Out))),
    {ok, I1} = file:read_file_info(Path, [{time, posix}]),
    ?assertEqual(element(6, I0), element(6, I1)),                  % not a use
    ?assertEqual(done, fed_tasks_blobs:backfill()).

node_label() ->
    Info = fun() -> {200, #{<<"fvllmp">> := F}} = call(get, <<"/ga4gh/tes/v1/service-info">>, undefined, local()), F end,
    ?assertMatch(#{<<"node">> := <<"test-node">>, <<"node_label">> := <<"test-node">>}, Info()),   % none set: its id
    {200, #{<<"policy">> := P}} = call(?OWNER, get, <<"/owner/api/state">>, undefined, owner, []),
    Put = fun(Pol) -> element(1, call(?OWNER, put, <<"/owner/api/policy">>, Pol, owner, [])) end,
    ?assertEqual(200, Put(P#{<<"node_label">> => <<"DGX-Test 1"/utf8>>})),
    ?assertMatch(#{<<"node">> := <<"test-node">>, <<"node_label">> := <<"DGX-Test 1">>}, Info()),
    ?assertEqual(400, Put(P#{<<"node_label">> => <<"bad\nlabel">>})),
    ?assertEqual(400, Put(P#{<<"node_label">> => binary:copy(<<"x">>, 41)})),
    ?assertMatch(#{<<"node_label">> := <<"DGX-Test 1">>}, Info()),             % the bad ones changed nothing
    ?assertEqual(200, Put(maps:remove(<<"node_label">>, P))),
    ?assertMatch(#{<<"node_label">> := <<"test-node">>}, Info()).

open_index() ->
    All = fed_tasks_store:all(),
    Open = fed_tasks_store:open(),
    ?assert(length(All) > 10),
    ?assertEqual([], [Id || #{<<"id">> := Id, <<"state">> := St} <- Open, fed_tasks_store:terminal(St)]),
    ?assertEqual(lists:sort([Id || #{<<"id">> := Id, <<"state">> := St} <- All, not fed_tasks_store:terminal(St)]),
                 lists:sort([Id || #{<<"id">> := Id} <- Open])).

%% Finished tasks whose record is older than keep_tasks_days are removed; what
%% each source used is the same before and after, and stays the same when
%% expiry runs again or was interrupted between archiving and removing.
expiry() ->
    Old = calendar:system_time_to_universal_time(erlang:system_time(second) - 40 * 86400, second),
    Done = [T || #{<<"state">> := St} = T <- fed_tasks_store:all(), fed_tasks_store:terminal(St)],
    {Aged, Kept} = lists:split(length(Done) div 2, Done),
    File = fun(#{<<"id">> := Id}) -> filename:join(fed_tasks_store:dir("tasks"), <<Id/binary, ".json">>) end,
    [ok = file:change_time(File(T), Old) || T <- Aged],
    Before = fed_tasks_usage:all(),
    %% interrupted: one task archived, its record not yet removed
    [First | _] = Aged,
    1 = fed_tasks_usage:archive([First]),
    {Removed, Archived} = fed_tasks_sched:expire_now(),
    ?assertEqual(length(Aged), Removed),
    ?assertEqual(length(Aged) - 1, Archived),            % the interrupted one was not counted again
    ?assertEqual(Before, fed_tasks_usage:all()),
    ?assertEqual([], [T || T <- Aged, filelib:is_regular(File(T))]),
    ?assertEqual(length(Kept), length([T || T <- Kept, filelib:is_regular(File(T))])),
    ?assertEqual({0, 0}, fed_tasks_sched:expire_now()),
    ?assertEqual(Before, fed_tasks_usage:all()).

paused_peer() ->
    has(<<"may not submit">>, refused(task([<<"echo">>]), {peer, "dgx-c", ""})).

inputs() ->
    Hex = binary:encode_hex(crypto:hash(sha256, <<"ref">>), lowercase),
    ?assertMatch({201, _}, call(put, <<"/fed/data/sha256/", Hex/binary>>, {raw, <<"ref">>}, local())),
    T = wait(submit(task([<<"echo">>, <<"x">>], #{<<"inputs">> => [
        #{<<"path">> => <<"/work/in/a.txt">>, <<"content">> => <<"inline">>},
        #{<<"path">> => <<"/work/in/ref.bin">>, <<"url">> => <<"sha256:", Hex/binary>>}]}))),
    ?assertEqual(<<"COMPLETE">>, maps:get(<<"state">>, T)),
    ?assertEqual(9, maps:get(<<"bytes_in">>, maps:get(<<"usage">>, T))).

uploads() ->
    Good = binary:copy(<<"x">>, 100),
    H = binary:encode_hex(crypto:hash(sha256, Good), lowercase),
    ?assertMatch({422, _}, call(put, <<"/fed/data/sha256/", (binary:copy(<<"d">>, 64))/binary>>, {raw, Good}, local())),
    ?assertMatch({201, _}, call(put, <<"/fed/data/sha256/", H/binary>>, {raw, Good}, local())),
    Big = binary:copy(<<"y">>, 2 * 1048576),
    ?assertMatch({413, _}, call(put, <<"/fed/data/sha256/", (binary:encode_hex(crypto:hash(sha256, Big), lowercase))/binary>>,
                                {raw, Big}, local())),
    ?assertMatch({401, _}, call(put, <<"/fed/data/sha256/", H/binary>>, {raw, Good}, none)),
    ?assertEqual({206, binary:part(Good, 90, 10)},
                 call(?PORT, get, <<"/fed/data/sha256/", H/binary>>, undefined, local(), [{"range", "bytes=90-"}])).

charter() ->
    Id = submit(task([<<"echo">>, <<"x">>], #{<<"description">> => <<"count motifs in a sample">>}), {peer, "dgx-a", "labapp"}),
    wait(Id, {peer, "dgx-a", "labapp"}),
    Seen = [B || {charter, B} <- ets:lookup(stub_seen, charter),
                 binary:match(maps:get(<<"text">>, B), <<"count motifs in a sample">>) =/= nomatch],
    ?assertMatch([#{<<"app">> := <<"dgx-a/labapp">>}], Seen),
    [#{<<"text">> := Text}] = Seen,
    has(<<"sent by the federation node dgx-a for its application labapp">>, Text).

charter_refuses() ->
    Who = {peer, "dgx-a", "labapp"},
    Before = length(fed_tasks_store:all()),
    {403, R} = call(post, <<"/ga4gh/tes/v1/tasks">>, task([<<"echo">>, <<"x">>], #{<<"description">> => <<"REFUSE-ME">>}), Who),
    ?assertMatch(#{<<"error">> := <<"charter">>, <<"check_id">> := <<"abc123">>}, R),
    {503, R2} = call(post, <<"/ga4gh/tes/v1/tasks">>, task([<<"echo">>, <<"JUDGE-DOWN">>]), Who),
    ?assertMatch(#{<<"error">> := <<"charter_unavailable">>}, R2),
    ?assertEqual(Before, length(fed_tasks_store:all())),   % neither was accepted
    %% What it would run reaches the judge: every command, and inline scripts.
    {403, _} = call(post, <<"/ga4gh/tes/v1/tasks">>,
                    task([<<"sh">>, <<"/work/in/run.sh">>], #{<<"inputs">> => [#{<<"path">> => <<"/work/in/run.sh">>,
                                                                             <<"content">> => <<"echo REFUSE-ME">>}]}), Who),
    [Last] = [B || {charter, B} <- ets:lookup(stub_seen, charter),
                   binary:match(maps:get(<<"text">>, B), <<"/work/in/run.sh">>) =/= nomatch],
    has(<<"Inline input /work/in/run.sh:\necho REFUSE-ME">>, maps:get(<<"text">>, Last)),
    has(<<"command: sh /work/in/run.sh">>, maps:get(<<"text">>, Last)),
    ?assertEqual(<<"dgx-a">>, maps:get(<<"peer">>, Last)).

%% ── forwarding ──────────────────────────────────────────────────────────────

forwarded() ->
    Me = {local, "sender"},
    Hex = binary:encode_hex(crypto:hash(sha256, <<"input data">>), lowercase),
    {201, _} = call(put, <<"/fed/data/sha256/", Hex/binary>>, {raw, <<"input data">>}, Me),
    Id = submit(task([<<"echo">>, <<"remote">>], #{<<"inputs">> => [#{<<"path">> => <<"/work/in/d">>,
                                                                       <<"url">> => <<"sha256:", Hex/binary>>}]}), Me),
    T = wait(Id, Me),
    ?assertEqual(<<"COMPLETE">>, maps:get(<<"state">>, T)),
    ?assertMatch(#{<<"ran_on">> := <<"dgx-b">>, <<"ran_on_label">> := <<"DGX-2">>, <<"cpu_seconds">> := 1.5},
                 maps:get(<<"usage">>, T)),
    %% the input went to the peer, the task was submitted there
    ?assertMatch([{uploaded, Hex, <<"input data">>}], ets:lookup(stub_seen, uploaded)),
    [{submitted, Sub}] = ets:lookup(stub_seen, submitted),
    ?assertEqual(<<"a test task: echo some text">>, maps:get(<<"description">>, Sub)),
    %% it carries this node's id, so a retried submission is not a copy there
    ?assertMatch(#{<<"fvllmp_origin">> := Id}, maps:get(<<"tags">>, Sub)),
    %% the output is now in THIS node's store, verified, for the local app
    [#{<<"outputs">> := [#{<<"url">> := <<"sha256:", Out/binary>>}]} | _] = maps:get(<<"logs">>, T),
    ?assertEqual({200, ?REMOTE_RESULT}, call(get, <<"/fed/data/sha256/", Out/binary>>, undefined, Me)),
    %% every call to the proxy carried the node's task key
    ?assert(lists:all(fun({forward, _, _, K}) -> K =:= ?KEY end, ets:lookup(stub_seen, forward))).

usage() ->
    {200, Mine} = call(get, <<"/fed/usage">>, undefined, local()),
    ?assertMatch(#{<<"kind">> := <<"local">>}, Mine),
    ?assert(maps:get(<<"charged_tasks">>, Mine) >= 4),
    {200, Peer} = call(get, <<"/fed/usage">>, undefined, {peer, "dgx-a", ""}),
    ?assertMatch(#{<<"kind">> := <<"peer">>}, Peer),
    ?assert(maps:get(<<"tasks">>, Peer) >= 2),
    {200, Sent} = call(get, <<"/fed/usage">>, undefined, {local, "sender"}),
    ?assertEqual(#{<<"dgx-b">> => 1}, maps:get(<<"ran_on_peers">>, Sent)).

%% ── the owner ───────────────────────────────────────────────────────────────

owner() ->
    {200, S} = call(?OWNER, get, <<"/owner/api/state">>, undefined, owner, []),
    #{<<"tasks">> := Tasks, <<"peers">> := Peers, <<"local_apps">> := Apps, <<"usage">> := U} = S,
    Kinds = lists:usort([maps:get(<<"kind">>, maps:get(<<"source">>, T)) || T <- Tasks]),
    ?assertEqual([<<"local">>, <<"peer">>], Kinds),
    ?assert(lists:any(fun(#{<<"where">> := W}) -> W =:= <<"on dgx-b">> end, Tasks)),
    %% once placed on a peer, no stale placement note
    [?assertEqual(null, maps:get(<<"note">>, T)) || #{<<"where">> := <<"on dgx-b">>} = T <- Tasks],
    %% held images: pulled by digest, loaded by ID with its local name
    ?assertEqual(lists:sort([#{<<"image">> => <<"registry.example/tool@sha256:aaaa">>, <<"size">> => <<"10MB">>},
                  #{<<"image">> => <<"sha256:eeee">>, <<"name">> => <<"<none>:<none>">>, <<"size">> => <<"5MB">>},
                  #{<<"image">> => ?LOADED, <<"size">> => <<"98MB">>}]),
                 lists:sort(maps:get(<<"images">>, S))),
    ?assert(lists:any(fun(#{<<"name">> := N}) -> N =:= <<"dgx-b">> end, Peers)),
    ?assertEqual([<<"labapp">>, <<"sender">>], lists:sort([maps:get(<<"app">>, A) || A <- Apps])),
    ?assert(maps:is_key(<<"peer:dgx-a">>, U)),
    %% a new application, its token works at once; a new token replaces it
    {200, #{<<"token">> := T1}} = call(?OWNER, post, <<"/owner/api/local/newapp">>, #{}, owner, []),
    ?assertMatch({409, _}, call(?OWNER, post, <<"/owner/api/local/newapp">>, #{}, owner, [])),
    Info = fun(Tok) -> call(get, <<"/ga4gh/tes/v1/service-info">>, undefined, [{"authorization", "Bearer " ++ binary_to_list(Tok)}]) end,
    ?assertMatch({200, _}, Info(T1)),
    {200, #{<<"token">> := T2}} = call(?OWNER, post, <<"/owner/api/local/newapp/rotate">>, #{}, owner, []),
    ?assertMatch({401, _}, Info(T1)),
    ?assertMatch({200, _}, Info(T2)),
    {200, _} = call(?OWNER, delete, <<"/owner/api/local/newapp">>, undefined, owner, []),
    ?assertMatch({401, _}, Info(T2)),
    %% the policy: pause a peer from the owner's page
    #{<<"policy">> := P} = S,
    #{<<"peers">> := #{<<"dgx-a">> := A0} = PP} = P,
    {200, _} = call(?OWNER, put, <<"/owner/api/policy">>, P#{<<"peers">> => PP#{<<"dgx-a">> => A0#{<<"accept">> => false}}}, owner, []),
    has(<<"may not submit">>, refused(task([<<"echo">>]), {peer, "dgx-a", ""})),
    {200, _} = call(?OWNER, put, <<"/owner/api/policy">>, P, owner, []),
    %% cancel any task
    Id = submit(task([<<"sleep">>, <<"2.5">>]), {peer, "dgx-a", ""}),
    wait(Id, {peer, "dgx-a", ""}, [<<"RUNNING">>], 200),
    ?assertMatch({200, _}, call(?OWNER, post, <<"/owner/api/tasks/", Id/binary, "/cancel">>, #{}, owner, [])),
    ?assertEqual(<<"CANCELED">>, maps:get(<<"state">>, wait(Id, {peer, "dgx-a", ""}))),
    %% the page
    {200, Html} = call(?OWNER, get, <<"/owner/">>, undefined, owner, []),
    has(<<"Federation tasks">>, Html).

owner_refusals() ->
    ?assertMatch({403, _}, call(?OWNER, get, <<"/owner/api/state">>, undefined, none, [])),
    ?assertMatch({403, _}, call(?OWNER, get, <<"/owner/api/state">>, undefined, [{"x-fed-owner", "1"}], [])),
    ?assertMatch({403, _}, call(?OWNER, get, <<"/owner/api/state">>, undefined, local(), [])),
    %% a change without x-requested-with (a form posted from elsewhere)
    ?assertMatch({403, _}, call(?OWNER, post, <<"/owner/api/local/x">>, #{}, [{"x-fed-tasks-key", binary_to_list(?KEY)},
                                                                              {"x-fed-owner", "1"}], [])).

%% ── a real container ────────────────────────────────────────────────────────

real_docker(Dir) ->
    case os:getenv("FED_TASKS_TEST_IMAGE") of
        false -> ok;
        Image ->
            Saved = application:get_env(fed_tasks, docker, ["docker"]),
            application:set_env(fed_tasks, docker, ["docker"]),
            PolFile = filename:join(Dir, "policy.json"),
            {ok, P0} = file:read_file(PolFile),
            P = jiffy:decode(P0, [return_maps]),
            #{<<"local">> := #{<<"labapp">> := G} = L} = P,
            ok = file:write_file(PolFile, jiffy:encode(P#{<<"local">> => L#{<<"labapp">> => G#{<<"images">> => [list_to_binary(Image)], <<"max_seconds">> => 60}}})),
            try
                Cmd = [<<"sh">>, <<"-c">>,
                       <<"cat /work/in/a.txt > /work/out/result.txt; ",
                         "(wget -q -T 3 -O- http://1.1.1.1 >/dev/null 2>&1 && echo NET) >> /work/out/result.txt; ",
                         "(touch /etc/x 2>/dev/null && echo RW) >> /work/out/result.txt; true">>],
                T0 = task(Cmd, #{<<"inputs">> => [#{<<"path">> => <<"/work/in/a.txt">>, <<"content">> => <<"from the input\n">>}]}),
                [Ex] = maps:get(<<"executors">>, T0),
                T = wait(submit(T0#{<<"executors">> => [Ex#{<<"image">> => list_to_binary(Image)}]})),
                ?assertEqual(<<"COMPLETE">>, maps:get(<<"state">>, T)),
                [#{<<"outputs">> := [#{<<"url">> := <<"sha256:", Hex/binary>>}]}] = maps:get(<<"logs">>, T),
                ?assertEqual({200, <<"from the input\n">>}, call(get, <<"/fed/data/sha256/", Hex/binary>>, undefined, local()))
            after
                application:set_env(fed_tasks, docker, Saved),
                ok = file:write_file(PolFile, P0)
            end
    end.

image_ref_test_() ->
    H = binary:copy(<<"0f">>, 32),
    [?_assert(fed_tasks_policy:image_ref(<<"r.example/x@sha256:", H/binary>>)),
     ?_assertNot(fed_tasks_policy:image_ref(<<"sha256:", H/binary>>)),
     ?_assertNot(fed_tasks_policy:image_ref(<<"x:latest">>)),
     ?_assertNot(fed_tasks_policy:image_ref(<<"sha256:", H/binary, "0">>)),
     ?_assertNot(fed_tasks_policy:image_ref(undefined))].
