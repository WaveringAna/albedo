import albedo_sdk/profiles
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid, type Subject}

pub const line_cap_bytes = 67_108_864

pub type Event {
  Notified(method: String, params: Dynamic)
  Requested(id: Id, method: String, params: Dynamic)
  /// The agent is gone. Nothing follows, and every waiting reply has failed.
  Ended(reason: String)
}

pub type Id {
  NumberId(Int)
  TextId(String)
}

pub type Failure {
  Refused(code: Int, message: String)
  Gone(reason: String)
  TimedOut
}

pub type Reply =
  Subject(Result(Dynamic, Failure))

pub type Choice {
  Chosen(option: String)
  Cancelled
  NotSupported
}

/// One running agent. It ends when the process that started it exits.
pub type Agent {
  Agent(
    pid: Pid,
    greet: fn() -> Reply,
    /// Pass True to attach Python. The daemon applies the saved mode before replying.
    open: fn(Bool, Dynamic) -> Reply,
    close: fn(String) -> Reply,
    /// Pass True to steer the current turn rather than start another.
    prompt: fn(String, Bool, Dynamic) -> Result(Reply, Nil),
    set: fn(String, String, String) -> Reply,
    cancel: fn(String) -> Nil,
    answer: fn(Id, Choice) -> Nil,
    stop: fn() -> Nil,
  )
}

pub type Agents {
  Agents(
    /// Before the first conversation, only the profile’s list is available.
    models: fn(profiles.Provider) -> List(String),
    /// The HTTP handler waits for the third argument to answer an MCP call.
    /// Return an empty string for an acknowledgement without a body.
    start: fn(
      profiles.Provider,
      String,
      fn(String) -> Result(String, Nil),
      Subject(Event),
    ) -> Result(Agent, String),
  )
}
