-module(glanty_agent_ffi).
-export([photo_body/2, run_shell_in/3, run_host/2,start_background/1, get_background/1,
         cancel_background/1, clear_background/0, pause/1,
         start_typing/5, stop_typing/0,
         table_new/0, table_put/3, table_get/2, table_take/2,
         table_values/1, now_ms/0, unique_id/0,
         wall_ms/0, local_minutes/0, local_stamp/0,
         regex_find/2, regex_all/2, regex_replace/3,
         last_byte/1, fold_lines/3]).

%% Block the calling process. Used to pace a polling frontend: the driver loop
%% is synchronous, so waiting is a plain blocking call.
pause(Milliseconds) ->
    timer:sleep(Milliseconds),
    nil.

-define(MAX_OUTPUT, 65536).
%% Timeout is in milliseconds.
%% GLANTY_SHELL_WRAPPER names an executable that receives the command as its
%% only argument and runs it somewhere else (e.g. inside a VM sandbox). Unset
%% or empty means the local /bin/sh.
%% Dir is where the command starts; "." is the directory the VM started in.
run_shell_in(Dir, Command, Timeout) ->
    Cmd = unicode:characters_to_list(Command),
    {Exe, Args} = case os:getenv("GLANTY_SHELL_WRAPPER") of
        false -> {"/bin/sh", ["-c", Cmd]};
        "" -> {"/bin/sh", ["-c", Cmd]};
        Wrapper -> {Wrapper, [Cmd]}
    end,
    %% A missing directory is a failed tool call, not a crashed turn.
    try open_port({spawn_executable, Exe}, [
        {args, Args},
        {cd, unicode:characters_to_list(Dir)},
        binary,
        exit_status,
        use_stdio,
        stderr_to_stdout,
        hide
    ]) of
        Port -> collect(Port, <<>>, Timeout)
    catch
        error:Reason ->
            {error, unicode:characters_to_binary(
                io_lib:format("cannot start the command in ~ts: ~p",
                              [Dir, Reason]))}
    end.

%% Always /bin/sh on this machine, whatever GLANTY_SHELL_WRAPPER says. For the
%% few things that must happen on the host rather than in the sandbox, such as
%% registering a systemd timer.
run_host(Command, Timeout) ->
    Port = open_port({spawn_executable, "/bin/sh"}, [
        {args, ["-c", unicode:characters_to_list(Command)]},
        binary,
        exit_status,
        use_stdio,
        stderr_to_stdout,
        hide
    ]),
    collect(Port, <<>>, Timeout).

collect(Port, Output, Timeout) ->
    receive
        {Port, {data, Chunk}} ->
            Combined = <<Output/binary, Chunk/binary>>,
            case byte_size(Combined) > ?MAX_OUTPUT of
                true ->
                    port_close(Port),
                    {error, <<"command output exceeded 64 KiB">>};
                false -> collect(Port, Combined, Timeout)
            end;
        {Port, {exit_status, Status}} ->
            {ok, {Status, Output}}
    after Timeout ->
        port_close(Port),
        {error, <<"command timed out after ",
                  (integer_to_binary(Timeout div 1000))/binary, " seconds">>}
    end.

%% Job handles belong to the CLI process. The worker is unlinked, so a tool
%% crash is reported as a job failure without crashing the conversation.
-define(JOBS_KEY, glanty_agent_background_jobs).
-define(MAX_JOBS, 128).

