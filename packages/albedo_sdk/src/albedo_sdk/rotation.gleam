//// Rate-limit rotation for providers that hold several accounts or keys. A
//// request that hits a limit is recorded against its account and handed to
//// the next one with room; when none has room, a brief limit is waited out
//// and a lasting one fails fast. A 429 arrives before any output, so a retry
//// repeats nothing the model or the user saw. A limit can end before the
//// reset it named, so a limited account whose mark is old enough counts as
//// having room again (`accounts.ready`), and a success lifts its mark.
////
//// A provider supplies a `Pool`: how to find the session's account, how to
//// record a limit against one, and how to stream on one. `sdk/accounts`
//// holds the ordering and limit bookkeeping those usually share.

import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_clock
import albedo_model as types
import albedo_openai
import albedo_sdk/accounts
import albedo_sdk/extension
import albedo_sdk/observation
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A limit once recorded: whether it lasts, and whether another account still
/// has room. A brief limit is worth waiting for when every account has hit
/// it; for a lasting one a sibling may have room, but waiting is pointless.
pub type Marked {
  Marked(limit: types.Limit, room: Bool)
  Recorded(summary: Limited)
}

/// A rate or usage limit parsed from an account provider's 429 response.
pub type Limited {
  Limited(
    account: String,
    until: String,
    next: String,
    lasting: Bool,
    explanation: Option(String),
  )
}

/// Marks a successful limit decode against its lasting duration and sibling availability.
pub fn mark_limit(result: Result(Limited, a)) -> Option(Marked) {
  result
  |> result.map(Recorded)
  |> option.from_result
}

/// Formats a user-facing rate-limit or quota-exhausted explanation.
pub fn limit_message(head: String, next: String, none_left: String) -> String {
  case next {
    "" -> head <> "; " <> none_left
    _ -> next_turn_message(head, next)
  }
}

/// Explains that a request limit was hit and names the sibling account used next.
pub fn next_turn_message(head: String, next: String) -> String {
  head
  <> "; the next turn will use "
  <> next
  <> ". Send your message again to continue"
}

/// Guards upstream resolution against mismatched provider names and protocol requirements.
pub fn require_provider(
  context: extension.ModelContext,
  provider: String,
  label: String,
  protocol: types.Protocol,
  build: fn() -> Result(extension.Upstream, String),
) -> Option(Result(extension.Upstream, String)) {
  case context.provider == provider, context.protocol == protocol {
    False, _ -> None
    True, True -> Some(build())
    True, False ->
      Some(Error(
        label
        <> " provider requires the "
        <> types.protocol_name(protocol)
        <> " protocol",
      ))
  }
}

/// Tests whether two OpenAI client configurations share the same API key.
pub fn same_client(a: albedo_openai.Client, b: albedo_openai.Client) -> Bool {
  a.api_key == b.api_key
}

/// A non-secret account label for a key-authenticated client: the first
/// eight hex characters of the key's SHA-256, enough to tell siblings apart.
pub fn key_label(key: String) -> String {
  key_bytes_label(bit_array.from_string(key))
}

/// The `key_label` of a key held as raw bytes, such as one a hand-edited
/// creds.json stores as a list of byte values.
pub fn key_bytes_label(key: BitArray) -> String {
  key
  |> digest.sha256
  |> bit_array.base16_encode
  |> scalars.take(8)
  |> string.lowercase
}

pub type Pool(account) {
  Pool(
    /// The account the session should use now. Limited accounts come last,
    /// so after a `mark` this names a sibling when one has room.
    current: fn() -> Result(account, String),
    /// Records `limit` against `account`. None when it is not a limit this
    /// provider attributes to the account; it is then treated as brief and
    /// never moves the session.
    mark: fn(account, types.RateLimit) -> Option(Marked),
    same: fn(account, account) -> Bool,
    stream: fn(account, types.Request, fn(types.Event) -> types.Control) ->
      Result(types.Turn, types.Error),
    /// Records that the provider refused `account`'s credential (a 401), so
    /// `current` signs in afresh or moves to a sibling. A pool whose
    /// credential cannot be renewed, such as an API key, does nothing.
    reject: fn(account) -> Nil,
    /// Hears that a request on `account` succeeded, so a limit it was
    /// selected under has been lifted by the provider and can be dropped.
    succeeded: fn(account) -> Nil,
  )
}

