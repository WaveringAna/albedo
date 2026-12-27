"""A sealed build's extension cache is keyed on every application in it.

The cache holds the installed extensions' declarations, and their functions
name the code of the module that made each one by checksum. Most of them are
the SDK's, which lives in the albedo_sdk application, not albedo's. A change
to albedo_sdk alone changes the build identity and cache key together.
The seal keys the cache on every application, and a cache an earlier seal left
behind is not read. Only a sealed tree shows this: a daemon scenario boots a
build that was sealed once.
"""

import json
from pathlib import Path

import beams
import subproc

# Every function in a term, through tuples, lists and maps.
FUNCTIONS = (
    "Walk = fun Walk(T) when is_function(T) -> [T];"
    " Walk(T) when is_tuple(T) -> Walk(tuple_to_list(T));"
    " Walk(T) when is_list(T) -> lists:flatmap(Walk, T);"
    " Walk(T) when is_map(T) -> Walk(maps:to_list(T));"
    " Walk(_) -> [] end,"
)


def tree(out: Path) -> Path:
    """The built applications under `out`, with a copy of the SDK's code."""
    found = [app for app in beams.applications().iterdir() if (app / "ebin").is_dir()]
    assert "albedo_sdk" in [app.name for app in found]
    for app in found:
        target = out / app.name
        if app.name == "albedo":
            # The seal writes its sidecars here, beside albedo's trees.
            target.mkdir()
            for tree in ("ebin", "priv"):
                if (app / tree).is_dir():
                    (target / tree).symlink_to((app / tree).resolve())
        elif app.name == "albedo_sdk":
            # A copy of the SDK's code that this test changes.
            target.mkdir()
            (app / "ebin").copy(target / "ebin")
        else:
            target.symlink_to(app.resolve())
    return out


def vm(out: Path, expression: str) -> None:
    ebins = sorted(str(path) for path in out.glob("*/ebin"))
    result = subproc.run(
        [
            "erl",
            "+S",
            "2:2",
            "-noshell",
            "-pa",
            *ebins,
            "-eval",
            expression + ' io:put_chars(<<"ok">>), halt().',
        ],
        capture_output=True,
        text=True,
        timeout=120,
        check=False,
    )
    assert (result.returncode, result.stdout[-2:]) == (0, "ok"), (
        result.stdout + result.stderr
    )


def seal(out: Path) -> tuple[str, str]:
    """The build digest and the cache key a seal wrote."""
    return seal_digest(out), (out / "albedo" / ".extensions-key").read_text()


def seal_digest(out: Path) -> str:
    albedo = out / "albedo"
    vm(
        out,
        "{ok, _} = application:ensure_all_started(crypto),"
        " {ok, nil} = 'albedo@lifecycle@build_identity':seal_build("
        f"<<{json.dumps(str(albedo))}/utf8>>),",
    )
    return (albedo / ".build-digest-v2").read_text()


def test_a_sealed_build_boots_from_its_cache_and_its_functions_run(
    tmp_path: Path,
) -> None:
    out = tree(tmp_path)
    seal(out)
    vm(
        out,
        FUNCTIONS
        + " {ok, Cached} = 'albedo@assembly@composition@extension_cache':load(),"
        " Cached = 'albedo@assembly@composition@extensions':defaults(),"
        # The same declarations the constructors make now, functions and
        # all, so each names code this build has.
        " Cached = 'albedo@assembly@composition@extensions':declared(),"
        " Local = [F || F <- Walk(Cached),"
        "   erlang:fun_info(F, type) =:= {type, local}],"
        " true = lists:all(fun(F) ->"
        "   {module, M} = erlang:fun_info(F, module),"
        "   {new_uniq, Uniq} = erlang:fun_info(F, new_uniq),"
        "   {module, M} = code:ensure_loaded(M),"
        "   Uniq =:= M:module_info(md5)"
        " end, Local),"
        # Each settings check the SDK's settings.declaration made runs.
        " Checks = [F || F <- Local,"
        "   erlang:fun_info(F, module) =:= "
        "{module, 'albedo_sdk@settings'},"
        "   erlang:fun_info(F, name) =:= {name, '-declaration/1-anonymous-0-'}],"
        " true = Checks =/= [],"
        " true = lists:all(fun(F) -> case F(#{}) of"
        "   {ok, nil} -> true; {error, _} -> true end end, Checks),",
    )


