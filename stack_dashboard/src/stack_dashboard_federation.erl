%%% stack_dashboard_federation — the Architecture tab's federation test.
%%%
%%% Sends real requests to this DGX's vllm-proxy at once — Coder requests
%%% (more than the 2 local slots, so the rest should run on the other DGX)
%%% and one vision request (placed on DGX-B) — and reports where each one
%%% ran. Each request carries its own x-fvllmp-trace id; vllm-proxy's
%%% admission event says offloaded_to / placed_on when it left this DGX
%%% (docs/FEDERATION.md), and its absence means it ran here. The /stats
%%% counters before and after are reported too, as a cross-check (other
%%% traffic running at the same time also moves them).
-module(stack_dashboard_federation).

-export([run_test/1]).

-define(LOCK, stack_dashboard_federation_test).
%% Its own httpc profile: the default one keeps 2 connections per host,
%% which would line the test's requests up before vllm-proxy ever saw them.
-define(PROFILE, stack_dashboard_federation).
-define(REQ_TIMEOUT, 180000).
-define(CWD, "/home/fvllmp/federation-test").
-define(COUNTERS, [<<"federated_requests">>, <<"federated_requests_received">>,
                   <<"placed_requests">>, <<"placed_unavailable">>,
                   <<"federation_fallback_to_local">>]).

%% An 8x8 red PNG: small enough to cost nothing, enough to check the image
%% reaches the vision model on the other DGX intact.
-define(RED_PNG, <<"iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAIAAABLbSncAAAAEklEQVR4nGP4z8CAFWEXHbQSACj/P8Fu7N9hAAAAAElFTkSuQmCC">>).

%% run_test(CoderCount) -> {ok, Result} | {error, already_running}
run_test(CoderCount) when is_integer(CoderCount), CoderCount >= 1, CoderCount =< 6 ->
    try register(?LOCK, self()) of
        true ->
            try {ok, run(CoderCount)}
            after unregister(?LOCK)
            end
    catch error:badarg ->
        {error, already_running}
    end.

run(CoderCount) ->
    case inets:start(httpc, [{profile, ?PROFILE}]) of
        {ok, _} -> ok;
        {error, {already_started, _}} -> ok
    end,
    ok = httpc:set_options([{max_sessions, 16}, {max_keep_alive_length, 0}], ?PROFILE),
    Base = application:get_env(stack_dashboard, vllm_proxy_url, "http://vllm-proxy:8002"),
    Before = counters(Base),
    Federation = get_json(Base ++ "/federation"),
    Specs = [{coder, N} || N <- lists:seq(1, CoderCount)] ++ [{vision, 1}],
    Parent = self(),
    T0 = erlang:monotonic_time(millisecond),
    Pids = [spawn_link(fun() -> Parent ! {self(), request(Base, Spec)} end) || Spec <- Specs],
    Results0 = [receive {Pid, R} -> R end || Pid <- Pids],
    %% vllm-proxy posts its trace events asynchronously.
    timer:sleep(500),
    Results = [R#{ran_on => ran_on(maps:get(trace_id, R))} || R <- Results0],
    After = counters(Base),
    #{requests   => [maps:remove(trace_id, R) || R <- Results],
      total_ms   => erlang:monotonic_time(millisecond) - T0,
      counters   => maps:from_list([{K, maps:get(K, After, 0) - maps:get(K, Before, 0)}
                                    || K <- ?COUNTERS]),
      peers      => case Federation of #{<<"peers">> := P} -> P; _ -> [] end,
      enabled    => case Federation of #{<<"enabled">> := E} -> E; _ -> false end}.

request(Base, {Kind, N}) ->
    Id = iolist_to_binary(["fedtest-", integer_to_list(erlang:unique_integer([positive])),
                           "-", atom_to_list(Kind), integer_to_list(N)]),
    %% The cwd line names the project on the Projects page. Not on the
    %% vision request: with a system message Qwen2.5-VL calls this 8x8
    %% image white, which would read as a transport fault.
    {Model, Messages, MaxTokens} = case Kind of
        coder ->
            {<<"Qwen3-Coder-Next">>,
             [#{role => <<"system">>, content => <<"cwd: ", ?CWD>>},
              #{role => <<"user">>,
                content => <<"Write a 120-word paragraph about how rivers shape valleys.">>}],
             200};
        vision ->
            {<<"Qwen2.5-VL-7B-Instruct">>,
             [#{role => <<"user">>,
                content => [#{type => <<"image_url">>,
                              image_url => #{url => <<"data:image/png;base64,", ?RED_PNG/binary>>}},
                            #{type => <<"text">>, text => <<"What color is this image? One word.">>}]}],
             10}
    end,
    Body = jsx:encode(#{model => Model, max_tokens => MaxTokens, temperature => 0,
                        messages => Messages}),
    Headers = [{"x-fvllmp-trace", binary_to_list(Id)}],
    T0 = erlang:monotonic_time(millisecond),
    Reply = httpc:request(post, {Base ++ "/v1/chat/completions", Headers,
                                 "application/json", Body},
                          [{timeout, ?REQ_TIMEOUT}], [{body_format, binary}], ?PROFILE),
    Ms = erlang:monotonic_time(millisecond) - T0,
    Common = #{trace_id => Id, kind => Kind, model => Model, ms => Ms},
    case Reply of
        {ok, {{_, 200, _}, _, RespBody}} ->
            Decoded = try jsx:decode(RespBody, [return_maps]) catch _:_ -> #{} end,
            Common#{status => 200,
                    tokens => completion_tokens(Decoded),
                    answer => clip(answer(Decoded), 60)};
        {ok, {{_, Code, _}, _, RespBody}} ->
            Common#{status => Code, error => clip(RespBody, 160)};
        {error, Reason} ->
            Common#{status => 0, error => clip(iolist_to_binary(io_lib:format("~p", [Reason])), 160)}
    end.

%% Where vllm-proxy says the request ran: a peer's name, or <<"local">>.
ran_on(Id) ->
    case stack_dashboard_traces:get(Id) of
        #{events := Events} ->
            Details = [D || E <- Events, is_map(D = maps:get(<<"detail">>, E, #{}))],
            case [P || D <- Details, P <- [maps:get(<<"placed_on">>, D, undefined),
                                           maps:get(<<"offloaded_to">>, D, undefined)],
                       P =/= undefined] of
                [Peer | _] -> Peer;
                []         -> <<"local">>
            end;
        undefined ->
            <<"unknown">>
    end.

counters(Base) ->
    case get_json(Base ++ "/stats") of
        Stats when is_map(Stats) -> maps:with(?COUNTERS, Stats);
        _ -> #{}
    end.

get_json(Url) ->
    case httpc:request(get, {Url, []}, [{timeout, 5000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} ->
            try jsx:decode(Body, [return_maps]) catch _:_ -> undefined end;
        _ ->
            undefined
    end.

completion_tokens(#{<<"usage">> := #{<<"completion_tokens">> := N}}) -> N;
completion_tokens(_) -> null.

answer(#{<<"choices">> := [#{<<"message">> := #{<<"content">> := C}} | _]}) when is_binary(C) -> C;
answer(_) -> <<>>.

clip(Bin, Max) when is_binary(Bin), byte_size(Bin) > Max ->
    <<(stack_dashboard_utf8:head(Bin, Max))/binary, "...">>;
clip(Bin, _Max) when is_binary(Bin) -> Bin;
clip(Other, Max) -> clip(iolist_to_binary(io_lib:format("~p", [Other])), Max).
