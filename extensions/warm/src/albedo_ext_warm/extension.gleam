//// The prompt-cache warmer. A session that sits idle waiting on work that
//// will wake it (its children or background jobs still running) re-sends the request its last
//// turn actually sent, with only the output budget lowered, just before the
//// provider's cache would expire: the next real turn reads its context from
//// cache instead of rewriting it.
////
//// Each session gets its own warmer process, which hears the session through
//// `observe`, keeps the last sent call in memory only, and pings through the
//// session's background call. Disabling the extension closes the process, so
//// pending pings go with it. A daemon restart loses the call; a session that
//// still waits comes back with it rebuilt (`Restored`). Each ping
//// also measures one TTL for free: its request row's `cachedInputTokens`
//// says whether the cache was still there.

import albedo_clock
import albedo_model as types
import albedo_sdk/cache_ttl
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/settings
import albedo_sdk/worker
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "warm",
    "Keeps an idle session's prompt cache warm while its children or background jobs run",
    [],
    [
      extension.SettingsPlugin(settings.declaration(config_section())),
      extension.OwnedManagedPlugin(prepare),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// One session's warmer: the last turn call and the session to repeat it
/// through, a generation that any new activity raises (a tick scheduled
/// under an older one is dropped), and the pings this idle stretch has sent.
pub opaque type Warmer {
  Warmer(
    sent: Option(#(extension.Session, extension.SentCall)),
    generation: Int,
    pings: Int,
  )
}

/// A warmer with no call to repeat.
pub fn new() -> Warmer {
  Warmer(None, 0, 0)
}

pub type Message {
  Observed(extension.Session, extension.SessionEvent)
  /// A ping is due. `latest_ms` is the last moment it still goes out.
  Tick(generation: Int, latest_ms: Int)
}

/// How to keep a prefix warm: the cache's lifetime, how often to ping, how
/// many consecutive pings still pay for themselves, and whether the TTL clock
/// counts from the send's start or its finish.
pub type Plan {
  Plan(ttl_ms: Int, interval_ms: Int, cap: Int, from_start: Bool)
}

/// What `step` reads from outside: the wall clock in milliseconds, a timer
/// that delivers a message to the warmer after a delay, and the plan for a
/// call, which reads the cache table and the saved settings.
pub type Env {
  Env(
    now: fn() -> Int,
    after: fn(Int, Message) -> Nil,
    plan: fn(extension.SentCall) -> Option(Plan),
  )
}

/// The daemon's: the system clock, `inbox`'s timers, and the cache table.
fn env(inbox: Subject(Message)) -> Env {
  Env(
    now: albedo_clock.system_ms,
    after: fn(delay, message) {
      // `plan` already scaled `ttl_ms` and `interval_ms` once via `delay_ms`
      // against unscaled `system_ms()`; avoid scaling `delay` a second time.
      let _timer = process.send_after(inbox, delay, message)
      Nil
    },
    plan: plan_for,
  )
}

/// The warmer runs unlinked: closing it must not take the runtime down, and
/// a crash in it must not either.
fn prepare(
  preparation: extension.Preparation,
) -> Result(Option(extension.Owned), String) {
  worker.observer(
    preparation.owner,
    fn(running) { serve(running, env(worker.inbox(running)), new()) },
    Observed,
    5000,
  )
  |> result.map(Some)
  |> result.replace_error("the warmer did not start")
}

fn serve(running: worker.Running(Message), env: Env, warmer: Warmer) -> Nil {
  case worker.receive(running) {
    Ok(message) -> serve(running, env, step(env, warmer, message))
    Error(Nil) -> Nil
  }
}

/// One message's effect: the warmer after it, with any ping sent through the
/// session's `call` and any next tick handed to `env.after`.
pub fn step(env: Env, warmer: Warmer, message: Message) -> Warmer {
  case message {
    // What a turn call sent is what a ping repeats, and a new idle
    // stretch's budget begins.
    Observed(handle, extension.CallSent(call)) ->
      Warmer(..warmer, sent: Some(#(handle, call)), pings: 0)
    Observed(_, extension.Stirred) ->
      Warmer(..warmer, generation: warmer.generation + 1)
    // Nothing the next turn sends is warm yet.
    Observed(_, extension.Compacted) ->
      Warmer(sent: None, generation: warmer.generation + 1, pings: 0)
    // A restart lost the call this warmer kept; the session rebuilt it.
    // Whether work still waits is asked when the ping would go out: children
    // the restart resumes may not run yet.
    Observed(handle, extension.Restored(call, pings)) ->
      step_restored(env, warmer, handle, call, pings)
    // A turn's start changes nothing a ping repeats; its calls report it.
    Observed(_, extension.TurnStarted(_))
    | Observed(_, extension.Responding)
    | Observed(_, extension.CallWriting(..))
    | Observed(_, extension.TurnFailed(_)) -> warmer
    Observed(_, extension.TurnEnded(cancelled: True)) -> warmer
    // Whether work still waits is asked when the ping would go out, as
    // after a restore: a job the turn started reports its start once its
    // process has spawned, which can be after the cell's result ended the
    // turn.
    Observed(_, extension.TurnEnded(cancelled: False)) ->
      step_turn_ended(env, warmer)
    // A tick that fires late (a sleeping machine, a blocked scheduler) finds
    // the cache probably gone, so a ping would pay for a rewrite.
    Tick(generation, latest_ms) -> step_tick(env, warmer, generation, latest_ms)
  }
}

fn step_restored(
  env: Env,
  warmer: Warmer,
  handle: extension.Session,
  call: extension.SentCall,
  pings: Int,
) -> Warmer {
  case warmer.sent, env.plan(call) {
    None, Some(plan) if pings < plan.cap -> {
      let warmer = Warmer(..warmer, sent: Some(#(handle, call)), pings:)
      schedule(env, warmer, plan, call.started_ms, call.finished_ms)
      warmer
    }
    _, _ -> warmer
  }
}

fn step_turn_ended(env: Env, warmer: Warmer) -> Warmer {
  case planned(env, warmer) {
    Some(#(_, call, plan)) ->
      schedule(env, warmer, plan, call.started_ms, call.finished_ms)
    None -> Nil
  }
  warmer
}

fn step_tick(
  env: Env,
  warmer: Warmer,
  generation: Int,
  latest_ms: Int,
) -> Warmer {
  use <- bool.guard(
    when: generation != warmer.generation || env.now() > latest_ms,
    return: warmer,
  )
  ping(env, warmer)
}

/// The call to repeat and its plan, while the stretch can still ping: the
/// cache table gives a clock to beat, and pings remain in budget. Settings
/// are re-read each time, so an edit to extensions.json takes effect without
/// a restart.
fn planned(
  env: Env,
  warmer: Warmer,
) -> Option(#(extension.Session, extension.SentCall, Plan)) {
  case warmer.sent {
    None -> None
    Some(#(handle, call)) ->
      case env.plan(call) {
        Some(plan) if warmer.pings < plan.cap -> Some(#(handle, call, plan))
        _ -> None
      }
  }
}

/// `planned`, when a ping is due now: work that will wake the session still
/// runs. The plan is local arithmetic; asking whether work is still running
/// costs the session a kernel observation, so it is asked last.
fn due(
  env: Env,
  warmer: Warmer,
) -> Option(#(extension.Session, extension.SentCall, Plan)) {
  case planned(env, warmer) {
    Some(#(handle, _, _)) as due ->
      case wanted(handle) {
        True -> due
        False -> None
      }
    None -> None
  }
}

/// A ping: the call as sent, with the smallest output budget the protocol
/// accepts. It gives up at its first rate limit: a wait or another account
/// would land it after the cache is gone, with the session waiting on it.
/// The next one is scheduled only while the stretch still holds: a failed or
/// refused ping ends it, and so does a cold one that should have been warm,
/// since the TTL model was wrong — its request row keeps the evidence.
fn ping(env: Env, warmer: Warmer) -> Warmer {
  case due(env, warmer) {
    None -> warmer
    Some(#(handle, call, plan)) -> ping_due(env, warmer, handle, call, plan)
  }
}

fn ping_due(
  env: Env,
  warmer: Warmer,
  handle: extension.Session,
  call: extension.SentCall,
  plan: Plan,
) -> Warmer {
  let started = env.now()
  let request =
    types.Request(
      ..call.request,
      max_output_tokens: Some(ping_budget(call.protocol, call.request.model)),
      options: types.Options(..call.request.options, patient: False),
    )
  let outcome = handle.call(request, call.prefix)
  let warmer = Warmer(..warmer, pings: warmer.pings + 1)
  case outcome {
    Ok(compaction.Answer(usage:, ..)) -> {
      let finished = env.now()
      // The ping is now the latest send of the prefix, so a turn that
      // ends without a call of its own waits an interval from it.
      let sent =
        extension.SentCall(..call, started_ms: started, finished_ms: finished)
      let warmer = Warmer(..warmer, sent: Some(#(handle, sent)))
      case cache_lost(call, usage), warmer.pings < plan.cap {
        False, True -> schedule(env, warmer, plan, started, finished)
        _, _ -> Nil
      }
      warmer
    }
    Error(_) -> warmer
  }
}

/// The next tick, the plan's interval after the send it follows, counted
/// from the send's start when the entry's clock does.
fn schedule(
  env: Env,
  warmer: Warmer,
  plan: Plan,
  started_ms: Int,
  finished_ms: Int,
) -> Nil {
  let anchor = case plan.from_start {
    True -> started_ms
    False -> finished_ms
  }
  let at = anchor + plan.interval_ms
  let latest = latest_ms(at, plan.ttl_ms, plan.interval_ms)
  let delay = int.max(0, at - env.now())
  env.after(delay, Tick(warmer.generation, latest))
}

/// Budgeted Claude thinking needs 1024 thinking tokens and 4000 for output.
fn ping_budget(protocol: types.Protocol, model: String) -> Int {
  case protocol, string.contains(string.lowercase(model), "claude") {
    types.Responses, _ -> 16
    types.ChatCompletions, True -> 5024
    types.ChatCompletions, False -> 1
  }
}

/// Whether work that will wake this idle session is still under way: a
/// background job not started as a service, or a child working in a turn or
/// on a job of its own. One small test, so persistent agents can add their
/// own reason later.
fn wanted(handle: extension.Session) -> Bool {
  handle.awaited()
}

fn min_cached() -> settings.Setting(Int) {
  settings.whole(
    "minCachedTokens",
    "smallest cache",
    "The smallest cached prompt prefix, in tokens, worth a ping to keep warm.",
    1024,
    0,
    10_000_000,
  )
}

fn config_section() -> settings.Section(Int) {
  settings.section(
    "warm",
    "prompt cache warming",
    settings.ModelsAndCaching,
    [settings.field(min_cached())],
    settings.value(min_cached(), decode.success),
    Ok,
  )
}

/// The smallest cached prefix worth a round trip, the default when the
/// saved one is unusable: a warmer never stops over a setting.
fn min_cached_tokens() -> Int {
  settings.load_section(config_section())
  |> result.unwrap(1024)
}

/// The plan for one call, from the cache-table entry of the provider its
/// profile resolves to.
fn plan_for(call: extension.SentCall) -> Option(Plan) {
  plan(
    call,
    cache_ttl.for_call(call.profile, call.endpoint, call.request.model),
    min_cached_tokens(),
  )
}

/// The plan for one sent request, or `None` when no clock can be beat: the
/// shortest TTL its cache marks ask for, or with none (the OpenAI protocols,
/// which cache on their own) the cache table's first tier, and only while
/// the entry's policy is one a ping can extend. A prefix smaller than
/// `min_cached` tokens is not worth a round trip.
fn plan(
  sent: extension.SentCall,
  entry: Option(cache_ttl.Entry),
  min_cached: Int,
) -> Option(Plan) {
  case resolution(sent, entry) {
    None -> None
    Some(#(ttl_seconds, write, read, from_start)) ->
      case cached_prefix(sent.usage) < min_cached {
        True -> None
        False ->
          case cap(write, read) {
            0 -> None
            pings ->
              Some(Plan(
                albedo_clock.delay_ms(ttl_seconds * 1000),
                albedo_clock.delay_ms(interval_ms(ttl_seconds)),
                pings,
                from_start,
              ))
          }
      }
  }
}

/// The clock to beat, with the prices of reading it and letting it go cold:
/// `#(ttl seconds, write multiplier, read multiplier, counts from send start)`.
fn resolution(
  sent: extension.SentCall,
  entry: Option(cache_ttl.Entry),
) -> Option(#(Int, Float, Float, Bool)) {
  let read = case entry {
    Some(entry) ->
      entry.read
      |> option.map(fn(price) {
        case price >. 0.0 {
          True -> price
          False -> default_read
        }
      })
      |> option.unwrap(default_read)
    None -> default_read
  }
  let from_start = cache_ttl.from_start(entry)
  case marks_ttl(sent) {
    // The request asked for explicit cache entries: the shortest of them is
    // the clock, and its matching tier prices the write.
    Some(ttl_seconds) -> {
      let write = tier_write(entry, ttl_seconds)
      Some(#(ttl_seconds, write, read, from_start))
    }
    // No marks: the provider caches on its own, so only the table knows, and
    // only while its policy has a clock a ping can push back.
    None ->
      entry
      |> option.then(cache_ttl.clock_tier)
      |> option.map(fn(tier) {
        #(
          tier.seconds,
          option.unwrap(tier.write, default_write),
          read,
          from_start,
        )
      })
  }
}

const default_read = 0.1

const default_write = 1.0

/// The shortest TTL the request's cache marks ask for, when it asked for
/// any: the clock a ping has to beat.
fn marks_ttl(sent: extension.SentCall) -> Option(Int) {
  list.fold(sent.marks, None, fn(shortest, mark) {
    case shortest {
      None -> Some(mark.ttl_seconds)
      Some(seconds) -> Some(int.min(seconds, mark.ttl_seconds))
    }
  })
}

/// The write multiplier of the tier matching `ttl_seconds`, when the entry
/// prices one; the default prices a rewrite at parity.
fn tier_write(entry: Option(cache_ttl.Entry), ttl_seconds: Int) -> Float {
  case entry {
    Some(entry) ->
      case entry.tiers {
        Some(tiers) ->
          list.find(tiers, fn(tier) { tier.seconds == ttl_seconds })
          |> result.map(fn(tier) { option.unwrap(tier.write, default_write) })
          |> result.unwrap(default_write)
        None -> default_write
      }
    None -> default_write
  }
}

/// What a ping needs after it goes out to land before the cache expires: the
/// request's flight to the provider.
const landing_ms = 5000

/// Scheduler jitter does not shrink with the TTL, so a tick this late is a
/// loaded machine, not a sleeping one: the grace never drops below it. Real
/// TTLs leave tens of seconds; it is the short fixture TTL it is for.
const jitter_floor_ms = 2000

/// The last moment a ping due at `at` still goes out: the margin the interval
/// leaves before the cache expires, less the ping's landing time, but at
/// least the jitter floor. Later than that the cache is probably gone and a
/// ping would pay for a rewrite; earlier, dropping the tick would let a cache
/// that is still alive expire.
pub fn latest_ms(at: Int, ttl_ms: Int, interval_ms: Int) -> Int {
  at + int.max(ttl_ms - interval_ms - landing_ms, jitter_floor_ms)
}

/// Ping at the smaller of ten percent and ten seconds under the TTL, so the
/// entry is always refreshed with time to spare.
fn interval_ms(ttl_seconds: Int) -> Int {
  let margin = { ttl_seconds - 10 } * 1000
  case ttl_seconds > 10 {
    True -> int.min(ttl_seconds * 900, margin)
    False -> ttl_seconds * 900
  }
}

/// Ski rental: a warm cache bills the next turn about `read × cached` input,
/// a cold one about `write × cached`, and each ping costs another
/// `read × cached`. So `n` pings pay for themselves while
/// `(n + 1) × read ≤ write`: at most `floor(write / read) − 1` of them. A
/// write priced under twice the read means warming never does.
fn cap(write: Float, read: Float) -> Int {
  int.max(0, float.truncate(float.floor(write /. read)) - 1)
}

/// Tokens the last turn found in the cache: what it read plus what it wrote.
/// An unreported count is zero, which keeps a first write-only turn warmable.
fn cached_prefix(usage: Option(types.Usage)) -> Int {
  case usage {
    Some(types.Usage(
      cached_input_tokens: cached,
      cache_creation_tokens: creation,
      ..,
    )) -> option.unwrap(cached, 0) + option.unwrap(creation, 0)
    None -> 0
  }
}

/// Whether a ping found the cache gone although the turn it repeats read or
/// wrote one.
fn cache_lost(sent: extension.SentCall, ping: Option(types.Usage)) -> Bool {
  let hit = case ping {
    Some(types.Usage(cached_input_tokens: Some(count), ..)) -> count
    _ -> 0
  }
  case hit > 0 {
    True -> False
    False -> cached_prefix(sent.usage) > 0
  }
}
