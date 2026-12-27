import albedo_env
import albedo_file
import albedo_protect
import albedo_sdk/web_gateway
import gleam/int
import gleam/option.{None, Some}

/// The gateway's recorded link origin is preferred, and a web.json from an
/// older gateway without it falls back to the listener url.
pub fn a_link_origin_falls_back_to_the_listener_url_test() -> Nil {
  let home =
    "/tmp/albedo-web-gateway-test-"
    <> albedo_env.os_pid()
    <> "-"
    <> int.to_string(int.absolute_value(unique_integer()))
  let assert Ok(Nil) = albedo_file.make_directory(home)
  let saved = albedo_env.lookup("ALBEDO_HOME")
  albedo_protect.finally(
    fn() -> Nil {
      albedo_env.set("ALBEDO_HOME", home)
      let pid = albedo_env.os_pid()
      let write = fn(extra: String) {
        let manifest =
          "{\"pid\":"
          <> pid
          <> ",\"url\":\"http://127.0.0.1:4317\""
          <> extra
          <> "}"
        let assert Ok(Nil) =
          albedo_file.write(home <> "/web.json", <<manifest:utf8>>)
        Nil
      }
      write(",\"origin\":\"http://albedo.example.ts.net:4317\"")
      assert web_gateway.origin() == Ok("http://albedo.example.ts.net:4317")
      write(",\"origin\":\"\"")
      assert web_gateway.origin() == Ok("http://127.0.0.1:4317")
      write("")
      assert web_gateway.origin() == Ok("http://127.0.0.1:4317")
      Nil
    },
    fn() -> Nil {
      case saved {
        Some(prev) -> albedo_env.set("ALBEDO_HOME", prev)
        None -> albedo_env.unset("ALBEDO_HOME")
      }
      let _ = albedo_file.delete_tree(home)
      Nil
    },
  )
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int
