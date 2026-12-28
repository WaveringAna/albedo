# albedo_questions

`albedo_questions` holds structured question sets and their ledger. This is an
internal shared extension library. The
[questions extension](../../extensions/questions/README.md) owns its table and
registers its lifecycle. An extension that presents a set somewhere else, as the
Discord extension does with a card in a DM, calls the same ledger.

- [`types`](src/albedo_questions/types.gleam) defines question sets, options and
  answers, with their validation and bounds. It uses `albedo_wire/questions` for
  encoded resources and [compatibility codecs](compat.openapi.yaml) to read
  model shorthands and historical ledger rows. Run `./generate.sh` inside
  `nix develop` after changing the compatibility schema. Add `--check` to
  compare the schema with the checked-in codecs.
- [`ledger`](src/albedo_questions/ledger.gleam) stores sets in `question_sets`
  and settles them with inbox delivery in one transaction. `owner` declares the
  table's owner for `extension.FeaturePlugin`.
- [`asking`](src/albedo_questions/asking.gleam) creates a set the calling
  session asks the person, and announces it to the session's clients and turn.

See [the questions reference](../../robot-docs/questions.md).
