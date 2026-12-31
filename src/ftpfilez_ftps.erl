%% @doc Place a data file on a FTP(S) server, list home directory, or fetch a file.
%% The fetched file can be streamed.
%% @author Marc Worrell
%% @copyright Copyright 2022-2026 Marc Worrell
%% @end

%% Copyright 2022-2026 Marc Worrell
%%
%% Licensed under the Apache License, Version 2.0 (the "License");
%% you may not use this file except in compliance with the License.
%% You may obtain a copy of the License at
%%
%%     http://www.apache.org/licenses/LICENSE-2.0
%%
%% Unless required by applicable law or agreed to in writing, software
%% distributed under the License is distributed on an "AS IS" BASIS,
%% WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
%% See the License for the specific language governing permissions and
%% limitations under the License.

-module(ftpfilez_ftps).

-export([
    list/1,
    list/2,
    stat/2,
    stream_path/3,
    upload/3,
    mkdir/2,
    download/2,
    stream/3,
    delete/2,

    connect/1,
    reauthenticate/2,
    prepare/2,
    healthy/1,
    close/1
]).

% Testing
-export([
    vsftpd_tls/2
]).

-include_lib("kernel/include/logger.hrl").

-define(BLOCK_SIZE, 65536).

-type config() :: #{
    host := string() | binary(),
    port => pos_integer(),
    username => string() | binary(),
    password => string() | binary(),
    tls => boolean(),
    tls_options => list()
}.
-export_type([ config/0 ]).

-spec list(Config) -> Result when
    Config :: config(),
    Result :: {ok, list(binary())} | {error, term()}.
list(Cfg) ->
    Fun = fun(Pid) ->
        parse_dir(ftp:nlist(Pid))
    end,
    do_ftp(Cfg, Fun).

%% @doc List a remote directory without changing the pool's base directory.
%% Results may be basenames or paths, depending on the server's NLST format.
-spec list(config(), binary()) -> {ok, [binary()]} | {error, term()}.
list(Cfg, Directory) ->
    do_ftp(Cfg, fun(Pid) ->
        case ftp:nlist(Pid, to_list(Directory)) of
            {ok, Names} ->
                Lines = binary:split(list_to_binary(Names), [<<"\r">>, <<"\n">>], [global, trim_all]),
                {ok, Lines -- [<<".">>, <<"..">>]};
            Error -> Error
        end
    end).

%% @doc Read file size in bytes and the UTC MDTM timestamp, or identify
%% a directory. Requires binary transfer mode and SIZE/MDTM support.
-spec stat(config(), binary()) -> {ok, map()} | {error, term()}.
stat(Cfg, Path) ->
    case binary:match(Path, [<<0>>, <<"\r">>, <<"\n">>]) of
        nomatch -> do_ftp(Cfg, fun(Pid) -> file_info(Pid, Path) end);
        _ -> {error, efnamena}
    end.

