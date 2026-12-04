%%% vllm_cert_watch — this DGX's certificate, and each partner's pinned one,
%%% before they expire (design, open question 10; 2026-11-21).
%%%
%%% Why: a DGX's certificate is its identity in the federation; partners pin
%%% it. Made for 10 years (federation.sh tls init), it would one day expire
%%% with nobody warned, and every link with it would stop.
%%%
%%%   status() -> [#{name, self, not_after, days_left}]   (for /federation)
%%%   check(): from vllm_federation_alerts' tick, at most hourly: an alert
%%%     when one has fewer than cert_warn_days (90) left, critical under
%%%     cert_critical_days (14); resolved once it is renewed. For this DGX's
%%%     own: change its key (the Owner page, Step 5; join.sh rotate). For a
%%%     partner's: its owner does, and this DGX accepts the change.
-module(vllm_cert_watch).

-export([status/0, check/0, days_left/2, not_after/1]).

-include_lib("public_key/include/public_key.hrl").

-define(PT, {?MODULE, last}).

status() ->
    Now = erlang:system_time(second),
    Self = vllm_federation_ledger:self_name(),
    Own = [#{name => Self, self => true, der => D} || {certfile, F} <- vllm_federation_tls:own_cert(),
                                                       {ok, #{der := D}} <- [vllm_federation_tls:load_pin(F)]],
    Peers = [#{name => N, self => false, der => D} || {N, _} <- vllm_federation:peer_names(),
                                                     D <- [vllm_federation:peer_cert(N)], D =/= undefined],
    [#{<<"name">> => N, <<"self">> => S,
       <<"not_after">> => list_to_binary(calendar:system_time_to_rfc3339(not_after(D), [{offset, "Z"}])),
       <<"days_left">> => days_left(D, Now)}
     || #{name := N, self := S, der := D} <- Own ++ Peers].

%% check(): at most once an hour; alerts as they cross the limits.
check() ->
    Now = erlang:system_time(second),
    case persistent_term:get(?PT, 0) of
        Last when Now - Last < 3600 -> ok;
        _ ->
            persistent_term:put(?PT, Now),
            Warn = vllm_config:get(cert_warn_days, 90),
            Crit = vllm_config:get(cert_critical_days, 14),
            [alert(C, Warn, Crit) || C <- status()],
            ok
    end.

alert(#{<<"name">> := N, <<"self">> := Self, <<"days_left">> := Days, <<"not_after">> := At}, Warn, Crit) ->
    Key = <<"cert-expiry:", N/binary>>,
    {Severity, State} = if Days < Crit -> {<<"critical">>, <<"open">>};
                           Days < Warn -> {<<"warning">>, <<"open">>};
                           true -> {<<"info">>, <<"resolved">>}
                        end,
    What = case Self of
               true -> <<"this DGX's certificate">>;
               false -> <<N/binary, "'s pinned certificate">>
           end,
    Do = case Self of
             true -> <<"change this DGX's key (the Owner page, Step 5) and its partners accept it">>;
             false -> <<"its owner changes its key, and this DGX accepts the change">>
         end,
    Text = iolist_to_binary(io_lib:format("~s expires in ~b days (~s): ~s", [What, Days, At, Do])),
    %% Resolved only once raised: a certificate far from expiry says nothing.
    Raised = persistent_term:get({?MODULE, raised, N}, false),
    case {State, Raised} of
        {<<"resolved">>, false} -> ok;
        _ ->
            persistent_term:put({?MODULE, raised, N}, State =:= <<"open">>),
            catch vllm_federation_alerts:raise_local(#{<<"type">> => <<"certificate">>, <<"severity">> => Severity,
                                                      <<"key">> => Key, <<"text">> => Text, <<"state">> => State})
    end.

days_left(Der, Now) -> (not_after(Der) - Now) div 86400.

not_after(Der) ->
    #'OTPCertificate'{tbsCertificate = #'OTPTBSCertificate'{validity = #'Validity'{notAfter = T}}} =
        public_key:pkix_decode_cert(Der, otp),
    pubkey_cert:time_str_2_gregorian_sec(T) - 62167219200.
