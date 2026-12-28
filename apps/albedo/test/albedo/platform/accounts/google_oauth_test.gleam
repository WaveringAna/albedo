// A refresh moves a stored token, so it is checked against a local token endpoint rather than a scripted model turn.
import albedo/support/scratch
import albedo/support/tcp
import albedo_file
import albedo_protect
import albedo_sdk/credentials
import albedo_sdk/google_oauth
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/result
import gleam/string
import gleeunit/should

const stale =
  "{\"type\":\"oauth\",\"access\":\"old\",\"refresh\":\"r1\",\"expires\":0,\"email\":\"a@example.com\"}"

const other =
  "{\"type\":\"oauth\",\"access\":\"keep\",\"refresh\":\"r2\",\"expires\":0,\"email\":\"b@example.com\"}"

/// Refreshes the first saved Google Colab account in `home` against the
/// token endpoint at `url`.
fn refresh_saved(home: String, url: String) -> Result(String, String) {
  let decoder = {
    use tokens <- decode.then(google_oauth.decoder())
    use email <- decode.optional_field("email", "", decode.string)
    decode.success(#(tokens, email))
  }
  let assert Ok([account, ..]) =
    credentials.accounts(home, "google-colab", decoder)
  google_oauth.renew(
    google_oauth.App("Google Colab", "id", "secret", url),
    account,
    decoder,
    fn(value) {
      case value.1 {
        "" -> value.0.refresh
        email -> email
      }
    },
    fn(value) { value.0 },
    fn(value, tokens) { #(tokens, value.1) },
    fn(value) {
      case value.0.access != "" && value.0.refresh != "" {
        True -> Ok(Nil)
        False -> Error("invalid")
      }
    },
  )
  |> result.map(fn(value) { credentials.value(value).0.access })
}

fn accounts(items: List(String)) -> String {
  "[" <> string.join(items, ",") <> "]"
}

pub fn a_stale_account_is_refreshed_saved_and_the_others_left_alone_test() -> Nil {
  let #(result, stored, form) =
    refresh(accounts([stale, other]), #(
      200,
      "{\"access_token\":\"new\",\"expires_in\":3600}",
    ))
  result |> should.equal(Ok("new"))
  string.contains(stored, "\"access\":\"new\"") |> should.be_true
  string.contains(stored, "\"refresh\":\"r1\"") |> should.be_true
  string.contains(stored, "\"access\":\"keep\"") |> should.be_true
  string.contains(form, "grant_type=refresh_token") |> should.be_true
  string.contains(form, "refresh_token=r1") |> should.be_true
}

pub fn a_rotated_refresh_token_replaces_the_old_one_test() -> Nil {
  let #(_, stored, _) =
    refresh(accounts([stale]), #(
      200,
      "{\"access_token\":\"new\",\"refresh_token\":\"r9\",\"expires_in\":3600}",
    ))
  string.contains(stored, "\"refresh\":\"r9\"") |> should.be_true
  string.contains(stored, "r1") |> should.be_false
}

