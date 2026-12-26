# Provenance

`trace_rules.py` is vendored from
[nekomimi-llc/egemma-pii-secrets](https://huggingface.co/nekomimi-llc/egemma-pii-secrets)
at revision `98eba7d519b1e639d6fb4ebbe83355d6f01a6502`, under the Apache License
2.0 in `LICENSE`. The upstream file has SHA-256
`3a3a811e7d1baa66a6861838ad7ffe887dcecfe6f355c1bf2f03a386615d7742`. The copy
here is only reformatted. Its canonical syntax tree has SHA-256
`55b5f8108074a637da9186f89042317ad0a34c6e77cedd20f263ef4871b9b13d`, which
`test/harness/redaction/redaction_test.py` checks.

`spans_from` and `merge` in `engine.py` port `_spans_from` and `_merge` from
`redact.py` at the same revision. That file has SHA-256
`823767585b509b6b79cc4ab6d8f3fe4b355d0a1e3713ef4dce66769781bf42a9`. `merge` also
keeps the sources of the spans it joins. The labels, the tag order and the
512-token windows with a 128-token overlap come from that revision's
`labels.json` and `config.json`.

`overlay.py` holds albedo's additions. Each one adds spans for a gap the
vendored rules leave: slot values over 200 characters, quoted and escaped-quoted
values with spaces, hyphenated header keys, values the vendored reference
pattern skips too eagerly, user directory names outside ASCII, and email
addresses the model misses. Change the rules there, and bump `RULES_VERSION` in
`engine.py`.
