//// Account quota, capacity routing, and exact pool ordering require provider
//// limit states and captured clocks the E2E fake provider cannot reproduce.

import albedo/support/scratch
import albedo_clock
import albedo_ext_claude/accounts as claude_accounts
import albedo_ext_claude/extension as claude
import albedo_ext_codex/accounts as codex_store
import albedo_ext_codex/extension as codex
import albedo_ext_codex/wire as codex_wire
import albedo_ext_openai/extension as openai
import albedo_ext_opencode_go/extension as opencode_go
import albedo_ext_opencode_go/wire as opencode_go_wire
import albedo_model as types
import albedo_model/refusal
import albedo_openai
import albedo_sdk/accounts
import albedo_sdk/auth_accounts
import albedo_sdk/credential_store
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment
import albedo_sdk/oauth
import albedo_sdk/rotation
import albedo_sdk/usage_feed
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit/should

fn request() -> types.Request {
  albedo_openai.request("gemini-3-flash", [types.User("hi")])
}

/// Answers 429 with `body` for the listed accounts and fails plainly for any
/// other, recording each account tried.
fn limited_stream(
  limited: List(String),
  refused: types.Error,
  tried: process.Subject(String),
  key: fn(account) -> String,
) -> fn(account, a, b) -> Result(c, types.Error) {
  fn(account, _request, _on_event) {
    process.send(tried, key(account))
    case list.contains(limited, key(account)) {
      True -> Error(refused)
      False -> Error(refusal.openai(500, "sibling answered"))
    }
  }
}

/// The limit a wire's refusal carries, as the rotation hands it to `mark`.
fn limit_of(refused: types.Error) -> types.RateLimit {
  let assert types.Refused(types.RateLimited(limit), ..) = refused
  limit
}

/// A rotation that ended on a 429 limit, whatever reset time it carried.
fn should_be_limited(outcome: Result(a, types.Error)) -> Nil {
  let assert Error(types.Refused(types.RateLimited(_), Some(429), _)) = outcome
  Nil
}

fn drain(tried: process.Subject(String), found: List(String)) -> List(String) {
  case process.receive(tried, 0) {
    Ok(token) -> drain(tried, [token, ..found])
    Error(_) -> list.reverse(found)
  }
}

fn no_wait(_: Int) -> Nil {
  panic as "a sibling had room; nothing should wait"
}

/// A request racing a cache's expiry, such as a warming ping, gives up at
/// its first limit: a sibling or a wait would land it after the cache is gone.
pub fn an_impatient_request_neither_hops_nor_waits_test() -> Nil {
  let tried = process.new_subject()
  let pool =
    rotation.Pool(
      current: fn() { Ok("a2") },
      mark: fn(_, _) { Some(rotation.Marked(types.Brief, True)) },
      same: fn(a, b) { a == b },
      stream: limited_stream(
        ["a1", "a2"],
        refusal.openai(429, "no capacity"),
        tried,
        fn(account) { account },
      ),
      reject: fn(_) { Nil },
      succeeded: fn(_) { Nil },
    )
  let upstream =
    rotation.upstream(
      "https://cloudcode.example",
      types.ChatCompletions,
      pool,
      "a1",
      fn(_, _, _) { None },
      fn(account) { account },
      types.any_images,
    )
  let ping =
    types.Request(
      ..request(),
      options: types.Options(..types.defaults, patient: False),
    )
  upstream.stream(ping, fn(_) { types.Continue })
  |> should_be_limited
  drain(tried, []) |> should.equal(["a2"])
}

const codex_accounts =
  "{\"accounts\":{\"openai-codex\":[{\"type\":\"oauth\",\"_albedo_account_id\":\"one\",\"access\":\"codex-one\",\"refresh\":\"refresh-one\",\"accountId\":\"acct-one\",\"expires\":9999999999999,\"selected\":true},{\"type\":\"oauth\",\"_albedo_account_id\":\"two\",\"access\":\"codex-two\",\"refresh\":\"refresh-two\",\"accountId\":\"acct-two\",\"expires\":9999999999999},{\"type\":\"oauth\",\"_albedo_account_id\":\"three\",\"access\":\"codex-three\",\"refresh\":\"refresh-three\",\"accountId\":\"acct-three\",\"expires\":9999999999999}]}}"