file_info(Pid, Path) ->
    case ftp:type(Pid, binary) of
        ok ->
            case metadata(Pid, <<"SIZE ">>, Path) of
                {ok, Bytes} ->
                    case metadata(Pid, <<"MDTM ">>, Path) of
                        {ok, Modified} ->
                            try
                                {ok, #{type => regular, size => binary_to_integer(Bytes), mtime => Modified}}
                            catch error:badarg -> {error, invalid_size} end;
                        Error -> Error
                    end;
                {error, epath} ->
                    case ftp:cd(Pid, to_list(Path)) of
                        ok -> {ok, #{type => directory}};
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

metadata(Pid, Command, Path) ->
    %% OTP formats raw quote commands with io_lib:format/2.
    Escaped = binary:replace(Path, <<"~">>, <<"~~">>, [global]),
    case ftp:quote(Pid, to_list(<<Command/binary, Escaped/binary>>)) of
        ["213 " ++ Value] -> {ok, list_to_binary(Value)};
        ["550 " ++ _] -> {error, epath};
        _ -> {error, metadata_unavailable}
    end.

-spec upload(Config, Filename, Data) -> Result when
    Config :: config(),
    Filename :: binary() | string(),
    Data :: binary() | {file, file:filename_all()},
    Result :: ok | {error, term()}.
upload(Cfg, Filename, Data) when is_binary(Data) ->
    Fun = fun(Pid) ->
        {Directory, Basename} = split_filename(to_bin(Filename)),
        case ensure_directory(Pid, Directory) of
            ok ->
                ftp:send_bin(Pid, Data, to_list(Basename));
            {error, _} = Error ->
                Error
        end
    end,
    do_ftp(Cfg, Fun);
upload(Cfg, Filename, {file, LocalFile}) ->
    Fun = fun(Pid) ->
        {Directory, Basename} = split_filename(to_bin(Filename)),
        case ensure_directory(Pid, Directory) of
            ok ->
                case ftp:send_chunk_start(Pid, to_list(Basename)) of
                    ok ->
                        case send_file_data(Pid, {file, LocalFile}) of
                            ok ->
                                ftp:send_chunk_end(Pid);
                            {error, _} = Error ->
                                Error
                        end;
                    {error, _} = Error ->
                        Error
                end;
            {error, _} = Error ->
                Error
        end
    end,
    do_ftp(Cfg, Fun).

-spec mkdir(Config, Directory) -> Result when
    Config :: config(),
    Directory :: binary() | string(),
    Result :: ok | {error, term()}.
mkdir(Cfg, Directory) ->
    Fun = fun(Pid) ->
        case binary:split(to_bin(Directory), <<"/">>, [ global, trim_all ]) of
            [] ->
                ok;
            DirList ->
                ensure_directory(Pid, DirList)
        end
    end,
    do_ftp(Cfg, Fun).

-spec download(Config, Filename) -> Result when
    Config :: config(),
    Filename :: binary() | string(),
    Result :: {ok, binary()} | {error, term()}.
download(Cfg, Filename) ->
    Fun = fun(Pid) ->
        {Directory, Basename} = split_filename(to_bin(Filename)),
        Path = join(Directory ++ [ Basename ]),
        ftp:recv_bin(Pid, to_list(Path))
    end,
    do_ftp(Cfg, Fun).

-spec stream(Config, Filename, StreamFun) -> Result when
    Config :: config(),
    Filename :: binary() | string(),
    StreamFun :: ftpfilez:stream_fun() | {any(), pid()},
    Result :: ok | {error, term()}.
stream(Cfg, Filename, StreamFun) ->
    {Directory, Basename} = split_filename(to_bin(Filename)),
    stream_path(Cfg, join(Directory ++ [ Basename ]), StreamFun).

%% @doc Stream a path verbatim, preserving an absolute server path.
-spec stream_path(config(), binary(), ftpfilez:stream_fun() | {any(), pid()}) ->
    ok | {error, term()}.
stream_path(Cfg, Path, StreamFun) ->
    Fun = fun(Pid, Relay) ->
        ok = ftp:type(Pid, binary),
        case ftp:recv_chunk_start(Pid, to_list(Path)) of
            ok ->
                Relay(stream_start),
                stream_loop(Pid, Relay);
            {error, _} = Error ->
                Error
        end
    end,
    Callback = fun
        (stream_start) -> start_fun(StreamFun);
        (eof) -> eof_fun(StreamFun);
        (Data) -> call_fun(StreamFun, Data)
    end,
    case ftpfilez_pool:run(Cfg, Fun, Callback) of
        ok ->
            ok;
        {error, _} = Error ->
            error_fun(StreamFun, Error),
            Error
    end.

-spec delete(Config, Filename) -> Result when
    Config :: config(),
    Filename :: binary() | string(),
    Result :: ok | {error, term()}.
delete(Cfg, Filename) ->
    Fun = fun(Pid) ->
        {Directory, Basename} = split_filename(to_bin(Filename)),
        Path = join(Directory ++ [ Basename ]),
        ftp:delete(Pid, to_list(Path))
    end,
    do_ftp(Cfg, Fun).

join(L) ->
    iolist_to_binary(lists:join($/, L)).

ensure_directory(_Pid, []) ->
    ok;
ensure_directory(Pid, DirList) ->
    Directory = iolist_to_binary(lists:join($/, DirList)),
    case ftp:cd(Pid, unicode:characters_to_list(Directory)) of
        ok ->
            ok;
        {error, epath} ->
            recursive_mkdir(Pid, DirList);
        {error, _} = Error ->
            Error
    end.

recursive_mkdir(_Pid, []) ->
    ok;
recursive_mkdir(Pid, [Dir|Rest]) ->
    Dir1 = unicode:characters_to_list(Dir),
    case ftp:cd(Pid, Dir1) of
        ok ->
            recursive_mkdir(Pid, Rest);
        {error, epath} ->
            case ftp:mkdir(Pid, Dir1) of
                ok ->
                    ok = ftp:cd(Pid, Dir1),
                    recursive_mkdir(Pid, Rest);
                {error, _} = Error ->
                    Error
            end;
        {error, _} = Error ->
            Error
    end.

send_file_data(Pid, PD) ->
    case read_file_data(PD) of
        {ok, Data, PD1} ->
            case ftp:send_chunk(Pid, Data) of
                ok ->
                    send_file_data(Pid, PD1);
                {error, _} = Error ->
                    Error
            end;
        eof ->
            ok
    end.

read_file_data({file, Filename}) ->
    case file:open(Filename, [read,binary]) of
        {ok, FD} ->
            read_file_data({fd, FD});
        {error, _} = Error ->
            Error
    end;
read_file_data({fd, FD}) ->
    case file:read(FD, ?BLOCK_SIZE) of
        eof ->
            file:close(FD),
            eof;
        {ok, Data} ->
            {ok, Data, {fd, FD}}
    end.

do_ftp(Cfg, Fun) ->
    ftpfilez_pool:run(Cfg, Fun).

%% @doc Open and authenticate an FTP connection for a connection worker.
%% The calling process becomes the connection owner.
-spec connect(Config) -> Result when
    Config :: config(),
    Result :: {ok, pid(), string()} | {error, term()}.
connect(#{ host := Host } = Cfg) ->
    Port = case maps:get(port, Cfg, 21) of
        undefined -> 21;
        P when is_integer(P) -> P
    end,
    Username = to_list(maps:get(username, Cfg, "anonymous")),
    Password = to_list(maps:get(password, Cfg, "")),
    Options = [
        % {verbose, true},
        {ftp_extension, true},
        {mode, passive},
        {port, Port}
    ] ++ tls_connect_options(Host, Port, Cfg),
    case ftpfilez_backoff:lookup(Host, Port, Username, Password) of
        {error, _} = Error ->
            Error;
        none ->
            do_ftp_connect(Host, Port, Username, Password, Options)
    end.

do_ftp_connect(Host, Port, Username, Password, Options) ->
    case ftp:open(to_list(Host), Options) of
        {ok, Pid} ->
            case ftp:user(Pid, Username, Password) of
                ok ->
                    connection_ready(Pid, Host, Port, Username, Password);
                {error, Reason} = Error ->
                    close(Pid),
                    ftpfilez_backoff:remember(Host, Port, Username, Password, Error),
                    ?LOG_ERROR(#{
                        text => <<"FTP user login gave error">>,
                        in => ftpfilez,
                        result => error,
                        reason => Reason,
                        username => Username,
                        host => Host
                    }),
                    Error
            end;
        {error, Reason} = Error ->
            ftpfilez_backoff:remember(Host, Port, Username, Password, Error),
            ?LOG_ERROR(#{
                text => <<"FTP connect gave error">>,
                in => ftpfilez,
                result => error,
                reason => Reason,
                host => Host
            }),
            Error
    end.

tls_connect_options(Host, Port, Cfg) ->
    case maps:get(tls, Cfg, true) of
        true ->
            [
                {tls, vsftpd_tls(Host, Cfg)},
                {tls_ctrl_session_reuse, true},
                {tls_sec_method, case Port of 990 -> ftps; _ -> ftpes end}
            ];
        false ->
            []
    end.

connection_ready(Pid, Host, Port, Username, Password) ->
    case ftp:pwd(Pid) of
        {ok, BaseDirectory} ->
            ftpfilez_backoff:forget(Host, Port, Username, Password),
            {ok, Pid, BaseDirectory};
        {error, Reason} = Error ->
            close(Pid),
            ftpfilez_backoff:remember(Host, Port, Username, Password, Error),
            ?LOG_ERROR(#{
                text => <<"FTP connection health check gave error">>,
                in => ftpfilez,
                result => error,
                reason => Reason,
                host => Host
            }),
            Error
    end.

