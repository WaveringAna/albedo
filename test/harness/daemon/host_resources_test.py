"""Host resources in a VM that installed none, as a sealing or helper VM is.

Every entry point that reads albedo's shipped files or starts its Python
helpers installs the host resources first (robot-docs/runtime.md, "Host
resources"). A VM that skipped it must get typed errors rather than a crash,
and the sealing VM, which installs nothing, must build the same extension
declarations a daemon does. Neither shows in a daemon scenario: every daemon
installs before it does anything else.
"""

import subprocess

import beams
import subproc


def fresh_vm(expression: str) -> subprocess.CompletedProcess[str]:
    return subproc.run(
        [
            "erl",
            "+S",
            "2:2",
            "-noshell",
            "-pa",
            *beams.ebins(),
            "-eval",
            expression,
        ],
        capture_output=True,
        text=True,
        timeout=120,
        check=False,
    )


def run_vm(expression: str) -> None:
    result = fresh_vm(expression + ' io:put_chars(<<"ok">>), halt().')
    assert (result.returncode, result.stdout[-2:]) == (0, "ok"), (
        result.stdout + result.stderr
    )


def test_a_vm_without_an_install_gets_typed_errors() -> None:
    run_vm(
        "none = 'albedo_sdk@host_resources':assets(),"
        " {error, nil} = 'albedo_sdk@priv':directory(),"
        " none = 'albedo_sdk@priv':shipped(<<\"skills\">>),"
        # No roots, so a TLS client fails its certificate check rather
        # than trusting roots albedo's policy would leave out.
        " [] = 'albedo_sdk@host_resources':trusted_roots(),"
        ' Script = {python_script, <<"runtime/services/albedo_discord.py">>,'
        ' <<"probe">>, [], []},'
        " {error, not_installed} ="
        "   'albedo_sdk@host_resources':open_python(Script),"
        " {error, not_installed} ="
        "   'albedo_sdk@host_resources':open_kernel_script(Script),"
        ' {start_failed, <<"albedo\'s host resources are not installed">>} ='
        "   'albedo_sdk@helper':run("
        '<<"runtime/process/albedo_hook_command.py">>,'
        '     <<"probe">>, <<"{}">>, 1000),'
    )


def test_sealed_declarations_do_not_depend_on_an_install() -> None:
    # What build_identity.seal_build caches, built before and after an
    # install in one VM, as the sealing VM and the daemon would.
    run_vm(
        "{ok, _} = application:ensure_all_started(crypto),"
        " Before = 'albedo@assembly@composition@extensions':declared(),"
        " nil = 'albedo@lifecycle@host_install':install(),"
        " After = 'albedo@assembly@composition@extensions':declared(),"
        " true = Before =:= After,"
        " {some, Assets} = 'albedo_sdk@host_resources':assets(),"
        " {ok, Assets} = 'albedo_sdk@priv':directory(),"
        " true = filelib:is_dir(Assets),"
    )