const codex_profiles =
  "{\"providers\":{\"plain\":{\"extension\":\"codex\"},\"pinned\":{\"extension\":\"codex\",\"accountId\":\"one\"},\"last\":{\"extension\":\"codex\",\"accountIds\":[\"one\"]},\"rotating\":{\"extension\":\"codex\",\"accountIds\":[\"one\",\"two\"]}}}"

pub fn codex_plain_rejected_account_does_not_switch_on_this_or_later_turns_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ = scratch.write(home, "creds.json", codex_accounts)
  let _ = scratch.write(home, "config.json", codex_profiles)
  let tried = process.new_subject()
  let pool =
    codex.profile_pool(home, "plain-session", "plain", fn(client, _, _) {
      process.send(tried, client.connection.api_key)
      Error(codex_wire.refusal(401, "revoked"))
    })
  let assert Ok(first) = pool.current()
  first.client.connection.api_key |> should.equal("codex-one")
  rotation.stream(
    pool,
    first,
    request(),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
  |> should.equal(Error(codex_wire.refusal(401, "revoked")))
  drain(tried, []) |> should.equal(["codex-one"])
  let assert Some(message) =
    codex.profile_failure(
      home,
      "plain",
      first,
      codex_wire.refusal(401, "revoked"),
    )
  string.ends_with(message, "run /login") |> should.be_true
  let assert Ok(again) = pool.current()
  again.client.connection.api_key |> should.equal("codex-one")
  scratch.cleanup(root)
}

pub fn codex_revocation_marks_the_account_and_rotation_skips_it_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ = scratch.write(home, "creds.json", codex_accounts)
  let _ = scratch.write(home, "config.json", codex_profiles)
  let tried = process.new_subject()
  let pool =
    codex.profile_pool(home, "rotate-session", "rotating", fn(client, _, _) {
      process.send(tried, client.connection.api_key)
      case client.connection.api_key {
        "codex-one" -> Error(codex_wire.refusal(401, "revoked"))
        _ -> Error(refusal.openai(500, "sibling answered"))
      }
    })
  let assert Ok(first) = pool.current()
  rotation.stream(
    pool,
    first,
    request(),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
  |> should.equal(Error(refusal.openai(500, "sibling answered")))
  drain(tried, []) |> should.equal(["codex-one", "codex-two"])
  // Pinned to, or rotating only through, the revoked account: it needs
  // sign-in, so nothing is left to use.
  list.each(["pinned", "last"], fn(profile) {
    let unavailable =
      codex.profile_pool(home, "unavailable", profile, plain_stream)
    unavailable.current() |> should.be_error
  })
  let assert Ok(second) = pool.current()
  pool.reject(second)
  // Account three is still saved but was never a member of this rotation.
  pool.current() |> should.be_error
  scratch.cleanup(root)
}

/// A compatible-endpoint stream for a pool whose stream reports no price here.
fn plain_stream(
  client: codex_wire.Client,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  codex_wire.stream(client, request, on_event)
}

pub fn codex_limit_summaries_only_offer_bound_accounts_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ = scratch.write(home, "creds.json", codex_accounts)
  let _ = scratch.write(home, "config.json", codex_profiles)
  let body =
    "{\"error\":{\"type\":\"usage_limit_reached\",\"resets_in_seconds\":3600}}"
  list.each(["plain", "pinned"], fn(profile) {
    let pool = codex.profile_pool(home, "limits", profile, plain_stream)
    let assert Ok(first) = pool.current()
    assert_no_limit_sibling(pool.mark(
      first,
      limit_of(codex_wire.refusal(429, body)),
    ))
  })
  let rotating = codex.profile_pool(home, "limits", "rotating", plain_stream)
  let assert Ok(second) = rotating.current()
  second.client.connection.api_key |> should.equal("codex-two")
  assert_no_limit_sibling(rotating.mark(
    second,
    limit_of(codex_wire.refusal(429, body)),
  ))
  scratch.cleanup(root)
}

