%%% fed_tasks_blobs — who holds a piece of data, and when it goes
%%% (docs/TASKS-INTERFACE.md, sections 3 and 4b).
%%%
%%% Data is content-addressed and shared: the same bytes may be uploaded by two
%%% applications, pushed here by a peer for its task, or produced by a task.
%%% Each blob has a sidecar, <hex>.owners, one source key per line
%%% ("local:<app>", "peer:<member>"): the sources that uploaded it or own it as
%%% a task's output.
%%%
%%% - release(Hex, Source): a source gives up its claim (DELETE). The bytes go
%%%   when nobody else claims them and no open task names them.
%%% - A blob's file time is its last use: an upload, a download, a task that
%%%   names it, a task that produced it (touch/1).
%%% - expire(Days): hourly (fed_tasks_sched), a blob that no stored task names
%%%   and that was not used for Days is removed; so are temporary files of an
%%%   interrupted upload or download older than a day.
-module(fed_tasks_blobs).

-export([own/2, owners/1, claimed/2, release/2, touch/1, expire/1, held/0, key/1, backfill/0]).

key(#{<<"kind">> := <<"local">>, <<"app">> := A}) -> <<"local:", A/binary>>;
key(#{<<"kind">> := <<"peer">>, <<"member">> := M}) -> <<"peer:", M/binary>>;
key(_) -> undefined.

sidecar(Hex) -> <<(fed_tasks_store:blob_path(Hex))/binary, ".owners">>.

%% owners(Hex) -> [Key]
owners(Hex) ->
    case file:read_file(sidecar(Hex)) of
        {ok, B} -> lists:usort([L || L <- binary:split(B, <<"\n">>, [global, trim_all])]);
        _ -> []
    end.

%% own(Hex, SourceMap): that source claims the blob (it uploaded it, or its
%% task produced it); also a use.
own(Hex, Src) ->
    claim(Hex, Src),
    touch(Hex).

%% claimed(Hex, SourceMap) -> boolean(): that source holds a claim on the blob
%% (it uploaded it, or its task produced it). Only then may it read it or name
%% it as a task's input: a hash seen elsewhere (a forwarded task, a log) opens
%% nothing. Uploading the bytes is the way to a claim: it proves having them.
claimed(Hex, Src) ->
    case key(Src) of
        undefined -> false;
        K -> lists:member(K, owners(Hex))
    end.

claim(Hex, Src) ->
    case key(Src) of
        undefined -> ok;
        K ->
            Os = owners(Hex),
            lists:member(K, Os) orelse write_owners(Hex, [K | Os]),
            ok
    end.

%% backfill() -> {Claims, Blobs} | done: once per node (a marker file), when
%% the runner starts. Data stored before claimants existed (PR #59) has none,
%% so its applications could not DELETE it: each stored task's source now
%% claims that task's inputs and outputs still held here. Not a use: the
%% data's time is left as it was, so its expiry is not pushed back.
backfill() ->
    Marker = filename:join(fed_tasks_store:dir("blobs"), "claims-backfilled"),
    case filelib:is_regular(Marker) of
        true -> done;
        false ->
            Pairs = lists:usort([{H, S} || #{<<"_source">> := S} = T <- fed_tasks_store:all(),
                                           H <- inputs(T) ++ outputs(T),
                                           filelib:is_regular(fed_tasks_store:blob_path(H))]),
            [claim(H, S) || {H, S} <- Pairs],
            ok = file:write_file(Marker, io_lib:format("~p claims on ~p objects~n",
                                                       [length(Pairs), length(lists:usort([H || {H, _} <- Pairs]))])),
            logger:notice("fed_tasks_blobs: claims backfilled from the stored tasks: ~p on ~p objects",
                          [length(Pairs), length(lists:usort([H || {H, _} <- Pairs]))]),
            {length(Pairs), length(lists:usort([H || {H, _} <- Pairs]))}
    end.

write_owners(Hex, Os) ->
    F = sidecar(Hex),
    case lists:usort(Os) of
        [] -> file:delete(F), true;
        L ->
            ok = file:write_file(<<F/binary, ".new">>, [[O, $\n] || O <- L]),
            ok = file:rename(<<F/binary, ".new">>, F),
            true
    end.

%% touch(Hex): the blob was used now (its file time is its last use).
touch(Hex) ->
    case fed_tasks_store:blob_path(Hex) of
        undefined -> ok;
        P -> _ = file:change_time(P, calendar:local_time()), ok
    end.

%% release(Hex, SourceMap) -> ok | not_yours | {in_use, TaskId}
release(Hex, Src) ->
    K = key(Src),
    Os = owners(Hex),
    case lists:member(K, Os) of
        false -> not_yours;
        true ->
            Mine = [Id || #{<<"id">> := Id, <<"_source">> := S} = T <- fed_tasks_store:open(),
                          key(S) =:= K, lists:member(Hex, inputs(T))],
            case Mine of
                [Id | _] -> {in_use, Id};
                [] ->
                    Left = Os -- [K],
                    write_owners(Hex, Left),
                    Needed = [x || T <- fed_tasks_store:open(), lists:member(Hex, inputs(T))],
                    case Left =:= [] andalso Needed =:= [] of
                        true -> file:delete(fed_tasks_store:blob_path(Hex));
                        false -> ok
                    end,
                    ok
            end
    end.

%% expire(Days) -> {Removed, Bytes}
expire(Days) ->
    Dir = fed_tasks_store:dir("blobs/sha256"),
    Now = erlang:system_time(second),
    Cutoff = Now - round(Days * 86400),
    Refs = sets:from_list(lists:append([inputs(T) ++ outputs(T) || T <- fed_tasks_store:all()]), [{version, 2}]),
    {ok, Files} = file:list_dir(Dir),
    lists:foldl(
      fun(F, {N, B} = Acc) ->
              P = filename:join(Dir, F),
              case classify(F) of
                  {blob, Hex} ->
                      case mtime(P) of
                          M when M > 0, M =< Cutoff ->
                              case sets:is_element(list_to_binary(Hex), Refs) of
                                  true -> Acc;
                                  false ->
                                      Size = filelib:file_size(P),
                                      file:delete(P),
                                      file:delete(P ++ ".owners"),
                                      {N + 1, B + Size}
                              end;
                          _ -> Acc
                      end;
                  temp ->
                      case mtime(P) of
                          M when M > 0, M =< Now - 86400 -> file:delete(P), Acc;
                          _ -> Acc
                      end;
                  _ -> Acc
              end
      end, {0, 0}, Files).

%% held() -> {Blobs, Bytes}: what this node holds now.
held() ->
    Dir = fed_tasks_store:dir("blobs/sha256"),
    {ok, Files} = file:list_dir(Dir),
    lists:foldl(fun(F, {N, B}) ->
                        case classify(F) of
                            {blob, _} -> {N + 1, B + filelib:file_size(filename:join(Dir, F))};
                            _ -> {N, B}
                        end
                end, {0, 0}, Files).

classify(F) ->
    case re:run(F, "^([0-9a-f]{64})(\\..*)?$", [{capture, all_but_first, list}]) of
        {match, [Hex]} -> {blob, Hex};
        {match, [_, ".owners"]} -> sidecar;
        {match, [_, Ext]} when Ext =/= ".owners" -> temp;     % .part..., .tmp, .fetch, .owners.new
        _ -> other
    end.

mtime(P) ->
    case file:read_file_info(P, [{time, posix}]) of
        {ok, I} -> element(6, I);
        _ -> 0
    end.

inputs(T) ->
    [H || #{<<"url">> := <<"sha256:", H/binary>>} <- maps:get(<<"inputs">>, T, [])].

outputs(T) ->
    [H || #{<<"outputs">> := Os} <- maps:get(<<"logs">>, T, []), #{<<"url">> := <<"sha256:", H/binary>>} <- Os].
