-module(glanty_agent_task_server_ffi).
-export([serve/4, uid/0, cwd/0,
         registry_lookup/1, registry_insert_new/3, registry_delete/1]).

-define(TABLE, glanty_task_keepers).

%% Listen on the Unix socket Path and hand every request to Handle, at most
%% Limit at a time.
%%
%% One connection is one run. The client sends one line, a JSON request, and
%% keeps the connection open while the run goes on. What the run writes comes
%% back as lines of JSON, {"o": text} for stdout and {"e": text} for stderr,
%% and the last line is {"x": status}. When the client goes away (systemd
%% killed it at its timeout, say), the run is killed with everything it
%% started.
%%
%% Handle(Line, Emit) runs in a process of its own and returns the exit status;
%% Emit(Stream, Text) sends one line to the client, except for the stream
%% "task", which names the task for the statistics and goes nowhere else.
%%
%% Report(Task, Status, Abandoned, Numbers) is called once a run is over, with
%% what the run cost: see relay/6.
%%
%% The listener is linked to the caller, its supervisor, and its pid is
%% returned. It owns the table of kept keepers, so when it is restarted the
%% keepers it knew must go too; the supervision tree restarts them together.
%% A run is linked to neither: a task does not take the listener down.
serve(Path, Limit, Handle, Report) ->
    Parent = self(),
    Ref = make_ref(),
    Listener = spawn_link(fun() ->
        ?TABLE = ets:new(?TABLE, [named_table, public, set]),
        true = ets:insert(?TABLE, {'$leader', group_leader()}),
        _ = file:delete(Path),
        Options = [binary, {packet, line}, {active, false},
                   {ifaddr, {local, Path}}, {buffer, 4194304}],
        case gen_tcp:listen(0, Options) of
            {ok, Listen} ->
                _ = file:change_mode(Path, 8#600),
                Parent ! {Ref, ok},
                accept(Listen, counters:new(1, []), Limit, {Handle, Report});
            {error, Reason} ->
                Parent ! {Ref, {error, Reason}}
        end
    end),
    receive
        {Ref, ok} -> {ok, Listener};
        {Ref, {error, Reason}} -> {error, describe(Reason)}
    after 5000 -> {error, <<"the task server did not start">>}
    end.

accept(Listen, Slots, Limit, Handle) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            Pid = spawn(fun() ->
                receive {go, S} -> session(S, Slots, Limit, Handle) end
            end),
            _ = gen_tcp:controlling_process(Socket, Pid),
            Pid ! {go, Socket},
            accept(Listen, Slots, Limit, Handle);
        {error, closed} -> ok;
        {error, _} ->
            timer:sleep(100),
            accept(Listen, Slots, Limit, Handle)
    end.

session(Socket, Slots, Limit, Handle) ->
    case gen_tcp:recv(Socket, 0, 10000) of
        {ok, Line} ->
            take_slot(Slots, Limit),
            try run(Socket, string:trim(Line, trailing, "\r\n"), Handle)
            after counters:sub(Slots, 1, 1)
            end;
        {error, _} -> ok
    end,
    gen_tcp:close(Socket).

take_slot(Slots, Limit) ->
    counters:add(Slots, 1, 1),
    case counters:get(Slots, 1) =< Limit of
        true -> ok;
        false ->
            counters:sub(Slots, 1, 1),
            timer:sleep(500),
            take_slot(Slots, Limit)
    end.

%% A run gets a group leader of its own, which only passes IO on to this
%% process's. Every process the run starts inherits it, whatever it is linked
%% to, so when the run is over (or its client is gone) whatever is left of it
%% can be found and stopped: a background job still waiting on a command, the
%% command itself.
run(Socket, Line, {Handle, Report}) ->
    Me = self(),
    Started = erlang:monotonic_time(millisecond),
    Original = group_leader(),
    Leader = spawn(fun() -> pass_io(Original) end),
    Emit = fun(Stream, Text) -> Me ! {glanty_emit, Stream, Text}, nil end,
    {Runner, Monitor} =
        spawn_monitor(fun() ->
            group_leader(Leader, self()),
            exit({glanty_done, Handle(Line, Emit)})
        end),
    _ = inet:setopts(Socket, [{active, once}]),
    Stats = #{task => <<>>, peak => 0, seen => #{}, abandoned => false},
    {Status, Final} =
        try relay(Socket, Runner, Monitor, Leader, Stats, Started)
        after contain(Leader)
        end,
    Seen = maps:get(seen, Final),
    Numbers = [{<<"wall_ms">>, erlang:monotonic_time(millisecond) - Started},
               {<<"peak_memory_bytes">>, maps:get(peak, Final)},
               {<<"reductions">>, lists:sum(maps:values(Seen))},
               {<<"processes">>, map_size(Seen)}],
    _ = (catch Report(maps:get(task, Final), Status, maps:get(abandoned, Final), Numbers)),
    ok.

pass_io(Original) ->
    receive Message -> Original ! Message end,
    pass_io(Original).

%% Stop every process still in the run, then every command it left behind.
%% A process that owns an ETS table is shared machinery that merely started
%% during a run (the metrics table's owner, say), and is left alone.
contain(Leader) ->
    Owners = [ets:info(T, owner) || T <- ets:all()],
    Members = [P || P <- erlang:processes(), P =/= Leader,
                    erlang:process_info(P, group_leader) =:= {group_leader, Leader},
                    not lists:member(P, Owners)],
    lists:foreach(fun(P) -> exit(P, kill) end, Members),
    exit(Leader, kill),
    case Members of
        [] -> ok;
        _ -> timer:sleep(200), reap()
    end.

%% A command a port started outlives the port: closing it only closes the
%% pipes. Any child of this VM's port spawner whose port is gone has nobody
%% left to read it, so it and everything under it are stopped.
reap() ->
    Table = processes_by_parent(),
    Live = [Os || P <- erlang:ports(), {os_pid, Os} <- [erlang:port_info(P, os_pid)]],
    Spawners = [Pid || Pid <- maps:get(list_to_integer(os:getpid()), Table, []),
                       comm(Pid) =:= <<"erl_child_setup">>],
    Orphans = [Pid || S <- Spawners, Pid <- maps:get(S, Table, []),
                      not lists:member(Pid, Live)],
    case lists:append([tree(Pid, Table) || Pid <- Orphans]) of
        [] -> ok;
        Doomed ->
            Args = ["-TERM" | [integer_to_list(Pid) || Pid <- Doomed]],
            _ = catch erlang:open_port({spawn_executable, "/bin/sh"},
                    [{args, ["-c", "kill \"$@\" 2>/dev/null", "kill" | Args]}]),
            ok
    end.

tree(Pid, Table) ->
    [Pid | lists:append([tree(Child, Table) || Child <- maps:get(Pid, Table, [])])].

processes_by_parent() ->
    {ok, Entries} = file:list_dir("/proc"),
    lists:foldl(fun(Entry, Acc) ->
        case string:to_integer(Entry) of
            {Pid, []} ->
                case parent(Pid) of
                    {ok, Parent} -> maps:update_with(Parent, fun(L) -> [Pid | L] end, [Pid], Acc);
                    error -> Acc
                end;
            _ -> Acc
        end
    end, #{}, Entries).

parent(Pid) ->
    case file:read_file(["/proc/", integer_to_list(Pid), "/stat"]) of
        {ok, Stat} ->
            %% The command name is in parentheses and may hold spaces; the
            %% parent is the second field after it.
            [_, Rest] = string:split(Stat, <<")">>, trailing),
            case string:lexemes(Rest, " ") of
                [_State, Parent | _] -> {ok, binary_to_integer(Parent)};
                _ -> error
            end;
        {error, _} -> error
    end.

comm(Pid) ->
    case file:read_file(["/proc/", integer_to_list(Pid), "/comm"]) of
        {ok, Name} -> string:trim(Name);
        {error, _} -> <<>>
    end.

%% Pass the run's output on until it ends, and look at the run's processes
%% every tenth of a second while it goes: the most memory they held together,
%% and the reductions each had done when last seen. A process that lived
%% between two looks is missed, so the reductions are a lower bound. Commands
%% the run started are other OS processes and are not counted.
relay(Socket, Runner, Monitor, Leader, Stats, Started) ->
    Next = fun(S) -> relay(Socket, Runner, Monitor, Leader, S, Started) end,
    receive
        {glanty_emit, <<"task">>, Name} -> Next(Stats#{task => Name});
        {glanty_emit, Stream, Text} ->
            send(Socket, #{Stream => Text}),
            Next(Stats);
        {tcp, Socket, _} ->
            _ = inet:setopts(Socket, [{active, once}]),
            Next(Stats);
        {tcp_closed, Socket} ->
            Last = sample(Leader, Stats),
            abandon(Runner, Monitor),
            {1, Last#{abandoned => true}};
        {tcp_error, Socket, _} ->
            Last = sample(Leader, Stats),
            abandon(Runner, Monitor),
            {1, Last#{abandoned => true}};
        {'DOWN', Monitor, process, Runner, {glanty_done, Status}} ->
            send(Socket, #{<<"x">> => Status}),
            {Status, sample(Leader, Stats)};
        {'DOWN', Monitor, process, Runner, Reason} ->
            send(Socket, #{<<"e">> => describe({the_run_crashed, Reason})}),
            send(Socket, #{<<"x">> => 1}),
            {1, sample(Leader, Stats)}
    after 100 -> Next(sample(Leader, Stats))
    end.

sample(Leader, Stats = #{peak := Peak, seen := Seen}) ->
    Infos = [{P, Info} || P <- erlang:processes(),
                          erlang:process_info(P, group_leader) =:= {group_leader, Leader},
                          {memory, _} = M <- [erlang:process_info(P, memory)],
                          Info <- [{M, erlang:process_info(P, reductions)}]],
    Memory = lists:sum([Bytes || {_, {{memory, Bytes}, _}} <- Infos]),
    Reductions = maps:from_list([{P, R} || {P, {_, {reductions, R}}} <- Infos]),
    Stats#{peak => max(Peak, Memory), seen => maps:merge(Seen, Reductions)}.

%% The client is gone: kill the run. Its turns, tools and shell commands are
%% linked to it and go too. A keeper it borrowed is not, and stays.
abandon(Runner, Monitor) ->
    exit(Runner, kill),
    receive {'DOWN', Monitor, process, Runner, _} -> ok
    after 5000 -> ok
    end.

send(Socket, Map) ->
    _ = gen_tcp:send(Socket, [json:encode(Map), $\n]),
    ok.

describe(Reason) ->
    unicode:characters_to_binary(io_lib:format("~0p", [Reason])).

%% The numeric user id this VM runs as, from /proc; "" when it cannot be told.
uid() ->
    case file:read_file("/proc/self/status") of
        {ok, Status} ->
            case re:run(Status, <<"\nUid:\\s+([0-9]+)">>, [{capture, [1], binary}]) of
                {match, [Uid]} -> Uid;
                nomatch -> <<>>
            end;
        {error, _} -> <<>>
    end.

cwd() ->
    case file:get_cwd() of
        {ok, Dir} -> unicode:characters_to_binary(Dir);
        {error, _} -> <<>>
    end.

%% Keepers of task conversations, kept across runs. The table belongs to the
%% listener and lives as long as it does.
registry_lookup(Name) ->
    case ets:lookup(?TABLE, Name) of
        [{_, Keeper}] -> {ok, Keeper};
        [] -> {error, nil}
    end.

%% A keeper is started from inside a run, and so in the run's group. Once it is
%% kept, it belongs to the listener's group instead, so the end of the run
%% that started it does not stop it.
registry_insert_new(Name, Keeper, Pid) ->
    case ets:insert_new(?TABLE, {Name, Keeper}) of
        true ->
            [{_, Leader}] = ets:lookup(?TABLE, '$leader'),
            group_leader(Leader, Pid),
            true;
        false -> false
    end.

registry_delete(Name) ->
    ets:delete(?TABLE, Name),
    nil.
