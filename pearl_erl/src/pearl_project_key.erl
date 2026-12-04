%%% pearl_project_key — derives the SAME project_key vllm_proxy itself
%%% would derive for a given request.
%%%
%%% WHY THIS EXISTS AS ITS OWN MODULE:
%%%
%%% pearl must agree with vllm_proxy on project_key, or a project routed
%%% through pearl lands in a DIFFERENT TrajRAG session than the same
%%% project hitting vllm_proxy directly — silently defeating session
%%% continuity. This is a byte-for-byte port of
%%% vllm_proxy_otp/src/vllm_preprocess.erl's project_key/1 and its
%%% helpers (extract_working_directory/1, extract_project_root/1,
%%% hash_key/1, system_text/1, first_user_text/1) — kept in its own
%%% module specifically so it's trivial to diff against that source of
%%% truth if it's ever changed there. If vllm_proxy's derivation logic
%%% changes, THIS MODULE MUST CHANGE TO MATCH — there is no way to
%%% enforce that automatically across two separate OTP applications, so
%%% treat any edit to vllm_preprocess:project_key/1 (and friends) as
%%% requiring a matching edit here.
%%%
%%% Original bug this replaces: pearl_http's previous derive_project_key/1
%%% (1) looked for a role="system" message inside "messages" — but
%%% Anthropic's actual Messages API convention (what vllm_proxy expects)
%%% puts the system prompt in a TOP-LEVEL "system" field, not a message
%%% role; (2) had no path-heuristic fallback at all, only a raw hash of
%%% the first 4000 bytes; and (3) even that hash fallback used a
%%% different format (full 64-hex-char sha256) than vllm_proxy's actual
%%% fallback ("proj_" + first 8 bytes, hex). All three meant pearl-routed
%%% traffic almost never matched vllm_proxy's own derivation for the same
%%% project.
-module(pearl_project_key).

-export([derive/1, cwd/1, raw_cwd/1, with_cwd/2, assign/2]).

%% derive(RequestMap) -> binary()
%%   Mirrors vllm_preprocess:project_key/1 exactly. RequestMap is the
%%   original agent request, decoded from JSON, BEFORE pearl adds/strips
%%   any of its own fields (model, _stateless, _memory_preaugmented) —
%%   none of those exist on the request as the agent sent it, so calling
%%   this as early as possible in the request lifecycle is both correct
%%   and simplest.
derive(RequestMap) when is_map(RequestMap) ->
    case cwd(RequestMap) of
        {ok, Path} ->
            hash_key(<<"cwd:", Path/binary>>);
        none ->
            SystemText = request_system_text(RequestMap),
            Sample = binary:part(SystemText, 0, min(4000, byte_size(SystemText))),
            hash_key(Sample)
    end.

%% cwd(RequestMap) -> {ok, Path} | none
%%   The path derive/1 hashes into the key (the cwd line, else a /home/u/p
%%   path in the prompt), or none when the key is a hash of the prompt text
%%   itself. pearl_auth matches a token's projects against it.
%%
%%   A path under one of the configured project_roots stands for that root,
%%   so a team whose agents work in git worktrees (<root>/.worktrees/<name>)
%%   or subdirectories shares one project: one memory, one code index, one
%%   token scope. vllm_proxy derives its own key from the raw path, so its
%%   scheduler and sessions still tell the worktrees apart.
cwd(RequestMap) when is_map(RequestMap) ->
    case raw_cwd(RequestMap) of
        {ok, Cwd} -> {ok, project_root(Cwd, pearl_config:get(project_roots, []))};
        none      -> none
    end.

