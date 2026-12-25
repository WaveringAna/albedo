//// Dependencies captured from the active composition for one kernel's RPC routes.

import albedo_sdk/command
import albedo_sdk/family
import albedo_sdk/imagegen
import albedo_sdk/input
import albedo_sdk/kernel
import albedo_sdk/letter
import albedo_sdk/mail
import albedo_sdk/peers
import albedo_sdk/retrieval
import albedo_sdk/session_control
import albedo_sdk/storage
import albedo_sdk/web_search
import albedo_sdk/worktree
import gleam/dynamic.{type Dynamic}
import gleam/json.{type Json}
import gleam/option.{type Option}

pub type MediaReceipt {
  MediaReceipt(
    id: String,
    mime_type: String,
    width: Int,
    height: Int,
    bytes: Int,
  )
}

pub type Context {
  Context(
    /// The daemon's inbox, for posting to sessions (`sdk/input`).
    inbox: input.Inbox,
    /// The daemon's reads over agents' letters (`sdk/mail`).
    letters: mail.Letters,
    session: String,
    workspace: String,
    searches: List(web_search.Provider),
    /// The saved profiles that score lines, by name (`extension.attenders`).
    attenders: fn() -> List(retrieval.Attender),
    /// Those that embed texts (`extension.embedders`).
    embedders: fn() -> List(retrieval.Embedder),
    /// The host's worktree service over this session's enabled providers
    /// (`sdk/worktree.Worktrees`). Its `remove` runs every declared
    /// extension's followers.
    worktrees: worktree.Worktrees,
    imagegens: List(imagegen.Provider),
    /// Publish progress for this session without starting a turn.
    progress: fn(String) -> Nil,
    /// Read bounded shell output belonging to this session.
    read_shell_output: fn(String, Int, Int) ->
      Result(#(String, Option(Int)), String),
    /// Send a letter of the given kind from this session to `to`, with
    /// `body`. `to` resolves as `sdk/family.locate` resolves it, and a
    /// recipient on another daemon gets it through remote forwarding. Returns
    /// a receipt, or a resolution, validation, or storage error. A receipt
    /// does not mean the recipient has answered.
    send_mail: fn(String, String, letter.Kind) -> Result(letter.Receipt, String),
    /// POST a JSON body to a path on the daemon a session moved to, given the
    /// session, the path, and the body. Returns `None` while the session lives
    /// here, or the decoded remote response. The relay closes after the call.
    /// Lookup and relay failures return errors.
    ask_moved: fn(String, String, String) -> Result(Option(Dynamic), String),
    /// Find a session on another daemon, by its ID, that wrote to a caller.
    /// Pass it to `family.locate` and `family.remote`.
    correspondents: family.Correspondents,
    /// This session's command context. Its state calls serialize through the
    /// session's actor, so a route must not wait on it from inside that actor.
    session_state: command.Context,
    /// The daemon's session coordinator. Pass it to the typed
    /// `sdk/session_control` functions.
    control: session_control.Control,
    /// python puts the receipt in its cell result. the bytes stay in the daemon.
    stage_media: fn(String, BitArray) -> Result(MediaReceipt, String),
    /// Where every session's kernel and job processes run, as the daemon
    /// recorded them. Pass this context's `storage` to its `recorded`.
    kernel_resources: kernel.Resources,
    /// The worktree origins linked workspace groups read (`sdk/links`).
    origins: worktree.Origins,
    /// Typed peer service registry for extensions declaring `Providers`.
    peers: peers.Peers,
    /// Announce committed changes to clients, as `extension.Daemon.invalidate`
    /// does. Call it after the state change commits, never from a storage
    /// transaction.
    invalidate: fn(List(String), List(String), Bool) -> Nil,
    /// The store scoped to the extension whose route runs. The host builds
    /// one context per composition, and the composition gives each
    /// extension's routes their own handle before they run.
    storage: storage.Storage,
    intake_port: fn() -> Result(Int, Nil),
  )
}

pub type Route =
  #(String, fn(Context, String, Dynamic) -> Result(Json, #(String, String)))
