# Mail (`albedo_ext_mail`)

`"mail"` ([`extension.gleam`](src/albedo_ext_mail/extension.gleam), on by
default) exchanges letters between sessions and tracks unanswered requests.

- **Requires**: `[]`
- **Uses**: `capability.Correspondence`, `capability.Inbox`, `capability.Mail`,
  `capability.SessionState`
- **Tables**: `[]`
- **Plugins**: `ClientPlugin` (`/queue`), `ServicePlugin`, `CommandPlugin`
  (`/queue`), `ToolPlugin` (`mail`)

[`mail.py`](../../python/bindings/services/albedo_plugins/mail.py) exposes
`mail.submit`, `mail.request`, and `mail.open`, deriving the sender from the
calling session. [`queue.gleam`](src/albedo_ext_mail/queue.gleam) serves queued
input routes at `/extensions/mail/sessions/{id}/queue`, `.../queue/{item}`,
`.../queue/{item}/first`, and `.../queue/order`. Delivery uses host inbox and
mail capabilities.

`agents.sessions()` returns handles for reachable
[mesh members](../../docs/mesh.md). Pass a handle or its full ID to either send
operation. A saved ID still works when its computer goes offline. A reply uses
the sender's complete `session` attribute. The daemon stores the letter before
returning a queued receipt and retries delivery for up to a day. A request stays
in `awaiting` until an answer arrives or delivery fails. The recipient sees
`owed` after reading the request.

See [inbox](../../robot-docs/inbox.md) and [agents](../agents/README.md).
