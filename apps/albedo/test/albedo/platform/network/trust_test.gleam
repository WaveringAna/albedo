// The roots behind a known CA compromise are left out of the store every
// TLS client and the kernel's SSL_CERT_FILE trust, matched by public key.
// E2E cannot reach a server chained to those roots without the network.
import albedo/platform/network/trust
import albedo_property
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleeunit/should
import qcheck

/// `trust.without_blocked` over certificates of one type: DER binaries, or
/// the records `public_key:cacerts_get/0` answers.
fn without_blocked(certs: List(a)) -> List(a) {
  list.map(certs, to_dynamic)
  |> trust.without_blocked
  |> list.map(unsafe_coerce)
}

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_coerce(value: Dynamic) -> a

// emSign ECC Root CA - G3, which signed the leaked eMudhra intermediates.
const emsign_g3 =
  "MIICTjCCAdOgAwIBAgIKPPYHqWhwDtqLhDAKBggqhkjOPQQDAzBrMQswCQYDVQQGEwJJTjET"
  <> "MBEGA1UECxMKZW1TaWduIFBLSTElMCMGA1UEChMcZU11ZGhyYSBUZWNobm9sb2dpZXMgTGlt"
  <> "aXRlZDEgMB4GA1UEAxMXZW1TaWduIEVDQyBSb290IENBIC0gRzMwHhcNMTgwMjE4MTgzMDAw"
  <> "WhcNNDMwMjE4MTgzMDAwWjBrMQswCQYDVQQGEwJJTjETMBEGA1UECxMKZW1TaWduIFBLSTEl"
  <> "MCMGA1UEChMcZU11ZGhyYSBUZWNobm9sb2dpZXMgTGltaXRlZDEgMB4GA1UEAxMXZW1TaWdu"
  <> "IEVDQyBSb290IENBIC0gRzMwdjAQBgcqhkjOPQIBBgUrgQQAIgNiAAQjpQy4LRL1KPOxst3i"
  <> "AhKAnjlfSU2fySU0WXTsuwYc58Byr+iuL+FBVIcUqEqy6HyC5ltqtdyzdc6LBtCGI79G1Y4P"
  <> "PwT01xySfvalY8L1X44uT6EYGQIrMgqCZH0Wk9GjQjBAMB0GA1UdDgQWBBR8XQKEE9TMipuB"
  <> "zhccLikenEhjQjAOBgNVHQ8BAf8EBAMCAQYwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQD"
  <> "AwNpADBmAjEAvvNhzwIQHWSVB7gYboiFBS+DCBeQyh+KTOgNG3qxrdWBCUfvO6wIBHxcmbHt"
  <> "RwfSAjEAnbpV/KlK6O3t5nYBQnvI+GDZjVGLVTv7jHvrZQnD+JbNR6iC8hZVdyR+EhCVBCyj"

