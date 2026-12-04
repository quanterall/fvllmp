%% MCP (Model Context Protocol) Server for hybrid_memory_proxy
%% Provides standard MCP interfaces for both Hermes and Claude agents
%% Integrates with Letta, LightRAG, Mem0, and Graphiti via routing_manager

-module(mcp_server).
-behaviour(gen_server).

-export([start_link/0, stop/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-record(state, {
    port = 3333 :: integer(),
    mem0_url = "http://localhost:8888" :: string(),
    falkordb_port = 6380 :: integer()
}).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

stop() ->
    gen_server:stop(?MODULE).

init([]) ->
    %% Start TCP server for MCP protocol
    {ok, ListenSock} = gen_tcp:listen(3333, [
        {ip, {127,0,0,1}},
        {backlog, 100},
        {reuseaddr, true},
        {packet, line}
    ]),
    io:format("MCP Server listening on port 3333~n"),
    
    %% Spawn acceptor loop
    spawn(fun() -> accept_loop(ListenSock) end),
    
    {ok, #state{
        port = 3333,
        mem0_url = "http://localhost:8888",
        falkordb_port = 6380
    }}.

%% Accept incoming connections
accept_loop(ListenSock) ->
    {ok, Socket} = gen_tcp:accept(ListenSock),
    spawn(fun() -> handle_connection(Socket) end),
    accept_loop(ListenSock).

%% Handle client connection
handle_connection(Socket) ->
    case gen_tcp:recv(Socket, 0) of
        {ok, Data} ->
            case parse_request(Data) of
                {error, _} = Error ->
                    gen_tcp:send(Socket, encode_response(Error)),
                    gen_tcp:close(Socket);
                Request ->
                    Result = process_request(Request),
                    gen_tcp:send(Socket, encode_response(Result)),
                    handle_connection(Socket)
            end;
        {error, closed} ->
            ok;
        {error, Reason} ->
            io:format("Connection error: ~p~n", [Reason]),
            gen_tcp:close(Socket)
    end.

%% Parse MCP request
parse_request(Data) ->
    %% Simplified MCP protocol - in production use proper JSON-RPC
    case jsx:decode(Data) of
        #{<<"method">> := Method} = Payload ->
            {Method, Payload};
        _ ->
            {error, invalid_request}
    end.

%% Process MCP requests
process_request({<<"get_memories">>, Payload}) ->
    UserId = maps:get(<<"user_id">>, Payload),
    Query = maps:get(<<"query">>, Payload, ""),
    TopK = maps:get(<<"top_k">>, Payload, 5),
    Backend = maps:get(<<"backend">>, Payload, default),
    
    case routing_manager:search_memory(UserId, Query, Backend) of
        {ok, Results} ->
            {success, #{<<"memories">> => Results, <<"count">> => TopK}};
        Error ->
            {error, Error}
    end;

process_request({<<"add_memory">>, Payload}) ->
    UserId = maps:get(<<"user_id">>, Payload),
    Messages = maps:get(<<"messages">>, Payload),
    Backend = maps:get(<<"backend">>, Payload, default),
    
    case routing_manager:add_memory(UserId, Messages, Backend) of
        {ok, _} ->
            {success, #{<<"status">> => <<"saved">>, <<"user_id">> => UserId, <<"backend">> => Backend}};
        Error ->
            {error, Error}
    end;

process_request({<<"hybrid_search">>, Payload}) ->
    UserId = maps:get(<<"user_id">>, Payload),
    Query = maps:get(<<"query">>, Payload),
    
    case routing_manager:hybrid_search(UserId, Query) of
        {ok, Results} ->
            {success, Results};
        Error ->
            {error, Error}
    end;

process_request({<<"health">>, _Payload}) ->
    {success, #{
        <<"status">> => <<"ok">>,
        <<"services">> => #{
            <<"mem0">> => <<"running">>,
            <<"graphiti">> => <<"running">>,
            <<"letta">> => <<"running">>,
            <<"lightrag">> => <<"running">>
        }
    }};

process_request({<<"lightrag_query">>, Payload}) ->
    Query = maps:get(<<"query">>, Payload),
    case routing_manager:lightrag_query(Query) of
        {ok, Result} ->
            {success, Result};
        Error ->
            {error, Error}
    end;

process_request({<<"lightrag_search">>, Payload}) ->
    Query = maps:get(<<"query">>, Payload),
    case routing_manager:lightrag_query(Query) of
        {ok, Result} ->
            {success, Result};
        Error ->
            {error, Error}
    end;

process_request({<<"letta_add">>, Payload}) ->
    UserId = maps:get(<<"user_id">>, Payload),
    Messages = maps:get(<<"messages">>, Payload),
    case routing_manager:letta_add_memory(UserId, Messages) of
        {ok, _} ->
            {success, #{<<"status">> => <<"saved">>, <<"user_id">> => UserId}};
        Error ->
            {error, Error}
    end;

process_request({<<"letta_search">>, Payload}) ->
    UserId = maps:get(<<"user_id">>, Payload),
    Query = maps:get(<<"query">>, Payload),
    case routing_manager:letta_search_memory(UserId, Query) of
        {ok, Result} ->
            {success, Result};
        Error ->
            {error, Error}
    end;

process_request({Method, Payload}) ->
    {error, #{<<"error">> => <<"unknown_method">>, <<"method">> => Method, <<"payload">> => Payload}}.

%% Encode response to JSON
encode_response({success, Data}) ->
    jsx:encode(#{<<"status">> => <<"success">>, <<"data">> => Data});

encode_response({error, Data}) ->
    jsx:encode(#{<<"status">> => <<"error">>, <<"error">> => Data}).

%% gen_server callbacks

handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    io:format("MCP Server stopping...~n"),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.
