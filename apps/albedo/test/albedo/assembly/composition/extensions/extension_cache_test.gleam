//// A sealed build caches extension declarations. Sign-in servers that a test
//// or a developer overrides through the environment must still be read when
//// a sign-in starts, not when the cache was written.

import albedo/assembly/composition/extension_cache
import albedo/assembly/composition/extensions
import albedo/support/scratch
import albedo/support/sdk_peer
import albedo_env
import albedo_file
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/oauth
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn cached_device_sign_ins_read_overrides_at_start_test() -> Nil {
  use endpoint <- with_overrides
  albedo_env.set("COPILOT_GITHUB_WEB", "http://write-time.invalid")
  albedo_env.set("OPENCODE_CONSOLE_SERVER", "http://write-time.invalid")
  let assert Ok(config) = write_and_read()
  albedo_env.set("COPILOT_GITHUB_WEB", endpoint)
  albedo_env.set("OPENCODE_CONSOLE_SERVER", endpoint)
  let copilot = start_error(config, "github-copilot")
  let opencode = start_error(config, "opencode-go")
  assert copilot == Ok("could not reach 127.0.0.1")
  assert opencode == Ok("could not reach 127.0.0.1")
}

/// The error the cached extension's device sign-in starts with.
fn start_error(config: extensions.Config, name: String) -> Result(String, Nil) {
  use found <- result.try(
    list.find(config.extensions, fn(declared) { declared.name == name }),
  )
  use start <- result.try(
    list.find_map(found.plugins, fn(plugin) {
      case plugin {
        extension.LoginPlugin(oauth.Login(callback: oauth.Device(start), ..)) ->
          Ok(start)
        _ -> Error(Nil)
      }
    }),
  )
  case start() {
    Error(reason) -> Ok(reason)
    Ok(_) -> Error(Nil)
  }
}

const digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

/// Writes a sealed-build extension cache into a scratch app directory and
/// reads it back, the way a sealed daemon boots from it.
fn write_and_read() -> Result(extensions.Config, String) {
  let directory = scratch.directory("extension-cache-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(directory) })
  case extension_cache.write(directory, digest, extensions.declared) {
    Ok(Nil) -> {
      let assert Ok(bytes) =
        albedo_file.read(albedo_file.join(directory, ".extensions.etf"))
      let #(key, config) = binary_to_term(bytes)
      assert key == digest
      Ok(config)
    }
    Error(reason) -> Error(string.inspect(reason))
  }
}

/// The cache holds `#(key, config)`, written by `extension_cache.write`.
@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray) -> #(String, extensions.Config)

/// Runs `body` with an endpoint that resets every connection, and restores
/// the two sign-in server overrides afterwards.
fn with_overrides(body: fn(String) -> Nil) -> Nil {
  let saved =
    list.map(["COPILOT_GITHUB_WEB", "OPENCODE_CONSOLE_SERVER"], fn(name) {
      #(name, albedo_env.lookup(name))
    })
  use <- albedo_protect.finally(after: fn() {
    list.each(saved, fn(entry) {
      case entry.1 {
        None -> albedo_env.unset(entry.0)
        Some(value) -> albedo_env.set(entry.0, value)
      }
    })
  })
  sdk_peer.with_unreachable(body)
}
