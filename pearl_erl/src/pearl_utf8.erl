%%% pearl_utf8 — cutting text without splitting a character.
%%%
%%% binary:part/3 cuts at a byte; inside a multi-byte UTF-8 character that
%%% leaves bytes jiffy refuses to encode (invalid_string). On DGX-A
%%% (2026-11-20) one stored routing decision cut that way made every
%%% /routing/recent answer 500, until it left the ring buffer.
-module(pearl_utf8).

-export([prefix/2]).

%% prefix(Bin, MaxBytes) -> the longest start of Bin, at most MaxBytes long,
%% that ends at a character boundary.
-spec prefix(binary(), non_neg_integer()) -> binary().
prefix(Bin, Max) when byte_size(Bin) =< Max -> Bin;
prefix(Bin, Max) -> trim(binary:part(Bin, 0, Max)).

%% Drop an incomplete character at the end (at most 3 bytes of one).
trim(B) -> trim(B, byte_size(B), 0).
trim(B, Len, Back) when Back >= 4; Back >= Len -> B;
trim(B, Len, Back) ->
    case binary:at(B, Len - 1 - Back) of
        C when C band 16#C0 =:= 16#80 -> trim(B, Len, Back + 1);      % a continuation byte
        C when C band 16#80 =:= 0 -> B;                               % ASCII: complete
        C ->                                                          % a lead byte
            Need = if C band 16#E0 =:= 16#C0 -> 2; C band 16#F0 =:= 16#E0 -> 3; true -> 4 end,
            case Back + 1 >= Need of
                true -> B;
                false -> binary:part(B, 0, Len - 1 - Back)
            end
    end.