def test_a_sealed_build_installs_every_cached_extension(tmp_path: Path) -> None:
    # The daemon installs the cached declarations before it loads most of
    # their modules, so a closure's code may not be loaded yet when install
    # inspects or runs it. Constructing the declarations first would load
    # every extension's module and hide that, as `gleam test` does.
    out = tree(tmp_path)
    seal(out)
    home = out / "home"
    home.mkdir()
    vm(
        out,
        f'true = os:putenv("ALBEDO_HOME", {json.dumps(str(home))}),'
        " {ok, Config} = 'albedo@assembly@composition@extension_cache':load(),"
        " {ok, Runtime} = 'albedo@runtime':start_with_config(<<\":memory:\">>, Config),"
        " [] = 'albedo@runtime':quarantined(Runtime),"
        " nil = 'albedo@runtime':stop(Runtime),",
    )


def test_a_sealed_build_boots_from_its_cache_through_the_code_snapshot(
    tmp_path: Path,
) -> None:
    out = tree(tmp_path)
    albedo = out / "albedo"
    # The daemon copies its mutable applications into code-cache before
    # it reads its extension declarations, so the copy must carry the
    # sealed cache and its key, or a sealed build that is not a pinned
    # Nix store path constructs every declaration again. A description
    # marked inside the cache shows which one was read.
    seal(out)
    cache = albedo / ".extensions.etf"
    mark = "declared by the sealed extension cache"
    vm(
        out,
        f"{{ok, Bytes}} = file:read_file({json.dumps(str(cache))}),"
        " {Key, {config, Extensions, Defaults}} = binary_to_term(Bytes),"
        ' Marked = [case element(2, E) of <<"view">> ->'
        f" setelement(3, E, <<{json.dumps(mark)}>>);"
        " _ -> E end || E <- Extensions],"
        f" ok = file:write_file({json.dumps(str(cache))},"
        " term_to_binary({Key, {config, Marked, Defaults}})),",
    )
    home = out / "home"
    home.mkdir()
    key_file = json.dumps(str(home / "code-cache/albedo/.extensions-key"))
    vm(
        out,
        'os:unsetenv("ALBEDO_PRELOAD"),'
        " nil = 'albedo@lifecycle@boot_code':prepare("
        f"<<{json.dumps(str(home))}/utf8>>),"
        f" {{ok, _}} = file:read_file({key_file}),"
        " {ok, {config, Loaded, _}} ="
        " 'albedo@assembly@composition@extension_cache':load(),"
        f" [<<{json.dumps(mark)}>>] ="
        ' [element(3, E) || E <- Loaded, element(2, E) =:= <<"view">>],'
        " Albedo = code:lib_dir(albedo),"
        f" true = lists:prefix({json.dumps(str(home))}, Albedo),",
    )


def test_a_changed_dependency_leaves_the_old_cache_unread(tmp_path: Path) -> None:
    out = tree(tmp_path)
    albedo = out / "albedo"
    digest, key = seal(out)
    stale = (albedo / ".extensions.etf").read_bytes()
    # The SDK changes and albedo's own application does not.
    app = out / "albedo_sdk" / "ebin" / "albedo_sdk.app"
    app.write_text(app.read_text() + "%% rebuilt\n")
    resealed, rekeyed = seal(out)
    assert resealed != digest
    assert rekeyed != key
    # A cache the earlier seal wrote, left beside the new key.
    (albedo / ".extensions.etf").write_bytes(stale)
    vm(
        out,
        "{error, nil} = 'albedo@assembly@composition@extension_cache':load(),"
        " Declared = 'albedo@assembly@composition@extensions':declared(),"
        " Declared = 'albedo@assembly@composition@extensions':defaults(),",
    )


def test_a_seal_that_writes_no_cache_removes_the_old_one(tmp_path: Path) -> None:
    out = tree(tmp_path)
    albedo = out / "albedo"
    seal(out)
    # An application whose files cannot be read, so the seal cannot key
    # a cache. Albedo's own application still reads.
    unreadable = out / "unreadable" / "ebin" / "unreadable.beam"
    unreadable.parent.mkdir(parents=True)
    unreadable.write_bytes(b"")
    unreadable.chmod(0)
    vm(
        out,
        "{ok, _} = application:ensure_all_started(crypto),"
        ' {error, <<"unreadable_build">>} ='
        " 'albedo@lifecycle@build_identity':seal_build("
        f"<<{json.dumps(str(albedo))}/utf8>>),",
    )
    assert not (albedo / ".build-digest-v2").exists()
    assert not (albedo / ".extensions.etf").exists()
    assert not (albedo / ".extensions-key").exists()
