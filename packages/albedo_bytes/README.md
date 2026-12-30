# albedo_bytes

`albedo_bytes` provides binary, text, encoding, and persisted-term helpers for
Erlang-target Gleam code. Its modules cover these operations:

- [`albedo_bytes`](src/albedo_bytes.gleam) validates UTF-8, finds line endings,
  compacts binaries, and decodes standard and URL-safe base64.
- [`albedo_bytes/scalars`](src/albedo_bytes/scalars.gleam) counts and slices
  Unicode scalars rather than grapheme clusters.
- [`albedo_bytes/digest`](src/albedo_bytes/digest.gleam) hashes and encodes
  bytes.
- [`albedo_bytes/ids`](src/albedo_bytes/ids.gleam) creates random and seeded
  identifiers.
- [`albedo_bytes/term_codec`](src/albedo_bytes/term_codec.gleam) encodes Erlang
  terms and exposes `decode_safe`.
- [`albedo_bytes/zlib`](src/albedo_bytes/zlib.gleam) provides bounded inflation.
- [`albedo_bytes/packed`](src/albedo_bytes/packed.gleam) compresses values for
  database columns as checksummed zstd frames and refuses a damaged one.
  `compress_transcript` also tries a fixed dictionary. Its version byte
  identifies the dictionary needed to read each stored frame.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
