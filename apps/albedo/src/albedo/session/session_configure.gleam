//// Validate editable session changes without preparing or reloading a kernel.

import albedo/context/provider_request
import albedo/observation/events as view
import albedo_sdk/session_info

import albedo/history/conversation
import albedo/observation/bus
import albedo/refusal.{type Refusal}
import albedo/runtime
import albedo/session/session_agent
import albedo/session/session_configuration as config
import albedo/session/session_configure_choices
import albedo/session/session_extensions
import albedo/session/session_history
import albedo/session/session_provider
import albedo/session/session_state
import albedo/session/turn
import albedo/storage/session_prompts
import albedo_clock
import albedo_model as types
import albedo_sdk/context_limits
import albedo_sdk/extension
import albedo_sdk/profiles as configuration
import albedo_sdk/settings_store
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Request {
  Conditional(expected: config.Version, patch: config.Patch)
  SelectModel(
    model: String,
    provider: option.Option(String),
    effort: option.Option(String),
  )
  SwitchModel(
    model: String,
    provider: String,
    note: #(types.Input, transcript.Kind),
    timestamp: Int,
  )
  SelectEffort(level: String)
  SelectTier(tier: option.Option(String))
  SelectContextWindow(tokens: option.Option(Int))
  /// The person's own name for the session; None clears it.
  SelectName(name: option.Option(String))
}

pub fn change(
  state: session_state.State(message),
  request: Request,
) -> #(session_state.State(message), Result(config.Configuration, Refusal)) {
  let ledger = runtime.ledger(state.host)
  let prepared = {
    use current <- result.try(
      store.snapshot(ledger, config.read_in(_, state.info.id))
      |> refusal.storage,
    )
    use #(expected, patch) <- result.try(request_patch(state, current, request))
    use <- bool.guard(
      current.revision != expected.revision
        || current.family.revision != expected.family_revision,
      Error(refusal.ConfigurationChanged),
    )
    use candidate <- result.try(session_configure_choices.normalize_strategies(
      config.apply(current, patch),
      patch.selection.extensions,
      runtime.installed(state.host),
    ))
    // A new model/profile must not inherit a previous billable opt-in.
    let candidate = reset_model_options(candidate, current, patch)
    let diff = configuration_diff(candidate, current, patch, request)
    use <- bool.guard(
      diff.requires_idle && is_session_busy(state),
      Error(refusal.Busy("session_busy")),
    )
    use #(state, observed_provider, candidate) <- result.try(
      validate_requested_model(state, candidate, request, diff.model_changed),
    )
    use observed_provider <- result.try(validate_fast_mode(
      state,
      candidate,
      diff.fast_changed || diff.model_changed || patch.fast == Some(True),
      observed_provider,
    ))
    use observed_provider <- result.try(validate_tier(
      state,
      candidate,
      diff.tier_changed || diff.model_changed,
      observed_provider,
    ))
    use observed_provider <- result.try(validate_cyber_access(
      state,
      candidate,
      current,
      patch,
      observed_provider,
    ))
    let protocol = resolved_protocol(observed_provider, state.info.protocol)
    let model_changed =
      diff.model_changed
      || model_identity_changed(candidate, current)
      || protocol != state.info.protocol
    use #(saved, renumbered) <- result.try(
      settings_store.lock(
        state.home,
        fn() {
          commit_locked_configuration(
            state,
            ledger,
            expected,
            candidate,
            patch,
            request,
            protocol,
            observed_provider,
            diff.prompts_changed,
          )
        },
        fn(failure) {
          Error(
            refusal.Unavailable(settings_store.reason(
              failure,
              busy: "settings_unavailable",
            )),
          )
        },
      ),
    )
    let state = bump_title_revision(state, patch, model_changed)
    Ok(#(
      state,
      protocol,
      saved,
      renumbered,
      model_changed,
      diff.context_changed,
    ))
  }
  case prepared {
    Error(error) -> #(state, Error(error))
    Ok(#(state, protocol, saved, renumbered, model_changed, context_changed)) ->
      apply_saved_configuration(
        state,
        request,
        protocol,
        saved,
        renumbered,
        model_changed,
        context_changed,
      )
  }
}

