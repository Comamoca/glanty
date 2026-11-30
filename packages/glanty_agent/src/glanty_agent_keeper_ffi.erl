-module(glanty_agent_keeper_ffi).
-export([unshare/1, hibernate/1]).

%% Copy every binary in Term that is a slice of a larger one.
%%
%% json:decode returns strings that point into the text they were decoded
%% from, so one message kept from a 24 MB history file keeps all 24 MB alive.
%% A keeper that holds a conversation for days copies what it keeps out of the
%% file it read.
unshare(Term) when is_binary(Term) ->
    case binary:referenced_byte_size(Term) > byte_size(Term) of
        true -> binary:copy(Term);
        false -> Term
    end;
unshare([Head | Tail]) -> [unshare(Head) | unshare(Tail)];
unshare(Term) when is_tuple(Term) ->
    list_to_tuple([unshare(E) || E <- tuple_to_list(Term)]);
unshare(Term) when is_map(Term) ->
    maps:from_list([{unshare(K), unshare(V)} || {K, V} <- maps:to_list(Term)]);
unshare(Term) -> Term.

%% Discard the stack, shrink the heap to what is live, and run Then when the
%% next message arrives. Never returns.
hibernate(Then) ->
    erlang:hibernate(erlang, apply, [Then, []]).
