//// Only a wire built for a server the person runs keeps a conversation there.
//// Every other Responses request goes through this encoder, and Albedo's own
//// proxy asks each upstream for a thread, so the defect is an encoder that
//// honours the ask and leaves the conversation at OpenAI.

import albedo_model.{ChatCompletions, Responses} as types
import albedo_openai/request
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree

pub fn a_thread_changes_nothing_in_a_standard_body_test() -> Nil {
  use protocol <- list.each([Responses, ChatCompletions])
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
    let assert Ok(body) = request.encode(protocol, request)
    string_tree.to_string(body)
  }
  let plain = encoded(None)
  assert encoded(Some(types.StartThread)) == plain
  assert encoded(Some(types.ContinueThread("resp_1"))) == plain
  assert !string.contains(plain, "previous_response_id")
  assert !string.contains(plain, "\"store\":true")
  assert string.contains(plain, "\"store\":false") == { protocol == Responses }
}
