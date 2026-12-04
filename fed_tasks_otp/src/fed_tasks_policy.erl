%%% fed_tasks_policy — the owner's rules (docs/TASKS-DESIGN.md section 4).
%%%
%%% One JSON file (policy_file), read on every use; the owner edits it from
%%% the dashboard (fed_tasks_owner). No file: nothing runs.
%%%
%%%   {"max_concurrent": 2, "keep_free_gb": 16,
%%%    "local": {"labapp": {"images": ["name@sha256:<hex>"], "federate": true,
%%%                          "max_cpus": 4, "max_ram_gb": 8, "max_disk_gb": 20,
%%%                          "max_seconds": 3600, "max_upload_gb": 2, "network": false}},
%%%    "peers": {"dgx-a":   {"accept": true, "images": [...], "max_concurrent": 1,
%%%                          "max_cpus": 4, ...}}}
%%%
%%% GPU (decision D4, 2026-11-21): off by default. A task asks for it with
%%% "resources": {"gpu": true} (an FVLLMP extension of TES); it may run here
%%% only if its rules say "gpu": true and the node allows "gpu_max_tasks"
%%% (0 by default) GPU tasks at once. The GPU belongs to the models first.
%%%
%%% "local": this node's own applications. "images" are what may run HERE;
%%% with "federate": true a task may also go to a peer (whose own rules then
%%% decide). "peers": the federation nodes this node takes tasks from.
-module(fed_tasks_policy).

-export([image_ref/1, read/0, write/1, rules/1, check/2, num/2, label_ok/1, node_label/1]).

file() -> application:get_env(fed_tasks, policy_file, "/srv/fed-tasks/policy.json").

read() ->
    case file:read_file(file()) of
        {ok, Bin} ->
            try jiffy:decode(Bin, [return_maps]) of
                M when is_map(M) -> M;
                _ -> #{}
            catch _:_ -> #{}
            end;
        _ -> #{}
    end.

write(Policy) when is_map(Policy) ->
    F = file(),
    Tmp = F ++ ".tmp",
    ok = file:write_file(Tmp, jiffy:encode(Policy, [pretty])),
    ok = file:rename(Tmp, F).

