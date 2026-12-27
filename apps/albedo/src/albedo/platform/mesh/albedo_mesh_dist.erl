%% OTP calls this distribution driver before loading the application. The
%% handshake record and socket ownership protocol have no Gleam interface.
-module(albedo_mesh_dist).
-export([
    listen/1, listen/2,
    accept/1,
    accept_connection/5,
    setup/5,
    select/1,
    address/0,
    close/1,
    is_node_name/1,
    members/0
]).
-include_lib("kernel/include/net_address.hrl").
-include_lib("kernel/include/dist_util.hrl").

members() -> [a@mesh, b@mesh, c@mesh].
select(N) -> lists:member(N, members()).
is_node_name(N) -> select(N).
address() -> #net_address{host = "mesh", family = local, protocol = iroh}.

listen(Name) -> listen(Name, "mesh").
listen(_, _) ->
    Addr = {local, "in"},
    Opts = [local, {ifaddr, Addr}, {active, false}, {packet, 2}],
    {ok, L} = gen_tcp:listen(0, Opts),
    Creation = list_to_integer(os:getenv("ALBEDO_MESH_CREATION")),
    {ok, {L, (address())#net_address{address = Addr}, Creation}}.

close(L) -> gen_tcp:close(L).

accept(L) ->
    K = self(),
    spawn_link(fun() -> loop(L, K) end).

loop(L, K) ->
    case gen_tcp:accept(L) of
        {error, closed} ->
            ok;
        {ok, S} ->
            K ! {accept, self(), S, local, iroh},
            receive
                {K, controller, P} ->
                    ok = gen_tcp:controlling_process(S, P),
                    P ! {self(), controller};
                {K, unsupported_protocol} ->
                    exit(unsupported_protocol)
            end,
            loop(L, K)
    end.

handshake(K, Me, S, T) ->
    H = inet_tcp_dist:gen_hs_data(local_tcp, S),
    H#hs_data{
        kernel_pid = K,
        this_node = Me,
        timer = T,
        this_flags = 0,
        f_address = fun(_, N) -> (address())#net_address{address = N} end,
        f_setopts_pre_nodeup = fun(F) ->
            inet:setopts(F, [{active, false}, {packet, 4}])
        end,
        f_setopts_post_nodeup = fun(F) ->
            inet:setopts(F, [{active, true}, {packet, 4}, {deliver, port}, binary])
        end
    }.

accept_connection(A, S, Me, Allowed, Time) ->
    K = self(),
    spawn_opt(
        fun() ->
            receive
                {A, controller} -> ok
            end,
            T = dist_util:start_timer(Time),
            %% Only the local supervisor prepends this authenticated peer label.
            {ok, Label} = gen_tcp:recv(S, 0, Time),
            [Peer] = [N || N <- members(), N =/= Me, atom_to_list(N) =:= Label],
            true = Allowed =:= [] orelse lists:member(Peer, Allowed),
            H = handshake(K, Me, S, T),
            dist_util:handshake_other_started(H#hs_data{allowed = [Peer]})
        end,
        dist_util:net_ticker_spawn_options()
    ).

setup(N, _RequestType, Me, _, Time) ->
    K = self(),
    spawn_opt(
        fun() ->
            T = dist_util:start_timer(Time),
            true = select(N),
            Opts = [local, {active, false}, {packet, 2}],
            {ok, S} = gen_tcp:connect({local, "out"}, 0, Opts, Time),
            ok = gen_tcp:send(S, atom_to_list(N)),
            H = handshake(K, Me, S, T),
            dist_util:handshake_we_started(H#hs_data{other_node = N, request_type = hidden})
        end,
        dist_util:net_ticker_spawn_options()
    ).
