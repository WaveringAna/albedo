import albedo/lifecycle/host_install
import albedo/lifecycle/server as daemon
import albedo/lifecycle/standby_handover
import albedo/records/storage/accounting/storage_cli
import albedo_clock
import albedo_env
import gleam/int
import gleam/option.{None, Some}

pub fn main() -> Nil {
  // Before a standby reads its module manifests and before the daemon points
  // the code path at its snapshot (robot-docs/runtime.md, "Host resources").
  host_install.install()
  case storage_cli.arguments() {
    [] -> {
      // A standby applies the CLI's environment at its handover, so the scale
      // is read after it.
      standby_handover.wait()
      test_time_scale()
      daemon.main()
    }
    arguments -> {
      test_time_scale()
      storage_cli.main(arguments, daemon.claim_home)
    }
  }
}

/// A test daemon runs its timers `ALBEDO_TEST_TIME_SCALE` times faster
/// (robot-docs/runtime.md, "Clocks").
fn test_time_scale() -> Nil {
  case albedo_env.lookup("ALBEDO_TEST_TIME_SCALE") {
    Some(text) ->
      case int.parse(text) {
        Ok(scale) -> albedo_clock.set_scale(scale)
        Error(Nil) -> Nil
      }
    None -> Nil
  }
}
