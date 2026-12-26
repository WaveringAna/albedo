"""Point rex commands in run() jobs at the pane that has this session open.

Rex sets REX_BLOCK in the shells it opens, but the kernel starts from the
daemon, whose REX_BLOCK is missing or names whichever pane started it. The
terminal client reports `albedo resume <session>` to its pane, so the wrapper
asks Rex which pane holds that record. See extensions/rex/README.md.
"""

import contextlib
import os
from dataclasses import dataclass

from albedo_api import HostNow, PythonApi, reply_as
from albedo_plugins import run
from albedo_plugins.run_shims import Shim

SESSION = "ALBEDO_REX_SESSION"
# where the Mac app keeps its command, which only its own shells have on PATH
APP = (
    "~/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current"
    "/Rex Server.app/Contents/MacOS"
)
REX = r"""#!/bin/sh
# albedo's rex: acts from the pane that has this session open.
here=$(cd "$(dirname "$0")" && pwd)
PATH=$(printf %s "$PATH" | tr : '\n' | grep -vxF "$here" | paste -sd: -)
# prints when pane $1 reported this session, and the pane
reported() {
  records=$(rex block call -s "$1" -b "$1" program_resume_records \
    --autostart=false 2>/dev/null </dev/null)
  case $records in *"\"$ALBEDO_REX_SESSION\""*) ;; *) return ;; esac
  at=$(printf %s "$records" | sed -n 's/.*"reported_at":"\([^"]*\)".*/\1/p')
  printf '%s %s\n' "$at" "$1"
}
panes() {
  for block in $(rex block ls --all --quiet --short=false \
    --autostart=false 2>/dev/null </dev/null); do
    reported "$block" &
  done
  wait
}
unset REX_BLOCK REX_SESSION
if [ -n "${ALBEDO_REX_SESSION:-}" ]; then
  newest=$(panes | sort | tail -n 1)
  if [ -n "$newest" ]; then export REX_BLOCK="${newest#* }"; fi
fi
exec rex "$@"
"""


@dataclass
class _State:
    host: HostNow | None = None
    failure: type[Exception] = Exception
    session: str | None = None


_STATE = _State()


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host, _STATE.failure = api.host_now, api.HostError
    # inherited from the daemon, which another session's pane may have started
    for name in ("REX_BLOCK", SESSION):
        os.environ.pop(name, None)
    run.register_shim(
        Shim(
            needs="rex",
            name="rex",
            script=REX,
            fallbacks=(APP,),
            job_env=name_session,
        )
    )
    return {}


def name_session() -> dict[str, str]:
    """Tell the wrapper which session this is, asking the daemon once. A daemon
    that does not answer leaves rex without a pane rather than failing the job."""
    if _STATE.session is None and _STATE.host is not None:
        with contextlib.suppress(_STATE.failure):
            answer = _STATE.host("rex.session", {})
            _STATE.session = reply_as(str, answer, "rex.session")
    return {} if _STATE.session is None else {SESSION: _STATE.session}