/// Every account of the rotation is marked limited, and the provider has
/// since lifted the later mark early. The request tries the soonest reset,
/// then moves to the stale mark instead of failing, and the success lifts it.
pub fn codex_retries_a_stale_limit_and_a_success_lifts_it_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let soon = albedo_clock.system_ms() + 3_600_000
  let later = soon + 86_400_000
  let marked =
    codex_accounts
    |> string.replace(
      "\"accountId\":\"acct-one\",",
      "\"accountId\":\"acct-one\",\"limitedUntil\":"
        <> int.to_string(soon)
        <> ",",
    )
    |> string.replace(
      "\"accountId\":\"acct-two\",",
      "\"accountId\":\"acct-two\",\"limitedUntil\":"
        <> int.to_string(later)
        <> ",",
    )
  let _ = scratch.write(home, "creds.json", marked)
  let _ = scratch.write(home, "config.json", codex_profiles)
  let body =
    "{\"error\":{\"type\":\"usage_limit_reached\",\"resets_in_seconds\":3600}}"
  let tried = process.new_subject()
  let pool =
    codex.profile_pool(home, "stale-session", "rotating", fn(client, _, _) {
      process.send(tried, client.connection.api_key)
      case client.connection.api_key {
        "codex-one" -> Error(codex_wire.refusal(429, body))
        _ -> Ok(types.Turn(None, [], [], None, types.Complete, None, [], None))
      }
    })
  let assert Ok(first) = pool.current()
  let assert Ok(_) =
    rotation.stream(
      pool,
      first,
      request(),
      fn(_) { types.Continue },
      rotation.Budget(8, 0, no_wait, False),
      fn(_) { Nil },
    )
  drain(tried, []) |> should.equal(["codex-one", "codex-two"])
  let assert Ok(next) = pool.current()
  next.client.connection.api_key |> should.equal("codex-two")
  credentials.until(next.stored, None) |> should.equal(0)
  // The account that answered 429 again carries a fresh mark, so the next
  // request does not try it again before its reset or the probe interval.
  let assert Ok(stored) =
    credentials.accounts(home, "openai-codex", codex_store.decoder())
  let assert Ok(one) =
    list.find(stored, fn(account) { credentials.public_id(account) == "one" })
  credentials.ready(one, None, albedo_clock.system_ms()) |> should.be_false
  scratch.cleanup(root)
}

fn assert_no_limit_sibling(marked: Option(rotation.Marked)) -> Nil {
  let assert Some(rotation.Recorded(rotation.Limited(
    lasting: True,
    next: "",
    ..,
  ))) = marked
  Nil
}

fn key_accounts(provider: String, a: String, b: String) -> String {
  "{\"accounts\":{\""
  <> provider
  <> "\":[{\"type\":\"key\",\"_albedo_account_id\":\"one\",\"apiKey\":\""
  <> a
  <> "\",\"endpoint\":\"http://127.0.0.1:1/a\",\"label\":\"first\",\"selected\":true},{\"type\":\"key\",\"_albedo_account_id\":\"two\",\"apiKey\":\""
  <> b
  <> "\",\"endpoint\":\"http://127.0.0.1:1/b\",\"label\":\"second\"}]}}"
}

fn rotating_config(provider: String) -> String {
  "{\"providers\":{\"rotating\":{\"extension\":\""
  <> provider
  <> "\",\"accountIds\":[\"one\",\"two\"],\"protocol\":\"chat_completions\"}}}"
}

fn api_key(connection: key_accounts.Connection) -> String {
  connection.client.api_key
}

pub fn openai_rotates_only_between_explicit_key_accounts_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let first_key = "ka-" <> int.to_string(unique())
  let second_key = "kb-" <> int.to_string(unique())
  let _ = scratch.write(home, "config.json", rotating_config("openai"))
  let _ =
    scratch.write(
      home,
      "creds.json",
      key_accounts("openai", first_key, second_key),
    )
  let tried = process.new_subject()
  let body =
    "{\"error\":{\"message\":\"Account billing exhausted.\",\"code\":\"Throttling.AllocationQuota\"}}"
  let pool =
    openai.pool(
      home,
      "rotating",
      "key-session",
      types.ChatCompletions,
      key_environment.empty(),
    )
  let assert Ok(first) = pool.current()
  first.client.api_key |> should.equal(first_key)
  first.client.base_url |> should.equal("http://127.0.0.1:1/a")
  rotation.stream(
    rotation.Pool(
      ..pool,
      stream: limited_stream(
        [first_key],
        refusal.openai(429, body),
        tried,
        api_key,
      ),
    ),
    first,
    albedo_openai.request("qwen3.8-max", [types.User("hi")]),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
  |> should.equal(Error(refusal.openai(500, "sibling answered")))
  drain(tried, []) |> should.equal([first_key, second_key])
  // The limited key waits its turn; the sibling keeps its own base url.
  let assert Ok(next) = pool.current()
  next.client.api_key |> should.equal(second_key)
  next.client.base_url |> should.equal("http://127.0.0.1:1/b")
  scratch.cleanup(root)
}

