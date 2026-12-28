//// What the runtime reports about a session's composition without preparing
//// it: the discovery inventory, the desired selection and its revision, and
//// the observation an HTTP caller or the session actor reads.

import albedo/assembly/composition/capability_catalog
import albedo/assembly/composition/composition
import albedo/assembly/composition/selection
import albedo/kernel as python
import albedo/kernel/link
import albedo/runtime/admission
import albedo/runtime/catalog as session_catalog
import albedo/runtime/shared
import albedo/runtime/state as runtime_state
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/settings
import albedo_sdk/store
import gleam/dict
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub fn composition_inventory(
  ledger: store.Store,
  installed: shared.Shared(runtime_state.Installed),
) -> session_catalog.Inventory {
  let installed = shared.read(installed)
  session_catalog.Inventory(
    ledger,
    installed.base,
    installed.extensions,
    installed.quarantined,
    installed.default_enabled,
    installed.followers,
    installed.peers,
  )
}

/// The bases an observation of one session may reuse: its own desired
/// discovery and the basis its loaded composition was prepared on, never
/// another session's or the runtime cache.
pub fn bases_for(
  state: runtime_state.State,
  id: String,
) -> List(runtime_state.Desired) {
  list.filter_map(
    [
      dict.get(state.desired, id) |> option.from_result,
      dict.get(state.compositions, id)
        |> option.from_result
        |> option.then(fn(cached) { cached.basis }),
    ],
    option.to_result(_, Nil),
  )
}

/// One observation worker's reading: what it discovered, rechecked after
/// plugin observation so inputs that changed under it are reported as such,
/// and the answer for `reply`'s kind.
pub fn observe(
  inventory: session_catalog.Inventory,
  retained: List(runtime_state.Desired),
  cached: Option(runtime_state.Cached),
  home: String,
  id: String,
  reply: runtime_state.ObservationReply,
) -> #(
  Result(runtime_state.Desired, session_catalog.Failure),
  runtime_state.ObservationResult,
) {
  let discovered = case reply {
    runtime_state.CompositionReply(_) ->
      retained_desired(inventory, retained, home, id)
    runtime_state.CatalogReply(_) -> desired(inventory, retained, home, id)
  }
  let observed = case reply {
    runtime_state.CompositionReply(_) ->
      runtime_state.CompositionResult({
        use value <- result.try(discovered)
        observe_composition_value(inventory, cached, value.snapshot, id)
        |> result.map_error(session_catalog.Failed)
      })
    runtime_state.CatalogReply(_) ->
      runtime_state.CatalogResult(catalog_observation(discovered, cached))
  }
  let discovered = verify_observed_basis(discovered, inventory, home, id, reply)
  #(discovered, observed)
}

fn catalog_observation(
  discovered: Result(runtime_state.Desired, session_catalog.Failure),
  cached: Option(runtime_state.Cached),
) -> Result(runtime_state.CatalogObservation, session_catalog.Failure) {
  use _ <- result.try(case discovered {
    Error(session_catalog.SessionMissing) ->
      Error(session_catalog.SessionMissing)
    _ -> Ok(Nil)
  })
  Ok(runtime_state.CatalogObservation(
    result.map(discovered, fn(value) { value.snapshot }),
    option.then(cached, fn(value) { value.loaded_revision }),
    option.map(cached, fn(value) {
      composition.command_entries(value.composition)
    })
      |> option.unwrap([]),
    option.map(cached, fn(value) {
      composition.client_commands(value.composition)
    })
      |> option.unwrap([]),
  ))
}

fn verify_observed_basis(
  discovered: Result(runtime_state.Desired, session_catalog.Failure),
  inventory: session_catalog.Inventory,
  home: String,
  id: String,
  reply: runtime_state.ObservationReply,
) -> Result(runtime_state.Desired, session_catalog.Failure) {
  use value <- result.try(discovered)
  use unchanged <- result.try(case reply {
    runtime_state.CompositionReply(_) ->
      session_catalog.saved_key(home, inventory, id)
      |> result.map(fn(saved) { saved == value.saved })
    runtime_state.CatalogReply(_) ->
      session_catalog.inputs(home, inventory, id)
      |> result.map(fn(after) { after.key == value.inputs })
  })
  case unchanged {
    True -> Ok(value)
    False -> Error(session_catalog.Superseded(session_catalog.Observation))
  }
}

