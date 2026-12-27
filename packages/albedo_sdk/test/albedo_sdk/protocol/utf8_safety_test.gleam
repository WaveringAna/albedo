import albedo_bytes
import albedo_bytes/scalars
import albedo_model as model_types
import albedo_property
import albedo_sdk/credential_store
import albedo_sdk/http
import albedo_sdk/http_api
import albedo_sdk/image_codec
import albedo_sdk/python_repair
import albedo_sdk/transcript_codec
import albedo_sdk/usage_feed
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import qcheck

pub fn http_failure_utf8_property_test() -> Nil {
  let multibyte =
    qcheck.from_generators(qcheck.return("é"), [
      qcheck.return("€"),
      qcheck.return("😀"),
      qcheck.return("字"),
    ])
  let prefix_len = qcheck.bounded_int(2040, 2052)
  let status_gen = qcheck.bounded_int(400, 599)

  let byte_gen =
    qcheck.list_from(qcheck.bounded_int(0, 255))
    |> qcheck.map(bit_array_from_bytes)

  let case_gen =
    qcheck.map4(
      status_gen,
      prefix_len,
      multibyte,
      byte_gen,
      fn(status: Int, fill: Int, scalar: String, raw_bytes: BitArray) -> #(
        Int,
        Int,
        String,
        BitArray,
      ) {
        #(status, fill, scalar, raw_bytes)
      },
    )

  albedo_property.run(
    100,
    case_gen,
    fn(sample: #(Int, Int, String, BitArray)) -> Nil {
      let #(status, fill, scalar, raw_bytes) = sample
      let expected_header = "request failed (" <> int.to_string(status) <> "): "

      // Raw arbitrary bytes (including non-UTF-8 sequences)
      let raw_msg = http.failure("request", status, raw_bytes)
      let assert Ok(raw_suffix) = string_after(raw_msg, expected_header)
      let raw_prefix_len = int.min(bit_array.byte_size(raw_bytes), 2048)
      let assert Ok(raw_slice) = bit_array.slice(raw_bytes, 0, raw_prefix_len)
      assert raw_suffix == albedo_bytes.utf8_lossy(raw_slice)
      assert albedo_bytes.utf8(bit_array.from_string(raw_msg)) == Ok(raw_msg)

      // Multibyte boundary straddling 2048 bytes
      let payload =
        bit_array.from_string(string.repeat("a", fill) <> scalar <> "-end")
      let straddle_msg = http.failure("request", status, payload)
      let assert Ok(straddle_suffix) =
        string_after(straddle_msg, expected_header)
      let straddle_prefix_len = int.min(bit_array.byte_size(payload), 2048)
      let assert Ok(straddle_slice) =
        bit_array.slice(payload, 0, straddle_prefix_len)
      assert straddle_suffix == albedo_bytes.utf8_lossy(straddle_slice)
      assert albedo_bytes.utf8(bit_array.from_string(straddle_msg))
        == Ok(straddle_msg)
    },
  )
}

