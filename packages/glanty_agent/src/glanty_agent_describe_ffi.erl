-module(glanty_agent_describe_ffi).
-export([version/0, build/0]).

%% The version in gleam.toml, as the compiled .app file records it. Loading the
%% application description starts nothing.
version() ->
    _ = application:load(glanty_agent),
    case application:get_key(glanty_agent, vsn) of
        {ok, Vsn} -> {ok, unicode:characters_to_binary(Vsn)};
        undefined -> {error, nil}
    end.

%% A fingerprint of the compiled glanty modules: the MD5 of each module's
%% .beam, hashed together and cut to twelve hex digits. Two builds from the same
%% source agree; a build with any glanty module changed does not. Read from the
%% files with beam_lib, so no module is loaded for it.
build() ->
    Apps = [glanty, glanty_value, glanty_llm, glanty_mcp, glanty_connectors,
            glanty_otp, glanty_agent],
    Sums = lists:flatmap(fun module_sums/1, Apps),
    case Sums of
        [] -> {error, nil};
        _ ->
            Hex = binary:encode_hex(erlang:md5(lists:sort(Sums))),
            {ok, string:lowercase(binary:part(Hex, 0, 12))}
    end.

module_sums(App) ->
    _ = application:load(App),
    case application:get_key(App, modules) of
        {ok, Modules} -> lists:filtermap(fun module_sum/1, Modules);
        undefined -> []
    end.

module_sum(Module) ->
    case code:which(Module) of
        Path when is_list(Path) ->
            case beam_lib:md5(Path) of
                {ok, {_, Md5}} -> {true, Md5};
                _ -> false
            end;
        _ -> false
    end.