%% rules(Source) -> map() | undefined
rules({local, App}) ->
    maps:get(App, maps:get(<<"local">>, read(), #{}), undefined);
rules({peer, M, _}) ->
    case maps:get(M, maps:get(<<"peers">>, read(), #{}), undefined) of
        #{<<"accept">> := true} = R -> R;
        _ -> undefined
    end.

num(Key, Map) ->
    case maps:get(Key, Map, 0) of
        N when is_number(N) -> N;
        _ -> 0
    end.

%% check(Source, Task) -> {ok, Limits} | {refused, Why}
%% Limits has <<"here">>: whether this node itself may run it (the image is
%% on its list for that source); a local task that may not run here can only
%% federate.
check(Source, Task) ->
    try
        {ok, check1(Source, Task)}
    catch throw:{refused, Why} -> {refused, iolist_to_binary(Why)}
    end.

refuse(Fmt, Args) -> throw({refused, io_lib:format(Fmt, Args)}).

who({local, App}) -> ["the local application ", App];
who({peer, M, _}) -> ["the node ", M].

check1(Source, Task) ->
    R = case rules(Source) of
            M when is_map(M) -> M;
            _ -> refuse("~s may not submit tasks here", [who(Source)])
        end,
    [case string:trim(to_bin(maps:get(F, Task, <<>>))) of
         <<>> -> refuse("~s is required (the charter check reads it)", [F]);
         _ -> ok
     end || F <- [<<"name">>, <<"description">>]],
    Ex = case maps:get(<<"executors">>, Task, []) of
             [E] when is_map(E) -> E;
             _ -> refuse("exactly one executor (this node runs single-executor tasks)", [])
         end,
    Image = to_bin(maps:get(<<"image">>, Ex, <<>>)),
    image_ref(Image)
        orelse refuse("image must be named by digest (name@sha256:...)", []),
    Here = lists:member(Image, maps:get(<<"images">>, R, [])),
    Federate = element(1, Source) =:= local andalso maps:get(<<"federate">>, R, false) =:= true,
    (Here orelse Federate)
        orelse refuse("image ~s is not on this node's list for ~s", [Image, who(Source)]),
    case maps:get(<<"command">>, Ex, []) of
        [_ | _] = Cmd -> lists:all(fun is_binary/1, Cmd)
                             orelse refuse("command must be a non-empty list of strings", []);
        _ -> refuse("command must be a non-empty list of strings", [])
    end,
    Res = case maps:get(<<"resources">>, Task, #{}) of X when is_map(X) -> X; _ -> #{} end,
    Want = fun(K) -> case maps:get(K, Res, 1) of N when is_number(N) -> N; _ -> 1 end end,
    [begin
         V = Want(K),
         Max = num(Limit, R),
         (V > 0 andalso V =< Max)
             orelse refuse("~s ~p is outside the limit ~p for ~s", [K, V, Max, who(Source)])
     end || {K, Limit} <- [{<<"cpu_cores">>, <<"max_cpus">>}, {<<"ram_gb">>, <<"max_ram_gb">>},
                           {<<"disk_gb">>, <<"max_disk_gb">>}]],
    Gpu = maps:get(<<"gpu">>, Res, false) =:= true,
    Gpu andalso not (maps:get(<<"gpu">>, R, false) =:= true andalso num(<<"gpu_max_tasks">>, read()) > 0)
        andalso refuse("a GPU is not allowed for ~s on this node", [who(Source)]),
    [check_input(I, Source) || I <- maps:get(<<"inputs">>, Task, [])],
    [check_path(maps:get(<<"path">>, O, <<>>), <<"/work/out/">>, "output")
     || O <- maps:get(<<"outputs">>, Task, [])],
    #{<<"cpu">> => Want(<<"cpu_cores">>), <<"ram_gb">> => Want(<<"ram_gb">>),
      <<"disk_gb">> => Want(<<"disk_gb">>),
      <<"max_seconds">> => case num(<<"max_seconds">>, R) of 0 -> 600; S -> S end,
      <<"network">> => maps:get(<<"network">>, R, false) =:= true,
      <<"gpu">> => Gpu,
      <<"here">> => Here, <<"federate">> => Federate}.

check_input(I, Source) when is_map(I) ->
    Path = maps:get(<<"path">>, I, <<>>),
    check_path(Path, <<"/work/in/">>, "input"),
    case I of
        #{<<"content">> := C} when is_binary(C) -> ok;
        #{<<"url">> := <<"sha256:", Hex/binary>>} ->
            case fed_tasks_store:blob_path(Hex) of
                undefined -> refuse_input(Path);
                %% held here, and the sender's: it uploaded it or its task
                %% produced it (fed_tasks_blobs:claimed/2)
                P -> (filelib:is_regular(P)
                      andalso fed_tasks_blobs:claimed(Hex, fed_tasks_auth:source_map(Source)))
                         orelse refuse_input(Path)
            end;
        _ -> refuse_input(Path)
    end;
check_input(_, _) ->
    refuse("an input must be an object", []).

refuse_input(Path) ->
    refuse("input ~s: give content, or url sha256:<hex> of data held here", [Path]).

check_path(Path, Prefix, What) ->
    P = to_bin(Path),
    (binary:longest_common_prefix([P, Prefix]) =:= byte_size(Prefix)
     andalso binary:match(P, <<"..">>) =:= nomatch)
        orelse refuse("~s path ~p must be under ~s", [What, P, Prefix]).

to_bin(B) when is_binary(B) -> B;
to_bin(_) -> <<>>.

%% image_ref(Image) -> boolean(): name@sha256:<64 hex>, the digest of the
%% image's manifest (which pins its config and every layer). A pulled image
%% has it from its registry; a loaded one (docker load of an OCI archive, on
%% Docker's containerd store) has it too: the manifest in the archive's
%% index.json. Never a tag, and never a bare image ID: on the classic store
%% that is the config's hash, on the containerd store the manifest's, so the
%% same ID would not name the same image on every node.
image_ref(Image) when is_binary(Image) ->
    case binary:split(Image, <<"@sha256:">>) of
        [Name, Hex] when Name =/= <<>> -> hex64(Hex);
        _ -> false
    end;
image_ref(_) -> false.

hex64(H) -> byte_size(H) =:= 64 andalso lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end, binary_to_list(H)).

%% A node's display label (node_label in the policy, set by its owner, e.g.
%% "DGX-1"): what people call the node. Its id (FEDERATION_NAME) stays the
%% identity everywhere else: tokens, certificates, records.
label_ok(L) when is_binary(L), byte_size(L) >= 1, byte_size(L) =< 120 ->
    case unicode:characters_to_list(L) of
        Cs when is_list(Cs) ->
            length(Cs) =< 40 andalso lists:all(fun(C) -> C >= 32 andalso C =/= 127 end, Cs)
                andalso string:trim(Cs) =/= [];
        _ -> false
    end;
label_ok(_) -> false.

%% node_label(NodeId) -> the label, or the id when none is set.
node_label(Node) ->
    case maps:get(<<"node_label">>, read(), undefined) of
        L when is_binary(L) -> case label_ok(L) of true -> L; false -> Node end;
        _ -> Node
    end.
