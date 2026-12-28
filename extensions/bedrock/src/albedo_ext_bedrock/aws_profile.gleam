//// AWS credential_process and static keys in the active shared profile.
//// Re-read each call; SSO, role chaining and instance metadata are not resolved.

import albedo_bytes/scalars
import albedo_env
import albedo_ext_bedrock/generated/unreferenced as sub
import albedo_file
import albedo_http/route
import albedo_ports/subprocess
import albedo_sdk/network_context
import aws_sigv4
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn resolve() -> Result(aws_sigv4.Credentials, String) {
  let profile = active_profile()
  let config =
    section(config_path(), config_header(profile)) |> result.unwrap(dict.new())
  let shared = section(credentials_path(), profile) |> result.unwrap(dict.new())
  // A complete static credential source wins over credential_process. Never
  // mix keys or session tokens from two files.
  case dict.has_key(shared, "aws_access_key_id") {
    True -> credentials_from_section(shared, profile)
    False ->
      case dict.has_key(config, "aws_access_key_id") {
        True -> credentials_from_section(config, profile)
        False ->
          case dict.get(config, "credential_process") {
            Ok(command) -> from_process(command)
            Error(_) -> credentials_from_section(config, profile)
          }
      }
  }
}

/// `AWS_REGION`, else `AWS_DEFAULT_REGION`, else the active `AWS_PROFILE`'s
/// own `region` key in `~/.aws/config` (every other field there, including
/// `credential_process`, is read the same way). `""` when none name one.
pub fn region() -> String {
  case albedo_env.get("AWS_REGION") {
    "" ->
      case albedo_env.get("AWS_DEFAULT_REGION") {
        "" -> profile_region()
        region -> region
      }
    region -> region
  }
}

fn profile_region() -> String {
  let profile = active_profile()
  case section(config_path(), config_header(profile)) {
    Ok(config) -> dict.get(config, "region") |> result.unwrap("")
    Error(Nil) -> ""
  }
}

fn active_profile() -> String {
  case albedo_env.get("AWS_PROFILE") {
    "" -> "default"
    name -> name
  }
}

fn from_process(command: String) -> Result(aws_sigv4.Credentials, String) {
  use _ <- result.try(case network_context.current() {
    route.Direct -> Ok(Nil)
    route.Proxy(..) ->
      Error("AWS credential_process cannot use a selected proxy route")
  })
  use argv <- result.try(command_argv(command))
  case argv {
    [] -> Error("empty credential_process")
    [program, ..args] -> {
      // A trusted user-configured AWS helper inherits the daemon environment.
      // The usage feed keeps its separate allowlist; supervision stays shared.
      let #(status, output) =
        subprocess.run_with_environment(program, args, None, Some(15_000), [])
      case status {
        0 -> credentials_from_process_output(output)
        _ -> Error("credential_process exited " <> int.to_string(status))
      }
    }
  }
}

/// Quote-aware argv only: no shell, interpolation, expansion or evaluation.
pub fn command_argv(command: String) -> Result(List(String), String) {
  argv_loop(string.to_graphemes(command), None, False, False, [], [])
}

fn argv_loop(
  chars: List(String),
  quote: option.Option(String),
  escaped: Bool,
  started: Bool,
  word: List(String),
  args: List(String),
) -> Result(List(String), String) {
  case chars {
    [] -> finish_argv(quote, escaped, started, word, args)
    [char, ..rest] if escaped ->
      argv_loop(rest, quote, False, True, escaped_word(quote, char, word), args)
    [char, ..rest] -> step_argv(char, rest, quote, started, word, args)
  }
}

fn finish_argv(
  quote: option.Option(String),
  escaped: Bool,
  started: Bool,
  word: List(String),
  args: List(String),
) -> Result(List(String), String) {
  case quote, escaped {
    None, False -> Ok(list.reverse(push_word(started, word, args)))
    _, _ -> Error("credential_process has an unfinished quote or escape")
  }
}

fn escaped_word(
  quote: option.Option(String),
  char: String,
  word: List(String),
) -> List(String) {
  case quote, char {
    Some("\""), "\n" -> word
    Some("\""), "\\" | Some("\""), "\"" | Some("\""), "$" | Some("\""), "`" -> [
      char,
      ..word
    ]
    Some("\""), _ -> [char, "\\", ..word]
    _, _ -> [char, ..word]
  }
}