pub fn python_repair_comment_scalar_boundary_property_test() -> Nil {
  let multibyte =
    qcheck.from_generators(qcheck.return("é"), [
      qcheck.return("€"),
      qcheck.return("😀"),
      qcheck.return("字"),
    ])
  let fill_len = qcheck.bounded_int(190, 206)
  let generator =
    qcheck.map2(fill_len, multibyte, fn(fill: Int, scalar: String) -> #(
      Int,
      String,
    ) {
      #(fill, scalar)
    })

  albedo_property.run(80, generator, fn(sample: #(Int, String)) -> Nil {
    let #(fill, scalar) = sample
    let comment = "# " <> string.repeat("a", fill) <> scalar <> " trailing"
    let source = comment <> "\nx = \"\\x00\"\u{0}"
    let payload =
      dict.from_list([#("code", credential_store.to_dynamic(source))])
      |> credential_store.to_dynamic

    let assert Ok(repaired) = python_repair.repair(payload)
    let assert Ok(updated) =
      decode.run(repaired, decode.at(["code"], decode.string))
    let kept_comment = case string.split_once(updated, "\n") {
      Ok(#(first, _)) -> first
      Error(Nil) -> updated
    }

    assert string.starts_with(kept_comment, "#")
    assert string.code_unit_size(kept_comment) <= 200
    assert albedo_bytes.utf8(bit_array.from_string(kept_comment))
      == Ok(kept_comment)
    assert kept_comment == scalars.take_bytes(comment, 200)
    assert string.starts_with(comment, kept_comment)
  })
}

pub fn image_and_transcript_codec_utf8_property_test() -> Nil {
  let _ = model_types.preload()

  let image_tag = atom.create("image")
  let stored_tag = atom.create("stored_data")
  let inline_tag = atom.create("inline_data")

  let manual_valid =
    credential_store.to_dynamic(#(
      image_tag,
      "image/png",
      #(stored_tag, "ab", fn() -> Result(String, Nil) { Ok("AQ==") }),
      1,
      1,
      1,
    ))
  assert image_codec.stored_hash(manual_valid) == Ok("ab")

  let bad_non_utf8 =
    qcheck.from_generators(qcheck.return(<<0xff>>), [
      qcheck.return(<<0x80>>),
      qcheck.return(<<0xc3, 0x28>>),
      qcheck.return(<<0xe2, 0x82>>),
      qcheck.return(<<0xf0, 0x9f, 0x98>>),
    ])

  let byte_gen =
    qcheck.list_from(qcheck.bounded_int(0, 255))
    |> qcheck.map(bit_array_from_bytes)

  let case_gen =
    qcheck.map3(
      byte_gen,
      bad_non_utf8,
      qcheck.bounded_int(-100, 100),
      fn(prefix: BitArray, bad: BitArray, non_binary: Int) -> #(BitArray, Int) {
        #(<<prefix:bits, 0x20, bad:bits>>, non_binary)
      },
    )

  albedo_property.run(80, case_gen, fn(sample: #(BitArray, Int)) -> Nil {
    let #(bad_bytes, non_binary) = sample

    let invalid_hash_img =
      credential_store.to_dynamic(#(
        image_tag,
        "image/png",
        #(stored_tag, bad_bytes, fn() -> Result(String, Nil) { Ok("AQ==") }),
        1,
        1,
        1,
      ))
    assert image_codec.stored_hash(invalid_hash_img) == Error(Nil)

    let non_binary_hash_img =
      credential_store.to_dynamic(#(
        image_tag,
        "image/png",
        #(stored_tag, non_binary, fn() -> Result(String, Nil) { Ok("AQ==") }),
        1,
        1,
        1,
      ))
    assert image_codec.stored_hash(non_binary_hash_img) == Error(Nil)

    // image_codec.canonical must not panic when given corrupt image tuples
    let corrupt_inline_img =
      credential_store.to_dynamic(#(
        image_tag,
        "image/png",
        #(inline_tag, bad_bytes),
        1,
        1,
        1,
      ))
    let corrupt_stored4_img =
      credential_store.to_dynamic(#(
        image_tag,
        "image/png",
        #(stored_tag, bad_bytes, 1, fn() -> Result(String, Nil) { Ok("AQ==") }),
        1,
        1,
        1,
      ))
    let _: Dynamic = image_codec.canonical(corrupt_inline_img)
    let _: Dynamic = image_codec.canonical(invalid_hash_img)
    let _: Dynamic = image_codec.canonical(corrupt_stored4_img)

    // transcript_codec.unpack accepts valid UTF-8 User ETF and rejects non-UTF-8 User ETF
    let valid_etf = encode_etf_user_binary(<<"hello":utf8>>)
    assert transcript_codec.unpack(valid_etf, fn(_: String) -> Result(
        String,
        Nil,
      ) {
        Error(Nil)
      })
      == Ok(model_types.User("hello"))

    let invalid_etf = encode_etf_user_binary(bad_bytes)
    assert transcript_codec.unpack(invalid_etf, fn(_: String) -> Result(
        String,
        Nil,
      ) {
        Error(Nil)
      })
      == Error(Nil)
  })
}

fn encode_etf_user_binary(payload: BitArray) -> BitArray {
  let byte_len = bit_array.byte_size(payload)
  <<
    131,
    104,
    2,
    97,
    1,
    104,
    2,
    100,
    4:size(16),
    "user":utf8,
    109,
    byte_len:size(32),
    payload:bits,
  >>
}

/// Text made of scalars, or raw bytes the caller may also pass.
type SliceText {
  Scalars(List(String))
  Raw(BitArray)
}

