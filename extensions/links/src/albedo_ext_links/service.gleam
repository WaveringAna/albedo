import albedo_ext_links/ledger
import albedo_ext_links/presence
import albedo_sdk/client_api
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/input
import albedo_sdk/location
import albedo_sdk/sessions
import albedo_web/etag
import albedo_wire/common
import albedo_wire/links as wire
import albedo_wire_operations as ops
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/dict
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

fn failure(error: ledger.Failure) -> api.Failure {
  case error {
    ledger.PageChanged ->
      api.invalid("links page changed; read the collection again")
    ledger.Changed -> api.Failure(412, "precondition_failed", "links changed")
    ledger.AlreadyLinked -> api.Failure(409, "already_linked", "already linked")
    ledger.MemberNotLinked -> api.Failure(404, "not_found", "member not linked")
    ledger.MigrationConflict(alias, origin) ->
      api.Failure(
        409,
        "link_migration_conflict",
        "Legacy membership for "
          <> alias
          <> " conflicts with the group for "
          <> origin,
      )
    ledger.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

fn workspace(text: String) -> Result(String, api.Failure) {
  use text <- result.try(api.workspace_key(text))
  location.parse(text)
  |> result.map(location.to_string)
  |> result.map_error(api.invalid)
}

pub fn routes() -> api.Routes(extension.Daemon) {
  api.Routes("links", fn(daemon, req, route, matched) {
    case route {
      router.GetLinkGroup -> get_group(daemon, matched)
      router.MergeLinkGroups -> merge_groups(daemon, req, matched)
      router.UnlinkWorkspace -> unlink_member(daemon, req, matched)
      _ -> Error(api.not_found())
    }
  })
}

fn read_group(
  daemon: extension.Daemon,
  location: String,
) -> Result(#(String, ledger.Group), api.Failure) {
  use own <- result.try(workspace(location))
  use group <- result.try(
    ledger.read(daemon.storage, daemon.origins, own)
    |> result.map_error(failure),
  )
  Ok(#(own, group))
}

fn get_group(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_get_link_group_query,
  ))
  use #(own, group) <- result.try(read_group(daemon, query.workspace))
  let binding =
    "links:" <> group.workspace <> ":" <> int.to_string(group.revision)
  use offset <- result.try(
    api.page_start(daemon.home, binding, query.next, fn(text) {
      int.parse(text)
      |> result.replace_error(api.page_failure(api.ContinuationInvalid))
    }),
  )
  use group <- result.try(
    ledger.page(daemon.storage, daemon.origins, own, group, offset, query.limit)
    |> result.map_error(failure),
  )
  let members =
    api.bounded_items(group.members, 100_000, 0, json.string)
    |> list.map(fn(item) { item.0 })
  let end = offset + list.length(members)
  let next =
    api.next_page_token(
      daemon.home,
      binding,
      group.total > end,
      Ok(int.to_string(end)),
    )
  case query.view {
    Some(_) -> {
      Ok(api.reply_with_etag(
        200,
        ledger.etag(group),
        wire.encode_link_configuration(configuration(group, members, next)),
      ))
    }
    None -> {
      let observations = presence.presences(daemon.hosts, members, 5000)
      use session_counts <- result.try(
        sessions.counts_by_cwd(daemon.storage, members)
        |> result.map_error(api.Failure(503, "storage_failed", _)),
      )
      let rows =
        list.map2(members, observations, fn(member, observation) {
          let host =
            location.parse(member)
            |> result.replace_error(Nil)
            |> result.try(location.ssh_target)
            |> option.from_result
          wire.LinkGroupPresenceItem(
            workspace: member,
            session_count: dict.get(session_counts, member) |> result.unwrap(0),
            host: option.map(host, fn(target) {
              api.wire_host(daemon.hosts.observe(target, False))
            }),
            exists: case observation {
              presence.Here -> Some(True)
              presence.Gone -> Some(False)
              presence.Unknown(..) -> None
            },
          )
        })
      use client_page <- result.try(
        page(group, members)
        |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
      )
      Ok(api.reply(
        200,
        wire.encode_link_group(wire.LinkGroup(
          page: Some(client_page),
          configuration_resource: resource(group, members, next),
          presence: rows,
          next:,
        )),
      ))
    }
  }
}

fn merge_groups(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_merge_link_groups_query,
  ))
  use #(own, group) <- result.try(read_group(daemon, query.workspace))
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_merge_link_groups_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, ledger.etag(group)))
  use fields <- result.try(api.matched_schema(
    matched,
    wire.link_merge_decoder(),
  ))
  use other <- result.try(workspace(fields.other_workspace))
  use _ <- result.try(
    daemon.hosts.workspace(other)
    |> result.map_error(fn(failure) { api.invalid(failure.detail) }),
  )
  use changed <- result.try(
    ledger.merge(
      daemon.storage,
      daemon.origins,
      own,
      ledger.etag(group),
      other,
      fields.other_etag,
    )
    |> result.map_error(failure),
  )
  let notifications =
    joined(changed.0.members, changed.1.members)
    |> list.append(joined(changed.1.members, changed.0.members))
  Ok(api.reply(200, change(daemon, changed.2, notifications)))
}

