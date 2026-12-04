%%% pearl_trace — request tracing for the stack dashboard's Live Trace page.
%%%
%%% A request is traced when the client sends an x-fvllmp-trace header (the
%%% dashboard's test requests do), or when trace mode is on (POST
%%% /admin/trace; it expires on its own). The trace id lives in the request
%%% process's dictionary for the length of the request, travels to
%%% vllm_proxy and hybrid_memory_proxy as the same header (added by
%%% pearl_http_client and pearl_stream_client), and every step is reported
%%% to the dashboard's collector.
%%%
%%% Reporting is fire-and-forget from a spawned process on its own httpc
%%% profile, so a slow or absent dashboard can never delay or fail a
%%% request. An untraced request pays one process-dictionary lookup per step.
-module(pearl_trace).

-export([begin_request/1, current/0, adopt/2, emit/3, headers/0, gun_headers/0,
         no_persist/0, set_minutes/1, mode/0]).

-define(HEADER, <<"x-fvllmp-trace">>).
-define(NO_PERSIST_HEADER, <<"x-fvllmp-trace-no-persist">>).
-define(MAX_MINUTES, 240).

%% begin_request(Req) -> TraceId | undefined
%% Called once at request entry, in the process that handles the request.
begin_request(Req) ->
    Id = case valid_id(cowboy_req:header(?HEADER, Req)) of
        {ok, Given} -> Given;
        error ->
            case enabled() of
                true  -> new_id();
                false -> undefined
            end
    end,
    adopt(Id, cowboy_req:header(?NO_PERSIST_HEADER, Req) =:= <<"1">>),
    Id.

%% {TraceId, NoPersist} of the current process, for handing to adopt/2 in
%% a process spawned on the request's behalf (pearl_memory_client).
current() ->
    {get(pearl_trace), no_persist()}.

adopt(Id, NoPersist) ->
    put(pearl_trace, Id),
    put(pearl_trace_no_persist, NoPersist),
    ok.

%% true for the dashboard's test requests unless memory writes were allowed.
no_persist() ->
    get(pearl_trace_no_persist) =:= true.

%% emit(Step, Status, Detail) — Status is start | ok | error | skip (as
%% binaries). Detail values must be JSON-encodable: binaries, numbers,
%% booleans, atoms.
emit(Step, Status, Detail) ->
    case get(pearl_trace) of
        undefined ->
            ok;
        Id ->
            Event = #{trace_id  => Id,
                      component => <<"pearl">>,
                      step      => Step,
                      status    => Status,
                      detail    => Detail,
                      ts        => erlang:system_time(millisecond),
                      seq       => erlang:unique_integer([monotonic, positive])},
            Url = pearl_config:get(trace_url, "http://stack-dashboard:8080/api/trace/event"),
            spawn(fun() -> send(Url, Event) end),
            ok
    end.

%% Header for httpc (pearl_http_client) and for gun (pearl_stream_client).
headers() ->
    case get(pearl_trace) of
        undefined -> [];
        Id        -> [{"x-fvllmp-trace", binary_to_list(Id)}]
    end.

gun_headers() ->
    case get(pearl_trace) of
        undefined -> [];
        Id        -> [{?HEADER, Id}]
    end.

%% Trace mode: every request is traced until it expires. 0 turns it off.
set_minutes(Minutes) when is_integer(Minutes), Minutes >= 0 ->
    Until = case Minutes of
        0 -> 0;
        _ -> erlang:system_time(second) + min(Minutes, ?MAX_MINUTES) * 60
    end,
    persistent_term:put({?MODULE, until}, Until),
    mode().

mode() ->
    Left = max(0, persistent_term:get({?MODULE, until}, 0) - erlang:system_time(second)),
    Always = always_on(),
    #{enabled => Always orelse Left > 0, seconds_left => Left, always_on => Always}.

%% ── Internal ──────────────────────────────────────────────────────────────────

enabled() ->
    always_on() orelse persistent_term:get({?MODULE, until}, 0) > erlang:system_time(second).

%% trace_always_on (sys.config): trace mode that does not expire. The
%% development team's monitor (L2) records every agent request, and kept the
%% timed mode alive with pearl's admin token, an L1 key in an L2 process.
%% This is L1's own decision to make instead (2026-10-10).
always_on() ->
    pearl_config:get(trace_always_on, false) =:= true.

new_id() ->
    <<"tr_", (integer_to_binary(rand:uniform(1 bsl 48), 16))/binary>>.

%% Client-supplied ids are kept only if they look like ids.
valid_id(Id) when is_binary(Id), byte_size(Id) > 0, byte_size(Id) =< 64 ->
    case re:run(Id, "^[A-Za-z0-9_-]+$") of
        {match, _} -> {ok, Id};
        nomatch    -> error
    end;
valid_id(_) ->
    error.

send(Url, Event) ->
    try
        _ = inets:start(httpc, [{profile, ?MODULE}]),
        httpc:request(post, {Url, [], "application/json", jiffy:encode(Event, [force_utf8])},
                      [{timeout, 2000}, {connect_timeout, 1000}], [], ?MODULE)
    catch
        _:_ -> ok
    end.