/// A profile that names no account and keeps its own key, and a `first`
/// rotation, each send only their own key: a limit fails the request rather
/// than move it to another saved key.
pub fn plain_and_first_key_profiles_never_reach_another_saved_key_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let first_key = "ka-" <> int.to_string(unique())
  let second_key = "kb-" <> int.to_string(unique())
  let own_key = "own-" <> int.to_string(unique())
  let _ =
    scratch.write(
      home,
      "config.json",
      "{\"accountsVersion\":2,\"providers\":{\"first\":{\"extension\":\"openai\",\"accountIds\":[\"one\",\"two\"],\"rotation\":\"first\",\"protocol\":\"chat_completions\"},\"plain\":{\"extension\":\"openai\",\"baseUrl\":\"http://127.0.0.1:1/a\",\"protocol\":\"chat_completions\"}}}",
    )
  let saved = key_accounts("openai", first_key, second_key)
  let _ =
    scratch.write(
      home,
      "creds.json",
      string.drop_end(saved, 1)
        <> ",\"providers\":{\"plain\":{\"apiKey\":\""
        <> own_key
        <> "\"}}}",
    )
  let body =
    "{\"error\":{\"message\":\"Account billing exhausted.\",\"code\":\"Throttling.AllocationQuota\"}}"
  list.each([#("first", first_key), #("plain", own_key)], fn(entry) {
    let #(profile, key) = entry
    let tried = process.new_subject()
    let pool =
      openai.pool(
        home,
        profile,
        profile <> "-session",
        types.ChatCompletions,
        key_environment.empty(),
      )
    let assert Ok(account) = pool.current()
    assert account.client.api_key == key
    let outcome =
      rotation.stream(
        rotation.Pool(
          ..pool,
          stream: limited_stream(
            [first_key, second_key, own_key],
            refusal.openai(429, body),
            tried,
            api_key,
          ),
        ),
        account,
        albedo_openai.request("qwen3.8-max", [types.User("hi")]),
        fn(_) { types.Continue },
        rotation.Budget(8, 0, fn(_) { Nil }, False),
        fn(_) { Nil },
      )
    should_be_limited(outcome)
    assert list.unique(drain(tried, [])) == [key]
  })
  scratch.cleanup(root)
}

pub fn opencode_go_rotates_and_sends_session_header_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let first_key = "go-a-" <> int.to_string(unique())
  let second_key = "go-b-" <> int.to_string(unique())
  let _ = scratch.write(home, "config.json", rotating_config("opencode-go"))
  let _ =
    scratch.write(
      home,
      "creds.json",
      key_accounts("opencode-go", first_key, second_key),
    )
  let tried = process.new_subject()
  let body =
    "{\"error\":{\"type\":\"UsageLimit\",\"message\":\"Rolling 5h usage limit reached\"}}"
  let pool =
    opencode_go.pool(home, "rotating", "go-session", key_environment.empty())
  let assert Ok(first) = pool.current()
  first.client.connection.api_key |> should.equal(first_key)
  first.client.connection.base_url |> should.equal("http://127.0.0.1:1/a")
  opencode_go_wire.headers(first.client)
  |> list.contains(#("x-opencode-session", "go-session"))
  |> should.be_true
  rotation.stream(
    rotation.Pool(
      ..pool,
      stream: limited_stream(
        [first_key],
        opencode_go_wire.refusal(429, body),
        tried,
        fn(client: opencode_go.Connection) { client.client.connection.api_key },
      ),
    ),
    first,
    albedo_openai.request("glm-5.3-flash", [types.User("hi")]),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, no_wait, False),
    fn(_) { Nil },
  )
  |> should.equal(Error(refusal.openai(500, "sibling answered")))
  drain(tried, []) |> should.equal([first_key, second_key])
  let assert Ok(next) = pool.current()
  next.client.connection.api_key |> should.equal(second_key)
  next.client.connection.base_url |> should.equal("http://127.0.0.1:1/b")
  let pinned =
    "{\"providers\":{\"rotating\":{\"extension\":\"opencode-go\",\"accountId\":\"one\"}}}"
  let _ = scratch.write(home, "config.json", pinned)
  let fixed =
    opencode_go.pool(home, "rotating", "pinned", key_environment.empty())
  let assert Ok(fixed_first) = fixed.current()
  assert_no_limit_sibling(fixed.mark(
    fixed_first,
    limit_of(opencode_go_wire.refusal(429, body)),
  ))
  scratch.cleanup(root)
}

