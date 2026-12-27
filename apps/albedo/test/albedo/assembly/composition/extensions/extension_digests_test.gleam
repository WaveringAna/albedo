//// Hashes and ids that extensions store or send.
////
//// Webhook signatures, proxy conversation names, and stored credential
//// fields all leave the daemon as text. A change of hex
//// case or bit layout would break a stored row or an upstream cache without
//// failing a scenario, so each value here is pinned to an expected encoding.
//// The seeds cover empty input, Unicode text, leading zero bytes, and signed
//// 64-bit overflow. albedo_bytes tests the digests and ids they build on.

import albedo/assembly/composition/sdk_c_support
import albedo_ext_proxy/extension as proxy
import albedo_ext_webhooks/ledger as webhooks
import albedo_property
import albedo_sdk/credentials
import gleam/bit_array
import gleam/crypto
import gleam/dynamic
import gleam/dynamic/decode
import gleam/string
import gleeunit/should
import qcheck

const unicode = "héllo wörld ✓ 🚀"

/// SHA-256 of this seed begins with a zero byte.
const zero_sha256 = "seed-93"

const body = <<"{\"event\":\"push\"}":utf8>>

const mac = "fa9ac3de029f5e967d289328ce5f550d49367ea440a4277db76c94951c370cfc"

pub fn webhook_signature_accepts_the_hmac_after_the_prefix_test() -> Nil {
  webhooks.verify(body, "sha256=" <> mac, "s3cr3t", "sha256=")
  |> should.be_true
  // Hex decoding has always accepted either case.
  webhooks.verify(body, "sha256=" <> string.uppercase(mac), "s3cr3t", "sha256=")
  |> should.be_true
  webhooks.verify(body, mac, "s3cr3t", "") |> should.be_true
}

/// A signature made with the secret over the body verifies, in either hex
/// case, and changing any one byte of the body, the secret, the prefix or
/// the hex refuses it.
pub fn webhook_signatures_verify_only_unchanged_test() -> Nil {
  let text = qcheck.string_from(qcheck.printable_ascii_codepoint())
  let generator = {
    use body <- qcheck.bind(qcheck.byte_aligned_bit_array())
    use secret <- qcheck.bind(qcheck.non_empty_string())
    use prefix <- qcheck.bind(
      qcheck.from_generators(qcheck.return("sha256="), [
        qcheck.return(""),
        qcheck.return("v1="),
        text,
      ]),
    )
    use at <- qcheck.map(qcheck.bounded_int(0, 1000))
    #(body, secret, prefix, at)
  }
  use #(body, secret, prefix, at) <- albedo_property.run(500, generator)
  let hex =
    crypto.hmac(body, crypto.Sha256, <<secret:utf8>>)
    |> bit_array.base16_encode
    |> string.lowercase
  assert webhooks.verify(body, prefix <> hex, secret, prefix)
  assert webhooks.verify(body, prefix <> string.uppercase(hex), secret, prefix)
  // One hex digit changed to another digit.
  let i = at % 64
  let digit = string.slice(hex, i, 1)
  let other = case digit {
    "0" -> "1"
    _ -> "0"
  }
  let changed = string.slice(hex, 0, i) <> other <> string.slice(hex, i + 1, 64)
  assert !webhooks.verify(body, prefix <> changed, secret, prefix)
  assert !webhooks.verify(
    body,
    prefix <> string.drop_end(hex, 1),
    secret,
    prefix,
  )
  assert !webhooks.verify(body, prefix <> hex <> "0", secret, prefix)
  assert !webhooks.verify(body, prefix <> hex, secret <> "x", prefix)
  assert !webhooks.verify(body, "x" <> prefix <> hex, secret, prefix)
  // The prefix with its first character changed, at the same length.
  case string.pop_grapheme(prefix) {
    Ok(#(first, rest)) -> {
      let swapped = case first {
        "a" -> "b"
        _ -> "a"
      }
      assert !webhooks.verify(body, swapped <> rest <> hex, secret, prefix)
    }
    Error(Nil) -> Nil
  }
  // One byte of the body flipped.
  let size = bit_array.byte_size(body)
  case size {
    0 -> {
      assert !webhooks.verify(<<0>>, prefix <> hex, secret, prefix)
    }
    _ -> {
      let j = at % size
      let assert Ok(before) = bit_array.slice(body, 0, j)
      let assert Ok(<<byte>>) = bit_array.slice(body, j, 1)
      let assert Ok(after) = bit_array.slice(body, j + 1, size - j - 1)
      let next = { byte + 1 } % 256
      let flipped = <<before:bits, next, after:bits>>
      assert !webhooks.verify(flipped, prefix <> hex, secret, prefix)
    }
  }
}

pub fn webhook_signature_rejects_malformed_or_wrong_headers_test() -> Nil {
  let check = fn(signature, secret) {
    webhooks.verify(body, signature, secret, "sha256=")
  }
  check("sha1=" <> mac, "s3cr3t") |> should.be_false
  check(mac, "s3cr3t") |> should.be_false
  check("sha256=" <> string.slice(mac, 0, 62), "s3cr3t") |> should.be_false
  check("sha256=" <> mac <> "00", "s3cr3t") |> should.be_false
  check("sha256=" <> string.slice(mac, 0, 63) <> "g", "s3cr3t")
  |> should.be_false
  check("sha256=" <> mac, "other") |> should.be_false
  check("", "s3cr3t") |> should.be_false
}

pub fn proxy_conversation_names_twelve_digest_bytes_test() -> Nil {
  proxy.conversation("") |> should.equal("proxy-e3b0c44298fc1c149afbf4c8")
  proxy.conversation(unicode) |> should.equal("proxy-c1a19c07e61550d4eb0bec9e")
  proxy.conversation(zero_sha256)
  |> should.equal("proxy-00f05cfecece11c31532119a")
}

pub fn credential_text_reads_only_string_fields_test() -> Nil {
  let credential =
    dynamic.properties([
      #(dynamic.string("apiKey"), dynamic.string("sk-1")),
      #(dynamic.string("label"), dynamic.int(5)),
    ])
  credentials.text(credential, "apiKey") |> should.equal("sk-1")
  credentials.text(credential, "label") |> should.equal("")
  credentials.text(credential, "missing") |> should.equal("")
  credentials.text(dynamic.string("not a map"), "apiKey") |> should.equal("")
  let lenient = {
    use key <- decode.optional_field("apiKey", "", credentials.lenient_text())
    use label <- decode.optional_field("label", "", credentials.lenient_text())
    decode.success(#(key, label))
  }
  decode.run(credential, lenient) |> should.equal(Ok(#("sk-1", "")))
}

pub fn non_binary_webhook_headers_are_false_test() -> Nil {
  sdk_c_support.webhook_headers()
}
