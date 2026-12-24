%% FFI for the Erlang target. Only called from glanty_llm/host.
-module(glanty_llm_ffi).
-export([send/4, send_stream/6, read_line/0]).

-define(CONNECT_TIMEOUT, 20000).
-define(TIMEOUT, 120000).

send(Method, Url, Headers, Body) ->
    ensure_started(),
    Target = binary_to_list(Url),
    Parsed = parse_headers(Headers),
    ContentType = content_type(Parsed),
    Request = request(method(Method), Target, Parsed, ContentType, Body),
    HttpOptions = [
        {timeout, ?TIMEOUT},
        {connect_timeout, ?CONNECT_TIMEOUT},
        {autoredirect, false},
        {ssl, tls_options(Target)}
    ],
    Options = [{body_format, binary}],
    try httpc:request(method(Method), Request, HttpOptions, Options, profile()) of
        {ok, {{_Version, Status, _Reason}, _ResponseHeaders, ResponseBody}} ->
            {Status, ResponseBody};
        {error, Reason} ->
            {0, reason(Reason)}
    catch
        Class:Caught -> {0, reason({Class, Caught})}
    end.

%% The callback receives complete UTF-8 lines and returns its updated Gleam
%% accumulator. Framing on bytes avoids splitting a multi-byte character.
send_stream(Method, Url, Headers, Body, State, OnChunk) ->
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
    Options = [{sync, false}, {stream, {self, once}}],
    try httpc:request(method(Method), Request, HttpOptions, Options, profile()) of
        {ok, RequestId} -> stream_start(RequestId, State, OnChunk);
        {error, Reason} -> {0, reason(Reason), State}
    catch
        Class:Caught -> {0, reason({Class, Caught}), State}
    end.

stream_start(RequestId, State, OnChunk) ->
    receive
        {http, {RequestId, stream_start, Headers, Pid}} ->
            IsSse = is_event_stream(Headers),
            stream_receive(RequestId, Pid, IsSse, <<>>, [], State, OnChunk);
        {http, {RequestId, {{_Version, Status, _Reason}, _Headers, Body}}} ->
            {Status, Body, State};
        {http, {RequestId, {error, Reason}}} ->
            {0, reason(Reason), State}
    after ?TIMEOUT ->
        httpc:cancel_request(RequestId),
        {0, <<"stream timed out">>, State}
    end.

stream_receive(RequestId, Pid, IsSse, Pending, BodyRev, State, OnChunk) ->
    httpc:stream_next(Pid),
    receive
        {http, {RequestId, stream, Part}} when IsSse ->
            {Rest, NextState} = emit_lines(<<Pending/binary, Part/binary>>, State, OnChunk),
            stream_receive(RequestId, Pid, IsSse, Rest, BodyRev, NextState, OnChunk);
        {http, {RequestId, stream, Part}} ->
            stream_receive(RequestId, Pid, IsSse, Pending, [Part | BodyRev], State, OnChunk);
        {http, {RequestId, stream_end, _Headers}} when IsSse ->
            NextState = case Pending of
                <<>> -> State;
                _ -> OnChunk(State, Pending)
            end,
            {200, <<>>, NextState};
        {http, {RequestId, stream_end, _Headers}} ->
            {200, iolist_to_binary(lists:reverse(BodyRev)), State};
        {http, {RequestId, {error, Reason}}} ->
            {0, reason(Reason), State}
    after ?TIMEOUT ->
        httpc:cancel_request(RequestId),
        {0, <<"stream timed out">>, State}
    end.

emit_lines(Bytes, State, OnChunk) ->
    Parts = binary:split(Bytes, <<"\n">>, [global]),
    Rev = lists:reverse(Parts),
    [Rest | CompleteRev] = Rev,
    Complete = iolist_to_binary([[Line, <<"\n">>] || Line <- lists:reverse(CompleteRev)]),
    case Complete of
        <<>> -> {Rest, State};
        _ -> {Rest, OnChunk(State, Complete)}
    end.

is_event_stream(Headers) ->
    lists:any(fun({Name, Value}) ->
        string:lowercase(binary_to_list(iolist_to_binary(Name))) =:= "content-type" andalso
        binary:match(
            unicode:characters_to_binary(string:lowercase(binary_to_list(iolist_to_binary(Value)))),
            <<"text/event-stream">>
        ) =/= nomatch
    end, Headers).

read_line() ->
    case io:get_line("") of
        eof -> <<0>>;
        Line -> unicode:characters_to_binary(string:trim(Line, trailing, "\n"))
    end.

%% Both applications are started on demand and this is called on every request,
%% so it has to stay idempotent.
ensure_started() ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(ssl),
    ok.

%% Every request goes through an httpc profile of its own, set so that a
%% request never waits behind another one.
%%
%% httpc keeps persistent connections per host and port, and by default hands
%% a new request to a connection that is still busy, as long as fewer than
%% `max_keep_alive_length` (5) requests are queued on it. The request is then
%% sent only after the one in front has been answered. Turns run side by side,
%% and the requests in front are slow ones: a Telegram long poll holds its
%% connection for up to `GLANTY_TELEGRAM_POLL_SECONDS`, and a model call for as
%% long as the model takes. An answer sent while the bot polled waited for the
%% poll to end, and a second turn's model call waited for the first turn's.
%%
%% With `max_keep_alive_length` at 0 only an idle connection is reused, and a
%% request that finds none opens a connection of its own. `max_sessions` bounds
%% how many of those stay open for reuse; past it a request still gets a fresh
%% connection, which is closed after its answer.
-define(PROFILE, glanty_llm).
-define(MAX_SESSIONS, 16).

profile() ->
    case persistent_term:get({?MODULE, profile}, false) of
        true -> ?PROFILE;
        false -> start_profile()
    end.

%% Safe to run more than once, from more than one process: starting a running
%% profile is answered `already_started`, and setting the same options again
%% changes nothing.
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
method(<<"PATCH">>) -> patch;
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

%% Certificate verification is requested explicitly rather than relying on the
%% default, which has changed between OTP releases.
tls_options(Url) ->
    Host = host(Url),
    [
        {verify, verify_peer},
        {cacerts, public_key:cacerts_get()},
        {depth, 5},
        {server_name_indication, Host},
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

%% httpc takes `{Url, Headers}` for a GET and refuses the four-tuple that carries
%% a body, answering `invalid_request`. Everything before connectors was a POST,
%% so only a GET ever hit this.
request(get, Target, Headers, _ContentType, _Body) -> {Target, Headers};
request(_Method, Target, Headers, ContentType, Body) -> {Target, Headers, ContentType, Body}.