type ConfigurationDiff {
  ConfigurationDiff(
    model_changed: Bool,
    fast_changed: Bool,
    tier_changed: Bool,
    prompts_changed: Bool,
    requires_idle: Bool,
    context_changed: Bool,
  )
}

fn configuration_diff(
  candidate: config.Configuration,
  current: config.Configuration,
  patch: config.Patch,
  request: Request,
) -> ConfigurationDiff {
  let cyber_changed = candidate.cyber_access != current.cyber_access
  let fast_changed = candidate.fast != current.fast
  let tier_changed = candidate.tier != current.tier
  let model_changed = model_identity_changed(candidate, current)
  let window_changed = candidate.context_window != current.context_window
  let selection_changed = candidate.selection != current.selection
  let prompts_changed = patch.prompts != None || patch.assistant_name != None
  let option_changed = fast_changed || tier_changed || cyber_changed
  let requires_idle =
    changes_require_idle(
      selection_changed,
      prompts_changed,
      model_changed,
      option_changed,
      request,
    )
  ConfigurationDiff(
    model_changed:,
    fast_changed:,
    tier_changed:,
    prompts_changed:,
    requires_idle:,
    context_changed: window_changed || option_changed,
  )
}

fn changes_require_idle(
  selection_changed: Bool,
  prompts_changed: Bool,
  model_changed: Bool,
  option_changed: Bool,
  request: Request,
) -> Bool {
  selection_changed
  || prompts_changed
  || { model_changed || option_changed }
  && !is_switch(request)
}

fn model_identity_changed(
  candidate: config.Configuration,
  current: config.Configuration,
) -> Bool {
  candidate.provider_profile != current.provider_profile
  || candidate.model != current.model
  || candidate.effort != current.effort
}

fn is_session_busy(state: session_state.State(message)) -> Bool {
  turn.running(state.activity) != None || state.booting != None
}

fn resolved_protocol(
  observed_provider: option.Option(configuration.Provider),
  fallback: types.Protocol,
) -> types.Protocol {
  case observed_provider {
    Some(provider) -> provider.protocol
    None -> fallback
  }
}

fn bump_title_revision(
  state: session_state.State(message),
  patch: config.Patch,
  model_changed: Bool,
) -> session_state.State(message) {
  let naming_changed =
    patch.name != None
    || patch.model != None
    || patch.provider_profile != None
    || model_changed
  case naming_changed {
    True ->
      session_state.State(..state, title_revision: state.title_revision + 1)
    False -> state
  }
}

fn reset_model_options(
  candidate: config.Configuration,
  current: config.Configuration,
  patch: config.Patch,
) -> config.Configuration {
  let candidate = case
    patch.fast == None
    && {
      candidate.provider_profile != current.provider_profile
      || candidate.model != current.model
    }
  {
    True -> config.Configuration(..candidate, fast: False)
    False -> candidate
  }
  let candidate = case
    patch.cyber_access,
    candidate.provider_profile != current.provider_profile
    || candidate.model != current.model
  {
    None, True -> config.Configuration(..candidate, cyber_access: None)
    _, _ -> candidate
  }
  case
    patch.tier,
    candidate.provider_profile != current.provider_profile
    || candidate.model != current.model
  {
    None, True -> config.Configuration(..candidate, tier: None)
    _, _ -> candidate
  }
}

