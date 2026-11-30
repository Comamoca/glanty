-module(telemetry_test_ffi).
-export([get/3, log_error/1]).

get(Ip, Port, Path) ->
    {ok, Address} = inet:parse_address(binary_to_list(Ip)),
    case gen_tcp:connect(Address, Port, [binary, {active, false}], 2000) of
        {ok, Socket} ->
            ok = gen_tcp:send(Socket, [<<"GET ">>, Path, <<" HTTP/1.1\r\nHost: x\r\n\r\n">>]),
            Body = read(Socket, <<>>),
            gen_tcp:close(Socket),
            {ok, Body};
        {error, _} -> {error, nil}
    end.

read(Socket, Seen) ->
    case gen_tcp:recv(Socket, 0, 2000) of
        {ok, More} -> read(Socket, <<Seen/binary, More/binary>>);
        {error, _} -> Seen
    end.

log_error(Text) ->
    logger:error("~ts", [Text]),
    nil.
