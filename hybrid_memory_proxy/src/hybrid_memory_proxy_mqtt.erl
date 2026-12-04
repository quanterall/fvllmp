-module(hybrid_memory_proxy_mqtt).
-behaviour(gen_server).

-export([start_link/1, start_link/0, stop/0, publish/2, subscribe/1, subscribe_many/1, process_message/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-record(state, {
    host = "localhost" :: string(),
    port = 1883 :: integer(),
    client_id = "hybrid_memory_proxy" :: string(),
    subscriptions = #{} :: map()
}).

-define(MQTT_TOPIC_MEMORY_ADD, "memory/add").
-define(MQTT_TOPIC_MEMORY_SEARCH, "memory/search").
-define(MQTT_TOPIC_MEMORY_HYBRID, "memory/hybrid_search").
-define(MQTT_TOPIC_MEMORY_RESPONSE, "memory/response").
-define(MQTT_TOPIC_MEMORY_ERROR, "memory/error").

start_link(Options) when is_list(Options) ->
    Host = proplists:get_value(host, Options, "localhost"),
    Port = proplists:get_value(port, Options, 1883),
    ClientId = proplists:get_value(client_id, Options, "hybrid_memory_proxy"),
    gen_server:start_link({local, ?MODULE}, ?MODULE, [Host, Port, ClientId], []).

start_link() ->
    Host = application:get_env(hybrid_memory_proxy, mqtt_host, "localhost"),
    Port = application:get_env(hybrid_memory_proxy, mqtt_port, 1883),
    start_link([{host, Host}, {port, Port}]).

stop() ->
    gen_server:stop(?MODULE).

publish(Topic, Payload) when is_binary(Payload) ->
    gen_server:call(?MODULE, {publish, Topic, Payload});
publish(Topic, Payload) when is_map(Payload) ->
    JsonPayload = jsx:encode(Payload),
    gen_server:call(?MODULE, {publish, Topic, JsonPayload}).

subscribe(Topic) ->
    gen_server:call(?MODULE, {subscribe, Topic}).

subscribe_many(Topics) when is_list(Topics) ->
    gen_server:call(?MODULE, {subscribe_many, Topics}).

%% Process incoming MQTT message (from external subscriber)
process_message(Topic, Payload) ->
    gen_server:cast(?MODULE, {mqtt_message, Topic, Payload}).

%% Initialize
init([Host, Port, ClientId]) ->
    io:format("MQTT: Initialized (using mosquitto_pub/sub CLI)~n"),
    {ok, #state{
        host = Host,
        port = Port,
        client_id = ClientId,
        subscriptions = #{
            ?MQTT_TOPIC_MEMORY_ADD => true,
            ?MQTT_TOPIC_MEMORY_SEARCH => true,
            ?MQTT_TOPIC_MEMORY_HYBRID => true
        }
    }}.

