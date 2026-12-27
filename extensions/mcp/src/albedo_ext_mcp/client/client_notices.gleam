//// What an MCP client hands on that a server says without being asked: that
//// its tools, resources, or prompts changed, that its event types changed,
//// and the channel events it pushes. `albedo_ext_mcp/client` owns the
//// connection and registers the listeners here.

import albedo_ext_mcp/client/client_protocol as protocol
import albedo_ext_mcp/protocol/channels_wire
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}

/// Channel events a client holds for a listener that has not registered yet.
/// A full backlog loses its oldest event.
const channel_backlog = 32

pub opaque type Notices {
  Notices(
    /// Called when the server says a list changed.
    changed: Option(fn() -> Nil),
    /// Called when the server says its event types changed.
    events_changed: Option(fn() -> Nil),
    /// Called with each channel event the server pushes.
    channel: Option(fn(channels_wire.Event) -> Nil),
    /// Channel events pushed before `on_channel` registered, oldest first,
    /// never more than `channel_backlog` of them.
    backlog: List(channels_wire.Event),
  )
}

/// No listeners yet.
pub fn new() -> Notices {
  Notices(changed: None, events_changed: None, channel: None, backlog: [])
}

/// Calls `changed` whenever the server says a list changed.
pub fn on_change(notices: Notices, changed: fn() -> Nil) -> Notices {
  Notices(..notices, changed: Some(changed))
}

/// Calls `changed` for the next event-type list change, then disarms it.
pub fn on_events_change(notices: Notices, changed: fn() -> Nil) -> Notices {
  Notices(..notices, events_changed: Some(changed))
}

/// Hands `notify` the events held for it, oldest first, then each later one.
pub fn on_channel(
  notices: Notices,
  notify: fn(channels_wire.Event) -> Nil,
) -> Notices {
  list.each(notices.backlog, notify)
  Notices(..notices, channel: Some(notify), backlog: [])
}

/// Hands on a notification of `method` from a server that declared
/// `capabilities`; Error for a method no listener here takes.
pub fn heard(
  notices: Notices,
  capabilities: Dynamic,
  method: String,
  params: Dynamic,
) -> Result(Notices, Nil) {
  case method {
    "notifications/tools/list_changed"
    | "notifications/resources/list_changed"
    | "notifications/prompts/list_changed" -> Ok(list_changed(notices))
    "notifications/events/list_changed" -> Ok(events_changed(notices))
    // The Claude Code channel contract: a server pushes one message per
    // notification. Its params are untrusted, so only the bounded event
    // leaves the client's process.
    "notifications/claude/channel" ->
      Ok(receive_channel(notices, capabilities, params))
    _ -> Error(Nil)
  }
}

fn list_changed(notices: Notices) -> Notices {
  case notices.changed {
    Some(changed) -> changed()
    None -> Nil
  }
  notices
}

fn events_changed(notices: Notices) -> Notices {
  case notices.events_changed {
    Some(changed) -> {
      changed()
      Notices(..notices, events_changed: None)
    }
    None -> notices
  }
}

fn receive_channel(
  notices: Notices,
  capabilities: Dynamic,
  params: Dynamic,
) -> Notices {
  case channels_wire.event(params) {
    Ok(event) -> channel_notification(notices, capabilities, event)
    Error(Nil) -> notices
  }
}

/// Hands a channel notification to the listener, or holds it for the one that
/// registers next: a server may push as soon as the connection opens, a
/// message hop before the listener registers. A server that declared no
/// channel capability has its notification dropped either way.
fn channel_notification(
  notices: Notices,
  capabilities: Dynamic,
  event: channels_wire.Event,
) -> Notices {
  case protocol.declares_channel(capabilities), notices.channel {
    False, _ -> notices
    True, Some(notify) -> {
      notify(event)
      notices
    }
    True, None -> hold_channel(notices, event)
  }
}

/// Holds one event for the listener, oldest first, dropping the oldest once
/// the backlog is full.
fn hold_channel(notices: Notices, event: channels_wire.Event) -> Notices {
  let held = list.append(notices.backlog, [event])
  let extra = int.max(list.length(held) - channel_backlog, 0)
  Notices(..notices, backlog: list.drop(held, extra))
}
