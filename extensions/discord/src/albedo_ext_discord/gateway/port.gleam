//// The bot process the manager runs per bot: `albedo_discord.py` behind a
//// helper port. The manager drives it only through `Bot`, so a test can
//// hand the manager an `Opener` whose bots are plain processes.

import albedo_ports
import albedo_sdk/helper_port
import albedo_sdk/host_resources
import gleam/dynamic
import gleam/erlang/process
import gleam/json
import gleam/result

/// A running bot process: its pid (monitored by the manager), a request
/// to it, how to close it, and how to kill one too stuck to close.
pub type Bot {
  Bot(
    pid: process.Pid,
    call: fn(List(#(String, json.Json)), Int) -> Result(dynamic.Dynamic, String),
    close: fn() -> Nil,
    kill: fn() -> Nil,
  )
}

/// Starts a bot process with `env`; `on_line` hears each line it writes.
pub type Opener =
  fn(List(#(String, String)), fn(String) -> Nil) -> Result(Bot, String)

pub fn open(
  env: List(#(String, String)),
  on_line: fn(String) -> Nil,
) -> Result(Bot, String) {
  helper_port.open(
    host_resources.PythonScript(
      "runtime/services/albedo_discord.py",
      "discord",
      env,
      [
        albedo_ports.Line(65_536),
      ],
    ),
    on_line,
  )
  |> result.map(fn(helper) {
    Bot(
      helper_port.pid(helper),
      fn(fields, timeout) { helper_port.call(helper, fields, timeout) },
      fn() { helper_port.close(helper) },
      fn() { helper_port.kill(helper) },
    )
  })
}

pub fn pid(bot: Bot) -> process.Pid {
  bot.pid
}

pub fn call(
  bot: Bot,
  fields: List(#(String, json.Json)),
  timeout: Int,
) -> Result(dynamic.Dynamic, String) {
  bot.call(fields, timeout)
}

pub fn close(bot: Bot) -> Nil {
  bot.close()
}

pub fn kill(bot: Bot) -> Nil {
  bot.kill()
}
