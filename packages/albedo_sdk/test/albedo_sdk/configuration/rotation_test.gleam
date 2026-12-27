//// How one request moves through an account pool on limits and refused
//// credentials (auth.md "Rotation"). The defects: an extra hop or wait, a
//// renewal retried twice, a hop on a limit the provider did not attribute to
//// the account, a wait on a lasting limit, a hop to an account that is also
//// limited, an impatient request that hops or waits, and a request that keeps
//// going after an answer or a failure. A fake pool scripts each attempt's
//// outcome and records every attempt and pause.

import albedo_model as types
import albedo_openai
import albedo_property
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment
import albedo_sdk/rotation
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import qcheck.{type Generator}

const waits = [4000, 8000, 15_000, 30_000]

type Outcome {
  Answer
  Brief
  Lasting
  /// A limit the provider does not attribute to the account.
  Unattributed
  Rejected
  Failed
}

type Case {
  Case(accounts: Int, renewable: Bool, patient: Bool, script: List(Outcome))
}

/// An account and its credential's generation, which a renewal advances.
type Account {
  Account(id: Int, generation: Int)
}

/// One attempt as the pool saw it: the account, what it answered, and which
/// accounts were limited when it answered.
type Attempt {
  Attempt(account: Account, outcome: Outcome, limited: Dict(Int, Outcome))
}

type Pool {
  Pool(
    limited: Dict(Int, Outcome),
    sticky: Int,
    generations: Dict(Int, Int),
    script: List(Outcome),
    attempts: List(Attempt),
    pauses: List(Int),
  )
}

pub type Atom

pub fn a_request_moves_through_its_pool_only_as_rotation_allows_test_() -> albedo_property.Timed {
  albedo_property.within(3600, fn() {
    use case_ <- albedo_property.run(500, case_())
    let #(result, attempts, pauses) = run(case_)
    let assert [first, ..] = attempts
    assert first.account == Account(0, 0)
    assert list.length(attempts) <= 1 + 8 + 4 + 1
    assert list.take(waits, list.length(pauses)) == pauses
      as "pauses are not the documented backoff"
    case case_.patient {
      True -> Nil
      False -> {
        assert pauses == [] as "an impatient request waited"
        assert list.all(attempts, fn(attempt) { attempt.account.id == 0 })
          as "an impatient request hopped"
      }
    }
    // The last attempt's outcome is the result.
    let assert Ok(last) = list.last(attempts)
    assert case result {
      Ok(_) -> last.outcome == Answer
      Error(_) -> last.outcome != Answer
    }
    let renewals =
      list.window_by_2(attempts)
      |> list.filter(fn(pair) {
        { pair.1 }.account.id == { pair.0 }.account.id
        && { pair.1 }.account.generation > { pair.0 }.account.generation
      })
    assert list.length(renewals) <= 1 as "a credential was renewed twice"
    check_steps(attempts, pauses, case_)
  })
}

pub fn backoff_precedes_account_selection_test() -> Nil {
  let refused =
    types.Refused(
      types.RateLimited(types.RateLimit(None, None, None)),
      Some(429),
      "",
    )
  let available = process.new_subject()
  let pool =
    rotation.Pool(
      current: fn() {
        process.receive(available, 0)
        |> result.replace_error("still cooling down")
      },
      mark: fn(_, _) { Some(rotation.Marked(types.Brief, False)) },
      same: fn(a, b) { a == b },
      stream: fn(account, _, _) {
        case account {
          "limited" -> Error(refused)
          _ -> Error(types.InvalidRequest("recovered account served"))
        }
      },
      reject: fn(_) { Nil },
      succeeded: fn(_) { Nil },
    )
  let budget =
    rotation.Budget(0, 0, fn(_) { process.send(available, "recovered") }, False)
  let result =
    rotation.stream(
      pool,
      "limited",
      request(),
      fn(_) { types.Continue },
      budget,
      fn(_) { Nil },
    )
  assert result == Error(types.InvalidRequest("recovered account served"))
  Nil
}

