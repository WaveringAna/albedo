//// A frame the kernel sends, read once from its wire form.
////
//// The kernel names what a frame is in its `type` field. The driver reads
//// that here, so the rest of it matches on `Kind` rather than on the text.

import albedo/kernel/protocol/cell_status.{type CellStatus}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/option.{type Option, Some}

/// What the driver asks the kernel for and the kernel answers with a frame
/// of the same name.
pub type AskKind {
  HookScope
  JobList
  JobRead
  CellClaim
}

/// The wire name of an ask, which its answer repeats.
pub fn ask_name(kind: AskKind) -> String {
  case kind {
    HookScope -> "hook_scope"
    JobList -> "job_list"
    JobRead -> "job_read"
    CellClaim -> "cell_claim"
  }
}

pub type Kind {
  Ready
  StartupError
  /// A cell's result. `status` is None when the frame names none the driver
  /// knows.
  Done(status: Option(CellStatus))
  /// A host call the kernel makes.
  Call
  Job
  JobStart
  JobStop
  Cleanup
  Cells
  Jobs
  Trace
  Blob
  /// The kernel's answer to an ask.
  Answer(AskKind)
  /// A frame the driver has no part in; plugins and tools use these.
  Other
}

/// A frame's kind and id, with the whole frame for what the kind reads.
pub type Frame {
  Frame(kind: Kind, id: Option(String), body: Dynamic)
}

pub fn read(body: Dynamic) -> Frame {
  Frame(kind: kind(body), id: field_string(body, "id"), body:)
}

fn kind(body: Dynamic) -> Kind {
  case field_string(body, "type") {
    Some("ready") -> Ready
    Some("startup_error") -> StartupError
    Some("done") -> Done(status(body))
    Some("call") -> Call
    Some("job") -> Job
    Some("job_start") -> JobStart
    Some("job_stop") -> JobStop
    Some("cleanup") -> Cleanup
    Some("cells") -> Cells
    Some("jobs") -> Jobs
    Some("trace") -> Trace
    Some("blob") -> Blob
    Some("hook_scope") -> Answer(HookScope)
    Some("job_list") -> Answer(JobList)
    Some("job_read") -> Answer(JobRead)
    Some("cell_claim") -> Answer(CellClaim)
    _ -> Other
  }
}

fn status(body: Dynamic) -> Option(CellStatus) {
  field_string(body, "status")
  |> option.then(fn(name) { cell_status.parse_wire(name) |> option.from_result })
}

fn field_string(body: Dynamic, name: String) -> Option(String) {
  decode.run(body, decode.at([name], decode.string)) |> option.from_result
}
