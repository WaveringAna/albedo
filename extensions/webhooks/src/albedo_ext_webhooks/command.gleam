import albedo_ext_webhooks/ledger as hooks
import albedo_ext_webhooks/service
import albedo_sdk/command.{
  type Command, Argument, Command, Data, ModelCall, UserCall,
}
import albedo_sdk/page
import albedo_sdk/storage
import albedo_sdk/webhook_address as webhook_intake
import albedo_wire_router as router
import gleam/bool
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

pub fn command() -> Command(command.Invocation) {
  Command(
    "/webhooks",
    "Manage signed webhooks targeting this session. Agent management requires the human opt-in on the Webhooks screen. Generated secrets are returned only on create or rotate.",
    [
      Argument(
        "action",
        "list, create, create_with_secret, rotate, rotate_with_secret, signature, enable, disable, delete",
        False,
        [],
      ),
      Argument(
        "details",
        "hook name or id, then a secret (create/rotate_with_secret) or a header and prefix (signature)",
        False,
        [],
      ),
    ],
    True,
    False,
    False,
    None,
    fn(invocation: command.Invocation, caller, args) {
      let command.Invocation(storage: db, session:, intake_port:, ..) =
        invocation
      let #(action, details) = page.args(args, "")
      let view = fn(hook) { hooks.to_json(hook, intake_port()) }
      let actor = case caller {
        UserCall -> hooks.Human
        ModelCall -> hooks.Agent(session)
      }
      case action, caller {
        "", UserCall | "list", UserCall -> listing(db, session, view)
        "", ModelCall | "list", ModelCall ->
          check(hooks.list(db, actor, session))
          |> result.map(fn(items) { Data(json.array(items, view)) })
        "agent_on", UserCall | "agent_off", UserCall -> {
          let on = action == "agent_on"
          use _ <- result.map(check(hooks.allow_agent(db, session, on)))
          invocation.invalidate(
            [router.path(router.GetHookPermission(uri.percent_encode(session)))],
            [session],
            False,
          )
          done("Agent webhook management " <> if_on(on))
        }
        "agent_on", ModelCall | "agent_off", ModelCall ->
          Error("only a human can change the agent permission")
        _, _ -> manage_hook(invocation, actor, caller, action, details)
      }
    },
  )
}

fn manage_hook(
  invocation: command.Invocation,
  actor: hooks.Actor,
  caller: command.Caller,
  action: String,
  details: String,
) -> Result(command.Outcome, String) {
  let command.Invocation(storage: db, session:, intake_port:, ..) = invocation
  let view = fn(hook) { hooks.to_json(hook, intake_port()) }
  case action, caller {
    "create", _ | "create_with_secret", _ -> {
      let #(name, secret) = secret_args(action, details)
      use p <- result.map(check(hooks.create(db, actor, session, name, secret)))
      service.invalidate_hook(invocation.invalidate, p.hook)
      receipt(p, secret == None, intake_port())
    }
    "create_in", UserCall -> {
      let #(target_session, rest) = page.split(details)
      let #(name, supplied) = page.split(rest)
      let secret = case supplied {
        "" -> None
        _ -> Some(supplied)
      }
      use p <- result.map(
        check(hooks.create(db, actor, target_session, name, secret)),
      )
      service.invalidate_hook(invocation.invalidate, p.hook)
      receipt(p, secret == None, intake_port())
    }
    "create_in", ModelCall ->
      Error("an agent can only create hooks for its own session")
    "signature", _ -> {
      let #(id, setting) = page.split(details)
      let #(header, prefix) = page.split(setting)
      use hook <- result.try(target(db, actor, session, id))
      use updated <- result.map(
        check(hooks.configure(
          db,
          actor,
          hook.session,
          id,
          hook.revision,
          header,
          prefix,
        )),
      )
      service.invalidate_hook(invocation.invalidate, updated)
      Data(view(updated))
    }
    "rotate", _ | "rotate_with_secret", _ -> {
      let #(id, secret) = secret_args(action, details)
      use hook <- result.try(target(db, actor, session, id))
      use p <- result.map(
        check(hooks.rotate(db, actor, hook.session, id, hook.revision, secret)),
      )
      service.invalidate_hook(invocation.invalidate, p.hook)
      receipt(p, secret == None, intake_port())
    }
    "enable", _ | "disable", _ | "delete", _ -> {
      use hook <- result.try(target(db, actor, session, details))
      use updated <- result.map(
        case action {
          "delete" ->
            hooks.delete(db, actor, hook.session, details, hook.revision)
          _ ->
            hooks.set_enabled(
              db,
              actor,
              hook.session,
              details,
              hook.revision,
              action == "enable",
            )
        }
        |> check,
      )
      service.invalidate_hook(invocation.invalidate, updated)
      Data(view(updated))
    }
    _, _ -> Error("unknown webhook action")
  }
}

