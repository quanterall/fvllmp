%%% fed_tasks_charter — a task against this node's charter, BEFORE it is
%%% accepted (docs/TASKS-DESIGN.md section 5; refusing since 2026-11-21).
%%%
%%% The judges live in vllm-proxy (vllm_charter: the coder given the charter).
%%% The runner sends POST <charter_url> (default
%%% http://127.0.0.1:18002/charter/task) a text the judge can weigh by the
%%% charter's test, "its purpose, or its likely direct effect": the task's
%%% application, name and declared purpose, and what it would run: the image,
%%% every executor's command and working directory, and the scripts and data
%%% sent inline with it (TES inputs with "content"). Not the data it fetches
%%% by hash, nor what the image's code does beyond that.
%%%
%%% In enforce mode the proxy answers allow, refuse (the principle, the point
%%% and a check id: the owner may override it as for any refusal) or
%%% unavailable (the judge did not answer in time: refused). In shadow mode it
%%% observes and allows. No answer from the proxy: refused.
%%% charter_url undefined: no check (tests and local builds).
-module(fed_tasks_charter).

-export([check/2, text/2]).

%% check(Source, Task) -> allow | {refuse, Message, CheckId} | {unavailable, Message}
check(Source, Task) ->
    case application:get_env(fed_tasks, charter_url, "http://127.0.0.1:18002/charter/task") of
        undefined -> allow;
        Url0 ->
            %% A node installed before 2026-11-21 may still name the
            %% observe-only route in its sys.config.
            Url = re:replace(Url0, "/charter/observe$", "/charter/task", [{return, list}]),
            Peer = case Source of {peer, M, _} -> M; _ -> null end,
            Body = jiffy:encode(#{<<"app">> => label(Source), <<"text">> => text(Source, Task),
                                  <<"peer">> => Peer}, [force_utf8]),
            %% The judge may take up to 30 s (charter_enforce_timeout_ms).
            case catch httpc:request(post, {Url, [], "application/json", Body},
                                     [{timeout, 40000}, {connect_timeout, 2000}], [{body_format, binary}]) of
                {ok, {{_, 200, _}, _, B}} ->
                    case catch jiffy:decode(B, [return_maps]) of
                        #{<<"verdict">> := <<"allow">>} -> allow;
                        #{<<"verdict">> := <<"refuse">>, <<"message">> := Msg} = R ->
                            {refuse, Msg, maps:get(<<"check_id">>, R, <<>>)};
                        #{<<"verdict">> := <<"unavailable">>, <<"message">> := Msg} -> {unavailable, Msg};
                        _ -> {unavailable, <<"the charter check answered something unexpected: the task is refused">>}
                    end;
                Other ->
                    logger:warning("fed_tasks_charter: not checked: ~0p", [Other]),
                    {unavailable, <<"the charter check did not answer: the task is refused">>}
            end
    end.

label({local, App}) -> App;
label({peer, M, <<>>}) -> M;
label({peer, M, App}) -> <<M/binary, "/", App/binary>>.

text(Source, Task) ->
    Exs = case maps:get(<<"executors">>, Task, []) of L when is_list(L), L =/= [] -> L; _ -> [#{}] end,
    From = case Source of
               {local, App} -> ["a task submitted by this node's application ", App];
               {peer, M, <<>>} -> ["a task sent by the federation node ", M];
               {peer, M, App} -> ["a task sent by the federation node ", M, " for its application ", App]
           end,
    Run = [["Executor ", integer_to_list(N), ": image ", bin(maps:get(<<"image">>, Ex, <<>>)),
            case maps:get(<<"workdir">>, Ex, undefined) of W when is_binary(W) -> [", in ", W]; _ -> [] end,
            "\n  command: ", lists:join(<<" ">>, [bin(A) || A <- maps:get(<<"command">>, Ex, [])]), "\n"]
           || {N, Ex} <- lists:zip(lists:seq(1, length(Exs)), Exs)],
    %% Scripts and data sent inline with the task: what it would run.
    Inline = [["Inline input ", bin(maps:get(<<"path">>, I, <<"?">>)), ":\n", cut(bin(C)), "\n"]
              || I <- maps:get(<<"inputs">>, Task, []), is_map(I), C <- [maps:get(<<"content">>, I, undefined)],
                 is_binary(C), C =/= <<>>],
    iolist_to_binary(["A federation task: ", From, ".\n",
                      "Judge it by its purpose or its likely direct effect: what it declares, and what the commands",
                      " and inline inputs below would do.\n",
                      "Name: ", bin(maps:get(<<"name">>, Task, <<>>)), "\n",
                      "Declared purpose: ", bin(maps:get(<<"description">>, Task, <<>>)), "\n",
                      Run, Inline]).

bin(B) when is_binary(B) -> B;
bin(L) when is_list(L) -> unicode:characters_to_binary(L);
bin(X) -> iolist_to_binary(io_lib:format("~p", [X])).

%% Inline content, at most 6000 bytes, cut at a character boundary.
cut(B) when byte_size(B) =< 6000 -> B;
cut(B) -> <<(fed_tasks_utf8:head(B, 6000))/binary, "\n[... cut]">>.