handle_call({publish, Topic, Payload}, _From, State) ->
    io:format("MQTT: Publishing to ~s~n", [Topic]),
    case do_publish(Topic, Payload, State#state.host, State#state.port) of
        ok ->
            {reply, {ok, published}, State};
        {error, Reason} ->
            {reply, {error, Reason}, State}
    end;

handle_call({subscribe, Topic}, _From, State) ->
    io:format("MQTT: Subscribing to ~s~n", [Topic]),
    NewSubs = maps:put(Topic, true, State#state.subscriptions),
    {reply, {ok, subscribed}, State#state{subscriptions = NewSubs}};

handle_call({subscribe_many, Topics}, _From, State) ->
    io:format("MQTT: Subscribing to topics: ~p~n", [Topics]),
    NewSubs = lists:foldl(fun(T, Acc) -> maps:put(T, true, Acc) end, State#state.subscriptions, Topics),
    {reply, {ok, subscribed}, State#state{subscriptions = NewSubs}};

handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast({mqtt_message, Topic, Payload}, State) ->
    %% Process incoming MQTT message
    io:format("MQTT: Received message on ~s~n", [Topic]),
    handle_mqtt_message(Topic, Payload, State),
    {noreply, State};

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

%% Handle incoming MQTT messages based on topic
handle_mqtt_message(?MQTT_TOPIC_MEMORY_ADD, Payload, State) ->
    case decode_json(Payload) of
        {ok, Json} ->
            UserId = maps:get(<<"user_id">>, Json, <<"default">>),
            Messages = maps:get(<<"messages">>, Json, []),
            io:format("Memory Add: user=~p~n", [UserId]),
            Result = routing_manager:add_memory(UserId, Messages),
            publish_response(?MQTT_TOPIC_MEMORY_RESPONSE, #{<<"action">> => <<"add">>, <<"result">> => Result}, State);
        {error, Reason} ->
            publish_error(?MQTT_TOPIC_MEMORY_ERROR, #{<<"action">> => <<"add">>, <<"error">> => Reason}, State)
    end;

handle_mqtt_message(?MQTT_TOPIC_MEMORY_SEARCH, Payload, State) ->
    case decode_json(Payload) of
        {ok, Json} ->
            UserId = maps:get(<<"user_id">>, Json, <<"default">>),
            Query = maps:get(<<"query">>, Json, <<"">>),
            io:format("Memory Search: user=~p, query=~p~n", [UserId, Query]),
            Result = routing_manager:search_memory(UserId, Query),
            publish_response(?MQTT_TOPIC_MEMORY_RESPONSE, #{<<"action">> => <<"search">>, <<"result">> => Result}, State);
        {error, Reason} ->
            publish_error(?MQTT_TOPIC_MEMORY_ERROR, #{<<"action">> => <<"search">>, <<"error">> => Reason}, State)
    end;

handle_mqtt_message(?MQTT_TOPIC_MEMORY_HYBRID, Payload, State) ->
    case decode_json(Payload) of
        {ok, Json} ->
            UserId = maps:get(<<"user_id">>, Json, <<"default">>),
            Query = maps:get(<<"query">>, Json, <<"">>),
            io:format("Hybrid Search: user=~p, query=~p~n", [UserId, Query]),
            Result = routing_manager:hybrid_search(UserId, Query),
            publish_response(?MQTT_TOPIC_MEMORY_RESPONSE, #{<<"action">> => <<"hybrid_search">>, <<"result">> => Result}, State);
        {error, Reason} ->
            publish_error(?MQTT_TOPIC_MEMORY_ERROR, #{<<"action">> => <<"hybrid_search">>, <<"error">> => Reason}, State)
    end;

handle_mqtt_message(Topic, Payload, _State) ->
    io:format("MQTT: Unhandled message on ~s: ~p~n", [Topic, Payload]),
    ok.

%% Publish response
publish_response(Topic, Response, State) ->
    Json = jsx:encode(Response),
    case do_publish(Topic, Json, State#state.host, State#state.port) of
        ok ->
            io:format("MQTT: Response published to ~s~n", [Topic]),
            ok;
        {error, Reason} ->
            io:format("MQTT: Failed to publish response: ~p~n", [Reason]),
            ok
    end.

%% Publish error
publish_error(Topic, Error, State) ->
    Json = jsx:encode(Error),
    case do_publish(Topic, Json, State#state.host, State#state.port) of
        ok ->
            io:format("MQTT: Error published to ~s~n", [Topic]),
            ok;
        {error, Reason} ->
            io:format("MQTT: Failed to publish error: ~p~n", [Reason]),
            ok
    end.

%% Publish MQTT message (for internal use with topic and payload)
do_publish(Topic, Payload, Host, Port) ->
    %% Escape special characters
    EscapedTopic = shell_quote(Topic),
    EscapedPayload = shell_quote(Payload),
    %% Merge stderr into stdout and append the real exit code, since
    %% os:cmd/1 only returns stdout - without this, a missing binary or
    %% connection failure looks identical to a silent success.
    Cmd = io_lib:format(
        "mosquitto_pub -h ~s -p ~p -t ~s -m ~s --quiet 2>&1; echo MOSQUITTO_PUB_EXIT:$?",
        [Host, Port, EscapedTopic, EscapedPayload]),
    Output = os:cmd(Cmd),
    case parse_publish_result(Output) of
        {0, _} -> ok;
        {Rc, Msg} -> {error, {mosquitto_pub_failed, Rc, string:trim(Msg)}}
    end.

parse_publish_result(Output) ->
    Marker = "MOSQUITTO_PUB_EXIT:",
    case string:split(Output, Marker, trailing) of
        [Before, RcPart] -> {list_to_integer(string:trim(RcPart)), Before};
        _ -> {-1, Output}
    end.

%% Shell quote function: wrap in single quotes, escaping any embedded
%% single quote as '\'' so the payload can't break out into the shell.
shell_quote(Str) when is_list(Str) ->
    Escaped = lists:flatten([case C of $' -> "'\\''"; _ -> C end || C <- Str]),
    "'" ++ Escaped ++ "'";
shell_quote(Str) when is_binary(Str) ->
    shell_quote(binary_to_list(Str)).

%% Decode JSON
decode_json(Payload) when is_binary(Payload) ->
    case jsx:is_json(Payload) of
        true ->
            {ok, jsx:decode(Payload, [return_maps])};
        false ->
            {error, invalid_json}
    end;
decode_json(Payload) ->
    {error, not_binary}.

terminate(_Reason, _State) ->
    io:format("MQTT: Disconnected~n"),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.