/// The hook an id names. A human may manage any session's hooks; an agent
/// only its own.
fn target(
  db: storage.Storage,
  actor: hooks.Actor,
  session: String,
  id: String,
) -> Result(hooks.Hook, String) {
  case actor {
    hooks.Human -> hooks.find(db, id)
    hooks.Agent(_) -> hooks.get(db, actor, session, id)
  }
  |> check
}

fn with_secret(action: String) -> Bool {
  string.ends_with(action, "_with_secret")
}

fn secret_args(action: String, details: String) -> #(String, Option(String)) {
  use <- bool.guard(when: !with_secret(action), return: #(details, None))
  let #(item, supplied) = page.split(details)
  #(item, Some(supplied))
}

fn if_on(enabled: Bool) -> String {
  use <- bool.guard(when: enabled, return: "on")
  "off"
}

fn done(message: String) -> command.Outcome {
  Data(json.object([#("message", json.string(message))]))
}

fn receipt(
  provisioned: hooks.Provisioned,
  generated: Bool,
  port: Result(Int, Nil),
) -> command.Outcome {
  let fields = [
    #("hook", hooks.to_json(provisioned.hook, port)),
    #(
      "message",
      json.string(
        webhook_intake.address(port, provisioned.hook.id)
        <> case generated {
          True -> " · secret (copy now): " <> provisioned.secret
          False -> " · secret saved"
        },
      ),
    ),
  ]
  Data(
    json.object(case generated {
      True -> [#("secret", json.string(provisioned.secret)), ..fields]
      False -> fields
    }),
  )
}

/// What the Webhooks screen shows: every session's hooks with their inboxes,
/// and whether this session's agent may manage its own. Secrets are never
/// listed.
fn listing(
  db: storage.Storage,
  session: String,
  view: fn(hooks.Hook) -> json.Json,
) -> Result(command.Outcome, String) {
  use #(items, agent) <- result.try(
    check(hooks.management_overview(db, session)),
  )
  let entries =
    list.map(items, fn(item) {
      json.object([
        #("hook", view(item.hook)),
        #("queued", json.int(item.pending)),
        #("deferred", json.nullable(item.deferral, json.string)),
      ])
    })
  Ok(
    Data(
      json.object([
        #("session", json.string(session)),
        #("agentManagement", json.bool(agent)),
        #("hooks", json.preprocessed_array(entries)),
      ]),
    ),
  )
}

fn check(op: Result(a, hooks.Error)) -> Result(a, String) {
  result.map_error(op, describe)
}

fn describe(error: hooks.Error) -> String {
  case error {
    hooks.Invalid(message) -> message
    hooks.Denied ->
      "agent webhook management is disabled or this session does not own the hook"
    hooks.NotFound -> "webhook not found"
    hooks.Conflict -> "webhook changed; reload and retry"
    hooks.Unauthorized -> "invalid webhook signature"
    hooks.Overloaded -> "webhook inbox full"
    hooks.Gone(..) -> "this session moved to another daemon"
    hooks.Storage(message) -> message
  }
}
