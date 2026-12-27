//// Identified session creation planning, validation, and commit helpers for the session registry.

import albedo/assembly/acp/acp
import albedo/platform/refusal.{type Refusal}
import albedo/records/history/conversation
import albedo/records/history/history
import albedo/records/storage/mail
import albedo/records/storage/operations
import albedo/records/storage/sessions/session_configuration
import albedo/records/storage/sessions/session_lookup
import albedo/records/storage/sessions/session_rows
import albedo/records/storage/submission
import albedo/runtime
import albedo/session/history/session_provider
import albedo/session/registry/child_models
import albedo/session/session/creation as session_creation
import albedo/workspace/locations
import albedo_clock
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/family as families
import albedo_sdk/follow
import albedo_sdk/history as stored_history
import albedo_sdk/letter as mail_value
import albedo_sdk/location
import albedo_sdk/profiles as configuration
import albedo_sdk/prompts
import albedo_sdk/session_control as agents
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

@internal
pub type Selection {
  Selection(
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
    model: Option(child_models.Choice),
  )
}

@internal
pub type Plan {
  Decided(Result(operations.Receipt, Refusal))
  Commit(fn() -> Result(#(operations.Receipt, Bool), Refusal))
}

/// The client identity names both the creation decision and the session. All
/// lookup and validation happen before resolving defaults for a first attempt.
@internal
pub fn create_identified(
  host: runtime.Runtime,
  home: String,
  id: String,
  intent: session_creation.Intent,
  choice: Result(Selection, Refusal),
) -> Plan {
  let db = runtime.ledger(host)
  let submitted = session_creation.encode(intent) |> json.to_string
  let operation =
    operations.Request(
      id,
      operations.fingerprint(submitted),
      operations.Create,
      id,
      None,
    )
  // An ACP creation is recovered by resending it: an identical retry of an
  // existing session returns its retained decision instead of a 412.
  let recovered = case intent {
    session_creation.AcpSession(..) -> operations.check(db, operation)
    _ -> Ok(None)
  }
  case recovered {
    Ok(Some(receipt)) -> Decided(Ok(receipt))
    Error(refusal.IdConflict) -> Decided(Error(refusal.CreationConflict))
    _ ->
      create_checked(host, home, db, id, intent, choice, submitted, operation)
  }
}

fn create_checked(
  host: runtime.Runtime,
  home: String,
  db: store.Store,
  id: String,
  intent: session_creation.Intent,
  choice: Result(Selection, Refusal),
  submitted: String,
  operation: operations.Request,
) -> Plan {
  // One snapshot: the commit runs in another request's process, so separate
  // reads could miss its session yet find its receipt, and answer this
  // request with that request's 201.
  let checked =
    store.snapshot(db, fn(snapshot) {
      use prior <- result.try(
        conversation.creation_in(snapshot, id) |> refusal.storage,
      )
      use _ <- result.try(case prior {
        Some(record) if record.deleted_at != None ->
          Error(refusal.SessionDeleted)
        _ ->
          case session_rows.info(snapshot, id) |> refusal.storage {
            Ok(Some(_)) -> Error(refusal.SessionExists)
            Ok(None) -> Ok(Nil)
            Error(error) -> Error(error)
          }
      })
      operations.check_in(snapshot, operation)
    })
  case checked {
    Error(reason) -> Decided(Error(reason))
    Ok(Some(receipt)) -> Decided(Ok(receipt))
    Ok(None) ->
      plan_identified_creation(
        host,
        home,
        db,
        id,
        intent,
        choice,
        submitted,
        operation,
      )
  }
}

fn plan_identified_creation(
  host: runtime.Runtime,
  home: String,
  db: store.Store,
  id: String,
  intent: session_creation.Intent,
  choice: Result(Selection, Refusal),
  submitted: String,
  operation: operations.Request,
) -> Plan {
  let prepared = {
    use selected <- result.try(choice)
    use info <- result.try(build_creation_info(
      host,
      home,
      db,
      id,
      intent,
      selected,
    ))
    Ok(#(info, selected.prompts, selected.assistant_name))
  }
  case prepared {
    Error(reason) ->
      Commit(fn() {
        session_creation.reject(
          db,
          operation,
          session_creation.rejection(reason),
        )
        |> result.map(fn(receipt) { #(receipt, False) })
      })
    Ok(#(info, prompts_value, assistant_name)) -> {
      let resolved = conversation.resolved_creation(info)
      let name = creation_intent_name(intent)
      let creation =
        conversation.Creation(
          operation,
          submitted,
          resolved,
          name,
          prompts_value,
          assistant_name,
        )
      Commit(fn() {
        commit_creation(
          db,
          runtime.followers(host),
          id,
          intent,
          info,
          creation,
          operation,
        )
      })
    }
  }
}

fn creation_intent_name(intent: session_creation.Intent) -> Option(String) {
  case intent {
    session_creation.NewSession(_, name, _, _, _, _, _, _, _)
    | session_creation.ForkSession(_, _, name)
    | session_creation.SideQuestionSession(_, _, name, _) -> name
    session_creation.ChildSession(_, _, name, _, _, _, _, _, _) -> Some(name)
    session_creation.AcpSession(..) -> None
  }
}

fn build_creation_info(
  host: runtime.Runtime,
  home: String,
  db: store.Store,
  id: String,
  intent: session_creation.Intent,
  selected: Selection,
) -> Result(conversation.Info, Refusal) {
  let prompts_value = selected.prompts
  let assistant_name = selected.assistant_name
  let choice = selected.model
  case intent {
    session_creation.NewSession(
      workspace,
      _name,
      provider_name,
      model,
      effort,
      _,
      cyber_access,
      _,
      _,
    ) ->
      build_new_session_info(
        host,
        home,
        id,
        workspace,
        provider_name,
        model,
        effort,
        cyber_access,
        choice,
        prompts_value,
        assistant_name,
      )
    session_creation.AcpSession(workspace, _, _) -> {
      use workspace <- result.try(
        locations.workspace(workspace) |> result.map_error(refusal.workspace),
      )
      use provider <- result.try(
        configuration.active(home)
        |> result.map_error(refusal.ProviderUnconfigured),
      )
      use effort <- result.try(selected_effort(
        host,
        home,
        provider.name,
        provider.model,
        None,
      ))
      Ok(session_info.Info(
        id,
        "new session",
        location.to_string(workspace),
        provider.name,
        provider.model,
        provider.protocol,
        session_info.Idle,
        None,
        effort,
        None,
        False,
        None,
        None,
        None,
      ))
    }
    session_creation.ForkSession(source, _, _name)
    | session_creation.SideQuestionSession(source, _, _name, _) -> {
      use above <- result.try(session_lookup.info(storage.host(db), source))
      Ok(
        session_info.Info(
          ..above,
          id: id,
          stage: session_info.Idle,
          last_assistant_at: None,
        ),
      )
    }
    session_creation.ChildSession(parent, address, _name, _, _, _, effort, _, _) -> {
      use above <- result.try(session_lookup.info(storage.host(db), parent))
      use _ <- result.try(
        families.valid_name(address)
        |> result.map_error(fn(failure) {
          refusal.ChildAddressInvalid(families.name_text(failure))
        }),
      )
      use #(provider, model) <- result.try(option.unwrap(
        choice,
        Error(refusal.Unavailable("the model choice was not resolved")),
      ))
      use effort <- result.try(selected_effort(
        host,
        home,
        provider.name,
        model,
        effort,
      ))
      Ok(
        session_info.Info(
          ..above,
          id: id,
          title: address,
          provider: provider.name,
          model: model,
          protocol: provider.protocol,
          stage: session_info.Idle,
          last_assistant_at: None,
          effort: effort,
          tier: None,
          fast: False,
          cyber_access: None,
          prompts: option.map(prompts_value, prompts.metadata),
          assistant_name:,
        ),
      )
    }
  }
}

fn build_new_session_info(
  host: runtime.Runtime,
  home: String,
  id: String,
  workspace: String,
  provider_name: Option(String),
  model: Option(String),
  effort: Option(String),
  cyber_access: Option(String),
  choice: Option(child_models.Choice),
  prompts_value: Option(prompts.PromptSet),
  assistant_name: Option(String),
) -> Result(conversation.Info, Refusal) {
  use workspace <- result.try(
    locations.workspace(workspace) |> result.map_error(refusal.workspace),
  )
  use provider <- result.try(resolve_creation_provider(
    home,
    choice,
    provider_name,
  ))
  use #(provider, model) <- result.try(case choice {
    Some(choice) -> choice
    None -> Ok(#(provider, option.unwrap(model, provider.model)))
  })
  use effort <- result.try(selected_effort(
    host,
    home,
    provider.name,
    model,
    effort,
  ))
  Ok(session_info.Info(
    id,
    "new session",
    location.to_string(workspace),
    provider.name,
    model,
    provider.protocol,
    session_info.Idle,
    None,
    effort,
    None,
    False,
    cyber_access,
    option.map(prompts_value, prompts.metadata),
    assistant_name,
  ))
}

fn resolve_creation_provider(
  home: String,
  choice: Option(child_models.Choice),
  provider_name: Option(String),
) -> Result(configuration.Provider, Refusal) {
  case choice {
    Some(Ok(#(provider, _))) -> Ok(provider)
    Some(Error(reason)) -> Error(reason)
    None ->
      case provider_name {
        Some(name) -> lookup_named_provider(home, name)
        None ->
          configuration.active(home)
          |> result.map_error(refusal.ProviderUnconfigured)
      }
  }
}

fn lookup_named_provider(
  home: String,
  name: String,
) -> Result(configuration.Provider, Refusal) {
  use profiles <- result.try(
    configuration.profiles(home)
    |> result.map_error(refusal.ProviderUnconfigured),
  )
  case
    list.find(profiles, fn(profile) {
      case profile {
        Ok(provider) -> provider.name == name
        Error(#(id, _)) -> id == name
      }
    })
  {
    Ok(Ok(provider)) -> Ok(provider)
    Ok(Error(#(_, reason))) -> Error(refusal.ProviderUnconfigured(reason))
    Error(_) -> Error(refusal.ProviderProfileUnknown)
  }
}

/// Commits a decided creation: whether a session now exists to hold, or the
/// receipt of a refusal.
fn commit_creation(
  db: store.Store,
  followers: List(follow.Follower),
  id: String,
  intent: session_creation.Intent,
  info: conversation.Info,
  creation: conversation.Creation,
  operation: operations.Request,
) -> Result(#(operations.Receipt, Bool), Refusal) {
  let result = case intent {
    session_creation.NewSession(context_window:, ..) ->
      conversation.create_identified(db, info, creation, context_window)
    session_creation.AcpSession(_, _, identities) ->
      conversation.create_acp_identified(
        db,
        info,
        creation,
        acp.encode_identities(identities) |> json.to_string,
      )
    session_creation.SideQuestionSession(source, _, _, exchange) -> {
      use promotion <- result.try(option.to_result(
        exchange,
        refusal.SideQuestionNotFound,
      ))
      history.fork_identified(
        db,
        followers,
        history.ForkCreation(source, id, promotion.checkpoint, creation, [
          types.User(promotion.question),
          types.Assistant(promotion.answer),
        ]),
      )
    }
    session_creation.ForkSession(source, checkpoint, _) -> {
      use checkpoint <- result.try(
        int.parse(checkpoint)
        |> result.replace_error(refusal.Unavailable("invalid checkpoint")),
      )
      history.fork_identified(
        db,
        followers,
        history.ForkCreation(source, id, checkpoint, creation, []),
      )
    }
    session_creation.ChildSession(
      parent,
      address,
      _,
      input_id,
      task,
      _,
      _,
      _,
      _,
    ) -> {
      let letter =
        mail_value.Letter(
          input_id,
          id,
          Some(parent),
          families.name_of(storage.host(db), parent),
          mail_value.Task,
          task,
          albedo_clock.system_ms(),
        )
      let submitted =
        submission.Submission(
          mail.display(letter),
          mail.text(letter),
          "",
          submission.Mail(input_id, mail_value.Task),
          [],
          Some(input_id),
          Some(input_id),
          None,
          [],
          None,
        )
      let input = session_creation.task_input(input_id, id, task)
      use _ <- result.try(operations.validate_id(
        input_id,
        albedo_clock.system_ms(),
      ))
      conversation.create_child_identified(
        db,
        conversation.ChildCreation(
          info,
          creation,
          parent,
          address,
          input,
          submission.encode(submitted),
          letter,
        ),
      )
    }
  }
  case result {
    Error(refusal.SessionExists) -> Error(refusal.SessionExists)
    Error(refusal.SessionDeleted) -> Error(refusal.SessionDeleted)
    Error(reason) ->
      session_creation.reject(db, operation, session_creation.rejection(reason))
      |> result.map(fn(receipt) { #(receipt, False) })
    Ok(receipt) -> Ok(#(receipt, True))
  }
}

@internal
pub fn selected_effort(
  host: runtime.Runtime,
  home: String,
  provider: String,
  model: String,
  supplied: Option(String),
) -> Result(Option(String), Refusal) {
  use _ <- result.try(
    case
      string.trim(model) != ""
      && string.code_unit_size(model) <= 512
      && !string.contains(model, "\r")
      && !string.contains(model, "\n")
    {
      True -> Ok(Nil)
      False -> Error(refusal.ModelMissing)
    },
  )
  let efforts = session_provider.model_efforts(host, home, provider, model)
  case supplied {
    None ->
      case
        session_provider.validate_effort(
          host,
          home,
          provider,
          model,
          Some("inherit"),
        )
      {
        Ok(Nil) -> Ok(Some("inherit"))
        // Nobody asked for the profile's level, so a model without it starts
        // on its own default.
        Error(refusal.SavedEffortUnsupported) -> Ok(Some("default"))
        Error(reason) -> Error(reason)
      }
    Some("inherit") | Some("default") -> {
      use _ <- result.try(session_provider.validate_effort(
        host,
        home,
        provider,
        model,
        supplied,
      ))
      Ok(supplied)
    }
    Some(value) ->
      case session_provider.lists_effort(efforts, value) {
        True -> Ok(Some(value))
        False -> Error(refusal.EffortUnsupported)
      }
  }
}

@internal
pub fn available_agent_models(
  host: runtime.Runtime,
  ledger: store.Store,
  home: String,
  id: String,
  intent: Option(String),
) -> Result(agents.Reply, String) {
  use info <- result.try(stored_history.get(storage.host(ledger), id))
  let choices = child_models.available(host, home, info)
  case intent {
    None -> Ok(agents.AvailableModels(choices))
    Some("daybreak_blue") ->
      list.try_fold(choices, [], fn(found, choice) {
        filter_daybreak_model(host, home, info, found, choice)
      })
      |> result.map(fn(found) { agents.AvailableModels(list.reverse(found)) })
    Some(_) -> Error("unsupported cyber_access")
  }
}

fn filter_daybreak_model(
  host: runtime.Runtime,
  home: String,
  info: conversation.Info,
  found: List(String),
  choice: String,
) -> Result(List(String), String) {
  use #(provider, model) <- result.try(
    child_models.resolve(host, home, info, choice)
    |> result.map_error(refusal.explain),
  )
  case
    runtime.cyber_access(
      host,
      info.id,
      home,
      provider.name,
      provider.extension,
      model,
      provider.protocol,
    )
  {
    Ok(True) -> Ok([choice, ..found])
    Ok(False) -> Ok(found)
    Error(reason) ->
      Error("cannot verify Daybreak Blue for " <> choice <> ": " <> reason)
  }
}

@internal
pub fn verify_spawn_cyber_access(
  host: runtime.Runtime,
  home: String,
  parent: String,
  choice: child_models.Choice,
  intent: Option(String),
) -> child_models.Choice {
  case choice, intent {
    Ok(#(provider, selected)), Some("daybreak_blue") ->
      case
        runtime.cyber_access(
          host,
          parent,
          home,
          provider.name,
          provider.extension,
          selected,
          provider.protocol,
        )
      {
        Ok(True) -> choice
        Ok(False) ->
          Error(refusal.Unavailable(
            "Daybreak Blue unavailable for selected account/model",
          ))
        Error(reason) ->
          Error(refusal.Unavailable("cannot verify Daybreak Blue: " <> reason))
      }
    _, None -> choice
    _, Some(_) -> Error(refusal.Unavailable("unsupported cyber_access"))
  }
}

/// `choice`, unless `tier` names one its model does not offer. This can wait
/// on the provider's model list, so it runs in the caller's process.
@internal
pub fn verify_agent_tier(
  host: runtime.Runtime,
  home: String,
  caller: String,
  choice: child_models.Choice,
  tier: Option(String),
) -> child_models.Choice {
  use #(provider, model) <- result.try(choice)
  case session_configuration.chosen_tier(tier) {
    None -> choice
    Some(id) ->
      session_provider.tiers(host, home, caller, provider, model, None, None)
      |> session_provider.check_tier(id)
      |> result.try(fn(_) { choice })
  }
}

/// The tier ids of those `models`, each "provider/model", that offer any.
@internal
pub fn offered_tiers(
  host: runtime.Runtime,
  home: String,
  caller: String,
  models: List(String),
) -> List(#(String, List(String))) {
  let profiles = configuration.providers(home) |> result.unwrap([])
  list.filter_map(models, fn(choice) {
    use #(profile, model) <- result.try(child_models.qualified(profiles, choice))
    case
      session_provider.tiers(host, home, caller, profile, model, None, None)
    {
      extension.Tiers(list: [_, ..] as offered, ..) ->
        Ok(#(choice, list.map(offered, fn(tier) { tier.id })))
      _ -> Error(Nil)
    }
  })
}

@internal
pub fn agent_effort(
  efforts: List(types.Effort),
  requested: Option(String),
) -> Result(Option(String), String) {
  case requested {
    None -> Ok(Some("inherit"))
    Some(effort) ->
      case
        effort == "inherit"
        || effort == "default"
        || session_provider.lists_effort(efforts, effort)
      {
        True -> Ok(Some(effort))
        False ->
          case efforts {
            [] ->
              Error(
                "unsupported effort "
                <> effort
                <> "; this model does not support reasoning effort",
              )
            _ ->
              Error(
                "unsupported effort "
                <> effort
                <> "; available: "
                <> string.join(list.map(efforts, types.effort_name), ", "),
              )
          }
      }
  }
}