pub fn opencode_go_plain_and_pinned_profiles_do_not_hop_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let first_key = "go-fixed-" <> int.to_string(unique())
  let second_key = "go-unused-" <> int.to_string(unique())
  let _ =
    scratch.write(
      home,
      "creds.json",
      key_accounts("opencode-go", first_key, second_key),
    )
  let _ =
    scratch.write(
      home,
      "config.json",
      "{\"providers\":{\"pinned\":{\"extension\":\"opencode-go\",\"accountId\":\"one\"},\"plain\":{\"extension\":\"opencode-go\",\"apiKey\":\""
        <> first_key
        <> "\"},\"sibling\":{\"extension\":\"opencode-go\",\"apiKey\":\""
        <> second_key
        <> "\"}}}",
    )
  let body = "{\"error\":{\"type\":\"UsageLimit\"}}"
  list.each(["pinned", "plain"], fn(profile) {
    let tried = process.new_subject()
    let pool = opencode_go.pool(home, profile, profile, key_environment.empty())
    let assert Ok(first) = pool.current()
    first.client.connection.api_key |> should.equal(first_key)
    rotation.stream(
      rotation.Pool(
        ..pool,
        stream: limited_stream(
          [first_key],
          opencode_go_wire.refusal(429, body),
          tried,
          fn(client: opencode_go.Connection) {
            client.client.connection.api_key
          },
        ),
      ),
      first,
      request(),
      fn(_) { types.Continue },
      rotation.Budget(8, 0, no_wait, False),
      fn(_) { Nil },
    )
    |> should.equal(Error(opencode_go_wire.refusal(429, body)))
    drain(tried, []) |> should.equal([first_key])
    let assert Ok(again) = pool.current()
    again.client.connection.api_key |> should.equal(first_key)
  })
  scratch.cleanup(root)
}

pub fn opencode_go_missing_rotation_member_is_an_error_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ = scratch.write(home, "config.json", rotating_config("opencode-go"))
  let _ =
    scratch.write(home, "creds.json", "{\"accounts\":{\"opencode-go\":[]}}")
  let pool =
    opencode_go.pool(home, "rotating", "missing", key_environment.empty())
  pool.current() |> should.be_error
  scratch.cleanup(root)
}

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

pub fn account_order_keeps_selected_limited_and_tied_deadlines_distinct_test() -> Nil {
  let entries = [
    accounts.Entry("limited-selected", "a", True, 300, 100),
    accounts.Entry("open", "b", False, 0, 0),
    accounts.Entry("selected", "c", True, 0, 0),
    accounts.Entry("limited-first", "d", False, 200, 100),
    accounts.Entry("limited-second", "e", False, 200, 100),
  ]
  accounts.order(entries, "session", Some("b"), 100)
  |> should.equal([
    "selected",
    "open",
    "limited-first",
    "limited-second",
    "limited-selected",
  ])
  accounts.order(entries, "session", Some("a"), 100)
  |> should.equal([
    "selected",
    "open",
    "limited-first",
    "limited-second",
    "limited-selected",
  ])
  accounts.order([], "session", None, 100) |> should.equal([])
}

fn native_order(
  scope: String,
  values: List(Dict(String, Dynamic)),
  session: String,
  identity: fn(Dict(String, Dynamic)) -> String,
) -> List(Dict(String, Dynamic)) {
  accounts.arrange(scope, values, session, identity, raw, None)
}

@external(erlang, "gleam_stdlib", "identity")
fn raw(account: Dict(String, Dynamic)) -> Dynamic

