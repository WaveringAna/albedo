import albedo/lifecycle/host_install
import albedo_ports/subprocess
import albedo_sdk/priv
import albedo_test_runner
import gleam/int
import gleam/io
import gleam/option.{None}

/// A first build compiles the renderer's whole dependency tree.
const build_timeout_ms = 900_000

pub fn main() -> Nil {
  // Tests read shipped files and start Python helpers as the daemon does.
  host_install.install()
  ensure_renderer()
  albedo_test_runner.main()
}

/// The snapcompact tests render frames through albedo-render, which the
/// daemon finds in apps/albedo/priv/bin or on PATH. test.sh installs it before this suite
/// runs; a bare `gleam test` builds it the same way when neither has it. This
/// runs before HOME moves, so cargo keeps the developer's registry cache.
fn ensure_renderer() -> Nil {
  case
    is_file(priv.path(["bin", "albedo-render"])),
    subprocess.on_path("albedo-render")
  {
    True, _ | _, Ok(_) -> Nil
    False, Error(Nil) -> {
      io.println(
        "albedo-render is missing; running ../../native/render/install.sh",
      )
      // Cargo's progress goes to stderr, which the port leaves on the terminal.
      case
        subprocess.run(
          "../../native/render/install.sh",
          [],
          None,
          [],
          build_timeout_ms,
          None,
        )
      {
        subprocess.Exited(0, _) -> Nil
        subprocess.Exited(status, output) ->
          panic as {
            "../../native/render/install.sh exited with status "
            <> int.to_string(status)
            <> "; run it inside nix develop to build albedo-render\n"
            <> output
          }
        subprocess.TimedOut ->
          panic as "../../native/render/install.sh did not finish in 15 minutes"
      }
    }
  }
}

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool
