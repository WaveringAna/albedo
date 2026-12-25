//// A daemon as the server hands extension services, over a runtime a test
//// started.

import albedo/kernel/jobs
import albedo/runtime
import albedo/session/inbox
import albedo/workspace/locations
import albedo/workspace/worktree
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/profiles as configuration
import albedo_sdk/session_control
import gleam/dict
import gleam/option.{None}
import gleam/result

/// A daemon whose model facts and upstreams come from `host`, as the server
/// builds them.
pub fn daemon(home: String, host: runtime.Runtime) -> extension.Daemon {
  extension.Daemon(
    home,
    inbox.extension_inbox(),
    fn(profile, model, session) {
      use provider <- result.try(
        configuration.named(home, profile)
        |> result.map_error(configuration.explain),
      )
      runtime.upstream(
        host,
        session,
        home,
        profile,
        provider.extension,
        model,
        provider.protocol,
        None,
        None,
        False,
        None,
      )
      |> result.map_error(runtime.upstream_error_text)
    },
    fn(provider, endpoint) { runtime.model_names(host, provider, endpoint) },
    fn(snapshot) { runtime.profile_efforts_reader(host, home, snapshot) },
    fn(snapshot) { runtime.profile_model_info_reader(host, home, snapshot) },
    fn(name) { extension.chats(runtime.installed(host), name) },
    fn() { [] },
    fn() { Ok([]) },
    fn() {
      Ok(extension.attenders(
        runtime.installed(host),
        runtime.ledger(host),
        "",
        runtime.key_environment(host),
      ))
    },
    fn() {
      Ok(extension.embedders(
        runtime.installed(host),
        runtime.ledger(host),
        "",
        runtime.key_environment(host),
      ))
    },
    fn(_, _, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { None },
    fn(session) {
      command.Context(
        fn(_) { panic as "no session state is read" },
        session,
        fn() { Error(Nil) },
      )
    },
    fn(_) { Ok(session_control.RunningState(True)) },
    fn() { Error(Nil) },
    jobs.capability(home),
    locations.capability(),
    worktree.origins(),
    fn(_) { dict.new() },
    extension.unscoped(runtime.ledger(host)),
  )
}
