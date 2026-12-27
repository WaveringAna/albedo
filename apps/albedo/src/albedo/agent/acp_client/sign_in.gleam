//// Signing in to an agent that refuses a conversation until someone has. An
//// agent signs in by itself and keeps its own credential. Albedo asks it to
//// (`authenticate`), waits while the person finishes in the browser the
//// agent opened, and says what to run by hand when that did not work.

import albedo_sdk/profiles

/// How long a person gets to finish a sign-in an agent started.
pub const patience_ms = 300_000

/// What to do about an agent that wants a sign-in.
pub type SignIn {
  /// The agent is not asked to sign anyone in, so nothing opens a browser:
  /// the refusal fails with `advice`.
  ByHand(advice: String)
  /// The agent is asked to sign the person in by the first way it
  /// advertises. `waiting` is told once it was asked, and the person then
  /// has `patience_ms` to finish.
  ThroughAgent(advice: String, patience_ms: Int, waiting: fn() -> Nil)
}

/// What a person runs to sign in to an agent of `flavor` by hand.
pub fn advice(flavor: profiles.AgentFlavor) -> String {
  case flavor {
    profiles.Antigravity ->
      "Run `agy login` in a terminal on the daemon's machine, or `agy login --no-browser` when that machine has no browser."
    profiles.OhMyPi ->
      "Run `omp` in a terminal on the daemon's machine and sign in to a provider there with `/login`."
    profiles.GenericAgent ->
      "Sign in with the agent's own command in a terminal on the daemon's machine."
  }
}

/// What a person is told while an agent of `flavor` waits for them.
pub fn waiting(flavor: profiles.AgentFlavor) -> String {
  "the agent is not signed in and has opened its sign-in in a browser on the daemon's machine. Finish there. If no browser opened: "
  <> advice(flavor)
}