/// A slice starts at a scalar boundary or is refused, ends at the last
/// boundary its limit reaches, and is exactly the bytes between. For raw
/// bytes, a slice still never starts with a continuation byte. The model
/// takes boundaries from the scalars' own sizes.
pub fn content_slice_starts_and_ends_on_boundaries_property_test() -> Nil {
  let scalar =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("é"),
      qcheck.return("€"),
      qcheck.return("😀"),
    ])
  let text_gen =
    qcheck.from_generators(
      qcheck.map(qcheck.generic_list(scalar, qcheck.bounded_int(0, 8)), Scalars),
      [
        qcheck.map(
          qcheck.generic_list(
            qcheck.bounded_int(0, 255),
            qcheck.bounded_int(0, 12),
          ),
          fn(bytes) { Raw(bit_array_from_bytes(bytes)) },
        ),
      ],
    )
  let case_gen =
    qcheck.map3(
      text_gen,
      qcheck.bounded_int(0, 34),
      qcheck.bounded_int(0, 9),
      fn(text, offset, limit) { #(text, offset, limit) },
    )
  use #(text, offset, limit) <- albedo_property.run(300, case_gen)
  case text {
    Scalars(scalars) -> {
      assert_scalar_slice(scalars, offset, limit)
    }
    Raw(bytes) ->
      case http_api.content_slice(unchecked_text(bytes), offset, limit) {
        Error(_) -> Nil
        Ok(#(slice, end, _)) -> {
          assert end <= offset + limit
          case <<slice:utf8>> {
            <<first, _:bits>> -> {
              assert int.bitwise_and(first, 0xC0) != 0x80
            }
            _ -> Nil
          }
        }
      }
  }
}

fn assert_scalar_slice(scalars: List(String), offset: Int, limit: Int) -> Nil {
  let joined = string.concat(scalars)
  let size = string.code_unit_size(joined)
  let boundaries =
    list.scan(scalars, 0, fn(at, scalar) { at + string.code_unit_size(scalar) })
    |> list.prepend(0)
  let expected = case list.contains(boundaries, offset) {
    False -> Error("invalid content offset")
    True -> {
      let reach = int.min(size, offset + limit)
      let end =
        list.fold(boundaries, offset, fn(best, at) {
          case at <= reach && at > best {
            True -> at
            False -> best
          }
        })
      let assert Ok(slice) =
        bit_array.slice(<<joined:utf8>>, offset, end - offset)
      let assert Ok(slice) = bit_array.to_string(slice)
      Ok(#(slice, end, end == size))
    }
  }
  assert http_api.content_slice(joined, offset, limit) == expected
}

/// A UTF-8 quota body reaches the core unchanged; any other body becomes a
/// status 0 failure whose UTF-8 message quotes a bounded preview, however
/// long the body.
pub fn quota_responses_decode_strictly_property_test() -> Nil {
  let body_gen =
    qcheck.from_generators(qcheck.map(qcheck.string(), bit_array.from_string), [
      qcheck.map(
        qcheck.generic_list(
          qcheck.bounded_int(0, 255),
          qcheck.bounded_int(0, 700),
        ),
        bit_array_from_bytes,
      ),
    ])
  let case_gen = qcheck.tuple2(qcheck.bounded_int(100, 599), body_gen)
  use #(status, body) <- albedo_property.run(200, case_gen)
  let #(answered, text) = usage_feed.response_text(status, body)
  case bit_array.to_string(body) {
    Ok(expected) -> {
      assert #(answered, text) == #(status, expected)
    }
    Error(Nil) -> {
      assert answered == 0
      assert bit_array.is_utf8(<<text:utf8>>)
      assert string.code_unit_size(text) <= 1024
    }
  }
}

@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String

fn string_after(value: String, prefix: String) -> Result(String, Nil) {
  case string.starts_with(value, prefix) {
    True ->
      Ok(string.drop_start(value, string.length(prefix)))
      |> result.map(fn(rest: String) -> String { rest })
    False -> Error(Nil)
  }
}

fn bit_array_from_bytes(codes: List(Int)) -> BitArray {
  pack_bytes(codes, <<>>)
}

fn pack_bytes(codes: List(Int), acc: BitArray) -> BitArray {
  case codes {
    [] -> acc
    [code, ..rest] -> pack_bytes(rest, <<acc:bits, code:8>>)
  }
}