fn step_argv(
  char: String,
  rest: List(String),
  quote: option.Option(String),
  started: Bool,
  word: List(String),
  args: List(String),
) -> Result(List(String), String) {
  case char, quote {
    "\\", Some("'") -> argv_loop(rest, quote, False, True, [char, ..word], args)
    "\\", _ -> argv_loop(rest, quote, True, True, word, args)
    "'", None -> argv_loop(rest, Some("'"), False, True, word, args)
    "\"", None -> argv_loop(rest, Some("\""), False, True, word, args)
    _, Some(open_quote) if char == open_quote ->
      argv_loop(rest, None, False, True, word, args)
    " ", None | "\t", None | "\n", None | "\r", None ->
      argv_loop(rest, None, False, False, [], push_word(started, word, args))
    _, _ -> argv_loop(rest, quote, False, True, [char, ..word], args)
  }
}

fn push_word(
  started: Bool,
  word: List(String),
  args: List(String),
) -> List(String) {
  use <- bool.guard(when: !started, return: args)
  [string.join(list.reverse(word), ""), ..args]
}

/// The pure half of `from_process`: a `credential_process`-documented JSON
/// reply, without running anything.
pub fn credentials_from_process_output(
  output: String,
) -> Result(aws_sigv4.Credentials, String) {
  json.parse(output, sub.credential_process_output_decoder())
  |> result.map(fn(creds) {
    aws_sigv4.Credentials(
      creds.access_key_id,
      creds.secret_access_key,
      option.flatten(creds.session_token),
    )
  })
  |> result.replace_error(
    "credential_process did not print the documented JSON",
  )
}

/// Static credentials from one parsed profile section, without touching disk.
pub fn credentials_from_section(
  creds: Dict(String, String),
  profile: String,
) -> Result(aws_sigv4.Credentials, String) {
  use access <- result.try(
    dict.get(creds, "aws_access_key_id")
    |> result.replace_error(
      "profile " <> profile <> " has no aws_access_key_id",
    ),
  )
  use secret <- result.try(
    dict.get(creds, "aws_secret_access_key")
    |> result.replace_error(
      "profile " <> profile <> " has no aws_secret_access_key",
    ),
  )
  let token = dict.get(creds, "aws_session_token") |> option.from_result
  Ok(aws_sigv4.Credentials(access, secret, token))
}

pub fn config_header(profile: String) -> String {
  case profile {
    "default" -> "default"
    _ -> "profile " <> profile
  }
}

fn config_path() -> String {
  case albedo_env.get("AWS_CONFIG_FILE") {
    "" -> albedo_env.get("HOME") <> "/.aws/config"
    path -> path
  }
}

fn credentials_path() -> String {
  case albedo_env.get("AWS_SHARED_CREDENTIALS_FILE") {
    "" -> albedo_env.get("HOME") <> "/.aws/credentials"
    path -> path
  }
}

/// `[header]`'s `key = value` lines, up to the next `[...]` line or EOF.
fn section(path: String, header: String) -> Result(Dict(String, String), Nil) {
  use text <- result.try(read_file(path))
  parse_section(text, header)
}

/// The pure half of `section`: INI text already in hand, no disk access.
pub fn parse_section(
  text: String,
  header: String,
) -> Result(Dict(String, String), Nil) {
  text
  |> string.split("\n")
  |> list.map(string.trim)
  |> find_section(header)
  |> option.to_result(Nil)
}

fn find_section(
  lines: List(String),
  header: String,
) -> option.Option(Dict(String, String)) {
  case lines {
    [] -> None
    [line, ..rest] ->
      case is_header(line, header) {
        True -> Some(collect(rest, dict.new()))
        False -> find_section(rest, header)
      }
  }
}

fn is_header(line: String, header: String) -> Bool {
  string.starts_with(line, "[")
  && string.ends_with(line, "]")
  && string.trim(scalars.take(scalars.drop(line, 1), scalars.length(line) - 2))
  == header
}

fn collect(
  lines: List(String),
  acc: Dict(String, String),
) -> Dict(String, String) {
  case lines {
    [] -> acc
    [line, ..rest] ->
      case string.starts_with(line, "[") {
        True -> acc
        False ->
          case string.split(line, "=") {
            [] | [_] -> collect(rest, acc)
            [key, ..value] ->
              collect(
                rest,
                dict.insert(
                  acc,
                  string.trim(key),
                  string.trim(string.join(value, "=")),
                ),
              )
          }
      }
  }
}

fn read_file(path: String) -> Result(String, Nil) {
  use bytes <- result.try(albedo_file.read(path) |> result.replace_error(Nil))
  bit_array.to_string(bytes) |> result.replace_error(Nil)
}
