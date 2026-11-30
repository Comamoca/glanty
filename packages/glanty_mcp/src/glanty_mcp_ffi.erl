%% FFI for the Erlang target. Only called from glanty_mcp/http and
%% glanty_mcp/stdio.
%%
%% Two transports live here. `send` is an ordinary request that also returns the
%% response headers, which `glanty_llm_ffi:send/4` does not: a Streamable HTTP
%% server assigns the session id in one.
%%
%% The stdio half owns a child process per server. A port is linked to the VM,
%% so a server cannot outlive it, and the owning process reads one JSON-RPC
%% frame per line.
-module(glanty_mcp_ffi).
-export([send/4, start_server/3, call_server/3, stop_server/1, arguments/0,
         first_argument/0]).

first_argument() ->
    case arguments() of
        [First | _] -> First;
        [] -> <<>>
    end.

%% The arguments after `--`, for the live check. `argv` covers this for both
%% targets, but pulling the dependency in for one by-hand module is not worth
%% it, and the check is Erlang only anyway.
%%
%% Under `gleam run` the plain arguments are the arguments themselves; an
%% escript puts its own name first, which is what argv_ffi checks for.
arguments() ->
    Plain = [unicode:characters_to_binary(A, utf8) || A <- init:get_plain_arguments()],
    case init:get_argument(escript) of
        {ok, _} ->
            case Plain of
                [_Program | Rest] -> Rest;
                [] -> []
            end;
        _ -> Plain
    end.

-define(CONNECT_TIMEOUT, 20000).
-define(TIMEOUT, 120000).

%% --- Streamable HTTP ---------------------------------------------------------

send(Method, Url, Headers, Body) ->
    ensure_started(),
    Target = binary_to_list(Url),
    Parsed = parse_headers(Headers),
    Request = {Target, Parsed, content_type(Parsed), Body},
    HttpOptions = [
        {timeout, ?TIMEOUT},
        {connect_timeout, ?CONNECT_TIMEOUT},
        {autoredirect, false},
        {ssl, tls_options(Target)}
    ],
    Options = [{body_format, binary}],
    try httpc:request(method(Method), Request, HttpOptions, Options, profile()) of
        {ok, {{_Version, Status, _Reason}, ResponseHeaders, ResponseBody}} ->
            {Status, render_headers(ResponseHeaders), ResponseBody};
        {error, Reason} ->
            {0, <<>>, reason(Reason)}
    catch
        Class:Caught -> {0, <<>>, reason({Class, Caught})}
    end.

render_headers(Headers) ->
    unicode:characters_to_binary(
        lists:join("\n", [[Name, ": ", Value] || {Name, Value} <- Headers])
    ).

%% --- stdio -------------------------------------------------------------------
%%
%% One process per server owns the port. The port is opened with {line, N} so a
%% frame arrives as one message, and it is linked to its owner: when the owner
%% stops, the child process goes with it.

start_server(Command, Arguments, Env) ->
    Parent = self(),
    case find_executable(Command) of
        false ->
            {error, <<"no such executable: ", Command/binary>>};
        Path ->
            Pid = spawn(fun() -> server_init(Parent, Path, Arguments, Env) end),
            receive
                {started, Pid} -> {ok, Pid};
                {failed, Pid, Reason} -> {error, Reason}
            after ?CONNECT_TIMEOUT ->
                exit(Pid, kill),
                {error, <<"the server did not start">>}
            end
    end.

%% Send one frame and wait for the frame that answers it. Notifications are sent
%% with Timeout 0: nothing comes back for one, so there is nothing to wait for.
call_server(Pid, Frame, Timeout) ->
    case is_process_alive(Pid) of
        false -> {0, <<"the mcp server is not running">>};
        true ->
            Reference = make_ref(),
            Pid ! {call, self(), Reference, Frame, Timeout},
            case Timeout of
                0 -> {1, <<>>};
                _ ->
                    receive
                        {reply, Reference, Status, Body} -> {Status, Body}
                    after Timeout + 5000 ->
                        {0, <<"the mcp server stopped responding">>}
                    end
            end
    end.

stop_server(Pid) ->
    case is_process_alive(Pid) of
        false -> nil;
        true ->
            Pid ! stop,
            nil
    end.

server_init(Parent, Path, Arguments, Env) ->
    Settings = [
        {args, [binary_to_list(Argument) || Argument <- Arguments]},
        {env, [{binary_to_list(Name), binary_to_list(Value)} || {Name, Value} <- Env]},
        binary,
        exit_status,
        hide,
        stderr_to_stdout,
        %% One frame per line. A frame longer than this is cut, which is why the
        %% limit is generous: a tools/list of a large server is tens of KiB.
        {line, 1048576}
    ],
    try open_port({spawn_executable, Path}, Settings) of
        Port ->
            Parent ! {started, self()},
            server_loop(Port, <<>>)
    catch
        Class:Caught ->
            Parent ! {failed, self(), reason({Class, Caught})}
    end.