fn unlink_member(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_unlink_workspace_query,
  ))
  use #(own, group) <- result.try(read_group(daemon, query.workspace))
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_unlink_workspace_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, ledger.etag(group)))
  use member <- result.try(workspace(query.member))
  use changed <- result.try(
    ledger.unlink(
      daemon.storage,
      daemon.origins,
      own,
      ledger.etag(group),
      member,
    )
    |> result.map_error(failure),
  )
  let member = changed.2
  let rest = list.filter(changed.0.members, fn(value) { value != member })
  let notes = [
    Note(
      member,
      "The user unlinked this workspace from "
        <> string.join(rest, ", ")
        <> ": memory and the work ledger cover only this workspace again. Nothing was deleted.",
      [],
    ),
    ..list.map(rest, fn(value) {
      Note(
        value,
        "The user unlinked "
          <> member
          <> " from this workspace's group: its memory and work items are no longer read here. Nothing was deleted.",
        [],
      )
    })
  ]
  Ok(api.reply(200, change(daemon, changed.1, notes)))
}

fn url(workspace: String) -> String {
  router.path(router.GetLinkGroup)
  <> "?workspace="
  <> uri.percent_encode(workspace)
  <> "&view=configuration"
}

fn configuration(
  group: ledger.Group,
  members: List(String),
  next: Option(String),
) -> wire.LinkConfiguration {
  wire.LinkConfiguration(
    workspace: group.workspace,
    group_id: ledger.group_id(group),
    members:,
    revision: int.to_string(group.revision),
    next:,
  )
}

fn resource(
  group: ledger.Group,
  members: List(String),
  next: Option(String),
) -> wire.LinkConfigurationResource {
  wire.LinkConfigurationResource(
    url: url(group.workspace),
    etag: ledger.etag(group),
    value: configuration(group, members, next),
  )
}

/// What the sessions in `workspace` are told about a change to its group.
/// `joined` names the workspaces that joined it, which the host asks each
/// recipient's active extensions to describe (`Daemon.linked_summaries`).
type Note {
  Note(workspace: String, text: String, joined: List(String))
}

fn joined(members: List(String), others: List(String)) -> List(Note) {
  let text =
    "The user linked this workspace with "
    <> string.join(others, ", ")
    <> ": memory and the work ledger now also read their notes and items. What you write stays in this workspace."
  list.map(members, fn(member) { Note(member, text, others) })
}

/// The note `session` reads: the change, then what its active extensions
/// say about the workspaces that joined (`summaries`, by session).
fn told(
  summaries: dict.Dict(String, List(String)),
  session: String,
  note: Note,
) -> String {
  dict.get(summaries, session)
  |> result.unwrap([])
  |> list.fold(note.text, fn(text, summary) { text <> " " <> summary })
}

