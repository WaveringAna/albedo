//// Remote kernels over SSH or a paired link.

import albedo_sdk/extension as harness_extension
import albedo_sdk/rpc
import albedo_sdk/settings
import gleam/dynamic/decode

/// The kernel's Python reads these (`albedo_plugins/remote.py`); they are
/// declared here so the daemon can list and save them.
fn config_section() -> settings.Section(Nil) {
  settings.section(
    "remote",
    "remote kernels",
    settings.Tools,
    [
      settings.field(settings.optional_text(
        "host",
        "host",
        "Where remote.connect() goes without a host: a machine name, user@host[:/path], ssh://user@host[:port][/path], or iroh://machine[/path]. remote.configure() and $ALBEDO_SSH come first.",
      )),
      settings.field(settings.optional_text(
        "remoteCwd",
        "remote directory",
        "The working directory on the host. Unset asks the host for its own.",
      )),
      settings.field(settings.optional_text(
        "python",
        "Python",
        "Remote Python 3.15 or newer. Relative paths resolve in the remote working directory. When unset, Albedo tries python3 and provisions Python with uv if needed.",
      )),
    ],
    decode.success(Nil),
    Ok,
  )
}

pub fn extension() -> harness_extension.Extension {
  harness_extension.configured_python_module(
    "remote",
    "Run tools in a remote Python kernel over SSH or a paired link.",
    "remote",
    "To work on another machine use rem = await remote.connect(\"box\") instead of run(\"ssh\", ...). Use the machine name: a paired kernel link takes precedence over ssh. iroh://box/abs/cwd requires pairing, ssh://user@box:port/abs/cwd forces ssh, and user@box:/abs/cwd also uses ssh. Compatible calls in this session share a live kernel, so closing one handle closes it for every caller. rem.run is run() on that host, pipes included, and its jobs wake the session like local ones: job = rem.run(\"journalctl\", \"-u\", \"nginx\", \"--no-pager\").pipe(\"rg\", \"error\"); await job; job.tail(lines=40). Every other tool runs there too and crosses the network, so await it even where the local call is synchronous: await rem.files.read(path), await rem.files.find(...), await job.head(lines=20); job.tail() and job.exit_code answer without one. Remote jobs keep the limits of local ones and spill on the host that captures their output, so await job.save(path) saves there (locally in degraded SSH command mode). await rem.read(path) and await rem.write(path, content) move one file (read returns text, or bytes for a file that is not UTF-8; write takes either), await rem.show_media(path) shows a remote image or audio or video clip (rem.show_image is the same), await rem.tools() lists what is there, and rem.work and rem.skills reach this session's daemon. If connect says the host needs a person to sign in, give the user the command it names. If python can't start over ssh, connect warns and leaves rem.run plus rem.shell(\"cmd | cmd\"). remote.configure(host) sets the default target (else $ALBEDO_SSH, or the \"remote\" section of extensions.json); remote.connections() lists connections, and await rem.close() and await remote.close_all() end them. A dropped connection stays dropped: connect again. Failures raise RemoteError.",
    ["run"],
    settings.declaration(config_section()),
    [
      rpc.settings_route("remote", ["ssh", "remote"], [
        "host",
        "remoteCwd",
        "python",
      ]),
    ],
  )
}