%% assign(RequestMap, OwnProject) -> RequestMap
%%   OwnProject is pearl_auth:own_project/1 of the request's token. A token
%%   scoped to exactly one project makes the request that project's unless
%%   the request names a project itself with a Working directory / cwd line
%%   (that one is authorized as it stands). A project cwd/1 only GUESSED
%%   from a /home/<user>/<dir> path in the text does not count: Hermes'
%%   context compression sends the whole conversation, the first such path
%%   in it was ~/.hermes, and pearl refused the summary with a 403
%%   (2026-10-10).
assign(RequestMap, {ok, Path}) ->
    case extract_working_directory(request_system_text(RequestMap)) of
        {ok, _Named} -> RequestMap;
        none         -> with_cwd(RequestMap, Path)
    end;
assign(RequestMap, none) ->
    RequestMap.

%% with_cwd(RequestMap, Path) -> RequestMap naming Path as its project
%%   Adds "Working directory: Path" where cwd/1 (and vllm_proxy, which reads
%%   the same way) looks first: the top-level system of a /v1/messages
%%   request, else the last system message, else a new system message.
with_cwd(RequestMap, Path) ->
    Line = <<"Working directory: ", Path/binary>>,
    case maps:find(<<"system">>, RequestMap) of
        {ok, System} ->
            RequestMap#{<<"system">> => prepend_line(Line, System)};
        error ->
            Messages = maps:get(<<"messages">>, RequestMap, []),
            RequestMap#{<<"messages">> => with_system_line(Line, Messages)}
    end.

