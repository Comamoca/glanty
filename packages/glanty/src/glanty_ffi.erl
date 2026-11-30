%% FFI for the Erlang target.
%% Only called from glanty/runtime/erlang.
-module(glanty_ffi).
-export([monotonic_ms/0]).

monotonic_ms() ->
    erlang:monotonic_time(millisecond).
