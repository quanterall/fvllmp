%%% pearl_upstream — a project's requests answered by an external model.
%%%
%%% Every request goes to vllm_proxy, except those whose working directory
%%% (as the request states it, before project_roots collapses it) starts
%%% with a prefix in `project_upstreams`. Those go to that entry's
%%% Anthropic-compatible URL, with the entry's model and API key. pearl stays
%%% in the path, so authorization, tracing and accounting are unchanged;
%%% the agent never holds the external key.
%%%
%%% For example, one team's developer agents, whose cards run in
%%% /home/alice/projects/shop/.worktrees/<card>, answered by Claude, while
%%% their PM in the repository root stays on the local model, as does every
%%% other project.
%%%
%%%   {project_upstreams, [
%%%       #{prefix   => "/home/alice/projects/shop/.worktrees/",
%%%         url      => "https://api.anthropic.com",
%%%         key_file => "/app/auth/anthropic-shop.key",
%%%         model    => "claude-opus-5-5"}
%%%   ]}
-module(pearl_upstream).

-export([capture/1, for/1, request_body/2, conn_opts/1, post/3]).

%% capture(CowboyReq) -> ok
%%   Remember the client's anthropic-beta header for this request's process:
%%   Claude Code sends body fields (context management, …) that the Anthropic
%%   API accepts only under the betas it names. vllm_proxy ignores both.
capture(Req) ->
    put(pearl_client_beta, cowboy_req:header(<<"anthropic-beta">>, Req, undefined)),
    ok.

%% for(RequestMap) -> default | {error, Reason} | Upstream :: map()
for(RequestMap) ->
    case pearl_config:get(project_upstreams, []) of
        [] -> default;
        Ups ->
            case pearl_project_key:raw_cwd(RequestMap) of
                {ok, Cwd} -> match(to_bin(Cwd), Ups);
                none      -> default
            end
    end.

match(_Cwd, []) ->
    default;
match(Cwd, [#{prefix := Prefix} = U | Rest]) ->
    P = to_bin(Prefix),
    case P =/= <<>> andalso binary:longest_common_prefix([Cwd, P]) =:= byte_size(P) of
        true  -> resolve(U);
        false -> match(Cwd, Rest)
    end;
match(Cwd, [_ | Rest]) ->
    match(Cwd, Rest).

resolve(#{url := Url, key_file := KeyFile, model := Model}) ->
    case file:read_file(KeyFile) of
        {ok, Raw} ->
            Key = string:trim(Raw),
            #{scheme := Scheme, host := Host} = U = uri_string:parse(to_list(Url)),
            Tls = Scheme =:= "https",
            Port = maps:get(port, U, case Tls of true -> 443; false -> 80 end),
            Beta = get(pearl_client_beta),
            Headers = [{<<"content-type">>, <<"application/json">>},
                       {<<"x-api-key">>, Key},
                       {<<"anthropic-version">>, <<"2023-06-01">>}]
                      ++ [{<<"anthropic-beta">>, Beta} || is_binary(Beta), Beta =/= <<>>],
            #{host => Host, port => Port, tls => Tls, headers => Headers,
              model => to_bin(Model), path => <<"/v1/messages">>};
        {error, Reason} ->
            logger:error("pearl_upstream: cannot read ~s: ~p", [KeyFile, Reason]),
            {error, {upstream_key_unreadable, Reason}}
    end;
resolve(_) ->
    {error, upstream_misconfigured}.

%% request_body(RequestMap, Upstream) -> iodata()
%%   The request as the external API takes it: its model, and none of pearl's
%%   or vllm_proxy's own fields (they start with "_").
request_body(RequestMap, #{model := Model}) ->
    Clean = maps:filter(fun(K, _) -> not (is_binary(K) andalso binary:first(K) =:= $_) end, RequestMap),
    jiffy:encode(Clean#{<<"model">> => Model}, [force_utf8]).

%% conn_opts(Upstream) -> gun:opts()
conn_opts(#{tls := true, host := Host}) ->
    #{connect_timeout => 10000, retry => 0, transport => tls, protocols => [http],
      tls_opts => [{verify, verify_peer},
                   {cacerts, public_key:cacerts_get()},
                   {server_name_indication, Host},
                   {customize_hostname_check,
                    [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}]};
conn_opts(_) ->
    #{connect_timeout => 10000, retry => 0}.

%% post(Upstream, RequestMap, TimeoutMs) -> {ok, ResponseMap} | {error, Reason}
%%   The buffered (non-streaming) form.
post(#{host := Host, port := Port, path := Path, headers := Headers} = U, RequestMap, TimeoutMs) ->
    case gun:open(Host, Port, conn_opts(U)) of
        {ok, Conn} ->
            try
                case gun:await_up(Conn, 10000) of
                    {ok, _} ->
                        Ref = gun:post(Conn, Path, Headers, request_body(RequestMap, U)),
                        case gun:await(Conn, Ref, TimeoutMs) of
                            {response, fin, Status, _} ->
                                {error, {http_status, Status, <<>>}};
                            {response, nofin, Status, _} ->
                                case gun:await_body(Conn, Ref, TimeoutMs) of
                                    {ok, Body} when Status >= 200, Status < 300 ->
                                        {ok, jiffy:decode(Body, [return_maps])};
                                    {ok, Body} -> {error, {http_status, Status, Body}};
                                    {error, R} -> {error, R}
                                end;
                            {error, R} -> {error, R}
                        end;
                    {error, R} -> {error, {connect_failed, R}}
                end
            after
                gun:close(Conn)
            end;
        {error, R} ->
            {error, {open_failed, R}}
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).

to_list(L) when is_list(L) -> L;
to_list(B) when is_binary(B) -> binary_to_list(B).
