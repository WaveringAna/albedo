//// Mail between sessions for the model: one call, `mail.submit`. The daemon
//// derives the sender from the calling session, so python never names one.

import albedo_ext_mail/queue
import albedo_sdk/capability
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/letter as mail_value
import albedo_sdk/mail
import albedo_sdk/rpc
import albedo_sdk/service
import albedo_sdk/storage
import gleam/dynamic/decode
import gleam/json

import gleam/result

pub fn extension() -> extension.Extension {
  extension.Extension(
    "mail",
    "Letters between sessions: to your parent, your children and siblings by name, or any session by id.",
    [],
    [
      extension.ClientPlugin([
        client_api.Command("/queue", client_api.Read, [], queue.operation()),
      ]),
      extension.ServicePlugin(service.json(1024 * 64, queue.dispatch)),
      extension.CommandPlugin([queue_command()]),
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions: "await mail.submit(to, body) sends a letter; await mail.request(to, body) sends a request that stays open until the recipient sends any letter back; await mail.open() returns {owed, awaiting}. `to` is \"parent\", the name of a child or sibling, an agent handle from agents.sessions(), or a session id. Keep the full id for a linked computer, including when replying to the session in a <mail> block. Names outside your family do not resolve. It returns a receipt (id, to, name, status, forwarding): \"delivered\" was accepted by an idle recipient (its kernel may still be booting), \"queued\" waits behind its running turn or, with forwarding saying where (\"queued for vassago, unreachable since …\"), for a session on another daemon, \"pending\" is stored and arrives once that session is running. A letter another daemon does not take within a day comes back to you as not delivered. There is no mail.read: letters to you arrive in your conversation as <mail> blocks. Bodies over 1 MiB fail; write big results to a file and send the path. Failures raise MailError.",
          python_modules: ["mail"],
          routes: [
            #("mail", fn(context: host.Context, method, args) {
              handle(
                context.storage,
                context.letters,
                context.session,
                context.send_mail,
                method,
                args,
              )
            }),
          ],
        ),
      ),
    ],
    fn(setup: extension.Setup) { setup.inbox.initialise(setup.storage) },
    tables: [],
    uses:,
  )
}

/// `/queue`: what waits in the session's inbox, in the order it will be read.
/// The queue service answers it; the command is catalog metadata only.
fn queue_command() -> command.Command(command.Invocation) {
  command.resource(
    "/queue",
    "Show what waits in this session's inbox: drop, reorder or clear it.",
  )
}

fn handle(
  db: storage.Storage,
  letters: mail.Letters,
  session: String,
  send: fn(String, String, mail_value.Kind) ->
    Result(mail_value.Receipt, String),
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "mail.request" -> {
      request_letter(args, send)
    }
    "mail.open" -> {
      use _ <- result.try(
        rpc.args(args, [], decode.success(Nil), #(
          "invalid",
          "mail.open takes no arguments",
        )),
      )
      letters.open_json(db, session)
      |> result.map_error(fn(m) { #("invalid", m) })
    }
    "mail.submit" -> {
      let decoder = {
        use to <- decode.field("to", decode.string)
        use body <- decode.field("body", decode.string)
        use blocker <- decode.optional_field("blocker", False, decode.bool)
        decode.success(#(to, body, blocker))
      }
      use #(to, body, blocker) <- result.try(
        rpc.args(args, ["to", "body", "blocker"], decoder, #(
          "invalid",
          "mail.submit(to, body) takes two strings",
        )),
      )
      let body = case blocker {
        True -> "[blocker] " <> body
        False -> body
      }
      send(to, body, mail_value.Message)
      |> result.map(mail_value.receipt_json)
      |> result.map_error(fn(m) { #("invalid", m) })
    }
    _ -> Error(#("unknown_method", "Unknown mail method: " <> method))
  }
}

fn request_letter(
  args: decode.Dynamic,
  send: fn(String, String, mail_value.Kind) ->
    Result(mail_value.Receipt, String),
) -> Result(json.Json, #(String, String)) {
  let decoder = {
    use to <- decode.field("to", decode.string)
    use body <- decode.field("body", decode.string)
    decode.success(#(to, body))
  }
  case rpc.args(args, ["to", "body"], decoder, Nil) {
    Ok(#(to, body)) ->
      send(to, body, mail_value.RequestLetter)
      |> result.map(mail_value.receipt_json)
      |> result.map_error(fn(m) { #("invalid", m) })
    Error(_) -> Error(#("invalid", "mail.request(to, body) takes two strings"))
  }
}

/// The host capabilities this extension uses: it sends letters, reads open
/// requests, and shows, drops, and orders the queue of the session a queue
/// request names through that session's state, from a service bound to no
/// session.
const uses = [
  capability.Correspondence,
  capability.Inbox,
  capability.Mail,
  capability.SessionState,
]
