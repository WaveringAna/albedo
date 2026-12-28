# albedo_json

`albedo_json` decodes exactly one JSON value through OTP and provides typed
field readers and decode diagnostics. Its modules cover these tasks:

- [`albedo_json`](src/albedo_json.gleam) exports `decode`, with `DuplicateKey`,
  `TrailingContent`, and `Invalid` failures, plus `encode` and `to_json` for
  native terms. `decode_with_float` lets callers choose how to handle a valid
  float token outside the range of a BEAM float.
- [`albedo_json/fields`](src/albedo_json/fields.gleam) reads strings, integers,
  lists, and objects from decoded values.
- [`albedo_json/decoding`](src/albedo_json/decoding.gleam) formats errors using
  field paths and types rather than input values.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
