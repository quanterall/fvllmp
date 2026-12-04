%%% vllm_federation_members — who may send this DGX work, each with its own
%%% token (sharing between owners, step 2; docs/FEDERATION.md).
%%%
%%% Why: until now every peer presented this DGX's single FEDERATION_TOKEN.
%%% With more than one other owner that means one secret held by all, no
%%% way to remove one member without changing it for everyone, and no way
%%% to know who is calling (the ledger's x-proxy-from is only a claim).
%%%
%%% Each member gets a token of its own for calling this DGX; only its
%%% SHA-256 is kept, one line per member in federation_members_file
%%% (default /app/federation/members.config, gitignored, written by
%%% maintenance/federation.sh member add|remove):
%%%
%%%   {member, #{name => <<"dgx-b">>, token_sha256 => <<"<64 hex>">>}}.
%%%
%%% authenticate(Token) -> {ok, Name} | error. Loaded at start and on
%%% reload/0 (POST /admin/reload), so adding or removing a member needs no
%%% restart. A file that cannot be read keeps the members already loaded.
-module(vllm_federation_members).

-export([reload/0, authenticate/1, names/0, parse/1]).

-define(KEY, {?MODULE, members}).

%% reload() -> {ok, N} | {error, Reason}
reload() ->
    File = vllm_config:get(federation_members_file, "/app/federation/members.config"),
    case file:consult(File) of
        {ok, Terms} ->
            Members = parse(Terms),
            persistent_term:put(?KEY, Members),
            logger:notice("vllm_federation_members: ~p member(s) from ~s", [length(Members), File]),
            {ok, length(Members)};
        {error, enoent} ->
            persistent_term:put(?KEY, []),
            {ok, 0};
        {error, Reason} ->
            logger:error("vllm_federation_members: cannot read ~s (~p); keeping the members loaded before",
                         [File, Reason]),
            {error, Reason}
    end.

%% parse(Terms) -> [{Name, Sha256Bin}]: the well-formed member lines, the rest ignored.
parse(Terms) ->
    lists:filtermap(
        fun({member, #{name := Name, token_sha256 := Hex}}) when is_binary(Name), Name =/= <<>>,
                                                                 is_binary(Hex), byte_size(Hex) =:= 64 ->
                try {true, {Name, binary:decode_hex(Hex)}}
                catch _:_ -> false
                end;
           (_) -> false
        end, Terms).

%% authenticate(Token) -> {ok, Name} | error. Every member's hash is compared
%% (constant time), so how long it takes says nothing about which matched.
authenticate(Token) when is_binary(Token), Token =/= <<>> ->
    Hash = crypto:hash(sha256, Token),
    lists:foldl(fun({Name, H}, Acc) ->
                        case crypto:hash_equals(H, Hash) of
                            true -> {ok, Name};
                            false -> Acc
                        end
                end, error, members());
authenticate(_) ->
    error.

names() ->
    [N || {N, _} <- members()].

members() ->
    persistent_term:get(?KEY, []).
