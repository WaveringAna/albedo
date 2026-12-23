//// The ChatGPT backend is never asked to keep a conversation, even when a
//// request asks for a thread, as every request through Albedo's proxy does.

import albedo_ext_codex/wire
import albedo_model as types
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree

pub fn a_thread_changes_nothing_sent_to_codex_test() -> Nil {
  let encoded = fn(thread) {
    let request =
      types.Request(
        "gpt-6",
        Some("be brief"),
        [types.User("hi"), types.Assistant("hello"), types.User("more")],
        [],
        None,
        types.Options(..types.defaults, thread:),
      )
    let assert Ok(body) = wire.encode("session", types.Responses, request)
    string_tree.to_string(body)
  }
  let plain = encoded(None)
  assert encoded(Some(types.StartThread)) == plain
  assert encoded(Some(types.ContinueThread("resp_1"))) == plain
  assert string.contains(plain, "\"store\":false")
}