pub fn native_order_only_reads_identity_for_usable_sticky_accounts_test() -> Nil {
  let account = dict.from_list([#("access", dynamic.string("unread token"))])
  let no_identity = fn(_) {
    panic as "this order does not need account identity"
  }
  native_order("identity-contract", [account], "unpinned", no_identity)
  |> should.equal([account])
  let _ = accounts.remember("identity-contract", "pinned", "chosen")
  let limited =
    dict.insert(
      account,
      "limitedUntil",
      dynamic.int(albedo_clock.system_ms() + 1_000_000),
    )
  native_order("identity-contract", [limited], "pinned", no_identity)
  |> should.equal([limited])
}

fn listed(
  rotation: credential_store.Rotation,
  scope: String,
  session: String,
  values: List(Dict(String, Dynamic)),
) -> List(String) {
  accounts.arrange_by(rotation, scope, values, session, name, raw, None)
  |> list.map(name)
}

fn name(account: Dict(String, Dynamic)) -> String {
  let assert Ok(value) = dict.get(account, "name")
  let assert Ok(name) = decode.run(value, decode.string)
  name
}

fn member(name: String) -> Dict(String, Dynamic) {
  dict.from_list([#("name", dynamic.string(name))])
}

fn limited_member(name: String, until: Int) -> Dict(String, Dynamic) {
  member(name) |> dict.insert("limitedUntil", dynamic.int(until))
}

/// Failover starts every new session on the first ready account, in list
/// order and whatever account is `selected`; a session stays where it was
/// given until that account is limited, then stays where it moved.
pub fn failover_starts_on_the_first_ready_account_and_keeps_the_session_test() -> Nil {
  let scope = "failover-" <> int.to_string(unique())
  let later = albedo_clock.system_ms() + 1_000_000
  let one = member("one")
  let two = member("two") |> dict.insert("selected", dynamic.bool(True))
  listed(credential_store.Failover, scope, "a", [one, two])
  |> should.equal(["one", "two"])
  listed(credential_store.Failover, scope, "b", [
    limited_member("one", later),
    two,
  ])
  |> should.equal(["two", "one"])
  accounts.remember(scope, "b", "two")
  // One is ready again: a new session starts there, session b stays on two.
  listed(credential_store.Failover, scope, "b", [one, two])
  |> should.equal(["two", "one"])
  listed(credential_store.Failover, scope, "c", [one, two])
  |> should.equal(["one", "two"])
}

/// Spread starts each new session on the ready account given out longest
/// ago, and never moves a session that still has its account.
pub fn spread_starts_each_new_session_on_the_next_account_test() -> Nil {
  let scope = "spread-" <> int.to_string(unique())
  let pool = [member("one"), member("two"), member("three")]
  let assign = fn(session) {
    let assert [first, ..] =
      listed(credential_store.Spread, scope, session, pool)
    accounts.remember(scope, session, first)
    first
  }
  list.map(["a", "b", "c", "d"], assign)
  |> should.equal(["one", "two", "three", "one"])
  // A session keeps its account on every later turn.
  assign("b") |> should.equal("two")
  assign("e") |> should.equal("two")
  // A limited account is passed over, and its session moves and stays.
  let later = albedo_clock.system_ms() + 1_000_000
  let limited = [member("one"), limited_member("two", later), member("three")]
  let assert ["three", "one", "two"] =
    listed(credential_store.Spread, scope, "b", limited)
  accounts.remember(scope, "b", "three")
  listed(credential_store.Spread, scope, "b", pool)
  |> list.first
  |> should.equal(Ok("three"))
}

/// A deleted or closed session gives its account back, and a signed-out
/// account loses its assignment stamp, so neither table outlives them.
pub fn forgetting_sessions_and_accounts_clears_their_entries_test() -> Nil {
  let scope = "forget-" <> int.to_string(unique())
  let session = "session-" <> int.to_string(unique())
  let pool = [member("one"), member("two")]
  accounts.remember(scope, session, "two")
  listed(credential_store.Failover, scope, session, pool)
  |> should.equal(["two", "one"])
  accounts.forget_session(session)
  listed(credential_store.Failover, scope, session, pool)
  |> should.equal(["one", "two"])
  // Two was given out last, so spread starts the next session on one; once
  // one is signed out and back, it counts as never given.
  accounts.remember(scope, "other-" <> session, "one")
  listed(credential_store.Spread, scope, "new-" <> session, pool)
  |> should.equal(["two", "one"])
  accounts.forget_account("one")
  listed(credential_store.Spread, scope, "new-" <> session, pool)
  |> should.equal(["one", "two"])
}

/// Every rotation leaves out an account that needs sign-in: a refused
/// renewal or an Antigravity suspension.
pub fn rotations_skip_accounts_that_need_sign_in_test() -> Nil {
  let scope = "signed-out-" <> int.to_string(unique())
  let refused =
    member("refused") |> dict.insert("needsSignIn", dynamic.bool(True))
  let suspended =
    member("suspended")
    |> dict.insert(
      "suspended",
      dynamic.properties([#(dynamic.string("reason"), dynamic.string("tos"))]),
    )
  list.each(
    [
      credential_store.Automatic,
      credential_store.Failover,
      credential_store.Spread,
      credential_store.First,
    ],
    fn(rotation) {
      listed(rotation, scope, "a", [refused, suspended, member("ready")])
      |> should.equal(["ready"])
    },
  )
}

// Header names follow Anthropic's rate-limit documentation, not captured
// responses.
pub fn claude_limit_reads_the_rejected_unified_windows_test() -> Nil {
  let now = 1_000_000_000
  let at = fn(seconds) { int.to_string(now / 1000 + seconds) }
  let five = #("anthropic-ratelimit-unified-5h-reset", at(3600))
  let seven = #("anthropic-ratelimit-unified-7d-reset", at(86_400))
  let rejected = #("anthropic-ratelimit-unified-status", "rejected")
  claude_accounts.limit_until(
    [
      rejected,
      #("anthropic-ratelimit-unified-5h-status", "rejected"),
      #("anthropic-ratelimit-unified-7d-status", "allowed"),
      five,
      seven,
    ],
    now,
  )
  |> should.equal(now + 3_600_000)
  claude_accounts.limit_until(
    [
      #("Anthropic-Ratelimit-Unified-Status", "rejected"),
      #("anthropic-ratelimit-unified-5h-status", "rejected"),
      #("anthropic-ratelimit-unified-7d-status", "rejected"),
      five,
      seven,
    ],
    now,
  )
  |> should.equal(now + 86_400_000)
  claude_accounts.limit_until(
    [rejected, #("anthropic-ratelimit-unified-reset", at(600))],
    now,
  )
  |> should.equal(now + 600_000)
  // A reset already past is no reset; retry-after, then a minute, follow.
  claude_accounts.limit_until(
    [
      rejected,
      #("anthropic-ratelimit-unified-reset", at(-5)),
      #("retry-after", "30"),
    ],
    now,
  )
  |> should.equal(now + 30_000)
  claude_accounts.limit_until([], now) |> should.equal(now + 60_000)
}

fn claude_login() -> oauth.Login {
  let assert Ok(login) =
    list.find_map(claude.extension().plugins, fn(plugin) {
      case plugin {
        extension.LoginPlugin(login) -> Ok(login)
        _ -> Error(Nil)
      }
    })
  login
}

/// A Claude sign-in as its exchange stores it, for a subscription.
fn claude_credential(
  token: String,
  subscriber: claude_accounts.Subscriber,
) -> Dynamic {
  let field = fn(name, value) {
    option.map(value, fn(text) { #(dynamic.string(name), dynamic.string(text)) })
  }
  [
    Some(#(dynamic.string("type"), dynamic.string("oauth"))),
    Some(#(dynamic.string("access"), dynamic.string("a-" <> token))),
    Some(#(dynamic.string("refresh"), dynamic.string("r-" <> token))),
    Some(#(dynamic.string("expires"), dynamic.int(9_999_999_999_999))),
    field(
      "accountId",
      Some(option.unwrap(
        claude_accounts.subscription_identity(subscriber),
        "fp-" <> token,
      )),
    ),
    field("email", subscriber.email),
    field("plan", subscriber.plan),
    field("accountUuid", subscriber.account),
    field("organizationUuid", subscriber.organization),
    field("organizationName", subscriber.organization_name),
  ]
  |> option.values
  |> dynamic.properties
}

fn claude_sign_in(creds: Dynamic, credential: Dynamic) -> #(String, Dynamic) {
  let login = claude_login()
  let assert Ok(signed_in) =
    auth_accounts.signed_in(
      creds,
      login.store,
      credential,
      login.account,
      login.account(credential).id,
      "claude",
    )
  signed_in
}

fn claude_labels(creds: Dynamic) -> List(#(String, String)) {
  let assert Ok(creds) = credential_store.object(creds)
  let assert Ok(saved) =
    dict.get(creds, "accounts") |> result.try(credential_store.object)
  credential_store.values(saved, "anthropic")
  |> list.map(fn(value) {
    let assert Ok(id) = credential_store.text(value, "_albedo_account_id")
    let assert Ok(label) = credential_store.text(value, "label")
    #(id, label)
  })
}

/// One Claude login belongs to a personal and a team organization on one
/// email: two accounts, the second told apart by its organization. A legacy
/// sign-in named by its token is replaced in place once it has learnt its
/// subscription, keeping its id and label.
pub fn claude_accounts_are_an_account_in_an_organization_test() -> Nil {
  let assert Ok(found) =
    claude_accounts.parse_subscriber(<<
      "{\"account\":{\"uuid\":\"acct\",\"email\":\"you@example.com\",\"has_claude_max\":true},\"organization\":{\"uuid\":\"org-team\",\"name\":\"Team Co\"}}":utf8,
    >>)
  found
  |> should.equal(claude_accounts.Subscriber(
    Some("acct"),
    Some("org-team"),
    Some("Team Co"),
    Some("you@example.com"),
    Some("Max"),
  ))
  let personal =
    claude_accounts.Subscriber(
      ..found,
      organization: Some("org-me"),
      organization_name: Some("Personal"),
    )
  // A legacy row: named by its token, with its subscription recorded since.
  let legacy =
    claude_credential(
      "old",
      claude_accounts.Subscriber(..personal, account: None, organization: None),
    )
  let assert Ok(legacy) = credential_store.object(legacy)
  let legacy =
    legacy
    |> dict.insert("accountUuid", dynamic.string("acct"))
    |> dict.insert("organizationUuid", dynamic.string("org-me"))
  let #(old, creds) =
    claude_sign_in(dynamic.properties([]), credential_store.to_dynamic(legacy))
  let #(team, creds) = claude_sign_in(creds, claude_credential("team", found))
  { old != team } |> should.be_true
  claude_labels(creds)
  |> should.equal([
    #(old, "you@example.com"),
    #(team, "you@example.com · Team Co"),
  ])
  // Signing in to the personal organization again replaces the legacy row.
  let #(again, creds) =
    claude_sign_in(creds, claude_credential("new", personal))
  again |> should.equal(old)
  claude_labels(creds)
  |> should.equal([
    #(old, "you@example.com"),
    #(team, "you@example.com · Team Co"),
  ])
}

/// A quota report with a spent window marks the Claude account until it
/// resets, so selection passes over it before a request is refused.
pub fn claude_quota_heal_marks_a_spent_account_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let account = fn(id) {
    "{\"type\":\"oauth\",\"access\":\"a-"
    <> id
    <> "\",\"refresh\":\"r-"
    <> id
    <> "\",\"expires\":9999999999999,\"accountId\":\""
    <> id
    <> "\"}"
  }
  let _ =
    scratch.write(
      home,
      "creds.json",
      "{\"accounts\":{\"anthropic\":["
        <> account("c1")
        <> ","
        <> account("c2")
        <> "]}}",
    )
  let session = "heal-" <> int.to_string(unique())
  let picked = fn() {
    let assert Ok(stored) = claude_accounts.select(home, session, "")
    credentials.value(stored).account_id
  }
  let reset = albedo_clock.system_ms() + 3_600_000
  let limit = fn(used) {
    usage_feed.Limit(
      "five_hour",
      "5h",
      Some(used),
      None,
      None,
      Some(reset),
      None,
      "ok",
      None,
    )
  }
  // Room left marks nothing.
  claude_accounts.heal(home, "c1", [limit(40.0)])
  claude_accounts.heal(home, "c1", [limit(100.0)])
  // A new session starts on the account with room.
  picked() |> should.equal(Some("c2"))
  let assert Ok(values) =
    credentials.accounts(home, "anthropic", claude_accounts.decoder())
  let assert [one, two] = values
  credentials.until(one, None) |> should.equal(reset)
  credentials.until(two, None) |> should.equal(0)
  scratch.cleanup(root)
}
