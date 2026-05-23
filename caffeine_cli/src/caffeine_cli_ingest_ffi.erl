%% Erlang FFI for interactive stdin prompting used by `caffeine ingest`.
%%
%% `io:get_line/1` returns either a binary/charlist of the line read
%% (with trailing newline), the atom `eof`, or `{error, Reason}`. We
%% normalize all three into a binary so the Gleam caller can treat the
%% result as a plain String.
-module(caffeine_cli_ingest_ffi).

-export([prompt/1]).

prompt(Question) ->
    case io:get_line(unicode:characters_to_binary(Question)) of
        eof -> <<"">>;
        {error, _} -> <<"">>;
        Data when is_list(Data) -> unicode:characters_to_binary(Data);
        Data when is_binary(Data) -> Data
    end.
