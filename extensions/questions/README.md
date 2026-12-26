# albedo_ext_questions

`albedo_ext_questions` lets an agent ask structured questions (with predefined
options, custom free-text answers, or blank/skipped answers) to the user or to
another agent, either blocking until answered or asynchronously while continuing
to work.

- `extension` returns the extension declaration.
- The shared [`albedo_questions`](../../packages/albedo_questions/README.md)
  library holds the set types and the `question_sets` ledger, which this
  extension owns.
- `rpc` serves the kernel's `questions.*` routes (`ask`, `suggest`, `list`,
  `get`, `answer`, `dismiss`, `withdraw`, `wait`).
- `starting` starts the session a chosen suggestion holds.
- `service` serves the HTTP endpoints under `/extensions/questions/` and the
  session sidebar glance.
- `transfer` carries a moved session's question sets to another daemon.
