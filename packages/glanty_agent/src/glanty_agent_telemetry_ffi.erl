-module(glanty_agent_telemetry_ffi).
-export([add/4, monotonic_ms/0, system_ms/0, serve/2, render/0, stderr_identity/0,
         vm_stats/0, top_processes/1, set_label/1, every/2, start_ticker/2,
         watch_errors/1]).
%% The logger handler callback.
-export([log/2]).
-include_lib("kernel/include/file.hrl").

%% Counters live in one public ETS table, so any process (a turn, a tool
%% running in the background, a keeper) can add to them without a message
%% round trip. The table needs an owner that outlives those processes; it is a
%% process of its own that does nothing else.
-define(TABLE, glanty_metrics).

table() ->
    case ets:whereis(?TABLE) of
        undefined -> start_owner(), wait_for_table(50);
        _ -> ok
    end.

start_owner() ->
    Parent = self(),
    spawn(fun() ->
        try ets:new(?TABLE, [named_table, public, set, {write_concurrency, true}]) of
            _ -> Parent ! {?TABLE, ready}, receive stop -> ok end
        catch
            error:badarg -> Parent ! {?TABLE, ready}
        end
    end),
    receive {?TABLE, ready} -> ok after 1000 -> ok end.

wait_for_table(0) -> ok;
wait_for_table(N) ->
    case ets:whereis(?TABLE) of
        undefined -> timer:sleep(1), wait_for_table(N - 1);
        _ -> ok
    end.

%% Kind is <<"counter">> (a plain count) or <<"seconds">> (a sum of
%% durations, stored in microseconds). Value is an integer.
add(Kind, Name, Labels, Value) ->
    table(),
    Key = {Kind, Name, lists:sort(Labels)},
    try ets:update_counter(?TABLE, Key, {2, Value}, {Key, 0}) of
        _ -> nil
    catch
        error:badarg -> nil
    end.

monotonic_ms() -> erlang:monotonic_time(millisecond).

system_ms() -> erlang:system_time(millisecond).

%% --- /metrics -----------------------------------------------------------------

%% Listen on Ip:Port and answer GET /metrics in the Prometheus text format.
%%
%% The acceptor is linked to the caller and registered, so it lives as long
%% as whoever started it (the telemetry child of the supervision tree) and a
%% second call while it runs does nothing: the bot calls this too when it
%% starts, and a bot restarted by its supervisor must not listen twice.
serve(Ip, Port) ->
    case whereis(glanty_metrics_http) of
        undefined -> listen(Ip, Port);
        _ -> {ok, nil}
    end.