pub fn a_refused_refresh_keeps_the_account_and_marks_it_for_sign_in_test() -> Nil {
  let #(result, stored, _) =
    refresh(accounts([stale]), #(400, "{\"error\":\"invalid_grant\"}"))
  result
  |> should.equal(Error(
    "Google Colab sign-in was refused; run /login to sign in again",
  ))
  string.contains(stored, "\"access\":\"old\"") |> should.be_true
  string.contains(stored, "\"needsSignIn\":true") |> should.be_true
}

pub fn a_failed_refresh_keeps_the_account_unmarked_test() -> Nil {
  let #(result, stored, _) =
    refresh(accounts([stale]), #(500, "{\"error\":\"backend\"}"))
  result |> should.equal(Error("Google Colab token refresh failed (500)"))
  string.contains(stored, "\"access\":\"old\"") |> should.be_true
  string.contains(stored, "needsSignIn") |> should.be_false
}

pub fn an_account_without_a_refresh_token_is_invalid_test() -> Nil {
  let #(result, _, _) =
    refresh(
      accounts(["{\"type\":\"oauth\",\"access\":\"old\",\"expires\":0}"]),
      #(200, "{}"),
    )
  result |> should.equal(Error("invalid"))
}

pub fn malformed_expiry_is_retained_without_attempting_an_exchange_test() -> Nil {
  let #(result, stored, form) =
    refresh(
      accounts([
        string.replace(stale, "\"expires\":0", "\"expires\":\"invalid\""),
      ]),
      #(200, "{}"),
    )
  result |> should.be_error
  form |> should.equal("no request")
  string.contains(stored, "\"access\":\"old\"") |> should.be_true
}

/// Refreshes the first account of `accounts`, a JSON list saved under
/// `google-colab`, against a one-shot token endpoint answering `answer`'s
/// status and body: the result, creds.json afterwards, and the form the
/// endpoint received, or "no request".
fn refresh(
  accounts: String,
  answer: #(Int, String),
) -> #(Result(String, String), String, String) {
  let home = scratch.directory("albedo-google-")
  let _ =
    scratch.write(
      home,
      "creds.json",
      "{\"accounts\":{\"google-colab\":" <> accounts <> "}}",
    )
  let #(url, await) = serve(answer.0, answer.1)
  use <- albedo_protect.finally(after: fn() {
    let _ = await()
    scratch.cleanup(home)
  })
  let result = refresh_saved(home, url)
  let assert Ok(stored) = albedo_file.read(albedo_file.join(home, "creds.json"))
  let assert Ok(stored) = bit_array.to_string(stored)
  #(result, stored, await())
}

/// A token endpoint and a function that closes it and returns the first
/// form it received. The form reaches the caller before the answer goes
/// out, so once the client has its answer the form is already queued;
/// closing the listener ends an endpoint nobody called.
fn serve(status: Int, body: String) -> #(String, fn() -> String) {
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  let forms = process.new_subject()
  process.spawn_unlinked(fn() { serve_all(listener, forms, status, body) })
  let url = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/token"
  #(url, fn() {
    tcp.close(listener)
    process.receive(forms, 0) |> result.unwrap("no request")
  })
}

fn serve_all(
  listener: tcp.Socket,
  forms: process.Subject(String),
  status: Int,
  body: String,
) -> Nil {
  case tcp.accept(listener) {
    Ok(socket) -> {
      let assert Ok(_request) = tcp.recv_packet(socket, 0, 30_000)
      let length = content_length(socket, 0)
      tcp.setopts(socket, [tcp.Packet(tcp.Raw)])
      let assert Ok(form) = tcp.recv(socket, length, 30_000)
      let assert Ok(form) = bit_array.to_string(form)
      process.send(forms, form)
      let answer = bit_array.from_string(body)
      let assert Ok(Nil) =
        tcp.send(
          socket,
          bit_array.concat([
            <<"HTTP/1.1 ", int.to_string(status):utf8, " X\r\n">>,
            <<"Content-Type: application/json\r\nConnection: close\r\n">>,
            <<
              "Content-Length: ",
              int.to_string(bit_array.byte_size(answer)):utf8,
            >>,
            <<"\r\n\r\n">>,
            answer,
          ]),
        )
      tcp.close(socket)
      serve_all(listener, forms, status, body)
    }
    Error(_) -> Nil
  }
}

/// Reads the request's headers and returns its `Content-Length`, or
/// `length` when it has none.
fn content_length(socket: tcp.Socket, length: Int) -> Int {
  let assert Ok(packet) = tcp.recv_packet(socket, 0, 30_000)
  let header = {
    use name <- decode.field(2, decode.dynamic)
    use value <- decode.field(4, decode.string)
    decode.success(#(name, value))
  }
  case packet == atom.to_dynamic(atom.create("http_eoh")) {
    True -> length
    False -> {
      let assert Ok(#(name, value)) = decode.run(packet, header)
      case name == atom.to_dynamic(atom.create("Content-Length")) {
        True -> {
          let assert Ok(length) = int.parse(value)
          content_length(socket, length)
        }
        False -> content_length(socket, length)
      }
    }
  }
}