// AAA Certificate Services, which cross-signed the same intermediates.
const comodo_aaa =
  "MIIEMjCCAxqgAwIBAgIBATANBgkqhkiG9w0BAQUFADB7MQswCQYDVQQGEwJHQjEbMBkGA1UE"
  <> "CAwSR3JlYXRlciBNYW5jaGVzdGVyMRAwDgYDVQQHDAdTYWxmb3JkMRowGAYDVQQKDBFDb21v"
  <> "ZG8gQ0EgTGltaXRlZDEhMB8GA1UEAwwYQUFBIENlcnRpZmljYXRlIFNlcnZpY2VzMB4XDTA0"
  <> "MDEwMTAwMDAwMFoXDTI4MTIzMTIzNTk1OVowezELMAkGA1UEBhMCR0IxGzAZBgNVBAgMEkdy"
  <> "ZWF0ZXIgTWFuY2hlc3RlcjEQMA4GA1UEBwwHU2FsZm9yZDEaMBgGA1UECgwRQ29tb2RvIENB"
  <> "IExpbWl0ZWQxITAfBgNVBAMMGEFBQSBDZXJ0aWZpY2F0ZSBTZXJ2aWNlczCCASIwDQYJKoZI"
  <> "hvcNAQEBBQADggEPADCCAQoCggEBAL5AnfRu4ep2hxxNRUSOvkbIgwadwSr+GB+O5AL686td"
  <> "UIoWMQuaBtDFcCLNSS1UY8y2bmhGC1Pqy0wkwLxyTurxFa70VJoSCsN6sjNg4tqJVfMiWPPe"
  <> "3M/vg4aijJRPn2jymJBGhCfHdr/jzDUsi14HZGWCwEiwqJH5YZ92IFCokcdmtet4YgNW8Ioa"
  <> "E+oxox6gmf049vYnMlhvB/VruPsUK6+3qszWY19zjNoFmag4qMsXeDZRrOme9Hg6jc8P2ULi"
  <> "mAyrL58OAd7vn5lJ8S3frHRNG5i1R8XlKdH5kBjHYpy+g8cmez6KJcfA3Z3mNWgQIJ2P2N7S"
  <> "w4ScDV7oL8kCAwEAAaOBwDCBvTAdBgNVHQ4EFgQUoBEKIz6W8Qfs4q8p74Klf9AwpLQwDgYD"
  <> "VR0PAQH/BAQDAgEGMA8GA1UdEwEB/wQFMAMBAf8wewYDVR0fBHQwcjA4oDagNIYyaHR0cDov"
  <> "L2NybC5jb21vZG9jYS5jb20vQUFBQ2VydGlmaWNhdGVTZXJ2aWNlcy5jcmwwNqA0oDKGMGh0"
  <> "dHA6Ly9jcmwuY29tb2RvLm5ldC9BQUFDZXJ0aWZpY2F0ZVNlcnZpY2VzLmNybDANBgkqhkiG"
  <> "9w0BAQUFAAOCAQEACFb8AvCb6P+k+tZ7xkSAzk/ExfYAWMymtrwUSWgEdujm7l3sAg9g1o1Q"
  <> "GE8mTgHj5rCl7r+8dFRBv/38ErjHT1r0iWAFf2C3BUrz9vHCv8S5dIa2LX1rzNLzRt0vxuBq"
  <> "w8M0Ayx9lt1awg6nCpnBBYurDC/zXDrPbDdVCYfeU0BsWO/8tqtlbgT2G9w84FoVxp7Z8VlI"
  <> "MCFlA2zs6SFz7JsDoeA3raAVGI/6ugLOpyypEBMs1OUIJqsil2D4kF501KKaU73yqWjgom7C"
  <> "12yxow+ev+to51byrvLjKzg6CYG1a4XXvi3tPxq3smPi9WIsgtRqAEFQ8TmDn5XpNpaYbg=="

// emSign ECC Root CA - C3, the same vendor, untouched by the incident.
const emsign_c3 =
  "MIICKzCCAbGgAwIBAgIKe3G2gla4EnycqDAKBggqhkjOPQQDAzBaMQswCQYDVQQGEwJVUzET"
  <> "MBEGA1UECxMKZW1TaWduIFBLSTEUMBIGA1UEChMLZU11ZGhyYSBJbmMxIDAeBgNVBAMTF2Vt"
  <> "U2lnbiBFQ0MgUm9vdCBDQSAtIEMzMB4XDTE4MDIxODE4MzAwMFoXDTQzMDIxODE4MzAwMFow"
  <> "WjELMAkGA1UEBhMCVVMxEzARBgNVBAsTCmVtU2lnbiBQS0kxFDASBgNVBAoTC2VNdWRocmEg"
  <> "SW5jMSAwHgYDVQQDExdlbVNpZ24gRUNDIFJvb3QgQ0EgLSBDMzB2MBAGByqGSM49AgEGBSuB"
  <> "BAAiA2IABP2lYa57JhAd6bciMK4G9IGzsUJxlTm801Ljr6/58pc1kjZGDoeVjbk5Wum739D+"
  <> "yAdBPLtVb4OjavtisIGJAnB9SMVK4+kiVCJNk7tCDK93nCOmfddhEc5lx/h//vXyqaNCMEAw"
  <> "HQYDVR0OBBYEFPtaSNCAIEDyqOkAB2kZd6fmw/TPMA4GA1UdDwEB/wQEAwIBBjAPBgNVHRMB"
  <> "Af8EBTADAQH/MAoGCCqGSM49BAMDA2gAMGUCMQC02C8Cif22TGK6Q04ThHK1rt0c3ta13FaP"
  <> "WEBaLd4gTCKDypOofu4SQMfWh0/434UCMBwUZOR8loMRnLDRWmFLpg9J0wD8ofzkpf9/rdcw"
  <> "0Md3f76BB1UwUCAU9Vc4CqgxUQ=="

