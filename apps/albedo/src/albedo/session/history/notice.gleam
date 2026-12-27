//// System notices injected into the transcript that direct the model without
//// appearing as user bubbles in the client view.

import gleam/bool
import gleam/string

const open = "<system-notice>"

const close = "</system-notice>"

/// `text` framed as a notice; text that already is one keeps its frame.
pub fn wrap(text: String) -> String {
  use <- bool.guard(when: string.starts_with(text, open), return: text)
  open <> text <> close
}
