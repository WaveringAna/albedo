//// The terminal socket's text frames (`http/connections/http_terminals`)
//// against `TerminalCommand` in docs/openapi.yaml: which frames are read, the
//// values an omitted size leaves for the handler, and the 64 KiB frame limit.

import albedo/http/connections/http_terminals
import albedo_sdk/http_api.{Failure}
import albedo_wire/unreferenced as wire
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn a_documented_command_is_read_test() -> Nil {
  let read = [
    #("{\"type\":\"ping\"}", wire.TerminalCommandPing),
    #(
      "{\"type\":\"parsed\",\"flow\":1,\"bytes\":16384}",
      wire.TerminalCommandParsed(1, 16_384),
    ),
    #(
      "{\"data\":\"ls\\n\",\"type\":\"input\"}",
      wire.TerminalCommandInput("ls\n"),
    ),
    #(
      "{\"type\":\"resize\",\"cols\":0,\"rows\":999}",
      wire.TerminalCommandResize(0, 999),
    ),
    #(
      "{\"type\":\"signal\",\"signal\":\"SIGINT\"}",
      wire.TerminalCommandSignal(wire.TerminalCommandSignalSignalSIGINT),
    ),
    #(
      "{\"type\":\"signal\",\"signal\":\"TERM\"}",
      wire.TerminalCommandSignal(wire.TerminalCommandSignalSignalTERM),
    ),
    #("{\"type\":\"restart\"}", wire.TerminalCommandRestart(None, None)),
    #(
      "{\"type\":\"restart\",\"rows\":10}",
      wire.TerminalCommandRestart(None, Some(10)),
    ),
  ]
  use #(text, command) <- list.each(read)
  assert http_terminals.parse_command(text) == Ok(command)
}

pub fn a_malformed_command_is_refused_test() -> Nil {
  use text <- list.each([
    "",
    "[]",
    "{}",
    "{\"type\":\"nope\"}",
    "{\"type\":\"ping\",\"data\":\"x\"}",
    "{\"type\":\"ping\",\"type\":\"ping\"}",
    "{\"type\":\"ping\"} {}",
    "{\"type\":\"parsed\",\"flow\":1,\"bytes\":-1}",
    "{\"type\":\"parsed\",\"bytes\":1}",
    "{\"type\":\"input\"}",
    "{\"type\":\"input\",\"data\":1}",
    "{\"type\":\"input\",\"data\":\"x\",\"unexpected\":true}",
    "{\"type\":\"resize\",\"cols\":80}",
    "{\"type\":\"resize\",\"cols\":\"80\",\"rows\":24}",
    "{\"type\":\"signal\",\"signal\":\"SIGUSR1\"}",
    "{\"type\":\"signal\",\"signal\":2}",
    "{\"type\":\"restart\",\"cols\":null}",
  ])
  let assert Error(Failure(400, "invalid_request", _)) =
    http_terminals.parse_command(text)
  Nil
}

pub fn a_frame_is_read_up_to_64_kib_test() -> Nil {
  let frame = fn(size) {
    let head = "{\"type\":\"input\",\"data\":\""
    head <> string.repeat("a", size - string.code_unit_size(head) - 2) <> "\"}"
  }
  let assert Ok(wire.TerminalCommandInput(_)) =
    http_terminals.parse_command(frame(65_536))
  let assert Error(Failure(400, "invalid_request", _)) =
    http_terminals.parse_command(frame(65_537))
  Nil
}
