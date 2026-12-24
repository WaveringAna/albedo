# Ask (`albedo_ext_ask`)

`"ask"` ([`extension.gleam`](src/albedo_ext_ask/extension.gleam)) scores lines
by how well they answer a question. `files.ask` and `transcript.ask` call it as
`ask.score` and keep the best lines
([`albedo_passages.py`](../../python/runtime/wire/albedo_passages.py)).

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `SettingsPlugin` (`ask`: `endpoint`, `model`, `thinking`),
  `ToolPlugin` (the `ask.score` route)

There is no default endpoint, and without one both calls match by words and send
nothing. `ask.endpoint` is a full URL that speaks Stencil's spotlight format,
Stencil's own (`https://cloud.stencil.so/v1/spotlight`) or anything that answers
the same way. The question and the lines it is asked of are sent there. A key
goes in `creds.json` as `{"ask": {"apiKey": "..."}}`.