/// How far one request may go looking for room: account hops left, waits
/// taken so far, and the sleep it uses (tests replace it).
pub type Budget {
  Budget(hops: Int, waits: Int, pause: fn(Int) -> Nil, renewed: Bool)
}

/// Accounts one request may move through after limits, beyond the first.
fn budget() -> Budget {
  Budget(8, 0, albedo_clock.sleep, False)
}

/// Backoff when every account is briefly limited: about a minute in all.
const waits = [4000, 8000, 15_000, 30_000]

/// Features the provider declares when resolving a route. Runtime policy, such
/// as the selected effort and catalog limits, applies after resolution.
pub type Features {
  Features(
    images: types.ImageLimits,
    output: extension.OutputCeiling,
    cache_marks: fn(types.Request) -> List(types.CacheMark),
    count: Option(fn(types.Request) -> Result(Int, types.Error)),
    files: Option(extension.Files),
    keeps_threads: Bool,
  )
}

/// By default the runtime sets the output ceiling and the provider manages
/// its own cache. The route has no count endpoint, file store or threads.
pub fn defaults() -> Features {
  Features(
    images: types.any_images,
    output: extension.NoCeiling,
    cache_marks: fn(_) { [] },
    count: None,
    files: None,
    keeps_threads: False,
  )
}

/// An upstream that rotates through `pool` starting from `first`. `explain`
/// is given the account the failing attempt went to, not necessarily `first`;
/// `label` names the account that served, without naming its credential;
/// `images` is what the model behind the pool accepts.
pub fn upstream(
  endpoint: String,
  protocol: types.Protocol,
  pool: Pool(account),
  first: account,
  explain: fn(account, types.Error, Option(Limited)) -> Option(String),
  label: fn(account) -> String,
  images: types.ImageLimits,
) -> extension.Upstream {
  configured(
    endpoint,
    protocol,
    pool,
    first,
    explain,
    label,
    Features(..defaults(), images:),
  )
}