fn notification_targets(
  daemon: extension.Daemon,
  notes: List(Note),
) -> List(#(String, Note)) {
  let notes =
    dict.from_list(list.map(notes, fn(note) { #(note.workspace, note) }))
  let matched =
    sessions.in_origins(daemon.storage, dict.keys(notes))
    |> result.unwrap([])
  list.filter_map(matched, fn(row) {
    dict.get(notes, row.1)
    |> result.map(fn(note) { #(row.0, note) })
  })
}

fn change(
  daemon: extension.Daemon,
  group: ledger.Group,
  notes: List(Note),
) -> json.Json {
  let members =
    list.take(group.members, 200)
    |> api.bounded_items(100_000, 0, json.string)
    |> list.map(fn(item) { item.0 })
  daemon.invalidate(list.map(notes, fn(note) { url(note.workspace) }), [], True)
  let targets = notification_targets(daemon, notes)
  // One host call answers every recipient within its deadline, so a slow
  // summary for one session holds back no other session's note.
  let summaries = linked_summaries(targets, daemon)
  let #(outcomes, _) =
    list.fold(targets, #([], 0), fn(state, target) {
      let outcome =
        daemon.inbox.post(
          daemon.storage,
          input.note(
            target.0,
            "links",
            "workspace links changed",
            "<system-note>"
              <> told(summaries, target.0, target.1)
              <> "</system-note>",
          ),
        )
      let outcome =
        wire.TargetNotification(
          session_id: target.0,
          notification: api.wire_notification(case outcome {
            Ok(_) -> api.Queued
            Error(_) ->
              api.Failed("the session could not accept the links note")
          }),
        )
      case state.1 < 200 {
        True -> #([outcome, ..state.0], state.1 + 1)
        False -> state
      }
    })
  let next =
    api.next_page_token(
      daemon.home,
      "links:" <> group.workspace <> ":" <> int.to_string(group.revision),
      group.total > list.length(members),
      Ok(int.to_string(list.length(members))),
    )
  let count = list.length(targets)
  wire.encode_link_change(wire.LinkChange(
    resource: resource(group, members, next),
    notifications: list.reverse(outcomes),
    notification_count: count,
    truncated: count > 200,
  ))
}

fn linked_summaries(
  targets: List(#(String, Note)),
  daemon: extension.Daemon,
) -> dict.Dict(String, List(String)) {
  targets
  |> list.filter_map(fn(target) {
    case { target.1 }.joined {
      [] -> Error(Nil)
      joined -> Ok(extension.LinkedRecipient(target.0, joined))
    }
  })
  |> fn(recipients) {
    case recipients {
      [] -> dict.new()
      _ -> daemon.linked_summaries(recipients)
    }
  }
}

fn page(
  group: ledger.Group,
  members: List(String),
) -> Result(common.PageDescriptor, String) {
  let etag = ledger.etag(group)
  let query = [
    #("workspace", common.BindingLiteral(json.string(group.workspace))),
    #("view", common.BindingLiteral(json.string("configuration"))),
  ]
  use declared_actions <- result.try(
    client_api.actions([
      client_api.Action(
        id: "merge",
        label: "link",
        keyboard_hint: "ctrl+o",
        confirmation: None,
        fields: [
          common.FormField(
            ..client_api.text_field("other_workspace", True),
            label: "workspace",
            description: "path or host:/path",
          ),
        ],
        operation: client_api.Operation(
          ..client_api.operation(ops.op_merge_link_groups),
          query: query,
          headers: [
            #("If-Match", common.BindingLiteral(json.string(etag))),
          ],
          body: client_api.form_body(["other_workspace"]),
        ),
      ),
      client_api.Action(
        id: "unlink",
        label: "unlink",
        keyboard_hint: "ctrl+x",
        confirmation: Some(
          "Unlink this workspace? Its memory and work items will remain.",
        ),
        fields: [],
        operation: client_api.Operation(
          ..client_api.operation(ops.op_unlink_workspace),
          query: [
            #("member", common.BindingRow("/resource/value/member")),
            ..query
          ],
          headers: [#("If-Match", common.BindingRow("/resource/etag"))],
        ),
      ),
    ]),
  )
  Ok(client_api.page(
    title: "links",
    summary: int.to_string(group.total - 1) <> " linked",
    empty_state: "not linked",
    glance: None,
    actions: declared_actions,
    rows: list.map(members, fn(member) {
      common.PageRow(
        id: etag.strong(member) |> string.replace("\"", ""),
        text: member,
        badge: None,
        tone: common.PageRowTonePlain,
        detail: None,
        resource: api.resource(
          url(group.workspace),
          etag,
          json.object([#("member", json.string(member))]),
        ),
      )
    }),
  ))
}