fn validate_requested_model(
  state: session_state.State(message),
  candidate: config.Configuration,
  request: Request,
  model_changed: Bool,
) -> Result(
  #(
    session_state.State(message),
    option.Option(configuration.Provider),
    config.Configuration,
  ),
  Refusal,
) {
  let validate = case request {
    Conditional(..)
    | SelectContextWindow(..)
    | SelectName(..)
    | SelectTier(..) -> model_changed
    SelectModel(..) | SwitchModel(..) | SelectEffort(..) -> True
  }
  case validate {
    False -> Ok(#(state, None, candidate))
    True ->
      validate_model(state, candidate, request)
      |> result.map(fn(value) { #(value.0, Some(value.1), value.2) })
  }
}

fn validate_fast_mode(
  state: session_state.State(message),
  candidate: config.Configuration,
  changed: Bool,
  observed_provider: option.Option(configuration.Provider),
) -> Result(option.Option(configuration.Provider), Refusal) {
  use <- bool.guard(!candidate.fast || !changed, Ok(observed_provider))
  use provider <- result.try(
    configuration.named(state.home, candidate.provider_profile)
    |> result.map_error(refusal.ProviderUnconfigured),
  )
  use _ <- result.try(
    case
      session_provider.fast_mode(
        state,
        candidate.provider_profile,
        candidate.model,
        provider.protocol,
        candidate.effort,
      )
    {
      extension.FastAvailable(_, _) -> Ok(Nil)
      extension.FastUnavailable(reason) ->
        Error(refusal.FastUnsupported(reason))
      extension.FastUnknown(reason) -> Error(refusal.FastUnknown(reason))
    },
  )
  Ok(Some(provider))
}

fn validate_tier(
  state: session_state.State(message),
  candidate: config.Configuration,
  changed: Bool,
  observed_provider: option.Option(configuration.Provider),
) -> Result(option.Option(configuration.Provider), Refusal) {
  use <- bool.guard(!changed, Ok(observed_provider))
  case candidate.tier {
    None -> Ok(observed_provider)
    Some(id) -> {
      use provider <- result.try(
        configuration.named(state.home, candidate.provider_profile)
        |> result.map_error(refusal.ProviderUnconfigured),
      )
      use offered <- result.try(
        case
          session_provider.tiers(
            state,
            candidate.provider_profile,
            candidate.model,
            provider.protocol,
            candidate.effort,
            candidate.tier,
          )
        {
          extension.Tiers(list, _, _) -> Ok(list)
          extension.TiersUnavailable(reason) ->
            Error(refusal.TierUnsupported(reason))
          extension.TiersUnknown(reason) -> Error(refusal.TierUnknown(reason))
        },
      )
      case list.any(offered, fn(item) { item.id == id }) {
        True -> Ok(Some(provider))
        False ->
          Error(refusal.TierUnsupported(
            "this model does not offer the tier " <> id,
          ))
      }
    }
  }
}

fn validate_cyber_access(
  state: session_state.State(message),
  candidate: config.Configuration,
  current: config.Configuration,
  patch: config.Patch,
  observed_provider: option.Option(configuration.Provider),
) -> Result(option.Option(configuration.Provider), Refusal) {
  case candidate.cyber_access {
    None -> Ok(observed_provider)
    Some("daybreak_blue")
      if patch.cyber_access == None
      && candidate.cyber_access == current.cyber_access
      && candidate.model == current.model
      && candidate.provider_profile == current.provider_profile
    -> Ok(observed_provider)
    Some("daybreak_blue") -> {
      use provider <- result.try(
        configuration.named(state.home, candidate.provider_profile)
        |> result.map_error(refusal.ProviderUnconfigured),
      )
      use _ <- result.try(
        case
          runtime.cyber_access(
            state.host,
            state.info.id,
            state.home,
            candidate.provider_profile,
            provider.extension,
            candidate.model,
            provider.protocol,
          )
        {
          Ok(True) -> Ok(Nil)
          Ok(False) ->
            Error(refusal.Unavailable(
              "Daybreak Blue unavailable for selected account/model",
            ))
          Error(reason) ->
            Error(refusal.Unavailable("cannot verify Daybreak Blue: " <> reason))
        },
      )
      Ok(Some(provider))
    }
    Some(_) -> Error(refusal.Unavailable("unsupported cyber_access"))
  }
}

fn apply_saved_configuration(
  state: session_state.State(message),
  request: Request,
  protocol: types.Protocol,
  saved: config.Configuration,
  renumbered: List(String),
  model_changed: Bool,
  context_changed: Bool,
) -> #(session_state.State(message), Result(config.Configuration, Refusal)) {
  let history = case model_changed {
    True ->
      option.map(state.history, session_history.tag_unknown_provider(
        _,
        state.info.provider,
      ))
    False -> state.history
  }
  // An agent holds a conversation only for the profile that names it.
  let state = case saved.provider_profile == state.info.provider {
    True -> state
    False -> session_agent.release(state)
  }
  let state =
    session_state.State(
      ..state,
      info: session_info.Info(
        ..state.info,
        title: config.display_name(saved),
        provider: saved.provider_profile,
        model: saved.model,
        protocol: protocol,
        effort: saved.effort,
        tier: saved.tier,
        fast: saved.fast,
        cyber_access: saved.cyber_access,
      ),
      history: history,
      live_output: saved.live_output,
      safety_halted: case
        model_changed || saved.cyber_access != state.info.cyber_access
      {
        True -> None
        False -> state.safety_halted
      },
      context: case model_changed || context_changed {
        True -> session_state.unprepared()
        False -> state.context
      },
    )
  let base = "/sessions/" <> state.info.id
  bus.invalidate(
    [
      "/sessions",
      base,
      ..list.map(renumbered, fn(session) { "/sessions/" <> session })
    ],
    [state.info.id, ..renumbered],
    False,
  )
  let state = maybe_refresh_prompts(state, request)
  let state = state |> session_state.invalidate(view.StaleSession, base)
  let state = case model_changed || context_changed {
    True ->
      state
      |> session_state.invalidate(view.StaleContext, base <> "/context")
    False -> state
  }
  #(state, Ok(saved))
}

fn maybe_refresh_prompts(
  state: session_state.State(message),
  request: Request,
) -> session_state.State(message) {
  case request {
    Conditional(_, patch)
      if patch.prompts != None || patch.assistant_name != None
    -> {
      // The transaction released durable prompt pins; discard the old
      // identity's in-memory history and provider cache before reloading.
      let state =
        session_state.State(
          ..state,
          history: None,
          pin: provider_request.Unpinned,
          prepared_head: None,
          latest_usage: None,
          context: session_state.unprepared(),
        )
      session_extensions.refresh_prompts(state)
    }
    _ -> state
  }
}

fn is_switch(request: Request) -> Bool {
  case request {
    SwitchModel(..) -> True
    _ -> False
  }
}

/// Validate a queued switch without changing saved configuration.
pub fn validate_switch(
  state: session_state.State(message),
  model: String,
  provider: String,
) -> Result(
  #(session_state.State(message), configuration.Provider, config.Configuration),
  Refusal,
) {
  use current <- result.try(
    store.snapshot(runtime.ledger(state.host), config.read_in(_, state.info.id))
    |> refusal.storage,
  )
  validate_model(
    state,
    config.Configuration(
      ..current,
      model: model,
      provider_profile: provider,
      cyber_access: None,
    ),
    SwitchModel(model, provider, #(types.User(""), transcript.Said(None)), 0),
  )
}

fn request_patch(
  state: session_state.State(message),
  current: config.Configuration,
  request: Request,
) -> Result(#(config.Version, config.Patch), Refusal) {
  let empty =
    config.Patch(
      name: None,
      provider_profile: None,
      model: None,
      effort: None,
      tier: None,
      fast: None,
      cyber_access: None,
      context_window: None,
      pinned: None,
      archived: None,
      pin_before: None,
      selection: config.SelectionPatch(None, None, None, None),
      catalog_revision: None,
      prompts: None,
      assistant_name: None,
      live_output: None,
    )
  let expected = config.Version(current.revision, current.family.revision)
  let busy = is_session_busy(state)
  case request {
    Conditional(expected, patch) -> Ok(#(expected, patch))
    SwitchModel(model, provider, _, _) ->
      Ok(#(
        expected,
        config.Patch(
          ..empty,
          model: Some(model),
          provider_profile: Some(provider),
          cyber_access: Some(None),
        ),
      ))
    SelectModel(model, provider, effort) ->
      select_model_patch(expected, empty, busy, model, provider, effort)
    SelectEffort(level) -> select_effort_patch(expected, empty, busy, level)
    SelectTier(tier) -> select_tier_patch(expected, empty, busy, tier)
    SelectName(name) -> Ok(#(expected, config.Patch(..empty, name: Some(name))))
    SelectContextWindow(tokens) ->
      select_context_window_patch(expected, empty, tokens)
  }
}

fn select_model_patch(
  expected: config.Version,
  empty: config.Patch,
  busy: Bool,
  model: String,
  provider: option.Option(String),
  effort: option.Option(String),
) -> Result(#(config.Version, config.Patch), Refusal) {
  use _ <- result.try(
    case
      busy
      || string.trim(model) == ""
      || string.code_unit_size(model) > 512
      || string.contains(model, "\r")
      || string.contains(model, "\n")
    {
      True ->
        Error(refusal.Unavailable("model must be nonempty and session idle"))
      False -> Ok(Nil)
    },
  )
  Ok(#(
    expected,
    config.Patch(
      ..empty,
      model: Some(model),
      provider_profile: provider,
      effort: option.map(effort, fn(level) {
        Some(string.trim(string.lowercase(level)))
      }),
    ),
  ))
}

fn select_effort_patch(
  expected: config.Version,
  empty: config.Patch,
  busy: Bool,
  level: String,
) -> Result(#(config.Version, config.Patch), Refusal) {
  use _ <- result.try(case busy {
    True ->
      Error(refusal.Unavailable("switching effort requires an idle session"))
    False -> Ok(Nil)
  })
  Ok(#(
    expected,
    config.Patch(
      ..empty,
      effort: Some(Some(string.trim(string.lowercase(level)))),
    ),
  ))
}

fn select_tier_patch(
  expected: config.Version,
  empty: config.Patch,
  busy: Bool,
  tier: option.Option(String),
) -> Result(#(config.Version, config.Patch), Refusal) {
  use _ <- result.try(case busy {
    True ->
      Error(refusal.Unavailable("switching tier requires an idle session"))
    False -> Ok(Nil)
  })
  Ok(#(expected, config.Patch(..empty, tier: Some(tier))))
}

fn select_context_window_patch(
  expected: config.Version,
  empty: config.Patch,
  tokens: option.Option(Int),
) -> Result(#(config.Version, config.Patch), Refusal) {
  use _ <- result.try(case option.map(tokens, context_limits.is_window) {
    Some(False) ->
      Error(refusal.Unavailable("context window must be a positive token count"))
    _ -> Ok(Nil)
  })
  Ok(#(expected, config.Patch(..empty, context_window: Some(tokens))))
}

/// Choosing one strategy replaces older explicit choices. Incoming null still
/// means inheritance, and conflicting choices in this request remain invalid.
fn commit_locked_configuration(
  state: session_state.State(message),
  ledger: store.Store,
  expected: config.Version,
  candidate: config.Configuration,
  patch: config.Patch,
  request: Request,
  protocol: types.Protocol,
  observed_provider: option.Option(configuration.Provider),
  prompts_changed: Bool,
) -> Result(#(config.Configuration, List(String)), Refusal) {
  use _ <- result.try(verify_provider_unchanged(state.home, observed_provider))
  use choices <- result.try(session_configure_choices.resolve_choices(
    state,
    candidate,
    patch,
  ))
  store.query(ledger, config.commit_in(
    _,
    config.Edit(
      expected,
      candidate,
      protocol,
      choices,
      patch.pin_before,
      append_configuration_notes(_, candidate, patch, request, prompts_changed),
    ),
  ))
}

fn verify_provider_unchanged(
  home: String,
  observed_provider: option.Option(configuration.Provider),
) -> Result(Nil, Refusal) {
  case observed_provider {
    None -> Ok(Nil)
    Some(observed) -> {
      use current_provider <- result.try(
        configuration.named(home, observed.name)
        |> result.map_error(refusal.ProviderUnconfigured),
      )
      case current_provider == observed {
        True -> Ok(Nil)
        False -> Error(refusal.SettingsChanged)
      }
    }
  }
}

fn append_configuration_notes(
  db: sqlight.Connection,
  candidate: config.Configuration,
  patch: config.Patch,
  request: Request,
  prompts_changed: Bool,
) -> Result(Nil, String) {
  use _ <- result.try(case prompts_changed {
    False -> Ok(Nil)
    True -> append_prompt_change_in(db, candidate, patch)
  })
  case request {
    SwitchModel(_, _, note, timestamp) ->
      conversation.append_note_in(
        db,
        candidate.id,
        note.0,
        note.1,
        timestamp,
        candidate.provider_profile,
      )
      |> result.replace(Nil)
    _ -> Ok(Nil)
  }
}

fn append_prompt_change_in(
  db: sqlight.Connection,
  candidate: config.Configuration,
  patch: config.Patch,
) -> Result(Nil, String) {
  let prompts_value = case patch.prompts {
    Some(value) -> Ok(value)
    None ->
      session_prompts.read_in(db, candidate.id)
      |> result.map(option.then(_, fn(value) { value.prompts }))
  }
  use prompts_value <- result.try(prompts_value)
  let assistant_name = candidate.assistant_name
  let label = option.unwrap(assistant_name, "the default assistant")
  let changed =
    transcript.note_row(
      "assistant identity changed",
      "Prompt values or assistant identity changed to " <> label <> ".",
    )
  use _ <- result.try(conversation.append_note_in(
    db,
    candidate.id,
    changed.0,
    changed.1,
    albedo_clock.system_ms(),
    candidate.provider_profile,
  ))
  use _ <- result.try(session_prompts.switch_in(
    db,
    candidate.id,
    prompts_value,
    assistant_name,
  ))
  conversation.reset_persona_prompt_in(db, candidate.id)
}

fn validate_model(
  state: session_state.State(message),
  candidate: config.Configuration,
  request: Request,
) -> Result(
  #(session_state.State(message), configuration.Provider, config.Configuration),
  Refusal,
) {
  use provider <- result.try(
    configuration.named(state.home, candidate.provider_profile)
    |> result.map_error(refusal.ProviderUnconfigured),
  )
  let efforts =
    session_provider.model_efforts(
      state.host,
      state.home,
      candidate.provider_profile,
      candidate.model,
    )
  use _ <- result.try(case candidate.effort {
    None -> Ok(Nil)
    Some("inherit") | Some("default") -> Ok(Nil)
    Some(level) ->
      case session_provider.lists_effort(efforts, level) {
        True -> Ok(Nil)
        False ->
          Error(case request {
            Conditional(..) -> refusal.EffortInvalid
            _ ->
              refusal.Unavailable(case efforts {
                [] ->
                  "model "
                  <> candidate.model
                  <> " does not support reasoning effort"
                _ ->
                  "unsupported reasoning effort: "
                  <> level
                  <> "; available: "
                  <> string.join(list.map(efforts, types.effort_name), ", ")
              })
          })
      }
  })
  use _ <- result.try(case candidate.effort {
    Some("inherit") | Some("default") ->
      session_provider.validate_effort(
        state.host,
        state.home,
        candidate.provider_profile,
        candidate.model,
        candidate.effort,
      )
    _ -> Ok(Nil)
  })
  use state <- result.try(
    session_history.ensure_history(state) |> refusal.storage,
  )
  use inputs <- result.try(
    session_history.projected_for(
      state.history,
      provider.name,
      provider.protocol,
    )
    |> result.map_error(fn(error) {
      case request {
        SelectModel(..) ->
          refusal.Unavailable("cannot switch provider: " <> error)
        _ -> refusal.Unavailable(error)
      }
    }),
  )
  // Validate the latest projection at queue and apply time, before configuration,
  // or a switch note can be saved. The profile's installed extension decides,
  // enabled or not. An extension without profile model rules accepts it.
  use _ <- result.try(
    case
      extension.profile_model(runtime.installed(state.host), provider.extension)
    {
      Some(rules) -> rules.replay(provider, candidate.model, inputs)
      None -> Ok(Nil)
    }
    |> refusal.storage,
  )
  Ok(#(state, provider, candidate))
}
