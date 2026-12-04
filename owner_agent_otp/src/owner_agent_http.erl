%%% owner_agent_http — the owner's dashboard API.
%%%
%%%   GET  /api/state                  the owner, the releases, the last L1 run, the partners
%%%   GET  /api/owner/key              the owner key, ENCRYPTED (the browser decrypts it)
%%%   POST /api/owner/adopt            {name, pem, pub_pem, signature}: a key made in the browser
%%%   POST /api/release/message        {release}: what an endorsement would sign now -> {at, message}
%%%   POST /api/release/endorse        {release, at, signature}
%%%   POST /api/release/serve          {release}
%%%   POST /api/release/collect        {release}: the partners' endorsements
%%%   GET  /api/release/verify?release=...
%%%   GET  /api/join/card              this node's join card, and the fingerprint to read out
%%%   POST /api/join/inspect           {card}: the checks, nothing changed -> what to decide, the message
%%%   POST /api/join/accept            {card, at, typed, signature} -> {reply}: for the partner
%%%   POST /api/join/finish            {reply}
%%%   POST /api/owner/pin-inspect      {name, binding}
%%%   POST /api/owner/pin              {name, binding, at, typed, signature}
%%%   GET  /api/charter                the charter in this checkout: text, hash, accepted here?, chain check
%%%   POST /api/charter/message        {by} -> {at, message}
%%%   POST /api/charter/accept         {by, at, typed, signature}
%%%   POST /api/rotate/message         -> {new_cert_sha256, at, message}: this node's key change
%%%   POST /api/rotate                 {at, signature} -> {statement}: for the partners
%%%   POST /api/rotate/finish-message  -> {at, message}
%%%   POST /api/rotate/finish          {at, signature}: switch to the new key
%%%   POST /api/rotate/inspect         {statement}: a partner's key change
%%%   POST /api/rotate/accept          {statement, at, typed, signature}
%%%   POST /api/rotate/done            {name}: the partner switched
%%%
%%% Every call needs the gate's x-owner-agent-key; every POST also
%%% x-requested-with: fvllmp (a page elsewhere cannot make the browser post).
%%% Signed acts are checked by the scripts against the owner key: a signature
%%% that does not check changes nothing.
-module(owner_agent_http).
-export([init/2, release_ok/1]).

