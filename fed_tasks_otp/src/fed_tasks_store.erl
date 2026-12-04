%%% fed_tasks_store — tasks and data on disk (docs/TASKS-DESIGN.md).
%%%
%%% A task is a JSON object in <state_dir>/tasks/<id>.json (binary keys, as
%%% the TES API has them; keys starting with "_" are this node's own:
%%% "_app", "_limits"). Writes are atomic (temp file + rename) and go
%%% through fed_tasks_sched, so two writers never interleave.
%%%
%%% Data is content-addressed: <state_dir>/blobs/sha256/<hex>.
%%%
%%% The open tasks (not yet COMPLETE, EXECUTOR_ERROR, SYSTEM_ERROR or
%%% CANCELED) are also kept in an index (ETS, rebuilt by index/0 when the
%%% scheduler starts, kept by save/1): the scheduler looks at the open ones
%%% every second without reading every task ever stored. With 300 stored
%%% tasks, reading them all each second kept DGX-B's runner at 5% CPU.
-module(fed_tasks_store).

-export([dir/1, save/1, load/1, all/0, open/0, index/0, remove/1, modified/1,
         blob_path/1, put_blob/1, valid_id/1, now/0, terminal/1]).

-define(OPEN, fed_tasks_open).
-define(TERMINAL, [<<"COMPLETE">>, <<"EXECUTOR_ERROR">>, <<"SYSTEM_ERROR">>, <<"CANCELED">>]).

terminal(State) -> lists:member(State, ?TERMINAL).

%% index() -> ok: (re)build the open-task index from disk, once.
index() ->
    case ets:info(?OPEN) of
        undefined -> ets:new(?OPEN, [named_table, public, set]);
        _ -> ets:delete_all_objects(?OPEN)
    end,
    [ets:insert(?OPEN, {Id}) || #{<<"id">> := Id, <<"state">> := St} <- all(), not terminal(St)],
    ok.

%% open() -> the open tasks, read from disk (few).
open() ->
    case ets:info(?OPEN) of
        undefined -> [T || #{<<"state">> := St} = T <- all(), not terminal(St)];
        _ -> lists:sort(fun(A, B) -> maps:get(<<"id">>, A) =< maps:get(<<"id">>, B) end,
                        [T || {Id} <- ets:tab2list(?OPEN), T <- [load(Id)], is_map(T)])
    end.

track(#{<<"id">> := Id, <<"state">> := St}) ->
    catch case terminal(St) of
              true -> ets:delete(?OPEN, Id);
              false -> ets:insert(?OPEN, {Id})
          end;
track(_) -> ok.

%% remove(Id): the task's record is gone (expiry, fed_tasks_sched).
remove(Id) ->
    catch ets:delete(?OPEN, Id),
    file:delete(task_file(Id)).

%% modified(Id) -> unix seconds of the record's last write (when it ended,
%% for a finished task), or 0.
modified(Id) ->
    case file:read_file_info(task_file(Id), [{time, posix}]) of
        {ok, I} -> element(6, I);
        _ -> 0
    end.

dir(Sub) ->
    D = filename:join(application:get_env(fed_tasks, state_dir, "/srv/fed-tasks/state"), Sub),
    ok = filelib:ensure_path(D),
    D.

valid_id(Id) when is_binary(Id) ->
    re:run(Id, <<"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$">>) =/= nomatch;
valid_id(_) ->
    false.

task_file(Id) -> filename:join(dir("tasks"), <<Id/binary, ".json">>).

save(#{<<"id">> := Id} = Task) ->
    Path = task_file(Id),
    Tmp = <<Path/binary, ".tmp">>,
    ok = file:write_file(Tmp, jiffy:encode(Task, [force_utf8])),
    ok = file:rename(Tmp, Path),
    track(Task),
    Task.

load(Id) ->
    case valid_id(Id) andalso file:read_file(task_file(Id)) of
        {ok, Bin} -> decode(Bin);
        _ -> undefined
    end.

all() ->
    Files = lists:sort(filelib:wildcard(filename:join(dir("tasks"), "*.json"))),
    [T || F <- Files, {ok, B} <- [file:read_file(F)], T <- [decode(B)], T =/= undefined].

decode(Bin) ->
    try jiffy:decode(Bin, [return_maps]) catch _:_ -> undefined end.

%% blob_path(Hex) -> Path | undefined: a well-formed name, held or not.
blob_path(Hex) when is_binary(Hex), byte_size(Hex) =:= 64 ->
    case re:run(Hex, <<"^[0-9a-f]{64}$">>) of
        nomatch -> undefined;
        _ -> filename:join(dir("blobs/sha256"), Hex)
    end;
blob_path(_) ->
    undefined.

put_blob(Data) ->
    Hex = hex(crypto:hash(sha256, Data)),
    Path = blob_path(Hex),
    case filelib:is_regular(Path) of
        true -> ok;
        false ->
            Tmp = <<Path/binary, ".tmp">>,
            ok = file:write_file(Tmp, Data),
            ok = file:rename(Tmp, Path)
    end,
    Hex.

hex(Bin) -> binary:encode_hex(Bin, lowercase).

now() ->
    list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])).