/// A success is what tells a limited account's mark is stale, so the pool
/// hears it for the account that answered, and only after an answer.
pub fn the_pool_hears_which_account_answered_test() -> Nil {
  let refused =
    types.Refused(
      types.RateLimited(types.RateLimit(Some(types.Lasting), Some(1), None)),
      Some(429),
      "",
    )
  let heard = process.new_subject()
  let pool =
    rotation.Pool(
      current: fn() { Ok("stale") },
      mark: fn(_, _) { Some(rotation.Marked(types.Lasting, True)) },
      same: fn(a, b) { a == b },
      stream: fn(account, _, _) {
        case account {
          "limited" -> Error(refused)
          _ ->
            Ok(types.Turn(None, [], [], None, types.Complete, None, [], None))
        }
      },
      reject: fn(_) { Nil },
      succeeded: fn(account) { process.send(heard, account) },
    )
  let assert Ok(_) =
    rotation.stream(
      pool,
      "limited",
      request(),
      fn(_) { types.Continue },
      rotation.Budget(8, 0, fn(_) { panic as "nothing should wait" }, False),
      fn(_) { Nil },
    )
  assert process.receive(heard, 0) == Ok("stale")
  assert process.receive(heard, 0) == Error(Nil)
}

pub fn route_features_do_not_reselect_the_first_connection_test() -> Nil {
  let profile =
    key_accounts.Profile("", "test", "test", key_environment.empty())
  let first =
    key_accounts.Connection(
      key_accounts.anonymous(profile, "https://example.test"),
      albedo_openai.client(types.Responses, "https://example.test/v1", ""),
    )
  let pool =
    key_accounts.pool(
      fn() { panic as "route construction must use the first connection" },
      fn(_) { Ok(first.client) },
      fn(_, _, _) { panic as "no stream expected" },
    )
  let plain = key_accounts.upstream(pool, first, fn(_) { None })
  assert plain.images == types.any_images
  assert plain.output == extension.NoCeiling
  assert plain.cache_marks(request()) == []
  assert plain.count == None
  assert plain.files == None
  assert !plain.keeps_threads

  let marks = [types.CacheMark(types.ToolsSpan, 300)]
  let features =
    rotation.Features(
      images: types.anthropic_images,
      output: extension.ProviderCeiling,
      cache_marks: fn(_) { marks },
      count: Some(fn(_) { Ok(42) }),
      files: Some(
        extension.Files(fn(name, _, _) { Ok(name) }, fn(_) { Ok(Nil) }),
      ),
      keeps_threads: True,
    )
  let route = key_accounts.configured(pool, first, fn(_) { None }, features)
  assert route.endpoint == first.client.base_url
  assert route.protocol == types.Responses
  assert route.images == types.anthropic_images
  assert route.output == extension.ProviderCeiling
  assert route.cache_marks(request()) == marks
  let assert Some(count) = route.count
  assert count(request()) == Ok(42)
  let assert Some(files) = route.files
  assert files.upload("image", "image/png", <<>>) == Ok("image")
  assert route.keeps_threads
}

pub fn upstream_explains_the_limit_recorded_by_the_attempt_test() -> Nil {
  let summary = rotation.Limited("first", "12:00", "second", True, None)
  let refused =
    types.Refused(
      types.RateLimited(types.RateLimit(None, None, None)),
      Some(429),
      "",
    )
  let pool =
    rotation.Pool(
      current: fn() { Ok("first") },
      mark: fn(_, _) { rotation.mark_limit(Ok(summary)) },
      same: fn(a, b) { a == b },
      stream: fn(_, _, _) { Error(refused) },
      reject: fn(_) { Nil },
      succeeded: fn(_) { Nil },
    )
  let upstream =
    rotation.upstream(
      "",
      types.ChatCompletions,
      pool,
      "",
      fn(account, _, marked) {
        assert account == "first"
        assert marked == Some(summary)
        Some("recorded")
      },
      fn(account) { account },
      types.any_images,
    )
  let impatient =
    types.Request(
      ..request(),
      options: types.Options(..types.defaults, patient: False),
    )
  let assert Error(error) = upstream.stream(impatient, fn(_) { types.Continue })
  assert upstream.explain(error) == Some("recorded")
  Nil
}

/// Each step from one attempt to the next follows the rule for the outcome
/// that caused it.
fn check_steps(attempts: List(Attempt), pauses: List(Int), case_: Case) -> Nil {
  let hops = case case_.patient {
    True -> 8
    False -> 0
  }
  let _ =
    list.window_by_2(attempts)
    |> list.fold(#(pauses, hops), fn(budget, pair) {
      check_step(budget, pair, case_)
    })
  Nil
}

