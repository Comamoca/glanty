%% A one-slot mutable cell, for the session id a Streamable HTTP server assigns.
%%
%% Erlang has no mutable record field, so the slot is an ETS entry under a
%% unique key. A reference rather than the pid keeps a cell valid when the
%% transport is called from more than one process, which the OTP driver does:
%% it runs each request in a process of its own.
%%
%% The JavaScript half is ./glanty_mcp/ffi_session.mjs, where one closed-over
%% object does the same thing.
-module(glanty_mcp_session_ffi).
-export([new_cell/0, get/1, set/2]).

-define(TABLE, glanty_mcp_sessions).

new_cell() ->
    ensure_table(),
    Key = make_ref(),
    ets:insert(?TABLE, {Key, <<>>}),
    Key.

get(Key) ->
    ensure_table(),
    case ets:lookup(?TABLE, Key) of
        [{_, Value}] -> Value;
        [] -> <<>>
    end.

set(Key, Value) ->
    ensure_table(),
    ets:insert(?TABLE, {Key, Value}),
    nil.

%% Called on every access, so it has to stay idempotent. The table is owned by
%% a process of its own: a cell outlives whichever process created it, and the
%% OTP driver calls a transport from a fresh process per request.
ensure_table() ->
    case ets:whereis(?TABLE) of
        undefined -> create_table();
        _ -> ok
    end.

create_table() ->
    Parent = self(),
    Pid = spawn(fun() ->
        try ets:new(?TABLE, [named_table, public, set]) of
            _ ->
                Parent ! {ready, self()},
                %% Hold the table for the lifetime of the VM: an ETS table dies
                %% with its owner.
                receive stop -> ok end
        catch
            %% Another process won the race and created it first.
            _:_ -> Parent ! {ready, self()}
        end
    end),
    receive
        {ready, Pid} -> ok
    after 5000 ->
        ok
    end.
