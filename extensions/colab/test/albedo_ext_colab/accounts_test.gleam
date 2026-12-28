//// Colab signs in with the selected Google Colab account, then the first,
//// read from a private home's creds.json. Each token here is fresh, so no
//// renewal reaches Google.

import albedo_ext_colab/accounts
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/string
import gleeunit/should

const fresh = "99999999999999"

pub fn colab_uses_the_selected_account_and_names_its_email_test() -> Nil {
  let selected =
    "{\"type\":\"oauth\",\"access\":\"second\",\"refresh\":\"r2\",\"expires\":"
    <> fresh
    <> ",\"email\":\"b@example.com\",\"selected\":true}"
  let first =
    "{\"type\":\"oauth\",\"access\":\"first\",\"refresh\":\"r1\",\"expires\":"
    <> fresh
    <> ",\"email\":\"a@example.com\"}"
  signed_in([first, selected])
  |> should.equal(Ok(#("second", "b@example.com")))
  signed_in([first, first])
  |> should.equal(Ok(#("first", "a@example.com")))
}

pub fn colab_with_no_account_says_to_sign_in_test() -> Nil {
  signed_in([])
  |> should.equal(Error(
    "Google Colab is not authenticated; run /login and add a Google Colab account",
  ))
}

pub fn unreadable_credentials_are_distinct_from_signing_out_test() -> Nil {
  assert signed_in(["{"]) == Error("Stored credentials are unreadable")
}

/// Sign in from a home whose creds.json holds `saved` as Google Colab's.
fn signed_in(saved: List(String)) -> Result(#(String, String), String) {
  let home = "/tmp/albedo-colab-" <> int.to_string(unique())
  let _ = ensure_dir(home <> "/")
  let _ =
    write_file(
      home <> "/creds.json",
      "{\"accounts\":{\"google-colab\":[" <> string.join(saved, ",") <> "]}}",
    )
  let answer = accounts.signed_in(home)
  let _ = del_dir_r(home)
  answer
}

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int
