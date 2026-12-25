# Stencil (`albedo_ext_stencil`)

`"stencil"` ([`extension.gleam`](src/albedo_ext_stencil/extension.gleam), on by
default) lets a saved profile score lines through Stencil's spotlight endpoint,
or anything that answers the same way. Its profiles cannot chat.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"stencil"`, `attend`
  only)

[`wire.gleam`](src/albedo_ext_stencil/wire.gleam) builds the request and reads
the scores, sent to `/spotlight` below the key's endpoint, else the profile's
`baseUrl`, else `https://cloud.stencil.so/v1`. The question and the lines it is
asked of are sent there. The profile's effort becomes `low` or `high` thinking,
`high` when it has none. Keys are accounts, as for the other
[API-key providers](../../robot-docs/auth.md).

[Ask](../ask/README.md) chooses which profile is asked.