%% Pending holds a partial line: {line, N} splits a longer frame into a noeol
%% part followed by an eol part.
server_loop(Port, Pending) ->
    receive
        {call, From, Reference, Frame, 0} ->
            port_command(Port, <<Frame/binary, "\n">>),
            From ! {reply, Reference, 1, <<>>},
            server_loop(Port, Pending);
        {call, From, Reference, Frame, Timeout} ->
            port_command(Port, <<Frame/binary, "\n">>),
            Deadline = erlang:monotonic_time(millisecond) + Timeout,
            case await_frame(Port, Pending, Deadline) of
                {ok, Reply, Rest} ->
                    From ! {reply, Reference, 1, Reply},
                    server_loop(Port, Rest);
                {error, Reason} ->
                    From ! {reply, Reference, 0, Reason},
                    catch port_close(Port),
                    ok
            end;
        stop ->
            catch port_close(Port),
            ok;
        {Port, {exit_status, Status}} ->
            exited(Status);
        %% Anything the server wrote while no call was in flight: a notification
        %% this client does not act on, or a line of logging that reached stdout.
        {Port, {data, _}} ->
            server_loop(Port, Pending)
    end.

await_frame(Port, Pending, Deadline) ->
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    case Remaining > 0 of
        false -> {error, <<"the mcp server timed out">>};
        true ->
            receive
                {Port, {data, {eol, Part}}} ->
                    Line = <<Pending/binary, Part/binary>>,
                    %% A server may write a log line to stdout, and some write a
                    %% notification between the request and its reply. Only a
                    %% JSON object can be the frame, so anything else is skipped
                    %% rather than returned as one.
                    case is_frame(Line) of
                        true -> {ok, Line, <<>>};
                        false -> await_frame(Port, <<>>, Deadline)
                    end;
                {Port, {data, {noeol, Part}}} ->
                    await_frame(Port, <<Pending/binary, Part/binary>>, Deadline);
                {Port, {exit_status, Status}} ->
                    {error, exit_reason(Status)};
                stop ->
                    {error, <<"the mcp server was stopped">>}
            after Remaining ->
                {error, <<"the mcp server timed out">>}
            end
    end.

is_frame(Line) ->
    case string:trim(Line) of
        <<"{", _/binary>> -> true;
        _ -> false
    end.

exited(Status) ->
    %% Nothing is waiting on this process, so the status is only worth keeping
    %% out of the way: the next call finds the process gone and reports that.
    Status,
    ok.

exit_reason(Status) ->
    unicode:characters_to_binary(
        io_lib:format("the mcp server exited with status ~p", [Status])
    ).

find_executable(Command) ->
    Name = binary_to_list(Command),
    case filename:pathtype(Name) of
        relative ->
            case string:find(Name, "/") of
                nomatch -> search_path(Name);
                _ -> absolute(Name)
            end;
        _ -> absolute(Name)
    end.

search_path(Name) ->
    case os:find_executable(Name) of
        false -> false;
        Path -> Path
    end.

absolute(Name) ->
    case filelib:is_regular(Name) of
        true -> filename:absname(Name);
        false -> false
    end.

%% --- Shared ------------------------------------------------------------------

ensure_started() ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(ssl),
    ok.

%% Requests go through an httpc profile of their own, which reuses only an idle
%% connection, so a call never waits behind another turn's call to the same
%% server. `glanty_llm_ffi` has the full reasoning; this is the same setup.
-define(PROFILE, glanty_mcp).
-define(MAX_SESSIONS, 16).

profile() ->
    case persistent_term:get({?MODULE, profile}, false) of
        true -> ?PROFILE;
        false -> start_profile()
    end.

start_profile() ->
    case inets:start(httpc, [{profile, ?PROFILE}]) of
        {ok, _} -> ok;
        {error, {already_started, _}} -> ok
    end,
    ok = httpc:set_options(
        [{max_keep_alive_length, 0}, {max_sessions, ?MAX_SESSIONS}],
        ?PROFILE
    ),
    persistent_term:put({?MODULE, profile}, true),
    ?PROFILE.

method(<<"POST">>) -> post;
method(<<"PUT">>) -> put;
method(<<"DELETE">>) -> delete;
method(_) -> get.

parse_headers(Headers) ->
    [header(Line) || Line <- binary:split(Headers, <<"\n">>, [global]), Line =/= <<"">>].

header(Line) ->
    case binary:split(Line, <<": ">>) of
        [Name, Value] -> {binary_to_list(Name), binary_to_list(Value)};
        [Name] -> {binary_to_list(Name), ""}
    end.

content_type(Headers) ->
    case [Value || {Name, Value} <- Headers, string:lowercase(Name) =:= "content-type"] of
        [Value | _] -> Value;
        [] -> "application/json"
    end.

tls_options(Url) ->
    [
        {verify, verify_peer},
        {cacerts, public_key:cacerts_get()},
        {depth, 5},
        {server_name_indication, host(Url)},
        {customize_hostname_check, [
            {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
        ]}
    ].

host(Url) ->
    case uri_string:parse(Url) of
        #{host := Host} -> binary_to_list(iolist_to_binary(Host));
        _ -> ""
    end.

reason(Reason) ->
    unicode:characters_to_binary(io_lib:format("~p", [Reason])).