%% @doc Authenticate an existing control connection with new credentials.
%% Servers that support another USER command can switch accounts without a
%% new TCP/TLS connection. A failed switch is not cached as a connection error;
%% the connection worker will retry the credentials on a fresh connection.
-spec reauthenticate(pid(), Config) -> Result when
    Config :: config(),
    Result :: {ok, string()} | {error, term()}.
reauthenticate(Pid, #{host := Host} = Cfg) ->
    Port = case maps:get(port, Cfg, 21) of
        undefined -> 21;
        P when is_integer(P) -> P
    end,
    Username = to_list(maps:get(username, Cfg, "anonymous")),
    Password = to_list(maps:get(password, Cfg, "")),
    case ftpfilez_backoff:lookup(Host, Port, Username, Password) of
        {error, _} = Error ->
            Error;
        none ->
            do_reauthenticate(Pid, Host, Port, Username, Password)
    end.

do_reauthenticate(Pid, Host, Port, Username, Password) ->
    try ftp:user(Pid, Username, Password) of
        ok ->
            case ftp:pwd(Pid) of
                {ok, BaseDirectory} ->
                    ftpfilez_backoff:forget(Host, Port, Username, Password),
                    {ok, BaseDirectory};
                {error, _} = Error ->
                    Error
            end;
        {error, _} = Error ->
            Error
    catch
        exit:Reason ->
            {error, Reason}
    end.

%% @doc Check a connection and restore its initial server directory.
-spec prepare(pid(), string()) -> ok | {error, term()}.
prepare(Pid, BaseDirectory) ->
    try ftp:cd(Pid, BaseDirectory) of
        Result -> Result
    catch
        exit:Reason -> {error, Reason}
    end.

%% @doc Check whether the FTP control connection responds.
-spec healthy(pid()) -> boolean().
healthy(Pid) ->
    try ftp:pwd(Pid) of
        {ok, _} -> true;
        {error, _} -> false
    catch
        exit:_ -> false
    end.

%% @doc Close a pooled FTP connection.
-spec close(pid()) -> ok.
close(Pid) ->
    Monitor = erlang:monitor(process, Pid),
    catch ftp:close(Pid),
    receive
        {'DOWN', Monitor, process, Pid, _} ->
            ok
    after 2000 ->
        exit(Pid, kill),
        receive
            {'DOWN', Monitor, process, Pid, _} -> ok
        after 1000 ->
            erlang:demonitor(Monitor, [flush]),
            ok
        end
    end.


stream_loop(Pid, Fun) ->
    case ftp:recv_chunk(Pid) of
        ok ->
            eof_fun(Fun),
            ok;
        {ok, Bin} ->
            call_fun(Fun, Bin),
            stream_loop(Pid, Fun);
        {error, _} = Error ->
            Error
    end.


start_fun({Ref, Pid}) when is_pid(Pid) ->
    Pid ! {ftp, {Ref, stream_start, []}};
start_fun(Fun) ->
    call_fun(Fun, stream_start).

call_fun({M,F,A}, Arg) ->
    erlang:apply(M,F,A++[Arg]);
call_fun(Fun, Arg) when is_function(Fun) ->
    Fun(Arg);
call_fun(Pid, Arg) when is_pid(Pid) ->
    Pid ! {ftp, Arg};
call_fun({Ref, Pid}, Arg) when is_pid(Pid) ->
    Pid ! {ftp, {Ref, stream, Arg}}.

eof_fun({M,F,A}) ->
    erlang:apply(M,F,A++[eof]);
eof_fun(Fun) when is_function(Fun) ->
    Fun(eof);
eof_fun(Pid) when is_pid(Pid) ->
    Pid ! {ftp, eof};
eof_fun({Ref, Pid}) when is_pid(Pid) ->
    Pid ! {ftp, {Ref, stream_end, []}}.


error_fun({M,F,A}, Error) ->
    erlang:apply(M,F,A++[Error]);
error_fun(Fun, Error) when is_function(Fun) ->
    Fun(Error);
error_fun(Pid, Error) when is_pid(Pid) ->
    Pid ! {ftp, Error};
error_fun({Ref, Pid}, Error) when is_pid(Pid) ->
    Pid ! {ftp, {Ref, Error}}.


parse_dir({ok, L}) ->
    Lines = binary:split(unicode:characters_to_binary(L), [<<13>>, <<10>>], [global, trim_all]),
    {ok, Lines -- [ <<".">>, <<"..">> ]};
parse_dir({error, _} = E) ->
    E.

split_filename(Filename) ->
    Parts = binary:split(Filename, <<"/">>, [ global, trim_all ]),
    Basename = lists:last(Parts),
    Directory = lists:reverse(tl(lists:reverse(Parts))),
    {Directory, Basename}.

vsftpd_tls(Host, Cfg) ->
    %% Workaround for interoperability issues with vsftpd =< 3.0.2:
    %%
    %% vsftpd =< 3.0.2 does not support ECDHE ciphers and the ssl application
    %% removed ciphers with RSA key exchange from its default cipher list.
    %% To allow interoperability with old versions of vsftpd, cipher suites
    %% with RSA key exchange are appended to the default cipher list.
    All = ssl:cipher_suites(all, 'tlsv1.2'),
    Default = ssl:cipher_suites(default, 'tlsv1.2'),
    RSASuites = ssl:filter_cipher_suites(All, [
            {key_exchange, fun(rsa) -> true; (_) -> false end}
        ]),
    Suites = ssl:append_cipher_suites(RSASuites, Default),
    Options = [
        {ciphers, Suites},
        {reuse_sessions, true},
        %% vsftpd =< 3.0.3 gets upset with anything later than tlsv1.2
        {versions,['tlsv1.2']}
    ],
    SSLOptions = tls_options(Host, Cfg),
    SSLOptions1 = lists:foldl(
        fun(K, Acc) -> proplists:delete(K, Acc) end,
        SSLOptions,
        proplists:get_keys(Options)),
    Options ++ SSLOptions1.

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L;
to_list(undefined) -> "".

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(undefined) -> "".

tls_options(_Host, #{ tls_options := Options }) when is_list(Options), Options =/= [] ->
    Options;
tls_options(Host, _Cfg) ->
    case z_ip_address:is_local_name(to_string(Host)) of
        true ->
            [ {verify, verify_none} ];
        false ->
            tls_certificate_check:options(Host)
    end.

to_string(B) when is_binary(B) -> unicode:characters_to_list(B, utf8);
to_string(L) when is_list(L) -> L.