fn check_step(
  budget: #(List(Int), Int),
  pair: #(Attempt, Attempt),
  case_: Case,
) -> #(List(Int), Int) {
  let #(pauses, hops) = budget
  let #(this, next) = pair
  let moved = next.account.id != this.account.id
  let room = has_room(case_, this)
  case this.outcome {
    Answer | Failed -> panic as "an attempt followed an answer or a failure"
    Rejected -> check_rejected_step(case_, this, next, moved, pauses, hops)
    Lasting -> check_lasting_step(this, next, moved, room, pauses, hops)
    Brief if room && hops > 0 -> check_brief_hop(this, next, moved, pauses, hops)
    Brief | Unattributed -> check_wait_step(this, next, moved, pauses, hops)
  }
}

fn has_room(case_: Case, this: Attempt) -> Bool {
  list.any(int_range(case_.accounts), fn(id) {
    id != this.account.id && !dict.has_key(this.limited, id)
  })
}

fn check_rejected_step(
  case_: Case,
  this: Attempt,
  next: Attempt,
  moved: Bool,
  pauses: List(Int),
  hops: Int,
) -> #(List(Int), Int) {
  let renewed = next.account.generation > this.account.generation
  assert case_.renewable && renewed && !moved
    as "a refused credential was not renewed in place"
  #(pauses, hops)
}

fn check_lasting_step(
  this: Attempt,
  next: Attempt,
  moved: Bool,
  room: Bool,
  pauses: List(Int),
  hops: Int,
) -> #(List(Int), Int) {
  assert moved && room && hops > 0
    as "a lasting limit waited or hopped to no room"
  assert !dict.has_key(this.limited, next.account.id)
  #(pauses, hops - 1)
}

fn check_brief_hop(
  this: Attempt,
  next: Attempt,
  moved: Bool,
  pauses: List(Int),
  hops: Int,
) -> #(List(Int), Int) {
  assert moved as "a brief limit with a sibling ready did not hop"
  assert !dict.has_key(this.limited, next.account.id)
    as "a hop went to a limited account"
  #(pauses, hops - 1)
}

fn check_wait_step(
  this: Attempt,
  next: Attempt,
  moved: Bool,
  pauses: List(Int),
  hops: Int,
) -> #(List(Int), Int) {
  // With hops spent, the retry after the wait goes to the pool's
  // current account, which may be a ready sibling.
  assert !moved || hops == 0 && !dict.has_key(this.limited, next.account.id)
    as "a limit with no room moved the request"
  let assert [_, ..rest] = pauses as "a retry came without a wait"
  #(rest, hops)
}

// ---- the fake pool -----------------------------------------------------------

fn run(
  case_: Case,
) -> #(Result(types.Turn, types.Error), List(Attempt), List(Int)) {
  put(Pool(dict.new(), 0, dict.new(), case_.script, [], []))
  let pool =
    rotation.Pool(
      current: fn() { Ok(current(case_.accounts)) },
      mark: fn(account: Account, limit: types.RateLimit) {
        mark_account(case_, account, limit)
      },
      same: fn(a, b) { a == b },
      stream: fn(account, _, _) { attempt(account) },
      reject: fn(account: Account) { reject_account(case_, account) },
      succeeded: fn(_) { Nil },
    )
  let pause = fn(ms) {
    let state = get()
    put(Pool(..state, pauses: [ms, ..state.pauses]))
  }
  let budget = case case_.patient {
    True -> rotation.Budget(8, 0, pause, False)
    False -> rotation.Budget(0, list.length(waits), pause, False)
  }
  let result =
    rotation.stream(
      pool,
      current(case_.accounts),
      request(),
      fn(_) { types.Continue },
      budget,
      fn(_) { Nil },
    )
  let state = get()
  #(result, list.reverse(state.attempts), list.reverse(state.pauses))
}