listen(Ip, Port) ->
    case inet:parse_address(binary_to_list(Ip)) of
        {error, _} -> {error, <<"not an IP address: ", Ip/binary>>};
        {ok, Address} ->
            Options = [binary, {packet, raw}, {active, false},
                       {reuseaddr, true}, {ip, Address}],
            case gen_tcp:listen(Port, Options) of
                {ok, Listen} ->
                    Acceptor = spawn_link(fun() -> accept(Listen) end),
                    ok = gen_tcp:controlling_process(Listen, Acceptor),
                    true = register(glanty_metrics_http, Acceptor),
                    {ok, nil};
                {error, Reason} ->
                    {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
            end
    end.

accept(Listen) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            Handler = spawn(fun() -> receive go -> answer(Socket) end end),
            ok = gen_tcp:controlling_process(Socket, Handler),
            Handler ! go,
            accept(Listen);
        {error, closed} -> ok;
        {error, _} -> accept(Listen)
    end.

answer(Socket) ->
    case read_head(Socket, <<>>) of
        {ok, Head} ->
            {Status, Body} = case Head of
                <<"GET /metrics", _/binary>> -> {<<"200 OK">>, render()};
                <<"GET / ", _/binary>> -> {<<"200 OK">>, <<"glanty: see /metrics\n">>};
                _ -> {<<"404 Not Found">>, <<"not found\n">>}
            end,
            gen_tcp:send(Socket, [<<"HTTP/1.1 ">>, Status,
                <<"\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: ">>,
                integer_to_binary(iolist_size(Body)),
                <<"\r\nConnection: close\r\n\r\n">>, Body]);
        error -> ok
    end,
    gen_tcp:close(Socket).

read_head(Socket, Seen) ->
    case binary:match(Seen, <<"\r\n\r\n">>) of
        {_, _} -> {ok, Seen};
        nomatch when byte_size(Seen) > 8192 -> error;
        nomatch ->
            case gen_tcp:recv(Socket, 0, 5000) of
                {ok, More} -> read_head(Socket, <<Seen/binary, More/binary>>);
                {error, _} -> error
            end
    end.

render() ->
    table(),
    iolist_to_binary([render_vm(), render_table()]).

render_vm() ->
    {Uptime, _} = erlang:statistics(wall_clock),
    {Reductions, _} = erlang:statistics(reductions),
    {GCs, Reclaimed, _} = erlang:statistics(garbage_collection),
    {{input, In}, {output, Out}} = erlang:statistics(io),
    Memory = [line(<<"erlang_vm_memory_bytes">>, [{<<"kind">>, atom_to_binary(Kind)}], Bytes)
              || {Kind, Bytes} <- erlang:memory()],
    [<<"# TYPE erlang_vm_memory_bytes gauge\n">>, Memory,
     gauge(<<"erlang_vm_process_count">>, erlang:system_info(process_count)),
     gauge(<<"erlang_vm_port_count">>, erlang:system_info(port_count)),
     gauge(<<"erlang_vm_ets_table_count">>, length(ets:all())),
     gauge(<<"erlang_vm_run_queue">>, erlang:statistics(total_run_queue_lengths)),
     gauge(<<"erlang_vm_uptime_seconds">>, Uptime div 1000),
     counter(<<"erlang_vm_reductions_total">>, Reductions),
     counter(<<"erlang_vm_gc_runs_total">>, GCs),
     counter(<<"erlang_vm_gc_reclaimed_bytes_total">>, Reclaimed),
     counter(<<"erlang_vm_io_input_bytes_total">>, In),
     counter(<<"erlang_vm_io_output_bytes_total">>, Out),
     largest_processes()].

%% The five processes holding the most memory, by what started them. A
%% conversation's keeper holding a long history shows up here.
largest_processes() ->
    Sized = lists:filtermap(fun(Pid) ->
        case info(Pid, [memory, registered_name, current_function, message_queue_len]) of
            undefined -> false;
            Info -> {true, Info}
        end
    end, erlang:processes()),
    Top = lists:sublist(lists:reverse(lists:keysort(2,
        [{Info, proplists:get_value(memory, Info)} || Info <- Sized])), 5),
    [<<"# TYPE erlang_vm_top_process_memory_bytes gauge\n">>,
     [line(<<"erlang_vm_top_process_memory_bytes">>,
           [{<<"rank">>, integer_to_binary(Rank)}, {<<"process">>, describe(Info)}], Bytes)
      || {Rank, {Info, Bytes}} <- lists:zip(lists:seq(1, length(Top)), Top)],
     <<"# TYPE erlang_vm_top_process_queue_length gauge\n">>,
     [line(<<"erlang_vm_top_process_queue_length">>,
           [{<<"rank">>, integer_to_binary(Rank)}, {<<"process">>, describe(Info)}],
           proplists:get_value(message_queue_len, Info))
      || {Rank, {Info, _}} <- lists:zip(lists:seq(1, length(Top)), Top)]].

%% process_info with the pid kept alongside, so describe can ask for a label.
info(Pid, Keys) ->
    case erlang:process_info(Pid, Keys) of
        undefined -> undefined;
        Info -> [{pid, Pid} | Info]
    end.

%% A process by its label (set_label/1: a keeper says whose conversation it
%% holds), else its registered name, else the function it is in. The function
%% alone says little: every idle keeper is in erlang:hibernate/3.
describe(Info) ->
    Label = case proplists:get_value(pid, Info) of
        undefined -> undefined;
        Pid -> proc_lib:get_label(Pid)
    end,
    case {Label, proplists:get_value(registered_name, Info)} of
        {Text, _} when is_binary(Text) -> Text;
        {_, Name} when is_atom(Name), Name =/= [] -> atom_to_binary(Name);
        _ ->
            {M, F, A} = proplists:get_value(current_function, Info),
            iolist_to_binary(io_lib:format("~s:~s/~b", [M, F, A]))
    end.

%% Name this process in the metrics and the log.
set_label(Text) ->
    proc_lib:set_label(Text),
    nil.

%% The N processes holding the most memory: name, bytes, mailbox length and
%% reductions so far.
top_processes(N) ->
    Sized = lists:filtermap(fun(Pid) ->
        case info(Pid, [memory, message_queue_len, reductions, registered_name, current_function]) of
            undefined -> false;
            Info -> {true, {proplists:get_value(memory, Info), Info}}
        end
    end, erlang:processes()),
    Top = lists:sublist(lists:reverse(lists:keysort(1, Sized)), N),
    [{describe(Info), Bytes, proplists:get_value(message_queue_len, Info),
      proplists:get_value(reductions, Info)} || {Bytes, Info} <- Top].

%% The VM's resident set as the kernel counts it: what erlang:memory/0 cannot
%% see, such as allocator overhead and memory not yet returned to the system.
rss_bytes() ->
    case file:read_file("/proc/self/status") of
        {ok, Status} ->
            case re:run(Status, <<"\nVmRSS:\\s+([0-9]+) kB">>, [{capture, [1], binary}]) of
                {match, [Kb]} -> binary_to_integer(Kb) * 1024;
                nomatch -> 0
            end;
        {error, _} -> 0
    end.

render_table() ->
    Rows = lists:sort(ets:tab2list(?TABLE)),
    [row(Row) || Row <- Rows].

row({{<<"counter">>, Name, Labels}, Value}) ->
    line(Name, Labels, Value);
row({{<<"seconds">>, Name, Labels}, Micros}) ->
    [Name, <<"_seconds_sum">>, labels(Labels), <<" ">>,
     float_to_binary(Micros / 1000000, [{decimals, 6}, compact]), <<"\n">>];
row(_) -> [].

gauge(Name, Value) -> [<<"# TYPE ">>, Name, <<" gauge\n">>, line(Name, [], Value)].
counter(Name, Value) -> [<<"# TYPE ">>, Name, <<" counter\n">>, line(Name, [], Value)].

line(Name, Labels, Value) ->
    [Name, labels(Labels), <<" ">>, integer_to_binary(Value), <<"\n">>].

labels([]) -> <<>>;
labels(Labels) ->
    Pairs = [[Key, <<"=\"">>, escape(Value), <<"\"">>] || {Key, Value} <- Labels],
    [<<"{">>, lists:join(<<",">>, Pairs), <<"}">>].

escape(Value) ->
    lists:foldl(fun({From, To}, Acc) -> binary:replace(Acc, From, To, [global]) end,
                Value, [{<<"\\">>, <<"\\\\">>}, {<<"\"">>, <<"\\\"">>}, {<<"\n">>, <<"\\n">>}]).

%% "<device>:<inode>" of the file stderr is, in the form systemd writes into
%% JOURNAL_STREAM, or "" when it cannot be told (not Linux, say).
stderr_identity() ->
    case file:read_file_info("/proc/self/fd/2", [{time, posix}]) of
        {ok, Info} ->
            #file_info{major_device = Device, inode = Inode} = Info,
            iolist_to_binary([integer_to_binary(Device), ":", integer_to_binary(Inode)]);
        {error, _} -> <<>>
    end.

%% --- What goes into the log on its own -----------------------------------------

%% The numbers a `vm_stats` event carries: what /metrics shows of the VM, for
%% when nobody scrapes it. The process with the longest mailbox is named,
%% because a mailbox that only grows is the usual way a BEAM program dies.
vm_stats() ->
    {Uptime, _} = erlang:statistics(wall_clock),
    {Longest, Queue} = longest_queue(),
    {[{<<"process_count">>, erlang:system_info(process_count)},
      {<<"process_limit">>, erlang:system_info(process_limit)},
      {<<"port_count">>, erlang:system_info(port_count)},
      {<<"ets_table_count">>, length(ets:all())},
      {<<"run_queue">>, erlang:statistics(total_run_queue_lengths)},
      {<<"memory_total_bytes">>, erlang:memory(total)},
      {<<"memory_processes_bytes">>, erlang:memory(processes)},
      {<<"memory_binary_bytes">>, erlang:memory(binary)},
      {<<"memory_ets_bytes">>, erlang:memory(ets)},
      {<<"rss_bytes">>, rss_bytes()},
      {<<"uptime_seconds">>, Uptime div 1000},
      {<<"longest_queue">>, Queue}],
     Longest}.

longest_queue() ->
    lists:foldl(fun(Pid, {_, Best} = Acc) ->
        case info(Pid, [message_queue_len, registered_name, current_function]) of
            undefined -> Acc;
            Info ->
                case proplists:get_value(message_queue_len, Info) of
                    Len when Len > Best -> {describe(Info), Len};
                    _ -> Acc
                end
        end
    end, {<<>>, 0}, erlang:processes()).

%% `every` for the vm_stats event: linked to the caller and registered, so
%% that, like `serve`, it lives as long as its starter and is started once.
start_ticker(Milliseconds, Work) ->
    case whereis(glanty_vm_stats) of
        undefined ->
            Ticker = spawn_link(fun() -> tick(Milliseconds, Work) end),
            true = register(glanty_vm_stats, Ticker),
            nil;
        _ -> nil
    end.

%% Call Work every Milliseconds, from a process of its own, for as long as the
%% VM runs. A Work that crashes is tried again next time.
every(Milliseconds, Work) ->
    spawn(fun() -> tick(Milliseconds, Work) end),
    nil.

tick(Milliseconds, Work) ->
    receive after Milliseconds -> ok end,
    try Work() catch _:_ -> ok end,
    tick(Milliseconds, Work).

%% Hand every log event at error level or worse to Report(Level, Text): the
%% crash of a process nobody was linked to, a supervisor giving up, anything
%% OTP itself writes. Installed once; a second call keeps the first handler.
watch_errors(Report) ->
    Config = #{level => error, config => #{report => Report}},
    _ = logger:add_handler(glanty_errors, ?MODULE, Config),
    nil.

%% The logger calls this in the process that logged. It must not crash, or the
%% logger removes the handler.
log(#{level := Level} = Event, #{config := #{report := Report}}) ->
    try
        Text = logger_formatter:format(Event, #{single_line => true, template => [msg]}),
        Report(atom_to_binary(Level), unicode:characters_to_binary(Text))
    catch _:_ -> ok
    end,
    ok;
log(_, _) -> ok.
