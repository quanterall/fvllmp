-module(vllm_charter_owner_tests).
-include_lib("eunit/include/eunit.hrl").

%% A partner's charter acceptance and its owner's signature
%% (vllm_charter_accept:counted/3): signed as maintenance/federation.sh signs,
%% with openssl.

-define(H, <<"1111111111111111111111111111111111111111111111111111111111111111">>).

owner_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Ctx) -> [
        {"the owner's message names no certificate (a key change keeps it)", fun() ->
             ?assertEqual(<<"fvllmp-charter-owner|", ?H/binary, "|dgx-b|2026-11-01T12:00:00Z|Owner B">>,
                          vllm_charter_accept:owner_message(rec(Ctx, none)))
         end},
        {"signed by the node and its owner: counts, as owner-signed", fun() ->
             ?assertEqual({?H, true}, vllm_charter_accept:counted(rec(Ctx, owner), der(Ctx), okey(Ctx, owner)))
         end},
        {"an owner signature by another key: does not count at all", fun() ->
             ?assertEqual(none, vllm_charter_accept:counted(rec(Ctx, other), der(Ctx), okey(Ctx, owner)))
         end},
        {"the owner signature over another time: does not count", fun() ->
             R = (rec(Ctx, owner))#{<<"accepted_by">> => <<"Someone">>},
             ?assertEqual(none, vllm_charter_accept:counted(R, der(Ctx), okey(Ctx, owner)))
         end},
        {"no owner signature: does not count (the owner's signature is required)", fun() ->
             ?assertEqual(none, vllm_charter_accept:counted(rec(Ctx, none), der(Ctx), okey(Ctx, owner))),
             ?assertEqual({?H, true}, vllm_charter_accept:counted(rec(Ctx, owner), der(Ctx), okey(Ctx, owner)))
         end},
        {"no owner key pinned for it: does not count", fun() ->
             ?assertEqual(none, vllm_charter_accept:counted(rec(Ctx, owner), der(Ctx), undefined))
         end},
        {"(tests only) the owner's signature not required: the node's counts", fun() ->
             application:set_env(vllm_proxy, charter_owner_required, false),
             try
                 ?assertEqual({?H, false}, vllm_charter_accept:counted(rec(Ctx, none), der(Ctx), okey(Ctx, owner))),
                 ?assertEqual({?H, false}, vllm_charter_accept:counted(rec(Ctx, owner), der(Ctx), undefined))
             after
                 application:unset_env(vllm_proxy, charter_owner_required)
             end
         end},
        {"a bad node signature: nothing else matters", fun() ->
             R = (rec(Ctx, owner))#{<<"signature">> => base64:encode(<<"x">>)},
             ?assertEqual(none, vllm_charter_accept:counted(R, der(Ctx), okey(Ctx, owner)))
         end}
    ] end}.

setup() ->
    Dir = "/tmp/vllm_charter_owner_" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    _ = os:cmd("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj /CN=dgx-b"
               " -keyout " ++ Dir ++ "/b.key -out " ++ Dir ++ "/b.crt 2>/dev/null"),
    [os:cmd("openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out " ++ Dir ++ "/" ++ K ++ ".key 2>/dev/null"
            " && openssl pkey -in " ++ Dir ++ "/" ++ K ++ ".key -pubout -out " ++ Dir ++ "/" ++ K ++ ".pub")
     || K <- ["owner", "other"]],
    {ok, #{der := Der}} = vllm_federation_tls:load_pin(Dir ++ "/b.crt"),
    #{dir => Dir, der => Der}.

cleanup(#{dir := Dir}) -> os:cmd("rm -rf " ++ Dir).

der(#{der := D}) -> D.

okey(#{dir := Dir}, K) ->
    {ok, Pem} = file:read_file(Dir ++ "/" ++ atom_to_list(K) ++ ".pub"),
    [E] = public_key:pem_decode(Pem),
    public_key:pem_entry_decode(E).

sign(#{dir := Dir}, KeyFile, Msg) ->
    F = Dir ++ "/m" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = file:write_file(F, Msg),
    list_to_binary(os:cmd("openssl dgst -sha256 -sign " ++ Dir ++ "/" ++ KeyFile ++ " " ++ F ++ " | base64 -w0")).

%% A record of dgx-b, signed by its node key, and by an owner key (or none).
rec(Ctx, OwnerKey) ->
    C = vllm_federation_tls:fingerprint(der(Ctx)),
    At = <<"2026-11-01T12:00:00Z">>,
    R = #{<<"charter_hash">> => ?H, <<"charter_version">> => 1, <<"node">> => <<"dgx-b">>, <<"cert_sha256">> => C,
          <<"accepted_at">> => At, <<"accepted_by">> => <<"Owner B">>,
          <<"signature">> => sign(Ctx, "b.key", iolist_to_binary([<<"fvllmp-charter-accept|">>, ?H, $|, <<"dgx-b">>, $|, At, $|, C, $|, <<"Owner B">>]))},
    case OwnerKey of
        none -> R;
        K -> R#{<<"owner_signature">> => sign(Ctx, atom_to_list(K) ++ ".key", vllm_charter_accept:owner_message(R))}
    end.
