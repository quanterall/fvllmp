%%% fed_tasks_local — the applications on this node and their tokens.
%%%
%%% The owner creates an application (dashboard, or the owner API) and gets
%%% its token once; only the token's SHA-256 is kept, in
%%% <state_dir>/local-apps.json. The application then calls the runner on
%%% 127.0.0.1:18100 with Authorization: Bearer <token>. What it may do is the
%%% policy's "local" entry under the same name.
-module(fed_tasks_local).

-export([create/1, remove/1, list/0, verify/1, rotate/1]).

file() -> filename:join(fed_tasks_store:dir("."), "local-apps.json").

read() ->
    case file:read_file(file()) of
        {ok, B} -> try jiffy:decode(B, [return_maps]) catch _:_ -> #{} end;
        _ -> #{}
    end.

write(M) ->
    Tmp = file() ++ ".tmp",
    ok = file:write_file(Tmp, jiffy:encode(M)),
    ok = file:change_mode(Tmp, 8#600),
    ok = file:rename(Tmp, file()).

%% create(App) -> {ok, Token} | {error, exists | bad_name}
create(App) ->
    M = read(),
    case {re:run(App, <<"^[a-z0-9][a-z0-9._-]{0,63}$">>) =/= nomatch, maps:is_key(App, M)} of
        {false, _} -> {error, bad_name};
        {_, true} -> {error, exists};
        _ -> rotate(App)
    end.

%% rotate(App) -> {ok, Token}: a new token; the old one stops working.
rotate(App) ->
    Token = binary:encode_hex(crypto:strong_rand_bytes(32), lowercase),
    M = read(),
    write(M#{App => #{<<"token_sha256">> => sha(Token), <<"created">> => fed_tasks_store:now()}}),
    {ok, Token}.

remove(App) ->
    write(maps:remove(App, read())),
    ok.

list() ->
    [#{<<"app">> => A, <<"created">> => maps:get(<<"created">>, V, null)} || {A, V} <- maps:to_list(read())].

verify(Token) ->
    S = sha(Token),
    case [A || {A, #{<<"token_sha256">> := H}} <- maps:to_list(read()), crypto:hash_equals(H, S)] of
        [App] -> {ok, App};
        _ -> error
    end.

sha(T) -> binary:encode_hex(crypto:hash(sha256, T), lowercase).
