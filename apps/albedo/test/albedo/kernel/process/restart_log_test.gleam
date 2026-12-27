//// The cause names and the one line a kernel stop or restart writes into
//// `daemon.log`. A wrong mapping makes a reader blame the budget for a crash,
//// or find `unknown` where an exit status was there to record. The death-note
//// reading and the line's shape are checked here; the paths that call them
//// write the line itself, which no unit test can observe.

import albedo/kernel/process/restart_log
import albedo_clock
import gleam/list
import gleam/option.{None, Some}

pub fn a_death_note_naming_a_signal_outranks_the_exit_status_test() -> Nil {
  // A kernel killed by SIGTERM reports a status no reader can explain, while
  // its own log names the signal.
  assert restart_log.cause_of_death(Some(143), Some("received SIGTERM"))
    == restart_log.Signal("SIGTERM")
  assert restart_log.cause_of_death(None, Some("received SIGHUP"))
    == restart_log.Signal("SIGHUP")
  assert restart_log.signal("received SIGSEGV") == Some("SIGSEGV")
  assert restart_log.signal("received SIG") == None
  assert restart_log.signal("Fatal Python error: Segmentation fault") == None
  assert restart_log.signal("") == None
}

pub fn a_death_with_no_signal_records_what_the_daemon_did_see_test() -> Nil {
  assert restart_log.cause_of_death(Some(0), None) == restart_log.Exit(0)
  assert restart_log.cause_of_death(
      Some(1),
      Some("Traceback (most recent call last):"),
    )
    == restart_log.Exit(1)
  // Only a path with neither a status nor a note leaves the cause unknown.
  assert restart_log.cause_of_death(None, None) == restart_log.Unknown
  assert restart_log.cause_of_death(None, Some("(no log)"))
    == restart_log.Unknown
}

pub fn every_cause_has_its_own_word_test() -> Nil {
  let causes = [
    restart_log.Budget,
    restart_log.Exit(0),
    restart_log.Exit(137),
    restart_log.Signal("SIGKILL"),
    restart_log.StartupFailed,
    restart_log.Upgrade,
    restart_log.CapExceeded,
    restart_log.Unresponsive,
    restart_log.Idle,
    restart_log.User,
    restart_log.Unknown,
  ]
  let labels = list.map(causes, restart_log.label)
  assert labels
    == [
      "budget",
      "exit:0",
      "exit:137",
      "signal:SIGKILL",
      "startup_failed",
      "upgrade",
      "cap_exceeded",
      "unresponsive",
      "idle",
      "user",
      "unknown",
    ]
  // A new cause must get a word of its own, so a reader never has to guess.
  assert list.unique(labels) == labels
}

pub fn the_line_names_both_instances_the_cause_and_when_test() -> Nil {
  let at = 1_800_000_000_000
  let stamp = albedo_clock.utc_iso(at)
  assert restart_log.text(
      "01a1cf23",
      Some("aaaa"),
      Some("bbbb"),
      restart_log.Budget,
      Some(93_400),
      at,
    )
    == "kernel: restart session=01a1cf23 instance=aaaa->bbbb cause=budget uptime=93s rss_peak=? at="
    <> stamp
  // A stop with no replacement names one instance and an unknown uptime: the
  // daemon keeps no start time for a kernel it released.
  assert restart_log.text(
      "s",
      Some("aaaa"),
      None,
      restart_log.Signal("SIGTERM"),
      None,
      at,
    )
    == "kernel: restart session=s instance=aaaa->? cause=signal:SIGTERM uptime=? rss_peak=? at="
    <> stamp
  // A start that failed before serving had no instance to name.
  assert restart_log.text("s", None, None, restart_log.StartupFailed, None, at)
    == "kernel: restart session=s instance=?->? cause=startup_failed uptime=? rss_peak=? at="
    <> stamp
}

pub fn an_elapsed_time_never_reaches_the_line_negative_test() -> Nil {
  // A wall clock that stepped back makes the elapsed count negative; the line
  // floors it rather than printing a minus sign.
  assert restart_log.text(
      "s",
      None,
      Some("k"),
      restart_log.User,
      Some(-5000),
      0,
    )
    == "kernel: restart session=s instance=?->k cause=user uptime=0s rss_peak=? at="
    <> albedo_clock.utc_iso(0)
}
