//// Session creation choices shared by admission and the registry.
//// HTTP syntax validation belongs to http_api; resolution and effects belong
//// to the registry. This module owns canonical intent and rejection policy.

import albedo/assembly/acp/acp
import albedo/platform/refusal.{type Refusal}
import albedo/records/side_question
import albedo/records/storage/operations
import albedo_sdk/editor_mcp
import albedo_sdk/prompts
import albedo_sdk/store
import gleam/bool
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Intent {
  NewSession(
    workspace: String,
    name: Option(String),
    provider_profile: Option(String),
    model: Option(String),
    effort: Option(String),
    /// The window this session compacts against, instead of the model's.
    context_window: Option(Int),
    cyber_access: Option(String),
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
  )
  ForkSession(
    source_session_id: String,
    checkpoint_id: String,
    name: Option(String),
  )
  SideQuestionSession(
    source_session_id: String,
    side_question_id: String,
    name: Option(String),
    exchange: Option(side_question.Promotion),
  )
  ChildSession(
    parent_id: String,
    address: String,
    name: String,
    initial_input_id: String,
    task: String,
    model: Option(String),
    effort: Option(String),
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
  )
  /// An editor's session over ACP. The servers carry literal secrets and
  /// never reach the encoded intent; their identities do.
  AcpSession(
    workspace: String,
    servers: List(editor_mcp.McpServer),
    identities: List(acp.Identity),
  )
}

/// Canonical submitted intent, before resolving defaults. Field order and
/// explicit nulls also determine retained operation fingerprints, so changing
/// this representation affects retries of previously recorded decisions.
pub fn encode(intent: Intent) -> json.Json {
  json.object(case intent {
    NewSession(
      workspace,
      name,
      provider,
      model,
      effort,
      window,
      cyber_access,
      prompt_values,
      assistant_name,
    ) ->
      list.flatten([
        [
          #("kind", json.string("new")),
          #("workspace", json.string(workspace)),
          #("name", json.nullable(name, json.string)),
          #("provider_profile", json.nullable(provider, json.string)),
          #("model", json.nullable(model, json.string)),
          #("effort", json.nullable(effort, json.string)),
        ],
        optional_field("cyber_access", cyber_access, json.string),
        // Absent unless set, so earlier requests keep their fingerprints.
        optional_field("context_window", window, json.int),
        optional_field("prompts", prompt_values, prompts.encode),
        optional_field("assistant_name", assistant_name, json.string),
      ])
    ForkSession(source, checkpoint, name) -> [
      #("kind", json.string("fork")),
      #("source_session_id", json.string(source)),
      #("checkpoint_id", json.string(checkpoint)),
      #("name", json.nullable(name, json.string)),
    ]
    SideQuestionSession(source, question, name, _) -> [
      #("kind", json.string("side_question")),
      #("source_session_id", json.string(source)),
      #("side_question_id", json.string(question)),
      #("name", json.nullable(name, json.string)),
    ]
    ChildSession(
      parent,
      address,
      name,
      input_id,
      task,
      model,
      effort,
      prompt_values,
      assistant_name,
    ) ->
      list.flatten([
        [
          #("kind", json.string("child")),
          #("parent_id", json.string(parent)),
          #("address", json.string(address)),
          #("name", json.string(name)),
          #("initial_input_id", json.string(input_id)),
          #("task", json.string(task)),
          #("model", json.nullable(model, json.string)),
          #("effort", json.nullable(effort, json.string)),
        ],
        optional_field("prompts", prompt_values, prompts.encode),
        optional_field("assistant_name", assistant_name, json.string),
      ])
    AcpSession(workspace, _, identities) -> [
      #("kind", json.string("acp")),
      #("workspace", json.string(workspace)),
      #("mcp_servers", acp.encode_identities(identities)),
    ]
  })
}

fn optional_field(
  key: String,
  value: Option(a),
  encode_value: fn(a) -> json.Json,
) -> List(#(String, json.Json)) {
  case value {
    Some(inner) -> [#(key, encode_value(inner))]
    None -> []
  }
}

/// Initial child tasks share message admission identity with HTTP inputs.
pub fn task_input(
  id: String,
  session: String,
  task: String,
) -> operations.Request {
  let submitted = operations.message_intent(task, [], []) |> json.to_string
  operations.Request(
    id,
    operations.fingerprint(submitted),
    operations.Message,
    session,
    None,
  )
}

/// Dependency failures remain retryable; durable refusals retain their decision.
pub fn reject(
  ledger: store.Store,
  operation: operations.Request,
  failure: operations.Rejection,
) -> Result(operations.Receipt, Refusal) {
  use <- bool.guard(
    when: failure.status >= 500,
    return: Error(refusal.Unavailable(failure.detail)),
  )
  operations.reject(ledger, operation, failure)
}

/// A refusal as the durable decision a creation records.
pub fn rejection(refusal: Refusal) -> operations.Rejection {
  let problem = refusal.failure(refusal)
  operations.Rejection(problem.status, problem.code, problem.detail)
}