fn mark_account(
  case_: Case,
  account: Account,
  limit: types.RateLimit,
) -> option.Option(rotation.Marked) {
  case limit.scope {
    Some("unattributed") -> None
    _ -> {
      let kind = case limit.limit {
        Some(types.Lasting) -> Lasting
        _ -> Brief
      }
      let state = get()
      let limited = dict.insert(state.limited, account.id, kind)
      put(Pool(..state, limited:))
      let room =
        list.any(int_range(case_.accounts), fn(id) {
          !dict.has_key(limited, id)
        })
      Some(rotation.Marked(
        case kind {
          Lasting -> types.Lasting
          _ -> types.Brief
        },
        room,
      ))
    }
  }
}

fn reject_account(case_: Case, account: Account) -> Nil {
  case case_.renewable {
    True -> {
      let state = get()
      put(
        Pool(
          ..state,
          generations: dict.insert(
            state.generations,
            account.id,
            account.generation + 1,
          ),
        ),
      )
    }
    False -> Nil
  }
}

/// The session's account while it has room, else the first ready one in
/// order, which the session then keeps; with none ready, the session's own.
fn current(accounts: Int) -> Account {
  let state = get()
  let id = case dict.has_key(state.limited, state.sticky) {
    False -> state.sticky
    True ->
      list.find(int_range(accounts), fn(id) { !dict.has_key(state.limited, id) })
      |> option.from_result
      |> option.unwrap(state.sticky)
  }
  put(Pool(..state, sticky: id))
  Account(
    id,
    dict.get(state.generations, id) |> option.from_result |> option.unwrap(0),
  )
}

fn attempt(account: Account) -> Result(types.Turn, types.Error) {
  let state = get()
  let #(outcome, script) = case state.script {
    [] -> #(Answer, [])
    [outcome, ..rest] -> #(outcome, rest)
  }
  // A limit is recorded after the attempt answers, so log the state the
  // attempt answered in, then the limit the rotation marks.
  put(
    Pool(..state, script:, attempts: [
      Attempt(account, outcome, state.limited),
      ..state.attempts
    ]),
  )
  let refused = fn(reason) { Error(types.Refused(reason, None, "")) }
  let limited = fn(kind, scope) {
    refused(types.RateLimited(types.RateLimit(Some(kind), None, scope)))
  }
  case outcome {
    Answer -> Ok(types.Turn(None, [], [], None, types.Complete, None, [], None))
    Brief -> limited(types.Brief, None)
    Lasting -> limited(types.Lasting, None)
    Unattributed -> limited(types.Brief, Some("unattributed"))
    Rejected -> refused(types.CredentialRejected)
    Failed -> refused(types.ModelUnavailable)
  }
}

fn request() -> types.Request {
  types.Request("model", None, [types.User("hi")], [], None, types.defaults)
}

// ---- generators --------------------------------------------------------------

fn case_() -> Generator(Case) {
  qcheck.map4(
    // Up to ten accounts, so a request can exhaust its eight hops.
    qcheck.from_weighted_generators(#(3, qcheck.bounded_int(1, 4)), [
      #(1, qcheck.bounded_int(9, 10)),
    ]),
    qcheck.bool(),
    qcheck.from_weighted_generators(#(3, qcheck.return(True)), [
      #(1, qcheck.return(False)),
    ]),
    qcheck.generic_list(
      qcheck.from_weighted_generators(#(4, qcheck.return(Brief)), [
        #(2, qcheck.return(Lasting)),
        #(2, qcheck.return(Unattributed)),
        #(2, qcheck.return(Rejected)),
        #(1, qcheck.return(Failed)),
        #(1, qcheck.return(Answer)),
      ]),
      qcheck.bounded_int(0, 20),
    ),
    Case,
  )
}

fn int_range(count: Int) -> List(Int) {
  case count <= 0 {
    True -> []
    False -> list.append(int_range(count - 1), [count - 1])
  }
}

// ---- state --------------------------------------------------------------------

fn put(pool: Pool) -> Nil {
  let _ = erlang_put(atom_create("rotation_test_pool"), to_dynamic(pool))
  Nil
}

fn get() -> Pool {
  from_dynamic(erlang_get(atom_create("rotation_test_pool")))
}

@external(erlang, "erlang", "put")
fn erlang_put(key: Atom, value: Dynamic) -> Dynamic

@external(erlang, "erlang", "get")
fn erlang_get(key: Atom) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn from_dynamic(value: Dynamic) -> a

@external(erlang, "erlang", "binary_to_atom")
fn atom_create(name: String) -> Atom
