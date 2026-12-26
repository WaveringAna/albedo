"""The ssh hint run() prints, once per destination, without touching the job.

A fake ssh on PATH stands in for the real one, so no test connects anywhere.
"""

import contextlib
from pathlib import Path
from typing import Any

from kernel_owner_support import Kernel

FAKE_SSH = '#!/bin/sh\necho "ssh $*"\n'


def ssh_bin(kernel: Kernel) -> str:
    bin_dir = Path(kernel.workspace) / "bin"
    bin_dir.mkdir(exist_ok=True)
    ssh = bin_dir / "ssh"
    ssh.write_text(FAKE_SSH)
    ssh.chmod(0o755)
    return str(bin_dir)


def cell(kernel: Kernel, bin_dir: str, code: str) -> dict[str, Any]:
    return kernel.execute(
        "import os\n"
        f"os.environ['PATH'] = {bin_dir!r} + os.pathsep + os.environ['PATH']\n"
        f"{code}"
    )


def test_hint_fires_once_per_destination_and_leaves_the_job_alone() -> None:
    with contextlib.closing(Kernel(["run", "remote"])) as kernel:
        bin_dir = ssh_bin(kernel)
        done = cell(
            kernel,
            bin_dir,
            "first = run('ssh', 'dawn@box', 'uname')\n"
            "await first\n"
            "second = run('ssh', 'dawn@box', 'whoami')\n"
            "await second\n"
            "piped = run('ssh', 'dawn@box', 'uname').pipe('cat')\n"
            "await piped\n"
            "(first.tail().strip(), second.tail().strip(), "
            "piped.tail().strip(), first.exit_code)",
        )
        assert done["status"] == "ok", done
        assert done["output"].count("runs one command per sign-in") == 1
        assert 'remote.connect("dawn@box")' in done["output"]
        assert done["value"] == (
            "('ssh dawn@box uname', 'ssh dawn@box whoami', 'ssh dawn@box uname', 0)"
        )
        assert "remote.connect" not in done["value"]


def test_hint_is_silent_for_tunnels_control_calls_and_bare_ssh() -> None:
    with contextlib.closing(Kernel(["run", "remote"])) as kernel:
        bin_dir = ssh_bin(kernel)
        done = cell(
            kernel,
            bin_dir,
            "started = [\n"
            "    run('ssh', '-N', '-L', '8080:localhost:80', 'dawn@box'),\n"
            "    run('ssh', '-L', '8080:localhost:80', 'dawn@box'),\n"
            "    run('ssh', '-O', 'check', 'dawn@box'),\n"
            "    run('ssh', '-W', 'box:22', 'dawn@box'),\n"
            "    run('ssh', '-G', 'dawn@box'),\n"
            "    run('ssh', '-Q', 'cipher', 'dawn@box'),\n"
            "    run('ssh', '-V', 'dawn@box'),\n"
            "    run('ssh', '-J', 'jump', 'dawn@box', 'uname'),\n"
            "    run('ssh', '-F', 'config', 'dawn@box', 'uname'),\n"
            "    run('ssh', '-i', 'key', 'dawn@box', 'uname'),\n"
            "    run('ssh', 'dawn@box'),\n"
            "]\n"
            "[await job for job in started]\n"
            "all(job.exit_code == 0 for job in started)",
        )
        assert done["status"] == "ok", done
        assert done["value"] == "True"
        assert "remote.connect" not in done["output"]


def test_option_values_are_not_mistaken_for_the_destination() -> None:
    with contextlib.closing(Kernel(["run", "remote"])) as kernel:
        bin_dir = ssh_bin(kernel)
        done = cell(
            kernel,
            bin_dir,
            "started = [\n"
            "    run('ssh', '-p', '2222', '-l', 'dawn', 'box', 'uname'),\n"
            "    run('ssh', '-tt', '-p22', 'dawn@box', 'uname'),\n"
            "    run('ssh', '-o', 'StrictHostKeyChecking=no', 'other@host', 'true'),\n"
            "    run('ssh', '-l', 'someone', 'host', 'true'),\n"
            "    run('ssh', '--', 'dash@host', 'true'),\n"
            "    run('ssh', '-tp2200', 'port@host', 'true'),\n"
            "]\n"
            "[await job for job in started]\n"
            "tuple(job.tail().strip() for job in started)",
        )
        assert done["status"] == "ok", done
        for target in (
            "ssh://dawn@box:2222",
            "ssh://dawn@box:22",
            "other@host",
            "someone@host",
            "dash@host",
            "ssh://port@host:2200",
        ):
            assert f'remote.connect("{target}")' in done["output"], target
        assert done["output"].count("runs one command per sign-in") == 6
        for wrong in ('"2222"', '"StrictHostKeyChecking=no"', '"dawn"'):
            assert f"remote.connect({wrong})" not in done["output"], wrong
        assert done["value"] == (
            "('ssh -p 2222 -l dawn box uname', 'ssh -tt -p22 dawn@box uname', "
            "'ssh -o StrictHostKeyChecking=no other@host true', "
            "'ssh -l someone host true', 'ssh -- dash@host true', "
            "'ssh -tp2200 port@host true')"
        )


def test_hint_is_silent_without_the_remote_binding() -> None:
    with contextlib.closing(
        Kernel(["run"], env={"ALBEDO_REMOTE_TARGET": "daemon"})
    ) as kernel:
        bin_dir = ssh_bin(kernel)
        done = cell(
            kernel,
            bin_dir,
            "job = run('ssh', 'dawn@box', 'uname')\nawait job\njob.tail().strip()",
        )
        assert done["status"] == "ok", done
        assert done["value"] == "'ssh dawn@box uname'"
        assert "remote.connect" not in done["output"]
