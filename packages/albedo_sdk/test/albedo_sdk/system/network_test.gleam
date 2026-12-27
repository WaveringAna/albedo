import albedo_http/route.{HttpConnect, Proxy, Socks5, Socks5h}
import albedo_sdk/network
import albedo_sdk/settings
import gleam/dynamic
import gleam/list
import gleam/result
import gleeunit/should

pub fn parse_test() -> Nil {
  [
    #("socks5://127.0.0.1:1080", Ok(Proxy(Socks5, "127.0.0.1", 1080))),
    #("socks5h://proxy.example:1080", Ok(Proxy(Socks5h, "proxy.example", 1080))),
    #("http://[::1]:3128", Ok(Proxy(HttpConnect, "::1", 3128))),
  ]
  |> list.each(fn(entry) { network.parse(entry.0) |> should.equal(entry.1) })
  [
    "socks5://proxy.example", "socks5://proxy.example:0", "https://p.example:1",
    "socks5://user:secret@p.example:1", "http://p.example:1/",
    "http://p.example:1?q", "http://p.example:1#f", "socks5://:1080",
    "proxy.example:1080", "direct",
  ]
  |> list.filter(fn(url) { network.parse(url) |> result.is_ok })
  |> should.equal([])
}

pub fn check_test() -> Nil {
  let accept = settings.declaration(network.section()).accept
  let section = fn(fields) {
    list.map(fields, fn(field: #(String, List(#(String, String)))) {
      #(
        dynamic.string(field.0),
        dynamic.properties(
          list.map(field.1, fn(entry) {
            #(dynamic.string(entry.0), dynamic.string(entry.1))
          }),
        ),
      )
    })
    |> dynamic.properties
  }
  let tor = #("tor", "socks5h://127.0.0.1:9050")
  [
    [#("proxies", [tor]), #("services", [#("codex", "tor")])],
    [#("proxies", [tor]), #("profiles", [#("work", "tor")])],
    [#("services", [#("default", "direct"), #("claude", "direct")])],
  ]
  |> list.filter(fn(fields) { accept(section(fields)) |> result.is_error })
  |> should.equal([])
  [
    [#("proxies", [#("tor", "tor.example:9050")])],
    [#("services", [#("codex", "tor")])],
    [#("services", [#("nowhere", "direct")])],
    [#("services", [#("exa", "http://[::1]:3128")])],
    [#("profiles", [#("work", "socks5://p.example")])],
  ]
  |> list.filter(fn(fields) { accept(section(fields)) |> result.is_ok })
  |> should.equal([])
}
