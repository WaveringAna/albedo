-module(albedo_http_ffi).

%% Native bindings for the streaming client. albedo_http.gleam owns the
%% request flow, pooling and replay policy, response framing, and connection
%% state; albedo_http/body.gleam owns the body plan and its streaming write. What
%% stays here cannot be written in Gleam, or would be clearly worse there:
%%
%% - await/3, a receive that matches one socket's messages. A socket's
%%   messages carry the socket in their second element, and a gleam_erlang
%%   selector selects by the first element and arity only. gather/4 takes
%%   those messages too, after holding the socket passive.
%% - piece/1, which tells one term of untyped iodata apart with guards:
%%   a binary, a byte, list structure, or a deferred or digest part.
%%   albedo_http/body.gleam walks the body and applies the rules.

-export([await/3, gather/4, piece/1]).

%% The next message Socket sent its owner, waiting at most Wait ms ({some, N})
%% or forever (none).
await(Transport, Socket, Wait) ->
    {Data, Passive, Closed, Error} = tags(Transport),
    Timeout =
        case Wait of
            none -> infinity;
            {some, Ms} -> Ms
        end,
    receive
        {Data, Socket, Bytes} -> {bytes, Bytes};
        {Passive, Socket} -> passive;
        {Closed, Socket} -> closed;
        {Error, Socket, Reason} -> {socket_error, Reason}
    after Timeout -> timeout
    end.

%% Socket's bytes once Hold ms have passed with it passive: the data messages
%% it sent before, then what its buffer holds. It is active for Count messages
%% again after; closed and error messages stay in the mailbox.
gather(Transport, Socket, Hold, Count) ->
    case setopts(Transport, Socket, [{active, false}]) of
        ok ->
            receive
            after Hold -> ok
            end,
            {Data, Passive, Closed, Error} = tags(Transport),
            Sent = sent(Data, Passive, Socket, []),
            Held =
                case recv(Transport, Socket) of
                    {ok, Bytes} ->
                        Bytes;
                    {error, timeout} ->
                        <<>>;
                    % A passive socket reports its end to recv; await reads it
                    % from the mailbox as an active one would have sent it.
                    {error, closed} ->
                        self() ! {Closed, Socket},
                        <<>>;
                    {error, Reason} ->
                        self() ! {Error, Socket, Reason},
                        <<>>
                end,
            _ = setopts(Transport, Socket, [{active, Count}]),
            iolist_to_binary([Sent, Held]);
        {error, _} ->
            <<>>
    end.

sent(Data, Passive, Socket, Acc) ->
    receive
        {Data, Socket, Bytes} -> sent(Data, Passive, Socket, [Acc, Bytes]);
        {Passive, Socket} -> sent(Data, Passive, Socket, Acc)
    after 0 -> Acc
    end.

setopts(tcp, Socket, Options) -> inet:setopts(Socket, Options);
setopts(tls, Socket, Options) -> ssl:setopts(Socket, Options).

recv(tcp, Socket) -> gen_tcp:recv(Socket, 0, 0);
recv(tls, Socket) -> ssl:recv(Socket, 0, 0).

tags(tcp) -> {tcp, tcp_passive, tcp_closed, tcp_error};
tags(tls) -> {ssl, ssl_passive, ssl_closed, ssl_error}.

%% Classify the untyped pieces of a body. Bytes may appear only in a list
%% head, and only a list or binary may be the tail. The Gleam walker handles
%% invalid_piece and checks the order and lengths of deferred and digest parts.
piece(Piece) when is_binary(Piece) -> {bytes, Piece, byte_size(Piece)};
piece(Byte) when is_integer(Byte), Byte >= 0, Byte =< 255 -> {byte, Byte};
piece([Head | Tail]) when is_list(Tail); is_binary(Tail) -> {cons, Head, Tail};
piece([]) ->
    empty;
piece({albedo_http_deferred, Size, Read} = Part) when
    is_integer(Size), Size >= 0, is_function(Read, 0)
->
    {part_piece, Part};
piece({albedo_http_digest, Init, Update, Emit, Placeholder} = Part) when
    is_function(Init, 0), is_function(Update, 2), is_function(Emit, 1), is_binary(Placeholder)
->
    {part_piece, Part};
piece(_) ->
    invalid_piece.
