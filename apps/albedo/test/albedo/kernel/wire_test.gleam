//// A host reply the kernel's JSON reader cannot take detaches the kernel and
//// comes back on every reattach, so its call never ends. The daemon replaces
//// one nested past `max_reply_depth`. The scan that decides it must count only
//// brackets outside strings, and E2E would need a reply built to the exact
//// boundary to notice an off-by-one or a string it misreads.

import albedo/kernel/protocol/wire
import gleam/dynamic/decode
import gleam/json
import gleam/string

fn nested(depth: Int) -> String {
  string.repeat("[", depth) <> string.repeat("]", depth)
}

/// The reply value inside an encoded reply frame, `ok` and `code`.
fn reply_value(frame: String) -> #(Bool, String) {
  let decoder = {
    use ok <- decode.subfield(["value", "ok"], decode.bool)
    use code <- decode.then(decode.optionally_at(
      ["value", "code"],
      "",
      decode.string,
    ))
    decode.success(#(ok, code))
  }
  let assert Ok(value) = json.parse(frame, decoder)
  value
}

pub fn depth_counts_brackets_outside_strings_test() -> Nil {
  assert wire.nesting_depth("1") == 0
  assert wire.nesting_depth("{\"a\":[1,{\"b\":[]}],\"c\":[]}") == 4
  // Brackets inside a string are text.
  assert wire.nesting_depth("[\"[[[{{{\"]") == 1
  // An escaped quote does not end the string.
  assert wire.nesting_depth("[\"\\\"[[[\"]") == 1
  // An escaped backslash does, so the bracket after it counts.
  assert wire.nesting_depth("[\"\\\\\",[[]]]") == 3
  // Multi-byte text inside and outside strings.
  assert wire.nesting_depth("{\"é🙂[\":[\"🙂\"]}") == 2
}

pub fn a_reply_at_the_limit_passes_and_one_past_it_fails_test() -> Nil {
  let ok = fn(value) { "{\"ok\":true,\"value\":" <> value <> "}" }
  // The reply's own object is one level.
  let at = ok(nested(wire.max_reply_depth - 1))
  assert wire.nesting_depth(at) == wire.max_reply_depth
  assert reply_value(wire.reply("c1", at)) == #(True, "")
  assert reply_value(wire.reply("c1", ok(nested(wire.max_reply_depth - 2))))
    == #(True, "")
  let past = ok(nested(wire.max_reply_depth))
  assert reply_value(wire.reply("c1", past)) == #(False, "too_deep")
  // Depth hidden in a string is not depth.
  let quoted = ok(json.to_string(json.string(nested(5000))))
  assert reply_value(wire.reply("c1", quoted)) == #(True, "")
}
