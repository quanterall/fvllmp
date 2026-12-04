%%% stack_dashboard_utf8 — cutting text without splitting a character.
%%%
%%% binary:part/3 cuts at a byte; inside a multi-byte UTF-8 character that
%%% leaves bytes a JSON encoder refuses. Here: text shortened for the federation and trace views
%%% (the same bug made vllm_charter and pearl fail on DGX-A, 2026-11-18/20).
-module(stack_dashboard_utf8).

-export([head/2, tail/2]).

%% head(Bin, MaxBytes): the longest start of Bin, at most MaxBytes, ending at
%% a character boundary.
-spec head(binary(), non_neg_integer()) -> binary().
head(Bin, Max) when byte_size(Bin) =< Max -> Bin;
head(Bin, Max) -> trim_end(binary:part(Bin, 0, Max)).

%% tail(Bin, MaxBytes): the longest end of Bin, at most MaxBytes, starting at
%% a character boundary.
-spec tail(binary(), non_neg_integer()) -> binary().
tail(Bin, Max) when byte_size(Bin) =< Max -> Bin;
tail(Bin, Max) -> trim_start(binary:part(Bin, byte_size(Bin) - Max, Max)).

trim_start(<<C, Rest/binary>>) when C band 16#C0 =:= 16#80 -> trim_start(Rest);
trim_start(B) -> B.

trim_end(B) -> trim_end(B, byte_size(B), 0).
trim_end(B, Len, Back) when Back >= 4; Back >= Len -> B;
trim_end(B, Len, Back) ->
    case binary:at(B, Len - 1 - Back) of
        C when C band 16#C0 =:= 16#80 -> trim_end(B, Len, Back + 1);
        C when C band 16#80 =:= 0 -> B;
        C ->
            Need = if C band 16#E0 =:= 16#C0 -> 2; C band 16#F0 =:= 16#E0 -> 3; true -> 4 end,
            case Back + 1 >= Need of
                true -> B;
                false -> binary:part(B, 0, Len - 1 - Back)
            end
    end.
