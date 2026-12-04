%% stack_dashboard_eagent.erl — eagent's card: a summary of its Prometheus
%% metrics (GET <EAGENT_URL>/metrics with EAGENT_METRICS_TOKEN, a token
%% that opens that path only). Only the figures below reach the browser.
-module(stack_dashboard_eagent).

-export([summary/0, parse/1]).

-spec summary() -> map().
summary() ->
    Url = os:getenv("EAGENT_URL", "http://eagent:8080") ++ "/metrics",
    Headers = case os:getenv("EAGENT_METRICS_TOKEN", "") of
        "" -> [];
        T  -> [{"authorization", "Bearer " ++ T}]
    end,
    case httpc:request(get, {Url, Headers}, [{timeout, 5000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} -> figures(parse(Body));
        {ok, {{_, Code, _}, _, _}}   -> #{<<"up">> => false, <<"error">> => <<"HTTP ", (integer_to_binary(Code))/binary>>};
        {error, R}                   -> #{<<"up">> => false, <<"error">> => iolist_to_binary(io_lib:format("~0p", [R]))}
    end.

%% [{Name, #{Label => Value}, Number}] from the text format
-spec parse(binary()) -> [{binary(), map(), number()}].
parse(Body) ->
    [S || Line <- binary:split(Body, <<"\n">>, [global, trim_all]),
          binary:first(Line) =/= $#, S <- [sample(Line)], S =/= skip].

sample(Line) ->
    case re:run(Line, "^([a-zA-Z_:][a-zA-Z0-9_:]*)(\\{(.*)\\})? ([^ ]+)$", [{capture, all, binary}]) of
        {match, [_, Name, _, Labels, Val]} -> {Name, labels(Labels), num(Val)};
        {match, [_, Name, Val]}            -> {Name, #{}, num(Val)};
        _ -> skip
    end.

labels(<<>>) -> #{};
labels(B) ->
    {match, Ps} = re:run(B, "([a-zA-Z_]+)=\"((?:[^\"\\\\]|\\\\.)*)\"", [global, {capture, [1, 2], binary}]),
    maps:from_list([{K, V} || [K, V] <- Ps]).

num(B) ->
    try binary_to_integer(B) catch _:_ ->
        try binary_to_float(B) catch _:_ -> 0 end
    end.

figures(Samples) ->
    Sum = fun(Name, Match) ->
              lists:sum([V || {N, L, V} <- Samples, N =:= Name, maps:with(maps:keys(Match), L) =:= Match])
          end,
    Fast = Sum(<<"eagent_runs_total">>, #{<<"path">> => <<"fast">>}),
    Deep = Sum(<<"eagent_runs_total">>, #{<<"path">> => <<"deep">>}),
    ModelCount = Sum(<<"eagent_model_call_duration_seconds_count">>, #{}),
    ModelSum = Sum(<<"eagent_model_call_duration_seconds_sum">>, #{}),
    #{<<"up">> => true,
      <<"instances">> => Sum(<<"eagent_instances">>, #{}),
      <<"alerts_open">> => Sum(<<"eagent_alerts_open">>, #{}),
      <<"approvals_pending">> => Sum(<<"eagent_approvals_pending">>, #{}),
      <<"runs">> => Fast + Deep,
      <<"local_share">> => case Fast + Deep of 0 -> null; N -> round(100 * Fast / N) end,
      <<"run_errors">> => Sum(<<"eagent_run_errors_total">>, #{}),
      <<"model_calls">> => Sum(<<"eagent_model_calls_total">>, #{}),
      <<"model_errors">> => Sum(<<"eagent_model_calls_total">>, #{<<"result">> => <<"error">>}),
      <<"model_avg_s">> => case ModelCount of 0 -> null; _ -> round(10 * ModelSum / ModelCount) / 10 end,
      <<"procedures_committed">> => Sum(<<"eagent_procedures">>, #{<<"status">> => <<"committed">>})
                                  + Sum(<<"eagent_procedures">>, #{<<"status">> => <<"mature">>}),
      <<"memory_mb">> => round(Sum(<<"eagent_beam_memory_bytes">>, #{<<"kind">> => <<"total">>}) / 1048576),
      <<"uptime_s">> => Sum(<<"eagent_uptime_seconds">>, #{})}.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

%% eagent's card: the Prometheus text from eagent's /metrics, parsed
parse_test() ->
    Text = <<"# HELP eagent_runs_total x\n# TYPE eagent_runs_total counter\n"
             "eagent_runs_total{instance=\"tu-a\",path=\"fast\"} 3\n"
             "eagent_runs_total{instance=\"a\\\"b\",path=\"deep\"} 1\n"
             "eagent_model_call_duration_seconds_sum 50.5\n"
             "eagent_model_call_duration_seconds_count 2\n"
             "eagent_instances 18\n">>,
    S = parse(Text),
    ?assertEqual(5, length(S)),
    ?assert(lists:member({<<"eagent_runs_total">>, #{<<"instance">> => <<"tu-a">>, <<"path">> => <<"fast">>}, 3}, S)),
    ?assert(lists:member({<<"eagent_model_call_duration_seconds_sum">>, #{}, 50.5}, S)).
-endif.
