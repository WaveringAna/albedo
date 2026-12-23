//// A gateway reads who sent a model request from its headers. The session id
//// is caller text, so only plain header text may reach the wire.

import albedo_openai/headers

pub fn a_session_request_names_albedo_and_its_session_test() -> Nil {
  assert headers.identity("albedo", "01a23815-450d-7b3d-b9bc-5aa22fe88afb")
    == [
      #("user-agent", "albedo"),
      #("session-id", "01a23815-450d-7b3d-b9bc-5aa22fe88afb"),
    ]
}

pub fn an_id_that_is_not_plain_header_text_sends_no_session_test() -> Nil {
  let agent_only = [#("user-agent", "albedo")]
  assert headers.identity("albedo", "") == agent_only
  assert headers.identity("albedo", "one\r\nx-injected: two") == agent_only
  assert headers.identity("albedo", "two words") == agent_only
  assert headers.identity("albedo", "séance") == agent_only
}
