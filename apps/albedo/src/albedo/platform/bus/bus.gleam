//// Bounded daemon-wide canonical collection observations. Lifecycle changes
//// invalidate resources; session owners publish one captured activity value.

import albedo/platform/bus/bus_queues
import albedo_bytes/scalars
import albedo_sdk/letter
import albedo_sdk/session_control
import albedo_sdk/session_identity as identity
import albedo_wire/unreferenced as stream
import albedo_wire_router as router
import gleam/bool
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}

/// Larger changes invalidate the collection scope instead of allocating an
/// unbounded notification. Publication never waits for a subscriber.
pub fn invalidate(
  urls: List(String),
  session_ids: List(String),
  scope_dirty: Bool,
) -> Nil {
  use <- bool.guard(
    when: !bus_queues.has_subscribers(bus_queues.daemon()),
    return: Nil,
  )
  let truncated = list.length(urls) > 200 || list.length(session_ids) > 200
  bus_queues.publish_invalidate(
    bus_queues.daemon(),
    stream.encode_collection_invalidate_event(
      stream.CollectionInvalidateEvent(stream.CollectionInvalidateEventData(
        urls: list.take(urls, 200),
        session_ids: list.take(session_ids, 200),
        scope_dirty: scope_dirty || truncated,
      )),
    )
      |> json.to_string,
    list.take(session_ids, 200),
  )
}

/// Returns whether the bus had subscribers when the activity was published.
pub fn activity(session: String, encode: fn() -> String) -> Bool {
  use <- bool.guard(
    when: !bus_queues.has_subscribers(bus_queues.daemon()),
    return: False,
  )
  bus_queues.publish_activity(bus_queues.daemon(), session, encode())
  True
}

pub fn running(session: String, running: Bool) -> Nil {
  bus_queues.mark_running(session, running)
}

/// Remove a stopped actor's mark without clearing a replacement actor's turn.
pub fn forget_running(session: String, owner: process.Pid) -> Nil {
  bus_queues.forget(session, owner)
}

pub fn is_running(session: String) -> Bool {
  bus_queues.running(session)
}

pub fn retrying(
  session: String,
  status: session_control.RetryStatus,
  until: Int,
) -> Nil {
  bus_queues.mark_retrying(session, status, until)
}

pub fn turn_status(
  session: String,
) -> #(Bool, Option(session_control.RetryStatus)) {
  bus_queues.turn_status(session)
}

pub fn spawned(member: identity.Member) -> Nil {
  invalidate(
    [
      router.path(router.GetSession(member.session)),
      router.path(router.GetSession(member.parent)),
    ],
    [member.session, member.parent],
    True,
  )
}

pub fn closed(session: String) -> Nil {
  invalidate([router.path(router.GetSession(session))], [session], True)
}

/// An agent's ephemeral note belongs to its session owner, so the actor's
/// stream, snapshot, and collection tail observe the same publication.
pub fn progress(session: String, text: String) -> Nil {
  bus_queues.notify_owner(session, bus_queues.Progress(text))
}

pub fn catalog_loaded(session: String) -> Nil {
  bus_queues.notify_owner(session, bus_queues.CatalogLoaded)
}

pub fn register_owner(
  session: String,
  owner: process.Pid,
  progress: fn(String) -> Nil,
  catalog_loaded: fn() -> Nil,
) -> Nil {
  bus_queues.register_owner(session, owner, fn(notice) {
    case notice {
      bus_queues.Progress(text) -> progress(text)
      bus_queues.CatalogLoaded -> catalog_loaded()
    }
  })
}

pub fn mailed(
  id: String,
  sender: Option(String),
  sender_name: String,
  recipient: String,
  kind: letter.Kind,
  bytes: Int,
) -> Nil {
  case stream.mail_metadata_kind_from_string(letter.kind_name(kind)) {
    // Input, note and job rows share storage with letters but do not notify.
    Error(Nil) -> Nil
    Ok(mail_kind) -> {
      let sender_label = case sender_name {
        "" -> None
        name -> Some(scalars.take(name, 100))
      }
      let metadata =
        stream.MailMetadata(
          mail_id: id,
          sender_session_id: sender,
          receiver_session_id: recipient,
          kind: mail_kind,
          external: letter.is_external(kind),
          answer: letter.is_answer(kind),
          notifies: letter.notifies(kind),
          bytes:,
          sender_label:,
        )
      bus_queues.publish_mail(
        bus_queues.daemon(),
        sender,
        recipient,
        stream.encode_collection_mail_event(stream.CollectionMailEvent(metadata))
          |> json.to_string,
      )
    }
  }
}

/// One subscriber's bounded queue, removed when its stream process dies.
pub type Subscription =
  bus_queues.Subscription

/// Events stay encoded on the bus; `invalidated` says whether any of them
/// came from `invalidate`.
pub type Batch {
  Batch(events: List(String), invalidated: Bool)
  Overflow
}

/// Filter activity at producer admission, before a subscriber queue spends
/// its byte/event budget. Invalidation and mail remain visible to the scope.
pub fn subscribe_filtered(
  owner: process.Pid,
  notify: fn() -> Nil,
  session_ids: List(String),
) -> Subscription {
  bus_queues.subscribe_filtered(bus_queues.daemon(), owner, notify, session_ids)
}

/// Remove the queue and stop its owner monitor before the owner exits.
pub fn unsubscribe(subscription: Subscription) -> Nil {
  bus_queues.unsubscribe(subscription)
}

/// Capture before reading membership. A concurrent invalidation invalidates it.
pub fn filter_revision(subscription: Subscription) -> Int {
  bus_queues.filter_revision(subscription)
}

/// Replace only if no invalidation widened the filter during the read.
pub fn set_filter(
  subscription: Subscription,
  revision: Int,
  session_ids: List(String),
) -> Nil {
  bus_queues.set_filter(subscription, revision, session_ids)
}

/// Take one bounded batch, keeping notification latched until sending finishes.
pub fn drain(subscription: Subscription) -> Batch {
  case bus_queues.drain(subscription) {
    Ok(#(events, invalidated)) -> Batch(events, invalidated)
    Error(Nil) -> Overflow
  }
}

/// Rearm after sending. A timer can run before the pending wake was consumed.
pub fn rearm(subscription: Subscription, wake_consumed: Bool) -> Nil {
  bus_queues.rearm(subscription, wake_consumed)
}