start_background(Work) ->
    Jobs = jobs(),
    case map_size(Jobs) >= ?MAX_JOBS of
        true -> {error, <<"too many background jobs; collect results first">>};
        false ->
            Id = <<"job-", (integer_to_binary(erlang:unique_integer([positive, monotonic])))/binary>>,
            Parent = self(),
            {Pid, Monitor} = spawn_monitor(fun() ->
                Parent ! {background_result, Id, Work()}
            end),
            put(?JOBS_KEY, Jobs#{Id => {running, Pid, Monitor}}),
            {ok, Id}
    end.

get_background(Id) ->
    Jobs = jobs(),
    case maps:find(Id, Jobs) of
        error -> {<<"unknown">>, <<"job not found or result already collected">>};
        {ok, Entry} ->
            Status = refresh(Id, Entry),
            case Status of
                {<<"running">>, _} -> Status;
                _ ->
                    put(?JOBS_KEY, maps:remove(Id, jobs())),
                    Status
            end
    end.

cancel_background(Id) ->
    case maps:find(Id, jobs()) of
        error -> {<<"unknown">>, <<"job not found or result already collected">>};
        {ok, Entry} ->
            case refresh(Id, Entry) of
                {<<"running">>, _} ->
                    {running, Pid, Monitor} = maps:get(Id, jobs()),
                    exit(Pid, kill),
                    erlang:demonitor(Monitor, [flush]),
                    put(?JOBS_KEY, (jobs())#{Id => {finished, <<"cancelled">>, <<"job cancelled">>}}),
                    {<<"cancelled">>, <<"job cancelled">>};
                Status -> Status
            end
    end.

clear_background() ->
    maps:foreach(fun(_Id, Entry) ->
        case Entry of
            {running, Pid, Monitor} ->
                exit(Pid, kill),
                erlang:demonitor(Monitor, [flush]);
            _ -> ok
        end
    end, jobs()),
    erase(?JOBS_KEY),
    nil.

jobs() ->
    case get(?JOBS_KEY) of
        undefined -> #{};
        Jobs -> Jobs
    end.

refresh(_Id, {finished, Status, Output}) ->
    {Status, Output};
refresh(Id, {running, Pid, Monitor}) ->
    receive
        {background_result, Id, {Status, Output}} ->
            erlang:demonitor(Monitor, [flush]),
            put(?JOBS_KEY, (jobs())#{Id => {finished, Status, Output}}),
            {Status, Output};
        {'DOWN', Monitor, process, Pid, Reason} ->
            Error = unicode:characters_to_binary(io_lib:format("job crashed: ~p", [Reason])),
            put(?JOBS_KEY, (jobs())#{Id => {finished, <<"failed">>, Error}}),
            {<<"failed">>, Error}
    after 0 ->
        {<<"running">>, <<"">>}
    end.

%% A repeating request, for an indicator that expires on its own.
%%
%% Telegram clears "typing…" within five seconds, and the agent spends most of
%% a turn blocked inside a synchronous model call, so nothing on the calling
%% process can refresh it. A separate process does the refreshing and is
%% stopped before the answer goes out.
-define(TYPING_KEY, glanty_agent_typing).
-define(BEAT_CONNECT_TIMEOUT, 5000).
-define(BEAT_TIMEOUT, 8000).

%% How long to wait for the beater to confirm it has stopped.
%%
%% Almost always it is idle between beats and answers at once. The bound
%% matters only when a beat is in flight: waiting out its whole timeout would
%% delay the answer, and a stray indicator is cleared by the answer arriving.
-define(TYPING_STOP_TIMEOUT, 1000).

start_typing(Method, Url, Headers, Body, Interval) ->
    Key = {Url, Body},
    case get(?TYPING_KEY) of
        {Pid, Key} ->
            case is_process_alive(Pid) of
                true -> nil;
                false -> spawn_typing(Method, Url, Headers, Body, Interval, Key)
            end;
        _ ->
            stop_typing(),
            spawn_typing(Method, Url, Headers, Body, Interval, Key)
    end.

spawn_typing(Method, Url, Headers, Body, Interval, Key) ->
    Request = {Method, Url, Headers, Body},
    Owner = self(),
    Pid = spawn(fun() ->
        Watch = erlang:monitor(process, Owner),
        beat_loop(Request, Interval, beat_profile(), Watch)
    end),
    put(?TYPING_KEY, {Pid, Key}),
    nil.

%% Beat first, then wait: the indicator should appear as soon as the agent
%% starts working. A stop that arrives mid-beat is read here, so the reply is
%% only ever sent after the beat it raced with has finished.
%%
%% Each turn runs in a process of its own and owns its own beater. A turn that
%% crashes never says stop, so the beater also ends when its owner does;
%% otherwise "typing…" would show for ever over a turn that is gone.
beat_loop(Request, Interval, Profile, Watch) ->
    beat(Request, Profile),
    receive
        {stop, From} -> From ! {typing_stopped, self()};
        {'DOWN', Watch, process, _, _} -> ok
    after Interval ->
        beat_loop(Request, Interval, Profile, Watch)
    end.

%% The beats go through an httpc profile of their own.
%%
%% httpc pools connections per host and port within a profile, so on the
%% default profile a beat can queue behind the model request the agent is
%% waiting on. That only happens when both are reached at the same host and
%% port — a shared proxy, or a test that fakes both — but when it does the
%% indicator stops with no sign of why. A separate profile has its own pool.
-define(BEAT_PROFILE, glanty_agent_beats).

beat_profile() ->
    case inets:start(httpc, [{profile, ?BEAT_PROFILE}]) of
        {ok, _} -> ?BEAT_PROFILE;
        {error, {already_started, _}} -> ?BEAT_PROFILE;
        _ -> default
    end.

beat({Method, Url, Headers, Body}, Profile) ->
    Target = binary_to_list(Url),
    Parsed = [beat_header(Line)
              || Line <- binary:split(Headers, <<"\n">>, [global]), Line =/= <<"">>],
    HttpOptions = [
        {timeout, ?BEAT_TIMEOUT},
        {connect_timeout, ?BEAT_CONNECT_TIMEOUT},
        {autoredirect, false},
        {ssl, beat_tls(Target)}
    ],
    %% The outcome is deliberately ignored: the indicator is decoration, and a
    %% rate limited or failed refresh must not disturb the turn.
    try httpc:request(beat_method(Method), {Target, Parsed, "application/json", Body},
                      HttpOptions, [{body_format, binary}], Profile)
    of _ -> ok
    catch _:_ -> ok
    end.

beat_method(<<"POST">>) -> post;
beat_method(_) -> get.

beat_header(Line) ->
    case binary:split(Line, <<":">>) of
        [Name, Value] ->
            {string:trim(binary_to_list(Name)), string:trim(binary_to_list(Value))};
        _ -> {"x-ignored", "1"}
    end.

beat_tls(Target) ->
    Host = case uri_string:parse(Target) of
        #{host := Found} -> binary_to_list(iolist_to_binary(Found));
        _ -> ""
    end,
    [
        {verify, verify_peer},
        {cacerts, public_key:cacerts_get()},
        {depth, 5},
        {server_name_indication, Host},
        {customize_hostname_check, [
            {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
        ]}
    ].

stop_typing() ->
    case erase(?TYPING_KEY) of
        undefined -> nil;
        {Pid, _Key} ->
            Monitor = erlang:monitor(process, Pid),
            Pid ! {stop, self()},
            receive
                {typing_stopped, Pid} ->
                    erlang:demonitor(Monitor, [flush]),
                    nil;
                {'DOWN', Monitor, process, Pid, _Reason} ->
                    nil
            after ?TYPING_STOP_TIMEOUT ->
                erlang:demonitor(Monitor, [flush]),
                exit(Pid, kill),
                nil
            end
    end.

%% Tables for the requests one agent has open and the chains it has blocked.
%%
%% Public, because a tool runs in whichever process the driver gave it, which
%% is not always the agent's own. The agent's process owns the table, so it
%% goes when the agent does: a request open when an agent restarts is gone, and
%% the answer to it is ignored as one nobody asked for.
table_new() ->
    ets:new(glanty_agent_table, [set, public]).

table_put(Table, Key, Value) ->
    ets:insert(Table, {Key, Value}),
    nil.

table_get(Table, Key) ->
    case ets:lookup(Table, Key) of
        [{_, Value}] -> {ok, Value};
        [] -> {error, nil}
    end.

%% Read and remove in one step. Two answers to one request race here and
%% exactly one of them gets the entry.
table_take(Table, Key) ->
    case ets:take(Table, Key) of
        [{_, Value}] -> {ok, Value};
        [] -> {error, nil}
    end.

table_values(Table) ->
    [Value || {_, Value} <- ets:tab2list(Table)].

%% A clock that never goes backwards, in milliseconds. Only differences mean
%% anything.
now_ms() ->
    erlang:monotonic_time(millisecond).

unique_id() ->
    integer_to_binary(erlang:unique_integer([positive])).

%% Milliseconds since the epoch, for things that fall due at a time of day.
wall_ms() ->
    erlang:system_time(millisecond).

%% Minutes since local midnight. The zone is the VM's: `TZ`, or the system's.
local_minutes() ->
    {_Date, {Hour, Minute, _Second}} = calendar:local_time(),
    Hour * 60 + Minute.

%% The local date and time as `YYYY-MM-DD HH:MM`.
local_stamp() ->
    {{Year, Month, Day}, {Hour, Minute, _Second}} = calendar:local_time(),
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B ~2..0B:~2..0B",
                                   [Year, Month, Day, Hour, Minute])).

%% Regular expressions for `glanty_agent/pattern`. Patterns are PCRE in unicode
%% mode with `^` and `$` matching at line ends, which is also what the
%% JavaScript side asks of `RegExp`. A pattern that does not compile matches
%% nothing: the callers check text a model wrote, and a bad rule must not crash
%% the turn that is checking it.
regex_options() -> [unicode, ucp, multiline].

regex_find(Pattern, Text) ->
    try re:run(Text, Pattern, regex_options() ++ [{capture, first, binary}]) of
        {match, [Found]} -> {ok, Found};
        _ -> {error, nil}
    catch _:_ -> {error, nil}
    end.

regex_all(Pattern, Text) ->
    try re:run(Text, Pattern, regex_options() ++ [global, {capture, first, binary}]) of
        {match, Found} -> [Match || [Match] <- Found];
        _ -> []
    catch _:_ -> []
    end.

regex_replace(Pattern, Text, With) ->
    try re:replace(Text, Pattern, escape_replacement(With),
                   regex_options() ++ [global, {return, binary}]) of
        Replaced -> Replaced
    catch _:_ -> Text
    end.

%% `re:replace` reads `&` and `\N` in the replacement; the callers mean it
%% literally.
escape_replacement(With) ->
    binary:replace(binary:replace(With, <<"\\">>, <<"\\\\">>, [global]),
                   <<"&">>, <<"\\&">>, [global]).

%% A `multipart/form-data` body for `sendPhoto`: the text fields, then the file.
%% Built here and not in Gleam because the body is arbitrary bytes, which a
%% Gleam `String` may not hold; on this target it travels to the transport as an
%% opaque binary. Returns the boundary with the body so the caller can name it
%% in the content type.
-define(MAX_PHOTO, 10485760).

photo_body(Fields, Path) ->
    case image_type(Path) of
        error ->
            {error, <<"only png, jpg, gif and webp images can be sent">>};
        {ok, Type} ->
            case file:read_file(Path) of
                {error, Reason} ->
                    {error, unicode:characters_to_binary(file:format_error(Reason))};
                {ok, Data} when byte_size(Data) > ?MAX_PHOTO ->
                    {error, <<"image is larger than 10 MiB">>};
                {ok, Data} ->
                    Boundary = iolist_to_binary(
                        ["glanty", integer_to_list(erlang:unique_integer([positive]))]),
                    Texts = [[<<"--">>, Boundary, <<"\r\n">>,
                              <<"Content-Disposition: form-data; name=\"">>, Name,
                              <<"\"\r\n\r\n">>, Value, <<"\r\n">>]
                             || {Name, Value} <- Fields],
                    File = [<<"--">>, Boundary, <<"\r\n">>,
                            <<"Content-Disposition: form-data; name=\"photo\"; filename=\"image\"\r\n">>,
                            <<"Content-Type: ">>, Type, <<"\r\n\r\n">>,
                            Data, <<"\r\n--">>, Boundary, <<"--\r\n">>],
                    {ok, {Boundary, iolist_to_binary([Texts, File])}}
            end
    end.

image_type(Path) ->
    case string:lowercase(filename:extension(binary_to_list(Path))) of
        ".png" -> {ok, <<"image/png">>};
        ".jpg" -> {ok, <<"image/jpeg">>};
        ".jpeg" -> {ok, <<"image/jpeg">>};
        ".gif" -> {ok, <<"image/gif">>};
        ".webp" -> {ok, <<"image/webp">>};
        _ -> error
    end.

%% The last byte of a file, read without reading the rest of it.
last_byte(Path) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, Fd} ->
            Result = case file:position(Fd, eof) of
                {ok, Size} when Size > 0 ->
                    case file:pread(Fd, Size - 1, 1) of
                        {ok, Bytes} -> {ok, Bytes};
                        _ -> {error, nil}
                    end;
                {ok, 0} -> {ok, <<>>};
                _ -> {error, nil}
            end,
            ok = file:close(Fd),
            Result;
        {error, _} -> {error, nil}
    end.

%% Fold Fun over every complete line of the file at Path, newline removed, one
%% line at a time, so a long conversation is never in memory all at once. A
%% last line without its newline is a write that was cut short and is left
%% out. Errors are history.gleam's LineFailure: no_file or {cannot_read, Text}.
%%
%% The fold runs in a process of its own, which hands back only the result.
%% Decoding line after line leaves a little garbage each time, and with the
%% smallest heap that is a collection every line or two: 30,000 of them for a
%% 26 MB conversation, which made it slower than reading the file whole. A
%% worker can start with a heap that fits a few lines, and whatever it grew
%% to goes with it rather than staying with the caller.
fold_lines(Path, Acc, Fun) ->
    {Pid, Ref} = spawn_opt(fun() -> exit({folded, fold_lines_here(Path, Acc, Fun)}) end,
                           [monitor, {min_heap_size, 233681}]),
    receive
        {'DOWN', Ref, process, Pid, {folded, Result}} -> Result;
        {'DOWN', Ref, process, Pid, Reason} -> erlang:error({fold_lines, Reason})
    end.

fold_lines_here(Path, Acc, Fun) ->
    case file:open(Path, [read, raw, binary, {read_ahead, 65536}]) of
        {ok, Fd} ->
            try fold_lines_from(Fd, Acc, Fun)
            after file:close(Fd)
            end;
        {error, enoent} -> {error, no_file};
        {error, Reason} -> {error, {cannot_read, describe_posix(Reason)}}
    end.

fold_lines_from(Fd, Acc, Fun) ->
    case file:read_line(Fd) of
        eof -> {ok, Acc};
        {ok, Line} ->
            case binary:last(Line) of
                $\n ->
                    Bare = binary:part(Line, 0, byte_size(Line) - 1),
                    fold_lines_from(Fd, Fun(Acc, Bare), Fun);
                _ -> fold_lines_from(Fd, Acc, Fun)
            end;
        {error, Reason} -> {error, {cannot_read, describe_posix(Reason)}}
    end.

describe_posix(Reason) ->
    unicode:characters_to_binary(file:format_error(Reason)).