with_system_line(Line, Messages) when is_list(Messages) ->
    case lists:reverse([I || {I, M} <- lists:zip(lists:seq(1, length(Messages)), Messages),
                             is_map(M), maps:get(<<"role">>, M, undefined) =:= <<"system">>]) of
        [Last | _] ->
            M = lists:nth(Last, Messages),
            Updated = M#{<<"content">> => prepend_line(Line, maps:get(<<"content">>, M, <<>>))},
            lists:sublist(Messages, Last - 1) ++ [Updated] ++ lists:nthtail(Last, Messages);
        [] ->
            [#{<<"role">> => <<"system">>, <<"content">> => Line} | Messages]
    end;
with_system_line(Line, _NotAList) ->
    [#{<<"role">> => <<"system">>, <<"content">> => Line}].

prepend_line(Line, Text) when is_binary(Text) ->
    case Text of
        <<>> -> Line;
        _    -> <<Line/binary, "\n", Text/binary>>
    end;
prepend_line(Line, Blocks) when is_list(Blocks) ->
    [#{<<"type">> => <<"text">>, <<"text">> => Line} | Blocks];
prepend_line(Line, _Other) ->
    Line.

raw_cwd(RequestMap) ->
    SystemText = request_system_text(RequestMap),
    case extract_working_directory(SystemText) of
        {ok, Cwd} ->
            {ok, Cwd};
        none ->
            FirstUserText = first_user_text(maps:get(<<"messages">>, RequestMap, [])),
            extract_project_root(<<SystemText/binary, " ", FirstUserText/binary>>)
    end.

%% The root Path is, or is under; Path itself when it is under none.
%% "/p/payroll-old" is not under "/p/payroll": only a "/" continues it.
project_root(Path, [Root0 | Roots]) ->
    Root = iolist_to_binary(Root0),
    Size = byte_size(Root),
    case Path of
        Root                          -> Root;
        <<Root:Size/binary, "/", _/binary>> -> Root;
        _                             -> project_root(Path, Roots)
    end;
project_root(Path, []) ->
    Path.

%% ── Ported verbatim from vllm_preprocess.erl ─────────────────────────────────

system_text(Text) when is_binary(Text) -> Text;
system_text(Blocks) when is_list(Blocks) -> flatten_content(Blocks);
system_text(_) -> <<>>.

%% Anthropic's Messages API carries the system prompt in a top-level
%% "system" field; OpenAI's chat-completions convention carries it as a
%% role="system" entry inside "messages" instead. Clients of the second
%% kind have no top-level "system" at all, so reading only that field
%% yielded <<>> for every such request — every project and session
%% collapsing onto the one key derived from an empty string.
%%
%% The LAST system-role message is the right one, not the first: pearl
%% PREPENDS its own retrieved-memory block as an extra role="system"
%% message before forwarding (pearl_router:build_augmented_request/4),
%% so the agent's own system prompt is the last such entry both here
%% (derived pre-augmentation) and in vllm_proxy's own derivation from
%% the augmented request downstream. Picking the first would make the
%% two disagree on every turn that injected memory context.
request_system_text(RequestMap) ->
    case system_text(maps:get(<<"system">>, RequestMap, <<>>)) of
        <<>> -> last_system_message_text(maps:get(<<"messages">>, RequestMap, []));
        Text -> Text
    end.

last_system_message_text(Messages) when is_list(Messages) ->
    case [M || M <- Messages, is_map(M),
               maps:get(<<"role">>, M, undefined) =:= <<"system">>] of
        []      -> <<>>;
        Systems -> flatten_content(maps:get(<<"content">>, lists:last(Systems), <<>>))
    end;
last_system_message_text(_) -> <<>>.

first_user_text(Messages) when is_list(Messages) ->
    case [M || M <- Messages, is_map(M), maps:get(<<"role">>, M, undefined) =:= <<"user">>] of
        [First | _] ->
            Text = flatten_content(maps:get(<<"content">>, First, <<>>)),
            binary:part(Text, 0, min(2000, byte_size(Text)));
        [] ->
            <<>>
    end;
first_user_text(_) -> <<>>.

%% Simplified relative to vllm_preprocess:flatten_content/1 — that
%% version also handles tool_use/tool_result blocks, which are irrelevant
%% here (project_key only ever looks at system text and the first user
%% message, neither of which realistically contains tool blocks). Text
%% and thinking blocks are the only two shapes worth handling faithfully;
%% anything else contributes nothing, same as upstream.
flatten_content(Content) when is_binary(Content) ->
    Content;
flatten_content(Content) when is_list(Content) ->
    Parts = lists:filtermap(fun flatten_block/1, Content),
    iolist_to_binary(lists:join(<<"\n">>, Parts));
flatten_content(_Content) ->
    <<>>.

flatten_block(#{<<"type">> := <<"text">>, <<"text">> := T}) -> {true, T};
flatten_block(#{<<"type">> := <<"thinking">>}) -> false;
flatten_block(_) -> false.

extract_working_directory(SystemText) ->
    Patterns = [
        "(?i)working directory:?\\*{0,2}[ \\t]*([^\\r\\n]+)",
        "(?i)current working directory:?\\*{0,2}[ \\t]*([^\\r\\n]+)",
        "(?i)cwd:?\\*{0,2}[ \\t]*([^\\r\\n]+)"
    ],
    find_first_match(Patterns, SystemText).

extract_project_root(Text) ->
    case re:run(Text, "/home/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)",
                [{capture, [1, 2], binary}]) of
        {match, [User0, Project0]} ->
            User = trim_trailing_punct(User0),
            Project = trim_trailing_punct(Project0),
            {ok, <<"/home/", User/binary, "/", Project/binary>>};
        nomatch ->
            none
    end.

trim_trailing_punct(Bin) ->
    re:replace(Bin, "[.,;:!?)\\]}>]+$", <<>>, [{return, binary}]).

find_first_match([], _Text) ->
    none;
find_first_match([Pattern | Rest], Text) ->
    case re:run(Text, Pattern, [{capture, all_but_first, binary}]) of
        {match, [Cwd]} -> {ok, trim_ws(Cwd)};
        nomatch -> find_first_match(Rest, Text)
    end.

trim_ws(Bin) ->
    re:replace(Bin, "^\\s+|\\s+$", <<>>, [global, {return, binary}]).

hash_key(Sample) ->
    Hash = crypto:hash(sha256, Sample),
    <<"proj_", (binary:encode_hex(binary:part(Hash, 0, 8)))/binary>>.