/// Trusted embeddings may prepare kernels without a daemon session row. They
/// have no saved discovery basis; daemon sessions retain the real basis used
/// for preparation instead of substituting a later desired revision.
pub fn composition_basis(
  inventory: session_catalog.Inventory,
  id: String,
  retained: List(runtime_state.Desired),
) -> Result(Option(runtime_state.Desired), String) {
  let home = settings.home()
  case session_catalog.inputs(home, inventory, id) {
    Ok(inputs) ->
      resolve_composition_basis(home, inventory, id, retained, inputs)
      |> result.map(Some)
    Error(session_catalog.SessionMissing) -> Ok(None)
    Error(failure) -> Error(session_catalog.failure_text(failure))
  }
}

fn resolve_composition_basis(
  home: String,
  inventory: session_catalog.Inventory,
  id: String,
  retained: List(runtime_state.Desired),
  inputs: session_catalog.Inputs,
) -> Result(runtime_state.Desired, String) {
  case list.find(retained, fn(value) { value.inputs == inputs.key }) {
    Ok(observation) -> Ok(observation)
    Error(_) -> {
      use snapshot <- result.try(
        session_catalog.inspect_with(home, inventory, id, inputs)
        |> result.map_error(session_catalog.failure_text),
      )
      use after <- result.try(
        session_catalog.inputs(home, inventory, id)
        |> result.map_error(session_catalog.failure_text),
      )
      case after.key == inputs.key {
        True -> Ok(runtime_state.Desired(inputs.key, inputs.saved, snapshot))
        False -> Error("composition inputs changed during preparation")
      }
    }
  }
}

/// Reuse actual discovery facts while their content and saved choices match.
/// Equivalent sessions can share the immutable snapshot; each lifetime owns
/// its retained reference and teardown removes that reference.
fn desired(
  inventory: session_catalog.Inventory,
  retained: List(runtime_state.Desired),
  home: String,
  id: String,
) -> Result(runtime_state.Desired, session_catalog.Failure) {
  use inputs <- result.try(session_catalog.inputs(home, inventory, id))
  case list.find(retained, fn(value) { value.inputs == inputs.key }) {
    Ok(value) -> Ok(value)
    Error(_) -> {
      // Discovery calls the installed MCP owner's definitions callback.
      use snapshot <- result.try(
        albedo_protect.attempt(fn() {
          session_catalog.inspect_with(home, inventory, id, inputs)
        })
        |> result.map_error(session_catalog.Failed)
        |> result.flatten,
      )
      use after <- result.try(session_catalog.inputs(home, inventory, id))
      case after.key == inputs.key {
        True -> Ok(runtime_state.Desired(inputs.key, inputs.saved, snapshot))
        False -> Error(session_catalog.Superseded(session_catalog.Discovery))
      }
    }
  }
}

/// The retained discovery while the saved choices and settings still match.
/// Skill, instruction, and MCP files are walked again only on a miss; changes
/// on disk reach a session through a reload.
fn retained_desired(
  inventory: session_catalog.Inventory,
  retained: List(runtime_state.Desired),
  home: String,
  id: String,
) -> Result(runtime_state.Desired, session_catalog.Failure) {
  use saved <- result.try(session_catalog.saved_key(home, inventory, id))
  case list.find(retained, fn(value) { value.saved == saved }) {
    Ok(value) -> Ok(value)
    Error(_) -> desired(inventory, retained, home, id)
  }
}