init(Req0, State) ->
    Req = try
              case authorized(Req0) of
                  true -> route(cowboy_req:method(Req0), cowboy_req:path_info(Req0), Req0);
                  false -> reply(403, #{error => <<"the node owner only, through the gate">>}, Req0)
              end
          catch C:R:St ->
              logger:error("owner_agent: ~p:~p ~p", [C, R, St]),
              reply(500, #{error => <<"internal error">>}, Req0)
          end,
    {ok, Req, State}.

authorized(Req) ->
    Got = cowboy_req:header(<<"x-owner-agent-key">>, Req),
    Csrf = cowboy_req:method(Req) =:= <<"GET">>
        orelse cowboy_req:header(<<"x-requested-with">>, Req) =:= <<"fvllmp">>,
    case file:read_file(env(key_file)) of
        {ok, K} ->
            Want = string:trim(K),
            Csrf andalso is_binary(Got) andalso byte_size(Want) >= 32
                andalso byte_size(Got) =:= byte_size(Want) andalso crypto:hash_equals(Got, Want);
        _ -> false
    end.

%% ── routes ──────────────────────────────────────────────────────────────────
route(<<"GET">>, [<<"state">>], Req) ->
    reply(200, state(), Req);
route(<<"GET">>, [<<"owner">>, <<"key">>], Req) ->
    case file:read_file(env(owner_key)) of
        {ok, Pem} -> reply(200, #{pem => Pem}, Req);
        _ -> reply(404, #{error => <<"no owner key yet">>}, Req)
    end;
route(<<"POST">>, [<<"owner">>, <<"adopt">>], Req0) ->
    {#{<<"name">> := Name, <<"pem">> := Pem, <<"pub_pem">> := Pub, <<"signature">> := Sig}, Req} = body(Req0),
    Tmp = tmp_dir(),
    ok = file:write_file(filename:join(Tmp, "owner.pem"), Pem),
    ok = file:write_file(filename:join(Tmp, "owner.pub.pem"), Pub),
    R = run("maintenance/owner.sh", [<<"adopt">>, Name, filename:join(Tmp, "owner.pem"), Sig], []),
    os:cmd("rm -rf " ++ Tmp),
    done(R, Req);
route(<<"POST">>, [<<"release">>, What], Req0) ->
    {B, Req} = body(Req0),
    Rel = maps:get(<<"release">>, B, <<>>),
    case release_ok(Rel) of
        false -> reply(400, #{error => <<"no such release">>}, Req);
        true ->
            Dir = release_dir(Rel),
            case What of
                <<"message">> ->
                    At = now_rfc3339(),
                    case run("maintenance/release.sh", [<<"message">>, Dir], [{"FVLLMP_AT", At}]) of
                        {0, Msg} -> reply(200, #{at => At, message => Msg}, Req);
                        R -> done(R, Req)
                    end;
                <<"endorse">> ->
                    #{<<"at">> := At, <<"signature">> := Sig} = B,
                    done(run("maintenance/release.sh", [<<"endorse">>, Dir],
                             [{"FVLLMP_AT", At}, {"FVLLMP_OWNER_SIGNATURE", Sig}]), Req);
                <<"serve">> ->
                    done(run("maintenance/release.sh", [<<"serve">>, Dir], []), Req);
                <<"collect">> ->
                    done(run("maintenance/release.sh", [<<"collect">>, Dir], []), Req);
                _ -> reply(404, #{error => <<"no such action">>}, Req)
            end
    end;
route(<<"GET">>, [<<"join">>, <<"card">>], Req) ->
    Tmp = tmp_dir(),
    R = run("maintenance/join.sh", [<<"card">>], [{"JOIN_OUT", Tmp}]),
    Out = case {R, filelib:wildcard(filename:join(Tmp, "*.card.json"))} of
              {{0, Log}, [F]} ->
                  Card = json_file(F),
                  Fp = case re:run(Log, <<"(?m)^([0-9a-f]{4}( [0-9a-f]{4}){15})$">>, [{capture, [1], binary}]) of
                           {match, [X]} -> X; _ -> maps:get(<<"cert_sha256">>, Card, null)
                       end,
                  reply(200, #{card => Card, fingerprint => Fp}, Req);
              {Other, _} -> done(Other, Req)
          end,
    os:cmd("rm -rf " ++ Tmp), Out;
route(<<"POST">>, [<<"join">>, What], Req0) when What =:= <<"inspect">>; What =:= <<"accept">>; What =:= <<"finish">> ->
    {B, Req} = body(Req0),
    Tmp = tmp_dir(),
    Out = try
        case What of
            <<"inspect">> ->
                F = put_json(Tmp, "card.json", maps:get(<<"card">>, B)),
                At = now_rfc3339(),
                case run("maintenance/join.sh", [<<"inspect">>, F], [{"FVLLMP_AT", At}]) of
                    {0, Log} -> reply(200, jiffy:decode(last_line(Log), [return_maps]), Req);
                    R -> done(R, Req)
                end;
            <<"accept">> ->
                F = put_json(Tmp, "card.json", maps:get(<<"card">>, B)),
                #{<<"at">> := At, <<"typed">> := Typed, <<"signature">> := Sig} = B,
                case run("maintenance/join.sh", [<<"accept">>, F],
                         [{"FVLLMP_AT", At}, {"FVLLMP_TYPED", Typed}, {"FVLLMP_OWNER_SIGNATURE", Sig}, {"JOIN_OUT", Tmp}]) of
                    {0, Log} ->
                        [Reply] = filelib:wildcard(filename:join(Tmp, "*.reply.json")),
                        reply(200, #{ok => true, reply => json_file(Reply), file => list_to_binary(filename:basename(Reply)),
                                     output => Log}, Req);
                    R -> done(R, Req)
                end;
            <<"finish">> ->
                F = put_json(Tmp, "reply.json", maps:get(<<"reply">>, B)),
                done(run("maintenance/join.sh", [<<"finish">>, F], []), Req)
        end
    after os:cmd("rm -rf " ++ Tmp)
    end,
    Out;
route(<<"POST">>, [<<"owner">>, What], Req0) when What =:= <<"pin-inspect">>; What =:= <<"pin">> ->
    {B, Req} = body(Req0),
    Name = maps:get(<<"name">>, B, <<>>),
    case re:run(Name, <<"^[a-z0-9][a-z0-9-]{1,30}$">>) of
        nomatch -> reply(400, #{error => <<"a node name, please">>}, Req);
        _ ->
            Tmp = tmp_dir(),
            F = put_json(Tmp, "owner.json", maps:get(<<"binding">>, B)),
            Out = case What of
                      <<"pin-inspect">> ->
                          case run("maintenance/owner.sh", [<<"pin-inspect">>, Name, F], [{"FVLLMP_AT", now_rfc3339()}]) of
                              {0, Log} -> reply(200, jiffy:decode(last_line(Log), [return_maps]), Req);
                              R -> done(R, Req)
                          end;
                      <<"pin">> ->
                          #{<<"at">> := At, <<"typed">> := Typed, <<"signature">> := Sig} = B,
                          done(run("maintenance/owner.sh", [<<"pin">>, Name, F],
                                   [{"FVLLMP_AT", At}, {"FVLLMP_TYPED", Typed}, {"FVLLMP_OWNER_SIGNATURE", Sig}]), Req)
                  end,
            os:cmd("rm -rf " ++ Tmp), Out
    end;
route(<<"GET">>, [<<"charter">>], Req) ->
    Repo = env(repo),
    Acc = filename:join(Repo, "vllm_proxy_otp/federation/charter"),
    %% The oldest version of the chain not accepted here (a new node: version
    %% 1 first), as federation.sh charter accept takes it.
    {0, Next} = run("python3", ["maintenance/charter_chain.py", "--next", "docs/charter", Acc], []),
    Src = filename:join(Repo, string:trim(Next)),
    Latest = json_file(filename:join(Repo, "docs/charter/charter.json")),
    {Code, Chain} = run("python3", ["maintenance/charter_chain.py", Src, Acc], []),
    {ok, Text} = file:read_file(filename:join(Src, "CHARTER.md")),
    J = json_file(filename:join(Src, "charter.json")),
    {0, Hash0} = run("python3", ["-c", "import sys; sys.path.insert(0, 'maintenance'); import charter_chain as c; print(c.charter_hash(sys.argv[1]))", Src], []),
    Hash = string:trim(Hash0),
    %% Acceptances made before the owner key: the owner signs them now.
    Unsigned = [#{hash => maps:get(<<"charter_hash">>, R), version => maps:get(<<"charter_version">>, R, null)}
                || F <- filelib:wildcard(filename:join(Acc, "accepted/*.json")),
                   R <- [json_file(F)], is_map(R), not maps:is_key(<<"owner_signature">>, R)],
    reply(200, #{hash => Hash, version => maps:get(<<"version">>, J, null), unsigned => Unsigned,
                 latest_version => maps:get(<<"version">>, Latest, null),
                 accepted => filelib:is_regular(filename:join(Acc, ["accepted/", binary_to_list(Hash), ".json"])),
                 acceptable => Code =:= 0, chain => Chain, text => Text}, Req);
route(<<"POST">>, [<<"charter">>, What], Req0) when What =:= <<"message">>; What =:= <<"accept">> ->
    {B, Req} = body(Req0),
    By = maps:get(<<"by">>, B, <<>>),
    case By of
        <<>> -> reply(400, #{error => <<"the owner's name, please">>}, Req);
        _ when What =:= <<"message">> ->
            At = now_rfc3339(),
            case run("maintenance/federation.sh", [<<"charter">>, <<"accept">>, <<"--by">>, By], [{"CHARTER_MESSAGE", "1"}, {"FVLLMP_AT", At}]) of
                {0, Log} -> reply(200, #{at => At, message => last_line(Log)}, Req);
                R -> done(R, Req)
            end;
        _ ->
            #{<<"at">> := At, <<"typed">> := Typed, <<"signature">> := Sig} = B,
            done(run("maintenance/federation.sh", [<<"charter">>, <<"accept">>, <<"--by">>, By],
                     [{"FVLLMP_AT", At}, {"FVLLMP_TYPED", Typed}, {"FVLLMP_OWNER_SIGNATURE", Sig}]), Req)
    end;
%% ── Step 6: relay (docs/RELAY-DESIGN.md §9.1) ─────────────────────────────
route(<<"GET">>, [<<"relay">>], Req) ->
    case run("python3", ["maintenance/relay_status.py"], []) of
        {0, Out} -> reply(200, jiffy:decode(last_line(Out), [return_maps]), Req);
        R -> done(R, Req)
    end;
route(<<"POST">>, [<<"relay">>, What], Req0) when What =:= <<"message">>; What =:= <<"consent">> ->
    {B, Req} = body(Req0),
    case consent_args(B) of
        error -> reply(400, #{error => <<"send and serve: lists of model names; relay: true or false">>}, Req);
        Args when What =:= <<"message">> ->
            At = now_rfc3339(),
            case run("maintenance/federation.sh", Args, [{"CONSENT_MESSAGE", "1"}, {"FVLLMP_AT", At}]) of
                {0, Log} -> reply(200, #{at => At, message => last_line(Log)}, Req);
                R -> done(R, Req)
            end;
        Args ->
            #{<<"at">> := At, <<"signature">> := Sig} = B,
            done(run("maintenance/federation.sh", Args, [{"FVLLMP_AT", At}, {"FVLLMP_OWNER_SIGNATURE", Sig}]), Req)
    end;
route(<<"POST">>, [<<"relay">>, What], Req0) when What =:= <<"list-message">>; What =:= <<"list">> ->
    {B, Req} = body(Req0),
    case {maps:get(<<"contact">>, B, <<>>), maps:get(<<"region">>, B, <<>>)} of
        {C, R} when is_binary(C), is_binary(R), C =/= <<>>, R =/= <<>> ->
            Args = [<<"relay">>, <<"list">>, <<"--contact">>, C, <<"--region">>, R],
            case What of
                <<"list-message">> ->
                    At = now_rfc3339(),
                    case run("maintenance/federation.sh", Args, [{"CONSENT_MESSAGE", "1"}, {"FVLLMP_AT", At}]) of
                        {0, Log} -> reply(200, #{at => At, message => last_line(Log)}, Req);
                        Rr -> done(Rr, Req)
                    end;
                <<"list">> ->
                    done(run("maintenance/federation.sh", Args, [{"FVLLMP_AT", maps:get(<<"at">>, B, <<>>)},
                                                                {"FVLLMP_OWNER_SIGNATURE", maps:get(<<"signature">>, B, <<>>)}]), Req)
            end;
        _ -> reply(400, #{error => <<"a contact and a region, please">>}, Req)
    end;
route(<<"POST">>, [<<"relay">>, <<"unlist">>], Req0) ->
    {_, Req} = body(Req0),
    done(run("maintenance/federation.sh", [<<"relay">>, <<"unlist">>], []), Req);
route(<<"POST">>, [<<"relay">>, <<"off">>], Req0) ->
    {_, Req} = body(Req0),
    done(run("maintenance/federation.sh", [<<"relay">>, <<"off">>], []), Req);
route(<<"POST">>, [<<"relay">>, <<"share">>], Req0) ->
    {B, Req} = body(Req0),
    case B of
        #{<<"model">> := M, <<"slots">> := N} when is_binary(M), is_integer(N), N >= 0, N =< 64 ->
            done(run("maintenance/federation.sh", [<<"relay">>, <<"share">>, M, integer_to_binary(N)], []), Req);
        _ -> reply(400, #{error => <<"a model and a number of slots, please">>}, Req)
    end;
route(<<"POST">>, [<<"relay">>, What], Req0) when What =:= <<"block">>; What =:= <<"unblock">> ->
    {B, Req} = body(Req0),
    case maps:get(<<"node">>, B, <<>>) of
        N when is_binary(N), N =/= <<>> -> done(run("maintenance/federation.sh", [<<"relay">>, What, N], []), Req);
        _ -> reply(400, #{error => <<"a DGX's name, please">>}, Req)
    end;
%% Messages to and from other nodes (vllm_messages; docs/MESSAGES-DESIGN.md
%% M4), with the owner's local API key (federation.sh message key).
route(<<"GET">>, [<<"messages">>], Req) ->
    messages_api(<<"GET">>, <<"">>, null, Req);
route(<<"POST">>, [<<"messages">>, <<"send">>], Req0) ->
    {ok, B, Req} = cowboy_req:read_body(Req0, #{length => 131072}),
    case catch jiffy:decode(B, [return_maps]) of
        #{<<"to_node">> := N, <<"subject">> := S, <<"body">> := T} = M when is_binary(N), is_binary(S), is_binary(T) ->
            messages_api(<<"POST">>, <<"">>, maps:with([<<"to_node">>, <<"to">>, <<"subject">>, <<"body">>, <<"reply_to">>, <<"task">>], M), Req);
        _ -> reply(400, #{error => <<"to_node, subject and body, please">>}, Req)
    end;
route(<<"POST">>, [<<"messages">>, <<"read">>], Req0) ->
    {ok, B, Req} = cowboy_req:read_body(Req0, #{length => 65536}),
    case catch jiffy:decode(B, [return_maps]) of
        #{<<"ids">> := Ids} when is_list(Ids) -> messages_api(<<"POST">>, <<"/read">>, #{<<"ids">> => Ids}, Req);
        _ -> reply(400, #{error => <<"ids, please">>}, Req)
    end;
route(<<"POST">>, [<<"messages">>, <<"find">>], Req0) ->
    {ok, B, Req} = cowboy_req:read_body(Req0, #{length => 4096}),
    case catch jiffy:decode(B, [return_maps]) of
        #{<<"node">> := N} when is_binary(N) -> messages_api(<<"GET">>, <<"/find?node=", (uri(N))/binary>>, null, Req);
        #{<<"owner">> := O} when is_binary(O) -> messages_api(<<"GET">>, <<"/find?owner=", (uri(O))/binary>>, null, Req);
        _ -> reply(400, #{error => <<"node or owner, please">>}, Req)
    end;
%% Refusals under the charter (enforce mode) and the owner's overrides.
route(<<"GET">>, [<<"charter">>, <<"refusals">>], Req) ->
    Code = "import json, os, sys, urllib.request\n"
           "u = os.environ.get('FVLLMP_PROXY_URL', 'http://127.0.0.1:18002') + '/charter/review?limit=30'\n"
           "try:\n    print(json.dumps(json.load(urllib.request.urlopen(u, timeout=10))))\n"
           "except Exception as e:\n    print(json.dumps({'error': str(e)}))\n",
    case run("python3", ["-c", Code], []) of
        {0, Out} -> reply(200, jiffy:decode(last_line(Out), [return_maps]), Req);
        R -> done(R, Req)
    end;
route(<<"POST">>, [<<"charter">>, What], Req0) when What =:= <<"override-message">>; What =:= <<"override">> ->
    {B, Req} = body(Req0),
    case maps:get(<<"id">>, B, <<>>) of
        Id when is_binary(Id), byte_size(Id) =:= 16 ->
            case What of
                <<"override-message">> ->
                    At = now_rfc3339(),
                    case run("maintenance/federation.sh", [<<"charter">>, <<"override">>, Id],
                             [{"CHARTER_MESSAGE", "1"}, {"FVLLMP_AT", At}]) of
                        {0, Log} -> reply(200, #{at => At, message => last_line(Log)}, Req);
                        R -> done(R, Req)
                    end;
                <<"override">> ->
                    done(run("maintenance/federation.sh", [<<"charter">>, <<"override">>, Id],
                             [{"FVLLMP_AT", maps:get(<<"at">>, B, <<>>)},
                              {"FVLLMP_OWNER_SIGNATURE", maps:get(<<"signature">>, B, <<>>)}]), Req)
            end;
        _ -> reply(400, #{error => <<"a check id, please">>}, Req)
    end;
route(<<"POST">>, [<<"charter">>, What], Req0) when What =:= <<"owner-sign-message">>; What =:= <<"owner-sign">> ->
    {B, Req} = body(Req0),
    case maps:get(<<"hash">>, B, <<>>) of
        H when is_binary(H), byte_size(H) =:= 64 ->
            case What of
                <<"owner-sign-message">> ->
                    case run("maintenance/federation.sh", [<<"charter">>, <<"owner-sign">>, H], [{"CHARTER_MESSAGE", "1"}]) of
                        {0, Log} -> reply(200, #{message => last_line(Log)}, Req);
                        R -> done(R, Req)
                    end;
                <<"owner-sign">> ->
                    done(run("maintenance/federation.sh", [<<"charter">>, <<"owner-sign">>, H],
                             [{"FVLLMP_OWNER_SIGNATURE", maps:get(<<"signature">>, B, <<>>)}]), Req)
            end;
        _ -> reply(400, #{error => <<"a charter hash, please">>}, Req)
    end;
route(<<"POST">>, [<<"rotate">> | Rest], Req0) ->
    {B, Req} = body(Req0),
    Tmp = tmp_dir(),
    Json = fun({0, Log}) -> reply(200, jiffy:decode(last_line(Log), [return_maps]), Req); (R) -> done(R, Req) end,
    Out = try
        case Rest of
            [<<"message">>] -> Json(run("maintenance/join.sh", [<<"rotate-message">>], [{"FVLLMP_AT", now_rfc3339()}]));
            [] ->
                #{<<"at">> := At, <<"signature">> := Sig} = B,
                case run("maintenance/join.sh", [<<"rotate">>], [{"FVLLMP_AT", At}, {"FVLLMP_OWNER_SIGNATURE", Sig}, {"JOIN_OUT", Tmp}]) of
                    {0, Log} ->
                        [St] = filelib:wildcard(filename:join(Tmp, "*.rotation.json")),
                        reply(200, #{ok => true, statement => json_file(St), file => list_to_binary(filename:basename(St)), output => Log}, Req);
                    R -> done(R, Req)
                end;
            [<<"finish-message">>] -> Json(run("maintenance/join.sh", [<<"rotate-finish">>, <<"--message">>], [{"FVLLMP_AT", now_rfc3339()}]));
            [<<"finish">>] ->
                #{<<"at">> := At, <<"signature">> := Sig} = B,
                done(run("maintenance/join.sh", [<<"rotate-finish">>], [{"FVLLMP_AT", At}, {"FVLLMP_OWNER_SIGNATURE", Sig}]), Req);
            [<<"inspect">>] ->
                F = put_json(Tmp, "statement.json", maps:get(<<"statement">>, B)),
                Json(run("maintenance/join.sh", [<<"rotate-inspect">>, F], [{"FVLLMP_AT", now_rfc3339()}]));
            [<<"accept">>] ->
                F = put_json(Tmp, "statement.json", maps:get(<<"statement">>, B)),
                #{<<"at">> := At, <<"typed">> := Typed, <<"signature">> := Sig} = B,
                done(run("maintenance/join.sh", [<<"rotate-accept">>, F],
                         [{"FVLLMP_AT", At}, {"FVLLMP_TYPED", Typed}, {"FVLLMP_OWNER_SIGNATURE", Sig}]), Req);
            [<<"done">>] ->
                Name = maps:get(<<"name">>, B, <<>>),
                case re:run(Name, <<"^[a-z0-9][a-z0-9-]{1,30}$">>) of
                    nomatch -> reply(400, #{error => <<"a node name, please">>}, Req);
                    _ -> done(run("maintenance/join.sh", [<<"rotate-done">>, Name], []), Req)
                end;
            _ -> reply(404, #{error => <<"no such action">>}, Req)
        end
    after os:cmd("rm -rf " ++ Tmp)
    end,
    Out;
route(<<"GET">>, [<<"release">>, <<"verify">>], Req) ->
    Rel = proplists:get_value(<<"release">>, cowboy_req:parse_qs(Req), <<>>),
    case release_ok(Rel) of
        false -> reply(400, #{error => <<"no such release">>}, Req);
        true -> {Code, Out} = run("maintenance/release.sh", [<<"verify">>, release_dir(Rel)], []),
                reply(200, #{ok => Code =:= 0, output => Out}, Req)
    end;
route(_, _, Req) ->
    reply(404, #{error => <<"not found">>}, Req).

%% The proxy's local message API, as the owner (the owner's API key; made on
%% first use by federation.sh message key, readable by this user only).
messages_api(Method, Suffix, Body, Req) ->
    _ = run("maintenance/federation.sh", [<<"message">>, <<"key">>], []),
    Code = "import json, os, sys, urllib.request, urllib.error\n"
           "m, suffix, body = sys.argv[1], sys.argv[2], sys.argv[3]\n"
           "k = open(os.path.expanduser('~/.config/fvllmp/owner-api.key')).read().strip()\n"
           "u = os.environ.get('FVLLMP_PROXY_URL', 'http://127.0.0.1:18002') + '/messages' + suffix\n"
           "r = urllib.request.Request(u, None if body == 'null' else body.encode(), {'content-type': 'application/json', 'x-fvllmp-owner-key': k}, method=m)\n"
           "try:\n    print(json.dumps({'code': 200, 'data': json.load(urllib.request.urlopen(r, timeout=70))}))\n"
           "except urllib.error.HTTPError as e:\n    print(json.dumps({'code': e.code, 'data': json.loads(e.read() or b'{}')}))\n"
           "except Exception as e:\n    print(json.dumps({'code': 502, 'data': {'error': str(e)}}))\n",
    case run("python3", ["-c", Code, Method, Suffix, jiffy:encode(Body, [force_utf8])], []) of
        {0, Out} ->
            #{<<"code">> := C, <<"data">> := D} = jiffy:decode(last_line(Out), [return_maps]),
            reply(C, D, Req);
        R -> done(R, Req)
    end.

uri(B) -> list_to_binary(uri_string:quote(binary_to_list(B))).

done({0, Out}, Req) -> reply(200, #{ok => true, output => Out}, Req);
done({_, Out}, Req) -> reply(422, #{ok => false, error => last_line(Out), output => Out}, Req).

last_line(Out) ->
    case [L || L <- binary:split(Out, <<"\n">>, [global, trim_all]), L =/= <<>>] of
        [] -> <<"failed">>;
        Ls -> lists:last(Ls)
    end.

%% The arguments of `federation.sh relay consent`, from the page's choice.
consent_args(#{<<"send">> := Send, <<"relay">> := Relay, <<"serve">> := Serve})
  when is_list(Send), is_boolean(Relay), is_list(Serve) ->
    case lists:all(fun(M) -> is_binary(M) andalso re:run(M, <<"^[A-Za-z0-9][A-Za-z0-9._:/-]*$">>) =/= nomatch end,
                   Send ++ Serve) of
        false -> error;
        true ->
            [<<"relay">>, <<"consent">>]
                ++ [X || Send =/= [], X <- [<<"--send">>, iolist_to_binary(lists:join($,, Send))]]
                ++ [<<"--relay">> || Relay]
                ++ [X || Serve =/= [], X <- [<<"--serve">>, iolist_to_binary(lists:join($,, Serve))]]
    end;
consent_args(_) ->
    error.

%% ── what the page shows ─────────────────────────────────────────────────────
state() ->
    Repo = env(repo),
    Fed = filename:join(Repo, "vllm_proxy_otp/federation"),
    #{node => env_value(Repo, <<"FEDERATION_NAME">>),
      owner => json_file(filename:join(Fed, "owner/owner.json")),
      owner_key => filelib:is_regular(env(owner_key)),
      charter_accepted => [filename:basename(F, ".json") || F <- filelib:wildcard(filename:join(Fed, "charter/accepted/*.json"))],
      peers => peers(filename:join(Fed, "peers.config")),
      rotation_pending => filelib:is_regular(filename:join(Fed, "tls/node.next.crt")),
      partners => [#{name => P,
                     key_change_pending => filelib:is_regular(filename:join(Fed, <<"tls/peers/", P/binary, ".next.crt">>)),
                     owner => case json_file(filename:join(Fed, <<"tls/peers/", P/binary, ".owner.json">>)) of
                                  #{<<"owner">> := O} -> O; _ -> null
                              end,
                     joined_by_card => filelib:is_regular(filename:join(Fed, <<"join/", P/binary, ".card.json">>))}
                   || P <- peers(filename:join(Fed, "peers.config"))],
      l1 => l1(filename:join(Repo, "tests/l1/results")),
      serving => filelib:is_regular(filename:join(Repo, "ui_gate/servers/release-share.conf")),
      releases => releases()}.

releases() ->
    Base = env(releases_dir),
    Current = case file:read_link(filename:join(Base, "current")) of {ok, C} -> list_to_binary(C); _ -> null end,
    Node = env_value(env(repo), <<"FEDERATION_NAME">>),
    lists:reverse(lists:sort(
      [begin
           Name = list_to_binary(filename:basename(D)),
           R = json_file(filename:join(D, "RELEASE.json")),
           Ends = [E || F <- filelib:wildcard(filename:join(D, "endorsements/*.json")), E <- [json_file(F)], is_map(E)],
           #{name => Name, version => maps:get(<<"version">>, R, Name),
             charter_hash => maps:get(<<"charter_hash">>, R, null), built_at => maps:get(<<"built_at">>, R, null),
             current => Name =:= Current,
             endorsements => [#{node => maps:get(<<"node">>, E, null), at => maps:get(<<"at">>, E, null),
                                owner => case E of #{<<"owner_binding">> := #{<<"owner">> := O}} -> O; _ -> null end}
                              || E <- Ends],
             endorsed_by_me => lists:any(fun(E) -> maps:get(<<"node">>, E, null) =:= Node end, Ends)}
       end || D <- filelib:wildcard(filename:join(Base, "fvllmp-*")), filelib:is_regular(filename:join(D, "RELEASE.json"))])).

l1(Dir) ->
    case lists:reverse(lists:sort([{filelib:last_modified(F), F} || F <- filelib:wildcard(filename:join(Dir, "l1-*.json"))])) of
        [] -> null;
        [{_, F} | _] ->
            R = json_file(F),
            Age = (erlang:system_time(second) - mtime(F)) / 3600,
            Secs = lists:usort([S || #{<<"section">> := S} <- maps:get(<<"results">>, R, [])]),
            #{file => list_to_binary(filename:basename(F)), age_hours => round(Age * 10) / 10,
              counts => maps:get(<<"counts">>, R, #{}),
              whole => [<<"A">>, <<"B">>, <<"C">>, <<"D">>, <<"E">>, <<"F">>, <<"G">>] -- Secs =:= []}
    end.

mtime(F) -> {ok, I} = file:read_file_info(F, [{time, posix}]), element(6, I).

peers(File) ->
    case file:read_file(File) of
        {ok, B} ->
            case re:run(B, <<"name => <<\"([^\"]+)\">>">>, [global, {capture, all_but_first, binary}]) of
                {match, Ms} -> [N || [N] <- Ms];
                nomatch -> []
            end;
        _ -> []
    end.

%% ── helpers ─────────────────────────────────────────────────────────────────
release_ok(Name) when is_binary(Name) ->
    re:run(Name, <<"^fvllmp-[A-Za-z0-9._-]+$">>) =/= nomatch
        andalso filelib:is_regular(filename:join(release_dir(Name), "RELEASE.json"));
release_ok(_) -> false.

release_dir(Name) -> filename:join(env(releases_dir), Name).

%% run(Script, Args, Env) -> {ExitCode, Output}: one of the repository's
%% scripts, in the repository, as this service's user, never through a shell.
run(Script, Args, Env) ->
    {Exe, Argv} = case Script of
                      "python3" -> {os:find_executable("python3"), Args};
                      _ -> {"/bin/bash", [Script | Args]}
                  end,
    Port = open_port({spawn_executable, Exe},
                     [binary, exit_status, stderr_to_stdout, use_stdio, hide,
                      {cd, env(repo)},
                      {env, [{K, to_list(V)} || {K, V} <- [{"OWNER_KEY", env(owner_key)},
                                                           {"FVLLMP_RELEASES_DIR", env(releases_dir)} | Env]]},
                      {args, [to_list(A) || A <- Argv]}]),
    collect(Port, []).

collect(Port, Acc) ->
    receive
        {Port, {data, D}} -> collect(Port, [Acc, D]);
        {Port, {exit_status, S}} -> {S, string:trim(iolist_to_binary(Acc))}
    after 1800000 -> catch port_close(Port), {124, <<"timed out">>}
    end.

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.

now_rfc3339() ->
    list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])).

put_json(Dir, Name, Map) ->
    F = filename:join(Dir, Name),
    ok = file:write_file(F, jiffy:encode(Map, [force_utf8])),
    F.

tmp_dir() ->
    D = filename:join("/tmp", "owner-agent-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(D), ok = file:change_mode(D, 8#700), D.

body(Req0) ->
    {ok, B, Req} = cowboy_req:read_body(Req0, #{length => 65536}),
    {jiffy:decode(B, [return_maps]), Req}.

json_file(F) ->
    case file:read_file(F) of
        {ok, B} -> try jiffy:decode(B, [return_maps]) catch _:_ -> null end;
        _ -> null
    end.

env_value(Repo, Key) ->
    case file:read_file(filename:join(Repo, ".env")) of
        {ok, B} -> case re:run(B, <<"(?m)^", Key/binary, "=(.*)$">>, [{capture, all_but_first, binary}]) of
                       {match, [V]} -> string:trim(V);
                       _ -> null
                   end;
        _ -> null
    end.

env(K) -> {ok, V} = application:get_env(owner_agent, K), V.

reply(Code, Map, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
                     jiffy:encode(Map, [force_utf8]), Req).
