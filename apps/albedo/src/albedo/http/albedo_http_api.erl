%% Bindings Gleam cannot express without new dependencies: mist's connection
%% record and its glisten socket, which albedo reaches only through mist, and
%% OTP's zstd, whose failures are exceptions. The chunked body parser, the
%% Accept-Encoding policy and the instance id live in daemon/http_api and
%% daemon/http_coding.
-module(albedo_http_api).
-export([
    zstd_compress/1,
    zstd_decompress/2,
    gzip_decompress/2,
    stream_socket/1,
    body_source/1
]).

%% The window a frame declares is the memory its decoder must hold, and
%% klauspost's decoder allocates twice the window below 2 MiB. 64 KiB keeps a
%% client's decoder near 200 KiB (down from 1.2 MiB at level 1's 512 KiB) at
%% the cost of about 2% more bytes.
-define(zstd_window_log, 16).

%% A stalled WebSocket reader can occupy only its own socket process, for at
%% most one second per write. Closing the socket releases its bounded follows.
stream_socket({connection, _, Socket, Transport, _}) ->
    Options = [{send_timeout, 1000}, {send_timeout_close, true}],
    Result =
        case Transport of
            tcp -> inet:setopts(Socket, Options);
            ssl -> ssl:setopts(Socket, Options)
        end,
    case Result of
        ok -> {ok, nil};
        _ -> {error, <<"socket unavailable">>}
    end.

%% The bytes mist buffered past the request head, and a reader for more from
%% the same socket, for a body mist has not started reading.
body_source({connection, {initial, Buffered}, Socket, Transport, _}) ->
    Receive = fun(Amount, Timeout) ->
        'glisten@transport':receive_timeout(Transport, Socket, Amount, Timeout)
    end,
    {ok, {Buffered, Receive}};
body_source(_) ->
    {error, nil}.

zstd_compress(Data) -> zstd:compress(Data, zstd_params()).

zstd_params() -> #{compressionLevel => 1, windowLog => ?zstd_window_log}.

%% One frame that declares its decoded size, at most Limit bytes. Output is
%% produced in bounded steps, so a frame that lies about its size cannot
%% allocate past Limit, and a truncated frame fails the size check.
zstd_decompress(Data, Limit) ->
    try zstd:get_frame_header(Data) of
        {ok, #{frameContentSize := Size}} when is_integer(Size), Size > Limit ->
            {error, too_large};
        {ok, #{frameContentSize := Size}} when is_integer(Size) ->
            {ok, Context} = zstd:context(decompress),
            try
                inflate(Context, Data, Size, [], 0)
            catch
                _:_ -> {error, malformed}
            after
                zstd:close(Context)
            end;
        _ ->
            {error, malformed}
    catch
        _:_ -> {error, malformed}
    end.
inflate(_, _, Size, _, Total) when Total > Size -> {error, malformed};
inflate(Context, Data, Size, Acc, Total) ->
    case zstd:stream(Context, Data) of
        {continue, Rest, Out} ->
            inflate(Context, Rest, Size, [Out | Acc], Total + byte_size(Out));
        {continue, Out} when Total + byte_size(Out) =:= Size ->
            {ok, iolist_to_binary(lists:reverse(Acc, [Out]))};
        {continue, _} ->
            {error, malformed}
    end.

%% A gzip body of one or more members, at most Limit bytes decoded. zlib's
%% reset mode starts the next member where one ends, safeInflate yields
%% output in bounded steps, and inflateEnd fails on a truncated member or on
%% trailing bytes that start none.
gzip_decompress(Data, Limit) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z, 16 + 15, reset),
        gunzip(Z, zlib:safeInflate(Z, Data), Limit, [], 0)
    catch
        _:_ -> {error, malformed}
    after
        zlib:close(Z)
    end.

gunzip(Z, {Step, Out}, Limit, Acc, Total) ->
    case Total + iolist_size(Out) of
        Over when Over > Limit ->
            {error, too_large};
        Size when Step =:= continue ->
            gunzip(Z, zlib:safeInflate(Z, []), Limit, [Out | Acc], Size);
        _ when Step =:= finished ->
            ok = zlib:inflateEnd(Z),
            {ok, iolist_to_binary(lists:reverse(Acc, [Out]))}
    end;
gunzip(_, _, _, _, _) ->
    {error, malformed}.
