%% OTP distribution and ra callbacks. Only the child VM opens the distribution driver.
-module(albedo_mesh_ra).
-export([start/0, init/1, apply/3, query/4]).
-define(TIMEOUT, 1500).

init(_) -> albedo@platform@mesh@journal:new().

apply(#{term := Term, index := I}, Command, State) ->
    {Next, Reply} =
        case Command of
            {authority, Id, Expected, Value} ->
                albedo@platform@mesh@journal:replace_authority(State, Id, Expected, Value);
            [Epoch, Id, Key, Kind, Payload, Effect] ->
                albedo@platform@mesh@journal:append(
                    State, Term, Epoch, Id, Key, Kind, Payload, Effect
                )
        end,
    case I rem 512 of
        0 -> {Next, Reply, [{release_cursor, I, Next}]};
        _ -> {Next, Reply}
    end.

query(Id, Key, #{term := Term}, State) ->
    albedo@platform@mesh@journal:query(Id, Key, Term, atom_to_binary(node()), State).

start() ->
    ok = io:setopts([binary]),
    logger:set_primary_config(level, error),
    Fresh = not filelib:is_dir("state"),
    {ok, _} = ra:start([{data_dir, "state"}, {wal_max_size_bytes, 16777216}]),
    Nodes = albedo_mesh_dist:members(),
    Server = {journal, node()},
    case Fresh of
        true ->
            Ids = [{journal, N} || N <- Nodes],
            ok = ra:start_server(default, mesh, Server, {module, ?MODULE, #{}}, Ids),
            %% The first election can finish before the directory's DETS auto-save.
            #{names := #{directory_rev := Names}} = ra_system:fetch(default),
            ok = dets:sync(Names),
            ok = ra:trigger_election(Server);
        false ->
            ok = ra:restart_server(default, Server)
    end,
    [spawn_link(fun() -> connect(N) end) || N <- Nodes, N > node()],
    ok = io:put_chars([json:encode(ready), $\n]),
    loop(Server).

connect(N) ->
    case lists:member(N, nodes(hidden)) of
        true -> ok;
        false -> net_kernel:hidden_connect_node(N)
    end,
    timer:sleep(1000),
    connect(N).

loop(Server) ->
    case io:get_line("") of
        eof ->
            application:stop(ra),
            halt();
        Data ->
            Reply =
                try
                    request(Server, json:decode(Data))
                catch
                    exit:_ -> unavailable
                end,
            ok = io:put_chars([encode(Reply), $\n]),
            loop(Server)
    end.

encode({encoded, View}) -> View;
encode(Reply) -> json:encode(Reply).

request(Server, [<<"authority">>, Id]) ->
    MFA = {albedo@platform@mesh@journal, authority, [Id]},
    case ra:consistent_query(Server, MFA, ?TIMEOUT) of
        {ok, {Rev, Value}, _} -> #{revision => Rev, value => Value};
        _ -> unavailable
    end;
request(Server, [<<"authority">>, Id, Expected, Value]) ->
    Command = {authority, Id, Expected, Value},
    case ra:process_command(Server, Command, ?TIMEOUT) of
        {ok, {Status, Rev}, _} -> #{status => Status, revision => Rev};
        _ -> unavailable
    end;
request(Server, [<<"query">>, Id, Key]) ->
    MFA = {?MODULE, query, [Id, Key], [with_context]},
    case ra:consistent_query(Server, MFA, ?TIMEOUT) of
        {ok, View, _} -> {encoded, View};
        _ -> unavailable
    end;
request(Server, [<<"append">> | Args]) ->
    case ra:process_command(Server, Args, ?TIMEOUT) of
        {ok, {Status, Rev}, Server} -> #{status => Status, revision => Rev};
        _ -> unavailable
    end;
request(Server, [<<"transfer">>, Label]) ->
    [N] = [P || P <- albedo_mesh_dist:members(), atom_to_binary(P) =:= Label],
    case ra:transfer_leadership(Server, {journal, N}, ?TIMEOUT) of
        ok -> #{status => transferring};
        _ -> unavailable
    end.