/// Like `upstream`, with the features of the selected provider route.
pub fn configured(
  endpoint: String,
  protocol: types.Protocol,
  pool: Pool(account),
  first: account,
  explain: fn(account, types.Error, Option(Limited)) -> Option(String),
  label: fn(account) -> String,
  features: Features,
) -> extension.Upstream {
  let slot = new_slot()
  extension.Upstream(
    endpoint,
    protocol,
    fn(request, on_event) {
      use account <- result.try(
        pool.current() |> result.map_error(types.InvalidRequest),
      )
      accounts.served(slot, #(account, None))
      let observed =
        Pool(..pool, mark: fn(account, limit) {
          let marked = pool.mark(account, limit)
          case marked {
            Some(Recorded(summary)) ->
              accounts.served(slot, #(account, Some(summary)))
            _ -> Nil
          }
          marked
        })
      let budget = case request.options.patient {
        True -> budget()
        // No hop left and every wait taken: the first limit ends it.
        False -> Budget(..budget(), hops: 0, waits: list.length(waits))
      }
      stream(observed, account, request, on_event, budget, fn(account) {
        accounts.served(slot, #(account, None))
      })
    },
    fn(error) {
      let #(account, summary) = accounts.last_served(slot, #(first, None))
      explain(account, error, summary)
    },
    fn() {
      case string.trim(label(accounts.last_served(slot, #(first, None)).0)) {
        "" -> None
        account -> Some(account)
      }
    },
    cache_marks: features.cache_marks,
    images: features.images,
    output: features.output,
    resolved_effort: None,
    model_info: None,
    count: features.count,
    files: features.files,
    keeps_threads: features.keeps_threads,
  )
}

/// Streams on `account`, moving to siblings or waiting as limits allow, and
/// renewing a refused credential once: a token that expired or was revoked
/// is what a user would otherwise fix by sending the message again.
/// `on_account` hears each account an attempt is sent to after the first.
pub fn stream(
  pool: Pool(account),
  account: account,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
  budget: Budget,
  on_account: fn(account) -> Nil,
) -> Result(types.Turn, types.Error) {
  case pool.stream(account, request, on_event) {
    Error(types.Refused(types.CredentialRejected, ..)) as failed ->
      retry_rejected(
        pool,
        account,
        request,
        on_event,
        budget,
        on_account,
        failed,
      )
    Error(types.Refused(types.RateLimited(limit), ..)) as failed ->
      retry_rate_limited(
        pool,
        account,
        request,
        on_event,
        budget,
        on_account,
        limit,
        failed,
      )
    Ok(_) as served -> {
      pool.succeeded(account)
      served
    }
    other -> other
  }
}

fn retry_rejected(
  pool: Pool(account),
  account: account,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
  budget: Budget,
  on_account: fn(account) -> Nil,
  failed: Result(types.Turn, types.Error),
) -> Result(types.Turn, types.Error) {
  observation.count(observation.RotationCredentialRejected)
  pool.reject(account)
  let next = case budget.renewed {
    True -> None
    False -> next_distinct_account(pool, account)
  }
  case next {
    Some(next) -> {
      on_account(next)
      observation.count(observation.RotationHop)
      stream(
        pool,
        next,
        request,
        on_event,
        Budget(..budget, renewed: True),
        on_account,
      )
    }
    None -> exhausted(failed)
  }
}

fn retry_rate_limited(
  pool: Pool(account),
  account: account,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
  budget: Budget,
  on_account: fn(account) -> Nil,
  limit: types.RateLimit,
  failed: Result(types.Turn, types.Error),
) -> Result(types.Turn, types.Error) {
  observation.count(observation.RotationRateLimited)
  let marked = case pool.mark(account, limit) {
    Some(Recorded(summary)) ->
      Some(Marked(
        case summary.lasting {
          True -> types.Lasting
          False -> types.Brief
        },
        summary.next != "",
      ))
    other -> other
  }
  let next = case budget.hops > 0, marked {
    True, Some(Marked(_, True)) -> next_distinct_account(pool, account)
    _, _ -> None
  }
  case next, list.drop(waits, budget.waits), marked {
    Some(next), _, _ -> {
      on_account(next)
      observation.count(observation.RotationHop)
      stream(
        pool,
        next,
        request,
        on_event,
        Budget(..budget, hops: budget.hops - 1),
        on_account,
      )
    }
    None, _, Some(Marked(types.Lasting, _)) -> exhausted(failed)
    None, [delay, ..], _ ->
      wait_and_retry(pool, request, on_event, budget, on_account, delay, failed)
    None, [], _ -> exhausted(failed)
  }
}

fn next_distinct_account(
  pool: Pool(account),
  account: account,
) -> Option(account) {
  case pool.current() {
    Ok(next) ->
      case pool.same(next, account) {
        True -> None
        False -> Some(next)
      }
    Error(_) -> None
  }
}

fn wait_and_retry(
  pool: Pool(account),
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
  budget: Budget,
  on_account: fn(account) -> Nil,
  delay: Int,
  failed: Result(types.Turn, types.Error),
) -> Result(types.Turn, types.Error) {
  observation.count(observation.RotationWait)
  budget.pause(delay)
  case pool.current() {
    Ok(retry) -> {
      on_account(retry)
      stream(
        pool,
        retry,
        request,
        on_event,
        Budget(..budget, waits: budget.waits + 1),
        on_account,
      )
    }
    Error(_) -> exhausted(failed)
  }
}

// The request has no retry left, not necessarily an empty account pool.
fn exhausted(
  failed: Result(types.Turn, types.Error),
) -> Result(types.Turn, types.Error) {
  observation.count(observation.RotationExhausted)
  failed
}

type Slot

@external(erlang, "erlang", "make_ref")
fn new_slot() -> Slot
