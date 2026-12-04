%%% pearl_auth — who may call pearl.
%%%
%%% A client sends its token as "Authorization: Bearer <token>" (OpenAI
%%% SDKs) or "x-api-key: <token>" (Anthropic SDKs). The token file
%%% (auth_file, /app/auth/tokens.config) holds only SHA-256 hashes, so it
%%% gives away nothing a client could use. maintenance/pearl_token.sh adds
%%% and revokes entries, one per line:
%%%
%%%   {mode, warn}.
%%%   {token, #{name => <<"shop">>, sha256 => <<"...">>,
%%%             projects => [<<"/home/alice/shop">>]}}.
%%%   {token, #{name => <<"fvllmp-admin">>, sha256 => <<"...">>,
%%%             projects => any, admin => true}}.
%%%
%%% `projects` lists the cwd paths a token may send, matched exactly
%%% against the path pearl hashes into the project key
%%% (pearl_project_key:cwd/1). A token limited to its own project cannot
%%% reach another project's memory, or borrow its limits, by sending another
%%% cwd line; not a sub-path either, which would be a different project key
%%% that is not on the isolated list.
%%%
%%% An entry {children_of, <<"/root">>} in `projects` admits every direct
%%% child /root/<name> (name: letters, digits, . _ -, not starting with a
%%% dot), each its own project key, and not /root itself or anything
%%% deeper. It is for a service hosting many agents that each need their
%%% own memory, e.g. eagent's instances under /home/fvllmp/eagent/instances,
%%% so a new agent needs no new token:
%%%
%%%   {token, #{name => <<"eagent">>, sha256 => <<"...">>,
%%%             projects => [{children_of, <<"/home/fvllmp/eagent/instances">>}]}}.
%%%
%%% memory => false makes a token route-only: its requests are classified
%%% and forwarded as usual, but pearl neither injects memory into them nor
%%% writes their turns to memory (pearl_router, via route_only/0). For a
%%% client that keeps its own memory and sends its own context, e.g. eagent.
%%%
%%% Modes:
%%%   off     — nothing is checked.
%%%   warn    — requests without a valid token are still served, but logged
%%%             and counted (auth_anonymous / auth_unknown_token in /stats,
%%%             `client` in /routing/recent), so clients can move to tokens
%%%             without an outage. An unknown token counts as none: SDKs
%%%             send a placeholder key when none is configured.
%%%   enforce — no token or an unknown one: 401.
%%% In warn and enforce, a valid token sent for a cwd outside its projects
%%% gets 403. /stats, /routing/recent and /admin/* are `admin` requests;
%%% enforce needs an admin token for them (/routing/recent shows every
%%% project's prompts). /health needs nothing.
%%%
%%% A file that is missing or does not parse at startup fails closed
%%% (enforce, no tokens); a bad file on reload keeps the tokens loaded
%%% before.
-module(pearl_auth).

-export([load/0, mode/0, identify/1, precheck/2, authorize/4, client/0, own_project/1,
         route_only/0]).

-ifdef(TEST).
-export([parse/3, decide/4]).
-endif.

-define(KEY, ?MODULE).

load() ->
    File = pearl_config:get(auth_file, "/app/auth/tokens.config"),
    case read(File) of
        {ok, Mode, Tokens} ->
            persistent_term:put(?KEY, #{mode => Mode, tokens => Tokens}),
            logger:notice("pearl_auth: mode ~p, ~p token(s) from ~s",
                          [Mode, maps:size(Tokens), File]),
            ok;
        {error, Reason} ->
            case persistent_term:get(?KEY, undefined) of
                undefined ->
                    persistent_term:put(?KEY, #{mode => enforce, tokens => #{}}),
                    logger:error("pearl_auth: cannot load ~s (~p): refusing every "
                                 "request except /health until it is fixed", [File, Reason]);
                _Loaded ->
                    logger:error("pearl_auth: cannot load ~s (~p): keeping the tokens "
                                 "loaded before", [File, Reason])
            end,
            {error, Reason}
    end.

mode() ->
    maps:get(mode, state()).

%% identify(Req) -> {token, Spec} | anonymous | unknown
identify(Req) ->
    case presented(Req) of
        none ->
            anonymous;
        Token ->
            Hash = string:lowercase(binary:encode_hex(crypto:hash(sha256, Token))),
            case maps:find(Hash, maps:get(tokens, state())) of
                {ok, Spec} -> {token, Spec};
                error      -> unknown
            end
    end.

%% Before a chat request's body is read: under enforce, a request with no
%% valid token is refused without reading (up to 8 MB of) body.
precheck(Req, Identity) ->
    case {mode(), Identity} of
        {enforce, {token, _}} -> ok;
        {enforce, _}          -> authorize(Req, Identity, chat, none);
        _                     -> ok
    end.

%% authorize(Req, Identity, Kind, Cwd) -> {ok, ClientName} | {deny, Status, Message}
%%   Kind: chat | embed | admin | observe. Cwd: pearl_project_key:cwd/1 of a chat request.
%%   Also remembers the client name for this request (client/0).
authorize(Req, Identity, Kind, Cwd) ->
    Mode = mode(),
    Result = decide(Mode, Identity, Kind, Cwd),
    note(Result, Mode, Identity, Req, Cwd),
    case Result of
        {ok, Client} ->
            put(pearl_client, Client),
            put(pearl_route_only, case Identity of
                                      {token, #{memory := false}} -> true;
                                      _ -> false
                                  end);
        _ ->
            ok
    end,
    Result.

%% own_project(Identity) -> {ok, Path} | none
%% The one project a token is scoped to, if it is scoped to exactly one.
%% A request with such a token that names no project is that project's
%% (pearl_http assigns it before authorizing): Hermes' side tasks —
%% context compression, approvals, titles, MCP — carry no cwd line, and
%% with no other way to reach a model under enforce they went to vllm-proxy
%% directly. Every agent goes through pearl, so they must be served here.
own_project({token, #{projects := [Path]}}) when is_binary(Path) -> {ok, Path};
own_project(_) -> none.

%% The client name authorize/4 accepted for the current request.
client() ->
    case get(pearl_client) of
        undefined -> <<"anonymous">>;
        Client    -> Client
    end.

%% True when authorize/4 accepted the current request with a route-only
%% token (memory => false): no memory read or write for it.
route_only() ->
    get(pearl_route_only) =:= true.

%% ── Internal ─────────────────────────────────────────────────────────────────

state() ->
    persistent_term:get(?KEY, #{mode => enforce, tokens => #{}}).

read(File) ->
    case file:consult(File) of
        {ok, Terms}      -> parse(Terms, enforce, #{});
        {error, _} = Err -> Err
    end.

%% A file without a {mode, _} line enforces.
parse([], Mode, Tokens) ->
    {ok, Mode, Tokens};
parse([{mode, M} | Rest], _Mode, Tokens) when M =:= off; M =:= warn; M =:= enforce ->
    parse(Rest, M, Tokens);
parse([{token, #{name := Name, sha256 := Hash, projects := Projects} = Spec} | Rest], Mode, Tokens)
  when is_binary(Name), is_binary(Hash), byte_size(Hash) =:= 64,
       (Projects =:= any orelse is_list(Projects)) ->
    parse(Rest, Mode, Tokens#{string:lowercase(Hash) => Spec});
parse([Bad | _], _Mode, _Tokens) ->
    {error, {bad_entry, Bad}}.

presented(Req) ->
    Bearer = case cowboy_req:header(<<"authorization">>, Req) of
        <<Scheme:7/binary, Rest/binary>> ->
            case string:lowercase(Scheme) of
                <<"bearer ">> -> string:trim(Rest);
                _             -> <<>>
            end;
        _ ->
            <<>>
    end,
    case Bearer of
        <<>> ->
            case cowboy_req:header(<<"x-api-key">>, Req) of
                undefined -> none;
                Key ->
                    case string:trim(Key) of
                        <<>>    -> none;
                        Trimmed -> Trimmed
                    end
            end;
        _ ->
            Bearer
    end.

decide(off, Identity, _Kind, _Cwd) ->
    {ok, name(Identity)};
decide(Mode, {token, Spec} = Identity, admin, _Cwd) ->
    case maps:get(admin, Spec, false) of
        false when Mode =:= enforce -> {deny, 403, <<"this token is not an admin token">>};
        _                           -> {ok, name(Identity)}
    end;
decide(Mode, {token, Spec} = Identity, observe, _Cwd) ->
    %% Reading counters and routing decisions: admin, or a token marked
    %% observe => true (pearl_token.sh add <name> none --observer).
    case maps:get(admin, Spec, false) orelse maps:get(observe, Spec, false) of
        false when Mode =:= enforce -> {deny, 403, <<"this token may not read pearl's statistics">>};
        _                           -> {ok, name(Identity)}
    end;
decide(Mode, {token, Spec} = Identity, embed, _Cwd) ->
    %% Embeddings carry no project and touch no memory: any token that may
    %% chat in some project may embed; observers and tokens with none may not.
    case maps:get(projects, Spec) of
        P when (P =:= any orelse (is_list(P) andalso P =/= [])) -> {ok, name(Identity)};
        _ when Mode =:= enforce -> {deny, 403, <<"this token may not use the models">>};
        _ -> {ok, name(Identity)}
    end;
decide(_Mode, {token, Spec} = Identity, chat, Cwd) ->
    case in_scope(maps:get(projects, Spec), Cwd) of
        true  -> {ok, name(Identity)};
        false -> {deny, 403, <<"this token is not allowed for this project: "
                               "check the cwd line in the system prompt">>}
    end;
decide(warn, Identity, _Kind, _Cwd) ->
    {ok, name(Identity)};
decide(enforce, anonymous, _Kind, _Cwd) ->
    {deny, 401, <<"missing token: send \"Authorization: Bearer <token>\" or \"x-api-key: <token>\"">>};
decide(enforce, unknown, _Kind, _Cwd) ->
    {deny, 401, <<"unknown token">>}.

in_scope(any, _Cwd)            -> true;
in_scope(Projects, {ok, Path}) -> lists:any(fun(P) -> admits(P, Path) end, Projects);
in_scope(_Projects, _NoCwd)    -> false.

admits({children_of, Root}, Path) when is_binary(Root) ->
    Size = byte_size(Root),
    case Path of
        <<Root:Size/binary, "/", Child/binary>> -> child_name(Child);
        _                                       -> false
    end;
admits(Project, Path) ->
    Project =:= Path.

%% One path segment that cannot climb out (no "/", no leading dot).
child_name(Name) ->
    re:run(Name, "^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$", [{capture, none}]) =:= match.

name({token, Spec}) -> maps:get(name, Spec);
name(anonymous)     -> <<"anonymous">>;
name(unknown)       -> <<"unknown-token">>.

%% Counters for /stats, and a log line for everything that is not a clean
%% token match, naming the project so a client still sending no token can
%% be found. The token itself is never logged.
note({ok, _}, _Mode, {token, Spec}, _Req, _Cwd) ->
    pearl_stats:increment(<<"auth_client:", (maps:get(name, Spec))/binary>>);
note({ok, _}, off, _Identity, _Req, _Cwd) ->
    ok;
note({ok, _}, Mode, Identity, Req, Cwd) ->
    pearl_stats:increment(counter(Identity)),
    logger:warning("pearl_auth: ~s request served without a valid token (mode ~p): "
                   "~s ~s, cwd ~s, peer ~s",
                   [name(Identity), Mode, cowboy_req:method(Req), cowboy_req:path(Req),
                    cwd_text(Cwd), peer(Req)]);
note({deny, Status, _Msg}, Mode, Identity, Req, Cwd) ->
    pearl_stats:increment(<<"auth_denied">>),
    logger:notice("pearl_auth: ~p for ~s (mode ~p): ~s ~s, cwd ~s, peer ~s",
                  [Status, name(Identity), Mode, cowboy_req:method(Req),
                   cowboy_req:path(Req), cwd_text(Cwd), peer(Req)]).

counter(anonymous) -> <<"auth_anonymous">>;
counter(unknown)   -> <<"auth_unknown_token">>.

cwd_text({ok, Path}) -> Path;
cwd_text(_)          -> <<"-">>.

peer(Req) ->
    {IP, _Port} = cowboy_req:peer(Req),
    inet:ntoa(IP).
