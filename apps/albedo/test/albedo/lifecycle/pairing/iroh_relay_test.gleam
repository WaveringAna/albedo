//// A relay check runs the pairing helper as a child of the daemon. A helper
//// that never answers, or never stops writing, must not hold the request
//// past the deadline or keep running after it: a leftover child per settings
//// save would pile up for the life of the daemon. Stand-in helpers record
//// their process id, so the test can see that none survives.

import albedo/http/iroh/iroh_relay
import albedo/support/scratch
import albedo_clock
import albedo_file
import albedo_ports/subprocess
import albedo_property/poll
import gleam/bit_array
import gleam/option.{None}
import gleam/string

const deadline_ms = 300

fn helper(root: String, name: String, body: String) -> String {
  let path = scratch.write(root, name, "#!/bin/sh\n" <> body <> "\n")
  scratch.chmod(root, name, 0o755)
  path
}

fn pid(path: String) -> String {
  let assert Ok(bytes) = albedo_file.read(path <> ".pid")
  let assert Ok(text) = bit_array.to_string(bytes)
  string.trim(text)
}

/// Whether process `pid` still runs. The child is reaped as soon as it
/// exits, so this waits a few seconds for it to go.
fn alive(ps: String, pid: String, until: Int) -> Bool {
  !poll.eventually_by(until, 50, fn() {
    case subprocess.run(ps, ["-o", "stat=", "-p", pid], None, [], 5000, None) {
      subprocess.Exited(0, state) -> string.starts_with(string.trim(state), "Z")
      _ -> True
    }
  })
}

fn unanswered(root: String, name: String, body: String) -> Nil {
  let path = helper(root, name, "echo $$ > \"$0.pid\"\n" <> body)
  let began = albedo_clock.monotonic_ms()
  let outcome =
    iroh_relay.check_with(path, "https://relay.example.org/", deadline_ms)
  assert outcome == Error(iroh_relay.Unavailable) as name
  // The deadline counts from launch, whatever the helper writes.
  assert albedo_clock.monotonic_ms() - began < deadline_ms + 2000 as name
  let assert Ok(ps) = subprocess.on_path("ps")
  assert !alive(ps, pid(path), albedo_clock.monotonic_ms() + 3000) as name
}

pub fn a_silent_helper_is_ended_at_the_deadline_test() -> Nil {
  let root = scratch.directory("albedo-relay-check-")
  unanswered(root, "silent", "exec sleep 600")
  scratch.cleanup(root)
}

pub fn a_helper_that_writes_forever_is_ended_at_the_deadline_test() -> Nil {
  let root = scratch.directory("albedo-relay-check-")
  unanswered(root, "flood", "exec yes https://relay.example.org/")
  scratch.cleanup(root)
}

pub fn a_helper_answer_decides_the_check_test() -> Nil {
  let root = scratch.directory("albedo-relay-check-")
  let accepts = helper(root, "accepts", "echo https://relay.example.org/")
  let refuses = helper(root, "refuses", "exit 65")
  let fails = helper(root, "fails", "exit 1")
  let other = helper(root, "other", "echo https://elsewhere.example.org/x")
  assert iroh_relay.check_with(accepts, "https://relay.example.org", 5000)
    == Ok("https://relay.example.org/")
  assert iroh_relay.check_with(refuses, "https://relay.example.org", 5000)
    == Error(iroh_relay.Refused)
  assert iroh_relay.check_with(fails, "https://relay.example.org", 5000)
    == Error(iroh_relay.Unavailable)
  assert iroh_relay.check_with(other, "https://relay.example.org", 5000)
    == Error(iroh_relay.Refused)
  scratch.cleanup(root)
}

/// The measurement runs the same way: a helper that never answers is ended at
/// the deadline, and only one of the candidates the daemon named counts as an
/// answer, so a stray line never becomes the relay every app uses.
pub fn only_a_named_candidate_is_the_nearest_relay_test() -> Nil {
  let root = scratch.directory("albedo-relay-nearest-")
  let candidates = ["https://a.example.org/", "https://b.example.org/"]
  // The helper answers with its last argument, as the real one answers with
  // whichever candidate is closest.
  let last = helper(root, "last", "for relay; do :; done; echo \"$relay\"")
  let other = helper(root, "other", "echo https://c.example.org/")
  let fails = helper(root, "fails", "exit 1")
  let silent = helper(root, "silent", "exec sleep 600")
  assert iroh_relay.nearest_with(last, candidates, 5000)
    == Ok("https://b.example.org/")
  assert iroh_relay.nearest_with(other, candidates, 5000)
    == Error(iroh_relay.Unavailable)
  assert iroh_relay.nearest_with(fails, candidates, 5000)
    == Error(iroh_relay.Unavailable)
  let began = albedo_clock.monotonic_ms()
  assert iroh_relay.nearest_with(silent, candidates, deadline_ms)
    == Error(iroh_relay.Unavailable)
  assert albedo_clock.monotonic_ms() - began < deadline_ms + 2000
  scratch.cleanup(root)
}