// emSign C3 with its issuer countryName re-tagged as a UTF8String, which
// the strict PKIX decoder rejects.
const emsign_c3_utf8_country =
  "MIICKzCCAbGgAwIBAgIKe3G2gla4EnycqDAKBggqhkjOPQQDAzBaMQswCQYDVQQGDAJVUzET"
  <> "MBEGA1UECxMKZW1TaWduIFBLSTEUMBIGA1UEChMLZU11ZGhyYSBJbmMxIDAeBgNVBAMTF2Vt"
  <> "U2lnbiBFQ0MgUm9vdCBDQSAtIEMzMB4XDTE4MDIxODE4MzAwMFoXDTQzMDIxODE4MzAwMFow"
  <> "WjELMAkGA1UEBhMCVVMxEzARBgNVBAsTCmVtU2lnbiBQS0kxFDASBgNVBAoTC2VNdWRocmEg"
  <> "SW5jMSAwHgYDVQQDExdlbVNpZ24gRUNDIFJvb3QgQ0EgLSBDMzB2MBAGByqGSM49AgEGBSuB"
  <> "BAAiA2IABP2lYa57JhAd6bciMK4G9IGzsUJxlTm801Ljr6/58pc1kjZGDoeVjbk5Wum739D+"
  <> "yAdBPLtVb4OjavtisIGJAnB9SMVK4+kiVCJNk7tCDK93nCOmfddhEc5lx/h//vXyqaNCMEAw"
  <> "HQYDVR0OBBYEFPtaSNCAIEDyqOkAB2kZd6fmw/TPMA4GA1UdDwEB/wQEAwIBBjAPBgNVHRMB"
  <> "Af8EBTADAQH/MAoGCCqGSM49BAMDA2gAMGUCMQC02C8Cif22TGK6Q04ThHK1rt0c3ta13FaP"
  <> "WEBaLd4gTCKDypOofu4SQMfWh0/434UCMBwUZOR8loMRnLDRWmFLpg9J0wD8ofzkpf9/rdcw"
  <> "0Md3f76BB1UwUCAU9Vc4CqgxUQ=="

