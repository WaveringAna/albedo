//// How `session_prompts` holds a prompt. Each value is in its own column, or, when
//// compression makes it smaller, in the `_packed` column beside that one, whose
//// plain column is then empty. Rows from older builds have only plain values.

import albedo_bytes/packed
import gleam/option.{type Option, None, Some}
import gleam/result

/// Which of a session's two prompts a row holds.
pub type Kind {
  Known
  Pinned
}

pub type StoredPrompt {
  StoredPrompt(
    instructions: String,
    instructions_packed: Option(BitArray),
    context: BitArray,
    context_packed: Option(BitArray),
  )
}

/// The columns to store. Image cleanup and session moves search the bytes of
/// pinned contexts for image hashes, so one that holds anything shaped like a
/// hash stays plain.
pub fn pack(
  kind: Kind,
  instructions: String,
  context: BitArray,
) -> StoredPrompt {
  let #(instructions, instructions_packed) = packed.text(instructions)
  let frame = case kind == Pinned && holds_hash(context, 0) {
    True -> None
    False -> packed.compress(context)
  }
  let context = case frame {
    Some(_) -> <<>>
    None -> context
  }
  StoredPrompt(instructions, instructions_packed, context, frame)
}

/// The instructions and context `stored` holds. A damaged frame, or a value in
/// both of its columns, is an error.
pub fn unpack(stored: StoredPrompt) -> Result(#(String, BitArray), String) {
  {
    use instructions <- result.try(packed.read_text(
      stored.instructions,
      stored.instructions_packed,
    ))
    use context <- result.map(case stored.context, stored.context_packed {
      context, None -> Ok(context)
      <<>>, Some(frame) -> packed.decompress(frame)
      _, Some(_) -> Error(Nil)
    })
    #(instructions, context)
  }
  |> result.replace_error("a saved prompt is damaged")
}

/// The length of an image hash, a SHA-256 in lowercase hex.
const hash_length = 64

fn holds_hash(bytes: BitArray, run: Int) -> Bool {
  case bytes {
    _ if run == hash_length -> True
    <<byte, rest:bytes>>
      if byte >= 0x30 && byte <= 0x39 || byte >= 0x61 && byte <= 0x66
    -> holds_hash(rest, run + 1)
    <<_, rest:bytes>> -> holds_hash(rest, 0)
    _ -> False
  }
}