fn observe_composition_value(
  inventory: session_catalog.Inventory,
  cached: Option(runtime_state.Cached),
  discovery: session_catalog.Snapshot,
  id: String,
) -> Result(runtime_state.CompositionObservation, String) {
  let desired_revision =
    session_catalog.composition_revision(
      discovery,
      discovery.candidates
        |> list.filter(fn(candidate) {
          candidate.kind == capability_catalog.Extension
          && candidate.effective_enabled
        })
        |> list.map(fn(candidate) { candidate.id }),
    )
  let loaded = option.then(cached, fn(value) { value.loaded_revision })
  let availability = extension_availability(cached, discovery)
  let dependencies =
    inventory.installed
    |> list.map(fn(item) { #(item.name, item.requires) })
    |> dict.from_list
  let quarantine = observed_quarantine(inventory, cached)
  use glances <- result.try(case cached {
    None -> Ok([])
    Some(cached) ->
      albedo_protect.guarded(fn() {
        selection.glances(cached.composition, inventory.ledger, id, cached.cwd)
      })
  })
  Ok(runtime_state.CompositionObservation(
    discovery,
    desired_revision,
    loaded,
    case loaded {
      None -> False
      Some(revision) -> revision != desired_revision
    },
    dependencies,
    quarantine,
    availability,
    glances,
  ))
}

fn extension_availability(
  cached: Option(runtime_state.Cached),
  discovery: session_catalog.Snapshot,
) -> dict.Dict(String, Bool) {
  let failures =
    option.map(cached, fn(value) {
      composition.inactive(value.composition) |> list.map(fn(item) { item.0 })
    })
    |> option.unwrap([])
  let selected =
    option.map(cached, fn(value) {
      composition.extensions(value.composition)
      |> list.map(fn(item) { item.name })
    })
    |> option.unwrap([])

  list.map(
    discovery.candidates
      |> list.filter(fn(candidate) {
        candidate.kind == capability_catalog.Extension
      }),
    fn(candidate) {
      #(
        candidate.id,
        list.contains(selected, candidate.id)
          && !list.contains(failures, candidate.id),
      )
    },
  )
  |> dict.from_list
}

fn observed_quarantine(
  inventory: session_catalog.Inventory,
  cached: Option(runtime_state.Cached),
) -> List(extension.Quarantined) {
  list.append(
    inventory.quarantined,
    list.filter_map(
      option.map(cached, fn(value) { composition.inactive(value.composition) })
        |> option.unwrap([]),
      fn(failure) {
        list.find(inventory.installed, fn(item) { item.name == failure.0 })
        |> result.map(fn(item) {
          extension.Quarantined(item.name, item.description, failure.1)
        })
      },
    ),
  )
}

/// Reuse immutable discovery facts from observations and actual preparations.
pub fn retained_basis(
  state: runtime_state.State,
) -> List(runtime_state.Desired) {
  list.append(
    dict.values(state.desired),
    dict.values(state.compositions)
      |> list.filter_map(fn(cached) { option.to_result(cached.basis, Nil) }),
  )
}

/// `value`, or the equal one already in `held`. A worker's message carries its
/// own copy of what it found, so the runtime keeps this one instead: sessions
/// with the same inputs then hold one snapshot between them.
pub fn shared_basis(
  held: List(runtime_state.Desired),
  value: runtime_state.Desired,
) -> runtime_state.Desired {
  list.find(held, fn(known) { known == value }) |> result.unwrap(value)
}

/// `cached` for the runtime to keep, on the basis it already holds.
pub fn sharing_basis(
  state: runtime_state.State,
  cached: runtime_state.Cached,
) -> runtime_state.Cached {
  let basis = option.map(cached.basis, shared_basis(retained_basis(state), _))
  runtime_state.Cached(..cached, basis:)
}

pub fn observation_failure(
  state: runtime_state.State,
  id: String,
  captured: Option(runtime_state.Cached),
  discovered: Result(runtime_state.Desired, session_catalog.Failure),
) -> Option(session_catalog.Failure) {
  case dict.get(state.compositions, id) |> option.from_result {
    current if current != captured ->
      Some(session_catalog.Superseded(session_catalog.LoadedComposition))
    _ ->
      case discovered {
        Error(reason) -> Some(reason)
        Ok(_) -> None
      }
  }
}

pub fn deliver_observation(
  reply: runtime_state.ObservationReply,
  observed: runtime_state.ObservationResult,
  failure: Option(session_catalog.Failure),
) -> Nil {
  case reply, observed {
    runtime_state.CompositionReply(reply),
      runtime_state.CompositionResult(value)
    ->
      process.send(reply, case failure {
        Some(reason) -> Error(reason)
        None -> value
      })
    runtime_state.CatalogReply(reply), runtime_state.CatalogResult(value) ->
      process.send(reply, catalog_observation_reply(value, failure))
    runtime_state.CompositionReply(reply), runtime_state.CatalogResult(_) ->
      process.send(
        reply,
        Error(session_catalog.Failed("expected composition observation")),
      )
    runtime_state.CatalogReply(reply), runtime_state.CompositionResult(_) ->
      process.send(
        reply,
        Error(session_catalog.Failed("expected catalog observation")),
      )
  }
}

fn catalog_observation_reply(
  value: Result(runtime_state.CatalogObservation, session_catalog.Failure),
  failure: Option(session_catalog.Failure),
) -> Result(runtime_state.CatalogObservation, session_catalog.Failure) {
  case failure {
    Some(
      session_catalog.Superseded(session_catalog.LoadedComposition) as reason,
    )
    | Some(session_catalog.SessionMissing as reason) -> Error(reason)
    // A desired-read failure must retain available loaded commands.
    Some(reason) ->
      case value {
        Ok(value) ->
          Ok(
            runtime_state.CatalogObservation(..value, discovery: Error(reason)),
          )
        Error(_) -> Error(reason)
      }
    None -> value
  }
}

pub fn observe_loaded_state(
  state: runtime_state.State,
  id: String,
) -> Result(runtime_state.LoadedObservation, String) {
  let revision =
    dict.get(state.compositions, id)
    |> option.from_result
    |> option.then(fn(cached) { cached.loaded_revision })
  use #(kernel, lost) <- result.try(observe_loaded_kernel(state, id))
  use recorded <- result.try(case kernel {
    Some(_) -> Ok(None)
    None -> link.lookup(state.ledger, id)
  })
  let phase =
    loaded_kernel_phase(dict.has_key(state.booting, id), kernel, lost, recorded)
  Ok(runtime_state.LoadedObservation(
    revision,
    kernel,
    phase,
    option.map(recorded, fn(record) { record.kernel }),
  ))
}

fn observe_loaded_kernel(
  state: runtime_state.State,
  id: String,
) -> Result(#(Option(python.Observation), Bool), String) {
  case dict.get(state.sessions, id) {
    Error(_) -> Ok(#(None, False))
    Ok(current) ->
      case python.observation(current.kernel) {
        Ok(observed) -> Ok(#(Some(observed), False))
        Error(_) ->
          case python.alive(current.kernel) {
            False -> Ok(#(None, True))
            True -> Error("loaded kernel observation is unavailable")
          }
      }
  }
}

fn loaded_kernel_phase(
  booting: Bool,
  kernel: Option(python.Observation),
  lost: Bool,
  recorded: Option(link.Record),
) -> runtime_state.KernelState {
  case booting, kernel, lost, recorded {
    True, _, _, _ -> runtime_state.KernelBooting
    False, Some(observed), _, _ ->
      case observed.linked {
        True -> runtime_state.KernelAttached
        False -> runtime_state.KernelReattaching
      }
    False, None, True, _ -> runtime_state.KernelLost
    False, None, False, Some(_) -> runtime_state.KernelLost
    False, None, False, None -> runtime_state.NoKernel
  }
}

/// The ids in `loaded` whose composition is behind their desired one. They
/// are observed a few at a time: observation runs on the owner's worker
/// slots, so a wider window would only queue calls until their timeouts ran
/// out.
pub fn needing_reload(
  pool: admission.Pool,
  home: String,
  loaded: List(String),
) -> Result(List(String), String) {
  loaded
  |> list.sized_chunk(runtime_state.boot_slots - 1)
  |> list.try_fold([], fn(ids, window) {
    use observed <- result.try(observe_window(pool, home, window))
    Ok(list.append(observed, ids))
  })
}

/// The ids in `window` that need a reload, observed concurrently.
fn observe_window(
  pool: admission.Pool,
  home: String,
  window: List(String),
) -> Result(List(String), String) {
  let answers = process.new_subject()
  let tickets =
    list.map(window, fn(id) {
      let answer = fn(outcome) { process.send(answers, #(id, outcome)) }
      let reserved =
        admission.submit_subject(
          pool,
          admission.Observation,
          id,
          runtime_state.ObserveComposition(home, id, _),
          runtime_state.observe_call_ms,
          answer,
          fn(reason) { answer(Error(session_catalog.Failed(reason))) },
        )
      case reserved {
        Ok(_) -> reserved
        Error(refusal) -> {
          answer(Error(session_catalog.Failed(admission.refusal_text(refusal))))
          reserved
        }
      }
    })
  let outcome =
    list.try_fold(window, [], fn(ids, _) {
      case process.receive(answers, runtime_state.observe_timeout_ms) {
        Error(Nil) -> Error("runtime composition observation is unavailable")
        Ok(#(_, Error(session_catalog.SessionMissing))) -> Ok(ids)
        Ok(#(_, Error(failure))) -> Error(session_catalog.failure_text(failure))
        Ok(#(id, Ok(observed))) ->
          Ok(case observed.needs_reload {
            True -> [id, ..ids]
            False -> ids
          })
      }
    })
  case outcome {
    Error(_) ->
      list.filter_map(tickets, fn(ticket) { ticket })
      |> list.each(admission.cancel)
    Ok(_) -> Nil
  }
  outcome
}
