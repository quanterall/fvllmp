%%% fed_tasks_data — the content-addressed data route (docs/TASKS-DESIGN.md).
%%%
%%%   PUT  /fed/data/sha256/{hex}   stored only if the body hashes to {hex};
%%%                                 at most the application's max_upload_gb
%%%   GET  /fed/data/sha256/{hex}   with HTTP range requests (resume)
%%%   HEAD /fed/data/sha256/{hex}   held here for the caller or not
%%%                                 (GET and HEAD: only data the caller has a
%%%                                 claim on, fed_tasks_blobs:claimed/2; else
%%%                                 404, as for data not held)
%%%   DELETE /fed/data/sha256/{hex} the caller gives up its claim; the bytes go
%%%                                 when nobody else claims them and no open
%%%                                 task names them (fed_tasks_blobs). 204;
%%%                                 404 if it is not the caller's; 409 if an
%%%                                 open task of the caller still needs it
%%%
%%% An upload streams to a temp file while it is hashed; nothing half-written
%%% is ever visible under its name.
-module(fed_tasks_data).
-behaviour(cowboy_handler).

-export([init/2]).

init(Req0, State) ->
    Hex = cowboy_req:binding(hex, Req0),
    Req = case {fed_tasks_auth:source(Req0), fed_tasks_store:blob_path(Hex)} of
              {{refused, _, charter}, _} ->
                  fed_tasks_http:reply(403, #{<<"error">> => <<"charter">>}, Req0);
              {Src, _} when Src =:= undefined; Src =:= owner ->
                  fed_tasks_http:reply(401, #{<<"error">> => <<"no identity: a local token, or a peer through its gate">>}, Req0);
              {_, undefined} -> fed_tasks_http:reply(404, #{<<"error">> => <<"not found">>}, Req0);
              {Src, Path} -> handle(cowboy_req:method(Req0), Src, Hex, Path, Req0)
          end,
    {ok, Req, State}.

handle(<<"PUT">>, Src, Hex, Path, Req0) ->
    Ap = case fed_tasks_policy:rules(Src) of M when is_map(M) -> M; _ -> #{} end,
    Quota = round(fed_tasks_policy:num(<<"max_upload_gb">>, Ap) * 1073741824),
    Tmp = <<Path/binary, ".", (integer_to_binary(erlang:unique_integer([positive])))/binary, ".part">>,
    {ok, F} = file:open(Tmp, [write, raw, binary]),
    try receive_body(Req0, F, crypto:hash_init(sha256), 0, Quota) of
        {too_large, Req} ->
            file:close(F), file:delete(Tmp),
            fed_tasks_http:reply(413, #{<<"error">> => <<"over the upload quota this node allows you">>}, Req);
        {ok, Hash, Size, Req} ->
            ok = file:close(F),
            case binary:encode_hex(Hash, lowercase) of
                Hex ->
                    ok = file:rename(Tmp, Path),
                    fed_tasks_blobs:own(Hex, fed_tasks_auth:source_map(Src)),
                    fed_tasks_http:reply(201, #{<<"url">> => <<"sha256:", Hex/binary>>,
                                                <<"size_bytes">> => integer_to_binary(Size)}, Req);
                _ ->
                    file:delete(Tmp),
                    fed_tasks_http:reply(422, #{<<"error">> => <<"content does not hash to the name">>}, Req)
            end
    catch C:R ->
        file:close(F), file:delete(Tmp),
        erlang:raise(C, R, [])
    end;
handle(Method, Src, Hex, Path, Req) when Method =:= <<"GET">>; Method =:= <<"HEAD">> ->
    case fed_tasks_blobs:claimed(Hex, fed_tasks_auth:source_map(Src)) of
        true -> read(Method, Hex, Path, Req);
        false -> fed_tasks_http:reply(404, #{<<"error">> => <<"not held here">>}, Req)
    end;
handle(<<"DELETE">>, Src, Hex, Path, Req) ->
    delete(Src, Hex, Path, Req);
handle(_, _, _, _, Req) ->
    fed_tasks_http:reply(405, #{<<"error">> => <<"method not allowed">>}, Req).

read(Method, Hex, Path, Req) ->
    case filelib:file_size(Path) of
        0 -> case filelib:is_regular(Path) of
                 true -> send(Method, Path, 0, Req);
                 false -> fed_tasks_http:reply(404, #{<<"error">> => <<"not held here">>}, Req)
             end;
        Size ->
            Method =:= <<"GET">> andalso fed_tasks_blobs:touch(Hex),
            send(Method, Path, Size, Req)
    end.

delete(Src, Hex, _Path, Req) ->
    case fed_tasks_blobs:release(Hex, fed_tasks_auth:source_map(Src)) of
        ok -> cowboy_req:reply(204, Req);
        not_yours -> fed_tasks_http:reply(404, #{<<"error">> => <<"no data of yours under this name">>}, Req);
        {in_use, Id} -> fed_tasks_http:reply(409, #{<<"error">> => <<"your task ", Id/binary, " still needs it">>}, Req)
    end.

send(Method, Path, Size, Req) ->
    Base = #{<<"content-type">> => <<"application/octet-stream">>, <<"accept-ranges">> => <<"bytes">>},
    case range(cowboy_req:header(<<"range">>, Req), Size) of
        none when Method =:= <<"HEAD">> ->
            cowboy_req:reply(200, Base#{<<"content-length">> => integer_to_binary(Size)}, Req);
        none when Size =:= 0 ->
            cowboy_req:reply(200, Base, <<>>, Req);
        none ->
            cowboy_req:reply(200, Base, {sendfile, 0, Size, Path}, Req);
        {Start, End} ->
            H = Base#{<<"content-range">> => iolist_to_binary(io_lib:format("bytes ~b-~b/~b", [Start, End, Size]))},
            cowboy_req:reply(206, H, {sendfile, Start, End - Start + 1, Path}, Req);
        bad ->
            cowboy_req:reply(416, #{<<"content-range">> => iolist_to_binary(io_lib:format("bytes */~b", [Size]))}, Req)
    end.

range(undefined, _) -> none;
range(H, Size) ->
    case re:run(H, <<"^bytes=(\\d+)-(\\d*)$">>, [{capture, all_but_first, binary}]) of
        {match, [S, E]} ->
            Start = binary_to_integer(S),
            End = case E of <<>> -> Size - 1; _ -> min(binary_to_integer(E), Size - 1) end,
            if Start =< End -> {Start, End}; true -> bad end;
        _ -> none
    end.

receive_body(Req0, F, Ctx, Size, Quota) ->
    {More, Data, Req} = cowboy_req:read_body(Req0, #{length => 8388608}),
    Size1 = Size + byte_size(Data),
    case Size1 > Quota of
        true -> {too_large, Req};
        false ->
            ok = file:write(F, Data),
            Ctx1 = crypto:hash_update(Ctx, Data),
            case More of
                more -> receive_body(Req, F, Ctx1, Size1, Quota);
                ok -> {ok, crypto:hash_final(Ctx1), Size1, Req}
            end
    end.
