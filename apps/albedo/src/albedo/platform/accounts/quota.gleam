//// Provider quota readings, polled per account and recorded raw.
////
//// One poller for the whole daemon owns the schedule. Every account albedo
//// can see is polled on its own cadence: each OAuth account in a provider's
//// rotation pool, and each API-key profile whose base url names a feed. Never
//// two polls of one account at once; a limit at or above 80 percent, or one
//// resetting within fifteen minutes, moves that account onto the busy
//// cadence; a failure backs off. Credentials come from the same readers and
//// refreshers the request path uses, so polling refreshes tokens the way
//// requests do.
////
//// Only readings are stored — percentages, windows, reset times, statuses and
//// errors exactly as the feed reported them, never anything derived. Phase 2
//// derives what it needs from these rows.

import albedo/generated/sql/platform/accounts/quota_sql
import albedo/platform/accounts/quota_schedule as schedule
import albedo_bytes/scalars
import albedo_clock
import albedo_env/log
import albedo_process
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/profiles as configuration
import albedo_sdk/settings
import albedo_sdk/store
import albedo_sdk/usage_feed.{type Limit, type Report, type Target}
import albedo_wire/common
import albedo_wire/usage as wire
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import sqlight

/// The feed the poller polls through: the real one, or a fake in tests.
pub type Fetch =
  fn(String, json.Json, Int) -> Result(Report, String)

pub type Settings =
  schedule.Settings

const default_settings = schedule.Settings(600, 120, True)

/// `$ALBEDO_HOME/extensions.json` under `"quota"`, read like any extension's
/// settings, and re-read every round so changes apply without a restart.
fn load_settings() -> Settings {
  let decoder = {
    use poll_seconds <- decode.optional_field("pollSeconds", 600, decode.int)
    use busy_poll_seconds <- decode.optional_field(
      "busyPollSeconds",
      120,
      decode.int,
    )
    use enabled <- decode.optional_field("enabled", True, decode.bool)
    decode.success(schedule.Settings(poll_seconds, busy_poll_seconds, enabled))
  }
  settings.load("quota", decoder, default_settings)
  |> result.unwrap(default_settings)
  |> clamped
}

fn clamped(settings: Settings) -> Settings {
  let poll_seconds = int.clamp(settings.poll_seconds, 1, 86_400)
  schedule.Settings(
    poll_seconds,
    int.clamp(settings.busy_poll_seconds, 1, poll_seconds),
    settings.enabled,
  )
}

/// One account to poll, and the step its source runs after each report.
pub opaque type Watched {
  Watched(
    target: Target,
    heal: fn(String, String, List(Limit)) -> Nil,
    service: network.Service,
  )
}