// emSign G3, blocked, with the same re-tag.
const emsign_g3_utf8_country =
  "MIICTjCCAdOgAwIBAgIKPPYHqWhwDtqLhDAKBggqhkjOPQQDAzBrMQswCQYDVQQGDAJJTjET"
  <> "MBEGA1UECxMKZW1TaWduIFBLSTElMCMGA1UEChMcZU11ZGhyYSBUZWNobm9sb2dpZXMgTGlt"
  <> "aXRlZDEgMB4GA1UEAxMXZW1TaWduIEVDQyBSb290IENBIC0gRzMwHhcNMTgwMjE4MTgzMDAw"
  <> "WhcNNDMwMjE4MTgzMDAwWjBrMQswCQYDVQQGEwJJTjETMBEGA1UECxMKZW1TaWduIFBLSTEl"
  <> "MCMGA1UEChMcZU11ZGhyYSBUZWNobm9sb2dpZXMgTGltaXRlZDEgMB4GA1UEAxMXZW1TaWdu"
  <> "IEVDQyBSb290IENBIC0gRzMwdjAQBgcqhkjOPQIBBgUrgQQAIgNiAAQjpQy4LRL1KPOxst3i"
  <> "AhKAnjlfSU2fySU0WXTsuwYc58Byr+iuL+FBVIcUqEqy6HyC5ltqtdyzdc6LBtCGI79G1Y4P"
  <> "PwT01xySfvalY8L1X44uT6EYGQIrMgqCZH0Wk9GjQjBAMB0GA1UdDgQWBBR8XQKEE9TMipuB"
  <> "zhccLikenEhjQjAOBgNVHQ8BAf8EBAMCAQYwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQD"
  <> "AwNpADBmAjEAvvNhzwIQHWSVB7gYboiFBS+DCBeQyh+KTOgNG3qxrdWBCUfvO6wIBHxcmbHt"
  <> "RwfSAjEAnbpV/KlK6O3t5nYBQnvI+GDZjVGLVTv7jHvrZQnD+JbNR6iC8hZVdyR+EhCVBCyj"

fn der(base64: String) -> BitArray {
  let assert Ok(der) = bit_array.base64_decode(base64)
  der
}

/// A certificate in the test's pool: whether it stays in the store.
type Known {
  Known(base64: String, kept: Bool)
}

/// Any mix of the fixtures, repeated and in any order, in either form the
/// store hands out, loses exactly the blocked roots, the undecodable
/// certificates, and the blocked roots the strict decoder rejects, and keeps
/// every other certificate, malformed or not, in order. One store cert the
/// strict decoder rejects must not fail every TLS client.
pub fn exactly_the_blocked_and_undecodable_certificates_are_dropped_test() -> Nil {
  let pool = [
    Known(emsign_g3, False),
    Known(comodo_aaa, False),
    Known(emsign_g3_utf8_country, False),
    Known(emsign_c3, True),
    Known(emsign_c3_utf8_country, True),
  ]
  let garbage = <<"not a certificate">>
  use #(picks, records) <- albedo_property.run(
    100,
    qcheck.tuple2(
      qcheck.generic_list(qcheck.bounded_int(0, 5), qcheck.bounded_int(0, 8)),
      qcheck.bool(),
    ),
  )
  let chosen =
    list.map(picks, fn(pick) {
      case list.drop(pool, pick) {
        [known, ..] -> #(der(known.base64), known.kept)
        [] -> #(garbage, False)
      }
    })
  let expected =
    list.filter(chosen, fn(entry) { entry.1 })
    |> list.map(fn(entry) { entry.0 })
  case records {
    // public_key:cacerts_get() hands out #cert{der, otp} records.
    True -> {
      let record = fn(der) { #(atom.create("cert"), der, Nil) }
      assert without_blocked(list.map(chosen, fn(entry) { record(entry.0) }))
        == list.map(expected, record)
    }
    False -> {
      assert without_blocked(list.map(chosen, fn(entry) { entry.0 }))
        == expected
    }
  }
}

// SSL_CERT_FILE is read block by block: one block that does not decode is
// skipped, so the blocked roots are still left out of the bundle the kernel
// and its jobs get, instead of the whole file passing through unfiltered.
pub fn a_bundle_with_a_broken_block_is_still_filtered_test() -> Nil {
  let block = fn(base64) {
    "-----BEGIN CERTIFICATE-----\n" <> base64 <> "\n-----END CERTIFICATE-----\n"
  }
  let pem = block(emsign_c3) <> block("not base64 at all!!") <> block(emsign_g3)
  trust.certificates(bit_array.from_string(pem))
  |> without_blocked
  |> should.equal([der(emsign_c3)])
}
