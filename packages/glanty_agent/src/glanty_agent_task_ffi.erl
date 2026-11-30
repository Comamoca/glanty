-module(glanty_agent_task_ffi).
-export([remember/2, recall/1, to_stderr/1, halt/1, now/0, run_command/1]).

%% What an unattended run saw. The frontend callbacks return nothing, so this
%% is how the answer and the problems get back to the code that decides the
%% exit status. The callbacks run in the turn's own process, not in the one
%% that drives the task, so the values are kept VM-wide rather than in a
%% process dictionary; a task is the only thing its VM runs.
remember(Key, Value) ->
    persistent_term:put({glanty_task, Key}, Value),
    nil.

recall(Key) ->
    persistent_term:get({glanty_task, Key}, <<>>).

to_stderr(Text) ->
    io:put_chars(standard_error, [Text, $\n]),
    nil.

halt(Status) ->
    erlang:halt(Status).

now() -> erlang:system_time(second).

%% Run a shell command and capture its standard output. Deliberately not
%% `run_shell`: that goes through GLANTY_SHELL_WRAPPER, which on a sandboxed host
%% is a VM that has none of the user's logins, and a token command (`gh auth
%% token`) has to run where the login is. stderr is left to the parent's.
run_command(Command) ->
    case shell_path() of
        false -> {error, <<"no sh found on this machine">>};
        Sh ->
            try
                Port = open_port({spawn_executable, Sh},
                                 [{args, ["-c", binary_to_list(Command)]},
                                  {env, [{"PATH", command_path()}]},
                                  exit_status, binary, use_stdio]),
                collect(Port, <<>>)
            catch
                error:Reason ->
                    {error, iolist_to_binary(io_lib:format("could not start sh: ~p", [Reason]))}
            end
    end.

%% A systemd unit's PATH is only what its unit file lists, which often has no
%% `sh` in it. The system-wide locations are tried after it.
shell_path() ->
    case os:find_executable("sh") of
        false ->
            case filelib:is_file("/bin/sh") of
                true -> "/bin/sh";
                false -> false
            end;
        Found -> Found
    end.

%% Programs installed system-wide (NixOS: /run/current-system/sw/bin) are what
%% a token command or `gws` means, whatever the service's own PATH says.
command_path() ->
    Own = case os:getenv("PATH") of false -> ""; P -> P end,
    string:join([Own, "/run/wrappers/bin", "/run/current-system/sw/bin",
                 "/usr/local/bin", "/usr/bin", "/bin"], ":").

collect(Port, Acc) ->
    receive
        {Port, {data, Data}} -> collect(Port, <<Acc/binary, Data/binary>>);
        {Port, {exit_status, 0}} -> {ok, Acc};
        {Port, {exit_status, Status}} ->
            {error, iolist_to_binary(["exit status ", integer_to_list(Status)])}
    after 15000 ->
        catch port_close(Port),
        {error, <<"timed out after 15 seconds">>}
    end.
