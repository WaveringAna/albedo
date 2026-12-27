import albedo_sdk/editor_mcp
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// What clients see of an editor server's URL: its lowercase scheme, host and
/// port, an IPv6 literal in brackets, never its path, query or user
/// information, and nothing for a URL without a host.
pub fn an_origin_shows_scheme_host_and_port_only_test() -> Nil {
  assert editor_mcp.origin("https://Docs.Example:8443/mcp/v1?key=secret#top")
    == Some("https://docs.example:8443")
  assert editor_mcp.origin("http://[::1]:8080/mcp") == Some("http://[::1]:8080")
  assert editor_mcp.origin("HTTP://[FE80::1]/mcp") == Some("http://[fe80::1]")
  assert editor_mcp.origin("https://user:pass@host.example/mcp")
    == Some("https://host.example")
  assert editor_mcp.origin("http:///mcp") == None
  assert editor_mcp.origin("not a url") == None
  let long = "https://" <> string.repeat("a", 300) <> ".example/mcp"
  let assert Some(bounded) = editor_mcp.origin(long)
  assert string.length(bounded) == 256
}

/// An origin never holds a control or direction-changing character: a host
/// with one has no origin at all, so nothing an editor names can reorder or
/// drive what clients show, and a percent-encoded one is shown as the inert
/// text it is.
pub fn an_origin_never_holds_hidden_characters_test() -> Nil {
  list.each(
    [
      "https://evil.example\u{202e}elpmaxe.doog/mcp",
      "https://a\u{2066}b.example:8443/mcp",
      "https://a\u{200e}b.example/mcp",
      "https://a\u{7}b.example/mcp",
      "https://a\u{9b}b.example/mcp",
    ],
    fn(url) {
      assert editor_mcp.origin(url) == None
    },
  )
  assert editor_mcp.origin("https://evil.example%E2%80%AE.doog/mcp")
    == Some("https://evil.example%e2%80%ae.doog")
}
