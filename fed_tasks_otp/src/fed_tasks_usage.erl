%%% fed_tasks_usage — what each application used on this node
%%% (docs/TASKS-DESIGN.md section 6).
%%%
%%% Derived from the task records themselves, not kept separately: a task's
%%% usage is written once, when it ends (fed_tasks_run), with whether it is
%%% charged. Charged: what the task's own code used, also when it fails,
%%% overruns the node's limit or is cancelled by its application. Not charged:
%%% what this node loses (its own SYSTEM_ERROR, a restart).
%%%
%%% This is the receiving node's side of the ledger; the application keeps its
%%% own. Task credits are counted apart from model credits for now (D5).
-module(fed_tasks_usage).

-export([of_source/1, all/0, archive/1, archived_removed/0]).

-define(SUMMED, [<<"seconds">>, <<"cpu_seconds">>, <<"ram_gb_seconds">>, <<"bytes_in">>, <<"bytes_out">>]).

%% of_source(SourceMap) -> what that source used here. For this node's own
%% applications it includes their tasks that ran on peers (usage "ran_on").
of_source(#{<<"kind">> := K} = Src) ->
    Key = key(Src),
    Live = summarise([T || #{<<"_source">> := S} = T <- fed_tasks_store:all(), key(S) =:= Key]),
    Arch = maps:get(Key, maps:get(<<"by_source">>, read_archive(), #{}), empty()),
    (merge(Arch, Live))#{<<"source">> => Src, <<"kind">> => K}.

%% all() -> #{"local:<app>" | "peer:<member>" => summary}, for the owner.
all() ->
    Tasks = fed_tasks_store:all(),
    Arch = maps:get(<<"by_source">>, read_archive(), #{}),
    Srcs = lists:usort([key(S) || #{<<"_source">> := S} <- Tasks] ++ maps:keys(Arch)),
    maps:from_list([{K, merge(maps:get(K, Arch, empty()),
                              summarise([T || #{<<"_source">> := S} = T <- Tasks, key(S) =:= K]))}
                    || K <- Srcs]).

%% ── the archive: usage of tasks removed by expiry ────────────────────────────
%% archive(Tasks) -> how many were added. The tasks about to be removed: their
%% usage goes into the archive, and their ids into "pending" until
%% archived_removed/0 says their records are gone. A task already pending
%% (a run interrupted between archiving and removing) is not counted again.
archive(Old) ->
    A = read_archive(),
    Pending = maps:get(<<"pending">>, A, []),
    New = [T || #{<<"id">> := Id} = T <- Old, not lists:member(Id, Pending)],
    By0 = maps:get(<<"by_source">>, A, #{}),
    By = lists:foldl(fun(#{<<"_source">> := S} = T, Acc) ->
                             K = key(S),
                             Acc#{K => merge(maps:get(K, Acc, empty()), summarise([T]))};
                        (_, Acc) -> Acc
                     end, By0, New),
    write_archive(A#{<<"by_source">> => By,
                     <<"pending">> => lists:usort(Pending ++ [Id || #{<<"id">> := Id} <- Old])}),
    length(New).

%% archived_removed() -> ok: the pending tasks' records are removed.
archived_removed() ->
    A = read_archive(),
    case maps:get(<<"pending">>, A, []) of
        [] -> ok;
        _ -> write_archive(A#{<<"pending">> => []})
    end.

archive_file() -> filename:join(fed_tasks_store:dir("usage"), "archive.json").

read_archive() ->
    case file:read_file(archive_file()) of
        {ok, B} -> try jiffy:decode(B, [return_maps]) catch _:_ -> #{} end;
        _ -> #{}
    end.

write_archive(A) ->
    F = archive_file(),
    ok = file:write_file(F ++ ".tmp", jiffy:encode(A, [force_utf8, pretty])),
    ok = file:rename(F ++ ".tmp", F).

empty() ->
    #{<<"tasks">> => 0, <<"by_state">> => #{}, <<"charged_tasks">> => 0,
      <<"charged">> => maps:from_list([{K, 0} || K <- ?SUMMED]), <<"ran_on_peers">> => #{}}.

%% merge(A, B): two summaries added up.
merge(A, B) ->
    Add = fun(X, Y) -> maps:fold(fun(K, V, Acc) -> maps:update_with(K, fun(W) -> round1(W + V) end, V, Acc) end, X, Y) end,
    #{<<"tasks">> => maps:get(<<"tasks">>, A, 0) + maps:get(<<"tasks">>, B, 0),
      <<"by_state">> => Add(maps:get(<<"by_state">>, A, #{}), maps:get(<<"by_state">>, B, #{})),
      <<"charged_tasks">> => maps:get(<<"charged_tasks">>, A, 0) + maps:get(<<"charged_tasks">>, B, 0),
      <<"charged">> => Add(maps:get(<<"charged">>, A, #{}), maps:get(<<"charged">>, B, #{})),
      <<"ran_on_peers">> => Add(maps:get(<<"ran_on_peers">>, A, #{}), maps:get(<<"ran_on_peers">>, B, #{}))}.

key(#{<<"kind">> := <<"local">>, <<"app">> := A}) -> <<"local:", A/binary>>;
key(#{<<"kind">> := <<"peer">>, <<"member">> := M}) -> <<"peer:", M/binary>>.

summarise(Tasks) ->
    ByState = lists:foldl(fun(#{<<"state">> := S}, Acc) -> maps:update_with(S, fun(N) -> N + 1 end, 1, Acc) end,
                          #{}, Tasks),
    Charged = [U || #{<<"usage">> := #{<<"charged">> := true} = U} <- Tasks],
    Sums = maps:from_list([{K, round1(lists:sum([num(maps:get(K, U, 0)) || U <- Charged]))} || K <- ?SUMMED]),
    OnPeers = lists:foldl(fun(#{<<"usage">> := #{<<"ran_on">> := P}}, Acc) -> maps:update_with(P, fun(N) -> N + 1 end, 1, Acc);
                             (_, Acc) -> Acc end, #{}, Tasks),
    #{<<"tasks">> => length(Tasks), <<"by_state">> => ByState,
      <<"charged_tasks">> => length(Charged), <<"charged">> => Sums, <<"ran_on_peers">> => OnPeers}.

num(N) when is_number(N) -> N;
num(_) -> 0.

round1(N) when is_integer(N) -> N;
round1(F) -> round(F * 10) / 10.