/// The accounts this daemon can poll, with credentials refreshed the way
/// requests refresh them: every source's sign-in accounts, then each saved
/// profile the source of its extension maps to a feed.
fn enumerate(
  home: String,
  sources: List(#(String, usage_feed.Source)),
  keys: KeyEnvironment,
) -> List(Watched) {
  let accounts =
    list.flat_map(sources, fn(entry) {
      let source = entry.1
      network_context.routed(network.Extension(entry.0), fn() {
        Ok(source.accounts(home, keys))
      })
      |> result.unwrap([])
      |> list.map(Watched(_, source.heal, network.Extension(entry.0)))
    })
  let profiles =
    configuration.providers(home)
    |> result.unwrap([])
    |> list.filter_map(fn(profile) {
      use source <- result.try(list.key_find(sources, profile.extension))
      use route <- result.try(
        network.resolve(network.Extension(profile.extension))
        |> result.replace_error(Nil),
      )
      use target <- result.map(
        network_context.with_route(route, fn() {
          source.profile(home, profile.name, keys)
        }),
      )
      Watched(target, source.heal, network.Extension(profile.extension))
    })
  list.append(accounts, profiles)
}

// ---- the poller ---------------------------------------------------------

pub type Message {
  Tick
  /// The account list, as a spawn saw it.
  Enumerated(List(Watched))
  /// One poll finished: the account key, whether it failed, and whether it
  /// is busy.
  Polled(key: String, failed: Bool, busy: Bool, attempted_at: Int)
  Down(process.Down)
}

type State {
  State(
    home: String,
    database: store.Store,
    fetch: Fetch,
    /// Every installed extension's quota source, with its extension's name.
    sources: List(#(String, usage_feed.Source)),
    /// When each account polls; the rules live in `quota_schedule`.
    schedule: schedule.Schedule,
    /// What each scheduled account polls.
    watched: Dict(String, Watched),
    /// The process polling each account now, so a crash frees its slot.
    polls: Dict(process.Pid, String),
    self: Subject(Message),
    /// A tick is already scheduled.
    ticking: Bool,
    /// The process listing accounts now, so a crash cannot wedge it.
    enumerating: Option(process.Pid),
    /// The runtime's key environment, for sources that poll key accounts.
    keys: KeyEnvironment,
  )
}

/// One poller for the whole daemon. It starts with the daemon, restarts under
/// its supervisor, and polls each account it can see on its own cadence.
pub fn start(
  home: String,
  database: store.Store,
  fetch: Fetch,
  sources: List(#(String, usage_feed.Source)),
  keys: KeyEnvironment,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(30_000, fn(self) {
    albedo_process.label(atom.create("albedo_quota"), home)
    let _timer = albedo_clock.send_after(self, 0, Tick)
    Ok(
      actor.initialised(State(
        home,
        database,
        fetch,
        sources,
        schedule.new(),
        dict.new(),
        dict.new(),
        self,
        True,
        None,
        keys,
      ))
      |> actor.returning(self)
      |> actor.selecting(
        process.new_selector()
        |> process.select(self)
        |> process.select_monitors(Down),
      ),
    )
  })
  |> actor.on_message(handle)
  |> actor.start
}

/// Runs the schedule's step for each message and starts what it asks for.
fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  let settings = load_settings()
  let now = albedo_clock.system_ms()
  case message {
    Tick -> {
      let #(next, effects) = schedule.tick(state.schedule, settings, now)
      let state = State(..state, schedule: next, ticking: False)
      let state = case settings.enabled {
        False -> State(..state, watched: dict.new())
        True -> state
      }
      list.fold(effects, state, fn(state, effect) {
        run_effect(state, effect, now)
      })
      |> retick(settings)
    }
    Enumerated(targets) -> {
      let listed =
        list.map(targets, fn(watched) { #(key_of(watched.target), watched) })
      let next =
        schedule.enumerated(
          state.schedule,
          list.map(listed, fn(entry) { entry.0 }),
          now,
        )
      // A gone account still polling keeps what it polls until it finishes.
      let fresh = dict.from_list(listed)
      let kept =
        dict.filter(state.watched, fn(key, _) {
          dict.has_key(next.slots, key) && !dict.has_key(fresh, key)
        })
      let watched = dict.merge(kept, fresh)
      State(..state, schedule: next, watched:, enumerating: None)
      |> retick(settings)
    }
    Polled(key, failed, busy, attempted_at) ->
      finished(state, key, failed, busy, attempted_at, settings)
      |> retick(settings)
    Down(process.ProcessDown(_, pid, _)) ->
      case state.enumerating, dict.get(state.polls, pid) {
        Some(enumerating), _ if enumerating == pid ->
          State(
            ..state,
            schedule: schedule.enumeration_ended(state.schedule),
            enumerating: None,
          )
          |> retick(settings)
        // A spawned poll that crashed never answers `Polled`: free its slot
        // and back the account off, so a crashing feed cannot wedge the
        // schedule.
        _, Ok(key) ->
          finished(state, key, True, False, now, settings) |> retick(settings)
        _, Error(Nil) -> actor.continue(state)
      }
    // The poller monitors processes only; a port is never one of them.
    Down(process.PortDown(_, _, _)) -> actor.continue(state)
  }
}

fn finished(
  state: State,
  key: String,
  failed: Bool,
  busy: Bool,
  attempted_at: Int,
  settings: Settings,
) -> State {
  let next =
    schedule.polled(state.schedule, key, failed, busy, attempted_at, settings)
  State(
    ..state,
    schedule: next,
    polls: dict.filter(state.polls, fn(_, polling) { polling != key }),
    watched: case dict.has_key(next.slots, key) {
      True -> state.watched
      False -> dict.delete(state.watched, key)
    },
  )
}

/// Account discovery and each poll run off the poller: a refresh may wait on
/// the network.
fn run_effect(state: State, effect: schedule.Effect, now: Int) -> State {
  let self = state.self
  case effect {
    schedule.Enumerate -> {
      let home = state.home
      let sources = state.sources
      let keys = state.keys
      let pid =
        process.spawn_unlinked(fn() {
          process.send(self, Enumerated(enumerate(home, sources, keys)))
        })
      let _monitor = process.monitor(pid)
      State(..state, enumerating: Some(pid))
    }
    schedule.Poll(key) ->
      case dict.get(state.watched, key) {
        Error(Nil) -> finished(state, key, True, False, now, load_settings())
        Ok(watched) -> {
          let fetch = state.fetch
          let database = state.database
          let home = state.home
          let pid =
            process.spawn_unlinked(fn() {
              let #(failed, busy) = run(fetch, database, watched, home)
              process.send(self, Polled(key, failed, busy, now))
            })
          let _monitor = process.monitor(pid)
          State(..state, polls: dict.insert(state.polls, pid, key))
        }
      }
  }
}

/// One tick in flight at a time: the next is scheduled for whichever account
/// or discovery is soonest, so the busy cadence is honoured exactly.
fn retick(state: State, settings: Settings) -> actor.Next(State, Message) {
  case state.ticking {
    True -> actor.continue(state)
    False -> {
      let delay =
        schedule.delay(state.schedule, settings, albedo_clock.system_ms())
      let _timer = albedo_clock.send_after(state.self, delay, Tick)
      actor.continue(State(..state, ticking: True))
    }
  }
}

/// Seconds until an account's next poll; see `quota_schedule.wait_seconds`.
pub fn wait_seconds(settings: Settings, failures: Int, busy: Bool) -> Int {
  schedule.wait_seconds(settings, failures, busy)
}

/// One poll of one account, off the poller: whatever comes back is recorded
/// exactly as it came, then the account's source heals from the report, and
/// the schedule hears whether it failed and whether the account is busy.
fn run(
  fetch: Fetch,
  database: store.Store,
  watched: Watched,
  home: String,
) -> #(Bool, Bool) {
  let target = watched.target
  let now = albedo_clock.system_ms()
  case
    network_context.routed(watched.service, fn() {
      fetch(target.provider, target.credential, now)
    })
  {
    Ok(report) -> {
      record(database, target, report.plan, report.limits, report.error, now)
      watched.heal(home, target.label, report.limits)
      #(report.error != None, is_busy(report, now))
    }
    Error(message) -> {
      record(database, target, None, [], Some(message), now)
      #(True, False)
    }
  }
}

fn is_busy(report: Report, now: Int) -> Bool {
  list.any(report.limits, fn(limit) {
    case limit.used_percent {
      Some(used) if used >=. 80.0 -> True
      _ ->
        case limit.resets_at {
          Some(resets_at) ->
            resets_at > now && resets_at - now <= 15 * 60 * 1000
          None -> False
        }
    }
  })
}

// ---- the readings -------------------------------------------------------

/// The table, before any session or poller starts.
pub fn initialise(database: store.Store) -> Result(Nil, String) {
  store.query(database, fn(db) {
    store.transaction(db, fn() { quota_sql.create_quota_samples(db: db) })
  })
}

/// Only readings: one row per limit the report carried, or one row carrying
/// the report's error when it carried none.
pub fn record(
  database: store.Store,
  target: Target,
  plan: Option(String),
  limits: List(Limit),
  error: Option(String),
  now: Int,
) -> Nil {
  let rows = case limits {
    [] -> [
      Row(
        target.label,
        target.provider,
        plan,
        "",
        "",
        None,
        None,
        None,
        None,
        None,
        "",
        error,
        now,
      ),
    ]
    _ ->
      list.map(limits, fn(limit) {
        Row(
          target.label,
          target.provider,
          plan,
          limit.id,
          limit.label,
          limit.used_percent,
          limit.window_label,
          limit.window_seconds,
          limit.resets_at,
          limit.scope,
          limit.status,
          error,
          now,
        )
      })
  }
  let outcome =
    store.query(database, fn(db) {
      store.transaction(db, fn() { list.try_each(rows, insert(db, _)) })
    })
  case outcome {
    Ok(_) -> Nil
    Error(message) -> log.warning("quota sample write failed: " <> message)
  }
}

type Row {
  Row(
    account: String,
    provider: String,
    plan: Option(String),
    limit_id: String,
    label: String,
    used_percent: Option(Float),
    window_label: Option(String),
    window_seconds: Option(Int),
    resets_at: Option(Int),
    scope: Option(String),
    status: String,
    error: Option(String),
    observed_at: Int,
  )
}

fn insert(db: sqlight.Connection, row: Row) -> Result(Nil, String) {
  quota_sql.insert(
    db: db,
    account: row.account,
    provider: row.provider,
    plan: row.plan,
    limit_id: row.limit_id,
    label: row.label,
    used_percent: row.used_percent,
    window_label: row.window_label,
    window_seconds: row.window_seconds,
    resets_at: row.resets_at,
    scope: row.scope,
    status: row.status,
    error: row.error,
    observed_at: row.observed_at,
  )
}

/// The latest reading per account and limit, read-only. A report that failed
/// with no limits is filed under the empty limit id, where nothing but another
/// such failure ever replaces it, so one is dropped once a later reading of any
/// real limit of the same account shows the account is answering again.
pub fn latest(
  database: store.Store,
) -> Result(List(wire.QuotaObservation), String) {
  store.reading(database, quota_sql.latest)
  |> result.map(list.map(_, observation))
}

/// A stored reading as clients read it: what the feed reported, with a long
/// error cut to what the contract allows.
fn observation(row: quota_sql.SampleRow) -> wire.QuotaObservation {
  wire.QuotaObservation(
    sequence: row.id,
    provider: row.provider,
    account_id: row.account,
    limit_id: row.limit_id,
    label: row.label,
    plan: row.plan,
    used_percent: row.used_percent,
    window_label: row.window_label,
    window_seconds: row.window_seconds,
    resets_at: option.map(row.resets_at, albedo_clock.format_rfc3339),
    scope: row.scope,
    status: row.status,
    source: row.source,
    error: option.map(row.error, fn(detail) {
      common.SafeReason(
        code: "quota_failed",
        detail: scalars.take(detail, 4096),
      )
    }),
    observed_at: albedo_clock.format_rfc3339(row.observed_at),
  )
}

pub type Filter {
  Everything
  Trail(provider: String, account: String, limit: String, since: Option(Int))
}

/// The history filter a request's parameters name: every reading, or one
/// account's limit when provider, account and limit all are given, from
/// `quota_since` when that is given too. Anything else is refused.
pub fn filter_from(
  parameters: List(#(String, String)),
) -> Result(Filter, String) {
  case
    list.key_find(parameters, "quota_provider"),
    list.key_find(parameters, "quota_account"),
    list.key_find(parameters, "quota_limit"),
    list.key_find(parameters, "quota_since")
  {
    Ok(provider), Ok(account), Ok(limit_id), Ok(since) ->
      case albedo_clock.parse_rfc3339(since) {
        Ok(since_ms) -> Ok(Trail(provider, account, limit_id, Some(since_ms)))
        Error(_) -> Error("invalid quota_since")
      }
    Ok(provider), Ok(account), Ok(limit_id), Error(_) ->
      Ok(Trail(provider, account, limit_id, None))
    Error(_), Error(_), Error(_), Error(_) -> Ok(Everything)
    Error(_), Error(_), Error(_), Ok(_) ->
      Error(
        "quota_since requires quota_provider, quota_account, and quota_limit",
      )
    _, _, _, _ ->
      Error(
        "quota_provider, quota_account, and quota_limit must all be provided together",
      )
  }
}

/// Readings newest-first with id keyset paging: `before` 0 starts at the
/// newest, any other value continues after that sequence.
pub fn history(
  database: store.Store,
  filter: Filter,
  before: Int,
  limit: Int,
) -> Result(List(wire.QuotaObservation), String) {
  let predicates = case filter {
    Everything -> []
    Trail(provider, account, limit_id, since) -> {
      let trail = #(quota_sql.trail_filter, [
        sqlight.text(account),
        sqlight.text(provider),
        sqlight.text(limit_id),
      ])
      case since {
        None -> [trail]
        Some(ms) -> [trail, #(quota_sql.since_filter, [sqlight.int(ms)])]
      }
    }
  }
  let predicates = case before > 0 {
    True -> [#(quota_sql.before_filter, [sqlight.int(before)]), ..predicates]
    False -> predicates
  }
  store.reading(database, quota_sql.history(
    db: _,
    predicates:,
    page_size: limit,
  ))
  |> result.map(list.map(_, observation))
}

fn key_of(target: Target) -> String {
  target.provider <> "/" <> target.label
}
